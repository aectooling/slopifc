//! Shared identity, layer, and diffuse-color policy for STEP geometry export.

const std = @import("std");
const host = @import("host.zig").serializer_dependencies;
const common = host.common;
const color_mod = host.color;
const mat_table_mod = host.material_table;

const EntityInstance = common.EntityInstance;
const IfcFile = common.IfcFile;
const ColorIndex = color_mod.ColorIndex;
const MaterialTable = mat_table_mod.MaterialTable;

pub const ExportRecord = struct {
    source_product_id: ?u64,
    source_item_id: u64,
    product_type: []const u8,
    geometry_entity_id: usize,
    label: []const u8,
    style_slot: ?usize,
};

pub const Presentation = struct {
    allocator: std.mem.Allocator,
    colors: *ColorIndex,
    materials: MaterialTable,
    records: std.ArrayListUnmanaged(ExportRecord) = .empty,

    pub fn init(allocator: std.mem.Allocator, file: *const IfcFile) !Presentation {
        const colors = try allocator.create(ColorIndex);
        errdefer allocator.destroy(colors);
        colors.* = try ColorIndex.build(file, allocator);
        return .{
            .allocator = allocator,
            .colors = colors,
            .materials = .{ .colors = colors },
        };
    }

    pub fn deinit(self: *Presentation) void {
        self.records.deinit(self.allocator);
        self.materials.deinit(self.allocator);
        self.colors.deinit(self.allocator);
        self.allocator.destroy(self.colors);
    }

    pub fn addProduct(
        self: *Presentation,
        file: *IfcFile,
        product: EntityInstance,
        source_item_id: u64,
        geometry_entity_id: usize,
        label: []const u8,
    ) !void {
        const style_slot = try self.materials.internResolvedOptional(
            self.allocator,
            file,
            product,
            source_item_id,
        );
        try self.records.append(self.allocator, .{
            .source_product_id = product.id,
            .source_item_id = source_item_id,
            .product_type = product.type_name,
            .geometry_entity_id = geometry_entity_id,
            .label = label,
            .style_slot = style_slot,
        });
    }

    pub fn addBare(
        self: *Presentation,
        file: *IfcFile,
        source_item_id: u64,
        geometry_entity_id: usize,
    ) !void {
        const label = try self.allocator.print(
            "IFCEXTRUDEDAREASOLID_{d}",
            .{source_item_id},
        );
        const style_slot = try self.materials.internResolvedOptional(
            self.allocator,
            file,
            null,
            source_item_id,
        );
        try self.records.append(self.allocator, .{
            .source_product_id = null,
            .source_item_id = source_item_id,
            .product_type = "IFCEXTRUDEDAREASOLID",
            .geometry_entity_id = geometry_entity_id,
            .label = label,
            .style_slot = style_slot,
        });
    }

    /// Emit style chains, styled items, the optional presentation
    /// representation, and exact-type layers in deterministic first-use order.
    pub fn emit(self: *const Presentation, w: *std.Io.Writer, next_id: *usize) !void {
        const entries = self.materials.entries();
        for (entries) |entry| {
            if (!std.math.isFinite(entry.a) or entry.a < 0 or entry.a > 1)
                return error.InvalidMaterialTransparency;
        }
        const style_ids = try self.allocator.alloc(usize, entries.len);
        defer self.allocator.free(style_ids);
        for (entries, 0..) |entry, slot| {
            const colour_id = takeId(next_id);
            try w.print("#{d}=COLOUR_RGB(", .{colour_id});
            try common.writeStepString(w, entry.name);
            try w.writeByte(',');
            try writeReal(w, entry.r);
            try w.writeByte(',');
            try writeReal(w, entry.g);
            try w.writeByte(',');
            try writeReal(w, entry.b);
            try w.writeAll(");\n");

            const fill_colour_id = takeId(next_id);
            try w.print("#{d}=FILL_AREA_STYLE_COLOUR(", .{fill_colour_id});
            try common.writeStepString(w, entry.name);
            try w.print(",#{d});\n", .{colour_id});

            const fill_style_id = takeId(next_id);
            try w.print("#{d}=FILL_AREA_STYLE(", .{fill_style_id});
            try common.writeStepString(w, entry.name);
            try w.print(",(#{d}));\n", .{fill_colour_id});

            const surface_fill_id = takeId(next_id);
            try w.print("#{d}=SURFACE_STYLE_FILL_AREA(#{d});\n", .{ surface_fill_id, fill_style_id });

            // AP214/AP242: transparency is a rendering property, not a
            // surface_style_element_select member. Keep opaque chains stable.
            // https://steptools.com/docs/stp_aim/html/t_rendering_properties_select.html
            var rendering_id: ?usize = null;
            if (entry.a < 1) {
                const transparent_id = takeId(next_id);
                try w.print("#{d}=SURFACE_STYLE_TRANSPARENT(", .{transparent_id});
                try writeReal(w, 1 - entry.a);
                try w.writeAll(");\n");
                rendering_id = takeId(next_id);
                try w.print("#{d}=SURFACE_STYLE_RENDERING_WITH_PROPERTIES(.CONSTANT_SHADING.,#{d},(#{d}));\n", .{ rendering_id.?, colour_id, transparent_id });
            }

            const side_style_id = takeId(next_id);
            try w.print("#{d}=SURFACE_SIDE_STYLE(", .{side_style_id});
            try common.writeStepString(w, entry.name);
            try w.print(",(#{d}", .{surface_fill_id});
            if (rendering_id) |id| try w.print(",#{d}", .{id});
            try w.writeAll("));\n");

            const usage_id = takeId(next_id);
            try w.print("#{d}=SURFACE_STYLE_USAGE(.BOTH.,#{d});\n", .{ usage_id, side_style_id });

            const assignment_id = takeId(next_id);
            try w.print("#{d}=PRESENTATION_STYLE_ASSIGNMENT((#{d}));\n", .{ assignment_id, usage_id });
            style_ids[slot] = assignment_id;
        }

        var styled_ids: std.ArrayListUnmanaged(usize) = .empty;
        defer styled_ids.deinit(self.allocator);
        for (self.records.items) |record| {
            const slot = record.style_slot orelse continue;
            const styled_id = takeId(next_id);
            try styled_ids.append(self.allocator, styled_id);
            try w.print("#{d}=STYLED_ITEM(", .{styled_id});
            try common.writeStepString(w, record.label);
            try w.print(",(#{d}),#{d});\n", .{ style_ids[slot], record.geometry_entity_id });
        }
        if (styled_ids.items.len != 0) {
            const representation_id = takeId(next_id);
            try w.print("#{d}=MECHANICAL_DESIGN_GEOMETRIC_PRESENTATION_REPRESENTATION('',(", .{representation_id});
            try writeReferences(w, styled_ids.items);
            try w.writeAll("),#13);\n");
        }

        try writeLayers(self.allocator, self.records.items, w, next_id);
    }
};

/// Index records by type in first-use order; links preserve member order without
/// a separate allocation per type or a scan of all records for every layer.
fn writeLayers(allocator: std.mem.Allocator, records: []const ExportRecord, w: *std.Io.Writer, next_id: *usize) !void {
    if (records.len == 0) return;
    const Layer = struct { first: usize, last: usize };
    var layers: std.StringArrayHashMapUnmanaged(Layer) = .empty;
    defer layers.deinit(allocator);
    const links = try allocator.alloc(usize, records.len);
    defer allocator.free(links);
    const end = std.math.maxInt(usize);

    for (records, 0..) |record, index| {
        links[index] = end;
        const gop = try layers.getOrPut(allocator, record.product_type);
        if (gop.found_existing) {
            links[gop.value_ptr.last] = index;
            gop.value_ptr.last = index;
        } else {
            gop.value_ptr.* = .{ .first = index, .last = index };
        }
    }

    for (layers.keys(), layers.values()) |name, layer| {
        const layer_id = takeId(next_id);
        try w.print("#{d}=PRESENTATION_LAYER_ASSIGNMENT(", .{layer_id});
        try common.writeStepString(w, name);
        try w.writeAll(",$,(");
        var member_index = layer.first;
        while (member_index != end) {
            if (member_index != layer.first) try w.writeByte(',');
            try w.print("#{d}", .{records[member_index].geometry_entity_id});
            member_index = links[member_index];
        }
        try w.writeAll("));\n");
    }
}

pub fn takeId(next_id: *usize) usize {
    const id = next_id.*;
    next_id.* += 1;
    return id;
}

pub fn eligibleItemCount(groups: anytype) usize {
    var count: usize = 0;
    for (groups) |group| {
        if (group.mesh.nv != 0 and group.mesh.nt != 0) count += 1;
    }
    return count;
}

pub fn buildProductLabel(
    allocator: std.mem.Allocator,
    product: EntityInstance,
    source_item_id: u64,
    multiple_eligible_items: bool,
) ![]const u8 {
    const name = nonEmpty(common.nameOf(product));
    const guid = nonEmpty(common.guidOf(product));
    if (name == null and guid == null) {
        return if (multiple_eligible_items)
            allocator.print("{s}_{d}_{d}", .{
                product.type_name,
                product.id,
                source_item_id,
            })
        else
            allocator.print("{s}_{d}", .{ product.type_name, product.id });
    }

    if (name != null and guid != null) {
        return if (multiple_eligible_items)
            allocator.print("{s} | {s} | {s} | #{d} | item #{d}", .{
                product.type_name,
                name.?,
                guid.?,
                product.id,
                source_item_id,
            })
        else
            allocator.print("{s} | {s} | {s} | #{d}", .{
                product.type_name,
                name.?,
                guid.?,
                product.id,
            });
    }
    const identity = name orelse guid.?;
    return if (multiple_eligible_items)
        allocator.print("{s} | {s} | #{d} | item #{d}", .{
            product.type_name,
            identity,
            product.id,
            source_item_id,
        })
    else
        allocator.print("{s} | {s} | #{d}", .{
            product.type_name,
            identity,
            product.id,
        });
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn writeReferences(w: *std.Io.Writer, ids: []const usize) !void {
    for (ids, 0..) |id, index| {
        if (index != 0) try w.writeByte(',');
        try w.print("#{d}", .{id});
    }
}

fn writeReal(w: *std.Io.Writer, value: f32) !void {
    var buf: [std.fmt.float.bufferSize(.decimal, f32)]u8 = undefined;
    const text = std.fmt.float.render(&buf, value, .{ .mode = .decimal }) catch unreachable;
    try w.writeAll(text);
    if (std.mem.indexOfScalar(u8, text, '.') == null and
        std.mem.indexOfAny(u8, text, "eE") == null)
    {
        try w.writeByte('.');
    }
}

/// Structural test helper: every reference must resolve and each entity number
/// must be defined exactly once. Quoted strings and block comments are ignored.
pub fn validateReferences(allocator: std.mem.Allocator, step_text: []const u8) !void {
    var definitions = std.AutoHashMap(usize, usize).init(allocator);
    defer definitions.deinit();
    var references = std.AutoHashMap(usize, void).init(allocator);
    defer references.deinit();

    var i: usize = 0;
    var in_string = false;
    var in_comment = false;
    while (i < step_text.len) {
        if (in_comment) {
            if (i + 1 < step_text.len and step_text[i] == '*' and step_text[i + 1] == '/') {
                in_comment = false;
                i += 2;
            } else {
                i += 1;
            }
            continue;
        }
        if (!in_string and i + 1 < step_text.len and step_text[i] == '/' and step_text[i + 1] == '*') {
            in_comment = true;
            i += 2;
            continue;
        }
        if (step_text[i] == '\'') {
            if (in_string and i + 1 < step_text.len and step_text[i + 1] == '\'') {
                i += 2;
                continue;
            }
            in_string = !in_string;
            i += 1;
            continue;
        }
        if (!in_string and step_text[i] == '#') {
            var end = i + 1;
            while (end < step_text.len and std.ascii.isDigit(step_text[end])) end += 1;
            if (end > i + 1) {
                const id = try std.fmt.parseUnsigned(usize, step_text[i + 1 .. end], 10);
                if (end < step_text.len and step_text[end] == '=') {
                    const gop = try definitions.getOrPut(id);
                    if (!gop.found_existing) gop.value_ptr.* = 0;
                    gop.value_ptr.* += 1;
                } else {
                    try references.put(id, {});
                }
                i = end;
                continue;
            }
        }
        i += 1;
    }

    var definitions_it = definitions.valueIterator();
    while (definitions_it.next()) |count| {
        if (count.* != 1) return error.DuplicateDefinition;
    }
    var references_it = references.keyIterator();
    while (references_it.next()) |id| {
        if (!definitions.contains(id.*)) return error.DanglingReference;
    }
}
