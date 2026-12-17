using SlopIfc;

// A clean NuGet consumer: the native library must resolve from the installed package.
var path = args.FirstOrDefault() ?? Path.Combine(AppContext.BaseDirectory, "fixture.ifc");
using var model = IfcModel.Open(path);
var walls = model.QueryType("IFCWALL");
if (walls.Count == 0 || walls[0].TypeName != "IFCWALL") throw new Exception("Parser query failed.");
using var geometry = model.PrepareGeometry();
var snapshot = geometry.CopySnapshot();
if (snapshot.VertexChunks.Length == 0 || snapshot.IndexChunks.Length == 0) throw new Exception("Geometry failed.");

var output = Path.Combine(Path.GetTempPath(), $"slopifc-consumer-{Environment.ProcessId}.ifc");
try
{
    using (var edit = IfcEditModel.Open(path))
    {
        edit.SetAttribute(walls[0].ExpressId, "Name", IfcEditValue.Text("Consumer wall"));
        edit.Save(output);
    }
    using var reopened = IfcModel.Open(output);
    if (reopened.Find(walls[0].ExpressId)!.Value.GetAttribute(2).Text != "Consumer wall") throw new Exception("Edit round trip failed.");
}
finally { File.Delete(output); }
Console.WriteLine($"SlopIfc package consumer passed: {model.Count} entities, {snapshot.GeometryVertexCounts.Length} geometries.");
