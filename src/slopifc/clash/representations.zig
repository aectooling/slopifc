//! A single model can supply different geometry for each side of a clash.
//! Keep its model and EXPRESS ids intact for self, assembly and host exclusions.
const std = @import("std");
const types = @import("types.zig");
pub const Selector = @import("../geom/representation.zig").Selector;

pub const Pass = struct {
    selector: Selector,
    sides: u32,

    /// Apply after loading a descriptor and joining its local face partitions.
    /// The input set bits already reflect the caller's product filters.
    pub fn instance(self: Pass, local: types.Product, mesh_base: usize) error{InvalidGeometry}!?types.Product {
        var product = local;
        product.set &= self.sides;
        if (product.set == 0) return null;
        const base = std.math.cast(u32, mesh_base) orelse return error.InvalidGeometry;
        product.geometry = std.math.add(u32, base, local.geometry) catch return error.InvalidGeometry;
        return product;
    }
};

pub const Plan = struct {
    a: Selector,
    b: Selector,
    /// Distinct preparation requests may differ in ID filters or quality even
    /// when their representation constraints are identical.
    separate: bool = false,

    pub fn init(a: Selector, b: Selector) error{InvalidOptions}!Plan {
        try a.validate();
        try b.validate();
        return .{ .a = a, .b = b };
    }

    /// Equal requests can share one preparation, including overlapping sets.
    pub fn first(self: Plan) Pass {
        return .{ .selector = self.a, .sides = if (!self.separate and self.a.eql(self.b)) 3 else 1 };
    }

    pub fn second(self: Plan) ?Pass {
        if (!self.separate and self.a.eql(self.b)) return null;
        return .{ .selector = self.b, .sides = 2 };
    }

    /// With distinct geometry, even two unrestricted sets need cross-set
    /// filtering. Otherwise Body/Body and Clearance/Clearance leak into A/B.
    pub fn flags(self: Plan, requested: u32) u32 {
        return if (!self.separate and self.a.eql(self.b)) requested else requested | 4;
    }
};
