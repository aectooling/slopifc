//! Model ownership, projection cache, indexing and validation.
//! Moved from src/slopifc/wasm_abi.zig.

const std = @import("std");
const edit = @import("../edit/overlay.zig");
pub const EditOverlay = edit.EditOverlay;
const LazyFile = @import("../parser/lazy_file.zig").LazyFile;
const record_store = @import("../parser/record_store.zig");
const parser = @import("../parser/parser.zig");
const schema_metadata = @import("../schema/metadata.zig");
const Schema = schema_metadata.Schema;
const semantic = @import("../semantic/relation_index.zig");
const SemanticRelationIndex = semantic.SemanticRelationIndex;
const geometry_report = @import("../geometry_report.zig");
const curve_quality = @import("../geom/curve_quality.zig");
const batches = @import("../geometry_batches.zig");
const ColumnDescriptor = @import("types.zig").ColumnDescriptor;
const ColumnStorage = @import("column_storage.zig").ColumnStorage;
const MetadataDescriptor = @import("types.zig").MetadataDescriptor;
const RenderDescriptor = @import("types.zig").RenderDescriptor;
const SemanticIndexDescriptor = @import("types.zig").SemanticIndexDescriptor;
const Span = @import("types.zig").Span;
const State = @import("types.zig").State;
const abi_allocator = @import("memory.zig").abi_allocator;
const fail = @import("memory.zig").fail;
const model_handle = @import("types.zig").model_handle;
const outOfRange = @import("memory.zig").outOfRange;
const unresolved_entity_index = @import("types.zig").unresolved_entity_index;

// The native preparation, shared with batches and live geometry so the module
// compiles one preparation body; prepare_exports converts its descriptor.
pub const render_impl = @import("../native_geometry.zig").implementation;

pub const RenderStorage = render_impl.RenderStorage;

// Keep error formatting out of exported hot functions: inlining it changes
// LLVM's decisions for otherwise unchanged loops and semantic readers.
noinline fn overlayReadUnavailable() i32 {
    @branchHint(.cold);
    return fail(.invalid_state, "operation requires the immutable base; an edit overlay exists", .{});
}
noinline fn overlayBlocksBaseRead(overlay: *const EditOverlay) bool {
    return !overlay.baseReadable();
}

/// In a schema-neutral session every type is model-local. No generated
/// attribute positions or subtype relationships apply to those IDs.
const ReadSchema = struct {
    bound: ?Schema,

    pub fn entityCount(self: ReadSchema) u16 {
        return if (self.bound) |schema| schema.entityCount() else 0;
    }
    pub fn entityIndex(self: ReadSchema, name: []const u8) ?u16 {
        return (self.bound orelse return null).entityIndex(name);
    }
    pub fn entityName(self: ReadSchema, id: u16) []const u8 {
        return self.bound.?.entityName(id);
    }
    pub fn isA(self: ReadSchema, id: u16, query: u16) bool {
        return (self.bound orelse return id == query).isA(id, query);
    }
    pub fn attrIndex(self: ReadSchema, id: u16, name: []const u8) ?u16 {
        return (self.bound orelse return null).attrIndex(id, name);
    }
    pub fn attrKind(self: ReadSchema, id: u16, name: []const u8) schema_metadata.AttributeKind {
        return self.bound.?.attrKind(id, name);
    }
    pub fn hasGlobalId(self: ReadSchema, id: u16) bool {
        return (self.bound orelse return false).hasGlobalId(id);
    }
};

pub const Model = struct {
    // Immutable source; one cached projection, freed on close or mode switch.
    // Compact geometry and lossless serialization must preserve their distinct
    // row sets (including counts written into geometry export headers).
    projection_file: ?*parser.IfcFile = null,
    projection_full: bool = false,
    projection_allocator: @import("../limited_allocator.zig").LimitedAllocator = .init(abi_allocator, std.math.maxInt(usize)),
    batch_iterator: ?*batches.Iterator = null,
    batch_cancel: std.atomic.Value(u32) = .init(0),

    file: LazyFile,
    schema: ReadSchema,
    state: State = .open,
    source_byte_length: u32,
    /// A pristine clear advances storage without allocating an overlay.
    base_storage_generation: u32 = 0,
    /// Ascending-by-Express-ID permutation of entity indices, or null when the
    /// file already lists entities in ascending order (the common case).
    id_order: ?[]u32 = null,
    /// Sized during open to decode the model's longest STEP string without
    /// allocating after sealing.
    text_buf: []u8 = &.{},

    /// Generated schema IDs, stable even when an abstract type has no exact
    /// instance in this file. The lazy parser's compact IDs remain private.
    entity_type_ids: []u16 = &.{},
    /// Exact instance counts indexed by generated schema ID.
    type_instance_counts: []u32 = &.{},
    projection_types: std.ArrayListUnmanaged(u16) = .empty,
    projection_attributes: std.ArrayListUnmanaged([]u8) = .empty,

    entity_indices: []u32 = &.{},
    metadata_express_ids: []u64 = &.{},
    metadata_type_ids: []u16 = &.{},
    column_storage: std.ArrayListUnmanaged(ColumnStorage) = .empty,
    column_descriptors: []ColumnDescriptor = &.{},
    metadata: MetadataDescriptor = .{},
    render_storage: RenderStorage = .{},
    render: RenderDescriptor = .{},
    /// `render` vertex then index chunk spans, in this ABI's span layout.
    render_chunks: []Span = &.{},
    render_prepared: bool = false,
    /// Kept for the descriptor this ABI does not expose yet.
    products: geometry_report.diagnostics.Coverage = .{},
    /// Immutable project unit scale, resolved only if an anchor is requested.
    anchor_unit_scale: ?f64 = null,
    geometry_diagnostics: ?*geometry_report.Owned = null,
    curve_quality_options: ?curve_quality.Options = null,
    curve_quality_used_by_batches: bool = false,
    semantic_index: ?SemanticRelationIndex = null,
    semantic_queries: ?*@import("../semantic/queries.zig").Context = null,
    semantic_descriptor: SemanticIndexDescriptor = .{},
    prepare_scratch_high_water_bytes: usize = 0,
    shared_cache_retained_bytes: usize = 0,
    shared_cache_hits: usize = 0,
    shared_cache_misses: usize = 0,
    shared_cache_evictions: usize = 0,
    render_data_bytes: usize = 0,
    render_capacity_bytes: usize = 0,
    /// Allocated lazily by the first transaction; keep the immutable base layout.
    overlay: ?*EditOverlay = null,
    edit_abi: ?*@import("edit_state.zig").EditState = null,
    semantic_overlay_source: @import("../semantic/reader.zig").OverlaySource = undefined,

    pub fn closeBatchIterator(self: *Model) void {
        if (self.batch_iterator) |iterator| iterator.destroy();
        self.batch_iterator = null;
    }

    pub fn clearProjection(self: *Model) void {
        if (self.projection_file) |file| {
            file.deinit();
            abi_allocator.destroy(file);
        }
        self.projection_file = null;
        self.projection_full = false;
        std.debug.assert(self.projection_allocator.active_bytes == 0);
    }

    pub fn projection(self: *Model, full: bool) !*parser.IfcFile {
        return self.projectionWithDetail(full, null);
    }

    fn loadFull(self: *Model, file: *parser.IfcFile, detail: ?*record_store.OpenErrorDetail) !void {
        file.loadFullFromRecordStore(&self.file) catch |err| {
            if (detail) |d| if (file.diagnostic_offset) |pos| {
                d.bom_len = self.file.owned.len - self.file.source.len;
                d.at(self.file.source, @intCast(pos), file.diagnostic_id, err, parser.Error_.describe(err));
            };
            return err;
        };
    }

    fn projectionWithDetail(self: *Model, full: bool, detail: ?*record_store.OpenErrorDetail) !*parser.IfcFile {
        std.debug.assert(self.overlay == null or self.overlay.?.baseReadable());
        if (self.projection_file != null and full == self.projection_full) return self.projection_file.?;
        // An iterator borrows the projection. Never replace it underneath one.
        if (self.batch_iterator != null) return error.IteratorActive;
        self.clearProjection();
        const file = try abi_allocator.create(parser.IfcFile);
        errdefer abi_allocator.destroy(file);
        file.* = parser.IfcFile.init(self.projection_allocator.allocator(), "wasm-model.ifc");
        errdefer file.deinit();
        if (full) try self.loadFull(file, detail) else try file.loadFromRecordStore(&self.file);
        self.projection_file = file;
        self.projection_full = full;
        return file;
    }

    /// Full-file operations may coexist with a compact projection borrowed by
    /// an active iterator. Preserve that API behavior using a call-owned file;
    /// otherwise replace/reuse the one cache, never hold a redundant full copy.
    pub fn operationProjection(self: *Model, full: bool, temporary: *parser.IfcFile) !*parser.IfcFile {
        return self.operationProjectionWithDetail(full, temporary, null);
    }

    pub fn operationProjectionWithDetail(self: *Model, full: bool, temporary: *parser.IfcFile, detail: ?*record_store.OpenErrorDetail) !*parser.IfcFile {
        std.debug.assert(self.overlay == null or self.overlay.?.baseReadable());
        if (self.batch_iterator != null and full != self.projection_full) {
            if (full) try self.loadFull(temporary, detail) else try temporary.loadFromRecordStore(&self.file);
            return temporary;
        }
        return self.projectionWithDetail(full, detail);
    }

    // Internal only: callers must finish all allocation before sealing.
    pub fn beginBatches(self: *Model, flags: u32, ids: ?[]const u64, options: batches.Options) !void {
        if (self.state != .open) return error.InvalidState;
        if (self.batch_iterator != null) return error.IteratorActive;
        if (self.baseReadStatus() != null) return error.InvalidState;
        try batches.validate(flags, options);
        self.batch_cancel.store(0, .release);
        const file = try self.projection(false);
        file.usable(options.mode == .best_effort) catch return error.UnreadableRecord;
        self.batch_iterator = try batches.Iterator.createWithQuality(abi_allocator, file, flags, ids, options, &self.batch_cancel, &.{}, self.curve_quality_options);
        if (self.curve_quality_options != null) self.curve_quality_used_by_batches = true;
    }

    pub fn nextBatch(self: *Model) !?*batches.Batch {
        if (self.state != .open) return error.InvalidState;
        if (self.baseReadStatus() != null) return error.InvalidState;
        return try (self.batch_iterator orelse return error.IteratorClosed).next();
    }

    pub fn batchReportSnapshot(self: *Model) !*geometry_report.Owned {
        if (self.state != .open) return error.InvalidState;
        const iterator = self.batch_iterator orelse return error.IteratorClosed;
        const owned = try geometry_report.Owned.create(abi_allocator, iterator.report.mode, 0);
        owned.report = iterator.report;
        owned.report.records = &.{};
        return owned;
    }

    pub fn deinit(self: *Model) void {
        if (self.edit_abi) |state| {
            // Pins reference overlay chunks: release them before the overlay.
            if (state.live_release) |release| release(state);
            if (state.visibility) |*visibility| visibility.deinit();
            if (state.property_names) |*names| names.deinit();
            if (state.diff_bytes) |bytes| abi_allocator.free(bytes);
            if (state.bim_bytes) |bytes| abi_allocator.free(bytes);
            if (state.prepared_index) |*prepared| prepared.deinit();
            if (state.prepared_delete_index) |*cache| cache.deinit();
            if (state.buffered_save) |save| abi_allocator.free(save.data.bytes);
            if (state.pull_save) |*save| save.deinit();
            // Pins count overlay chunks; release them before the overlay.
            if (state.transform_release) |release| release(state);
            state.views.deinit(abi_allocator);
            abi_allocator.destroy(state);
        }
        self.closeBatchIterator();
        self.clearProjection();
        if (self.geometry_diagnostics) |report| report.destroy();
        if (self.id_order) |order| abi_allocator.free(order);
        abi_allocator.free(self.text_buf);
        // entity_type_ids and type_instance_counts are borrowed from the record store.
        self.projection_types.deinit(abi_allocator);
        for (self.projection_attributes.items) |name| abi_allocator.free(name);
        self.projection_attributes.deinit(abi_allocator);
        abi_allocator.free(self.entity_indices);
        abi_allocator.free(self.metadata_express_ids);
        abi_allocator.free(self.metadata_type_ids);
        for (self.column_storage.items) |*column| column.deinit();
        self.column_storage.deinit(abi_allocator);
        abi_allocator.free(self.column_descriptors);
        if (self.semantic_index) |*index| index.deinit();
        if (self.semantic_queries) |context| {
            context.deinit();
            abi_allocator.destroy(context);
        }
        self.render_storage.deinit(abi_allocator);
        abi_allocator.free(self.render_chunks);
        if (self.overlay) |overlay| {
            const allocator = overlay.allocator;
            overlay.deinit();
            allocator.destroy(overlay);
        }
        self.file.deinit();
        abi_allocator.destroy(self);
    }

    /// Base-only consumers must refuse before allocating or lending projections.
    pub inline fn baseReadStatus(self: *const Model) ?i32 {
        if (self.overlay) |overlay| {
            if (overlayBlocksBaseRead(overlay)) return overlayReadUnavailable();
        }
        return null;
    }

    pub fn editBase(self: *const Model) edit.Base {
        return .{ .store = &self.file, .schema = self.schema.bound.?, .lookup = .{ .context = self, .rowForId = editBaseRowForId } };
    }
    pub fn storageGeneration(self: *const Model) u64 {
        return if (self.overlay) |overlay| overlay.storage_generation else self.base_storage_generation;
    }
    pub fn beginTransaction(self: *Model, allocator: std.mem.Allocator) !void {
        installOomReclaimer();
        if ((self.state != .open and self.state != .editing) or self.batch_iterator != null) return error.InvalidState;
        if (self.overlay == null) {
            const overlay = try allocator.create(EditOverlay);
            overlay.* = EditOverlay.init(allocator, @intCast(self.file.count()));
            overlay.storage_generation = self.base_storage_generation;
            if (self.edit_abi) |state| {
                if (state.prepared_index) |prepared| {
                    overlay.arena = prepared.arena;
                    overlay.reference_index = prepared.index;
                    if (prepared.index) |index| overlay.highest_base_reference = index.highest;
                    overlay.reference_scan_mode = prepared.scan_mode;
                    overlay.reference_retry_after_clear = prepared.retry_after_clear;
                    overlay.reference_build_fallbacks = prepared.build_fallbacks;
                    state.prepared_index = null;
                }
                overlay.delete_cache = state.prepared_delete_index;
                state.prepared_delete_index = null;
                if (overlay.delete_cache) |cache| if (cache.index) |index| {
                    if (overlay.highest_base_reference == null) overlay.highest_base_reference = index.highest;
                };
            }
            self.overlay = overlay;
        }
        try self.overlay.?.begin();
    }
    /// Evict a resident or pooled reference index (and any untouched pre-funded
    /// edit-memory pages) on OutOfMemory so affordable WASM edits/schema reads
    /// can retry once without losing explicit scanMode.
    pub fn reclaimReferenceIndexForOom(self: *Model) bool {
        return self.reclaimReferenceIndexForOomMode(true);
    }
    /// In-place variant invoked by `page_heap.oom_reclaim`: releases index pages
    /// without compacting `overlay.arena.chunks` mid-write.
    pub fn reclaimReferenceIndexForOomInPlace(self: *Model) bool {
        return self.reclaimReferenceIndexForOomMode(false);
    }
    fn reclaimReferenceIndexForOomMode(self: *Model, compact_chunks: bool) bool {
        const edit_memory = @import("../edit/memory.zig");
        if (edit_memory.referenceIndexBorrowed()) return false;
        var reclaimed = false;
        if (self.overlay) |o| {
            if (o.reference_index != null or o.arena.hasFreeIndexRuns()) {
                if (compact_chunks) o.reclaimReferenceIndexForRetry() else o.reclaimReferenceIndexInPlace();
                reclaimed = true;
            }
            if (o.arena.reclaimFreeBodyPagesOnly()) reclaimed = true;
        } else if (self.edit_abi) |state| {
            if (state.prepared_index) |*prepared| {
                if (prepared.reclaimForOom()) reclaimed = true;
            }
        }
        if (edit_memory.reclaimUnusedPages()) reclaimed = true;
        if (reclaimed) edit_memory.noteRequest(0);
        return reclaimed;
    }
    fn invalidateEditedCaches(self: *Model) void {
        if (self.semantic_queries) |context| {
            context.deinit();
            abi_allocator.destroy(context);
            self.semantic_queries = null;
        }
        if (self.semantic_index) |*index| index.deinit();
        self.semantic_index = null;
    }
    pub fn pendingIsEmpty(self: *const Model) bool {
        const o = self.overlay orelse return false;
        const p = o.pending orelse return false;
        return p.changes.items.len == 0 and p.ranges.items.len == 0 and p.header == null and p.bulk_batch == null;
    }
    pub fn commitTransaction(self: *Model) !edit.Summary {
        const overlay = self.overlay orelse return error.NoTransaction;
        errdefer overlay.abort();
        self.preflightTransactionText() catch |err| {
            if (err == error.OutOfMemory and self.reclaimReferenceIndexForOom()) {
                try self.preflightTransactionText();
            } else return err;
        };
        const summary = try overlay.commit(self.editBase());
        self.recordPublication(summary);
        return summary;
    }
    pub fn preflightTransactionText(self: *Model) !void {
        // Preflight scratch before atomic publication. Once grown, undo/redo
        // can restore any retained body without allocating on their read paths.
        const overlay = self.overlay orelse return error.NoTransaction;
        const pending = overlay.pending orelse return error.NoTransaction;
        var capacity = @max(self.text_buf.len, pending.bulk_text_bytes);
        for (pending.changes.items) |change| {
            if (change.next != .record) continue;
            var tokens = @import("../parser/step_tokenizer.zig").LazyTokenizer.init(overlay.bytes(self.editBase(), change.next.record));
            while (true) switch (try tokens.next()) {
                .string, .binary => |span| capacity = @max(capacity, span.len),
                .eof => break,
                else => {},
            };
        }
        if (capacity > self.text_buf.len) {
            self.text_buf = abi_allocator.realloc(self.text_buf, capacity) catch |err| {
                @import("../edit/memory.zig").last_request = capacity;
                return err;
            };
        }
    }
    pub fn recordPublication(self: *Model, summary: edit.Summary) void {
        if (self.edit_abi) |state| state.summary = summary;
        if (summary.touched_ids.len != 0 or summary.created_range != null) self.invalidateEditedCaches();
    }
    pub fn abortTransaction(self: *Model) void {
        if (self.overlay) |overlay| {
            overlay.abort();
            self.reclaimAbortedScratch();
        }
    }
    pub fn reclaimAbortedScratch(self: *Model) void {
        if (self.overlay) |overlay| {
            if (overlay.pending == null) {
                _ = overlay.arena.reclaimFreeBodyPagesOnly();
                overlay.arena.compactEmptyLists();
                if (overlay.reference_index == null) _ = @import("../edit/memory.zig").reclaimUnusedPages();
            }
        }
    }
    pub fn undo(self: *Model) !edit.Summary {
        const summary = try (self.overlay orelse return error.NoUndo).undo();
        if (self.edit_abi) |state| state.summary = summary;
        self.invalidateEditedCaches();
        return summary;
    }
    pub fn redo(self: *Model) !edit.Summary {
        const summary = try (self.overlay orelse return error.NoRedo).redo();
        if (self.edit_abi) |state| state.summary = summary;
        self.invalidateEditedCaches();
        return summary;
    }
    const Read = @import("../edit/reader.zig").Implementation(Model);
    pub const slotHighWater = Read.slotHighWater;
    pub const isLive = Read.isLive;
    pub const idAt = Read.idAt;
    pub const expressIdAt = Read.expressIdAt;
    pub const entityCount = Read.entityCount;
    pub const typeIdAt = Read.typeIdAt;
    pub const count = Read.count;
    pub const recordAt = Read.recordAt;
    pub const attrAt = Read.attrAt;
    pub const attrCountAt = Read.attrCountAt;
    pub const source = Read.source;
    pub const typeInstanceCount = Read.typeInstanceCount;
    pub const nextOfType = Read.nextOfType;
    pub const nextMatchingType = Read.nextMatchingType;
    pub const typeSelectionIds = Read.typeSelectionIds;
    pub const matchesType = Read.matchesType;
    pub const typeSelectionCount = Read.typeSelectionCount;
    pub const indexOfExpressId = Read.indexOfExpressId;
    pub const baseIndexOfExpressId = Read.baseIndexOfExpressId;
    pub fn semanticSource(self: *Model) *const @import("../semantic/reader.zig").OverlaySource {
        self.semantic_overlay_source = Read.overlaySource(self);
        return &self.semantic_overlay_source;
    }
    const overlayIndexOfGuid = Read.overlayIndexOfGuid;
    /// GlobalId lookup by the native rule; see `slopifc_wasm_edit_entity_index_for_global_id`.
    pub const findRootGuid = Read.findRootGuid;
    pub const valueAt = Read.valueAt;
    pub const liveType = Read.liveType;

    /// Keep the base GUID scan independent of the edited path. Its decoder
    /// borrows WASM scratch already provisioned at open.
    pub inline fn indexOfGuid(self: *const Model, guid: []const u8, out: *align(1) u32) void {
        if (self.overlay != null) {
            out.* = self.overlayIndexOfGuid(guid);
            return;
        }
        for (0..self.file.count()) |row| {
            const raw = self.file.attrAt(row, 0) orelse continue;
            const value = @import("../parser/lazy_value.zig").scan(raw) orelse continue;
            if (value.kind != .string) continue;
            if (std.mem.eql(u8, @import("entity_exports.zig").decodeText(self, value.payload), guid)) {
                out.* = @intCast(row);
                return;
            }
        }
    }

    pub fn rowForGuid(self: *const Model, guid: []const u8) u32 {
        var row = unresolved_entity_index;
        self.indexOfGuid(guid, &row);
        return row;
    }

    /// Bulk readers borrow the base store after the same call-entry dispatch.
    /// Projection/geometry consumers will refuse overlays until migrated.
    pub inline fn recordStore(self: *Model) *LazyFile {
        std.debug.assert(self.overlay == null or self.overlay.?.baseReadable());
        return &self.file;
    }

    pub fn rowSelected(self: *const Model, entity_type: u16, include_subtypes: bool) bool {
        if (self.projection_types.items.len == 0) return true;
        for (self.projection_types.items) |query_type| {
            if (self.matchesType(entity_type, query_type, include_subtypes)) return true;
        }
        return false;
    }
};

pub const semanticRowForExpressId = Model.Read.semanticRowForExpressId;

/// One instance, one model. `null` before the first open and after close.
pub var active: ?*Model = null;
/// First successful open is generation zero (the ABI 10 initial cursor word).
/// Never reset on close. Refuse exhaustion rather than alias an older cursor.
pub var open_generation: u32 = std.math.maxInt(u32);

pub fn resolve(handle: u32) ?*Model {
    if (handle != model_handle) return null;
    return active;
}

const ValidatedEntity = struct {
    model: *Model,
    index: u32,
};

const ModelValidation = union(enum) {
    model: *Model,
    status: i32,
};

const EntityValidation = union(enum) {
    entity: ValidatedEntity,
    status: i32,
};

/// Schema-dependent operations, including preparation and editing, require
/// an exact registry match. Raw entity reads and validation can run without it.
pub fn requireModel(handle: u32, comptime allowed: []const State) ModelValidation {
    const result = requireRawModel(handle, allowed);
    if (result == .model and result.model.schema.bound == null) {
        var buf: [260]u8 = undefined;
        const shown = record_store.sanitizeSchemaName(&buf, result.model.file.schema());
        return .{ .status = fail(.parse, "unsupported IFC schema \"{s}\"; known: {s}", .{
            shown,
            record_store.known_schemas_list,
        }) };
    }
    return result;
}

pub fn requireRawModel(handle: u32, comptime allowed: []const State) ModelValidation {
    const model = resolve(handle) orelse {
        return .{ .status = fail(.invalid_handle, "unknown model handle {d}", .{handle}) };
    };
    // Keep the original open/sealed admission at the exported entry point.
    // Editing must not enlarge that hot predicate or move a union result
    // through an extra call on every immutable read.
    inline for (allowed) |state| {
        if (state == .editing) continue;
        if (model.state == state) return .{ .model = model };
    }
    return requireColdState(model, allowed);
}

noinline fn requireColdState(model: *Model, comptime allowed: []const State) ModelValidation {
    for (allowed) |state| {
        if (state == .editing and model.state == .editing) return .{ .model = model };
    }
    return .{ .status = fail(
        .invalid_state,
        "operation is not allowed while the model is \"{s}\"",
        .{@tagName(model.state)},
    ) };
}

/// Validate an overlay-aware exported record-read boundary. Facade methods
/// dispatch to the edited branch; bulk semantic scans select their Source once.
pub inline fn requireReadModel(handle: u32, comptime allowed: []const State) ModelValidation {
    const model = switch (requireModel(handle, allowed)) {
        .status => |status| return .{ .status = status },
        .model => |value| value,
    };
    return .{ .model = model };
}

/// Dispatch after shared handle/state validation. An overlay handler completes
/// the call and returns its status; the base arm keeps the existing view union.
pub inline fn requireDispatchedReadModel(handle: u32, comptime allowed: []const State, comptime overlay_read: anytype, args: anytype) ModelValidation {
    const model = switch (requireRawModel(handle, allowed)) {
        .status => |status| return .{ .status = status },
        .model => |value| value,
    };
    if (model.overlay != null) return .{ .status = overlay_read(model, args) };
    return .{ .model = model };
}

pub inline fn requireDispatchedEntity(handle: u32, entity_index: u32, comptime allowed: []const State, comptime overlay_read: anytype, args: anytype) EntityValidation {
    const model = switch (requireRawModel(handle, allowed)) {
        .status => |status| return .{ .status = status },
        .model => |value| value,
    };
    if (model.overlay != null) {
        if (!model.isLive(entity_index)) return .{ .status = outOfRange(entity_index, model.slotHighWater()) };
        return .{ .status = overlay_read(model, args) };
    }
    return requireBaseRow(model, entity_index);
}

noinline fn requireBaseRow(model: *Model, entity_index: u32) EntityValidation {
    std.debug.assert(model.overlay == null);
    const count_ = model.file.count();
    if (entity_index >= count_) return .{ .status = outOfRange(entity_index, @intCast(count_)) };
    return .{ .entity = .{ .model = model, .index = entity_index } };
}

/// Refuse stale projections and borrowed descriptors while an overlay exists.
pub inline fn requireBaseModel(handle: u32, comptime allowed: []const State) ModelValidation {
    const model = switch (requireModel(handle, allowed)) {
        .status => |status| return .{ .status = status },
        .model => |value| value,
    };
    if (model.baseReadStatus()) |status| return .{ .status = status };
    return .{ .model = model };
}

/// Validate a model handle, its state, and a live stable row slot.
pub noinline fn requireEntity(
    handle: u32,
    entity_index: u32,
    comptime allowed: []const State,
) EntityValidation {
    const model = switch (requireReadModel(handle, allowed)) {
        .status => |status| return .{ .status = status },
        .model => |value| value,
    };
    if (!model.isLive(entity_index)) {
        return .{ .status = outOfRange(entity_index, model.slotHighWater()) };
    }
    return .{ .entity = .{ .model = model, .index = entity_index } };
}

/// Base-only row reads, including source-relative ABI cursors.
pub noinline fn requireBaseEntity(handle: u32, entity_index: u32, comptime allowed: []const State) EntityValidation {
    const model = switch (requireBaseModel(handle, allowed)) {
        .status => |status| return .{ .status = status },
        .model => |value| value,
    };
    if (entity_index >= model.file.count()) return .{ .status = outOfRange(entity_index, @intCast(model.file.count())) };
    return .{ .entity = .{ .model = model, .index = entity_index } };
}

/// Encode a `Schema` enum into a pointer-sized context so lookups remain valid
/// after the open stack frame returns.
pub fn schemaContext(schema: Schema) *const anyopaque {
    return @ptrFromInt(@as(usize, @backingInt(schema)) + 1);
}

fn schemaFromContext(context: *const anyopaque) Schema {
    return @fromBackingInt(@intCast(@as(usize, @intFromPtr(context)) - 1));
}

pub fn schemaEntityIndex(context: *const anyopaque, name: []const u8) ?u16 {
    return schemaFromContext(context).entityIndex(name);
}

pub fn schemaEntityName(context: *const anyopaque, type_id: u16) []const u8 {
    return schemaFromContext(context).entityName(type_id);
}

pub fn peekSchemaName(source: []const u8) ?[]const u8 {
    return record_store.schemaNameFromSource(source);
}

pub fn allocateTextBuffer(model: *Model) !void {
    // Native ABI tests copy generated type names through this same scratch
    // buffer, so its lower bound must track the generated schema.
    model.text_buf = try abi_allocator.alloc(
        u8,
        @max(model.file.longestDecodeSpan(), if (model.schema.bound) |schema| schema.maxEntityNameLen() else 0),
    );
}

/// Most exporters emit ascending `#id`s; only pay for a permutation when not.
pub fn buildIdOrder(model: *Model, detail: *record_store.OpenErrorDetail) error{ OutOfMemory, DuplicateId }!void {
    const count = model.file.count();
    var ascending = true;
    var i: usize = 1;
    while (i < count) : (i += 1) {
        if (model.file.express_ids.at(i) <= model.file.express_ids.at(i - 1)) {
            ascending = false;
            break;
        }
    }
    if (ascending) return;

    const order = try abi_allocator.alloc(u32, count);
    errdefer abi_allocator.free(order);
    for (order, 0..) |*slot, idx| slot.* = @intCast(idx);
    const lessThan = struct {
        fn lessThan(context: *const LazyFile, a: u32, b: u32) bool {
            return context.express_ids.at(a) < context.express_ids.at(b);
        }
    }.lessThan;
    std.sort.pdq(u32, order, &model.file, lessThan);
    for (order[1..], 1..) |entity_index, idx| {
        if (model.file.express_ids.at(order[idx - 1]) == model.file.express_ids.at(entity_index)) {
            return model.file.duplicate(detail, @max(order[idx - 1], entity_index));
        }
    }
    model.id_order = order;
}

// Cold edit adapter reuses the already-built base index, including id_order.
fn editBaseRowForId(context: *const anyopaque, id: u64) ?u32 {
    const model: *const Model = @ptrCast(@alignCast(context));
    const row = model.baseIndexOfExpressId(id);
    return if (row == unresolved_entity_index) null else row;
}

/// Wire the WASM page heap's OOM reclaimer to evict optional reference-index
/// pages and untouched pre-funded edit-memory pages before any allocation fails
/// under a tight `maximumMemoryPages` cap.
pub fn installOomReclaimer() void {
    if (@import("types.zig").is_wasm) {
        @import("page_heap.zig").heap.oom_reclaim = reclaimActiveModelForOom;
    }
}

pub fn uninstallOomReclaimer() void {
    if (@import("types.zig").is_wasm) {
        @import("page_heap.zig").heap.oom_reclaim = null;
    }
}

fn reclaimActiveModelForOom() bool {
    const model = active orelse return false;
    if (model.state == .closed) return false;
    return model.reclaimReferenceIndexForOomInPlace();
}

/// The failure of a call that cannot leave out what needs an unreadable record.
pub fn unreadableRecord(file: *const parser.IfcFile) i32 {
    const damage = file.damage.?;
    return fail(.parse, "#{d}: {s}", .{ damage.id, @import("../parser/error.zig").describe(damage.reason) });
}
