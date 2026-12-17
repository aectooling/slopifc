using System.Windows.Forms;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

public sealed class SpatialTreeComponent : AsyncComponent<SpatialTreeResult>
{
    public SpatialTreeComponent() : base("Spatial Tree", "IFC Spatial", "Browse Project/Site/Building/Storey/Space. All output branches align; missing elevations are null.", SelectGroup) { }
    public override Guid ComponentGuid => new("74478979-f0c8-4013-8705-943d81789f3c");
    public bool IncludeSpaces
    {
        get => GetValue("IncludeSpaces", false);
        set { RecordUndoEvent("Include spaces"); SetValue("IncludeSpaces", value); Reset(); ExpireSolution(true); }
    }
    protected override void RegisterInputParams(GH_InputParamManager p) => p.AddParameter(new ModelParameter(), "Model", "Model", "One live model.", GH_ParamAccess.tree);
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Nodes", "Nodes", "One spatial element per hierarchy branch.", GH_ParamAccess.tree);
        p.AddTextParameter("Paths", "Paths", "Readable hierarchy paths.", GH_ParamAccess.tree);
        p.AddTextParameter("Names", "Names", "Authored spatial names.", GH_ParamAccess.tree);
        p.AddTextParameter("Kinds", "Kinds", "IFC spatial classes.", GH_ParamAccess.tree);
        p.AddNumberParameter("Elevations", "Elevations", "Storey elevations converted from IFC project length units to Rhino document units; null for other nodes or unresolved units.", GH_ParamAccess.tree);
        p.AddParameter(new ElementParameter(), "Contained", "Contained", "Directly contained and aggregated non-spatial Elements, recursively including aggregated children. Hidden spaces roll their contents up to the nearest visible spatial ancestor. One branch per node.", GH_ParamAccess.tree);
    }
    protected override void Solve(IGH_DataAccess data)
    {
        var model = Single<ModelGoo>(data, 0);
        if (!model.IsValid) throw new InvalidOperationException(model.IsValidWhyNot);
        var units = global::Rhino.RhinoDoc.ActiveDoc?.ModelUnitSystem ?? global::Rhino.UnitSystem.Meters;
        if (units is global::Rhino.UnitSystem.None or global::Rhino.UnitSystem.CustomUnits or global::Rhino.UnitSystem.Unset) throw new ArgumentException("Choose standard Rhino document length units.");
        var scale = global::Rhino.RhinoMath.UnitScale(global::Rhino.UnitSystem.Meters, units); var spaces = IncludeSpaces;
        Compute((model.Value, spaces, scale), token => model.Value.SpatialTree(spaces, scale, token), result =>
        {
            ObjectDisposedException.ThrowIf(!model.Value.IsAlive, model.Value);
            var trees = Enumerable.Range(0, 6).Select(_ => new GH_Structure<IGH_Goo>()).ToArray();
            foreach (var node in result.Nodes)
            {
                var path = new GH_Path(node.Branch);
                trees[0].Append(node.Element.Duplicate(), path); trees[1].Append(new GH_String(node.Path), path);
                trees[2].Append(new GH_String(node.Element.Value.Name), path); trees[3].Append(new GH_String(node.Element.Value.ConcreteType), path);
                trees[4].Append(node.Elevation is { } elevation ? new GH_Number(elevation) : null!, path);
                trees[5].EnsurePath(path); foreach (var element in node.Contained) trees[5].Append(element.Duplicate(), path);
            }
            for (var i = 0; i < trees.Length; i++) data.SetDataTree(i, trees[i]);
            foreach (var warning in result.Warnings.Take(12)) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, warning);
            if (result.Warnings.Length > 12) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"{result.Warnings.Length - 12} additional hierarchy/unit warnings.");
            Message = $"{result.Nodes.Length:N0} spatial nodes";
        });
    }
    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    { base.AppendAdditionalComponentMenuItems(menu); Menu_AppendItem(menu, "Include spaces", (_, _) => IncludeSpaces = !IncludeSpaces, true, IncludeSpaces); }
}
