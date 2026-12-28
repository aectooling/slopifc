//! Per-export cache for MappedItem representation-map leaf meshes.

const std = @import("std");
const absolute = @import("faceted_error.zig");
const builtin = @import("builtin");
const Mesh = @import("mesh.zig").Mesh;
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const EntityInstance = @import("../parser/entity_instance.zig").EntityInstance;
const GeometryError = @import("errors.zig").Error;
const diagnostics = @import("diagnostics.zig");
const quality = @import("curve_quality.zig");
const ReusableScratchAllocator = @import("../reusable_scratch_allocator.zig").ReusableScratchAllocator;

// Test-only atomic payload accounting; absent from production builds.
pub const measurement = if (builtin.is_test) struct {
    pub var enabled: std.atomic.Value(bool) = .init(false);
    pub var bytes: std.atomic.Value(usize) = .init(0);
} else struct {};

const BuildFn = *const fn (
    file: *const IfcFile,
    output_alloc: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    item: EntityInstance,
) GeometryError!?Mesh;
const ReportedBuildFn = *const fn (*const IfcFile, std.mem.Allocator, std.mem.Allocator, EntityInstance, *diagnostics.Issues) GeometryError!?Mesh;
const QualityBuildFn = *const fn (*const IfcFile, std.mem.Allocator, std.mem.Allocator, EntityInstance, quality.Resolved, ?*diagnostics.Issues) GeometryError!?Mesh;

pub const MeasuredBuilder = struct {
    // For a given source item there is only one such origin, independent
    // of the occurrence. Other consumers may require unshifted coordinates.
    origin: ?[3]f64,
    build: *const fn (*const IfcFile, std.mem.Allocator, std.mem.Allocator, EntityInstance, ?quality.Resolved, ?*diagnostics.Issues, *?absolute.Bound, ?[3]f64) GeometryError!?Mesh,
};

pub const LocalizedBuilder = struct {
    origin: ?[3]f64,
    retain_origin: bool,
    sampling_level: u8 = 0,
    build: *const fn (*const IfcFile, std.mem.Allocator, std.mem.Allocator, EntityInstance, ?quality.Resolved, ?*diagnostics.Issues, ?*?absolute.Bound, ?[3]f64, *?[3]f64) GeometryError!?Mesh,
};

fn invokeBuild(
    comptime reported: bool,
    build_fn: anytype,
    curve_quality: ?quality.Resolved,
    file: *const IfcFile,
    output_alloc: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    item: EntityInstance,
    issues: ?*diagnostics.Issues,
    error_out: ?*?absolute.Bound,
    origin_out: *?[3]f64,
) GeometryError!?Mesh {
    origin_out.* = null;
    if (@TypeOf(build_fn) == LocalizedBuilder) {
        return build_fn.build(file, output_alloc, scratch_alloc, item, curve_quality, issues, error_out, build_fn.origin, origin_out);
    } else if (@TypeOf(build_fn) == MeasuredBuilder) {
        return build_fn.build(file, output_alloc, scratch_alloc, item, curve_quality, issues, error_out.?, build_fn.origin);
    } else if (@TypeOf(build_fn) == QualityBuildFn) {
        return build_fn(file, output_alloc, scratch_alloc, item, curve_quality.?, issues);
    } else if (reported) {
        return build_fn(file, output_alloc, scratch_alloc, item, issues.?);
    } else {
        return build_fn(file, output_alloc, scratch_alloc, item);
    }
}

fn effectiveTransform(accum: mapping.Mat4, origin: ?[3]f64, retain_origin: bool) mapping.Mat4 {
    if (retain_origin) return accum;
    const at = origin orelse return accum;
    var shift = mapping.Mat4.identity();
    shift.m[3] = at[0];
    shift.m[7] = at[1];
    shift.m[11] = at[2];
    return mapping.Mat4.mul(accum, shift);
}

fn lockAtomic(mutex: *std.atomic.Mutex) void {
    if (builtin.single_threaded) {
        const locked = mutex.tryLock();
        std.debug.assert(locked);
        return;
    }
    while (!mutex.tryLock()) std.Thread.yield() catch {};
}

/// Yield-based ready event (portable, no pthread).
const ReadyEvent = struct {
    is_set: std.atomic.Value(bool) = .init(false),

    fn wait(self: *ReadyEvent) void {
        if (builtin.single_threaded) {
            // Identity builds never re-enter this cache, so no waiter can
            // observe an unfinished entry in a single-threaded build.
            std.debug.assert(self.is_set.load(.acquire));
            return;
        }
        while (!self.is_set.load(.acquire)) std.Thread.yield() catch {};
    }

    fn set(self: *ReadyEvent) void {
        self.is_set.store(true, .release);
    }

    fn deinit(_: *ReadyEvent) void {}
};

/// Memory for the masters that one thread's product uses. It counts the same
/// whether the cache has a master, takes it or not, and apart from the product's
/// own memory: so threads that fill the cache cannot decide what fits.
pub const Masters = struct {
    arena: ReusableScratchAllocator,
    meshes: std.mem.Allocator,
    /// Of the current product.
    bytes: usize = 0,
    held: *Held = undefined,

    const limit_bytes = 512 * 1024 * 1024;

    /// The untransformed masters of one product, by representation item. Its
    /// groups borrow them: what a product repeats takes memory once, and counts
    /// once, also where the cache is full.
    pub const Key = struct { id: u64, anchored: bool, sampling_level: u8 = 0 };
    pub const Held = std.AutoHashMapUnmanaged(Key, Master);
    pub const Master = struct {
        mesh: Mesh,
        measured: bool,
        error_bound: ?absolute.Bound,
        origin: ?[3]f64 = null,
        issues: diagnostics.Issues,
        master_id: usize = 0,
        master_flags: MasterFlags = .{},

        pub fn borrow(self: *const Master) Mesh {
            var mesh = self.mesh;
            mesh.borrowed = true;
            return mesh;
        }
    };

    pub fn begin(self: *Masters, held: *Held) void {
        self.bytes = 0;
        self.arena.last_failure_was_limit = false;
        self.held = held;
    }

    pub fn release(held: *Held) void {
        var masters = held.valueIterator();
        while (masters.next()) |master| master.mesh.deinit();
        held.clearRetainingCapacity();
    }

    pub fn scratch(self: *Masters) std.mem.Allocator {
        self.arena.restart();
        return self.arena.allocator();
    }

    /// A copy with its transform baked in, which nothing else can use.
    pub fn use(self: *Masters, mesh: Mesh) error{GeometryTooLarge}!Mesh {
        self.bytes +|= meshBytes(mesh) orelse limit_bytes + 1;
        if (self.bytes <= limit_bytes) return mesh;
        var refused = mesh;
        refused.deinit();
        return error.GeometryTooLarge;
    }

    pub const HeldResult = struct { mesh: Mesh, meta: MasterMeta };

    pub fn hold(self: *Masters, id: Key, master: Master) error{ GeometryTooLarge, OutOfMemory }!HeldResult {
        var again = master.mesh;
        const entry = self.held.getOrPut(self.meshes, id) catch |err| {
            again.deinit();
            return err;
        };
        if (entry.found_existing) {
            again.deinit();
            if (!entry.value_ptr.measured) {
                entry.value_ptr.measured = master.measured;
                entry.value_ptr.error_bound = master.error_bound;
            }
        } else {
            entry.value_ptr.* = master;
            errdefer self.held.removeByPtr(entry.key_ptr);
            _ = try self.use(master.mesh);
        }
        return .{
            .mesh = entry.value_ptr.borrow(),
            .meta = .{ .id = entry.value_ptr.master_id, .flags = entry.value_ptr.master_flags },
        };
    }
};

/// Immutable validation properties of a retained identity-canonical master mesh,
/// computed once on admission so repeated occurrences avoid rescanning all triangles.
pub const MasterFlags = struct {
    checked: bool = false,
    export_valid: bool = false,
    positive_support: bool = false,
    closed_volume: bool = false,
    nondegenerate: bool = false,
};

pub const MasterMeta = struct {
    id: usize = 0,
    flags: MasterFlags = .{},
};

const Entry = struct {
    anchored: bool,
    origin: ?[3]f64 = null,
    ready: ReadyEvent = .{},
    mesh: ?Mesh = null,
    error_bound: ?absolute.Bound = null,
    failure: ?GeometryError = null,
    reported: bool = false,
    produced_mesh: bool = false,
    identity_canonical: bool = false,
    arena_backed: bool = false,
    master_flags: MasterFlags = .{},
    issues: diagnostics.Issues = .{},
};

/// Minimum MappedItem:RepMap ratio to enable caching at export start.
pub const defaultMinSharingRatio: f64 = 2.0;

/// Lookups before online bailout hit-rate check (scaled up in `initForFile`).
pub const defaultBailoutMinSample: u32 = 128;

/// Minimum useful reuse rate (percent) after the sample threshold.
pub const defaultBailoutMinHitRatePct: u32 = 5;

/// Retained mesh payload budget used by WASM render preparation.
pub const defaultBudgetBytes: usize = 128 * 1024 * 1024;

/// Hit-rate bailouts so far, per process (one model per WASM instance). It
/// is bumped on the bailout path only, so no preparation that keeps its
/// cache executes anything more. M6 B1 refresh registration reads it to
/// learn whether a model's immutable preparation bailed out.
pub var bailouts: std.atomic.Value(u32) = .init(0);

pub const MapMeshCache = struct {
    // The base quality is fixed for a preparation. A larger profile may
    // need a finer master, including its own negative result and diagnostics.
    const Key = struct { id: u64, sampling_level: u8 };
    mutex: std.atomic.Mutex = .unlocked,
    entries: std.AutoHashMapUnmanaged(Key, *Entry) = .empty,
    alloc: std.mem.Allocator,

    /// Counters are modified under `mutex` and should be read after workers join.
    /// `hits` counts successful clones of retained masters; this is exposed as
    /// shared_cache_hits. Negative/error reuse and unavailable lookups are kept
    /// separate so they do not masquerade as shared meshes.
    hits: usize = 0,
    negative_hits: usize = 0,
    unavailable: usize = 0,
    /// Subset of unavailable lookups for known budget-rejected masters.
    rejected_lookups: usize = 0,
    /// Number of new entries whose masters were built, not all non-hit lookups.
    misses: usize = 0,
    failures: usize = 0,
    retained_bytes: usize = 0,
    /// Includes zero-byte masters, which remain valid cache entries.
    retained_masters: usize = 0,
    evictions: usize = 0,
    budget_bytes: usize = std.math.maxInt(usize),

    /// Preflight counts from `initForFile` (0 when constructed via bare `init`).
    mapped_items: usize = 0,
    representation_maps: usize = 0,

    /// Preflight/fast-bypass flag. Preflight may re-enable before any lookup.
    disabled: std.atomic.Value(bool) = .init(false),

    /// Once the online bailout trips, no new masters are admitted. Existing
    /// retained and negative results remain readable. These fields are
    /// protected by `mutex`.
    bailed_out: bool = false,
    builds_pending: usize = 0,
    waiters_pending: usize = 0,
    /// Only consulted until the sample floor is reached. Successful clones
    /// finish outside the lock, so their completions use an atomic counter.
    completed_samples: std.atomic.Value(usize) = .init(0),
    sample_floor_reached: bool = false,

    /// Online bailout: count mesh and negative/error reuse as useful; count
    /// new entries and other unavailable lookups as unsuccessful. Repeated
    /// budget rejections are neutral: they say nothing about whether another
    /// master can fit. Pending readers contribute provisionally until their
    /// outcomes can be classified.
    bailout_min_sample: u32 = defaultBailoutMinSample,
    bailout_min_hit_rate_pct: u32 = defaultBailoutMinHitRatePct,
    /// When true, callers whose mesh lifetimes are strictly bounded by this
    /// cache and who only pass canonical identity transforms may borrow
    /// pre-canonicalized masters read-only without per-hit cloning.
    borrow_identity_masters: bool = false,
    /// Single-threaded packed storage for admitted masters only, hard-bounded
    /// by `budget_bytes`. Builder temporaries and rejected masters never touch it.
    master_arena: ?ReusableScratchAllocator = null,

    pub fn init(alloc: std.mem.Allocator) MapMeshCache {
        return .{ .alloc = alloc };
    }

    pub fn initWithBudget(alloc: std.mem.Allocator, budget_bytes: usize) MapMeshCache {
        return .{ .alloc = alloc, .budget_bytes = budget_bytes };
    }

    /// Preflight gate: disable when MappedItem sharing is below threshold.
    pub fn initForFile(alloc: std.mem.Allocator, file: *const IfcFile) MapMeshCache {
        return initForFileWithBudget(alloc, file, std.math.maxInt(usize));
    }

    pub fn initForFileWithBudget(
        alloc: std.mem.Allocator,
        file: *const IfcFile,
        budget_bytes: usize,
    ) MapMeshCache {
        var cache = initWithBudget(alloc, budget_bytes);
        const mapped = file.byType("IFCMAPPEDITEM").count();
        const maps = file.byType("IFCREPRESENTATIONMAP").count();
        cache.mapped_items = mapped;
        cache.representation_maps = maps;

        const ratio: f64 = if (maps == 0) 0.0 else @as(f64, @floatFromInt(mapped)) / @as(f64, @floatFromInt(maps));
        if (ratio < defaultMinSharingRatio) {
            cache.disabled.store(true, .release);
            return cache;
        }

        // Sample floor: one pass over mapped occurrences, or default minimum.
        const sample: u32 = if (mapped > std.math.maxInt(u32))
            std.math.maxInt(u32)
        else
            @intCast(mapped);
        cache.bailout_min_sample = @max(defaultBailoutMinSample, sample);
        return cache;
    }

    /// The sharing-ratio preflight of `initForFileWithBudget` for given counts.
    pub fn preflightAdmits(mapped: usize, maps: usize) bool {
        const ratio: f64 = if (maps == 0) 0.0 else @as(f64, @floatFromInt(mapped)) / @as(f64, @floatFromInt(maps));
        return ratio >= defaultMinSharingRatio;
    }

    /// `initForFileWithBudget` with the counts supplied by the caller. A scoped
    /// live projection passes its revision's whole-model counts so admission
    /// matches a save/reopen of that revision. It is a separate copy, not a
    /// call from `initForFileWithBudget`, so the immutable WASM read path keeps
    /// its instruction stream (fuel read guard). Keep the two in step: the test
    /// "count admission equals file admission" compares every field.
    pub fn initForCountsWithBudget(
        alloc: std.mem.Allocator,
        mapped: usize,
        maps: usize,
        budget_bytes: usize,
    ) MapMeshCache {
        var cache = initWithBudget(alloc, budget_bytes);
        cache.mapped_items = mapped;
        cache.representation_maps = maps;
        if (!preflightAdmits(mapped, maps)) {
            cache.disabled.store(true, .release);
            return cache;
        }
        const sample: u32 = if (mapped > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(mapped);
        cache.bailout_min_sample = @max(defaultBailoutMinSample, sample);
        return cache;
    }

    pub fn lock(self: *MapMeshCache) void {
        lockAtomic(&self.mutex);
    }

    pub fn unlock(self: *MapMeshCache) void {
        self.mutex.unlock();
    }

    /// Once no builds or waiters remain and there are no retained masters or
    /// memoized negatives, calls can bypass the map lock entirely.
    fn maybeDisableAfterBailoutLocked(self: *MapMeshCache) void {
        if (self.bailed_out and self.builds_pending == 0 and self.waiters_pending == 0 and self.retained_masters == 0 and self.failures == 0) {
            self.disabled.store(true, .release);
        }
    }

    /// Caller holds `mutex`. Once the floor is reached it stays reached; the
    /// sample settings must be fixed before the first lookup.
    fn confirmSampleLocked(self: *MapMeshCache) void {
        if (!self.sample_floor_reached) _ = self.completed_samples.fetchAdd(1, .monotonic);
    }

    /// Successful clones and reported rebuilds finish outside the map lock.
    /// Only the completion crossing the floor needs to reacquire it.
    fn confirmSampleOutsideLock(self: *MapMeshCache) void {
        const before = self.completed_samples.fetchAdd(1, .monotonic);
        if (before + 1 == self.bailout_min_sample) {
            self.lock();
            self.maybeBailoutLocked();
            self.unlock();
        }
    }

    fn completeBuildLocked(self: *MapMeshCache) void {
        self.builds_pending -= 1;
        self.confirmSampleLocked();
        self.maybeBailoutLocked();
    }

    /// Caller holds `mutex`; publish the result before permitting fast bypass.
    fn finishBuildLocked(self: *MapMeshCache, entry: *Entry) void {
        entry.ready.set();
        self.completeBuildLocked();
    }

    /// Caller holds `mutex`. Pending readers count provisionally as useful:
    /// they may reuse the result once published, but one stalled build must
    /// not defer the decision for an unbounded number of unrelated lookups.
    /// Only classified lookups count toward the minimum sample; publication
    /// replaces each provisional reader with its actual outcome.
    fn maybeBailoutLocked(self: *MapMeshCache) void {
        if (self.bailed_out) {
            self.maybeDisableAfterBailoutLocked();
            return;
        }
        if (!self.sample_floor_reached) {
            if (self.completed_samples.load(.monotonic) < self.bailout_min_sample) return;
            self.sample_floor_reached = true;
        }
        const useful = self.hits + self.negative_hits + self.waiters_pending;
        const total = useful + self.misses + (self.unavailable - self.rejected_lookups);
        // useful/total < pct/100  <=>  useful * 100 < total * pct
        if (useful * 100 < total * self.bailout_min_hit_rate_pct) {
            self.bailed_out = true;
            _ = bailouts.fetchAdd(1, .monotonic);
            self.maybeDisableAfterBailoutLocked();
        }
    }

    /// Hits are provisionally counted while holding the lookup lock, so a
    /// successful clone does not need a second lock. Correct the exceptional
    /// allocation/invalid-master paths before returning to the caller.
    fn rejectProvisionalHit(self: *MapMeshCache, sample_pending: bool) void {
        self.lock();
        self.hits -= 1;
        self.unavailable += 1;
        if (sample_pending) self.confirmSampleLocked();
        self.maybeBailoutLocked();
        self.unlock();
    }

    /// Returns a transformed clone of a cached identity-frame master. Result
    /// buffers belong to `result_alloc`; temporary master-build allocations
    /// use `scratch_alloc`. Null means unsupported geometry or an unavailable
    /// cache entry (disabled or over budget); callers can tessellate directly.
    /// Allocation failures propagate. Master-build failures are memoized and
    /// published to all readers, including readers already waiting on the entry.
    /// A memoized allocation failure is unavailable to later readers, which
    /// rebuild directly against their own allocator and limits.
    pub fn getOrBuild(
        self: *MapMeshCache,
        file: *const IfcFile,
        item: EntityInstance,
        accum: mapping.Mat4,
        result_alloc: std.mem.Allocator,
        scratch_alloc: std.mem.Allocator,
        build_fn: BuildFn,
    ) GeometryError!?Mesh {
        return self.getOrBuildImpl(file, item, accum, result_alloc, scratch_alloc, false, build_fn, null, null, null, null, null, null);
    }

    pub const ObservedResult = struct { mesh: ?Mesh, resolved: bool, origin: ?[3]f64 = null, master_meta: MasterMeta = .{} };
    /// Like getOrBuild, but distinguishes a memoized empty result from an
    /// unavailable or evicted entry so callers do not rebuild failed masters.
    pub fn getOrBuildObserved(self: *MapMeshCache, file: *const IfcFile, item: EntityInstance, accum: mapping.Mat4, result_alloc: std.mem.Allocator, scratch_alloc: std.mem.Allocator, build_fn: BuildFn) GeometryError!ObservedResult {
        var resolved = false;
        const mesh = try self.getOrBuildImpl(file, item, accum, result_alloc, scratch_alloc, false, build_fn, null, &resolved, null, null, null, null);
        return .{ .mesh = mesh, .resolved = resolved };
    }

    pub fn getOrBuildReported(self: *MapMeshCache, file: *const IfcFile, item: EntityInstance, accum: mapping.Mat4, result_alloc: std.mem.Allocator, scratch_alloc: std.mem.Allocator, build_fn: ReportedBuildFn, issues: *diagnostics.Issues) GeometryError!ObservedResult {
        var resolved = false;
        const mesh = try self.getOrBuildImpl(file, item, accum, result_alloc, scratch_alloc, true, build_fn, issues, &resolved, null, null, null, null);
        return .{ .mesh = mesh, .resolved = resolved };
    }

    /// The caller must retain one fixed quality for the cache's entire lifetime.
    pub fn getOrBuildWithQuality(self: *MapMeshCache, file: *const IfcFile, item: EntityInstance, accum: mapping.Mat4, result_alloc: std.mem.Allocator, scratch_alloc: std.mem.Allocator, build_fn: QualityBuildFn, curve_quality: quality.Resolved, issues: ?*diagnostics.Issues) GeometryError!ObservedResult {
        var resolved = false;
        const mesh = if (issues) |observed|
            try self.getOrBuildImpl(file, item, accum, result_alloc, scratch_alloc, true, build_fn, observed, &resolved, curve_quality, null, null, null)
        else
            try self.getOrBuildImpl(file, item, accum, result_alloc, scratch_alloc, false, build_fn, null, &resolved, curve_quality, null, null, null);
        return .{ .mesh = mesh, .resolved = resolved };
    }

    pub fn getOrBuildMeasured(self: *MapMeshCache, file: *const IfcFile, item: EntityInstance, accum: mapping.Mat4, result_alloc: std.mem.Allocator, scratch_alloc: std.mem.Allocator, build_fn: MeasuredBuilder, curve_quality: ?quality.Resolved, issues: ?*diagnostics.Issues, out: *?absolute.Bound) GeometryError!ObservedResult {
        out.* = null;
        var resolved = false;
        const mesh = if (issues) |observed| try self.getOrBuildImpl(file, item, accum, result_alloc, scratch_alloc, true, build_fn, observed, &resolved, curve_quality, out, null, null) else try self.getOrBuildImpl(file, item, accum, result_alloc, scratch_alloc, false, build_fn, null, &resolved, curve_quality, out, null, null);
        return .{ .mesh = mesh, .resolved = resolved };
    }

    pub fn getOrBuildLocalized(self: *MapMeshCache, file: *const IfcFile, item: EntityInstance, accum: mapping.Mat4, result_alloc: std.mem.Allocator, scratch_alloc: std.mem.Allocator, build_fn: LocalizedBuilder, curve_quality: ?quality.Resolved, issues: ?*diagnostics.Issues, out: ?*?absolute.Bound) GeometryError!ObservedResult {
        if (out) |slot| slot.* = null;
        var resolved = false;
        var used_origin: ?[3]f64 = null;
        var master_meta: MasterMeta = .{};
        const mesh = if (issues) |observed|
            try self.getOrBuildImpl(file, item, accum, result_alloc, scratch_alloc, true, build_fn, observed, &resolved, curve_quality, out, &used_origin, &master_meta)
        else
            try self.getOrBuildImpl(file, item, accum, result_alloc, scratch_alloc, false, build_fn, null, &resolved, curve_quality, out, &used_origin, &master_meta);
        return .{ .mesh = mesh, .resolved = resolved, .origin = used_origin, .master_meta = master_meta };
    }

    fn getOrBuildImpl(
        self: *MapMeshCache,
        file: *const IfcFile,
        item: EntityInstance,
        accum: mapping.Mat4,
        result_alloc: std.mem.Allocator,
        scratch_alloc: std.mem.Allocator,
        comptime reported: bool,
        build_fn: anytype,
        issues: ?*diagnostics.Issues,
        resolved: ?*bool,
        curve_quality: ?quality.Resolved,
        error_out: ?*?absolute.Bound,
        origin_out: ?*?[3]f64,
        meta_out: ?*MasterMeta,
    ) GeometryError!?Mesh {
        // Relaxed load: stale false costs at most one extra lookup.
        if (self.disabled.load(.monotonic)) return null;
        self.lock();
        // A caller that passed the fast check before bailout may already be
        // contending with a completing build. Let it inspect existing entries
        // even if that build just enabled the fast bypass.
        if (self.disabled.load(.monotonic) and !self.bailed_out) {
            self.unlock();
            return null;
        }
        const anchored = (@TypeOf(build_fn) == MeasuredBuilder or @TypeOf(build_fn) == LocalizedBuilder) and build_fn.origin != null;
        const retain_origin = @TypeOf(build_fn) == LocalizedBuilder and build_fn.retain_origin;
        const key = Key{ .id = item.id, .sampling_level = if (@TypeOf(build_fn) == LocalizedBuilder) build_fn.sampling_level else 0 };
        var is_new = false;
        const entry: *Entry = if (self.bailed_out) self.entries.get(key) orelse {
            self.unavailable += 1;
            self.unlock();
            return null;
        } else blk: {
            const gop = self.entries.getOrPut(self.alloc, key) catch {
                self.unlock();
                return error.OutOfMemory;
            };
            if (gop.found_existing) break :blk gop.value_ptr.*;

            // getOrPut inserted an undefined value. Remove the key if entry
            // allocation fails so no reader can dereference that value.
            const created = self.alloc.create(Entry) catch {
                _ = self.entries.remove(key);
                self.unlock();
                return error.OutOfMemory;
            };
            created.* = .{ .anchored = anchored };
            gop.value_ptr.* = created;
            is_new = true;
            break :blk created;
        };

        if (!is_new) {
            if (entry.anchored != anchored) {
                self.unavailable += 1;
                self.unlock();
                return null;
            }
            var sample_pending = false;
            if (!entry.ready.is_set.load(.acquire)) {
                self.waiters_pending += 1;
                self.unlock();
                entry.ready.wait();
                self.lock();
                self.waiters_pending -= 1;
            }
            // Classify only after publication. A reported caller that must
            // rebuild an unreported master has not reused the cached result.
            if (entry.failure != null and (!reported or entry.reported)) {
                self.negative_hits += 1;
                self.confirmSampleLocked();
            } else if (entry.failure != null) {
                self.unavailable += 1;
            } else if (entry.produced_mesh and entry.mesh == null) {
                self.unavailable += 1;
                self.rejected_lookups += 1;
            } else if (reported and !entry.reported) {
                self.unavailable += 1;
                sample_pending = !self.sample_floor_reached;
            } else if (entry.mesh != null) {
                self.hits += 1;
                sample_pending = !self.sample_floor_reached;
            } else {
                self.negative_hits += 1;
                self.confirmSampleLocked();
            }
            self.maybeBailoutLocked();
            self.unlock();
            if (entry.failure) |err| {
                // A memoized allocation failure belongs to the earlier caller's
                // allocator or per-product limit, which best effort can exclude.
                // Another caller rebuilds directly against its own allocator.
                if (err == error.OutOfMemory) return null;
                // An unreported cached failure has no diagnostics (such as a
                // resource-limit culprit sub-ID); rebuild directly when reported.
                if (reported and !entry.reported) return null;
                if (resolved) |out| out.* = true;
                if (reported) {
                    issues.?.merge(entry.issues);
                }
                return err;
            }
            // A budget-evicted master must be rebuilt even when its original
            // mesh had coverage issues. Null is not its outcome.
            if (entry.produced_mesh and entry.mesh == null) return null;
            if (resolved) |out| out.* = true;
            if (reported) {
                // A context may have been used by a legacy caller first. Its
                // unobserved master cannot certify complete coverage.
                if (!entry.reported) {
                    defer if (sample_pending) self.confirmSampleOutsideLock();
                    var rebuilt_bound: ?absolute.Bound = null;
                    var rebuilt_origin: ?[3]f64 = null;
                    var master = (try invokeBuild(reported, build_fn, curve_quality, file, result_alloc, scratch_alloc, item, issues, if (error_out != null) &rebuilt_bound else null, &rebuilt_origin)) orelse return null;
                    defer master.deinit();
                    if (retain_origin) if (origin_out) |slot| {
                        slot.* = rebuilt_origin;
                    };
                    const eff = effectiveTransform(accum, rebuilt_origin, retain_origin);
                    return cloneAndTransform(master, eff, result_alloc, rebuilt_bound, error_out);
                }
                issues.?.merge(entry.issues);
            }
            const master = entry.mesh orelse return null;
            if (retain_origin) if (origin_out) |slot| {
                slot.* = entry.origin;
            };
            const eff = effectiveTransform(accum, entry.origin, retain_origin);
            if (self.borrow_identity_masters and entry.identity_canonical) {
                if (isCanonicalIdentity(eff)) {
                    if (borrowIdentity(master, entry.error_bound, error_out)) |borrowed| {
                        if (meta_out) |slot| slot.* = .{ .id = @intFromPtr(entry), .flags = entry.master_flags };
                        if (sample_pending) self.confirmSampleOutsideLock();
                        return borrowed;
                    }
                } else {
                    // Canonicalized masters already normalized their normals once;
                    // rebuild raw for non-identity transforms to stay bit-identical.
                    var discard_issues: diagnostics.Issues = .{};
                    var rebuilt_bound: ?absolute.Bound = null;
                    var rebuilt_origin: ?[3]f64 = null;
                    var raw_master = (invokeBuild(reported, build_fn, curve_quality, file, result_alloc, scratch_alloc, item, if (reported) &discard_issues else null, if (error_out != null) &rebuilt_bound else null, &rebuilt_origin) catch |err| {
                        self.rejectProvisionalHit(sample_pending);
                        return err;
                    }) orelse {
                        self.rejectProvisionalHit(sample_pending);
                        return null;
                    };
                    defer raw_master.deinit();
                    const raw_eff = effectiveTransform(accum, rebuilt_origin, retain_origin);
                    const rebuilt = cloneAndTransform(raw_master, raw_eff, result_alloc, rebuilt_bound, error_out) catch |err| {
                        self.rejectProvisionalHit(sample_pending);
                        return err;
                    };
                    if (rebuilt == null) {
                        self.rejectProvisionalHit(sample_pending);
                    } else if (sample_pending) {
                        self.confirmSampleOutsideLock();
                    }
                    return rebuilt;
                }
            }
            const cloned = cloneAndTransform(master, eff, result_alloc, entry.error_bound, error_out) catch |err| {
                self.rejectProvisionalHit(sample_pending);
                return err;
            };
            if (cloned == null) {
                self.rejectProvisionalHit(sample_pending);
            } else if (sample_pending) {
                self.confirmSampleOutsideLock();
            }
            return cloned;
        }

        self.builds_pending += 1;
        self.misses += 1;
        self.maybeBailoutLocked();
        self.unlock();

        entry.reported = reported;
        if (resolved) |out| out.* = true;
        const pack_admitted = builtin.single_threaded and self.borrow_identity_masters;
        var built_origin: ?[3]f64 = null;
        const built = invokeBuild(reported, build_fn, curve_quality, file, self.alloc, scratch_alloc, item, if (reported) &entry.issues else null, if (error_out != null or @TypeOf(build_fn) == MeasuredBuilder) &entry.error_bound else null, &built_origin);
        if (reported) issues.?.merge(entry.issues);
        const master = built catch |err| {
            entry.failure = err;
            self.lock();
            self.failures += 1;
            self.finishBuildLocked(entry);
            self.unlock();
            return err;
        };
        if (master) |m| {
            entry.produced_mesh = true;
            entry.origin = built_origin;
            if (retain_origin) if (origin_out) |slot| {
                slot.* = built_origin;
            };
            // This budget covers retained mesh buffers. Inline entry metadata is
            // allocated before admission and remains accounted by the context allocator.
            const retained = meshBytes(m) orelse std.math.maxInt(usize);
            const eff = effectiveTransform(accum, built_origin, retain_origin);
            const canonical_accum = isCanonicalIdentity(eff);
            var stored = m;
            var arena_backed = false;
            var is_canonical = false;
            self.lock();
            const fits = retained <= self.budget_bytes -| self.retained_bytes;
            var sample_pending = false;
            if (fits and pack_admitted) {
                if (self.master_arena == null) {
                    self.master_arena = ReusableScratchAllocator.init(self.alloc, self.budget_bytes, @min(self.budget_bytes, 512 * 1024 - 64));
                }
                if (packMasterIntoArena(self.master_arena.?.allocator(), m)) |packed_mesh| {
                    stored = packed_mesh;
                    arena_backed = true;
                } else |_| {}
            }
            if (fits) {
                if (self.borrow_identity_masters and canonical_accum) {
                    is_canonical = canonicalizeIdentityMaster(&stored);
                    if (is_canonical) entry.master_flags = computeMasterFlags(stored);
                }
                self.retained_bytes += retained;
                self.retained_masters += 1;
                entry.identity_canonical = is_canonical;
                entry.arena_backed = arena_backed;
                entry.mesh = stored;
                if (self.sample_floor_reached) {
                    self.finishBuildLocked(entry);
                } else {
                    // Readers can reuse the published master while this
                    // caller's result clone is still being produced.
                    entry.ready.set();
                    sample_pending = true;
                }
            } else {
                self.evictions += 1;
            }
            self.unlock();
            if (arena_backed) {
                var scratch_mesh = m;
                scratch_mesh.deinit();
            }
            if (!fits) {
                defer {
                    var rejected = m;
                    rejected.deinit();
                    self.lock();
                    self.finishBuildLocked(entry);
                    self.unlock();
                }
                return cloneAndTransform(m, eff, result_alloc, entry.error_bound, error_out);
            }
            const result: GeometryError!?Mesh = if (self.borrow_identity_masters and is_canonical and canonical_accum) blk: {
                if (borrowIdentity(stored, entry.error_bound, error_out)) |borrowed| {
                    if (meta_out) |slot| slot.* = .{ .id = @intFromPtr(entry), .flags = entry.master_flags };
                    break :blk borrowed;
                }
                break :blk cloneAndTransform(stored, eff, result_alloc, entry.error_bound, error_out);
            } else cloneAndTransform(stored, eff, result_alloc, entry.error_bound, error_out);
            if (sample_pending) {
                self.lock();
                self.completeBuildLocked();
                self.unlock();
            }
            return result;
        } else {
            self.lock();
            self.failures += 1;
            self.finishBuildLocked(entry);
            self.unlock();
            return null;
        }
    }

    pub fn deinit(self: *MapMeshCache) void {
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr.*;
            // Export teardown after workers join; no live waiters.
            if (entry.mesh) |*mesh| {
                if (!entry.arena_backed) mesh.deinit();
            }
            entry.ready.deinit();
            self.alloc.destroy(entry);
        }
        self.entries.deinit(self.alloc);
        if (self.master_arena) |*arena| arena.deinit();
        self.* = undefined;
    }
};

fn packMasterIntoArena(arena_alloc: std.mem.Allocator, src: Mesh) error{OutOfMemory}!Mesh {
    const vn = std.math.add(usize, src.verts.len, src.norms.len) catch return error.OutOfMemory;
    const vnt = std.math.add(usize, vn, src.tris.len) catch return error.OutOfMemory;
    const total_words = std.math.add(usize, vnt, src.tri_faces.len) catch return error.OutOfMemory;
    if (total_words == 0) {
        return .{
            .allocator = arena_alloc,
            .verts = &.{},
            .norms = &.{},
            .tris = &.{},
            .tri_faces = &.{},
            .source_face_count = src.source_face_count,
            .nv = src.nv,
            .nt = src.nt,
            .raw_bounds = src.raw_bounds,
            .faceted_normal_fallback = src.faceted_normal_fallback,
            .oblique = src.oblique,
        };
    }
    const words = try arena_alloc.alloc(u32, total_words);
    const verts: []f32 = @ptrCast(words[0..src.verts.len]);
    const norms: []f32 = @ptrCast(words[src.verts.len..][0..src.norms.len]);
    const tris: []u32 = words[src.verts.len + src.norms.len ..][0..src.tris.len];
    const tri_faces: []u32 = if (src.tri_faces.len != 0) words[vnt..][0..src.tri_faces.len] else &.{};
    @memcpy(verts, src.verts);
    @memcpy(norms, src.norms);
    @memcpy(tris, src.tris);
    if (tri_faces.len != 0) @memcpy(tri_faces, src.tri_faces);
    return .{
        .allocator = arena_alloc,
        .verts = verts,
        .norms = norms,
        .tris = tris,
        .tri_faces = tri_faces,
        .source_face_count = src.source_face_count,
        .nv = src.nv,
        .nt = src.nt,
        .raw_bounds = src.raw_bounds,
        .faceted_normal_fallback = src.faceted_normal_fallback,
        .oblique = src.oblique,
    };
}

fn meshBytes(mesh: Mesh) ?usize {
    var total = std.math.mul(usize, mesh.verts.len, @sizeOf(f32)) catch return null;
    total = std.math.add(usize, total, std.math.mul(usize, mesh.norms.len, @sizeOf(f32)) catch return null) catch return null;
    total = std.math.add(usize, total, std.math.mul(usize, mesh.tris.len, @sizeOf(u32)) catch return null) catch return null;
    return std.math.add(usize, total, std.math.mul(usize, mesh.tri_faces.len, @sizeOf(u32)) catch return null) catch null;
}

fn isCanonicalIdentity(accum: mapping.Mat4) bool {
    const identity = mapping.Mat4.identity();
    return std.mem.eql(u8, std.mem.asBytes(&accum.m), std.mem.asBytes(&identity.m));
}

pub fn canonicalizeIdentityMaster(mesh: *Mesh) bool {
    if (mesh.verts.len % 3 != 0 or mesh.norms.len != mesh.verts.len or mesh.tris.len % 3 != 0) return false;
    Mesh.checkCounts(mesh.verts.len / 3, mesh.tris.len / 3) catch return false;
    if (mesh.nv > mesh.verts.len / 3) return false;
    const nv: usize = mesh.nv;
    for (mesh.verts[0 .. nv * 3]) |*v| {
        if (v.* == 0) v.* = 0;
    }
    if (nv != 0) {
        mesh.raw_bounds = Mesh.computeRawBounds(mesh.verts, nv) orelse return false;
    }
    var prev_raw: [3]f32 = .{ 0, 0, 0 };
    var i: usize = 0;
    while (i < nv) : (i += 1) {
        const raw: [3]f32 = mesh.norms[3 * i ..][0..3].*;
        if (i != 0 and std.mem.eql(u8, std.mem.asBytes(&prev_raw), std.mem.asBytes(&raw))) {
            @memcpy(mesh.norms[3 * i ..][0..3], mesh.norms[3 * (i - 1) ..][0..3]);
            continue;
        }
        prev_raw = raw;
        const nx: f64 = if (raw[0] == 0) 0 else @floatCast(raw[0]);
        const ny: f64 = if (raw[1] == 0) 0 else @floatCast(raw[1]);
        const nz: f64 = if (raw[2] == 0) 0 else @floatCast(raw[2]);
        const len = @sqrt(nx * nx + ny * ny + nz * nz);
        if (len > 1e-12) {
            mesh.norms[3 * i] = @floatCast(nx / len);
            mesh.norms[3 * i + 1] = @floatCast(ny / len);
            mesh.norms[3 * i + 2] = @floatCast(nz / len);
        }
    }
    return true;
}

pub fn computeMasterFlags(mesh: Mesh) MasterFlags {
    var flags: MasterFlags = .{ .checked = true };
    if (mesh.nv == 0 or mesh.nt == 0) return flags;
    const export_ok = if (mesh.oblique) false else blk: {
        mesh.validateForExport() catch break :blk false;
        for (mesh.norms) |c| if (!std.math.isFinite(c)) break :blk false;
        break :blk true;
    };
    flags.export_valid = export_ok;
    if (!export_ok) return flags;
    const origin: [3]f64 = .{ mesh.verts[0], mesh.verts[1], mesh.verts[2] };
    var volume6: f64 = 0;
    var has_support = false;
    var all_nondeg = true;
    var i: usize = 0;
    while (i < mesh.tris.len) : (i += 3) {
        const a = @as(usize, mesh.tris[i]) * 3;
        const b = @as(usize, mesh.tris[i + 1]) * 3;
        const c = @as(usize, mesh.tris[i + 2]) * 3;
        const p: [3]f64 = .{ mesh.verts[a], mesh.verts[a + 1], mesh.verts[a + 2] };
        const q: [3]f64 = .{ mesh.verts[b], mesh.verts[b + 1], mesh.verts[b + 2] };
        const r: [3]f64 = .{ mesh.verts[c], mesh.verts[c + 1], mesh.verts[c + 2] };
        const cross = vec.cross(vec.sub(q, p), vec.sub(r, p));
        if (cross[0] != 0 or cross[1] != 0 or cross[2] != 0) {
            has_support = true;
        } else {
            all_nondeg = false;
        }
        const po = vec.sub(p, origin);
        const qo = vec.sub(q, origin);
        const ro = vec.sub(r, origin);
        volume6 += vec.dot(po, vec.cross(qo, ro));
    }
    flags.positive_support = has_support;
    flags.nondegenerate = all_nondeg;
    flags.closed_volume = std.math.isFinite(volume6) and volume6 != 0;
    return flags;
}

fn borrowIdentity(master: Mesh, measured: ?absolute.Bound, error_out: ?*?absolute.Bound) ?Mesh {
    if (error_out) |out| {
        if (measured) |before| {
            for (before) |value| {
                if (!std.math.isFinite(value) or value < 0) return null;
            }
            out.* = if (master.nv != 0) before else absolute.Bound{ 0, 0, 0 };
        } else {
            out.* = null;
        }
    }
    var borrowed = master;
    borrowed.borrowed = true;
    return borrowed;
}

fn cloneAndTransform(
    master: Mesh,
    accum: mapping.Mat4,
    allocator: std.mem.Allocator,
    measured: ?absolute.Bound,
    error_out: ?*?absolute.Bound,
) GeometryError!?Mesh {
    if (error_out) |out| out.* = if (measured != null) absolute.Bound{ 0, 0, 0 } else null;
    // Allocate the destination once and transform directly from the immutable
    // master. Copying positions and normals first writes both arrays twice.
    const verts = try allocator.alloc(f32, master.verts.len);
    errdefer allocator.free(verts);
    const norms = try allocator.alloc(f32, master.norms.len);
    errdefer allocator.free(norms);
    const tris = try allocator.dupe(u32, master.tris);
    errdefer allocator.free(tris);
    const tri_faces: []u32 = if (master.tri_faces.len != 0) try allocator.dupe(u32, master.tri_faces) else &.{};
    errdefer if (tri_faces.len != 0) allocator.free(tri_faces);
    if (builtin.is_test) {
        if (measurement.enabled.load(.monotonic)) _ = measurement.bytes.fetchAdd((verts.len + norms.len + tris.len + tri_faces.len) * 4, .monotonic);
    }
    var mesh = Mesh.fromOwned(allocator, verts, norms, tris) catch {
        allocator.free(verts);
        allocator.free(norms);
        allocator.free(tris);
        if (tri_faces.len != 0) allocator.free(tri_faces);
        return null;
    };
    mesh.tri_faces = tri_faces;
    mesh.source_face_count = master.source_face_count;
    mesh.faceted_normal_fallback = master.faceted_normal_fallback;
    mesh.oblique = master.oblique;
    if (master.nv > mesh.nv) {
        var invalid = mesh;
        invalid.deinit();
        return null;
    }
    // A malformed master with an understated count previously kept its copied
    // tail. Preserve that behavior without a copy for well-formed masters.
    const transformed_len = @as(usize, master.nv) * 3;
    @memcpy(mesh.verts[transformed_len..], master.verts[transformed_len..]);
    @memcpy(mesh.norms[transformed_len..], master.norms[transformed_len..]);

    // An exact finite copy preserves its prior source error, without another
    // interval expansion. Normal transformation and normalization stay unchanged.
    var carry_identity_bound = measured != null and error_out != null and accum.isIdentity();
    if (carry_identity_bound) for (measured.?) |value| {
        carry_identity_bound = carry_identity_bound and std.math.isFinite(value) and value >= 0;
    };
    const identity = mapping.Mat4.identity();
    const canonical_identity_position = carry_identity_bound and std.mem.eql(u8, std.mem.asBytes(&accum.m), std.mem.asBytes(&identity.m));
    var i: usize = 0;
    while (i < master.nv) : (i += 1) {
        const source: [3]f64 = .{
            @floatCast(master.verts[3 * i]),
            @floatCast(master.verts[3 * i + 1]),
            @floatCast(master.verts[3 * i + 2]),
        };
        // Canonical identity ends each row with +0, including for a -0 input.
        const p = if (canonical_identity_position) [3]f64{
            if (source[0] == 0) 0 else source[0],
            if (source[1] == 0) 0 else source[1],
            if (source[2] == 0) 0 else source[2],
        } else accum.transformPoint(source);
        mesh.verts[3 * i] = @floatCast(p[0]);
        mesh.verts[3 * i + 1] = @floatCast(p[1]);
        mesh.verts[3 * i + 2] = @floatCast(p[2]);
        if (error_out) |out| if (measured) |before| {
            if (carry_identity_bound) {
                for (0..3) |axis| if (!std.math.isFinite(mesh.verts[3 * i + axis]) or mesh.verts[3 * i + axis] != master.verts[3 * i + axis]) {
                    if (i != 0) out.* = before; // Preserve the existing partial failure state.
                    return error.IncompleteGeometry;
                };
            } else try absolute.bake(&out.*.?, before, .{ master.verts[3 * i], master.verts[3 * i + 1], master.verts[3 * i + 2] }, .{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] }, accum);
        };

        // Identical raw normals have the same result under this fixed transform.
        if (i != 0 and std.mem.eql(u8, std.mem.sliceAsBytes(master.norms[3 * (i - 1) ..][0..3]), std.mem.sliceAsBytes(master.norms[3 * i ..][0..3]))) {
            @memcpy(mesh.norms[3 * i ..][0..3], mesh.norms[3 * (i - 1) ..][0..3]);
            continue;
        }

        const n = accum.transformVec(.{
            @floatCast(master.norms[3 * i]),
            @floatCast(master.norms[3 * i + 1]),
            @floatCast(master.norms[3 * i + 2]),
        });
        const len = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        if (len > 1e-12) {
            mesh.norms[3 * i] = @floatCast(n[0] / len);
            mesh.norms[3 * i + 1] = @floatCast(n[1] / len);
            mesh.norms[3 * i + 2] = @floatCast(n[2] / len);
        } else {
            // Keep the original fallback for zero, near-zero and NaN normals.
            @memcpy(mesh.norms[3 * i ..][0..3], master.norms[3 * i ..][0..3]);
        }
    }

    if (carry_identity_bound and master.nv != 0) error_out.?.* = measured;
    return mesh;
}

const testing = std.testing;
const parser = @import("../parser/parser.zig");

var build_count = std.atomic.Value(u32).init(0);

fn makeTriangle(
    _: *const IfcFile,
    allocator: std.mem.Allocator,
    _: std.mem.Allocator,
    _: EntityInstance,
) std.mem.Allocator.Error!?Mesh {
    _ = build_count.fetchAdd(1, .monotonic);
    const verts = allocator.dupe(f32, &.{ 0, 0, 0, 1, 0, 0, 0, 1, 0 }) catch return error.OutOfMemory;
    const norms = allocator.dupe(f32, &.{ 0, 0, 1, 0, 0, 1, 0, 0, 1 }) catch {
        allocator.free(verts);
        return error.OutOfMemory;
    };
    const tris = allocator.dupe(u32, &.{ 0, 1, 2 }) catch {
        allocator.free(verts);
        allocator.free(norms);
        return error.OutOfMemory;
    };
    return .{ .allocator = allocator, .nv = 3, .nt = 1, .verts = verts, .norms = norms, .tris = tris };
}

fn slowTriangle(
    file: *const IfcFile,
    output_alloc: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    item: EntityInstance,
) std.mem.Allocator.Error!?Mesh {
    for (0..4096) |_| std.Thread.yield() catch {};
    return makeTriangle(file, output_alloc, scratch_alloc, item);
}

fn testFile() !IfcFile {
    return parser.parseBytes(testing.allocator,
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('t','2026',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCEXTRUDEDAREASOLID($,$,$,1.);
        \\ENDSEC;
        \\END-ISO-10303-21;
    , "cache-test.ifc");
}

test "MapMeshCache reuses master and transforms independent clones" {
    var file = try testFile();
    defer file.deinit();
    var cache = MapMeshCache.init(testing.allocator);
    defer cache.deinit();
    build_count.store(0, .monotonic);

    const item = file.byId(1).?;
    const identity = mapping.Mat4.identity();
    var translated = identity;
    translated.m[3] = 10;

    var a = (try cache.getOrBuild(&file, item, identity, testing.allocator, testing.allocator, makeTriangle)).?;
    defer a.deinit();
    var b = (try cache.getOrBuild(&file, item, translated, testing.allocator, testing.allocator, makeTriangle)).?;
    defer b.deinit();

    try testing.expectEqual(@as(u32, 1), build_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 1), cache.misses);
    try testing.expectEqual(@as(usize, 1), cache.hits);
    try testing.expectApproxEqAbs(@as(f32, 0), a.verts[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 10), b.verts[0], 1e-6);
    try testing.expect(a.verts.ptr != b.verts.ptr);
}

const ThreadCtx = struct {
    cache: *MapMeshCache,
    file: *IfcFile,
    item: EntityInstance,
    out: *?Mesh,
};

fn concurrentGet(ctx: *ThreadCtx) void {
    ctx.out.* = ctx.cache.getOrBuild(
        ctx.file,
        ctx.item,
        mapping.Mat4.identity(),
        testing.allocator,
        testing.allocator,
        slowTriangle,
    ) catch unreachable;
}

test "MapMeshCache builds a shared key once under concurrency" {
    if (comptime @import("builtin").single_threaded) return error.SkipZigTest;
    var file = try testFile();
    defer file.deinit();
    var cache = MapMeshCache.init(testing.allocator);
    defer cache.deinit();
    build_count.store(0, .monotonic);

    const n = 8;
    var outputs: [n]?Mesh = @splat(null);
    var contexts: [n]ThreadCtx = undefined;
    var threads: [n]std.Thread = undefined;
    const item = file.byId(1).?;
    for (0..n) |i| {
        contexts[i] = .{ .cache = &cache, .file = &file, .item = item, .out = &outputs[i] };
        threads[i] = try std.Thread.spawn(.{}, concurrentGet, .{&contexts[i]});
    }
    for (&threads) |*thread| thread.join();
    defer for (&outputs) |*mesh| if (mesh.*) |*m| m.deinit();

    try testing.expectEqual(@as(u32, 1), build_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 1), cache.misses);
    try testing.expectEqual(@as(usize, n - 1), cache.hits);
    for (outputs) |mesh| try testing.expect(mesh != null);
}

test "Masters.hold returns existing held metadata on duplicate key" {
    const a = testing.allocator;
    var held: Masters.Held = .empty;
    defer {
        Masters.release(&held);
        held.deinit(a);
    }
    var masters: Masters = .{
        .arena = ReusableScratchAllocator.init(a, 64 * 1024, 4096),
        .meshes = a,
    };
    defer masters.arena.deinit();
    masters.begin(&held);

    const key: Masters.Key = .{ .id = 42, .anchored = false };
    const m1 = (try makeTriangle(undefined, a, a, undefined)).?;
    const r1 = try masters.hold(key, .{
        .mesh = m1,
        .measured = false,
        .error_bound = null,
        .issues = .{},
        .master_id = 111,
        .master_flags = .{ .checked = true, .export_valid = true, .positive_support = true, .nondegenerate = true },
    });
    try testing.expectEqual(@as(usize, 111), r1.meta.id);
    try testing.expect(r1.meta.flags.export_valid);

    // Second hold on same key with different metadata must discard the new mesh
    // and return the actually held entry's metadata (id = 111).
    const m2 = (try makeTriangle(undefined, a, a, undefined)).?;
    const r2 = try masters.hold(key, .{
        .mesh = m2,
        .measured = true,
        .error_bound = .{ 0, 0, 0 },
        .issues = .{},
        .master_id = 999,
        .master_flags = .{ .checked = false },
    });
    try testing.expectEqual(@as(usize, 111), r2.meta.id);
    try testing.expect(r2.meta.flags.export_valid);
    try testing.expectEqual(r1.mesh.verts.ptr, r2.mesh.verts.ptr);
}
