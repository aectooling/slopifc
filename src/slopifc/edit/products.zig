//! Columnar product occurrences with Body representations and spatial relationships.
const std = @import("std");
const c = @import("construct.zig");
const edit = c.edit;
const properties = @import("properties.zig");
const validateName = @import("authoring.zig").validateName;

pub const Kind = enum(u8) { wall, beam, column, slab, building_element_proxy, furniture, door, window, space, member, plate, footing, railing, stair, stair_flight, covering, wall_standard_case, pipe_segment, duct_segment, cable_carrier_segment, cable_segment, element_assembly, roof, ramp, curtain_wall, building_element_part };
pub const Columns = struct {
    kinds: []const Kind,
    /// v1 edit value list of fixed-width rows, see Attributes.
    attributes: ?[]const u8 = null,
    placements: c.FrameColumns,
    containers: []const u64,
    body_context: u64 = 0,
    owner_history: u64 = 0,
    items: []const u64 = &.{},
    item_offsets: []const u64 = &.{},
    /// IFC4 and newer: one existing IfcProductDefinitionShape per occurrence
    /// instead of item ranges. The same definition may occur in multiple rows.
    shapes: ?[]const u64 = null,
    names: []const u8 = &.{},
    name_offsets: []const u64 = &.{},
    /// Absent when every supplied name is present. An omitted name has a
    /// zero-length span; a present empty name is encoded as ''.
    name_present: []const bool = &.{},
    /// Sixteen bytes per occurrence followed by sixteen per distinct
    /// (container, relationship kind) pair, in order of first appearance.
    /// Extra full blocks are ignored.
    random_bytes: []const u8,
    /// Native callers can defer OS entropy until the relationship groups
    /// are known. Supplied entropy and WASM use the same grouping below.
    fill_random: ?*const fn ([]u8) error{MissingEntropy}!void = null,
    /// Exactly one big-endian 128-bit GlobalId per product. Relationships
    /// receive a deterministic ID derived from the first member of each group.
    stable_ids: bool = false,
    placement_ids: ?[]u64 = null,
};

const Row = struct { layout: *const Layout, relative_to: u64, kind: ?c.ShapeKind, definition_id: u64 = 0, next: u32 = no_member };
pub const Relation = enum {
    aggregates,
    adheres,
    contained,
    voids,

    fn record(self: Relation) c.RecordKind {
        return switch (self) {
            .aggregates => .IFCRELAGGREGATES,
            .adheres => .IFCRELADHERESTOELEMENT,
            .contained => .IFCRELCONTAINEDINSPATIALSTRUCTURE,
            .voids => .IFCRELVOIDSELEMENT,
        };
    }
};
const Group = struct { relation: Relation, placement: u64, first: u32, last: u32, count: u32 };
const GroupKey = struct {
    container: u64,
    relation: Relation,
    /// IfcRelVoidsElement has one related feature, never a list.
    void_row: u32 = no_member,
};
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

/// Keep the old entropy contract separate. A stable batch includes only
/// occurrence IDs. Derive each relationship from its first occurrence with a
/// distinct domain, independent of internal record counts and Express IDs.
pub fn stableEntropy(a: std.mem.Allocator, bits: []const u8, rows: usize, groups: usize) ![]u8 {
    if (bits.len % 16 != 0 or bits.len / 16 != rows) return error.InvalidEntropyColumns;
    const buffer = try a.alloc(u8, try std.math.mul(usize, rows + groups, 16));
    @memcpy(buffer[0..bits.len], bits);
    return buffer;
}

pub fn relationshipId(bytes: []u8, index: usize, member: usize, relation: Relation) void {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(switch (relation) {
        .aggregates => "slopifc/IfcRelAggregates/v1",
        .adheres => "slopifc/IfcRelAdheresToElement/v1",
        .contained => "slopifc/IfcRelContainedInSpatialStructure/v1",
        .voids => "slopifc/IfcRelVoidsElement/v1",
    });
    hash.update(bytes[member * 16 ..][0..16]);
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    @memcpy(bytes[index * 16 ..][0..16], digest[0..16]);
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

    // The reference index tracks every staged root, including composed
    // builders. Only the scan fallback needs to visit pending creations.
    try o.ensureReferenceIndexForHelper(base);
    var end = edit.reference.bound(o);
    if (o.reference_index) |*index| {
        const mem_mod = @import("memory.zig");
        const indexed_end: error{ OutOfMemory, DuplicateGlobalId }!?u32 = blk: {
            const borrow_guard = mem_mod.borrowReferenceIndex();
            defer borrow_guard.release();
            index.sync(o, base) catch |err| break :blk err;
            var fresh = seen.keyIterator();
            while (fresh.next()) |id| if (index.stagedGuidCount(id.*) != 0) break :blk duplicate(o, random_bytes, rows, id.*);
            const check_bulk = index.hasAnyBulkGuids(o, base) catch |err| break :blk err;
            const check_base = o.base_rows != 0;
            if (!check_bulk and !check_base) break :blk @as(?u32, null);
            var base_candidate = false;
            var keys = seen.keyIterator();
            while (keys.next()) |id| {
                if (check_bulk and (index.hasBulkGuid(o, base, id.*) catch |err| break :blk err)) break :blk duplicate(o, random_bytes, rows, id.*);
                if (check_base and !base_candidate) base_candidate = index.mayHaveBaseGuid(id.*);
            }
            if (!base_candidate) break :blk @as(?u32, null);
            break :blk @as(?u32, o.base_rows);
        };
        if (indexed_end) |maybe_end| {
            end = maybe_end orelse return;
        } else |err| {
            if (err == error.OutOfMemory and mem_mod.is_wasm and !mem_mod.referenceIndexBorrowed()) {
                o.reclaimReferenceIndexInPlace();
                _ = mem_mod.reclaimUnusedPages();
            } else return err;
        }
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

fn recordKind(kind: Kind, legacy: bool) c.RecordKind {
    return switch (kind) {
        .wall => .IFCWALL,
        .beam => .IFCBEAM,
        .column => .IFCCOLUMN,
        .slab => .IFCSLAB,
        .building_element_proxy => .IFCBUILDINGELEMENTPROXY,
        .furniture => if (legacy) .IFCFURNISHINGELEMENT else .IFCFURNITURE,
        .door => .IFCDOOR,
        .window => .IFCWINDOW,
        .space => .IFCSPACE,
        .member => .IFCMEMBER,
        .plate => .IFCPLATE,
        .footing => .IFCFOOTING,
        .railing => .IFCRAILING,
        .stair => .IFCSTAIR,
        .stair_flight => .IFCSTAIRFLIGHT,
        .covering => .IFCCOVERING,
        .wall_standard_case => .IFCWALLSTANDARDCASE,
        .pipe_segment => .IFCPIPESEGMENT,
        .duct_segment => .IFCDUCTSEGMENT,
        .cable_carrier_segment => .IFCCABLECARRIERSEGMENT,
        .cable_segment => .IFCCABLESEGMENT,
        .element_assembly => .IFCELEMENTASSEMBLY,
        .roof => .IFCROOF,
        .ramp => .IFCRAMP,
        .curtain_wall => .IFCCURTAINWALL,
        .building_element_part => .IFCBUILDINGELEMENTPART,
    };
}

const Value = edit.values.Value;
const Attributes = struct {
    type_name: Value = .omitted,
    tag: Value = .omitted,
    object_type: Value = .omitted,
    predefined: Value = .omitted,
    long_name: Value = .omitted,
    height: Value = .omitted,
    width: Value = .omitted,
    shapes: []const Value = &.{},

    fn extra(self: Attributes) u64 {
        var bytes: u64 = if (self.height != .omitted or self.width != .omitted) 64 else 0;
        for ([_]Value{ self.tag, self.object_type, self.long_name, self.predefined }) |v| switch (v) {
            .string => |value| bytes += @as(u64, value.len) * 12,
            .enumeration => |value| bytes += value.len,
            else => {},
        };
        return bytes;
    }
};

/// Resolve the schema's attribute order and missing-value defaults just once
/// per distinct product class. Values and enum literals still vary by row.
const Layout = struct {
    type_id: u16,
    slots: []const Slot,
    space: bool,
    voids: bool,
    surface_feature: bool,

    const Field = enum { none, tag, predefined, long_name, height, width };
    const Slot = struct {
        name: []const u8,
        field: Field,
        fallback: ?[]const u8,
        enumeration: ?u16,

        fn value(slot: Slot, attrs: *const Attributes) Value {
            return switch (slot.field) {
                .none => .omitted,
                inline else => |field| @field(attrs, @tagName(field)),
            };
        }
    };

    fn init(a: std.mem.Allocator, base: edit.Base, name: []const u8) !*const Layout {
        const schema = base.schema;
        const t = schema.entityIndex(name) orelse return error.UnsupportedAuthoringType;
        const space = t == schema.entityIndex("IFCSPACE").?;
        const voids = schema.isA(t, schema.entityIndex("IFCFEATUREELEMENTSUBTRACTION").?);
        const surface_feature = if (schema.entityIndex("IFCSURFACEFEATURE")) |sf| schema.isA(t, sf) else false;
        if (schema.isAbstract(t) or (!space and !schema.isA(t, schema.entityIndex("IFCELEMENT").?)))
            return error.UnsupportedAuthoringType;
        // Other features need IfcRelProjectsElement.
        if (!voids and !surface_feature and schema.isA(t, schema.entityIndex("IFCFEATUREELEMENT").?)) return error.UnsupportedAuthoringType;
        const slots = try a.alloc(Slot, schema.totalAttributeCount(t) - 7);
        const table = schema.validationTable();
        const derived = schema.derivedSlotMask(t);
        for (slots, 7..) |*slot, offset| {
            const index: u16 = @intCast(offset);
            if (index < 64 and derived & (@as(u64, 1) << @intCast(index)) != 0) {
                slot.* = .{ .name = "", .field = .none, .fallback = "*", .enumeration = null };
                continue;
            }
            const key = schema.attributeNameAt(t, index) orelse return error.UnsupportedAuthoringType;
            const eq = std.ascii.eqlIgnoreCase;
            // In IFC2X3, classes such as IfcTransportElement name their
            // predefined-type enum attribute `OperationType` (renamed to
            // `PredefinedType` in IFC4); map it to `predefinedTypes`.
            const field: Field = if (eq(key, "Tag"))
                .tag
            else if (eq(key, "PredefinedType") or eq(key, "ShapeType") or (schema == .ifc2x3 and eq(key, "OperationType")))
                .predefined
            else if (eq(key, "LongName"))
                .long_name
            else if (eq(key, "OverallHeight"))
                .height
            else if (eq(key, "OverallWidth"))
                .width
            else
                .none;
            const type_id = schema.validationTypeAt(t, index);
            const node = table.node(type_id);
            const fallback: ?[]const u8 = if (space and eq(key, "CompositionType")) ".ELEMENT." else if (eq(key, "InteriorOrExteriorSpace")) ".INTERNAL." else if (schema.attributeOptionalAt(t, index)) "$" else if (node.kind == .enumeration and table.enumContains(node, "NOTDEFINED")) ".NOTDEFINED." else null;
            slot.* = .{ .name = key, .field = field, .fallback = fallback, .enumeration = if (node.kind == .enumeration) type_id else null };
        }
        const layout = try a.create(Layout);
        layout.* = .{ .type_id = t, .slots = slots, .space = space, .voids = voids, .surface_feature = surface_feature };
        return layout;
    }

    fn validate(layout: *const Layout, o: *edit.EditOverlay, base: edit.Base, attrs: *const Attributes, row_index: u32) !void {
        const entity_name = base.schema.entityName(layout.type_id);
        var missing_count: usize = 0;
        for (layout.slots) |slot| {
            if (slot.value(attrs) == .omitted and slot.fallback == null) missing_count += 1;
        }
        if (missing_count != 0) {
            const schema_name: []const u8 = switch (base.schema) {
                .ifc2x3 => "IFC2X3",
                .ifc4 => "IFC4",
                .ifc4x3_add2 => "IFC4X3_ADD2",
            };
            var buf: [256]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            w.print("{s} in {s} requires ", .{ entity_name, schema_name }) catch {};
            var first = true;
            for (layout.slots) |slot| {
                if (slot.value(attrs) == .omitted and slot.fallback == null) {
                    if (!first) w.writeAll(", ") catch {};
                    w.writeAll(slot.name) catch {};
                    first = false;
                }
            }
            w.writeAll(", which addProducts has no column for") catch {};
            return c.fail(o, error.UnsupportedAuthoringType, (c.Failure{
                .row = row_index,
                .column = if (attrs.type_name == .string) "typeNames" else "kinds",
                .entity_type = entity_name,
            }).withMessage(buf[0..w.end]));
        }
        var matched: [5]bool = .{ false, false, false, false, false };
        for (layout.slots) |slot| {
            const value = slot.value(attrs);
            if (value == .omitted) continue;
            switch (slot.field) {
                .tag => matched[0] = true,
                .predefined => matched[1] = true,
                .long_name => matched[2] = true,
                .height => matched[3] = true,
                .width => matched[4] = true,
                .none => {},
            }
            if (value == .enumeration) {
                const table = base.schema.validationTable();
                if (slot.enumeration == null or !table.enumContains(table.node(slot.enumeration.?), value.enumeration)) {
                    return c.fail(o, error.InvalidProductColumns, (c.Failure{
                        .row = row_index,
                        .column = "predefinedTypes",
                        .entity_type = entity_name,
                    }).withDetail(value.enumeration));
                }
            }
        }
        const values_arr = [_]Value{ attrs.tag, attrs.predefined, attrs.long_name, attrs.height, attrs.width };
        const names_arr = [_][]const u8{ "tags", "predefinedTypes", "longNames", "overallHeights", "overallWidths" };
        const ifc_names_arr = [_][]const u8{ "Tag", "PredefinedType", "LongName", "OverallHeight", "OverallWidth" };
        for (values_arr, names_arr, ifc_names_arr, matched) |v, col_name, ifc_name, ok| {
            if (v != .omitted and !ok) {
                var buf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "{s} has no {s}", .{ entity_name, ifc_name }) catch "";
                return c.fail(o, error.InvalidProductColumns, (c.Failure{
                    .row = row_index,
                    .column = col_name,
                    .entity_type = entity_name,
                }).withMessage(msg));
            }
        }
    }

    fn write(layout: *const Layout, attrs: *const Attributes, item: *c.Record) void {
        for (layout.slots) |slot| {
            item.put(",");
            const value = slot.value(attrs);
            if (value == .omitted) item.put(slot.fallback.?) else writeAttribute(item, value);
        }
    }
};

const LayoutCache = struct {
    arena: std.heap.ArenaAllocator,
    names: std.StringHashMapUnmanaged(*const Layout) = .empty,
    kinds: std.EnumArray(Kind, ?*const Layout) = .initFill(null),

    fn resolve(self: *LayoutCache, base: edit.Base, kind: Kind, type_name: Value) !*const Layout {
        const a = self.arena.allocator();
        if (type_name == .string) {
            const entry = try self.names.getOrPut(a, type_name.string);
            if (!entry.found_existing) entry.value_ptr.* = try Layout.init(a, base, type_name.string);
            return entry.value_ptr.*;
        }
        if (self.kinds.get(kind)) |cached| return cached;
        const layout = try Layout.init(a, base, @tagName(recordKind(kind, base.schema == .ifc2x3)));
        self.kinds.set(kind, layout);
        return layout;
    }
};

fn writeAttribute(item: *c.Record, value: Value) void {
    switch (value) {
        .omitted => item.put("$"),
        .string => |str| item.text(str),
        .real64 => |v| item.number(v),
        .enumeration => |str| {
            item.put(".");
            for (str) |char| item.put(&.{std.ascii.toUpper(char)});
            item.put(".");
        },
        else => unreachable,
    }
}

fn attributesAt(rows: []const Value, i: usize) Attributes {
    if (rows.len == 0) return .{};
    const v = rows[i].list;
    return .{ .type_name = v[0], .tag = v[1], .object_type = v[2], .predefined = v[3], .long_name = v[4], .height = v[5], .width = v[6], .shapes = if (v[7] == .list) v[7].list else &.{} };
}

const ShapeOwners = std.AutoHashMapUnmanaged(u64, u32);

/// IfcShapeModel.WR11 allows exactly one owner. Check the entire batch
/// before emitting definitions, including references in the current transaction.
fn checkShapeOwners(o: *edit.EditOverlay, base: edit.Base, shapes: *const ShapeOwners, poller: *c.Poller) !void {
    if (shapes.count() == 0) return;
    const schema = base.schema;
    const product = schema.entityIndex("IFCPRODUCTREPRESENTATION").?;
    const aspect = schema.entityIndex("IFCSHAPEASPECT").?;
    const map = schema.entityIndex("IFCREPRESENTATIONMAP").?;
    try o.ensureReferenceIndexForHelper(base);
    if (o.reference_index != null) {
        const mem_mod = @import("memory.zig");
        const indexed_ok = blk: {
            const borrow_guard = mem_mod.borrowReferenceIndex();
            defer borrow_guard.release();
            var it = shapes.iterator();
            while (it.next()) |shape| {
                try poller.tick(1);
                const holders = o.referenceHolders(base, shape.key_ptr.*, o.allocator) catch |err| {
                    if (err == error.OutOfMemory and mem_mod.is_wasm) break :blk false;
                    return err;
                };
                defer o.allocator.free(holders);
                for (holders) |holder| {
                    const entry = c.lookup(o, base, holder) orelse continue;
                    const t = entry.type_id;
                    if (t == aspect or t == map or schema.isA(t, product)) return c.fail(o, error.InvalidProductColumns, .{ .row = shape.value_ptr.*, .column = "extraRepresentations", .entity = shape.key_ptr.* });
                }
            }
            break :blk true;
        };
        if (indexed_ok) return;
        if (mem_mod.referenceIndexBorrowed()) return error.OutOfMemory;
        o.reclaimReferenceIndexInPlace();
        _ = mem_mod.reclaimUnusedPages();
    }
    // In scan mode (or after WASM OOM fallback), walk the model once.
    for (0..edit.reference.bound(o)) |r| {
        try poller.tick(1);
        const state = o.stagedState(base, @intCast(r));
        if (state != .record) continue;
        const t = state.record.type_id;
        if (t != aspect and t != map and !schema.isA(t, product)) continue;
        var refs = @import("ref_scan.zig").Scanner.init(o.bytes(base, state.record));
        while (refs.next()) |id| if (shapes.get(id)) |row| return c.fail(o, error.InvalidProductColumns, .{ .row = row, .column = "extraRepresentations", .entity = id });
    }
}

fn checkAttributes(o: *edit.EditOverlay, base: edit.Base, cache: *LayoutCache, shapes: *ShapeOwners, rows: []const Value, i: usize, kind: Kind, reuse_shapes: bool) !*const Layout {
    const schema = base.schema;
    const row_index: u32 = @intCast(i);
    if (rows.len != 0) {
        if (rows[i] != .list or rows[i].list.len != 8) return c.fail(o, error.InvalidProductColumns, .{ .row = row_index, .column = "attributes" });
        const v = rows[i].list;
        const string_cols = [_][]const u8{ "typeNames", "tags", "objectTypes", "longNames" };
        for ([_]usize{ 0, 1, 2, 4 }, string_cols) |k, col| {
            if (v[k] == .omitted) continue;
            if (v[k] != .string) return c.fail(o, error.InvalidProductColumns, .{ .row = row_index, .column = col });
            validateName(schema, v[k].string) catch |err| return c.fail(o, err, .{ .row = row_index, .column = col });
        }
        if (v[3] != .omitted and v[3] != .enumeration) return c.fail(o, error.InvalidProductColumns, .{ .row = row_index, .column = "predefinedTypes" });
        if (v[3] == .enumeration and !edit.values.identifier(v[3].enumeration))
            return c.fail(o, error.InvalidProductColumns, (c.Failure{ .row = row_index, .column = "predefinedTypes" }).withMessage("invalid enumeration identifier"));
        if (v[3] == .enumeration and std.ascii.eqlIgnoreCase(v[3].enumeration, "USERDEFINED") and v[2] == .omitted)
            return c.fail(o, error.InvalidProductColumns, (c.Failure{ .row = row_index, .column = "objectTypes" }).withDetail("USERDEFINED"));
        for (v[5..7], [_][]const u8{ "overallHeights", "overallWidths" }) |dim, col| {
            if (dim == .omitted) continue;
            if (dim != .real64) return c.fail(o, error.InvalidProductColumns, .{ .row = row_index, .column = col });
            if (!std.math.isFinite(dim.real64))
                return c.fail(o, error.InvalidProductColumns, (c.Failure{ .row = row_index, .column = col }).withMessage("non-finite dimension"));
            if (dim.real64 <= 0)
                return c.fail(o, error.InvalidProductColumns, .{ .row = row_index, .column = col });
        }
        if (v[7] != .omitted and (reuse_shapes or v[7] != .list)) return c.fail(o, error.InvalidProductColumns, .{ .row = row_index, .column = "extraRepresentations" });
    }
    const attrs = attributesAt(rows, i);
    const layout = cache.resolve(base, kind, attrs.type_name) catch |err| return c.fail(o, err, .{ .row = row_index, .column = if (attrs.type_name == .string) "typeNames" else "kinds" });
    if ((kind == .space) != layout.space) return c.fail(o, error.UnsupportedAuthoringType, .{ .row = row_index, .column = "typeNames" });
    for (attrs.shapes) |shape| {
        if (shape != .ref or shape.ref == 0) return c.fail(o, error.InvalidProductColumns, .{ .row = row_index, .column = "extraRepresentations" });
        const entry = c.lookup(o, base, shape.ref) orelse return c.fail(o, error.InvalidProductColumns, .{ .row = row_index, .column = "extraRepresentations", .entity = shape.ref });
        if (entry.type_id != schema.entityIndex("IFCSHAPEREPRESENTATION").?) return c.fail(o, error.InvalidProductColumns, .{ .row = row_index, .column = "extraRepresentations", .entity = shape.ref, .entity_type = if (entry.type_id != edit.unknown_type) schema.entityName(entry.type_id) else "" });
        const slot = try shapes.getOrPut(o.allocator, shape.ref);
        if (slot.found_existing) return c.fail(o, error.InvalidProductColumns, .{ .row = row_index, .column = "extraRepresentations", .entity = shape.ref });
        slot.value_ptr.* = row_index;
    }
    try layout.validate(o, base, &attrs, row_index);
    return layout;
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
    if (ids.len != count or (input.placement_ids != null and input.placement_ids.?.len != count)) return c.fail(o, error.InvalidProductColumns, .{ .column = "ids" });
    if (input.containers.len != count) return c.fail(o, error.InvalidProductColumns, .{ .column = "containers" });
    if (input.shapes) |shapes| {
        if (base.schema == .ifc2x3) return c.fail(o, error.InvalidProductColumns, (c.Failure{ .column = "shapes" }).withMessage("Shapes requires IFC4 or IFC4X3"));
        if (shapes.len != count) return c.fail(o, error.InvalidProductColumns, .{ .column = "shapes" });
        if (input.items.len != 0) return c.fail(o, error.InvalidProductColumns, .{ .column = "items" });
        if (input.item_offsets.len != 0) return c.fail(o, error.InvalidProductColumns, .{ .column = "itemOffsets" });
    } else {
        if (input.items.len > std.math.maxInt(u32)) return c.fail(o, error.InvalidProductColumns, .{ .column = "items" });
        if (!c.offsets(input.item_offsets, count, input.items.len)) return c.fail(o, error.InvalidProductColumns, .{ .column = "itemOffsets" });
    }
    if (input.name_offsets.len == 0) {
        if (input.names.len != 0 or input.name_present.len != 0) return c.fail(o, error.InvalidProductNameColumns, .{ .column = "names" });
    } else if (!c.offsets(input.name_offsets, count, input.names.len) or
        (input.name_present.len != 0 and input.name_present.len != count)) return c.fail(o, error.InvalidProductNameColumns, .{ .column = "names" });
    try input.placements.validate(o, count, "placements");
    if (input.items.len != 0 or input.body_context != 0) try c.bodyContext(o, base, input.body_context);
    try checkOwnerHistory(o, base, input.owner_history);

    var decoded = if (input.attributes) |bytes|
        edit.values.decodeUnchecked(o.allocator, bytes) catch |err| return c.fail(o, err, .{ .column = "attributes" })
    else
        null;
    defer if (decoded) |*tree| tree.deinit();
    const attributes: []const Value = if (decoded) |tree| blk: {
        if (tree.value != .list or tree.value.list.len != count) return c.fail(o, error.InvalidProductColumns, .{ .column = "attributes" });
        break :blk tree.value.list;
    } else &.{};
    // Cache the schema lookup and constant suffix per kind on the common
    // path without attribute overrides. The first record owns the suffix
    // bytes in the batch arena, whose chunks stay stable through encoding.
    var cache: LayoutCache = .{ .arena = std.heap.ArenaAllocator.init(o.allocator) };
    defer cache.arena.deinit();
    var suffix_cache = std.EnumArray(Kind, ?[]const u8).initFill(null);
    const subtraction = base.schema.entityIndex("IFCFEATUREELEMENTSUBTRACTION").?;
    var shape_owners: ShapeOwners = .empty;
    defer shape_owners.deinit(o.allocator);
    var attribute_bytes: u64 = 0;
    const rows = try o.allocator.alloc(Row, count);
    defer o.allocator.free(rows);
    var groups: std.AutoArrayHashMapUnmanaged(GroupKey, Group) = .empty;
    defer groups.deinit(o.allocator);
    var item_check: c.ItemCheck = .{};
    defer item_check.deinit(o.allocator);
    var poller: c.Poller = .of(o);
    var body_shape_count: u64 = 0;
    var definition_count: u64 = 0;
    const definition_type = base.schema.entityIndex("IFCPRODUCTDEFINITIONSHAPE").?;
    for (rows, input.containers, 0..) |*row, container, i| {
        const index: u32 = @intCast(i);
        const row_items = if (input.shapes == null) c.slice(u64, input.items, input.item_offsets, i) else &.{};
        try poller.tick(1 + row_items.len);
        const kind = input.kinds[i];
        const cached = if (attributes.len == 0) cache.kinds.get(kind) else null;
        const layout = cached orelse checkAttributes(o, base, &cache, &shape_owners, attributes, i, kind, input.shapes != null) catch |err| return c.fail(o, err, .{ .row = index, .column = if (attributes.len == 0) "kinds" else "attributes" });
        const voids = layout.voids;
        const attrs = attributesAt(attributes, i);
        attribute_bytes += attrs.extra() + @as(u64, attrs.shapes.len) * c.ref_bound;
        const aggregates = input.kinds[i] == .space;
        const parent = c.lookup(o, base, container);
        const part = !aggregates and parent != null and parent.?.type_id != edit.unknown_type and base.schema.isA(parent.?.type_id, base.schema.entityIndex("IFCELEMENT").?);
        const has_adheres = base.schema.entityIndex("IFCRELADHERESTOELEMENT") != null;
        if (voids and (!part or base.schema.isA(parent.?.type_id, subtraction))) return c.fail(o, error.InvalidContainer, .{ .row = index, .column = "containers", .entity = container });
        if (layout.surface_feature and has_adheres and !part) return c.fail(o, error.InvalidContainer, .{ .row = index, .column = "containers", .entity = container });
        const relation: Relation = if (voids)
            .voids
        else if (layout.surface_feature and part)
            if (has_adheres) .adheres else .aggregates
        else if (aggregates or part)
            .aggregates
        else
            .contained;
        const group = try groups.getOrPut(o.allocator, .{ .container = container, .relation = relation, .void_row = if (voids) index else no_member });
        if (!group.found_existing) {
            // Element parents (e.g. stairs and assemblies) decompose into
            // parts. Spaces nest inside any spatial structure element.
            group.value_ptr.* = .{
                .relation = relation,
                .placement = containerPlacement(o, base, container, if (aggregates) "IFCSPATIALSTRUCTUREELEMENT" else if (part) "IFCELEMENT" else null) catch |err| return c.fail(o, err, .{ .row = index, .column = "containers", .entity = container }),
                .first = index,
                .last = index,
                .count = 0,
            };
        } else {
            rows[group.value_ptr.last].next = index;
            group.value_ptr.last = index;
        }
        group.value_ptr.count += 1;
        const shape_kind: ?c.ShapeKind = if (row_items.len == 0)
            null
        else
            item_check.shapeKind(o, base, row_items) catch |err| return c.fail(o, err, .{ .row = index, .column = "items" });
        if (shape_kind != null) body_shape_count += 1;
        if (shape_kind != null or attrs.shapes.len != 0) definition_count += 1;
        row.* = .{
            .layout = layout,
            .relative_to = group.value_ptr.placement,
            .kind = shape_kind,
        };
        if (input.shapes) |shapes| {
            const id = shapes[i];
            const failure: c.Failure = .{ .row = index, .column = "shapes", .entity = id };
            const entry = c.lookup(o, base, id) orelse return c.fail(o, error.InvalidProductColumns, failure);
            if (entry.type_id != definition_type) return c.fail(o, error.InvalidProductColumns, failure.withMessage("expected IfcProductDefinitionShape"));
            row.definition_id = id;
        }
        if (nameAt(input, i)) |name| {
            validateName(base.schema, name) catch |err| return c.fail(o, err, .{ .row = index, .column = "names" });
        } else if (input.name_offsets.len != 0 and input.name_offsets[i] != input.name_offsets[i + 1])
            return c.fail(o, error.InvalidProductNameColumns, .{ .row = index, .column = "names" });
    }
    try checkShapeOwners(o, base, &shape_owners, &poller);
    const derived = if (input.stable_ids) try stableEntropy(o.allocator, input.random_bytes, count, groups.count()) else null;
    defer if (derived) |bytes| o.allocator.free(bytes);
    if (derived) |bytes| {
        for (groups.values(), 0..) |group, i| relationshipId(bytes, count + i, group.first, group.relation);
    }
    const generated = if (input.fill_random) |fill| blk: {
        if (input.random_bytes.len != 0 or input.stable_ids) return error.InvalidEntropyColumns;
        const required = try std.math.mul(usize, count + groups.count(), 16);
        const bytes = try o.allocator.alloc(u8, required);
        errdefer o.allocator.free(bytes);
        fill(bytes) catch |err| return c.fail(o, err, .{ .column = "randomBytes", .required_bytes = required });
        break :blk bytes;
    } else null;
    defer if (generated) |bytes| o.allocator.free(bytes);
    const entropy = generated orelse derived orelse input.random_bytes;
    try checkGuids(o, base, entropy, count, count + groups.count());
    metrics.checks_ms = c.now(clock) - checks;

    var plan = try c.Plan.init(o, base);
    defer plan.deinit();

    defer c.endGrowth();
    const extra = attribute_bytes + @as(u64, input.names.len) * 12 + (@as(u64, input.items.len) + count) * c.ref_bound;
    const frames = input.placements;
    const has_axes = frames.axes.len != 0;
    var out = try plan.encode(@as(u64, count) * (if (has_axes) @as(u64, 6) else 4) + body_shape_count + definition_count + groups.count(), extra, metrics, clock);
    const first_point = out.id();
    for (frames.positions) |point| _ = try out.point(point);
    const first_axis = out.id();
    for (frames.axes) |axis| _ = try out.direction(try c.unit(axis));
    const first_ref = out.id();
    for (frames.axes, frames.ref_directions) |z, x| _ = try out.direction(try c.placementX(z, x));
    const first_placement = out.id();
    for (0..count) |i| try out.placement(first_point + i, if (has_axes) first_axis + i else 0, if (has_axes) first_ref + i else 0);
    const first_local = out.id();
    for (rows, 0..) |row, i| {
        if (input.placement_ids) |placements| placements[i] = out.id();
        var local = try out.begin(.IFCLOCALPLACEMENT, 0);
        local.ref(row.relative_to);
        local.put(",");
        local.ref(first_placement + i);
        out.finish(&local);
    }
    if (definition_count != 0) {
        const shape_ids = try o.allocator.alloc(u64, count);
        defer o.allocator.free(shape_ids);
        for (rows, shape_ids, 0..) |row, *shape_id, i| {
            shape_id.* = if (row.kind) |sk| try out.shape(input.body_context, sk, c.slice(u64, input.items, input.item_offsets, i)) else 0;
        }
        for (rows, shape_ids, 0..) |*row, shape_id, i| {
            const shapes = attributesAt(attributes, i).shapes;
            if (shape_id == 0 and shapes.len == 0) {
                row.definition_id = 0;
                continue;
            }
            row.definition_id = out.id();
            var definition = try out.begin(.IFCPRODUCTDEFINITIONSHAPE, @as(u64, shapes.len) * c.ref_bound);
            definition.put("$,$,(");
            var wrote = false;
            if (shape_id != 0) {
                definition.ref(shape_id);
                wrote = true;
            }
            for (shapes) |shape| {
                if (wrote) definition.put(",");
                definition.ref(shape.ref);
                wrote = true;
            }
            definition.put(")");
            out.finish(&definition);
        }
    }
    const first_product = out.id();
    for (ids, 0..) |*id, i| {
        const name = nameAt(input, i);
        id.* = out.id();
        const type_id = rows[i].layout.type_id;
        const attrs = attributesAt(attributes, i);
        const name_bytes = if (name) |value| @as(u64, value.len) * 12 else 0;
        var item = try out.beginType(type_id, base.schema.entityName(type_id), name_bytes + attrs.extra());
        rootPrefix(&item, guid(entropy, i), input.owner_history);
        if (name) |value| item.text(value) else item.put("$");
        item.put(",$,");
        writeAttribute(&item, attrs.object_type);
        item.put(",");
        item.ref(first_local + i);
        item.put(",");
        item.optionalRef(rows[i].definition_id);
        const kind = input.kinds[i];
        if (suffix_cache.get(kind)) |tail| {
            item.put(tail);
        } else {
            const start = item.pos;
            rows[i].layout.write(&attrs, &item);
            if (attributes.len == 0) suffix_cache.set(kind, item.buf[start..item.pos]);
        }
        out.finish(&item);
    }
    for (groups.keys(), groups.values(), 0..) |key, group, i| {
        var rel = try out.begin(group.relation.record(), @as(u64, group.count) * c.ref_bound);
        rootPrefix(&rel, guid(entropy, count + i), input.owner_history);
        rel.put("$,$,");
        if (group.relation != .contained) {
            rel.ref(key.container);
            rel.put(",");
        }
        if (group.relation == .voids) {
            rel.ref(first_product + key.void_row);
            out.finish(&rel);
            continue;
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
        if (group.relation == .contained) {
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
