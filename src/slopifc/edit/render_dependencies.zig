//! Edit-summary dependencies of the geometry, void, unit and colour readers.
//! Subtypes are included in every bundled schema, including IFC2X3's material
//! entities which have no shared IfcMaterialDefinition ancestor. Keep the reader
//! source-coverage regression in sync when adding a reader outside geom/materials.
const Schema = @import("../schema/metadata.zig").Schema;

pub const resource_roots = [_][]const u8{
    "IFCREPRESENTATIONITEM",
    "IFCREPRESENTATION",
    "IFCPRODUCTREPRESENTATION",
    "IFCREPRESENTATIONCONTEXT",
    "IFCOBJECTPLACEMENT",
    "IFCPROFILEDEF",
    "IFCREPRESENTATIONMAP",
    "IFCSHAPEASPECT",
    "IFCGRIDAXIS",
    "IFCRELVOIDSELEMENT",
    "IFCRELPROJECTSELEMENT",
    "IFCRELFILLSELEMENT",
    "IFCNAMEDUNIT",
    "IFCDERIVEDUNIT",
    "IFCDERIVEDUNITELEMENT",
    "IFCMEASUREWITHUNIT",
    "IFCUNITASSIGNMENT",
    "IFCDIMENSIONALEXPONENTS",
    "IFCMONETARYUNIT",
    "IFCPRESENTATIONITEM",
    "IFCPRESENTATIONLAYERASSIGNMENT",
    "IFCINDEXEDCOLOURMAP",
    "IFCCOLOURRGBLIST",
    "IFCCOLOURSPECIFICATION",
    "IFCSURFACESTYLESHADING",
    "IFCPRESENTATIONSTYLE",
    "IFCPRESENTATIONSTYLEASSIGNMENT",
    "IFCMATERIALDEFINITION",
    "IFCMATERIALUSAGEDEFINITION",
    "IFCMATERIAL",
    "IFCMATERIALLIST",
    "IFCMATERIALLAYER",
    "IFCMATERIALLAYERSET",
    "IFCMATERIALLAYERSETUSAGE",
    "IFCRELASSOCIATESMATERIAL",
    "IFCRELAGGREGATES",
    "IFCRELNESTS",
    "IFCRELCONTAINEDINSPATIALSTRUCTURE",
    "IFCRELDEFINESBYTYPE",
};

// These records mix render dependencies with ordinary descriptive metadata.
pub const product_attributes = [_][]const u8{ "ObjectPlacement", "Representation" };
pub const extra_product_attributes = [_]struct { root: []const u8, attributes: []const []const u8 }{
    .{ .root = "IFCGRID", .attributes = &.{ "UAxes", "VAxes", "WAxes" } },
    .{ .root = "IFCBUILDINGSTOREY", .attributes = &.{"Elevation"} },
};
pub const context_attributes = [_][]const u8{ "UnitsInContext", "RepresentationContexts" };
pub const metadata_attributes = [_][]const u8{ "Name", "Description", "GlobalId", "Tag", "LongName", "ProfileName", "LayerSetName", "AxisTag" };

pub fn isA(schema: Schema, type_id: u16, roots: []const []const u8) bool {
    for (roots) |name| {
        if (schema.entityIndex(name)) |root| {
            if (schema.isA(type_id, root)) return true;
        }
    }
    return false;
}

/// Edit-summary classes of one entity type, subtypes included: the `isA`
/// checks above, resolved once per schema at compile time.
pub const TypeFlags = packed struct(u8) {
    /// IFCRELATIONSHIP or IFCTYPEOBJECT.
    relationship: bool = false,
    resource: bool = false,
    product: bool = false,
    /// IFCCONTEXT or IFCPROJECT.
    context: bool = false,
    type_object: bool = false,
    /// Bit i: `extra_product_attributes[i].root`.
    extra: u2 = 0,
    _: u1 = 0,
};

/// Flags of `type_id`; none for an unknown or opaque type.
pub fn typeFlags(schema: Schema, type_id: u16) TypeFlags {
    const table: []const TypeFlags = switch (schema) {
        inline else => |s| &comptime flagTable(s),
    };
    return if (type_id < table.len) table[type_id] else .{};
}

fn flagTable(comptime schema: Schema) [schema.entityCount()]TypeFlags {
    @setEvalBranchQuota(200_000);
    comptime std.debug.assert(extra_product_attributes.len == 2);
    var own: [schema.entityCount()]u8 = @splat(0);
    const marks = .{
        .{ [_][]const u8{ "IFCRELATIONSHIP", "IFCTYPEOBJECT" }, TypeFlags{ .relationship = true } },
        .{ resource_roots, TypeFlags{ .resource = true } },
        .{ [_][]const u8{"IFCPRODUCT"}, TypeFlags{ .product = true } },
        .{ [_][]const u8{ "IFCCONTEXT", "IFCPROJECT" }, TypeFlags{ .context = true } },
        .{ [_][]const u8{"IFCTYPEOBJECT"}, TypeFlags{ .type_object = true } },
        .{ [_][]const u8{extra_product_attributes[0].root}, TypeFlags{ .extra = 1 } },
        .{ [_][]const u8{extra_product_attributes[1].root}, TypeFlags{ .extra = 2 } },
    };
    for (marks) |mark| for (mark[0]) |name| {
        if (schema.entityIndex(name)) |root| own[root] |= @bitCast(mark[1]);
    };
    var table: [schema.entityCount()]TypeFlags = undefined;
    for (&table, 0..) |*flags, t| {
        var bits: u8 = 0;
        var current: ?u16 = @intCast(t);
        while (current) |c| : (current = schema.supertypeIndex(c)) bits |= own[c];
        flags.* = @bitCast(bits);
    }
    return table;
}

// ---------------------------------------------------------------------------
// Shared render role table (M4-B)
//
// One schema-bound table drives M1 invalidation coverage, the M4 scoped
// geometry closure and its role index, and M6/M7 graph clients. Forward
// entries name references the readers follow from a visited row. Inverse
// entries name relationship attributes looked up at a visited key: an
// `endpoint` role includes the holder, a `membership` role includes the holder
// for the visited member only and never expands its other members.
// `conservative` entries are invalidation and graph coverage that no current
// geometry reader consumes; the render closure skips them.

/// Bumped whenever an entry, profile or consumption changes.
pub const role_coverage_version: u32 = 3;

pub const Direction = enum(u8) { forward, inverse };
pub const Pruning = enum(u8) { none, endpoint, membership };
pub const Consumption = enum(u8) { consumed, conservative };

pub const Profiles = packed struct(u8) {
    /// Geometry preparation, batches and geometry exports.
    render: bool = false,
    /// Colour index and material fallback.
    display: bool = false,
    /// Void graph and analytic opening checks.
    openings: bool = false,
    /// M6 impact analysis and M7 Compare graph evidence.
    graph: bool = false,
    /// M1 edit-summary invalidation.
    invalidation: bool = false,
    _: u3 = 0,

    pub fn intersects(self: Profiles, other: Profiles) bool {
        return @as(u8, @bitCast(self)) & @as(u8, @bitCast(other)) != 0;
    }
};

pub const Role = struct {
    /// Stable key, `family.attribute` in lower snake case.
    key: []const u8,
    /// Holder entity family root; subtypes are included.
    family: []const u8,
    /// Schema attribute name on the holder.
    attribute: []const u8,
    direction: Direction,
    pruning: Pruning = .none,
    consumption: Consumption,
    profiles: Profiles,
    /// Scalar attributes read alongside the edge, for invalidation.
    scalars: []const []const u8 = &.{},
};

const render_display: Profiles = .{ .render = true, .display = true, .graph = true, .invalidation = true };
const render_openings: Profiles = .{ .render = true, .openings = true, .graph = true, .invalidation = true };
const render_forward: Profiles = .{ .render = true, .graph = true, .invalidation = true };
const graph_only: Profiles = .{ .graph = true, .invalidation = true };

pub const roles = [_]Role{
    // Product, placement and representation.
    .{ .key = "product.object_placement", .family = "IFCPRODUCT", .attribute = "ObjectPlacement", .direction = .forward, .consumption = .consumed, .profiles = render_forward },
    .{ .key = "product.representation", .family = "IFCPRODUCT", .attribute = "Representation", .direction = .forward, .consumption = .consumed, .profiles = render_forward },
    .{ .key = "grid.u_axes", .family = "IFCGRID", .attribute = "UAxes", .direction = .forward, .consumption = .consumed, .profiles = render_forward },
    .{ .key = "grid.v_axes", .family = "IFCGRID", .attribute = "VAxes", .direction = .forward, .consumption = .consumed, .profiles = render_forward },
    .{ .key = "grid.w_axes", .family = "IFCGRID", .attribute = "WAxes", .direction = .forward, .consumption = .consumed, .profiles = render_forward },
    .{ .key = "grid_axis.axis_curve", .family = "IFCGRIDAXIS", .attribute = "AxisCurve", .direction = .forward, .consumption = .consumed, .profiles = render_forward },
    .{ .key = "mapped_item.mapping_source", .family = "IFCMAPPEDITEM", .attribute = "MappingSource", .direction = .forward, .consumption = .consumed, .profiles = render_forward },
    .{ .key = "mapped_item.mapping_target", .family = "IFCMAPPEDITEM", .attribute = "MappingTarget", .direction = .forward, .consumption = .consumed, .profiles = render_forward },
    .{ .key = "representation_map.mapped_representation", .family = "IFCREPRESENTATIONMAP", .attribute = "MappedRepresentation", .direction = .forward, .consumption = .consumed, .profiles = render_forward },
    .{ .key = "representation.context_of_items", .family = "IFCREPRESENTATION", .attribute = "ContextOfItems", .direction = .forward, .consumption = .consumed, .profiles = render_forward },
    .{ .key = "representation.items", .family = "IFCREPRESENTATION", .attribute = "Items", .direction = .forward, .consumption = .consumed, .profiles = render_forward },
    // Display.
    .{ .key = "indexed_colour_map.mapped_to", .family = "IFCINDEXEDCOLOURMAP", .attribute = "MappedTo", .direction = .inverse, .pruning = .endpoint, .consumption = .consumed, .profiles = render_display },
    .{ .key = "styled_layer.assigned_items", .family = "IFCPRESENTATIONLAYERWITHSTYLE", .attribute = "AssignedItems", .direction = .inverse, .pruning = .membership, .consumption = .consumed, .profiles = render_display },
    .{ .key = "styled_item.item", .family = "IFCSTYLEDITEM", .attribute = "Item", .direction = .inverse, .pruning = .endpoint, .consumption = .consumed, .profiles = render_display },
    .{ .key = "rel_associates_material.related_objects", .family = "IFCRELASSOCIATESMATERIAL", .attribute = "RelatedObjects", .direction = .inverse, .pruning = .membership, .consumption = .consumed, .profiles = render_display },
    .{ .key = "material_definition_representation.represented_material", .family = "IFCMATERIALDEFINITIONREPRESENTATION", .attribute = "RepresentedMaterial", .direction = .inverse, .pruning = .endpoint, .consumption = .consumed, .profiles = render_display },
    // Openings and fills.
    .{ .key = "rel_projects_element.relating_element", .family = "IFCRELPROJECTSELEMENT", .attribute = "RelatingElement", .direction = .inverse, .pruning = .endpoint, .consumption = .consumed, .profiles = render_forward },
    .{ .key = "rel_projects_element.related_feature_element", .family = "IFCRELPROJECTSELEMENT", .attribute = "RelatedFeatureElement", .direction = .inverse, .pruning = .endpoint, .consumption = .consumed, .profiles = render_forward },
    .{ .key = "rel_voids_element.relating_building_element", .family = "IFCRELVOIDSELEMENT", .attribute = "RelatingBuildingElement", .direction = .inverse, .pruning = .endpoint, .consumption = .consumed, .profiles = render_openings },
    .{ .key = "rel_fills_element.relating_opening_element", .family = "IFCRELFILLSELEMENT", .attribute = "RelatingOpeningElement", .direction = .inverse, .pruning = .endpoint, .consumption = .conservative, .profiles = graph_only },
    .{ .key = "rel_fills_element.related_building_element", .family = "IFCRELFILLSELEMENT", .attribute = "RelatedBuildingElement", .direction = .inverse, .pruning = .endpoint, .consumption = .conservative, .profiles = graph_only },
    // Type.
    .{ .key = "rel_defines_by_type.related_objects", .family = "IFCRELDEFINESBYTYPE", .attribute = "RelatedObjects", .direction = .inverse, .pruning = .membership, .consumption = .consumed, .profiles = render_display },
    .{ .key = "type_product.representation_maps", .family = "IFCTYPEPRODUCT", .attribute = "RepresentationMaps", .direction = .forward, .consumption = .conservative, .profiles = graph_only },
    // Hierarchy and shape aspects.
    .{ .key = "rel_aggregates.relating_object", .family = "IFCRELAGGREGATES", .attribute = "RelatingObject", .direction = .inverse, .pruning = .endpoint, .consumption = .conservative, .profiles = graph_only },
    .{ .key = "rel_aggregates.related_objects", .family = "IFCRELAGGREGATES", .attribute = "RelatedObjects", .direction = .inverse, .pruning = .membership, .consumption = .consumed, .profiles = render_openings },
    .{ .key = "rel_nests.relating_object", .family = "IFCRELNESTS", .attribute = "RelatingObject", .direction = .inverse, .pruning = .endpoint, .consumption = .conservative, .profiles = graph_only },
    .{ .key = "rel_nests.related_objects", .family = "IFCRELNESTS", .attribute = "RelatedObjects", .direction = .inverse, .pruning = .membership, .consumption = .conservative, .profiles = graph_only },
    .{ .key = "rel_contained_in_spatial_structure.related_elements", .family = "IFCRELCONTAINEDINSPATIALSTRUCTURE", .attribute = "RelatedElements", .direction = .inverse, .pruning = .membership, .consumption = .conservative, .profiles = graph_only },
    .{ .key = "rel_contained_in_spatial_structure.relating_structure", .family = "IFCRELCONTAINEDINSPATIALSTRUCTURE", .attribute = "RelatingStructure", .direction = .inverse, .pruning = .endpoint, .consumption = .conservative, .profiles = graph_only },
    .{ .key = "shape_aspect.part_of_product_definition_shape", .family = "IFCSHAPEASPECT", .attribute = "PartOfProductDefinitionShape", .direction = .inverse, .pruning = .endpoint, .consumption = .conservative, .profiles = graph_only },
    .{ .key = "shape_aspect.shape_representations", .family = "IFCSHAPEASPECT", .attribute = "ShapeRepresentations", .direction = .forward, .consumption = .conservative, .profiles = graph_only },
    .{ .key = "building_storey.elevation", .family = "IFCBUILDINGSTOREY", .attribute = "Elevation", .direction = .forward, .consumption = .conservative, .profiles = graph_only, .scalars = &.{"Elevation"} },
    // Global context.
    .{ .key = "context.representation_contexts", .family = "IFCPROJECT", .attribute = "RepresentationContexts", .direction = .forward, .consumption = .consumed, .profiles = render_forward },
    .{ .key = "context.units_in_context", .family = "IFCPROJECT", .attribute = "UnitsInContext", .direction = .forward, .consumption = .consumed, .profiles = render_forward },
};

/// Whole-type reads of the geometry readers: every live row of these families
/// enters the closure with its forward references, in saved order. Includes
/// contexts outside any root's forward chain (failure classifier) and the
/// georeferencing operation families. Absent families are skipped per schema.
pub const global_families = [_][]const u8{
    "IFCPROJECT",
    "IFCGEOMETRICREPRESENTATIONCONTEXT",
    "IFCUNITASSIGNMENT",
    "IFCCOORDINATEOPERATION",
};

/// Families whose references the closure never expands: the renderer reads
/// their targets (points only) through cursors, or they hold no references.
pub const leaf_families = [_][]const u8{ "IFCCARTESIANPOINT", "IFCPOLYLOOP", "IFCCARTESIANPOINTLIST" };

/// A role bound to one schema: holder type and zero-based attribute index.
pub const Bound = struct {
    role: u8,
    family: u16,
    attribute: u16,
};

/// Bind every role whose family and attribute exist in `schema`.
/// Returns the number of bound entries written to `out`.
pub fn bind(schema: Schema, out: *[roles.len]Bound) usize {
    var n: usize = 0;
    for (roles, 0..) |role, i| {
        const family = schema.entityIndex(role.family) orelse continue;
        const attribute = schema.attrIndex(family, role.attribute) orelse continue;
        out[n] = .{ .role = @intCast(i), .family = family, .attribute = attribute };
        n += 1;
    }
    return n;
}

pub fn roleIndex(key: []const u8) ?u8 {
    for (roles, 0..) |role, i| if (std.mem.eql(u8, role.key, key)) return @intCast(i);
    return null;
}

const std = @import("std");
