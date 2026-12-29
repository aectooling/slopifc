//! 4. Draw: a floor plan as SVG. Every shape becomes triangles; where they cross a level plane there is a line.
const std = @import("std");
const slopifc = @import("slopifc");

const level = 1.2; // metres above the floor
const scale = 100; // pixels per metre

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var path: std.Io.Writer.Allocating = .init(arena);
    var lines: usize = 0;
    for (try slopifc.triangles(arena, "house-2.ifc")) |corners| {
        var cut: std.ArrayList([2]f64) = .empty;
        for (corners, [_]usize{ 1, 2, 0 }) |p, next| {
            const q = corners[next];
            if ((p[2] > level) == (q[2] > level)) continue;
            const t = (level - p[2]) / (q[2] - p[2]);
            try cut.append(arena, .{ scale * std.math.lerp(p[0], q[0], t), -scale * std.math.lerp(p[1], q[1], t) });
        }
        if (cut.items.len == 0) continue;
        const from, const to = cut.items[0..2].*;
        try path.writer.print("M{d:.2} {d:.2}L{d:.2} {d:.2}", .{ from[0], from[1], to[0], to[1] });
        lines += 1;
    }
    const svg = try std.fmt.allocPrint(arena,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="-60 -560 920 620"><path d="{s}" fill="none" stroke="#222" stroke-width="2"/></svg>
    , .{path.written()});
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = "plan.svg", .data = svg });
    std.debug.print("plan.svg, {d} lines\n", .{lines});
}
