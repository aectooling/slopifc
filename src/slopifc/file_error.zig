//! Plain text for file failures: the error name, what is wrong and the path.
//! Every native entry point that takes a path uses it, so all bindings read alike.
const std = @import("std");

pub const Action = enum { open, save };
/// Room for the cause and the end of a long path.
pub const max_bytes = 1000;
const path_bytes = 800;

/// `Name: cause: "path"`, or null when `err` is not about the file.
pub fn describe(buffer: *[max_bytes]u8, err: anyerror, action: Action, path: []const u8) ?[]const u8 {
    const text = cause(err, action) orelse return null;
    // The end of a path tells files apart, so a long one loses its start.
    var start = path.len -| path_bytes;
    while (start < path.len and path[start] & 0xC0 == 0x80) start += 1;
    return std.fmt.bufPrint(buffer, "{s}: {s}: \"{s}{s}\"", .{ @errorName(err), text, if (start == 0) "" else "...", path[start..] }) catch unreachable;
}

fn cause(err: anyerror, action: Action) ?[]const u8 {
    const opening = action == .open;
    return switch (err) {
        error.FileNotFound => if (opening) "the file does not exist" else "the folder does not exist",
        error.NameTooLong => "the path is too long",
        error.BadPathName => "the path is not valid",
        error.NotDir => "part of the path is a file, not a folder",
        error.IsDir, error.DestinationIsFolder => "the path is a folder, not a file",
        error.AccessDenied, error.PermissionDenied => if (opening) "no permission to read the file" else "no permission to write in the folder",
        error.ReadOnlyFileSystem => "the drive is read-only",
        error.NoSpaceLeft => "the disk is full",
        error.DestinationExists => "the file already exists",
        error.DestinationInUse => "the file is open in a program",
        error.DestinationReadOnly => "the file is read-only",
        error.ReplacementFailed => "the file could not be replaced",
        error.InvalidDestinationPath => "this is not a usable file path",
        error.SourceChanged => "the file changed while it was read",
        error.FileTooBig => "the file is too large",
        error.IoError, error.InputOutput, error.ReadFailed => "the file could not be read or written",
        else => null,
    };
}

test "file errors name the cause and the path" {
    var buffer: [max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("FileNotFound: the file does not exist: \"C:/a b.ifc\"", describe(&buffer, error.FileNotFound, .open, "C:/a b.ifc").?);
    try std.testing.expectEqualStrings("FileNotFound: the folder does not exist: \"x/a.ifc\"", describe(&buffer, error.FileNotFound, .save, "x/a.ifc").?);
    try std.testing.expect(describe(&buffer, error.StaleRevision, .save, "a.ifc") == null);
    // A long path keeps its end and is cut between characters.
    var long: [1208]u8 = undefined;
    for (0..600) |i| long[2 * i ..][0..2].* = "é".*;
    long[1200..].* = "/end.ifc".*;
    const text = describe(&buffer, error.DestinationReadOnly, .save, &long).?;
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.endsWith(u8, text, "é/end.ifc\""));
    try std.testing.expectEqualStrings("NameTooLong: the path is too long: \"a.ifc\"", describe(&buffer, error.NameTooLong, .open, "a.ifc").?);
    try std.testing.expectEqualStrings("BadPathName: the path is not valid: \"a.ifc\"", describe(&buffer, error.BadPathName, .open, "a.ifc").?);
}
