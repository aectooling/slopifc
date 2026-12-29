//! Raw and v1 binary-value edit ABI over the overlay's common publication path.
const std = @import("std");
const models = @import("model.zig");
const Model = models.Model;
const edit = @import("../edit/overlay.zig");
const writer = @import("../edit/writer.zig");
const view_exports = @import("view_exports.zig");
const BufferedSave = @import("edit_state.zig").BufferedSave;
const values = @import("../edit/value.zig");
const mem = @import("memory.zig");
const types = @import("types.zig");
const ok = types.ok;
const allocator = mem.abi_allocator;
const edit_memory = @import("../edit/memory.zig");
const overlay_allocator = if (types.is_wasm) edit_memory.allocator else allocator;

// IDs are instance-wide, including model close/reopen. Never alias a released
// save token with a later save. Each model owns at most one save of each kind.
var next_save_id: u32 = 1;
fn saveId() !u32 {
    if (next_save_id == std.math.maxInt(u32)) return error.SaveIdOverflow;
    const id = next_save_id;
    next_save_id += 1;
    return id;
}
pub fn failure(err: anyerror) i32 {
    if (err == error.OutOfMemory) {
        if (edit_memory.last_request == 0) return mem.fail(.out_of_memory, "edit: OutOfMemory", .{});
        return mem.fail(.out_of_memory, "edit: OutOfMemory; requested bytes: {d}", .{edit_memory.last_request});
    }
    return mem.fail(failureStatus(err), "edit: {s}", .{@errorName(err)});
}
// Keep cold error classification compact despite the sparse anyerror values.
noinline fn includesFailure(errors: []const anyerror, err: anyerror) bool {
    for (errors) |item| if (item == err) return true;
    return false;
}
pub fn failureStatus(err: anyerror) types.Status {
    if (err == error.OutOfMemory) return .out_of_memory;
    if (includesFailure(&.{
        error.InvalidStatement, error.UnknownType,   error.IdMismatch, error.InvalidCharacter,
        error.UnexpectedEof,    error.InvalidNumber, error.Overflow,
    }, err)) return .parse;
    if (includesFailure(&.{
        error.InactiveEntity,   error.UnknownEntity, error.IdOverflow,     error.SlotOverflow,
        error.RevisionOverflow, error.ValueTooLarge, error.OutputTooLarge, error.SaveIdOverflow,
    }, err)) return .range;
    if (includesFailure(&.{
        error.InvalidRange,               error.InvalidChunkSize,            error.IdNotReserved,              error.IdAlreadyUsed,
        error.ComplexEntityNotEditable,   error.WriteCheckFailed,            error.MalformedValue,             error.InvalidUtf8,
        error.InvalidIdentifier,          error.InvalidReference,            error.InvalidBinary,              error.NonFiniteReal,
        error.NestingLimit,               error.InvalidSaveToken,            error.InvalidPropertyRequest,     error.InvalidPropertyGraph,
        error.InvalidOwnerHistory,        error.OwnerHistoryRequired,        error.EmptyProducts,              error.DuplicateProduct,
        error.NotProduct,                 error.EmptyProperties,             error.DuplicateProperty,          error.DuplicateGlobalId,
        error.NotPropertySet,             error.NotSingleValue,              error.PropertyNotInSet,           error.ProductDoesNotOwnSet,
        error.AmbiguousOccurrenceSet,     error.UnnamedInheritedPropertySet, error.DuplicateOccurrenceSetName, error.NotPropertyRelationship,
        error.ExpectedTypedPropertyValue, error.InvalidBootstrap,            error.InvalidHeaderStamp,         error.MissingFileName,
        error.StringTooLong,              error.InvalidMeshColumns,          error.InvalidMeshOffsets,         error.InvalidMeshIndex,
        error.MeshRequiresSchema,         error.OpaqueEntityNotEditable,     error.NotRelationship,            error.WrongEntityType,
    }, err) or includesFailure(&builder_errors, err)) return .invalid_argument;
    return .invalid_state;
}

/// Columnar builder refusals of caller input or caller-selected entities.
const builder_errors = [_]anyerror{
    error.InvalidSweptSolidColumns,        error.InvalidProductColumns,           error.InvalidProductNameColumns,
    error.InvalidMappedItemColumns,        error.InvalidPlacementColumns,         error.InvalidEntropyColumns,
    error.InvalidPlacementAxes,            error.InvalidDirection,                error.InvalidProfileParameters,
    error.InvalidExtrusionDirection,       error.InvalidExtrusionDepth,           error.InvalidRevolutionAxis,
    error.InvalidRevolutionAngle,          error.RevolutionAxisIntersectsProfile, error.RevolutionAxisTooCloseToProfile,
    error.InvalidRevolutionAngleUnit,      error.InvalidRevolutionLengthUnit,     error.InvalidBodyContext,
    error.EmptyRepresentation,             error.InvalidRepresentationItems,      error.DuplicateRepresentationItem,
    error.InvalidRepresentationItem,       error.MixedRepresentationTypes,        error.InvalidContainer,
    error.InvalidContainerPlacement,       error.InvalidMappingScale,             error.InsufficientEntropy,
    error.UnsupportedAuthoringType,        error.InvalidColumns,
    // Interactive BIM query and command refusals.
                     error.NotAWall,
    error.MeshHost,                        error.ClippedSolid,                    error.MappedRepresentation,
    error.NonRectangularProfile,           error.NonVerticalExtrusion,            error.UnsupportedPlacement,
    error.UnsupportedWindowFrame,          error.NotAWindow,                      error.NotAStorey,
    error.NotAGrid,                        error.NotASlab,                        error.NotADoor,
    error.NotASpace,                       error.NotARoof,                        error.SameWallJoin,
    error.CrossStoreyJoin,                 error.DisjointWallElevation,           error.ParallelOrCollinearWalls,
    error.AcuteWallJoin,                   error.WallsDoNotMeet,                  error.AmbiguousWallJunction,
    error.InvalidJoinGeometry,             error.JoinClipsOpening,                error.JoinCollapsesWall,
    error.NotAGableRoof,                   error.WallOutsideRoofFootprint,        error.WallBelowRoof,
    error.ClipErasesWall,                  error.OpeningIntersectsRoofClip,       error.PointInsideWall,
    error.OpenRoomBoundary,                error.DegenerateRoomBoundary,          error.RoomBoundaryTooComplex,
    error.NotACurtainWall,                 error.EmptyGridAxes,                   error.DuplicateGridAxisTag,
    error.UnsupportedGridAxis,             error.UnsupportedDoorFrame,            error.InvalidRoofPitch,
    error.MaterialLayerSetThicknessLocked, error.MissingOpening,                  error.OpeningOutOfBounds,
    error.OverlappingOpening,              error.AmbiguousParent,                 error.MissingParent,
    error.MissingModelContext,             error.AmbiguousModelContext,           error.MissingBodyContext,
    error.AmbiguousBodyContext,            error.AmbiguousAxisContext,            error.UnresolvedLengthUnit,
    error.AmbiguousLengthUnit,             error.CyclicAggregation,               error.InvalidDimensions,
    error.InvalidColour,                   error.MissingBody,                     error.UnsupportedBody,
    error.AmbiguousBody,                   error.AmbiguousHost,                   error.UnsupportedBimOperation,
    error.MissingEntity,                   error.MissingAttribute,
    // Polyline profiles with voids.
                   error.InvalidProfileRingColumns,
    error.DegenerateProfileRing,           error.SelfIntersectingProfileRing,     error.ProfileVoidIntersectsOuter,
    error.ProfileVoidOutsideOuter,         error.ProfileVoidsIntersect,           error.ProfileTooComplex,
    error.ProfileCoordinateOutOfRange,     error.RevolvedProfileVoidsUnsupported, error.InvalidProfileLengthUnit,
};

fn ensureState(model: *Model) !void {
    if (model.edit_abi != null) return;
    const state = try allocator.create(@import("edit_state.zig").EditState);
    state.* = .{};
    model.edit_abi = state;
}
fn pending(model: *Model) !*edit.EditOverlay {
    const overlay = model.overlay orelse return error.NoTransaction;
    if (overlay.pending == null) return error.NoTransaction;
    return overlay;
}
fn stagedRow(model: *Model, id: u64) !u32 {
    const overlay = try pending(model);
    if (overlay.pending.?.created_by_id.get(id)) |row| {
        if (overlay.stagedState(model.editBase(), row).live()) return row;
        return error.InactiveEntity;
    }
    const row = model.indexOfExpressId(id);
    if (row == types.unresolved_entity_index) return error.UnknownEntity;
    if (!overlay.stagedState(model.editBase(), row).live()) return error.InactiveEntity;
    return row;
}
fn raw(ptr: [*]const u8, len: u32) ![]const u8 {
    if (len == 0 or !mem.validSlice(u8, ptr, len)) return error.InvalidStatement;
    return ptr[0..len];
}
// Diagnostic wrapper names can originate in source/host text. Keep the fixed
// last-error buffer sufficient so even hostile names retain a machine reason.
fn diagnosticKind(kind: ?[]const u8) []const u8 {
    const text = kind orelse "unknown";
    return text[0..@min(text.len, 64)];
}
pub fn typedFailure(model: *Model, err: anyerror) i32 {
    if (err == error.DuplicateGlobalId) {
        if (model.overlay.?.last_write_failure) |*detail|
            return mem.fail(.invalid_argument, "edit: DuplicateGlobalId; entity #{d}; entity_type {s}; attribute 0; attribute_name GlobalId; expected_kind unique GlobalId; received_kind {s}", .{ detail.entity, detail.entity_type.?, detail.receivedKindText().? });
    }
    if (err == error.EntityReferenced) {
        const total = model.overlay.?.last_delete_refusal.?.total;
        return mem.fail(.invalid_argument, "edit: EntityReferenced: {d} live entities reference the delete targets", .{total});
    }
    if (err == error.WriteCheckFailed) {
        if (model.overlay.?.last_write_failure) |*detail| return mem.fail(.invalid_argument, "edit: WriteCheckFailed: {s}; entity #{d}; attribute {any}; requested_attribute {any}; requested_attribute_name {s}; arity {any}/{any}; entity_type {s}; expected_type {s}; attribute_name {s}; expected_kind {s}; received_kind {s}; reference {any}", .{ @tagName(detail.reason), detail.entity, detail.attribute, detail.requested_attribute, detail.requested_attribute_name orelse "unknown", detail.record_arity, detail.schema_arity, detail.entity_type orelse "unknown", diagnosticKind(detail.expected_type), detail.attribute_name orelse "unknown", diagnosticKind(detail.expected_kind), diagnosticKind(detail.receivedKindText()), detail.referenced_id });
    }
    return failure(err);
}
fn valueInput(overlay: *edit.EditOverlay, version: u32, ptr: [*]const u8, len: u32) ?i32 {
    if (version != 1) {
        overlay.abort();
        return mem.fail(.abi_version, "edit value format version {d}; supported 1", .{version});
    }
    if (len == 0 or !mem.validSlice(u8, ptr, len)) {
        overlay.abort();
        return mem.fail(.invalid_argument, "invalid edit value input span", .{});
    }
    return null;
}

/// Attributes use a u32 count followed by compact v1 values; ID is allocated
/// by the core. type_id is a generated-schema entity ID for this model.
pub export fn slopifc_wasm_edit_create_typed(handle: u32, type_id: u32, version: u32, ptr: [*]const u8, len: u32, out_id: *align(1) u64) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u64, out_id, "invalid created ID output")) |s| return s;
    return createTyped(handle, type_id, version, ptr, len, out_id, 0);
}

/// Complete a forward declaration in a range returned by edit_reserve_ids.
pub export fn slopifc_wasm_edit_create_typed_at(handle: u32, id: u64, type_id: u32, version: u32, ptr: [*]const u8, len: u32) i32 {
    edit_memory.last_request = 0;
    return createTyped(handle, type_id, version, ptr, len, null, id);
}

fn retryEmptyStage(model: *Model, was_empty: bool, composing_before: bool, id_mark: edit.EditOverlay.IdCursor) bool {
    if (!was_empty) return false;
    if (!model.reclaimReferenceIndexForOom()) return false;
    const o = model.overlay.?;
    if (o.pending == null) {
        o.restoreIdCursor(id_mark);
        o.begin() catch return false;
        if (composing_before) o.composeBuilders();
    }
    return true;
}

fn createTyped(handle: u32, type_id: u32, version: u32, ptr: [*]const u8, len: u32, out_id: ?*align(1) u64, id: u64) i32 {
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const overlay = pending(model) catch |err| return failure(err);
    if (valueInput(overlay, version, ptr, len)) |s| return s;
    if (type_id >= model.schema.entityCount()) {
        overlay.abort();
        return mem.fail(.range, "edit entity type ID {d} is out of range", .{type_id});
    }
    var decoded = values.decodeAttributes(mem.abi_allocator, ptr[0..len]) catch |err| blk: {
        if (err == error.OutOfMemory and model.reclaimReferenceIndexForOom()) {
            break :blk values.decodeAttributes(mem.abi_allocator, ptr[0..len]) catch |retry_err| {
                overlay.abort();
                return failure(retry_err);
            };
        }
        overlay.abort();
        return failure(err);
    };
    defer decoded.deinit();
    const name = model.schema.entityName(@intCast(type_id));
    const was_empty = model.pendingIsEmpty();
    const composing_before = composing(model);
    const id_mark = overlay.idCursor();
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        const staged = if (out_id) |out| blk: {
            const created = overlay.createTyped(model.editBase(), name, decoded.attributes) catch |err| break :blk err;
            out.* = created;
            return ok;
        } else blk: {
            _ = overlay.createTypedAt(model.editBase(), id, name, decoded.attributes) catch |err| break :blk err;
            return ok;
        };
        if (staged == error.OutOfMemory) {
            model.reclaimAbortedScratch();
            if (attempt == 0 and retryEmptyStage(model, was_empty, composing_before, id_mark)) continue;
        }
        return typedFailure(model, staged);
    }
}
/// One compact v1 value, with the entity argument tuple excluded from depth.
pub export fn slopifc_wasm_edit_set_typed(handle: u32, express_id: u64, attribute: u32, version: u32, ptr: [*]const u8, len: u32) i32 {
    edit_memory.last_request = 0;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const overlay = pending(model) catch |err| return failure(err);
    if (valueInput(overlay, version, ptr, len)) |s| return s;
    var decoded = values.decodeBorrowed(mem.abi_allocator, ptr[0..len]) catch |err| blk: {
        if (err == error.OutOfMemory and model.reclaimReferenceIndexForOom()) {
            break :blk values.decodeBorrowed(mem.abi_allocator, ptr[0..len]) catch |retry_err| {
                overlay.abort();
                return failure(retry_err);
            };
        }
        overlay.abort();
        return failure(err);
    };
    defer decoded.deinit();
    const was_empty = model.pendingIsEmpty();
    const composing_before = composing(model);
    const id_mark = overlay.idCursor();
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        overlay.setAttribute(model.editBase(), express_id, attribute, decoded.value) catch |err| {
            if (err == error.OutOfMemory) {
                model.reclaimAbortedScratch();
                if (attempt == 0 and retryEmptyStage(model, was_empty, composing_before, id_mark)) continue;
            }
            return typedFailure(model, err);
        };
        return ok;
    }
}

pub export fn slopifc_wasm_edit_begin(handle: u32) i32 {
    edit_memory.last_request = 0;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        ensureState(model) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.reclaimReferenceIndexForOom()) continue;
            return failure(err);
        };
        model.beginTransaction(overlay_allocator) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.reclaimReferenceIndexForOom()) continue;
            return failure(err);
        };
        return ok;
    }
}
/// Opt in explicitly so v1 callers retain the TransactionActive refusal.
pub export fn slopifc_wasm_edit_compose_builders(handle: u32) i32 {
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const overlay = pending(model) catch |err| return failure(err);
    overlay.composeBuilders();
    return ok;
}

pub fn composing(model: *const Model) bool {
    const overlay = model.overlay orelse return false;
    const tx = overlay.pending orelse return false;
    return tx.compose_builders;
}

pub fn beginBuilder(handle: u32, model: *Model) i32 {
    return if (composing(model)) ok else slopifc_wasm_edit_begin(handle);
}

pub fn finishBuilder(model: *Model) !edit.Summary {
    if (!composing(model)) return model.commitTransaction();
    const overlay = model.overlay.?;
    return .{
        .revision = overlay.revision,
        .created_range = try overlay.finishStagedBuilder(model.editBase()),
        .touched_ids = &.{},
        .relationship_records_changed = false,
        .geometry_affecting_changed = false,
    };
}

/// Edit input transfers abort staging on allocation failure. General ID output
/// copies (including change summaries) use ids_alloc and leave staging intact.
pub export fn slopifc_wasm_edit_input_alloc(count: u32, out: *align(1) u32) i32 {
    edit_memory.last_request = 0;
    var status = @import("session_exports.zig").slopifc_wasm_ids_alloc(count, out);
    if (status == @backingInt(types.Status.out_of_memory)) {
        if (models.active) |model| {
            if (model.reclaimReferenceIndexForOom()) {
                status = @import("session_exports.zig").slopifc_wasm_ids_alloc(count, out);
            }
            if (status == @backingInt(types.Status.out_of_memory)) model.abortTransaction();
        }
    }
    return status;
}
pub export fn slopifc_wasm_edit_abort(handle: u32) i32 {
    edit_memory.last_request = 0;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    _ = pending(model) catch |err| {
        model.reclaimAbortedScratch();
        return failure(err);
    };
    model.abortTransaction();
    return ok;
}
pub export fn slopifc_wasm_edit_reserve_ids(handle: u32, count: u64, out_first: *align(1) u64) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u64, out_first, "invalid reserved ID output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const overlay = pending(model) catch |err| return failure(err);
    const was_empty = model.pendingIsEmpty();
    const composing_before = composing(model);
    const id_mark = overlay.idCursor();
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        out_first.* = overlay.reserveIds(model.editBase(), count) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and retryEmptyStage(model, was_empty, composing_before, id_mark)) continue;
            return failure(err);
        };
        return ok;
    }
}
pub export fn slopifc_wasm_edit_replace_raw(handle: u32, express_id: u64, ptr: [*]const u8, len: u32) i32 {
    edit_memory.last_request = 0;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const overlay = pending(model) catch |err| return failure(err);
    const row = stagedRow(model, express_id) catch |err| {
        overlay.abort();
        return failure(err);
    };
    const text = raw(ptr, len) catch |err| {
        overlay.abort();
        return failure(err);
    };
    const was_empty = model.pendingIsEmpty();
    const composing_before = composing(model);
    const id_mark = overlay.idCursor();
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        overlay.replace(model.editBase(), row, text) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and retryEmptyStage(model, was_empty, composing_before, id_mark)) continue;
            return failure(err);
        };
        return ok;
    }
}
pub export fn slopifc_wasm_edit_create_raw(handle: u32, ptr: [*]const u8, len: u32, out_row: *align(1) u32) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u32, out_row, "invalid created row output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const overlay = pending(model) catch |err| return failure(err);
    const text = raw(ptr, len) catch |err| {
        overlay.abort();
        return failure(err);
    };
    const was_empty = model.pendingIsEmpty();
    const composing_before = composing(model);
    const id_mark = overlay.idCursor();
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        out_row.* = overlay.create(model.editBase(), text) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and retryEmptyStage(model, was_empty, composing_before, id_mark)) continue;
            return failure(err);
        };
        return ok;
    }
}
pub export fn slopifc_wasm_edit_delete(handle: u32, express_id: u64) i32 {
    edit_memory.last_request = 0;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const overlay = pending(model) catch |err| return failure(err);
    const row = stagedRow(model, express_id) catch |err| {
        overlay.abort();
        return failure(err);
    };
    const was_empty = model.pendingIsEmpty();
    const composing_before = composing(model);
    const id_mark = overlay.idCursor();
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        overlay.delete(model.editBase(), row) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and retryEmptyStage(model, was_empty, composing_before, id_mark)) continue;
            return failure(err);
        };
        return ok;
    }
}
pub export fn slopifc_wasm_edit_commit(handle: u32, out_revision: *align(1) u64) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u64, out_revision, "invalid revision output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const summary = model.commitTransaction() catch |err| {
        if (err == error.OutOfMemory) model.reclaimAbortedScratch();
        return typedFailure(model, err);
    };
    out_revision.* = summary.revision;
    return ok;
}

/// Borrowed entity type text is valid until the next begin or model close.
pub const DeleteReferrer = extern struct {
    entity: u64,
    target: u64,
    attribute: u32,
    count: u32,
    total: u32,
    reserved: u32 = 0,
    entity_type: types.Span,
};
comptime {
    std.debug.assert(@sizeOf(DeleteReferrer) == 40);
    std.debug.assert(@offsetOf(DeleteReferrer, "entity_type") == 32);
}

/// Version 1 guards all forward transactions that delete records, including helpers.
pub export fn slopifc_wasm_edit_guarded_delete_version() u32 {
    return 1;
}

pub export fn slopifc_wasm_edit_delete_referrer(handle: u32, index: u32, out: *align(1) DeleteReferrer) i32 {
    if (mem.validateOutput(DeleteReferrer, out, "invalid delete referrer output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const overlay = model.overlay orelse return mem.fail(.invalid_state, "no delete refusal", .{});
    const detail = overlay.last_delete_refusal orelse return inverseDeleteReferrer(model, overlay, index, out);
    const referrers = detail.referrers();
    if (index >= referrers.len) return mem.fail(.range, "delete referrer index out of range", .{});
    const referrer = referrers[index];
    const name = if (types.is_wasm) referrer.entity_type else blk: {
        // As in type_name, native ABI tests use offsets into the simulated heap.
        const text = model.text_buf[0..referrer.entity_type.len];
        @memcpy(text, referrer.entity_type);
        break :blk text;
    };
    out.* = .{
        .entity = referrer.entity,
        .target = referrer.target,
        .attribute = referrer.attribute orelse std.math.maxInt(u32),
        .count = @intCast(referrers.len),
        .total = detail.total,
        .entity_type = types.Span.of(name),
    };
    return ok;
}

fn inverseDeleteReferrer(model: *Model, overlay: *const edit.EditOverlay, index: u32, out: *align(1) DeleteReferrer) i32 {
    var total: u32 = 0;
    var selected: ?@import("../edit/checks.zig").RequiredInverse = null;
    for (overlay.last_required_inverses) |inverse| {
        if (inverse.blocking_holder == null) continue;
        if (total == index) selected = inverse;
        total += 1;
    }
    const inverse = selected orelse return mem.fail(.invalid_state, "no blocking referrer", .{});
    const holder = inverse.blocking_holder.?;
    const row = model.indexOfExpressId(holder);
    const kind = if (row == types.unresolved_entity_index) edit.unknown_type else model.typeIdAt(row);
    const entity_type = if (kind == edit.unknown_type) "Unknown" else model.schema.entityName(kind);
    const name = if (types.is_wasm) entity_type else blk: {
        const text = model.text_buf[0..entity_type.len];
        @memcpy(text, entity_type);
        break :blk text;
    };
    out.* = .{ .entity = holder, .target = inverse.entity, .attribute = std.math.maxInt(u32), .count = @min(total, 64), .total = total, .entity_type = types.Span.of(name) };
    return ok;
}
pub export fn slopifc_wasm_edit_undo(handle: u32, out_revision: *align(1) u64) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u64, out_revision, "invalid revision output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const summary = model.undo() catch |err| blk: {
        if (err == error.OutOfMemory and model.reclaimReferenceIndexForOom()) {
            break :blk model.undo() catch |retry_err| return failure(retry_err);
        }
        return failure(err);
    };
    out_revision.* = summary.revision;
    return ok;
}
pub export fn slopifc_wasm_edit_redo(handle: u32, out_revision: *align(1) u64) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u64, out_revision, "invalid revision output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const summary = model.redo() catch |err| blk: {
        if (err == error.OutOfMemory and model.reclaimReferenceIndexForOom()) {
            break :blk model.redo() catch |retry_err| return failure(retry_err);
        }
        return failure(err);
    };
    out_revision.* = summary.revision;
    return ok;
}
pub export fn slopifc_wasm_edit_revision(handle: u32, out_revision: *align(1) u64) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u64, out_revision, "invalid revision output")) |s| return s;
    const model = switch (models.requireModel(handle, types.readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    out_revision.* = if (model.overlay) |o| o.revision else 0;
    return ok;
}
/// The host supplies the declared Memory maximum, which WASM cannot inspect.
/// Must be configured before edits. Zero defaults to the conservative package cap.
pub export fn slopifc_wasm_edit_memory_limit(pages: u32) i32 {
    edit_memory.last_request = 0;
    if (pages == 0 or pages > 65536) return mem.fail(.invalid_argument, "invalid edit memory page limit", .{});
    edit_memory.setMaximumPages(pages);
    return ok;
}
pub export fn slopifc_wasm_edit_clear_history_preflight(handle: u32, out: *align(1) edit.EditOverlay.ClearPreflight) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(edit.EditOverlay.ClearPreflight, out, "invalid clear preflight output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (model.batch_iterator != null) return mem.fail(.invalid_state, "clear requires no geometry iterator", .{});
    // A cached pin head of an older revision would keep history chunks.
    if (model.edit_abi) |state| if (state.live_drop_stale) |drop| drop(state, model);
    out.* = if (model.overlay) |overlay| blk: {
        const first = overlay.canClearHistory(edit_memory.availableBytes()) catch |err| return failure(err);
        if (first.fits == 0 and model.reclaimReferenceIndexForOom()) {
            break :blk overlay.canClearHistory(edit_memory.availableBytes()) catch |err| return failure(err);
        }
        break :blk first;
    } else .{ .available_bytes = edit_memory.availableBytes() };
    return ok;
}
pub export fn slopifc_wasm_edit_clear_history(handle: u32, out_revision: *align(1) u64) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u64, out_revision, "invalid clear revision output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (model.batch_iterator != null) return mem.fail(.invalid_state, "clear requires no geometry iterator", .{});
    // A cached pin head of an older revision would keep history chunks.
    if (model.edit_abi) |state| if (state.live_drop_stale) |drop| drop(state, model);
    if (models.open_generation == std.math.maxInt(u32) - 1) return mem.fail(.range, "value cursor generation exhausted", .{});
    if (model.overlay) |overlay| {
        var preflight = overlay.canClearHistory(edit_memory.availableBytes()) catch |err| return failure(err);
        if (preflight.fits == 0 and model.reclaimReferenceIndexForOom()) {
            preflight = overlay.canClearHistory(edit_memory.availableBytes()) catch |err| return failure(err);
        }
        if (preflight.fits == 0) return mem.fail(.out_of_memory, "edit: ClearHistoryHeadroom; needed {d} bytes; available {d} bytes; no growth attempted", .{ preflight.needed_bytes, preflight.available_bytes });
        const summary = overlay.clearHistory(edit_memory.availableBytes()) catch |err| blk: {
            if ((err == error.OutOfMemory or err == error.ClearHistoryHeadroom) and model.reclaimReferenceIndexForOom()) {
                break :blk overlay.clearHistory(edit_memory.availableBytes()) catch |retry_err| return failure(retry_err);
            }
            return failure(err);
        };
        // The previous summary borrows log IDs that clear just freed.
        if (model.edit_abi) |state| state.summary = summary;
        out_revision.* = summary.revision;
    } else {
        model.base_storage_generation += 1;
        out_revision.* = 0;
    }
    // A successful clear is a reader lifetime boundary, including on a model
    // that has never allocated an overlay.
    if (model.edit_abi) |state| {
        if (state.pull_save) |*save| save.invalidateStorage();
        state.views.points.clearHistory(@import("view_state.zig").edit_allocator);
    }
    models.open_generation += 1;
    return ok;
}
pub export fn slopifc_wasm_edit_dirty(handle: u32, out_dirty: *align(1) u32) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u32, out_dirty, "invalid dirty output")) |s| return s;
    const model = switch (models.requireModel(handle, types.readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    out_dirty.* = @intFromBool(if (model.overlay) |o| o.dirty() else false);
    return ok;
}
/// Null/zero is a size query. A nonzero capacity must fit all touched IDs.
pub export fn slopifc_wasm_edit_summary(handle: u32, ids: ?[*]align(1) u64, capacity: u32, out: *align(1) types.EditSummary) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(types.EditSummary, out, "invalid change summary output")) |s| return s;
    const model = switch (models.requireModel(handle, types.readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const summary = if (model.edit_abi) |state| state.summary else @import("edit_state.zig").empty_summary;
    out.* = .{
        .revision = summary.revision,
        .touched_count = @intCast(summary.touched_ids.len),
        .flags = @as(u32, @intFromBool(summary.relationship_records_changed)) |
            (@as(u32, @intFromBool(summary.geometry_affecting_changed)) << 1) |
            (@as(u32, @intFromBool(summary.created_range != null)) << 2),
    };
    if (capacity == 0 and ids == null) return ok;
    const ptr = ids orelse return mem.fail(.invalid_argument, "null touched IDs buffer", .{});
    if (mem.misaligned(u64, ptr) or !mem.validSlice(u64, ptr, capacity)) return mem.fail(.invalid_argument, "invalid touched IDs buffer", .{});
    if (capacity < summary.touched_ids.len) return mem.fail(.range, "touched IDs capacity {d}; need {d}", .{ capacity, summary.touched_ids.len });
    @memcpy(ptr[0..summary.touched_ids.len], summary.touched_ids);
    return ok;
}

/// A bulk change has no per-row journal. The same range is reported on
/// commit, undo and redo. Ordinary transactions return zero.
pub export fn slopifc_wasm_edit_summary_range(handle: u32, first: *align(1) u64, count: *align(1) u32) i32 {
    if (mem.misaligned(u64, first) or mem.misaligned(u32, count)) return mem.fail(.invalid_argument, "invalid change summary output", .{});
    const model = switch (models.requireModel(handle, types.readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const range = if (model.edit_abi) |state| state.summary.created_range else null;
    first.* = if (range) |r| r.first else 0;
    count.* = if (range) |r| r.count else 0;
    return ok;
}
pub export fn slopifc_wasm_edit_save_buffered(handle: u32, out: *align(1) types.Span, out_token: *align(1) u32) i32 {
    return bufferedSave(handle, 0, out, out_token);
}
/// A buffered save bound to a nonzero host issuer (M7 C2). Its token is
/// acknowledged and released only by mark_saved_owned / save_release_owned
/// with the same issuer: another instance's token number can equal it.
pub export fn slopifc_wasm_edit_save_buffered_owned(handle: u32, owner: u64, out: *align(1) types.Span, out_token: *align(1) u32) i32 {
    if (owner == 0) return mem.fail(.invalid_argument, "buffered save owner must be nonzero", .{});
    return bufferedSave(handle, owner, out, out_token);
}
fn bufferedSave(handle: u32, owner: u64, out: *align(1) types.Span, out_token: *align(1) u32) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(types.Span, out, "invalid save output")) |s| return s;
    if (mem.validateOutput(u32, out_token, "invalid save token output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    ensureState(model) catch |err| return failure(err);
    const id = saveId() catch |err| return failure(err);
    const result = writer.bufferedPinned(allocator, model.editBase(), &model.overlay) catch |err| return failure(err);
    const state = model.edit_abi.?;
    if (state.buffered_save) |old| allocator.free(old.data.bytes);
    state.buffered_save = .{ .data = result, .id = id, .owner = owner, .storage = model.storageGeneration() };
    out.* = types.Span.of(result.bytes);
    out_token.* = id;
    return ok;
}
/// Borrowed until the next diff or model disposal. Host must copy the wire.
pub export fn slopifc_wasm_edit_diff(handle: u32, baseline: u32, out: *align(1) types.Span) i32 {
    if (mem.validateOutput(types.Span, out, "invalid diff output")) |s| return s;
    if (baseline > 1) return mem.fail(.invalid_argument, "diff baseline must be original (0) or saved (1)", .{});
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    ensureState(model) catch |err| return failure(err);
    const bytes = @import("../edit/diff.zig").encode(allocator, model.editBase(), model.overlay, @fromBackingInt(@intCast(baseline))) catch |err| return failure(err);
    if (model.edit_abi.?.diff_bytes) |old| allocator.free(old);
    model.edit_abi.?.diff_bytes = bytes;
    out.* = types.Span.of(bytes);
    return ok;
}

/// Preflight preparation before any host-provided configuration is applied.
pub export fn slopifc_wasm_edit_require_base(handle: u32) i32 {
    const model = switch (models.requireBaseModel(handle, &.{.open})) {
        .status => |status| return status,
        .model => |value| value,
    };
    // prepare() seals the model, after which an unsaved header stamp could no
    // longer be saved or undone. Refuse until it is saved or undone.
    if (model.overlay) |overlay| {
        if (overlay.headerChanged(model.editBase(), overlay.saved_header)) {
            return mem.fail(.invalid_state, "operation requires the immutable base; an edit overlay exists", .{});
        }
    }
    return ok;
}

/// Indexed current ownership: property->sets, set->owners, type->products,
/// product->property relationships, product->types, all referrers. ID zero primes the index.
pub export fn slopifc_wasm_edit_references(handle: u32, id: u64, kind: u32, out: *align(1) types.Span) i32 {
    if (mem.validateOutput(types.Span, out, "invalid references output")) |s| return s;
    if (kind > 5) return mem.fail(.invalid_argument, "invalid reference kind", .{});
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    ensureState(model) catch |err| return failure(err);
    if (model.overlay == null) {
        model.beginTransaction(overlay_allocator) catch |err| return failure(err);
        model.abortTransaction();
    }
    const state = model.edit_abi.?;
    var temporary = std.heap.ArenaAllocator.init(allocator);
    defer temporary.deinit();
    if (kind != 5 and state.visibility == null) {
        if (state.property_names == null) state.property_names = properties.PropertyNames.init(overlay_allocator, model.editBase()) catch |err| return failure(err);
        state.visibility = properties.VisibilityCache.init(overlay_allocator);
        state.visibility.?.prepare(model.overlay.?, model.editBase(), &state.property_names.?, temporary.allocator()) catch |err| return failure(err);
    }
    const ids = properties.referenceOwners(model.overlay.?, model.editBase(), id, kind, temporary.allocator()) catch |err| return failure(err);
    const bytes = allocator.alloc(u8, ids.len * 8) catch |err| return failure(err);
    for (ids, 0..) |value, i| std.mem.writeInt(u64, bytes[i * 8 ..][0..8], value, .little);
    if (state.diff_bytes) |old| allocator.free(old);
    state.diff_bytes = bytes;
    out.* = types.Span.of(bytes);
    return ok;
}
pub export fn slopifc_wasm_edit_visible_users(handle: u32, set: u64, property: u64, out: *align(1) types.Span) i32 {
    var prime: types.Span = undefined;
    const status = slopifc_wasm_edit_references(handle, 0, 0, &prime);
    if (status != ok) return status;
    if (mem.validateOutput(types.Span, out, "invalid visible users output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (model.overlay.?.pending != null) return failure(error.TransactionActive);
    if (model.edit_abi.?.visibility == null) model.edit_abi.?.visibility = properties.VisibilityCache.init(overlay_allocator);
    var temporary = std.heap.ArenaAllocator.init(allocator);
    defer temporary.deinit();
    const ids = properties.visibleProducts(model.overlay.?, model.editBase(), &model.edit_abi.?.property_names.?, &model.edit_abi.?.visibility.?, set, property, temporary.allocator()) catch |err| return failure(err);
    const bytes = allocator.alloc(u8, ids.len * 8) catch |err| return failure(err);
    for (ids, 0..) |id, i| std.mem.writeInt(u64, bytes[i * 8 ..][0..8], id, .little);
    if (model.edit_abi.?.diff_bytes) |old| allocator.free(old);
    model.edit_abi.?.diff_bytes = bytes;
    out.* = types.Span.of(bytes);
    return ok;
}
pub export fn slopifc_wasm_edit_mark_saved(handle: u32, token: u32) i32 {
    return markSavedBy(handle, token, 0);
}
/// mark_saved by the buffered save's issuer. Owner 0 means an unowned
/// buffered save (`save_buffered`), as mark_saved does.
pub export fn slopifc_wasm_edit_mark_saved_owned(handle: u32, token: u32, owner: u64) i32 {
    return markSavedBy(handle, token, owner);
}
fn ownedBuffered(model: *Model, token: u32, owner: u64) ?*BufferedSave {
    const state = model.edit_abi orelse return null;
    const save = if (state.buffered_save) |*save| save else return null;
    return if (save.id == token and save.owner == owner) save else null;
}
fn markSavedBy(handle: u32, token: u32, owner: u64) i32 {
    edit_memory.last_request = 0;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const save = ownedBuffered(model, token, owner) orelse return mem.fail(.invalid_argument, "invalid buffered save token", .{});
    if (save.storage != model.storageGeneration()) return failure(error.StorageChanged);
    if (save.acknowledged) {
        save.data.token.check() catch |err| return failure(err);
        return ok;
    }
    const generation = model.edit_abi.?.views.points.nextSaveGeneration() catch |err| return failure(err);
    writer.markSaved(save.data.token) catch |err| return failure(err);
    save.acknowledged = true;
    view_exports.captureSaved(model, generation);
    return ok;
}
pub export fn slopifc_wasm_edit_save_begin(handle: u32, chunk_size: u32, out_token: *align(1) u32) i32 {
    return beginPull(handle, chunk_size, 0, out_token);
}
/// A pull save bound to a host issuer (M7 C2). Token numbers are per
/// instance, so two instances can issue the same one; save_state answers
/// `foreign` when the issuer named with a token is not this pull's.
pub export fn slopifc_wasm_edit_save_begin_owned(handle: u32, chunk_size: u32, owner: u64, out_token: *align(1) u32) i32 {
    if (owner == 0) return mem.fail(.invalid_argument, "pull save owner must be nonzero", .{});
    return beginPull(handle, chunk_size, owner, out_token);
}
fn beginPull(handle: u32, chunk_size: u32, owner: u64, out_token: *align(1) u32) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u32, out_token, "invalid save token output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    ensureState(model) catch |err| return failure(err);
    const id = saveId() catch |err| return failure(err);
    const save_allocator = if (model.overlay != null and model.overlay.?.bulk_batches.items.len != 0)
        edit_memory.exactAllocator(allocator)
    else
        allocator;
    const result = writer.Pull.initPinned(save_allocator, model.editBase(), &model.overlay, chunk_size) catch |err| return failure(err);
    if (model.edit_abi.?.pull_save) |*old| old.deinit();
    model.edit_abi.?.pull_save = result;
    model.edit_abi.?.pull_save_id = id;
    model.edit_abi.?.pull_save_owner = owner;
    out_token.* = id;
    return ok;
}
fn pull(model: *Model, token: u32) !*writer.Pull {
    if (model.edit_abi == null or token == 0 or token != model.edit_abi.?.pull_save_id) return error.InvalidSaveToken;
    if (model.edit_abi.?.pull_save) |*save| return save;
    return error.InvalidSaveToken;
}
/// The pull this token and issuer name (M7 C2). Token numbers are per
/// instance, so another instance's token can equal this pull's id: every
/// call that acts on a pull names its issuer, and a mismatch is an invalid
/// token. The unowned exports pass 0, so they act only on an unowned pull
/// (`save_begin`), never on one begun with `save_begin_owned`.
fn ownedPull(model: *Model, token: u32, owner: u64) !*writer.Pull {
    const save = try pull(model, token);
    if (owner != model.edit_abi.?.pull_save_owner) return error.InvalidSaveToken;
    return save;
}
fn editingModel(handle: u32) union(enum) { status: i32, model: *Model } {
    return switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| .{ .status = s },
        .model => |m| .{ .model = m },
    };
}
pub export fn slopifc_wasm_edit_save_chunk(handle: u32, token: u32, out: *align(1) types.Span) i32 {
    return saveChunk(handle, token, 0, out);
}
/// save_chunk by the pull's issuer. Owner 0 means an unowned (save_begin) pull.
pub export fn slopifc_wasm_edit_save_chunk_owned(handle: u32, token: u32, owner: u64, out: *align(1) types.Span) i32 {
    return saveChunk(handle, token, owner, out);
}
fn saveChunk(handle: u32, token: u32, owner: u64, out: *align(1) types.Span) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(types.Span, out, "invalid save chunk output")) |s| return s;
    const model = switch (editingModel(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const save = ownedPull(model, token, owner) catch |err| return failure(err);
    // Nonempty saves acknowledge when their last chunk is accepted.
    const generation = if (save.status == .ready and save.layout.length == 0)
        model.edit_abi.?.views.points.nextSaveGeneration() catch |err| return failure(err)
    else
        null;
    const chunk = save.next() catch |err| return failure(err);
    if (generation) |value| view_exports.captureSaved(model, value);
    out.* = types.Span.of(chunk orelse &.{});
    return ok;
}
pub export fn slopifc_wasm_edit_save_accept(handle: u32, token: u32) i32 {
    return saveAccept(handle, token, 0);
}
/// save_accept by the pull's issuer. Owner 0 means an unowned (save_begin) pull.
pub export fn slopifc_wasm_edit_save_accept_owned(handle: u32, token: u32, owner: u64) i32 {
    return saveAccept(handle, token, owner);
}
fn saveAccept(handle: u32, token: u32, owner: u64) i32 {
    edit_memory.last_request = 0;
    const model = switch (editingModel(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const save = ownedPull(model, token, owner) catch |err| return failure(err);
    const generation = if (save.status == .pending and save.delivered == save.layout.length)
        model.edit_abi.?.views.points.nextSaveGeneration() catch |err| return failure(err)
    else
        null;
    save.accept() catch |err| return failure(err);
    if (generation) |value| view_exports.captureSaved(model, value);
    return ok;
}
/// Every byte a pull save delivers, fixed when it began (M7 C2). A host that
/// knows the total holds the final acceptance, which acknowledges the save,
/// until its destination has closed. `owner` is the pull's issuer (0 for an
/// unowned pull).
pub export fn slopifc_wasm_edit_save_length(handle: u32, token: u32, owner: u64, out_length: *align(1) u64) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u64, out_length, "invalid save length output")) |s| return s;
    const model = switch (editingModel(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const save = ownedPull(model, token, owner) catch |err| return failure(err);
    out_length.* = save.layout.length;
    return ok;
}
/// The state of this pull save, read without changing it (M7 C2):
/// 1 ready, 2 pending (a chunk awaits acceptance), 3 complete (the final
/// acceptance landed), 4 cancelled, 5 disposed, 6 failed (a newer revision or
/// storage change refused it), 7 foreign (the token number matches this
/// pull, but `owner` is not the issuer it began with: another instance's
/// token). A released or superseded token is invalid_argument.
pub export fn slopifc_wasm_edit_save_state(handle: u32, token: u32, owner: u64, out_state: *align(1) u32) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u32, out_state, "invalid save state output")) |s| return s;
    const model = switch (editingModel(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const save = pull(model, token) catch |err| return failure(err);
    out_state.* = if (owner != model.edit_abi.?.pull_save_owner) 7 else @backingInt(save.state());
    return ok;
}
pub export fn slopifc_wasm_edit_save_cancel(handle: u32, token: u32) i32 {
    return saveCancel(handle, token, 0);
}
/// save_cancel by the pull's issuer. Owner 0 means an unowned (save_begin) pull.
pub export fn slopifc_wasm_edit_save_cancel_owned(handle: u32, token: u32, owner: u64) i32 {
    return saveCancel(handle, token, owner);
}
fn saveCancel(handle: u32, token: u32, owner: u64) i32 {
    edit_memory.last_request = 0;
    const model = switch (editingModel(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const save = ownedPull(model, token, owner) catch |err| return failure(err);
    save.cancel();
    return ok;
}
/// Release an unowned buffered save or an unowned pull (issuer 0). A save
/// begun with an issuer is released only by save_release_owned.
pub export fn slopifc_wasm_edit_save_release(handle: u32, token: u32) i32 {
    return releaseSave(handle, token, 0);
}
/// Release the buffered save or pull this token names, by its issuer. Owner
/// 0 means an unowned save (`save_buffered` / `save_begin`). Another issuer's
/// token is invalid and releases nothing.
pub export fn slopifc_wasm_edit_save_release_owned(handle: u32, token: u32, owner: u64) i32 {
    return releaseSave(handle, token, owner);
}
fn releaseSave(handle: u32, token: u32, owner: u64) i32 {
    edit_memory.last_request = 0;
    const model = switch (editingModel(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    // Buffered and pull ids come from one counter, so a token names at most one.
    if (ownedBuffered(model, token, owner)) |save| {
        allocator.free(save.data.bytes);
        model.edit_abi.?.buffered_save = null;
        return ok;
    }
    return releasePull(model, token, owner);
}
fn releasePull(model: *Model, token: u32, owner: u64) i32 {
    const save = ownedPull(model, token, owner) catch |err| return failure(err);
    save.deinit();
    model.edit_abi.?.pull_save = null;
    model.edit_abi.?.pull_save_id = 0;
    model.edit_abi.?.pull_save_owner = 0;
    return ok;
}

// Property helper wire v1 uses the existing compact Value codec. Helpers own
// their transaction; reject an active raw transaction before staging anything.
const properties = @import("../edit/properties.zig");
fn list(value: values.Value) ![]const values.Value {
    return if (value == .list) value.list else error.InvalidPropertyRequest;
}
fn reference(value: values.Value) !u64 {
    return if (value == .ref) value.ref else error.InvalidPropertyRequest;
}
fn productIds(a: std.mem.Allocator, value: values.Value) ![]const u64 {
    const input = try list(value);
    const ids = try a.alloc(u64, input.len);
    for (input, ids) |item, *id| id.* = try reference(item);
    return ids;
}
fn ownerHistory(value: values.Value) !properties.OwnerHistory {
    return switch (value) {
        .omitted => .omitted,
        .ref => |id| .{ .existing = id },
        .list => |items| blk: {
            if (items.len != 3 or items[2] != .integer) return error.InvalidPropertyRequest;
            break :blk .{ .create_or_reuse = .{ .user = try reference(items[0]), .application = try reference(items[1]), .timestamp = items[2].integer } };
        },
        else => error.InvalidPropertyRequest,
    };
}
/// Exact source request context; cleared before batch-wide flush/commit work.
const requests = @import("../edit/helper_requests.zig");
pub const HelperFailure = requests.Failure;
pub noinline fn insufficientEntropy(required: usize, context: HelperFailure) i32 {
    return mem.fail(.invalid_argument, "property helper: InsufficientEntropy; need at least {d} random bytes; request_index {any}; property_id {any}; property_set_id {any}", .{
        required, context.request_index, context.property, context.property_set,
    });
}
pub fn propertyFailure(model: *Model, err: anyerror, context: HelperFailure) i32 {
    const last = if (model.overlay) |overlay| overlay.last_write_failure else null;
    const detail = if (last) |d| if (err == error.WriteCheckFailed or (if (d.cause) |cause| cause == err else false)) last else null else null;
    const entity = if (detail) |d| @as(?u64, d.entity) else if (err == error.ExpectedTypedPropertyValue or err == error.PropertyNotInSet) context.property else null;
    const expected = if (detail) |d| d.expected_kind else null;
    const property_target = entity != null and entity == context.property and
        (if (detail) |d| d.attribute != null and d.expected_type == null else err == error.ExpectedTypedPropertyValue);
    const received = if (detail) |*d| d.receivedKindText() orelse (if (property_target) context.received_kind else null) else if (property_target) context.received_kind else null;
    // Compact, bounded diagnostics fit the shared 512-byte last-error buffer.
    // The host never needs to reconstruct which request or entity failed.
    return mem.fail(if (err == error.UnknownEntity or err == error.InactiveEntity) .invalid_argument else failureStatus(err), "edit: {s}{s}; request_index {any}; entity #{any}; property_id {any}; property_set_id {any}; attribute {any}; attribute_name {s}; expected_type {s}; entity_type {s}; expected_kind {s}; received_kind {s}; reference {any}; requested bytes: {d}", .{
        if (err == error.WriteCheckFailed) "WriteCheckFailed: " else "",
        if (err == error.WriteCheckFailed and detail != null) @tagName(detail.?.reason) else @errorName(err),
        context.request_index,
        entity,
        context.property,
        context.property_set,
        if (detail) |d| d.attribute else if (property_target) @as(?u32, 2) else null,
        if (detail) |d| d.attribute_name orelse "unknown" else if (property_target) "NominalValue" else "unknown",
        if (detail) |d| d.expected_type orelse "unknown" else "unknown",
        if (detail) |d| d.entity_type orelse "unknown" else "unknown",
        diagnosticKind(expected orelse if (err == error.ExpectedTypedPropertyValue) "typed scalar or omitted" else null),
        diagnosticKind(received),
        if (detail) |d| d.referenced_id else @as(?u64, null),
        edit_memory.last_request,
    });
}
fn helperRequest(model: *Model, operation: u32, decoded: values.Value, entropy_required: *usize, context: *HelperFailure, output: ?[]align(1) properties.ValueRoute) !u64 {
    try ensureState(model);
    const id_mark: edit.EditOverlay.IdCursor = if (model.overlay) |o| o.idCursor() else .{ .next = 0, .first = null, .exhausted = false };
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        return helperRequestImpl(model, operation, decoded, entropy_required, context, output) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.reclaimReferenceIndexForOom()) {
                if (model.overlay) |o| o.restoreIdCursor(id_mark);
                context.* = .{};
                entropy_required.* = 0;
                continue;
            }
            return err;
        };
    }
}
fn helperRequestImpl(model: *Model, operation: u32, decoded: values.Value, entropy_required: *usize, context: *HelperFailure, output: ?[]align(1) properties.ValueRoute) !u64 {
    const input = try list(decoded);
    if (input.len < 2 or input[0] != .binary or input[0].binary.bit_length % 128 != 0) return error.InvalidPropertyRequest;
    try model.beginTransaction(overlay_allocator);
    errdefer model.abortTransaction();
    var scratch: std.heap.ArenaAllocator = .init(mem.abi_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var batch = try properties.Batch.init(model.overlay.?, model.editBase(), input[0].binary.data);
    defer batch.deinit();
    batch.collect_results = output != null;
    var routes: ?requests.Routes = if (output) |rows| .{ .rows = rows } else null;
    errdefer entropy_required.* = batch.entropy_used + 16;
    var result: u64 = 0;
    switch (operation) {
        0, 4 => {
            if (input.len != 5 or input[2] != .string) return error.InvalidPropertyRequest;
            const props_input = try list(input[3]);
            const props = try a.alloc(properties.Property, props_input.len);
            for (props_input, props) |item, *property| {
                const pair = try list(item);
                if (pair.len != 2 or pair[0] != .string) return error.InvalidPropertyRequest;
                property.* = .{ .name = pair[0].string, .value = pair[1] };
            }
            const history = try ownerHistory(input[4]);
            result = try requests.addSet(&batch, if (operation == 4) .quantity else .property, try productIds(a, input[1]), input[2].string, props, history, context);
        },
        1, 3 => {
            if (input.len != 2) return error.InvalidPropertyRequest;
            const edits = try list(input[1]);
            if (edits.len == 0) return error.InvalidPropertyRequest;
            for (edits, 0..) |item, request_index| {
                context.* = .{ .request_index = request_index };
                model.overlay.?.last_write_failure = null;
                const fields = try list(item);
                if ((fields.len < 5 or fields.len > 7) or fields[4] != .integer or fields[4].integer < 0 or fields[4].integer > 1) return error.InvalidPropertyRequest;
                if (fields.len == 7 and fields[6] != .string and fields[6] != .omitted) return error.InvalidPropertyRequest;
                context.property_set = try reference(fields[1]);
                context.property = if (fields[2] == .string) null else try reference(fields[2]);
                context.received_kind = @tagName(fields[3]);
                const selected = try productIds(a, fields[0]);
                result = try requests.editValue(&batch, .{
                    .products = selected,
                    .set = context.property_set.?,
                    .property = context.property orelse 0,
                    .create_name = if (fields[2] == .string) fields[2].string else null,
                    .value = fields[3],
                    .shared = fields[4].integer == 1,
                    .owner_history = if (fields.len >= 6) try ownerHistory(fields[5]) else .omitted,
                    .value_type = if (fields.len == 7 and fields[6] == .string) fields[6].string else null,
                }, if (routes) |*r| r else null, context, a);
            }
        },
        2 => {
            if (input.len != 2) return error.InvalidPropertyRequest;
            const changes = try list(input[1]);
            if (changes.len == 0) return error.InvalidPropertyRequest;
            for (changes, 0..) |item, request_index| {
                context.* = .{ .request_index = request_index };
                model.overlay.?.last_write_failure = null;
                const fields = try list(item);
                if (fields.len != 3) return error.InvalidPropertyRequest;
                result = try reference(fields[0]);
                try batch.updateMembership(result, try productIds(a, fields[1]), try productIds(a, fields[2]));
            }
        },
        else => return error.InvalidPropertyRequest,
    }
    try requests.finish(&batch, if (routes) |*r| r else null, context);
    _ = try model.commitTransaction();
    return result;
}
pub export fn slopifc_wasm_edit_properties(handle: u32, operation: u32, version: u32, ptr: [*]const u8, len: u32, out_id: *align(1) u64) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u64, out_id, "invalid property helper output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (model.batch_iterator != null) return mem.fail(.invalid_state, "property helper requires no geometry iterator", .{});
    if (version != 1) return mem.fail(.abi_version, "property helper version must be 1", .{});
    if (len == 0 or !mem.validSlice(u8, ptr, len)) return mem.fail(.invalid_argument, "invalid property helper input", .{});
    if (model.overlay != null and model.overlay.?.pending != null) return mem.fail(.invalid_state, "property helper requires its own transaction", .{});
    var output: ?[]align(1) properties.ValueRoute = null;
    var revision_out: ?*align(1) u64 = null;
    if (operation == 3) {
        const capacity = std.math.cast(u32, out_id.*) orelse return mem.fail(.invalid_argument, "invalid route result capacity", .{});
        const address = @intFromPtr(out_id);
        const byte_length = std.math.mul(usize, capacity, @sizeOf(properties.ValueRoute)) catch return mem.fail(.invalid_argument, "route result size overflow", .{});
        const total = std.math.cast(u32, std.math.add(usize, 16, byte_length) catch return mem.fail(.invalid_argument, "route result size overflow", .{})) orelse return mem.fail(.invalid_argument, "route result size overflow", .{});
        const buffer: [*]u8 = @ptrFromInt(address);
        if (!mem.validSlice(u8, buffer, total)) return mem.fail(.invalid_argument, "invalid route result buffer", .{});
        const end: u64 = @as(u64, address) + total;
        if (address < @as(u64, @intFromPtr(ptr)) + len and @intFromPtr(ptr) < end) return mem.fail(.invalid_argument, "route output overlaps input", .{});
        const rows: [*]align(1) properties.ValueRoute = @ptrFromInt(address + 16);
        output = rows[0..capacity];
        revision_out = @ptrFromInt(address + 8);
    }
    var decoded = values.decode(mem.abi_allocator, ptr[0..len]) catch |err| blk: {
        if (err == error.OutOfMemory and model.reclaimReferenceIndexForOom()) {
            break :blk values.decode(mem.abi_allocator, ptr[0..len]) catch |retry_err| return failure(retry_err);
        }
        return failure(err);
    };
    defer decoded.deinit();
    var entropy_required: usize = 0;
    var context: HelperFailure = .{};
    out_id.* = helperRequest(model, operation, decoded.value, &entropy_required, &context, output) catch |err| {
        if (err == error.EntityReferenced) return typedFailure(model, err);
        if (err == error.InsufficientEntropy) return insufficientEntropy(entropy_required, context);
        if (context.request_index != null or (model.overlay != null and model.overlay.?.last_write_failure != null)) return propertyFailure(model, err, context);
        if (err == error.WriteCheckFailed) return typedFailure(model, err);
        return failure(err);
    };
    if (revision_out) |out| out.* = model.overlay.?.revision;
    return ok;
}
pub export fn slopifc_wasm_edit_global_id(ptr: [*]const u8, len: u32, out: [*]u8) i32 {
    edit_memory.last_request = 0;
    if (len != 16 or !mem.validSlice(u8, ptr, len) or !mem.validSlice(u8, out, 22)) return mem.fail(.invalid_argument, "GlobalId requires 16 random bytes and 22 output bytes", .{});
    out[0..22].* = properties.globalId(ptr[0..16].*);
    return ok;
}

/// Dense index of the record with GlobalId `guid`, by the native rule
/// (`find_element_by_guid`): only GlobalId-carrying types count, a query
/// that is not 22 bytes never matches, and of duplicates the last record in
/// STEP output order wins, as on save and reopen. Edited and unedited
/// models share the reader's `findRootGuid`. Writes the unresolved index
/// when nothing matches.
///
/// `slopifc_wasm_entity_index_for_guid` keeps its original contract, the
/// first record whose attribute 0 is the string, for raw ABI callers and
/// the read guard. The SDK's GUID lookups use this export.
pub export fn slopifc_wasm_edit_entity_index_for_global_id(handle: u32, ptr: [*]const u8, len: u32, out: *align(1) u32) i32 {
    if (mem.validateOutput(u32, out, "out is not 4-byte aligned")) |status| return status;
    const model = switch (models.requireRawModel(handle, types.readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    out.* = types.unresolved_entity_index;
    const guid = mem.borrowed(ptr, len) orelse return mem.fail(.invalid_argument, "the guid span is empty", .{});
    // Opaque types have no known GlobalId attribute. Match the SDK's
    // attribute-based index even on the first, uncached lookup.
    if (model.schema.bound == null) return ok;
    if (model.findRootGuid(guid)) |row| out.* = row;
    return ok;
}

/// Optional eager preparation. cap_bytes=0 means no host cap. No overlay is
/// attached, and immutable reads continue through their unchanged path.
pub export fn slopifc_wasm_edit_prepare(handle: u32, cap_bytes: u64) i32 {
    edit_memory.last_request = 0;
    models.installOomReclaimer();
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (model.batch_iterator != null) return failure(error.InvalidState);
    if (model.overlay) |o| {
        if (o.reference_index != null) return ok;
    } else if (model.edit_abi) |state| {
        if (state.prepared_index) |prepared| if (prepared.index != null) return ok;
    }
    const cap = if (cap_bytes == 0) std.math.maxInt(u64) else cap_bytes;
    if (model.edit_abi == null) {
        var empty: @import("../edit/arena.zig").Arena = .{ .allocator = overlay_allocator };
        const pool = if (model.overlay) |o| &o.arena else &empty;
        edit.reference.Index.checkBudget(pool, model.editBase(), cap) catch |err| return failure(err);
    }
    ensureState(model) catch |err| return failure(err);
    if (model.overlay) |o| {
        o.prepareReferenceIndex(model.editBase(), cap) catch |err| {
            _ = edit_memory.reclaimUnusedPages();
            return failure(err);
        };
    } else {
        const state = model.edit_abi.?;
        if (state.prepared_index == null) state.prepared_index = .{ .arena = .{ .allocator = overlay_allocator } };
        const prepared = &state.prepared_index.?;
        if (prepared.index == null) {
            prepared.index = edit.reference.Index.build(overlay_allocator, &prepared.arena, model.editBase(), cap) catch |err| {
                prepared.arena.reclaimFreeIndexRuns();
                _ = edit_memory.reclaimUnusedPages();
                return failure(err);
            };
        }
        prepared.scan_mode = false;
        prepared.retry_after_clear = false;
    }
    return ok;
}
pub export fn slopifc_wasm_edit_index_info(handle: u32, out: *align(1) edit.reference.Info) i32 {
    if (mem.validateOutput(edit.reference.Info, out, "invalid reference index info output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    out.* = .{};
    if (model.overlay) |o| {
        out.* = o.referenceInfo();
    } else if (model.edit_abi) |state| {
        if (state.prepared_index) |*prepared| {
            if (prepared.index) |*index| out.* = index.stats(0);
            out.flags = prepared.flags();
        }
    }
    return ok;
}
/// Releases reference-index storage back to the page pool and switches helpers
/// to exact scan mode until an explicit prepare opts back in.
pub export fn slopifc_wasm_edit_index_release(handle: u32) i32 {
    edit_memory.last_request = 0;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    ensureState(model) catch |err| return failure(err);
    if (model.overlay) |o| {
        o.releaseReferenceIndex();
    } else if (model.edit_abi) |state| {
        if (state.prepared_index == null) state.prepared_index = .{ .arena = .{ .allocator = overlay_allocator } };
        if (state.prepared_index) |*prepared| prepared.release();
    }
    _ = edit_memory.reclaimUnusedPages();
    return ok;
}

/// command: 0 = inspect, 1 = explicit step, 2 = cancel a build in progress,
/// 3 = automatic step, 4 = release. A step processes at most `rows` base rows.
/// Budgets apply to explicit steps; automatic steps choose their own.
pub export fn slopifc_wasm_edit_delete_index_v1(handle: u32, command: u32, rows: u32, retained: u64, peak: u64, committed: u64, out: *align(1) edit.delete_index.Info) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(edit.delete_index.Info, out, "invalid delete index output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const stepping = command == 1 or command == 3;
    if (command > 4 or (stepping and rows == 0)) return mem.fail(.invalid_argument, "invalid delete index command", .{});
    if (stepping and model.batch_iterator != null) return failure(error.InvalidState);
    const scans = if (model.overlay) |o| o.delete_fallback_scans else 0;
    const slot: ?*?edit.delete_index.Cache = if (model.overlay) |o| &o.delete_cache else blk: {
        if (command != 0 and command != 2) ensureState(model) catch |err| return failure(err);
        break :blk if (model.edit_abi) |state| &state.prepared_delete_index else null;
    };
    if (slot) |cache_slot| {
        if (command != 0 and command != 2 and cache_slot.* == null) cache_slot.* = edit.delete_index.Cache.init(overlay_allocator);
        if (cache_slot.*) |*cache| switch (command) {
            1, 3 => {
                cache.step(model.editBase(), model.overlay, .{ .retained = retained, .requested_peak = peak, .committed = committed }, rows, command == 3, scans) catch |err| return failure(err);
                if (cache.index) |index| if (model.overlay) |o| {
                    if (o.highest_base_reference == null) o.highest_base_reference = index.highest;
                };
            },
            2 => cache.cancel(),
            4 => cache.release(),
            else => {},
        };
    }
    const count: u32 = @intCast(model.file.count());
    out.* = info: {
        if (slot) |cache_slot| if (cache_slot.*) |*cache| break :info cache.info(count, scans);
        const empty = edit.delete_index.Cache.init(overlay_allocator);
        break :info empty.info(count, scans);
    };
    return ok;
}
