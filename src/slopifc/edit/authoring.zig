//! Schema-aware from-scratch authoring over the ordinary STEP overlay.
const std = @import("std");
const edit = @import("overlay.zig");
const construct = @import("construct.zig");
const products = @import("products.zig");
const header = @import("header.zig");
const properties = @import("properties.zig");
const records = @import("../parser/record_store.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const siPrefixScale = @import("../units.zig").siPrefixScale;
const Value = edit.values.Value;
const omitted: Value = .omitted;

pub const globalId = properties.globalId;
pub const Vec3 = @import("construct.zig").Vec3;
pub const FrameColumns = @import("construct.zig").FrameColumns;
pub const BulkMetrics = @import("construct.zig").Metrics;
pub const SweptSolidColumns = @import("swept_solids.zig").Columns;
pub const ProductColumns = @import("products.zig").Columns;
pub const ProductKind = @import("products.zig").Kind;
pub const MappedItemColumns = @import("mapped_items.zig").Columns;
pub const addSweptSolids = @import("swept_solids.zig").addSweptSolids;
pub const addProducts = @import("products.zig").addProducts;
pub const addMappedItems = @import("mapped_items.zig").addMappedItems;

pub const Storey = struct {
    name: []const u8,
    /// Building-local Z in project length units.
    elevation: f64,
};

/// Sixteen bytes per storey, followed by sixteen for their aggregate relationship.
pub fn storeyRandomBytes(count: usize) usize {
    return (count + 1) * 16;
}

/// Stage storeys in input order, with placements relative to the building.
pub fn addStoreys(o: *edit.EditOverlay, base: edit.Base, building: u64, storeys: []const Storey, owner_history: u64, random_bytes: []const u8, ids: []u64, metrics: *BulkMetrics) !void {
    return addStoreysWithOptions(o, base, building, storeys, owner_history, random_bytes, ids, metrics, .{});
}

pub const StoreyOptions = struct {
    placement_ids: ?[]u64 = null,
    stable_ids: bool = false,
};

pub fn addStoreysWithOptions(o: *edit.EditOverlay, base: edit.Base, building: u64, storeys: []const Storey, owner_history: u64, random_bytes: []const u8, ids: []u64, metrics: *BulkMetrics, options: StoreyOptions) !void {
    if (o.pending == null) return error.NoTransaction;
    errdefer o.abort();
    metrics.* = .{};
    if (!base.schemaBound()) return error.AuthoringRequiresSchema;
    if (storeys.len == 0 or storeys.len > std.math.maxInt(u32) / 8 or ids.len != storeys.len) return error.InvalidColumns;
    if (options.placement_ids) |placements| if (placements.len != storeys.len) return error.InvalidColumns;
    const parent = products.containerPlacement(o, base, building, "IFCBUILDING") catch |err|
        return construct.fail(o, err, .{ .column = "building", .entity = building });
    try products.checkOwnerHistory(o, base, owner_history);

    var plan = try construct.Plan.init(o, base);
    defer plan.deinit();
    var extra: u64 = @as(u64, storeys.len) * construct.ref_bound;
    for (storeys, 0..) |storey, i| {
        try plan.poller.tick(1);
        const row: u32 = @intCast(i);
        if (storey.name.len == 0) return construct.fail(o, error.InvalidColumns, .{ .row = row, .column = "name" });
        validateName(base.schema, storey.name) catch |err| return construct.fail(o, err, .{ .row = row, .column = "name" });
        if (!std.math.isFinite(storey.elevation)) return construct.fail(o, error.NonFiniteReal, .{ .row = row, .column = "elevation" });
        extra += @as(u64, storey.name.len) * 12;
    }
    const derived = if (options.stable_ids) try products.stableEntropy(o.allocator, random_bytes, storeys.len, 1) else null;
    defer if (derived) |bytes| o.allocator.free(bytes);
    if (derived) |bytes| products.relationshipId(bytes, storeys.len, 0, .aggregates);
    const entropy = derived orelse random_bytes;
    try products.checkGuids(o, base, entropy, storeys.len, storeys.len + 1);

    defer construct.endGrowth();
    var out = try plan.encode(@as(u64, storeys.len) * 4 + 1, extra, metrics, null);
    for (storeys, ids, 0..) |storey, *id, i| {
        const point = try out.point(.{ 0, 0, storey.elevation });
        const axis = out.id();
        try out.placement(point, 0, 0);
        const local_id = out.id();
        if (options.placement_ids) |placements| placements[i] = local_id;
        var local = try out.begin(.IFCLOCALPLACEMENT, 0);
        local.ref(parent);
        local.put(",");
        local.ref(axis);
        out.finish(&local);

        id.* = out.id();
        var item = try out.begin(.IFCBUILDINGSTOREY, @as(u64, storey.name.len) * 12);
        products.rootPrefix(&item, products.guid(entropy, i), owner_history);
        item.text(storey.name);
        item.put(",$,$,");
        item.ref(local_id);
        item.put(",$,$,.ELEMENT.,");
        item.number(storey.elevation);
        out.finish(&item);
    }
    var rel = try out.begin(.IFCRELAGGREGATES, @as(u64, ids.len) * construct.ref_bound);
    products.rootPrefix(&rel, products.guid(entropy, storeys.len), owner_history);
    rel.put("$,$,");
    rel.ref(building);
    rel.put(",(");
    for (ids, 0..) |id, i| {
        if (i != 0) rel.put(",");
        rel.ref(id);
    }
    rel.put(")");
    out.finish(&rel);
    out.done();
}

const exchange_start = "ISO-10303-21;\n";
const header_start = "HEADER;\n";
const empty_description = "FILE_DESCRIPTION((''),'2;1');\n";
const file_name_start = "FILE_NAME('model.ifc','";
const empty_schema = "',(''),(''),'','','');\nFILE_SCHEMA(('";
const empty_trailer = "'));\nENDSEC;\nDATA;\nENDSEC;\nEND-ISO-10303-21;\n";
pub const empty_source_capacity = exchange_start.len + header_start.len + empty_description.len + file_name_start.len +
    header.max_text_length + empty_schema.len + "IFC4X3_ADD2".len + empty_trailer.len;

/// A complete Part 21 envelope with zero DATA records and no provenance stamp.
pub fn emptySource(schema: Schema, timestamp: []const u8, buffer: *[empty_source_capacity]u8) ![]const u8 {
    try header.validateTimestamp(timestamp);
    const name: []const u8 = switch (schema) {
        .ifc2x3 => "IFC2X3",
        .ifc4 => "IFC4",
        .ifc4x3_add2 => "IFC4X3_ADD2",
    };
    var end: usize = 0;
    inline for (.{ exchange_start, header_start, empty_description, file_name_start, timestamp, empty_schema, name, empty_trailer }) |part| {
        @memcpy(buffer[end..][0..part.len], part);
        end += part.len;
    }
    return buffer[0..end];
}

const schemas = std.enums.values(Schema);
fn entityIndex(context: *const anyopaque, name: []const u8) ?u16 {
    const schema: *const Schema = @ptrCast(@alignCast(context));
    return schema.entityIndex(name);
}
fn entityName(context: *const anyopaque, id: u16) []const u8 {
    const schema: *const Schema = @ptrCast(@alignCast(context));
    return schema.entityName(id);
}

/// Construct a deterministic empty base for native authoring tests.
/// The caller owns the store and initializes its EditOverlay with zero rows.
pub fn emptyStore(allocator: std.mem.Allocator, schema: Schema) !records.RecordStore {
    var buffer: [empty_source_capacity]u8 = undefined;
    const source = try emptySource(schema, "1970-01-01T00:00:00Z", &buffer);
    return records.RecordStore.initOwnedWithLookup(allocator, try allocator.dupe(u8, source), .{
        .context = &schemas[@backingInt(schema)],
        .entityIndex = entityIndex,
        .entityCount = schema.entityCount(),
        .entityName = entityName,
    });
}

pub const Spatial = struct {
    site: []const u8,
    building: []const u8,
    storey: []const u8,
};
pub const Owner = struct {
    person: []const u8,
    organization: []const u8,
    application: []const u8,
    application_identifier: []const u8,
    application_version: []const u8,
    timestamp: i64,
};
pub const Options = struct {
    project_name: []const u8,
    /// Only project, site, building and storey IDs are supplied. Derive aggregate IDs from their children.
    stable_ids: bool = false,
    length_prefix: ?[]const u8 = null,
    spatial: ?Spatial = null,
    owner: ?Owner = null,
    header_stamp: ?header.Stamp = null,
};
pub const Result = extern struct {
    project: u64,
    units: u64,
    model_context: u64,
    body_context: u64,
    axis_context: u64,
    site: u64 = 0,
    building: u64 = 0,
    storey: u64 = 0,
    owner_history: u64 = 0,
};

pub fn requiredRandomBytes(spatial: bool) usize {
    return if (spatial) 7 * 16 else 16;
}

fn string(value: []const u8) Value {
    return .{ .string = value };
}
fn ref(id: u64) Value {
    return .{ .ref = id };
}
fn enumeration(name: []const u8) Value {
    return .{ .enumeration = name };
}

pub fn validateName(schema: Schema, name: []const u8) !void {
    const length = std.unicode.utf8CountCodepoints(name) catch return error.InvalidUtf8;
    // IFC2X3 recommends 255 characters, but its EXPRESS strings are unbounded.
    if (schema != .ifc2x3 and length > 255) return error.StringTooLong;
}

fn validateNames(schema: Schema, names: []const []const u8, comptime invalid: anyerror) !void {
    for (names) |name| {
        if (name.len == 0) return invalid;
        try validateName(schema, name);
    }
}

fn createOwner(o: *edit.EditOverlay, base: edit.Base, owner: Owner) !u64 {
    const person = try o.createTyped(base, "IFCPERSON", &.{ omitted, string(owner.person), omitted, omitted, omitted, omitted, omitted, omitted });
    const org = try o.createTyped(base, "IFCORGANIZATION", &.{ omitted, string(owner.organization), omitted, omitted, omitted });
    const user = try o.createTyped(base, "IFCPERSONANDORGANIZATION", &.{ ref(person), ref(org), omitted });
    const app = try o.createTyped(base, "IFCAPPLICATION", &.{
        ref(org), string(owner.application_version), string(owner.application), string(owner.application_identifier),
    });
    return properties.ensureOwnerHistory(o, base, .{ .create_or_reuse = .{ .user = user, .application = app, .timestamp = owner.timestamp } });
}

fn siUnit(o: *edit.EditOverlay, base: edit.Base, unit_type: []const u8, prefix: Value, name: []const u8) !Value {
    return ref(try o.createTyped(base, "IFCSIUNIT", &.{ .derived, enumeration(unit_type), prefix, enumeration(name) }));
}

fn lengthUnitMetres(schema: Schema, name: []const u8) !f64 {
    const table = schema.validationTable();
    const si_unit = schema.entityIndex("IFCSIUNIT").?;
    const descriptor = table.node(schema.validationTypeAt(si_unit, 2)); // IfcSIUnit.Prefix
    if (descriptor.kind != .enumeration or !table.enumContains(descriptor, name)) return error.InvalidBootstrap;
    var buffer: [7]u8 = undefined; // Longest IfcSIPrefix literals have five letters.
    if (name.len > buffer.len - 2) return error.InvalidBootstrap;
    buffer[0] = '.';
    @memcpy(buffer[1..][0..name.len], name);
    buffer[name.len + 1] = '.';
    return siPrefixScale(buffer[0 .. name.len + 2]) orelse error.InvalidBootstrap;
}

fn subcontext(o: *edit.EditOverlay, base: edit.Base, model_context: u64, name: []const u8, view: []const u8) !u64 {
    return o.createTyped(base, "IFCGEOMETRICREPRESENTATIONSUBCONTEXT", &.{
        string(name), string("Model"), .derived, .derived, .derived, .derived, ref(model_context), omitted, enumeration(view), omitted,
    });
}

fn placement(o: *edit.EditOverlay, base: edit.Base, axis: u64, parent: Value) !u64 {
    return o.createTyped(base, "IFCLOCALPLACEMENT", &.{ parent, ref(axis) });
}

fn aggregate(o: *edit.EditOverlay, base: edit.Base, id: []const u8, owner: Value, parent: u64, child: u64) !void {
    _ = try o.createTyped(base, "IFCRELAGGREGATES", &.{ string(id), owner, omitted, omitted, ref(parent), .{ .list = &.{ref(child)} } });
}

/// Stage one project in an empty model. The caller begins and commits the
/// transaction. On error, staging aborts and no entity or header is published.
pub fn bootstrap(o: *edit.EditOverlay, base: edit.Base, options: Options, random_bytes: []const u8) !Result {
    if (o.pending == null) return error.NoTransaction;
    errdefer o.abort();
    if (!base.schemaBound() or base.store.count() != 0 or o.live_count != 0 or o.pending.?.changes.items.len != 0)
        return error.BootstrapRequiresEmptyModel;
    try validateNames(base.schema, &.{options.project_name}, error.InvalidBootstrap);
    if (options.spatial) |spatial| try validateNames(base.schema, &.{ spatial.site, spatial.building, spatial.storey }, error.InvalidBootstrap);
    if (base.schema == .ifc2x3 and options.owner == null) return error.OwnerHistoryRequired;
    if (options.owner) |owner| {
        if (owner.timestamp < 0) return error.InvalidOwnerHistory;
        try validateNames(base.schema, &.{ owner.person, owner.organization, owner.application, owner.application_identifier, owner.application_version }, error.InvalidOwnerHistory);
    }
    const required = requiredRandomBytes(options.spatial != null);
    const derived = if (options.stable_ids and options.spatial != null)
        try products.stableEntropy(o.allocator, random_bytes, 4, 3)
    else
        null;
    defer if (derived) |bytes| o.allocator.free(bytes);
    if (derived) |bytes| for (1..4) |child| products.relationshipId(bytes, child + 3, child, .aggregates);
    const entropy_bytes = derived orelse random_bytes;
    if (entropy_bytes.len < required) return error.InsufficientEntropy;
    if (entropy_bytes.len != required) return error.InvalidBootstrap;
    const prefix = if (options.length_prefix) |name| enumeration(name) else omitted;
    const metres_per_unit = if (options.length_prefix) |name| try lengthUnitMetres(base.schema, name) else 1;

    var ids: [7][22]u8 = undefined;
    for (0..required / 16) |i| {
        ids[i] = globalId(entropy_bytes[i * 16 ..][0..16].*);
        for (ids[0..i]) |existing| {
            if (std.mem.eql(u8, &existing, &ids[i])) return error.DuplicateGlobalId;
        }
    }
    if (options.header_stamp) |stamp| try header.stage(o, base, stamp);
    const owner_id = if (options.owner) |owner| try createOwner(o, base, owner) else 0;
    const owner = if (owner_id != 0) ref(owner_id) else omitted;

    const units = try o.createTyped(base, "IFCUNITASSIGNMENT", &.{.{ .list = &.{
        try siUnit(o, base, "LENGTHUNIT", prefix, "METRE"),
        try siUnit(o, base, "AREAUNIT", omitted, "SQUARE_METRE"),
        try siUnit(o, base, "VOLUMEUNIT", omitted, "CUBIC_METRE"),
        try siUnit(o, base, "PLANEANGLEUNIT", omitted, "RADIAN"),
    } }});
    const point = try o.createTyped(base, "IFCCARTESIANPOINT", &.{.{ .list = &.{ .{ .real64 = 0 }, .{ .real64 = 0 }, .{ .real64 = 0 } } }});
    const axis = try o.createTyped(base, "IFCAXIS2PLACEMENT3D", &.{ ref(point), omitted, omitted });
    const context = try o.createTyped(base, "IFCGEOMETRICREPRESENTATIONCONTEXT", &.{
        omitted, string("Model"), .{ .integer = 3 }, .{ .real64 = 1e-5 / metres_per_unit }, ref(axis), omitted,
    });
    const body = try subcontext(o, base, context, "Body", "MODEL_VIEW");
    const axis_context = try subcontext(o, base, context, "Axis", "GRAPH_VIEW");
    const project = try o.createTyped(base, "IFCPROJECT", &.{
        string(&ids[0]), owner, string(options.project_name), omitted, omitted, omitted, omitted, .{ .list = &.{ref(context)} }, ref(units),
    });
    var result: Result = .{ .project = project, .units = units, .model_context = context, .body_context = body, .axis_context = axis_context, .owner_history = owner_id };

    if (options.spatial) |spatial| {
        const site_at = try placement(o, base, axis, omitted);
        result.site = try o.createTyped(base, "IFCSITE", &.{
            string(&ids[1]), owner, string(spatial.site), omitted, omitted, ref(site_at), omitted, omitted, enumeration("ELEMENT"), omitted, omitted, omitted, omitted, omitted,
        });
        const building_at = try placement(o, base, axis, ref(site_at));
        result.building = try o.createTyped(base, "IFCBUILDING", &.{
            string(&ids[2]), owner, string(spatial.building), omitted, omitted, ref(building_at), omitted, omitted, enumeration("ELEMENT"), omitted, omitted, omitted,
        });
        const storey_at = try placement(o, base, axis, ref(building_at));
        result.storey = try o.createTyped(base, "IFCBUILDINGSTOREY", &.{
            string(&ids[3]), owner, string(spatial.storey), omitted, omitted, ref(storey_at), omitted, omitted, enumeration("ELEMENT"), .{ .real64 = 0 },
        });
        try aggregate(o, base, &ids[4], owner, project, result.site);
        try aggregate(o, base, &ids[5], owner, result.site, result.building);
        try aggregate(o, base, &ids[6], owner, result.building, result.storey);
    }
    return result;
}
