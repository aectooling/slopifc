//! Per-product diffuse color resolver. Build `ColorIndex` for O(1) bulk lookup.

const std = @import("std");
const builtin = @import("builtin");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const EntityInstance = @import("../parser/entity_instance.zig").EntityInstance;
const Argument = @import("../parser/entity_instance.zig").Argument;
const ArgumentValue = @import("../parser/entity_instance.zig").ArgumentValue;

pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1.0,
    name: []const u8 = "default",
};

/// Inverted lookup for bulk export. `SLOPIFC_NO_COLOR_INDEX=1` disables indexing.
pub const ColorIndex = struct {
    by_product: std.AutoHashMapUnmanaged(u64, Color) = .empty,
    by_item: std.AutoHashMapUnmanaged(u64, Color) = .empty,
    /// When false, `colorFor`/`colorForItem` fall back to linear scans.
    use_index: bool = true,

    pub fn deinit(self: *ColorIndex, a: std.mem.Allocator) void {
        self.by_product.deinit(a);
        self.by_item.deinit(a);
    }

    pub fn build(file: *const IfcFile, a: std.mem.Allocator) !ColorIndex {
        if (!builtin.target.cpu.arch.isWasm()) {
            if (std.c.getenv("SLOPIFC_NO_COLOR_INDEX")) |s| {
                if (s[0] != 0 and s[0] != '0') return .{ .use_index = false };
            }
        }

        var self: ColorIndex = .{};
        errdefer self.deinit(a);

        var by_material: std.AutoHashMapUnmanaged(u64, Color) = .empty;
        defer by_material.deinit(a);
        try indexMaterialColors(file, a, &by_material);

        var rel_it = file.byType("IFCRELASSOCIATESMATERIAL");
        while (rel_it.next()) |rel| {
            const mat_ref = relatingMaterialRef(rel) orelse continue;
            const mat_inst = file.byId(mat_ref) orelse continue;
            const mat = collapseToMaterial(file, mat_inst) orelse continue;
            const color = by_material.get(mat.id) orelse continue;
            if (rel.args.len < 5) continue;
            const items = switch (rel.args[4].value) {
                .list => |l| l,
                else => continue,
            };
            for (items) |arg| {
                const pid = switch (arg.value) {
                    .ref_ => |r| r,
                    else => continue,
                };
                const gop = try self.by_product.getOrPut(a, pid);
                if (!gop.found_existing) gop.value_ptr.* = color;
            }
        }

        var si_it = file.byType("IFCSTYLEDITEM");
        while (si_it.next()) |si| {
            if (si.args.len < 1) continue;
            const target = switch (si.args[0].value) {
                .ref_ => |r| r,
                else => continue,
            };
            if (self.by_item.contains(target)) continue;
            if (findStyleOnStyledItem(file, si)) |c| {
                try self.by_item.put(a, target, c);
            }
        }

        return self;
    }

    pub fn colorFor(self: *const ColorIndex, file: *const IfcFile, product_id: u64) ?Color {
        if (!self.use_index) return colorForScan(file, product_id);
        return self.by_product.get(product_id);
    }

    pub fn colorForItem(self: *const ColorIndex, file: *const IfcFile, item_id: u64) ?Color {
        if (!self.use_index) return colorForItemScan(file, item_id);
        return self.by_item.get(item_id);
    }
};

pub fn colorFor(file: *const IfcFile, product_id: u64) ?Color {
    return colorForScan(file, product_id);
}

pub fn colorForItem(file: *const IfcFile, item_id: u64) ?Color {
    return colorForItemScan(file, item_id);
}

fn colorForScan(file: *const IfcFile, product_id: u64) ?Color {
    var rel_it = file.byType("IFCRELASSOCIATESMATERIAL");
    while (rel_it.next()) |rel| {
        if (!relTargetsProduct(rel, product_id)) continue;
        const mat_ref = relatingMaterialRef(rel) orelse continue;
        const mat_inst = file.byId(mat_ref) orelse continue;
        if (collapseToMaterial(file, mat_inst)) |mat| {
            if (materialColor(file, mat)) |c| return c;
        }
    }

    // No product-level material association.
    return null;
}

fn colorForItemScan(file: *const IfcFile, item_id: u64) ?Color {
    var it = file.byType("IFCSTYLEDITEM");
    while (it.next()) |si| {
        if (si.args.len < 1) continue;
        const target = switch (si.args[0].value) {
            .ref_ => |r| r,
            else => continue,
        };
        if (target != item_id) continue;
        if (findStyleOnStyledItem(file, si)) |c| return c;
    }
    return null;
}

fn indexMaterialColors(
    file: *const IfcFile,
    a: std.mem.Allocator,
    by_material: *std.AutoHashMapUnmanaged(u64, Color),
) !void {
    var rep_it = file.byType("IFCMATERIALDEFINITIONREPRESENTATION");
    while (rep_it.next()) |rep| {
        if (rep.args.len < 4) continue;
        const mat_id = switch (rep.args[3].value) {
            .ref_ => |r| r,
            else => continue,
        };
        if (by_material.contains(mat_id)) continue;
        const mat = file.byId(mat_id) orelse continue;
        const name: []const u8 = materialName(mat) orelse "material";
        const reps = switch (rep.args[2].value) {
            .list => |l| l,
            else => continue,
        };
        for (reps) |rep_arg| {
            const rep_id = switch (rep_arg.value) {
                .ref_ => |r| r,
                else => continue,
            };
            const repr = file.byId(rep_id) orelse continue;
            if (findStyleOnRepresentation(file, repr)) |c| {
                const final_name: []const u8 = if (!std.mem.eql(u8, name, "material"))
                    name
                else
                    c.name;
                try by_material.put(a, mat_id, .{
                    .r = c.r,
                    .g = c.g,
                    .b = c.b,
                    .a = c.a,
                    .name = final_name,
                });
                break;
            }
        }
    }
}

fn relTargetsProduct(rel: EntityInstance, product_id: u64) bool {
    if (rel.args.len < 6) return false;
    const related = rel.args[4].value;
    return switch (related) {
        .list => |l| listContainsRef(l, product_id),
        else => false,
    };
}

fn relatingMaterialRef(rel: EntityInstance) ?u64 {
    if (rel.args.len < 6) return null;
    return switch (rel.args[5].value) {
        .ref_ => |r| r,
        else => null,
    };
}

fn collapseToMaterial(file: *const IfcFile, sel: EntityInstance) ?EntityInstance {
    if (std.ascii.eqlIgnoreCase(sel.type_name, "IFCMATERIAL")) return sel;

    if (std.ascii.eqlIgnoreCase(sel.type_name, "IFCMATERIALLIST")) {
        if (sel.args.len < 1) return null;
        return firstMaterialFromList(file, sel.args[0].value, "IFCMATERIAL");
    }
    if (std.ascii.eqlIgnoreCase(sel.type_name, "IFCMATERIALLAYERSET")) {
        if (sel.args.len < 1) return null;
        return firstMaterialFromList(file, sel.args[0].value, "IFCMATERIALLAYER");
    }
    if (std.ascii.eqlIgnoreCase(sel.type_name, "IFCMATERIALLAYERSETUSAGE")) {
        if (sel.args.len < 1) return null;
        const r = switch (sel.args[0].value) {
            .ref_ => |x| x,
            else => return null,
        };
        const set = file.byId(r) orelse return null;
        if (!set.isType("IFCMATERIALLAYERSET")) return null;
        return collapseToMaterial(file, set);
    }
    if (std.ascii.eqlIgnoreCase(sel.type_name, "IFCMATERIALLAYER")) {
        if (sel.args.len < 1) return null;
        const r = switch (sel.args[0].value) {
            .ref_ => |x| x,
            else => return null,
        };
        return file.byId(r);
    }
    if (std.ascii.eqlIgnoreCase(sel.type_name, "IFCMATERIALCONSTITUENTSET")) {
        // IFC4 and IFC4X3: Name, Description, MaterialConstituents.
        if (sel.args.len < 3) return null;
        return firstMaterialFromList(file, sel.args[2].value, "IFCMATERIALCONSTITUENT");
    }
    if (std.ascii.eqlIgnoreCase(sel.type_name, "IFCMATERIALCONSTITUENT")) {
        // IFC4 and IFC4X3: Name, Description, Material, Fraction, Category.
        if (sel.args.len < 3) return null;
        const r = switch (sel.args[2].value) {
            .ref_ => |x| x,
            else => return null,
        };
        return file.byId(r);
    }
    if (sel.isType("IFCMATERIALPROFILESET")) {
        // Name, Description, MaterialProfiles, CompositeProfile.
        const profiles = sel.valueAt(2) orelse return null;
        return firstMaterialFromList(file, profiles, "IFCMATERIALPROFILE");
    }
    if (sel.isType("IFCMATERIALPROFILESETUSAGE") or sel.isType("IFCMATERIALPROFILESETUSAGETAPERING")) {
        const set = file.refAt(sel, 0) orelse return null;
        if (!set.isType("IFCMATERIALPROFILESET")) return null;
        // A single representative display material, as for layer sets.
        return collapseToMaterial(file, set);
    }
    if (sel.isType("IFCMATERIALPROFILE") or sel.isType("IFCMATERIALPROFILEWITHOFFSETS")) {
        // Name, Description, Material, Profile, Priority, Category[, Offsets].
        const material = file.refAt(sel, 2) orelse return null;
        return if (material.isType("IFCMATERIAL")) material else null;
    }
    return null;
}

fn firstMaterialFromList(file: *const IfcFile, value: ArgumentValue, comptime member_type: []const u8) ?EntityInstance {
    const items = switch (value) {
        .list => |l| l,
        else => return null,
    };
    for (items) |arg| {
        const r = switch (arg.value) {
            .ref_ => |x| x,
            else => continue,
        };
        const item = file.byId(r) orelse continue;
        // Only leaf members are valid; malformed sets must not recurse into themselves.
        if (!item.isType(member_type) and
            !(std.mem.eql(u8, member_type, "IFCMATERIALPROFILE") and item.isType("IFCMATERIALPROFILEWITHOFFSETS"))) continue;
        if (collapseToMaterial(file, item)) |m| return m;
    }
    return null;
}

fn materialColor(file: *const IfcFile, mat: EntityInstance) ?Color {
    const name: []const u8 = materialName(mat) orelse "material";

    var rep_it = file.byType("IFCMATERIALDEFINITIONREPRESENTATION");
    while (rep_it.next()) |rep| {
        if (rep.args.len < 4) continue;
        const represented = switch (rep.args[3].value) {
            .ref_ => |r| r,
            else => continue,
        };
        if (represented != mat.id) continue;

        const reps = switch (rep.args[2].value) {
            .list => |l| l,
            else => continue,
        };
        for (reps) |rep_arg| {
            const rep_id = switch (rep_arg.value) {
                .ref_ => |r| r,
                else => continue,
            };
            const repr = file.byId(rep_id) orelse continue;
            if (findStyleOnRepresentation(file, repr)) |c| {
                const final_name: []const u8 = if (!std.mem.eql(u8, name, "material"))
                    name
                else
                    c.name;
                return Color{ .r = c.r, .g = c.g, .b = c.b, .a = c.a, .name = final_name };
            }
        }
    }

    return null;
}

fn materialName(mat: EntityInstance) ?[]const u8 {
    if (mat.args.len < 1) return null;
    return switch (mat.args[0].value) {
        .string => |s| s,
        else => null,
    };
}

fn findStyleOnRepresentation(file: *const IfcFile, repr: EntityInstance) ?Color {
    if (repr.args.len < 4) return null;
    const items = switch (repr.args[3].value) {
        .list => |l| l,
        else => return null,
    };
    for (items) |item_arg| {
        const r = switch (item_arg.value) {
            .ref_ => |x| x,
            else => continue,
        };
        const item = file.byId(r) orelse continue;
        if (!std.ascii.eqlIgnoreCase(item.type_name, "IFCSTYLEDITEM")) continue;
        if (findStyleOnStyledItem(file, item)) |c| return c;
    }
    return null;
}

fn findStyleOnStyledItem(file: *const IfcFile, item: EntityInstance) ?Color {
    if (item.args.len < 2) return null;
    const styles = switch (item.args[1].value) {
        .list => |l| l,
        else => return null,
    };
    for (styles) |sa_arg| {
        const r = switch (sa_arg.value) {
            .ref_ => |x| x,
            else => continue,
        };
        const sa = file.byId(r) orelse continue;
        if (std.ascii.eqlIgnoreCase(sa.type_name, "IFCPRESENTATIONSTYLEASSIGNMENT")) {
            if (sa.args.len < 1) continue;
            const ss = switch (sa.args[0].value) {
                .list => |l| l,
                else => continue,
            };
            for (ss) |sref_arg| {
                const sref = switch (sref_arg.value) {
                    .ref_ => |x| x,
                    else => continue,
                };
                const ss_inst = file.byId(sref) orelse continue;
                if (findColorInStyle(file, ss_inst)) |c| return c;
            }
        } else if (std.ascii.eqlIgnoreCase(sa.type_name, "IFCSURFACESTYLE")) {
            if (findColorInStyle(file, sa)) |c| return c;
        }
    }
    return null;
}

fn findColorInStyle(file: *const IfcFile, style: EntityInstance) ?Color {
    if (style.args.len < 3) return null;
    const styles = switch (style.args[2].value) {
        .list => |l| l,
        else => return null,
    };
    var style_name: []const u8 = "material";
    if (style.args[0].value == .string) style_name = style.args[0].value.string;
    for (styles) |sarg| {
        const r = switch (sarg.value) {
            .ref_ => |x| x,
            else => continue,
        };
        const rendering = file.byId(r) orelse continue;
        if (std.ascii.eqlIgnoreCase(rendering.type_name, "IFCSURFACESTYLERENDERING")) {
            if (surfaceColorFromRendering(file, rendering)) |c| {
                return Color{
                    .r = c.r,
                    .g = c.g,
                    .b = c.b,
                    .a = c.a,
                    .name = if (style_name.len == 0) c.name else style_name,
                };
            }
        } else if (std.ascii.eqlIgnoreCase(rendering.type_name, "IFCSURFACESTYLESHADING")) {
            if (surfaceColorFromShading(file, rendering)) |c| {
                return Color{
                    .r = c.r,
                    .g = c.g,
                    .b = c.b,
                    .a = c.a,
                    .name = if (style_name.len == 0) c.name else style_name,
                };
            }
        }
    }
    return null;
}

fn surfaceColorFromRendering(file: *const IfcFile, rendering: EntityInstance) ?Color {
    // Rendering inherits SurfaceColour and Transparency from shading.
    return surfaceColorFromShading(file, rendering);
}

fn surfaceColorFromShading(file: *const IfcFile, shading: EntityInstance) ?Color {
    if (shading.args.len < 1) return null;
    const col_ref = switch (shading.args[0].value) {
        .ref_ => |r| r,
        else => return null,
    };
    var color = colorFromRef(file, col_ref) orelse return null;
    if (shading.args.len >= 2)
        color.a = 1.0 - @as(f32, @floatCast(readNormReal(shading.args[1].value, 0.0)));
    return color;
}

fn colorFromRef(file: *const IfcFile, col_ref: u64) ?Color {
    const inst = file.byId(col_ref) orelse return null;
    if (!std.ascii.eqlIgnoreCase(inst.type_name, "IFCCOLOURRGB")) return null;
    if (inst.args.len < 4) return null;
    const r = realArg(inst.args[1].value) orelse return null;
    const g = realArg(inst.args[2].value) orelse return null;
    const b = realArg(inst.args[3].value) orelse return null;
    var nm: []const u8 = "material";
    if (inst.args[0].value == .string) nm = inst.args[0].value.string;
    return Color{
        .r = clamp01(@as(f32, @floatCast(r))),
        .g = clamp01(@as(f32, @floatCast(g))),
        .b = clamp01(@as(f32, @floatCast(b))),
        .a = 1.0,
        .name = nm,
    };
}

fn listContainsRef(items: []const Argument, target: u64) bool {
    for (items) |arg| {
        if (arg.value == .ref_ and arg.value.ref_ == target) return true;
    }
    return false;
}

fn readNormReal(v: ArgumentValue, default_value: f64) f64 {
    return switch (v) {
        .real => |r| r,
        .omitted, .derived => default_value,
        .typed_wrapper => |w| blk: {
            for (w.inner) |a| {
                if (a.value == .real) break :blk a.value.real;
            }
            break :blk default_value;
        },
        else => default_value,
    };
}

fn realArg(v: ArgumentValue) ?f64 {
    return switch (v) {
        .real => |r| r,
        .typed_wrapper => |w| blk: {
            for (w.inner) |a| {
                if (a.value == .real) break :blk a.value.real;
            }
            break :blk null;
        },
        else => null,
    };
}

fn clamp01(x: f32) f32 {
    if (x < 0) return 0;
    if (x > 1) return 1;
    return x;
}

const parser = @import("../parser/parser.zig");

test "color: material associations and item styles match scans in IFC4 and IFC4X3" {
    const a = std.testing.allocator;
    const step_fixture = @import("../testing/step_fixture.zig");
    inline for (.{ "IFC4", "IFC4X3_ADD2" }) |schema| {
        const src = step_fixture.document(schema, &.{
            "#20=IFCWALL('GUID20',$,'Direct material',$,$,$,$,$,.STANDARD.);",
            "#21=IFCWALL('GUID21',$,'Shared material',$,$,$,$,$,.STANDARD.);",
            "#22=IFCWALL('GUID22',$,'Constituent',$,$,$,$,$,.STANDARD.);",
            "#23=IFCWALL('GUID23',$,'Constituent set',$,$,$,$,$,.STANDARD.);",
            "#24=IFCWALL('GUID24',$,'Layer set',$,$,$,$,$,.STANDARD.);",
            "#25=IFCWALL('GUID25',$,'Invalid constituents',$,$,$,$,$,.STANDARD.);",
            "#26=IFCWALL('GUID26',$,'Mixed constituents',$,$,$,$,$,.STANDARD.);",
            "#27=IFCWALL('GUID27',$,'Layer set usage',$,$,$,$,$,.STANDARD.);",
            "#28=IFCWALL('GUID28',$,'Cyclic layer usage',$,$,$,$,$,.STANDARD.);",
            "#29=IFCWALL('GUID29',$,'Wrong layer usage target',$,$,$,$,$,.STANDARD.);",
            "#30=IFCMATERIAL('Red paint',$,$);",
            "#31=IFCRELASSOCIATESMATERIAL('GUID31',$,$,$,(#20,#21),#30);",
            "#32=IFCRELASSOCIATESMATERIAL('GUID32',$,$,$,(#22),#60);",
            "#33=IFCRELASSOCIATESMATERIAL('GUID33',$,$,$,(#23),#61);",
            "#34=IFCRELASSOCIATESMATERIAL('GUID34',$,$,$,(#24),#63);",
            "#35=IFCRELASSOCIATESMATERIAL('GUID35',$,$,$,(#25),#64);",
            "#36=IFCRELASSOCIATESMATERIAL('GUID36',$,$,$,(#26),#65);",
            "#37=IFCRELASSOCIATESMATERIAL('GUID37',$,$,$,(#27),#66);",
            "#38=IFCRELASSOCIATESMATERIAL('GUID38',$,$,$,(#28),#67);",
            "#39=IFCRELASSOCIATESMATERIAL('GUID39',$,$,$,(#29),#68);",
            "#40=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#41),#30);",
            "#41=IFCSTYLEDREPRESENTATION($,$,$,(#42));",
            if (std.mem.eql(u8, schema, "IFC4"))
                \\#42=IFCSTYLEDITEM($,(#43),$);
                \\#43=IFCPRESENTATIONSTYLEASSIGNMENT((#44));
                \\#51=IFCSTYLEDITEM(#50,(#43),$);
            else
                \\#42=IFCSTYLEDITEM($,(#44),$);
                \\#51=IFCSTYLEDITEM(#50,(#44),$);
            ,
            "#44=IFCSURFACESTYLE('red',.BOTH.,(#45));",
            "#45=IFCSURFACESTYLERENDERING(#46,0.25,$,$,$,$,$,$,.FLAT.);",
            "#46=IFCCOLOURRGB($,1.0,0.0,0.0);",
            "#50=IFCEXTRUDEDAREASOLID($,$,$,$);",
            "#60=IFCMATERIALCONSTITUENT('Paint','Finish',#30,$,$);",
            "#61=IFCMATERIALCONSTITUENTSET('Finishes','Wall finishes',(#60));",
            "#62=IFCMATERIALLAYER(#30,0.01,$,$,$,$,$);",
            "#63=IFCMATERIALLAYERSET((#62),'Paint layer',$);",
            "#64=IFCMATERIALCONSTITUENTSET($,$,(#64,#30));",
            "#65=IFCMATERIALCONSTITUENTSET($,$,(#65,#30,#60));",
            "#66=IFCMATERIALLAYERSETUSAGE(#63,.AXIS2.,.POSITIVE.,0.,$);",
            "#67=IFCMATERIALLAYERSETUSAGE(#67,.AXIS2.,.POSITIVE.,0.,$);",
            "#68=IFCMATERIALLAYERSETUSAGE(#30,.AXIS2.,.POSITIVE.,0.,$);",
            "#70=IFCMATERIALPROFILE('Profile',$,#30,#80,$,$);",
            "#71=IFCMATERIALPROFILEWITHOFFSETS('Offset profile',$,#30,#80,$,$,(0.1,0.2));",
            "#72=IFCMATERIALPROFILESET('Profiles',$,(#70,#71),$);",
            "#73=IFCMATERIALPROFILESETUSAGE(#72,$,$);",
            "#74=IFCMATERIALPROFILESETUSAGETAPERING(#72,$,$,#72,$);",
            "#75=IFCMATERIALPROFILESET($,$,(#75,#30,#76,#77,#71),$);",
            "#76=IFCMATERIALPROFILE($,$,$,#80,$,$);",
            "#77=IFCMATERIALPROFILE($,$,#72,#80,$,$);",
            "#78=IFCMATERIALPROFILESETUSAGE(#78,$,$);",
            "#79=IFCMATERIALPROFILESETUSAGE(#30,$,$);",
            "#80=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,0.3);",
            "#81=IFCMATERIALPROFILESET($,$,(#81,#30,#76,#77),$);",
            "#90=IFCBEAM('GUID90',$,'Profile',$,$,$,$,$,.BEAM.);",
            "#91=IFCBEAM('GUID91',$,'Offset profile',$,$,$,$,$,.BEAM.);",
            "#92=IFCBEAM('GUID92',$,'Profile set',$,$,$,$,$,.BEAM.);",
            "#93=IFCBEAM('GUID93',$,'Profile usage',$,$,$,$,$,.BEAM.);",
            "#94=IFCBEAM('GUID94',$,'Tapering usage',$,$,$,$,$,.BEAM.);",
            "#95=IFCBEAM('GUID95',$,'Mixed profiles',$,$,$,$,$,.BEAM.);",
            "#96=IFCBEAM('GUID96',$,'Cyclic usage',$,$,$,$,$,.BEAM.);",
            "#97=IFCBEAM('GUID97',$,'Wrong usage target',$,$,$,$,$,.BEAM.);",
            "#98=IFCBEAM('GUID98',$,'Invalid profiles',$,$,$,$,$,.BEAM.);",
            "#100=IFCRELASSOCIATESMATERIAL('GUID100',$,$,$,(#90),#70);",
            "#101=IFCRELASSOCIATESMATERIAL('GUID101',$,$,$,(#91),#71);",
            "#102=IFCRELASSOCIATESMATERIAL('GUID102',$,$,$,(#92),#72);",
            "#103=IFCRELASSOCIATESMATERIAL('GUID103',$,$,$,(#93),#73);",
            "#104=IFCRELASSOCIATESMATERIAL('GUID104',$,$,$,(#94),#74);",
            "#105=IFCRELASSOCIATESMATERIAL('GUID105',$,$,$,(#95),#75);",
            "#106=IFCRELASSOCIATESMATERIAL('GUID106',$,$,$,(#96),#78);",
            "#107=IFCRELASSOCIATESMATERIAL('GUID107',$,$,$,(#97),#79);",
            "#108=IFCRELASSOCIATESMATERIAL('GUID108',$,$,$,(#98),#81);",
        });
        var file = try parser.parseBytes(a, src, "idx.ifc");
        defer file.deinit();

        var index = try ColorIndex.build(&file, a);
        defer index.deinit(a);
        try std.testing.expect(index.use_index);

        const expected = Color{ .r = 1.0, .g = 0.0, .b = 0.0, .a = 0.75, .name = "Red paint" };
        for ([_]u64{ 20, 21, 22, 23, 24, 26, 27, 90, 91, 92, 93, 94, 95 }) |product_id| {
            try std.testing.expectEqualDeep(expected, index.colorFor(&file, product_id).?);
            try std.testing.expectEqualDeep(expected, colorFor(&file, product_id).?);
        }
        for ([_]u64{ 25, 28, 29, 96, 97, 98 }) |product_id| {
            try std.testing.expect(index.colorFor(&file, product_id) == null);
            try std.testing.expect(colorFor(&file, product_id) == null);
        }

        const item = index.colorForItem(&file, 50).?;
        try std.testing.expectEqualDeep(item, colorForItem(&file, 50).?);
        try std.testing.expectEqualDeep(Color{ .r = 1.0, .g = 0.0, .b = 0.0, .a = 0.75, .name = "red" }, item);
    }
}
