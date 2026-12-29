//! 3. Change: a wider window and a fire rating for the outer walls, in a new file. Then compare the two.
const std = @import("std");
const slopifc = @import("slopifc");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const old: slopifc.Model = try .open(arena, "house.ifc");
    defer old.close();
    const now: slopifc.Model = try .open(arena, "house.ifc");
    defer now.close();

    for (try now.ofType("IfcWindow")) |window| {
        if (std.mem.eql(u8, try now.get(.text, window, "Name"), "Garden window"))
            _ = try now.run("update_hosted_window", .{ .window_id = window, .offset_along_wall = 3.9, .width = 3.2 });
    }
    var outer: std.ArrayList(u64) = .empty;
    for (try now.ofType("IfcWall")) |wall| {
        if (!std.mem.eql(u8, try now.get(.text, wall, "Name"), "Partition")) try outer.append(arena, wall);
    }
    try now.addPropertySet(outer.items, "Pset_WallCommon", &.{
        .{ "FireRating", .{ .typed = .{ "IFCLABEL", &.{ .text = "REI 60" } } } },
        .{ "IsExternal", .{ .typed = .{ "IFCBOOLEAN", &.{ .boolean = true } } } },
    }, .{});
    try now.save("house-2.ifc");

    for (try slopifc.compare(old, now)) |part| {
        const name = try now.get(.text, try now.byGuid(part.guid), "Name");
        std.debug.print("{s:<10} {s:<15} {s}\n", .{ part.status, name, try std.mem.join(arena, ", ", part.categories) });
    }
}
