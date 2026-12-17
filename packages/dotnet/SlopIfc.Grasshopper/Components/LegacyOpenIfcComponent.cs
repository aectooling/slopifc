using Grasshopper.Kernel;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

[Obsolete("Use Open IFC and Model Info in new definitions.")]
public sealed class LegacyOpenIfcComponent : IfcComponent
{
    public LegacyOpenIfcComponent() : base("Open IFC", "Open IFC", "Legacy Open IFC. Replace with Open IFC and Model Info.", ModelGroup, GH_Exposure.hidden) { }
    public override Guid ComponentGuid => new("27890e3b-b51f-4f89-a6bf-ce62b8e78ae3");
    public override bool Obsolete => true;

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        // Optional so the migration error also appears on archived examples with a blank Path.
        p.AddTextParameter("Path", "Path", "IFC file path.", GH_ParamAccess.tree);
        p[0].Optional = true;
        p.AddBooleanParameter("Reload", "Reload", "Reopen the file.", GH_ParamAccess.tree, false);
        p[1].Optional = true;
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        // GH restores saved port identities by position. Preserve the full beta.7 signature.
        p.AddParameter(new ModelParameter(), "Model", "Model", "Live IFC model.", GH_ParamAccess.item);
        p.AddTextParameter("Schema", "Schema", "IFC schema.", GH_ParamAccess.item);
        p.AddTextParameter("Entity count", "Count", "Exact decimal entity count.", GH_ParamAccess.item);
        p.AddTextParameter("IFC types", "Types", "Concrete IFC types present in the model.", GH_ParamAccess.list);
        p.AddTextParameter("Type counts", "Counts", "Exact decimal counts aligned with IFC types.", GH_ParamAccess.list);
        p.AddTextParameter("Project name", "Project", "Authored project names.", GH_ParamAccess.item);
        p.AddTextParameter("Units summary", "Units", "Authored units.", GH_ParamAccess.item);
        p.AddTextParameter("Georeferencing summary", "Georeferencing", "CRS and map operation metadata.", GH_ParamAccess.item);
        p.AddTextParameter("Info", "Info", "Model overview.", GH_ParamAccess.item);
    }

    protected override void Solve(IGH_DataAccess data) => AddRuntimeMessage(GH_RuntimeMessageLevel.Error,
        "Replace this legacy Open IFC with Open IFC and reconnect Path, Reload, Model and Info. " +
        "Connect Model to Model Info and move the remaining output wires there. See Migrating older definitions in the SlopIfc README.");
}
