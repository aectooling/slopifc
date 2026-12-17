using System.Windows.Forms;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

public sealed class GroupElementsComponent : AsyncComponent<ElementGroups>
{
    public GroupElementsComponent() : base("Group Elements", "IFC Group", "Group by Type, Storey, Material, TypeName or any key. Labels sort naturally; missing/UNKNOWN/conflicting values form (none), sorted last.", SelectGroup, GH_Exposure.secondary) { }
    public override Guid ComponentGuid => new("fd1ca292-8f36-45c4-ad36-f1565339bc44");
    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Elements to group, from one or more models.", GH_ParamAccess.tree);
        p.AddTextParameter("By", "By", "Type, Storey, Material, TypeName or any attribute/property/quantity key.", GH_ParamAccess.tree, "Type");
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Groups", "Groups", "One branch {i} per naturally sorted group.", GH_ParamAccess.tree);
        p.AddTextParameter("Labels", "Labels", "Group label at each branch {i}; references group by element identity and append #id only for duplicate names. Missing values use (none), last.", GH_ParamAccess.tree);
        p.AddIntegerParameter("Counts", "Counts", "Element count at each branch {i}.", GH_ParamAccess.tree);
    }
    protected override void Solve(IGH_DataAccess data)
    {
        var input = new ElementTree(data, 0); var key = Single<GH_String>(data, 1).Value.Trim();
        Compute((input.Key, key), (token, report) => ElementOperations.Group(input.Elements, key, token, report), result =>
        {
            EntityInputs.Validate(input.Elements);
            var groups = new GH_Structure<IGH_Goo>(); var labels = new GH_Structure<GH_String>(); var counts = new GH_Structure<GH_Integer>();
            for (var i = 0; i < result.Groups.Length; i++)
            {
                var path = new GH_Path(i); groups.EnsurePath(path);
                foreach (var element in result.Groups[i]) groups.Append(element.Duplicate(), path);
                labels.Append(new GH_String(result.Labels[i]), path); counts.Append(new GH_Integer(result.Groups[i].Length), path);
            }
            data.SetDataTree(0, groups); data.SetDataTree(1, labels); data.SetDataTree(2, counts);
            if (result.Problems > 0) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"{result.Problems} ambiguous/conflicting values are in (none).");
            Message = $"{result.Groups.Length:N0} groups";
        });
    }
    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        var picker = Menu_AppendItem(menu, "Group by");
        if (Params.Input[1].SourceCount > 0) picker.DropDown.Items.Add(new ToolStripMenuItem("Wired By overrides menu choices") { Enabled = false });
        var search = new ToolStripTextBox { AccessibleName = "Group by key", ToolTipText = "Enter any key, then press Enter" }; picker.DropDown.Items.Add(search);
        void Choose(string key)
        {
            RecordUndoEvent("Group by key"); var input = (global::Grasshopper.Kernel.Parameters.Param_String)Params.Input[1];
            input.PersistentData.Clear(); input.PersistentData.Append(new GH_String(key)); input.ExpireSolution(false); ExpireSolution(true);
        }
        search.Enabled = Params.Input[1].SourceCount == 0;
        search.KeyDown += (_, e) => { if (e.KeyCode == Keys.Enter && !string.IsNullOrWhiteSpace(search.Text)) { Choose(search.Text.Trim()); e.SuppressKeyPress = true; } };
        foreach (var key in new[] { "Type", "Storey", "Material", "TypeName", "Name" })
            Menu_AppendItem(picker.DropDown, key, (_, _) => Choose(key), Params.Input[1].SourceCount == 0);
    }
}
