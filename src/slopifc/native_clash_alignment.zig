//! Reader federation uses the same metadata projection as GetGeoreferencing.
//! The geometry projection alone can omit coordinate operations.
const std = @import("std");
const geo = @import("georeferencing.zig");
const reports = @import("native_reports.zig");
const File = @import("native_file.zig").NativeFile;
const IfcFile = @import("parser/parser.zig").IfcFile;
const t = @import("clash/types.zig");
const incompatible = error.IncompatibleGeoreferencing;

pub const Alignment = struct {
    mapped: ?bool = null,
    crs: geo.ProjectedCRS = .{},

    pub fn apply(self: *Alignment, al: std.mem.Allocator, scratch: std.mem.Allocator, file: *File, parsed: *const IfcFile, products: []t.Product, control: *t.Control) !void {
        try control.tick();
        var subset = try reports.georeferencingProjection(scratch, file);
        defer subset.deinit();
        var report = try geo.read(scratch, &subset);
        defer report.deinit();
        const data = report.data;
        const mapped = data.operations.len != 0;
        if (self.mapped) |previous| if (mapped != previous) return incompatible;
        self.mapped = mapped;
        if (!mapped) return;
        if (data.operations.len != 1) return incompatible;
        const op = data.operations[0];
        if (op.status != .supported) return incompatible;
        try self.match(al, op.crs orelse return incompatible);

        // A single transformation for a whole preparation is safe only when
        // every 3D context has that root. Separate 2D plans are common.
        const source = std.fmt.parseInt(u64, op.source_context_id orelse return incompatible, 10) catch return incompatible;
        var roots = parsed.byType("IFCGEOMETRICREPRESENTATIONCONTEXT");
        while (roots.next()) |root| {
            const dimension = (root.valueAt(2) orelse return incompatible).asReal() orelse return incompatible;
            if ((root.id == source and dimension != 3) or (root.id != source and dimension != 2)) return incompatible;
        }
        for (data.contexts) |context| if (context.root_context_id == null) return incompatible;

        const m = op.map_from_model_metres orelse return incompatible;
        const unit = op.target_metres_per_unit orelse return incompatible;
        var map: t.Transform = undefined;
        for (0..4) |i| {
            const vector = t.scale(m[i * 4 ..][0..3].*, unit);
            if (!finite(vector)) return incompatible;
            if (i == 3) map.offset = vector else map.cols[i] = vector;
        }
        for (products) |*product| {
            try control.tick();
            // Keep the large map translation in the model origin. Transform
            // the precise, relative instance translation as a vector.
            product.origin = map.apply(product.origin);
            product.matrix.offset = map.linear(product.matrix.offset);
            if (!finite(product.origin) or !finite(product.matrix.offset)) return incompatible;
            for (&product.matrix.cols) |*col| {
                col.* = map.linear(col.*);
                if (!finite(col.*)) return incompatible;
            }
        }
    }

    // Accumulate known fields across all readers, including when the first
    // reader omits a datum that two later readers disagree on.
    fn match(self: *Alignment, al: std.mem.Allocator, crs: geo.ProjectedCRS) !void {
        inline for (.{ "name", "geodetic_datum", "vertical_datum", "map_projection", "map_zone" }) |field| {
            const value = std.mem.trim(u8, @field(crs, field) orelse "", " \t\r\n");
            if (value.len != 0) {
                if (@field(self.crs, field)) |known| {
                    if (!std.ascii.eqlIgnoreCase(known, value)) return incompatible;
                } else @field(self.crs, field) = try al.dupe(u8, value);
            } else if (comptime std.mem.eql(u8, field, "name")) return incompatible;
        }
    }
};

fn finite(v: t.V) bool {
    return @reduce(.And, @abs(v) < @as(t.V, @splat(t.inf)));
}
