//! 2. Read: what is in the file? Lists the parts, a window schedule and what fills each wall.
const std = @import("std");
const slopifc = @import("slopifc");
const print = std.debug.print;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: slopifc.Model = try .open(arena, "house.ifc");
    defer model.close();

    var kinds: std.array_hash_map.String(u32) = .empty;
    for (try model.ofType("IfcElement")) |part| {
        const kind = try kinds.getOrPutValue(arena, try model.typeName(part), 0);
        kind.value_ptr.* += 1;
    }
    const names = try arena.dupe([]const u8, kinds.keys());
    std.mem.sort([]const u8, names, {}, alphabetical);
    for (names) |kind| print("{d:>3} {s}\n", .{ kinds.get(kind).?, kind });

    print("\nOpenings\n", .{});
    for ([_][]const u8{ "IfcDoor", "IfcWindow" }) |kind| {
        for (try model.ofType(kind)) |e|
            print("  {s:<15} {d:.2} x {d:.2} m\n", .{ try model.get(.text, e, "Name"), try model.get(.real, e, "OverallWidth"), try model.get(.real, e, "OverallHeight") });
    }

    // Relations are entities too: wall, opening, window are joined by two of them.
    print("\nWalls\n", .{});
    var fills: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
    for (try model.ofType("IfcRelFillsElement")) |r| {
        const part = try model.get(.ref, r, "RelatedBuildingElement");
        try fills.put(arena, try model.get(.ref, r, "RelatingOpeningElement"), try model.get(.text, part, "Name"));
    }
    const voids = try model.ofType("IfcRelVoidsElement");
    for (try model.ofType("IfcWall")) |wall| {
        var parts: std.ArrayList([]const u8) = .empty;
        for (voids) |r| {
            if (try model.get(.ref, r, "RelatingBuildingElement") == wall)
                try parts.append(arena, fills.get(try model.get(.ref, r, "RelatedOpeningElement")).?);
        }
        print("  {s:<15} {s}\n", .{ try model.get(.text, wall, "Name"), if (parts.items.len == 0) "-" else try std.mem.join(arena, ", ", parts.items) });
    }
}

fn alphabetical(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
