// 2. Read: what is in the file? Lists the parts, a window schedule and what fills each wall.
using SlopIfc;

using var model = IfcModel.Open("house.ifc");
string Text(IfcEntityRef e, string attribute) => e.GetAttribute(attribute).Text;
double Number(IfcEntityRef e, string attribute) => e.GetAttribute(attribute).Real;
ulong Target(IfcEntityRef e, string attribute) => e.GetAttribute(attribute).ReferenceId;

foreach (var kind in model.QueryType("IfcElement").GroupBy(e => e.TypeName).OrderBy(g => g.Key, StringComparer.Ordinal))
    Console.WriteLine($"{kind.Count(),3} {kind.Key}");

Console.WriteLine("\nOpenings");
foreach (var e in model.QueryType("IfcDoor").Concat(model.QueryType("IfcWindow")))
    Console.WriteLine($"  {Text(e, "Name"),-15} {Number(e, "OverallWidth"):F2} x {Number(e, "OverallHeight"):F2} m");

// Relations are entities too: wall, opening, window are joined by two of them.
Console.WriteLine("\nWalls");
var fills = model.QueryType("IfcRelFillsElement").ToDictionary(r => Target(r, "RelatingOpeningElement"), r => Text(model.Find(Target(r, "RelatedBuildingElement"))!.Value, "Name"));
var voids = model.QueryType("IfcRelVoidsElement").ToLookup(r => Target(r, "RelatingBuildingElement"), r => fills[Target(r, "RelatedOpeningElement")]);
foreach (var wall in model.QueryType("IfcWall"))
    Console.WriteLine($"  {Text(wall, "Name"),-15} {(voids.Contains(wall.ExpressId) ? string.Join(", ", voids[wall.ExpressId]) : "-")}");
