//! Lazy entity values, cursors and schema/type access exports.
//! Moved from src/slopifc/wasm_abi.zig.

const std = @import("std");
const lazy_value = @import("../parser/lazy_value.zig");
const step_string = @import("../parser/step_string.zig");
const step_binary = @import("../parser/step_binary.zig");
const Model = @import("model.zig").Model;
const Span = @import("types.zig").Span;
const ValueCursor = @import("types.zig").ValueCursor;
const ValueDescriptor = @import("types.zig").ValueDescriptor;
const borrowed = @import("memory.zig").borrowed;
const fail = @import("memory.zig").fail;
const is_wasm = @import("types.zig").is_wasm;
const misaligned = @import("memory.zig").misaligned;
const ok = @import("types.zig").ok;
const readable = @import("types.zig").readable;
const requireEntity = @import("model.zig").requireEntity;
const requireBaseModel = @import("model.zig").requireBaseModel;
const requireReadModel = @import("model.zig").requireReadModel;
const requireRawModel = @import("model.zig").requireRawModel;
const unresolved_entity_index = @import("types.zig").unresolved_entity_index;
const validSlice = @import("memory.zig").validSlice;
const validateOutput = @import("memory.zig").validateOutput;

/// A supplied Box representation is cheap to inspect and gives a better centre
/// than a family origin far from the shape. Bound this optional lookup.
fn boundingBoxCenter(file: *const @import("../parser/ifc_file.zig").IfcFile, product: @import("../parser/entity_instance.zig").EntityInstance) ?[3]f64 {
    const representation = file.refAt(product, 6) orelse return null;
    const reps = representation.listAt(2) orelse return null;
    for (reps[0..@min(reps.len, 16)]) |entry| {
        const rep = file.byId(entry.value.asRef() orelse continue) orelse continue;
        const items = rep.listAt(3) orelse continue;
        for (items[0..@min(items.len, 16)]) |value| {
            const item = file.byId(value.value.asRef() orelse continue) orelse continue;
            if (!item.isType("IFCBOUNDINGBOX")) continue;
            const corner = file.refAt(item, 0) orelse continue;
            if (!corner.isType("IFCCARTESIANPOINT")) continue;
            const coordinates = file.cartesianPointAt(corner.id) orelse continue;
            if (coordinates.n != 3) continue;
            var center: [3]f64 = undefined;
            var valid = true;
            for (0..3) |axis| {
                const point = coordinates.c[axis];
                const dimension = (item.valueAt(axis + 1) orelse {
                    valid = false;
                    break;
                }).asReal() orelse {
                    valid = false;
                    break;
                };
                center[axis] = point + dimension / 2;
                if (!std.math.isFinite(center[axis]) or dimension <= 0) {
                    valid = false;
                    break;
                }
            }
            if (valid) return center;
        }
    }
    return null;
}

/// Allocation-free, lazy placement query after render preparation. Output is
/// [valid, x, y, z], in render-output metres (Z-up, with model origin removed).
/// Unsupported/invalid placements return valid=0; never invent an origin.
pub export fn slopifc_wasm_product_anchor(handle: u32, express_id: u64, out: *align(1) [4]f64) i32 {
    if (validateOutput([4]f64, out, "out is not 8-byte aligned")) |status| return status;
    const model = switch (requireReadModel(handle, readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    out.* = .{ 0, 0, 0, 0 };
    const file = model.projection_file orelse return ok;
    const product = file.byId(express_id) orelse return ok;
    const placement_id = switch (file.productPlacementAttr(product)) {
        .ref_ => |id| id,
        else => return ok,
    };
    const placement = file.byId(placement_id) orelse return ok;
    if (!placement.isType("IFCLOCALPLACEMENT") and !placement.isType("IFCLINEARPLACEMENT")) return ok;
    var issues: @import("../geom/diagnostics.zig").Issues = .{};
    const matrix = @import("../geom/mapping.zig").productPlacementReported(file, product, &issues);
    if (issues.bits != 0) return ok;
    const scale = model.anchor_unit_scale orelse blk: {
        const resolved = @import("../units.zig").resolveLength(file).scale_to_metres;
        model.anchor_unit_scale = resolved;
        break :blk resolved;
    };
    const anchor = matrix.transformPoint(boundingBoxCenter(file, product) orelse .{ 0, 0, 0 });
    const origin = model.render_storage.model_origin;
    for (0..3) |axis| {
        const value = anchor[axis] * scale - (if (origin.len == 3) origin[axis] else 0);
        if (!std.math.isFinite(value)) return ok;
        out[axis + 1] = value;
    }
    out[0] = 1;
    return ok;
}

// ---------------------------------------------------------------------------
// Entity access. Legal while open and while sealed; allocation-free either way.
// ---------------------------------------------------------------------------

pub export fn slopifc_wasm_entity_index_for_express_id(
    handle: u32,
    express_id: u64,
    out: *align(1) u32,
) i32 {
    if (validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (@import("model.zig").requireDispatchedReadModel(handle, readable, slopifc_wasm_entity_index_for_express_id_overlay, slopifc_wasm_entity_index_for_express_id_Args{ .express_id = express_id, .out = out })) {
        .status => |status| return status,
        .model => |value| value,
    };
    const read = @import("base_reader.zig").BaseReader{ .model = model };
    out.* = read.indexOfExpressId(express_id);
    return ok;
}

const slopifc_wasm_entity_index_for_express_id_Args = struct { express_id: u64, out: *align(1) u32 };

inline fn slopifc_wasm_entity_index_for_express_id_overlay(read_model: *Model, args: slopifc_wasm_entity_index_for_express_id_Args) i32 {
    return @call(.never_inline, slopifc_wasm_entity_index_for_express_id_edited, .{ read_model, args.express_id, args.out });
}

fn slopifc_wasm_entity_index_for_express_id_edited(read_model: *Model, express_id: u64, out: *align(1) u32) i32 {
    const read = read_model;
    out.* = read.indexOfExpressId(express_id);
    return ok;
}

/// Dense index of the entity whose first attribute is the string `guid`.
///
/// A linear scan: IFC GUIDs are not indexed, and the alternative is a hash map
/// every model would pay for whether or not the host ever looks one up.
pub export fn slopifc_wasm_entity_index_for_guid(
    handle: u32,
    ptr: [*]const u8,
    len: u32,
    out: *align(1) u32,
) i32 {
    if (validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (requireRawModel(handle, readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    out.* = unresolved_entity_index;
    const guid = borrowed(ptr, len) orelse {
        return fail(.invalid_argument, "the guid span is empty", .{});
    };

    model.indexOfGuid(guid, out);
    return ok;
}

pub export fn slopifc_wasm_entity_is_live(
    handle: u32,
    entity_index: u32,
    out: *align(1) u32,
) i32 {
    if (validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (requireRawModel(handle, readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    out.* = @intFromBool(if (model.overlay != null)
        entity_index < model.slotHighWater() and model.isLive(entity_index)
    else
        entity_index < model.file.count());
    return ok;
}

pub export fn slopifc_wasm_entity_express_id(
    handle: u32,
    entity_index: u32,
    out: *align(1) u64,
) i32 {
    if (validateOutput(u64, out, "out is not 8-byte aligned")) |status| return status;
    const validated = switch (@import("model.zig").requireDispatchedEntity(handle, entity_index, readable, slopifc_wasm_entity_express_id_overlay, slopifc_wasm_entity_express_id_Args{ .entity_index = entity_index, .out = out })) {
        .status => |status| return status,
        .entity => |value| value,
    };
    const read = @import("base_reader.zig").BaseReader{ .model = validated.model };
    out.* = read.idAt(validated.index);
    return ok;
}

const slopifc_wasm_entity_express_id_Args = struct { entity_index: u32, out: *align(1) u64 };

inline fn slopifc_wasm_entity_express_id_overlay(read_model: *Model, args: slopifc_wasm_entity_express_id_Args) i32 {
    return @call(.never_inline, slopifc_wasm_entity_express_id_edited, .{ read_model, args.entity_index, args.out });
}

fn slopifc_wasm_entity_express_id_edited(read_model: *Model, entity_index: u32, out: *align(1) u64) i32 {
    const validated = .{ .model = read_model, .index = entity_index };
    const read = read_model;
    out.* = read.idAt(validated.index);
    return ok;
}

export fn slopifc_wasm_entity_type_id(
    handle: u32,
    entity_index: u32,
    out: *align(1) u32,
) i32 {
    if (validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const validated = switch (@import("model.zig").requireDispatchedEntity(handle, entity_index, readable, slopifc_wasm_entity_type_id_overlay, slopifc_wasm_entity_type_id_Args{ .entity_index = entity_index, .out = out })) {
        .status => |status| return status,
        .entity => |value| value,
    };
    const read = @import("base_reader.zig").BaseReader{ .model = validated.model };
    out.* = read.typeIdAt(validated.index);
    return ok;
}

const slopifc_wasm_entity_type_id_Args = struct { entity_index: u32, out: *align(1) u32 };

inline fn slopifc_wasm_entity_type_id_overlay(read_model: *Model, args: slopifc_wasm_entity_type_id_Args) i32 {
    return @call(.never_inline, slopifc_wasm_entity_type_id_edited, .{ read_model, args.entity_index, args.out });
}

fn slopifc_wasm_entity_type_id_edited(read_model: *Model, entity_index: u32, out: *align(1) u32) i32 {
    const validated = .{ .model = read_model, .index = entity_index };
    const read = read_model;
    out.* = read.typeIdAt(validated.index);
    return ok;
}

/// Verbatim source line of an entity. The host copies it; nothing here survives
/// a close.
pub export fn slopifc_wasm_entity_line(
    handle: u32,
    entity_index: u32,
    out: *align(1) Span,
) i32 {
    if (validateOutput(Span, out, "out is not 4-byte aligned")) |status| return status;
    const validated = switch (@import("model.zig").requireDispatchedEntity(handle, entity_index, readable, slopifc_wasm_entity_line_overlay, slopifc_wasm_entity_line_Args{ .entity_index = entity_index, .out = out })) {
        .status => |status| return status,
        .entity => |value| value,
    };
    const read = @import("base_reader.zig").BaseReader{ .model = validated.model };
    out.* = Span.of(read.recordAt(validated.index));
    return ok;
}

const slopifc_wasm_entity_line_Args = struct { entity_index: u32, out: *align(1) Span };

inline fn slopifc_wasm_entity_line_overlay(read_model: *Model, args: slopifc_wasm_entity_line_Args) i32 {
    return @call(.never_inline, slopifc_wasm_entity_line_edited, .{ read_model, args.entity_index, args.out });
}

fn slopifc_wasm_entity_line_edited(read_model: *Model, entity_index: u32, out: *align(1) Span) i32 {
    const validated = .{ .model = read_model, .index = entity_index };
    const read = read_model;
    out.* = Span.of(read.recordAt(validated.index));
    return ok;
}

pub export fn slopifc_wasm_entity_attribute_count(
    handle: u32,
    entity_index: u32,
    out: *align(1) u32,
) i32 {
    if (validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const validated = switch (@import("model.zig").requireDispatchedEntity(handle, entity_index, readable, slopifc_wasm_entity_attribute_count_overlay, slopifc_wasm_entity_attribute_count_Args{ .entity_index = entity_index, .out = out })) {
        .status => |status| return status,
        .entity => |value| value,
    };
    const read = @import("base_reader.zig").BaseReader{ .model = validated.model };
    out.* = read.attrCountAt(validated.index);
    return ok;
}

const slopifc_wasm_entity_attribute_count_Args = struct { entity_index: u32, out: *align(1) u32 };

inline fn slopifc_wasm_entity_attribute_count_overlay(read_model: *Model, args: slopifc_wasm_entity_attribute_count_Args) i32 {
    return @call(.never_inline, slopifc_wasm_entity_attribute_count_edited, .{ read_model, args.entity_index, args.out });
}

fn slopifc_wasm_entity_attribute_count_edited(read_model: *Model, entity_index: u32, out: *align(1) u32) i32 {
    const validated = .{ .model = read_model, .index = entity_index };
    const read = read_model;
    out.* = read.attrCountAt(validated.index);
    return ok;
}

/// Positional index of a named attribute, or the unresolved sentinel when the
/// name is unknown for that type.
pub export fn slopifc_wasm_attribute_index(
    handle: u32,
    type_id: u32,
    ptr: [*]const u8,
    len: u32,
    out: *align(1) u32,
) i32 {
    if (validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (requireRawModel(handle, readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    out.* = unresolved_entity_index;
    if (type_id >= model.file.typeIdCapacity()) {
        return fail(.invalid_argument, "unknown type id {d}", .{type_id});
    }
    const name = borrowed(ptr, len) orelse {
        return fail(.invalid_argument, "the attribute name span is empty", .{});
    };
    if (model.schema.attrIndex(@intCast(type_id), name)) |index| out.* = index;
    return ok;
}

/// Decode the value at `path` — attribute index first, then aggregate element
/// indices — into `out`. Allocation-free, so it stays legal after sealing.
pub export fn slopifc_wasm_entity_value(
    handle: u32,
    entity_index: u32,
    path_ptr: [*]align(1) const u32,
    path_len: u32,
    out: *align(1) ValueDescriptor,
) i32 {
    if (validateOutput(ValueDescriptor, out, "out is not aligned for ValueDescriptor")) |status| {
        return status;
    }
    if (misaligned(u32, path_ptr)) {
        return fail(.invalid_argument, "the value path is not 4-byte aligned", .{});
    }
    if (!validSlice(u32, path_ptr, path_len)) {
        return fail(.invalid_argument, "the value path is outside linear memory", .{});
    }
    const validated = switch (@import("model.zig").requireDispatchedEntity(handle, entity_index, readable, slopifc_wasm_entity_value_overlay, slopifc_wasm_entity_value_Args{ .entity_index = entity_index, .path_ptr = path_ptr, .path_len = path_len, .out = out })) {
        .status => |status| return status,
        .entity => |value| value,
    };
    const read = @import("base_reader.zig").BaseReader{ .model = validated.model };
    const model = validated.model;
    if (path_len == 0) {
        return fail(.invalid_argument, "the value path is empty", .{});
    }
    const path = path_ptr[0..path_len];

    const raw = read.attrAt(entity_index, path[0]) orelse {
        return fail(.range, "attribute {d} is out of range", .{path[0]});
    };
    var value = lazy_value.scan(raw) orelse {
        return fail(.range, "attribute {d} has no value", .{path[0]});
    };
    for (path[1..]) |step| {
        value = value.child(step) orelse {
            return fail(.range, "value path element {d} is out of range", .{step});
        };
    }

    out.* = describe(model, value);
    return ok;
}

const slopifc_wasm_entity_value_Args = struct { entity_index: u32, path_ptr: [*]align(1) const u32, path_len: u32, out: *align(1) ValueDescriptor };

inline fn slopifc_wasm_entity_value_overlay(read_model: *Model, args: slopifc_wasm_entity_value_Args) i32 {
    return @call(.never_inline, slopifc_wasm_entity_value_edited, .{ read_model, args.entity_index, args.path_ptr, args.path_len, args.out });
}

fn slopifc_wasm_entity_value_edited(read_model: *Model, entity_index: u32, path_ptr: [*]align(1) const u32, path_len: u32, out: *align(1) ValueDescriptor) i32 {
    const path = path_ptr[0..path_len];
    var bad_step: usize = undefined;
    const value = read_model.valueAt(entity_index, path, &bad_step) catch |err| return switch (err) {
        error.EmptyPath => fail(.invalid_argument, "the value path is empty", .{}),
        error.MissingAttribute => fail(.range, "attribute {d} is out of range", .{path[0]}),
        error.MissingValue => fail(.range, "attribute {d} has no value", .{path[0]}),
        error.MissingChild => fail(.range, "value path element {d} is out of range", .{path[bad_step]}),
    };
    out.* = describeEdited(read_model, value);
    return ok;
}

/// Kind of one attribute value, with its decoded text for strings and enums.
pub const EntityString = extern struct {
    kind: u32 = 0,
    text: Span = .{},
};

/// `slopifc_wasm_entity_value` for a one-element path, reduced to what a
/// string read needs: the kind, and text for strings and enums (borrowed until
/// the next ABI call). An unescaped STEP string skips the general value scan.
/// Errors match `slopifc_wasm_entity_value`.
pub export fn slopifc_wasm_entity_string(
    handle: u32,
    entity_index: u32,
    attribute_index: u32,
    out: *align(1) EntityString,
) i32 {
    if (validateOutput(EntityString, out, "out is not 4-byte aligned")) |status| return status;
    const validated = switch (@import("model.zig").requireDispatchedEntity(handle, entity_index, readable, entityStringOverlay, .{ .row = entity_index, .attribute = attribute_index, .out = out })) {
        .status => |status| return status,
        .entity => |value| value,
    };
    const read = @import("base_reader.zig").BaseReader{ .model = validated.model };
    const raw = read.attrAt(entity_index, attribute_index) orelse
        return fail(.range, "attribute {d} is out of range", .{attribute_index});
    if (plainString(raw)) |text| {
        out.* = .{ .kind = @backingInt(lazy_value.Kind.string), .text = Span.of(text) };
        return ok;
    }
    const value = lazy_value.scan(raw) orelse
        return fail(.range, "attribute {d} has no value", .{attribute_index});
    out.* = describeString(validated.model, value);
    return ok;
}

inline fn entityStringOverlay(model: *Model, args: anytype) i32 {
    return @call(.never_inline, entityStringEdited, .{ model, args.row, args.attribute, args.out });
}

fn entityStringEdited(model: *Model, row: u32, attribute: u32, out: *align(1) EntityString) i32 {
    const path = [_]u32{attribute};
    var bad_step: usize = undefined;
    const value = model.valueAt(row, &path, &bad_step) catch |err| return switch (err) {
        error.EmptyPath, error.MissingChild => unreachable,
        error.MissingAttribute => fail(.range, "attribute {d} is out of range", .{attribute}),
        error.MissingValue => fail(.range, "attribute {d} has no value", .{attribute}),
    };
    out.* = describeString(model, value);
    return ok;
}

fn describeString(model: *const Model, value: lazy_value.Value) EntityString {
    return .{
        .kind = @backingInt(value.kind),
        .text = switch (value.kind) {
            .string, .enum_ => Span.of(decodeText(model, value.payload)),
            else => .{},
        },
    };
}

pub export fn slopifc_wasm_value_cursor(
    handle: u32,
    entity_index: u32,
    attribute_index: u32,
    out: *align(1) ValueCursor,
) i32 {
    if (validateOutput(ValueCursor, out, "invalid value cursor output")) |status| return status;
    const validated = switch (@import("model.zig").requireDispatchedEntity(handle, entity_index, readable, valueCursorOverlay, .{ .row = entity_index, .attribute = attribute_index, .out = out })) {
        .status => |s| return s,
        .entity => |entity| entity,
    };
    const raw = validated.model.file.attrAt(entity_index, attribute_index) orelse
        return fail(.range, "attribute {d} is out of range", .{attribute_index});
    const offset = @intFromPtr(raw.ptr) - @intFromPtr(validated.model.source().ptr);
    out.* = .{ .offset = @intCast(offset), .end = @intCast(offset + raw.len), .generation = @import("model.zig").open_generation };
    return ok;
}

inline fn valueCursorOverlay(model: *Model, args: anytype) i32 {
    return @call(.never_inline, valueCursorEdited, .{ model, args.row, args.attribute, args.out });
}
fn valueCursorEdited(model: *Model, row: u32, attribute: u32, out: *align(1) ValueCursor) i32 {
    const raw = model.attrAt(row, attribute) orelse return fail(.range, "attribute {d} is out of range", .{attribute});
    const overlay = model.overlay.?;
    const entry = overlay.state(model.editBase(), row).record;
    const region: u32 = switch (entry.handle) {
        .base => 0,
        .arena => |h| h.chunk + 1,
    };
    const backing = switch (entry.handle) {
        .base => model.source(),
        .arena => |h| overlay.arena.chunks.items[h.chunk].bytes,
    };
    const offset = @intFromPtr(raw.ptr) - @intFromPtr(backing.ptr);
    out.* = .{ .offset = @intCast(offset), .end = @intCast(offset + raw.len), .region = region, .generation = @import("model.zig").open_generation, .revision = overlay.revision };
    return ok;
}

/// Emit one token and advance a region-relative cursor. Kinds 10, 11 and 12
/// mean close aggregate, comma and end of stream. Container child_count is 0.
/// The host checks aggregate structure; no subtree is rescanned or counted.
pub export fn slopifc_wasm_value_next(
    handle: u32,
    cursor: *align(1) ValueCursor,
    out: *align(1) ValueDescriptor,
) i32 {
    if (validateOutput(ValueCursor, cursor, "invalid value cursor")) |status| return status;
    if (validateOutput(ValueDescriptor, out, "invalid value token output")) |status| return status;
    // This runs once per token. Keep handle/state admission inline instead of
    // materializing ModelValidation through a call and stack return slot.
    const model = switch (@call(.always_inline, requireRawModel, .{ handle, readable })) {
        .status => |s| return s,
        .model => |m| m,
    };
    // Keep in sync with requireDispatchedReadModel (model.zig): this inlines its
    // overlay dispatch for the per-token hot path.
    if (model.overlay != null) return @call(.never_inline, valueNextEdited, .{ model, cursor, out });
    // Read the adjacent region/generation words together: the immutable path
    // expects region zero and this instance's generation, with revision zero.
    const region_generation: *align(1) const u64 = @ptrCast(&cursor.region);
    const expected = @as(u64, @import("model.zig").open_generation) << 32;
    if (((region_generation.* ^ expected) | cursor.revision) != 0) return invalidBaseCursor(cursor);
    if (cursor.offset > cursor.end or cursor.end > model.source().len)
        return fail(.range, "value cursor is outside source", .{});
    var tokenizer = @import("../parser/step_tokenizer.zig").LazyTokenizer.init(model.source()[0..cursor.end]);
    tokenizer.pos = cursor.offset;
    const start = tokenizer.pos;
    const token = tokenizer.next() catch return fail(.parse, "invalid value token", .{});
    const descriptor: ValueDescriptor = switch (token) {
        .l_paren => .{ .kind = @backingInt(lazy_value.Kind.list) },
        .r_paren => .{ .kind = 10 },
        .comma => .{ .kind = 11 },
        .eof => .{ .kind = 12 },
        .keyword => |name| blk: {
            const open = tokenizer.next() catch return fail(.parse, "invalid typed value", .{});
            if (open != .l_paren) return fail(.parse, "typed value has no opening parenthesis", .{});
            break :blk .{ .kind = @backingInt(lazy_value.Kind.typed), .text = Span.of(name) };
        },
        else => blk: {
            const value = lazy_value.scan(model.source()[start..tokenizer.pos]) orelse
                return fail(.parse, "invalid scalar value", .{});
            break :blk describe(model, value);
        },
    };
    cursor.offset = @intCast(tokenizer.pos);
    out.* = descriptor;
    return ok;
}

noinline fn staleCursor() i32 {
    return fail(.invalid_state, "value cursor is stale", .{});
}
noinline fn invalidBaseCursor(cursor: *align(1) const ValueCursor) i32 {
    if (cursor.generation != @import("model.zig").open_generation) return staleCursor();
    return fail(.range, "invalid base value cursor region or revision", .{});
}
fn valueNextEdited(model: *Model, cursor: *align(1) ValueCursor, out: *align(1) ValueDescriptor) i32 {
    const overlay = model.overlay.?;
    if (cursor.generation != @import("model.zig").open_generation) return staleCursor();
    if (cursor.revision != overlay.revision) return fail(.invalid_state, "value cursor revision is stale", .{});
    const source = if (cursor.region == 0) model.source() else blk: {
        const chunk_index = cursor.region - 1;
        if (chunk_index >= overlay.arena.chunks.items.len) return fail(.range, "invalid value cursor region", .{});
        const chunk = overlay.arena.chunks.items[chunk_index];
        if (chunk.free) return fail(.range, "inactive value cursor region", .{});
        break :blk chunk.bytes[0..chunk.used];
    };
    if (cursor.offset > cursor.end or cursor.end > source.len) return fail(.range, "value cursor is outside region", .{});
    var tokenizer = @import("../parser/step_tokenizer.zig").LazyTokenizer.init(source[0..cursor.end]);
    tokenizer.pos = cursor.offset;
    const start = tokenizer.pos;
    const token = tokenizer.next() catch return fail(.parse, "invalid value token", .{});
    out.* = switch (token) {
        .l_paren => .{ .kind = @backingInt(lazy_value.Kind.list) },
        .r_paren => .{ .kind = 10 },
        .comma => .{ .kind = 11 },
        .eof => .{ .kind = 12 },
        .keyword => |name| blk: {
            const open = tokenizer.next() catch return fail(.parse, "invalid typed value", .{});
            if (open != .l_paren) return fail(.parse, "typed value has no opening parenthesis", .{});
            break :blk .{ .kind = @backingInt(lazy_value.Kind.typed), .text = Span.of(name) };
        },
        else => blk: {
            const value = lazy_value.scan(source[start..tokenizer.pos]) orelse return fail(.parse, "invalid scalar value", .{});
            break :blk describeEdited(model, value);
        },
    };
    cursor.offset = @intCast(tokenizer.pos);
    return ok;
}

fn describe(model: *const Model, value: lazy_value.Value) ValueDescriptor {
    var out = ValueDescriptor{ .kind = @backingInt(value.kind) };
    switch (value.kind) {
        .omitted, .derived => {},
        .integer => out.integer = value.integer,
        .real => out.real = value.real,
        .string, .enum_ => out.text = Span.of(decodeText(model, value.payload)),
        .ref => {
            out.express_id = value.ref;
            out.entity_index = model.baseIndexOfExpressId(value.ref);
        },
        .list, .typed => {
            if (value.kind == .typed) out.text = Span.of(value.payload);
            // The base descriptor kept this scan inline before adding the
            // overlay descriptor caller. Preserve that allocation-free path.
            if (@call(.always_inline, smallFlatAggregate, .{value})) |flat| {
                out.flags = 1;
                out.child_count = flat.count;
                if (flat.type_name) |name| out.text = Span.of(name);
            } else out.child_count = value.childCount();
        },
        .binary => {
            const decoded = step_binary.decodeInto(value.text, model.text_buf) catch &.{};
            out.text = Span.of(decoded);
            out.bit_length = value.bit_length;
        },
    }
    return out;
}

fn describeEdited(model: *const Model, value: lazy_value.Value) ValueDescriptor {
    var out = ValueDescriptor{ .kind = @backingInt(value.kind) };
    switch (value.kind) {
        .omitted, .derived => {},
        .integer => out.integer = value.integer,
        .real => out.real = value.real,
        .string, .enum_ => out.text = Span.of(decodeText(model, value.payload)),
        .ref => {
            out.express_id = value.ref;
            out.entity_index = model.indexOfExpressId(value.ref);
        },
        .list, .typed => {
            if (value.kind == .typed) out.text = Span.of(value.payload);
            if (smallFlatAggregate(value)) |flat| {
                out.flags = 1;
                out.child_count = flat.count;
                if (flat.type_name) |name| out.text = Span.of(name);
            } else out.child_count = value.childCount();
        },
        .binary => {
            const decoded = step_binary.decodeInto(value.text, model.text_buf) catch &.{};
            out.text = Span.of(decoded);
            out.bit_length = value.bit_length;
        },
    }
    return out;
}

/// Permit the cheap path only after validating the entire bounded flat value.
/// Immediate child count alone would also admit arbitrarily deep subtrees.
pub fn smallFlatAggregate(value: lazy_value.Value) ?struct { count: u32, type_name: ?[]const u8 } {
    if (value.text.len > 512) return null;
    // Legacy child lookup trims trailing comments backwards and cannot safely
    // handle a comment containing another /*. Keep comments on the cursor path.
    if (std.mem.indexOf(u8, value.text, "/*") != null) return null;
    var tokenizer = @import("../parser/step_tokenizer.zig").LazyTokenizer.init(value.text);
    var type_name: ?[]const u8 = null;
    if (value.kind == .typed) {
        const name = tokenizer.next() catch return null;
        if (name != .keyword) return null;
        type_name = name.keyword;
    }
    if ((tokenizer.next() catch return null) != .l_paren) return null;
    var count: u32 = 0;
    var token = tokenizer.next() catch return null;
    if (token != .r_paren) {
        while (true) {
            switch (token) {
                .omitted, .asterisk, .integer, .real, .string, .enum_, .ref_, .binary => {},
                else => return null,
            }
            count += 1;
            if (count > 16) return null;
            const separator = tokenizer.next() catch return null;
            if (separator == .r_paren) break;
            if (separator != .comma) return null;
            token = tokenizer.next() catch return null;
        }
    }
    if ((tokenizer.next() catch return null) != .eof) return null;
    return .{ .count = count, .type_name = type_name };
}

/// Borrow `payload` straight from the source when it holds no STEP escapes,
/// otherwise decode it into the shared text scratch. Either way the result is
/// only guaranteed until the next ABI call.
pub fn decodeText(model: *const Model, payload: []const u8) []const u8 {
    if (!step_string.needsDecoding(payload)) return payload;
    return lazy_value.decodeString(payload, model.text_buf);
}

/// Text of an unescaped quoted STEP string: `'...'` with no quote or
/// backslash inside. `lazy_value.scan` reads such a token as exactly this
/// string and `decodeText` returns it unchanged, so callers may skip both.
/// Null for any other token; callers then scan and decode it.
pub fn plainString(raw: []const u8) ?[]const u8 {
    if (raw.len < 2 or raw[0] != '\'' or raw[raw.len - 1] != '\'') return null;
    const text = raw[1 .. raw.len - 1];
    return if (step_string.needsDecoding(text)) null else text;
}

// ---------------------------------------------------------------------------
// Schema IDs include abstract supertypes. Model-local opaque IDs follow them.
// ---------------------------------------------------------------------------

pub export fn slopifc_wasm_type_count(handle: u32, out: *align(1) u32) i32 {
    if (validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (requireRawModel(handle, readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    out.* = @intCast(model.file.typeIdCapacity());
    return ok;
}

pub export fn slopifc_wasm_type_name(handle: u32, type_id: u32, out: *align(1) Span) i32 {
    if (validateOutput(Span, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (requireRawModel(handle, readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (type_id >= model.schema.entityCount()) {
        const opaque_name = if (std.math.cast(u16, type_id)) |id| model.file.opaqueTypeName(id) else null;
        out.* = Span.of(opaque_name orelse return fail(.invalid_argument, "unknown type id {d}", .{type_id}));
        return ok;
    }
    const name = model.schema.entityName(@intCast(type_id));
    if (is_wasm) {
        out.* = Span.of(name);
    } else {
        @memcpy(model.text_buf[0..name.len], name);
        out.* = Span.of(model.text_buf[0..name.len]);
    }
    return ok;
}

pub export fn slopifc_wasm_type_instance_count(
    handle: u32,
    type_id: u32,
    out: *align(1) u32,
) i32 {
    if (validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (@import("model.zig").requireDispatchedReadModel(handle, readable, slopifc_wasm_type_instance_count_overlay, slopifc_wasm_type_instance_count_Args{ .type_id = type_id, .out = out })) {
        .status => |status| return status,
        .model => |value| value,
    };
    const read = @import("base_reader.zig").BaseReader{ .model = model };
    if (type_id >= model.file.typeIdCapacity()) {
        return fail(.invalid_argument, "unknown type id {d}", .{type_id});
    }
    out.* = read.typeInstanceCount(type_id);
    return ok;
}

const slopifc_wasm_type_instance_count_Args = struct { type_id: u32, out: *align(1) u32 };

inline fn slopifc_wasm_type_instance_count_overlay(read_model: *Model, args: slopifc_wasm_type_instance_count_Args) i32 {
    return @call(.never_inline, slopifc_wasm_type_instance_count_edited, .{ read_model, args.type_id, args.out });
}

fn slopifc_wasm_type_instance_count_edited(read_model: *Model, type_id: u32, out: *align(1) u32) i32 {
    const model = read_model;
    const read = read_model;
    if (type_id >= model.file.typeIdCapacity()) {
        return fail(.invalid_argument, "unknown type id {d}", .{type_id});
    }
    out.* = read.typeInstanceCount(type_id);
    return ok;
}

/// Whether one generated schema type is the same as, or a subtype of, another.
pub export fn slopifc_wasm_type_is_a(
    handle: u32,
    instance_type_id: u32,
    query_type_id: u32,
    out: *align(1) u32,
) i32 {
    if (validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (requireRawModel(handle, readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (instance_type_id >= model.schema.entityCount() or
        query_type_id >= model.schema.entityCount())
    {
        if (instance_type_id >= model.file.typeIdCapacity() or query_type_id >= model.file.typeIdCapacity())
            return fail(.invalid_argument, "invalid type id", .{});
        out.* = @intFromBool(instance_type_id == query_type_id);
        return ok;
    }
    out.* = @intFromBool(model.schema.isA(
        @intCast(instance_type_id),
        @intCast(query_type_id),
    ));
    return ok;
}

pub export fn slopifc_wasm_type_id_for_name(
    handle: u32,
    ptr: [*]const u8,
    len: u32,
    out: *align(1) u32,
) i32 {
    if (validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (requireRawModel(handle, readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    out.* = unresolved_entity_index;
    const name = borrowed(ptr, len) orelse {
        return fail(.invalid_argument, "the type name span is empty", .{});
    };
    if (model.schema.entityIndex(name) orelse model.file.opaqueTypeIndex(name)) |type_id| out.* = type_id;
    return ok;
}

/// First entity at or after `from_index` whose type is exactly `type_id`.
pub export fn slopifc_wasm_next_entity_of_type(
    handle: u32,
    type_id: u32,
    from_index: u32,
    out: *align(1) u32,
) i32 {
    if (validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (@import("model.zig").requireDispatchedReadModel(handle, readable, slopifc_wasm_next_entity_of_type_overlay, slopifc_wasm_next_entity_of_type_Args{ .type_id = type_id, .from_index = from_index, .out = out })) {
        .status => |status| return status,
        .model => |value| value,
    };
    const read = @import("base_reader.zig").BaseReader{ .model = model };
    out.* = unresolved_entity_index;
    read.nextOfType(type_id, from_index, out);
    return ok;
}

const slopifc_wasm_next_entity_of_type_Args = struct { type_id: u32, from_index: u32, out: *align(1) u32 };

inline fn slopifc_wasm_next_entity_of_type_overlay(read_model: *Model, args: slopifc_wasm_next_entity_of_type_Args) i32 {
    return @call(.never_inline, slopifc_wasm_next_entity_of_type_edited, .{ read_model, args.type_id, args.from_index, args.out });
}

fn slopifc_wasm_next_entity_of_type_edited(read_model: *Model, type_id: u32, from_index: u32, out: *align(1) u32) i32 {
    const read = read_model;
    out.* = unresolved_entity_index;
    read.nextOfType(type_id, from_index, out);
    return ok;
}

pub export fn slopifc_wasm_type_selection_count(
    handle: u32,
    type_id: u32,
    include_subtypes: u32,
    out: *align(1) u32,
) i32 {
    if (validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (@import("model.zig").requireDispatchedReadModel(handle, readable, slopifc_wasm_type_selection_count_overlay, slopifc_wasm_type_selection_count_Args{ .type_id = type_id, .include_subtypes = include_subtypes, .out = out })) {
        .status => |status| return status,
        .model => |value| value,
    };
    const read = @import("base_reader.zig").BaseReader{ .model = model };
    if (type_id >= model.schema.entityCount() or include_subtypes > 1) {
        return opaqueSelectionCount(model, type_id, include_subtypes, out);
    }
    const wanted: u16 = @intCast(type_id);
    out.* = read.typeSelectionCount(wanted, include_subtypes == 1);
    return ok;
}

const slopifc_wasm_type_selection_count_Args = struct { type_id: u32, include_subtypes: u32, out: *align(1) u32 };

inline fn slopifc_wasm_type_selection_count_overlay(read_model: *Model, args: slopifc_wasm_type_selection_count_Args) i32 {
    return @call(.never_inline, slopifc_wasm_type_selection_count_edited, .{ read_model, args.type_id, args.include_subtypes, args.out });
}

fn slopifc_wasm_type_selection_count_edited(read_model: *Model, type_id: u32, include_subtypes: u32, out: *align(1) u32) i32 {
    const model = read_model;
    const read = read_model;
    if (type_id >= model.schema.entityCount() or include_subtypes > 1) {
        return opaqueSelectionCount(model, type_id, include_subtypes, out);
    }
    const wanted: u16 = @intCast(type_id);
    out.* = read.typeSelectionCount(wanted, include_subtypes == 1);
    return ok;
}

noinline fn unsupportedSubtypeSchema(model: *const Model) i32 {
    @branchHint(.cold);
    var buf: [260]u8 = undefined;
    const shown = @import("../parser/record_store.zig").sanitizeSchemaName(&buf, model.file.schema());
    return fail(.invalid_argument, "unsupported IFC schema \"{s}\": subtype queries need a supported schema; query exact types instead", .{shown});
}

// Opaque types have no schema hierarchy and their membership is immutable.
noinline fn opaqueSelectionCount(model: *const Model, type_id: u32, include_subtypes: u32, out: *align(1) u32) i32 {
    @branchHint(.cold);
    if (include_subtypes > 1)
        return fail(.invalid_argument, "invalid type selection", .{});
    if (include_subtypes == 1 and model.schema.bound == null)
        return unsupportedSubtypeSchema(model);
    if (type_id >= model.file.typeIdCapacity())
        return fail(.invalid_argument, "invalid type selection", .{});
    out.* = model.file.type_counts[type_id];
    return ok;
}

// Keep new refusal formatting outside the legacy fill loop's hot function.
noinline fn selectionCountMismatch() i32 {
    @branchHint(.cold);
    return fail(.invalid_state, "type selection count disagrees with live rows", .{});
}

/// Bulk counterpart to next_entity_matching_type; caller sizes with selection_count.
pub export fn slopifc_wasm_type_selection_ids(handle: u32, type_id: u32, include_subtypes: u32, out: ?[*]align(1) u64, capacity: u32) i32 {
    const model = switch (@import("model.zig").requireDispatchedReadModel(handle, readable, slopifc_wasm_type_selection_ids_overlay, slopifc_wasm_type_selection_ids_Args{ .type_id = type_id, .include_subtypes = include_subtypes, .out = out, .capacity = capacity })) {
        .status => |status| return status,
        .model => |value| value,
    };
    const read = @import("base_reader.zig").BaseReader{ .model = model };
    if (include_subtypes > 1)
        return fail(.invalid_argument, "invalid type selection", .{});
    if (include_subtypes == 1 and model.schema.bound == null)
        return unsupportedSubtypeSchema(model);
    if (type_id >= model.file.typeIdCapacity())
        return fail(.invalid_argument, "invalid type selection", .{});
    const wanted: u16 = @intCast(type_id);
    const count = read.typeSelectionCount(wanted, include_subtypes == 1 and type_id < model.schema.entityCount());
    if (capacity < count) return fail(.range, "type selection buffer is too small", .{});
    if (count == 0) return ok;
    const ptr = out orelse return fail(.invalid_argument, "null type selection output", .{});
    if (@intFromPtr(ptr) % @alignOf(u64) != 0 or !validSlice(u64, ptr, count))
        return fail(.invalid_argument, "invalid type selection output", .{});
    read.typeSelectionIds(wanted, include_subtypes, ptr);
    return ok;
}

const slopifc_wasm_type_selection_ids_Args = struct { type_id: u32, include_subtypes: u32, out: ?[*]align(1) u64, capacity: u32 };

inline fn slopifc_wasm_type_selection_ids_overlay(read_model: *Model, args: slopifc_wasm_type_selection_ids_Args) i32 {
    return @call(.never_inline, slopifc_wasm_type_selection_ids_edited, .{ read_model, args.type_id, args.include_subtypes, args.out, args.capacity });
}

fn slopifc_wasm_type_selection_ids_edited(read_model: *Model, type_id: u32, include_subtypes: u32, out: ?[*]align(1) u64, capacity: u32) i32 {
    const model = read_model;
    const read = read_model;
    if (include_subtypes > 1)
        return fail(.invalid_argument, "invalid type selection", .{});
    if (include_subtypes == 1 and model.schema.bound == null)
        return unsupportedSubtypeSchema(model);
    if (type_id >= model.file.typeIdCapacity())
        return fail(.invalid_argument, "invalid type selection", .{});
    const wanted: u16 = @intCast(type_id);
    const count = read.typeSelectionCount(wanted, include_subtypes == 1 and type_id < model.schema.entityCount());
    if (capacity < count) return fail(.range, "type selection buffer is too small", .{});
    if (count == 0) return ok;
    const ptr = out orelse return fail(.invalid_argument, "null type selection output", .{});
    if (@intFromPtr(ptr) % @alignOf(u64) != 0 or !validSlice(u64, ptr, count))
        return fail(.invalid_argument, "invalid type selection output", .{});
    if (!read.typeSelectionIds(wanted, include_subtypes, ptr[0..count]))
        return selectionCountMismatch();
    return ok;
}

pub export fn slopifc_wasm_next_entity_matching_type(
    handle: u32,
    type_id: u32,
    include_subtypes: u32,
    from_index: u32,
    out: *align(1) u32,
) i32 {
    if (validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (@import("model.zig").requireDispatchedReadModel(handle, readable, slopifc_wasm_next_entity_matching_type_overlay, slopifc_wasm_next_entity_matching_type_Args{ .type_id = type_id, .include_subtypes = include_subtypes, .from_index = from_index, .out = out })) {
        .status => |status| return status,
        .model => |value| value,
    };
    const read = @import("base_reader.zig").BaseReader{ .model = model };
    out.* = unresolved_entity_index;
    if (type_id >= model.schema.entityCount() or include_subtypes > 1) {
        return nextOpaqueMatch(model, type_id, include_subtypes, from_index, out);
    }
    const wanted: u16 = @intCast(type_id);
    read.nextMatchingType(wanted, include_subtypes, from_index, out);
    return ok;
}

const slopifc_wasm_next_entity_matching_type_Args = struct { type_id: u32, include_subtypes: u32, from_index: u32, out: *align(1) u32 };

inline fn slopifc_wasm_next_entity_matching_type_overlay(read_model: *Model, args: slopifc_wasm_next_entity_matching_type_Args) i32 {
    return @call(.never_inline, slopifc_wasm_next_entity_matching_type_edited, .{ read_model, args.type_id, args.include_subtypes, args.from_index, args.out });
}

fn slopifc_wasm_next_entity_matching_type_edited(read_model: *Model, type_id: u32, include_subtypes: u32, from_index: u32, out: *align(1) u32) i32 {
    const model = read_model;
    const read = read_model;
    out.* = unresolved_entity_index;
    if (type_id >= model.schema.entityCount() or include_subtypes > 1) {
        return nextOpaqueMatch(model, type_id, include_subtypes, from_index, out);
    }
    const wanted: u16 = @intCast(type_id);
    read.nextMatchingType(wanted, include_subtypes, from_index, out);
    return ok;
}

/// Borrowed row columns of the unedited base model, for host-built indices.
/// `type_ids` is the u16 type ID of each row; `express_ids` is the u32 Express
/// ID of each row, or absent when the file needs u64 IDs. Both are absent and
/// `available` is 0 while an edit overlay exists. Allocation-free; the views
/// are valid until linear memory grows or the model closes.
pub const BaseRows = extern struct {
    available: u32 = 0,
    type_ids: Span = .{},
    express_ids: Span = .{},
};

pub export fn slopifc_wasm_base_rows(handle: u32, out: *align(1) BaseRows) i32 {
    if (validateOutput(BaseRows, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (requireRawModel(handle, readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    out.* = .{};
    if (model.overlay != null) return ok;
    out.* = .{
        .available = 1,
        .type_ids = Span.ofSlice(u16, model.entity_type_ids),
        .express_ids = switch (model.file.express_ids) {
            .u32 => |ids| Span.ofSlice(u32, ids),
            .u64 => .{},
        },
    };
    return ok;
}

noinline fn nextOpaqueMatch(model: *Model, type_id: u32, include_subtypes: u32, from_index: u32, out: *align(1) u32) i32 {
    @branchHint(.cold);
    if (include_subtypes > 1)
        return fail(.invalid_argument, "invalid type selection", .{});
    if (include_subtypes == 1 and model.schema.bound == null)
        return unsupportedSubtypeSchema(model);
    if (type_id >= model.file.typeIdCapacity())
        return fail(.invalid_argument, "invalid type selection", .{});
    const read = @import("base_reader.zig").BaseReader{ .model = model };
    read.nextOfType(type_id, from_index, out);
    return ok;
}
