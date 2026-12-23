using System.Runtime.CompilerServices;
using System.Runtime.Loader;
using Rhino.Geometry;
using SlopIfc;
using SlopIfc.Rhino;

// Smoke paths for the Rhino conversion layer: a real IFC snapshot is decoded
// managed-only, and inside Rhino it becomes a Rhino mesh in document units.
RhinoHostExit.Run(host => Bootstrap.Run(args, host));

static class Bootstrap
{
    public static void Run(string[] args, RhinoHostExit host)
    {
        if (args.Length == 1 && args[0] == "--managed") { host.Summary = Tests.Run(false); return; }
        if (args.Length != 2 || args[0] != "--rhino-system")
            throw new ArgumentException("Usage: --managed | --rhino-system <Rhino System folder>");
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException("The installed Rhino native test runner currently supports Windows.");
        var system = Path.GetFullPath(args[1]);
        Environment.SetEnvironmentVariable("PATH", system + Path.PathSeparator + Environment.GetEnvironmentVariable("PATH"));
        AssemblyLoadContext.Default.Resolving += (_, name) =>
        {
            var file = Path.Combine(system, name.Name + ".dll");
            return File.Exists(file) ? AssemblyLoadContext.Default.LoadFromAssemblyPath(file) : null;
        };
        AssemblyLoadContext.Default.LoadFromAssemblyPath(Path.Combine(system, "RhinoCommon.dll"));
        RunInRhino(host);
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void RunInRhino(RhinoHostExit host)
    {
        var core = new Rhino.Runtime.InProcess.RhinoCore(RhinoHostExit.StartupArguments, Rhino.Runtime.InProcess.WindowStyle.NoWindow);
        host.DisposeRhinoOnExit(core);
        host.Summary = Tests.Run(true);
    }
}

static class Tests
{
    private static int checks;
    private static void Check(bool value, string message) { if (!value) throw new Exception(message); checks++; }

    [MethodImpl(MethodImplOptions.NoInlining)]
    public static string Run(bool native)
    {
        GeometrySnapshot snapshot;
        using (var model = IfcModel.Open(Path.Combine(AppContext.BaseDirectory, "fixture.ifc")))
        using (var prepared = model.PrepareGeometry())
            snapshot = prepared.CopySnapshot();
        var data = SnapshotDecoder.ReadGeometry(snapshot, 0);
        Check(data.Vertices.Length > 0 && data.Indices.Length % 3 == 0, "decoded wall geometry");
        Check(SnapshotDecoder.WorldMatrix(snapshot, 1000).Length == 16, "world matrix");
        if (native) RunInRhino(snapshot);
        return $"Passed {checks} Rhino conversion checks ({(native ? "including native meshes" : "managed only")}).";
    }

    private static void RunInRhino(GeometrySnapshot snapshot)
    {
        var result = RhinoGeometryConverter.Convert(snapshot, 1000);
        try
        {
            var entity = result.Entities.Single();
            Check(entity.ExpressId == 20 && entity.Meshes.Count == 1, "wall converts to one mesh");
            var mesh = entity.Meshes[0];
            var size = mesh.GetBoundingBox(true).Diagonal;
            Check(Math.Abs(size.X - 4000) < 0.01 && Math.Abs(size.Y - 200) < 0.01 && Math.Abs(size.Z - 3000) < 0.01, "mesh in millimetres");
            Check(mesh.IsValid && mesh.Vertices.UseDoublePrecisionVertices, "valid double-precision mesh");
            Check(mesh.IsClosed && mesh.Normals.All(n => Math.Max(Math.Abs(n.X), Math.Max(Math.Abs(n.Y), Math.Abs(n.Z))) > 0.9999f),
                "the flat sides of a wall are shaded flat");
        }
        finally { foreach (var entity in result.Entities) foreach (var mesh in entity.Meshes) mesh.Dispose(); }
    }
}
