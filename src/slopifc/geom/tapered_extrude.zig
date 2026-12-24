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

fn sameStoredPoint(a: tax.Point3, b: tax.Point3) bool {
    for (0..3) |k| {
        if (@as(f32, @floatCast(a[k])) != @as(f32, @floatCast(b[k]))) return false;
    }
    return true;
}

fn buildFromRings(
    arena: std.mem.Allocator,
    ends: [2][]const []const vec.Vec2,
    sweep: tax.Vec3,
    dir: tax.Vec3,
    transform: mapping.Mat4,
    reflected: bool,
) !tax.Faceted {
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
    return .{ .verts = verts, .tris = tris.items, .verts_are_welded = true };
}

/// Remove consecutive ring vertices when either cap collapses in binary32
/// storage and collapsing the paired vertex on both caps keeps every original
/// endpoint within the declared context precision against its final kept vertex.
fn compactStoredRings(
    arena: std.mem.Allocator,
    ends: [2][]const []const vec.Vec2,
    verts: []const tax.Point3,
    count: usize,
    bound: *context.Bound,
    precision: f64,
) !?struct { ends: [2][]const []const vec.Vec2, changed: bool } {
    const num_rings = ends[0].len;
    const out0 = try arena.alloc([]const vec.Vec2, num_rings);
    const out1 = try arena.alloc([]const vec.Vec2, num_rings);
    var final_bound = bound.*;
    var changed = false;
    var offset: usize = 0;
    for (0..num_rings) |k| {
        const len = ends[0][k].len;
        const s0 = verts[offset .. offset + len];
        const s1 = verts[count + offset .. count + offset + len];
        const r0 = try arena.alloc(vec.Vec2, len);
        const r1 = try arena.alloc(vec.Vec2, len);
        const kept_idx = try arena.alloc(usize, len);
        const rep_of = try arena.alloc(usize, len);
        var n: usize = 0;
        for (0..len) |i| {
            if (n != 0) {
                const prev = kept_idx[n - 1];
                if (sameStoredPoint(s0[prev], s0[i]) or sameStoredPoint(s1[prev], s1[i])) {
                    var candidate = final_bound;
                    const q0: [3]f32 = .{ @floatCast(s0[prev][0]), @floatCast(s0[prev][1]), @floatCast(s0[prev][2]) };
                    const q1: [3]f32 = .{ @floatCast(s1[prev][0]), @floatCast(s1[prev][1]), @floatCast(s1[prev][2]) };
                    if (context.absolute_error.cast(&candidate, s0[i], q0)) |_| {
                        if (context.absolute_error.cast(&candidate, s1[i], q1)) |_| {
                            if (context.absolute_error.within(candidate, precision)) {
                                rep_of[i] = prev;
                                changed = true;
                                continue;
                            }
                        } else |_| {}
                    } else |_| {}
                }
            }
            r0[n] = ends[0][k][i];
            r1[n] = ends[1][k][i];
            kept_idx[n] = i;
            rep_of[i] = i;
            n += 1;
        }
        if (n > 1) {
            const first = kept_idx[0];
            const last = kept_idx[n - 1];
            if (sameStoredPoint(s0[first], s0[last]) or sameStoredPoint(s1[first], s1[last])) {
                // Revalidate EVERY original vertex represented by `last` against `first`
                // so chained merges across the ring seam cannot exceed precision.
                var candidate = final_bound;
                const q0: [3]f32 = .{ @floatCast(s0[first][0]), @floatCast(s0[first][1]), @floatCast(s0[first][2]) };
                const q1: [3]f32 = .{ @floatCast(s1[first][0]), @floatCast(s1[first][1]), @floatCast(s1[first][2]) };
                var ok = true;
                for (0..len) |orig| {
                    if (rep_of[orig] != last) continue;
                    context.absolute_error.cast(&candidate, s0[orig], q0) catch {
                        ok = false;
                        break;
                    };
                    context.absolute_error.cast(&candidate, s1[orig], q1) catch {
                        ok = false;
                        break;
                    };
                }
                if (ok and context.absolute_error.within(candidate, precision)) {
                    for (0..len) |orig| if (rep_of[orig] == last) {
                        rep_of[orig] = first;
                    };
                    n -= 1;
                    changed = true;
                }
            }
        }
        if (n < 3) return null;
        // Recompute exact worst-case bound for every original endpoint against its final representative.
        for (0..len) |orig| {
            const rep = rep_of[orig];
            const q0: [3]f32 = .{ @floatCast(s0[rep][0]), @floatCast(s0[rep][1]), @floatCast(s0[rep][2]) };
            const q1: [3]f32 = .{ @floatCast(s1[rep][0]), @floatCast(s1[rep][1]), @floatCast(s1[rep][2]) };
            context.absolute_error.cast(&final_bound, s0[orig], q0) catch return null;
            context.absolute_error.cast(&final_bound, s1[orig], q1) catch return null;
        }
        if (!context.absolute_error.within(final_bound, precision)) return null;
        out0[k] = r0[0..n];
        out1[k] = r1[0..n];
        offset += len;
    }
    bound.* = final_bound;
    return .{ .ends = .{ out0, out1 }, .changed = changed };
}

pub noinline fn build(file: *const File, arena: std.mem.Allocator, item: Entity, transform: mapping.Mat4, reflected: bool, quality: ?Quality, precision_product: ?Entity, used_precision: *bool) !tax.Faceted {
    return buildImpl(file, arena, item, transform, reflected, quality, precision_product, used_precision, null, true);
}

pub noinline fn buildWithBound(file: *const File, arena: std.mem.Allocator, item: Entity, transform: mapping.Mat4, reflected: bool, quality: ?Quality, precision_product: ?Entity, used_precision: *bool, bound_out: ?*?context.Bound) !tax.Faceted {
    return buildImpl(file, arena, item, transform, reflected, quality, precision_product, used_precision, bound_out, true);
}

/// Exact f64 tapered operand for Boolean evaluation; skips the f32 storage
/// screen because `poly_csg` evaluates in f64 and validates f32 storability once.
pub noinline fn buildExact(file: *const File, arena: std.mem.Allocator, item: Entity, transform: mapping.Mat4, reflected: bool, quality: ?Quality) !tax.Faceted {
    var unused = false;
    return buildImpl(file, arena, item, transform, reflected, quality, null, &unused, null, false);
}

fn buildImpl(file: *const File, arena: std.mem.Allocator, item: Entity, transform: mapping.Mat4, reflected: bool, quality: ?Quality, precision_product: ?Entity, used_precision: *bool, bound_out: ?*?context.Bound, check_storage: bool) !tax.Faceted {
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
    const raw_ends = try mapping.loftRings(file, arena, &.{ start, end }, quality, std.math.maxInt(u32) / 2);
    const ends = [2][]const []const vec.Vec2{ raw_ends[0], raw_ends[1] };
    const a = ends[0];
    var count: usize = 0;
    for (a) |r| count += r.len;
    const built = try buildFromRings(arena, ends, sweep, dir, transform, reflected);
    if (!check_storage) return built;

    const world_sweep = transform.transformVec(sweep);
    const distance = vec.length(world_sweep);
    const rings = try arena.alloc([]tax.Point3, a.len);
    const cap_check: anyerror!void = blk: {
        for (0..2) |cap| {
            var offset = cap * count;
            const direction = if (cap == 0) world_sweep else vec.scale(world_sweep, -1);
            for (a, rings) |r, *ring| {
                ring.* = @constCast(built.verts[offset..][0..r.len]);
                context.check_caps(arena, file, precision_product, item, ring.*, direction, distance, used_precision) catch |err| break :blk err;
                offset += r.len;
            }
            if (rings.len > 1) context.check_holes(arena, rings[0], rings[1..], direction, distance) catch |err| break :blk err;
        }
    };
    cap_check catch |err| {
        if (err != error.IncompleteGeometry) return err;
        const product = precision_product orelse return error.IncompleteGeometry;
        _ = context.units.resolveLengthStrict(file) orelse return error.IncompleteGeometry;
        const precision = (context.ordinary_precision(arena, file, product, item, false) catch |p_err| switch (p_err) {
            error.InvalidContext, error.IncompleteGeometry => return error.IncompleteGeometry,
            error.OutOfMemory => return error.OutOfMemory,
            error.GeometryTooLarge => return error.GeometryTooLarge,
        }) orelse return error.IncompleteGeometry;
        // Charge every original endpoint against its binary32 cast.
        var bound: context.Bound = .{ 0, 0, 0 };
        for (built.verts) |p| {
            const q: [3]f32 = .{ @floatCast(p[0]), @floatCast(p[1]), @floatCast(p[2]) };
            context.absolute_error.cast(&bound, p, q) catch return error.IncompleteGeometry;
        }
        if (!context.absolute_error.within(bound, precision)) return error.IncompleteGeometry;
        const compacted = (try compactStoredRings(arena, ends, built.verts, count, &bound, precision)) orelse return error.IncompleteGeometry;
        if (!compacted.changed) return error.IncompleteGeometry;
        const final_solid = buildFromRings(arena, compacted.ends, sweep, dir, transform, reflected) catch |rebuild_err| switch (rebuild_err) {
            error.OutOfMemory, error.GeometryTooLarge => return rebuild_err,
            else => return error.IncompleteGeometry,
        };
        var final_count: usize = 0;
        for (compacted.ends[0]) |r| final_count += r.len;
        for (0..2) |cap| {
            var offset = cap * final_count;
            const direction = if (cap == 0) world_sweep else vec.scale(world_sweep, -1);
            for (compacted.ends[0], rings) |r, *ring| {
                ring.* = @constCast(final_solid.verts[offset..][0..r.len]);
                for (0..r.len) |i| {
                    if (sameStoredPoint(ring.*[i], ring.*[(i + 1) % r.len])) return error.IncompleteGeometry;
                }
                try context.check_caps(arena, file, precision_product, item, ring.*, direction, distance, used_precision);
                offset += r.len;
            }
            if (rings.len > 1) try context.check_holes(arena, rings[0], rings[1..], direction, distance);
        }
        used_precision.* = true;
        if (bound_out) |out| out.* = bound;
        return final_solid;
    };
    return built;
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

test "short-side tapered extrusion compacts within declared context precision and rejects self-touching caps (#113)" {
    const allocator = std.testing.allocator;
    // 4.9999998 collapses onto 5.0 in binary32 on the bottom cap (scale 0.97 collapses both; scale 0.75 is one-sided).
    inline for (.{ "0.97", "0.75" }) |scale_txt| {
        const source = context.step_fixture.document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCDIRECTION((0.,0.,1.));",
            "#5=IFCCARTESIANPOINT((-5.,-5.));",
            "#6=IFCCARTESIANPOINT((5.,-5.));",
            "#7=IFCCARTESIANPOINT((5.,4.9999998));",
            "#8=IFCCARTESIANPOINT((4.9999998,5.));",
            "#9=IFCCARTESIANPOINT((-5.,5.));",
            "#10=IFCPOLYLINE((#5,#6,#7,#8,#9,#5));",
            "#11=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#10);",
            "#12=IFCCARTESIANPOINT((0.,0.));",
            "#13=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#12," ++ scale_txt ++ ");",
            "#14=IFCDERIVEDPROFILEDEF(.AREA.,$,#11,#13,$);",
            "#15=IFCEXTRUDEDAREASOLIDTAPERED(#11,$,#4,3.,#14);",
            "#16=IFCSHAPEREPRESENTATION(#3,'Body','AdvancedSweptSolid',(#15));",
            "#17=IFCPRODUCTDEFINITIONSHAPE($,$,(#16));",
            "#18=IFCSLAB('short',$,$,$,$,$,#17,$,$);",
            "#19=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
            "#20=IFCUNITASSIGNMENT((#19));",
            "#21=IFCPROJECT('P',$,$,$,$,$,$,(#3),#20);",
        });
        var file = try context.step_parser.parseBytes(allocator, source, "short-taper.ifc");
        defer file.deinit();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var used = false;
        var bound: ?context.absolute_error.Bound = null;
        const mesh = try buildWithBound(&file, arena.allocator(), file.byId(15).?, mapping.Mat4.identity(), false, null, file.byId(18), &used, &bound);
        try std.testing.expect(used);
        try std.testing.expectEqual(@as(usize, 8), mesh.verts.len);
        try std.testing.expectEqual(@as(usize, 12), mesh.tris.len);
        try std.testing.expect(bound != null and context.absolute_error.within(bound.?, 1e-5));
    }

    // Self-touching notch (tip rounds onto opposite edge at (5,5)) must still be rejected.
    {
        const notch_src = context.step_fixture.document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCDIRECTION((0.,0.,1.));",
            "#5=IFCCARTESIANPOINT((0.,5.));",
            "#6=IFCCARTESIANPOINT((10.,5.));",
            "#7=IFCCARTESIANPOINT((10.,10.));",
            "#8=IFCCARTESIANPOINT((6.,10.));",
            "#9=IFCCARTESIANPOINT((5.,5.0000002));",
            "#10=IFCCARTESIANPOINT((4.,10.));",
            "#11=IFCCARTESIANPOINT((0.,10.));",
            "#12=IFCPOLYLINE((#5,#6,#7,#8,#9,#10,#11,#5));",
            "#13=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#12);",
            "#14=IFCCARTESIANPOINT((0.,0.));",
            "#15=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#14,0.5);",
            "#16=IFCDERIVEDPROFILEDEF(.AREA.,$,#13,#15,$);",
            "#17=IFCEXTRUDEDAREASOLIDTAPERED(#13,$,#4,3.,#16);",
            "#18=IFCSHAPEREPRESENTATION(#3,'Body','AdvancedSweptSolid',(#17));",
            "#19=IFCPRODUCTDEFINITIONSHAPE($,$,(#18));",
            "#20=IFCSLAB('notch',$,$,$,$,$,#19,$,$);",
            "#21=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
            "#22=IFCUNITASSIGNMENT((#21));",
            "#23=IFCPROJECT('P',$,$,$,$,$,$,(#3),#22);",
        });
        var file = try context.step_parser.parseBytes(allocator, notch_src, "notch-taper.ifc");
        defer file.deinit();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var used = false;
        var bound: ?context.absolute_error.Bound = null;
        try std.testing.expectError(error.IncompleteGeometry, buildWithBound(&file, arena.allocator(), file.byId(17).?, mapping.Mat4.identity(), false, null, file.byId(20), &used, &bound));
    }

    // Chained collapse across the closing seam exceeding declared precision must be rejected.
    {
        const seam_src = context.step_fixture.document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.001,#2,$);",
            "#4=IFCDIRECTION((0.,0.,1.));",
            "#5=IFCCARTESIANPOINT((32768.,32768.0004));",
            "#6=IFCCARTESIANPOINT((32778.,32768.));",
            "#7=IFCCARTESIANPOINT((32778.,32778.));",
            "#8=IFCCARTESIANPOINT((32768.,32778.));",
            "#9=IFCCARTESIANPOINT((32768.0008,32768.));",
            "#10=IFCCARTESIANPOINT((32767.9992,32768.0002));",
            "#11=IFCPOLYLINE((#9,#6,#7,#8,#5,#10,#9));",
            "#12=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#11);",
            "#13=IFCCARTESIANPOINT((-32768.,-32768.));",
            "#14=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#13,1.);",
            "#15=IFCDERIVEDPROFILEDEF(.AREA.,$,#12,#14,$);",
            "#16=IFCEXTRUDEDAREASOLIDTAPERED(#12,$,#4,3.,#15);",
            "#17=IFCSHAPEREPRESENTATION(#3,'Body','AdvancedSweptSolid',(#16));",
            "#18=IFCPRODUCTDEFINITIONSHAPE($,$,(#17));",
            "#19=IFCSLAB('seam',$,$,$,$,$,#18,$,$);",
            "#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
            "#21=IFCUNITASSIGNMENT((#20));",
            "#22=IFCPROJECT('P',$,$,$,$,$,$,(#3),#21);",
        });
        var file = try context.step_parser.parseBytes(allocator, seam_src, "seam-taper.ifc");
        defer file.deinit();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var used = false;
        var bound: ?context.absolute_error.Bound = null;
        try std.testing.expectError(error.IncompleteGeometry, buildWithBound(&file, arena.allocator(), file.byId(16).?, mapping.Mat4.identity(), false, null, file.byId(19), &used, &bound));
    }
}
