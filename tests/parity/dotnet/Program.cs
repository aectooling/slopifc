// Dump IFC files through the .NET binding.
using System.Text.Json;
using SlopIfc;

static double[] Doubles(IEnumerable<float> values) => values.Select(value => (double)value).ToArray();

static object Geometry(IfcModel model, GeometryOptions? options)
{
    using var prepared = model.PrepareGeometry(options);
    var s = prepared.CopySnapshot();
    var stride = (int)s.VertexStride;
    var instances = s.InstanceGeometryIndices.Select((geometry, i) =>
    {
        int g = (int)geometry, first = (int)s.GeometryVertexOffsets[g], start = (int)s.GeometryIndexOffsets[g];
        var vertices = s.VertexChunks[s.GeometryVertexChunkIndices[g]];
        return new
        {
            product = s.EntityExpressIds[s.InstanceEntityIndices[i]].ToString(),
            reflected = (s.InstanceFlags[i] & 1) == 1,
            matrix = Doubles(s.InstanceMatrices.Skip(16 * i).Take(16)),
            positions = Doubles(Enumerable.Range(first, (int)s.GeometryVertexCounts[g])
                .SelectMany(v => vertices[(v * stride)..(v * stride + 3)])),
            triangles = s.IndexChunks[s.GeometryIndexChunkIndices[g]]
                .Skip(start).Take((int)s.GeometryIndexCounts[g]).Select(index => index - first).ToArray(),
        };
    }).ToArray();
    return new { model_origin = s.ModelOrigin, world_from_model = s.WorldFromModel, instances };
}

static object Dump(string path)
{
    using var model = IfcModel.Open(path);
    return new
    {
        schema = model.Schema,
        count = model.Count,
        types = model.GetTypeCounts().ToDictionary(row => row.Type, row => row.Count),
        products = model.QueryType("IfcProduct").ToDictionary(e => e.ExpressId.ToString(), e =>
        {
            var name = e.GetAttribute(2);
            return new { type = e.TypeName, guid = e.GlobalId, name = name.Kind == IfcValueKind.String ? name.Text : null };
        }),
        geometry = new Dictionary<string, object>
        {
            ["default"] = Geometry(model, null),
            ["as-placed"] = Geometry(model, new() { CoordinateToOrigin = false }),
            ["to-origin"] = Geometry(model, new() { CoordinateToOrigin = true }),
        },
    };
}

Console.WriteLine(JsonSerializer.Serialize(args.Select(Dump).ToArray()));
