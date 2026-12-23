using System.Diagnostics;
using System.Reflection;
using Grasshopper;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Parameters;
using Grasshopper.Kernel.Types;
using Rhino.Runtime.InProcess;

internal static partial class HostChecks
{
    private static int checks;
    // Cases a host could not run (no 8.3 names, no free drive letter); the summary line lists them.
    private static readonly List<string> Skipped = [];

    public static void Run(RhinoHostExit host)
    {
        // A hidden native window gives InvokeOnUiThread a real UI handle.
        var core = new RhinoCore(RhinoHostExit.StartupArguments, WindowStyle.Hidden);
        host.OnTeardown(CleanUpDocuments);
        host.DisposeRhinoOnExit(core);
        host.Summary = RunChecks(core);
    }

    private static string? RunChecks(RhinoCore core)
    {
        if (Rhino.RhinoDoc.ActiveDoc is { } testDocument)
        {
            testDocument.AdjustModelUnitSystem(Rhino.UnitSystem.Meters, false);
            testDocument.ModelAbsoluteTolerance = 0.001;
            testDocument.Modified = false; // Avoid a save prompt when the isolated host shuts down.
        }
        Console.WriteLine("Rhino core started.");
        // Keep this process independent of installed add-ons, including older
        // releases of the assembly under test. No user library/settings change.
        var flags = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance;
        var server = new GH_ComponentServer();
        typeof(Instances).GetField("m_comServer", BindingFlags.NonPublic | BindingFlags.Static)!.SetValue(null, server);
        var parse = typeof(GH_ComponentServer).GetMethods(flags).Single(method => method.Name == "ParseGHA" && method.GetParameters().Length == 3);
        var diskLoading = Enum.ToObject(parse.GetParameters()[2].ParameterType, 2);
        parse.Invoke(server, [typeof(GH_Component).Assembly, typeof(GH_Component).Assembly.Location, diskLoading]);
        var host = Rhino.RhinoApp.GetPlugInObject("Grasshopper") as Grasshopper.Plugin.GH_RhinoScriptInterface
            ?? throw new InvalidOperationException("Rhino could not load Grasshopper.");
        host.RunHeadless();
        Console.WriteLine("Grasshopper started headlessly.");
        var pluginPath = Path.Combine(Program.PluginDirectory, "SlopIfc.Grasshopper.gha");
        // Exercise GH's assembly parsing/discovery without its interactive load-protection dialog.
        // The package is built locally by the release script and is trusted by this test.
        var load = typeof(GH_ComponentServer).GetMethod("LoadPluginAssembly", flags)!;
        object[] loadArguments = [pluginPath, false];
        var plugin = (Assembly)load.Invoke(Instances.ComponentServer, loadArguments)!;
        Check(plugin.GetReferencedAssemblies().Single(name => name.Name == "Grasshopper").Version <= typeof(GH_Component).Assembly.GetName().Version, "plugin references a compatible GH SDK");
        Check(parse.Invoke(Instances.ComponentServer, [plugin, pluginPath, diskLoading]) is not null, "GH discovers plugin component proxies");
        var componentTypes = plugin.GetTypes().Where(type => !type.IsAbstract && typeof(GH_Component).IsAssignableFrom(type)).ToArray();
        Check(componentTypes.Length >= 5, "core IFC components load");
        var components = componentTypes.Select(type => (GH_Component)Activator.CreateInstance(type)!).ToArray();
        Check(components.Select(component => component.ComponentGuid).Distinct().Count() == components.Length,
            "component IDs are unique");
        foreach (var component in components) component.CreateAttributes();
        RunDefinition(core, components.Where(component => !component.Obsolete &&
            component.Name is "Open IFC" or "Select Elements" or "Element Info" or "Attributes" or "Geometry").ToArray());
        RunEditChecks(core);
        RunAuthoringChecks(core);
        RunWorkflowAndBimChecks(core);
        RunExampleChecks(core, componentTypes);
        return $"Passed {checks} Grasshopper host checks in Rhino {Rhino.RhinoApp.Version}." +
            (Skipped.Count == 0 ? "" : " Skipped: " + string.Join("; ", Skipped) + ".");
    }

    private static void CleanUpDocuments()
    {
        // Menu/undo and bake checks deliberately modify disposable test documents.
        // Suppress shutdown save UI, including on a failing assertion.
        if (Instances.ActiveCanvas is not null) Instances.ActiveCanvas.Document = null;
        foreach (var document in Instances.DocumentServer.ToArray())
        {
            document.IsModified = false;
            Instances.DocumentServer.RemoveDocument(document);
        }
        if (Rhino.RhinoDoc.ActiveDoc is { } active) active.Modified = false;
    }

    private static void RunDefinition(RhinoCore core, GH_Component[] components)
    {
        var open = components.Single(component => component.Name == "Open IFC");
        var query = components.Single(component => component.Name == "Select Elements");
        var info = components.Single(component => component.Name == "Element Info");
        var attribute = components.Single(component => component.Name == "Attributes");
        var geometry = components.Single(component => component.Name == "Geometry");
        using var document = new GH_Document { Enabled = true };
        Instances.DocumentServer.AddDocument(document);
        if (Instances.ActiveCanvas is not null) Instances.ActiveCanvas.Document = document;
        try
        {
            foreach (var component in components) document.AddObject(component, false);
            SetText(query, 1, "IfcWall");
            SetText(open, 0, Path.Combine(AppContext.BaseDirectory, "fixture.ifc"));
            query.Params.Input[0].AddSource(open.Params.Output[0]);
            info.Params.Input[0].AddSource(query.Params.Output[0]);
            attribute.Params.Input[0].AddSource(query.Params.Output[0]);
            geometry.Params.Input[0].AddSource(open.Params.Output[0]);
            geometry.Params.Input[1].AddSource(query.Params.Output[0]);
            document.NewSolution(false);
            Console.WriteLine("First definition solution started.");
            WaitFor(core, () => geometry.Params.Output[1].VolatileDataCount > 0 && info.Params.Output[0].VolatileDataCount > 0 &&
                attribute.Params.Output[0].VolatileDataCount > 0, document, "wall definition");
            Check(Text(open, 1).Single().Contains("Schema: IFC4"), "Open IFC summary includes the schema");
            Check(info.Params.Output[3].VolatileData.AllData(true).Single().ToString() == "20" && info.Params.Output[2].VolatileData.AllData(true).Single().ToString() == "GW" && info.Params.Output[1].VolatileData.AllData(true).Single().ToString()!.Equals("IfcWall", StringComparison.OrdinalIgnoreCase), "entity identity");
            Check(attribute.Params.Output[0].VolatileData.AllData(true).Single().ToString() == "Wall", "named attribute");
            Check(Text(attribute, 1).Single() == "String", "attribute kind");
            var mesh = geometry.Params.Output[1].VolatileData.AllData(true).Cast<GH_Mesh>().Single().Value;
            Check(mesh.IsValid && mesh.Faces.Count > 0 && mesh.Vertices.Count > 0, "wall mesh is valid");
            var bounds = mesh.GetBoundingBox(true);
            Check(Math.Abs(bounds.Max.X - bounds.Min.X - 4) < 1e-5 && Math.Abs(bounds.Max.Z - bounds.Min.Z - 3) < 1e-5, "geometry uses metre coordinates in the configured host");
            foreach (var index in new[] { 0, 2, 3 })
                Check(geometry.Params.Output[index].VolatileDataCount == geometry.Params.Output[1].VolatileDataCount, "geometry outputs align");
            Check(ElementIds(geometry).Single() == "20", "geometry IDs");
            foreach (var name in new[] { "SlopIfc", "SlopIfc.Rhino" })
            {
                var assembly = AppDomain.CurrentDomain.GetAssemblies().Single(assembly => assembly.GetName().Name == name);
                Check(Path.GetFullPath(Path.GetDirectoryName(assembly.Location)!) == Path.GetFullPath(Program.PluginDirectory.TrimEnd(Path.DirectorySeparatorChar)),
                    name + " loads beside the tested plugin");
            }
            using (var process = Process.GetCurrentProcess())
            {
                var native = process.Modules.Cast<ProcessModule>().Single(module => module.ModuleName.Equals("slopifc_native.dll", StringComparison.OrdinalIgnoreCase));
                Check(Path.GetFullPath(native.FileName) == Path.GetFullPath(Path.Combine(Program.PluginDirectory, "runtimes/win-x64/native/slopifc_native.dll")),
                    "native library loads from the tested plugin runtime folder");
            }
            CheckPersistence(core, document, open);
        }
        finally { Instances.DocumentServer.RemoveDocument(document); }
    }

    private static void CheckPersistence(RhinoCore core, GH_Document document, GH_Component open)
    {
        var path = Path.Combine(Path.GetTempPath(), "slopifc-gh-definition-" + Guid.NewGuid().ToString("N") + ".ghx");
        try
        {
            var io = new GH_DocumentIO { Document = document };
            Check(io.SaveQuiet(path), "definition saves as GHX");
            using var loaded = ReadDefinition(path);
            Check(true, "saved definition loads with plugin proxies");
            loaded.Enabled = true;
            Instances.DocumentServer.AddDocument(loaded);
            try
            {
                var loadedComponents = loaded.Objects.OfType<GH_Component>().ToArray();
                Check(loadedComponents.Length == 5, "all saved components are restored");
                var loadedOpen = loadedComponents.Single(component => component.Name == "Open IFC");
                var loadedGeometry = loadedComponents.Single(component => component.Name == "Geometry");
                Check(((Param_String)loadedOpen.Params.Input[0]).PersistentData.AllData(true).Cast<GH_String>().Single().Value ==
                    Path.Combine(AppContext.BaseDirectory, "fixture.ifc"), "file path persists");
                Check(loadedGeometry.Params.Input[0].SourceCount == 1 && loadedGeometry.Params.Input[1].SourceCount == 1,
                    "model and entity wires persist");
                loaded.NewSolution(false);
                WaitFor(core, () => loadedGeometry.Params.Output[1].VolatileDataCount > 0, loaded, "restored definition");
                Check(ElementIds(loadedGeometry).Single() == "20", "restored definition recomputes geometry");
                Check(ReferenceEquals(Session(open.Params.Output[0].VolatileData.AllData(true).Single()),
                    Session(loadedOpen.Params.Output[0].VolatileData.AllData(true).Single())), "restored definition shares the model of the file that is open");
            }
            finally { Instances.DocumentServer.RemoveDocument(loaded); }

            if (Program.ExamplePath is { } example)
            {
                Directory.CreateDirectory(Path.GetDirectoryName(example)!);
                void AddPanel(string nickname, GH_Component source, int output, float x, float y)
                {
                    var panel = new Grasshopper.Kernel.Special.GH_Panel { NickName = nickname };
                    panel.CreateAttributes();
                    panel.Attributes.Pivot = new System.Drawing.PointF(x, y);
                    panel.AddSource(source.Params.Output[output]);
                    document.AddObject(panel, false);
                }
                var modelInfo = (GH_Component)Instances.ComponentServer.ObjectProxies.Single(proxy => proxy.Desc.Name == "Model Info").CreateInstance();
                modelInfo.CreateAttributes();
                modelInfo.Params.Input[0].AddSource(open.Params.Output[0]);
                document.AddObject(modelInfo, false);
                AddPanel("Available IFC types", modelInfo, 4, 350, 440);
                AddPanel("Type counts", modelInfo, 5, 350, 650);
                AddPanel("Geometry summary", document.Objects.OfType<GH_Component>().Single(component => component.Name == "Geometry"), 5, 920, 460);
                foreach (var component in document.Objects.OfType<GH_Component>())
                    component.Attributes.Pivot = component.Name switch
                    {
                        "Open IFC" => new System.Drawing.PointF(120, 180),
                        "Model Info" => new System.Drawing.PointF(120, 440),
                        "Select Elements" => new System.Drawing.PointF(360, 100),
                        "Element Info" => new System.Drawing.PointF(620, 80),
                        "Attributes" => new System.Drawing.PointF(620, 260),
                        _ => new System.Drawing.PointF(620, 460),
                    };
                var attributes = document.Objects.OfType<GH_Component>().Single(component => component.Name == "Attributes");
                SetText(attributes, 1, "Name");
                SetText(open, 0, string.Empty);
                Check(io.SaveQuiet(example), "portable example saves with an empty user-supplied path");
                SetText(open, 0, Path.Combine(AppContext.BaseDirectory, "fixture.ifc"));
            }
        }
        finally { TempFileCleanup.Delete(path); }
    }

    private static GH_Document ReadDefinition(string path)
    {
        var archive = new GH_IO.Serialization.GH_Archive();
        if (!archive.ReadFromFile(path)) throw new InvalidOperationException("Could not read GH archive: " + path);
        var document = new GH_Document();
        try
        {
            if (!archive.ExtractObject(document, "Definition"))
                throw new InvalidOperationException("Could not deserialize GH definition: " + string.Join("; ", archive.Messages));
            return document;
        }
        catch { document.Dispose(); throw; }
    }

    private static object? Session(IGH_Goo model) => model.GetType().GetProperty("Value")!.GetValue(model);
    private static string[] ElementIds(GH_Component component) => component.Params.Output[0].VolatileData.AllData(true)
        .Where(g => g is not null).Select(g => g.GetType().GetProperty("Value")!.GetValue(g)!)
        .Select(e => e.GetType().GetProperty("ExpressId")!.GetValue(e)!.ToString()!).ToArray();
    private static string[] Text(GH_Component component, int output) => component.Params.Output[output].VolatileData.AllData(true).Cast<GH_String>().Select(value => value.Value).ToArray();
    private static void SetText(GH_Component component, int input, string value) => Set(component, input, new GH_String(value));
    private static void SetBoolean(GH_Component component, int input, bool value) => Set(component, input, new GH_Boolean(value));

    /// Replaces an input's persistent data; TGoo is the parameter's goo type (IGH_Goo for generic inputs).
    private static void Set<TGoo>(GH_Component component, int input, params TGoo[] values) where TGoo : class, IGH_Goo
    {
        var parameter = (GH_PersistentParam<TGoo>)component.Params.Input[input];
        parameter.PersistentData.Clear();
        foreach (var value in values) parameter.PersistentData.Append(value);
        parameter.ExpireSolution(false);
    }
    private static GH_Number[] GooNumbers(params double[] values) => [.. values.Select(value => new GH_Number(value))];
    private static GH_String[] GooStrings(params string[] values) => [.. values.Select(value => new GH_String(value))];
    private static GH_Curve[] GooCurves(params Rhino.Geometry.Curve[] values) => [.. values.Select(value => new GH_Curve(value))];

    /// An output's items as T: goo of T unwrapped (GH_Number to double), other goo matched by type.
    private static T[] Out<T>(GH_Component component, int output) => component.Params.Output[output].VolatileData.AllData(true)
        .Select(goo => goo is GH_Goo<T> wrapped ? (object?)wrapped.Value : goo).OfType<T>().ToArray();

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
        checks++;
    }

    private static void WaitFor(RhinoCore core, Func<bool> done, GH_Document document, string operation)
    {
        var timer = Stopwatch.StartNew();
        while (!done())
        {
            core.DoEvents();
            System.Windows.Forms.Application.DoEvents();
            // RunHeadless has no editor handle for GH's timer to BeginInvoke on.
            // Deliver pending solutions on this STA host thread instead.
            if (document.ScheduleDelay >= 0 && document.SolutionState != GH_ProcessStep.Process)
                document.NewSolution(false);
            if (timer.Elapsed > TimeSpan.FromSeconds(45))
            {
                var errors = document.Objects.OfType<GH_Component>()
                    .SelectMany(component => component.RuntimeMessages(GH_RuntimeMessageLevel.Error)
                        .Select(message => component.Name + ": " + message));
                throw new TimeoutException($"Timed out waiting for {operation}. {string.Join("; ", errors)}");
            }
            Thread.Sleep(10);
        }
    }
}
