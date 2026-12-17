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
