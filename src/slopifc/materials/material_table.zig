//! Shared OBJ/STEP display-material table. Deduplicates resolved colors into
//! stable slots and borrows a `ColorIndex` for O(1) lookups. OBJ's existing
//! APIs default unresolved bindings to neutral; STEP uses
//! `internResolvedOptional` so missing bindings retain the importing
//! application's default appearance.

const std = @import("std");
const color_mod = @import("color.zig");
const ColorIndex = color_mod.ColorIndex;
const ifc_file = @import("../parser/ifc_file.zig");
const IfcFile = ifc_file.IfcFile;
const common = @import("../serializers/common.zig");
const EntityInstance = common.EntityInstance;

pub const MaterialEntry = struct {
    name: []const u8,
    r: f32,
    g: f32,
    b: f32,
    a: f32,

    fn eql(l: MaterialEntry, r: MaterialEntry) bool {
        return l.r == r.r and l.g == r.g and l.b == r.b and l.a == r.a and std.mem.eql(u8, l.name, r.name);
    }

    fn hash(self: MaterialEntry) u64 {
        // Match float equality, including the two representations of zero.
        var rgba = [4]f32{ self.r, self.g, self.b, self.a };
        for (&rgba) |*c| {
            if (c.* == 0) c.* = 0;
        }
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, std.mem.asBytes(&rgba)), self.name);
    }
};

// Store just the slot numbers. Contexts borrow the current list for one map
// operation, so moving the table or growing the list cannot dangle a key.
const Slots = struct {
    entries: []const MaterialEntry,

    pub fn hash(self: Slots, slot: usize) u64 {
        return self.entries[slot].hash();
    }

    pub fn eql(_: Slots, l: usize, r: usize) bool {
        return l == r;
    }
};

const Lookup = struct {
    entries: []const MaterialEntry,

    pub fn hash(_: Lookup, entry: MaterialEntry) u64 {
        return entry.hash();
    }

    pub fn eql(self: Lookup, entry: MaterialEntry, slot: usize) bool {
        return entry.eql(self.entries[slot]);
    }
};

pub const DEFAULT_MATERIAL: MaterialEntry = .{
    .name = "default",
    .r = 0.8,
    .g = 0.8,
    .b = 0.8,
    .a = 1.0,
};

pub const MaterialTable = struct {
    list: std.ArrayListUnmanaged(MaterialEntry) = .empty,
    index: std.HashMapUnmanaged(usize, void, Slots, std.hash_map.default_max_load_percentage) = .empty,
    removed: usize = 0,
    /// Borrowed; must outlive the table.
    colors: *const ColorIndex,

    pub fn deinit(self: *MaterialTable, a: std.mem.Allocator) void {
        self.index.deinit(a);
        self.list.deinit(a);
    }

    /// Release the lookup before later stages compact or partition the list.
    pub fn finishInterning(self: *MaterialTable, a: std.mem.Allocator) void {
        self.index.deinit(a);
        self.index = .empty;
        self.removed = 0;
    }

    pub fn rollback(self: *MaterialTable, checkpoint: usize) void {
        if (self.list.items.len == checkpoint) return;
        if (self.index.capacity() != 0) {
            if (checkpoint == 0) {
                self.index.clearRetainingCapacity();
                self.removed = 0;
            } else {
                const slots = Slots{ .entries = self.list.items };
                for (checkpoint..self.list.items.len) |slot| {
                    const removed = self.index.removeContext(slot, slots);
                    std.debug.assert(removed);
                }
                // A long run of excluded products must not fill every free
                // bucket with tombstones and turn a miss into a full scan.
                self.removed += self.list.items.len - checkpoint;
                if (self.removed >= self.index.capacity() / 8) {
                    self.index.rehash(slots);
                    self.removed = 0;
                }
            }
        }
        self.list.shrinkRetainingCapacity(checkpoint);
    }

    pub fn entries(self: *const MaterialTable) []const MaterialEntry {
        return self.list.items;
    }

    pub fn get(self: *const MaterialTable, idx: usize) MaterialEntry {
        return self.list.items[idx];
    }

    pub fn intern(
        self: *MaterialTable,
        a: std.mem.Allocator,
        entry: MaterialEntry,
    ) std.mem.Allocator.Error!usize {
        const items = self.list.items;
        if (self.index.capacity() == 0) {
            // Most files only use a handful of styles. Avoid hashing and a
            // second allocation until a miss would grow a larger palette.
            for (items, 0..) |m, i| if (m.eql(entry)) return i;
            if (items.len < 16) {
                try self.list.append(a, entry);
                return items.len;
            }
            const slots = Slots{ .entries = items };
            try self.index.ensureTotalCapacityContext(a, @intCast(items.len + 1), slots);
            for (0..items.len) |i| self.index.putAssumeCapacityNoClobberContext(i, {}, slots);
        } else {
            if (self.index.getKeyAdapted(entry, Lookup{ .entries = items })) |slot| return slot;
            try self.index.ensureUnusedCapacityContext(a, 1, .{ .entries = items });
        }
        try self.list.append(a, entry);
        self.index.putAssumeCapacityNoClobberContext(items.len, {}, .{ .entries = self.list.items });
        return items.len;
    }

    pub fn internProduct(
        self: *MaterialTable,
        a: std.mem.Allocator,
        file: *IfcFile,
        inst: EntityInstance,
    ) std.mem.Allocator.Error!usize {
        const entry = colorForEntry(self.colors, file, inst);
        return self.intern(a, entry);
    }

    /// Per-item IfcStyledItem wins over product-level material.
    pub fn internItem(
        self: *MaterialTable,
        a: std.mem.Allocator,
        file: *IfcFile,
        product: EntityInstance,
        item_id: u64,
    ) std.mem.Allocator.Error!usize {
        const entry = colorForItemEntry(self.colors, file, product, item_id);
        return self.intern(a, entry);
    }

    /// Resolve a body item's display material without inventing a default.
    /// A direct IfcStyledItem wins over the optional product association.
    pub fn internResolvedOptional(
        self: *MaterialTable,
        a: std.mem.Allocator,
        file: *IfcFile,
        product: ?EntityInstance,
        item_id: u64,
    ) std.mem.Allocator.Error!?usize {
        if (self.colors.colorForItem(file, item_id)) |color| {
            return try self.intern(a, entryFromColor(color));
        }
        if (product) |inst| {
            if (self.colors.colorFor(file, inst.id)) |color| {
                return try self.intern(a, entryFromColor(color));
            }
        }
        return null;
    }
};

fn entryFromColor(color: color_mod.Color) MaterialEntry {
    return .{
        .name = color.name,
        .r = color.r,
        .g = color.g,
        .b = color.b,
        .a = color.a,
    };
}

pub fn colorForEntry(
    colors: *const ColorIndex,
    file: *const IfcFile,
    inst: EntityInstance,
) MaterialEntry {
    const c = colors.colorFor(file, inst.id) orelse return DEFAULT_MATERIAL;
    return entryFromColor(c);
}

pub fn colorForItemEntry(
    colors: *const ColorIndex,
    file: *const IfcFile,
    product: EntityInstance,
    item_id: u64,
) MaterialEntry {
    if (colors.colorForItem(file, item_id)) |c| {
        return entryFromColor(c);
    }
    return colorForEntry(colors, file, product);
}

fn exercisePalette(a: std.mem.Allocator) !void {
    const colors: ColorIndex = .{};
    var table: MaterialTable = .{ .colors = &colors };
    defer table.deinit(a);
    var m = DEFAULT_MATERIAL;
    for (0..128) |i| {
        m.r = @as(f32, @floatFromInt(i)) / 128;
        try std.testing.expectEqual(i, try table.intern(a, m));
    }
    const name = try a.dupe(u8, m.name);
    defer a.free(name);
    m.r = -0.0;
    m.name = name;
    try std.testing.expectEqual(0, try table.intern(a, m));
    m.name = "other";
    try std.testing.expectEqual(128, try table.intern(a, m));
    table.rollback(4);
    try std.testing.expectEqual(4, try table.intern(a, m));
    m.a = 0.5;
    try std.testing.expectEqual(5, try table.intern(a, m));
    try std.testing.expectEqual(0, try table.intern(a, table.get(0)));
    try std.testing.expectEqual(6, table.entries().len);
    table.finishInterning(a);
}

test "material palette preserves first slots, float equality and rollback across index growth" {
    try @import("../testing/allocation_failures.zig").checkAllAllocationFailures(std.testing.allocator, exercisePalette, .{});
}

test "material palette reclaims tombstones across repeated product exclusions" {
    const a = std.testing.allocator;
    const colors: ColorIndex = .{};
    var table: MaterialTable = .{ .colors = &colors };
    defer table.deinit(a);
    var m = DEFAULT_MATERIAL;
    for (0..17) |i| {
        m.b = @as(f32, @floatFromInt(i)) / 1024;
        _ = try table.intern(a, m);
    }
    for (17..1000) |i| {
        m.b = @as(f32, @floatFromInt(i)) / 1024;
        try std.testing.expectEqual(17, try table.intern(a, m));
        table.rollback(17);
        try std.testing.expect(table.removed < table.index.capacity() / 8);
    }
    for (0..17) |i| try std.testing.expectEqual(i, try table.intern(a, table.get(i)));
    table.rollback(0);
    try std.testing.expectEqual(0, table.index.count());
    try std.testing.expectEqual(0, try table.intern(a, m));
}
