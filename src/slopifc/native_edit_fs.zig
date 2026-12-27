//! Filesystem primitives for saving to a path.
const std = @import("std");
const builtin = @import("builtin");
const os = builtin.os.tag;
const session = @import("native_edit_session.zig");
const a = session.a;
const io = session.io;
const File = std.Io.File;
const Dir = std.Io.Dir;
const path = std.fs.path;
const w = std.os.windows;

pub const Identity = extern struct {
    volume: u64 = 0,
    file: [16]u8 = @splat(0),

    pub fn eql(left: Identity, right: Identity) bool {
        return left.volume == right.volume and std.mem.eql(u8, &left.file, &right.file);
    }
};

pub const Destination = struct {
    parent: Dir,
    absolute: []u8,
    leaf: [:0]u8,
    key_leaf: []u8,
    key_parent_path: []u8,
    parent_id: ?Identity,

    pub fn deinit(self: Destination) void {
        self.parent.close(io);
        a.free(self.absolute);
        a.free(self.leaf);
        a.free(self.key_leaf);
        a.free(self.key_parent_path);
    }
    pub fn sameKey(self: Destination, other: Destination) bool {
        if (!std.mem.eql(u8, self.key_leaf, other.key_leaf)) return false;
        if (self.parent_id) |id| return if (other.parent_id) |rhs| id.eql(rhs) else false;
        return other.parent_id == null and std.mem.eql(u8, self.key_parent_path, other.key_parent_path);
    }
    pub fn open(self: Destination) !File {
        // `resolve` followed the links. One found here was put in place since.
        return self.parent.openFile(io, self.leaf, .{ .follow_symlinks = false });
    }
};

pub fn validateInput(input: []const u8) !void {
    if (input.len == 0 or std.mem.indexOfScalar(u8, input, 0) != null or
        !std.unicode.utf8ValidateSlice(input)) return error.InvalidDestinationPath;
    if (os == .windows) try validateWindows(input);
    if (isSeparator(input[input.len - 1])) return error.InvalidDestinationPath;
    const basename = path.basename(input);
    if (std.mem.eql(u8, basename, ".") or std.mem.eql(u8, basename, "..")) return error.InvalidDestinationPath;
}

fn isSeparator(c: u8) bool {
    return c == '/' or (os == .windows and c == '\\');
}

fn validateWindows(input: []const u8) !void {
    const unc = input.len >= 2 and isSeparator(input[0]) and isSeparator(input[1]);
    if (!unc and isSeparator(input[0])) return error.InvalidDestinationPath;
    if (unc and input.len >= 4 and (input[2] == '?' or input[2] == '.') and isSeparator(input[3])) return error.InvalidDestinationPath;
    var rest = input;
    if (input.len >= 2 and input[1] == ':') {
        if (!std.ascii.isAlphabetic(input[0]) or input.len < 3 or !isSeparator(input[2])) return error.InvalidDestinationPath;
        rest = input[2..];
    }
    var components = std.mem.tokenizeAny(u8, rest, "/\\");
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) continue;
        if (component[component.len - 1] == '.' or component[component.len - 1] == ' ' or
            std.mem.indexOfAny(u8, component, ":<>\"|?*") != null) return error.InvalidDestinationPath;
        for (component) |c| if (c < 32) return error.InvalidDestinationPath;
        const end = std.mem.indexOfScalar(u8, component, '.') orelse component.len;
        const name = std.mem.trimEnd(u8, component[0..end], " ");
        for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |device| {
            if (std.ascii.eqlIgnoreCase(name, device)) return error.InvalidDestinationPath;
        }
        if (name.len > 3 and (std.ascii.eqlIgnoreCase(name[0..3], "COM") or std.ascii.eqlIgnoreCase(name[0..3], "LPT"))) {
            const digit = name[3..];
            if ((digit.len == 1 and std.ascii.isDigit(digit[0])) or
                std.mem.eql(u8, digit, "¹") or std.mem.eql(u8, digit, "²") or std.mem.eql(u8, digit, "³"))
                return error.InvalidDestinationPath;
        }
    }
}

pub fn capture(input: []const u8) ![]u8 {
    try validateInput(input);
    if (os == .windows) return windowsCapture(input);
    if (path.isAbsolute(input)) return a.dupe(u8, input);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = std.c.getcwd(&buffer, buffer.len) orelse return error.DestinationIdentityUnavailable;
    return path.join(a, &.{ std.mem.sliceTo(cwd, 0), input });
}

/// Lets a test stand in for a server that does not answer.
pub var test_resolve: ?*const fn ([]const u8) void = null;

pub fn resolve(absolute: []const u8) !Destination {
    if (builtin.is_test) if (test_resolve) |hook| hook(absolute);
    var redirected: ?[]u8 = null;
    defer if (redirected) |name| a.free(name);
    for (0..40) |_| {
        const name = redirected orelse absolute;
        const resolved: ?[]u8 = if (os == .windows) windowsResolveExisting(name) catch |err| switch (err) {
            error.MissingLeaf => return resolveParent(name),
            else => return err,
        } else posixResolveExisting(name) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (resolved) |actual| {
            defer a.free(actual);
            // Manual Windows link resolution is only for missing targets.
            // Never replace an existing file that the original path failed to open.
            if (os == .windows and redirected != null) return error.DestinationIdentityUnavailable;
            return resolveParent(actual);
        }

        // An existing final link can point to a leaf that has yet to be created.
        const next = (if (os == .windows) try windowsLinkTarget(name) else try posixLinkTarget(name)) orelse
            return resolveParent(name);
        if (redirected) |previous| a.free(previous);
        redirected = next;
    }
    return error.SymLinkLoop;
}

fn posixLinkTarget(name: []const u8) !?[]u8 {
    var link: [std.fs.max_path_bytes]u8 = undefined;
    const len = Dir.cwd().readLink(io, name, &link) catch |err| switch (err) {
        error.FileNotFound, error.NotLink => return null,
        else => return err,
    };
    if (path.isAbsolute(link[0..len])) return try a.dupe(u8, link[0..len]);
    return try path.join(a, &.{ path.dirname(name) orelse return error.InvalidDestinationPath, link[0..len] });
}

fn resolveParent(absolute: []const u8) !Destination {
    const parent_name = path.dirname(absolute) orelse return error.InvalidDestinationPath;
    const leaf = try a.dupeSentinel(u8, path.basename(absolute), 0);
    errdefer a.free(leaf);
    const parent = if (os == .windows) Dir{ .handle = try windowsOpen(parent_name, .directory) } else try Dir.cwd().openDir(io, parent_name, .{});
    errdefer parent.close(io);

    var weak_path: []u8 = &.{};
    errdefer a.free(weak_path);
    const key_leaf, const parent_id, const print_parent = if (os == .windows) blk: {
        const dos = try windowsFinal(parent.handle, 0);
        defer if (dos) |name| a.free(name);
        const guid = try windowsFinal(parent.handle, 1);
        defer if (guid) |name| a.free(name);
        const wide = guid orelse dos orelse
            return error.DestinationIdentityUnavailable;
        const canonical = try std.unicode.utf16LeToUtf8Alloc(a, wide);
        defer a.free(canonical);
        const provider = try windowsProvider(parent.handle, canonical);
        const id = if (provider.weak) null else try windowsParentIdentity(parent.handle, canonical);
        if (id == null) weak_path = try a.dupe(u8, canonical);
        const print = try std.unicode.utf16LeToUtf8Alloc(a, dos orelse wide);
        errdefer a.free(print);
        break :blk .{ try windowsKey(leaf, provider.sensitive), id, print };
    } else blk: {
        const canonical = try posixResolveExisting(parent_name);
        errdefer a.free(canonical);
        const id = try posixIdentity(parent.handle);
        const key = switch (os) {
            .macos => try macLeafKey(parent.handle, leaf),
            .linux => try linuxLeafKey(parent.handle, leaf),
            else => try a.dupe(u8, leaf),
        };
        break :blk .{ key, @as(?Identity, id), canonical };
    };
    defer a.free(print_parent);
    errdefer a.free(key_leaf);
    return .{
        .parent = parent,
        .absolute = try path.join(a, &.{ print_parent, leaf }),
        .leaf = leaf,
        .key_leaf = key_leaf,
        .key_parent_path = weak_path,
        .parent_id = parent_id,
    };
}

fn posixResolveExisting(input: []const u8) ![]u8 {
    const name = try a.dupeSentinel(u8, input, 0);
    defer a.free(name);
    const resolved = realpath(name.ptr, null) orelse return switch (std.c.errno(-1)) {
        .NOENT => error.FileNotFound,
        .NOMEM => error.OutOfMemory,
        .ACCES => error.AccessDenied,
        .NOTDIR => error.NotDir,
        .LOOP => error.SymLinkLoop,
        else => error.DestinationIdentityUnavailable,
    };
    defer std.c.free(resolved);
    return a.dupe(u8, std.mem.span(resolved));
}

fn linuxLeafKey(parent: std.posix.fd_t, leaf: []const u8) ![]u8 {
    const linux = std.os.linux;
    // fstatfs writes a native long filesystem magic followed by the remaining
    // struct statfs fields. Reserve space for both 32- and 64-bit layouts.
    var stat: [256]u8 align(8) = undefined;
    if (fstatfs(parent, &stat) != 0) return error.DestinationIdentityUnavailable;
    const magic = @as(*const c_long, @ptrCast(&stat)).*;
    if (magic == 0x01021997 or magic == 0x53464846) {
        var flag: [4]u8 = undefined;
        const len = linux.fgetxattr(parent, "system.wsl_case_sensitive", &flag, flag.len);
        if (linux.errno(len) == .SUCCESS and len > 0) {
            if (flag[0] == 1 or flag[0] == '1') return a.dupe(u8, leaf);
            if (flag[0] != 0 and flag[0] != '0') return error.DestinationIdentityUnavailable;
        } else if (magic == 0x01021997 and try linux9pCaseSensitive(parent)) {
            return a.dupe(u8, leaf);
        }
        // ASCII has the same case mapping on supported Windows providers.
        for (leaf) |byte| if (!std.ascii.isAscii(byte)) return error.DestinationIdentityUnavailable;
        return std.ascii.allocLowerString(a, leaf);
    }
    return a.dupe(u8, leaf);
}

fn linux9pCaseSensitive(parent: std.posix.fd_t) !bool {
    // WSL 2 may omit the directory xattr. Find the mount by its descriptor,
    // and accept DrvFs's fixed modes. A directory-specific mode needs the
    // xattr to establish the lookup rule.
    const linux = std.os.linux;
    var stat: linux.Statx = undefined;
    if (linux.errno(linux.statx(parent, "", linux.AT.EMPTY_PATH, .{ .MNT_ID = true }, &stat)) != .SUCCESS or !stat.mask.MNT_ID)
        return error.DestinationIdentityUnavailable;
    // procfs reports a length of zero and produces the data on read.
    const mountinfo = try Dir.cwd().openFile(io, "/proc/self/mountinfo", .{});
    defer mountinfo.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = mountinfo.readerStreaming(io, &buffer);
    const mounts = reader.interface.allocRemaining(a, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.DestinationIdentityUnavailable,
    };
    defer a.free(mounts);
    var lines = std.mem.tokenizeScalar(u8, mounts, '\n');
    while (lines.next()) |line| {
        const end = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const id = std.fmt.parseInt(u64, line[0..end], 10) catch continue;
        if (id != stat.mnt_id) continue;
        if (std.mem.indexOf(u8, line, "aname=drvfs") == null) return true;
        if (std.mem.indexOf(u8, line, "case=dir") != null) return error.DestinationIdentityUnavailable;
        return std.mem.indexOf(u8, line, "case=force") != null;
    }
    return error.DestinationIdentityUnavailable;
}

fn posixIdentity(handle: std.posix.fd_t) !Identity {
    if (os == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(handle, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st)) != .SUCCESS or !st.mask.INO)
            return error.DestinationIdentityUnavailable;
        var id: Identity = .{ .volume = (@as(u64, st.dev_major) << 32) | st.dev_minor };
        std.mem.writeInt(u64, id.file[0..8], st.ino, .little);
        return id;
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstat(handle, &st) != 0) return error.DestinationIdentityUnavailable;
    var result: Identity = .{ .volume = @intCast(st.dev) };
    std.mem.writeInt(u64, result.file[0..8], @intCast(st.ino), .little);
    return result;
}

pub fn captureFileIdentity(file: File, strong: bool) !?Identity {
    if (!strong) return null;
    if (os != .windows) return try posixIdentity(file.handle);
    return windowsIdentity(file.handle) catch |err| switch (err) {
        // Some providers report directory IDs but no usable regular-file
        // IDs. The directory still gives the destination a stable key.
        error.IdentityUnsupported => null,
        else => return err,
    };
}

pub const Temporary = struct {
    file: File,
    name: [:0]u8,
    default_permissions: ?File.Permissions = null,
    installed: bool = false,

    pub fn create(dest: Destination) !Temporary {
        while (true) {
            var random: [16]u8 = undefined;
            try session.randomSecure(&random);
            const name = try std.fmt.allocPrintSentinel(a, ".slopifc-{s}.tmp", .{std.fmt.bytesToHex(random, .lower)}, 0);
            const file = (if (os == .windows)
                windowsCreate(dest, name)
            else
                dest.parent.createFile(io, name, .{ .exclusive = true, .read = true, .permissions = File.Permissions.fromMode(0o666) })) catch |err| {
                a.free(name);
                if (err == error.PathAlreadyExists) continue;
                return err;
            };
            const temp: Temporary = .{ .file = file, .name = name };
            errdefer temp.deinit(dest);
            if (os == .windows) return temp;
            // Capture the OS-applied umask and directory defaults while this
            // file is empty. Keep the actual delivery private until install.
            const permissions = (try file.stat(io)).permissions;
            try file.setPermissions(io, .fromMode(0o600));
            return .{ .file = file, .name = name, .default_permissions = permissions };
        }
    }
    pub fn deinit(self: Temporary, dest: Destination) void {
        if (!self.installed) {
            if (os == .windows) {
                // Delete the temporary by handle even if its parent was renamed.
                var remove: u8 = 1;
                _ = SetFileInformationByHandle(self.file.handle, 4, &remove, 1);
            }
            self.file.close(io);
            if (os != .windows) dest.parent.deleteFile(io, self.name) catch {};
        }
        a.free(self.name);
    }
    pub fn install(self: *Temporary, dest: Destination, replace: bool) !void {
        if (os == .windows) {
            try windowsInstall(self.file, dest, replace);
        } else {
            const fd = dest.parent.handle;
            const err = if (replace)
                std.c.errno(std.c.renameat(fd, self.name.ptr, fd, dest.leaf.ptr))
            else if (os == .linux)
                std.os.linux.errno(std.os.linux.renameat2(fd, self.name.ptr, fd, dest.leaf.ptr, .{ .NOREPLACE = true }))
            else if (os == .macos)
                std.c.errno(renameatx_np(fd, self.name.ptr, fd, dest.leaf.ptr, 4))
            else
                return error.UnsupportedOperation;
            switch (err) {
                .SUCCESS => {},
                .EXIST => return error.DestinationExists,
                .NOSYS, .OPNOTSUPP, .INVAL => return error.UnsupportedOperation,
                .BUSY, .TXTBSY => return error.DestinationInUse,
                else => return posixRefusal(dest),
            }
        }
        self.installed = true;
        // On DrvFs the new name may be unavailable to open until the renamed
        // descriptor closes.
        self.file.close(io);
    }
    pub fn preparePermissions(self: Temporary, dest: Destination, replace: bool) !void {
        if (os == .windows) return;
        const current: ?File.Stat = if (replace)
            dest.parent.statFile(io, dest.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            }
        else
            null;
        if (current) |stat| if (stat.kind != .file)
            return if (stat.kind == .directory) error.DestinationIsFolder else error.DestinationChanged;
        const permissions = if (current) |stat| File.Permissions.fromMode(stat.permissions.toMode() & 0o777) else self.default_permissions.?;
        try self.file.setPermissions(io, permissions);
        try self.file.sync(io);
    }
};

/// Why the system refused to replace the destination, as far as it shows.
fn posixRefusal(dest: Destination) error{ DestinationIsFolder, ReplacementFailed } {
    const stat = dest.parent.statFile(io, dest.leaf, .{ .follow_symlinks = false }) catch return error.ReplacementFailed;
    if (stat.kind == .directory) return error.DestinationIsFolder;
    return error.ReplacementFailed;
}

extern "c" fn realpath([*:0]const u8, ?[*]u8) ?[*:0]u8;
extern "c" fn renameatx_np(c_int, [*:0]const u8, c_int, [*:0]const u8, c_uint) c_int;
extern "c" fn fpathconf(c_int, c_int) c_long;
extern "c" fn fstatfs(c_int, *anyopaque) c_int;

fn macLeafKey(parent: std.posix.fd_t, leaf: [:0]const u8) ![]u8 {
    const sensitive = fpathconf(parent, 11); // Darwin _PC_CASE_SENSITIVE
    if (sensitive < 0) return error.DestinationIdentityUnavailable;
    var ascii = true;
    for (leaf) |byte| ascii = ascii and std.ascii.isAscii(byte);
    if (ascii) {
        const result = try a.dupe(u8, leaf);
        if (sensitive == 0) for (result) |*byte| {
            byte.* = std.ascii.toLower(byte.*);
        };
        return result;
    }

    // APFS/HFS+ look up canonically equivalent Unicode names together.
    var cf = std.DynLib.openZ("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation") catch
        return error.DestinationIdentityUnavailable;
    defer cf.close();
    const Pointer = *anyopaque;
    const create = cf.lookup(*const fn (?Pointer, [*:0]const u8) callconv(.c) ?Pointer, "CFStringCreateWithFileSystemRepresentation") orelse return error.DestinationIdentityUnavailable;
    const mutable = cf.lookup(*const fn (?Pointer, isize, Pointer) callconv(.c) ?Pointer, "CFStringCreateMutableCopy") orelse return error.DestinationIdentityUnavailable;
    const release = cf.lookup(*const fn (Pointer) callconv(.c) void, "CFRelease") orelse return error.DestinationIdentityUnavailable;
    const normalize = cf.lookup(*const fn (Pointer, isize) callconv(.c) void, "CFStringNormalize") orelse return error.DestinationIdentityUnavailable;
    const fold = cf.lookup(*const fn (Pointer, usize, ?Pointer) callconv(.c) void, "CFStringFold") orelse return error.DestinationIdentityUnavailable;
    const read = cf.lookup(*const fn (Pointer, [*]u8, isize, u32) callconv(.c) u8, "CFStringGetCString") orelse return error.DestinationIdentityUnavailable;
    const source = create(null, leaf.ptr) orelse return error.DestinationIdentityUnavailable;
    defer release(source);
    const key = mutable(null, 0, source) orelse return error.OutOfMemory;
    defer release(key);
    if (sensitive == 0) fold(key, 1, null); // kCFCompareCaseInsensitive
    normalize(key, 0); // kCFStringNormalizationFormD
    var bytes: [std.fs.max_path_bytes]u8 = undefined;
    if (read(key, &bytes, bytes.len, 0x08000100) == 0) return error.DestinationIdentityUnavailable; // UTF-8
    return a.dupe(u8, std.mem.sliceTo(&bytes, 0));
}

const share_all = 7;
const win_invalid_handle: w.HANDLE = @ptrFromInt(std.math.maxInt(usize));
extern "kernel32" fn FindFirstFileW([*:0]const u16, *FindData) callconv(.winapi) w.HANDLE;
extern "kernel32" fn FindClose(w.HANDLE) callconv(.winapi) w.BOOL;
extern "kernel32" fn GetFullPathNameW([*:0]const u16, u32, [*]u16, ?*[*]u16) callconv(.winapi) u32;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?w.HANDLE) callconv(.winapi) w.HANDLE;
extern "kernel32" fn GetFileInformationByHandleEx(w.HANDLE, u32, *anyopaque, u32) callconv(.winapi) w.BOOL;
extern "kernel32" fn SetFileInformationByHandle(w.HANDLE, u32, *const anyopaque, u32) callconv(.winapi) w.BOOL;
extern "kernel32" fn GetFinalPathNameByHandleW(w.HANDLE, [*]u16, u32, u32) callconv(.winapi) u32;
extern "kernel32" fn GetVolumeInformationByHandleW(w.HANDLE, ?[*]u16, u32, ?*u32, ?*u32, ?*u32, [*]u16, u32) callconv(.winapi) w.BOOL;
extern "ntdll" fn RtlUpcaseUnicodeChar(u16) callconv(.winapi) u16;

fn windowsCapture(input: []const u8) ![]u8 {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, input);
    defer a.free(wide);
    var buffer: [32768]u16 = undefined;
    const len = GetFullPathNameW(wide.ptr, buffer.len, &buffer, null);
    if (len == 0 or len >= buffer.len) return error.InvalidDestinationPath;
    const normal = try std.unicode.utf16LeToUtf8Alloc(a, buffer[0..len]);
    defer a.free(normal);
    if (std.mem.startsWith(u8, normal, "\\\\")) return std.mem.concat(a, u8, &.{ "\\\\?\\UNC\\", normal[2..] });
    return std.mem.concat(a, u8, &.{ "\\\\?\\", normal });
}

fn windowsOpen(name: []const u8, kind: enum { directory, file, reparse_point }) !w.HANDLE {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, name);
    defer a.free(wide);
    const traverse: u32 = if (kind == .directory) 0x20 else 0;
    const open_reparse_point: u32 = if (kind == .reparse_point) 0x00200000 else 0;
    const handle = CreateFileW(wide.ptr, 0x80 | 0x100000 | traverse, share_all, null, 3, 0x02000000 | open_reparse_point, null);
    if (handle == win_invalid_handle) return switch (w.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        .DIRECTORY => error.NotDir,
        .ACCESS_DENIED => error.AccessDenied,
        .SHARING_VIOLATION => error.DestinationInUse,
        else => error.DestinationIdentityUnavailable,
    };
    return handle;
}

fn windowsFinal(handle: w.HANDLE, flags: u32) !?[]u16 {
    var buffer: [32768]u16 = undefined;
    const len = GetFinalPathNameByHandleW(handle, &buffer, buffer.len, flags);
    if (len == 0 or len >= buffer.len) return null;
    return try a.dupe(u16, buffer[0..len]);
}

const FindData = extern struct {
    attributes: u32,
    times: [3][2]u32,
    size: [2]u32,
    reparse_tag: u32,
    reserved: u32,
    name: [260]u16,
    short_name: [14]u16,
};

/// The full name of a file as its folder lists it. The file is not opened, as
/// Windows refuses to replace an open file. Null for a link, or if the folder
/// cannot be listed.
fn windowsListed(input: []const u8) !?[]u8 {
    const folder = try windowsOpen(path.dirname(input) orelse return null, .directory);
    defer w.CloseHandle(folder);
    const final = try windowsFinal(folder, 0) orelse return null;
    defer a.free(final);
    const parent = try std.unicode.utf16LeToUtf8Alloc(a, final);
    defer a.free(parent);
    const name = try path.join(a, &.{ parent, path.basename(input) });
    defer a.free(name);
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, name);
    defer a.free(wide);
    var found: FindData = undefined;
    const search = FindFirstFileW(wide.ptr, &found);
    if (search == win_invalid_handle) return if (w.GetLastError() == .FILE_NOT_FOUND) error.MissingLeaf else null;
    _ = FindClose(search);
    if (found.attributes & 0x10 != 0) return error.DestinationIsFolder; // FILE_ATTRIBUTE_DIRECTORY
    // Links and junctions have the name-surrogate bit; cloud files do not.
    if (found.attributes & 0x400 != 0 and found.reparse_tag & 0x20000000 != 0) return null;
    const leaf = try std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(&found.name, 0));
    defer a.free(leaf);
    return try path.join(a, &.{ parent, leaf });
}

fn windowsResolveExisting(input: []const u8) !?[]u8 {
    if (try windowsListed(input)) |name| return name;
    // Unlike a missing directory entry, a failed open can mean a dangling link.
    const handle = windowsOpen(input, .file) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer w.CloseHandle(handle);
    // A normalized handle name expands an 8.3 alias and follows reparse points.
    const wide = try windowsFinal(handle, 0) orelse return error.DestinationIdentityUnavailable;
    defer a.free(wide);
    return try std.unicode.utf16LeToUtf8Alloc(a, wide);
}

// Dir.readLink converts the already-prefixed name again, using over 1 MiB
// of caller stack in debug builds. Read the bounded reparse record directly.
fn windowsLinkTarget(name: []const u8) !?[]u8 {
    const handle = windowsOpen(name, .reparse_point) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer w.CloseHandle(handle);
    var buffer: [w.MAXIMUM_REPARSE_DATA_BUFFER_SIZE]u8 align(4) = undefined;
    var status: w.IO_STATUS_BLOCK = undefined;
    if (w.ntdll.NtFsControlFile(handle, null, null, null, &status, .GET_REPARSE_POINT, null, 0, &buffer, buffer.len) != .SUCCESS)
        return error.DestinationIdentityUnavailable;

    const header: *const w.REPARSE_DATA_BUFFER = @ptrCast(&buffer);
    const start = @offsetOf(w.REPARSE_DATA_BUFFER, "DataBuffer");
    if (status.Information > buffer.len or status.Information < start or start + @as(usize, header.ReparseDataLength) > status.Information)
        return error.DestinationIdentityUnavailable;
    const data = buffer[start..][0..header.ReparseDataLength];
    const tag: u32 = @bitCast(header.ReparseTag);
    const symlink = tag == @as(u32, @bitCast(w.IO_REPARSE_TAG.SYMLINK));
    if (!symlink and tag != @as(u32, @bitCast(w.IO_REPARSE_TAG.MOUNT_POINT))) return error.DestinationIdentityUnavailable;
    // Both records start with the same byte offsets and lengths. Only
    // symbolic links have a Flags field before the path buffer.
    const base: usize = if (symlink) @offsetOf(w.SYMBOLIC_LINK_REPARSE_BUFFER, "PathBuffer") else @offsetOf(w.MOUNT_POINT_REPARSE_BUFFER, "PathBuffer");
    if (data.len < base) return error.DestinationIdentityUnavailable;
    const link: *const w.SYMBOLIC_LINK_REPARSE_BUFFER = @ptrCast(data.ptr);
    const offset = base + link.SubstituteNameOffset;
    const len = link.SubstituteNameLength;
    if (offset % 2 != 0 or len % 2 != 0 or len == 0 or offset + len > data.len) return error.DestinationIdentityUnavailable;
    const target: []u16 = @alignCast(std.mem.bytesAsSlice(u16, data[offset..][0..len]));
    if (!symlink or link.Flags & w.SYMLINK_FLAG_RELATIVE == 0) {
        // Preserve the extended drive or UNC path, changing \??\ to \\?\.
        if (!w.hasCommonNtPrefix(u16, target)) return error.DestinationIdentityUnavailable;
        target[1] = '\\';
        const absolute = try std.unicode.utf16LeToUtf8Alloc(a, target);
        errdefer a.free(absolute);
        try validateInput(absolute[4..]);
        return absolute;
    }
    // A relative ".." can traverse different parents through a directory
    // junction. With no target handle to confirm which file Windows means,
    // refuse ambiguous paths before creating anything in either directory.
    const relative = try std.unicode.utf16LeToUtf8Alloc(a, target);
    defer a.free(relative);
    try validateInput(relative);
    if (path.isAbsolute(relative)) return error.DestinationIdentityUnavailable;
    var components = std.mem.tokenizeAny(u8, relative, "/\\");
    while (components.next()) |component| {
        if (!std.mem.eql(u8, component, "..")) continue;
        const final = try windowsFinal(handle, 0) orelse return error.DestinationIdentityUnavailable;
        defer a.free(final);
        const physical = try std.unicode.utf16LeToUtf8Alloc(a, final);
        defer a.free(physical);
        const requested_parent = path.dirname(name) orelse return error.InvalidDestinationPath;
        const physical_parent = path.dirname(physical) orelse return error.InvalidDestinationPath;
        if (!std.mem.eql(u8, requested_parent, physical_parent)) return error.DestinationIdentityUnavailable;
        break;
    }
    // Preserve the caller's directory through a chain of relative links.
    // Strip the extended prefix for drive/share semantics.
    if (!std.mem.startsWith(u8, name, "\\\\?\\")) return error.DestinationIdentityUnavailable;
    const wide = try std.unicode.utf8ToUtf16LeAlloc(a, name);
    defer a.free(wide);
    wide[1] = '?';
    const dos = try w.ntToWin32Namespace(wide, wide);
    const requested = try std.unicode.utf16LeToUtf8Alloc(a, dos);
    defer a.free(requested);
    const parent = path.dirname(requested) orelse return error.InvalidDestinationPath;
    const resolved = try path.resolve(a, &.{ parent, relative });
    defer a.free(resolved);
    return try capture(resolved);
}

fn windowsKey(name: []const u8, sensitive: bool) ![]u8 {
    if (sensitive) return a.dupe(u8, name);
    const wide = try std.unicode.utf8ToUtf16LeAlloc(a, name);
    defer a.free(wide);
    for (wide) |*code| code.* = RtlUpcaseUnicodeChar(code.*);
    return std.unicode.utf16LeToUtf8Alloc(a, wide);
}

fn windowsIdentity(handle: w.HANDLE) !Identity {
    // FileIdInfo is FILE_ID_INFO, including the high 64 bits of the file ID.
    var id: Identity = .{};
    if (!GetFileInformationByHandleEx(handle, 18, &id, @sizeOf(Identity)).toBool()) return switch (w.GetLastError()) {
        .INVALID_FUNCTION, .NOT_SUPPORTED, .INVALID_PARAMETER => error.IdentityUnsupported,
        else => error.DestinationIdentityUnavailable,
    };
    if (std.mem.allEqual(u8, &id.file, 0)) return error.IdentityUnsupported;
    return id;
}

fn windowsParentIdentity(parent: w.HANDLE, canonical: []const u8) !?Identity {
    return windowsIdentity(parent) catch |err| switch (err) {
        error.IdentityUnsupported => blk: {
            // Confirm that lack of a usable ID is a provider property. A
            // broken query on one directory cannot change its key.
            const start: usize = if (std.ascii.startsWithIgnoreCase(canonical, "\\\\?\\UNC\\")) blk2: {
                const server_end = std.mem.indexOfScalarPos(u8, canonical, 8, '\\') orelse return error.DestinationIdentityUnavailable;
                break :blk2 server_end + 1;
            } else 4;
            const root_end = std.mem.indexOfScalarPos(u8, canonical, start, '\\');
            const root = if (root_end) |end| canonical[0 .. end + 1] else canonical;
            const volume = try windowsOpen(root, .directory);
            defer w.CloseHandle(volume);
            _ = windowsIdentity(volume) catch |root_error| switch (root_error) {
                error.IdentityUnsupported => break :blk null,
                else => return root_error,
            };
            return error.DestinationIdentityUnavailable;
        },
        else => return err,
    };
}

const Provider = struct { weak: bool, sensitive: bool };

fn windowsProvider(parent: w.HANDLE, canonical: []const u8) !Provider {
    var fs: [32]u16 = @splat(0);
    var capabilities: u32 = 0;
    if (!GetVolumeInformationByHandleW(parent, null, 0, null, null, &capabilities, &fs, fs.len).toBool())
        return error.DestinationIdentityUnavailable;
    const name = std.mem.sliceTo(&fs, 0);
    // FAT and exFAT have fixed case-insensitive lookup and unsuitable IDs.
    const fat = std.mem.startsWith(u16, name, &.{ 'F', 'A', 'T' }) or std.mem.eql(u16, name, &.{ 'e', 'x', 'F', 'A', 'T' });
    const ntfs = std.mem.eql(u16, name, &.{ 'N', 'T', 'F', 'S' });
    const refs = std.mem.eql(u16, name, &.{ 'R', 'e', 'F', 'S' });
    const remote = std.ascii.startsWithIgnoreCase(canonical, "\\\\?\\UNC\\");
    var flags: u32 = 0;
    // FileCaseSensitiveInfo. Older Windows/providers use their fixed defaults.
    if (!GetFileInformationByHandleEx(parent, 23, &flags, @sizeOf(u32)).toBool()) switch (w.GetLastError()) {
        .INVALID_FUNCTION, .NOT_SUPPORTED, .INVALID_PARAMETER => {
            const case_sensitive_search = 1;
            if (!fat and !ntfs and !refs and capabilities & case_sensitive_search != 0)
                return error.DestinationIdentityUnavailable;
        },
        else => return error.DestinationIdentityUnavailable,
    };
    // Choose the weak mode from provider capabilities, rather than from a
    // transient failure to query an individual directory or file.
    const open_by_file_id = 0x01000000;
    return .{
        .weak = fat or (remote and capabilities & open_by_file_id == 0),
        .sensitive = flags & 1 != 0,
    };
}

fn windowsCreate(dest: Destination, name: []const u8) !File {
    const wide = try std.unicode.utf8ToUtf16LeAlloc(a, name);
    defer a.free(wide);
    var unicode = w.UNICODE_STRING.init(wide);
    const attributes: w.OBJECT.ATTRIBUTES = .{ .RootDirectory = dest.parent.handle, .ObjectName = &unicode };
    var handle: w.HANDLE = undefined;
    var status: w.IO_STATUS_BLOCK = undefined;
    return switch (w.ntdll.NtCreateFile(
        &handle,
        @bitCast(@as(u32, 0xC0110000)), // generic read/write, synchronize and DELETE
        &attributes,
        &status,
        null,
        .{ .NORMAL = true },
        .VALID_FLAGS,
        .CREATE,
        .{ .NON_DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT },
        null,
        0,
    )) {
        .SUCCESS => .{ .handle = handle, .flags = .{ .nonblocking = false } },
        .OBJECT_NAME_COLLISION => error.PathAlreadyExists,
        .ACCESS_DENIED => error.AccessDenied,
        else => error.ReplacementFailed,
    };
}

fn windowsInstall(file: File, dest: Destination, replace: bool) !void {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, dest.leaf);
    defer a.free(wide);
    const RenameInfo = extern struct { flags: u32, root: w.HANDLE, byte_count: u32, filename: [1]u16 };
    const offset = @offsetOf(RenameInfo, "filename");
    const size = @max(@sizeOf(RenameInfo), offset + (wide.len + 1) * @sizeOf(u16));
    const buffer = try a.alignedAlloc(u8, .of(RenameInfo), size);
    defer a.free(buffer);
    @memset(buffer, 0);
    const info: *RenameInfo = @ptrCast(buffer.ptr);
    info.flags = @intFromBool(replace);
    info.root = dest.parent.handle;
    info.byte_count = @intCast(wide.len * @sizeOf(u16));
    @memcpy(buffer[offset..][0..info.byte_count], std.mem.sliceAsBytes(wide[0..wide.len]));
    // Standard sharing semantics: do not set POSIX replacement flags.
    if (SetFileInformationByHandle(file.handle, 22, info, @intCast(size)).toBool()) return;
    switch (w.GetLastError()) {
        .INVALID_PARAMETER => {
            // The Win32 wrapper can reject a RootDirectory-relative name.
            // Use the corresponding anchored NT operation on that provider.
            var iostatus: w.IO_STATUS_BLOCK = undefined;
            var status = w.ntdll.NtSetInformationFile(file.handle, &iostatus, info, @intCast(size), .RenameEx);
            switch (status) {
                .INVALID_PARAMETER, .INVALID_INFO_CLASS, .NOT_SUPPORTED, .NOT_IMPLEMENTED => {
                    status = w.ntdll.NtSetInformationFile(file.handle, &iostatus, info, @intCast(size), .Rename);
                },
                else => {},
            }
            return switch (status) {
                .SUCCESS => {},
                .OBJECT_NAME_COLLISION => error.DestinationExists,
                .SHARING_VIOLATION, .FILE_LOCK_CONFLICT => error.DestinationInUse,
                .ACCESS_DENIED => windowsRefusal(dest, wide),
                .INVALID_PARAMETER, .INVALID_INFO_CLASS, .NOT_SUPPORTED, .NOT_IMPLEMENTED => error.UnsupportedOperation,
                else => error.ReplacementFailed,
            };
        },
        .INVALID_FUNCTION, .NOT_SUPPORTED => {
            if (SetFileInformationByHandle(file.handle, 3, info, @intCast(size)).toBool()) return;
        },
        else => {},
    }
    return switch (w.GetLastError()) {
        .ALREADY_EXISTS, .FILE_EXISTS => error.DestinationExists,
        .SHARING_VIOLATION, .LOCK_VIOLATION => error.DestinationInUse,
        .ACCESS_DENIED => windowsRefusal(dest, wide),
        .INVALID_FUNCTION, .NOT_SUPPORTED, .INVALID_PARAMETER => error.UnsupportedOperation,
        else => error.ReplacementFailed,
    };
}

fn windowsRefusal(dest: Destination, leaf: []const u16) !void {
    if (try windowsDestinationOpen(dest)) return error.DestinationInUse;
    // statFile's Windows path conversion exceeds a 1 MiB Debug caller stack.
    // Query the same parent and UTF-16 leaf used for the failed rename.
    var name = w.UNICODE_STRING.init(leaf);
    var info: w.FILE.BASIC_INFORMATION = undefined;
    if (w.ntdll.NtQueryAttributesFile(&.{ .RootDirectory = dest.parent.handle, .ObjectName = &name }, &info) != .SUCCESS)
        return error.ReplacementFailed;
    if (info.FileAttributes.DIRECTORY) return error.DestinationIsFolder;
    if (info.FileAttributes.READONLY) return error.DestinationReadOnly;
    return error.ReplacementFailed;
}

fn windowsDestinationOpen(dest: Destination) !bool {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, dest.absolute);
    defer a.free(wide);
    const handle = CreateFileW(wide.ptr, 0x10000, 0, null, 3, 0x00200000, null);
    if (handle == win_invalid_handle) return w.GetLastError() == .SHARING_VIOLATION;
    w.CloseHandle(handle);
    return false;
}
