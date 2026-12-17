using System.Globalization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using Rhino.Geometry;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>One Create Walls curve (a private copy on the worker) and its per-item values (lengths in metres).</summary>
public sealed record WallSlot(Curve Curve, StoreyChoice Storey, double Thickness, double Height, double BaseZ, string Justification, string Name);

/// <summary>Straight IfcWalls along lines and polylines, joined where they meet.</summary>
public sealed class CreateWallsComponent : BimComponent
{
    public CreateWallsComponent() : base("Create Walls", "IFC Walls",
        "Create straight IfcWalls along Rhino lines and polylines in the background (one wall per straight segment), joined where they meet. Lengths use Rhino document units. The result is a new model; the input never changes.") { }
    public override Guid ComponentGuid => new("a4d7e2b9-3c61-4f08-8e5a-6b1d9c0f2e37");
    public override IEnumerable<string> Keywords => ["ifc", "slopifc", "wall", "walls", "bim", "author", "polyline"];

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        AddModelInput(p, "A model from New IFC, Open IFC, Apply Edits or another authoring component.");
        p.AddCurveParameter("Curves", "Curves", "Wall centre (or face) lines: lines, polylines or polycurves of lines, in Rhino document units and model coordinates. One wall per straight segment; curved segments are refused. Curve Z is ignored: Base Z sets the height.", GH_ParamAccess.tree);
        AddStoreyInput(p);
        p.AddNumberParameter("Thickness", "Thickness", "Wall thickness per curve, " + DocumentUnits + ". Unconnected: 0.2 m.", GH_ParamAccess.tree);
        Optional(p);
        p.AddNumberParameter("Height", "Height", "Wall height per curve, " + DocumentUnits + ". Unconnected: 3 m.", GH_ParamAccess.tree);
        Optional(p);
        p.AddNumberParameter("Base Z", "Base Z", "Wall base above its storey, " + DocumentUnits + ". Unconnected: 0.", GH_ParamAccess.tree);
        Optional(p);
        p.AddTextParameter("Justification", "Justification", "Which side of the curve the wall body lies on, looking from start to end: center (centred on the curve), left (the body lies left of the curve, which is its right face) or right (the body lies right, the curve is its left face).", GH_ParamAccess.tree, "center");
        p.AddTextParameter("Name", "Name", "Optional. Wall name per curve. Unconnected: Wall.", GH_ParamAccess.tree);
        Optional(p);
        p.AddBooleanParameter("Join", "Join", "Join new walls whose ends meet or touch another new wall in plan (corners and tees), within the document tolerance or 2 mm, whichever is larger. Near-parallel pairs (under 15°) are not joined.", GH_ParamAccess.tree, true);
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "A new model with every original element and the walls.", GH_ParamAccess.item);
        p.AddParameter(new ElementParameter(), "Walls", "Walls", "The created IfcWalls, one per straight segment in input order; null where a curve or segment was refused (Summary says why).", GH_ParamAccess.list);
        p.AddTextParameter("Summary", "Summary", "Walls, joins, refusals, units and the seed.", GH_ParamAccess.item);
    }

    protected override void Solve(IGH_DataAccess data)
    {
        data.GetDataTree<IGH_Goo>(2, out var storeys);
        data.GetDataTree<GH_Number>(3, out var thickness);
        data.GetDataTree<GH_Number>(4, out var height);
        data.GetDataTree<GH_Number>(5, out var baseZ);
        data.GetDataTree<GH_String>(6, out var justification);
        data.GetDataTree<GH_String>(7, out var names);
        var join = One<GH_Boolean>(data, 8, "Join")?.Value ?? true;
        SolveCurves(data, "create-walls", "wall", "Provide at least one curve.", (item, metres) =>
        {
            var (path, i) = (item.Path, item.Index);
            var slot = new WallSlot(item.Curve, Storey(Aligned(storeys, path, i)), Metres(thickness, path, i, 0.2, metres), Metres(height, path, i, 3.0, metres),
                Metres(baseZ, path, i, 0.0, metres), Text(justification, path, i, "center").Trim().ToLowerInvariant(), Text(names, path, i, "Wall"));
            if (slot.Justification is not ("center" or "left" or "right")) throw new ArgumentException($"Justification must be center, left or right, not '{slot.Justification}'.");
            if (!(slot.Thickness > 0) || !(slot.Height > 0)) throw new ArgumentException("Thickness and Height must be positive.");
            return (slot, Key(item, slot.Storey, slot.Thickness, slot.Height, slot.BaseZ, slot.Justification, slot.Name));
        }, s => s with { Curve = s.Curve.DuplicateCurve() }, s => s.Curve, (run, slots, warnings) => Create(run, slots, join, warnings), join ? "join\n" : "");
    }

    private sealed record Wall(int Index, ulong Id, ulong Storey, IfcPlanPoint Start, IfcPlanPoint End);

    /// <summary>One wall per straight segment (a null GlobalId where a curve or segment was refused), then the joins.</summary>
    private static BimOutcome Create(BimRun run, IReadOnlyList<WallSlot> slots, bool join, List<string> warnings)
    {
        var guids = new List<string?>();
        var status = new List<string>();
        void Refused(string item, string problem) { status.Add(Refuse(warnings, item, problem)); guids.Add(null); }
        var walls = new List<Wall>();
        for (var i = 0; i < slots.Count; i++)
        {
            run.Progress("Creating walls", i, slots.Count);
            var slot = slots[i];
            var (lines, problems) = BimCurves.Segments(slot.Curve, run.Settings.Tolerance);
            foreach (var problem in problems) Refused($"Curve {i}", problem);
            if (lines.Count == 0 && problems.Count == 0) Refused($"Curve {i}", "no straight segment longer than the tolerance");
            var (storey, toLocal) = run.Storey(slot.Storey);
            for (var k = 0; k < lines.Count; k++)
            {
                var start = run.Plan(lines[k].From, toLocal);
                var end = run.Plan(lines[k].To, toLocal);
                try
                {
                    var id = run.Copy.CreateStraightWall(storey, start, end, run.Length(slot.Thickness), run.Length(slot.Height), slot.Name, run.Length(slot.BaseZ),
                        slot.Justification, run.Entropy("create_straight_wall", $"{i}/{k}"), cancellationToken: run.Token).Id("wall_id");
                    walls.Add(new(walls.Count, id, storey, start, end));
                    guids.Add(run.GlobalId(id));
                    status.Add("created");
                }
                catch (Exception problem) when (Refusable(problem))
                {
                    Refused($"Curve {i} segment {k}", Problem(problem));
                }
            }
        }
        var joins = 0;
        var parallel = 0;
        if (join && walls.Count > 1)
        {
            run.Report("Joining walls");
            // Loose CAD corners: at least 2 mm, in project units.
            var near = Math.Max(run.Settings.Tolerance * Authoring.Metres(run.Settings.Units), JoinFloorMetres) / run.ProjectMetres;
            foreach (var (a, b) in Meeting(walls, near, () => parallel++))
            {
                try
                {
                    run.Copy.JoinWalls(a.Id, b.Id, "auto", run.Entropy("join_walls", $"join {a.Index}/{b.Index}"), cancellationToken: run.Token);
                    joins++;
                }
                catch (Exception problem) when (problem is IfcEditException or InvalidOperationException)
                {
                    warnings.Add($"Walls {a.Index} and {b.Index} meet but were not joined: {Problem(problem)}");
                }
            }
        }
        return new(guids.ToArray(), status.ToArray(), walls.Count,
            $"Created {ModelText.Count(walls.Count, "wall")} from {ModelText.Count(slots.Count, "curve")} · joined {ModelText.Count(joins, "pair")}",
            parallel > 0 ? $"\nNot joined: {ModelText.Count(parallel, "meeting pair")} under 15° apart (near-parallel walls cannot be mitred)." : "");
    }

    /// <summary>The smallest distance, in metres, at which wall ends count as meeting.</summary>
    internal const double JoinFloorMetres = 0.002;

    /// <summary>Pairs of walls on one storey whose ends meet (corners) or whose end touches the other's
    /// side (tees), in plan. Near-parallel pairs (under 15°), which a join cannot mitre, are skipped and
    /// counted through <paramref name="skippedParallel"/>.</summary>
    private static IEnumerable<(Wall A, Wall B)> Meeting(List<Wall> walls, double tolerance, Action skippedParallel)
    {
        static Point3d P(IfcPlanPoint p) => new(p.X, p.Y, 0);
        for (var i = 0; i < walls.Count; i++)
            for (var j = i + 1; j < walls.Count; j++)
            {
                var (a, b) = (walls[i], walls[j]);
                if (a.Storey != b.Storey) continue;
                var u = P(a.End) - P(a.Start); var v = P(b.End) - P(b.Start);
                u.Unitize(); v.Unitize();
                var meets = new[] { a.Start, a.End }.Any(p => BimCurves.Distance(P(p), P(b.Start), P(b.End)) <= tolerance) ||
                    new[] { b.Start, b.End }.Any(p => BimCurves.Distance(P(p), P(a.Start), P(a.End)) <= tolerance);
                if (!meets) continue;
                if (Math.Abs(u.X * v.Y - u.Y * v.X) < Math.Sin(Math.PI / 12)) { skippedParallel(); continue; }
                yield return (a, b);
            }
    }
}
