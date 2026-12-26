//! M7 C1a native Compare engine and v1 DTOs. See `compare/engine.zig` for
//! the pipeline, `compare/result.zig` for the owned result and page shapes
//! and `docs/plans/ifc-write-edit-m7/compare-v1.md` for the wire contract.
pub const types = @import("compare/types.zig");
pub const engine = @import("compare/engine.zig");
pub const result = @import("compare/result.zig");
pub const evidence = @import("compare/evidence.zig");
pub const groups = @import("compare/groups.zig");
pub const wire = @import("compare/wire.zig");

pub const compare = engine.compare;
pub const Request = engine.Request;
pub const Endpoint = engine.Endpoint;
pub const Result = result.Result;
pub const Categories = types.Categories;
pub const Category = types.Category;
pub const GroupMode = types.GroupMode;
pub const Limits = types.Limits;
