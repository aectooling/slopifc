using System.Drawing;
using System.Globalization;
using System.Windows.Forms;
using GH_IO.Serialization;
using Grasshopper.GUI;
using Grasshopper.GUI.Canvas;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Attributes;
using Grasshopper.Kernel.Types;
using Rhino;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>Write IFC (section 4): writes one model when its own Write button, or Write now, is
/// pressed. Nothing else writes: not loading, pasting, recomputing, undo, redo or enable.</summary>
public sealed class WriteIfcComponent : IfcComponent
{
    internal const string Ready = "Ready", Writing = "Writing…", InProgress = "Write in progress", Stale = "Stale", Checking = "Checking";
    internal const string NoPath = "Not written: no path", InvalidPath = "Not written: invalid destination path";
    internal const string ModelPending = "Not written: model pending", NoValidModel = "Not written: no valid model";
    internal const string DestinationChanged = "Not written: destination changed";

    /// <summary>The outcome of one press. It stays on the outputs until the next press.</summary>
    internal sealed record WriteRecord(string Message, string Summary, string? File = null, double? Bytes = null,
        string? Digest = null, string? ContentKey = null, bool Error = false)
    {
        internal bool Written => Digest is not null;
    }

    private sealed class Job(CancellationTokenSource cancellation, GH_Document? document)
    {
        internal CancellationTokenSource Cancellation { get; } = cancellation;
        internal GH_Document? Document { get; } = document;
        internal bool Detached { get; set; }
    }


    private bool allowOverwrite;
    private ModelSession? lastModel;
    private bool lastModelValid;
    private string? lastPath;
    private WriteRecord? record;
    private Job? job;
    private bool ignoredPress;
    private Task? checking;

    public WriteIfcComponent() : base("Write IFC", "IFC Write",
        "Writes one model to a file when you press Write. Nothing else writes: not loading, recomputing, undo or a toggle upstream.", ModelGroup) { }
    public override Guid ComponentGuid => new("e3a0d5c4-5b8e-4f2a-9d61-7c2b3f9e4a15");

    internal bool AllowOverwrite
    {
        get => allowOverwrite;
        set => allowOverwrite = value;
    }
    internal bool IsWriting => job is not null;
    internal WriteRecord? LastRecord => record;

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "One opened or edited model. The press writes the model of the last completed solve.", GH_ParamAccess.tree);
        p.AddTextParameter("Path", "Path", "The file to write. A relative path resolves against the saved definition's folder.", GH_ParamAccess.tree);
        // Optional, so the component solves (and shows its last outcome) with an empty input; a
        // press then finds no valid model rather than a model from an earlier solve.
        p[0].Optional = true;
        p[1].Optional = true;
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddTextParameter("File", "File", "The written file's resolved path.", GH_ParamAccess.item);
        p.AddNumberParameter("Bytes", "Bytes", "Bytes written.", GH_ParamAccess.item);
        p.AddTextParameter("Digest", "Digest", "SHA-256 of the written bytes, lowercase hexadecimal.", GH_ParamAccess.item);
        p.AddTextParameter("Summary", "Summary", "What was written, the guard that applied, or why nothing was written.", GH_ParamAccess.item);
    }

    public override void CreateAttributes() => m_attributes = new WriteIfcAttributes(this);

    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        Menu_AppendSeparator(menu);
        Menu_AppendItem(menu, "Write now", (_, _) => Press());
        Menu_AppendItem(menu, "Cancel write", (_, _) => CancelWrite(), job is not null);
        Menu_AppendItem(menu, "Allow overwriting a source file", (_, _) =>
        {
            RecordUndoEvent("Allow overwriting a source file");
            allowOverwrite = !allowOverwrite;
            ExpireSolution(true);
        }, true, allowOverwrite);
    }

    public override bool Write(GH_IWriter writer)
    {
        writer.SetBoolean("AllowOverwriteSource", allowOverwrite);
        return base.Write(writer);
    }
    public override bool Read(GH_IReader reader)
    {
        allowOverwrite = reader.ItemExists("AllowOverwriteSource") && reader.GetBoolean("AllowOverwriteSource");
        return base.Read(reader);
    }

    protected override void BeforeSolveInstance()
    {
        // The press uses the inputs of the last completed solve, even one that never reached Solve.
        lastModel = null;
        lastModelValid = false;
        lastPath = null;
        base.BeforeSolveInstance();
    }

    protected override void Solve(IGH_DataAccess data)
    {
        // VolatileData, not GetDataTree: a type mismatch there raises a modal assert in Rhino.
        var models = Params.Input[0].VolatileData;
        if (models.DataCount == 1 && models.AllData(false).Single() is ModelGoo { IsValid: true } goo)
        {
            lastModel = goo.Value;
            lastModelValid = true;
        }
        var paths = Params.Input[1].VolatileData;
        if (paths.DataCount == 1 && paths.AllData(false).Single() is IGH_Goo given && given.CastTo(out string text))
            lastPath = text;
        if (record is { } outcome)
        {
            if (outcome.File is not null) data.SetData(0, outcome.File);
            if (outcome.Bytes is { } bytes) data.SetData(1, bytes);
            if (outcome.Digest is not null) data.SetData(2, outcome.Digest);
            data.SetData(3, outcome.Summary);
            if (outcome.Error) AddRuntimeMessage(GH_RuntimeMessageLevel.Error, outcome.Summary);
            else if (!outcome.Written) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, outcome.Summary);
        }
        Message = CurrentMessage();
    }

    private string CurrentMessage()
    {
        if (job is not null) return ignoredPress ? InProgress : Writing;
        if (record is not { } outcome) return Ready;
        if (!outcome.Written) return outcome.Message;
        // Stale: the current input's content key equals neither the written model's key nor the
        // installed file's digest (section 4). The key can take a while (a source digest, the
        // canonical layers), so it is computed off the UI thread; until then the message is Checking.
        if (!lastModelValid || lastModel is not { } model) return Stale;
        if (model.ContentKeyIfReady is not { } current)
        {
            var task = model.ContentKeyAsync();
            // A key that cannot be computed is not the written one; it never reschedules.
            if (task.IsFaulted || task.IsCanceled) return Stale;
            if (!ReferenceEquals(checking, task))
            {
                // One refresh per key task, however many solves ask before it completes.
                checking = task;
                var document = OnPingDocument();
                _ = task.ContinueWith(_ => RhinoApp.InvokeOnUiThread((Action)(() =>
                {
                    if (ReferenceEquals(lastModel, model)) Refresh(document);
                })), TaskScheduler.Default);
            }
            return Checking;
        }
        return current == outcome.ContentKey || current == "digest:" + outcome.Digest ? outcome.Message : Stale;
    }

    /// <summary>The Write button and Write now. A UI event, never data.</summary>
    internal void Press()
    {
        var document = OnPingDocument();
        if (Locked) return; // A disabled component never writes (Opus S4).
        if (job is not null)
        {
            ignoredPress = true;
            Refresh(document);
            return;
        }
        // The press is consumed whatever happens next: a model that becomes valid later does not write.
        if (WriteGuard.UpstreamPending(Params.Input[0]))
        {
            Publish(document, new(ModelPending, "An upstream component is still working or has not published its result. Press Write again when it finishes."));
            return;
        }
        if (!lastModelValid || lastModel is not { IsAlive: true } model)
        {
            Publish(document, new(NoValidModel, "Connect exactly one valid model to Model, let it solve, then press Write."));
            return;
        }
        var (resolved, pathProblem) = Resolve(lastPath, document);
        if (resolved is null)
        {
            Publish(document, new(pathProblem == PathProblem.Invalid ? InvalidPath : NoPath, pathProblem switch
            {
                PathProblem.Missing => "Connect one file path to Path.",
                PathProblem.Unsaved => "A relative path needs a saved definition. Save the definition, or give an absolute path.",
                _ => "M5 refuses this destination path: a component ending in a dot or space, a stream (':'), a device or extended-length prefix, or a drive- or root-relative path.",
            }, Error: true));
            return;
        }
        // The worker compares the destination with every opened source, so each stays open until it has.
        var opened = (document?.Objects.OfType<OpenIfcComponent>() ?? []).Select(o => o.CurrentSession).OfType<ModelSession>().ToList();
        IDisposable lease;
        var guards = new List<IDisposable>();
        try
        {
            lease = model.AcquireWriteLease();
            try { foreach (var source in opened) guards.Add(source.AcquireWriteLease()); }
            catch { guards.ForEach(g => g.Dispose()); lease.Dispose(); throw; }
        }
        catch (ObjectDisposedException)
        {
            Publish(document, new(NoValidModel, "The model closed before the press. Press Write again."));
            return;
        }
        // The digest of the bytes Open IFC holds; never reread from disk (E5 review round 3).
        var digest = model.HeldSourceDigest;
        var written = OpenedSource.Of(model);
        var sources = opened.Select(OpenedSource.Of).ToList();
        var overwrite = allowOverwrite;
        var started = new Job(new CancellationTokenSource(), document);
        job = started;
        ignoredPress = false;
        record = null;
        Refresh(document);
        _ = Task.Run(() =>
        {
            WriteRecord outcome;
            IfcDestinationKey? key = null;
            var inPlace = false;
            try
            {
                WriteDecision decision;
                try
                {
                    key = IfcDestinationKey.Identify(resolved);
                    decision = WriteGuard.Decide(WriteGuard.Facts(key), resolved, written, sources, overwrite);
                }
                finally { guards.ForEach(g => g.Dispose()); }
                if (decision.Refusal is { } refusal) outcome = new(refusal, decision.RefusalDetail!);
                else
                {
                    inPlace = decision.InPlace;
                    var notes = decision.Notes.ToList();
                    // The content key is read here, off the UI thread, under the write lease.
                    var contentKey = model.ContentKeyFor(digest);
                    // Whether the source on disk still holds these bytes, decided exactly (by digest)
                    // every time, before the write (E5 review round 3).
                    if (!inPlace && model.SourceDiffersOnDisk(started.Cancellation.Token))
                        notes.Add("warning: the model's source file on disk differs from the one Open IFC read; this writes the model's own content");
                    outcome = Written(model.Export(resolved, decision.Options!, started.Cancellation.Token), contentKey, notes);
                }
            }
            catch (OperationCanceledException) { outcome = new("Not written: cancelled", "The write was cancelled before installation. Nothing was written."); }
            catch (IfcEditException problem) when (problem.Code == IfcEditErrorCode.DestinationChanged)
            {
                outcome = new(DestinationChanged, "The destination changed between the press and the install (retargeted, replaced or created). The existing file was kept.");
            }
            catch (IfcEditException problem) when (problem.Code == IfcEditErrorCode.DestinationContentChanged)
            {
                outcome = new(WriteGuard.NotWrittenSourceChanged, "The source file on disk is not the one this model was opened from (replaced, edited or deleted). It was kept. Reload Open IFC.");
            }
            catch (Exception problem) { outcome = new("Not written: " + Reason(problem), Failures.Describe(problem), Error: true); }
            finally
            {
                key?.Dispose();
                lease.Dispose();
            }
            RhinoApp.InvokeOnUiThread((Action)(() =>
            {
                if (started.Detached || !ReferenceEquals(job, started)) return;
                job = null;
                ignoredPress = false;
                record = outcome;
                // An in-place write changes the source on disk: its Open IFC reloads in the reload
                // order of section 3.9 on the same scheduled solution.
                if (inPlace && outcome.Written && started.Document is { } owner)
                    foreach (var open in owner.Objects.OfType<OpenIfcComponent>()) open.ExpireSolution(false);
                Refresh(started.Document);
            }));
        });
    }

    private static string Reason(Exception problem) => problem switch
    {
        IfcEditException { Code: IfcEditErrorCode.InvalidDestinationPath } => "invalid destination path",
        UnauthorizedAccessException => "access denied",
        IfcEditException { Code: var code } => code.ToString(),
        _ => problem.GetType().Name.Replace("Exception", "").ToLowerInvariant(),
    };

    private static WriteRecord Written(IfcExportOutcome outcome, string contentKey, List<string> notes)
    {
        var digest = Convert.ToHexString(outcome.Sha256).ToLowerInvariant();
        var file = DisplayPath(outcome.ResolvedPath);
        var lines = new List<string>
        {
            "Wrote " + file,
            outcome.ByteCount.ToString("N0", CultureInfo.InvariantCulture) + " bytes · SHA-256 " + digest,
            "destination identity: " + (outcome.IdentityStrength == IfcIdentityStrength.FileId ? "file ID" : "path and digest"),
        };
        if (outcome.Publication == IfcPublication.Unverified) lines.Add("installed; post-install verification did not complete");
        lines.AddRange(notes);
        return new("Written · " + Size(outcome.ByteCount), string.Join(Environment.NewLine, lines), file,
            outcome.ByteCount, digest, contentKey);
    }

    // The coordinator resolves through the final path of the parent handle, which Windows spells
    // in the extended-length form. File shows the ordinary DOS path.
    internal static string DisplayPath(string resolved) => ModelSession.OrdinaryPath(resolved);

    internal static string Size(ulong bytes) => bytes >= 1_000_000
        ? (bytes / 1e6).ToString("0.0", CultureInfo.InvariantCulture) + " MB"
        : (bytes / 1e3).ToString("0.0", CultureInfo.InvariantCulture) + " KB";

    internal enum PathProblem { None, Missing, Unsaved, Invalid }

    private static readonly HashSet<string> ReservedNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9", "COM¹", "COM²", "COM³",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9", "LPT¹", "LPT²", "LPT³",
    };

    /// <summary>The destination as M5 will see it. Every segment of the path as typed is
    /// validated before any normalisation, which would silently drop or collapse it: no `.` or
    /// `..` segment, no trailing dot or space, no character a file name cannot hold (including
    /// `:` streams and NUL), and no reserved device name (`NUL`, `COM1.txt`). Drive-relative
    /// (`C:a.ifc`), root-relative (`\a.ifc`), device and extended-length forms are refused. A
    /// fully qualified path then goes to the publisher as typed; a relative one resolves against
    /// the saved definition's folder, never the process's working directory.</summary>
    internal static (string? Path, PathProblem Problem) Resolve(string? path, GH_Document? document)
    {
        if (string.IsNullOrWhiteSpace(path)) return (null, PathProblem.Missing);
        if (path.Contains('\0')) return (null, PathProblem.Invalid);
        if (path.StartsWith(@"\\?\", StringComparison.Ordinal) || path.StartsWith(@"\\.\", StringComparison.Ordinal) ||
            path.StartsWith(@"\??\", StringComparison.Ordinal)) return (null, PathProblem.Invalid);
        var qualified = Path.IsPathFullyQualified(path);
        if (!qualified && Path.IsPathRooted(path)) return (null, PathProblem.Invalid);
        var rest = qualified ? path[Path.GetPathRoot(path)!.Length..] : path;
        var invalid = Path.GetInvalidFileNameChars();
        var segments = rest.Split('\\', '/');
        for (var i = 0; i < segments.Length; i++)
        {
            var segment = segments[i];
            if (segment.Length == 0)
            {
                if (i == segments.Length - 1) return (null, PathProblem.Invalid); // A folder, not a file.
                continue;
            }
            if (segment is "." or ".." || segment.EndsWith('.') || segment.EndsWith(' ') ||
                segment.IndexOfAny(invalid) >= 0 || ReservedNames.Contains(segment.Split('.')[0].TrimEnd(' ')))
                return (null, PathProblem.Invalid);
        }
        if (qualified) return (path, PathProblem.None);
        var folder = document?.FilePath is { Length: > 0 } saved ? Path.GetDirectoryName(saved) : null;
        return folder is null ? (null, PathProblem.Unsaved) : (ModelSession.Lexical(Path.Combine(folder, path)), PathProblem.None);
    }

    internal void CancelWrite() => job?.Cancellation.Cancel();

    private void Publish(GH_Document? document, WriteRecord outcome)
    {
        record = outcome;
        Refresh(document);
    }

    // Outputs change only in a scheduled solution, never inside the current one.
    private void Refresh(GH_Document? document)
    {
        Message = CurrentMessage();
        Attributes?.ExpireLayout();
        global::Grasshopper.Instances.ActiveCanvas?.Invalidate();
        if (document is null || OnPingDocument() != document) return;
        void Schedule()
        {
            if (OnPingDocument() != document) return;
            ExpireSolution(false);
            document.ScheduleSolution(1);
        }
        void OnEnd(object sender, GH_SolutionEventArgs args)
        {
            document.SolutionEnd -= OnEnd;
            Schedule();
        }
        if (document.SolutionState == GH_ProcessStep.Process) document.SolutionEnd += OnEnd;
        else Schedule();
    }

    // Closing the document or removing the component cancels the job before installation; once M5
    // starts the install it reports the actual outcome, and the UI publication is dropped.
    private void Detach()
    {
        if (job is not { } running) return;
        running.Detached = true;
        running.Cancellation.Cancel();
        job = null;
    }
    public override void RemovedFromDocument(GH_Document document)
    {
        Detach();
        base.RemovedFromDocument(document);
    }
    public override void DocumentContextChanged(GH_Document document, GH_DocumentContext context)
    {
        if (context is GH_DocumentContext.Close or GH_DocumentContext.Unloaded) Detach();
        base.DocumentContextChanged(document, context);
    }
}

/// <summary>Draws the Write button under the component: a solid black bar with white type.</summary>
internal sealed class WriteIfcAttributes(WriteIfcComponent owner) : GH_ComponentAttributes(owner)
{
    private const int ButtonHeight = 22;
    private RectangleF button;
    private bool pressed;

    protected override void Layout()
    {
        base.Layout();
        var body = Bounds;
        button = new RectangleF(body.X, body.Bottom, body.Width, ButtonHeight);
        Bounds = new RectangleF(body.X, body.Y, body.Width, body.Height + ButtonHeight);
    }

    protected override void Render(GH_Canvas canvas, Graphics graphics, GH_CanvasChannel channel)
    {
        base.Render(canvas, graphics, channel);
        if (channel != GH_CanvasChannel.Objects) return;
        var writing = ((WriteIfcComponent)Owner).IsWriting;
        var disabled = Owner.Locked;
        var face = Rectangle.Round(button);
        face.Inflate(-2, -3);
        using (var fill = new SolidBrush(disabled ? Color.FromArgb(170, 170, 170) : writing ? Color.FromArgb(110, 110, 110) : pressed ? Color.FromArgb(60, 60, 60) : Color.Black))
            graphics.FillRectangle(fill, face);
        using var font = new Font(FontFamily.GenericSansSerif, 7f, FontStyle.Bold);
        var label = writing ? "WRITING" : "WRITE";
        using var format = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center };
        graphics.DrawString(label, font, Brushes.White, face, format);
    }

    public override GH_ObjectResponse RespondToMouseDown(GH_Canvas sender, GH_CanvasMouseEvent e)
    {
        if (e.Button == MouseButtons.Left && button.Contains(e.CanvasLocation) && !Owner.Locked)
        {
            pressed = true;
            sender.Invalidate();
            return GH_ObjectResponse.Capture;
        }
        return base.RespondToMouseDown(sender, e);
    }

    public override GH_ObjectResponse RespondToMouseUp(GH_Canvas sender, GH_CanvasMouseEvent e)
    {
        if (!pressed) return base.RespondToMouseUp(sender, e);
        pressed = false;
        sender.Invalidate();
        if (button.Contains(e.CanvasLocation)) ((WriteIfcComponent)Owner).Press();
        return GH_ObjectResponse.Release;
    }
}
