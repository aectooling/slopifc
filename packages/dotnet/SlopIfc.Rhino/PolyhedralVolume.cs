using Rhino.Geometry;

namespace SlopIfc.Rhino;

/// <summary>Signed tetrahedral integration of planar faces with exact polyline edges.
/// Curved faces/edges, gaps or unusual trims decline to Rhino's mass integrator.</summary>
internal static class PolyhedralVolume
{
    internal static bool TryCompute(Brep brep, out double volume, out double error, Action? check = null)
    {
        volume = error = 0;
        if (!brep.IsSolid) return false;
        var bounds = brep.GetBoundingBox(true);
        var origin = bounds.Center;
        var planarTolerance = 1e-12 * Math.Max(1, bounds.Diagonal.Length);
        var absoluteTerms = 0d; var correction = 0d; var area = 0d;
        foreach (var face in brep.Faces)
        {
            check?.Invoke();
            if (!face.TryGetPlane(out var plane, planarTolerance)) return false;
            foreach (var loop in face.Loops)
            {
                if (loop.LoopType is not (BrepLoopType.Outer or BrepLoopType.Inner)) return false;
                var points = new List<Point3d>();
                foreach (var trim in loop.Trims)
                {
                    check?.Invoke();
                    if (trim.TrimType == BrepTrimType.Singular) continue;
                    if (trim.Edge is not { } edge || !edge.TryGetPolyline(out var line)) return false;
                    if (trim.IsReversed()) line.Reverse();
                    if (points.Count > 0 && points[^1] != line[0]) return false;
                    for (var i = points.Count == 0 ? 0 : 1; i < line.Count; i++)
                    {
                        if ((i & 4095) == 0) check?.Invoke();
                        if (Math.Abs(plane.DistanceTo(line[i])) > planarTolerance) return false;
                        points.Add(line[i]);
                    }
                }
                if (points.Count < 4 || points[0] != points[^1]) return false;
                var start = points[0] - origin;
                var loopVolume = 0d; var loopCorrection = 0d;
                var normal = Vector3d.Zero; var normalTerms = 0d;
                for (var i = 1; i < points.Count-2; i++)
                {
                    var cross = Vector3d.CrossProduct(points[i]-origin, points[i+1]-origin);
                    var term = start * cross / 6;
                    var corrected = term-loopCorrection; var next = loopVolume+corrected;
                    loopCorrection = (next-loopVolume)-corrected; loopVolume = next;
                    absoluteTerms += Math.Abs(term);
                    var areaVector = Vector3d.CrossProduct(points[i]-points[0], points[i+1]-points[0]);
                    normal += areaVector; normalTerms += Math.Abs(areaVector*plane.Normal);
                }
                var direction = normal * plane.Normal;
                if (Math.Abs(direction) <= (128+points.Count*2d)*2.220446049250313e-16*normalTerms) return false;
                area += Math.Abs(direction)*0.5;
                var sign = (direction > 0 ? 1 : -1) * (loop.LoopType == BrepLoopType.Inner ? -1 : 1) * (face.OrientationIsReversed ? -1 : 1);
                // Compensated accumulation across faces/cavity shells.
                var value = sign*loopVolume-correction;
                var sum = volume+value; correction = (sum-volume)-value; volume = sum;
            }
        }
        error = absoluteTerms * 128 * 2.220446049250313e-16 + area * planarTolerance * 4;
        return double.IsFinite(volume) && double.IsFinite(error);
    }
}
