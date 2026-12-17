//! Create a two-storey IFC building and stream it to a file.
const std = @import("std");
const core = @import("slopifc_authoring");
const author = core.authoring;
const Vec3 = author.Vec3;
const Value = core.edit.values.Value;

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    var args = try init.minimal.args.iterateAllocator(a);
    defer args.deinit();
    _ = args.next();
    const output = args.next() orelse return error.MissingOutputPath;
    const schema_name = args.next() orelse "IFC4";
    const schema: core.Schema = if (std.mem.eql(u8, schema_name, "IFC4")) .ifc4 else if (std.mem.eql(u8, schema_name, "IFC2X3")) .ifc2x3 else if (std.mem.eql(u8, schema_name, "IFC4X3_ADD2")) .ifc4x3_add2 else return error.UnknownSchema;
    const copies = try std.fmt.parseInt(u32, args.next() orelse "8", 10);
    if (copies == 0 or copies > 10000) return error.InvalidCopyCount;

    var store = try author.emptyStore(a, schema);
    defer store.deinit();
    const base: core.edit.Base = .{ .store = &store, .schema = schema };
    var model = core.edit.EditOverlay.init(a, 0);
    defer model.deinit();

    // Entropy belongs to the host. The same workflow works with injected bytes.
    var random: [author.requiredRandomBytes(true)]u8 = undefined;
    try init.io.randomSecure(&random);
    try model.begin();
    const boot = try author.bootstrap(&model, base, .{
        .project_name = "Bulk authoring example",
        .spatial = .{ .site = "Site", .building = "Building", .storey = "Ground" },
        .owner = if (schema == .ifc2x3) .{
            .person = "Author",
            .organization = "Example",
            .application = "slopifc",
            .application_identifier = "slopifc",
            .application_version = "0.2.1",
            .timestamp = 1760000000,
        } else null,
    }, &random);
    _ = try model.commit(base);
    const upper = try addUpperStorey(init.io, &model, base, boot);

    try model.begin();
    var solids: [6]u64 = undefined;
    var metrics: author.BulkMetrics = .{};
    try author.addSweptSolids(&model, base, .{
        .profile_kinds = &.{ .rectangle, .rectangle, .rectangle, .i_shape, .circle, .rectangle },
        .profile_parameters = &.{ .{ 4, 0.25, 0, 0 }, .{ 4, 0.25, 0, 0 }, .{ 1, 0.5, 0, 0 }, .{ 0.6, 0.8, 0.1, 0.12 }, .{ 0.5, 0, 0, 0 }, .{ 3, 2, 0, 0 } },
        .placements = .{ .positions = &.{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0.5, 0.25, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 } } },
        .kinds = &.{ .extrusion, .extrusion, .extrusion, .extrusion, .revolution, .extrusion },
        .directions = &.{ .{ 0, 0, 1 }, .{ 0, 0, 1 }, .{ 1, 0, 1 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
        .axis_origins = &.{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ -2, 0, 0 }, .{ 0, 0, 0 } },
        .depths_or_angles = &.{ 3, 2.75, 0.8, 3, std.math.pi / 2.0, 0.2 },
    }, &solids, &metrics, null);
    _ = try model.commit(base);

    const translations = try a.alloc(Vec3, copies);
    defer a.free(translations);
    const axes = try a.alloc(Vec3, copies);
    defer a.free(axes);
    const x = try a.alloc(Vec3, copies);
    defer a.free(x);
    const scales = try a.alloc(f64, copies);
    defer a.free(scales);
    const mirrored = try a.alloc(bool, copies);
    defer a.free(mirrored);
    for (translations, axes, x, scales, mirrored, 0..) |*position, *axis, *ref_dir, *scale, *mirror, i| {
        position.* = .{ 3 * @as(f64, @floatFromInt(i)), 8, 0 };
        axis.* = .{ 0, 0, 1 };
        ref_dir.* = .{ 0, 1, 0 };
        scale.* = 2;
        mirror.* = i % 2 != 0;
    }
    const mapped = try a.alloc(u64, copies);
    defer a.free(mapped);
    try model.begin();
    _ = try author.addMappedItems(&model, base, .{
        .body_context = boot.body_context,
        .items = solids[2..3],
        .transforms = .{ .positions = translations, .axes = axes, .ref_directions = x },
        .scales = scales,
        .mirrored = mirrored,
    }, mapped, &metrics, null);
    _ = try model.commit(base);

    var mesh: [1]u64 = undefined;
    var mesh_metrics: core.meshes.Metrics = .{};
    try model.begin();
    try core.meshes.stage(&model, base, .{
        .positions = .{ .f32 = &.{ 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3 } },
        .indices = &.{ 0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3 },
        .offsets = &.{ 0, 0 },
        .closed = &.{1},
    }, &mesh, &mesh_metrics, null);
    _ = try model.commit(base);

    const labels = [_][]const u8{ "Ground wall", "Upper wall", "Mesh", "I-shape", "Revolved", "Door", "Window", "Beam", "Slab" };
    const fixed = labels.len;
    const count = copies + fixed;
    const kinds = try a.alloc(author.ProductKind, count);
    defer a.free(kinds);
    kinds[0..fixed].* = .{ .wall, .wall, .building_element_proxy, .column, .building_element_proxy, .door, .window, .beam, .slab };
    @memset(kinds[fixed..], .furniture);
    const placements = try a.alloc(Vec3, count);
    defer a.free(placements);
    placements[0..fixed].* = .{ .{ 6, 3, 0 }, .{ 6, 3, 0 }, .{ 10, 2, 0 }, .{ 12, 2, 0 }, .{ 16, 2, 0 }, .{ 2, 12, 0 }, .{ 8, 12, 0 }, .{ 12, 12, 0 }, .{ 16, 12, 0 } };
    @memset(placements[fixed..], .{ 0, 0, 0 });
    const product_axes = try a.alloc(Vec3, count);
    defer a.free(product_axes);
    @memset(product_axes, .{ 0, 0, 1 });
    product_axes[5] = .{ 0, -1, 0 };
    const product_x = try a.alloc(Vec3, count);
    defer a.free(product_x);
    @memset(product_x, .{ 1, 0, 0 });
    product_x[5] = .{ 0, 0, 1 };
    const containers = try a.alloc(u64, count);
    defer a.free(containers);
    containers[0..fixed].* = .{ boot.storey, upper, upper, upper, upper, upper, boot.storey, upper, boot.storey };
    @memset(containers[fixed..], boot.storey);
    const items = try a.alloc(u64, count);
    defer a.free(items);
    items[0..fixed].* = .{ solids[0], solids[1], mesh[0], solids[3], solids[4], solids[2], solids[1], solids[3], solids[5] };
    @memcpy(items[fixed..], mapped);
    const item_offsets = try a.alloc(u64, count + 1);
    defer a.free(item_offsets);
    for (item_offsets, 0..) |*offset, i| offset.* = i;
    // This file shows UTF-8 name bytes with terminal offsets. The empty
    // spans after the labels are present empty names for the furniture.
    const name_offsets = try a.alloc(u64, count + 1);
    defer a.free(name_offsets);
    const names = try std.mem.join(a, "", &labels);
    defer a.free(names);
    name_offsets[0] = 0;
    for (labels, 0..) |label, i| name_offsets[i + 1] = name_offsets[i] + label.len;
    @memset(name_offsets[fixed + 1 ..], names.len);
    const entropy = try a.alloc(u8, (@as(usize, count) + 2) * 16);
    defer a.free(entropy);
    try init.io.randomSecure(entropy);
    const ids = try a.alloc(u64, count);
    defer a.free(ids);
    try model.begin();
    try author.addProducts(&model, base, .{
        .kinds = kinds,
        .placements = .{ .positions = placements, .axes = product_axes, .ref_directions = product_x },
        .containers = containers,
        .body_context = boot.body_context,
        .owner_history = boot.owner_history,
        .items = items,
        .item_offsets = item_offsets,
        .names = names,
        .name_offsets = name_offsets,
        .random_bytes = entropy,
    }, ids, &metrics, null);
    _ = try model.commit(base);

    var save = try core.writer.Pull.init(a, base, &model, 64 * 1024);
    defer save.deinit();
    const file = try std.Io.Dir.cwd().createFile(init.io, output, .{});
    defer file.close(init.io);
    while (try save.next()) |chunk| {
        try file.writeStreamingAll(init.io, chunk);
        try save.accept();
    }
    std.debug.print("{s}: {d} products, {d} records, output {s}\n", .{ schema_name, count, model.live_count, output });
}

fn addUpperStorey(io: std.Io, model: *core.edit.EditOverlay, base: core.edit.Base, boot: author.Result) !u64 {
    var entropy: [2][16]u8 = undefined;
    try io.randomSecure(std.mem.asBytes(&entropy));
    const storey_id = author.globalId(entropy[0]);
    const relation_id = author.globalId(entropy[1]);
    const owner: Value = if (boot.owner_history != 0) .{ .ref = boot.owner_history } else .omitted;
    // The bootstrap generated these records in this order, but read the
    // building placement through its attribute instead of assuming its ID.
    const row = model.appendedRow(boot.building).?;
    const building = model.bytes(base, model.state(base, row).record);
    const building_placement = try std.fmt.parseInt(u64, core.edit.EditOverlay.attr(building, 5).?[1..], 10);
    try model.begin();
    const point = try model.createTyped(base, "IFCCARTESIANPOINT", &.{.{ .list = &.{ .{ .real64 = 0 }, .{ .real64 = 0 }, .{ .real64 = 4 } } }});
    const axis = try model.createTyped(base, "IFCAXIS2PLACEMENT3D", &.{ .{ .ref = point }, .omitted, .omitted });
    const local = try model.createTyped(base, "IFCLOCALPLACEMENT", &.{ .{ .ref = building_placement }, .{ .ref = axis } });
    const upper = try model.createTyped(base, "IFCBUILDINGSTOREY", &.{
        .{ .string = &storey_id }, owner, .{ .string = "Upper" }, .omitted, .omitted, .{ .ref = local }, .omitted, .omitted, .{ .enumeration = "ELEMENT" }, .{ .real64 = 4 },
    });
    _ = try model.createTyped(base, "IFCRELAGGREGATES", &.{
        .{ .string = &relation_id }, owner, .omitted, .omitted, .{ .ref = boot.building }, .{ .list = &.{.{ .ref = upper }} },
    });
    _ = try model.commit(base);
    return upper;
}
