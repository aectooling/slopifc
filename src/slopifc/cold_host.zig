//! Shared dependencies for cold root-level modules (`validator.zig`,
//! `validation_preflight.zig`, `georeferencing.zig`) so the WASM build can
//! compile them with ReleaseSmall while keeping shared parser, schema, and
//! geometry types owned by the main `wasm_mod`.
pub const root_cold_dependencies = @This();

pub const geom_mapping = @import("geom/mapping.zig");
pub const parser_diagnostic = @import("parser/diagnostic.zig");
pub const parser_entity_instance = @import("parser/entity_instance.zig");
pub const parser = @import("parser/parser.zig");
pub const parser_step_tokenizer = @import("parser/step_tokenizer.zig");
pub const schema_metadata = @import("schema/metadata.zig");
pub const schema_registry = @import("schema/registry.zig");
pub const testing_allocation_failures = @import("testing/allocation_failures.zig");
pub const testing_georeferencing_fixture = @import("testing/georeferencing_fixture.zig");
pub const testing_repeat = @import("testing/repeat.zig");
pub const testing_step_fixture = @import("testing/step_fixture.zig");
pub const units = @import("units.zig");
pub const validation_preflight = @import("validation_preflight.zig");
pub const validator = @import("validator.zig");
pub const wasm_sort = @import("wasm_sort.zig");
