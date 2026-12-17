using System.Text.Json;
using Rhino.Geometry;

namespace SlopIfc.Rhino;

/// <summary>One owned analytic record. Loops are outer first, then holes. No model or GH dependency.</summary>
public sealed record RhinoAnalyticRecord(string Kind, string Source, string Reference, bool Uncut,
    string Status, IReadOnlyList<Curve> Curves, IReadOnlyList<Brep> Breps, Plane? Plane,
    double? Length, double? Area, double? Volume) : IDisposable
{
    public void Dispose() { foreach (var c in Curves) c.Dispose(); foreach (var b in Breps) b.Dispose(); }
}

public static class AnalyticGeometryConverter
{
    /// <summary>World metres to document units, then optionally inverse Geometry's World transform.
    /// Only rigid World transforms are accepted: lengths/areas/volumes retain their physical meaning.</summary>
    public static RhinoAnalyticRecord Convert(JsonElement record, double metresToUnits = 1,
        Transform? worldFromModel = null, double tolerance = 0.001, CancellationToken token = default)
    {
        if (!double.IsFinite(metresToUnits) || metresToUnits <= 0) throw new ArgumentOutOfRangeException(nameof(metresToUnits));
        if (!double.IsFinite(tolerance) || tolerance <= 0) throw new ArgumentOutOfRangeException(nameof(tolerance));
        var display = DisplayTransform(metresToUnits, worldFromModel);
        token.ThrowIfCancellationRequested();
        var kind = Text(record, "kind"); var source = Text(record, "source");
        var reference = Text(record, "reference");
        // Include source identity even for authored records and grid metadata in the visible provenance.
        reference = string.Join("; ", new[] { reference, Text(record, "representation_identifier"),
            Text(record, "representation_type"), Text(record, "source_item_id") is { Length: > 0 } id ? "#" + id : "",
            Text(record, "role"), Text(record, "tag") }.Where(s => s.Length > 0));
        var status = Text(record, "status"); var reason = Text(record, "reason");
        var curves = new List<Curve>(); var breps = new List<Brep>(); Plane? plane = null;
        var uncut = record.TryGetProperty("uncut", out var u) && u.ValueKind == JsonValueKind.True;
        RhinoAnalyticRecord Result(string s, double? length = null, double? area = null, double? volume = null) =>
            new(kind, source, reference, uncut, s, curves.AsReadOnly(), breps.AsReadOnly(), plane, length, area, volume);
        if (status != "complete")
        {
            var measurementOnly = Text(record, "reference") == "polyhedron" && record.TryGetProperty("solid", out var solid) && solid.ValueKind == JsonValueKind.False;
            return Result(status + (reason.Length > 0 ? ": " + reason : ""),
                area: measurementOnly ? SafeScaled("area", 2) : null, volume: measurementOnly ? SafeScaled("volume", 3) : null);
        }
        try
        {
            if (Has(record, "curve")) curves.Add(ReadCurve(record.GetProperty("curve"), token));
            if (Has(record, "outline"))
            {
                var outline = record.GetProperty("outline");
                curves.Add(ReadCurve(outline.GetProperty("outer"), token));
                foreach (var inner in outline.GetProperty("inner").EnumerateArray()) curves.Add(ReadCurve(inner, token));
            }
            // Convert before Rhino topology operations so tolerance is always in document units.
            foreach (var curve in curves) if (!curve.Transform(display)) throw new InvalidDataException("curve transform failed");
            var planeIssue = "";
            if (Has(record, "frame") || Has(record, "outline_plane"))
            {
                var f = record.GetProperty(Has(record, "outline_plane") ? "outline_plane" : "frame");
                var x = Vector(f, "x_axis"); var y = Vector(f, "y_axis"); var z = Vector(f, "z_axis");
                if (!Orthonormal(x, y, z)) planeIssue = "unsupported frame: skew or mirrored basis";
                else
                {
                    var p = new Plane(Point(f, "origin"), x, y);
                    if (!p.Transform(display)) throw new InvalidDataException("plane transform failed");
                    plane = p;
                }
                if (kind == "box")
                {
                    var d = Numbers(record.GetProperty("dimensions"));
                    if (d.Length != 3 || d.Any(v => v <= 0)) throw new InvalidDataException("invalid box dimensions");
                    using var box = new Box(Plane.WorldXY, new Interval(0, d[0]), new Interval(0, d[1]), new Interval(0, d[2])).ToBrep();
                    var basis = Transform.Identity; var o = Point(f, "origin");
                    basis.M00 = x.X; basis.M10 = x.Y; basis.M20 = x.Z;
                    basis.M01 = y.X; basis.M11 = y.Y; basis.M21 = y.Z;
                    basis.M02 = z.X; basis.M12 = z.Y; basis.M22 = z.Z;
                    basis.M03 = o.X; basis.M13 = o.Y; basis.M23 = o.Z;
                    var b = box.DuplicateBrep(); breps.Add(b);
                    if (!b.Transform(display * basis) || !b.IsValid || !b.IsSolid) throw new InvalidDataException("invalid box basis");
                    if (b.SolidOrientation == BrepSolidOrientation.Inward) b.Flip();
                }
            }
            if (kind == "outline" && curves.Count > 0)
            {
                var caps = Brep.CreatePlanarBreps(curves, tolerance);
                if (caps is null || caps.Length == 0) throw new InvalidDataException("outline cap failed");
                breps.AddRange(caps);
            }
            if (kind == "prism")
            {
                if (Text(record, "reference") == "polyhedron")
                {
                    breps.Add(ReadPolyhedron(record, display, tolerance, token));
                }
                else
                {
                    if (curves.Count == 0) throw new InvalidDataException("prism outline absent");
                    var height = Number(record, "height") ?? throw new InvalidDataException("prism height absent");
                    if (height <= 0) throw new InvalidDataException("invalid prism height");
                    // v1 already returns the lower outline, including profile placement.
                    // Do not move it to base_elevation (the solid frame's elevation).
                    var sweep = new Vector3d(0, 0, height); sweep.Transform(display);
                    breps.Add(IfcSourceBreps.ExtrudeLoops(curves, sweep, tolerance, token.ThrowIfCancellationRequested));
                }
            }
            token.ThrowIfCancellationRequested();
            if (curves.Count == 0 && breps.Count == 0 && plane is null && planeIssue.Length == 0)
                throw new InvalidDataException("record has no supported geometry");
            return Result(planeIssue.Length == 0 ? "complete" : breps.Count > 0 ? "complete; " + planeIssue : planeIssue,
                curves.Count > 0 ? curves.Sum(c => c.GetLength()) : null,
                Scaled("area", 2), Scaled("volume", 3));
        }
        catch (Exception e) when (e is InvalidDataException or ArgumentException or InvalidOperationException or NotSupportedException)
        {
            foreach (var c in curves) c.Dispose(); curves.Clear(); foreach (var b in breps) b.Dispose(); breps.Clear(); plane = null;
            return Result("unsupported: " + e.Message, area: SafeScaled("area", 2), volume: SafeScaled("volume", 3));
        }
        catch { foreach (var c in curves) c.Dispose(); foreach (var b in breps) b.Dispose(); throw; }
        double? Scaled(string field, int power)
        {
            if (Number(record, field) is not { } value) return null;
            var scaled = value * Math.Pow(metresToUnits, power);
            if (!double.IsFinite(scaled)) throw new InvalidDataException("measurement overflow");
            return scaled;
        }
        double? SafeScaled(string field, int power)
        {
            try { return Scaled(field, power); } catch (InvalidDataException) { return null; }
        }
    }

    private static Brep ReadPolyhedron(JsonElement record, Transform display, double tolerance, CancellationToken token)
    {
        if (!record.TryGetProperty("solid", out var solid) || solid.ValueKind != JsonValueKind.True || !Has(record, "faces"))
            throw new InvalidDataException("polyhedron has measurements only; verified faces absent");
        var faces = record.GetProperty("faces");
        if (faces.GetArrayLength() < 4 || faces.GetArrayLength() > 4096) throw new InvalidDataException("polyhedron face limit");
        var parts = new List<Brep>();
        var joinTolerance = tolerance;
        var vertices = 0;
        try
        {
            foreach (var face in faces.EnumerateArray())
            {
                token.ThrowIfCancellationRequested();
                var loops = new List<Curve>();
                try
                {
                    foreach (var loop in new[] { face.GetProperty("outer") }.Concat(face.GetProperty("inner").EnumerateArray()))
                    {
                        var segments = loop.GetProperty("segments");
                        if (!loop.GetProperty("closed").GetBoolean() || segments.GetArrayLength() != 1 || Text(segments[0], "type") != "polyline")
                            throw new InvalidDataException("polyhedron requires closed polygon bounds");
                        vertices += segments[0].GetProperty("points").GetArrayLength() - 1;
                        if (vertices > 65536) throw new InvalidDataException("polyhedron vertex limit");
                        var curve = ReadCurve(loop, token); loops.Add(curve);
                        // Match core closure before scaling. Document tolerance can only
                        // tighten this bound, never authorize a bridge between faces.
                        var bound = ClosureTolerance(loop, new[] { curve });
                        var axis = Vector3d.XAxis; axis.Transform(display);
                        joinTolerance = Math.Min(joinTolerance, bound * axis.Length);
                        if (!curve.Transform(display)) throw new InvalidDataException("face transform failed");
                    }
                    var capped = Brep.CreatePlanarBreps(loops, joinTolerance);
                    if (capped is null) throw new InvalidDataException("polyhedron face cap failed");
                    parts.AddRange(capped);
                    if (capped.Length != 1 || !capped[0].IsValid) throw new InvalidDataException("polyhedron face is not a single planar region");
                    if (!loops[0].TryGetPlane(out var plane)) throw new InvalidDataException("nonplanar polyhedron face");
                    if (loops[0].ClosedCurveOrientation(plane) == CurveOrientation.Clockwise) plane.Flip();
                    if (capped[0].Faces[0].TryGetPlane(out var capPlane) && capPlane.Normal * plane.Normal < 0) capped[0].Flip();
                }
                finally { foreach (var loop in loops) loop.Dispose(); }
            }
            var joined = Brep.JoinBreps(parts, joinTolerance);
            if (joined is null) throw new InvalidDataException("polyhedron face join failed");
            try
            {
                if (joined.Length != 1 || !joined[0].IsValid || !joined[0].IsSolid)
                    throw new InvalidDataException("polyhedron did not form one closed solid");
                var result = joined[0].DuplicateBrep();
                if (result.SolidOrientation == BrepSolidOrientation.Inward) result.Flip();
                return result;
            }
            finally { foreach (var b in joined) b.Dispose(); }
        }
        finally { foreach (var part in parts) part.Dispose(); }
    }

    public static Transform DisplayTransform(double scale, Transform? world)
    {
        if (!double.IsFinite(scale) || scale <= 0) throw new ArgumentOutOfRangeException(nameof(scale));
        var inverse = Transform.Identity;
        if (world is { } w && (!w.IsValid || !w.IsAffine || w.RigidType != TransformRigidType.Rigid || !w.TryGetInverse(out inverse)))
            throw new ArgumentException("World from model must be an invertible, orientation-preserving rigid transform from Geometry.");
        return inverse * Transform.Scale(Point3d.Origin, scale);
    }

    private static bool Orthonormal(Vector3d x, Vector3d y, Vector3d z) =>
        Math.Abs(x.Length - 1) < 1e-9 && Math.Abs(y.Length - 1) < 1e-9 && Math.Abs(z.Length - 1) < 1e-9 &&
        Math.Abs(x * y) < 1e-9 && Math.Abs(y * z) < 1e-9 && Math.Abs(z * x) < 1e-9 && Vector3d.CrossProduct(x, y) * z > 1 - 1e-9;

    public static Curve ReadCurve(JsonElement curve, CancellationToken token = default)
    {
        var segments = new List<Curve>();
        try
        {
            foreach (var s in curve.GetProperty("segments").EnumerateArray())
            {
                token.ThrowIfCancellationRequested();
                Curve c;
                switch (Text(s, "type"))
                {
                    case "line": c = new LineCurve(Point(s, "a"), Point(s, "b")); break;
                    case "polyline": c = new PolylineCurve(s.GetProperty("points").EnumerateArray().Select(Point)); break;
                    case "circle": case "arc": case "ellipse":
                        var normal = Vector(s, "normal"); var x = Vector(s, "x_axis");
                        if (!normal.Unitize() || !x.Unitize() || Math.Abs(normal * x) > 1e-9) throw new InvalidDataException("invalid conic frame");
                        var y = Vector3d.CrossProduct(normal, x); var origin = Point(s, "centre");
                        var start = Number(s, "start") ?? 0; var sweep = Number(s, "sweep") ?? 0;
                        var rx = Number(s, "radius") ?? 0; var ry = Number(s, "radius_y") ?? rx;
                        if (rx <= 0 || ry <= 0 || sweep == 0 || Math.Abs(sweep) > 2 * Math.PI + 1e-10) throw new InvalidDataException("invalid conic bounds");
                        var signedY = Math.Sign(sweep) * (-Math.Sin(start) * x + Math.Cos(start) * y);
                        var arcPlane = new Plane(origin, Math.Cos(start) * x + Math.Sin(start) * y, signedY);
                        var arc = new Arc(arcPlane, Text(s, "type") == "ellipse" ? 1 : rx, Math.Min(Math.Abs(sweep), 2 * Math.PI));
                        if (!arc.IsValid) throw new InvalidDataException("invalid arc");
                        c = new ArcCurve(arc);
                        if (Text(s, "type") == "ellipse")
                        {
                            using var circular = c; c = circular.ToNurbsCurve();
                            if (!c.Transform(Transform.Scale(new Plane(origin, x, y), rx, ry, 1))) { c.Dispose(); throw new InvalidDataException("ellipse transform failed"); }
                        }
                        break;
                    default: throw new InvalidDataException("unsupported exact segment");
                }
                segments.Add(c);
                if (!c.IsValid) throw new InvalidDataException("invalid exact curve");
            }
            if (segments.Count == 0) throw new InvalidDataException("empty curve");
            // Match analytic/curves.zig closureTolerance over the whole feature,
            // before Rhino's Append can adjust adjoining endpoints.
            var closureTolerance = ClosureTolerance(curve, segments);
            for (var i = 1; i < segments.Count; i++)
                if (segments[i - 1].PointAtEnd.DistanceTo(segments[i].PointAtStart) > closureTolerance)
                    throw new InvalidDataException("disconnected composite curve");
            var closed = curve.GetProperty("closed").GetBoolean();
            if (closed && segments[^1].PointAtEnd.DistanceTo(segments[0].PointAtStart) > closureTolerance)
                throw new InvalidDataException("record marked closed has an open exact curve");
            Curve result;
            if (segments.Count == 1) { result = segments[0]; segments.Clear(); }
            else
            {
                var composite = new PolyCurve();
                try
                {
                    foreach (var segment in segments)
                    {
                        if (!composite.Append(segment)) throw new InvalidDataException("composite append failed");
                    }
                    result = composite;
                }
                catch { composite.Dispose(); throw; }
            }
            if (closed && !result.IsClosed && !result.MakeClosed(closureTolerance))
            {
                result.Dispose(); throw new InvalidDataException("record marked closed has an open exact curve");
            }
            return result;
        }
        finally { foreach (var segment in segments) segment.Dispose(); }
    }

    private static double ClosureTolerance(JsonElement curve, IReadOnlyList<Curve> segments)
    {
        var origin = segments[0].PointAtStart;
        double feature = 0, magnitude = 0;
        foreach (var segment in segments)
            foreach (var p in new[] { segment.PointAtStart, segment.PointAtEnd })
            {
                feature = Math.Max(feature, origin.DistanceTo(p));
                magnitude = Math.Max(magnitude, Math.Max(Math.Abs(p.X), Math.Max(Math.Abs(p.Y), Math.Abs(p.Z))));
            }
        foreach (var segment in curve.GetProperty("segments").EnumerateArray())
        {
            if (Has(segment, "points"))
                foreach (var p in segment.GetProperty("points").EnumerateArray()) feature = Math.Max(feature, origin.DistanceTo(Point(p)));
            feature = Math.Max(feature, 2 * Math.Max(Number(segment, "radius") ?? 0, Number(segment, "radius_y") ?? 0));
        }
        return (double.IsFinite(feature) ? 1e-7 * feature : 0) + 64 * 2.220446049250313e-16 * magnitude;
    }

    private static bool Has(JsonElement e, string key) => e.TryGetProperty(key, out var v) && v.ValueKind != JsonValueKind.Null;
    private static string Text(JsonElement e, string key) => e.TryGetProperty(key, out var v) && v.ValueKind != JsonValueKind.Null ? v.ToString() : "";
    private static double? Number(JsonElement e, string key) => Has(e, key) ? Finite(e.GetProperty(key).GetDouble()) : null;
    private static double Finite(double d) => double.IsFinite(d) ? d : throw new InvalidDataException("nonfinite analytic coordinate or measure");
    private static double[] Numbers(JsonElement e) => e.EnumerateArray().Select(v => Finite(v.GetDouble())).ToArray();
    private static Point3d Point(JsonElement e) { var a = Numbers(e); if (a.Length != 3) throw new InvalidDataException("invalid point"); return new(a[0], a[1], a[2]); }
    private static Point3d Point(JsonElement e, string key) => Point(e.GetProperty(key));
    private static Vector3d Vector(JsonElement e, string key) { var p = Point(e, key); return new(p.X, p.Y, p.Z); }
}
