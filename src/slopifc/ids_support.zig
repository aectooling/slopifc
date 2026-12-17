//! The snapshot and Compare types belong to the same compilation module as
//! the view bridge. IDS can optimize its own code for size while passing
//! these types directly across the Zig call boundary.
pub const pin = @import("edit/pin.zig");
pub const lazy = @import("parser/lazy_value.zig");
pub const strings = @import("parser/step_string.zig");
pub const tokenizer = @import("parser/step_tokenizer.zig");
pub const routing = @import("edit/compare/routing.zig");
pub const evidence = @import("edit/compare/evidence.zig");
pub const units = @import("edit/compare/units.zig");
pub const control = @import("edit/compare/control.zig");
pub const counter = @import("edit/compare/counter.zig");
pub const result = @import("edit/compare/result.zig");
