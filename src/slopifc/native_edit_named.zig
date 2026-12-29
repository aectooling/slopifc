//! Named attribute and property editing, name lookup and enumeration values.
//! Mirrors packages/wasm/src/core/named-editor.ts and property-lookup.ts over
//! the generated Zig schema metadata; the indexed core owns publication.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const helpers = @import("native_edit_helpers.zig");
const edit = @import("edit/overlay.zig");
const checks = @import("edit/checks.zig");
const properties = @import("edit/properties.zig");
const requests = @import("edit/helper_requests.zig");
const lazy = @import("parser/lazy_value.zig");
const Schema = @import("schema/metadata.zig").Schema;
const vt = @import("schema/validation_types.zig");
const values = edit.values;
const a = session.a;
const Owner = session.Owner;
const Result = session.Result;
const Bytes = session.Bytes;
const Cancellation = session.Cancellation;
const Status = abi.Status;
const Error = abi.Error;
const Context = abi.Context;

// ---------------------------------------------------------------- schema

/// The TS edit-schema attribute categories (codegen/mapping.py).
pub const Category = enum { real, integer, string, boolean, logical, binary, entity, aggregate, @"enum", select, unknown };

fn nodeCategory(kind: vt.Kind) Category {
    return switch (kind) {
        .number => .real,
        .integer => .integer,
        .string => .string,
        .boolean => .boolean,
        .logical => .logical,
        .binary => .binary,
        .entity => .entity,
        .enumeration => .@"enum",
        .list, .set, .array, .bag => .aggregate,
        .select => .select,
        .unsupported => .unknown,
    };
}

pub const Attribute = struct { index: u16, category: Category, type_name: []const u8 };

fn ownStart(schema: Schema, type_id: u16) u16 {
    return if (schema.supertypeIndex(type_id)) |parent| schema.totalAttributeCount(parent) else 0;
}

/// Category of an entity's own (non-inherited) explicit attribute.
pub fn ownCategory(schema: Schema, type_id: u16, index: u16) Category {
    if (schema.attributeAggregateAt(type_id, index) != .none) return .aggregate;
    const table = schema.validationTable();
    return nodeCategory(table.node(schema.validationTypeAt(type_id, index)).kind);
}

/// TS attribute(): the most derived own declaration of `name`, walking up.
pub fn attribute(schema: Schema, type_id: u16, name: []const u8) ?Attribute {
    var current: ?u16 = type_id;
    while (current) |t| : (current = schema.supertypeIndex(t)) {
        var i = ownStart(schema, t);
        while (i < schema.totalAttributeCount(t)) : (i += 1) {
            const attr_name = schema.attributeNameAt(t, i) orelse continue;
            if (!std.mem.eql(u8, attr_name, name)) continue;
            return .{ .index = i, .category = ownCategory(schema, t, i), .type_name = schema.attributeTypeNameAt(t, i) orelse "" };
        }
    }
    return null;
}

/// TS attributeDescriptor(): the own declaration owning a slot.
pub fn descriptor(schema: Schema, type_id: u16, index: u32) ?Attribute {
    var current: ?u16 = type_id;
    while (current) |t| : (current = schema.supertypeIndex(t)) {
        const start = ownStart(schema, t);
        if (index >= start and index < schema.totalAttributeCount(t)) {
            const slot: u16 = @intCast(index);
            return .{ .index = slot, .category = ownCategory(schema, t, slot), .type_name = schema.attributeTypeNameAt(t, slot) orelse "" };
        }
    }
    return null;
}

/// Category of a defined type usable as an IfcValue wrapper.
pub fn wrapperCategory(schema: Schema, name: []const u8) ?Category {
    const table = schema.validationTable();
    const property_type = schema.entityIndex("IFCPROPERTYSINGLEVALUE") orelse return null;
    const select = table.node(schema.validationTypeAt(property_type, 2));
    const member = table.selectMember(select, name) orelse return null;
    return nodeCategory(table.node(member).kind);
}

pub fn matches(category: Category, value: values.Value) bool {
    return switch (value) {
        .omitted, .derived => true,
        .string => category == .string,
        .real32, .real64 => category == .real,
        .integer => category == .real or category == .integer,
        .boolean => category == .boolean or category == .logical,
        .logical => category == .logical,
        .enumeration => category == .@"enum",
        .binary => category == .binary,
        .list => category == .aggregate,
        .ref => category == .entity,
        .typed => false,
    };
}

/// Enumeration literal sets by type name, from the generated enumeration
/// registry (the TS `ifcEnumerationValues` keys). Null when the schema
/// declares no such enumeration.
pub fn enumerationContains(schema: Schema, type_name: []const u8, literal: []const u8) ?bool {
    const node = schema.enumerationNode(type_name) orelse return null;
    return schema.validationTable().enumContains(node, literal);
}

// ---------------------------------------------------------------- committed reads

fn rowOf(model: *Owner, id: u64) ?u32 {
    return properties.rowFor(&model.overlay, model.base(), id) catch null;
}
pub fn typeOf(model: *Owner, id: u64) ?u16 {
    const row = rowOf(model, id) orelse return null;
    const t = model.overlay.stagedState(model.base(), row).record.type_id;
    return if (t == edit.unknown_type) null else t;
}
pub fn attributeCount(model: *Owner, id: u64) u32 {
    const body = properties.record(&model.overlay, model.base(), id) catch return 0;
    return edit.EditOverlay.attrCount(body);
}
pub fn attributeValue(model: *Owner, id: u64, index: usize) ?lazy.Value {
    const body = properties.record(&model.overlay, model.base(), id) catch return null;
    return lazy.scan(edit.EditOverlay.attr(body, index) orelse return null);
}
/// TS refs(): flattened references of a list or typed value.
pub fn refs(value: ?lazy.Value, scratch: std.mem.Allocator) ![]u64 {
    var out: std.ArrayList(u64) = .empty;
    if (value) |v| try collect(v, &out, scratch);
    return out.items;
}
fn collect(value: lazy.Value, out: *std.ArrayList(u64), scratch: std.mem.Allocator) !void {
    switch (value.kind) {
        .ref => try out.append(scratch, value.ref),
        .list, .typed => {
            var it = lazy.ElementIterator.init(value.inner);
            while (it.next()) |element| if (lazy.scan(element)) |child| try collect(child, out, scratch);
        },
        else => {},
    }
}
/// TS getString(): string or enumeration payload, decoded.
pub fn text(model: *Owner, id: u64, index: usize, scratch: std.mem.Allocator) ?[]const u8 {
    const value = attributeValue(model, id, index) orelse return null;
    return switch (value.kind) {
        .enum_ => value.payload,
        .string => lazy.decodeString(value.payload, scratch.alloc(u8, value.payload.len) catch return null),
        else => null,
    };
}
fn namedIndex(model: *Owner, id: u64, name: []const u8) ?u16 {
    const t = typeOf(model, id) orelse return null;
    return model.schema.attrIndex(t, name);
}
/// Infer the scalar wrapper from the value or the referenced enumeration.
pub fn propertyType(model: *Owner, property: u64, scratch: std.mem.Allocator) !?[]const u8 {
    const kind = typeOf(model, property);
    if (kind == model.schema.entityIndex("IFCPROPERTYENUMERATEDVALUE")) {
        const choices = try properties.Enumeration.read(&model.overlay, model.base(), property);
        return try std.ascii.allocUpperString(scratch, choices.wrapper orelse return null);
    }
    if (kind != model.schema.entityIndex("IFCPROPERTYSINGLEVALUE")) return null;
    const value = attributeValue(model, property, 2) orelse return null;
    if (value.kind != .typed) return null;
    return try std.ascii.allocUpperString(scratch, value.payload);
}

// ---------------------------------------------------------------- name lookup

pub const Found = struct { set: u64 = 0, property: u64 = 0, inherited: bool = false };

/// One relationship pass for a whole selection (TS createPropertyNameLookup).
pub const Lookup = struct {
    model: *Owner,
    scratch: std.mem.Allocator,
    direct: std.AutoHashMapUnmanaged(u64, std.ArrayList(u64)) = .empty,
    inherited: std.AutoHashMapUnmanaged(u64, std.ArrayList(u64)) = .empty,
    definitions: std.AutoHashMapUnmanaged(u64, ?Definition) = .empty,

    const Definition = struct { name: ?[]const u8, properties: std.StringHashMapUnmanaged(std.ArrayList(u64)) };

    pub fn init(model: *Owner, products: []const u64, scratch: std.mem.Allocator, context: *Context) !Lookup {
        var self: Lookup = .{ .model = model, .scratch = scratch };
        var requested: std.AutoHashMapUnmanaged(u64, void) = .empty;
        for (products) |id| try requested.put(scratch, id, {});
        for (products) |id| if (rowOf(model, id) == null) {
            context.entity = id;
            return error.UnknownEntity;
        };
        const schema = model.schema;
        const by_properties = schema.entityIndex("IFCRELDEFINESBYPROPERTIES").?;
        const by_type = schema.entityIndex("IFCRELDEFINESBYTYPE").?;
        var types: std.AutoHashMapUnmanaged(u64, []u64) = .empty;
        for (products) |id| {
            if (schema.isA(typeOf(model, id).?, schema.entityIndex("IFCTYPEOBJECT").?))
                try appendTo(&self.direct, scratch, id, try self.typeSets(id, &types));
        }
        // The result does not depend on relationship order: a name either
        // matches one set, or the lookup refuses as ambiguous. A prepared
        // reference index replaces the full relationship pass with each
        // product's exact holders; without one, use one pass like TS.
        if (model.overlay.reference_index != null) {
            // A relationship can hold the whole selection: read each once, not
            // once per product, and not once per staged command either.
            var own: properties.Memberships = .init(scratch);
            const memberships = model.memberships orelse &own;
            const reference_types = edit.reference.holderTypes(model.base(), &.{ "IFCRELDEFINESBYPROPERTIES", "IFCRELDEFINESBYTYPE" });
            var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
            for (products) |product| {
                if ((try seen.getOrPut(scratch, product)).found_existing) continue;
                for (try model.overlay.referenceHoldersOfTypes(model.base(), product, reference_types, scratch)) |holder| {
                    const t = typeOf(model, holder) orelse continue;
                    const direct = schema.isA(t, by_properties);
                    if (!direct and t != by_type) continue;
                    const item = memberships.get(&model.overlay, model.base(), holder) catch |err| {
                        if (err == error.OutOfMemory) return err;
                        continue; // Too malformed to assign anything.
                    };
                    if (!item.has(product)) continue;
                    if (direct) {
                        try appendTo(&self.direct, scratch, product, item.definitions);
                    } else for (item.definitions) |type_id|
                        try appendTo(&self.inherited, scratch, product, try self.typeSets(type_id, &types));
                }
            }
            return self;
        }
        if (model.overlay.pending != null) {
            // Staged commands: one pass over the staged view, which includes
            // relationships created by earlier commands of the transaction.
            const o = &model.overlay;
            const base = model.base();
            for (0..edit.reference.bound(o)) |row| {
                const state = o.stagedState(base, @intCast(row));
                if (state != .record) continue;
                const t = state.record.type_id;
                const direct = schema.isA(t, by_properties);
                if (!direct and t != by_type) continue;
                try self.relationship(o.idAt(base, @intCast(row)), direct, &requested, &types);
            }
            return self;
        }
        const reader = model.committedReader();
        const bound = model.overlay.slotHighWater();
        var slot: u32 = 0;
        while (slot < bound) : (slot += 1) {
            const t = reader.liveType(slot) orelse continue;
            const direct = schema.isA(t, by_properties);
            if (!direct and t != by_type) continue;
            try self.relationship(reader.idAt(slot), direct, &requested, &types);
        }
        return self;
    }
    /// Append one relationship's sets for its requested members.
    fn relationship(self: *Lookup, id: u64, by_properties: bool, requested: *const std.AutoHashMapUnmanaged(u64, void), types: *std.AutoHashMapUnmanaged(u64, []u64)) !void {
        const model = self.model;
        const scratch = self.scratch;
        if (attributeCount(model, id) < 6) return;
        const related = try refs(attributeValue(model, id, 4), scratch);
        var selected: std.ArrayList(u64) = .empty;
        for (related) |member| if (requested.contains(member)) try selected.append(scratch, member);
        if (selected.items.len == 0) return;
        if (by_properties) {
            const sets = try refs(attributeValue(model, id, 5), scratch);
            for (selected.items) |member| try appendTo(&self.direct, scratch, member, sets);
            return;
        }
        var sets: std.ArrayList(u64) = .empty;
        for (try refs(attributeValue(model, id, 5), scratch)) |type_id| try sets.appendSlice(scratch, try self.typeSets(type_id, types));
        for (selected.items) |member| try appendTo(&self.inherited, scratch, member, sets.items);
    }
    fn typeSets(self: *Lookup, type_id: u64, types: *std.AutoHashMapUnmanaged(u64, []u64)) ![]const u64 {
        const model = self.model;
        const entry = try types.getOrPut(self.scratch, type_id);
        if (!entry.found_existing) {
            entry.value_ptr.* = if (rowOf(model, type_id) != null and attributeCount(model, type_id) >= 6) try refs(attributeValue(model, type_id, 5), self.scratch) else &.{};
        }
        return entry.value_ptr.*;
    }
    fn appendTo(map: *std.AutoHashMapUnmanaged(u64, std.ArrayList(u64)), scratch: std.mem.Allocator, id: u64, sets: []const u64) !void {
        const entry = try map.getOrPut(scratch, id);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.appendSlice(scratch, sets);
    }
    fn definition(self: *Lookup, id: u64) !?*Definition {
        const entry = try self.definitions.getOrPut(self.scratch, id);
        if (!entry.found_existing) {
            entry.value_ptr.* = null;
            const model = self.model;
            const quantity = typeOf(model, id) == model.schema.entityIndex("IFCELEMENTQUANTITY");
            const index_members: usize = if (quantity) 5 else 4;
            if ((quantity or typeOf(model, id) == model.schema.entityIndex("IFCPROPERTYSET")) and attributeCount(model, id) > index_members) {
                var def: Definition = .{ .name = text(model, id, namedIndex(model, id, "Name").?, self.scratch), .properties = .empty };
                for (try refs(attributeValue(model, id, index_members), self.scratch)) |property| {
                    if (rowOf(model, property) == null or attributeCount(model, property) == 0) continue;
                    const index = namedIndex(model, property, "Name") orelse continue;
                    const name = text(model, property, index, self.scratch) orelse continue;
                    const slot = try def.properties.getOrPut(self.scratch, name);
                    if (!slot.found_existing) slot.value_ptr.* = .empty;
                    try slot.value_ptr.append(self.scratch, property);
                }
                entry.value_ptr.* = def;
            }
        }
        return if (entry.value_ptr.*) |*def| def else null;
    }
    /// Occurrence routes take precedence over type routes.
    pub fn find(self: *Lookup, id: u64, set_name: []const u8, property_name: []const u8, context: *Context) !Found {
        var missing: ?Found = null;
        for ([_]bool{ false, true }) |from_type| {
            const list = (if (from_type) self.inherited.get(id) else self.direct.get(id)) orelse std.ArrayList(u64).empty;
            var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
            var match: ?Found = null;
            var first: ?u64 = null;
            var matching: usize = 0;
            for (list.items) |set_id| {
                if ((try seen.getOrPut(self.scratch, set_id)).found_existing) continue;
                const def = (try self.definition(set_id)) orelse continue;
                if (def.name == null or !std.mem.eql(u8, def.name.?, set_name)) continue;
                matching += 1;
                if (first == null) first = set_id;
                const props = def.properties.get(property_name) orelse continue;
                if (props.items.len > 1) {
                    context.entity = id;
                    return error.DuplicateProperty;
                }
                if (props.items.len == 1) {
                    if (match != null) {
                        context.entity = id;
                        return error.AmbiguousOccurrenceSet;
                    }
                    match = .{ .set = set_id, .property = props.items[0], .inherited = from_type };
                }
            }
            if (match) |found| return found;
            if (missing == null and matching > 1) {
                context.entity = id;
                return error.AmbiguousOccurrenceSet;
            }
            if (missing == null and matching != 0) missing = .{ .set = first.?, .inherited = from_type };
        }
        return missing orelse .{};
    }
};

fn writeFound(json: *std.json.Stringify, found: Found) !void {
    if (found.property == 0) return json.write(null);
    var buffer: [2][20]u8 = undefined;
    try json.beginObject();
    try json.objectField("propertySet");
    try json.write(std.fmt.bufPrint(&buffer[0], "{d}", .{found.set}) catch unreachable);
    try json.objectField("property");
    try json.write(std.fmt.bufPrint(&buffer[1], "{d}", .{found.property}) catch unreachable);
    try json.objectField("inherited");
    try json.write(found.inherited);
    try json.endObject();
}

fn findQuery(model: *Owner, context: *Context, products: []const u64, set_name: []const u8, property_name: []const u8, batch: bool) !*Result {
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    for (products, 0..) |id, index| if (id == 0) {
        context.request_index = index;
        return error.InvalidEntityId;
    };
    var lookup = try Lookup.init(model, products, scratch.allocator(), context);
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    var json: std.json.Stringify = .{ .writer = &output.writer };
    if (batch) try json.beginArray();
    for (products) |id| try writeFound(&json, try lookup.find(id, set_name, property_name, context));
    if (batch) try json.endArray();
    return helpers.bytesResult(model, output.written());
}
/// JSON `{"propertySet","property","inherited"}` (decimal-string IDs) or null.
pub export fn slopifc_native_edit_find_property_by_name(owner: ?*Owner, id: u64, set: ?[*]const u8, set_len: u64, property: ?[*]const u8, property_len: u64, out: ?*?*Result, err_out: ?*?*Error) Status {
    helpers.clearOut(out);
    var context: Context = .{};
    const set_name = abi.readSlice(u8, set, set_len) catch |err| return abi.fail(err_out, err, .{});
    const property_name = abi.readSlice(u8, property, property_len) catch |err| return abi.fail(err_out, err, .{});
    var single = [1]u64{id};
    return (helpers.Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, findQuery, .{ @as([]const u64, &single), set_name, property_name, false });
}
/// JSON array in input order; one relationship pass for the whole selection.
pub export fn slopifc_native_edit_find_properties_by_name(owner: ?*Owner, ids_ptr: ?[*]const u64, count: u64, set: ?[*]const u8, set_len: u64, property: ?[*]const u8, property_len: u64, out: ?*?*Result, err_out: ?*?*Error) Status {
    helpers.clearOut(out);
    var context: Context = .{};
    const products = helpers.ids(ids_ptr, count) catch |err| return abi.fail(err_out, err, .{});
    const set_name = abi.readSlice(u8, set, set_len) catch |err| return abi.fail(err_out, err, .{});
    const property_name = abi.readSlice(u8, property, property_len) catch |err| return abi.fail(err_out, err, .{});
    return (helpers.Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, findQuery, .{ products, set_name, property_name, true });
}

// ---------------------------------------------------------------- named options

// Shared helper bit values (see native_edit_helpers.zig): one bit per concept.
pub const flag_create: u32 = 1 << 1;
pub const flag_products: u32 = 1 << 3;
pub const flag_convert: u32 = 1 << 4;
pub const flag_value_type: u32 = 1 << 5;
const named_property_flags: u32 = helpers.flag_expected | flag_create | helpers.flag_random_bytes | flag_products | flag_convert | flag_value_type;

/// setAttribute/setAttributes options. Present products replace the
/// positional ID and must start with it when both are given.
pub const NamedOptions = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(NamedOptions),
    reserved: u64 = 0,
    /// EXPECTED_REVISION, PRODUCTS (products present).
    flags: u32 = 0,
    reserved_flags: u32 = 0,
    expected_revision: u64 = 0,
    products: ?[*]const u64 = null,
    product_count: u64 = 0,
    cancellation: ?*Cancellation = null,
};

pub const NamedAttributeEdit = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(NamedAttributeEdit),
    reserved: u64 = 0,
    /// EXPECTED_REVISION, PRODUCTS (products present).
    flags: u32 = 0,
    reserved_flags: u32 = 0,
    expected_revision: u64 = 0,
    express_id: u64 = 0,
    name: Bytes = .{},
    products: ?[*]const u64 = null,
    product_count: u64 = 0,
    value_wire_version: u32 = 1,
    reserved_value: u32 = 0,
    value: Bytes = .{},
};

pub const Renames = @import("native_edit_renames.zig").Renames;

const Named = struct {
    expected: ?u64 = null,
    products: ?[]const u64 = null,
    cancellation: ?*Cancellation = null,
};

fn namedOptions(input: ?*const NamedOptions) !Named {
    const options = input orelse return .{};
    if (options.abi_version != 1 or options.descriptor_size < @sizeOf(NamedOptions) or options.reserved != 0 or options.reserved_flags != 0 or
        options.flags & ~(helpers.flag_expected | flag_products) != 0) return error.InvalidArgument;
    return .{
        .expected = if (options.flags & helpers.flag_expected != 0) options.expected_revision else null,
        .products = if (options.flags & flag_products != 0) try helpers.ids(options.products, options.product_count) else null,
        .cancellation = options.cancellation,
    };
}

/// TS selection(): products from the target object, the options, or the
/// positional ID. `id` zero denotes the object form.
fn selection(id: u64, target_products: ?[]const u64, option_products: ?[]const u64, scratch: std.mem.Allocator, context: *Context) ![]const u64 {
    const object = id == 0 and target_products != null;
    const list: []const u64 = if (object) target_products.? else option_products orelse try scratch.dupe(u64, &.{id});
    for (list, 0..) |item, index| if (item == 0) {
        context.product_index = index;
        return error.InvalidEntityId;
    };
    if (list.len == 0) return error.EmptyProducts;
    if (object and option_products != null) return error.AmbiguousSelection;
    if (!object and option_products != null and list[0] != id) {
        context.entity = id;
        return error.AmbiguousSelection;
    }
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (list) |item| if ((try seen.getOrPut(scratch, item)).found_existing) return error.DuplicateProduct;
    return list;
}

const Staged = struct { id: u64, attribute: u32, value: values.Value, request_index: usize, product_index: usize };

fn stageAttributes(model: *Owner, edits: []const NamedAttributeEdit, decoded: []const values.Value, options: Named, scratch: std.mem.Allocator, context: *Context, renames: *Renames) !*Result {
    try model.checkOpen();
    try model.checkRevision(options.expected);
    try Cancellation.check(options.cancellation);
    try helpers.checkIdle(model);
    if (edits.len == 0) return error.InvalidArgument;
    if (options.products != null and edits.len > 1) return error.AmbiguousSelection;
    const schema = model.schema;
    var staged: std.ArrayList(Staged) = .empty;
    var pairs: std.AutoHashMapUnmanaged(struct { u64, u32 }, void) = .empty;
    var products: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    for (edits, decoded, 0..) |row, value, request_index| {
        errdefer if (context.request_index == null) {
            context.request_index = request_index;
        };
        try model.checkRevision(if (row.flags & helpers.flag_expected != 0) row.expected_revision else null);
        const own_products: ?[]const u64 = if (row.flags & flag_products != 0) try helpers.ids(row.products, row.product_count) else null;
        const list = try selection(row.express_id, null, own_products orelse options.products, scratch, context);
        const name = try row.name.slice();
        for (list, 0..) |id, product_index| {
            errdefer {
                if (context.product_index == null) context.product_index = product_index;
                if (context.entity == 0) context.entity = id;
            }
            try helpers.requireTarget(model, id, null, context);
            const type_id = typeOf(model, id).?;
            const type_name = schema.entityName(type_id);
            const attr = attribute(schema, type_id, name) orelse {
                context.entity = id;
                context.entity_type = type_name;
                context.attribute_name = name;
                return error.AttributeNotFound;
            };
            // A SELECT can expose a scalar (e.g. IfcValue), but an aggregate
            // or reference wrapped in a typed value is still structural.
            const scalar_select = attr.category == .select and value == .typed and switch (value.typed.value.*) {
                .list, .ref, .typed, .omitted, .derived => false,
                else => true,
            };
            if (std.mem.eql(u8, name, "GlobalId") or std.mem.eql(u8, name, "OwnerHistory") or attr.category == .entity or attr.category == .aggregate or (attr.category == .select and !scalar_select)) {
                context.entity = id;
                context.entity_type = type_name;
                context.attribute_name = name;
                return if (std.mem.eql(u8, name, "GlobalId") or std.mem.eql(u8, name, "OwnerHistory")) error.IdentityAttribute else error.StructuralAttribute;
            }
            if (!scalar_select and !matches(attr.category, value)) {
                context.entity = id;
                context.entity_type = type_name;
                context.attribute_name = name;
                context.expected_kind = @tagName(attr.category);
                context.received_kind = @tagName(value);
                return error.WrongValueKind;
            }
            if ((try pairs.getOrPut(scratch, .{ id, attr.index })).found_existing) {
                context.request_index = request_index;
                context.product_index = product_index;
                context.entity = id;
                context.entity_type = type_name;
                context.attribute_name = name;
                return error.DuplicateAttribute;
            }
            if (std.mem.eql(u8, name, "Name")) try renames.add(scratch, model.base(), type_id, id, request_index, product_index);
            try products.put(scratch, id, {});
            try staged.append(scratch, .{ .id = id, .attribute = attr.index, .value = value, .request_index = request_index, .product_index = product_index });
        }
    }
    return commitStaged(model, staged.items, products.keys(), options, context, renames);
}

/// TS commit(): domain checks, then the indexed core transaction.
fn commitStaged(model: *Owner, staged: []const Staged, products: []const u64, options: Named, context: *Context, renames: *Renames) !*Result {
    const schema = model.schema;
    for (staged) |item| {
        const type_id = typeOf(model, item.id).?;
        const desc = descriptor(schema, type_id, item.attribute);
        helpers.checkDomain(model, item.value, if (desc) |d| d.type_name else null, context) catch |err| {
            context.request_index = item.request_index;
            context.product_index = item.product_index;
            context.entity = item.id;
            context.entity_type = schema.entityName(type_id);
            context.attribute = item.attribute;
            if (desc) |d| {
                context.attribute_name = schema.attributeNameAt(type_id, d.index);
                if (err == error.InvalidValue) {
                    context.expected_kind = @tagName(d.category);
                    context.expected_type = d.type_name;
                }
            }
            return err;
        };
    }
    const old = model.cursor();
    const retry_mark = model.retryMark();
    const result = try helpers.mutationResult(staged.len);
    errdefer result.release();
    const extra = try Extra();
    result.helper = extra;
    extra.routes = try a.alloc(properties.ValueRoute, products.len);
    for (products, extra.routes) |id, *route| route.* = .{ .product = id, .set = 0, .property = 0 };
    extra.finish();
    const saved_context = context.*;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        stageAndPublishNamed(model, staged, result, old, options, context, renames) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.recoverFromOom(retry_mark)) {
                context.* = saved_context;
                continue;
            }
            return err;
        };
        break;
    }
    return result;
}

fn stageAndPublishNamed(model: *Owner, staged: []const Staged, result: *Result, old: session.Cursor, options: Named, context: *Context, renames: *Renames) !void {
    const o = &model.overlay;
    try helpers.beginOverlay(model);
    errdefer if (!model.staging) o.abort();
    for (staged) |item| {
        try Cancellation.check(options.cancellation);
        checks.set(o, model.base(), item.id, item.attribute, item.value) catch |err| {
            context.request_index = item.request_index;
            context.product_index = item.product_index;
            context.entity = item.id;
            context.attribute = item.attribute;
            context.detail = o.last_write_failure;
            return err;
        };
    }
    try Cancellation.check(options.cancellation);
    try model.checkOpen();
    // A staged command leaves the final checks and publication to apply_commands.
    if (model.staging) return;
    try renames.validate(model, context, options.cancellation);
    try reserve(result, model);
    const summary = o.commit(model.base()) catch |err| {
        if (o.last_write_failure) |detail| {
            context.detail = detail;
            var i = staged.len;
            while (i != 0) {
                i -= 1;
                if (staged[i].id == detail.entity and staged[i].attribute == detail.attribute) {
                    context.request_index = staged[i].request_index;
                    context.product_index = staged[i].product_index;
                    break;
                }
            }
        }
        return err;
    };
    model.mutation(result, summary, old);
}
fn reserve(result: *Result, model: *Owner) !void {
    const pending = model.overlay.pending orelse return;
    const bound = pending.changes.items.len + pending.created.items.len;
    if (result.ids.len < bound) result.ids = try a.realloc(result.ids, bound);
}
fn Extra() !*helpers.Extra {
    return helpers.Extra.create();
}

fn attributesAbi(owner: ?*Owner, edits: []const NamedAttributeEdit, input: ?*const NamedOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    helpers.clearOut(out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{};
    var renames: Renames = .{};
    target.* = setAttributesLocked(model, edits, input, scratch.allocator(), &context, &renames) catch |err| return abi.fail(err_out, err, context);
    return .ok;
}

/// set_attributes under the owner lock: decode, check names and stage (or publish).
pub fn setAttributesLocked(model: *Owner, edits: []const NamedAttributeEdit, input: ?*const NamedOptions, scratch: std.mem.Allocator, context: *Context, renames: *Renames) !*Result {
    const options = try namedOptions(input);
    const decoded = try scratch.alloc(values.Decoded, edits.len);
    const decoded_values = try scratch.alloc(values.Value, edits.len);
    var n: usize = 0;
    defer for (decoded[0..n]) |*d| d.deinit();
    // Error context can borrow decoded text; own it before the defer above frees it.
    errdefer abi.ownText(context, scratch);
    for (edits, 0..) |row, i| {
        errdefer context.* = .{ .request_index = i };
        if (row.abi_version != 1 or row.descriptor_size != @sizeOf(NamedAttributeEdit) or row.reserved != 0 or row.reserved_flags != 0 or row.reserved_value != 0 or
            row.value_wire_version != 1 or row.flags & ~(helpers.flag_expected | flag_products) != 0) return error.InvalidArgument;
        decoded[i] = try values.decode(a, try row.value.slice());
        n += 1;
        decoded_values[i] = decoded[i].value;
    }
    context.* = .{ .expected = options.expected, .current = model.overlay.revision };
    return stageAttributes(model, edits, decoded_values, options, scratch, context, renames) catch |err| {
        if (err == error.RevisionChanged and context.expected == null) {
            for (edits) |row| if (row.flags & helpers.flag_expected != 0 and row.expected_revision != model.overlay.revision) {
                context.expected = row.expected_revision;
                break;
            };
        }
        return err;
    };
}

pub export fn slopifc_native_edit_set_attributes(owner: ?*Owner, edits: ?[*]const NamedAttributeEdit, count: u64, input: ?*const NamedOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    helpers.clearOut(out);
    const rows = abi.readSlice(NamedAttributeEdit, edits, count) catch |err| return abi.fail(err_out, err, .{});
    return attributesAbi(owner, rows, input, out, err_out);
}
/// id zero with options.products is the `{ products }` target form.
pub export fn slopifc_native_edit_set_attribute(owner: ?*Owner, id: u64, name: ?[*]const u8, len: u64, value_wire_version: u32, value: ?[*]const u8, value_len: u64, input: ?*const NamedOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    helpers.clearOut(out);
    abi.reset(err_out);
    const options = namedOptions(input) catch |err| return abi.fail(err_out, err, .{});
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    var context: Context = .{};
    const selected = selection(id, options.products, if (id == 0) null else options.products, scratch.allocator(), &context) catch |err| return abi.fail(err_out, err, context);
    const row: NamedAttributeEdit = .{
        .express_id = selected[0],
        .name = .{ .ptr = name, .len = len },
        .flags = flag_products,
        .products = selected.ptr,
        .product_count = selected.len,
        .value_wire_version = value_wire_version,
        .value = .{ .ptr = value, .len = value_len },
    };
    var copy: NamedOptions = if (input) |i| i.* else .{};
    copy.flags &= ~flag_products;
    return attributesAbi(owner, &.{row}, &copy, out, err_out);
}

// ---------------------------------------------------------------- named properties

pub const NamedPropertyOptions = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(NamedPropertyOptions),
    reserved: u64 = 0,
    /// EXPECTED_REVISION, CREATE, RANDOM_BYTES, PRODUCTS, CONVERT (requires
    /// VALUE_TYPE), VALUE_TYPE: the shared helper bits.
    flags: u32 = 0,
    /// 0 only-this, 1 shared.
    scope: u32 = 0,
    expected_revision: u64 = 0,
    products: ?[*]const u64 = null,
    product_count: u64 = 0,
    value_type: Bytes = .{},
    owner_history: helpers.OwnerHistoryInput = .{},
    random_bytes: Bytes = .{},
    cancellation: ?*Cancellation = null,
};

fn categoryName(category: ?Category) []const u8 {
    return if (category) |c| @tagName(c) else "an explicit valueType";
}

fn setPropertyNamed(model: *Owner, id: u64, set_name: []const u8, property_name: []const u8, input: values.Value, options: NamedPropertyOptions, scratch: std.mem.Allocator, context: *Context) !*Result {
    try model.checkOpen();
    const expected = if (options.flags & helpers.flag_expected != 0) options.expected_revision else null;
    try model.checkRevision(expected);
    try helpers.checkIdle(model);
    const option_products: ?[]const u64 = if (options.flags & flag_products != 0) try helpers.ids(options.products, options.product_count) else null;
    const ids = try selection(id, option_products, if (id == 0) null else option_products, scratch, context);
    if (options.scope > 1) return error.InvalidArgument;
    const create = options.flags & flag_create != 0;
    const convert = options.flags & flag_convert != 0;
    const value_type: ?[]const u8 = if (options.flags & flag_value_type != 0) try options.value_type.slice() else null;
    for (ids, 0..) |product, index| {
        helpers.requireTarget(model, product, "IFCOBJECTDEFINITION", context) catch |err| {
            context.request_index = index;
            context.product_index = index;
            return err;
        };
    }
    var lookup = try Lookup.init(model, ids, scratch, context);
    var edits: std.ArrayList(requests.ValueRequest) = .empty;
    const Members = std.ArrayList(u64);
    var members: std.ArrayList(Members) = .empty;
    var slots: std.AutoHashMapUnmanaged(struct { u64, u64 }, u32) = .empty;
    const hint: ?[]const u8 = if (value_type) |t| try std.ascii.allocUpperString(scratch, t) else null;
    for (ids, 0..) |product, request_index| {
        errdefer {
            if (context.request_index == null) context.request_index = request_index;
            if (context.product_index == null) context.product_index = request_index;
            if (context.entity == 0) context.entity = product;
            if (context.set_name == null) context.set_name = set_name;
            if (context.property_name == null) context.property_name = property_name;
        }
        const found = try lookup.find(product, set_name, property_name, context);
        const entity_type = model.schema.entityName(typeOf(model, product).?);
        context.entity_type = entity_type;
        if (found.set == 0) {
            context.entity = product;
            return error.PropertyNotFound;
        }
        if (found.property == 0 and !create) {
            context.entity = product;
            context.property_set_id = found.set;
            return error.PropertyNotFound;
        }
        if (found.property == 0 and value_type == null) {
            context.entity = product;
            return error.InvalidArgument;
        }
        const quantity = typeOf(model, found.set) == model.schema.entityIndex("IFCELEMENTQUANTITY");
        if (quantity and (convert or hint != null or found.property == 0)) return error.InvalidPropertyRequest;
        const expected_wrapper = if (found.property != 0) try propertyType(model, found.property, scratch) else null;
        context.entity = product;
        context.property_id = found.property;
        context.property_set_id = found.set;
        if (convert and value_type == null) return error.InvalidArgument;
        const received_kind = if (input == .typed) @tagName(input.typed.value.*) else @tagName(input);
        if (expected_wrapper != null and hint != null and !std.mem.eql(u8, hint.?, expected_wrapper.?) and !convert) {
            context.expected_kind = expected_wrapper;
            context.received_kind = received_kind;
            return error.PropertyTypeChange;
        }
        const supplied: ?[]const u8 = if (input == .typed) try std.ascii.allocUpperString(scratch, input.typed.name) else null;
        const wrapper: ?[]const u8 = if (convert)
            hint orelse expected_wrapper
        else if (expected_wrapper == null)
            hint orelse supplied
        else
            expected_wrapper;
        const payload = if (input == .typed) input.typed.value.* else input;
        const category = if (wrapper) |w| wrapperCategory(model.schema, w) else null;
        if (!quantity and input != .omitted and (wrapper == null or category == null or !matches(category.?, payload) or payload == .derived or
            (supplied != null and !std.mem.eql(u8, supplied.?, wrapper.?))))
        {
            context.expected_kind = if (wrapper) |w| w else "an explicit valueType for an untyped/empty value";
            context.received_kind = @tagName(payload);
            return error.PropertyTypeChange;
        }
        var value = input;
        if (!quantity and input != .typed and input != .omitted) {
            const boxed = try scratch.create(values.Value);
            boxed.* = input;
            value = .{ .typed = .{ .name = wrapper.?, .value = boxed } };
        }
        const slot = try slots.getOrPut(scratch, .{ found.set, found.property });
        if (!slot.found_existing) {
            slot.value_ptr.* = @intCast(edits.items.len);
            try members.append(scratch, .empty);
        }
        try members.items[slot.value_ptr.*].append(scratch, product);
        if (!slot.found_existing) try edits.append(scratch, .{
            .products = &.{},
            .set = found.set,
            .property = found.property,
            .create_name = if (found.property == 0) property_name else null,
            .value = value,
            .shared = options.scope == 1,
            .value_type = if (convert or expected_wrapper == null) value_type else null,
            .owner_history = try helpers.ownerHistory(options.owner_history),
        });
        context.* = .{ .expected = context.expected, .current = context.current };
    }
    for (edits.items, members.items) |*request, list| request.products = list.items;
    // Routes in request order; the result reports them in selection order.
    var total: usize = 0;
    for (edits.items) |e| total += e.products.len;
    const routes = try scratch.alloc(properties.ValueRoute, total);
    const settings: helpers.Settings = .{
        .expected = expected,
        .random = if (options.flags & helpers.flag_random_bytes != 0) try options.random_bytes.slice() else null,
        .cancellation = options.cancellation,
    };
    const result = helpers.setValues(model, edits.items, &.{}, settings, routes, ids, scratch, context) catch |err| {
        if (context.request_index) |index| if (index < edits.items.len) {
            const request = edits.items[index];
            const product = for (request.products) |p| {
                if (p == context.entity) break p;
            } else request.products[0];
            const position = std.mem.indexOfScalar(u64, ids, product) orelse 0;
            context.request_index = position;
            context.product_index = position;
        };
        return err;
    };
    return result;
}

/// Edit one named scalar property (TS setProperty). id zero with products
/// is the `{ products }` target form. The value is one value-wire v1 value;
/// untyped scalars take the existing or explicit wrapper.
pub export fn slopifc_native_edit_set_property(owner: ?*Owner, id: u64, set: ?[*]const u8, set_len: u64, property: ?[*]const u8, property_len: u64, value_wire_version: u32, value: ?[*]const u8, value_len: u64, input: ?*const NamedPropertyOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    helpers.clearOut(out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{};
    target.* = setPropertyLocked(model, id, .{ .ptr = set, .len = set_len }, .{ .ptr = property, .len = property_len }, value_wire_version, .{ .ptr = value, .len = value_len }, input, scratch.allocator(), &context) catch |err| return abi.fail(err_out, err, context);
    return .ok;
}

/// set_property under the owner lock: decode, resolve names over the staged
/// view and stage (or publish).
pub fn setPropertyLocked(model: *Owner, id: u64, set: Bytes, property: Bytes, value_wire_version: u32, value: Bytes, input: ?*const NamedPropertyOptions, scratch: std.mem.Allocator, context: *Context) !*Result {
    const options: NamedPropertyOptions = if (input) |i| i.* else .{};
    if (options.abi_version != 1 or options.descriptor_size < @sizeOf(NamedPropertyOptions) or options.reserved != 0 or value_wire_version != 1 or
        options.flags & ~named_property_flags != 0) return error.InvalidArgument;
    const set_name = try set.slice();
    const property_name = try property.slice();
    var decoded = try values.decode(a, try value.slice());
    defer decoded.deinit();
    // Error context can borrow decoded text; own it before the defer above frees it.
    errdefer abi.ownText(context, scratch);
    context.* = .{ .expected = if (options.flags & helpers.flag_expected != 0) options.expected_revision else null, .current = model.overlay.revision };
    return setPropertyNamed(model, id, set_name, property_name, decoded.value, options, scratch, context);
}
