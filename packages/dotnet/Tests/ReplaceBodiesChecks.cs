using V = SlopIfc.IfcEditValue;

namespace SlopIfc.Tests;

internal static class ReplaceBodiesChecks
{
    private static readonly double[] Points = [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1];
    private static readonly uint[] Faces = [0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3];

    private static ulong Link(IfcEditModel model, ulong id, params ulong[] path) =>
        model.Find(id)!.Value.GetAttribute(path).ReferenceId;
    private static ulong Body(IfcEditModel model, ulong product) => Link(model, Link(model, product, 6), 2, 0);
    private static ulong Item(IfcEditModel model, ulong product) => Link(model, Body(model, product), 3, 0);
    private static ulong Style(IfcEditModel model, ulong item) => model.QueryType("IfcStyledItem")
        .Single(s => s.GetAttribute("Item").ReferenceId == item).GetAttribute("Styles", 0).ReferenceId;

    internal static void Run(Action<bool, string> check)
    {
        foreach (var (prefix, scale) in new (string?, double)[] { (null, 1), ("milli", 1000) })
        {
            using var m = IfcEditModel.Create(IfcEditSchema.Ifc4,
                new IfcBootstrapOptions("Units") { LengthPrefix = prefix, Spatial = new("S", "B", "G") }, out var ids);
            ulong Desk(double red) => m.PlaceGeometry(new IfcGeometryAsset(Points, Faces) { Rgba = [red, .5, .4, 1] },
                ids.Storey, "Desk", new([5 * scale, 0, 0]), "IfcFurniture").CreatedIds!.RowIds[0];
            var a = Desk(.6);
            var b = Desk(.2);
            var first = Item(m, a);
            var second = Item(m, b);
            var style = Style(m, first);
            var placement = Link(m, a, 5);
            var guid = m.Find(a)!.Value.GlobalId;
            var before = m.GetRevision();
            var xyz = Points.Concat(Points).Select(x => x * 2 * scale).ToArray();
            uint[] indices = [.. Faces, .. Faces];
            var result = m.ReplaceBodies([a, b], xyz, indices, [0, 4, 8], [0, 4, 8], [1, 1], [0, style], before);
            check(result.Revision == before + 1 && result.RemovedIds.Contains(first) && result.RemovedIds.Contains(second)
                && !result.RemovedIds.Contains(style), "batch removes old geometry in one revision");
            var meshes = result.CreatedIds!.RowIds;
            using var save = m.SaveBuffered();
            using var copy = IfcEditModel.Open(save.Bytes);
            check(Item(copy, a) == meshes[0] && Item(copy, b) == meshes[1] && Link(copy, a, 5) == placement &&
                copy.Find(a)!.Value.GlobalId == guid && copy.QueryType("IfcTriangulatedFaceSet").Count == 2 &&
                copy.QueryType("IfcStyledItem").Count == 2 && Style(copy, meshes[0]) == style &&
                Style(copy, meshes[1]) == style, "reload preserves identity, placement, inherited and overridden styles");
            using (var geometry = copy.PrepareGeometry(new() { ExpressIds = [a], IncludeBounds = true, CoordinateToOrigin = false }))
            {
                var bounds = geometry.CopySnapshot().ModelBounds;
                check(Math.Abs(bounds[0] - 5) < .001 && Math.Abs(bounds[3] - 7) < .001, "project units scale once");
            }
            m.Undo();
            check(Item(m, a) == first && Item(m, b) == second && m.Find(meshes[0]) == null, "undo entire batch");
            m.Redo();
            check(Item(m, a) == meshes[0] && Item(m, b) == meshes[1], "redo entire batch");
            var revision = m.GetRevision();
            try
            {
                m.ReplaceBodies([a, b], xyz, indices, [0, 4, 8], [0, 4, 8], [1, 1], [0, ids.Storey]);
                throw new Exception("Expected invalid style rejection.");
            }
            catch (IfcEditException) { }
            using (var abandoned = m.BeginTransaction())
                abandoned.ReplaceBodies([a], Points, Faces, [0, 4], [0, 4], [1]);
            check(m.GetRevision() == revision && Item(m, a) == meshes[0], "bad style and disposal roll back");
            foreach (var last in new[] { a, ids.Project, ids.Site })
            {
                using var tx = m.BeginTransaction();
                var extra = tx.CreateTyped("IfcMaterial", "Unused", null, null);
                try
                {
                    tx.ReplaceBodies([a, last], xyz, indices, [0, 4, 8], [0, 4, 8], [1, 1]);
                    throw new Exception("Expected invalid product rejection.");
                }
                catch (IfcEditException) { }
                check(m.Find(extra) == null && m.GetRevision() == revision && Item(m, a) == meshes[0] &&
                    m.QueryType("IfcTriangulatedFaceSet").Count == 2, "bad last row aborts earlier stages and meshes");
            }
        }
        AspectsAndColours(check);
        Shared(check);
        BooleanBody(check, wrapped: false);
        BooleanBody(check, wrapped: true);
        Batch(check, 128);
    }

    internal static void Batch(Action<bool, string> check, int count)
    {
        using var model = IfcEditModel.Create(IfcEditSchema.Ifc4,
            new IfcBootstrapOptions("Batch") { Spatial = new("S", "B", "G") }, out var ids);
        var points = Enumerable.Repeat(Points, count).SelectMany(p => p).ToArray();
        var faces = Enumerable.Repeat(Faces, count).SelectMany(f => f).ToArray();
        var offsets = Enumerable.Range(0, count + 1).Select(i => 4UL * (ulong)i).ToArray();
        var closed = Enumerable.Repeat((byte)1, count).ToArray();
        var old = model.AddTriangleMeshes(points, faces, offsets, offsets, closed).CreatedIds!.RowIds.ToArray();
        var products = model.AddProducts(new()
        {
            Kinds = Enumerable.Repeat(IfcProductKind.Furniture, count).ToArray(),
            BodyContext = ids.BodyContext, Containers = Enumerable.Repeat(ids.Storey, count).ToArray(),
            Placements = new(new double[3 * count]), Items = old,
            ItemOffsets = Enumerable.Range(0, count + 1).Select(i => (ulong)i).ToArray(),
        }).CreatedIds!.RowIds.ToArray();
        using var saved = model.SaveBuffered();
        using var reopened = IfcEditModel.Open(saved.Bytes);
        var timer = System.Diagnostics.Stopwatch.StartNew();
        var result = reopened.ReplaceBodies(products, points, faces, offsets, offsets, closed);
        timer.Stop();
        check(old.All(result.RemovedIds.ToHashSet().Contains) && reopened.Count == model.Count &&
            result.CreatedIds!.RowIds.Count == count, "batch replaces all old meshes without growth");
        if (count > 128) Console.WriteLine($"ReplaceBodies {count} rows in {timer.Elapsed.TotalMilliseconds:F1} ms");
    }

    private static IfcEditValue CurveStyle(IfcEditTransaction tx)
    {
        var font = tx.CreateTyped("IfcDraughtingPreDefinedCurveFont", "continuous");
        return V.Reference(tx.CreateTyped("IfcCurveStyle", null, V.Reference(font), null, null, null));
    }

    private static void AspectsAndColours(Action<bool, string> check)
    {
        foreach (var wrapped in new[] { false, true })
        {
            using var m = IfcEditModel.Create(IfcEditSchema.Ifc4,
                new IfcBootstrapOptions("Aspects") { Spatial = new("S", "B", "G") }, out var ids);
            var desk = m.PlaceGeometry(new IfcGeometryAsset(Points, Faces) { Rgba = [.2, .3, .4, 1] },
                ids.Storey, "Desk", ifcClass: "IfcFurniture").CreatedIds!.RowIds[0];
            var shape = Link(m, desk, 6);
            var old = Item(m, desk);
            var surface = Style(m, old);
            var styled = m.QueryType("IfcStyledItem").Single().ExpressId;
            ulong aspect, part, expected;
            using (var tx = m.BeginTransaction())
            {
                var styles = V.List([CurveStyle(tx), V.Reference(surface)]);
                expected = wrapped ? tx.CreateTyped("IfcPresentationStyleAssignment", styles) : surface;
                tx.StageAttributes([new(styled, 1, wrapped ? V.List([V.Reference(expected)]) : styles)]);
                part = tx.AddTriangleMeshes(Points, Faces, [0, 4], [0, 4], [1]).RowIds.Single();
                var rep = tx.CreateTyped("IfcShapeRepresentation", V.Reference(ids.BodyContext), "Body",
                    "Tessellation", V.List([V.Reference(part)]));
                aspect = tx.CreateTyped("IfcShapeAspect", V.List([V.Reference(rep)]), "Part", null,
                    V.Logical(true), V.Reference(shape));
                tx.Publish();
            }
            var result = m.ReplaceBodies([desk], Points, Faces, [0, 4], [0, 4], [1]);
            using var saved = m.SaveBuffered();
            using var copy = IfcEditModel.Open(saved.Bytes);
            check(Link(copy, desk, 6) == shape && Link(copy, aspect, 4) == shape &&
                Link(copy, Link(copy, aspect, 0, 0), 3, 0) == part && copy.Find(part) != null &&
                result.RemovedIds.Contains(old) && copy.Find(old) == null, "independent aspect keeps its definition");
            check(Style(copy, Item(copy, desk)) == expected && copy.Find(surface) != null,
                "inherit surface colour after a curve style, including inside an assignment");

            var other = copy.AddProducts(new()
            {
                Kinds = [IfcProductKind.Furniture], Containers = [ids.Storey], Placements = new([1, 0, 0]),
                Shapes = [shape],
            }).CreatedIds!.RowIds.Single();
            var revision = copy.GetRevision();
            using var tx2 = copy.BeginTransaction();
            var extra = tx2.CreateTyped("IfcMaterial", "Unused", null, null);
            try
            {
                tx2.ReplaceBodies([other], Points, Faces, [0, 4], [0, 4], [1]);
                throw new Exception("Expected rejection of shared definition with aspects.");
            }
            catch (IfcEditException) { }
            check(copy.GetRevision() == revision && copy.Find(extra) == null && Link(copy, other, 6) == shape &&
                Link(copy, desk, 6) == shape && Link(copy, aspect, 4) == shape, "ambiguous aspect split aborts the transaction");
        }
    }

    private static void BooleanBody(Action<bool, string> check, bool wrapped)
    {
        using var m = IfcEditModel.Create(IfcEditSchema.Ifc4X3,
            new IfcBootstrapOptions("Operand") { Spatial = new("S", "B", "G") }, out var ids);
        var source = m.PlaceGeometry(new IfcGeometryAsset(Points, Faces) { Rgba = [.2, .4, .6, 1] },
            ids.Storey, "Source").CreatedIds!.RowIds[0];
        var style = Style(m, Item(m, source));
        var solids = m.AddSweptSolids(new()
        {
            ProfileKinds = [0, 0], ProfileParameters = [1, 1, 0, 0, .5, .5, 0, 0],
            SweepKinds = [0, 0], Placements = new([0, 0, 0, 0, 0, 0]),
            Directions = [0, 0, 1, 0, 0, 1], DepthsOrAngles = [1, 1],
        }).CreatedIds!.RowIds;
        ulong[] products;
        ulong boolean;
        ulong root;
        using (var tx = m.BeginTransaction())
        {
            tx.CreateTyped("IfcStyledItem", V.Reference(solids[1]), V.List([V.Reference(style)]), null);
            boolean = tx.CreateTyped("IfcBooleanResult", V.Enumeration("DIFFERENCE"), V.Reference(solids[0]), V.Reference(solids[1]));
            tx.CreateTyped("IfcStyledItem", V.Reference(boolean), V.List([CurveStyle(tx)]), null);
            root = wrapped ? tx.CreateTyped("IfcCsgSolid", V.Reference(boolean)) : boolean;
            var body = tx.CreateTyped("IfcShapeRepresentation", V.Reference(ids.BodyContext), "Body", "CSG", V.List([V.Reference(root)]));
            ulong Definition() => tx.CreateTyped("IfcProductDefinitionShape", null, null, V.List([V.Reference(body)]));
            products = tx.AddProducts(new()
            {
                Kinds = [IfcProductKind.Furniture, IfcProductKind.Furniture], Containers = [ids.Storey, ids.Storey],
                Placements = new([0, 0, 0, 2, 0, 0]), Shapes = [Definition(), Definition()],
            }).RowIds.ToArray();
            tx.Publish();
        }
        var result = m.ReplaceBodies(products, Points.Concat(Points).ToArray(), [.. Faces, .. Faces], [0, 4, 8], [0, 4, 8], [1, 1]);
        check(Body(m, products[0]) != Body(m, products[1]) && result.RemovedIds.Contains(boolean) &&
            result.RemovedIds.Contains(root) && solids.All(result.RemovedIds.Contains) &&
            products.All(p => Style(m, Item(m, p)) == style),
            $"all owners split a shared Body, inherit Boolean operand style and reclaim the original (wrapped={wrapped})");
    }

    private static void Shared(Action<bool, string> check)
    {
        using var m = IfcEditModel.Create(IfcEditSchema.Ifc4,
            new IfcBootstrapOptions("Shared") { Spatial = new("S", "B", "G") }, out var ids);
        var source = m.PlaceGeometry(new IfcGeometryAsset(Points, Faces) { Rgba = [.5, .6, .7, 1] },
            ids.Storey, "Source").CreatedIds!.RowIds[0];
        var original = Item(m, source);
        var style = Style(m, original);
        var map = m.AddMappedItems(new()
        {
            BodyContext = ids.BodyContext, Items = [original], Transforms = new([0, 0, 0, 0, 0, 0]),
        }).CreatedIds!;
        ulong axis;
        using (var tx = m.BeginTransaction())
        {
            tx.CreateTyped("IfcStyledItem", V.Reference(map.RowIds[0]), V.List([CurveStyle(tx)]), null);
            var start = tx.CreateTyped("IfcCartesianPoint", [new double[] { 0, 0 }]);
            var end = tx.CreateTyped("IfcCartesianPoint", [new double[] { 1, 0 }]);
            var line = tx.CreateTyped("IfcPolyline", [V.List([V.Reference(start), V.Reference(end)])]);
            axis = tx.CreateTyped("IfcShapeRepresentation", V.Reference(ids.AxisContext), "Axis", "Curve2D",
                V.List([V.Reference(line)]));
            tx.Publish();
        }
        var products = m.AddProducts(new()
        {
            TypeNames = ["IfcFurniture", "IfcFurniture"], BodyContext = ids.BodyContext, Containers = [ids.Storey, ids.Storey],
            Placements = new([0, 0, 0, 2, 0, 0]), Items = map.RowIds.ToArray(), ItemOffsets = [0, 1, 2],
            ExtraRepresentations = [[axis], null],
        }).CreatedIds!.RowIds;
        var a = products[0];
        var b = products[1];
        var oldBody = Body(m, a);
        var definition = Link(m, a, 6);
        // Site shares the occurrence's definition. The other occurrence shares just its map.
        using (var tx = m.BeginTransaction())
        {
            tx.StageAttributes([new(ids.Site, 6, V.Reference(definition))]);
            tx.Publish();
        }
        var xyz = Array.ConvertAll(Points, x => (float)(3 * x));
        using (var tx = m.BeginTransaction())
        {
            var staged = tx.ReplaceBodies([ids.Site], xyz, Faces, [0, 4], [0, 4], [1]);
            check(!staged.RemovedIds.Contains(map.MapId), "shared map retained");
            tx.Publish();
        }
        check(Body(m, ids.Site) != oldBody && Body(m, a) == oldBody && Style(m, Item(m, ids.Site)) == style &&
            Item(m, b) == map.RowIds[1], "spatial product gets private body and mapped style");
        var first = m.ReplaceBodies([a], xyz, Faces, [0, 4], [0, 4], [1]);
        check(first.RemovedIds.Contains(map.RowIds[0]) && m.Find(map.MapId) != null, "other map occurrence stays live");
        check(Link(m, definition, 2, 1) == axis && Link(m, Link(m, Link(m, ids.Site, 6), 2, 1), 3, 0) == Link(m, axis, 3, 0),
            "private axis retained and shared axis copied with the same curve");
        var last = m.ReplaceBodies([b], xyz, Faces, [0, 4], [0, 4], [1]);
        check(last.RemovedIds.Contains(map.MapId) && Item(m, source) == original, "final map reclaimed, shared item retained");
    }
}
