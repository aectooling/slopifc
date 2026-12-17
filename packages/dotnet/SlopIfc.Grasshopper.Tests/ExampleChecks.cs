using System.Windows.Forms;
using System.Drawing;
using System.Globalization;
using System.Reflection;
using Grasshopper;
using Grasshopper.GUI.Canvas;
using Grasshopper.GUI.Ribbon;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Special;
using Grasshopper.Kernel.Parameters;
using Grasshopper.Kernel.Types;
using Rhino.Runtime.InProcess;
using RG = Rhino.Geometry;
using SlopIfc.Grasshopper.Components;
using SlopIfc.Grasshopper.Services;

internal static partial class HostChecks
{
    private static readonly string[] ExampleNames = ["explore-model.ghx", "qa-missing-property.ghx", "design-context.ghx", "quantities-schedule.ghx", "bake-by-storey.ghx", "analytic-overview.ghx",
        "fill-fire-rating.ghx", "rename-storeys.ghx", "qa-fix-missing-psets.ghx", "review-two-drops.ghx", "create-from-rhino.ghx", "bim-ids-clash.ghx"];
    private const int DiffExampleMode = 9;
    private const int CreateExampleMode = 10;
    private const int BimExampleMode = 11;

    private static void RunExampleChecks(RhinoCore core, Type[] componentTypes)
    {
        // Load stock GH objects from Rhino, never from user add-ons or the package.
        foreach (var library in new[] { "MathComponents.gha", "XformComponents.gha" })
        {
            var path = Path.Combine(Path.GetDirectoryName(typeof(GH_Component).Assembly.Location)!, "Components", library);
            var assembly = System.Runtime.Loader.AssemblyLoadContext.Default.LoadFromAssemblyPath(path);
            var parse = typeof(GH_ComponentServer).GetMethods(BindingFlags.NonPublic | BindingFlags.Instance)
                .Single(m => m.Name == "ParseGHA" && m.GetParameters().Length == 3);
            parse.Invoke(Instances.ComponentServer, [assembly, path, Enum.ToObject(parse.GetParameters()[2].ParameterType, 2)]);
        }
        var folder = Program.ExamplesDirectory ?? Path.Combine(Program.PluginDirectory, "misc");
        if (Program.GenerateExamples)
        {
            Directory.CreateDirectory(folder);
            for (var mode = 0; mode < ExampleNames.Length; mode++)
            {
                using var document = CreateExample(componentTypes, mode);
                Check(new GH_DocumentIO { Document = document }.SaveQuiet(Path.Combine(folder, ExampleNames[mode])), "persona workflow saves");
            }
        }
        if (!Directory.Exists(folder))
        {
            Check(Program.ExamplesDirectory is null, "requested examples directory exists");
            return;
        }
        Check(Directory.GetFiles(folder, "*.ghx").Select(Path.GetFileName).Order().SequenceEqual(ExampleNames.Order()), "every shipped example is checked; no obsolete definitions");
        var screenshots = Program.ScreenshotsDirectory;
        if (screenshots is not null)
        {
            Directory.CreateDirectory(screenshots);
            using var ribbon = new GH_Ribbon { Width = 1800 };
            ribbon.PopulateRibbon();
            ribbon.ActiveTabName = "SlopIfc";
            ribbon.Height = ribbon.NearestHeight(150);
            Check(ribbon.ActiveTabName == "SlopIfc", "toolbar screenshot is on the SlopIfc tab");
            using var toolbar = new Bitmap(ribbon.Width, ribbon.Height);
            ribbon.DrawToBitmap(toolbar, ribbon.ClientRectangle);
            toolbar.Save(Path.Combine(screenshots, "toolbar.png"));
        }
        var packagedSample = Path.Combine(folder, "planar-opening.ifc");
        var fixture = File.Exists(packagedSample) ? packagedSample : Path.Combine(AppContext.BaseDirectory, "demo.ifc.txt");
        // Example 3's drops: misc/drop-1.ifc in the Yak package; in the repository the generator writes them
        // from the LFS sample (they are not committed).
        string? drops = null;
        string Drop(int n)
        {
            if (File.Exists(Path.Combine(folder, $"drop-{n}.ifc"))) return Path.Combine(folder, $"drop-{n}.ifc");
            if (drops is null)
            {
                drops = Path.Combine(ExampleOutputs(), "drops");
                // The repository root, found from the test binaries, whatever folder the examples are in.
                var root = new DirectoryInfo(AppContext.BaseDirectory);
                while (root is not null && !File.Exists(Path.Combine(root.FullName, "scripts", "make-diff-example"))) root = root.Parent;
                Check(root is not null, "review: the repository's scripts/make-diff-example is found");
                var script = Path.Combine(root!.FullName, "scripts", "make-diff-example");
                using var process = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("python", $"\"{script}\" --out \"{drops}\"")
                    { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true })!;
                var output = process.StandardOutput.ReadToEnd() + process.StandardError.ReadToEnd();
                process.WaitForExit();
                Check(process.ExitCode == 0, "review: scripts/make-diff-example writes the drops: " + output.Trim());
            }
            return Path.Combine(drops, $"drop-{n}.ifc");
        }
        try
        {
        foreach (var name in ExampleNames) SolveExample(name);
        }
        finally { RemoveExampleOutputs(); }

        void SolveExample(string name)
        {
            using var document = ReadDefinition(Path.Combine(folder, name));
            document.Enabled = true;
            Instances.DocumentServer.AddDocument(document);
            if (Instances.ActiveCanvas is not null) Instances.ActiveCanvas.Document = document;
            try
            {
                var components = document.Objects.OfType<GH_Component>().ToArray();
                GH_Component C(string title) => components.Single(c => c.Name == title);
                if (name == "review-two-drops.ghx") { SolveDiffExample(core, document, components, Drop(1), Drop(2)); return; }
                if (name == "create-from-rhino.ghx") { SolveCreateExample(core, document, components, name); return; }
                if (name == "bim-ids-clash.ghx") { SolveBimExample(core, document, components, name); return; }
                var open = C("Open IFC");
                Check(((OpenIfcComponent)open).Mode == ModelOpenMode.Full, name + ": a definition saved without Mode opens in Full");
                Check(((Grasshopper.Kernel.Parameters.Param_String)open.Params.Input[0]).PersistentData.AllData(true)
                    .Cast<GH_String>().All(value => string.IsNullOrEmpty(value.Value)), "workflow path is portable");
                Check(document.Objects.OfType<GH_Group>().Count() >= 3 &&
                    document.Objects.OfType<GH_Scribble>().Any(s => s.Text.Contains("misc/planar-opening.ifc")), "workflow has step groups and portable sample hint");
                SetText(open, 0, fixture);
                document.NewSolution(false);
                var selection = components.FirstOrDefault(c => c.Name == "Select Elements")!; // The fill example has none, QA fix two.
                if (name == "analytic-overview.ghx")
                {
                    var analytic = C("IFC Analytic"); var geometry = C("Geometry");
                    WaitFor(core, () => analytic.Params.Output[11].VolatileDataCount > 0 && analytic.Params.Output[2].VolatileData.AllData(true).OfType<GH_Brep>().Any(), document, name);
                    Check(analytic.Params.Input[4].Sources.Single() == geometry.Params.Output[4] && LocalBoolean(geometry, 3), "analytic example wires rebased overlay and Spaces meshes");
                    Check(Text(analytic, 8).Contains("derived") && document.Objects.OfType<GH_Panel>().Any(p => p.NickName == "Source (never implicit)" && p.SourceCount == 1), "analytic source is visible on the canvas");
                    Check(document.Objects.OfType<GH_Scribble>().Any(s => s.Text.Contains("no rooms")), "analytic example explains bundled sample limits");
                }
                else if (name is "fill-fire-rating.ghx" or "rename-storeys.ghx" or "qa-fix-missing-psets.ghx")
                {
                    // E5: nothing writes on open or solve; one press writes the edited model.
                    var apply = C("Apply Edits");
                    var writer = components.OfType<WriteIfcComponent>().Single();
                    WaitFor(core, () => apply.Params.Output[0].VolatileDataCount == 1 && components.OfType<IAsyncWork>().All(c => !c.IsPending), document, name);
                    document.NewSolution(false);
                    Check(writer.Message == WriteIfcComponent.Ready && writer.LastRecord is null && writer.Params.Output[0].VolatileDataCount == 0,
                        name + ": opening and solving the example writes nothing");
                    Check(writer.Params.Input[0].Sources.Single() == apply.Params.Output[0], name + ": Write IFC takes the edited model");
                    // Outside the user profile, so a screenshot of the Summary shows no account name.
                    var outFolder = Path.Combine(ExampleOutputs(), Path.GetFileNameWithoutExtension(name));
                    Directory.CreateDirectory(outFolder);
                    document.FilePath = Path.Combine(outFolder, name); // The relative Path resolves beside the saved definition.
                    writer.Press();
                    WaitFor(core, () => !writer.IsWriting && writer.LastRecord is not null, document, name + " write");
                    document.NewSolution(false);
                    var record = writer.LastRecord!;
                    Check(record.Written && File.Exists(record.File) && writer.Message.StartsWith("Written · ", StringComparison.Ordinal), name + ": one press writes the file");
                    using (var reopened = ModelSession.Open(record.File!, CancellationToken.None))
                        Check(reopened.SourceDigest == record.Digest, name + ": the written file reopens with the reported digest");
                    var written = File.ReadAllText(record.File!);
                    if (name == "fill-fire-rating.ghx")
                    {
                        Check(written.Contains("'FireRating',$,IFCLABEL('30min')") && written.Contains("IFCLABEL('60min')") && written.Contains("IFCLABEL('90min')") && !written.Contains("120min"),
                            "fill: the missing rating is written and existing ratings are kept");
                        Check(Text(apply, 2).Count(line => line.StartsWith("skipped", StringComparison.Ordinal)) == 1, "fill: the rated wall reports skipped: has value");
                    }
                    if (name == "rename-storeys.ghx")
                        Check(written.Contains("'Storey 1'") && written.Contains("'Storey 2'") && !written.Contains("'Level 1'"), "rename: both storeys are renamed from their current names");
                    if (name == "qa-fix-missing-psets.ghx")
                    {
                        var after = components.Where(c => c.Name == "Filter Elements").Single(c => c.Params.Input[0].Sources.Single().Attributes.GetTopLevel.DocObject is GH_Component source && source.Params.Input[0].Sources.Single() == apply.Params.Output[0]);
                        Check(after.Params.Output[0].VolatileDataCount == 0, "QA fix: the second filter on the edited model finds no missing IsExternal");
                        Check(written.Contains("'IsExternal',$,IFCBOOLEAN(.F.)") && written.Contains("'LoadBearing',$,IFCBOOLEAN(.T.)"), "QA fix: both properties are written");
                    }
                }
                else if (name == "quantities-schedule.ghx")
                {
                    var group = C("Group Elements"); var values = C("Property Value"); var sum = C("Mass Addition");
                    WaitFor(core, () => sum.Params.Output[0].VolatileDataCount == 2, document, name);
                    Check(Text(group, 1).SequenceEqual(new[] { "Level 1", "Level 2" }), "schedule orders storeys");
                    Check(group.Params.Output[2].VolatileData.AllData(true).Cast<GH_Integer>().Select(v => v.Value).SequenceEqual(new[] { 2, 1 }), "schedule preserves per-storey counts");
                    Check(values.Params.Output[0].VolatileData.AllData(true).All(v => v is GH_Number), "quantities are numeric, without parsing");
                    Check(sum.Params.Output[0].VolatileData.AllData(true).Select(v => v switch { GH_Number n => n.Value, GH_Integer n => (double)n.Value, _ => double.NaN }).SequenceEqual(new[] { 22d, 8d }), "per-storey sums match authored areas");
                    Check(sum.Params.Output[0].VolatileData.Paths.Select(p => p.ToString()).SequenceEqual(group.Params.Output[1].VolatileData.Paths.Select(p => p.ToString())), "schedule sums and labels share paths");
                    Check(Text(values, 1).All(u => u == "m²") && Text(values, 1).Length == 3, "schedule units are explicit square metres");
                    Check(values.Params.Output[2].VolatileData.AllData(true).Cast<GH_Boolean>().All(v => v.Value), "every scheduled quantity exists");
                    Check(document.Objects.OfType<GH_Panel>().Any(p => p.NickName == "Total area per storey (m²)" && p.SourceCount == 1), "schedule total reaches a labelled panel");
                }
                else
                {
                    var geometry = C("Geometry"); var preview = C("IFC Preview");
                    WaitFor(core, () => Text(preview, 0).Length > 0, document, name);
                    Check(geometry.Hidden && geometry.Params.Output[1].VolatileData.AllData(true).OfType<GH_Mesh>().All(m => m.Value.IsValid) &&
                        geometry.Params.Output[1].VolatileDataCount > 0, "valid meshes with Geometry preview hidden");
                    Check(preview.Params.Input[0].Sources.Single() == geometry.Params.Output[0] && preview.Params.Input[1].Sources.Single() == geometry.Params.Output[1], "preview uses aligned identities and meshes");
                    if (name == "explore-model.ghx")
                    {
                        var inspector = C("Element Inspector");
                        WaitFor(core, () => Text(inspector, 0).SingleOrDefault()?.Contains("60min") == true, document, "explorer report");
                        Check(C("Spatial Tree").Params.Output[0].VolatileDataCount == 5 && selection.Params.Output[0].VolatileDataCount == 3, "explorer browses hierarchy and chosen storey");
                        Check(Text(preview, 0).SequenceEqual(new[] { "Level 1" }) && preview.Params.Input[3].Sources.Single() == inspector.Params.Output[6], "explorer colors by Storey and highlights inspected element");
                        using (var menu = GeometryMenu(inspector)) FindMenuItem(menu, "Next element").PerformClick();
                        WaitFor(core, () => inspector.Params.Output[6].VolatileData.AllData(true).SingleOrDefault()?.ToString()?.Contains("#120") == true, document, "explorer next");
                        Check(Text(inspector, 0).Single().Contains("Wall without rating"), "Next moves report and highlight together");
                        using (var menu = GeometryMenu(inspector)) FindMenuItem(menu, "Previous element").PerformClick();
                        WaitFor(core, () => Text(inspector, 0).SingleOrDefault()?.Contains("60min") == true, document, "explorer previous");
                    }
                    if (name == "qa-missing-property.ghx")
                    {
                        var filter = C("Filter Elements"); var property = C("Property Value");
                        WaitFor(core, () => filter.Params.Output[2].VolatileDataCount == 3, document, "QA mask");
                        Check(filter.Params.Output[0].VolatileDataCount == 1 && filter.Params.Output[1].VolatileDataCount == 2 &&
                            filter.Params.Output[0].VolatileData.AllData(true).Single().ToString()!.Contains("#120"), "QA finds exactly one wall without FireRating");
                        Check(preview.Params.Input[6].Sources.Single() == selection.Params.Output[0] && preview.Params.Input[2].Sources.Single() == property.Params.Output[0] &&
                            preview.Params.Input[3].Sources.Single() == filter.Params.Output[0], "QA uses identity-aligned values and missing highlights");
                        Check(Text(preview, 0).Contains("Missing") && preview.Params.Output[1].VolatileData.AllData(true).Cast<GH_Colour>().Any(c => c.Value.ToArgb() == Color.Red.ToArgb()), "QA missing category is red");
                        Check(LocalBoolean(preview, 4) && document.Objects.OfType<GH_Panel>().Single(p => p.NickName == "Missing / total").VolatileData.AllData(true).Select(v => v.ToString()).SequenceEqual(new[] { "1", "3" }), "QA ghosts others and displays missing / total counts");
                    }
                    if (name is "design-context.ghx" or "bake-by-storey.ghx")
                    {
                        var bake = C("IFC Bake");
                        WaitFor(core, () => Text(bake, 2).Any(t => t.Contains("Ready:")), document, "bake ready");
                        Check(bake.Params.Input[7].Sources.Single() == geometry.Params.Output[4] &&
                            bake.Params.Input[8].Sources.Single() is GH_ButtonObject && bake.Params.Output[0].VolatileDataCount == 0, "world placement wired; no bake on open");
                        if (name == "design-context.ghx")
                        {
                            var transform = C("Transform");
                            WaitFor(core, () => transform.Params.Output[0].VolatileDataCount == 3, document, "world meshes");
                            var meshes = transform.Params.Output[0].VolatileData.AllData(true).Cast<GH_Mesh>().ToArray();
                            Check(selection.Params.Output[0].VolatileDataCount == 3 && meshes.All(m => Math.Abs(m.Value.GetBoundingBox(true).Min.X - 98) < 1e-5 && Math.Abs(m.Value.GetBoundingBox(true).Max.X - 102) < 1e-5), "design selects walls and slab on Level 1 and applies World exactly once to meshes");
                            Check(transform.Params.Input[1].Sources.Single() == geometry.Params.Output[4], "design uses the World transform");
                        }
                    }
                }
                foreach (var component in components)
                    Check(component.RuntimeMessages(GH_RuntimeMessageLevel.Error).Count == 0, name + ": " + component.Name + " solves without errors");
                if (screenshots is not null) SaveCanvas(document, screenshots, name);
            }
            finally { Instances.DocumentServer.RemoveDocument(document); }
        }
    }

    // E6 example 3 (section 5): two drops, IFC Diff, Change preview from both, Diff Details.
    private static void SolveDiffExample(RhinoCore core, GH_Document document, GH_Component[] components, string drop1, string drop2)
    {
            var opens = components.Where(c => c.Name == "Open IFC").OrderBy(c => c.Attributes.Pivot.Y).ToArray();
            Check(opens.Length == 2 && opens.All(o => ((Param_String)o.Params.Input[0]).PersistentData.AllData(true).Cast<GH_String>().All(v => string.IsNullOrEmpty(v.Value))),
                "review: both drop paths are portable");
            Check(document.Objects.OfType<GH_Group>().Count() >= 3 &&
                document.Objects.OfType<GH_Scribble>().Any(s => s.Text.Contains("misc/drop-1.ifc") && s.Text.Contains("misc/drop-2.ifc")), "review: step groups and the packaged drops' hint");
            SetText(opens[0], 0, drop1);
            SetText(opens[1], 0, drop2);
            document.NewSolution(false);
            var diff = components.Single(c => c.Name == "IFC Diff");
            var details = components.Single(c => c.Name == "Diff Details");
            var preview = (IfcPreviewComponent)components.Single(c => c.Name == "IFC Preview");
            var geometries = components.Where(c => c.Name == "Geometry").OrderBy(c => c.Attributes.Pivot.Y).ToArray();
            WaitFor(core, () => components.OfType<IAsyncWork>().All(c => !c.IsPending) && Text(preview, 0).Length > 0 && details.Message.EndsWith("rows", StringComparison.Ordinal), document, "review");
            document.NewSolution(false);
            WaitFor(core, () => components.OfType<IAsyncWork>().All(c => !c.IsPending), document, "review settle");
            Check(diff.Params.Input[0].Sources.Single() == opens[0].Params.Output[0] && diff.Params.Input[1].Sources.Single() == opens[1].Params.Output[0] &&
                geometries[0].Params.Input[1].Sources.Single() == diff.Params.Output[2] && preview.Params.Input[6].Sources.Single() == diff.Params.Output[4] &&
                preview.Params.Input[2].Sources.Single() == diff.Params.Output[5] && preview.ColorBy == PreviewColorBy.Change && preview.Params.Input[0].SourceCount == 2,
                "review: Removed feeds Geometry 1, Elements and Status feed Preview, and both Geometry sources feed one Preview");
            Check(Output(diff, 1).Length == 1 && Output(diff, 2).Length == 3 && Output(diff, 3).Length == 5 && Text(diff, 5).Count(s => s == "unpaired") == 3,
                $"review: the drops give 1 added, 3 removed, 5 changed and 3 unpaired elements ({diff.Message})");
            var legend = Text(preview, 0).Zip(preview.Params.Output[2].VolatileData.AllData(true).Cast<GH_Integer>().Select(i => i.Value)).Select(p => p.First + " " + p.Second).ToArray();
            // Mesh instances, not elements: the two removed doors are drawn from 21 meshes, the removed beam from 2.
            Check(legend.SequenceEqual(["Added 1", "Changed 5", "Removed 23", "Unresolved 2", "Unchanged 3393"]),
                "review: the Change legend counts each state's meshes: " + string.Join(", ", legend));
            Check(geometries.Select(g => g.Params.Output[4].VolatileData.AllData(true).OfType<GH_Transform>().Single().Value).Distinct().Count() == 1,
                "review: both drops share one World transform, so their meshes stay aligned");
            Check(details.Params.Output[2].VolatileData.AllData(true).Any(f => f.ToString() == "Name"), "review: Diff Details lists the renamed walls' Name rows");
            foreach (var component in components)
                Check(component.RuntimeMessages(GH_RuntimeMessageLevel.Error).Count == 0, "review-two-drops.ghx: " + component.Name + " solves without errors");
            if (Program.ScreenshotsDirectory is { } shots)
            {
                if (ScreenshotScene == "review") CaptureChange(preview, shots, "change-review-two-drops");
                SaveCanvas(document, shots, "review-two-drops.ghx");
            }

            static ulong[] Output(GH_Component component, int index) => component.Params.Output[index].VolatileData.AllData(true).OfType<SlopIfc.Grasshopper.Types.ElementGoo>().Select(e => e.Value.ExpressId).ToArray();
    }

    // Authoring example: New IFC → Create Elements → Set Property → Apply Edits → Geometry, Preview, Validate, Write.
    private static void SolveCreateExample(RhinoCore core, GH_Document document, GH_Component[] components, string name)
    {
        GH_Component C(string title) => components.Single(c => c.Name == title);
        Check(document.Objects.OfType<GH_Group>().Count() >= 4 && !components.Any(c => c.Name == "Open IFC"), name + ": step groups, and no file to open");
        // The internalized shapes are metre values in document units; the host document is in metres.
        Check(Rhino.RhinoDoc.ActiveDoc?.ModelUnitSystem is null or Rhino.UnitSystem.Meters, name + ": the example's shapes are checked in a metre document");
        document.NewSolution(false);
        var create = C("Create Elements"); var apply = C("Apply Edits"); var validate = C("Validate IFC"); var preview = C("IFC Preview"); var geometry = C("Geometry");
        var writer = components.OfType<WriteIfcComponent>().Single();
        WaitFor(core, () => validate.Params.Output[0].VolatileDataCount == 1 && Text(preview, 0).Length > 0 && components.OfType<IAsyncWork>().All(c => !c.IsPending), document, name);
        document.NewSolution(false);
        var status = Text(create, 2);
        Check(status.Length == 3 && status[0] == "faceted_brep" && status[1].StartsWith("mesh (fallback: curved", StringComparison.Ordinal) && status[2] == "mesh",
            name + ": the wall becomes a faceted B-rep, the curved column and the mesh drawable meshes: " + string.Join(" | ", status));
        Check(apply.Message.StartsWith("3 applied", StringComparison.Ordinal), name + ": Set Property applies to the three created elements: " + apply.Message);
        Check(validate.Params.Output[0].VolatileData.AllData(true).OfType<GH_Boolean>().Single().Value, name + ": Validate IFC finds the model valid: " + string.Join("; ", Text(validate, 1)));
        Check(geometry.Hidden && geometry.Params.Output[1].VolatileData.AllData(true).OfType<GH_Mesh>().Count(m => m.Value.IsValid) >= 3, name + ": Geometry draws the created bodies");
        Check(writer.Message == WriteIfcComponent.Ready && writer.LastRecord is null, name + ": opening and solving the example writes nothing");
        var outFolder = Path.Combine(ExampleOutputs(), Path.GetFileNameWithoutExtension(name));
        Directory.CreateDirectory(outFolder);
        document.FilePath = Path.Combine(outFolder, name);
        writer.Press();
        WaitFor(core, () => !writer.IsWriting && writer.LastRecord is not null, document, name + " write");
        var record = writer.LastRecord!;
        Check(record.Written && File.Exists(record.File), name + ": one press writes the file: " + record.Summary);
        using (var reopened = ModelSession.Open(record.File!, CancellationToken.None))
            Check(reopened.SourceDigest == record.Digest && reopened.Read((reader, _) => reader.QueryType("IfcWall").Count == 1 && reader.QueryType("IfcColumn").Count == 1 &&
                reader.QueryType("IfcFurniture").Count == 1 && reader.QueryType("IfcBuildingStorey").Count == 2, CancellationToken.None), name + ": the written file reopens with its elements");
        // Set Property shares one property set among the elements it gives the same value.
        var related = File.ReadAllLines(record.File!).Where(l => l.Contains("IFCRELDEFINESBYPROPERTIES(")).ToArray();
        Check(File.ReadAllText(record.File!).Contains("'Source',$,IFCLABEL('Rhino')") && related.Length == 1 &&
            System.Text.RegularExpressions.Regex.Match(related[0], @"\((#\d+(,#\d+)*)\)").Groups[1].Value.Split(',').Length == 3,
            name + ": the property set is written and related to the three elements: " + string.Join(" ", related));
        foreach (var component in components)
            Check(component.RuntimeMessages(GH_RuntimeMessageLevel.Error).Count == 0, name + ": " + component.Name + " solves without errors");
        if (Program.ScreenshotsDirectory is { } shots) SaveCanvas(document, shots, name);
    }

    private const string BimExampleIds = """
        <?xml version="1.0"?>
        <ids xmlns="http://standards.buildingsmart.org/IDS">
          <info><title>Room and wall checks</title></info>
          <specifications>
            <specification name="Walls are named" ifcVersion="IFC2X3 IFC4 IFC4X3_ADD2">
              <applicability minOccurs="1" maxOccurs="unbounded"><entity><name><simpleValue>IFCWALL</simpleValue></name></entity></applicability>
              <requirements><attribute><name><simpleValue>Name</simpleValue></name></attribute></requirements>
            </specification>
            <specification name="Rooms have a long name" ifcVersion="IFC2X3 IFC4 IFC4X3_ADD2">
              <applicability minOccurs="1" maxOccurs="unbounded"><entity><name><simpleValue>IFCSPACE</simpleValue></name></entity></applicability>
              <requirements><attribute><name><simpleValue>LongName</simpleValue></name></attribute></requirements>
            </specification>
          </specifications>
        </ids>
        """;

    // BIM example: New IFC → Create Walls → Place Openings → Create Slabs → Create Spaces → IDS, Clash, Validate.
    private static void SolveBimExample(RhinoCore core, GH_Document document, GH_Component[] components, string name)
    {
        GH_Component C(string title) => components.Single(c => c.Name == title);
        Check(document.Objects.OfType<GH_Group>().Count() >= 4 && !components.Any(c => c.Name == "Open IFC"), name + ": step groups, and no file to open");
        Check(Rhino.RhinoDoc.ActiveDoc?.ModelUnitSystem is null or Rhino.UnitSystem.Meters, name + ": the example's curves are checked in a metre document");
        document.NewSolution(false);
        var walls = C("Create Walls"); var openings = C("Place Openings"); var slabs = C("Create Slabs"); var spaces = C("Create Spaces");
        var ids = C("IFC IDS Check"); var clash = C("IFC Clash Check"); var validate = C("Validate IFC"); var preview = C("IFC Preview");
        WaitFor(core, () => validate.Params.Output[0].VolatileDataCount == 1 && ids.Params.Output[0].VolatileDataCount == 1 && clash.Params.Output[6].VolatileDataCount == 1 &&
            Text(preview, 0).Length > 0 && components.OfType<IAsyncWork>().All(c => !c.IsPending), document, name);
        document.NewSolution(false);
        foreach (var component in components)
            Check(component.RuntimeMessages(GH_RuntimeMessageLevel.Error).Count == 0 && component.RuntimeMessages(GH_RuntimeMessageLevel.Warning).Count == 0,
                name + ": " + component.Name + " solves without errors or warnings");
        Check(Text(walls, 2).Single().StartsWith("Created 4 walls", StringComparison.Ordinal) && Text(walls, 2).Single().Contains("joined 4 pairs"), name + ": four joined walls: " + Text(walls, 2).Single());
        Check(openings.Params.Output[2].VolatileDataCount == 4 && slabs.Params.Output[1].VolatileDataCount == 1 && spaces.Params.Output[1].VolatileDataCount == 1,
            name + ": four openings, a slab and a room");
        Check(ids.Params.Output[0].VolatileData.AllData(true).OfType<GH_Boolean>().Single().Value && Text(ids, 1).Length == 2, name + ": both IDS specifications pass: " + string.Join(" | ", Text(ids, 1)));
        Check(clash.Params.Output[0].VolatileDataCount == 0 && Text(clash, 6).Single().StartsWith("Clashes: 0", StringComparison.Ordinal), name + ": no clashes: " + Text(clash, 6).Single());
        Check(validate.Params.Output[0].VolatileData.AllData(true).OfType<GH_Boolean>().Single().Value, name + ": Validate IFC finds the model valid: " + string.Join("; ", Text(validate, 1)));
        if (Program.ScreenshotsDirectory is { } shots) SaveCanvas(document, shots, name);
    }

    /// Saves the definition's canvas as <c>name</c>.png in <paramref name="folder"/>.
    private static void SaveCanvas(GH_Document document, string folder, string name)
    {
        using var canvas = new GH_Canvas { Document = document };
        var bounds = document.BoundingBox(false);
        bounds.Inflate(54, 54);
        var region = Rectangle.Ceiling(bounds);
        var viewport = new GH_Viewport { Size = region.Size, Zoom = 1, Target = new Point(-region.X, -region.Y) };
        using var bitmap = canvas.GenerateHiResImageTile(viewport, Color.White);
        bitmap.Save(Path.Combine(folder, Path.GetFileNameWithoutExtension(name) + ".png"));
    }

    // One folder per process run, outside the user profile so a screenshot of Summary shows no
    // account name, and removed after the example checks.
    private static string? exampleOutputs;
    private static string ExampleOutputs()
    {
        if (exampleOutputs is not null) return exampleOutputs;
        var leaf = "slopifc-e5-examples-" + Guid.NewGuid().ToString("N")[..8];
        var root = Path.Combine(Path.GetPathRoot(Path.GetTempPath())!, leaf);
        try { Directory.CreateDirectory(root); }
        catch (UnauthorizedAccessException) { root = Path.Combine(Path.GetTempPath(), leaf); Directory.CreateDirectory(root); }
        return exampleOutputs = root;
    }
    private static void RemoveExampleOutputs()
    {
        if (exampleOutputs is { } root && Directory.Exists(root)) Directory.Delete(root, true);
        exampleOutputs = null;
    }

    private static GH_Document CreateExample(Type[] types, int mode)
    {
        var document = new GH_Document();
        T Place<T>(T obj, float x, float y) where T : IGH_DocumentObject
        {
            obj.CreateAttributes(); obj.Attributes.Pivot = new PointF(x, y); document.AddObject(obj, false); return obj;
        }
        GH_Component Add(string name, float x, float y)
        {
            var type = types.SingleOrDefault(t => t.Name == (name == "IFC Analytic" ? "Analytic" : name.Replace(" ", "")) + "Component");
            var candidates = Instances.ComponentServer.ObjectProxies.Where(p => p.Desc.Name == name && !p.Obsolete && typeof(GH_Component).IsAssignableFrom(p.Type)).ToArray();
            if (type is null && candidates.Length != 1) throw new InvalidOperationException(name + ": " + string.Join(" | ", candidates.Select(p => p.Type.FullName + " " + p.Desc.Description)));
            var component = type is not null ? (GH_Component)Activator.CreateInstance(type)! : (GH_Component)candidates.Single().CreateInstance();
            return Place(component, x, y);
        }
        GH_Panel Panel(string label, IGH_Param source, float x, float y, int width = 220, int height = 110)
        {
            var panel = Place(new GH_Panel { NickName = label }, x, y);
            panel.Properties.Colour = Color.Gainsboro;
            panel.Attributes.Bounds = new RectangleF(x, y, width, height); panel.AddSource(source); return panel;
        }
        GH_Panel TextPanel(string text, float x, float y)
        {
            var panel = Place(new GH_Panel { UserText = text }, x, y);
            panel.Properties.Colour = Color.Gainsboro;
            panel.Attributes.Bounds = new RectangleF(x, y, 210, 80); return panel;
        }
        void Step(string title, string text, float x, float y, params IGH_DocumentObject[] objects)
        {
            var note = Place(new GH_Scribble { Text = text, Font = new Font(FontFamily.GenericSansSerif, 10) }, x, y);
            var group = Place(new GH_Group { NickName = title, Colour = Color.FromArgb(30, 0, 0, 0), Border = GH_GroupBorder.Box }, x, y);
            foreach (var obj in objects.Append(note)) group.AddObject(obj.InstanceGuid);
        }
        void Wire(GH_Component from, int output, GH_Component to, int input) => to.Params.Input[input].AddSource(from.Params.Output[output]);
        void ColorBy(GH_Component preview, string modeName)
        {
            var property = preview.GetType().GetProperty("ColorBy")!; property.SetValue(preview, Enum.Parse(property.PropertyType, modeName));
        }
        if (mode == DiffExampleMode) return DiffExample();
        if (mode == CreateExampleMode) return CreateFromRhinoExample();
        if (mode == BimExampleMode) return BimExample();
        var open = Add("Open IFC", 180, 220); SetText(open, 0, "");
        Step("1 · Open a model", "Choose IFC file… on Open IFC.\nPath is intentionally blank.\nTry the Yak sample: misc/planar-opening.ifc\nIn the repo choose demo.ifc.txt (All files).", 60, 40, open);
        if (mode >= 6) return EditExample();
        var selection = Add("Select Elements", 510, 230); Wire(open, 0, selection, 0);
        if (mode is 1 or 3) SetText(selection, 1, "Walls");
        if (mode == 2) selection.GetType().GetProperty("SelectedTypes")!.SetValue(selection, new[] { "Walls", "Slabs" });
        var count = Panel("Selected elements", selection.Params.Output[1], 400, 430);
        if (mode is 0 or 2)
        {
            var storey = TextPanel("Level 1", 390, 310); selection.Params.Input[2].AddSource(storey);
            Step("2 · Select a storey", "Edit Level 1 to your storey name.\nRight-click Select Elements for types.\nStoreys also accepts storey Elements.", 390, 80, selection, storey, count);
        }
        else if (mode == 5) Step("2 · Optional selection", "Model alone queries all products, including rooms.\nTo narrow the query, wire these Elements\nto IFC Analytic's Elements input.\nChoose Columns, Beams or Spaces in the menu.", 390, 80, selection, count);
        else Step(mode == 4 ? "2 · Select products" : "2 · Select walls", mode == 4 ? "Products except openings/virtuals by default.\nThis includes spatial products without geometry.\nChoose types/storeys for your bake." : "Walls includes wall subclasses.\nUse Count to check the selection.", 390, 80, selection, count);
        if (mode == 5)
        {
            // Model-only analytics includes every product; selection is an optional refinement.
            var context = Add("Geometry", 850, 240); context.Hidden = true; Wire(open, 0, context, 0); SetBoolean(context, 3, true);
            var display = Add("IFC Preview", 1180, 220); Wire(context, 0, display, 0); Wire(context, 1, display, 1); Wire(context, 4, display, 7);
            var meshSummary = Panel("Mesh coverage", context.Params.Output[5], 730, 450, 250, 160);
            Step("3 · Mesh overlay", "Spaces includes room meshes.\nWorld places analytics in this rebased frame.\nGeometry preview is hidden; IFC Preview shows context.", 730, 50, context, display, meshSummary);
            var analytic = Add("IFC Analytic", 850, 930); Wire(open, 0, analytic, 1); Wire(context, 4, analytic, 4);
            var kind = TextPanel("Auto", 390, 850); analytic.Params.Input[2].AddSource(kind);
            var source = TextPanel("Prefer authored", 390, 1020); analytic.Params.Input[3].AddSource(source);
            Step("4 · Exact geometry without meshing", "Auto: columns/beams/walls → centre lines; spaces → prisms.\nSlabs → outlines; other products → placement frames.\nTry Axis or Prism/Volume; keep Source visible.\nSample has slab outlines, no rooms or columns; wall axes may be unsupported.\nUse a room-bearing IFC for volumes. Null is not zero.", 370, 650, analytic, kind, source);
            var sources = Panel("Source (never implicit)", analytic.Params.Output[8], 1090, 850, 240, 130);
            var references = Panel("Reference / source item", analytic.Params.Output[9], 1370, 850, 260, 130);
            var statuses = Panel("Status / unsupported records", analytic.Params.Output[11], 1090, 1060, 300, 150);
            var volumes = Panel("Room volumes (document units cubed)", analytic.Params.Output[6], 1420, 1060, 270, 150);
            var curves = Place(new Param_Curve { NickName = "Centre lines / outlines" }, 1180, 1370); curves.AddSource(analytic.Params.Output[1]);
            var rooms = Place(new Param_Brep { NickName = "Room prisms / planar outlines" }, 1480, 1370); rooms.AddSource(analytic.Params.Output[2]);
            analytic.Hidden = true;
            Step("5 · Inspect source and quantities", "Authored axes can intentionally extend beyond solids.\nPrefer authored falls back per element/kind; it never mixes sources.\nLoops: outer then holes; Area/Volume appear once per record.\nOrdinary GH Bake restores true world placement and IFC identity.\nIFC Bake curve input is a follow-up.", 1090, 620, sources, references, statuses, volumes, curves, rooms);
            return document;
        }
        if (mode == 3)
        {
            var group = Add("Group Elements", 820, 220); Wire(selection, 0, group, 0); SetText(group, 1, "Storey");
            var labels = Panel("Storey", group.Params.Output[1], 720, 420);
            var counts = Panel("Walls per storey", group.Params.Output[2], 720, 580);
            Step("3 · Group by storey", "One branch per storey, naturally sorted.\nKeep these paths through the schedule.", 720, 60, group, labels, counts);
            var property = Add("Property Value", 1140, 230); Wire(group, 0, property, 0); SetText(property, 1, "Qto_WallBaseQuantities.NetSideArea");
            var areas = Panel("Authored areas", property.Params.Output[0], 1040, 440);
            var units = Panel("Check every unit before summing", property.Params.Output[1], 1040, 600);
            var found = Panel("Found (all must be True)", property.Params.Output[2], 1040, 760);
            Step("4 · Read one quantity", "Use the exact Qto key in your model.\nValues stay numeric; units are authored.\nCheck Found and Units; never sum mixed units.\nMissing data is not a zero quantity.", 1040, 40, property, areas, units, found);
            var sum = Add("Mass Addition", 1490, 230); Wire(property, 0, sum, 0);
            var totals = Panel("Total area per storey (m²)", sum.Params.Output[0], 1430, 430);
            Step("5 · Schedule", "Mass Addition sums EACH branch.\nRead total + storey at the same path.\nSample: Level 1 = 22 m²; Level 2 = 8 m².\nDo not flatten the input.", 1400, 60, sum, totals);
            return document;
        }
        var geometry = Add("Geometry", 850, 250); geometry.Hidden = true; Wire(open, 0, geometry, 0); Wire(selection, 0, geometry, 1);
        var summary = Panel("Geometry coverage", geometry.Params.Output[5], 750, 460, 230, 170);
        Step("3 · Prepare meshes", "Geometry is hidden to avoid double preview.\nElements + Meshes must travel together.\nRead Summary for skipped/partial products.", 750, 80, geometry, summary);
        var preview = Add("IFC Preview", 1240, 240); Wire(geometry, 0, preview, 0); Wire(geometry, 1, preview, 1); Wire(geometry, 4, preview, 7);
        var legend = Panel("Legend", preview.Params.Output[0], 1140, 440);
        var meshCounts = Panel("Mesh instances per category", preview.Params.Output[2], 1140, 600);
        Step("4 · Display", "Preview's menu chooses Color by.\nLegend counts are mesh instances, not elements.\nWorld is connected for ordinary Bake.", 1140, 80, preview, legend, meshCounts);
        if (mode == 0)
        {
            ColorBy(preview, "Storey");
            var spatial = Add("Spatial Tree", 180, 670); Wire(open, 0, spatial, 0);
            var paths = Panel("Spatial hierarchy", spatial.Params.Output[1], 60, 860, 250, 160);
            Step("Browse · Spatial context", "Read Project/Site/Building/Storey paths.\nInclude spaces is available in the menu.\nUse a storey name in step 2.", 160, 535, spatial, paths);
            var inspector = Add("Element Inspector", 850, 950); Wire(selection, 0, inspector, 0); Wire(inspector, 6, preview, 3);
            var report = Panel("Inspected element report", inspector.Params.Output[0], 1110, 970, 470, 260);
            Step("Inspect · Previous / Next", "Right-click Previous element / Next element.\nLeave Index unwired to use those controls.\nElement output keeps Highlight on the report.\nSample: 3 elements on Level 1.", 730, 790, inspector, report);
        }
        if (mode == 1)
        {
            ColorBy(preview, "Values"); SetBoolean(preview, 4, true);
            var property = Add("Property Value", 820, 950); Wire(selection, 0, property, 0); SetText(property, 1, "Pset_WallCommon.FireRating");
            Wire(property, 0, preview, 2); Wire(selection, 0, preview, 6);
            var values = Panel("FireRating (null = missing)", property.Params.Output[0], 720, 1120);
            Step("5 · Read the QA property", "One key; keep nulls in their slots.\nValue elements = the SAME selection.\nMissing color defaults to red.", 720, 740, property, values);
            var filter = Add("Filter Elements", 510, 940); Wire(selection, 0, filter, 0);
            SetText(filter, 1, "Pset_WallCommon.FireRating"); SetText(filter, 2, "missing"); Wire(filter, 0, preview, 3);
            var length = Add("List Length", 500, 1180); Wire(filter, 0, length, 0);
            var missing = Panel("Missing / total", length.Params.Output[0], 390, 1320); missing.AddSource(selection.Params.Output[1]);
            Step("6 · Find missing ratings", "Filter reads the same key, condition missing.\nMatched → Highlight; Ghost others = True.\nSample: 1 missing / 3 walls; others grey.\nWith no visible matches Preview draws normally.", 370, 740, filter, length, missing);
        }
        if (mode is 2 or 4)
        {
            var bake = Add("IFC Bake", 1240, 1060);
            foreach (var wire in new[] { (0, 0), (1, 1), (3, 6), (4, 7) }) Wire(geometry, wire.Item1, bake, wire.Item2);
            var button = Place(new GH_ButtonObject { NickName = "Bake to Rhino" }, 840, 1210); bake.Params.Input[8].AddSource(button);
            var ready = Panel("Bake readiness", bake.Params.Output[2], 1430, 960, 270, 130);
            var layers = Panel("Layers after bake", bake.Params.Output[1], 1430, 1140);
            Step("Bake · Press only when ready", "World restores original IFC placement.\nDefault layers: IFC::{Storey}::{Type}.\nButton bakes once. Re-bake replaces prior objects.\nOpening this definition never bakes.", 1070, 800, bake, button, ready, layers);
            if (mode == 2)
            {
                var transform = Add("Transform", 510, 880); transform.Hidden = true;
                Wire(geometry, 1, transform, 0); Wire(geometry, 4, transform, 1);
                var meshes = Place(new Grasshopper.Kernel.Parameters.Param_Mesh { NickName = "World meshes" }, 710, 1110);
                meshes.Hidden = true; meshes.AddSource(transform.Params.Output[0]);
                Step("Use · True placement meshes", "Transform Meshes by World from model ONCE.\nWorld meshes are ready for downstream design.\nIFC Bake takes original Geometry meshes + World.\nDo not feed world meshes AND World into Bake.", 390, 710, transform, meshes);
            }
        }
        return document;

        // E6 example 3 (section 5): review what changed between two consultant drops.
        GH_Document DiffExample()
        {
            var first = Add("Open IFC", 180, 200); SetText(first, 0, "");
            var second = Add("Open IFC", 180, 420); SetText(second, 0, "");
            Step("1 · Open both drops", "Choose IFC file… on each Open IFC: drop 1, then drop 2.\nPaths are intentionally blank.\nTry the Yak samples misc/drop-1.ifc and misc/drop-2.ifc\n(in the repo, scripts/make-diff-example writes them).", 60, 40, first, second);
            var diff = Add("IFC Diff", 520, 300); Wire(first, 0, diff, 0); Wire(second, 0, diff, 1);
            var summary = Panel("Summary", diff.Params.Output[6], 450, 520, 330, 230);
            Step("2 · Compare", "IFC Diff matches by GlobalId, never by Express ID.\nMessage: changed · added · removed, or partial coverage.\nUnpaired: a duplicate or invalid GlobalId.", 440, 120, diff, summary);
            var removedGeometry = Add("Geometry", 880, 180); removedGeometry.Hidden = true; Wire(first, 0, removedGeometry, 0); Wire(diff, 2, removedGeometry, 1);
            var allGeometry = Add("Geometry", 880, 420); allGeometry.Hidden = true; Wire(second, 0, allGeometry, 0);
            // Each Geometry moves its own model near the origin by its own extents; off, both drops share the model frame.
            foreach (var g in new[] { removedGeometry, allGeometry }) SetBoolean(g, 6, false);
            var preview = Add("IFC Preview", 1230, 300);
            foreach (var g in new[] { removedGeometry, allGeometry }) { Wire(g, 0, preview, 0); Wire(g, 1, preview, 1); }
            Wire(diff, 4, preview, 6); Wire(diff, 5, preview, 2); Wire(allGeometry, 4, preview, 7);
            ColorBy(preview, "Change");
            var legend = Panel("Change legend", preview.Params.Output[0], 1140, 520, 220, 140);
            var counts = Panel("Meshes per state", preview.Params.Output[2], 1380, 520, 160, 140);
            Step("3 · Show the change", "Drop 2 draws everything; drop 1 only what was removed.\nCoordinate to origin is off on both, so the drops share one frame.\nAdded: light fill, dark edge. Changed: dark fill. Removed: heavy outline.\nUnresolved (unpaired included): dashed outline. Unchanged: ghosted.", 820, 40, removedGeometry, allGeometry, preview, legend, counts);
            var details = Add("Diff Details", 880, 760); Wire(diff, 0, details, 0);
            var fields = Panel("Field", details.Params.Output[2], 1100, 760, 220, 200);
            var before = Panel("Before", details.Params.Output[3], 1340, 760, 200, 200);
            var after = Panel("After", details.Params.Output[4], 1560, 760, 200, 200);
            Step("4 · Read each change", "One branch per element, then one per changed set or relationship.\nFields filters keys, such as Pset_*.* or Name.\nBefore and After of occurrence properties can feed Set Property.", 820, 640, details, fields, before, after);
            return document;
        }

        // Authoring: New IFC, Rhino geometry as IFC elements, a property, and the usual Geometry, Validate and Write.
        GH_Document CreateFromRhinoExample()
        {
            GH_Panel Lines(string text, float x, float y)
            {
                var panel = TextPanel(text, x, y);
                panel.Properties.Multiline = false; // One item per line.
                return panel;
            }
            var created = Add("New IFC", 180, 220);
            created.Params.Input[0].AddSource(Lines("IFC4", 20, 200));
            var storeys = Lines("Level 1\nLevel 2", 20, 290); created.Params.Input[4].AddSource(storeys);
            var elevations = Lines("0\n3.5", 20, 380); created.Params.Input[5].AddSource(elevations);
            var info = Panel("Info", created.Params.Output[2], 260, 470, 250, 160);
            Step("1 · Start a model", "New IFC makes project, site, building and storeys in memory.\nElevations are in Rhino document units.\nRight-click for metres or millimetres and the schema.", 0, 40, created, storeys, elevations, info);
            // Internalized shapes are plain coordinates in Rhino document units; these are metre values,
            // so the example assumes a metre document (as the test host is).
            var breps = Place(new Param_Brep { NickName = "Breps" }, 600, 200);
            breps.PersistentData.Append(new GH_Brep(RG.Brep.CreateFromBox(new RG.BoundingBox(0, 0, 0, 6, 0.25, 3))));
            breps.PersistentData.Append(new GH_Brep(new RG.Cylinder(new RG.Circle(new RG.Plane(new RG.Point3d(3, 3, 0), RG.Vector3d.ZAxis), 0.25), 3).ToBrep(true, true)));
            var meshes = Place(new Param_Mesh { NickName = "Meshes" }, 600, 260);
            meshes.PersistentData.Append(new GH_Mesh(RG.Mesh.CreateFromBox(new RG.BoundingBox(1, 1, 3.5, 2.2, 1.8, 4.2), 1, 1, 1)));
            var types = Lines("IfcWall\nIfcColumn\nIfcFurniture", 600, 330);
            var names = Lines("Wall A\nColumn A\nDesk", 600, 420);
            var levels = Lines("Level 1\nLevel 1\nLevel 2", 600, 510);
            var create = Add("Create Elements", 880, 230); Wire(created, 0, create, 0);
            create.Params.Input[1].AddSource(breps); create.Params.Input[1].AddSource(meshes);
            create.Params.Input[2].AddSource(types); create.Params.Input[3].AddSource(names); create.Params.Input[4].AddSource(levels);
            var status = Panel("Status (body per item)", create.Params.Output[2], 860, 430, 260, 110);
            Step("2 · Rhino geometry to IFC", "The internalized Breps and Meshes are in metres and assume a metre\nRhino document; set your own shapes in any document units.\nPlanar Breps become faceted B-reps, curved ones meshes;\nStatus says which and why (right-click Encoding to choose).\nTypes, names and storeys align per item; GlobalIds stay stable.", 580, 40, breps, meshes, types, names, levels, create, status);
            var set = Add("Set Property", 1200, 230); Wire(create, 1, set, 0);
            SetText(set, 1, "SlopIfc_Authoring.Source");
            set.Params.Input[2].AddSource(TextPanel("Rhino", 1180, 420));
            var apply = Add("Apply Edits", 1400, 230); Wire(create, 0, apply, 0); Wire(set, 0, apply, 1);
            Step("3 · Add data", "Created elements take Set Property like any opened model's.\nApply Edits returns the edited model.", 1160, 60, set, apply);
            var geometry = Add("Geometry", 1640, 200); geometry.Hidden = true; Wire(apply, 0, geometry, 0); SetBoolean(geometry, 6, false);
            var preview = Add("IFC Preview", 1860, 200); Wire(geometry, 0, preview, 0); Wire(geometry, 1, preview, 1);
            var validate = Add("Validate IFC", 1640, 420); Wire(apply, 0, validate, 0);
            var verdict = Panel("Validation", validate.Params.Output[4], 1820, 420, 260, 110);
            var write = Add("Write IFC", 1640, 600); Wire(apply, 0, write, 0); SetText(write, 1, "created-from-rhino.ifc");
            var summary = Panel("Write summary", write.Params.Output[3], 1820, 580, 300, 140);
            Step("4 · Check, then press Write", "Geometry and IFC Preview draw the IFC bodies; Coordinate to origin is off,\nso they sit on your Rhino shapes. Validate IFC checks the schema.\nPress the WRITE bar; the path is relative to the saved definition.", 1600, 40, geometry, preview, validate, verdict, write, summary);
            return document;
        }

        // Workstream 5: parametric BIM from curves, then IDS, clash and schema checks.
        GH_Document BimExample()
        {
            GH_Panel Lines(string text, float x, float y)
            {
                var panel = TextPanel(text, x, y);
                panel.Properties.Multiline = false; // One item per line.
                return panel;
            }
            Param_Curve Curves(string name, float x, float y, params RG.Curve[] curves)
            {
                var parameter = Place(new Param_Curve { NickName = name }, x, y);
                foreach (var curve in curves) parameter.PersistentData.Append(new GH_Curve(curve));
                return parameter;
            }
            RG.PolylineCurve Box(double x0, double y0, double x1, double y1) =>
                new([new(x0, y0, 0), new(x1, y0, 0), new(x1, y1, 0), new(x0, y1, 0), new(x0, y0, 0)]);
            var created = Add("New IFC", 180, 220);
            var storeys = Lines("Ground\nFirst", 20, 290); created.Params.Input[4].AddSource(storeys);
            var elevations = Lines("0\n3.5", 20, 380); created.Params.Input[5].AddSource(elevations);
            Step("1 · Start a model", "New IFC makes project, site, building and storeys in memory.\nElevations are in Rhino document units.", 0, 40, created, storeys, elevations);
            // Internalized curves are plain coordinates in Rhino document units; these are metre values,
            // so the example assumes a metre document (as the test host is).
            var wallLines = Curves("Wall lines", 560, 200, Box(0, 0, 10, 6));
            var walls = Add("Create Walls", 780, 220); Wire(created, 0, walls, 0); walls.Params.Input[1].AddSource(wallLines);
            var kinds = Lines("Door\nWindow", 560, 330);
            var offsets = Lines("2\n2\n2\n2", 560, 420);
            var openings = Add("Place Openings", 1000, 220); Wire(walls, 0, openings, 0); Wire(walls, 1, openings, 1);
            openings.Params.Input[2].AddSource(kinds); openings.Params.Input[3].AddSource(offsets);
            var wallSummary = Panel("Walls", walls.Params.Output[2], 760, 470, 250, 130);
            Step("2 · Walls and openings from curves", "Each straight segment is a wall, 0.2 m thick and 3 m high by default;\ncorners are joined. Place Openings puts one opening per Offset in the\nwall at the same index (the last Kind repeats): a door in the first\nwall, windows in the others. GlobalIds stay stable from solve to solve.", 540, 40, wallLines, walls, kinds, offsets, openings, wallSummary);
            var outline = Curves("Slab outline", 1200, 200, Box(-0.1, -0.1, 10.1, 6.1));
            var hole = Curves("Slab void", 1200, 260, Box(4, 2, 6, 4));
            var slabs = Add("Create Slabs", 1500, 220); Wire(openings, 0, slabs, 0);
            var baseZ = Lines("-0.25", 1200, 330);
            slabs.Params.Input[1].AddSource(outline); slabs.Params.Input[2].AddSource(hole); slabs.Params.Input[5].AddSource(baseZ);
            var room = Curves("Room outline", 1200, 480, Box(0.1, 0.1, 9.9, 5.9));
            var roomName = Lines("101", 1200, 560);
            var longName = Lines("Living", 1200, 650);
            var spaces = Add("Create Spaces", 1500, 480); Wire(slabs, 0, spaces, 0); spaces.Params.Input[1].AddSource(room);
            spaces.Params.Input[5].AddSource(roomName); spaces.Params.Input[6].AddSource(longName);
            Step("3 · Slab and room", "Closed planar outlines become a slab (with its void) and an IfcSpace.\nBase Z is relative to the storey: -0.25 puts the slab under the walls.", 1180, 40, outline, hole, baseZ, slabs, room, roomName, longName, spaces);
            var geometry = Add("Geometry", 2140, 200); geometry.Hidden = true; Wire(spaces, 0, geometry, 0); SetBoolean(geometry, 6, false);
            var preview = Add("IFC Preview", 2380, 200); Wire(geometry, 0, preview, 0); Wire(geometry, 1, preview, 1);
            var ids = Add("IFC IDS Check", 2140, 500); Wire(spaces, 0, ids, 0);
            var requirements = TextPanel(BimExampleIds, 1680, 480);
            requirements.Attributes.Bounds = new RectangleF(1680, 480, 340, 400);
            ids.Params.Input[1].AddSource(requirements);
            var specs = Panel("IDS specifications", ids.Params.Output[1], 2380, 500, 320, 110);
            var clash = Add("IFC Clash Check", 2140, 720); Wire(spaces, 0, clash, 0);
            var clashes = Panel("Clashes", clash.Params.Output[6], 2380, 700, 320, 130);
            var validate = Add("Validate IFC", 2140, 960); Wire(spaces, 0, validate, 0);
            var verdict = Panel("Validation", validate.Params.Output[4], 2380, 940, 280, 110);
            Step("4 · Check the model", "IDS Check reads inline IDS 1.0 XML (this panel) or an .ids file path.\nClash Check tests every element against every other; doors and windows\nin their own walls are ignored (menu: Ignore hosted).\nValidate IFC checks the schema.", 1700, 40, geometry, preview, ids, requirements, specs, clash, clashes, validate, verdict);
            return document;
        }

        // E5 examples (section 5): edits as data, one Apply, one explicit Write.
        GH_Document EditExample()
        {
            GH_Panel Lines(string text, float x, float y, int height = 80)
            {
                var panel = TextPanel(text, x, y);
                panel.Properties.Multiline = false; // One item per line, as a CSV column.
                panel.Attributes.Bounds = new RectangleF(x, y, 210, height);
                return panel;
            }
            var apply = Add("Apply Edits", 1150, 230); Wire(open, 0, apply, 0);
            var report = Panel("Report (one line per edit)", apply.Params.Output[2], 1060, 430, 300, 140);
            var write = Add("Write IFC", 1530, 240); Wire(apply, 0, write, 0);
            var summary = Panel("Write summary", write.Params.Output[3], 1440, 430, 320, 160);
            if (mode == 6)
            {
                var ids = Lines("1wallmissing0000000000\n1GW0000000000000000000", 390, 250);
                var ratings = Lines("30min\n120min", 390, 370);
                var find = Add("Find Element", 640, 230); Wire(open, 0, find, 0); find.Params.Input[1].AddSource(ids);
                Step("2 · Paste the CSV columns", "One GlobalId per line, one rating per line, same order.\nFind Element returns a null for a row that matches nothing;\nSet Property skips and counts it.\nThese GlobalIds are the bundled sample's: the Yak misc/planar-opening.ifc\nis this repository's demo.ifc.txt. For your file, paste your own.", 370, 80, ids, ratings, find);
                var set = Add("Set Property", 880, 230); Wire(find, 0, set, 0); SetText(set, 1, "Pset_WallCommon.FireRating"); set.Params.Input[2].AddSource(ratings);
                set.GetType().GetField("fill", BindingFlags.Instance | BindingFlags.NonPublic)!.SetValue(set, true);
                Wire(set, 0, apply, 1);
                Step("3 · Fill only where missing", "Menu: Only fill where missing (on).\nA wall that has a rating keeps it: skipped: has value.\nThe values are fixed, so this can also overwrite the source.", 860, 60, set, apply, report);
                SetText(write, 1, "fire-rated.ifc");
            }
            else if (mode == 7)
            {
                var selection = Add("Select Elements", 510, 230); Wire(open, 0, selection, 0); SetText(selection, 1, "IfcBuildingStorey");
                var info = Add("Element Info", 700, 230); Wire(selection, 0, info, 0);
                var replace = Add("Replace Text", 880, 330); Wire(info, 0, replace, 0);
                var find = TextPanel("Level", 700, 430); replace.Params.Input[1].AddSource(find);
                var with = TextPanel("Storey", 700, 520); replace.Params.Input[2].AddSource(with);
                Step("2 · New names from current names", "Select the storeys, read each Name,\nreplace Level with Storey.\nDerived names: write to a new path, not the source.", 390, 60, selection, info, replace, find, with);
                var set = Add("Set Attribute", 960, 120); Wire(selection, 0, set, 0); SetText(set, 1, "Name"); Wire(replace, 0, set, 2);
                Wire(set, 0, apply, 1);
                Step("3 · Rename and apply", "Set Attribute Name on each storey.\nApply Edits returns a new read-only model.", 940, -40, set, apply, report);
                SetText(write, 1, "renamed.ifc");
            }
            else
            {
                var selection = Add("Select Elements", 510, 230); Wire(open, 0, selection, 0); SetText(selection, 1, "Walls");
                var filter = Add("Filter Elements", 690, 230); Wire(selection, 0, filter, 0);
                SetText(filter, 1, "Pset_WallCommon.IsExternal"); SetText(filter, 2, "missing");
                var keys = Lines("Pset_WallCommon.IsExternal\nPset_WallCommon.LoadBearing", 640, 420, 70);
                var external = Place(new GH_BooleanToggle { NickName = "IsExternal", Value = false }, 640, 520);
                var bearing = Place(new GH_BooleanToggle { NickName = "LoadBearing", Value = true }, 640, 570);
                Step("2 · Find the walls missing the set's keys", "Filter: Pset_WallCommon.IsExternal is missing.\nKeys and values are grafted: one branch per key,\nthe matched walls broadcast to both.", 390, 60, selection, filter, keys, external, bearing);
                var set = Add("Set Property", 900, 230); Wire(filter, 0, set, 0);
                set.Params.Input[1].AddSource(keys); set.Params.Input[1].DataMapping = GH_DataMapping.Graft;
                set.Params.Input[2].AddSource(external); set.Params.Input[2].AddSource(bearing); set.Params.Input[2].DataMapping = GH_DataMapping.Graft;
                Wire(set, 0, apply, 1);
                var check = Add("Select Elements", 1150, 650); Wire(apply, 0, check, 0); SetText(check, 1, "Walls");
                var again = Add("Filter Elements", 1340, 650); Wire(check, 0, again, 0);
                SetText(again, 1, "Pset_WallCommon.IsExternal"); SetText(again, 2, "missing");
                var empty = Panel("Still missing (must be empty)", again.Params.Output[0], 1520, 650, 230, 90);
                Step("3 · Fix, then check the edited model", "Set Property creates the missing properties.\nSelect and Filter again on Apply's Model:\nthe check before the write must be empty.", 880, 40, set, apply, report, check, again, empty);
                SetText(write, 1, "qa-fixed.ifc");
            }
            Step("4 · Press Write", "Nothing writes on open, recompute, undo or a toggle.\nPress the WRITE bar on the component.\nPath is relative to the saved definition.\nStale: the model changed since the last write.", 1420, 60, write, summary);
            return document;
        }
    }

    // Helpers shared with the example definitions and their screenshots.
    private static bool LocalBoolean(GH_Component component, int input) =>
        ((Param_Boolean)component.Params.Input[input]).PersistentData.AllData(true).Cast<GH_Boolean>().Single().Value;
    private static ToolStripDropDownMenu GeometryMenu(GH_Component component)
    {
        var menu = new ToolStripDropDownMenu();
        component.GetType().GetMethod("AppendAdditionalComponentMenuItems", BindingFlags.NonPublic | BindingFlags.Instance)!.Invoke(component, [menu]);
        return menu;
    }
    private static ToolStripMenuItem FindMenuItem(ToolStripDropDown menu, string text)
    {
        foreach (var item in menu.Items.OfType<ToolStripMenuItem>())
        {
            if (item.Text == text) return item;
            foreach (var child in item.DropDownItems.OfType<ToolStripMenuItem>())
                if (child.Text == text) return child;
        }
        throw new InvalidOperationException("Menu item not found: " + text);
    }

    private static string ScreenshotScene => Environment.GetEnvironmentVariable("SLOPIFC_E6_SCENE") ?? "review";

    // The test host has no Grasshopper canvas, so screenshots draw the preview through their own conduit.
    // One capture with a transparent background is laid over a light and a dark background (a second
    // capture after changing Rhino's background faults the host).
    private sealed class CaptureConduit(IfcPreviewComponent preview) : Rhino.Display.DisplayConduit
    {
        protected override void CalculateBoundingBox(Rhino.Display.CalculateBoundingBoxEventArgs e) => e.IncludeBoundingBox(preview.ClippingBox);
        protected override void PostDrawObjects(Rhino.Display.DrawEventArgs e) => preview.DrawCapture(e.Display);
        protected override void DrawForeground(Rhino.Display.DrawEventArgs e) => preview.DrawCaptureLegend(e.Display, e.Viewport.Size);
    }

    /// <summary>Color by → Change on a light and a dark viewport background (E6 screenshot review), framed on
    /// the elements that differ.</summary>
    internal static void CaptureChange(IfcPreviewComponent preview, string folder, string name)
    {
        var document = Rhino.RhinoDoc.ActiveDoc;
        var view = document?.Views.ActiveView ?? document?.Views.GetViewList(true, false).FirstOrDefault();
        if (view is null) { Skipped.Add("E6 Change screenshots (no Rhino view in this host)"); return; }
        Directory.CreateDirectory(folder);
        var viewport = view.ActiveViewport;
        viewport.ChangeToPerspectiveProjection(true, 35);
        if (Rhino.Display.DisplayModeDescription.FindByName("Shaded") is { } shaded) viewport.DisplayMode = shaded;
        var box = Rhino.Geometry.BoundingBox.Empty;
        foreach (var item in (System.Collections.IList)typeof(IfcPreviewComponent).GetField("items", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(preview)!)
            if (item.GetType().GetProperty("Style")!.GetValue(item) is not PreviewSwatch.Ghost)
                box.Union(((Rhino.Geometry.Mesh)item.GetType().GetProperty("Mesh")!.GetValue(item)!).GetBoundingBox(false));
        if (!box.IsValid) box = preview.ClippingBox;
        box.Inflate(box.Diagonal.Length * 0.25);
        var center = box.Center;
        viewport.SetCameraLocations(center, center + new Rhino.Geometry.Vector3d(0.9, -1.3, 0.9) * box.Diagonal.Length);
        viewport.ZoomBoundingBox(box);
        var conduit = new CaptureConduit(preview) { Enabled = true };
        try
        {
            view.Redraw();
            var capture = new Rhino.Display.ViewCapture
            {
                Width = 1600, Height = 1000, ScaleScreenItems = false, DrawAxes = false, DrawGrid = false, DrawGridAxes = false, TransparentBackground = true,
            };
            using var layer = capture.CaptureToBitmap(view);
            Check(layer is not null, "(E6) the Change preview captures from a Rhino view");
            foreach (var (background, suffix) in new[] { (System.Drawing.Color.FromArgb(190, 190, 190), "light"), (System.Drawing.Color.FromArgb(32, 32, 32), "dark") })
            {
                using var bitmap = new System.Drawing.Bitmap(layer!.Width, layer.Height);
                using (var graphics = System.Drawing.Graphics.FromImage(bitmap))
                {
                    graphics.Clear(background);
                    graphics.DrawImage(layer, 0, 0, layer.Width, layer.Height);
                }
                bitmap.Save(Path.Combine(folder, $"{name}-{suffix}.png"));
            }
            Console.WriteLine($"E6 screenshots: {name}-light.png and {name}-dark.png in {folder}");
        }
        finally { conduit.Enabled = false; }
    }

}
