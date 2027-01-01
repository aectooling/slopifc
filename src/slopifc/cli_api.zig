//! The slopifc view of the library: the public root API plus the native
//! edit session adapter, which the `edit`, `create` and `session` commands call
//! directly (the same Zig functions that back the C ABI). The public package
//! root (root.zig) is unchanged.
const root = @import("root.zig");

pub const analytic = root.analytic;
pub const conversion = root.conversion;
pub const geom = root.geom;
pub const repair_faces = @import("geom/repair_faces.zig");
pub const geometry_report = root.geometry_report;
pub const geometry_batches = root.geometry_batches;
pub const georeferencing = root.georeferencing;
pub const parser = root.parser;
pub const schema = root.schema;
pub const semantic = root.semantic;
pub const serializers = root.serializers;
pub const validator = root.validator;
pub const version = root.version;
pub const sha256 = @import("sha256.zig");

pub const native_edit = struct {
    pub const abi = @import("native_edit_abi.zig");
    pub const session = @import("native_edit_session.zig");
    pub const helpers = @import("native_edit_helpers.zig");
    pub const named = @import("native_edit_named.zig");
    pub const commands = @import("native_edit_commands.zig");
    pub const create = @import("native_edit_create.zig");
    pub const inspect = @import("native_edit_inspect.zig");
    pub const ledger = @import("native_edit_ledger.zig");
    pub const enumerations = @import("native_edit_enumerations.zig");
    pub const path = @import("native_edit_path.zig");
    pub const validate = @import("native_edit_validate.zig");
    pub const compare = @import("native_edit_compare.zig");
    pub const compare_types = @import("edit/compare/types.zig");
    pub const views = @import("native_edit_view.zig");
    pub const points = @import("native_edit_points.zig");
    pub const edit_list = @import("native_edit_list.zig");
    pub const transform = @import("native_edit_transform.zig");
    pub const values = @import("edit/value.zig");
};
