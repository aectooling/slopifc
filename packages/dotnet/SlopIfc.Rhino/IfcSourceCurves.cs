using Rhino.Geometry;

namespace SlopIfc.Rhino;

internal sealed class IfcSourceCurves(IfcSourceReader r, double tolerance)
{
    internal Curve Curve(IfcEntityRef e, int depth = 0)
    {
        r.Check();
        if (depth > 48) throw IfcSourceReader.Unsupported("curve depth/cycle limit");
        switch (IfcSourceReader.Type(e))
        {
            case "IFCPOLYLINE": return new PolylineCurve(r.Refs(e, "Points").Select(r.Point));
            case "IFCCIRCLE":
            {
                var c = new ArcCurve(new Circle(Plane.WorldXY, r.Number(e, "Radius")));
                try
                {
                    c.Domain = new(0, Math.Tau / r.AngleScale());
                    c.Transform(r.Axis(r.Ref(e, "Position"))); return c;
                }
                catch { c.Dispose(); throw; }
            }
            case "IFCELLIPSE":
            {
                var c = new Ellipse(Plane.WorldXY, r.Number(e, "SemiAxis1"), r.Number(e, "SemiAxis2")).ToNurbsCurve();
                c.Transform(r.Axis(r.Ref(e, "Position"))); return c;
            }
            case "IFCINDEXEDPOLYCURVE": return Indexed(e);
            case "IFCCOMPOSITECURVE":
            {
                var segments = new List<Curve>();
                try
                {
                    foreach (var segment in r.Refs(e, "Segments"))
                    {
                        var curve = Curve(r.Required(segment, "ParentCurve"), depth + 1);
                        segments.Add(curve);
                        if (!r.Bool(segment, "SameSense")) curve.Reverse();
                    }
                    return Chain(segments);
                }
                finally { foreach (var c in segments) c.Dispose(); }
            }
            case "IFCTRIMMEDCURVE": return Trimmed(e, depth);
            default: throw IfcSourceReader.Unsupported("unsupported curve: " + e.TypeName);
        }
    }
    internal Curve Directrix(IfcEntityRef solid)
    {
        var entity = r.Required(solid,"Directrix");
        // Ellipse NURBS parameters are not IFC conic angles. Until there is an
        // explicit angular parameter map, decline rather than trim them as t.
        ValidateParameters(entity,0);
        var curve = Curve(entity);
        try
        {
            if (!curve.IsValid || curve.IsShort(tolerance)) throw IfcSourceReader.Unsupported("invalid/short directrix");
            var start = r.Number(solid,"StartParam",curve.Domain.Min);
            var end = r.Number(solid,"EndParam",curve.Domain.Max);
            if (start < curve.Domain.Min || end > curve.Domain.Max || start >= end)
                throw IfcSourceReader.Unsupported("invalid directrix parameter range");
            if (start == curve.Domain.Min && end == curve.Domain.Max) { var owned = curve; curve = null; return owned; }
            var trimmed = curve.Trim(start,end) ?? throw IfcSourceReader.Unsupported("directrix parameter trim failed");
            return trimmed;
        }
        finally { curve?.Dispose(); }
        void ValidateParameters(IfcEntityRef e, int depth)
        {
            r.Check();
            if (depth > 48) throw IfcSourceReader.Unsupported("directrix depth/cycle limit");
            var type = IfcSourceReader.Type(e);
            if (type == "IFCELLIPSE") throw IfcSourceReader.Unsupported("unsupported directrix: ellipse parameterization");
            if (type == "IFCTRIMMEDCURVE") ValidateParameters(r.Required(e,"BasisCurve"),depth+1);
            if (type == "IFCCOMPOSITECURVE")
                foreach (var segment in r.Refs(e,"Segments")) ValidateParameters(r.Required(segment,"ParentCurve"),depth+1);
            if (type == "IFCINDEXEDPOLYCURVE" && (r.Value(solid,"StartParam") is not null || r.Value(solid,"EndParam") is not null))
                for (ulong i=0;i<(ulong)r.Count(e,"Segments");i++)
                    if (r.Value(e,"Segments",i)?.Text.Equals("IFCARCINDEX",StringComparison.OrdinalIgnoreCase)==true)
                        throw IfcSourceReader.Unsupported("unsupported directrix: indexed arc parameterization");
        }
    }
    private Curve Chain(IReadOnlyList<Curve> parts)
    {
        if (parts.Count == 0) throw IfcSourceReader.Unsupported("empty curve");
        var result = new PolyCurve();
        try
        {
            Point3d? end = null;
            foreach (var part in parts)
            {
                r.Check();
                if (end.HasValue && end.Value.DistanceTo(part.PointAtStart) > tolerance) throw IfcSourceReader.Unsupported("discontinuous curve");
                if (!result.Append(part)) throw IfcSourceReader.Unsupported("curve join failed");
                end = part.PointAtEnd;
            }
            // IFC composite parameters accumulate the parent curves' ranges.
            result.Domain = new(0,parts.Sum(p => p.Domain.Length));
            return result;
        }
        catch { result.Dispose(); throw; }
    }
    private Curve Indexed(IfcEntityRef e)
    {
        var points = Points(r.Required(e, "Points"));
        var count = r.Count(e, "Segments");
        if (count == 0) return new PolylineCurve(points);
        var curves = new List<Curve>();
        try
        {
            for (ulong i = 0; i < (ulong)count; i++)
            {
                var segment = r.Value(e, "Segments", i)!;
                if (segment.Kind != IfcValueKind.TypedWrapper) throw IfcSourceReader.Unsupported("invalid indexed segment");
                var indices = r.Numbers(e, "Segments", i, 0).Select(n => Index(points, n)).ToArray();
                if (segment.Text.Equals("IFCARCINDEX", StringComparison.OrdinalIgnoreCase) && indices.Length == 3)
                {
                    var arc = new Arc(indices[0], indices[1], indices[2]);
                    if (!arc.IsValid) throw IfcSourceReader.Unsupported("invalid indexed arc");
                    curves.Add(new ArcCurve(arc));
                }
                else if (segment.Text.Equals("IFCLINEINDEX", StringComparison.OrdinalIgnoreCase) && indices.Length >= 2) curves.Add(new PolylineCurve(indices));
                else throw IfcSourceReader.Unsupported("unsupported indexed segment: " + segment.Text);
            }
            return Chain(curves);
        }
        finally { foreach (var c in curves) c.Dispose(); }
    }
    internal Point3d[] Points(IfcEntityRef list)
    {
        var count = r.Count(list, "CoordList");
        return Enumerable.Range(0, count).Select(i =>
        {
            var v = r.Numbers(list, "CoordList", (ulong)i);
            if (v.Length is not (2 or 3)) throw IfcSourceReader.Unsupported("invalid point list");
            return new Point3d(v[0], v[1], v.Length == 3 ? v[2] : 0);
        }).ToArray();
    }
    internal static Point3d Index(Point3d[] points, double index)
    {
        if (index < 1 || index > points.Length || index != Math.Truncate(index)) throw IfcSourceReader.Unsupported("invalid coordinate index");
        return points[(int)index - 1];
    }
    private Curve Trimmed(IfcEntityRef e, int depth)
    {
        var basis = r.Required(e, "BasisCurve");
        var type = IfcSourceReader.Type(basis);
        var sense = r.Bool(e, "SenseAgreement");
        var master = r.Value(e, "MasterRepresentation")?.Text.Trim('.').ToUpperInvariant();
        double Parameter(string attr)
        {
            double? parameter = null; Point3d? point = null;
            for (ulong i = 0; i < (ulong)r.Count(e, attr); i++)
            {
                var v = r.Value(e, attr, i)!;
                if (v.Kind == IfcValueKind.Reference) point = r.Point(r.Entity(v.ReferenceId));
                else
                {
                    if (v.Kind == IfcValueKind.TypedWrapper) v = r.Value(e, attr, i, 0)!;
                    parameter = IfcSourceReader.Numeric(v);
                }
            }
            if (parameter.HasValue && (master != "CARTESIAN" || !point.HasValue)) return parameter.Value;
            if (!point.HasValue) throw IfcSourceReader.Unsupported("missing trim parameter");
            if (type == "IFCLINE")
            {
                var origin = r.Point(r.Required(basis, "Pnt"));
                var direction = r.Required(basis, "Dir");
                var vector = r.Direction(r.Ref(direction, "Orientation"), Vector3d.XAxis) * r.Number(direction, "Magnitude");
                var t = ((point.Value - origin) * vector) / vector.SquareLength;
                if (!double.IsFinite(t) || point.Value.DistanceTo(origin + vector*t) > tolerance) throw IfcSourceReader.Unsupported("trim point is off line");
                return t;
            }
            if (!r.Axis(r.Ref(basis, "Position")).TryGetInverse(out var inverse)) throw IfcSourceReader.Unsupported("invalid conic position");
            var local = point.Value; local.Transform(inverse);
            var a = type == "IFCCIRCLE" ? r.Number(basis, "Radius") : r.Number(basis, "SemiAxis1");
            var b = type == "IFCCIRCLE" ? a : r.Number(basis, "SemiAxis2");
            var angle = Math.Atan2(local.Y / b, local.X / a);
            if (local.DistanceTo(new Point3d(a*Math.Cos(angle),b*Math.Sin(angle),0)) > tolerance) throw IfcSourceReader.Unsupported("trim point is off conic");
            return angle / r.AngleScale();
        }
        var start = Parameter("Trim1"); var end = Parameter("Trim2");
        if (type == "IFCLINE")
        {
            var origin = r.Point(r.Required(basis, "Pnt"));
            var direction = r.Required(basis, "Dir");
            var vector = r.Direction(r.Ref(direction, "Orientation"), Vector3d.XAxis) * r.Number(direction, "Magnitude");
            // Trim1 and Trim2 are start/end in the trimmed curve sense.
            return new LineCurve(origin + vector * start, origin + vector * end) { Domain = new(0,Math.Abs(end-start)) };
        }
        if (type is not ("IFCCIRCLE" or "IFCELLIPSE")) throw IfcSourceReader.Unsupported("unsupported trimmed basis: " + basis.TypeName);
        var angleScale = r.AngleScale();
        start *= angleScale; end *= angleScale;
        var sweep = sense ? end - start : start - end;
        sweep %= Math.Tau; if (sweep <= 1e-12) sweep += Math.Tau;
        var arcStart = sense ? start : end;
        var aRadius = type == "IFCCIRCLE" ? r.Number(basis, "Radius") : r.Number(basis, "SemiAxis1");
        var bRadius = type == "IFCCIRCLE" ? aRadius : r.Number(basis, "SemiAxis2");
        Curve result = new ArcCurve(new Arc(new Circle(Plane.WorldXY, 1), new Interval(arcStart, arcStart + sweep)));
        try
        {
            result.Transform(Transform.Scale(Plane.WorldXY, aRadius, bRadius, 1));
            result.Transform(r.Axis(r.Ref(basis, "Position")));
            if (!sense) result.Reverse();
            result.Domain = new(0,sweep/angleScale);
            return result;
        }
        catch { result.Dispose(); throw; }
    }
}
