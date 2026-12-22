//! `edit`, `create` and `session`: native editing over the same Zig adapter
//! that backs the C ABI (bindings.md, "CLI").
//!
//! JSON v1 specs are `{"version": 1, "operations": [...]}` with each
//! operation named by `op` and TS-shaped request fields; 64-bit IDs and
//! integers may be decimal strings. CSV v1 has the header
//! `op,expressID,attribute,pset,property,value_kind,value,value_type,scope`
//! for set_attribute, set_property and delete rows (`edit` and `session`).
const std = @import("std");
const slopifc = @import("slopifc");
const context = @import("../context.zig");
const compare_interrupt = @import("../compare_interrupt.zig");
const Context = context.Context;
const ArgIterator = context.ArgIterator;

const ne = slopifc.native_edit;
const abi = ne.abi;
const session = ne.session;
const helpers = ne.helpers;
const named = ne.named;
const commands = ne.commands;
const compare_abi = ne.compare;
const compare_types = ne.compare_types;
const create_abi = ne.create;
const values = ne.values;
const Status = abi.Status;
const Owner = session.Owner;
const Result = session.Result;
const NativeError = abi.Error;
const Bytes = session.Bytes;
const Json = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Array = std.json.Array;
const absent = abi.absent;

pub const csv_header = "op,expressID,attribute,pset,property,value_kind,value,value_type,scope";

// ---------------------------------------------------------------- errors

/// A refused operation; `Runner.failure` holds its structured error.
const Refused = error{EditRefused};

fn codeName(status: Status) []const u8 {
    return if (status == .referrers_blocked) "entity_referenced" else @tagName(status);
}

// ---------------------------------------------------------------- runner

const Receipt = union(enum) {
    path: *ne.path.Receipt,
    save: *session.Save,
};

const Comparison = struct {
    job: *Result,
    next: ?compare_abi.Cursor = null,
};

pub const Runner = struct {
    arena: std.mem.Allocator,
    owner: *Owner,
    schema: u32 = 0,
    /// `$name` aliases for created IDs; scoped to this invocation.
    ids: std.StringHashMapUnmanaged(u64) = .empty,
    /// Owned save and path receipts named by `as`.
    receipts: std.StringHashMapUnmanaged(Receipt) = .empty,
    comparisons: std.StringHashMapUnmanaged(Comparison) = .empty,
    failure: ?Json = null,
    spec_message: ?[]const u8 = null,
    closed: bool = false,

    pub fn deinit(self: *Runner) void {
        var it = self.receipts.valueIterator();
        while (it.next()) |owned| switch (owned.*) {
            .path => |r| abi.slopifc_native_edit_release_path_receipt(r),
            .save => |s| abi.slopifc_native_edit_release_save(s),
        };
        self.receipts.deinit(self.arena);
        var jobs = self.comparisons.valueIterator();
        while (jobs.next()) |comparison| comparison.job.release();
        self.comparisons.deinit(self.arena);
        self.ids.deinit(self.arena);
    }

    // ------------------------------------------------ JSON helpers

    fn invalid(self: *Runner, comptime format: []const u8, args: anytype) error{ InvalidSpec, OutOfMemory } {
        self.spec_message = try std.fmt.allocPrint(self.arena, format, args);
        return error.InvalidSpec;
    }

    fn get(v: Json, key: []const u8) ?Json {
        return if (v == .object) v.object.get(key) else null;
    }

    fn need(self: *Runner, v: Json, key: []const u8) !Json {
        return get(v, key) orelse self.invalid("missing field \"{s}\"", .{key});
    }

    fn text(self: *Runner, v: Json, what: []const u8) ![]const u8 {
        return if (v == .string) v.string else self.invalid("{s} must be a string", .{what});
    }

    fn flag(self: *Runner, v: ?Json, what: []const u8) !bool {
        const value = v orelse return false;
        return if (value == .bool) value.bool else self.invalid("{s} must be true or false", .{what});
    }

    /// A u64 from a JSON integer or decimal string, or a `$alias`.
    fn number(self: *Runner, v: Json, what: []const u8) !u64 {
        switch (v) {
            .integer => |n| if (n >= 0) return @intCast(n),
            .number_string => |s| return parseDecimal(u64, s) catch self.invalid("{s} must be an unsigned 64-bit integer", .{what}),
            .string => |s| {
                if (s.len > 1 and s[0] == '$') return self.ids.get(s[1..]) orelse self.invalid("unknown alias {s}", .{s});
                return parseDecimal(u64, s) catch self.invalid("{s} must be a decimal string, got \"{s}\"", .{ what, s });
            },
            else => {},
        }
        return self.invalid("{s} must be an unsigned 64-bit integer", .{what});
    }

    fn optionalNumber(self: *Runner, v: ?Json, what: []const u8) !?u64 {
        const value = v orelse return null;
        if (value == .null) return null;
        return try self.number(value, what);
    }

    fn idList(self: *Runner, v: Json, what: []const u8) ![]u64 {
        if (v != .array) {
            const one = try self.arena.alloc(u64, 1);
            one[0] = try self.number(v, what);
            return one;
        }
        const out = try self.arena.alloc(u64, v.array.items.len);
        for (v.array.items, out) |item, *slot| slot.* = try self.number(item, what);
        return out;
    }

    fn hexBytes(self: *Runner, v: Json, what: []const u8) ![]const u8 {
        if (v == .array) {
            const out = try self.arena.alloc(u8, v.array.items.len);
            for (v.array.items, out) |item, *slot| {
                if (item != .integer or item.integer < 0 or item.integer > 255) return self.invalid("{s} bytes must be integers 0..255", .{what});
                slot.* = @intCast(item.integer);
            }
            return out;
        }
        const s = try self.text(v, what);
        if (s.len % 2 != 0) return self.invalid("{s} must be hex or a byte array", .{what});
        const out = try self.arena.alloc(u8, s.len / 2);
        _ = std.fmt.hexToBytes(out, s) catch return self.invalid("{s} must be hex or a byte array", .{what});
        return out;
    }

    fn idString(self: *Runner, id: u64) Json {
        return .{ .string = std.fmt.allocPrint(self.arena, "{d}", .{id}) catch "?" };
    }

    fn idArray(self: *Runner, list: []const u64) !Json {
        var array: Array = .init(self.arena);
        for (list) |id| try array.append(self.idString(id));
        return .{ .array = array };
    }

    fn put(self: *Runner, map: *ObjectMap, key: []const u8, value: Json) !void {
        try map.put(self.arena, key, value);
    }

    // ------------------------------------------------ field checks

    /// Refuses any key of the object `v` outside `allowed`.
    fn only(self: *Runner, v: Json, allowed: []const []const u8, what: []const u8) !void {
        if (v != .object) return;
        var keys = v.object.iterator();
        while (keys.next()) |entry| {
            const key = entry.key_ptr.*;
            for (allowed) |name| {
                if (eql(key, name)) break;
            } else return self.invalid("unexpected field \"{s}\" in {s}", .{ key, what });
        }
    }

    const Fields = struct { name: []const u8, fields: []const []const u8, options: []const []const u8 = &.{"expectedRevision"} };
    const expected_only: []const []const u8 = &.{ "options", "expectedRevision" };
    const helper_fields: []const []const u8 = &.{ "options", "expectedRevision", "randomBytes" };
    const helper_options: []const []const u8 = &.{ "expectedRevision", "randomBytes" };
    const builder_options = expected_only;
    const mesh_columns: []const []const u8 = &.{ "positions", "indices", "vertexOffsets", "triangleOffsets", "closed" };
    const swept_columns: []const []const u8 = &.{ "profileKinds", "profileParameters", "placements", "kinds", "directions", "axisOrigins", "depthsOrAngles", "ringPoints", "ringOffsets", "profileRingOffsets" };
    const product_columns: []const []const u8 = &.{ "bodyContext", "ownerHistory", "kinds", "placements", "containers", "items", "itemOffsets", "names", "randomBytes" };
    const mapped_columns: []const []const u8 = &.{ "bodyContext", "items", "transforms", "scales", "mirrored" };
    const brep_column_names = blk: {
        const fields = std.meta.fieldNames(@TypeOf(create_abi.breps.names));
        var columns: [fields.len][]const u8 = undefined;
        for (fields, &columns) |field, *slot| slot.* = @field(create_abi.breps.names, field);
        break :blk columns;
    };
    const brep_columns: []const []const u8 = &brep_column_names;

    /// The request fields each operation takes, besides `op`. `options` lists
    /// the keys its `options` object takes.
    const operation_fields = [_]Fields{
        .{ .name = "set_attribute", .fields = &.{ "target", "name", "value", "options", "expectedRevision" }, .options = &.{ "expectedRevision", "products" } },
        .{ .name = "set_attributes", .fields = &.{ "edits", "options", "expectedRevision" } },
        .{ .name = "set_property", .fields = &.{ "target", "set", "property", "value", "options" }, .options = &.{ "expectedRevision", "randomBytes", "ownerHistory", "scope", "create", "convert", "valueType", "products" } },
        .{ .name = "set_property_value", .fields = &.{ "edit", "edits", "options", "expectedRevision", "randomBytes", "as" }, .options = helper_options },
        .{ .name = "set_property_values", .fields = &.{ "edit", "edits", "options", "expectedRevision", "randomBytes", "as" }, .options = helper_options },
        .{ .name = "add_property_set", .fields = &.{ "request", "as" } },
        .{ .name = "remove_added_property_set", .fields = &.{ "set", "options", "expectedRevision", "randomBytes", "as" }, .options = helper_options },
        .{ .name = "update_relationship_members", .fields = &.{ "requests", "options", "expectedRevision", "randomBytes" }, .options = helper_options },
        .{ .name = "apply_commands", .fields = &.{ "commands", "as" } },
        .{ .name = "staged_commands", .fields = &.{ "commands", "as" } },
        .{ .name = "commit", .fields = expected_only ++ &[_][]const u8{"edits"} },
        .{ .name = "delete", .fields = helper_fields ++ &[_][]const u8{"ids"}, .options = helper_options },
        .{ .name = "delete_entities", .fields = helper_fields ++ &[_][]const u8{"ids"}, .options = helper_options },
        .{ .name = "remove_product", .fields = helper_fields ++ &[_][]const u8{ "product", "relationships", "placement", "representation", "propertySets", "cascadeDependents", "cascadeFillings", "dryRun" }, .options = helper_options },
        .{ .name = "drop_property_set", .fields = helper_fields ++ &[_][]const u8{ "set", "scope", "owners", "dryRun" }, .options = helper_options },
        .{ .name = "remove_relationship_member", .fields = helper_fields ++ &[_][]const u8{ "relationship", "member", "cascadeDependents", "dryRun" }, .options = helper_options },
        .{ .name = "purge_unreferenced", .fields = helper_fields ++ &[_][]const u8{ "types", "dryRun" }, .options = helper_options },
        .{ .name = "undo", .fields = expected_only },
        .{ .name = "redo", .fields = expected_only },
        .{ .name = "clear_history", .fields = expected_only },
        .{ .name = "bootstrap", .fields = expected_only ++ &[_][]const u8{ "projectName", "lengthPrefix", "spatial", "owner", "headerStamp", "randomBytes" } },
        .{ .name = "add_storeys", .fields = expected_only ++ &[_][]const u8{ "building", "storeys", "ownerHistory", "randomBytes" } },
        .{ .name = "stamp_header", .fields = expected_only ++ &[_][]const u8{"stamp"} },
        .{ .name = "create_typed", .fields = expected_only ++ &[_][]const u8{ "rows", "type", "attributes", "as" } },
        .{ .name = "add_triangle_meshes", .fields = builder_options ++ &[_][]const u8{"columns"} ++ mesh_columns },
        .{ .name = "add_swept_solids", .fields = builder_options ++ &[_][]const u8{"columns"} ++ swept_columns },
        .{ .name = "add_products", .fields = builder_options ++ &[_][]const u8{"columns"} ++ product_columns },
        .{ .name = "add_mapped_items", .fields = builder_options ++ &[_][]const u8{"columns"} ++ mapped_columns },
        .{ .name = "add_analytic_breps", .fields = builder_options ++ &[_][]const u8{ "columns", "encoding" } ++ brep_columns },
        .{ .name = "get_revision", .fields = &.{} },
        .{ .name = "get_state", .fields = &.{} },
        .{ .name = "get_change_summary", .fields = &.{} },
        .{ .name = "get_source_digest", .fields = &.{} },
        .{ .name = "can_clear_history", .fields = &.{} },
        .{ .name = "diff", .fields = &.{"baseline"} },
        .{ .name = "retain_point", .fields = expected_only ++ &[_][]const u8{"name"} },
        .{ .name = "release_point", .fields = &.{ "stamp", "name" } },
        .{ .name = "points", .fields = &.{} },
        .{ .name = "compare", .fields = &.{ "from", "to", "request", "as" } },
        .{ .name = "compare_page", .fields = &.{ "report", "page", "rows", "section", "kind", "product", "side", "id", "status", "category", "next", "cursor", "cursorFrom" } },
        .{ .name = "get_edit_ledger", .fields = &.{"baseline"} },
        .{ .name = "get_ledger_elements", .fields = &.{ "ids", "filter", "offset", "limit" } },
        .{ .name = "inspect_edit", .fields = &.{"id"} },
        .{ .name = "inspect_edits", .fields = &.{"ids"} },
        .{ .name = "get_property_scope", .fields = &.{ "set", "property", "offset", "includeIds" } },
        .{ .name = "visible_property_users", .fields = &.{ "set", "property" } },
        .{ .name = "visible_property_user_count", .fields = &.{ "set", "property" } },
        .{ .name = "reference_owners", .fields = &.{ "kind", "id" } },
        .{ .name = "prepare_reference_index", .fields = &.{"capBytes"} },
        .{ .name = "prepare_edit_references", .fields = &.{"capBytes"} },
        .{ .name = "get_reference_index_info", .fields = &.{} },
        .{ .name = "release_reference_index", .fields = &.{} },
        .{ .name = "get_owner_history", .fields = &.{"id"} },
        .{ .name = "find_property_by_name", .fields = &.{ "id", "set", "property" } },
        .{ .name = "find_properties_by_name", .fields = &.{ "ids", "set", "property" } },
        .{ .name = "find_element_by_guid", .fields = &.{"guid"} },
        .{ .name = "generate_global_id", .fields = &.{"randomBytes"} },
        .{ .name = "ifc_enumeration_values", .fields = &.{ "type", "schema" } },
        .{ .name = "enumeration_values", .fields = &.{ "type", "schema" } },
        .{ .name = "validate", .fields = &.{ "maxDiagnostics", "workBudget" } },
        .{ .name = "is_closed", .fields = &.{} },
        .{ .name = "save", .fields = expected_only ++ &[_][]const u8{ "path", "noReplace", "as" } },
        .{ .name = "save_buffered", .fields = expected_only ++ &[_][]const u8{ "markSaved", "as" } },
        .{ .name = "mark_saved", .fields = expected_only ++ &[_][]const u8{"receipt"} },
        .{ .name = "release_save", .fields = &.{"receipt"} },
        .{ .name = "mark_path_saved", .fields = &.{"receipt"} },
        .{ .name = "path_publication_status", .fields = &.{"receipt"} },
        .{ .name = "release_path_receipt", .fields = &.{"receipt"} },
        .{ .name = "end", .fields = &.{} },
        .{ .name = "close", .fields = &.{} },
    };

    /// Refuses operation fields (and `options` keys) the operation doesn't
    /// take, before anything runs. Unknown op names are left to dispatch.
    fn checkFields(self: *Runner, op: Json, name: []const u8) !void {
        for (operation_fields) |entry| {
            if (!eql(entry.name, name)) continue;
            var keys = op.object.iterator();
            while (keys.next()) |field| {
                const key = field.key_ptr.*;
                if (eql(key, "op")) continue;
                for (entry.fields) |allowed| {
                    if (eql(key, allowed)) break;
                } else return self.invalid("unexpected field \"{s}\" for op {s}", .{ key, name });
            }
            if (get(op, "options")) |o| {
                if (o != .object) return self.invalid("options must be an object", .{});
                try self.only(o, entry.options, "options");
            }
            if (get(op, "columns")) |c| {
                if (c != .object) return self.invalid("columns must be an object", .{});
                const columns: []const []const u8 = if (eql(name, "add_triangle_meshes")) mesh_columns else if (eql(name, "add_swept_solids")) swept_columns else if (eql(name, "add_products")) product_columns else if (eql(name, "add_analytic_breps")) brep_columns else mapped_columns;
                try self.only(c, columns, "columns");
                // Columns come either nested or inline, not both.
                var keys2 = op.object.iterator();
                while (keys2.next()) |field| {
                    const key = field.key_ptr.*;
                    for (columns) |column_name| if (eql(key, column_name)) return self.invalid("column \"{s}\" given both inline and in columns", .{key});
                }
            }
            return;
        }
    }

    // ------------------------------------------------ values

    /// TS `EditValue` JSON to a value, with strict field checks.
    fn editValue(self: *Runner, v: Json, depth: usize) anyerror!values.Value {
        if (depth > values.max_depth) return self.invalid("edit value nesting is too deep", .{});
        if (v != .object) return self.invalid("edit value must be an object with a kind", .{});
        const kind_name = try self.text(try self.need(v, "kind"), "value kind");
        const kind = std.meta.stringToEnum(values.Tag, kind_name) orelse return self.invalid("unknown value kind \"{s}\"", .{kind_name});
        const allowed: []const []const u8 = switch (kind) {
            .omitted, .derived => &.{},
            .binary => &.{ "bytes", "bitLength" },
            .ref => &.{"expressID"},
            .typed => &.{ "name", "value" },
            .list => &.{"values"},
            else => &.{"value"},
        };
        var keys = v.object.iterator();
        while (keys.next()) |entry| {
            const key = entry.key_ptr.*;
            if (std.mem.eql(u8, key, "kind")) continue;
            for (allowed) |name| {
                if (std.mem.eql(u8, key, name)) break;
            } else return self.invalid("unexpected field \"{s}\" in a {s} value", .{ key, kind_name });
        }
        for (allowed) |name| _ = try self.need(v, name);
        return switch (kind) {
            .omitted => .omitted,
            .derived => .derived,
            .integer => blk: {
                const raw = get(v, "value").?;
                break :blk .{ .integer = switch (raw) {
                    .integer => |n| n,
                    .string, .number_string => |s| parseDecimal(i64, s) catch return self.invalid("integer value must be a signed 64-bit decimal", .{}),
                    else => return self.invalid("integer value must be a decimal string", .{}),
                } };
            },
            .real32, .real64 => blk: {
                const raw = get(v, "value").?;
                const real: f64 = switch (raw) {
                    .integer => |n| @floatFromInt(n),
                    .float => |f| f,
                    .number_string => |s| std.fmt.parseFloat(f64, s) catch return self.invalid("real value must be a number", .{}),
                    else => return self.invalid("{s} value must be a number", .{kind_name}),
                };
                break :blk if (kind == .real32) .{ .real32 = @floatCast(real) } else .{ .real64 = real };
            },
            .boolean => .{ .boolean = try self.flag(get(v, "value"), "boolean value") },
            .logical => blk: {
                const raw = get(v, "value").?;
                if (raw == .bool) break :blk .{ .logical = if (raw.bool) .true_ else .false_ };
                if (raw == .string and std.mem.eql(u8, raw.string, "unknown")) break :blk .{ .logical = .unknown };
                return self.invalid("logical value must be true, false or \"unknown\"", .{});
            },
            .string => .{ .string = try self.text(get(v, "value").?, "string value") },
            .enumeration => .{ .enumeration = try self.text(get(v, "value").?, "enumeration value") },
            .ref => .{ .ref = try self.number(get(v, "expressID").?, "expressID") },
            .binary => .{ .binary = .{ .data = try self.hexBytes(get(v, "bytes").?, "binary"), .bit_length = try self.number(get(v, "bitLength").?, "bitLength") } },
            .typed => blk: {
                const inner = try self.arena.create(values.Value);
                inner.* = try self.editValue(get(v, "value").?, depth + 1);
                break :blk .{ .typed = .{ .name = try self.text(get(v, "name").?, "typed name"), .value = inner } };
            },
            .list => blk: {
                const items = get(v, "values").?;
                if (items != .array) return self.invalid("list values must be an array", .{});
                const out = try self.arena.alloc(values.Value, items.array.items.len);
                for (items.array.items, out) |item, *slot| slot.* = try self.editValue(item, depth + 1);
                break :blk .{ .list = out };
            },
        };
    }

    fn wire(self: *Runner, v: Json) !Bytes {
        const value = try self.editValue(v, 0);
        const encoded = values.encode(self.arena, value) catch |err| return self.invalid("invalid edit value: {s}", .{@errorName(err)});
        return .from(encoded);
    }

    fn attributeTuple(self: *Runner, v: Json) !Bytes {
        if (v != .array) return self.invalid("attributes must be an array of edit values", .{});
        var out: std.ArrayList(u8) = .empty;
        var count: [4]u8 = undefined;
        std.mem.writeInt(u32, &count, @intCast(v.array.items.len), .little);
        try out.appendSlice(self.arena, &count);
        for (v.array.items) |item| {
            const encoded = values.encode(self.arena, try self.editValue(item, 0)) catch |err| return self.invalid("invalid attribute value: {s}", .{@errorName(err)});
            try out.appendSlice(self.arena, encoded);
        }
        return .from(out.items);
    }

    // ------------------------------------------------ native results

    fn recordFailure(self: *Runner, status: Status, handle: ?*NativeError) void {
        self.failure = errorJson(self, status, handle) catch .null;
    }

    fn refuse(self: *Runner, status: Status, handle: ?*NativeError) Refused {
        self.recordFailure(status, handle);
        return error.EditRefused;
    }

    fn check(self: *Runner, status: Status, err: ?*NativeError, result: ?*Result) Refused!void {
        if (status == .ok) {
            if (err) |handle| abi.slopifc_native_edit_error_release(handle);
            return;
        }
        if (result) |r| abi.slopifc_native_edit_result_release(r);
        return self.refuse(status, err);
    }

    fn resultView(result: *Result) session.ResultView {
        var view: session.ResultView = .{ .kind = 0 };
        _ = abi.slopifc_native_edit_result_view(result, &view, @sizeOf(session.ResultView));
        return view;
    }

    fn readView(result: *Result) session.ReadView {
        var view: session.ReadView = .{ .cursor = .{} };
        _ = abi.slopifc_native_edit_result_read_view(result, &view, @sizeOf(session.ReadView));
        return view;
    }

    fn bytesOf(result: *Result) []const u8 {
        return resultView(result).bytes.slice() catch "";
    }

    fn parsed(self: *Runner, result: *Result) !Json {
        const data = try self.arena.dupe(u8, bytesOf(result));
        return std.json.parseFromSliceLeaky(Json, self.arena, data, .{});
    }

    fn integers(result: *Result) []const u64 {
        const view = readView(result);
        return if (view.integers) |ptr| ptr[0..view.count] else &.{};
    }

    fn stateJson(self: *Runner, state: session.State) !ObjectMap {
        var map: ObjectMap = .empty;
        try self.put(&map, "lifecycle", .{ .string = switch (state.lifecycle) {
            1 => "editing",
            2 => "closed",
            3 => "frozen",
            else => "open",
        } });
        try self.put(&map, "dirty", .{ .bool = state.dirty != 0 });
        inline for (.{
            .{ "revision", "revision" },                       .{ "saved_revision", "savedRevision" },
            .{ "storage_generation", "storageGeneration" },    .{ "entity_count", "entityCount" },
            .{ "slot_high_water", "slotHighWater" },           .{ "undo_count", "undoCount" },
            .{ "redo_count", "redoCount" },                    .{ "requested_bytes", "requestedBytes" },
            .{ "peak_requested_bytes", "peakRequestedBytes" }, .{ "owner_generation", "ownerGeneration" },
        }) |entry| try self.put(&map, entry[1], self.idString(@field(state, entry[0])));
        return map;
    }

    fn changeJson(self: *Runner, change: session.Change) !Json {
        var map: ObjectMap = .empty;
        try self.put(&map, "revision", self.idString(change.revision));
        try self.put(&map, "semanticsChanged", .{ .bool = change.semantics_changed != 0 });
        try self.put(&map, "geometryChanged", .{ .bool = change.geometry_changed != 0 });
        try self.put(&map, "touchedIDs", try self.idArray(if (change.touched_ids) |ptr| ptr[0..change.touched_count] else &.{}));
        try self.put(&map, "entityCount", .{ .integer = @intCast(change.entity_count) });
        try self.put(&map, "slotHighWater", .{ .integer = @intCast(change.slot_high_water) });
        return .{ .object = map };
    }

    /// TS `IfcMutationResult` plus the native helper and created fields,
    /// matching the Python `MutationResult.to_json()`.
    fn mutationJson(self: *Runner, result: *Result, helper: bool, created: bool) !Json {
        defer abi.slopifc_native_edit_result_release(result);
        const view = resultView(result);
        var map: ObjectMap = .empty;
        try self.put(&map, "contentRevision", self.idString(view.state.revision));
        try self.put(&map, "editing", .{ .object = try self.stateJson(view.state) });
        try self.put(&map, "change", try self.changeJson(view.change));
        if (helper) {
            var h: helpers.HelperView = .{};
            _ = helpers.slopifc_native_edit_result_helper_view(result, &h, @sizeOf(helpers.HelperView));
            if (h.property_set_id != 0) try self.put(&map, "propertySetID", self.idString(h.property_set_id));
            try self.put(&map, "applied", .{ .bool = h.applied != 0 });
            if (h.route_count != 0) try self.put(&map, "routes", try self.routes(h));
            if (h.removed_count != 0) try self.put(&map, "removedIDs", try self.idArray(h.removed_ids.?[0..h.removed_count]));
            if (h.updated_count != 0) try self.put(&map, "updatedIDs", try self.idArray(h.updated_ids.?[0..h.updated_count]));
            if (h.created_count != 0) {
                var array: Array = .init(self.arena);
                for (h.created.?[0..h.created_count]) |row| {
                    var entry: ObjectMap = .empty;
                    try self.put(&entry, "id", self.idString(row.id));
                    try self.put(&entry, "globalId", .{ .string = try self.arena.dupe(u8, &row.global_id) });
                    try array.append(.{ .object = entry });
                }
                try self.put(&map, "created", .{ .array = array });
            }
        } else try self.put(&map, "applied", .{ .bool = true });
        if (created) {
            var c: session.CreatedView = .{};
            _ = create_abi.slopifc_native_edit_result_created_view(result, &c, @sizeOf(session.CreatedView));
            var ids: ObjectMap = .empty;
            try self.put(&ids, "firstID", self.idString(c.first_id));
            try self.put(&ids, "recordCount", .{ .integer = @intCast(c.record_count) });
            try self.put(&ids, "rowIDs", try self.idArray(if (c.row_ids) |ptr| ptr[0..c.row_count] else &.{}));
            if (c.map_id != 0) try self.put(&ids, "representationMap", self.idString(c.map_id));
            if (c.bootstrap.project != 0) {
                var boot: ObjectMap = .empty;
                inline for (.{
                    .{ "project", "project" },            .{ "units", "units" },
                    .{ "model_context", "modelContext" }, .{ "body_context", "bodyContext" },
                    .{ "axis_context", "axisContext" },   .{ "site", "site" },
                    .{ "building", "building" },          .{ "storey", "storey" },
                    .{ "owner_history", "ownerHistory" },
                }) |entry| {
                    const id = @field(c.bootstrap, entry[0]);
                    if (id != 0) {
                        try self.put(&boot, entry[1], self.idString(id));
                        try self.ids.put(self.arena, entry[1], id);
                    }
                }
                try self.put(&ids, "bootstrap", .{ .object = boot });
            }
            try self.put(&map, "createdIDs", .{ .object = ids });
        }
        return .{ .object = map };
    }

    fn routes(self: *Runner, h: helpers.HelperView) !Json {
        var array: Array = .init(self.arena);
        for (h.routes.?[0..h.route_count]) |route| {
            var entry: ObjectMap = .empty;
            try self.put(&entry, "expressID", self.idString(route.product));
            if (route.set != 0) try self.put(&entry, "propertySet", self.idString(route.set));
            if (route.property != 0) try self.put(&entry, "property", self.idString(route.property));
            try array.append(.{ .object = entry });
        }
        return .{ .array = array };
    }

    /// TS `IfcNamedEditResult`.
    fn namedJson(self: *Runner, result: *Result) !Json {
        defer abi.slopifc_native_edit_result_release(result);
        var h: helpers.HelperView = .{};
        _ = helpers.slopifc_native_edit_result_helper_view(result, &h, @sizeOf(helpers.HelperView));
        var map: ObjectMap = .empty;
        try self.put(&map, "revision", self.idString(resultView(result).state.revision));
        try self.put(&map, "products", if (h.route_count != 0) try self.routes(h) else .{ .array = .init(self.arena) });
        return .{ .object = map };
    }

    fn readJson(self: *Runner, status: Status, err: ?*NativeError, result: ?*Result) !Json {
        try self.check(status, err, result);
        defer abi.slopifc_native_edit_result_release(result.?);
        return self.parsed(result.?);
    }

    fn integersJson(self: *Runner, status: Status, err: ?*NativeError, result: ?*Result) !Json {
        try self.check(status, err, result);
        defer abi.slopifc_native_edit_result_release(result.?);
        return self.idArray(integers(result.?));
    }

    fn indexInfoJson(self: *Runner, status: Status, err: ?*NativeError, result: ?*Result) !Json {
        try self.check(status, err, result);
        defer abi.slopifc_native_edit_result_release(result.?);
        const Info = extern struct {
            segment_bytes: u64,
            delta_bytes: u64,
            filter_bytes: u64,
            covered_targets: u64,
            edges: u64,
            build_peak: u64,
            fallback_scans: u64,
            scanned_bodies: u64,
            link_operations: u64,
            present: u32,
            flags: u32,
        };
        const data = bytesOf(result.?);
        if (data.len < @sizeOf(Info)) return self.invalid("short reference index info", .{});
        const info = std.mem.bytesToValue(Info, data[0..@sizeOf(Info)]);
        var map: ObjectMap = .empty;
        try self.put(&map, "present", .{ .bool = info.present != 0 });
        try self.put(&map, "scanMode", .{ .bool = info.flags & 1 != 0 });
        try self.put(&map, "lazyBuildDeferred", .{ .bool = info.flags & 2 != 0 });
        try self.put(&map, "lazyBuildFallbacks", .{ .integer = info.flags >> 2 });
        inline for (.{
            .{ "segment_bytes", "segmentBytes" },     .{ "delta_bytes", "deltaBytes" },
            .{ "filter_bytes", "filterBytes" },       .{ "covered_targets", "coveredTargets" },
            .{ "edges", "edges" },                    .{ "build_peak", "buildPeak" },
            .{ "fallback_scans", "fallbackScans" },   .{ "scanned_bodies", "scannedBodies" },
            .{ "link_operations", "linkOperations" },
        }) |entry| try self.put(&map, entry[1], .{ .integer = @intCast(@field(info, entry[0])) });
        return .{ .object = map };
    }

    fn mutation(self: *Runner, status: Status, err: ?*NativeError, result: ?*Result, helper: bool, created: bool) !Json {
        try self.check(status, err, result);
        return self.mutationJson(result.?, helper, created);
    }

    fn named_(self: *Runner, status: Status, err: ?*NativeError, result: ?*Result) !Json {
        try self.check(status, err, result);
        return self.namedJson(result.?);
    }

    // ------------------------------------------------ request builders

    fn expected(self: *Runner, op: Json) !?u64 {
        const nested = get(op, "options") orelse return self.optionalNumber(get(op, "expectedRevision"), "expectedRevision");
        return self.optionalNumber(get(nested, "expectedRevision"), "expectedRevision");
    }

    fn callOptions(self: *Runner, op: Json) !abi.Options {
        var out: abi.Options = .{};
        if (try self.expected(op)) |revision| {
            out.flags |= abi.expected_flag;
            out.expected_revision = revision;
        }
        return out;
    }

    fn helperOptions(self: *Runner, op: Json, dry_run: bool) !*helpers.HelperOptions {
        const out = try self.arena.create(helpers.HelperOptions);
        out.* = .{};
        if (try self.expected(op)) |revision| {
            out.flags |= helpers.flag_expected;
            out.expected_revision = revision;
        }
        const random = get(op, "randomBytes") orelse if (get(op, "options")) |o| get(o, "randomBytes") else null;
        if (random) |bytes| {
            out.flags |= helpers.flag_random_bytes;
            out.random_bytes = .from(try self.hexBytes(bytes, "randomBytes"));
        }
        if (dry_run) out.flags |= helpers.flag_dry_run;
        return out;
    }

    fn ownerHistory(self: *Runner, v: ?Json) !helpers.OwnerHistoryInput {
        const value = v orelse return .{};
        if (value == .null) return .{};
        if (value == .object) try self.only(value, &.{ "user", "application", "timestamp" }, "ownerHistory");
        if (value == .object) return .{
            .kind = 2,
            .user = try self.number(try self.need(value, "user"), "ownerHistory.user"),
            .application = try self.number(try self.need(value, "application"), "ownerHistory.application"),
            .timestamp = @intCast(try self.number(try self.need(value, "timestamp"), "ownerHistory.timestamp")),
        };
        return .{ .kind = 1, .id = try self.number(value, "ownerHistory") };
    }

    fn scope(self: *Runner, v: ?Json) !u32 {
        const value = v orelse return 0;
        const name = try self.text(value, "scope");
        if (std.mem.eql(u8, name, "only-this") or std.mem.eql(u8, name, "products")) return 0;
        if (std.mem.eql(u8, name, "shared") or std.mem.eql(u8, name, "shared-definition")) return 1;
        return self.invalid("scope must be only-this or shared, got \"{s}\"", .{name});
    }

    fn propertyEdit(self: *Runner, v: Json) !helpers.PropertyEdit {
        try self.only(v, &.{ "products", "propertySet", "property", "value", "ownerHistory", "scope", "expectedRevision", "createName", "valueType" }, "a property edit");
        const products = try self.idList(try self.need(v, "products"), "products");
        var out: helpers.PropertyEdit = .{
            .products = products.ptr,
            .product_count = products.len,
            .property_set = try self.number(try self.need(v, "propertySet"), "propertySet"),
            .property = try self.number(try self.need(v, "property"), "property"),
            .value = try self.wire(try self.need(v, "value")),
            .owner_history = try self.ownerHistory(get(v, "ownerHistory")),
            .scope = try self.scope(get(v, "scope")),
        };
        if (try self.optionalNumber(get(v, "expectedRevision"), "expectedRevision")) |revision| {
            out.flags |= helpers.flag_expected;
            out.expected_revision = revision;
        }
        if (get(v, "createName")) |n| {
            out.flags |= helpers.flag_create_name;
            out.create_name = .from(try self.text(n, "createName"));
        }
        if (get(v, "valueType")) |t| {
            out.flags |= helpers.flag_value_type;
            out.value_type = .from(try self.text(t, "valueType"));
        }
        return out;
    }

    fn propertyRows(self: *Runner, op: Json) ![]helpers.PropertyEdit {
        const items: []const Json = if (get(op, "edit")) |e| try self.arena.dupe(Json, &.{e}) else blk: {
            const edits = try self.need(op, "edits");
            if (edits != .array) return self.invalid("edits must be an array", .{});
            break :blk edits.array.items;
        };
        const rows = try self.arena.alloc(helpers.PropertyEdit, items.len);
        for (items, rows) |item, *row| row.* = try self.propertyEdit(item);
        return rows;
    }

    fn addSetRequest(self: *Runner, op: Json) !*helpers.AddPropertySet {
        const r = try self.need(op, "request");
        try self.only(r, &.{ "products", "properties", "name", "ownerHistory", "randomBytes", "expectedRevision" }, "request");
        const products = try self.idList(try self.need(r, "products"), "products");
        const props = try self.need(r, "properties");
        if (props != .array) return self.invalid("properties must be an array", .{});
        const singles = try self.arena.alloc(helpers.SingleValue, props.array.items.len);
        for (props.array.items) |p| try self.only(p, &.{ "name", "value" }, "a property");
        for (props.array.items, singles) |p, *single| single.* = .{
            .name = .from(try self.text(try self.need(p, "name"), "property name")),
            .value = try self.wire(try self.need(p, "value")),
        };
        const request = try self.arena.create(helpers.AddPropertySet);
        request.* = .{
            .products = products.ptr,
            .product_count = products.len,
            .name = .from(try self.text(try self.need(r, "name"), "name")),
            .properties = singles.ptr,
            .property_count = singles.len,
            .owner_history = try self.ownerHistory(get(r, "ownerHistory")),
        };
        if (get(r, "randomBytes")) |rb| {
            request.flags |= helpers.flag_random_bytes;
            request.random_bytes = .from(try self.hexBytes(rb, "randomBytes"));
        }
        if (try self.optionalNumber(get(r, "expectedRevision"), "expectedRevision")) |revision| {
            request.flags |= helpers.flag_expected;
            request.expected_revision = revision;
        }
        return request;
    }

    fn attributeRows(self: *Runner, op: Json) ![]named.NamedAttributeEdit {
        const edits = try self.need(op, "edits");
        if (edits != .array) return self.invalid("edits must be an array", .{});
        const rows = try self.arena.alloc(named.NamedAttributeEdit, edits.array.items.len);
        for (edits.array.items, rows) |e, *row| {
            try self.only(e, &.{ "expressID", "name", "value", "expectedRevision", "products" }, "an attribute edit");
            row.* = .{
                .express_id = try self.number(try self.need(e, "expressID"), "expressID"),
                .name = .from(try self.text(try self.need(e, "name"), "name")),
                .value = try self.wire(try self.need(e, "value")),
            };
            if (try self.optionalNumber(get(e, "expectedRevision"), "expectedRevision")) |revision| {
                row.flags |= helpers.flag_expected;
                row.expected_revision = revision;
            }
            if (get(e, "products")) |p| {
                const products = try self.idList(p, "products");
                row.flags |= named.flag_products;
                row.products = products.ptr;
                row.product_count = products.len;
            }
        }
        return rows;
    }

    fn namedOptions(self: *Runner, op: Json) !*named.NamedOptions {
        const out = try self.arena.create(named.NamedOptions);
        out.* = .{};
        if (try self.expected(op)) |revision| {
            out.flags |= helpers.flag_expected;
            out.expected_revision = revision;
        }
        return out;
    }

    const Target = struct { id: u64, products: ?[]u64 };

    fn target(self: *Runner, op: Json) !Target {
        const t = try self.need(op, "target");
        if (t == .object) try self.only(t, &.{"products"}, "target");
        if (t == .object) return .{ .id = 0, .products = try self.idList(try self.need(t, "products"), "products") };
        return .{ .id = try self.number(t, "target"), .products = null };
    }

    const PropertyCall = struct { id: u64, set: []const u8, property: []const u8, value: Bytes, options: *named.NamedPropertyOptions };

    fn propertyCall(self: *Runner, op: Json) !PropertyCall {
        const t = try self.target(op);
        const out = try self.arena.create(named.NamedPropertyOptions);
        out.* = .{};
        if (t.products) |products| {
            out.flags |= named.flag_products;
            out.products = products.ptr;
            out.product_count = products.len;
        }
        if (get(op, "options")) |o| {
            if (get(o, "randomBytes")) |rb| {
                out.flags |= helpers.flag_random_bytes;
                out.random_bytes = .from(try self.hexBytes(rb, "randomBytes"));
            }
            if (try self.optionalNumber(get(o, "expectedRevision"), "expectedRevision")) |revision| {
                out.flags |= helpers.flag_expected;
                out.expected_revision = revision;
            }
            out.owner_history = try self.ownerHistory(get(o, "ownerHistory"));
            out.scope = try self.scope(get(o, "scope"));
            if (try self.flag(get(o, "create"), "create")) out.flags |= named.flag_create;
            if (try self.flag(get(o, "convert"), "convert")) out.flags |= named.flag_convert;
            if (get(o, "valueType")) |vt| {
                out.flags |= named.flag_value_type;
                out.value_type = .from(try self.text(vt, "valueType"));
            }
            if (get(o, "products")) |p| {
                const products = try self.idList(p, "products");
                out.flags |= named.flag_products;
                out.products = products.ptr;
                out.product_count = products.len;
            }
        }
        return .{
            .id = t.id,
            .set = try self.text(try self.need(op, "set"), "set"),
            .property = try self.text(try self.need(op, "property"), "property"),
            .value = try self.wire(try self.need(op, "value")),
            .options = out,
        };
    }

    fn stagedCommand(self: *Runner, op: Json) !commands.Command {
        if (op != .object) return self.invalid("each operation must be an object", .{});
        const name = try self.text(try self.need(op, "op"), "op");
        try self.checkFields(op, name);
        if (eql(name, "set_property_values") or eql(name, "set_property_value")) {
            const rows = try self.propertyRows(op);
            return .{ .kind = @backingInt(commands.Kind.set_property_values), .property_edits = rows.ptr, .property_edit_count = rows.len, .helper_options = try self.helperOptions(op, false) };
        }
        if (eql(name, "add_property_set")) return .{ .kind = @backingInt(commands.Kind.add_property_set), .add_property_set = try self.addSetRequest(op) };
        if (eql(name, "set_property")) {
            const call = try self.propertyCall(op);
            return .{ .kind = @backingInt(commands.Kind.set_property), .express_id = call.id, .set_name = .from(call.set), .property_name = .from(call.property), .value = call.value, .property_options = call.options };
        }
        if (eql(name, "set_attributes")) {
            const rows = try self.attributeRows(op);
            return .{ .kind = @backingInt(commands.Kind.set_attributes), .attribute_edits = rows.ptr, .attribute_edit_count = rows.len, .attribute_options = try self.namedOptions(op) };
        }
        if (eql(name, "set_attribute")) {
            // One named attribute edit, as a single-row set_attributes command.
            const t = try self.target(op);
            const rows = try self.arena.alloc(named.NamedAttributeEdit, 1);
            rows[0] = .{ .express_id = t.id, .name = .from(try self.text(try self.need(op, "name"), "name")), .value = try self.wire(try self.need(op, "value")) };
            if (t.products) |products| {
                if (t.id == 0) rows[0].express_id = products[0];
                rows[0].flags |= named.flag_products;
                rows[0].products = products.ptr;
                rows[0].product_count = products.len;
            }
            return .{ .kind = @backingInt(commands.Kind.set_attributes), .attribute_edits = rows.ptr, .attribute_edit_count = 1, .attribute_options = try self.namedOptions(op) };
        }
        return self.invalid("op \"{s}\" cannot be staged", .{name});
    }

    pub fn stageable(name: []const u8) bool {
        for ([_][]const u8{ "set_attribute", "set_attributes", "set_property", "set_property_value", "set_property_values", "add_property_set" }) |candidate| {
            if (eql(name, candidate)) return true;
        }
        return false;
    }

    /// Stages several operations in one native transaction (`apply_commands`).
    pub fn applyStaged(self: *Runner, ops: []const Json) !Json {
        const rows = try self.arena.alloc(commands.Command, ops.len);
        for (ops, rows) |op, *row| row.* = try self.stagedCommand(op);
        var result: ?*Result = null;
        var err: ?*NativeError = null;
        const status = commands.slopifc_native_edit_apply_commands(self.owner, rows.ptr, rows.len, null, &result, &err);
        return self.mutation(status, err, result, true, false);
    }

    // ------------------------------------------------ the operation table

    /// Runs one operation. A mutation with `"as": "name"` that reports a
    /// `propertySetID` names it for `$name` in later operations (saves use
    /// `as` for their receipt instead).
    pub fn run(self: *Runner, op: Json) anyerror!Json {
        const value = try self.dispatch(op);
        if (get(op, "as")) |alias| if (alias == .string and value == .object) {
            if (value.object.get("propertySetID")) |set| try self.ids.put(self.arena, alias.string, try self.number(set, "propertySetID"));
        };
        return value;
    }

    fn dispatch(self: *Runner, op: Json) anyerror!Json {
        if (op != .object) return self.invalid("each operation must be an object", .{});
        const name = try self.text(try self.need(op, "op"), "op");
        try self.checkFields(op, name);
        if (self.closed and !eql(name, "is_closed") and !eql(name, "path_publication_status") and !eql(name, "release_path_receipt") and !eql(name, "compare_page")) {
            self.failure = try self.simpleError("closed_model");
            return error.EditRefused;
        }
        var result: ?*Result = null;
        var err: ?*NativeError = null;
        const m = self.owner;

        if (eql(name, "set_attribute")) {
            const t = try self.target(op);
            const o = try self.namedOptions(op);
            const products = if (t.products) |p| p else if (get(op, "options")) |opts| if (get(opts, "products")) |p| try self.idList(p, "products") else null else null;
            if (products) |p| {
                o.flags |= named.flag_products;
                o.products = p.ptr;
                o.product_count = p.len;
            }
            const n = try self.text(try self.need(op, "name"), "name");
            const v = try self.wire(try self.need(op, "value"));
            return self.named_(named.slopifc_native_edit_set_attribute(m, t.id, n.ptr, n.len, 1, v.ptr, v.len, o, &result, &err), err, result);
        }
        if (eql(name, "set_attributes")) {
            const rows = try self.attributeRows(op);
            return self.named_(named.slopifc_native_edit_set_attributes(m, rows.ptr, rows.len, try self.namedOptions(op), &result, &err), err, result);
        }
        if (eql(name, "set_property")) {
            const c = try self.propertyCall(op);
            return self.named_(named.slopifc_native_edit_set_property(m, c.id, c.set.ptr, c.set.len, c.property.ptr, c.property.len, 1, c.value.ptr, c.value.len, c.options, &result, &err), err, result);
        }
        if (eql(name, "set_property_value") or eql(name, "set_property_values")) {
            const rows = try self.propertyRows(op);
            const o = try self.helperOptions(op, false);
            const status = if (eql(name, "set_property_value") and rows.len == 1)
                helpers.slopifc_native_edit_set_property_value(m, &rows[0], o, &result, &err)
            else
                helpers.slopifc_native_edit_set_property_values(m, rows.ptr, rows.len, o, &result, &err);
            return self.mutation(status, err, result, true, false);
        }
        if (eql(name, "add_property_set")) return self.mutation(helpers.slopifc_native_edit_add_property_set(m, try self.addSetRequest(op), null, &result, &err), err, result, true, false);
        if (eql(name, "remove_added_property_set")) return self.mutation(helpers.slopifc_native_edit_remove_added_property_set(m, try self.number(try self.need(op, "set"), "set"), try self.helperOptions(op, false), &result, &err), err, result, true, false);
        if (eql(name, "update_relationship_members")) {
            const requests = try self.need(op, "requests");
            if (requests != .array) return self.invalid("requests must be an array", .{});
            const rows = try self.arena.alloc(helpers.MembershipEdit, requests.array.items.len);
            for (requests.array.items, rows) |r, *row| {
                try self.only(r, &.{ "relationship", "add", "remove" }, "a membership request");
                const add = if (get(r, "add")) |v| try self.idList(v, "add") else &[_]u64{};
                const remove = if (get(r, "remove")) |v| try self.idList(v, "remove") else &[_]u64{};
                row.* = .{ .relationship = try self.number(try self.need(r, "relationship"), "relationship"), .add = add.ptr, .add_count = add.len, .remove = remove.ptr, .remove_count = remove.len };
            }
            return self.mutation(helpers.slopifc_native_edit_update_relationship_members(m, rows.ptr, rows.len, try self.helperOptions(op, false), &result, &err), err, result, true, false);
        }
        if (eql(name, "apply_commands") or eql(name, "staged_commands")) {
            const list = try self.need(op, "commands");
            if (list != .array) return self.invalid("commands must be an array", .{});
            return self.applyStaged(list.array.items);
        }
        if (eql(name, "commit")) {
            const edits = try self.need(op, "edits");
            if (edits != .array) return self.invalid("edits must be an array", .{});
            const rows = try self.arena.alloc(abi.Attribute, edits.array.items.len);
            for (edits.array.items) |e| try self.only(e, &.{ "expressID", "attribute", "value" }, "a commit edit");
            for (edits.array.items, rows) |e, *row| row.* = .{
                .entity_id = try self.number(try self.need(e, "expressID"), "expressID"),
                .attribute_index = std.math.cast(u32, try self.number(try self.need(e, "attribute"), "attribute")) orelse return self.invalid("attribute must be a u32 index", .{}),
                .value = try self.wire(try self.need(e, "value")),
            };
            var o = try self.callOptions(op);
            return self.mutation(abi.slopifc_native_edit_commit(m, rows.ptr, rows.len, &o, &result, &err), err, result, false, false);
        }
        if (eql(name, "delete") or eql(name, "delete_entities")) {
            const list = try self.idList(try self.need(op, "ids"), "ids");
            return self.mutation(helpers.slopifc_native_edit_delete(m, list.ptr, list.len, try self.helperOptions(op, false), &result, &err), err, result, true, false);
        }
        if (eql(name, "remove_product")) {
            var flags: u32 = 0;
            inline for (.{ .{ "relationships", 1, true }, .{ "placement", 2, true }, .{ "representation", 4, true }, .{ "propertySets", 8, true }, .{ "cascadeDependents", 16, true }, .{ "cascadeFillings", 32, false } }) |entry| {
                const on = if (get(op, entry[0])) |v| try self.flag(v, entry[0]) else entry[2];
                if (on) flags |= entry[1];
            }
            const dry = try self.flag(get(op, "dryRun"), "dryRun");
            return self.mutation(helpers.slopifc_native_edit_remove_product(m, try self.number(try self.need(op, "product"), "product"), flags, try self.helperOptions(op, dry), &result, &err), err, result, true, false);
        }
        if (eql(name, "drop_property_set")) {
            const scope_name = if (get(op, "scope")) |s| try self.text(s, "scope") else "products";
            const scope_id: u32 = if (eql(scope_name, "products")) 0 else if (eql(scope_name, "types")) 1 else if (eql(scope_name, "shared_definition") or eql(scope_name, "shared-definition")) 2 else return self.invalid("unknown drop scope \"{s}\"", .{scope_name});
            const owners = if (get(op, "owners")) |v| try self.idList(v, "owners") else &[_]u64{};
            const dry = try self.flag(get(op, "dryRun"), "dryRun");
            return self.mutation(helpers.slopifc_native_edit_drop_property_set(m, try self.number(try self.need(op, "set"), "set"), scope_id, owners.ptr, owners.len, try self.helperOptions(op, dry), &result, &err), err, result, true, false);
        }
        if (eql(name, "remove_relationship_member")) {
            const dry = try self.flag(get(op, "dryRun"), "dryRun");
            const cascade = try self.flag(get(op, "cascadeDependents"), "cascadeDependents");
            return self.mutation(helpers.slopifc_native_edit_remove_relationship_member(m, try self.number(try self.need(op, "relationship"), "relationship"), try self.number(try self.need(op, "member"), "member"), @intFromBool(cascade), try self.helperOptions(op, dry), &result, &err), err, result, true, false);
        }
        if (eql(name, "purge_unreferenced")) {
            const dry = try self.flag(get(op, "dryRun"), "dryRun");
            var types: std.ArrayList(Bytes) = .empty;
            if (get(op, "types")) |list| {
                if (list != .array) return self.invalid("types must be an array", .{});
                for (list.array.items) |item| try types.append(self.arena, .from(try self.text(item, "type")));
            }
            return self.mutation(helpers.slopifc_native_edit_purge_unreferenced(m, types.items.ptr, types.items.len, try self.helperOptions(op, dry), &result, &err), err, result, true, false);
        }
        if (eql(name, "undo") or eql(name, "redo") or eql(name, "clear_history")) {
            var o = try self.callOptions(op);
            const status = if (eql(name, "undo")) abi.slopifc_native_edit_undo(m, &o, &result, &err) else if (eql(name, "redo")) abi.slopifc_native_edit_redo(m, &o, &result, &err) else abi.slopifc_native_edit_clear_history(m, &o, &result, &err);
            return self.mutation(status, err, result, false, false);
        }
        if (eql(name, "bootstrap")) return self.bootstrap(op);
        if (eql(name, "add_storeys")) return self.addStoreys(op);
        if (eql(name, "stamp_header")) {
            const s = try self.headerStamp(try self.need(op, "stamp"));
            var o = try self.callOptions(op);
            return self.mutation(create_abi.slopifc_native_edit_stamp_header(m, s, &o, &result, &err), err, result, false, false);
        }
        if (eql(name, "create_typed")) return self.createTyped(op);
        if (eql(name, "add_triangle_meshes") or eql(name, "add_swept_solids") or eql(name, "add_products") or eql(name, "add_mapped_items") or eql(name, "add_analytic_breps"))
            return self.builder(op, name);

        // Queries.
        if (eql(name, "get_revision")) {
            var revision: u64 = 0;
            try self.check(abi.slopifc_native_edit_get_revision(m, &revision, &err), err, null);
            return self.idString(revision);
        }
        if (eql(name, "get_state")) {
            try self.check(abi.slopifc_native_edit_get_state(m, &result, &err), err, result);
            defer abi.slopifc_native_edit_result_release(result.?);
            const view = resultView(result.?);
            var map = try self.stateJson(view.state);
            try self.put(&map, "historyBytes", self.idString(view.history_bytes));
            return .{ .object = map };
        }
        if (eql(name, "get_change_summary")) {
            try self.check(abi.slopifc_native_edit_get_change_summary(m, &result, &err), err, result);
            defer abi.slopifc_native_edit_result_release(result.?);
            return self.changeJson(resultView(result.?).change);
        }
        if (eql(name, "get_source_digest")) {
            try self.check(abi.slopifc_native_edit_get_source_digest(m, &result, &err), err, result);
            defer abi.slopifc_native_edit_result_release(result.?);
            const hex = std.fmt.bytesToHex(bytesOf(result.?)[0..32].*, .lower);
            return .{ .string = try self.arena.dupe(u8, &hex) };
        }
        if (eql(name, "can_clear_history")) {
            try self.check(abi.slopifc_native_edit_can_clear_history(m, &result, &err), err, result);
            defer abi.slopifc_native_edit_result_release(result.?);
            const p = resultView(result.?).preflight;
            var map: ObjectMap = .empty;
            try self.put(&map, "fits", .{ .bool = p.fits != 0 });
            try self.put(&map, "neededBytes", self.idString(p.needed_bytes));
            try self.put(&map, "availableBytes", self.idString(p.available_bytes));
            try self.put(&map, "liveBytes", self.idString(p.live_bytes));
            try self.put(&map, "reclaimableBytes", self.idString(p.reclaimable_bytes));
            return .{ .object = map };
        }
        if (eql(name, "diff")) {
            const baseline = if (get(op, "baseline")) |b| try self.text(b, "baseline") else "saved";
            // Other literals reach the native call, which refuses them like TS.
            const code: u32 = if (eql(baseline, "original")) 0 else if (eql(baseline, "saved")) 1 else 2;
            try self.check(abi.slopifc_native_edit_diff(m, code, &result, &err), err, result);
            defer abi.slopifc_native_edit_result_release(result.?);
            return self.diffJson(bytesOf(result.?), baseline);
        }
        if (eql(name, "retain_point")) {
            const point = if (get(op, "name")) |value| Bytes.from(try self.text(value, "name")) else Bytes{};
            const opt = try self.callOptions(op);
            var stamp: compare_abi.Stamp = undefined;
            try self.check(ne.points.slopifc_native_edit_point_retain(m, point.ptr, point.len, &opt, &stamp, &err), err, null);
            var object: ObjectMap = .empty;
            try self.put(&object, "owner", self.idString(stamp.owner_generation));
            try self.put(&object, "revision", self.idString(stamp.revision));
            try self.put(&object, "storage", self.idString(stamp.storage_generation));
            return .{ .object = object };
        }
        if (eql(name, "release_point")) {
            const point = if (get(op, "name")) |value| Bytes.from(try self.text(value, "name")) else Bytes{};
            const stamp = if (get(op, "stamp")) |value| try self.compareStamp(m, value) else null;
            try self.check(ne.points.slopifc_native_edit_point_release(m, if (stamp) |*value| value else null, point.ptr, point.len, &err), err, null);
            return .null;
        }
        if (eql(name, "points"))
            return self.readJson(ne.points.slopifc_native_edit_point_list(m, &result, &err), err, result);
        if (eql(name, "compare")) return self.sessionCompare(op);
        if (eql(name, "compare_page")) return self.sessionComparePage(op);
        if (eql(name, "get_edit_ledger")) {
            const baseline = if (get(op, "baseline")) |b| try self.text(b, "baseline") else "saved";
            const code: u32 = if (eql(baseline, "original")) 0 else if (eql(baseline, "saved")) 1 else 2;
            return self.readJson(ne.ledger.slopifc_native_edit_get_edit_ledger(m, code, null, &result, &err), err, result);
        }
        if (eql(name, "get_ledger_elements")) {
            const list = try self.idList(try self.need(op, "ids"), "ids");
            const filter = if (get(op, "filter")) |f| try self.text(f, "filter") else "";
            const offset = try self.optionalNumber(get(op, "offset"), "offset") orelse 0;
            const limit = try self.optionalNumber(get(op, "limit"), "limit") orelse 50;
            return self.readJson(ne.ledger.slopifc_native_edit_get_ledger_elements(m, list.ptr, list.len, filter.ptr, filter.len, offset, limit, null, &result, &err), err, result);
        }
        if (eql(name, "inspect_edit")) return self.readJson(ne.inspect.slopifc_native_edit_inspect_edit(m, try self.number(try self.need(op, "id"), "id"), null, &result, &err), err, result);
        if (eql(name, "inspect_edits")) {
            const list = try self.idList(try self.need(op, "ids"), "ids");
            return self.readJson(ne.inspect.slopifc_native_edit_inspect_edits(m, list.ptr, list.len, null, &result, &err), err, result);
        }
        if (eql(name, "get_property_scope")) {
            const include = try self.flag(get(op, "includeIds"), "includeIds");
            return self.readJson(ne.inspect.slopifc_native_edit_get_property_scope(m, try self.number(try self.need(op, "set"), "set"), try self.number(try self.need(op, "property"), "property"), try self.optionalNumber(get(op, "offset"), "offset") orelse 0, @intFromBool(include), null, &result, &err), err, result);
        }
        if (eql(name, "visible_property_users")) return self.integersJson(helpers.slopifc_native_edit_visible_property_users(m, try self.number(try self.need(op, "set"), "set"), try self.number(try self.need(op, "property"), "property"), null, &result, &err), err, result);
        if (eql(name, "visible_property_user_count")) {
            try self.check(helpers.slopifc_native_edit_visible_property_user_count(m, try self.number(try self.need(op, "set"), "set"), try self.number(try self.need(op, "property"), "property"), null, &result, &err), err, result);
            defer abi.slopifc_native_edit_result_release(result.?);
            return .{ .integer = @intCast(integers(result.?)[0]) };
        }
        if (eql(name, "reference_owners")) {
            const roles = [_][]const u8{ "property", "set", "type", "product", "assigned-type" };
            const role = try self.text(try self.need(op, "kind"), "kind");
            const index = for (roles, 0..) |r, i| {
                if (eql(r, role)) break i;
            } else return self.invalid("unknown reference role \"{s}\"", .{role});
            return self.integersJson(helpers.slopifc_native_edit_reference_owners(m, try self.number(try self.need(op, "id"), "id"), @intCast(index), null, &result, &err), err, result);
        }
        if (eql(name, "prepare_reference_index") or eql(name, "prepare_edit_references")) {
            const cap = try self.optionalNumber(get(op, "capBytes"), "capBytes") orelse 0;
            return self.indexInfoJson(helpers.slopifc_native_edit_prepare_reference_index(m, cap, null, &result, &err), err, result);
        }
        if (eql(name, "get_reference_index_info")) return self.indexInfoJson(helpers.slopifc_native_edit_get_reference_index_info(m, &result, &err), err, result);
        if (eql(name, "release_reference_index")) return self.indexInfoJson(helpers.slopifc_native_edit_release_reference_index(m, &result, &err), err, result);
        if (eql(name, "get_owner_history")) {
            try self.check(helpers.slopifc_native_edit_get_owner_history(m, try self.number(try self.need(op, "id"), "id"), &result, &err), err, result);
            defer abi.slopifc_native_edit_result_release(result.?);
            const list = integers(result.?);
            return if (list.len == 0) .null else self.idString(list[0]);
        }
        if (eql(name, "find_property_by_name")) {
            const s = try self.text(try self.need(op, "set"), "set");
            const p = try self.text(try self.need(op, "property"), "property");
            return self.readJson(named.slopifc_native_edit_find_property_by_name(m, try self.number(try self.need(op, "id"), "id"), s.ptr, s.len, p.ptr, p.len, &result, &err), err, result);
        }
        if (eql(name, "find_properties_by_name")) {
            const s = try self.text(try self.need(op, "set"), "set");
            const p = try self.text(try self.need(op, "property"), "property");
            const list = try self.idList(try self.need(op, "ids"), "ids");
            return self.readJson(named.slopifc_native_edit_find_properties_by_name(m, list.ptr, list.len, s.ptr, s.len, p.ptr, p.len, &result, &err), err, result);
        }
        if (eql(name, "find_element_by_guid")) {
            const guid = try self.text(try self.need(op, "guid"), "guid");
            const status = abi.slopifc_native_edit_find_element_by_guid(m, guid.ptr, guid.len, &result, &err);
            if (status == .unknown_entity) {
                if (err) |handle| abi.slopifc_native_edit_error_release(handle);
                return .null;
            }
            try self.check(status, err, result);
            defer abi.slopifc_native_edit_result_release(result.?);
            const view = readView(result.?);
            return self.idString(view.rows.?[0].id);
        }
        if (eql(name, "generate_global_id")) {
            const random = if (get(op, "randomBytes")) |rb| try self.hexBytes(rb, "randomBytes") else &[_]u8{};
            var global: [22]u8 = undefined;
            const status = helpers.slopifc_native_edit_generate_global_id(random.ptr, random.len, if (get(op, "randomBytes") != null) helpers.flag_random_bytes else 0, &global, &err);
            try self.check(status, err, null);
            return .{ .string = try self.arena.dupe(u8, &global) };
        }
        if (eql(name, "ifc_enumeration_values") or eql(name, "enumeration_values")) {
            const type_name = try self.text(try self.need(op, "type"), "type");
            const schema = if (get(op, "schema")) |s| try schemaNumber(self, try self.text(s, "schema")) else self.schema;
            return self.readJson(ne.enumerations.slopifc_native_edit_enumeration_values(schema, type_name.ptr, type_name.len, &result, &err), err, result);
        }
        if (eql(name, "validate")) {
            var request: ne.validate.ValidateRequest = .{ .budget_version = 1, .max_diagnostics = try self.optionalNumber(get(op, "maxDiagnostics"), "maxDiagnostics") orelse 1000 };
            if (try self.optionalNumber(get(op, "workBudget"), "workBudget")) |budget| {
                request.flags |= ne.validate.flag_work_budget;
                request.work_budget = budget;
            }
            return self.readJson(ne.validate.slopifc_native_edit_validate(m, null, &request, null, &result, &err), err, result);
        }
        if (eql(name, "is_closed")) return .{ .bool = self.closed or abi.slopifc_native_edit_is_closed(m) != 0 };

        // Saves and receipts.
        if (eql(name, "save")) return self.savePath(op);
        if (eql(name, "save_buffered")) return self.saveBuffered(op);
        if (eql(name, "mark_saved")) {
            const held = try self.findReceipt(op, .save);
            var o = try self.callOptions(op);
            try self.check(abi.slopifc_native_edit_mark_saved(m, held.save, &o, &err), err, null);
            return .null;
        }
        if (eql(name, "release_save")) {
            const alias = try self.text(try self.need(op, "receipt"), "receipt");
            const removed = self.receipts.fetchRemove(alias) orelse return .{ .bool = false };
            switch (removed.value) {
                .save => |s| abi.slopifc_native_edit_release_save(s),
                .path => |r| abi.slopifc_native_edit_release_path_receipt(r),
            }
            return .{ .bool = true };
        }
        if (eql(name, "mark_path_saved") or eql(name, "path_publication_status")) {
            const held = try self.findReceipt(op, .path);
            var o: abi.Options = .{};
            var outcome: ?*ne.path.Outcome = null;
            const status = if (eql(name, "mark_path_saved"))
                abi.slopifc_native_edit_mark_path_saved(held.path, &o, &outcome, &err)
            else
                abi.slopifc_native_edit_path_publication_status(held.path, &o, &outcome, &err);
            return self.publication(status, err, outcome, eql(name, "path_publication_status"));
        }
        if (eql(name, "release_path_receipt")) {
            const alias = try self.text(try self.need(op, "receipt"), "receipt");
            const removed = self.receipts.fetchRemove(alias) orelse return .{ .bool = false };
            switch (removed.value) {
                .path => |r| abi.slopifc_native_edit_release_path_receipt(r),
                .save => |s| abi.slopifc_native_edit_release_save(s),
            }
            return .{ .bool = true };
        }
        if (eql(name, "end") or eql(name, "close")) {
            abi.slopifc_native_edit_close(m);
            self.closed = true;
            return .null;
        }
        return self.invalid("unknown op \"{s}\"", .{name});
    }

    fn simpleError(self: *Runner, code: []const u8) !Json {
        var map: ObjectMap = .empty;
        try self.put(&map, "code", .{ .string = code });
        return .{ .object = map };
    }

    fn compareStamp(self: *Runner, owner: *Owner, value: Json) !compare_abi.Stamp {
        return .{
            .owner_generation = try self.optionalNumber(get(value, "owner"), "owner") orelse owner.generation,
            .revision = try self.number(try self.need(value, "revision"), "revision"),
            .storage_generation = try self.number(try self.need(value, "storage"), "storage"),
        };
    }

    fn compareSelector(self: *Runner, owner: *Owner, value: Json) !ne.views.SelectorV2 {
        var out: ne.views.SelectorV2 = .{};
        const at = if (value == .string) value else get(value, "at");
        if (at) |selector| {
            const alias = try self.text(selector, "view alias");
            out.base.kind = if (eql(alias, "original"))
                ne.views.selector_opened
            else if (eql(alias, "saved"))
                ne.views.selector_saved
            else if (eql(alias, "current"))
                ne.views.selector_current
            else
                return self.invalid("unknown view alias '{s}'", .{alias});
        } else if (get(value, "point")) |point| {
            out.base.kind = ne.views.selector_named;
            out.point = .from(try self.text(point, "point name"));
        } else {
            const stamp = try self.compareStamp(owner, value);
            out.base.kind = ne.views.selector_revision;
            out.base.owner_generation = stamp.owner_generation;
            out.base.revision = stamp.revision;
            out.base.storage_generation = stamp.storage_generation;
        }
        if (get(value, "expected")) |wanted_stamp| {
            if (out.base.kind == ne.views.selector_revision or out.base.kind == ne.views.selector_opened)
                return self.invalid("this selector does not take an expected stamp", .{});
            const stamp = try self.compareStamp(owner, wanted_stamp);
            out.base.flags = ne.views.selector_expected;
            out.base.owner_generation = stamp.owner_generation;
            out.base.revision = stamp.revision;
            out.base.storage_generation = stamp.storage_generation;
        }
        return out;
    }

    fn comparisonEnum(self: *Runner, comptime T: type, value: Json, what: []const u8) !T {
        const name = try self.text(value, what);
        return std.meta.stringToEnum(T, name) orelse self.invalid("unknown {s} '{s}'", .{ what, name });
    }

    fn comparisonNumber(self: *Runner, comptime T: type, value: Json, what: []const u8) !T {
        return std.math.cast(T, try self.number(value, what)) orelse self.invalid("{s} is out of range", .{what});
    }

    fn compareOptions(self: *Runner, value: ?Json) !compare_abi.CompareRequest {
        var options: compare_abi.CompareRequest = .{};
        const request = value orelse return options;
        if (request != .object) return self.invalid("compare request must be an object", .{});
        var fields = request.object.iterator();
        while (fields.next()) |item| {
            const key = item.key_ptr.*;
            const field = item.value_ptr.*;
            if (eql(key, "version")) {
                options.base.version = try self.comparisonNumber(u32, field, key);
            } else if (eql(key, "mode")) {
                options.base.mode = @backingInt(try self.comparisonEnum(compare_types.Mode, field, key));
            } else if (eql(key, "categories")) {
                if (field != .array) return self.invalid("categories must be an array", .{});
                options.base.categories = 0;
                for (field.array.items) |entry| options.base.categories |= @as(u32, 1) << @intCast(@backingInt(try self.comparisonEnum(compare_types.Category, entry, key)));
            } else if (eql(key, "geometryToleranceMetres")) {
                options.base.flags |= compare_abi.wire.flag_tolerance;
                options.base.tolerance_metres = try self.scalar(f64, field, key);
            } else if (eql(key, "fastPathOff")) {
                if (try self.flag(field, key)) options.base.flags |= compare_abi.wire.flag_fast_path_off;
            } else if (eql(key, "head")) {
                if (try self.flag(field, key)) options.base.flags |= compare_abi.wire.flag_head;
            } else if (eql(key, "limits")) {
                if (field != .object) return self.invalid("limits must be an object", .{});
                var limits = field.object.iterator();
                while (limits.next()) |limit| {
                    inline for (.{
                        "work",         "tolerance_visits", "tolerance_payload_bytes", "roots",     "walk_rows",     "cancel_at_work", "scratch_limit_bytes",
                        "memo_entries", "issues",           "depth",                   "page_rows", "preview_bytes", "walk_passes",
                    }) |limit_name| {
                        if (eql(limit_name, limit.key_ptr.*)) {
                            @field(options.base, limit_name) = try self.comparisonNumber(@TypeOf(@field(options.base, limit_name)), limit.value_ptr.*, limit_name);
                            break;
                        }
                    } else return self.invalid("unknown compare limit '{s}'", .{limit.key_ptr.*});
                }
            } else return self.invalid("unknown compare request field '{s}'", .{key});
        }
        return options;
    }

    fn comparePair(self: *Runner, left: *Owner, from: *const ne.views.Selector, right: *Owner, to: *const ne.views.Selector, options: *const compare_abi.CompareRequest) !*Result {
        var first: ?*ne.views.View = null;
        var second: ?*ne.views.View = null;
        var err: ?*NativeError = null;
        try self.check(ne.views.slopifc_native_edit_view_acquire_pair(left, from, right, to, &first, &second, &err), err, null);
        defer ne.views.release(first.?);
        defer ne.views.release(second.?);
        const interrupt = try compare_interrupt.Scope.init();
        defer interrupt.deinit();
        var out: ?*Result = null;
        try self.check(compare_abi.slopifc_native_edit_compare_views(first, second, options, compare_interrupt.token(), &out, &err), err, out);
        return out.?;
    }

    fn sessionCompare(self: *Runner, op: Json) !Json {
        const m = self.owner;
        const first_value = get(op, "from") orelse Json{ .string = "original" };
        const second_value = get(op, "to") orelse Json{ .string = "current" };
        const first = try self.compareSelector(m, first_value);
        const second = try self.compareSelector(m, second_value);
        var options = try self.compareOptions(get(op, "request"));
        options.from_name = if (first_value == .string) .from(first_value.string) else first.point;
        options.to_name = if (second_value == .string) .from(second_value.string) else second.point;
        const job = try self.comparePair(m, &first.base, m, &second.base, &options);
        var retained = false;
        defer if (!retained) job.release();
        const output = try self.parsed(job);
        if (get(op, "as")) |label| {
            const key = try self.text(label, "report name");
            if (try self.comparisons.fetchPut(self.arena, key, .{ .job = job })) |old| old.value.job.release();
            retained = true;
        }
        return output;
    }

    fn sessionComparePage(self: *Runner, op: Json) !Json {
        const name = try self.text(try self.need(op, "report"), "report");
        const comparison = self.comparisons.getPtr(name) orelse return self.invalid("unknown report '{s}'", .{name});
        var request: compare_abi.wire.PageRequestV1 = .{};
        if (get(op, "page")) |value| request.kind = @backingInt(try self.comparisonEnum(compare_abi.PageKind, value, "page"));
        if (get(op, "rows")) |value| request.rows = try self.comparisonNumber(u32, value, "rows");
        if (get(op, "product")) |value| {
            request.product = if (value == .integer and value.integer < 0)
                value.integer
            else
                try self.comparisonNumber(u32, value, "product");
        }
        if (get(op, "section")) |value| request.section = @backingInt(try self.comparisonEnum(compare_types.Section, value, "section"));
        if (get(op, "kind")) |value| request.entry_kind = @backingInt(try self.comparisonEnum(compare_types.Kind, value, "kind"));
        if (get(op, "side")) |value| request.side = @backingInt(try self.comparisonEnum(compare_types.Side, value, "side"));
        if (get(op, "status")) |value| request.status = @backingInt(try self.comparisonEnum(compare_types.ProductStatus, value, "status"));
        if (get(op, "category")) |value| request.category = @backingInt(try self.comparisonEnum(compare_types.Category, value, "category"));
        if (get(op, "id")) |value| request.id = try self.number(value, "id");
        var cursor: ?compare_abi.Cursor = null;
        if (try self.flag(get(op, "next"), "next")) {
            if (get(op, "cursor") != null) return self.invalid("provide next or cursor", .{});
            cursor = comparison.next orelse return self.invalid("report '{s}' has no next page", .{name});
        }
        if (get(op, "cursor")) |value| {
            const text_value = try self.text(value, "cursor");
            var decoded: compare_abi.Cursor = .{};
            _ = std.fmt.hexToBytes(&decoded.bytes, text_value) catch return self.refuse(.invalid_cursor, null);
            if (text_value.len != 2 * decoded.bytes.len) return self.refuse(.invalid_cursor, null);
            cursor = decoded;
        }
        if (get(op, "cursorFrom")) |value| {
            if (cursor != null) return self.invalid("provide one cursor source", .{});
            const source = try self.text(value, "cursor report");
            const previous = self.comparisons.get(source) orelse return self.invalid("unknown report '{s}'", .{source});
            cursor = previous.next orelse return self.invalid("report '{s}' has no next page", .{source});
        }
        var next: compare_abi.Cursor = .{};
        var page: ?*Result = null;
        var err: ?*NativeError = null;
        try self.check(compare_abi.slopifc_native_edit_compare_page(comparison.job, &request, if (cursor) |*value| value else null, &next, &page, &err), err, page);
        defer page.?.release();
        comparison.next = if (page.?.view.final == 0) next else null;
        return self.parsed(page.?);
    }

    fn findReceipt(self: *Runner, op: Json, comptime kind: std.meta.Tag(Receipt)) !Receipt {
        const alias = try self.text(try self.need(op, "receipt"), "receipt");
        const found = self.receipts.get(alias) orelse return self.invalid("unknown receipt alias \"{s}\"", .{alias});
        if (found != kind) return self.invalid("receipt \"{s}\" is not a {s} receipt", .{ alias, @tagName(kind) });
        return found;
    }

    fn bootstrap(self: *Runner, op: Json) !Json {
        var request: create_abi.Bootstrap = .{ .project_name = .from(try self.text(try self.need(op, "projectName"), "projectName")) };
        if (get(op, "lengthPrefix")) |prefix| {
            request.flags |= create_abi.bootstrap_length_prefix;
            const upper = try std.ascii.allocUpperString(self.arena, try self.text(prefix, "lengthPrefix"));
            request.length_prefix = .from(upper);
        }
        if (get(op, "spatial")) |spatial| {
            try self.only(spatial, &.{ "site", "building", "storey" }, "spatial");
            request.flags |= create_abi.bootstrap_spatial;
            request.site = .from(try self.text(try self.need(spatial, "site"), "site"));
            request.building = .from(try self.text(try self.need(spatial, "building"), "building"));
            request.storey = .from(try self.text(try self.need(spatial, "storey"), "storey"));
        }
        if (get(op, "owner")) |owner| {
            try self.only(owner, &.{ "person", "organization", "application", "applicationIdentifier", "applicationVersion", "timestamp" }, "owner");
            request.flags |= create_abi.bootstrap_owner;
            request.person = .from(try self.text(try self.need(owner, "person"), "person"));
            request.organization = .from(try self.text(try self.need(owner, "organization"), "organization"));
            request.application = .from(try self.text(try self.need(owner, "application"), "application"));
            request.application_identifier = .from(try self.text(try self.need(owner, "applicationIdentifier"), "applicationIdentifier"));
            request.application_version = .from(try self.text(try self.need(owner, "applicationVersion"), "applicationVersion"));
            request.owner_timestamp = @intCast(try self.number(try self.need(owner, "timestamp"), "timestamp"));
        }
        if (get(op, "headerStamp")) |stamp| {
            request.flags |= create_abi.bootstrap_header_stamp;
            request.header_stamp = (try self.headerStamp(stamp)).*;
        }
        if (get(op, "randomBytes")) |rb| {
            request.flags |= create_abi.bootstrap_random_bytes;
            request.random_bytes = .from(try self.hexBytes(rb, "randomBytes"));
        }
        var o = try self.callOptions(op);
        var result: ?*Result = null;
        var err: ?*NativeError = null;
        return self.mutation(create_abi.slopifc_native_edit_bootstrap(self.owner, &request, &o, &result, &err), err, result, false, true);
    }

    fn addStoreys(self: *Runner, op: Json) !Json {
        const storeys = try self.need(op, "storeys");
        if (storeys != .array) return self.invalid("storeys must be an array", .{});
        const rows = try self.arena.alloc(create_abi.StoreyRow, storeys.array.items.len);
        for (storeys.array.items, rows) |row, *out| {
            try self.only(row, &.{ "name", "elevation", "as" }, "storey");
            if (get(row, "as")) |alias| _ = try self.text(alias, "as");
            out.* = .{
                .name = .from(try self.text(try self.need(row, "name"), "name")),
                .elevation = try self.scalar(f64, try self.need(row, "elevation"), "elevation"),
            };
        }
        var request: create_abi.StoreyRequest = .{
            .building = try self.number(try self.need(op, "building"), "building"),
            .owner_history = try self.optionalNumber(get(op, "ownerHistory"), "ownerHistory") orelse 0,
            .rows = .of(rows),
        };
        if (get(op, "randomBytes")) |rb| {
            request.flags |= create_abi.storey_random_bytes;
            request.random_bytes = .from(try self.hexBytes(rb, "randomBytes"));
        }
        var options = try self.callOptions(op);
        var result: ?*Result = null;
        var err: ?*NativeError = null;
        const value = try self.mutation(create_abi.slopifc_native_edit_storeys(self.owner, &request, &options, &result, &err), err, result, false, true);
        const ids = get(get(value, "createdIDs").?, "rowIDs").?.array.items;
        for (storeys.array.items, ids) |row, id| {
            if (get(row, "as")) |alias| try self.ids.put(self.arena, alias.string, try self.number(id, "storey ID"));
        }
        return value;
    }

    fn headerStamp(self: *Runner, v: Json) !*create_abi.HeaderStamp {
        try self.only(v, &.{ "timestamp", "authors", "originatingSystem" }, "the header stamp");
        const out = try self.arena.create(create_abi.HeaderStamp);
        out.* = .{ .timestamp = .from(try self.text(try self.need(v, "timestamp"), "timestamp")) };
        if (get(v, "authors")) |list| {
            if (list != .array) return self.invalid("authors must be an array", .{});
            const authors = try self.arena.alloc(Bytes, list.array.items.len);
            for (list.array.items, authors) |item, *slot| slot.* = .from(try self.text(item, "author"));
            out.authors = authors.ptr;
            out.author_count = authors.len;
        }
        if (get(v, "originatingSystem")) |s| out.originating_system = .from(try self.text(s, "originatingSystem"));
        return out;
    }

    /// `create_typed`: `rows` of `{type, attributes, as?}` in one transaction;
    /// `as` names the new ID for `$name` references in later rows and operations.
    fn createTyped(self: *Runner, op: Json) !Json {
        const rows_json = get(op, "rows") orelse blk: {
            var single: Array = .init(self.arena);
            try single.append(op);
            break :blk Json{ .array = single };
        };
        if (rows_json != .array) return self.invalid("rows must be an array", .{});
        // The single-row form is the operation itself, checked by checkFields.
        if (get(op, "rows") != null) for (rows_json.array.items) |row| try self.only(row, &.{ "type", "attributes", "as" }, "a create_typed row");
        var o = try self.callOptions(op);
        var token: u64 = 0;
        var err: ?*NativeError = null;
        try self.check(create_abi.slopifc_native_edit_begin_transaction(self.owner, &o, &token, &err), err, null);
        errdefer _ = create_abi.slopifc_native_edit_abort_transaction(self.owner, token, null);
        const created = try self.arena.alloc(u64, rows_json.array.items.len);
        for (rows_json.array.items, created) |row, *slot| {
            const typed: create_abi.TypedCreate = .{
                .type_name = .from(try self.text(try self.need(row, "type"), "type")),
                .attributes = try self.attributeTuple(try self.need(row, "attributes")),
            };
            var id: u64 = 0;
            try self.check(create_abi.slopifc_native_edit_create_typed(self.owner, token, @ptrCast(&typed), 1, @ptrCast(&id), &err), err, null);
            slot.* = id;
            if (get(row, "as")) |alias| try self.ids.put(self.arena, try self.text(alias, "as"), id);
        }
        var result: ?*Result = null;
        var publish_options: abi.Options = .{};
        const status = create_abi.slopifc_native_edit_publish_transaction(self.owner, token, &publish_options, &result, &err);
        var out = try self.mutation(status, err, result, false, false);
        try out.object.put(self.arena, "createdIDs", try self.idArray(created));
        return out;
    }

    // ------------------------------------------------ columnar builders

    /// A numeric JSON array as `T` values; `width` > 1 accepts nested rows.
    fn column(self: *Runner, comptime T: type, v: ?Json, width: usize, what: []const u8) ![]T {
        const value = v orelse return &.{};
        if (value != .array) return self.invalid("{s} must be an array", .{what});
        var out: std.ArrayList(T) = .empty;
        for (value.array.items) |item| {
            if (item == .array) {
                if (item.array.items.len != width) return self.invalid("{s} rows must have {d} values", .{ what, width });
                for (item.array.items) |inner| try out.append(self.arena, try self.scalar(T, inner, what));
            } else try out.append(self.arena, try self.scalar(T, item, what));
        }
        if (out.items.len % width != 0) return self.invalid("{s} must hold a multiple of {d} values", .{ what, width });
        return out.items;
    }

    fn scalar(self: *Runner, comptime T: type, v: Json, what: []const u8) !T {
        if (T == f64) return switch (v) {
            .integer => |n| @floatFromInt(n),
            .float => |f| f,
            .number_string => |s| std.fmt.parseFloat(f64, s) catch self.invalid("{s} must hold numbers", .{what}),
            else => self.invalid("{s} must hold numbers", .{what}),
        };
        if (v == .bool and T == u8) return @intFromBool(v.bool);
        const n = try self.number(v, what);
        return std.math.cast(T, n) orelse self.invalid("{s} value {d} is out of range", .{ what, n });
    }

    fn frames(self: *Runner, v: ?Json, what: []const u8) !create_abi.Frames {
        const value = v orelse return self.invalid("missing field \"{s}\"", .{what});
        try self.only(value, &.{ "positions", "axes", "refDirections" }, what);
        const positions = try self.column(f64, get(value, "positions") orelse return self.invalid("{s}.positions is required", .{what}), 3, "positions");
        const axes = try self.column(f64, get(value, "axes"), 3, "axes");
        const refs = try self.column(f64, get(value, "refDirections"), 3, "refDirections");
        return .{
            .positions = .of(std.mem.bytesAsSlice([3]f64, std.mem.sliceAsBytes(positions))),
            .axes = .of(std.mem.bytesAsSlice([3]f64, std.mem.sliceAsBytes(axes))),
            .ref_directions = .of(std.mem.bytesAsSlice([3]f64, std.mem.sliceAsBytes(refs))),
        };
    }

    fn vec(comptime n: usize, values_: []f64) create_abi.Span([n]f64) {
        return .of(@as([]const [n]f64, @alignCast(std.mem.bytesAsSlice([n]f64, std.mem.sliceAsBytes(values_)))));
    }

    /// TS builder columns as JSON arrays (`addTriangleMeshes` uses
    /// `vertexOffsets`/`triangleOffsets` with mesh count + 1 entries each).
    fn builder(self: *Runner, op: Json, name: []const u8) !Json {
        const c = get(op, "columns") orelse op;
        var o = try self.callOptions(op);
        var result: ?*Result = null;
        var err: ?*NativeError = null;
        const m = self.owner;
        if (eql(name, "add_triangle_meshes")) {
            const positions = try self.column(f64, get(c, "positions"), 3, "positions");
            const indices = try self.column(u32, get(c, "indices"), 3, "indices");
            var columns: create_abi.MeshColumns = .{
                .positions = if (positions.len == 0) null else positions.ptr,
                .vertex_count = positions.len / 3,
                .indices = .of(@as([]const [3]u32, @alignCast(std.mem.bytesAsSlice([3]u32, std.mem.sliceAsBytes(indices))))),
                .vertex_offsets = .of(try self.column(u64, get(c, "vertexOffsets"), 1, "vertexOffsets")),
                .triangle_offsets = .of(try self.column(u64, get(c, "triangleOffsets"), 1, "triangleOffsets")),
                .closed = .of(try self.column(u8, get(c, "closed"), 1, "closed")),
            };
            return self.mutation(create_abi.slopifc_native_edit_triangle_meshes(m, &columns, &o, &result, &err), err, result, false, true);
        }
        if (eql(name, "add_swept_solids")) {
            var columns: create_abi.SweptSolidColumns = .{
                .profile_kinds = .of(try self.column(u8, get(c, "profileKinds"), 1, "profileKinds")),
                .profile_parameters = vec(4, try self.column(f64, get(c, "profileParameters"), 4, "profileParameters")),
                .placements = try self.frames(get(c, "placements"), "placements"),
                .sweep_kinds = .of(try self.column(u8, get(c, "kinds"), 1, "kinds")),
                .directions = vec(3, try self.column(f64, get(c, "directions"), 3, "directions")),
                .axis_origins = vec(3, try self.column(f64, get(c, "axisOrigins"), 3, "axisOrigins")),
                .depths_or_angles = .of(try self.column(f64, get(c, "depthsOrAngles"), 1, "depthsOrAngles")),
                .ring_points = vec(2, try self.column(f64, get(c, "ringPoints"), 2, "ringPoints")),
                .ring_offsets = .of(try self.column(u64, get(c, "ringOffsets"), 1, "ringOffsets")),
                .profile_ring_offsets = .of(try self.column(u64, get(c, "profileRingOffsets"), 1, "profileRingOffsets")),
            };
            return self.mutation(create_abi.slopifc_native_edit_swept_solids(m, &columns, &o, &result, &err), err, result, false, true);
        }
        if (eql(name, "add_products")) {
            var columns: create_abi.ProductColumns = .{
                .body_context = try self.number(try self.need(c, "bodyContext"), "bodyContext"),
                .owner_history = try self.optionalNumber(get(c, "ownerHistory"), "ownerHistory") orelse 0,
                .kinds = .of(try self.column(u8, get(c, "kinds"), 1, "kinds")),
                .placements = try self.frames(get(c, "placements"), "placements"),
                .containers = .of(try self.column(u64, get(c, "containers"), 1, "containers")),
                .items = .of(try self.column(u64, get(c, "items"), 1, "items")),
                .item_offsets = .of(try self.column(u64, get(c, "itemOffsets"), 1, "itemOffsets")),
            };
            if (get(c, "names")) |names| {
                if (names != .array) return self.invalid("names must be an array", .{});
                var blob: std.ArrayList(u8) = .empty;
                const offsets = try self.arena.alloc(u64, names.array.items.len + 1);
                const present = try self.arena.alloc(u8, names.array.items.len);
                offsets[0] = 0;
                for (names.array.items, 0..) |item, i| {
                    present[i] = @intFromBool(item != .null);
                    if (item != .null) try blob.appendSlice(self.arena, try self.text(item, "name"));
                    offsets[i + 1] = blob.items.len;
                }
                columns.names = .of(blob.items);
                columns.name_offsets = .of(offsets);
                columns.name_present = .of(present);
            }
            if (get(c, "randomBytes")) |rb| {
                columns.flags |= create_abi.product_random_bytes;
                columns.random_bytes = .of(try self.hexBytes(rb, "randomBytes"));
            }
            return self.mutation(create_abi.slopifc_native_edit_products(m, &columns, &o, &result, &err), err, result, false, true);
        }
        if (eql(name, "add_analytic_breps")) {
            var columns: create_abi.BrepColumns = .{};
            if (get(op, "encoding")) |encoding| {
                columns.encoding = if (encoding == .string)
                    @backingInt(std.meta.stringToEnum(create_abi.breps.Encoding, encoding.string) orelse
                        return self.invalid("encoding must be auto, advanced or faceted", .{}))
                else
                    try self.scalar(u32, encoding, "encoding");
            }
            inline for (comptime std.meta.fieldNames(@TypeOf(create_abi.breps.names))) |field| {
                const name_ = @field(create_abi.breps.names, field);
                const T = @typeInfo(@FieldType(create_abi.breps.Columns, field)).pointer.child;
                const array = @typeInfo(T);
                const Scalar = if (array == .array) array.array.child else T;
                const width = if (array == .array) array.array.len else 1;
                const decoded = try self.column(Scalar, get(c, name_), width, name_);
                @field(columns, field) = .of(@as([]const T, @alignCast(std.mem.bytesAsSlice(T, std.mem.sliceAsBytes(decoded)))));
            }
            return self.mutation(create_abi.slopifc_native_edit_analytic_breps(m, &columns, &o, &result, &err), err, result, false, true);
        }
        var columns: create_abi.MappedItemColumns = .{
            .body_context = try self.number(try self.need(c, "bodyContext"), "bodyContext"),
            .items = .of(try self.column(u64, get(c, "items"), 1, "items")),
            .transforms = try self.frames(get(c, "transforms"), "transforms"),
            .scales = .of(try self.column(f64, get(c, "scales"), 1, "scales")),
            .mirrored = .of(try self.column(u8, get(c, "mirrored"), 1, "mirrored")),
        };
        return self.mutation(create_abi.slopifc_native_edit_mapped_items(m, &columns, &o, &result, &err), err, result, false, true);
    }

    fn diffJson(self: *Runner, data: []const u8, baseline: []const u8) !Json {
        var offset: usize = 0;
        const Reader = struct {
            fn int(comptime T: type, bytes: []const u8, at: *usize) T {
                const value = std.mem.readInt(T, bytes[at.*..][0..@sizeOf(T)], .little);
                at.* += @sizeOf(T);
                return value;
            }
        };
        const version = Reader.int(u32, data, &offset);
        const count = Reader.int(u32, data, &offset);
        const revision = Reader.int(u64, data, &offset);
        const baseline_revision = Reader.int(u64, data, &offset);
        const header = if (version == 2) Reader.int(u32, data, &offset) else 0;
        var records: Array = .init(self.arena);
        for (0..count) |_| {
            var record: ObjectMap = .empty;
            try self.put(&record, "expressID", self.idString(Reader.int(u64, data, &offset)));
            const code = Reader.int(u32, data, &offset);
            const geometry = Reader.int(u32, data, &offset);
            try self.put(&record, "kind", .{ .string = ([_][]const u8{ "modified", "added", "removed" })[@min(code, 2)] });
            try self.put(&record, "before", self.diffText(data, &offset));
            try self.put(&record, "after", self.diffText(data, &offset));
            try self.put(&record, "geometryChanged", .{ .bool = geometry != 0 });
            var changed: Array = .init(self.arena);
            for (0..Reader.int(u32, data, &offset)) |_| {
                var attribute: ObjectMap = .empty;
                try self.put(&attribute, "attribute", .{ .integer = Reader.int(u32, data, &offset) });
                try self.put(&attribute, "before", self.diffText(data, &offset));
                try self.put(&attribute, "after", self.diffText(data, &offset));
                try changed.append(.{ .object = attribute });
            }
            try self.put(&record, "attributes", .{ .array = changed });
            try records.append(.{ .object = record });
        }
        std.mem.sort(Json, records.items, {}, struct {
            fn less(_: void, l: Json, r: Json) bool {
                const a = std.fmt.parseInt(u64, l.object.get("expressID").?.string, 10) catch 0;
                const b = std.fmt.parseInt(u64, r.object.get("expressID").?.string, 10) catch 0;
                return a < b;
            }
        }.less);
        var map: ObjectMap = .empty;
        try self.put(&map, "baseline", .{ .string = baseline });
        try self.put(&map, "revision", self.idString(revision));
        try self.put(&map, "baselineRevision", self.idString(baseline_revision));
        try self.put(&map, "records", .{ .array = records });
        if (header == 1) try self.put(&map, "headerChanged", .{ .bool = true });
        return .{ .object = map };
    }

    fn diffText(self: *Runner, data: []const u8, offset: *usize) Json {
        const length = std.mem.readInt(u32, data[offset.*..][0..4], .little);
        offset.* += 4;
        if (length == std.math.maxInt(u32)) return .null;
        const text_value = data[offset.*..][0..length];
        offset.* += length;
        return .{ .string = self.arena.dupe(u8, text_value) catch "" };
    }

    // ------------------------------------------------ saving

    pub const Publish = struct {
        path: []const u8,
        no_replace: bool = false,
        expected_identity: ?*ne.path.PathIdentity = null,
        expected_digest: ?*const [32]u8 = null,
        alias: ?[]const u8 = null,
    };

    fn savePath(self: *Runner, op: Json) !Json {
        var o = try self.callOptions(op);
        if (try self.flag(get(op, "noReplace"), "noReplace")) o.flags |= 2;
        const target_path = try self.text(try self.need(op, "path"), "path");
        const alias = if (get(op, "as")) |a| try self.text(a, "as") else null;
        return self.publishPath(.{ .path = target_path, .alias = alias }, &o);
    }

    /// Coordinated path publication; returns the outcome JSON or refuses.
    pub fn publishPath(self: *Runner, request: Publish, o: *abi.Options) !Json {
        var outcome: ?*ne.path.Outcome = null;
        var installed: ?*ne.path.Receipt = null;
        var err: ?*NativeError = null;
        if (request.no_replace) o.flags |= 2;
        const status = abi.slopifc_native_edit_save_publish_path_ex(self.owner, request.path.ptr, request.path.len, o, request.expected_identity, request.expected_digest, 0, &outcome, &installed, &err);
        if (installed) |r| {
            if (request.alias) |alias| {
                if (self.receipts.fetchRemove(alias)) |old| switch (old.value) {
                    .path => |p| abi.slopifc_native_edit_release_path_receipt(p),
                    .save => |s| abi.slopifc_native_edit_release_save(s),
                };
                try self.receipts.put(self.arena, alias, .{ .path = r });
            } else abi.slopifc_native_edit_release_path_receipt(r);
        }
        return self.publication(status, err, outcome, false);
    }

    fn publication(self: *Runner, status: Status, err: ?*NativeError, outcome: ?*ne.path.Outcome, observe: bool) !Json {
        const json = if (outcome) |handle| blk: {
            defer abi.slopifc_native_edit_path_outcome_release(handle);
            var view: ne.path.View = .{};
            _ = abi.slopifc_native_edit_path_outcome_view(handle, &view, @sizeOf(ne.path.View));
            break :blk try self.outcomeJson(view);
        } else null;
        if (status == .ok or (observe and json != null and (status == .superseded or status == .destination_unverified))) {
            if (err) |handle| abi.slopifc_native_edit_error_release(handle);
            return json orelse .null;
        }
        self.failure = try errorJson(self, status, err);
        if (json) |value| try self.failure.?.object.put(self.arena, "publication", value);
        return error.EditRefused;
    }

    fn outcomeJson(self: *Runner, view: ne.path.View) !Json {
        var map: ObjectMap = .empty;
        try self.put(&map, "publication", .{ .string = switch (@backingInt(view.publication)) {
            1 => "installed",
            2 => "installed_not_acknowledged",
            3 => "superseded",
            4 => "current",
            5 => "unverified",
            else => "unknown",
        } });
        if (view.cause != 0) try self.put(&map, "cause", .{ .string = codeName(@fromBackingInt(@intCast(view.cause))) });
        if (view.identity_strength != 0) try self.put(&map, "identityStrength", .{ .string = if (view.identity_strength == 1) "file_id" else "path_and_digest" });
        try self.put(&map, "revision", self.idString(view.revision));
        try self.put(&map, "generation", self.idString(view.generation));
        try self.put(&map, "byteCount", self.idString(view.byte_count));
        const hex = std.fmt.bytesToHex(view.sha256, .lower);
        try self.put(&map, "sha256", .{ .string = try self.arena.dupe(u8, &hex) });
        try self.put(&map, "resolvedPath", .{ .string = try self.arena.dupe(u8, view.resolved_path.slice() catch "") });
        return .{ .object = map };
    }

    fn saveBuffered(self: *Runner, op: Json) !Json {
        var o = try self.callOptions(op);
        var result: ?*Result = null;
        var save: ?*session.Save = null;
        var err: ?*NativeError = null;
        try self.check(abi.slopifc_native_edit_save_buffered(self.owner, &o, &result, &save, &err), err, result);
        defer abi.slopifc_native_edit_result_release(result.?);
        const data = bytesOf(result.?);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
        if (try self.flag(get(op, "markSaved"), "markSaved")) {
            const status = abi.slopifc_native_edit_mark_saved(self.owner, save, null, &err);
            if (status != .ok) {
                abi.slopifc_native_edit_release_save(save);
                return self.refuse(status, err);
            }
        }
        if (get(op, "as")) |alias| {
            try self.receipts.put(self.arena, try self.text(alias, "as"), .{ .save = save.? });
        } else abi.slopifc_native_edit_release_save(save);
        var map: ObjectMap = .empty;
        try self.put(&map, "length", .{ .integer = @intCast(data.len) });
        const hex = std.fmt.bytesToHex(digest, .lower);
        try self.put(&map, "sha256", .{ .string = try self.arena.dupe(u8, &hex) });
        return .{ .object = map };
    }
};

/// The current UTC time as an extended ISO 8601 FILE_NAME stamp (the TS default).
fn utcNow(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    const seconds = std.Io.Clock.real.now(io).toSeconds();
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(seconds, 0)) };
    const day = epoch.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const time = epoch.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        day.year, month.month.numeric(), month.day_index + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    });
}

/// Strict decimal parsing: ASCII digits only (and a leading `-` for signed
/// types). `std.fmt.parseInt` also accepts `+` and `_` separators, which the
/// spec grammar refuses as implicit ambiguities (as the Python binding does).
fn parseDecimal(comptime T: type, s: []const u8) !T {
    const digits = if (@typeInfo(T).int.signedness == .signed and s.len != 0 and s[0] == '-') s[1..] else s;
    if (digits.len == 0) return error.InvalidCharacter;
    for (digits) |c| if (!std.ascii.isDigit(c)) return error.InvalidCharacter;
    return std.fmt.parseInt(T, s, 10);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn schemaNumber(runner: *Runner, name: []const u8) !u32 {
    const upper = try std.ascii.allocUpperString(runner.arena, name);
    if (eql(upper, "IFC4") or eql(upper, "IFC4ADD2") or eql(upper, "IFC4ADD2TC1")) return 0;
    if (eql(upper, "IFC2X3") or eql(upper, "IFC2X3TC1")) return 1;
    if (eql(upper, "IFC4X3_ADD2")) return 2;
    return runner.invalid("unknown schema \"{s}\"", .{name});
}

/// The structured TS-shaped error: `code` plus the detail fields that apply.
fn errorJson(runner: *Runner, status: Status, handle: ?*NativeError) !Json {
    const s = runner.arena;
    var map: ObjectMap = .empty;
    try map.put(s, "code", .{ .string = codeName(status) });
    const err = handle orelse {
        if (abi.slopifc_native_edit_last_error()) |reason| try map.put(s, "reason", .{ .string = try s.dupe(u8, std.mem.span(reason)) });
        return .{ .object = map };
    };
    defer abi.slopifc_native_edit_error_release(err);
    var view: abi.ErrorView = undefined;
    if (abi.slopifc_native_edit_error_view(err, &view, @sizeOf(abi.ErrorView)) != .ok) return .{ .object = map };
    if (view.reason.slice() catch null) |reason| if (reason.len != 0) try map.put(s, "reason", .{ .string = try s.dupe(u8, reason) });
    inline for (.{
        .{ "request_index", "requestIndex" },                        .{ "product_index", "productIndex" },
        .{ "required_random_bytes", "requiredRandomBytes" },         .{ "attribute_index", "attributeIndex" },
        .{ "requested_attribute_index", "requestedAttributeIndex" }, .{ "record_arity", "recordArity" },
        .{ "schema_arity", "schemaArity" },                          .{ "ring_index", "ringIndex" },
        .{ "table_row", "tableRow" },
    }) |entry| if (@field(view, entry[0]) != absent) try map.put(s, entry[1], .{ .integer = @intCast(@field(view, entry[0])) });
    inline for (.{ .{ "expected_revision", "expectedRevision" }, .{ "current_revision", "currentRevision" } }) |entry|
        if (@field(view, entry[0]) != absent) try map.put(s, entry[1], runner.idString(@field(view, entry[0])));
    inline for (.{ .{ "entity_id", "entityId" }, .{ "property_id", "propertyId" }, .{ "property_set_id", "propertySetId" } }) |entry|
        if (@field(view, entry[0]) != 0) try map.put(s, entry[1], runner.idString(@field(view, entry[0])));
    if (view.referenced_id != 0 and view.referenced_id != absent) try map.put(s, "referencedId", runner.idString(view.referenced_id));
    inline for (.{
        .{ "entity_type", "entityType" },       .{ "expected_type", "expectedType" },
        .{ "attribute_name", "attributeName" }, .{ "requested_attribute_name", "requestedAttributeName" },
        .{ "expected_kind", "expectedKind" },   .{ "received_kind", "receivedKind" },
        .{ "property_name", "propertyName" },   .{ "set_name", "setName" },
        .{ "column", "column" },
    }) |entry| {
        const value = @field(view, entry[0]).slice() catch "";
        if (value.len != 0) try map.put(s, entry[1], .{ .string = try s.dupe(u8, value) });
    }
    var command_index: u64 = absent;
    if (commands.slopifc_native_edit_error_command_index(err, &command_index) == .ok and command_index != absent)
        try map.put(s, "commandIndex", .{ .integer = @intCast(command_index) });
    var referrers: helpers.ReferrerView = .{};
    if (helpers.slopifc_native_edit_error_referrers(err, &referrers, @sizeOf(helpers.ReferrerView)) == .ok and referrers.total != 0) {
        try map.put(s, "referrerCount", .{ .integer = @intCast(referrers.total) });
        var array: Array = .init(s);
        if (referrers.referrers) |items| for (items[0..referrers.count]) |item| {
            var entry: ObjectMap = .empty;
            try entry.put(s, "entityId", runner.idString(item.entity));
            try entry.put(s, "entityType", .{ .string = try s.dupe(u8, item.entity_type.slice() catch "") });
            try entry.put(s, "referencedId", runner.idString(item.target));
            if (item.attribute_index != std.math.maxInt(u32)) try entry.put(s, "attributeIndex", .{ .integer = item.attribute_index });
            try array.append(.{ .object = entry });
        };
        try map.put(s, "referrers", .{ .array = array });
    }
    return .{ .object = map };
}

// ---------------------------------------------------------------- specs

/// Parses a JSON v1 spec (`{"version": 1, "operations": [...]}`).
pub fn parseJsonSpec(runner: *Runner, data: []const u8) ![]const Json {
    const root = std.json.parseFromSliceLeaky(Json, runner.arena, data, .{ .parse_numbers = true }) catch |err|
        return runner.invalid("spec is not valid JSON: {s}", .{@errorName(err)});
    if (root != .object) return runner.invalid("spec must be a JSON object with \"operations\"", .{});
    if (Runner.get(root, "version")) |version| {
        if (version != .integer or version.integer != 1) return runner.invalid("unsupported spec version", .{});
    }
    var keys = root.object.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!eql(key, "version") and !eql(key, "operations")) return runner.invalid("unexpected spec field \"{s}\"", .{key});
    }
    const operations = try runner.need(root, "operations");
    if (operations != .array) return runner.invalid("operations must be an array", .{});
    return operations.array.items;
}

fn csvFields(arena: std.mem.Allocator, line: []const u8) ![]const []const u8 {
    var fields: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (true) {
        if (i < line.len and line[i] == '"') {
            var value: std.ArrayList(u8) = .empty;
            i += 1;
            while (true) {
                if (i >= line.len) return error.UnterminatedQuote;
                if (line[i] == '"') {
                    if (i + 1 < line.len and line[i + 1] == '"') {
                        try value.append(arena, '"');
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                try value.append(arena, line[i]);
                i += 1;
            }
            try fields.append(arena, value.items);
            if (i < line.len and line[i] != ',') return error.UnexpectedQuote;
        } else {
            const end = std.mem.indexOfScalarPos(u8, line, i, ',') orelse line.len;
            const field = line[i..end];
            if (std.mem.indexOfScalar(u8, field, '"') != null) return error.UnexpectedQuote;
            try fields.append(arena, field);
            i = end;
        }
        if (i >= line.len) break;
        i += 1; // the comma
        if (i == line.len) {
            try fields.append(arena, "");
            break;
        }
    }
    return fields.items;
}

/// Parses a CSV v1 spec into the equivalent JSON operations. Consecutive
/// delete rows form one delete; other rows map one to one.
pub fn parseCsvSpec(runner: *Runner, data: []const u8) ![]const Json {
    const a = runner.arena;
    var lines = std.mem.splitScalar(u8, data, '\n');
    const header_line = std.mem.trimEnd(u8, lines.next() orelse "", "\r");
    const header = if (std.mem.startsWith(u8, header_line, "\xef\xbb\xbf")) header_line[3..] else header_line;
    if (!eql(header, csv_header)) return runner.invalid("CSV header must be {s}", .{csv_header});
    var operations: std.ArrayList(Json) = .empty;
    var row_number: usize = 1;
    while (lines.next()) |raw| {
        row_number += 1;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        const f = csvFields(a, line) catch return runner.invalid("CSV row {d}: malformed quoting", .{row_number});
        if (f.len != 9) return runner.invalid("CSV row {d}: expected 9 columns, got {d}", .{ row_number, f.len });
        const op = f[0];
        const id = f[1];
        if (!eql(op, "delete") and !eql(op, "set_attribute") and !eql(op, "set_property"))
            return runner.invalid("CSV row {d}: op must be set_attribute, set_property or delete; use a JSON spec for other operations", .{row_number});
        if (id.len == 0) return runner.invalid("CSV row {d}: expressID is required", .{row_number});
        _ = parseDecimal(u64, id) catch return runner.invalid("CSV row {d}: expressID must be a decimal ID", .{row_number});
        var map: ObjectMap = .empty;
        if (eql(op, "delete")) {
            for (f[2..]) |extra| if (extra.len != 0) return runner.invalid("CSV row {d}: delete takes only expressID", .{row_number});
            if (operations.items.len != 0) {
                const last = &operations.items[operations.items.len - 1];
                if (eql(last.object.get("op").?.string, "delete")) {
                    try last.object.getPtr("ids").?.array.append(.{ .string = id });
                    continue;
                }
            }
            var ids: Array = .init(a);
            try ids.append(.{ .string = id });
            try map.put(a, "op", .{ .string = "delete" });
            try map.put(a, "ids", .{ .array = ids });
        } else if (eql(op, "set_attribute")) {
            if (f[2].len == 0) return runner.invalid("CSV row {d}: set_attribute needs attribute", .{row_number});
            if (f[3].len != 0 or f[4].len != 0 or f[7].len != 0 or f[8].len != 0) return runner.invalid("CSV row {d}: set_attribute takes no pset, property, value_type or scope", .{row_number});
            try map.put(a, "op", .{ .string = "set_attribute" });
            try map.put(a, "target", .{ .string = id });
            try map.put(a, "name", .{ .string = f[2] });
            try map.put(a, "value", try csvValue(runner, row_number, f[5], f[6]));
        } else if (eql(op, "set_property")) {
            if (f[3].len == 0 or f[4].len == 0) return runner.invalid("CSV row {d}: set_property needs pset and property", .{row_number});
            if (f[2].len != 0) return runner.invalid("CSV row {d}: set_property takes no attribute", .{row_number});
            try map.put(a, "op", .{ .string = "set_property" });
            try map.put(a, "target", .{ .string = id });
            try map.put(a, "set", .{ .string = f[3] });
            try map.put(a, "property", .{ .string = f[4] });
            try map.put(a, "value", try csvValue(runner, row_number, f[5], f[6]));
            var options: ObjectMap = .empty;
            if (f[8].len != 0) {
                if (!eql(f[8], "only-this") and !eql(f[8], "shared")) return runner.invalid("CSV row {d}: scope must be only-this or shared", .{row_number});
                try options.put(a, "scope", .{ .string = f[8] });
            }
            if (f[7].len != 0) {
                // An explicit wrapper is an intentional conversion.
                try options.put(a, "convert", .{ .bool = true });
                try options.put(a, "valueType", .{ .string = f[7] });
            }
            try map.put(a, "options", .{ .object = options });
        } else return runner.invalid("CSV row {d}: op must be set_attribute, set_property or delete; use a JSON spec for other operations", .{row_number});
        try operations.append(a, .{ .object = map });
    }
    return operations.items;
}

fn csvValue(runner: *Runner, row: usize, kind: []const u8, value: []const u8) !Json {
    const a = runner.arena;
    var map: ObjectMap = .empty;
    if (kind.len == 0) return runner.invalid("CSV row {d}: value_kind is required", .{row});
    try map.put(a, "kind", .{ .string = kind });
    if (eql(kind, "omitted") or eql(kind, "derived")) {
        if (value.len != 0) return runner.invalid("CSV row {d}: {s} takes no value", .{ row, kind });
    } else if (eql(kind, "string") or eql(kind, "enumeration")) {
        try map.put(a, "value", .{ .string = value });
    } else if (eql(kind, "integer")) {
        _ = parseDecimal(i64, value) catch return runner.invalid("CSV row {d}: integer value must be a signed 64-bit decimal", .{row});
        try map.put(a, "value", .{ .string = value });
    } else if (eql(kind, "real32") or eql(kind, "real64")) {
        const real = std.fmt.parseFloat(f64, value) catch return runner.invalid("CSV row {d}: {s} value must be a number", .{ row, kind });
        if (!std.math.isFinite(real)) return runner.invalid("CSV row {d}: reals must be finite", .{row});
        try map.put(a, "value", .{ .float = real });
    } else if (eql(kind, "boolean") or eql(kind, "logical")) {
        if (eql(value, "true")) try map.put(a, "value", .{ .bool = true }) else if (eql(value, "false")) try map.put(a, "value", .{ .bool = false }) else if (eql(kind, "logical") and eql(value, "unknown")) try map.put(a, "value", .{ .string = "unknown" }) else return runner.invalid("CSV row {d}: {s} value must be true or false", .{ row, kind });
    } else if (eql(kind, "ref")) {
        _ = parseDecimal(u64, value) catch return runner.invalid("CSV row {d}: ref value must be a decimal ID", .{row});
        _ = map.orderedRemove("kind");
        try map.put(a, "kind", .{ .string = "ref" });
        try map.put(a, "expressID", .{ .string = value });
    } else return runner.invalid("CSV row {d}: value_kind \"{s}\" is not a scalar EditValue kind", .{ row, kind });
    return .{ .object = map };
}

// ---------------------------------------------------------------- commands

const Arguments = struct {
    input: ?[]const u8 = null,
    spec: ?[]const u8 = null,
    output: ?[]const u8 = null,
    schema: ?[]const u8 = null,
    timestamp: ?[]const u8 = null,
    format: ?[]const u8 = null,
    in_place: bool = false,
    no_replace: bool = false,
    dry_run: bool = false,
    keep_going: bool = false,
};

fn parseArguments(ctx: Context, iter: *ArgIterator, command: []const u8, comptime positional: bool) !Arguments {
    var out: Arguments = .{};
    var options = true;
    while (iter.next()) |arg| {
        if (options and eql(arg, "--")) {
            options = false;
        } else if (options and (eql(arg, "--spec") or eql(arg, "--output") or eql(arg, "--schema") or eql(arg, "--timestamp") or eql(arg, "--format"))) {
            const value = iter.next() orelse {
                try ctx.err.print("{s}: {s} needs a value\n", .{ command, arg });
                return error.MissingArg;
            };
            if (eql(arg, "--spec")) out.spec = value else if (eql(arg, "--output")) out.output = value else if (eql(arg, "--schema")) out.schema = value else if (eql(arg, "--timestamp")) out.timestamp = value else out.format = value;
        } else if (options and eql(arg, "--in-place")) {
            out.in_place = true;
        } else if (options and eql(arg, "--no-replace")) {
            out.no_replace = true;
        } else if (options and eql(arg, "--dry-run")) {
            out.dry_run = true;
        } else if (options and eql(arg, "--keep-going")) {
            out.keep_going = true;
        } else if (options and arg.len > 1 and arg[0] == '-') {
            try ctx.err.print("{s}: unexpected argument '{s}'\n", .{ command, arg });
            return error.UnexpectedArg;
        } else if (positional and out.input == null) {
            out.input = arg;
        } else {
            try ctx.err.print("{s}: unexpected argument '{s}'\n", .{ command, arg });
            return error.UnexpectedArg;
        }
    }
    return out;
}

fn readSpec(ctx: Context, runner: *Runner, path: []const u8, format: ?[]const u8) ![]const Json {
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, runner.arena, .limited(1 << 30)) catch |err| {
        try ctx.err.print("cannot read spec {s}: {s}\n", .{ path, @errorName(err) });
        return err;
    };
    const csv = if (format) |f| eql(f, "csv") else std.ascii.endsWithIgnoreCase(path, ".csv");
    if (format) |f| if (!eql(f, "csv") and !eql(f, "json")) return runner.invalid("--format must be json or csv", .{});
    return if (csv) parseCsvSpec(runner, data) else parseJsonSpec(runner, data);
}

fn writeJson(ctx: Context, value: Json) !void {
    try std.json.Stringify.value(value, .{}, ctx.out);
    try ctx.out.writeByte('\n');
}

fn report(ctx: Context, runner: *Runner, err: anyerror, index: ?usize) !void {
    if (err == error.InvalidSpec) {
        if (index) |i| try ctx.err.print("invalid spec: operation {d}: {s}\n", .{ i, runner.spec_message orelse "invalid" }) else try ctx.err.print("invalid spec: {s}\n", .{runner.spec_message orelse "invalid"});
        return;
    }
    if (err == error.EditRefused) {
        var map: ObjectMap = .empty;
        if (index) |i| try map.put(runner.arena, "operation", .{ .integer = @intCast(i) });
        try map.put(runner.arena, "error", runner.failure orelse .null);
        try std.json.Stringify.value(Json{ .object = map }, .{}, ctx.err);
        try ctx.err.writeByte('\n');
    }
}

/// Exit-status error for a refused publication, by its outcome.
fn publicationError(runner: *Runner) anyerror {
    const failure = runner.failure orelse return error.EditRefused;
    const code = failure.object.get("code").?.string;
    if (eql(code, "installed_not_acknowledged") or eql(code, "destination_unverified")) {
        if (failure.object.get("publication") != null) return error.InstalledNotAcknowledged;
    }
    if (eql(code, "superseded")) return error.Superseded;
    return error.NotInstalled;
}

fn openOwner(ctx: Context, runner: *Runner, path: []const u8) !*Owner {
    var owner: ?*Owner = null;
    var err: ?*NativeError = null;
    const status = abi.slopifc_native_edit_open_path(path.ptr, path.len, null, &owner, &err);
    if (status != .ok) {
        runner.recordFailure(status, err);
        try report(ctx, runner, error.EditRefused, null);
        return if (status == .io_error) error.IoError else error.ParseFailed;
    }
    return owner.?;
}

fn sameEntry(a: *ne.path.PathIdentity, b: *ne.path.PathIdentity) bool {
    var x: ne.path.IdentityView = undefined;
    var y: ne.path.IdentityView = undefined;
    if (abi.slopifc_native_edit_path_identity_view(a, &x, @sizeOf(ne.path.IdentityView)) != .ok) return false;
    if (abi.slopifc_native_edit_path_identity_view(b, &y, @sizeOf(ne.path.IdentityView)) != .ok) return false;
    // An existing output that is the input file itself (a hard link, or any
    // other name for it) is an alias whatever its directory entry.
    const no_id: @TypeOf(x.file_identity) = .{};
    if (x.exists != 0 and y.exists != 0 and !x.file_identity.eql(no_id) and x.file_identity.eql(y.file_identity)) return true;
    // Otherwise compare directory entries as the publisher does
    // (`Destination.sameKey`): the case-folded leaf, then the parent's file
    // identity when it has one, else its canonical path (weak identity).
    const xl = x.canonical_leaf.slice() catch return false;
    const yl = y.canonical_leaf.slice() catch return false;
    if (!eql(xl, yl)) return false;
    if (x.identity_strength == 1) return y.identity_strength == 1 and x.parent_identity.eql(y.parent_identity);
    if (y.identity_strength == 1) return false;
    const xp = x.canonical_parent.slice() catch return false;
    const yp = y.canonical_parent.slice() catch return false;
    return eql(xp, yp);
}

fn identity(path: []const u8) ?*ne.path.PathIdentity {
    var out: ?*ne.path.PathIdentity = null;
    if (abi.slopifc_native_edit_path_identity(path.ptr, path.len, &out, null) != .ok) return null;
    return out;
}

/// Runs a single-batch spec: consecutive property and named operations share
/// one staged transaction; the output is written once after every operation
/// succeeded, so a failure installs nothing.
fn runBatch(ctx: Context, runner: *Runner, operations: []const Json) !Json {
    var results: Array = .init(runner.arena);
    var start: usize = 0;
    while (start < operations.len) {
        const op = operations[start];
        const name = if (Runner.get(op, "op")) |n| if (n == .string) n.string else "" else "";
        if (Runner.stageable(name)) {
            var end = start + 1;
            while (end < operations.len) : (end += 1) {
                const next = if (Runner.get(operations[end], "op")) |n| if (n == .string) n.string else "" else "";
                if (!Runner.stageable(next)) break;
            }
            const value = runner.applyStaged(operations[start..end]) catch |err| {
                const index = if (runner.failure) |f| if (f.object.get("commandIndex")) |c| start + @as(usize, @intCast(c.integer)) else start else start;
                try report(ctx, runner, err, index);
                return err;
            };
            try results.append(value);
            start = end;
        } else {
            const value = runner.run(op) catch |err| {
                try report(ctx, runner, err, start);
                return err;
            };
            try results.append(value);
            start += 1;
        }
    }
    return .{ .array = results };
}

fn finishBatch(ctx: Context, runner: *Runner, args: Arguments, operations: usize, results: Json, publish: ?Runner.Publish) !void {
    var summary: ObjectMap = .empty;
    const a = runner.arena;
    var revision: u64 = 0;
    _ = abi.slopifc_native_edit_get_revision(runner.owner, &revision, null);
    try summary.put(a, "revision", runner.idString(revision));
    try summary.put(a, "operations", .{ .integer = @intCast(operations) });
    try summary.put(a, "results", results);
    if (args.dry_run) {
        var result: ?*Result = null;
        if (abi.slopifc_native_edit_diff(runner.owner, 0, &result, null) == .ok) {
            defer abi.slopifc_native_edit_result_release(result.?);
            const diff = try runner.diffJson(Runner.bytesOf(result.?), "original");
            var counts: ObjectMap = .empty;
            var added: i64 = 0;
            var modified: i64 = 0;
            var removed: i64 = 0;
            for (diff.object.get("records").?.array.items) |record| {
                const kind = record.object.get("kind").?.string;
                if (eql(kind, "added")) added += 1 else if (eql(kind, "removed")) removed += 1 else modified += 1;
            }
            try counts.put(a, "added", .{ .integer = added });
            try counts.put(a, "modified", .{ .integer = modified });
            try counts.put(a, "removed", .{ .integer = removed });
            try summary.put(a, "dryRun", .{ .bool = true });
            try summary.put(a, "diff", .{ .object = counts });
        }
        return writeJson(ctx, .{ .object = summary });
    }
    var options: abi.Options = .{ .flags = abi.expected_flag, .expected_revision = revision };
    const value = runner.publishPath(publish.?, &options) catch |err| {
        if (err != error.EditRefused) return err;
        try report(ctx, runner, err, null);
        return publicationError(runner);
    };
    try summary.put(a, "publication", value);
    return writeJson(ctx, .{ .object = summary });
}

fn protectSpec(ctx: Context, args: Arguments) !void {
    if (args.dry_run) return;
    const destination = if (args.in_place) args.input.? else args.output.?;
    if (try context.samePath(ctx, args.spec.?, destination)) {
        try ctx.err.writeAll("output must not overwrite the --spec file\n");
        return error.InvalidOptions;
    }
}

pub fn runEdit(ctx: Context, iter: *ArgIterator) !void {
    const usage = "usage: zigcconvert edit <input.ifc> --spec <edits.json|edits.csv> (--output <out.ifc> | --in-place | --dry-run) [--no-replace] [--format json|csv]\n";
    const args = try parseArguments(ctx, iter, "edit", true);
    if (args.input == null or args.spec == null or (!args.dry_run and args.output == null and !args.in_place) or (args.in_place and args.output != null)) {
        try ctx.err.writeAll(usage);
        return error.MissingArg;
    }
    try protectSpec(ctx, args);
    var arena_state: std.heap.ArenaAllocator = .init(ctx.allocator);
    defer arena_state.deinit();
    var runner: Runner = .{ .arena = arena_state.allocator(), .owner = undefined };
    const operations = readSpec(ctx, &runner, args.spec.?, args.format) catch |err| {
        try report(ctx, &runner, err, null);
        return if (err == error.InvalidSpec) error.InvalidOptions else err;
    };
    // Bind the input's identity before opening it, for in-place publication.
    const input_identity = identity(args.input.?);
    defer if (input_identity) |i| abi.slopifc_native_edit_path_identity_release(i);
    const output = if (args.in_place) args.input.? else args.output;
    if (output) |path| if (!args.in_place) {
        if (identity(path)) |out_identity| {
            defer abi.slopifc_native_edit_path_identity_release(out_identity);
            if (input_identity != null and sameEntry(input_identity.?, out_identity)) {
                try ctx.err.writeAll("edit: --output resolves to the input file; pass --in-place to replace it\n");
                return error.InvalidOptions;
            }
        }
    };
    runner.owner = try openOwner(ctx, &runner, args.input.?);
    defer {
        runner.deinit();
        abi.slopifc_native_edit_close(runner.owner);
        abi.slopifc_native_edit_release(runner.owner);
    }
    var digest: [32]u8 = undefined;
    if (args.in_place) {
        var result: ?*Result = null;
        if (abi.slopifc_native_edit_get_source_digest(runner.owner, &result, null) != .ok) return error.IoError;
        @memcpy(&digest, Runner.bytesOf(result.?)[0..32]);
        abi.slopifc_native_edit_result_release(result.?);
    }
    const results = runBatch(ctx, &runner, operations) catch |err| return if (err == error.InvalidSpec) error.InvalidOptions else err;
    try finishBatch(ctx, &runner, args, operations.len, results, if (output) |path| .{
        .path = path,
        .no_replace = args.no_replace,
        .expected_identity = if (args.in_place) input_identity else null,
        .expected_digest = if (args.in_place) &digest else null,
    } else null);
}

pub fn runCreate(ctx: Context, iter: *ArgIterator) !void {
    const usage = "usage: zigcconvert create --schema <IFC4|IFC2X3|IFC4X3_ADD2> --spec <author.json> (--output <new.ifc> | --dry-run) [--timestamp <ISO 8601>] [--no-replace]\n";
    const args = try parseArguments(ctx, iter, "create", false);
    if (args.schema == null or args.spec == null or (!args.dry_run and args.output == null) or args.in_place) {
        try ctx.err.writeAll(usage);
        return error.MissingArg;
    }
    try protectSpec(ctx, args);
    var arena_state: std.heap.ArenaAllocator = .init(ctx.allocator);
    defer arena_state.deinit();
    var runner: Runner = .{ .arena = arena_state.allocator(), .owner = undefined };
    runner.schema = schemaNumber(&runner, args.schema.?) catch {
        try ctx.err.print("create: unknown schema {s}\n", .{args.schema.?});
        return error.UnknownSchema;
    };
    const operations = readSpec(ctx, &runner, args.spec.?, args.format) catch |err| {
        try report(ctx, &runner, err, null);
        return if (err == error.InvalidSpec) error.InvalidOptions else err;
    };
    const stamp = args.timestamp orelse try utcNow(runner.arena, ctx.io);
    var owner: ?*Owner = null;
    var err: ?*NativeError = null;
    const status = create_abi.slopifc_native_edit_create(runner.schema, stamp.ptr, stamp.len, null, &owner, &err);
    if (status != .ok) {
        runner.recordFailure(status, err);
        try report(ctx, &runner, error.EditRefused, null);
        return error.EditRefused;
    }
    runner.owner = owner.?;
    defer {
        runner.deinit();
        abi.slopifc_native_edit_close(runner.owner);
        abi.slopifc_native_edit_release(runner.owner);
    }
    const results = runBatch(ctx, &runner, operations) catch |e| return if (e == error.InvalidSpec) error.InvalidOptions else e;
    try finishBatch(ctx, &runner, args, operations.len, results, if (args.output) |path| .{ .path = path, .no_replace = args.no_replace } else null);
}

/// `session <input.ifc> --spec <history.json>` (or `--schema` for a new
/// model): one JSON line per operation, in source order, each
/// `{"op", "ok" | "error", "revision"}`. Receipt aliases (`as`) are scoped to
/// the invocation. Not a transaction: each step takes effect when it runs, and
/// a `save` installs immediately. Stops at the first failure unless
/// --keep-going; the exit status is the first failure's, and a stderr summary
/// lists the outputs `save` steps installed. Reads JSON or CSV specs.
pub fn runSession(ctx: Context, iter: *ArgIterator) !void {
    const usage = "usage: zigcconvert session (<input.ifc> | --schema <IFC4|IFC2X3|IFC4X3_ADD2>) --spec <history.json|edits.csv> [--format json|csv] [--keep-going] [--timestamp <ISO 8601>]\n";
    const args = try parseArguments(ctx, iter, "session", true);
    if (args.spec == null or (args.input == null) == (args.schema == null) or args.output != null or args.in_place or args.dry_run or args.no_replace) {
        try ctx.err.writeAll(usage);
        return error.MissingArg;
    }
    var arena_state: std.heap.ArenaAllocator = .init(ctx.allocator);
    defer arena_state.deinit();
    var runner: Runner = .{ .arena = arena_state.allocator(), .owner = undefined };
    const operations = readSpec(ctx, &runner, args.spec.?, args.format) catch |err| {
        try report(ctx, &runner, err, null);
        return if (err == error.InvalidSpec) error.InvalidOptions else err;
    };
    if (args.input) |input| {
        runner.owner = try openOwner(ctx, &runner, input);
        // Enumeration lookups default to the opened schema.
        var result: ?*Result = null;
        if (abi.slopifc_native_edit_get_schema(runner.owner, &result, null) == .ok) {
            defer abi.slopifc_native_edit_result_release(result.?);
            runner.schema = schemaNumber(&runner, Runner.bytesOf(result.?)) catch 0;
        }
    } else {
        runner.schema = schemaNumber(&runner, args.schema.?) catch {
            try ctx.err.print("session: unknown schema {s}\n", .{args.schema.?});
            return error.UnknownSchema;
        };
        const stamp = args.timestamp orelse try utcNow(runner.arena, ctx.io);
        var owner: ?*Owner = null;
        var err: ?*NativeError = null;
        const status = create_abi.slopifc_native_edit_create(runner.schema, stamp.ptr, stamp.len, null, &owner, &err);
        if (status != .ok) {
            runner.recordFailure(status, err);
            try report(ctx, &runner, error.EditRefused, null);
            return error.EditRefused;
        }
        runner.owner = owner.?;
    }
    defer {
        runner.deinit();
        abi.slopifc_native_edit_close(runner.owner);
        abi.slopifc_native_edit_release(runner.owner);
    }
    var failed: ?anyerror = null;
    var failed_index: usize = 0;
    var failure: Json = .null;
    // Outputs installed by `save` steps, for the failure summary.
    var installed: Array = .init(runner.arena);
    for (operations, 0..) |op, index| {
        var line: ObjectMap = .empty;
        const a = runner.arena;
        try line.put(a, "index", .{ .integer = @intCast(index) });
        if (Runner.get(op, "op")) |name| try line.put(a, "op", name);
        runner.failure = null;
        const name = if (Runner.get(op, "op")) |n| if (n == .string) n.string else "" else "";
        if (runner.run(op)) |value| {
            try line.put(a, "ok", value);
            if (eql(name, "save")) try noteInstalled(&runner, &installed, index, failed != null, value);
        } else |err| switch (err) {
            error.EditRefused => {
                try line.put(a, "error", runner.failure orelse .null);
                const publishing = eql(name, "save") or eql(name, "mark_path_saved");
                const status = if (publishing) publicationError(&runner) else error.EditRefused;
                // A save refused after installation still left its output.
                if (eql(name, "save") and status == error.InstalledNotAcknowledged)
                    try noteInstalled(&runner, &installed, index, failed != null, runner.failure.?.object.get("publication").?);
                if (failed == null) {
                    failed = status;
                    failed_index = index;
                    failure = runner.failure orelse .null;
                }
            },
            // A malformed step or an operational error stops the session even
            // with --keep-going. The summary is still written, and an
            // earlier refusal keeps its status.
            error.InvalidSpec => {
                try report(ctx, &runner, err, index);
                if (failed == null) {
                    failed = error.InvalidOptions;
                    failed_index = index;
                    var map: ObjectMap = .empty;
                    try map.put(a, "code", .{ .string = "invalid_spec" });
                    try map.put(a, "reason", .{ .string = runner.spec_message orelse "invalid" });
                    failure = .{ .object = map };
                }
                break;
            },
            else => {
                if (failed == null) {
                    failed = err;
                    failed_index = index;
                    var map: ObjectMap = .empty;
                    try map.put(a, "code", .{ .string = "operational_error" });
                    try map.put(a, "reason", .{ .string = @errorName(err) });
                    failure = .{ .object = map };
                }
                break;
            },
        }
        var revision: u64 = 0;
        if (!runner.closed and abi.slopifc_native_edit_get_revision(runner.owner, &revision, null) == .ok) try line.put(a, "revision", runner.idString(revision));
        try writeJson(ctx, .{ .object = line });
        if (failed != null and !args.keep_going) break;
    }
    if (failed) |err| {
        // The summary: the first failure, which sets the exit status, and
        // every output a `save` step installed. A session is not a
        // transaction, so those outputs stay installed.
        var summary: ObjectMap = .empty;
        try summary.put(runner.arena, "operation", .{ .integer = @intCast(failed_index) });
        try summary.put(runner.arena, "error", failure);
        try summary.put(runner.arena, "installed", .{ .array = installed });
        try std.json.Stringify.value(Json{ .object = summary }, .{}, ctx.err);
        try ctx.err.writeByte('\n');
        return err;
    }
}

fn noteInstalled(runner: *Runner, installed: *Array, index: usize, after_failure: bool, outcome: Json) !void {
    var entry: ObjectMap = .empty;
    try entry.put(runner.arena, "operation", .{ .integer = @intCast(index) });
    if (after_failure) try entry.put(runner.arena, "afterFailure", .{ .bool = true });
    if (Runner.get(outcome, "resolvedPath")) |p| try entry.put(runner.arena, "resolvedPath", p);
    if (Runner.get(outcome, "revision")) |r| try entry.put(runner.arena, "revision", r);
    try installed.append(.{ .object = entry });
}

// ---------------------------------------------------------------- tests

const CompareCli = struct {
    before: ?[]const u8 = null,
    after: ?[]const u8 = null,
    before_spec: ?[]const u8 = null,
    after_spec: ?[]const u8 = null,
    request_path: ?[]const u8 = null,
    page: ?[]const u8 = null,
    rows: u32 = 0,
    all: bool = false,
    content: bool = false,
    fast_path_off: bool = false,
    head: bool = false,
    mode: ?[]const u8 = null,
    value: ?struct { side: u32, id: u64, attribute: u32 } = null,
    offset: u64 = 0,
    length: u32 = 65536,

    fn argument(iter: *ArgIterator) ![]const u8 {
        return iter.next() orelse error.MissingArg;
    }

    fn parse(iter: *ArgIterator) !CompareCli {
        var args: CompareCli = .{};
        var positional = false;
        while (iter.next()) |arg| {
            if (!positional and eql(arg, "--")) {
                positional = true;
                continue;
            }
            if (!positional and std.mem.startsWith(u8, arg, "--")) {
                if (eql(arg, "--before-spec")) args.before_spec = try argument(iter) else if (eql(arg, "--after-spec")) args.after_spec = try argument(iter) else if (eql(arg, "--request")) args.request_path = try argument(iter) else if (eql(arg, "--page")) args.page = try argument(iter) else if (eql(arg, "--mode")) args.mode = try argument(iter) else if (eql(arg, "--rows")) args.rows = try parseDecimal(u32, try argument(iter)) else if (eql(arg, "--all")) args.all = true else if (eql(arg, "--content")) args.content = true else if (eql(arg, "--fast-path-off")) args.fast_path_off = true else if (eql(arg, "--head")) args.head = true else if (eql(arg, "--offset")) args.offset = try parseDecimal(u64, try argument(iter)) else if (eql(arg, "--length")) args.length = try parseDecimal(u32, try argument(iter)) else if (eql(arg, "--value")) {
                    const side = std.meta.stringToEnum(compare_types.Side, try argument(iter)) orelse return error.InvalidOptions;
                    args.value = .{ .side = @backingInt(side), .id = try parseDecimal(u64, try argument(iter)), .attribute = try parseDecimal(u32, try argument(iter)) };
                } else return error.UnexpectedArg;
                continue;
            }
            if (args.before == null) args.before = arg else if (args.after == null) args.after = arg else return error.UnexpectedArg;
        }
        if (args.before == null or (args.after == null and args.after_spec == null) or
            (args.page == null and args.all and !args.content) or (args.content and args.value != null)) return error.InvalidOptions;
        return args;
    }
};

pub fn runCompare(ctx: Context, iter: *ArgIterator) !void {
    const args = CompareCli.parse(iter) catch {
        try ctx.err.writeAll("usage: zigcconvert compare <before.ifc> <after.ifc> [--request request.json] [--head] [--page entries|products --rows N --all] [--content] [--before-spec edits.json] [--after-spec edits.json]\n");
        return error.InvalidOptions;
    };
    var storage: std.heap.ArenaAllocator = .init(ctx.allocator);
    defer storage.deinit();
    var runner: Runner = .{ .arena = storage.allocator(), .owner = undefined };
    defer runner.deinit();
    compareFiles(ctx, &runner, args) catch |err| {
        try report(ctx, &runner, err, null);
        return if (err == error.InvalidSpec) error.InvalidOptions else err;
    };
}

fn closeOwner(owner: *Owner) void {
    abi.slopifc_native_edit_close(owner);
    abi.slopifc_native_edit_release(owner);
}

fn applyCompareSpec(ctx: Context, a: std.mem.Allocator, owner: *Owner, path: []const u8) !void {
    var runner: Runner = .{ .arena = a, .owner = owner };
    defer runner.deinit();
    const ops = readSpec(ctx, &runner, path, null) catch |err| {
        try report(ctx, &runner, err, null);
        return err;
    };
    _ = try runBatch(ctx, &runner, ops);
}

fn openCompareOverlay(runner: *Runner, frozen: *Owner) !*Owner {
    var owner: ?*Owner = null;
    var err: ?*NativeError = null;
    try runner.check(ne.edit_list.slopifc_native_edit_open_overlay(frozen, null, &owner, &err), err, null);
    return owner.?;
}

fn compareFiles(ctx: Context, runner: *Runner, args: CompareCli) !void {
    const before = args.before.?;
    const after = args.after orelse before;
    const same_input = eql(before, after);
    const base = try openOwner(ctx, runner, before);
    defer closeOwner(base);
    var first = base;
    if (same_input and args.before_spec != null) {
        var frozen: ?*Owner = null;
        var err: ?*NativeError = null;
        try runner.check(ne.edit_list.slopifc_native_edit_freeze_base(base, &frozen, &err), err, null);
        defer abi.slopifc_native_edit_release(frozen.?);
        first = try openCompareOverlay(runner, frozen.?);
    }
    defer if (first != base) closeOwner(first);
    const second = if (!same_input)
        try openOwner(ctx, runner, after)
    else if (first != base and args.after_spec != null)
        try openCompareOverlay(runner, base)
    else
        base;
    defer if (second != base) closeOwner(second);
    if (args.before_spec) |spec| try applyCompareSpec(ctx, runner.arena, first, spec);
    if (args.after_spec) |spec| try applyCompareSpec(ctx, runner.arena, second, spec);

    const value = if (args.request_path) |path| blk: {
        const data = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, runner.arena, .limited(1 << 20));
        break :blk std.json.parseFromSliceLeaky(Json, runner.arena, data, .{}) catch return runner.invalid("invalid compare request JSON", .{});
    } else null;
    var options = try runner.compareOptions(value);
    if (args.mode) |name| options.base.mode = @backingInt(try runner.comparisonEnum(compare_types.Mode, .{ .string = name }, "mode"));
    if (args.fast_path_off) options.base.flags |= compare_abi.wire.flag_fast_path_off;
    if (args.head) options.base.flags |= compare_abi.wire.flag_head;
    if (options.base.flags & compare_abi.wire.flag_head != 0 and args.rows != 0) options.base.page_rows = args.rows;
    options.from_name = .from(before);
    options.to_name = .from(after);
    const from: ne.views.Selector = .{ .kind = if (args.before_spec != null) ne.views.selector_current else ne.views.selector_opened };
    const to: ne.views.Selector = .{ .kind = if (args.after_spec != null) ne.views.selector_current else ne.views.selector_opened };
    const job = try runner.comparePair(first, &from, second, &to, &options);
    defer job.release();

    if (args.value) |read| {
        var result: ?*Result = null;
        var err: ?*NativeError = null;
        try runner.check(compare_abi.slopifc_native_edit_compare_value(job, read.side, read.id, read.attribute, args.offset, args.length, &result, &err), err, result);
        defer result.?.release();
        return ctx.out.writeAll(Runner.bytesOf(result.?));
    }
    var typed: compare_abi.ResultView = undefined;
    try runner.check(compare_abi.slopifc_native_edit_result_compare_view(job, &typed, @sizeOf(compare_abi.ResultView)), null, null);
    try ctx.out.writeAll(try (if (args.content) typed.content_summary else typed.summary).slice());
    if (!args.content) try ctx.out.writeByte('\n');
    if (args.page) |name| {
        const kind = try runner.comparisonEnum(compare_abi.PageKind, .{ .string = name }, "page");
        try writeComparePages(ctx, runner, job, args, kind);
    } else if (args.content) {
        try writeComparePages(ctx, runner, job, args, .entries);
        try writeComparePages(ctx, runner, job, args, .products);
    }
}

fn writeComparePages(ctx: Context, runner: *Runner, job: *Result, args: CompareCli, kind: compare_abi.PageKind) !void {
    const request: compare_abi.wire.PageRequestV1 = .{ .kind = @backingInt(kind), .rows = args.rows };
    var cursor: compare_abi.Cursor = .{};
    var continued = false;
    while (true) {
        var page: ?*Result = null;
        var err: ?*NativeError = null;
        try runner.check(compare_abi.slopifc_native_edit_compare_page(job, &request, if (continued) &cursor else null, &cursor, &page, &err), err, page);
        defer page.?.release();
        const bytes = Runner.bytesOf(page.?);
        if (args.content) {
            try ctx.out.writeByte('\n');
            try ctx.out.writeAll(bytes[0..std.mem.lastIndexOf(u8, bytes, ",\"next\":").?]);
        } else {
            try ctx.out.writeAll(bytes);
            try ctx.out.writeByte('\n');
        }
        if (page.?.view.final != 0 or !(args.all or args.content)) break;
        continued = true;
    }
}
