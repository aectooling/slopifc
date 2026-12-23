using System.Reflection;
using System.Security.Cryptography;
using Grasshopper;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Parameters;
using Grasshopper.Kernel.Types;
using Rhino.Runtime.InProcess;
using SlopIfc.Grasshopper.Components;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

// Edit guardrails in a real Rhino host: hybrid attach (no second read of the source),
// definitions saved with the former Data only mode, and a chained Apply that Write IFC's source guard refuses to write over its source.
internal static partial class HostChecks
{
    private const string FireRating = "Pset_WallCommon.FireRating";
    private const string UpperWall = "1wallupper000000000000", Slab = "1slab00000000000000000";

    private static void RunEditChecks(RhinoCore core)
    {
        var folder = Path.Combine(Path.GetTempPath(), "slopifc-gh-edit-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(folder);
        try
        {
            CheckAttachWithoutSource(core, folder);
            CheckSavedMode(core, folder);
            CheckSharedSession(core, folder);
            CheckFailures(core, folder);
            CheckIdsFile(core, folder);
            CheckRelativePaths();
            CheckReloads(core, folder);
            CheckLateLook(core);
            CheckPreviewReuse(core, folder);
            CheckPreviewJoins(core, folder);
            CheckChainedSourceGuard(core, folder);
        }
        finally
        {
            try { Directory.Delete(folder, true); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                Console.Error.WriteLine($"Warning. Could not delete temporary folder '{folder}'. {error.Message}");
            }
        }
    }

    /// The first Apply, IFC Diff and Write IFC attach to the bytes Open IFC holds: deleting the file
    /// after Open changes nothing.
    private static void CheckAttachWithoutSource(RhinoCore core, string folder)
    {
        var source = CopyDemo(folder, "attach-source.ifc");
        var output = Path.Combine(folder, "attach-out.ifc");
        WithDocument(document =>
        {
            var open = Add(document, new OpenIfcComponent());
            var select = Add(document, new SelectElementsComponent());
            var set = Add(document, new SetPropertyComponent());
            SetText(open, 0, source);
            SetText(select, 1, "IfcWall");
            Wire(open, 0, select, 0);
            Wire(select, 0, set, 0);
            SetText(set, 1, FireRating);
            Set<IGH_Goo>(set, 2, new GH_String("120min"));
            document.NewSolution(false);
            WaitFor(core, () => select.Params.Output[0].VolatileDataCount == 3 && set.Params.Output[0].VolatileDataCount == 3, document, "attach: open and select");
            var model = Model(open);

            File.Delete(source);
            var attaches = EditBaseSlot.Attaches;
            var apply = Add(document, new ApplyEditsComponent());
            var diff = Add(document, new IfcDiffComponent());
            var write = Add(document, new WriteIfcComponent());
            Wire(open, 0, apply, 0);
            Wire(set, 0, apply, 1);
            Wire(open, 0, diff, 0);
            Wire(apply, 0, diff, 1);
            Wire(apply, 0, write, 0);
            SetText(write, 1, output);
            document.NewSolution(false);
            WaitFor(core, () => apply.Params.Output[0].VolatileDataCount == 1 && diff.Params.Output[0].VolatileDataCount == 1 && Idle(document), document, "attach: apply and diff");
            Check(NoErrors(document), "attach: Apply Edits and IFC Diff solve after the source file was deleted: " + Errors(document));
            Check(Out<ElementGoo>(diff, 3).Length == 3 && Out<ElementGoo>(diff, 1).Length == 0 && Out<ElementGoo>(diff, 2).Length == 0,
                "attach: IFC Diff finds the three rated walls changed");
            Check(EditBaseSlot.Attaches == attaches + 1, "attach: Apply and Diff share one base attached to the open reader");

            var record = Press((WriteIfcComponent)write, core, document, "attach: write");
            Check(record.Written && File.Exists(output), "attach: Write IFC writes the edited model without its source file: " + record.Summary);
            Check(record.Summary.Contains("differs from the one Open IFC read"), "attach: Write IFC notes the missing source and writes the model's own content");
            var written = File.ReadAllText(output);
            Check(written.Split("IFCLABEL('120min')").Length - 1 == 3 && !written.Contains("60min") && !File.Exists(source),
                "attach: the written file holds the three new ratings and the source stays deleted");
        });
    }

    /// A definition saved with the former Mode "Data only" opens without a message and prepares geometry.
    private static void CheckSavedMode(RhinoCore core, string folder)
    {
        var source = CopyDemo(folder, "mode-source.ifc");
        var saved = Path.Combine(folder, "mode.ghx");
        WithDocument(document =>
        {
            var open = Add(document, new OpenIfcComponent());
            var geometry = Add(document, new GeometryComponent());
            SetText(open, 0, source);
            Wire(open, 0, geometry, 0);
            Check(new GH_DocumentIO { Document = document }.SaveQuiet(saved), "mode: the definition saves");
        });
        var archive = new GH_IO.Serialization.GH_Archive();
        Check(archive.ReadFromFile(saved), "mode: the definition reads");
        var objects = archive.GetRootNode.FindChunk("Definition").FindChunk("DefinitionObjects");
        for (var i = 0; i < objects.GetInt32("ObjectCount"); i++)
            if (objects.FindChunk("Object", i) is var item && item.GetGuid("GUID") == new OpenIfcComponent().ComponentGuid)
                ((GH_IO.Serialization.GH_Chunk)item.FindChunk("Container")).SetInt32("Mode", 1);
        Check(archive.WriteToFile(saved, true, false), "mode: the old setting is stored");
        using var loaded = ReadDefinition(saved);
        loaded.Enabled = true;
        Instances.DocumentServer.AddDocument(loaded);
        try
        {
            loaded.NewSolution(false);
            var geometry = loaded.Objects.OfType<GeometryComponent>().Single();
            WaitFor(core, () => geometry.Params.Output[1].VolatileDataCount > 0 && Idle(loaded), loaded, "mode: solve");
            var messages = loaded.Objects.OfType<OpenIfcComponent>().Single();
            Check(messages.RuntimeMessages(GH_RuntimeMessageLevel.Error).Count + messages.RuntimeMessages(GH_RuntimeMessageLevel.Warning).Count == 0,
                "mode: a definition saved in Data only opens without a message");
        }
        finally { Instances.DocumentServer.RemoveDocument(loaded); }
    }

    /// Two Open IFC on one file share a model, a Reload of the same bytes keeps it and what follows from it,
    /// and changed bytes replace it only where they were reloaded.
    private static void CheckSharedSession(RhinoCore core, string folder)
    {
        var source = CopyDemo(folder, "shared-source.ifc");
        WithDocument(document =>
        {
            var first = Add(document, new OpenIfcComponent());
            var second = Add(document, new OpenIfcComponent());
            var select = Add(document, new SelectElementsComponent());
            SetText(first, 0, source);
            SetText(second, 0, source);
            Wire(first, 0, select, 0);
            SetText(select, 1, "IfcWall");
            document.NewSolution(false);
            WaitFor(core, () => second.Params.Output[0].VolatileDataCount == 1 && select.Params.Output[0].VolatileDataCount == 3 && Idle(document), document, "shared: open");
            var model = Model(first);
            Check(ReferenceEquals(model, Model(second)), "shared: two Open IFC on one file share its model");

            SetBoolean(first, 1, true);
            document.NewSolution(false);
            Check(select.Params.Output[0].VolatileDataCount == 3, "shared: the model stays available while the file is checked");
            WaitFor(core, () => Idle(document), document, "shared: reload the same bytes");
            Check(ReferenceEquals(model, Model(first)) && Out<ElementGoo>(select, 0).All(e => ReferenceEquals(e.Value.Session, model)), "shared: a Reload of the same bytes keeps the model");

            var write = (WriteIfcComponent)Add(document, new WriteIfcComponent());
            var copy = Path.Combine(folder, "shared-copy.ifc");
            Wire(first, 0, write, 0);
            SetText(write, 1, copy);
            var record = Press(write, core, document, "shared: write");
            Check(record.Written && File.ReadAllBytes(copy).AsSpan().SequenceEqual(File.ReadAllBytes(source)), "shared: a model without edits writes its file's bytes: " + record.Summary);
            document.RemoveObject(write, false);

            var text = File.ReadAllText(source);
            File.Move(source, source + ".old");
            File.WriteAllText(source, text.Replace("60min", "61min"));
            first.ExpireSolution(false);
            document.NewSolution(false);
            WaitFor(core, () => Idle(document) && first.Params.Output[0].VolatileDataCount == 1 && !ReferenceEquals(model, Model(first)), document, "shared: changed bytes");
            Check(model.IsAlive && ReferenceEquals(model, Model(second)), "shared: the other component keeps its model until it solves");
        });
    }

    /// Open IFC opens the next file after a model whose release fails, and its errors name the file and the failure.
    private static void CheckFailures(RhinoCore core, string folder)
    {
        var source = CopyDemo(folder, "failing-source.ifc");
        var next = CopyDemo(folder, "failing-next.ifc");
        var missing = Path.Combine(folder, "failing-missing.ifc");
        WithDocument(document =>
        {
            var open = Add(document, new OpenIfcComponent());
            SetText(open, 0, source);
            document.NewSolution(false);
            WaitFor(core, () => open.Params.Output[0].VolatileDataCount == 1 && Idle(document), document, "failures: open");
            var model = Model(open);
            var held = typeof(ModelSession).GetField("source", BindingFlags.NonPublic | BindingFlags.Instance)!.GetValue(model)!;
            held.GetType().GetField("<Breps>k__BackingField", BindingFlags.NonPublic | BindingFlags.Instance)!.SetValue(held, null);
            SetText(open, 0, next);
            document.NewSolution(false);
            WaitFor(core, () => open.Params.Output[0].VolatileDataCount == 1 && Idle(document), document, "failures: open the next file");
            Check(!model.IsAlive && Model(open).IsAlive && NoErrors(document), "failures: a failing release does not hold up the next file");

            SetText(open, 0, missing);
            document.NewSolution(false);
            WaitFor(core, () => !NoErrors(document) && Idle(document), document, "failures: missing file");
            Check(open.RuntimeMessages(GH_RuntimeMessageLevel.Error).Single() == $"IFC file does not exist: {missing} [FileNotFoundException]",
                "failures: the error names the file and the failure: " + Errors(document));
            File.Copy(source, missing);
            open.ExpireSolution(false);
            document.NewSolution(false);
            WaitFor(core, () => NoErrors(document) && open.Params.Output[0].VolatileDataCount == 1 && Idle(document), document, "failures: the file appears");
        });
    }

    /// IFC IDS Check reads its file again when it changed, and only then.
    private static void CheckIdsFile(RhinoCore core, string folder)
    {
        var source = CopyDemo(folder, "ids-source.ifc");
        var ids = Path.Combine(folder, "requirements.ids");
        WithDocument(document =>
        {
            var open = Add(document, new OpenIfcComponent());
            var check = Add(document, new IdsCheckComponent());
            SetText(open, 0, source);
            Wire(open, 0, check, 0);
            SetText(check, 1, ids);
            document.NewSolution(false);
            WaitFor(core, () => !NoErrors(document) && Idle(document), document, "ids: missing file");
            Check(Errors(document).Contains(ids), "ids: the error names the missing file: " + Errors(document));

            void Resolve(string operation, Func<bool> done)
            {
                check.ExpireSolution(false);
                document.NewSolution(false);
                WaitFor(core, () => Idle(document) && done(), document, operation);
            }
            File.WriteAllText(ids, BimExampleIds.Trim());
            Resolve("ids: the file appears", () => check.Params.Output[1].VolatileDataCount == 2);
            Check(NoErrors(document), "ids: the file is read once it exists: " + Errors(document));
            var end = BimExampleIds.LastIndexOf("<specification ", StringComparison.Ordinal);
            var tail = BimExampleIds.IndexOf("</specification>", end, StringComparison.Ordinal) + "</specification>".Length;
            File.WriteAllText(ids, BimExampleIds.Remove(end, tail - end).Trim());
            Resolve("ids: the file changes", () => check.Params.Output[1].VolatileDataCount == 1);
            Check(NoErrors(document), "ids: an edited file is checked again: " + Errors(document));
        });
    }

    /// Write IFC and IFC IDS Check resolve a relative path beside a definition on a network share.
    private static void CheckRelativePaths() => WithDocument(document =>
    {
        const string share = @"\\server\share\";
        var ids = (IdsCheckComponent)Add(document, new IdsCheckComponent());
        foreach (var folder in new[] { share, share + @"project\" })
        {
            document.FilePath = folder + "definition.ghx";
            Check(Path.GetFullPath(WriteIfcComponent.Resolve("out.ifc", document).Path!) == folder + "out.ifc", $"paths: Write IFC beside {document.FilePath}");
            Check(Path.GetFullPath(ids.Resolve(@"..\check.ids")) == share + "check.ids", $"paths: IDS Check beside {document.FilePath}");
        }
        document.FilePath = null;
    });

    /// Cancel holds when Reload was pressed before it, and a file that another program is writing is not
    /// opened again and again.
    private static void CheckReloads(RhinoCore core, string folder)
    {
        void Pump(GH_Document document, int milliseconds)
        {
            var timer = System.Diagnostics.Stopwatch.StartNew();
            WaitFor(core, () => timer.ElapsedMilliseconds > milliseconds, document, "reloads: pump");
        }
        var source = CopyDemo(folder, "reloads.ifc");
        using (ModelSession.Open(source, default)) { }
        // The entry that an open of this file holds: taking it keeps the next open from finishing.
        var opening = ((System.Collections.IDictionary)typeof(ModelSession).GetField("OpenFiles", BindingFlags.NonPublic | BindingFlags.Static)!.GetValue(null)!)[source]!;
        foreach (var atLoad in new[] { true, false })
            WithDocument(document =>
            {
                var open = (OpenIfcComponent)Add(document, new OpenIfcComponent());
                SetText(open, 0, source);
                SetBoolean(open, 1, atLoad);
                lock (opening)
                {
                    document.NewSolution(false);
                    if (!atLoad)
                    {
                        SetBoolean(open, 1, true);
                        document.NewSolution(false);
                    }
                    Check(open.IsWorking, "reloads: the file is being opened");
                    open.CancelCurrentWork();
                }
                Pump(document, 300);
                Check(open.Message == "Cancelled" && open.Params.Output[0].VolatileDataCount == 0 && !open.IsWorking,
                    $"reloads: Cancel holds with Reload {(atLoad ? "true at load" : "pressed while opening")}: {open.Message}");
            });

        var growing = Path.Combine(folder, "growing.ifc");
        WithDocument(document =>
        {
            var open = Add(document, new OpenIfcComponent());
            SetText(open, 0, growing);
            using (var writer = new FileStream(growing, FileMode.Create, FileAccess.Write, FileShare.Read))
            {
                var solutions = 0;
                document.SolutionEnd += (_, _) => { solutions++; writer.WriteByte(32); writer.Flush(true); };
                document.NewSolution(false);
                WaitFor(core, () => !NoErrors(document), document, "reloads: a file that is being written");
                Pump(document, 300);
                Check(solutions <= 3 && !NoErrors(document), $"reloads: a file that is being written is opened once ({solutions} solutions)");
            }
            File.Copy(source, growing, true);
            open.ExpireSolution(false);
            document.NewSolution(false);
            WaitFor(core, () => NoErrors(document) && open.Params.Output[0].VolatileDataCount == 1 && Idle(document), document, "reloads: the finished file");
        });
    }

    /// A look at a file that answers after a new request started changes nothing.
    private static void CheckLateLook(RhinoCore core) => WithDocument(document =>
    {
        using var answer = new ManualResetEventSlim();
        var component = new SlowLook(answer);
        Add(document, component);
        void Solve(string file)
        {
            component.File = file;
            component.ExpireSolution(false);
            document.NewSolution(false);
        }
        Solve("first");
        WaitFor(core, () => component.Shown == "first" && Idle(document), document, "late look: first file");
        Solve("first");
        Check(component.IsPending, "late look: the file is being looked at");
        Solve("second");
        WaitFor(core, () => component.Shown == "second" && Idle(document), document, "late look: second file");
        answer.Set();
        var timer = System.Diagnostics.Stopwatch.StartNew();
        WaitFor(core, () => timer.ElapsedMilliseconds > 200, document, "late look: answer");
        Check(component.FilesRead.SequenceEqual(["first", "second"]), "late look: files read: " + string.Join(", ", component.FilesRead));
    });

    private sealed class SlowLook(ManualResetEventSlim answer) : AsyncComponent<string>("Slow look", "Slow", "Test component.", "Test")
    {
        private bool looked;
        internal string File = "", Shown = "";
        internal readonly System.Collections.Concurrent.ConcurrentQueue<string> FilesRead = [];
        public override Guid ComponentGuid => new("5a7f0d52-6b1e-4c39-9d0c-3f2f0f6b8a11");
        protected override void RegisterInputParams(GH_InputParamManager p) => p.AddTextParameter("Text", "Text", "Text", GH_ParamAccess.tree, "");
        protected override void RegisterOutputParams(GH_OutputParamManager p) => p.AddTextParameter("Text", "Text", "Text", GH_ParamAccess.item);
        protected override void Solve(IGH_DataAccess data)
        {
            var file = File;
            Compute((file, FileRevision), _ => { FilesRead.Enqueue(file); return file; }, shown => Shown = shown);
            // Only the first look finds a change, and only when told to.
            Look(() => { if (looked) return false; looked = true; answer.Wait(); return true; });
        }
    }

    /// Highlight and Values recolour the preview without checking and measuring its meshes again.
    private static void CheckPreviewReuse(RhinoCore core, string folder)
    {
        var source = CopyDemo(folder, "preview-source.ifc");
        WithDocument(document =>
        {
            var open = Add(document, new OpenIfcComponent());
            var geometry = Add(document, new GeometryComponent());
            var select = Add(document, new SelectElementsComponent());
            var preview = (IfcPreviewComponent)Add(document, new IfcPreviewComponent());
            SetText(open, 0, source);
            Wire(open, 0, geometry, 0);
            Wire(open, 0, select, 0);
            SetText(select, 1, "IfcWall");
            Wire(geometry, 0, preview, 0);
            Wire(geometry, 1, preview, 1);
            document.NewSolution(false);
            WaitFor(core, () => preview.Params.Output[0].VolatileDataCount > 0 && Idle(document), document, "preview: solve");
            var (box, validations) = (preview.ClippingBox, preview.Validations);
            Check(box.IsValid && validations > 0, "preview: the meshes are measured");

            preview.Params.Input[3].AddSource(select.Params.Output[0]);
            document.NewSolution(false);
            WaitFor(core, () => Idle(document), document, "preview: highlight");
            SetText(select, 1, "IfcSlab");
            document.NewSolution(false);
            WaitFor(core, () => Idle(document), document, "preview: another highlight");
            Check(NoErrors(document) && preview.Validations == validations && Near(preview.ClippingBox, box), "preview: a highlight keeps the measured meshes: " + Errors(document));

            SetBoolean(preview, 4, true);
            document.NewSolution(false);
            WaitFor(core, () => Idle(document), document, "preview: ghost others");
            Check(preview.Validations == validations, "preview: ghosting keeps the measured meshes");

            SetBoolean(geometry, 3, true);
            document.NewSolution(false);
            WaitFor(core, () => Idle(document) && preview.Params.Output[0].VolatileDataCount > 0, document, "preview: new meshes");
            Check(NoErrors(document) && preview.Validations > validations && preview.ClippingBox.IsValid, "preview: new meshes are measured: " + Errors(document));
        });
    }

    /// IFC Preview draws one mesh per color, keeps it while its parts stay, and releases it with the preview.
    private static void CheckPreviewJoins(RhinoCore core, string folder)
    {
        var source = CopyDemo(folder, "joins-source.ifc");
        WithDocument(document =>
        {
            var open = Add(document, new OpenIfcComponent());
            var geometry = Add(document, new GeometryComponent());
            var select = Add(document, new SelectElementsComponent());
            var preview = (IfcPreviewComponent)Add(document, new IfcPreviewComponent());
            SetText(open, 0, source);
            Wire(open, 0, geometry, 0);
            Wire(open, 0, select, 0);
            SetText(select, 1, "IfcSlab");
            Wire(geometry, 0, preview, 0);
            Wire(geometry, 1, preview, 1);
            Rhino.Geometry.Mesh[] Joined(string step, Action change)
            {
                change();
                document.NewSolution(false);
                WaitFor(core, () => Idle(document) && preview.Params.Output[0].VolatileDataCount > 0, document, "joins: " + step);
                Check(NoErrors(document), "joins: " + step + " solves: " + Errors(document));
                return [.. preview.JoinedMeshes];
            }
            int Vertices(IEnumerable<Rhino.Geometry.Mesh> meshes) => meshes.Sum(mesh => mesh.Vertices.Count);

            var byType = Joined("solve", () => { });
            var items = geometry.Params.Output[1].VolatileData.AllData(true).Cast<GH_Mesh>().Select(goo => goo.Value).ToArray();
            var colors = preview.Params.Output[1].VolatileDataCount;
            Check(preview.DrawnMeshes.Count == colors && colors < items.Length && byType.Length > 0 && Vertices(preview.DrawnMeshes) == Vertices(items),
                $"joins: {items.Length} meshes are drawn as one mesh for each of {colors} colors ({preview.DrawnMeshes.Count})");
            Check(Joined("same inputs", () => preview.ExpireSolution(false)).SequenceEqual(byType), "joins: the same inputs keep the joined meshes");
            Check(Joined("another missing color", () => Set(preview, 5, new GH_Colour(System.Drawing.Color.Blue))).SequenceEqual(byType), "joins: colors alone join nothing again");

            Joined("highlight", () => preview.Params.Input[3].AddSource(select.Params.Output[0]));
            var slabs = geometry.Params.Output[0].VolatileData.AllData(true).Cast<ElementGoo>().Zip(items)
                .Where(pair => pair.First.Value.ConcreteType.Equals("IfcSlab", StringComparison.OrdinalIgnoreCase)).Select(pair => pair.Second).ToArray();
            Check(slabs.Length > 0 && preview.DrawnMeshes.Count <= colors + 1 && preview.Outline.Count > 0 && preview.Outline.Distinct().Count() == preview.Outline.Count && Vertices(preview.DrawnMeshes) == Vertices(items), "joins: highlighted meshes are drawn as one");
            var ghosted = Joined("ghost others", () => SetBoolean(preview, 4, true));
            Check(ghosted.Length > 0 && preview.DrawnMeshes.Count == 2 && Vertices([preview.DrawnMeshes[0]]) == Vertices(slabs) && Vertices(preview.DrawnMeshes) == Vertices(items),
                "joins: ghosted meshes are drawn as one, after the highlighted ones");
            SetBoolean(preview, 4, false);
            preview.Params.Input[3].RemoveAllSources();
            byType = Joined("no highlight", () => { });
            Check(preview.Outline.Count == 0, "joins: no outline without a highlight");

            var byStorey = Joined("color by storey", () => preview.ColorBy = PreviewColorBy.Storey);
            Check(!byStorey.Intersect(byType).Any() && Vertices(preview.DrawnMeshes) == Vertices(items) && byType.All(mesh => mesh.Disposed),
                "joins: other groups of colors are joined again and the old meshes are released");

            Rhino.Geometry.Mesh? started = null;
            preview.Joining = mesh => { started = mesh; throw new OutOfMemoryException(); };
            var none = Joined("no memory", () => preview.ColorBy = PreviewColorBy.Type);
            Check(none.Length == 0 && preview.DrawnMeshes.Count == items.Length && started is { Disposed: true } && byStorey.All(mesh => mesh.Disposed),
                "joins: without memory every mesh is drawn on its own and the started join is released");
            preview.Joining = null;
            var last = Joined("memory again", () => preview.ExpireSolution(false));
            document.RemoveObject(preview, false);
            Check(last.Length > 0 && last.All(mesh => mesh.Disposed) && items.All(mesh => !mesh.Disposed && mesh.IsValid), "joins: removing the preview releases its meshes and leaves Geometry's");
        });
    }

    /// Apply → Apply (Delete Elements, Remove Property Set) → Write IFC over the source is refused,
    /// and the same chain writes elsewhere.
    private static void CheckChainedSourceGuard(RhinoCore core, string folder)
    {
        var source = CopyDemo(folder, "chain-source.ifc");
        var digest = Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(source))).ToLowerInvariant();
        var output = Path.Combine(folder, "chain-out.ifc");
        WithDocument(document =>
        {
            var open = Add(document, new OpenIfcComponent());
            var select = Add(document, new SelectElementsComponent());
            var set = Add(document, new SetPropertyComponent());
            var first = Add(document, new ApplyEditsComponent());
            var delete = Add(document, new DeleteElementsComponent());
            var remove = Add(document, new RemovePropertySetComponent());
            var second = Add(document, new ApplyEditsComponent());
            var guarded = Add(document, new WriteIfcComponent());
            var write = Add(document, new WriteIfcComponent());
            SetText(open, 0, source);
            SetText(select, 1, "IfcWall");
            Wire(open, 0, select, 0);
            Wire(select, 0, set, 0);
            SetText(set, 1, FireRating);
            Set<IGH_Goo>(set, 2, new GH_String("45min"));
            Wire(open, 0, first, 0);
            Wire(set, 0, first, 1);
            Set<IGH_Goo>(delete, 0, new GH_String(Slab));
            Set<IGH_Goo>(remove, 0, new GH_String(UpperWall));
            SetText(remove, 1, "Pset_WallCommon");
            Wire(first, 0, second, 0);
            Wire(delete, 0, second, 1);
            Wire(remove, 0, second, 1);
            Wire(second, 0, guarded, 0);
            SetText(guarded, 1, source);
            Wire(second, 0, write, 0);
            SetText(write, 1, output);
            document.NewSolution(false);
            WaitFor(core, () => second.Params.Output[0].VolatileDataCount == 1 && Idle(document), document, "chain: solve");
            Check(NoErrors(document), "chain: the chained Applies solve: " + Errors(document));
            var edited = Model(second);
            Check(edited.EditCount == 5 && !second.Message.Contains("refused"),
                "chain: the second Apply replays the first and applies Delete Elements and Remove Property Set: " + second.Message);
            Check(edited.Read((reader, _) => reader.FindByGuid(Slab) is null && reader.FindByGuid(UpperWall) is not null, CancellationToken.None),
                "chain: the slab is deleted");
            var step = Model(first);
            Check(step.EditCount == 3 && step.Read((reader, _) => reader.FindByGuid(Slab) is not null, CancellationToken.None) &&
                step.ResolveValues([step.Read((reader, _) => reader.FindByGuid(UpperWall)!.Value.ExpressId, CancellationToken.None)], FireRating)[0].Value is GH_String { Value: "45min" },
                "chain: the first Apply's model is unchanged by the second");

            var refused = Press((WriteIfcComponent)guarded, core, document, "chain: guarded write");
            Check(!refused.Written && refused.Message == WriteGuard.NotWrittenSource, "chain: Write IFC refuses to overwrite the source: " + refused.Message);
            Check(Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(source))).ToLowerInvariant() == digest, "chain: the source is unchanged");
            var record = Press((WriteIfcComponent)write, core, document, "chain: write");
            var written = File.ReadAllText(output);
            Check(record.Written && !written.Contains("IFCSLAB(") && written.Split("IFCLABEL('45min')").Length - 1 == 2 &&
                written.Split("'Pset_WallCommon'").Length - 1 == 2 && !written.Contains("90min"), "chain: the chain writes to a new path");
        });
    }

    private static string CopyDemo(string folder, string name)
    {
        var path = Path.Combine(folder, name);
        File.Copy(Path.Combine(AppContext.BaseDirectory, "demo.ifc.txt"), path);
        return path;
    }

    private static void WithDocument(Action<GH_Document> body)
    {
        using var document = new GH_Document { Enabled = true };
        Instances.DocumentServer.AddDocument(document);
        if (Instances.ActiveCanvas is not null) Instances.ActiveCanvas.Document = document;
        try { body(document); }
        finally
        {
            document.Enabled = false;
            Instances.DocumentServer.RemoveDocument(document);
        }
    }

    private static GH_Component Add(GH_Document document, GH_Component component)
    {
        component.CreateAttributes();
        document.AddObject(component, false);
        return component;
    }

    private static void Wire(GH_Component from, int output, GH_Component to, int input) =>
        to.Params.Input[input].AddSource(from.Params.Output[output]);

    private static ModelSession Model(GH_Component component) =>
        component.Params.Output[0].VolatileData.AllData(true).OfType<ModelGoo>().Single().Value;

    private static bool Idle(GH_Document document) => document.Objects.OfType<IAsyncWork>().All(c => !c.IsPending);

    private static bool NoErrors(GH_Document document) =>
        document.Objects.OfType<GH_Component>().All(c => c.RuntimeMessages(GH_RuntimeMessageLevel.Error).Count == 0);

    private static string Errors(GH_Document document) => string.Join("; ", document.Objects.OfType<GH_Component>()
        .SelectMany(c => c.RuntimeMessages(GH_RuntimeMessageLevel.Error).Select(m => c.Name + ": " + m)));

    /// Presses Write IFC once its model has solved, and returns the press's record.
    private static WriteIfcComponent.WriteRecord Press(WriteIfcComponent write, RhinoCore core, GH_Document document, string operation)
    {
        document.NewSolution(false);
        WaitFor(core, () => Idle(document) && write.Message == WriteIfcComponent.Ready, document, operation + " ready");
        write.Press();
        WaitFor(core, () => !write.IsWriting && write.LastRecord is not null, document, operation);
        return write.LastRecord!;
    }
}
