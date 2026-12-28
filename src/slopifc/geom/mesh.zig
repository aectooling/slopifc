//! Backend-neutral triangle mesh with explicit allocator ownership.

const std = @import("std");

pub const Mesh = struct {
    allocator: std.mem.Allocator,
    nv: u32,
    nt: u32,
    verts: []f32,
    norms: []f32,
    tris: []u32,
    /// Optional 0-based source face index for each triangle (used to map
    /// `IfcIndexedColourMap` face colours onto triangulated `IfcPolygonalFaceSet`).
    tri_faces: []u32 = &.{},
    source_face_count: u32 = 0,
    borrowed: bool = false,
    /// Optional exact min/max of finite `verts` (`[min_x, min_y, min_z, max_x, max_y, max_z]`),
    /// populated by `MapMeshCache` for pre-validated canonical identity masters.
    raw_bounds: ?[6]f32 = null,
    /// An area-weighted normal was too small to normalize in this frame.
    /// Its substitute direction is not transferable across scales.
    faceted_normal_fallback: bool = false,
    /// An extrusion that leans more than 45 degrees from its cap normal, still
    /// laid out as its producer made it. Its solid is proved as stored, but a
    /// later rounding can turn it inside out, so each one owes a new proof.
    oblique: bool = false,

    /// A successfully evaluated empty solid owns no allocations.
    pub fn empty(allocator: std.mem.Allocator) Mesh {
        return .{ .allocator = allocator, .nv = 0, .nt = 0, .verts = &.{}, .norms = &.{}, .tris = &.{} };
    }

    /// Counts must fit both the public u32 fields and flattened triples.
    pub fn checkCounts(nv: usize, nt: usize) error{MeshTooLarge}!void {
        const limit = @min(std.math.maxInt(u32), std.math.maxInt(usize) / 3);
        if (nv > limit or nt > limit) return error.MeshTooLarge;
    }

    /// Adopt buffers already allocated by `allocator`.
    pub fn fromOwned(
        allocator: std.mem.Allocator,
        verts: []f32,
        norms: []f32,
        tris: []u32,
    ) !Mesh {
        if (verts.len % 3 != 0 or norms.len != verts.len or tris.len % 3 != 0)
            return error.InvalidMeshBuffers;
        try checkCounts(verts.len / 3, tris.len / 3);

        return .{
            .allocator = allocator,
            .nv = @intCast(verts.len / 3),
            .nt = @intCast(tris.len / 3),
            .verts = verts,
            .norms = norms,
            .tris = tris,
        };
    }

    /// Copy backend-owned buffers into memory owned by `allocator`.
    pub fn initCopy(
        allocator: std.mem.Allocator,
        verts: []const f32,
        norms: []const f32,
        tris: []const u32,
    ) !Mesh {
        const owned_verts = try allocator.dupe(f32, verts);
        errdefer allocator.free(owned_verts);
        const owned_norms = try allocator.dupe(f32, norms);
        errdefer allocator.free(owned_norms);
        const owned_tris = try allocator.dupe(u32, tris);
        errdefer allocator.free(owned_tris);
        return fromOwned(allocator, owned_verts, owned_norms, owned_tris);
    }

    pub fn clone(self: Mesh, allocator: std.mem.Allocator) !Mesh {
        var copy = try initCopy(allocator, self.verts, self.norms, self.tris);
        errdefer copy.deinit();
        if (self.tri_faces.len != 0) copy.tri_faces = try allocator.dupe(u32, self.tri_faces);
        copy.source_face_count = self.source_face_count;
        copy.faceted_normal_fallback = self.faceted_normal_fallback;
        copy.oblique = self.oblique;
        return copy;
    }

    /// Validate the structural and numeric invariants required by exporters.
    pub fn validateForExport(self: *const Mesh) !void {
        if (self.nv == 0 or self.nt == 0) return error.EmptyMesh;
        if (self.verts.len != @as(usize, self.nv) * 3 or
            self.norms.len != self.verts.len or
            self.tris.len != @as(usize, self.nt) * 3)
            return error.InvalidMeshBuffers;
        for (self.verts) |coordinate| {
            if (!std.math.isFinite(coordinate)) return error.NonFiniteMeshCoordinate;
        }
        for (self.tris) |index| {
            if (index >= self.nv) return error.MeshIndexOutOfBounds;
        }
    }

    /// Exact finite AABB `[min_x, min_y, min_z, max_x, max_y, max_z]` for `nv`
    /// vertices, or null when empty or any coordinate is non-finite.
    pub fn computeRawBounds(verts: []const f32, nv: usize) ?[6]f32 {
        if (nv == 0) return null;
        var min_x: f32 = std.math.inf(f32);
        var min_y: f32 = std.math.inf(f32);
        var min_z: f32 = std.math.inf(f32);
        var max_x: f32 = -std.math.inf(f32);
        var max_y: f32 = -std.math.inf(f32);
        var max_z: f32 = -std.math.inf(f32);
        for (0..nv) |i| {
            const base = i * 3;
            const vx = verts[base];
            const vy = verts[base + 1];
            const vz = verts[base + 2];
            if (!std.math.isFinite(vx) or !std.math.isFinite(vy) or !std.math.isFinite(vz)) return null;
            if (vx < min_x) min_x = vx;
            if (vy < min_y) min_y = vy;
            if (vz < min_z) min_z = vz;
            if (vx > max_x) max_x = vx;
            if (vy > max_y) max_y = vy;
            if (vz > max_z) max_z = vz;
        }
        return .{ min_x, min_y, min_z, max_x, max_y, max_z };
    }

    /// Buffer sizes, zero when they belong to another mesh.
    pub fn ownBytes(self: Mesh) usize {
        return if (self.borrowed) 0 else 4 * (self.verts.len + self.norms.len + self.tris.len + self.tri_faces.len);
    }

    pub fn deinit(self: *Mesh) void {
        if (!self.borrowed) {
            self.allocator.free(self.verts);
            self.allocator.free(self.norms);
            self.allocator.free(self.tris);
            if (self.tri_faces.len != 0) self.allocator.free(self.tri_faces);
        }
        self.* = undefined;
    }
};
