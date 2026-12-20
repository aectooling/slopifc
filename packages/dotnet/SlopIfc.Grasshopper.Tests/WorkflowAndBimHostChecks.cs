using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Parameters;
using Grasshopper.Kernel.Types;
using System.Drawing;
using Rhino;
using Rhino.Geometry;
using Rhino.Runtime.InProcess;
using SlopIfc.Grasshopper.Components;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

// Workstream 5 in a real Rhino host: IDS and clash checks, the parametric BIM components, IFC Bake
// curves with From Rhino, and Property Value's unit display. bim-ids-clash.ghx covers the happy path.
internal static partial class HostChecks
{
    private static void RunWorkflowAndBimChecks(RhinoCore core) => WithRhinoFolder("slopifc-gh-ws5-", folder =>
    {
        CheckIds(core, folder);
        CheckClash(core);
        CheckBimParametric(core, folder);
        CheckBakeCurvesAndFromRhino(core, folder);
        CheckPropertyUnits(core, folder);
    });

    private static PolylineCurve Plan(double x0, double y0, double x1, double y1, double z = 0) =>
        new([new(x0, y0, z), new(x1, y0, z), new(x1, y1, z), new(x0, y1, z), new(x0, y0, z)]);

    private static string Type(ElementGoo element) => element.Value.ConcreteType.ToUpperInvariant();

    private static string Id(string stem) => stem + new string('0', 22 - stem.Length);

    /// <summary>An IDS document: walls must have a Name, and (when asked) a Pset_WallCommon.FireRating.</summary>
    internal static string IdsXml(bool requireRating) =>
        """
        <?xml version="1.0"?>
        <ids xmlns="http://standards.buildingsmart.org/IDS" xmlns:xs="http://www.w3.org/2001/XMLSchema">
          <info><title>Wall checks</title></info>
          <specifications>
            <specification name="Walls are named" identifier="named" ifcVersion="IFC2X3 IFC4 IFC4X3_ADD2">
              <applicability minOccurs="0" maxOccurs="unbounded"><entity><name><simpleValue>IFCWALL</simpleValue></name></entity></applicability>
              <requirements><attribute><name><simpleValue>Name</simpleValue></name></attribute></requirements>
            </specification>
        """ + (requireRating ? """
            <specification name="Walls have a fire rating" identifier="rated" ifcVersion="IFC2X3 IFC4 IFC4X3_ADD2">
              <applicability minOccurs="0" maxOccurs="unbounded"><entity><name><simpleValue>IFCWALL</simpleValue></name></entity></applicability>
              <requirements><property dataType="IFCLABEL"><propertySet><simpleValue>Pset_WallCommon</simpleValue></propertySet><baseName><simpleValue>FireRating</simpleValue></baseName></property></requirements>
            </specification>
        """ : "") + """
          </specifications>
        </ids>
        """;

    /// IFC IDS Check: an .ids file that fails one wall (Failed and Reasons on its branch), inline XML that
    /// passes, a Data only model, and an edited model that adds the missing rating.
    private static void CheckIds(RhinoCore core, string folder)
    {
        var source = CopyDemo(folder, "ids-source.ifc");
        var idsPath = Path.Combine(folder, "walls.ids");
        File.WriteAllText(idsPath, IdsXml(true));
        WithDocument(document =>
        {
            var open = Add(document, new OpenIfcComponent());
            SetText(open, 0, source);
            var dataOnly = (OpenIfcComponent)Add(document, new OpenIfcComponent());
            dataOnly.Mode = ModelOpenMode.DataOnly;
            SetText(dataOnly, 0, source);
            var select = Add(document, new SelectElementsComponent());
            Wire(open, 0, select, 0);
            SetText(select, 1, "IfcWall");
            var set = Add(document, new SetPropertyComponent());
            Wire(select, 0, set, 0);
            SetText(set, 1, FireRating);
            Set<IGH_Goo>(set, 2, new GH_String("30min"));
            var apply = Add(document, new ApplyEditsComponent());
            Wire(open, 0, apply, 0);
            Wire(set, 0, apply, 1);
            GH_Component Ids(GH_Component model, string ids)
            {
                var check = Add(document, new IdsCheckComponent());
                Wire(model, 0, check, 0);
                SetText(check, 1, ids);
                return check;
            }
            var fromFile = Ids(open, idsPath);
            var inline = Ids(open, IdsXml(false));
            var onData = Ids(dataOnly, idsPath);
            var onEdited = Ids(apply, idsPath);
            document.NewSolution(false);
            WaitFor(core, () => new[] { fromFile, inline, onData, onEdited }.All(c => c.Params.Output[0].VolatileDataCount == 1) && Idle(document), document, "ids: solve");
            Check(NoErrors(document), "ids: every IDS check solves: " + Errors(document));
            ElementGoo[] Failed(GH_Component c, int spec) => c.Params.Output[3].VolatileData.get_Branch(new GH_Path(spec)).OfType<ElementGoo>().ToArray();
            string[] Reasons(GH_Component c, int spec) => c.Params.Output[4].VolatileData.get_Branch(new GH_Path(spec)).OfType<GH_String>().Select(r => r.Value).ToArray();
            Check(!Out<bool>(fromFile, 0).Single() && Out<bool>(fromFile, 2).SequenceEqual([true, false]) && Text(fromFile, 5).Single().Contains("Verdict: fail") &&
                Text(fromFile, 1)[1].StartsWith("rated: Walls have a fire rating — fail (2/3 passed, 1 failed)", StringComparison.Ordinal),
                "ids: the file's FireRating requirement fails one of three walls: " + string.Join(" | ", Text(fromFile, 1)));
            var failed = Failed(fromFile, 1);
            Check(Failed(fromFile, 0).Length == 0 && failed.Length == 1 && failed[0].Value.ExpressId == 120 && ReferenceEquals(failed[0].Value.Session, Model(open)) &&
                Reasons(fromFile, 0).Length == 0 && Reasons(fromFile, 1).Single().StartsWith("#120 IfcWall", StringComparison.OrdinalIgnoreCase),
                "ids: Failed and Reasons hold the live wall #120 on branch {1}: " + string.Join(" | ", Reasons(fromFile, 1)));
            Check(Out<bool>(inline, 0).Single() && Text(inline, 1).Length == 1, "ids: inline IDS XML passes");
            var dataFailed = Failed(onData, 1);
            Check(!Out<bool>(onData, 0).Single() && dataFailed.Length == 1 && dataFailed[0].Value.ExpressId == 120 && ReferenceEquals(dataFailed[0].Value.Session, Model(dataOnly)),
                "ids: a Data only model checks without geometry and gives its own live elements");
            Check(Out<bool>(onEdited, 0).Single() && Text(onEdited, 5).Single().Contains("edits"), "ids: the edited model with every rating passes: " + Text(onEdited, 5).Single());
        });
    }

    /// IFC Clash Check: a hard and a clearance clash, Set A × Set B, and Ignore hosted on and off for doors
    /// and windows in walls, with Set A given as Create Walls' upstream Walls (matched by GlobalId).
    private static void CheckClash(RhinoCore core)
    {
        WithDocument(document =>
        {
            var created = Add(document, new NewIfcComponent());
            var create = Add(document, new CreateElementsComponent());
            Wire(created, 0, create, 0);
            // The column cuts 0.2 m into the wall; the beam stands 0.05 m clear of it.
            GH_Brep Box(double x0, double y0, double z0, double x1, double y1, double z1) => new(Brep.CreateFromBox(new BoundingBox(x0, y0, z0, x1, y1, z1)));
            Set<IGH_GeometricGoo>(create, 1, Box(0, 0, 0, 4, 0.2, 3), Box(1, -0.2, 0, 1.4, 0.4, 3), Box(2, 0.25, 0, 4, 0.45, 0.5));
            Set(create, 2, GooStrings("IfcWall", "IfcColumn", "IfcBeam"));
            Set(create, 3, GooStrings("Wall", "Column", "Beam"));
            ClashCheckComponent Clash(GH_Component model)
            {
                var clash = (ClashCheckComponent)Add(document, new ClashCheckComponent());
                Wire(model, 0, clash, 0);
                return clash;
            }
            GH_Component Pick(string type)
            {
                var select = Add(document, new SelectElementsComponent());
                Wire(create, 0, select, 0);
                SetText(select, 1, type);
                return select;
            }
            var hard = Clash(create);
            var clearance = Clash(create);
            Set(clearance, 4, GooNumbers(0.1));
            var column = Pick("IfcColumn");
            var wallColumn = Clash(create);
            Wire(Pick("IfcWall"), 0, wallColumn, 1);
            Wire(column, 0, wallColumn, 2);
            var beamColumn = Clash(create);
            Wire(Pick("IfcBeam"), 0, beamColumn, 1);
            Wire(column, 0, beamColumn, 2);
            var walls = Add(document, new CreateWallsComponent());
            Wire(created, 0, walls, 0);
            Set(walls, 1, GooCurves(Plan(0, 0, 10, 6)));
            var openings = Add(document, new PlaceOpeningsComponent());
            Wire(walls, 0, openings, 0);
            Wire(walls, 1, openings, 1);
            Set(openings, 2, GooStrings("Door", "Window"));
            Set(openings, 3, GooNumbers(2, 2, 2, 2));
            var hosted = Clash(openings);
            var unhosted = Clash(openings);
            // A correctly cut opening no longer penetrates the wall. Check a
            // small clearance on both sides of the hosted-pair filter instead.
            Set(hosted, 4, GooNumbers(0.02));
            Set(unhosted, 4, GooNumbers(0.02));
            Wire(walls, 1, unhosted, 1);
            unhosted["IgnoreHosted"] = false;
            document.NewSolution(false);
            WaitFor(core, () => new[] { hard, clearance, wallColumn, beamColumn, hosted, unhosted }.All(c => c.Params.Output[6].VolatileDataCount == 1) && Idle(document),
                document, "clash: solve");
            Check(NoErrors(document), "clash: every clash check solves: " + Errors(document));

            var a = Out<ElementGoo>(hard, 0);
            var b = Out<ElementGoo>(hard, 1);
            Check(a.Length == 1 && b.Length == 1 && new[] { a[0].Value.Name, b[0].Value.Name }.Order().SequenceEqual(["Column", "Wall"]) &&
                ReferenceEquals(a[0].Value.Session, Model(create)) && Text(hard, 2).SequenceEqual(["Hard"]) && Math.Abs(Out<double>(hard, 3).Single() - 0.2) < 1e-3,
                "clash: the column cuts 0.2 m into the wall: " + Text(hard, 6).Single());
            Check(Text(clearance, 2).Order().SequenceEqual(["Clearance", "Hard"]) && Math.Abs(Out<double>(clearance, 3)[Array.IndexOf(Text(clearance, 2), "Clearance")] - 0.05) < 1e-3,
                "clash: Clearance finds the beam 0.05 m from the wall: " + Text(clearance, 6).Single());
            Check(Out<ElementGoo>(wallColumn, 0).Length == 1 && Out<ElementGoo>(beamColumn, 0).Length == 0 && Text(wallColumn, 6).Single().Contains("Sets: 1 × 1"),
                "clash: Set A × Set B restricts the pairs");
            Check(Out<ElementGoo>(hosted, 0).Length == 0, "clash: Ignore hosted drops doors and windows in their walls: " + Text(hosted, 6).Single());
            var pairs = Out<ElementGoo>(unhosted, 0).Zip(Out<ElementGoo>(unhosted, 1)).ToArray();
            Check(pairs.Length > 0 && pairs.All(p => ReferenceEquals(p.First.Value.Session, Model(openings)) && ReferenceEquals(p.Second.Value.Session, Model(openings)) &&
                new[] { Type(p.First), Type(p.Second) } is var t && t.Contains("IFCWALL") && (t.Contains("IFCDOOR") || t.Contains("IFCWINDOW"))) &&
                Text(unhosted, 6).Single().Contains("Sets: 4 × all") && unhosted.RuntimeMessages(GH_RuntimeMessageLevel.Warning).Count == 0,
                "clash: with Ignore hosted off, the walls have clearance conflicts only with their doors and windows: " + Text(unhosted, 6).Single());
        });
    }

    /// Create Walls on a rotated, offset storey and with each justification, Walls aligned with a refused
    /// arc, Create Roof's pitched and gable roofs, and metre defaults in a millimetre document.
    private static void CheckBimParametric(RhinoCore core, string folder)
    {
        var rotated = RotatedDemo(folder);
        static LineCurve Line(double x0, double y0, double x1, double y1) => new(new Point3d(x0, y0, 0), new Point3d(x1, y1, 0));
        BoundingBox Box(GH_Component geometry) => geometry.Params.Output[1].VolatileData.AllData(true).Cast<GH_Mesh>()
            .Aggregate(BoundingBox.Empty, (box, m) => { box.Union(m.Value.GetBoundingBox(true)); return box; });
        WithDocument(document =>
        {
            var open = Add(document, new OpenIfcComponent());
            SetText(open, 0, rotated);
            var created = Add(document, new NewIfcComponent());
            Set(created, 4, GooStrings("Ground", "First"));
            Set(created, 5, GooNumbers(0, 3.5));
            GH_Component Walls(GH_Component model, string storey, string justification, double y)
            {
                var walls = Add(document, new CreateWallsComponent());
                Wire(model, 0, walls, 0);
                Set(walls, 1, GooCurves(Line(12, y, 16, y)));
                Set<IGH_Goo>(walls, 2, new GH_String(storey));
                SetText(walls, 6, justification);
                return Drawn(document, walls);
            }
            var onRotated = Walls(open, "Level 2", "center", 25);
            var center = Walls(created, "First", "center", 0);
            var left = Walls(created, "First", "left", 0);
            var right = Walls(created, "First", "right", 0);
            var mixed = Add(document, new CreateWallsComponent());
            Wire(created, 0, mixed, 0);
            Set(mixed, 1, GooCurves(Line(0, 0, 4, 0), new ArcCurve(new Arc(new Point3d(20, 0, 0), new Point3d(22, 1, 0), new Point3d(24, 0, 0))), Line(30, 0, 34, 0)));
            var roofs = Add(document, new CreateRoofComponent());
            Wire(created, 0, roofs, 0);
            Set(roofs, 1, GooCurves(Line(0, 3, 10, 3), Plan(20, 0, 30, 6)));
            Set(roofs, 5, GooNumbers(30, 10));
            Set(roofs, 6, GooNumbers(6.4, 0));
            document.NewSolution(false);
            WaitFor(core, () => new[] { onRotated, center, left, right }.All(g => g.Params.Output[1].VolatileDataCount > 0) &&
                mixed.Params.Output[2].VolatileDataCount == 1 && roofs.Params.Output[2].VolatileDataCount == 1 && Idle(document), document, "bim: solve");
            Check(NoErrors(document), "bim: the BIM components solve: " + Errors(document));
            Check(Near(Box(onRotated), new BoundingBox(new Point3d(12, 24.9, 3), new Point3d(16, 25.1, 6))),
                $"bim: a wall on a rotated, offset storey stands on its drawn line ({Box(onRotated)})");
            Check(Near(Box(center), new BoundingBox(new Point3d(12, -0.1, 3.5), new Point3d(16, 0.1, 6.5))) &&
                Near(Box(left), new BoundingBox(new Point3d(12, 0, 3.5), new Point3d(16, 0.2, 6.5))) && Near(Box(right), new BoundingBox(new Point3d(12, -0.2, 3.5), new Point3d(16, 0, 6.5))),
                $"bim: center straddles the curve, left puts the body left of it and right to its right ({Box(center)}; {Box(left)}; {Box(right)})");
            var aligned = mixed.Params.Output[1].VolatileData.AllData(false).ToArray();
            Check(aligned.Length == 3 && aligned[0] is ElementGoo && aligned[1] is null && aligned[2] is ElementGoo,
                "bim: Walls stays aligned with the segments, null where the arc was refused: " + string.Join(", ", aligned.Select(e => e?.ToString() ?? "null")));
            var roofSummary = Text(roofs, 2).Single();
            Check(Out<ElementGoo>(roofs, 1) is { Length: 2 } roofElements && roofElements.All(e => Type(e) == "IFCROOF") && roofSummary.Contains("gable: 1") &&
                roofSummary.Contains("pitched: 1") && Count(Model(roofs), "IfcSlab") == 2, "bim: a gable roof of two roof slabs and a pitched roof: " + roofSummary);
        });
        InMillimetres(() => WithDocument(document =>
        {
            var created = Add(document, new NewIfcComponent());
            var walls = Add(document, new CreateWallsComponent());
            Wire(created, 0, walls, 0);
            Set(walls, 1, GooCurves(Line(0, 0, 4000, 0)));
            var geometry = Drawn(document, walls);
            document.NewSolution(false);
            WaitFor(core, () => geometry.Params.Output[1].VolatileDataCount > 0 && Idle(document), document, "bim: millimetres");
            Check(NoErrors(document), "bim: a millimetre document solves: " + Errors(document));
            Check(Near(Box(geometry), new BoundingBox(new Point3d(0, -100, 0), new Point3d(4000, 100, 3000)), 0.1) && Text(walls, 2).Single().Contains("Millimeters"),
                $"bim: defaults are metres in a millimetre document, 0.2 m thick and 3 m high, and Summary names the units ({Box(geometry)})");
        }));
    }

    /// IFC Analytic's curves bake in Preview colors on IFC layers with IFC UserText; From Rhino resolves the
    /// baked objects to the live elements; Delete baked objects removes them.
    private static void CheckBakeCurvesAndFromRhino(RhinoCore core, string folder)
    {
        var source = CopyDemo(folder, "bake-curves.ifc");
        var rhino = RhinoDoc.ActiveDoc!;
        WithDocument(document =>
        {
            var open = Add(document, new OpenIfcComponent());
            SetText(open, 0, source);
            var analytic = Add(document, new AnalyticComponent());
            Wire(open, 0, analytic, 1);
            document.NewSolution(false);
            WaitFor(core, () => analytic.Params.Output[1].VolatileDataCount > 0 && Idle(document), document, "bake: analytic");
            var bake = (IfcBakeComponent)Add(document, new IfcBakeComponent());
            bake.ColorSource = BakeColorSource.PreviewColors;
            Wire(analytic, 0, bake, 0);
            Wire(analytic, 1, bake, 9);
            var shape = analytic.Params.Output[1].VolatileData;
            var colors = (Param_Colour)bake.Params.Input[6];
            colors.PersistentData.Clear();
            var paint = Color.FromArgb(255, 12, 34, 56);
            foreach (var path in shape.Paths)
            {
                colors.PersistentData.EnsurePath(path);
                for (var i = 0; i < shape.get_Branch(path).Count; i++) colors.PersistentData.Append(new GH_Colour(paint), path);
            }
            colors.ExpireSolution(false);
            var back = Add(document, new FromRhinoComponent());
            Wire(open, 0, back, 0);
            Wire(bake, 0, back, 1);
            document.NewSolution(false);
            WaitFor(core, () => Idle(document) && (Text(bake, 2).Any(t => t.StartsWith("Ready", StringComparison.Ordinal)) || bake.RuntimeMessages(GH_RuntimeMessageLevel.Error).Count > 0),
                document, "bake: ready");
            Check(bake.RuntimeMessages(GH_RuntimeMessageLevel.Error).Count == 0, "bake: Preview colors with only Curves prepares a bake: " + Errors(document));
            bake.BakeNow();
            WaitFor(core, () => Text(bake, 0).Length > 0 && back.Params.Output[2].VolatileDataCount == 1 && Idle(document), document, "bake: bake");
            var ids = Text(bake, 0).Select(Guid.Parse).ToArray();
            try
            {
                Check(NoErrors(document), "bake: the bake and From Rhino solve: " + Errors(document));
                var curves = shape.AllData(true).OfType<GH_Curve>().Count();
                var objects = ids.Select(id => rhino.Objects.FindId(id)).ToArray();
                Check(curves > 0 && ids.Length == curves && objects.All(o => o is { Geometry: Curve } && o.Attributes.ObjectColor.ToArgb() == paint.ToArgb() &&
                    o.Attributes.ColorSource == Rhino.DocObjects.ObjectColorSource.ColorFromObject && rhino.Layers[o.Attributes.LayerIndex].FullPath.StartsWith("IFC::", StringComparison.Ordinal) &&
                    o.Attributes.GetUserString("IFC.GlobalId") is { Length: 22 } && o.Attributes.GetUserString("IFC.ExpressId") is { Length: > 0 }),
                    $"bake: every curve bakes one Rhino curve in its preview color, on an IFC layer with IFC UserText ({ids.Length} of {curves})");
                Check(bake.Params.Output[0].VolatileData.PathCount == shape.PathCount && bake.Params.Output[0].VolatileData.DataCount == shape.DataCount,
                    "bake: Baked IDs keep the curve slots, null where a record has no curve");
                var found = back.Params.Output[0].VolatileData.AllData(true).OfType<ElementGoo>().ToArray();
                Check(found.Length == ids.Length && found.Zip(objects).All(p => ReferenceEquals(p.First.Value.Session, Model(open)) &&
                    p.First.Value.ExpressId.ToString() == p.Second!.Attributes.GetUserString("IFC.ExpressId")),
                    $"from rhino: every baked curve resolves to its live element in Model ({found.Length} of {ids.Length}): " + Text(back, 2).Single());
            }
            catch
            {
                bake.DeleteBakedObjects(rhino);
                throw;
            }
            Check(bake.DeleteBakedObjects(rhino) == ids.Length && ids.All(id => rhino.Objects.FindId(id) is null or { IsDeleted: true }), "bake: Delete baked objects removes every curve");
        });
    }

    /// Property Value in a millimetre document: As authored never converts; Document units and SI convert
    /// lengths, areas, volumes and angles, and leave other units alone.
    private static void CheckPropertyUnits(RhinoCore core, string folder)
    {
        var path = Path.Combine(folder, "units.ifc");
        File.WriteAllText(path, File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "demo.ifc.txt"))
            .Replace("#92=IFCUNITASSIGNMENT((#90,#91));", "#92=IFCUNITASSIGNMENT((#90,#91,#310,#311,#312));")
            .Replace("ENDSEC;\nEND-ISO", $"""
                #300=IFCQUANTITYLENGTH('Length',$,$,4.,$);
                #301=IFCQUANTITYVOLUME('NetVolume',$,$,2.4,$);
                #302=IFCQUANTITYWEIGHT('GrossWeight',$,$,500.,$);
                #303=IFCQUANTITYLENGTH('Width',$,#313,200.,$);
                #304=IFCELEMENTQUANTITY('{Id("1unitsqto")}',$,'Qto_Units',$,$,(#300,#301,#302,#303));
                #305=IFCRELDEFINESBYPROPERTIES('{Id("1unitsrel")}',$,$,$,(#20),#304);
                #306=IFCPROPERTYSINGLEVALUE('Slope',$,IFCPLANEANGLEMEASURE(0.5),$);
                #307=IFCPROPERTYSET('{Id("1unitspset")}',$,'Pset_Units',$,(#306));
                #308=IFCRELDEFINESBYPROPERTIES('{Id("1unitspsetrel")}',$,$,$,(#20),#307);
                #310=IFCSIUNIT(*,.VOLUMEUNIT.,$,.CUBIC_METRE.);
                #311=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);
                #312=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);
                #313=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
                ENDSEC;
                END-ISO
                """.Replace("\r\n", "\n")));
        InMillimetres(() => WithDocument(document =>
        {
            var open = Add(document, new OpenIfcComponent());
            SetText(open, 0, path);
            var find = Add(document, new FindElementComponent());
            Wire(open, 0, find, 0);
            SetText(find, 1, "1GW0000000000000000000");
            var values = (PropertyValueComponent)Add(document, new PropertyValueComponent());
            Wire(find, 0, values, 0);
            Set(values, 1, GooStrings("Qto_WallBaseQuantities.NetSideArea", "Qto_Units.Length", "Qto_Units.NetVolume", "Pset_Units.Slope", "Qto_Units.GrossWeight", "Qto_Units.Width"));
            (double[] Values, string[] Units, string[] Sources) Read(UnitDisplayMode mode)
            {
                values.UnitMode = mode;
                document.NewSolution(false);
                WaitFor(core, () => Idle(document) && values.Params.Output[0].VolatileDataCount == 6, document, "units: " + mode);
                Check(NoErrors(document), "units: Property Value solves: " + Errors(document));
                return (Out<double>(values, 0), Text(values, 1), Text(values, 3));
            }
            static bool Same(double[] a, double[] b) => a.Length == b.Length && a.Zip(b).All(p => Math.Abs(p.First - p.Second) <= 1e-9 * Math.Max(1, Math.Abs(p.Second)));
            var authored = Read(UnitDisplayMode.AsAuthored);
            Check(Same(authored.Values, [10, 4, 2.4, 0.5, 500, 200]) && authored.Units.SequenceEqual(["m²", "m", "m³", "rad", "kg", "mm"]) &&
                authored.Sources.All(s => !s.Contains("converted")), "units: As authored keeps every value and unit: " + string.Join(", ", authored.Units));
            var converted = Read(UnitDisplayMode.DocumentUnits);
            Check(Same(converted.Values, [1e7, 4000, 2.4e9, 0.5 * 180 / Math.PI, 500, 200]) && converted.Units.SequenceEqual(["mm²", "mm", "mm³", "°", "kg", "mm"]) &&
                converted.Sources[0].EndsWith("(converted from m²)", StringComparison.Ordinal) && !converted.Sources[4].Contains("converted") && !converted.Sources[5].Contains("converted"),
                $"units: Document units converts m, m², m³ and rad, and leaves kg and mm alone: {string.Join(", ", converted.Values)} {string.Join(", ", converted.Units)}");
            var si = Read(UnitDisplayMode.SI);
            Check(Same(si.Values, [10, 4, 2.4, 0.5 * 180 / Math.PI, 500, 0.2]) && si.Units.SequenceEqual(["m²", "m", "m³", "°", "kg", "m"]),
                $"units: SI converts mm → m and leaves metres and kg alone: {string.Join(", ", si.Values)} {string.Join(", ", si.Units)}");
        }));
    }
}
