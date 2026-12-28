using SlopIfc;
using V = SlopIfc.IfcEditValue;

namespace SlopIfc.Tests;

internal static class GeneralEditChecks
{
    internal static void Run(Action<bool, string> check)
    {
        using var model = IfcEditModel.Create(IfcEditSchema.Ifc4,
            new IfcBootstrapOptions("P") { Spatial = new("S", "B", "G") }, out var ids);
        var upper = model.AddStoreys(ids.Building, [new("U", 3)]).CreatedIds!.RowIds[0];
        var walls = new[] { ids.Storey, upper }.Select(s =>
            model.CreateStraightWall(s, (0, 0), (5, 0), 0.2, 3, "Wall").Id("wall_id")).ToArray();
        var relations = model.QueryType("IfcRelContainedInSpatialStructure").Select(e => e.ExpressId).ToArray();
        var source = model.Referrers(walls[0]).Intersect(relations).Single();
        var destination = model.Referrers(walls[1]).Intersect(relations).Single();
        model.SetAttribute(source, "Name", V.Text("Ground"));
        check(model.Find(source)!.Value.GetAttribute("Name").Text == "Ground", "named relationship edit");
        model.UpdateRelationshipMembers([new(source, [], [walls[0]]), new(destination, [walls[0]], [])]);
        check(model.Find(source) is null && model.Referrers(walls[0]).Contains(destination), "move containment");
        model.Undo();
        check(model.Referrers(walls[0]).Intersect(relations).Single() == source, "undo containment");

        ulong setA, setB, relation;
        using (var tx = model.BeginTransaction())
        {
            var prop = tx.CreateNamed("IfcPropertySingleValue", new Dictionary<string, V?> { ["Name"] = "Code" });
            ulong MakeSet(string name, string guid) => tx.CreateNamed("IfcPropertySet", new Dictionary<string, V?>
            {
                ["GlobalId"] = guid, ["Name"] = name, ["HasProperties"] = V.List([V.Reference(prop)]),
            });
            setA = MakeSet("A", "0000000000000000000001");
            setB = MakeSet("B", "0000000000000000000002");
            relation = tx.CreateNamed("IfcRelDefinesByProperties", new Dictionary<string, V?>
            {
                ["GlobalId"] = "0000000000000000000003", ["RelatedObjects"] = V.List([V.Reference(walls[0])]),
                ["RelatingPropertyDefinition"] = V.Reference(setA),
            });
            tx.Publish();
        }
        model.UpdateRelationshipMembers([new(relation, [setB], [])]);
        check(model.Referrers(setB).Contains(relation), "add definition to property relationship");
        model.UpdateRelationshipMembers([new(relation, [], [setA])]);
        check(!model.Referrers(setA).Contains(relation) && model.Referrers(setB).Contains(relation),
            "remove definition and retain singleton");
    }
}
