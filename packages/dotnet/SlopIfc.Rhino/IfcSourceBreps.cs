using Rhino.Geometry;

namespace SlopIfc.Rhino;

internal sealed partial class IfcSourceBreps
{
    private readonly IfcSourceReader r;
    private readonly IfcSourceCurves curves;
    private readonly IfcSourceProfiles profiles;
    private readonly double tolerance;
    private int sourceFaces;
    private readonly Func<Func<Brep>, Brep> booleanOperation;
    private readonly Action booleanCheck;
    private readonly HashSet<ulong> active = [];
    private int visits;
    internal bool UsedBooleans { get; private set; }
    internal IfcSourceBreps(IfcSourceReader reader, double sourceTolerance, Func<Func<Brep>, Brep>? booleanOperation = null, Action? booleanCheck = null)
    {
        r = reader; tolerance = sourceTolerance;
        curves = new(r, tolerance); profiles = new(r, curves, tolerance);
        this.booleanOperation = booleanOperation ?? (operation => operation());
        this.booleanCheck = booleanCheck ?? r.Check;
    }
    internal Brep Read(IfcEntityRef item)
    {
        r.Check();
        sourceFaces = 0;
        visits = 0; UsedBooleans = false;
        return Solid(item, 0);
    }
    private Brep Solid(IfcEntityRef item, int depth)
    {
        r.Check();
        if (depth > 32 || ++visits > 4096 || !active.Add(item.ExpressId))
            throw IfcSourceReader.Unsupported("solid graph depth/cycle/size limit");
        try
        {
            return IfcSourceReader.Type(item) switch
            {
                "IFCEXTRUDEDAREASOLID" or "IFCEXTRUDEDAREASOLIDTAPERED" => Extrude(item),
                "IFCFACETEDBREP" or "IFCFACETEDBREPWITHVOIDS" => Faceted(item),
                "IFCSHELLBASEDSURFACEMODEL" or "IFCFACEBASEDSURFACEMODEL" => SurfaceModel(item),
                "IFCPOLYGONALFACESET" or "IFCTRIANGULATEDFACESET" => FaceSet(item),
                "IFCBOOLEANRESULT" or "IFCBOOLEANCLIPPINGRESULT" => Boolean(item, depth),
                "IFCCSGSOLID" => Solid(r.Required(item, "TreeRootExpression"), depth + 1),
                "IFCBLOCK" or "IFCRECTANGULARPYRAMID" or "IFCRIGHTCIRCULARCONE" or "IFCRIGHTCIRCULARCYLINDER" or "IFCSPHERE" => Primitive(item),
                "IFCREVOLVEDAREASOLID" or "IFCREVOLVEDAREASOLIDTAPERED" => Revolve(item),
                "IFCSWEPTDISKSOLID" or "IFCSWEPTDISKSOLIDPOLYGONAL" => Disk(item),
                "IFCSURFACECURVESWEPTAREASOLID" or "IFCFIXEDREFERENCESWEPTAREASOLID" => CurveSweep(item),
                _ => throw IfcSourceReader.Unsupported("unsupported item: " + item.TypeName),
            };
        }
        finally { active.Remove(item.ExpressId); }
    }
    private Brep Extrude(IfcEntityRef item)
    {
        var bottom = profiles.Read(r.Required(item, "SweptArea"));
        var top = new List<Curve>(); var parts = new List<Brep>();
        try
        {
            var depth = r.Number(item, "Depth");
            if (depth <= 0) throw IfcSourceReader.Unsupported("invalid extrusion depth");
            var sweep = r.Direction(r.Ref(item, "ExtrudedDirection"), Vector3d.ZAxis) * depth;
            if (Math.Abs(sweep.Z) <= tolerance) throw IfcSourceReader.Unsupported("degenerate extrusion direction");
            var tapered = IfcSourceReader.Type(item) == "IFCEXTRUDEDAREASOLIDTAPERED";
            // Rhino's extrusion builder makes the caps and side topology together.
            // Avoid creating/joining one surface per segment for the common case.
            // Keep the general path for voids, disconnected profiles and oblique/tapered sweeps.
            var bounds = bottom.Count == 1 ? bottom[0].GetBoundingBox(true) : BoundingBox.Empty;
            if (!tapered && bottom.Count == 1 && sweep.X == 0 && sweep.Y == 0 && bounds.Min.Z == 0 && bounds.Max.Z == 0)
            {
                using var extrusion = Extrusion.Create(bottom[0], Plane.WorldXY, sweep.Z, true);
                var fast = extrusion?.ToBrep(true);
                if (fast is not null)
                {
                    try
                    {
                        if (fast.IsValid && fast.IsSolid && fast.Transform(r.Axis(r.Ref(item, "Position"))))
                        { Outward(fast); var owned = fast; fast = null; return owned; }
                    }
                    finally { fast?.Dispose(); }
                }
            }
            if (!tapered && bottom.Count > 1)
            {
                var exact = ExtrudeLoops(bottom, sweep, tolerance, r.Check, allowDisconnected: true);
                try
                {
                    if (!exact.Transform(r.Axis(r.Ref(item, "Position")))) throw IfcSourceReader.Unsupported("item position failed");
                    Outward(exact); return exact;
                }
                catch { exact.Dispose(); throw; }
            }
            if (tapered) top.AddRange(profiles.Read(r.Required(item, "EndSweptArea")));
            else top.AddRange(bottom.Select(c => c.DuplicateCurve()));
            if (bottom.Count != top.Count) throw IfcSourceReader.Unsupported("tapered profile loop mismatch");
            foreach (var c in top) c.Translate(sweep);
            AddCaps(bottom); AddCaps(top);
            for (var i = 0; i < bottom.Count; i++)
            {
                r.Check();
                if (tapered)
                {
                    var sides = Brep.CreateFromLoft([bottom[i], top[i]], Point3d.Unset, Point3d.Unset, LoftType.Straight, false);
                    if (sides is null || sides.Length == 0) throw IfcSourceReader.Unsupported("tapered loft failed");
                    parts.AddRange(sides);
                    foreach (var b in sides) b.Faces.SplitKinkyFaces(1e-8, true);
                }
                else
                {
                    var segments = bottom[i].DuplicateSegments();
                    try
                    {
                        foreach (var segment in segments)
                        {
                            r.Check();
                            using var surface = Surface.CreateExtrusion(segment, sweep);
                            var side = surface?.ToBrep() ?? throw IfcSourceReader.Unsupported("extrusion surface failed");
                            parts.Add(side);
                        }
                    }
                    finally { foreach (var segment in segments) segment.Dispose(); }
                }
            }
            var result = Join(parts);
            try
            {
                if (!result.IsSolid) throw IfcSourceReader.Unsupported("extrusion is not closed");
                if (!result.Transform(r.Axis(r.Ref(item, "Position")))) throw IfcSourceReader.Unsupported("item position failed");
                Outward(result); return result;
            }
            catch { result.Dispose(); throw; }
        }
        finally { foreach (var c in bottom) c.Dispose(); foreach (var c in top) c.Dispose(); foreach (var b in parts) b.Dispose(); }
        void AddCaps(IEnumerable<Curve> loops)
        {
            r.Check();
            var caps = Brep.CreatePlanarBreps(loops, tolerance);
            if (caps is null || caps.Length == 0) throw IfcSourceReader.Unsupported("profile cap failed");
            parts.AddRange(caps);
        }
    }
    private Brep Faceted(IfcEntityRef item)
    {
        var shells = new List<Brep>();
        try
        {
            shells.Add(Shell(r.Required(item, "Outer")));
            Outward(shells[0]);
            foreach (var shell in r.Refs(item, "Voids"))
            {
                r.Check();
                var inner = Shell(shell); shells.Add(inner);
                Outward(inner); inner.Flip();
            }
            return Merge(shells);
        }
        finally { foreach (var b in shells) b.Dispose(); }
    }
    private Brep SurfaceModel(IfcEntityRef item)
    {
        var parts = new List<Brep>();
        try
        {
            foreach (var shell in r.Refs(item, IfcSourceReader.Type(item) == "IFCSHELLBASEDSURFACEMODEL" ? "SbsmBoundary" : "FbsmFaces"))
            {
                r.Check();
                if (parts.Count >= 4096) throw IfcSourceReader.Unsupported("source shell limit");
                if (IfcSourceReader.Type(shell) is not ("IFCOPENSHELL" or "IFCCLOSEDSHELL" or "IFCCONNECTEDFACESET"))
                    throw IfcSourceReader.Unsupported("unsupported surface shell: " + shell.TypeName);
                parts.Add(Shell(shell, false));
            }
            var result = Join(parts); Outward(result); return result;
        }
        finally { foreach (var part in parts) part.Dispose(); }
    }
    private Brep Shell(IfcEntityRef shell, bool requireClosed = true)
    {
        var parts = new List<Brep>();
        try
        {
            foreach (var face in r.Refs(shell, "CfsFaces"))
            {
                r.Check();
                if (++sourceFaces > 4096) throw IfcSourceReader.Unsupported("source face limit");
                var bounds = r.Refs(face, "Bounds").OrderByDescending(b => IfcSourceReader.Type(b) == "IFCFACEOUTERBOUND").ToArray();
                var loops = new List<Curve>();
                try
                {
                    foreach (var bound in bounds)
                    {
                        var loop = r.Required(bound, "Bound");
                        if (IfcSourceReader.Type(loop) != "IFCPOLYLOOP") throw IfcSourceReader.Unsupported("unsupported face loop: " + loop.TypeName);
                        var points = r.Refs(loop, "Polygon").Select(r.Point).ToArray();
                        if (!r.Bool(bound, "Orientation")) Array.Reverse(points);
                        loops.Add(Closed(points));
                    }
                    parts.Add(Face(loops));
                }
                finally { foreach (var c in loops) c.Dispose(); }
            }
            var result = Join(parts);
            if (requireClosed && !result.IsSolid) { result.Dispose(); throw IfcSourceReader.Unsupported("source shell is not closed"); }
            return result;
        }
        finally { foreach (var b in parts) b.Dispose(); }
    }
    private Brep FaceSet(IfcEntityRef item)
    {
        var points = curves.Points(r.Required(item, "Coordinates"));
        var pn = r.Numbers(item, "PnIndex");
        var parts = new List<Brep>();
        try
        {
            if (IfcSourceReader.Type(item) == "IFCTRIANGULATEDFACESET")
            {
                var count = r.Count(item, "CoordIndex");
                if (count > 4096) throw IfcSourceReader.Unsupported("source face limit");
                for (ulong i = 0; i < (ulong)count; i++)
                {
                    if (++sourceFaces > 4096) throw IfcSourceReader.Unsupported("source face limit");
                    using var loop = Loop(r.Numbers(item, "CoordIndex", i));
                    parts.Add(Face([loop]));
                }
            }
            else foreach (var face in r.Refs(item, "Faces"))
            {
                if (++sourceFaces > 4096) throw IfcSourceReader.Unsupported("source face limit");
                var loops = new List<Curve>();
                try
                {
                    loops.Add(Loop(r.Numbers(face, "CoordIndex")));
                    for (ulong i = 0; i < (ulong)r.Count(face, "InnerCoordIndices"); i++) loops.Add(Loop(r.Numbers(face, "InnerCoordIndices", i)));
                    parts.Add(Face(loops));
                }
                finally { foreach (var c in loops) c.Dispose(); }
            }
            var result = Join(parts); Outward(result); return result;
        }
        finally { foreach (var b in parts) b.Dispose(); }
        Curve Loop(double[] indices) => Closed(indices.Select(i =>
        {
            if (pn.Length > 0)
            {
                if (i < 1 || i > pn.Length || i != Math.Truncate(i)) throw IfcSourceReader.Unsupported("invalid PnIndex");
                i = pn[(int)i - 1];
            }
            return IfcSourceCurves.Index(points, i);
        }).ToArray());
    }
    private Curve Closed(Point3d[] points)
    {
        if (points.Length < 3) throw IfcSourceReader.Unsupported("short source polygon");
        return new PolylineCurve(points[0].DistanceTo(points[^1]) <= tolerance ? points : points.Concat([points[0]]));
    }
    private Brep Face(IReadOnlyList<Curve> loops)
    {
        r.Check();
        if (loops.Count == 0 || loops.Any(c => !c.IsClosed || !c.IsPlanar(tolerance))) throw IfcSourceReader.Unsupported("nonplanar/invalid source face");
        // Source triangles and strictly planar convex quads need no trim solver.
        // Concave polygons, holes and near-planar quads retain the general path.
        if (loops.Count == 1 && loops[0].TryGetPolyline(out var polygon) && polygon.Count is 4 or 5)
        {
            var normal = Vector3d.CrossProduct(polygon[1]-polygon[0], polygon[2]-polygon[1]);
            if (normal.Unitize())
            {
                var convex = polygon.Count == 4 ||
                    (Math.Abs((polygon[3]-polygon[0])*normal) <= 1e-12 * Math.Max(1, polygon.BoundingBox.Diagonal.Length) &&
                     Enumerable.Range(0,4).All(i => Vector3d.CrossProduct(polygon[(i+1)%4]-polygon[i], polygon[(i+2)%4]-polygon[(i+1)%4])*normal > 0));
                if (convex)
                {
                    var simple = polygon.Count == 4
                        ? Brep.CreateFromCornerPoints(polygon[0],polygon[1],polygon[2],tolerance)
                        : Brep.CreateFromCornerPoints(polygon[0],polygon[1],polygon[2],polygon[3],tolerance);
                    if (simple is not null)
                    {
                        if (simple.IsValid) return simple;
                        simple.Dispose();
                    }
                }
            }
        }
        var faces = Brep.CreatePlanarBreps(loops, tolerance);
        if (faces is null || faces.Length != 1)
        {
            if (faces is not null) foreach (var b in faces) b.Dispose();
            throw IfcSourceReader.Unsupported("source face trim failed");
        }
        // Preserve authored outer-loop winding, including cavity shells.
        if (loops[0].TryGetPlane(out var plane) && loops[0].ClosedCurveOrientation(plane) == CurveOrientation.Clockwise) plane.Flip();
        if (faces[0].Faces[0].TryGetPlane(out var facePlane) && facePlane.Normal * plane.Normal < 0) faces[0].Flip();
        return faces[0];
    }
    private Brep Join(IReadOnlyList<Brep> parts)
    {
        r.Check();
        if (parts.Count == 0) throw IfcSourceReader.Unsupported("empty source geometry");
        var joined = Brep.JoinBreps(parts, tolerance);
        if (joined is null || joined.Length == 0) throw IfcSourceReader.Unsupported("source face join failed");
        try { return Merge(joined); }
        finally { foreach (var b in joined) b.Dispose(); }
    }
    private static Brep Merge(IReadOnlyList<Brep> parts)
    {
        var result = new Brep();
        try { foreach (var part in parts) result.Append(part); return result; }
        catch { result.Dispose(); throw; }
    }
    internal static void Outward(Brep b) { if (b.IsSolid && b.SolidOrientation == BrepSolidOrientation.Inward) b.Flip(); }
}
