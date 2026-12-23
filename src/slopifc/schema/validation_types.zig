//! Interned validation expressions; aliases are resolved by codegen, not at runtime.
const std = @import("std");

pub const Kind = enum(u8) { unsupported, number, integer, string, boolean, logical, binary, entity, enumeration, list, set, array, bag, select };
pub const unique: u8 = 1;
pub const optional_element: u8 = 2;
pub const fixed: u8 = 4;
pub const width: u8 = 8;
pub const unknown_bounds: u8 = 16;
/// UNIQUE elements are references (directly or through an entity-only SELECT).
pub const unique_references: u8 = 32;
/// UNIQUE elements share a declared scalar or ordered aggregate value shape.
pub const unique_values: u8 = 64;
/// Underlying EXPRESS REAL, as distinct from NUMBER (which accepts integers).
pub const real_number: u8 = 128;

pub const Node = extern struct {
    kind: Kind,
    flags: u8 = 0,
    /// Aggregate element node or entity index; unused by scalar nodes.
    target: u16 = 0,
    /// Aggregate bounds; enum/SELECT member offset/count; scalar width in upper.
    lower: i32 = -1,
    upper: i32 = -1,
};

pub const Alternative = extern struct {
    name_offset: u32,
    type_id: u16,
};

pub const UniqueRule = extern struct {
    name_offset: u32,
    owner: u16,
    attributes: [2]u16,
    count: u8,
    supported: bool,
};

pub const InverseRule = struct {
    owner: u16,
    slot: u16,
    lower: u16,
    upper: ?u16,
    name: []const u8,
};

pub const Coverage = struct {
    named_types: u32,
    type_nodes: u32,
    enum_types: u32,
    enum_literals: u32,
    select_types: u32,
    select_alternatives: u32,
    select_members: u32,
    select_types_unchecked: u32,
    /// Interned width constraints; an ambiguously encoded value may remain unchecked.
    width_constraints_supported: u32 = 0,
    width_constraints_unchecked: u32,
    dynamic_bounds_unchecked: u32,
    unsupported_expressions: u32,
    derived_redeclarations: bool = false,
    derived_redeclaration_count: u32 = 0,
    derived_entity_count: u32 = 0,
    derived_slot_count: u32 = 0,
    aggregate_uniqueness: bool = false,
    unique_reference_nodes: u32 = 0,
    unique_value_nodes: u32 = 0,
    unique_nodes_unchecked: u32 = 0,
    entity_unique_rules_supported: u32 = 0,
    entity_unique_rules_unchecked: u32 = 0,
    where_rules: bool = false,
    complete_entities: u32 = 0,
};

pub const Table = struct {
    nodes: []const Node,
    enum_members: []const u32,
    enum_strings: []const u8,
    select_alternatives: []const Alternative,
    select_names: []const u8,
    select_members: []const u16,
    inverse_rules: []const InverseRule = &.{},
    /// Per concrete entity, the FOR slots to inspect and nonzero minima to seed.
    inverse_sources: []const u64 = &.{},
    inverse_required: []const u64 = &.{},
    unique_rules: []const UniqueRule = &.{},
    unique_names: []const u8 = "",
    unique_masks: []const u32 = &.{},

    pub fn uniqueName(self: Table, rule: UniqueRule) []const u8 {
        return std.mem.sliceTo(self.unique_names[rule.name_offset..], 0);
    }

    pub fn uniqueMask(self: Table, entity: u16) u32 {
        return if (entity < self.unique_masks.len) self.unique_masks[entity] else 0;
    }

    pub fn node(self: Table, id: ?u16) Node {
        const index = id orelse return .{ .kind = .unsupported };
        return if (index < self.nodes.len) self.nodes[index] else .{ .kind = .unsupported };
    }

    pub fn enumContains(self: Table, descriptor: Node, literal: []const u8) bool {
        const start: usize = @intCast(descriptor.lower);
        const count: usize = @intCast(descriptor.upper);
        for (self.enum_members[start..][0..count]) |offset| {
            const name = std.mem.sliceTo(self.enum_strings[offset..], 0);
            if (std.ascii.eqlIgnoreCase(name, literal)) return true;
        }
        return false;
    }

    /// Literal count of an enumeration node.
    pub fn enumCount(descriptor: Node) usize {
        return if (descriptor.kind == .enumeration) @intCast(descriptor.upper) else 0;
    }

    /// The literal at `index`, in EXPRESS declaration order.
    pub fn enumLiteral(self: Table, descriptor: Node, index: usize) []const u8 {
        const start: usize = @intCast(descriptor.lower);
        return std.mem.sliceTo(self.enum_strings[self.enum_members[start + index]..], 0);
    }

    pub fn selectMembers(self: Table, descriptor: Node) []const u16 {
        const start: usize = @intCast(descriptor.lower);
        const count: usize = @intCast(descriptor.upper);
        return self.select_members[start..][0..count];
    }

    /// SELECT closures are sorted by their distinct EXPRESS names, not by the
    /// interned payload shape: IfcLabel and IfcIdentifier both contain STRING.
    pub fn selectMember(self: Table, descriptor: Node, name: []const u8) ?u16 {
        const members = self.selectMembers(descriptor);
        var lower: usize = 0;
        var upper = members.len;
        while (lower < upper) {
            const middle = lower + (upper - lower) / 2;
            const alternative = self.select_alternatives[members[middle]];
            const member_name = std.mem.sliceTo(self.select_names[alternative.name_offset..], 0);
            switch (std.ascii.orderIgnoreCase(name, member_name)) {
                .lt => upper = middle,
                .gt => lower = middle + 1,
                .eq => return alternative.type_id,
            }
        }
        return null;
    }
};

pub const EnumerationEntry = extern struct {
    name_offset: u32,
    /// Enumeration node in the schema's validation table.
    node: u16,
};

/// Named enumeration types (every type that resolves to an enumeration),
/// sorted case-insensitively. Generated beside, not inside, the validation
/// table: only callers that name enumerations (the native edit ABI) link it.
pub const EnumerationRegistry = struct {
    names: []const u8,
    entries: []const EnumerationEntry,

    pub fn name(self: EnumerationRegistry, entry: EnumerationEntry) []const u8 {
        return std.mem.sliceTo(self.names[entry.name_offset..], 0);
    }

    /// The node of an enumeration type, matched ASCII case-insensitively.
    pub fn find(self: EnumerationRegistry, type_name: []const u8) ?u16 {
        var lower: usize = 0;
        var upper = self.entries.len;
        while (lower < upper) {
            const middle = lower + (upper - lower) / 2;
            const entry = self.entries[middle];
            switch (std.ascii.orderIgnoreCase(type_name, self.name(entry))) {
                .lt => upper = middle,
                .gt => lower = middle + 1,
                .eq => return entry.node,
            }
        }
        return null;
    }
};

comptime {
    std.debug.assert(@sizeOf(Node) == 12);
}
