//! Shared AP2xx geometry-export header and representation scaffold.

const std = @import("std");

pub const Config = struct {
    description: []const u8,
    file_name: []const u8,
    schema: []const u8,
    application_context: []const u8,
    protocol_name: []const u8,
    protocol_year: u16,
};

pub const tessellated: Config = .{
    .description = "slopifc tessellated geometry export",
    .file_name = "slopifc-tessellated.step",
    .schema = "AP242_MANAGED_MODEL_BASED_3D_ENGINEERING_MIM_LF { 1 0 10303 442 1 1 4 }",
    .application_context = "managed model based 3d engineering",
    .protocol_name = "ap242_managed_model_based_3d_engineering_mim_lf",
    .protocol_year = 2014,
};

pub const faceted_brep: Config = .{
    .description = "slopifc faceted B-Rep geometry export",
    .file_name = "slopifc-brep.step",
    .schema = "AUTOMOTIVE_DESIGN { 1 0 10303 214 1 1 1 1 }",
    .application_context = "automotive design",
    .protocol_name = "automotive_design",
    .protocol_year = 2003,
};

pub fn writeHeader(w: *std.Io.Writer, config: Config) !void {
    try w.writeAll("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION(('");
    try w.writeAll(config.description);
    try w.writeAll("'),'2;1');\nFILE_NAME('");
    try w.writeAll(config.file_name);
    try w.writeAll("','',('slopifc'),('slopifc'),'slopifc','slopifc','');\nFILE_SCHEMA(('");
    try w.writeAll(config.schema);
    try w.writeAll("'));\nENDSEC;\nDATA;\n");
}

pub fn writeProductScaffold(
    w: *std.Io.Writer,
    config: Config,
    length_prefix: []const u8,
) !void {
    try w.writeAll("#1=APPLICATION_CONTEXT('");
    try w.writeAll(config.application_context);
    try w.writeAll("');\n#2=APPLICATION_PROTOCOL_DEFINITION('international standard','");
    try w.writeAll(config.protocol_name);
    try w.print("',{d},#1);\n", .{config.protocol_year});
    try w.writeAll(
        \\#3=PRODUCT_CONTEXT('',#1,'mechanical');
        \\#4=PRODUCT('slopifc geometry','slopifc geometry','',(#3));
        \\#5=PRODUCT_DEFINITION_FORMATION('','',#4);
        \\#6=PRODUCT_DEFINITION_CONTEXT('part definition',#1,'design');
        \\#7=PRODUCT_DEFINITION('design','',#5,#6);
        \\#8=PRODUCT_DEFINITION_SHAPE('','',#7);
        \\
    );
    try w.print("#9=(LENGTH_UNIT() NAMED_UNIT(*) SI_UNIT({s},.METRE.));\n", .{length_prefix});
    try w.writeAll(
        \\#10=(NAMED_UNIT(*) PLANE_ANGLE_UNIT() SI_UNIT($,.RADIAN.));
        \\#11=(NAMED_UNIT(*) SI_UNIT($,.STERADIAN.) SOLID_ANGLE_UNIT());
        \\#12=UNCERTAINTY_MEASURE_WITH_UNIT(LENGTH_MEASURE(1.E-07),#9,'distance_accuracy_value','confusion accuracy');
        \\#13=(GEOMETRIC_REPRESENTATION_CONTEXT(3) GLOBAL_UNCERTAINTY_ASSIGNED_CONTEXT((#12)) GLOBAL_UNIT_ASSIGNED_CONTEXT((#9,#10,#11)) REPRESENTATION_CONTEXT('Context #1','3D Context with UNIT and UNCERTAINTY'));
        \\
    );
}
