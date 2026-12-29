//! slopifc for Zig: a thin layer over its public C interface (slopifc_native.h, reachable here as `c`).
//! What a call returns lives in the arena that the model was made with.
const std = @import("std");
pub const c = @import("c");

pub const Schema = enum(u32) { IFC4 = 0, IFC2X3 = 1, IFC4X3_ADD2 = 2 };
pub const Ids = c.SlopIfcEditBootstrapIds;

/// One attribute of an entity: `.{ .text = "Wall" }`, `.{ .ref = id }`, `.omitted` ...
pub const Value = union(Tag) {
    const Tag = enum(u8) { omitted = 0, derived = 1, integer = 2, real = 4, boolean = 5, logical = 6, text = 7, enumeration = 9, ref = 10, typed = 11, list = 12 };
    omitted,
    derived,
    integer: i64,
    real: f64,
    boolean: bool,
    logical: enum(u8) { no, yes, unknown },
    text: []const u8,
    enumeration: []const u8,
    ref: u64,
    typed: struct { []const u8, *const Value },
    list: []const Value,

    fn write(value: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeByte(@backingInt(value));
        switch (value) {
            .omitted, .derived => {},
            .integer => |x| try w.writeInt(i64, x, .little),
            .real => |x| try w.writeInt(u64, @bitCast(x), .little),
            .boolean => |x| try w.writeByte(@intFromBool(x)),
            .logical => |x| try w.writeByte(@backingInt(x)),
            .text, .enumeration => |x| try string(x, w),
            .ref => |x| try w.writeInt(u64, x, .little),
            .typed => |x| {
                try string(x[0], w);
                try x[1].write(w);
            },
            .list => |x| try all(x, w),
        }
    }

    fn string(x: []const u8, w: *std.Io.Writer) !void {
        try w.writeInt(u32, @intCast(x.len), .little);
        try w.writeAll(x);
    }

    fn all(x: []const Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeInt(u32, @intCast(x.len), .little);
        for (x) |v| try v.write(w);
    }

    /// The bytes that the C interface takes for one value.
    pub fn bytes(value: Value, arena: std.mem.Allocator) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        try value.write(&out.writer);
        return out.written();
    }
};

/// A row for `create`: the type and all its attributes in the order of the schema.
pub const Row = struct { []const u8, []const Value };
pub const Property = struct { []const u8, Value };

pub const Model = struct {
    handle: *c.SlopIfcEditModel,
    arena: std.mem.Allocator,

    pub fn create(arena: std.mem.Allocator, schema: Schema, timestamp: []const u8) !Model {
        var model: ?*c.SlopIfcEditModel = null;
        var err: ?*c.SlopIfcEditError = null;
        try check(c.slopifc_native_edit_create(@backingInt(schema), timestamp.ptr, timestamp.len, &request(c.SlopIfcEditOptions, .{}), &model, &err), err);
        return .{ .handle = model.?, .arena = arena };
    }

    pub fn open(arena: std.mem.Allocator, path: []const u8) !Model {
        var model: ?*c.SlopIfcEditModel = null;
        var err: ?*c.SlopIfcEditError = null;
        try check(c.slopifc_native_edit_open_path(path.ptr, path.len, &request(c.SlopIfcEditOptions, .{}), &model, &err), err);
        return .{ .handle = model.?, .arena = arena };
    }

    pub fn close(model: Model) void {
        c.slopifc_native_edit_close(model.handle);
        c.slopifc_native_edit_release(model.handle);
    }

    pub fn save(model: Model, path: []const u8) !void {
        var outcome: ?*c.SlopIfcEditPathOutcome = null;
        var err: ?*c.SlopIfcEditError = null;
        try check(c.slopifc_native_edit_save_publish_path(model.handle, path.ptr, path.len, &request(c.SlopIfcEditOptions, .{}), &outcome, &err), err);
        c.slopifc_native_edit_path_outcome_release(outcome);
    }

    /// Project, units, contexts and, on request, site, building and storey. Fields of SlopIfcEditBootstrap.
    pub fn bootstrap(model: Model, fields: anytype) !Ids {
        var project = request(c.SlopIfcEditBootstrap, fields);
        if (project.site.len > 0) project.flags |= c.SLOPIFC_EDIT_BOOTSTRAP_SPATIAL;
        const result = try model.call("bootstrap", .{ &project, &request(c.SlopIfcEditOptions, .{}) });
        defer result.release();
        return (try result.created()).bootstrap;
    }

    /// A building command by its name, with its inputs: walls, hosted doors and windows, slabs, roofs, spaces ...
    pub fn run(model: Model, command: []const u8, input: anytype) !Output {
        const json = try std.json.Stringify.valueAlloc(model.arena, .{ .command = command, .input = input }, .{});
        const result = try model.call("bim_execute", .{ json.ptr, json.len, &request(c.SlopIfcEditOptions, .{}) });
        defer result.release();
        return .{ .json = try std.json.parseFromSliceLeaky(std.json.Value, model.arena, try result.bytes(), .{ .allocate = .alloc_always }) };
    }

    /// A bulk call with columns: swept_solids, mapped_items, products_v2, storeys, triangle_meshes. Returns an id for each row.
    pub fn add(model: Model, comptime name: []const u8, columns: anytype) ![]const u64 {
        const result = try model.call(name, .{ &columns, &request(c.SlopIfcEditOptions, .{}) });
        defer result.release();
        const view = try result.created();
        return model.arena.dupe(u64, view.row_ids[0..view.row_count]);
    }

    pub fn addPropertySet(model: Model, products: []const u64, name: []const u8, properties: []const Property, options: struct { quantities: bool = false, random_bytes: ?*const [32]u8 = null }) !void {
        const values = try model.arena.alloc(c.SlopIfcSingleValue, properties.len);
        for (values, properties) |*v, p| v.* = .{ .name = span(c.SlopIfcEditBytes, p[0]), .value_wire_version = 1, .value = span(c.SlopIfcEditBytes, try p[1].bytes(model.arena)) };
        const columns = request(c.SlopIfcAddPropertySet, .{
            .flags = @as(u32, if (options.quantities) c.SLOPIFC_EDIT_QUANTITY_SET else 0) | @as(u32, if (options.random_bytes != null) c.SLOPIFC_EDIT_RANDOM_BYTES else 0),
            .products = products.ptr,
            .product_count = products.len,
            .name = name,
            .properties = values.ptr,
            .property_count = values.len,
            .random_bytes = if (options.random_bytes) |r| r else "",
        });
        (try model.call("add_property_set", .{ &columns, &request(c.SlopIfcEditHelperOptions, .{}) })).release();
    }

    /// The ids of all entities of a type and its subtypes, in the order of the file.
    pub fn ofType(model: Model, name: []const u8) ![]const u64 {
        const result = try model.call("query_type", .{ name.ptr, name.len, 1 });
        defer result.release();
        const view = try result.read();
        return model.arena.dupe(u64, items(u64, .{ .ptr = view.integers, .len = view.count }));
    }

    /// The id of the entity with this GlobalId.
    pub fn byGuid(model: Model, guid: []const u8) !u64 {
        const result = try model.call("find_element_by_guid", .{ guid.ptr, guid.len });
        defer result.release();
        return (try result.read()).rows[0].id;
    }

    pub fn typeName(model: Model, id: u64) ![]const u8 {
        const result = try model.call("find_entity", .{id});
        defer result.release();
        return model.arena.dupe(u8, items(u8, (try result.read()).rows[0].type_name));
    }

    /// An attribute by its name, as the kind that it has: `try model.get(.text, wall, "Name")`.
    pub fn get(model: Model, comptime kind: enum { text, real, ref }, id: u64, name: []const u8) !@FieldType(Value, @tagName(kind)) {
        var index: u32 = 0;
        while (true) : (index += 1) {
            const attribute = try model.call("get_attribute_name", .{ id, index });
            defer attribute.release();
            if (std.mem.eql(u8, try attribute.bytes(), name)) break;
        }
        var value = std.mem.zeroes(c.SlopIfcValue);
        const text = try model.call("value", .{ id, &index, 1, &value });
        defer text.release();
        if (value.kind != @as(u8, switch (kind) {
            .real => 3,
            .text => 4,
            .ref => 6,
        })) return error.OtherKind;
        return switch (kind) {
            .real => value.real,
            .text => model.arena.dupe(u8, items(u8, .{ .ptr = value.text_ptr, .len = value.text_len })),
            .ref => value.ref_id,
        };
    }

    /// Entities of any type are made inside a transaction.
    pub fn begin(model: Model) !Transaction {
        var token: u64 = 0;
        try model.done("begin_transaction", .{ &request(c.SlopIfcEditOptions, .{}), &token });
        return .{ .model = model, .token = token };
    }

    /// Any `slopifc_native_edit_<name>(model, args..., &result, &error)`.
    pub fn call(model: Model, comptime name: []const u8, args: anytype) !Result {
        return invoke(name, .{model.handle} ++ args);
    }

    /// Any `slopifc_native_edit_<name>(model, args..., &error)`.
    pub fn done(model: Model, comptime name: []const u8, args: anytype) !void {
        var err: ?*c.SlopIfcEditError = null;
        try check(@call(.auto, @field(c, "slopifc_native_edit_" ++ name), .{model.handle} ++ args ++ .{&err}), err);
    }
};

pub const Transaction = struct {
    model: Model,
    token: u64,

    pub fn create(t: Transaction, name: []const u8, attributes: []const Value) !u64 {
        return (try t.createMany(&.{.{ name, attributes }}))[0];
    }

    /// One call for many rows is much faster than many calls.
    pub fn createMany(t: Transaction, rows: []const Row) ![]const u64 {
        const ids = try t.model.arena.alloc(u64, rows.len);
        const typed = try t.encoded(rows, 0);
        try t.model.done("create_typed", .{ t.token, typed.ptr, typed.len, ids.ptr });
        return ids;
    }

    /// The first of `count` free ids, for entities that refer to each other.
    pub fn reserve(t: Transaction, count: u64) !u64 {
        var first: u64 = 0;
        try t.model.done("reserve_ids", .{ t.token, count, &first });
        return first;
    }

    /// Fills reserved ids: the rows get `first`, `first + 1` ...
    pub fn createAt(t: Transaction, first: u64, rows: []const Row) !void {
        const typed = try t.encoded(rows, first);
        try t.model.done("create_typed_at", .{ t.token, typed.ptr, typed.len });
    }

    pub fn publish(t: Transaction) !void {
        (try t.model.call("publish_transaction", .{ t.token, &request(c.SlopIfcEditOptions, .{}) })).release();
    }

    fn encoded(t: Transaction, rows: []const Row, first: u64) ![]c.SlopIfcEditTypedCreate {
        const typed = try t.model.arena.alloc(c.SlopIfcEditTypedCreate, rows.len);
        for (typed, rows, 0..) |*to, row, i| {
            var out: std.Io.Writer.Allocating = .init(t.model.arena);
            try Value.all(row[1], &out.writer);
            to.* = request(c.SlopIfcEditTypedCreate, .{ .id = if (first == 0) 0 else first + i, .type_name = row[0], .value_wire_version = 1, .attributes = out.written() });
        }
        return typed;
    }
};

/// A product that is not the same in two models: added, removed, changed or unresolved, and in what.
pub const Difference = struct { status: []const u8, guid: []const u8, categories: []const []const u8 };

pub fn compare(from: Model, to: Model) ![]const Difference {
    const current = request(c.SlopIfcEditViewSelector, .{});
    var before: ?*c.SlopIfcEditView = null;
    var after: ?*c.SlopIfcEditView = null;
    try from.done("view_acquire_pair", .{ &current, to.handle, &current, &before, &after });
    defer c.slopifc_native_edit_view_release(before);
    defer c.slopifc_native_edit_view_release(after);
    const report = try invoke("compare_views", .{ before, after, null, null });
    defer report.release();

    const Side = struct { guid: []const u8 };
    const Page = struct { rows: []const struct { status: []const u8, from: ?Side, to: ?Side, categories: []const []const u8 } };
    const products = request(c.SlopIfcEditComparePageRequest, .{ .kind = c.SLOPIFC_EDIT_COMPARE_PRODUCTS, .section = -1, .entry_kind = -1, .product = -1, .side = -1, .status = -1, .category = -1 });
    var differences: std.ArrayList(Difference) = .empty;
    var start: ?*const c.SlopIfcEditCompareCursor = null;
    var cursor: c.SlopIfcEditCompareCursor = undefined;
    while (true) {
        var next = std.mem.zeroes(c.SlopIfcEditCompareCursor);
        const page = try invoke("compare_page", .{ report.handle, &products, start, &next });
        defer page.release();
        const json = try std.json.parseFromSliceLeaky(Page, to.arena, try page.bytes(), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        for (json.rows) |row| try differences.append(to.arena, .{ .status = row.status, .guid = (row.to orelse row.from.?).guid, .categories = row.categories });
        if (std.mem.allEqual(u8, &next.bytes, 0)) return differences.items;
        cursor = next;
        start = &cursor;
    }
}

/// Every part of a file as triangles, in metres.
pub fn triangles(arena: std.mem.Allocator, path: []const u8) ![]const [3][3]f64 {
    var file: ?*c.SlopIfcFile = null;
    try checkRead(c.slopifc_native_open_path(path.ptr, path.len, &file));
    defer c.slopifc_native_close(file);
    const curves = request(c.SlopIfcCurveQuality, .{ .chord_error_metres = 0.0005, .max_angle_radians = 0.35, .max_segments = 4096 });
    const options = request(c.SlopIfcGeometryOptions, .{ .flags = c.SLOPIFC_SCOPE_BUILDING | c.SLOPIFC_SUBTRACT_OPENINGS, .curve_quality = &curves });
    var geometry: ?*c.SlopIfcGeometry = null;
    try checkRead(c.slopifc_native_geometry_prepare(file, &options, null, &geometry, null));
    defer c.slopifc_geometry_close(geometry);

    const g = c.slopifc_geometry_descriptor(geometry).*;
    var corners: std.ArrayList([3]f64) = .empty;
    for (items(u32, g.instance_geometry_indices), 0..) |shape, i| {
        // One shape can stand in many places: a matrix of 16 numbers for each.
        const m = items(f32, g.instance_matrices)[16 * i ..][0..16];
        const vertices = items(f32, items(c.SlopIfcSpan, g.vertex_chunks)[items(u32, g.geometry_vertex_chunk_indices)[shape]]);
        const indices = items(u32, items(c.SlopIfcSpan, g.index_chunks)[items(u32, g.geometry_index_chunk_indices)[shape]]);
        for (indices[items(u32, g.geometry_index_offsets)[shape]..][0..items(u32, g.geometry_index_counts)[shape]]) |at| {
            const v: @Vector(3, f64) = vertices[at * g.vertex_stride ..][0..3].*;
            var corner: [3]f64 = undefined;
            for (&corner, 0..) |*x, k| x.* = m[k] * v[0] + m[k + 4] * v[1] + m[k + 8] * v[2] + m[k + 12];
            try corners.append(arena, corner);
        }
    }
    return @ptrCast(corners.items);
}

/// What a span of the C interface points to. An empty one has no pointer.
fn items(comptime T: type, s: anytype) []const T {
    return if (s.len == 0) &.{} else @as([*]const T, @ptrCast(@alignCast(s.ptr)))[0..s.len];
}

/// What a building command answers.
pub const Output = struct {
    json: std.json.Value,

    pub fn id(output: Output, name: []const u8) u64 {
        return @intCast(output.json.object.get(name).?.integer);
    }
};

/// A result of the C interface. Release it; its bytes and rows end with it.
pub const Result = struct {
    handle: ?*c.SlopIfcEditResult,

    pub fn release(result: Result) void {
        c.slopifc_native_edit_result_release(result.handle);
    }

    pub fn bytes(result: Result) ![]const u8 {
        var view = std.mem.zeroes(c.SlopIfcEditResultView);
        try check(c.slopifc_native_edit_result_view(result.handle, &view, @sizeOf(@TypeOf(view))), null);
        return items(u8, view.bytes);
    }

    pub fn read(result: Result) !c.SlopIfcEditReadView {
        var view = std.mem.zeroes(c.SlopIfcEditReadView);
        try check(c.slopifc_native_edit_result_read_view(result.handle, &view, @sizeOf(@TypeOf(view))), null);
        return view;
    }

    pub fn created(result: Result) !c.SlopIfcEditCreatedView {
        var view = std.mem.zeroes(c.SlopIfcEditCreatedView);
        try check(c.slopifc_native_edit_result_created_view(result.handle, &view, @sizeOf(@TypeOf(view))), null);
        return view;
    }
};

/// Any `slopifc_native_edit_<name>(args..., &result, &error)`.
pub fn invoke(comptime name: []const u8, args: anytype) !Result {
    var out: ?*c.SlopIfcEditResult = null;
    var err: ?*c.SlopIfcEditError = null;
    try check(@call(.auto, @field(c, "slopifc_native_edit_" ++ name), args ++ .{ &out, &err }), err);
    return .{ .handle = out };
}

/// A request struct of the C interface with version and size filled in. Slices become its spans:
/// `[]const [3]f64` for points and directions, enums and bools of one byte for kinds and flags, text for bytes.
pub fn request(comptime T: type, fields: anytype) T {
    var to = std.mem.zeroes(T);
    @field(to, std.meta.fieldNames(T)[0]) = 1; // abi_version, or version
    to.descriptor_size = @sizeOf(T);
    set(&to, fields);
    return to;
}

fn set(to: anytype, fields: anytype) void {
    inline for (comptime std.meta.fieldNames(@TypeOf(fields))) |name| {
        const value = @field(fields, name);
        const To = @TypeOf(@field(to, name));
        if (@typeInfo(To) != .@"struct" or @TypeOf(value) == To) {
            @field(to, name) = value;
        } else if (@hasField(To, "ptr")) {
            @field(to, name) = span(To, value);
        } else set(&@field(to, name), value);
    }
}

pub fn span(comptime T: type, slice: anytype) T {
    return if (@hasField(T, "len")) .{ .ptr = @ptrCast(slice), .len = slice.len } else .{ .ptr = @ptrCast(slice), .count = slice.len };
}

/// Prints what went wrong and returns an error.
pub fn check(status: anytype, err: ?*c.SlopIfcEditError) error{Slopifc}!void {
    if (status == 0) return;
    defer c.slopifc_native_edit_error_release(err);
    var view = std.mem.zeroes(c.SlopIfcEditErrorView);
    _ = c.slopifc_native_edit_error_view(err, &view, @sizeOf(@TypeOf(view)));
    std.debug.print("slopifc: {s} (code {d}) at row {d}, entity #{d}, column {s}\n", .{ part(view.reason), status, view.request_index, view.entity_id, part(view.column) });
    return error.Slopifc;
}

fn checkRead(status: u32) error{Slopifc}!void {
    if (status == 0) return;
    std.debug.print("slopifc: {s} (code {d})\n", .{ c.slopifc_native_last_error(), status });
    return error.Slopifc;
}

fn part(b: c.SlopIfcEditBytes) []const u8 {
    return if (b.len == 0) "-" else b.ptr[0..b.len];
}
