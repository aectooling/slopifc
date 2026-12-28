using System.Text.Json;

namespace SlopIfc.Tests;

internal static partial class BimAuthoringChecks
{
    private static IfcEditModel Create(out IfcBootstrapIds ids) => IfcEditModel.Create(IfcEditSchema.Ifc4,
        new IfcBootstrapOptions("House") { Spatial = new("Site", "Building", "Ground") }, out ids);

    private static IfcEditModel Reopen(IfcEditModel model)
    {
        using var saved = model.SaveBuffered();
        return IfcEditModel.Open(saved.Bytes);
    }

    private static T Refused<T>(IfcEditModel model, Action action) where T : Exception
    {
        var revision = model.GetRevision();
        try { action(); }
        catch (T e) when (model.GetRevision() == revision) { return e; }
        throw new Exception($"Expected {typeof(T).Name} without publishing a BIM revision.");
    }

    private static bool Near(double actual, double expected) => Math.Abs(actual - expected) < 1e-8;

    internal static void Run(Action<bool, string> check)
    {
        Diagnostics(check);
        HostedOpenings(check);
        ShellAndJoins(check);
        GridAndCurtain(check);
        Assignments(check);
        MoveToStorey(check);
        MoveElements(check);
        Compatibility(check);
        CorridorJoints(check);
    }

    private static void CorridorJoints(Action<bool, string> check)
    {
        using var source = Create(out var ids);
        var facade = source.CreateStraightWall(ids.Storey, (0, 5.15), (9, 5.15), 0.3, 3, "Facade").Id("wall_id");
        var corridor = source.CreateStraightWall(ids.Storey, (0, -0.075), (9, -0.075), 0.15, 3, "Corridor").Id("wall_id");
        var partitions = new List<ulong>();
        foreach (var x in new[] { 2, 4, 6, 8 })
        {
            var p = source.CreateStraightWall(ids.Storey, (x, -0.075), (x, 5.15), 0.15, 3, $"Room {x}").Id("wall_id");
            source.JoinWalls(corridor, p, "t_butt");
            source.JoinWalls(facade, p, "t_butt");
            partitions.Add(p);
        }

        using var model = Reopen(source);
        void Partition(ulong id, double startY, bool joined = true)
        {
            var wall = model.RecognizeWall(id);
            check(Near(wall.GetProperty("start_local")[1].GetDouble(), startY) &&
                Near(wall.GetProperty("end_local")[1].GetDouble(), 5), "only the corridor end moves");
            check(model.RecognizeWallDetails(id).ConnectedWallIds.SequenceEqual(joined ? [facade, corridor] : [facade]),
                "the facade joint survives a corridor edit");
        }

        var revision = model.GetRevision();
        var moved = model.UpdateWall(corridor, (0, 0.525), (9, 0.525), joints: "keep", expectedRevision: revision);
        check(moved.Mutation?.Revision == revision + 1 && moved.Id("wall_id") == corridor &&
            moved.Id("opening_id") == 0 && moved.Id("window_id") == 0 && moved.Ids("changed").SequenceEqual(partitions) &&
            moved.Ids("parted_from").Count == 0 && moved.Ids("left_behind").Count == 0, "shorten four partitions in one edit");
        foreach (var p in partitions) Partition(p, 0.6);

        // The original CLR signature still uses the bounded extension distance.
        Func<ulong, IfcPlanPoint?, IfcPlanPoint?, double?, double?, double?, ulong?, CancellationToken, IfcBimResult>
            update = model.UpdateWall;
        var bounded = update(corridor, (0, -0.075), (9, -0.075), null, null, null, null, default);
        check(bounded.Ids("parted_from").SequenceEqual(partitions) && bounded.Ids("left_behind").Count == 0 &&
            bounded.Ids("changed").Count == 0, "the default cannot extend these partitions by 600 mm");
        foreach (var p in partitions) Partition(p, 0.6, false);
        model.Undo();
        foreach (var p in partitions) Partition(p, 0.6);
        var back = model.UpdateWall(corridor, (0, -0.075), (9, -0.075), joints: "keep");
        check(back.Ids("changed").SequenceEqual(partitions), "keep extends all four partitions");
        foreach (var p in partitions) Partition(p, 0);

        var parted = model.UpdateWall(corridor, joints: "part");
        check(parted.Ids("parted_from").SequenceEqual(partitions) && parted.Ids("left_behind").Count == 0 &&
            parted.Ids("changed").Count == 0, "part disconnects without moving the corridor");
        model.Undo();
        var invalid = Refused<IfcEditException>(model, () => model.UpdateWall(corridor, joints: "auto"));
        check(invalid.Code == IfcEditErrorCode.InvalidValue && invalid.Message.Contains("update_wall.joints") &&
            invalid.Message.Contains("keep, part"), "invalid joint policy reports the field and choices");

        var blocked = partitions[^1];
        model.PlaceHostedDoor(blocked, 0.1, 0.8, 2, "Door");
        var partial = model.UpdateWall(corridor, (0, 0.525), (9, 0.525), joints: "keep");
        check(partial.Ids("changed").SequenceEqual(partitions.SkipLast(1)) &&
            partial.Ids("left_behind").Single() == blocked && partial.Ids("parted_from").Single() == blocked,
            "a door prevents just its partition from following");
        Partition(blocked, 0, false);
        model.Undo();
        foreach (var p in partitions) Partition(p, 0);
    }

    private static void Diagnostics(Action<bool, string> check)
    {
        using var model = Create(out var ids);
        IfcEditException Failure(string command, object input, IfcEditErrorCode code, string path, string expected)
        {
            var json = JsonSerializer.Serialize(new { command, input });
            var e = Refused<IfcEditException>(model, () => model.ExecuteBimCommand(json));
            check(e.Code == code && e.Message.Contains(path) && e.Message.Contains(expected), e.Message);
            return e;
        }

        const string wall = "create_straight_wall";
        var fields = new Dictionary<string, object?> {
            ["storey_id"] = ids.Storey, ["start"] = new[] { 0, 0 }, ["end"] = new[] { 5, 0 },
            ["base_z"] = 0, ["height"] = 3, ["name"] = "Wall",
        };
        Failure(wall, fields, IfcEditErrorCode.InvalidValue, "create_straight_wall.thickness", "number");
        fields["thickness"] = 0.2;
        Failure(wall, new Dictionary<string, object?>(fields) { ["storey_id"] = null },
            IfcEditErrorCode.InvalidValue, "create_straight_wall.storey_id", "positive entity ID");
        Failure(wall, new Dictionary<string, object?>(fields) { ["height"] = -1 },
            IfcEditErrorCode.InvalidArgument, "create_straight_wall.height", "positive");
        Failure(wall, new Dictionary<string, object?>(fields) { ["bodyRgba"] = "unused" },
            IfcEditErrorCode.InvalidValue, "create_straight_wall.bodyRgba", "body_rgba");

        const string curtain = "create_curtain_wall";
        var front = new {
            storey_id = ids.Storey, start = new[] { 0, 0 }, end = new[] { 6, 0 }, base_z = 0,
            height = 3.6, columns = 4, rows = 2, mullion_width = 0.08, mullion_depth = 0.15,
            transom_height = 0.06, panel_thickness = 0.4, name = "Front", random_bytes = "",
        };
        Failure(curtain, front with { columns = 65 }, IfcEditErrorCode.InvalidArgument,
            "create_curtain_wall.columns", "1 to 64");
        Failure(curtain, front with { mullion_width = 2 }, IfcEditErrorCode.InvalidArgument,
            "create_curtain_wall.mullion_width", "bay widths");
        var entropy = Failure(curtain, front, IfcEditErrorCode.InsufficientEntropy,
            "create_curtain_wall.random_bytes", "at least 448 random bytes");
        check(entropy.Details?.RequiredRandomBytes == 448, "retain structured entropy requirement");
    }

    private static void HostedOpenings(Action<bool, string> check)
    {
        using var source = Create(out var ids);
        var wall = source.CreateStraightWall(ids.Storey, (0, 0), (6, 0), 0.2, 3, "Wall",
            bodyRgba: [0.7, 0.2, 0.1, 1], bodyStyleName: "Brick").Id("wall_id");
        var placed = source.PlaceHostedDoor(wall, 0.5, 0.9, 2.1, "D1");
        var door = placed.Id("door_id");
        var window = source.PlaceHostedWindow(wall, 3, 0.9, 1.2, 1.2, "W1").Id("window_id");

        using var model = Reopen(source);
        var revision = model.GetRevision();
        var before = model.RecognizeHostedDoor(door);
        check(before.Revision == revision && before.DoorId == door && before.WallId == wall &&
            before.OpeningId == placed.Id("opening_id") && Near(before.Width, 0.9), "recognize the saved door");
        var changed = model.UpdateHostedDoor(door, width: 1.0, expectedRevision: before.Revision);
        check(changed.Mutation?.Revision == revision + 1 && changed.Id("door_id") == door &&
            changed.Id("window_id") == door && changed.Id("opening_id") == before.OpeningId, "one revision keeps door and opening");
        var widened = model.RecognizeHostedDoor(door, expectedRevision: revision + 1);
        check(widened.Revision == revision + 1 && model.GetRevision() == widened.Revision &&
            Near(widened.Width, 1) && Near(before.Width, 0.9) && widened.Output.GetProperty("window_id").GetUInt64() == door,
            "recognition captures the queried revision and original JSON without modifying the model");
        Refused<IfcStaleRevisionException>(model, () => model.UpdateWall(wall, thickness: 0.4, expectedRevision: revision));
        Refused<IfcStaleRevisionException>(model, () => model.RecognizeHostedDoor(door, expectedRevision: revision));
        var cancelled = new CancellationToken(true);
        Refused<OperationCanceledException>(model, () => model.UpdateHostedDoor(door, width: 1.1, cancellationToken: cancelled));
        Refused<OperationCanceledException>(model, () => model.RecognizeHostedWindow(window, cancellationToken: cancelled));
        Refused<IfcEditException>(model, () => model.UpdateHostedWindow(window, width: 0));
        Refused<IfcEditException>(model, () => model.RecognizeHostedDoor(window));
        check(model.UpdateHostedDoor(door, offsetAlongWall: 1).Id("door_id") == door, "move the widened door");
        check(model.UpdateHostedWindow(window, sillHeight: 0, height: 1.5).Id("window_id") == window, "zero sill is explicit");
        check(model.UpdateWall(wall, thickness: 0.3).Id("wall_id") == wall, "thicken the host");

        using var saved = Reopen(model);
        var d = saved.RecognizeHostedDoor(door);
        var w = saved.RecognizeHostedWindow(window);
        JsonElement host = saved.RecognizeWall(wall);
        check(Near(d.Width, 1) && Near(d.Height, 2.1) && Near(d.OffsetAlongWall, 1) && d.OpeningId == before.OpeningId &&
            Near(d.SillHeight, 0) && d.WallId == wall, "door edit survives host reshape and reopen");
        check(w.WindowId == window && w.WallId == wall && w.SillHeight == 0 && Near(w.Height, 1.5) &&
            Near(w.Width, 1.2) && Near(w.OffsetAlongWall, 3), "window retains omitted dimensions");
        check(Near(host.GetProperty("thickness").GetDouble(), 0.3) && Near(host.GetProperty("length").GetDouble(), 6) &&
            host.GetProperty("opening_ids").GetArrayLength() == 2, "original wall query and both openings");
        check(saved.QueryType("IfcSurfaceStyle").Any(s => s.GetAttribute("Name").Text == "Brick"), "named wall style");
    }

    private static void ShellAndJoins(Action<bool, string> check)
    {
        using var source = Create(out var ids);
        IfcPlanPoint[] outline = [(0, 0), (6, 0), (6, 4), (0, 4)];
        IfcPlanPoint[] hole = [(1, 1), (1, 2), (2, 2), (2, 1)];
        double[] color = [0.7, 0.6, 0.5, 1];
        var upper = source.CreateStorey(ids.Building, "Upper", 3);
        var slab = source.CreateSlab(ids.Storey, outline, 0.2, "Floor", -0.2, bodyRgba: color, bodyStyleName: "Concrete");
        var room = source.CreateSpace(ids.Storey, outline, 2.6, "Office", bodyRgba: color, bodyStyleName: "Zone");
        var roof = source.CreateRoof(ids.Storey, outline, 3, 0.2, "Roof", 0.3, bodyRgba: color, bodyStyleName: "Tile");
        var gable = source.CreateGableRoof(ids.Storey, (-0.5, 2), (6.5, 2), 5, 2.4, 0.22, 0.5, "Gable",
            bodyRgba: color, bodyStyleName: "Slate");
        check(roof.Id("roof_id") == roof.Id() && room.Id("space_id") == room.Id() &&
            slab.Id("slab_id") == slab.Id() && upper.Id("storey_id") == upper.Id(), "single ID aliases for creation");
        Refused<KeyNotFoundException>(source, () => room.Id("roof_id"));
        Refused<IfcEditException>(source, () => source.CreateRoof(ids.Storey, outline, 3, 0.2, "Bad", bodyStyleName: "No color"));
        var a = source.CreateStraightWall(ids.Storey, (0, 0), (6, 0), 0.2, 4.5, "A").Id("wall_id");
        var b = source.CreateStraightWall(ids.Storey, (6, 0), (6, 4), 0.3, 4.5, "B").Id("wall_id");
        var join = source.JoinWalls(a, b);
        check(join.Id("wall_a_id") == a && join.Id("wall_b_id") == b && join.Id("connection_id") == join.Id("window_id"),
            "join names and original wire fields");
        check(source.ClipWallToRoof(a, gable.Id("roof_id")).Id("wall_id") == a, "clip returns the wall");

        using var model = Reopen(source);
        var ends = model.RecognizeWallDetails(a);
        check(ends.WallId == a && ends.ConnectedWallIds.Single() == b && ends.SafeEndX < 6 && ends.ClipCount == 1,
            "saved wall connection and roof clip");
        check(model.UnclipWall(a).Id("wall_id") == a && model.UnjoinWall(a).Id("wall_id") == a, "reverse both wall operations");
        check(model.UpdateStorey(upper.Id(), elevation: 3.5).Id("storey_id") == upper.Id(), "storey update ID");
        check(model.AddSlabVoid(slab.Id(), hole).Id("slab_id") == slab.Id() &&
            model.UpdateSlab(slab.Id(), thickness: 0.25).Id("slab_id") == slab.Id(), "void and slab update IDs");
        check(model.UpdateSpace(room.Id(), longName: "East office", height: 2.8).Id("space_id") == room.Id(), "space update ID");
        check(model.UpdateRoof(roof.Id(), pitchRadians: 0.4, slopeDirection: (0, 1)).Id("roof_id") == roof.Id(), "roof update ID");
        var changed = model.UpdateGableRoof(gable.Id("roof_id"), thickness: 0.25);
        check(changed.Id("roof_id") == gable.Id("roof_id") && changed.Id("slab1_id") == gable.Id("slab1_id") &&
            changed.Id("slab2_id") == gable.Id("slab2_id"), "gable update keeps both slab IDs");

        using var saved = Reopen(model);
        var details = saved.RecognizeWallDetails(a);
        check(details.ClipCount == 0 && details.ConnectedWallIds.Count == 0 && details.EndSkew == 0 &&
            saved.RecognizeWallDetails(b).ConnectedWallIds.Count == 0, "unclip and unjoin survive reopening");
        var level = saved.RecognizeStorey(upper.Id());
        check(level.BuildingId == ids.Building && level.Name == "Upper" && Near(level.Elevation, 3.5), "updated elevation");
        var floor = saved.RecognizeSlab(slab.Id());
        check(Near(floor.Thickness, 0.25) && Near(floor.BaseZ, -0.2) && floor.Outline.SequenceEqual(outline) &&
            floor.Voids.Single().SequenceEqual(hole), "omitted voids preserved");
        IfcPlanPoint[] replacement = [(3, 1), (3, 2), (4, 2), (4, 1)];
        saved.UpdateSlab(slab.Id(), outline: floor.Outline, voids: [replacement], baseZ: 0);
        var replaced = saved.RecognizeSlab(slab.Id());
        check(replaced.BaseZ == 0 && replaced.Voids.Single().SequenceEqual(replacement), "replace all holes and reset elevation");
        saved.UpdateSlab(slab.Id(), voids: []);
        check(saved.RecognizeSlab(slab.Id()).Voids.Count == 0, "empty void list clears holes");
        saved.Undo();
        check(saved.RecognizeSlab(slab.Id()).Voids.Single().SequenceEqual(replacement), "undo restores the hole");
        var space = saved.RecognizeSpace(room.Id());
        check(space.Name == "Office" && space.LongName == "East office" && Near(space.Height, 2.8) &&
            space.Outline.SequenceEqual(outline), "space dimensions and names");
        var top = saved.RecognizeRoof(roof.Id());
        check(Near(top.EaveZ, 3) && Near(top.PitchRadians, 0.4) && Near(top.SlopeDirection.Y, 1) &&
            Near(top.Thickness, 0.2), "mono-pitched roof");
        var pitched = saved.RecognizeGableRoof(gable.Id("slab1_id"));
        check(pitched.RoofId == gable.Id("roof_id") && Near(pitched.Thickness, 0.25) && Near(pitched.Span, 5) &&
            pitched.SlabIds.SequenceEqual([gable.Id("slab1_id"), gable.Id("slab2_id")]), "gable recognized from its slab");
        var names = saved.QueryType("IfcSurfaceStyle").Select(s => s.GetAttribute("Name").Text).ToHashSet();
        check(names.IsSupersetOf(["Concrete", "Zone", "Tile", "Slate"]), "named styles on all shell builders");
        var raw = saved.ExecuteBimCommand(JsonSerializer.Serialize(new
        {
            command = "update_space", input = new { space_id = room.Id(), name = "Raw" },
        }));
        check(raw.Output.GetProperty("id").GetUInt64() == room.Id() && raw.Id("space_id") == room.Id() &&
            saved.RecognizeSpace(room.Id()).Name == "Raw", "raw commands retain native fields and gain aliases");
    }

    private static void GridAndCurtain(Action<bool, string> check)
    {
        using var source = Create(out var ids);
        byte[] entropy = Enumerable.Range(0, 32).Select(i => (byte)i).ToArray();
        var grid = source.CreateGrid(ids.Storey, "Grid", [new("A", (0, 0), (0, 3))], [new("1", (0, 0), (6, 0))],
            elevation: 0.5, randomBytes: entropy);
        var gridId = grid.Id("grid_id");
        check(source.FindByGuid(IfcEditModel.GenerateGlobalId(entropy.AsSpan(0, 16)))?.ExpressId == gridId,
            "grid honors caller entropy");
        var u = grid.Output.GetProperty("u_axis_ids")[0].GetUInt64();
        var v = grid.Output.GetProperty("v_axis_ids")[0].GetUInt64();
        byte[] bayEntropy = Enumerable.Range(0, 16 * 16).Select(i => (byte)(255 - i)).ToArray();
        var curtain = source.CreateCurtainWall(ids.Storey, (0, 0), (4, 0), 3, 2, 2, 0.06, 0.1, 0.05, 0.02, "Bay",
            frameRgba: [0.1, 0.2, 0.3, 1], glassRgba: [0.5, 0.7, 0.9, 0.4], randomBytes: bayEntropy);
        var bayId = curtain.Id("curtain_wall_id");
        check(source.FindByGuid(IfcEditModel.GenerateGlobalId(bayEntropy.AsSpan(0, 16)))?.ExpressId == bayId,
            "curtain wall honors caller entropy");

        using var model = Reopen(source);
        Refused<IfcEditException>(model, () => model.UpdateGrid(gridId, name: "Rejected", uAxes: []));
        check(model.RecognizeGrid(gridId).Name == "Grid", "bad axis list rolls back rename");
        var axes = model.UpdateGrid(gridId, elevation: 0, uAxes: [new("A2", (1, 0), (1, 4), u), new("B", (3, 0), (3, 4))]);
        check(axes.Id("grid_id") == gridId && axes.Output.GetProperty("u_axis_ids")[0].GetUInt64() == u, "reuse a grid axis");
        var failure = Refused<IfcEditException>(model, () => model.UpdateCurtainWall(bayId, columns: 3, randomBytes: []));
        check(failure.Code == IfcEditErrorCode.InsufficientEntropy && failure.Details?.RequiredRandomBytes == 96 &&
            model.RecognizeCurtainWall(bayId).Columns == 2, "explicit short entropy is refused without resizing");
        var grown = model.UpdateCurtainWall(bayId, columns: 3, height: 3.5);
        check(grown.Id("curtain_wall_id") == bayId && grown.Output.GetProperty("plate_ids").GetArrayLength() == 6,
            "omitting entropy permits curtain wall growth");

        using var saved = Reopen(model);
        var plan = saved.RecognizeGrid(gridId);
        check(plan.ContainerId == ids.Storey && plan.Elevation == 0 && plan.UAxes.Count == 2 &&
            plan.UAxes[0] == new IfcRecognizedGridAxis(u, "A2", (1, 0), (1, 4)) &&
            plan.UAxes[1].AxisId != u && plan.VAxes.Single().AxisId == v, "changed U axes and preserved V axes");
        var bay = saved.RecognizeCurtainWall(bayId);
        check(bay.Columns == 3 && bay.Rows == 2 && Near(bay.Height, 3.5) && Near(bay.Length, 4) &&
            Near(bay.PanelThickness, 0.02) && bay.PlateIds.Count == 6 && bay.MemberIds.Count == 13 &&
            saved.RecognizeCurtainWall(bay.PlateIds[0]).CurtainWallId == bayId, "recognize saved curtain and parts");
    }

    private static void Compatibility(Action<bool, string> check)
    {
        // Method group conversions require the old CLR signatures, including optional trailing arguments.
        using var model = Create(out var ids);
        Func<ulong, IfcPlanPoint, IfcPlanPoint, double, double, string, double, string, byte[]?, ulong?, CancellationToken,
            double[]?, IfcBimResult> wall = model.CreateStraightWall;
        Func<ulong, IReadOnlyList<IfcPlanPoint>, double, string, double, IReadOnlyList<IReadOnlyList<IfcPlanPoint>>?,
            byte[]?, ulong?, CancellationToken, double[]?, IfcSlabType, IfcBimResult> slab = model.CreateSlab;
        Func<ulong, IReadOnlyList<IfcPlanPoint>, double, double, string, double, IfcPlanPoint?, byte[]?, ulong?,
            CancellationToken, double[]?, IfcBimResult> roof = model.CreateRoof;
        Func<ulong, IfcPlanPoint, IfcPlanPoint, double, double, double, double, string, byte[]?, ulong?, CancellationToken,
            double[]?, IfcBimResult> gable = model.CreateGableRoof;
        Func<ulong, IReadOnlyList<IfcPlanPoint>, double, string, string?, double, byte[]?, ulong?, CancellationToken,
            double[]?, IfcBimResult> space = model.CreateSpace;
        IfcPlanPoint[] outline = [(0, 0), (4, 0), (4, 3), (0, 3)];
        check(wall(ids.Storey, (0, 0), (4, 0), 0.2, 3, "A", 0, "center", null, null, default, null).Id("wall_id") > 0 &&
            slab(ids.Storey, outline, 0.2, "S", 0, null, null, null, default, null, IfcSlabType.Landing).Id() > 0 &&
            roof(ids.Storey, outline, 3, 0.2, "R", 0, null, null, null, default, null).Id() > 0 &&
            gable(ids.Storey, (0, 2), (4, 2), 5, 3, 0.2, 0.5, "G", null, null, default, null).Id("roof_id") > 0 &&
            space(ids.Storey, outline, 3, "Room", null, 0, null, null, default, null).Id() > 0, "pre-style CLR overloads");
    }
}
