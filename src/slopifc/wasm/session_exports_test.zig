//! ABI-driving tests; imported only by the ABI root, above production modules.

const std = @import("std");
const testing = std.testing;
const MemoryStats = @import("types.zig").MemoryStats;
const ModelInfo = @import("types.zig").ModelInfo;
const State = @import("types.zig").State;
const Status = @import("types.zig").Status;
const abi_version = @import("types.zig").abi_version;
const addressOf = @import("memory.zig").addressOf;
const ok = @import("types.zig").ok;
const openTestModel = @import("testing.zig").openTestModel;
const test_source = @import("testing.zig").test_source;
const slopifc_wasm_alloc = @import("session_exports.zig").slopifc_wasm_alloc;
const slopifc_wasm_open = @import("session_exports.zig").slopifc_wasm_open;
const slopifc_wasm_close = @import("session_exports.zig").slopifc_wasm_close;
const slopifc_wasm_model_info = @import("session_exports.zig").slopifc_wasm_model_info;
const slopifc_wasm_memory_stats = @import("session_exports.zig").slopifc_wasm_memory_stats;

test "open indexes the model and reports its identity" {
    const handle = try openTestModel(test_source);
    defer _ = slopifc_wasm_close(handle);

    var info: ModelInfo = .{};
    try testing.expectEqual(ok, slopifc_wasm_model_info(handle, &info));
    try testing.expectEqual(abi_version, info.abi_version);
    try testing.expectEqual(@as(u32, 32), info.descriptor_size);
    try testing.expectEqual(@backingInt(State.open), info.state);
    try testing.expectEqual(@as(u32, 3), info.entity_count);
    try testing.expectEqual(info.entity_count, info.slot_high_water);
    try testing.expectEqual(@as(u32, test_source.len), info.source_byte_length);
    try testing.expectEqualStrings("IFC4", info.schema.bytes());

    var stats: MemoryStats = .{};
    try testing.expectEqual(ok, slopifc_wasm_memory_stats(handle, &stats));
    try testing.expectEqual(abi_version, stats.abi_version);
    try testing.expectEqual(@as(u32, 76), stats.descriptor_size);
    try testing.expectEqual(@as(u32, 3), stats.entity_count);
    try testing.expectEqual(@as(u32, 4), stats.express_id_width);
    try testing.expect(stats.record_index_bytes > 0);
    try testing.expectEqual(@as(u32, test_source.len), stats.source_bytes);
    try testing.expectEqual(stats.source_bytes, stats.owned_source_bytes);
}

test "interim schema permits positional reads without binding a different release" {
    const entities = @import("entity_exports.zig");
    const guid = "2Ab$4Ad$L9QuMOSyGoOAgE";
    const source = @import("../testing/step_fixture.zig").document("IFC4X3_ADD1", &.{
        "#10=IFCWALL('" ++ guid ++ "',$,'Wall',$,$,$,$,$,$);",
        "#11=IFCSLAB('def',$,'Slab',$,$,$,$,$,$);",
    });
    const handle = try openTestModel(source);
    defer _ = slopifc_wasm_close(handle);
    var info: ModelInfo = .{};
    try testing.expectEqual(ok, slopifc_wasm_model_info(handle, &info));
    try testing.expectEqualStrings("IFC4X3_ADD1", info.schema.bytes());
    var count: u32 = 0;
    try testing.expectEqual(ok, entities.slopifc_wasm_type_count(handle, &count));
    try testing.expectEqual(2, count);
    var ids: [1]u64 = undefined;
    try testing.expectEqual(ok, entities.slopifc_wasm_type_selection_ids(handle, 0, 0, &ids, ids.len));
    try testing.expectEqual(10, ids[0]);
    try testing.expectEqual(@backingInt(Status.invalid_argument), entities.slopifc_wasm_type_selection_ids(handle, 0, 1, &ids, ids.len));
    // The legacy raw lookup checks the first positional string. The SDK
    // lookup requires a declared GlobalId attribute.
    var row: u32 = undefined;
    try testing.expectEqual(ok, entities.slopifc_wasm_entity_index_for_guid(handle, guid, guid.len, &row));
    try testing.expectEqual(0, row);
    try testing.expectEqual(ok, @import("edit_exports.zig").slopifc_wasm_edit_entity_index_for_global_id(handle, guid, guid.len, &row));
    try testing.expectEqual(@import("types.zig").unresolved_entity_index, row);
    const prepare = @import("prepare_exports.zig");
    try testing.expectEqual(@backingInt(Status.parse), prepare.slopifc_wasm_prepare(handle, prepare.prepare_flag_render));
    try testing.expectEqual(@backingInt(Status.parse), @import("edit_exports.zig").slopifc_wasm_edit_begin(handle));
    const name = try @import("testing.zig").valueAt(handle, 0, &.{2});
    try testing.expectEqualStrings("Wall", name.text.bytes());
}

test "a source that is not STEP is rejected as a parse error" {
    const source = "not an ifc file at all";
    var ptr_offset: u32 = 0;
    try testing.expectEqual(ok, slopifc_wasm_alloc(source.len, &ptr_offset));
    const ptr: [*]u8 = @ptrFromInt(addressOf(ptr_offset));
    @memcpy(ptr[0..source.len], source);
    var handle: u32 = 0;
    try testing.expectEqual(
        @backingInt(Status.parse),
        slopifc_wasm_open(ptr, source.len, &handle),
    );
    try testing.expectEqual(@as(u32, 0), handle);
}
