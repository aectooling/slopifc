using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Parameters;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

public sealed class FindElementComponent : AsyncComponent<FindResult>
{
    public FindElementComponent() : base("Find Element", "IFC Find", "Find matching elements by GlobalId or full-width Express ID. Input paths and duplicate requests remain aligned.", SelectGroup, GH_Exposure.tertiary) { }
    public override Guid ComponentGuid => new("9f914def-e432-454c-a619-181520155427");
    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "One live model.", GH_ParamAccess.tree);
        p.AddParameter(new GlobalIdParameter(), "GlobalIds", "GlobalIds", "GlobalId text or IFC Elements from any model, matched by case-sensitive GlobalId.", GH_ParamAccess.tree);
        p[1].Optional = true;
        p.AddTextParameter("Express IDs", "IDs", "Express ID tree as decimal text (optional # prefix); text preserves uint64 precision.", GH_ParamAccess.tree); p[2].Optional = true;
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p) =>
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Aligned nulls for missing IDs. With both inputs populated, prefix paths with {0} for GlobalIds and {1} for Express IDs.", GH_ParamAccess.tree);
    protected override void Solve(IGH_DataAccess data)
    {
        var model = Single<ModelGoo>(data, 0); if (!model.IsValid) throw new InvalidOperationException(model.IsValidWhyNot);
        data.GetDataTree<GH_String>(1, out var guids); data.GetDataTree<GH_String>(2, out var ids);
        guids ??= new(); ids ??= new();
        var globalIds = guids.Branches.SelectMany(branch => branch.Select(value => value?.Value ?? "")).ToArray();
        var expressIds = ids.Branches.SelectMany(branch => branch.Select(value => value?.Value ?? "")).ToArray();
        var both = guids.DataCount > 0 && ids.DataCount > 0;
        var paths = new[] { guids, ids }.SelectMany((tree, source) => tree.Paths.Select((path, i) =>
            (Input: source == 0 ? "GlobalIds" : "Express IDs", Path: path,
                Output: both ? new GH_Path(new[] { source }.Concat(path.Indices).ToArray()) : new GH_Path(path),
                Count: tree.Branches[i].Count))).ToArray();
        Compute((model.Value, string.Concat(globalIds.Select(value => $"{value.Length}:{value}")),
                string.Concat(expressIds.Select(value => $"{value.Length}:{value}")),
                string.Join("|", paths.Select(p => p.Input + p.Path + ":" + p.Count))),
            token => model.Value.FindElementsWithDiagnostics(globalIds, expressIds, token), result =>
        {
            ObjectDisposedException.ThrowIf(!model.Value.IsAlive, model.Value);
            var tree = new GH_Structure<IGH_Goo>(); var index = 0;
            foreach (var branch in paths)
            {
                tree.EnsurePath(branch.Output);
                for (var i = 0; i < branch.Count; i++, index++)
                {
                    tree.Append(result.Elements[index]?.Duplicate()!, branch.Output);
                    if (result.Warnings[index] is { } warning)
                        AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"{branch.Input} {branch.Path} item {i + 1}: {warning}");
                }
            }
            data.SetDataTree(0, tree);
            Message = $"{result.Elements.Count(element => element is not null):N0}/{result.Elements.Length:N0} found";
        });
    }

    private sealed class GlobalIdParameter : Param_String
    {
        protected override GH_String PreferredCast(object data)
        {
            // GH_String.CastFrom uses ToString before GH tries the source's CastTo.
            // Prefer the GlobalId cast here and retain empty slots for non-IfcRoot entities.
            if (data is GH_ObjectWrapper wrapper) data = wrapper.Value;
            if (data is not ElementGoo element) return base.PreferredCast(data);
            GH_String text = new(string.Empty);
            element.CastTo(ref text);
            return text;
        }
    }
}
