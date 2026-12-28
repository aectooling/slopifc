//! ABI-driving tests; imported only by the ABI root, above production modules.

const std = @import("std");
const parser = @import("../parser/parser.zig");
const testing = std.testing;
const MetadataDescriptor = @import("types.zig").MetadataDescriptor;
const RenderStorage = @import("model.zig").RenderStorage;
const Status = @import("types.zig").Status;
const abi_version = @import("types.zig").abi_version;
const addressOf = @import("memory.zig").addressOf;
const offsetOf = @import("memory.zig").offsetOf;
const ok = @import("types.zig").ok;
const openTestModel = @import("testing.zig").openTestModel;
const resolve = @import("model.zig").resolve;
const slopifc_wasm_close = @import("session_exports.zig").slopifc_wasm_close;
const slopifc_wasm_ids_alloc = @import("session_exports.zig").slopifc_wasm_ids_alloc;
const test_source = @import("testing.zig").test_source;
const valueAt = @import("testing.zig").valueAt;
const prepare_flag_render = @import("prepare_exports.zig").prepare_flag_render;
const prepare_flag_metadata = @import("prepare_exports.zig").prepare_flag_metadata;
const prepare_flag_scope_building = @import("prepare_exports.zig").prepare_flag_scope_building;
const prepare_flag_subtract_openings = @import("prepare_exports.zig").prepare_flag_subtract_openings;
const prepare_flag_coordinate_to_origin = @import("prepare_exports.zig").prepare_flag_coordinate_to_origin;
const prepare_flag_include_bounds = @import("prepare_exports.zig").prepare_flag_include_bounds;
const prepare_flag_include_normals = @import("prepare_exports.zig").prepare_flag_include_normals;
const slopifc_wasm_prepare = @import("prepare_exports.zig").slopifc_wasm_prepare;
const slopifc_wasm_prepare_selected = @import("prepare_exports.zig").slopifc_wasm_prepare_selected;
const slopifc_wasm_metadata_descriptor = @import("prepare_exports.zig").slopifc_wasm_metadata_descriptor;
test "prepare seals the model and publishes identity columns" {
    const handle = try openTestModel(test_source);
    defer _ = slopifc_wasm_close(handle);

    var descriptor_ptr: u32 = 0;
    try testing.expectEqual(
        @backingInt(Status.invalid_state),
        slopifc_wasm_metadata_descriptor(handle, &descriptor_ptr),
    );

    try testing.expectEqual(ok, slopifc_wasm_prepare(handle, prepare_flag_metadata));
    try testing.expectEqual(ok, slopifc_wasm_metadata_descriptor(handle, &descriptor_ptr));

    const descriptor: *const MetadataDescriptor = @ptrFromInt(addressOf(descriptor_ptr));
    try testing.expectEqual(abi_version, descriptor.abi_version);
    try testing.expectEqual(@as(u32, 48), descriptor.descriptor_size);
    try testing.expectEqual(@as(u32, 3), descriptor.row_count);
    try testing.expectEqual(@as(u32, 0), descriptor.column_count);
    try testing.expectEqual(@as(u32, 0), descriptor.columns);

    const express_ids: [*]const u64 = @ptrFromInt(addressOf(descriptor.express_ids.ptr));
    try testing.expectEqual(@as(u64, 1), express_ids[0]);
    try testing.expectEqual(@as(u64, 12), express_ids[1]);
    try testing.expectEqual(
        offsetOf((try resolve(handle).?.file.expressIdsU64()).ptr),
        descriptor.express_ids.ptr,
    );
    const entity_indices: [*]const u32 = @ptrFromInt(addressOf(descriptor.entity_indices.ptr));
    try testing.expectEqual(@as(u32, 2), entity_indices[2]);

    // A sealed model still answers lazy lookups, and never prepares twice.
    const name = try valueAt(handle, 1, &.{2});
    try testing.expectEqualStrings("It's a wall", name.text.bytes());
    try testing.expectEqual(
        @backingInt(Status.invalid_state),
        slopifc_wasm_prepare(handle, prepare_flag_metadata),
    );
    var ids_ptr: u32 = 99;
    try testing.expectEqual(@backingInt(Status.invalid_state), slopifc_wasm_ids_alloc(1, &ids_ptr));
    try testing.expectEqual(@as(u32, 0), ids_ptr);
}

test "sealed render with a semantic index retains clash translations" {
    const handle = try openTestModel(@embedFile("../testing/geometry.ifc.txt"));
    defer _ = slopifc_wasm_close(handle);
    const flags = prepare_flag_render | prepare_flag_scope_building | prepare_flag_coordinate_to_origin |
        @import("prepare_exports.zig").prepare_flag_semantic_index;
    try testing.expectEqual(ok, slopifc_wasm_prepare(handle, flags));
    const model = resolve(handle).?;
    try testing.expect(model.semantic_index != null);
    try testing.expect(model.render.instance_count > 0);
    const storage = &model.render_storage;
    try testing.expectEqual(3 * model.render.instance_count, storage.clash_translations.len);
    for (storage.clash_translations, 0..) |value, i| {
        try testing.expectEqual(storage.instance_matrices[16 * (i / 3) + 12 + i % 3], @as(f32, @floatCast(value)));
    }
}

test "native and WASM geometry produce identical owned columns" {
    const native = @import("../native_geometry.zig");
    const source = @embedFile("../testing/geometry.ifc.txt");
    var eager = parser.IfcFile.init(testing.allocator, "geometry.ifc");
    defer eager.deinit();
    try eager.loadFromBytes(source);
    const cases = [_]struct { selected: ?[]const u64, expected: []const u64 }{
        .{ .selected = null, .expected = &.{ 100, 4294967396 } },
        .{ .selected = &.{ 4294967396, 100, 100, 1, 999 }, .expected = &.{ 100, 4294967396 } },
        .{ .selected = &.{4294967396}, .expected = &.{4294967396} },
        .{ .selected = &.{}, .expected = &.{} },
        .{ .selected = &.{999}, .expected = &.{} },
    };
    for (cases) |case| {
        const handle = try openTestModel(source);
        defer _ = slopifc_wasm_close(handle);
        const flags = prepare_flag_scope_building | prepare_flag_subtract_openings |
            prepare_flag_include_normals | prepare_flag_include_bounds | prepare_flag_coordinate_to_origin;
        const status = if (case.selected) |ids|
            slopifc_wasm_prepare_selected(handle, flags | prepare_flag_render, ids.ptr, @intCast(ids.len))
        else
            slopifc_wasm_prepare(handle, flags | prepare_flag_render);
        try testing.expectEqual(ok, status);
        var result = try native.buildSelected(testing.allocator, &eager, flags, null, case.selected);
        defer result.render_storage.deinit(testing.allocator);
        const model = resolve(handle).?;
        const expected = &model.render_storage;
        const actual = &result.render_storage;
        try testing.expectEqual(@as(u32, if (case.expected.len == 0) 0 else 1), result.render.geometry_count);
        try testing.expectEqual(case.expected.len, result.render.instance_count);
        try testing.expectEqual(expected.entity_express_ids.len, model.render.entity_express_ids.len);
        try testing.expectEqual(expected.vertex_chunks.spans.len, model.render.vertex_chunks.len);
        try testing.expectEqual(expected.index_chunks.spans.len, model.render.index_chunks.len);
        try testing.expectEqual(expected.vertex_chunks.spans.len + expected.index_chunks.spans.len, model.render_chunks.len);
        for (expected.vertex_chunks.spans, model.render_chunks[0..expected.vertex_chunks.spans.len]) |ns, ws| {
            try testing.expectEqual(@as(u32, @intCast(ns.len)), ws.len);
        }
        try testing.expectEqualSlices(u64, case.expected, actual.entity_express_ids);
        inline for (.{ "vertex_chunks", "index_chunks" }) |name| {
            const a = @field(actual, name);
            const b = @field(expected, name);
            try testing.expectEqual(b.chunks.len, a.chunks.len);
            for (a.chunks, b.chunks, a.spans, b.spans) |ac, bc, as, bs| {
                try testing.expectEqual(bs.len, as.len);
                try testing.expectEqualSlices(std.meta.Elem(@TypeOf(ac)), bc[0..bs.len], ac[0..@intCast(as.len)]);
            }
        }
        try testing.expectEqual(0, expected.clash_translations.len);
        inline for (@typeInfo(RenderStorage).@"struct".field_names) |field_name| {
            if (comptime !std.mem.eql(u8, field_name, "vertex_chunks") and
                !std.mem.eql(u8, field_name, "index_chunks"))
            {
                const a = @field(actual, field_name);
                const b = @field(expected, field_name);
                try testing.expectEqualSlices(std.meta.Elem(@TypeOf(a)), b, a);
            }
        }
    }
}
