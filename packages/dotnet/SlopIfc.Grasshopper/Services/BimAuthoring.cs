using System.Globalization;
using System.Text;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using Rhino;
using Rhino.Geometry;

namespace SlopIfc.Grasshopper.Services;

/// <summary>What the UI thread captures for a BIM worker: document units, the curve tolerance in
/// document units and the seed.</summary>
internal readonly record struct BimSettings(UnitSystem Units, double Tolerance, byte[] Seed);

/// <summary>A BIM worker's result: GlobalIds and status per item, the created count and the summary
/// headline (followed by the units and status counts, then <see cref="Tail"/>).</summary>
internal sealed record BimOutcome(string?[] Guids, string[] Status, int Created, string Headline, string Tail = "");

/// <summary>One run of native BIM commands on an authoring copy. Lengths arrive in metres and are
/// written in the project length unit; plan points arrive in Rhino document units and model (world)
/// coordinates and are written in their storey's local plan. Every command's GlobalIds derive from
/// the component seed, the input model's content and the item's key, so one definition always mints
/// the same GlobalIds.</summary>
internal sealed class BimRun
{
    private readonly byte[] seed;
    private readonly string scope;
    private readonly double documentMetres;
    private readonly Action<string>? report;
    private readonly StoreyContainers storeys;
    private bool prepared;

    internal List<string> Warnings { get; } = [];
    /// <summary>Metres per project length unit.</summary>
    internal double ProjectMetres { get; }
    internal IfcEditModel Copy { get; }
    internal BimSettings Settings { get; }
    internal CancellationToken Token { get; }

    internal BimRun(ModelSession session, IfcEditModel copy, string purpose, BimSettings settings, CancellationToken token, Action<string>? report)
    {
        Copy = copy;
        Settings = settings;
        Token = token;
        seed = settings.Seed;
        this.report = report;
        scope = purpose + "\n" + session.ContentKey;
        documentMetres = Authoring.Metres(settings.Units);
        ProjectMetres = session.ProjectUnitMetres(copy, token);
        storeys = new(copy, "IfcBuildingStorey", Warnings, token);
    }

    /// <summary>A length in metres, in project units.</summary>
    internal double Length(double metres) => metres / ProjectMetres;

    /// <summary>Reports progress through item <paramref name="i"/> of <paramref name="count"/>, and stops when cancelled.</summary>
    internal void Progress(string verb, int i, int count)
    {
        Token.ThrowIfCancellationRequested();
        report?.Invoke($"{verb} {i + 1:N0}/{count:N0}");
    }

    internal void Report(string text) => report?.Invoke(text);

    /// <summary>The model's Body context, which the BIM commands need. Repairs only what a hand-written
    /// or incomplete file lacks, with a note.</summary>
    private void Prepare()
    {
        if (prepared) return;
        prepared = true;
        var (_, note) = Authoring.EnsureBodyContext(Copy, ProjectMetres, Token);
        if (note is not null) Warnings.Add(note);
    }

    /// <summary>The storey <paramref name="choice"/> names and the transform from model coordinates
    /// (project units) to its local plan.</summary>
    internal (ulong Id, Transform ToLocal) Storey(StoreyChoice choice)
    {
        Prepare();
        return storeys.Resolve(choice);
    }

    /// <summary>A point in document units and model coordinates, in a storey's local plan (project units).</summary>
    internal IfcPlanPoint Plan(Point3d point, Transform toLocal)
    {
        var p = point * (documentMetres / ProjectMetres);
        p.Transform(toLocal);
        return new(p.X, p.Y);
    }

    /// <summary>Seeded <c>random_bytes</c> for one BIM command (128 bytes: more than any single command mints).</summary>
    internal byte[] Entropy(string command, string key)
    {
        Token.ThrowIfCancellationRequested();
        Prepare();
        return Authoring.Entropy(seed, scope + "\n" + command + "\n" + key, 8);
    }

    internal string? GlobalId(ulong id) => id == 0 ? null : Authoring.GlobalId(Copy, id);
}

/// <summary>Converting owned Rhino curves to plan polygons on the worker.</summary>
internal static class BimCurves
{
    /// <summary>A cheap UI-thread key for a curve: its fingerprint, domain and span count.</summary>
    internal static string Fingerprint(Curve? curve) => curve is null ? "null"
        : Authoring.Fingerprint(curve) + string.Create(CultureInfo.InvariantCulture, $":{curve.Domain.T0:R},{curve.Domain.T1:R}:{curve.SpanCount}");

    /// <summary>The straight segments of a line, polyline or polycurve of lines. Curved segments are
    /// returned as problems, never approximated: a wall follows the drawn line.</summary>
    internal static (List<Line> Lines, List<string> Problems) Segments(Curve curve, double tolerance)
    {
        var lines = new List<Line>();
        var problems = new List<string>();
        if (curve.TryGetPolyline(out var polyline))
        {
            foreach (var segment in polyline.GetSegments()) if (segment.Length > tolerance) lines.Add(segment);
            return (lines, problems);
        }
        var parts = curve is PolyCurve poly ? poly.Explode() : [curve];
        for (var i = 0; i < parts.Length; i++)
        {
            var part = parts[i];
            if (part.IsLinear(tolerance)) { if (part.GetLength() > tolerance) lines.Add(new Line(part.PointAtStart, part.PointAtEnd)); }
            else if (part.TryGetPolyline(out var segments)) lines.AddRange(segments.GetSegments().Where(s => s.Length > tolerance));
            else problems.Add($"segment {i + 1} is curved ({part.GetType().Name}); walls follow straight lines only. Explode or rebuild it as a polyline");
            if (!ReferenceEquals(part, curve)) part.Dispose();
        }
        return (lines, problems);
    }

    /// <summary>A closed, planar, horizontal curve as a polygon (closing point dropped). A curved
    /// outline is approximated within <paramref name="tolerance"/>, which the note reports. A tilted
    /// outline is refused rather than flattened onto the plan.</summary>
    internal static (Point3d[]? Points, string? Note, string? Problem) Polygon(Curve curve, double tolerance)
    {
        if (!curve.IsClosed) return (null, null, "the outline is not closed");
        if (!curve.IsPlanar(tolerance)) return (null, null, "the outline is not planar");
        // Horizontal: its plane's normal is world Z, so its height varies by no more than the tolerance.
        var box = curve.GetBoundingBox(true);
        if (box.Max.Z - box.Min.Z > tolerance)
            return (null, null, "the outline is tilted, not horizontal; draw it in a plane parallel to XY (Base Z sets its height)");
        string? note = null;
        if (!curve.TryGetPolyline(out var polyline))
        {
            using var approximated = curve.ToPolyline(tolerance, RhinoMath.ToRadians(5), 0, 0);
            if (approximated is null || !approximated.TryGetPolyline(out polyline)) return (null, null, "the outline could not be turned into a polygon");
            note = $"curved outline approximated by {polyline.SegmentCount} straight edges";
        }
        var points = polyline.ToList();
        if (points.Count > 1 && points[0].DistanceTo(points[^1]) <= tolerance) points.RemoveAt(points.Count - 1);
        // Collinear and repeated vertices add nothing and can upset a profile.
        var cleaned = new List<Point3d>();
        foreach (var p in points) if (cleaned.Count == 0 || cleaned[^1].DistanceTo(p) > tolerance) cleaned.Add(p);
        if (cleaned.Count > 3 && cleaned[0].DistanceTo(cleaned[^1]) <= tolerance) cleaned.RemoveAt(cleaned.Count - 1);
        if (cleaned.Count < 3) return (null, null, "the outline has fewer than three corners");
        return (cleaned.ToArray(), note, null);
    }

    /// <summary>Whether any edge of plan polygon <paramref name="a"/> crosses or touches (within
    /// <paramref name="tolerance"/>) any edge of plan polygon <paramref name="b"/> (XY only).</summary>
    internal static bool EdgesMeet(Point3d[] a, Point3d[] b, double tolerance)
    {
        static double Cross(Point3d o, Point3d p, Point3d q) => (p.X - o.X) * (q.Y - o.Y) - (p.Y - o.Y) * (q.X - o.X);
        for (var i = 0; i < a.Length; i++)
        {
            var (p, q) = (a[i], a[(i + 1) % a.Length]);
            for (var j = 0; j < b.Length; j++)
            {
                var (r, s) = (b[j], b[(j + 1) % b.Length]);
                var (d1, d2, d3, d4) = (Cross(r, s, p), Cross(r, s, q), Cross(p, q, r), Cross(p, q, s));
                if (((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) && ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0))) return true;
                if (Math.Min(Math.Min(Distance(p, r, s), Distance(q, r, s)), Math.Min(Distance(r, p, q), Distance(s, p, q))) <= tolerance) return true;
            }
        }
        return false;
    }

    /// <summary>The plan (XY) distance from <paramref name="p"/> to the segment from <paramref name="s"/> to <paramref name="e"/>.</summary>
    internal static double Distance(Point3d p, Point3d s, Point3d e)
    {
        var (dx, dy) = (e.X - s.X, e.Y - s.Y);
        var length = dx * dx + dy * dy;
        var t = length > 0 ? Math.Clamp(((p.X - s.X) * dx + (p.Y - s.Y) * dy) / length, 0, 1) : 0;
        return Math.Sqrt(Math.Pow(p.X - (s.X + dx * t), 2) + Math.Pow(p.Y - (s.Y + dy * t), 2));
    }

    /// <summary>Whether <paramref name="point"/> lies inside a plan polygon (XY only).</summary>
    internal static bool Contains(Point3d[] polygon, Point3d point)
    {
        var inside = false;
        for (int i = 0, j = polygon.Length - 1; i < polygon.Length; j = i++)
        {
            var (a, b) = (polygon[i], polygon[j]);
            if ((a.Y > point.Y) != (b.Y > point.Y) && point.X < (b.X - a.X) * (point.Y - a.Y) / (b.Y - a.Y) + a.X) inside = !inside;
        }
        return inside;
    }
}

/// <summary>The base of the parametric BIM components: optional lengths with metre defaults, storey
/// choices, and one solve, worker run and publication for all of them.</summary>
public abstract class BimComponent : AuthoringComponent
{
    protected BimComponent(string name, string nickname, string description)
        : base(name, nickname, description, CreateGroup, GH_Exposure.secondary) { }

    /// <summary>The model's lengths are converted from Rhino document units; say so on every length input.</summary>
    protected const string DocumentUnits = "in Rhino document units (converted to the project length unit)";

    protected static void Optional(GH_InputParamManager p) => p[p.ParamCount - 1].Optional = true;

    protected static void AddStoreyInput(GH_InputParamManager p)
    {
        p.AddGenericParameter("Storey", "Storey", "Optional. A storey Element or storey name per item. Unconnected: the model's lowest storey (by elevation).", GH_ParamAccess.tree);
        Optional(p);
    }

    /// <summary>A per-item length in metres: the item's document-unit value, else the default (metres).</summary>
    protected static double Metres(GH_Structure<GH_Number> tree, GH_Path path, int index, double defaultMetres, double documentMetres) =>
        Aligned(tree, path, index) is { } value ? value.Value * documentMetres : defaultMetres;

    protected static string Text(GH_Structure<GH_String> tree, GH_Path path, int index, string fallback) =>
        Aligned(tree, path, index)?.Value is { Length: > 0 } text ? text : fallback;

    /// <summary>One curve input item, read without copying.</summary>
    protected readonly record struct CurveItem(Curve Curve, GH_Path Path, int Index);

    /// <summary>Every non-null curve of a tree with its path and index, read without copying.</summary>
    protected static List<CurveItem> CurveItems(GH_Structure<GH_Curve> tree)
    {
        var items = new List<CurveItem>();
        for (var b = 0; b < tree.PathCount; b++)
            for (var i = 0; i < tree.Branches[b].Count; i++)
                if (tree.Branches[b][i]?.Value is { } curve) items.Add(new(curve, tree.Paths[b], i));
        return items;
    }

    /// <summary>An item's request-key line: its curve fingerprint and path, then <paramref name="values"/>.</summary>
    protected static string Key(CurveItem item, params object?[] values) =>
        BimCurves.Fingerprint(item.Curve) + "\t" + item.Path + string.Concat(values.Select(v =>
            "\t" + (v is double d ? d.ToString("R", CultureInfo.InvariantCulture) : v?.ToString() ?? "\0"))) + "\n";

    /// <summary>The tolerance in document units the curve conversions use.</summary>
    protected static double Tolerance => RhinoDoc.ActiveDoc?.ModelAbsoluteTolerance is > 0 and var t ? t : 0.001;

    private readonly record struct RequestKey(ModelSession Model, string Items, string Seed, UnitSystem Units, double Tolerance);

    /// <summary>The solve of every BIM component. <paramref name="read"/> reads the inputs on the UI thread
    /// (given metres per document unit) into slots over the shared input curves and their request key; a
    /// cache miss hands the worker a private copy (<paramref name="own"/>), whose <paramref name="curves"/>
    /// it disposes after <paramref name="work"/>. Publishes the model, the elements (output 1, aligned with
    /// the status; output 2 too when <paramref name="work"/> returns two per item) and the summary.</summary>
    private protected void SolveBim<TInput>(IGH_DataAccess data, string purpose, string noun, Func<double, (TInput Input, string Key)> read,
        Func<TInput, TInput> own, Func<TInput, IEnumerable<Curve>> curves, Func<BimRun, TInput, List<string>, BimOutcome> work)
    {
        var session = Model(data, 0);
        var settings = new BimSettings(Authoring.DocumentUnits(), Tolerance, Seed());
        var (input, described) = read(Authoring.Metres(settings.Units));
        var key = new RequestKey(session, described, Convert.ToHexString(settings.Seed), settings.Units, settings.Tolerance);
        Compute(key, () => own(input), (owned, token, report) =>
        {
            try { return Author(session, purpose, noun, settings, (run, warnings) => work(run, owned, warnings), token, report); }
            finally { foreach (var curve in curves(owned)) curve.Dispose(); }
        }, outcome =>
        {
            PublishModel(data, outcome, Params.Output.Count - 1);
            var n = outcome.Status.Length;
            data.SetDataList(1, outcome.Elements.Take(n).Select(e => e?.Duplicate()));
            if (outcome.Elements.Length > n) data.SetDataList(2, outcome.Elements.Skip(n).Select(e => e?.Duplicate()));
            var created = outcome.Elements.Take(n).Count(e => e is not null);
            Message = ModelText.Count(created, noun) + (created < n ? $" · {n - created:N0} refused" : "");
        });
    }

    /// <summary>The curve components' solve: <see cref="SolveBim"/> over the curve items of input 1, one slot each.</summary>
    private protected void SolveCurves<TSlot>(IGH_DataAccess data, string purpose, string noun, string missing, Func<CurveItem, double, (TSlot Slot, string Key)> read,
        Func<TSlot, TSlot> own, Func<TSlot, Curve> curve, Func<BimRun, IReadOnlyList<TSlot>, List<string>, BimOutcome> work, string extraKey = "")
    {
        data.GetDataTree<GH_Curve>(1, out var tree);
        SolveBim(data, purpose, noun, metres =>
        {
            var items = CurveItems(tree);
            if (items.Count == 0) throw new ArgumentException(missing);
            var described = new StringBuilder(extraKey);
            var slots = items.Select(item =>
            {
                var (slot, key) = read(item, metres);
                described.Append(key);
                return slot;
            }).ToArray();
            return (slots, described.ToString());
        }, slots => slots.Select(own).ToArray(), slots => slots.Select(curve), work);
    }

    /// <summary>Runs <paramref name="work"/> on an authoring copy and saves it as a new model.</summary>
    internal static AuthoredModel Author(ModelSession session, string purpose, string noun, BimSettings settings,
        Func<BimRun, List<string>, BimOutcome> work, CancellationToken token, Action<string>? report)
    {
        var warnings = new List<string>();
        var (bytes, outcome) = session.Author((copy, cancellation) =>
        {
            var run = new BimRun(session, copy, purpose, settings, cancellation, report);
            var result = work(run, warnings);
            warnings.InsertRange(0, run.Warnings);
            return result;
        }, token, report);
        var summary = $"{outcome.Headline} (document units {settings.Units}):\n{Counts(outcome.Status)}{outcome.Tail}";
        return Finish(bytes, session.DerivedLabel(ModelText.Count(outcome.Created, noun)), outcome.Guids, outcome.Status, summary, warnings,
            settings.Seed, token, report);
    }
}
