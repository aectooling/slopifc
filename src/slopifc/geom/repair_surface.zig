//! Opt-in STEP correction for planar faces of an IfcFaceBasedSurfaceModel whose
//! bounds cross by less than a millimetre. Exporters leave them where an arc
//! was divided after an opening or a corner had been placed on it:
//!
//! - an outer bound that overshoots itself, and encloses a thin reversed lobe;
//! - a hole with a corner just outside the outer bound.
//!
//! The face keeps the region that its bounds wind around once. The lobe goes,
//! and the hole becomes a notch. A hole that passes through the outer bound in
//! several places can leave several pieces, and each one becomes a face.
//! Edges that run back over themselves cancel.
//! Four-sided faces that stand on a changed edge, between two changed faces,
//! are cut at the same points, so that they still meet. The parts that stand
//! on a lobe go with it only if such faces enclose the whole lobe. Otherwise
//! all parts stay, because other faces may be joined to them.
//!
//! On otherwise unchanged faces, matching runs of collinear subdivisions
//! can also be replaced by one straight edge on both sides of a seam.
//! A resulting sub-precision strip tip may contract to one of its two
//! endpoints if both vertex fans allow it. No point is repositioned. A
//! face stays as authored, and stays reported, if an opening would vanish, if
//! more than a sliver would go, or if anything else uses its records.
//!
//! An outline that encloses two real parts is not an overshoot. See
//! repair_surface_pinch.zig.
const std = @import("std");
const strip = @import("repair_strip.zig");
const parser = @import("../parser/parser.zig");
const units = @import("../units.zig");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const Patch = @import("repair_patch.zig").Patch;
const IfcFile = parser.IfcFile;
const A = std.mem.Allocator;
const V3 = [3]f64;

/// Greatest mean width of everything that one face loses, in metres.
pub const max_width_metres = 1e-3;
/// Greatest part of the smallest changed bound that a face loses.
const max_area_part = 0.01;
/// Points of a face lie within this distance of its plane, and a new point
/// keeps this distance from every other. In metres.
pub const tolerance_metres = 1e-5;
const max_edges = 4096;
/// Orientations below this part of the squared extent are rounding of f128.
const uncertain = 1e-30;

pub const Stats = struct { samples: usize = 0, contracted: usize = 0, pinched: usize = 0, pieces: usize = 0 };

/// Append one replacement for each changed record, followed by the records
/// that it adds. They live in `allocator`, which is expected to be an arena.
/// `next_id` is the next unused ID, before and after. Needs an eager file.
pub fn collect(file: *const IfcFile, allocator: A, patches: *std.ArrayList(Patch), next_id: *u64, incoming: []const u32) !Stats {
    var stats: Stats = .{};
    if (file.record_store != null or file.sources.items.len != file.instanceCount()) return error.InvalidOptions;
    const metres = units.resolveLengthStrict(file) orelse return stats;
    if (!(metres > 0 and std.math.isFinite(metres))) return stats;
    // Each set once. A divided prism is complete, and has its patches.
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(file.allocator);
    stats.pinched = try @import("repair_surface_pinch.zig").collect(file, allocator, patches, next_id, incoming, metres, &seen);
    var models = file.byType("IFCFACEBASEDSURFACEMODEL");
    while (models.next()) |model| {
        for (model.listAt(0) orelse continue) |member| {
            const id = member.value.asRef() orelse continue;
            if ((try seen.getOrPut(file.allocator, id)).found_existing) continue;
            const set = file.byId(id) orelse continue;
            if (!set.isType("IFCCONNECTEDFACESET") or set.args.len != 1) continue;
            const members = set.listAt(0) orelse continue;
            var arena = std.heap.ArenaAllocator.init(file.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const faces = try a.alloc(u64, members.len);
            for (members, faces) |arg, *face| face.* = arg.value.asRef() orelse break else {
                var job = Job{ .file = file, .a = a, .incoming = incoming, .metres = metres, .next = next_id.* };
                if (!try job.run(id, faces)) continue;
                try patches.ensureUnusedCapacity(allocator, job.patches.items.len);
                for (job.patches.items) |patch| {
                    patches.appendAssumeCapacity(.{ .id = patch.id, .replacement = try allocator.dupe(u8, patch.replacement) });
                }
                next_id.* = job.next;
                stats.samples += job.samples;
                stats.pieces += job.pieces.items.len;
                stats.contracted += job.removed.count();
            }
        }
    }
    return stats;
}

const Key = [3]u64;
fn key(p: V3) Key {
    var k: Key = undefined;
    for (&k, p) |*v, x| v.* = if (x == 0) 0 else @bitCast(x);
    return k;
}
fn edgeKey(p: V3, q: V3) [2]Key {
    const a = key(p);
    const b = key(q);
    return if (std.mem.order(u64, &a, &b) == .lt) .{ a, b } else .{ b, a };
}

/// A part of an authored edge on which walls stay. An end is null where the edge itself ends.
const Span = [2]?u64;
const Trim = struct { from: Key, spans: []const Span };

/// One face set. Its patches are used together or not at all.
pub const Job = struct {
    file: *const IfcFile,
    a: A,
    incoming: []const u32,
    metres: f64,
    next: u64,
    patches: std.ArrayList(Patch) = .empty,
    trims: std.AutoHashMapUnmanaged([2]Key, Trim) = .empty,
    changed: std.AutoHashMapUnmanaged(u64, void) = .empty,
    removed: strip.Removed = .empty,
    samples: usize = 0,
    /// Faces for further pieces of the changed ones, and their records.
    pieces: std.ArrayList(u64) = .empty,
    records: std.ArrayList(u8) = .empty,
    /// How many unchanged four-sided faces stand on each edge.
    walls: std.AutoHashMapUnmanaged([2]Key, u32) = .empty,

    pub fn private(self: *const Job, id: u64) bool {
        return self.incoming[self.file.rowById(id) orelse return false] == 1;
    }

    pub fn newId(self: *Job) !u64 {
        const id = self.next;
        self.next = std.math.add(u64, id, 1) catch return error.ValueOutOfRange;
        return id;
    }

    // A planar strip can have hundreds of subdivisions along each
    // straight side. Remove a run only when its neighbour has the same
    // point IDs in reverse order and nobody else references the samples.
    const Run = struct {
        loop: u64,
        refs: []const u64,
        start: usize,
        steps: usize,
        forward: bool,

        fn at(self: Run, i: usize) u64 {
            return self.refs[(self.start + i) % self.refs.len];
        }

        fn matches(self: Run, other: Run) bool {
            if (self.loop == other.loop or self.steps != other.steps) return false;
            for (0..self.steps + 1) |i| {
                const j = if (self.forward == other.forward) self.steps - i else i;
                if (self.at(i) != other.at(j)) return false;
            }
            return true;
        }
    };

    const Runs = struct {
        pending: std.AutoHashMapUnmanaged(u64, Run) = .empty,
        paired: std.ArrayList([2]Run) = .empty,

        fn sample(p: V3, q: V3, r: V3, metres: f64) bool {
            const axis = vec.sub(r, p);
            const v = vec.sub(q, p);
            const along = vec.dot(axis, v);
            const length = vec.length(axis);
            return along > 0 and along < vec.dot(axis, axis) and
                vec.length(vec.cross(axis, v)) <= length * (1e-12 / metres);
        }

        fn gather(self: *Runs, job: *Job, face: *const Face) !void {
            if (face.loops.len != 1) return;
            const loop = face.loops[0];
            const refs = job.file.polyLoopAt(loop) orelse return;
            const n = refs.len;
            if (n < 5 or n != face.nodes.items.len or !face.simple) return;
            const bound = job.file.faceBoundRefsAt(face.id).?[0];
            if (!job.private(face.id) or !job.private(bound) or !job.private(loop) or !job.file.byId(face.id).?.isType("IFCFACE")) return;
            const nodes = face.nodes.items;
            const keep = try job.a.alloc(bool, n);
            var corners: usize = 0;
            var start: usize = 0;
            for (refs, 0..) |ref, i| {
                keep[i] = job.incoming[job.file.rowById(ref).?] != 2 or
                    !sample(nodes[(i + n - 1) % n].p, nodes[i].p, nodes[(i + 1) % n].p, job.metres);
                if (keep[i]) {
                    start = i;
                    corners += 1;
                }
            }
            if (corners < 3 or corners + 2 > n) return;
            const forward = mapping.faceBoundAt(job.file, bound).?.forward;
            var prev = start;
            edges: for (start + 1..start + n + 1) |end| {
                if (!keep[end % n]) continue;
                defer prev = end;
                if (end - prev < 3) continue;
                // Check every sample against the full chord. Small local
                // deviations alone cannot distinguish a line from an arc.
                const p = nodes[prev % n].p;
                const q = nodes[end % n].p;
                var last: f64 = 0;
                var short = false;
                for (prev + 1..end) |j| {
                    const v = nodes[j % n].p;
                    const dist = vec.distance(p, v);
                    if (!sample(p, v, q, job.metres) or !(dist > last)) continue :edges;
                    if ((dist - last) * job.metres <= 1e-4) short = true;
                    last = dist;
                }
                if (!short and (vec.distance(p, q) - last) * job.metres > 1e-4) continue;
                const chain = Run{ .loop = loop, .refs = refs, .start = prev, .steps = end - prev, .forward = forward };
                const slot = try self.pending.getOrPut(job.a, @min(chain.at(1), chain.at(chain.steps - 1)));
                if (!slot.found_existing) {
                    slot.value_ptr.* = chain;
                } else if (chain.matches(slot.value_ptr.*)) {
                    try self.paired.append(job.a, .{ slot.value_ptr.*, chain });
                }
            }
        }

        fn write(self: *Runs, job: *Job, faces: []const u64) !void {
            if (self.paired.items.len == 0) return;
            var chords: std.AutoHashMapUnmanaged([2]Key, void) = .empty;
            var interior: std.AutoHashMapUnmanaged(Key, u64) = .empty;
            for (self.paired.items) |pair| {
                const chain = pair[0];
                for (1..chain.steps) |i| {
                    const ref = chain.at(i);
                    const pos = job.file.cartesianPointAt(ref).?.c;
                    const entry = try interior.getOrPut(job.a, key(pos));
                    if (entry.found_existing) return;
                    entry.value_ptr.* = ref;
                }
                const p = job.file.cartesianPointAt(chain.at(0)).?.c;
                const q = job.file.cartesianPointAt(chain.at(chain.steps)).?.c;
                if ((try chords.getOrPut(job.a, edgeKey(p, q))).found_existing) return;
            }
            // Never introduce a third use of an existing edge.
            for (faces) |id| {
                for (job.file.faceBoundRefsAt(id) orelse return) |bound| {
                    const b = mapping.faceBoundAt(job.file, bound) orelse return;
                    const refs = job.file.polyLoopAt(b.loop_id) orelse return;
                    if (refs.len < 3) return;
                    var prev = (job.file.cartesianPointAt(refs[refs.len - 1]) orelse return).c;
                    for (refs) |ref| {
                        const p = (job.file.cartesianPointAt(ref) orelse return).c;
                        if (chords.contains(edgeKey(prev, p))) return;
                        // Distinct IDs can still denote a shared vertex.
                        if (interior.get(key(p))) |sample_id| if (sample_id != ref) return;
                        prev = p;
                    }
                }
            }
            var loops: std.AutoArrayHashMapUnmanaged(u64, []const u64) = .empty;
            var skip: std.AutoHashMapUnmanaged(u64, void) = .empty;
            for (self.paired.items) |pair| {
                for (pair) |chain| try loops.put(job.a, chain.loop, chain.refs);
                for (1..pair[0].steps) |i| try skip.put(job.a, pair[0].at(i), {});
            }
            var edits: strip.Edits = .empty;
            for (loops.keys(), loops.values()) |id, refs| {
                var kept: std.ArrayList(u64) = .empty;
                for (refs) |ref| if (!skip.contains(ref)) {
                    try kept.append(job.a, ref);
                };
                try edits.put(job.a, id, kept.items);
            }
            try strip.simplify(job.file, job.a, job.metres, job.incoming, faces, &edits, &job.removed);
            for (edits.keys(), edits.values()) |id, refs| {
                try job.patches.append(job.a, .{ .id = id, .replacement = try std.fmt.allocPrint(job.a, "#{d}=IFCPOLYLOOP(({s}));", .{ id, try job.list(refs) }) });
            }
            job.samples = skip.count();
        }
    };

    fn run(self: *Job, set: u64, faces: []const u64) !bool {
        // Another user of the set sees all of its faces.
        if (!self.private(set)) return false;
        const Change = struct { face: Face, rings: []const Ring };
        var changes: std.ArrayList(Change) = .empty;
        var runs: Runs = .{};
        for (faces) |id| {
            var face = try Face.read(self, id) orelse continue;
            const rings = try face.regularize() orelse {
                try runs.gather(self, &face);
                continue;
            };
            if (!self.exclusive(&face, rings)) continue;
            try self.changed.put(self.a, id, {});
            try changes.append(self.a, .{ .face = face, .rings = rings });
        }
        // Lobe trimming may create new chords. Do not plan against stale edges.
        if (changes.items.len == 0) try runs.write(self, faces);
        if (changes.items.len == 0 and self.removed.count() == 0) return self.patches.items.len != 0;
        if (changes.items.len != 0) for (faces) |id| {
            if (!self.changed.contains(id)) try self.countWall(id);
        };
        for (changes.items) |*change| if (!try self.writeFace(&change.face, change.rings)) return false;
        var members: std.ArrayList(u64) = .empty;
        var added: std.ArrayList(u64) = .empty;
        var walls = std.Io.Writer.Allocating.init(self.a);
        for (faces) |id| {
            if (self.removed.contains(id)) continue;
            if (changes.items.len == 0 or self.changed.contains(id) or try self.trimWall(id, &added, &walls.writer) orelse return false) try members.append(self.a, id);
        }
        if (members.items.len == faces.len and added.items.len + self.pieces.items.len == 0) return true;
        try members.appendSlice(self.a, self.pieces.items);
        try members.appendSlice(self.a, added.items);
        try self.patches.append(self.a, .{ .id = set, .replacement = try std.fmt.allocPrint(self.a, "#{d}=IFCCONNECTEDFACESET(({s}));{s}{s}", .{ set, try self.list(members.items), self.records.items, walls.written() }) });
        return true;
    }

    fn countWall(self: *Job, id: u64) !void {
        const bounds = self.file.faceBoundRefsAt(id) orelse return;
        if (bounds.len != 1) return;
        const bound = mapping.faceBoundAt(self.file, bounds[0]) orelse return;
        const refs = self.file.polyLoopAt(bound.loop_id) orelse return;
        if (refs.len != 4) return;
        var p: [4]V3 = undefined;
        for (refs, &p) |ref, *out| out.* = (self.file.cartesianPointAt(ref) orelse return).c;
        for (p, 0..) |from, i| (try self.walls.getOrPutValue(self.a, edgeKey(from, p[(i + 1) % 4]), 0)).value_ptr.* += 1;
    }

    /// Nothing else may use a record that changes.
    fn exclusive(self: *const Job, face: *const Face, rings: []const Ring) bool {
        const bounds = self.file.faceBoundRefsAt(face.id).?;
        for (rings) |ring| {
            if (!ring.same and !(self.private(bounds[ring.source]) and self.private(face.loops[ring.source]))) return false;
        }
        return self.private(face.id) and self.file.byId(face.id).?.isType("IFCFACE");
    }

    pub fn list(self: *const Job, ids: []const u64) ![]const u8 {
        var out = std.Io.Writer.Allocating.init(self.a);
        for (ids, 0..) |id, i| try out.writer.print("{s}#{d}", .{ if (i == 0) "" else ",", id });
        return out.written();
    }

    fn writeFace(self: *Job, face: *Face, rings: []const Ring) !bool {
        const bounds = self.file.faceBoundRefsAt(face.id).?;
        const kept = try self.a.alloc(bool, bounds.len);
        @memset(kept, false);
        for (rings) |ring| {
            kept[ring.source] = true;
            if (ring.same) continue;
            const ids = try self.a.alloc(u64, ring.nodes.len);
            var points = std.Io.Writer.Allocating.init(self.a);
            for (ring.nodes, 0..) |n, i| {
                const node = &face.nodes.items[n];
                if (node.id == 0) {
                    node.id = try self.newId();
                    try writePoint(&points.writer, node.id, node.p);
                }
                ids[i] = node.id;
            }
            if (face.reversed[ring.source]) std.mem.reverse(u64, ids[1..]);
            if (ring.extra) {
                const bound = mapping.faceBoundAt(self.file, bounds[ring.source]).?;
                try self.pieces.append(self.a, try self.writeFaceRecords(&points.writer, ids, bound.outer, bound.forward));
                try self.records.appendSlice(self.a, points.written());
                continue;
            }
            const loop = face.loops[ring.source];
            try self.patches.append(self.a, .{ .id = loop, .replacement = try std.fmt.allocPrint(self.a, "#{d}=IFCPOLYLOOP(({s}));{s}", .{ loop, try self.list(ids), points.written() }) });
        }
        if (std.mem.indexOfScalar(bool, kept, false) != null) {
            var left: std.ArrayList(u64) = .empty;
            for (bounds, kept) |bound, keep| if (keep) try left.append(self.a, bound);
            try self.patches.append(self.a, .{ .id = face.id, .replacement = try std.fmt.allocPrint(self.a, "#{d}=IFCFACE(({s}));", .{ face.id, try self.list(left.items) }) });
        }
        const open = try self.openLobes(face);
        for (face.edges.items) |edge| {
            var spans: std.ArrayList(Span) = .empty;
            var whole = false;
            var p = edge.a;
            for (edge.cuts.items[1..]) |cut| {
                const q = cut.node;
                // A crossing inside a lobe is on no remaining bound.
                if (face.nodes.items[q].id == 0) continue;
                defer p = q;
                if (!face.kept.contains(.{ p, q }) and !open[p]) continue;
                if (p == edge.a and q == edge.b) whole = true;
                try spans.append(self.a, .{
                    if (p == edge.a) null else face.nodes.items[p].id,
                    if (q == edge.b) null else face.nodes.items[q].id,
                });
            }
            if (whole) continue;
            const from = face.nodes.items[edge.a].p;
            const to = face.nodes.items[edge.b].p;
            // Two changed faces that meet here would each need the other's cut.
            // Only the two sides of a cancelled slit agree.
            if (try self.spansOf(from, to)) |other| {
                if (other.len != spans.items.len) return false;
                for (other, spans.items) |s, t| if (!std.meta.eql(s, t)) return false;
                continue;
            }
            try self.trims.put(self.a, edgeKey(from, to), .{ .from = key(from), .spans = spans.items });
        }
        return true;
    }

    /// Write a new face with one bound, and return its ID.
    pub fn writeFaceRecords(self: *Job, w: *std.Io.Writer, refs: []const u64, outer: bool, forward: bool) !u64 {
        const loop_id = try self.newId();
        const bound_id = try self.newId();
        const face_id = try self.newId();
        try w.print("\n#{d}=IFCPOLYLOOP(({s}));\n#{d}={s}(#{d},{s});\n#{d}=IFCFACE((#{d}));", .{
            loop_id,  try self.list(refs),
            bound_id, if (outer) "IFCFACEOUTERBOUND" else "IFCFACEBOUND",
            loop_id,  if (forward) ".T." else ".F.",
            face_id,  bound_id,
        });
        return face_id;
    }

    /// For each node, whether it is on a lobe that walls do not enclose.
    fn openLobes(self: *Job, face: *const Face) ![]const bool {
        const parent = try self.a.alloc(u32, face.nodes.items.len);
        for (parent, 0..) |*p, i| p.* = @intCast(i);
        var uses: std.AutoHashMapUnmanaged([2]Key, u32) = .empty;
        for (face.edges.items) |e| {
            (try uses.getOrPutValue(self.a, face.keyOf(e), 0)).value_ptr.* += 1;
            for (e.cuts.items[0 .. e.cuts.items.len - 1], e.cuts.items[1..]) |p, q| {
                if (!face.kept.contains(.{ p.node, q.node })) parent[root(parent, p.node)] = root(parent, q.node);
            }
        }
        const open = try self.a.alloc(bool, parent.len);
        @memset(open, false);
        for (face.edges.items) |e| {
            const k = face.keyOf(e);
            if ((self.walls.get(k) orelse 0) >= uses.get(k).?) continue;
            for (e.cuts.items[0 .. e.cuts.items.len - 1], e.cuts.items[1..]) |p, q| {
                if (!face.kept.contains(.{ p.node, q.node })) open[root(parent, p.node)] = true;
            }
        }
        for (open, 0..) |*o, i| o.* = open[root(parent, @intCast(i))];
        return open;
    }

    fn root(parent: []u32, node: u32) u32 {
        var n = node;
        while (parent[n] != n) : (n = parent[n]) parent[n] = parent[parent[n]];
        return n;
    }

    /// The parts that stay of the edge from `p` to `q`, in that direction.
    fn spansOf(self: *const Job, p: V3, q: V3) !?[]const Span {
        const trim = self.trims.get(edgeKey(p, q)) orelse return null;
        if (std.meta.eql(trim.from, key(p))) return trim.spans;
        const spans = try self.a.alloc(Span, trim.spans.len);
        for (spans, 1..) |*out, i| {
            const span = trim.spans[trim.spans.len - i];
            out.* = .{ span[1], span[0] };
        }
        return spans;
    }

    /// Whether an unchanged face remains, once cut to the faces that it joins.
    /// Null if it meets a changed edge in a way that cannot be cut.
    fn trimWall(self: *Job, id: u64, added: *std.ArrayList(u64), w: *std.Io.Writer) !?bool {
        const file = self.file;
        const bounds = file.faceBoundRefsAt(id) orelse return true;
        var meets = false;
        for (bounds) |bound_id| {
            const bound = mapping.faceBoundAt(file, bound_id) orelse continue;
            const refs = file.polyLoopAt(bound.loop_id) orelse continue;
            if (refs.len == 0) continue;
            var last = file.cartesianPointAt(refs[refs.len - 1]) orelse continue;
            for (refs) |ref| {
                const point = file.cartesianPointAt(ref) orelse break;
                if (self.trims.contains(edgeKey(last.c, point.c))) meets = true;
                last = point;
            }
        }
        if (!meets) return true;
        if (bounds.len != 1 or !file.byId(id).?.isType("IFCFACE")) return null;
        const bound = mapping.faceBoundAt(file, bounds[0]) orelse return null;
        const refs = file.polyLoopAt(bound.loop_id) orelse return null;
        if (refs.len != 4 or !self.private(id) or !self.private(bounds[0]) or !self.private(bound.loop_id)) return null;
        var p: [4]V3 = undefined;
        for (refs, &p) |ref, *out| out.* = (file.cartesianPointAt(ref) orelse return null).c;
        var hit: ?usize = null;
        for (0..4) |i| if (self.trims.contains(edgeKey(p[i], p[(i + 1) % 4]))) {
            if (i >= 2 and hit != null and hit.? + 2 == i) continue;
            if (hit != null) return null;
            hit = i;
        };
        const i = hit orelse return null;
        if (i >= 2) return null;
        const near = try self.spansOf(p[i], p[i + 1]) orelse return null;
        const far = try self.spansOf(p[(i + 3) % 4], p[i + 2]) orelse return null;
        if (near.len != far.len) return null;
        for (near, far) |s, t| if ((s[0] == null) != (t[0] == null) or (s[1] == null) != (t[1] == null)) return null;
        for (near, far, 0..) |s, t, part| {
            const loop = [4]u64{ s[0] orelse refs[i], s[1] orelse refs[i + 1], t[1] orelse refs[i + 2], t[0] orelse refs[(i + 3) % 4] };
            const text = try self.list(&loop);
            if (part == 0) {
                try self.patches.append(self.a, .{ .id = bound.loop_id, .replacement = try std.fmt.allocPrint(self.a, "#{d}=IFCPOLYLOOP(({s}));", .{ bound.loop_id, text }) });
                continue;
            }
            try added.append(self.a, try self.writeFaceRecords(w, &loop, bound.outer, bound.forward));
        }
        return near.len > 0;
    }
};

const Node = struct { p: V3, x: f128, y: f128, id: u64 };
const Cut = struct {
    at: f128,
    node: u32,
    fn before(_: void, a: Cut, b: Cut) bool {
        return a.at < b.at;
    }
};
const Edge = struct { ring: usize, a: u32, b: u32, cuts: std.ArrayList(Cut) = .empty };
/// An extra ring bounds a further piece of the face.
const Ring = struct { source: usize, same: bool, extra: bool = false, nodes: []const u32 };
/// An undivided piece of the boundary, and how often the bounds follow it.
const Atom = struct { a: u32, b: u32, count: i32 };

pub fn writePoint(w: *std.Io.Writer, id: u64, p: V3) !void {
    try w.print("\n#{d}=IFCCARTESIANPOINT((", .{id});
    for (p, 0..) |v, j| {
        if (j > 0) try w.writeByte(',');
        var buffer: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
        const text = try std.fmt.float.render(&buffer, v, .{ .mode = .decimal });
        // A STEP real needs a decimal point.
        try w.print("{s}{s}", .{ text, if (std.mem.indexOfScalar(u8, text, '.') == null) "." else "" });
    }
    try w.writeAll("));");
}

fn orient(a: Node, b: Node, c: Node) f128 {
    return (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
}

/// One planar face, seen along the main axis of its normal. The bounds turn
/// so that the outer one runs counterclockwise and the holes clockwise.
pub const Face = struct {
    id: u64,
    a: A,
    loops: []u64,
    reversed: []bool,
    areas: []f128,
    tolerance: f64,
    width: f64,
    extent: f128,
    outer: usize,
    simple: bool = false,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    /// Pieces that bound the remaining region, which lies on their left.
    kept: std.AutoArrayHashMapUnmanaged([2]u32, void) = .empty,

    pub fn read(job: *const Job, id: u64) !?Face {
        const file = job.file;
        const a = job.a;
        const bounds = file.faceBoundRefsAt(id) orelse return null;
        if (bounds.len == 0 or bounds.len > max_edges) return null;
        // A lone triangle has no non-adjacent edges, hole or removable
        // subdivision run. Keep it in the set for the later wall, chord
        // and incidence checks, but skip the planar arrangement entirely.
        if (bounds.len == 1) {
            const bound = mapping.faceBoundAt(file, bounds[0]) orelse return null;
            const refs = file.polyLoopAt(bound.loop_id) orelse return null;
            if (refs.len <= 3) return null;
        }
        var self = Face{
            .id = id,
            .a = a,
            .loops = try a.alloc(u64, bounds.len),
            .reversed = try a.alloc(bool, bounds.len),
            .areas = try a.alloc(f128, bounds.len),
            .tolerance = tolerance_metres / job.metres,
            .width = max_width_metres / job.metres,
            .extent = 0,
            .outer = 0,
        };
        const rings = try a.alloc([]V3, bounds.len);
        var outers: usize = 0;
        var total: usize = 0;
        for (bounds, self.loops, rings, 0..) |bound_id, *loop, *ring, i| {
            const bound = mapping.faceBoundAt(file, bound_id) orelse return null;
            if (bound.outer) {
                self.outer = i;
                outers += 1;
            }
            loop.* = bound.loop_id;
            const refs = file.polyLoopAt(bound.loop_id) orelse return null;
            total += refs.len;
            if (refs.len < 3 or total > max_edges) return null;
            ring.* = try a.alloc(V3, refs.len);
            for (refs, ring.*) |ref, *p| {
                const point = file.cartesianPointAt(ref) orelse return null;
                if (point.n != 3) return null;
                for (point.c) |v| if (!std.math.isFinite(v)) return null;
                p.* = point.c;
            }
        }
        if (outers > 1 or (outers == 0 and bounds.len > 1)) return null;
        const normal = vec.newellUnitNormal(rings[self.outer]) orelse return null;
        const origin = rings[self.outer][0];
        var drop: usize = 0;
        for (1..3) |i| if (@abs(normal[i]) > @abs(normal[drop])) {
            drop = i;
        };
        const u = (drop + 1) % 3;
        const v = (drop + 2) % 3;
        var index: std.AutoHashMapUnmanaged([2]u64, u32) = .empty;
        for (rings, self.loops, 0..) |ring, loop, r| {
            const refs = file.polyLoopAt(loop).?;
            var area: f128 = 0;
            var first: u32 = 0;
            var last: u32 = 0;
            const start = self.edges.items.len;
            for (ring, refs, 0..) |p, ref, i| {
                if (@abs(vec.dot(normal, vec.sub(p, origin))) > self.tolerance) return null;
                const k = key(p);
                const slot = try index.getOrPut(a, .{ k[u], k[v] });
                if (!slot.found_existing) {
                    slot.value_ptr.* = @intCast(self.nodes.items.len);
                    try self.nodes.append(a, .{ .p = p, .x = p[u], .y = p[v], .id = ref });
                    self.extent = @max(self.extent, @abs(self.nodes.getLast().x), @abs(self.nodes.getLast().y));
                } else if (!std.meta.eql(key(self.nodes.items[slot.value_ptr.*].p), k)) return null;
                const node = slot.value_ptr.*;
                if (i == 0) first = node else try self.addEdge(r, last, node);
                last = node;
            }
            try self.addEdge(r, last, first);
            const edges = self.edges.items[start..];
            for (edges) |e| area += self.cross(e.a, e.b);
            self.reversed[r] = (area > 0) != (r == self.outer);
            self.areas[r] = if (self.reversed[r]) -area else area;
            if (area == 0) return null;
            if (self.reversed[r]) {
                std.mem.reverse(Edge, edges);
                for (edges) |*e| std.mem.swap(u32, &e.a, &e.b);
            }
        }
        return self;
    }

    fn addEdge(self: *Face, ring: usize, a: u32, b: u32) !void {
        if (a != b) try self.edges.append(self.a, .{ .ring = ring, .a = a, .b = b });
    }

    fn keyOf(self: *const Face, e: Edge) [2]Key {
        return edgeKey(self.nodes.items[e.a].p, self.nodes.items[e.b].p);
    }

    /// Twice the signed area under an edge, seen from the first point.
    fn cross(self: *const Face, a: u32, b: u32) f128 {
        return orient(self.nodes.items[0], self.nodes.items[a], self.nodes.items[b]);
    }

    fn length(self: *const Face, a: u32, b: u32) f128 {
        const p = self.nodes.items[a];
        const q = self.nodes.items[b];
        return @sqrt((p.x - q.x) * (p.x - q.x) + (p.y - q.y) * (p.y - q.y));
    }

    const Box = struct {
        edge: u32,
        min: [2]f128,
        max: [2]f128,
        fn before(_: void, a: Box, b: Box) bool {
            return a.min[0] < b.min[0];
        }
    };

    /// Divide all edges where they touch or cross. False without a crossing,
    /// or if one is too close to call.
    pub fn divide(self: *Face) !bool {
        const edges = self.edges.items;
        const boxes = try self.a.alloc(Box, edges.len);
        for (edges, boxes, 0..) |*e, *box, i| {
            const p = self.nodes.items[e.a];
            const q = self.nodes.items[e.b];
            box.* = .{ .edge = @intCast(i), .min = .{ @min(p.x, q.x), @min(p.y, q.y) }, .max = .{ @max(p.x, q.x), @max(p.y, q.y) } };
        }
        std.mem.sort(Box, boxes, {}, Box.before);
        const original = self.nodes.items.len;
        const limit = uncertain * self.extent * self.extent;
        for (boxes, 0..) |one, i| {
            for (boxes[i + 1 ..]) |two| {
                if (two.min[0] > one.max[0]) break;
                if (two.min[1] > one.max[1] or one.min[1] > two.max[1]) continue;
                const e = &edges[one.edge];
                const f = &edges[two.edge];
                const a = self.nodes.items[e.a];
                const b = self.nodes.items[e.b];
                const p = self.nodes.items[f.a];
                const q = self.nodes.items[f.b];
                const s = [4]f128{ orient(a, b, p), orient(a, b, q), orient(p, q, a), orient(p, q, b) };
                for (s) |value| if (value != 0 and @abs(value) < limit) return false;
                if ((s[0] > 0) != (s[1] > 0) and (s[2] > 0) != (s[3] > 0) and s[0] != 0 and s[1] != 0 and s[2] != 0 and s[3] != 0) {
                    const t = s[2] / (s[2] - s[3]);
                    const o = s[0] / (s[0] - s[1]);
                    const node: u32 = @intCast(self.nodes.items.len);
                    var point: V3 = undefined;
                    for (&point, a.p, b.p, p.p, q.p) |*out, a1, b1, p1, q1| {
                        out.* = @floatCast(@as(f128, a1) + (@as(f128, b1) - a1) * t);
                        if (@abs(out.* - @as(f64, @floatCast(@as(f128, p1) + (@as(f128, q1) - p1) * o))) > self.tolerance) return false;
                    }
                    try self.nodes.append(self.a, .{ .p = point, .x = a.x + (b.x - a.x) * t, .y = a.y + (b.y - a.y) * t, .id = 0 });
                    try e.cuts.append(self.a, .{ .at = t, .node = node });
                    try f.cuts.append(self.a, .{ .at = o, .node = node });
                    continue;
                }
                if (s[0] == 0) try self.touch(e, f.a);
                if (s[1] == 0) try self.touch(e, f.b);
                if (s[2] == 0) try self.touch(f, e.a);
                if (s[3] == 0) try self.touch(f, e.b);
            }
        }
        if (self.nodes.items.len == original) {
            for (edges) |e| if (e.cuts.items.len != 0) return false;
            self.simple = true;
            return false;
        }
        for (original..self.nodes.items.len) |i| for (0..i) |j| {
            if (self.length(@intCast(i), @intCast(j)) <= self.tolerance) return false;
        };
        for (edges) |*e| {
            try e.cuts.append(self.a, .{ .at = 0, .node = e.a });
            try e.cuts.append(self.a, .{ .at = 1, .node = e.b });
            std.mem.sort(Cut, e.cuts.items, {}, Cut.before);
            var n: usize = 1;
            for (e.cuts.items[1..]) |cut| {
                if (cut.node == e.cuts.items[n - 1].node) continue;
                e.cuts.items[n] = cut;
                n += 1;
            }
            e.cuts.items.len = n;
        }
        return true;
    }

    /// `node` is on the line of the edge. Cut there if it is inside the edge.
    fn touch(self: *Face, e: *Edge, node: u32) !void {
        if (node == e.a or node == e.b) return;
        const a = self.nodes.items[e.a];
        const b = self.nodes.items[e.b];
        const p = self.nodes.items[node];
        const t = if (@abs(b.x - a.x) > @abs(b.y - a.y)) (p.x - a.x) / (b.x - a.x) else (p.y - a.y) / (b.y - a.y);
        if (t > 0 and t < 1) try e.cuts.append(self.a, .{ .at = t, .node = node });
    }

    /// Winding number beside the middle of an atom: towards +x, or towards +y
    /// if the atom is level.
    fn winding(self: *const Face, atoms: []const Atom, of: usize) ?i32 {
        const nodes = self.nodes.items;
        const a = nodes[atoms[of].a];
        const b = nodes[atoms[of].b];
        const level = a.y == b.y;
        const mx = (a.x + b.x) / 2;
        const my = (a.y + b.y) / 2;
        var sum: i32 = 0;
        for (atoms, 0..) |atom, i| {
            if (i == of) continue;
            const p = nodes[atom.a];
            const q = nodes[atom.b];
            const ends = if (level) [2]f128{ p.x - mx, q.x - mx } else [2]f128{ p.y - my, q.y - my };
            if ((ends[0] > 0) == (ends[1] > 0)) continue;
            const t = ends[0] / (ends[0] - ends[1]);
            const ahead = if (level) p.y + (q.y - p.y) * t - my else p.x + (q.x - p.x) * t - mx;
            if (@abs(ahead) <= uncertain * self.extent) return null;
            if (ahead > 0) sum += if ((ends[1] > ends[0]) != level) atom.count else -atom.count;
        }
        return sum;
    }

    /// The bounds of the region wound once, or null to leave the face alone.
    fn regularize(self: *Face) !?[]const Ring {
        if (!try self.divide()) return null;
        const nodes = self.nodes.items;
        var net: std.AutoArrayHashMapUnmanaged([2]u32, i32) = .empty;
        for (self.edges.items) |e| for (e.cuts.items[0 .. e.cuts.items.len - 1], e.cuts.items[1..]) |p, q| {
            const slot = try net.getOrPut(self.a, .{ @min(p.node, q.node), @max(p.node, q.node) });
            if (!slot.found_existing) slot.value_ptr.* = 0;
            slot.value_ptr.* += if (p.node < q.node) 1 else -1;
        };
        var atoms: std.ArrayList(Atom) = .empty;
        // Edges that run back over themselves cancel here.
        for (net.keys(), net.values()) |pair, count| if (count != 0) try atoms.append(self.a, .{ .a = pair[0], .b = pair[1], .count = count });
        var left_area: f128 = 0;
        var lost_length: f128 = 0;
        for (atoms.items, 0..) |atom, i| {
            const w = self.winding(atoms.items, i) orelse return null;
            const p = nodes[atom.a];
            const q = nodes[atom.b];
            const on_left = if (p.y == q.y) q.x > p.x else q.y < p.y;
            const left = if (on_left) w else w + atom.count;
            const right = left - atom.count;
            // Material counted twice has no single reading.
            if (left > 1 or right > 1) return null;
            if ((left > 0) == (right > 0)) {
                lost_length += self.length(atom.a, atom.b);
                continue;
            }
            const pair: [2]u32 = if (left > 0) .{ atom.a, atom.b } else .{ atom.b, atom.a };
            try self.kept.put(self.a, pair, {});
            left_area += self.cross(pair[0], pair[1]);
        }

        // Every opening has to survive, and only a sliver may go.
        const survives = try self.a.alloc(bool, self.loops.len);
        @memset(survives, false);
        const intact = try self.a.alloc(bool, self.loops.len);
        @memset(intact, true);
        for (self.edges.items) |e| for (e.cuts.items[0 .. e.cuts.items.len - 1], e.cuts.items[1..]) |p, q| {
            if (self.kept.contains(.{ p.node, q.node })) survives[e.ring] = true else intact[e.ring] = false;
            if (p.node != e.a or q.node != e.b) intact[e.ring] = false;
        };
        var lost = left_area;
        var smallest = std.math.inf(f128);
        for (self.areas, survives, intact) |area, alive, same| {
            if (!alive) return null;
            lost -= area;
            if (!same) smallest = @min(smallest, @abs(area));
        }
        // Areas are doubled, so this compares mean widths.
        if (!(lost <= self.width * lost_length and lost <= max_area_part * smallest)) return null;
        return self.trace();
    }

    fn trace(self: *Face) !?[]const Ring {
        const nodes = self.nodes.items;
        var sources: std.AutoHashMapUnmanaged([2]u32, usize) = .empty;
        for (self.edges.items) |e| for (e.cuts.items[0 .. e.cuts.items.len - 1], e.cuts.items[1..]) |p, q| {
            try sources.put(self.a, .{ p.node, q.node }, e.ring);
        };
        const pairs = self.kept.keys();
        const used = try self.a.alloc(bool, pairs.len);
        @memset(used, false);
        const heads = try self.a.alloc(?u32, nodes.len);
        @memset(heads, null);
        const following = try self.a.alloc(?u32, pairs.len);
        for (pairs, following, 0..) |pair, *next, i| {
            next.* = heads[pair[0]];
            heads[pair[0]] = @intCast(i);
        }
        const visited = try self.a.alloc(u32, nodes.len);
        @memset(visited, 0);
        const taken = try self.a.alloc(bool, self.loops.len);
        @memset(taken, false);
        var rings: std.ArrayList(Ring) = .empty;
        var pieces: usize = 0;
        // Start each ring at the first authored point that it keeps.
        for (self.edges.items) |e| {
            const start = free: {
                var at = heads[e.a];
                while (at) |i| : (at = following[i]) if (!used[i]) break :free i;
                continue;
            };
            var ring: std.ArrayList(u32) = .empty;
            var area: f128 = 0;
            var source: ?usize = null;
            var at = start;
            while (true) {
                const from, const to = pairs[at];
                used[at] = true;
                // A bound that touches itself is not simple.
                if (visited[from] == rings.items.len + 1) return null;
                visited[from] = @intCast(rings.items.len + 1);
                try ring.append(self.a, from);
                area += self.cross(from, to);
                const owner = sources.get(.{ from, to }) orelse return null;
                if (source == null or owner == self.outer) source = owner;
                if (to == pairs[start][0]) break;
                // Turn right where bounds touch, which keeps them apart.
                var best: ?u32 = null;
                var least = std.math.inf(f64);
                var option = heads[to];
                while (option) |i| : (option = following[i]) {
                    if (used[i]) continue;
                    const p = nodes[from];
                    const q = nodes[to];
                    const r = nodes[pairs[i][1]];
                    const dot = (q.x - p.x) * (r.x - q.x) + (q.y - p.y) * (r.y - q.y);
                    const angle = std.math.atan2(@as(f64, @floatCast(orient(p, q, r))), @as(f64, @floatCast(dot)));
                    if (best == null or angle < least) {
                        best = i;
                        least = angle;
                    }
                }
                at = best orelse return null;
            }
            const owner = source.?;
            const extra = taken[owner];
            if (ring.items.len < 3 or (extra and owner != self.outer) or (area > 0) != (owner == self.outer)) return null;
            taken[owner] = true;
            if (owner == self.outer) pieces += 1;
            try rings.append(self.a, .{ .source = owner, .same = !extra and self.unchanged(owner, ring.items), .extra = extra, .nodes = ring.items });
        }
        if (!taken[self.outer]) return null;
        // Do not guess which piece a remaining hole belongs to.
        if (pieces > 1 and rings.items.len != pieces) return null;
        for (used) |u| if (!u) return null;
        return rings.items;
    }

    /// Rings start at the first authored point that they keep, so an unchanged
    /// ring follows the edges of its bound one by one.
    fn unchanged(self: *const Face, ring: usize, nodes: []const u32) bool {
        var n: usize = 0;
        for (self.edges.items) |e| {
            if (e.ring != ring) continue;
            if (n == nodes.len or nodes[n] != e.a) return false;
            n += 1;
        }
        return n == nodes.len;
    }
};

test {
    _ = @import("repair_surface_pinch.zig");
}

const testing = std.testing;
const P2 = [2]f64;

const Prism = struct {
    /// The outer bound, then the holes.
    rings: []const []const P2,
    /// The top may differ from the bottom. Same points, other places.
    top: ?[]const []const P2 = null,
    walls: bool = true,
    /// The edge that has no wall.
    gap: ?usize = null,
    set: []const u8 = "IFCCONNECTEDFACESET",
    model: []const u8 = "IFCFACEBASEDSURFACEMODEL((#3))",
    extra: []const u8 = "",
};

/// Two horizontal faces and a wall on every edge. Points start at #100 and
/// #200, loops at #300 and #400, and the walls at #500.
fn prism(a: A, shape: Prism) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(a);
    const w = &out.writer;
    try w.print("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n#2=IFCUNITASSIGNMENT((#1));\n#6=IFCPROJECT('p',$,$,$,$,$,$,$,#2);\n#4={s};\n{s}\n#3={s}((#10,#11", .{ shape.model, shape.extra, shape.set });
    var total: usize = 0;
    for (shape.rings) |ring| total += ring.len;
    if (shape.walls) for (0..total) |i| if (i != shape.gap) try w.print(",#{d}", .{502 + 3 * i});
    try w.writeAll("));\n");
    for ([_][]const []const P2{ shape.rings, shape.top orelse shape.rings }, 0..) |rings, side| {
        var n: usize = 0;
        for (rings, 0..) |ring, r| {
            for (ring, n..) |p, i| try w.print("#{d}=IFCCARTESIANPOINT(({d:.6},{d:.6},{d}.));\n", .{ 100 * (side + 1) + i, p[0], p[1], side });
            try w.print("#{d}=IFCPOLYLOOP((", .{100 * (side + 3) + r});
            for (0..ring.len) |i| try w.print("{s}#{d}", .{ if (i == 0) "" else ",", 100 * (side + 1) + n + if (side == 1) i else ring.len - 1 - i });
            try w.print("));\n#{d}={s}(#{d},.T.);\n", .{ 100 * (side + 3) + 50 + r, if (r == 0) "IFCFACEOUTERBOUND" else "IFCFACEBOUND", 100 * (side + 3) + r });
            n += ring.len;
        }
        try w.print("#{d}=IFCFACE((", .{10 + side});
        for (0..rings.len) |r| try w.print("{s}#{d}", .{ if (r == 0) "" else ",", 100 * (side + 3) + 50 + r });
        try w.writeAll("));\n");
    }
    if (shape.walls) {
        var n: usize = 0;
        for (shape.rings) |ring| {
            for (0..ring.len) |i| {
                const j = n + (i + 1) % ring.len;
                const k = n + i;
                try w.print("#{d}=IFCPOLYLOOP((#{d},#{d},#{d},#{d}));\n#{d}=IFCFACEOUTERBOUND(#{d},.T.);\n#{d}=IFCFACE((#{d}));\n", .{ 500 + 3 * k, 100 + k, 100 + j, 200 + j, 200 + k, 501 + 3 * k, 500 + 3 * k, 502 + 3 * k, 501 + 3 * k });
            }
            n += ring.len;
        }
    }
    try w.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");
    return out.written();
}

const Outcome = struct {
    patches: usize,
    faces: usize = 0,
    /// Directed edges without exactly one opposite.
    loose: usize = 0,
    /// Their length.
    open: f64 = 0,
    volume: f64 = 0,
    bounds: [2]usize = .{ 0, 0 },
};

fn repair(a: A, source: []const u8) !Outcome {
    var file = try parser.parseBytes(testing.allocator, source, "surface");
    defer file.deinit();
    var patches: std.ArrayList(Patch) = .empty;
    var next: u64 = 1000;
    _ = try collect(&file, a, &patches, &next, try @import("repair_patch.zig").references(&file, a, null));
    if (patches.items.len == 0) {
        try testing.expectEqual(1000, next);
        return .{ .patches = 0 };
    }
    var out = std.Io.Writer.Allocating.init(a);
    const data = std.mem.indexOf(u8, source, "DATA;\n").? + 6;
    try out.writer.writeAll(source[0..data]);
    var used: usize = 0;
    var lines = std.mem.splitScalar(u8, source[data..], '\n');
    while (lines.next()) |line| {
        const text = for (patches.items) |patch| {
            var buffer: [32]u8 = undefined;
            if (std.mem.startsWith(u8, line, try std.fmt.bufPrint(&buffer, "#{d}=", .{patch.id}))) break patch.replacement;
        } else line;
        if (text.ptr != line.ptr) used += 1;
        try out.writer.print("{s}\n", .{text});
    }
    // One patch for each record, and every new ID is below the next one.
    try testing.expectEqual(patches.items.len, used);
    var fixed = try parser.parseBytes(testing.allocator, out.written(), "repaired");
    defer fixed.deinit();
    for (fixed.ids.items) |id| try testing.expect(id < next);
    var again: std.ArrayList(Patch) = .empty;
    _ = try collect(&fixed, a, &again, &next, try @import("repair_patch.zig").references(&fixed, a, null));
    try testing.expectEqual(0, again.items.len);

    var result = Outcome{ .patches = patches.items.len };
    var edges: std.AutoHashMapUnmanaged([2]Key, i32) = .empty;
    var count: std.AutoHashMapUnmanaged([2]Key, usize) = .empty;
    const members = fixed.byId(3).?.listAt(0).?;
    result.faces = members.len;
    for (members) |member| {
        const bounds = fixed.faceBoundRefsAt(member.value.asRef().?).?;
        if (member.value.asRef().? == 10) result.bounds[0] = bounds.len;
        if (member.value.asRef().? == 11) result.bounds[1] = bounds.len;
        for (bounds) |bound| {
            const refs = fixed.polyLoopAt(mapping.faceBoundAt(&fixed, bound).?.loop_id).?;
            const o = fixed.cartesianPointAt(refs[0]).?.c;
            var last = fixed.cartesianPointAt(refs[refs.len - 1]).?.c;
            for (refs) |ref| {
                const p = fixed.cartesianPointAt(ref).?.c;
                result.volume += vec.dot(o, vec.cross(last, p)) / 6;
                const k = edgeKey(last, p);
                const slot = try edges.getOrPutValue(a, k, 0);
                slot.value_ptr.* += if (std.meta.eql(k[0], key(last))) 1 else -1;
                (try count.getOrPutValue(a, k, 0)).value_ptr.* += 1;
                last = p;
            }
        }
    }
    var it = edges.iterator();
    while (it.next()) |edge| if (edge.value_ptr.* != 0 or count.get(edge.key_ptr.*).? != 2) {
        result.loose += 1;
        const p: V3 = @bitCast(edge.key_ptr[0]);
        const q: V3 = @bitCast(edge.key_ptr[1]);
        result.open += @sqrt(vec.dot(vec.sub(p, q), vec.sub(p, q)));
    };
    return result;
}

fn expectUntouched(shape: Prism) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(0, (try repair(arena.allocator(), try prism(arena.allocator(), shape))).patches);
}

// The right side overshoots the top by half a millimetre, and the top starts
// 0.1 beyond it: a reversed lobe of 0.1 x 0.0005 / 2 outside a 4 x 3 rectangle.
const lobe = [_]P2{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 3.0005 }, .{ 4.1, 3 }, .{ 0, 3 } };
const square = [_]P2{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 3 }, .{ 0, 3 } };
const corner = [_]P2{ .{ 3.5, 1 }, .{ 3, 1.5 }, .{ 3.5, 2 }, .{ 4.0005, 1.5 } };
const opening = [_]P2{ .{ 1, 1 }, .{ 1, 2 }, .{ 2, 2 }, .{ 2, 1 } };

test "repair-surface trims a reversed lobe and the walls that stand on it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try repair(a, try prism(a, .{ .rings = &.{ &lobe, &opening } }));
    try testing.expectEqual(0, result.loose);
    try testing.expectEqual([2]usize{ 2, 2 }, result.bounds);
    // Two loops, two cut walls, and the set without the wall inside the lobe.
    try testing.expectEqual(5, result.patches);
    try testing.expectEqual(2 + 9 - 1, result.faces);
    try testing.expectApproxEqAbs(4 * 3 - 1, result.volume, 1e-9);
}

test "repair-surface skips a lone triangle but still repairs its crossing hole" {
    const triangle = [_]P2{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 4 } };
    try expectUntouched(.{ .rings = &.{&triangle} });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try repair(a, try prism(a, .{ .rings = &.{ &triangle, &corner } }));
    try testing.expectEqual(0, result.loose);
    try testing.expectEqual([2]usize{ 1, 1 }, result.bounds);
    try testing.expectEqual(2 + 7 + 1, result.faces);
    const outside = 0.0005 * 0.0005 * (0.5 / 0.5005);
    try testing.expectApproxEqAbs(8 - (1.0005 / 2.0 - outside), result.volume, 1e-6);
}

test "repair-surface turns a hole through the outer bound into a notch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try repair(a, try prism(a, .{ .rings = &.{ &square, &opening, &corner } }));
    try testing.expectEqual(0, result.loose);
    // The other opening stays, and the cut side becomes two walls.
    try testing.expectEqual([2]usize{ 2, 2 }, result.bounds);
    try testing.expectEqual(2 + 12 + 1, result.faces);
    const outside = 0.0005 * 0.0005 * (0.5 / 0.5005);
    try testing.expectApproxEqAbs(12 - 1 - (1.0005 * 1 / 2.0 - outside), result.volume, 1e-6);
}

// A hole as wide as the face, and half a millimetre wider at its corners.
const across = [_]P2{ .{ -0.0005, 1 }, .{ 2, 1.1 }, .{ 4.0005, 1 }, .{ 4.0005, 2 }, .{ 2, 1.9 }, .{ -0.0005, 2 } };

test "repair-surface writes each piece that a hole leaves as a face" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var clockwise = across;
    std.mem.reverse(P2, &clockwise);
    const result = try repair(a, try prism(a, .{ .rings = &.{ &square, &clockwise }, .walls = false }));
    try testing.expectEqual([2]usize{ 1, 1 }, result.bounds);
    try testing.expectEqual(4, result.faces);
    // Two pieces of five edges on each side.
    try testing.expectEqual(4 * 5, result.loose);
    // A remaining hole could belong to either piece.
    const small = [_]P2{ .{ 1, 2.4 }, .{ 1, 2.6 }, .{ 2, 2.6 }, .{ 2, 2.4 } };
    try expectUntouched(.{ .rings = &.{ &square, &clockwise, &small }, .walls = false });
    // Something else uses the set, which would gain the pieces.
    try expectUntouched(.{ .rings = &.{ &square, &clockwise }, .walls = false, .extra = "#99=IFCFOO(#3);" });
}

test "repair-surface keeps all parts of walls that do not enclose a lobe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // No wall on the top side, whose end is the tip of the lobe. It was open
    // above, below and at both ends, and is now open along the lobe instead.
    const tip = try repair(a, try prism(a, .{ .rings = &.{&lobe}, .gap = 3 }));
    try testing.expectEqual(2 + 4 + 1, tip.faces);
    try testing.expectEqual(2 * 3 + 2, tip.loose);
    try testing.expectApproxEqAbs(2 * 4.1 + 2, tip.open, 2 * 0.0006);
    // No wall on the side that the corner of a hole passes through. The walls
    // of the hole are divided, and still meet at that corner.
    const through = try repair(a, try prism(a, .{ .rings = &.{ &square, &corner }, .gap = 1 }));
    try testing.expectEqual(2 + 7 + 2, through.faces);
    try testing.expectEqual(2 * 4 + 2, through.loose);
    try testing.expectApproxEqAbs(2 * 3 + 2, through.open, 2 * 0.0015);
}

test "repair-surface repairs faces without walls, and ends that differ a little" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(2, (try repair(a, try prism(a, .{ .rings = &.{&lobe}, .walls = false }))).patches);
    var other = lobe;
    other[2][1] = 3.0004;
    try testing.expectEqual(0, (try repair(a, try prism(a, .{ .rings = &.{&lobe}, .top = &.{&other} }))).loose);
}

test "repair-surface cancels a slit of a face with a crossing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const slit = lobe ++ [_]P2{ .{ 0, 2 }, .{ 1, 2 }, .{ 0, 2 } };
    const result = try repair(a, try prism(a, .{ .rings = &.{&slit}, .walls = false }));
    try testing.expectEqual(2, result.patches);
    // Two bounds of five edges: the slit is gone.
    try testing.expectEqual(10, result.loose);
}

test "repair-surface leaves valid bounds alone" {
    try expectUntouched(.{ .rings = &.{ &square, &opening } });
    // A hole that touches the outer bound, in a point and along an edge.
    try expectUntouched(.{ .rings = &.{ &square, &.{ .{ 3.5, 1 }, .{ 4, 1.5 }, .{ 3.5, 2 }, .{ 3, 1.5 } } } });
    try expectUntouched(.{ .rings = &.{ &square, &.{ .{ 3, 1 }, .{ 3, 2 }, .{ 4, 2 }, .{ 4, 1 } } } });
    // A slit alone is no crossing.
    try expectUntouched(.{ .rings = &.{&(square ++ [_]P2{ .{ 0, 2 }, .{ 1, 2 }, .{ 0, 2 } })} });
}

test "repair-surface leaves what is more than a sliver, or has two readings" {
    // A bow tie, and a lobe of 40 mm.
    try expectUntouched(.{ .rings = &.{&.{ .{ 0, 0 }, .{ 4, 3 }, .{ 4, 0 }, .{ 0, 2 } }} });
    var wide = lobe;
    wide[2][1] = 3.04;
    try expectUntouched(.{ .rings = &.{&wide} });
    // Half of a hole is outside.
    try expectUntouched(.{ .rings = &.{ &square, &.{ .{ 3.5, 1 }, .{ 3.5, 2 }, .{ 4.5, 2 }, .{ 4.5, 1 } } } });
    // Other openings would vanish: one outside the face, one inside another.
    try expectUntouched(.{ .rings = &.{ &lobe, &.{ .{ 6, 1 }, .{ 6, 2 }, .{ 7, 2 }, .{ 7, 1 } } } });
    try expectUntouched(.{ .rings = &.{ &lobe, &opening, &.{ .{ 1.2, 1.2 }, .{ 1.2, 1.8 }, .{ 1.8, 1.8 }, .{ 1.8, 1.2 } } } });
}

test "repair-surface leaves other models, shared records and walls it cannot cut" {
    try expectUntouched(.{ .rings = &.{&lobe}, .set = "IFCCLOSEDSHELL", .model = "IFCFACETEDBREP(#3)" });
    try expectUntouched(.{ .rings = &.{&lobe}, .set = "IFCOPENSHELL", .model = "IFCSHELLBASEDSURFACEMODEL((#3))" });
    // Only one of the two ends has the lobe.
    var straight = lobe;
    straight[2][1] = 3;
    try expectUntouched(.{ .rings = &.{&lobe}, .top = &.{&straight} });
    for ([_][]const u8{ "#5=IFCSTYLEDITEM(#10,(),$);", "#5=IFCFOO(#350);", "#5=IFCFOO(#300);", "#5=IFCFOO(#3);" }) |extra|
        try expectUntouched(.{ .rings = &.{&lobe}, .extra = extra });
}
