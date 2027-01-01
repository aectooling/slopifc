// slopifc build — slopifc CLI, tests, Python/WASM C ABI libs.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const global_optimize_explicit =
        b.user_input_options.get("optimize") != null or b.graph.release_mode != .off;
    const wasm_optimize = b.option(
        std.lang.Optimize,
        "wasm-optimize",
        "Optimize the WebAssembly library (default: fast)",
    ) orelse if (global_optimize_explicit) optimize else .fast;

    // slopifc core library
    const lib_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/slopifc/root.zig"),
    });
    lib_mod.link_libc = true;
    const slopifc_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "slopifc",
        .root_module = lib_mod,
    });
    b.installArtifact(slopifc_lib);

    // slopifc CLI
    const exe_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/cli/main.zig"),
    });
    // The CLI sees the public root plus the native edit adapter (cli_api.zig),
    // so `edit`, `create` and `session` call the same Zig functions as the C ABI.
    const cli_api_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/slopifc/cli_api.zig"),
    });
    cli_api_mod.link_libc = true;
    exe_mod.addImport("slopifc", cli_api_mod);
    exe_mod.link_libc = true;

    const exe = b.addExecutable(.{
        .name = "slopifc",
        .root_module = exe_mod,
    });
    exe.root_module.linkLibrary(slopifc_lib);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run slopifc");
    run_step.dependOn(&run_cmd.step);

    // Resolve Python only for this optional, source-checkout-only step.
    const corpus = std.Build.Step.Run.create(b, "compare IFC geometry, timing and memory");
    corpus.addFileArg(b.findProgramLazy(.{ .names = &.{ "python", "python3" } }));
    corpus.addFileArg(b.path("bench/corpus/corpus.py"));
    corpus.addArgs(&.{ "check", "--candidate" });
    corpus.addArtifactArg2(exe, .{ .make_absolute = true });
    corpus.addPassthruArgs();
    corpus.has_side_effects = true;
    b.step("corpus-check", "Compare with an earlier CLI (-- BEFORE OUT [options])").dependOn(&corpus.step);

    // tests
    const test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/slopifc/test.zig"),
    });
    test_mod.link_libc = true;
    test_mod.linkLibrary(slopifc_lib);
    const lib_tests = b.addTest(.{
        .name = "slopifc-tests",
        .root_module = test_mod,
    });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);

    const cli_tests = b.addTest(.{
        .name = "slopifc-cli-tests",
        .root_module = exe_mod,
    });
    test_step.dependOn(&b.addRunArtifact(cli_tests).step);

    // Exercise the actual executable, including its process exit status and
    // paths relative to a separate working directory.
    const cli_process_tests = b.addExecutable(.{
        .name = "slopifc-cli-process-tests",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .root_source_file = b.path("src/cli/cli_process_test.zig"),
        }),
    });
    const cli_process_run = b.addRunArtifact(cli_process_tests);
    cli_process_run.addArtifactArg2(exe, .{ .make_absolute = true });
    // This fixture ships with the Zig package; testdata/ is LFS-backed and is
    // deliberately excluded from build.zig.zon's package paths.
    cli_process_run.addFileArg2(b.path("src/slopifc/testing/geometry.ifc.txt"), .{ .make_absolute = true });
    cli_process_run.addFileArg2(b.path("src/slopifc/edit/fixtures/merge-target.ifc.txt"), .{ .make_absolute = true });
    cli_process_run.addFileArg2(b.path("src/slopifc/edit/fixtures/merge-donor.ifc.txt"), .{ .make_absolute = true });
    _ = cli_process_run.addOutputDirectoryArg2("cli-process-test", .{ .make_absolute = true });
    test_step.dependOn(&cli_process_run.step);
    b.step("cli-process-test", "Test CLI process boundaries").dependOn(&cli_process_run.step);

    const api_contract_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/slopifc/testing/downstream_root_api.zig"),
    });
    api_contract_mod.addImport("slopifc", lib_mod);
    api_contract_mod.link_libc = true;
    const api_contract_tests = b.addTest(.{
        .name = "slopifc-root-api-contract",
        .root_module = api_contract_mod,
    });
    test_step.dependOn(&b.addRunArtifact(api_contract_tests).step);

    // The full suite includes 64-bit-only native ABI code, so wasm32 coverage
    // comes from this focused root. The step compiles it for wasm32-wasi into
    // zig-out/test; run that binary with a WASI runtime such as wasmtime.
    // CI runs the binary with a pinned Wasmtime release (pure-build.yml).
    // Node 22's WASI segfaults part-way through it on Linux and Windows.
    const wasm32_tests = b.addTest(.{
        .name = "skip-tally-wasm32-tests",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }),
            .optimize = optimize,
            .root_source_file = b.path("src/slopifc/test_wasm32.zig"),
        }),
    });
    const wasm32_install = b.addInstallArtifact(wasm32_tests, .{ .dest_dir = .{ .override = .{ .custom = "test" } } });
    b.step("test-wasm32", "Compile the wasm32-wasi skip-tally tests to zig-out/test").dependOn(&wasm32_install.step);

    const native_mod = b.createModule(.{ .target = target, .optimize = optimize, .root_source_file = b.path("src/slopifc/native_abi.zig") });
    native_mod.link_libc = true;
    const native_lib = b.addLibrary(.{ .linkage = .dynamic, .name = "slopifc_native", .root_module = native_mod });
    const native_install = b.addInstallArtifact(native_lib, .{});
    b.step("native", "Build the public native library").dependOn(&native_install.step);
    // The core suite belongs to `test`. Without filters Zig also discovers
    // every imported parser/geometry test here, repeating it in each RID job.
    // Keep all public/shared ABI tests, including allocation failure ownership
    // and the layout assertions in native_abi/native_geometry.
    const native_tests = b.addTest(.{
        .name = "native-abi-tests",
        .root_module = native_mod,
        .filters = &.{ "native_abi.test.", "native_file.test.", "native_concurrency_test.test.", "geometry_abi.test.", "geometry_batch_abi.test.", "c_abi.test.", "native_edit_tests.test.", "native_edit_create_tests.test.", "native_edit_list_tests.test.", "native_edit_compare_tests.test.", "native_edit_ledger.test.", "native_edit_validate_tests.test.", "native_geometry.test.", "semantic.native.test.", "semantic.table_abi.test.", "analytic.native.test.", "native_clash.test.", "native_edit_bim.test.", "native_edit_ids.test." },
    });
    b.step("native-test", "Test the public native ABI").dependOn(&b.addRunArtifact(native_tests).step);

    // The same C interface as a static library for a program that is itself
    // compiled to WebAssembly, such as slopifc-authoring in a browser.
    const native_wasm_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "slopifc_native",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }),
            .optimize = .fast,
            .root_source_file = b.path("src/slopifc/native_abi.zig"),
            .link_libc = true,
            .single_threaded = true,
            .strip = true,
        }),
    });
    const native_wasm_install = b.addInstallFile(native_wasm_lib.getEmittedBin(), "wasm/slopifc_native.wasm.a");
    b.step("native-wasm", "Build the public native interface as a static wasm32-wasi library").dependOn(&native_wasm_install.step);

    // Python ctypes shared library (parser and native geometry)
    const py_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/slopifc/c_abi.zig"),
    });
    py_mod.link_libc = true;
    const py_lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "_slopifc_core",
        .root_module = py_mod,
    });

    const py_library_name = b.fmt("_slopifc_core{s}", .{target.result.os.tag.dynamicLibSuffix()});
    const py_install_lib = b.addInstallFile(
        py_lib.getEmittedBin(),
        b.fmt("lib/{s}", .{py_library_name}),
    );
    const py_update_source = b.addUpdateSourceFiles();
    py_update_source.addCopyFileToSource(
        py_lib.getEmittedBin(),
        b.fmt("packages/python/src/slopifc/{s}", .{py_library_name}),
    );

    const py_step = b.step("python", "Build the Python ctypes shared library for local development");
    py_step.dependOn(&py_install_lib.step);
    py_step.dependOn(&py_update_source.step);

    // Python release build (fast for distribution)
    const py_release_mod = b.createModule(.{
        .target = target,
        .optimize = .fast,
        .root_source_file = b.path("src/slopifc/c_abi.zig"),
    });
    py_release_mod.link_libc = true;
    const py_release_lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "_slopifc_core",
        .root_module = py_release_mod,
    });

    const py_release_install_lib = b.addInstallFile(
        py_release_lib.getEmittedBin(),
        b.fmt("lib/{s}", .{py_library_name}),
    );

    const py_release_step = b.step("python-release", "Build the Python ctypes shared library for a wheel");
    py_release_step.dependOn(&py_release_install_lib.step);

    // Browser WASM ABI (PIC required by wasm-ld)
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const wasm_mod = b.createModule(.{
        .target = wasm_target,
        .optimize = wasm_optimize,
        .root_source_file = b.path("src/slopifc/wasm_abi.zig"),
    });
    const cold_wasm_optimize: std.lang.Optimize = if (wasm_optimize == .fast) .small else wasm_optimize;
    // Cold export serializers run once per user-triggered conversion. Compile
    // them for size while keeping the reader, parser, and render pipeline at
    // full speed.
    if (wasm_optimize == .fast) {
        const serializers_mod = b.createModule(.{
            .target = wasm_target,
            .optimize = cold_wasm_optimize,
            .root_source_file = b.path("src/slopifc/serializers/serializers.zig"),
            .pic = true,
            .single_threaded = true,
        });
        serializers_mod.addImport("host.zig", wasm_mod);
        for ([_][]const u8{ "serializers/serializers.zig", "../serializers/serializers.zig" }) |path|
            wasm_mod.addImport(path, serializers_mod);

        // Cold mutation, save, validation, and incremental-refresh modules run
        // only on user-triggered edits. Compile them for size while keeping
        // the read/parse/render pipeline at full speed.
        const cold_edit_files = [_][]const u8{
            "breps.zig",
            "checks.zig",
            "delete_check.zig",
            "delete_index.zig",
            "diff.zig",
            "live_outputs.zig",
            "live_validation.zig",
            "merge.zig",
            "properties.zig",
            "read_view.zig",
            "refresh.zig",
            "role_index.zig",
            "safe_delete.zig",
            "scoped_geometry.zig",
            "swept_solids.zig",
            "transform.zig",
            "writer.zig",
        };
        for (cold_edit_files) |name| {
            const cold = b.createModule(.{
                .target = wasm_target,
                .optimize = cold_wasm_optimize,
                .root_source_file = b.path(b.fmt("src/slopifc/edit/{s}", .{name})),
                .pic = true,
                .single_threaded = true,
            });
            cold.addImport("cold_host.zig", wasm_mod);
            wasm_mod.addImport(name, cold);
            wasm_mod.addImport(b.fmt("../{s}", .{name}), cold);
            wasm_mod.addImport(b.fmt("edit/{s}", .{name}), cold);
            wasm_mod.addImport(b.fmt("../edit/{s}", .{name}), cold);
        }

        // Cold validation and georeferencing helpers.
        const cold_root_files = [_][]const u8{
            "georeferencing.zig",
            "validation_preflight.zig",
            "validator.zig",
        };
        for (cold_root_files) |name| {
            const cold = b.createModule(.{
                .target = wasm_target,
                .optimize = cold_wasm_optimize,
                .root_source_file = b.path(b.fmt("src/slopifc/{s}", .{name})),
                .pic = true,
                .single_threaded = true,
            });
            cold.addImport("cold_host.zig", wasm_mod);
            wasm_mod.addImport(name, cold);
            wasm_mod.addImport(b.fmt("../{s}", .{name}), cold);
        }

        // Share types with the ABI but compile the producers of rare solids for
        // size. Booleans and openings compute as much as ordinary geometry, so
        // poly_csg.zig stays at full speed with it.
        for ([_][]const u8{ "tapered_extrude.zig", "csg_primitives.zig" }) |name| {
            const cold = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/slopifc/geom/{s}", .{name})),
                .target = wasm_target,
                .optimize = .small,
                .pic = true,
                .single_threaded = true,
            });
            cold.addImport("geom.zig", wasm_mod);
            wasm_mod.addImport(name, cold);
        }
    }
    // Interactive authoring runs once per command. Optimize that module for
    // download size while keeping the reader and render pipeline at full speed.
    const bim_mod = b.createModule(.{
        .target = wasm_target,
        .optimize = cold_wasm_optimize,
        .root_source_file = b.path("src/slopifc/edit/bim_request.zig"),
    });
    bim_mod.pic = true;
    bim_mod.single_threaded = true;
    // Resolve the same imports used by native and standalone builds while
    // keeping all Graph, Value and overlay types in the reader's module.
    bim_mod.addImport("bim_host.zig", wasm_mod);
    wasm_mod.addImport("../edit/bim_request.zig", bim_mod);
    wasm_mod.addImport("edit/bim_request.zig", bim_mod);
    // The tagged edit-value codec shares the BIM optimization level and
    // the schema/parser types used by the rest of the model.
    const value_mod = b.createModule(.{
        .target = wasm_target,
        .optimize = bim_mod.optimize,
        .root_source_file = b.path("src/slopifc/edit/value.zig"),
    });
    value_mod.pic = true;
    value_mod.single_threaded = true;
    value_mod.addImport("bim_host.zig", wasm_mod);
    for ([_][]const u8{ "value.zig", "../edit/value.zig", "edit/value.zig" }) |path|
        wasm_mod.addImport(path, value_mod);
    wasm_mod.pic = true;
    wasm_mod.single_threaded = true;
    // packages/wasm loads this as a dylink.0 shared module (__memory_base,
    // __stack_pointer imports), so it stays a dynamic library. Zig 0.17.1 links
    // it with `wasm-ld --shared` but not `--experimental-pic`, so LLD warns
    // "creating shared libraries, with -shared, is not yet stable". Zig shows
    // that stderr as `error: warning(link)` under a "failure" node although the
    // step succeeds: the build summary and exit status are authoritative. Zig
    // has no linker-flag passthrough to silence it here; real link errors still
    // fail the build.
    // M7 C1b: Compare (the C1a engine and its worker exports) compiles as a
    // separate object, so the read path's LLVM module is unchanged: no
    // read-path helper gains a caller from the engine. It reaches the model
    // through exported bridge functions (src/slopifc/wasm/compare_bridge.zig).
    const compare_mod = b.createModule(.{
        .target = wasm_target,
        .optimize = cold_wasm_optimize,
        .root_source_file = b.path("src/slopifc/compare_wasm_root.zig"),
    });
    compare_mod.pic = true;
    compare_mod.single_threaded = true;
    const compare_obj = b.addObject(.{ .name = "slopifc-compare", .root_module = compare_mod });
    wasm_mod.addObject(compare_obj);
    const wasm_lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "slopifc",
        .root_module = wasm_mod,
    });
    const wasm_install = b.addInstallFile(wasm_lib.getEmittedBin(), "wasm/slopifc.wasm");
    const wasm_step = b.step(
        "wasm",
        "Build the wasm32 shared library (slopifc.wasm; fast by default)",
    );
    wasm_step.dependOn(&wasm_install.step);
}
