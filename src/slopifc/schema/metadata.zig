//! Uniform access to the generated IFC metadata tables.

const std = @import("std");
const ifc2x3 = @import("ifc2x3.zig");
const ifc4 = @import("ifc4.zig");
const ifc4x3_add2 = @import("ifc4x3_add2.zig");
const registry = @import("registry.zig");
pub const validation_types = @import("validation_types.zig");

pub const AttributeKind = enum(u8) {
    unsupported = 0,
    number = 1,
    integer = 2,
    ref = 3,
    utf8 = 4,
};

pub const AggregateKind = enum(u8) { none = 0, list = 1, set = 2, array = 3, bag = 4 };

pub const Schema = enum {
    ifc2x3,
    ifc4,
    ifc4x3_add2,

    pub fn validationTable(self: Schema) validation_types.Table {
        return switch (self) {
            .ifc2x3 => ifc2x3.validation_table,
            .ifc4 => ifc4.validation_table,
            .ifc4x3_add2 => ifc4x3_add2.validation_table,
        };
    }

    pub fn validationTypeAt(self: Schema, entity_type: u16, index: u16) ?u16 {
        return switch (self) {
            .ifc2x3 => ifc2x3.validationTypeAt(entity_type, index),
            .ifc4 => ifc4.validationTypeAt(entity_type, index),
            .ifc4x3_add2 => ifc4x3_add2.validationTypeAt(entity_type, index),
        };
    }

    /// Named enumeration types; not linked unless called (see EnumerationRegistry).
    pub fn enumerationRegistry(self: Schema) validation_types.EnumerationRegistry {
        return switch (self) {
            .ifc2x3 => ifc2x3.enumeration_registry,
            .ifc4 => ifc4.enumeration_registry,
            .ifc4x3_add2 => ifc4x3_add2.enumeration_registry,
        };
    }

    /// The enumeration node of a named type (case-insensitive), or null.
    pub fn enumerationNode(self: Schema, type_name: []const u8) ?validation_types.Node {
        const node = self.enumerationRegistry().find(type_name) orelse return null;
        return self.validationTable().node(node);
    }

    pub fn validationCoverage(self: Schema) validation_types.Coverage {
        return switch (self) {
            .ifc2x3 => ifc2x3.validation_coverage,
            .ifc4 => ifc4.validation_coverage,
            .ifc4x3_add2 => ifc4x3_add2.validation_coverage,
        };
    }

    pub fn derivedSlotMask(self: Schema, entity_type: u16) u64 {
        return switch (self) {
            .ifc2x3 => ifc2x3.derivedSlotMask(entity_type),
            .ifc4 => ifc4.derivedSlotMask(entity_type),
            .ifc4x3_add2 => ifc4x3_add2.derivedSlotMask(entity_type),
        };
    }

    pub fn forName(name: []const u8) ?Schema {
        const entry = registry.find(name) orelse return null;
        return switch (entry.release) {
            .ifc2x3_tc1 => .ifc2x3,
            .ifc4_add2_tc1 => .ifc4,
            .ifc4x3_add2 => .ifc4x3_add2,
        };
    }

    pub fn entityCount(self: Schema) u16 {
        return switch (self) {
            .ifc2x3 => @intCast(ifc2x3.entity_count),
            .ifc4 => @intCast(ifc4.entity_count),
            .ifc4x3_add2 => @intCast(ifc4x3_add2.entity_count),
        };
    }

    pub fn entityIndex(self: Schema, name: []const u8) ?u16 {
        return switch (self) {
            .ifc2x3 => ifc2x3.entityIndex(name),
            .ifc4 => ifc4.entityIndex(name),
            .ifc4x3_add2 => ifc4x3_add2.entityIndex(name),
        };
    }

    pub fn entityName(self: Schema, index: u16) []const u8 {
        return switch (self) {
            .ifc2x3 => ifc2x3.entityName(index),
            .ifc4 => ifc4.entityName(index),
            .ifc4x3_add2 => ifc4x3_add2.entityName(index),
        };
    }

    pub fn maxEntityNameLen(self: Schema) usize {
        return switch (self) {
            .ifc2x3 => ifc2x3.max_entity_name_len,
            .ifc4 => ifc4.max_entity_name_len,
            .ifc4x3_add2 => ifc4x3_add2.max_entity_name_len,
        };
    }

    pub fn isA(self: Schema, instance_type: u16, query_type: u16) bool {
        return switch (self) {
            .ifc2x3 => ifc2x3.isAByIndex(instance_type, query_type),
            .ifc4 => ifc4.isAByIndex(instance_type, query_type),
            .ifc4x3_add2 => ifc4x3_add2.isAByIndex(instance_type, query_type),
        };
    }

    /// Direct supertype, or null for a root entity.
    pub fn supertypeIndex(self: Schema, entity_type: u16) ?u16 {
        const parent = switch (self) {
            .ifc2x3 => ifc2x3.supertypeIndex(entity_type),
            .ifc4 => ifc4.supertypeIndex(entity_type),
            .ifc4x3_add2 => ifc4x3_add2.supertypeIndex(entity_type),
        };
        return if (parent == 65535) null else parent;
    }

    pub fn isAbstract(self: Schema, entity_type: u16) bool {
        return switch (self) {
            .ifc2x3 => ifc2x3.isAbstract(entity_type),
            .ifc4 => ifc4.isAbstract(entity_type),
            .ifc4x3_add2 => ifc4x3_add2.isAbstract(entity_type),
        };
    }

    pub fn totalAttributeCount(self: Schema, entity_type: u16) u16 {
        return switch (self) {
            .ifc2x3 => ifc2x3.totalAttributeCount(entity_type),
            .ifc4 => ifc4.totalAttributeCount(entity_type),
            .ifc4x3_add2 => ifc4x3_add2.totalAttributeCount(entity_type),
        };
    }

    pub fn attributeNameAt(self: Schema, entity_type: u16, index: u16) ?[]const u8 {
        return switch (self) {
            .ifc2x3 => ifc2x3.attributeNameAt(entity_type, index),
            .ifc4 => ifc4.attributeNameAt(entity_type, index),
            .ifc4x3_add2 => ifc4x3_add2.attributeNameAt(entity_type, index),
        };
    }

    pub fn hasGlobalId(self: Schema, entity_type: u16) bool {
        const name = self.attributeNameAt(entity_type, 0) orelse return false;
        return std.mem.eql(u8, name, "GlobalId");
    }

    pub fn attributeTypeNameAt(self: Schema, entity_type: u16, index: u16) ?[]const u8 {
        return switch (self) {
            .ifc2x3 => ifc2x3.attributeTypeNameAt(entity_type, index),
            .ifc4 => ifc4.attributeTypeNameAt(entity_type, index),
            .ifc4x3_add2 => ifc4x3_add2.attributeTypeNameAt(entity_type, index),
        };
    }

    pub fn attributeOptionalAt(self: Schema, entity_type: u16, index: u16) bool {
        return switch (self) {
            .ifc2x3 => ifc2x3.attributeOptionalAt(entity_type, index),
            .ifc4 => ifc4.attributeOptionalAt(entity_type, index),
            .ifc4x3_add2 => ifc4x3_add2.attributeOptionalAt(entity_type, index),
        };
    }

    pub fn attributeAggregateAt(self: Schema, entity_type: u16, index: u16) AggregateKind {
        const raw: u8 = switch (self) {
            .ifc2x3 => @backingInt(ifc2x3.attributeAggregateAt(entity_type, index)),
            .ifc4 => @backingInt(ifc4.attributeAggregateAt(entity_type, index)),
            .ifc4x3_add2 => @backingInt(ifc4x3_add2.attributeAggregateAt(entity_type, index)),
        };
        return @fromBackingInt(@intCast(raw));
    }

    pub fn attributeLowerBoundAt(self: Schema, entity_type: u16, index: u16) ?u32 {
        return switch (self) {
            .ifc2x3 => ifc2x3.attributeLowerBoundAt(entity_type, index),
            .ifc4 => ifc4.attributeLowerBoundAt(entity_type, index),
            .ifc4x3_add2 => ifc4x3_add2.attributeLowerBoundAt(entity_type, index),
        };
    }

    pub fn attributeUpperBoundAt(self: Schema, entity_type: u16, index: u16) ?u32 {
        return switch (self) {
            .ifc2x3 => ifc2x3.attributeUpperBoundAt(entity_type, index),
            .ifc4 => ifc4.attributeUpperBoundAt(entity_type, index),
            .ifc4x3_add2 => ifc4x3_add2.attributeUpperBoundAt(entity_type, index),
        };
    }

    pub fn attributeKindAt(self: Schema, entity_type: u16, index: u16) AttributeKind {
        const raw: u8 = switch (self) {
            .ifc2x3 => @backingInt(ifc2x3.attributeKindAt(entity_type, index)),
            .ifc4 => @backingInt(ifc4.attributeKindAt(entity_type, index)),
            .ifc4x3_add2 => @backingInt(ifc4x3_add2.attributeKindAt(entity_type, index)),
        };
        return @fromBackingInt(@intCast(raw));
    }

    pub fn attrIndex(
        self: Schema,
        entity_type: u16,
        name: []const u8,
    ) ?u16 {
        return switch (self) {
            .ifc2x3 => ifc2x3.attrIndexByOwner(entity_type, name),
            .ifc4 => ifc4.attrIndexByOwner(entity_type, name),
            .ifc4x3_add2 => ifc4x3_add2.attrIndexByOwner(entity_type, name),
        };
    }

    pub fn attrKind(
        self: Schema,
        entity_type: u16,
        name: []const u8,
    ) AttributeKind {
        const raw: u8 = switch (self) {
            .ifc2x3 => @backingInt(ifc2x3.attrKindByOwner(entity_type, name)),
            .ifc4 => @backingInt(ifc4.attrKindByOwner(entity_type, name)),
            .ifc4x3_add2 => @backingInt(ifc4x3_add2.attrKindByOwner(entity_type, name)),
        };
        return @fromBackingInt(@intCast(raw));
    }
};
