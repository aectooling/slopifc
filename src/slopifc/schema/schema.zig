//! Generated schema modules plus a lightweight `Schema` registry for the CLI.

const std = @import("std");

pub const ifc4 = @import("ifc4.zig");
pub const ifc4x3_add2 = @import("ifc4x3_add2.zig");
pub const ifc2x3 = @import("ifc2x3.zig");
pub const metadata = @import("metadata.zig");
pub const inspection = @import("inspection.zig");
pub const registry = @import("registry.zig");

/// Summary view (name + entity list). Use the generated modules for full metadata.
pub const Schema = struct {
    name: []const u8,
    entities: []const []const u8 = &.{},

    pub fn entityCount(self: *const Schema) usize {
        return self.entities.len;
    }

    pub fn hasEntity(self: *const Schema, name: []const u8) bool {
        for (self.entities) |e| {
            if (std.ascii.eqlIgnoreCase(e, name)) return true;
        }
        return false;
    }
};

pub const ifc4_entities: []const []const u8 = &ifc4.entity_names;
pub const ifc4x3_add2_entities: []const []const u8 = &ifc4x3_add2.entity_names;
pub const ifc2x3_entities: []const []const u8 = &ifc2x3.entity_names;

pub fn forName(name: []const u8) ?Schema {
    const entry = registry.find(name) orelse return null;
    return switch (entry.release) {
        .ifc4x3_add2 => .{ .name = entry.release_name, .entities = ifc4x3_add2_entities },
        .ifc4_add2_tc1 => .{ .name = entry.release_name, .entities = ifc4_entities },
        .ifc2x3_tc1 => .{ .name = entry.release_name, .entities = ifc2x3_entities },
    };
}

test "round-trip: parse an IFC4 file through the generated schema" {
    const parser = @import("../parser/parser.zig");
    const src =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('rt.ifc','2024-01-01',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCPROJECT('guid-PROJaaaaaaaaaaaaa',#2,'Test',$,$,$,$,$,$);
        \\#2=IFCOWNERHISTORY(#3,#4,$,.ADDED.,$,$,$,0);
        \\#3=IFCPERSONANDORGANIZATION(#5,#6,$);
        \\#4=IFCAPPLICATION(#5,'0.1','app','app');
        \\#5=IFCPERSON($,$,'Alice',$,$,$,$,$);
        \\#6=IFCORGANIZATION($,'Acme',$,$,$);
        \\#7=IFCWALL('guid-WALLaaaaaaaaaaaaa',#2,'Wall-1',$,$,$,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    var file = try parser.parseBytes(std.testing.allocator, src, "rt.ifc");
    defer file.deinit();
    const ifc4_ = ifc4;

    var known: u32 = 0;
    var i: u32 = 0;
    while (i < file.instanceCount()) : (i += 1) {
        const inst = file.instanceAt(i);
        const idx = ifc4_.entityIndex(inst.type_name);
        try std.testing.expect(idx != null);
        known += 1;
    }
    try std.testing.expectEqual(@as(u32, 7), known);

    try std.testing.expect(ifc4_.isA("IFCWALL", "IFCROOT"));
    try std.testing.expect(ifc4_.isA("IFCWALL", "IFCPRODUCT"));
    try std.testing.expect(ifc4_.isA("IFCPROJECT", "IFCROOT"));
    try std.testing.expect(!ifc4_.isA("IFCPROJECT", "IFCPRODUCT"));

    var n_root: u32 = 0;
    i = 0;
    while (i < file.instanceCount()) : (i += 1) {
        const inst = file.instanceAt(i);
        if (ifc4_.isA(inst.type_name, "IFCROOT")) n_root += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), n_root);

    const wall = file.byGuid("guid-WALLaaaaaaaaaaaaa").?;
    const widx = ifc4_.entityIndex("IFCWALL").?;
    var wview = ifc4_.Entity.init(widx, wall.args);
    try std.testing.expectEqual(@as(?u16, 0), ifc4_.attrIndex("IFCWALL", "GlobalId"));
    const gid = wview.get("GlobalId");
    try std.testing.expectEqualStrings("guid-WALLaaaaaaaaaaaaa", gid.string);

    const proj = file.byGuid("guid-PROJaaaaaaaaaaaaa").?;
    const pidx = ifc4_.entityIndex("IFCPROJECT").?;
    var pview = ifc4_.Entity.init(pidx, proj.args);
    try std.testing.expectEqualStrings("guid-PROJaaaaaaaaaaaaa", pview.get("GlobalId").string);
    try std.testing.expectEqual(@as(?u16, 2), ifc4_.attrIndex("IFCPROJECT", "Name"));
    try std.testing.expectEqualStrings("Test", pview.get("Name").string);
}
