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
