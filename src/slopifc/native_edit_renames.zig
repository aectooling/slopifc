const std = @import("std");
const edit = @import("edit/overlay.zig");
const properties = @import("edit/properties.zig");
const session = @import("native_edit_session.zig");
const Context = @import("native_edit_abi.zig").Context;
const lazy = @import("parser/lazy_value.zig");
const strings = @import("parser/step_string.zig");

const Origin = struct { request: usize, product: usize, command: ?usize };
const Names = std.StringHashMapUnmanaged(u64);
const Allocator = std.mem.Allocator;

/// Keep IDs and origins only. Command-local decoded values may already have
/// been freed when we check the final staged records.
pub const Renames = struct {
    targets: std.AutoHashMapUnmanaged(u64, Origin) = .empty,
    members: bool = false,
    sets: bool = false,
    command: ?usize = null,

    pub fn add(self: *Renames, a: Allocator, base: edit.Base, t: u16, id: u64, request: usize, product: usize) !void {
        if (edit.reference.isA(base, t, "IFCPROPERTY") or edit.reference.isA(base, t, "IFCPHYSICALQUANTITY")) {
            self.members = true;
        } else if (isSet(base, t)) {
            self.sets = true;
        } else return;
        try self.targets.put(a, id, .{ .request = request, .product = product, .command = self.command });
    }

    fn duplicate(self: *Renames, id: u64, context: *Context) void {
        const origin = self.targets.get(id).?;
        context.entity = id;
        context.attribute_name = "Name";
        context.request_index = origin.request;
        context.product_index = origin.product;
        self.command = origin.command;
    }

    fn checkMembers(self: *Renames, o: *edit.EditOverlay, base: edit.Base, a: Allocator, ids: []const u64, context: *Context) !void {
        var names: Names = .empty;
        for (ids) |id| if (self.targets.contains(id)) {
            if (try readName(a, o, base, id, 0)) |name| try names.put(a, name, id);
        };
        if (names.count() == 0) return;
        for (ids) |id| {
            const name = try readName(a, o, base, id, 0) orelse continue;
            const target = names.get(name) orelse continue;
            if (target == id) continue;
            self.duplicate(target, context);
            return error.DuplicateProperty;
        }
    }

    pub fn validate(self: *Renames, model: *session.Owner, context: *Context, cancellation: ?*session.Cancellation) !void {
        if (self.targets.count() == 0) return;
        const o = &model.overlay;
        const base = model.base();
        const schema = base.schema;
        var arena = std.heap.ArenaAllocator.init(o.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var temp = std.heap.ArenaAllocator.init(o.allocator);
        defer temp.deinit();
        const row_alloc = temp.allocator();
        var owners: std.AutoHashMapUnmanaged(u64, Names) = .empty;
        const property_set = schema.entityIndex("IFCPROPERTYSET");
        const quantity_set = schema.entityIndex("IFCELEMENTQUANTITY");
        const complex_property = schema.entityIndex("IFCCOMPLEXPROPERTY");
        const complex_quantity = schema.entityIndex("IFCPHYSICALCOMPLEXQUANTITY");
        const by_properties = schema.entityIndex("IFCRELDEFINESBYPROPERTIES").?;
        const type_object = schema.entityIndex("IFCTYPEOBJECT").?;
        // First collect only renamed sets per direct owner. A second pass
        // finds siblings on separate relationships in either row order.
        for (0..2) |pass| {
            if (pass == 1 and owners.count() == 0) break;
            for (0..edit.reference.bound(o)) |slot| {
                if (slot % 1024 == 0) try session.Cancellation.check(cancellation);
                const row: u32 = @intCast(slot);
                const state = o.stagedState(base, row);
                if (state != .record or state.record.type_id == edit.unknown_type) continue;
                const t = state.record.type_id;
                if (pass == 0 and self.members) {
                    // HasProperties / Quantities / HasQuantities in flattened STEP order.
                    const column: ?usize = if (t == property_set) 4 else if (t == quantity_set) 5 else if (t == complex_property) 3 else if (t == complex_quantity) 2 else null;
                    if (column) |index| {
                        defer _ = temp.reset(.retain_capacity);
                        const ids = try refs(row_alloc, o.bytes(base, state.record), index);
                        try self.checkMembers(o, base, row_alloc, ids, context);
                        continue;
                    }
                }
                if (!self.sets) continue;
                const relation = schema.isA(t, by_properties);
                if (!relation and !schema.isA(t, type_object)) continue;
                defer _ = temp.reset(.retain_capacity);
                const body = o.bytes(base, state.record);
                const sets = try refs(row_alloc, body, 5);
                const owner_ids = if (relation) try refs(row_alloc, body, 4) else &[_]u64{o.idAt(base, row)};
                if (pass == 1) {
                    for (owner_ids) |owner| {
                        if (owners.contains(owner)) break;
                    } else continue;
                }
                for (sets) |id| {
                    if (pass == 0 and !self.targets.contains(id)) continue;
                    const set_row = try properties.rowFor(o, base, id);
                    if (!isSet(base, o.stagedState(base, set_row).record.type_id)) continue;
                    const name = try readName(if (pass == 0) a else row_alloc, o, base, id, 2) orelse continue;
                    for (owner_ids) |owner| {
                        if (pass == 0) {
                            const entry = try owners.getOrPut(a, owner);
                            if (!entry.found_existing) entry.value_ptr.* = .empty;
                            try entry.value_ptr.put(a, name, id);
                        } else {
                            const names = owners.getPtr(owner) orelse continue;
                            const target = names.get(name) orelse continue;
                            if (target == id) continue;
                            self.duplicate(target, context);
                            return error.DuplicateOccurrenceSetName;
                        }
                    }
                }
            }
        }
    }
};

fn isSet(base: edit.Base, t: u16) bool {
    return t == base.schema.entityIndex("IFCPROPERTYSET") or t == base.schema.entityIndex("IFCELEMENTQUANTITY");
}

fn refs(a: Allocator, body: []const u8, index: usize) ![]const u64 {
    return properties.references(a, edit.EditOverlay.attr(body, index) orelse return &.{});
}

fn readName(a: Allocator, o: *edit.EditOverlay, base: edit.Base, id: u64, index: usize) !?[]const u8 {
    const body = try properties.record(o, base, id);
    const value = lazy.scan(edit.EditOverlay.attr(body, index) orelse return null) orelse return null;
    if (value.kind != .string) return null;
    return try strings.decodeStringPayloadStrict(value.payload, try a.alloc(u8, value.payload.len));
}
