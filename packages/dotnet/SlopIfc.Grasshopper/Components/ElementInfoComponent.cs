using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

public sealed record ElementInfoResult(IGH_Goo?[][] Columns, string[] Warnings);

public sealed class ElementInfoComponent : AsyncComponent<ElementInfoResult>
{
    public ElementInfoComponent() : base("Element Info", "IFC Info", "Read aligned element identity, attributes, storey and type object. Input paths and missing values are preserved.", DataGroup) { }
    public override Guid ComponentGuid => new("e9a40fb8-8fa2-4659-bdd6-943c8348f5e2");
    protected override void RegisterInputParams(GH_InputParamManager p) =>
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Elements to describe.", GH_ParamAccess.tree);
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        foreach (var name in new[] { "Name", "IFC type", "GlobalId", "Express ID", "ObjectType", "PredefinedType", "Tag", "Description" })
            p.AddGenericParameter(name, name, "Aligned " + name + "; null when absent. Full-width Express IDs use text.", GH_ParamAccess.tree);
        p.AddParameter(new ElementParameter(), "Storey", "Storey", "Storey through containment and aggregation; null when unavailable.", GH_ParamAccess.tree);
        p.AddTextParameter("Storey name", "Storey name", "Name of the resolved storey.", GH_ParamAccess.tree);
        p.AddParameter(new ElementParameter(), "Type object", "Type object", "Assigned IFC type object; null when unavailable.", GH_ParamAccess.tree);
        p.AddTextParameter("Type name", "Type name", "Name of the assigned type object.", GH_ParamAccess.tree);
        p.AddTextParameter("Source", "Source", "Relationship provenance or ambiguous storey/type candidates.", GH_ParamAccess.tree);
    }
    public static ElementInfoResult Read(ElementGoo[] elements, CancellationToken token, Action<string>? report = null)
    {
        EntityInputs.Validate(elements);
        var columns = Enumerable.Range(0, 13).Select(_ => new IGH_Goo?[elements.Length]).ToArray();
        var warnings = new List<string>();
        foreach (var group in elements.Select((element, i) => (element, i)).GroupBy(e => e.element.Value.Session))
            group.Key.Read((model, cancellation) =>
            {
                var rows = group.ToArray();
                var index = group.Key.GetSpatialIndex(cancellation);
                var targets = new Dictionary<ulong, ElementGoo>();
                ElementGoo? Target(ulong? id)
                {
                    if (id is null) return null;
                    if (!targets.TryGetValue(id.Value, out var goo)) targets[id.Value] = goo = group.Key.Capture(EntityInputs.Resolve(model, id.Value));
                    return goo;
                }
                for (var j = 0; j < rows.Length; j++)
                {
                    cancellation.ThrowIfCancellationRequested();
                    var (element, i) = rows[j];
                    var reference = element.Value;
                    var entity = EntityInputs.Resolve(model, reference.ExpressId);
                    columns[0][i] = reference.Name.Length > 0 ? new GH_String(reference.Name) : null;
                    columns[1][i] = new GH_String(reference.ConcreteType);
                    columns[2][i] = reference.GlobalId is { } guid ? new GH_String(guid) : null;
                    columns[3][i] = reference.ExpressId <= int.MaxValue ? new GH_Integer((int)reference.ExpressId) : new GH_String(reference.ExpressId.ToString(System.Globalization.CultureInfo.InvariantCulture));
                    var attrs = new[] { "ObjectType", "PredefinedType", "Tag", "Description" };
                    for (var a = 0; a < attrs.Length; a++)
                        if (group.Key.AttributeIndex(entity, attrs[a]) is { } attr) columns[4 + a][i] = group.Key.ReadValue(model, entity, [attr], cancellation);
                    var storeyResult = index.ResolveStorey(reference.ExpressId, cancellation);
                    var typeResult = index.ResolveType(reference.ExpressId);
                    var storey = Target(storeyResult.Id);
                    var type = Target(typeResult.Id);
                    var source = storeyResult.Source + "; " + typeResult.Source;
                    columns[12][i] = new GH_String(source);
                    if (storeyResult.Ambiguous || typeResult.Ambiguous) warnings.Add($"#{reference.ExpressId}: " + source);
                    columns[8][i] = storey; columns[9][i] = storey is null || storey.Value.Name.Length == 0 ? null : new GH_String(storey.Value.Name);
                    columns[10][i] = type; columns[11][i] = type is null || type.Value.Name.Length == 0 ? null : new GH_String(type.Value.Name);
                    if ((j + 1) % 512 == 0 || j + 1 == rows.Length) report?.Invoke($"Reading element info {j + 1}/{rows.Length}");
                }
                return true;
            }, token);
        return new(columns, warnings.ToArray());
    }
    protected override void Solve(IGH_DataAccess data)
    {
        var input = new ElementTree(data, 0);
        Compute(input.Key, (token, report) => Read(input.Elements, token, report), result =>
        {
            EntityInputs.Validate(input.Elements);
            for (var i = 0; i < result.Columns.Length; i++) data.SetDataTree(i, input.Aligned(result.Columns[i]));
            if (result.Warnings.Length > 0) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"{result.Warnings.Length} elements have ambiguous relationships. " + string.Join(" | ", result.Warnings.Take(8)) + (result.Warnings.Length > 8 ? " | See Source for remaining candidates." : ""));
            Message = $"{input.Elements.Length:N0} elements";
        });
    }
}
