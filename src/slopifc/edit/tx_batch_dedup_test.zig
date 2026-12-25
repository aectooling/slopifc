//! Regression and soundness tests for transaction-scoped authoring intern
//! deduplication across unrelated edits, targeted invalidation, rollback,
//! undo/redo, OOM handling, and O(1) mutation scaling (#336).
const std = @import("std");
const t = std.testing;
const authoring = @import("authoring.zig");
const c = @import("construct.zig");
const ctx = @import("authoring_context.zig");
const edit = @import("overlay.zig");
const intern = @import("authoring_intern.zig");
const mapped = @import("mapped_items.zig");
const parser = @import("../parser/parser.zig");
const products = @import("products.zig");
const writer = @import("writer.zig");
const Schema = @import("../schema/metadata.zig").Schema;

const spatial: authoring.Spatial = .{ .site = "Campus", .building = "Studio", .storey = "Ground" };
const owner: authoring.Owner = .{
    .person = "Ada",
    .organization = "Studio",
    .application = "Authoring test",
    .application_identifier = "slopifc-test",
    .application_version = "1.0",
    .timestamp = 0,
};

fn seededBytes() [112]u8 {
    var state: u32 = 0x5eed;
    var bytes: [112]u8 = undefined;
    for (&bytes) |*byte| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        byte.* = @truncate(state);
    }
    return bytes;
}

fn countType(o: *const edit.EditOverlay, base: edit.Base, type_name: []const u8) usize {
    const type_id = base.schema.entityIndex(type_name).?;
    var count: usize = 0;
    for (0..o.slotHighWater()) |slot| {
        const st = o.state(base, @intCast(slot));
        if (st == .record and st.record.type_id == type_id) count += 1;
    }
    return count;
}

fn simpleSwept(n: comptime_int) struct {
    profile_kinds: [n]@import("swept_solids.zig").ProfileKind,
    profile_parameters: [n][4]f64,
    positions: [n][3]f64,
    kinds: [n]@import("swept_solids.zig").SweepKind,
    directions: [n][3]f64,
    depths: [n]f64,

    fn columns(self: *const @This()) authoring.SweptSolidColumns {
        return .{
            .profile_kinds = &self.profile_kinds,
            .profile_parameters = &self.profile_parameters,
            .placements = .{ .positions = &self.positions },
            .kinds = &self.kinds,
            .directions = &self.directions,
            .depths_or_angles = &self.depths,
        };
    }
} {
    return .{
        .profile_kinds = @splat(.rectangle),
        .profile_parameters = @splat(.{ 2.0, 1.0, 0, 0 }),
        .positions = @splat(.{ 0, 0, 0 }),
        .kinds = @splat(.extrusion),
        .directions = @splat(.{ 0, 0, 1 }),
        .depths = @splat(3.0),
    };
}

test "unrelated attribute edits before or after batches preserve intern dedup and IDs (#336)" {
    const Mode = enum { separate, tx_never, tx_before, tx_after };

    const run = struct {
        fn exec(mode: Mode, batches: usize) !struct {
            dirs: usize,
            pts: usize,
            solid_ids: []u64,
            bytes: []u8,
        } {
            const swept_data = simpleSwept(2);
            var store = try authoring.emptyStore(t.allocator, .ifc4x3_add2);
            defer store.deinit();
            const base: edit.Base = .{ .store = &store, .schema = .ifc4x3_add2 };
            var o = edit.EditOverlay.init(t.allocator, 0);
            defer o.deinit();

            try o.begin();
            const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P" }, seededBytes()[0..16]);
            _ = try o.commit(base);

            var all_ids = try t.allocator.alloc(u64, batches * 2);
            errdefer t.allocator.free(all_ids);
            var metrics: c.Metrics = .{};

            switch (mode) {
                .separate => {
                    try o.begin();
                    try o.setAttribute(base, boot.project, 3, .{ .string = "a description" });
                    _ = try o.commit(base);
                    for (0..batches) |b| {
                        try o.begin();
                        try authoring.addSweptSolids(&o, base, swept_data.columns(), all_ids[b * 2 ..][0..2], &metrics, null);
                        _ = try o.commit(base);
                    }
                },
                .tx_never, .tx_before, .tx_after => {
                    try o.begin();
                    o.composeBuilders();
                    if (mode == .tx_before) {
                        try o.setAttribute(base, boot.project, 3, .{ .string = "a description" });
                    }
                    for (0..batches) |b| {
                        try authoring.addSweptSolids(&o, base, swept_data.columns(), all_ids[b * 2 ..][0..2], &metrics, null);
                        _ = try o.finishStagedBuilder(base);
                        if (mode == .tx_after and b == 0) {
                            try o.setAttribute(base, boot.project, 3, .{ .string = "a description" });
                        }
                    }
                    _ = try o.commit(base);
                },
            }

            const saved = try writer.buffered(t.allocator, base, &o);
            return .{
                .dirs = countType(&o, base, "IFCDIRECTION"),
                .pts = countType(&o, base, "IFCCARTESIANPOINT"),
                .solid_ids = all_ids,
                .bytes = saved.bytes,
            };
        }
    }.exec;

    for ([_]usize{ 2, 20 }) |batches| {
        const separate = try run(.separate, batches);
        defer t.allocator.free(separate.solid_ids);
        defer t.allocator.free(separate.bytes);

        const never = try run(.tx_never, batches);
        defer t.allocator.free(never.solid_ids);
        defer t.allocator.free(never.bytes);

        const before = try run(.tx_before, batches);
        defer t.allocator.free(before.solid_ids);
        defer t.allocator.free(before.bytes);

        const after = try run(.tx_after, batches);
        defer t.allocator.free(after.solid_ids);
        defer t.allocator.free(after.bytes);

        try t.expectEqual(separate.dirs, never.dirs);
        try t.expectEqual(separate.pts, never.pts);
        try t.expectEqual(separate.dirs, before.dirs);
        try t.expectEqual(separate.pts, before.pts);
        try t.expectEqual(separate.dirs, after.dirs);
        try t.expectEqual(separate.pts, after.pts);

        // Identical entity IDs across separate transactions vs single transaction!
        try t.expectEqualSlices(u64, separate.solid_ids, never.solid_ids);
        try t.expectEqualSlices(u64, separate.solid_ids, before.solid_ids);
        try t.expectEqualSlices(u64, separate.solid_ids, after.solid_ids);
        try t.expectEqualStrings(separate.bytes, before.bytes);
        try t.expectEqualStrings(separate.bytes, after.bytes);
        // `never` differs from `before`/`after` solely by the unset project description attribute.
        try t.expect(std.mem.indexOf(u8, before.bytes, "'a description'") != null);
        try t.expect(std.mem.indexOf(u8, never.bytes, "'a description'") == null);
        const without_desc = try std.mem.replaceOwned(u8, t.allocator, before.bytes, "'a description'", "$");
        defer t.allocator.free(without_desc);
        try t.expectEqualStrings(without_desc, never.bytes);
    }
}

test "mutating committed or staged cached point/direction evicts only that entry" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial, .owner = owner }, &seededBytes());
    _ = try o.commit(base);

    const swept_data = simpleSwept(1);
    var metrics: c.Metrics = .{};
    var id1: [1]u64 = undefined;
    try o.begin();
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id1, &metrics, null);
    _ = try o.commit(base);

    const dir_key = c.Key.reals(.direction, &.{ 0, 0, 1 });
    const pt_key = c.Key.reals(.point3, &.{ 0, 0, 0 });
    const committed_dir = o.authoring_interns.get(dir_key).?;
    const committed_pt = o.authoring_interns.get(pt_key).?;

    // Mutate committed direction mid-transaction; point must STILL be reused,
    // direction must NOT be reused, and a 2nd batch in the same tx must reuse the new direction!
    try o.begin();
    o.composeBuilders();
    try o.setAttribute(base, boot.project, 3, .{ .string = "desc" });
    try o.setAttribute(base, committed_dir.id, 0, .{ .list = &.{ .{ .real64 = 1 }, .{ .real64 = 0 }, .{ .real64 = 0 } } });

    var id2: [1]u64 = undefined;
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id2, &metrics, null);
    _ = try o.finishStagedBuilder(base);

    var id3: [1]u64 = undefined;
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id3, &metrics, null);
    _ = try o.finishStagedBuilder(base);

    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = scratch.allocator() };

    const dir2 = try g.link(id2[0], 2);
    const dir3 = try g.link(id3[0], 2);
    const pt2 = try g.link(try g.link(id2[0], 1), 0);
    const pt3 = try g.link(try g.link(id3[0], 1), 0);

    try t.expect(dir2 != committed_dir.id);
    try t.expectEqual(dir2, dir3);
    try t.expectEqual([3]f64{ 0, 0, 1 }, try g.vector(dir2, "IFCDIRECTION"));
    // Unrelated committed point was NOT invalidated!
    try t.expectEqual(committed_pt.id, pt2);
    try t.expectEqual(committed_pt.id, pt3);

    // Now mutate the NEWLY STAGED direction `dir2` inside the same transaction!
    try o.setAttribute(base, dir2, 0, .{ .list = &.{ .{ .real64 = 0 }, .{ .real64 = 1 }, .{ .real64 = 0 } } });

    var id4: [1]u64 = undefined;
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id4, &metrics, null);
    _ = try o.finishStagedBuilder(base);

    const dir4 = try g.link(id4[0], 2);
    try t.expect(dir4 != committed_dir.id);
    try t.expect(dir4 != dir2);
    try t.expectEqual([3]f64{ 0, 0, 1 }, try g.vector(dir4, "IFCDIRECTION"));

    // Commit and verify the committed cache now points to dir4 (and still committed_pt).
    _ = try o.commit(base);
    try t.expectEqual(dir4, o.authoring_interns.get(dir_key).?.id);
    try t.expectEqual(committed_pt.id, o.authoring_interns.get(pt_key).?.id);

    // Next transaction reuses dir4 and committed_pt.
    var id5: [1]u64 = undefined;
    try o.begin();
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id5, &metrics, null);
    _ = try o.commit(base);
    try t.expectEqual(dir4, try g.link(id5[0], 2));
    try t.expectEqual(committed_pt.id, try g.link(try g.link(id5[0], 1), 0));
}

test "deleting committed or staged cached direction/point forces clean re-creation" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();

    try o.begin();
    _ = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, &seededBytes());
    _ = try o.commit(base);

    const swept_data = simpleSwept(1);
    var metrics: c.Metrics = .{};
    var id1: [1]u64 = undefined;
    try o.begin();
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id1, &metrics, null);
    _ = try o.commit(base);

    const dir_key = c.Key.reals(.direction, &.{ 0, 0, 1 });
    const pt_key = c.Key.reals(.point3, &.{ 0, 0, 0 });
    const dir1 = o.authoring_interns.get(dir_key).?;
    const pt1 = o.authoring_interns.get(pt_key).?;
    const axis1 = o.authoring_interns.get(c.Key.refs(.axis3, .{ pt1.id, 0, 0 })).?;
    const solid1_row = o.appendedRow(id1[0]).?;

    // Delete committed solid, axis, point, and direction mid-transaction, then add a new batch.
    try o.begin();
    o.composeBuilders();
    try o.delete(base, solid1_row);
    try o.delete(base, axis1.row);
    try o.delete(base, pt1.row);
    try o.delete(base, dir1.row);

    var id2: [1]u64 = undefined;
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id2, &metrics, null);
    _ = try o.finishStagedBuilder(base);

    const dir2 = o.lookupIntern(base, dir_key).?;
    const pt2 = o.lookupIntern(base, pt_key).?;
    try t.expect(dir2.id != dir1.id);
    try t.expect(pt2.id != pt1.id);

    // Now delete the staged solid/axis/point/direction inside the SAME transaction!
    const axis2 = o.lookupIntern(base, c.Key.refs(.axis3, .{ pt2.id, 0, 0 })).?;
    const solid2_row = o.pending.?.created_by_id.get(id2[0]).?;
    try o.delete(base, solid2_row);
    try o.delete(base, axis2.row);
    try o.delete(base, pt2.row);
    try o.delete(base, dir2.row);

    var id3: [1]u64 = undefined;
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id3, &metrics, null);
    _ = try o.finishStagedBuilder(base);

    const dir3 = o.lookupIntern(base, dir_key).?;
    const pt3 = o.lookupIntern(base, pt_key).?;
    try t.expect(dir3.id != dir1.id and dir3.id != dir2.id);
    try t.expect(pt3.id != pt1.id and pt3.id != pt2.id);

    _ = try o.commit(base);

    // Saved STEP file must reparse cleanly with zero dangling references.
    const saved = try writer.buffered(t.allocator, base, &o);
    defer t.allocator.free(saved.bytes);
    var file = parser.IfcFile.init(t.allocator, "deleted-intern.ifc");
    defer file.deinit();
    try file.loadFromBytes(saved.bytes);
    try t.expect(file.byId(dir1.id) == null);
    try t.expect(file.byId(dir2.id) == null);
    try t.expect(file.byId(dir3.id) != null);
    try t.expect(file.byId(pt3.id) != null);
}

test "aborted transaction preserves committed intern cache and leaves no dangling IDs" {
    var store = try authoring.emptyStore(t.allocator, .ifc2x3);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc2x3 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial, .owner = owner }, &seededBytes());
    _ = try o.commit(base);

    const swept_data = simpleSwept(1);
    var metrics: c.Metrics = .{};
    var id1: [1]u64 = undefined;
    try o.begin();
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id1, &metrics, null);
    _ = try o.commit(base);

    const cache_count = o.authoring_interns.count();
    const pt2_key = c.Key.reals(.point2, &.{ 0, 0 });
    const dir_key = c.Key.reals(.direction, &.{ 0, 0, 1 });
    const committed_pt2 = o.authoring_interns.get(pt2_key).?;
    const committed_dir = o.authoring_interns.get(dir_key).?;

    // Mutate committed point2, stage two batches creating new interns, then abort.
    try o.begin();
    o.composeBuilders();
    try o.setAttribute(base, boot.project, 3, .{ .string = "will abort" });
    try o.setAttribute(base, committed_pt2.id, 0, .{ .list = &.{ .{ .real64 = 7 }, .{ .real64 = 8 } } });
    var id2: [1]u64 = undefined;
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id2, &metrics, null);
    _ = try o.finishStagedBuilder(base);
    // Staged replacement for point2 exists during the transaction.
    try t.expect(o.pending.?.staged_interns.get(pt2_key).?.id != committed_pt2.id);
    o.abort();

    // Committed cache is untouched!
    try t.expectEqual(cache_count, o.authoring_interns.count());
    try t.expectEqual(committed_pt2, o.authoring_interns.get(pt2_key).?);
    try t.expectEqual(committed_dir, o.authoring_interns.get(dir_key).?);

    // Subsequent transaction cleanly reuses committed_pt2 and committed_dir.
    var id3: [1]u64 = undefined;
    try o.begin();
    o.composeBuilders();
    try o.setAttribute(base, boot.project, 3, .{ .string = "committed" });
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id3, &metrics, null);
    _ = try o.finishStagedBuilder(base);
    _ = try o.commit(base);

    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = scratch.allocator() };
    const profile = try g.link(id3[0], 0);
    const origin = try g.link(try g.link(profile, 2), 0);
    try t.expectEqual(committed_pt2.id, origin);
    try t.expectEqual(committed_dir.id, try g.link(id3[0], 2));
}

test "undo of second bulk batch preserves first bulk batch interns with correct hash context" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();

    try o.begin();
    _ = try authoring.bootstrap(&o, base, .{ .project_name = "P" }, seededBytes()[0..16]);
    _ = try o.commit(base);

    var metrics: c.Metrics = .{};
    var id1: [1]u64 = undefined;
    const batch1 = simpleSwept(1);
    try o.begin();
    try authoring.addSweptSolids(&o, base, batch1.columns(), &id1, &metrics, null);
    _ = try o.commit(base);

    const dir1 = o.authoring_interns.get(c.Key.reals(.direction, &.{ 0, 0, 1 })).?;

    var batch2 = simpleSwept(1);
    batch2.positions[0] = .{ 10, 20, 30 };
    var id2: [1]u64 = undefined;
    try o.begin();
    try authoring.addSweptSolids(&o, base, batch2.columns(), &id2, &metrics, null);
    _ = try o.commit(base);

    // Undo batch 2 while batch 1's interns remain in `authoring_interns`.
    // Previously `setBulkLive` called `rehash(AutoContext)` instead of `KeyContext`,
    // making remaining entries unfindable!
    _ = try o.undo();
    try t.expectEqual(dir1, o.authoring_interns.get(c.Key.reals(.direction, &.{ 0, 0, 1 })).?);

    // Batch 3 must still find and reuse batch 1's direction!
    var id3: [1]u64 = undefined;
    try o.begin();
    try authoring.addSweptSolids(&o, base, batch1.columns(), &id3, &metrics, null);
    _ = try o.commit(base);
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = scratch.allocator() };
    try t.expectEqual(dir1.id, try g.link(id3[0], 2));
}

test "composed transaction with unrelated edits and intern mutation is allocation-failure safe" {
    const scenario = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var store = try authoring.emptyStore(allocator, .ifc4);
            defer store.deinit();
            const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
            var o = edit.EditOverlay.init(allocator, 0);
            defer o.deinit();

            try o.begin();
            const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, &seededBytes());
            _ = try o.commit(base);

            const swept_data = simpleSwept(1);
            var metrics: c.Metrics = .{};
            var id1: [1]u64 = undefined;
            try o.begin();
            try authoring.addSweptSolids(&o, base, swept_data.columns(), &id1, &metrics, null);
            _ = try o.commit(base);

            const dir_key = c.Key.reals(.direction, &.{ 0, 0, 1 });
            const pt_key = c.Key.reals(.point3, &.{ 0, 0, 0 });
            const old_dir = o.authoring_interns.get(dir_key).?;
            const old_pt = o.authoring_interns.get(pt_key).?;

            try o.begin();
            o.composeBuilders();
            try o.setAttribute(base, boot.project, 3, .{ .string = "oom test" });
            try o.setAttribute(base, old_dir.id, 0, .{ .list = &.{ .{ .real64 = 1 }, .{ .real64 = 0 }, .{ .real64 = 0 } } });

            var id2: [1]u64 = undefined;
            try authoring.addSweptSolids(&o, base, swept_data.columns(), &id2, &metrics, null);
            _ = try o.finishStagedBuilder(base);

            var id3: [1]u64 = undefined;
            try authoring.addSweptSolids(&o, base, swept_data.columns(), &id3, &metrics, null);
            _ = try o.finishStagedBuilder(base);

            _ = try o.commit(base);

            // Verify undo + redo also survive arbitrary allocation failures cleanly.
            _ = try o.undo();
            try t.expectEqual(old_dir.id, o.authoring_interns.get(dir_key).?.id);
            try t.expectEqual(old_pt.id, o.authoring_interns.get(pt_key).?.id);

            _ = try o.redo();
            try t.expect(o.authoring_interns.get(dir_key).?.id != old_dir.id);
            try t.expectEqual(old_pt.id, o.authoring_interns.get(pt_key).?.id);

            // Bulk batch undo + redo under OOM.
            _ = try o.undo();
            _ = try o.undo();
            try t.expectEqual(@as(usize, 0), o.authoring_interns.count());
            _ = try o.redo();
            try t.expectEqual(old_dir.id, o.authoring_interns.get(dir_key).?.id);
            try t.expectEqual(old_pt.id, o.authoring_interns.get(pt_key).?.id);
        }
    }.run;

    try t.checkAllAllocationFailures(t.allocator, scenario, .{});
}

test "max_entries boundary preserves 4096 count and reusable key across 3 undo/redo cycles" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();

    try o.begin();
    _ = try authoring.bootstrap(&o, base, .{ .project_name = "Cap" }, seededBytes()[0..16]);
    _ = try o.commit(base);

    // Fill authoring_interns right up to intern.max_entries (4096) with distinct points.
    // Each unique position creates 2 interns (point3 + axis3); 2047 distinct positions
    // + 1 rectangle + 1 direction = 4096 entries.
    const n = 2047;
    const kinds = try t.allocator.alloc(@import("swept_solids.zig").ProfileKind, n);
    defer t.allocator.free(kinds);
    @memset(kinds, .rectangle);
    const params = try t.allocator.alloc([4]f64, n);
    defer t.allocator.free(params);
    @memset(params, .{ 1.0, 1.0, 0, 0 });
    const positions = try t.allocator.alloc([3]f64, n);
    defer t.allocator.free(positions);
    for (positions, 0..) |*p, i| p.* = .{ @floatFromInt(i), 0, 0 };
    const sweep_kinds = try t.allocator.alloc(@import("swept_solids.zig").SweepKind, n);
    defer t.allocator.free(sweep_kinds);
    @memset(sweep_kinds, .extrusion);
    const dirs = try t.allocator.alloc([3]f64, n);
    defer t.allocator.free(dirs);
    @memset(dirs, .{ 0, 0, 1 });
    const depths = try t.allocator.alloc(f64, n);
    defer t.allocator.free(depths);
    @memset(depths, 1.0);
    const ids = try t.allocator.alloc(u64, n);
    defer t.allocator.free(ids);

    var metrics: c.Metrics = .{};
    try o.begin();
    try authoring.addSweptSolids(&o, base, .{
        .profile_kinds = kinds,
        .profile_parameters = params,
        .placements = .{ .positions = positions },
        .kinds = sweep_kinds,
        .directions = dirs,
        .depths_or_angles = depths,
    }, ids, &metrics, null);
    _ = try o.commit(base);
    try t.expectEqual(@as(usize, intern.max_entries), o.authoring_interns.count());

    // Mutate the cached direction at max capacity, then stage two batches needing (0,0,1).
    const dir_key = c.Key.reals(.direction, &.{ 0, 0, 1 });
    const old_dir = o.authoring_interns.get(dir_key).?;
    const one = simpleSwept(1);
    var out1: [1]u64 = undefined;
    var out2: [1]u64 = undefined;

    try o.begin();
    o.composeBuilders();
    try o.setAttribute(base, old_dir.id, 0, .{ .list = &.{ .{ .real64 = 1 }, .{ .real64 = 0 }, .{ .real64 = 0 } } });
    try t.expectEqual(@as(usize, intern.max_entries - 1), o.effectiveInternCount());

    var one_params = one;
    one_params.profile_parameters[0] = .{ 1.0, 1.0, 0, 0 };
    try authoring.addSweptSolids(&o, base, one_params.columns(), &out1, &metrics, null);
    _ = try o.finishStagedBuilder(base);
    try authoring.addSweptSolids(&o, base, one_params.columns(), &out2, &metrics, null);
    _ = try o.finishStagedBuilder(base);
    _ = try o.commit(base);

    try t.expectEqual(@as(usize, intern.max_entries), o.authoring_interns.count());
    const new_dir = o.authoring_interns.get(dir_key).?;
    try t.expect(new_dir.id != old_dir.id);
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = scratch.allocator() };
    try t.expectEqual(new_dir.id, try g.link(out1[0], 2));
    try t.expectEqual(new_dir.id, try g.link(out2[0], 2));

    // Across 3 undo/redo cycles, cache stays at 4096 and restores exact original / replacement keys!
    for (0..3) |_| {
        _ = try o.undo();
        try t.expectEqual(@as(usize, intern.max_entries), o.authoring_interns.count());
        try t.expectEqual(old_dir, o.authoring_interns.get(dir_key).?);

        _ = try o.redo();
        try t.expectEqual(@as(usize, intern.max_entries), o.authoring_interns.count());
        try t.expectEqual(new_dir, o.authoring_interns.get(dir_key).?);
    }

    // Undo back to original and confirm next batch reuses original `old_dir`.
    _ = try o.undo();
    var out3: [1]u64 = undefined;
    try o.begin();
    try authoring.addSweptSolids(&o, base, one_params.columns(), &out3, &metrics, null);
    _ = try o.commit(base);
    try t.expectEqual(old_dir.id, try g.link(out3[0], 2));
}

test "undo after mutating and recreating committed direction restores original for reuse" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();

    try o.begin();
    _ = try authoring.bootstrap(&o, base, .{ .project_name = "UndoReuse" }, seededBytes()[0..16]);
    _ = try o.commit(base);

    const swept_data = simpleSwept(1);
    var metrics: c.Metrics = .{};
    var id1: [1]u64 = undefined;
    try o.begin();
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id1, &metrics, null);
    _ = try o.commit(base);

    const dir_key = c.Key.reals(.direction, &.{ 0, 0, 1 });
    const orig_dir = o.authoring_interns.get(dir_key).?;

    // Mutate committed direction and recreate it in the same transaction, then commit.
    var id2: [1]u64 = undefined;
    try o.begin();
    o.composeBuilders();
    try o.setAttribute(base, orig_dir.id, 0, .{ .list = &.{ .{ .real64 = 1 }, .{ .real64 = 0 }, .{ .real64 = 0 } } });
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id2, &metrics, null);
    _ = try o.finishStagedBuilder(base);
    _ = try o.commit(base);

    const replaced_dir = o.authoring_interns.get(dir_key).?;
    try t.expect(replaced_dir.id != orig_dir.id);

    // Undo restores orig_dir in both model and intern cache!
    _ = try o.undo();
    try t.expectEqual(orig_dir, o.authoring_interns.get(dir_key).?);

    // Next identical batch reuses orig_dir instead of allocating a new direction!
    var id3: [1]u64 = undefined;
    try o.begin();
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id3, &metrics, null);
    _ = try o.commit(base);
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = scratch.allocator() };
    try t.expectEqual(orig_dir.id, try g.link(id3[0], 2));
}

test "mutating two successive staged directions restores all 3 unaffected cached entries on redo" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();

    try o.begin();
    _ = try authoring.bootstrap(&o, base, .{ .project_name = "TwoStaged" }, seededBytes()[0..16]);
    _ = try o.commit(base);

    const swept_data = simpleSwept(1);
    var metrics: c.Metrics = .{};
    var id1: [1]u64 = undefined;
    var id2: [1]u64 = undefined;

    try o.begin();
    o.composeBuilders();
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id1, &metrics, null);
    _ = try o.finishStagedBuilder(base);
    const dir_key = c.Key.reals(.direction, &.{ 0, 0, 1 });
    const dir1 = o.lookupIntern(base, dir_key).?;
    // Mutate first staged direction.
    try o.setAttribute(base, dir1.id, 0, .{ .list = &.{ .{ .real64 = 1 }, .{ .real64 = 0 }, .{ .real64 = 0 } } });

    // Second batch reuses rect, point3, axis3, and creates a new staged direction dir2.
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id2, &metrics, null);
    _ = try o.finishStagedBuilder(base);
    const dir2 = o.lookupIntern(base, dir_key).?;
    try t.expect(dir2.id != dir1.id);
    // Mutate second staged direction too.
    try o.setAttribute(base, dir2.id, 0, .{ .list = &.{ .{ .real64 = 0 }, .{ .real64 = 1 }, .{ .real64 = 0 } } });

    _ = try o.commit(base);

    // 3 unaffected entries remain cached: rectangle, point3, axis3; neither mutated direction is cached.
    try t.expectEqual(@as(usize, 3), o.authoring_interns.count());
    try t.expectEqual(@as(usize, 3), o.authoring_intern_rows.count());
    try t.expect(o.authoring_interns.get(dir_key) == null);

    const pt_key = c.Key.reals(.point3, &.{ 0, 0, 0 });
    const pt_entry = o.authoring_interns.get(pt_key).?;
    const axis_key = c.Key.refs(.axis3, .{ pt_entry.id, 0, 0 });
    const axis_entry = o.authoring_interns.get(axis_key).?;
    const rect_key = c.Key.reals(.rectangle, &.{ 2.0, 1.0 });
    const rect_entry = o.authoring_interns.get(rect_key).?;

    // Undo clears all 3; redo restores all 3!
    _ = try o.undo();
    try t.expectEqual(@as(usize, 0), o.authoring_interns.count());
    try t.expectEqual(@as(usize, 0), o.authoring_intern_rows.count());

    _ = try o.redo();
    try t.expectEqual(@as(usize, 3), o.authoring_interns.count());
    try t.expectEqual(@as(usize, 3), o.authoring_intern_rows.count());
    try t.expectEqual(pt_entry, o.authoring_interns.get(pt_key).?);
    try t.expectEqual(axis_entry, o.authoring_interns.get(axis_key).?);
    try t.expectEqual(rect_entry, o.authoring_interns.get(rect_key).?);
    try t.expect(o.authoring_interns.get(dir_key) == null);

    // Next batch after redo reuses all 3 unaffected entries and creates a fresh direction!
    var id3: [1]u64 = undefined;
    try o.begin();
    try authoring.addSweptSolids(&o, base, swept_data.columns(), &id3, &metrics, null);
    _ = try o.commit(base);

    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = scratch.allocator() };
    try t.expectEqual(rect_entry.id, try g.link(id3[0], 0));
    try t.expectEqual(axis_entry.id, try g.link(id3[0], 1));
    try t.expectEqual(pt_entry.id, try g.link(axis_entry.id, 0));
    const dir3 = try g.link(id3[0], 2);
    try t.expect(dir3 != dir1.id and dir3 != dir2.id);
    try t.expectEqual([3]f64{ 0, 0, 1 }, try g.vector(dir3, "IFCDIRECTION"));
}

test "bulk batch undo and redo restore full 4096-entry and multi-batch intern caches" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();

    try o.begin();
    _ = try authoring.bootstrap(&o, base, .{ .project_name = "BulkRedo" }, seededBytes()[0..16]);
    _ = try o.commit(base);

    // 1. Full 4096-entry bulk batch: undo drops to 0, redo restores all 4096!
    const n = 2047;
    const kinds = try t.allocator.alloc(@import("swept_solids.zig").ProfileKind, n);
    defer t.allocator.free(kinds);
    @memset(kinds, .rectangle);
    const params = try t.allocator.alloc([4]f64, n);
    defer t.allocator.free(params);
    @memset(params, .{ 1.0, 1.0, 0, 0 });
    const positions = try t.allocator.alloc([3]f64, n);
    defer t.allocator.free(positions);
    for (positions, 0..) |*p, i| p.* = .{ @floatFromInt(i), 0, 0 };
    const sweep_kinds = try t.allocator.alloc(@import("swept_solids.zig").SweepKind, n);
    defer t.allocator.free(sweep_kinds);
    @memset(sweep_kinds, .extrusion);
    const dirs = try t.allocator.alloc([3]f64, n);
    defer t.allocator.free(dirs);
    @memset(dirs, .{ 0, 0, 1 });
    const depths = try t.allocator.alloc(f64, n);
    defer t.allocator.free(depths);
    @memset(depths, 1.0);
    const ids = try t.allocator.alloc(u64, n);
    defer t.allocator.free(ids);

    var metrics: c.Metrics = .{};
    try o.begin();
    try authoring.addSweptSolids(&o, base, .{
        .profile_kinds = kinds,
        .profile_parameters = params,
        .placements = .{ .positions = positions },
        .kinds = sweep_kinds,
        .directions = dirs,
        .depths_or_angles = depths,
    }, ids, &metrics, null);
    _ = try o.commit(base);
    try t.expectEqual(@as(usize, intern.max_entries), o.authoring_interns.count());
    const pt0_key = c.Key.reals(.point3, &.{ 0, 0, 0 });
    const pt0 = o.authoring_interns.get(pt0_key).?;

    _ = try o.undo();
    try t.expectEqual(@as(usize, 0), o.authoring_interns.count());
    _ = try o.redo();
    try t.expectEqual(@as(usize, intern.max_entries), o.authoring_interns.count());
    try t.expectEqual(pt0, o.authoring_interns.get(pt0_key).?);

    // 2. Multi-batch bulk undo + redo: second batch's unique point is restored and reused after redo!
    var store2 = try authoring.emptyStore(t.allocator, .ifc4);
    defer store2.deinit();
    const base2: edit.Base = .{ .store = &store2, .schema = .ifc4 };
    var o2 = edit.EditOverlay.init(t.allocator, 0);
    defer o2.deinit();
    try o2.begin();
    _ = try authoring.bootstrap(&o2, base2, .{ .project_name = "MultiBulk" }, seededBytes()[0..16]);
    _ = try o2.commit(base2);

    var b1 = simpleSwept(1);
    var b2 = simpleSwept(1);
    b2.positions[0] = .{ 42, 0, 0 };
    var bid1: [1]u64 = undefined;
    var bid2: [1]u64 = undefined;

    try o2.begin();
    try authoring.addSweptSolids(&o2, base2, b1.columns(), &bid1, &metrics, null);
    _ = try o2.commit(base2);
    try o2.begin();
    try authoring.addSweptSolids(&o2, base2, b2.columns(), &bid2, &metrics, null);
    _ = try o2.commit(base2);

    const pt42_key = c.Key.reals(.point3, &.{ 42, 0, 0 });
    const pt42 = o2.authoring_interns.get(pt42_key).?;

    _ = try o2.undo();
    try t.expect(o2.authoring_interns.get(pt42_key) == null);
    _ = try o2.redo();
    try t.expectEqual(pt42, o2.authoring_interns.get(pt42_key).?);

    // Follow-up batch at (42, 0, 0) reuses `pt42` without duplicating it!
    var bid3: [1]u64 = undefined;
    try o2.begin();
    try authoring.addSweptSolids(&o2, base2, b2.columns(), &bid3, &metrics, null);
    _ = try o2.commit(base2);
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const g: ctx.Graph = .{ .o = &o2, .base = base2, .a = scratch.allocator() };
    try t.expectEqual(pt42.id, try g.link(try g.link(bid3[0], 1), 0));
}

test "unrelated edits with many cached interns stay O(1) and preserve mapped_items + products dedup" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Scale", .spatial = spatial }, &seededBytes());
    _ = try o.commit(base);

    // Seed 500 distinct points + directions into the intern cache.
    const seed_n = 250;
    const kinds = try t.allocator.alloc(@import("swept_solids.zig").ProfileKind, seed_n);
    defer t.allocator.free(kinds);
    @memset(kinds, .circle);
    const params = try t.allocator.alloc([4]f64, seed_n);
    defer t.allocator.free(params);
    @memset(params, .{ 1.0, 0, 0, 0 });
    const positions = try t.allocator.alloc([3]f64, seed_n);
    defer t.allocator.free(positions);
    for (positions, 0..) |*p, i| p.* = .{ @floatFromInt(i), 0, 0 };
    const sweep_kinds = try t.allocator.alloc(@import("swept_solids.zig").SweepKind, seed_n);
    defer t.allocator.free(sweep_kinds);
    @memset(sweep_kinds, .extrusion);
    const dirs = try t.allocator.alloc([3]f64, seed_n);
    defer t.allocator.free(dirs);
    @memset(dirs, .{ 0, 0, 1 });
    const depths = try t.allocator.alloc(f64, seed_n);
    defer t.allocator.free(depths);
    @memset(depths, 1.0);
    const solid_ids = try t.allocator.alloc(u64, seed_n);
    defer t.allocator.free(solid_ids);

    var metrics: c.Metrics = .{};
    try o.begin();
    try authoring.addSweptSolids(&o, base, .{
        .profile_kinds = kinds,
        .profile_parameters = params,
        .placements = .{ .positions = positions },
        .kinds = sweep_kinds,
        .directions = dirs,
        .depths_or_angles = depths,
    }, solid_ids, &metrics, null);
    _ = try o.commit(base);

    const before_dirs = countType(&o, base, "IFCDIRECTION");
    const before_pts = countType(&o, base, "IFCCARTESIANPOINT");
    // Confirm the intern cache is populated (250 points + 250 axis3 + 1 circle + 1 direction = 502)
    // BEFORE running unrelated edits so mutation overhead is measured against a populated cache.
    try t.expectEqual(@as(usize, seed_n * 2 + 2), o.authoring_interns.count());

    // In one transaction, apply 200 unrelated attribute edits interleaved with
    // swept_solids + mapped_items calls reusing cached directions/points.
    try o.begin();
    o.composeBuilders();
    var one_solid: [1]u64 = undefined;
    var one_mapped: [1]u64 = undefined;
    var one_prod: [1]u64 = undefined;
    var rand_bytes: [32]u8 = undefined;
    const one_swept: authoring.SweptSolidColumns = .{
        .profile_kinds = &.{.circle},
        .profile_parameters = &.{.{ 1.0, 0, 0, 0 }},
        .placements = .{ .positions = &.{.{ 0, 0, 0 }} },
        .kinds = &.{.extrusion},
        .directions = &.{.{ 0, 0, 1 }},
        .depths_or_angles = &.{1.0},
    };
    for (0..200) |i| {
        try o.setAttribute(base, boot.project, 3, .{ .string = if (i % 2 == 0) "even" else "odd" });
    }
    for (0..5) |i| {
        try authoring.addSweptSolids(&o, base, one_swept, &one_solid, &metrics, null);
        _ = try o.finishStagedBuilder(base);
        _ = try mapped.addMappedItems(&o, base, .{
            .body_context = boot.body_context,
            .items = &one_solid,
            .transforms = .{
                .positions = &.{.{ 0, 0, 0 }},
                .axes = &.{.{ 0, 0, 1 }},
                .ref_directions = &.{.{ 1, 0, 0 }},
            },
        }, &one_mapped, &metrics, null);
        _ = try o.finishStagedBuilder(base);
        for (&rand_bytes, 0..) |*b, bi| b.* = @truncate(i * 41 + bi + 3);
        try products.addProducts(&o, base, .{
            .kinds = &.{.wall},
            .placements = .{ .positions = &.{.{ 0, 0, 0 }} },
            .containers = &.{boot.storey},
            .body_context = boot.body_context,
            .items = &one_mapped,
            .item_offsets = &.{ 0, 1 },
            .random_bytes = &rand_bytes,
        }, &one_prod, &metrics, null);
        _ = try o.finishStagedBuilder(base);
    }
    _ = try o.commit(base);

    // Each mapped_items call writes per-instance X/Y directions (2 dirs) + 1 transform point,
    // plus 1 product placement point (not interned), while the shared Z direction & origin point
    // are reused across all 5 iterations.
    try t.expectEqual(before_dirs + 5 * 2, countType(&o, base, "IFCDIRECTION"));
    try t.expectEqual(before_pts + 5 * 2, countType(&o, base, "IFCCARTESIANPOINT"));
}

test "inactive bulk intern_keys are accounted in historyBytes and freed on clearHistory" {
    for ([_]bool{ false, true }) |native| {
        var store = try authoring.emptyStore(t.allocator, .ifc4);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();

        try o.begin();
        _ = try authoring.bootstrap(&o, base, .{ .project_name = "ClearBulk" }, seededBytes()[0..16]);
        _ = try o.commit(base);

        // Commit a full 4096-entry bulk batch, save a savePoint so the batch remains saved
        // across undo, then undo and clear history.
        const n = 2047;
        const kinds = try t.allocator.alloc(@import("swept_solids.zig").ProfileKind, n);
        defer t.allocator.free(kinds);
        @memset(kinds, .rectangle);
        const params = try t.allocator.alloc([4]f64, n);
        defer t.allocator.free(params);
        @memset(params, .{ 1.0, 1.0, 0, 0 });
        const positions = try t.allocator.alloc([3]f64, n);
        defer t.allocator.free(positions);
        for (positions, 0..) |*p, i| p.* = .{ @floatFromInt(i), 0, 0 };
        const sweep_kinds = try t.allocator.alloc(@import("swept_solids.zig").SweepKind, n);
        defer t.allocator.free(sweep_kinds);
        @memset(sweep_kinds, .extrusion);
        const dirs = try t.allocator.alloc([3]f64, n);
        defer t.allocator.free(dirs);
        @memset(dirs, .{ 0, 0, 1 });
        const depths = try t.allocator.alloc(f64, n);
        defer t.allocator.free(depths);
        @memset(depths, 1.0);
        const ids = try t.allocator.alloc(u64, n);
        defer t.allocator.free(ids);

        var metrics: c.Metrics = .{};
        try o.begin();
        try authoring.addSweptSolids(&o, base, .{
            .profile_kinds = kinds,
            .profile_parameters = params,
            .placements = .{ .positions = positions },
            .kinds = sweep_kinds,
            .directions = dirs,
            .depths_or_angles = depths,
        }, ids, &metrics, null);
        _ = try o.commit(base);
        try o.savePoint();

        const intern_bytes = intern.max_entries * @sizeOf(intern.Key);
        try t.expectEqual(@as(usize, intern.max_entries), o.bulk_batches.items[0].intern_keys.len);
        const live_history = if (native) o.nativeHistoryBytes() else o.historyBytes();

        _ = try o.undo();
        try t.expect(!o.bulk_batches.items[0].live);
        try t.expect(o.bulk_batches.items[0].saved);
        try t.expectEqual(@as(usize, intern.max_entries), o.bulk_batches.items[0].intern_keys.len);
        const undone_history = if (native) o.nativeHistoryBytes() else o.historyBytes();
        try t.expectEqual(live_history + intern_bytes, undone_history);

        if (native) {
            _ = try o.nativeClearHistory(1024 * 1024);
        } else {
            _ = try o.clearHistory(1024 * 1024);
        }
        try t.expectEqual(@as(usize, 0), o.bulk_batches.items[0].intern_keys.len);
        try t.expectEqual(@as(usize, 0), if (native) o.nativeHistoryBytes() else o.historyBytes());
    }
}
