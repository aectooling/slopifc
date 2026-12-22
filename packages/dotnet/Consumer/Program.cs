using SlopIfc;

// A clean NuGet consumer: the native library must resolve from the installed package.
var path = args.FirstOrDefault() ?? Path.Combine(AppContext.BaseDirectory, "fixture.ifc");
using var model = IfcModel.Open(path);
var walls = model.QueryType("IFCWALL");
if (walls.Count == 0 || walls[0].TypeName != "IFCWALL") throw new Exception("Parser query failed.");
using var geometry = model.PrepareGeometry();
var snapshot = geometry.CopySnapshot();
if (snapshot.VertexChunks.Length == 0 || snapshot.IndexChunks.Length == 0) throw new Exception("Geometry failed.");
// Reports and BIM requests are JSON, which reflection cannot read or write in a trimmed application.
using var batches = model.PrepareGeometryBatches(new() { Diagnostics = GeometryDiagnosticMode.BestEffort });
if (batches.Count() == 0 || batches.GetReport().Counts.ValueKind != System.Text.Json.JsonValueKind.Object) throw new Exception("Geometry report failed.");

var output = Path.Combine(Path.GetTempPath(), $"slopifc-consumer-{Environment.ProcessId}.ifc");
try
{
    using (var edit = IfcEditModel.Open(path))
    {
        edit.SetAttribute(walls[0].ExpressId, "Name", IfcEditValue.Text("Consumer wall"));
        edit.Save(output);
        using var building = IfcEditModel.Create(IfcEditSchema.Ifc4, new("Consumer") { Spatial = new("Site", "Building", "Ground") }, out var ids);
        building.CreateSlab(ids.Storey, [(0, 0), (5, 0), (5, 4)], 0.2, "Slab", voids: [[(1, 0.5), (2, 0.5), (2, 1)]], randomBytes: System.Security.Cryptography.RandomNumberGenerator.GetBytes(256));
        building.RecognizeWall(building.CreateStraightWall(ids.Storey, (0, 0), (5, 0), 0.2, 3, "Wall").Id("wall_id"));
    }
    using var reopened = IfcModel.Open(output);
    if (reopened.Find(walls[0].ExpressId)!.Value.GetAttribute(2).Text != "Consumer wall") throw new Exception("Edit round trip failed.");
}
finally { File.Delete(output); }
Console.WriteLine($"SlopIfc package consumer passed: {model.Count} entities, {snapshot.GeometryVertexCounts.Length} geometries.");
