//! M7 C1b worker Compare: the C1a engine over two pinned views in one WASM
//! owner, with compare-only stores for a streamed second file.
//!
//! Routing. An endpoint is either a view handle of the instance's model
//! (`view_exports.zig`: the current or opened revision, or any retained
//! view) or a compare store: a second IFC file streamed into this instance
//! and opened read-only at revision zero. Both endpoints of a job therefore
//! live in one owner, so the engine reads both stores directly and the
//! browser coordinator moves only results, pages and value chunks. Two
//! files open as the worker's model plus one store; a workspace session
//! compares its own views, or a view against a store, with no second parse.
//!
//! Isolation from the unedited read path (fuel read guard):
//! - The shipped module links this file and the C1a engine as a separate
//!   object (`compare_wasm_root.zig`, see `build.zig`), so LLVM compiles the read
//!   path exactly as before: no read-path helper gains a caller and no
//!   inlining decision there changes. This file therefore imports no file
//!   that declares exports; it reaches the model only through exported
//!   functions (`compare_bridge.zig` and the A1a view retain/release).
//! - Stores, jobs and source regions live in this module's own registries,
//!   never in `Model`, `IfcFile` or `EditState`, and close needs no hook:
//!   a job checks the model's address and open generation before each read.
//! - The object has its own error buffer (`slopifc_wasm_edit_compare_last_error`)
//!   and allocator state (`std.heap.wasm_allocator`, charged to the job or
//!   store counter below).
//!
//! Lifetimes. A job keeps a retained view handle per model endpoint (closing
//! the model releases it with every other view) and a reference per store.
//! Pages, summaries and value chunks are borrowed until the next call on
//! the same job, release or close. Once either endpoint closes, later reads
//! of the job return `compare: ClosedModel`; bytes already copied by the host
//! stay valid.
//!
//! Source regions. Store sources use exact linear-memory pages, as model
//! sources do (`memory.allocSourceBytes`), because the WASM allocator rounds
//! large requests to a power of two. Linear memory never shrinks, so a
//! released region is kept and reused by the next store that fits.
const std = @import("std");
const wasm_sort = @import("../wasm_sort.zig");
const builtin = @import("builtin");
const types = @import("types.zig");
const mem = @import("memory.zig");
const pin = @import("../edit/pin.zig");
const read = @import("../edit/reader.zig");
const edit = @import("../edit/overlay.zig");
const compare = @import("../edit/compare.zig");
const result_mod = compare.result;
const wire = @import("../edit/compare/wire.zig");
const layout = @import("../edit/compare/layout.zig");
const polling = @import("../edit/compare/control.zig");
const RecordStore = @import("../parser/record_store.zig").RecordStore;
const TypeLookup = @import("../parser/lazy_file.zig").TypeLookup;
const Schema = @import("../schema/metadata.zig").Schema;
const ok = types.ok;
const is_wasm = types.is_wasm;
/// The object's own heap on wasm32; the shared host heap in tests.
const allocator = if (is_wasm) std.heap.wasm_allocator else mem.abi_allocator;

/// True when linked as the separate object; false when a test root compiles
/// this file with the rest of the ABI.
const separate = @hasDecl(@import("root"), "slopifc_compare_object");

/// Main-module functions, by symbol in the object and directly in tests.
const host = if (separate) struct {
    extern fn slopifc_wasm_source_digest(handle: u32, out: *align(1) [32]u8) i32;
    extern fn slopifc_wasm_edit_compare_layout(out: *align(1) u64) i32;
    extern fn slopifc_wasm_edit_compare_bridge_view(handle: u32, view: u32, out: *align(1) usize) i32;
    extern fn slopifc_wasm_edit_view_retain(handle: u32, id: u32, out_view: *align(1) u32) i32;
    extern fn slopifc_wasm_edit_view_release(handle: u32, id: u32) i32;
} else struct {
    const b = @import("compare_bridge.zig");
    const v = @import("view_exports.zig");
    const slopifc_wasm_source_digest = @import("session_exports.zig").slopifc_wasm_source_digest;
    const slopifc_wasm_edit_compare_layout = b.slopifc_wasm_edit_compare_layout;
    const slopifc_wasm_edit_compare_bridge_view = b.slopifc_wasm_edit_compare_bridge_view;
    const slopifc_wasm_edit_view_retain = v.slopifc_wasm_edit_view_retain;
    const slopifc_wasm_edit_view_release = v.slopifc_wasm_edit_view_release;
};

/// Bytes of the last refused request, for the error message.
var last_request: usize = 0;

fn fail(status: types.Status, comptime fmt: []const u8, args: anytype) i32 {
    return mem.fail(status, fmt, args);
}

/// The message of this object's last failing call (the main module keeps
/// its own in `slopifc_wasm_last_error`).
pub export fn slopifc_wasm_edit_compare_last_error(out: *align(1) types.Span) i32 {
    if (@intFromPtr(out) % @alignOf(u32) != 0) return @backingInt(types.Status.invalid_argument);
    out.* = types.Span.of(mem.statics.error_buf[0..mem.statics.error_len]);
    return ok;
}

// Schema lookups for the store index (as `model.zig`'s, which this object
// must not import).
fn schemaContext(schema: Schema) *const anyopaque {
    return @ptrFromInt(@as(usize, @backingInt(schema)) + 1);
}
fn schemaFromContext(context: *const anyopaque) Schema {
    return @fromBackingInt(@intCast(@as(usize, @intFromPtr(context)) - 1));
}
fn schemaEntityIndex(context: *const anyopaque, name: []const u8) ?u16 {
    return schemaFromContext(context).entityIndex(name);
}
fn schemaEntityName(context: *const anyopaque, type_id: u16) []const u8 {
    return schemaFromContext(context).entityName(type_id);
}

/// Store owner identity: the host nonce mixed with an object-local counter
/// (splitmix64, as `view_exports.identityFrom`); never zero.
var next_identity: u64 = 1;
fn identityFrom(nonce: u64) u64 {
    const counter = next_identity;
    next_identity += 1;
    var mixed = nonce +% counter *% 0x9e3779b97f4a7c15;
    mixed = (mixed ^ (mixed >> 30)) *% 0xbf58476d1ce4e5b9;
    mixed = (mixed ^ (mixed >> 27)) *% 0x94d049bb133111eb;
    mixed ^= mixed >> 31;
    return if (mixed == 0) 1 else mixed;
}

fn hostEmit(stream: u32, ptr: u32, len: u32) i32 {
    if (!is_wasm) return 1;
    const callback = @extern(*const fn (u32, u32, u32) callconv(.c) i32, .{ .name = "slopifc_wasm_emit", .library_name = "env" });
    return callback(stream, ptr, len);
}

/// Host milliseconds through the reserved clock stream (as `mesh_exports`).
fn hostMilliseconds() f64 {
    var timestamp: f64 = 0;
    if (hostEmit(std.math.maxInt(u32), @truncate(@intFromPtr(&timestamp)), @sizeOf(f64)) != 0) return 0;
    return timestamp;
}

/// Host cancellation through the reserved poll stream (as `mesh_exports`);
/// an unknown stream answers nonzero, which never cancels.
const poll_context: u8 = 0;
pub fn hostCancelled(_: *const anyopaque) bool {
    var requested: u32 = 0;
    if (hostEmit(std.math.maxInt(u32) - 1, @truncate(@intFromPtr(&requested)), @sizeOf(u32)) != 0) return false;
    return requested != 0;
}

/// The engine asks at every check (`control.Control.check`: every charge,
/// every 256 rows, every 64 KiB scanned). A host crossing costs far more
/// than a check, so the first check of a run and then every
/// `host_poll_every`-th cross into the host; the run polls once more after
/// the engine returns.
const host_poll_every: u32 = 1024;
var host_poll_checks: u32 = 0;
fn hostPollThrottled(context: *const anyopaque) bool {
    const n = host_poll_checks;
    host_poll_checks +%= 1;
    if (n % host_poll_every != 0) return false;
    return hostCancelled(context);
}

pub const compare_abi_version: u32 = 1;

pub const endpoint_view: u32 = 1;
pub const endpoint_store: u32 = 2;

pub const EndpointV1 = extern struct {
    /// 1 a view handle of the instance's model, 2 a compare store.
    kind: u32 = 0,
    id: u32 = 0,
    /// Display name (UTF-8), copied into the result.
    name: types.Span = .{},
};

pub const flag_tolerance = wire.flag_tolerance;
pub const flag_fast_path_off = wire.flag_fast_path_off;
/// Poll the host (`env.slopifc_wasm_emit` stream `maxInt(u32) - 1`) for
/// cancellation: at the run's first engine check, every 1,024 checks after
/// it, and once after the engine returns.
pub const flag_host_poll = wire.flag_host_poll;
pub const categories_default = wire.categories_default;

/// Compare request: the shared 112-byte prefix (`edit/compare/wire.zig`,
/// also the native C request's first 112 bytes), then both endpoints.
pub const RequestV1 = extern struct {
    prefix: wire.RequestV1 = .{ .size = @sizeOf(RequestV1) },
    from: EndpointV1 = .{},
    to: EndpointV1 = .{},
};

pub const JobInfoV1 = extern struct {
    version: u32 = 1,
    size: u32 = @sizeOf(JobInfoV1),
    job: u32 = 0,
    /// 0 complete, 1 partial, 2 schema_mismatch.
    status: u32 = 0,
    entries: u64 = 0,
    products: u64 = 0,
    /// Requested high water of the job (scratch and result).
    peak_bytes: u64 = 0,
    /// Requested bytes the result retains.
    retained_bytes: u64 = 0,
    /// Host-clock time of the engine call and of the model digest.
    run_ns: u64 = 0,
    digest_ns: u64 = 0,
    /// Linear memory before and after the run, in 64 KiB pages.
    pages_before: u32 = 0,
    pages_after: u32 = 0,
};

pub const StoreInfoV1 = extern struct {
    version: u32 = 1,
    size: u32 = @sizeOf(StoreInfoV1),
    id: u32 = 0,
    utf8_bom: u32 = 0,
    owner: u64 = 0,
    live_rows: u64 = 0,
    source_bytes: u64 = 0,
    /// Exact pages reserved for the source (reused region included).
    region_bytes: u64 = 0,
    /// Requested bytes the index retains, and its high water while opening.
    index_bytes: u64 = 0,
    index_peak_bytes: u64 = 0,
    open_ns: u64 = 0,
    digest: [32]u8 = @splat(0),
    schema: [16]u8 = @splat(0),
};

/// One page request: the shared 56-byte `wire.PageRequestV1`.
pub const PageRequestV1 = wire.PageRequestV1;

pub const StatsV1 = extern struct {
    version: u32 = 1,
    size: u32 = @sizeOf(StatsV1),
    stores: u32 = 0,
    jobs: u32 = 0,
    /// Exact pages held by store sources, and by released reusable regions.
    region_bytes: u64 = 0,
    free_region_bytes: u64 = 0,
    index_bytes: u64 = 0,
    job_bytes: u64 = 0,
    /// Linear memory now, in 64 KiB pages.
    pages: u32 = 0,
    reserved: u32 = 0,
    stores_opened: u64 = 0,
    jobs_run: u64 = 0,
    jobs_cancelled: u64 = 0,
    refused_capacity: u64 = 0,
};

comptime {
    // Layouts read by packages/wasm/src/core/compare.ts.
    std.debug.assert(@sizeOf(EndpointV1) == 16);
    std.debug.assert(@sizeOf(RequestV1) == 144);
    std.debug.assert(@offsetOf(RequestV1, "from") == 112);
    std.debug.assert(@offsetOf(RequestV1, "to") == 128);
    std.debug.assert(@sizeOf(JobInfoV1) == 72);
    std.debug.assert(@sizeOf(StoreInfoV1) == 120);
    std.debug.assert(@offsetOf(StoreInfoV1, "digest") == 72);
    std.debug.assert(@sizeOf(StatsV1) == 88);
}

// ---------------------------------------------------------------------------
// Counting allocator (local: the preparation path's limiter stays untouched)

pub const Counter = @import("../edit/compare/counter.zig").Counter;

// ---------------------------------------------------------------------------
// Source regions

const Region = struct { ptr: [*]u8, bytes: usize };

const Registry = struct {
    free_regions: std.ArrayList(Region) = .empty,
    /// Allocated to the host and not yet adopted by a store.
    pending: std.ArrayList(Region) = .empty,
    stores: std.ArrayList(*Store) = .empty,
    jobs: std.ArrayList(*Job) = .empty,
    next_store: u32 = 1,
    next_job: u32 = 1,
    /// The model's source digest by owner identity; a 562 MB SHA-256 is
    /// seconds in WASM.
    model_digest: ?struct { owner: u64, digest: [32]u8 } = null,
    model_census: ?struct { owner: u64, data: compare.engine.Census } = null,
    stores_opened: u64 = 0,
    jobs_run: u64 = 0,
    jobs_cancelled: u64 = 0,
    refused_capacity: u64 = 0,
};

var registry: Registry = .{};

fn regionBytes(len: usize) usize {
    return if (is_wasm) std.mem.alignForward(usize, len, mem.wasm_page_bytes) else len;
}

fn takeRegion(len: u32) ?Region {
    const need = regionBytes(len);
    // Best fit among released regions.
    var best: ?usize = null;
    for (registry.free_regions.items, 0..) |r, i| {
        if (r.bytes < need) continue;
        if (best == null or r.bytes < registry.free_regions.items[best.?].bytes) best = i;
    }
    if (best) |i| return registry.free_regions.swapRemove(i);
    if (!is_wasm) {
        const bytes = allocator.alloc(u8, len) catch return null;
        return .{ .ptr = bytes.ptr, .bytes = len };
    }
    const page_index = @wasmMemoryGrow(0, need / mem.wasm_page_bytes);
    if (page_index == -1) {
        last_request = len;
        return null;
    }
    return .{ .ptr = @ptrFromInt(@as(usize, @intCast(page_index)) * mem.wasm_page_bytes), .bytes = need };
}

fn returnRegion(region: Region) void {
    if (!is_wasm) {
        allocator.free(region.ptr[0..region.bytes]);
        return;
    }
    registry.free_regions.append(allocator, region) catch {
        // The pages stay mapped; losing their reuse is the only cost.
    };
}

fn takePending(ptr: [*]u8, len: u32) ?Region {
    for (registry.pending.items, 0..) |r, i| if (r.ptr == ptr and r.bytes >= len) return registry.pending.swapRemove(i);
    return null;
}

// ---------------------------------------------------------------------------
// Stores

const Store = struct {
    id: u32,
    region: Region,
    len: u32,
    counter: Counter,
    file: RecordStore = undefined,
    schema: Schema = undefined,
    order: ?[]u32 = null,
    pins: pin.Registry = .{},
    identity: u64,
    digest: [32]u8 = undefined,
    snapshot: ?*pin.Snapshot = null,
    jobs: u32 = 0,
    closed: bool = false,
    index_peak: u64 = 0,
    open_ns: u64 = 0,

    fn rowForId(context: *const anyopaque, id: u64) ?u32 {
        const self: *const Store = @ptrCast(@alignCast(context));
        var reader = read.Reader.init(.{ .store = &self.file, .schema = self.schema }, self.order);
        const row = reader.baseIndexOfExpressId(id);
        return if (row == read.unresolved_entity_index) null else row;
    }
    fn base(self: *Store) edit.Base {
        return .{ .store = &self.file, .schema = self.schema, .lookup = .{ .context = self, .rowForId = rowForId } };
    }
    fn host(self: *Store) pin.Host {
        return .{
            .registry = &self.pins,
            .overlay = null,
            .base = self.base(),
            .id_order = self.order,
            .allocator = self.counter.interface(),
            .headroom = std.math.maxInt(u64),
            .identity = self.identity,
        };
    }
    fn less(file: *const RecordStore, left: u32, right: u32) bool {
        return file.express_ids.at(left) < file.express_ids.at(right);
    }
    /// Release once closed and no job holds the store.
    fn maybeDestroy(self: *Store) void {
        if (!self.closed or self.jobs != 0) return;
        if (self.snapshot) |s| s.releaseLocked();
        self.pins.revoke();
        const a = self.counter.interface();
        if (self.order) |order| a.free(order);
        self.file.deinit();
        returnRegion(self.region);
        for (registry.stores.items, 0..) |s, i| if (s == self) {
            _ = registry.stores.swapRemove(i);
            break;
        };
        allocator.destroy(self);
    }
};

fn findStore(id: u32) ?*Store {
    if (id == 0) return null;
    for (registry.stores.items) |s| if (s.id == id and !s.closed) return s;
    return null;
}

fn failure(err: anyerror) i32 {
    if (err == error.OutOfMemory) {
        registry.refused_capacity += 1;
        if (last_request == 0) return fail(.out_of_memory, "compare: OutOfMemory", .{});
        return fail(.out_of_memory, "compare: OutOfMemory; requested bytes: {d}", .{last_request});
    }
    const status: types.Status = switch (err) {
        error.InvalidArgument, error.InvalidCursor, error.UnsupportedVersion, error.MissingEntropy, error.MissingAttribute => .invalid_argument,
        error.UnknownEntity => .range,
        error.CapacityExceeded, error.PinCapacity, error.ResourceLimit => .out_of_memory,
        error.UnknownEntityType, error.UnknownSchema, error.DuplicateId => .parse,
        else => .invalid_state,
    };
    if (err == error.CapacityExceeded or err == error.PinCapacity) registry.refused_capacity += 1;
    return fail(status, "compare: {s}", .{@errorName(err)});
}

pub export fn slopifc_wasm_edit_compare_abi_version() u32 {
    return compare_abi_version;
}

/// Reserve `len` source bytes for a compare store. The host streams the file
/// into the span, then opens it (`_store_open`) or returns it (`_source_free`).
pub export fn slopifc_wasm_edit_compare_source_alloc(len: u32, out_ptr: *align(1) u32) i32 {
    last_request = 0;
    if (mem.validateOutput(u32, out_ptr, "invalid compare source output")) |s| return s;
    out_ptr.* = 0;
    if (len == 0) return fail(.invalid_argument, "compare: InvalidArgument (empty source)", .{});
    registry.pending.ensureUnusedCapacity(allocator, 1) catch return failure(error.OutOfMemory);
    const region = takeRegion(len) orelse {
        last_request = len;
        return failure(error.OutOfMemory);
    };
    registry.pending.appendAssumeCapacity(region);
    out_ptr.* = mem.offsetOf(region.ptr);
    _ = wasmPages();
    return ok;
}

pub export fn slopifc_wasm_edit_compare_source_free(ptr: ?[*]u8, len: u32) i32 {
    const base = ptr orelse return fail(.invalid_argument, "compare: InvalidArgument (null source)", .{});
    const region = takePending(base, len) orelse return fail(.invalid_argument, "compare: InvalidArgument (unknown source)", .{});
    returnRegion(region);
    return ok;
}

/// Open `len` streamed bytes at `ptr` as a read-only compare store. The
/// region is adopted on success and released on failure. `nonce` is nonzero
/// host entropy for the store's owner identity (as for views).
/// `limit_bytes` caps the index the open requests (0 unbounded).
pub export fn slopifc_wasm_edit_compare_store_open(ptr: ?[*]u8, len: u32, nonce: u64, limit_bytes: u64, out: *align(1) StoreInfoV1) i32 {
    last_request = 0;
    if (mem.misaligned(u64, out)) return fail(.invalid_argument, "invalid compare store output", .{});
    const base = ptr orelse return fail(.invalid_argument, "compare: InvalidArgument (null source)", .{});
    const region = takePending(base, len) orelse return fail(.invalid_argument, "compare: InvalidArgument (unknown source)", .{});
    if (nonce == 0) {
        returnRegion(region);
        return failure(error.MissingEntropy);
    }
    const started = clockNs();
    const store = openStore(region, len, nonce, limit_bytes) catch |err| {
        returnRegion(region);
        return failure(err);
    };
    store.open_ns = clockNs() -| started;
    registry.stores_opened += 1;
    out.* = storeInfo(store);
    _ = wasmPages();
    return ok;
}

fn openStore(region: Region, len: u32, nonce: u64, limit: u64) !*Store {
    if (registry.next_store == std.math.maxInt(u32)) return error.ResourceLimit;
    try registry.stores.ensureUnusedCapacity(allocator, 1);
    const store = try allocator.create(Store);
    errdefer allocator.destroy(store);
    store.* = .{ .id = 0, .region = region, .len = len, .counter = .{ .child = allocator, .limit = limit }, .identity = identityFrom(nonce) };
    const source = region.ptr[0..len];
    const name = @import("../parser/record_store.zig").schemaNameFromSource(source) orelse return error.UnknownSchema;
    const schema = Schema.forName(name) orelse return error.UnknownSchema;
    const lookup = TypeLookup{
        .context = schemaContext(schema),
        .entityIndex = schemaEntityIndex,
        .entityCount = schema.entityCount(),
        .entityName = schemaEntityName,
    };
    const a = store.counter.interface();
    store.schema = schema;
    store.file = try RecordStore.initAdoptedWithLookup(a, source, lookup);
    errdefer store.file.deinit();
    const count = store.file.count();
    for (1..@max(1, count)) |row| {
        if (store.file.express_ids.at(row - 1) < store.file.express_ids.at(row)) continue;
        const order = try a.alloc(u32, count);
        for (order, 0..) |*entry, i| entry.* = @intCast(i);
        wasm_sort.sortUnstable(u32, order, &store.file, Store.less);
        for (1..count) |i| if (store.file.express_ids.at(order[i - 1]) == store.file.express_ids.at(order[i])) {
            a.free(order);
            return error.DuplicateId;
        };
        store.order = order;
        break;
    }
    errdefer if (store.order) |order| a.free(order);
    read.openingDigest(source, &store.digest);
    store.snapshot = try pin.acquireOpened(store.host());
    store.index_peak = store.counter.peak;
    store.id = registry.next_store;
    registry.next_store += 1;
    registry.stores.appendAssumeCapacity(store);
    return store;
}

fn storeInfo(store: *Store) StoreInfoV1 {
    var info: StoreInfoV1 = .{
        .id = store.id,
        .utf8_bom = @intFromBool(store.file.owned.len != store.file.source.len),
        .owner = store.identity,
        .live_rows = store.file.count(),
        .source_bytes = store.len,
        .region_bytes = store.region.bytes,
        .index_bytes = store.counter.live,
        .index_peak_bytes = store.index_peak,
        .open_ns = store.open_ns,
        .digest = store.digest,
    };
    const name = store.file.schema();
    @memcpy(info.schema[0..@min(name.len, info.schema.len)], name[0..@min(name.len, info.schema.len)]);
    return info;
}

pub export fn slopifc_wasm_edit_compare_store_info(id: u32, out: *align(1) StoreInfoV1) i32 {
    if (mem.misaligned(u64, out)) return fail(.invalid_argument, "invalid compare store output", .{});
    const store = findStore(id) orelse return fail(.invalid_handle, "compare: UnknownStore", .{});
    out.* = storeInfo(store);
    return ok;
}

/// Close a store. Jobs holding it refuse later reads; its memory returns
/// when the last such job is released. Idempotent for unknown IDs.
pub export fn slopifc_wasm_edit_compare_store_close(id: u32) i32 {
    const store = findStore(id) orelse return ok;
    store.closed = true;
    store.pins.revokeAdmission();
    store.maybeDestroy();
    return ok;
}

// ---------------------------------------------------------------------------
// Jobs

pub const Hold = union(enum) {
    none,
    view: struct { view: u32, snapshot: *pin.Snapshot },
    store: *Store,

    fn alive(self: Hold) bool {
        return switch (self) {
            .none => false,
            .view => |v| viewAlive(v.view, v.snapshot),
            .store => |s| !s.closed,
        };
    }
    pub fn snapshot(self: Hold) *pin.Snapshot {
        return switch (self) {
            .none => unreachable,
            .view => |v| v.snapshot,
            .store => |s| s.snapshot.?,
        };
    }
    pub fn release(self: Hold) void {
        switch (self) {
            .none => {},
            // A closed model already released the job's view with its views.
            .view => |v| if (viewAlive(v.view, v.snapshot)) {
                _ = host.slopifc_wasm_edit_view_release(types.model_handle, v.view);
            },
            .store => |s| {
                s.jobs -= 1;
                s.maybeDestroy();
            },
        }
    }
};

/// A job's own view handle still resolves to its snapshot. Handles are never
/// reused within an instance and close releases every view, so this is
/// false once the model closes, even if another model opens.
fn viewAlive(view: u32, snapshot: *pin.Snapshot) bool {
    var address: usize = 0;
    _ = host.slopifc_wasm_edit_compare_bridge_view(types.model_handle, view, &address);
    return address == @intFromPtr(snapshot);
}

const Job = struct {
    id: u32,
    counter: Counter,
    result: *compare.Result = undefined,
    holds: [2]Hold = .{ .none, .none },
    buffer: std.ArrayList(u8) = .empty,
    info: JobInfoV1 = .{},
    new_census_bytes: ?usize = null,
};

fn findJob(id: u32) ?*Job {
    if (id == 0) return null;
    for (registry.jobs.items) |j| if (j.id == id) return j;
    return null;
}

/// Linear memory in pages. Local: `memory.noteWasmPages` belongs to the
/// read path's high-water accounting.
fn wasmPages() u32 {
    return if (is_wasm) @intCast(@wasmMemorySize(0)) else 0;
}

fn clockNs() u64 {
    const ms = hostMilliseconds();
    if (!(ms > 0)) return 0;
    return @intFromFloat(ms * std.time.ns_per_ms);
}

fn hostClock() u64 {
    return clockNs();
}

fn spanBytes(span: types.Span) ?[]const u8 {
    if (span.len == 0) return "";
    if (span.ptr == 0) return null;
    const ptr: [*]const u8 = @ptrFromInt(mem.addressOf(span.ptr));
    if (!mem.validSlice(u8, ptr, span.len)) return null;
    return ptr[0..span.len];
}

fn modelDigest(handle: u32, owner: u64) ![32]u8 {
    if (registry.model_digest) |cached| {
        if (cached.owner == owner) return cached.digest;
    }
    var digest: [32]u8 align(8) = undefined;
    if (host.slopifc_wasm_source_digest(handle, &digest) != ok) return error.ClosedModel;
    registry.model_digest = .{ .owner = owner, .digest = digest };
    return digest;
}

fn releaseModelCensus() void {
    if (registry.model_census) |*cached| cached.data.deinit(allocator);
    registry.model_census = null;
}

pub fn modelClosed() callconv(.c) void {
    if (separate) @import("root").clash_exports.modelClosed();
    releaseModelCensus();
    registry.model_digest = null;
}

comptime {
    if (separate) @export(&modelClosed, .{ .name = "slopifc_compare_model_closed", .visibility = .hidden });
}

fn modelCensus(context: *anyopaque, borrow: *const pin.Borrow, table: *const compare.evidence.TypeTable, control: polling.Control, abort: ?compare.engine.AbortEndpoints) !*const compare.engine.Census {
    const job: *Job = @ptrCast(@alignCast(context));
    const owner = borrow.stamp().owner;
    if (registry.model_census) |*cached| {
        if (cached.owner == owner) return &cached.data;
        releaseModelCensus();
    }
    const charged = job.counter.interface();
    var census = try compare.engine.buildCensus(charged, borrow, table, control, abort);
    errdefer census.deinit(charged);
    try control.check(.walk, 0);
    job.new_census_bytes = census.bytes();
    registry.model_census = .{ .owner = owner, .data = census };
    return &registry.model_census.?.data;
}

fn discardColdCensus(context: *anyopaque) void {
    const job: *Job = @ptrCast(@alignCast(context));
    const bytes = job.new_census_bytes orelse return;
    job.new_census_bytes = null;
    job.counter.unreserve(bytes);
    releaseModelCensus();
}

/// Bind one endpoint: retain a model view as a job-owned handle, or take a
/// reference on a store.
/// Checked once per instance, at the first view bind: this object reads the
/// main module's snapshot structs through its own compilation of the same
/// sources, which is sound only while both layouts agree.
var layout_checked: bool = false;
fn checkLayout() !void {
    if (layout_checked) return;
    var main: u64 = 0;
    if (host.slopifc_wasm_edit_compare_layout(&main) != ok or main != layout.fingerprint) return error.LayoutMismatch;
    layout_checked = true;
}

pub fn bind(handle: u32, endpoint: EndpointV1) !Hold {
    switch (endpoint.kind) {
        endpoint_view => {
            if (handle != types.model_handle) return error.UnknownView;
            try checkLayout();
            var retained: u32 = 0;
            if (host.slopifc_wasm_edit_view_retain(handle, endpoint.id, &retained) != ok) return error.UnknownView;
            var address: usize = 0;
            _ = host.slopifc_wasm_edit_compare_bridge_view(handle, retained, &address);
            if (address == 0) {
                _ = host.slopifc_wasm_edit_view_release(handle, retained);
                return error.UnknownView;
            }
            return .{ .view = .{ .view = retained, .snapshot = @ptrFromInt(address) } };
        },
        endpoint_store => {
            const store = findStore(endpoint.id) orelse return error.UnknownStore;
            store.jobs += 1;
            return .{ .store = store };
        },
        else => return error.InvalidArgument,
    }
}

const Timing = struct { pages_before: u32 = 0, digest_ns: u64 = 0, started: u64 = 0 };

/// Borrow both endpoints for the run and compare them.
fn execute(job: *Job, handle: u32, decoded: compare.Request, poll_host: bool, names: [2][]const u8, timing: *Timing) !*compare.Result {
    var borrows: [2]pin.Borrow = undefined;
    var begun: usize = 0;
    defer for (borrows[0..begun]) |*b| b.end();
    for (job.holds, 0..) |h, i| {
        borrows[i] = try pin.Borrow.begin(h.snapshot());
        begun += 1;
    }
    var endpoints: [2]compare.Endpoint = undefined;
    for (0..2) |i| {
        const digest: [32]u8 = switch (job.holds[i]) {
            .view => |v| blk: {
                const started = clockNs();
                const d = try modelDigest(handle, v.snapshot.stamp.owner);
                timing.digest_ns += clockNs() -| started;
                break :blk d;
            },
            .store => |s| s.digest,
            .none => unreachable,
        };
        endpoints[i] = .{
            .borrow = &borrows[i],
            .name = names[i],
            .source_digest = digest,
            .census = switch (job.holds[i]) {
                .view => .{ .context = job, .get = modelCensus, .discard_cold = discardColdCensus },
                .store => null,
                .none => unreachable,
            },
        };
    }
    var request = decoded;
    request.clock = hostClock;
    if (poll_host) {
        host_poll_checks = 0;
        request.control.poll = .{ .context = &poll_context, .requested = hostPollThrottled };
    }
    timing.pages_before = wasmPages();
    timing.started = clockNs();
    // A newly retained census stays charged through the cold job. Later jobs
    // already account for its memory through the owner's committed pages.
    defer if (job.new_census_bytes) |bytes| job.counter.unreserve(bytes);
    errdefer discardColdCensus(job);
    const result = try compare.compare(job.counter.interface(), endpoints[0], endpoints[1], request);
    // A last poll: a cancel or dispose that landed after the engine's final
    // checkpoint refuses the run instead of reporting it.
    if (poll_host and hostCancelled(&poll_context)) {
        result.destroy();
        return error.Cancelled;
    }
    return result;
}

/// Run one comparison to completion and keep its result as a job. `handle`
/// is the instance's model handle (0 when both endpoints are stores).
pub export fn slopifc_wasm_edit_compare_run(handle: u32, request: *align(1) const RequestV1, out_job: *align(1) u32) i32 {
    last_request = 0;
    if (mem.validateOutput(u32, out_job, "invalid compare job output")) |s| return s;
    out_job.* = 0;
    if (!mem.validSlice(RequestV1, request, 1)) return fail(.invalid_argument, "invalid compare request", .{});
    const input = request.*;
    const decoded = wire.request(input.prefix, @sizeOf(RequestV1), flag_tolerance | flag_fast_path_off | flag_host_poll | wire.flag_head) catch |err| return failure(err);
    const names: [2][]const u8 = .{ spanBytes(input.from.name) orelse return failure(error.InvalidArgument), spanBytes(input.to.name) orelse return failure(error.InvalidArgument) };
    if (registry.next_job == std.math.maxInt(u32)) return failure(error.ResourceLimit);
    registry.jobs.ensureUnusedCapacity(allocator, 1) catch return failure(error.OutOfMemory);

    const job = allocator.create(Job) catch return failure(error.OutOfMemory);
    job.* = .{ .id = 0, .counter = .{ .child = allocator, .limit = input.prefix.scratch_limit_bytes } };
    var bound: usize = 0;
    const fail_job = struct {
        fn f(j: *Job, n: usize) void {
            for (j.holds[0..n]) |h| h.release();
            allocator.destroy(j);
        }
    }.f;
    for ([_]EndpointV1{ input.from, input.to }, 0..) |endpoint, i| {
        job.holds[i] = bind(handle, endpoint) catch |err| {
            fail_job(job, bound);
            return failure(err);
        };
        bound += 1;
    }
    // Borrows end inside `execute`, before a failure releases the holds.
    var timing: Timing = .{};
    job.result = execute(job, handle, decoded, input.prefix.flags & flag_host_poll != 0, names, &timing) catch |err| {
        if (err == error.Cancelled) registry.jobs_cancelled += 1;
        const refused = job.counter.refused;
        fail_job(job, bound);
        return failure(if (refused and err == error.OutOfMemory) error.CapacityExceeded else err);
    };
    const pages_before = timing.pages_before;
    const digest_ns = timing.digest_ns;
    const started = timing.started;
    const run_ns = clockNs() -| started;
    job.id = registry.next_job;
    registry.next_job += 1;
    registry.jobs_run += 1;
    const r = job.result;
    job.info = .{
        .job = job.id,
        .status = @backingInt(r.status),
        .entries = if (r.status == .head) result_mod.unknown_count else r.entryCount(),
        .products = if (r.status == .head) result_mod.unknown_count else r.products.items.len,
        .peak_bytes = job.counter.peak,
        .retained_bytes = job.counter.live,
        .run_ns = run_ns,
        .digest_ns = digest_ns,
        .pages_before = pages_before,
        .pages_after = wasmPages(),
    };
    registry.jobs.appendAssumeCapacity(job);
    out_job.* = job.id;
    return ok;
}

pub export fn slopifc_wasm_edit_compare_job_info(id: u32, out: *align(1) JobInfoV1) i32 {
    if (mem.misaligned(u64, out)) return fail(.invalid_argument, "invalid compare job output", .{});
    const job = findJob(id) orelse return fail(.invalid_handle, "compare: UnknownJob", .{});
    var info = job.info;
    info.retained_bytes = job.counter.live;
    out.* = info;
    return ok;
}

fn liveJob(id: u32) !*Job {
    const job = findJob(id) orelse return error.UnknownJob;
    for (job.holds) |h| if (!h.alive()) return error.ClosedModel;
    return job;
}

fn emit(job: *Job, out: *align(1) types.Span, comptime write: anytype, args: anytype) i32 {
    var w: std.Io.Writer.Allocating = .fromArrayList(job.counter.interface(), &job.buffer);
    w.writer.end = 0;
    @call(.auto, write, .{&w.writer} ++ args) catch |err| {
        job.buffer = w.toArrayList();
        return failure(if (err == error.WriteFailed) error.OutOfMemory else err);
    };
    job.buffer = w.toArrayList();
    out.* = types.Span.of(job.buffer.items);
    return ok;
}

/// The v1 summary JSON (`Result.writeSummary`); `content_only` nonzero omits
/// endpoint identity and execution.
pub export fn slopifc_wasm_edit_compare_summary(id: u32, content_only: u32, out: *align(1) types.Span) i32 {
    last_request = 0;
    if (mem.validateOutput(types.Span, out, "invalid compare summary output")) |s| return s;
    out.* = .{};
    const job = liveJob(id) catch |err| return failure(err);
    const Write = struct {
        fn f(w: *std.Io.Writer, r: *const compare.Result, content: bool) !void {
            try r.writeSummary(w, content);
        }
    };
    return emit(job, out, Write.f, .{ job.result, content_only != 0 });
}

/// One v1 page (`Result.page`). `cursor` is the previous page's `next`
/// (`wire.cursor_hex_digits`, 128 hex digits), or empty to start.
pub export fn slopifc_wasm_edit_compare_page(id: u32, request: *align(1) const PageRequestV1, cursor_ptr: ?[*]const u8, cursor_len: u32, out: *align(1) types.Span) i32 {
    last_request = 0;
    if (mem.validateOutput(types.Span, out, "invalid compare page output")) |s| return s;
    out.* = .{};
    if (!mem.validSlice(PageRequestV1, request, 1)) return fail(.invalid_argument, "invalid compare page request", .{});
    const decoded = wire.page(request.*) catch |err| return failure(err);
    const cursor: ?[]const u8 = if (cursor_len == 0) null else blk: {
        const ptr = cursor_ptr orelse return failure(error.InvalidCursor);
        if (!mem.validSlice(u8, ptr, cursor_len)) return failure(error.InvalidCursor);
        break :blk ptr[0..cursor_len];
    };
    const job = liveJob(id) catch |err| return failure(err);
    const Write = struct {
        fn f(w: *std.Io.Writer, r: *const compare.Result, k: compare.Result.PageKind, fl: compare.Result.Filter, rows: u32, c: ?[]const u8) !void {
            try r.page(w, k, fl, rows, c);
        }
    };
    return emit(job, out, Write.f, .{ job.result, decoded.kind, decoded.filter, decoded.rows, cursor });
}

/// Up to `len` (≤ 64 KiB) raw STEP bytes of attribute `attribute` of row `id`
/// on side `side` (0 from, 1 to), from byte `offset`; `out_total` receives
/// the attribute's full length.
pub export fn slopifc_wasm_edit_compare_value(id: u32, side: u32, row_id: u64, attribute: u32, offset: u64, len: u32, out: *align(1) types.Span) i32 {
    last_request = 0;
    if (mem.validateOutput(types.Span, out, "invalid compare value output")) |s| return s;
    out.* = .{};
    if (side > 1 or attribute > std.math.maxInt(u16) or len > compare.types.max_chunk_bytes) return failure(error.InvalidArgument);
    const job = liveJob(id) catch |err| return failure(err);
    job.buffer.resize(job.counter.interface(), len) catch return failure(error.OutOfMemory);
    var borrow = pin.Borrow.begin(job.holds[side].snapshot()) catch |err| return failure(err);
    defer borrow.end();
    const n = result_mod.valueChunk(&borrow, row_id, @intCast(attribute), offset, job.buffer.items[0..len]) catch |err| return failure(err);
    out.* = types.Span.of(job.buffer.items[0..n]);
    return ok;
}

/// Release a job, its result and both leases. Idempotent for unknown IDs.
pub export fn slopifc_wasm_edit_compare_release(id: u32) i32 {
    for (registry.jobs.items, 0..) |job, i| if (job.id == id) {
        _ = registry.jobs.swapRemove(i);
        destroyJob(job);
        return ok;
    };
    return ok;
}

fn destroyJob(job: *Job) void {
    job.buffer.deinit(job.counter.interface());
    job.result.destroy();
    for (job.holds) |h| h.release();
    allocator.destroy(job);
}

/// Release every job and close every store (session dispose and tests).
/// It also drops the list of released source regions, so on wasm32 those
/// pages are not reused afterwards; the SDK calls it only when the session's
/// owner closes.
pub export fn slopifc_wasm_edit_compare_reset() i32 {
    while (registry.jobs.pop()) |job| destroyJob(job);
    while (registry.stores.items.len != 0) {
        const store = registry.stores.items[registry.stores.items.len - 1];
        store.closed = true;
        store.maybeDestroy();
    }
    for (registry.pending.items) |r| returnRegion(r);
    // Drop the lists themselves: the host test heap is reset between models.
    registry.pending.deinit(allocator);
    registry.stores.deinit(allocator);
    registry.jobs.deinit(allocator);
    registry.free_regions.deinit(allocator);
    registry.pending = .empty;
    registry.stores = .empty;
    registry.jobs = .empty;
    registry.free_regions = .empty;
    modelClosed();
    return ok;
}

pub export fn slopifc_wasm_edit_compare_stats(out: *align(1) StatsV1) i32 {
    if (mem.misaligned(u64, out)) return fail(.invalid_argument, "invalid compare stats output", .{});
    var stats: StatsV1 = .{
        .stores = @intCast(registry.stores.items.len),
        .jobs = @intCast(registry.jobs.items.len),
        .pages = wasmPages(),
        .stores_opened = registry.stores_opened,
        .jobs_run = registry.jobs_run,
        .jobs_cancelled = registry.jobs_cancelled,
        .refused_capacity = registry.refused_capacity,
    };
    for (registry.stores.items) |s| {
        stats.region_bytes += s.region.bytes;
        stats.index_bytes += s.counter.live;
    }
    if (registry.model_census) |*cached| stats.index_bytes += cached.data.bytes();
    for (registry.pending.items) |r| stats.region_bytes += r.bytes;
    for (registry.free_regions.items) |r| stats.free_region_bytes += r.bytes;
    for (registry.jobs.items) |j| stats.job_bytes += j.counter.live;
    out.* = stats;
    return ok;
}
