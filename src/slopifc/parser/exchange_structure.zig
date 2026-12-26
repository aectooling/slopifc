//! Strict ISO 10303-21 exchange-file structure for the supported IFC-SPF profile.

const std = @import("std");
const Error = @import("error.zig").Error;
const tokenizer = @import("step_tokenizer.zig");
const entity = @import("entity_instance.zig");

const Tokenizer = tokenizer.Tokenizer;
const Argument = entity.Argument;

pub fn validate(allocator: std.mem.Allocator, source: []const u8, failure_offset: *u64) Error!void {
    var tk = Tokenizer.initStrict(source);
    validateInner(allocator, &tk) catch |err| {
        failure_offset.* = std.math.cast(u64, tk.diagnostic_pos) orelse std.math.maxInt(u64);
        return err;
    };
    failure_offset.* = std.math.cast(u64, tk.position()) orelse std.math.maxInt(u64);
}

fn validateInner(allocator: std.mem.Allocator, tk: *Tokenizer) Error!void {
    try expectKeyword(tk, "ISO-10303-21");
    try expect(tk, .semicolon);
    try expectKeyword(tk, "HEADER");
    try expect(tk, .semicolon);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var args: std.ArrayListUnmanaged(Argument) = .empty;
    var nested: std.ArrayListUnmanaged(Argument) = .empty;

    try parseHeaderRecord(tk, arena.allocator(), &args, &nested, "FILE_DESCRIPTION", .description);
    try parseHeaderRecord(tk, arena.allocator(), &args, &nested, "FILE_NAME", .name);
    try parseHeaderRecord(tk, arena.allocator(), &args, &nested, "FILE_SCHEMA", .schema);

    try expectKeyword(tk, "ENDSEC");
    try expect(tk, .semicolon);
    try expectKeyword(tk, "DATA");
    const data_separator = try tk.next();
    if (data_separator == .l_paren) return Error.UnsupportedFeature;
    if (data_separator != .semicolon) return Error.MalformedToken;

    while (true) {
        const token = try tk.next();
        switch (token) {
            .ref_ => {
                try expect(tk, .equals);
                var depth: usize = 0;
                while (true) {
                    const value = try tk.next();
                    switch (value) {
                        .l_paren => depth += 1,
                        .r_paren => {
                            if (depth == 0) return Error.MalformedToken;
                            depth -= 1;
                        },
                        .semicolon => if (depth == 0) break,
                        .eof => return Error.UnexpectedEof,
                        else => {},
                    }
                }
            },
            .keyword => |name| {
                if (!std.ascii.eqlIgnoreCase(name, "ENDSEC")) return unsupportedSection(name);
                try expect(tk, .semicolon);
                break;
            },
            .eof => return Error.UnexpectedEof,
            else => return Error.MalformedToken,
        }
    }

    const end = try tk.next();
    if (end != .keyword) return Error.MalformedToken;
    if (!std.ascii.eqlIgnoreCase(end.keyword, "END-ISO-10303-21")) return unsupportedSection(end.keyword);
    try expect(tk, .semicolon);
    if (try tk.next() != .eof) return Error.MalformedToken;
}

const HeaderShape = enum { description, name, schema };

fn parseHeaderRecord(
    tk: *Tokenizer,
    arena: std.mem.Allocator,
    args: *std.ArrayListUnmanaged(Argument),
    nested: *std.ArrayListUnmanaged(Argument),
    expected_name: []const u8,
    shape: HeaderShape,
) Error!void {
    try expectKeyword(tk, expected_name);
    args.clearRetainingCapacity();
    nested.clearRetainingCapacity();
    _ = try entity.parseArgsInto(tk, arena, args, nested);
    try expect(tk, .semicolon);
    switch (shape) {
        .description => {
            if (args.items.len != 2 or !isStringList(args.items[0]) or args.items[1].value != .string) {
                return Error.MalformedToken;
            }
            if (!std.mem.eql(u8, args.items[1].value.string, "2;1")) return Error.UnsupportedFeature;
        },
        .name => {
            if (args.items.len != 7) return Error.MalformedToken;
            if (args.items[0].value != .string or args.items[1].value != .string or
                !isStringList(args.items[2]) or !isStringList(args.items[3]) or
                args.items[4].value != .string or args.items[5].value != .string or
                args.items[6].value != .string)
            {
                return Error.MalformedToken;
            }
        },
        .schema => {
            if (args.items.len != 1 or args.items[0].value != .list) return Error.MalformedToken;
            const names = args.items[0].value.list;
            if (names.len != 1 or names[0].value != .string) return Error.MalformedToken;
        },
    }
}

fn isStringList(arg: Argument) bool {
    if (arg.value != .list) return false;
    for (arg.value.list) |item| if (item.value != .string) return false;
    return true;
}

fn expectKeyword(tk: *Tokenizer, expected_name: []const u8) Error!void {
    const token = try tk.next();
    if (token != .keyword or !std.ascii.eqlIgnoreCase(token.keyword, expected_name)) {
        if (token == .keyword) return unsupportedSection(token.keyword);
        return Error.MalformedToken;
    }
}

fn expect(tk: *Tokenizer, expected_token: std.meta.Tag(tokenizer.Token)) Error!void {
    if (std.meta.activeTag(try tk.next()) != expected_token) return Error.MalformedToken;
}

fn unsupportedSection(name: []const u8) Error {
    if (std.ascii.eqlIgnoreCase(name, "ANCHOR") or
        std.ascii.eqlIgnoreCase(name, "REFERENCE") or
        std.ascii.eqlIgnoreCase(name, "SIGNATURE"))
    {
        return Error.UnsupportedFeature;
    }
    return Error.MalformedToken;
}

test "strict validation locates a rejected directive within a multiline token" {
    const source = "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n" ++
        "FILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n" ++
        "#7=IFCWALL('prefix\\\\ok\\Office\nsecond line');\nENDSEC;\nEND-ISO-10303-21;\n";
    var offset: u64 = undefined;
    try std.testing.expectError(error.MalformedToken, validate(std.testing.allocator, source, &offset));
    try std.testing.expectEqual(std.mem.indexOf(u8, source, "\\Office").?, offset);
}
