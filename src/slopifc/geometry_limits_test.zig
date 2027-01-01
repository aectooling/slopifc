//! An engine limit must not cost a model the elements that have nothing to do
//! with it.
const std = @import("std");
const native = @import("native_geometry.zig");
const prepared = @import("geom/prepared_geometry.zig");
const diagnostics = @import("geom/diagnostics.zig");
const geom = @import("geom/geom.zig");
const planar = @import("geom/planar_boolean.zig");
const triangulateRings = @import("geom/face_triangulation.zig").triangulateRings;
const batches = @import("geometry_batches.zig");
const IfcFile = @import("parser/ifc_file.zig").IfcFile;

const testing = std.testing;
const gpa = testing.allocator;
const flags = prepared.prepare_flag_scope_building | prepared.prepare_flag_coordinate_to_origin |
    prepared.prepare_flag_subtract_openings | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals;

const header =
    \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
    \\#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCAXIS2PLACEMENT3D(#1,$,$);#3=IFCDIRECTION((0.,0.,1.));
    \\#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
    \\#6=IFCUNITASSIGNMENT((#5));#7=IFCPROJECT('p',$,$,$,$,$,$,(#4),#6);
    \\#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,5.,0.2);#11=IFCEXTRUDEDAREASOLID(#10,#2,#3,3.);
    \\#12=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#11));#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));
    \\
;

/// A model as text. Its walls share the body `#13`.
const Model = struct {
    out: std.Io.Writer.Allocating,

    fn init() !Model {
        var model: Model = .{ .out = .init(gpa) };
        errdefer model.out.deinit();
        try model.out.writer.writeAll(header);
        return model;
    }

    fn deinit(self: *Model) void {
        self.out.deinit();
    }

    fn add(self: *Model, comptime format: []const u8, values: anytype) !void {
        try self.out.writer.print(format, values);
    }

    /// `count` turned walls in a square of 200 m around a place given in km.
    fn walls(self: *Model, first: usize, count: usize, x: f64, y: f64) !void {
        return self.placed("IFCWALL", first, count, x, y);
    }

    fn placed(self: *Model, comptime kind: []const u8, first: usize, count: usize, x: f64, y: f64) !void {
        for (first..first + count) |i| {
            const n = 100 + 10 * i;
            const angle = @as(f64, @floatFromInt(i)) * 0.7;
            const dx = @as(f64, @floatFromInt(i * 37 % 200)) * 1.0007;
            const dy = @as(f64, @floatFromInt(i * 71 % 200)) * 0.9993;
            try self.add("#{d}=IFCCARTESIANPOINT(({d:.4},{d:.4},0.));#{d}=IFCDIRECTION(({d:.9},{d:.9},0.));", .{ n, x * 1000 + dx, y * 1000 + dy, n + 1, @cos(angle), @sin(angle) });
            try self.add("#{d}=IFCAXIS2PLACEMENT3D(#{d},#3,#{d});#{d}=IFCLOCALPLACEMENT($,#{d});#{d}=" ++ kind ++ "('{d}',$,$,$,$,#{d},#13,$,$);\n", .{ n + 2, n, n + 1, n + 3, n + 2, n + 4, i, n + 3 });
        }
    }

    const Shape = enum { profile, openings, brep };
    const Slab = struct { shape: Shape, sides: usize = 4, across: usize, along: usize, tilted: bool = false, radius: f64 = 0.4, plates: usize = 1, notched: usize = 0 };

    /// One slab, 0.5 thick, with a hole in each square metre. A brep can have more
    /// plates above each other. `notched` corners make a zigzag of the left edge.
    fn slab(self: *Model, s: Slab) !void {
        const w = @as(f64, @floatFromInt(s.across));
        const h = @as(f64, @floatFromInt(s.along));
        const holes = s.across * s.along;
        const outline = 4 + s.notched;
        if (s.tilted) try self.add("#20=IFCDIRECTION((0.3,0.2,0.9));#21=IFCDIRECTION((0.9,0.1,-0.2));#22=IFCAXIS2PLACEMENT3D(#1,#20,#21);\n", .{}) else try self.add("#22=IFCAXIS2PLACEMENT3D(#1,$,$);", .{});
        const at = struct {
            fn point(slab_: Slab, ring: usize, corner: usize, width: f64, height: f64) [2]f64 {
                if (ring == 0) return switch (corner) {
                    0 => .{ 0, 0 },
                    1 => .{ width, 0 },
                    2 => .{ width, height },
                    3 => .{ 0, height },
                    else => .{ if (corner % 2 == 0) 0.05 else 0, height * (1 - @as(f64, @floatFromInt(corner - 3)) / @as(f64, @floatFromInt(slab_.notched + 1))) },
                };
                const x = @as(f64, @floatFromInt((ring - 1) % slab_.across)) + 0.5;
                const y = @as(f64, @floatFromInt((ring - 1) / slab_.across)) + 0.5;
                const angle = 2 * std.math.pi * (@as(f64, @floatFromInt(corner)) + 0.5) / @as(f64, @floatFromInt(slab_.sides));
                return .{ x + slab_.radius * @cos(angle), y + slab_.radius * @sin(angle) };
            }
        }.point;
        // Point c of ring r is #(ring_ids * r + c), its copy on top is half-way on.
        const ring_ids = 10 * @max(s.sides, outline) + 100;
        const top = ring_ids / 2;
        const first = 1000;
        for (0..s.plates * (holes + 1)) |n| {
            const ring = n % (holes + 1);
            const z = n / (holes + 1);
            const base = first + ring_ids * n;
            const sides = if (ring == 0) outline else s.sides;
            for (0..sides) |c| {
                const p = at(s, ring, c, w, h);
                if (s.shape == .brep) {
                    try self.add("#{d}=IFCCARTESIANPOINT(({d:.5},{d:.5},{d}.));#{d}=IFCCARTESIANPOINT(({d:.5},{d:.5},{d}.5));", .{ base + c, p[0], p[1], z, base + top + c, p[0], p[1], z });
                } else try self.add("#{d}=IFCCARTESIANPOINT(({d:.5},{d:.5}));", .{ base + c, p[0], p[1] });
            }
            // Ids of one ring after its points: loop below, loop above, sides.
            const loop = base + sides;
            if (s.shape == .brep) {
                for ([_]usize{ 0, top }) |level| {
                    try self.add("#{d}=IFCPOLYLOOP((", .{loop + level});
                    for (0..sides) |c| try self.add("{s}#{d}", .{ if (c == 0) "" else ",", base + level + c });
                    try self.add("));#{d}=IFCFACE{s}BOUND(#{d},.{s}.);\n", .{ loop + level + 1, if (ring == 0) "OUTER" else "", loop + level, if ((level == 0) == (ring == 0)) "F" else "T" });
                }
                for (0..sides) |c| {
                    const d = (c + 1) % sides;
                    const id = loop + 3 + 3 * c;
                    try self.add("#{d}=IFCPOLYLOOP((#{d},#{d},#{d},#{d}));#{d}=IFCFACEOUTERBOUND(#{d},.{s}.);#{d}=IFCFACE((#{d}));", .{ id, base + c, base + d, base + top + d, base + top + c, id + 1, id, if (ring == 0) "T" else "F", id + 2, id + 1 });
                }
            } else {
                try self.add("#{d}=IFCPOLYLINE((", .{loop});
                for (0..sides + 1) |c| try self.add("{s}#{d}", .{ if (c == 0) "" else ",", base + c % sides });
                try self.add("));\n", .{});
                if (s.shape == .openings and ring != 0) try self.add("#{d}=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#{d});#{d}=IFCEXTRUDEDAREASOLID(#{d},#2,#3,0.5);#{d}=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#{d}));#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));#{d}=IFCOPENINGELEMENT('o{d}',$,$,$,$,$,#{d},$,$);#{d}=IFCRELVOIDSELEMENT('v{d}',$,$,$,#99,#{d});\n", .{ loop + 1, loop, loop + 2, loop + 1, loop + 3, loop + 2, loop + 4, loop + 3, loop + 5, ring, loop + 4, loop + 6, ring, loop + 5 });
            }
        }
        switch (s.shape) {
            .brep => {
                // A plate's lower and upper face come after the loops of its outline.
                for (0..s.plates) |plate| for ([_]usize{ 0, top }) |level| {
                    const base = first + ring_ids * (holes + 1) * plate + level;
                    try self.add("#{d}=IFCFACE((#{d}", .{ base + outline + 2, base + outline + 1 });
                    for (1..holes + 1) |ring| try self.add(",#{d}", .{base + ring_ids * ring + s.sides + 1});
                    try self.add("));\n", .{});
                };
                try self.add("#32=IFCCLOSEDSHELL((", .{});
                for (0..s.plates * (holes + 1)) |n| {
                    const base = first + ring_ids * n;
                    const sides = if (n % (holes + 1) == 0) outline else s.sides;
                    if (n % (holes + 1) == 0) try self.add("{s}#{d},#{d}", .{ if (n == 0) "" else ",", base + outline + 2, base + top + outline + 2 });
                    for (0..sides) |c| try self.add(",#{d}", .{base + sides + 5 + 3 * c});
                }
                try self.add("));#33=IFCFACETEDBREP(#32);\n", .{});
            },
            .openings => try self.add("#30=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#{d});#33=IFCEXTRUDEDAREASOLID(#30,#22,#3,0.5);\n", .{first + outline}),
            .profile => {
                try self.add("#30=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#{d},(", .{first + outline});
                for (1..holes + 1) |ring| try self.add("{s}#{d}", .{ if (ring == 1) "" else ",", first + ring_ids * ring + s.sides });
                try self.add("));#33=IFCEXTRUDEDAREASOLID(#30,#22,#3,0.5);\n", .{});
            },
        }
        try self.add("#34=IFCSHAPEREPRESENTATION(#4,'Body','{s}',(#33));#35=IFCPRODUCTDEFINITIONSHAPE($,$,(#34));#99=IFCSLAB('slab',$,$,$,$,$,#35,$,$);\n", .{if (s.shape == .brep) "Brep" else "SweptSolid"});
    }

    /// One slab of `count` boxes, each an item of its own or a mapped item.
    fn items(self: *Model, count: usize, mapped: bool) !void {
        try self.add("#22=IFCREPRESENTATIONMAP(#2,#12);", .{});
        for (0..count) |i| {
            const n = 100 + 10 * i;
            try self.add("#{d}=IFCCARTESIANPOINT(({d}.,{d}.,0.));", .{ n, i % 100 * 6, i / 100 });
            if (mapped)
                try self.add("#{d}=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#{d},$,$);#{d}=IFCMAPPEDITEM(#22,#{d});\n", .{ n + 1, n, n + 2, n + 1 })
            else
                try self.add("#{d}=IFCAXIS2PLACEMENT3D(#{d},$,$);#{d}=IFCEXTRUDEDAREASOLID(#10,#{d},#3,3.);\n", .{ n + 1, n, n + 2, n + 1 });
        }
        try self.add("#23=IFCSHAPEREPRESENTATION(#4,'Body','{s}',(", .{if (mapped) "MappedRepresentation" else "SweptSolid"});
        for (0..count) |i| try self.add("{s}#{d}", .{ if (i == 0) "" else ",", 102 + 10 * i });
        try self.add("));#24=IFCPRODUCTDEFINITIONSHAPE($,$,(#23));#25=IFCSLAB('slab',$,$,$,$,$,#24,$,$);\n", .{});
    }

    fn load(self: *Model) !IfcFile {
        try self.out.writer.writeAll("ENDSEC;END-ISO-10303-21;");
        var file = IfcFile.init(gpa, "limits.ifc");
        errdefer file.deinit();
        try file.loadFromBytes(self.out.written());
        return file;
    }
};

const Outcome = struct { emitted: u64, left_out: u64, instances: usize, origin: [3]f64 };

/// One result for every thread count, with the reasons in `report`.
fn prepare(file: *IfcFile, report: *diagnostics.Report) !Outcome {
    return prepareScopes(file, report, flags);
}

fn prepareScopes(file: *IfcFile, report: *diagnostics.Report, scopes: u32) !Outcome {
    var first: ?Outcome = null;
    for ([_]u32{ 1, 4 }) |workers| {
        report.* = .{ .records = report.records };
        var result = try native.prepare(gpa, file, scopes, .{ .report = report, .execution = .{ .workers = workers } });
        defer result.render_storage.deinit(gpa);
        const outcome: Outcome = .{ .emitted = result.products.emitted, .left_out = result.products.left_out, .instances = result.render_storage.instance_geometry_indices.len, .origin = result.render_storage.model_origin[0..3].* };
        if (first) |expected| try testing.expectEqual(expected, outcome) else first = outcome;
    }
    return first.?;
}

test "a stray product does not cost the others their place" {
    for ([_]f64{ 20, 100, 5000 }) |far| for ([_]bool{ false, true }) |stray_first| {
        var model = try Model.init();
        defer model.deinit();
        try model.walls(0, if (stray_first) 1 else 80, if (stray_first) 0 else far, if (stray_first) 0 else far / 2);
        try model.walls(if (stray_first) 1 else 80, if (stray_first) 80 else 1, if (stray_first) far else 0, if (stray_first) far / 2 else 0);
        var file = try model.load();
        defer file.deinit();
        var records: [4]diagnostics.Record = undefined;
        var report: diagnostics.Report = .{ .records = &records };
        const outcome = try prepare(&file, &report);
        try testing.expect(outcome.emitted >= 80);
        try testing.expect(@abs(outcome.origin[0] - far * 1000) < 200);
        if (outcome.left_out != 0) {
            try testing.expectEqual(1, report.stored_count);
            try testing.expectEqual(.render_precision, records[0].detail);
            try testing.expectEqual(@as(u64, if (stray_first) 104 else 904), records[0].product_id);
        }

        // Each batch has its own origin, so a batch without the stray never moves it.
        const it = try batches.Iterator.create(gpa, &file, flags, null, .{ .target_bytes = 16 << 10 }, null, &.{});
        defer it.destroy();
        while (try it.next()) |batch| batch.destroy();
        try testing.expect(it.products.emitted >= 80);
    };
}

test "the midpoint stays while it keeps as many products as any other origin" {
    // Two products 100 km apart, both on coordinates that binary32 stores.
    var model = try Model.init();
    defer model.deinit();
    for ([_]usize{ 0, 100000 }, 0..) |x, i| {
        const n = 100 + 10 * i;
        try model.add("#{d}=IFCCARTESIANPOINT(({d}.,0.,0.));#{d}=IFCAXIS2PLACEMENT3D(#{d},$,$);#{d}=IFCLOCALPLACEMENT($,#{d});#{d}=IFCWALL('{d}',$,$,$,$,#{d},#13,$,$);\n", .{ n, x, n + 1, n, n + 2, n + 1, n + 3, i, n + 2 });
    }
    var file = try model.load();
    defer file.deinit();
    var report: diagnostics.Report = .{};
    const outcome = try prepare(&file, &report);
    try testing.expectEqual(2, outcome.emitted);
    try testing.expectEqual(50000, outcome.origin[0]);
}

test "distant openings do not move the origin away from the building" {
    var model = try Model.init();
    defer model.deinit();
    try model.walls(0, 10, 0, 0);
    try model.placed("IFCOPENINGELEMENT", 10, 30, 100, 0);
    var file = try model.load();
    defer file.deinit();
    var report: diagnostics.Report = .{};
    const both = try prepareScopes(&file, &report, flags | prepared.prepare_flag_scope_void);
    try testing.expectEqual(10, both.emitted);
    try testing.expectEqual(30, both.left_out);
    try testing.expectEqual((try prepare(&file, &report)).origin, both.origin);
    // Openings alone have an origin of their own.
    const openings = try prepareScopes(&file, &report, flags & ~prepared.prepare_flag_scope_building | prepared.prepare_flag_scope_void);
    try testing.expectEqual(30, openings.emitted);
}

test "the fullest part of a scattered model keeps its place" {
    // No median of these three sites lies near any product.
    var model = try Model.init();
    defer model.deinit();
    try model.walls(0, 30, 0, 100);
    try model.walls(30, 40, 100, 0);
    try model.walls(70, 30, 0, 0);
    var file = try model.load();
    defer file.deinit();
    var report: diagnostics.Report = .{};
    const outcome = try prepare(&file, &report);
    try testing.expectEqual(40, outcome.emitted);
    try testing.expectEqual(60, outcome.left_out);
    try testing.expect(@abs(outcome.origin[0] - 100000) < 200 and @abs(outcome.origin[1]) < 200);
}

/// The volume of the only mesh, which has to be closed: each edge is walked
/// once in either direction.
fn closedVolume(file: *IfcFile) !f64 {
    var report: diagnostics.Report = .{};
    var result = try native.prepare(gpa, file, flags, .{ .report = &report });
    defer result.render_storage.deinit(gpa);
    const s = &result.render_storage;
    try testing.expectEqual(0, result.products.left_out);
    try testing.expectEqual(0, report.counts.reasons[@backingInt(diagnostics.Reason.face_void_fallback)]);
    try testing.expectEqual(1, s.geometry_vertex_counts.len);
    const fields = s.vertex_chunks.chunks[0];
    const corners = s.index_chunks.chunks[0][0..s.geometry_index_counts[0]];
    const Position = [3]u32;
    var edges: std.AutoHashMapUnmanaged([2]Position, i32) = .empty;
    defer edges.deinit(gpa);
    var volume: f64 = 0;
    for (0..corners.len / 3) |t| {
        var p: [3][3]f64 = undefined;
        var keys: [3]Position = undefined;
        for (0..3) |c| for (0..3) |k| {
            const value = fields[6 * @as(usize, corners[3 * t + c]) + k];
            p[c][k] = value;
            keys[c][k] = @bitCast(value + 0.0);
        };
        volume += p[0][0] * (p[1][1] * p[2][2] - p[1][2] * p[2][1]) + p[0][1] * (p[1][2] * p[2][0] - p[1][0] * p[2][2]) + p[0][2] * (p[1][0] * p[2][1] - p[1][1] * p[2][0]);
        for (0..3) |c| {
            const from = keys[c];
            const to = keys[(c + 1) % 3];
            const forward = std.mem.order(u32, &from, &to) == .lt;
            const entry = try edges.getOrPutValue(gpa, if (forward) .{ from, to } else .{ to, from }, 0);
            entry.value_ptr.* += if (forward) 1 else -1;
        }
    }
    var balances = edges.valueIterator();
    while (balances.next()) |balance| try testing.expectEqual(0, balance.*);
    return volume / 6;
}

test "a slab keeps all of its holes" {
    for ([_]Model.Slab{
        .{ .shape = .profile, .across = 25, .along = 24 },
        .{ .shape = .profile, .across = 20, .along = 12, .tilted = true, .sides = 9 },
        // More edges beside each other than the hole separation check once compared.
        .{ .shape = .profile, .across = 25, .along = 24, .sides = 24 },
        .{ .shape = .openings, .across = 20, .along = 12 },
        .{ .shape = .brep, .across = 20, .along = 12 },
        .{ .shape = .brep, .across = 10, .along = 9, .sides = 24 },
        // Together these faces need more memory than one product may use.
        .{ .shape = .brep, .across = 12, .along = 12, .sides = 24, .plates = 15 },
    }) |slab| {
        var model = try Model.init();
        defer model.deinit();
        try model.slab(slab);
        var file = try model.load();
        defer file.deinit();
        const sides: f64 = @floatFromInt(slab.sides);
        const hole = 0.5 * sides * slab.radius * slab.radius * @sin(2 * std.math.pi / sides);
        const area = @as(f64, @floatFromInt(slab.plates * slab.across * slab.along)) * (1 - hole);
        try testing.expectApproxEqRel(0.5 * area, try closedVolume(&file), 1e-4);
    }
}

test "a face with too many corners loses its holes, not its product" {
    var model = try Model.init();
    defer model.deinit();
    // The search of a face visits the square of its concave outline.
    try model.slab(.{ .shape = .brep, .across = 5, .along = 5, .notched = 3400 });
    var file = try model.load();
    defer file.deinit();
    var records: [8]diagnostics.Record = undefined;
    var report: diagnostics.Report = .{ .records = &records };
    _ = try prepare(&file, &report);
    try testing.expect(report.stored_count != 0);
    for (records[0..report.stored_count]) |record| {
        try testing.expectEqual(.face_void_fallback, record.reason);
        try testing.expectEqual(.resource_limit, record.detail);
    }
}

test "one face has a limit for its corners" {
    const outer = try gpa.alloc([3]f64, 99_998);
    defer gpa.free(outer);
    for (outer, 0..) |*p, i| p.* = .{ @floatFromInt(i), 0, 0 };
    const hole = [_][3]f64{ .{ 1, 1, 0 }, .{ 2, 1, 0 }, .{ 2, 2, 0 } };
    try testing.expectError(error.MeshTooLarge, triangulateRings(gpa, outer, &.{&hole}, @splat(0), .{ 0, 0, 1 }));
}

test "a hole that crosses itself is found among many" {
    // The larger lobe gives the ring its direction, the smaller one is inside out.
    const crossed = [_][3]f64{ .{ 0.1, 0.1, 0 }, .{ 0.9, 0.7, 0 }, .{ 0.9, 0.5, 0 }, .{ 0.1, 0.9, 0 } };
    const square = [_][3]f64{ .{ 0.1, 0.1, 0 }, .{ 0.9, 0.1, 0 }, .{ 0.9, 0.9, 0 }, .{ 0.1, 0.9, 0 } };
    const outer = [_][3]f64{ .{ 0, 0, 0 }, .{ 100, 0, 0 }, .{ 100, 1, 0 }, .{ 0, 1, 0 } };
    for ([_]bool{ false, true }) |cross| {
        var corners: [100][4][3]f64 = undefined;
        var holes: [100][]const [3]f64 = undefined;
        for (&corners, &holes, 0..) |*ring, *hole, i| {
            ring.* = if (cross and i == 50) crossed else square;
            for (ring) |*p| p[0] += @floatFromInt(i);
            hole.* = ring;
        }
        const result = triangulateRings(gpa, &outer, &holes, @splat(0), .{ 0, 0, 1 });
        if (cross) try testing.expectError(error.InvalidPolygon, result) else gpa.free(try result);
    }
}

test "cancelling ends the comparison of holes" {
    var corners: [100][4][3]f64 = undefined;
    var holes: [100][]const [3]f64 = undefined;
    for (&corners, &holes, 0..) |*ring, *hole, i| {
        const y = 0.1 + 2 * @as(f64, @floatFromInt(i));
        // Strips above each other: along x every one lies beside all others.
        ring.* = .{ .{ 0, y, 0 }, .{ 100, y, 0 }, .{ 100, y + 1, 0 }, .{ 0, y + 1, 0 } };
        hole.* = ring;
    }
    const outer = [_][3]f64{ .{ -500, -500, 0 }, .{ 500, -500, 0 }, .{ 500, 500, 0 }, .{ -500, 500, 0 } };
    try geom.checkExtrudeHoleSeparation(gpa, &outer, &holes, .{ 0, 0, 1 }, 1);
    var token: std.atomic.Value(u32) = .init(1);
    planar.cancellation = &token;
    defer planar.cancellation = null;
    try testing.expectError(error.OutOfMemory, geom.checkExtrudeHoleSeparation(gpa, &outer, &holes, .{ 0, 0, 1 }, 1));
}

test "holes that overlap stay refused, however many" {
    // Neighbours cross each other from a radius of 0.5 sqrt(2) on.
    for ([_]Model.Shape{ .profile, .brep }) |shape| {
        var model = try Model.init();
        defer model.deinit();
        try model.slab(.{ .shape = shape, .across = 20, .along = 12, .radius = 0.75 });
        var file = try model.load();
        defer file.deinit();
        var records: [4]diagnostics.Record = undefined;
        var report: diagnostics.Report = .{ .records = &records };
        _ = try prepare(&file, &report);
        try testing.expect(report.stored_count != 0);
        try testing.expect(records[0].reason != .resource_limit);
    }
}

test "a product keeps its items when there are many" {
    for ([_]bool{ false, true }) |mapped| {
        var model = try Model.init();
        defer model.deinit();
        try model.items(20_000, mapped);
        var file = try model.load();
        defer file.deinit();
        var report: diagnostics.Report = .{};
        const outcome = try prepare(&file, &report);
        try testing.expectEqual(1, outcome.emitted);
        try testing.expectEqual(20_000, outcome.instances);
    }
}

test "a long waved rail keeps its chord error instead of losing its product" {
    // Seven 10 mm beads on a rail along 640 m of a 400 m bend. Dividing the beads
    // by angle alone needs more vertices than one solid may have.
    var model = try Model.init();
    defer model.deinit();
    const schema = std.mem.indexOf(u8, model.out.written(), "'IFC4'").?;
    try testing.expectEqual(schema, std.mem.lastIndexOf(u8, model.out.written(), "'IFC4'").?);
    const body = try gpa.dupe(u8, model.out.written()[schema + "'IFC4'".len ..]);
    defer gpa.free(body);
    model.out.shrinkRetainingCapacity(schema);
    try model.add("'IFC4X3_ADD2'{s}", .{body});
    try model.add(
        \\#30=IFCCARTESIANPOINT((0.,0.));#31=IFCAXIS2PLACEMENT2D(#30,$);#32=IFCCIRCLE(#31,400.);
        \\#33=IFCCURVESEGMENT(.CONTINUOUS.,#31,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(640.),#32);
        \\#34=IFCCOMPOSITECURVE((#33),.F.);
        \\#35=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#34);#36=IFCAXIS2PLACEMENTLINEAR(#35,$,$);
        \\#37=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(640.),$,$,$,#34);#38=IFCAXIS2PLACEMENTLINEAR(#37,$,$);
        \\#40=IFCCARTESIANPOINTLIST2D(((-0.1,0.),(0.1,0.),(0.1,0.1)
    , .{});
    for (0..7) |i| {
        const x = 0.1 - 0.02 * @as(f64, @floatFromInt(i));
        try model.add(",({d:.3},0.11),({d:.3},0.1)", .{ x - 0.01, x - 0.02 });
    }
    try model.add(",(-0.1,0.1)),$);#41=IFCINDEXEDPOLYCURVE(#40,(IFCLINEINDEX((1,2,3))", .{});
    for (0..7) |i| try model.add(",IFCARCINDEX(({d},{d},{d}))", .{ 3 + 2 * i, 4 + 2 * i, 5 + 2 * i });
    try model.add(
        \\,IFCLINEINDEX((17,18,1))),$);#42=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#41);
        \\#43=IFCSECTIONEDSOLIDHORIZONTAL(#34,(#42,#42),(#36,#38));
        \\#44=IFCSHAPEREPRESENTATION(#4,'Body','AdvancedSweptSolid',(#43));#45=IFCPRODUCTDEFINITIONSHAPE($,$,(#44));
        \\#46=IFCRAILING('rail',$,$,$,$,$,#45,$,$);
        \\
    , .{});
    var file = try model.load();
    defer file.deinit();
    var records: [4]diagnostics.Record = undefined;
    var report: diagnostics.Report = .{ .records = &records };
    try testing.expectEqual(1, (try prepare(&file, &report)).emitted);
    try testing.expectEqual(0, report.stored_count);
    const area = 0.2 * 0.1 + 7 * 0.5 * std.math.pi * 0.01 * 0.01;
    try testing.expectApproxEqRel(640 * area, try closedVolume(&file), 2e-3);

    // A requested quality is never relaxed: the limit stays visible.
    report = .{ .records = &records };
    var strict = try native.prepare(gpa, &file, flags, .{ .report = &report, .quality = .{ .chord_error_metres = 0.0005, .max_angle_radians = 0.1 } });
    defer strict.render_storage.deinit(gpa);
    try testing.expectEqual(0, strict.products.emitted);
    try testing.expectEqual(1, report.stored_count);
    try testing.expectEqual(.resource_limit, records[0].reason);
}
