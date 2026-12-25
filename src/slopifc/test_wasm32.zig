//! wasm32-wasi root: the 32-bit edit and geometry paths the viewer runs.
//! Keep here so imports stay inside src/slopifc.
test {
    _ = @import("wasm_sort.zig");
    _ = @import("sha256.zig");
    _ = @import("geom/tapered_extrude.zig");
    _ = @import("geom/csg_primitives.zig");
    _ = @import("geom/poly_csg.zig");
    _ = @import("geom/boolean_test.zig");
    _ = @import("serializers/skip_tally.zig");
    _ = @import("edit/meshes_test.zig");
    _ = @import("edit/delete_check_test.zig");
    _ = @import("edit/profile_rings.zig");
    _ = @import("edit/pin_test.zig");
    _ = @import("edit/read_view_test.zig");
    _ = @import("edit/transform_test.zig");
    _ = @import("edit/merge_test.zig");
    _ = @import("edit/compare_test.zig");
    _ = @import("edit/compare_soundness_test.zig");
    _ = @import("edit/live_validation_test.zig");
    _ = @import("edit/live_validation_v2_test.zig");
    _ = @import("edit/scoped_geometry_test.zig");
    _ = @import("live_geometry.zig");
    _ = @import("edit/geometry_stream_test.zig");
    _ = @import("edit/refresh_test.zig");
}
test {
    _ = @import("clash/clash_test.zig");
}
