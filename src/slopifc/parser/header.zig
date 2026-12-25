//! STEP/IFC header between `HEADER;` and `ENDSEC;`. Schema name is required.

const std = @import("std");
const Error = @import("error.zig").Error;

const Tokenizer_ = @import("step_tokenizer.zig");
const Tokenizer = Tokenizer_.Tokenizer;
const step_string = @import("step_string.zig");

pub const Header = struct {
    /// Allocator used for all owned strings in this header.
    allocator: std.mem.Allocator,
    file_description: ?[]u8,
    file_name: ?[]u8,
    file_schema: ?[]u8,
    decoded_schema_name: ?step_string.OwnedPayload = null,
    /// Borrowed from file_schema or decoded_schema_name; projections already
    /// provide a decoded name, which need not itself be an unquoted STEP token.
    schema_name: ?[]const u8 = null,
    duplicate_file_schema: bool = false,
    extras: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) Header {
        return .{ .allocator = allocator, .file_description = null, .file_name = null, .file_schema = null };
    }

    pub fn deinit(self: *Header) void {
        if (self.file_description) |s| self.allocator.free(s);
        if (self.file_name) |s| self.allocator.free(s);
        if (self.file_schema) |s| self.allocator.free(s);
        if (self.decoded_schema_name) |name| name.deinit(self.allocator);
        for (self.extras.items) |s| self.allocator.free(s);
        self.extras.deinit(self.allocator);
    }

    /// Schema name from FILE_SCHEMA payload.
    pub fn schemaName(self: *const Header) ?[]const u8 {
        if (self.schema_name) |name| return name;
        const payload = self.file_schema orelse return null;
        return rawSchemaName(payload);
    }

    /// Error to report when `schemaName()` is null. Distinguishes a missing
    /// `FILE_SCHEMA` header entity from an empty/multi-schema list or syntax error.
    pub fn schemaError(self: *const Header) Error {
        const payload = self.file_schema orelse return Error.MissingSection;
        return switch (inspectFileSchemaPayload(payload)) {
            .wrong_count => Error.UnknownSchema,
            .malformed => Error.MalformedToken,
            .single => Error.MissingSection,
        };
    }

    fn rawSchemaName(payload: []const u8) ?[]const u8 {
        return switch (inspectFileSchemaPayload(payload)) {
            .single => |name| name,
            else => null,
        };
    }
};

pub const FileSchemaInspection = union(enum) {
    single: []const u8,
    wrong_count: usize,
    malformed,
};

/// Inspect the inner payload of `FILE_SCHEMA(<payload>);`.
/// Strictly requires parenthesized list syntax `(( 'NAME' ))`: returns
/// `.single` for one string, `.wrong_count` for `(( ))` or `(( 'A', 'B', ... ))`,
/// and `.malformed` for any other syntax (such as bare `FILE_SCHEMA(IFC4);`).
pub fn inspectFileSchemaPayload(payload: []const u8) FileSchemaInspection {
    var tk = Tokenizer.init(payload);
    var token = tk.next() catch return .malformed;
    if (token != .l_paren) return .malformed;
    token = tk.next() catch return .malformed;
    if (token == .r_paren) {
        if ((tk.next() catch return .malformed) != .eof) return .malformed;
        return .{ .wrong_count = 0 };
    }
    if (token != .string or token.string.len < 2) return .malformed;
    const first = token.string[1 .. token.string.len - 1];
    var count: usize = 1;
    while (true) {
        token = tk.next() catch return .malformed;
        switch (token) {
            .r_paren => break,
            .comma => {
                const next_tok = tk.next() catch return .malformed;
                if (next_tok != .string or next_tok.string.len < 2) return .malformed;
                count += 1;
            },
            else => return .malformed,
        }
    }
    if ((tk.next() catch return .malformed) != .eof) return .malformed;
    if (count != 1) return .{ .wrong_count = count };
    return .{ .single = first };
}

/// Parse a header section starting at `tk` (positioned just inside
/// `HEADER;`). Advances `tk` past `ENDSEC;` on success.
pub fn parse(tk: *Tokenizer, header: *Header) Error!void {
    while (true) {
        const tok = try tk.next();
        switch (tok) {
            .eof => return Error.UnexpectedEof,
            .keyword => |kw| {
                if (std.ascii.eqlIgnoreCase(kw, "ENDSEC")) {
                    if (try tk.next() != .semicolon) return Error.MalformedToken;
                    return;
                }
                const payload = try readBalancedParens(tk);
                if (try tk.next() != .semicolon) return Error.MalformedToken;
                if (std.ascii.eqlIgnoreCase(kw, "FILE_DESCRIPTION")) {
                    try replacePayload(header, &header.file_description, payload);
                } else if (std.ascii.eqlIgnoreCase(kw, "FILE_NAME")) {
                    try replacePayload(header, &header.file_name, payload);
                } else if (std.ascii.eqlIgnoreCase(kw, "FILE_SCHEMA")) {
                    if (header.file_schema != null) {
                        header.duplicate_file_schema = true;
                        return Error.MalformedToken;
                    }
                    const decoded = if (Header.rawSchemaName(payload)) |name|
                        try step_string.decodeOwnedIfNeeded(header.allocator, name)
                    else
                        null;
                    errdefer if (decoded) |name| name.deinit(header.allocator);
                    try replacePayload(header, &header.file_schema, payload);
                    if (header.decoded_schema_name) |previous| previous.deinit(header.allocator);
                    header.decoded_schema_name = decoded;
                    header.schema_name = if (decoded) |name| name.text else Header.rawSchemaName(header.file_schema.?);
                } else {
                    const owned = try header.allocator.print(
                        "{s}({s});",
                        .{ kw, payload },
                    );
                    errdefer header.allocator.free(owned);
                    try header.extras.append(header.allocator, owned);
                }
            },
            else => {
                while (true) {
                    const t = try tk.next();
                    if (t == .semicolon) break;
                    if (t == .eof) return Error.UnexpectedEof;
                }
            },
        }
    }
}

fn replacePayload(header: *Header, destination: *?[]u8, payload: []const u8) Error!void {
    const owned = try header.allocator.dupe(u8, payload);
    if (destination.*) |previous| header.allocator.free(previous);
    destination.* = owned;
}

/// Read balanced `(...)` block; returns inner content.
pub fn readBalancedParens(tk: *Tokenizer) Error![]const u8 {
    const open = try tk.next();
    if (open != .l_paren) return Error.MalformedToken;

    const start = tk.position();
    var depth: usize = 1;
    while (depth > 0) {
        const t = try tk.next();
        switch (t) {
            .eof => return Error.UnexpectedEof,
            .l_paren => depth += 1,
            .r_paren => {
                depth -= 1;
                if (depth == 0) {
                    const end = tk.position() - 1;
                    return tk.bufferSlice(start, end);
                }
            },
            else => {},
        }
    }
    unreachable;
}
