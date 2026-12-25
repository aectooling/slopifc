//! ABI-driving tests; imported only by the ABI root, above production modules.

const std = @import("std");
const lazy_value = @import("../parser/lazy_value.zig");
const testing = std.testing;
const ok = @import("types.zig").ok;
const openTestModel = @import("testing.zig").openTestModel;
const slopifc_wasm_close = @import("session_exports.zig").slopifc_wasm_close;
const test_source = @import("testing.zig").test_source;
const valueAt = @import("testing.zig").valueAt;
const slopifc_wasm_entity_attribute_count = @import("entity_exports.zig").slopifc_wasm_entity_attribute_count;
const slopifc_wasm_product_anchor = @import("entity_exports.zig").slopifc_wasm_product_anchor;
const prepare_exports = @import("prepare_exports.zig");
const resolve = @import("model.zig").resolve;
test "lazy values decode every scalar kind and nested aggregates" {
    const handle = try openTestModel(test_source);
    defer _ = slopifc_wasm_close(handle);

    const name = try valueAt(handle, 1, &.{2});
    try testing.expectEqual(@backingInt(lazy_value.Kind.string), name.kind);
    try testing.expectEqualStrings("It's a wall", name.text.bytes());

    const predefined = try valueAt(handle, 1, &.{8});
    try testing.expectEqual(@backingInt(lazy_value.Kind.enum_), predefined.kind);
    try testing.expectEqualStrings("SOLIDWALL", predefined.text.bytes());

    const omitted = try valueAt(handle, 1, &.{1});
    try testing.expectEqual(@backingInt(lazy_value.Kind.omitted), omitted.kind);

    const coords = try valueAt(handle, 2, &.{0});
    try testing.expectEqual(@backingInt(lazy_value.Kind.list), coords.kind);
    try testing.expectEqual(@as(u32, 3), coords.child_count);
    const y = try valueAt(handle, 2, &.{ 0, 1 });
    try testing.expectEqual(@as(f64, 2.5), y.real);

    var count: u32 = 0;
    try testing.expectEqual(ok, slopifc_wasm_entity_attribute_count(handle, 1, &count));
    try testing.expectEqual(@as(u32, 9), count);
}

test "product_anchor preserves ObjectPlacement on omitted IfcStructuralActivity (#299)" {
    const src =
        \\ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('a.ifc','2026-01-01',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,#2);
        \\#2=IFCUNITASSIGNMENT((#3));
        \\#3=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#4=IFCCARTESIANPOINT((1.,0.,0.));
        \\#5=IFCAXIS2PLACEMENT3D(#4,$,$);
        \\#6=IFCLOCALPLACEMENT($,#5);
        \\#7=IFCSTRUCTURALLOADSINGLEFORCE('F',0.,0.,-10.,$,$,$);
        \\#8=IFCSTRUCTURALPOINTACTION('0000000000000000000008',$,'Placed',$,$,#6,$,#7,.GLOBAL_COORDS.,.F.);
        \\#9=IFCSTRUCTURALPOINTACTION('0000000000000000000009',$,'Unplaced',$,$,$,$,#7,.GLOBAL_COORDS.,.F.);
        \\#10=IFCCARTESIANPOINT((0.,0.,0.));
        \\#11=IFCAXIS2PLACEMENT3D(#10,$,$);
        \\#12=IFCLOCALPLACEMENT($,#11);
        \\#13=IFCBLOCK(#11,1.,1.,1.);
        \\#14=IFCSHAPEREPRESENTATION($,'Body','CSG',(#13));
        \\#15=IFCPRODUCTDEFINITIONSHAPE($,$,(#14));
        \\#16=IFCWALL('0000000000000000000016',$,'W',$,$,#12,#15,$,$);
        \\ENDSEC;END-ISO-10303-21;
    ;
    const handle = try openTestModel(src);
    defer _ = slopifc_wasm_close(handle);

    const flags = prepare_exports.prepare_flag_render | prepare_exports.prepare_flag_scope_building;
    try testing.expectEqual(ok, prepare_exports.slopifc_wasm_prepare(handle, flags));

    const projection = resolve(handle).?.projection_file.?;
    try testing.expectEqual(@as(?u32, null), projection.rowById(8));
    try testing.expectEqual(@as(?u32, null), projection.rowById(9));

    var placed_anchor: [4]f64 = undefined;
    try testing.expectEqual(ok, slopifc_wasm_product_anchor(handle, 8, &placed_anchor));
    try testing.expectEqual([4]f64{ 1, 1, 0, 0 }, placed_anchor);

    var unplaced_anchor: [4]f64 = undefined;
    try testing.expectEqual(ok, slopifc_wasm_product_anchor(handle, 9, &unplaced_anchor));
    try testing.expectEqual([4]f64{ 0, 0, 0, 0 }, unplaced_anchor);
}

test "unknown schema rejects subtype selection queries while keeping exact-type queries (#175)" {
    const entity_exports = @import("entity_exports.zig");
    const session_exports = @import("session_exports.zig");
    const types = @import("types.zig");
    const src =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('','',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4X3'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCSITE('0000000000000000000001',$,'Garden',$,$,$,$,$,.ELEMENT.,$,$,$,$,$);
        \\#2=IFCWALLSTANDARDCASE('0000000000000000000002',$,'Wall',$,$,$,$,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    const handle = try openTestModel(src);
    defer _ = slopifc_wasm_close(handle);

    var site_type: u32 = types.unresolved_entity_index;
    try testing.expectEqual(ok, entity_exports.slopifc_wasm_type_id_for_name(handle, "IfcSite", 7, &site_type));
    try testing.expect(site_type != types.unresolved_entity_index);

    // Exact-type queries succeed.
    var count: u32 = 0;
    try testing.expectEqual(ok, entity_exports.slopifc_wasm_type_selection_count(handle, site_type, 0, &count));
    try testing.expectEqual(@as(u32, 1), count);
    var ids: [1]u64 = .{0};
    try testing.expectEqual(ok, entity_exports.slopifc_wasm_type_selection_ids(handle, site_type, 0, &ids, 1));
    try testing.expectEqual(@as(u64, 1), ids[0]);
    var row: u32 = types.unresolved_entity_index;
    try testing.expectEqual(ok, entity_exports.slopifc_wasm_next_entity_matching_type(handle, site_type, 0, 0, &row));
    try testing.expectEqual(@as(u32, 0), row);

    // Subtype queries fail on unknown schema for both present and absent type IDs.
    const invalid_arg = @backingInt(types.Status.invalid_argument);
    for ([_]u32{ site_type, 0, 999 }) |tid| {
        try testing.expectEqual(invalid_arg, entity_exports.slopifc_wasm_type_selection_count(handle, tid, 1, &count));
        var err_span: types.Span = .{};
        try testing.expectEqual(ok, session_exports.slopifc_wasm_last_error(&err_span));
        try testing.expect(std.mem.indexOf(u8, err_span.bytes(), "unsupported IFC schema \"IFC4X3\"") != null);

        try testing.expectEqual(invalid_arg, entity_exports.slopifc_wasm_type_selection_ids(handle, tid, 1, &ids, 1));
        try testing.expectEqual(invalid_arg, entity_exports.slopifc_wasm_next_entity_matching_type(handle, tid, 1, 0, &row));
    }
}
