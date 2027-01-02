//! Parser ABI for Python and versioned language-neutral geometry exports.
//!
//! Parser exports are private to the Python wheel; see geometry_abi.zig for geometry.
//! `slopifc_close` frees the file and all
//! internal storage; entities and descriptor text are borrowed views that
//! require the file handle. Returned standalone strings are malloc'd except
//! `slopifc_last_error` (thread-local, do not free). Lookups use 0 as not-found.

const std = @import("std");

// The .NET root also imports this root, so both ship the same edit exports.
comptime {
    _ = @import("native_edit_abi.zig");
}

const native_file = @import("native_file.zig");
const reports = @import("native_reports.zig");
const NativeFile = native_file.NativeFile;
const IfcFile = @import("parser/ifc_file.zig").IfcFile;
const parse_error = @import("parser/error.zig");
const record_store = @import("parser/record_store.zig");
const fallbackAttrNameForSchema = @import("schema/attribute_names.zig").attrNameForSchema;
const Schema = @import("schema/metadata.zig").Schema;

const c_allocator = std.heap.c_allocator;
const abi_allocator = c_allocator;

// Shared with the public native ABI without importing its other exports.
pub const Text = extern struct { abi_version: u32 = 1, descriptor_size: u32 = @sizeOf(Text), reserved: u64 = 0, ptr: ?[*]const u8 = null, len: u64 = 0 };

/// Borrow the geometry/clash cancellation flag while Python holds the edit
/// token alive. Null means cancellation was already requested.
pub export fn slopifc_python_cancellation_flag(token: *const @import("native_edit_session.zig").Cancellation) ?*const std.atomic.Value(u32) {
    if (token.requested.load(.acquire) != 0) return null;
    return &token.requested;
}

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

/// What geometry, analytic queries and clash metadata read. Only a best-effort
/// caller gets a file with unreadable records. On `UnreadableRecord` the last
/// error already names the record.
pub fn geometryOf(file: *NativeFile, best_effort: bool) error{ OutOfMemory, UnreadableRecord }!*IfcFile {
    const parsed = file.geometry() catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        setParserError(err);
        return error.UnreadableRecord;
    };
    parsed.usable(best_effort) catch |err| {
        setLastError("#{d}: {s}", .{ parsed.damage.?.id, parse_error.describe(err) });
        return error.UnreadableRecord;
    };
    return parsed;
}

fn setParserError(err: parse_error.Error) void {
    setLastError("{s}", .{parse_error.describe(err)});
}

/// Format an `UnsupportedSchema` last-error message naming the file's declared
/// schema and the known supported schemas.
pub fn setUnsupportedSchemaError(file: *const NativeFile) void {
    var buf: [260]u8 = undefined;
    const shown = record_store.sanitizeSchemaName(&buf, file.store.schema());
    setLastError("UnsupportedSchema: unknown schema '{s}'; known: {s}", .{
        shown,
        record_store.known_schemas_list,
    });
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

/// Caller-owned result for one value path. Text belongs to the open file.
pub const ValueDescriptor = extern struct {
    kind: u8,
    reserved: [7]u8,
    child_count: u64,
    integer: i64,
    real: f64,
    text_ptr: ?[*]const u8,
    text_len: u64,
    ref_id: u64,
    binary_ptr: ?[*]const u8,
    binary_len: u64,
    bit_length: u64,
};
/// SlopIfcValue. It is here because native_abi.zig would add its exports to the Python library.
pub const Value = extern struct { abi_version: u32 = 1, descriptor_size: u32 = @sizeOf(Value), reserved: u64 = 0, value: ValueDescriptor = std.mem.zeroes(ValueDescriptor) };

const VALUE_STATUS = struct {
    const ok: u8 = 0;
    const null_file: u8 = 1;
    const entity_not_found: u8 = 2;
    const empty_path: u8 = 3;
    const invalid_attribute: u8 = 4;
    const not_a_collection: u8 = 5;
    const child_out_of_range: u8 = 6;
    const null_output: u8 = 7;
    const short_buffer: u8 = 8;
    /// Opening a file does not parse values, so a read reports a malformed one.
    const malformed: u8 = 9;
    const out_of_memory: u8 = 10;
};

/// Names the entity in the last error, for the statuses `malformed` and
/// `out_of_memory`.
fn valueError(id: u64, err: native_file.Error) u8 {
    setLastError("#{d}: {s}", .{ id, parse_error.describe(err) });
    return if (err == error.OutOfMemory) VALUE_STATUS.out_of_memory else VALUE_STATUS.malformed;
}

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
    return "slopifc 0.5.0";
}

pub export fn slopifc_c_abi_version() u32 {
    return 8;
}

/// Copies `data`; caller may free immediately.
pub export fn slopifc_open_bytes(data: [*]const u8, len: usize) ?*NativeFile {
    var detail: record_store.OpenErrorDetail = .{};
    return NativeFile.openBytesWithDetail(abi_allocator, data[0..len], &detail) catch |err| {
        if (detail.slice()) |msg| setLastError("{s}", .{msg}) else setParserError(err);
        return null;
    };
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
pub export fn slopifc_open_owned_source(source: ?*?[*]u8, len: usize, out: ?*?*NativeFile) void {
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
    var detail: record_store.OpenErrorDetail = .{};
    handle.* = NativeFile.openOwnedWithDetail(abi_allocator, data[0..len], &detail) catch |err| {
        if (detail.slice()) |msg| setLastError("{s}", .{msg}) else setParserError(err);
        return;
    };
}

pub export fn slopifc_close(file: ?*NativeFile) void {
    if (file) |f| f.close();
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
        7 => @import("geometry_abi.zig").slopifc_native_geometry_report_close(@ptrCast(@alignCast(value))),
        8 => slopifc_free_string(@ptrCast(value)),
        9 => @import("geometry_abi.zig").slopifc_geometry_close(@ptrCast(@alignCast(value))),
        10 => @import("analytic/native.zig").slopifc_analytic_context_close(@ptrCast(@alignCast(value))),
        11 => @import("analytic/native.zig").slopifc_analytic_result_close(@ptrCast(@alignCast(value))),
        12 => @import("semantic/table_abi.zig").slopifc_property_table_close(@ptrCast(@alignCast(value))),
        13 => @import("semantic/table_abi.zig").slopifc_column_table_close(@ptrCast(@alignCast(value))),
        14 => @import("native_clash.zig").slopifc_native_clash_report_close(@ptrCast(@alignCast(value))),
        else => return,
    }
    owner.* = null;
}

/// Thread-local; do not free.
pub export fn slopifc_last_error() [*:0]const u8 {
    last_err_buf[last_err_len] = 0;
    return @ptrCast(&last_err_buf);
}

pub export fn slopifc_file_count(file: ?*NativeFile) u64 {
    const f = file orelse return 0;
    return f.store.count();
}

fn fileSchemaWithAllocator(allocator: std.mem.Allocator, file: ?*NativeFile) ?[*:0]u8 {
    const f = file orelse return cDup(allocator, "");
    return cDup(allocator, f.store.schema());
}

pub export fn slopifc_file_schema(file: ?*NativeFile) ?[*:0]u8 {
    return fileSchemaWithAllocator(abi_allocator, file);
}

/// Owned JSON; release with slopifc_free_string. A null result is an API/OOM error.
pub export fn slopifc_file_validate_json(file: ?*NativeFile, max_diagnostics: u32, work_budget: u64, has_work_budget: u32) ?[*:0]u8 {
    const f = file orelse {
        setLastError("null file", .{});
        return null;
    };
    if (has_work_budget > 1) {
        setLastError("invalid work budget flag", .{});
        return null;
    }
    const json = reports.validationJson(abi_allocator, f, .{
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
pub export fn slopifc_file_georeferencing_json(file: ?*NativeFile) ?[*:0]u8 {
    const f = file orelse {
        setLastError("null file", .{});
        return null;
    };
    const json = reports.georeferencingJson(abi_allocator, f) catch |err| {
        setLastError("{s}", .{@errorName(err)});
        return null;
    };
    setLastError("", .{});
    return json.ptr;
}

pub export fn slopifc_file_by_id(file: ?*NativeFile, id: u64) u64 {
    const f = file orelse return 0;
    if (f.rowById(id) == null) return 0;
    return id;
}

pub export fn slopifc_file_entity_id_at(file: ?*NativeFile, idx: u64) u64 {
    const f = file orelse return 0;
    const row = usizeFromU64(idx) orelse return 0;
    return f.store.idAt(row) orelse 0;
}

/// Copy a bounded source-ordered ID range. No file storage escapes this call.
pub export fn slopifc_file_entity_ids(file: ?*NativeFile, start: u64, out: ?[*]u64, capacity: usize) usize {
    const f = file orelse return 0;
    const output = out orelse return 0;
    if (start >= f.store.count()) return 0;
    const offset: usize = @intCast(start);
    const count = @min(capacity, f.store.count() - offset);
    switch (f.store.express_ids) {
        inline else => |ids| for (ids[offset..][0..count], output[0..count]) |id, *slot| {
            slot.* = id;
        },
    }
    return count;
}

/// Zero when no entity has it, and when memory ran out, which sets the last error.
pub export fn slopifc_file_by_guid(file: ?*NativeFile, guid: [*:0]const u8) u64 {
    const f = file orelse return 0;
    setLastError("", .{});
    const g = std.mem.sliceTo(guid, 0);
    const row = f.rowByGuid(g) catch |err| {
        setParserError(err);
        return 0;
    } orelse return 0;
    return f.store.express_ids.at(row);
}

fn usizeFromU64(value: u64) ?usize {
    if (value > std.math.maxInt(usize)) return null;
    return @intCast(value);
}

fn entityTypeWithAllocator(allocator: std.mem.Allocator, file: ?*NativeFile, id: u64) ?[*:0]u8 {
    const f = file orelse return cDup(allocator, "");
    const row = f.rowById(id) orelse return cDup(allocator, "");
    return cDup(allocator, f.typeName(row));
}

pub export fn slopifc_entity_type(file: ?*NativeFile, id: u64) ?[*:0]u8 {
    return entityTypeWithAllocator(abi_allocator, file, id);
}

/// UINT64_MAX for a record that cannot be read.
pub export fn slopifc_entity_get_attr_count(file: ?*NativeFile, id: u64) u64 {
    const f = file orelse return 0;
    const row = f.rowById(id) orelse return 0;
    return f.attributeCount(row) catch |err| {
        _ = valueError(id, err);
        return std.math.maxInt(u64);
    };
}

fn entityAttrNameWithAllocator(allocator: std.mem.Allocator, file: ?*NativeFile, id: u64, idx: u64) ?[*:0]u8 {
    const f = file orelse return cDup(allocator, "");
    const row = f.rowById(id) orelse return cDup(allocator, "");
    const index = std.math.cast(u16, idx) orelse return cDup(allocator, "");
    if (index >= f.attributeCount(row) catch 0) return cDup(allocator, "");
    var scratch: [24]u8 = undefined;
    // The fallback table is for schemas without generated tables, not for
    // surplus arguments of a type this schema knows.
    const name = attributeName(f, row, index) orelse if (f.schemaType(row) == null)
        fallbackAttrNameForSchema(f.store.schema(), f.typeName(row), index, &scratch)
    else
        std.fmt.bufPrint(&scratch, "_{d}", .{index}) catch unreachable;
    return cDup(allocator, name);
}

pub export fn slopifc_entity_get_attr_name(file: ?*NativeFile, id: u64, idx: u64) ?[*:0]u8 {
    return entityAttrNameWithAllocator(abi_allocator, file, id, idx);
}

/// Null for a type outside the schema and past its last attribute.
pub fn attributeName(file: *const NativeFile, row: u32, index: u16) ?[]const u8 {
    const type_id = file.schemaType(row) orelse return null;
    return file.schema.?.attributeNameAt(type_id, index);
}

pub export fn slopifc_free_string(ptr: ?[*:0]u8) void {
    const p = ptr orelse return;
    const slice = std.mem.span(p);
    abi_allocator.free(slice);
}

// Python-only output-parameter variants of the existing string exports. The
// caller supplies an empty holder, which is populated before native return so
// a pending Python signal cannot lose the allocation. Null output is a no-op.
fn pythonFileSchemaWithAllocator(allocator: std.mem.Allocator, file: ?*NativeFile, out: ?*?[*:0]u8) void {
    if (out) |holder| holder.* = fileSchemaWithAllocator(allocator, file);
}

pub export fn slopifc_python_file_schema(file: ?*NativeFile, out: ?*?[*:0]u8) void {
    pythonFileSchemaWithAllocator(abi_allocator, file, out);
}

/// Borrowed from the file (valid while the file stays open); returns the full
/// UTF-8 schema bytes and byte length without NUL truncation.
pub export fn slopifc_python_file_schema_bytes(file: ?*const NativeFile, out_len: ?*usize) ?[*]const u8 {
    const f = file orelse {
        if (out_len) |len| len.* = 0;
        return null;
    };
    const schema = f.store.schema();
    if (out_len) |len| len.* = schema.len;
    return if (schema.len > 0) schema.ptr else null;
}

/// Borrowed from the file. ctypes copies it before it gives up the GIL.
pub export fn slopifc_python_entity_type(file: ?*const NativeFile, id: u64) ?[*:0]const u8 {
    const f = file orelse return null;
    return f.typeName(f.rowById(id) orelse return null).ptr;
}

/// True if a supported schema release has an entity of this name.
pub export fn slopifc_python_is_entity_type(name: [*:0]const u8) bool {
    for (std.enums.values(Schema)) |schema| if (schema.entityIndex(std.mem.span(name)) != null) return true;
    return false;
}

threadlocal var text_buffer: [1024]u8 = undefined;

/// A string attribute by name, or by position where `name` is null, valid until
/// the next call on this thread. Null for every other value, and for text that
/// C strings cannot carry or that is long: read those as a descriptor.
pub export fn slopifc_python_text(file: ?*NativeFile, id: u64, name: ?[*:0]const u8, index: u64) ?[*:0]const u8 {
    var value: ValueDescriptor = undefined;
    if (name) |wanted| {
        if (slopifc_python_query_named_value(file, id, wanted, &value) < 0) return null;
    } else if (slopifc_entity_query_value(file, id, &.{index}, 1, &value) != VALUE_STATUS.ok) return null;
    if (value.kind != KIND.string or value.text_len >= text_buffer.len) return null;
    const text = if (value.text_ptr) |pointer| pointer[0..@intCast(value.text_len)] else "";
    if (std.mem.indexOfScalar(u8, text, 0) != null) return null;
    @memcpy(text_buffer[0..text.len], text);
    text_buffer[text.len] = 0;
    return text_buffer[0..text.len :0];
}

fn pythonEntityAttrNameWithAllocator(allocator: std.mem.Allocator, file: ?*NativeFile, id: u64, idx: u64, out: ?*?[*:0]u8) void {
    if (out) |holder| holder.* = entityAttrNameWithAllocator(allocator, file, id, idx);
}

pub export fn slopifc_python_entity_get_attr_name(file: ?*NativeFile, id: u64, idx: u64, out: ?*?[*:0]u8) void {
    pythonEntityAttrNameWithAllocator(abi_allocator, file, id, idx, out);
}

pub export fn slopifc_python_file_validate_json(file: ?*NativeFile, max_diagnostics: u32, work_budget: u64, has_work_budget: u32, out: ?*?[*:0]u8) void {
    if (out) |holder| holder.* = slopifc_file_validate_json(file, max_diagnostics, work_budget, has_work_budget);
}

pub export fn slopifc_python_file_georeferencing_json(file: ?*NativeFile, out: ?*?[*:0]u8) void {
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

pub export fn slopifc_python_file_validate_json_with_error(file: ?*NativeFile, max_diagnostics: u32, work_budget: u64, has_work_budget: u32, error_out: ?[*]u8, error_capacity: usize, out: ?*?[*:0]u8) void {
    pythonErrorBuffer(error_out, error_capacity, false);
    const holder = out orelse return;
    holder.* = slopifc_file_validate_json(file, max_diagnostics, work_budget, has_work_budget);
    if (holder.* == null) pythonErrorBuffer(error_out, error_capacity, true);
}

pub export fn slopifc_python_file_georeferencing_json_with_error(file: ?*NativeFile, error_out: ?[*]u8, error_capacity: usize, out: ?*?[*:0]u8) void {
    pythonErrorBuffer(error_out, error_capacity, false);
    const holder = out orelse return;
    holder.* = slopifc_file_georeferencing_json(file);
    if (holder.* == null) pythonErrorBuffer(error_out, error_capacity, true);
}

/// Without schema tables only the concrete type name matches.
pub fn isA(file: *const NativeFile, row: u32, name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(file.typeName(row), name)) return true;
    const instance_type = file.schemaType(row) orelse return false;
    return file.schema.?.isA(instance_type, file.schema.?.entityIndex(name) orelse return false);
}

/// The type hierarchy exists only in the generated tables. An exact match in
/// its place would silently omit every subtype.
fn subtypeSchema(f: *const NativeFile) error{UnsupportedSchema}!Schema {
    return f.schema orelse {
        var buf: [260]u8 = undefined;
        const shown = record_store.sanitizeSchemaName(&buf, f.store.schema());
        setLastError("unsupported IFC schema \"{s}\": subtype queries need a supported schema; query exact types instead", .{shown});
        return error.UnsupportedSchema;
    };
}

/// Fill a single type directly from its source-ordered row index.
fn queryTypeRows(f: *const NativeFile, rows: []const u32, out_buf: ?[*]u64, out_buf_len: usize) u64 {
    const buf = out_buf orelse return rows.len;
    if (out_buf_len >= rows.len) switch (f.store.express_ids) {
        inline else => |ids| for (rows, 0..) |row, i| {
            buf[i] = ids[row];
        },
    };
    return rows.len;
}

/// Two-phase ordered bulk query. A null or short buffer returns the required
/// count without writing. Count indexed rows and resolve inheritance per type,
/// never per entity. Multi-type output needs one source-order membership scan.
///
/// Subtype queries need generated schema tables. Without them the call returns
/// UINT64_MAX, writes no IDs and sets the last error. Exact queries always work.
pub export fn slopifc_file_query_type_ids(
    file: ?*NativeFile,
    type_name: [*:0]const u8,
    include_subtypes: bool,
    out_buf: ?[*]u64,
    out_buf_len: usize,
) u64 {
    return queryTypeIds(file, std.mem.sliceTo(type_name, 0), include_subtypes, out_buf, out_buf_len) catch
        std.math.maxInt(u64);
}

/// Shared by both ABIs. UnsupportedSchema leaves its message in the last error.
pub fn queryTypeIds(file: ?*NativeFile, name: []const u8, include_subtypes: bool, out_buf: ?[*]u64, out_buf_len: usize) error{UnsupportedSchema}!u64 {
    const f = file orelse return 0;
    const schema: ?Schema = if (include_subtypes) try subtypeSchema(f) else null;
    const query_type = if (schema) |s| s.entityIndex(name) else null;
    if (query_type == null) {
        // Exact queries and extension type names match case-insensitively.
        const type_id = f.typeByName(name) orelse return 0;
        return queryTypeRows(f, f.rowsOfType(type_id), out_buf, out_buf_len);
    }

    // Type IDs are u16. Fixed storage avoids heap allocation or a new ABI error
    // path and is independent of the number of instances in the file.
    // Use words directly: StaticBitSet.isSet takes the entire set by value,
    // which can copy its 8 KiB storage on each row with the current compiler.
    var matching: [1024]u64 = @splat(0);
    var required: usize = 0;
    var matched_types: usize = 0;
    var single_rows: []const u32 = &.{};
    for (f.store.present_types) |type_id| {
        if (type_id >= schema.?.entityCount() or !schema.?.isA(type_id, query_type.?)) continue;
        matching[type_id >> 6] |= @as(u64, 1) << @as(u6, @truncate(type_id));
        const rows = f.rowsOfType(type_id);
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
    switch (f.store.express_ids) {
        inline else => |ids| for (ids, f.store.type_ids) |id, type_id| {
            if (matching[type_id >> 6] & (@as(u64, 1) << @as(u6, @truncate(type_id))) != 0) {
                buf[out_index] = id;
                out_index += 1;
            }
        },
    }
    return @intCast(required);
}

pub export fn slopifc_entity_is_a(file: ?*NativeFile, id: u64, type_name: [*:0]const u8) bool {
    const f = file orelse return false;
    const row = f.rowById(id) orelse return false;
    return isA(f, row, std.mem.sliceTo(type_name, 0));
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

/// Everything but `child_count`. Takes a value of a file or of an edited model.
pub fn describeValue(value: anytype, out: *ValueDescriptor) void {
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
        .enum_ => |v| {
            const name = std.mem.trim(u8, v, ".");
            out.kind = KIND.enum_;
            out.text_ptr = name.ptr;
            out.text_len = name.len;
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
        .list => out.kind = KIND.list,
        .typed_wrapper => |v| {
            out.kind = KIND.typed_wrapper;
            out.text_ptr = v.name.ptr;
            out.text_len = v.name.len;
        },
    }
}

/// Leaves `out` as it was on failure.
fn describeFileValue(file: *const NativeFile, value: native_file.Value, out: *ValueDescriptor) native_file.Error!void {
    const count = if (childList(value)) |list| try file.length(list) else |_| 0;
    describeValue(value, out);
    out.child_count = count;
}

// Return the resolved index so Python can walk nested values. A miss falls
// back to the ordinary name map for synthetic names and detailed errors.
pub export fn slopifc_python_query_named_value(
    file: ?*NativeFile,
    id: u64,
    name: [*:0]const u8,
    out: *ValueDescriptor,
) i32 {
    const f = file orelse return -1;
    const row = f.rowById(id) orelse return -1;
    const entity_type = f.schemaType(row) orelse return -1;
    const schema = f.schema.?;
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

const PathError = native_file.Error || error{ EntityNotFound, EmptyPath, InvalidAttribute, NotACollection, ChildOutOfRange };

fn pathStatus(id: u64, err: PathError) u8 {
    return switch (err) {
        error.EntityNotFound => VALUE_STATUS.entity_not_found,
        error.EmptyPath => VALUE_STATUS.empty_path,
        error.InvalidAttribute => VALUE_STATUS.invalid_attribute,
        error.NotACollection => VALUE_STATUS.not_a_collection,
        error.ChildOutOfRange => VALUE_STATUS.child_out_of_range,
        else => |other| valueError(id, other),
    };
}

/// Follow `[attribute_index, child_index, ...]`.
fn valueAt(f: *NativeFile, id: u64, path: ?[*]const u64, path_len: usize) PathError!native_file.Value {
    const row = f.rowById(id) orelse return error.EntityNotFound;
    if (path_len == 0) return error.EmptyPath;
    const indices = (path orelse return error.EmptyPath)[0..path_len];
    var value = try f.attribute(row, indices[0]) orelse return error.InvalidAttribute;
    for (indices[1..]) |index| {
        value = try f.child(try childList(value), index) orelse return error.ChildOutOfRange;
    }
    return value;
}

fn childList(value: native_file.Value) error{NotACollection}!native_file.List {
    return switch (value) {
        .list => |list| list,
        .typed_wrapper => |typed| typed.inner,
        else => error.NotACollection,
    };
}

/// Resolve `[attribute_index, child_index, ...]`. Reading the elements of a
/// list by rising index costs one walk over the list.
pub export fn slopifc_entity_query_value(
    file: ?*NativeFile,
    id: u64,
    path: ?[*]const u64,
    path_len: usize,
    out: ?*ValueDescriptor,
) u8 {
    const descriptor = out orelse return VALUE_STATUS.null_output;
    clearDescriptor(descriptor);
    const f = file orelse return VALUE_STATUS.null_file;
    const value = valueAt(f, id, path, path_len) catch |err| return pathStatus(id, err);
    describeFileValue(f, value, descriptor) catch |err| return valueError(id, err);
    return VALUE_STATUS.ok;
}

/// Copy a bounded range of immediate collection children, or of the entity's
/// attributes for an empty path. Descriptor text is borrowed until file close;
/// callers must copy it while retaining the file.
/// Errors clear written. A malformed child also leaves the descriptors before
/// it filled.
pub export fn slopifc_entity_query_children(
    file: ?*NativeFile,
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
    const output = out orelse return VALUE_STATUS.null_output;
    const list = if (path_len == 0)
        f.attributes(f.rowById(id) orelse return VALUE_STATUS.entity_not_found) orelse return if (start == 0) VALUE_STATUS.ok else VALUE_STATUS.child_out_of_range
    else list: {
        const value = valueAt(f, id, path, path_len) catch |err| return pathStatus(id, err);
        break :list childList(value) catch |err| return pathStatus(id, err);
    };
    const count = f.length(list) catch |err| return valueError(id, err);
    if (start > count) return VALUE_STATUS.child_out_of_range;
    const wanted = @min(capacity, count - start);
    var children = f.elements(list, start) catch |err| return valueError(id, err);
    for (output[0..wanted]) |*descriptor| {
        clearDescriptor(descriptor);
        const child = children.next() catch |err| return valueError(id, err);
        describeFileValue(f, child.?, descriptor) catch |err| return valueError(id, err);
    }
    count_out.* = wanted;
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
    file: ?*NativeFile,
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
    const value = valueAt(f, id, path, path_len) catch |err| return pathStatus(id, err);
    const list = childList(value) catch |err| return pathStatus(id, err);
    var numbers: Numbers = .{};
    numbers.read(f, list, &.{}) catch |err| return valueError(id, err);
    if (numbers.shape.kind == 0) return VALUE_STATUS.ok;
    result.* = numbers.shape;
    const output = out orelse return VALUE_STATUS.ok;
    if (capacity < numbers.count) return VALUE_STATUS.short_buffer;
    numbers = .{};
    numbers.read(f, list, output[0..capacity]) catch |err| return valueError(id, err);
    return VALUE_STATUS.ok;
}

/// One pass over a numeric list or matrix. It stops with kind zero at the first
/// value that does not fit the shape so far.
const Numbers = struct {
    shape: NumericShape = .{},
    count: usize = 0,

    /// Empty `output` only finds the shape.
    fn read(self: *Numbers, f: *NativeFile, list: native_file.List, output: []u64) native_file.Error!void {
        var rows = try f.elements(list, 0);
        while (try rows.next()) |row| {
            const fits = if (row == .list) matrix: {
                const before = self.count;
                var columns = try f.elements(row.list, 0);
                while (try columns.next()) |number| if (!self.add(number, output)) break :matrix false;
                const width = self.count - before;
                if (self.shape.rows == 0) self.shape.columns = width;
                break :matrix width != 0 and self.shape.columns == width;
            } else self.shape.columns == 0 and self.add(row, output);
            if (!fits) {
                self.shape = .{};
                return;
            }
            self.shape.rows += 1;
        }
    }

    fn add(self: *Numbers, number: native_file.Value, output: []u64) bool {
        const kind = switch (number) {
            .integer => KIND.integer,
            .real => KIND.real,
            else => return false,
        };
        if (self.count == 0) self.shape.kind = kind;
        if (self.shape.kind != kind) return false;
        if (output.len != 0) output[self.count] = switch (number) {
            .integer => |v| @bitCast(v),
            .real => |v| @bitCast(v),
            else => unreachable,
        };
        self.count += 1;
        return true;
    }
};

comptime {
    _ = slopifc_version;
    _ = @import("geometry_abi.zig");
    _ = @import("geometry_batch_abi.zig");
    _ = slopifc_open_bytes;
    _ = slopifc_close;
    _ = slopifc_last_error;
    _ = slopifc_file_count;
    _ = slopifc_file_schema;
    _ = slopifc_python_file_schema_bytes;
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

test "c_abi: surplus arguments are named by position, not after another schema" {
    const file = try NativeFile.openBytes(std.testing.allocator, @import("testing/step_fixture.zig").document("IFC2X3", &.{
        "#1=IFCWALL('a',$,$,$,$,$,$,$,.STANDARD.);",
    }));
    defer file.close();
    inline for (.{ .{ 7, "Tag" }, .{ 8, "_8" } }) |expected| {
        const name = entityAttrNameWithAllocator(std.testing.allocator, file, 1, expected[0]).?;
        defer std.testing.allocator.free(std.mem.span(name));
        try std.testing.expectEqualStrings(expected[1], std.mem.span(name));
    }
}

test "c_abi: unknown-schema fallback attribute names respect schema family" {
    const doc = @import("testing/step_fixture.zig").document;
    const entities = .{
        "#1=IFCSPACE('s',$,'Room',$,$,$,$,$,.ELEMENT.,.INTERNAL.,0.15);",
        "#2=IFCWALL('w',$,'Wall',$,$,$,$,'T1',.STANDARD.);",
    };
    const cases = .{
        .{ "IFC2X2", 1, 9, "InteriorOrExteriorSpace" },
        .{ "IFC2X2", 1, 10, "ElevationWithFlooring" },
        .{ "IFC2X2", 2, 8, "_8" },
        .{ "IFC2X2_FINAL", 1, 9, "InteriorOrExteriorSpace" },
        .{ "IFC4X3", 1, 9, "PredefinedType" },
        .{ "IFC4X3", 1, 10, "ElevationWithFlooring" },
        .{ "IFC4X3", 2, 8, "PredefinedType" },
        .{ "CUSTOM_SCHEMA", 1, 9, "_9" },
        .{ "CUSTOM_SCHEMA", 1, 10, "ElevationWithFlooring" },
        .{ "CUSTOM_SCHEMA", 2, 8, "_8" },
    };
    inline for (cases) |c| {
        const file = try NativeFile.openBytes(std.testing.allocator, doc(c[0], &entities));
        defer file.close();
        const name = entityAttrNameWithAllocator(std.testing.allocator, file, c[1], c[2]).?;
        defer std.testing.allocator.free(std.mem.span(name));
        try std.testing.expectEqualStrings(c[3], std.mem.span(name));
    }
}

test "c_abi: text, type and record reads for Python" {
    const long: [1024]u8 = @splat('x');
    const src = "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;#1=IFCCARTESIANPOINT((1.0,2.0));#2=IfcWall('g',$,'\xe9','" ++ &long ++ "',#1,$,$,'a\\X\\00b',.STANDARD.);#4=IFCFACEOUTERBOUND(#1,.T.);ENDSEC;END-ISO-10303-21;";
    const f = slopifc_open_bytes(src.ptr, src.len) orelse return error.AbiOpenFailed;
    defer slopifc_close(f);
    const eql = std.testing.expectEqualStrings;
    const eq = std.testing.expectEqual;

    try eql("IfcWall", std.mem.span(slopifc_python_entity_type(f, 2).?));
    try eql("IFCFACEOUTERBOUND", std.mem.span(slopifc_python_entity_type(f, 4).?));
    try std.testing.expect(slopifc_python_entity_type(f, 9) == null and slopifc_python_entity_type(null, 2) == null);

    try eql("g", std.mem.span(slopifc_python_text(f, 2, "GlobalId", 0).?));
    try eql("\xe9", std.mem.span(slopifc_python_text(f, 2, null, 2).?));
    // Too long, a reference, a NUL, an enumeration, no such name, position or file.
    for ([_]u64{ 1, 3, 4, 7, 8, 9 }) |index| try std.testing.expect(slopifc_python_text(f, 2, null, index) == null);
    try std.testing.expect(slopifc_python_text(f, 2, "Nope", 0) == null and slopifc_python_text(null, 2, "Name", 0) == null);

    try std.testing.expect(slopifc_python_is_entity_type("IfcWall") and slopifc_python_is_entity_type("IFCALIGNMENT"));
    try std.testing.expect(!slopifc_python_is_entity_type("IfcNope") and !slopifc_python_is_entity_type("IfcLabel"));

    var record: [4]ValueDescriptor = undefined;
    var written: usize = undefined;
    try eq(VALUE_STATUS.ok, slopifc_entity_query_children(f, 2, null, 0, 6, &record, record.len, &written));
    try eq(@as(usize, 3), written);
    try eq(KIND.string, record[1].kind);
    try eq(KIND.enum_, record[2].kind);
    // Packed records have no argument list of their own.
    try eq(VALUE_STATUS.ok, slopifc_entity_query_children(f, 4, null, 0, 0, &record, record.len, &written));
    try eq(@as(usize, 2), written);
    try eq(KIND.ref_, record[0].kind);
    try eq(KIND.enum_, record[1].kind);
    try eq(VALUE_STATUS.child_out_of_range, slopifc_entity_query_children(f, 4, null, 0, 3, &record, record.len, &written));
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

test "c_abi: slopifc_python_file_schema_bytes preserves embedded NUL bytes" {
    const src = "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4\\X\\00XYZ'));ENDSEC;DATA;#5=IFCWALL('w',$,$,$,$,$,$,$,$);ENDSEC;END-ISO-10303-21;";
    const f = slopifc_open_bytes(src.ptr, src.len) orelse return error.AbiOpenFailed;
    defer slopifc_close(f);
    var len: usize = 0;
    const ptr = slopifc_python_file_schema_bytes(f, &len) orelse return error.MissingSchema;
    try std.testing.expectEqual(@as(usize, 8), len);
    try std.testing.expectEqualStrings("IFC4\x00XYZ", ptr[0..len]);
}
