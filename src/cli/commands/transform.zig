const std = @import("std");
const Context = @import("../context.zig").Context;
const ne = @import("slopifc").native_edit;
const abi = ne.abi;
const adapter = ne.transform;
const session = ne.session;

const Operation = enum { extract, strip, merge };

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn open(path: []const u8, ctx: Context) !*session.Owner {
    var owner: ?*session.Owner = null;
    const status = abi.slopifc_native_edit_open_path(path.ptr, path.len, null, &owner, null);
    if (status != .ok) {
        try ctx.err.print("cannot open {s}: {s}\n", .{ path, @tagName(status) });
        return if (status == .io_error) error.IoError else error.ParseFailed;
    }
    return owner.?;
}

fn addID(a: std.mem.Allocator, list: *std.ArrayList(u64), value: []const u8) !void {
    const id = std.fmt.parseInt(u64, value, 10) catch return error.InvalidOptions;
    if (id == 0) return error.InvalidOptions;
    try list.append(a, id);
}

pub fn run(ctx: Context, iter: *std.process.Args.Iterator, operation: Operation) !void {
    runInner(ctx, iter, operation) catch |err| {
        if (err == error.InvalidOptions or err == error.MissingArg or err == error.UnexpectedArg)
            try ctx.err.print("usage: zigcconvert {s} {s} (--output OUT.ifc | --dry-run)\n", .{ @tagName(operation), switch (operation) {
                .extract => "INPUT.ifc [--product ID]... [--spatial-branch ID]...",
                .strip => "INPUT.ifc [--geometry] [--properties]",
                .merge => "TARGET.ifc DONOR.ifc [--join-spaces-and-zones] [--regenerate-donor-conflicts --entropy HEX]",
            } });
        return err;
    };
}

fn runInner(ctx: Context, iter: *std.process.Args.Iterator, operation: Operation) !void {
    var input: ?[]const u8 = null;
    var donor: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var dry_run = false;
    var flags: adapter.core.Request.Strip = .{};
    var merge: adapter.merge.Request = .{};
    var products: std.ArrayList(u64) = .empty;
    defer products.deinit(ctx.allocator);
    var branches: std.ArrayList(u64) = .empty;
    defer branches.deinit(ctx.allocator);
    var options = true;
    while (iter.next()) |arg| {
        if (options and eql(arg, "--")) {
            options = false;
        } else if (options and eql(arg, "--output") and output == null) {
            output = iter.next() orelse return error.MissingArg;
        } else if (options and eql(arg, "--dry-run") and !dry_run) {
            dry_run = true;
        } else if (options and operation == .extract and eql(arg, "--product")) {
            try addID(ctx.allocator, &products, iter.next() orelse return error.MissingArg);
        } else if (options and operation == .extract and eql(arg, "--spatial-branch")) {
            try addID(ctx.allocator, &branches, iter.next() orelse return error.MissingArg);
        } else if (options and operation == .strip and eql(arg, "--geometry")) {
            flags.geometry = true;
        } else if (options and operation == .strip and eql(arg, "--properties")) {
            flags.properties = true;
        } else if (options and operation == .merge and eql(arg, "--join-spaces-and-zones")) {
            merge.join_spaces_and_zones = true;
        } else if (options and operation == .merge and eql(arg, "--regenerate-donor-conflicts")) {
            merge.regenerate_donor_conflicts = true;
        } else if (options and operation == .merge and eql(arg, "--entropy") and merge.entropy == null) {
            var bytes: [16]u8 = undefined;
            const hex = iter.next() orelse return error.MissingArg;
            if (hex.len != 32) return error.InvalidOptions;
            _ = std.fmt.hexToBytes(&bytes, hex) catch return error.InvalidOptions;
            merge.entropy = bytes;
        } else if (options and std.mem.startsWith(u8, arg, "-")) {
            return error.UnexpectedArg;
        } else if (input == null) {
            input = arg;
        } else if (operation == .merge and donor == null) {
            donor = arg;
        } else return error.UnexpectedArg;
    }
    if (input == null or (operation == .merge and donor == null) or (output == null and !dry_run)) return error.MissingArg;
    if ((dry_run and output != null) or (merge.entropy != null and !merge.regenerate_donor_conflicts)) return error.InvalidOptions;
    if (operation == .strip and !flags.geometry and !flags.properties) return error.InvalidOptions;
    if (operation == .extract and products.items.len == 0 and branches.items.len == 0) return error.InvalidOptions;

    const owner = try open(input.?, ctx);
    defer owner.release();
    const donor_owner = if (donor) |path| try open(path, ctx) else null;
    defer if (donor_owner) |model| model.release();
    const primary: session.PinRequest = .{ .current = .{ .owner = owner } };
    const other: ?session.PinRequest = if (donor_owner) |model| .{ .current = .{ .owner = model } } else null;
    const request: adapter.Request = switch (operation) {
        .extract => .{ .single = .{ .extract = .{ .products = products.items, .spatial_branches = branches.items } } },
        .strip => .{ .single = .{ .strip = flags } },
        .merge => .{ .merge = merge },
    };
    var plan = try createPlan(ctx, operation, primary, other, request);
    defer plan.deinit();
    const refused = plan.conflict() != null;
    if (refused or dry_run) {
        const out = if (refused) ctx.err else ctx.out;
        try plan.report(out, 0, 64);
        try out.writeByte('\n');
        if (refused) return error.EditRefused;
        return;
    }
    const receipt = adapter.publish(ctx.allocator, &plan, primary, other, output.?, session.default_chunk) catch |err| {
        try ctx.err.print("{s}: {s}\n", .{ @tagName(operation), @errorName(err) });
        return error.NotInstalled;
    };
    try std.json.Stringify.value(.{
        .input = receipt.input,
        .donor = receipt.donor,
        .policy = receipt.policy,
        .summary = plan.summary(),
        .emitted_bytes = receipt.emitted_bytes,
        .digest_algorithm = adapter.core.Result.digest_algorithm,
        .digest = std.fmt.bytesToHex(receipt.digest, .lower),
    }, .{ .emit_nonportable_numbers_as_strings = true }, ctx.out);
    try ctx.out.writeByte('\n');
}

pub fn createPlan(ctx: Context, operation: Operation, primary: session.PinRequest, other: ?session.PinRequest, request: adapter.Request) !adapter.Plan {
    return adapter.createPlan(ctx.allocator, primary, other, request, null) catch |err| {
        try ctx.err.print("{s}: {s}\n", .{ @tagName(operation), @errorName(err) });
        return err;
    };
}
