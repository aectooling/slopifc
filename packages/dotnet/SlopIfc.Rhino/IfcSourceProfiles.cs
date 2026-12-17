using Rhino.Geometry;

namespace SlopIfc.Rhino;

internal sealed class IfcSourceProfiles(IfcSourceReader r, IfcSourceCurves curves, double tolerance)
{
    // Returned curves belong to the caller. Composite profiles retain separate loops.
    internal List<Curve> Read(IfcEntityRef p, int depth = 0)
    {
        r.Check();
        if (depth > 32) throw IfcSourceReader.Unsupported("profile depth/cycle limit");
        var result = new List<Curve>();
        try
        {
            double N(string name, double? fallback = null) => r.Number(p, name, fallback);
            switch (IfcSourceReader.Type(p))
            {
                case "IFCDERIVEDPROFILEDEF":
                    result.AddRange(Read(r.Required(p, "ParentProfile"), depth + 1));
                    TransformAll(r.Operator(r.Required(p, "Operator"))); return result;
                case "IFCCOMPOSITEPROFILEDEF":
                    foreach (var child in r.Refs(p, "Profiles")) result.AddRange(Read(child, depth + 1));
                    return result;
                case "IFCARBITRARYCLOSEDPROFILEDEF":
                case "IFCARBITRARYPROFILEDEFWITHVOIDS":
                    result.Add(curves.Curve(r.Required(p, "OuterCurve")));
                    foreach (var inner in r.Refs(p, "InnerCurves")) result.Add(curves.Curve(inner));
                    break;
                case "IFCRECTANGLEPROFILEDEF":
                case "IFCROUNDEDRECTANGLEPROFILEDEF":
                case "IFCRECTANGLEHOLLOWPROFILEDEF":
                {
                    var w = N("XDim"); var h = N("YDim");
                    var radius = N("RoundingRadius", N("OuterFilletRadius", 0));
                    result.Add(Rectangle(w, h, radius));
                    if (IfcSourceReader.Type(p) == "IFCRECTANGLEHOLLOWPROFILEDEF")
                    {
                        var t = N("WallThickness");
                        result.Add(Rectangle(w - 2 * t, h - 2 * t, N("InnerFilletRadius", 0)));
                    }
                    break;
                }
                case "IFCCIRCLEPROFILEDEF":
                case "IFCCIRCLEHOLLOWPROFILEDEF":
                    result.Add(new ArcCurve(new Circle(N("Radius"))));
                    if (IfcSourceReader.Type(p) == "IFCCIRCLEHOLLOWPROFILEDEF") result.Add(new ArcCurve(new Circle(N("Radius") - N("WallThickness"))));
                    break;
                case "IFCELLIPSEPROFILEDEF": result.Add(new Ellipse(Plane.WorldXY, N("SemiAxis1"), N("SemiAxis2")).ToNurbsCurve()); break;
                case "IFCISHAPEPROFILEDEF":
                case "IFCLSHAPEPROFILEDEF":
                case "IFCTSHAPEPROFILEDEF":
                case "IFCUSHAPEPROFILEDEF":
                case "IFCCSHAPEPROFILEDEF":
                case "IFCZSHAPEPROFILEDEF": result.Add(Section(p)); break;
                default: throw IfcSourceReader.Unsupported("unsupported profile: " + p.TypeName);
            }
            TransformAll(r.Axis(r.Ref(p, "Position")));
            foreach (var curve in result)
                if (!curve.IsValid || !curve.IsClosed || !curve.IsPlanar(tolerance) ||
                    Math.Abs(curve.GetBoundingBox(true).Min.Z) > tolerance || Math.Abs(curve.GetBoundingBox(true).Max.Z) > tolerance)
                    throw IfcSourceReader.Unsupported("invalid/open/non-XY profile");
            return result;
        }
        catch { foreach (var curve in result) curve.Dispose(); throw; }
        void TransformAll(Transform t)
        {
            foreach (var c in result) if (!c.Transform(t)) throw IfcSourceReader.Unsupported("profile transform failed");
        }
    }
    private Curve Rectangle(double w, double h, double radius)
    {
        if (w <= 0 || h <= 0 || radius < 0 || radius * 2 > Math.Min(w, h)) throw IfcSourceReader.Unsupported("invalid rectangle dimensions/radius");
        return Polygon([(-w/2,-h/2),(w/2,-h/2),(w/2,h/2),(-w/2,h/2)], [radius,radius,radius,radius]);
    }
    private Curve Section(IfcEntityRef p)
    {
        double N(string name, double fallback = 0) => r.Number(p, name, fallback);
        // Slopes require the project's plane-angle units; fail explicitly until supported.
        foreach (var slope in new[] { "FlangeSlope", "WebSlope", "LegSlope" })
            if (N(slope) != 0) throw IfcSourceReader.Unsupported("unsupported profile parameter: " + slope);
        var d = N("OverallDepth", N("Depth")); var w = N("OverallWidth", N("FlangeWidth", N("Width", d)));
        var web = N("WebThickness", N("Thickness", N("WallThickness")));
        var flange = N("FlangeThickness", web);
        var type = IfcSourceReader.Type(p);
        if (d <= 0 || w <= 0 || web <= 0 || web >= w || flange <= 0 ||
            (type is "IFCLSHAPEPROFILEDEF" or "IFCTSHAPEPROFILEDEF" ? flange >= d : flange * 2 >= d) ||
            (type == "IFCCSHAPEPROFILEDEF" && (web*2 >= w || N("Girth") <= web || N("Girth")*2 >= d)))
            throw IfcSourceReader.Unsupported("invalid section dimensions");
        var x = w / 2; var y = d / 2; var a = web / 2; var b = y - flange;
        (double X, double Y)[] points = type switch
        {
            "IFCISHAPEPROFILEDEF" => [(-x,-y),(x,-y),(x,-b),(a,-b),(a,b),(x,b),(x,y),(-x,y),(-x,b),(-a,b),(-a,-b),(-x,-b)],
            "IFCLSHAPEPROFILEDEF" => [(-x,-y),(x,-y),(x,-y+web),(-x+web,-y+web),(-x+web,y),(-x,y)],
            "IFCTSHAPEPROFILEDEF" => [(-a,-y),(a,-y),(a,b),(x,b),(x,y),(-x,y),(-x,b),(-a,b)],
            "IFCUSHAPEPROFILEDEF" => [(-x,-y),(x,-y),(x,-b),(-x+web,-b),(-x+web,b),(x,b),(x,y),(-x,y)],
            "IFCZSHAPEPROFILEDEF" => [(-w+a,-y),(a,-y),(a,b),(w-a,b),(w-a,y),(-a,y),(-a,-b),(-w+a,-b)],
            "IFCCSHAPEPROFILEDEF" => [(-x,-y),(x,-y),(x,-y+N("Girth")),(x-web,-y+N("Girth")),(x-web,-y+web),(-x+web,-y+web),(-x+web,y-web),(x-web,y-web),(x-web,y-N("Girth")),(x,y-N("Girth")),(x,y),(-x,y)],
            _ => throw IfcSourceReader.Unsupported("unsupported section"),
        };
        var inner = N("FilletRadius", N("InternalFilletRadius"));
        var edge = N("FlangeEdgeRadius", N("EdgeRadius"));
        var radii = new double[points.Length];
        for (var i = 0; i < points.Length; i++)
        {
            var prev = points[(i + points.Length - 1) % points.Length]; var point = points[i]; var next = points[(i + 1) % points.Length];
            var concave = (point.X-prev.X)*(next.Y-point.Y)-(point.Y-prev.Y)*(next.X-point.X) < 0;
            radii[i] = concave ? inner : edge;
        }
        // External outside corners are square in rolled I/L/T/U/Z definitions;
        // edge radii refer to flange/leg tips, not the outer flange-web corners.
        int[] square = type switch { "IFCISHAPEPROFILEDEF" => [0,1,6,7], "IFCLSHAPEPROFILEDEF" => [0,1,5], "IFCTSHAPEPROFILEDEF" => [4,5], "IFCUSHAPEPROFILEDEF" => [0,1,6,7], "IFCZSHAPEPROFILEDEF" => [0,1,4,5], _ => [] };
        foreach (var i in square) radii[i] = 0;
        if (type == "IFCTSHAPEPROFILEDEF") { radii[0] = radii[1] = N("WebEdgeRadius"); }
        if (type == "IFCCSHAPEPROFILEDEF" && inner > 0)
        {
            // Cold formed C: outside bend radius = inside radius + wall thickness.
            foreach (var i in new[] { 0,1,10,11 }) radii[i] = inner + web;
            foreach (var i in new[] { 2,3,8,9 }) radii[i] = 0;
        }
        return Polygon(points, radii);
    }
    private Curve Polygon((double X, double Y)[] points, double[] radii)
    {
        var count = points.Length;
        var starts = new Point3d[count]; var ends = new Point3d[count];
        var arcs = new Arc?[count];
        for (var i = 0; i < count; i++)
        {
            r.Check();
            var p = new Point3d(points[i].X, points[i].Y, 0);
            starts[i] = ends[i] = p;
            if (radii[i] == 0) continue;
            if (radii[i] < 0) throw IfcSourceReader.Unsupported("invalid fillet radius");
            var previous = new Point3d(points[(i+count-1)%count].X, points[(i+count-1)%count].Y, 0);
            var next = new Point3d(points[(i+1)%count].X, points[(i+1)%count].Y, 0);
            var u = previous - p; var v = next - p;
            var lengthU = u.Length; var lengthV = v.Length;
            u.Unitize(); v.Unitize();
            var angle = Math.Acos(Math.Clamp(u*v,-1,1));
            var distance = radii[i] / Math.Tan(angle/2);
            if (!double.IsFinite(distance) || distance > Math.Min(lengthU, lengthV) + tolerance) throw IfcSourceReader.Unsupported("overlapping profile fillets");
            starts[i] = p + u * distance; ends[i] = p + v * distance;
            var arc = new Arc(starts[i], -u, ends[i]);
            if (!arc.IsValid) throw IfcSourceReader.Unsupported("invalid profile fillet");
            arcs[i] = arc;
        }
        var result = new PolyCurve();
        try
        {
            for (var i = 0; i < count; i++)
            {
                var j = (i + 1) % count;
                if (arcs[i] is { } arc) { using var c = new ArcCurve(arc); if (!result.Append(c)) throw IfcSourceReader.Unsupported("fillet join failed"); }
                var delta = starts[j] - ends[i];
                var original = new Vector3d(points[j].X-points[i].X, points[j].Y-points[i].Y,0);
                if (delta * original < -tolerance * original.Length) throw IfcSourceReader.Unsupported("overlapping profile fillets");
                if (delta.Length > tolerance * 1e-3) { using var line = new LineCurve(ends[i], starts[j]); if (!result.Append(line)) throw IfcSourceReader.Unsupported("profile join failed"); }
            }
            return result;
        }
        catch { result.Dispose(); throw; }
    }
}
