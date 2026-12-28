namespace SlopIfc.Tests;

internal static partial class BimAuthoringChecks
{
    private static void Assignments(Action<bool, string> check)
    {
        using var model = Create(out var ids);
        ulong wall, material, type;
        using (var tx = model.BeginTransaction())
        {
            wall = tx.CreateNamed("IfcWall", new Dictionary<string, IfcEditValue?>
            {
                ["GlobalId"] = IfcEditModel.GenerateGlobalId(),
            });
            material = tx.CreateTyped("IfcMaterial", ["Steel", null, null]);
            type = tx.CreateNamed("IfcWallType", new Dictionary<string, IfcEditValue?>
            {
                ["GlobalId"] = IfcEditModel.GenerateGlobalId(), ["Name"] = "Panel",
                ["PredefinedType"] = IfcEditValue.Enumeration("STANDARD"),
            });
            tx.Publish();
        }
        var before = model.GetRevision();
        check(model.SetContainer([wall], ids.Storey, expectedRevision: before).Ids().Single() == wall, "assign container");
        check(model.SetType([wall], type).Ids().Single() == wall, "assign type");
        check(model.SetMaterial([wall], material).Ids().Single() == wall, "assign material");
        Refused<IfcEditException>(model, () => model.SetType([wall], material));
        Refused<IfcStaleRevisionException>(model, () => model.SetMaterial([wall], material, expectedRevision: before));
        using var saved = Reopen(model);
        check(saved.QueryType("IfcRelDefinesByType").Single().GetAttribute("RelatingType").ReferenceId == type, "saved type");
        check(saved.QueryType("IfcRelAssociatesMaterial").Single().GetAttribute("RelatingMaterial").ReferenceId == material, "saved material");
        model.Undo();
        check(!model.QueryType("IfcRelAssociatesMaterial").Any(), "undo material");
    }
}
