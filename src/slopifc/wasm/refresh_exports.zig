//! M6 B1 product refresh in the worker (`edit/refresh.zig`).
//!
//! A host opens a scene for the full scene it displays, from a live pin it
//! holds; the scene takes its own reference on that pin and keeps it until
//! a patch is published or the scene closes. `refresh` pins the committed
//! head and returns a patch: owned geometry of the affected products in the
//! scene's frame (a live batch, read and released with the live batch
//! exports), the removed and companion product IDs, or a full-refresh
//! reason. The host publishes the patch, then applies it; publication is
//! refused for another scene's patch and once another patch moved the
//! scene, and discarding leaves the scene showing its old revision.
//!
//! Memory. Scenes and patches hold pins charged to the owner's edit memory.
//! The analysis scratch is bounded by the visit budget; the patch
//! preparation runs under the caller's byte cap, as `live_prepare` does. The
//! M2-B reverse index the walk reads is the owner's delete index, built here
//! on first use (explicit, unbounded) unless the caller forbids it.
const std = @import("std");
const pin = @import("../edit/pin.zig");
const refresh = @import("../edit/refresh.zig");
const delete_index = @import("../edit/delete_index.zig");
const live = @import("live_exports.zig");
const live_geometry = @import("../live_geometry.zig");
const models = @import("model.zig");
const Model = models.Model;
const types = @import("types.zig");
const mem = @import("memory.zig");
const edit_memory = @import("../edit/memory.zig");
const ok = types.ok;
const abi_allocator = mem.abi_allocator;
const owner_allocator = if (types.is_wasm) edit_memory.allocator else abi_allocator;

pub const SceneOptionsV3 = extern struct {
    version: u32 = 3,
    flags: u32 = 0,
    /// 1 automatic, 2 explicit model origin, 3 unknown, 4 stream reference.
    has_origin: u32 = 0,
    /// `refresh.CacheState` of the displayed scene: 0 unknown, 1 enabled,
    /// 2 disabled; 3 takes the cache run, bailout included, that the model's
    /// last immutable preparation recorded (unknown when none did), and
    /// ignores `bail`.
    cache: u32 = 0,
    origin: [3]f64 = .{ 0, 0, 0 },
    /// Rendered products of the displayed scene; 0 disables the percentage.
    products: u64 = 0,
    /// Byte cap of each frame-capture preparation; 0 is unbounded.
    limit_bytes: u64 = 0,
    /// `refresh.Bail` of the displayed preparation: 0 unknown, 1 bailed
    /// out, 2 ran without a bailout.
    bail: u32 = 0,
    /// Optional transfer buffer: one u64 product per instance followed
    /// by column-major [16]f32 matrices, then [7]f32 precision summaries.
    instances: u32 = 0,
    instance_count: u32 = 0,
    /// Three f64 values when has_origin is 4. Uses the V3 tail padding.
    reference: u32 = 0,
};

pub const SceneInfoV1 = extern struct {
    version: u32 = 1,
    size: u32 = @sizeOf(SceneInfoV1),
    scene: u32 = 0,
    preflight_enabled: u32 = 0,
    cache: u32 = 0,
    has_frame: u32 = 0,
    bail: u32 = 0,
    reserved: u32 = 0,
    revision: u64 = 0,
    storage: u64 = 0,
    owner: u64 = 0,
    reference_product: u64 = 0,
    reference: [3]f64 = .{ 0, 0, 0 },
    origin: [3]f64 = .{ 0, 0, 0 },
    /// Rendered products behind the percentage ceiling, after publications.
    products: u64 = 0,
};

pub const RefreshOptionsV1 = extern struct {
    version: u32 = 1,
    /// 1 builds the owner's M2-B reverse index when none is ready.
    build_index: u32 = 1,
    max_visits: u64 = 65_536,
    max_products: u32 = 256,
    scene_percent: u32 = 5,
    /// Cap on every byte the patch preparation requests; 0 is unbounded.
    limit_bytes: u64 = 0,
};

pub const RefreshInfoV2 = extern struct {
    version: u32 = 2,
    size: u32 = @sizeOf(RefreshInfoV2),
    patch: u32 = 0,
    /// `refresh.Reason`; nonzero means a full refresh is required.
    reason: u32 = 0,
    /// Live batch with the patched products' geometry; 0 when none.
    batch: u32 = 0,
    metadata_only: u32 = 0,
    /// 1 when this call built the reverse index.
    index_built: u32 = 0,
    prepare_count: u32 = 0,
    removed_count: u32 = 0,
    companion_count: u32 = 0,
    from_revision: u64 = 0,
    from_storage: u64 = 0,
    to_revision: u64 = 0,
    to_storage: u64 = 0,
    reason_id: u64 = 0,
    changed_rows: u64 = 0,
    geometry_rows: u64 = 0,
    metadata_rows: u64 = 0,
    overlay_rows: u64 = 0,
    visits: u64 = 0,
    affected: u64 = 0,
    maps: u64 = 0,
    deleted: u64 = 0,
    /// Requested bytes of the patch preparation (peak) and its result.
    peak_bytes: u64 = 0,
    retained_bytes: u64 = 0,
    /// Retained bytes of the reverse index.
    index_bytes: u64 = 0,
    pages_before: u32 = 0,
    pages_after: u32 = 0,
    /// Patch-owned, valid until publication/discard. No batch for moves.
    move_count: u32 = 0,
    move_rows: u32 = 0,
    move_matrices: u32 = 0,
    /// Source reference for a replacement batch, read before the next
    /// call. Zero denotes direct subtraction of the model origin.
    batch_reference: u32 = 0,
};

comptime {
    // Layouts read by packages/wasm/src/abi/raw-api.ts.
    std.debug.assert(@sizeOf(SceneOptionsV3) == 72);
    std.debug.assert(@offsetOf(SceneOptionsV3, "instances") == 60);
    std.debug.assert(@offsetOf(SceneOptionsV3, "reference") == 68);
    std.debug.assert(@offsetOf(SceneOptionsV3, "origin") == 16);
    std.debug.assert(@offsetOf(SceneOptionsV3, "products") == 40);
    std.debug.assert(@sizeOf(SceneInfoV1) == 120);
    std.debug.assert(@offsetOf(SceneInfoV1, "revision") == 32);
    std.debug.assert(@offsetOf(SceneInfoV1, "reference") == 64);
    std.debug.assert(@offsetOf(SceneInfoV1, "products") == 112);
    std.debug.assert(@sizeOf(RefreshOptionsV1) == 32);
    std.debug.assert(@sizeOf(RefreshInfoV2) == 192);
    std.debug.assert(@offsetOf(RefreshInfoV2, "move_count") == 176);
    std.debug.assert(@offsetOf(RefreshInfoV2, "batch_reference") == 188);
    std.debug.assert(@offsetOf(RefreshInfoV2, "from_revision") == 40);
    std.debug.assert(@offsetOf(RefreshInfoV2, "peak_bytes") == 144);
    std.debug.assert(@offsetOf(RefreshInfoV2, "pages_before") == 168);
}

fn readOptions(comptime T: type, ptr: ?*align(1) const T) ?T {
    const options = ptr orelse return null;
    if (@intFromPtr(options) % @alignOf(T) != 0 or !mem.validSlice(T, @as([*]align(1) const T, @ptrCast(options)), 1)) return null;
    return options.*;
}

fn findScene(state: *live.LiveState, id: u32) ?*refresh.Scene {
    for (state.scenes.items) |entry| if (entry.id == id) return entry.scene;
    return null;
}

fn findPatch(state: *live.LiveState, id: u32) ?usize {
    for (state.patches.items, 0..) |entry, i| if (entry.id == id) return i;
    return null;
}

/// Scene and patch handles count from 1 in every model, so a host holding
/// handles of two models can name another model's scene or patch by
/// mistake. Every call that names one also passes the owner identity its
/// scene reported (`SceneInfoV1.owner`), and a mismatch is refused before
/// anything is read, published or released.
fn sameOwner(scene: *const refresh.Scene, owner: u64) bool {
    return scene.snapshot.stamp.owner == owner;
}

fn wrongOwner() i32 {
    return live.failure(error.SceneMismatch);
}

fn context(model: *Model, state: *live.LiveState) !refresh.Context {
    return .{ .role_base = try live.ensureIndex(model, state), .delta_allocator = owner_allocator };
}

/// Open a scene for the full scene the host displays at pin `pin_id`.
/// `owner` is the owner identity that pin reported (`LivePin.owner`); a pin
/// ID of another model is refused (`SceneMismatch`) before anything opens.
pub export fn slopifc_wasm_edit_refresh_scene_open(handle: u32, pin_id: u32, owner: u64, options_ptr: ?*align(1) const SceneOptionsV3, out: *align(1) SceneInfoV1) i32 {
    if (mem.validateOutput(SceneInfoV1, out, "invalid refresh scene output")) |s| return s;
    out.* = .{};
    const model = switch (live.requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const o = readOptions(SceneOptionsV3, options_ptr) orelse return mem.fail(.invalid_argument, "invalid refresh scene options pointer", .{});
    if (o.version != 3 or o.cache > 3 or o.bail > 2 or o.has_origin > 4 or (o.has_origin >= 3 and o.instance_count != 0)) return mem.fail(.invalid_argument, "invalid refresh scene options", .{});
    const reference: ?[3]f64 = switch (o.has_origin) {
        2 => .{ 0, 0, 0 },
        4 => blk: {
            if (o.reference == 0 or o.reference % 8 != 0 or
                (!types.is_wasm and @as(u64, o.reference) + 24 > @sizeOf(@TypeOf(mem.statics))))
                return mem.fail(.invalid_argument, "invalid refresh reference", .{});
            const ptr: *const [3]f64 = @ptrFromInt(mem.addressOf(o.reference));
            if (!mem.validSlice(f64, ptr, 3)) return mem.fail(.invalid_argument, "invalid refresh reference", .{});
            for (ptr.*) |v| if (!std.math.isFinite(v)) return mem.fail(.invalid_argument, "invalid refresh reference", .{});
            break :blk ptr.*;
        },
        else => null,
    };
    const instances: ?refresh.Instances = if (o.instance_count == 0) null else blk: {
        const Row = [@sizeOf(u64) + @sizeOf([16]f32) + @sizeOf(refresh.MeshPrecision.Summary)]u8;
        if (o.instances == 0 or o.instances % 8 != 0 or o.instance_count > std.math.maxInt(u32) / @sizeOf(Row))
            return mem.fail(.invalid_argument, "invalid refresh instances", .{});
        const ids: [*]const u64 = @ptrFromInt(mem.addressOf(o.instances));
        if (!mem.validSlice(Row, ids, o.instance_count) or (!types.is_wasm and @as(u64, o.instances) + @sizeOf(Row) * @as(u64, o.instance_count) > @sizeOf(@TypeOf(mem.statics))))
            return mem.fail(.invalid_argument, "invalid refresh instances span", .{});
        const matrices: [*]const [16]f32 = @ptrCast(ids + o.instance_count);
        const precision: [*]const refresh.MeshPrecision.Summary = @ptrCast(matrices + o.instance_count);
        break :blk .{ .products = ids[0..o.instance_count], .matrices = matrices[0..o.instance_count], .precision = precision[0..o.instance_count] };
    };
    for (o.origin) |value| if (!std.math.isFinite(value)) return mem.fail(.invalid_argument, "refresh scene origin must be finite", .{});
    const state = live.stateOf(model) catch |err| return live.failure(err);
    if (state.next_scene == std.math.maxInt(u32)) return mem.fail(.range, "refresh scene handles exhausted", .{});
    state.scenes.ensureUnusedCapacity(abi_allocator, 1) catch |err| return live.failure(err);
    const snapshot = live.findPin(state, pin_id) orelse return mem.fail(.invalid_handle, "invalid live pin", .{});
    if (snapshot.stamp.owner != owner) return wrongOwner();
    live.begin(state, snapshot, live.scope_full);
    const ctx = context(model, state) catch |err| return live.failure(err);
    const cache = snapshotCache(model, state, o);
    const scene = refresh.Scene.open(abi_allocator, snapshot, ctx, .{
        .flags = o.flags,
        .instances = instances,
        .origin = if (o.has_origin != 0) o.origin else null,
        .reference = reference,
        .unknown_origin = o.has_origin == 3,
        .products = o.products,
        .cache = cache.cache,
        .bail = cache.bail,
        .quality = live.curveQuality(model, state),
        .limit_bytes = live.limitOf(o.limit_bytes),
    }) catch |err| return live.failure(err);
    const id = state.next_scene;
    state.next_scene += 1;
    state.scenes.appendAssumeCapacity(.{ .id = id, .scene = scene });
    out.* = info(id, scene);
    return ok;
}

/// The cache state and bailout of the options, or for `cache` 3 the run of
/// the model's immutable preparation. That preparation bailed out when the
/// cache bailed before live geometry began (`LiveState.snapshot_bailouts`;
/// one model per instance). Without a bailout it ran the cache when it
/// looked anything up; without lookups the state stays unknown, which
/// `Scene.open` resolves to enabled when the preflight admitted the cache
/// and otherwise routes mapped changes `admission`. No immutable
/// preparation, or live geometry that began before it (the capture cannot
/// see its bailout), leaves both unknown.
fn snapshotCache(model: *const Model, state: *const live.LiveState, o: SceneOptionsV3) struct { cache: refresh.CacheState, bail: refresh.Bail } {
    if (o.cache != 3) return .{ .cache = @fromBackingInt(@intCast(o.cache)), .bail = @fromBackingInt(@intCast(o.bail)) };
    if (model.prepare_scratch_high_water_bytes == 0) return .{ .cache = .unknown, .bail = .unknown };
    const bailouts = state.snapshot_bailouts orelse return .{ .cache = .unknown, .bail = .unknown };
    if (bailouts != 0) return .{ .cache = .disabled, .bail = .bailed };
    return .{ .cache = if (model.shared_cache_hits + model.shared_cache_misses != 0) .enabled else .unknown, .bail = .clean };
}

fn info(id: u32, scene: *const refresh.Scene) SceneInfoV1 {
    const frame = scene.frame orelse refresh.RenderFrame{};
    return .{
        .scene = id,
        .preflight_enabled = @intFromBool(scene.preflight_enabled),
        .cache = @backingInt(scene.cache),
        .has_frame = if (scene.unknown_origin) 2 else @intFromBool(scene.frame != null),
        .bail = @backingInt(scene.bail),
        .products = scene.products,
        .revision = scene.snapshot.stamp.revision,
        .storage = scene.snapshot.stamp.storage,
        .owner = scene.snapshot.stamp.owner,
        .reference_product = scene.reference_product,
        .reference = frame.reference,
        .origin = frame.origin,
    };
}

/// The scene's current record (revision, frame and cache state). `owner`
/// is the identity the scene reported when it opened.
pub export fn slopifc_wasm_edit_refresh_scene_info(handle: u32, scene_id: u32, owner: u64, out: *align(1) SceneInfoV1) i32 {
    if (mem.validateOutput(SceneInfoV1, out, "invalid refresh scene output")) |s| return s;
    out.* = .{};
    const model = switch (live.requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const state = live.stateOf(model) catch |err| return live.failure(err);
    const scene = findScene(state, scene_id) orelse return mem.fail(.invalid_handle, "invalid refresh scene", .{});
    if (!sameOwner(scene, owner)) return wrongOwner();
    out.* = info(scene_id, scene);
    return ok;
}

/// Close a scene; every unpublished patch of it is still valid to discard.
/// Another model's scene (`owner` differs) is refused and stays open.
pub export fn slopifc_wasm_edit_refresh_scene_close(handle: u32, scene_id: u32, owner: u64) i32 {
    const model = switch (live.requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const edit_state = model.edit_abi orelse return ok;
    const state = live.liveOf(edit_state) orelse return ok;
    for (state.scenes.items, 0..) |entry, i| if (entry.id == scene_id) {
        if (!sameOwner(entry.scene, owner)) return wrongOwner();
        entry.scene.close();
        _ = state.scenes.swapRemove(i);
        state.registry.invalidateUnshared();
        return ok;
    };
    return ok;
}

/// The owner's ready M2-B reverse index, built now when allowed.
fn reverseIndex(model: *Model, build: bool, built: *bool) !?*const delete_index.Index {
    const o = model.overlay orelse return null;
    if (o.delete_cache == null) {
        if (!build) return null;
        o.delete_cache = delete_index.Cache.init(o.allocator);
    }
    const cache = &o.delete_cache.?;
    if (cache.index == null) {
        if (!build) return null;
        while (cache.index == null) try cache.step(model.editBase(), o, .{}, std.math.maxInt(u32), false, o.delete_fallback_scans);
        if (o.highest_base_reference == null) o.highest_base_reference = cache.index.?.highest;
        built.* = true;
    }
    return &cache.index.?;
}

/// Refresh a scene to the committed head. `out.patch` names an owned patch
/// to publish or discard, also for a full-refresh reason; it carries the
/// scene's `owner`, which publish and discard check.
pub export fn slopifc_wasm_edit_refresh(handle: u32, scene_id: u32, owner: u64, nonce: u64, options_ptr: ?*align(1) const RefreshOptionsV1, out: *align(1) RefreshInfoV2) i32 {
    if (mem.validateOutput(RefreshInfoV2, out, "invalid refresh output")) |s| return s;
    out.* = .{};
    const model = switch (live.requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const o = readOptions(RefreshOptionsV1, options_ptr) orelse return mem.fail(.invalid_argument, "invalid refresh options pointer", .{});
    if (o.version != 1 or o.build_index > 1 or o.max_visits == 0 or o.max_products == 0 or o.scene_percent == 0 or o.scene_percent > 100) return mem.fail(.invalid_argument, "invalid refresh options", .{});
    if (nonce == 0) return mem.fail(.invalid_argument, "refresh requires a nonzero host nonce", .{});
    const state = live.stateOf(model) catch |err| return live.failure(err);
    const scene = findScene(state, scene_id) orelse return mem.fail(.invalid_handle, "invalid refresh scene", .{});
    if (!sameOwner(scene, owner)) return wrongOwner();
    if (state.next_patch == std.math.maxInt(u32)) return mem.fail(.range, "refresh patch handles exhausted", .{});
    state.patches.ensureUnusedCapacity(abi_allocator, 1) catch |err| return live.failure(err);
    live.reserveBatch() catch |err| return live.failure(err);
    if (state.identity == 0) state.identity = @import("view_exports.zig").identityFrom(nonce);
    state.registry.dropStale(live.host(model, state).stamp());
    const target = pin.acquire(live.host(model, state), null) catch |err| return live.failure(err);
    defer target.releaseLocked();
    live.begin(state, target, live.scope_selected);
    const pages_before = state.stats.pages_before;
    var built = false;
    // An index that does not fit leaves the refresh to route
    // `index_unavailable`; the cache discarded its partial build.
    // Its only error is OutOfMemory.
    const index = reverseIndex(model, o.build_index == 1, &built) catch null;
    const ctx = context(model, state) catch |err| return live.failure(err);
    const patch = refresh.refresh(abi_allocator, scene, target, index, ctx, .{
        .limits = .{ .max_visits = o.max_visits, .max_products = o.max_products, .scene_percent = o.scene_percent },
        .limit_bytes = live.limitOf(o.limit_bytes),
    }) catch |err| {
        const status = live.failure(err);
        live.record(state, .{}, status);
        return status;
    };
    live.record(state, patch.stats, ok);
    const id = state.next_patch;
    state.next_patch += 1;
    var result: RefreshInfoV2 = .{
        .patch = id,
        .reason = @backingInt(patch.plan.reason),
        .metadata_only = @intFromBool(patch.plan.metadata_only),
        .index_built = @intFromBool(built),
        .prepare_count = @intCast(patch.plan.prepare.len),
        .removed_count = @intCast(patch.removed.len),
        .companion_count = @intCast(patch.plan.companions.len),
        .from_revision = patch.from.revision,
        .from_storage = patch.from.storage,
        .to_revision = patch.to.revision,
        .to_storage = patch.to.storage,
        .reason_id = patch.plan.reason_id,
        .changed_rows = patch.plan.counts.changed_rows,
        .geometry_rows = patch.plan.counts.geometry_rows,
        .metadata_rows = patch.plan.counts.metadata_rows,
        .overlay_rows = patch.plan.counts.overlay_rows,
        .visits = patch.plan.counts.visits,
        .affected = patch.plan.counts.affected,
        .maps = patch.plan.counts.maps,
        .deleted = patch.plan.counts.deleted,
        .peak_bytes = patch.stats.peak_bytes,
        .index_bytes = if (index) |reverse| (@as(u64, reverse.offsets.len) + reverse.holders.len) * 4 else 0,
        .pages_before = pages_before,
    };
    if (patch.plan.moves) |moves| {
        result.move_count = @intCast(moves.rows.len);
        result.move_rows = mem.offsetOf(moves.rows.ptr);
        result.move_matrices = mem.offsetOf(moves.matrices.ptr);
        result.retained_bytes = moves.bytes();
    } else if (patch.takeBatch()) |batch| {
        result.retained_bytes = batch.output.active_bytes;
        if (scene.frame) |*frame| {
            if (scene.reference_product == patch.reference_product)
                result.batch_reference = mem.offsetOf(&frame.reference);
        }
        result.batch = live.registerBatch(batch);
    }
    state.patches.appendAssumeCapacity(.{ .id = id, .patch = patch });
    result.pages_after = mem.noteWasmPages();
    out.* = result;
    return ok;
}

/// Patch IDs by kind: 0 prepared, 1 removed, 2 companions, 3 deleted,
/// 4 relabeled (own attributes changed outside geometry, as on a
/// metadata-only patch). The span stays valid until the patch is published
/// or discarded. Another model's patch (`owner` differs) is refused.
pub export fn slopifc_wasm_edit_refresh_ids(handle: u32, patch_id: u32, kind: u32, owner: u64, out: *align(1) types.Span) i32 {
    if (mem.validateOutput(types.Span, out, "invalid refresh ids output")) |s| return s;
    out.* = .{};
    const model = switch (live.requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const state = live.stateOf(model) catch |err| return live.failure(err);
    const index = findPatch(state, patch_id) orelse return mem.fail(.invalid_handle, "invalid refresh patch", .{});
    const patch = state.patches.items[index].patch;
    if (patch.from.owner != owner) return wrongOwner();
    const ids: []const u64 = switch (kind) {
        0 => patch.plan.prepare,
        1 => patch.removed,
        2 => patch.plan.companions,
        3 => patch.plan.deleted,
        4 => patch.plan.relabeled,
        else => return mem.fail(.invalid_argument, "invalid refresh ids kind", .{}),
    };
    out.* = .{ .ptr = if (ids.len == 0) 0 else mem.offsetOf(ids.ptr), .len = @intCast(ids.len) };
    return ok;
}

/// Install a patch on its scene. Refused (status invalid_state,
/// `SceneMismatch`) without touching either handle when `owner` is not this
/// model's: the host named another model's scene or patch. Otherwise
/// refused when another scene of this model refreshed the patch
/// (`SceneMismatch`), when the scene no longer shows the patch's source
/// revision or when the patch requires a full refresh, and the patch is
/// released either way.
pub export fn slopifc_wasm_edit_refresh_publish(handle: u32, scene_id: u32, patch_id: u32, owner: u64) i32 {
    const model = switch (live.requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const state = live.stateOf(model) catch |err| return live.failure(err);
    const scene = findScene(state, scene_id) orelse return mem.fail(.invalid_handle, "invalid refresh scene", .{});
    const index = findPatch(state, patch_id) orelse return mem.fail(.invalid_handle, "invalid refresh patch", .{});
    const patch = state.patches.items[index].patch;
    if (!sameOwner(scene, owner) or patch.from.owner != owner) return wrongOwner();
    defer {
        patch.destroy();
        _ = state.patches.swapRemove(index);
        state.registry.invalidateUnshared();
    }
    scene.publish(patch) catch |err| return live.failure(err);
    return ok;
}

/// Release an unpublished patch; its scene keeps showing its old revision.
/// Another model's patch (`owner` differs) is refused and kept.
pub export fn slopifc_wasm_edit_refresh_discard(handle: u32, patch_id: u32, owner: u64) i32 {
    const model = switch (live.requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const edit_state = model.edit_abi orelse return ok;
    const state = live.liveOf(edit_state) orelse return ok;
    const index = findPatch(state, patch_id) orelse return ok;
    if (state.patches.items[index].patch.from.owner != owner) return wrongOwner();
    state.patches.items[index].patch.destroy();
    _ = state.patches.swapRemove(index);
    state.registry.invalidateUnshared();
    return ok;
}

/// 6: include local bounds for clearance between sibling instances.
export fn slopifc_wasm_edit_refresh_version() u32 {
    return 6;
}

/// One geometry in a chunk-local index space. No allocation or memory
/// growth: the caller can borrow a sealed upload directly.
export fn slopifc_wasm_edit_refresh_precision(vertices: [*]align(1) const f32, floats: u32, stride: u32, indices: [*]align(1) const u32, count: u32, first: u32, out: *align(1) refresh.MeshPrecision.Summary) i32 {
    if (mem.validateOutput(refresh.MeshPrecision.Summary, out, "invalid refresh precision output")) |s| return s;
    if (@intFromPtr(vertices) % 4 != 0 or @intFromPtr(indices) % 4 != 0 or
        !mem.validSlice(f32, vertices, floats) or !mem.validSlice(u32, indices, count))
        return mem.fail(.invalid_argument, "invalid refresh mesh span", .{});
    const mesh: refresh.MeshPrecision = .{ .vertices = @alignCast(vertices[0..floats]), .stride = stride };
    out.* = mesh.summarize(@alignCast(indices[0..count]), first);
    return ok;
}

// ---------------------------------------------------------------------------
// Full patches (M6 geometry stream, design 2.6): the whole target scene as
// a stream of product windows in the scene's frame. The patch holds the
// target pin; the scene keeps its own until the drained stream publishes as
// one swap (`refresh_publish`). Refused publications and discards leave the
// scene showing its old revision.

/// Begin a full patch of `scene_id` to the committed head. `out_patch`
/// names it for `refresh_full_next`, `_info`, `refresh_publish` and
/// `refresh_discard`, which check `owner`. The stream's frame and quality
/// are the scene's; `has_frame`, `reference` and `origin` are ignored.
pub export fn slopifc_wasm_edit_refresh_full_begin(handle: u32, scene_id: u32, owner: u64, nonce: u64, options_ptr: ?*align(1) const live.LiveStreamOptionsV1, out_patch: *align(1) u32) i32 {
    if (mem.validateOutput(u32, out_patch, "invalid refresh patch output")) |s| return s;
    out_patch.* = 0;
    const model = switch (live.requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const o = live.readStreamOptions(options_ptr) orelse return mem.fail(.invalid_argument, "invalid live stream options", .{});
    if (nonce == 0) return mem.fail(.invalid_argument, "refresh requires a nonzero host nonce", .{});
    const state = live.stateOf(model) catch |err| return live.failure(err);
    const scene = findScene(state, scene_id) orelse return mem.fail(.invalid_handle, "invalid refresh scene", .{});
    if (!sameOwner(scene, owner)) return wrongOwner();
    if (state.next_patch == std.math.maxInt(u32)) return mem.fail(.range, "refresh patch handles exhausted", .{});
    state.patches.ensureUnusedCapacity(abi_allocator, 1) catch |err| return live.failure(err);
    if (state.identity == 0) state.identity = @import("view_exports.zig").identityFrom(nonce);
    state.registry.dropStale(live.host(model, state).stamp());
    const target = pin.acquire(live.host(model, state), null) catch |err| return live.failure(err);
    defer target.releaseLocked();
    live.begin(state, target, live.scope_full);
    const ctx = context(model, state) catch |err| return live.failure(err);
    var stats: live_geometry.StreamStats = .{};
    const patch = refresh.beginFull(abi_allocator, scene, target, ctx, .{
        .batch = live.streamBatchOptions(o),
        .window_bytes = o.window_bytes,
        .limit_bytes = live.limitOf(o.limit_bytes),
        .stats = &stats,
    }) catch |err| {
        const status = live.failure(err);
        live.recordStream(&state.stats, state, stats, status);
        return status;
    };
    live.recordStream(&state.stats, state, patch.stream.?.stats, ok);
    const id = state.next_patch;
    state.next_patch += 1;
    state.patches.appendAssumeCapacity(.{ .id = id, .patch = patch });
    out_patch.* = id;
    return ok;
}

fn fullStream(state: *live.LiveState, patch_id: u32, owner: u64) union(enum) { status: i32, patch: *refresh.Patch } {
    const index = findPatch(state, patch_id) orelse return .{ .status = mem.fail(.invalid_handle, "invalid refresh patch", .{}) };
    const patch = state.patches.items[index].patch;
    if (patch.from.owner != owner) return .{ .status = wrongOwner() };
    if (patch.stream == null) return .{ .status = mem.fail(.invalid_argument, "not a full refresh patch", .{}) };
    return .{ .patch = patch };
}

/// Pull a full patch's stream once: an owned live batch in `out_batch`
/// (state 1), a window without instances (2), or the end (0).
pub export fn slopifc_wasm_edit_refresh_full_next(handle: u32, patch_id: u32, owner: u64, out_batch: *align(1) u32, out_state: *align(1) u32) i32 {
    if (mem.validateOutput(u32, out_batch, "invalid batch output")) |s| return s;
    if (mem.validateOutput(u32, out_state, "invalid stream state output")) |s| return s;
    out_batch.* = 0;
    out_state.* = live.stream_done;
    const model = switch (live.requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const state = live.stateOf(model) catch |err| return live.failure(err);
    const patch = switch (fullStream(state, patch_id, owner)) {
        .status => |s| return s,
        .patch => |p| p,
    };
    return live.pullStream(state, patch.stream.?, out_batch, out_state);
}

/// A full patch's stream summary (`LiveStreamInfoV1`).
pub export fn slopifc_wasm_edit_refresh_full_info(handle: u32, patch_id: u32, owner: u64, out: *align(1) live.LiveStreamInfoV1) i32 {
    if (mem.validateOutput(live.LiveStreamInfoV1, out, "invalid live stream info output")) |s| return s;
    out.* = .{};
    const model = switch (live.requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const state = live.stateOf(model) catch |err| return live.failure(err);
    const patch = switch (fullStream(state, patch_id, owner)) {
        .status => |s| return s,
        .patch => |p| p,
    };
    out.* = live.streamInfo(patch.stream.?);
    return ok;
}
