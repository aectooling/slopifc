// 3. Change: a wider window and a fire rating for the outer walls, in a new file. Then compare the two.
using System.Text.Json;
using SlopIfc;
using V = SlopIfc.IfcEditValue;

using IfcEditModel old = IfcEditModel.Open("house.ifc"), now = IfcEditModel.Open("house.ifc");
var garden = now.QueryType("IfcWindow").Single(w => w.GetAttribute("Name").Text == "Garden window").ExpressId;
ulong[] outer = [.. now.QueryType("IfcWall").Where(w => w.GetAttribute("Name").Text != "Partition").Select(w => w.ExpressId)];
now.ExecuteBimCommand(JsonSerializer.Serialize(new { command = "update_hosted_window", input = new { window_id = garden, offset_along_wall = 3.9, width = 3.2 } }));
now.AddPropertySet(new(outer, "Pset_WallCommon", [new("FireRating", V.Typed("IFCLABEL", V.String("REI 60"))), new("IsExternal", V.Typed("IFCBOOLEAN", V.Boolean(true)))]));
now.Save("house-2.ifc");

using IfcEditView before = old.AcquireView(IfcViewSelector.Current), after = now.AcquireView(IfcViewSelector.Current);
using var report = IfcComparison.Compare(before, after);
foreach (var row in report.GetPage(IfcComparePageKind.Products).Rows.EnumerateArray())
{
    var guid = (row.GetProperty("to").ValueKind == JsonValueKind.Null ? row.GetProperty("from") : row.GetProperty("to")).GetProperty("guid").GetString()!;
    Console.WriteLine($"{row.GetProperty("status").GetString(),-10} {now.FindByGuid(guid)?.GetAttribute("Name").Text,-15} {string.Join(", ", row.GetProperty("categories").EnumerateArray())}");
}
