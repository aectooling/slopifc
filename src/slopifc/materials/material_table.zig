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
    /// Borrowed; must outlive the table.
    colors: *const ColorIndex,

    pub fn deinit(self: *MaterialTable, a: std.mem.Allocator) void {
        self.list.deinit(a);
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
        for (self.list.items, 0..) |m, i| {
            if (std.mem.eql(u8, m.name, entry.name) and
                m.r == entry.r and m.g == entry.g and m.b == entry.b and m.a == entry.a)
            {
                return i;
            }
        }
        try self.list.append(a, entry);
        return self.list.items.len - 1;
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
