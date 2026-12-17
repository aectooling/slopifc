using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

public sealed record ElementPropertiesResult(PropertyRow[][] Rows);

public sealed class ElementPropertiesComponent : AsyncComponent<ElementPropertiesResult>
{
    public ElementPropertiesComponent() : base("Element Properties", "IFC Properties", "Browse properties, quantities and material rows. Each input path gains an element index; occurrence and type rows remain separate.", DataGroup, GH_Exposure.secondary) { }
    public override Guid ComponentGuid => new("254df1ee-740c-4fa7-a052-f2e61eca48ad");
    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Incoming element tree.", GH_ParamAccess.tree);
        p.AddBooleanParameter("Include type", "Type", "Include separate type assignments.", GH_ParamAccess.tree, true);
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddTextParameter("Set names", "Sets", "Property/quantity set names, or Material.", GH_ParamAccess.tree);
        p.AddTextParameter("Keys", "Keys", "Keys within each set.", GH_ParamAccess.tree);
        p.AddGenericParameter("Values", "Values", "Typed values; null for omitted or UNKNOWN.", GH_ParamAccess.tree);
        p.AddTextParameter("Units", "Units", "Readable units, without numerical conversion.", GH_ParamAccess.tree);
        p.AddTextParameter("Source", "Source", "Occurrence/type provenance and explicit/resolved unit notes.", GH_ParamAccess.tree);
    }
    internal static IGH_Goo? Field(PropertyRow row, int field) => field switch
    {
        0 => new GH_String(row.Set), 1 => new GH_String(row.Key), 2 => row.Value?.Duplicate(),
        3 => new GH_String(row.Unit), _ => new GH_String(row.Source),
    };
    protected override void Solve(IGH_DataAccess data)
    {
        var input = new ElementTree(data, 0);
        var include = Single<GH_Boolean>(data, 1).Value;
        Compute((input.Key, include), (token, report) =>
        {
            var result = new PropertyRow[input.Elements.Length][];
            foreach (var group in input.Elements.Select((e, i) => (e, i)).GroupBy(r => r.e.Value.Session))
            {
                var rows = group.ToArray();
                var semantics = group.Key.QuerySemantics(rows.Select(r => r.e.Value.ExpressId).ToArray(), include, token, report);
                foreach (var (element, i) in rows) { token.ThrowIfCancellationRequested(); result[i] = semantics[element.Value.ExpressId].Rows; }
            }
            return new ElementPropertiesResult(result);
        }, result =>
        {
            EntityInputs.Validate(input.Elements);
            for (var i = 0; i < 5; i++) { var field = i; data.SetDataTree(i, input.PerElement(result.Rows, r => Field(r, field))); }
            Message = $"{input.Elements.Length:N0} elements · {result.Rows.Sum(r => r.Length):N0} rows";
        });
    }
}
