//! Smoke test of the CLI executable's commands and exit statuses, run by
//! `zig build cli-process-test`.
const std = @import("std");
const Io = std.Io;

// A narrow profile gap collapses when represented as f32, so conversion must
// fail rather than silently emit incomplete geometry.
const incomplete_geometry =
    \\ISO-10303-21;
    \\HEADER;
    \\FILE_DESCRIPTION((''),'2;1');
    \\FILE_NAME('t','2026',('a'),('a'),'a','a','');
    \\FILE_SCHEMA(('IFC4'));
    \\ENDSEC;
    \\DATA;
    \\#1=IFCCARTESIANPOINT((0.,0.,0.));
    \\#2=IFCAXIS2PLACEMENT3D(#1,$,$);
    \\#3=IFCDIRECTION((0.,0.,1.));
    \\#100=IFCCARTESIANPOINT((0.,100000));
    \\#101=IFCCARTESIANPOINT((100001008.,100000));
    \\#102=IFCCARTESIANPOINT((100001008.,100016));
    \\#103=IFCCARTESIANPOINT((0.,100016));
    \\#104=IFCCARTESIANPOINT((0.,100004));
    \\#105=IFCCARTESIANPOINT((8.,100004));
    \\#106=IFCCARTESIANPOINT((100000000.,100000.001));
    \\#107=IFCCARTESIANPOINT((8.,100001.5));
    \\#108=IFCCARTESIANPOINT((0.,100001.5));
    \\#110=IFCPOLYLINE((#100,#101,#102,#103,#104,#105,#106,#107,#108,#100));
    \\#111=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#110);
    \\#112=IFCEXTRUDEDAREASOLID(#111,$,#3,16.);
    \\#113=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#112));
    \\#114=IFCREPRESENTATIONMAP(#2,#113);
    \\#115=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
    \\#116=IFCMAPPEDITEM(#114,#115);
    \\#117=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#116));
    \\#118=IFCPRODUCTDEFINITIONSHAPE($,$,(#117));
    \\#119=IFCCOLUMN('column',$,$,$,$,$,#118,$);
    \\ENDSEC;
    \\END-ISO-10303-21;
;

// The same wall twice, the second with a placement that is not supported.
const missing_product =
    \\ISO-10303-21;
    \\HEADER;FILE_DESCRIPTION((''),'2;1');
    \\FILE_NAME('t','2026',('a'),('a'),'a','a','');FILE_SCHEMA(('IFC4'));
    \\ENDSEC;DATA;
    \\#1=IFCDIRECTION((0.,0.,1.));
    \\#2=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,3.);
    \\#3=IFCEXTRUDEDAREASOLID(#2,$,#1,4.);
    \\#4=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#3));
    \\#5=IFCPRODUCTDEFINITIONSHAPE($,$,(#4));
    \\#6=IFCLINEARPLACEMENT($,$,$);
    \\#10=IFCWALL('a',$,$,$,$,$,#5,$,$);
    \\#11=IFCWALL('b',$,$,$,$,#6,#5,$,$);
    \\ENDSEC;END-ISO-10303-21;
;

const duplicate_id =
    \\ISO-10303-21;
    \\HEADER;FILE_DESCRIPTION((''),'2;1');
    \\FILE_NAME('t','2026',('a'),('a'),'a','a','');FILE_SCHEMA(('IFC4'));
    \\ENDSEC;DATA;
    \\#1=IFCWALL($,$,$,$,$,$,$,$,$);
    \\#1=IFCWALL($,$,$,$,$,$,$,$,$);
    \\ENDSEC;END-ISO-10303-21;
;

// A wall with an occurrence set, plus specs for the edit commands.
const edit_model =
    \\ISO-10303-21;
    \\HEADER;FILE_DESCRIPTION((''),'2;1');
    \\FILE_NAME('t','2026',('a'),('a'),'a','a','');FILE_SCHEMA(('IFC4'));
    \\ENDSEC;DATA;
    \\#10=IFCWALL('0000000000000000000010',$,'Wall',$,$,$,$,$,$);
    \\#20=IFCPROPERTYSINGLEVALUE('P',$,IFCLABEL('old'),$);
    \\#30=IFCPROPERTYSET('0000000000000000000030',$,'Set',$,(#20));
    \\#40=IFCRELDEFINESBYPROPERTIES('0000000000000000000040',$,$,$,(#10),#30);
    \\ENDSEC;END-ISO-10303-21;
;
const edit_json =
    \\{"version":1,"operations":[
    \\{"op":"set_attribute","target":"10","name":"Name","value":{"kind":"string","value":"Edited"}},
    \\{"op":"set_property","target":10,"set":"Set","property":"P","value":{"kind":"string","value":"new"}}]}
;
const edit_csv = "op,expressID,attribute,pset,property,value_kind,value,value_type,scope\n" ++
    "set_attribute,10,Description,,,string,\"from, csv\",,\n";
const refused_json =
    \\{"version":1,"operations":[{"op":"delete","ids":["20"]}]}
;
const session_json =
    \\{"version":1,"operations":[{"op":"set_attribute","target":10,"name":"Name","value":{"kind":"string","value":"S"}},
    \\{"op":"undo"},{"op":"get_revision"},{"op":"save","path":"session.ifc"}]}
;
const create_json =
    \\{"version":1,"operations":[
    \\{"op":"bootstrap","projectName":"P","spatial":{"site":"Site","building":"Building","storey":"Ground"}},
    \\{"op":"add_storeys","building":"$building","storeys":[{"name":"Upper","elevation":3.5,"as":"upper"}]},
    \\{"op":"add_swept_solids","profileKinds":[3],"profileParameters":[0,0,0,0],"placements":{"positions":[0,0,0]},
    \\ "kinds":[0],"directions":[0,0,1],"depthsOrAngles":[2.8],"ringPoints":[0,0,4,0,4,3,0,3],"ringOffsets":[0,4],"profileRingOffsets":[0,1]},
    \\{"op":"add_products","bodyContext":"$bodyContext","kinds":[8,0],"placements":{"positions":[0,0,0,0,0,0]},
    \\ "containers":["$upper","$upper"],"items":[35,35],"itemOffsets":[0,1,2],"names":["Room","Wall"]},
    \\{"op":"set_attribute","target":46,"name":"LongName","value":{"kind":"string","value":"Meeting room"}}]}
;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 6) return error.InvalidTestArguments;
    const exe = args[1];
    const fixture_path = args[2];
    const merge_target = args[3];
    const merge_donor = args[4];
    const wd = args[5];

    // The output directory can survive a restored Zig cache; start empty so
    // the destination-exists case is not hit early.
    try Io.Dir.cwd().deleteTree(io, wd);
    try Io.Dir.cwd().createDirPath(io, wd);
    const dir = try Io.Dir.cwd().openDir(io, wd, .{});
    defer dir.close(io);
    const fixture = try Io.Dir.cwd().readFileAlloc(io, fixture_path, allocator, .unlimited);
    defer allocator.free(fixture);
    try dir.writeFile(io, .{ .sub_path = "fixture.ifc", .data = fixture });
    try dir.writeFile(io, .{ .sub_path = "incomplete.ifc", .data = incomplete_geometry });
    try dir.writeFile(io, .{ .sub_path = "missing-product.ifc", .data = missing_product });
    try dir.writeFile(io, .{ .sub_path = "duplicate.ifc", .data = duplicate_id });
    try dir.writeFile(io, .{ .sub_path = "edit.ifc", .data = edit_model });
    try dir.writeFile(io, .{ .sub_path = "edit.json", .data = edit_json });
    try dir.writeFile(io, .{ .sub_path = "edit.csv", .data = edit_csv });
    try dir.writeFile(io, .{ .sub_path = "refused.json", .data = refused_json });
    try dir.writeFile(io, .{ .sub_path = "session.json", .data = session_json });
    try dir.writeFile(io, .{ .sub_path = "create.json", .data = create_json });

    // Exit statuses: 0 ok, 1 usage, 2 parse, 3 geometry, 4 I/O, 6 schema-invalid,
    // 8 refused, 9 exists.
    if (!std.mem.eql(u8, std.fs.path.stem(exe), "slopifc")) return error.UnexpectedCliName;
    try check(allocator, io, exe, wd, &.{}, 0, "slopifc <command> [options]", null);
    try check(allocator, io, exe, wd, &.{"version"}, 0, "slopifc", null);
    try check(allocator, io, exe, wd, &.{ "parse", "fixture.ifc", "--typo" }, 1, null, "unexpected argument '--typo'");
    try check(allocator, io, exe, wd, &.{ "parse", "missing.ifc" }, 4, null, null);
    try check(allocator, io, exe, wd, &.{ "parse", "duplicate.ifc" }, 2, null, "parse error: DuplicateId");
    try check(allocator, io, exe, wd, &.{ "repair-faces", "fixture.ifc", "-o", "fixture.ifc" }, 1, null, "InvalidOptions");
    try check(allocator, io, exe, wd, &.{ "repair-faces", "edit.ifc", "-o", "copy.ifc" }, 0, "Split 0", null);
    try check(allocator, io, exe, wd, &.{ "repair-faces", "fixture.ifc", "-o", "copy.ifc" }, 9, null, "NotInstalled");
    try expectContains(io, allocator, dir, "copy.ifc", edit_model);
    try check(allocator, io, exe, wd, &.{ "repair-geometry", "edit.ifc", "-o", "edit.ifc" }, 1, null, "InvalidOptions");
    try check(allocator, io, exe, wd, &.{ "repair-geometry", "edit.ifc", "-o", "fixed.ifc" }, 0, "Split 0", null);
    try check(allocator, io, exe, wd, &.{ "repair-geometry", "fixture.ifc", "-o", "fixed.ifc" }, 9, null, "NotInstalled");
    try expectContains(io, allocator, dir, "fixed.ifc", edit_model);
    for ([_][]const u8{ "parse", "step-roundtrip", "schema-entities", "corpus-compare" }) |command|
        try check(allocator, io, exe, wd, &.{ command, "fixture.ifc" }, 0, null, null);
    try check(allocator, io, exe, wd, &.{ "schema-check", "--profile", "ifc-instance-v1", "fixture.ifc" }, 6, null, "schema-check: invalid");

    try check(allocator, io, exe, wd, &.{ "convert", "fixture.ifc", "--output", "out.json" }, 0, "wrote: out.json", null);
    try expectContains(io, allocator, dir, "out.json", "\"entities\"");
    try check(allocator, io, exe, wd, &.{ "convert", "fixture.ifc", "--output", "out.obj" }, 0, "wrote: out.obj", null);
    try expectContains(io, allocator, dir, "out.obj", "mtllib out.mtl");
    try check(allocator, io, exe, wd, &.{ "convert", "fixture.ifc", "-o", "cad.dxf", "--dxf-layers", "product", "--dxf-geometry", "faces", "--dxf-colors", "none", "--dxf-units", "m" }, 0, null, null);
    try expectOccurrences(io, allocator, dir, "cad.dxf", "0\n3DFACE\n8\nP100\n", 12);
    try expectOccurrences(io, allocator, dir, "cad.dxf", "0\n3DFACE\n8\nP4294967396\n", 12);
    try expectContains(io, allocator, dir, "cad.dxf", "\n10\n1000.2\n");
    try expectOccurrences(io, allocator, dir, "cad.dxf", "\n62\n112\n", 0);
    try check(allocator, io, exe, wd, &.{ "convert", "fixture.ifc", "-o", "cad.dxf", "--dxf-units", "feet" }, 1, null, "invalid DXF option");
    try expectOccurrences(io, allocator, dir, "cad.dxf", "0\n3DFACE\n", 24);
    try check(allocator, io, exe, wd, &.{ "convert", "fixture.ifc", "-o", "out.obj", "--dxf-layers", "class" }, 1, null, "matching output");
    try check(allocator, io, exe, wd, &.{ "convert", "fixture.ifc", "-o", "cad.step", "--step-mode", "tessellated" }, 0, "tessellated AP242", null);
    try expectContains(io, allocator, dir, "cad.step", "TRIANGULATED_SURFACE_SET");
    try check(allocator, io, exe, wd, &.{ "convert", "fixture.ifc", "-o", "cad.stp", "--step-mode", "brep" }, 0, "faceted B-Rep", null);
    try expectContains(io, allocator, dir, "cad.stp", "FACETED_BREP");
    // One failed item does not cost the rest of the model.
    try check(allocator, io, exe, wd, &.{ "convert", "incomplete.ifc", "--output", "incomplete.obj" }, 3, "wrote: incomplete.obj", "IncompleteGeometry");
    try expectContains(io, allocator, dir, "incomplete.obj", "mtllib incomplete.mtl");
    for ([_][]const u8{ "missing-product.obj", "missing-product.glb" }) |output| {
        const warning = "warning: 1 of 2 products with a body are missing from the output";
        try check(allocator, io, exe, wd, &.{ "convert", "missing-product.ifc", "--output", output }, 0, "wrote: ", warning);
        try check(allocator, io, exe, wd, &.{ "convert", "missing-product.ifc", "--output", output, "--geometry-report", "report.json" }, 0, "wrote: ", warning);
    }

    // A conversion that fails leaves the previous output as it was.
    try dir.writeFile(io, .{ .sub_path = "good.glb", .data = "old glb" });
    try dir.writeFile(io, .{ .sub_path = "empty.ifc", .data = "ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n#1=IFCPERSON($,'Name',$,$,$,$,$,$);\nENDSEC;\nEND-ISO-10303-21;\n" });
    try check(allocator, io, exe, wd, &.{ "convert", "empty.ifc", "--output", "good.glb" }, 3, null, "glb export failed");
    try expectBytes(io, allocator, dir, "good.glb", "old glb");
    try check(allocator, io, exe, wd, &.{ "convert", "fixture.ifc", "-o", "good.glb", "--geometry-mode", "strict", "--mesh-preview", "--geometry-report", "report.json" }, 1, null, "--mesh-preview requires");
    try expectBytes(io, allocator, dir, "good.glb", "old glb");
    try check(allocator, io, exe, wd, &.{ "convert", "fixture.ifc", "-o", "out.obj", "--mesh-preview" }, 1, null, "--mesh-preview requires");
    try check(allocator, io, exe, wd, &.{ "convert", "fixture.ifc", "-o", "plain.glb" }, 0, null, null);
    try check(allocator, io, exe, wd, &.{ "convert", "fixture.ifc", "-o", "small.glb", "--mesh-preview" }, 0, null, null);
    const plain = try dir.readFileAlloc(io, "plain.glb", allocator, .unlimited);
    defer allocator.free(plain);
    try expectBytes(io, allocator, dir, "small.glb", plain);

    try writeDenseGrid(io, allocator, dir, false);
    try check(allocator, io, exe, wd, &.{ "convert", "grid.ifc", "-o", "full.glb" }, 0, null, null);
    try expectOccurrences(io, allocator, dir, "full.glb", "slopifcMeshPreview", 0);
    try check(allocator, io, exe, wd, &.{ "convert", "grid.ifc", "-o", "preview.glb", "--mesh-preview" }, 0, "Display preview simplified", null);
    try expectContains(io, allocator, dir, "preview.glb", "\"slopifcMeshPreview\":true,\"originalTriangles\":8192");
    const full = try dir.statFile(io, "full.glb", .{});
    const preview = try dir.statFile(io, "preview.glb", .{});
    try std.testing.expect(preview.size < full.size);

    // Sixteen independently authored items cross the 65,536 occurrence
    // threshold together. Different topology on the very same points must
    // remain a separate, full-detail item.
    try writeDenseGrid(io, allocator, dir, true);
    try check(allocator, io, exe, wd, &.{ "convert", "grid.ifc", "-o", "shared.glb", "--mesh-preview" }, 0, "Display preview simplified", null);
    try expectOccurrences(io, allocator, dir, "shared.glb", "\"slopifcMeshPreview\":true,\"originalTriangles\":4096", 16);
    try expectOccurrences(io, allocator, dir, "shared.glb", "\"ifcRepresentationItemId\"", 17);
    try expectContains(io, allocator, dir, "shared.glb", "\"ifcRepresentationItemId\":\"116\"");
    // Output appends to a file the shell opened for that, not over its start.
    try dir.writeFile(io, .{ .sub_path = "log.txt", .data = "earlier line, longer than the version text that follows it\n" });
    const append = try allocator.print("@\"{s}\" version >> log.txt\r\n", .{exe});
    defer allocator.free(append);
    try dir.writeFile(io, .{ .sub_path = "append.bat", .data = append });
    const shell: []const []const u8 = if (@import("builtin").os.tag == .windows)
        &.{ "cmd.exe", "/c", ".\\append.bat" }
    else
        &.{ "sh", "-c", "\"$0\" version >> log.txt", exe };
    const appended = try std.process.run(allocator, io, .{ .argv = shell, .cwd = .{ .path = wd } });
    try std.testing.expect(appended.term == .exited and appended.term.exited == 0);
    allocator.free(appended.stdout);
    allocator.free(appended.stderr);
    try expectContains(io, allocator, dir, "log.txt", "that follows it\nslopifc");

    const strict = &[_][]const u8{ "--geometry-mode", "strict", "--geometry-report", "report.json" };
    try dir.writeFile(io, .{ .sub_path = "keep.obj", .data = "old obj" });
    try dir.writeFile(io, .{ .sub_path = "keep.mtl", .data = "old mtl" });
    try check(allocator, io, exe, wd, &([_][]const u8{ "convert", "incomplete.ifc", "--output", "keep.obj" } ++ strict.*), 3, null, "IncompleteGeometry");
    try expectBytes(io, allocator, dir, "keep.obj", "old obj");
    try expectBytes(io, allocator, dir, "keep.mtl", "old mtl");
    try expectContains(io, allocator, dir, "report.json", "\"failure\":\"invalid_geometry\"");
    try dir.createDir(io, "exports", .default_dir);
    const exports = try dir.openDir(io, "exports", .{ .iterate = true });
    defer exports.close(io);
    try check(allocator, io, exe, wd, &([_][]const u8{ "convert", "incomplete.ifc", "--output", "exports/model.obj" } ++ strict.*), 3, null, "IncompleteGeometry");
    var refused = exports.iterate();
    try std.testing.expect(try refused.next(io) == null);
    try check(allocator, io, exe, wd, &([_][]const u8{ "convert", "fixture.ifc", "--output", "exports/model.obj" } ++ strict.*), 0, null, null);
    try expectContains(io, allocator, exports, "model.obj", "mtllib model.mtl");
    try expectContains(io, allocator, exports, "model.mtl", "newmtl");
    var published = exports.iterate();
    var files: usize = 0;
    while (try published.next(io) != null) files += 1;
    try std.testing.expectEqual(2, files);
    try check(allocator, io, exe, wd, &([_][]const u8{ "convert", "fixture.ifc", "--output", "keep.obj" } ++ strict.*), 0, "wrote: keep.obj", null);
    try expectContains(io, allocator, dir, "keep.obj", "mtllib keep.mtl");
    try expectContains(io, allocator, dir, "keep.mtl", "newmtl");
    try dir.createDir(io, "blocked.mtl", .default_dir);
    try dir.writeFile(io, .{ .sub_path = "blocked.obj", .data = "old obj" });
    try check(allocator, io, exe, wd, &([_][]const u8{ "convert", "fixture.ifc", "--output", "blocked.obj" } ++ strict.*), 4, null, "sidecar");
    try expectBytes(io, allocator, dir, "blocked.obj", "old obj");

    try check(allocator, io, exe, wd, &.{ "merge", merge_target, merge_donor, "--output", "merged.ifc" }, 0, "\"digest_algorithm\":\"blake2s-256\"", null);
    try check(allocator, io, exe, wd, &.{ "parse", "merged.ifc" }, 0, "IFC4", null);
    try check(allocator, io, exe, wd, &.{ "merge", merge_target, merge_target, "--dry-run" }, 8, null, "\"kind\":\"duplicate_global_id\"");
    try check(allocator, io, exe, wd, &.{ "extract", merge_target, "--product", "9007199254740993", "--output", "extracted.ifc" }, 0, "\"digest_algorithm\":\"blake2s-256\"", null);
    try check(allocator, io, exe, wd, &.{ "strip", merge_donor, "--properties", "--output", "stripped.ifc" }, 0, "\"digest_algorithm\":\"blake2s-256\"", null);

    try check(allocator, io, exe, wd, &.{ "edit", "edit.ifc", "--spec", "edit.json", "--output", "edit.json" }, 1, null, "overwrite the --spec");
    try check(allocator, io, exe, wd, &.{ "create", "--schema", "IFC4", "--spec", "create.json", "--output", "./create.json" }, 1, null, "overwrite the --spec");
    try expectBytes(io, allocator, dir, "edit.json", edit_json);
    try expectBytes(io, allocator, dir, "create.json", create_json);
    try check(allocator, io, exe, wd, &.{ "edit", "edit.ifc", "--spec", "edit.json", "--output", "edited.ifc" }, 0, "\"publication\":{\"identityStrength\"", null);
    try expectContains(io, allocator, dir, "edited.ifc", "IFCLABEL('new')");
    try check(allocator, io, exe, wd, &.{ "edit", "edited.ifc", "--spec", "edit.csv", "--dry-run" }, 0, "\"dryRun\":true", null);
    try check(allocator, io, exe, wd, &.{ "edit", "edit.ifc", "--spec", "refused.json", "--output", "never.ifc" }, 8, null, "entity_referenced");
    try check(allocator, io, exe, wd, &.{ "edit", "edit.ifc", "--spec", "edit.csv", "--output", "edited.ifc", "--no-replace" }, 9, null, "destination_exists");
    try check(allocator, io, exe, wd, &.{ "session", "edit.ifc", "--spec", "session.json" }, 0, "\"resolvedPath\"", null);
    try check(allocator, io, exe, wd, &.{ "compare", "edit.ifc", "--after-spec", "edit.json", "--value", "to", "10", "2" }, 0, "'Edited'", null);
    try check(allocator, io, exe, wd, &.{ "create", "--schema", "IFC4", "--spec", "create.json", "--output", "created.ifc" }, 0, "\"bootstrap\"", null);
    try check(allocator, io, exe, wd, &.{ "parse", "created.ifc" }, 0, "IFC4", null);
    try expectOccurrences(io, allocator, dir, "created.ifc", "=IFCBUILDINGSTOREY(", 2);
    try expectContains(io, allocator, dir, "created.ifc", "#46=IFCSPACE(");
    try expectContains(io, allocator, dir, "created.ifc", "'Meeting room',.ELEMENT.");
    try expectContains(io, allocator, dir, "created.ifc", "#24,(#46));");
    try expectContains(io, allocator, dir, "created.ifc", "(#47),#24);");
}

// A long, densely sampled strip. Its short edges fall inside the preview
// distance bound, and exactly 8192 faces exercise the eligibility threshold.
fn writeDenseGrid(io: Io, allocator: std.mem.Allocator, dir: Io.Dir, repeated: bool) !void {
    var bytes: Io.Writer.Allocating = .init(allocator);
    defer bytes.deinit();
    const w = &bytes.writer;
    try w.writeAll(
        \\ISO-10303-21;
        \\HEADER;FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('t','2026',('a'),('a'),'a','a','');FILE_SCHEMA(('IFC4'));
        \\ENDSEC;DATA;
        \\#1=IFCCARTESIANPOINTLIST3D((
    );
    const rows: usize = if (repeated) 8 else 16;
    for (0..rows + 1) |y| {
        for (0..257) |x| {
            if (x + y != 0) try w.writeByte(',');
            try w.print("({d}.E-3,{d}.E-3,0.)", .{ x, y });
        }
    }
    try w.writeAll("));\n");
    const copies: usize = if (repeated) 17 else 1;
    for (0..copies) |copy| {
        try w.print("#{d}=IFCTRIANGULATEDFACESET(#1,$,.F.,(", .{100 + copy});
        for (0..rows) |y| {
            for (0..256) |x| {
                const i = 1 + y * 257 + x;
                if (i != 1) try w.writeByte(',');
                if (copy == 16) {
                    try w.print("({d},{d},{d}),({d},{d},{d})", .{ i, i + 1, i + 258, i, i + 258, i + 257 });
                } else {
                    try w.print("({d},{d},{d}),({d},{d},{d})", .{ i, i + 1, i + 257, i + 257, i + 1, i + 258 });
                }
            }
        }
        try w.writeAll("),$);\n");
    }
    try w.writeAll("#3=IFCSHAPEREPRESENTATION($,'Body','Tessellation',(");
    for (0..copies) |i| {
        if (i != 0) try w.writeByte(',');
        try w.print("#{d}", .{100 + i});
    }
    try w.writeAll(
        \\));
        \\#4=IFCPRODUCTDEFINITIONSHAPE($,$,(#3));
        \\#5=IFCBUILDINGELEMENTPROXY('grid',$,$,$,$,$,#4,$,$);
        \\ENDSEC;END-ISO-10303-21;
    );
    try dir.writeFile(io, .{ .sub_path = "grid.ifc", .data = bytes.written() });
}

fn expectBytes(io: Io, allocator: std.mem.Allocator, dir: Io.Dir, name: []const u8, expected: []const u8) !void {
    const bytes = try dir.readFileAlloc(io, name, allocator, .unlimited);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings(expected, bytes);
}

fn expectOccurrences(io: Io, allocator: std.mem.Allocator, dir: Io.Dir, name: []const u8, needle: []const u8, expected: usize) !void {
    const bytes = try dir.readFileAlloc(io, name, allocator, .unlimited);
    defer allocator.free(bytes);
    try std.testing.expectEqual(expected, std.mem.count(u8, bytes, needle));
}

fn expectContains(io: Io, allocator: std.mem.Allocator, dir: Io.Dir, name: []const u8, needle: []const u8) !void {
    const bytes = try dir.readFileAlloc(io, name, allocator, .unlimited);
    defer allocator.free(bytes);
    if (std.mem.indexOf(u8, bytes, needle) == null) {
        std.debug.print("{s} does not contain {s}\n", .{ name, needle });
        return error.CommandBoundaryTestFailed;
    }
}

fn check(
    allocator: std.mem.Allocator,
    io: Io,
    exe: []const u8,
    working_directory: []const u8,
    arguments: []const []const u8,
    expected_status: u8,
    stdout_contains: ?[]const u8,
    stderr_contains: ?[]const u8,
) !void {
    const argv = try allocator.alloc([]const u8, arguments.len + 1);
    defer allocator.free(argv);
    argv[0] = exe;
    @memcpy(argv[1..], arguments);
    const result = try std.process.run(allocator, io, .{ .argv = argv, .cwd = .{ .path = working_directory } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    if (result.term != .exited or result.term.exited != expected_status or
        (stdout_contains != null and std.mem.indexOf(u8, result.stdout, stdout_contains.?) == null) or
        (stderr_contains != null and std.mem.indexOf(u8, result.stderr, stderr_contains.?) == null))
    {
        std.debug.print("CLI case {any} failed: expected exit {d}, got {f}\nstdout: {s}\nstderr: {s}\n", .{
            arguments, expected_status, result.term, result.stdout, result.stderr,
        });
        return error.CommandBoundaryTestFailed;
    }
}
