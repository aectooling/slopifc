//! Hybrid attach (M5 PR 5): an edit owner over an open reader's source, for
//! Python `File.edit()` and .NET `IfcModel.BeginEditing()`. The edit store
//! indexes the reader's bytes in place and never re-reads its path. The reader
//! stays readable and keeps describing the opening snapshot after attachment
//! and commits.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const records = @import("parser/record_store.zig");
const NativeFile = @import("native_file.zig").NativeFile;
const Owner = session.Owner;
const Error = abi.Error;
const Status = abi.Status;
const Cancellation = session.Cancellation;
const a = session.a;

/// `attach`. Bits 26 (M7 C3) and 27 (M5-2c) precede it; 28 is element data.
pub const feature_attach: u64 = 1 << 29;

/// The reader's lease. `release` runs exactly once, after the edit store
/// stops borrowing the reader's source (the owner's final release), and only when
/// attach returned OK. The caller keeps the reader open until then.
pub const AttachOptions = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(AttachOptions),
    reserved: u64 = 0,
    release: ?*const fn (?*anyopaque) callconv(.c) void = null,
    context: ?*anyopaque = null,
};

fn attachOwner(file: *const NativeFile, lease: AttachOptions, input: ?*const abi.Options, detail: *records.OpenErrorDetail) !*Owner {
    const options = try abi.readOptions(input, 0, true);
    try Cancellation.check(options.cancellation);
    const owner = try Owner.create(options.memory_cap_bytes);
    errdefer a.destroy(owner);
    // The bytes as opened, with any BOM, so the digest, the saved prefix and
    // the encoding match an edit open of the same bytes.
    try owner.loadSourceWithDetail(file.store.owned, true, options.cancellation, detail);
    owner.attach_release = lease.release;
    owner.attach_context = lease.context;
    return owner;
}

/// Attach an edit owner to `reader`, an open reader handle of this same
/// library (`SlopIfcNativeFile` or the Python core's file). Failure leaves the
/// reader unchanged and never calls the lease's release.
pub export fn slopifc_native_edit_attach(reader: ?*const anyopaque, lease: ?*const AttachOptions, options: ?*const abi.Options, out: ?*?*Owner, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const file: *const NativeFile = @ptrCast(@alignCast(reader orelse return abi.fail(err_out, error.InvalidArgument, .{})));
    const settings: AttachOptions = if (lease) |l| l.* else .{};
    if (settings.abi_version != 1 or settings.descriptor_size < @sizeOf(AttachOptions) or settings.reserved != 0) return abi.fail(err_out, error.InvalidArgument, .{});
    var detail: records.OpenErrorDetail = .{};
    target.* = attachOwner(file, settings, options, &detail) catch |err| return abi.fail(err_out, err, .{
        .detail_message = detail.slice(),
        .code_override = abi.openParseCode(err),
    });
    return .ok;
}
