//! zig build 1-build    builds and runs one step; the others are 2-read, 3-change and 4-draw
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.graph.host;
    const library = b.path("../../zig-out"); // the result of `zig build native` in the root of the repository
    const c = b.addTranslateC(.{ .root_source_file = b.path("../../include/slopifc_native.h"), .target = target, .optimize = .debug });
    const slopifc = b.createModule(.{
        .root_source_file = b.path("slopifc.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = c.createModule() }},
    });
    slopifc.addLibraryPath(library.path(b, "lib"));
    slopifc.addRPath(library.path(b, "lib"));
    slopifc.linkSystemLibrary("slopifc_native", .{});

    for ([_][]const u8{ "1-build", "2-read", "3-change", "4-draw" }) |step| {
        const program = b.addExecutable(.{ .name = step, .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("{s}.zig", .{step})),
            .target = target,
            .imports = &.{.{ .name = "slopifc", .module = slopifc }},
        }) });
        const run = b.addRunArtifact(program);
        run.step.dependOn(&b.addInstallArtifact(program, .{}).step);
        // Windows looks for the library next to the program.
        if (target.result.os.tag == .windows) run.step.dependOn(&b.addInstallBinFile(library.path(b, "bin/slopifc_native.dll"), "slopifc_native.dll").step);
        b.step(step, "Build and run").dependOn(&run.step);
    }
}
