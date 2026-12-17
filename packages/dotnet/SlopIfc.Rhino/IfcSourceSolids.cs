using Rhino.Geometry;

namespace SlopIfc.Rhino;

internal sealed partial class IfcSourceBreps
{
    private static bool IsHalfSpace(IfcEntityRef item) => IfcSourceReader.Type(item) is "IFCHALFSPACESOLID" or "IFCPOLYGONALBOUNDEDHALFSPACE";

    private Brep Boolean(IfcEntityRef item, int depth)
    {
        UsedBooleans = true;
        return booleanOperation(() =>
        {
            var op = r.Value(item, "Operator")?.Text.Trim('.').ToUpperInvariant();
            if (op is not ("DIFFERENCE" or "UNION" or "INTERSECTION"))
                throw IfcSourceReader.Unsupported("boolean failed: unsupported operator");
            var first = r.Required(item, "FirstOperand"); var second = r.Required(item, "SecondOperand");
            if (IsHalfSpace(first))
            {
                // Only intersection with a finite solid has a bounded answer.
                if (op != "INTERSECTION" || IsHalfSpace(second))
                    throw IfcSourceReader.Unsupported("boolean failed: unbounded first operand");
                using var finite = Solid(second, depth + 1);
                using var half = HalfSpace(first, finite.GetBoundingBox(true));
                return BooleanResult(finite, half, op);
            }
            using var a = Solid(first, depth + 1);
            if (IsHalfSpace(second) && op == "UNION")
                throw IfcSourceReader.Unsupported("boolean failed: unbounded union");
            using var b = IsHalfSpace(second) ? HalfSpace(second, a.GetBoundingBox(true)) : Solid(second, depth + 1);
            return BooleanResult(a, b, op);
        });
    }

    private Brep BooleanResult(Brep a, Brep b, string op)
    {
        booleanCheck();
        if (!a.IsValid || !a.IsSolid || !b.IsValid || !b.IsSolid)
            throw IfcSourceReader.Unsupported("boolean failed: invalid operand solid");
        Outward(a); Outward(b);
        var ab = a.GetBoundingBox(true); var bb = b.GetBoundingBox(true);
        if (op == "DIFFERENCE" && Enumerable.Range(0,3).Any(i=>ab.Min[i]>bb.Max[i]+tolerance || bb.Min[i]>ab.Max[i]+tolerance))
            return a.DuplicateBrep();
        var result = op switch
        {
            "DIFFERENCE" => Brep.CreateBooleanDifference(a, b, tolerance),
            "UNION" => Brep.CreateBooleanUnion([a, b], tolerance),
            _ => Brep.CreateBooleanIntersection(a, b, tolerance),
        };
        try
        {
            booleanCheck();
            if (result is null || result.Length != 1 || !result[0].IsValid || !result[0].IsSolid)
                throw IfcSourceReader.Unsupported("boolean failed: invalid/empty/disconnected " + op.ToLowerInvariant());
            Outward(result[0]); var owned = result[0]; result = null; return owned;
        }
        finally { if (result is not null) foreach (var b0 in result) b0.Dispose(); }
    }

    private Brep HalfSpace(IfcEntityRef item, BoundingBox operand)
    {
        var surface = r.Required(item, "BaseSurface");
        if (IfcSourceReader.Type(surface) != "IFCPLANE")
            throw IfcSourceReader.Unsupported("boolean failed: unsupported half-space surface: " + surface.TypeName);
        var frame = r.Axis(r.Required(surface, "Position"));
        if (!frame.TryGetInverse(out var inverse) || !operand.IsValid)
            throw IfcSourceReader.Unsupported("boolean failed: invalid half-space bounds");
        var local = operand.GetCorners();
        for (var i = 0; i < local.Length; i++) local[i].Transform(inverse);
        var box = new BoundingBox(local);
        // Extend strictly beyond every operand corner. The only cutter face that
        // may touch the operand is the authored plane at z=0. Never use a fixed
        // world-size cube (or the distance from the IFC origin) as a cutter size.
        var pad = Math.Max(operand.Diagonal.Length, tolerance * 100);
        var agreement = r.Value(item, "AgreementFlag")?.Text.Trim('.').ToUpperInvariant();
        if (agreement is not ("T" or "F")) throw IfcSourceReader.Unsupported("boolean failed: invalid AgreementFlag");
        var z = agreement == "T" ? new Interval(Math.Min(box.Min.Z, 0) - pad, 0) : new Interval(0, Math.Max(box.Max.Z, 0) + pad);
        var plane = Plane.WorldXY; plane.Transform(frame);
        var cutter = new Box(plane, new(box.Min.X-pad, box.Max.X+pad), new(box.Min.Y-pad, box.Max.Y+pad), z).ToBrep();
        try
        {
            if (cutter is null || !cutter.IsValid || !cutter.IsSolid)
                throw IfcSourceReader.Unsupported("boolean failed: invalid half-space cutter");
            if (IfcSourceReader.Type(item) == "IFCHALFSPACESOLID") { var owned = cutter; cutter = null; return owned; }
            using var boundary = curves.Curve(r.Required(item, "PolygonalBoundary"));
            if (!boundary.TryGetPolyline(out _) || !boundary.IsClosed ||
                boundary.GetBoundingBox(true).Min.Z != 0 || boundary.GetBoundingBox(true).Max.Z != 0)
                throw IfcSourceReader.Unsupported("boolean failed: invalid polygonal half-space boundary");
            var boundaryFrame = r.Axis(r.Required(item, "Position"));
            if (!boundaryFrame.TryGetInverse(out var boundaryInverse)) throw IfcSourceReader.Unsupported("boolean failed: invalid boundary frame");
            var corners = operand.GetCorners();
            for (var i = 0; i < corners.Length; i++) corners[i].Transform(boundaryInverse);
            var extent = new BoundingBox(corners);
            boundary.Translate(0, 0, extent.Min.Z-pad);
            using var prism = CappedExtrusion([boundary], Vector3d.ZAxis * (extent.Max.Z-extent.Min.Z+2*pad));
            if (!prism.Transform(boundaryFrame)) throw IfcSourceReader.Unsupported("boolean failed: boundary placement failed");
            return BooleanResult(cutter, prism, "INTERSECTION");
        }
        finally { cutter?.Dispose(); }
    }

    private double Positive(IfcEntityRef item, string name)
    {
        var value = r.Number(item, name);
        if (value <= 0) throw IfcSourceReader.Unsupported("invalid " + name);
        return value;
    }

    private Brep Primitive(IfcEntityRef item)
    {
        Brep result;
        switch (IfcSourceReader.Type(item))
        {
            case "IFCBLOCK":
                result = new Box(Plane.WorldXY, new(0, Positive(item,"XLength")), new(0,Positive(item,"YLength")), new(0,Positive(item,"ZLength"))).ToBrep(); break;
            case "IFCSPHERE": result = new Sphere(Point3d.Origin, Positive(item,"Radius")).ToBrep(); break;
            case "IFCRIGHTCIRCULARCYLINDER":
                result = new Cylinder(new Circle(Plane.WorldXY, Positive(item,"Radius")), Positive(item,"Height")).ToBrep(true,true); break;
            case "IFCRIGHTCIRCULARCONE":
                var h = Positive(item,"Height");
                // Rhino's plane origin is the apex; IFC's origin is the base centre.
                result = new Cone(new Plane(new Point3d(0,0,h), -Vector3d.ZAxis), h, Positive(item,"BottomRadius")).ToBrep(true); break;
            default:
                var x = Positive(item,"XLength"); var y = Positive(item,"YLength"); var z = Positive(item,"Height");
                Point3d[] p = [new(0,0,0), new(x,0,0), new(x,y,0), new(0,y,0)];
                var apex = new Point3d(x/2,y/2,z);
                var parts = new List<Brep>();
                try
                {
                    using var bottom = Closed(p); parts.Add(Face([bottom]));
                    for (var i=0;i<4;i++) parts.Add(Brep.CreateFromCornerPoints(p[i],p[(i+1)%4],apex,tolerance)
                        ?? throw IfcSourceReader.Unsupported("primitive pyramid face failed"));
                    result = Join(parts);
                }
                finally { foreach (var part in parts) part.Dispose(); }
                break;
        }
        if (result is null) throw IfcSourceReader.Unsupported("primitive construction failed");
        try
        {
            if (!result.Transform(r.Axis(r.Required(item,"Position")))) throw IfcSourceReader.Unsupported("primitive position failed");
            Outward(result); return result;
        }
        catch { result.Dispose(); throw; }
    }

    private Brep Revolve(IfcEntityRef item)
    {
        var angle = Positive(item,"Angle") * r.AngleScale();
        if (angle > Math.Tau + 1e-10) throw IfcSourceReader.Unsupported("invalid revolution angle");
        angle = Math.Min(angle, Math.Tau);
        var axis = r.Required(item,"Axis");
        var origin = r.Point(r.Required(axis,"Location"));
        var direction = r.Direction(r.Ref(axis,"Axis"),Vector3d.ZAxis);
        var line = new Line(origin,direction);
        var loops = profiles.Read(r.Required(item,"SweptArea"));
        try
        {
            if (IfcSourceReader.Type(item) == "IFCREVOLVEDAREASOLIDTAPERED")
            {
                var end = profiles.Read(r.Required(item,"EndSweptArea"));
                try
                {
                    // A varying profile generally has no surface of revolution.
                    // The identity taper is the exact feasible special case.
                    if (end.Count != loops.Count || end.Where((c,i) => !GeometryBase.GeometryEquals(c,loops[i])).Any())
                        throw IfcSourceReader.Unsupported("unsupported tapered revolution: varying section");
                }
                finally { foreach (var c in end) c.Dispose(); }
            }
            var result = RevolveLoops(loops,line,angle);
            try
            {
                if (!result.Transform(r.Axis(r.Ref(item,"Position")))) throw IfcSourceReader.Unsupported("revolution position failed");
                Outward(result); return result;
            }
            catch { result.Dispose(); throw; }
        }
        finally { foreach (var c in loops) c.Dispose(); }
    }

    private Brep RevolveLoops(IReadOnlyList<Curve> loops, Line line, double angle)
    {
        var parts = new List<Brep>(); var shells = new List<Brep>();
        if (loops.Count==0 || !loops[0].TryGetPlane(out var profilePlane,tolerance))
            throw IfcSourceReader.Unsupported("invalid revolution profile plane");
        try
        {
            foreach (var loop in loops)
            {
                var start = parts.Count;
                var segments = loop.DuplicateSegments();
                try
                {
                    foreach (var segment in segments)
                    {
                        r.Check();
                        if (segment.IsLinear(tolerance) && line.DistanceTo(segment.PointAtStart,false) <= tolerance &&
                            line.DistanceTo(segment.PointAtEnd,false) <= tolerance) continue;
                        using var surface = RevSurface.Create(segment,line,0,angle);
                        parts.Add(surface?.ToBrep() ?? throw IfcSourceReader.Unsupported("revolution surface failed"));
                    }
                }
                finally { foreach (var c in segments) c.Dispose(); }
                if (angle == Math.Tau)
                {
                    var shell = Join(parts.Skip(start).ToArray()); shells.Add(shell); Outward(shell);
                    var nesting = 0;
                    foreach (var other in loops)
                    {
                        if (ReferenceEquals(loop,other)) continue;
                        r.Check();
                        var containment = Curve.PlanarClosedCurveRelationship(loop,other,profilePlane,tolerance);
                        if (containment == RegionContainment.MutualIntersection)
                            throw IfcSourceReader.Unsupported("invalid intersecting revolution profile loops");
                        if (containment == RegionContainment.AInsideB) nesting++;
                    }
                    if (nesting%2==1) shell.Flip();
                }
            }
            if (angle < Math.Tau - 1e-10)
            {
                var caps = Brep.CreatePlanarBreps(loops,tolerance);
                if (caps is null || caps.Length == 0) throw IfcSourceReader.Unsupported("revolution cap failed");
                parts.AddRange(caps);
                foreach (var cap in caps)
                {
                    var end = cap.DuplicateBrep(); parts.Add(end);
                    end.Transform(Transform.Rotation(angle,line.Direction,line.From));
                }
            }
            // Joining disconnected closed shells normalizes their orientations.
            // Preserve the inward cavity shells of a full hollow revolution.
            var result = angle == Math.Tau ? Merge(shells) : Join(parts);
            try
            {
                if (!result.IsSolid) throw IfcSourceReader.Unsupported("revolution is not closed");
                Outward(result); return result;
            }
            catch { result.Dispose(); throw; }
        }
        finally { foreach (var b in parts) b.Dispose(); foreach (var b in shells) b.Dispose(); }
    }

    // Assemble caps from all loops together, preserving holes without a boolean.
    private Brep CappedExtrusion(IReadOnlyList<Curve> loops, Vector3d vector)
    {
        var parts = new List<Brep>();
        try
        {
            var caps = Brep.CreatePlanarBreps(loops,tolerance);
            if (caps is null || caps.Length == 0) throw IfcSourceReader.Unsupported("sweep cap failed");
            parts.AddRange(caps);
            foreach (var cap in caps) { var end = cap.DuplicateBrep(); parts.Add(end); end.Translate(vector); }
            foreach (var loop in loops)
            {
                var segments = loop.DuplicateSegments();
                try
                {
                    foreach (var segment in segments)
                    {
                        r.Check(); using var surface = Surface.CreateExtrusion(segment,vector);
                        parts.Add(surface?.ToBrep() ?? throw IfcSourceReader.Unsupported("sweep surface failed"));
                    }
                }
                finally { foreach (var c in segments) c.Dispose(); }
            }
            var result = Join(parts); Outward(result); return result;
        }
        finally { foreach (var b in parts) b.Dispose(); }
    }

    private Brep Disk(IfcEntityRef item)
    {
        using var rail = curves.Directrix(item);
        var radius = Positive(item,"Radius"); var inner = r.Number(item,"InnerRadius",0);
        if (inner < 0 || inner >= radius || (r.Value(item,"InnerRadius") is not null && inner == 0))
            throw IfcSourceReader.Unsupported("invalid pipe inner radius");
        if (IfcSourceReader.Type(item) == "IFCSWEPTDISKSOLIDPOLYGONAL")
        {
            var fillet = r.Number(item,"FilletRadius",0);
            if (fillet != 0) throw IfcSourceReader.Unsupported("unsupported polygonal pipe: FilletRadius");
        }
        if (rail.IsLinear(tolerance))
        {
            var vector = rail.PointAtEnd - rail.PointAtStart;
            var plane = new Plane(rail.PointAtStart,vector);
            var loops = new List<Curve> { new ArcCurve(new Circle(plane,radius)) };
            try
            {
                if (inner > 0) loops.Add(new ArcCurve(new Circle(plane,inner)));
                return CappedExtrusion(loops,vector);
            }
            finally { foreach (var c in loops) c.Dispose(); }
        }
        // Circular pipes are true revolutions. Polyline paths use intersecting
        // cylindrical pieces trimmed on the corner bisector (no round elbows).
        if (rail.TryGetArc(out var arc,tolerance)) return ArcPipe(arc,radius,inner);
        var segments = rail.DuplicateSegments();
        try
        {
            if (segments.Length == 0 || segments.Any(c=>!c.IsLinear(tolerance) && !c.IsArc(tolerance)))
                throw IfcSourceReader.Unsupported("unsupported pipe directrix: non-circular curved sweep");
        }
        finally { foreach (var c in segments) c.Dispose(); }
        return SegmentedPipe(rail,radius,inner);
    }

    private Brep ArcPipe(Arc arc, double radius, double inner)
    {
        if (radius >= arc.Radius) throw IfcSourceReader.Unsupported("self-intersecting pipe radius");
        var plane = new Plane(arc.StartPoint,arc.TangentAt(arc.StartAngle));
        var loops = new List<Curve> { new ArcCurve(new Circle(plane,radius)) };
        var parts = new List<Brep>();
        try
        {
            if (inner > 0) loops.Add(new ArcCurve(new Circle(plane,inner)));
            for (var i=0;i<loops.Count;i++)
            {
                using var surface = RevSurface.Create(loops[i],new Line(arc.Center,arc.Plane.Normal),0,arc.Angle);
                var skin = surface?.ToBrep() ?? throw IfcSourceReader.Unsupported("pipe revolution failed");
                parts.Add(skin);
                if (arc.IsCircle) { Outward(skin); if (i>0) skin.Flip(); }
            }
            if (!arc.IsCircle)
            {
                var caps = Brep.CreatePlanarBreps(loops,tolerance);
                if (caps is null || caps.Length == 0) throw IfcSourceReader.Unsupported("pipe cap failed");
                parts.AddRange(caps);
                foreach (var cap in caps)
                {
                    var end = cap.DuplicateBrep(); parts.Add(end);
                    end.Transform(Transform.Rotation(arc.Angle,arc.Plane.Normal,arc.Center));
                }
            }
            var result = arc.IsCircle ? Merge(parts) : Join(parts); Outward(result); return result;
        }
        finally { foreach (var c in loops) c.Dispose(); foreach (var b in parts) b.Dispose(); }
    }

    private Brep SegmentedPipe(Curve rail, double radius, double inner)
    {
        // Rhino's local pipe builder supplies analytic cylindrical faces and
        // mitres. A hole is made by retaining the inward inner skin and joining
        // annular end caps, avoiding a second boolean budget for pipe topology.
        var parts = new List<Brep>();
        try
        {
            foreach (var rad in inner > 0 ? new[] {radius,inner} : new[] {radius})
            {
                r.Check();
                var skins = Brep.CreatePipe(rail,rad,true,PipeCapMode.None,false,tolerance,1e-8);
                if (skins is null || skins.Length == 0) throw IfcSourceReader.Unsupported("mitred pipe failed");
                parts.AddRange(skins);
                if (rail.IsClosed)
                    foreach (var skin in skins) { Outward(skin); if (rad==inner) skin.Flip(); }
                // Do not label a fitted general sweep as an exact source pipe.
                if (skins.SelectMany(b=>b.Faces).Any(f=>!f.IsPlanar(tolerance) && !f.TryGetCylinder(out _,tolerance) && !f.TryGetTorus(out _,tolerance)))
                    throw IfcSourceReader.Unsupported("unsupported pipe: non-analytic sweep surface");
            }
            if (!rail.IsClosed)
            {
                for (var i=0;i<2;i++)
                {
                    var plane = i==0 ? new Plane(rail.PointAtStart,rail.TangentAtStart) : new Plane(rail.PointAtEnd,rail.TangentAtEnd);
                    using var outer = new ArcCurve(new Circle(plane,radius));
                    using var hole = inner>0 ? new ArcCurve(new Circle(plane,inner)) : null;
                    var caps = Brep.CreatePlanarBreps(hole is null ? [outer] : [outer,hole],tolerance);
                    if (caps is null || caps.Length != 1)
                    {
                        if (caps is not null) foreach (var cap in caps) cap.Dispose();
                        throw IfcSourceReader.Unsupported("mitred pipe cap failed");
                    }
                    parts.AddRange(caps);
                }
            }
            var result = rail.IsClosed ? Merge(parts) : Join(parts); Outward(result); return result;
        }
        finally { foreach (var b in parts) b.Dispose(); }
    }

    private Brep CurveSweep(IfcEntityRef item)
    {
        using var rail = curves.Directrix(item);
        var straight = rail.IsLinear(tolerance);
        var arc = Arc.Unset;
        if (!straight && !rail.TryGetArc(out arc,tolerance))
            throw IfcSourceReader.Unsupported("unsupported curve sweep: varying reference frame");
        var z = straight ? rail.PointAtEnd - rail.PointAtStart : rail.TangentAtStart;
        if (!z.Unitize()) throw IfcSourceReader.Unsupported("invalid sweep directrix");
        Vector3d x;
        if (IfcSourceReader.Type(item) == "IFCFIXEDREFERENCESWEPTAREASOLID")
        {
            x = r.Direction(r.Required(item,"FixedReference"),Vector3d.XAxis);
            // Only a fixed reference parallel to the circular rail's normal
            // yields the frame of an exact revolution. A general projection
            // twists the section along the rail and needs another constructor.
            if (!straight && Vector3d.CrossProduct(x,arc.Plane.Normal).Length > 1e-12)
                throw IfcSourceReader.Unsupported("unsupported curve sweep: varying fixed reference frame");
        }
        else
        {
            var surface = r.Required(item,"ReferenceSurface");
            if (IfcSourceReader.Type(surface) != "IFCPLANE") throw IfcSourceReader.Unsupported("unsupported sweep reference surface: " + surface.TypeName);
            var plane = Plane.WorldXY; plane.Transform(r.Axis(r.Required(surface,"Position")));
            if (Math.Abs(plane.DistanceTo(rail.PointAtStart)) > tolerance || Math.Abs(plane.DistanceTo(rail.PointAtEnd)) > tolerance)
                throw IfcSourceReader.Unsupported("sweep directrix is off reference surface");
            if (!straight && (Math.Abs(plane.DistanceTo(arc.Center)) > tolerance || Vector3d.CrossProduct(plane.Normal,arc.Plane.Normal).Length > 1e-12))
                throw IfcSourceReader.Unsupported("sweep directrix is off reference surface");
            x = plane.Normal;
        }
        x -= z*(x*z);
        if (!x.Unitize()) throw IfcSourceReader.Unsupported("unsupported curve sweep: reference parallel to directrix");
        var frame = IfcSourceReader.Basis(rail.PointAtStart,x,Vector3d.CrossProduct(z,x),z);
        var loops = profiles.Read(r.Required(item,"SweptArea"));
        try
        {
            foreach (var loop in loops) loop.Transform(frame);
            var result = straight ? CappedExtrusion(loops,rail.PointAtEnd-rail.PointAtStart)
                : RevolveLoops(loops,new Line(arc.Center,arc.Plane.Normal),arc.IsCircle ? Math.Tau : arc.Angle);
            try
            {
                if (!result.Transform(r.Axis(r.Ref(item,"Position")))) throw IfcSourceReader.Unsupported("sweep position failed");
                Outward(result); return result;
            }
            catch { result.Dispose(); throw; }
        }
        finally { foreach (var c in loops) c.Dispose(); }
    }
}
