//! Metadata projection validation and column builders.
//! Moved from src/slopifc/wasm_abi.zig.

const std = @import("std");
const lazy_value = @import("../parser/lazy_value.zig");
const step_string = @import("../parser/step_string.zig");
const schema_metadata = @import("../schema/metadata.zig");
const Schema = schema_metadata.Schema;
const ColumnDescriptor = @import("types.zig").ColumnDescriptor;
const Model = @import("model.zig").Model;
const Span = @import("types.zig").Span;
const abi_allocator = @import("memory.zig").abi_allocator;
const decodeText = @import("entity_exports.zig").decodeText;
const plainString = @import("entity_exports.zig").plainString;
const offsetOf = @import("memory.zig").offsetOf;
const setError = @import("memory.zig").setError;
const unresolved_entity_index = @import("types.zig").unresolved_entity_index;

const max_schema_entities = @max(
    Schema.ifc2x3.entityCount(),
    Schema.ifc4.entityCount(),
    Schema.ifc4x3_add2.entityCount(),
);

const ProjectionError = error{
    OutOfMemory,
    UnsupportedProjection,
    IntegerRange,
};

pub fn validateMetadataProjection(
    model: *const Model,
    include_subtypes: bool,
) ProjectionError!void {
    for (model.projection_attributes.items) |name| {
        _ = try projectedAttributeKind(model, name, include_subtypes);
    }
}

pub fn buildMetadata(model: *Model, include_subtypes: bool) ProjectionError!void {
    const is_filtered = model.projection_types.items.len != 0;
    var selected_types: [max_schema_entities]bool = @splat(false);
    var row_count: u32 = 0;

    if (!is_filtered) {
        row_count = @intCast(model.entity_type_ids.len);
    } else {
        for (model.file.present_types) |type_id| {
            if (model.rowSelected(type_id, include_subtypes)) {
                if (type_id < max_schema_entities) selected_types[type_id] = true;
                row_count += model.type_instance_counts[type_id];
            }
        }
    }

    model.entity_indices = try abi_allocator.alloc(u32, row_count);
    if (is_filtered) {
        model.metadata_express_ids = try abi_allocator.alloc(u64, row_count);
    }
    model.metadata_type_ids = try abi_allocator.alloc(u16, row_count);

    if (!is_filtered) {
        for (0..row_count) |i| model.entity_indices[i] = @intCast(i);
        @memcpy(model.metadata_type_ids, model.entity_type_ids);
    } else if (row_count != 0) {
        var row: usize = 0;
        var pos: usize = 0;
        const total = model.entity_type_ids.len;
        while (pos < total and row < row_count) {
            const end = @min(pos + 4096, total);
            fillFilteredRowsChunk(model, &selected_types, include_subtypes, pos, end, &row);
            pos = end;
        }
    }

    try buildColumns(model, include_subtypes);

    model.column_descriptors = try abi_allocator.alloc(
        ColumnDescriptor,
        model.column_storage.items.len,
    );
    for (model.column_storage.items, model.column_descriptors) |*storage, *descriptor| {
        descriptor.* = storage.descriptor();
    }

    model.metadata = .{
        .row_count = row_count,
        .column_count = @intCast(model.column_descriptors.len),
        .entity_indices = Span.ofSlice(u32, model.entity_indices),
        .express_ids = Span.ofSlice(
            u64,
            if (is_filtered) model.metadata_express_ids else try model.file.expressIdsU64(),
        ),
        .type_ids = Span.ofSlice(u16, model.metadata_type_ids),
        .columns = if (model.column_descriptors.len == 0)
            0
        else
            offsetOf(model.column_descriptors.ptr),
    };
}

noinline fn fillFilteredRowsChunk(
    model: *Model,
    selected_types: *const [max_schema_entities]bool,
    include_subtypes: bool,
    start: usize,
    end: usize,
    row_ptr: *usize,
) void {
    var row = row_ptr.*;
    const entity_type_ids = model.entity_type_ids;
    const entity_indices = model.entity_indices;
    const metadata_express_ids = model.metadata_express_ids;
    const metadata_type_ids = model.metadata_type_ids;
    switch (model.file.express_ids) {
        inline else => |ids| {
            for (start..end) |entity_index| {
                const type_id = entity_type_ids[entity_index];
                const selected = if (type_id < max_schema_entities)
                    selected_types[type_id]
                else
                    model.rowSelected(type_id, include_subtypes);
                if (!selected) continue;
                entity_indices[row] = @intCast(entity_index);
                metadata_express_ids[row] = ids[entity_index];
                metadata_type_ids[row] = type_id;
                row += 1;
            }
        },
    }
    row_ptr.* = row;
}

const ColumnPlan = struct {
    name: []const u8,
    kind: schema_metadata.AttributeKind,
    /// Attribute positions are schema/type properties. Resolve each present
    /// type once per column instead of walking its inheritance chain per row.
    /// The plans are freed before returning; only the columns stay.
    attribute_indices: [max_schema_entities]?u16,
    /// UTF-8 columns only: sized and filled by shared row walks.
    utf8: Utf8Pool = .{},
};

const Utf8Pool = struct {
    present: []u8 = &.{},
    bytes: []u8 = &.{},
    offsets: []u32 = &.{},
    /// Decoded byte count while sizing, then the fill cursor.
    len: u64 = 0,
    /// Entity index of the first incompatible value; reported in column order.
    mismatch: ?u32 = null,
};

fn buildColumns(model: *Model, include_subtypes: bool) ProjectionError!void {
    const names = model.projection_attributes.items;
    const plans = try abi_allocator.alloc(ColumnPlan, names.len);
    defer abi_allocator.free(plans);
    var has_utf8 = false;
    for (names, plans) |name, *plan| {
        plan.* = .{
            .name = name,
            .kind = try projectedAttributeKind(model, name, include_subtypes),
            .attribute_indices = @splat(null),
        };
        has_utf8 = has_utf8 or plan.kind == .utf8;
        for (model.file.present_types) |type_id| {
            if (type_id >= model.schema.entityCount()) continue;
            plan.attribute_indices[type_id] = model.schema.attrIndex(type_id, name);
        }
    }
    // Every append below fits; appended columns are owned by the model.
    try model.column_storage.ensureUnusedCapacity(abi_allocator, plans.len);
    // UTF-8 columns are decoded by two walks shared by all of them: this
    // allocation-free one sizes each pool exactly and records mismatches, and
    // a final one fills the pools appended below. Each walk reads an unedited
    // row's record once for all requested attributes.
    if (has_utf8) walkUtf8Rows(model, plans, false);
    // Build or allocate in request order, so the first failing column reports
    // its own error before any later column allocates.
    for (plans) |*plan| switch (plan.kind) {
        .unsupported => unreachable,
        .number => try buildNumberColumn(model, plan.name, &plan.attribute_indices),
        .integer => try buildIntegerColumn(model, plan.name, &plan.attribute_indices),
        .ref => try buildRefColumn(model, plan.name, &plan.attribute_indices),
        .utf8 => try appendUtf8Column(model, plan),
    };
    if (has_utf8) walkUtf8Rows(model, plans, true);
}

/// Validate a sized UTF-8 column and append its pools for the fill walk.
fn appendUtf8Column(model: *Model, plan: *ColumnPlan) ProjectionError!void {
    const pool = &plan.utf8;
    if (pool.mismatch) |entity_index| return projectionValueMismatch(model, entity_index, plan.name);
    if (pool.len > std.math.maxInt(u32)) {
        setError("attribute \"{s}\" exceeds the u32 UTF-8 pool limit", .{plan.name});
        return error.IntegerRange;
    }
    const row_count = model.entity_indices.len;
    const present = try allocatePresent(row_count);
    errdefer abi_allocator.free(present);
    const bytes = try abi_allocator.alloc(u8, @intCast(pool.len));
    errdefer abi_allocator.free(bytes);
    const offsets = try abi_allocator.alloc(u32, row_count + 1);
    model.column_storage.appendAssumeCapacity(.{
        .name = plan.name,
        .present = present,
        .data = .{ .utf8 = .{ .bytes = bytes, .offsets = offsets } },
    });
    pool.* = .{ .present = present, .bytes = bytes, .offsets = offsets };
}

fn walkUtf8Rows(model: *Model, plans: []ColumnPlan, comptime fill: bool) void {
    for (model.entity_indices, 0..) |entity_index, row| {
        const type_id = model.typeIdAt(entity_index);
        // Attribute values of this row, by position, read on first need.
        var record: ?@import("../parser/record_store.zig").AttrIterator = null;
        var walked: usize = 0;
        var values: [max_utf8_walk]?[]const u8 = undefined;
        for (plans) |*plan| {
            if (plan.kind != .utf8) continue;
            const pool = &plan.utf8;
            // The fill walk runs only once every column sized cleanly.
            if (!fill and pool.mismatch != null) continue;
            if (fill) pool.offsets[row] = @intCast(pool.len);
            if (type_id >= max_schema_entities) continue;
            const attr_index = plan.attribute_indices[type_id] orelse continue;
            const found: ?[]const u8 = if (model.overlay != null or attr_index >= max_utf8_walk)
                model.attrAt(entity_index, attr_index)
            else blk: {
                if (record == null) record = .init(model.file.recordAt(entity_index) orelse break :blk null);
                while (walked <= attr_index) : (walked += 1) {
                    values[walked] = if (record.?.next()) |value| std.mem.trim(u8, value, " \t\r\n") else null;
                }
                break :blk values[attr_index];
            };
            const raw = found orelse continue;
            const text = plainString(raw) orelse blk: {
                const value = lazy_value.scan(raw) orelse {
                    pool.mismatch = entity_index;
                    continue;
                };
                if (isAbsentValue(value)) continue;
                if (value.kind != .string and value.kind != .enum_) {
                    pool.mismatch = entity_index;
                    continue;
                }
                break :blk decodeText(model, value.payload);
            };
            if (fill) {
                @memcpy(pool.bytes[@intCast(pool.len)..][0..text.len], text);
                pool.present[row] = 1;
            }
            pool.len += text.len;
        }
    }
    if (fill) for (plans) |*plan| {
        if (plan.kind == .utf8) plan.utf8.offsets[model.entity_indices.len] = @intCast(plan.utf8.len);
    };
}

/// Positional walks cover the leading attributes, where IFC names its strings.
const max_utf8_walk = 16;

fn projectedAttributeKind(
    model: *const Model,
    name: []const u8,
    include_subtypes: bool,
) ProjectionError!schema_metadata.AttributeKind {
    var result: ?schema_metadata.AttributeKind = null;
    // Resolve against selected types that actually occur in this file. Empty
    // schema subtrees must not make an otherwise valid projection fail.
    for (model.file.present_types) |type_id| {
        if (model.projection_types.items.len != 0 and
            !projectionCanContainType(model, type_id, include_subtypes))
        {
            continue;
        }
        try mergeProjectedKind(model, type_id, name, &result);
    }
    if (result != null) return result.?;

    // A valid scalar attribute can be absent from every exact type occurring
    // in a file. This is common for IFC2X3 product-only exports and
    // PredefinedType. Resolve the schema-declared kind so the caller still
    // gets a correctly typed, all-absent column. Unknown, aggregate and
    // heterogeneous projections remain errors.
    for (0..model.schema.entityCount()) |raw_type_id| {
        const type_id: u16 = @intCast(raw_type_id);
        if (model.projection_types.items.len != 0 and
            !projectionCanContainType(model, type_id, include_subtypes))
        {
            continue;
        }
        try mergeProjectedKind(model, type_id, name, &result);
    }
    return result orelse {
        setError(
            "attribute \"{s}\" does not exist on the selected entity types",
            .{name},
        );
        return error.UnsupportedProjection;
    };
}

fn mergeProjectedKind(
    model: *const Model,
    type_id: u16,
    name: []const u8,
    result: *?schema_metadata.AttributeKind,
) ProjectionError!void {
    if (model.schema.attrIndex(type_id, name) == null) return;
    const kind = model.schema.attrKind(type_id, name);
    if (kind == .unsupported) {
        setError(
            "attribute \"{s}\" on {s} is not a projectable scalar",
            .{ name, model.schema.entityName(type_id) },
        );
        return error.UnsupportedProjection;
    }
    if (result.*) |expected| {
        if (kind != expected) {
            setError(
                "attribute \"{s}\" is heterogeneous across the selected entity types",
                .{name},
            );
            return error.UnsupportedProjection;
        }
    } else {
        result.* = kind;
    }
}

fn projectionCanContainType(
    model: *const Model,
    candidate: u16,
    include_subtypes: bool,
) bool {
    for (model.projection_types.items) |query_type| {
        if (model.matchesType(candidate, query_type, include_subtypes)) return true;
    }
    return false;
}

const ProjectedValue = struct {
    raw: []const u8,
    value: ?lazy_value.Value,
};

const ProjectedValueIterator = struct {
    model: *const Model,
    attribute_indices: []const ?u16,
    row: usize = 0,

    const Item = struct {
        row: usize,
        entity_index: u32,
        projected: ProjectedValue,
    };

    fn next(self: *ProjectedValueIterator) ?Item {
        while (self.row < self.model.entity_indices.len) {
            const row = self.row;
            self.row += 1;
            const entity_index = self.model.entity_indices[row];
            const projected = projectedValue(self.model, entity_index, self.attribute_indices) orelse
                continue;
            if (projected.value) |value| {
                if (isAbsentValue(value)) continue;
            }
            return .{ .row = row, .entity_index = entity_index, .projected = projected };
        }
        return null;
    }
};

fn projectedValue(
    model: *const Model,
    entity_index: u32,
    attribute_indices: []const ?u16,
) ?ProjectedValue {
    const type_id = model.typeIdAt(entity_index);
    if (type_id >= attribute_indices.len) return null;
    const attr_index = attribute_indices[type_id] orelse return null;
    const raw = model.attrAt(entity_index, attr_index) orelse return null;
    return .{ .raw = raw, .value = lazy_value.scan(raw) };
}

fn isAbsentValue(value: lazy_value.Value) bool {
    return value.kind == .omitted or value.kind == .derived;
}

fn allocatePresent(row_count: usize) ProjectionError![]u8 {
    const present = try abi_allocator.alloc(u8, row_count);
    @memset(present, 0);
    return present;
}

fn buildNumberColumn(model: *Model, name: []const u8, attribute_indices: []const ?u16) ProjectionError!void {
    const row_count = model.entity_indices.len;
    const present = try allocatePresent(row_count);
    errdefer abi_allocator.free(present);
    const values = try abi_allocator.alloc(f64, row_count);
    errdefer abi_allocator.free(values);
    @memset(values, 0);

    var projected = ProjectedValueIterator{ .model = model, .attribute_indices = attribute_indices };
    while (projected.next()) |item| {
        const value = item.projected.value orelse
            return projectionValueMismatch(model, item.entity_index, name);
        values[item.row] = switch (value.kind) {
            .real => value.real,
            .integer => @floatFromInt(value.integer),
            else => return projectionValueMismatch(model, item.entity_index, name),
        };
        if (!std.math.isFinite(values[item.row])) {
            setError(
                "attribute \"{s}\" on #{d} (entity index {d}) contains a real outside the f64 range",
                .{ name, model.idAt(item.entity_index), item.entity_index },
            );
            return error.IntegerRange;
        }
        present[item.row] = 1;
    }

    try model.column_storage.append(abi_allocator, .{
        .name = name,
        .present = present,
        .data = .{ .number = values },
    });
}

fn buildIntegerColumn(model: *Model, name: []const u8, attribute_indices: []const ?u16) ProjectionError!void {
    const row_count = model.entity_indices.len;
    const present = try allocatePresent(row_count);
    errdefer abi_allocator.free(present);
    const values = try abi_allocator.alloc(i64, row_count);
    errdefer abi_allocator.free(values);
    @memset(values, 0);

    var projected = ProjectedValueIterator{ .model = model, .attribute_indices = attribute_indices };
    while (projected.next()) |item| {
        const value = item.projected.value orelse
            return invalidIntegerProjection(model, item.entity_index, name, item.projected.raw);
        if (value.kind != .integer) {
            return projectionValueMismatch(model, item.entity_index, name);
        }
        values[item.row] = value.integer;
        present[item.row] = 1;
    }

    try model.column_storage.append(abi_allocator, .{
        .name = name,
        .present = present,
        .data = .{ .integer = values },
    });
}

fn invalidIntegerProjection(
    model: *const Model,
    entity_index: u32,
    name: []const u8,
    raw: []const u8,
) ProjectionError {
    _ = std.fmt.parseInt(i64, raw, 10) catch |err| {
        if (err == error.Overflow) {
            setError(
                "attribute \"{s}\" on #{d} (entity index {d}) contains an integer outside the i64 range",
                .{ name, model.idAt(entity_index), entity_index },
            );
            return error.IntegerRange;
        }
    };
    return projectionValueMismatch(model, entity_index, name);
}

fn buildRefColumn(model: *Model, name: []const u8, attribute_indices: []const ?u16) ProjectionError!void {
    const row_count = model.entity_indices.len;
    const present = try allocatePresent(row_count);
    errdefer abi_allocator.free(present);
    const express_ids = try abi_allocator.alloc(u64, row_count);
    errdefer abi_allocator.free(express_ids);
    const entity_indices = try abi_allocator.alloc(u32, row_count);
    errdefer abi_allocator.free(entity_indices);
    @memset(express_ids, 0);
    @memset(entity_indices, unresolved_entity_index);

    var projected = ProjectedValueIterator{ .model = model, .attribute_indices = attribute_indices };
    while (projected.next()) |item| {
        const value = item.projected.value orelse
            return projectionValueMismatch(model, item.entity_index, name);
        if (value.kind != .ref) {
            return projectionValueMismatch(model, item.entity_index, name);
        }
        express_ids[item.row] = value.ref;
        entity_indices[item.row] = model.indexOfExpressId(value.ref);
        present[item.row] = 1;
    }

    try model.column_storage.append(abi_allocator, .{
        .name = name,
        .present = present,
        .data = .{ .ref = .{
            .express_ids = express_ids,
            .entity_indices = entity_indices,
        } },
    });
}

fn projectionValueMismatch(
    model: *const Model,
    entity_index: u32,
    name: []const u8,
) ProjectionError {
    setError(
        "attribute \"{s}\" on {s} #{d} (entity index {d}) has a value incompatible with its generated scalar kind",
        .{
            name,
            model.schema.entityName(model.typeIdAt(entity_index)),
            model.idAt(entity_index),
            entity_index,
        },
    );
    return error.UnsupportedProjection;
}
