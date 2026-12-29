// 4. Draw: a floor plan as SVG. Every shape becomes triangles; where they cross a level plane there is a line.
using System.Numerics;
using System.Text;
using SlopIfc;

const float Level = 1.2f, Scale = 100; // metres above the floor, pixels per metre
var (path, lines) = (new StringBuilder(), 0);
using var model = IfcModel.Open("house-2.ifc");
using var prepared = model.PrepareGeometry(new() { CoordinateToOrigin = false });
var g = prepared.CopySnapshot();
for (var i = 0; i < g.InstanceGeometryIndices.Length; i++)
{
    // One shape can stand in many places: a matrix of 16 numbers for each.
    var shape = g.InstanceGeometryIndices[i];
    var m = g.InstanceMatrices.AsSpan(16 * i, 16);
    var place = new Matrix4x4(m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8], m[9], m[10], m[11], m[12], m[13], m[14], m[15]);
    float[] vertices = g.VertexChunks[g.GeometryVertexChunkIndices[shape]];
    uint[] indices = g.IndexChunks[g.GeometryIndexChunkIndices[shape]];
    Vector3 Corner(uint at)
    {
        var v = indices[g.GeometryIndexOffsets[shape] + at] * g.VertexStride;
        return Vector3.Transform(new(vertices[v], vertices[v + 1], vertices[v + 2]), place);
    }
    for (uint t = 0; t < g.GeometryIndexCounts[shape]; t += 3)
    {
        Vector3[] corners = [Corner(t), Corner(t + 1), Corner(t + 2)];
        var cut = new List<Vector3>();
        for (var k = 0; k < 3; k++)
        {
            var (p, q) = (corners[k], corners[(k + 1) % 3]);
            if (p.Z > Level != q.Z > Level) cut.Add(Vector3.Lerp(p, q, (Level - p.Z) / (q.Z - p.Z)) * Scale);
        }
        if (cut.Count == 0) continue;
        path.Append(FormattableString.Invariant($"M{cut[0].X:F2} {-cut[0].Y:F2}L{cut[1].X:F2} {-cut[1].Y:F2}"));
        lines++;
    }
}
File.WriteAllText("plan.svg", $"""<svg xmlns="http://www.w3.org/2000/svg" viewBox="-60 -560 920 620"><path d="{path}" fill="none" stroke="#222" stroke-width="2"/></svg>""");
Console.WriteLine($"plan.svg, {lines} lines");
