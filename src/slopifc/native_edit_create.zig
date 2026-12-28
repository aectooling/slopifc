//! Native authoring (M5 PR 3): empty models, bootstrap and header stamps,
//! explicit transactions with typed creation, and the M3 columnar builders.
//! The builders are the shared Zig builders; this file only checks the C
//! descriptors and runs each call as one transaction under the owner lock.
//! Every refusal aborts that transaction and leaves the model unchanged,
//! apart from reserved IDs, which stay burned as in the core.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const edit = @import("edit/overlay.zig");
const writer = @import("edit/writer.zig");
const authoring = @import("edit/authoring.zig");
const header = @import("edit/header.zig");
const meshes = @import("edit/meshes.zig");
pub const breps = @import("edit/breps.zig");
const construct = @import("edit/construct.zig");
const swept = @import("edit/swept_solids.zig");
const products = @import("edit/products.zig");
const mapped = @import("edit/mapped_items.zig");
const Schema = @import("schema/metadata.zig").Schema;
const values = edit.values;
const a = session.a;
const Owner = session.Owner;
const Result = session.Result;
const Bytes = session.Bytes;
const Cancellation = session.Cancellation;
const Status = abi.Status;
const Error = abi.Error;
const Options = abi.Options;
const Context = abi.Context;

/// Bits 7-13 belong to the M5 PR 2 helpers.
pub const feature_create: u64 = 1 << 14;
pub const feature_bootstrap: u64 = 1 << 15;
pub const feature_transactions: u64 = 1 << 16;
pub const feature_meshes: u64 = 1 << 17;
pub const feature_analytic_breps: u64 = 1 << 30;
pub const feature_swept_solids: u64 = 1 << 18;
pub const feature_products: u64 = 1 << 19;
pub const feature_mapped_items: u64 = 1 << 20;
pub const feature_storeys: u64 = 1 << 33;
pub const feature_staged_builders: u64 = 1 << 37;
const staged_builder_flag: u32 = 1 << 2;
const BuilderOptions = extern struct { options: Options, token: u64 };
pub const feature_builder_ids: u64 = 1 << 38;
const stable_ids_flag: u32 = 1 << 5;
pub const feature_product_attributes: u64 = 1 << 39;
pub const feature_product_shapes: u64 = 1 << 41;
pub const feature_replace_bodies: u64 = 1 << 48;
pub const features = feature_replace_bodies | feature_product_shapes | feature_product_attributes | feature_builder_ids | feature_staged_builders | feature_create | feature_bootstrap | feature_transactions | feature_meshes | feature_analytic_breps |
    feature_swept_solids | feature_products | feature_mapped_items | feature_storeys | feature_bim | abi.feature_byog;
pub const feature_bim: u64 = 1 << 34;

/// Explicit OS-entropy opt-out on the descriptors that consume GlobalId entropy.
const random_bytes_flag: u32 = 1 << 4;

// ---------------------------------------------------------------- common

fn retain(owner: ?*Owner, err_out: ?*?*Error) ?*Owner {
    const model = owner orelse {
        _ = abi.fail(err_out, error.InvalidArgument, .{});
        return null;
    };
    model.retain();
    return model;
}

fn checkHeader(comptime T: type, value: *const T) !void {
    if (value.abi_version != 1 or value.descriptor_size < @sizeOf(T) or value.reserved != 0) return error.InvalidArgument;
}

/// The model must be open, outside a transaction and at the expected revision.
fn admit(model: *Owner, options: Options) !void {
    try model.checkMutable();
    if (model.transaction != 0 or model.overlay.pending != null) return error.TransactionActive;
    try model.checkRevision(abi.expected(options));
    try Cancellation.check(options.cancellation);
}

/// Publish the staged transaction. Cancellation and close are checked before
/// publication; any failure aborts the transaction and publishes nothing.
fn publish(model: *Owner, result: *Result, old: session.Cursor, options: Options) !edit.Summary {
    errdefer model.overlay.abort();
    try Cancellation.check(options.cancellation);
    try model.checkOpen();
    const summary = try model.overlay.commit(model.base());
    model.mutation(result, summary, old);
    return summary;
}

fn osEntropy(buffer: []u8) !void {
    session.randomSecure(buffer) catch return error.MissingEntropy;
}

fn entropy(buffer: []u8, explicit: bool, supplied: Bytes) ![]const u8 {
    if (explicit) return supplied.slice();
    try osEntropy(buffer);
    return buffer;
}

/// Entropy refusals keep `required_random_bytes`.
fn entropyError(err: anyerror) bool {
    return err == error.InsufficientEntropy or err == error.MissingEntropy;
}

/// Builder refusal context the core builders record on this owner's
/// overlay: row, column, entity, ring and required entropy.
fn builderContext(model: *Owner, context: *Context) void {
    const detail = if (model.overlay.last_builder_failure) |*d| d else return;
    if (detail.row) |row| context.request_index = row;
    if (detail.column.len != 0) context.column = detail.column;
    if (detail.entity != 0) context.entity = detail.entity;
    if (detail.entity_type.len != 0) context.entity_type = detail.entity_type;
    switch (detail.detail_kind) {
        .none => {},
        .value => context.received_kind = detail.detailText(),
        .message => context.detail_message = detail.detailText(),
    }
    if (detail.required_bytes != 0) context.required_bytes = detail.required_bytes;
    if (detail.ring) |ring| context.ring = ring;
    if (detail.table_row) |row| context.table_row = row;
}

// ---------------------------------------------------------------- create

/// Empty-model creation. `schema` is 0 IFC4, 1 IFC2X3 or 2 IFC4X3_ADD2, the
/// WASM numbering. The FILE_NAME timestamp is required. Options may set a
/// memory cap and cancellation, as for open.
pub export fn slopifc_native_edit_create(schema_id: u32, timestamp: ?[*]const u8, len: u64, input: ?*const Options, out: ?*?*Owner, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    target.* = createModel(schema_id, .{ .ptr = timestamp, .len = len }, input) catch |err| return abi.fail(err_out, err, .{});
    return .ok;
}

fn createModel(schema_id: u32, timestamp: Bytes, input: ?*const Options) !*Owner {
    const options = try abi.readOptions(input, 0, true);
    const schema: Schema = switch (schema_id) {
        0 => .ifc4,
        1 => .ifc2x3,
        2 => .ifc4x3_add2,
        else => return error.UnsupportedSchema,
    };
    var buffer: [authoring.empty_source_capacity]u8 = undefined;
    const source = try authoring.emptySource(schema, try timestamp.slice(), &buffer);
    try Cancellation.check(options.cancellation);
    const owner = try Owner.create(options.memory_cap_bytes);
    errdefer a.destroy(owner);
    try owner.load(try session.copySource(owner, source, options.cancellation), options.cancellation);
    return owner;
}

// ---------------------------------------------------------------- bootstrap and header

pub const HeaderStamp = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(HeaderStamp),
    reserved: u64 = 0,
    timestamp: Bytes = .{},
    authors: ?[*]const Bytes = null,
    author_count: u64 = 0,
    originating_system: Bytes = .{},
};

pub const bootstrap_spatial: u32 = 1 << 0;
pub const bootstrap_owner: u32 = 1 << 1;
pub const bootstrap_header_stamp: u32 = 1 << 2;
pub const bootstrap_length_prefix: u32 = 1 << 3;
pub const bootstrap_random_bytes: u32 = random_bytes_flag;
const bootstrap_units: u32 = std.math.maxInt(u10) << 6;
const bootstrap_flags = bootstrap_units | bootstrap_spatial | bootstrap_owner | bootstrap_header_stamp | bootstrap_length_prefix | bootstrap_random_bytes | stable_ids_flag;

pub const Bootstrap = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Bootstrap),
    reserved: u64 = 0,
    flags: u32 = 0,
    reserved_flags: u32 = 0,
    project_name: Bytes = .{},
    /// An IfcSIPrefix literal such as MILLI, without dots.
    length_prefix: Bytes = .{},
    site: Bytes = .{},
    building: Bytes = .{},
    storey: Bytes = .{},
    person: Bytes = .{},
    organization: Bytes = .{},
    application: Bytes = .{},
    application_identifier: Bytes = .{},
    application_version: Bytes = .{},
    owner_timestamp: i64 = 0,
    header_stamp: HeaderStamp = .{},
    /// Exactly 16 bytes, or 112 with spatial structure, when RANDOM_BYTES is set.
    random_bytes: Bytes = .{},
};

// Both entry points accept the same optional tail after their original
// descriptor. The embedded HeaderStamp in Bootstrap never moves. Keep the
// original v2 tail readable even when the caller predates the name field.
const HeaderFields = extern struct {
    flags: u64,
    description: Span(Bytes),
    organizations: Span(Bytes),
    preprocessor_version: Bytes,

    fn read(request: anytype) ?*const HeaderFields {
        const Extended = extern struct { prefix: @TypeOf(request.*), fields: HeaderFields };
        if (request.descriptor_size < @sizeOf(Extended)) return null;
        const extended: *const Extended = @ptrCast(request);
        return &extended.fields;
    }

    fn readName(request: anytype) ![]const u8 {
        const Named = extern struct { prefix: @TypeOf(request.*), fields: HeaderFields, name: Bytes };
        if (request.descriptor_size < @sizeOf(Named)) return error.InvalidArgument;
        const named: *const Named = @ptrCast(request);
        return named.name.slice();
    }
};

fn headerList(allocator: std.mem.Allocator, column: Span(Bytes)) ![]const []const u8 {
    if (column.count == 0 or column.count > 4096) return error.InvalidHeaderStamp;
    var context: Context = .{};
    const source = try column.get("header", &context);
    const items = try allocator.alloc([]const u8, source.len);
    for (items, source) |*item, bytes| item.* = try bytes.slice();
    return items;
}

fn stamp(allocator: std.mem.Allocator, request: anytype) !header.Stamp {
    const input = if (@TypeOf(request.*) == Bootstrap) &request.header_stamp else request;
    // A v1 reader must reject an extended request instead of silently
    // accepting the larger descriptor and dropping the new fields.
    var fields: ?*const HeaderFields = null;
    if (input.abi_version == 2) {
        if (input.reserved != 0 or input.descriptor_size < @sizeOf(HeaderStamp)) return error.InvalidArgument;
        fields = HeaderFields.read(request) orelse return error.InvalidArgument;
    } else try checkHeader(HeaderStamp, input);
    var result = header.Stamp{
        .timestamp = try input.timestamp.slice(),
        .authors = try headerList(allocator, .{ .ptr = input.authors, .count = input.author_count }),
        .originating_system = try input.originating_system.slice(),
    };
    if (fields) |extra| {
        if (extra.flags & ~@as(u64, 15) != 0) return error.InvalidHeaderStamp;
        if (extra.flags & 1 != 0) result.description = try headerList(allocator, extra.description);
        if (extra.flags & 2 != 0) result.organizations = try headerList(allocator, extra.organizations);
        if (extra.flags & 4 != 0) result.preprocessor_version = try extra.preprocessor_version.slice();
        if (extra.flags & 8 != 0) result.name = try HeaderFields.readName(request);
    }
    return result;
}

fn bootstrapOptions(allocator: std.mem.Allocator, request: *const Bootstrap) !authoring.Options {
    try checkHeader(Bootstrap, request);
    if (request.flags & ~bootstrap_flags != 0 or request.reserved_flags != 0) return error.InvalidArgument;
    const flags = request.flags;
    if (flags & stable_ids_flag != 0 and flags & bootstrap_random_bytes != 0) return error.InvalidArgument;
    return .{
        .stable_ids = flags & stable_ids_flag != 0,
        .units = @bitCast(@as(u10, @truncate(flags >> 6))),
        .project_name = try request.project_name.slice(),
        .length_prefix = if (flags & bootstrap_length_prefix != 0) try request.length_prefix.slice() else null,
        .spatial = if (flags & bootstrap_spatial != 0) .{
            .site = try request.site.slice(),
            .building = try request.building.slice(),
            .storey = try request.storey.slice(),
        } else null,
        .owner = if (flags & bootstrap_owner != 0) .{
            .person = try request.person.slice(),
            .organization = try request.organization.slice(),
            .application = try request.application.slice(),
            .application_identifier = try request.application_identifier.slice(),
            .application_version = try request.application_version.slice(),
            .timestamp = request.owner_timestamp,
        } else null,
        .header_stamp = if (flags & bootstrap_header_stamp != 0) try stamp(allocator, request) else null,
    };
}

fn bootstrap(model: *Owner, request: *const Bootstrap, options: Options, context: *Context) !*Result {
    try admit(model, options);
    const retry_mark = model.retryMark();
    const saved_context = context.*;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        return bootstrapAttempt(model, request, options, context) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.recoverFromOom(retry_mark)) {
                context.* = saved_context;
                continue;
            }
            return err;
        };
    }
}

fn bootstrapAttempt(model: *Owner, request: *const Bootstrap, options: Options, context: *Context) !*Result {
    var scratch = std.heap.ArenaAllocator.init(model.budget.allocator());
    defer scratch.deinit();
    const parsed = try bootstrapOptions(scratch.allocator(), request);
    const required = authoring.requiredRandomBytes(parsed.spatial != null);
    context.required_bytes = required;
    var buffer: [7 * 16]u8 = undefined;
    const random = try entropy(buffer[0..required], parsed.stable_ids or request.flags & bootstrap_random_bytes != 0, request.random_bytes);
    const old = model.cursor();
    try model.overlay.begin();
    errdefer model.overlay.abort();
    const ids = try authoring.bootstrap(&model.overlay, model.base(), parsed, random);
    const created = model.overlay.pending.?.created.items;
    const first_id: u64 = if (created.len == 0) 0 else created[0].id;
    const record_count: u64 = created.len;
    const result = try Result.create(2, model.overlay.pending.?.ids.items.len);
    errdefer result.release();
    _ = try publish(model, result, old, options);
    result.created = .{
        .first_id = first_id,
        .record_count = record_count,
        .bootstrap = ids,
    };
    return result;
}

/// Stage the project, units, representation contexts and optional spatial
/// structure, owner history and header stamp in an empty model, then publish.
pub export fn slopifc_native_edit_bootstrap(owner: ?*Owner, request: ?*const Bootstrap, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const req = request orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const options = abi.readOptions(input, abi.expected_flag, false) catch |err| return abi.fail(err_out, err, .{});
    const model = retain(owner, err_out) orelse return .invalid_argument;
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{ .expected = abi.expected(options), .current = model.overlay.revision };
    target.* = bootstrap(model, req, options, &context) catch |err| {
        if (!entropyError(err)) context.required_bytes = null;
        return abi.fail(err_out, err, context);
    };
    return .ok;
}

fn stampHeader(model: *Owner, request: *const HeaderStamp, options: Options) !*Result {
    try admit(model, options);
    const retry_mark = model.retryMark();
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        return stampHeaderAttempt(model, request, options) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.recoverFromOom(retry_mark)) continue;
            return err;
        };
    }
}

fn stampHeaderAttempt(model: *Owner, request: *const HeaderStamp, options: Options) !*Result {
    var scratch = std.heap.ArenaAllocator.init(model.budget.allocator());
    defer scratch.deinit();
    const parsed = try stamp(scratch.allocator(), request);
    const result = try Result.create(2, 0);
    errdefer result.release();
    const old = model.cursor();
    try model.overlay.begin();
    errdefer model.overlay.abort();
    try header.stage(&model.overlay, model.base(), parsed);
    _ = try publish(model, result, old, options);
    return result;
}

/// Update explicit header fields, keeping unstamped fields and spelling.
/// An unchanged stamp is a no-op.
pub export fn slopifc_native_edit_stamp_header(owner: ?*Owner, request: ?*const HeaderStamp, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const req = request orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const options = abi.readOptions(input, abi.expected_flag, false) catch |err| return abi.fail(err_out, err, .{});
    const model = retain(owner, err_out) orelse return .invalid_argument;
    defer model.release();
    model.lock();
    defer model.unlock();
    target.* = stampHeader(model, req, options) catch |err| return abi.fail(err_out, err, .{ .expected = abi.expected(options), .current = model.overlay.revision });
    return .ok;
}

// ---------------------------------------------------------------- transactions

/// Caller holds the owner lock. Wrong tokens never abort the active one.
fn staged(model: *Owner, token: u64) !void {
    try model.checkOpen();
    if (model.transaction == 0 or model.overlay.pending == null) return error.NoTransaction;
    if (token != model.transaction) return error.TransactionMismatch;
}

/// Any staged failure, including input decoding, aborts the whole token.
fn abortActive(model: *Owner) void {
    model.overlay.abort();
    model.transaction = 0;
}

pub export fn slopifc_native_edit_begin_transaction(owner: ?*Owner, input: ?*const Options, out: ?*u64, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = 0;
    const options = abi.readOptions(input, abi.expected_flag, false) catch |err| return abi.fail(err_out, err, .{});
    const model = retain(owner, err_out) orelse return .invalid_argument;
    defer model.release();
    model.lock();
    defer model.unlock();
    const context: Context = .{ .expected = abi.expected(options), .current = model.overlay.revision };
    admit(model, options) catch |err| return abi.fail(err_out, err, context);
    const token = std.math.add(u64, model.transaction_counter, 1) catch return abi.fail(err_out, error.RevisionOverflow, context);
    if (model.budget.cap != 0) _ = model.reclaimCachesForRetry();
    model.overlay.begin() catch |err| return abi.fail(err_out, err, context);
    model.transaction_counter = token;
    model.transaction = token;
    target.* = token;
    return .ok;
}

pub export fn slopifc_native_edit_abort_transaction(owner: ?*Owner, token: u64, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const model = retain(owner, err_out) orelse return .invalid_argument;
    defer model.release();
    model.lock();
    defer model.unlock();
    staged(model, token) catch |err| return abi.fail(err_out, err, .{});
    abortActive(model);
    return .ok;
}

pub export fn slopifc_native_edit_reserve_ids(owner: ?*Owner, token: u64, count: u64, out: ?*u64, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = 0;
    const model = retain(owner, err_out) orelse return .invalid_argument;
    defer model.release();
    model.lock();
    defer model.unlock();
    staged(model, token) catch |err| return abi.fail(err_out, err, .{});
    if (model.budget.cap != 0 and model.hasReclaimableCaches()) _ = model.reclaimCachesForRetry();
    target.* = model.overlay.reserveIds(model.base(), count) catch |err| {
        abortActive(model);
        return abi.fail(err_out, err, .{});
    };
    return .ok;
}

pub const TypedCreate = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(TypedCreate),
    reserved: u64 = 0,
    /// Zero for `create_typed`; a reserved ID for `create_typed_at`.
    id: u64 = 0,
    /// Schema entity name, matched case-insensitively.
    type_name: Bytes = .{},
    value_wire_version: u32 = 1,
    reserved_value: u32 = 0,
    /// Value wire v1 attributes: a u32 count, then one value per attribute.
    attributes: Bytes = .{},
};

fn createRows(model: *Owner, rows: []const TypedCreate, ids: []u64, at: bool, context: *Context) !void {
    const allocator = model.budget.allocator();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    for (rows, ids, 0..) |row, *id, i| {
        _ = scratch.reset(.retain_capacity);
        context.request_index = i;
        context.entity = row.id;
        // Array elements: the stride is the C struct size.
        if (row.abi_version != 1 or row.descriptor_size != @sizeOf(TypedCreate) or row.reserved != 0) return error.InvalidArgument;
        if (row.value_wire_version != 1 or row.reserved_value != 0) return error.InvalidArgument;
        if (at != (row.id != 0)) return error.InvalidEntityId;
        const name = try row.type_name.slice();
        var upper: [96]u8 = undefined;
        if (name.len == 0 or name.len > upper.len) return error.UnknownType;
        const type_name = std.ascii.upperString(&upper, name);
        const attributes = try values.decodeAttributesInto(scratch.allocator(), try row.attributes.slice());
        const o = &model.overlay;
        id.* = if (at) filled: {
            _ = try o.createTypedAt(model.base(), row.id, type_name, attributes);
            break :filled row.id;
        } else try o.createTyped(model.base(), type_name, attributes);
        context.entity = id.*;
    }
}

fn createAbi(owner: ?*Owner, token: u64, rows_ptr: ?[*]const TypedCreate, count: u64, ids_out: ?[*]u64, at: bool, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    if (count > std.math.maxInt(u32)) return abi.fail(err_out, error.ResourceLimit, .{});
    const n: usize = @intCast(count);
    const rows = if (n == 0) &[_]TypedCreate{} else (rows_ptr orelse return abi.fail(err_out, error.InvalidArgument, .{}))[0..n];
    if (!at and n != 0 and ids_out == null) return abi.fail(err_out, error.InvalidArgument, .{});
    const model = retain(owner, err_out) orelse return .invalid_argument;
    defer model.release();
    model.lock();
    defer model.unlock();
    staged(model, token) catch |err| return abi.fail(err_out, err, .{});
    if (model.budget.cap != 0 and model.hasReclaimableCaches()) _ = model.reclaimCachesForRetry();
    var context: Context = .{};
    const allocator = model.budget.allocator();
    const ids = allocator.alloc(u64, n) catch |err| {
        abortActive(model);
        return abi.fail(err_out, err, .{});
    };
    defer allocator.free(ids);
    createRows(model, rows, ids, at, &context) catch |err| {
        context.detail = model.overlay.last_write_failure;
        if (err == error.DuplicateGlobalId) {
            context.column = "GlobalId";
            context.received_kind = context.detail.?.receivedKindText();
        }
        abortActive(model);
        return abi.fail(err_out, err, context);
    };
    if (!at and n != 0) @memcpy(ids_out.?[0..n], ids);
    return .ok;
}

/// Stage typed creations with core-allocated IDs, written to `ids` on success.
pub export fn slopifc_native_edit_create_typed(owner: ?*Owner, token: u64, rows: ?[*]const TypedCreate, count: u64, ids: ?[*]u64, err_out: ?*?*Error) Status {
    return createAbi(owner, token, rows, count, ids, false, err_out);
}

/// Fill reserved IDs in any order, so staged rows may reference forward or
/// cyclically. Each row's `id` must be reserved in this transaction.
pub export fn slopifc_native_edit_create_typed_at(owner: ?*Owner, token: u64, rows: ?[*]const TypedCreate, count: u64, err_out: ?*?*Error) Status {
    return createAbi(owner, token, rows, count, null, true, err_out);
}

/// Stage indexed attribute writes, which resolve rows created earlier in
/// the same transaction. Deferred checks run at publish.
pub export fn slopifc_native_edit_stage_attributes(owner: ?*Owner, token: u64, attrs: ?[*]const abi.Attribute, count: u64, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    if (count > std.math.maxInt(usize) / @sizeOf(abi.Attribute)) return abi.fail(err_out, error.ResourceLimit, .{});
    const rows = if (count == 0) &[_]abi.Attribute{} else (attrs orelse return abi.fail(err_out, error.InvalidArgument, .{}))[0..@intCast(count)];
    const model = retain(owner, err_out) orelse return .invalid_argument;
    defer model.release();
    model.lock();
    defer model.unlock();
    staged(model, token) catch |err| return abi.fail(err_out, err, .{});
    if (model.budget.cap != 0 and model.hasReclaimableCaches()) _ = model.reclaimCachesForRetry();
    for (rows, 0..) |attr, i| {
        abi.stage(model, attr) catch |err| {
            const detail = model.overlay.last_write_failure;
            abortActive(model);
            return abi.fail(err_out, err, .{ .request_index = i, .entity = attr.entity_id, .attribute = attr.attribute_index, .detail = detail });
        };
    }
    return .ok;
}

pub export fn slopifc_native_edit_stage_replace_bodies(owner: ?*Owner, token: u64, product_ids: ?[*]const u64, items: ?[*]const u64, styles: ?[*]const u64, count: u64, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = retain(owner, err_out) orelse return .invalid_argument;
    defer model.release();
    model.lock();
    defer model.unlock();
    staged(model, token) catch |err| return abi.fail(err_out, err, .{});
    var context: Context = .{};
    target.* = @import("native_edit_replace_bodies.zig").stage(model, product_ids, items, styles, count, &context) catch |err| {
        context.detail = model.overlay.last_write_failure;
        abortActive(model);
        return abi.fail(err_out, err, context);
    };
    return .ok;
}

/// Python map replacement stages mandatory removals first, then dependencies
/// in owner-before-child order. Check sharing against the staged view. The
/// ordinary commit guard still rejects any surviving reference to a deletion.
pub export fn slopifc_python_edit_stage_removal(owner: ?*Owner, token: u64, id: u64, only_unused: u32, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const model = retain(owner, err_out) orelse return .invalid_argument;
    defer model.release();
    model.lock();
    defer model.unlock();
    staged(model, token) catch |err| return abi.fail(err_out, err, .{});
    stageRemoval(model, id, only_unused != 0) catch |err| {
        abortActive(model);
        return abi.fail(err_out, err, .{ .entity = id });
    };
    return .ok;
}

fn stageRemoval(model: *Owner, id: u64, only_unused: bool) !void {
    const o = &model.overlay;
    const base = model.base();
    const row = try @import("edit/properties.zig").rowFor(o, base, id);
    if (only_unused) {
        const holders = try o.referenceHolders(base, id, o.allocator);
        defer o.allocator.free(holders);
        if (holders.len != 0) return;
    }
    try o.delete(base, row);
}

fn publishTransaction(model: *Owner, token: u64, options: Options, context: *Context) !*Result {
    try staged(model, token);
    // A stale expected revision is a caller error, like a wrong token: it
    // leaves the transaction active. Later failures abort it.
    try model.checkRevision(abi.expected(options));
    if (model.budget.cap != 0 and model.hasReclaimableCaches()) _ = model.reclaimCachesForRetry();
    errdefer abortActive(model);
    const result = try Result.create(2, model.overlay.pending.?.ids.items.len);
    errdefer result.release();
    const old = model.cursor();
    _ = publish(model, result, old, options) catch |err| {
        context.detail = model.overlay.last_write_failure;
        if (context.detail) |detail| context.entity = detail.entity;
        return err;
    };
    model.transaction = 0;
    return result;
}

/// Run deferred checks against the final staged state and publish once.
/// Reservations alone publish nothing and keep the revision.
pub export fn slopifc_native_edit_publish_transaction(owner: ?*Owner, token: u64, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const options = abi.readOptions(input, abi.expected_flag, false) catch |err| return abi.fail(err_out, err, .{});
    const model = retain(owner, err_out) orelse return .invalid_argument;
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{ .expected = abi.expected(options), .current = model.overlay.revision };
    target.* = publishTransaction(model, token, options, &context) catch |err| return abi.fail(err_out, err, context);
    return .ok;
}

// ---------------------------------------------------------------- columnar builders

/// A borrowed column: `count` elements of `T`. Pointers are checked for
/// alignment before use; a zero count may pass a null pointer.
pub fn Span(comptime T: type) type {
    return extern struct {
        ptr: ?*const anyopaque = null,
        count: u64 = 0,

        const Self = @This();
        pub fn of(data: []const T) Self {
            return .{ .ptr = if (data.len == 0) null else data.ptr, .count = data.len };
        }
        fn get(self: Self, comptime column: []const u8, context: *Context) ![]const T {
            if (self.count == 0) return &.{};
            context.column = column;
            const ptr = self.ptr orelse return error.InvalidColumns;
            if (self.count > std.math.maxInt(usize) / @sizeOf(T) or @intFromPtr(ptr) % @alignOf(T) != 0) return error.InvalidColumns;
            context.column = "";
            const items: [*]const T = @ptrCast(@alignCast(ptr));
            return items[0..@intCast(self.count)];
        }
    };
}

/// Byte columns holding an exhaustive enum `0..n-1` or a 0/1 flag.
fn bytesAs(comptime T: type, span: Span(u8), comptime column: []const u8, context: *Context) ![]const T {
    const limit = comptime limit: {
        if (T == bool) break :limit 2;
        const info = @typeInfo(T).@"enum";
        if (info.tag_type != u8 or info.mode != .exhaustive) @compileError("byte column needs an exhaustive u8 enum");
        for (info.field_values, 0..) |value, i| if (value != i) @compileError("byte column tags must be 0..n-1");
        break :limit info.field_values.len;
    };
    const bytes = try span.get(column, context);
    for (bytes, 0..) |byte, i| if (byte >= limit) {
        context.request_index = i;
        context.column = column;
        return error.InvalidColumns;
    };
    return @ptrCast(bytes);
}

pub const Frames = extern struct {
    positions: Span([3]f64) = .{},
    /// Both axis columns may be empty for the identity orientation.
    axes: Span([3]f64) = .{},
    ref_directions: Span([3]f64) = .{},

    fn get(self: Frames, comptime column: []const u8, context: *Context) !construct.FrameColumns {
        return .{
            .positions = try self.positions.get(column ++ ".positions", context),
            .axes = try self.axes.get(column ++ ".axes", context),
            .ref_directions = try self.ref_directions.get(column ++ ".refDirections", context),
        };
    }
};

pub const MeshColumns = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(MeshColumns),
    reserved: u64 = 0,
    /// 4 for float and 8 for double XYZ positions.
    position_width: u32 = 8,
    reserved_width: u32 = 0,
    positions: ?*const anyopaque = null,
    vertex_count: u64 = 0,
    /// Three mesh-local vertex indices per triangle.
    indices: Span([3]u32) = .{},
    /// Mesh count + 1 zero-based vertex and triangle offsets, ending at the
    /// vertex and triangle counts.
    vertex_offsets: Span(u64) = .{},
    triangle_offsets: Span(u64) = .{},
    /// One 0/1 byte per mesh.
    closed: Span(u8) = .{},
};

pub const SweptSolidColumns = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(SweptSolidColumns),
    reserved: u64 = 0,
    /// 0 rectangle, 1 circle, 2 I-shape, 3 polyline.
    profile_kinds: Span(u8) = .{},
    profile_parameters: Span([4]f64) = .{},
    placements: Frames = .{},
    /// 0 extrusion, 1 revolution.
    sweep_kinds: Span(u8) = .{},
    directions: Span([3]f64) = .{},
    axis_origins: Span([3]f64) = .{},
    depths_or_angles: Span(f64) = .{},
    ring_points: Span([2]f64) = .{},
    ring_offsets: Span(u64) = .{},
    profile_ring_offsets: Span(u64) = .{},
};

pub const product_random_bytes: u32 = random_bytes_flag;
pub const product_shapes: u32 = 1 << 7;

pub const ProductColumns = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(ProductColumns),
    reserved: u64 = 0,
    flags: u32 = 0,
    reserved_flags: u32 = 0,
    body_context: u64 = 0,
    owner_history: u64 = 0,
    /// 0 wall, 1 beam, 2 column, 3 slab, 4 proxy, 5 furniture, 6 door, 7 window, 8 space.
    kinds: Span(u8) = .{},
    placements: Frames = .{},
    containers: Span(u64) = .{},
    items: Span(u64) = .{},
    item_offsets: Span(u64) = .{},
    names: Span(u8) = .{},
    name_offsets: Span(u64) = .{},
    name_present: Span(u8) = .{},
    /// With RANDOM_BYTES: 16 bytes per product, then 16 per distinct
    /// (container, relationship kind) pair in order of first appearance. Otherwise OS entropy.
    random_bytes: Span(u8) = .{},
};

pub const storey_random_bytes: u32 = random_bytes_flag;
pub const StoreyRow = extern struct { name: Bytes, elevation: f64 };
pub const StoreyRequest = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(StoreyRequest),
    reserved: u64 = 0,
    flags: u32 = 0,
    reserved_flags: u32 = 0,
    building: u64 = 0,
    owner_history: u64 = 0,
    rows: Span(StoreyRow) = .{},
    random_bytes: Bytes = .{},
};

pub const MappedItemColumns = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(MappedItemColumns),
    reserved: u64 = 0,
    body_context: u64 = 0,
    items: Span(u64) = .{},
    transforms: Frames = .{},
    scales: Span(f64) = .{},
    mirrored: Span(u8) = .{},
};

pub const BrepColumns = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(BrepColumns),
    reserved: u64 = 0,
    table_version: u32 = 1,
    encoding: u32 = 0,
    flags: u32 = 0,
    real_width: u32 = 8,
    item_kinds: Span(u8) = .{},
    item_encodings: Span(u8) = .{},
    surface_offsets: Span(u64) = .{},
    curve_offsets: Span(u64) = .{},
    vertex_offsets: Span(u64) = .{},
    edge_offsets: Span(u64) = .{},
    shell_offsets: Span(u64) = .{},
    surface_kinds: Span(u8) = .{},
    surface_real_offsets: Span(u64) = .{},
    surface_reals: Span(f64) = .{},
    surface_int_offsets: Span(u64) = .{},
    surface_ints: Span(u32) = .{},
    curve_kinds: Span(u8) = .{},
    curve_real_offsets: Span(u64) = .{},
    curve_reals: Span(f64) = .{},
    curve_int_offsets: Span(u64) = .{},
    curve_ints: Span(u32) = .{},
    vertex_positions: Span([3]f64) = .{},
    edge_vertices: Span([2]u32) = .{},
    edge_curves: Span(u32) = .{},
    edge_same_sense: Span(u8) = .{},
    shell_closed: Span(u8) = .{},
    shell_face_offsets: Span(u64) = .{},
    face_surfaces: Span(u32) = .{},
    face_same_sense: Span(u8) = .{},
    face_loop_offsets: Span(u64) = .{},
    loop_orientations: Span(u8) = .{},
    loop_outer: Span(u8) = .{},
    loop_edge_offsets: Span(u64) = .{},
    loop_vertices: Span(u32) = .{},
    use_edges: Span(u32) = .{},
    use_orientations: Span(u8) = .{},
};

pub const ProductColumnsV2 = extern struct { base: ProductColumns, attributes: Span(u8) };
const Builder = enum { meshes, swept_solids, products, products_v2, mapped_items, breps, storeys, byog };

fn Request(comptime builder: Builder) type {
    return switch (builder) {
        .byog => ByogRequest,
        .meshes => MeshColumns,
        .swept_solids => SweptSolidColumns,
        .products => ProductColumns,
        .products_v2 => ProductColumnsV2,
        .mapped_items => MappedItemColumns,
        .breps => BrepColumns,
        .storeys => StoreyRequest,
    };
}

const Staged = struct { map_id: u64 = 0, upper_bound: u64 = 0, body_bytes: u64 = 0 };

fn rowCount(comptime builder: Builder, request: *const Request(builder)) u64 {
    return switch (builder) {
        .byog => @as(u64, request.products_count) + request.maps_count,
        .meshes => request.closed.count,
        .swept_solids => request.sweep_kinds.count,
        .products => request.kinds.count,
        .products_v2 => request.base.kinds.count,
        .mapped_items => request.transforms.positions.count,
        .breps => request.item_kinds.count,
        .storeys => request.rows.count,
    };
}

/// Interleave the logical (first vertex, first triangle) pairs for the mesh
/// builder. The terminal offsets must equal the column lengths.
fn meshOffsets(allocator: std.mem.Allocator, request: *const MeshColumns, vertices: u64, triangles: u64, context: *Context) ![]u32 {
    const count = request.closed.count;
    inline for (.{ .{ "vertexOffsets", request.vertex_offsets, vertices }, .{ "triangleOffsets", request.triangle_offsets, triangles } }) |column| {
        if (column[1].count != count + 1) {
            context.column = column[0];
            return error.InvalidMeshColumns;
        }
    }
    const vertex = try request.vertex_offsets.get("vertexOffsets", context);
    const triangle = try request.triangle_offsets.get("triangleOffsets", context);
    const pairs = try allocator.alloc(u32, @intCast(count * 2));
    errdefer allocator.free(pairs);
    for (0..@intCast(count + 1)) |i| {
        inline for (.{ .{ "vertexOffsets", vertex, vertices, 0 }, .{ "triangleOffsets", triangle, triangles, 1 } }) |column| {
            const value = column[1][i];
            const last = i == count;
            if (value > std.math.maxInt(u32) or (last and value != column[2]) or (i == 0 and value != 0) or
                (!last and value >= column[1][i + 1]))
            {
                context.column = column[0];
                context.request_index = i;
                return error.InvalidMeshOffsets;
            }
            if (!last) pairs[i * 2 + column[3]] = @intCast(value);
        }
    }
    return pairs;
}

fn stageMeshes(model: *Owner, request: *const MeshColumns, ids: []u64, context: *Context) !Staged {
    const allocator = model.budget.allocator();
    if (request.reserved_width != 0) return error.InvalidArgument;
    const vertices = request.vertex_count;
    if (vertices > std.math.maxInt(usize) / 24) return error.InvalidMeshColumns;
    const scalars: usize = @intCast(vertices * 3);
    const positions: meshes.Positions = switch (request.position_width) {
        4 => .{ .f32 = try (Span(f32){ .ptr = request.positions, .count = scalars }).get("positions", context) },
        8 => .{ .f64 = try (Span(f64){ .ptr = request.positions, .count = scalars }).get("positions", context) },
        else => {
            context.column = "positionWidth";
            return error.InvalidColumns;
        },
    };
    const triangles = try request.indices.get("indices", context);
    const closed: []const u8 = @ptrCast(try bytesAs(bool, request.closed, "closed", context));
    const offsets = try meshOffsets(allocator, request, vertices, triangles.len, context);
    defer allocator.free(offsets);
    var metrics: meshes.Metrics = .{};
    const flat: []const u32 = if (triangles.len == 0) &.{} else @as([*]const u32, @ptrCast(triangles.ptr))[0 .. triangles.len * 3];
    try meshes.stage(&model.overlay, model.base(), .{
        .positions = positions,
        .indices = flat,
        .offsets = offsets,
        .closed = closed,
    }, ids, &metrics, null);
    return .{ .upper_bound = metrics.upper_bound, .body_bytes = metrics.body_bytes };
}

fn stageSwept(model: *Owner, request: *const SweptSolidColumns, ids: []u64, context: *Context) !Staged {
    var metrics: construct.Metrics = .{};
    try swept.addSweptSolids(&model.overlay, model.base(), .{
        .profile_kinds = try bytesAs(swept.ProfileKind, request.profile_kinds, "profileKinds", context),
        .profile_parameters = try request.profile_parameters.get("profileParameters", context),
        .placements = try request.placements.get("placements", context),
        .kinds = try bytesAs(swept.SweepKind, request.sweep_kinds, "kinds", context),
        .directions = try request.directions.get("directions", context),
        .axis_origins = try request.axis_origins.get("axisOrigins", context),
        .depths_or_angles = try request.depths_or_angles.get("depthsOrAngles", context),
        .ring_points = try request.ring_points.get("ringPoints", context),
        .ring_offsets = try request.ring_offsets.get("ringOffsets", context),
        .profile_ring_offsets = try request.profile_ring_offsets.get("profileRingOffsets", context),
    }, ids, &metrics, null);
    return .{ .upper_bound = metrics.upper_bound, .body_bytes = metrics.body_bytes };
}

fn stageProducts(model: *Owner, request: *const ProductColumns, attributes: ?[]const u8, ids: []u64, placements: []u64, context: *Context) !Staged {
    if (request.flags & ~(product_random_bytes | stable_ids_flag | product_shapes) != 0 or request.reserved_flags != 0) return error.InvalidArgument;
    const stable = request.flags & stable_ids_flag != 0;
    const random = request.flags & product_random_bytes != 0;
    if (stable and random) return error.InvalidArgument;
    const reuse_shapes = request.flags & product_shapes != 0;
    const containers = try request.containers.get("containers", context);
    const kinds = try bytesAs(products.Kind, request.kinds, "kinds", context);
    if (containers.len != kinds.len) {
        context.column = "containers";
        return error.InvalidProductColumns;
    }
    const explicit = stable or random;
    if (!explicit and request.random_bytes.count != 0) return error.InvalidArgument;
    var metrics: construct.Metrics = .{};
    try products.addProducts(&model.overlay, model.base(), .{
        .attributes = attributes,
        .stable_ids = stable,
        .placement_ids = placements,
        .kinds = kinds,
        .placements = try request.placements.get("placements", context),
        .containers = containers,
        .body_context = request.body_context,
        .owner_history = request.owner_history,
        .shapes = if (reuse_shapes) try request.items.get("shapes", context) else null,
        .items = if (reuse_shapes) &.{} else try request.items.get("items", context),
        .item_offsets = try request.item_offsets.get("itemOffsets", context),
        .names = try request.names.get("names", context),
        .name_offsets = try request.name_offsets.get("nameOffsets", context),
        .name_present = try bytesAs(bool, request.name_present, "namePresent", context),
        .random_bytes = if (explicit) try request.random_bytes.get("randomBytes", context) else &.{},
        .fill_random = if (explicit) null else osEntropy,
    }, ids, &metrics, null);
    context.required_bytes = null;
    return .{ .upper_bound = metrics.upper_bound, .body_bytes = metrics.body_bytes };
}

fn stageStoreys(model: *Owner, request: *const StoreyRequest, ids: []u64, placements: []u64, context: *Context) !Staged {
    if (request.flags != stable_ids_flag and request.flags & ~random_bytes_flag != 0 or request.reserved_flags != 0) return error.InvalidArgument;
    var scratch = std.heap.ArenaAllocator.init(model.budget.allocator());
    defer scratch.deinit();
    const allocator = scratch.allocator();
    const input = try request.rows.get("rows", context);
    const rows = try allocator.alloc(authoring.Storey, input.len);
    for (input, rows) |row, *parsed| parsed.* = .{ .name = try row.name.slice(), .elevation = row.elevation };
    const stable = request.flags == stable_ids_flag;
    const required = if (stable) rows.len * 16 else authoring.storeyRandomBytes(rows.len);
    context.required_bytes = required;
    const explicit = stable or request.flags & storey_random_bytes != 0;
    if (!explicit and request.random_bytes.len != 0) return error.InvalidArgument;
    const buffer: []u8 = if (explicit) &.{} else try allocator.alloc(u8, required);
    const random = try entropy(buffer, explicit, request.random_bytes);
    var metrics: construct.Metrics = .{};
    try authoring.addStoreysWithOptions(&model.overlay, model.base(), request.building, rows, request.owner_history, random, ids, &metrics, .{ .placement_ids = placements, .stable_ids = stable });
    return .{ .upper_bound = metrics.upper_bound, .body_bytes = metrics.body_bytes };
}

fn stageMapped(model: *Owner, request: *const MappedItemColumns, ids: []u64, context: *Context) !Staged {
    var metrics: construct.Metrics = .{};
    const map_id = try mapped.addMappedItems(&model.overlay, model.base(), .{
        .body_context = request.body_context,
        .items = try request.items.get("items", context),
        .transforms = try request.transforms.get("transforms", context),
        .scales = try request.scales.get("scales", context),
        .mirrored = try bytesAs(bool, request.mirrored, "mirrored", context),
    }, ids, &metrics, null);
    return .{ .map_id = map_id, .upper_bound = metrics.upper_bound, .body_bytes = metrics.body_bytes };
}

fn stageBreps(model: *Owner, request: *const BrepColumns, ids: []u64, context: *Context) !Staged {
    inline for (.{ .{ "table_version", "tableVersion", 1 }, .{ "flags", "flags", 0 }, .{ "real_width", "realWidth", 8 } }) |field| {
        if (@field(request, field[0]) != field[2]) {
            context.column = field[1];
            return error.InvalidColumns;
        }
    }
    var input: breps.Columns = .{ .encoding = request.encoding };
    inline for (comptime std.meta.fieldNames(@TypeOf(breps.names))) |field|
        @field(input, field) = try @field(request, field).get(@field(breps.names, field), context);
    var metrics: construct.Metrics = .{};
    try breps.addBreps(&model.overlay, model.base(), input, ids, &metrics, null);
    return .{ .upper_bound = metrics.upper_bound, .body_bytes = metrics.body_bytes };
}

fn build(comptime builder: Builder, model: *Owner, request: *const Request(builder), options: Options, token: ?u64, context: *Context) !*Result {
    if (token) |id| try staged(model, id) else try admit(model, options);
    errdefer if (token != null) {
        abortActive(model);
        model.overlay.arena.releaseFreeBulkChunks();
    };
    if (builder == .products_v2) {
        try checkHeader(ProductColumns, &request.base);
        if (request.base.descriptor_size < @sizeOf(ProductColumnsV2)) return error.InvalidArgument;
    } else try checkHeader(Request(builder), request);
    try Cancellation.check(options.cancellation);
    const rows = rowCount(builder, request);
    if (rows > std.math.maxInt(u32)) return error.ResourceLimit;
    // The result owns its row IDs and may outlive the model, so they come
    // from the global allocator but count against the cap during the call.
    const placed = builder == .products or builder == .products_v2 or builder == .storeys;
    const output_bytes = rows * @sizeOf(u64) * @as(u64, if (placed) 2 else 1);
    const retry_mark = model.retryMark();
    model.budget.charge(output_bytes) catch |err| {
        if (err == error.OutOfMemory and token == null and model.recoverFromOom(retry_mark)) {
            try model.budget.charge(output_bytes);
        } else return err;
    };
    defer model.budget.discharge(output_bytes);
    const result = try Result.create(2, 0);
    errdefer result.release();
    result.created_ids = try a.alloc(u64, @intCast(rows));
    if (placed) result.placement_ids = try a.alloc(u64, @intCast(rows));
    const old = model.cursor();
    const saved_context = context.*;
    var attempt: u8 = 0;
    const range, const done = while (true) : (attempt += 1) {
        break stageAndPublishBuilder(builder, model, request, result, old, token, options, context) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and token == null and model.recoverFromOom(retry_mark)) {
                context.* = saved_context;
                continue;
            }
            return err;
        };
    };
    result.created = .{
        .first_id = range.first,
        .record_count = range.count,
        .map_id = done.map_id,
        .row_ids = if (result.created_ids.len == 0) null else result.created_ids.ptr,
        .row_count = result.created_ids.len,
        .upper_bound = done.upper_bound,
        .body_bytes = done.body_bytes,
    };
    return result;
}

fn stageAndPublishBuilder(
    comptime builder: Builder,
    model: *Owner,
    request: *const Request(builder),
    result: *Result,
    old: session.Cursor,
    token: ?u64,
    options: Options,
    context: *Context,
) !struct { edit.bulk.IdRange, Staged } {
    if (token != null) model.overlay.composeBuilders() else try model.overlay.begin();
    // A refused or aborted batch publishes nothing. Its large chunks can
    // only serve another batch, so return them to the owner budget now:
    // both the cap headroom and the cheap output-limit bound drop back.
    errdefer {
        if (token == null) {
            model.overlay.abort();
            if (builder != .breps) model.overlay.arena.releaseFreeBulkChunks();
        }
    }
    var poll: BuilderPoll = .{ .model = model, .token = options.cancellation };
    model.overlay.bulk_cancellation = poll.cancellation();
    defer model.overlay.bulk_cancellation = null;
    const done = (switch (builder) {
        .byog => stageByog(model, request, result.created_ids, context),
        .meshes => stageMeshes(model, request, result.created_ids, context),
        .swept_solids => stageSwept(model, request, result.created_ids, context),
        .products => stageProducts(model, request, null, result.created_ids, result.placement_ids, context),
        .products_v2 => stageProducts(model, &request.base, try request.attributes.get("attributes", context), result.created_ids, result.placement_ids, context),
        .mapped_items => stageMapped(model, request, result.created_ids, context),
        .breps => stageBreps(model, request, result.created_ids, context),
        .storeys => stageStoreys(model, request, result.created_ids, result.placement_ids, context),
    }) catch |err| {
        builderContext(model, context);
        // A concurrent close revokes admission before it waits for the lock.
        return if (err == error.Cancelled and model.isClosed()) error.ClosedModel else err;
    };
    // A composed BYOG batch has ordinary touched IDs. Reserve result storage
    // before publishing, so allocation failure can still abort the transaction.
    if (builder == .byog) {
        if (result.ids.len < model.overlay.pending.?.ids.items.len) {
            result.ids = try a.realloc(result.ids, model.overlay.pending.?.ids.items.len);
        }
    }
    try checkOutputLength(model, done.body_bytes);
    const range = if (token != null) blk: {
        try Cancellation.check(options.cancellation);
        break :blk try model.overlay.finishStagedBuilder(model.base());
    } else (try publish(model, result, old, options)).created_range orelse edit.bulk.IdRange{ .first = 0, .count = 0 };
    return .{ range, done };
}

/// The core builders' chunk poll: the caller's token, or a concurrent
/// close. Close revokes admission without the owner lock, so a build that
/// holds the lock stops within one chunk and close then proceeds.
const BuilderPoll = struct {
    model: *Owner,
    token: ?*Cancellation,

    fn cancellation(self: *const BuilderPoll) edit.EditOverlay.BulkCancellation {
        return .{ .context = self, .requested = requested };
    }
    fn requested(context: *const anyopaque) bool {
        const self: *const BuilderPoll = @ptrCast(@alignCast(context));
        if (self.model.isClosed()) return true;
        Cancellation.check(self.token) catch return true;
        return false;
    }
};

/// Refuse a staged batch that would push the saved output past the u32
/// offset limit (4 GiB), before publication. The committed length is exact.
/// The batch adds its body bytes and, conservatively, one more separator
/// byte per record (CRLF output) and a leading newline.
fn checkOutputLength(model: *Owner, body_bytes: u64) !void {
    const o = &model.overlay;
    const records: u64 = if (o.pending.?.bulk_batch) |batch| batch.ids.count else 0;
    const batch = std.math.add(u64, body_bytes, records + 2) catch return error.OutputTooLarge;
    // Cheap bound first: committed bytes live in the base or in the owner
    // budget, with at most two separator bytes per slot.
    const bound = @as(u64, model.store.owned.len) + model.budget.live + 2 * @as(u64, o.slotHighWater()) + 2;
    if (bound +| batch <= std.math.maxInt(u32)) return;
    const current = try writer.committedLength(model.budget.allocator(), model.base(), o);
    _ = try writer.addOutputLength(current, batch);
}

fn buildAbi(comptime builder: Builder, owner: ?*Owner, request: ?*const Request(builder), input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const req = request orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const allowed = if (builder == .byog) abi.expected_flag else abi.expected_flag | staged_builder_flag;
    const options = abi.readOptions(input, allowed, false) catch |err| return abi.fail(err_out, err, .{});
    const token: ?u64 = if (options.flags & staged_builder_flag == 0) null else blk: {
        if (options.descriptor_size < @sizeOf(BuilderOptions) or abi.expected(options) != null)
            return abi.fail(err_out, error.InvalidArgument, .{});
        const extended: *const BuilderOptions = @ptrCast(input.?);
        break :blk extended.token;
    };
    const model = retain(owner, err_out) orelse return .invalid_argument;
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{ .expected = abi.expected(options), .current = model.overlay.revision };
    target.* = build(builder, model, req, options, token, &context) catch |err| {
        if (!entropyError(err)) context.required_bytes = null;
        return abi.fail(err_out, err, context);
    };
    return .ok;
}

/// One triangulated face set per mesh on IFC4 and later. IFC2X3 writes a
/// faceted Brep for a closed mesh and a face-based surface model otherwise.
pub export fn slopifc_native_edit_triangle_meshes(owner: ?*Owner, request: ?*const MeshColumns, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    return buildAbi(.meshes, owner, request, input, out, err_out);
}
pub export fn slopifc_native_edit_swept_solids(owner: ?*Owner, request: ?*const SweptSolidColumns, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    return buildAbi(.swept_solids, owner, request, input, out, err_out);
}
pub export fn slopifc_native_edit_products_v2(owner: ?*Owner, request: ?*const ProductColumnsV2, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    return buildAbi(.products_v2, owner, request, input, out, err_out);
}

pub export fn slopifc_native_edit_products(owner: ?*Owner, request: ?*const ProductColumns, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    return buildAbi(.products, owner, request, input, out, err_out);
}
pub export fn slopifc_native_edit_storeys(owner: ?*Owner, request: ?*const StoreyRequest, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    return buildAbi(.storeys, owner, request, input, out, err_out);
}
pub export fn slopifc_native_edit_mapped_items(owner: ?*Owner, request: ?*const MappedItemColumns, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    return buildAbi(.mapped_items, owner, request, input, out, err_out);
}

pub export fn slopifc_native_edit_analytic_breps(owner: ?*Owner, request: ?*const BrepColumns, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    return buildAbi(.breps, owner, request, input, out, err_out);
}

pub export fn slopifc_native_edit_result_placement_ids(handle: ?*const Result) ?[*]const u64 {
    const result = handle orelse return null;
    return if (result.placement_ids.len == 0) null else result.placement_ids.ptr;
}

pub export fn slopifc_native_edit_result_created_view(handle: ?*const Result, out: ?*session.CreatedView, capacity: u32) Status {
    const result = handle orelse return .invalid_argument;
    const target = out orelse return .invalid_argument;
    return abi.copyView(session.CreatedView, result.created orelse return .invalid_argument, target, capacity, @sizeOf(session.CreatedView));
}

comptime {
    // Layouts mirrored in include/slopifc_native.h.
    std.debug.assert(@sizeOf(Span(u8)) == 16);
    std.debug.assert(@sizeOf(Frames) == 48);
    std.debug.assert(@sizeOf(HeaderFields) == 56);
    std.debug.assert(@sizeOf(HeaderStamp) == 64);
    std.debug.assert(@sizeOf(Bootstrap) == 272);
    std.debug.assert(@sizeOf(TypedCreate) == 64);
    std.debug.assert(@sizeOf(MeshColumns) == 104);
    std.debug.assert(@sizeOf(SweptSolidColumns) == 208);
    std.debug.assert(@sizeOf(ProductColumns) == 216);
    std.debug.assert(@sizeOf(StoreyRow) == 24);
    std.debug.assert(@sizeOf(StoreyRequest) == 72);
    std.debug.assert(@sizeOf(MappedItemColumns) == 120);
    std.debug.assert(@sizeOf(BrepColumns) == 544);
    std.debug.assert(@sizeOf(session.CreatedView) == 144);
}

test {
    _ = @import("native_edit_create_tests.zig");
}
fn bimRequest(model: *Owner, bytes: Bytes, options: Options, command: bool, context: *Context) !*Result {
    if (command) {
        try admit(model, options);
    } else {
        try model.checkOpen();
        if (model.overlay.pending != null) return error.TransactionActive;
        try model.checkRevision(abi.expected(options));
        try Cancellation.check(options.cancellation);
    }
    const retry_mark = model.retryMark();
    const saved_context = context.*;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        return bimRequestAttempt(model, bytes, options, command, context) catch |err| {
            if (command and err == error.OutOfMemory and attempt == 0 and model.recoverFromOom(retry_mark)) {
                context.* = saved_context;
                continue;
            }
            return err;
        };
    }
}

fn bimRequestAttempt(model: *Owner, bytes: Bytes, options: Options, command: bool, context: *Context) !*Result {
    const old = model.cursor();
    var arena = std.heap.ArenaAllocator.init(model.budget.allocator());
    defer arena.deinit();
    if (command) try model.overlay.begin();
    errdefer if (command) {
        builderContext(model, context);
        context.detail = model.overlay.last_write_failure;
        model.overlay.abort();
    };
    const encoded = try @import("edit/bim_request.zig").run(&.{ .base = model.base(), .o = &model.overlay, .a = arena.allocator() }, try bytes.slice(), command);
    const result = try Result.create(if (command) 2 else 6, if (command) model.overlay.pending.?.ids.items.len else 0);
    errdefer result.release();
    result.bytes = try a.dupe(u8, encoded);
    result.view.bytes = Bytes.from(result.bytes);
    if (command) {
        _ = try publish(model, result, old, options);
    } else {
        result.view.state = model.state();
    }
    return result;
}
fn bimCall(owner: ?*Owner, version: u32, bytes: Bytes, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error, command: bool) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    if (version != 1) return abi.fail(err_out, error.UnsupportedVersion, .{});
    const options = abi.readOptions(input, abi.expected_flag, false) catch |err| return abi.fail(err_out, err, .{});
    const model = retain(owner, err_out) orelse return .invalid_argument;
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{ .expected = abi.expected(options), .current = model.overlay.revision };
    target.* = bimRequest(model, bytes, options, command, &context) catch |err| return abi.fail(err_out, err, context);
    return .ok;
}
pub export fn slopifc_native_edit_bim_query(owner: ?*Owner, version: u32, request: ?[*]const u8, request_len: u64, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    return bimCall(owner, version, .{ .ptr = request, .len = request_len }, input, out, err_out, false);
}
pub export fn slopifc_native_edit_bim_command(owner: ?*Owner, version: u32, request: ?[*]const u8, request_len: u64, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    return bimCall(owner, version, .{ .ptr = request, .len = request_len }, input, out, err_out, true);
}

// Result row IDs contain product IDs followed by one map ID per asset group.
pub const ByogRequest = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(ByogRequest),
    reserved: u64 = 0,
    mode: u32 = 0,
    flags: u32 = 8,
    products_count: u32 = 1,
    maps_count: u32 = 1,
    col_positions: Span(f64) = .{},
    col_indices: Span(u32) = .{},
    col_offsets: Span(u32) = .{},
    col_closed: Span(u8) = .{},
    col_materials: Span(i32) = .{},
    col_rgba: Span([4]f64) = .{},
    col_flags: Span(u8) = .{},
    col_names: Span(u8) = .{},
    col_name_offsets: Span(u64) = .{},
    col_parts: Span(u32) = .{},
    col_groups: Span(u64) = .{},
    col_nodes: Span(u32) = .{},
    col_positions_xyz: Span(construct.Vec3) = .{},
    col_axes: Span(construct.Vec3) = .{},
    col_refs: Span(construct.Vec3) = .{},
    col_scales: Span(construct.Vec3) = .{},
    col_mirrored: Span(u8) = .{},
    col_wire: Span(u8) = .{},
};
fn stageByog(model: *Owner, r: *const ByogRequest, ids: []u64, context: *Context) !Staged {
    if (r.flags & ~@as(u32, 28) != 0 or r.mode > 1) return error.InvalidArgument;
    const byog = @import("edit/bim_request.zig").byog;
    const positions: meshes.Positions = if (r.flags & 4 == 0) .{ .f64 = try r.col_positions.get("positions", context) } else blk: {
        const span: Span(f32) = .{ .ptr = r.col_positions.ptr, .count = r.col_positions.count };
        break :blk .{ .f32 = try span.get("positions", context) };
    };
    const indices = try r.col_indices.get("indices", context);
    const offsets = try r.col_offsets.get("offsets", context);
    const closed = try r.col_closed.get("closed", context);
    const materials = try r.col_materials.get("materials", context);
    const rgba = try r.col_rgba.get("rgba", context);
    const flags = try r.col_flags.get("flags", context);
    const names = try r.col_names.get("names", context);
    const name_offsets = try r.col_name_offsets.get("name_offsets", context);
    const parts = try r.col_parts.get("parts", context);
    const groups = try r.col_groups.get("groups", context);
    const nodes = try r.col_nodes.get("nodes", context);
    const positions_xyz = try r.col_positions_xyz.get("positions_xyz", context);
    const axes = try r.col_axes.get("axes", context);
    const refs = try r.col_refs.get("refs", context);
    const scales = try r.col_scales.get("scales", context);
    const mirrored = try r.col_mirrored.get("mirrored", context);
    const wire = try r.col_wire.get("wire", context);

    for (mirrored, 0..) |v, row| if (v > 1) {
        context.column = "mirrored";
        context.request_index = row;
        return error.InvalidColumns;
    };
    var arena = std.heap.ArenaAllocator.init(model.budget.allocator());
    defer arena.deinit();
    try byog.stage(&.{ .o = &model.overlay, .base = model.base(), .a = arena.allocator() }, .{ .mesh = .{ .positions = positions, .indices = indices, .offsets = offsets, .closed = closed }, .materials = materials, .rgba = rgba, .flags = flags, .names = names, .name_offsets = name_offsets, .parts = parts, .groups = groups, .nodes = nodes, .frames = .{ .positions = positions_xyz, .axes = axes, .ref_directions = refs }, .scales = scales, .mirrored = @ptrCast(mirrored) }, wire, r.mode, r.flags, ids[0..r.products_count], ids[r.products_count..]);
    return .{};
}
pub export fn slopifc_native_edit_byog(owner: ?*Owner, request: ?*const ByogRequest, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    return buildAbi(.byog, owner, request, input, out, err_out);
}
