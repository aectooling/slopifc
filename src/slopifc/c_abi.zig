//! Parser ABI for Python and versioned language-neutral geometry exports.
//!
//! Parser exports are private to the Python wheel; geometry exports use ABI v1.
//! `slopifc_close` frees the file and all
//! internal storage; entities and descriptor text are borrowed views that
//! require the file handle. Returned standalone strings are malloc'd except
//! `slopifc_last_error` (thread-local, do not free). Lookups use 0 as not-found.

const std = @import("std");

// The .NET root also imports this root, so both ship the same edit exports.
comptime {
    _ = @import("native_edit_abi.zig");
}

const parser = @import("parser/parser.zig");
const entity_mod = @import("parser/entity_instance.zig");
const IfcFile = parser.IfcFile;
const EntityInstance = entity_mod.EntityInstance;
const ArgumentValue = entity_mod.ArgumentValue;
const parse_error = @import("parser/error.zig");
const fallbackAttrName = @import("schema/attribute_names.zig").attrName;
const Schema = @import("schema/metadata.zig").Schema;

const c_allocator = std.heap.c_allocator;
const abi_allocator = c_allocator;

threadlocal var last_err_buf: [1024]u8 = undefined;
threadlocal var last_err_len: usize = 0;

pub fn setLastError(comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.bufPrint(last_err_buf[0 .. last_err_buf.len - 1], fmt, args) catch {
        last_err_buf[0] = '(';
        last_err_buf[1] = '?';
        last_err_buf[2] = ')';
        last_err_len = 3;
        return;
    };
    last_err_len = msg.len;
}

fn setParserError(err: parse_error.Error) void {
    setLastError("{s}", .{parse_error.describe(err)});
}

/// Non-null strings, including empty strings, are owned. Null reports OOM.
fn cDup(allocator: std.mem.Allocator, s: []const u8) ?[*:0]u8 {
    const buf = allocator.allocSentinel(u8, s.len, 0) catch {
        setLastError("OutOfMemory", .{});
        return null;
    };
    @memcpy(buf, s);
    return buf.ptr;
}

/// Stable kind discriminator for `slopifc_entity_query_value`.
const KIND: struct {
    omitted: u8,
    derived: u8,
    integer: u8,
    real: u8,
    string: u8,
    enum_: u8,
    ref_: u8,
    list: u8,
    typed_wrapper: u8,
    binary: u8,
} = .{
    .omitted = 0,
    .derived = 1,
    .integer = 2,
    .real = 3,
    .string = 4,
    .enum_ = 5,
    .ref_ = 6,
    .list = 7,
    .typed_wrapper = 8,
    .binary = 9,
};

/// Caller-owned result for one value path. Text points into the open file.
pub const ValueDescriptor = extern struct {
    kind: u8,
    reserved: [7]u8,
    child_count: u64,
    integer: i64,
    real: f64,
    text_ptr: ?[*]const u8,
    text_len: usize,
    ref_id: u64,
    binary_ptr: ?[*]const u8,
    binary_len: usize,
    bit_length: u64,
};

const VALUE_STATUS = struct {
    const ok: u8 = 0;
    const null_file: u8 = 1;
    const entity_not_found: u8 = 2;
    const empty_path: u8 = 3;
    const invalid_attribute: u8 = 4;
    const not_a_collection: u8 = 5;
    const child_out_of_range: u8 = 6;
    const null_output: u8 = 7;
};

comptime {
    _ = @import("semantic/native.zig");
    _ = @import("semantic/table_abi.zig");
    _ = @import("analytic/native.zig");
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(ValueDescriptor) == 80);
        std.debug.assert(@offsetOf(ValueDescriptor, "kind") == 0);
        std.debug.assert(@offsetOf(ValueDescriptor, "child_count") == 8);
        std.debug.assert(@offsetOf(ValueDescriptor, "integer") == 16);
        std.debug.assert(@offsetOf(ValueDescriptor, "real") == 24);
        std.debug.assert(@offsetOf(ValueDescriptor, "text_ptr") == 32);
        std.debug.assert(@offsetOf(ValueDescriptor, "text_len") == 40);
        std.debug.assert(@offsetOf(ValueDescriptor, "ref_id") == 48);
        std.debug.assert(@offsetOf(ValueDescriptor, "binary_ptr") == 56);
        std.debug.assert(@offsetOf(ValueDescriptor, "binary_len") == 64);
        std.debug.assert(@offsetOf(ValueDescriptor, "bit_length") == 72);
    }
}

pub export fn slopifc_version() [*:0]const u8 {
    return "slopifc 0.2.3";
}

pub export fn slopifc_c_abi_version() u32 {
    return 6;
}

/// Copies `data`; caller may free immediately.
pub export fn slopifc_open_bytes(data: [*]const u8, len: usize) ?*IfcFile {
    return openFromBytes("<memory>", data[0..len]);
}

/// Private binding transfer buffer. Free with source_free unless passed to
/// open_owned_source, which consumes the allocation on success AND failure.
pub export fn slopifc_source_alloc(len: usize, out: ?*?[*]u8) void {
    const source = out orelse {
        setLastError("null source output", .{});
        return;
    };
    source.* = null;
    const data = abi_allocator.alloc(u8, len) catch {
        setLastError("source allocation failed", .{});
        return;
    };
    source.* = data.ptr;
}

pub export fn slopifc_source_free(data: ?[*]u8, len: usize) void {
    if (data) |ptr| abi_allocator.free(ptr[0..len]);
}

/// Clear the caller's source holder when consuming it and publish the handle
/// before returning. Pending Python signals cannot lose either allocation.
pub export fn slopifc_open_owned_source(source: ?*?[*]u8, len: usize, out: ?*?*IfcFile) void {
    if (out) |handle| handle.* = null;
    const input = source orelse {
        setLastError("null source holder", .{});
        return;
    };
    const data = input.* orelse {
        setLastError("null source allocation", .{});
        return;
    };
    input.* = null;
    const handle = out orelse {
        abi_allocator.free(data[0..len]);
        setLastError("null file output", .{});
        return;
    };
    handle.* = openOwnedSource(abi_allocator, data[0..len]) catch |err| {
        if (err == error.OutOfMemory) {
            setLastError("slopifc_open: out of memory", .{});
        } else {
            setParserError(err);
        }
        return;
    };
}

fn openOwnedSource(allocator: std.mem.Allocator, data: []u8) parse_error.Error!*IfcFile {
    const file = allocator.create(IfcFile) catch {
        allocator.free(data);
        return error.OutOfMemory;
    };
    file.* = IfcFile.init(allocator, "");
    errdefer destroyFile(allocator, file);
    try file.loadFromOwnedSource(data);
    file.source_name = try file.arena.allocator().dupe(u8, "<memory>");
    return file;
}

fn openFromBytes(source_name: []const u8, data: []const u8) ?*IfcFile {
    return openCopiedSource(abi_allocator, source_name, data) catch null;
}

fn openCopiedSource(allocator: std.mem.Allocator, source_name: []const u8, data: []const u8) parse_error.Error!*IfcFile {
    const file = allocator.create(IfcFile) catch {
        setLastError("slopifc_open: out of memory", .{});
        return error.OutOfMemory;
    };
    file.* = IfcFile.init(allocator, source_name);
    errdefer destroyFile(allocator, file);
    file.loadFromBytes(data) catch |err| {
        setParserError(err);
        return err;
    };
    // Only successful handles retain a source name, owned by the file arena.
    file.source_name = file.arena.allocator().dupe(u8, source_name) catch {
        setLastError("slopifc_open: out of memory", .{});
        return error.OutOfMemory;
    };
    return file;
}

pub export fn slopifc_close(file: ?*IfcFile) void {
    const f = file orelse return;
    destroyFile(abi_allocator, f);
}

/// Private Python ownership operation. The caller keeps the holder alive and
/// serializes access to it; a pending Python signal can only run before this
/// call or after it returns, when the holder reflects the completed close.
/// Unknown kinds leave the holder untouched. A source buffer also needs len.
pub export fn slopifc_python_close_owned(holder: ?*?*anyopaque, kind: u32, len: usize) void {
    const owner = holder orelse return;
    const value = owner.* orelse return;
    switch (kind) {
        1 => slopifc_close(@ptrCast(@alignCast(value))),
        2 => slopifc_source_free(@ptrCast(value), len),
        3 => @import("semantic/native.zig").slopifc_semantic_context_close(@ptrCast(@alignCast(value))),
        4 => @import("geometry_batch_abi.zig").slopifc_native_geometry_iterator_close(@ptrCast(@alignCast(value))),
        5 => @import("semantic/native.zig").slopifc_semantic_result_close(@ptrCast(@alignCast(value))),
        6 => @import("geometry_batch_abi.zig").slopifc_native_geometry_batch_close(@ptrCast(@alignCast(value))),
        7 => slopifc_geometry_report_close(@ptrCast(@alignCast(value))),
        8 => slopifc_free_string(@ptrCast(value)),
        9 => slopifc_geometry_close(@ptrCast(@alignCast(value))),
        10 => @import("analytic/native.zig").slopifc_analytic_context_close(@ptrCast(@alignCast(value))),
        11 => @import("analytic/native.zig").slopifc_analytic_result_close(@ptrCast(@alignCast(value))),
        12 => @import("semantic/table_abi.zig").slopifc_property_table_close(@ptrCast(@alignCast(value))),
        13 => @import("semantic/table_abi.zig").slopifc_column_table_close(@ptrCast(@alignCast(value))),
        else => return,
    }
    owner.* = null;
}

fn destroyFile(allocator: std.mem.Allocator, f: *IfcFile) void {
    f.deinit();
    allocator.destroy(f);
}

/// Thread-local; do not free.
pub export fn slopifc_last_error() [*:0]const u8 {
    last_err_buf[last_err_len] = 0;
    return @ptrCast(&last_err_buf);
}

pub export fn slopifc_file_count(file: ?*IfcFile) u64 {
    const f = file orelse return 0;
    return @intCast(f.instanceCount());
}

fn fileSchemaWithAllocator(allocator: std.mem.Allocator, file: ?*IfcFile) ?[*:0]u8 {
    const f = file orelse return cDup(allocator, "");
    const name = f.header.schemaName() orelse "";
    return cDup(allocator, name);
}

pub export fn slopifc_file_schema(file: ?*IfcFile) ?[*:0]u8 {
    return fileSchemaWithAllocator(abi_allocator, file);
}

/// Owned JSON; release with slopifc_free_string. A null result is an API/OOM error.
pub export fn slopifc_file_validate_json(file: ?*IfcFile, max_diagnostics: u32, work_budget: u64, has_work_budget: u32) ?[*:0]u8 {
    const f = file orelse {
        setLastError("null file", .{});
        return null;
    };
    if (has_work_budget > 1) {
        setLastError("invalid work budget flag", .{});
        return null;
    }
    const json = @import("validator.zig").fileJson(abi_allocator, f, .{
        .max_diagnostics = max_diagnostics,
        .work_budget = if (has_work_budget == 1) work_budget else null,
    }) catch |err| {
        setLastError("{s}", .{@errorName(err)});
        return null;
    };
    setLastError("", .{});
    return json.ptr;
}

/// Owned opt-in georeferencing JSON; release with slopifc_free_string.
pub export fn slopifc_file_georeferencing_json(file: ?*IfcFile) ?[*:0]u8 {
    const f = file orelse {
        setLastError("null file", .{});
        return null;
    };
    const json = @import("georeferencing.zig").fileJson(abi_allocator, f) catch |err| {
        setLastError("{s}", .{@errorName(err)});
        return null;
    };
    setLastError("", .{});
    return json.ptr;
}

pub export fn slopifc_file_by_id(file: ?*IfcFile, id: u64) u64 {
    const f = file orelse return 0;
    if (f.byId(id) == null) return 0;
    return id;
}

pub export fn slopifc_file_entity_id_at(file: ?*IfcFile, idx: u64) u64 {
    const f = file orelse return 0;
    const iidx = usizeFromU64(idx) orelse return 0;
    if (iidx >= f.instanceCount()) return 0;
    return f.ids.items[iidx];
}

/// Copy a bounded source-ordered ID range. No file storage escapes this call.
pub export fn slopifc_file_entity_ids(file: ?*IfcFile, start: u64, out: ?[*]u64, capacity: usize) usize {
    const f = file orelse return 0;
    const output = out orelse return 0;
    if (start >= f.instanceCount()) return 0;
    const offset: usize = @intCast(start);
    const count = @min(capacity, f.instanceCount() - offset);
    @memcpy(output[0..count], f.ids.items[offset..][0..count]);
    return count;
}

pub export fn slopifc_file_by_guid(file: ?*IfcFile, guid: [*:0]const u8) u64 {
    const f = file orelse return 0;
    const g = std.mem.sliceTo(guid, 0);
    const inst = f.byGuid(g) orelse return 0;
    return inst.id;
}

fn lookupEntity(f: *IfcFile, id: u64) ?EntityInstance {
    return f.byId(id);
}

fn usizeFromU64(value: u64) ?usize {
    if (value > std.math.maxInt(usize)) return null;
    return @intCast(value);
}

fn entityTypeWithAllocator(allocator: std.mem.Allocator, file: ?*IfcFile, id: u64) ?[*:0]u8 {
    const f = file orelse return cDup(allocator, "");
    const inst = lookupEntity(f, id) orelse return cDup(allocator, "");
    return cDup(allocator, inst.type_name);
}

pub export fn slopifc_entity_type(file: ?*IfcFile, id: u64) ?[*:0]u8 {
    return entityTypeWithAllocator(abi_allocator, file, id);
}

pub export fn slopifc_entity_get_attr_count(file: ?*IfcFile, id: u64) u64 {
    const f = file orelse return 0;
    const inst = lookupEntity(f, id) orelse return 0;
    if (inst.args.len == 0) {
        if (f.typedArgCount(inst.id)) |c| return @intCast(c);
    }
    return @intCast(inst.args.len);
}

fn entityAttrNameWithAllocator(allocator: std.mem.Allocator, file: ?*IfcFile, id: u64, idx: u64) ?[*:0]u8 {
    const f = file orelse return cDup(allocator, "");
    const inst = lookupEntity(f, id) orelse return cDup(allocator, "");
    const iidx = usizeFromU64(idx) orelse return cDup(allocator, "");
    const arg_count = if (inst.args.len == 0)
        (f.typedArgCount(inst.id) orelse 0)
    else
        inst.args.len;
    if (iidx >= arg_count) return cDup(allocator, "");
    var scratch: [24]u8 = undefined;
    const name = generatedAttrName(f, inst.type_name, iidx) orelse
        fallbackAttrName(inst.type_name, iidx, &scratch);
    return cDup(allocator, name);
}

pub export fn slopifc_entity_get_attr_name(file: ?*IfcFile, id: u64, idx: u64) ?[*:0]u8 {
    return entityAttrNameWithAllocator(abi_allocator, file, id, idx);
}

pub fn generatedAttrName(file: *const IfcFile, type_name: []const u8, index: usize) ?[]const u8 {
    const schema = Schema.forName(file.header.schemaName() orelse "") orelse return null;
    const entity_type = schema.entityIndex(type_name) orelse return null;
    const attribute_index = std.math.cast(u16, index) orelse return null;
    return schema.attributeNameAt(entity_type, attribute_index);
}

pub export fn slopifc_free_string(ptr: ?[*:0]u8) void {
    const p = ptr orelse return;
    const slice = std.mem.span(p);
    abi_allocator.free(slice);
}

// Python-only output-parameter variants of the existing string exports. The
// caller supplies an empty holder, which is populated before native return so
// a pending Python signal cannot lose the allocation. Null output is a no-op.
fn pythonFileSchemaWithAllocator(allocator: std.mem.Allocator, file: ?*IfcFile, out: ?*?[*:0]u8) void {
    if (out) |holder| holder.* = fileSchemaWithAllocator(allocator, file);
}

pub export fn slopifc_python_file_schema(file: ?*IfcFile, out: ?*?[*:0]u8) void {
    pythonFileSchemaWithAllocator(abi_allocator, file, out);
}

fn pythonEntityTypeWithAllocator(allocator: std.mem.Allocator, file: ?*IfcFile, id: u64, out: ?*?[*:0]u8) void {
    if (out) |holder| holder.* = entityTypeWithAllocator(allocator, file, id);
}

pub export fn slopifc_python_entity_type(file: ?*IfcFile, id: u64, out: ?*?[*:0]u8) void {
    pythonEntityTypeWithAllocator(abi_allocator, file, id, out);
}

fn pythonEntityAttrNameWithAllocator(allocator: std.mem.Allocator, file: ?*IfcFile, id: u64, idx: u64, out: ?*?[*:0]u8) void {
    if (out) |holder| holder.* = entityAttrNameWithAllocator(allocator, file, id, idx);
}

pub export fn slopifc_python_entity_get_attr_name(file: ?*IfcFile, id: u64, idx: u64, out: ?*?[*:0]u8) void {
    pythonEntityAttrNameWithAllocator(abi_allocator, file, id, idx, out);
}

pub export fn slopifc_python_file_validate_json(file: ?*IfcFile, max_diagnostics: u32, work_budget: u64, has_work_budget: u32, out: ?*?[*:0]u8) void {
    if (out) |holder| holder.* = slopifc_file_validate_json(file, max_diagnostics, work_budget, has_work_budget);
}

pub export fn slopifc_python_file_georeferencing_json(file: ?*IfcFile, out: ?*?[*:0]u8) void {
    if (out) |holder| holder.* = slopifc_file_georeferencing_json(file);
}

// Snapshot failure text before returning to Python. A signal handler can make
// a nested native call and change thread-local last_error as ctypes returns.
fn pythonErrorBuffer(error_out: ?[*]u8, error_capacity: usize, copy_error: bool) void {
    const output = error_out orelse return;
    if (error_capacity == 0) return;
    const count = if (copy_error) @min(last_err_len, error_capacity - 1) else 0;
    @memcpy(output[0..count], last_err_buf[0..count]);
    output[count] = 0;
}

pub export fn slopifc_python_file_validate_json_with_error(file: ?*IfcFile, max_diagnostics: u32, work_budget: u64, has_work_budget: u32, error_out: ?[*]u8, error_capacity: usize, out: ?*?[*:0]u8) void {
    pythonErrorBuffer(error_out, error_capacity, false);
    const holder = out orelse return;
    holder.* = slopifc_file_validate_json(file, max_diagnostics, work_budget, has_work_budget);
    if (holder.* == null) pythonErrorBuffer(error_out, error_capacity, true);
}

pub export fn slopifc_python_file_georeferencing_json_with_error(file: ?*IfcFile, error_out: ?[*]u8, error_capacity: usize, out: ?*?[*:0]u8) void {
    pythonErrorBuffer(error_out, error_capacity, false);
    const holder = out orelse return;
    holder.* = slopifc_file_georeferencing_json(file);
    if (holder.* == null) pythonErrorBuffer(error_out, error_capacity, true);
}

pub fn typeMatches(schema: ?Schema, instance_name: []const u8, query_name: []const u8, include_subtypes: bool) bool {
    if (std.ascii.eqlIgnoreCase(instance_name, query_name)) return true;
    if (!include_subtypes or schema == null) return false;
    const s = schema.?;
    const instance_type = s.entityIndex(instance_name) orelse return false;
    const query_type = s.entityIndex(query_name) orelse return false;
    return s.isA(instance_type, query_type);
}

/// The type hierarchy exists only in the generated tables. An exact match in
/// its place would silently omit every subtype.
fn subtypeSchema(f: *const IfcFile) error{UnsupportedSchema}!Schema {
    const name = f.header.schemaName() orelse "";
    return Schema.forName(name) orelse {
        // The authored name is unbounded. Shorten it on a UTF-8 boundary so the
        // message always fits the last-error buffer.
        var end = @min(name.len, 64);
        while (end > 0 and end < name.len and name[end] & 0xC0 == 0x80) end -= 1;
        setLastError("unsupported IFC schema \"{s}{s}\": subtype queries need a supported schema; query exact types instead", .{
            name[0..end], if (end < name.len) "..." else "",
        });
        return error.UnsupportedSchema;
    };
}

/// Fill a single type directly from its source-ordered row index.
fn queryTypeRows(f: *const IfcFile, rows: []const u32, out_buf: ?[*]u64, out_buf_len: usize) u64 {
    const buf = out_buf orelse return @intCast(rows.len);
    if (out_buf_len >= rows.len) {
        for (rows, 0..) |row, i| buf[i] = f.ids.items[row];
    }
    return @intCast(rows.len);
}

/// Two-phase ordered bulk query. A null or short buffer returns the required
/// count without writing. Count indexed rows and resolve inheritance per type,
/// never per entity. Multi-type output needs one source-order membership scan.
///
/// Subtype queries need generated schema tables. Without them the call returns
/// UINT64_MAX, writes no IDs and sets the last error. Exact queries always work.
pub export fn slopifc_file_query_type_ids(
    file: ?*IfcFile,
    type_name: [*:0]const u8,
    include_subtypes: bool,
    out_buf: ?[*]u64,
    out_buf_len: usize,
) u64 {
    return queryTypeIds(file, std.mem.sliceTo(type_name, 0), include_subtypes, out_buf, out_buf_len) catch
        std.math.maxInt(u64);
}

/// Shared by both ABIs. UnsupportedSchema leaves its message in the last error.
pub fn queryTypeIds(file: ?*IfcFile, name: []const u8, include_subtypes: bool, out_buf: ?[*]u64, out_buf_len: usize) error{UnsupportedSchema}!u64 {
    const f = file orelse return 0;
    const schema: ?Schema = if (include_subtypes) try subtypeSchema(f) else null;
    const query_type = if (schema) |s| s.entityIndex(name) else null;
    if (query_type == null) {
        // Exact queries and extension type names match case-insensitively.
        const type_id = f.types.findId(name) orelse return 0;
        const rows = f.by_type.get(type_id) orelse return 0;
        return queryTypeRows(f, rows.items, out_buf, out_buf_len);
    }

    // Type IDs are u16. Fixed storage avoids heap allocation or a new ABI error
    // path and is independent of the number of instances in the file.
    // Use words directly: StaticBitSet.isSet takes the entire set by value,
    // which can copy its 8 KiB storage on each row with the current compiler.
    var matching: [1024]u64 = @splat(0);
    var required: usize = 0;
    var matched_types: usize = 0;
    var single_rows: []const u32 = &.{};
    var entries = f.by_type.iterator();
    while (entries.next()) |entry| {
        const type_id = entry.key_ptr.*;
        const instance_type = schema.?.entityIndex(f.types.name(type_id)) orelse continue;
        if (!schema.?.isA(instance_type, query_type.?)) continue;
        matching[type_id >> 6] |= @as(u64, 1) << @as(u6, @truncate(type_id));
        const rows = entry.value_ptr.items;
        required += rows.len;
        matched_types += 1;
        single_rows = rows;
    }
    if (matched_types == 1) return queryTypeRows(f, single_rows, out_buf, out_buf_len);
    if (required == 0) return 0;
    const buf = out_buf orelse return @intCast(required);
    if (out_buf_len < required) return @intCast(required);

    // Sorting/merging indexes adds work to broad queries. A membership scan
    // preserves source order even when Express IDs are sparse or unordered.
    var out_index: usize = 0;
    for (f.ids.items, f.type_ids.items) |id, type_id| {
        if (matching[type_id >> 6] & (@as(u64, 1) << @as(u6, @truncate(type_id))) != 0) {
            buf[out_index] = id;
            out_index += 1;
        }
    }
    return @intCast(required);
}

/// Without schema tables only the concrete type name matches.
pub export fn slopifc_entity_is_a(file: ?*IfcFile, id: u64, type_name: [*:0]const u8) bool {
    const f = file orelse return false;
    const inst = lookupEntity(f, id) orelse return false;
    const query = std.mem.sliceTo(type_name, 0);
    const schema = Schema.forName(f.header.schemaName() orelse "");
    return typeMatches(schema, inst.type_name, query, true);
}

fn clearDescriptor(out: *ValueDescriptor) void {
    out.* = .{
        .kind = KIND.omitted,
        .reserved = @splat(0),
        .child_count = 0,
        .integer = 0,
        .real = 0,
        .text_ptr = null,
        .text_len = 0,
        .ref_id = 0,
        .binary_ptr = null,
        .binary_len = 0,
        .bit_length = 0,
    };
}

fn describeValue(value: ArgumentValue, out: *ValueDescriptor) void {
    clearDescriptor(out);
    switch (value) {
        .omitted => out.kind = KIND.omitted,
        .derived => out.kind = KIND.derived,
        .integer => |v| {
            out.kind = KIND.integer;
            out.integer = v;
        },
        .real => |v| {
            out.kind = KIND.real;
            out.real = v;
        },
        .string => |v| {
            out.kind = KIND.string;
            out.text_ptr = v.ptr;
            out.text_len = v.len;
        },
        .enum_ => |raw| {
            var v = raw;
            if (v.len > 0 and v[0] == '.') v = v[1..];
            if (v.len > 0 and v[v.len - 1] == '.') v = v[0 .. v.len - 1];
            out.kind = KIND.enum_;
            out.text_ptr = v.ptr;
            out.text_len = v.len;
        },
        .ref_ => |v| {
            out.kind = KIND.ref_;
            out.ref_id = v;
        },
        .binary => |v| {
            out.kind = KIND.binary;
            out.binary_ptr = v.data.ptr;
            out.binary_len = v.data.len;
            out.bit_length = v.bit_length;
        },
        .list => |v| {
            out.kind = KIND.list;
            out.child_count = v.len;
        },
        .typed_wrapper => |v| {
            out.kind = KIND.typed_wrapper;
            out.child_count = v.inner.len;
            out.text_ptr = v.name.ptr;
            out.text_len = v.name.len;
        },
    }
}

fn describeRef(value: u64, out: *ValueDescriptor) void {
    clearDescriptor(out);
    out.kind = KIND.ref_;
    out.ref_id = value;
}

fn describeList(count: usize, out: *ValueDescriptor) void {
    clearDescriptor(out);
    out.kind = KIND.list;
    out.child_count = count;
}

/// Query compact typed columns directly so descriptor lookup never materializes
/// transient Argument nodes in the file arena.
fn queryTypedValue(f: *const IfcFile, inst: EntityInstance, indices: []const u64, out: *ValueDescriptor) ?u8 {
    if (std.ascii.eqlIgnoreCase(inst.type_name, "IFCCARTESIANPOINT")) {
        const point = f.cartesianPointQueryAt(inst.id) orelse return VALUE_STATUS.invalid_attribute;
        if (indices[0] != 0) return VALUE_STATUS.invalid_attribute;
        if (indices.len == 1) {
            describeList(point.point.n, out);
            return VALUE_STATUS.ok;
        }
        if (indices.len != 2) return VALUE_STATUS.not_a_collection;
        const child_index = usizeFromU64(indices[1]) orelse return VALUE_STATUS.child_out_of_range;
        if (child_index >= point.point.n) return VALUE_STATUS.child_out_of_range;
        describeValue(point.coordinate(child_index) orelse return VALUE_STATUS.invalid_attribute, out);
        return VALUE_STATUS.ok;
    }
    if (std.ascii.eqlIgnoreCase(inst.type_name, "IFCPOLYLOOP")) {
        const refs = f.polyLoopAt(inst.id) orelse return VALUE_STATUS.invalid_attribute;
        if (indices[0] != 0) return VALUE_STATUS.invalid_attribute;
        if (indices.len == 1) {
            describeList(refs.len, out);
            return VALUE_STATUS.ok;
        }
        if (indices.len != 2) return VALUE_STATUS.not_a_collection;
        const child_index = usizeFromU64(indices[1]) orelse return VALUE_STATUS.child_out_of_range;
        if (child_index >= refs.len) return VALUE_STATUS.child_out_of_range;
        describeRef(refs[child_index], out);
        return VALUE_STATUS.ok;
    }
    if (std.ascii.eqlIgnoreCase(inst.type_name, "IFCFACE")) {
        const refs = f.faceBoundRefsAt(inst.id) orelse return VALUE_STATUS.invalid_attribute;
        if (indices[0] != 0) return VALUE_STATUS.invalid_attribute;
        if (indices.len == 1) {
            describeList(refs.len, out);
            return VALUE_STATUS.ok;
        }
        if (indices.len != 2) return VALUE_STATUS.not_a_collection;
        const child_index = usizeFromU64(indices[1]) orelse return VALUE_STATUS.child_out_of_range;
        if (child_index >= refs.len) return VALUE_STATUS.child_out_of_range;
        describeRef(refs[child_index], out);
        return VALUE_STATUS.ok;
    }
    if (std.ascii.eqlIgnoreCase(inst.type_name, "IFCFACEOUTERBOUND")) {
        const bound = f.faceOuterBoundAt(inst.id) orelse return VALUE_STATUS.invalid_attribute;
        if (indices.len != 1) return VALUE_STATUS.not_a_collection;
        switch (indices[0]) {
            0 => describeRef(bound.loop_ref, out),
            1 => describeValue(.{ .enum_ = bound.orientation }, out),
            else => return VALUE_STATUS.invalid_attribute,
        }
        return VALUE_STATUS.ok;
    }
    return null;
}

// Return the resolved index so Python can walk nested values. A miss falls
// back to the ordinary name map for synthetic names and detailed errors.
pub export fn slopifc_python_query_named_value(
    file: ?*IfcFile,
    id: u64,
    name: [*:0]const u8,
    out: *ValueDescriptor,
) i32 {
    const f = file orelse return -1;
    const inst = lookupEntity(f, id) orelse return -1;
    const schema = Schema.forName(f.header.schemaName() orelse "") orelse return -1;
    const entity_type = schema.entityIndex(inst.type_name) orelse return -1;
    const wanted = std.mem.span(name);
    var index: u16 = 0;
    while (schema.attributeNameAt(entity_type, index)) |candidate| : (index += 1) {
        if (!std.mem.eql(u8, wanted, candidate)) continue;
        const path = [_]u64{index};
        if (slopifc_entity_query_value(f, id, &path, 1, out) != 0) return -1;
        return index;
    }
    return -1;
}

/// Resolve `[attribute_index, child_index, ...]` without allocating.
pub export fn slopifc_entity_query_value(
    file: ?*IfcFile,
    id: u64,
    path: ?[*]const u64,
    path_len: usize,
    out: ?*ValueDescriptor,
) u8 {
    const descriptor = out orelse return VALUE_STATUS.null_output;
    clearDescriptor(descriptor);
    const f = file orelse return VALUE_STATUS.null_file;
    const inst = lookupEntity(f, id) orelse return VALUE_STATUS.entity_not_found;
    if (path_len == 0) return VALUE_STATUS.empty_path;
    const indices = path orelse return VALUE_STATUS.empty_path;
    const path_slice = indices[0..path_len];
    if (inst.args.len == 0) {
        if (queryTypedValue(f, inst, path_slice, descriptor)) |status| return status;
    }
    const attr_index = usizeFromU64(indices[0]) orelse return VALUE_STATUS.invalid_attribute;
    if (attr_index >= inst.args.len) return VALUE_STATUS.invalid_attribute;

    var value = inst.args[attr_index].value;
    for (indices[1..path_len]) |raw_child_index| {
        const child_index = usizeFromU64(raw_child_index) orelse return VALUE_STATUS.child_out_of_range;
        const children = switch (value) {
            .list => |v| v,
            .typed_wrapper => |v| v.inner,
            else => return VALUE_STATUS.not_a_collection,
        };
        if (child_index >= children.len) return VALUE_STATUS.child_out_of_range;
        value = children[child_index].value;
    }
    describeValue(value, descriptor);
    return VALUE_STATUS.ok;
}

/// Copy a bounded range of immediate collection children. Descriptor text is
/// borrowed until file close; callers must copy it while retaining the file.
/// Errors clear written, and never partially fill the destination.
pub export fn slopifc_entity_query_children(
    file: ?*IfcFile,
    id: u64,
    path: ?[*]const u64,
    path_len: usize,
    start: u64,
    out: ?[*]ValueDescriptor,
    capacity: usize,
    written: ?*usize,
) u8 {
    const count_out = written orelse return VALUE_STATUS.null_output;
    count_out.* = 0;
    const f = file orelse return VALUE_STATUS.null_file;
    const inst = lookupEntity(f, id) orelse return VALUE_STATUS.entity_not_found;
    if (path_len == 0) return VALUE_STATUS.empty_path;
    const indices = (path orelse return VALUE_STATUS.empty_path)[0..path_len];
    const output = out orelse return VALUE_STATUS.null_output;
    if (inst.args.len == 0) {
        var parent: ValueDescriptor = undefined;
        if (queryTypedValue(f, inst, indices, &parent)) |status| {
            if (status != VALUE_STATUS.ok) return status;
            if (parent.kind != KIND.list) return VALUE_STATUS.not_a_collection;
            if (start > parent.child_count) return VALUE_STATUS.child_out_of_range;
            const count = @min(capacity, @as(usize, @intCast(parent.child_count - start)));
            if (std.ascii.eqlIgnoreCase(inst.type_name, "IFCCARTESIANPOINT")) {
                const point = f.cartesianPointQueryAt(inst.id) orelse return VALUE_STATUS.invalid_attribute;
                // A projected record has not passed the eager typed decoder.
                // Prepare the bounded result before writing so a bad scalar
                // never leaves a partially filled caller buffer.
                var descriptors: [3]ValueDescriptor = undefined;
                const offset: usize = @intCast(start);
                for (descriptors[0..count], 0..) |*descriptor, i| {
                    const value = point.coordinate(offset + i) orelse return VALUE_STATUS.invalid_attribute;
                    describeValue(value, descriptor);
                }
                @memcpy(output[0..count], descriptors[0..count]);
                count_out.* = count;
                return VALUE_STATUS.ok;
            }
            // Compact column collections are always one attribute deep.
            var child_path = [_]u64{ indices[0], start };
            for (output[0..count]) |*descriptor| {
                _ = queryTypedValue(f, inst, &child_path, descriptor);
                child_path[1] += 1;
            }
            count_out.* = count;
            return VALUE_STATUS.ok;
        }
    }
    const attr_index = usizeFromU64(indices[0]) orelse return VALUE_STATUS.invalid_attribute;
    if (attr_index >= inst.args.len) return VALUE_STATUS.invalid_attribute;
    var value = inst.args[attr_index].value;
    for (indices[1..]) |raw_index| {
        const index = usizeFromU64(raw_index) orelse return VALUE_STATUS.child_out_of_range;
        const children = switch (value) {
            .list => |v| v,
            .typed_wrapper => |v| v.inner,
            else => return VALUE_STATUS.not_a_collection,
        };
        if (index >= children.len) return VALUE_STATUS.child_out_of_range;
        value = children[index].value;
    }
    const children = switch (value) {
        .list => |v| v,
        .typed_wrapper => |v| v.inner,
        else => return VALUE_STATUS.not_a_collection,
    };
    if (start > children.len) return VALUE_STATUS.child_out_of_range;
    const offset: usize = @intCast(start);
    const count = @min(capacity, children.len - offset);
    for (children[offset..][0..count], output[0..count]) |child, *descriptor| {
        describeValue(child.value, descriptor);
    }
    count_out.* = count;
    return VALUE_STATUS.ok;
}

pub const NumericShape = extern struct {
    rows: u64 = 0,
    columns: u64 = 0, // Zero denotes a one-dimensional list.
    kind: u8 = 0, // Zero means use the general value API.
    reserved: [7]u8 = @splat(0),
};

/// Copy a homogeneous integer/real vector or rectangular matrix, preserving
/// scalar types and every bit of int64 values. Mixed/ragged/other aggregates
/// return a zero shape for the general decoder. Probes and short buffers never
/// write output; all storage belongs to the caller.
pub export fn slopifc_entity_query_numeric(
    file: ?*IfcFile,
    id: u64,
    path: ?[*]const u64,
    path_len: usize,
    out: ?[*]u64,
    capacity: usize,
    shape: ?*NumericShape,
) u8 {
    const result = shape orelse return VALUE_STATUS.null_output;
    result.* = .{};
    const f = file orelse return VALUE_STATUS.null_file;
    const inst = lookupEntity(f, id) orelse return VALUE_STATUS.entity_not_found;
    if (path_len == 0) return VALUE_STATUS.empty_path;
    const indices = (path orelse return VALUE_STATUS.empty_path)[0..path_len];
    // Small compact topology values retain the bounded descriptor path.
    if (inst.args.len == 0) return VALUE_STATUS.ok;
    const attr_index = usizeFromU64(indices[0]) orelse return VALUE_STATUS.invalid_attribute;
    if (attr_index >= inst.args.len) return VALUE_STATUS.invalid_attribute;
    var value = inst.args[attr_index].value;
    for (indices[1..]) |raw_index| {
        const index = usizeFromU64(raw_index) orelse return VALUE_STATUS.child_out_of_range;
        const children = switch (value) {
            .list => |v| v,
            .typed_wrapper => |v| v.inner,
            else => return VALUE_STATUS.not_a_collection,
        };
        if (index >= children.len) return VALUE_STATUS.child_out_of_range;
        value = children[index].value;
    }
    const children = switch (value) {
        .list => |v| v,
        .typed_wrapper => |v| v.inner,
        else => return VALUE_STATUS.not_a_collection,
    };
    if (children.len == 0) return VALUE_STATUS.ok;
    const nested = children[0].value == .list;
    const first_row = if (nested) children[0].value.list else children;
    if (first_row.len == 0) return VALUE_STATUS.ok;
    const tag = std.meta.activeTag(first_row[0].value);
    const kind: u8 = switch (tag) {
        .integer => KIND.integer,
        .real => KIND.real,
        else => return VALUE_STATUS.ok,
    };
    if (nested) {
        for (children) |child| {
            if (child.value != .list or child.value.list.len != first_row.len) return VALUE_STATUS.ok;
            for (child.value.list) |scalar| {
                if (std.meta.activeTag(scalar.value) != tag) return VALUE_STATUS.ok;
            }
        }
    } else {
        for (children) |child| {
            if (std.meta.activeTag(child.value) != tag) return VALUE_STATUS.ok;
        }
    }
    const count = std.math.mul(usize, children.len, if (nested) first_row.len else 1) catch return VALUE_STATUS.ok;
    result.* = .{ .rows = children.len, .columns = if (nested) first_row.len else 0, .kind = kind };
    const output = out orelse return VALUE_STATUS.ok;
    if (capacity < count) return 8;
    var index: usize = 0;
    if (nested) {
        for (children) |child| {
            for (child.value.list) |scalar| {
                output[index] = if (kind == KIND.integer) @bitCast(scalar.value.integer) else @bitCast(scalar.value.real);
                index += 1;
            }
        }
    } else {
        for (children) |child| {
            output[index] = if (kind == KIND.integer) @bitCast(child.value.integer) else @bitCast(child.value.real);
            index += 1;
        }
    }
    return VALUE_STATUS.ok;
}

comptime {
    _ = slopifc_version;
    _ = @import("geometry_batch_abi.zig");
    _ = slopifc_open_bytes;
    _ = slopifc_close;
    _ = slopifc_last_error;
    _ = slopifc_file_count;
    _ = slopifc_file_schema;
    _ = slopifc_file_validate_json;
    _ = slopifc_file_georeferencing_json;
    _ = slopifc_file_by_id;
    _ = slopifc_file_entity_id_at;
    _ = slopifc_file_by_guid;
    _ = slopifc_file_query_type_ids;
    _ = slopifc_entity_type;
    _ = slopifc_entity_is_a;
    _ = slopifc_entity_get_attr_count;
    _ = slopifc_entity_get_attr_name;
    _ = slopifc_entity_query_value;
    _ = slopifc_free_string;
}

test "c_abi: descriptor queries typed entities" {
    const src = "ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('t','2024',('a'),('a'),'a','a','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;#1=IFCCARTESIANPOINT((1.0,2.0,3.0));#4=IFCFACEOUTERBOUND(#1,.T.);ENDSEC;END-ISO-10303-21;";
    const f = slopifc_open_bytes(src.ptr, src.len) orelse return error.AbiOpenFailed;
    defer slopifc_close(f);

    try std.testing.expectEqual(@as(u64, 1), slopifc_entity_get_attr_count(f, 1));
    var descriptor: ValueDescriptor = undefined;
    const root_path = [_]u64{0};
    try std.testing.expectEqual(VALUE_STATUS.ok, slopifc_entity_query_value(f, 1, &root_path, root_path.len, &descriptor));
    try std.testing.expectEqual(KIND.list, descriptor.kind);
    try std.testing.expectEqual(@as(u64, 3), descriptor.child_count);
    const child_path = [_]u64{ 0, 2 };
    try std.testing.expectEqual(VALUE_STATUS.ok, slopifc_entity_query_value(f, 1, &child_path, child_path.len, &descriptor));
    try std.testing.expectEqual(KIND.real, descriptor.kind);
    try std.testing.expectEqual(@as(f64, 3), descriptor.real);

    try std.testing.expectEqual(@as(u64, 2), slopifc_entity_get_attr_count(f, 4));
    const ref_path = [_]u64{0};
    try std.testing.expectEqual(VALUE_STATUS.ok, slopifc_entity_query_value(f, 4, &ref_path, ref_path.len, &descriptor));
    try std.testing.expectEqual(KIND.ref_, descriptor.kind);
    try std.testing.expectEqual(@as(u64, 1), descriptor.ref_id);
    const enum_path = [_]u64{1};
    try std.testing.expectEqual(VALUE_STATUS.ok, slopifc_entity_query_value(f, 4, &enum_path, enum_path.len, &descriptor));
    try std.testing.expectEqual(KIND.enum_, descriptor.kind);
    try std.testing.expectEqualStrings("T", descriptor.text_ptr.?[0..descriptor.text_len]);
}

test "c_abi: subtype queries fail on a schema without tables and exact queries work" {
    const src = "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4X2'));ENDSEC;DATA;#5=IFCWALL('w',$,$,$,$,$,$,$,$);#2=IFCWALLSTANDARDCASE('s',$,$,$,$,$,$,$,$);ENDSEC;END-ISO-10303-21;";
    const f = slopifc_open_bytes(src.ptr, src.len) orelse return error.AbiOpenFailed;
    defer slopifc_close(f);

    var ids = [_]u64{ 999, 999 };
    for ([_][*:0]const u8{ "IfcProduct", "IfcWall", "IfcNope" }) |name| {
        setLastError("", .{});
        try std.testing.expectEqual(std.math.maxInt(u64), slopifc_file_query_type_ids(f, name, true, null, 0));
        try std.testing.expect(std.mem.startsWith(u8, std.mem.span(slopifc_last_error()), "unsupported IFC schema \"IFC4X2\""));
        try std.testing.expectEqual(std.math.maxInt(u64), slopifc_file_query_type_ids(f, name, true, &ids, ids.len));
    }
    try std.testing.expectEqualSlices(u64, &.{ 999, 999 }, &ids);

    try std.testing.expectEqual(@as(u64, 1), slopifc_file_query_type_ids(f, "IfcWall", false, &ids, ids.len));
    try std.testing.expectEqual(@as(u64, 5), ids[0]);
    try std.testing.expectEqual(@as(u64, 0), slopifc_file_query_type_ids(f, "IfcProduct", false, null, 0));
    try std.testing.expect(slopifc_entity_is_a(f, 2, "IfcWallStandardCase"));
    try std.testing.expect(!slopifc_entity_is_a(f, 2, "IfcWall"));
}

test "c_abi: an oversized schema name keeps the subtype query message" {
    const repeat = @import("testing/repeat.zig").repeat;
    // Byte 64 falls inside the first two-byte character.
    const long = repeat("X", 63) ++ repeat("\u{e9}", 500);
    const src = "ISO-10303-21;HEADER;FILE_SCHEMA(('" ++ long ++ "'));ENDSEC;DATA;#5=IFCWALL('w',$,$,$,$,$,$,$,$);ENDSEC;END-ISO-10303-21;";
    const f = slopifc_open_bytes(src.ptr, src.len) orelse return error.AbiOpenFailed;
    defer slopifc_close(f);
    try std.testing.expectEqual(std.math.maxInt(u64), slopifc_file_query_type_ids(f, "IfcWall", true, null, 0));
    try std.testing.expectEqualStrings(
        "unsupported IFC schema \"" ++ repeat("X", 63) ++ "...\": subtype queries need a supported schema; query exact types instead",
        std.mem.span(slopifc_last_error()),
    );
}

// Native geometry owns every output buffer independently of the input file.
const native_geometry = @import("native_geometry.zig");
pub const geometry_report = @import("geometry_report.zig");
pub const curve_quality_abi = @import("curve_quality_abi.zig");

/// Shared adapter implementation. Outputs are cleared even for invalid input.
/// A non-null report belongs to the caller on success AND geometry failure.
pub fn prepareGeometryReported(file: ?*IfcFile, flags: u32, mode: u32, capacity: u64, selected: u32, ids: ?[*]const u64, count: u64, cancellation: ?*const std.atomic.Value(u32), out: ?*?*native_geometry.Result, report_out: ?*?*geometry_report.Owned) !void {
    return prepareGeometryQuality(file, flags, mode, capacity, selected, ids, count, cancellation, null, out, report_out);
}

pub fn prepareGeometryQuality(file: ?*IfcFile, flags: u32, mode: u32, capacity: u64, selected: u32, ids: ?[*]const u64, count: u64, cancellation: ?*const std.atomic.Value(u32), quality: ?*align(1) const curve_quality_abi.Options, out: ?*?*native_geometry.Result, report_out: ?*?*geometry_report.Owned) !void {
    if (out) |o| o.* = null;
    if (report_out) |o| o.* = null;
    const output = out orelse return error.InvalidOptions;
    const report_output = report_out orelse return error.InvalidOptions;
    const f = file orelse return error.InvalidOptions;
    if (mode > 2 or selected > 1 or (selected == 0 and count != 0) or
        count > std.math.maxInt(usize) / @sizeOf(u64) or (count != 0 and ids == null) or
        capacity > std.math.maxInt(usize) / @sizeOf(geometry_report.diagnostics.Record) or
        (mode == 0 and capacity != 0)) return error.InvalidOptions;
    const requested = try curve_quality_abi.decode(quality);
    const selection: ?[]const u64 = if (selected == 0) null else if (count == 0) &.{} else ids.?[0..@intCast(count)];
    const owned = if (mode == 0) null else try geometry_report.Owned.create(abi_allocator, if (mode == 1) .best_effort else .strict, @intCast(capacity));
    report_output.* = owned;
    const result = abi_allocator.create(native_geometry.Result) catch |err| {
        if (owned) |o| o.report.fatal(.out_of_memory);
        return err;
    };
    errdefer abi_allocator.destroy(result);
    result.* = try native_geometry.buildSelectedReportedQuality(abi_allocator, f, flags, cancellation, selection, if (owned) |o| &o.report else null, requested);
    output.* = result;
}

/// Existing geometry status values, with 6 = strict incomplete geometry.
pub export fn slopifc_geometry_prepare_reported(file: ?*IfcFile, flags: u32, mode: u32, capacity: u64, selected: u32, ids: ?[*]const u64, count: u64, out: ?*?*native_geometry.Result, report_out: ?*?*geometry_report.Owned) u32 {
    return slopifc_geometry_prepare_quality(file, flags, mode, capacity, selected, ids, count, null, out, report_out);
}

pub export fn slopifc_geometry_prepare_quality(file: ?*IfcFile, flags: u32, mode: u32, capacity: u64, selected: u32, ids: ?[*]const u64, count: u64, quality: ?*align(1) const curve_quality_abi.Options, out: ?*?*native_geometry.Result, report_out: ?*?*geometry_report.Owned) u32 {
    prepareGeometryQuality(file, flags, mode, capacity, selected, ids, count, null, quality, out, report_out) catch |err| {
        setLastError("geometry preparation failed: {s}", .{@errorName(err)});
        return switch (err) {
            error.InvalidOptions => 1,
            error.UnsupportedSchema => 2,
            error.OutOfMemory => 3,
            error.GeometryTooLarge => 4,
            error.IncompleteGeometry => 6,
            else => 5,
        };
    };
    last_err_len = 0;
    return 0;
}

/// Borrowed UTF-8 JSON until report_close. Does not invalidate last_error on success.
pub export fn slopifc_geometry_report_json(report: ?*geometry_report.Owned, out: ?*?[*]const u8, len: ?*u64) u32 {
    if (out) |o| o.* = null;
    if (len) |o| o.* = 0;
    if (report == null or out == null or len == null) {
        setLastError("invalid geometry report output", .{});
        return 1;
    }
    const r = report.?;
    const o = out.?;
    const n = len.?;
    const bytes = r.json() catch {
        setLastError("geometry report allocation failed", .{});
        return 3;
    };
    o.* = bytes.ptr;
    n.* = bytes.len;
    return 0;
}

pub export fn slopifc_geometry_report_close(report: ?*geometry_report.Owned) void {
    if (report) |r| r.destroy();
}

pub export fn slopifc_geometry_abi_version() u32 {
    return 1;
}

/// Output is cleared on failure. Status: 0 success, 1 invalid input,
/// 2 unsupported schema, 3 allocation failure, 4 geometry size limit,
/// 5 other geometry failure (including unsupported or malformed booleans).
pub export fn slopifc_geometry_prepare(
    file: ?*IfcFile,
    flags: u32,
    out: ?*?*native_geometry.Result,
) u32 {
    return prepareGeometry(file, flags, null, out);
}

/// Python full snapshots only. Restore options even on failed preparation.
pub export fn slopifc_python_geometry_prepare(file: ?*IfcFile, flags: u32, workers: u32, instance: u32, out: ?*?*native_geometry.Result) u32 {
    return slopifc_python_geometry_prepare_quality(file, flags, workers, instance, null, out);
}

pub export fn slopifc_python_geometry_prepare_quality(file: ?*IfcFile, flags: u32, workers: u32, instance: u32, quality: ?*align(1) const curve_quality_abi.Options, out: ?*?*native_geometry.Result) u32 {
    const prep = @import("geom/prepared_geometry.zig");
    if (workers == 0 or workers > 32 or instance > 1) {
        if (out) |o| o.* = null;
        setLastError("invalid geometry execution options", .{});
        return 1;
    }
    const previous = prep.python_workers;
    const was_instanced = prep.python_instancing;
    prep.python_workers = workers;
    prep.python_instancing = instance != 0;
    defer prep.python_workers = previous;
    defer prep.python_instancing = was_instanced;
    if (quality != null) {
        // Decode once before starting workers. Each snapshot owns its sampling
        // policy and caches. Diagnostics are off, so no report is allocated.
        var report: ?*geometry_report.Owned = null;
        return slopifc_geometry_prepare_quality(file, flags, 0, 0, 0, null, 0, quality, out, &report);
    }
    return prepareGeometry(file, flags, null, out);
}

/// Input IDs are borrowed only for this call. Zero IDs selects no products.
pub export fn slopifc_geometry_prepare_selected(file: ?*IfcFile, flags: u32, ids: ?[*]const u64, count: u64, out: ?*?*native_geometry.Result) u32 {
    if (out) |output| output.* = null;
    if (count > std.math.maxInt(usize) / @sizeOf(u64) or (count != 0 and ids == null)) {
        setLastError("invalid selected geometry IDs", .{});
        return 1;
    }
    const selected: []const u64 = if (count == 0) &.{} else ids.?[0..@intCast(count)];
    return prepareGeometry(file, flags, selected, out);
}

fn prepareGeometry(file: ?*IfcFile, flags: u32, selected: ?[]const u64, out: ?*?*native_geometry.Result) u32 {
    const output = out orelse {
        setLastError("geometry output handle is null", .{});
        return 1;
    };
    output.* = null;
    const f = file orelse {
        setLastError("IFC file is closed", .{});
        return 1;
    };
    const result = abi_allocator.create(native_geometry.Result) catch {
        setLastError("geometry allocation failed", .{});
        return 3;
    };
    result.* = native_geometry.buildSelected(abi_allocator, f, flags, null, selected) catch |err| {
        abi_allocator.destroy(result);
        setLastError("geometry preparation failed: {s}", .{@errorName(err)});
        return switch (err) {
            error.InvalidOptions => 1,
            error.UnsupportedSchema => 2,
            error.OutOfMemory => 3,
            error.GeometryTooLarge => 4,
            else => 5,
        };
    };
    output.* = result;
    last_err_len = 0;
    return 0;
}

/// Borrowed until geometry_close, regardless of the source file's lifetime.
pub export fn slopifc_geometry_descriptor(result: ?*const native_geometry.Result) ?*const native_geometry.RenderDescriptor {
    const r = result orelse return null;
    return &r.render;
}

/// Null is a no-op; non-null handles must be released exactly once.
pub export fn slopifc_geometry_close(result: ?*native_geometry.Result) void {
    const r = result orelse return;
    r.render_storage.deinit(abi_allocator);
    abi_allocator.destroy(r);
}

test "native geometry errors clear output and owned buffers survive file close" {
    var result: ?*native_geometry.Result = null;
    try std.testing.expectEqual(@as(u32, 1), slopifc_geometry_prepare(null, 0x08, &result));
    try std.testing.expect(result == null);
    try std.testing.expect(slopifc_geometry_descriptor(null) == null);
    slopifc_geometry_close(null);
    const source = @embedFile("testing/geometry.ifc.txt");
    const file = slopifc_open_bytes(source.ptr, source.len) orelse return error.OpenFailed;
    errdefer slopifc_close(file);
    try std.testing.expectEqual(@as(u32, 1), slopifc_geometry_prepare(file, 0x8000, &result));
    try std.testing.expect(result == null);
    try std.testing.expectEqual(@as(u32, 0), slopifc_geometry_prepare(file, 0x188, &result));
    defer slopifc_geometry_close(result);
    slopifc_close(file);
    const descriptor = slopifc_geometry_descriptor(result).?;
    try std.testing.expectEqual(@as(u32, 1), descriptor.abi_version);
    try std.testing.expectEqual(@as(u32, 488), descriptor.descriptor_size);
    try std.testing.expectEqual(@as(u32, 2), descriptor.instance_count);
    try std.testing.expectEqual(@as(u32, 1), descriptor.geometry_count);
    const ids: [*]const u64 = @ptrCast(@alignCast(descriptor.entity_express_ids.ptr.?));
    try std.testing.expectEqualSlices(u64, &.{ 100, 4294967396 }, ids[0..2]);
}
