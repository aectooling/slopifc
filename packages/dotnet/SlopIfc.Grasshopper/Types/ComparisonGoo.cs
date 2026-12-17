using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;

namespace SlopIfc.Grasshopper.Types;

/// <summary>An M7 compare result owned by one IFC Diff. Duplicates share it; IFC Diff releases it when it
/// publishes a replacement or is removed.</summary>
public sealed class ComparisonGoo : GH_Goo<ModelComparison>
{
    public ComparisonGoo() { }
    public ComparisonGoo(ModelComparison comparison) => Value = comparison;
    public override bool IsValid => Value?.IsAlive == true;
    public override string IsValidWhyNot => IsValid ? string.Empty : "IFC comparison was released or one of its models closed; recompute IFC Diff.";
    public override string TypeName => "IFC Comparison";
    public override string TypeDescription => "A comparison of two IFC models from IFC Diff, read by Diff Details.";
    public override IGH_Goo Duplicate() => new ComparisonGoo { Value = Value };
    public override string ToString() => Value is null ? "Empty IFC comparison" : IsValid ? Value.ToString() : "Released IFC comparison";
}

public sealed class ComparisonParameter : GH_Param<ComparisonGoo>
{
    public ComparisonParameter() : base("IFC Comparison", "Comparison", "A comparison from IFC Diff.", "SlopIfc", "1 Model", GH_ParamAccess.item) { }
    public override Guid ComponentGuid => new("e2b6c4a1-7f53-4d8e-9a21-5c0b3f6d7e84");
    protected override System.Drawing.Bitmap Icon => ComponentIcons.Get("IFC Comparison");
}
