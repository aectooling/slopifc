const std = @import("std");
const slopifc = @import("slopifc");
const Context = @import("../context.zig").Context;
const ArgIterator = @import("../context.zig").ArgIterator;

const SchemaStats = struct {
    total: u32,
    known: u32,
    n_root: u32,
    n_product: u32,
    n_wall: u32,
};

pub fn run(ctx: Context, iter: *ArgIterator) !void {
    const path = try @import("../context.zig").singleFileArg(ctx, iter, "schema-entities", "<file.ifc>");

    const w = ctx.out;
    const err = ctx.err;

    var result = slopifc.parser.parseFileWithOptions(ctx.io, std.heap.page_allocator, path, .{}) catch |e| {
        try err.print("parse error: {s}\n", .{@errorName(e)});
        return e;
    };
    defer result.deinit();
    const file = if (result.file) |*parsed| parsed else {
        for (result.diagnostics) |diagnostic| {
            try err.print("parse error [{d}] at {any}: {s}\n", .{
                @backingInt(diagnostic.code),
                diagnostic.byte_offset,
                diagnostic.message,
            });
        }
        return error.ParseFailed;
    };

    const schema_name = file.header.schemaName() orelse {
        try err.print("schema-entities: file has no FILE_SCHEMA; cannot bind a schema module\n", .{});
        return error.MissingSection;
    };
    try w.print("schema-entities: {s}\n", .{path});
    try w.print("  file schema:     {s}\n", .{schema_name});

    const entry = slopifc.schema.registry.find(schema_name) orelse {
        try err.print("schema-entities: unsupported schema {s}\n", .{schema_name});
        return error.UnsupportedSchema;
    };
    switch (entry.release) {
        .ifc4x3_add2 => {
            const st = try checkWithSchema(slopifc.schema.ifc4x3_add2, file, w);
            if (st.known != st.total) {
                try err.print("schema-entities: {d} instance(s) not recognized\n", .{st.total - st.known});
                return error.SchemaMismatch;
            }
        },
        .ifc4_add2_tc1 => {
            const st = try checkWithSchema(slopifc.schema.ifc4, file, w);
            if (st.known != st.total) {
                try err.print("schema-entities: {d} instance(s) not recognized\n", .{st.total - st.known});
                return error.SchemaMismatch;
            }
        },
        .ifc2x3_tc1 => {
            const st = try checkWithSchema(slopifc.schema.ifc2x3, file, w);
            if (st.known != st.total) {
                try err.print("schema-entities: {d} instance(s) not recognized\n", .{st.total - st.known});
                return error.SchemaMismatch;
            }
        },
    }
    try w.print("schema-entities: recognized by {s}\n", .{entry.release_name});
}

fn checkWithSchema(comptime S: type, file: *const slopifc.parser.IfcFile, w: *std.Io.Writer) !SchemaStats {
    var st = SchemaStats{ .total = 0, .known = 0, .n_root = 0, .n_product = 0, .n_wall = 0 };
    var i: u32 = 0;
    while (i < file.instanceCount()) : (i += 1) {
        const inst = file.instanceAt(i);
        st.total += 1;
        const idx = S.entityIndex(inst.type_name);
        if (idx != null) {
            st.known += 1;
        }
        if (S.isA(inst.type_name, "IFCROOT")) st.n_root += 1;
        if (S.isA(inst.type_name, "IFCPRODUCT")) st.n_product += 1;
        if (S.isA(inst.type_name, "IFCWALL")) st.n_wall += 1;
    }
    try w.print("  schema module:   {s} ({d} entities known)\n", .{ S.name, S.entity_count });
    try w.print("  instances:       {d} total, {d} recognized\n", .{ st.total, st.known });
    try w.print("  IfcRoot kind:    {d}\n", .{st.n_root});
    try w.print("  IfcProduct kind: {d}\n", .{st.n_product});
    try w.print("  IfcWall kind:    {d}\n", .{st.n_wall});

    i = 0;
    while (i < file.instanceCount()) : (i += 1) {
        const inst = file.instanceAt(i);
        if (S.isA(inst.type_name, "IFCROOT")) {
            const eidx = S.entityIndex(inst.type_name) orelse continue;
            var view = S.Entity.init(eidx, inst.args);
            const gid = view.get("GlobalId");
            const name = view.get("Name");
            const gid_str: []const u8 = switch (gid) {
                .string => |s| s,
                else => "(unset)",
            };
            const name_str: []const u8 = switch (name) {
                .string => |s| s,
                else => "(unset)",
            };
            try w.print("  e.g. #{d} {s}: GlobalId={s} Name={s}\n", .{ inst.id, inst.type_name, gid_str, name_str });
            break;
        }
    }
    return st;
}
