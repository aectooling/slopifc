//! Section outlines: straight sides whose corners may have a radius, rounded
//! by tangent arcs. Coordinates are relative to the centre of the bounding box,
//! which is the origin of every IfcParameterizedProfileDef.
const std = @import("std");
const vec = @import("vec.zig");
const curve_quality = @import("curve_quality.zig");

const V2 = vec.Vec2;
const max_corners = 14;
pub const Error = curve_quality.Error || error{UnsupportedEntity};

pub const Corner = struct { point: V2, radius: f64 = 0 };

/// Closed counter-clockwise outline.
pub const Outline = struct {
    buffer: [max_corners]Corner = undefined,
    len: usize,

    fn init(comptime n: usize, items: [n]Corner) Outline {
        var result: Outline = .{ .len = n };
        result.buffer[0..n].* = items;
        return result;
    }

    pub fn corners(self: *const Outline) []const Corner {
        return self.buffer[0..self.len];
    }

    pub fn rounded(self: *const Outline) bool {
        for (self.corners()) |corner| if (corner.radius > 0) return true;
        return false;
    }

    /// Where the arcs touch the edges. Radii that do not fit are unsupported.
    fn tangency(self: *const Outline) error{UnsupportedEntity}!Tangency {
        const items = self.corners();
        const n = items.len;
        var result: Tangency = .{};
        for (items, 0..) |corner, i| {
            const r = corner.radius;
            if (r == 0) continue;
            if (!std.math.isFinite(r) or r < 0) return error.UnsupportedEntity;
            const a = direction(corner.point, items[(i + n - 1) % n].point) orelse return error.UnsupportedEntity;
            const b = direction(corner.point, items[(i + 1) % n].point) orelse return error.UnsupportedEntity;
            const cos = a[0] * b[0] + a[1] * b[1];
            const sin = @abs(a[0] * b[1] - a[1] * b[0]);
            if (sin < 1e-6) return error.UnsupportedEntity;
            result.arcs[i] = .{ .a = a, .b = b, .cos = cos, .sin = sin, .length = r * (1 + cos) / sin };
        }
        for (0..n) |i| {
            const p = (i + n - 1) % n;
            const used = result.arcs[p].length + result.arcs[i].length;
            if (used == 0) continue;
            const edge = vec.distance2(items[p].point, items[i].point);
            const slack = 1e-9 * edge;
            if (!(edge - used >= -slack)) return error.UnsupportedEntity;
            result.joined[i] = edge - used <= slack;
        }
        return result;
    }

    /// Points of the rounded outline. Every arc gets the same number of chords,
    /// so outlines with the same tangency can be lofted point by point.
    pub fn sample(self: *const Outline, alloc: std.mem.Allocator, quality: ?curve_quality.Resolved) Error![]V2 {
        const touching = try self.tangency();
        var radius: f64 = 0;
        var turn: f64 = 0;
        for (self.corners(), touching.arcs[0..self.len]) |corner, arc| {
            if (corner.radius == 0) continue;
            radius = @max(radius, corner.radius);
            turn = @max(turn, arc.turn());
        }
        // Twelve chords per quarter turn keep the default sagitta below 0.22%
        // of the radius without packing short chords along a thin web.
        const count: usize = if (radius == 0) 0 else if (quality) |q| try q.segments(radius, turn, 2) else 12;
        const limit = std.math.mul(usize, self.len, std.math.add(usize, count, 1) catch return error.GeometryTooLarge) catch return error.GeometryTooLarge;
        try curve_quality.checkPointCount(limit, V2);
        var out: std.ArrayListUnmanaged(V2) = .empty;
        defer out.deinit(alloc);
        try out.ensureTotalCapacity(alloc, limit);
        for (self.corners(), touching.arcs[0..self.len], touching.joined[0..self.len]) |corner, arc, joined| {
            // A consumed edge leaves one shared point, already emitted.
            const first = @intFromBool(joined);
            if (corner.radius == 0) {
                if (!joined) out.appendAssumeCapacity(corner.point);
                continue;
            }
            for (first..count + 1) |i| {
                const t = arc.turn() * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(count));
                // Offsets along the two edges; both reduce to 1 - sin and
                // 1 - cos at a right angle.
                const u = if (i == count) 0 else corner.radius * ((1 + arc.cos * @cos(t)) / arc.sin - @sin(t));
                const v = if (i == count) arc.length else corner.radius * (1 - @cos(t)) / arc.sin;
                out.appendAssumeCapacity(.{
                    corner.point[0] + arc.a[0] * u + arc.b[0] * v,
                    corner.point[1] + arc.a[1] * u + arc.b[1] * v,
                });
            }
        }
        return out.toOwnedSlice(alloc);
    }

    pub fn sharp(self: *const Outline, alloc: std.mem.Allocator) error{OutOfMemory}![]V2 {
        const out = try alloc.alloc(V2, self.len);
        for (out, self.corners()) |*point, corner| point.* = corner.point;
        return out;
    }

    /// Equal sample indices mean the same place on both outlines.
    pub fn sameTopology(self: *const Outline, other: *const Outline) error{UnsupportedEntity}!bool {
        if (self.len != other.len) return false;
        for (self.corners(), other.corners()) |a, b| if ((a.radius == 0) != (b.radius == 0)) return false;
        return std.mem.eql(bool, &(try self.tangency()).joined, &(try other.tangency()).joined);
    }
};

const Arc = struct {
    /// Unit directions towards the previous and next corner.
    a: V2 = .{ 0, 0 },
    b: V2 = .{ 0, 0 },
    cos: f64 = 0,
    sin: f64 = 1,
    /// Distance from the corner to either tangent point.
    length: f64 = 0,

    fn turn(self: Arc) f64 {
        return std.math.atan2(self.sin, -self.cos);
    }
};

const Tangency = struct {
    arcs: [max_corners]Arc = @splat(.{}),
    /// The edge before this corner has no straight part left.
    joined: [max_corners]bool = @splat(false),
};

fn direction(from: V2, to: V2) ?V2 {
    return vec.normalize2(.{ to[0] - from[0], to[1] - from[1] });
}

fn positive(values: []const f64) bool {
    for (values) |value| if (!std.math.isFinite(value) or value <= 0) return false;
    return true;
}

fn nonNegative(values: []const f64) bool {
    for (values) |value| if (!std.math.isFinite(value) or value < 0) return false;
    return true;
}

/// Tangent of a face slope; faces at 45 degrees or more are not a section.
fn slopeRatio(angle: f64) ?f64 {
    const ratio = @tan(angle);
    return if (@abs(angle) < std.math.pi / 4.0 and std.math.isFinite(ratio)) ratio else null;
}

/// RoundingRadius is a positive length; only a hollow rectangle may omit it.
pub fn roundedRectangle(width: f64, height: f64, radius: f64) ?Outline {
    return if (radius > 0) rectangle(width, height, radius) else null;
}

pub fn rectangle(width: f64, height: f64, radius: f64) ?Outline {
    if (!positive(&.{ width, height }) or !nonNegative(&.{radius}) or 2 * radius > @min(width, height)) return null;
    const x = width / 2;
    const y = height / 2;
    return .init(4, .{
        .{ .point = .{ -x, -y }, .radius = radius },
        .{ .point = .{ x, -y }, .radius = radius },
        .{ .point = .{ x, y }, .radius = radius },
        .{ .point = .{ -x, y }, .radius = radius },
    });
}

pub fn trapezium(bottom: f64, top: f64, height: f64, offset: f64) ?Outline {
    if (!positive(&.{ bottom, top, height }) or !std.math.isFinite(offset)) return null;
    const x = bottom / 2;
    const y = height / 2;
    return .init(4, .{
        .{ .point = .{ -x, -y } },
        .{ .point = .{ x, -y } },
        .{ .point = .{ offset + top - x, y } },
        .{ .point = .{ offset - x, y } },
    });
}

pub const Flange = struct {
    width: f64,
    thickness: f64,
    fillet: f64,
    edge: f64,
    slope: f64,

    // Use the same quarter-width thickness convention as T sections.
    fn side(f: Flange, web: f64, depth: f64) ?[4]Corner {
        if (!positive(&.{ f.width, f.thickness }) or !nonNegative(&.{ f.fillet, f.edge }) or web >= f.width) return null;
        const k = slopeRatio(f.slope) orelse return null;
        const x = f.width / 2;
        const y = -depth / 2;
        const tip = f.thickness - k * x / 2;
        const root = tip + k * (x - web / 2);
        if (!(tip > 0 and root > 0 and tip < depth)) return null;
        return .{
            .{ .point = .{ -x, y } },
            .{ .point = .{ x, y } },
            .{ .point = .{ x, y + tip }, .radius = f.edge },
            .{ .point = .{ web / 2, y + root }, .radius = f.fillet },
        };
    }
};

pub fn iShape(depth: f64, web: f64, bottom: Flange, top: Flange) ?Outline {
    if (!positive(&.{ depth, web }) or bottom.thickness + top.thickness >= depth) return null;
    const b = bottom.side(web, depth) orelse return null;
    const t = top.side(web, depth) orelse return null;
    if (b[3].point[1] >= -t[3].point[1]) return null;
    return .init(12, .{
        b[0],                  b[1],                  b[2],                 b[3],
        reflect(t[3], 1, -1),  reflect(t[2], 1, -1),  reflect(t[1], 1, -1), reflect(t[0], 1, -1),
        reflect(t[2], -1, -1), reflect(t[3], -1, -1), reflect(b[3], -1, 1), reflect(b[2], -1, 1),
    });
}

fn reflect(c: Corner, x: f64, y: f64) Corner {
    return .{ .point = .{ x * c.point[0], y * c.point[1] }, .radius = c.radius };
}

/// Both DIN 536 rails are symmetric about the web. Type A has an
/// additional shoulder on each side of the foot.
pub const CraneRail = struct {
    height: f64,
    head: f64,
    head_depth: f64,
    head_edge: f64,
    web: f64,
    base: f64,
    base_depth: f64,
    base_edge: f64,
    shoulder: ?V2 = null,
    radius: f64 = 0,

    pub fn outline(r: CraneRail) ?Outline {
        if (!nonNegative(&.{r.radius}) or !positive(&.{ r.height, r.head, r.head_edge, r.web, r.base, r.base_edge }) or
            !(r.web < @min(r.head, r.base) and r.head_edge < r.head_depth and r.base_edge < r.base_depth and r.base_depth + r.head_depth < r.height)) return null;
        const h = r.height / 2;
        var o = Outline{ .len = 0 };
        o.buffer[0] = .{ .point = .{ r.base / 2, -h } };
        o.buffer[1] = .{ .point = .{ r.base / 2, r.base_edge - h } };
        var i: usize = 2;
        if (r.shoulder) |p| {
            if (!(p[0] > r.web and p[0] < r.base and p[1] > r.base_edge and p[1] < r.base_depth)) return null;
            o.buffer[2] = .{ .point = .{ p[0] / 2, p[1] - h } };
            i += 1;
        }
        o.buffer[i] = .{ .point = .{ r.web / 2, r.base_depth - h } };
        o.buffer[i + 1] = .{ .point = .{ r.web / 2, h - r.head_depth } };
        o.buffer[i + 2] = .{ .point = .{ r.head / 2, h - r.head_edge } };
        o.buffer[i + 3] = .{ .point = .{ r.head / 2, h }, .radius = r.radius };
        o.len = 2 * (i + 4);
        for (0..i + 4) |j| o.buffer[o.len - j - 1] = reflect(o.buffer[j], -1, 1);
        return o;
    }
};

pub fn centreLine(alloc: std.mem.Allocator, points: []const V2, thickness: f64) error{OutOfMemory}!?[]V2 {
    if (points.len < 2 or !positive(&.{thickness})) return null;
    const loop = try alloc.alloc(V2, points.len * 2);
    var keep = false;
    defer if (!keep) alloc.free(loop);
    var prev = direction(points[0], points[1]) orelse return null;
    for (points, 0..) |p, i| {
        const next = if (i + 1 < points.len) direction(p, points[i + 1]) orelse return null else prev;
        // Intersection of the two offset lines at the join.
        const denom = 1 + prev[0] * next[0] + prev[1] * next[1];
        if (denom <= 1e-12) return null;
        const scale = thickness / (2 * denom);
        const dx = (prev[1] + next[1]) * scale;
        const dy = -(prev[0] + next[0]) * scale;
        loop[i] = .{ p[0] + dx, p[1] + dy };
        loop[loop.len - 1 - i] = .{ p[0] - dx, p[1] - dy };
        prev = next;
    }
    keep = true;
    return loop;
}

/// U and Z share flange dimensions and tangent radii. FlangeWidth includes
/// the web. In a Z the top flange extends left and the bottom extends right.
pub const Channel = struct {
    depth: f64,
    width: f64,
    web: f64,
    flange: f64,
    fillet: f64,
    edge: f64,
    kind: union(enum) { u: f64, z },

    pub fn outline(c: Channel) ?Outline {
        if (!positive(&.{ c.depth, c.width, c.web, c.flange }) or !nonNegative(&.{ c.fillet, c.edge }) or
            2 * c.flange >= c.depth or c.web >= c.width) return null;
        const y = c.depth / 2;
        const x = c.width / 2;
        if (c.kind == .z) {
            const w = c.web / 2;
            const tip = c.width - w;
            const inner = y - c.flange;
            return .init(8, .{
                .{ .point = .{ -w, -y } },
                .{ .point = .{ tip, -y } },
                .{ .point = .{ tip, -inner }, .radius = c.edge },
                .{ .point = .{ w, -inner }, .radius = c.fillet },
                .{ .point = .{ w, y } },
                .{ .point = .{ -tip, y } },
                .{ .point = .{ -tip, inner }, .radius = c.edge },
                .{ .point = .{ -w, inner }, .radius = c.fillet },
            });
        }
        // The IFC U-section measures thickness at the centre of the width.
        const k = slopeRatio(c.kind.u) orelse return null;
        const root = y - c.flange - (x - c.web) * k;
        const tip = y - c.flange + x * k;
        if (!(root > 0 and root < y and tip > 0 and tip < y)) return null;
        return .init(8, .{
            .{ .point = .{ -x, -y } },
            .{ .point = .{ x, -y } },
            .{ .point = .{ x, -tip }, .radius = c.edge },
            .{ .point = .{ -x + c.web, -root }, .radius = c.fillet },
            .{ .point = .{ -x + c.web, root }, .radius = c.fillet },
            .{ .point = .{ x, tip }, .radius = c.edge },
            .{ .point = .{ x, y } },
            .{ .point = .{ -x, y } },
        });
    }
};

/// A bent C sheet has concentric inner and outer corners. Omitted radii
/// describe the sharp polygon used by nominal steel profiles.
pub fn cShape(depth: f64, width: f64, wall: f64, girth: f64, radius: f64) ?Outline {
    if (!positive(&.{ depth, width, wall, girth }) or !nonNegative(&.{radius}) or
        2 * wall >= width or girth <= wall or 2 * girth >= depth) return null;
    const x = width / 2;
    const y = depth / 2;
    const outer = if (radius > 0) radius + wall else 0;
    return .init(12, .{
        .{ .point = .{ -x, -y }, .radius = outer },
        .{ .point = .{ x, -y }, .radius = outer },
        .{ .point = .{ x, -y + girth } },
        .{ .point = .{ x - wall, -y + girth } },
        .{ .point = .{ x - wall, -y + wall }, .radius = radius },
        .{ .point = .{ -x + wall, -y + wall }, .radius = radius },
        .{ .point = .{ -x + wall, y - wall }, .radius = radius },
        .{ .point = .{ x - wall, y - wall }, .radius = radius },
        .{ .point = .{ x - wall, y - girth } },
        .{ .point = .{ x, y - girth } },
        .{ .point = .{ x, y }, .radius = outer },
        .{ .point = .{ -x, y }, .radius = outer },
    });
}

/// Legs along the left and bottom of the bounding box. The IFC figure gives
/// Thickness at the leg ends; LegSlope thickens both legs towards the root.
pub fn lShape(depth: f64, width: f64, thickness: f64, fillet: f64, edge: f64, slope: f64) ?Outline {
    if (!positive(&.{ depth, width, thickness }) or !nonNegative(&.{ fillet, edge }) or thickness >= @min(depth, width)) return null;
    const k = slopeRatio(slope) orelse return null;
    const x = width / 2;
    const y = depth / 2;
    // Intersection of the inner faces, from the bottom left corner.
    const u = (thickness + k * (depth - thickness) - k * k * width) / (1 - k * k);
    const v = (thickness + k * (width - thickness) - k * k * depth) / (1 - k * k);
    if (!(u > 0 and u < width and v > 0 and v < depth)) return null;
    return .init(6, .{
        .{ .point = .{ -x, -y } },
        .{ .point = .{ x, -y } },
        .{ .point = .{ x, -y + thickness }, .radius = edge },
        .{ .point = .{ -x + u, -y + v }, .radius = fillet },
        .{ .point = .{ -x + thickness, y }, .radius = edge },
        .{ .point = .{ -x, y } },
    });
}

pub const TShape = struct {
    depth: f64,
    width: f64,
    web: f64,
    flange: f64,
    fillet: f64 = 0,
    flange_edge: f64 = 0,
    web_edge: f64 = 0,
    web_slope: f64 = 0,
    flange_slope: f64 = 0,

    /// Flange on top. The IFC figure gives WebThickness at half the depth and
    /// FlangeThickness a quarter of the width from the flange ends.
    pub fn outline(t: TShape) ?Outline {
        if (!positive(&.{ t.depth, t.width, t.web, t.flange }) or !nonNegative(&.{ t.fillet, t.flange_edge, t.web_edge }) or
            t.flange >= t.depth or t.web >= t.width) return null;
        const kw = slopeRatio(t.web_slope) orelse return null;
        const kf = slopeRatio(t.flange_slope) orelse return null;
        const x = t.width / 2;
        const y = t.depth / 2;
        const foot = t.web / 2 - kw * y;
        const tip = y - t.flange + kf * (x - t.width / 4);
        // Intersection of the web face with the underside of the flange.
        const root_x = (t.web / 2 + kw * (y - t.flange - kf * t.width / 4)) / (1 - kw * kf);
        const root_y = y - t.flange + kf * (root_x - t.width / 4);
        if (!(foot > 0 and foot < x and tip > -y and tip < y and root_x > 0 and root_x < x and root_y > -y and root_y < y)) return null;
        return .init(8, .{
            .{ .point = .{ -foot, -y }, .radius = t.web_edge },
            .{ .point = .{ foot, -y }, .radius = t.web_edge },
            .{ .point = .{ root_x, root_y }, .radius = t.fillet },
            .{ .point = .{ x, tip }, .radius = t.flange_edge },
            .{ .point = .{ x, y } },
            .{ .point = .{ -x, y } },
            .{ .point = .{ -x, tip }, .radius = t.flange_edge },
            .{ .point = .{ -root_x, root_y }, .radius = t.fillet },
        });
    }
};

const testing = std.testing;

fn loopArea(points: []const V2) f64 {
    var sum: f64 = 0;
    for (points, 0..) |p, i| {
        const q = points[(i + 1) % points.len];
        sum += p[0] * q[1] - q[0] * p[1];
    }
    return sum / 2;
}

test "L-shape keeps its thickness at the leg ends and slopes both inner faces" {
    const k = @tan(5.0 * std.math.pi / 180.0);
    const outline = lShape(2, 1.5, 0.2, 0, 0, 5.0 * std.math.pi / 180.0).?;
    const c = outline.corners();
    // Bounding box centred on the origin, legs along -x and -y.
    try testing.expectEqual(V2{ -0.75, -1 }, c[0].point);
    try testing.expectEqual(V2{ 0.75, -0.8 }, c[2].point);
    try testing.expectApproxEqAbs(-0.55, c[4].point[0], 1e-15);
    try testing.expectEqual(1, c[4].point[1]);
    try testing.expectApproxEqAbs(k, (c[3].point[1] - c[2].point[1]) / (c[2].point[0] - c[3].point[0]), 1e-12);
    try testing.expectApproxEqAbs(k, (c[3].point[0] - c[4].point[0]) / (c[4].point[1] - c[3].point[1]), 1e-12);
}

test "T-shape measures sloped web and flange where the IFC figure does" {
    const degree = std.math.pi / 180.0;
    const outline = (TShape{ .depth = 2, .width = 3, .web = 0.3, .flange = 0.25, .web_slope = 2 * degree, .flange_slope = 5 * degree }).outline().?;
    const c = outline.corners();
    // Web face at half the depth.
    const web = (0 - c[1].point[1]) / (c[2].point[1] - c[1].point[1]);
    try testing.expectApproxEqAbs(0.15, c[1].point[0] + web * (c[2].point[0] - c[1].point[0]), 1e-12);
    try testing.expectApproxEqAbs(@tan(2 * degree), (c[2].point[0] - c[1].point[0]) / (c[2].point[1] - c[1].point[1]), 1e-12);
    // Flange underside a quarter of the width in, thinner at the ends.
    const flange = (0.75 - c[2].point[0]) / (c[3].point[0] - c[2].point[0]);
    try testing.expectApproxEqAbs(0.75, c[2].point[1] + flange * (c[3].point[1] - c[2].point[1]), 1e-12);
    try testing.expect(c[3].point[1] > c[2].point[1]);
    try testing.expectEqual(V2{ 1.5, 1 }, c[4].point);
}

test "rounded corners are tangent to sloped faces and hold the requested chord error" {
    const a = testing.allocator;
    const quality: curve_quality.Resolved = .{ .chord_error = 1e-6, .max_angle = 0.1, .max_segments = 4096 };
    // Right angles: concave fillets add (1 - pi/4) r^2, convex edges remove it.
    const straight = lShape(2, 1, 0.2, 0.25, 0.1, 0).?;
    const loop = try straight.sample(a, quality);
    defer a.free(loop);
    const quarter = 1.0 - std.math.pi / 4.0;
    try testing.expectApproxEqAbs(0.56 + quarter * (0.25 * 0.25 - 2 * 0.1 * 0.1), loopArea(loop), 1e-6);
    // Any angle: the arc stays at its radius from the centre on the bisector.
    const sloped = lShape(2, 1.5, 0.2, 0.25, 0, 0.1).?;
    const points = try sloped.sample(a, quality);
    defer a.free(points);
    const c = sloped.corners();
    const u = direction(c[3].point, c[2].point).?;
    const w = direction(c[3].point, c[4].point).?;
    const sin = @abs(u[0] * w[1] - u[1] * w[0]);
    const centre: V2 = .{ c[3].point[0] + (u[0] + w[0]) * 0.25 / sin, c[3].point[1] + (u[1] + w[1]) * 0.25 / sin };
    for (points[3 .. points.len - 2]) |p| try testing.expectApproxEqAbs(0.25, vec.distance2(p, centre), 1e-12);
}

test "touching radii share their tangent point and larger ones do not fit" {
    const a = testing.allocator;
    // Edge radius equal to the thickness, fillet filling the rest of the leg.
    const full = lShape(1, 1, 0.2, 0.6, 0.2, 0).?;
    const loop = try full.sample(a, null);
    defer a.free(loop);
    try testing.expectEqual(3 + 3 * 13 - 4, loop.len);
    for (loop, 0..) |p, i| try testing.expect(vec.distance2(p, loop[(i + 1) % loop.len]) > 1e-3);
    try testing.expectError(error.UnsupportedEntity, lShape(1, 1, 0.2, 0.61, 0.2, 0).?.sample(a, null));
    try testing.expect(!try full.sameTopology(&lShape(1, 1, 0.2, 0.5, 0.2, 0).?));
}

test "impossible section dimensions have no outline" {
    const nan = std.math.nan(f64);
    try testing.expect(lShape(1, 1, 1, 0, 0, 0) == null);
    try testing.expect(lShape(1, 0.2, 0.2, 0, 0, 0) == null);
    try testing.expect(lShape(1, 1, 0.1, -0.1, 0, 0) == null);
    try testing.expect(lShape(1, 1, 0.1, 0, nan, 0) == null);
    try testing.expect(lShape(1, 1, 0.1, 0, 0, 1) == null);
    try testing.expect(lShape(1, 1, 0.1, 0, 0, -0.5) == null);
    const t: TShape = .{ .depth = 2, .width = 3, .web = 0.3, .flange = 0.25 };
    try testing.expect(t.outline() != null);
    inline for (.{ .{ "web", 3 }, .{ "flange", 2 }, .{ "depth", 0 }, .{ "fillet", -1 }, .{ "web_slope", 0.2 }, .{ "flange_slope", 0.4 } }) |change| {
        var bad = t;
        @field(bad, change[0]) = change[1];
        try testing.expect(bad.outline() == null);
    }
}
