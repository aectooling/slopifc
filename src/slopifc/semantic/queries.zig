//! Opt-in, owned semantic batches. No effective-value merge or unit conversion.
const std = @import("std");
const relations = @import("relation_index.zig");
const reader = @import("reader.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const RecordStore = @import("../parser/record_store.zig").RecordStore;
pub const Value = @import("../parser/entity_instance.zig").ArgumentValue;
pub const Error = @import("../parser/error.zig").Error;

pub const Status = enum { complete, partial, missing, wrong_type, unsupported, malformed, cycle, depth_limit, ambiguous };
pub const Origin = enum { occurrence, type };
pub const Kind = enum { property_set, quantity_set, material };

pub const Attribute = struct {
    name: []const u8,
    /// Null means absent/malformed; authored `$` and `*` remain distinct values.
    value: ?Value,
};
pub const Child = struct { attribute: []const u8, node: Node };
/// Only semantic records are expanded. Geometry/profile and arbitrary property
/// references stay typed IDs in attributes. Repeated members retain their order.
pub const Node = struct {
    express_id: u64,
    type_name: []const u8 = "",
    status: Status = .complete,
    attributes: []const Attribute = &.{},
    children: []const Child = &.{},

    pub fn attribute(self: Node, name: []const u8) ?Value {
        for (self.attributes) |field| if (std.mem.eql(u8, field.name, name)) return field.value;
        return null;
    }
};
pub const Assignment = struct {
    kind: Kind,
    origin: Origin,
    owner_id: u64,
    /// Null for the type object's direct HasPropertySets attribute.
    relationship_id: ?u64,
    /// The occurrence's IfcRelDefinesByType when origin is type.
    type_relationship_id: ?u64,
    definition: Node,
};
pub const Project = struct {
    status: Status = .missing,
    express_id: ?u64 = null,
};
pub const Product = struct {
    express_id: u64,
    status: Status = .complete,
    project: Project = .{},
    assignments: []const Assignment = &.{},
};
pub const ProjectUnits = struct { project_id: u64, assignment: Node };
pub const Options = struct { include_type: bool = true };
pub const Batch = struct {
    arena: std.heap.ArenaAllocator,
    products: []const Product,
    /// Authored unit assignments for projects reached by selected products.
    /// Explicit property/quantity/enumeration units are expanded on their nodes.
    project_units: []const ProjectUnits,
    pub fn deinit(self: *Batch) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Borrows an immutable file and (for compact files) its ID lookup until deinit.
/// init allocates nothing. The first nonempty query builds the reusable index.
/// A batch is independently owned and may outlive this context and its file.
pub const Context = struct {
    allocator: std.mem.Allocator,
    source: reader.Source,
    schema: Schema,
    index: ?relations.SemanticRelationIndex = null,

    const index_options: relations.BuildOptions = .{ .provenance = true, .validate_references = true };

    pub fn initFile(allocator: std.mem.Allocator, file: *const IfcFile) Error!Context {
        return .{ .allocator = allocator, .source = .{ .file = file }, .schema = Schema.forName(file.header.schemaName() orelse "") orelse return error.UnsupportedSchema };
    }
    pub inline fn initRecords(allocator: std.mem.Allocator, store: *const RecordStore, lookup: relations.IdLookup) Error!Context {
        const schema = Schema.forName(store.schema()) orelse return error.UnsupportedSchema;
        if (store.typeIdCapacity() != schema.entityCount() and store.schemaTypeCapacity() != schema.entityCount())
            return error.UnsupportedSchema;
        return .{ .allocator = allocator, .source = .{ .records = .{ .store = store, .lookup = lookup } }, .schema = schema };
    }
    pub fn deinit(self: *Context) void {
        if (self.index) |*index| index.deinit();
        self.* = undefined;
    }
    /// IDs are mandatory. Empty selects none; duplicates retain their first
    /// position. Missing/non-product IDs receive explicit result entries.
    pub fn query(self: *Context, allocator: std.mem.Allocator, ids: []const u64, options: Options) Error!Batch {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        if (ids.len == 0) return .{ .arena = arena, .products = &.{}, .project_units = &.{} };
        if (self.index == null) self.index = try relations.SemanticRelationIndex.initSource(self.allocator, self.schema, self.source, index_options, null);
        var products: std.ArrayListUnmanaged(Product) = .empty;
        var units: std.ArrayListUnmanaged(ProjectUnits) = .empty;
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(allocator);
        var projects: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer projects.deinit(allocator);
        var extraction = Extraction{ .context = self, .allocator = a };
        for (ids) |id| {
            const entry = try seen.getOrPut(allocator, id);
            if (entry.found_existing) continue;
            extraction.copied = 0;
            var product = try extraction.product(id, options);
            if (product.project.express_id) |project_id| {
                const row = self.source.row(project_id).?;
                const value = extraction.attribute(row, "UnitsInContext");
                const unit_id = if (value) |v| v.ref() else null;
                if (unit_id == null) product.project.status = .malformed;
                const prior = try projects.getOrPut(allocator, project_id);
                if (!prior.found_existing) {
                    if (unit_id) |target| {
                        try units.append(a, .{ .project_id = project_id, .assignment = try extraction.node(target, .unit_assignment, 0) });
                    }
                }
            }
            try products.append(a, product);
        }
        return .{ .arena = arena, .products = products.items, .project_units = units.items };
    }

    /// Build the relation index once, cancellably; a cancelled build is discarded.
    pub fn prepareIndex(self: *Context, token: ?RecordStore.Cancellation) (Error || error{Cancelled})!*const relations.SemanticRelationIndex {
        if (self.index == null) {
            var index = if (token) |t|
                try relations.SemanticRelationIndex.initSourceCancellable(self.allocator, self.schema, self.source, index_options, t)
            else
                try relations.SemanticRelationIndex.initSource(self.allocator, self.schema, self.source, index_options, null);
            errdefer index.deinit();
            if (token) |t| try t.check();
            self.index = index;
        }
        return &self.index.?;
    }

    pub fn queryCancellable(self: *Context, allocator: std.mem.Allocator, ids: []const u64, options: Options, token: RecordStore.Cancellation) (Error || error{Cancelled})!Batch {
        try token.check();
        if (ids.len != 0 and self.index == null) {
            var index = try relations.SemanticRelationIndex.initSourceCancellable(self.allocator, self.schema, self.source, index_options, token);
            errdefer index.deinit();
            try token.check();
            self.index = index;
        }
        return self.query(allocator, ids, options);
    }
};

const Category = enum { property_set, quantity_set, property, quantity, material, material_leaf, layer, layer_set, constituent, profile, profile_set, unit, unit_assignment, enumeration, measure, dimensions, derived_unit_element };
const max_depth = 32;
/// Nodes and list items copied for one product. The depth limit alone does not bound the work:
/// sets that share their members expand once per path, 2^32 times for a chain of
/// 32 pairs. The largest product seen in real models needs 24,000.
const max_copied = 1 << 17;
const Extraction = struct {
    context: *Context,
    allocator: std.mem.Allocator,
    path: [max_depth]u64 = undefined,
    copied: usize = 0,

    fn isA(self: *const Extraction, row: u32, name: []const u8) bool {
        const wanted = self.context.schema.entityIndex(name) orelse return false;
        const actual = self.context.source.typeId(self.context.schema, row) orelse return false;
        return self.context.schema.isA(actual, wanted);
    }
    fn attribute(self: *const Extraction, row: u32, name: []const u8) ?reader.Value {
        const actual = self.context.source.typeId(self.context.schema, row) orelse return null;
        const index = self.context.schema.attrIndex(actual, name) orelse return null;
        return self.context.source.attribute(row, index);
    }
    fn product(self: *Extraction, id: u64, options: Options) Error!Product {
        const source = self.context.source;
        const row = source.row(id) orelse return .{ .express_id = id, .status = .missing };
        if (!self.isA(row, "IFCPRODUCT")) return .{ .express_id = id, .status = .wrong_type };
        var result = Product{ .express_id = id, .project = self.project(row) };
        var assignments: std.ArrayListUnmanaged(Assignment) = .empty;
        try self.appendAssignments(&assignments, row, .occurrence, null);
        const edges = self.context.index.?.edgesFor(row);
        var type_rows: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer type_rows.deinit(self.allocator);
        for (edges.edge_kinds, edges.target_entity_indices, edges.source_entity_indices.?) |kind, target, relation| {
            if (kind != .type_assignment) continue;
            try type_rows.put(self.allocator, target, {});
            if (!self.isA(target, "IFCTYPEOBJECT")) {
                result.status = .malformed;
                continue;
            }
            if (options.include_type) try self.appendAssignments(&assignments, target, .type, source.id(relation));
        }
        if (type_rows.count() > 1) result.status = .ambiguous;
        result.assignments = assignments.items;
        if (result.status == .complete) for (result.assignments) |assignment| {
            if (assignment.definition.status != .complete) {
                result.status = .partial;
                break;
            }
        };
        return result;
    }
    fn appendAssignments(self: *Extraction, out: *std.ArrayListUnmanaged(Assignment), owner: u32, origin: Origin, type_relationship: ?u64) Error!void {
        const source = self.context.source;
        const edges = self.context.index.?.edgesFor(owner);
        for (edges.edge_kinds, edges.target_entity_indices, edges.source_entity_indices.?) |kind, target, relation| {
            const category: Category = switch (kind) {
                .property_definition => .property_set,
                .quantity_definition => .quantity_set,
                .material_assignment => .material,
                else => continue,
            };
            try out.append(self.allocator, .{
                .kind = switch (category) {
                    .property_set => .property_set,
                    .quantity_set => .quantity_set,
                    else => .material,
                },
                .origin = origin,
                .owner_id = source.id(owner),
                .relationship_id = if (relation == owner) null else source.id(relation),
                .type_relationship_id = type_relationship,
                .definition = try self.node(source.id(target), category, 0),
            });
        }
    }

    /// Follow only unambiguous containment/aggregation; never guess a project.
    fn project(self: *Extraction, initial: u32) Project {
        var visited: [max_depth]u32 = undefined;
        var current = initial;
        for (0..max_depth) |depth| {
            for (visited[0..depth]) |prior| if (prior == current) return .{ .status = .cycle };
            visited[depth] = current;
            if (!self.isA(current, "IFCOBJECTDEFINITION")) return .{ .status = .malformed };
            if (self.isA(current, "IFCPROJECT")) return .{ .status = .complete, .express_id = self.context.source.id(current) };
            const edges = self.context.index.?.edgesFor(current);
            var parent: ?u32 = null;
            for (edges.edge_kinds, edges.target_entity_indices) |kind, target| {
                if (kind != .spatial_container and kind != .aggregate_parent) continue;
                if (kind == .spatial_container and !self.isA(target, "IFCSPATIALELEMENT") and !self.isA(target, "IFCSPATIALSTRUCTUREELEMENT")) return .{ .status = .malformed };
                if (parent != null and parent.? != target) return .{ .status = .ambiguous };
                parent = target;
            }
            current = parent orelse return .{};
        }
        return .{ .status = .depth_limit };
    }

    fn accepted(self: *Extraction, row: u32, category: Category) bool {
        return switch (category) {
            .property_set => self.isA(row, "IFCPROPERTYSETDEFINITION"),
            .quantity_set => self.isA(row, "IFCELEMENTQUANTITY"),
            .property => self.isA(row, "IFCPROPERTY"),
            .quantity => self.isA(row, "IFCPHYSICALQUANTITY"),
            .material => self.isA(row, "IFCMATERIAL") or self.isA(row, "IFCMATERIALLIST") or
                self.isA(row, "IFCMATERIALDEFINITION") or self.isA(row, "IFCMATERIALUSAGEDEFINITION") or
                self.isA(row, "IFCMATERIALLAYER") or self.isA(row, "IFCMATERIALLAYERSET") or self.isA(row, "IFCMATERIALLAYERSETUSAGE"),
            .material_leaf => self.isA(row, "IFCMATERIAL"),
            .layer => self.isA(row, "IFCMATERIALLAYER"),
            .layer_set => self.isA(row, "IFCMATERIALLAYERSET"),
            .constituent => self.isA(row, "IFCMATERIALCONSTITUENT"),
            .profile => self.isA(row, "IFCMATERIALPROFILE"),
            .profile_set => self.isA(row, "IFCMATERIALPROFILESET"),
            .unit => self.isA(row, "IFCNAMEDUNIT") or self.isA(row, "IFCDERIVEDUNIT") or self.isA(row, "IFCMONETARYUNIT"),
            .unit_assignment => self.isA(row, "IFCUNITASSIGNMENT"),
            .enumeration => self.isA(row, "IFCPROPERTYENUMERATION"),
            .measure => self.isA(row, "IFCMEASUREWITHUNIT"),
            .dimensions => self.isA(row, "IFCDIMENSIONALEXPONENTS"),
            .derived_unit_element => self.isA(row, "IFCDERIVEDUNITELEMENT"),
        };
    }
    fn node(self: *Extraction, id: u64, category: Category, depth: usize) Error!Node {
        var out = Node{ .express_id = id };
        self.copied += 1;
        if (depth == max_depth or self.copied > max_copied) {
            out.status = .depth_limit;
            return out;
        }
        for (self.path[0..depth]) |prior| if (prior == id) {
            out.status = .cycle;
            return out;
        };
        self.path[depth] = id;
        const row = self.context.source.row(id) orelse {
            out.status = .missing;
            return out;
        };
        const type_id = self.context.source.typeId(self.context.schema, row) orelse {
            out.status = .unsupported;
            return out;
        };
        out.type_name = try self.allocator.dupe(u8, self.context.schema.entityName(type_id));
        if (!self.accepted(row, category)) {
            out.status = .wrong_type;
            return out;
        }
        // Predefined property definitions have different field layouts. Keep
        // their authored semantic fields and explicitly limit interpretation.
        if (category == .property_set and !self.isA(row, "IFCPROPERTYSET")) out.status = .unsupported;
        var fields: std.ArrayListUnmanaged(Attribute) = .empty;
        var children: std.ArrayListUnmanaged(Child) = .empty;
        const schema = self.context.schema;
        for (0..schema.totalAttributeCount(type_id)) |raw_index| {
            const index: u16 = @intCast(raw_index);
            const name = schema.attributeNameAt(type_id, index) orelse return error.UnsupportedSchema;
            const value = self.context.source.attribute(row, index);
            const copied: ?Value = if (value) |v| v.copy(self.allocator, 0) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => blk: {
                    out.status = .malformed;
                    break :blk null;
                },
            } else blk: {
                out.status = .malformed;
                break :blk null;
            };
            if (copied) |v| if (v == .list) {
                self.copied += v.list.len;
            };
            try fields.append(self.allocator, .{ .name = try self.allocator.dupe(u8, name), .value = copied });
            if (childCategory(category, name)) |target| {
                if (value) |v| {
                    if (v.kind() == .omitted or v.kind() == .derived) {
                        if (v.kind() == .omitted and !schema.attributeOptionalAt(type_id, index)) out.status = .malformed;
                        continue;
                    }
                    if (v.kind() == .list) {
                        var refs = try v.children();
                        while (refs.next() catch {
                            out.status = .malformed;
                            break;
                        }) |item| {
                            try self.child(&out, &children, name, item, target, depth);
                        }
                    } else try self.child(&out, &children, name, v, target, depth);
                }
            }
        }
        out.attributes = fields.items;
        out.children = children.items;
        return out;
    }
    fn child(self: *Extraction, parent: *Node, children: *std.ArrayListUnmanaged(Child), name: []const u8, value: reader.Value, category: Category, depth: usize) Error!void {
        const id = value.ref() orelse {
            parent.status = .malformed;
            return;
        };
        const result = try self.node(id, category, depth + 1);
        if (parent.status == .complete and result.status != .complete) parent.status = .partial;
        try children.append(self.allocator, .{ .attribute = try self.allocator.dupe(u8, name), .node = result });
    }
};

/// Expand only the documented semantic roles. PropertyReference and Profile
/// deliberately remain IDs; they may reference arbitrary non-semantic entities.
fn childCategory(category: Category, name: []const u8) ?Category {
    const Entry = struct { []const u8, Category };
    const entries: []const Entry = switch (category) {
        .property_set, .property => &.{ .{ "HasProperties", .property }, .{ "EnumerationReference", .enumeration }, .{ "Unit", .unit }, .{ "DefiningUnit", .unit }, .{ "DefinedUnit", .unit } },
        .quantity_set, .quantity => &.{ .{ "Quantities", .quantity }, .{ "HasQuantities", .quantity }, .{ "Unit", .unit } },
        .material, .material_leaf, .layer, .layer_set, .constituent, .profile, .profile_set => &.{ .{ "Materials", .material_leaf }, .{ "Material", .material_leaf }, .{ "MaterialLayers", .layer }, .{ "MaterialConstituents", .constituent }, .{ "MaterialProfiles", .profile }, .{ "ForLayerSet", .layer_set }, .{ "ForProfileSet", .profile_set }, .{ "ForProfileEndSet", .profile_set } },
        .unit_assignment => &.{.{ "Units", .unit }},
        .enumeration => &.{.{ "Unit", .unit }},
        .unit => &.{ .{ "Dimensions", .dimensions }, .{ "ConversionFactor", .measure }, .{ "Elements", .derived_unit_element } },
        .measure => &.{.{ "UnitComponent", .unit }},
        .derived_unit_element => &.{.{ "Unit", .unit }},
        .dimensions => &.{},
    };
    for (entries) |entry| if (std.mem.eql(u8, name, entry[0])) return entry[1];
    return null;
}

test {
    _ = @import("queries_test.zig");
}
