using Grasshopper.Kernel;
using Grasshopper.Kernel.Parameters;
using Grasshopper.Kernel.Types;
using Rhino;
using Rhino.Geometry;
using Rhino.Runtime.InProcess;
using SlopIfc.Grasshopper.Components;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

// Authoring in a real Rhino host: New IFC, Add Storeys, Create Elements and Replace Geometry, each giving
// a new immutable model every other component reads like an opened file. create-from-rhino.ghx covers
// the plain Create Elements → Set Property → Validate → Write path.
internal static partial class HostChecks
{
    private static void RunAuthoringChecks(RhinoCore core) => WithRhinoFolder("slopifc-gh-author-", folder =>
    {
        CheckNewAndStoreys(core, folder);
        CheckCreateElements(core, folder);
        CheckReplaceGeometry(core, folder);
    });

    /// Runs <paramref name="body"/> with a temporary folder and a metre Rhino document, since elevations
    /// and geometry are in document units.
    private static void WithRhinoFolder(string prefix, Action<string> body)
    {
        var created = RhinoDoc.ActiveDoc is null;
        var rhino = RhinoDoc.ActiveDoc ?? RhinoDoc.CreateHeadless(null);
        if (created) RhinoDoc.ActiveDoc = rhino;
        var units = rhino.ModelUnitSystem;
        rhino.ModelUnitSystem = UnitSystem.Meters;
        var folder = Path.Combine(Path.GetTempPath(), prefix + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(folder);
        try { body(folder); }
        finally
        {
            rhino.ModelUnitSystem = units;
            if (created) { RhinoDoc.ActiveDoc = null; rhino.Dispose(); }
            try { Directory.Delete(folder, true); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                Console.Error.WriteLine($"Warning. Could not delete temporary folder '{folder}'. {error.Message}");
            }
        }
    }

    /// Runs <paramref name="body"/> in a millimetre Rhino document, then returns to metres.
    private static void InMillimetres(Action body)
    {
        RhinoDoc.ActiveDoc!.ModelUnitSystem = UnitSystem.Millimeters;
        try { body(); }
        finally { RhinoDoc.ActiveDoc!.ModelUnitSystem = UnitSystem.Meters; }
    }

    /// The demo with Level 2 (elevation 3) placed at (10, 5, 3) and rotated 90° about Z.
    private static string RotatedDemo(string folder)
    {
        var path = Path.Combine(folder, "rotated-storey.ifc");
        var text = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "demo.ifc.txt"));
        const string storey = "#111=IFCBUILDINGSTOREY('1level2000000000000000',$,'Level 2',$,$,$,$,$,.ELEMENT.,3.);";
        Check(text.Contains(storey), "rotated: the demo's Level 2 line is as expected");
        File.WriteAllText(path, text.Replace(storey, "#111=IFCBUILDINGSTOREY('1level2000000000000000',$,'Level 2',$,$,#9005,$,$,.ELEMENT.,3.);")
            .Replace("DATA;", "DATA;\n#9001=IFCCARTESIANPOINT((10.,5.,3.));\n#9002=IFCDIRECTION((0.,0.,1.));\n#9003=IFCDIRECTION((0.,1.,0.));\n" +
                "#9004=IFCAXIS2PLACEMENT3D(#9001,#9002,#9003);\n#9005=IFCLOCALPLACEMENT($,#9004);"));
        return path;
    }

    private static readonly BoundingBox WallBox = new(new Point3d(0, 0, 0), new Point3d(4, 0.2, 3));
    private static readonly BoundingBox MeshBox = new(new Point3d(8, -1, 0.5), new Point3d(9, 1, 1.5));

    private static double Elevation(ModelSession model, string globalId) =>
        model.Read((reader, _) => reader.FindByGuid(globalId) is { } storey ? storey.GetAttribute(9).Real : double.NaN, CancellationToken.None);

    private static int Count(ModelSession model, string type) => model.Read((reader, _) => reader.QueryType(type).Count, CancellationToken.None);

    private static bool Near(BoundingBox a, BoundingBox b, double tolerance = 1e-4) =>
        a.Min.DistanceTo(b.Min) < tolerance && a.Max.DistanceTo(b.Max) < tolerance;

    private static BoundingBox Moved(BoundingBox box, Vector3d offset) => new(box.Min + offset, box.Max + offset);

    /// A Geometry component drawing a component's Model (output 0) and elements (output 1), without materials.
    private static GH_Component Drawn(GH_Document document, GH_Component source)
    {
        var geometry = Add(document, new GeometryComponent());
        Wire(source, 0, geometry, 0);
        Wire(source, 1, geometry, 1);
        SetBoolean(geometry, 6, false);
        return geometry;
    }

    /// The union of an element's meshes on a Geometry component's outputs (document units).
    private static BoundingBox GeometryBox(GH_Component geometry, ElementGoo element)
    {
        var meshes = geometry.Params.Output[1].VolatileData.AllData(true).Cast<GH_Mesh>().Select(m => m.Value).ToArray();
        var ids = ElementIds(geometry);
        var box = BoundingBox.Empty;
        for (var i = 0; i < ids.Length; i++)
            if (ids[i] == element.Value.ExpressId.ToString()) box.Union(meshes[i].GetBoundingBox(true));
        return box;
    }

    /// Gives <paramref name="to"/> the seed <paramref name="from"/> saves, as reopening that definition would.
    private static void ShareSeed(GH_Component from, GH_Component to)
    {
        var chunk = new GH_IO.Serialization.GH_LooseChunk("component");
        to.Write(chunk);
        chunk.RemoveItem("Seed");
        chunk.SetString("Seed", ((AuthoringComponent)from).SeedHex);
        to.Read(chunk);
    }

    /// New IFC in every schema (storey elevations, millimetre units, seeded bytes); Add Storeys on a
    /// created and an opened model; Write IFC reopens.
    private static void CheckNewAndStoreys(RhinoCore core, string folder)
    {
        var source = CopyDemo(folder, "storeys-source.ifc");
        var output = Path.Combine(folder, "storeys-out.ifc");
        WithDocument(document =>
        {
            var schemas = new[] { "IFC4", "IFC2X3", "IFC4X3" };
            var towers = schemas.Select(schema =>
            {
                var component = Add(document, new NewIfcComponent());
                SetText(component, 0, schema);
                Set(component, 4, GooStrings("Ground", "First", "Roof"));
                Set(component, 5, GooNumbers(-1.5, 3.5, 7));
                return component;
            }).ToArray();
            var millimetres = (NewIfcComponent)Add(document, new NewIfcComponent());
            millimetres.Millimetres = true;
            Set(millimetres, 4, GooStrings("Level 1", "Level 2"));
            Set(millimetres, 5, GooNumbers(0, 3.5));
            var plain = Add(document, new NewIfcComponent());
            var twin = Add(document, new NewIfcComponent());
            ShareSeed(plain, twin);
            var other = Add(document, new NewIfcComponent());
            var open = Add(document, new OpenIfcComponent());
            SetText(open, 0, source);
            var onCreated = Add(document, new AddStoreysComponent());
            Wire(plain, 0, onCreated, 0);
            Set(onCreated, 1, GooStrings("Level 2", "Level 3"));
            Set(onCreated, 2, GooNumbers(3, 6));
            var onOpened = Add(document, new AddStoreysComponent());
            Wire(open, 0, onOpened, 0);
            Set(onOpened, 1, GooStrings("Mezzanine"));
            Set(onOpened, 2, GooNumbers(1.25));
            var write = (WriteIfcComponent)Add(document, new WriteIfcComponent());
            Wire(onCreated, 0, write, 0);
            SetText(write, 1, output);
            var all = towers.Concat([millimetres, plain, twin, other, onCreated, onOpened]).ToArray();
            document.NewSolution(false);
            WaitFor(core, () => all.All(c => c.Params.Output[0].VolatileDataCount == 1) && Idle(document), document, "new: solve");
            Check(NoErrors(document), "new: New IFC and Add Storeys solve: " + Errors(document));
            for (var i = 0; i < schemas.Length; i++)
            {
                var model = Model(towers[i]);
                var storeys = Out<ElementGoo>(towers[i], 1);
                Check(model.Schema.StartsWith(schemas[i], StringComparison.OrdinalIgnoreCase) && model.IsVirtual &&
                    storeys.Select(s => s.Value.Name).SequenceEqual(["Ground", "First", "Roof"]) &&
                    storeys.Select(s => Elevation(model, s.Value.GlobalId!)).SequenceEqual([-1.5, 3.5, 7]) &&
                    (schemas[i] != "IFC2X3" || Count(model, "IfcOwnerHistory") == 1),
                    $"new: {schemas[i]} is created in memory with its storeys at their elevations ({model.Schema})");
            }
            Check(Math.Abs(Elevation(Model(millimetres), Out<ElementGoo>(millimetres, 1)[1].Value.GlobalId!) - 3500) < 1e-6, "new: millimetre units scale document metres");
            Check(Model(twin).SourceDigest == Model(plain).SourceDigest && Model(other).SourceDigest != Model(plain).SourceDigest,
                "new: the same seed writes byte-identical IFC; another seed does not");

            var added = Out<ElementGoo>(onCreated, 1);
            var grown = Model(onCreated);
            Check(added.Select(s => s.Value.Name).SequenceEqual(["Level 2", "Level 3"]) && added.Select(s => Elevation(grown, s.Value.GlobalId!)).SequenceEqual([3d, 6d]) &&
                Count(grown, "IfcBuildingStorey") == 3 && Count(Model(plain), "IfcBuildingStorey") == 1,
                "storeys: two storeys join the created model and the input model is unchanged");
            var opened = Model(onOpened);
            Check(opened.IsVirtual && Count(opened, "IfcBuildingStorey") == Count(Model(open), "IfcBuildingStorey") + 1 &&
                Elevation(opened, Out<ElementGoo>(onOpened, 1).Single().Value.GlobalId!) == 1.25, "storeys: a storey joins the opened file");
            var record = Press(write, core, document, "storeys: write");
            Check(record.Written && !record.Summary.Contains("differs"), "storeys: Write IFC writes the created model: " + record.Summary);
            using var reopened = ModelSession.Open(output, CancellationToken.None);
            Check(Count(reopened, "IfcBuildingStorey") == 3, "storeys: the written file reopens with three storeys");
        });
    }

    /// Create Elements: a planar Brep stays exact, a curved Brep meshes (Auto) or is an exact advanced
    /// B-rep (Encoding), a mesh is a mesh; products land on their shapes on a rotated, offset storey, in
    /// IFC2X3 classes and in a millimetre document.
    private static void CheckCreateElements(RhinoCore core, string folder)
    {
        var rotated = RotatedDemo(folder);
        var cylinder = new Cylinder(new Circle(new Plane(new Point3d(5, 5, 0), Vector3d.ZAxis), 0.3), 3).ToBrep(true, true);
        var roof = Brep.CreateFromBox(new BoundingBox(new Point3d(0, 0, 7), new Point3d(4, 4, 7.3)));
        WithDocument(document =>
        {
            var created = Add(document, new NewIfcComponent());
            Set(created, 4, GooStrings("Ground", "First"));
            Set(created, 5, GooNumbers(0, 4));
            var create = Add(document, new CreateElementsComponent());
            Wire(created, 0, create, 0);
            Set<IGH_GeometricGoo>(create, 1, new GH_Brep(Brep.CreateFromBox(WallBox)), new GH_Brep(cylinder), new GH_Mesh(Mesh.CreateFromBox(MeshBox, 2, 2, 2)), new GH_Brep(roof));
            Set(create, 2, GooStrings("IfcWall", "column", "IfcFurniture", "IfcRoof"));
            Set(create, 3, GooStrings("Wall A", "Column A", "Table", "Roof"));
            Set<IGH_Goo>(create, 4, new GH_String("Ground"), new GH_String("Ground"), new GH_String("Ground"), new GH_String("First"));
            var geometry = Drawn(document, create);
            var advanced = (CreateElementsComponent)Add(document, new CreateElementsComponent());
            Wire(created, 0, advanced, 0);
            Set<IGH_GeometricGoo>(advanced, 1, new GH_Brep(cylinder));
            SetText(advanced, 2, "IfcColumn");
            advanced.Encoding = AuthoringEncoding.Advanced;
            var open = Add(document, new OpenIfcComponent());
            SetText(open, 0, rotated);
            var onRotated = Add(document, new CreateElementsComponent());
            Wire(open, 0, onRotated, 0);
            var tiles = new BoundingBox(new Point3d(12, 6, 3.5), new Point3d(15, 9, 3.8));
            Set<IGH_GeometricGoo>(onRotated, 1, new GH_Brep(Brep.CreateFromBox(WallBox)), new GH_Mesh(Mesh.CreateFromBox(tiles, 1, 1, 1)));
            Set(onRotated, 2, GooStrings("IfcWall", "IfcRoof"));
            Set<IGH_Goo>(onRotated, 4, new GH_String("Level 2"));
            var rotatedGeometry = Drawn(document, onRotated);
            var legacy = Add(document, new NewIfcComponent());
            SetText(legacy, 0, "IFC2X3");
            var onLegacy = Add(document, new CreateElementsComponent());
            Wire(legacy, 0, onLegacy, 0);
            Set<IGH_GeometricGoo>(onLegacy, 1, new GH_Brep(Brep.CreateFromBox(WallBox)), new GH_Brep(cylinder), new GH_Mesh(Mesh.CreateFromBox(MeshBox, 1, 1, 1)));
            Set(onLegacy, 2, GooStrings("IfcFurniture", "IfcColumn", "IfcSanitaryTerminal"));
            document.NewSolution(false);
            WaitFor(core, () => geometry.Params.Output[1].VolatileDataCount > 0 && rotatedGeometry.Params.Output[1].VolatileDataCount > 0 &&
                advanced.Params.Output[0].VolatileDataCount == 1 && onLegacy.Params.Output[0].VolatileDataCount == 1 && Idle(document), document, "create: solve");
            Check(NoErrors(document), "create: the authoring definition solves: " + Errors(document));

            var elements = Out<ElementGoo>(create, 1);
            Check(elements.Select(e => e.Value.ConcreteType.ToUpperInvariant()).SequenceEqual(["IFCWALL", "IFCCOLUMN", "IFCFURNITURE", "IFCROOF"]) &&
                elements.Select(e => e.Value.Name).SequenceEqual(["Wall A", "Column A", "Table", "Roof"]) && elements.All(e => ReferenceEquals(e.Value.Session, Model(create))),
                "create: four products with their classes and names: " + string.Join(", ", elements.Select(e => e.ToString())));
            var status = Text(create, 2);
            Check(status[0] == "faceted_brep" && status[1] == "mesh (fallback: curved faces or edges; right-click Encoding > Advanced B-rep writes it exactly)" &&
                status[2] == "mesh" && status[3].StartsWith("mesh", StringComparison.Ordinal),
                "create: Auto writes the box as a faceted B-rep, the cylinder as a drawable mesh, and the mesh and the roof as meshes: " + string.Join(" | ", status));
            Check(Text(advanced, 2).SequenceEqual(["advanced_brep"]), "create: Advanced B-rep encoding writes the cylinder exactly: " + string.Join(" | ", Text(advanced, 2)));
            BoundingBox Box(int i) => GeometryBox(geometry, elements[i]);
            Check(Near(Box(0), WallBox) && Near(Box(1), cylinder.GetBoundingBox(true), 1e-3) && Near(Box(2), MeshBox) && Near(Box(3), roof.GetBoundingBox(true)),
                $"create: each mesh matches its Rhino shape, the roof on the storey four metres up ({Box(0)}; {Box(1)}; {Box(2)}; {Box(3)})");
            var placed = Out<ElementGoo>(onRotated, 1);
            Check(Text(onRotated, 2).SequenceEqual(["faceted_brep", "mesh"]) && Near(GeometryBox(rotatedGeometry, placed[0]), WallBox) && Near(GeometryBox(rotatedGeometry, placed[1]), tiles),
                $"create: on a rotated, offset storey both products sit on their shapes in world coordinates ({GeometryBox(rotatedGeometry, placed[0])}; {GeometryBox(rotatedGeometry, placed[1])})");
            var classes = Out<ElementGoo>(onLegacy, 1).Select(e => e.Value.ConcreteType.ToUpperInvariant()).ToArray();
            Check(classes.SequenceEqual(["IFCFURNISHINGELEMENT", "IFCCOLUMN", "IFCFLOWTERMINAL"]) && Text(onLegacy, 2)[1] == "mesh (fallback: curved faces or edges)",
                "create: IFC2X3 classes map, and the fallback does not suggest Advanced B-rep: " + string.Join(", ", classes) + " " + string.Join(" | ", Text(onLegacy, 2)));
        });

        // A millimetre document over a metre project: elevations and shapes convert both ways.
        InMillimetres(() => WithDocument(document =>
        {
            var created = Add(document, new NewIfcComponent());
            Set(created, 4, GooStrings("Ground", "First"));
            Set(created, 5, GooNumbers(0, 4000));
            var create = Add(document, new CreateElementsComponent());
            Wire(created, 0, create, 0);
            var wall = new BoundingBox(WallBox.Min * 1000, WallBox.Max * 1000);
            var slab = new BoundingBox(new Point3d(0, 0, 7000), new Point3d(4000, 4000, 7300));
            var table = new BoundingBox(MeshBox.Min * 1000, MeshBox.Max * 1000);
            Set<IGH_GeometricGoo>(create, 1, new GH_Brep(Brep.CreateFromBox(wall)), new GH_Brep(Brep.CreateFromBox(slab)), new GH_Mesh(Mesh.CreateFromBox(table, 1, 1, 1)));
            Set(create, 2, GooStrings("IfcWall", "IfcSlab", "IfcFurniture"));
            Set<IGH_Goo>(create, 4, new GH_String("Ground"), new GH_String("First"), new GH_String("Ground"));
            var geometry = Drawn(document, create);
            document.NewSolution(false);
            WaitFor(core, () => geometry.Params.Output[1].VolatileDataCount > 0 && Idle(document), document, "create: millimetres");
            Check(NoErrors(document), "create: authoring solves in a millimetre document: " + Errors(document));
            var elements = Out<ElementGoo>(create, 1);
            Check(Math.Abs(Elevation(Model(create), Out<ElementGoo>(created, 1)[1].Value.GlobalId!) - 4) < 1e-9 &&
                Near(GeometryBox(geometry, elements[0]), wall, 0.1) && Near(GeometryBox(geometry, elements[1]), slab, 0.1) && Near(GeometryBox(geometry, elements[2]), table, 0.1),
                $"create: a 4000 mm storey is 4 m, and products draw on their millimetre shapes ({GeometryBox(geometry, elements[0])}; {GeometryBox(geometry, elements[1])})");
        }));
    }

    /// Replace Geometry pairs each shape with its element and applies World: [A, A, B] and [A, B, B] with
    /// the same shapes are different requests, and a null shape refuses only its element.
    private static void CheckReplaceGeometry(RhinoCore core, string folder)
    {
        var source = CopyDemo(folder, "replace-source.ifc");
        WithDocument(document =>
        {
            var open = Add(document, new OpenIfcComponent());
            SetText(open, 0, source);
            var select = Add(document, new SelectElementsComponent());
            Wire(open, 0, select, 0);
            SetText(select, 1, "IfcWall");
            document.NewSolution(false);
            WaitFor(core, () => select.Params.Output[0].VolatileDataCount > 0 && Idle(document), document, "replace: open");
            var walls = Out<ElementGoo>(select, 0);
            var (a, b, c) = (walls[0], walls[1], walls[2]);
            var shapes = Enumerable.Range(0, 3).Select(i => new BoundingBox(new Point3d(10 * i, 0, 0), new Point3d(4 + 10 * i, 0.3, 3))).ToArray();
            var world = new Vector3d(200, 20, 1);
            var elements = new Param_GenericObject();
            elements.CreateAttributes();
            document.AddObject(elements, false);
            var replace = Add(document, new ReplaceGeometryComponent());
            replace.Params.Input[1].AddSource(elements);
            Set(replace, 4, new GH_Transform(Transform.Translation(world)));
            var geometry = Drawn(document, replace);
            ModelSession? previous = null;
            string Solve(string step, ElementGoo[] targets, params BoundingBox?[] boxes)
            {
                elements.PersistentData.Clear();
                foreach (var target in targets) elements.PersistentData.Append(target);
                elements.ExpireSolution(false);
                Set<IGH_GeometricGoo>(replace, 2, boxes.Select(box => box is { } shape ? (IGH_GeometricGoo)new GH_Brep(Brep.CreateFromBox(shape)) : null!).ToArray());
                document.NewSolution(false);
                WaitFor(core, () => replace.Params.Output[0].VolatileData.AllData(true).OfType<ModelGoo>().SingleOrDefault()?.Value is { } model &&
                    !ReferenceEquals(model, previous) && geometry.Params.Output[1].VolatileDataCount > 0 && Idle(document), document, "replace: " + step);
                previous = Model(replace);
                return string.Join(" | ", Text(replace, 2));
            }
            BoundingBox Box(int i) => GeometryBox(geometry, Out<ElementGoo>(replace, 1)[i]);
            BoundingBox Expected(params int[] slots) => Moved(slots.Select(i => shapes[i]).Aggregate((x, y) => BoundingBox.Union(x, y)), world);

            Solve("[A, A, B]", [a, a, b], shapes[0], shapes[1], shapes[2]);
            Check(Near(Box(0), Expected(0, 1)) && Near(Box(1), Expected(2)), $"replace: [A, A, B] joins the first two shapes on A, moved by World ({Box(0)})");
            Solve("[A, B, B]", [a, b, b], shapes[0], shapes[1], shapes[2]);
            Check(Near(Box(0), Expected(0)) && Near(Box(1), Expected(1, 2)), "replace: [A, B, B] with the same shapes is a new request and moves the second shape to B");
            var status = Solve("null", [a, b, c], shapes[0], null, shapes[2]);
            var replaced = Out<ElementGoo>(replace, 1);
            Check(NoErrors(document) && status.StartsWith("replaced", StringComparison.Ordinal) && Text(replace, 2)[1].StartsWith("refused: no geometry", StringComparison.Ordinal) &&
                replaced.Select(e => (e.Value.GlobalId, e.Value.Name)).SequenceEqual([(a.Value.GlobalId, a.Value.Name), (c.Value.GlobalId, c.Value.Name)]),
                "replace: a null shape refuses its element, and the replaced keep their GlobalIds and names: " + status + " " + Errors(document));
        });
    }
}
