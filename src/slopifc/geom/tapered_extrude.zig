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

noinline fn attribute(profile: Entity, index: usize) f64 {
    @branchHint(.cold);
    return (profile.valueAt(index) orelse return 0).asReal() orelse 0;
}

noinline fn maxRadius(profile: Entity) f64 {
    @branchHint(.cold);
    if (mapping.sameType(profile.type_name, "IFCCIRCLEPROFILEDEF") or mapping.sameType(profile.type_name, "IFCCIRCLEHOLLOWPROFILEDEF")) return attribute(profile, 3);
    if (mapping.sameType(profile.type_name, "IFCRECTANGLEHOLLOWPROFILEDEF")) return @max(attribute(profile, 6), attribute(profile, 7));
    if (mapping.sameType(profile.type_name, "IFCISHAPEPROFILEDEF")) return @max(attribute(profile, 7), attribute(profile, 8));
    return 0;
}

const RectRingTopology = struct {
    rounded: bool,
    full_x: bool,
    full_y: bool,
};

noinline fn rectRingTopology(w: f64, h: f64, r: f64) !RectRingTopology {
    @branchHint(.cold);
    if (!std.math.isFinite(w) or !std.math.isFinite(h) or !std.math.isFinite(r) or w <= 0 or h <= 0 or r < 0) return error.InvalidDimension;
    const hx = w * 0.5;
    const hy = h * 0.5;
    if (r > @min(hx, hy) + 1e-12) return error.InvalidDimension;
    if (r > 0 and r <= 1e-12) return error.UnsupportedEntity;
    return .{
        .rounded = r > 0,
        .full_x = r > 0 and hx - r <= 1e-12,
        .full_y = r > 0 and hy - r <= 1e-12,
    };
}

const ProfileFamily = enum { i_shape, hollow_rectangle, circle };
const ProfileTopology = struct {
    outer: RectRingTopology = .{ .rounded = false, .full_x = false, .full_y = false },
    inner: RectRingTopology = .{ .rounded = false, .full_x = false, .full_y = false },
};

noinline fn profileTopology(p: Entity, family: ProfileFamily) !ProfileTopology {
    @branchHint(.cold);
    var topology: ProfileTopology = .{};
    const w = attribute(p, 3);
    if (!std.math.isFinite(w) or w <= 0) return error.InvalidDimension;
    if (family == .circle) return topology;
    const h = attribute(p, 4);
    if (!std.math.isFinite(h) or h <= 0) return error.InvalidDimension;
    if (family == .hollow_rectangle) {
        const t = attribute(p, 5);
        if (!std.math.isFinite(t) or t <= 0 or 2 * t >= @min(w, h)) return error.InvalidDimension;
        topology.outer = try rectRingTopology(w, h, attribute(p, 7));
        topology.inner = try rectRingTopology(w - 2 * t, h - 2 * t, attribute(p, 6));
    } else {
        for ([_]*RectRingTopology{ &topology.outer, &topology.inner }, 7..) |ring, index| {
            const r = attribute(p, index);
            if (!std.math.isFinite(r) or r < 0 or r > @max(w, h)) return error.InvalidDimension;
            ring.rounded = r > 0;
        }
    }
    return topology;
}

noinline fn validatePairedProfile(start: Entity, end: Entity) !void {
    @branchHint(.cold);
    const family: ProfileFamily = if (mapping.sameType(start.type_name, "IFCISHAPEPROFILEDEF")) .i_shape else if (mapping.sameType(start.type_name, "IFCRECTANGLEHOLLOWPROFILEDEF")) .hollow_rectangle else if (mapping.sameType(start.type_name, "IFCCIRCLEPROFILEDEF") or mapping.sameType(start.type_name, "IFCCIRCLEHOLLOWPROFILEDEF")) .circle else return;
    if (!std.meta.eql(try profileTopology(start, family), try profileTopology(end, family))) return error.UnsupportedEntity;
}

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
    const derived = mapping.derivedProfileTransform(file, start, end);
    var sampling = quality;
    if (derived) |op| {
        if (quality) |q| sampling = try q.withStretch(@max(1, try context.quality_options.stretchBound(op.m)));
    } else {
        if (!context.profiles.parameterized(start) or !end.isType(start.type_name)) return error.UnsupportedEntity;
        try validatePairedProfile(start, end);
        // The largest radius sets one angular step for both profiles, including their holes.
        if (sampling) |*q| {
            const radius = @max(maxRadius(start), maxRadius(end));
            if (radius > 0) {
                const span = if (mapping.sameType(start.type_name, "IFCCIRCLEPROFILEDEF") or mapping.sameType(start.type_name, "IFCCIRCLEHOLLOWPROFILEDEF")) 2.0 * std.math.pi else @as(f64, std.math.pi / 2.0);
                const n = try mapping.qualitySampleCount(q.*, radius, span, if (span > std.math.pi) 3 else 2);
                // Chord tolerance has already been enforced at the largest radius.
                q.chord_error = std.math.floatMax(f64);
                q.max_angle = std.math.nextAfter(f64, span / @as(f64, @floatFromInt(n)), std.math.inf(f64));
            }
        }
    }
    const a = try mapping.taperedProfileRings(file, arena, start, sampling);
    const b = if (derived == null) try mapping.taperedProfileRings(file, arena, end, sampling) else a;
    if (a.len != b.len) return error.UnsupportedEntity;
    var count: usize = 0;
    for (a, b) |r, s| {
        if (r.len != s.len or r.len < 3) return error.UnsupportedEntity;
        count = std.math.add(usize, count, r.len) catch return error.GeometryTooLarge;
    }
    if (count > std.math.maxInt(u32) / 2) return error.GeometryTooLarge;
    try context.quality_options.checkPointCount(count * 2, tax.Point3);
    const verts = try arena.alloc(tax.Point3, 2 * count);
    // Each cap with h holes has n + 2h - 2 triangles, the sides have 2n.
    const total_faces = 4 * (@as(u64, count) + a.len - 2);
    if (total_faces > std.math.maxInt(usize) / @sizeOf([3]u32)) return error.GeometryTooLarge;
    try context.MeshType.checkCounts(2 * count, @intCast(total_faces));
    var tris = std.ArrayList([3]u32).initBuffer(try arena.alloc([3]u32, @intCast(total_faces)));
    const rings = try arena.alloc([]tax.Point3, a.len);
    for (0..2) |cap| {
        const base: u32 = @intCast(cap * count);
        var offset: usize = 0;
        for (a, b, rings, 0..) |r, s, *ring, k| {
            ring.* = verts[base + offset ..][0..r.len];
            for (r, s, ring.*) |p, q, *v| {
                const top = if (derived) |op| @call(.never_inline, mapping.Mat4.transformPoint, .{ op, tax.Point3{ p[0], p[1], 0 } }) else tax.Point3{ q[0], q[1], 0 };
                v.* = if (cap == 0) .{ p[0], p[1], 0 } else vec.add(top, sweep);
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
                    if (diagonal(verts[lo], verts[c]) <= diagonal(verts[hi], verts[d])) {
                        tris.appendSliceAssumeCapacity(&.{ .{ lo, hi, c }, .{ lo, c, d } });
                    } else tris.appendSliceAssumeCapacity(&.{ .{ lo, hi, d }, .{ hi, c, d } });
                }
            }
            offset += r.len;
        }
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
