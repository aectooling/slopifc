//! Root of the Compare object linked into `slopifc.wasm` (`build.zig`).
//! A separate compilation keeps the C1a engine out of the read path's LLVM
//! module; see `wasm/compare_exports.zig`.
pub const slopifc_compare_object = true;

comptime {
    _ = @import("wasm/compare_exports.zig");
    _ = @import("wasm/ids_exports.zig");
}
pub const clash_exports = @import("wasm/clash_exports.zig");
comptime {
    _ = clash_exports;
}
