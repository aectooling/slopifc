const std = @import("std");
const t = @import("types.zig");
pub const Element = struct {
    model_id: u32,
    express_id: u64,
    guid: []const u8,
    ifc_class: []const u8,
    name: []const u8,
    storey: []const u8,
    storey_guid: []const u8,
    elevation_m: ?f64,
    pub fn from(p: t.Product) Element {
        return .{ .model_id = p.model, .express_id = p.id, .guid = p.guid, .ifc_class = p.ifc_class, .name = p.name, .storey = p.storey, .storey_guid = p.storey_guid, .elevation_m = p.elevation_m };
    }
};
pub const Kind = enum { hard, clearance };
pub const Finding = struct {
    clash_id: []const u8,
    kind: Kind,
    a: Element,
    b: Element,
    clash_aabb: [2][3]f64,
    contact_point: [3]f64,
    penetration_depth_m: f64,
    clearance_distance_m: f64,
    containment: bool,
    witness_a: [3]f64,
    witness_b: [3]f64,
    pub noinline fn less(_: void, x: Finding, y: Finding) bool {
        if (x.kind != y.kind) return x.kind == .hard;
        if (x.penetration_depth_m != y.penetration_depth_m) return x.penetration_depth_m > y.penetration_depth_m;
        if (x.clearance_distance_m != y.clearance_distance_m) return x.clearance_distance_m < y.clearance_distance_m;
        if (x.a.model_id != y.a.model_id) return x.a.model_id < y.a.model_id;
        if (x.a.express_id != y.a.express_id) return x.a.express_id < y.a.express_id;
        if (x.b.model_id != y.b.model_id) return x.b.model_id < y.b.model_id;
        return x.b.express_id < y.b.express_id;
    }
};
noinline fn key(p: t.Product, buf: []u8) ![]const u8 {
    @branchHint(.cold);
    if (p.guid.len != 0) return p.guid;
    return if (p.digest.len != 0) std.fmt.bufPrint(buf, "{s}#{d}", .{ p.digest[0..@min(12, p.digest.len)], p.id }) else std.fmt.bufPrint(buf, "{d}#{d}", .{ p.model, p.id });
}
noinline fn hashText(h: *std.crypto.hash.sha2.Sha256, text: []const u8) void {
    h.update(text);
}
pub noinline fn uuid(alloc: std.mem.Allocator, kind: Kind, a: t.Product, b: t.Product) ![]const u8 {
    @branchHint(.cold);
    var ka: [64]u8 = undefined;
    var kb: [64]u8 = undefined;
    const x = try key(a, &ka);
    const y = try key(b, &kb);
    const swap = std.mem.order(u8, x, y) == .gt;
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for ([_][]const u8{ "slopifc-clash-v1:", @tagName(kind), ":", if (swap) y else x, ":", if (swap) x else y }) |s| hashText(&h, s);
    var bytes = h.finalResult();
    bytes[6] = bytes[6] & 15 | 0x50;
    bytes[8] = bytes[8] & 63 | 128;
    const hex = std.fmt.bytesToHex(bytes[0..16].*, .lower);
    return std.fmt.allocPrint(alloc, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
}
noinline fn prefix(cls: []const u8, value: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(cls, value);
}
pub fn discipline(cls: []const u8) []const u8 {
    for ([_][]const u8{ "IFCPIPE", "IFCDUCT", "IFCFLOW", "IFCCABLE", "IFCPUMP", "IFCVALVE", "IFCAIR", "IFCDISTRIBUTION" }) |p| if (prefix(cls, p)) return "MEP";
    for ([_][]const u8{ "IFCBEAM", "IFCCOLUMN", "IFCSLAB", "IFCFOOTING", "IFCPILE", "IFCMEMBER", "IFCPLATE" }) |p| if (prefix(cls, p)) return "STR";
    return if (cls.len != 0) "ARC" else "GEN";
}

// The Compare object already contains the STEP-aware UTF-8 JSON string
// encoder and the standard numeric writer. Share both in clash reports.
const Writer = std.Io.Writer;
const string = @import("../edit/compare/result.zig").str;
noinline fn literal(w: *Writer, s: []const u8) !void {
    try w.writeAll(s);
}
noinline fn uint(w: *Writer, n: u64) !void {
    try w.print("{d}", .{n});
}
noinline fn number(w: *Writer, v: f64) !void {
    try w.print("{e}", .{v});
}
pub noinline fn write(w: *Writer, v: anytype) Writer.Error!void {
    @branchHint(.cold);
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .bool => try literal(w, if (v) "true" else "false"),
        .int => try uint(w, v),
        .float => try number(w, v),
        .@"enum" => try string(w, @tagName(v)),
        .optional => if (v) |val| try write(w, val) else try literal(w, "null"),
        .pointer, .array => {
            if (T == []const u8) {
                try string(w, v);
                return;
            }
            try literal(w, "[");
            for (v, 0..) |item, i| {
                if (i > 0) try literal(w, ",");
                try write(w, item);
            }
            try literal(w, "]");
        },
        .@"struct" => {
            inline for (@typeInfo(T).@"struct".field_names, 0..) |name, i| {
                try literal(w, (if (i == 0) "{" else ",") ++ "\"" ++ name ++ "\":");
                if (comptime std.mem.eql(u8, name, "express_id")) {
                    const id = @field(v, name);
                    const quoted = id > (1 << 53) - 1;
                    if (quoted) try literal(w, "\"");
                    try uint(w, id);
                    if (quoted) try literal(w, "\"");
                } else try write(w, @field(v, name));
            }
            try literal(w, "}");
        },
        else => @compileError("unsupported clash JSON field"),
    }
}
