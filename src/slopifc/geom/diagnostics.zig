//! Opt-in geometry coverage, accumulated during the existing preparation walk.
//! Records borrow caller storage; successful items need no diagnostic allocation.
const std = @import("std");
const builtin = @import("builtin");

pub const Mode = enum { best_effort, strict };
pub const Outcome = enum { complete, partial, empty, unsupported, failed };
pub const Reason = enum {
    absent_representation,
    unsupported_item,
    invalid_geometry,
    missing_reference,
    invalid_representation,
    mapping_cycle,
    mapping_depth,
    unsupported_placement,
    invalid_placement,
    placement_cycle,
    extrusion_direction_fallback,
    representation_fallback,
    bare_solid_fallback,
    profile_void_fallback,
    face_void_fallback,
    opening_fallback,
    unsupported_boolean,
    invalid_boolean,
    boolean_cycle,
    boolean_depth,
    boolean_failed,
    dropped_topology,
    dropped_profile,
    out_of_memory,
    resource_limit,
    cancelled,
};
pub const reason_count = @typeInfo(Reason).@"enum".field_names.len;

/// More precise cause cached alongside each reason. Unknown causes must remain
/// unspecified rather than attributing ambiguous failures to the input model.
pub const Detail = enum {
    unspecified,
    missing_reference,
    too_few_points,
    non_reference_member,
    empty_bound,
    opening_no_intersection,
    invalid_placement,
    cycle,
    unsupported_type,
    depth_limit,
    resource_limit,
    out_of_memory,
    cancelled,
    triangulation_failed,
    zero_area_triangle,
    coincident_vertices,
    invalid_attribute,
    invalid_point,
    invalid_index,
    invalid_direction,
    invalid_dimension,
    empty_representation,
    unexpected_type,
    unsupported_profile,
    unsupported_curve,
    unsupported_opening,
    unsupported_void,
    alternate_representation,
    standalone_solid,
    precision_loss,
    boolean_operation_failed,
    unsupported_operator,
    unsupported_operand,
    self_intersecting_loop,
    non_planar_loop,
    welded_collapse,
    degenerate_ring,
    multiple_outer_bounds,
    alignment,
    source_witness,
    missing_precision,
    all_degenerate_triangles,
    classification_limit,
    source_walk,
    hole_outside_boundary,
    overlapping_holes,
    duplicate_points,
    disconnected_directrix,
    invalid_composite_closure,
    bend_radius,
    unsupported_curve_parameter,
    render_precision,
    render_sliver,
    render_damage,
    product_scratch_limit,
    product_mesh_limit,
    sweep_intersection_limit,
    non_planar_face,
};
pub const detail_count = @typeInfo(Detail).@"enum".field_names.len;
/// Complete supported cause vocabulary, in Reason order. This finite catalog
/// bounds cache/product storage without reserving the whole Cartesian product.
/// Add a pair here when adding an emission site; unspecified remains available
/// for every reason. The documentation reference enumerates these exact pairs.
pub const reason_details: [reason_count][]const Detail = .{
    &.{.unspecified}, // absent_representation
    &.{ .unspecified, .unsupported_type, .unsupported_curve, .unsupported_profile, .depth_limit, .unsupported_curve_parameter }, // unsupported_item
    &.{ .unspecified, .invalid_attribute, .invalid_dimension, .invalid_placement, .triangulation_failed, .precision_loss, .render_precision, .missing_reference, .too_few_points, .alignment, .source_witness, .missing_precision, .all_degenerate_triangles, .self_intersecting_loop, .non_planar_loop, .source_walk, .disconnected_directrix, .invalid_composite_closure, .bend_radius, .invalid_index, .invalid_point, .cycle, .invalid_direction, .non_reference_member, .degenerate_ring, .duplicate_points, .hole_outside_boundary, .overlapping_holes, .non_planar_face }, // invalid_geometry
    &.{ .unspecified, .missing_reference }, // missing_reference
    &.{ .unspecified, .invalid_attribute, .non_reference_member, .empty_representation, .unexpected_type }, // invalid_representation
    &.{ .unspecified, .cycle }, // mapping_cycle
    &.{ .unspecified, .depth_limit }, // mapping_depth
    &.{ .unspecified, .unsupported_type }, // unsupported_placement
    &.{ .unspecified, .invalid_placement, .missing_reference, .non_reference_member }, // invalid_placement
    &.{ .unspecified, .cycle }, // placement_cycle
    &.{ .unspecified, .invalid_direction }, // extrusion_direction_fallback
    &.{ .unspecified, .alternate_representation }, // representation_fallback
    &.{ .unspecified, .standalone_solid }, // bare_solid_fallback
    &.{ .unspecified, .invalid_attribute, .unsupported_profile, .triangulation_failed, .invalid_point, .too_few_points, .unsupported_curve, .invalid_index, .invalid_dimension, .non_reference_member, .missing_reference, .coincident_vertices, .hole_outside_boundary, .overlapping_holes, .duplicate_points, .self_intersecting_loop, .non_planar_loop, .degenerate_ring, .classification_limit, .precision_loss }, // profile_void_fallback
    &.{ .unspecified, .unsupported_void, .empty_bound, .triangulation_failed, .multiple_outer_bounds, .resource_limit, .hole_outside_boundary, .overlapping_holes, .duplicate_points, .self_intersecting_loop, .non_planar_loop, .degenerate_ring, .classification_limit, .precision_loss }, // face_void_fallback
    &.{ .unspecified, .unsupported_opening, .resource_limit, .boolean_operation_failed, .invalid_placement, .missing_reference, .invalid_attribute, .alternate_representation, .non_reference_member, .empty_representation, .opening_no_intersection }, // opening_fallback
    &.{ .unspecified, .unsupported_type, .unsupported_operator, .unsupported_operand }, // unsupported_boolean
    &.{ .unspecified, .invalid_attribute, .missing_reference, .non_reference_member, .invalid_placement, .unexpected_type }, // invalid_boolean
    &.{ .unspecified, .cycle }, // boolean_cycle
    &.{ .unspecified, .depth_limit }, // boolean_depth
    &.{ .unspecified, .boolean_operation_failed, .resource_limit }, // boolean_failed
    &.{ .unspecified, .too_few_points, .triangulation_failed, .missing_reference, .invalid_point, .non_reference_member, .unexpected_type, .empty_bound, .invalid_index, .unsupported_type, .zero_area_triangle, .coincident_vertices, .self_intersecting_loop, .non_planar_loop, .welded_collapse, .degenerate_ring, .classification_limit, .precision_loss, .hole_outside_boundary, .overlapping_holes, .duplicate_points, .render_sliver, .render_damage }, // dropped_topology
    &.{ .unspecified, .invalid_point, .too_few_points, .unsupported_curve, .invalid_index, .invalid_dimension, .non_reference_member, .missing_reference, .coincident_vertices, .invalid_attribute }, // dropped_profile
    &.{ .unspecified, .out_of_memory }, // out_of_memory
    &.{ .unspecified, .resource_limit, .product_scratch_limit, .product_mesh_limit, .sweep_intersection_limit }, // resource_limit
    &.{ .unspecified, .cancelled }, // cancelled
};
pub const key_count = count: {
    var n: usize = 0;
    for (reason_details) |details| n += details.len;
    break :count n;
};
const key_indices: [reason_count][detail_count]u16 = indices: {
    @setEvalBranchQuota(10000);
    var table: [reason_count][detail_count]u16 = @splat(@splat(std.math.maxInt(u16)));
    var index: u16 = 0;
    for (reason_details, 0..) |details, r| for (details) |detail| {
        std.debug.assert(table[r][@backingInt(detail)] == std.math.maxInt(u16));
        table[r][@backingInt(detail)] = index;
        index += 1;
    };
    break :indices table;
};
fn key(reason: Reason, detail: Detail) usize {
    const index = key_indices[@backingInt(reason)][@backingInt(detail)];
    return if (index == std.math.maxInt(u16)) key_indices[@backingInt(reason)][@backingInt(Detail.unspecified)] else index;
}

pub fn catalogued(reason: Reason, detail: Detail) bool {
    return key_indices[@backingInt(reason)][@backingInt(detail)] != std.math.maxInt(u16);
}

/// Defaults only for intrinsically identifiable causes. Ambiguous sites supply
/// an explicit detail, or retain unspecified when the cause is not observable.
pub fn defaultDetail(reason: Reason) Detail {
    return switch (reason) {
        .missing_reference => .missing_reference,
        .mapping_cycle, .placement_cycle, .boolean_cycle => .cycle,
        .mapping_depth, .boolean_depth => .depth_limit,
        .unsupported_item, .unsupported_boolean, .unsupported_placement => .unsupported_type,
        .invalid_placement => .invalid_placement,
        .resource_limit => .resource_limit,
        .out_of_memory => .out_of_memory,
        .cancelled => .cancelled,
        .extrusion_direction_fallback => .invalid_direction,
        .representation_fallback => .alternate_representation,
        .bare_solid_fallback => .standalone_solid,
        .boolean_failed => .boolean_operation_failed,
        .invalid_boolean, .invalid_representation => .invalid_attribute,
        // The walk ended without geometry and no stage recorded why.
        .invalid_geometry => .source_walk,
        else => .unspecified,
    };
}

pub const Origin = enum { model, engine, tolerance, unknown };

/// The sole attribution policy used by every report adapter.
pub fn origin(reason: Reason, detail: Detail) Origin {
    return switch (detail) {
        .non_planar_face => .model,
        .missing_reference, .too_few_points, .non_reference_member, .empty_bound, .opening_no_intersection, .invalid_placement, .cycle, .invalid_attribute, .invalid_point, .invalid_index, .invalid_direction, .invalid_dimension, .empty_representation, .unexpected_type, .self_intersecting_loop, .non_planar_loop, .degenerate_ring, .multiple_outer_bounds, .hole_outside_boundary, .overlapping_holes, .duplicate_points, .disconnected_directrix, .invalid_composite_closure, .bend_radius => .model,
        .unsupported_type, .depth_limit, .resource_limit, .out_of_memory, .cancelled, .unsupported_profile, .unsupported_curve, .unsupported_opening, .unsupported_void, .unsupported_operator, .unsupported_operand, .triangulation_failed, .welded_collapse, .alignment, .source_witness, .missing_precision, .all_degenerate_triangles, .classification_limit, .unsupported_curve_parameter, .render_precision => .engine,
        .zero_area_triangle, .render_sliver => .tolerance,
        .render_damage, .product_scratch_limit, .product_mesh_limit, .sweep_intersection_limit => .engine,
        .coincident_vertices, .source_walk, .alternate_representation, .standalone_solid, .precision_loss, .boolean_operation_failed => .unknown,
        .unspecified => switch (reason) {
            .missing_reference, .mapping_cycle, .placement_cycle, .boolean_cycle, .invalid_placement => .model,
            .unsupported_item, .unsupported_placement, .unsupported_boolean, .mapping_depth, .boolean_depth, .resource_limit, .out_of_memory, .cancelled => .engine,
            else => .unknown,
        },
    };
}

/// A leaf can emit geometry and still have lost part of its input. Cache this
/// value with the mesh so every mapped occurrence reports the same coverage.
pub const Issues = struct {
    bits: u32 = 0,
    // Four sparse causes, ranked independently of arrival order. Terminal and
    // model causes evict unknown, engine, then tolerance causes. Lost details
    // read as unspecified (see detailsMask); overflow_bits also signals incomplete detail capture.
    cause_ids: [4]u64 = undefined,
    cause_reasons: [4]Reason = undefined,
    cause_details: [4]Detail = undefined,
    cause_count: u8 = 0,
    overflow_bits: u32 = 0,
    context_id: u64 = 0,
    /// Largest curve chord deviation allowed during adaptive coarsening, in
    /// metres (0 when no adaptive coarsening occurred). Fits in existing padding.
    coarsened_chord_error_metres: f32 = 0,
    /// Source units. A shared mesh can be used at different precisions.
    face_deviation: @import("face_planarity.zig").Deviation = .{},

    pub fn add(self: *Issues, reason: Reason) void {
        self.addDetail(reason, defaultDetail(reason), 0);
    }
    pub fn noteCoarsened(self: *Issues, reason: Reason, raw_detail: Detail, sub_id: u64, chord_error_metres: f64) void {
        self.addDetail(reason, raw_detail, sub_id);
        if (std.math.isFinite(chord_error_metres) and chord_error_metres > 0) {
            const val: f32 = @floatCast(chord_error_metres);
            if (std.math.isFinite(val) and val > self.coarsened_chord_error_metres) {
                self.coarsened_chord_error_metres = val;
            }
        }
    }
    pub fn addDetail(self: *Issues, reason: Reason, raw_detail: Detail, sub_id: u64) void {
        const detail = if (catalogued(reason, raw_detail)) raw_detail else Detail.unspecified;
        const bit = @as(u32, 1) << @intCast(@backingInt(reason));
        self.bits |= bit;
        for (self.cause_reasons[0..self.cause_count], self.cause_details[0..self.cause_count]) |r, d| if (r == reason and d == detail) return;
        var slot: usize = self.cause_count;
        if (slot == self.cause_ids.len) {
            slot = 0;
            for (1..self.cause_count) |i| {
                if (priority(self.cause_reasons[i], self.cause_details[i]) > priority(self.cause_reasons[slot], self.cause_details[slot])) slot = i;
            }
            if (priority(reason, detail) >= priority(self.cause_reasons[slot], self.cause_details[slot])) {
                self.overflow_bits |= bit;
                return;
            }
            self.overflow_bits |= @as(u32, 1) << @intCast(@backingInt(self.cause_reasons[slot]));
        } else self.cause_count += 1;
        self.cause_reasons[slot] = reason;
        self.cause_details[slot] = detail;
        self.cause_ids[slot] = if (sub_id == 0) self.context_id else sub_id;
    }
    fn priority(reason: Reason, detail: Detail) usize {
        const rank: usize = switch (reason) {
            .out_of_memory, .resource_limit, .cancelled => 0,
            else => switch (origin(reason, detail)) {
                .model => 1,
                .unknown => 2,
                .engine => 3,
                .tolerance => 4,
            },
        };
        return rank * key_count + key(reason, detail);
    }
    pub fn retains(self: *const Issues, reason: Reason, detail: Detail) bool {
        for (self.cause_reasons[0..self.cause_count], self.cause_details[0..self.cause_count]) |r, d| if (r == reason and d == detail) return true;
        return false;
    }
    pub fn modelCause(self: *const Issues) ?struct { reason: Reason, detail: Detail, id: u64 } {
        for (self.cause_reasons[0..self.cause_count], self.cause_details[0..self.cause_count], self.cause_ids[0..self.cause_count]) |r, d, id| {
            if (origin(r, d) == .model) return .{ .reason = r, .detail = d, .id = id };
        }
        return null;
    }
    pub fn detailsMask(self: Issues, reason: Reason) u64 {
        var mask: u64 = 0;
        for (self.cause_reasons[0..self.cause_count], self.cause_details[0..self.cause_count]) |r, d| if (r == reason) {
            mask |= @as(u64, 1) << @intCast(@backingInt(d));
        };
        // A lost detail is unspecified, except that invalid geometry always
        // names at least the stage: the core never leaves it unspecified.
        const lost: Detail = if (reason == .invalid_geometry) .source_walk else .unspecified;
        if (self.overflow_bits & (@as(u32, 1) << @intCast(@backingInt(reason))) != 0 and mask == 0) mask |= @as(u64, 1) << @intCast(@backingInt(lost));
        return mask;
    }
    pub fn merge(self: *Issues, other: Issues) void {
        self.face_deviation.merge(other.face_deviation);
        self.mergeCauses(other);
    }
    /// Opening defects and curve coarsening affect the host, but the
    /// cutter's face measurements belong exclusively to its own solid.
    pub fn mergeCauses(self: *Issues, other: Issues) void {
        for (other.cause_reasons[0..other.cause_count], other.cause_details[0..other.cause_count], other.cause_ids[0..other.cause_count]) |r, d, id| self.addDetail(r, d, id);
        self.bits |= other.bits;
        self.overflow_bits |= other.overflow_bits;
        if (other.coarsened_chord_error_metres > self.coarsened_chord_error_metres) {
            self.coarsened_chord_error_metres = other.coarsened_chord_error_metres;
        }
    }
    pub fn copyReason(self: *Issues, from: Reason, to: Reason) void {
        const snapshot = self.*;
        for (snapshot.cause_reasons[0..snapshot.cause_count], snapshot.cause_details[0..snapshot.cause_count], snapshot.cause_ids[0..snapshot.cause_count]) |r, d, id| if (r == from) self.addDetail(to, d, id);
        if (snapshot.overflow_bits & (@as(u32, 1) << @intCast(@backingInt(from))) != 0) self.addDetail(to, .unspecified, 0);
    }
    pub fn has(self: Issues, reason: Reason) bool {
        return self.bits & (@as(u32, 1) << @intCast(@backingInt(reason))) != 0;
    }
    pub fn subId(self: *const Issues, reason: Reason, detail: Detail) u64 {
        for (self.cause_reasons[0..self.cause_count], self.cause_details[0..self.cause_count], self.cause_ids[0..self.cause_count]) |r, d, id| if (r == reason and d == detail) return id;
        return 0;
    }
    pub fn fallback(self: Issues) bool {
        return self.has(.representation_fallback) or self.has(.bare_solid_fallback) or self.has(.profile_void_fallback) or self.has(.face_void_fallback) or self.has(.opening_fallback) or self.has(.extrusion_direction_fallback) or
            self.has(.unsupported_placement) or self.has(.invalid_placement) or self.has(.placement_cycle);
    }
    pub fn incomplete(self: Issues) bool {
        var remaining = self;
        remaining.bits &= ~(@as(u32, 1) << @backingInt(Reason.absent_representation));
        remaining.bits &= ~(@as(u32, 1) << @backingInt(Reason.representation_fallback));
        return remaining.bits != 0;
    }
};

pub fn note(issues: ?*Issues, reason: Reason) void {
    if (issues) |i| i.add(reason);
}

pub fn noteDetail(issues: ?*Issues, reason: Reason, detail: Detail, sub_id: u64) void {
    if (issues) |i| i.addDetail(reason, detail, sub_id);
}

pub fn noteCoarsened(issues: ?*Issues, reason: Reason, detail: Detail, sub_id: u64, chord_error_metres: f64) void {
    if (issues) |i| i.noteCoarsened(reason, detail, sub_id, chord_error_metres);
}

/// Supply a nested entity to lower-level polygon/curve helpers that only see
/// coordinates. Call leave on every exit; this context is never cache identity.
pub fn enter(issues: ?*Issues, id: u64) u64 {
    if (issues) |i| {
        const previous = i.context_id;
        i.context_id = id;
        return previous;
    }
    return 0;
}
pub fn leave(issues: ?*Issues, previous: u64) void {
    if (issues) |i| i.context_id = previous;
}

/// Compact deduplication state retained across late product validation. It is
/// independent of caller record capacity, so counters stay exact when truncated.
pub const Summary = struct {
    keys: [(key_count + 63) / 64]u64 = @splat(0),
    reasons: u32 = 0,
    origins: u8 = 0,
    fallback: bool = false,

    pub fn hasReason(self: *const Summary, reason: Reason) bool {
        return self.reasons & (@as(u32, 1) << @intCast(@backingInt(reason))) != 0;
    }
    pub fn contains(self: *const Summary, reason: Reason, detail: Detail) bool {
        const index = key(reason, detail);
        return self.keys[index / 64] & (@as(u64, 1) << @intCast(index % 64)) != 0;
    }
    pub fn add(self: *Summary, reason: Reason, detail: Detail) void {
        const index = key(reason, detail);
        self.keys[index / 64] |= @as(u64, 1) << @intCast(index % 64);
        self.reasons |= @as(u32, 1) << @intCast(@backingInt(reason));
    }
    pub fn detailsMask(self: *const Summary, reason: Reason) u64 {
        var mask: u64 = 0;
        for (reason_details[@backingInt(reason)]) |detail| if (self.contains(reason, detail)) {
            mask |= @as(u64, 1) << @intCast(@backingInt(detail));
        };
        return mask;
    }
};

pub const Location = struct { item_id: u64 = 0, source_id: u64 = 0 };

pub const Record = struct {
    product_id: u64,
    item_id: u64,
    reason: Reason,
    source_id: u64 = 0,
    sub_id: u64 = 0,
    detail: Detail = .unspecified,
    occurrences: u64 = 1,
    /// Largest curve chord deviation allowed during adaptive coarsening, in
    /// metres. Zero when not applicable. Fits in existing struct padding.
    chord_error_metres: f32 = 0,
    /// Greatest measured face deviation on the solid named by sub_id.
    max_deviation_metres: f64 = 0,
};
pub const Counts = struct {
    attempted_products: u64 = 0,
    exported_products: u64 = 0,
    skipped_products: u64 = 0,
    products: [@typeInfo(Outcome).@"enum".field_names.len]u64 = @splat(0),
    attempted_items: u64 = 0,
    emitted_items: u64 = 0,
    empty_items: u64 = 0,
    unsupported_items: u64 = 0,
    failed_items: u64 = 0,
    partial_items: u64 = 0,
    fallback_count: u64 = 0,
    reasons: [reason_count]u64 = @splat(0),
    occurrence_reasons: [reason_count]u64 = @splat(0),
    origins: [4]u64 = @splat(0),
    fallback_products: u64 = 0,
    detail_overflow: u64 = 0,
};

/// The product counts every prepared result carries, whether or not the
/// caller asked for a report.
pub const Coverage = struct {
    /// Selected products that give a body to build.
    with_body: u64 = 0,
    emitted: u64 = 0,
    /// Products with a body and nothing in the result.
    left_out: u64 = 0,
    /// Products with at least one opening fallback, including partial cuts.
    opening_fallbacks: u64 = 0,

    pub fn of(counts: *const Counts) Coverage {
        // An empty product has no representation, or was cut away entirely.
        const with_body = counts.attempted_products - counts.products[@backingInt(Outcome.empty)];
        return .{
            .with_body = with_body,
            .emitted = counts.exported_products,
            .left_out = with_body - counts.exported_products,
            .opening_fallbacks = counts.reasons[@backingInt(Reason.opening_fallback)],
        };
    }

    pub fn add(self: *Coverage, other: Coverage) void {
        self.with_body += other.with_body;
        self.emitted += other.emitted;
        self.left_out += other.left_out;
        self.opening_fallbacks += other.opening_fallbacks;
    }

    pub fn since(self: Coverage, before: Coverage) Coverage {
        return .{
            .with_body = self.with_body - before.with_body,
            .emitted = self.emitted - before.emitted,
            .left_out = self.left_out - before.left_out,
            .opening_fallbacks = self.opening_fallbacks - before.opening_fallbacks,
        };
    }
};

/// Shareable across export workers. Only issue records and completed products
/// take the lock; successful leaves update their product-local counters.
pub const Report = struct {
    /// Build-local capture used when selecting a format-independent source
    /// route before publishing its counters. Allocation failures stay with the
    /// collector and must be checked by its owner before committing the report.
    record_observer: ?struct {
        context: *anyopaque,
        notify: *const fn (*anyopaque, Record) void,
    } = null,
    /// Optional allocation-free instrumentation for corpus/contract probes.
    /// A later final-validation event replaces the earlier walked outcome.
    product_observer: ?struct {
        context: *anyopaque,
        notify: *const fn (*anyopaque, u64, Outcome, bool) void,
    } = null,
    mode: Mode = .best_effort,
    records: []Record = &.{},
    stored_count: usize = 0,
    observed_count: u64 = 0,
    counts: Counts = .{},
    /// Terminal errors remain fatal in either mode; reports may be incomplete.
    failure: ?Reason = null,
    /// Product and representation item active when a terminal error occurred;
    /// zero when unknown. Kept even when detail storage is exhausted.
    failure_product_id: u64 = 0,
    failure_item_id: u64 = 0,
    failure_detail: Detail = .unspecified,
    /// Last committed walk, also copied by render instances for final validation.
    /// Internal off-mode accounting needs outcomes, never detailed aggregation.
    capture_details: bool = true,
    last_product_id: u64 = 0,
    last_summary: Summary = .{},
    mutex: std.atomic.Mutex = .unlocked,

    fn lock(self: *Report) void {
        if (builtin.single_threaded) {
            const locked = self.mutex.tryLock();
            std.debug.assert(locked);
            return;
        }
        while (!self.mutex.tryLock()) std.Thread.yield() catch {};
    }
    pub fn truncated(self: *const Report) bool {
        return self.observed_count > self.stored_count or self.counts.detail_overflow != 0;
    }
    pub fn details(self: *const Report) []const Record {
        return self.records[0..self.stored_count];
    }
    pub fn fatal(self: *Report, reason: Reason) void {
        self.lock();
        defer self.mutex.unlock();
        self.failure = reason;
    }
    /// Final render validation can fail after the product walk is complete.
    /// Attribute the fatal rejection without recounting products or leaf items.
    pub fn fatalItem(self: *Report, product_id: u64, item_id: u64, reason: Reason) void {
        self.fatalItemWithSummary(product_id, item_id, reason, null);
    }
    pub fn fatalItemWithSummary(self: *Report, product_id: u64, item_id: u64, reason: Reason, prior: ?Summary) void {
        self.fatalItemAt(product_id, .{ .item_id = item_id, .source_id = item_id }, reason, prior);
    }
    pub fn fatalItemAt(self: *Report, product_id: u64, location: Location, reason: Reason, prior: ?Summary) void {
        self.fatalItemDetailAt(product_id, location, reason, if (reason == .invalid_geometry) .precision_loss else defaultDetail(reason), prior);
    }
    pub fn fatalItemDetailAt(self: *Report, product_id: u64, location: Location, reason: Reason, detail: Detail, prior: ?Summary) void {
        var issues: Issues = .{};
        issues.addDetail(reason, detail, 0);
        self.recordAt(product_id, location, issues, prior);
        self.fatal(reason);
        self.attributeDetail(product_id, location.item_id, detail);
    }
    /// Keep the first known product/item for a terminal error.
    pub fn attribute(self: *Report, product_id: u64, item_id: u64) void {
        self.attributeDetail(product_id, item_id, .unspecified);
    }
    pub fn attributeDetail(self: *Report, product_id: u64, item_id: u64, detail: Detail) void {
        self.lock();
        defer self.mutex.unlock();
        if (self.failure_product_id != 0) {
            if (self.failure_product_id == product_id and self.failure_detail == .unspecified and detail != .unspecified) {
                self.failure_detail = detail;
            }
            return;
        }
        self.failure_product_id = product_id;
        self.failure_item_id = item_id;
        self.failure_detail = detail;
    }
    /// Best effort excludes every instance of a product whose geometry failed
    /// final render validation, or a per-product limit, after its walk was
    /// counted. Move that product to `failed` and record why; the result stays
    /// usable because none of the product's buffers are published.
    pub fn excludeProduct(self: *Report, product_id: u64, item_id: u64, reason: Reason, walked: Outcome, walked_exported: bool) void {
        self.excludeProductWithSummary(product_id, item_id, reason, walked, walked_exported, null);
    }
    pub fn excludeProductWithSummary(self: *Report, product_id: u64, item_id: u64, reason: Reason, walked: Outcome, walked_exported: bool, prior: ?Summary) void {
        self.excludeProductAt(product_id, .{ .item_id = item_id, .source_id = item_id }, reason, walked, walked_exported, prior);
    }
    pub fn excludeProductAt(self: *Report, product_id: u64, location: Location, reason: Reason, walked: Outcome, walked_exported: bool, prior: ?Summary) void {
        self.excludeProductDetailAt(product_id, location, reason, if (reason == .invalid_geometry) .precision_loss else defaultDetail(reason), walked, walked_exported, prior);
    }
    pub fn excludeProductDetailAt(self: *Report, product_id: u64, location: Location, reason: Reason, detail: Detail, walked: Outcome, walked_exported: bool, prior: ?Summary) void {
        self.observeProduct(product_id, .failed, false);
        std.debug.assert(self.mode == .best_effort);
        var issues: Issues = .{};
        issues.addDetail(reason, detail, location.item_id);
        self.recordAt(product_id, location, issues, prior);
        self.lock();
        defer self.mutex.unlock();
        if (walked != .failed and self.counts.products[@backingInt(walked)] != 0) {
            self.counts.products[@backingInt(walked)] -= 1;
            self.counts.products[@backingInt(Outcome.failed)] += 1;
        }
        if (walked_exported and self.counts.exported_products != 0) {
            self.counts.exported_products -= 1;
            self.counts.skipped_products += 1;
        }
    }
    /// Standalone export fallback has no selected product. Keep that warning
    /// visible without pretending it is an additional selected product/item.
    pub fn bareFallback(self: *Report, solid_id: u64) void {
        var issues: Issues = .{};
        issues.add(.bare_solid_fallback);
        self.record(0, solid_id, issues);
    }
    /// Internal exporter handoff for an invalid standalone solid. It records
    /// the item reason without inventing a selected product or item outcome.
    pub fn bareInvalidGeometry(self: *Report, solid_id: u64) void {
        var issues: Issues = .{};
        issues.addDetail(.invalid_geometry, .source_walk, solid_id);
        self.record(0, solid_id, issues);
    }
    /// Called under the report lock. Observer entries are deltas; a correction
    /// to an existing key preserves its first IDs and adds occurrences.
    fn recordEntry(self: *Report, entry: Record, fresh: bool) void {
        if (self.record_observer) |observer| observer.notify(observer.context, entry);
        if (!fresh) {
            for (self.records[0..self.stored_count]) |*stored| {
                if (stored.product_id == entry.product_id and stored.reason == entry.reason and stored.detail == entry.detail) {
                    stored.occurrences += entry.occurrences;
                    if (entry.chord_error_metres > stored.chord_error_metres) {
                        stored.chord_error_metres = entry.chord_error_metres;
                    }
                    return;
                }
            }
            return;
        }
        self.observed_count += 1;
        if (self.stored_count < self.records.len) {
            self.records[self.stored_count] = entry;
            self.stored_count += 1;
        }
    }

    fn record(self: *Report, product_id: u64, item_id: u64, issues: Issues) void {
        self.recordWithSummary(product_id, item_id, issues, null);
    }
    fn recordWithSummary(self: *Report, product_id: u64, item_id: u64, issues: Issues, prior: ?Summary) void {
        self.recordAt(product_id, .{ .item_id = item_id, .source_id = item_id }, issues, prior);
    }
    fn recordAt(self: *Report, product_id: u64, location: Location, issues: Issues, prior: ?Summary) void {
        if (!self.capture_details and self.record_observer == null) return;
        self.lock();
        defer self.mutex.unlock();
        self.counts.detail_overflow += @intFromBool(issues.overflow_bits != 0);
        var summary: Summary = prior orelse if (self.last_product_id == product_id) self.last_summary else .{};
        var reasons = issues.bits;
        while (reasons != 0) {
            const r = @ctz(reasons);
            reasons &= reasons - 1;
            const reason: Reason = @fromBackingInt(@intCast(r));
            if (!summary.hasReason(reason)) self.counts.reasons[r] += 1;
            self.counts.occurrence_reasons[r] += 1;
            var detail_mask = issues.detailsMask(@fromBackingInt(@intCast(r)));
            while (detail_mask != 0) {
                const d = @ctz(detail_mask);
                detail_mask &= detail_mask - 1;
                const detail: Detail = @fromBackingInt(@intCast(d));
                const o = @backingInt(origin(reason, detail));
                if (issues.retains(reason, detail) and reason != .absent_representation and summary.origins & (@as(u8, 1) << @intCast(o)) == 0) self.counts.origins[o] += 1;
                if (issues.retains(reason, detail) and reason != .absent_representation) summary.origins |= @as(u8, 1) << @intCast(o);
                self.recordEntry(.{
                    .product_id = product_id,
                    .item_id = location.item_id,
                    .source_id = location.source_id,
                    .reason = reason,
                    .detail = detail,
                    .sub_id = issues.subId(reason, detail),
                    .chord_error_metres = if (reason == .resource_limit and detail == .resource_limit) issues.coarsened_chord_error_metres else 0,
                }, !summary.contains(reason, detail));
                summary.add(reason, detail);
            }
        }
        if (issues.fallback()) {
            self.counts.fallback_count += 1;
            if (!summary.fallback) self.counts.fallback_products += 1;
            summary.fallback = true;
        }
        self.last_product_id = product_id;
        self.last_summary = summary;
    }
    fn finish(self: *Report, counts: Counts) void {
        self.lock();
        defer self.mutex.unlock();
        self.addCounts(&counts);
    }
    fn addCoverageCounts(self: *Report, counts: *const Counts) void {
        const info = @typeInfo(Counts).@"struct";
        inline for (info.field_names, info.field_types) |field_name, Field| {
            if (comptime std.mem.eql(u8, field_name, "reasons") or std.mem.eql(u8, field_name, "occurrence_reasons") or std.mem.eql(u8, field_name, "origins")) continue;
            if (@typeInfo(Field) == .array) {
                for (&@field(self.counts, field_name), @field(counts, field_name)) |*to, from| to.* += from;
            } else @field(self.counts, field_name) += @field(counts, field_name);
        }
    }

    fn addCounts(self: *Report, counts: *const Counts) void {
        const info = @typeInfo(Counts).@"struct";
        inline for (info.field_names, info.field_types) |field_name, Field| {
            if (@typeInfo(Field) == .array) {
                for (&@field(self.counts, field_name), @field(counts, field_name)) |*to, from| to.* += from;
            } else @field(self.counts, field_name) += @field(counts, field_name);
        }
    }

    fn observeProduct(self: *Report, id: u64, outcome: Outcome, exported: bool) void {
        if (self.product_observer) |observer| observer.notify(observer.context, id, outcome, exported);
    }

    /// Commit exactly one selected source preparation in source order. Detail
    /// storage stays bounded by the caller's model-wide capacity.
    pub fn absorb(self: *Report, source: *const Report, records: []const Record, id: u64, outcome: Outcome, exported: bool) void {
        self.finish(source.counts);
        self.lock();
        self.observed_count += source.observed_count;
        for (records) |entry| {
            if (self.record_observer) |observer| observer.notify(observer.context, entry);
            if (self.stored_count < self.records.len) {
                self.records[self.stored_count] = entry;
                self.stored_count += 1;
            }
        }
        self.last_product_id = id;
        self.last_summary = if (source.last_product_id == id) source.last_summary else .{};
        if (source.failure) |reason| {
            self.failure = reason;
            self.failure_product_id = source.failure_product_id;
            self.failure_item_id = source.failure_item_id;
            self.failure_detail = source.failure_detail;
        }
        self.mutex.unlock();
        self.observeProduct(id, outcome, exported);
    }

    pub fn droppedTopology(self: *Report, id: u64, item: u64, walked: Outcome, was_partial: bool) void {
        self.droppedTopologyAt(id, .{ .item_id = item, .source_id = item }, walked, was_partial);
    }
    pub fn droppedTopologyAt(self: *Report, id: u64, location: Location, walked: Outcome, was_partial: bool) void {
        var issues: Issues = .{};
        issues.addDetail(.dropped_topology, .zero_area_triangle, 0);
        self.recordAt(id, location, issues, null);
        if (!was_partial) self.counts.partial_items += 1;
        if (walked == .complete) {
            self.counts.products[@backingInt(Outcome.complete)] -= 1;
            self.counts.products[@backingInt(Outcome.partial)] += 1;
        }
        self.observeProduct(id, if (walked == .complete) .partial else walked, true);
    }

    /// Final render loss retains the published product. One record occurrence
    /// per affected triangle; product coverage changes exactly once.
    pub fn renderLossAt(self: *Report, id: u64, location: Location, walked: Outcome, prior: Summary, slivers: u64, damage: u64) void {
        var summary = prior;
        self.lock();
        for ([_]Detail{ .render_sliver, .render_damage }, [_]u64{ slivers, damage }) |detail, n| {
            if (n == 0) continue;
            const reason = Reason.dropped_topology;
            if (!summary.hasReason(reason)) self.counts.reasons[@backingInt(reason)] += 1;
            self.counts.occurrence_reasons[@backingInt(reason)] += n;
            const o = @backingInt(origin(reason, detail));
            if (summary.origins & (@as(u8, 1) << @intCast(o)) == 0) self.counts.origins[o] += 1;
            summary.origins |= @as(u8, 1) << @intCast(o);
            if (self.capture_details or self.record_observer != null) self.recordEntry(.{ .product_id = id, .item_id = location.item_id, .source_id = location.source_id, .reason = reason, .detail = detail, .occurrences = n }, !summary.contains(reason, detail));
            summary.add(reason, detail);
        }
        if (walked == .complete) {
            self.counts.partial_items += 1;
            self.counts.products[@backingInt(Outcome.complete)] -= 1;
            self.counts.products[@backingInt(Outcome.partial)] += 1;
        }
        self.mutex.unlock();
        self.observeProduct(id, if (walked == .complete) .partial else walked, true);
    }
};

pub const Product = struct {
    report: *Report,
    id: u64,
    counts: Counts = .{},
    issues: Issues = .{},
    aborted: bool = false,
    /// Cause reported when the walk ends early with invalid geometry.
    abort_detail: Detail = defaultDetail(.invalid_geometry),
    limit_detail: Detail = .resource_limit,
    /// Entity ID (surface or curve) that exhausted a resource limit, if known.
    limit_sub_id: u64 = 0,
    /// Representation item being prepared; zero outside an item.
    current_item: u64 = 0,
    current_counted: bool = false,
    // Lazy initialized entries: successful items only touch the small masks.
    pending: ?*[key_count]Record = null,
    /// Only non_planar_face distinguishes solids within a product. Insertion
    /// order is the walk order, including when a source is mapped repeatedly.
    warped: std.AutoArrayHashMapUnmanaged(u64, Record) = .empty,
    unit_scale: ?f64 = null,
    diagnostic_allocator: std.mem.Allocator = pendingAllocator(),
    aggregation_failed: bool = false,

    summary: Summary = .{},
    current_source: u64 = 0,
    committed: bool = false,
    /// Internal preflight observes raw item events before public aggregation.
    /// Its decisions must not depend on which occurrence supplies a record ID.
    issue_observer: ?struct {
        context: *anyopaque,
        notify: *const fn (*anyopaque, u64, *const Issues) void,
    } = null,

    fn pendingAllocator() std.mem.Allocator {
        return if (builtin.target.cpu.arch == .wasm32) @import("../wasm/page_heap.zig").allocator else std.heap.page_allocator;
    }

    fn commit(self: *Product) void {
        if (self.committed) return;
        self.committed = true;
        defer if (self.pending) |pending| self.diagnostic_allocator.destroy(pending);
        defer self.warped.deinit(self.diagnostic_allocator);
        self.report.lock();
        defer self.report.mutex.unlock();
        if (!self.report.capture_details and self.report.record_observer == null) {
            self.counts.fallback_products = @intFromBool(self.summary.fallback);
            self.report.addCoverageCounts(&self.counts);
            // Source selection needs reason presence, never details or origins.
            var reasons = self.issues.bits;
            while (reasons != 0) {
                const r = @ctz(reasons);
                reasons &= reasons - 1;
                self.report.counts.reasons[r] += 1;
            }
            return;
        }
        var reasons = self.summary.reasons;
        while (reasons != 0) {
            const r = @ctz(reasons);
            reasons &= reasons - 1;
            const reason: Reason = @fromBackingInt(@intCast(r));
            self.counts.reasons[r] = 1;
            var details = self.summary.detailsMask(reason);
            while (details != 0) {
                const d = @ctz(details);
                details &= details - 1;
                const detail: Detail = @fromBackingInt(@intCast(d));
                if (detail == .non_planar_face) {
                    for (self.warped.values()) |entry| self.report.recordEntry(entry, true);
                } else self.report.recordEntry(self.pending.?[key(reason, detail)], true);
            }
        }
        for (&self.counts.origins, 0..) |*count, o| count.* = @intFromBool(self.summary.origins & (@as(u8, 1) << @intCast(o)) != 0);
        self.counts.fallback_products = @intFromBool(self.summary.fallback);
        self.report.addCounts(&self.counts);
        self.report.last_product_id = self.id;
        self.report.last_summary = self.summary;
    }

    pub fn beginSource(self: *Product, item_id: u64, source_id: u64) void {
        self.begin(item_id);
        self.current_source = source_id;
    }

    /// Name the leaf being prepared so an abort can be attributed to it.
    pub fn begin(self: *Product, item_id: u64) void {
        self.current_item = item_id;
        self.current_source = item_id;
        self.current_counted = false;
        self.limit_detail = .resource_limit;
        self.limit_sub_id = 0;
    }

    /// Attribute an aborted walk to this product and its current item. A leaf
    /// that had not reported its outcome yet is counted as a failed item.
    pub fn abort(self: *Product, reason: Reason) void {
        self.aborted = true;
        if (self.current_item != 0 and !self.current_counted) {
            self.counts.attempted_items += 1;
            self.counts.failed_items += 1;
            self.current_counted = true;
        }
        const detail: Detail = switch (reason) {
            .invalid_geometry => self.abort_detail,
            .resource_limit => self.limit_detail,
            else => defaultDetail(reason),
        };
        const sub_id: u64 = if (reason == .resource_limit) self.limit_sub_id else 0;
        if (self.report.mode == .strict) self.report.attributeDetail(self.id, self.current_item, detail);
        var issues: Issues = .{};
        issues.addDetail(reason, detail, sub_id);
        self.record(self.current_item, issues);
    }

    pub fn record(self: *Product, item_id: u64, issues: Issues) void {
        if (issues.bits == 0) return;
        if (issues.bits != 0) if (self.issue_observer) |observer| observer.notify(observer.context, item_id, &issues);
        self.issues.bits |= issues.bits;
        if (issues.fallback()) {
            self.counts.fallback_count += 1;
            self.summary.fallback = true;
        }
        if (!self.report.capture_details and self.report.record_observer == null) return;
        self.counts.detail_overflow += @intFromBool(issues.overflow_bits != 0);
        if (issues.bits != 0 and self.pending == null) self.pending = self.diagnostic_allocator.create([key_count]Record) catch {
            self.aggregation_failed = true;
            self.report.attribute(self.id, self.firstItem(item_id));
            self.report.fatal(.out_of_memory);
            return;
        };
        var reasons = issues.bits;
        while (reasons != 0) {
            const r = @ctz(reasons);
            reasons &= reasons - 1;
            self.counts.occurrence_reasons[r] += 1;
            var details = issues.detailsMask(@fromBackingInt(@intCast(r)));
            while (details != 0) {
                const d = @ctz(details);
                details &= details - 1;
                const reason: Reason = @fromBackingInt(@intCast(r));
                const detail: Detail = @fromBackingInt(@intCast(d));
                const index = key(reason, detail);
                const coarsened_chord = if (reason == .resource_limit and detail == .resource_limit) issues.coarsened_chord_error_metres else 0;
                if (detail == .non_planar_face) {
                    const id = issues.subId(reason, detail);
                    const slot = self.warped.getOrPut(self.diagnostic_allocator, id) catch {
                        self.aggregation_failed = true;
                        self.report.attribute(self.id, self.firstItem(item_id));
                        self.report.fatal(.out_of_memory);
                        return;
                    };
                    if (!slot.found_existing) slot.value_ptr.* = .{
                        .product_id = self.id,
                        .item_id = self.firstItem(item_id),
                        .source_id = if (self.current_item != 0) self.current_source else item_id,
                        .reason = reason,
                        .detail = detail,
                        .sub_id = id,
                        .occurrences = 0,
                    };
                    slot.value_ptr.occurrences += 1;
                    const metres = issues.face_deviation.maximum * (self.unit_scale orelse 0);
                    if (std.math.isFinite(metres)) slot.value_ptr.max_deviation_metres = @max(slot.value_ptr.max_deviation_metres, metres);
                    self.summary.add(reason, detail);
                } else if (self.summary.contains(reason, detail)) {
                    self.pending.?[index].occurrences += 1;
                    if (coarsened_chord > self.pending.?[index].chord_error_metres) {
                        self.pending.?[index].chord_error_metres = coarsened_chord;
                    }
                } else {
                    self.pending.?[index] = .{
                        .product_id = self.id,
                        .item_id = self.firstItem(item_id),
                        .source_id = if (self.current_item != 0) self.current_source else item_id,
                        .reason = reason,
                        .detail = detail,
                        .sub_id = issues.subId(reason, detail),
                        .chord_error_metres = coarsened_chord,
                    };
                    self.summary.add(reason, detail);
                }
                if (issues.retains(reason, detail) and reason != .absent_representation) self.summary.origins |= @as(u8, 1) << @intCast(@backingInt(origin(reason, detail)));
            }
        }
    }
    fn firstItem(self: *const Product, item_id: u64) u64 {
        return if (self.current_item != 0) self.current_item else item_id;
    }
    pub fn item(self: *Product, item_id: u64, result: Outcome, issues: Issues) void {
        if (self.current_item != 0) self.current_counted = true;
        self.counts.attempted_items += 1;
        switch (result) {
            .complete => self.counts.emitted_items += 1,
            .partial => {
                self.counts.emitted_items += 1;
                self.counts.partial_items += 1;
            },
            .empty => self.counts.empty_items += 1,
            .unsupported => self.counts.unsupported_items += 1,
            .failed => self.counts.failed_items += 1,
        }
        if (issues.bits != 0) self.record(item_id, issues);
    }
    pub fn outcome(self: *const Product) Outcome {
        if (self.aborted or self.aggregation_failed) return .failed;
        if (self.counts.emitted_items != 0)
            return if (self.issues.incomplete() or self.counts.failed_items != 0 or self.counts.unsupported_items != 0) .partial else .complete;
        if (self.counts.failed_items != 0 or self.issues.incomplete() and self.counts.unsupported_items == 0) return .failed;
        if (self.counts.unsupported_items != 0) return .unsupported;
        return .empty;
    }
    /// Best effort discarded this product: count its walk outcome, but not as
    /// exported, whatever its earlier leaves emitted.
    pub fn finishExcluded(self: *Product) void {
        const result = self.outcome();
        self.report.observeProduct(self.id, result, false);
        self.counts.attempted_products = 1;
        self.counts.exported_products = 0;
        self.counts.skipped_products = 1;
        self.counts.products[@backingInt(result)] = 1;
        self.commit();
    }
    pub fn finish(self: *Product) bool {
        const result = self.outcome();
        self.report.observeProduct(self.id, result, self.counts.emitted_items != 0);
        self.counts.attempted_products = 1;
        self.counts.exported_products = @intFromBool(self.counts.emitted_items != 0);
        self.counts.skipped_products = 1 - self.counts.exported_products;
        self.counts.products[@backingInt(result)] = 1;
        self.commit();
        return self.aggregation_failed or self.report.mode == .strict and (result == .partial or result == .unsupported or result == .failed or self.counts.fallback_count != 0);
    }
};
