//! Native edit helpers: property helpers, reference queries and index
//! preparation, guarded delete and safe-delete helpers. Each export follows
//! the TS SDK row of the same name; see docs/plans/ifc-write-edit-m5/bindings.md.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const edit = @import("edit/overlay.zig");
const checks = @import("edit/checks.zig");
const properties = @import("edit/properties.zig");
const requests = @import("edit/helper_requests.zig");
const safe = @import("edit/safe_delete.zig");
const delete_check = @import("edit/delete_check.zig");
const delete_index = @import("edit/delete_index.zig");
const named = @import("native_edit_named.zig");
const inspect = @import("native_edit_inspect.zig");
const values = edit.values;
const records = @import("parser/record_store.zig");
const a = session.a;
const Owner = session.Owner;
const Result = session.Result;
pub const Bytes = session.Bytes;
const Cancellation = session.Cancellation;
const Status = abi.Status;
const Error = abi.Error;
const Context = abi.Context;

/// Feature bits after the PR 1a/1b bits 0..6. Each capability has its own bit.
pub const feature_property_helpers: u64 = 1 << 7;
pub const feature_reference_queries: u64 = 1 << 8;
pub const feature_named_edits: u64 = 1 << 9;
pub const feature_inspection: u64 = 1 << 10;
pub const feature_guarded_delete: u64 = 1 << 11;
pub const feature_safe_delete: u64 = 1 << 12;
pub const feature_remove_products: u64 = 1 << 40;
pub const feature_surviving_part_ids: u64 = 1 << 42;
pub const feature_cascade_parts: u64 = 1 << 43;
pub const features = feature_property_helpers | feature_reference_queries | feature_named_edits |
    feature_inspection | feature_guarded_delete | feature_safe_delete | feature_remove_products | feature_surviving_part_ids | feature_cascade_parts;

// ---------------------------------------------------------------- options

/// One bit per concept across every helper option and request struct
/// (slopifc_native.h): 0 expected revision, 1 create, 2 random bytes,
/// 3 products, 4 convert, 5 value type, 6 dry run.
pub const flag_expected: u32 = 1 << 0;
pub const flag_random_bytes: u32 = 1 << 2;
pub const flag_dry_run: u32 = 1 << 6;

/// Shared helper options. A present `random_bytes` span replaces OS entropy,
/// even when empty; only an internally generated pool can refill.
pub const HelperOptions = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(HelperOptions),
    reserved: u64 = 0,
    flags: u32 = 0,
    reserved_flags: u32 = 0,
    expected_revision: u64 = 0,
    random_bytes: Bytes = .{},
    cancellation: ?*Cancellation = null,
};

pub const Settings = struct {
    expected: ?u64 = null,
    random: ?[]const u8 = null,
    dry_run: bool = false,
    cancellation: ?*Cancellation = null,
};

pub fn readSettings(input: ?*const HelperOptions, allowed: u32) !Settings {
    const options = input orelse return .{};
    if (options.abi_version != 1 or options.descriptor_size < @sizeOf(HelperOptions) or options.reserved != 0 or options.reserved_flags != 0) return error.InvalidArgument;
    if (options.flags & ~allowed != 0) return error.InvalidArgument;
    return .{
        .expected = if (options.flags & flag_expected != 0) options.expected_revision else null,
        .random = if (options.flags & flag_random_bytes != 0) try options.random_bytes.slice() else null,
        .dry_run = options.flags & flag_dry_run != 0,
        .cancellation = options.cancellation,
    };
}

pub const OwnerHistoryInput = extern struct {
    /// 0 omitted, 1 existing ID, 2 create or reuse for user/application.
    kind: u32 = 0,
    reserved: u32 = 0,
    id: u64 = 0,
    user: u64 = 0,
    application: u64 = 0,
    timestamp: i64 = 0,
};

pub fn ownerHistory(input: OwnerHistoryInput) !properties.OwnerHistory {
    if (input.reserved != 0) return error.InvalidArgument;
    return switch (input.kind) {
        0 => .omitted,
        1 => .{ .existing = try entityId(input.id) },
        2 => .{ .create_or_reuse = .{ .user = try entityId(input.user), .application = try entityId(input.application), .timestamp = input.timestamp } },
        else => error.InvalidArgument,
    };
}

pub fn entityId(id: u64) !u64 {
    return if (id == 0) error.InvalidEntityId else id;
}

pub fn ids(ptr: ?[*]const u64, count: u64) ![]const u64 {
    return abi.readSlice(u64, ptr, count);
}

// ---------------------------------------------------------------- results

pub const Created = extern struct {
    id: u64,
    global_id: [22]u8,
    reserved: [2]u8 = .{ 0, 0 },
};

/// Helper fields of a mutation result. Every span is owned by the result.
pub const HelperView = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(HelperView),
    reserved: u64 = 0,
    /// Resulting set for property helpers (the last set of a batch), else 0.
    property_set_id: u64 = 0,
    /// Zero for a dry run, which publishes nothing.
    applied: u32 = 1,
    reserved_applied: u32 = 0,
    /// One route per selected product (named and indexed value edits).
    routes: ?[*]const properties.ValueRoute = null,
    route_count: u64 = 0,
    removed_ids: ?[*]const u64 = null,
    removed_count: u64 = 0,
    updated_ids: ?[*]const u64 = null,
    updated_count: u64 = 0,
    created: ?[*]const Created = null,
    created_count: u64 = 0,
};

pub const Extra = struct {
    view: HelperView = .{},
    routes: []properties.ValueRoute = &.{},
    removed: []u64 = &.{},
    updated: []u64 = &.{},
    surviving_part_ids: ?[]u64 = null,
    created: []Created = &.{},

    pub fn create() !*Extra {
        const self = try a.create(Extra);
        self.* = .{};
        return self;
    }
    pub fn destroy(self: *Extra) void {
        a.free(self.routes);
        a.free(self.removed);
        a.free(self.updated);
        if (self.surviving_part_ids) |parts| a.free(parts);
        a.free(self.created);
        a.destroy(self);
    }
    pub fn finish(self: *Extra) void {
        const v = &self.view;
        v.routes = if (self.routes.len == 0) null else self.routes.ptr;
        v.route_count = self.routes.len;
        v.removed_ids = if (self.removed.len == 0) null else self.removed.ptr;
        v.removed_count = self.removed.len;
        v.updated_ids = if (self.updated.len == 0) null else self.updated.ptr;
        v.updated_count = self.updated.len;
        v.created = if (self.created.len == 0) null else self.created.ptr;
        v.created_count = self.created.len;
    }
};

pub const Referrer = extern struct {
    entity: u64,
    target: u64,
    /// UINT32_MAX when the top-level attribute is unknown.
    attribute_index: u32,
    reserved: u32 = 0,
    entity_type: Bytes,
};

pub const ReferrerView = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(ReferrerView),
    reserved: u64 = 0,
    /// (live referring row, blocked target) pairs, sorted by blocked target,
    /// then entity. A row naming several targets is in each target's group.
    total: u64 = 0,
    count: u64 = 0,
    referrers: ?[*]const Referrer = null,
};

/// Complete, deduplicated refusal copied out of the overlay before cleanup.
pub const ReferrerList = struct {
    arena: std.heap.ArenaAllocator,
    items: []Referrer,

    pub fn create(refusal: *const delete_check.Refusal) !*ReferrerList {
        const self = try a.create(ReferrerList);
        errdefer a.destroy(self);
        self.arena = .init(a);
        errdefer self.arena.deinit();
        const allocator = self.arena.allocator();
        const source = refusal.allReferrers();
        const items = try allocator.alloc(Referrer, source.len);
        for (source, items) |item, *out| out.* = .{
            .entity = item.entity,
            .target = item.target,
            .attribute_index = item.attribute orelse std.math.maxInt(u32),
            .entity_type = .from(try allocator.dupe(u8, item.entity_type)),
        };
        std.mem.sortUnstable(Referrer, items, {}, lessReferrer);
        var n: usize = 0;
        for (items) |item| {
            if (n != 0 and items[n - 1].target == item.target and items[n - 1].entity == item.entity) continue;
            items[n] = item;
            n += 1;
        }
        self.items = items[0..n];
        return self;
    }
    fn lessReferrer(_: void, lhs: Referrer, rhs: Referrer) bool {
        if (lhs.target != rhs.target) return lhs.target < rhs.target;
        if (lhs.entity != rhs.entity) return lhs.entity < rhs.entity;
        return lhs.attribute_index < rhs.attribute_index;
    }
    pub fn destroy(self: *ReferrerList) void {
        self.arena.deinit();
        a.destroy(self);
    }
};

pub export fn slopifc_native_edit_result_helper_view(handle: ?*const Result, out: ?*HelperView, capacity: u32) Status {
    const result = handle orelse return .invalid_argument;
    const target = out orelse return .invalid_argument;
    if (capacity < @sizeOf(HelperView) or result.view.kind != 2) return .invalid_argument;
    target.* = if (result.helper) |extra| extra.view else .{};
    return .ok;
}

pub export fn slopifc_native_edit_result_surviving_part_ids(handle: ?*const Result, out: ?*?[*]const u64, count: ?*u64) Status {
    const result = handle orelse return .invalid_argument;
    const target = out orelse return .invalid_argument;
    const len = count orelse return .invalid_argument;
    const extra = result.helper orelse return .invalid_argument;
    const parts = extra.surviving_part_ids orelse return .invalid_argument;
    target.* = if (parts.len == 0) null else parts.ptr;
    len.* = parts.len;
    return .ok;
}

pub export fn slopifc_native_edit_error_referrers(handle: ?*const Error, out: ?*ReferrerView, capacity: u32) Status {
    const err = handle orelse return .invalid_argument;
    const target = out orelse return .invalid_argument;
    if (capacity < @sizeOf(ReferrerView)) return .invalid_argument;
    target.* = .{ .total = err.referrer_total };
    if (err.referrers) |list| target.* = .{ .total = list.items.len, .count = list.items.len, .referrers = if (list.items.len == 0) null else list.items.ptr };
    return .ok;
}

// ---------------------------------------------------------------- common

pub fn mutationResult(count: usize) !*Result {
    return Result.create(2, count);
}

/// Cancellable, lazy reference index preparation used before helper work.
/// An allocation failure falls back to exact scans without retaining index
/// pages or marking the owner's budget as refused. Cancellation leaves no
/// index published.
pub fn prepareIndex(model: *Owner, token: ?*Cancellation) !void {
    const prev_refused = model.budget.refused_capacity;
    try model.overlay.ensureReferenceIndexForHelperCancellable(model.base(), if (token) |t| t.asPoller() else null);
    if (model.overlay.reference_index == null) model.budget.refused_capacity = prev_refused;
}

fn propertyNames(model: *Owner, token: ?*Cancellation) !*properties.PropertyNames {
    return propertyNamesCancellable(model, if (token) |t| t.asPoller() else null);
}
/// The immutable base name candidates, built once under the owner lock.
/// The first build polls the caller's token between record blocks.
pub fn propertyNamesCancellable(model: *Owner, poller: ?records.RecordStore.Cancellation) !*properties.PropertyNames {
    if (model.property_names == null) model.property_names = try properties.PropertyNames.initCancellable(model.budget.allocator(), model.base(), poller);
    return &model.property_names.?;
}
fn visibility(model: *Owner) !*properties.VisibilityCache {
    if (model.visibility == null) model.visibility = properties.VisibilityCache.init(model.budget.allocator());
    return &model.visibility.?;
}

/// Visible users of a set's property, owned by the visibility cache.
pub fn visibleUsers(model: *Owner, token: ?*Cancellation, set: u64, property: u64, scratch: std.mem.Allocator) ![]const u64 {
    try prepareIndex(model, token);
    const names = try propertyNames(model, token);
    const cache = try visibility(model);
    return properties.visibleProducts(&model.overlay, model.base(), names, cache, set, property, scratch);
}

pub fn referenceOwners(model: *Owner, token: ?*Cancellation, id: u64, kind: u32, scratch: std.mem.Allocator) ![]const u64 {
    if (kind > 5) return error.InvalidArgument;
    try prepareIndex(model, token);
    return properties.referenceOwners(&model.overlay, model.base(), id, kind, scratch);
}

/// Entropy pool: caller bytes, or OS entropy. Explicit pools never refill.
pub const Pool = struct {
    bytes: []u8 = &.{},
    explicit: bool,

    pub fn init(length: usize, supplied: ?[]const u8, exact: bool) !Pool {
        if (supplied) |bytes| {
            if (exact and bytes.len < length) return error.InsufficientEntropy;
            if (if (exact) bytes.len != length else bytes.len % 16 != 0) return error.InvalidArgument;
            return .{ .bytes = try a.dupe(u8, bytes), .explicit = true };
        }
        const pool: Pool = .{ .bytes = try a.alloc(u8, length), .explicit = false };
        errdefer a.free(pool.bytes);
        session.randomSecure(pool.bytes) catch return error.MissingEntropy;
        return pool;
    }
    pub fn deinit(self: Pool) void {
        a.free(self.bytes);
    }
};

fn entityTypeName(model: *Owner, id: u64) ?[]const u8 {
    const t = typeOf(model, id) orelse return null;
    if (t == edit.unknown_type) return null;
    return model.store.opaqueTypeName(t) orelse model.schema.entityName(t);
}
fn typeOf(model: *Owner, id: u64) ?u16 {
    const row = properties.rowFor(&model.overlay, model.base(), id) catch return null;
    return model.overlay.stagedState(model.base(), row).record.type_id;
}

/// TS requireEditTarget: unknown_entity, then wrong_entity_type by ancestry.
pub fn requireTarget(model: *Owner, id: u64, expected_type: ?[]const u8, context: *Context) !void {
    if (id == 0) return error.InvalidEntityId;
    const type_id = typeOf(model, id) orelse {
        if (context.entity == 0) context.entity = id;
        return error.UnknownEntity;
    };
    const schema = model.schema;
    checks.requireEditableType(model.base(), type_id) catch |failure| {
        if (context.entity == 0) context.entity = id;
        context.entity_type = model.store.opaqueTypeName(type_id);
        model.overlay.last_write_failure = null;
        return failure;
    };
    const wanted = schema.entityIndex(expected_type orelse return) orelse return error.WrongEntityType;
    if (type_id != edit.unknown_type and schema.isA(type_id, wanted)) return;
    if (context.entity == 0) context.entity = id;
    if (context.entity_type == null) context.entity_type = if (type_id == edit.unknown_type) null else schema.entityName(type_id);
    if (context.expected_type == null) context.expected_type = expected_type;
    model.overlay.last_write_failure = null;
    return error.WrongEntityType;
}

fn checkProducts(model: *Owner, products: []const u64, context: *Context) !void {
    for (products, 0..) |id, index| {
        requireTarget(model, id, "IFCOBJECTDEFINITION", context) catch |err| {
            if (context.product_index == null) context.product_index = index;
            return err;
        };
    }
}

/// Committed text of a live record's attribute decoded as a string, or null.
pub fn stringAttribute(model: *Owner, id: u64, index: usize, scratch: std.mem.Allocator) ?[]const u8 {
    const text = properties.record(&model.overlay, model.base(), id) catch return null;
    const raw = edit.EditOverlay.attr(text, index) orelse return null;
    const value = @import("parser/lazy_value.zig").scan(raw) orelse return null;
    if (value.kind != .string and value.kind != .enum_) return null;
    if (value.kind == .enum_) return value.payload;
    const out = scratch.alloc(u8, value.payload.len) catch return null;
    return @import("parser/step_string.zig").decodeStringPayload(value.payload, out);
}

fn namedAs(model: *Owner, id: u64, type_name: []const u8, index: usize, scratch: std.mem.Allocator) ?[]const u8 {
    const type_id = typeOf(model, id) orelse return null;
    if (type_id != model.schema.entityIndex(type_name)) return null;
    const text = stringAttribute(model, id, index, scratch) orelse return null;
    return if (text.len == 0) null else text;
}

/// TS domain(): reject out-of-range positive/non-negative measures and
/// unknown enumeration literals before staging. Non-finite reals are
/// refused by the value codec.
pub fn checkDomain(model: *Owner, value: values.Value, type_name: ?[]const u8, context: *Context) !void {
    switch (value) {
        .typed => |typed| return checkDomain(model, typed.value.*, typed.name, context),
        .list => |items| {
            for (items) |item| try checkDomain(model, item, type_name, context);
            return;
        },
        else => {},
    }
    const name = type_name orelse return;
    if (value == .omitted or value == .derived) return;
    if (value == .enumeration) {
        if (named.enumerationContains(model.schema, name, value.enumeration) == false) {
            context.expected_type = context.expected_type orelse name;
            context.expected_kind = context.expected_kind orelse "enumeration";
            context.received_kind = context.received_kind orelse "enumeration";
            return error.InvalidValue;
        }
    }
    const number: f64 = switch (value) {
        .integer => |n| @floatFromInt(n),
        .real64 => |n| n,
        .real32 => |n| n,
        else => return,
    };
    const upper = name;
    const positive = std.ascii.startsWithIgnoreCase(upper, "IFCPOSITIVE") and
        (std.ascii.endsWithIgnoreCase(upper, "MEASURE") or std.ascii.endsWithIgnoreCase(upper, "INTEGER"));
    const nonnegative = std.ascii.startsWithIgnoreCase(upper, "IFCNONNEGATIVE") and std.ascii.endsWithIgnoreCase(upper, "MEASURE");
    if ((positive and number <= 0) or (nonnegative and number < 0)) {
        context.expected_type = context.expected_type orelse name;
        context.expected_kind = context.expected_kind orelse @tagName(value);
        context.received_kind = context.received_kind orelse @tagName(value);
        return error.InvalidValue;
    }
}

/// TS validateEditInput: for a property value, the wrapper's category takes
/// precedence over the payload kind in an invalid_value refusal.
fn schemaKind(model: *Owner, err: anyerror, type_name: ?[]const u8, context: *Context) void {
    if (err != error.InvalidValue) return;
    const name = type_name orelse return;
    const category = named.wrapperCategory(model.schema, name) orelse return;
    context.expected_kind = @tagName(category);
    context.expected_type = name;
}

/// WASM propertyFailure, as structured fields.
fn propertyContext(model: *Owner, err: anyerror, failure: requests.Failure, context: *Context) void {
    const last = model.overlay.last_write_failure;
    const detail = if (last) |d| (if (err == error.WriteCheckFailed or (if (d.cause) |cause| cause == err else false)) d else null) else null;
    const entity: ?u64 = if (detail) |d| d.entity else if (err == error.ExpectedTypedPropertyValue or err == error.PropertyNotInSet) failure.property else null;
    const property_target = entity != null and entity == failure.property and
        (if (detail) |d| d.attribute != null and d.expected_type == null else err == error.ExpectedTypedPropertyValue);
    const received = if (detail) |d| d.received_kind orelse (if (property_target) failure.received_kind else null) else if (property_target) failure.received_kind else null;
    if (context.request_index == null) context.request_index = failure.request_index;
    if (detail) |d| context.detail = d;
    if (context.entity == 0) if (entity) |id| {
        context.entity = id;
    };
    if (context.property_id == 0) context.property_id = failure.property orelse 0;
    if (context.property_set_id == 0) context.property_set_id = failure.property_set orelse 0;
    if (detail == null and property_target) {
        context.attribute = 2;
        context.attribute_name = "NominalValue";
    }
    if (detail == null and err == error.ExpectedTypedPropertyValue) context.expected_kind = "typed scalar or omitted";
    if (context.received_kind == null) context.received_kind = received;
}

fn begin(model: *Owner, settings: Settings) !session.Cursor {
    try model.checkMutable();
    try model.checkRevision(settings.expected);
    try Cancellation.check(settings.cancellation);
    try checkIdle(model);
    return model.cursor();
}

/// Refuse a nested mutation. Staged commands run inside their own transaction.
pub fn checkIdle(model: *const Owner) !void {
    if (model.frozen) return error.Frozen;
    if (model.overlay.pending != null and !model.staging) return error.TransactionActive;
}

/// Open the helper's transaction, or join the staged-command transaction.
pub fn beginOverlay(model: *Owner) !void {
    if (!model.staging) try model.overlay.begin();
}

/// Size the result for the largest possible touched set before publication.
fn reserveTouched(result: *Result, model: *Owner) !void {
    const pending = model.overlay.pending orelse return;
    const bound = pending.changes.items.len + pending.created.items.len;
    if (result.ids.len < bound) result.ids = try a.realloc(result.ids, bound);
}

/// Publish the staged transaction once, or abort on cancellation/close.
/// Everything the result needs is allocated before the commit.
pub fn publish(model: *Owner, result: *Result, old: session.Cursor, token: ?*Cancellation) !void {
    try Cancellation.check(token);
    try model.checkOpen();
    // A staged command leaves publication to apply_commands.
    if (model.staging) return;
    try reserveTouched(result, model);
    const summary = try model.overlay.commit(model.base());
    model.mutation(result, summary, old);
}

fn attachExtra(result: *Result) !*Extra {
    const extra = try Extra.create();
    result.helper = extra;
    return extra;
}

// ---------------------------------------------------------------- property helpers

pub const flag_create_name: u32 = 1 << 1;
pub const flag_value_type: u32 = 1 << 5;

pub const PropertyEdit = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(PropertyEdit),
    reserved: u64 = 0,
    /// EXPECTED_REVISION, CREATE (create_name present), VALUE_TYPE (value_type present).
    flags: u32 = 0,
    /// 0 only-this, 1 shared.
    scope: u32 = 0,
    expected_revision: u64 = 0,
    products: ?[*]const u64 = null,
    product_count: u64 = 0,
    property_set: u64 = 0,
    property: u64 = 0,
    create_name: Bytes = .{},
    value_type: Bytes = .{},
    value_wire_version: u32 = 1,
    reserved_value: u32 = 0,
    value: Bytes = .{},
    owner_history: OwnerHistoryInput = .{},
};

const Decoded = struct {
    request: requests.ValueRequest,
    value: values.Decoded,
};

fn decodeEdit(edit_in: PropertyEdit) !Decoded {
    if (edit_in.abi_version != 1 or edit_in.descriptor_size != @sizeOf(PropertyEdit) or edit_in.reserved != 0 or
        edit_in.reserved_value != 0 or edit_in.value_wire_version != 1) return error.InvalidArgument;
    if (edit_in.flags & ~(flag_expected | flag_create_name | flag_value_type) != 0 or edit_in.scope > 1) return error.InvalidArgument;
    var decoded = try values.decode(a, try edit_in.value.slice());
    errdefer decoded.deinit();
    return .{ .value = decoded, .request = .{
        .products = try ids(edit_in.products, edit_in.product_count),
        .set = edit_in.property_set,
        .property = if (edit_in.flags & flag_create_name != 0) 0 else edit_in.property,
        .create_name = if (edit_in.flags & flag_create_name != 0) try edit_in.create_name.slice() else null,
        .value = decoded.value,
        .shared = edit_in.scope == 1,
        .owner_history = try ownerHistory(edit_in.owner_history),
        .value_type = if (edit_in.flags & flag_value_type != 0) try edit_in.value_type.slice() else null,
    } };
}

/// TS setValues pre-validation for one decoded request.
fn validateEdit(model: *Owner, request: requests.ValueRequest, scratch: std.mem.Allocator, context: *Context) !void {
    try checkProducts(model, request.products, context);
    if (request.set == 0) return error.InvalidEntityId;
    if (named.typeOf(model, request.set) == model.schema.entityIndex("IFCELEMENTQUANTITY")) {
        try requireTarget(model, request.property, "IFCPHYSICALSIMPLEQUANTITY", context);
        return;
    }
    try requireTarget(model, request.set, "IFCPROPERTYSET", context);
    if (request.create_name == null) {
        if (request.property == 0) return error.InvalidEntityId;
        if (named.typeOf(model, request.property) != model.schema.entityIndex("IFCPROPERTYENUMERATEDVALUE"))
            try requireTarget(model, request.property, "IFCPROPERTYSINGLEVALUE", context);
    }
    const nominal_type = if (request.create_name == null) try named.propertyType(model, request.property, scratch) else null;
    const expected_type = request.value_type orelse nominal_type orelse if (request.value == .typed) request.value.typed.name else null;
    checkDomain(model, request.value, expected_type, context) catch |err| {
        schemaKind(model, err, expected_type, context);
        if (context.product_index == null) context.product_index = 0;
        if (context.entity == 0 and request.products.len != 0) context.entity = request.products[0];
        if (context.entity_type == null and request.products.len != 0 and context.entity == request.products[0]) context.entity_type = entityTypeName(model, context.entity);
        if (context.property_id == 0 and request.create_name == null) context.property_id = request.property;
        if (context.property_set_id == 0) context.property_set_id = request.set;
        return err;
    };
}

/// Property names for error context after the transaction was aborted.
fn propertyNamesContext(model: *Owner, request: ?requests.ValueRequest, scratch: std.mem.Allocator, context: *Context) void {
    const r = request orelse return;
    if (context.property_id == 0 and r.create_name == null) context.property_id = r.property;
    if (context.property_set_id == 0) context.property_set_id = r.set;
    if (context.property_name == null) context.property_name = r.create_name orelse namedAs(model, r.property, if (named.typeOf(model, r.property) == model.schema.entityIndex("IFCPROPERTYENUMERATEDVALUE")) "IFCPROPERTYENUMERATEDVALUE" else "IFCPROPERTYSINGLEVALUE", 0, scratch);
    if (context.set_name == null) context.set_name = namedAs(model, r.set, "IFCPROPERTYSET", 2, scratch);
}

/// Internal entropy multiplier for a staged property command (see setValues).
pub const staged_entropy_factor = 4;

/// Shared by indexed and named property value edits. Routes are optional.
/// `order`, when given, lists the selection; routes are reported in that order.
pub fn setValues(model: *Owner, edits: []const requests.ValueRequest, per_request_expected: []const ?u64, settings: Settings, routes_out: ?[]properties.ValueRoute, order: ?[]const u64, scratch: std.mem.Allocator, context: *Context) !*Result {
    _ = try begin(model, settings);
    for (per_request_expected) |revision| try model.checkRevision(revision);
    if (edits.len == 0) return error.InvalidArgument;
    const product_total = productTotal(edits);
    for (edits, 0..) |request, index| {
        validateEdit(model, request, scratch, context) catch |err| {
            if (context.request_index == null) context.request_index = index;
            propertyNamesContext(model, request, scratch, context);
            return err;
        };
    }
    const retry_mark = model.retryMark();
    try prepareIndex(model, settings.cancellation);
    // A staged command cannot retry: its failure aborts the whole staged
    // transaction. It starts with a larger internal pool that never refills.
    var pool = try Pool.init(@as(usize, if (model.staging) staged_entropy_factor else 1) * 64 * product_total, settings.random, false);
    defer pool.deinit();
    const saved_context = context.*;
    var retried_oom = false;
    while (true) {
        var failure: requests.Failure = .{};
        var used: usize = 0;
        const result = stageValues(model, edits, settings, pool.bytes, routes_out, order, &failure, &used, scratch) catch |err| {
            if (err == error.OutOfMemory and !retried_oom and model.recoverFromOom(retry_mark)) {
                retried_oom = true;
                context.* = saved_context;
                continue;
            }
            if (err == error.InsufficientEntropy) {
                const needed = used + 16;
                if (!pool.explicit and !model.staging) {
                    const grown = try Pool.init(@max(needed, pool.bytes.len * 2), null, false);
                    pool.deinit();
                    pool = grown;
                    continue;
                }
                context.required_random_bytes = needed;
            }
            propertyContext(model, err, failure, context);
            propertyNamesContext(model, if (context.request_index) |i| (if (i < edits.len) edits[i] else null) else null, scratch, context);
            return err;
        };
        return result;
    }
}

fn stageValues(model: *Owner, edits: []const requests.ValueRequest, settings: Settings, entropy: []const u8, routes_out: ?[]properties.ValueRoute, order: ?[]const u64, failure: *requests.Failure, used: *usize, scratch: std.mem.Allocator) !*Result {
    const old = model.cursor();
    const result = try mutationResult(productTotal(edits));
    errdefer result.release();
    const extra = try attachExtra(result);
    if (routes_out) |rows| extra.routes = try a.dupe(properties.ValueRoute, rows);
    try beginOverlay(model);
    errdefer model.overlay.abort();
    var batch = try properties.Batch.init(&model.overlay, model.base(), entropy);
    defer batch.deinit();
    errdefer used.* = batch.entropy_used;
    batch.shared = model.memberships;
    batch.collect_results = routes_out != null;
    var routes: ?requests.Routes = if (routes_out != null) .{ .rows = extra.routes } else null;
    var last: u64 = 0;
    for (edits, 0..) |request, index| {
        try Cancellation.check(settings.cancellation);
        failure.* = .{ .request_index = index };
        model.overlay.last_write_failure = null;
        last = try requests.editValue(&batch, request, if (routes) |*r| r else null, failure, scratch);
    }
    try requests.finish(&batch, if (routes) |*r| r else null, failure);
    extra.view.property_set_id = last;
    if (order) |selection| {
        var positions: std.AutoHashMapUnmanaged(u64, usize) = .empty;
        for (selection, 0..) |product, i| try positions.put(scratch, product, i);
        std.mem.sort(properties.ValueRoute, extra.routes, &positions, struct {
            fn less(map: *const std.AutoHashMapUnmanaged(u64, usize), l: properties.ValueRoute, r: properties.ValueRoute) bool {
                return (map.get(l.product) orelse 0) < (map.get(r.product) orelse 0);
            }
        }.less);
    }
    extra.finish();
    try publish(model, result, old, settings.cancellation);
    return result;
}
fn productTotal(edits: []const requests.ValueRequest) usize {
    var n: usize = 0;
    for (edits) |request| n += request.products.len;
    return n;
}

fn propertyEditsAbi(owner: ?*Owner, edits_ptr: ?[*]const PropertyEdit, count: u64, input: ?*const HelperOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    clearOut(out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const settings = readSettings(input, flag_expected | flag_random_bytes) catch |err| return abi.fail(err_out, err, .{});
    const rows = abi.readSlice(PropertyEdit, edits_ptr, count) catch |err| return abi.fail(err_out, err, .{});
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{ .expected = settings.expected, .current = model.overlay.revision };
    target.* = propertyValuesLocked(model, rows, settings, scratch.allocator(), &context) catch |err| return abi.fail(err_out, err, context);
    return .ok;
}

/// set_property_value(s) under the owner lock: decode, validate and stage
/// (or publish) the indexed property edits.
pub fn propertyValuesLocked(model: *Owner, rows: []const PropertyEdit, settings: Settings, scratch: std.mem.Allocator, context: *Context) !*Result {
    const decoded = try scratch.alloc(Decoded, rows.len);
    const edits = try scratch.alloc(requests.ValueRequest, rows.len);
    const expected = try scratch.alloc(?u64, rows.len);
    var n: usize = 0;
    defer for (decoded[0..n]) |*d| d.value.deinit();
    // Error context can borrow decoded text; own it before the defer above frees it.
    errdefer abi.ownText(context, scratch);
    for (rows, 0..) |row, i| {
        decoded[i] = decodeEdit(row) catch |err| {
            context.* = .{ .request_index = i };
            return err;
        };
        n += 1;
        edits[i] = decoded[i].request;
        expected[i] = if (row.flags & flag_expected != 0) row.expected_revision else null;
    }
    return setValues(model, edits, expected, settings, null, null, scratch, context) catch |err| {
        if (err == error.RevisionChanged and context.expected == null) {
            for (expected) |revision| if (revision) |r| if (r != model.overlay.revision) {
                context.expected = r;
                break;
            };
        }
        return err;
    };
}

pub export fn slopifc_native_edit_set_property_value(owner: ?*Owner, edit_in: ?*const PropertyEdit, input: ?*const HelperOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    return propertyEditsAbi(owner, if (edit_in) |e| @ptrCast(e) else null, 1, input, out, err_out);
}
pub export fn slopifc_native_edit_set_property_values(owner: ?*Owner, edits_ptr: ?[*]const PropertyEdit, count: u64, input: ?*const HelperOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    return propertyEditsAbi(owner, edits_ptr, count, input, out, err_out);
}

pub const SingleValue = extern struct {
    name: Bytes,
    value_wire_version: u32 = 1,
    reserved: u32 = 0,
    value: Bytes,
};

const flag_quantity_set: u32 = 1 << 7;
pub const AddPropertySet = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(AddPropertySet),
    reserved: u64 = 0,
    /// 1 expected revision, 4 random bytes present (exactly 32).
    flags: u32 = 0,
    reserved_flags: u32 = 0,
    expected_revision: u64 = 0,
    products: ?[*]const u64 = null,
    product_count: u64 = 0,
    name: Bytes = .{},
    properties: ?[*]const SingleValue = null,
    property_count: u64 = 0,
    owner_history: OwnerHistoryInput = .{},
    random_bytes: Bytes = .{},
};

fn addSet(model: *Owner, request: AddPropertySet, props: []const properties.Property, settings: Settings, scratch: std.mem.Allocator, context: *Context) !*Result {
    const products = try ids(request.products, request.product_count);
    const name = try request.name.slice();
    context.set_name = name;
    _ = try begin(model, settings);
    try model.checkRevision(if (request.flags & flag_expected != 0) request.expected_revision else null);
    // TS attributes every later failure, with its type, to the first product.
    errdefer if (products.len != 0) {
        if (context.entity == 0) context.entity = products[0];
        if (context.entity == products[0] and context.entity_type == null) context.entity_type = entityTypeName(model, products[0]);
    };
    try checkProducts(model, products, context);
    for (props, 0..) |property, index| {
        const type_name: ?[]const u8 = if (property.value == .typed) property.value.typed.name else null;
        checkDomain(model, property.value, type_name, context) catch |err| {
            schemaKind(model, err, type_name, context);
            context.request_index = index;
            context.product_index = 0;
            context.property_name = property.name;
            if (context.entity == 0 and products.len != 0) context.entity = products[0];
            return err;
        };
    }
    const pool = try Pool.init(32, if (request.flags & flag_random_bytes != 0) try request.random_bytes.slice() else null, true);
    defer pool.deinit();
    const retry_mark = model.retryMark();
    try prepareIndex(model, settings.cancellation);
    const old = model.cursor();
    const result = try mutationResult(0);
    errdefer result.release();
    const extra = try attachExtra(result);
    const saved_context = context.*;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        const set = stageAndPublishAddSet(model, request, products, name, props, pool.bytes, result, extra, old, settings, context) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.recoverFromOom(retry_mark)) {
                extra.view.property_set_id = 0;
                context.* = saved_context;
                continue;
            }
            return err;
        };
        _ = set;
        break;
    }
    _ = scratch;
    return result;
}

fn stageAndPublishAddSet(
    model: *Owner,
    request: AddPropertySet,
    products: []const u64,
    name: []const u8,
    props: []const properties.Property,
    entropy: []const u8,
    result: *Result,
    extra: *Extra,
    old: session.Cursor,
    settings: Settings,
    context: *Context,
) !u64 {
    try beginOverlay(model);
    errdefer if (!model.staging) model.overlay.abort();
    var batch = try properties.Batch.initWithoutPreparingIndex(&model.overlay, model.base(), entropy);
    defer batch.deinit();
    var failure: requests.Failure = .{};
    const history = try ownerHistory(request.owner_history);
    const set = requests.addSet(&batch, if (request.flags & flag_quantity_set != 0) .quantity else .property, products, name, props, history, &failure) catch |err| {
        propertyContext(model, err, failure, context);
        if (failure.request_index) |index| {
            // Native #0 denotes a property that was never published.
            if (context.entity == 0 and context.detail != null and context.detail.?.entity == 0) context.detail = null;
            context.property_id = 0;
            context.property_name = props[index].name;
            if (props[index].value == .typed) context.expected_type = props[index].value.typed.name;
        }
        if (context.entity == 0 and products.len != 0) context.entity = products[0];
        return err;
    };
    try requests.finish(&batch, null, &failure);
    extra.view.property_set_id = set;
    extra.finish();
    try publish(model, result, old, settings.cancellation);
    return set;
}

pub export fn slopifc_native_edit_add_property_set(owner: ?*Owner, request: ?*const AddPropertySet, input: ?*const HelperOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    clearOut(out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const settings = readSettings(input, flag_expected) catch |err| return abi.fail(err_out, err, .{});
    const r = request orelse return abi.fail(err_out, error.InvalidArgument, .{});
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{};
    target.* = addPropertySetLocked(model, r, settings, scratch.allocator(), &context) catch |err| return abi.fail(err_out, err, context);
    return .ok;
}

/// add_property_set under the owner lock. The request is a single struct:
/// like option structs, a larger descriptor_size is accepted.
pub fn addPropertySetLocked(model: *Owner, request: *const AddPropertySet, settings: Settings, scratch: std.mem.Allocator, context: *Context) !*Result {
    const r = request.*;
    if (r.abi_version != 1 or r.descriptor_size < @sizeOf(AddPropertySet) or r.reserved != 0 or r.reserved_flags != 0 or
        r.flags & ~(flag_expected | flag_random_bytes | flag_quantity_set) != 0) return error.InvalidArgument;
    const inputs = try abi.readSlice(SingleValue, r.properties, r.property_count);
    const props = try scratch.alloc(properties.Property, inputs.len);
    const decoded = try scratch.alloc(values.Decoded, inputs.len);
    var n: usize = 0;
    defer for (decoded[0..n]) |*d| d.deinit();
    // Error context can borrow decoded text; own it before the defer above frees it.
    errdefer abi.ownText(context, scratch);
    for (inputs, 0..) |item, i| {
        errdefer context.request_index = i;
        const name = try item.name.slice();
        if (item.value_wire_version != 1 or item.reserved != 0 or !std.unicode.utf8ValidateSlice(name)) return error.InvalidArgument;
        decoded[i] = values.decode(a, try item.value.slice()) catch |err| {
            context.property_name = name;
            return err;
        };
        n += 1;
        props[i] = .{ .name = name, .value = decoded[i].value };
    }
    context.* = .{ .expected = settings.expected orelse if (r.flags & flag_expected != 0) r.expected_revision else null, .current = model.overlay.revision };
    return addSet(model, r, props, settings, scratch, context) catch |err| {
        if (err == error.InsufficientEntropy) context.required_random_bytes = 32;
        return err;
    };
}

pub const MembershipEdit = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(MembershipEdit),
    reserved: u64 = 0,
    relationship: u64 = 0,
    add: ?[*]const u64 = null,
    add_count: u64 = 0,
    remove: ?[*]const u64 = null,
    remove_count: u64 = 0,
};

fn memberships(model: *Owner, edits: []const MembershipEdit, settings: Settings, context: *Context) !*Result {
    const old = try begin(model, settings);
    if (edits.len == 0) return error.InvalidArgument;
    for (edits, 0..) |row, index| {
        errdefer if (context.request_index == null) {
            context.request_index = index;
        };
        if (row.abi_version != 1 or row.descriptor_size != @sizeOf(MembershipEdit) or row.reserved != 0) return error.InvalidArgument;
        try requireTarget(model, row.relationship, null, context);
        for (try ids(row.add, row.add_count)) |id| try requireTarget(model, id, null, context);
        for (try ids(row.remove, row.remove_count)) |id| try requireTarget(model, id, null, context);
    }
    const retry_mark = model.retryMark();
    try prepareIndex(model, settings.cancellation);
    const result = try mutationResult(0);
    errdefer result.release();
    _ = try attachExtra(result);
    const saved_context = context.*;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        stageAndPublishMemberships(model, edits, result, old, settings, context) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.recoverFromOom(retry_mark)) {
                context.* = saved_context;
                continue;
            }
            return err;
        };
        break;
    }
    return result;
}

fn stageAndPublishMemberships(model: *Owner, edits: []const MembershipEdit, result: *Result, old: session.Cursor, settings: Settings, context: *Context) !void {
    try model.overlay.begin();
    errdefer model.overlay.abort();
    var batch = try properties.Batch.initWithoutPreparingIndex(&model.overlay, model.base(), &.{});
    defer batch.deinit();
    var failure: requests.Failure = .{};
    for (edits, 0..) |row, index| {
        failure = .{ .request_index = index };
        model.overlay.last_write_failure = null;
        batch.updateMembership(row.relationship, try ids(row.add, row.add_count), try ids(row.remove, row.remove_count)) catch |err| {
            propertyContext(model, err, failure, context);
            return err;
        };
    }
    try requests.finish(&batch, null, &failure);
    result.helper.?.finish();
    try publish(model, result, old, settings.cancellation);
}

pub export fn slopifc_native_edit_update_relationship_members(owner: ?*Owner, edits_ptr: ?[*]const MembershipEdit, count: u64, input: ?*const HelperOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const settings = readSettings(input, flag_expected) catch |err| return abi.fail(err_out, err, .{});
    const rows = abi.readSlice(MembershipEdit, edits_ptr, count) catch |err| return abi.fail(err_out, err, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{ .expected = settings.expected, .current = model.overlay.revision };
    target.* = memberships(model, rows, settings, &context) catch |err| return abi.fail(err_out, err, context);
    return .ok;
}

/// TS removeAddedPropertySet: remove an occurrence set added since the saved
/// baseline with its private single values and added relationships.
fn removeAdded(model: *Owner, set: u64, settings: Settings, context: *Context) !*Result {
    const old = try begin(model, settings);
    const id = try entityId(set);
    const type_id = typeOf(model, id) orelse return error.InvalidArgument;
    checks.requireEditableType(model.base(), type_id) catch |failure| {
        context.entity = id;
        context.entity_type = model.store.opaqueTypeName(type_id);
        return failure;
    };
    if (type_id != model.schema.entityIndex("IFCPROPERTYSET").?) return error.InvalidArgument;
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const s = scratch.allocator();
    const o = &model.overlay;
    const base = model.base();
    // Added since the saved baseline: live now, inactive in the saved state.
    const added = struct {
        fn check(m: *Owner, record: u64) bool {
            const row = properties.rowFor(&m.overlay, m.base(), record) catch return false;
            return !m.overlay.savedState(m.base(), row).live();
        }
    }.check;
    const body = try properties.record(o, base, id);
    const value = @import("parser/lazy_value.zig").scan(edit.EditOverlay.attr(body, 4) orelse return error.InvalidArgument) orelse return error.InvalidArgument;
    var property_ids: std.ArrayList(u64) = .empty;
    var refs = value.refs() catch return error.InvalidArgument;
    while (refs.next() catch return error.InvalidArgument) |ref| try property_ids.append(s, ref);
    const owners = try referenceOwners(model, settings.cancellation, id, 1, s);
    var removals: std.ArrayList(u64) = .empty;
    try removals.append(s, id);
    try removals.appendSlice(s, owners);
    try removals.appendSlice(s, property_ids.items);
    var unique: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (removals.items) |record| {
        if ((try unique.getOrPut(s, record)).found_existing or !added(model, record)) return error.InvalidArgument;
    }
    const rel = model.schema.entityIndex("IFCRELDEFINESBYPROPERTIES");
    for (owners) |owner| {
        if (typeOf(model, owner) != rel) return error.InvalidArgument;
        const text = try properties.record(o, base, owner);
        const definition = @import("parser/lazy_value.zig").scan(edit.EditOverlay.attr(text, 5) orelse return error.InvalidArgument) orelse return error.InvalidArgument;
        if (definition.kind != .ref or definition.ref != id) return error.InvalidArgument;
    }
    const single = model.schema.entityIndex("IFCPROPERTYSINGLEVALUE");
    for (property_ids.items) |property| {
        if (typeOf(model, property) != single) return error.InvalidArgument;
        for (try referenceOwners(model, settings.cancellation, property, 0, s)) |holder| if (holder != id) return error.InvalidArgument;
    }
    const retry_mark = model.retryMark();
    const result = try mutationResult(removals.items.len);
    errdefer result.release();
    const extra = try attachExtra(result);
    extra.removed = try a.dupe(u64, removals.items);
    std.mem.sortUnstable(u64, extra.removed, {}, std.sort.asc(u64));
    extra.finish();
    const saved_context = context.*;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        stageAndPublishRemoveAdded(model, removals.items, result, old, settings, context) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.recoverFromOom(retry_mark)) {
                context.* = saved_context;
                continue;
            }
            return err;
        };
        break;
    }
    return result;
}

fn stageAndPublishRemoveAdded(model: *Owner, removals: []const u64, result: *Result, old: session.Cursor, settings: Settings, context: *Context) !void {
    const o = &model.overlay;
    const base = model.base();
    try o.begin();
    errdefer o.abort();
    for (removals) |record| try o.delete(base, try properties.rowFor(o, base, record));
    o.complete_delete_refusal = true;
    defer o.complete_delete_refusal = false;
    publish(model, result, old, settings.cancellation) catch |err| {
        if (err == error.EntityReferenced) context.refusal = o.last_delete_refusal;
        return err;
    };
}

pub export fn slopifc_native_edit_remove_added_property_set(owner: ?*Owner, set: u64, input: ?*const HelperOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const settings = readSettings(input, flag_expected) catch |err| return abi.fail(err_out, err, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{ .expected = settings.expected, .current = model.overlay.revision };
    target.* = removeAdded(model, set, settings, &context) catch |err| return abi.fail(err_out, err, context);
    return .ok;
}

pub export fn slopifc_native_edit_generate_global_id(random: ?[*]const u8, len: u64, flags: u32, out: ?*[22]u8, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    if (flags & ~flag_random_bytes != 0) return abi.fail(err_out, error.InvalidArgument, .{});
    const supplied: ?[]const u8 = if (flags & flag_random_bytes != 0) abi.readSlice(u8, random, len) catch |err| return abi.fail(err_out, err, .{}) else null;
    const pool = Pool.init(16, supplied, true) catch |err| return abi.fail(err_out, err, .{ .required_random_bytes = if (err == error.InsufficientEntropy) 16 else null });
    defer pool.deinit();
    target.* = properties.globalId(pool.bytes[0..16].*);
    return .ok;
}

// ---------------------------------------------------------------- queries

/// Owned integer read result stamped with the current cursor.
pub fn integerResult(model: *Owner, integers: []const u64) !*Result {
    const result = try Result.create(7, 0);
    errdefer result.release();
    result.read = .{ .arena = .init(a), .view = .{ .cursor = model.cursor() } };
    const owned = &result.read.?;
    const copied = try owned.arena.allocator().dupe(u64, integers);
    owned.view.count = copied.len;
    owned.view.integers = if (copied.len == 0) null else copied.ptr;
    return result;
}

/// Owned byte read result (JSON) stamped with the current cursor.
pub fn bytesResult(model: *Owner, bytes: []const u8) !*Result {
    const result = try Result.create(7, 0);
    errdefer result.release();
    result.read = .{ .arena = .init(a), .view = .{ .cursor = model.cursor() } };
    const owned = &result.read.?;
    owned.setBytes(try owned.arena.allocator().dupe(u8, bytes));
    result.view.bytes = owned.view.bytes;
    return result;
}

/// Null a caller's result slot before any early failure, so a reused
/// variable never keeps a stale handle.
pub fn clearOut(out: ?*?*Result) void {
    if (out) |target| target.* = null;
}

pub const Query = struct {
    owner: ?*Owner,
    out: ?*?*Result,
    err_out: ?*?*Error,

    /// Validate outputs, retain, lock and check the owner is open.
    pub fn run(self: Query, context: *Context, comptime body: anytype, args: anytype) Status {
        abi.reset(self.err_out);
        const target = self.out orelse return abi.fail(self.err_out, error.InvalidArgument, .{});
        target.* = null;
        const model = self.owner orelse return abi.fail(self.err_out, error.InvalidArgument, .{});
        model.retain();
        defer model.release();
        model.lock();
        defer model.unlock();
        model.checkOpen() catch |err| return abi.fail(self.err_out, err, .{});
        target.* = @call(.auto, body, .{ model, context } ++ args) catch |err| return abi.fail(self.err_out, err, context.*);
        return .ok;
    }
};

fn ownersQuery(model: *Owner, context: *Context, id: u64, kind: u32, token: ?*Cancellation) !*Result {
    _ = context;
    try Cancellation.check(token);
    if (model.overlay.pending != null) return error.TransactionActive;
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    return integerResult(model, try referenceOwners(model, token, id, kind, scratch.allocator()));
}
/// TS roles: 0 property, 1 set, 2 type, 3 product, 4 assigned-type. ID 0 primes.
pub export fn slopifc_native_edit_reference_owners(owner: ?*Owner, id: u64, kind: u32, token: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    var context: Context = .{ .entity = id };
    return (Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, ownersQuery, .{ id, kind, token });
}

fn visibleQuery(model: *Owner, context: *Context, set: u64, property: u64, count_only: bool, token: ?*Cancellation) !*Result {
    try Cancellation.check(token);
    if (model.overlay.pending != null) return error.TransactionActive;
    try requireTarget(model, set, "IFCPROPERTYSET", context);
    try requireTarget(model, property, "IFCPROPERTYSINGLEVALUE", context);
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const users = try visibleUsers(model, token, set, property, scratch.allocator());
    return if (count_only) integerResult(model, &.{users.len}) else integerResult(model, users);
}
pub export fn slopifc_native_edit_visible_property_users(owner: ?*Owner, set: u64, property: u64, token: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    var context: Context = .{};
    return (Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, visibleQuery, .{ set, property, false, token });
}
/// The count is the single integer of the read result.
pub export fn slopifc_native_edit_visible_property_user_count(owner: ?*Owner, set: u64, property: u64, token: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    var context: Context = .{};
    return (Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, visibleQuery, .{ set, property, true, token });
}

fn ownerHistoryQuery(model: *Owner, context: *Context, id: u64) !*Result {
    _ = context;
    const entity = try entityId(id);
    const row = properties.rowFor(&model.overlay, model.base(), entity) catch return integerResult(model, &.{});
    const type_id = model.overlay.stagedState(model.base(), row).record.type_id;
    const index = model.schema.attrIndex(type_id, "OwnerHistory") orelse return error.InvalidArgument;
    const text = try properties.record(&model.overlay, model.base(), entity);
    const raw = edit.EditOverlay.attr(text, index) orelse return integerResult(model, &.{});
    const value = @import("parser/lazy_value.zig").scan(raw) orelse return integerResult(model, &.{});
    if (value.kind != .ref) return integerResult(model, &.{});
    // TS getRef resolves the target; a dangling reference reads as absent.
    _ = properties.rowFor(&model.overlay, model.base(), value.ref) catch return integerResult(model, &.{});
    return integerResult(model, &.{value.ref});
}
/// Zero or one integer: the live OwnerHistory ID.
pub export fn slopifc_native_edit_get_owner_history(owner: ?*Owner, id: u64, out: ?*?*Result, err_out: ?*?*Error) Status {
    var context: Context = .{};
    return (Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, ownerHistoryQuery, .{id});
}

// ---------------------------------------------------------------- reference index

fn prepareQuery(model: *Owner, context: *Context, cap: u64, token: ?*Cancellation) !*Result {
    _ = context;
    try Cancellation.check(token);
    const o = &model.overlay;
    if (o.reference_index == null) {
        const limit = if (cap == 0) std.math.maxInt(u64) else cap;
        if (token) |t| try o.prepareReferenceIndexCancellable(model.base(), limit, t.asPoller()) else try o.prepareReferenceIndex(model.base(), limit);
    }
    return indexInfoResult(model);
}
fn indexInfoResult(model: *Owner) !*Result {
    const info = model.overlay.referenceInfo();
    return bytesResult(model, std.mem.asBytes(&info));
}
/// Explicit build; zero cap means uncapped (the prepareEditReferences
/// default). The result bytes are SlopIfcEditReferenceIndexInfo.
pub export fn slopifc_native_edit_prepare_reference_index(owner: ?*Owner, cap_bytes: u64, token: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    var context: Context = .{};
    return (Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, prepareQuery, .{ cap_bytes, token });
}
fn infoQuery(model: *Owner, context: *Context) !*Result {
    _ = context;
    return indexInfoResult(model);
}
pub export fn slopifc_native_edit_get_reference_index_info(owner: ?*Owner, out: ?*?*Result, err_out: ?*?*Error) Status {
    var context: Context = .{};
    return (Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, infoQuery, .{});
}
fn releaseQuery(model: *Owner, context: *Context) !*Result {
    _ = context;
    if (model.overlay.pending != null) return error.TransactionActive;
    model.overlay.releaseReferenceIndex();
    return indexInfoResult(model);
}
/// Returns index pages and switches helpers to exact scans until prepared again.
pub export fn slopifc_native_edit_release_reference_index(owner: ?*Owner, out: ?*?*Result, err_out: ?*?*Error) Status {
    var context: Context = .{};
    return (Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, releaseQuery, .{});
}

// ---------------------------------------------------------------- delete index

pub const DeleteIndexBudget = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(DeleteIndexBudget),
    reserved: u64 = 0,
    retained: u64 = 0,
    requested_peak: u64 = 0,
    committed: u64 = 0,
    rows_per_step: u32 = 0,
    reserved_rows: u32 = 0,
};

fn deleteIndex(model: *Owner, context: *Context, command: u32, budget: DeleteIndexBudget, token: ?*Cancellation) !*Result {
    _ = context;
    if (command > 3) return error.InvalidArgument;
    if (budget.abi_version != 1 or budget.descriptor_size != @sizeOf(DeleteIndexBudget) or budget.reserved != 0 or budget.reserved_rows != 0) return error.InvalidArgument;
    const o = &model.overlay;
    if (o.delete_cache == null and command != 0) o.delete_cache = delete_index.Cache.init(model.budget.allocator());
    const count: u32 = @intCast(model.store.count());
    if (o.delete_cache) |*cache| switch (command) {
        // Prepare to completion in bounded steps, polling cancellation.
        1 => {
            const rows: u32 = if (budget.rows_per_step == 0) 65536 else budget.rows_per_step;
            while (true) {
                Cancellation.check(token) catch |err| {
                    cache.cancel();
                    return err;
                };
                try cache.step(model.base(), o, .{
                    .retained = if (budget.retained == 0) std.math.maxInt(u64) else budget.retained,
                    .requested_peak = if (budget.requested_peak == 0) std.math.maxInt(u64) else budget.requested_peak,
                    .committed = if (budget.committed == 0) std.math.maxInt(u64) else budget.committed,
                }, rows, false, o.delete_fallback_scans);
                if (cache.info(count, o.delete_fallback_scans).phase == .ready) break;
            }
            if (cache.index) |index| if (o.highest_base_reference == null) {
                o.highest_base_reference = index.highest;
            };
        },
        2 => cache.cancel(),
        3 => cache.release(),
        else => {},
    };
    const info = if (o.delete_cache) |*cache| cache.info(count, o.delete_fallback_scans) else delete_index.Cache.init(a).info(count, o.delete_fallback_scans);
    return bytesResult(model, std.mem.asBytes(&info));
}
/// command: 0 info, 1 prepare to ready (cancellable between steps), 2 cancel
/// a build in progress, 3 release. Result bytes are the delete index info.
pub export fn slopifc_native_edit_delete_index(owner: ?*Owner, command: u32, budget: ?*const DeleteIndexBudget, token: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    var context: Context = .{};
    const limits: DeleteIndexBudget = if (budget) |b| b.* else .{};
    return (Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, deleteIndex, .{ command, limits, token });
}

// ---------------------------------------------------------------- guarded delete

fn deleteEntities(model: *Owner, targets: []const u64, settings: Settings, context: *Context) !*Result {
    const old = try begin(model, settings);
    var seen: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(a);
    for (targets, 0..) |id, index| {
        _ = entityId(id) catch |err| {
            context.request_index = index;
            return err;
        };
        try seen.put(a, id, {});
    }
    if (seen.count() == 0) return error.InvalidArgument;
    const retry_mark = model.retryMark();
    const result = try mutationResult(seen.count());
    errdefer result.release();
    const extra = try attachExtra(result);
    extra.removed = try a.dupe(u64, seen.keys());
    std.mem.sortUnstable(u64, extra.removed, {}, std.sort.asc(u64));
    extra.finish();
    const saved_context = context.*;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        stageAndPublishDelete(model, seen.keys(), result, old, settings, context) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.recoverFromOom(retry_mark)) {
                context.* = saved_context;
                continue;
            }
            return err;
        };
        break;
    }
    return result;
}

fn stageAndPublishDelete(model: *Owner, targets: []const u64, result: *Result, old: session.Cursor, settings: Settings, context: *Context) !void {
    const o = &model.overlay;
    const base = model.base();
    try o.begin();
    errdefer o.abort();
    for (targets) |id| {
        const row = properties.rowFor(o, base, id) catch |err| {
            context.entity = id;
            return err;
        };
        o.delete(base, row) catch |err| {
            context.entity = id;
            return err;
        };
    }
    o.complete_delete_refusal = true;
    defer o.complete_delete_refusal = false;
    publish(model, result, old, settings.cancellation) catch |err| {
        if (err == error.EntityReferenced) context.refusal = o.last_delete_refusal;
        return err;
    };
}

/// Guarded delete in one undo step. A refusal returns REFERRERS_BLOCKED and
/// the complete sorted referrer groups through error_referrers.
pub export fn slopifc_native_edit_delete(owner: ?*Owner, targets: ?[*]const u64, count: u64, input: ?*const HelperOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const settings = readSettings(input, flag_expected) catch |err| return abi.fail(err_out, err, .{});
    const list = ids(targets, count) catch |err| return abi.fail(err_out, err, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{ .expected = settings.expected, .current = model.overlay.revision };
    target.* = deleteEntities(model, list, settings, &context) catch |err| return abi.fail(err_out, err, context);
    return .ok;
}

// ---------------------------------------------------------------- safe delete

pub const product_relationships: u32 = 1 << 0;
pub const product_placement: u32 = 1 << 1;
pub const product_representation: u32 = 1 << 2;
pub const product_property_sets: u32 = 1 << 3;
pub const product_cascade_dependents: u32 = 1 << 4;
pub const product_cascade_fillings: u32 = 1 << 5;
pub const product_cascade_parts: u32 = 1 << 6;
pub const product_defaults: u32 = 0x1f;

/// Result prepared by the safe-delete pre-commit hook, so nothing is
/// allocated after publication.
const Prepared = struct {
    model: *Owner,
    token: ?*Cancellation,
    result: ?*Result = null,

    /// Runs immediately before the core commit. close() revokes without the
    /// lock, so a close during index preparation or the cascade is seen here
    /// and nothing is published.
    fn run(context: *anyopaque, removed: []const u64, updated: []const u64, created: []const safe.Result.Created) anyerror!void {
        const self: *Prepared = @ptrCast(@alignCast(context));
        try self.model.checkOpen();
        try Cancellation.check(self.token);
        self.result = try fill(removed, updated, created, removed.len + updated.len + created.len);
    }
    fn fill(removed: []const u64, updated: []const u64, created: []const safe.Result.Created, touched: usize) !*Result {
        const result = try mutationResult(touched);
        errdefer result.release();
        const extra = try attachExtra(result);
        extra.removed = try a.dupe(u64, removed);
        extra.updated = try a.dupe(u64, updated);
        extra.created = try a.alloc(Created, created.len);
        for (created, extra.created) |item, *out| out.* = .{ .id = item.id, .global_id = item.global_id };
        extra.finish();
        return result;
    }
};

const SafeOperation = union(enum) {
    products: struct { targets: []const u64, flags: u32 },
    member: struct { relationship: u64, member: u64, cascade: bool },
    drop: struct { set: u64, scope: u32, owners: []const u64 },
    purge: struct { types: []const []const u8 },
};

fn safeDelete(model: *Owner, operation: SafeOperation, settings: Settings, context: *Context) !*Result {
    const old = try begin(model, settings);
    const retry_mark = model.retryMark();
    try prepareIndex(model, settings.cancellation);
    try Cancellation.check(settings.cancellation);
    const o = &model.overlay;
    const base = model.base();
    var entropy: ?Pool = null;
    defer if (entropy) |pool| pool.deinit();
    if (operation == .drop) {
        const d = operation.drop;
        if (d.scope > 2) return error.InvalidArgument;
        // Each split of a multi-definition relationship needs 16 bytes.
        entropy = try Pool.init(16 * @max(@as(usize, 1), d.owners.len), settings.random, false);
    }
    var prepared: Prepared = .{ .model = model, .token = settings.cancellation };
    errdefer if (prepared.result) |r| r.release();
    const hook: ?safe.BeforeCommit = if (settings.dry_run) null else .{ .context = &prepared, .run = Prepared.run };
    const saved_context = context.*;
    var attempt: u8 = 0;
    var outcome = while (true) : (attempt += 1) {
        break (switch (operation) {
            .products => |p| safe.removeProducts(o, base, p.targets, .{
                .dry_run = settings.dry_run,
                .relationships = p.flags & product_relationships != 0,
                .placement = p.flags & product_placement != 0,
                .representation = p.flags & product_representation != 0,
                .property_sets = p.flags & product_property_sets != 0,
                .cascade_dependents = p.flags & product_cascade_dependents != 0,
                .cascade_fillings = p.flags & product_cascade_fillings != 0,
                .cascade_parts = p.flags & product_cascade_parts != 0,
                .before_commit = hook,
            }, a),
            .member => |m| safe.removeRelationshipMember(o, base, m.relationship, m.member, .{ .dry_run = settings.dry_run, .cascade_dependents = m.cascade, .before_commit = hook }, a),
            .drop => |d| drop: {
                const scope: safe.PropertyScope = switch (d.scope) {
                    0 => .{ .products = d.owners },
                    1 => .{ .types = d.owners },
                    2 => .shared_definition,
                    else => return error.InvalidArgument,
                };
                break :drop safe.dropPropertySet(o, base, d.set, scope, .{ .dry_run = settings.dry_run, .entropy = entropy.?.bytes, .before_commit = hook }, a);
            },
            .purge => |p| safe.purgeUnreferenced(o, base, .{ .dry_run = settings.dry_run, .types = p.types, .before_commit = hook }, a),
        }) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.recoverFromOom(retry_mark)) {
                if (prepared.result) |r| {
                    r.release();
                    prepared.result = null;
                }
                context.* = saved_context;
                continue;
            }
            if (err == error.EntityReferenced) context.refusal = o.last_delete_refusal;
            if (o.last_write_failure) |detail| if (err == error.WriteCheckFailed or (if (detail.cause) |cause| cause == err else false)) {
                context.detail = detail;
            };
            return err;
        };
    };
    defer outcome.deinit(a);
    const result = if (outcome.summary) |summary| published: {
        // A publication always ran the hook; an empty purge publishes nothing.
        const committed = prepared.result.?;
        prepared.result = null;
        model.mutation(committed, summary, old);
        break :published committed;
    } else preview: {
        const plan = try Prepared.fill(outcome.removed_ids, outcome.updated_ids, outcome.created, 0);
        plan.view.state = model.state();
        plan.view.change = .{ .revision = model.overlay.revision, .entity_count = plan.view.state.entity_count, .slot_high_water = plan.view.state.slot_high_water };
        plan.helper.?.view.applied = @intFromBool(!settings.dry_run);
        break :preview plan;
    };
    if (operation == .products) {
        // The core allocated this slice with the result allocator before
        // commit. Transfer it without a fallible allocation after publication.
        result.helper.?.surviving_part_ids = outcome.surviving_part_ids;
        outcome.surviving_part_ids = &.{};
    }
    return result;
}

fn safeAbi(owner: ?*Owner, operation: SafeOperation, input: ?*const HelperOptions, allowed: u32, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const settings = readSettings(input, allowed) catch |err| return abi.fail(err_out, err, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{ .expected = settings.expected, .current = model.overlay.revision };
    target.* = safeDelete(model, operation, settings, &context) catch |err| return abi.fail(err_out, err, context);
    return .ok;
}

/// flags: SLOPIFC_EDIT_REMOVE_* bits; zero selects the defaults.
pub export fn slopifc_native_edit_remove_product(owner: ?*Owner, id: u64, flags: u32, input: ?*const HelperOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    const targets = [_]u64{id};
    return slopifc_native_edit_remove_products(owner, &targets, targets.len, flags, input, out, err_out);
}
pub export fn slopifc_native_edit_remove_products(owner: ?*Owner, targets: ?[*]const u64, count: u64, flags: u32, input: ?*const HelperOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    clearOut(out);
    if (flags & ~(product_defaults | product_cascade_fillings | product_cascade_parts) != 0) return abi.fail(err_out, error.InvalidArgument, .{});
    const list = ids(targets, count) catch |err| return abi.fail(err_out, err, .{});
    return safeAbi(owner, .{ .products = .{ .targets = list, .flags = if (flags == 0) product_defaults else flags } }, input, flag_expected | flag_dry_run, out, err_out);
}
pub export fn slopifc_native_edit_remove_relationship_member(owner: ?*Owner, relationship: u64, member: u64, cascade_dependents: u32, input: ?*const HelperOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    clearOut(out);
    if (cascade_dependents > 1) return abi.fail(err_out, error.InvalidArgument, .{});
    return safeAbi(owner, .{ .member = .{ .relationship = relationship, .member = member, .cascade = cascade_dependents == 1 } }, input, flag_expected | flag_dry_run, out, err_out);
}
/// scope: 0 products, 1 types (owners select them), 2 shared definition.
pub export fn slopifc_native_edit_drop_property_set(owner: ?*Owner, set: u64, scope: u32, owners_ptr: ?[*]const u64, owner_count: u64, input: ?*const HelperOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    clearOut(out);
    const owners = ids(owners_ptr, owner_count) catch |err| return abi.fail(err_out, err, .{});
    return safeAbi(owner, .{ .drop = .{ .set = set, .scope = scope, .owners = owners } }, input, flag_expected | flag_dry_run | flag_random_bytes, out, err_out);
}
/// Optional type filter: entity names (including subtypes); empty selects all.
pub export fn slopifc_native_edit_purge_unreferenced(owner: ?*Owner, types_ptr: ?[*]const Bytes, type_count: u64, input: ?*const HelperOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    clearOut(out);
    const names = abi.readSlice(Bytes, types_ptr, type_count) catch |err| return abi.fail(err_out, err, .{});
    // The type filter is bounded (documented in slopifc_native.h).
    var buffer: [64][]const u8 = undefined;
    if (names.len > buffer.len) return abi.fail(err_out, error.ResourceLimit, .{});
    for (names, 0..) |name, i| buffer[i] = name.slice() catch |err| return abi.fail(err_out, err, .{ .request_index = i });
    return safeAbi(owner, .{ .purge = .{ .types = buffer[0..names.len] } }, input, flag_expected | flag_dry_run, out, err_out);
}

comptime {
    // Every library root exports the named, inspection and staged-command groups.
    _ = named;
    _ = inspect;
    _ = @import("native_edit_commands.zig");
}

comptime {
    // Mirrored by the SLOPIFC_LAYOUT_ASSERT block in slopifc_native.h.
    std.debug.assert(@sizeOf(HelperOptions) == 56 and @sizeOf(OwnerHistoryInput) == 40 and @sizeOf(PropertyEdit) == 160 and @offsetOf(PropertyEdit, "owner_history") == 120);
    std.debug.assert(@sizeOf(SingleValue) == 40 and @sizeOf(AddPropertySet) == 136 and @sizeOf(MembershipEdit) == 56);
    std.debug.assert(@sizeOf(properties.ValueRoute) == 24 and @sizeOf(Created) == 32 and @sizeOf(HelperView) == 96 and @sizeOf(Referrer) == 40 and @sizeOf(ReferrerView) == 40);
    std.debug.assert(@sizeOf(named.NamedOptions) == 56 and @sizeOf(named.NamedAttributeEdit) == 96 and @sizeOf(named.NamedPropertyOptions) == 128);
    std.debug.assert(@sizeOf(edit.reference.Info) == 80 and @sizeOf(DeleteIndexBudget) == 48 and @sizeOf(delete_index.Info) == 64);
}
