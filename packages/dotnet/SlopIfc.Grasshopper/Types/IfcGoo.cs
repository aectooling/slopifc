using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;

namespace SlopIfc.Grasshopper.Types;

public sealed class ModelGoo : GH_Goo<ModelSession>
{
    public ModelGoo() { }
    public ModelGoo(ModelSession session) => Value = session;
    public override bool IsValid => Value?.IsAlive == true;
    public override string IsValidWhyNot => IsValid ? string.Empty : "IFC model is closed; recompute Open IFC.";
    public override string TypeName => "IFC Model";
    public override string TypeDescription => "A live IFC model owned by Open IFC.";
    public override IGH_Goo Duplicate() => Value is null ? new ModelGoo() : new ModelGoo(Value);
    public override string ToString() => IsValid ? $"{System.IO.Path.GetFileName(Value.Path)}{Edits(Value.EditCount)} · {Value.Schema} · {Value.EntityCount.ToString("N0", System.Globalization.CultureInfo.InvariantCulture)} entities" : "Closed IFC model";
    private static string Edits(int count) => count == 0 ? "" : $" + {count.ToString("N0", System.Globalization.CultureInfo.InvariantCulture)} edit{(count == 1 ? "" : "s")}";
}

public sealed record ElementReference(ModelSession Session, ulong ExpressId, string ConcreteType, string Name, string? GlobalId);

public sealed class ElementGoo : GH_Goo<ElementReference>
{
    public ElementGoo() { }
    public ElementGoo(ModelSession session, ulong id, string concreteType, string name, string? globalId) =>
        Value = new(session, id, concreteType, name, globalId);
    public override bool IsValid => Value?.Session.IsAlive == true;
    public override string IsValidWhyNot => IsValid ? string.Empty : "IFC entity belongs to a closed model; recompute Open IFC.";
    public override string TypeName => "IFC Element";
    public override string TypeDescription => "An IFC element with captured type, Name, GlobalId, Express ID and its live model session.";
    // The identity is immutable; each wrapper can share it and replace its own Value independently.
    public override IGH_Goo Duplicate() => new ElementGoo { Value = Value };
    public override bool CastTo<T>(ref T target)
    {
        if (Value?.GlobalId is { Length: > 0 } globalId)
        {
            if (typeof(T) == typeof(GH_String)) { target = (T)(object)new GH_String(globalId); return true; }
            if (typeof(T) == typeof(string)) { target = (T)(object)globalId; return true; }
        }
        return base.CastTo(ref target);
    }
    public override string ToString() => Value is null ? "Empty IFC element" : !IsValid ? "Closed IFC element" :
        $"{Value.ConcreteType} #{Value.ExpressId}" + (Value.Name.Length == 0 ? string.Empty : $" \"{Value.Name}\"");
}

// These parameters contain volatile references only. Paths/options are saved in
// the ordinary Open IFC input parameters; native handles are never serialized.
public sealed class ModelParameter : GH_Param<ModelGoo>
{
    public ModelParameter() : base("IFC Model", "Model", "A model from Open IFC, New IFC or an authoring component.", "SlopIfc", "1 Model", GH_ParamAccess.item) { }
    public override Guid ComponentGuid => new("bb7df171-b888-48e7-bda5-9f41baedb674");
    protected override System.Drawing.Bitmap Icon => ComponentIcons.Get("IFC Model");
}

public sealed class ElementParameter : GH_Param<ElementGoo>
{
    public ElementParameter() : base("IFC Element", "Element", "An element in a live IFC model.", "SlopIfc", "3 Data", GH_ParamAccess.item) { }
    public override Guid ComponentGuid => new("6c56504f-65b2-4368-ab47-0a1e2bc57dd9");
    protected override System.Drawing.Bitmap Icon => ComponentIcons.Get("IFC Element");
}
