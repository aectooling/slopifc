//! Opt-in STEP correction for a prism whose outline crosses itself once.
//!
//! An exporter writes this when it joins two offset rectangles in the wrong
//! order: the outline is a figure of eight, both ends repeat it, and a wall
//! stands on every edge. Two walls pass through each other at the crossing.
//! Divided there, the same faces enclose two solids that touch along a line.
//!
//! The larger lobe keeps the records and the winding of the source. A figure
//! of eight winds its lobes in opposite directions, so the faces of the
//! smaller lobe turn around. It becomes a second IfcFacetedBrep with the same
//! styles, or a second face set of the same surface model. No authored point
//! moves and no material goes.
//!
//! Both solids face outwards: one whose larger lobe faces inwards is left
//! alone, and so is one whose faces disagree. Face sets may face either way.
//! If the faces of a set disagree, there is no winding to keep. Once shared
//! points prove the prism, all of them turn outwards.
//!
//! Anything else stays as authored and reported: open shells, tapered or flat
//! prisms, several crossings, lobes of equal size, lobes that are
//! triangles or thinner than a millimetre on average (see repair_surface.zig), faces that meet in equal points with different IDs,
//! and records that something else uses. A prism on four points is left alone
//! too, because its ends cannot be told from its walls by their size.
const std = @import("std");
const surface = @import("repair_surface.zig");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const planarity = @import("face_planarity.zig");
const Patch = @import("repair_patch.zig").Patch;
const IfcFile = @import("../parser/parser.zig").IfcFile;
const Job = surface.Job;
const A = std.mem.Allocator;
const V3 = [3]f64;

const max_corners = 64;
/// The ends are translated copies to within this distance, in metres.
const shift_metres = 1e-8;
/// Least difference between the lobes, as a part of their sum.
const least_difference = 1e-6;

const Ring = struct {
    face: u64,
    bound: u64,
    outer: bool,
    forward: bool,
    loop: u64,
    /// In the direction of the face, whatever the flag of the bound says.
    /// Later, in the direction that is consistent with the near end.
    refs: []u64,
    agrees: bool = true,

    fn at(self: Ring, i: usize) u64 {
        return self.refs[i % self.refs.len];
    }
    fn find(self: Ring, ref: u64) ?usize {
        return std.mem.indexOfScalar(u64, self.refs, ref);
    }
};

const Plan = struct { owner: u64, shell: u64, brep: bool, split: Split };

/// Append the patches of every prism that can be divided, and return how many.
/// Their face sets are added to `seen`, which uses the allocator of the file.
pub fn collect(file: *const IfcFile, allocator: A, patches: *std.ArrayList(Patch), next_id: *u64, incoming: []const u32, metres: f64, seen: *std.AutoHashMapUnmanaged(u64, void)) !usize {
    var arena = std.heap.ArenaAllocator.init(file.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var job = Job{ .file = file, .a = a, .incoming = incoming, .metres = metres, .next = next_id.* };
    var plans: std.ArrayList(Plan) = .empty;
    var scratch = std.heap.ArenaAllocator.init(file.allocator);
    defer scratch.deinit();
    var breps = file.byType("IFCFACETEDBREP");
    while (breps.next()) |brep| {
        if (brep.args.len != 1) continue;
        const shell = brep.refIdAt(0) orelse continue;
        _ = scratch.reset(.retain_capacity);
        if (try examine(&job, scratch.allocator(), shell, true)) |split| try plans.append(a, .{ .owner = brep.id, .shell = shell, .brep = true, .split = split });
    }
    var models = file.byType("IFCFACEBASEDSURFACEMODEL");
    while (models.next()) |model| for (if (model.args.len == 1) model.listAt(0) orelse continue else continue) |member| {
        const shell = member.value.asRef() orelse continue;
        _ = scratch.reset(.retain_capacity);
        if (try examine(&job, scratch.allocator(), shell, false)) |split| try plans.append(a, .{ .owner = model.id, .shell = shell, .brep = false, .split = split });
    };
    if (plans.items.len == 0) return 0;

    const users = try Users.find(&job, plans.items);
    // The records that list the solids or the sets, with what each one gains.
    var lists: std.AutoArrayHashMapUnmanaged(u64, std.ArrayList(u64)) = .empty;
    var count: usize = 0;
    for (plans.items) |plan| {
        const holder = if (plan.brep) users.holder(&job, plan.owner) orelse continue else plan.owner;
        if (extend(file, holder, "") == null) continue;
        const styles: []const u64 = if (users.styles.get(plan.owner)) |list| list.items else &.{};
        const added = try write(&job, plan, styles);
        try seen.put(file.allocator, plan.shell, {});
        const slot = try lists.getOrPutValue(a, holder, .empty);
        try slot.value_ptr.append(a, added);
        count += 1;
    }
    for (lists.keys(), lists.values()) |id, added| {
        var text = std.Io.Writer.Allocating.init(a);
        for (added.items) |ref| try text.writer.print(",#{d}", .{ref});
        const parts = extend(file, id, text.written()).?;
        try job.patches.append(a, .{ .id = id, .replacement = try std.fmt.allocPrint(a, "#{d}={s}{s}{s}{s};", .{ id, file.byId(id).?.type_name, parts[0], parts[1], parts[2] }) });
    }
    try patches.ensureUnusedCapacity(allocator, job.patches.items.len);
    for (job.patches.items) |patch| patches.appendAssumeCapacity(.{ .id = patch.id, .replacement = try allocator.dupe(u8, patch.replacement) });
    next_id.* = job.next;
    return count;
}

/// The shape representation and the styles of each solid.
const Users = struct {
    shapes: std.AutoHashMapUnmanaged(u64, struct { id: u64 = 0, uses: u32 = 0 }) = .empty,
    styles: std.AutoHashMapUnmanaged(u64, std.ArrayList(u64)) = .empty,

    fn find(job: *Job, plans: []const Plan) !Users {
        var self = Users{};
        for (plans) |plan| if (plan.brep) try self.shapes.put(job.a, plan.owner, .{});
        if (self.shapes.count() == 0) return self;
        var shapes = job.file.byType("IFCSHAPEREPRESENTATION");
        while (shapes.next()) |shape| for (shape.listAt(3) orelse continue) |item| {
            const slot = self.shapes.getPtr(item.value.asRef() orelse continue) orelse continue;
            // Only the last of four arguments can be extended.
            slot.id = if (shape.args.len == 4) shape.id else 0;
            slot.uses += 1;
        };
        var styles = job.file.byType("IFCSTYLEDITEM");
        while (styles.next()) |style| {
            const id = style.refIdAt(0) orelse continue;
            if (!self.shapes.contains(id)) continue;
            try (try self.styles.getOrPutValue(job.a, id, .empty)).value_ptr.append(job.a, style.id);
        }
        return self;
    }

    /// The only representation that lists the solid, if nothing else uses
    /// the solid apart from styles that can be repeated.
    fn holder(self: *const Users, job: *const Job, brep: u64) ?u64 {
        const shape = self.shapes.get(brep).?;
        const styles: []const u64 = if (self.styles.get(brep)) |list| list.items else &.{};
        if (shape.id == 0 or shape.uses != 1 or job.incoming[job.file.rowById(brep).?] != 1 + styles.len) return null;
        for (styles) |style| if (job.incoming[job.file.rowById(style).?] != 0 or restyle(job.file, style, brep) == null) return null;
        return shape.id;
    }
};

fn arguments(file: *const IfcFile, id: u64) []const u8 {
    return std.mem.trim(u8, file.sources.items[file.rowById(id).?], " \r\n\t");
}

/// The arguments of a record whose last one is a list, divided at its end.
fn extend(file: *const IfcFile, id: u64, more: []const u8) ?[3][]const u8 {
    const text = arguments(file, id);
    if (!std.mem.endsWith(u8, text, ")")) return null;
    const list = std.mem.trimEnd(u8, text[0 .. text.len - 1], " \r\n\t");
    if (!std.mem.endsWith(u8, list, ")")) return null;
    const items = std.mem.trimEnd(u8, list[0 .. list.len - 1], " \r\n\t");
    // Not after a comment or in an empty list.
    if (items.len == 0 or !std.ascii.isDigit(items[items.len - 1])) return null;
    return .{ items, more, "))" };
}

/// The arguments of a style after the item that it applies to.
fn restyle(file: *const IfcFile, style: u64, item: u64) ?[]const u8 {
    var buffer: [32]u8 = undefined;
    const head = std.fmt.bufPrint(&buffer, "(#{d},", .{item}) catch return null;
    const text = arguments(file, style);
    return if (std.mem.startsWith(u8, text, head)) text[head.len..] else null;
}

/// Corners `c` of one end, in its direction, and `d` opposite them. Edges
/// i and j cross in `x` on the first end and in `y` on the second. Lobe 0 has
/// the corners i+1..j, and lobe 1 the others.
const Split = struct {
    near: Ring,
    far: Ring,
    walls: []const Ring,
    d: []const u64,
    i: usize,
    j: usize,
    x: V3,
    y: V3,
    larger: u1,
    /// Whether everything runs against the near end to face outwards.
    turn: bool,
};

fn examine(job: *Job, a: A, shell_id: u64, brep: bool) !?Split {
    const file = job.file;
    const shell = file.byId(shell_id) orelse return null;
    if (!shell.isType(if (brep) "IFCCLOSEDSHELL" else "IFCCONNECTEDFACESET") or shell.args.len != 1) return null;
    const faces = shell.listAt(0) orelse return null;
    if (faces.len < 5 + 2 or faces.len > max_corners + 2) return null;
    const n = faces.len - 2;
    // Almost every shell ends here: two ends of n corners, and n walls.
    var ends: usize = 0;
    var end: []const u64 = &.{};
    for (faces) |face| {
        const bounds = file.faceBoundRefsAt(face.value.asRef() orelse return null) orelse return null;
        if (bounds.len != 1) return null;
        const bound = mapping.faceBoundAt(file, bounds[0]) orelse return null;
        const refs = file.polyLoopAt(bound.loop_id) orelse return null;
        if (refs.len == n) {
            if (ends == 0) end = refs;
            ends += 1;
        } else if (refs.len != 4) return null;
        if (ends > 2) return null;
    }
    if (ends != 2 or !job.private(shell_id) or !mayCross(file, end)) return null;

    var caps: [2]Ring = undefined;
    const rings = try a.alloc(Ring, n);
    var wall_count: usize = 0;
    var cap_count: usize = 0;
    for (faces) |face| {
        const id = face.value.asRef().?;
        const bound_id = file.faceBoundRefsAt(id).?[0];
        const bound = mapping.faceBoundAt(file, bound_id).?;
        if (!job.private(id) or !job.private(bound_id) or !job.private(bound.loop_id) or !file.byId(id).?.isType("IFCFACE")) return null;
        const refs = try a.dupe(u64, file.polyLoopAt(bound.loop_id).?);
        if (!bound.forward) std.mem.reverse(u64, refs);
        const ring = Ring{ .face = id, .bound = bound_id, .outer = bound.outer, .forward = bound.forward, .loop = bound.loop_id, .refs = refs };
        if (refs.len == n) {
            caps[cap_count] = ring;
            cap_count += 1;
        } else {
            rings[wall_count] = ring;
            wall_count += 1;
        }
    }
    const near = caps[0];
    // A sound prism ends here.
    const first = try crossing(job, a, near) orelse return null;

    // One wall stands on each edge of the near end, and gives the corner
    // opposite each of its own. Shared IDs decide, not the winding.
    const walls = try a.alloc(Ring, n);
    const d = try a.alloc(u64, n);
    const ahead = try a.alloc(u64, n);
    var coherent = true;
    for (walls, d, ahead, 0..) |*wall, *opposite, *following, k| {
        const from = near.at(k);
        const to = near.at(k + 1);
        var found = false;
        for (rings) |ring| {
            const at = ring.find(to) orelse continue;
            const agrees = ring.at(at + 1) == from;
            if (!agrees and ring.at(at + 3) != from) continue;
            if (found) return null;
            found = true;
            wall.* = ring;
            wall.agrees = agrees;
            opposite.* = ring.at(at + 2);
            following.* = ring.at(if (agrees) at + 3 else at + 1);
            if (!agrees) coherent = false;
        }
        if (!found) return null;
    }
    for (ahead, 0..) |ref, k| if (ref != d[(k + 1) % n]) return null;
    // The far end has those corners in the same order. Where the winding is
    // consistent it runs the other way, which pairs the edges there.
    const far = &caps[1];
    if (far.at((far.find(d[0]) orelse return null) + 1) == d[1]) {
        std.mem.reverse(u64, far.refs);
        far.agrees = false;
        coherent = false;
    }
    const start = far.find(d[0]).?;
    for (d, 0..) |ref, k| if (far.at(start + n - k) != ref) return null;
    // A solid with a mixed winding is damaged in another way.
    if (brep and !coherent) return null;

    if (!try flat(file, a, rings) or !try flat(file, a, &caps)) return null;
    const second = try crossing(job, a, far.*) orelse return null;
    // Edge k of the near end runs from corner k. Opposite it, the far end
    // runs from k+1 to k.
    for (first.edges, 0..) |k, e| {
        const other = second.edges[e];
        const swapped = second.edges[1 - e];
        const want = (start + n - (k + 1) % n) % n;
        if (other != want and swapped != want) return null;
    }
    const shift = vec.sub(second.at, first.at);
    for (near.refs, d) |p, q| {
        const step = vec.sub(file.cartesianPointAt(q).?.c, file.cartesianPointAt(p).?.c);
        if (!(vec.length(vec.sub(step, shift)) * job.metres <= shift_metres)) return null;
    }

    const i = first.edges[0];
    const j = first.edges[1];
    var normals: [2]V3 = undefined;
    var areas: [2]f64 = undefined;
    var corners: [2]usize = .{ 0, 0 };
    for (&normals, &areas, &corners, [2][2]usize{ .{ i + 1, j }, .{ j + 1, i + n } }) |*normal, *area, *turns, range| {
        var sum: V3 = .{ 0, 0, 0 };
        var around: f64 = 0;
        var last: V3 = .{ 0, 0, 0 };
        for (range[0]..range[1] + 1) |k| {
            const p = vec.sub(file.cartesianPointAt(near.at(k)).?.c, first.at);
            sum = vec.add(sum, vec.cross(last, p));
            around += vec.distance(last, p);
            // The crossing is at the origin, before the first corner and after
            // the last. Points along a straight side are no corners.
            const next: V3 = if (k == range[1]) .{ 0, 0, 0 } else vec.sub(file.cartesianPointAt(near.at(k + 1)).?.c, first.at);
            const in = vec.sub(p, last);
            const out = vec.sub(next, p);
            if (vec.length(vec.cross(in, out)) * job.metres > surface.tolerance_metres * @max(vec.length(in), vec.length(out))) turns.* += 1;
            last = p;
        }
        around += vec.length(last);
        normal.* = sum;
        // Twice the area. Thinner lobes are an overshoot, not a part.
        area.* = vec.length(sum);
        if (!(area.* > surface.max_width_metres / job.metres * around)) return null;
    }
    if (!(vec.dot(normals[0], normals[1]) < 0)) return null;
    // Two neighbouring edges that overshoot their corner enclose a triangle,
    // and a third edge closes it. A part has sides of its own.
    if (@min(corners[0], corners[1]) < 3) return null;
    if (!(@abs(areas[0] - areas[1]) > least_difference * (areas[0] + areas[1]))) return null;
    const larger: u1 = if (areas[0] > areas[1]) 0 else 1;
    // The ends are apart, and not just shifted within their plane. The near
    // end of a solid faces away from the far one.
    const height = vec.dot(shift, vec.scale(normals[larger], 1 / areas[larger]));
    if (!(@abs(height) * job.metres > surface.tolerance_metres)) return null;
    if (brep and height > 0) return null;
    const kept = try job.a.dupe(Ring, walls);
    for (kept) |*wall| wall.refs = try job.a.dupe(u64, wall.refs);
    for (&caps) |*cap| cap.refs = try job.a.dupe(u64, cap.refs);
    return .{ .near = caps[0], .far = caps[1], .walls = kept, .d = try job.a.dupe(u64, d), .i = i, .j = j, .x = first.at, .y = second.at, .larger = larger, .turn = !coherent and height > 0 };
}

/// Faces that are warped at the precision of the file are for the pass that
/// splits them, which may already have changed this shell.
fn flat(file: *const IfcFile, a: A, rings: []const Ring) !bool {
    // In project units, and no coarser than the limit of that pass.
    var limit: f64 = 1e-5;
    var contexts = file.byType("IFCGEOMETRICREPRESENTATIONCONTEXT");
    while (contexts.next()) |context| {
        const value = (context.valueAt(3) orelse continue).asReal() orelse continue;
        if (value > 0) limit = @min(limit, value);
    }
    for (rings) |ring| {
        const points = try a.alloc(V3, ring.refs.len);
        for (ring.refs, points) |ref, *p| {
            const point = file.cartesianPointAt(ref) orelse return false;
            if (point.n != 3) return false;
            p.* = point.c;
        }
        if (!(planarity.deviation(points, &.{}).lower_bound <= limit)) return false;
    }
    return true;
}

/// Whether two edges of a ring may pass through each other. Rules out sound
/// prisms in f64 before `crossing` arranges their ends in f128, and only when
/// rounding cannot have changed the answer. Uses the projection of Face.read.
fn mayCross(file: *const IfcFile, refs: []const u64) bool {
    var ring: [max_corners][3]f64 = undefined;
    const n = refs.len;
    for (refs, ring[0..n]) |ref, *p| {
        const point = file.cartesianPointAt(ref) orelse return false;
        if (point.n != 3) return false;
        p.* = point.c;
    }
    const normal = vec.newellUnitNormal(ring[0..n]) orelse return false;
    var drop: usize = 0;
    for (1..3) |i| if (@abs(normal[i]) > @abs(normal[drop])) {
        drop = i;
    };
    var flattened: [max_corners][2]f64 = undefined;
    for (ring[0..n], flattened[0..n]) |p, *q| q.* = .{ p[(drop + 1) % 3], p[(drop + 2) % 3] };
    for (0..n - 2) |i| {
        const a = flattened[i];
        const b = flattened[i + 1];
        for (i + 2..n) |j| {
            if (i == 0 and j == n - 1) continue;
            const c = flattened[j];
            const d = flattened[(j + 1) % n];
            if (@max(a[0], b[0]) < @min(c[0], d[0]) or @max(c[0], d[0]) < @min(a[0], b[0]) or
                @max(a[1], b[1]) < @min(c[1], d[1]) or @max(c[1], d[1]) < @min(a[1], b[1])) continue;
            if (!oneSide(a, b, c, d) and !oneSide(c, d, a, b)) return true;
        }
    }
    return false;
}

/// Whether p and q are certainly on the same side of the line through a and b.
fn oneSide(a: [2]f64, b: [2]f64, p: [2]f64, q: [2]f64) bool {
    return certainSide(a, b, p) * certainSide(a, b, q) > 0;
}

/// The sign of the orientation, or 0 if rounding could have changed it.
fn certainSide(a: [2]f64, b: [2]f64, c: [2]f64) i8 {
    const left = (b[0] - a[0]) * (c[1] - a[1]);
    const right = (b[1] - a[1]) * (c[0] - a[0]);
    const value = left - right;
    // Twice the static bound of Shewchuk's orientation test, and a floor
    // for products that underflow.
    const bound = 4 * std.math.floatEps(f64) * (@abs(left) + @abs(right)) + 1e-290;
    return if (value > bound) 1 else if (value < -bound) -1 else 0;
}

const Crossing = struct { edges: [2]usize, at: V3 };

/// The two edges of a ring that cross, if nothing else touches.
fn crossing(job: *Job, a: A, ring: Ring) !?Crossing {
    var view = job.*;
    view.a = a;
    var face = try surface.Face.read(&view, ring.face) orelse return null;
    const n = ring.refs.len;
    if (face.nodes.items.len != n or face.edges.items.len != n) return null;
    if (!try face.divide() or face.nodes.items.len != n + 1) return null;
    var found: [2]usize = undefined;
    var count: usize = 0;
    for (face.edges.items) |edge| {
        if (edge.cuts.items.len == 2) continue;
        if (edge.cuts.items.len != 3 or edge.cuts.items[1].node != n or count == 2) return null;
        const p = ring.find(face.nodes.items[edge.a].id) orelse return null;
        const q = ring.find(face.nodes.items[edge.b].id) orelse return null;
        found[count] = if ((p + 1) % n == q) p else q;
        count += 1;
    }
    if (count != 2) return null;
    return .{ .edges = .{ @min(found[0], found[1]), @max(found[0], found[1]) }, .at = face.nodes.items[n].p };
}

/// Divide one prism. Returns the record that its list gains.
fn write(job: *Job, plan: Plan, styles: []const u64) !u64 {
    const a = job.a;
    const s = plan.split;
    const n = s.near.refs.len;
    var out = std.Io.Writer.Allocating.init(a);
    const w = &out.writer;
    const x = try job.newId();
    const y = try job.newId();
    try surface.writePoint(w, x, s.x);
    try surface.writePoint(w, y, s.y);
    var members: [2]std.ArrayList(u64) = .{ .empty, .empty };
    for ([2]Ring{ s.near, s.far }, [2]u64{ x, y }, 0..) |cap, cross, end| {
        for (0..2) |lobe| {
            var refs: std.ArrayList(u64) = .empty;
            try refs.append(a, cross);
            const from = if (lobe == 0) s.i + 1 else s.j + 1;
            const to = if (lobe == 0) s.j else s.i + n;
            for (from..to + 1) |k| try refs.append(a, if (end == 0) s.near.at(k) else s.d[k % n]);
            // The corners run along the near end, so against the far one.
            if (end == 1) std.mem.reverse(u64, refs.items);
            try place(job, w, &members, cap, refs.items, lobe, s, lobe == s.larger);
        }
    }
    for (s.walls, 0..) |wall, k| {
        const p = s.near.at(k);
        const q = s.near.at(k + 1);
        const r = s.d[k];
        const t = s.d[(k + 1) % n];
        if (k == s.i or k == s.j) {
            // Edge i runs from lobe 1 into lobe 0, and edge j back.
            const before: usize = if (k == s.i) 1 else 0;
            try place(job, w, &members, wall, &.{ x, p, r, y }, before, s, before == s.larger);
            try place(job, w, &members, wall, &.{ q, x, y, t }, 1 - before, s, 1 - before == s.larger);
        } else {
            const lobe: usize = if (k > s.i and k < s.j) 0 else 1;
            if (lobe == s.larger and wall.agrees and !s.turn) try members[lobe].append(a, wall.face) else try place(job, w, &members, wall, &.{ q, p, r, t }, lobe, s, true);
        }
    }
    const kept = members[s.larger].items;
    const other = members[1 - s.larger].items;
    const shell = try job.newId();
    const type_name = if (plan.brep) "IFCCLOSEDSHELL" else "IFCCONNECTEDFACESET";
    try w.print("\n#{d}={s}(({s}));", .{ shell, type_name, try job.list(other) });
    var added = shell;
    if (plan.brep) {
        added = try job.newId();
        try w.print("\n#{d}=IFCFACETEDBREP(#{d});", .{ added, shell });
        for (styles) |style| try w.print("\n#{d}=IFCSTYLEDITEM(#{d},{s};", .{ try job.newId(), added, restyle(job.file, style, plan.owner).? });
    }
    try job.patches.append(a, .{ .id = plan.shell, .replacement = try std.fmt.allocPrint(a, "#{d}={s}(({s}));{s}", .{ plan.shell, type_name, try job.list(kept), out.written() }) });
    return added;
}

/// Give `refs` to the face of `source`, or to a new face like it. They run in
/// the direction that is consistent with the near end, and turn around in the
/// smaller lobe.
fn place(job: *Job, w: *std.Io.Writer, members: *[2]std.ArrayList(u64), source: Ring, refs: []const u64, lobe: usize, split: Split, reuse: bool) !void {
    const ids = try job.a.dupe(u64, refs);
    if ((source.forward != (lobe == split.larger)) != split.turn) std.mem.reverse(u64, ids);
    if (reuse) {
        try job.patches.append(job.a, .{ .id = source.loop, .replacement = try std.fmt.allocPrint(job.a, "#{d}=IFCPOLYLOOP(({s}));", .{ source.loop, try job.list(ids) }) });
        try members[lobe].append(job.a, source.face);
        return;
    }
    try members[lobe].append(job.a, try job.writeFaceRecords(w, ids, source.outer, source.forward));
}

const testing = std.testing;
const parser = @import("../parser/parser.zig");
const P2 = [2]f64;

const Shape = struct {
    points: []const P2,
    brep: bool = true,
    /// Of the bounds.
    flag: []const u8 = ".T.",
    /// The wall that is missing.
    gap: ?usize = null,
    /// Of the far end.
    scale: f64 = 1,
    /// Faces that run the other way: a bit for each wall, then the ends.
    turned: u32 = 0,
    offset: [3]usize = .{ 0, 0, 1 },
    extra: []const u8 = "",
    /// Further arguments of the representation and of the model.
    tail: []const u8 = "",
    model_tail: []const u8 = "",
};

/// A prism between z = 0 and z = 1 with the points #100 and #200, the loops
/// #300 and #303, and the loops of the walls from #400.
fn document(a: A, shape: Shape) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(a);
    const w = &out.writer;
    const n = shape.points.len;
    try w.writeAll("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n#2=IFCUNITASSIGNMENT((#1));\n#6=IFCPROJECT('p',$,$,$,$,$,$,$,#2);\n");
    try w.print("#4={s}{s});\n#5=IFCSTYLEDITEM(#4,(#9),'s');\n#7=IFCSHAPEREPRESENTATION(#8,'Body','Brep',(#4){s});\n{s}\n#3={s}((#302,#305", .{
        if (shape.brep) "IFCFACETEDBREP(#3" else "IFCFACEBASEDSURFACEMODEL((#3)",
        shape.model_tail,
        shape.tail,
        shape.extra,
        if (shape.brep) "IFCCLOSEDSHELL" else "IFCCONNECTEDFACESET",
    });
    for (0..n) |k| if (k != shape.gap) try w.print(",#{d}", .{402 + 3 * k});
    try w.writeAll("));\n");
    for (0..2) |end| {
        const size = if (end == 1) shape.scale else 1;
        for (shape.points, 0..) |p, k| try w.print("#{d}=IFCCARTESIANPOINT(({d:.6},{d:.6},{d}.));\n", .{ 100 * (end + 1) + k, p[0] * size + @as(f64, @floatFromInt(end * shape.offset[0])), p[1] * size + @as(f64, @floatFromInt(end * shape.offset[1])), end * shape.offset[2] });
        const id = 300 + 3 * end;
        try w.print("#{d}=IFCPOLYLOOP((", .{id});
        const backwards = ((end == 0) == std.mem.eql(u8, shape.flag, ".T.")) != (shape.turned >> @intCast(n + end) & 1 != 0);
        for (0..n) |k| try w.print("{s}#{d}", .{ if (k == 0) "" else ",", 100 * (end + 1) + if (backwards) n - 1 - k else k });
        try w.print("));\n#{d}=IFCFACEOUTERBOUND(#{d},{s});\n#{d}=IFCFACE((#{d}));\n", .{ id + 1, id, shape.flag, id + 2, id + 1 });
    }
    for (0..n) |k| {
        const id = 400 + 3 * k;
        const next = (k + 1) % n;
        var refs = [4]usize{ 100 + k, 100 + next, 200 + next, 200 + k };
        if (std.mem.eql(u8, shape.flag, ".F.") != (shape.turned >> @intCast(k) & 1 != 0)) std.mem.reverse(usize, &refs);
        try w.print("#{d}=IFCPOLYLOOP((#{d},#{d},#{d},#{d}));\n#{d}=IFCFACEOUTERBOUND(#{d},{s});\n#{d}=IFCFACE((#{d}));\n", .{ id, refs[0], refs[1], refs[2], refs[3], id + 1, id, shape.flag, id + 2, id + 1 });
    }
    try w.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");
    return out.written();
}

fn rewritten(a: A, text: []const u8) ![]const u8 {
    var file = try parser.parseBytes(testing.allocator, text, "pinch");
    defer file.deinit();
    var out = std.Io.Writer.Allocating.init(a);
    _ = try @import("repair_faces.zig").rewrite(&file, &out.writer, true);
    return out.written();
}

/// Signed volume of a shell in which every directed edge has one opposite.
fn closedVolume(a: A, file: *const IfcFile, shell: u64) !f64 {
    var edges: std.AutoHashMapUnmanaged([2]u64, void) = .empty;
    var volume: f64 = 0;
    for (file.byId(shell).?.listAt(0).?) |member| {
        const bound = mapping.faceBoundAt(file, file.faceBoundRefsAt(member.value.asRef().?).?[0]).?;
        const refs = try a.dupe(u64, file.polyLoopAt(bound.loop_id).?);
        if (!bound.forward) std.mem.reverse(u64, refs);
        const o = file.cartesianPointAt(refs[0]).?.c;
        for (refs, 0..) |ref, k| {
            const next = refs[(k + 1) % refs.len];
            try testing.expect(!(try edges.getOrPut(a, .{ ref, next })).found_existing);
            volume += vec.dot(o, vec.cross(file.cartesianPointAt(ref).?.c, file.cartesianPointAt(next).?.c)) / 6;
        }
    }
    var it = edges.keyIterator();
    while (it.next()) |edge| try testing.expect(edges.contains(.{ edge[1], edge[0] }));
    return volume;
}

// A lobe of 2 x 4 below and to the left of (0, 4), and one of 3 x 5 above and
// to the right of it. The last edge and the third one cross there.
const eight = [_]P2{ .{ 0, 0 }, .{ -2, 0 }, .{ -2, 4 }, .{ 3, 4 }, .{ 3, 9 }, .{ 0, 9 } };

test "repair-pinch divides a figure of eight into two closed solids with the same style" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ ".T.", ".F." }) |flag| for (0..eight.len) |turn| {
        // Any corner can come first.
        var points = eight;
        std.mem.rotate(P2, &points, turn);
        const text = try rewritten(a, try document(a, .{ .points = &points, .flag = flag }));
        var file = try parser.parseBytes(testing.allocator, text, "two");
        defer file.deinit();
        const items = file.byId(7).?.listAt(3).?;
        try testing.expectEqual(2, items.len);
        try testing.expectEqual(4, items[0].value.asRef().?);
        const other = file.byId(items[1].value.asRef().?).?;
        try testing.expect(other.isType("IFCFACETEDBREP"));
        // The larger lobe keeps its records, and both face outwards.
        try testing.expectApproxEqAbs(3 * 5, try closedVolume(a, &file, 3), 1e-9);
        try testing.expectApproxEqAbs(2 * 4, try closedVolume(a, &file, other.refIdAt(0).?), 1e-9);
        for (0..6) |k| try testing.expectEqual(points[k], file.cartesianPointAt(100 + k).?.c[0..2].*);
        var styles = file.byType("IFCSTYLEDITEM");
        var count: usize = 0;
        while (styles.next()) |style| : (count += 1) {
            try testing.expectEqual(9, style.listAt(1).?[0].value.asRef().?);
            if (style.id != 5) try testing.expectEqual(other.id, style.refIdAt(0).?);
        }
        try testing.expectEqual(2, count);
        try testing.expectEqualStrings(text, try rewritten(a, text));
    };
}

test "repair-pinch keeps a small part that has its own sides" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 0.01 x 0.3 on a plate of 1.6 x 3.
    const text = try rewritten(a, try document(a, .{ .points = &.{ .{ 0, 0 }, .{ 1.6, 0 }, .{ 1.6, 3.01 }, .{ 1.9, 3.01 }, .{ 1.9, 3 }, .{ 0, 3 } } }));
    var file = try parser.parseBytes(testing.allocator, text, "small");
    defer file.deinit();
    const other = file.byId(file.byId(7).?.listAt(3).?[1].value.asRef().?).?;
    try testing.expectApproxEqAbs(1.6 * 3, try closedVolume(a, &file, 3), 1e-9);
    try testing.expectApproxEqAbs(0.01 * 0.3, try closedVolume(a, &file, other.refIdAt(0).?), 1e-9);
}

test "repair-pinch divides a slanted prism" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try rewritten(a, try document(a, .{ .points = &eight, .offset = .{ 1, 2, 1 } }));
    var file = try parser.parseBytes(testing.allocator, text, "slanted");
    defer file.deinit();
    const other = file.byId(file.byId(7).?.listAt(3).?[1].value.asRef().?).?;
    try testing.expectApproxEqAbs(3 * 5, try closedVolume(a, &file, 3), 1e-9);
    try testing.expectApproxEqAbs(2 * 4, try closedVolume(a, &file, other.refIdAt(0).?), 1e-9);
}

test "repair-pinch adds a set to a surface model, and keeps an inward winding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var points = eight;
    std.mem.reverse(P2, &points);
    const text = try rewritten(a, try document(a, .{ .points = &points, .brep = false }));
    var file = try parser.parseBytes(testing.allocator, text, "sets");
    defer file.deinit();
    const sets = file.byId(4).?.listAt(0).?;
    try testing.expectEqual(2, sets.len);
    try testing.expectApproxEqAbs(-3 * 5, try closedVolume(a, &file, 3), 1e-9);
    try testing.expectApproxEqAbs(-2 * 4, try closedVolume(a, &file, sets[1].value.asRef().?), 1e-9);
    try testing.expectEqual(1, file.byId(7).?.listAt(3).?.len);
    try testing.expectEqualStrings(text, try rewritten(a, text));
}

test "repair-pinch turns the faces of a set outwards if they disagree" {
    for (0..256) |turned| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text = try rewritten(a, try document(a, .{ .points = &eight, .brep = false, .turned = @intCast(turned), .flag = if (turned % 3 == 0) ".F." else ".T." }));
        var file = try parser.parseBytes(testing.allocator, text, "mixed");
        defer file.deinit();
        const sets = file.byId(4).?.listAt(0).?;
        try testing.expectEqual(2, sets.len);
        // All of them turned is an inward winding, which stays.
        const sign: f64 = if (turned == 255) -1 else 1;
        try testing.expectApproxEqAbs(sign * 3 * 5, try closedVolume(a, &file, 3), 1e-9);
        try testing.expectApproxEqAbs(sign * 2 * 4, try closedVolume(a, &file, sets[1].value.asRef().?), 1e-9);
        if (turned % 16 == 1) try testing.expectEqualStrings(text, try rewritten(a, text));
    }
}

test "repair-pinch leaves other outlines, open or tapered shells and shared records" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var equal = eight;
    equal[3][0] = 2;
    equal[4] = .{ 2, 8 };
    equal[5][1] = 8;
    var thin = eight;
    thin[1][0] = -0.0009;
    thin[2][0] = -0.0009;
    var inward = eight;
    std.mem.reverse(P2, &inward);
    for ([_]Shape{
        // An L, which crosses nothing, and a loop inside a loop.
        .{ .points = &.{ .{ 0, 0 }, .{ 3, 0 }, .{ 3, 1 }, .{ 1, 1 }, .{ 1, 4 }, .{ 0, 4 } } },
        .{ .points = &.{ .{ 0, 0 }, .{ 9, 0 }, .{ 9, 9 }, .{ 2, 9 }, .{ 2, 3 }, .{ 5, 3 }, .{ 5, 6 }, .{ 0, 6 } } },
        // Three lobes, equal lobes and a lobe of less than a millimetre.
        .{ .points = &.{ .{ 0, 0 }, .{ 4, 4 }, .{ 9, 0 }, .{ 9, 5 }, .{ 4, 1 }, .{ 0, 5 } } },
        .{ .points = &equal },
        .{ .points = &thin },
        // A corner that was overshot, also with a point along its last edge.
        .{ .points = &.{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 3.04 }, .{ 4.1, 3 }, .{ 0, 3 } } },
        .{ .points = &.{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 3.04 }, .{ 4.05, 3.02 }, .{ 4.1, 3 }, .{ 0, 3 } } },
        // Inside out, and ends that are apart only within their plane.
        .{ .points = &inward },
        .{ .points = &eight, .offset = .{ 20, 7, 0 } },
        .{ .points = &eight, .offset = .{ 20, 7, 0 }, .brep = false },
        // A solid whose faces disagree, and an open one.
        .{ .points = &eight, .turned = 1 },
        .{ .points = &eight, .turned = 128 },
        .{ .points = &eight, .gap = 2 },
        .{ .points = &eight, .scale = 1.25 },
        // Another user of the solid, a face, a loop, a style or the shell.
        .{ .points = &eight, .extra = "#8=IFCFOO(#4);" },
        .{ .points = &eight, .extra = "#8=IFCFOO(#302);" },
        .{ .points = &eight, .extra = "#8=IFCFOO(#400);" },
        .{ .points = &eight, .extra = "#8=IFCFOO(#5);" },
        .{ .points = &eight, .extra = "#8=IFCFOO(#3);" },
        .{ .points = &eight, .brep = false, .extra = "#8=IFCFOO(#3);" },
        // Records with an argument too many.
        .{ .points = &eight, .tail = ",(#9)" },
        .{ .points = &eight, .brep = false, .model_tail = ",(#9)" },
    }) |shape| {
        const text = try document(a, shape);
        try testing.expectEqualStrings(text, try rewritten(a, text));
    }
}

test "repair-pinch rules out an end only if the exact arrangement finds no crossing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(449);
    const random = prng.random();
    var out = std.Io.Writer.Allocating.init(a);
    const w = &out.writer;
    try w.writeAll("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n");
    // A coarse grid gives many touching, collinear and repeated corners.
    const count = 2000;
    for (1..count + 1) |face| {
        const id = face * 100;
        const n = random.intRangeAtMost(usize, 5, 8);
        try w.print("#{d}=IFCPOLYLOOP((", .{id});
        for (0..n) |k| try w.print("{s}#{d}", .{ if (k == 0) "" else ",", id + 10 + k });
        try w.print("));\n#{d}=IFCFACEOUTERBOUND(#{d},.T.);\n#{d}=IFCFACE((#{d}));\n", .{ id + 1, id, id + 2, id + 1 });
        for (0..n) |k| {
            const x = @as(f64, @floatFromInt(random.uintLessThan(u32, 7))) * 0.1;
            const y = @as(f64, @floatFromInt(random.uintLessThan(u32, 7))) * 0.3 + 1000;
            try w.print("#{d}=IFCCARTESIANPOINT(({d:.6},{d:.6},{d:.6}));\n", .{ id + 10 + k, x, y, if (face % 2 == 0) x + y else 0 });
        }
    }
    try w.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");
    var file = try parser.parseBytes(testing.allocator, out.written(), "ends");
    defer file.deinit();
    var job = Job{ .file = &file, .a = a, .incoming = &.{}, .metres = 1, .next = 0 };
    var ruled_out: usize = 0;
    var crossed: usize = 0;
    for (1..count + 1) |face| {
        const id = face * 100;
        const refs = file.polyLoopAt(id).?;
        const ring = Ring{ .face = id + 2, .bound = id + 1, .outer = true, .forward = true, .loop = id, .refs = try a.dupe(u64, refs) };
        const found = try crossing(&job, a, ring) != null;
        if (mayCross(&file, refs)) {
            if (found) crossed += 1;
        } else {
            try testing.expect(!found);
            ruled_out += 1;
        }
    }
    try testing.expect(crossed > 50 and ruled_out > 50);
}
