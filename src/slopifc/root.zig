//! slopifc library API.

pub const parser = @import("parser/parser.zig");
pub const schema = @import("schema/schema.zig");
pub const semantic = @import("semantic/relation_index.zig");
// Keep cross-module proof helpers outside the supported library API.
pub const geom = struct {
    const implementation = @import("geom/geom.zig");
    pub const scope = implementation.scope;
    pub const profile_curves = implementation.profile_curves;
    pub const PreparationContext = implementation.PreparationContext;
    pub const targetAllocator = implementation.targetAllocator;
    pub const AnalyticExtrude = implementation.AnalyticExtrude;
    pub const ConvertGeomOptions = implementation.ConvertGeomOptions;
    pub const Mesh = implementation.Mesh;
    pub const Error = implementation.Error;
    pub const diagnostics = implementation.diagnostics;
    pub const curve_quality = implementation.curve_quality;
    pub const tessellateBareExtrudedSolid = implementation.tessellateBareExtrudedSolid;
    pub const tessellateBareExtrudedSolidWithQuality = implementation.tessellateBareExtrudedSolidWithQuality;
    pub const walkAnalytical = implementation.walkAnalytical;
    pub const ItemMesh = implementation.ItemMesh;
    pub const walkElementGrouped = implementation.walkElementGrouped;
    pub const walkElementGroupedForRender = implementation.walkElementGroupedForRender;
};
pub const geometry_batches = @import("geometry_batches.zig");
pub const serializers = @import("serializers/serializers.zig");
pub const conversion = @import("conversion.zig");
pub const validator = @import("validator.zig");
pub const georeferencing = @import("georeferencing.zig");
pub const analytic = @import("analytic/queries.zig");

pub const version = "0.2.2";
pub const geometry_report = @import("geometry_report.zig");
pub const clash = @import("clash/clash.zig");
