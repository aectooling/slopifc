//! Geometry taxonomy — intermediate representation between IFC entities and
//! the mesh backend.

/// A 3D point / vector, depending on context.
pub const Point3 = [3]f64;
pub const Vec3 = [3]f64;

/// Linear extrusion of a closed planar profile loop in world space.
/// `dir` need not be unit length; `depth` scales the swept distance.
pub const Extrude = struct {
    base_loop: []const Point3,
    dir: Vec3,
    depth: f64,
};

/// Geometry node. `placeholder` means recognized but not yet mapped.
pub const Node = union(enum) {
    placeholder,
    extrude: Extrude,
    /// Faceted body in solid-local frame; product placement applied later.
    faceted: Faceted,
};

/// Vertex pool plus triangulated faces (direct passthrough).
pub const Faceted = struct {
    verts: []const Point3,
    tris: []const [3]u32,
    /// True when `verts` is already a position-welded or source-indexed pool and
    /// triangles index it directly. This lets the mesh backend skip a second
    /// coordinate hash and pair of growable staging arrays.
    verts_are_welded: bool = false,
    /// How far storage as f32 moved the corners, at most.
    blur: f64 = 0,
};
