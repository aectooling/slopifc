//! Owned, exact analytic geometry. IDs serialize as decimal strings.
const std = @import("std");
pub const V3 = [3]f64;
pub const Id = struct {
    value: u64,
    pub fn jsonStringify(self: Id, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.print("\"{d}\"", .{self.value});
    }
};
pub const Status = enum { complete, partial, missing, wrong_type, unsupported, malformed, ambiguous, cycle, depth_limit };
pub const Kind = enum(u5) { axis, outline, prism, placement, box, grid_axis };
pub const all_kinds: u32 = 63;
pub const Options = struct {
    kinds: u32 = all_kinds,
    pub fn includes(self: Options, kind: Kind) bool {
        return self.kinds & (@as(u32, 1) << @backingInt(kind)) != 0;
    }
};
pub const Segment = struct {
    type: enum { line, arc, circle, ellipse, polyline },
    a: ?V3 = null,
    b: ?V3 = null,
    points: []const V3 = &.{},
    centre: ?V3 = null,
    normal: ?V3 = null,
    x_axis: ?V3 = null,
    radius: ?f64 = null,
    radius_y: ?f64 = null,
    start: f64 = 0,
    sweep: f64 = 0,
};
pub const Curve = struct {
    segments: []const Segment,
    closed: bool = false,
    /// Internal native-domain intervals for composite sweep trimming. Empty
    /// means that exact parameterization is unsupported, not length-normalized.
    parameter_spans: []const f64 = &.{},
    pub fn jsonStringify(self: Curve, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginObject();
        try json.objectField("segments");
        try json.write(self.segments);
        try json.objectField("closed");
        try json.write(self.closed);
        try json.endObject();
    }
};
pub const Outline = struct { outer: Curve, inner: []const Curve = &.{} };
pub const Frame = struct { origin: V3, x_axis: V3, y_axis: V3, z_axis: V3 };
pub const Record = struct {
    kind: Kind,
    source: enum { authored, derived },
    source_item_id: ?Id = null,
    representation_identifier: ?[]const u8 = null,
    representation_type: ?[]const u8 = null,
    reference: ?[]const u8 = null,
    uncut: bool = false,
    status: Status = .complete,
    reason: ?[]const u8 = null,
    curve: ?Curve = null,
    outline: ?Outline = null,
    frame: ?Frame = null,
    dimensions: ?V3 = null,
    base_elevation: ?f64 = null,
    height: ?f64 = null,
    area: ?f64 = null,
    volume: ?f64 = null,
    tag: ?[]const u8 = null,
    role: ?enum { U, V, W } = null,
    same_sense: ?bool = null,
    /// Additive v1 fields, omitted when inapplicable to preserve older records.
    outline_plane: ?Frame = null,
    faces: ?[]const Outline = null,
    solid: ?bool = null,
    pub fn jsonStringify(self: Record, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginObject();
        inline for (@typeInfo(Record).@"struct".field_names) |name| {
            const value = @field(self, name);
            if (comptime std.mem.eql(u8, name, "outline_plane") or std.mem.eql(u8, name, "faces") or std.mem.eql(u8, name, "solid")) {
                if (value != null) {
                    try json.objectField(name);
                    try json.write(value);
                }
            } else {
                try json.objectField(name);
                try json.write(value);
            }
        }
        try json.endObject();
    }
};
pub const Product = struct { express_id: Id, status: Status = .complete, records: []const Record = &.{} };
pub const Batch = struct {
    arena: std.heap.ArenaAllocator,
    products: []const Product,
    pub fn deinit(self: *Batch) void {
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn writeJson(self: *const Batch, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try std.json.Stringify.value(.{ .format_version = @as(u32, 1), .products = self.products }, .{}, writer);
    }
    pub fn json(self: *const Batch, allocator: std.mem.Allocator) std.mem.Allocator.Error![:0]u8 {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        self.writeJson(&writer.writer) catch return error.OutOfMemory;
        return writer.toOwnedSliceSentinel(0);
    }
};
