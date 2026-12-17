//! Shared helpers for the colocated WASM ABI unit tests.
//! Moved from src/slopifc/wasm_abi.zig.
//!
//! These helpers drive the exports exactly as the package does. The native
//! static region keeps every reported offset meaningful without wasm32.

const std = @import("std");
const step_fixture = @import("../testing/step_fixture.zig");
const testing = std.testing;
const wasm_memory = @import("memory.zig");
const wasm_model = @import("model.zig");
const Span = @import("types.zig").Span;
const ValueDescriptor = @import("types.zig").ValueDescriptor;
const addressOf = @import("memory.zig").addressOf;
const is_wasm = @import("types.zig").is_wasm;
const ok = @import("types.zig").ok;
const slopifc_wasm_alloc = @import("session_exports.zig").slopifc_wasm_alloc;
const slopifc_wasm_entity_value = @import("entity_exports.zig").slopifc_wasm_entity_value;
const slopifc_wasm_last_error = @import("session_exports.zig").slopifc_wasm_last_error;
const slopifc_wasm_open = @import("session_exports.zig").slopifc_wasm_open;
pub const test_source = step_fixture.document("IFC4", &.{
    "#1=IFCPROJECT('0Yj$4Ad$L9QuMOSyGoOAgE',$,'Proj',$,$,$,$,$,$);",
    "#12=IFCWALL('2Ab$4Ad$L9QuMOSyGoOAgE',$,'It''s a wall',$,$,$,$,'T1',.SOLIDWALL.);",
    "#7=IFCCARTESIANPOINT((1.,2.5,-3.));",
});

pub fn openTestModel(source: []const u8) !u32 {
    // Closing a WASM instance releases its whole heap. The host test allocator
    // cannot reclaim arbitrary frees, so reset it when simulating a fresh instance.
    if (!is_wasm and wasm_model.active == null) wasm_memory.host_fba.reset();
    var ptr_offset: u32 = 0;
    try testing.expectEqual(ok, slopifc_wasm_alloc(@intCast(source.len), &ptr_offset));
    const ptr: [*]u8 = @ptrFromInt(addressOf(ptr_offset));
    @memcpy(ptr[0..source.len], source);
    var handle: u32 = 0;
    try testing.expectEqual(ok, slopifc_wasm_open(ptr, @intCast(source.len), &handle));
    return handle;
}

pub fn valueAt(handle: u32, entity_index: u32, path: []const u32) !ValueDescriptor {
    var out: ValueDescriptor = .{};
    const status = slopifc_wasm_entity_value(handle, entity_index, path.ptr, @intCast(path.len), &out);
    try testing.expectEqual(ok, status);
    return out;
}

pub fn expectLastError(expected: []const u8) !void {
    var message: Span = .{};
    try testing.expectEqual(ok, slopifc_wasm_last_error(&message));
    try testing.expectEqualStrings(expected, message.bytes());
}
