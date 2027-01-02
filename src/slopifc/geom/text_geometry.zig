//! Format-specific f64 placement of the shared source walk. No model frame,
//! f32 upload, material table, or unrelated selected product participates.
const std = @import("std");
const geom = @import("geom.zig");
const mapping = @import("mapping.zig");
const absolute = @import("faceted_error.zig");
const frame = @import("source_frame.zig");
const rounding = @import("render_rounding.zig");
const tolerance = @import("render_tolerance.zig");
const vec = @import("vec.zig");
pub const Mesh = struct {
    allocator: std.mem.Allocator,
    nv: u32,
    nt: u32,
    verts: []f64,
    tris: []const u32,
    pub fn deinit(self: *Mesh) void {
        self.allocator.free(self.verts);
        self.* = undefined;
    }
};
const ExportMesh = Mesh;

pub fn world(group: geom.ItemMesh) mapping.Mat4 {
    return if (group.map_transform_baked) group.placement_transform else mapping.Mat4.mul(group.placement_transform, group.map_transform);
}

/// Keep streamed STEP vertices and materialized placements bit-identical.
pub inline fn placedPoint(matrix: mapping.Mat4, mesh: anytype, index: usize) error{UnrepresentableExportCoordinates}![3]f64 {
    @setFloatMode(.strict);
    const p = matrix.transformPoint(.{ mesh.verts[index * 3], mesh.verts[index * 3 + 1], mesh.verts[index * 3 + 2] });
    for (p) |coordinate| if (!std.math.isFinite(coordinate)) return error.UnrepresentableExportCoordinates;
    return p;
}

pub fn expand(allocator: std.mem.Allocator, group: geom.ItemMesh) !ExportMesh {
    @setFloatMode(.strict);
    const verts = try allocator.alloc(f64, group.mesh.verts.len);
    errdefer allocator.free(verts);
    const matrix = world(group);
    for (0..group.mesh.nv) |v| {
        verts[v * 3 ..][0..3].* = try placedPoint(matrix, group.mesh, v);
    }
    return .{ .allocator = allocator, .nv = group.mesh.nv, .nt = group.mesh.nt, .verts = verts, .tris = group.mesh.tris };
}

pub fn point(mesh: anytype, index: u32) [3]f64 {
    const base = @as(usize, index) * 3;
    return .{ mesh.verts[base], mesh.verts[base + 1], mesh.verts[base + 2] };
}

pub fn hasArea(a: [3]f64, b: [3]f64, c: [3]f64) bool {
    const cross = vec.cross(vec.sub(b, a), vec.sub(c, a));
    return cross[0] != 0 or cross[1] != 0 or cross[2] != 0;
}

/// World displacement of one binary32 bin per stored local coordinate, in file
/// units and capped at 0.1 mm. Contexts such as Revit's 1e-9 m declare less than
/// a local f32 mesh can store; its own rounding is not a geometry defect.
/// Placement is f64 here, so distance from the origin earns no allowance.
pub fn storageRounding(group: geom.ItemMesh, metres_per_unit: f64) f64 {
    var largest: [3]f64 = .{ 0, 0, 0 };
    for (group.mesh.verts, 0..) |value, i| largest[i % 3] = rounding.maxF64(largest[i % 3], @abs(value));
    const matrix = world(group);
    var squared: f64 = 0;
    for (0..3) |row| {
        var bin: f64 = 0;
        for (0..3) |column| bin += @abs(matrix.m[row * 4 + column]) * tolerance.step(largest[column]);
        squared += bin * bin;
    }
    return rounding.minF64(@sqrt(squared), tolerance.cleanup_metres / metres_per_unit);
}

/// Charge source conversion and actual f64 placement together, canceling
/// the common translation before interval arithmetic.
pub fn measured(mesh: ExportMesh, group: geom.ItemMesh, bound: absolute.Bound, precision: f64) bool {
    const matrix = world(group);
    for (0..mesh.nv) |v| {
        var delta: [3]rounding.Interval = undefined;
        const local = absolute.box(point(group.mesh, @intCast(v)), bound);
        const expected = absolute.affine(matrix, local, false);
        for (0..3) |axis| {
            const actual = rounding.subtract(frame.exact(mesh.verts[v * 3 + axis]), frame.exact(matrix.m[axis * 4 + 3]));
            delta[axis] = rounding.subtract(expected[axis], actual);
        }
        if (rounding.displacement(delta, .{ 0, 0, 0 }) > precision) return false;
    }
    return topology(mesh, group);
}

/// Compare support before adding the world translation. Counting vertices
/// cannot detect collapse to three distinct collinear output points.
pub fn topology(mesh: ExportMesh, group: geom.ItemMesh) bool {
    const matrix = world(group);
    for (0..mesh.nt) |t| {
        const ids = group.mesh.tris[t * 3 ..][0..3];
        const a = point(group.mesh, ids[0]);
        const b = point(group.mesh, ids[1]);
        const c = point(group.mesh, ids[2]);
        // Test in the original source frame. Even a linear f64 rotation can
        // turn an exactly collinear source triple into a tiny rounded sliver.
        // These indices are unconditionally removed after source verification;
        // none of that manufactured support is published.
        if (!hasArea(a, b, c)) continue;
        const ab = matrix.transformVec(vec.sub(b, a));
        const ac = matrix.transformVec(vec.sub(c, a));
        const normal = vec.cross(ab, ac);
        const out_a = point(mesh, ids[0]);
        const out_ab = vec.sub(point(mesh, ids[1]), out_a);
        const out_ac = vec.sub(point(mesh, ids[2]), out_a);
        const out_normal = vec.cross(out_ab, out_ac);
        for (normal ++ out_normal) |component| if (!std.math.isFinite(component)) return false;
        if (normal[0] == 0 and normal[1] == 0 and normal[2] == 0) return false;
        if (!hasArea(out_a, point(mesh, ids[1]), point(mesh, ids[2])) or vec.dot(normal, out_normal) <= 0) return false;
        if (vec.length(vec.sub(out_ab, ab)) > vec.length(ab) / 1024 or
            vec.length(vec.sub(out_ac, ac)) > vec.length(ac) / 1024 or
            vec.length(vec.sub(out_normal, normal)) > vec.length(normal) / 1024) return false;
    }
    return true;
}
