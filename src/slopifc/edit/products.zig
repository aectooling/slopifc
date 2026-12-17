//! Columnar product occurrences with Body representations and spatial relationships.
const std = @import("std");
const c = @import("construct.zig");
const edit = c.edit;
const properties = @import("properties.zig");
const validateName = @import("authoring.zig").validateName;

pub const Kind = enum(u8) { wall, beam, column, slab, building_element_proxy, furniture, door, window, space };
pub const Columns = struct {
    kinds: []const Kind,
    placements: c.FrameColumns,
    containers: []const u64,
    body_context: u64,
    owner_history: u64 = 0,
    items: []const u64,
    item_offsets: []const u64,
    names: []const u8 = &.{},
    name_offsets: []const u64 = &.{},
    /// Absent when every supplied name is present. An omitted name has a
    /// zero-length span; a present empty name is encoded as ''.
    name_present: []const bool = &.{},
    /// Sixteen bytes per occurrence followed by sixteen per distinct
    /// (container, relationship kind) pair, in order of first appearance.
    /// Extra full blocks are ignored.
    random_bytes: []const u8,
};

const Row = struct { relative_to: u64, kind: c.ShapeKind, next: u32 = no_member };
const Group = struct { placement: u64, first: u32, last: u32, count: u32 };
pub const GroupKey = struct { container: u64, aggregates: bool };
const no_member = std.math.maxInt(u32);

pub fn containerPlacement(o: *edit.EditOverlay, base: edit.Base, id: u64, required_type: ?[]const u8) !u64 {
    const container = c.lookup(o, base, id) orelse return error.InvalidContainer;
    const root = base.schema.entityIndex(required_type orelse if (base.schema == .ifc2x3) "IFCSPATIALSTRUCTUREELEMENT" else "IFCSPATIALELEMENT").?;
    if (container.type_id == edit.unknown_type or !base.schema.isA(container.type_id, root)) return error.InvalidContainer;
    const placement_id = (c.attribute(o, base, container, 5) orelse return error.InvalidContainerPlacement).ref;
    const placement = c.lookup(o, base, placement_id) orelse return error.InvalidContainerPlacement;
    if (placement.type_id != base.schema.entityIndex("IFCLOCALPLACEMENT").?) return error.InvalidContainerPlacement;
    const axis_id = (c.attribute(o, base, placement, 1) orelse return error.InvalidContainerPlacement).ref;
    const axis = c.lookup(o, base, axis_id) orelse return error.InvalidContainerPlacement;
    if (axis.type_id != base.schema.entityIndex("IFCAXIS2PLACEMENT3D").?) return error.InvalidContainerPlacement;
    return placement_id;
}

pub fn guid(random_bytes: []const u8, index: usize) [22]u8 {
    return properties.globalId(random_bytes[index * 16 ..][0..16].*);
}

/// Refuse a GlobalId already used by a live entity. Name the product row
/// whose entropy produced it; a container relationship's block has no row.
fn duplicate(o: *edit.EditOverlay, random_bytes: []const u8, rows: usize, key: [22]u8) error{DuplicateGlobalId} {
    var row: ?u32 = null;
    for (0..rows) |i| if (std.mem.eql(u8, &guid(random_bytes, i), &key)) {
        row = @intCast(i);
        break;
    };
    return c.fail(o, error.DuplicateGlobalId, .{ .row = row, .column = "randomBytes" });
}

const fast_hash = @import("../fast_hash.zig");

pub fn checkGuids(o: *edit.EditOverlay, base: edit.Base, random_bytes: []const u8, rows: usize, count: usize) !void {
    if (count > random_bytes.len / 16) return c.fail(o, error.InsufficientEntropy, .{ .column = "randomBytes", .required_bytes = @as(u64, count) * 16 });
    if (random_bytes.len % 16 != 0) return c.fail(o, error.InvalidEntropyColumns, .{ .column = "randomBytes" });
    var seen: std.HashMapUnmanaged([22]u8, void, fast_hash.BytesContext(22), 80) = .empty;
    defer seen.deinit(o.allocator);
    try seen.ensureTotalCapacity(o.allocator, @intCast(count));
    for (0..count) |i| if (seen.getOrPutAssumeCapacity(guid(random_bytes, i)).found_existing)
        return c.fail(o, error.DuplicateGlobalId, .{ .row = @intCast(i), .column = "randomBytes" });

    if (o.pending) |pending| for (pending.created.items) |created| {
        const state = o.stagedState(base, created.row);
        if (state != .record or !base.schema.isA(state.record.type_id, base.schema.entityIndex("IFCROOT").?)) continue;
        const key = edit.reference.guidFromText(o.bytes(base, state.record)) orelse continue;
        if (seen.contains(key)) return duplicate(o, random_bytes, rows, key);
    };
    try o.ensureReferenceIndexForHelper(base);
    var end = o.slotHighWater();
    if (o.reference_index) |*index| {
        try index.sync(o, base);
        var edited = index.guid_rows.valueIterator();
        while (edited.next()) |id| if (seen.contains(id.*)) return duplicate(o, random_bytes, rows, id.*);
        const check_bulk = try index.hasAnyBulkGuids(o, base);
        const check_base = o.base_rows != 0;
        if (!check_bulk and !check_base) return;
        var base_candidate = false;
        var keys = seen.keyIterator();
        while (keys.next()) |id| {
            if (check_bulk and try index.hasBulkGuid(o, base, id.*)) return duplicate(o, random_bytes, rows, id.*);
            if (check_base and !base_candidate) base_candidate = index.mayHaveGuid(id.*);
        }
        if (!base_candidate) return;
        end = o.base_rows;
    }
    const schema = base.schema;
    const is_root = try o.allocator.alloc(bool, schema.entityCount());
    defer o.allocator.free(is_root);
    const root = schema.entityIndex("IFCROOT").?;
    for (is_root, 0..) |*flag, t| flag.* = schema.isA(@intCast(t), root);
    for (0..end) |row| {
        const state = o.stagedState(base, @intCast(row));
        if (state != .record or state.record.type_id >= is_root.len or !is_root[state.record.type_id]) continue;
        const key = edit.reference.guidFromText(o.bytes(base, state.record)) orelse continue;
        if (seen.contains(key)) return duplicate(o, random_bytes, rows, key);
    }
}

fn nameAt(input: Columns, i: usize) ?[]const u8 {
    if (input.name_offsets.len == 0 or (input.name_present.len != 0 and !input.name_present[i])) return null;
    return c.slice(u8, input.names, input.name_offsets, i);
}

pub fn checkOwnerHistory(o: *edit.EditOverlay, base: edit.Base, id: u64) !void {
    const detail: c.Failure = .{ .column = "ownerHistory", .entity = id };
    if (id != 0) {
        const owner = c.lookup(o, base, id) orelse return c.fail(o, error.InvalidOwnerHistory, detail);
        if (owner.type_id != base.schema.entityIndex("IFCOWNERHISTORY").?) return c.fail(o, error.InvalidOwnerHistory, detail);
    } else if (base.schema == .ifc2x3) return c.fail(o, error.OwnerHistoryRequired, detail);
}

/// Stage one occurrence per row, grouping relationships by container and kind.
pub fn addProducts(o: *edit.EditOverlay, base: edit.Base, input: Columns, ids: []u64, metrics: *c.Metrics, clock: c.Clock) !void {
    if (o.pending == null) return error.NoTransaction;
    errdefer o.abort();
    metrics.* = .{};
    const checks = c.now(clock);
    const count = input.kinds.len;
    if (!base.schemaBound()) return error.AuthoringRequiresSchema;
    if (count == 0 or count > std.math.maxInt(u32) / 4) return c.fail(o, error.InvalidProductColumns, .{ .column = "kinds" });
    if (ids.len != count) return c.fail(o, error.InvalidProductColumns, .{ .column = "ids" });
    if (input.containers.len != count) return c.fail(o, error.InvalidProductColumns, .{ .column = "containers" });
    if (input.items.len > std.math.maxInt(u32)) return c.fail(o, error.InvalidProductColumns, .{ .column = "items" });
    if (!c.offsets(input.item_offsets, count, input.items.len)) return c.fail(o, error.InvalidProductColumns, .{ .column = "itemOffsets" });
    if (input.name_offsets.len == 0) {
        if (input.names.len != 0 or input.name_present.len != 0) return c.fail(o, error.InvalidProductNameColumns, .{ .column = "names" });
    } else if (!c.offsets(input.name_offsets, count, input.names.len) or
        (input.name_present.len != 0 and input.name_present.len != count)) return c.fail(o, error.InvalidProductNameColumns, .{ .column = "names" });
    try input.placements.validate(o, count, "placements");
    try c.bodyContext(o, base, input.body_context);
    try checkOwnerHistory(o, base, input.owner_history);

    const rows = try o.allocator.alloc(Row, count);
    defer o.allocator.free(rows);
    var groups: std.AutoArrayHashMapUnmanaged(GroupKey, Group) = .empty;
    defer groups.deinit(o.allocator);
    var item_check: c.ItemCheck = .{};
    defer item_check.deinit(o.allocator);
    var poller: c.Poller = .of(o);
    for (rows, input.containers, 0..) |*row, container, i| {
        const index: u32 = @intCast(i);
        try poller.tick(1 + input.item_offsets[i + 1] - input.item_offsets[i]);
        const aggregates = input.kinds[i] == .space;
        const group = try groups.getOrPut(o.allocator, .{ .container = container, .aggregates = aggregates });
        if (!group.found_existing) group.value_ptr.* = .{
            .placement = containerPlacement(o, base, container, if (aggregates) "IFCBUILDINGSTOREY" else null) catch |err| return c.fail(o, err, .{ .row = index, .column = "containers", .entity = container }),
            .first = index,
            .last = index,
            .count = 0,
        } else {
            rows[group.value_ptr.last].next = index;
            group.value_ptr.last = index;
        }
        group.value_ptr.count += 1;
        row.* = .{
            .relative_to = group.value_ptr.placement,
            .kind = item_check.shapeKind(o, base, c.slice(u64, input.items, input.item_offsets, i)) catch |err| return c.fail(o, err, .{ .row = index, .column = "items" }),
        };
        if (nameAt(input, i)) |name| {
            validateName(base.schema, name) catch |err| return c.fail(o, err, .{ .row = index, .column = "names" });
        } else if (input.name_offsets.len != 0 and input.name_offsets[i] != input.name_offsets[i + 1])
            return c.fail(o, error.InvalidProductNameColumns, .{ .row = index, .column = "names" });
    }
    try checkGuids(o, base, input.random_bytes, count, count + groups.count());
    metrics.checks_ms = c.now(clock) - checks;

    var plan = try c.Plan.init(o, base);
    defer plan.deinit();

    defer c.endGrowth();
    const extra = @as(u64, input.names.len) * 12 + (@as(u64, input.items.len) + count) * c.ref_bound;
    const frames = input.placements;
    const has_axes = frames.axes.len != 0;
    var out = try plan.encode(@as(u64, count) * (if (has_axes) @as(u64, 8) else 6) + groups.count(), extra, metrics, clock);
    const first_point = out.id();
    for (frames.positions) |point| _ = try out.point(point);
    const first_axis = out.id();
    for (frames.axes) |axis| _ = try out.direction(try c.unit(axis));
    const first_ref = out.id();
    for (frames.ref_directions) |ref_dir| _ = try out.direction(try c.unit(ref_dir));
    const first_placement = out.id();
    for (0..count) |i| try out.placement(first_point + i, if (has_axes) first_axis + i else 0, if (has_axes) first_ref + i else 0);
    const first_local = out.id();
    for (rows, 0..) |row, i| {
        var local = try out.begin(.IFCLOCALPLACEMENT, 0);
        local.ref(row.relative_to);
        local.put(",");
        local.ref(first_placement + i);
        out.finish(&local);
    }
    const first_shape = out.id();
    for (rows, 0..) |row, i| _ = try out.shape(input.body_context, row.kind, c.slice(u64, input.items, input.item_offsets, i));
    const first_definition = out.id();
    for (0..count) |i| {
        var definition = try out.begin(.IFCPRODUCTDEFINITIONSHAPE, 0);
        definition.put("$,$,(");
        definition.ref(first_shape + i);
        definition.put(")");
        out.finish(&definition);
    }
    const first_product = out.id();
    const legacy = base.schema == .ifc2x3;
    for (input.kinds, ids, 0..) |kind, *id, i| {
        const name = nameAt(input, i);
        id.* = out.id();
        var item = try out.begin(switch (kind) {
            .wall => .IFCWALL,
            .beam => .IFCBEAM,
            .column => .IFCCOLUMN,
            .slab => .IFCSLAB,
            .building_element_proxy => .IFCBUILDINGELEMENTPROXY,
            .furniture => if (legacy) .IFCFURNISHINGELEMENT else .IFCFURNITURE,
            .door => .IFCDOOR,
            .window => .IFCWINDOW,
            .space => .IFCSPACE,
        }, if (name) |value| @as(u64, value.len) * 12 else 0);
        rootPrefix(&item, guid(input.random_bytes, i), input.owner_history);
        if (name) |value| item.text(value) else item.put("$");
        item.put(",$,$,");
        item.ref(first_local + i);
        item.put(",");
        item.ref(first_definition + i);
        if (kind == .space) {
            item.put(if (legacy) ",$,.ELEMENT.,.INTERNAL.,$" else ",$,.ELEMENT.,$,$");
        } else {
            item.put(",$"); // Tag.
            if (kind == .door or kind == .window) {
                item.put(",$,$"); // Overall height and width.
                if (!legacy) item.put(",$,$,$");
            } else if (!legacy or kind == .slab or kind == .building_element_proxy) item.put(",$");
        }
        out.finish(&item);
    }
    for (groups.keys(), groups.values(), 0..) |key, group, i| {
        var rel = try out.begin(if (key.aggregates) .IFCRELAGGREGATES else .IFCRELCONTAINEDINSPATIALSTRUCTURE, @as(u64, group.count) * c.ref_bound);
        rootPrefix(&rel, guid(input.random_bytes, count + i), input.owner_history);
        rel.put("$,$,");
        if (key.aggregates) {
            rel.ref(key.container);
            rel.put(",");
        }
        rel.put("(");
        var index = group.first;
        while (true) {
            rel.ref(first_product + index);
            index = rows[index].next;
            if (index == no_member) break;
            rel.put(",");
        }
        rel.put(")");
        if (!key.aggregates) {
            rel.put(",");
            rel.ref(key.container);
        }
        out.finish(&rel);
    }
    out.done();
}

pub fn rootPrefix(item: *c.Record, id: [22]u8, owner: u64) void {
    item.put("'");
    item.put(&id);
    item.put("',");
    item.optionalRef(owner);
    item.put(",");
}
