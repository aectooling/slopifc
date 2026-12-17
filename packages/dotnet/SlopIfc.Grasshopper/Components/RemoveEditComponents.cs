using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>Builds Remove Property Set edits (E9). Apply drops the named set from each element
/// through the core's removal helper: a set other elements share is kept for them.</summary>
public sealed class RemovePropertySetComponent : EditComponent
{
    public RemovePropertySetComponent() : base("Remove Property Set", "IFC Remove Pset",
        "Build edits that remove a property set from elements. A set other elements share stays with them. A set an element only inherits from its type is refused; remove it from the type.") { }
    public override Guid ComponentGuid => new("6d0e3b7a-91c4-4f2e-b8a5-0c7d29e4f613");
    protected override int[] Required => [0, 1];

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddGenericParameter("Elements", "Elements", "IFC Elements or type objects, or 22-character GlobalIds.", GH_ParamAccess.tree);
        p.AddTextParameter("Pset", "Pset", "The property set name, such as Pset_WallCommon.", GH_ParamAccess.tree);
    }

    protected override EditItem? Build(IGH_Goo?[] row, string[] names)
    {
        var (target, type, name) = EditValues.Target(row[0]!, names[0]);
        var set = (row[1]!.ScriptVariable() as string ?? row[1]!.ToString() ?? "").Trim();
        if (set.Length == 0) return null;
        if (set.StartsWith("Qto_", StringComparison.OrdinalIgnoreCase))
            throw new ArgumentException($"{names[1]} \"{set}\" is a quantity set. Quantities are not editable in this version.");
        return new(new IfcEdit { Operation = IfcEditOperation.RemovePropertySet, Target = target, PropertySet = set }, type, name);
    }
}

/// <summary>Builds Delete Element edits (E9). Apply removes each product through the core's
/// product removal helper: its relationships, placement, representation and own property sets go
/// with it, and a delete another record still needs is refused with that record in Report.</summary>
public sealed class DeleteElementsComponent : EditComponent
{
    public DeleteElementsComponent() : base("Delete Elements", "IFC Delete",
        "Build edits that delete elements. Their relationships, placement, geometry and own property sets go with them. A delete another record still needs is refused; Report names the record.") { }
    public override Guid ComponentGuid => new("b4f1a8c2-3e67-4d90-9a1b-5e8c7d2f0a46");
    protected override int[] Required => [0];

    protected override void RegisterInputParams(GH_InputParamManager p) =>
        p.AddGenericParameter("Elements", "Elements", "IFC Elements, or 22-character GlobalIds. Deleted together, in one Apply.", GH_ParamAccess.tree);

    protected override EditItem? Build(IGH_Goo?[] row, string[] names)
    {
        var (target, type, name) = EditValues.Target(row[0]!, names[0]);
        return new(new IfcEdit { Operation = IfcEditOperation.DeleteElement, Target = target }, type, name);
    }
}
