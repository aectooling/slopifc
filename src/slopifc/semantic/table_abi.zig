//! Shared native/Python exports of the property and column tables. A table is
//! a plain struct of pointers and counts that callers read in place. It owns
//! all of its memory: closing the file or editing the model does not change it.
const std = @import("std");
const reader = @import("reader.zig");
const properties = @import("property_table.zig");
const columns = @import("column_table.zig");
const table_values = @import("table_values.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const File = @import("../native_file.zig").NativeFile;
const c = @import("../c_abi.zig");
const a = std.heap.c_allocator;
/// SlopIfcCancellation: nonzero once requested.
pub const Cancellation = std.atomic.Value(u32);

pub const Data = extern struct {
    values: [*]const table_values.Value,
    value_count: u64,
    symbols: [*]const table_values.Text,
    symbol_count: u64,
    text: [*]const u8,
    text_length: u64,
    skipped: u64,

    fn of(data: *const table_values.Data) Data {
        return .{
            .values = data.values.items.ptr,
            .value_count = data.values.items.len,
            .symbols = data.symbols.items.ptr,
            .symbol_count = data.symbols.items.len,
            .text = data.text.items.ptr,
            .text_length = data.text.items.len,
            .skipped = data.skipped,
        };
    }
};
pub const PropertyTable = extern struct {
    data: Data,
    products: [*]const properties.Product,
    product_count: u64,
    assignments: [*]const properties.Assignment,
    assignment_count: u64,
    sets: [*]const properties.Set,
    set_count: u64,
    members: [*]const u32,
    member_count: u64,
    properties: [*]const properties.Property,
    property_count: u64,
    units: [*]const properties.Unit,
    unit_count: u64,
};
pub const ColumnTable = extern struct { data: Data, entity_count: u64, column_count: u64 };
/// A name, or a position where `name_length` is 0.
pub const Column = extern struct {
    name: ?[*]const u8,
    name_length: u32,
    index: u32,

    fn plain(self: Column) columns.Column {
        return .{ .name = if (self.name_length == 0) "" else self.name.?[0..self.name_length], .index = self.index };
    }
};
/// The argument a failed call should name: an ID the source lacks or a column
/// name the schema lacks.
pub const Culprit = struct { entity: u64 = 0, column: ?[]const u8 = null };

fn Owned(comptime View: type, comptime Table: type) type {
    return struct {
        view: View,
        table: Table,
        fn close(view: ?*View) void {
            const self: *@This() = @fieldParentPtr("view", view orelse return);
            self.table.deinit();
            a.destroy(self);
        }
    };
}
const OwnedProperties = Owned(PropertyTable, properties.Table);
const OwnedColumns = Owned(ColumnTable, columns.Table);

pub const PropertyRequest = struct {
    ids: ?[]const u64,
    include_type: bool,

    /// `all` takes every IfcProduct and no IDs.
    pub fn init(ids: ?[*]const u64, count: u64, all: u32, include_type: u32) error{InvalidArgument}!PropertyRequest {
        if (all > 1 or include_type > 1 or (all == 1 and count != 0)) return error.InvalidArgument;
        return .{ .ids = if (all == 1) null else try slice(u64, ids, count), .include_type = include_type == 1 };
    }
    pub fn build(self: PropertyRequest, schema: Schema, source: reader.Source, cached: ?*const properties.Index, poll: table_values.Poll) properties.Error!*PropertyTable {
        const owned = try a.create(OwnedProperties);
        errdefer a.destroy(owned);
        owned.table = if (cached) |idx|
            try properties.buildWithIndex(a, schema, source, idx, self.ids, .{ .include_type = self.include_type }, poll)
        else
            try properties.build(a, schema, source, self.ids, .{ .include_type = self.include_type }, poll);
        const table = &owned.table;
        owned.view = .{
            .data = .of(&table.data),
            .products = table.products.items.ptr,
            .product_count = table.products.items.len,
            .assignments = table.assignments.items.ptr,
            .assignment_count = table.assignments.items.len,
            .sets = table.sets.items.ptr,
            .set_count = table.sets.items.len,
            .members = table.members.items.ptr,
            .member_count = table.members.items.len,
            .properties = table.properties.items.ptr,
            .property_count = table.properties.items.len,
            .units = table.units.items.ptr,
            .unit_count = table.units.items.len,
        };
        return &owned.view;
    }
    pub fn culprit(self: PropertyRequest, _: Schema, source: reader.Source, err: anyerror) Culprit {
        return if (err == error.UnknownEntity) .{ .entity = missingId(source, self.ids.?) } else .{};
    }
};
pub const ColumnRequest = struct {
    ids: []const u64,
    columns: []const Column,

    pub fn init(ids: ?[*]const u64, count: u64, requested_columns: ?[*]const Column, column_count: u64) error{InvalidArgument}!ColumnRequest {
        const self: ColumnRequest = .{ .ids = try slice(u64, ids, count), .columns = try slice(Column, requested_columns, column_count) };
        for (self.columns) |column| if (column.name_length != 0 and column.name == null) return error.InvalidArgument;
        return self;
    }
    pub fn build(self: ColumnRequest, schema: Schema, source: reader.Source, poll: table_values.Poll) columns.Error!*ColumnTable {
        const wanted = try a.alloc(columns.Column, self.columns.len);
        defer a.free(wanted);
        for (self.columns, wanted) |column, *out| out.* = column.plain();
        const owned = try a.create(OwnedColumns);
        errdefer a.destroy(owned);
        owned.table = try columns.build(a, schema, source, self.ids, wanted, poll);
        owned.view = .{ .data = .of(&owned.table.data), .entity_count = owned.table.entity_count, .column_count = owned.table.column_count };
        return &owned.view;
    }
    pub fn culprit(self: ColumnRequest, schema: Schema, source: reader.Source, err: anyerror) Culprit {
        if (err == error.UnknownEntity) return .{ .entity = missingId(source, self.ids) };
        if (err == error.UnknownAttribute) for (self.columns) |column| {
            if (columns.unknownName(schema, &.{column.plain()})) |name| return .{ .column = name };
        };
        return .{};
    }
};
fn missingId(source: reader.Source, ids: []const u64) u64 {
    for (ids) |id| if (source.row(id) == null) return id;
    unreachable; // The build failed with UnknownEntity.
}

fn slice(comptime T: type, pointer: ?[*]const T, count: u64) error{InvalidArgument}![]const T {
    if (count == 0) return &.{};
    if (count > std.math.maxInt(usize) / @sizeOf(T)) return error.InvalidArgument;
    return (pointer orelse return error.InvalidArgument)[0..@intCast(count)];
}
fn fail(err: anyerror) u32 {
    c.setLastError("{s}", .{@errorName(err)});
    return switch (err) {
        error.InvalidArgument, error.UnknownAttribute => 1,
        error.UnknownEntity => 2,
        error.OutOfMemory => 5,
        error.Cancelled => 7,
        else => 3,
    };
}
fn requested(context: *const anyopaque) bool {
    const token: *const Cancellation = @ptrCast(@alignCast(context));
    return token.load(.acquire) != 0;
}
fn create(file: ?*const File, request: anytype, token: ?*Cancellation, out: anytype) u32 {
    const output = out orelse return fail(error.InvalidArgument);
    output.* = null;
    const wanted = request catch |err| return fail(err);
    const opened = file orelse return fail(error.InvalidArgument);
    const schema = opened.schema orelse {
        c.setUnsupportedSchemaError(opened);
        return 3;
    };
    const source = opened.records();
    output.* = wanted.build(schema, source, if (token) |t| .{ .context = t, .requested = requested } else null) catch |err| {
        const status = fail(err);
        const culprit = wanted.culprit(schema, source, err);
        if (err == error.UnknownEntity) c.setLastError("UnknownEntity: #{d}", .{culprit.entity});
        if (culprit.column) |name| c.setLastError("UnknownAttribute: \"{f}\"", .{std.zig.fmtString(name[0..@min(name.len, 64)])});
        return status;
    };
    c.setLastError("", .{});
    return 0;
}

/// Calls may overlap on one file. A cancelled or failed call gives no table.
pub export fn slopifc_property_table_create(file: ?*const File, ids: ?[*]const u64, count: u64, all: u32, include_type: u32, token: ?*Cancellation, out: ?*?*PropertyTable) u32 {
    const output = out orelse return fail(error.InvalidArgument);
    output.* = null;
    const wanted = PropertyRequest.init(ids, count, all, include_type) catch |err| return fail(err);
    const opened = file orelse return fail(error.InvalidArgument);
    const schema = opened.schema orelse {
        c.setUnsupportedSchemaError(opened);
        return 3;
    };
    const source = opened.records();
    const poll: table_values.Poll = if (token) |t| .{ .context = t, .requested = requested } else null;
    if (poll) |p| p.check() catch |err| return fail(err);
    if (wanted.ids) |selected| for (selected) |id| {
        if (source.row(id) == null) {
            const status = fail(error.UnknownEntity);
            c.setLastError("UnknownEntity: #{d}", .{id});
            return status;
        }
    };
    const cached = @constCast(opened).propertyIndex(poll) catch |err| return fail(err);
    output.* = wanted.build(schema, source, cached, poll) catch |err| {
        const status = fail(err);
        const culprit = wanted.culprit(schema, source, err);
        if (err == error.UnknownEntity) c.setLastError("UnknownEntity: #{d}", .{culprit.entity});
        return status;
    };
    c.setLastError("", .{});
    return 0;
}
pub export fn slopifc_property_table_close(table: ?*PropertyTable) void {
    OwnedProperties.close(table);
}
pub export fn slopifc_column_table_create(file: ?*const File, ids: ?[*]const u64, count: u64, requested_columns: ?[*]const Column, column_count: u64, token: ?*Cancellation, out: ?*?*ColumnTable) u32 {
    return create(file, ColumnRequest.init(ids, count, requested_columns, column_count), token, out);
}
pub export fn slopifc_column_table_close(table: ?*ColumnTable) void {
    OwnedColumns.close(table);
}

test "table rows keep the layout the bindings declare" {
    const Row = struct { type, usize, []const struct { []const u8, usize } };
    const rows = [_]Row{
        .{ table_values.Value, 24, &.{ .{ "payload", 0 }, .{ "text", 8 }, .{ "measure", 16 }, .{ "kind", 20 } } },
        .{ properties.Product, 16, &.{ .{ "id", 0 }, .{ "first_assignment", 8 }, .{ "assignment_count", 12 } } },
        .{ properties.Assignment, 24, &.{ .{ "relationship_id", 0 }, .{ "type_id", 8 }, .{ "product", 16 }, .{ "set", 20 } } },
        .{ properties.Set, 32, &.{ .{ "id", 0 }, .{ "name", 8 }, .{ "type", 16 }, .{ "kind", 20 }, .{ "first_member", 24 }, .{ "member_count", 28 } } },
        .{ properties.Property, 48, &.{ .{ "id", 0 }, .{ "name", 8 }, .{ "type", 16 }, .{ "kind", 20 }, .{ "first_value", 24 }, .{ "value_count", 28 }, .{ "first_member", 32 }, .{ "member_count", 36 }, .{ "unit", 40 }, .{ "defined_unit", 44 } } },
        .{ properties.Unit, 40, &.{ .{ "id", 0 }, .{ "unit_type", 8 }, .{ "prefix", 16 }, .{ "name", 24 }, .{ "type", 32 } } },
        .{ Data, 56, &.{ .{ "values", 0 }, .{ "value_count", 8 }, .{ "symbols", 16 }, .{ "symbol_count", 24 }, .{ "text", 32 }, .{ "text_length", 40 }, .{ "skipped", 48 } } },
        .{ PropertyTable, 152, &.{ .{ "data", 0 }, .{ "products", 56 }, .{ "assignments", 72 }, .{ "sets", 88 }, .{ "members", 104 }, .{ "properties", 120 }, .{ "units", 136 } } },
        .{ ColumnTable, 72, &.{ .{ "data", 0 }, .{ "entity_count", 56 }, .{ "column_count", 64 } } },
        .{ Column, 16, &.{ .{ "name", 0 }, .{ "name_length", 8 }, .{ "index", 12 } } },
    };
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    inline for (rows) |row| {
        try std.testing.expectEqual(row[1], @sizeOf(row[0]));
        inline for (row[2]) |field| try std.testing.expectEqual(field[1], @offsetOf(row[0], field[0]));
    }
}

test "native tables validate arguments, honor the token and outlive the file" {
    const file = try File.openBytes(std.testing.allocator, @embedFile("../testing/semantic.ifc.txt"));
    var open = true;
    defer if (open) file.close();
    var table: ?*PropertyTable = null;
    var cells: ?*ColumnTable = null;
    const unknown = [_]u64{999};
    const id = [_]u64{std.math.maxInt(u64)};
    const names = [_]Column{ .{ .name = "type", .name_length = 4, .index = 0 }, .{ .name = null, .name_length = 0, .index = 0 } };
    const wrong = [_]Column{.{ .name = "Nmae", .name_length = 4, .index = 0 }};
    try std.testing.expectEqual(@as(u32, 1), slopifc_property_table_create(null, null, 0, 1, 1, null, &table));
    try std.testing.expectEqual(@as(u32, 1), slopifc_property_table_create(file, null, 1, 0, 1, null, &table));
    try std.testing.expectEqual(@as(u32, 1), slopifc_property_table_create(file, &id, 1, 1, 1, null, &table));
    try std.testing.expectEqual(@as(u32, 1), slopifc_property_table_create(file, null, 0, 1, 2, null, &table));
    try std.testing.expectEqual(@as(u32, 1), slopifc_property_table_create(file, null, 0, 1, 1, null, null));
    try std.testing.expectEqual(@as(u32, 2), slopifc_property_table_create(file, &unknown, 1, 0, 1, null, &table));
    try std.testing.expectEqualStrings("UnknownEntity: #999", std.mem.span(c.slopifc_last_error()));
    try std.testing.expectEqual(@as(u32, 1), slopifc_column_table_create(file, &id, 1, null, 1, null, &cells));
    try std.testing.expectEqual(@as(u32, 1), slopifc_column_table_create(file, &id, 1, &wrong, 1, null, &cells));
    try std.testing.expectEqualStrings("UnknownAttribute: \"Nmae\"", std.mem.span(c.slopifc_last_error()));
    try std.testing.expectEqual(@as(u32, 2), slopifc_column_table_create(file, &unknown, 1, &names, 2, null, &cells));
    var token = Cancellation.init(1);
    try std.testing.expectEqual(@as(u32, 7), slopifc_property_table_create(file, null, 0, 1, 1, &token, &table));
    try std.testing.expectEqual(@as(u32, 7), slopifc_column_table_create(file, &id, 1, &names, 2, &token, &cells));
    try std.testing.expect(table == null and cells == null);
    token.store(0, .release);
    try std.testing.expectEqual(@as(u32, 0), slopifc_property_table_create(file, &id, 1, 0, 1, &token, &table));
    defer slopifc_property_table_close(table);
    try std.testing.expectEqual(@as(u32, 0), slopifc_column_table_create(file, &id, 1, &names, 2, &token, &cells));
    defer slopifc_column_table_close(cells);
    file.close();
    open = false;
    const view = table.?;
    try std.testing.expectEqual(@as(u64, 1), view.product_count);
    try std.testing.expect(view.products[0].assignment_count > 0 and view.property_count > 0);
    const cell = cells.?.data.values[0];
    try std.testing.expectEqual(table_values.Kind.string, cell.kind);
    try std.testing.expectEqualStrings("IFCWALL", cells.?.data.text[cell.text.offset..][0..cell.text.len]);
}
