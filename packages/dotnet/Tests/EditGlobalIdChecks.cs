namespace SlopIfc.Tests;

internal static class EditGlobalIdChecks
{
    internal static void Run(Action<bool, string> check)
    {
        const string guid = "071mS71mS71mS71mS71mS7";
        using var model = IfcEditModel.Create(IfcEditSchema.Ifc4);
        var group = new IfcTypedEntity("IfcGroup", [guid, null, "G", null, null]);
        try
        {
            using var tx = model.BeginTransaction();
            tx.CreateTyped([group, group]);
            check(false, "a duplicate in the same typed batch should fail at creation");
        }
        catch (IfcEditException e)
        {
            check(e.Code == IfcEditErrorCode.DuplicateGlobalId &&
                e.Details is { RequestIndex: 1, AttributeIndex: 0, AttributeName: "GlobalId", ReceivedKind: guid } &&
                e.Message.Contains(guid), $"duplicate row and GlobalId diagnostic: {e.Message}");
        }
        check(model.FindByGuid(guid) == null, "failed batch published no rows");
        ulong id;
        using (var tx = model.BeginTransaction())
        {
            id = tx.CreateTyped([group])[0];
            check(model.FindByGuid(guid) == null, "lookup excludes staged creates");
            tx.Publish();
        }
        using var saved = model.SaveBuffered();
        using var reopened = IfcEditModel.Open(saved.Bytes.ToArray());
        check(reopened.FindByGuid(guid)?.ExpressId == id, "find the saved group");
        try
        {
            using var tx = reopened.BeginTransaction();
            tx.CreateNamed("IfcWall", new Dictionary<string, IfcEditValue?> { ["GlobalId"] = guid });
            check(false, "named create should reject a GlobalId held by another class");
        }
        catch (IfcEditException e)
        {
            check(e.Code == IfcEditErrorCode.DuplicateGlobalId && e.Details?.ReceivedKind == guid,
                $"named duplicate diagnostic: {e.Message}");
        }
        Parallel.For(0, 100, i => {
            if (reopened.FindByGuid(guid)?.ExpressId != id || reopened.FindByGuid(i.ToString("D22")) != null)
                throw new InvalidOperationException("concurrent GUID lookup returned a different entity");
        });
    }
}
