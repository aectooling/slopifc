//! Edit-engine tests: save/reopen oracles, writer round trips and differentials.
test {
    _ = @import("edit/authoring_test.zig");
    _ = @import("edit/bim_move_to_storey_test.zig");
    _ = @import("edit/bim_type_shape_test.zig");
    _ = @import("edit/checks_test.zig");
    _ = @import("edit/compare_soundness_test.zig");
    _ = @import("edit/compare_test.zig");
    _ = @import("edit/delete_check_test.zig");
    _ = @import("edit/geometry_stream_test.zig");
    _ = @import("edit/live_outputs_test.zig");
    _ = @import("edit/live_validation_test.zig");
    _ = @import("edit/live_validation_v2_test.zig");
    _ = @import("edit/merge_test.zig");
    _ = @import("edit/meshes_test.zig");
    _ = @import("edit/pin_test.zig");
    _ = @import("edit/profile_rings.zig");
    _ = @import("edit/properties_test.zig");
    _ = @import("edit/raw_statement_test.zig");
    _ = @import("edit/read_view_test.zig");
    _ = @import("edit/ref_scan.zig");
    _ = @import("edit/reference_index_test.zig");
    _ = @import("edit/refresh_test.zig");
    _ = @import("edit/safe_delete_test.zig");
    _ = @import("edit/scoped_geometry_test.zig");
    _ = @import("edit/transform_test.zig");
    _ = @import("edit/tx_batch_dedup_test.zig");
    _ = @import("edit/value_test.zig");
    _ = @import("edit/bim_wall_joints_test.zig");
    _ = @import("edit/writer_test.zig");
    _ = @import("live_geometry.zig");
}
