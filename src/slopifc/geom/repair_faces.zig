//! Opt-in STEP rewrite for warped, single-bound IfcFacetedBrep faces.
//! Only change the shell member list and private polygon loops. Existing
//! point, face, bound and product IDs remain valid. No points move.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const Scanner = @import("../edit/ref_scan.zig").Scanner;
const mapping = @import("mapping.zig");
const IfcFile = parser.IfcFile;
const Writer = std.Io.Writer;

pub const Result = struct {
    faces_split: usize = 0,
    triangles: usize = 0,
    precision: f64,
};

// Coarsest explicit 3D precision so an unrelated, finer context cannot
// trigger a rewrite. Distances are measured in the original project units.
fn threshold(file: *const IfcFile) f64 {
    var contexts = file.byType("IFCGEOMETRICREPRESENTATIONCONTEXT");
    var maximum: f64 = 0;
    while (contexts.next()) |context| {
        const dim = context.valueAt(2) orelse continue;
        if (dim != .integer or dim.integer != 3) continue;
        const value = (context.valueAt(3) orelse continue).asReal() orelse continue;
        if (std.math.isFinite(value)) maximum = @max(maximum, value);
    }
    return if (maximum > 0) maximum else 1e-5;
}

// A diagonal must be new in every shell using this face, including when
// two IFC point IDs describe the same position. Canonicalize signed zero.
const Key = [3]u64;
const Edge = [2]Key;
fn key(file: *const IfcFile, id: u64) ?Key {
    const p = file.cartesianPointAt(id) orelse return null;
    if (p.n != 3) return null;
    var k: Key = undefined;
    for (&k, p.c) |*v, x| {
        if (!std.math.isFinite(x)) return null;
        v.* = if (x == 0) 0 else @bitCast(x);
    }
    return k;
}

fn edge(a: Key, b: Key) Edge {
    return if (std.mem.order(u64, &a, &b) == .lt) .{ a, b } else .{ b, a };
}

const Cut = struct {
    loop: u64,
    orientation: []const u8,
    triangles: []const [3]u32,
    uses: usize = 0,
    blocked: bool = false,
    extra: ?[]const u8 = null,
};

const Plan = struct {
    file: *const IfcFile,
    allocator: std.mem.Allocator,
    incoming: []u8,
    last: u64 = 0,
    patches: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    cuts: std.AutoHashMapUnmanaged(u64, Cut) = .empty,
    edges: std.AutoHashMapUnmanaged(Edge, void) = .empty,
    result: Result,

    fn private(self: *const Plan, id: u64) bool {
        return self.incoming[self.file.rowById(id) orelse return false] == 1;
    }

    fn candidate(self: *Plan, face: u64) !void {
        const file = self.file;
        if (self.cuts.contains(face)) return;
        const bounds = file.faceBoundRefsAt(face) orelse return;
        if (bounds.len != 1 or !self.private(bounds[0])) return;
        const bound = file.byId(bounds[0]) orelse return;
        const outer = file.faceOuterBoundAt(bounds[0]);
        const loop = if (outer) |b| b.loop_ref else blk: {
            if (!bound.isType("IFCFACEBOUND") or bound.args.len != 2) return;
            break :blk bound.refIdAt(0) orelse return;
        };
        const orientation = if (outer) |b| b.orientation else bound.enumAt(1) orelse return;
        if (!std.ascii.eqlIgnoreCase(orientation, ".T.") and !std.ascii.eqlIgnoreCase(orientation, ".F.")) return;
        if (!self.private(loop)) return;
        const refs = file.polyLoopAt(loop) orelse return;
        if (refs.len < 4 or refs.len > 512) return;
        var buffer: [512][3]f64 = undefined;
        for (refs, 0..) |id, i| {
            const point = file.cartesianPointAt(id) orelse return;
            if (point.n != 3) return;
            buffer[i] = point.c;
        }
        const triangles = try mapping.splitWarpedRing(file.allocator, buffer[0..refs.len], self.result.precision) orelse return;
        defer file.allocator.free(triangles);
        try self.cuts.put(self.allocator, face, .{
            .loop = loop,
            .orientation = orientation,
            .triangles = try self.allocator.dupe([3]u32, triangles),
        });
    }

    fn checkShell(self: *Plan, id: u64) !void {
        if (!self.private(id)) return;
        const file = self.file;
        const item = file.byId(id) orelse return;
        if (!item.isType("IFCCLOSEDSHELL") or item.args.len != 1) return;
        const faces = item.listAt(0) orelse return;
        var found = false;
        for (faces) |arg| {
            const face = arg.value.asRef() orelse return;
            try self.candidate(face);
            if (self.cuts.contains(face)) found = true;
        }
        if (!found) return;
        self.edges.clearRetainingCapacity();
        for (faces) |arg| {
            const bounds = file.faceBoundRefsAt(arg.value.asRef().?) orelse return;
            for (bounds) |bound_id| {
                const bound = mapping.faceBoundAt(file, bound_id) orelse return;
                const refs = file.polyLoopAt(bound.loop_id) orelse return;
                if (refs.len < 3) return;
                var prev = key(file, refs[refs.len - 1]) orelse return;
                for (refs) |ref| {
                    const next = key(file, ref) orelse return;
                    try self.edges.put(file.allocator, edge(prev, next), {});
                    prev = next;
                }
            }
        }
        for (faces) |arg| {
            const cut = self.cuts.getPtr(arg.value.asRef().?) orelse continue;
            cut.uses += 1;
            const refs = file.polyLoopAt(cut.loop).?;
            for (cut.triangles) |tri| {
                for (tri, 0..) |a, i| {
                    const b = tri[(i + 1) % 3];
                    // Internal edges occur twice, in opposite directions.
                    if (a >= b or a + 1 == b or (a == 0 and b + 1 == refs.len)) continue;
                    const entry = try self.edges.getOrPut(file.allocator, edge(key(file, refs[a]).?, key(file, refs[b]).?));
                    if (entry.found_existing) cut.blocked = true;
                }
            }
        }
    }

    fn split(self: *Plan, cut: *Cut) !void {
        const refs = self.file.polyLoopAt(cut.loop).?;
        var members = Writer.Allocating.init(self.allocator);
        var replacement = Writer.Allocating.init(self.allocator);
        const w = &replacement.writer;
        for (cut.triangles, 0..) |tri, i| {
            if (i != 0) {
                self.last = std.math.add(u64, self.last, 3) catch return error.ValueOutOfRange;
                try members.writer.print(",#{d}", .{self.last});
                try w.print(";\n#{d}=IFCFACE((#{d}));\n#{d}=IFCFACEOUTERBOUND(#{d},{s});\n#{d}=IFCPOLYLOOP", .{
                    self.last, self.last - 1, self.last - 1, self.last - 2, cut.orientation, self.last - 2,
                });
            }
            try w.print("((#{d},#{d},#{d}))", .{ refs[tri[0]], refs[tri[1]], refs[tri[2]] });
        }
        cut.extra = members.written();
        try self.patches.put(self.allocator, cut.loop, replacement.written());
        self.result.faces_split += 1;
        self.result.triangles += cut.triangles.len;
    }

    fn applyShell(self: *Plan, id: u64) !void {
        if (!self.private(id)) return;
        const item = self.file.byId(id) orelse return;
        if (!item.isType("IFCCLOSEDSHELL") or item.args.len != 1) return;
        const faces = item.listAt(0) orelse return;
        var draft = Writer.Allocating.init(self.allocator);
        const w = &draft.writer;
        var written: usize = 0;
        for (faces, 0..) |arg, i| {
            const face = arg.value.asRef() orelse return;
            const cut = self.cuts.getPtr(face) orelse continue;
            // Every use must have passed checkShell. This excludes styles,
            // layers, other topology and saturated reference counts.
            const count = self.incoming[self.file.rowById(face).?];
            if (cut.blocked or count == 255 or count != cut.uses) continue;
            if (cut.extra == null) try self.split(cut);
            if (written == 0) try w.writeAll("((");
            for (faces[written .. i + 1], written..) |entry, j| {
                if (j > 0) try w.writeByte(',');
                try w.print("#{d}", .{entry.value.asRef().?});
            }
            try w.writeAll(cut.extra.?);
            written = i + 1;
        }
        if (written == 0) return;
        for (faces[written..]) |entry| try w.print(",#{d}", .{entry.value.asRef().?});
        try w.writeAll("))");
        try self.patches.put(self.allocator, id, draft.written());
    }
};

/// Expects an eagerly parsed exchange file. The original bytes outside
/// changed argument lists are copied verbatim, including a UTF-8 BOM.
pub fn write(file: *const IfcFile, w: *Writer) !Result {
    if (file.record_store != null or file.sources.items.len != file.instanceCount()) return error.InvalidOptions;
    var arena = std.heap.ArenaAllocator.init(file.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var plan = Plan{
        .allocator = a,
        .file = file,
        .incoming = try a.alloc(u8, file.instanceCount()),
        .result = .{ .precision = threshold(file) },
    };
    @memset(plan.incoming, 0);
    // Include dangling references in the ID ceiling. Count all uses, even
    // in types such as IfcStyledItem that have no role in triangulation.
    for (file.ids.items, file.sources.items) |id, args| {
        plan.last = @max(plan.last, id);
        var scanner = Scanner.initFragment(args);
        while (try scanner.nextChecked()) |ref| {
            plan.last = @max(plan.last, ref);
            if (file.rowById(ref)) |row| plan.incoming[row] +|= 1;
        }
    }
    var solids = file.byType("IFCFACETEDBREP");
    defer plan.edges.deinit(file.allocator);
    while (solids.next()) |solid| try plan.checkShell(solid.refIdAt(0) orelse continue);
    solids = file.byType("IFCFACETEDBREP");
    while (solids.next()) |solid| try plan.applyShell(solid.refIdAt(0) orelse continue);
    if (file.encoding == .utf8) try w.writeAll("\xef\xbb\xbf");
    var pos: usize = 0;
    for (file.ids.items, file.sources.items) |id, args| {
        const change = plan.patches.get(id) orelse continue;
        const start = @intFromPtr(args.ptr) - @intFromPtr(file.source.ptr);
        try w.writeAll(file.source[pos..start]);
        try w.writeAll(change);
        pos = start + args.len;
    }
    try w.writeAll(file.source[pos..]);
    return plan.result;
}

fn fixture(comptime extra: []const u8) []const u8 {
    return "\xef\xbb\xbf" ++ @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((1.,0.,0.));",
        "#3=IFCCARTESIANPOINT((1.,1.,0.125));",
        "#4=IFCCARTESIANPOINT((0.,1.,0.));",
        "#5=IFCPOLYLOOP((#1,#2,#3,#4));",
        "#6=IFCFACEOUTERBOUND(#5,.F.);",
        "#7=IFCFACE((#6));",
        "#8=IFCCLOSEDSHELL((#7));",
        "#9=IFCFACETEDBREP(#8);",
        "#10=IFCFOO('#5',/*#7*/#100);",
        extra,
    });
}

test "repair-faces splits a private warped ring and preserves points, orientation and dangling refs" {
    const a = std.testing.allocator;
    const source = comptime fixture("");
    var file = try parser.parseBytes(a, source, "input");
    defer file.deinit();
    var result = Writer.Allocating.init(a);
    defer result.deinit();
    const stats = try write(&file, &result.writer);
    try std.testing.expectEqual(1, stats.faces_split);
    try std.testing.expectEqual(2, stats.triangles);
    try std.testing.expect(std.mem.startsWith(u8, result.written(), "\xef\xbb\xbf"));
    var repaired = try parser.parseBytes(a, result.written(), "split");
    defer repaired.deinit();
    const members = repaired.byId(8).?.listAt(0).?;
    try std.testing.expectEqual(2, members.len);
    try std.testing.expectEqual(7, members[0].value.asRef().?);
    try std.testing.expectEqual(103, members[1].value.asRef().?);
    try std.testing.expect(repaired.byId(100) == null);
    for (1..5) |id| try std.testing.expectEqual(file.cartesianPointAt(id).?, repaired.cartesianPointAt(id).?);
    for (members) |member| {
        const bound = repaired.faceOuterBoundAt(repaired.faceBoundRefsAt(member.value.asRef().?).?[0]).?;
        try std.testing.expectEqualStrings(".F.", bound.orientation);
        try std.testing.expectEqual(3, repaired.polyLoopAt(bound.loop_ref).?.len);
    }
    var second = Writer.Allocating.init(a);
    defer second.deinit();
    try std.testing.expectEqual(0, (try write(&repaired, &second.writer)).faces_split);
    try std.testing.expectEqualStrings(result.written(), second.written());
}

test "repair-faces leaves shared topology, face styles and in-tolerance faces intact" {
    const a = std.testing.allocator;
    inline for (.{
        "#11=IFCSTYLEDITEM(#7,(),$);",
        "#11=IFCFACEBOUND(#5,.T.);",
        "#11=IFCFACE((#6));",
        "#11=IFCCLOSEDSHELL((#7));",
        "#11=IFCCARTESIANPOINT((1.,0.,-0.));#12=IFCPOLYLOOP((#11,#4,#1));#13=IFCFACEOUTERBOUND(#12,.T.);#14=IFCFACE((#13));#15=IFCCLOSEDSHELL((#7,#14));#16=IFCFACETEDBREP(#15);",
        "#11=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Body',3,1.E-5,#1,$);#12=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.5,#1,$);",
        "#11=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.5,#1,$);",
    }) |extra| {
        const source = comptime fixture(extra);
        var file = try parser.parseBytes(a, source, "shared");
        defer file.deinit();
        var result = Writer.Allocating.init(a);
        defer result.deinit();
        try std.testing.expectEqual(0, (try write(&file, &result.writer)).faces_split);
        try std.testing.expectEqualStrings(source, result.written());
    }
}

test "repair-faces splits a face shared only by checked shells once" {
    const a = std.testing.allocator;
    const source = comptime fixture("#11=IFCCLOSEDSHELL((#7));#12=IFCFACETEDBREP(#11);");
    var file = try parser.parseBytes(a, source, "shared");
    defer file.deinit();
    var result = Writer.Allocating.init(a);
    defer result.deinit();
    try std.testing.expectEqual(1, (try write(&file, &result.writer)).faces_split);
    try std.testing.expectEqual(2, std.mem.count(u8, result.written(), "IFCCLOSEDSHELL((#7,#103))"));
}
