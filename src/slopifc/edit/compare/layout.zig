//! Layout fingerprint of the types the WASM Compare object reads through
//! the main module's snapshots (M7 C1b).
//!
//! The Compare object (`wasm/compare_exports.zig`) is a separate compilation
//! of the same sources, and Zig gives non-extern structs no layout guarantee
//! across compilations. Both modules compute this fingerprint at comptime;
//! the main module exports its value (`slopifc_wasm_edit_compare_layout`) and
//! the object refuses its first view bind on a mismatch, so a drifted build
//! option (`single_threaded`, runtime safety, PIC) or a reordered field fails
//! loudly instead of misreading memory. The optimize mode itself is not
//! hashed, because the object builds ReleaseSmall beside a ReleaseFast main
//! module. Runtime safety is hashed, because it adds safety tags to bare
//! unions. The hash catches changed sizes, alignments and struct field
//! offsets. It cannot see a union tag or payload that moves while those stay
//! the same. Declares no exports.
//!
//! Coverage: every type reachable from `roots` through struct and union
//! fields, pointers, slices, optionals, arrays and error-union payloads, to a
//! fixed point (`ExpressIdColumn`, the overlay's maps, array lists, bit sets,
//! bulk batches, arena, pending transaction and header patches, `Schema`,
//! the registry's lists and their items). Each type contributes its kind,
//! size and alignment; a struct its layout and each runtime field's name,
//! offset and type; a union its layout, field count, each field's name and
//! type (no offsets: every field starts at 0) and its tag type; an enum its
//! field count and each field's name and discriminant value,
//! its tag type and mode; a pointer, optional, array or integer its own
//! shape. Every name and other variable-length value is length-prefixed, so
//! no two sequences of names hash the same input. Types are referenced by
//! discovery position, not `@typeName`: anonymous and generic type names are
//! numbered per compilation and would never match.
const std = @import("std");
const builtin = @import("builtin");
const pin = @import("../pin.zig");
const read = @import("../reader.zig");
const overlay = @import("../overlay.zig");
const RecordStore = @import("../../parser/record_store.zig").RecordStore;

/// The snapshot and its registry, the frozen overlay and reader it carries,
/// and the record store behind them.
pub const roots = .{ pin.Snapshot, pin.Registry, pin.Stamp, pin.Stats, read.Reader, overlay.EditOverlay, overlay.Base, RecordStore };

const max_types = 1024;

fn sized(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"fn", .@"opaque", .type, .comptime_int, .comptime_float, .enum_literal, .null, .undefined, .noreturn, .void => false,
        else => true,
    };
}

/// Types `T` refers to directly.
fn children(comptime T: type) []const type {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| blk: {
            var out: []const type = &.{};
            for (s.field_types, s.field_attrs) |F, attrs| {
                if (!attrs.@"comptime") out = out ++ &[_]type{F};
            }
            break :blk out;
        },
        .@"union" => |u| u.field_types ++ (if (u.tag_type) |tag| &[_]type{tag} else &[_]type{}),
        .pointer => |p| &.{p.child},
        .optional => |o| &.{o.child},
        .array => |a| &.{a.child},
        .error_union => |e| &.{e.payload},
        .@"enum" => |e| &.{e.tag_type},
        else => &.{},
    };
}

/// Position of `T` in `list`: references hash by discovery order, never by
/// `@typeName`, whose anonymous and generic names carry numbering that
/// differs between the two compilations.
fn indexOf(comptime list: []const type, comptime T: type) u64 {
    for (list, 0..) |C, i| if (C == T) return i;
    return std.math.maxInt(u64);
}

fn put(h: *std.hash.Wyhash, value: u64) void {
    h.update(std.mem.asBytes(&value));
}

/// A variable-length value: its length, then its bytes.
fn text(h: *std.hash.Wyhash, bytes: []const u8) void {
    put(h, bytes.len);
    h.update(bytes);
}

fn hashType(h: *std.hash.Wyhash, comptime list: []const type, comptime T: type) void {
    const info = @typeInfo(T);
    text(h, @tagName(info));
    if (sized(T)) {
        put(h, @sizeOf(T));
        put(h, @alignOf(T));
    }
    switch (info) {
        .@"struct" => |st| {
            text(h, @tagName(st.layout));
            for (st.field_names, st.field_types, st.field_attrs) |name, F, attrs| {
                if (attrs.@"comptime") continue;
                text(h, name);
                put(h, @offsetOf(T, name));
                put(h, indexOf(list, F));
            }
        },
        .@"union" => |u| {
            // Size and alignment come from the shared prefix; a tag or payload
            // that moves inside an unchanged size is not visible here.
            text(h, @tagName(u.layout));
            put(h, u.field_names.len);
            for (u.field_names, u.field_types) |name, F| {
                text(h, name);
                put(h, indexOf(list, F));
            }
            if (u.tag_type) |tag| put(h, indexOf(list, tag));
        },
        .pointer => |ptr| {
            text(h, @tagName(ptr.size));
            put(h, indexOf(list, ptr.child));
        },
        .optional => |o| put(h, indexOf(list, o.child)),
        .array => |arr| {
            put(h, arr.len);
            put(h, indexOf(list, arr.child));
        },
        .error_union => |e| put(h, indexOf(list, e.payload)),
        .@"enum" => |e| {
            text(h, @tagName(e.mode));
            put(h, e.field_names.len);
            for (e.field_names, e.field_values) |name, value| {
                text(h, name);
                const wide: i128 = value;
                h.update(std.mem.asBytes(&wide));
            }
            put(h, indexOf(list, e.tag_type));
        },
        .int => |i| {
            put(h, i.bits);
            text(h, @tagName(i.signedness));
        },
        else => {},
    }
}

/// All types reachable from `roots`, each once, in discovery order.
pub const covered: []const type = blk: {
    @setEvalBranchQuota(10_000_000);
    var queue: []const type = &.{};
    for (roots) |T| queue = queue ++ &[_]type{T};
    var next: usize = 0;
    while (next < queue.len) : (next += 1) {
        for (children(queue[next])) |C| {
            const seen = for (queue) |Q| {
                if (Q == C) break true;
            } else false;
            if (!seen) queue = queue ++ &[_]type{C};
        }
        if (queue.len > max_types) @compileError("layout fingerprint: too many reachable types");
    }
    break :blk queue;
};

pub fn fingerprintOf(comptime list: []const type, comptime single_threaded: bool) u64 {
    @setEvalBranchQuota(10_000_000);
    var h = std.hash.Wyhash.init(0xc1b);
    h.update(&.{ @intFromBool(single_threaded), @intFromBool(std.debug.runtime_safety), @intFromBool(builtin.position_independent_code) });
    for (list) |T| hashType(&h, list, T);
    return h.final();
}

pub const fingerprint: u64 = fingerprintOf(covered, builtin.single_threaded);
