//! Conversion, analytic queries and georeferencing on a pinned live revision
//! (M4-C). Native owners and the WASM worker run this same core.
//!
//! Each output reads the pinned committed revision in place and produces the
//! bytes that the immutable path produces for a save/reopen of that revision:
//!
//! - IFC and JSON conversion, and analytic queries, use a lossless full
//!   projection (`IfcFile.loadFullFromLiveRows`). It parses every live record
//!   in saved order with the eager parser's own record code, from the
//!   effective header and record bytes, without a `RecordStore`, cursor hook
//!   or source copy. The unedited worker builds the same full projection for
//!   these outputs.
//! - Georeferencing uses the type-seeded dependency projection of the
//!   unedited worker (`IfcFile.loadDependencyProjectionFrom`), seeded from
//!   live rows in saved order and resolved through the owner lookup.
//! - Geometry formats (GLB, OBJ, DXF, AP242 STEP) use the M4-B compact live
//!   projection (`scoped_geometry.projectFull`) with its live topology bound
//!   for the whole export, including the exporters' worker threads. This
//!   path needs the native-only topology hook; on WASM it reports
//!   `error.UnsupportedOperation` until the M4-B worker geometry route lands.
//!
//! The serializers, analytic queries and georeferencing reader are the
//! existing ones; nothing is forked. Results are copied to caller storage
//! and stay valid after the pin is released. Owner close stops every output
//! with `error.ClosedModel`: it is checked with cancellation between rows,
//! on every output flush, around analytic and georeferencing writes, and on
//! each live topology lookup during geometry export.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const pin = cold_host.pin;
const parser_file = cold_host.parser_ifc_file;
const IfcFile = parser_file.IfcFile;
const conversion = cold_host.conversion;
const geom_scope = cold_host.geom_scope;
const georeferencing = cold_host.georeferencing;
const analytic = cold_host.analytic_queries;

pub const Format = conversion.Format;

/// Caller cancellation, polled between rows and on every output flush.
/// Owner close is checked at the same points and returns `error.ClosedModel`.
pub const Cancellation = struct {
    context: *const anyopaque,
    is_cancelled: *const fn (*const anyopaque) bool,

    fn requested(self: ?Cancellation) bool {
        const token = self orelse return false;
        return token.is_cancelled(token.context);
    }
};

pub const Options = struct {
    /// `source_name` for conversion metadata. Borrowed for the call.
    source_name: []const u8 = "model.ifc",
    cancellation: ?Cancellation = null,
};

/// Rows between cancellation polls while projecting.
const poll_rows = 1024;

/// Owner close first, then caller cancellation.
fn poll(borrow: *const pin.Borrow, cancellation: ?Cancellation) error{ ClosedModel, Cancelled }!void {
    try borrow.check();
    if (Cancellation.requested(cancellation)) return error.Cancelled;
}

/// The saved file's encoding, shared with live validation (M4-D).
pub const EncodingScan = cold_host.live_validation.EncodingScan;

/// Largest live ID: the base maximum or the last appended reservation.
fn maxLiveId(borrow: *const pin.Borrow) u64 {
    var max = borrow.snapshot.reader.file.maxExpressId();
    if (borrow.snapshot.overlay()) |o| for (o.id_ranges.items) |range| {
        max = @max(max, range.last);
    };
    return max;
}

/// The effective header through its ENDSEC, BOM stripped. Caller frees.
fn headerBytes(allocator: std.mem.Allocator, borrow: *const pin.Borrow) ![]u8 {
    const header = try borrow.header();
    const joined = try allocator.alloc(u8, header.len());
    var at: usize = 0;
    for (header.spans) |span| {
        @memcpy(joined[at..][0..span.len], span);
        at += span.len;
    }
    if (borrow.encoding().utf8_bom) {
        std.mem.copyForwards(u8, joined, joined[3..]);
        return allocator.realloc(joined, joined.len - 3) catch joined[0 .. joined.len - 3];
    }
    return joined;
}

const LiveRecords = struct {
    borrow: *const pin.Borrow,
    rows: pin.Rows,
    scan: *EncodingScan,
    cancellation: ?Cancellation,
    seen: u64 = 0,

    pub fn next(self: *LiveRecords) !?[]const u8 {
        const row = try self.rows.next() orelse return null;
        self.seen += 1;
        if (self.seen % poll_rows == 0) try poll(self.borrow, self.cancellation);
        const record = self.borrow.record(row);
        try self.scan.visit(record);
        return record;
    }
};

/// Lossless full projection of the pinned revision. The file borrows the
/// pinned record bytes: deinit it before ending `borrow`.
pub fn projectLossless(allocator: std.mem.Allocator, borrow: *const pin.Borrow, options: Options) !IfcFile {
    try poll(borrow, options.cancellation);
    var file = IfcFile.init(allocator, options.source_name);
    errdefer file.deinit();
    const header = try headerBytes(allocator, borrow);
    defer allocator.free(header);
    const schema = borrow.schema();
    const reader = &borrow.snapshot.reader;
    const counts = try allocator.alloc(u64, reader.type_instance_counts.len);
    defer allocator.free(counts);
    reader.fillTypeCounts(counts);
    var scan = try EncodingScan.init(borrow);
    var rows: LiveRecords = .{ .borrow = borrow, .rows = borrow.rows(), .scan = &scan, .cancellation = options.cancellation };
    try file.loadFullFromLiveRows(header, &rows, .{
        .rows = borrow.count(),
        .max_id = maxLiveId(borrow),
        .points = @intCast(counts[schema.entityIndex("IFCCARTESIANPOINT").?]),
        .face_outer_bounds = @intCast(counts[schema.entityIndex("IFCFACEOUTERBOUND").?]),
        .polyloops = @intCast(counts[schema.entityIndex("IFCPOLYLOOP").?]),
        .faces = @intCast(counts[schema.entityIndex("IFCFACE").?]),
    });
    file.encoding = scan.encoding();
    try poll(borrow, options.cancellation);
    return file;
}

/// Wraps an output so owner close or a cancellation request fails the next
/// flush.
const CancellableWriter = struct {
    inner: *std.Io.Writer,
    borrow: *const pin.Borrow,
    cancellation: ?Cancellation,
    closed: bool = false,
    cancelled: bool = false,
    writer: std.Io.Writer,

    fn init(self: *CancellableWriter, inner: *std.Io.Writer, borrow: *const pin.Borrow, cancellation: ?Cancellation, buffer: []u8) void {
        self.* = .{ .inner = inner, .borrow = borrow, .cancellation = cancellation, .writer = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = buffer } };
    }

    fn check(self: *CancellableWriter) std.Io.Writer.Error!void {
        self.borrow.check() catch {
            self.closed = true;
            return error.WriteFailed;
        };
        if (Cancellation.requested(self.cancellation)) {
            self.cancelled = true;
            return error.WriteFailed;
        }
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *CancellableWriter = @alignCast(@fieldParentPtr("writer", w));
        try self.check();
        try self.inner.writeAll(w.buffer[0..w.end]);
        w.end = 0;
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.inner.writeAll(bytes);
            consumed += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            try self.inner.writeAll(pattern);
            consumed += pattern.len;
        }
        return consumed;
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *CancellableWriter = @alignCast(@fieldParentPtr("writer", w));
        _ = try drain(w, &.{""}, 0);
        try self.inner.flush();
    }
};

/// Whether a geometry format can be converted on this build's live path.
pub const geometry_supported = parser_file.live_hook;

/// Convert the pinned revision with the existing format dispatch. Outputs
/// receive exactly the bytes a save/reopen conversion with the same options
/// writes. A sink failure returns `error.WriteFailed`; a cancellation
/// request returns `error.Cancelled`, and owner close `error.ClosedModel`.
/// Each leaves partial output in the sink, as the immutable path does. The
/// outputs are flushed on success.
pub fn convert(
    allocator: std.mem.Allocator,
    borrow: *const pin.Borrow,
    format: Format,
    outputs: conversion.Outputs,
    geom_options: geom_scope.ConvertGeomOptions,
    options: Options,
) !conversion.Result {
    if (geom_options.express_ids != null and !format.isGeometry()) return error.InvalidOptions;
    try poll(borrow, options.cancellation);
    var main_buffer: [4096]u8 = undefined;
    var main: CancellableWriter = undefined;
    main.init(outputs.main, borrow, options.cancellation, &main_buffer);
    var sidecar_buffer: [1024]u8 = undefined;
    var sidecar: CancellableWriter = undefined;
    if (outputs.sidecar) |writer| sidecar.init(writer, borrow, options.cancellation, &sidecar_buffer);
    const has_sidecar = outputs.sidecar != null;
    const wrapped: conversion.Outputs = .{
        .main = &main.writer,
        .sidecar = if (outputs.sidecar != null) &sidecar.writer else null,
        .sidecar_name = outputs.sidecar_name,
    };
    const result = (if (format.isGeometry())
        convertGeometry(allocator, borrow, format, wrapped, geom_options, options)
    else
        convertLossless(allocator, borrow, format, wrapped, geom_options, options)) catch |err| {
        if (err == error.WriteFailed) {
            if (main.closed or (has_sidecar and sidecar.closed)) return error.ClosedModel;
            if (main.cancelled or (has_sidecar and sidecar.cancelled)) return error.Cancelled;
        }
        return err;
    };
    main.writer.flush() catch |err| return stopped(&main) orelse err;
    if (has_sidecar) sidecar.writer.flush() catch |err| return stopped(&sidecar) orelse err;
    // Output that finishes after close began still reports the close.
    try borrow.check();
    return result;
}

fn stopped(writer: *const CancellableWriter) ?error{ ClosedModel, Cancelled } {
    if (writer.closed) return error.ClosedModel;
    if (writer.cancelled) return error.Cancelled;
    return null;
}

/// Export skip summaries borrow type names from the projection, which the
/// live path frees before returning. Point them at the schema's static names
/// (the projection's names are schema names). Unknown names become empty.
pub fn detachSkipNames(result: *conversion.Result, schema: cold_host.schema_metadata.Schema) void {
    if (result.stats) |*owned| {
        for (owned.skips.types[0..owned.skips.types_len]) |*entry| {
            entry.name = if (schema.entityIndex(entry.name)) |index| schema.entityName(index) else "";
        }
    }
}

fn convertLossless(allocator: std.mem.Allocator, borrow: *const pin.Borrow, format: Format, outputs: conversion.Outputs, geom_options: geom_scope.ConvertGeomOptions, options: Options) !conversion.Result {
    var file = try projectLossless(allocator, borrow, options);
    defer file.deinit();
    var result = try conversion.write(&file, format, outputs, geom_options);
    detachSkipNames(&result, borrow.schema());
    return result;
}

fn convertGeometry(allocator: std.mem.Allocator, borrow: *const pin.Borrow, format: Format, outputs: conversion.Outputs, geom_options: geom_scope.ConvertGeomOptions, options: Options) !conversion.Result {
    if (comptime !geometry_supported) return error.UnsupportedOperation;
    const scoped = cold_host.scoped_geometry;
    try poll(borrow, options.cancellation);
    var topology: scoped.Topology = undefined;
    topology.init(allocator, borrow);
    defer topology.deinit();
    var file = IfcFile.init(allocator, options.source_name);
    defer file.deinit();
    // Hook mode: topology resolves through the binding below, so no window.
    var window: ?scoped.Window = null;
    defer if (window) |*w| w.deinit();
    file.damage = try scoped.damageOf(allocator, borrow);
    try file.usable(if (geom_options.diagnostics) |report| report.mode == .best_effort else false);
    try scoped.projectFull(allocator, &file, borrow, .hook, &window);
    if (file.damage) |damage| try damage.settle(&file);
    // The compact projection classifies the base; the saved bytes decide.
    var scan = try EncodingScan.init(borrow);
    var rows = borrow.rows();
    while (!scan.utf8 and !scan.high) {
        const row = try rows.next() orelse break;
        try scan.visit(borrow.record(row));
    }
    file.encoding = scan.encoding();
    try poll(borrow, options.cancellation);
    const previous = parser_file.bindLive(&file, &topology.live);
    defer parser_file.restoreLive(previous);
    // After close, topology lookups miss, so the export ends early; its
    // result is discarded.
    var result = conversion.write(&file, format, outputs, geom_options) catch |err| {
        if (topology.closed.load(.acquire)) return error.ClosedModel;
        return err;
    };
    if (topology.closed.load(.acquire)) return error.ClosedModel;
    if (topology.allocation_failed) return error.OutOfMemory;
    detachSkipNames(&result, borrow.schema());
    return result;
}

/// Analytic query JSON for the pinned revision, in request order with the
/// immutable query's deduplication, missing IDs and statuses. An empty
/// selection completes without reading the revision. Owner close and
/// cancellation are also checked after the query and after the write.
pub fn writeAnalyticJson(allocator: std.mem.Allocator, writer: *std.Io.Writer, borrow: *const pin.Borrow, ids: []const u64, kinds: u32, options: Options) !void {
    if (kinds & ~analytic.types.all_kinds != 0) return error.InvalidOptions;
    try poll(borrow, options.cancellation);
    if (ids.len == 0) {
        // An empty selection never touches the file.
        const batch: analytic.Batch = .{ .arena = .init(allocator), .products = &.{} };
        return batch.writeJson(writer);
    }
    var file = try projectLossless(allocator, borrow, options);
    defer file.deinit();
    var context = try analytic.Context.initFile(allocator, &file);
    defer context.deinit();
    var batch = try context.query(allocator, ids, .{ .kinds = kinds });
    defer batch.deinit();
    try poll(borrow, options.cancellation);
    try batch.writeJson(writer);
    try poll(borrow, options.cancellation);
}

pub fn analyticJson(allocator: std.mem.Allocator, borrow: *const pin.Borrow, ids: []const u64, kinds: u32, options: Options) ![:0]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    writeAnalyticJson(allocator, &output.writer, borrow, ids, kinds, options) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
    return output.toOwnedSliceSentinel(0);
}

/// The unedited worker's georeferencing seeds.
pub const georeferencing_seeds = [_][]const u8{
    "IFCPROJECT",             "IFCGEOMETRICREPRESENTATIONCONTEXT", "IFCGEOMETRICREPRESENTATIONSUBCONTEXT",
    "IFCMAPCONVERSION",       "IFCMAPCONVERSIONSCALED",            "IFCRIGIDOPERATION",
    "IFCCOORDINATEOPERATION",
};

const legacy_seeds = georeferencing_seeds ++ .{ "IFCRELDEFINESBYPROPERTIES", "IFCSITE" };

pub fn georeferencingSeeds(schema: []const u8) []const []const u8 {
    return if (georeferencing.isLegacy(schema)) &legacy_seeds else &georeferencing_seeds;
}

/// Live rows for `loadDependencyProjectionFrom`, indexed by saved position:
/// position `i` is the `i`-th row of `borrow.rows()`. The projection writes
/// its subset in position order, so it lists records as the saved file
/// does. Owner slots follow fill order instead, which differs when a
/// transaction fills reserved IDs out of ID order.
const DependencyRows = struct {
    borrow: *const pin.Borrow,
    /// Saved position to owner slot.
    slots: []u32,
    /// Owner slot to saved position; `absent` for tombstones and inactive
    /// reservations.
    positions: []u32,

    const absent = std.math.maxInt(u32);

    /// One saved-order scan. Close and cancellation are polled every
    /// `poll_rows` rows.
    fn init(allocator: std.mem.Allocator, borrow: *const pin.Borrow, cancellation: ?Cancellation) !DependencyRows {
        const slots = try allocator.alloc(u32, borrow.count());
        errdefer allocator.free(slots);
        const positions = try allocator.alloc(u32, borrow.slotBound());
        errdefer allocator.free(positions);
        @memset(positions, absent);
        var rows = borrow.rows();
        var position: u32 = 0;
        while (try rows.next()) |row| {
            slots[position] = row.slot;
            positions[row.slot] = position;
            position += 1;
            if (position % poll_rows == 0) try poll(borrow, cancellation);
        }
        std.debug.assert(position == slots.len);
        return .{ .borrow = borrow, .slots = slots, .positions = positions };
    }
    fn deinit(self: *DependencyRows, allocator: std.mem.Allocator) void {
        allocator.free(self.slots);
        allocator.free(self.positions);
        self.* = undefined;
    }

    pub fn count(self: *const DependencyRows) usize {
        return self.slots.len;
    }
    pub fn typeAt(self: *const DependencyRows, position: usize) ?[]const u8 {
        const row = self.borrow.rowAt(self.slots[position]) orelse return null;
        return self.borrow.schema().entityName(row.type_id);
    }
    pub fn recordAt(self: *const DependencyRows, position: u32) ?[]const u8 {
        const row = self.borrow.rowAt(self.slots[position]) orelse return null;
        return self.borrow.record(row);
    }
    pub fn find(self: *const DependencyRows, id: u64) ?u32 {
        const row = self.borrow.byId(id) orelse return null;
        const position = self.positions[row.slot];
        return if (position == absent) null else position;
    }
};

/// Georeferencing JSON for the pinned revision: the same seeds, unit,
/// matrix and diagnostic rules as the immutable reader. No geometry is read.
pub fn writeGeoreferencingJson(allocator: std.mem.Allocator, writer: *std.Io.Writer, borrow: *const pin.Borrow, options: Options) !void {
    var subset = try projectGeoreferencing(allocator, borrow, options);
    defer subset.deinit();
    try poll(borrow, options.cancellation);
    try georeferencing.writeFileJson(allocator, writer, &subset);
    try poll(borrow, options.cancellation);
}

/// The type-seeded dependency projection georeferencing reads, owned by the
/// caller and independent of the pin.
pub fn projectGeoreferencing(allocator: std.mem.Allocator, borrow: *const pin.Borrow, options: Options) !IfcFile {
    try poll(borrow, options.cancellation);
    var rows = try DependencyRows.init(allocator, borrow, options.cancellation);
    defer rows.deinit(allocator);
    var subset = IfcFile.init(allocator, options.source_name);
    errdefer subset.deinit();
    try subset.loadDependencyProjectionFrom(&rows, borrow.schemaName(), georeferencingSeeds(borrow.schemaName()), true);
    return subset;
}

pub fn georeferencingJson(allocator: std.mem.Allocator, borrow: *const pin.Borrow, options: Options) ![:0]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    writeGeoreferencingJson(allocator, &output.writer, borrow, options) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
    return output.toOwnedSliceSentinel(0);
}
