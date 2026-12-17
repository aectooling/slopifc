//! Hybrid attach (M5 PR 5): an edit owner over an already-open eager reader's
//! exact retained source, for Python `File.edit()` and .NET
//! `IfcModel.BeginEditing()`. The record store indexes the eager reader's bytes
//! in place and never re-reads its path. The eager reader stays readable and
//! keeps describing the opening snapshot after attachment and commits.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const IfcFile = @import("parser/ifc_file.zig").IfcFile;
const character_decoder = @import("parser/character_decoder.zig");
const Owner = session.Owner;
const Error = abi.Error;
const Status = abi.Status;
const Cancellation = session.Cancellation;
const a = session.a;

/// `attach`. Bits 26 (M7 C3) and 27 (M5-2c) precede it; 28 is element data.
pub const feature_attach: u64 = 1 << 29;

/// The eager reader's lease. `release` runs exactly once, after the edit store
/// stops borrowing the eager source (the owner's final release), and only when
/// attach returned OK. The caller keeps the eager handle open until then.
pub const AttachOptions = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(AttachOptions),
    reserved: u64 = 0,
    release: ?*const fn (?*anyopaque) callconv(.c) void = null,
    context: ?*anyopaque = null,
};

/// The exact opening bytes of an eager reader, borrowed where it retains
/// them. A reader that copied and BOM-stripped its input (open from bytes)
/// gets one owned copy with the BOM restored, so the digest, the saved
/// prefix and the encoding match an edit open of the same bytes.
fn retained(owner: *Owner, file: *const IfcFile, token: ?*Cancellation) !struct { bytes: []u8, borrowed: bool } {
    if (file.source_owned.len != 0) return .{ .bytes = file.source_owned, .borrowed = true };
    if (file.encoding != .utf8) return .{ .bytes = file.source, .borrowed = true };
    const bom = character_decoder.utf8_bom;
    const allocator = owner.budget.allocator();
    const total = std.math.add(usize, file.source.len, bom.len) catch return error.ResourceLimit;
    if (total > std.math.maxInt(u32)) return error.ResourceLimit;
    const bytes = try allocator.alloc(u8, total);
    errdefer allocator.free(bytes);
    @memcpy(bytes[0..bom.len], bom);
    var offset: usize = 0;
    while (offset < file.source.len) {
        try Cancellation.check(token);
        const end = offset + @min(session.max_chunk, file.source.len - offset);
        @memcpy(bytes[bom.len + offset .. bom.len + end], file.source[offset..end]);
        offset = end;
    }
    return .{ .bytes = bytes, .borrowed = false };
}

fn attachOwner(file: *const IfcFile, lease: AttachOptions, input: ?*const abi.Options) !*Owner {
    const options = try abi.readOptions(input, 0, true, false);
    try Cancellation.check(options.cancellation);
    // The eager reader must hold its source; a reader backed by another
    // store (no owned bytes) cannot be attached.
    if (!file.owns_source) return error.InvalidArgument;
    if (file.source_owned.len > std.math.maxInt(u32) or file.source.len > std.math.maxInt(u32)) return error.ResourceLimit;
    const owner = try Owner.create(options.memory_cap_bytes);
    errdefer a.destroy(owner);
    const source = try retained(owner, file, options.cancellation);
    try owner.loadSource(source.bytes, source.borrowed, options.cancellation);
    owner.attach_release = lease.release;
    owner.attach_context = lease.context;
    return owner;
}

/// Attach an edit owner to `eager`, an open eager reader handle of this same
/// library (`SlopIfcNativeFile` or the Python core's file). Failure leaves the
/// eager reader unchanged and never calls the lease's release.
pub export fn slopifc_native_edit_attach(eager: ?*const anyopaque, lease: ?*const AttachOptions, options: ?*const abi.Options, out: ?*?*Owner, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const file: *const IfcFile = @ptrCast(@alignCast(eager orelse return abi.fail(err_out, error.InvalidArgument, .{})));
    const settings: AttachOptions = if (lease) |l| l.* else .{};
    if (settings.abi_version != 1 or settings.descriptor_size < @sizeOf(AttachOptions) or settings.reserved != 0) return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = attachOwner(file, settings, options) catch |err| return abi.fail(err_out, err, .{});
    return .ok;
}
