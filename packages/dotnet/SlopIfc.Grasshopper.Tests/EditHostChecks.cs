using System.Security.Cryptography;
using Grasshopper;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Parameters;
using Grasshopper.Kernel.Types;
using Rhino.Runtime.InProcess;
using SlopIfc.Grasshopper.Components;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

// Edit guardrails in a real Rhino host: hybrid attach (no second read of the source), Data only
// mode (E7) and a chained Apply that Write IFC's source guard refuses to write over its source.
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
            CheckDataOnly(core, folder);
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
            Check(!model.DataOnly, "attach: Open IFC defaults to Full");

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
            Check(IfcDiffComponent.LargeFullDiffBytes(model, Model(apply)) is null && !diff.RuntimeMessages(GH_RuntimeMessageLevel.Warning).Any(m => m.Contains("Data only")),
                "attach: a small Full diff suggests no Data only mode");

            var record = Press((WriteIfcComponent)write, core, document, "attach: write");
            Check(record.Written && File.Exists(output), "attach: Write IFC writes the edited model without its source file: " + record.Summary);
            Check(record.Summary.Contains("differs from the one Open IFC read"), "attach: Write IFC notes the missing source and writes the model's own content");
            var written = File.ReadAllText(output);
            Check(written.Split("IFCLABEL('120min')").Length - 1 == 3 && !written.Contains("60min") && !File.Exists(source),
                "attach: the written file holds the three new ratings and the source stays deleted");
        });
    }

    /// Data only: one parsed copy, every data, edit, write and diff component works, Geometry says why it cannot.
    private static void CheckDataOnly(RhinoCore core, string folder)
    {
        var source = CopyDemo(folder, "data-only-source.ifc");
        var output = Path.Combine(folder, "data-only-out.ifc");
        var copy = Path.Combine(folder, "data-only-copy.ifc");
        WithDocument(document =>
        {
            var open = (OpenIfcComponent)Add(document, new OpenIfcComponent());
            open.Mode = ModelOpenMode.DataOnly;
            var select = Add(document, new SelectElementsComponent());
            var values = Add(document, new PropertyValueComponent());
            var set = Add(document, new SetPropertyComponent());
            var apply = Add(document, new ApplyEditsComponent());
            var diff = Add(document, new IfcDiffComponent());
            var write = Add(document, new WriteIfcComponent());
            var writeOpened = Add(document, new WriteIfcComponent());
            var geometry = Add(document, new GeometryComponent());
            var analytic = Add(document, new AnalyticComponent());
            SetText(open, 0, source);
            SetText(select, 1, "IfcWall");
            Wire(open, 0, select, 0);
            Wire(select, 0, values, 0);
            SetText(values, 1, FireRating);
            Wire(select, 0, set, 0);
            SetText(set, 1, FireRating);
            Set<IGH_Goo>(set, 2, new GH_String("30min"));
            Wire(open, 0, apply, 0);
            Wire(set, 0, apply, 1);
            Wire(open, 0, diff, 0);
            Wire(apply, 0, diff, 1);
            Wire(apply, 0, write, 0);
            SetText(write, 1, output);
            Wire(open, 0, writeOpened, 0);
            SetText(writeOpened, 1, copy);
            Wire(open, 0, geometry, 0);
            Wire(open, 0, analytic, 1);
            var attaches = EditBaseSlot.Attaches;
            document.NewSolution(false);
            WaitFor(core, () => values.Params.Output[0].VolatileDataCount == 3 && apply.Params.Output[0].VolatileDataCount == 1 &&
                diff.Params.Output[0].VolatileDataCount == 1 && Idle(document), document, "data only: solve");
            var model = Model(open);
            Check(model.DataOnly && open.Message.EndsWith("data only", StringComparison.Ordinal) && Text(open, 1).Single().Contains("Mode: Data only"),
                "data only: Open IFC reports the mode");
            Check(values.Params.Output[0].VolatileData.AllData(false).Select(v => v?.ToString()).SequenceEqual(["60min", null, "90min"]),
                "data only: Property Value reads the ratings");
            Check(apply.Message.StartsWith("3 applied", StringComparison.Ordinal), "data only: Apply Edits applies Set Property: " + apply.Message);
            Check(Out<ElementGoo>(diff, 3).Length == 3, "data only: IFC Diff compares the opened model with its edits");
            Check(EditBaseSlot.Attaches == attaches, "data only: no eager reader is attached");
            var geometryErrors = geometry.RuntimeMessages(GH_RuntimeMessageLevel.Error);
            Check(geometryErrors.Count == 1 && geometryErrors[0] == ModelSession.DataOnlyMessage && geometry.Params.Output[1].VolatileDataCount == 0,
                "data only: Geometry reports Data only mode and outputs nothing");
            var analyticErrors = analytic.RuntimeMessages(GH_RuntimeMessageLevel.Error);
            Check(analyticErrors.Count == 1 && analyticErrors[0] == ModelSession.DataOnlyMessage && analytic.Params.Output[1].VolatileDataCount == 0,
                "data only: IFC Analytic reports Data only mode and outputs nothing");
            Check(document.Objects.OfType<GH_Component>().Where(c => c != geometry && c != analytic).All(c => c.RuntimeMessages(GH_RuntimeMessageLevel.Error).Count == 0),
                "data only: every other component solves: " + Errors(document));

            var record = Press((WriteIfcComponent)write, core, document, "data only: write edits");
            Check(record.Written && File.ReadAllText(output).Split("IFCLABEL('30min')").Length - 1 == 3, "data only: Write IFC writes the edited model");
            var opened = Press((WriteIfcComponent)writeOpened, core, document, "data only: write opened");
            Check(opened.Written && File.ReadAllBytes(copy).AsSpan().SequenceEqual(File.ReadAllBytes(source)) &&
                opened.Digest == model.SourceDigest, "data only: Write IFC writes the opened model byte for byte");

            // The mode persists; a definition saved before E7 has no Mode and loads in Full (the examples).
            var saved = Path.Combine(folder, "data-only.ghx");
            Check(new GH_DocumentIO { Document = document }.SaveQuiet(saved), "data only: the definition saves");
            using var loaded = ReadDefinition(saved);
            Check(loaded.Objects.OfType<OpenIfcComponent>().Single().Mode == ModelOpenMode.DataOnly, "data only: Open IFC's Mode persists");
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
