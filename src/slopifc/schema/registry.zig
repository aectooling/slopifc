//! Exact registry for every bundled IFC schema release.

const std = @import("std");

pub const Release = enum {
    ifc2x3_tc1,
    ifc4_add2_tc1,
    ifc4x3_add2,
};

pub const Inventory = struct {
    entities: u32,
    types: u32,
    global_rules: u32,
    functions: u32,
    procedures: u32,
    where_sections: u32,
    unique_sections: u32,
    derive_sections: u32,
    inverse_sections: u32,
    ifc_instance_v1_covered: u32,
    ifc_express_v1_covered: u32,
};

pub const Entry = struct {
    release: Release,
    release_name: []const u8,
    canonical_identifier: []const u8,
    aliases: []const []const u8,
    express_path: []const u8,
    source_url: []const u8,
    license_notice: []const u8,
    sha256: []const u8,
    inventory: Inventory,

    pub fn accepts(self: Entry, name: []const u8) bool {
        if (std.ascii.eqlIgnoreCase(name, self.canonical_identifier)) return true;
        for (self.aliases) |alias| {
            if (std.ascii.eqlIgnoreCase(name, alias)) return true;
        }
        return false;
    }
};

const ifc2x3_aliases = [_][]const u8{"IFC2X3TC1"};
const ifc4_aliases = [_][]const u8{ "IFC4ADD2", "IFC4ADD2TC1" };

pub const entries = [_]Entry{
    .{
        .release = .ifc2x3_tc1,
        .release_name = "IFC2X3 TC1",
        .canonical_identifier = "IFC2X3",
        .aliases = &ifc2x3_aliases,
        .express_path = "codegen/schemas/IFC2X3.exp",
        .source_url = "https://standards.buildingsmart.org/IFC/RELEASE/IFC2x3/TC1/IFC2X3_TC1.exp",
        .license_notice = "THIRD_PARTY_NOTICES.md#IFC-schema-material",
        .sha256 = "49a2f28b3922382ea25d737dbe207a909237d2b8b7c639e300cec723e92c2459",
        .inventory = .{
            .entities = 653,
            .types = 327,
            .global_rules = 2,
            .functions = 38,
            .procedures = 0,
            .where_sections = 249,
            .unique_sections = 16,
            .derive_sections = 45,
            .inverse_sections = 63,
            .ifc_instance_v1_covered = @import("ifc2x3.zig").validation_coverage.complete_entities,
            .ifc_express_v1_covered = 0,
        },
    },
    .{
        .release = .ifc4_add2_tc1,
        .release_name = "IFC4 ADD2 TC1",
        .canonical_identifier = "IFC4",
        .aliases = &ifc4_aliases,
        .express_path = "codegen/schemas/IFC4.exp",
        .source_url = "https://standards.buildingsmart.org/IFC/RELEASE/IFC4/ADD2_TC1/IFC4_ADD2_TC1.exp",
        .license_notice = "THIRD_PARTY_NOTICES.md#IFC-schema-material",
        .sha256 = "8aa0cbdbde9015796a226e325a67cfc743b338e9b4ade36e5b36b2931b5d4423",
        .inventory = .{
            .entities = 776,
            .types = 397,
            .global_rules = 2,
            .functions = 47,
            .procedures = 0,
            .where_sections = 448,
            .unique_sections = 3,
            .derive_sections = 49,
            .inverse_sections = 82,
            .ifc_instance_v1_covered = @import("ifc4.zig").validation_coverage.complete_entities,
            .ifc_express_v1_covered = 0,
        },
    },
    .{
        .release = .ifc4x3_add2,
        .release_name = "IFC4X3 ADD2",
        .canonical_identifier = "IFC4X3_ADD2",
        .aliases = &.{},
        .express_path = "codegen/schemas/IFC4X3_ADD2.exp",
        .source_url = "https://standards.buildingsmart.org/IFC/RELEASE/IFC4_3/HTML/IFC4X3_ADD2.exp",
        .license_notice = "THIRD_PARTY_NOTICES.md#IFC-schema-material",
        .sha256 = "f67c8762b13a099c28082061e6f16b9ef1284ceec34069792afc702725675860",
        .inventory = .{
            .entities = 876,
            .types = 436,
            .global_rules = 2,
            .functions = 48,
            .procedures = 0,
            .where_sections = 511,
            .unique_sections = 3,
            .derive_sections = 47,
            .inverse_sections = 85,
            .ifc_instance_v1_covered = @import("ifc4x3_add2.zig").validation_coverage.complete_entities,
            .ifc_express_v1_covered = 0,
        },
    },
};

pub fn find(name: []const u8) ?*const Entry {
    for (&entries) |*entry| {
        if (entry.accepts(name)) return entry;
    }
    return null;
}

pub fn byRelease(release: Release) *const Entry {
    return switch (release) {
        .ifc2x3_tc1 => &entries[0],
        .ifc4_add2_tc1 => &entries[1],
        .ifc4x3_add2 => &entries[2],
    };
}

test "registry inventories match generated schema inputs" {
    try expectInventory(entries[0], @import("ifc2x3.zig"));
    try expectInventory(entries[1], @import("ifc4.zig"));
    try expectInventory(entries[2], @import("ifc4x3_add2.zig"));
}

fn expectInventory(entry: Entry, comptime generated: anytype) !void {
    try std.testing.expectEqual(entry.inventory.ifc_instance_v1_covered, generated.validation_coverage.complete_entities);
    try std.testing.expectEqual(entry.inventory.entities, generated.entity_count);
    try std.testing.expectEqual(entry.inventory.types, generated.type_count);
    try std.testing.expectEqual(entry.inventory.global_rules, generated.global_rule_count);
    try std.testing.expectEqual(entry.inventory.functions, generated.function_count);
    try std.testing.expectEqual(entry.inventory.procedures, generated.procedure_count);
    try std.testing.expectEqual(entry.inventory.where_sections, generated.where_section_count);
    try std.testing.expectEqual(entry.inventory.unique_sections, generated.unique_section_count);
    try std.testing.expectEqual(entry.inventory.derive_sections, generated.derive_section_count);
    try std.testing.expectEqual(entry.inventory.inverse_sections, generated.inverse_section_count);
}
