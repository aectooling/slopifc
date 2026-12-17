//! Shared radian limits for mapping and authoring revolutions.
const std = @import("std");

pub const full_turn: f64 = 2.0 * std.math.pi;
pub const full_turn_tolerance: f64 = 1e-7;
// Evaluated at comptime precision and then rounded once, exactly as the
// reader's original inline bound was.
pub const max_angle: f64 = 2.0 * std.math.pi + 1e-7;
