//! IFC2X3 property sets have no SourceCRS reference. Resolve each pair on
//! its own object, then check for competing operations on the same context.
const std = @import("std");
const host = @import("cold_host.zig").root_cold_dependencies;
const geo = @import("georeferencing.zig");
const File = host.parser.IfcFile;
const Entity = host.parser.EntityInstance.EntityInstance;
const Allocator = std.mem.Allocator;
const eql = std.ascii.eqlIgnoreCase;
const reject = geo.rejected;
const Binding = struct { owner: Entity, set: Entity };
const Target = struct { set: Entity, ambiguous: bool = false };

pub fn append(a: Allocator, file: *const File, operations: *std.ArrayList(geo.Operation)) !void {
    var conversions: std.ArrayList(Binding) = .empty;
    var targets: std.AutoHashMapUnmanaged(u64, Target) = .empty;
    var relations = file.byType("IFCRELDEFINESBYPROPERTIES");
    while (relations.next()) |rel| {
        const set = file.refAt(rel, 5) orelse continue;
        if (!set.isType("IFCPROPERTYSET")) continue;
        const name = set.stringAt(2) orelse continue;
        const conversion = eql(name, "ePSet_MapConversion");
        if (!conversion and !eql(name, "ePSet_ProjectedCRS")) continue;
        for (rel.listAt(4) orelse continue) |ref| {
            const owner = file.byId(ref.value.asRef() orelse continue) orelse continue;
            if (!owner.isType("IFCPROJECT") and !owner.isType("IFCSITE")) continue;
            if (conversion) {
                try conversions.append(a, .{ .owner = owner, .set = set });
            } else {
                const entry = try targets.getOrPut(a, owner.id);
                if (!entry.found_existing) entry.value_ptr.* = .{ .set = set } else if (entry.value_ptr.set.id != set.id) {
                    entry.value_ptr.ambiguous = true;
                }
            }
        }
    }
    for (conversions.items) |binding| {
        try operations.append(a, try inspect(a, file, binding, targets.get(binding.owner.id)));
    }
}

fn inspect(a: Allocator, file: *const File, binding: Binding, target: ?Target) !geo.Operation {
    var op: geo.Operation = .{
        .id = try geo.idString(a, binding.set.id),
        .operation_type = "ePSet_MapConversion",
        .raw_arguments = try a.dupe(u8, binding.set.source),
        .source_context_id = null,
        .target_crs_id = null,
    };
    var projects = file.byType("IFCPROJECT");
    const project = if (binding.owner.isType("IFCPROJECT")) binding.owner else blk: {
        const single = projects.next() orelse return reject(op, .invalid, "missing_project_for_site");
        if (projects.next() != null) return reject(op, .ambiguous, "multiple_projects_for_site");
        break :blk single;
    };
    op.project_id = try geo.idString(a, project.id);
    var model: ?Entity = null;
    for (project.listAt(7) orelse return reject(op, .invalid, "invalid_source_context")) |entry| {
        const ctx = file.byId(entry.value.asRef() orelse continue) orelse continue;
        if (!ctx.isType("IFCGEOMETRICREPRESENTATIONCONTEXT") or !eql(ctx.stringAt(1) orelse continue, "Model")) continue;
        if (model != null and model.?.id != ctx.id) return reject(op, .ambiguous, "multiple_model_contexts");
        model = ctx;
    }
    const ctx = model orelse return reject(op, .invalid, "invalid_source_context");
    op.source_context_id = try geo.idString(a, ctx.id);
    op.true_north = geo.trueNorth(file, ctx);
    while (projects.next()) |other| {
        if (other.id == project.id) continue;
        for (other.listAt(7) orelse continue) |ref| {
            if (ref.value.asRef() == ctx.id) return reject(op, .ambiguous, "multiple_projects_for_context");
        }
    }
    const source = host.units.resolveProjectLengthStrict(file, project) orelse return reject(op, .invalid, "invalid_project_length_unit");
    op.project_metres_per_unit = source.scale_to_metres;
    const crs = target orelse return reject(op, .invalid, "missing_target_crs");
    if (crs.ambiguous) return reject(op, .ambiguous, "multiple_target_crs");
    op.target_crs_id = try geo.idString(a, crs.set.id);
    const crs_names = [_][]const u8{ "Name", "Description", "GeodeticDatum", "VerticalDatum", "MapProjection", "MapZone", "MapUnit" };
    const labels = properties(file, crs.set, &crs_names) catch |err| return propertyError(op, err);
    var strings: [crs_names.len]?[]const u8 = @splat(null);
    for (labels, &strings) |maybe, *out| {
        const prop = maybe orelse continue;
        const text = label(prop) orelse return reject(op, .invalid, "invalid_target_crs");
        out.* = try a.dupe(u8, text);
    }
    if (strings[0] == null or strings[0].?.len == 0) return reject(op, .invalid, "invalid_target_crs");
    op.crs = .{ .name = strings[0], .description = strings[1], .geodetic_datum = strings[2], .vertical_datum = strings[3], .map_projection = strings[4], .map_zone = strings[5] };
    const target_scale = if (strings[6]) |name| mapUnit(name) orelse return reject(op, .unsupported, "unsupported_map_unit") else source.scale_to_metres;
    op.target_metres_per_unit = target_scale;
    const props = properties(file, binding.set, &.{ "Eastings", "Northings", "OrthogonalHeight", "XAxisAbscissa", "XAxisOrdinate", "Scale" }) catch |err| return propertyError(op, err);
    const p = &op.parameters;
    for (props[0..3], [_]*?f64{ &p.eastings, &p.northings, &p.orthogonal_height }) |maybe, out| {
        const prop = maybe orelse return reject(op, .invalid, "invalid_parameters");
        const value = geo.typedNumber(prop, 2, "IFCLENGTHMEASURE") orelse return reject(op, .invalid, "invalid_parameters");
        const unit = prop.valueAt(3) orelse return reject(op, .invalid, "invalid_property_unit");
        const length = if (unit == .omitted) source else host.units.resolveNamedLengthStrict(file, unit.asRef() orelse return reject(op, .invalid, "invalid_property_unit")) orelse return reject(op, .invalid, "invalid_property_unit");
        const converted = value * (length.scale_to_metres / target_scale);
        if (!std.math.isFinite(converted)) return reject(op, .invalid, "invalid_parameters");
        out.* = converted;
    }
    for (props[3..], [_]*?f64{ &p.x_axis_abscissa, &p.x_axis_ordinate, &p.scale }) |maybe, out| {
        const prop = maybe orelse continue;
        if (!unitless(prop)) return reject(op, .invalid, "invalid_property_unit");
        out.* = geo.typedNumber(prop, 2, "IFCREAL") orelse return reject(op, .invalid, "invalid_parameters");
    }
    const dimension = (ctx.valueAt(2) orelse return reject(op, .invalid, "invalid_context_dimension")).asReal() orelse 0;
    if (dimension != 2 and dimension != 3) return reject(op, .invalid, "invalid_context_dimension");
    const wcs = geo.worldPlacement(file, ctx, dimension) orelse return reject(op, .invalid, "invalid_world_coordinate_system");
    return geo.mapConversion(op, wcs, false);
}

const PropertyError = error{ Duplicate, Invalid };
fn propertyError(op: geo.Operation, err: PropertyError) geo.Operation {
    return switch (err) {
        error.Duplicate => reject(op, .ambiguous, "duplicate_property"),
        error.Invalid => reject(op, .invalid, "invalid_property"),
    };
}

fn properties(file: *const File, set: Entity, comptime names: []const []const u8) PropertyError![names.len]?Entity {
    var result: [names.len]?Entity = @splat(null);
    for (set.listAt(4) orelse return error.Invalid) |entry| {
        const prop = file.byId(entry.value.asRef() orelse return error.Invalid) orelse return error.Invalid;
        const name = prop.stringAt(0) orelse return error.Invalid;
        for (names, &result) |key, *slot| {
            if (!eql(key, name)) continue;
            if (slot.* != null) return error.Duplicate;
            if (!prop.isType("IFCPROPERTYSINGLEVALUE")) return error.Invalid;
            slot.* = prop;
        }
    }
    return result;
}

fn label(prop: Entity) ?[]const u8 {
    if (!unitless(prop)) return null;
    const v = prop.valueAt(2) orelse return null;
    if (v != .typed_wrapper) return null;
    const w = v.typed_wrapper;
    if (w.inner.len != 1 or (!eql(w.name, "IFCLABEL") and !eql(w.name, "IFCTEXT") and !eql(w.name, "IFCIDENTIFIER"))) return null;
    return w.inner[0].value.asString();
}

fn mapUnit(name: []const u8) ?f64 {
    if (eql(name, "METRE") or eql(name, "METER") or eql(name, "m")) return 1;
    if (eql(name, "MILLIMETRE") or eql(name, "MILLIMETER") or eql(name, "mm")) return 0.001;
    if (eql(name, "FOOT") or eql(name, "FEET") or eql(name, "ft")) return 0.3048;
    return null;
}

fn unitless(prop: Entity) bool {
    const unit = prop.valueAt(3) orelse return false;
    return unit == .omitted;
}
