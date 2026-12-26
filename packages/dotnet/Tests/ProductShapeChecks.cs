using static SlopIfc.IfcEditValue;

namespace SlopIfc.Tests;

internal static class ProductShapeChecks
{
    internal static void Run(Action<bool, string> check)
    {
        foreach (var schema in new[] { IfcEditSchema.Ifc4, IfcEditSchema.Ifc4X3 })
        {
            using var model = IfcEditModel.Create(schema,
                new IfcBootstrapOptions("Panels") { Spatial = new("Site", "Building", "Ground") }, out var seed);
            string[] guids = ["000000000000000000000A", "000000000000000000000B"];
            ulong shape;
            IfcCreatedIds panels;
            using (var tx = model.BeginTransaction())
            {
                var solid = tx.AddSweptSolids(new()
                {
                    ProfileKinds = [IfcProfileKind.Rectangle], ProfileParameters = [1, 1, 0, 0],
                    SweepKinds = [IfcSweepKind.Extrusion], Placements = new([0, 0, 0]),
                    Directions = [0, 0, 1], DepthsOrAngles = [0.03],
                }).RowIds.Single();
                var body = tx.CreateTyped("IfcShapeRepresentation",
                    [Reference(seed.BodyContext), "Body", "SweptSolid", List([Reference(solid)])]);
                shape = tx.CreateTyped("IfcProductDefinitionShape", [null, null, List([Reference(body)])]);
                panels = tx.AddProducts(new()
                {
                    TypeNames = ["IfcCovering", "IfcCovering"], Tags = ["L", "R"], GlobalIds = guids,
                    PredefinedTypes = ["FLOORING", "FLOORING"], Containers = [seed.Storey, seed.Storey],
                    Placements = new([0, 0, 0, 3, 0, 0]), Shapes = [shape, shape],
                });
                tx.Publish();
            }
            check(panels.RecordCount == 9 && panels.PlacementIds.Distinct().Count() == 2,
                "two products with separate placements and one containment");
            using var saved = model.SaveBuffered();
            using var reopened = IfcEditModel.Open(saved.Bytes);
            for (int i = 0; i < 2; i++)
            {
                var panel = reopened.Find(panels.RowIds[i])!.Value;
                check(panel.GlobalId == guids[i] && panel.GetAttribute("Tag").Text == (i == 0 ? "L" : "R") &&
                    panel.GetAttribute("Representation").ReferenceId == shape &&
                    panel.GetAttribute("ObjectPlacement").ReferenceId == panels.PlacementIds[i],
                    "shared shape preserves occurrence attributes and placements");
            }
            using (var geometry = reopened.PrepareGeometry())
            {
                var snapshot = geometry.CopySnapshot();
                float PositionX(ulong id)
                {
                    int instance = Array.FindIndex(snapshot.InstanceEntityIndices, index => snapshot.EntityExpressIds[index] == id);
                    return snapshot.InstanceMatrices[16 * instance + 12];
                }
                check(Math.Abs(PositionX(panels.RowIds[1]) - PositionX(panels.RowIds[0]) - 3) < 1e-5,
                    "shared geometry is drawn at both placements");
            }
            reopened.RemoveProducts([panels.RowIds[0]]);
            using (var geometry = reopened.PrepareGeometry())
            {
                var snapshot = geometry.CopySnapshot();
                check(reopened.Find(panels.RowIds[0]) == null && reopened.Find(shape) != null &&
                    snapshot.InstanceEntityIndices.Any(index => snapshot.EntityExpressIds[index] == panels.RowIds[1]),
                    "removing one panel leaves its sibling renderable");
            }

            var third = reopened.AddProducts(new()
            {
                Kinds = [IfcProductKind.Covering], Placements = new([6, 0, 0]), Containers = [seed.Storey],
                Shapes = [shape], BodyContext = seed.BodyContext,
            }).CreatedIds!;
            check(third.RecordCount == 5 && reopened.Find(third.RowIds.Single())!.Value.GetAttribute("Representation").ReferenceId == shape,
                "immediate kind-only builder reuses a committed definition");
            var before = reopened.GetRevision();
            foreach (var bad in new ulong[] { 0, seed.BodyContext, 999999 })
            {
                using var tx = reopened.BeginTransaction();
                var staged = tx.CreateTyped("IfcMaterial", ["Temporary", null, null]);
                try
                {
                    tx.AddProducts(new()
                    {
                        Kinds = [0, 0], Containers = [seed.Storey, seed.Storey], Placements = new([0, 0, 0, 1, 0, 0]),
                        Shapes = [shape, bad],
                    });
                    check(false, "invalid shape must fail");
                }
                catch (IfcEditException e)
                {
                    check(e.Code == IfcEditErrorCode.InvalidColumns && e.Details is { Column: "shapes", RequestIndex: 1 } &&
                        reopened.Find(staged) == null && reopened.GetRevision() == before, "invalid shape row aborts transaction");
                }
            }
            try
            {
                reopened.AddProducts(new()
                {
                    Kinds = [0], Containers = [seed.Storey], Placements = new([0, 0, 0]),
                    Shapes = [shape], GlobalIds = [guids[1]],
                });
                check(false, "shared shapes must still check GlobalIds");
            }
            catch (IfcEditException e)
            {
                check(e.Code == IfcEditErrorCode.DuplicateGlobalId && reopened.GetRevision() == before,
                    "duplicate occurrence GlobalId rejected");
            }
            foreach (var conflict in new[] { "items", "offsets", "extras" })
            {
                try
                {
                    reopened.AddProducts(new()
                    {
                        Shapes = [shape], Items = conflict == "items" ? [shape] : [],
                        ItemOffsets = conflict == "offsets" ? [0, 0] : [],
                        ExtraRepresentations = conflict == "extras" ? [[shape]] : null,
                    });
                    check(false, "conflicting shape columns must fail");
                }
                catch (ArgumentException) { check(reopened.GetRevision() == before, "conflict left revision unchanged"); }
            }
        }
    }
}
