//! 1. Build: a small house with walls, a door, windows, a roof and two rooms.
const std = @import("std");
const slopifc = @import("slopifc");

const clay = .{ 0.87, 0.84, 0.79, 1 };
const oak = .{ 0.62, 0.47, 0.33, 1 };
const glass = .{ 0.70, 0.80, 0.84, 0.4 };
const dark = .{ 0.36, 0.37, 0.38, 1 };
const length = 8.0; // metres
const width = 5.0;
const height = 2.6;
const thickness = 0.3;
const edge = thickness / 2.0;

pub fn main(init: std.process.Init) !void {
    const model: slopifc.Model = try .create(init.arena.allocator(), .IFC4, "2026-01-01T12:00:00");
    defer model.close();
    const storey = (try model.bootstrap(.{ .project_name = "Small house", .site = "Garden", .building = "House", .storey = "Ground floor" })).storey;

    // Walls run along their middle line. Joined, their corners are mitred.
    const south = try wall(model, storey, "South wall", .{ 0, 0 }, .{ length, 0 }, thickness);
    const east = try wall(model, storey, "East wall", .{ length, 0 }, .{ length, width }, thickness);
    const north = try wall(model, storey, "North wall", .{ length, width }, .{ 0, width }, thickness);
    const west = try wall(model, storey, "West wall", .{ 0, width }, .{ 0, 0 }, thickness);
    for ([_][2]u64{ .{ south, east }, .{ east, north }, .{ north, west }, .{ west, south } }) |pair|
        _ = try model.run("join_walls", .{ .wall_a_id = pair[0], .wall_b_id = pair[1], .mode = "auto" });
    _ = try wall(model, storey, "Partition", .{ 5, edge }, .{ 5, width - edge }, 0.12);

    // Doors and windows sit in a wall and cut their own opening.
    _ = try model.run("place_hosted_door", .{ .wall_id = south, .name = "Front door", .offset_along_wall = 3.6, .sill_height = 0, .width = 1, .height = 2.1, .frame_width = 0.06, .frame_depth = 0.1, .frame_rgba = oak, .panel_rgba = oak });
    inline for (.{ .{ "Kitchen window", south, 1, 1.6 }, .{ "Bedroom window", south, 5.8, 1.4 }, .{ "Garden window", north, 4.2, 2.6 } }) |window| {
        const name, const host, const along, const wide = window;
        _ = try model.run("place_hosted_window", .{ .wall_id = host, .name = name, .offset_along_wall = along, .sill_height = 0.9, .width = wide, .height = 1.3, .frame_width = 0.06, .frame_depth = 0.1, .frame_rgba = oak, .glass_rgba = glass });
    }

    _ = try model.run("create_slab", .{ .storey_id = storey, .name = "Floor", .outline = rectangle(-edge, -edge, length + edge, width + edge), .base_z = -0.2, .thickness = 0.2, .body_rgba = clay });
    _ = try model.run("create_roof", .{ .storey_id = storey, .name = "Roof", .outline = rectangle(-0.7, -0.7, length + 0.7, width + 0.7), .eave_z = height, .thickness = 0.25, .body_rgba = dark });
    _ = try model.run("create_space", .{ .storey_id = storey, .name = "Living room", .outline = rectangle(edge, edge, 4.94, width - edge), .base_z = 0, .height = height });
    _ = try model.run("create_space", .{ .storey_id = storey, .name = "Bedroom", .outline = rectangle(5.06, edge, length - edge, width - edge), .base_z = 0, .height = height });

    try model.save("house.ifc");
    std.debug.print("house.ifc\n", .{});
}

fn wall(model: slopifc.Model, storey: u64, name: []const u8, start: [2]f64, end: [2]f64, thick: f64) !u64 {
    const made = try model.run("create_straight_wall", .{ .storey_id = storey, .name = name, .start = start, .end = end, .base_z = 0, .height = height, .thickness = thick, .body_rgba = clay });
    return made.id("wall_id");
}

fn rectangle(x0: f64, y0: f64, x1: f64, y1: f64) [4][2]f64 {
    return .{ .{ x0, y0 }, .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 } };
}
