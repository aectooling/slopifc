//! Columnar extrusion and revolution of centered parametric profiles and
//! polyline outlines with voids.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const c = cold_host.construct;
const edit = c.edit;
const IfcFile = cold_host.parser.IfcFile;
const revolution_limits = cold_host.geom_revolution_limits;
const units = cold_host.units;
const Scanner = cold_host.ref_scan.Scanner;
const rings = cold_host.profile_rings;

/// `polyline` takes its outline and voids from the ring columns.
pub const ProfileKind = enum(u8) { rectangle, circle, i_shape, polyline, circle_hollow, rectangle_hollow };
pub const SweepKind = enum(u8) { extrusion, revolution };
// A conservative builder floor, stricter than the reader's positive-angle
// rule. Near-zero sweeps leave thin triangles that strict render checks can
// refuse once placed. Lower it only with new strict preparation evidence.
const min_revolution_angle: f64 = 0.001;

// Revolution axes must clear the profile by the larger of these two values.
// The reader samples revolutions with a chord of 0.1 project length units, so
// triangles beside the axis narrow with the clearance, with finer units and
// with the profile's distance from the axis. Tangent and near-tangent profiles
// make them arbitrarily thin, and strict preparation without rebasing then
// refuses their binary32 placement. Measured with rectangles, circles and
// I-shapes up to 5 m, quarter and full turns, metre and millimetre projects,
// direct and mapped products, and placements up to 30 m from the origin, the
// largest failing clearance was 5 mm in metres and 0.2 m in millimetres for a
// 5 m profile. Both values cover every measured case with room to spare.
// The margin covers only these near-axis failures. Small profiles far from
// their axis or from the origin can still fail strict preparation, a reader
// limit tracked in the M3 follow-ups of docs/plans/ifc-write-edit.md. The
// 50 mm floor refuses small-bore elbows (about DN15 to DN50 at 1.5D); revisit
// it after that reader fix.
const min_axis_clearance_metres: f64 = 0.05;
const min_axis_clearance_ratio: f64 = 0.1;

pub const Columns = struct {
    profile_kinds: []const ProfileKind,
    /// Rectangle: width, height. Circle: radius. I-shape: width, depth,
    /// web thickness, flange thickness. Polyline: none. Unused lanes must be
    /// zero.
    profile_parameters: []const [4]f64,
    placements: c.FrameColumns,
    kinds: []const SweepKind,
    directions: []const c.Vec3,
    /// Per-row revolution axis origins. Must be in the local XY plane.
    /// May be absent when every row is an extrusion. The axis must clear the
    /// profile by at least 50 mm, converted to project length units, or a
    /// tenth of the profile's half-width toward the axis, whichever is larger.
    /// A polyline's clearance and half-width come from its outline vertices.
    /// The clearance must also cover the rounding of the axis origin's
    /// distance from the profile, about 16 machine epsilons of that distance,
    /// so a far origin cannot round a crossing axis clear.
    axis_origins: []const c.Vec3 = &.{},
    /// Extrusion depth in project length units or positive revolution angle
    /// in project plane-angle units (radians with the bootstrap units).
    /// Revolutions require at least 0.001 rad after conversion.
    depths_or_angles: []const f64,
    /// Polyline profiles. `ring_points` holds the 2D vertices of every ring
    /// in the profile's local XY plane. `ring_offsets` slices them into rings
    /// and `profile_ring_offsets` slices the rings into one range per row.
    /// Both offset columns include a terminal offset. A polyline row's first
    /// ring is its outer outline and any further rings are voids; other rows
    /// take an empty range. All three columns may be absent when no row is a
    /// polyline. Rings list distinct vertices in either winding; a final
    /// vertex exactly equal to the first is ignored. The builder writes the
    /// outline counter-clockwise and voids clockwise, each from its least
    /// vertex (least x, then least y) and closed by repeating that vertex.
    /// Only extrusions take voids; see `profile_rings.zig` for the topology
    /// rules and point bounds.
    ring_points: []const rings.Point = &.{},
    ring_offsets: []const u64 = &.{},
    profile_ring_offsets: []const u64 = &.{},
};

fn profileKey(kind: ProfileKind, parameters: [4]f64, position: u64) !c.Key {
    try c.finite(&parameters);
    const width: usize = switch (kind) {
        .rectangle, .circle_hollow => 2,
        .circle => 1,
        .rectangle_hollow => 3,
        .i_shape => 4,
        .polyline => unreachable,
    };
    for (parameters[0..width]) |value| if (value <= 0) return error.InvalidProfileParameters;
    for (parameters[width..]) |value| if (value != 0) return error.InvalidProfileParameters;
    if (kind == .i_shape and (parameters[2] >= parameters[0] or parameters[3] >= parameters[1] / 2))
        return error.InvalidProfileParameters;
    if (kind == .circle_hollow and parameters[1] >= parameters[0])
        return error.InvalidProfileParameters;
    if (kind == .rectangle_hollow and (parameters[2] >= parameters[0] / 2 or parameters[2] >= parameters[1] / 2))
        return error.InvalidProfileParameters;
    var key = c.Key.reals(switch (kind) {
        .rectangle => .rectangle,
        .circle => .circle,
        .i_shape => .i_shape,
        .circle_hollow => .circle_hollow,
        .rectangle_hollow => .rectangle_hollow,
        .polyline => unreachable,
    }, parameters[0..width]);
    key.values[4] = position;
    return key;
}

const Row = struct { profile: u64, placement: u64, direction_or_axis: u64 };

/// The profile's centre lies `distance` from the axis, give or take
/// `uncertainty`, and its support across the axis is `extent` either side.
const AxisSpan = struct { distance: f64, extent: f64, uncertainty: f64 };

fn axisSpan(kind: ProfileKind, parameters: [4]f64, origin: c.Vec3, direction: c.Vec3) AxisSpan {
    const normal = .{ -direction[1], direction[0] };
    const offset = rings.lineOffset(.{ 0, 0 }, .{ origin[0], origin[1] }, normal);
    // The profile's support along the axis normal. The I-shape has the
    // rectangle's convex hull, which its flange tips reach.
    return .{
        .distance = @abs(offset.value),
        .uncertainty = offset.uncertainty,
        .extent = switch (kind) {
            .circle, .circle_hollow => parameters[0],
            .rectangle, .i_shape, .rectangle_hollow => @abs(normal[0]) * (parameters[0] / 2) + @abs(normal[1]) * (parameters[1] / 2),
            .polyline => unreachable,
        },
    };
}

/// A polyline outline's span across the axis, centred like `axisSpan`: the
/// nearest outline vertex lies `distance - extent` from the axis. Segments
/// reach their nearest point to a line they do not cross at a vertex, so the
/// vertices decide the clearance, including in concave notches.
fn polylineSpan(outer: []const rings.Point, origin: c.Vec3, direction: c.Vec3) AxisSpan {
    const across = rings.span(outer, .{ origin[0], origin[1] }, .{ -direction[1], direction[0] });
    // A crossing line leaves vertices on both sides: the centre is then
    // nearer than the extent.
    return .{ .distance = @abs(across.low + across.high) / 2, .extent = (across.high - across.low) / 2, .uncertainty = across.uncertainty };
}

const UnitFactors = struct { radians: f64, metres: f64 };

/// The project's unit factors. `graph` is false when the unit assignment
/// cannot be read; either factor is null when that unit is invalid.
const Units = struct { graph: bool = true, radians: ?f64 = 1, metres: ?f64 = 1 };
const bad_graph: Units = .{ .graph = false, .radians = null, .metres = null };

fn revolutionFactors(u: Units) !UnitFactors {
    if (!u.graph) return error.InvalidRevolutionAngleUnit;
    const metres = u.metres orelse return error.InvalidRevolutionLengthUnit;
    return .{ .radians = u.radians orelse return error.InvalidRevolutionAngleUnit, .metres = metres };
}

fn unitFactors(o: *edit.EditOverlay, base: edit.Base) !Units {
    const project_type = base.schema.entityIndex("IFCPROJECT").?;
    const assignment_type = base.schema.entityIndex("IFCUNITASSIGNMENT").?;
    var saw_project = false;
    var assignment: ?u64 = null;
    var project: ?edit.Entry = null;
    for (0..o.slotHighWater()) |i| {
        const row: u32 = @intCast(i);
        const state = o.state(base, row);
        if (state != .record) continue;
        if (state.record.type_id == project_type) {
            saw_project = true;
            const value = c.attribute(o, base, state.record, 8) orelse continue;
            if (value.kind == .omitted) continue;
            if (value.kind != .ref) return bad_graph;
            assignment = value.ref;
            project = state.record;
            break;
        }
        if (assignment == null and state.record.type_id == assignment_type) assignment = o.idAt(base, row);
    }
    if ((saw_project and project == null) or assignment == null) return .{};
    const assigned = c.lookup(o, base, assignment.?) orelse return bad_graph;
    if (assigned.type_id != assignment_type) return bad_graph;

    // Resolve against the live project and its unit graph. Reuse the reader's
    // unit rules without materializing unrelated model geometry or properties.
    const a = o.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.appendSlice(a, "ISO-10303-21;\nDATA;\n");
    if (project) |entry| {
        try text.appendSlice(a, o.bytes(base, entry));
        try text.append(a, '\n');
    }
    var ids: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    defer ids.deinit(a);
    try ids.put(a, assignment.?, {});
    const conversion = base.schema.entityIndex("IFCCONVERSIONBASEDUNIT").?;
    const offset_conversion = base.schema.entityIndex("IFCCONVERSIONBASEDUNITWITHOFFSET");
    const measure = base.schema.entityIndex("IFCMEASUREWITHUNIT").?;
    var i: usize = 0;
    while (i < ids.count()) : (i += 1) {
        const id = ids.keys()[i];
        const entry = c.lookup(o, base, id) orelse continue;
        const body = o.bytes(base, entry);
        try text.appendSlice(a, body);
        try text.append(a, '\n');
        const kind = entry.type_id;
        if (i != 0 and kind != conversion and kind != offset_conversion and kind != measure) continue;
        var refs = Scanner.init(body);
        while (refs.next()) |target| try ids.put(a, target, {});
    }
    try text.appendSlice(a, "ENDSEC;\nEND-ISO-10303-21;\n");
    var file = IfcFile.init(a, "authoring-units.ifc");
    defer file.deinit();
    file.loadFromBytes(text.items) catch |err| return if (err == error.OutOfMemory) err else bad_graph;
    const metres = units.resolveLengthStrict(&file);
    return .{
        .radians = units.resolvePlaneAngle(&file).factor(),
        .metres = if (metres) |m| (if (std.math.isFinite(m) and m > 0) m else null) else null,
    };
}

/// Open ring slices of one row, outer outline first. Empty for rows without
/// rings.
fn rowRings(input: Columns, i: usize, out: *std.ArrayList([]const rings.Point), a: std.mem.Allocator) ![]const []const rings.Point {
    out.clearRetainingCapacity();
    if (input.profile_ring_offsets.len == 0) return out.items;
    const first: usize = @intCast(input.profile_ring_offsets[i]);
    const last: usize = @intCast(input.profile_ring_offsets[i + 1]);
    for (first..last) |ring| try out.append(a, rings.open(c.slice(rings.Point, input.ring_points, input.ring_offsets, ring)));
    return out.items;
}

/// Intern a validated polyline profile: its points, one polyline per ring
/// and the profile.
fn planPolyline(plan: *c.Plan, profile: []const []const rings.Point, ids: *std.ArrayList(u64), voids: *std.ArrayList(u64)) !u64 {
    const a = plan.o.allocator;
    voids.clearRetainingCapacity();
    var outer: u64 = 0;
    for (profile, 0..) |ring, r| {
        ids.clearRetainingCapacity();
        // Outline counter-clockwise, voids clockwise, each from its least
        // vertex (least x, then least y), so rotated and reversed copies of
        // a ring intern to one polyline. Validated rings repeat no vertex.
        const reverse = (rings.signedArea2(ring) > 0) != (r == 0);
        var least: usize = 0;
        for (ring[1..], 1..) |p, k| {
            const q = ring[least];
            if (p[0] < q[0] or (p[0] == q[0] and p[1] < q[1])) least = k;
        }
        for (0..ring.len) |k| {
            const p = ring[if (reverse) (least + ring.len - k) % ring.len else (least + k) % ring.len];
            try ids.append(a, try plan.add(.reals(.point2, &p)));
        }
        const polyline = try plan.addList(.polyline, 0, ids.items);
        if (r == 0) outer = polyline else try voids.append(a, polyline);
    }
    if (voids.items.len == 0) return plan.add(.refs(.arbitrary_closed, .{ outer, 0, 0 }));
    return plan.addList(.arbitrary_voids, outer, voids.items);
}

/// Stage one solid per row. IDs may be used after the transaction commits.
pub fn addSweptSolids(o: *edit.EditOverlay, base: edit.Base, input: Columns, ids: []u64, metrics: *c.Metrics, clock: c.Clock) !void {
    if (o.pending == null) return error.NoTransaction;
    errdefer o.abort();
    metrics.* = .{};
    const checks = c.now(clock);
    if (!base.schemaBound()) return error.AuthoringRequiresSchema;
    const count = input.kinds.len;
    if (count == 0 or count > std.math.maxInt(u32)) return c.fail(o, error.InvalidSweptSolidColumns, .{ .column = "kinds" });
    inline for (.{
        .{ "ids", ids.len },
        .{ "profileKinds", input.profile_kinds.len },
        .{ "profileParameters", input.profile_parameters.len },
        .{ "directions", input.directions.len },
        .{ "depthsOrAngles", input.depths_or_angles.len },
    }) |column| if (column[1] != count) return c.fail(o, error.InvalidSweptSolidColumns, .{ .column = column[0] });
    if (input.axis_origins.len != 0 and input.axis_origins.len != count) return c.fail(o, error.InvalidSweptSolidColumns, .{ .column = "axisOrigins" });
    try input.placements.validate(o, count, "placements");
    for (input.axis_origins, 0..) |point, i| c.finite(&point) catch |err| return c.fail(o, err, .{ .row = @intCast(i), .column = "axisOrigins" });
    // Ring columns: valid offsets before any row reads a ring.
    if (input.profile_ring_offsets.len != 0) {
        if (input.ring_offsets.len == 0 or !c.offsets(input.ring_offsets, input.ring_offsets.len - 1, input.ring_points.len))
            return c.fail(o, error.InvalidProfileRingColumns, .{ .column = "ringOffsets" });
        if (!c.offsets(input.profile_ring_offsets, count, input.ring_offsets.len - 1))
            return c.fail(o, error.InvalidProfileRingColumns, .{ .column = "profileRingOffsets" });
    } else if (input.ring_offsets.len != 0) {
        return c.fail(o, error.InvalidProfileRingColumns, .{ .column = "profileRingOffsets" });
    } else if (input.ring_points.len != 0) return c.fail(o, error.InvalidProfileRingColumns, .{ .column = "ringOffsets" });
    var scratch: std.ArrayList([]const rings.Point) = .empty;
    defer scratch.deinit(o.allocator);
    var resolved: ?Units = null;
    var parametric = false;
    var poller: c.Poller = .of(o);
    for (input.kinds, 0..) |kind, i| {
        const row: u32 = @intCast(i);
        const profile = try rowRings(input, i, &scratch, o.allocator);
        var work: usize = 1;
        for (profile) |ring| work += ring.len;
        try poller.tick(work);
        const first_ring: u32 = if (input.profile_ring_offsets.len == 0) 0 else @intCast(input.profile_ring_offsets[i]);
        if (input.profile_kinds[i] == .polyline) {
            for (input.profile_parameters[i]) |value| if (value != 0) return c.fail(o, error.InvalidProfileParameters, .{ .row = row, .column = "profileParameters" });
            if (profile.len == 0) return c.fail(o, error.InvalidProfileRingColumns, .{ .row = row, .column = "profileRingOffsets" });
            if (resolved == null) resolved = unitFactors(o, base) catch |err| return c.fail(o, err, .{ .row = row });
            if (!resolved.?.graph) return c.fail(o, error.InvalidProfileLengthUnit, .{ .row = row });
            const metres = resolved.?.metres orelse return c.fail(o, error.InvalidProfileLengthUnit, .{ .row = row });
            var failed: ?u32 = null;
            var complexity: rings.Complexity = .{};
            rings.validateRingDetail(o.allocator, profile, metres, &failed, &complexity) catch |err| {
                var failure: c.Failure = .{
                    .row = row,
                    .column = "ringPoints",
                    .ring = if (failed) |ring| first_ring + ring else null,
                };
                if (err == error.ProfileTooComplex) {
                    var detail_buf: [128]u8 = undefined;
                    if (complexity.format(&detail_buf)) |msg| failure = failure.withMessage(msg);
                }
                return c.fail(o, err, failure);
            };
        } else {
            if (profile.len != 0) return c.fail(o, error.InvalidProfileRingColumns, .{ .row = row, .column = "profileRingOffsets" });
            _ = profileKey(input.profile_kinds[i], input.profile_parameters[i], 0) catch |err| return c.fail(o, err, .{ .row = row, .column = "profileParameters" });
            parametric = true;
        }
        const direction = c.unit(input.directions[i]) catch |err| return c.fail(o, err, .{ .row = row, .column = "directions" });
        const amount = input.depths_or_angles[i];
        if (!std.math.isFinite(amount)) return c.fail(o, error.NonFiniteReal, .{ .row = row, .column = "depthsOrAngles" });
        switch (kind) {
            .extrusion => {
                if (direction[2] == 0) return c.fail(o, error.InvalidExtrusionDirection, .{ .row = row, .column = "directions" });
                if (amount <= 0) return c.fail(o, error.InvalidExtrusionDepth, .{ .row = row, .column = "depthsOrAngles" });
            },
            .revolution => {
                if (input.axis_origins.len == 0) return c.fail(o, error.InvalidSweptSolidColumns, .{ .row = row, .column = "axisOrigins" });
                if (direction[2] != 0) return c.fail(o, error.InvalidRevolutionAxis, .{ .row = row, .column = "directions" });
                if (input.axis_origins[i][2] != 0) return c.fail(o, error.InvalidRevolutionAxis, .{ .row = row, .column = "axisOrigins" });
                // Revolutions are authored from a single ring.
                if (profile.len > 1) return c.fail(o, error.RevolvedProfileVoidsUnsupported, .{ .row = row, .column = "profileRingOffsets", .ring = first_ring + 1 });
                // A line crosses the connected interior exactly when its
                // distance is inside the open support interval.
                const span = if (profile.len == 1)
                    polylineSpan(profile[0], input.axis_origins[i], direction)
                else
                    axisSpan(input.profile_kinds[i], input.profile_parameters[i], input.axis_origins[i], direction);
                if (!std.math.isFinite(span.distance + span.uncertainty)) return c.fail(o, error.NonFiniteReal, .{ .row = row, .column = "axisOrigins" });
                // Rounding counts against the profile: an axis crosses only
                // when it does so beyond the uncertainty, and must clear the
                // profile by the margin beyond it.
                if (span.distance + span.uncertainty < span.extent) return c.fail(o, error.RevolutionAxisIntersectsProfile, .{ .row = row, .column = "axisOrigins" });
                if (resolved == null) resolved = unitFactors(o, base) catch |err| return c.fail(o, err, .{ .row = row });
                const factors = revolutionFactors(resolved.?) catch |err| return c.fail(o, err, .{ .row = row });
                const clearance = @max(min_axis_clearance_metres / factors.metres, min_axis_clearance_ratio * span.extent);
                if (!(span.distance - span.extent - span.uncertainty >= clearance)) return c.fail(o, error.RevolutionAxisTooCloseToProfile, .{ .row = row, .column = "axisOrigins" });
                // The reader treats angles within the shared tolerance of a
                // full turn as a full turn. Accept the same range, which also
                // absorbs round-off in conversion-based degree factors.
                const radians = amount * factors.radians;
                if (radians < min_revolution_angle or radians > revolution_limits.max_angle) return c.fail(o, error.InvalidRevolutionAngle, .{ .row = row, .column = "depthsOrAngles" });
            },
        }
    }
    metrics.checks_ms = c.now(clock) - checks;

    const interning = c.now(clock);
    var plan = try c.Plan.init(o, base);
    defer plan.deinit();
    const rows = try o.allocator.alloc(Row, count);
    defer o.allocator.free(rows);
    // IFC2X3 parameterized profiles require a placement; arbitrary ones have
    // none.
    const profile_position = if (base.schema == .ifc2x3 and parametric) position: {
        const point = try plan.add(.reals(.point2, &.{ 0, 0 }));
        break :position try plan.add(.refs(.axis2, .{ point, 0, 0 }));
    } else 0;
    var ring_ids: std.ArrayList(u64) = .empty;
    defer ring_ids.deinit(o.allocator);
    var void_ids: std.ArrayList(u64) = .empty;
    defer void_ids.deinit(o.allocator);
    for (rows, 0..) |*row, i| {
        const profile = if (input.profile_kinds[i] == .polyline)
            try planPolyline(&plan, try rowRings(input, i, &scratch, o.allocator), &ring_ids, &void_ids)
        else
            try plan.add(try profileKey(input.profile_kinds[i], input.profile_parameters[i], profile_position));
        const placement = try plan.placement(input.placements, i);
        const direction = try plan.direction(try c.unit(input.directions[i]));
        row.* = .{
            .profile = profile,
            .placement = placement,
            .direction_or_axis = if (input.kinds[i] == .extrusion) direction else try plan.add(.refs(.axis1, .{ try plan.point(input.axis_origins[i]), direction, 0 })),
        };
    }
    metrics.interning_ms = c.now(clock) - interning;

    defer c.endGrowth();
    var out = try plan.encode(count, 0, metrics, clock);
    for (rows, input.kinds, input.depths_or_angles, ids) |row, kind, amount, *id| {
        id.* = out.id();
        var item = try out.begin(if (kind == .extrusion) .IFCEXTRUDEDAREASOLID else .IFCREVOLVEDAREASOLID, 0);
        item.ref(row.profile);
        item.put(",");
        item.ref(row.placement);
        item.put(",");
        item.ref(row.direction_or_axis);
        item.put(",");
        item.number(amount);
        out.finish(&item);
    }
    out.done();
}
