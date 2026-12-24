//! Exceptional straight-profile source binding. No tessellation or buffer writes.
//! The caller owns selected-path precision, output-frame provenance and units.
const std = @import("std");
const frame = @import("source_frame.zig");
const rounding = @import("render_rounding.zig");
const face_check = @import("source_face_check.zig");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const Mesh = @import("mesh.zig").Mesh;
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const lazy = @import("../parser/lazy_value.zig");
const Argument = @import("../parser/entity_instance.zig").Argument;
const quality_mod = @import("curve_quality.zig");
const Point = [3]f64;
const I = rounding.Interval;
pub const stack_points = 256;
pub const max_points = 4096;
const max_rings = 17;
const stack_triangles = 4 * stack_points + 4 * (max_rings - 1) - 4;
const stack_cap_triangles = stack_points + 2 * (max_rings - 1) - 2;
pub const max_triangles = 4 * max_points + 4 * (max_rings - 1) - 4;

pub const Witness = struct {
    /// Original ordered rings; endpoints use interleaved base/top indices.
    ring_lens: []usize,
    source: []Point,
    boxes: [][3]I,
    source_error: Point,
    sweep: Point,
    axis: usize,

    pub fn deinit(self: *Witness, a: std.mem.Allocator) void {
        a.free(self.ring_lens);
        a.free(self.source);
        a.free(self.boxes);
        self.* = undefined;
    }
};

/// Computational product domain; no raw token/source-identity authority.
/// `axis` is the sweep's dominant component. A witness always sweeps along it.
pub const Sweep = struct {
    n: usize,
    ring_lens: []const usize,
    source: []const Point,
    boxes: []const [3]I,
    source_error: Point,
    sweep: Point,
    axis: usize,
};

fn domainOf(w: *const Witness) Sweep {
    return .{ .n = w.source.len / 2, .ring_lens = w.ring_lens, .source = w.source, .boxes = w.boxes, .source_error = w.source_error, .sweep = w.sweep, .axis = w.axis };
}

/// Eligibility only: capture still binds every original row and closure.
pub fn straightClosedProfile(file: *const IfcFile, solid: Entity) bool {
    const profile = file.refAt(solid, 0) orelse return false;
    return profile.isType("IFCARBITRARYCLOSEDPROFILEDEF") and straightRings(file, solid) != null;
}

/// Whether a witness can represent this extrusion: only authored points can be
/// bound to their source, and only along a model axis. This says nothing about
/// validity, which `mapping.voidedExtrusionDefect` judges.
pub fn straightSweep(file: *const IfcFile, solid: Entity) bool {
    const rings = straightRings(file, solid) orelse return false;
    for (rings.curves[0..rings.count]) |curve| if (!ringCloses(file, curve)) return false;
    return itemFrame(file, solid) != null and normalSweep(file, solid) != null;
}

fn ringCloses(file: *const IfcFile, curve: Entity) bool {
    const n = curveCount(file, curve) orelse return false;
    const first = rawPoint(file, curve, 0, null) orelse return false;
    const last = rawPoint(file, curve, n - 1, null) orelse return false;
    return frame.sameScalar(first[0], last[0]) and frame.sameScalar(first[1], last[1]);
}

fn itemFrame(file: *const IfcFile, solid: Entity) ?frame.Frame {
    const position = solid.valueAt(1) orelse return null;
    if (position == .omitted) return frame.Frame.identity();
    return frame.placement(file, file.byId(position.asRef() orelse return null) orelse return null);
}

/// Raw profile coordinates are XY; authentic products require a normal sweep.
fn normalSweep(file: *const IfcFile, solid: Entity) ?frame.Sweep {
    const sweep = frame.sweep(file, solid) orelse return null;
    return if (sweep.nominal[0] == 0 and sweep.nominal[1] == 0) sweep else null;
}

/// Same mapper/storage for early and final source recapture. Empty inner loops
/// denote a separately validated closed profile, never a malformed void list.
pub fn mapForCapture(a: std.mem.Allocator, file: *const IfcFile, solid: Entity, issues: ?*@import("diagnostics.zig").Issues, quality: ?quality_mod.Resolved) mapping.Error!?mapping.ExtrudedWithVoids {
    if (!straightClosedProfile(file, solid)) return mapping.mapExtrudedWithVoidsWithQuality(file, a, solid, issues, quality);
    const node = (try mapping.mapExtrudedAreaSolidWithQuality(file, a, solid, issues, quality)) orelse return null;
    if (node != .extrude) return null;
    return .{ .outer_loop = node.extrude.base_loop, .inner_loops = &.{}, .dir = node.extrude.dir, .depth = node.extrude.depth };
}

/// Original sequence only; neither generator authorizes publication.
pub fn referenceMesh(a: std.mem.Allocator, scratch: std.mem.Allocator, mapped: *const mapping.ExtrudedWithVoids) !Mesh {
    const pure = @import("pure_mesh.zig");
    if (mapped.inner_loops.len == 0) return pure.tessellateExtrude(a, scratch, mapped.outer_loop, mapped.dir, mapped.depth);
    return pure.tessellateExtrudeWithHolesUnvalidatedReference(a, scratch, mapped.outer_loop, mapped.inner_loops, mapped.dir, mapped.depth, null);
}

fn coordinate(value: lazy.Value) ?f64 {
    const x: f64 = switch (value.kind) {
        .real => value.real,
        .integer => @floatFromInt(value.integer),
        else => return null,
    };
    return if (std.math.isFinite(x)) x else null;
}
fn curveCount(file: *const IfcFile, curve: Entity) ?usize {
    if (curve.isType("IFCINDEXEDPOLYCURVE")) {
        if ((curve.valueAt(1) orelse return null) != .omitted) return null;
        const pool = file.refAt(curve, 0) orelse return null;
        if (!pool.isType("IFCCARTESIANPOINTLIST2D")) return null;
        const points = frame.rawAttribute(file, pool, 0) orelse return null;
        if (points.kind != .list) return null;
        const n = points.childCount();
        return if (n >= 4 and n <= max_points + 1) n else null;
    }
    if (!curve.isType("IFCPOLYLINE")) return null;
    const points = curve.listAt(0) orelse return null;
    return if (points.len >= 4 and points.len <= max_points + 1) points.len else null;
}
fn rawPoint(file: *const IfcFile, curve: Entity, index: usize, row: ?lazy.Value) ?[2]lazy.Value {
    var values: lazy.Value = undefined;
    if (curve.isType("IFCINDEXEDPOLYCURVE")) {
        const pool = file.refAt(curve, 0) orelse return null;
        values = row orelse indexed: {
            const points = frame.rawAttribute(file, pool, 0) orelse return null;
            break :indexed points.child(@intCast(index)) orelse return null;
        };
    } else {
        const refs = curve.listAt(0) orelse return null;
        const id = refs[index].value.asRef() orelse return null;
        const point = file.byId(id) orelse return null;
        if (!point.isType("IFCCARTESIANPOINT")) return null;
        values = frame.rawAttribute(file, point, 0) orelse return null;
    }
    if (values.kind != .list or values.childCount() != 2) return null;
    const x = values.child(0) orelse return null;
    const y = values.child(1) orelse return null;
    _ = coordinate(x) orelse return null;
    _ = coordinate(y) orelse return null;
    return .{ x, y };
}

const Rings = struct { curves: [max_rings]Entity, lens: [max_rings]usize, count: usize, points: usize };

/// The authored boundary curves, outer first, when every one is a straight
/// ring this source binding can read point by point.
fn straightRings(file: *const IfcFile, solid: Entity) ?Rings {
    if (!solid.isType("IFCEXTRUDEDAREASOLID")) return null;
    const profile = file.refAt(solid, 0) orelse return null;
    const closed = profile.isType("IFCARBITRARYCLOSEDPROFILEDEF");
    if (!closed and !profile.isType("IFCARBITRARYPROFILEDEFWITHVOIDS")) return null;
    if (!std.ascii.eqlIgnoreCase(profile.enumAt(0) orelse return null, ".AREA.")) return null;
    const holes: []const Argument = if (closed) &.{} else profile.listAt(3) orelse return null;
    if ((!closed and holes.len == 0) or holes.len >= max_rings) return null;
    var rings: Rings = .{ .curves = undefined, .lens = undefined, .count = holes.len + 1, .points = 0 };
    rings.curves[0] = file.refAt(profile, 2) orelse return null;
    for (holes, 1..) |arg, i| rings.curves[i] = file.byId(arg.value.asRef() orelse return null) orelse return null;
    for (rings.curves[0..rings.count], rings.lens[0..rings.count]) |curve, *len| {
        len.* = (curveCount(file, curve) orelse return null) - 1;
        if (len.* > max_points - rings.points) return null;
        rings.points += len.*;
    }
    return rings;
}

/// outer is the certified frame before the solid's own placement. mapped must
/// be the original mapper result, including every raw ring in original order.
/// All final source points and later possible output points use the same units.
pub fn captureVoided(a: std.mem.Allocator, file: *const IfcFile, solid: Entity, outer: frame.Frame, mapped: *const mapping.ExtrudedWithVoids) error{OutOfMemory}!?Witness {
    const rings = straightRings(file, solid) orelse return null;
    const nr = rings.count;
    const curves = rings.curves;
    const lens = rings.lens;
    const n = rings.points;
    if (mapped.inner_loops.len != nr - 1) return null;
    const item = itemFrame(file, solid) orelse return null;
    const full = frame.Frame.compose(outer, item) orelse return null;
    const sweep = normalSweep(file, solid) orelse return null;
    const expected_model_sweep = item.nominal.transformVec(sweep.nominal);
    const actual_model_sweep = vec.scale(vec.normalize(mapped.dir) orelse return null, mapped.depth);
    if (!std.mem.eql(f64, &expected_model_sweep, &actual_model_sweep)) return null;
    const world_sweep = full.nominal.transformVec(sweep.nominal);
    const sweep_box = full.vector(sweep.possible) orelse return null;
    var active: ?usize = null;
    for (world_sweep, 0..) |x, axis| {
        if (!std.math.isFinite(x)) return null;
        if (x == 0) continue;
        if (active != null) return null;
        active = axis;
    }
    const axis = active orelse return null;
    if (!(sweep_box[axis].low > 0 or sweep_box[axis].high < 0)) return null;

    const endpoints = try a.alloc(Point, n * 2);
    errdefer a.free(endpoints);
    const boxes = try a.alloc([3]I, n * 2);
    errdefer a.free(boxes);
    const lengths = try a.dupe(usize, lens[0..nr]);
    var witness = Witness{ .ring_lens = lengths, .source = endpoints, .boxes = boxes, .source_error = .{ 0, 0, 0 }, .sweep = world_sweep, .axis = axis };
    var committed = false;
    defer if (!committed) witness.deinit(a);
    var offset: usize = 0;
    for (curves[0..nr], 0..) |curve, ri| {
        if (!ringCloses(file, curve)) return null;
        const ring = if (ri == 0) mapped.outer_loop else mapped.inner_loops[ri - 1];
        if (ring.len != lens[ri]) return null;
        // Keep the original first/closing checks above. Only the following
        // indexed rows stream forward; no source identity or parser is replaced.
        const points = if (curve.isType("IFCINDEXEDPOLYCURVE")) indexed: {
            const pool = file.refAt(curve, 0) orelse return null;
            const value = frame.rawAttribute(file, pool, 0) orelse return null;
            if (value.kind != .list) return null;
            break :indexed @as(?lazy.Value, value);
        } else null;
        var rows = lazy.ElementIterator.init(if (points) |value| value.inner else "");
        for (ring, 0..) |mapped_point, i| {
            const row = if (points != null) lazy.scan(rows.next() orelse return null) orelse return null else null;
            const raw = rawPoint(file, curve, i, row) orelse return null;
            const p = Point{ coordinate(raw[0]).?, coordinate(raw[1]).?, 0 };
            const expected = item.nominal.transformPoint(p);
            if (!std.mem.eql(f64, &expected, &mapped_point)) return null;
            const id = offset + i;
            endpoints[2 * id] = full.nominal.transformPoint(p);
            endpoints[2 * id + 1] = vec.add(endpoints[2 * id], world_sweep);
            boxes[2 * id] = full.pointBox(.{ frame.parsed(p[0]) orelse return null, frame.parsed(p[1]) orelse return null, frame.exact(0) }) orelse return null;
            for (0..3) |component| boxes[2 * id + 1][component] = frame.add(boxes[2 * id][component], sweep_box[component]);
            for (0..2) |cap| for (0..3) |component| {
                const displacement = rounding.subtract(boxes[2 * id + cap][component], frame.exact(endpoints[2 * id + cap][component]));
                if (!frame.finite(displacement)) return null;
                const e = @max(@abs(displacement.low), @abs(displacement.high));
                witness.source_error[component] = @max(witness.source_error[component], std.math.nextAfter(f64, e, std.math.inf(f64)));
            };
        }
        offset += ring.len;
    }
    committed = true;
    return witness;
}

fn verifyFaceData(comptime metric: bool, comptime role: enum { full, side, paired_cap }, a: std.mem.Allocator, witness: *const Sweep, indices: []const u32, vertex_offset: u32, possible: []const [3]I, globals: []const u32, outer_len: usize, hole_lens: []const usize, selected: []const u16) error{ OutOfMemory, MeshTooLarge }!bool {
    if (role == .side) {
        // Specialized fast path for the 4-vertex, 2-triangle extruded side quad:
        // avoids the 20 KiB stack frame, 2 KiB local-index memset, and generic
        // polygon domain validator on every swept wall/slab side face.
        if (globals.len != 4 or outer_len != 4 or selected.len != 2) return false;
        var source: [4]Point = undefined;
        var output: [4][3]I = undefined;
        for (0..4) |i| {
            const id = globals[i];
            source[i] = witness.source[id];
            output[i] = possible[id];
        }
        var triangles: [2][3]u32 = undefined;
        for (selected, 0..) |ti, slot| {
            const raw = indices[3 * @as(usize, ti) ..][0..3];
            inline for (0..3) |c| {
                const gid = raw[c] - vertex_offset;
                triangles[slot][c] = if (gid == globals[0]) 0 else if (gid == globals[1]) 1 else if (gid == globals[2]) 2 else if (gid == globals[3]) 3 else return false;
            }
        }
        const normal = vec.newellNormal(&source);
        var norm2 = frame.exact(0);
        for (normal) |component| norm2 = frame.add(norm2, rounding.multiply(frame.exact(component), frame.exact(component)));
        if (!frame.finite(norm2) or norm2.low <= 0) return false;
        var drop: usize = 0;
        if (@abs(normal[1]) > @abs(normal[0])) drop = 1;
        if (@abs(normal[2]) > @abs(normal[drop])) drop = 2;
        if (!std.math.isFinite(normal[drop]) or normal[drop] == 0) return false;
        const ax0 = (drop + 1) % 3;
        const ax1 = (drop + 2) % 3;
        const want_pos = normal[drop] > 0;
        const e0 = witness.source_error[ax0];
        const e1 = witness.source_error[ax1];
        var src_proj: [4][2]I = undefined;
        var src_ordered = true;
        if (!metric or (e0 == 0 and e1 == 0)) {
            for (0..4) |i| {
                src_proj[i] = .{ frame.exact(source[i][ax0]), frame.exact(source[i][ax1]) };
            }
        } else {
            for (0..4) |i| {
                const p0 = if (e0 == 0) frame.exact(source[i][ax0]) else frame.add(frame.exact(source[i][ax0]), .{ .low = -e0, .high = e0 });
                const p1 = if (e1 == 0) frame.exact(source[i][ax1]) else frame.add(frame.exact(source[i][ax1]), .{ .low = -e1, .high = e1 });
                if (!frame.finite(p0) or !frame.finite(p1)) src_ordered = false;
                src_proj[i] = .{ p0, p1 };
            }
            if (!src_ordered) return false;
            // Verify all four cyclic corner turns under source uncertainty;
            // uniform strict sign proves turn, opposite-edge separation, and ring winding.
            inline for (0..4) |c| {
                const corner: [3][2]I = .{ src_proj[c], src_proj[(c + 1) % 4], src_proj[(c + 2) % 4] };
                switch (rounding.projectedAreaSignFiniteOrdered(corner)) {
                    .positive => if (!want_pos) return false,
                    .negative => if (want_pos) return false,
                    .uncertain => {
                        const turn = rounding.projectedArea(corner) orelse return false;
                        if (if (want_pos) turn.low <= 0 else turn.high >= 0) return false;
                    },
                }
            }
        }
        for (triangles) |tri| {
            const projected: [3][2]I = .{ src_proj[tri[0]], src_proj[tri[1]], src_proj[tri[2]] };
            const src_sign = if (src_ordered) rounding.projectedAreaSignFiniteOrdered(projected) else .uncertain;
            switch (src_sign) {
                .positive => if (!want_pos) return false,
                .negative => if (want_pos) return false,
                .uncertain => {
                    const orientation = rounding.projectedArea(projected) orelse return false;
                    if (if (want_pos) orientation.low <= 0 else orientation.high >= 0) return false;
                },
            }
            const act_proj: [3][2]I = .{
                .{ output[tri[0]][ax0], output[tri[0]][ax1] },
                .{ output[tri[1]][ax0], output[tri[1]][ax1] },
                .{ output[tri[2]][ax0], output[tri[2]][ax1] },
            };
            switch (rounding.projectedAreaSignFiniteOrdered(act_proj)) {
                .positive => if (!want_pos) return false,
                .negative => if (want_pos) return false,
                .uncertain => {
                    const actual = rounding.projectedArea(act_proj) orelse return false;
                    if (if (want_pos) actual.low <= 0 else actual.high >= 0) return false;
                },
            }
        }
        var omitted: [2]u32 = undefined;
        for (triangles, 0..) |tri, i| {
            if (tri[0] == tri[1] or tri[1] == tri[2] or tri[2] == tri[0]) return false;
            const gaps = (tri[1] + 4 - tri[0]) % 4 + (tri[2] + 4 - tri[1]) % 4 + (tri[0] + 4 - tri[2]) % 4;
            if (gaps != 4) return false;
            omitted[i] = 6 - tri[0] - tri[1] - tri[2];
        }
        return (omitted[0] + 2) % 4 == omitted[1];
    }

    if (globals.len > max_points) return false;
    const heap = witness.n > stack_points;
    var stack_source: [stack_points]Point = undefined;
    var stack_output: [stack_points][3]I = undefined;
    var stack_source_ids: [stack_points]u64 = undefined;
    var stack_local: [2 * stack_points]u32 = undefined;
    const source = if (!heap) stack_source[0..globals.len] else try a.alloc(Point, globals.len);
    defer if (heap) a.free(source);
    const output = if (!heap) stack_output[0..globals.len] else try a.alloc([3]I, globals.len);
    defer if (heap) a.free(output);
    const source_ids = if (!heap) stack_source_ids[0..globals.len] else try a.alloc(u64, globals.len);
    defer if (heap) a.free(source_ids);
    const local = if (!heap) stack_local[0 .. 2 * witness.n] else try a.alloc(u32, 2 * witness.n);
    defer if (heap) a.free(local);
    @memset(local, std.math.maxInt(u32));
    for (globals, 0..) |id, i| {
        source[i] = witness.source[id];
        output[i] = possible[id];
        source_ids[i] = id;
        local[id] = @intCast(i);
    }
    const max_cap_tris = globals.len + 2 * (max_rings - 1) - 2;
    var stack_tris: [stack_cap_triangles][3]u32 = undefined;
    const triangles = if (max_cap_tris <= stack_cap_triangles) stack_tris[0..max_cap_tris] else try a.alloc([3]u32, max_cap_tris);
    defer if (max_cap_tris > stack_cap_triangles) a.free(triangles);
    var nt: usize = 0;
    for (selected) |ti| {
        const raw = indices[3 * @as(usize, ti) ..][0..3];
        // The topology entry has already checked subtraction and local range.
        const ids = [3]u32{ raw[0] - vertex_offset, raw[1] - vertex_offset, raw[2] - vertex_offset };
        if (local[ids[0]] == std.math.maxInt(u32) or local[ids[1]] == std.math.maxInt(u32) or local[ids[2]] == std.math.maxInt(u32)) return false;
        if (nt == triangles.len) return false;
        triangles[nt] = .{ local[ids[0]], local[ids[1]], local[ids[2]] };
        nt += 1;
    }
    // The common output-chain checker does not prove source-ear eligibility.
    // Establish it against the original source cap/side before using that chain.
    const normal = vec.newellNormal(source[0..outer_len]);
    var drop: usize = 0;
    for (1..3) |axis| if (@abs(normal[axis]) > @abs(normal[drop])) {
        drop = axis;
    };
    if (!std.math.isFinite(normal[drop]) or normal[drop] == 0) return false;
    const ax0 = (drop + 1) % 3;
    const ax1 = (drop + 2) % 3;
    const want_pos = normal[drop] > 0;
    const e0 = witness.source_error[ax0];
    const e1 = witness.source_error[ax1];
    var stack_src_proj: [stack_points][2]I = undefined;
    const src_proj = if (!heap) stack_src_proj[0..globals.len] else try a.alloc([2]I, globals.len);
    defer if (heap) a.free(src_proj);
    var src_ordered = true;
    if (!metric or (e0 == 0 and e1 == 0)) {
        for (0..globals.len) |i| {
            src_proj[i] = .{ frame.exact(source[i][ax0]), frame.exact(source[i][ax1]) };
        }
    } else {
        for (0..globals.len) |i| {
            const p0 = if (e0 == 0) frame.exact(source[i][ax0]) else frame.add(frame.exact(source[i][ax0]), .{ .low = -e0, .high = e0 });
            const p1 = if (e1 == 0) frame.exact(source[i][ax1]) else frame.add(frame.exact(source[i][ax1]), .{ .low = -e1, .high = e1 });
            if (!frame.finite(p0) or !frame.finite(p1)) src_ordered = false;
            src_proj[i] = .{ p0, p1 };
        }
    }
    for (triangles[0..nt]) |tri| {
        const projected: [3][2]I = .{ src_proj[tri[0]], src_proj[tri[1]], src_proj[tri[2]] };
        const src_sign = if (src_ordered) rounding.projectedAreaSignFiniteOrdered(projected) else .uncertain;
        switch (src_sign) {
            .positive => if (!want_pos) return false,
            .negative => if (want_pos) return false,
            .uncertain => {
                const orientation = rounding.projectedArea(projected) orelse return false;
                if (if (want_pos) orientation.low <= 0 else orientation.high >= 0) return false;
            },
        }
        // The full Face below already checks metric cap output orientation.
        if (metric and role == .full) continue;
        // Cap zero ears retain the metric policy; product sides stay strict.
        const act_proj: [3][2]I = .{
            .{ output[tri[0]][ax0], output[tri[0]][ax1] },
            .{ output[tri[1]][ax0], output[tri[1]][ax1] },
            .{ output[tri[2]][ax0], output[tri[2]][ax1] },
        };
        switch (rounding.projectedAreaSignFiniteOrdered(act_proj)) {
            .positive => if (!want_pos) return false,
            .negative => if (want_pos) return false,
            .uncertain => {
                const actual = rounding.projectedArea(act_proj) orelse return false;
                const strict = !metric;
                if (if (want_pos) (if (strict) actual.low <= 0 else actual.low < 0) else (if (strict) actual.high >= 0 else actual.high > 0)) return false;
            },
        }
    }
    if (role == .paired_cap) {
        // The first cap proves both profiles; retain this cap's prescribed chain.
        const reverse_holes: [max_rings - 1]bool = @splat(false);
        if (!try face_check.verifyBoundary(a, globals.len, outer_len, hole_lens, reverse_holes[0..hole_lens.len], triangles[0..nt])) return false;
    } else {
        const face: face_check.Face = .{ .source_ids = source_ids[0..globals.len], .source = source[0..globals.len], .source_error = witness.source_error, .possible = output[0..globals.len], .outer_len = outer_len, .hole_lens = hole_lens, .triangles = triangles[0..nt], .precision = 0 };
        if (!try face_check.verifyPrescribedPlanarDomain(a, face)) return false;
    }
    return true;
}

/// Early packed-Mesh facade. Validates actual positions and finite normals;
/// supplied intervals must still come from this occurrence's actual evaluation.
pub fn verifyAxisSweep(a: std.mem.Allocator, witness: *const Witness, mesh: Mesh, possible: []const [3]I, precision: f64) error{ OutOfMemory, MeshTooLarge }!bool {
    if (mesh.nv != possible.len or mesh.nv > 2 * max_points or mesh.nt > max_triangles) return false;
    mesh.validateForExport() catch return false;
    for (mesh.norms) |component| if (!std.math.isFinite(component)) return false;
    return verifyAxisSweepTopology(a, witness, mesh.tris, 0, possible, precision);
}

/// Complete source domains + explicit axis-sweep shell, with borrowed topology.
/// Indices are absolute within the vertex chunk; possible starts at vertex_offset.
/// The caller validates actual strided positions/normals (when present), binds
/// the authentic source occurrence/frame/units and evaluates possible ONCE per
/// actual serialized vertex/matrix. This entry attests neither that provenance
/// nor normals. Metric source planarity requires authentic perpendicular capture
/// and common frame/depth conditioning, not independently chosen box points.
/// Supplied nonproduct Witness values decline; closure alone never suffices.
pub fn verifyAxisSweepTopology(a: std.mem.Allocator, witness: *const Witness, indices: []const u32, vertex_offset: u32, possible: []const [3]I, precision: f64) error{ OutOfMemory, MeshTooLarge }!bool {
    const domain = domainOf(witness);
    return verifySweepData(true, a, &domain, indices, vertex_offset, possible, precision, null);
}

/// Render-only attribution hook; source/topology rejections remain ambiguous.
pub fn verifyAxisSweepTopologyReported(a: std.mem.Allocator, witness: *const Witness, indices: []const u32, vertex_offset: u32, possible: []const [3]I, precision: f64, detail: *@import("diagnostics.zig").Detail) error{ OutOfMemory, MeshTooLarge }!bool {
    const domain = domainOf(witness);
    return verifySweepData(true, a, &domain, indices, vertex_offset, possible, precision, detail);
}

/// Whether the source and every stored vertex describe one flat cap moved
/// exactly along `axis`. Such a prism needs only one cap proof and cannot have
/// crossing sides once that cap is simple.
fn translatedCaps(sweep: *const Sweep, possible: []const [3]I) bool {
    const axis = sweep.axis;
    for (sweep.sweep, 0..) |s, k| if (if (k == axis) s == 0 else s != 0) return false;
    const source = [2]f64{ sweep.source[0][axis], sweep.source[1][axis] };
    if (!std.math.isFinite(source[1] - source[0]) or (source[1] - source[0]) * sweep.sweep[axis] <= 0) return false;
    const stored = [2]f64{ possible[0][axis].low, possible[1][axis].low };
    if (!std.math.isFinite(stored[0]) or !std.math.isFinite(stored[1]) or (stored[1] - stored[0]) * sweep.sweep[axis] <= 0) return false;
    for (0..sweep.n) |i| for (0..2) |cap| for (0..3) |k| {
        if (sweep.source[2 * i + cap][k] != (if (k == axis) source[cap] else sweep.source[2 * i][k])) return false;
        if (possible[2 * i + cap][k].low != (if (k == axis) stored[cap] else possible[2 * i][k].low)) return false;
    };
    return true;
}

const Box = [3]I;

fn minus(p: Box, q: Box) Box {
    return .{ rounding.subtract(p[0], q[0]), rounding.subtract(p[1], q[1]), rounding.subtract(p[2], q[2]) };
}

fn dot(p: Box, q: Box) I {
    return frame.add(frame.add(rounding.multiply(p[0], q[0]), rounding.multiply(p[1], q[1])), rounding.multiply(p[2], q[2]));
}

fn cross(p: Box, q: Box) Box {
    var out: Box = undefined;
    for (0..3) |k| {
        const i = (k + 1) % 3;
        const j = (k + 2) % 3;
        out[k] = rounding.subtract(rounding.multiply(p[i], q[j]), rounding.multiply(p[j], q[i]));
    }
    return out;
}

fn low(p: Box) Point {
    return .{ p[0].low, p[1].low, p[2].low };
}

/// Shortest vector from segment `cd` to segment `ab`, unless they cross.
fn separation(a: Point, b: Point, c: Point, d: Point) Point {
    var best: Point = .{ 0, 0, 0 };
    var least = std.math.inf(f64);
    for ([4][3]Point{ .{ a, c, d }, .{ b, c, d }, .{ c, a, b }, .{ d, a, b } }, 0..) |set, i| {
        const edge = vec.sub(set[2], set[1]);
        const t = std.math.clamp(vec.dot(vec.sub(set[0], set[1]), edge) / vec.dot(edge, edge), 0, 1);
        const gap = vec.sub(set[0], vec.add(set[1], vec.scale(edge, t)));
        if (vec.length(gap) < least) {
            least = vec.length(gap);
            best = if (i < 2) gap else vec.scale(gap, -1);
        }
    }
    return best;
}

/// Planes parallel to `tangent` and to each sweep in the box, one per sweep.
const Plane = struct {
    sweep: Box,
    tangent: Box,

    fn init(sweep: Box, tangent: Point) Plane {
        return .{ .sweep = sweep, .tangent = .{ frame.exact(tangent[0]), frame.exact(tangent[1]), frame.exact(tangent[2]) } };
    }

    /// Side of the plane through `from`, scaled by a positive length.
    fn offset(self: Plane, point: Box, from: Box) I {
        return dot(self.sweep, cross(self.tangent, minus(point, from)));
    }

    /// Offsets of a whole side, whose vertices are its two sweeps.
    fn extent(self: Plane, points: []const Box, p: usize, q: usize, from: Box) I {
        var out = self.offset(points[2 * p], from);
        for ([3]usize{ 2 * p + 1, 2 * q, 2 * q + 1 }) |id| {
            const value = self.offset(points[id], from);
            out.low = rounding.minF64(out.low, value.low);
            out.high = rounding.maxF64(out.high, value.high);
        }
        return out;
    }
};

/// A side of the prism with its reach across two fixed families of planes.
const Side = struct {
    from: u32,
    to: u32,
    reach: [2]I,

    fn before(_: void, a: Side, b: Side) bool {
        return a.reach[0].low < b.reach[0].low;
    }
};

const max_side_pairs = 1 << 26;

/// Prove that a prism, with or without holes, bounds one outward solid when
/// its vertices need not form flat or congruent caps. `points` interleaves
/// base and top. The caller vouches for the producer's topology: each cap is a
/// triangulation bounded by the rings, and each ring edge has one side.
///
/// Every point of a side is a point of its base edge plus a part of a sweep
/// between that edge's two endpoint sweeps. The box `sweep` holds all of them.
/// - Planes parallel to every sweep keep all sides apart, within a ring and
///   between rings, except in a shared vertical edge. So the rings are simple
///   and disjoint, seen along any sweep.
/// - One ring runs around the material and every other ring around a hole. With
///   each cap triangle facing its way, no point of a cap is covered twice. So a
///   side can meet a cap only in their own edge.
/// - One plane separates the caps, and the enclosed volume is positive.
/// Ordinary arithmetic only proposes planes. Intervals decide, and a box that
/// touches a plane is a refusal.
fn boundsSolid(a: std.mem.Allocator, points: []const Box, indices: []const u32, vertex_offset: u32) error{OutOfMemory}!bool {
    const n = points.len / 2;
    const origin = points[0];
    var sweep = minus(points[1], origin);
    for (1..n) |i| for (&sweep, minus(points[2 * i + 1], points[2 * i])) |*all, one| {
        all.low = rounding.minF64(all.low, one.low);
        all.high = rounding.maxF64(all.high, one.high);
    };
    for (sweep) |component| if (!frame.finite(component)) return false;

    // The winding of a side gives its ring's direction around the material.
    const none = std.math.maxInt(u32);
    const next = try a.alloc(u32, n);
    defer a.free(next);
    @memset(next, none);
    const halves = try a.alloc(Box, n);
    defer a.free(halves);

    var volume = frame.exact(0);
    var up: Point = .{ 0, 0, 0 };
    for (0..2) |pass| for (0..indices.len / 3) |ti| {
        const raw = indices[3 * ti ..][0..3];
        const ids = [3]u32{ raw[0] - vertex_offset, raw[1] - vertex_offset, raw[2] - vertex_offset };
        const tops = ids[0] % 2 + ids[1] % 2 + ids[2] % 2;
        // Sides standing on a base edge come first, then the other halves.
        if (pass == @intFromBool(tops == 1)) continue;
        const area = cross(minus(points[ids[1]], points[ids[0]]), minus(points[ids[2]], points[ids[0]]));
        volume = frame.add(volume, dot(minus(points[ids[0]], origin), area));
        if (tops == 0 or tops == 3) {
            const facing = dot(area, sweep);
            if (!frame.finite(facing)) return false;
            if (tops == 0) {
                if (facing.high >= 0) return false;
            } else {
                if (facing.low <= 0) return false;
                up = vec.add(up, low(area));
            }
            continue;
        }
        // The odd corner out starts this order of the triangle.
        const apex: usize = for (ids, 0..) |id, k| {
            if ((id % 2 == 1) == (tops == 1)) break k;
        } else unreachable;
        const first = ids[(apex + 1) % 3] / 2;
        const second = ids[(apex + 2) % 3] / 2;
        if (tops == 1) {
            if (next[first] != none or first == second) return false;
            next[first] = second;
            halves[first] = area;
        } else {
            // Both halves of a side face one way, so it does not fold.
            if (next[second] != first) return false;
            const both = Box{ frame.add(area[0], halves[second][0]), frame.add(area[1], halves[second][1]), frame.add(area[2], halves[second][2]) };
            if (!(dot(area, both).low > 0) or !(dot(halves[second], both).low > 0)) return false;
        }
    };
    if (!frame.finite(volume) or volume.low <= 0) return false;
    var base = -std.math.inf(f64);
    var top = std.math.inf(f64);
    for (points, 0..) |point, id| {
        const height = dot(.{ frame.exact(up[0]), frame.exact(up[1]), frame.exact(up[2]) }, minus(point, origin));
        if (!frame.finite(height)) return false;
        if (id % 2 == 0) base = rounding.maxF64(base, height.high) else top = rounding.minF64(top, height.low);
    }
    if (base >= top) return false;

    // Exactly one ring may run around the material.
    const seen = try a.alloc(bool, n);
    defer a.free(seen);
    @memset(seen, false);
    var around: usize = 0;
    for (0..n) |start| {
        if (seen[start]) continue;
        var areas = [2]I{ frame.exact(0), frame.exact(0) };
        var at = start;
        while (true) {
            if (next[at] == none or seen[at]) return false;
            seen[at] = true;
            const after = next[at];
            for (&areas, 0..) |*area, cap| {
                const from = points[2 * start + cap];
                area.* = frame.add(area.*, dot(sweep, cross(minus(points[2 * at + cap], from), minus(points[2 * after + cap], from))));
            }
            at = after;
            if (at == start) break;
        }
        if (areas[0].low > 0 and areas[1].low > 0) {
            around += 1;
        } else if (!(areas[0].high < 0 and areas[1].high < 0)) return false;
    }
    if (around != 1) return false;

    // Plane proposals live in the view along the sweep, relative to one vertex.
    const along = vec.normalize(low(sweep)) orelse return false;
    const view = try a.alloc(Point, n);
    defer a.free(view);
    for (view, 0..) |*out, i| {
        const p = low(minus(points[2 * i], origin));
        out.* = vec.sub(p, vec.scale(along, vec.dot(p, along)));
    }
    // Two fixed families of planes settle nearly all pairs of a large profile.
    const u = vec.normalize(vec.sub(view[next[0]], view[0])) orelse return false;
    const fixed = [2]Plane{ .init(sweep, u), .init(sweep, vec.cross(along, u)) };
    const sides = try a.alloc(Side, n);
    defer a.free(sides);
    for (sides, next, 0..) |*side, to, i| {
        side.* = .{ .from = @intCast(i), .to = to, .reach = undefined };
        for (&side.reach, fixed) |*reach, plane| {
            reach.* = plane.extent(points, i, to, origin);
            if (!frame.finite(reach.*)) return false;
        }
    }
    std.sort.pdq(Side, sides, {}, Side.before);
    var pairs: usize = 0;
    for (sides, 0..) |one, index| for (sides[index + 1 ..]) |two| {
        if (one.reach[0].high < two.reach[0].low) break;
        pairs += 1;
        if (pairs > max_side_pairs) return false;
        const shared: ?u32 = if (one.to == two.from) one.to else if (two.to == one.from) one.from else null;
        if (shared) |s| {
            const first = if (s == one.from) one.to else one.from;
            const second = if (s == two.from) two.to else two.from;
            const across = vec.sub(vec.normalize(vec.sub(view[first], view[s])) orelse return false, vec.normalize(vec.sub(view[second], view[s])) orelse return false);
            const plane: Plane = .init(sweep, vec.cross(across, along));
            for (0..2) |cap| {
                if (!(plane.offset(points[2 * first + cap], points[2 * s + cap]).low > 0)) return false;
                if (!(plane.offset(points[2 * second + cap], points[2 * s + cap]).high < 0)) return false;
            }
            continue;
        }
        if (one.reach[1].high < two.reach[1].low or two.reach[1].high < one.reach[1].low) continue;
        const plane: Plane = .init(sweep, vec.cross(separation(view[one.from], view[one.to], view[two.from], view[two.to]), along));
        const near = plane.extent(points, one.from, one.to, points[2 * one.from]);
        const far = plane.extent(points, two.from, two.to, points[2 * one.from]);
        if (!frame.finite(near) or !frame.finite(far) or near.low <= far.high) return false;
    };
    return true;
}

/// `boundsSolid` for an extrusion as its producers store it: base and top
/// interleaved, one ring after the other. The proof also covers storing the
/// same vertices again in another length unit. A cap moved exactly along an
/// axis cannot change sides, so this accepts it and leaves the shape of its
/// profile to the coordinate screens that run before the producer.
pub fn boundsStoredPrism(a: std.mem.Allocator, fields: []const f32, indices: []const u32) error{OutOfMemory}!bool {
    if (axisTranslation(fields)) return true;
    const points = try a.alloc(Box, fields.len / 3);
    defer a.free(points);
    for (points, 0..) |*point, i| for (point, fields[3 * i ..][0..3]) |*out, value| {
        if (!std.math.isFinite(value)) return false;
        out.* = frame.exact(value);
    };
    return boundsProducedPrism(a, points, indices, 0);
}

/// `boundsSolid` for every order in which a renderer may place the vertices
/// with one column-major matrix.
pub fn boundsPlacedPrism(a: std.mem.Allocator, fields: []const f32, stride: usize, count: usize, indices: []const u32, vertex_offset: u32, matrix: []const f32) error{OutOfMemory}!bool {
    const points = try a.alloc(Box, count);
    defer a.free(points);
    for (points, 0..) |*point, i| for (point, 0..) |*out, k| {
        out.* = rounding.rowInterval(.{ matrix[k], matrix[4 + k], matrix[8 + k], matrix[12 + k] }, fields[i * stride ..][0..3].*) orelse return false;
    };
    return boundsProducedPrism(a, points, indices, vertex_offset);
}

fn boundsProducedPrism(a: std.mem.Allocator, points: []const Box, indices: []const u32, vertex_offset: u32) error{OutOfMemory}!bool {
    if (points.len < 6 or points.len % 2 != 0 or indices.len % 3 != 0) return false;
    for (indices) |id| if (id < vertex_offset or id - vertex_offset >= points.len) return false;
    return boundsSolid(a, points, indices, vertex_offset);
}

fn axisTranslation(fields: []const f32) bool {
    if (fields.len < 6) return false;
    var axis: ?usize = null;
    for (0..3) |k| if (fields[k] != fields[3 + k]) {
        if (axis != null) return false;
        axis = k;
    };
    const along = axis orelse return false;
    var i: usize = 0;
    while (i + 6 <= fields.len) : (i += 6) for (0..3) |k| {
        if (fields[i + k] != fields[if (k == along) k else i + 3 + k]) return false;
        if (k == along and fields[i + 3 + k] != fields[3 + k]) return false;
    };
    return true;
}

fn verifySweepData(comptime metric: bool, a: std.mem.Allocator, witness: *const Sweep, indices: []const u32, vertex_offset: u32, possible: []const [3]I, precision: f64, detail: ?*@import("diagnostics.zig").Detail) error{ OutOfMemory, MeshTooLarge }!bool {
    const n = witness.n;
    if (n < 3 or n > max_points or witness.ring_lens.len < 1 or witness.ring_lens.len > max_rings or
        possible.len != 2 * n or witness.source.len != possible.len or witness.boxes.len != possible.len or
        indices.len % 3 != 0) return false;
    const nt = indices.len / 3;
    if (nt != 4 * n + 4 * (witness.ring_lens.len - 1) - 4 or nt > max_triangles) return false;
    for (indices) |id| if (id < vertex_offset or id - vertex_offset >= possible.len) return false;
    var sum: usize = 0;
    for (witness.ring_lens) |len| {
        if (len < 3 or len > n - sum) return false;
        sum += len;
    }
    if (sum != n or (metric and (!std.math.isFinite(precision) or precision <= 0))) return false;
    const axis = witness.axis;
    if (axis >= 3) return false;
    for (witness.sweep) |s| if (!std.math.isFinite(s)) return false;
    for (witness.source_error) |e| if (!std.math.isFinite(e) or e < 0 or (!metric and e != 0)) return false;
    const translated = translatedCaps(witness, possible);
    if (metric and !translated) return false;
    const error_length = rounding.displacement(.{ frame.exact(witness.source_error[0]), frame.exact(witness.source_error[1]), frame.exact(witness.source_error[2]) }, .{ 0, 0, 0 });
    var low_source = -std.math.inf(f64);
    var high_source = std.math.inf(f64);
    for (0..n) |i| {
        for (0..2) |cap| for (0..3) |component| {
            const s = witness.source[2 * i + cap][component];
            const box = witness.boxes[2 * i + cap][component];
            if (!std.math.isFinite(s) or !frame.finite(box) or (!metric and (box.low != s or box.high != s))) return false;
            const p = possible[2 * i + cap][component];
            if (!frame.finite(p) or p.low != p.high) return false;
        };
        if (!metric) continue;
        for (0..2) |cap| {
            const displacement = std.math.nextAfter(f64, rounding.displacement(possible[2 * i + cap], witness.source[2 * i + cap]) + error_length, std.math.inf(f64));
            if (!std.math.isFinite(displacement) or displacement > precision) {
                if (detail) |d| d.* = .render_precision;
                return false;
            }
        }
        const b = witness.boxes[2 * i][axis];
        const t = witness.boxes[2 * i + 1][axis];
        const first = if (witness.sweep[axis] > 0) b else t;
        const second = if (witness.sweep[axis] > 0) t else b;
        low_source = rounding.maxF64(low_source, first.high);
        high_source = rounding.minF64(high_source, second.low);
    }
    if (metric and !(low_source < high_source)) return false;
    comptime std.debug.assert(max_triangles <= std.math.maxInt(u16));
    const heap = n > stack_points;
    var stack_pending: [stack_triangles]u16 = undefined;
    const selected = if (nt <= stack_triangles) stack_pending[0..nt] else try a.alloc(u16, nt);
    defer if (nt > stack_triangles) a.free(selected);
    @memset(selected, std.math.maxInt(u16));
    var stack_ordered: [stack_points]u32 = undefined;
    const ordered = if (!heap) stack_ordered[0..n] else try a.alloc(u32, n);
    defer if (heap) a.free(ordered);
    var reverse_top: [max_rings]bool = undefined;
    var stack_ring: [stack_points]Point = undefined;
    const ring_buf = if (!heap) stack_ring[0..n] else try a.alloc(Point, n);
    defer if (heap) a.free(ring_buf);
    var offset: usize = 0;
    for (witness.ring_lens, 0..) |len, ri| {
        for (0..len) |i| {
            ring_buf[i] = witness.source[2 * (offset + i)];
            ordered[offset + i] = @intCast(offset + (i + 1) % len);
        }
        const facing = vec.dot(vec.newellNormal(ring_buf[0..len]), witness.sweep);
        if (!std.math.isFinite(facing) or facing == 0) return false;
        reverse_top[ri] = (facing > 0) != (ri == 0);
        offset += len;
    }
    // Interleaved endpoint IDs assign each triangle to one cap or authored side.
    // Reuse ordered's ring-successor map before the cap loops overwrite it.
    const cap_count = n + 2 * (witness.ring_lens.len - 1) - 2;
    var cap_used: [2]usize = .{ 0, 0 };
    for (0..nt) |ti| {
        const raw = indices[3 * ti ..][0..3];
        const ids = [3]u32{ raw[0] - vertex_offset, raw[1] - vertex_offset, raw[2] - vertex_offset };
        var slot: usize = undefined;
        if (ids[0] % 2 == ids[1] % 2 and ids[1] % 2 == ids[2] % 2) {
            const cap = ids[0] % 2;
            if (cap_used[cap] == cap_count) return false;
            slot = cap * cap_count + cap_used[cap];
            cap_used[cap] += 1;
        } else {
            const p = ids[0] / 2;
            const q = (if (ids[1] / 2 != p) ids[1] else ids[2]) / 2;
            for (ids) |id| if (id / 2 != p and id / 2 != q) return false;
            const side = if (ordered[p] == q) p else if (ordered[q] == p) q else return false;
            slot = 2 * cap_count + 2 * side;
            if (selected[slot] != std.math.maxInt(u16)) slot += 1;
            if (selected[slot] != std.math.maxInt(u16)) return false;
        }
        selected[slot] = @intCast(ti);
    }
    for (selected) |ti| if (ti == std.math.maxInt(u16)) return false;
    inline for (0..2) |cap| {
        offset = 0;
        for (witness.ring_lens, 0..) |len, ri| {
            const reverse = reverse_top[ri] != (cap == 0);
            for (0..len) |i| ordered[offset + i] = @intCast(2 * (offset + (if (reverse) len - 1 - i else i)) + cap);
            offset += len;
        }
        const triangles = selected[cap * cap_count ..][0..cap_count];
        // One proof covers both profiles of a translated prism.
        const proved = if (cap == 1 and (metric or translated))
            try verifyFaceData(metric, .paired_cap, a, witness, indices, vertex_offset, possible, ordered[0..n], witness.ring_lens[0], witness.ring_lens[1..], triangles)
        else
            try verifyFaceData(metric, .full, a, witness, indices, vertex_offset, possible, ordered[0..n], witness.ring_lens[0], witness.ring_lens[1..], triangles);
        if (!proved) return false;
    }
    offset = 0;
    for (witness.ring_lens, 0..) |len, ri| {
        for (0..len) |i| {
            var p = offset + i;
            var q = offset + (i + 1) % len;
            if (reverse_top[ri]) std.mem.swap(usize, &p, &q);
            const ids = [4]u32{ @intCast(2 * p), @intCast(2 * q), @intCast(2 * q + 1), @intCast(2 * p + 1) };
            if (!try verifyFaceData(metric, .side, a, witness, indices, vertex_offset, possible, &ids, 4, &.{}, selected[2 * cap_count + 2 * (offset + i) ..][0..2])) return false;
        }
        offset += len;
    }
    // Strict source faces prove their prescribed chains. Product face IDs then
    // glue each boundary to its opposite once; no second global edge sort.
    if (translated) return true;
    // The same proof on the source and on the stored vertices, with the same
    // winding, also proves that rounding kept the solid's orientation.
    return try boundsSolid(a, witness.boxes, indices, vertex_offset) and try boundsSolid(a, possible, indices, vertex_offset);
}

/// Strict interpreted single-ring prism domain. No selected precision is read
/// or cached. The sweep may point anywhere: `boundsSolid` relates the faces of
/// a prism whose caps are not exact translations along an axis.
pub fn verifySweepProductDomain(a: std.mem.Allocator, d: *const Sweep, indices: []const u32, vertex_offset: u32, possible: []const [3]I) error{ OutOfMemory, MeshTooLarge }!bool {
    if (d.ring_lens.len != 1) return false;
    return verifySweepData(false, a, d, indices, vertex_offset, possible, 0, null);
}
