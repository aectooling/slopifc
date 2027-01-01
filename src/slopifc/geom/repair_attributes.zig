//! Opt-in source corrections for IfcAdvancedBrep solids. First correct
//! coordinates of trims that contradict their surfaces:
//!
//! - a vertex stored off the planes and cylinders of its own faces moves to
//!   the nearest point that all of them share;
//! - the control points of an approximate intersection spline move onto the
//!   planes and cylinders that the spline separates;
//! - a conic that misses the rim of a B-spline surface becomes that rim;
//! - a line that then misses its own vertices is joined to them.
//!
//! Then make inferred face joins explicit and express circular revolution
//! profiles as bounded rational arcs for other readers. A solid is rewritten
//! only if the unchanged strict reader accepts the result, at default and finer qualities.
//! Everything else stays as authored, and stays reported.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const Scanner = @import("../edit/ref_scan.zig").Scanner;
const units = @import("../units.zig");
const mapping = @import("mapping.zig");
const advanced = mapping.advanced_brep;
const revolution = @import("repair_revolution.zig");
const nurbs = @import("nurbs.zig");
const vec = @import("vec.zig");
const Work = @import("work.zig").Work;
const Quality = @import("curve_quality.zig").Resolved;
pub const Patch = @import("repair_patch.zig").Patch;
const IfcFile = parser.IfcFile;
const A = std.mem.Allocator;
const V = vec.Vec3;

/// No authored point or curve moves further than this, in metres. Exporters
/// merge vertices at about the shortest edge that they can model (1/32 inch).
const max_shift_metres = 1e-3;
/// Nor further than this part of the shortest edge at a vertex, or of the
/// radius that a curve follows.
const max_edge_part = 0.25;
const max_radius_part = 0.02;
const max_faces = 512;
const max_edges = 4096;
const max_records = 1 << 17;
const max_controls = 256;
const max_knot_rounds = 12;

const Texts = std.AutoArrayHashMapUnmanaged(u64, []const u8);

/// Separate vertices that an exporter stored on one shared point. Each
/// needs a new point, whose record follows that of its vertex in the same
/// replacement. `last` is the highest ID in use, dangling references
/// included, and advances past every ID that an accepted solid takes.
pub fn collect(file: *const IfcFile, allocator: A, patches: *std.ArrayList(Patch), last: ?*u64, incoming: []const u32) !void {
    if (file.record_store != null or file.sources.items.len != file.instanceCount()) return error.InvalidOptions;
    // Without one certain length unit there is no certain limit either.
    const metres = units.resolveLengthStrict(file) orelse return;
    if (!(metres > 0 and std.math.isFinite(metres))) return;
    var solids = file.byType("IFCADVANCEDBREP");
    while (solids.next()) |solid| {
        var arena = std.heap.ArenaAllocator.init(file.allocator);
        defer arena.deinit();
        var job = Job{ .source = file, .a = arena.allocator(), .solid = solid.id, .limit = max_shift_metres / metres, .metres = metres };
        var joins = advanced.Joins{ .allocator = job.a };
        const reading = try readable(file, solid.id, metres, &joins);
        if (reading == .other) continue;
        const shell = file.refAt(solid, 0) orelse continue;
        const faces = shell.listAt(0) orelse continue;
        if (faces.len > max_faces) continue;
        const profiles = last != null and revolution.hasProfiles(file, faces);
        if (reading == .valid and joins.groups.items.len == 0 and !profiles) continue;
        if (!try job.load(incoming)) continue;
        // From the least change to the source to the greatest.
        const attempts: usize = if (reading == .valid) 1 else 8;
        for (0..attempts) |i| {
            const steps = Steps{ .corners = i & 1 != 0, .rims = i & 2 != 0, .untie = i & 4 != 0 };
            if (steps.untie and last == null) break;
            job.last = if (last) |id| id.* else null;
            var texts: Texts = .empty;
            if (reading == .malformed) {
                joins.groups.clearRetainingCapacity();
                texts = try job.run(steps, &joins) orelse continue;
                if (!job.exclusive(texts)) continue;
            }
            // The optional rewrites are independent. Discard an unsuccessful
            // attempt together with any IDs it reserved.
            for ([_]Rewrite{ .joins, .profiles, .smooth }) |mode| {
                if (mode == .profiles and !profiles) continue;
                if (mode != .profiles and joins.groups.items.len == 0) continue;
                if (mode == .smooth and (job.last == null or !texts.contains(shell.id))) continue;
                const saved = job.last;
                if (try job.canonical(texts, joins.groups.items, mode, 4)) |revised| {
                    texts = revised;
                } else {
                    job.last = saved;
                    // Fewer spans reduce the native mesher's work on tight
                    // bends. The coarser arc is still an exact representation.
                    if (mode == .profiles) {
                        if (try job.canonical(texts, joins.groups.items, mode, 2)) |coarse| {
                            texts = coarse;
                        } else job.last = saved;
                    }
                }
            }
            if (texts.count() == 0) continue;
            try patches.ensureUnusedCapacity(allocator, texts.count());
            for (texts.keys(), texts.values()) |id, text| {
                patches.appendAssumeCapacity(.{ .id = id, .replacement = try allocator.dupe(u8, text) });
            }
            if (last) |id| id.* = job.last.?;
            break;
        }
    }
}

const Rewrite = enum { joins, profiles, smooth };
const Reading = enum { valid, malformed, other };

/// The strict reading, with the default sampling and with finer ones that
/// inspect many more points of every trim. The finest may exceed the limits on
/// the size of a mesh, which says nothing against the source.
fn readable(file: *const IfcFile, id: u64, metres: f64, joins: ?*advanced.Joins) !Reading {
    for ([_]?f64{ null, 1e-4, 1e-5 }, 0..) |chord, round| {
        var arena = std.heap.ArenaAllocator.init(file.allocator);
        defer arena.deinit();
        var work: Work = .{};
        const quality: ?Quality = if (chord) |c| .{ .chord_error = c / metres, .max_angle = 0.1, .max_segments = 4096 } else null;
        const solid = advanced.collectForRepair(file, arena.allocator(), file.byId(id) orelse return .other, quality, &work, if (round == 0) joins else null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.MalformedGeometry => return .malformed,
            error.GeometryTooLarge => if (round == 2) continue else return .other,
            else => return .other,
        };
        if (solid == null or solid.?.tris.len == 0) return .other;
    }
    return .valid;
}

const Steps = struct { corners: bool = false, rims: bool = false, untie: bool = false };

/// One solid, rewritten in a document of its own.
const Job = struct {
    source: *const IfcFile,
    a: A,
    solid: u64,
    limit: f64,
    metres: f64,
    /// Null if the solid may not take new IDs.
    last: ?u64 = null,
    /// Every record that the solid needs, and the references between them.
    records: std.AutoArrayHashMapUnmanaged(u64, u32) = .empty,
    /// The units and precision that the strict reader consults.
    context: std.AutoArrayHashMapUnmanaged(u64, u32) = .empty,

    shared: std.AutoArrayHashMapUnmanaged(u64, u32) = .empty,

    fn load(self: *Job, incoming: []const u32) !bool {
        if (!try self.close(&self.records, self.solid)) return false;
        // A single reference to a profile or control point is no guarantee
        // of ownership. Its parent surface or edge may belong to other solids.
        for (self.records.keys(), self.records.values()) |id, inside| {
            if (id == self.solid) continue;
            if (incoming[self.source.rowById(id).?] != inside and !try self.close(&self.shared, id)) return false;
        }
        for ([_][]const u8{ "IFCPROJECT", "IFCGEOMETRICREPRESENTATIONCONTEXT" }) |name| {
            var items = self.source.byType(name);
            while (items.next()) |item| if (!try self.close(&self.context, item.id)) return false;
        }
        return true;
    }

    fn close(self: *Job, set: *std.AutoArrayHashMapUnmanaged(u64, u32), root: u64) !bool {
        if (!set.contains(root)) try set.put(self.a, root, 0) else return true;
        var next = set.count() - 1;
        while (next < set.count()) : (next += 1) {
            const row = self.source.rowById(set.keys()[next]) orelse return false;
            var scanner = Scanner.initFragment(self.source.sources.items[row]);
            while (try scanner.nextChecked()) |ref| {
                const slot = try set.getOrPut(self.a, ref);
                if (!slot.found_existing) slot.value_ptr.* = 0;
                slot.value_ptr.* += 1;
                if (set.count() > max_records) return false;
            }
        }
        return true;
    }

    /// Nothing outside the solid may use a changed record.
    fn exclusive(self: *const Job, texts: Texts) bool {
        for (texts.keys()) |id| if (!self.records.contains(id) or self.shared.contains(id)) return false;
        return true;
    }

    fn document(self: *const Job, texts: Texts) !?[]const u8 {
        var out = std.Io.Writer.Allocating.init(self.a);
        const w = &out.writer;
        try w.print("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('{s}'));\nENDSEC;\nDATA;\n", .{self.source.header.schemaName() orelse return null});
        for ([_][]const u64{ self.records.keys(), self.context.keys() }, 0..) |ids, set| for (ids) |id| {
            if (set == 1 and self.records.contains(id)) continue;
            if (texts.get(id)) |text| {
                try w.print("{s}\n", .{text});
                continue;
            }
            const item = self.source.byId(id) orelse return null;
            if (item.type_name.len == 0) return null;
            try w.print("#{d}={s}{s};\n", .{ id, item.type_name, self.source.sources.items[self.source.rowById(id).?] });
        };
        try w.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");
        return out.written();
    }

    fn run(self: *Job, steps: Steps, joins: *advanced.Joins) !?Texts {
        var texts: Texts = .empty;
        // Curves follow the vertices that the first step has settled.
        for ([_]bool{ true, false }) |vertices| {
            if (vertices and !steps.corners) continue;
            var file = try self.parse(texts) orelse return null;
            defer file.deinit();
            var shape = try Shape.read(&file, self.a, self.solid) orelse return null;
            var step = Step{ .file = &file, .a = self.a, .shape = &shape, .limit = self.limit, .records = &self.records, .texts = &texts, .last = &self.last };
            if (!(if (vertices) try step.corners() else try step.curves(steps))) return null;
        }
        if (texts.count() == 0) return null;
        var file = try self.parse(texts) orelse return null;
        defer file.deinit();
        return if (try readable(&file, self.solid, self.metres, joins) == .valid) texts else null;
    }

    fn private(self: *const Job, id: u64) bool {
        return self.records.get(id) == 1 and !self.shared.contains(id);
    }

    fn canonical(self: *Job, base: Texts, joins: []const advanced.Join, mode: Rewrite, spans_per_half: usize) !?Texts {
        const shell = self.source.refAt(self.source.byId(self.solid).?, 0).?;
        if (!self.private(shell.id)) return null;
        const saved = self.last;
        var texts = try base.clone(self.a);
        if (mode == .joins) {
            if (!try self.joinFaces(&texts, shell, joins)) return null;
        } else {
            // Work on the accepted coordinates, including any corrected
            // endpoints shared with the profile of a revolved face.
            var current = try self.parse(base) orelse return null;
            defer current.deinit();
            if (mode == .profiles) {
                const faces = current.byId(shell.id).?.listAt(0).?;
                for (faces) |ref| {
                    const face = current.byId(ref.value.asRef().?).?;
                    const trim = revolution.circleProfile(&current, face) orelse continue;
                    if (!self.private(trim.id) or texts.contains(trim.id)) continue;
                    const text = try revolution.arc(self.a, &current, trim, &self.last.?, self.metres, spans_per_half) orelse continue;
                    try texts.put(self.a, trim.id, text);
                    if (revolution.seam(&current, face)) |curve| {
                        if (!self.private(curve.id) or texts.contains(curve.id)) continue;
                        if (try revolution.subdivide(self.a, &current, curve, &self.last.?)) |sub| try texts.put(self.a, curve.id, sub);
                    }
                }
            } else {
                var shape = try Shape.read(&current, self.a, self.solid) orelse return null;
                var step = Step{ .file = &current, .a = self.a, .shape = &shape, .limit = self.limit, .records = &self.records, .texts = &texts, .last = &self.last };
                for (shape.edges.values()) |edge| {
                    const curve = current.byId(edge.curve) orelse return null;
                    if (edge.geometry == edge.curve and curve.isType("IFCBSPLINECURVEWITHKNOTS") and stalled(edge, curve)) {
                        if (!try step.spline(edge, curve, false, true)) return null;
                    }
                }
            }
        }
        if ((texts.count() == base.count() and saved == self.last) or !self.exclusive(texts)) return null;
        var revised = try self.parse(texts) orelse return null;
        defer revised.deinit();
        return if (try readable(&revised, self.solid, self.metres, null) == .valid) texts else null;
    }

    /// Write only groups already proven by the strict reader. Retain all
    /// original IDs but omit the redundant face records from the closed shell.
    fn joinFaces(self: *const Job, texts: *Texts, shell: Entity, joins: []const advanced.Join) !bool {
        const faces = shell.listAt(0).?;
        var out = std.Io.Writer.Allocating.init(self.a);
        try out.writer.print("#{d}=IFCCLOSEDSHELL((", .{shell.id});
        var i: usize = 0;
        var next: usize = 0;
        while (i < faces.len) {
            const first = self.source.byId(faces[i].value.asRef().?).?;
            try out.writer.print("{s}#{d}", .{ if (i == 0) "" else ",", first.id });
            if (next == joins.len or joins[next].first != first.id) {
                i += 1;
                continue;
            }
            const group = joins[next];
            if (group.count > faces.len - i) return false;
            var ids: std.ArrayList(u64) = .empty;
            for (faces[i..][0..group.count]) |ref| {
                const face = self.source.byId(ref.value.asRef().?).?;
                if (!self.private(face.id)) return false;
                for (face.listAt(0).?) |arg| {
                    const id = arg.value.asRef() orelse return false;
                    const bound = mapping.faceBoundAt(self.source, id) orelse return false;
                    if (!self.private(id)) return false;
                    const kind: []const u8 = if (ids.items.len == group.outer) "IFCFACEOUTERBOUND" else "IFCFACEBOUND";
                    try texts.put(self.a, id, try std.fmt.allocPrint(self.a, "#{d}={s}(#{d},.T.);", .{ id, kind, bound.loop_id }));
                    try ids.append(self.a, id);
                }
            }
            std.mem.swap(u64, &ids.items[0], &ids.items[group.outer]);
            var text = std.Io.Writer.Allocating.init(self.a);
            try text.writer.print("#{d}=IFCADVANCEDFACE((", .{first.id});
            for (ids.items, 0..) |id, j| try text.writer.print("{s}#{d}", .{ if (j == 0) "" else ",", id });
            try text.writer.print("),#{d},{s});", .{ first.refIdAt(1).?, first.enumAt(2).? });
            try texts.put(self.a, first.id, text.written());
            i += group.count;
            next += 1;
        }
        if (next != joins.len) return false;
        try out.writer.writeAll("));");
        try texts.put(self.a, shell.id, out.written());
        return true;
    }

    fn parse(self: *const Job, texts: Texts) !?IfcFile {
        return parser.parseBytes(self.source.allocator, try self.document(texts) orelse return null, "repair.ifc") catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }
};

/// A run of identical controls can nearly stop a cubic on the intersection
/// of two cylinders. Independent surface meshers then disagree on its trim.
fn stalled(edge: Edge, curve: Entity) bool {
    const surfaces = edge.beside.surfaces.items;
    if (surfaces.len != 2 or surfaces[0].radius == null or surfaces[1].radius == null) return false;
    const degree = curve.valueAt(0) orelse return false;
    if (degree != .integer or degree.integer != 3) return false;
    const refs = curve.listAt(1) orelse return false;
    if (refs.len < 4) return false;
    for (refs[1 .. refs.len - 2], refs[2 .. refs.len - 1]) |a, b| if (a.value.asRef() == b.value.asRef()) return true;
    return false;
}

/// A plane, or a cylinder around the placement's z axis.
const Surface = struct {
    id: u64,
    origin: V,
    axis: V,
    radius: ?f64,

    fn read(file: *const IfcFile, e: Entity) ?Surface {
        const cylinder = e.isType("IFCCYLINDRICALSURFACE");
        if (!cylinder and !e.isType("IFCPLANE")) return null;
        const position = file.refAt(e, 0) orelse return null;
        if (!position.isType("IFCAXIS2PLACEMENT3D")) return null;
        const frame = mapping.strictAxisPlacementTransform(file, position.id) orelse return null;
        const radius = if (cylinder) (e.valueAt(1) orelse return null).asReal() orelse return null else null;
        if (radius) |r| if (!(r > 0 and std.math.isFinite(r))) return null;
        return .{ .id = e.id, .origin = frame.transformPoint(@splat(0)), .axis = frame.transformVec(.{ 0, 0, 1 }), .radius = radius };
    }

    /// Signed distance and its unit gradient.
    fn distance(self: Surface, p: V) struct { value: f64, normal: V } {
        const d = vec.sub(p, self.origin);
        const height = vec.dot(d, self.axis);
        const radius = self.radius orelse return .{ .value = height, .normal = self.axis };
        const radial = vec.sub(d, vec.scale(self.axis, height));
        const length = vec.length(radial);
        return .{ .value = length - radius, .normal = if (length > 0) vec.scale(radial, 1 / length) else @splat(0) };
    }
};

/// The surfaces that must meet in a vertex, or along an edge.
const Meeting = struct {
    surfaces: std.ArrayListUnmanaged(Surface) = .empty,
    shortest: f64 = std.math.inf(f64),

    fn add(self: *Meeting, a: A, surface: Surface) !void {
        for (self.surfaces.items) |s| if (s.id == surface.id) return;
        try self.surfaces.append(a, surface);
    }

    fn misfit(self: Meeting, p: V) f64 {
        var worst: f64 = 0;
        for (self.surfaces.items) |s| worst = @max(worst, @abs(s.distance(p).value));
        return worst;
    }

    fn radius(self: Meeting) ?f64 {
        var least: ?f64 = null;
        for (self.surfaces.items) |s| if (s.radius) |r| {
            least = @min(least orelse r, r);
        };
        return least;
    }

    /// Newton steps of minimum length onto every surface at once.
    fn settle(self: Meeting, start: V, tolerance: f64) ?V {
        var p = start;
        for (0..24) |_| {
            if (self.misfit(p) <= tolerance) return p;
            // A small diagonal term selects the shortest step whenever fewer
            // than three independent surfaces meet. It must stay well above the
            // roundoff of a determinant that is its square for one surface.
            var m: [3]V = .{ .{ 1e-6, 0, 0 }, .{ 0, 1e-6, 0 }, .{ 0, 0, 1e-6 } };
            var rhs: V = @splat(0);
            for (self.surfaces.items) |s| {
                const d = s.distance(p);
                for (&m, d.normal) |*row, n| row.* = vec.add(row.*, vec.scale(d.normal, n));
                rhs = vec.sub(rhs, vec.scale(d.normal, d.value));
            }
            const det = vec.dot(m[0], vec.cross(m[1], m[2]));
            p = vec.add(p, .{
                vec.dot(rhs, vec.cross(m[1], m[2])) / det,
                vec.dot(rhs, vec.cross(m[2], m[0])) / det,
                vec.dot(rhs, vec.cross(m[0], m[1])) / det,
            });
            for (p) |x| if (!std.math.isFinite(x)) return null;
        }
        return if (self.misfit(p) <= tolerance) p else null;
    }
};

const Edge = struct {
    vertices: [2]u64,
    points: [2]V,
    /// The record that the edge names, and the curve that it trims.
    geometry: u64,
    curve: u64,
    /// The curve runs from the first vertex to the second.
    forward: bool,
    same_sense: bool,
    beside: Meeting = .{},
    /// B-spline surfaces of the faces at this edge.
    splines: [2]u64 = .{ 0, 0 },
};

const Shape = struct {
    edges: std.AutoArrayHashMapUnmanaged(u64, Edge) = .empty,
    corners: std.AutoArrayHashMapUnmanaged(u64, Meeting) = .empty,
    /// Cartesian points that a vertex uses.
    anchors: std.AutoHashMapUnmanaged(u64, void) = .empty,

    fn read(file: *const IfcFile, a: A, solid: u64) !?Shape {
        var self: Shape = .{};
        const shell = file.refAt(file.byId(solid) orelse return null, 0) orelse return null;
        if (!shell.isType("IFCCLOSEDSHELL")) return null;
        const faces = shell.listAt(0) orelse return null;
        if (faces.len == 0 or faces.len > max_faces) return null;
        var uses: usize = 0;
        for (faces) |arg| {
            const face = file.byId(arg.value.asRef() orelse return null) orelse return null;
            if (!face.isType("IFCADVANCEDFACE")) return null;
            const supporting = file.refAt(face, 1) orelse return null;
            const surface = Surface.read(file, supporting);
            for (face.listAt(0) orelse return null) |bound_ref| {
                const bound = mapping.faceBoundAt(file, bound_ref.value.asRef() orelse return null) orelse return null;
                const loop = file.byId(bound.loop_id) orelse return null;
                if (!loop.isType("IFCEDGELOOP")) return null;
                for (loop.listAt(0) orelse return null) |ref| {
                    uses += 1;
                    if (uses > max_edges) return null;
                    const oriented = file.byId(ref.value.asRef() orelse return null) orelse return null;
                    if (!oriented.isType("IFCORIENTEDEDGE")) return null;
                    const id = oriented.refIdAt(2) orelse return null;
                    const slot = try self.edges.getOrPut(a, id);
                    if (!slot.found_existing) slot.value_ptr.* = readEdge(file, id) orelse return null;
                    const edge = slot.value_ptr;
                    if (surface) |s| try edge.beside.add(a, s);
                    if (supporting.isType("IFCBSPLINESURFACEWITHKNOTS") or supporting.isType("IFCRATIONALBSPLINESURFACEWITHKNOTS")) {
                        edge.splines[if (edge.splines[0] == 0) 0 else 1] = supporting.id;
                    }
                    const length = vec.distance(edge.points[0], edge.points[1]);
                    for (edge.vertices) |vertex| {
                        const corner = try self.corners.getOrPut(a, vertex);
                        if (!corner.found_existing) corner.value_ptr.* = .{};
                        if (surface) |s| try corner.value_ptr.add(a, s);
                        if (length > 0) corner.value_ptr.shortest = @min(corner.value_ptr.shortest, length);
                        try self.anchors.put(a, file.byId(vertex).?.refIdAt(0).?, {});
                    }
                }
            }
        }
        return self;
    }

    fn readEdge(file: *const IfcFile, id: u64) ?Edge {
        const e = file.byId(id) orelse return null;
        if (!e.isType("IFCEDGECURVE")) return null;
        var self: Edge = undefined;
        for (&self.vertices, &self.points, 0..) |*vertex, *p, i| {
            vertex.* = e.refIdAt(i) orelse return null;
            p.* = vertexPoint(file, vertex.*) orelse return null;
        }
        var curve = file.refAt(e, 2) orelse return null;
        self.same_sense = flag(e, 3) orelse return null;
        self.forward = self.same_sense;
        self.geometry = curve.id;
        if (curve.isType("IFCTRIMMEDCURVE")) {
            if (!(flag(curve, 3) orelse return null)) self.forward = !self.forward;
            curve = file.refAt(curve, 0) orelse return null;
        }
        self.curve = curve.id;
        self.beside = .{};
        self.splines = .{ 0, 0 };
        return self;
    }
};

fn vertexPoint(file: *const IfcFile, id: u64) ?V {
    const vertex = file.byId(id) orelse return null;
    if (!vertex.isType("IFCVERTEXPOINT") or vertex.refIdAt(0) == null) return null;
    return mapping.strictCurvePoint(file, vertex.valueAt(0).?) catch null;
}

pub fn flag(e: Entity, index: usize) ?bool {
    const text = e.enumAt(index) orelse return null;
    if (std.ascii.eqlIgnoreCase(text, ".T.")) return true;
    if (std.ascii.eqlIgnoreCase(text, ".F.")) return false;
    return null;
}

/// The strict reader's allowance between an edge curve and its vertices.
fn endTolerance(edge: Edge) f64 {
    return 1e-7 * @max(1, vec.distance(edge.points[0], edge.points[1]));
}

/// The corrections of one pass. False if the solid must stay as authored.
const Step = struct {
    file: *const IfcFile,
    a: A,
    shape: *Shape,
    limit: f64,
    records: *const std.AutoArrayHashMapUnmanaged(u64, u32),
    texts: *Texts,
    last: *?u64,

    fn corners(self: *Step) !bool {
        // Exporters also merge equal points. A point moves only if all of its
        // vertices do, and to one place.
        const Move = struct { to: V, vertices: usize };
        var moves: std.AutoArrayHashMapUnmanaged(u64, V) = .empty;
        var points: std.AutoHashMapUnmanaged(u64, Move) = .empty;
        for (self.shape.corners.keys(), self.shape.corners.values()) |id, corner| {
            const p = vertexPoint(self.file, id) orelse return false;
            if (corner.misfit(p) <= 1e-7 * @min(1, corner.shortest)) continue;
            const q = corner.settle(p, 1e-9 * @max(1e-3, corner.shortest)) orelse return false;
            if (!(vec.distance(p, q) <= @min(self.limit, max_edge_part * corner.shortest))) return false;
            try moves.put(self.a, id, q);
            const slot = try points.getOrPut(self.a, self.pointOf(id));
            if (!slot.found_existing) slot.value_ptr.* = .{ .to = q, .vertices = 0 };
            if (vec.distance(slot.value_ptr.to, q) <= 1e-9 * @max(1e-3, corner.shortest)) slot.value_ptr.vertices += 1;
        }
        for (moves.keys(), moves.values()) |id, q| {
            const shared = self.pointOf(id);
            var vertices: usize = 0;
            for (self.shape.corners.keys()) |other| vertices += @intFromBool(self.pointOf(other) == shared);
            if (points.get(shared).?.vertices == vertices) {
                try self.putPoint(shared, q);
                continue;
            }
            const new = std.math.add(u64, self.last.* orelse return false, 1) catch return false;
            self.last.* = new;
            try self.putPoint(new, q);
            const text = self.texts.fetchOrderedRemove(new).?.value;
            try self.put(id, "#{d}=IFCVERTEXPOINT(#{d});\n{s}", .{ id, new, text });
        }
        return moves.count() > 0;
    }

    fn pointOf(self: *const Step, vertex: u64) u64 {
        return self.file.byId(vertex).?.refIdAt(0).?;
    }

    /// Trims name points too. Those of a separated vertex follow it.
    fn trims(self: *Step, edge: Edge) !bool {
        if (edge.geometry == edge.curve) return true;
        const trimmed = self.file.byId(edge.geometry) orelse return false;
        const ids = [2]u64{ self.pointOf(edge.vertices[if (edge.same_sense) 0 else 1]), self.pointOf(edge.vertices[if (edge.same_sense) 1 else 0]) };
        var apart = false;
        for (ids, 1..) |id, i| {
            const trim = trimmed.listAt(i) orelse return false;
            if (trim.len != 1) return true;
            const from = self.point(trim[0].value.asRef() orelse return true) orelse return false;
            const gap = vec.distance(from, self.point(id) orelse return false);
            if (!(gap <= self.limit)) return false;
            if (gap > endTolerance(edge)) apart = true;
        }
        if (!apart) return true;
        if (self.uses(edge.geometry) != 1) return false;
        try self.put(edge.geometry, "#{d}=IFCTRIMMEDCURVE(#{d},(#{d}),(#{d}),{s},.CARTESIAN.);", .{ edge.geometry, edge.curve, ids[0], ids[1], trimmed.enumAt(3).? });
        return true;
    }

    fn curves(self: *Step, steps: Steps) !bool {
        for (self.shape.edges.values()) |edge| {
            const curve = self.file.byId(edge.curve) orelse return false;
            if (!try self.trims(edge)) return false;
            if (curve.isType("IFCLINE")) {
                if (!try self.line(edge, curve)) return false;
            } else if (curve.isType("IFCBSPLINECURVEWITHKNOTS") and edge.geometry == edge.curve) {
                if (!try self.spline(edge, curve, steps.untie, false)) return false;
            } else if (steps.rims and (curve.isType("IFCCIRCLE") or curve.isType("IFCELLIPSE"))) {
                for (edge.splines) |surface| if (surface != 0) {
                    if (try self.rim(edge, curve, surface)) break;
                };
            }
        }
        return true;
    }

    /// Two vertices determine a line. Keep its own origin and direction
    /// wherever they already agree with both.
    fn line(self: *Step, edge: Edge, curve: Entity) !bool {
        const origin = mapping.strictCurvePoint(self.file, curve.valueAt(0) orelse return false) catch return false;
        const vector = self.file.refAt(curve, 1) orelse return false;
        if (!vector.isType("IFCVECTOR")) return false;
        const u = mapping.strictPlacementDirection(self.file, vector, 0, 3, @splat(0)) orelse return false;
        const delta = vec.sub(edge.points[1], edge.points[0]);
        const tolerance = endTolerance(edge);
        var off: [2]f64 = undefined;
        for (&off, edge.points) |*d, p| d.* = vec.length(vec.cross(vec.sub(p, origin), u));
        const turned = vec.length(vec.cross(delta, u)) > tolerance;
        if (!turned and off[0] <= tolerance and off[1] <= tolerance) return true;
        if (!(@max(off[0], off[1]) <= self.limit)) return false;
        // A reversed line is a different defect.
        const along = vec.dot(delta, u);
        if (along == 0 or (along > 0) != edge.forward) return false;
        if (self.uses(curve.id) != 1) return false;
        const start = self.pointOf(edge.vertices[0]);
        if (turned) {
            const d = vec.normalize(if (edge.forward) delta else vec.scale(delta, -1)) orelse return false;
            if (self.last.*) |last| {
                // Directions (especially the coordinate axes) and vectors
                // are routinely shared outside a solid. Give this line its
                // own direction and retain the original parameter scale.
                const last_id = std.math.add(u64, last, 2) catch return false;
                const magnitude = (vector.valueAt(1) orelse return false).asReal() orelse return false;
                if (!(magnitude > 0 and std.math.isFinite(magnitude))) return false;
                var out = std.Io.Writer.Allocating.init(self.a);
                const w = &out.writer;
                try w.print("#{d}=IFCLINE(#{d},#{d});\n#{d}=IFCVECTOR(#{d},", .{ curve.id, start, last_id, last_id, last_id - 1 });
                try real(w, magnitude);
                try w.print(");\n#{d}=IFCDIRECTION((", .{last_id - 1});
                for (d, 0..) |x, i| {
                    if (i != 0) try w.writeByte(',');
                    try real(w, x);
                }
                try w.writeAll("));");
                self.last.* = last_id;
                try self.texts.put(self.a, curve.id, out.written());
                return true;
            }
            const direction = vector.refIdAt(0) orelse return false;
            if (self.uses(vector.id) != 1 or self.uses(direction) != 1) return false;
            try self.putCoordinates(direction, "IFCDIRECTION", d);
        }
        if (curve.refIdAt(0) != start) try self.put(curve.id, "#{d}=IFCLINE(#{d},#{d});", .{ curve.id, start, vector.id });
        return true;
    }

    /// Keep the degree, the number of control points and the ends. Fit the other
    /// control points to the curve in which both surfaces meet, next to the
    /// authored one. Only if that is not enough, space the knots to suit it.
    /// To `untie` also gives a point of its own to each control that an exporter
    /// stored on the point of another, which otherwise moves both together.
    fn spline(self: *Step, edge: Edge, entity: Entity, untie: bool, smooth: bool) !bool {
        if (edge.beside.surfaces.items.len == 0 or edge.vertices[0] == edge.vertices[1]) return true;
        const refs = entity.listAt(1) orelse return false;
        if (refs.len < 3 or refs.len > max_controls) return true;
        const curve = nurbs.Curve.read(self.file, self.a, entity) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        const p = curve.basis.degree;
        const authored = curve.basis.knots;
        if (authored[0] != authored[p] or authored[authored.len - 1] != authored[authored.len - 1 - p]) return true;
        const ends = if (edge.forward) edge.vertices else [2]u64{ edge.vertices[1], edge.vertices[0] };
        const end_points = if (edge.forward) edge.points else [2]V{ edge.points[1], edge.points[0] };
        var box = [2]V{ edge.points[0], edge.points[0] };
        for (curve.cartesian.?) |c| for (&box[0], &box[1], c) |*lo, *hi, x| {
            lo.* = @min(lo.*, x);
            hi.* = @max(hi.*, x);
        };
        const size = vec.distance(box[0], box[1]);
        const feature = @min(size, edge.beside.radius() orelse size);
        const tolerance = mapping.sourceTolerance(self.file, &box, feature);
        var worst: f64 = 0;
        const range = curve.basis.domain();
        const places = try self.a.alloc(V, 1025);
        for (places, 0..) |*place, i| {
            const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(places.len - 1));
            place.* = curve.at(range[0] + (range[1] - range[0]) * t).point;
            worst = @max(worst, edge.beside.misfit(place.*));
        }
        const separated = vec.distance(curve.cartesian.?[0], end_points[0]) > endTolerance(edge) or
            vec.distance(curve.cartesian.?[refs.len - 1], end_points[1]) > endTolerance(edge);
        // Leave half of the strict allowance for the samples between these.
        if (worst <= 0.5 * tolerance and !separated and !smooth) return true;

        // One variable for each private point. A point may occur repeatedly.
        const controls = try self.a.dupe(V, curve.cartesian.?);
        controls[0] = end_points[0];
        controls[refs.len - 1] = end_points[1];
        const variable = try self.a.alloc(usize, refs.len);
        var ids: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
        for (refs, variable, 0..) |ref, *v, i| {
            const id = ref.value.asRef() orelse return false;
            if (i == 0 or i + 1 == refs.len or self.shape.anchors.contains(id)) {
                v.* = Fit.fixed;
                continue;
            }
            const slot = try ids.getOrPut(self.a, id);
            v.* = slot.index;
        }
        // Only simple interior knots may slide: others mark an authored joint.
        var simple = self.uses(entity.id) == 1;
        for (authored[p .. authored.len - p - 1], authored[p + 1 .. authored.len - p]) |x, y| simple = simple and x < y;
        const target = 0.4 * tolerance;
        var best = Fit{ .a = self.a, .curve = curve, .authored = places, .meeting = edge.beside, .variable = variable, .controls = controls, .knots = authored, .n = ids.count(), .tolerance = 0.01 * tolerance };
        const tied = best.n < refs.len - 2;
        if (smooth) {
            if (!simple or !tied or best.n == 0) return true;
            // Reparametrizing one trim must not drag controls used by
            // another curve or repurpose an anchored point.
            for (ids.keys(), 0..) |id, i| if (self.uses(id) != std.mem.countScalar(usize, variable, i)) return true;
        }
        if (smooth or best.n == 0) {
            best.left = worst;
        } else if (!try best.refine(target, simple)) return false;
        // The points that the new controls take, in place of the shared ones.
        const names = try self.a.alloc(?u64, refs.len);
        @memset(names, null);
        if ((smooth or (untie and best.left > target)) and tied and self.last.* != null and self.uses(entity.id) == 1) {
            const loose = try self.a.alloc(usize, refs.len);
            for (loose, 0..) |*v, i| v.* = if (i == 0 or i + 1 == refs.len) Fit.fixed else i - 1;
            var fit = best;
            fit.variable = loose;
            fit.even = true;
            fit.controls = try self.a.dupe(V, controls);
            fit.knots = authored;
            if (smooth) {
                const uniform = try self.a.dupe(f64, authored);
                for (p + 1..uniform.len - p - 1) |i| uniform[i] = range[0] + (range[1] - range[0]) * @as(f64, @floatFromInt(i - p)) / @as(f64, @floatFromInt(uniform.len - 2 * p - 1));
                fit.knots = uniform;
                fit.tolerance = 1e-5 * tolerance;
            }
            fit.n = refs.len - 2;
            if (try fit.refine(target, simple) and fit.left < best.left) {
                best = fit;
                for (names[1 .. refs.len - 1], variable[1 .. refs.len - 1], 1..) |*name, v, i| {
                    if (v != Fit.fixed and std.mem.indexOfScalar(usize, variable, v).? == i) continue;
                    name.* = std.math.add(u64, self.last.*.?, 1) catch return false;
                    self.last.* = name.*;
                }
            }
        }
        if (smooth and best.variable.ptr == variable.ptr) return true;
        if (best.n == 0) return true;
        const allowed = if (edge.beside.radius()) |r| @min(self.limit, max_radius_part * r) else self.limit;
        // The authored ends may have moved with their vertices, so the first
        // limit holds for the whole curve and the second for its misfit.
        if (!(best.shift <= self.limit and worst <= allowed and (best.left < worst or separated))) return false;
        for (ids.keys(), 0..) |id, i| {
            try self.putPoint(id, best.controls[std.mem.indexOfScalar(usize, variable, i).?]);
        }
        const respaced = !std.mem.eql(f64, best.knots, authored);
        const untied = best.variable.ptr != variable.ptr;
        if (!respaced and !separated and !untied) return true;
        if (self.uses(entity.id) != 1) return false;
        var text = std.Io.Writer.Allocating.init(self.a);
        const w = &text.writer;
        try w.print("#{d}=IFCBSPLINECURVEWITHKNOTS({d},(", .{ entity.id, p });
        for (refs, 0..) |ref, i| {
            const end: ?usize = if (i == 0) 0 else if (i + 1 == refs.len) 1 else null;
            const moved = if (end) |e| vec.distance(curve.cartesian.?[i], end_points[e]) > endTolerance(edge) else false;
            try w.print("{s}#{d}", .{ if (i == 0) "" else ",", if (moved) self.pointOf(ends[end.?]) else names[i] orelse ref.value.asRef().? });
        }
        try w.print("),{s},{s},{s},(", .{ entity.enumAt(2) orelse ".UNSPECIFIED.", entity.enumAt(3) orelse ".F.", entity.enumAt(4) orelse ".U." });
        const mults = entity.listAt(5).?;
        for (mults, 0..) |m, i| try w.print("{s}{d}", .{ if (i == 0) "" else ",", m.value.integer });
        try w.writeAll("),(");
        var at: usize = 0;
        for (mults, 0..) |m, i| {
            if (i > 0) try w.writeByte(',');
            try real(w, best.knots[at]);
            at += @intCast(m.value.integer);
        }
        try w.writeAll("),.UNSPECIFIED.);");
        for (names, best.controls) |name, c| if (name) |id| {
            try self.putPoint(id, c);
            try w.print("\n{s}", .{self.texts.fetchOrderedRemove(id).?.value});
        };
        try self.texts.put(self.a, entity.id, text.written());
        return true;
    }

    /// Put the boundary of a B-spline surface in place of a conic that only
    /// approximates it. It uses the surface's own control points.
    fn rim(self: *Step, edge: Edge, conic: Entity, surface_id: u64) !bool {
        if (self.uses(edge.geometry) != 1 or edge.vertices[0] == edge.vertices[1]) return false;
        const surface = self.file.byId(surface_id) orelse return false;
        const net = surface.listAt(2) orelse return false;
        const rational = surface.isType("IFCRATIONALBSPLINESURFACEWITHKNOTS");
        const weights = if (rational) surface.listAt(12) orelse return false else null;
        if (net.len < 2 or net.len > max_controls) return false;
        for (0..4) |side| {
            // Two boundaries follow each parameter of the surface.
            const along_u = side < 2;
            const last = side % 2 == 1;
            const width = switch (net[0].value) {
                .list => |row| row.len,
                else => return false,
            };
            if (width < 2 or width > max_controls) return false;
            const count = if (along_u) net.len else width;
            const degree = surface.valueAt(if (along_u) 0 else 1) orelse return false;
            const mults = surface.listAt(if (along_u) 7 else 8) orelse return false;
            const knots = surface.listAt(if (along_u) 9 else 10) orelse return false;
            const across = surface.listAt(if (along_u) 8 else 7) orelse return false;
            const across_degree = surface.valueAt(if (along_u) 1 else 0) orelse return false;
            if (degree != .integer or across_degree != .integer or mults.len < 2 or mults.len != knots.len or across.len < 2) return false;
            // Only a clamped surface ends in its outer control points.
            const clamp = across[if (last) across.len - 1 else 0].value;
            if (clamp != .integer or clamp.integer != across_degree.integer + 1) continue;
            const ids = try self.a.alloc(u64, count);
            const ws = try self.a.alloc(f64, count);
            for (ids, ws, 0..) |*id, *w, i| {
                const r = if (along_u) i else if (last) net.len - 1 else 0;
                const c = if (!along_u) i else if (last) width - 1 else 0;
                id.* = (cell(net, r, c) orelse return false).asRef() orelse return false;
                w.* = if (weights) |list| (cell(list, r, c) orelse return false).asReal() orelse return false else 1;
            }
            const ends = [2]V{ self.point(ids[0]) orelse return false, self.point(ids[count - 1]) orelse return false };
            const tolerance = endTolerance(edge);
            const direct = vec.distance(ends[0], edge.points[0]) <= tolerance and vec.distance(ends[1], edge.points[1]) <= tolerance;
            const opposite = vec.distance(ends[1], edge.points[0]) <= tolerance and vec.distance(ends[0], edge.points[1]) <= tolerance;
            if (direct == opposite) continue;
            // The new curve has no trim. Its own sense is that of the edge.
            const reversed = opposite == edge.same_sense;
            var text = std.Io.Writer.Allocating.init(self.a);
            const w = &text.writer;
            try w.print("#{d}={s}({d},(", .{ edge.geometry, if (rational) "IFCRATIONALBSPLINECURVEWITHKNOTS" else "IFCBSPLINECURVEWITHKNOTS", degree.integer });
            for (0..count) |i| try w.print("{s}#{d}", .{ if (i == 0) "" else ",", ids[if (reversed) count - 1 - i else i] });
            try w.writeAll("),.UNSPECIFIED.,.F.,.F.,(");
            for (0..mults.len) |i| {
                const m = mults[if (reversed) mults.len - 1 - i else i].value;
                if (m != .integer) return false;
                try w.print("{s}{d}", .{ if (i == 0) "" else ",", m.integer });
            }
            try w.writeAll("),(");
            const range = [2]f64{ knots[0].value.asReal() orelse return false, knots[knots.len - 1].value.asReal() orelse return false };
            for (0..knots.len) |i| {
                const k = knots[if (reversed) knots.len - 1 - i else i].value.asReal() orelse return false;
                if (i > 0) try w.writeByte(',');
                try real(w, if (reversed) range[0] + (range[1] - k) else k);
            }
            try w.writeAll("),.UNSPECIFIED.");
            if (rational) {
                try w.writeAll(",(");
                for (0..count) |i| {
                    if (i > 0) try w.writeByte(',');
                    try real(w, ws[if (reversed) count - 1 - i else i]);
                }
                try w.writeByte(')');
            }
            try w.writeAll(");");
            if (!try self.follows(text.written(), edge, conic)) continue;
            try self.texts.put(self.a, edge.geometry, text.written());
            return true;
        }
        return false;
    }

    /// Whether a new spline stays beside the arc of the conic that it replaces.
    fn follows(self: *Step, text: []const u8, edge: Edge, conic: Entity) !bool {
        var source = std.Io.Writer.Allocating.init(self.a);
        try source.writer.print("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n{s}\n", .{text});
        var scanner = Scanner.initFragment(text[std.mem.indexOfScalar(u8, text, '(').?..]);
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        while (try scanner.nextChecked()) |ref| {
            if ((try seen.getOrPut(self.a, ref)).found_existing) continue;
            const row = self.file.rowById(ref) orelse return false;
            try source.writer.print("#{d}=IFCCARTESIANPOINT{s};\n", .{ ref, self.file.sources.items[row] });
        }
        try source.writer.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");
        var file = parser.parseBytes(self.file.allocator, source.written(), "rim.ifc") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        defer file.deinit();
        const curve = nurbs.Curve.read(&file, self.a, file.byId(edge.geometry) orelse return false) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        const placement = self.file.refAt(conic, 0) orelse return false;
        if (!placement.isType("IFCAXIS2PLACEMENT3D")) return false;
        const frame = mapping.strictAxisPlacementTransform(self.file, placement.id) orelse return false;
        const centre = frame.transformPoint(@splat(0));
        const axes = [3]V{ frame.transformVec(.{ 1, 0, 0 }), frame.transformVec(.{ 0, 1, 0 }), frame.transformVec(.{ 0, 0, 1 }) };
        const rx = (conic.valueAt(1) orelse return false).asReal() orelse return false;
        const ry = if (conic.isType("IFCELLIPSE")) (conic.valueAt(2) orelse return false).asReal() orelse return false else rx;
        if (!(rx > 0 and ry > 0 and std.math.isFinite(rx) and std.math.isFinite(ry))) return false;
        const allowed = @min(self.limit, max_radius_part * @min(rx, ry));
        // The conic's parameter must sweep in the sense of the edge, without
        // turning back, so that the spline covers this arc and no other.
        const range = curve.basis.domain();
        const steps = 256;
        var previous: f64 = 0;
        var sweep: f64 = 0;
        for (0..steps + 1) |i| {
            const u = range[0] + (range[1] - range[0]) * @as(f64, @floatFromInt(i)) / steps;
            const d = vec.sub(curve.at(u).point, centre);
            const x = vec.dot(d, axes[0]);
            const y = vec.dot(d, axes[1]);
            const angle = std.math.atan2(y / ry, x / rx);
            const on = [3]f64{ rx * @cos(angle), ry * @sin(angle), 0 };
            if (!(vec.distance(.{ x, y, vec.dot(d, axes[2]) }, on) <= allowed)) return false;
            if (i > 0) {
                var turn = angle - previous;
                if (turn > std.math.pi) turn -= std.math.tau;
                if (turn < -std.math.pi) turn += std.math.tau;
                // The spline runs from the first vertex if the senses agree.
                if (edge.forward != edge.same_sense) turn = -turn;
                if (!(turn > 0)) return false;
                sweep += turn;
            }
            previous = angle;
        }
        return sweep < std.math.tau;
    }

    fn point(self: *const Step, id: u64) ?V {
        return mapping.strictCurvePoint(self.file, .{ .ref_ = id }) catch null;
    }

    fn uses(self: *const Step, id: u64) u32 {
        return self.records.get(id) orelse 0;
    }

    fn put(self: *Step, id: u64, comptime format: []const u8, args: anytype) !void {
        try self.texts.put(self.a, id, try std.fmt.allocPrint(self.a, format, args));
    }

    fn putPoint(self: *Step, id: u64, p: V) !void {
        try self.putCoordinates(id, "IFCCARTESIANPOINT", p);
    }

    fn putCoordinates(self: *Step, id: u64, name: []const u8, p: V) !void {
        var text = std.Io.Writer.Allocating.init(self.a);
        try text.writer.print("#{d}={s}((", .{ id, name });
        for (p, 0..) |x, i| {
            if (i > 0) try text.writer.writeByte(',');
            try real(&text.writer, x);
        }
        try text.writer.writeAll("));");
        try self.texts.put(self.a, id, text.written());
    }
};

/// A least-squares spline through the meeting curve of two surfaces.
const Fit = struct {
    const fixed = std.math.maxInt(usize);
    const per_span = 8;

    a: A,
    curve: nurbs.Curve,
    authored: []const V,
    meeting: Meeting,
    /// The unknown of each control point, or `fixed`.
    variable: []const usize,
    controls: []V,
    knots: []const f64,
    n: usize,
    tolerance: f64,
    /// Travel the authored curve at an even speed. It rests where controls
    /// coincide, and separate ones would turn back there.
    even: bool = false,
    /// Largest distances from the authored curve and from the surfaces.
    shift: f64 = 0,
    left: f64 = 0,
    /// Largest distance from the meeting curve in each knot span.
    errors: []f64 = &.{},

    /// Solve, and slide the knots for as long as the fit misses `target`.
    fn refine(self: *Fit, target: f64, slide: bool) !bool {
        if (!try self.solve()) return false;
        if (!slide) return true;
        var fit = self.*;
        for (0..max_knot_rounds) |_| {
            if (self.left <= target) break;
            fit.knots = try fit.respaced();
            fit.controls = try self.a.dupe(V, fit.controls);
            if (!try fit.solve()) break;
            if (fit.left < self.left) self.* = fit;
        }
        return true;
    }

    fn solve(self: *Fit) !bool {
        const p = self.curve.basis.degree;
        const basis = nurbs.Basis.init(p, self.knots) catch return false;
        var params: std.ArrayListUnmanaged(f64) = .empty;
        var spans = basis.spans();
        while (spans.next()) |span| for (0..per_span) |i| {
            try params.append(self.a, span[0] + (span[1] - span[0]) * @as(f64, @floatFromInt(i)) / per_span);
        };
        try params.append(self.a, basis.domain()[1]);
        const n = self.n;
        const rows = try self.a.alloc([nurbs.max_degree + 1]f64, params.items.len);
        const firsts = try self.a.alloc(usize, params.items.len);
        const targets = try self.a.alloc(V, params.items.len);
        const normal = try self.a.alloc(f64, n * n);
        @memset(normal, 0);
        const range = basis.domain();
        var walk = Walk{};
        if (self.even) for (self.authored[0 .. self.authored.len - 1], self.authored[1..]) |a, b| {
            walk.total += vec.distance(a, b);
        };
        for (params.items, rows, firsts, targets) |u, *row, *first, *target| {
            const span = basis.find(u);
            first.* = span - p;
            blend(self.knots, p, span, u, row);
            target.* = self.meeting.settle(if (self.even) walk.along(self.authored, (u - range[0]) / (range[1] - range[0])) else self.curve.at(u).point, self.tolerance) orelse return false;
            for (row[0 .. p + 1], self.variable[first.*..][0 .. p + 1]) |x, i| if (i != fixed) {
                for (row[0 .. p + 1], self.variable[first.*..][0 .. p + 1]) |y, j| if (j != fixed) {
                    normal[i * n + j] += x * y;
                };
            };
        }
        if (!factor(normal, n)) return false;
        const rhs = try self.a.alloc(V, n);
        // Each round lets the samples slide along the meeting curve.
        for (0..8) |round| {
            @memset(rhs, @splat(0));
            for (rows, firsts, targets) |row, first, *target| {
                if (round > 0) target.* = self.meeting.settle(evaluate(self.controls, row[0 .. p + 1], first), self.tolerance) orelse return false;
                var rest = target.*;
                for (row[0 .. p + 1], self.variable[first..][0 .. p + 1], self.controls[first..][0 .. p + 1]) |x, i, c| {
                    if (i == fixed) rest = vec.sub(rest, vec.scale(c, x));
                }
                for (row[0 .. p + 1], self.variable[first..][0 .. p + 1]) |x, i| {
                    if (i != fixed) rhs[i] = vec.add(rhs[i], vec.scale(rest, x));
                }
            }
            substitute(normal, n, rhs);
            for (self.controls, self.variable) |*c, i| if (i != fixed) {
                c.* = rhs[i];
            };
        }
        self.shift = 0;
        self.left = 0;
        self.errors = try self.a.alloc(f64, (params.items.len - 1) / per_span);
        @memset(self.errors, 0);
        for (rows, firsts, 0..) |row, first, i| {
            const at = evaluate(self.controls, row[0 .. p + 1], first);
            const misfit = self.meeting.misfit(at);
            self.shift = @max(self.shift, self.nearest(at));
            self.left = @max(self.left, misfit);
            const span = @min(i / per_span, self.errors.len - 1);
            self.errors[span] = @max(self.errors[span], misfit);
        }
        return std.math.isFinite(self.shift) and std.math.isFinite(self.left);
    }

    /// Parameters arrive in order. Walk the source polyline once per
    /// solve, skipping coincident samples without dividing by zero.
    const Walk = struct {
        total: f64 = 0,
        offset: f64 = 0,
        index: usize = 0,

        fn along(self: *Walk, points: []const V, part: f64) V {
            const distance = part * self.total;
            while (self.index + 1 < points.len) : (self.index += 1) {
                const a = points[self.index];
                const b = points[self.index + 1];
                const length = vec.distance(a, b);
                if (distance < self.offset + length) return vec.add(a, vec.scale(vec.sub(b, a), (distance - self.offset) / length));
                self.offset += length;
            }
            return points[points.len - 1];
        }
    };

    /// Distance to the authored curve, as a dense polyline.
    fn nearest(self: *const Fit, p: V) f64 {
        var least = std.math.inf(f64);
        for (self.authored[0 .. self.authored.len - 1], self.authored[1..]) |a, b| {
            const d = vec.sub(b, a);
            const t = std.math.clamp(vec.dot(vec.sub(p, a), d) / @max(vec.dot(d, d), std.math.floatMin(f64)), 0, 1);
            least = @min(least, vec.distance(p, vec.add(a, vec.scale(d, t))));
        }
        return least;
    }

    /// Knots that share the error of this fit evenly between their spans. It
    /// grows with the power degree + 1 of the length of a span.
    fn respaced(self: *const Fit) ![]f64 {
        const p = self.curve.basis.degree;
        const count = self.errors.len;
        const breaks = self.knots[p..][0 .. count + 1];
        const shares = try self.a.alloc(f64, count);
        var total: f64 = 0;
        for (shares, self.errors) |*share, e| {
            share.* = std.math.pow(f64, @max(e, 0.01 * self.left), 1 / @as(f64, @floatFromInt(p + 1)));
            total += share.*;
        }
        const knots = try self.a.dupe(f64, self.knots);
        var span: usize = 0;
        var before: f64 = 0;
        for (1..count) |i| {
            const want = total * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(count));
            while (span + 1 < count and before + shares[span] < want) : (span += 1) before += shares[span];
            const ideal = breaks[span] + (breaks[span + 1] - breaks[span]) * @min(1, (want - before) / shares[span]);
            // Half steps keep the spacing from oscillating.
            knots[p + i] = 0.5 * (breaks[i] + ideal);
        }
        return knots;
    }
};

fn cell(rows: anytype, r: usize, c: usize) ?@TypeOf(rows[0].value) {
    if (r >= rows.len) return null;
    return switch (rows[r].value) {
        .list => |row| if (c < row.len) row[c].value else null,
        else => null,
    };
}

/// A STEP real: always a decimal point, and every digit of the value.
pub fn real(w: *std.Io.Writer, x: f64) !void {
    var buffer: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{d}", .{if (x == 0) 0 else x}) catch return error.WriteFailed;
    try w.writeAll(text);
    if (std.mem.indexOfScalar(u8, text, '.') == null) try w.writeByte('.');
}

/// Values at u of the degree + 1 basis functions of one knot span.
fn blend(knots: []const f64, degree: usize, span: usize, u: f64, out: []f64) void {
    out[0] = 1;
    for (1..degree + 1) |j| {
        var saved: f64 = 0;
        for (0..j) |r| {
            const right = knots[span + r + 1];
            const left = knots[span + 1 + r - j];
            const t = out[r] / (right - left);
            out[r] = saved + (right - u) * t;
            saved = (u - left) * t;
        }
        out[j] = saved;
    }
}

fn evaluate(controls: []const V, row: []const f64, first: usize) V {
    var p: V = @splat(0);
    for (row, controls[first..][0..row.len]) |x, c| p = vec.add(p, vec.scale(c, x));
    return p;
}

/// Cholesky factor in place. False unless the matrix is well conditioned.
fn factor(m: []f64, n: usize) bool {
    var largest: f64 = 0;
    for (0..n) |i| largest = @max(largest, m[i * n + i]);
    for (0..n) |i| for (0..i + 1) |j| {
        var sum = m[i * n + j];
        for (0..j) |k| sum -= m[i * n + k] * m[j * n + k];
        if (i != j) {
            m[i * n + j] = sum / m[j * n + j];
        } else {
            if (!(sum > 1e-9 * largest)) return false;
            m[i * n + i] = @sqrt(sum);
        }
    };
    return true;
}

fn substitute(m: []const f64, n: usize, x: []V) void {
    for (0..n) |i| {
        for (0..i) |k| x[i] = vec.sub(x[i], vec.scale(x[k], m[i * n + k]));
        x[i] = vec.scale(x[i], 1 / m[i * n + i]);
    }
    var i = n;
    while (i > 0) {
        i -= 1;
        for (i + 1..n) |k| x[i] = vec.sub(x[i], vec.scale(x[k], m[k * n + i]));
        x[i] = vec.scale(x[i], 1 / m[i * n + i]);
    }
}

fn testDocument(comptime unit: []const u8, comptime lines: []const []const u8) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC4", lines ++ &[_][]const u8{
        "#900=IFCSIUNIT(*,.LENGTHUNIT.," ++ unit ++ ",.METRE.);",
        "#901=IFCUNITASSIGNMENT((#900));",
        "#902=IFCPROJECT('0000000000000000000001',$,$,$,$,$,$,$,#901);",
    });
}

/// The patches of a document, and that document with them applied.
const TestRepair = struct {
    arena: std.heap.ArenaAllocator,
    patches: std.ArrayList(Patch) = .empty,
    last: u64 = 950,
    source: []const u8 = "",

    fn run(source: []const u8, ids: bool) !TestRepair {
        var self = TestRepair{ .arena = .init(std.testing.allocator) };
        errdefer self.arena.deinit();
        var file = try parser.parseBytes(std.testing.allocator, source, "source.ifc");
        defer file.deinit();
        const a = self.arena.allocator();
        try collect(&file, a, &self.patches, if (ids) &self.last else null, try @import("repair_patch.zig").references(&file, a, null));
        var out = std.Io.Writer.Allocating.init(a);
        var lines = std.mem.splitScalar(u8, source, '\n');
        lines: while (lines.next()) |line| {
            for (self.patches.items) |patch| {
                const head = try std.fmt.allocPrint(a, "#{d}=", .{patch.id});
                try std.testing.expect(std.mem.startsWith(u8, patch.replacement, head));
                if (!std.mem.startsWith(u8, line, head)) continue;
                try out.writer.print("{s}\n", .{patch.replacement});
                continue :lines;
            }
            try out.writer.print("{s}\n", .{line});
        }
        self.source = out.written();
        return self;
    }

    fn volume(self: *TestRepair, solid: u64) !f64 {
        var file = try parser.parseBytes(std.testing.allocator, self.source, "repaired.ifc");
        defer file.deinit();
        var work: Work = .{};
        const quality: Quality = .{ .chord_error = 1e-4, .max_angle = 0.03, .max_segments = 4096 };
        const mesh = (try mapping.advanced_brep.collect(&file, self.arena.allocator(), file.byId(solid).?, .identity(), quality, &work)).?;
        var sum: f64 = 0;
        for (mesh.tris) |t| sum += vec.dot(mesh.verts[t[0]], vec.cross(mesh.verts[t[1]], mesh.verts[t[2]])) / 6;
        // A second pass has nothing left to do.
        var again = try run(self.source, true);
        defer again.arena.deinit();
        try std.testing.expectEqual(0, again.patches.items.len);
        return sum;
    }
};

const annulus = @embedFile("../testing/advanced_annulus.ifc.txt");

test "vertices stored on one shared point separate onto their own surfaces" {
    // Radius 4, bore radius 3 and height 7. The bore's upper rim is stored on
    // the outer one.
    var repair = try TestRepair.run(comptime testDocument(".MICRO.", &.{annulus}), true);
    defer repair.arena.deinit();
    try std.testing.expect(repair.patches.items.len > 0);
    try std.testing.expect(repair.last > 950);
    try std.testing.expectApproxEqAbs(@as(f64, 49 * std.math.pi), try repair.volume(109), 0.05);
    // The outer rim keeps its points, and no surface changes.
    for (repair.patches.items) |patch| {
        for ([_]u64{ 8, 9, 28, 29 }) |id| try std.testing.expect(patch.id != id);
        try std.testing.expect(std.mem.indexOf(u8, patch.replacement, "SURFACE") == null);
        try std.testing.expect(std.mem.indexOf(u8, patch.replacement, "IFCPLANE") == null);
    }
}

test "a solid stays as authored without new IDs, beyond the limit or when it is shared" {
    inline for (.{
        .{ comptime testDocument(".MICRO.", &.{annulus}), false },
        // One metre between the rims is a design, not a rounding.
        .{ comptime testDocument("$", &.{annulus}), true },
        // Another record draws from the bore's vertices.
        .{ comptime testDocument(".MICRO.", &.{ annulus, "#910=IFCFOO((#17,#18,#37,#38));" }), true },
    }) |case| {
        var repair = try TestRepair.run(case[0], case[1]);
        defer repair.arena.deinit();
        try std.testing.expectEqual(0, repair.patches.items.len);
        try std.testing.expectEqual(950, repair.last);
    }
}

// A truncated cone whose two B-spline sides end in a cubic half turn. That is
// up to 1.9% of the radius away from the circles of its caps.
const cone = [_][]const u8{
    "#1=IFCCARTESIANPOINT((1.,0.,0.));",
    "#2=IFCCARTESIANPOINT((-1.,0.,0.));",
    "#3=IFCCARTESIANPOINT((0.5,0.,1.));",
    "#4=IFCCARTESIANPOINT((-0.5,0.,1.));",
    "#5=IFCVERTEXPOINT(#1);",
    "#6=IFCVERTEXPOINT(#2);",
    "#7=IFCVERTEXPOINT(#3);",
    "#8=IFCVERTEXPOINT(#4);",
    "#9=IFCDIRECTION((0.,0.,1.));",
    "#10=IFCDIRECTION((1.,0.,0.));",
    "#11=IFCCARTESIANPOINT((0.,0.,0.));",
    "#12=IFCCARTESIANPOINT((0.,0.,1.));",
    "#13=IFCAXIS2PLACEMENT3D(#11,#9,#10);",
    "#14=IFCAXIS2PLACEMENT3D(#12,#9,#10);",
    "#15=IFCCIRCLE(#13,1.);",
    "#16=IFCCIRCLE(#14,0.5);",
    "#21=IFCTRIMMEDCURVE(#15,(#1),(#2),.T.,.CARTESIAN.);",
    "#22=IFCTRIMMEDCURVE(#15,(#2),(#1),.T.,.CARTESIAN.);",
    "#23=IFCTRIMMEDCURVE(#16,(#3),(#4),.T.,.CARTESIAN.);",
    "#24=IFCTRIMMEDCURVE(#16,(#4),(#3),.T.,.CARTESIAN.);",
    "#25=IFCDIRECTION((-0.5,0.,1.));",
    "#26=IFCDIRECTION((0.5,0.,1.));",
    "#27=IFCVECTOR(#25,1.);",
    "#28=IFCVECTOR(#26,1.);",
    "#29=IFCLINE(#1,#27);",
    "#30=IFCLINE(#2,#28);",
    "#31=IFCEDGECURVE(#5,#6,#21,.T.);",
    "#32=IFCEDGECURVE(#6,#5,#22,.T.);",
    "#33=IFCEDGECURVE(#7,#8,#23,.T.);",
    "#34=IFCEDGECURVE(#8,#7,#24,.T.);",
    "#35=IFCEDGECURVE(#5,#7,#29,.T.);",
    "#36=IFCEDGECURVE(#6,#8,#30,.T.);",
    "#41=IFCCARTESIANPOINT((1.,1.3333333333333333,0.));",
    "#42=IFCCARTESIANPOINT((0.5,0.6666666666666666,1.));",
    "#43=IFCCARTESIANPOINT((-1.,1.3333333333333333,0.));",
    "#44=IFCCARTESIANPOINT((-0.5,0.6666666666666666,1.));",
    "#45=IFCCARTESIANPOINT((-1.,-1.3333333333333333,0.));",
    "#46=IFCCARTESIANPOINT((-0.5,-0.6666666666666666,1.));",
    "#47=IFCCARTESIANPOINT((1.,-1.3333333333333333,0.));",
    "#48=IFCCARTESIANPOINT((0.5,-0.6666666666666666,1.));",
    "#50=IFCPLANE(#13);",
    "#51=IFCPLANE(#14);",
    "#52=IFCBSPLINESURFACEWITHKNOTS(3,1,((#1,#3),(#41,#42),(#43,#44),(#2,#4)),.RULED_SURF.,.F.,.F.,.F.,(4,4),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.);",
    "#53=IFCBSPLINESURFACEWITHKNOTS(3,1,((#2,#4),(#45,#46),(#47,#48),(#1,#3)),.RULED_SURF.,.F.,.F.,.F.,(4,4),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.);",
    "#61=IFCORIENTEDEDGE(*,*,#32,.F.);",
    "#62=IFCORIENTEDEDGE(*,*,#31,.F.);",
    "#63=IFCEDGELOOP((#61,#62));",
    "#64=IFCFACEOUTERBOUND(#63,.T.);",
    "#65=IFCADVANCEDFACE((#64),#50,.F.);",
    "#66=IFCORIENTEDEDGE(*,*,#33,.T.);",
    "#67=IFCORIENTEDEDGE(*,*,#34,.T.);",
    "#68=IFCEDGELOOP((#66,#67));",
    "#69=IFCFACEOUTERBOUND(#68,.T.);",
    "#70=IFCADVANCEDFACE((#69),#51,.T.);",
    "#71=IFCORIENTEDEDGE(*,*,#31,.T.);",
    "#72=IFCORIENTEDEDGE(*,*,#36,.T.);",
    "#73=IFCORIENTEDEDGE(*,*,#33,.F.);",
    "#74=IFCORIENTEDEDGE(*,*,#35,.F.);",
    "#75=IFCEDGELOOP((#71,#72,#73,#74));",
    "#76=IFCFACEOUTERBOUND(#75,.T.);",
    "#77=IFCADVANCEDFACE((#76),#52,.T.);",
    "#78=IFCORIENTEDEDGE(*,*,#32,.T.);",
    "#79=IFCORIENTEDEDGE(*,*,#35,.T.);",
    "#80=IFCORIENTEDEDGE(*,*,#34,.F.);",
    "#81=IFCORIENTEDEDGE(*,*,#36,.F.);",
    "#82=IFCEDGELOOP((#78,#79,#80,#81));",
    "#83=IFCFACEOUTERBOUND(#82,.T.);",
    "#84=IFCADVANCEDFACE((#83),#53,.T.);",
    "#85=IFCCLOSEDSHELL((#65,#70,#77,#84));",
    "#86=IFCADVANCEDBREP(#85);",
};

test "circles that miss a B-spline side become its own rims" {
    var repair = try TestRepair.run(comptime testDocument(".MICRO.", &cone), false);
    defer repair.arena.deinit();
    try std.testing.expectEqual(4, repair.patches.items.len);
    for (repair.patches.items) |patch| {
        try std.testing.expect(patch.id >= 21 and patch.id <= 24);
        try std.testing.expect(std.mem.indexOf(u8, patch.replacement, "=IFCBSPLINECURVEWITHKNOTS(3,(") != null);
    }
    // The area below the half turn is 8/5 at radius 1, and scales with z.
    try std.testing.expectApproxEqAbs(@as(f64, 3.2 * 7.0 / 12.0), try repair.volume(86), 1e-2);
    // The same distance in metres is no rounding.
    var large = try TestRepair.run(comptime testDocument("$", &cone), false);
    defer large.arena.deinit();
    try std.testing.expectEqual(0, large.patches.items.len);
}

test "a fitted spline keeps its ends and settles on both surfaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const normal = vec.normalize(.{ -0.5, 0, 1 }).?;
    var meeting = Meeting{};
    try meeting.add(a, .{ .id = 1, .origin = @splat(0), .axis = .{ 0, 0, 1 }, .radius = 1 });
    try meeting.add(a, .{ .id = 2, .origin = @splat(0), .axis = normal, .radius = null });
    // A quarter turn of the ellipse in which both meet, sampled as controls.
    const knots = [_]f64{ 0, 0, 0, 0, 0.1, 0.2, 0.3, 0.6, 1, 1, 1, 1 };
    var controls: [8]V = undefined;
    var net: [8][4]f64 = undefined;
    var variable: [8]usize = undefined;
    for (&controls, &variable, 0..) |*c, *v, i| {
        const angle = (knots[i + 1] + knots[i + 2] + knots[i + 3]) / 3 * std.math.pi / 2.0;
        c.* = .{ @cos(angle), @sin(angle), 0.5 * @cos(angle) };
        v.* = if (i == 0 or i == 7) Fit.fixed else i - 1;
    }
    for (&net, controls) |*h, c| h.* = .{ c[0] - controls[0][0], c[1] - controls[0][1], c[2] - controls[0][2], 1 };
    const curve = nurbs.Curve{ .basis = try .init(3, &knots), .net = &net, .cartesian = &controls };
    var places: [257]V = undefined;
    var worst: f64 = 0;
    for (&places, 0..) |*p, i| {
        p.* = curve.at(@as(f64, @floatFromInt(i)) / 256).point;
        worst = @max(worst, meeting.misfit(p.*));
    }
    try std.testing.expect(worst > 1e-2);
    var fit = Fit{ .a = a, .curve = curve, .authored = &places, .meeting = meeting, .variable = &variable, .controls = try a.dupe(V, &controls), .knots = try a.dupe(f64, &knots), .n = 6, .tolerance = 1e-10 };
    try std.testing.expect(try fit.solve());
    try std.testing.expectEqual(controls[0], fit.controls[0]);
    try std.testing.expectEqual(controls[7], fit.controls[7]);
    try std.testing.expect(fit.left < worst / 100 and fit.shift < 1.1 * worst);
    const before = fit.left;
    for (0..6) |_| {
        fit.knots = try fit.respaced();
        try std.testing.expect(try fit.solve());
    }
    try std.testing.expect(fit.left < before);
}

test "separate controls that shared a point neither miss the surfaces nor turn back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var meeting = Meeting{};
    try meeting.add(a, .{ .id = 1, .origin = @splat(0), .axis = .{ 0, 0, 1 }, .radius = 1 });
    // Half a turn whose two outer controls at each end coincide.
    const knots = [_]f64{ 0, 0, 0, 0 } ++ [_]f64{ 1, 2, 3, 4, 5, 6, 7, 8 } ++ [_]f64{ 9, 9, 9, 9 };
    var controls: [12]V = undefined;
    var net: [12][4]f64 = undefined;
    var variable: [12]usize = undefined;
    for (&controls, &variable, 0..) |*c, *v, i| {
        const angle = @as(f64, @floatFromInt(std.math.clamp(i, 1, 10) - 1)) / 9 * std.math.pi;
        c.* = .{ @cos(angle), @sin(angle), 0 };
        v.* = if (i == 0 or i == 11) Fit.fixed else i - 1;
    }
    for (&net, controls) |*h, c| h.* = .{ c[0] - controls[0][0], c[1] - controls[0][1], c[2] - controls[0][2], 1 };
    const curve = nurbs.Curve{ .basis = try .init(3, &knots), .net = &net, .cartesian = &controls };
    var places: [1025]V = undefined;
    for (&places, 0..) |*p, i| p.* = curve.at(9 * @as(f64, @floatFromInt(i)) / 1024).point;
    var fit = Fit{ .a = a, .curve = curve, .authored = &places, .meeting = meeting, .variable = &variable, .controls = try a.dupe(V, &controls), .knots = &knots, .n = 10, .tolerance = 1e-10, .even = true };
    try std.testing.expect(try fit.solve());
    try std.testing.expect(fit.left < 1e-3);
    for (&net, fit.controls) |*h, c| h.* = .{ c[0] - controls[0][0], c[1] - controls[0][1], c[2] - controls[0][2], 1 };
    const fitted = nurbs.Curve{ .basis = try .init(3, &knots), .net = &net, .cartesian = fit.controls };
    var previous: f64 = -1e-12;
    for (0..1025) |i| {
        const p = fitted.at(9 * @as(f64, @floatFromInt(i)) / 1024).point;
        const angle = @abs(std.math.atan2(p[1], p[0]));
        try std.testing.expect(angle > previous);
        previous = angle;
    }
}

test "STEP reals keep a decimal point and every digit" {
    var buffer: [64]u8 = undefined;
    inline for (.{ .{ 2.0, "2." }, .{ -0.0, "0." }, .{ 1e-7, "0.0000001" }, .{ 0.1, "0.1" } }) |case| {
        var w = std.Io.Writer.fixed(&buffer);
        try real(&w, case[0]);
        try std.testing.expectEqualStrings(case[1], w.buffered());
    }
}

test "repair-geometry gives a misaligned line a private direction" {
    const source = comptime testDocument("$", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCVECTOR(#1,0.3048);",
        "#3=IFCCARTESIANPOINT((0.,0.,0.));",
        "#4=IFCCARTESIANPOINT((4.E-6,0.,0.038));",
        "#5=IFCVERTEXPOINT(#3);#6=IFCVERTEXPOINT(#4);",
        "#7=IFCLINE(#3,#2);#8=IFCEDGECURVE(#5,#6,#7,.T.);",
        "#9=IFCAXIS2PLACEMENT3D(#3,#1,$);",
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try parser.parseBytes(a, source, "line.ifc");
    defer file.deinit();
    var texts: Texts = .empty;
    var records: std.AutoArrayHashMapUnmanaged(u64, u32) = .empty;
    try records.put(a, 7, 1);
    var shape: Shape = .{};
    var last: ?u64 = 950;
    var step = Step{ .file = &file, .a = a, .shape = &shape, .limit = 1e-3, .records = &records, .texts = &texts, .last = &last };
    const edge = Shape.readEdge(&file, 8).?;
    try std.testing.expect(try step.line(edge, file.byId(7).?));
    try std.testing.expectEqual(1, texts.count());
    try std.testing.expectEqual(952, last.?);
    try std.testing.expect(std.mem.startsWith(u8, texts.get(7).?, "#7=IFCLINE(#3,#952);\n#952=IFCVECTOR(#951,0.3048);\n#951=IFCDIRECTION(("));
}

test "repair makes verified window loops explicit and leaves referenced faces intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var w = @import("../testing/brep_writer.zig").Writer{ .a = arena.allocator() };
    const solid = try @import("advanced_brep_test.zig").windowedPipe(&w, true);
    const unit = try w.put("IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.)", .{});
    const units_id = try w.put("IFCUNITASSIGNMENT((#{d}))", .{unit});
    _ = try w.put("IFCPROJECT('0000000000000000000001',$,$,$,$,$,$,$,#{d})", .{units_id});
    var file = try w.parse();
    defer file.deinit();
    const shell = file.refAt(file.byId(solid).?, 0).?;
    try std.testing.expectEqual(10, shell.listAt(0).?.len);
    const extra = shell.listAt(0).?[1].value.asRef().?;
    var fixed = try TestRepair.run(file.source, false);
    defer fixed.arena.deinit();
    try std.testing.expectEqual(7, fixed.patches.items.len);
    try std.testing.expectApproxEqAbs(12 * std.math.pi - 2.4, try fixed.volume(solid), 0.02);
    var after = try parser.parseBytes(w.a, fixed.source, "joined.ifc");
    defer after.deinit();
    const faces = after.byId(shell.id).?.listAt(0).?;
    try std.testing.expectEqual(8, faces.len);
    for (faces[0..2]) |ref| {
        const bounds = after.byId(ref.value.asRef().?).?.listAt(0).?;
        try std.testing.expectEqual(2, bounds.len);
        for (bounds, 0..) |arg, i| {
            const b = mapping.faceBoundAt(&after, arg.value.asRef().?).?;
            try std.testing.expect(b.forward and b.outer == (i == 0));
        }
    }
    _ = try w.put("IFCSTYLEDITEM(#{d},(),$)", .{extra});
    var shared = try w.parse();
    defer shared.deinit();
    var skipped = try TestRepair.run(shared.source, true);
    defer skipped.arena.deinit();
    try std.testing.expectEqual(0, skipped.patches.items.len);
}

test "repair leaves descendants of a shared shell alone through the full writer" {
    const src = comptime testDocument(".MICRO.", &.{ annulus, "#110=IFCADVANCEDBREP(#108);" });
    var file = try parser.parseBytes(std.testing.allocator, src, "shared.ifc");
    defer file.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    const result = try @import("repair_faces.zig").rewrite(&file, &out.writer, true);
    try std.testing.expectEqual(0, result.advanced_records);
    try std.testing.expectEqualStrings(src, out.written());
}

test "repair walks across stationary sections of a trim" {
    const pts = [_]V{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 1, 3 }, .{ 0, 1, 3 } };
    var walk = Fit.Walk{ .total = 4 };
    try std.testing.expectEqual(pts[0], walk.along(&pts, 0));
    try std.testing.expectEqual(pts[2], walk.along(&pts, 0.25));
    try std.testing.expectEqual(V{ 0, 1, 1 }, walk.along(&pts, 0.5));
    try std.testing.expectEqual(pts[5], walk.along(&pts, 1));
}
