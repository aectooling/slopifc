//! Every property and quantity set of many products as one flat table.
//!
//! Definitions are shared: a model can assign the same set thousands of times
//! and use one property in several sets. Each set, property and unit is decoded
//! once here, so the table grows with the file and not with its assignments.
//! That also bounds nested complex properties, which a tree would repeat along
//! every path. The table keeps authored data: nothing is merged or converted.
//!
//! Written only against `reader.Source`, so parsed files, the compact record
//! index and edited models give the same table.
const std = @import("std");
const reader = @import("reader.zig");
const table_values = @import("table_values.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const Text = table_values.Text;
const Poll = table_values.Poll;
const none = table_values.none;
const index = table_values.index;

pub const Error = table_values.Error || error{ Cancelled, UnknownEntity };

/// A property that holds more levels than this is left out of its holders.
pub const max_nesting = 32;

/// One selected entity, in selection order. The sets of its types come first and
/// its own after them, each by relationship ID and then as authored. So where
/// sets or properties share a name, the last one is the product's value.
pub const Product = extern struct { id: u64, first_assignment: u32, assignment_count: u32 };
/// `type_id` is 0 for a set on the product itself. Otherwise the set is
/// inherited from that type object. `relationship_id` is the IfcRelDefinesBy...
/// record that connects the product to the set or to the type; it is 0 when the
/// selected entity is itself a type object that lists the set.
pub const Assignment = extern struct { relationship_id: u64, type_id: u64, product: u32, set: u32 };

pub const SetKind = enum(u32) { properties, quantities, predefined };
/// `members[first_member..][0..member_count]` are property indices.
pub const Set = extern struct { id: u64, name: Text, type: u32, kind: SetKind, first_member: u32, member_count: u32 };

/// The value rows each kind has, in order:
///
///     single            value
///     enumerated        values, enumeration (reference)
///     list              values
///     bounded           upper bound, lower bound, set point, description
///     table             defining values, defined values, expression,
///                       curve interpolation, description
///     reference         referenced entity, usage name, description
///     complex           usage name, description; members
///     quantity          value
///     complex_quantity  discrimination, quality, usage, description; members
///     attribute         value (one attribute of a predefined set, with id 0)
///
/// A row is `missing` when the schema or the record lacks that attribute.
pub const PropertyKind = enum(u32) { single, enumerated, list, bounded, table, reference, complex, quantity, complex_quantity, attribute };
/// `unit` applies to the values, or to a table's defining values, whose defined
/// values have `defined_unit`. It is `none` where the file leaves it to the
/// project's units. For an enumerated property it comes from its enumeration.
pub const Property = extern struct {
    id: u64,
    name: Text,
    type: u32,
    kind: PropertyKind,
    first_value: u32 = none,
    value_count: u32 = 0,
    first_member: u32 = 0,
    member_count: u32 = 0,
    unit: u32 = none,
    defined_unit: u32 = none,
};
/// `name` is the SI unit name, the conversion-based or context-dependent unit's
/// name, a derived unit's user-defined name or a currency.
pub const Unit = extern struct { id: u64, unit_type: Text, prefix: Text, name: Text, type: u32, reserved: u32 = 0 };

pub const Table = struct {
    products: std.ArrayList(Product) = .empty,
    assignments: std.ArrayList(Assignment) = .empty,
    sets: std.ArrayList(Set) = .empty,
    members: std.ArrayList(u32) = .empty,
    properties: std.ArrayList(Property) = .empty,
    units: std.ArrayList(Unit) = .empty,
    data: table_values.Data,

    pub fn deinit(self: *Table) void {
        const allocator = self.data.allocator;
        inline for (.{ &self.products, &self.assignments, &self.sets, &self.members, &self.properties, &self.units }) |list| list.deinit(allocator);
        self.data.deinit();
        self.* = undefined;
    }
};

pub const Options = struct {
    include_type: bool = true,
    /// A short list of products with one type and its long list of sets
    /// multiply, so a small file could ask for any amount of memory. This is
    /// 1.6 GB, about a hundred times what large real models need.
    max_assignments: usize = 1 << 26,
};

/// Null `ids` selects every IfcProduct in file order. Any other entity with
/// property sets, such as a type object, can be selected by ID. An ID the file
/// lacks fails the call: it is the caller's mistake and not the file's.
pub fn build(allocator: std.mem.Allocator, schema: Schema, source: reader.Source, ids: ?[]const u64, options: Options, poll: Poll) Error!Table {
    if (poll) |token| try token.check();
    var builder: Builder = .{ .allocator = allocator, .schema = schema, .source = source, .options = options, .poll = poll, .writer = .init(allocator), .out = .{ .data = .{ .allocator = allocator } } };
    defer builder.deinit();
    try builder.classify();
    builder.rows = try allocator.alloc(u32, source.count());
    @memset(builder.rows, none);
    try builder.relate(ids == null);
    if (ids) |selected| {
        for (selected) |id| {
            try builder.tick();
            try builder.product(source.row(id) orelse return error.UnknownEntity, id);
        }
    } else for (builder.selected.items) |row| {
        try builder.tick();
        try builder.product(row, source.id(row));
    }
    try builder.expand();
    try builder.limitNesting();
    return builder.finish();
}

const Role = enum(u8) { other, defines_properties, defines_type, type_object };
const Class = enum { product, definition, property_set, quantity_set, type_object, property, quantity, unit, derived_unit, monetary_unit, enumeration };
const TypeInfo = struct { role: Role = .other, classes: std.EnumSet(Class) = .{}, subjects: u16 = 0, target: u16 = 0 };

/// Where a property type keeps what the table holds.
const Layout = struct {
    kind: PropertyKind,
    values: []const ?u16,
    unit: ?u16 = null,
    defined_unit: ?u16 = null,
    members: ?u16 = null,
    slots: [5]?u16 = @splat(null),
};

/// One set or type of a subject. `relation` is the ID of the relationship, or 0
/// for a type object's own HasPropertySets.
const Edge = struct {
    relation: u64,
    subject: u32,
    target: u32,
    /// Where the relationship lists the target.
    position: u32,
    is_type: bool,
    fn less(_: void, left: Edge, right: Edge) bool {
        if (left.subject != right.subject) return left.subject < right.subject;
        if (left.is_type != right.is_type) return left.is_type;
        if (left.relation != right.relation) return left.relation < right.relation;
        if (left.position != right.position) return left.position < right.position;
        return left.target < right.target; // Two records with one ID.
    }
    fn before(subject: u32, edge: Edge) std.math.Order {
        return std.math.order(subject, edge.subject);
    }
};

const Builder = struct {
    allocator: std.mem.Allocator,
    schema: Schema,
    source: reader.Source,
    options: Options,
    poll: Poll,
    ticks: u32 = 0,
    writer: table_values.Writer,
    out: Table,
    /// By schema type.
    types: []TypeInfo = &.{},
    layouts: []?Layout = &.{},
    /// A parsed file's type name IDs as schema types, so the scan over all rows
    /// does not search each name.
    interned: []?u16 = &.{},
    /// The set, property or unit index of a row already in the table. One row
    /// has one type, so the three cannot mix.
    rows: []u32 = &.{},
    edges: std.ArrayList(Edge) = .empty,
    definitions: std.ArrayList(u32) = .empty,
    selected: std.ArrayList(u32) = .empty,
    /// Properties with members, whose members are added after all sets.
    complex: std.ArrayList(u32) = .empty,

    fn deinit(self: *Builder) void {
        const allocator = self.allocator;
        allocator.free(self.types);
        allocator.free(self.layouts);
        allocator.free(self.interned);
        allocator.free(self.rows);
        self.edges.deinit(allocator);
        self.definitions.deinit(allocator);
        self.selected.deinit(allocator);
        self.complex.deinit(allocator);
        self.writer.data.deinit();
        self.writer.deinit();
        self.out.deinit();
    }

    fn tick(self: *Builder) error{Cancelled}!void {
        self.ticks +%= 1;
        if (self.ticks & 1023 == 0) if (self.poll) |token| try token.check();
    }
    fn skip(self: *Builder) void {
        self.writer.data.skipped += 1;
    }

    fn typeOf(self: *const Builder, row: u32) ?u16 {
        const type_id = switch (self.source) {
            .file => |file| return self.interned[file.typeIdAt(row)],
            else => self.source.typeId(self.schema, row) orelse return null,
        };
        // Types outside the schema are numbered after it.
        return if (type_id < self.types.len) type_id else null;
    }
    fn is(self: *const Builder, type_id: ?u16, class: Class) bool {
        return self.types[type_id orelse return false].classes.contains(class);
    }
    fn isNamed(self: *const Builder, type_id: u16, name: []const u8) bool {
        return self.schema.isA(type_id, self.schema.entityIndex(name) orelse return false);
    }

    fn classify(self: *Builder) Error!void {
        self.types = try self.allocator.alloc(TypeInfo, self.schema.entityCount());
        self.layouts = try self.allocator.alloc(?Layout, self.types.len);
        @memset(self.layouts, null);
        for (self.types, 0..) |*info, raw| {
            const type_id: u16 = @intCast(raw);
            info.* = .{};
            inline for (.{
                .{ Class.product, "IFCPRODUCT" },                 .{ Class.definition, "IFCPROPERTYSETDEFINITION" },
                .{ Class.property_set, "IFCPROPERTYSET" },        .{ Class.quantity_set, "IFCELEMENTQUANTITY" },
                .{ Class.type_object, "IFCTYPEOBJECT" },          .{ Class.property, "IFCPROPERTY" },
                .{ Class.quantity, "IFCPHYSICALQUANTITY" },       .{ Class.unit, "IFCNAMEDUNIT" },
                .{ Class.unit, "IFCDERIVEDUNIT" },                .{ Class.unit, "IFCMONETARYUNIT" },
                .{ Class.derived_unit, "IFCDERIVEDUNIT" },        .{ Class.monetary_unit, "IFCMONETARYUNIT" },
                .{ Class.enumeration, "IFCPROPERTYENUMERATION" },
            }) |entry| {
                if (self.isNamed(type_id, entry[1])) info.classes.insert(entry[0]);
            }
            const subjects, const relating = if (self.isNamed(type_id, "IFCRELDEFINESBYPROPERTIES")) names: {
                info.role = .defines_properties;
                break :names .{ "RelatedObjects", "RelatingPropertyDefinition" };
            } else if (self.isNamed(type_id, "IFCRELDEFINESBYTYPE")) names: {
                info.role = .defines_type;
                break :names .{ "RelatedObjects", "RelatingType" };
            } else if (info.classes.contains(.type_object)) names: {
                info.role = .type_object;
                break :names .{ "HasPropertySets", "HasPropertySets" };
            } else continue;
            info.subjects = self.schema.attrIndex(type_id, subjects).?;
            info.target = self.schema.attrIndex(type_id, relating).?;
        }
        if (self.source == .file) {
            const names = &self.source.file.types;
            self.interned = try self.allocator.alloc(?u16, names.count());
            for (self.interned, 0..) |*type_id, i| type_id.* = self.schema.entityIndex(names.name(@intCast(i)));
        }
    }

    // ------------------------------------------------------- relationships

    /// Collect who has which set or type, tolerating bad records one by one.
    fn relate(self: *Builder, select_products: bool) Error!void {
        for (0..self.source.count()) |raw| {
            try self.tick();
            const row: u32 = @intCast(raw);
            const info = self.types[self.typeOf(row) orelse continue];
            if (info.classes.contains(.product) and select_products) try self.selected.append(self.allocator, row);
            if (info.role == .other or (info.role == .defines_type and !self.options.include_type)) continue;
            self.definitions.clearRetainingCapacity();
            if (info.role == .type_object) {
                const value = self.source.attribute(row, info.target);
                if (value != null and value.?.kind() == .omitted) continue;
                try self.targets(value, info.role);
                try self.connect(row, 0, info.role);
                continue;
            }
            try self.targets(self.source.attribute(row, info.target), info.role);
            if (self.definitions.items.len == 0) continue;
            const relation = self.source.id(row);
            var subjects = Members.init(self, self.source.attribute(row, info.subjects));
            while (try subjects.next()) |subject| try self.connect(subject, relation, info.role);
        }
        std.sort.pdq(Edge, self.edges.items, {}, Edge.less);
        // A relationship that lists an element twice still relates it once.
        var kept: usize = 0;
        for (self.edges.items) |next| {
            if (kept != 0 and std.meta.eql(self.edges.items[kept - 1], next)) continue;
            self.edges.items[kept] = next;
            kept += 1;
        }
        self.edges.shrinkRetainingCapacity(kept);
        if (self.poll) |token| try token.check();
    }

    /// The definitions or type a relationship points at: one reference, a list
    /// of them, or IFC4's IFCPROPERTYSETDEFINITIONSET wrapper around a list.
    /// One that is listed twice counts at its last place, where it would win.
    fn targets(self: *Builder, value: ?reader.Value, role: Role) Error!void {
        try self.collect(value, role);
        const found = self.definitions.items;
        // `rows` is unused until the sets are read, so it can mark the seen ones.
        var i = found.len;
        while (i > 0) {
            i -= 1;
            if (self.rows[found[i]] == none) self.rows[found[i]] = @intCast(i);
        }
        var kept: usize = 0;
        for (found, 0..) |row, at| {
            if (self.rows[row] != at) continue;
            self.rows[row] = none;
            found[kept] = row;
            kept += 1;
        }
        self.definitions.shrinkRetainingCapacity(kept);
    }
    fn collect(self: *Builder, value: ?reader.Value, role: Role) Error!void {
        const authored = value orelse return self.skip();
        switch (authored.kind()) {
            .ref => try self.target(authored, role),
            .list => {
                var members = Members.init(self, authored);
                while (try members.next()) |row| try self.targetRow(row, role);
            },
            .typed => {
                var wrapped = authored.children() catch return self.skip();
                const list = (wrapped.next() catch null) orelse return self.skip();
                var members = Members.init(self, list);
                while (try members.next()) |row| try self.targetRow(row, role);
            },
            else => self.skip(),
        }
    }
    fn target(self: *Builder, value: reader.Value, role: Role) Error!void {
        const row = self.source.row(value.ref().?) orelse return self.skip();
        try self.targetRow(row, role);
    }
    fn targetRow(self: *Builder, row: u32, role: Role) Error!void {
        if (!self.is(self.typeOf(row), if (role == .defines_type) .type_object else .definition)) return self.skip();
        try self.definitions.append(self.allocator, row);
    }
    fn connect(self: *Builder, subject: u32, relation: u64, role: Role) Error!void {
        for (self.definitions.items, 0..) |definition, position| {
            try self.tick();
            if (self.edges.items.len >= self.options.max_assignments) return error.ResourceLimit;
            try self.edges.append(self.allocator, .{
                .relation = relation,
                .subject = subject,
                .target = definition,
                .position = @intCast(position),
                .is_type = role == .defines_type,
            });
        }
    }

    /// Rows a list refers to. Anything that is not a reference to an existing
    /// record is skipped and counted.
    const Members = struct {
        builder: *Builder,
        items: ?reader.Children,

        fn init(builder: *Builder, value: ?reader.Value) Members {
            const list = value orelse {
                builder.skip();
                return .{ .builder = builder, .items = null };
            };
            if (list.kind() == .list) if (list.children()) |items| return .{ .builder = builder, .items = items } else |_| {};
            builder.skip();
            return .{ .builder = builder, .items = null };
        }
        fn next(self: *Members) error{Cancelled}!?u32 {
            const items = if (self.items) |*items| items else return null;
            while (true) {
                try self.builder.tick();
                const item = items.next() catch {
                    self.builder.skip();
                    self.items = null;
                    return null;
                } orelse return null;
                if (item.ref()) |id| if (self.builder.source.row(id)) |row| return row;
                self.builder.skip();
            }
        }
    };

    // --------------------------------------------------------------- table

    fn product(self: *Builder, row: u32, id: u64) Error!void {
        const position = try index(self.out.products.items.len);
        const first = try index(self.out.assignments.items.len);
        for (self.edgesOf(row)) |edge_| {
            if (!edge_.is_type) {
                try self.assign(position, edge_.target, edge_.relation, 0);
                continue;
            }
            const type_id = self.source.id(edge_.target);
            for (self.edgesOf(edge_.target)) |inherited| {
                if (!inherited.is_type) try self.assign(position, inherited.target, edge_.relation, type_id);
            }
        }
        try self.out.products.append(self.allocator, .{
            .id = id,
            .first_assignment = first,
            .assignment_count = try index(self.out.assignments.items.len - first),
        });
    }
    fn edgesOf(self: *const Builder, row: u32) []const Edge {
        const first, const end = std.sort.equalRange(Edge, self.edges.items, row, Edge.before);
        return self.edges.items[first..end];
    }
    fn assign(self: *Builder, position: u32, set_row: u32, relationship: u64, type_id: u64) Error!void {
        try self.tick();
        if (self.out.assignments.items.len >= self.options.max_assignments) return error.ResourceLimit;
        try self.out.assignments.append(self.allocator, .{
            .relationship_id = relationship,
            .type_id = type_id,
            .product = position,
            .set = try self.set(set_row),
        });
    }

    fn set(self: *Builder, row: u32) Error!u32 {
        if (self.rows[row] != none) return self.rows[row];
        const position = try index(self.out.sets.items.len);
        const type_id = self.typeOf(row).?;
        const type_name = try self.writer.symbol(self.schema.entityName(type_id));
        const name = try self.writer.attributeText(self.source.attribute(row, self.schema.attrIndex(type_id, "Name").?));
        const kind: SetKind = if (self.is(type_id, .property_set)) .properties else if (self.is(type_id, .quantity_set)) .quantities else .predefined;
        const first = try index(self.out.members.items.len);
        if (kind == .predefined) {
            for (self.schema.attrIndex(type_id, "Description").? + 1..self.schema.totalAttributeCount(type_id)) |raw| {
                const slot: u16 = @intCast(raw);
                const value = try self.writer.reserve(1);
                try self.writer.set(value, self.source.attribute(row, slot));
                try self.out.members.append(self.allocator, try index(self.out.properties.items.len));
                try self.out.properties.append(self.allocator, .{
                    .id = 0,
                    .name = try self.writer.text(self.schema.attributeNameAt(type_id, slot).?),
                    .type = type_name,
                    .kind = .attribute,
                    .first_value = value,
                    .value_count = 1,
                });
            }
        } else {
            const slot = self.schema.attrIndex(type_id, if (kind == .properties) "HasProperties" else "Quantities").?;
            try self.memberList(self.source.attribute(row, slot), kind == .quantities);
        }
        try self.out.sets.append(self.allocator, .{
            .id = self.source.id(row),
            .name = name,
            .type = type_name,
            .kind = kind,
            .first_member = first,
            .member_count = try index(self.out.members.items.len - first),
        });
        self.rows[row] = position;
        return position;
    }
    fn memberList(self: *Builder, value: ?reader.Value, quantities: bool) Error!void {
        var members = Members.init(self, value);
        while (try members.next()) |row| {
            const type_id = self.typeOf(row);
            if (!self.is(type_id, if (quantities) .quantity else .property)) {
                self.skip();
                continue;
            }
            if (self.layout(type_id.?)) |found| {
                const member = try self.property(row, type_id.?, found);
                _ = try index(self.out.members.items.len);
                try self.out.members.append(self.allocator, member);
            } else self.skip(); // An abstract type, which no record may have.
        }
    }

    fn property(self: *Builder, row: u32, type_id: u16, found: *const Layout) Error!u32 {
        if (self.rows[row] != none) return self.rows[row];
        const position = try index(self.out.properties.items.len);
        const source = self.source;
        const first = try self.writer.reserve(found.values.len);
        for (found.values, first..) |slot, value| {
            if (slot) |attribute| try self.writer.set(@intCast(value), source.attribute(row, attribute));
        }
        var result: Property = .{
            .id = source.id(row),
            .name = try self.writer.attributeText(source.attribute(row, 0)),
            .type = try self.writer.symbol(self.schema.entityName(type_id)),
            .kind = found.kind,
            .first_value = first,
            .value_count = @intCast(found.values.len),
        };
        if (found.unit) |slot| result.unit = try self.unit(source.attribute(row, slot));
        if (found.defined_unit) |slot| result.defined_unit = try self.unit(source.attribute(row, slot));
        if (found.kind == .enumerated) result.unit = try self.enumerationUnit(source.attribute(row, found.values[1].?));
        try self.out.properties.append(self.allocator, result);
        if (found.members != null) try self.complex.append(self.allocator, row);
        self.rows[row] = position;
        return position;
    }
    fn enumerationUnit(self: *Builder, value: ?reader.Value) Error!u32 {
        const id = (value orelse return none).ref() orelse return none;
        const row = self.source.row(id) orelse return self.noUnit();
        const type_id = self.typeOf(row);
        if (!self.is(type_id, .enumeration)) return self.noUnit();
        return self.unit(self.source.attribute(row, self.schema.attrIndex(type_id.?, "Unit").?));
    }
    fn noUnit(self: *Builder) u32 {
        self.skip();
        return none;
    }
    fn unit(self: *Builder, value: ?reader.Value) Error!u32 {
        const authored = value orelse return self.noUnit();
        if (authored.kind() == .omitted) return none;
        const row = self.source.row(authored.ref() orelse return self.noUnit()) orelse return self.noUnit();
        if (!self.is(self.typeOf(row), .unit)) return self.noUnit();
        if (self.rows[row] != none) return self.rows[row];
        const type_id = self.typeOf(row).?;
        const position = try index(self.out.units.items.len);
        const name_attribute = if (self.is(type_id, .derived_unit)) "UserDefinedType" else if (self.is(type_id, .monetary_unit)) "Currency" else "Name";
        try self.out.units.append(self.allocator, .{
            .id = self.source.id(row),
            .unit_type = try self.named(row, type_id, "UnitType"),
            .prefix = try self.named(row, type_id, "Prefix"),
            .name = try self.named(row, type_id, name_attribute),
            .type = try self.writer.symbol(self.schema.entityName(type_id)),
        });
        self.rows[row] = position;
        return position;
    }
    fn named(self: *Builder, row: u32, type_id: u16, name: []const u8) Error!Text {
        return self.writer.attributeText(self.source.attribute(row, self.schema.attrIndex(type_id, name) orelse return .{}));
    }

    fn layout(self: *Builder, type_id: u16) ?*const Layout {
        const cached = &self.layouts[type_id];
        if (cached.* == null) {
            const Entry = struct { []const u8, PropertyKind, []const []const u8 };
            const entries = [_]Entry{
                .{ "IFCPROPERTYSINGLEVALUE", .single, &.{"NominalValue"} },
                .{ "IFCPROPERTYENUMERATEDVALUE", .enumerated, &.{ "EnumerationValues", "EnumerationReference" } },
                .{ "IFCPROPERTYLISTVALUE", .list, &.{"ListValues"} },
                .{ "IFCPROPERTYBOUNDEDVALUE", .bounded, &.{ "UpperBoundValue", "LowerBoundValue", "SetPointValue", "Description" } },
                .{ "IFCPROPERTYTABLEVALUE", .table, &.{ "DefiningValues", "DefinedValues", "Expression", "CurveInterpolation", "Description" } },
                .{ "IFCPROPERTYREFERENCEVALUE", .reference, &.{ "PropertyReference", "UsageName", "Description" } },
                .{ "IFCCOMPLEXPROPERTY", .complex, &.{ "UsageName", "Description" } },
                .{ "IFCPHYSICALCOMPLEXQUANTITY", .complex_quantity, &.{ "Discrimination", "Quality", "Usage", "Description" } },
            };
            const attribute = struct {
                fn attribute(schema: Schema, owner: u16, name: []const u8) ?u16 {
                    // IFC4X3 renamed a property's Description.
                    return schema.attrIndex(owner, name) orelse if (std.mem.eql(u8, name, "Description")) schema.attrIndex(owner, "Specification") else null;
                }
            }.attribute;
            for (entries) |entry| {
                if (!self.isNamed(type_id, entry[0])) continue;
                cached.* = .{ .kind = entry[1], .values = undefined };
                const found = &cached.*.?;
                for (entry[2], 0..) |name, i| found.slots[i] = attribute(self.schema, type_id, name);
                found.values = found.slots[0..entry[2].len];
                found.members = self.schema.attrIndex(type_id, "HasProperties") orelse self.schema.attrIndex(type_id, "HasQuantities");
                break;
            } else if (self.isNamed(type_id, "IFCPHYSICALSIMPLEQUANTITY") and self.schema.totalAttributeCount(type_id) > 3) {
                // Name, Description and Unit come first, then e.g. LengthValue.
                cached.* = .{ .kind = .quantity, .values = undefined };
                const found = &cached.*.?;
                found.slots[0] = 3;
                found.values = found.slots[0..1];
            } else return null;
            const found = &cached.*.?;
            found.unit = self.schema.attrIndex(type_id, "Unit") orelse self.schema.attrIndex(type_id, "DefiningUnit");
            found.defined_unit = self.schema.attrIndex(type_id, "DefinedUnit");
        }
        return &cached.*.?;
    }

    /// Add the members of complex properties. A member may be complex itself
    /// and extend the list, but every property is in it once.
    fn expand(self: *Builder) Error!void {
        var next: usize = 0;
        while (next < self.complex.items.len) : (next += 1) {
            const row = self.complex.items[next];
            const found = self.layout(self.typeOf(row).?).?;
            const first = try index(self.out.members.items.len);
            try self.memberList(self.source.attribute(row, found.members.?), found.kind == .complex_quantity);
            const owner = &self.out.properties.items[self.rows[row]];
            owner.first_member = first;
            owner.member_count = try index(self.out.members.items.len - first);
        }
    }

    /// Cut cycles and very deep nesting, so readers may recurse. A property's
    /// height is known once all its members' are. What never gets one contains
    /// itself or nests too deep, and is dropped from other complex properties.
    fn limitNesting(self: *Builder) Error!void {
        if (self.complex.items.len == 0) return;
        const properties = self.out.properties.items;
        const members = self.out.members.items;
        const heights = try self.allocator.alloc(u8, properties.len);
        defer self.allocator.free(heights);
        const unknown = max_nesting;
        @memset(heights, 0);
        for (self.complex.items) |row| heights[self.rows[row]] = unknown;
        var progress = true;
        while (progress) {
            progress = false;
            for (self.complex.items) |row| {
                const position = self.rows[row];
                if (heights[position] != unknown) continue;
                const owner = properties[position];
                var height: u8 = 1;
                for (members[owner.first_member..][0..owner.member_count]) |member| {
                    try self.tick();
                    height = @max(height, heights[member] + 1);
                }
                if (height >= unknown) continue;
                heights[position] = height;
                progress = true;
            }
        }
        for (self.complex.items) |row| {
            const position = self.rows[row];
            if (heights[position] != unknown) continue;
            const owner = &properties[position];
            var kept: u32 = 0;
            for (members[owner.first_member..][0..owner.member_count]) |member| {
                if (heights[member] == unknown) {
                    self.skip();
                } else {
                    members[owner.first_member + kept] = member;
                    kept += 1;
                }
            }
            owner.member_count = kept;
        }
    }

    fn finish(self: *Builder) Table {
        const allocator = self.allocator;
        var table = self.out;
        self.out = .{ .data = .{ .allocator = allocator } };
        inline for (.{ &table.products, &table.assignments, &table.sets, &table.members, &table.properties, &table.units }) |list| list.shrinkAndFree(allocator, list.items.len);
        table.data = self.writer.finish();
        return table;
    }
};
