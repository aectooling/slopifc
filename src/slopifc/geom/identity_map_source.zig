//! Private, allocation-free source relation; never approval or a publication hook.
const frame = @import("source_frame.zig");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;

pub const Path = struct {
    selected_representation_id: u64,
    mapped_item_id: u64,
    source_map_id: u64,
    source_placement_id: u64,
    target_operator_id: u64,
    mapped_representation_id: u64,
    leaf_item_id: u64,
    leaf_ordinal: u16,
};

pub const zeroOrigin = frame.zeroOrigin;

fn canonicalAxis(file: *const IfcFile, target: Entity, attribute: usize, axis: usize) bool {
    const value = target.valueAt(attribute) orelse return false;
    if (value == .omitted) return true;
    const direction = file.refAt(target, attribute) orelse return false;
    if (!direction.isType("IFCDIRECTION") or frame.rawAttribute(file, direction, 1) != null) return false;
    const ratios = frame.rawAttribute(file, direction, 0) orelse return false;
    if (ratios.kind != .list or ratios.childCount() != 3) return false;
    for (0..3) |component| if (!frame.canonicalLiteral(ratios.child(@intCast(component)) orelse return false, if (component == axis) 1 else 0)) return false;
    return true;
}

/// Caller has authentically reselected this product representation/item relation.
/// Does NOT select products/Body, establish global path uniqueness, validate
/// contexts/metres/source geometry, or authorize cached/final output. Recapture
/// these scalar IDs AND ordinal against immutable original records at final use.
/// Initial domain: one mapped item, one map level, <=256 distinct extrusion
/// leaves. Other source/target frames, operators, relations and nesting decline.
pub fn qualify(file: *const IfcFile, selected_representation_id: u64, mapped_item_id: u64, leaf_item_id: u64) ?Path {
    const bound = relation(file, selected_representation_id, mapped_item_id) orelse return null;
    const representation = file.byId(bound.mapped_representation_id) orelse return null;
    const leaves = representation.listAt(3) orelse return null;
    if (leaves.len == 0 or leaves.len > 256) return null;
    var ordinal: ?u16 = null;
    for (leaves, 0..) |arg, i| {
        const id = arg.value.asRef() orelse return null;
        const leaf = file.byId(id) orelse return null;
        if (!leaf.isType("IFCEXTRUDEDAREASOLID")) return null;
        for (leaves[0..i]) |prior| if (prior.value.asRef() == id) return null;
        if (id == leaf_item_id) ordinal = @intCast(i);
    }
    const leaf_ordinal = ordinal orelse return null;
    return .{ .selected_representation_id = bound.selected_representation_id, .mapped_item_id = bound.mapped_item_id, .source_map_id = bound.source_map_id, .source_placement_id = bound.source_placement_id, .target_operator_id = bound.target_operator_id, .mapped_representation_id = bound.mapped_representation_id, .leaf_item_id = leaf_item_id, .leaf_ordinal = leaf_ordinal };
}

pub const Relation = struct {
    selected_representation_id: u64,
    mapped_item_id: u64,
    source_map_id: u64,
    source_placement_id: u64,
    target_operator_id: u64,
    mapped_representation_id: u64,
};

/// Exact one-level identity relation only; no leaf, precision or approval policy.
pub fn relation(file: *const IfcFile, selected_representation_id: u64, mapped_item_id: u64) ?Relation {
    const selected = file.byId(selected_representation_id) orelse return null;
    if (!selected.isType("IFCSHAPEREPRESENTATION") or selected.args.len != 4) return null;
    const items = selected.listAt(3) orelse return null;
    if (items.len != 1 or items[0].value.asRef() != mapped_item_id) return null;
    const mapped = file.byId(mapped_item_id) orelse return null;
    if (!mapped.isType("IFCMAPPEDITEM") or mapped.args.len != 2) return null;
    const source_map = file.refAt(mapped, 0) orelse return null;
    if (!source_map.isType("IFCREPRESENTATIONMAP") or source_map.args.len != 2) return null;
    const representation = file.refAt(source_map, 1) orelse return null;
    if (!representation.isType("IFCSHAPEREPRESENTATION") or representation.args.len != 4 or representation.id == selected.id) return null;
    const origin = file.refAt(source_map, 0) orelse return null;
    if (!origin.isType("IFCAXIS2PLACEMENT3D") or origin.args.len != 3) return null;
    // c999 proves canonical signed-axis provenance; raw origin tokens prove
    // exact zero instead of merely parse-equal or rounded nominal identity.
    const source = frame.placement(file, origin) orelse return null;
    if (!source.nominal.isIdentity() or !zeroOrigin(file, origin, 0) or
        !canonicalAxis(file, origin, 1, 2) or !canonicalAxis(file, origin, 2, 0)) return null;
    const target = file.refAt(mapped, 1) orelse return null;
    if (!target.isType("IFCCARTESIANTRANSFORMATIONOPERATOR3D") or target.args.len != 5 or !zeroOrigin(file, target, 2)) return null;
    if (!canonicalAxis(file, target, 0, 0) or !canonicalAxis(file, target, 1, 1) or !canonicalAxis(file, target, 4, 2)) return null;
    const scale = frame.rawAttribute(file, target, 3) orelse return null;
    if (scale.kind != .omitted and !frame.canonicalLiteral(scale, 1)) return null;
    // IFC/mapper level = target * inverse(source MappingOrigin). Both are
    // exact I in this domain, so incoming * level preserves source frame/order.
    // Optional target axes default to +X/+Y/+Z and Scale defaults to1; these
    // are exactly the canonical branches of the existing strict mapper.
    return .{ .selected_representation_id = selected.id, .mapped_item_id = mapped.id, .source_map_id = source_map.id, .source_placement_id = origin.id, .target_operator_id = target.id, .mapped_representation_id = representation.id };
}
