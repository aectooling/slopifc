//! Native conversion, analytic queries and georeferencing (M4-C) on an edit
//! owner. The committed revision is pinned under the owner lock, then read
//! without it, so commit, undo, redo and clear-history may advance the owner
//! while output is produced. Every result is owned by the caller and outlives
//! the pin and the owner.
//!
//! A C ABI export is follow-up work. It will advertise the symbolic feature
//! `SLOPIFC_EDIT_FEATURE_LIVE_OUTPUTS`, whose bit is assigned at merge.
const std = @import("std");
const session = @import("native_edit_session.zig");
const live = @import("edit/live_outputs.zig");
const conversion = @import("conversion.zig");
const geom_scope = @import("geom/scope.zig");
const pins = session.pins;

pub const Request = struct {
    /// Null pins the current revision; otherwise it must equal the current
    /// stamp, or the request fails with EndpointExpired.
    expected: ?pins.Stamp = null,
    cancellation: ?*const session.Cancellation = null,
    /// Conversion metadata name, borrowed for the call.
    source_name: []const u8 = "model.ifc",

    fn options(self: Request) live.Options {
        return .{
            .source_name = self.source_name,
            .cancellation = if (self.cancellation) |token| .{ .context = token, .is_cancelled = cancelled } else null,
        };
    }
};

fn cancelled(context: *const anyopaque) bool {
    const token: *const session.Cancellation = @ptrCast(@alignCast(context));
    return token.requested.load(.acquire) != 0;
}

/// Conversion of a retained pin. Keep `handle` alive for the call.
pub fn convertPin(allocator: std.mem.Allocator, handle: session.Pin, format: conversion.Format, outputs: conversion.Outputs, geom_options: geom_scope.ConvertGeomOptions, request: Request) !conversion.Result {
    var borrow = try handle.borrow();
    defer borrow.end();
    return live.convert(allocator, &borrow, format, outputs, geom_options, request.options());
}

/// Pin the owner's committed revision and convert it into `outputs`.
pub fn convert(allocator: std.mem.Allocator, owner: *session.Owner, format: conversion.Format, outputs: conversion.Outputs, geom_options: geom_scope.ConvertGeomOptions, request: Request) !conversion.Result {
    const handle = try owner.acquirePin(request.expected);
    defer handle.release();
    return convertPin(allocator, handle, format, outputs, geom_options, request);
}

pub fn analyticJsonPin(allocator: std.mem.Allocator, handle: session.Pin, ids: []const u64, kinds: u32, request: Request) ![:0]u8 {
    var borrow = try handle.borrow();
    defer borrow.end();
    return live.analyticJson(allocator, &borrow, ids, kinds, request.options());
}

/// Analytic query JSON of the owner's committed revision.
pub fn analyticJson(allocator: std.mem.Allocator, owner: *session.Owner, ids: []const u64, kinds: u32, request: Request) ![:0]u8 {
    const handle = try owner.acquirePin(request.expected);
    defer handle.release();
    return analyticJsonPin(allocator, handle, ids, kinds, request);
}

pub fn georeferencingJsonPin(allocator: std.mem.Allocator, handle: session.Pin, request: Request) ![:0]u8 {
    var borrow = try handle.borrow();
    defer borrow.end();
    return live.georeferencingJson(allocator, &borrow, request.options());
}

/// Georeferencing JSON of the owner's committed revision.
pub fn georeferencingJson(allocator: std.mem.Allocator, owner: *session.Owner, request: Request) ![:0]u8 {
    const handle = try owner.acquirePin(request.expected);
    defer handle.release();
    return georeferencingJsonPin(allocator, handle, request);
}
