// Dump IFC files through the .NET binding.
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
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

static string Digest(IEnumerable<string> lines) =>
    Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(string.Join('\n', lines))))[..16].ToLowerInvariant();

// README.md describes the form of the values. `typed` keeps measure types and logicals as authored.
static string Write(IfcTable table, IfcTableValue value, bool typed)
{
    string Items() { var text = new List<string>(); foreach (var item in table.Items(value)) text.Add(Write(table, item, typed)); return string.Join(',', text); }
    string inner;
    switch (value.Kind)
    {
        case IfcTableValueKind.Omitted or IfcTableValueKind.Derived or IfcTableValueKind.Missing: return "$";
        case IfcTableValueKind.Integer: inner = value.Integer.ToString(CultureInfo.InvariantCulture); break;
        case IfcTableValueKind.Real: inner = "r" + BitConverter.DoubleToUInt64Bits(value.Real).ToString("x16"); break;
        case IfcTableValueKind.String: inner = "'" + table.GetString(value.Text); break;
        case IfcTableValueKind.Enumeration:
            inner = table.GetString(value.Text);
            if (typed || inner is not ("T" or "F")) inner = "'" + (inner == "U" && !typed ? "UNKNOWN" : inner);
            break;
        case IfcTableValueKind.Reference: inner = value.ReferenceId.ToString(CultureInfo.InvariantCulture); break;
        case IfcTableValueKind.List: inner = $"({Items()})"; break;
        case IfcTableValueKind.Typed: inner = typed ? Items() : $"({Items()})"; break;
        default: throw new InvalidDataException($"value kind {value.Kind}");
    }
    return typed && value.Measure != IfcTable.None ? $"{table.GetSymbol(value.Measure)}({inner})" : inner;
}

static string WriteProperty(IfcPropertyTable table, IfcTableProperty property)
{
    var values = new List<string>();
    foreach (var value in table.Values(property)) values.Add(Write(table, value, false));
    if (property.Kind is not (IfcPropertyKind.Bounded or IfcPropertyKind.Table or IfcPropertyKind.Reference or IfcPropertyKind.Complex or IfcPropertyKind.ComplexQuantity))
        return values[0];
    var nested = property.Kind is IfcPropertyKind.Complex or IfcPropertyKind.ComplexQuantity;
    List<string> fields = [property.ExpressId.ToString(), "'" + table.GetSymbol(property.Type)];
    if (!nested) fields.Add("'" + table.GetString(property.Name));
    fields.AddRange(values.Where(value => value != "$"));
    if (property.Kind == IfcPropertyKind.Table)
        foreach (var unit in new[] { property.Unit, property.DefinedUnit })
            if (unit != IfcTable.None) fields.Add(table.Units[(int)unit].ExpressId.ToString());
    var members = new Dictionary<string, string>();
    foreach (var member in table.Members(property))
        members[table.GetString(table.Properties[(int)member].Name)] = WriteProperty(table, table.Properties[(int)member]);
    fields.AddRange(members.Select(member => $"{member.Key}={member.Value}").Order(StringComparer.Ordinal));
    return "{" + string.Join(',', fields) + "}";
}

static Dictionary<string, string> Properties(IfcModel model)
{
    var table = model.ReadProperties();
    var result = new Dictionary<string, string>();
    foreach (ref readonly var product in table.Products)
    {
        var lines = new Dictionary<string, string>();
        foreach (var assignment in table.AssignmentsOf(product))
        {
            var set = table.Sets[(int)assignment.Set];
            var name = table.GetString(set.Name);
            lines[name + "/id"] = set.ExpressId.ToString();
            foreach (var member in table.Members(set))
            {
                var property = table.GetString(table.Properties[(int)member].Name);
                // Find applies the precedence that the other two dumps get from the order of the rows.
                if (table.Find(product, name, property) is { } found) lines[$"{name}/{property}"] = WriteProperty(table, found);
            }
        }
        result[product.ExpressId.ToString()] = Digest(lines.Select(line => $"{line.Key}={line.Value}").Order(StringComparer.Ordinal));
    }
    return result;
}

static Dictionary<string, string> Columns(IfcModel model)
{
    ulong[] ids = [.. model.QueryType("IfcProduct").Concat(model.QueryType("IfcProperty")).Select(entity => entity.ExpressId)];
    string[] names = ["type", "Name", "ObjectPlacement", "NominalValue", "EnumerationValues", "0"];
    var table = model.ReadColumns(ids, [.. names[..^1].Select(name => new IfcColumn(name)), new IfcColumn(0)]);
    return names.Select((name, column) => (name, column)).ToDictionary(pair => pair.name, pair =>
        Digest(table.Column(pair.column).ToArray().Select(value => Write(table, value, true))));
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
        properties = Properties(model),
        columns = Columns(model),
        geometry = new Dictionary<string, object>
        {
            ["default"] = Geometry(model, null),
            ["as-placed"] = Geometry(model, new() { CoordinateToOrigin = false }),
            ["to-origin"] = Geometry(model, new() { CoordinateToOrigin = true }),
        },
    };
}

Console.WriteLine(JsonSerializer.Serialize(args.Select(Dump).ToArray()));
