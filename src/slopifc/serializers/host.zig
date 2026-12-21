//! Shared dependencies for `serializers/` so the WASM build can compile the
//! cold export formats with ReleaseSmall while keeping parser, geometry,
//! material, and common types owned by the main `wasm_mod`.
pub const serializer_dependencies = @This();

pub const common = @import("common.zig");
pub const parser = @import("../parser/parser.zig");
pub const ifc_file = @import("../parser/ifc_file.zig");
pub const step_fixture = @import("../testing/step_fixture.zig");
pub const wasm_sort = @import("../wasm_sort.zig");
pub const geom = @import("../geom/geom.zig");
pub const mesh = @import("../geom/mesh.zig");
pub const mesh_faces = @import("../geom/mesh_faces.zig");
pub const mesh_cache = @import("../geom/mesh_cache.zig");
pub const vec = @import("../geom/vec.zig");
pub const scope = @import("../geom/scope.zig");
pub const mapping = @import("../geom/mapping.zig");
pub const prepared_geometry = @import("../geom/prepared_geometry.zig");
pub const preparation_context = @import("../geom/preparation_context.zig");
pub const faceted_error = @import("../geom/faceted_error.zig");
pub const final_source_witness = @import("../geom/final_source_witness.zig");
pub const text_geometry = @import("../geom/text_geometry.zig");
pub const color = @import("../materials/color.zig");
pub const material_table = @import("../materials/material_table.zig");
pub const units = @import("../units.zig");
pub const brep_writer = @import("../testing/brep_writer.zig");
pub const edit_real = @import("../edit/real.zig");
pub const native_geometry = @import("../native_geometry.zig");
