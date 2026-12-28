//! Shared numerical limits for mapping and authoring revolutions.
const std = @import("std");

pub const full_turn: f64 = 2.0 * std.math.pi;
pub const full_turn_tolerance: f64 = 1e-7;
// Evaluated at comptime precision and then rounded once, exactly as the
// reader's original inline bound was.
pub const max_angle: f64 = 2.0 * std.math.pi + 1e-7;

/// Allow for normalization, projection and summation in binary64. Scale
/// by the magnitudes entering the projection, in project length units.
pub fn roundoff(magnitude: f64) f64 {
    return 16 * std.math.floatEps(f64) * magnitude;
}
