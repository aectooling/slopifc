using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;
using System.Windows.Forms;

namespace SlopIfc.Grasshopper.Components;

public sealed class OpenIfcComponent : AsyncComponent<ModelSession>
{
    private bool reloadWasTrue;
    // The file as the published model, or the failure to open one, last saw it.
    private FileStamp? seen;
    // Reload must read the content, whatever the stamp says.
    private bool reread;
    private ModelSession? current;
    // Every model this component released or discarded whose file is not yet released: published
    // ones, and ones a newer request superseded before they were published.
    private readonly List<ModelSession> draining = [];
    /// <summary>The model this component last published, while it is alive. Write IFC's source
    /// guard reads its captured destination key and source digest.</summary>
    internal ModelSession? CurrentSession => current is { IsAlive: true } session ? session : null;
    public OpenIfcComponent() : base("Open IFC", "Open IFC", "Open an IFC file in the background. Reload invalidates the previous model and its entities.", ModelGroup) { }
    public override Guid ComponentGuid => new("b61409c7-ecc1-4f2b-84cb-3501ed133c0d");

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddTextParameter("Path", "Path", "One absolute IFC file path. Right-click Choose IFC file; the Yak sample is misc/planar-opening.ifc.", GH_ParamAccess.tree);
        p.AddBooleanParameter("Reload", "Reload", "A false-to-true transition reopens the file.", GH_ParamAccess.tree, false);
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "Live IFC model.", GH_ParamAccess.item);
        p.AddTextParameter("Info", "Info", "File, size, schema, entity count, products by type and storeys.", GH_ParamAccess.item);
    }
    protected override void Release(ModelSession session)
    {
        current = null;
        Drain(session);
    }
    protected override void Discard(ModelSession session) => Drain(session);
    private void Drain(ModelSession session)
    {
        lock (draining)
        {
            draining.RemoveAll(s => s.SourceReleased.IsCompleted);
            draining.Add(session);
        }
        session.Dispose();
    }
    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        Menu_AppendItem(menu, "Choose IFC file…", (_, _) =>
        {
            using var dialog = new OpenFileDialog { Filter = "IFC files (*.ifc)|*.ifc|All files (*.*)|*.*", CheckFileExists = true };
            if (dialog.ShowDialog() != DialogResult.OK) return;
            RecordUndoEvent("Choose IFC file");
            var path = (global::Grasshopper.Kernel.Parameters.Param_String)Params.Input[0];
            path.PersistentData.Clear();
            path.PersistentData.Append(new GH_String(dialog.FileName));
            path.ExpireSolution(false);
            ExpireSolution(true);
        }, Params.Input[0].SourceCount == 0);
    }
    protected override void Solve(IGH_DataAccess data)
    {
        var reload = Single<GH_Boolean>(data, 1).Value;
        reread |= reload && !reloadWasTrue;
        reloadWasTrue = reload;
        var inputPath = Single<GH_String>(data, 0).Value;
        if (string.IsNullOrWhiteSpace(inputPath))
            throw new ArgumentException("Choose an IFC file from this component's menu, or connect a File Path to Path. Try the Yak sample misc/planar-opening.ifc.");
        // Write IFC resolves a relative destination against the saved definition's folder; a
        // relative source spelled the same way is recorded there too (E5 review round 4).
        var definitionFolder = OnPingDocument()?.FilePath is { Length: > 0 } saved ? System.IO.Path.GetDirectoryName(saved) : null;
        Compute((inputPath, FileRevision), (token, report) =>
        {
            // Reload order (section 3.9): while this request runs the component publishes no model,
            // so downstream Applies drop their overlays. Open the new file only once every earlier
            // model of this component (the published one, and any superseded before publication)
            // has released its file: its edit base and Apply results, including a write job that
            // is finishing its installation. One opened model at a time.
            ModelSession[] pending;
            // A model that another Open IFC still uses does not close, so nobody waits for it.
            lock (draining) pending = draining.Where(s => !s.IsAlive && !s.SourceReleased.IsCompleted).ToArray();
            if (pending.Length > 0)
            {
                report("Reloading");
                foreach (var session in pending) session.SourceReleased.Wait(token);
            }
            seen = null;
            var path = System.IO.Path.GetFullPath(inputPath);
            seen = FileStamp.Of(path);
            if (seen is null) throw new FileNotFoundException($"IFC file does not exist: {path}", path);
            return ModelSession.Open(path, token, report, inputPath, definitionFolder);
        }, session =>
        {
            current = session;
            data.SetData(0, new ModelGoo(session));
            data.SetData(1, session.Info);
            Message = $"{session.EntityCount:N0} entities";
        });
        if (IsWorking) reread = false; // The running request reads the content.
        var (model, demand) = (CurrentSession, reread);
        Look(() => Changed(model, inputPath, definitionFolder, demand), demand, () => reread = false);
    }

    /// <summary>Whether the file no longer holds the model's bytes. The same bytes keep the model, so a
    /// Reload of an unchanged file recomputes nothing.</summary>
    private bool Changed(ModelSession? model, string inputPath, string? definitionFolder, bool demand)
    {
        var path = System.IO.Path.GetFullPath(inputPath);
        var now = FileStamp.Of(path);
        if (!demand && now == seen) return false;
        try { if (now is null || model?.HeldIn(path, inputPath, definitionFolder) != true) return true; }
        catch (Exception) { return true; } // Opening it reports the problem.
        seen = now;
        return false;
    }
}
