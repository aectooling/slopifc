//! IDS1 wire layout (all integers little endian). Header: magic, version,
//! string pool byte length, matcher/state/facet/spec record counts. Sections
//! follow contiguously; strings have a u32 byte count followed by UTF-8.
//! Matchers are conjunctive runs. Enumerations form one choice, patterns another.
const std = @import("std");
const nfa = @import("nfa.zig");
pub const Matcher = [4]u32; // op, string offset or state index, state count, more
pub const Facet = [6]u32; // kind, cardinality, first/second/third matcher, datatype offset or relation code
pub const Spec = [9]u32; // id, name, schemas, min, max, app start/count, req start/count
pub const Kind = enum(u32) { entity, attribute, property, material, classification, partOf };
pub const Card = enum(u32) { required, optional, prohibited };
pub const Op = enum(u32) { any, simple, enumeration, minInclusive, maxInclusive, minExclusive, maxExclusive, length, minLength, maxLength, prefix, suffix, contains, pattern, unsupported_pattern };
fn within(start: u32, count: u32, len: usize) bool {
    return start <= len and count <= len - start;
}
fn table(comptime T: type, rest: *[]const u8, count: u32) ![]align(1) const T {
    if (count > rest.len / @sizeOf(T)) return error.InvalidProgram;
    const n = count * @sizeOf(T);
    const bytes = rest.*[0..n];
    rest.* = rest.*[n..];
    return std.mem.bytesAsSlice(T, bytes);
}
pub const Program = struct {
    pool: []const u8,
    matchers: []align(1) const Matcher,
    states: []align(1) const nfa.State,
    facets: []align(1) const Facet,
    specs: []align(1) const Spec,
    pub fn string(p: Program, offset: u32) []const u8 {
        const n = std.mem.readInt(u32, p.pool[offset..][0..4], .little);
        return p.pool[offset + 4 ..][0..n];
    }
    fn checkString(p: Program, offset: u32, checked: *usize) !void {
        if (!within(offset, 4, p.pool.len)) return error.InvalidProgram;
        const n = std.mem.readInt(u32, p.pool[offset..][0..4], .little);
        if (n > 16 * 1024 * 1024 - checked.*) return error.InvalidProgram;
        checked.* += n;
        if (!within(offset + 4, n, p.pool.len) or !std.unicode.utf8ValidateSlice(p.string(offset))) return error.InvalidProgram;
    }
};
pub fn decode(input: []const u8) !Program {
    @branchHint(.cold);
    if (comptime @import("builtin").target.cpu.arch.endian() != .little) @compileError("IDS1 requires a little-endian host");
    if (input.len < 28 or input.len > 8 * 1024 * 1024 or !std.mem.eql(u8, input[0..4], "IDS1")) return error.InvalidProgram;
    const h = std.mem.bytesAsSlice(u32, input[4..28]);
    if (h[0] != 1 or h[1] > input.len - 28 or h[2] == 0 or h[2] > 65536 or h[4] > 8192 or h[5] == 0 or h[5] > 64) return error.InvalidProgram;
    var rest = input[28 + h[1] ..];
    const p: Program = .{ .pool = input[28..][0..h[1]], .matchers = try table(Matcher, &rest, h[2]), .states = try table(nfa.State, &rest, h[3]), .facets = try table(Facet, &rest, h[4]), .specs = try table(Spec, &rest, h[5]) };
    if (rest.len != 0 or p.matchers[0][0] != 0 or p.matchers[0][3] != 0) return error.InvalidProgram;
    // Bound validation time as well as input size when records reuse offsets.
    var checked: usize = 0;
    for (p.matchers, 0..) |m, i| {
        if (m[0] > 14 or m[3] > 1 or (m[3] != 0 and i + 1 == p.matchers.len)) return error.InvalidProgram;
        if (m[0] == 13) {
            if (!within(m[1], m[2], p.states.len) or !nfa.valid(p.states[m[1]..][0..m[2]])) return error.InvalidProgram;
        } else {
            try p.checkString(m[1], &checked);
        }
    }
    for (p.facets) |f| {
        if (f[0] > 5 or f[1] > 2) return error.InvalidProgram;
        for (f[2..5]) |i| if (i >= p.matchers.len) return error.InvalidProgram;
        if (f[0] == 5) {
            if (f[5] > 6) return error.InvalidProgram;
        } else try p.checkString(f[5], &checked);
    }
    for (p.specs) |s| {
        try p.checkString(s[0], &checked);
        try p.checkString(s[1], &checked);
        if (s[2] == 0 or s[2] > 7 or s[3] > s[4] or !within(s[5], s[6], p.facets.len) or !within(s[7], s[8], p.facets.len)) return error.InvalidProgram;
    }
    return p;
}
