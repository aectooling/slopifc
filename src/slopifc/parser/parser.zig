//! Parse a STEP/IFC file into the late-bound entity model.
//!
//!   const file = try slopifc.parser.parseFile(allocator, "wall.ifc");
//!   defer file.deinit();

const std = @import("std");
const builtin = @import("builtin");
pub const Tokenizer = @import("step_tokenizer.zig");
pub const EntityInstance = @import("entity_instance.zig");
pub const IfcFile_ = @import("ifc_file.zig");
pub const IfcFile = IfcFile_.IfcFile;
pub const LazyFile = @import("lazy_file.zig").LazyFile;
pub const RecordStore = @import("record_store.zig").RecordStore;
pub const ExpressIdColumn = @import("record_store.zig").ExpressIdColumn;
pub const EntityCursor = @import("entity_cursor.zig").EntityCursor;
pub const Header_ = @import("header.zig");
pub const Header = Header_.Header;
pub const Error_ = @import("error.zig");
pub const Error = Error_.Error;
pub const Diagnostic_ = @import("diagnostic.zig");
pub const Diagnostic = Diagnostic_.Diagnostic;
pub const DiagnosticCode = Diagnostic_.DiagnosticCode;
pub const DiagnosticPhase = Diagnostic_.DiagnosticPhase;
pub const Severity = Diagnostic_.Severity;
pub const Argument = EntityInstance.Argument;
pub const ArgumentValue = EntityInstance.ArgumentValue;
pub const lazy_value = @import("lazy_value.zig");
pub const step_binary = @import("step_binary.zig");

pub const ParseMode = enum { strict, compatible };

pub const ParseOptions = struct {
    mode: ParseMode = .strict,
};

/// Compatible mode currently has no recoveries. New entries require a warning
/// code, tests, and a support-matrix update.
pub const compatible_recovery_table_version: u32 = 1;
pub const compatible_recoveries: []const []const u8 = &.{};

pub const ParseResult = struct {
    allocator: std.mem.Allocator,
    file: ?IfcFile = null,
    diagnostics: []Diagnostic = &.{},

    pub fn deinit(self: *ParseResult) void {
        if (self.file) |*file| file.deinit();
        for (self.diagnostics) |*diagnostic| diagnostic.deinit(self.allocator);
        self.allocator.free(self.diagnostics);
        self.* = undefined;
    }

    pub fn hasErrors(self: *const ParseResult) bool {
        for (self.diagnostics) |diagnostic| {
            if (diagnostic.severity == .error_) return true;
        }
        return false;
    }
};

/// Parse a file from disk. Caller owns the returned `IfcFile` and must call `deinit()`.
/// Adopts the read buffer and copies `path`; a UTF-8 BOM is stripped using a suffix view.
pub fn parseFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8) Error!IfcFile {
    const data = try readSource(io, allocator, path);
    var file = IfcFile.init(allocator, path);
    errdefer file.deinit();
    try file.loadFromOwnedSource(data);
    try ownSourceName(&file, path);
    return file;
}

/// Parse an in-memory buffer. Both `data` and `source_name` may be freed after return.
pub fn parseBytes(allocator: std.mem.Allocator, data: []const u8, source_name: []const u8) Error!IfcFile {
    var file = IfcFile.init(allocator, source_name);
    errdefer file.deinit();
    try file.loadFromBytes(data);
    try ownSourceName(&file, source_name);
    return file;
}

/// Parse with explicit structure and recovery behavior. Syntax failures are
/// returned as owned diagnostics, not operational errors. The file copies
/// both `data` and `source_name` when parsing succeeds.
pub fn parseBytesWithOptions(
    allocator: std.mem.Allocator,
    data: []const u8,
    source_name: []const u8,
    options: ParseOptions,
) Error!ParseResult {
    var file = IfcFile.init(allocator, source_name);
    file.loadFromBytesOptions(data, true, true) catch |err| {
        const offset = file.diagnostic_offset;
        file.deinit();
        if (err == Error.OutOfMemory) return err;
        return failureResult(allocator, err, offset);
    };
    errdefer file.deinit();
    try ownSourceName(&file, source_name);
    _ = options;
    return .{ .allocator = allocator, .file = file };
}

pub fn parseFileWithOptions(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    options: ParseOptions,
) Error!ParseResult {
    const data = try readSource(io, allocator, path);
    var file = IfcFile.init(allocator, path);
    file.loadFromOwnedSourceOptions(data, true, true) catch |err| {
        const offset = file.diagnostic_offset;
        file.deinit();
        if (err == Error.OutOfMemory) return err;
        return failureResult(allocator, err, offset);
    };
    errdefer file.deinit();
    try ownSourceName(&file, path);
    _ = options;
    return .{ .allocator = allocator, .file = file };
}

fn ownSourceName(file: *IfcFile, name: []const u8) Error!void {
    file.source_name = try file.arena.allocator().dupe(u8, name);
}

/// The whole file, owned by the caller.
pub fn readSource(io: std.Io, allocator: std.mem.Allocator, path: []const u8) Error![]u8 {
    if (!std.unicode.utf8ValidateSlice(path)) return Error.BadPathName;
    if (builtin.os.tag == .windows) {
        const wide_len = std.unicode.calcUtf16LeLen(path) catch return Error.BadPathName;
        if (wide_len > std.os.windows.PATH_MAX_WIDE) return Error.IoError;
    }
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited) catch |e| {
        return switch (e) {
            error.FileNotFound => Error.FileNotFound,
            error.AccessDenied => Error.AccessDenied,
            error.IsDir => Error.IsDir,
            error.BadPathName => Error.BadPathName,
            error.OutOfMemory => Error.OutOfMemory,
            error.StreamTooLong => Error.FileTooBig,
            else => Error.IoError,
        };
    };
}

fn failureResult(allocator: std.mem.Allocator, err: Error, offset: ?u64) Error!ParseResult {
    const diagnostics = try allocator.alloc(Diagnostic, 1);
    errdefer allocator.free(diagnostics);
    diagnostics[0] = .{
        .code = Diagnostic_.codeForParserError(err),
        .phase = .parse,
        .severity = .error_,
        .byte_offset = offset,
        .message = try allocator.dupe(u8, Error_.describe(err)),
    };
    return .{ .allocator = allocator, .diagnostics = diagnostics };
}

test "strict parsing validates complex entity record syntax" {
    const prefix =
        "ISO-10303-21;HEADER;" ++
        "FILE_DESCRIPTION((''),'2;1');" ++
        "FILE_NAME('x','x',(),(),'x','x','x');" ++
        "FILE_SCHEMA(('IFC4'));ENDSEC;DATA;";
    const suffix = "ENDSEC;END-ISO-10303-21;";

    var valid = try parseBytesWithOptions(
        std.testing.allocator,
        prefix ++ "#1=(IFCFOO() IFCBAR((1,2),'ok'));" ++ suffix,
        "complex.ifc",
        .{},
    );
    defer valid.deinit();
    try std.testing.expect(valid.file != null);
    try std.testing.expectEqualStrings("(IFCFOO() IFCBAR((1,2),'ok'))", valid.file.?.instanceAt(0).source);

    const malformed = [_][]const u8{
        prefix ++ "#1=();" ++ suffix,
        prefix ++ "#1=(IFCFOO() $);" ++ suffix,
        prefix ++ "#1=(IFCFOO('bad\\Q\\'));" ++ suffix,
    };
    for (malformed) |source| {
        var result = try parseBytesWithOptions(std.testing.allocator, source, "bad-complex.ifc", .{});
        defer result.deinit();
        try std.testing.expect(result.file == null);
        try std.testing.expectEqual(DiagnosticCode.malformed_token, result.diagnostics[0].code);
    }
}

test "readSource rejects truncated multibyte UTF-8 path without panicking (#185)" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const bad_utf8 = [_]u8{ 'a', 0xe2 };
    try std.testing.expectError(Error.BadPathName, readSource(threaded.io(), std.testing.allocator, &bad_utf8));
}
