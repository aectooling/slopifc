//! The main module's bridge for the M7 C1b Compare object.
//!
//! Compare (`compare_exports.zig` and the C1a engine) is compiled as a
//! separate object and linked into `slopifc.wasm` (see `build.zig`), so LLVM
//! never sees it next to the unedited read path: no read-path helper gains a
//! caller, and no inlining decision there can change. The object reaches the
//! model only through exported functions: the A1a view exports
//! (`slopifc_wasm_edit_view_retain`/`_release`), the source digest
//! (`slopifc_wasm_source_digest`) and this one lookup. A lookup that read
//! the model's fields from a new export (its address, open generation or
//! source span) shifted 27 read-path function bodies by one or two
//! instructions in the shipped module, so liveness is a view lookup: view
//! handles are never reused within an instance.
const std = @import("std");
const models = @import("model.zig");
const types = @import("types.zig");

/// This module's layout fingerprint of the structs the Compare object reads
/// through snapshots (`edit/compare/layout.zig`); the object compares its own.
pub export fn slopifc_wasm_edit_compare_layout(out: *align(1) u64) i32 {
    if (@intFromPtr(out) % @alignOf(u32) != 0) return @backingInt(types.Status.invalid_argument);
    out.* = @import("../edit/compare/layout.zig").fingerprint;
    return types.ok;
}

/// The pinned snapshot behind view handle `view` of the model, as an
/// address; 0 when the handle is unknown.
pub export fn slopifc_wasm_edit_compare_bridge_view(handle: u32, view: u32, out: *align(1) usize) i32 {
    if (@intFromPtr(out) % @alignOf(usize) != 0) return @backingInt(types.Status.invalid_argument);
    out.* = 0;
    // Inline lookups: the bridge adds no caller to a shared helper.
    if (handle != types.model_handle or view == 0) return types.ok;
    const model = models.active orelse return types.ok;
    const state = model.edit_abi orelse return types.ok;
    for (state.views.handles.items) |item| if (item.id == view) {
        out.* = @intFromPtr(item.snapshot);
        break;
    };
    return types.ok;
}
