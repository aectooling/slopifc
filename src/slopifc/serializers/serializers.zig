//! Serializer registry. Each format exposes `write(file, writer)`.
const host = @import("host.zig").serializer_dependencies;

pub const formatName = @import("format_name.zig");
pub const common = host.common;
pub const tess = @import("tess.zig");
pub const json = @import("json_serializer.zig");
pub const obj = @import("obj_serializer.zig");
pub const step = @import("step_serializer.zig");
pub const step_presentation = @import("step_presentation.zig");
pub const step_tessellated = @import("step_tessellated_export.zig");
pub const step_faceted_brep = @import("step_faceted_brep_export.zig");
pub const dxf = @import("dxf_serializer.zig");
pub const glb = @import("glb_serializer.zig");
