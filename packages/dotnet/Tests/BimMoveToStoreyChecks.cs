namespace SlopIfc.Tests;

internal static partial class BimAuthoringChecks
{
    private static void MoveToStorey(Action<bool, string> check)
    {
        SplitContainment(check);
        using var model = Create(out var ids);
        var upper = model.CreateStorey(ids.Building, "Upper", 3).Id();
        var slab = model.CreateSlab(ids.Storey, [(0, 0), (2, 0), (2, 2), (0, 2)], 0.2, "Cover", baseZ: 0.9).Id();
        var guid = model.Find(slab)!.Value.GlobalId;
        var wall = model.CreateStraightWall(ids.Storey, (0, 0), (5, 0), 0.2, 3, "Wall").Id("wall_id");
        var door = model.PlaceHostedDoor(wall, 1, 0.9, 2.1, "Door");
        ulong[] roots = [wall, slab];

        void CheckSlab(IfcEditModel current, ulong storey, double worldZ)
        {
            var product = current.Find(slab)!.Value;
            var placement = current.Find(product.GetAttribute("ObjectPlacement").ReferenceId)!.Value;
            check(product.GlobalId == guid && placement.GetAttribute("PlacementRelTo").ReferenceId ==
                current.Find(storey)!.Value.GetAttribute("ObjectPlacement").ReferenceId, "cover identity and placement parent");
            var homes = new List<ulong>();
            foreach (var relation in current.QueryType("IfcRelContainedInSpatialStructure"))
            {
                var elements = relation.GetAttributes("RelatedElements");
                check(elements.Count > 0, "no empty containment");
                foreach (var element in elements)
                    if (element.ReferenceId == slab) homes.Add(relation.GetAttribute("RelatingStructure").ReferenceId);
            }
            check(homes.SequenceEqual([storey]), "one cover membership");
            var cover = current.RecognizeSlab(slab);
            check(cover.StoreyId == storey && Math.Abs(current.RecognizeStorey(storey).Elevation + cover.BaseZ - worldZ) < 1e-9,
                "cover world elevation");
        }

        var before = model.GetRevision();
        var moved = model.MoveToStorey(roots, upper, expectedRevision: before);
        check(moved.Mutation?.Revision == before + 1 && moved.Ids().SequenceEqual(roots),
            "one revision returns requested roots in order without hosted elements");
        CheckSlab(model, upper, 0.9);
        model.Undo();
        CheckSlab(model, ids.Storey, 0.9);

        var badKeep = Refused<IfcEditException>(model, () => model.MoveToStorey(roots, upper, keep: "floor"));
        check(badKeep.Code == IfcEditErrorCode.InvalidValue && badKeep.Message.Contains("move_to_storey.keep"),
            "native keep diagnostic");
        var badId = Refused<IfcEditException>(model, () => model.MoveToStorey([slab, 0], upper));
        check(badId.Code == IfcEditErrorCode.InvalidValue && badId.Message.Contains("move_to_storey.ids[1]"),
            "native indexed ID diagnostic");
        Refused<IfcEditException>(model, () => model.MoveToStorey([], upper));
        Refused<IfcEditException>(model, () => model.MoveToStorey([slab, slab], upper));
        Refused<IfcEditException>(model, () => model.MoveToStorey(roots, slab));
        Refused<IfcStaleRevisionException>(model, () => model.MoveToStorey(roots, upper, expectedRevision: before));
        Refused<OperationCanceledException>(model, () => model.MoveToStorey(roots, upper, cancellationToken: new(true)));
        CheckSlab(model, ids.Storey, 0.9);

        var lifted = model.MoveToStorey(roots, upper, keep: "height", randomBytes: new byte[16]);
        check(lifted.Ids().SequenceEqual(roots), "height keeps IDs in caller order");
        using var saved = Reopen(model);
        CheckSlab(saved, upper, 3.9);
        var hosted = saved.RecognizeHostedDoor(door.Id("door_id"));
        check(saved.RecognizeWall(wall).GetProperty("storey_id").GetUInt64() == upper &&
            hosted.WallId == wall && hosted.OpeningId == door.Id("opening_id"), "saved wall retains its door and opening");
    }

    private static void SplitContainment(Action<bool, string> check)
    {
        using var model = Create(out var ids);
        var upper = model.CreateStorey(ids.Building, "Upper", 3).Id();
        var slab = model.CreateSlab(ids.Storey, [(0, 0), (2, 0), (2, 2), (0, 2)], 0.2, "Cover").Id();
        var source = model.QueryType("IfcRelContainedInSpatialStructure").Single();
        using (var tx = model.BeginTransaction())
        {
            var other = tx.CreateNamed("IfcSlab", new Dictionary<string, IfcEditValue?> { ["GlobalId"] = IfcEditModel.GenerateGlobalId() });
            var members = IfcEditValue.List([IfcEditValue.Reference(slab), IfcEditValue.Reference(other)]);
            tx.StageAttributes([new IfcAttributeEdit(source.ExpressId, 4, members)]);
            tx.Publish();
        }
        var error = Refused<IfcEditException>(model, () => model.MoveToStorey([slab], upper, randomBytes: []));
        check(error.Code == IfcEditErrorCode.InsufficientEntropy && error.Details?.RequiredRandomBytes == 16,
            "splitting containment needs one GlobalId");
        byte[] seed = Enumerable.Range(0, 16).Select(i => (byte)i).ToArray();
        model.MoveToStorey([slab], upper, randomBytes: seed);
        var created = model.FindByGuid(IfcEditModel.GenerateGlobalId(seed));
        check(created?.GetAttribute("RelatingStructure").ReferenceId == upper, "new containment uses caller entropy");
    }
}
