const std = @import("std");
const t = std.testing;
const edit = @import("overlay.zig");
const RecordStore = @import("../parser/record_store.zig").RecordStore;
const fixture = @import("../testing/step_fixture.zig");

fn buildDeleteIndex(o: *edit.EditOverlay, base: edit.Base) !void {
    if (o.delete_cache == null) o.delete_cache = edit.delete_index.Cache.init(o.allocator);
    const cache = &o.delete_cache.?;
    while (cache.index == null) try cache.step(base, o, .{}, 1, false, o.delete_fallback_scans);
    if (o.highest_base_reference == null) o.highest_base_reference = cache.index.?.highest;
}

test "randomized indexed and scanned delete decisions and diagnostics agree" {
    const source = fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCCARTESIANPOINT((1.,1.));",
        "#3=OVERLAYONLY((#1,#2));",
        "#4=OVERLAYONLY(#3);",
        "#5=OVERLAYONLY('$');",
    });
    var store = try RecordStore.initOwned(t.allocator, try t.allocator.dupe(u8, source));
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };

    for (0..2000) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var scanned = edit.EditOverlay.init(t.allocator, @intCast(store.count()));
        defer scanned.deinit();
        var indexed = edit.EditOverlay.init(t.allocator, @intCast(store.count()));
        defer indexed.deinit();
        try indexed.prepareReferenceIndex(base, std.math.maxInt(u64));
        var lazy = edit.EditOverlay.init(t.allocator, @intCast(store.count()));
        defer lazy.deinit();
        var prebuilt = edit.EditOverlay.init(t.allocator, @intCast(store.count()));
        defer prebuilt.deinit();
        try buildDeleteIndex(&prebuilt, base);
        // Built mid-sequence from a non-empty overlay, sometimes during a
        // pending transaction, and sometimes released again later.
        var late = edit.EditOverlay.init(t.allocator, @intCast(store.count()));
        defer late.deinit();
        const overlays = [_]*edit.EditOverlay{ &scanned, &indexed, &lazy, &prebuilt, &late };
        const build_step = (seed * 7) % 16;
        const release_step = if (seed % 5 == 0) (build_step + 3) % 16 else 16;

        for (0..16) |step| {
            const operation = random.intRangeLessThan(u8, 0, 9);
            const row = random.intRangeLessThan(u32, 0, @intCast(store.count()));
            const target = random.intRangeAtMost(u64, 1, 14);
            const second = random.intRangeLessThan(u32, 0, @intCast(store.count()));
            const live = scanned.state(base, row).live();
            const second_live = scanned.state(base, second).live();
            var expected_error: ?anyerror = null;
            for (overlays, 0..) |o, i| {
                if (o == &late and step == release_step and late.delete_cache != null) late.delete_cache.?.release();
                if (o == &late and step == build_step and (operation <= 1 or operation == 8)) try buildDeleteIndex(o, base);
                if (operation == 8) {
                    _ = try o.clearHistory(std.math.maxInt(u64));
                } else if (operation == 0) {
                    if (o.undo()) |_| {} else |err| try t.expectEqual(error.NoUndo, err);
                } else if (operation == 1) {
                    if (o.redo()) |_| {} else |err| try t.expectEqual(error.NoRedo, err);
                } else {
                    try o.begin();
                    var buffer: [96]u8 = undefined;
                    if (operation == 2) {
                        const id = try o.reserveIds(base, 1);
                        _ = try o.create(base, try std.fmt.bufPrint(&buffer, "#{d}=OVERLAYONLY((#{d},#{d}));", .{ id, target, second + 1 }));
                    } else if (operation == 3 and live) {
                        try o.replace(base, row, try std.fmt.bufPrint(&buffer, "#{d}=OVERLAYONLY((#{d},#{d}));", .{ row + 1, target, second + 1 }));
                    } else if (operation >= 4 and live) {
                        try o.delete(base, row);
                        if (second != row and second_live) try o.delete(base, second);
                    }
                    if (o == &lazy and step == seed % 16) try o.prepareReferenceIndex(base, std.math.maxInt(u64));
                    if (o == &late and step == build_step) try buildDeleteIndex(o, base);
                    if (operation == 7) {
                        o.abort();
                    } else {
                        const actual_error: ?anyerror = if (o.commit(base)) |_| null else |err| err;
                        if (i == 0) expected_error = actual_error;
                        try t.expectEqual(expected_error, actual_error);
                        if (actual_error != null and actual_error.? == error.EntityReferenced) {
                            try t.expectEqual(scanned.last_delete_refusal.?.total, o.last_delete_refusal.?.total);
                            try t.expectEqualDeep(scanned.last_delete_refusal.?.referrers(), o.last_delete_refusal.?.referrers());
                        }
                    }
                }
                try t.expectEqual(scanned.revision, o.revision);
                try t.expectEqual(scanned.live_count, o.live_count);
            }
        }
    }
}
