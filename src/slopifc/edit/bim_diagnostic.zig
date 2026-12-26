//! Describe the same input types in the JSON and tuple decoders. Build the
//! path as recursion unwinds, without allocating or retaining request data.
const std = @import("std");
const Diagnostic = @This();
const site = @import("bim_site.zig");

buf: [256]u8 = undefined,
start: usize = 256,

pub fn text(self: *const Diagnostic) []const u8 {
    return self.buf[self.start..];
}

pub fn prepend(self: *Diagnostic, part: []const u8) void {
    if (part.len > self.start) return;
    self.start -= part.len;
    @memcpy(self.buf[self.start..][0..part.len], part);
}

pub fn field(self: *Diagnostic, name: []const u8) void {
    // Subdivision counts have tighter bounds than their wire type, even
    // when a negative number or a non-integer fails before layout.
    if (std.mem.eql(u8, name, "columns") or std.mem.eql(u8, name, "rows")) {
        self.* = .{};
        self.prepend(if (name[0] == 'c') site.column_limit else site.row_limit);
    } else self.prepend(name);
    self.prepend(".");
}

pub fn index(self: *Diagnostic, i: usize) void {
    var tmp: [24]u8 = undefined;
    self.prepend(std.fmt.bufPrint(&tmp, "[{d}]", .{i}) catch unreachable);
}

pub fn expected(self: *Diagnostic, description: []const u8) void {
    if (self.text().len == 0) {
        self.prepend(description);
        self.prepend(": expected ");
    }
}

pub fn names(comptime fields: anytype) []const u8 {
    var list: []const u8 = "";
    for (fields, 0..) |name, i| list = list ++ (if (i == 0) "" else ", ") ++ name;
    return list;
}

pub fn describe(comptime T: type) []const u8 {
    if (T == u64) return "a positive entity ID";
    if (T == u32) return "an unsigned 32-bit integer";
    if (T == f64) return "a finite number";
    if (T == bool) return "a boolean";
    if (T == []const u8) return "a string";
    if (T == [2]f64) return "a 2D point [x, y] with two numbers";
    if (T == [4]f64) return "four numbers [r, g, b, a]";
    return switch (@typeInfo(T)) {
        .optional => |opt| describe(opt.child),
        .@"enum" => |e| "one of " ++ names(e.field_names),
        .@"struct" => "an object",
        .array => |arr| std.fmt.comptimePrint("an array of {d} items", .{arr.len}),
        .pointer => "an array",
        else => @compileError("unsupported BIM field"),
    };
}
