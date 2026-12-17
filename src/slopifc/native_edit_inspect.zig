//! Edit inspection and property scope. Mirrors the TS session projections in
//! packages/wasm/src/snapshot/edit-inspection.ts and edit-context.ts
//! (readPropertyScope) over the committed native state, one revision per result.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const helpers = @import("native_edit_helpers.zig");
const named = @import("native_edit_named.zig");
const relations = @import("semantic/relation_index.zig");
const lazy = @import("parser/lazy_value.zig");
const Schema = @import("schema/metadata.zig").Schema;
const a = session.a;
const Owner = session.Owner;
const Result = session.Result;
const Cancellation = session.Cancellation;
const Status = abi.Status;
const Error = abi.Error;
const Context = abi.Context;
const Json = std.json.Stringify;

// ---------------------------------------------------------------- class names

fn displayNames(comptime module: type, comptime count: usize) [count][]const u8 {
    @setEvalBranchQuota(4_000_000);
    var out: [count][]const u8 = @splat("");
    for (@typeInfo(module).@"struct".decl_names) |decl| {
        const value = @field(module, decl);
        if (@TypeOf(value) != type) continue;
        if (@typeInfo(value) != .@"struct") continue;
        if (!@hasDecl(value, "step_name") or !@hasDecl(value, "index") or !@hasDecl(value, "name")) continue;
        out[value.index] = value.name;
    }
    return out;
}
const ifc2x3_names = displayNames(@import("schema/ifc2x3.zig"), Schema.ifc2x3.entityCount());
const ifc4_names = displayNames(@import("schema/ifc4.zig"), Schema.ifc4.entityCount());
const ifc4x3_names = displayNames(@import("schema/ifc4x3_add2.zig"), Schema.ifc4x3_add2.entityCount());

/// TS ifcClassName: the EXPRESS spelling of an entity type.
pub fn className(schema: Schema, type_id: u16) []const u8 {
    const table: []const []const u8 = switch (schema) {
        .ifc2x3 => &ifc2x3_names,
        .ifc4 => &ifc4_names,
        .ifc4x3_add2 => &ifc4x3_names,
    };
    if (type_id < table.len and table[type_id].len != 0) return table[type_id];
    return schema.entityName(type_id);
}

fn writeId(json: *Json, id: u64) !void {
    var buffer: [20]u8 = undefined;
    try json.write(std.fmt.bufPrint(&buffer, "{d}", .{id}) catch unreachable);
}

// ---------------------------------------------------------------- property scope

fn nameOrEmpty(model: *Owner, id: u64, scratch: std.mem.Allocator) []const u8 {
    const t = named.typeOf(model, id) orelse return "";
    const index = model.schema.attrIndex(t, "Name") orelse return "";
    return named.text(model, id, index, scratch) orelse "";
}

fn scopeQuery(model: *Owner, context: *Context, set: u64, property: u64, offset: u64, include_ids: bool, token: ?*Cancellation) !*Result {
    try Cancellation.check(token);
    if (model.overlay.pending != null) return error.TransactionActive;
    try helpers.requireTarget(model, set, "IFCPROPERTYSET", context);
    try helpers.requireTarget(model, property, "IFCPROPERTYSINGLEVALUE", context);
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const s = scratch.allocator();
    const users = try helpers.visibleUsers(model, token, set, property, s);
    var groups: std.StringArrayHashMapUnmanaged(u64) = .empty;
    for (users) |id| {
        const label = if (named.typeOf(model, id)) |t| className(model.schema, t) else "Removed element";
        const entry = try groups.getOrPut(s, label);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += 1;
    }
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    var json: Json = .{ .writer = &output.writer };
    try json.beginObject();
    try json.objectField("contentRevision");
    try writeId(&json, model.overlay.revision);
    try json.objectField("total");
    try json.write(users.len);
    try json.objectField("productIds");
    try json.beginArray();
    if (include_ids) for (users) |id| try writeId(&json, id);
    try json.endArray();
    try json.objectField("groups");
    try json.beginArray();
    for (groups.keys(), groups.values()) |label, count| {
        try json.beginObject();
        try json.objectField("label");
        try json.write(label);
        try json.objectField("count");
        try json.write(count);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("elements");
    try json.beginArray();
    const start: usize = @intCast(@min(offset, users.len));
    for (users[start..@min(users.len, start + 20)]) |id| {
        try json.beginObject();
        try json.objectField("id");
        try writeId(&json, id);
        try json.objectField("ifcClass");
        try json.write(if (named.typeOf(model, id)) |t| className(model.schema, t) else "Removed element");
        try json.objectField("name");
        const name = nameOrEmpty(model, id, s);
        try json.write(if (name.len == 0) "Unnamed element" else name);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    return helpers.bytesResult(model, output.written());
}

/// TS getPropertyScope: revision, total, class counts, the 20-element label
/// page at `offset`, and all exact IDs only when include_ids is one.
pub export fn slopifc_native_edit_get_property_scope(owner: ?*Owner, set: u64, property: u64, offset: u64, include_ids: u32, token: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    helpers.clearOut(out);
    if (include_ids > 1) return abi.fail(err_out, error.InvalidArgument, .{});
    var context: Context = .{};
    return (helpers.Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, scopeQuery, .{ set, property, offset, include_ids == 1, token });
}

// ---------------------------------------------------------------- inspection

const Counts = struct {
    counts: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    set_count: u64 = 0,
    most_shared: ?struct { set: u64, product: u64, users: u64 } = null,
    build_ms: f64 = 0,
};

/// TS ownership(): users per property set, from the committed semantic index.
fn ownership(model: *Owner, index: *const relations.SemanticRelationIndex, scratch: std.mem.Allocator) !Counts {
    const started = std.Io.Timestamp.now(session.io, .awake);
    const reader = model.committedReader();
    const type_object = model.schema.entityIndex("IFCTYPEOBJECT").?;
    var occurrences: std.AutoHashMapUnmanaged(u32, std.ArrayList(u32)) = .empty;
    for (index.subject_entity_indices, 0..) |subject, i| {
        for (index.edge_offsets[i]..index.edge_offsets[i + 1]) |e| {
            if (index.edge_kinds[e] != .type_assignment) continue;
            const entry = try occurrences.getOrPut(scratch, index.target_entity_indices[e]);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(scratch, subject);
        }
    }
    var owners: std.AutoArrayHashMapUnmanaged(u32, std.AutoArrayHashMapUnmanaged(u32, void)) = .empty;
    for (index.subject_entity_indices, 0..) |subject, i| {
        for (index.edge_offsets[i]..index.edge_offsets[i + 1]) |e| {
            if (index.edge_kinds[e] != .property_definition) continue;
            const entry = try owners.getOrPut(scratch, index.target_entity_indices[e]);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            if (occurrences.get(subject)) |inherited| {
                for (inherited.items) |product| try entry.value_ptr.put(scratch, product, {});
            } else {
                const t = reader.liveType(subject);
                if (t == null or !model.schema.isA(t.?, type_object)) try entry.value_ptr.put(scratch, subject, {});
            }
        }
    }
    var result: Counts = .{ .set_count = owners.count() };
    for (owners.keys(), owners.values()) |row, members| {
        try result.counts.put(scratch, row, members.count());
        const users = members.count();
        if (users > (if (result.most_shared) |m| m.users else 0)) {
            result.most_shared = .{ .set = reader.idAt(row), .product = reader.idAt(members.keys()[0]), .users = users };
        }
    }
    const elapsed = started.durationTo(std.Io.Timestamp.now(session.io, .awake));
    result.build_ms = @as(f64, @floatFromInt(elapsed.nanoseconds)) / std.time.ns_per_ms;
    return result;
}

/// TS scalar(): the editor value of a NominalValue, or null when unsupported.
fn writeScalar(json: *Json, value: lazy.Value, scratch: std.mem.Allocator) !bool {
    switch (value.kind) {
        .omitted => {
            try json.beginObject();
            try json.objectField("kind");
            try json.write("omitted");
            try json.endObject();
        },
        .string => {
            try json.beginObject();
            try json.objectField("kind");
            try json.write("string");
            try json.objectField("value");
            try json.write(lazy.decodeString(value.payload, try scratch.alloc(u8, value.payload.len)));
            try json.endObject();
        },
        .integer => {
            try json.beginObject();
            try json.objectField("kind");
            try json.write("integer");
            try json.objectField("value");
            var buffer: [24]u8 = undefined;
            try json.write(std.fmt.bufPrint(&buffer, "{d}", .{value.integer}) catch unreachable);
            try json.endObject();
        },
        .real => {
            try json.beginObject();
            try json.objectField("kind");
            try json.write("real64");
            try json.objectField("value");
            try json.write(value.real);
            try json.endObject();
        },
        .enum_ => {
            try json.beginObject();
            try json.objectField("kind");
            try json.write("enumeration");
            try json.objectField("value");
            try json.write(value.payload);
            try json.endObject();
        },
        else => return false,
    }
    return true;
}

fn scalarSupported(value: lazy.Value) bool {
    return switch (value.kind) {
        .omitted, .string, .integer, .real, .enum_ => true,
        .typed => value.childCount() == 1 and scalarSupported(value.child(0) orelse return false),
        else => false,
    };
}

/// Write the scalar or its template (strings blanked) as an EditValue.
fn writeValue(json: *Json, value: lazy.Value, template: bool, scratch: std.mem.Allocator) !void {
    if (value.kind != .typed) {
        if (template and value.kind == .string) {
            try json.beginObject();
            try json.objectField("kind");
            try json.write("string");
            try json.objectField("value");
            try json.write("");
            try json.endObject();
            return;
        }
        _ = try writeScalar(json, value, scratch);
        return;
    }
    const inner = value.child(0).?;
    try json.beginObject();
    try json.objectField("kind");
    try json.write("typed");
    try json.objectField("name");
    try json.write(value.payload);
    try json.objectField("value");
    if (std.ascii.eqlIgnoreCase(value.payload, "IFCBOOLEAN") and inner.kind == .enum_) {
        try json.beginObject();
        try json.objectField("kind");
        try json.write("boolean");
        try json.objectField("value");
        try json.write(std.mem.eql(u8, inner.payload, "T"));
        try json.endObject();
    } else if (std.ascii.eqlIgnoreCase(value.payload, "IFCLOGICAL") and inner.kind == .enum_) {
        try json.beginObject();
        try json.objectField("kind");
        try json.write("logical");
        try json.objectField("value");
        if (std.mem.eql(u8, inner.payload, "U")) try json.write("unknown") else try json.write(std.mem.eql(u8, inner.payload, "T"));
        try json.endObject();
    } else try writeValue(json, inner, template, scratch);
    try json.endObject();
}

fn valueJson(value: lazy.Value, template: bool, scratch: std.mem.Allocator) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(scratch);
    var json: Json = .{ .writer = &output.writer };
    try writeValue(&json, value, template, scratch);
    return output.written();
}

const Definition = struct { row: u32, type_source: bool };

fn inspectOne(model: *Owner, json: *Json, id: u64, index: *const relations.SemanticRelationIndex, counts: *const Counts, token: ?*Cancellation, scratch: std.mem.Allocator, context: *Context) !void {
    const reader = model.committedReader();
    const schema = model.schema;
    const slot = reader.find(id) orelse {
        context.entity = id;
        return error.UnknownEntity;
    };
    const product_type = reader.liveType(slot).?;
    // Identity fields by fixed slot, as in TS.
    const Field = struct { name: []const u8, attribute: u32 };
    var identity: std.ArrayList(Field) = .empty;
    try identity.appendSlice(scratch, &.{ .{ .name = "Name", .attribute = 2 }, .{ .name = "Description", .attribute = 3 } });
    if (schema.isA(product_type, schema.entityIndex("IFCOBJECT").?)) try identity.append(scratch, .{ .name = "Object type", .attribute = 4 });
    if (schema.isA(product_type, schema.entityIndex("IFCELEMENT").?)) try identity.append(scratch, .{ .name = "Tag", .attribute = 7 });

    var definitions: std.ArrayList(Definition) = .empty;
    const collect = struct {
        fn run(list: *std.ArrayList(Definition), s: std.mem.Allocator, idx: *const relations.SemanticRelationIndex, row: u32, type_source: bool) !void {
            var targets = idx.edgesFor(row).filter(.property_definition);
            while (targets.next()) |target| {
                for (list.items) |item| {
                    if (item.row == target and item.type_source == type_source) break;
                } else try list.append(s, .{ .row = target, .type_source = type_source });
            }
        }
    }.run;
    try collect(&definitions, scratch, index, slot, false);
    var types = index.edgesFor(slot).filter(.type_assignment);
    while (types.next()) |row| try collect(&definitions, scratch, index, row, true);

    var occurrence_names: std.ArrayList([]const u8) = .empty;
    var overrides: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(void)) = .empty;
    const property_set = schema.entityIndex("IFCPROPERTYSET").?;
    const single_value = schema.entityIndex("IFCPROPERTYSINGLEVALUE").?;
    var properties_json: std.Io.Writer.Allocating = .init(scratch);
    var props: Json = .{ .writer = &properties_json.writer };
    try props.beginArray();
    for (definitions.items) |entry| {
        try Cancellation.check(token);
        if (reader.liveType(entry.row) != property_set) continue;
        const set = reader.idAt(entry.row);
        const set_name = named.text(model, set, 2, scratch) orelse "";
        if (!entry.type_source) try occurrence_names.append(scratch, set_name);
        var names = overrides.get(set_name) orelse std.StringHashMapUnmanaged(void).empty;
        for (try named.refs(named.attributeValue(model, set, 4), scratch)) |property| {
            const property_type = named.typeOf(model, property) orelse continue;
            const name_index = schema.attrIndex(property_type, "Name");
            const name = if (name_index) |i| named.text(model, property, i, scratch) orelse "" else "";
            if (!entry.type_source) {
                try names.put(scratch, name, {});
            } else if (names.contains(name)) continue;
            if (property_type != single_value) continue;
            const nominal = named.attributeValue(model, property, 2) orelse continue;
            if (!scalarSupported(nominal)) continue;
            if (nominal.kind != .omitted) {
                const template = try valueJson(nominal, true, scratch);
                const slot_entry = try model.templates.getOrPut(model.budget.allocator(), property);
                if (slot_entry.found_existing) model.budget.allocator().free(slot_entry.value_ptr.*);
                slot_entry.value_ptr.* = model.budget.allocator().dupe(u8, template) catch |err| {
                    _ = model.templates.remove(property);
                    return err;
                };
            }
            const shared = counts.counts.get(entry.row) orelse 1;
            try props.beginObject();
            try props.objectField("set");
            try writeId(&props, set);
            try props.objectField("property");
            try writeId(&props, property);
            try props.objectField("setName");
            try props.write(set_name);
            try props.objectField("name");
            try props.write(name);
            try props.objectField("source");
            try props.write(if (entry.type_source) "type" else "occurrence");
            try props.objectField("value");
            try props.print("{s}", .{try valueJson(nominal, false, scratch)});
            if (model.templates.get(property)) |template| {
                try props.objectField("template");
                try props.print("{s}", .{template});
            }
            try props.objectField("sharedTargets");
            try props.beginArray();
            try props.beginObject();
            try props.objectField("set");
            try writeId(&props, set);
            try props.objectField("products");
            try props.beginArray();
            try props.endArray();
            try props.endObject();
            try props.endArray();
            try props.objectField("sharedCount");
            try props.write(shared);
            if (shared >= 100) {
                try props.objectField("visibleCount");
                try props.write((try helpers.visibleUsers(model, token, set, property, scratch)).len);
            }
            try props.endObject();
        }
        if (!entry.type_source) try overrides.put(scratch, set_name, names);
    }
    try props.endArray();

    try json.beginObject();
    try json.objectField("revision");
    try writeId(json, model.overlay.revision);
    try json.objectField("index");
    try json.beginObject();
    try json.objectField("buildMs");
    try json.write(counts.build_ms);
    try json.objectField("setCount");
    try json.write(counts.set_count);
    try json.objectField("mostShared");
    if (counts.most_shared) |m| {
        try json.beginObject();
        try json.objectField("set");
        try writeId(json, m.set);
        try json.objectField("product");
        try writeId(json, m.product);
        try json.objectField("users");
        try json.write(m.users);
        try json.endObject();
    } else try json.write(null);
    try json.endObject();
    try json.objectField("identity");
    try json.beginArray();
    for (identity.items) |field| {
        const value = named.attributeValue(model, id, field.attribute);
        try json.beginObject();
        try json.objectField("name");
        try json.write(field.name);
        try json.objectField("attribute");
        try json.write(field.attribute);
        try json.objectField("value");
        try json.write(named.text(model, id, field.attribute, scratch) orelse "");
        try json.objectField("omitted");
        try json.write(if (value) |v| v.kind == .omitted else false);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("occurrenceSetNames");
    try json.write(occurrence_names.items);
    try json.objectField("globalId");
    const guid_index = schema.attrIndex(product_type, "GlobalId");
    try json.write(if (guid_index) |i| named.text(model, id, i, scratch) orelse "" else "");
    if (schema.attrIndex(product_type, "OwnerHistory")) |i| {
        if (named.attributeValue(model, id, i)) |history| if (history.kind == .ref and reader.find(history.ref) != null) {
            try json.objectField("ownerHistory");
            try writeId(json, history.ref);
        };
    }
    try json.objectField("properties");
    try json.print("{s}", .{properties_json.written()});
    try json.endObject();
}

fn inspectQuery(model: *Owner, context: *Context, ids: []const u64, bulk: bool, token: ?*Cancellation) !*Result {
    try Cancellation.check(token);
    if (model.overlay.pending != null) return error.TransactionActive;
    if (bulk and (ids.len == 0 or ids.len > 500)) return error.InvalidArgument;
    for (ids, 0..) |id, i| if (id == 0) {
        context.request_index = i;
        return error.InvalidEntityId;
    };
    const semantic = model.semanticContext();
    const index = try semantic.prepareIndex(if (token) |t| t.asPoller() else null);
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const counts = try ownership(model, index, scratch.allocator());
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    var json: Json = .{ .writer = &output.writer };
    if (bulk) try json.beginArray();
    for (ids, 0..) |id, i| {
        inspectOne(model, &json, id, index, &counts, token, scratch.allocator(), context) catch |err| {
            if (bulk) context.request_index = i;
            return err;
        };
    }
    if (bulk) try json.endArray();
    return helpers.bytesResult(model, output.written());
}

/// TS inspectEdit: JSON IfcEditInspection with decimal-string IDs.
pub export fn slopifc_native_edit_inspect_edit(owner: ?*Owner, id: u64, token: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    var context: Context = .{};
    var single = [1]u64{id};
    return (helpers.Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, inspectQuery, .{ @as([]const u64, &single), false, token });
}
/// TS inspectEdits: 1–500 IDs, results in input order from one revision.
pub export fn slopifc_native_edit_inspect_edits(owner: ?*Owner, ids_ptr: ?[*]const u64, count: u64, token: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    helpers.clearOut(out);
    var context: Context = .{};
    const ids = helpers.ids(ids_ptr, count) catch |err| return abi.fail(err_out, err, .{});
    return (helpers.Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, inspectQuery, .{ ids, true, token });
}
