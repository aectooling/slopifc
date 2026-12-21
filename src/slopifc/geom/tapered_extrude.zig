//! Paired profile loft. All geometric decisions precede the float32 mesh cast.
const std = @import("std");
const context = @import("geom.zig").PolyContext;
const mapping = context.mapping;
const vec = context.vec;
const pure = context.mesh_ops;
const tax = context.taxonomy;
const Quality = context.quality_options.Resolved;
const Entity = context.Instance;
const File = context.SchemaFile;

fn diagonal(a: vec.Vec3, b: vec.Vec3) f64 {
    const delta = vec.sub(a, b);
    return vec.dot(delta, delta);
}

noinline fn capTriangles(arena: std.mem.Allocator, rings: [][]tax.Point3, normal: tax.Vec3, base: u32, tris: *std.ArrayList([3]u32), expected: usize) !void {
    @branchHint(.cold);
    const faces = if (rings.len == 1) try pure.triangulateLoop(arena, rings[0], normal) else try pure.triangulateWithHoles(arena, rings[0], rings[1..], normal, null);
    if (faces.len != expected) return error.InvalidPolygon;
    for (faces) |t| tris.appendAssumeCapacity(.{ base + t[0], base + t[1], base + t[2] });
}

pub noinline fn build(file: *const File, arena: std.mem.Allocator, item: Entity, transform: mapping.Mat4, reflected: bool, quality: ?Quality, precision_product: ?Entity, used_precision: *bool) !tax.Faceted {
    @branchHint(.cold);
    const start = @call(.never_inline, File.refAt, .{ file, item, 0 }) orelse return error.UnsupportedEntity;
    const end = @call(.never_inline, File.refAt, .{ file, item, 4 }) orelse return error.UnsupportedEntity;
    const depth = try context.primitive.dimension(item, 3);
    _ = item.refIdAt(2) orelse return error.InvalidDirection;
    const dir = mapping.strictPlacementDirection(file, item, 2, 3, .{ 0, 0, 1 }) orelse return error.InvalidDirection;
    if (@abs(dir[2]) <= 1e-10) return error.InvalidDirection;
    const sweep = vec.scale(dir, depth);
    if (!mapping.derivesProfile(file, start, end) and (!context.profiles.parameterized(start) or !end.isType(start.type_name)))
        return error.UnsupportedEntity;
    const ends = try mapping.loftRings(file, arena, &.{ start, end }, quality, std.math.maxInt(u32) / 2);
    const a = ends[0];
    var count: usize = 0;
    for (a) |r| count += r.len;
    try context.quality_options.checkPointCount(count * 2, tax.Point3);
    const verts = try arena.alloc(tax.Point3, 2 * count);
    // Each cap with h holes has n + 2h - 2 triangles, the sides have 2n.
    const total_faces = 4 * (@as(u64, count) + a.len - 2);
    if (total_faces > std.math.maxInt(usize) / @sizeOf([3]u32)) return error.GeometryTooLarge;
    try context.MeshType.checkCounts(2 * count, @intCast(total_faces));
    var tris = std.ArrayList([3]u32).initBuffer(try arena.alloc([3]u32, @intCast(total_faces)));
    const rings = try arena.alloc([]tax.Point3, a.len);
    var twisted = false;
    for (0..2) |cap| {
        const base: u32 = @intCast(cap * count);
        const sides = tris.items.len;
        var offset: usize = 0;
        for (ends[cap], rings, 0..) |r, *ring, k| {
            ring.* = verts[base + offset ..][0..r.len];
            for (r, ring.*) |p, *v| {
                const point: tax.Point3 = .{ p[0], p[1], 0 };
                v.* = if (cap == 0) point else vec.add(point, sweep);
            }
            const winding = vec.newellNormal(ring.*)[2];
            if (winding == 0 or !std.math.isFinite(winding)) return error.UnsupportedEntity;
            if (cap == 1) {
                const lower = verts[offset..][0..r.len];
                if ((winding > 0) != (vec.newellNormal(lower)[2] > 0)) return error.UnsupportedEntity;
                for (0..r.len) |i| {
                    const j = (i + 1) % r.len;
                    var lo: u32 = @intCast(offset + i);
                    var hi: u32 = @intCast(offset + j);
                    if (((winding > 0) != (dir[2] > 0)) != (k != 0)) std.mem.swap(u32, &lo, &hi);
                    const c = hi + base;
                    const d = lo + base;
                    const below = vec.sub(verts[hi], verts[lo]);
                    const above = vec.sub(verts[c], verts[d]);
                    // An edge that turns back twists the sides closed on the way.
                    if (vec.dot(below, above) <= 0) return error.UnsupportedEntity;
                    if (@abs(vec.cross(below, above)[2]) > 1e-10 * vec.length(below) * vec.length(above)) twisted = true;
                    if (diagonal(verts[lo], verts[c]) <= diagonal(verts[hi], verts[d])) {
                        tris.appendSliceAssumeCapacity(&.{ .{ lo, hi, c }, .{ lo, c, d } });
                    } else tris.appendSliceAssumeCapacity(&.{ .{ lo, hi, d }, .{ hi, c, d } });
                }
            }
            offset += r.len;
        }
        // Flat triangles stand off a twisted side and can reach a void behind it.
        if (twisted and try context.wall_check.cross(arena, verts, tris.items[sides..], sweep)) return error.UnsupportedEntity;
        const normal: tax.Vec3 = .{ 0, 0, if ((cap == 1) == (dir[2] > 0)) @as(f64, 1) else -1 };
        try capTriangles(arena, rings, normal, base, &tris, count + 2 * (rings.len - 1) - 2);
    }
    for (verts) |*p| p.* = @call(.never_inline, mapping.Mat4.transformPoint, .{ transform, p.* });
    if (reflected) for (tris.items) |*t| {
        std.mem.swap(u32, &t[1], &t[2]);
    };
    const world_sweep = transform.transformVec(sweep);
    for (0..2) |cap| {
        var offset = cap * count;
        const distance = vec.length(world_sweep);
        const direction = if (cap == 0) world_sweep else vec.scale(world_sweep, -1);
        for (a, rings) |r, *ring| {
            ring.* = verts[offset..][0..r.len];
            try context.check_caps(arena, file, precision_product, item, ring.*, direction, distance, used_precision);
            offset += r.len;
        }
        if (rings.len > 1) try context.check_holes(arena, rings[0], rings[1..], direction, distance);
    }
    return .{ .verts = verts, .tris = tris.items, .verts_are_welded = true };
}

test "taper refuses different profiles, mirrored operators, wrong parents and collapsed caps" {
    const allocator = std.testing.allocator;
    const source = context.step_fixture.document("IFC4", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",                          "#2=IFCCARTESIANPOINT((0.,0.));",
        "#3=IFCDIRECTION((1.,0.));",                             "#4=IFCDIRECTION((0.,-1.));",
        "#5=IFCCARTESIANTRANSFORMATIONOPERATOR2D(#3,#4,#2,1.);", "#6=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.,6.);",
        "#7=IFCCIRCLEPROFILEDEF(.AREA.,$,$,1.);",                "#8=IFCDERIVEDPROFILEDEF(.AREA.,$,#6,#5,$);",
        "#9=IFCDERIVEDPROFILEDEF(.AREA.,$,#7,#5,$);",            "#10=IFCEXTRUDEDAREASOLIDTAPERED(#6,$,#1,2.,#7);",
        "#11=IFCEXTRUDEDAREASOLIDTAPERED(#6,$,#1,2.,#8);",       "#12=IFCEXTRUDEDAREASOLIDTAPERED(#6,$,#1,2.,#9);",
        "#13=IFCEXTRUDEDAREASOLIDTAPERED(#6,$,#1,0.,#6);",       "#14=IFCEXTRUDEDAREASOLIDTAPERED(#6,$,#1,2.,#6);",
    });
    var file = try context.step_parser.parseBytes(allocator, source, "taper.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var used = false;
    for (10..13) |id| try std.testing.expectError(error.UnsupportedEntity, build(&file, arena.allocator(), file.byId(id).?, mapping.Mat4.identity(), false, null, null, &used));
    try std.testing.expectError(error.InvalidDimension, build(&file, arena.allocator(), file.byId(13).?, mapping.Mat4.identity(), false, null, null, &used));
    var translation = mapping.Mat4.identity();
    translation.m[3] = 1e12;
    try std.testing.expectError(error.IncompleteGeometry, build(&file, arena.allocator(), file.byId(14).?, translation, false, null, null, &used));
    try std.testing.expect(!used);
}

test "near-straight tapered cap requires its product context to admit rounding" {
    const allocator = std.testing.allocator;
    const source = context.step_fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",                                     "#2=IFCCARTESIANPOINT((1.,-0.00008));",
        "#3=IFCCARTESIANPOINT((2.,0.));",                                     "#4=IFCCARTESIANPOINT((2.,2.));",
        "#5=IFCCARTESIANPOINT((0.,2.));",                                     "#6=IFCPOLYLINE((#1,#2,#3,#4,#5,#1));",
        "#7=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#6);",                      "#8=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#1,1.);",
        "#9=IFCDERIVEDPROFILEDEF(.AREA.,$,#7,#8,$);",                         "#10=IFCDIRECTION((0.,0.,1.));",
        "#11=IFCEXTRUDEDAREASOLIDTAPERED(#7,$,#10,1.,#9);",                   "#12=IFCCARTESIANPOINT((0.,0.,0.));",
        "#13=IFCAXIS2PLACEMENT3D(#12,$,$);",                                  "#14=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.001,#13,$);",
        "#15=IFCSHAPEREPRESENTATION(#14,'Body','AdvancedSweptSolid',(#11));", "#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));",
        "#17=IFCSLAB('test',$,$,$,$,$,#16,$,$);",
    });
    var file = try context.step_parser.parseBytes(allocator, source, "precision.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var transform = mapping.Mat4.identity();
    transform.m[7] = 2000;
    var used = false;
    try std.testing.expectError(error.IncompleteGeometry, build(&file, arena.allocator(), file.byId(11).?, transform, false, null, null, &used));
    _ = try build(&file, arena.allocator(), file.byId(11).?, transform, false, null, file.byId(17), &used);
    try std.testing.expect(used);
}

test "derived hollow taper maps both rings vertex for vertex and preserves net volume" {
    const allocator = std.testing.allocator;
    const source = context.step_fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",                            "#2=IFCDIRECTION((0.,0.,1.));",
        "#3=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,4.,6.,1.,$,$);", "#4=IFCCARTESIANTRANSFORMATIONOPERATOR2DNONUNIFORM($,$,#1,2.,2.);",
        "#5=IFCDERIVEDPROFILEDEF(.AREA.,$,#3,#4,$);",                "#6=IFCEXTRUDEDAREASOLIDTAPERED(#3,$,#2,3.,#5);",
    });
    var file = try context.step_parser.parseBytes(allocator, source, "hollow.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var used = false;
    const mesh = try build(&file, arena.allocator(), file.byId(6).?, mapping.Mat4.identity(), false, null, null, &used);
    try std.testing.expectEqual(16, mesh.verts.len);
    try std.testing.expectEqual(32, mesh.tris.len);
    var six_volume: f64 = 0;
    for (mesh.tris) |t| six_volume += vec.dot(mesh.verts[t[0]], vec.cross(mesh.verts[t[1]], mesh.verts[t[2]]));
    try std.testing.expectApproxEqAbs(@as(f64, 112), six_volume / 6, 1e-10);
    for (mesh.verts[0..8], mesh.verts[8..]) |start, end| try std.testing.expectEqual(tax.Point3{ start[0] * 2, start[1] * 2, 3 }, end);
}

test "I-section tapers share fillet samples and reject changing corner topology" {
    const allocator = std.testing.allocator;
    const source = context.step_fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",                            "#2=IFCISHAPEPROFILEDEF(.AREA.,$,$,5.,6.,1.,1.,0.1,$,$);",
        "#3=IFCISHAPEPROFILEDEF(.AREA.,$,$,4.,5.,1.,1.,0.4,$,$);", "#4=IFCISHAPEPROFILEDEF(.AREA.,$,$,4.,5.,1.,1.,$,0.4,$);",
        "#5=IFCEXTRUDEDAREASOLIDTAPERED(#2,$,#1,2.,#3);",          "#6=IFCEXTRUDEDAREASOLIDTAPERED(#2,$,#1,2.,#4);",
    });
    var file = try context.step_parser.parseBytes(allocator, source, "i.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var used = false;
    const quality = Quality{ .chord_error = 0.001, .max_angle = 1, .max_segments = 4096 };
    const mesh = try build(&file, arena.allocator(), file.byId(5).?, mapping.Mat4.identity(), false, quality, null, &used);
    const n = try mapping.qualitySampleCount(quality, 0.4, std.math.pi / 2.0, 2);
    try std.testing.expectEqual(2 * (12 + 4 * n), mesh.verts.len);
    try std.testing.expectError(error.UnsupportedEntity, build(&file, arena.allocator(), file.byId(6).?, mapping.Mat4.identity(), false, quality, null, &used));
}

test "sloped section tapers share chords between corners of different turn" {
    const allocator = std.testing.allocator;
    const source = context.step_fixture.document("IFC4", &.{
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",                                 "#2=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);",
        "#3=IFCUNITASSIGNMENT((#1,#2));",                                          "#4=IFCPROJECT('p',$,$,$,$,$,$,$,#3);",
        "#5=IFCDIRECTION((0.,0.,1.));",                                            "#6=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,0.25,0.1,0.);",
        "#7=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,0.25,0.1,0.1);",              "#8=IFCTSHAPEPROFILEDEF(.AREA.,$,$,2.,3.,0.2,0.3,0.1,0.1,0.05,0.,0.);",
        "#9=IFCTSHAPEPROFILEDEF(.AREA.,$,$,2.,3.,0.2,0.3,0.1,0.1,0.05,0.05,0.1);", "#10=IFCEXTRUDEDAREASOLIDTAPERED(#6,$,#5,1.,#7);",
        "#11=IFCEXTRUDEDAREASOLIDTAPERED(#7,$,#5,1.,#6);",                         "#12=IFCEXTRUDEDAREASOLIDTAPERED(#8,$,#5,1.,#9);",
    });
    var file = try context.step_parser.parseBytes(allocator, source, "sloped.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const quality = Quality{ .chord_error = 5e-4, .max_angle = 0.35, .max_segments = 4096 };
    for ([_]u64{ 10, 11, 12 }) |id| {
        var used = false;
        const item = file.byId(id).?;
        const mesh = try build(&file, a, item, mapping.Mat4.identity(), false, quality, null, &used);
        const n = mesh.verts.len / 2;
        // Either end alone never needs more chords than the shared count.
        for ([_]usize{ 0, 4 }, 0..) |attribute, cap| {
            const outline = (try mapping.sectionOutline(&file, file.refAt(item, attribute).?, null)).?;
            const own = try outline.sample(a, quality);
            try std.testing.expect(own.len <= n);
            const exact = try outline.sample(a, .{ .chord_error = 1e-8, .max_angle = 0.01, .max_segments = 4096 });
            const flat = try a.alloc(tax.Point3, exact.len);
            for (flat, exact) |*p, q| p.* = .{ q[0], q[1], 0 };
            try std.testing.expectApproxEqAbs(vec.newellNormal(flat)[2], vec.newellNormal(mesh.verts[cap * n ..][0..n])[2], 1e-3);
        }
        try std.testing.expectEqual(4 * n - 4, mesh.tris.len);
    }
}

test "hollow rectangle taper rejects stadium orientation flip and oversized fillet returns InvalidDimension" {
    const allocator = std.testing.allocator;
    const source = context.step_fixture.document("IFC4", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,4.,6.,0.5,$,2.);",
        "#3=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,6.,4.,0.5,$,2.);",
        "#4=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,4.,6.,0.5,$,1.E30);",
        "#5=IFCEXTRUDEDAREASOLIDTAPERED(#2,$,#1,2.,#3);",
        "#6=IFCEXTRUDEDAREASOLIDTAPERED(#2,$,#1,2.,#4);",
    });
    var file = try context.step_parser.parseBytes(allocator, source, "stadium.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var used = false;
    const quality = Quality{ .chord_error = 0.001, .max_angle = 0.2, .max_segments = 4096 };
    try std.testing.expectError(error.UnsupportedEntity, build(&file, arena.allocator(), file.byId(5).?, mapping.Mat4.identity(), false, quality, null, &used));
    try std.testing.expectError(error.InvalidDimension, build(&file, arena.allocator(), file.byId(6).?, mapping.Mat4.identity(), false, quality, null, &used));
}
