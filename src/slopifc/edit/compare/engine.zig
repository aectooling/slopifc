//! Native Compare engine over two pinned read views (M7 C1a).
//!
//! `compare` takes two `pin.Borrow`s (two files, two revisions of one owner,
//! or independent edited views of one source) and returns an owned v1
//! `Result`. Phases: root scan and GlobalId join, relationship role pairing,
//! units and tolerance, the per-pair evidence categories, per-product
//! routing categories, provenance, then ordering.
//!
//! Same-base fast path. When both views read one immutable base store,
//! untouched base rows are byte-identical on both sides at the same slot.
//! The engine then marks every row either view touched or appended and walks
//! upward (rows referencing a marked row) to a fixpoint, stopping at rooted
//! owners. Only pairs whose roots the walk reached, and products whose
//! routing reaches them, are hashed and compared; every other pair is equal
//! by construction. Global-context edits (project, units, representation
//! contexts) and walk overflow route to the full path. Both paths produce
//! the same content bytes (`writeSummary(content_only)` and every page).
const std = @import("std");
const polling = @import("control.zig");
const builtin = @import("builtin");
const pin = @import("../pin.zig");
const lazy = @import("../../parser/lazy_value.zig");
const statementEnd = @import("../writer.zig").statementEnd;
const types = @import("types.zig");
const ev = @import("evidence.zig");
const identity = @import("identity.zig");
const units_mod = @import("units.zig");
const placement = @import("placement.zig");
const routing = @import("routing.zig");
const descent = @import("descent.zig");
const result_mod = @import("result.zig");
const groups_mod = @import("groups.zig");
const census_mod = @import("census.zig");
const delta_mod = @import("delta.zig");

pub const Result = result_mod.Result;
pub const Census = census_mod.Census;
/// The host admits and retains the census with the opened store.
pub const CensusCache = struct {
    context: *anyopaque,
    get: *const fn (*anyopaque, *const pin.Borrow, *const ev.TypeTable, polling.Control, ?AbortEndpoints) anyerror!*const Census,
    /// Release a new census still charged to this request before a retry.
    discard_cold: ?*const fn (*anyopaque) void = null,

    fn discardCold(self: CensusCache) void {
        if (self.discard_cold) |discard| discard(self.context);
    }
};

pub const Endpoint = struct {
    borrow: *const pin.Borrow,
    name: []const u8 = "",
    /// SHA-256 of the opened source bytes; computed when null.
    source_digest: ?[32]u8 = null,
    census: ?CensusCache = null,
};

pub const FastPath = enum { auto, off };

fn noClock() u64 {
    return 0;
}

pub const AbortEndpoints = struct {
    context: *anyopaque,
    release: *const fn (*anyopaque) void,
};

pub const Request = struct {
    version: u32 = types.contract_version,
    mode: types.Mode = .semantic,
    /// Null selects the mode default (semantic: all except provenance).
    categories: ?types.Categories = null,
    geometry_tolerance_metres: ?f64 = null,
    limits: types.Limits = .{},
    cancellation: ?*const std.atomic.Value(u32) = null,
    control: polling.Control = .{},
    /// Native error unwind. Called after endpoint reads have stopped and
    /// before destroying the working join. May be called more than once.
    abort_endpoints: ?AbortEndpoints = null,
    /// Phase timings are recorded when present.
    io: ?std.Io = null,
    /// Monotonic nanoseconds for phase timings when `io` is null (the WASM
    /// worker supplies the host clock). Not optional: a WASM host that puts
    /// this function in table slot 0 would make an optional pointer read as
    /// null.
    clock: *const fn () u64 = noClock,
    fast_path: FastPath = .auto,
    head: bool = false,
    group: types.GroupMode = .none,
    /// Fault injection for cancellation tests: cancel deterministically once
    /// this much work is charged (0 = never).
    cancel_at_work: u64 = 0,
    fn abandon(self: Request) void {
        if (self.abort_endpoints) |abort| abort.release(abort.context);
    }
};

const SideState = struct {
    borrow: *const pin.Borrow,
    table: *const ev.TypeTable,
    roots: []identity.Root = &.{},
    attachment_slots: std.ArrayList(u32) = .empty,
    attachments: ev.Attachments = .{},
    evidence: ev.Evidence = undefined,
    evidence_ready: bool = false,
    units: units_mod.Units = .{},
    routing: routing.Routing = .{},
    route_patch: ?*const routing.Routing = null,
    placements: placement.Placements = undefined,
    placements_ready: bool = false,
    length_scale: ?f64 = null,

    fn deinit(self: *SideState, a: std.mem.Allocator) void {
        a.free(self.roots);
        self.attachment_slots.deinit(a);
        self.attachments.deinit(a);
        if (self.placements_ready) self.placements.deinit();
        if (self.evidence_ready) self.evidence.deinit();
        self.units.deinit(a);
        self.routing.deinit(a);
    }

    fn row(_: *const SideState, root: identity.Root) pin.Row {
        return .{ .slot = root.slot, .id = root.id, .type_id = root.type_id };
    }

    fn routes(self: *const SideState) *const routing.Routing {
        return self.route_patch orelse &self.routing;
    }
};

const Run = struct {
    a: std.mem.Allocator,
    request: Request,
    categories: types.Categories,
    result: *Result,
    sides: [2]SideState,
    tables: [2]ev.TypeTable,
    shared_table: bool,
    work: ev.Work,
    join: identity.Join = .{},
    length_ok: bool = true,
    angle_ok: bool = true,
    descent: descent.Descent = undefined,
    descent_ready: bool = false,
    /// Pair index → product index.
    pair_product: std.ArrayList(?u32) = .empty,
    /// Pairs where either side is an `IfcProduct`.
    pair_is_product: std.DynamicBitSetUnmanaged = .{},
    /// From-side type slot → representation outcome (and its entry).
    type_representation: std.AutoHashMapUnmanaged(u32, struct { outcome: descent.Outcome, entry: ?u32 }) = .empty,
    /// Product index → its representation entry.
    product_representation: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    provenance_groups: std.AutoHashMapUnmanaged([2]u64, u32) = .empty,
    group_overrides: *std.AutoHashMapUnmanaged(u32, groups_mod.Override),
    /// From-side root slots whose attributes evidence equals their pair's.
    equal_from: std.DynamicBitSetUnmanaged = .{},
    delta: ?*const delta_mod.Delta = null,
    audit_base: bool = false,
    clock_start: i96 = 0,

    fn now(self: *Run) i96 {
        return timestamp(self.request);
    }
    fn lap(self: *Run) u64 {
        const t = self.now();
        const elapsed = t - self.clock_start;
        self.clock_start = t;
        return if (elapsed > 0) @intCast(elapsed) else 0;
    }

    fn side(self: *Run, s: types.Side) *SideState {
        return &self.sides[@backingInt(s)];
    }
};

fn timestamp(request: Request) i96 {
    if (request.io) |io| return std.Io.Clock.awake.now(io).nanoseconds;
    return request.clock();
}

pub fn compare(backing: std.mem.Allocator, from: Endpoint, to: Endpoint, input: Request) anyerror!*Result {
    var request = input;
    while (true) {
        return compareInternal(backing, from, to, request, null) catch |err| switch (err) {
            error.HeadDeclined => {
                request.head = false;
                continue;
            },
            error.DeltaBudget => {
                if (from.census) |cache| cache.discardCold();
                request.fast_path = .off;
                request.head = false;
                const result = try compareInternal(backing, from, to, request, null);
                result.execution.fast_path_fallback = "delta_budget";
                return result;
            },
            else => return err,
        };
    }
}

fn compareInternal(backing: std.mem.Allocator, from: Endpoint, to: Endpoint, input: Request, audit: ?*Census) anyerror!*Result {
    var request = input;
    if (request.cancellation) |token| request.control.cancellation = token;
    for ([_]Endpoint{ from, to }, &request.control.closed) |endpoint, *flag| {
        if (flag.* == null) flag.* = &endpoint.borrow.snapshot.registry.revoked;
    }
    try request.control.check(.traversal, 0);
    if (request.version != types.contract_version) return error.UnsupportedVersion;
    if (request.geometry_tolerance_metres) |t| {
        if (!std.math.isFinite(t) or t < 0 or t > types.max_tolerance_metres) return error.InvalidArgument;
    }
    const limits = request.limits;
    if (limits.page_rows == 0 or limits.page_rows > types.max_page_rows or limits.preview_bytes == 0) return error.InvalidArgument;
    var categories = request.categories orelse types.defaultCategories(request.mode);
    if (request.mode == .guid_only) categories = .empty;

    const result = try backing.create(Result);
    result.* = .{
        .arena_state = .init(backing),
        .id = 0,
        .mode = request.mode,
        .group_mode = request.group,
        .categories = categories,
        .endpoints = undefined,
        .issue_cap = limits.issues,
        .preview_bytes = limits.preview_bytes,
        .page_rows = limits.page_rows,
    };
    errdefer result.destroy();
    var retry_full = false;
    errdefer if (audit == null and !retry_full) request.abandon();
    result.id = resultId(result, from, to, request);
    for ([_]Endpoint{ from, to }, 0..) |endpoint, i| result.endpoints[i] = try endpointInfo(result, endpoint, request.control);
    inline for (comptime std.enums.values(types.Category), 0..) |f_value, i| {
        const f = .{ .name = @tagName(f_value), .value = @backingInt(f_value) };
        if (!categories.contains(@fromBackingInt(@intCast(f.value)))) result.coverage[i] = .{ .state = .not_requested, .reason = if (request.mode == .guid_only) "mode" else "" };
    }

    const from_schema = from.borrow.schema();
    const to_schema = to.borrow.schema();
    if (request.mode == .semantic and from_schema != to_schema) {
        result.status = .schema_mismatch;
        return result;
    }

    var group_overrides: std.AutoHashMapUnmanaged(u32, groups_mod.Override) = .empty;
    defer groups_mod.deinitOverrides(backing, &group_overrides);
    traverse(backing, from, to, request, result, audit, &group_overrides, &retry_full) catch |err| return if (retry_full and err == error.OutOfMemory) error.DeltaBudget else err;
    const start = timestamp(request);
    result.finalize(request.control) catch |err| {
        retry_full = result.execution.fast_path and err == error.OutOfMemory;
        return if (retry_full) error.DeltaBudget else err;
    };
    if (request.group == .same_change) {
        groups_mod.buildGroups(result, &group_overrides, request.control) catch |err| {
            retry_full = result.execution.fast_path and err == error.OutOfMemory;
            return if (retry_full) error.DeltaBudget else err;
        };
    }
    result.execution.phase_ns.finalize = @intCast(@max(0, timestamp(request) - start));
    return result;
}

/// All traversal scratch is released before sorting and rebuilding the
/// owned result, which can briefly hold two copies of its product array.
fn traverse(backing: std.mem.Allocator, from: Endpoint, to: Endpoint, request: Request, result: *Result, audit: ?*Census, group_overrides: *std.AutoHashMapUnmanaged(u32, groups_mod.Override), retry_full: *bool) !void {
    const audit_base = audit != null;
    const from_schema = from.borrow.schema();
    const to_schema = to.borrow.schema();
    var run: Run = .{
        .a = backing,
        .request = request,
        .audit_base = audit_base,
        .categories = result.categories,
        .result = result,
        .sides = undefined,
        .tables = undefined,
        .shared_table = from_schema == to_schema,
        .group_overrides = group_overrides,
        .work = .{
            .limit = request.limits.work,
            .control = request.control,
            .cancel_at = request.cancel_at_work,
        },
    };
    run.clock_start = run.now();
    run.tables[0] = try ev.TypeTable.init(backing, from_schema);
    defer run.tables[0].deinit(backing);
    if (!run.shared_table) run.tables[1] = try ev.TypeTable.init(backing, to_schema);
    defer if (!run.shared_table) run.tables[1].deinit(backing);
    const to_table = if (run.shared_table) &run.tables[0] else &run.tables[1];
    run.sides = .{
        .{ .borrow = from.borrow, .table = &run.tables[0] },
        .{ .borrow = to.borrow, .table = to_table },
    };
    defer {
        if (audit_base) run.sides[1].roots = &.{};
        for (&run.sides) |*s| s.deinit(backing);
    }
    defer {
        if (request.control.probe) |probe| probe.observe(probe.context, .join_deinit, run.join.groups.items.len, true);
        run.join.deinit(backing);
    }
    defer run.pair_product.deinit(backing);
    defer run.pair_is_product.deinit(backing);
    defer run.type_representation.deinit(backing);
    defer run.product_representation.deinit(backing);
    defer run.provenance_groups.deinit(backing);
    defer run.equal_from.deinit(backing);
    defer if (run.descent_ready) run.descent.deinit();

    var setup = std.heap.ArenaAllocator.init(backing);
    defer setup.deinit();
    errdefer if (!audit_base and !retry_full.*) request.abandon();
    var delta: delta_mod.Delta = undefined;
    const indexed = setupDelta(&run, from, setup.allocator(), &delta) catch |err| {
        retry_full.* = err == error.OutOfMemory;
        return err;
    };
    if (indexed) {
        run.delta = &delta;
    } else {
        setup.deinit();
        setup = .init(backing);
        // A cold WASM census is charged to this call. Give its memory back
        // before the full traversal uses the same allowance.
        if (from.census) |cache| cache.discardCold();
    }
    const outcome = if (execute(&run)) |_| run.join.clearGroups(backing, request.control) else |err| blk: {
        // An allocation refusal can leave a join to reclaim before falling
        // back. Keep polling while its groups are freed.
        if ((audit_base or indexed) and (err == error.OutOfMemory or err == error.HeadDeclined))
            run.join.clearGroups(backing, request.control) catch |stopped| break :blk stopped;
        break :blk err;
    };
    outcome catch |err| {
        // An audit can fall back after an allocation refusal. Only abort
        // early when cancellation or close has ended endpoint access.
        if (audit_base and (err == error.ClosedModel or err == error.Cancelled)) request.abandon();
        retry_full.* = indexed and (err == error.OutOfMemory or err == error.HeadDeclined);
        return err;
    };
    // A head response deliberately has no coverage until paging completes.
    if (result.status != .head) {
        const gaps = run.sides[0].evidence.attachments.invalid.unionWith(run.sides[1].evidence.attachments.invalid).intersectWith(run.categories);
        var omitted = gaps.iterator();
        while (omitted.next()) |category| {
            const coverage = &result.coverage[@backingInt(category)];
            coverage.state = .partial;
            if (coverage.reason.len == 0) coverage.reason = "inverse_attachments";
        }
    }
    if (audit) |census| {
        // The audit and the census use the same base roots and member routes.
        census.attachments = run.sides[0].attachments;
        run.sides[0].attachments = .{};
        census.roots = run.sides[0].roots;
        run.sides[0].roots = &.{};
        census.routing = run.sides[0].routing;
        run.sides[0].routing = .{};
    }
}

/// Build the immutable base census directly via a zero-hashing structural
/// pass. Falls back to the full `(base, base)` self-audit only when a rare
/// base anomaly (cycle, depth > 190, or incomplete attachment) cannot be
/// certified structurally.
pub fn buildCensus(a: std.mem.Allocator, endpoint: *const pin.Borrow, table: *const ev.TypeTable, control: polling.Control, abort: ?AbortEndpoints) !Census {
    var snapshot: pin.Snapshot = undefined;
    const base = census_mod.baseBorrow(endpoint, &snapshot);
    var census: Census = .{};
    errdefer census.deinit(a);
    const fast = try census.buildFast(a, &base, table, control);
    if (!fast.needs_full_audit) return census;

    census.deinit(a);
    var unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer unresolved.deinit(a);
    {
        const side: Endpoint = .{ .borrow = &base, .source_digest = @splat(0) };
        const audit = try compareInternal(a, side, side, .{ .fast_path = .off, .control = control, .abort_endpoints = abort }, &census);
        defer audit.destroy();
        if (audit.execution.issues_dropped != 0) return error.CensusUncertified;
        if (audit.unit_status.items.len != 0) {
            census.uncertified.insert(.placement);
            census.uncertified.insert(.representation);
            census.uncertified.insert(.properties);
        }
        for (audit.entries.items, 0..) |entry, i| {
            try control.check(.traversal, i);
            if (entry.section != .unresolved) continue;
            switch (entry.kind) {
                .duplicate_guid, .invalid_guid, .unmatched_key => continue,
                .unit_mismatch => if (entry.field == null) continue,
                else => {},
            }
            var found = false;
            for ([_]?result_mod.Locator{ entry.from, entry.to }) |locator| {
                const row = if (locator) |loc| base.byId(loc.id) orelse continue else continue;
                if (!table.flagsOf(row.type_id).root) continue;
                try unresolved.put(a, row.slot, {});
                found = true;
            }
            if (!found) return error.CensusUncertified;
        }
    }
    try census.indexFromAudit(a, &base, table, control);
    census.unresolved = try a.alloc(u32, unresolved.count());
    var slots = unresolved.keyIterator();
    for (census.unresolved, 0..) |*slot, i| {
        try control.check(.traversal, i);
        slot.* = slots.next().?.*;
    }
    return census;
}

fn setupDelta(run: *Run, from: Endpoint, scratch: std.mem.Allocator, delta: *delta_mod.Delta) !bool {
    const l = run.sides[0].borrow;
    const r = run.sides[1].borrow;
    const request = run.request;
    const defaults: types.Limits = .{};
    const control = request.control;
    const x = &run.result.execution;
    if (l.snapshot.reader.file != r.snapshot.reader.file or l.schema() != r.schema()) return false;
    x.fast_path_eligible = true;
    x.fast_path_fallback = if (request.fast_path == .off) "disabled" else if (request.limits.depth != defaults.depth) "depth_limit" else if (request.limits.work != 0 or request.cancel_at_work != 0) "work_limit" else if (request.limits.roots != 0) "root_limit" else if (run.categories.contains(.provenance)) "provenance" else "";
    if (x.fast_path_fallback.len != 0) return false;
    const cache = from.census orelse {
        x.fast_path_fallback = "census_unavailable";
        return false;
    };

    var touched: delta_mod.Slots = .empty;
    const table = run.sides[0].table;
    for ([_]*const pin.Borrow{ l, r }) |borrow| delta_mod.touchedSlots(borrow, &touched, scratch, control, request.limits.walk_rows) catch |err| switch (err) {
        error.WalkOverflow => {
            x.fast_path_fallback = "walk_overflow";
            return false;
        },
        else => return err,
    };
    if (request.mode == .semantic) {
        var snapshot: pin.Snapshot = undefined;
        const base = census_mod.baseBorrow(l, &snapshot);
        var slots = touched.keyIterator();
        while (slots.next()) |slot| for ([_]*const pin.Borrow{ &base, l, r }) |borrow| {
            try control.check(.walk, slot.*);
            const row = borrow.rowAt(slot.*) orelse continue;
            const flags = table.flagsOf(row.type_id);
            if (flags.global_context or !census_mod.covered(flags)) {
                x.fast_path_fallback = if (flags.global_context) "global_context" else "unindexed_target";
                return false;
            }
        };
    }

    const census = cache.get(cache.context, l, table, control, request.abort_endpoints) catch |err| {
        x.fast_path_fallback = switch (err) {
            error.CensusUnavailable => "census_unavailable",
            error.CensusBuildBusy => "census_build_busy",
            error.CensusPublishBusy => "census_publish_busy",
            error.CensusOwnerCapped => "census_owner_capped",
            error.CensusUncertified => "unresolved_base",
            else => return err,
        };
        return false;
    };
    if (run.categories.intersectWith(census.uncertified).count() != 0) {
        x.fast_path_fallback = "unresolved_base";
        return false;
    }
    delta.* = .{
        .a = scratch,
        .census = census,
        .borrows = .{ l, r },
        .table = run.sides[0].table,
        .control = request.control,
        .touched = touched,
    };
    delta.build(request.mode, run.categories, request.limits) catch |err| {
        x.fast_path_fallback = switch (err) {
            error.GlobalContext => "global_context",
            error.WalkOverflow => "walk_overflow",
            error.DeltaFallback => "unindexed_target",
            else => return err,
        };
        return false;
    };
    x.fast_path = true;
    x.walk_passes = delta.passes;
    x.walk_marked = delta.marked.count();
    x.affected_roots = delta.affected_slots.count();
    return true;
}

fn prepareAttachments(run: *Run) !void {
    for (&run.sides, 0..) |*side, i| {
        side.evidence.attachments = if (run.delta) |delta|
            &delta.census.attachments
        else if (run.audit_base and i == 1)
            &run.sides[0].attachments
        else blk: {
            try side.attachments.build(&side.evidence, side.attachment_slots.items, side.roots);
            break :blk &side.attachments;
        };
    }
}

fn execute(run: *Run) !void {
    const a = run.a;
    const result = run.result;
    const limits = run.request.limits;
    const implicit_pairs = if (run.delta) |delta| delta.implicitPairs() else 0;
    for (&run.sides, 0..) |*s, i| {
        s.roots = if (i == 1 and run.audit_base)
            run.sides[0].roots
        else if (run.delta) |delta|
            try a.dupe(identity.Root, delta.roots[i])
        else
            try identity.scanRoots(a, s.borrow, s.table, &run.work, limits.roots, if (run.request.mode == .semantic) &s.attachment_slots else null);
        result.counts.roots[i] = implicit_pairs + s.roots.len;
    }
    result.execution.phase_ns.roots = run.lap();
    try identity.joinInto(&run.join, a, run.sides[0].roots, run.sides[1].roots, run.request.control);
    for (&run.sides) |*s| {
        s.evidence = try ev.Evidence.init(a, s.borrow, s.table, &run.work, &run.join.duplicates, limits.memo_entries, limits.depth);
        s.evidence_ready = true;
    }
    // An exhausted work allowance at any phase keeps what is proved and
    // marks every requested category partial.
    var stopped = false;
    if (run.request.mode == .semantic) {
        prepareAttachments(run) catch |err| switch (err) {
            error.WorkLimit => stopped = true,
            else => return err,
        };
        if (!stopped) identity.pairRoles(a, &run.join, run.sides[0].roots, run.sides[1].roots, &run.sides[0].evidence, &run.sides[1].evidence) catch |err| switch (err) {
            error.WorkLimit => stopped = true,
            else => return err,
        };
        for (run.join.pairs.items, 0..) |pair, i| {
            try run.request.control.rows(.traversal, i);
            result.counts.owner_path_pairs += @intFromBool(pair.method == .owner_path);
        }
    }
    const join = &run.join;
    result.counts.paired = implicit_pairs + join.pairs.items.len;
    result.counts.added = join.added.items.len;
    result.counts.removed = join.removed.items.len;
    result.counts.duplicate_groups = join.groups.items.len;
    result.counts.invalid = .{ join.invalid_from.items.len, join.invalid_to.items.len };
    result.counts.unmatched = .{ join.unmatched_from.items.len, join.unmatched_to.items.len };
    result.execution.phase_ns.join = run.lap();

    try identityEntries(run);

    if (run.request.mode == .semantic and !stopped) {
        prepare(run) catch |err| switch (err) {
            error.WorkLimit => stopped = true,
            else => return err,
        };
        result.execution.phase_ns.prepare = run.lap();
    }
    try run.pair_product.ensureTotalCapacity(a, join.pairs.items.len);
    for (join.pairs.items, 0..) |_, i| {
        try run.request.control.rows(.traversal, i);
        run.pair_product.appendAssumeCapacity(null);
    }
    run.pair_is_product = try std.DynamicBitSetUnmanaged.initEmpty(a, join.pairs.items.len);
    if (run.request.head and run.request.group == .none and !stopped and result.unit_status.items.len == 0) {
        if (run.delta) |delta| {
            if (delta.selected.count() + delta.extra.count() > 2048) {
                try executeHead(run);
                collectExecution(run);
                return;
            }
        }
    }
    pairs: {
        if (stopped) break :pairs;
        const evidence = try run.a.alloc(PairEvidence, @min(batch_pairs, join.pairs.items.len));
        defer run.a.free(evidence);
        var start: usize = 0;
        while (start < join.pairs.items.len) : (start += batch_pairs) {
            try run.request.control.check(.traversal, start);
            const chunk = join.pairs.items[start..@min(start + batch_pairs, join.pairs.items.len)];
            const batch = evidence[0..chunk.len];
            prepareBatch(run, chunk, batch) catch |err| switch (err) {
                // The work allowance ran out: keep what is proved, mark the rest.
                error.WorkLimit => {
                    stopped = true;
                    break :pairs;
                },
                else => return err,
            };
            for (chunk, batch, start..) |pair, *pe, i| {
                try run.request.control.rows(.traversal, i);
                processPair(run, @intCast(i), pair, pe) catch |err| switch (err) {
                    error.WorkLimit => {
                        stopped = true;
                        break :pairs;
                    },
                    else => return err,
                };
            }
        }
    }
    result.execution.phase_ns.pairs = run.lap();
    if (run.request.mode == .semantic and !stopped) {
        for (join.pairs.items, 0..) |pair, i| {
            try run.request.control.rows(.traversal, i);
            if (!run.pair_is_product.isSet(i)) continue;
            processProduct(run, @intCast(i), pair) catch |err| switch (err) {
                error.WorkLimit => {
                    stopped = true;
                    break;
                },
                else => return err,
            };
        }
        if (run.categories.contains(.provenance) and !stopped) try headerProvenance(run);
    }
    if (stopped) {
        for (&result.coverage) |*c| if (c.state != .not_requested) {
            c.state = .partial;
            c.reason = "work_limit";
        };
    }
    result.execution.phase_ns.products = run.lap();
    collectExecution(run);
}

fn checkHeadBudget(run: *const Run) !void {
    if (run.result.issues != 0 or run.result.execution.issues_dropped != 0 or
        (run.descent_ready and (run.descent.stats.visits != 0 or run.descent.stats.exhausted_limit != .none)))
        return error.HeadDeclined;
}

fn executeHead(run: *Run) !void {
    try checkHeadBudget(run);
    if (run.categories.contains(.properties)) for (&run.sides) |*side| {
        side.evidence.head_attributes = .empty;
    };
    const result = run.result;
    const control = run.request.control;
    const ls = &run.sides[0];
    const rs = &run.sides[1];
    const pairs = run.join.pairs.items;
    var type_changes: u64 = 0;
    for (pairs, 0..) |pair, i| {
        try control.rows(.traversal, i);
        const fr = ls.roots[pair.from];
        const tr = rs.roots[pair.to];
        type_changes += @intFromBool(fr.type_id != tr.type_id);
        // A product may use a type whose key is later in the sweep. Prove
        // its representation quiet before a product can depend on it.
        if (!run.categories.contains(.representation) or !ls.table.flagsOf(fr.type_id).type_product or !pairAffected(run, fr, tr)) continue;
        const index = ls.table.of(fr.type_id).representation;
        if (index == ev.none16 or rs.table.of(tr.type_id).representation != index) continue;
        const l = ls.row(fr);
        const r = rs.row(tr);
        if (!hasValue(ls.borrow, l, index) and !hasValue(rs.borrow, r, index)) continue;
        var evidence: PairEvidence = .{};
        const same = try representationSame(run, &evidence, l, r);
        if (!same.equal or same.flags.incomplete()) return error.HeadDeclined;
        try checkHeadBudget(run);
    }

    // The join emits canonical GlobalIds in order. Its owner paths sort
    // after the GlobalIds and may share the same report key.
    const global_count = pairs.len - @as(usize, @intCast(result.counts.owner_path_pairs));
    const OwnedPair = struct {
        key: []const u8,
        pair: identity.Pair,

        fn less(_: void, left: @This(), right: @This()) bool {
            return std.mem.order(u8, left.key, right.key) == .lt;
        }
    };
    const owner_pairs = try run.a.alloc(OwnedPair, pairs.len - global_count);
    defer run.a.free(owner_pairs);
    for (owner_pairs, pairs[global_count..], 0..) |*owned, pair, i| {
        try control.rows(.traversal, i);
        owned.* = .{ .key = try pairKey(run, pair), .pair = pair };
    }
    try control.sort(run.a, .traversal, OwnedPair, owner_pairs, {}, OwnedPair.less);
    const removed: usize = @intCast(result.counts.removed);
    const identities = [2][]const result_mod.Identity{ result.identity.items[0..removed], result.identity.items[removed..] };
    var positions: [2]usize = @splat(0);
    var entries: usize = 0;
    var products: usize = 0;
    for (0..pairs.len + 1) |i| {
        try control.rows(.traversal, i);
        const key = if (i < global_count) &ls.roots[pairs[i].from].guid else null;
        for (identities, &positions) |rows, *pos| {
            while (pos.* < rows.len and (key == null or std.mem.order(u8, &rows[pos.*].guid, key.?) == .lt)) : (pos.* += 1) {
                try control.rows(.traversal, pos.*);
                entries += 1;
                products += @intFromBool(rows[pos.*].product != result_mod.no_product);
            }
        }
        const key_complete = i <= global_count or i == pairs.len or
            !std.mem.eql(u8, owner_pairs[i - global_count - 1].key, owner_pairs[i - global_count].key);
        if (key_complete and entries > result.page_rows and products > result.page_rows) {
            result.counts.type_changed = type_changes;
            result.status = .head;
            break;
        }
        if (i == pairs.len) break;
        const pair = if (i < global_count) pairs[i] else owner_pairs[i - global_count].pair;
        const first_entry = result.entries.items.len;
        var evidence: PairEvidence = .{};
        try processPair(run, @intCast(i), pair, &evidence);
        if (run.request.mode == .semantic and run.pair_is_product.isSet(i)) try processProduct(run, @intCast(i), pair);
        try checkHeadBudget(run);
        const product = run.pair_product.items[i];
        if (builtin.mode == .debug) {
            // Later keys must leave this pair's entries and product final.
            const pair_key: []const u8 = if (key) |guid| guid else owner_pairs[i - global_count].key;
            for (result.entries.items[first_entry..]) |entry| {
                std.debug.assert(std.mem.eql(u8, entry.key, pair_key));
                for (entry.products) |index| std.debug.assert(product == index);
            }
            if (product) |index| {
                const row = result.products.items[index];
                std.debug.assert(std.mem.eql(u8, row.order, pair_key));
                for (row.entries.items) |entry| std.debug.assert(entry >= first_entry and entry < result.entries.items.len);
            }
        }
        for (result.entries.items[first_entry..], 0..) |entry, j| {
            try control.rows(.traversal, j);
            entries += @intFromBool(entry.section == .entity);
        }
        if (product) |index| products += @intFromBool(result.products.items[index].kept());
    }
    result.execution.phase_ns.pairs = run.lap();
}

fn collectExecution(run: *Run) void {
    const x = &run.result.execution;
    for (&run.sides) |*s| {
        const stats = s.evidence.stats;
        x.hashed_base_rows += stats.base_rows_hashed;
        x.hashed_edited_rows += stats.edited_rows_hashed;
        x.nodes_hashed += stats.nodes_hashed;
        x.memo_hits += stats.memo_hits;
        x.memo_entries += stats.memo_entries;
        x.memo_refused += stats.memo_refused;
        x.scratch_bytes += s.evidence.memoBytes() + s.roots.len * @sizeOf(identity.Root) + s.routing.bytes();
        x.routing_edges += s.routes().edge_count;
        if (s.placements_ready) x.placement_visits += s.placements.visits;
    }
    if (run.descent_ready) {
        const d = run.descent.stats;
        x.descent_visits = d.visits;
        x.verified_coordinates = d.verified_leaves;
        x.changed_coordinates = d.changed_leaves;
        x.tolerance_payload_bytes = d.payload_bytes;
        x.tolerance_exhausted = d.exhausted_limit != .none;
    }
    x.work = run.work.total();
}

/// Cursor binding: the endpoint stamps, the request and the result address.
fn resultId(result: *const Result, from: Endpoint, to: Endpoint, request: Request) u64 {
    var h = std.hash.Wyhash.init(0xc0de);
    const stamps = [_]pin.Stamp{ from.borrow.stamp(), to.borrow.stamp() };
    h.update(std.mem.asBytes(&stamps));
    h.update(std.mem.asBytes(&@intFromPtr(result)));
    h.update(&.{ @backingInt(request.mode), @backingInt(request.fast_path), @backingInt(request.group) });
    h.update(std.mem.asBytes(&result.categories.bits.mask));
    const tolerance: u64 = if (request.geometry_tolerance_metres) |t| @bitCast(t) else std.math.maxInt(u64);
    h.update(std.mem.asBytes(&tolerance));
    h.update(std.mem.asBytes(&request.limits));
    return h.final();
}

fn endpointInfo(result: *Result, endpoint: Endpoint, control: polling.Control) !result_mod.EndpointInfo {
    const borrow = endpoint.borrow;
    const stamp = borrow.stamp();
    const digest = endpoint.source_digest orelse try control.digest(.digest, borrow.snapshot.reader.file.owned);
    return .{
        .name = try result.arena().dupe(u8, endpoint.name),
        .source_digest = digest,
        .owner = stamp.owner,
        .revision = stamp.revision,
        .storage = stamp.storage,
        .schema = try result.arena().dupe(u8, borrow.schemaName()),
        .utf8_bom = borrow.encoding().utf8_bom,
        .live_rows = borrow.count(),
    };
}

// ---------------------------------------------------------------------------
// Locators and products

fn locatorOf(run: *Run, s: types.Side, root: identity.Root) !result_mod.Locator {
    const state = run.side(s);
    const raw = ev.readGuid(state.borrow, state.row(root));
    return .{
        .id = root.id,
        .type_name = state.table.typeName(root.type_id),
        .guid = try run.result.arena().dupe(u8, raw.text),
        .guid_valid = raw.valid,
    };
}

fn rowLocator(run: *Run, s: types.Side, row: pin.Row) result_mod.Locator {
    return .{ .id = row.id, .type_name = run.side(s).table.typeName(row.type_id) };
}

fn orderKey(run: *Run, root: identity.Root) ![]const u8 {
    if (root.valid) return run.result.arena().dupe(u8, &root.guid);
    return std.fmt.allocPrint(run.result.arena(), "~{s}", .{std.mem.trimEnd(u8, &root.guid, " ")});
}

fn isProduct(run: *Run, s: types.Side, root: identity.Root) bool {
    return run.side(s).table.flagsOf(root.type_id).product;
}

fn newProduct(run: *Run, method: types.Method, status: types.ProductStatus, order: []const u8, from: ?result_mod.Locator, to: ?result_mod.Locator) !u32 {
    const index: u32 = @intCast(run.result.products.items.len);
    try run.result.products.append(run.result.backing(), .{ .method = method, .status = status, .order = order, .from = from, .to = to });
    return index;
}

fn identityEntries(run: *Run) !void {
    const result = run.result;
    const join = &run.join;
    const lists = [_]struct { list: []const u32, side: types.Side, kind: types.Kind }{
        .{ .list = join.removed.items, .side = .from, .kind = .removed },
        .{ .list = join.added.items, .side = .to, .kind = .added },
    };
    try result.identity.ensureTotalCapacity(result.backing(), join.removed.items.len + join.added.items.len);
    for (lists) |item| for (item.list, 0..) |index, i| {
        try run.request.control.rows(.traversal, i);
        const root = run.side(item.side).roots[index];
        const type_name = run.side(item.side).table.typeName(root.type_id);
        const tag = try result.addIdentity(.{ .guid = root.guid, .kind = item.kind, .id = root.id, .type_name = type_name });
        if (isProduct(run, item.side, root)) {
            // Product locators and keys point into the identity row.
            const row = &result.identity.items[tag & ~result_mod.identity_tag];
            const locator: result_mod.Locator = .{ .id = root.id, .type_name = type_name, .guid = try result.arena().dupe(u8, &row.guid), .guid_valid = true };
            const p = try newProduct(run, .unpaired, if (item.kind == .added) .added else .removed, locator.guid, if (item.side == .from) locator else null, if (item.side == .to) locator else null);
            try result.products.items[p].entries.append(result.arena(), tag);
            row.product = p;
        }
    };
    for (join.groups.items, 0..) |group, i| {
        try run.request.control.rows(.traversal, i);
        var locators: std.ArrayList(result_mod.Locator) = .empty;
        var products: std.ArrayList(u32) = .empty;
        const key = try result.arena().dupe(u8, &group.guid);
        for ([_]types.Side{ .from, .to }) |s| for (if (s == .from) group.from else group.to, 0..) |index, j| {
            try run.request.control.rows(.traversal, j);
            const root = run.side(s).roots[index];
            const locator = try locatorOf(run, s, root);
            var grouped = locator;
            grouped.side = s;
            try locators.append(result.arena(), grouped);
            if (isProduct(run, s, root)) try products.append(result.arena(), try newProduct(run, .unpaired, .unresolved, key, if (s == .from) locator else null, if (s == .to) locator else null));
        };
        const e = try result.add(.{ .section = .unresolved, .kind = .duplicate_guid, .method = .unpaired, .key = key, .reason = .duplicate_guid, .locators = locators.items, .count = locators.items.len, .products = products.items });
        for (products.items, 0..) |p, j| {
            try run.request.control.rows(.traversal, j);
            try result.markUnresolved(p, .duplicate_guid, null, e);
        }
    }
    const singles = [_]struct { list: []const u32, side: types.Side, kind: types.Kind, reason: types.Reason }{
        .{ .list = join.invalid_from.items, .side = .from, .kind = .invalid_guid, .reason = .invalid_guid },
        .{ .list = join.invalid_to.items, .side = .to, .kind = .invalid_guid, .reason = .invalid_guid },
        .{ .list = join.unmatched_from.items, .side = .from, .kind = .unmatched_key, .reason = .unmatched_key },
        .{ .list = join.unmatched_to.items, .side = .to, .kind = .unmatched_key, .reason = .unmatched_key },
    };
    for (singles) |item| for (item.list, 0..) |index, i| {
        try run.request.control.rows(.traversal, i);
        const root = run.side(item.side).roots[index];
        const locator = try locatorOf(run, item.side, root);
        const key = try orderKey(run, root);
        var products: []u32 = &.{};
        var product: ?u32 = null;
        if (isProduct(run, item.side, root)) {
            product = try newProduct(run, .unpaired, .unresolved, key, if (item.side == .from) locator else null, if (item.side == .to) locator else null);
            products = try result.arena().dupe(u32, &.{product.?});
        }
        var entry: result_mod.Entry = .{
            .section = .unresolved,
            .kind = item.kind,
            .method = .unpaired,
            .key = key,
            .reason = item.reason,
            .products = products,
            .detail = if (item.kind == .unmatched_key) "opposite root scan is not identity-complete" else "",
        };
        if (item.side == .from) entry.from = locator else entry.to = locator;
        const e = try result.add(entry);
        if (product) |p| try result.markUnresolved(p, item.reason, null, e);
    };
}

// ---------------------------------------------------------------------------
// Preparation: units, tolerance, routing, fast path

fn initDescent(run: *Run, tolerance: f64) descent.Descent {
    const paired = run.result.counts.paired;
    const limits = run.request.limits;
    return .{
        .left = &run.sides[0].evidence,
        .right = &run.sides[1].evidence,
        .arena = run.result.arena(),
        .scratch = run.a,
        .tolerance = tolerance,
        .left_scale = run.sides[0].length_scale orelse 1,
        .right_scale = run.sides[1].length_scale orelse 1,
        .visit_limit = limits.effectiveToleranceVisits(paired),
        .payload_limit = limits.effectiveTolerancePayloadBytes(paired),
        .preview = limits.preview_bytes,
        .depth_limit = limits.depth,
    };
}

fn prepare(run: *Run) !void {
    const a = run.a;
    const result = run.result;
    const c = run.categories;
    const geometry = c.contains(.representation) or c.contains(.placement);
    if (geometry or c.contains(.properties)) {
        for (&run.sides) |*s| {
            s.units = try units_mod.resolve(a, &s.evidence);
            s.length_scale = s.units.lengthScale();
        }
        try compareUnits(run);
    }
    if (geometry) {
        if (run.request.geometry_tolerance_metres) |t| {
            result.tolerance = t;
            result.tolerance_source = "override";
        } else {
            const l = run.sides[0];
            const r = run.sides[1];
            if (l.units.precision != null and r.units.precision != null and l.length_scale != null and r.length_scale != null) {
                result.tolerance = @floatCast(@min(
                    l.units.placement_scale.mul(l.units.precision.?).hi,
                    r.units.placement_scale.mul(r.units.precision.?).hi,
                    types.max_tolerance_metres,
                ));
                result.tolerance_source = "declared";
            }
        }
        if (!run.length_ok) result.frame = "incompatible";
        for (&run.sides) |*s| {
            s.placements = .{ .allocator = a, .borrow = s.borrow, .table = s.table, .work = &run.work, .length_scale = s.length_scale orelse 1 };
            s.placements_ready = true;
        }
    }
    // Grouping and declared survey metadata can require exact descent even
    // when the caller did not request geometry.
    if (geometry or c.contains(.attributes)) {
        run.descent = initDescent(run, if (run.length_ok and run.angle_ok) result.tolerance else 0);
        run.descent_ready = true;
    }
    if (c.contains(.attributes)) run.equal_from = try std.DynamicBitSetUnmanaged.initEmpty(a, run.sides[0].borrow.slotBound());
    if (run.delta) |delta| {
        for (&run.sides, &delta.routes) |*s, *route| {
            s.route_patch = if (delta.routes_need_patch) route else &delta.census.routing;
            if (delta.stand_ins) s.evidence.marked = &delta.marked;
        }
    } else if (c.contains(.relationships) or c.contains(.properties) or c.contains(.representation)) {
        for (&run.sides, 0..) |*s, i| {
            if (i == 1 and run.audit_base) {
                s.route_patch = &run.sides[0].routing;
            } else {
                s.routing = try routing.build(a, &s.evidence, s.roots);
            }
        }
        if (c.contains(.relationships) and (run.sides[0].routing.boundary_gap or run.sides[1].routing.boundary_gap)) {
            if (!run.audit_base) try @import("boundary.zig").qualify(a, &run.join, .{
                .{ .evidence = &run.sides[0].evidence, .roots = run.sides[0].roots, .routes = &run.sides[0].routing },
                .{ .evidence = &run.sides[1].evidence, .roots = run.sides[1].roots, .routes = &run.sides[1].routing },
            });
            const coverage = &result.coverage[@backingInt(types.Category.relationships)];
            coverage.state = .partial;
            setCoverageReason(result, .relationships, "boundary_endpoint");
        }
        if (c.contains(.relationships) and (run.sides[0].routing.has_port_joints or run.sides[1].routing.has_port_joints)) {
            const ports = @import("port_connections.zig");
            if (try ports.route(a, &run.join, .{
                .{ .evidence = &run.sides[0].evidence, .roots = run.sides[0].roots, .routing = &run.sides[0].routing },
                .{ .evidence = &run.sides[1].evidence, .roots = run.sides[1].roots, .routing = &run.sides[1].routing },
            }, run.audit_base)) {
                const coverage = &result.coverage[@backingInt(types.Category.relationships)];
                coverage.state = .partial;
                setCoverageReason(result, .relationships, "port_ownership");
            }
        }
    }
}

fn unitText(run: *Run, unit: units_mod.Unit) ![]const u8 {
    return switch (unit.state) {
        .resolved => std.fmt.allocPrint(run.result.arena(), "scale {e} offset {e} (#{d})", .{ unit.scale, unit.offset, unit.id }),
        .contextual => std.fmt.allocPrint(run.result.arena(), "context-dependent (#{d})", .{unit.id}),
        .unresolved => std.fmt.allocPrint(run.result.arena(), "unresolved (#{d})", .{unit.id}),
        .absent => "absent",
    };
}

fn compareUnits(run: *Run) !void {
    const result = run.result;
    const l = &run.sides[0].units;
    const r = &run.sides[1].units;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(run.a);
    const control = run.request.control;
    for ([_]*const units_mod.Units{ l, r }) |list| for (list.entries.items, 0..) |entry, i| {
        try control.check(.traversal, i);
        if ((try seen.getOrPut(run.a, entry.unit_type)).found_existing) continue;
        const lu = l.get(entry.unit_type);
        const ru = r.get(entry.unit_type);
        const comparison = units_mod.compare(lu, ru);
        if (comparison == .equivalent) continue;
        const reason = if (comparison == .different) "different" else "unresolved";
        const from_unit_text = try unitText(run, lu);
        const to_unit_text = try unitText(run, ru);
        const unit_type = try result.arena().dupe(u8, entry.unit_type);
        try result.unit_status.append(result.arena(), .{ .unit_type = unit_type, .reason = reason, .from = from_unit_text, .to = to_unit_text });
        if (std.mem.eql(u8, entry.unit_type, "LENGTHUNIT")) run.length_ok = false;
        if (std.mem.eql(u8, entry.unit_type, "PLANEANGLEUNIT")) run.angle_ok = false;
        const e = try result.add(.{
            .section = .unresolved,
            .kind = .unit_mismatch,
            .method = .unpaired,
            .key = unit_type,
            .reason = .unit_mismatch,
            .detail = try std.fmt.allocPrint(result.arena(), "{s} {s}; scope project", .{ unit_type, reason }),
            .from = if (lu.id != 0) .{ .id = lu.id, .type_name = "" } else null,
            .to = if (ru.id != 0) .{ .id = ru.id, .type_name = "" } else null,
            .before = try result.textValue(from_unit_text, run.request.control),
            .after = try result.textValue(to_unit_text, run.request.control),
        });
        if (run.request.group == .same_change) if (e) |idx| {
            try run.group_overrides.put(run.a, idx, .{ .canonical = .{
                .before_digest = groups_mod.textDigest(from_unit_text),
                .after_digest = groups_mod.textDigest(to_unit_text),
            } });
        };
    };
    try control.sort(run.a, .traversal, result_mod.UnitStatus, result.unit_status.items, {}, struct {
        fn less(_: void, x: result_mod.UnitStatus, y: result_mod.UnitStatus) bool {
            return std.mem.order(u8, x.unit_type, y.unit_type) == .lt;
        }
    }.less);
}

fn pairAffected(run: *Run, from: identity.Root, to: identity.Root) bool {
    const delta = run.delta orelse return true;
    return delta.slotAffected(from.slot) or delta.slotAffected(to.slot);
}

fn productAffected(run: *Run, from: identity.Root, to: identity.Root) !bool {
    const delta = run.delta orelse return true;
    return pairAffected(run, from, to) or
        try delta.routesAffected(run.sides[0].borrow, run.sides[0].routes().of(from.slot)) or
        try delta.routesAffected(run.sides[1].borrow, run.sides[1].routes().of(to.slot));
}

// ---------------------------------------------------------------------------
// Pairs

fn sharedAttributes(table: *const ev.TypeTable, l: u16, r: u16) u16 {
    var t: ?u16 = l;
    while (t) |current| : (t = table.schema.supertypeIndex(current)) {
        if (table.schema.isA(r, current)) return table.schema.totalAttributeCount(current);
    }
    return 0;
}

fn pairKey(run: *Run, pair: identity.Pair) ![]const u8 {
    const root = run.sides[0].roots[pair.from];
    if (pair.method == .global_id) return run.result.arena().dupe(u8, &root.guid);
    return std.fmt.allocPrint(run.result.arena(), "path:{s}/{s}", .{ run.sides[0].table.typeName(root.type_id), std.mem.trimEnd(u8, &root.guid, " ") });
}

/// Root evidence of one pair, computed by each side independently: the
/// shortcut digests first, replaced by the full digests once they differ.
const PairEvidence = struct {
    parts: [3][2]?ev.Digest = @splat(.{ null, null }),
    settled: [3]bool = @splat(false),
    /// The representation decision, once made (`representationSame`).
    representation: ?descent.Same = null,
};

/// Equality of a pair's representation evidence (full digests) and its
/// merged flags. Equal shortcut digests decide at once. Otherwise the
/// descent decides equality of the full digests without hashing what both
/// sides share, so a large representation changed in one place costs only
/// that place, exactly as the full path decides it.
fn representationSame(run: *Run, pe: *PairEvidence, l: pin.Row, r: pin.Row) !descent.Same {
    if (pe.representation) |known| return known;
    const slots = &pe.parts[partIndex(.representation)];
    const ld = slots[0] orelse try run.sides[0].evidence.fastRootDigest(l, .representation, null);
    const rd = slots[1] orelse try run.sides[1].evidence.fastRootDigest(r, .representation, null);
    slots.* = .{ ld, rd };
    var flags = ld.flags;
    flags.merge(rd.flags);
    const index = run.sides[0].table.of(l.type_id).representation;
    const equal = ld.eql(rd) or (run.sides[0].evidence.marked != null and try run.descent.sameAttribute(l, r, index));
    pe.representation = .{ .equal = equal, .flags = flags };
    return pe.representation.?;
}

fn partIndex(part: ev.Part) usize {
    return @backingInt(part) - 1;
}

/// One evidence part of a pair. Equal shortcut digests are equal complete
/// content and are returned as they are. Otherwise both sides' full digests
/// are returned, so every comparison, report and descent after this point
/// sees exactly what the full path sees.
fn partDigests(run: *Run, pe: *PairEvidence, l: pin.Row, r: pin.Row, part: ev.Part, limit: ?u16) ![2]ev.Digest {
    const k = partIndex(part);
    const slots = &pe.parts[k];
    if (pe.settled[k]) return .{ slots[0].?, slots[1].? };
    const ls = &run.sides[0].evidence;
    const rs = &run.sides[1].evidence;
    const ld = slots[0] orelse try ls.fastRootDigest(l, part, limit);
    const rd = slots[1] orelse try rs.fastRootDigest(r, part, limit);
    pe.settled[k] = true;
    // Without walk marks the shortcut is off: these are the full digests.
    if (ld.eql(rd) or ls.marked == null) {
        slots.* = .{ ld, rd };
    } else slots.* = .{ try ls.rootDigest(l, part, limit), try rs.rootDigest(r, part, limit) };
    return .{ slots[0].?, slots[1].? };
}

/// Equal and complete: the only equality evidence.
fn proven(d: [2]ev.Digest) bool {
    return d[0].eql(d[1]) and !d[0].flags.incomplete() and !d[1].flags.incomplete();
}

/// The unresolved reason for incomplete evidence.
fn incompleteReason(flags: ev.Flags) types.Reason {
    if (flags.duplicate_ref or flags.invalid_ref or flags.dangling) return .incomplete_reference;
    return .over_budget;
}

/// What made the evidence incomplete, for the entry detail.
fn incompleteDetail(flags: ev.Flags) []const u8 {
    if (flags.duplicate_ref) return "reference to a duplicated GlobalId";
    if (flags.invalid_ref) return "reference to a root without a valid GlobalId";
    if (flags.dangling) return "dangling reference";
    return "deeper than limits.depth";
}

fn mergedFlags(d: [2]ev.Digest) ev.Flags {
    var flags = d[0].flags;
    flags.merge(d[1].flags);
    return flags;
}

/// Pairs per internal evidence batch.
const batch_pairs = 4096;

/// Native batches can hash To on a second thread.
fn prepareBatch(run: *Run, chunk: []const identity.Pair, out: []PairEvidence) !void {
    for (out) |*pe| pe.* = .{};
    if (run.request.mode != .semantic) return;
    const parallel = !builtin.single_threaded and chunk.len >= 64;
    // Identical audit endpoints need one digest per pair. Give each worker
    // a disjoint half and copy the evidence after both have stopped.
    const split = if (parallel) chunk.len / 2 else chunk.len;
    const from_end = if (run.audit_base) split else chunk.len;
    const to_start = if (run.audit_base) split else 0;
    const Job = struct {
        fn side(r: *Run, c: []const identity.Pair, o: []PairEvidence, failure: *?anyerror) void {
            sideBatch(r, .to, c, o) catch |err| {
                failure.* = err;
            };
        }
    };
    var failure: ?anyerror = null;
    const thread = if (parallel) std.Thread.spawn(.{}, Job.side, .{ run, chunk[to_start..], out[to_start..], &failure }) catch null else null;
    const own = sideBatch(run, .from, chunk[0..from_end], out[0..from_end]);
    if (thread) |worker| worker.join();
    try own;
    if (failure) |err| return err;
    if (thread == null) try sideBatch(run, .to, chunk[to_start..], out[to_start..]);
    if (run.audit_base) {
        for (out[0..split]) |*pe| for (&pe.parts) |*part| {
            part[1] = part[0];
        };
        for (out[split..]) |*pe| for (&pe.parts) |*part| {
            part[0] = part[1];
        };
    }
}

fn sideBatch(run: *Run, s: types.Side, chunk: []const identity.Pair, out: []PairEvidence) !void {
    for (chunk, out, 0..) |pair, *pe, i| {
        try run.request.control.rows(.hashing, i);
        try sidePair(run, s, pair, pe);
    }
}

fn sidePair(run: *Run, s: types.Side, pair: identity.Pair, pe: *PairEvidence) !void {
    const i = @backingInt(s);
    const state = &run.sides[i];
    const fr = run.sides[0].roots[pair.from];
    const tr = run.sides[1].roots[pair.to];
    if (!pairAffected(run, fr, tr)) return;
    const row = state.row(if (s == .from) fr else tr);
    const same = std.mem.eql(u8, run.sides[0].table.typeName(fr.type_id), run.sides[1].table.typeName(tr.type_id));
    const shared: ?u16 = if (same) null else sharedAttributes(run.sides[0].table, fr.type_id, tr.type_id);
    if (run.categories.contains(.attributes)) pe.parts[partIndex(.attributes)][i] = try state.evidence.fastRootDigest(row, .attributes, shared);
    if (run.categories.contains(.representation) and run.length_ok and run.angle_ok) pe.parts[partIndex(.representation)][i] = try state.evidence.fastRootDigest(row, .representation, null);
    if (run.categories.contains(.provenance)) pe.parts[partIndex(.provenance)][i] = try state.evidence.fastRootDigest(row, .provenance, null);
}

fn processPair(run: *Run, index: u32, pair: identity.Pair, pe: *PairEvidence) !void {
    const result = run.result;
    const ls = &run.sides[0];
    const rs = &run.sides[1];
    const fr = ls.roots[pair.from];
    const tr = rs.roots[pair.to];
    const l = ls.row(fr);
    const r = rs.row(tr);
    const is_product = ls.table.flagsOf(l.type_id).product or rs.table.flagsOf(r.type_id).product;
    if (is_product) run.pair_is_product.set(index);
    // Most pairs are equal: decide that from the evidence before any
    // result bytes are allocated for them.
    if (try pairQuiet(run, pair, l, r, is_product, pe)) return;
    const key = try pairKey(run, pair);
    const from_locator = try locatorOf(run, .from, fr);
    const to_locator = try locatorOf(run, .to, tr);
    var product: ?u32 = null;
    if (is_product) {
        product = try newProduct(run, pair.method, .changed, key, from_locator, to_locator);
        run.pair_product.items[index] = product;
    }
    const products: []u32 = if (product) |p| try result.arena().dupe(u32, &.{p}) else &.{};
    const lname = ls.table.typeName(l.type_id);
    const rname = rs.table.typeName(r.type_id);
    if (!std.mem.eql(u8, lname, rname)) {
        result.counts.type_changed += 1;
        const e = (try result.add(.{ .section = .entity, .kind = .type_changed, .method = pair.method, .key = key, .from = from_locator, .to = to_locator, .before = try result.textValue(lname, run.request.control), .after = try result.textValue(rname, run.request.control), .products = products })).?;
        if (run.request.group == .same_change) {
            try run.group_overrides.put(run.a, e, .{ .canonical = .{
                .before_digest = groups_mod.textDigest(lname),
                .after_digest = groups_mod.textDigest(rname),
            } });
        }
        if (product) |p| {
            result.products.items[p].type_changed = true;
            try result.products.items[p].entries.append(result.arena(), e);
        }
    }
    if (pair.method == .owner_path) {
        const e = try result.add(.{ .section = .entity, .kind = .identity_changed, .method = .owner_path, .key = key, .from = from_locator, .to = to_locator, .before = try result.textValue(from_locator.guid, run.request.control), .after = try result.textValue(to_locator.guid, run.request.control), .subkey = 0 });
        if (run.request.group == .same_change) if (e) |idx| {
            try run.group_overrides.put(run.a, idx, .{ .canonical = .{
                .before_digest = groups_mod.textDigest(from_locator.guid),
                .after_digest = groups_mod.textDigest(to_locator.guid),
            } });
        };
    }
    if (run.request.mode != .semantic) return;
    if (!pairAffected(run, fr, tr)) return;
    const shared: ?u16 = if (std.mem.eql(u8, lname, rname)) null else sharedAttributes(ls.table, l.type_id, r.type_id);
    if (run.categories.contains(.attributes)) try attributes(run, l, r, key, pair.method, from_locator, to_locator, product, shared, pe);
    if (run.categories.contains(.representation)) try representation(run, l, r, key, pair.method, from_locator, to_locator, product, pe);
    if (run.categories.contains(.placement) and product != null) try placementPair(run, l, r, key, pair.method, from_locator, to_locator, product.?);
    if (run.categories.contains(.provenance)) try provenancePair(run, l, r, key, from_locator, to_locator, pe);
}

/// True when the pair phase would emit nothing for this pair.
fn pairQuiet(run: *Run, pair: identity.Pair, l: pin.Row, r: pin.Row, is_product: bool, pe: *PairEvidence) !bool {
    if (pair.method != .global_id) return false;
    const ls = &run.sides[0];
    const rs = &run.sides[1];
    if (!std.mem.eql(u8, ls.table.typeName(l.type_id), rs.table.typeName(r.type_id))) return false;
    if (run.request.mode != .semantic) return true;
    if (!pairAffected(run, ls.roots[pair.from], rs.roots[pair.to])) return true;
    if (run.categories.contains(.attributes)) {
        if (!proven(try partDigests(run, pe, l, r, .attributes, null))) return false;
        if (l.slot < run.equal_from.bit_length) run.equal_from.set(l.slot);
    }
    if (run.categories.contains(.representation)) {
        const index = ls.table.of(l.type_id).representation;
        if (index != ev.none16 and (hasValue(ls.borrow, l, index) or hasValue(rs.borrow, r, index))) {
            if (!run.length_ok or !run.angle_ok) return false;
            const s = try representationSame(run, pe, l, r);
            if (!s.equal or s.flags.incomplete()) return false;
        }
    }
    if (run.categories.contains(.placement) and is_product) {
        const index = ls.table.of(l.type_id).placement;
        if (hasPlacement(ls.borrow, l, index) or hasPlacement(rs.borrow, r, index)) {
            if (!run.length_ok) return false;
            const pl = try ls.placements.ofProduct(l);
            const pr = try rs.placements.ofProduct(r);
            if (pl.uncertainOrigin() or pr.uncertainOrigin()) return false;
            if (pl.status != pr.status or (pl.status != .ok and pl.status != .absent)) return false;
            if (pl.status == .ok) {
                const d = placement.frameDelta(&pl.transform, ls.units.placement_scale, &pr.transform, rs.units.placement_scale);
                const limit = @max(run.result.tolerance, placement_floor);
                if (d.translation > limit or d.basis > limit) return false;
            }
        }
    }
    if (run.categories.contains(.provenance)) {
        if (!proven(try partDigests(run, pe, l, r, .provenance, null))) return false;
    }
    return true;
}

const AttributePair = struct {
    l: pin.Row,
    r: pin.Row,
    index: u16,
    before: []const u8,
    after: []const u8,

    fn read(run: *Run, l: pin.Row, r: pin.Row, index: u16) AttributePair {
        return .{
            .l = l,
            .r = r,
            .index = index,
            .before = run.sides[0].borrow.attribute(l, index) orelse "",
            .after = run.sides[1].borrow.attribute(r, index) orelse "",
        };
    }

    fn atStep(run: *Run, step: descent.Step) AttributePair {
        return read(run, run.sides[0].borrow.byId(step.from).?, run.sides[1].borrow.byId(step.to).?, step.attribute);
    }

    fn references(self: AttributePair) bool {
        const left = lazy.scan(self.before) orelse return false;
        if (left.kind != .ref) return false;
        const right = lazy.scan(self.after) orelse return false;
        return right.kind == .ref;
    }

    /// Group-only descent must share the comparison's allowances, even when a
    /// property definition needs exact answers and geometry uses tolerance.
    fn groupOutcome(self: AttributePair, run: *Run) !descent.Outcome {
        if (run.descent.tolerance == 0) return run.descent.attribute(self.l, self.r, self.index);

        // Keep tolerance-dependent memoized verdicts separate.
        var exact = initDescent(run, 0);
        defer exact.deinit();
        exact.stats = run.descent.stats;
        defer run.descent.stats = exact.stats;
        return exact.attribute(self.l, self.r, self.index);
    }
};

fn attributes(run: *Run, l: pin.Row, r: pin.Row, key: []const u8, method: types.Method, fl: result_mod.Locator, tl: result_mod.Locator, product: ?u32, shared: ?u16, pe: *PairEvidence) !void {
    const result = run.result;
    const le = &run.sides[0].evidence;
    const re = &run.sides[1].evidence;
    const roots = try partDigests(run, pe, l, r, .attributes, shared);
    if (proven(roots)) {
        if (shared == null and l.slot < run.equal_from.bit_length) run.equal_from.set(l.slot);
        return;
    }
    // A relationship root's unresolved attributes leave its memberships unproved.
    const also: ?types.Category = if (run.sides[0].table.flagsOf(l.type_id).relationship and run.categories.contains(.relationships)) .relationships else null;
    const info = run.sides[0].table.of(l.type_id);
    const rinfo = run.sides[1].table.of(r.type_id);
    const exact = run.sides[0].table.flagsOf(l.type_id).pset_definition;
    const geometry = run.categories.contains(.representation) or run.categories.contains(.placement);
    const verify_geometry = !exact and geometry and run.length_ok and run.angle_ok;
    const count = shared orelse @max(le.borrow.attributeCount(l), re.borrow.attributeCount(r));
    var index: u16 = 0;
    while (index < count) : (index += 1) {
        if (index < 64 and (info.excluded | rinfo.excluded) & (@as(u64, 1) << @intCast(index)) != 0) continue;
        const pair: [2]ev.Digest = .{ try le.attributeDigest(l, index), try re.attributeDigest(r, index) };
        if (proven(pair)) continue;
        const name = run.sides[0].table.schema.attributeNameAt(l.type_id, index) orelse "";
        const incomplete = pair[0].flags.incomplete() or pair[1].flags.incomplete();
        const reason = incompleteReason(mergedFlags(pair));
        // An attribute that reaches anonymous geometry (grid axes, styled
        // items) gets the same descent as representations: equal under
        // tolerance is equal, and an exhausted allowance is unresolved.
        // Property definitions stay exact, as the property category is.
        var witness = AttributePair.read(run, l, r, index);
        const survey = info.flags.project and index == ev.project_contexts and (le.attachments.contains(l.slot) or re.attachments.contains(r.slot));
        const verify = verify_geometry or survey;
        var operation_records = false;
        var path: []const descent.Step = &.{};
        var aggregate_path: ?[]const descent.Step = null;
        // Direct aggregates are already available to grouping. Only paired
        // references need a separate search when the entry stays at the root.
        const descend = !incomplete and (if (verify)
            std.mem.indexOfScalar(u8, witness.before, '#') != null
        else
            run.request.group == .same_change and witness.references());
        if (descend) {
            const outcome = if (verify)
                try run.descent.attribute(l, r, index)
            else
                try witness.groupOutcome(run);
            switch (outcome.verdict) {
                .equal, .within => if (verify) continue,
                .changed => {
                    if (outcome.operation_records) {
                        operation_records = true;
                        witness.before = outcome.before;
                        witness.after = outcome.after;
                    }
                    if (run.request.group == .same_change and !survey) aggregate_path = aggregatePath(outcome.path);
                    // A nested attribute is a verifiable witness. Read its full
                    // text so previews and valueChunk share the same source.
                    if (verify and outcome.path.len > 1) {
                        path = outcome.path;
                        const attrs = descent.attributePath(path);
                        if (attrs.len > 1) witness = AttributePair.atStep(run, attrs[attrs.len - 1]);
                    }
                },
                .unresolved => {
                    if (outcome.reason == .tolerance_unresolved) result.execution.unverified_scopes += 1;
                    const limit_reason = outcomeCoverageReason(outcome);
                    const e = try result.add(.{
                        .section = .unresolved,
                        .kind = types.kindOfReason(outcome.reason),
                        .method = method,
                        .key = key,
                        .from = fl,
                        .to = tl,
                        .attribute = .{ .index = index, .name = name },
                        .path = outcome.path,
                        .reason = outcome.reason,
                        .detail = limit_reason,
                        .subkey = index,
                        .products = if (product) |p| try result.arena().dupe(u32, &.{p}) else &.{},
                    });
                    try unresolvedIn(run, product, outcome.reason, .attributes, also, e, limit_reason);
                    continue;
                },
            }
        }
        // Compute the group override BEFORE adding the entry so work exhaustion
        // inside list-delta computation never leaves a raw-ID group behind.
        var group_ov: ?groups_mod.Override = null;
        if (run.request.group == .same_change) {
            if (survey) {
                // The forward context SET alone cannot describe an inverse
                // operation change. Keep its witness and the complete digests.
                group_ov = .{ .canonical = .{ .before_digest = pair[0].bytes, .after_digest = pair[1].bytes, .path = path } };
            } else if (incomplete) {
                group_ov = .{ .canonical = .{
                    .before_digest = groups_mod.trimmedTextDigest(witness.before),
                    .after_digest = groups_mod.trimmedTextDigest(witness.after),
                } };
            } else {
                group_ov = try attributeGroup(run, pair, path, aggregate_path, witness);
            }
        }
        const entry: result_mod.Entry = .{
            .section = if (incomplete) .unresolved else .entity,
            .kind = if (incomplete) types.kindOfReason(reason) else .attribute_changed,
            .method = method,
            .key = key,
            .from = fl,
            .to = tl,
            .attribute = .{ .index = index, .name = name },
            .path = path,
            .before = if (operation_records) try result.textValue(witness.before, run.request.control) else try result.value(witness.before, "", run.request.control),
            .after = if (operation_records) try result.textValue(witness.after, run.request.control) else try result.value(witness.after, "", run.request.control),
            .reason = if (incomplete) reason else null,
            .detail = if (incomplete) incompleteDetail(mergedFlags(pair)) else "",
            .subkey = index,
            .products = if (product) |p| try result.arena().dupe(u32, &.{p}) else &.{},
            .source = if (operation_records) null else .{ .from = witness.l.id, .to = witness.r.id, .attribute = witness.index },
        };
        const e = try result.add(entry);
        if (group_ov) |ov| if (e) |entry_idx| try run.group_overrides.put(run.a, entry_idx, ov);
        if (incomplete) {
            try unresolvedIn(run, product, reason, .attributes, also, e, if (reason == .over_budget) "depth_limit" else "");
        } else if (product) |p| try result.attribute(p, .attributes, index, e);
    }
}

/// Group at the first aggregate. An ordered position or a SET/BAG matching
/// witness below it identifies only part of the changed member.
fn aggregatePath(path: []const descent.Step) ?[]const descent.Step {
    for (path, 0..) |step, i| {
        if (step.aggregate) return path[0 .. i + 1];
    }
    return null;
}

fn attributeGroup(run: *Run, pair: [2]ev.Digest, path: []const descent.Step, aggregate_path: ?[]const descent.Step, witness: AttributePair) !groups_mod.Override {
    const le = &run.sides[0].evidence;
    const re = &run.sides[1].evidence;
    const result = run.result;
    const control = run.request.control;
    const attrs = descent.attributePath(path);
    const scope = aggregate_path orelse attrs;
    // A scalar witness remains the entry's source, even when its group
    // describes an insertion, removal or replacement of entire members.
    const replace = scope.len != attrs.len;
    const values = if (replace) AttributePair.atStep(run, scope[scope.len - 1]) else witness;
    if (try groups_mod.computeListDelta(result.arena(), run.a, le, re, values.before, values.after, result.preview_bytes, control)) |delta| {
        return .{ .list_delta = .{ .delta = delta, .path = if (scope.len > 1) scope else &.{} } };
    }
    // Pure reorders have no multiset delta. Key and display both ordered
    // lists, including members beyond the first mismatching position.
    const digests = if (scope.len > 1) [2]ev.Digest{
        try le.attributeDigest(values.l, values.index),
        try re.attributeDigest(values.r, values.index),
    } else pair;
    return .{ .canonical = .{
        .path = if (aggregate_path != null and scope.len == 1) &.{} else aggregate_path orelse path,
        .before_digest = digests[0].bytes,
        .after_digest = digests[1].bytes,
        .replace_values = replace,
        .before_value = if (replace) try result.value(values.before, "", control) else null,
        .after_value = if (replace) try result.value(values.after, "", control) else null,
    } };
}

fn setCoverageReason(result: *Result, category: types.Category, reason: []const u8) void {
    if (reason.len == 0) return;
    const c = &result.coverage[@backingInt(category)];
    if (c.state != .not_requested and c.reason.len == 0) c.reason = reason;
}

fn outcomeCoverageReason(outcome: descent.Outcome) []const u8 {
    if (outcome.reason == .tolerance_unresolved) return outcome.exhausted_limit.reason();
    if (outcome.reason == .over_budget) return "depth_limit";
    return "";
}

/// Record an unresolved check on its product, or on the category coverage
/// when no product owns it. `also` names a second category it leaves
/// unproved (a relationship root's members).
fn unresolvedIn(run: *Run, product: ?u32, reason: types.Reason, category: types.Category, also: ?types.Category, entry: ?u32, coverage_reason: []const u8) !void {
    if (product) |p| try run.result.markUnresolved(p, reason, category, entry) else partialCoverage(run.result, category);
    setCoverageReason(run.result, category, coverage_reason);
    if (also) |c| {
        partialCoverage(run.result, c);
        setCoverageReason(run.result, c, coverage_reason);
    }
}

fn partialCoverage(result: *Result, category: types.Category) void {
    const c = &result.coverage[@backingInt(category)];
    if (c.state == .not_requested) return;
    c.unresolved += 1;
    c.state = .partial;
}

fn hasValue(borrow: *const pin.Borrow, row: pin.Row, index: u16) bool {
    if (index == ev.none16) return false;
    const raw = borrow.attribute(row, index) orelse return false;
    const value = lazy.scan(raw) orelse return false;
    return value.kind != .omitted;
}

fn representation(run: *Run, l: pin.Row, r: pin.Row, key: []const u8, method: types.Method, fl: result_mod.Locator, tl: result_mod.Locator, product: ?u32, pe: *PairEvidence) !void {
    const result = run.result;
    const ls = &run.sides[0];
    const rs = &run.sides[1];
    const index = ls.table.of(l.type_id).representation;
    const rindex = rs.table.of(r.type_id).representation;
    if (index == ev.none16 or rindex != index) return;
    if (!hasValue(ls.borrow, l, index) and !hasValue(rs.borrow, r, rindex)) return;
    const is_type = ls.table.flagsOf(l.type_id).type_product;
    if (!run.length_ok or !run.angle_ok) return unresolvedIn(run, product, .unit_mismatch, .representation, null, null, "");
    const s = try representationSame(run, pe, l, r);
    if (s.equal and !s.flags.incomplete()) return;
    // Equal but incomplete digests prove nothing; differing ones descend.
    const outcome: descent.Outcome = if (s.equal)
        .{ .verdict = .unresolved, .reason = incompleteReason(s.flags) }
    else
        try run.descent.attribute(l, r, index);
    const products: []u32 = if (product) |p| try result.arena().dupe(u32, &.{p}) else &.{};
    const route = if (is_type) "RepresentationMaps" else "Representation";
    switch (outcome.verdict) {
        .equal, .within => {},
        .changed => {
            var shape_ov: ?groups_mod.ShapePair = null;
            if (run.request.group == .same_change) {
                const has_before = hasValue(ls.borrow, l, index);
                const has_after = hasValue(rs.borrow, r, rindex);
                const digests = try partDigests(run, pe, l, r, .representation, null);
                shape_ov = .{
                    .before = if (has_before) digests[0].bytes else null,
                    .after = if (has_after) digests[1].bytes else null,
                };
            }
            const e = (try result.add(.{
                .section = .representation,
                .kind = .representation_changed,
                .method = method,
                .key = key,
                .from = fl,
                .to = tl,
                .path = outcome.path,
                .routes = try result.arena().dupe([]const u8, &.{route}),
                .before = try result.value(outcome.before, "", run.request.control),
                .after = try result.value(outcome.after, "", run.request.control),
                .products = products,
            })).?;
            if (shape_ov) |sh| try run.group_overrides.put(run.a, e, .{ .shape = sh });
            if (product) |p| {
                try result.attribute(p, .representation, 0, e);
                try run.product_representation.put(run.a, p, e);
            }
            if (is_type) try run.type_representation.put(run.a, l.slot, .{ .outcome = outcome, .entry = e });
        },
        .unresolved => {
            if (outcome.reason == .tolerance_unresolved) result.execution.unverified_scopes += 1;
            const limit_reason = outcomeCoverageReason(outcome);
            const detail = if (limit_reason.len != 0)
                try std.fmt.allocPrint(result.arena(), "representation: {s}", .{limit_reason})
            else
                "representation";
            const e = try result.add(.{
                .section = .unresolved,
                .kind = types.kindOfReason(outcome.reason),
                .method = method,
                .key = key,
                .from = fl,
                .to = tl,
                .path = outcome.path,
                .reason = outcome.reason,
                .detail = detail,
                .products = products,
            });
            try unresolvedIn(run, product, outcome.reason, .representation, null, e, limit_reason);
            if (is_type) try run.type_representation.put(run.a, l.slot, .{ .outcome = outcome, .entry = e });
        },
    }
}

fn transformText(run: *Run, t: placement.Transform, scale: f64) ![]const u8 {
    const o = t.origin;
    const x = t.axes[0];
    const z = t.axes[2];
    return std.fmt.allocPrint(run.result.arena(), "origin_m ({d}, {d}, {d}) x ({d}, {d}, {d}) z ({d}, {d}, {d})", .{ o[0] * scale, o[1] * scale, o[2] * scale, x[0], x[1], x[2], z[0], z[1], z[2] });
}

/// Composition round-off floor for exact placement comparison.
const placement_floor: f64 = 1e-9;

// An unparseable ObjectPlacement must reach ofProduct for an unsupported
// result. Only a missing attribute or an explicit $ can skip evaluation.
fn hasPlacement(borrow: *const pin.Borrow, row: pin.Row, index: u16) bool {
    if (index == ev.none16) return false;
    const raw = borrow.attribute(row, index) orelse return false;
    const value = lazy.scan(raw) orelse return true;
    return value.kind != .omitted;
}

fn placementPair(run: *Run, l: pin.Row, r: pin.Row, key: []const u8, method: types.Method, fl: result_mod.Locator, tl: result_mod.Locator, product: u32) !void {
    const result = run.result;
    const ls = &run.sides[0];
    const rs = &run.sides[1];
    const li = ls.table.of(l.type_id).placement;
    const ri = rs.table.of(r.type_id).placement;
    if (!hasPlacement(ls.borrow, l, li) and !hasPlacement(rs.borrow, r, ri)) return;
    if (!run.length_ok) return result.markUnresolved(product, .unit_mismatch, .placement, null);
    const pl = try ls.placements.ofProduct(l);
    const pr = try rs.placements.ofProduct(r);
    const products = try result.arena().dupe(u32, &.{product});
    if (pl.status == .absent and pr.status == .absent) return;
    var status = if (pl.status != .ok and pl.status != .absent) pl.status else pr.status;
    const limit = @max(result.tolerance, placement_floor);
    if (pl.status == .ok and pr.status == .ok) {
        const d = placement.frameDelta(&pl.transform, ls.units.placement_scale, &pr.transform, rs.units.placement_scale);
        // A rotation alone can prove a change even when the origin is unreliable.
        if (d.basis <= limit) {
            if (pl.uncertainOrigin() or pr.uncertainOrigin()) {
                status = .unsupported;
            } else if (d.translation <= limit) return;
        }
    }
    if (status != .ok and status != .absent) {
        const reason: types.Reason = if (status == .cycle) .cycle_unresolved else .unsupported;
        const e = try result.add(.{ .section = .unresolved, .kind = types.kindOfReason(reason), .method = method, .key = key, .from = fl, .to = tl, .reason = reason, .detail = try std.fmt.allocPrint(result.arena(), "placement {s}", .{@tagName(status)}), .products = products });
        return result.markUnresolved(product, reason, .placement, e);
    }
    const lscale = ls.length_scale orelse 1;
    const rscale = rs.length_scale orelse 1;
    const before_text = if (pl.status == .ok) try transformText(run, pl.reported(), lscale) else "absent";
    const after_text = if (pr.status == .ok) try transformText(run, pr.reported(), rscale) else "absent";
    const e = (try result.add(.{
        .section = .placement,
        .kind = .placement_changed,
        .method = method,
        .key = key,
        .from = fl,
        .to = tl,
        .before = try result.textValue(before_text, run.request.control),
        .after = try result.textValue(after_text, run.request.control),
        .detail = try std.fmt.allocPrint(result.arena(), "tolerance_m {e}", .{limit}),
        .products = products,
    })).?;
    if (run.request.group == .same_change) {
        try run.group_overrides.put(run.a, e, .{ .canonical = .{
            .before_digest = groups_mod.textDigest(before_text),
            .after_digest = groups_mod.textDigest(after_text),
        } });
    }
    try result.attribute(product, .placement, 0, e);
}

fn provenancePair(run: *Run, l: pin.Row, r: pin.Row, key: []const u8, fl: result_mod.Locator, tl: result_mod.Locator, pe: *PairEvidence) !void {
    const result = run.result;
    const ls = &run.sides[0];
    const rs = &run.sides[1];
    const roots = try partDigests(run, pe, l, r, .provenance, null);
    if (proven(roots)) return;
    // Equal but incomplete owner histories (a dangling or unkeyed reference)
    // are unresolved provenance, grouped like changes.
    const unresolved: ?types.Reason = if (roots[0].eql(roots[1])) incompleteReason(mergedFlags(roots)) else null;
    const li = ls.table.of(l.type_id).owner_history;
    const ri = rs.table.of(r.type_id).owner_history;
    const lraw = if (li == ev.none16) "" else ls.borrow.attribute(l, li) orelse "";
    const rraw = if (ri == ev.none16) "" else rs.borrow.attribute(r, ri) orelse "";
    const lid: u64 = if (lazy.scan(lraw)) |v| (if (v.kind == .ref) v.ref else 0) else 0;
    const rid: u64 = if (lazy.scan(rraw)) |v| (if (v.kind == .ref) v.ref else 0) else 0;
    // One entry per distinct owner-history pair; roots are counted.
    const group = try run.provenance_groups.getOrPut(run.a, .{ lid, rid });
    if (group.found_existing) {
        const idx = group.value_ptr.*;
        result.entries.items[idx].count += 1;
        if (run.request.group == .same_change) {
            if (run.group_overrides.getPtr(idx)) |ov| switch (ov.*) {
                .provenance => |*prov| try prov.subjects.append(run.a, .{ .id = fl.id, .type_name = fl.type_name }),
                else => {},
            };
        }
        return;
    }
    _ = tl;
    const e = try result.add(.{
        .section = if (unresolved != null) .unresolved else .provenance,
        .kind = if (unresolved) |reason| types.kindOfReason(reason) else .owner_history_changed,
        .method = .global_id,
        .key = try std.fmt.allocPrint(result.arena(), "owner_history:{s}", .{key}),
        .from = if (lid != 0) .{ .id = lid, .type_name = "IFCOWNERHISTORY" } else null,
        .to = if (rid != 0) .{ .id = rid, .type_name = "IFCOWNERHISTORY" } else null,
        .before = try result.value(lraw, "", run.request.control),
        .after = try result.value(rraw, "", run.request.control),
        .reason = unresolved,
        .detail = if (unresolved != null) incompleteDetail(mergedFlags(roots)) else "first root by GlobalId; count = roots sharing this owner-history pair",
        .count = 1,
    });
    if (unresolved != null) partialCoverage(result, .provenance);
    const index = e orelse {
        _ = run.provenance_groups.remove(.{ lid, rid });
        return;
    };
    group.value_ptr.* = index;
    if (run.request.group == .same_change) {
        var subjects: std.ArrayList(groups_mod.Subject) = .empty;
        errdefer subjects.deinit(run.a);
        try subjects.append(run.a, .{ .id = fl.id, .type_name = fl.type_name });
        try run.group_overrides.put(run.a, index, .{ .provenance = .{
            .before_digest = roots[0].bytes,
            .after_digest = roots[1].bytes,
            .subjects = subjects,
        } });
    }
}

// ---------------------------------------------------------------------------
// Products: relationships, properties, type representation routes

fn processProduct(run: *Run, index: u32, pair: identity.Pair) !void {
    const fr = run.sides[0].roots[pair.from];
    const tr = run.sides[1].roots[pair.to];
    if (!try productAffected(run, fr, tr)) return;
    const product = run.pair_product.items[index] orelse blk: {
        if (try productQuiet(run, fr, tr)) return;
        const key = try pairKey(run, pair);
        const p = try newProduct(run, pair.method, .changed, key, try locatorOf(run, .from, fr), try locatorOf(run, .to, tr));
        run.pair_product.items[index] = p;
        break :blk p;
    };
    const key = run.result.products.items[product].order;
    const fl = run.result.products.items[product].from.?;
    const tl = run.result.products.items[product].to.?;
    if (run.categories.contains(.relationships)) try relationships(run, fr.slot, tr.slot, key, pair.method, fl, tl, product);
    if (run.categories.contains(.properties)) try properties(run, fr.slot, tr.slot, key, pair.method, fl, tl, product);
    if (run.categories.contains(.representation) and run.length_ok and run.angle_ok) try typeRoute(run, fr.slot, tr.slot, key, pair.method, fl, tl, product);
}

/// True when the products phase would emit nothing for this pair.
fn productQuiet(run: *Run, fr: identity.Root, tr: identity.Root) !bool {
    if (run.categories.contains(.relationships)) {
        inline for (comptime std.enums.values(routing.Role)) |role| {
            if (role != .properties and !try roleKeysEqual(run, fr.slot, tr.slot, role)) return false;
        }
    }
    if (run.categories.contains(.properties)) {
        if (!try propertiesProven(run, fr.slot, tr.slot)) {
            if (run.result.unit_status.items.len != 0) return false;
            const ls = &run.sides[0];
            const rs = &run.sides[1];
            const lsig = try routing.signature(&ls.evidence, ls.routes(), fr.slot);
            const rsig = try routing.signature(&rs.evidence, rs.routes(), tr.slot);
            if (!lsig.proves(rsig)) return false;
        }
    }
    if (run.categories.contains(.representation) and run.length_ok and run.angle_ok) {
        if (try typeOf(&run.sides[0], fr.slot)) |lt| if (run.type_representation.get(lt)) |hit| {
            if (hit.outcome.verdict == .changed or hit.outcome.verdict == .unresolved) return false;
        };
    }
    return true;
}

fn roleKeysEqual(run: *Run, lslot: u32, rslot: u32, role: routing.Role) !bool {
    var keys: [2]std.ArrayList(routing.MemberKey) = .{ .empty, .empty };
    defer for (&keys) |*k| k.deinit(run.a);
    try collectRoleKeys(run, lslot, rslot, role, &keys);
    if (keys[0].items.len != keys[1].items.len) return false;
    for (keys[0].items, keys[1].items, 0..) |x, y, i| {
        try run.request.control.rows(.traversal, i);
        if (!x.eql(y) or x.tag == 'X') return false;
    }
    return true;
}

fn collectRoleKeys(run: *Run, lslot: u32, rslot: u32, role: routing.Role, keys: *[2]std.ArrayList(routing.MemberKey)) !void {
    const control = run.request.control;
    for (&run.sides, [_]u32{ lslot, rslot }, keys) |*state, slot, *list| {
        for (state.routes().of(slot), 0..) |edge, i| {
            try control.check(.traversal, i);
            if (edge.role == role) try list.append(run.a, try routing.memberKey(&state.evidence, edge.target));
        }
        // Compare the effective material independently on each side. Even
        // an unresolved direct assignment takes precedence over the type.
        if (role == .material and list.items.len == 0) {
            const type_slot = try typeOf(state, slot) orelse continue;
            const row = state.borrow.rowAt(type_slot) orelse continue;
            if (!state.table.flagsOf(row.type_id).type_object) continue;
            for (state.routes().of(type_slot), 0..) |edge, i| {
                try control.rows(.traversal, i);
                if (edge.role == .material) try list.append(run.a, try routing.memberKey(&state.evidence, edge.target));
            }
        }
        try control.sort(run.a, .traversal, routing.MemberKey, list.items, {}, routing.MemberKey.less);
    }
}

/// Before/After text of one role: GUIDs, and for anonymous targets the
/// name (when the row has one) and the digest prefix. Keys sort the same on
/// both sides, so equal members line up.
fn keysText(run: *Run, s: types.Side, keys: []const routing.MemberKey) ![]const u8 {
    const arena = run.result.arena();
    var out: std.ArrayList(u8) = .empty;
    for (keys, 0..) |k, i| {
        try run.request.control.check(.traversal, i);
        if (i != 0) try out.append(arena, ',');
        switch (k.tag) {
            'G' => try out.appendSlice(arena, k.bytes[0..22]),
            'D' => {
                const name = try targetName(run, s, k.target);
                if (name.len != 0) {
                    try out.appendSlice(arena, name);
                    try out.append(arena, ' ');
                }
                try out.appendSlice(arena, "sha256:");
                for (k.bytes[0..8]) |b| try out.print(arena, "{x:0>2}", .{b});
            },
            else => try out.appendSlice(arena, "unresolved"),
        }
    }
    return out.items;
}

/// Side-local locators of every target of one role, in key order.
fn keyLocators(run: *Run, keys: *const [2]std.ArrayList(routing.MemberKey)) ![]const result_mod.Locator {
    var out: std.ArrayList(result_mod.Locator) = .empty;
    for ([_]types.Side{ .from, .to }) |s| for (keys[@backingInt(s)].items, 0..) |k, i| {
        try run.request.control.check(.traversal, i);
        const state = run.side(s);
        const row = state.borrow.rowAt(k.target) orelse continue;
        var locator = rowLocator(run, s, row);
        if (state.table.flagsOf(row.type_id).root) {
            const raw = ev.readGuid(state.borrow, row);
            locator.guid = try run.result.arena().dupe(u8, raw.text);
            locator.guid_valid = raw.valid;
        }
        locator.side = s;
        locator.name = try targetName(run, s, k.target);
        try out.append(run.result.arena(), locator);
    };
    return out.items;
}

/// A readable name of a membership target: its `Name` (or layer set name,
/// classification identification), following a material usage to its set.
/// Empty when the row has none.
fn targetName(run: *Run, s: types.Side, slot: u32) ![]const u8 {
    const state = run.side(s);
    const row = state.borrow.rowAt(slot) orelse return "";
    return nameOf(run, state, row, 1);
}

fn nameOf(run: *Run, state: *SideState, row: pin.Row, follow: u8) ![]const u8 {
    const schema = state.table.schema;
    for ([_][]const u8{ "Name", "LayerSetName", "Identification", "ItemReference" }) |attribute| {
        const index = schema.attrIndex(row.type_id, attribute) orelse continue;
        const raw = state.borrow.attribute(row, index) orelse continue;
        const value = lazy.scan(raw) orelse continue;
        if (value.kind != .string or value.payload.len == 0) continue;
        const buffer = try run.result.arena().alloc(u8, value.payload.len);
        const text = try result_mod.decodePreview(value.payload, buffer, run.request.control);
        return text[0..@min(text.len, run.result.preview_bytes)];
    }
    if (follow == 0) return "";
    for ([_][]const u8{ "ForLayerSet", "ForProfileSet" }) |attribute| {
        const index = schema.attrIndex(row.type_id, attribute) orelse continue;
        const raw = state.borrow.attribute(row, index) orelse continue;
        const value = lazy.scan(raw) orelse continue;
        if (value.kind != .ref) continue;
        const target = state.borrow.byId(value.ref) orelse continue;
        return nameOf(run, state, target, follow - 1);
    }
    return "";
}

fn relationships(run: *Run, lslot: u32, rslot: u32, key: []const u8, method: types.Method, fl: result_mod.Locator, tl: result_mod.Locator, product: u32) !void {
    const result = run.result;
    const a = run.a;
    inline for (comptime std.enums.values(routing.Role)) |f_value| {
        const role: routing.Role = f_value;
        if (role != .properties) {
            var keys: [2]std.ArrayList(routing.MemberKey) = .{ .empty, .empty };
            defer for (&keys) |*k| k.deinit(a);
            try collectRoleKeys(run, lslot, rslot, role, &keys);
            var same = keys[0].items.len == keys[1].items.len;
            if (same) for (keys[0].items, keys[1].items, 0..) |x, y, i| {
                try run.request.control.rows(.traversal, i);
                if (!x.eql(y)) same = false;
            };
            // An unkeyed target (dangling, invalid or duplicated key,
            // incomplete digest) proves nothing, equal or not.
            var unresolved: ?types.Reason = null;
            for (keys) |list| for (list.items, 0..) |k, i| {
                try run.request.control.rows(.traversal, i);
                if (k.tag == 'X' and unresolved == null) unresolved = k.reason;
            };
            if (!same or unresolved != null) {
                const before_keys = try keysText(run, .from, keys[0].items);
                const after_keys = try keysText(run, .to, keys[1].items);
                var rel_ov: ?groups_mod.Override = null;
                if (run.request.group == .same_change) {
                    if (unresolved == null) {
                        const lnames = try run.a.alloc([]const u8, keys[0].items.len);
                        defer run.a.free(lnames);
                        for (keys[0].items, lnames, 0..) |k, *dst, idx| {
                            try run.request.control.rows(.traversal, idx);
                            dst.* = if (k.tag == 'D') try targetName(run, .from, k.target) else "";
                        }
                        const rnames = try run.a.alloc([]const u8, keys[1].items.len);
                        defer run.a.free(rnames);
                        for (keys[1].items, rnames, 0..) |k, *dst, idx| {
                            try run.request.control.rows(.traversal, idx);
                            dst.* = if (k.tag == 'D') try targetName(run, .to, k.target) else "";
                        }
                        if (try groups_mod.computeRelationshipDelta(
                            result.arena(),
                            a,
                            role,
                            keys[0].items,
                            keys[1].items,
                            &run.sides[0].evidence,
                            &run.sides[1].evidence,
                            lnames,
                            rnames,
                            run.request.control,
                        )) |delta| {
                            rel_ov = .{ .list_delta = .{ .delta = delta } };
                        } else {
                            rel_ov = .{ .canonical = .{
                                .before_digest = groups_mod.textDigest(before_keys),
                                .after_digest = groups_mod.textDigest(after_keys),
                            } };
                        }
                    } else {
                        rel_ov = .{ .canonical = .{
                            .before_digest = groups_mod.textDigest(before_keys),
                            .after_digest = groups_mod.textDigest(after_keys),
                        } };
                    }
                }
                const products = try result.arena().dupe(u32, &.{product});
                const e = try result.add(.{
                    .section = if (unresolved != null) .unresolved else .relationship,
                    .kind = if (unresolved) |reason| types.kindOfReason(reason) else .membership_changed,
                    .method = method,
                    .key = key,
                    .from = fl,
                    .to = tl,
                    .role = role.key(),
                    .field = .{ .key = role.key(), .kind = "role", .set = "", .path = &.{}, .editable = false },
                    .before = try result.textValue(before_keys, run.request.control),
                    .after = try result.textValue(after_keys, run.request.control),
                    .reason = unresolved,
                    .locators = try keyLocators(run, &keys),
                    .subkey = @backingInt(role),
                    .products = products,
                });
                if (rel_ov) |ov| if (e) |entry_idx| try run.group_overrides.put(a, entry_idx, ov);
                if (unresolved) |reason| try result.markUnresolved(product, reason, .relationships, e) else try result.attribute(product, .relationships, @backingInt(role), e);
            }
        }
    }
}

fn effectiveUnit(state: *SideState, field: routing.Field) !units_mod.Unit {
    if (field.unit_attr != ev.none16) {
        const row = state.borrow.rowAt(field.row) orelse return .{ .state = .unresolved };
        if (state.borrow.attribute(row, field.unit_attr)) |raw| if (lazy.scan(raw)) |value| if (value.kind == .ref) {
            const unit_row = state.borrow.byId(value.ref) orelse return .{ .state = .unresolved };
            // An explicit unit of another unit type never qualifies the value.
            const declared = units_mod.unitTypeOf(&state.evidence, unit_row) orelse return .{ .state = .unresolved, .id = unit_row.id };
            if (!std.mem.eql(u8, declared, field.unit_type)) return .{ .state = .unresolved, .id = unit_row.id };
            return units_mod.resolveUnit(&state.evidence, unit_row, 0);
        };
    }
    return state.units.get(field.unit_type);
}

fn fieldValue(run: *Run, state: *SideState, field: routing.Field) !?result_mod.Value {
    if (field.value_attr == ev.none16) return null;
    const row = state.borrow.rowAt(field.row) orelse return null;
    return try run.result.value(state.borrow.attribute(row, field.value_attr) orelse "", field.unit_type, run.request.control);
}

fn editable(field: routing.Field) bool {
    if (!field.simple or field.ambiguous or field.kind != .property) return false;
    if (std.mem.indexOfScalar(u8, field.set, '.') != null) return false;
    for (field.path) |part| if (std.mem.indexOfScalar(u8, part, '.') != null) return false;
    return true;
}

fn properties(run: *Run, lslot: u32, rslot: u32, key: []const u8, method: types.Method, fl: result_mod.Locator, tl: result_mod.Locator, product: u32) !void {
    const result = run.result;
    const ls = &run.sides[0];
    const rs = &run.sides[1];
    if (try propertiesProven(run, lslot, rslot)) return;
    const lsig = try routing.signature(&ls.evidence, ls.routes(), lslot);
    const rsig = try routing.signature(&rs.evidence, rs.routes(), rslot);
    // Equal evidence is equal effective values only while the project units
    // agree; otherwise implicit dimensional values still need their check.
    if (lsig.proves(rsig) and result.unit_status.items.len == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(run.a);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();
    var lc: routing.Collector = .{ .evidence = &ls.evidence, .routing = ls.routes(), .arena = scratch };
    var rc: routing.Collector = .{ .evidence = &rs.evidence, .routing = rs.routes(), .arena = scratch };
    const lf = try lc.collect(lslot);
    const rf = try rc.collect(rslot);
    var i: usize = 0;
    var j: usize = 0;
    const products = try result.arena().dupe(u32, &.{product});
    while (i < lf.len or j < rf.len) {
        try run.request.control.check(.traversal, i + j);
        var order: std.math.Order = .eq;
        if (i == lf.len) order = .gt else if (j == rf.len) order = .lt else {
            order = std.mem.order(u8, lf[i].key, rf[j].key);
            if (order == .eq and lf[i].kind != rf[j].kind) order = if (@backingInt(lf[i].kind) < @backingInt(rf[j].kind)) .lt else .gt;
        }
        const f: routing.Field = if (order == .gt) rf[j] else lf[i];
        var entry: result_mod.Entry = .{
            .section = .property,
            .kind = .property_changed,
            .method = method,
            .key = key,
            .from = fl,
            .to = tl,
            .products = products,
            .field = .{
                .key = try result.arena().dupe(u8, f.key),
                .kind = @tagName(f.kind),
                .set = try result.arena().dupe(u8, f.set),
                .path = try dupePath(result.arena(), f.path),
                .editable = editable(f),
            },
        };
        const subject = std.hash.Wyhash.hash(@backingInt(f.kind), f.key);
        var prop_ov: ?groups_mod.Override = null;
        switch (order) {
            .lt => {
                const x = lf[i];
                entry.kind = .property_removed;
                entry.before = try fieldValue(run, ls, x);
                entry.field.?.source_from = @tagName(x.source);
                if (run.request.group == .same_change) {
                    prop_ov = try propertyGroupOverride(run, x, null);
                }
                i += 1;
            },
            .gt => {
                const y = rf[j];
                entry.kind = .property_added;
                entry.after = try fieldValue(run, rs, y);
                entry.field.?.source_to = @tagName(y.source);
                if (run.request.group == .same_change) {
                    prop_ov = try propertyGroupOverride(run, null, y);
                }
                j += 1;
            },
            .eq => {
                const x = lf[i];
                const y = rf[j];
                i += 1;
                j += 1;
                entry.field.?.source_from = @tagName(x.source);
                entry.field.?.source_to = @tagName(y.source);
                entry.field.?.editable = editable(x) and editable(y);
                const same = std.mem.eql(u8, &x.digest, &y.digest);
                if (x.unit_type.len != 0 or y.unit_type.len != 0) {
                    const comparison = units_mod.compare(try effectiveUnit(ls, x), try effectiveUnit(rs, y));
                    if (comparison != .equivalent) {
                        entry.section = .unresolved;
                        entry.kind = .unit_mismatch;
                        entry.reason = .unit_mismatch;
                        entry.detail = try std.fmt.allocPrint(result.arena(), "{s} {s}", .{ x.unit_type, @tagName(comparison) });
                        entry.before = try fieldValue(run, ls, x);
                        entry.after = try fieldValue(run, rs, y);
                        const e = try result.add(entry);
                        if (run.request.group == .same_change) if (e) |idx| {
                            try run.group_overrides.put(run.a, idx, .{ .canonical = .{ .before_digest = x.digest, .after_digest = y.digest } });
                        };
                        try result.markUnresolved(product, .unit_mismatch, .properties, e);
                        continue;
                    }
                }
                if (same and (x.incomplete or y.incomplete)) {
                    // Equal digests of incomplete evidence prove nothing.
                    entry.section = .unresolved;
                    entry.kind = .unsupported;
                    entry.reason = .incomplete_reference;
                    entry.before = try fieldValue(run, ls, x);
                    entry.after = try fieldValue(run, rs, y);
                    const e = try result.add(entry);
                    if (run.request.group == .same_change) if (e) |idx| {
                        try run.group_overrides.put(run.a, idx, .{ .canonical = .{ .before_digest = x.digest, .after_digest = y.digest } });
                    };
                    try result.markUnresolved(product, .incomplete_reference, .properties, e);
                    continue;
                }
                if (same and x.source == y.source) continue;
                if ((x.ambiguous or y.ambiguous) and !same) {
                    entry.section = .unresolved;
                    entry.kind = .ambiguous;
                    entry.reason = .ambiguous;
                    entry.before = try fieldValue(run, ls, x);
                    entry.after = try fieldValue(run, rs, y);
                    const e = try result.add(entry);
                    if (run.request.group == .same_change) if (e) |idx| {
                        try run.group_overrides.put(run.a, idx, .{ .canonical = .{ .before_digest = x.digest, .after_digest = y.digest } });
                    };
                    try result.markUnresolved(product, .ambiguous, .properties, e);
                    continue;
                }
                if (run.request.group == .same_change) {
                    prop_ov = try propertyGroupOverride(run, x, y);
                }
                if (x.value_attr != ev.none16) entry.source = .{ .from = rowId(ls, x.row), .to = rowId(rs, y.row), .attribute = x.value_attr };
                entry.kind = if (same) .source_changed else .property_changed;
                entry.before = try fieldValue(run, ls, x);
                entry.after = try fieldValue(run, rs, y);
            },
        }
        const e = (try result.add(entry)).?;
        if (prop_ov) |ov| try run.group_overrides.put(run.a, e, ov);
        try result.attribute(product, .properties, subject, e);
    }
}

fn isMultiFieldPropertyRow(state: *const SideState, field: routing.Field, row: pin.Row) bool {
    if (field.row == field.set_row) return false;
    const flags = state.table.flagsOf(row.type_id);
    return !flags.single_value and !flags.quantity;
}

fn isListPropertyType(type_name: []const u8) bool {
    return std.mem.eql(u8, type_name, "IFCPROPERTYLISTVALUE") or
        std.mem.eql(u8, type_name, "IFCPROPERTYENUMERATEDVALUE");
}

fn propertyGroupOverride(run: *Run, left_opt: ?routing.Field, right_opt: ?routing.Field) !groups_mod.Override {
    const ls = &run.sides[0];
    const rs = &run.sides[1];
    const result = run.result;
    const control = run.request.control;

    if (left_opt != null and right_opt != null) {
        const x = left_opt.?;
        const y = right_opt.?;
        const lrow_opt = ls.borrow.rowAt(x.row);
        const rrow_opt = rs.borrow.rowAt(y.row);
        if (lrow_opt != null and rrow_opt != null) {
            const lrow = lrow_opt.?;
            const rrow = rrow_opt.?;
            const ltype = ls.table.typeName(lrow.type_id);
            const rtype = rs.table.typeName(rrow.type_id);
            if (isListPropertyType(ltype) and std.mem.eql(u8, ltype, rtype)) {
                const lcount = ls.borrow.attributeCount(lrow);
                const rcount = rs.borrow.attributeCount(rrow);
                var extra_equal = lcount == rcount;
                var ctx_sha = std.crypto.hash.sha2.Sha256.init(.{});
                const type_len: u32 = @intCast(ltype.len);
                ctx_sha.update(std.mem.asBytes(&type_len));
                ctx_sha.update(ltype);
                ctx_sha.update(std.mem.asBytes(&lcount));
                if (extra_equal) {
                    var ai: u16 = 3;
                    while (ai < lcount) : (ai += 1) {
                        const ld = try ls.evidence.attributeDigest(lrow, ai);
                        const rd = try rs.evidence.attributeDigest(rrow, ai);
                        if (!ld.eql(rd) or ld.flags.incomplete() or rd.flags.incomplete()) {
                            extra_equal = false;
                            break;
                        }
                        ctx_sha.update(&ld.bytes);
                    }
                }
                if (extra_equal) {
                    const lraw = ls.borrow.attribute(lrow, 2) orelse "";
                    const rraw = rs.borrow.attribute(rrow, 2) orelse "";
                    if (try groups_mod.computeListDelta(result.arena(), run.a, &ls.evidence, &rs.evidence, lraw, rraw, result.preview_bytes, control)) |raw_delta| {
                        var delta = raw_delta;
                        delta.context_digest = ctx_sha.finalResult();
                        return .{ .list_delta = .{ .delta = delta } };
                    }
                }
            }
            if (isMultiFieldPropertyRow(ls, x, lrow) or isMultiFieldPropertyRow(rs, y, rrow)) {
                return .{ .canonical = .{
                    .before_digest = x.digest,
                    .after_digest = y.digest,
                    .before_value = try groups_mod.formatMultiFieldProperty(result.arena(), &ls.evidence, lrow, result.preview_bytes, control),
                    .after_value = try groups_mod.formatMultiFieldProperty(result.arena(), &rs.evidence, rrow, result.preview_bytes, control),
                    .replace_values = true,
                } };
            }
        }
        return .{ .canonical = .{ .before_digest = x.digest, .after_digest = y.digest } };
    }

    if (left_opt) |x| {
        if (ls.borrow.rowAt(x.row)) |lrow| if (isMultiFieldPropertyRow(ls, x, lrow)) {
            return .{ .canonical = .{
                .before_digest = x.digest,
                .after_digest = null,
                .before_value = try groups_mod.formatMultiFieldProperty(result.arena(), &ls.evidence, lrow, result.preview_bytes, control),
                .after_value = null,
                .replace_values = true,
            } };
        };
        return .{ .canonical = .{ .before_digest = x.digest, .after_digest = null } };
    }

    const y = right_opt.?;
    if (rs.borrow.rowAt(y.row)) |rrow| if (isMultiFieldPropertyRow(rs, y, rrow)) {
        return .{ .canonical = .{
            .before_digest = null,
            .after_digest = y.digest,
            .before_value = null,
            .after_value = try groups_mod.formatMultiFieldProperty(result.arena(), &rs.evidence, rrow, result.preview_bytes, control),
            .replace_values = true,
        } };
    };
    return .{ .canonical = .{ .before_digest = null, .after_digest = y.digest } };
}

fn rowId(state: *SideState, slot: u32) u64 {
    return if (state.borrow.rowAt(slot)) |row| row.id else 0;
}

/// Effective properties are equal without collecting them when the
/// product's property sets and type are the same GlobalIds on both sides
/// and every one of them (and the type's own sets) already proved equal
/// attributes evidence in the pair phase. Project units must agree.
fn equalAttributes(run: *const Run, row: pin.Row) bool {
    if (run.equal_from.isSet(row.slot)) return true;
    const delta = run.delta orelse return false;
    return !delta.slotAffected(row.slot) and run.sides[0].table.flagsOf(row.type_id).root;
}

fn propertiesProven(run: *Run, lslot: u32, rslot: u32) !bool {
    if (run.audit_base or run.equal_from.bit_length == 0 or run.result.unit_status.items.len != 0) return false;
    const ls = &run.sides[0];
    const rs = &run.sides[1];
    const control = run.request.control;
    var keys: [2]std.ArrayList([23]u8) = .{ .empty, .empty };
    defer for (&keys) |*k| k.deinit(run.a);
    for ([_]*SideState{ ls, rs }, [_]u32{ lslot, rslot }, 0..) |state, slot, i| {
        for (state.routes().of(slot), 0..) |edge, j| {
            try control.check(.traversal, j);
            if (edge.role != .properties and edge.role != .type) continue;
            const target = state.borrow.rowAt(edge.target) orelse return false;
            const guid = ev.readGuid(state.borrow, target);
            if (!guid.valid) return false;
            var key: [23]u8 = undefined;
            key[0] = @backingInt(edge.role);
            @memcpy(key[1..], guid.text[0..22]);
            try keys[i].append(run.a, key);
            if (i != 0) continue;
            if (!equalAttributes(run, target)) return false;
            if (edge.role == .type) {
                // The type's own sets (same GUIDs, since the type is equal).
                const raw = state.borrow.attribute(target, 5) orelse continue;
                const value = lazy.scan(raw) orelse continue;
                if (value.kind != .list) continue;
                var elements = lazy.ElementIterator.init(value.inner);
                var member_index: usize = 0;
                while (elements.next()) |element| : (member_index += 1) {
                    try control.check(.traversal, member_index);
                    const member = lazy.scan(element) orelse return false;
                    if (member.kind != .ref) return false;
                    const set = state.borrow.byId(member.ref) orelse return false;
                    if (!equalAttributes(run, set)) return false;
                }
            }
        }
    }
    if (keys[0].items.len != keys[1].items.len) return false;
    for (&keys) |*k| try control.sort(run.a, .traversal, [23]u8, k.items, {}, struct {
        fn less(_: void, x: [23]u8, y: [23]u8) bool {
            return std.mem.order(u8, &x, &y) == .lt;
        }
    }.less);
    for (keys[0].items, keys[1].items, 0..) |x, y, i| {
        try control.rows(.traversal, i);
        if (!std.mem.eql(u8, &x, &y)) return false;
    }
    return true;
}

fn dupePath(a: std.mem.Allocator, path: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, path.len);
    for (path, out) |p, *o| o.* = try a.dupe(u8, p);
    return out;
}

fn typeOf(state: *SideState, slot: u32) !?u32 {
    var found: ?u32 = null;
    const control = state.evidence.work.control orelse polling.Control{};
    for (state.routes().of(slot), 0..) |edge, i| {
        try control.rows(.traversal, i);
        if (edge.role != .type) continue;
        if (found != null) return null;
        found = edge.target;
    }
    return found;
}

fn typeRoute(run: *Run, lslot: u32, rslot: u32, key: []const u8, method: types.Method, fl: result_mod.Locator, tl: result_mod.Locator, product: u32) !void {
    const result = run.result;
    const lt = try typeOf(&run.sides[0], lslot) orelse return;
    _ = try typeOf(&run.sides[1], rslot) orelse return;
    const hit = run.type_representation.get(lt) orelse return;
    const route = "IsTypedBy.RepresentationMaps";
    switch (hit.outcome.verdict) {
        .changed => {
            const type_shape: ?groups_mod.ShapePair = if (run.request.group == .same_change) blk: {
                if (hit.entry) |te| if (run.group_overrides.get(te)) |ov| switch (ov) {
                    .shape => |sh| break :blk sh,
                    else => {},
                };
                break :blk null;
            } else null;
            if (run.product_representation.get(product)) |existing| {
                const entry = &result.entries.items[existing];
                var routes: std.ArrayList([]const u8) = .empty;
                try routes.appendSlice(result.arena(), entry.routes);
                try routes.append(result.arena(), route);
                entry.routes = routes.items;
                if (type_shape) |ts| {
                    const direct: groups_mod.ShapePair = if (run.group_overrides.get(existing)) |ov| switch (ov) {
                        .shape => |sh| sh,
                        else => .{},
                    } else .{};
                    try run.group_overrides.put(run.a, existing, .{ .shape = groups_mod.combineShapePairs(direct, ts) });
                }
                return;
            }
            const type_entry = &result.entries.items[hit.entry.?];
            const e = (try result.add(.{
                .section = .representation,
                .kind = .representation_changed,
                .method = method,
                .key = key,
                .from = fl,
                .to = tl,
                .path = hit.outcome.path,
                .routes = try result.arena().dupe([]const u8, &.{route}),
                .before = type_entry.before,
                .after = type_entry.after,
                .products = try result.arena().dupe(u32, &.{product}),
            })).?;
            if (type_shape) |ts| try run.group_overrides.put(run.a, e, .{ .shape = ts });
            try result.attribute(product, .representation, 0, e);
            try run.product_representation.put(run.a, product, e);
        },
        .unresolved => {
            try result.markUnresolved(product, hit.outcome.reason, .representation, hit.entry);
            setCoverageReason(result, .representation, outcomeCoverageReason(hit.outcome));
        },
        else => {},
    }
}

// ---------------------------------------------------------------------------
// Header provenance

const HeaderStatement = struct { name: []const u8, inner: []const u8 };

fn headerStatements(a: std.mem.Allocator, text: []const u8, control: polling.Control) ![]HeaderStatement {
    var out: std.ArrayList(HeaderStatement) = .empty;
    errdefer out.deinit(a);
    var rest = text;
    while (rest.len != 0) {
        try control.check(.traversal, text.len - rest.len);
        const end = statementEnd(rest) catch break;
        const statement = std.mem.trim(u8, rest[0..end], " \t\r\n;");
        rest = rest[end..];
        const open = std.mem.indexOfScalar(u8, statement, '(') orelse continue;
        const name = std.mem.trim(u8, statement[0..open], " \t\r\n");
        if (statement.len < open + 2 or statement[statement.len - 1] != ')') continue;
        try out.append(a, .{ .name = name, .inner = statement[open + 1 .. statement.len - 1] });
    }
    return out.toOwnedSlice(a);
}

fn headerText(a: std.mem.Allocator, borrow: *const pin.Borrow, control: polling.Control) ![]u8 {
    const Checkpoint = struct {
        control: polling.Control,
        pub fn check(self: @This(), offset: usize) !void {
            try self.control.check(.traversal, offset);
        }
    };
    const header = try borrow.headerWithCheckpoint(Checkpoint{ .control = control });
    const out = try a.alloc(u8, header.len());
    errdefer a.free(out);
    var offset: usize = 0;
    for (header.spans) |span| {
        var at: usize = 0;
        while (at < span.len) {
            try control.check(.traversal, offset);
            const n = @min(polling.bytes_per_check, span.len - at);
            @memcpy(out[offset..][0..n], span[at..][0..n]);
            at += n;
            offset += n;
        }
    }
    return out;
}

fn headerProvenance(run: *Run) !void {
    const a = run.a;
    const result = run.result;
    const control = run.request.control;
    const ltext = try headerText(a, run.sides[0].borrow, control);
    defer a.free(ltext);
    const rtext = try headerText(a, run.sides[1].borrow, control);
    defer a.free(rtext);
    const ls = try headerStatements(a, ltext, control);
    defer a.free(ls);
    const rs = try headerStatements(a, rtext, control);
    defer a.free(rs);
    for (ls, 0..) |x, i| {
        try control.check(.traversal, i);
        var match: ?HeaderStatement = null;
        for (rs, 0..) |y, j| {
            try control.check(.traversal, j);
            if (std.ascii.eqlIgnoreCase(x.name, y.name)) match = y;
        }
        const y = match orelse continue;
        var li = lazy.ElementIterator.init(x.inner);
        var ri = lazy.ElementIterator.init(y.inner);
        var index: u16 = 0;
        while (true) : (index += 1) {
            try control.check(.traversal, index);
            const le = li.next();
            const re = ri.next();
            if (le == null and re == null) break;
            const lv = if (le) |t| lazy.scan(t) else null;
            const rv = if (re) |t| lazy.scan(t) else null;
            const same = if (lv != null and rv != null) (try run.sides[0].evidence.valueDigest(lv.?)).eql(try run.sides[1].evidence.valueDigest(rv.?)) else (lv == null and rv == null);
            if (same) continue;
            const e = try result.add(.{
                .section = .provenance,
                .kind = .header_changed,
                .method = .unpaired,
                .key = try std.fmt.allocPrint(result.arena(), "header:{s}", .{x.name}),
                .attribute = .{ .index = index, .name = headerAttribute(x.name, index) },
                .before = try result.value(le orelse "", "", run.request.control),
                .after = try result.value(re orelse "", "", run.request.control),
                .subkey = index,
            });
            if (run.request.group == .same_change) if (e) |idx| {
                try run.group_overrides.put(run.a, idx, .{ .canonical = .{
                    .before_digest = groups_mod.trimmedTextDigest(le orelse ""),
                    .after_digest = groups_mod.trimmedTextDigest(re orelse ""),
                } });
            };
        }
    }
}

fn headerAttribute(name: []const u8, index: u16) []const u8 {
    const file_name = [_][]const u8{ "name", "time_stamp", "author", "organization", "preprocessor_version", "originating_system", "authorization" };
    const description = [_][]const u8{ "description", "implementation_level" };
    if (std.ascii.eqlIgnoreCase(name, "FILE_NAME") and index < file_name.len) return file_name[index];
    if (std.ascii.eqlIgnoreCase(name, "FILE_DESCRIPTION") and index < description.len) return description[index];
    if (std.ascii.eqlIgnoreCase(name, "FILE_SCHEMA") and index == 0) return "schema_identifiers";
    return "";
}
