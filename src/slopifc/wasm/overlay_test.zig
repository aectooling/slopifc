const std = @import("std");
const testing = std.testing;
const edit = @import("../edit/overlay.zig");
const models = @import("model.zig");
const session = @import("session_exports.zig");
const helpers = @import("testing.zig");
const fixture = @import("../testing/step_fixture.zig");
const types = @import("types.zig");
const missing = types.unresolved_entity_index;
const source = fixture.document("IFC4", &.{ "#1=IFCWALL('first',$,$);", "#3=IFCWALL('later',$,$);", "#8=IFCPROPERTYSINGLEVALUE('p',$,IFCLABEL('old'),$);" });

fn begin(model: *models.Model) !*edit.EditOverlay {
    try model.beginTransaction(testing.allocator);
    return model.overlay.?;
}
fn create(overlay: *edit.EditOverlay, base: edit.Base, name: []const u8) !u32 {
    const id = try overlay.reserveIds(base, 1);
    var buffer: [256]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "#{d}={s};", .{ id, name });
    return overlay.create(base, text);
}

test "overlay fixed-seed differential transactions, gaps, references, undo, redo and saves" {
    for ([_]u64{ 0x510f1c, 1, 0xdeadbeef, 0x91a731 }) |seed| try differentialSequence(seed);
}

fn differentialSequence(seed: u64) !void {
    const handle = try helpers.openTestModel(source);
    defer _ = session.slopifc_wasm_close(handle);
    const model = models.resolve(handle).?;
    const limit = 256;
    const Ref = struct {
        live: [limit]bool = initial: {
            var flags: [limit]bool = @splat(false);
            @memset(flags[0..3], true);
            break :initial flags;
        },
        ids: [limit]u64 = initial: {
            var ids: [limit]u64 = @splat(0);
            @memcpy(ids[0..3], &[_]u64{ 1, 3, 8 });
            break :initial ids;
        },
        kinds: [limit]u8 = initial: {
            var kinds: [limit]u8 = @splat(0);
            kinds[2] = 2;
            break :initial kinds;
        },
        values: [limit]u32 = @splat(0),
        slots: usize = 3,
    };
    const steps = 1200;
    const snapshots = try testing.allocator.alloc(Ref, steps + 1);
    defer testing.allocator.free(snapshots);
    snapshots[0] = .{};
    var current: Ref = .{};
    var slot_ids = current.ids;
    var cursor: usize = 0;
    var end: usize = 0;
    var save: ?usize = 0;
    var next_id: u64 = 9;
    var high_reference: u64 = 0;
    var revision: u64 = 0;
    var high_water: usize = 3;
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const type_names = [_][]const u8{ "IFCWALL", "IFCBEAM", "IFCPROPERTYSINGLEVALUE" };
    const type_ids = [_]u16{ model.schema.entityIndex(type_names[0]).?, model.schema.entityIndex(type_names[1]).?, model.schema.entityIndex(type_names[2]).? };
    for (0..steps) |step| {
        const choice = random.uintLessThan(u8, 10);
        if (choice == 0 and cursor > 0) {
            _ = try model.undo();
            revision += 1;
            cursor -= 1;
            current = snapshots[cursor];
        } else if (choice == 1 and cursor < end) {
            _ = try model.redo();
            revision += 1;
            cursor += 1;
            current = snapshots[cursor];
        } else if (choice == 2 and model.overlay != null) {
            try model.overlay.?.savePoint();
            save = cursor;
        } else {
            const overlay = try begin(model);
            const base = model.editBase();
            var staged = current;
            var staged_reference = high_reference;
            var created: usize = 0;
            var mutations: usize = 0;
            for (0..random.intRangeAtMost(u8, 0, 4)) |_| {
                const operation = random.uintLessThan(u8, 5);
                if (operation <= 1 and high_water + created < limit) {
                    const count = random.intRangeAtMost(u64, 1, 5);
                    const expected = @max(next_id, @max(@as(u64, 8), staged_reference) + 1);
                    try testing.expectEqual(expected, try overlay.reserveIds(base, count));
                    next_id = expected + count;
                    if (operation == 0) continue; // Burn a reservation without creating slots.
                    const id = expected + random.uintLessThan(u64, count);
                    const kind = random.uintLessThan(u8, 2);
                    const row: u32 = @intCast(high_water + created);
                    var text: [160]u8 = undefined;
                    const statement = try std.fmt.bufPrint(&text, "#{d}={s}({d});", .{ id, type_names[kind], step + 1 });
                    try testing.expectEqual(row, try overlay.create(base, statement));
                    staged.live[row] = true;
                    staged.ids[row] = id;
                    staged.kinds[row] = kind;
                    staged.values[row] = @intCast(step + 1);
                    staged.slots = row + 1;
                    staged_reference = @max(staged_reference, id);
                    created += 1;
                    mutations += 1;
                } else {
                    const row = random.uintLessThan(u32, @intCast(@max(current.slots, high_water + created)));
                    if (!staged.live[row]) continue;
                    if (operation == 2) {
                        try overlay.delete(base, row);
                        staged.live[row] = false;
                    } else {
                        const kind = random.uintLessThan(u8, 2);
                        // Keep the differential graph valid under deferred checks even
                        // if other rows are deleted later in this transaction.
                        const target = staged.ids[row];
                        var text: [160]u8 = undefined;
                        const statement = try std.fmt.bufPrint(&text, "#{d}={s}({d},#{d});", .{ staged.ids[row], type_names[kind], step + 1, target });
                        try overlay.replace(base, row, statement);
                        staged.kinds[row] = kind;
                        staged.values[row] = @intCast(step + 1);
                        staged_reference = @max(staged_reference, staged.ids[row], target);
                    }
                    mutations += 1;
                }
            }
            if (choice == 5) {
                model.abortTransaction();
            } else {
                const summary = try model.commitTransaction();
                if (mutations == 0) {
                    try testing.expectEqual(revision, summary.revision);
                    try testing.expectEqual(@as(usize, 0), summary.touched_ids.len);
                } else {
                    revision += 1;
                    if (save) |saved| if (saved > cursor) {
                        save = null;
                    };
                    cursor += 1;
                    end = cursor;
                    snapshots[cursor] = staged;
                    current = staged;
                    @memcpy(slot_ids[high_water..][0..created], staged.ids[high_water..][0..created]);
                    high_water += created;
                    high_reference = staged_reference;
                }
            }
            try testing.expectEqual(high_reference, overlay.highest_overlay_reference);
        }
        try testing.expectEqual(high_water, model.slotHighWater());
        var live: u32 = 0;
        var counts: [3]u32 = @splat(0);
        for (0..high_water) |row| {
            const expected = row < current.slots and current.live[row];
            try testing.expectEqual(expected, model.isLive(@intCast(row)));
            try testing.expectEqual(if (expected) @as(u32, @intCast(row)) else missing, model.indexOfExpressId(slot_ids[row]));
            if (!expected) continue;
            live += 1;
            counts[current.kinds[row]] += 1;
            try testing.expectEqual(current.ids[row], model.idAt(row));
            try testing.expectEqual(type_ids[current.kinds[row]], model.typeIdAt(row));
            if (current.values[row] != 0) {
                const value = @import("../parser/lazy_value.zig").scan(model.attrAt(row, 0).?).?;
                try testing.expectEqual(@as(i64, current.values[row]), value.integer);
            }
        }
        try testing.expectEqual(live, model.count());
        for (type_ids, counts) |type_id, expected| {
            try testing.expectEqual(expected, model.typeInstanceCount(type_id));
            try testing.expectEqual(expected, model.typeSelectionCount(type_id, false));
            var ids: [limit]u64 = undefined;
            try testing.expect(model.typeSelectionIds(type_id, 0, ids[0..expected]));
            var selected: usize = 0;
            for (0..current.slots) |row| {
                if (!current.live[row] or type_ids[current.kinds[row]] != type_id) continue;
                try testing.expectEqual(current.ids[row], ids[selected]);
                selected += 1;
            }
            try testing.expectEqual(expected, selected);
        }
        if (model.overlay) |overlay| {
            try testing.expectEqual(revision, overlay.revision);
            try testing.expectEqual(save == null or cursor != save.?, overlay.dirty());
        }
    }
}
