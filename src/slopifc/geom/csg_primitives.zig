//! Indexed local-space boundary meshes for the five IfcCsgPrimitive3D solids.
const std = @import("std");
const context = @import("geom.zig").PolyContext;
const Entity = context.Instance;
const mapping = context.mapping;
const quality_mod = context.quality_options;
const tax = context.taxonomy;
const Mesh = context.MeshType;

pub const Kind = enum { block, pyramid, cylinder, cone, sphere };

pub noinline fn kind(item: Entity) ?Kind {
    @branchHint(.cold);
    if (mapping.sameType(item.type_name, "IFCBLOCK")) return .block;
    if (mapping.sameType(item.type_name, "IFCRECTANGULARPYRAMID")) return .pyramid;
    if (mapping.sameType(item.type_name, "IFCRIGHTCIRCULARCYLINDER")) return .cylinder;
    if (mapping.sameType(item.type_name, "IFCRIGHTCIRCULARCONE")) return .cone;
    if (mapping.sameType(item.type_name, "IFCSPHERE")) return .sphere;
    return null;
}

pub noinline fn dimension(item: Entity, index: usize) !f64 {
    @branchHint(.cold);
    const value = (item.valueAt(index) orelse return error.InvalidDimension).asReal() orelse return error.InvalidDimension;
    if (!std.math.isFinite(value) or value <= 0) return error.InvalidDimension;
    return value;
}

pub noinline fn build(arena: std.mem.Allocator, item: Entity, shape: Kind, quality: ?quality_mod.Resolved) !tax.Faceted {
    @branchHint(.cold);
    const rectangular = shape == .block or shape == .pyramid;
    const x = try dimension(item, 1);
    const y = if (shape == .sphere) x else try dimension(item, 2);
    const height = if (rectangular) try dimension(item, 3) else x;
    const radius = y;
    const n: u32 = if (rectangular) 4 else @intCast(try mapping.qualitySampleCount(quality, radius, 2 * std.math.pi, if (shape == .sphere) 16 else 12));
    const rings: u32 = switch (shape) {
        .block, .cylinder => 2,
        .pyramid, .cone => 1,
        .sphere => @max(n / 2 + (n & 1), 8) - 1,
    };
    const ring_verts = std.math.mul(u32, n, rings) catch return error.GeometryTooLarge;
    const poles: u32 = switch (shape) {
        .sphere => 2,
        .cone, .pyramid => 1,
        else => 0,
    };
    const nv = std.math.add(u32, ring_verts, poles) catch return error.GeometryTooLarge;
    const nt = std.math.mul(u32, nv - 2, 2) catch return error.GeometryTooLarge;
    try Mesh.checkCounts(nv, nt);
    try quality_mod.checkPointCount(nv, tax.Point3);
    const verts = try arena.alloc(tax.Point3, nv);
    const faces = try arena.alloc([3]u32, nt);
    var tris = std.ArrayList([3]u32).initBuffer(faces);
    const corners = [4][2]f64{ .{ 0, 0 }, .{ x, 0 }, .{ x, y }, .{ 0, y } };
    for (0..rings) |row| {
        const latitude = std.math.pi * (@as(f64, @floatFromInt(row + 1)) / @as(f64, @floatFromInt(rings + 1)) - 0.5);
        const r = if (shape == .sphere) radius * @cos(latitude) else radius;
        const z = if (shape == .sphere) radius * @sin(latitude) else if (row == 0) 0 else height;
        for (0..n) |col| {
            const angle = 2 * std.math.pi * @as(f64, @floatFromInt(col)) / @as(f64, @floatFromInt(n));
            const i: u32 = @intCast(row * n + col);
            const j: u32 = @intCast(row * n + (col + 1) % n);
            verts[i] = if (rectangular) .{ corners[col][0], corners[col][1], z } else .{ r * @cos(angle), r * @sin(angle), z };
            if (row + 1 < rings) {
                tris.appendAssumeCapacity(.{ i, j, j + n });
                tris.appendAssumeCapacity(.{ i, j + n, i + n });
            }
            if (row == 0) {
                if (shape == .sphere) tris.appendAssumeCapacity(.{ ring_verts + 1, j, i }) else if (col > 0 and col + 1 < n) tris.appendAssumeCapacity(.{ 0, j, i });
            }
            if (row + 1 == rings) {
                if (poles > 0) tris.appendAssumeCapacity(.{ i, j, ring_verts }) else if (col > 0 and col + 1 < n) tris.appendAssumeCapacity(.{ ring_verts - n, i, j });
            }
        }
    }
    if (poles > 0) verts[ring_verts] = if (rectangular) .{ x / 2, y / 2, height } else .{ 0, 0, height };
    if (shape == .sphere) verts[ring_verts + 1] = .{ 0, 0, -radius };
    std.debug.assert(tris.items.len == nt);
    return .{ .verts = verts, .tris = faces, .verts_are_welded = true };
}

test "sphere shares poles and each oriented edge has one opposite at either quality" {
    const allocator = std.testing.allocator;
    const source = context.step_fixture.document("IFC4", &.{"#1=IFCSPHERE($,2.);"});
    var file = try context.step_parser.parseBytes(allocator, source, "sphere.ifc");
    defer file.deinit();
    var prior_count: usize = 0;
    for ([_]?quality_mod.Resolved{ null, .{ .chord_error = 0.0005, .max_angle = 0.05, .max_segments = 1024 } }) |quality| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const mesh = try build(arena.allocator(), file.byId(1).?, .sphere, quality);
        try std.testing.expect(mesh.verts.len > prior_count);
        prior_count = mesh.verts.len;
        var edges: std.AutoHashMapUnmanaged([2]u32, void) = .empty;
        defer edges.deinit(allocator);
        for (mesh.tris) |face| for (0..3) |i| {
            const edge = [2]u32{ face[i], face[(i + 1) % 3] };
            const entry = try edges.getOrPut(allocator, edge);
            try std.testing.expect(!entry.found_existing);
        };
        var it = edges.keyIterator();
        while (it.next()) |edge| try std.testing.expect(edges.contains(.{ edge[1], edge[0] }));
    }
}

test "CSG wrapper rejects a boolean cycle in strict geometry" {
    const geom = @import("geom.zig");
    const a = std.testing.allocator;
    const source = context.step_fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",               "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCPLANE(#2);",                                "#4=IFCHALFSPACESOLID(#3,.T.);",
        "#5=IFCCSGSOLID(#6);",                             "#6=IFCBOOLEANRESULT(.DIFFERENCE.,#5,#4);",
        "#7=IFCSHAPEREPRESENTATION($,'Body','CSG',(#5));", "#8=IFCPRODUCTDEFINITIONSHAPE($,$,(#7));",
        "#9=IFCSLAB('test',$,$,$,$,$,#8,$,$);",
    });
    var file = try context.step_parser.parseBytes(a, source, "cycle.ifc");
    defer file.deinit();
    var prep = try geom.PreparationContext.init(a, &file);
    defer prep.deinit();
    var report = context.diagnostic.Report{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, geom.walkElementGrouped(&prep, &file, a, file.byId(9).?, .{ .diagnostics = &report }, false));
}

test "sphere uses ceiling latitude ring count for odd longitude samples" {
    const allocator = std.testing.allocator;
    const source = context.step_fixture.document("IFC4", &.{"#1=IFCSPHERE($,2.);"});
    var file = try context.step_parser.parseBytes(allocator, source, "sphere-odd.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const q = quality_mod.Resolved{ .chord_error = 100, .max_angle = 0.37, .max_segments = 4096 };
    const n = try mapping.qualitySampleCount(q, 2.0, 2 * std.math.pi, 16);
    try std.testing.expectEqual(@as(usize, 17), n);
    const mesh = try build(arena.allocator(), file.byId(1).?, .sphere, q);
    // With ceiling division, rings = (17 + 1)/2 - 1 = 8, so verts = 17*8 + 2 = 138.
    try std.testing.expectEqual(@as(usize, 138), mesh.verts.len);
}
