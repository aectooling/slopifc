using GH_IO.Serialization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;
using System.Windows.Forms;

namespace SlopIfc.Grasshopper.Components;

public sealed class OpenIfcComponent : AsyncComponent<ModelSession>
{
    private bool reloadWasTrue;
    private long revision;
    private ModelOpenMode mode = ModelOpenMode.Full;
    private ModelSession? current;
    // Every model this component released or discarded whose file is not yet released: published
    // ones, and ones a newer request superseded before they were published.
    private readonly List<ModelSession> draining = [];
    /// <summary>The model this component last published, while it is alive. Write IFC's source
    /// guard reads its captured destination key and source digest.</summary>
    internal ModelSession? CurrentSession => current is { IsAlive: true } session ? session : null;
    public OpenIfcComponent() : base("Open IFC", "Open IFC", "Open an IFC file in the background. Reload invalidates the previous model and its entities.", ModelGroup) { }
    public override Guid ComponentGuid => new("b61409c7-ecc1-4f2b-84cb-3501ed133c0d");

    /// <summary>Full (the default) prepares geometry; Data only opens the edit base alone (E7): every
    /// data, edit, write and diff component works, with one parsed copy of the file and no geometry.</summary>
    public ModelOpenMode Mode
    {
        get => mode;
        set => SetOption(ref mode, Enum.IsDefined(value) ? value : throw new ArgumentOutOfRangeException(nameof(value)), "Open IFC mode");
    }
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
    protected override void Release(ModelSession session) => Drain(session);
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
        Menu_AppendSeparator(menu);
        var modes = Menu_AppendItem(menu, "Mode");
        Menu_AppendItem(modes.DropDown, "Full", (_, _) => Mode = ModelOpenMode.Full, true, mode == ModelOpenMode.Full)
            .ToolTipText = "Read data and prepare geometry. Every component works.";
        Menu_AppendItem(modes.DropDown, "Data only", (_, _) => Mode = ModelOpenMode.DataOnly, true, mode == ModelOpenMode.DataOnly)
            .ToolTipText = "Read data without geometry: one parsed copy of the file, for less memory on large models. Selection, data, edits, Write IFC and IFC Diff work; Geometry and IFC Analytic do not.";
    }

    public override bool Write(GH_IWriter writer)
    {
        writer.SetInt32("Mode", (int)mode);
        return base.Write(writer);
    }

    public override bool Read(GH_IReader reader)
    {
        // Definitions saved before E7 have no Mode and open in Full.
        mode = ReadEnum(reader, "Mode", ModelOpenMode.Full);
        return base.Read(reader);
    }
    protected override void Solve(IGH_DataAccess data)
    {
        var reload = Single<GH_Boolean>(data, 1).Value;
        if (reload && !reloadWasTrue) revision++;
        reloadWasTrue = reload;
        var inputPath = Single<GH_String>(data, 0).Value;
        if (string.IsNullOrWhiteSpace(inputPath))
            throw new ArgumentException("Choose an IFC file from this component's menu, or connect a File Path to Path. Try the Yak sample misc/planar-opening.ifc.");
        var path = System.IO.Path.GetFullPath(inputPath);
        var file = new FileInfo(path);
        if (!file.Exists) throw new FileNotFoundException("IFC file does not exist.", path);
        // Write IFC resolves a relative destination against the saved definition's folder; a
        // relative source spelled the same way is recorded there too (E5 review round 4).
        var definitionFolder = OnPingDocument()?.FilePath is { Length: > 0 } saved ? System.IO.Path.GetDirectoryName(saved) : null;
        var openMode = mode;
        var key = (path, file.Length, file.LastWriteTimeUtc.Ticks, revision, openMode);
        Compute(key, (token, report) =>
        {
            // Reload order (section 3.9): while this request runs the component publishes no model,
            // so downstream Applies drop their overlays. Open the new file only once every earlier
            // model of this component (the published one, and any superseded before publication)
            // has released its file: its edit base and Apply results, including a write job that
            // is finishing its installation. One opened model at a time.
            ModelSession[] pending;
            lock (draining) pending = draining.Where(s => !s.SourceReleased.IsCompleted).ToArray();
            if (pending.Length > 0)
            {
                report("Reloading");
                foreach (var session in pending) session.SourceReleased.Wait(token);
            }
            return ModelSession.Open(path, token, report, inputPath, definitionFolder, openMode);
        }, session =>
        {
            current = session;
            data.SetData(0, new ModelGoo(session));
            data.SetData(1, session.Info);
            Message = session.DataOnly ? $"{session.EntityCount:N0} entities · data only" : $"{session.EntityCount:N0} entities";
        });
    }
}
