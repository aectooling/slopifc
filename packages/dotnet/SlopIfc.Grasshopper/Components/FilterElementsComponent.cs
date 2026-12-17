using System.Windows.Forms;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

public sealed class FilterElementsComponent : AsyncComponent<ElementMask>
{
    public FilterElementsComponent() : base("Filter Elements", "IFC Filter", "Filter by any attribute/property/quantity key. Null/UNKNOWN values only match missing; type mismatches never match, including ≠. Matched/Rejected retain input paths; Mask retains every slot.", SelectGroup, GH_Exposure.secondary) { }
    public override Guid ComponentGuid => new("f8af0705-d227-4649-9031-8b3831c449cd");
    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Incoming Element tree.", GH_ParamAccess.tree);
        p.AddTextParameter("Key", "Key", "Attribute, qualified or bare property/quantity key, Storey, Type, Material or TypeName.", GH_ParamAccess.tree, "Name");
        p.AddTextParameter("Condition", "Condition", "Right-click to choose, or wire e.g. > 3.5, between 2 4, = true, contains Ext. Inline values take precedence over Value.", GH_ParamAccess.tree, "exists");
        p.AddGenericParameter("Value", "Value", "Typed comparison value; between accepts two numbers as text. Null values only match missing.", GH_ParamAccess.tree); p[3].Optional = true;
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Matched", "Matched", "Matching elements, preserving input paths and empty branches.", GH_ParamAccess.tree);
        p.AddParameter(new ElementParameter(), "Rejected", "Rejected", "Remaining elements, preserving input paths and empty branches.", GH_ParamAccess.tree);
        p.AddBooleanParameter("Mask", "Mask", "One boolean for every input element, with the same paths and order.", GH_ParamAccess.tree);
    }
    protected override void Solve(IGH_DataAccess data)
    {
        var input = new ElementTree(data, 0); var key = Single<GH_String>(data, 1).Value.Trim();
        var expression = Single<GH_String>(data, 2).Value;
        var values = Items<IGH_Goo>(data, 3);
        if (values.Count > 1) throw new ArgumentException("Provide exactly one comparison Value (between takes text such as 2 4).");
        var value = values.SingleOrDefault()?.Duplicate();
        var condition = ElementCondition.Parse(expression, value);
        Compute((input.Key, key, expression, value?.GetType(), value?.ToString()), (token, report) => ElementOperations.Filter(input.Elements, key, condition, token, report), result =>
        {
            EntityInputs.Validate(input.Elements);
            var outputs = input.FilterOutputs(result.Mask);
            data.SetDataTree(0, outputs.Matched);
            data.SetDataTree(1, outputs.Rejected);
            data.SetDataTree(2, outputs.Mask);
            if (result.Problems > 0) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"{result.Problems} values have ambiguous relationships or conflicting assignments; treated as null.");
            Message = $"{result.Mask.Count(v => v):N0}/{result.Mask.Length:N0} matched";
        });
    }
    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        var picker = Menu_AppendItem(menu, "Choose condition");
        if (Params.Input[2].SourceCount > 0) picker.DropDown.Items.Add(new ToolStripMenuItem("Wired Condition overrides menu choices") { Enabled = false });
        foreach (var choice in ElementCondition.Choices)
            Menu_AppendItem(picker.DropDown, choice, (_, _) =>
            {
                RecordUndoEvent("Choose condition");
                var input = (global::Grasshopper.Kernel.Parameters.Param_String)Params.Input[2];
                input.PersistentData.Clear(); input.PersistentData.Append(new GH_String(choice)); input.ExpireSolution(false); ExpireSolution(true);
            }, Params.Input[2].SourceCount == 0);
    }
}
