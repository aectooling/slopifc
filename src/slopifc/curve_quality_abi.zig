//! Optional, versioned curve sampling descriptor shared by both native libraries.
const std = @import("std");
const quality = @import("geom/curve_quality.zig");

pub const Options = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Options),
    chord_error_metres: f64,
    max_angle_radians: f64 = 0.1,
    max_segments: u32 = 4096,
    reserved: u32 = 0,
};

pub fn decode(options: ?*align(1) const Options) error{InvalidOptions}!?quality.Options {
    const input = options orelse return null;
    if (@intFromPtr(input) % @alignOf(Options) != 0 or
        input.abi_version != 1 or input.descriptor_size != @sizeOf(Options)) return error.InvalidOptions;
    if (input.reserved != 0) return error.InvalidOptions;
    const result: quality.Options = .{
        .chord_error_metres = input.chord_error_metres,
        .max_angle_radians = input.max_angle_radians,
        .max_segments = input.max_segments,
    };
    try result.validate();
    return result;
}

comptime {
    std.debug.assert(@sizeOf(Options) == 32);
    std.debug.assert(@offsetOf(Options, "chord_error_metres") == 8);
}
