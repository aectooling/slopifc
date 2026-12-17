//! Test-only wasm32 probe over the actual production ABI types. It is compiled
//! separately, so none of these exports are added to the published module.
const std = @import("std");
const abi = @import("abi");

const clash = @import("clash");
const wire = clash.Wire(abi.Span);
const types = .{
    abi.Span,
    abi.ModelInfo,
    abi.MemoryStats,
    abi.MetadataDescriptor,
    abi.SemanticIndexDescriptor,
    abi.RenderDescriptor,
    abi.ColumnDescriptor,
    abi.ValueDescriptor,
    abi.ConversionInfo,
    abi.ValueCursor,
    abi.EditSummary,
    clash.Request,
    wire.Meta,
    wire.Model,
    wire.Ingest,
    wire.Page,
    wire.Info,
    wire.Member,
};

var span: abi.Span = .{};
var model_info: abi.ModelInfo = .{};
var memory_stats: abi.MemoryStats = .{};
var metadata: abi.MetadataDescriptor = .{};
var semantic: abi.SemanticIndexDescriptor = .{};
var render: abi.RenderDescriptor = .{};
var column: abi.ColumnDescriptor = .{};
var value: abi.ValueDescriptor = .{};
var conversion: abi.ConversionInfo = .{};
var cursor: abi.ValueCursor = .{};
var edit_summary: abi.EditSummary = .{};
var buffer: [4096]u8 align(8) = @splat(0);

fn storage(comptime T: type) *T {
    if (T == abi.Span) return &span;
    if (T == abi.ModelInfo) return &model_info;
    if (T == abi.MemoryStats) return &memory_stats;
    if (T == abi.MetadataDescriptor) return &metadata;
    if (T == abi.SemanticIndexDescriptor) return &semantic;
    if (T == abi.RenderDescriptor) return &render;
    if (T == abi.ColumnDescriptor) return &column;
    if (T == abi.ValueDescriptor) return &value;
    if (T == abi.ConversionInfo) return &conversion;
    if (T == abi.ValueCursor) return &cursor;
    if (T == abi.EditSummary) return &edit_summary;
    if (T == clash.Request) return &struct {
        var instance: T = .{};
    }.instance;
    if (T == wire.Meta) return &struct {
        var instance: T = .{};
    }.instance;
    if (T == wire.Model) return &struct {
        var instance: T = .{};
    }.instance;
    if (T == wire.Ingest) return &struct {
        var instance: T = .{};
    }.instance;
    if (T == wire.Page) return &struct {
        var instance: T = .{};
    }.instance;
    if (T == wire.Info) return &struct {
        var instance: T = .{};
    }.instance;
    if (T == wire.Member) return &struct {
        var instance: T = .{};
    }.instance;
    @compileError("missing test storage");
}

export fn probe_count() u32 {
    return types.len;
}

export fn probe_size(id: u32) u32 {
    inline for (types, 0..) |T, i| {
        if (id == i) return @sizeOf(T);
    }
    unreachable;
}

export fn probe_field_count(id: u32) u32 {
    inline for (types, 0..) |T, i| {
        if (id == i) return @typeInfo(T).@"struct".field_names.len;
    }
    unreachable;
}

export fn probe_field_name(id: u32, field: u32) u32 {
    inline for (types, 0..) |T, i| {
        if (id == i) {
            inline for (@typeInfo(T).@"struct".field_names, 0..) |name, n| {
                if (field == n) return @intFromPtr(name.ptr);
            }
        }
    }
    unreachable;
}

export fn probe_field_name_length(id: u32, field: u32) u32 {
    inline for (types, 0..) |T, i| {
        if (id == i) {
            inline for (@typeInfo(T).@"struct".field_names, 0..) |name, n| {
                if (field == n) return name.len;
            }
        }
    }
    unreachable;
}

export fn probe_field_offset(id: u32, field: u32) u32 {
    inline for (types, 0..) |T, i| {
        if (id == i) {
            inline for (@typeInfo(T).@"struct".field_names, 0..) |name, n| {
                if (field == n) return @offsetOf(T, name);
            }
        }
    }
    unreachable;
}

// Distinguish equally sized fields too (e.g. i64, u64, f64 and Span).
export fn probe_field_type(id: u32, field: u32) u32 {
    inline for (types, 0..) |T, i| {
        if (id == i) {
            inline for (@typeInfo(T).@"struct".field_types, 0..) |Field, n| {
                if (field == n) {
                    if (Field == [6]u32) return 6;
                    if (Field == u32) return 1;
                    if (Field == abi.Span) return 2;
                    if (Field == i64) return 3;
                    if (Field == f64) return 4;
                    if (Field == u64) return 5;
                    @compileError("unhandled ABI field type");
                }
            }
        }
    }
    unreachable;
}

export fn probe_reset(id: u32) void {
    inline for (types, 0..) |T, i| {
        if (id == i) {
            storage(T).* = .{};
            return;
        }
    }
    unreachable;
}

export fn probe_pointer(id: u32) u32 {
    inline for (types, 0..) |T, i| {
        if (id == i) return @intFromPtr(storage(T));
    }
    unreachable;
}

export fn probe_buffer() u32 {
    return @intFromPtr(&buffer);
}

export fn probe_copy(id: u32, destination: [*]u8) void {
    inline for (types, 0..) |T, i| {
        if (id == i) {
            @memcpy(destination[0..@sizeOf(T)], std.mem.asBytes(storage(T)));
            return;
        }
    }
    unreachable;
}

// Exercise the real cursor layout across the adapter's save/restore boundary.
export fn probe_cursor_next(input: *align(1) abi.ValueCursor, out: *align(1) abi.ValueDescriptor) i32 {
    if (input.end != 99 or input.region != 7 or input.generation != 42 or input.revision != 0x100000002) return -1;
    if (input.offset == 17) {
        input.offset = 42;
        out.* = value;
        return 0;
    }
    if (input.offset == 42) {
        input.offset = 99;
        out.* = .{ .kind = 12 };
        return 0;
    }
    return -1;
}

fn setField(comptime FieldType: type, id: u32, field: u32, v: FieldType) void {
    inline for (types, 0..) |T, i| {
        if (id == i) {
            const info = @typeInfo(T).@"struct";
            inline for (info.field_names, info.field_types, 0..) |name, Field, n| {
                if (Field == FieldType and field == n) {
                    @field(storage(T), name) = v;
                    return;
                }
            }
        }
    }
    unreachable;
}

export fn probe_set_u32(id: u32, field: u32, v: u32) void {
    setField(u32, id, field, v);
}

export fn probe_set_span(id: u32, field: u32, ptr: u32, len: u32) void {
    setField(abi.Span, id, field, .{ .ptr = ptr, .len = len });
}

export fn probe_set_i64(id: u32, field: u32, v: i64) void {
    setField(i64, id, field, v);
}

export fn probe_set_u64(id: u32, field: u32, v: u64) void {
    setField(u64, id, field, v);
}

export fn probe_set_f64(id: u32, field: u32, v: f64) void {
    setField(f64, id, field, v);
}
