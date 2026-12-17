using System.Text;
using System.Windows.Forms;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

public sealed record InspectionResult(string Report, PropertyRow[] Rows, bool Truncated);

public sealed class ElementInspectorComponent : AsyncComponent<InspectionResult>
{
    public ElementInspectorComponent() : base("Element Inspector", "IFC Inspect", "Inspect one element with a readable report grouped by set and typed property, quantity and material rows.", DataGroup, GH_Exposure.secondary) { }
    public override Guid ComponentGuid => new("20b42380-54ad-4830-b8a1-2c7c6350e27c");
    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Elements in branch order; Index chooses one.", GH_ParamAccess.tree);
        p.AddIntegerParameter("Index", "Index", "Zero-based element index. Right-click for previous/next.", GH_ParamAccess.tree, 0);
        p.AddBooleanParameter("Include type", "Type", "Include separate type assignments.", GH_ParamAccess.tree, true);
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddTextParameter("Report", "Report", "Readable report grouped by set, including provenance and extraction status.", GH_ParamAccess.item);
        p.AddTextParameter("Set names", "Sets", "Property/quantity set names, or Material.", GH_ParamAccess.tree);
        p.AddTextParameter("Keys", "Keys", "Keys within each set.", GH_ParamAccess.tree);
        p.AddGenericParameter("Values", "Values", "Typed values; null for omitted or UNKNOWN.", GH_ParamAccess.tree);
        p.AddTextParameter("Units", "Units", "Readable units, without numerical conversion.", GH_ParamAccess.tree);
        p.AddTextParameter("Source", "Source", "Occurrence/type provenance and explicit/resolved unit notes.", GH_ParamAccess.tree);
        p.AddParameter(new ElementParameter(), "Element", "Element", "The inspected element; wire to IFC Preview Highlight. Previous/Next changes this output with the report.", GH_ParamAccess.item);
    }
    protected override void Solve(IGH_DataAccess data)
    {
        var elements = Items<ElementGoo>(data, 0);
        EntityInputs.Validate(elements);
        var index = Single<GH_Integer>(data, 1).Value;
        if (index < 0 || index >= elements.Count) throw new ArgumentException($"Index {index} is out of range for {elements.Count} elements.");
        var selected = elements[index];
        var include = Single<GH_Boolean>(data, 2).Value;
        Compute((selected.Value, include), token =>
        {
            var semantic = selected.Value.Session.QuerySemantics([selected.Value.ExpressId], include, token)[selected.Value.ExpressId];
            var rows = semantic.Rows.Take(2048).ToArray();
            var text = new StringBuilder(selected.ToString()).AppendLine().AppendLine("Extraction: " + semantic.Status);
            var truncated = semantic.Rows.Length > rows.Length;
            string Clip(string value) { if (value.Length <= 2048) return value; truncated = true; return value[..2047] + "…"; }
            foreach (var set in rows.GroupBy(r => r.Set))
            {
                token.ThrowIfCancellationRequested();
                text.AppendLine().AppendLine(Clip(set.Key));
                foreach (var row in set)
                {
                    text.Append("  ").Append(Clip(row.Key)).Append(": ").Append(Clip(row.Value?.ToString() ?? "null"));
                    if (row.Unit.Length > 0) text.Append(' ').Append(Clip(row.Unit));
                    text.AppendLine().Append("    ").AppendLine(Clip(row.Source));
                    if (text.Length > 131072) { truncated = true; break; }
                }
                if (text.Length > 131072) break;
            }
            if (truncated) text.AppendLine("Display truncated; use Element Properties for all structured rows.");
            return new InspectionResult(text.ToString(), rows, truncated);
        }, result =>
        {
            EntityInputs.Validate([selected]);
            data.SetData(0, result.Report);
            data.SetData(6, selected.Duplicate());
            for (var i = 0; i < 5; i++)
            {
                var tree = new GH_Structure<IGH_Goo>(); var path = new GH_Path(0); tree.EnsurePath(path);
                foreach (var row in result.Rows) tree.Append(ElementPropertiesComponent.Field(row, i)!, path);
                data.SetDataTree(i + 1, tree);
            }
            Message = $"{index + 1:N0}/{elements.Count:N0} · {result.Rows.Length:N0} rows";
            if (result.Truncated) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, "Inspector display truncated; use Element Properties for all structured rows.");
        });
    }
    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        var parameter = (global::Grasshopper.Kernel.Parameters.Param_Integer)Params.Input[1];
        var index = parameter.PersistentData.AllData(true).OfType<GH_Integer>().FirstOrDefault()?.Value ?? 0;
        var count = Params.Input[0].VolatileDataCount;
        void Move(int value)
        {
            RecordUndoEvent("Inspect element"); parameter.PersistentData.Clear(); parameter.PersistentData.Append(new GH_Integer(value));
            parameter.ExpireSolution(false); ExpireSolution(true);
        }
        Menu_AppendItem(menu, "Previous element", (_, _) => Move(index - 1), parameter.SourceCount == 0 && index > 0);
        Menu_AppendItem(menu, "Next element", (_, _) => Move(index + 1), parameter.SourceCount == 0 && index + 1 < count);
    }
}
