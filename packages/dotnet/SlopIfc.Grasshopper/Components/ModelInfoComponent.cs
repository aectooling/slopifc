using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

public sealed class ModelInfoComponent : AsyncComponent<string>
{
    public ModelInfoComponent() : base("Model Info", "IFC Model Info", "Describe an opened IFC model and its source.", ModelGroup, GH_Exposure.secondary) { }
    public override Guid ComponentGuid => new("6361bd10-27d8-44c7-80cb-bf286ebcfea6");

    protected override void RegisterInputParams(GH_InputParamManager p) =>
        p.AddParameter(new ModelParameter(), "Model", "Model", "One live IFC model.", GH_ParamAccess.tree);

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddTextParameter("Schema", "Schema", "IFC schema.", GH_ParamAccess.item);
        p.AddTextParameter("Project", "Project", "Authored project names.", GH_ParamAccess.item);
        p.AddTextParameter("Units", "Units", "Authored project unit definitions.", GH_ParamAccess.item);
        p.AddTextParameter("Georeferencing", "Georeferencing", "CRS and map operation metadata, including support status.", GH_ParamAccess.item);
        p.AddTextParameter("Types", "Types", "Concrete IFC types present in the model, sorted by name.", GH_ParamAccess.list);
        p.AddIntegerParameter("Counts", "Counts", "Entity counts aligned with Types.", GH_ParamAccess.list);
        p.AddIntegerParameter("Entities", "Entities", "Total entity count.", GH_ParamAccess.item);
        p.AddTextParameter("Source", "Source", "IFC path and SHA-256 of the source file.", GH_ParamAccess.item);
    }

    protected override void Solve(IGH_DataAccess data)
    {
        var model = Single<ModelGoo>(data, 0);
        if (!model.IsValid) throw new InvalidOperationException(model.IsValidWhyNot);
        var session = model.Value;
        data.SetData(0, session.Schema);
        data.SetData(6, Integer(session.EntityCount));
        // An Apply result computes its details on first use, which scans every overlay row: the
        // worker reads them with the digest, and the solve thread only publishes.
        void Details()
        {
            data.SetData(1, session.ProjectName);
            data.SetData(2, session.UnitsSummary);
            data.SetData(3, session.GeoreferencingSummary);
            data.SetDataList(4, session.AvailableTypes.Select(type => type.Type));
            data.SetDataList(5, session.AvailableTypes.Select(type => Integer(type.Count)));
        }
        var ready = session.DetailsReady;
        if (ready) Details();
        Compute(session, token =>
        {
            if (!ready) session.EnsureDetails(token);
            return session.GetSourceDigest(token);
        }, digest =>
        {
            ObjectDisposedException.ThrowIf(!session.IsAlive, session);
            if (!ready) Details();
            data.SetData(7, $"Path: {session.Path}\nSHA-256: {digest}");
        });
        if (session.EntityCount > int.MaxValue)
            AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, "Entity counts outside Grasshopper's Integer range are blank. See Open IFC's Info for the exact total.");
    }

    private static GH_Integer? Integer(ulong count) => count <= int.MaxValue ? new GH_Integer((int)count) : null;
}
