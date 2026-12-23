const std = @import("std");
pub const V = @Vector(3, f64);
pub const Tri = [3]V;
pub fn scale(v: V, t: f64) V {
    return v * @as(V, @splat(t));
}
pub fn dot(a: V, b: V) f64 {
    return @reduce(.Add, a * b);
}
pub noinline fn cross(a: V, b: V) V {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
pub const inf = std.math.inf(f64);
pub const Box = struct {
    lo: V = @splat(inf),
    hi: V = @splat(-inf),
    pub fn point(p: V) Box {
        return .{ .lo = p, .hi = p };
    }
    pub noinline fn join(a: Box, b: Box) Box {
        return .{ .lo = @min(a.lo, b.lo), .hi = @max(a.hi, b.hi) };
    }
    pub fn center(a: Box) V {
        return scale(a.lo + a.hi, 0.5);
    }
    pub noinline fn area(a: Box) f64 {
        const e = @max(a.hi - a.lo, @as(V, @splat(0)));
        return e[0] * e[1] + e[1] * e[2] + e[2] * e[0];
    }
    pub noinline fn distance(a: Box, b: Box) f64 {
        const d = @max(@max(a.lo - b.hi, b.lo - a.hi), @as(V, @splat(0)));
        return dot(d, d);
    }
    pub fn contains(a: Box, b: Box) bool {
        return @reduce(.And, a.lo <= b.lo) and @reduce(.And, a.hi >= b.hi);
    }
    pub noinline fn triangle(t: Tri) Box {
        return .{ .lo = @min(t[0], t[1], t[2]), .hi = @max(t[0], t[1], t[2]) };
    }
};
pub const Transform = struct {
    cols: [3]V,
    offset: V,
    noinline fn linear(m: Transform, v: V) V {
        return scale(m.cols[0], v[0]) + scale(m.cols[1], v[1]) + scale(m.cols[2], v[2]);
    }
    pub fn determinant(m: Transform) f64 {
        return dot(m.cols[0], cross(m.cols[1], m.cols[2]));
    }
    pub noinline fn relative(m: Transform, other: Transform) ?Transform {
        const det = m.determinant();
        if (@abs(det) <= 1e-12) return null;
        const x = scale(cross(m.cols[1], m.cols[2]), 1 / det);
        const y = scale(cross(m.cols[2], m.cols[0]), 1 / det);
        const z = scale(cross(m.cols[0], m.cols[1]), 1 / det);
        const inv = Transform{ .offset = @splat(0), .cols = .{ .{ x[0], y[0], z[0] }, .{ x[1], y[1], z[1] }, .{ x[2], y[2], z[2] } } };
        return .{ .offset = inv.linear(other.offset - m.offset), .cols = .{ inv.linear(other.cols[0]), inv.linear(other.cols[1]), inv.linear(other.cols[2]) } };
    }
    pub noinline fn apply(m: Transform, v: V) V {
        return m.offset + m.linear(v);
    }
    pub noinline fn bounds(m: Transform, b: Box) Box {
        var out = Box.point(m.offset);
        for (m.cols, 0..) |col, i| {
            const a = scale(col, @as([3]f64, b.lo)[i]);
            const c = scale(col, @as([3]f64, b.hi)[i]);
            out.lo += @min(a, c);
            out.hi += @max(a, c);
        }
        return out;
    }
};
pub const default_work_budget: u64 = 50_000_000;

pub fn workBudget(requested: u64) u64 {
    return if (requested == 0) default_work_budget else requested;
}

pub const Request = extern struct {
    version: u32 = 2,
    size: u32 = @sizeOf(Request),
    flags: u32 = 33,
    exclusion_flags: u32 = 0x17,
    // Set members (flag 4): a span of Wire.Member, ptr then len.
    members_ptr: u32 = 0,
    members_len: u32 = 0,
    hard_tolerance_m: f64 = 0.001,
    clearance_m: f64 = 0,
    work_budget: u64 = default_work_budget,
    memory_limit_bytes: u64 = 128 << 20,
    cancel_at_work: u64 = 0,
    max_findings: u32 = 10_000,
    max_tri_bvh_leaf: u32 = 4,
    reserved: [6]u32 = @splat(0),
};
comptime {
    std.debug.assert(@sizeOf(Request) == 96 and @offsetOf(Request, "max_findings") == 64);
}
pub const Control = struct {
    req: Request,
    work: u64 = 0,
    poll: ?*const fn () bool = null,
    pub noinline fn tick(c: *Control) !void {
        if (c.work % 1024 == 0 and c.poll != null and c.poll.?()) return error.Cancelled;
        c.work += 1;
        if (c.req.cancel_at_work != 0 and c.work >= c.req.cancel_at_work) return error.Cancelled;
        if (c.work > workBudget(c.req.work_budget)) return error.WorkBudget;
    }
};
pub const Mesh = struct {
    vertices: []const f32,
    indices: []const u32,
    stride: u32,
    bounds: Box,
    pub noinline fn triangle(m: Mesh, i: u32) Tri {
        var t: Tri = undefined;
        for (&t, m.indices[3 * @as(usize, i) ..][0..3]) |*p, id| {
            const xyz = m.vertices[@as(usize, id) * m.stride ..][0..3];
            p.* = .{ xyz[0], xyz[1], xyz[2] };
        }
        return t;
    }
};
/// `set` holds bit 1 for Set A and bit 2 for Set B.
pub const Product = struct { geometry: u32, model: u32, id: u64, set: u32, matrix: Transform, origin: V, guid: []const u8 = "", ifc_class: []const u8 = "", name: []const u8 = "", storey: []const u8 = "", digest: []const u8 = "", storey_guid: []const u8 = "", elevation_m: ?f64 = null, family: u64 = 0, physical: bool = true };

pub fn Wire(comptime Span: type) type {
    return struct {
        pub const Meta = extern struct { guid: Span = .{}, ifc_class: Span = .{}, name: Span = .{}, storey: Span = .{}, storey_guid: Span = .{}, physical: u32 = 0, has_elevation: u32 = 0, elevation_m: f64 = 0 };
        pub const Model = extern struct { version: u32 = 0, size: u32 = 0, model: u32 = 0, reserved: u32 = 0, render: u32 = 0, block: u32 = 0, meta: Span = .{}, edges: Span = .{}, digest: Span = .{} };
        pub const Ingest = extern struct { version: u32 = 0, size: u32 = 0, model: u32 = 0, reserved: u32 = 0 };
        pub const Page = extern struct { offset: u32 = 0, count: u32 = 0, kind: u32 = 0, model: u32 = 0, element: u64 = 0, storey: Span = .{}, discipline_a: Span = .{}, discipline_b: Span = .{} };
        /// `id` 0 selects every product of `model`. `sets` is 1 (A), 2 (B) or 3.
        pub const Member = extern struct { id: u64 = 0, model: u32 = 0, sets: u32 = 0 };
        pub const Info = extern struct { version: u32 = 1, size: u32 = @sizeOf(Info), count: u32 = 0, status: u32 = 0, work: u64 = 0, peak_bytes: u64 = 0, retained_bytes: u64 = 0, ingest_ns: u64 = 0, detect_ns: u64 = 0 };
    };
}
