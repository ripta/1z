const std = @import("std");

/// The shared-library installs that FFI test cases dlopen. Each case waits for them.
var case_library_installs: []const *std.Build.Step = &.{};

const version = @import("build.zig.zon").version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_case_timeout_secs = b.option(u32, "test-case-timeout", "Per-test timeout in seconds") orelse 10;
    const test_filter = b.option([]const u8, "test-filter", "Comma-separated substring filter for test names");
    const verbose_test_reporting = envFlagIsSet(b, "VERBOSE");
    const slow_test_threshold_ms: u64 = 1000;

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    root_module.addCSourceFile(.{ .file = b.path("ext/toy/toy.c"), .flags = &.{} });
    root_module.addIncludePath(b.path("ext/toy"));
    root_module.linkSystemLibrary("ffi", .{});
    addFfiIncludePath(b, root_module, target);
    addIrSources(b, root_module);

    // Set version as a build option
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    options.addOption(u32, "test_case_timeout_secs", test_case_timeout_secs);
    options.addOption(bool, "verbose_test_reporting", verbose_test_reporting);
    options.addOption(u64, "slow_test_threshold_ms", slow_test_threshold_ms);
    root_module.addOptions("build_options", options);

    // zig-out/bin/1z
    const exe = b.addExecutable(.{
        .name = "1z",
        .root_module = root_module,
    });
    const install_exe = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_exe.step);

    // zig-out/bin/1z-lsp
    const lsp_module = b.createModule(.{
        .root_source_file = b.path("src/lsp_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    lsp_module.addCSourceFile(.{ .file = b.path("ext/toy/toy.c"), .flags = &.{} });
    lsp_module.addIncludePath(b.path("ext/toy"));
    lsp_module.linkSystemLibrary("ffi", .{});
    addFfiIncludePath(b, lsp_module, target);
    addIrSources(b, lsp_module);
    lsp_module.addOptions("build_options", options);

    const lsp_exe = b.addExecutable(.{
        .name = "1z-lsp",
        .root_module = lsp_module,
    });
    const install_lsp = b.addInstallArtifact(lsp_exe, .{});
    b.getInstallStep().dependOn(&install_lsp.step);

    // zig-out/clib/lib1z.a (static library)
    // Installed to clib/ instead of lib/ because zig-out/lib is symlinked
    // to the stdlib directory.
    const capi_static_module = b.createModule(.{
        .root_source_file = b.path("src/capi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    capi_static_module.addCSourceFile(.{ .file = b.path("ext/toy/toy.c"), .flags = &.{} });
    capi_static_module.addIncludePath(b.path("ext/toy"));
    capi_static_module.linkSystemLibrary("ffi", .{});
    addFfiIncludePath(b, capi_static_module, target);
    addIrSources(b, capi_static_module);
    capi_static_module.addOptions("build_options", options);

    const static_lib = b.addLibrary(.{
        .name = "1z",
        .root_module = capi_static_module,
        .linkage = .static,
    });
    const install_static = b.addInstallArtifact(static_lib, .{
        .dest_dir = .{ .override = .{ .custom = "clib" } },
    });
    b.getInstallStep().dependOn(&install_static.step);

    // zig-out/clib/lib1z.dylib (shared library)
    const capi_shared_module = b.createModule(.{
        .root_source_file = b.path("src/capi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    capi_shared_module.addCSourceFile(.{ .file = b.path("ext/toy/toy.c"), .flags = &.{} });
    capi_shared_module.addIncludePath(b.path("ext/toy"));
    capi_shared_module.linkSystemLibrary("ffi", .{});
    addFfiIncludePath(b, capi_shared_module, target);
    addIrSources(b, capi_shared_module);
    capi_shared_module.addOptions("build_options", options);

    const shared_lib = b.addLibrary(.{
        .name = "1z",
        .root_module = capi_shared_module,
        .linkage = .dynamic,
    });
    const install_shared = b.addInstallArtifact(shared_lib, .{
        .dest_dir = .{ .override = .{ .custom = "clib" } },
    });
    b.getInstallStep().dependOn(&install_shared.step);

    // zig-out/lib -> lib/
    //
    // TODO(ripta): A bit hacky, but otherwise the stdlib path has to be
    //              specified manually on every invocation.
    const symlink_step = b.addSystemCommand(&.{ "ln", "-sfn" });
    symlink_step.addDirectoryArg(b.path("lib"));
    symlink_step.addArg(b.fmt("{s}/lib", .{b.install_path}));
    symlink_step.step.dependOn(&install_exe.step);
    b.getInstallStep().dependOn(&symlink_step.step);

    // zig-out/docs
    const docs = b.addInstallDirectory(.{
        .source_dir = exe.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });

    const docs_step = b.step("docs", "Install documentation");
    docs_step.dependOn(&docs.step);

    // zig build run
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the 1z interpreter");
    run_step.dependOn(&run_cmd.step);

    const helper_module = b.createModule(.{
        .root_source_file = b.path("src/test_case_helper.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const test_case_helper = b.addExecutable(.{
        .name = "test-case-helper",
        .root_module = helper_module,
    });

    // Unit tests
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_module.addCSourceFile(.{ .file = b.path("ext/toy/toy.c"), .flags = &.{} });
    test_module.addIncludePath(b.path("ext/toy"));
    test_module.linkSystemLibrary("ffi", .{});
    addFfiIncludePath(b, test_module, target);
    addIrSources(b, test_module);
    test_module.addOptions("build_options", options);

    const lib_unit_tests = b.addTest(.{
        .root_module = test_module,
        .test_runner = .{
            .path = b.path("src/unit_test_runner.zig"),
            .mode = .simple,
        },
    });
    const run_lib_unit_tests = b.addRunArtifact(lib_unit_tests);
    restoreHostDeveloperDir(b, run_lib_unit_tests);
    run_lib_unit_tests.setName("unit tests");

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_unit_tests.step);

    // Shared library build for dynamic FFI tests
    const toy_shared_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    toy_shared_module.addCSourceFile(.{ .file = b.path("ext/toy/toy.c"), .flags = &.{} });
    toy_shared_module.addIncludePath(b.path("ext/toy"));
    const toy_shared = b.addLibrary(.{
        .name = "toy",
        .root_module = toy_shared_module,
        .linkage = .dynamic,
    });
    const install_toy_shared = b.addInstallArtifact(toy_shared, .{
        .dest_dir = .{ .override = .{ .custom = "ext" } },
    });

    const has_diff: bool = (b.findProgram(&.{"diff"}, &.{}) catch null) != null;

    // Open the test directory once for both integration test steps
    var test_dir = b.build_root.handle.openDir("tests/integration", .{ .iterate = true }) catch |err| {
        std.debug.print("Warning: Could not open tests/integration: {}\n", .{err});
        return;
    };
    defer test_dir.close();

    // Collect test metadata so we can iterate it multiple times
    const test_entries = collectTestEntries(b, &test_dir) catch return;

    // Integration tests
    const integration_test_step = b.step("integration-test", "Run integration tests");
    integration_test_step.dependOn(&install_toy_shared.step);
    var integration_status_files = std.ArrayListUnmanaged(std.Build.LazyPath){};

    // Update golden files step
    const update_golden_step = b.step("update-golden", "Update golden files for integration tests");
    var update_files = b.addUpdateSourceFiles();

    case_library_installs = b.allocator.dupe(*std.Build.Step, &.{ &install_toy_shared.step }) catch @panic("OOM");
    addIntegrationTests(b, exe, test_case_helper, integration_test_step, &update_files, &integration_status_files, test_entries, has_diff, false, test_case_timeout_secs, verbose_test_reporting, slow_test_threshold_ms, test_filter);
    if (verbose_test_reporting) addVerboseSummary(b, test_case_helper, integration_test_step, "integration", integration_status_files.items);

    update_golden_step.dependOn(&update_files.step);

    // XXX(ripta): icky hack to validate that no golden files contain "FAIL", since
    //             I seem to keep missing them when reviewing test diffs.
    const validate_golden = b.addSystemCommand(&.{
        "sh", "-c",
        \\if grep -l 'FAIL' tests/integration/*.stdout.golden 2>/dev/null; then
        \\  echo ""
        \\  echo "ERROR: Golden files contain FAIL - fix the failing tests before updating golden files"
        \\  exit 1
        \\fi
    });
    validate_golden.step.dependOn(&update_files.step);
    update_golden_step.dependOn(&validate_golden.step);

    // Eager compilation integration tests: same exe with --compile=eager
    const eager_test_step = b.step("eager-integration-test", "Run integration tests with eager compilation");
    eager_test_step.dependOn(&install_exe.step);
    eager_test_step.dependOn(&install_toy_shared.step);
    var eager_status_files = std.ArrayListUnmanaged(std.Build.LazyPath){};

    addIntegrationTests(b, exe, test_case_helper, eager_test_step, null, &eager_status_files, test_entries, has_diff, true, test_case_timeout_secs, verbose_test_reporting, slow_test_threshold_ms, test_filter);
    if (verbose_test_reporting) addVerboseSummary(b, test_case_helper, eager_test_step, "eager integration", eager_status_files.items);

    // Formatter tests
    const fmt_test_step = b.step("fmt-test", "Run formatter tests");
    const update_fmt_golden_step = b.step("update-fmt-golden", "Update golden files for formatter tests");
    var update_fmt_files = b.addUpdateSourceFiles();
    var fmt_status_files = std.ArrayListUnmanaged(std.Build.LazyPath){};

    // Dynamically discover and run all .txt files in tests/formatting/
    var fmt_test_dir = b.build_root.handle.openDir("tests/formatting", .{ .iterate = true }) catch |err| {
        std.debug.print("Warning: Could not open tests/formatting: {}\n", .{err});
        return;
    };
    defer fmt_test_dir.close();

    var fmt_iter = fmt_test_dir.iterate();
    var fmt_total_count: usize = 0;
    var fmt_matched_count: usize = 0;
    while (fmt_iter.next() catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".txt")) continue;
        fmt_total_count += 1;

        const name_without_ext = entry.name[0 .. entry.name.len - 4];
        if (test_filter) |filter| {
            if (!matchesFilter(name_without_ext, filter)) continue;
        }
        fmt_matched_count += 1;
        const input_path = b.fmt("tests/formatting/{s}", .{entry.name});
        const golden_path = b.fmt("tests/formatting/{s}.golden", .{name_without_ext});

        // Formatter test: run formatter and compare against golden file
        const fmt_label = b.fmt("fmt: {s}", .{name_without_ext});
        const fmt_run = addWrappedCommand(
            b,
            test_case_helper,
            fmt_label,
            test_case_timeout_secs,
            verbose_test_reporting,
            slow_test_threshold_ms,
            null,
            &fmt_status_files,
            &.{},
        );
        fmt_run.addArtifactArg(exe);
        fmt_run.addArg("fmt");
        fmt_run.addArg("--stdout");
        fmt_run.addFileArg(b.path(input_path));
        fmt_run.setName(fmt_label);

        // Try to read golden file for comparison
        var has_fmt_golden = false;
        var fmt_golden_content: []const u8 = "";
        if (fmt_test_dir.openFile(b.fmt("{s}.golden", .{name_without_ext}), .{})) |file| {
            defer file.close();
            fmt_golden_content = file.readToEndAlloc(b.allocator, 1024 * 1024) catch "";
            has_fmt_golden = true;
            fmt_run.addFileInput(b.path(golden_path));
        } else |_| {
            std.debug.print("Warning: No golden file for {s}\n", .{entry.name});
        }

        fmt_run.expectStdErrEqual("");
        fmt_run.expectExitCode(0);

        if (has_diff and has_fmt_golden) {
            const captured_fmt_stdout = fmt_run.captureStdOut();
            const fmt_diff = b.addSystemCommand(&.{
                "sh", "-c",
                b.fmt(
                    "diff -u -L 'expected: {s}' -L 'actual: {s}' -- \"$1\" \"$2\" >&2",
                    .{ golden_path, input_path },
                ),
                "sh",
            });
            fmt_diff.addFileArg(b.path(golden_path));
            fmt_diff.addFileArg(captured_fmt_stdout);
            fmt_test_step.dependOn(&fmt_diff.step);
        } else {
            if (has_fmt_golden) {
                fmt_run.expectStdOutEqual(fmt_golden_content);
            }
            fmt_test_step.dependOn(&fmt_run.step);
        }

        // Update golden: capture stdout and write to .golden file
        const update_fmt_run = b.addRunArtifact(exe);
        update_fmt_run.addArg("fmt");
        update_fmt_run.addArg("--stdout");
        update_fmt_run.addFileArg(b.path(input_path));
        update_fmt_files.addCopyFileToSource(update_fmt_run.captureStdOut(), golden_path);
    }

    if (test_filter) |filter| {
        const fmt_summary_cmd = b.addSystemCommand(&.{ "echo", b.fmt("Filter active: {d}/{d} fmt tests match '{s}'", .{ fmt_matched_count, fmt_total_count, filter }) });
        fmt_test_step.dependOn(&fmt_summary_cmd.step);
    }

    update_fmt_golden_step.dependOn(&update_fmt_files.step);
    if (verbose_test_reporting) addVerboseSummary(b, test_case_helper, fmt_test_step, "fmt", fmt_status_files.items);

    // AOT build integration tests
    const aot_test_step = b.step("aot-test", "Run AOT build integration tests");
    aot_test_step.dependOn(b.getInstallStep());
    var aot_status_files = std.ArrayListUnmanaged(std.Build.LazyPath){};

    const update_aot_golden_step = b.step("update-aot-golden", "Update AOT test golden files");
    var update_aot_files = b.addUpdateSourceFiles();

    {
        var aot_dir = b.build_root.handle.openDir("tests/aot", .{ .iterate = true }) catch |err| {
            std.debug.print("Warning: Could not open tests/aot: {}\n", .{err});
            return;
        };
        defer aot_dir.close();

        const aot_entries = collectAotTestEntries(b, &aot_dir) catch return;
        addAotTests(b, exe, test_case_helper, aot_test_step, &update_aot_files, &aot_status_files, aot_entries, has_diff, test_case_timeout_secs, verbose_test_reporting, slow_test_threshold_ms, test_filter);
    }

    update_aot_golden_step.dependOn(&update_aot_files.step);
    if (verbose_test_reporting) addVerboseSummary(b, test_case_helper, aot_test_step, "aot", aot_status_files.items);

    // LSP server tests
    const lsp_test_step = b.step("lsp-test", "Run LSP server tests");
    lsp_test_step.dependOn(&install_lsp.step);
    var lsp_status_files = std.ArrayListUnmanaged(std.Build.LazyPath){};

    const update_lsp_golden_step = b.step("update-lsp-golden", "Update LSP test golden files");
    var update_lsp_files = b.addUpdateSourceFiles();

    {
        var lsp_dir = b.build_root.handle.openDir("tests/lsp", .{ .iterate = true }) catch |err| {
            std.debug.print("Warning: Could not open tests/lsp: {}\n", .{err});
            return;
        };
        defer lsp_dir.close();

        const lsp_entries = collectLspTestEntries(b, &lsp_dir) catch return;
        addLspTests(b, lsp_exe, test_case_helper, lsp_test_step, &update_lsp_files, &lsp_status_files, lsp_entries, has_diff, test_case_timeout_secs, verbose_test_reporting, slow_test_threshold_ms, test_filter);
    }

    update_lsp_golden_step.dependOn(&update_lsp_files.step);
    if (verbose_test_reporting) addVerboseSummary(b, test_case_helper, lsp_test_step, "lsp", lsp_status_files.items);
}

/// Give `run` the host's real `DEVELOPER_DIR`, for a step whose program shells out to the toolchain.
///
/// Zig picks a macOS SDK by matching the running OS and offers no override, so the Makefile hands
/// it a `DEVELOPER_DIR` that xcrun rejects. Zig's own compile steps need that, and it has to be on
/// zig's command line, because the build runner links before this file ever runs.
///
/// Everything the build then runs inherits the same rejected path and finds no SDK at all.
/// `ONEZ_HOST_DEVELOPER_DIR` carries the real one past the override, for the spawned steps alone.
fn restoreHostDeveloperDir(b: *std.Build, run: *std.Build.Step.Run) void {
    const host = b.graph.env_map.get("ONEZ_HOST_DEVELOPER_DIR") orelse return;
    if (host.len == 0) return;
    run.setEnvironmentVariable("DEVELOPER_DIR", host);
}

/// The macOS SDK the build reads headers and stub libraries out of.
///
/// `ONEZ_MACOS_SDK` names it outright. Zig picks an SDK by matching the running OS and offers no
/// override, and on a host whose newest SDK it cannot consume the only way through is to stop
/// asking and name one. Unset, this falls back to whatever Zig would have chosen.
fn macosSdk(b: *std.Build, target: std.Build.ResolvedTarget) ?[]const u8 {
    if (b.graph.env_map.get("ONEZ_MACOS_SDK")) |pinned| {
        if (pinned.len > 0) return pinned;
    }
    return std.zig.system.darwin.getSdk(b.allocator, &target.result);
}

fn addFfiIncludePath(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    // @cInclude("ffi.h") needs an extra include path on macOS where the
    // SDK places ffi.h under <sysroot>/usr/include/ffi/.  On Linux the
    // header is already in the default multiarch search path.
    if (!target.result.os.tag.isDarwin()) return;

    const sdk = macosSdk(b, target) orelse return;
    module.addSystemIncludePath(.{
        .cwd_relative = b.fmt("{s}/usr/include/ffi", .{sdk}),
    });

    // The link needs the SDK's stub directory named too. A build that pins the SDK is one where
    // Zig found none of its own, so nothing else puts libffi on the search path.
    module.addLibraryPath(.{
        .cwd_relative = b.fmt("{s}/usr/lib", .{sdk}),
    });
}

const TestEntry = struct {
    const StdioExpectMode = enum {
        diff_capture,
        direct_expect,
    };

    const Metadata = struct {
        stdio_expect: StdioExpectMode = .diff_capture,
        serial: bool = false,
        direct_run: bool = false,
    };

    name_without_ext: []const u8,
    file_path: []const u8,
    stdout_golden_path: []const u8,
    args_path: []const u8,
    args_lines: ?[]const u8,
    has_args: bool,
    stdin_path: []const u8,
    has_stdin: bool,
    stdin_content: []const u8,
    flags_path: []const u8,
    flags_lines: ?[]const u8,
    has_flags: bool,
    exitcode_path: []const u8,
    has_exitcode: bool,
    expected_exit_code: ?u8,
    env_path: []const u8,
    has_env: bool,
    env_lines: ?[]const u8,
    show_stack: bool,
    has_stderr_golden: bool,
    stderr_golden_path: []const u8,
    stderr_content: []const u8,
    has_stdout_golden: bool,
    stdout_content: []const u8,
    stdio_expect_mode: StdioExpectMode,
    serial: bool,
    direct_run: bool,
};

fn collectTestEntries(b: *std.Build, test_dir: *std.fs.Dir) ![]const TestEntry {
    var entries: std.ArrayListUnmanaged(TestEntry) = .{};

    var iter = test_dir.iterate();
    while (iter.next() catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".1z")) continue;

        const name_without_ext = b.dupe(entry.name[0 .. entry.name.len - 3]);
        const file_path = b.fmt("tests/integration/{s}", .{entry.name});
        const stdout_golden_path = b.fmt("tests/integration/{s}.stdout.golden", .{name_without_ext});
        const zon_path = b.fmt("tests/integration/{s}.zon", .{name_without_ext});

        const args_path = b.fmt("tests/integration/{s}.args", .{name_without_ext});
        var args_lines: ?[]const u8 = null;
        var has_args = false;
        if (test_dir.openFile(b.fmt("{s}.args", .{name_without_ext}), .{})) |file| {
            defer file.close();
            args_lines = file.readToEndAlloc(b.allocator, 1024 * 1024) catch null;
            has_args = true;
        } else |_| {}

        const stdin_path = b.fmt("tests/integration/{s}.stdin", .{name_without_ext});
        var has_stdin = false;
        var stdin_content: []const u8 = "";
        if (test_dir.openFile(b.fmt("{s}.stdin", .{name_without_ext}), .{})) |file| {
            defer file.close();
            stdin_content = file.readToEndAlloc(b.allocator, 1024 * 1024) catch "";
            if (stdin_content.len > 0) {
                has_stdin = true;
            }
        } else |_| {}

        const flags_path = b.fmt("tests/integration/{s}.flags", .{name_without_ext});
        var flags_lines: ?[]const u8 = null;
        var has_flags = false;
        if (test_dir.openFile(b.fmt("{s}.flags", .{name_without_ext}), .{})) |file| {
            defer file.close();
            flags_lines = file.readToEndAlloc(b.allocator, 1024 * 1024) catch null;
            has_flags = true;
        } else |_| {}

        const exitcode_path = b.fmt("tests/integration/{s}.exitcode", .{name_without_ext});
        var has_exitcode = false;
        var expected_exit_code: ?u8 = null;
        if (test_dir.openFile(b.fmt("{s}.exitcode", .{name_without_ext}), .{})) |file| {
            defer file.close();
            has_exitcode = true;
            const code_str = file.readToEndAlloc(b.allocator, 64) catch "";
            const trimmed_code = std.mem.trim(u8, code_str, " \t\r\n");
            if (trimmed_code.len > 0) {
                expected_exit_code = std.fmt.parseInt(u8, trimmed_code, 10) catch null;
            }
        } else |_| {}

        const env_path = b.fmt("tests/integration/{s}.env", .{name_without_ext});
        var has_env = false;
        var env_lines: ?[]const u8 = null;
        if (test_dir.openFile(b.fmt("{s}.env", .{name_without_ext}), .{})) |file| {
            defer file.close();
            env_lines = file.readToEndAlloc(b.allocator, 1024 * 1024) catch null;
            has_env = true;
        } else |_| {}

        var show_stack = true;
        if (flags_lines) |fl| {
            var flag_check = std.mem.splitScalar(u8, fl, '\n');
            while (flag_check.next()) |flag| {
                const trimmed = std.mem.trim(u8, flag, " \t\r");
                if (std.mem.eql(u8, trimmed, "--no-show-stack")) {
                    show_stack = false;
                }
            }
        }

        var has_stderr_golden = false;
        const stderr_golden_name = b.fmt("{s}.stderr.golden", .{name_without_ext});
        const stderr_golden_path = b.fmt("tests/integration/{s}", .{stderr_golden_name});
        var stderr_content: []const u8 = "";
        if (test_dir.openFile(stderr_golden_name, .{})) |file| {
            defer file.close();
            stderr_content = file.readToEndAlloc(b.allocator, 1024 * 1024) catch "";
            has_stderr_golden = true;
        } else |_| {}

        var has_stdout_golden = false;
        var stdout_content: []const u8 = "";
        if (test_dir.openFile(b.fmt("{s}.stdout.golden", .{name_without_ext}), .{})) |file| {
            defer file.close();
            stdout_content = file.readToEndAlloc(b.allocator, 1024 * 1024) catch "";
            has_stdout_golden = true;
        } else |_| {}

        var stdio_expect_mode: TestEntry.StdioExpectMode = .diff_capture;
        var serial = false;
        var direct_run = false;
        if (test_dir.openFile(b.fmt("{s}.zon", .{name_without_ext}), .{})) |file| {
            defer file.close();
            const zon_content = file.readToEndAlloc(b.allocator, 4096) catch return error.OutOfMemory;
            const zon_content_z = b.allocator.dupeZ(u8, zon_content) catch return error.OutOfMemory;
            var diag: std.zon.parse.Diagnostics = .{};
            defer diag.deinit(b.allocator);

            const metadata = std.zon.parse.fromSlice(TestEntry.Metadata, b.allocator, zon_content_z, &diag, .{}) catch |err| {
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ParseZon => {
                        std.debug.print("Error parsing {s}\n", .{zon_path});
                        var stderr_buffer: [4096]u8 = undefined;
                        var stderr_writer = std.fs.File.stderr().writer(&stderr_buffer);
                        diag.format(&stderr_writer.interface) catch {};
                        stderr_writer.interface.flush() catch {};
                        return err;
                    },
                }
            };
            stdio_expect_mode = metadata.stdio_expect;
            serial = metadata.serial;
            direct_run = metadata.direct_run;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        entries.append(b.allocator, .{
            .name_without_ext = name_without_ext,
            .file_path = file_path,
            .stdout_golden_path = stdout_golden_path,
            .args_path = args_path,
            .args_lines = args_lines,
            .has_args = has_args,
            .stdin_path = stdin_path,
            .has_stdin = has_stdin,
            .stdin_content = stdin_content,
            .flags_path = flags_path,
            .flags_lines = flags_lines,
            .has_flags = has_flags,
            .exitcode_path = exitcode_path,
            .has_exitcode = has_exitcode,
            .expected_exit_code = expected_exit_code,
            .env_path = env_path,
            .has_env = has_env,
            .env_lines = env_lines,
            .show_stack = show_stack,
            .has_stderr_golden = has_stderr_golden,
            .stderr_golden_path = stderr_golden_path,
            .stderr_content = stderr_content,
            .has_stdout_golden = has_stdout_golden,
            .stdout_content = stdout_content,
            .stdio_expect_mode = stdio_expect_mode,
            .serial = serial,
            .direct_run = direct_run,
        }) catch return error.OutOfMemory;
    }

    return entries.items;
}

fn matchesFilter(name: []const u8, filter: []const u8) bool {
    var iter = std.mem.splitScalar(u8, filter, ',');
    while (iter.next()) |pattern| {
        const trimmed = std.mem.trim(u8, pattern, " \t");
        if (trimmed.len == 0) continue;
        if (std.mem.indexOf(u8, name, trimmed) != null) return true;
    }
    return false;
}

fn hasExcludedJitFlag(flags_lines: ?[]const u8) bool {
    const fl = flags_lines orelse return false;
    var flag_iter = std.mem.splitScalar(u8, fl, '\n');
    while (flag_iter.next()) |flag| {
        const trimmed = std.mem.trim(u8, flag, " \t\r");
        if (std.mem.eql(u8, trimmed, "--check") or
            std.mem.eql(u8, trimmed, "--debug") or
            std.mem.eql(u8, trimmed, "--no-jit") or
            std.mem.startsWith(u8, trimmed, "--trace-") or
            std.mem.startsWith(u8, trimmed, "--break=") or
            std.mem.startsWith(u8, trimmed, "--dump-scope="))
        {
            return true;
        }
    }
    return false;
}

fn hasTestTimeoutFlag(flags_lines: ?[]const u8) bool {
    const fl = flags_lines orelse return false;
    var flag_iter = std.mem.splitScalar(u8, fl, '\n');
    while (flag_iter.next()) |flag| {
        const trimmed = std.mem.trim(u8, flag, " \t\r");
        if (std.mem.eql(u8, trimmed, "--test-timeout") or std.mem.startsWith(u8, trimmed, "--test-timeout=")) {
            return true;
        }
    }
    return false;
}

fn testTimeoutSeconds(flags_lines: ?[]const u8) ?u32 {
    const fl = flags_lines orelse return null;
    var flag_iter = std.mem.splitScalar(u8, fl, '\n');
    while (flag_iter.next()) |flag| {
        const trimmed = std.mem.trim(u8, flag, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "--test-timeout=")) {
            return std.fmt.parseInt(u32, trimmed["--test-timeout=".len..], 10) catch null;
        }
    }
    return null;
}

fn envFlagIsSet(b: *std.Build, name: []const u8) bool {
    const value = b.graph.env_map.get(name) orelse return false;
    return value.len != 0 and !std.mem.eql(u8, value, "0");
}

fn addWrappedCommand(
    b: *std.Build,
    helper: *std.Build.Step.Compile,
    label: []const u8,
    timeout_secs: u32,
    print_slow: bool,
    slow_ms: u64,
    stdin_file: ?std.Build.LazyPath,
    status_files: *std.ArrayListUnmanaged(std.Build.LazyPath),
    extra_inputs: []const std.Build.LazyPath,
) *std.Build.Step.Run {
    const run = std.Build.Step.Run.create(b, label);
    run.addArtifactArg(helper);
    run.addArg("run");
    run.addArg("--label");
    run.addArg(label);
    run.addArg("--timeout-secs");
    run.addArg(b.fmt("{d}", .{timeout_secs}));
    run.addArg("--slow-ms");
    run.addArg(b.fmt("{d}", .{slow_ms}));
    if (print_slow) {
        run.addArg("--print-slow");
    }
    run.addArg("--status-file");
    const status_file = run.addOutputFileArg(b.fmt("status_{d}.tsv", .{status_files.items.len}));
    status_files.append(b.allocator, status_file) catch @panic("OOM");
    if (stdin_file) |file| {
        run.addArg("--stdin-file");
        run.addFileArg(file);
    }
    run.addArg("--");
    for (extra_inputs) |input| run.addFileInput(input);
    run.setName(label);
    restoreHostDeveloperDir(b, run);
    return run;
}

fn addVerboseSummary(
    b: *std.Build,
    helper: *std.Build.Step.Compile,
    test_step: *std.Build.Step,
    suite_name: []const u8,
    status_files: []const std.Build.LazyPath,
) void {
    if (status_files.len == 0) return;
    const summary = std.Build.Step.Run.create(b, b.fmt("{s} summary", .{suite_name}));
    summary.addArtifactArg(helper);
    summary.addArg("summarize");
    for (status_files) |status_file| {
        summary.addFileArg(status_file);
    }
    test_step.dependOn(&summary.step);
}

fn addIntegrationTests(
    b: *std.Build,
    artifact: *std.Build.Step.Compile,
    helper: *std.Build.Step.Compile,
    test_step: *std.Build.Step,
    update_files: ?**std.Build.Step.UpdateSourceFiles,
    status_files: *std.ArrayListUnmanaged(std.Build.LazyPath),
    test_entries: []const TestEntry,
    has_diff: bool,
    jit_mode: bool,
    timeout_secs: u32,
    verbose_test_reporting: bool,
    slow_test_threshold_ms: u64,
    test_filter: ?[]const u8,
) void {
    var previous_serial_test_run: ?*std.Build.Step = null;
    var matched_count: usize = 0;
    var previous_serial_update_run: ?*std.Build.Step = null;

    for (test_entries) |te| {
        if (test_filter) |filter| {
            if (!matchesFilter(te.name_without_ext, filter)) continue;
        }
        if (jit_mode and hasExcludedJitFlag(te.flags_lines)) continue;
        matched_count += 1;

        const label = if (jit_mode)
            b.fmt("eager integration: {s}", .{te.name_without_ext})
        else
            b.fmt("integration: {s}", .{te.name_without_ext});
        const effective_timeout_secs = testTimeoutSeconds(te.flags_lines) orelse timeout_secs;
        const wrapper_timeout_secs = effective_timeout_secs +| 1;
        const test_run = if (te.direct_run)
            b.addRunArtifact(artifact)
        else
            addWrappedCommand(
                b,
                helper,
                label,
                wrapper_timeout_secs,
                verbose_test_reporting,
                slow_test_threshold_ms,
                if (te.has_stdin) b.path(te.stdin_path) else null,
                status_files,
                &.{artifact.getEmittedBin()},
            );
        if (!te.direct_run) {
            test_run.addArtifactArg(artifact);
        } else if (te.has_stdin) {
            test_run.setStdIn(.{ .bytes = te.stdin_content });
        }
        test_run.setName(label);

        // FFI cases dlopen the shared libraries under zig-out/ext, so each case waits for their
        // installs. A dependency on the whole test step would not order the cases after them.
        for (case_library_installs) |install| test_run.step.dependOn(install);
        if (te.serial) {
            if (previous_serial_test_run) |prev| {
                test_run.step.dependOn(prev);
            }
            previous_serial_test_run = &test_run.step;
        }
        if (te.show_stack) {
            test_run.addArg("--show-stack");
        }
        test_run.addArg(b.fmt("--stdlib-path={s}/lib", .{b.build_root.path orelse "."}));
        if (jit_mode) {
            test_run.addArg("--compile=eager");
        }
        if (!hasTestTimeoutFlag(te.flags_lines)) {
            test_run.addArg(b.fmt("--test-timeout={d}", .{timeout_secs}));
        }
        if (te.flags_lines) |fl| {
            var flag_iter = std.mem.splitScalar(u8, fl, '\n');
            while (flag_iter.next()) |flag| {
                const trimmed_flag = std.mem.trim(u8, flag, " \t\r");
                if (trimmed_flag.len > 0 and !std.mem.eql(u8, trimmed_flag, "--no-show-stack") and !std.mem.eql(u8, trimmed_flag, "--no-jit")) {
                    test_run.addArg(trimmed_flag);
                }
            }
        }
        if (te.env_lines) |el| {
            var env_iter = std.mem.splitScalar(u8, el, '\n');
            while (env_iter.next()) |line| {
                const trimmed_line = std.mem.trim(u8, line, " \t\r");
                if (trimmed_line.len == 0) continue;
                if (std.mem.indexOfScalar(u8, trimmed_line, '=')) |eq_pos| {
                    const key = trimmed_line[0..eq_pos];
                    const value = trimmed_line[eq_pos + 1 ..];
                    test_run.setEnvironmentVariable(key, value);
                }
            }
        }
        test_run.addFileArg(b.path(te.file_path));
        if (te.args_lines) |al| {
            var arg_iter = std.mem.splitScalar(u8, al, '\n');
            while (arg_iter.next()) |arg| {
                const trimmed_arg = std.mem.trimRight(u8, arg, "\r");
                if (trimmed_arg.len > 0) {
                    test_run.addArg(trimmed_arg);
                }
            }
        }

        // Library file dependencies (recursive)
        {
            var lib_dir = b.build_root.handle.openDir("lib", .{ .iterate = true }) catch |err| {
                std.debug.print("Warning: Could not open lib/: {}\n", .{err});
                return;
            };
            defer lib_dir.close();
            var walker = lib_dir.walk(b.allocator) catch |err| {
                std.debug.print("Warning: Could not walk lib/: {}\n", .{err});
                return;
            };
            defer walker.deinit();
            while (walker.next() catch null) |entry| {
                if (entry.kind != .file) continue;
                if (!std.mem.endsWith(u8, entry.path, ".1z")) continue;
                test_run.addFileInput(b.path(b.fmt("lib/{s}", .{entry.path})));
            }
        }
        {
            var examples_dir = b.build_root.handle.openDir("examples", .{ .iterate = true }) catch |err| {
                std.debug.print("Warning: Could not open examples/: {}\n", .{err});
                return;
            };
            defer examples_dir.close();
            var walker = examples_dir.walk(b.allocator) catch |err| {
                std.debug.print("Warning: Could not walk examples/: {}\n", .{err});
                return;
            };
            defer walker.deinit();
            while (walker.next() catch null) |entry| {
                if (entry.kind != .file) continue;
                if (!std.mem.endsWith(u8, entry.path, ".1z")) continue;
                test_run.addFileInput(b.path(b.fmt("examples/{s}", .{entry.path})));
            }
        }
        test_run.addFileInput(b.path("src/prelude.1z"));
        if (te.has_args) test_run.addFileInput(b.path(te.args_path));
        if (te.has_stdin) test_run.addFileInput(b.path(te.stdin_path));
        if (te.has_flags) test_run.addFileInput(b.path(te.flags_path));
        if (te.has_exitcode) test_run.addFileInput(b.path(te.exitcode_path));
        if (te.has_env) test_run.addFileInput(b.path(te.env_path));

        if (te.has_stderr_golden) {
            test_run.addFileInput(b.path(te.stderr_golden_path));
        }
        if (te.has_stdout_golden) {
            test_run.addFileInput(b.path(te.stdout_golden_path));
        }

        test_run.expectExitCode(te.expected_exit_code orelse if (te.has_stderr_golden) 1 else 0);

        if (has_diff and te.stdio_expect_mode == .diff_capture) {
            const captured_stdout = test_run.captureStdOut();
            const stdout_diff = b.addSystemCommand(&.{
                "sh", "-c",
                b.fmt(
                    "diff -u -L 'expected: {s}' -L 'actual: {s}' -- \"$1\" \"$2\" >&2",
                    .{ if (te.has_stdout_golden) te.stdout_golden_path else "(empty)", te.file_path },
                ),
                "sh",
            });
            if (te.has_stdout_golden) {
                stdout_diff.addFileArg(b.path(te.stdout_golden_path));
            } else {
                stdout_diff.addArg("/dev/null");
            }
            stdout_diff.addFileArg(captured_stdout);

            const captured_stderr = test_run.captureStdErr();
            const stderr_diff = b.addSystemCommand(&.{
                "sh", "-c",
                b.fmt(
                    "diff -u -L 'expected: {s}' -L 'actual: {s}' -- \"$1\" \"$2\" >&2",
                    .{ if (te.has_stderr_golden) te.stderr_golden_path else "(empty)", te.file_path },
                ),
                "sh",
            });
            if (te.has_stderr_golden) {
                stderr_diff.addFileArg(b.path(te.stderr_golden_path));
            } else {
                stderr_diff.addArg("/dev/null");
            }
            stderr_diff.addFileArg(captured_stderr);

            test_step.dependOn(&stdout_diff.step);
            test_step.dependOn(&stderr_diff.step);
        } else {
            if (te.has_stdout_golden) {
                test_run.expectStdOutEqual(te.stdout_content);
            } else {
                test_run.expectStdOutEqual("");
            }
            if (te.has_stderr_golden) {
                test_run.expectStdErrEqual(te.stderr_content);
            } else {
                test_run.expectStdErrEqual("");
            }
            test_step.dependOn(&test_run.step);
        }

        // Update golden (only for non-JIT mode)
        if (update_files) |uf_ptr| {
            const update_label = b.fmt("update-golden: {s}", .{te.name_without_ext});
            const update_timeout_secs = effective_timeout_secs +| 1;
            const update_run = std.Build.Step.Run.create(b, update_label);
            update_run.addArtifactArg(helper);
            update_run.addArg("run");
            update_run.addArg("--label");
            update_run.addArg(update_label);
            update_run.addArg("--timeout-secs");
            update_run.addArg(b.fmt("{d}", .{update_timeout_secs}));
            update_run.addArg("--slow-ms");
            update_run.addArg(b.fmt("{d}", .{slow_test_threshold_ms}));
            update_run.addArg("--print-slow");
            update_run.addArg("--status-file");
            update_run.addArg(b.fmt("/tmp/1z-update-golden-{s}.status.tsv", .{te.name_without_ext}));
            if (te.serial) {
                if (previous_serial_update_run) |prev| {
                    update_run.step.dependOn(prev);
                }
                previous_serial_update_run = &update_run.step;
            }
            if (te.has_stdin) {
                update_run.addArg("--stdin-file");
                update_run.addFileArg(b.path(te.stdin_path));
            }
            update_run.addArg("--");
            update_run.addFileInput(artifact.getEmittedBin());
            update_run.addArtifactArg(artifact);
            if (te.show_stack) {
                update_run.addArg("--show-stack");
            }
            update_run.addArg(b.fmt("--stdlib-path={s}/lib", .{b.build_root.path orelse "."}));
            if (!hasTestTimeoutFlag(te.flags_lines)) {
                update_run.addArg(b.fmt("--test-timeout={d}", .{timeout_secs}));
            }
            if (te.flags_lines) |fl| {
                var flag_iter2 = std.mem.splitScalar(u8, fl, '\n');
                while (flag_iter2.next()) |flag| {
                    const trimmed_flag = std.mem.trim(u8, flag, " \t\r");
                    if (trimmed_flag.len > 0 and !std.mem.eql(u8, trimmed_flag, "--no-show-stack") and !std.mem.eql(u8, trimmed_flag, "--no-jit")) {
                        update_run.addArg(trimmed_flag);
                    }
                }
            }
            if (te.env_lines) |el| {
                var env_iter2 = std.mem.splitScalar(u8, el, '\n');
                while (env_iter2.next()) |line| {
                    const trimmed_line = std.mem.trim(u8, line, " \t\r");
                    if (trimmed_line.len == 0) continue;
                    if (std.mem.indexOfScalar(u8, trimmed_line, '=')) |eq_pos| {
                        const key = trimmed_line[0..eq_pos];
                        const value = trimmed_line[eq_pos + 1 ..];
                        update_run.setEnvironmentVariable(key, value);
                    }
                }
            }
            update_run.addFileArg(b.path(te.file_path));
            if (te.args_lines) |al| {
                var arg_iter2 = std.mem.splitScalar(u8, al, '\n');
                while (arg_iter2.next()) |arg| {
                    const trimmed_arg = std.mem.trimRight(u8, arg, "\r");
                    if (trimmed_arg.len > 0) {
                        update_run.addArg(trimmed_arg);
                    }
                }
            }
            // Library file dependencies (recursive)
            {
                var lib_dir2 = b.build_root.handle.openDir("lib", .{ .iterate = true }) catch |err| {
                    std.debug.print("Warning: Could not open lib/: {}\n", .{err});
                    return;
                };
                defer lib_dir2.close();
                var walker2 = lib_dir2.walk(b.allocator) catch |err| {
                    std.debug.print("Warning: Could not walk lib/: {}\n", .{err});
                    return;
                };
                defer walker2.deinit();
                while (walker2.next() catch null) |entry| {
                    if (entry.kind != .file) continue;
                    if (!std.mem.endsWith(u8, entry.path, ".1z")) continue;
                    update_run.addFileInput(b.path(b.fmt("lib/{s}", .{entry.path})));
                }
            }
            update_run.addFileInput(b.path("src/prelude.1z"));
            if (te.has_args) update_run.addFileInput(b.path(te.args_path));
            if (te.has_stdin) update_run.addFileInput(b.path(te.stdin_path));
            if (te.has_flags) update_run.addFileInput(b.path(te.flags_path));
            if (te.has_exitcode) update_run.addFileInput(b.path(te.exitcode_path));
            if (te.has_env) update_run.addFileInput(b.path(te.env_path));
            uf_ptr.*.addCopyFileToSource(update_run.captureStdOut(), te.stdout_golden_path);

            const update_exit_code = te.expected_exit_code orelse if (te.has_stderr_golden) @as(u8, 1) else @as(u8, 0);
            if (update_exit_code != 0) {
                update_run.expectExitCode(update_exit_code);
            }
            if (te.has_stderr_golden or update_exit_code != 0 or te.has_exitcode) {
                uf_ptr.*.addCopyFileToSource(update_run.captureStdErr(), te.stderr_golden_path);
            }
        }
    }

    if (test_filter) |filter| {
        const label = if (jit_mode) "eager integration" else "integration";
        const summary_cmd = b.addSystemCommand(&.{ "echo", b.fmt("Filter active: {d}/{d} {s} tests match '{s}'", .{ matched_count, test_entries.len, label, filter }) });
        test_step.dependOn(&summary_cmd.step);
    }
}

const AotTestEntry = struct {
    name_without_ext: []const u8,
    file_path: []const u8,
    has_build_stdout_golden: bool,
    build_stdout_golden_path: []const u8,
    build_stdout_content: []const u8,
    has_build_stderr_golden: bool,
    build_stderr_golden_path: []const u8,
    build_stderr_content: []const u8,
    has_build_exitcode: bool,
    build_exitcode_path: []const u8,
    expected_build_exit_code: ?u8,
    has_stdout_golden: bool,
    stdout_golden_path: []const u8,
    stdout_content: []const u8,
    has_stderr_golden: bool,
    stderr_golden_path: []const u8,
    stderr_content: []const u8,
    has_exitcode: bool,
    exitcode_path: []const u8,
    expected_exit_code: ?u8,
    build_flags: []const []const u8,
    build_flags_path: []const u8,
};

fn collectAotTestEntries(b: *std.Build, aot_dir: *std.fs.Dir) ![]const AotTestEntry {
    var entries: std.ArrayListUnmanaged(AotTestEntry) = .{};

    var iter = aot_dir.iterate();
    while (iter.next() catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".1z")) continue;

        const name_without_ext = b.dupe(entry.name[0 .. entry.name.len - 3]);
        const file_path = b.fmt("tests/aot/{s}", .{entry.name});

        var has_build_stdout_golden = false;
        var build_stdout_content: []const u8 = "";
        const build_stdout_golden_path = b.fmt("tests/aot/{s}.build.stdout.golden", .{name_without_ext});
        if (aot_dir.openFile(b.fmt("{s}.build.stdout.golden", .{name_without_ext}), .{})) |file| {
            defer file.close();
            build_stdout_content = file.readToEndAlloc(b.allocator, 1024 * 1024) catch "";
            has_build_stdout_golden = true;
        } else |_| {}

        var has_build_stderr_golden = false;
        var build_stderr_content: []const u8 = "";
        const build_stderr_golden_path = b.fmt("tests/aot/{s}.build.stderr.golden", .{name_without_ext});
        if (aot_dir.openFile(b.fmt("{s}.build.stderr.golden", .{name_without_ext}), .{})) |file| {
            defer file.close();
            build_stderr_content = file.readToEndAlloc(b.allocator, 1024 * 1024) catch "";
            has_build_stderr_golden = true;
        } else |_| {}

        var has_build_exitcode = false;
        var expected_build_exit_code: ?u8 = null;
        const build_exitcode_path = b.fmt("tests/aot/{s}.build.exitcode", .{name_without_ext});
        if (aot_dir.openFile(b.fmt("{s}.build.exitcode", .{name_without_ext}), .{})) |file| {
            defer file.close();
            has_build_exitcode = true;
            const code_str = file.readToEndAlloc(b.allocator, 64) catch "";
            const trimmed_code = std.mem.trim(u8, code_str, " \t\r\n");
            if (trimmed_code.len > 0) {
                expected_build_exit_code = std.fmt.parseInt(u8, trimmed_code, 10) catch null;
            }
        } else |_| {}

        var has_stdout_golden = false;
        var stdout_content: []const u8 = "";
        const stdout_golden_path = b.fmt("tests/aot/{s}.stdout.golden", .{name_without_ext});
        if (aot_dir.openFile(b.fmt("{s}.stdout.golden", .{name_without_ext}), .{})) |file| {
            defer file.close();
            stdout_content = file.readToEndAlloc(b.allocator, 1024 * 1024) catch "";
            has_stdout_golden = true;
        } else |_| {}

        var has_stderr_golden = false;
        var stderr_content: []const u8 = "";
        const stderr_golden_path = b.fmt("tests/aot/{s}.stderr.golden", .{name_without_ext});
        if (aot_dir.openFile(b.fmt("{s}.stderr.golden", .{name_without_ext}), .{})) |file| {
            defer file.close();
            stderr_content = file.readToEndAlloc(b.allocator, 1024 * 1024) catch "";
            has_stderr_golden = true;
        } else |_| {}

        var has_exitcode = false;
        var expected_exit_code: ?u8 = null;
        const exitcode_path = b.fmt("tests/aot/{s}.exitcode", .{name_without_ext});
        if (aot_dir.openFile(b.fmt("{s}.exitcode", .{name_without_ext}), .{})) |file| {
            defer file.close();
            has_exitcode = true;
            const code_str = file.readToEndAlloc(b.allocator, 64) catch "";
            const trimmed_code = std.mem.trim(u8, code_str, " \t\r\n");
            if (trimmed_code.len > 0) {
                expected_exit_code = std.fmt.parseInt(u8, trimmed_code, 10) catch null;
            }
        } else |_| {}

        var build_flags: std.ArrayListUnmanaged([]const u8) = .{};
        const build_flags_path = b.fmt("tests/aot/{s}.build-flags", .{name_without_ext});
        if (aot_dir.openFile(b.fmt("{s}.build-flags", .{name_without_ext}), .{})) |file| {
            defer file.close();
            const content = file.readToEndAlloc(b.allocator, 1024 * 1024) catch "";
            var lines = std.mem.splitScalar(u8, content, '\n');
            while (lines.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (trimmed.len > 0) {
                    build_flags.append(b.allocator, trimmed) catch {};
                }
            }
        } else |_| {}

        entries.append(b.allocator, .{
            .name_without_ext = name_without_ext,
            .file_path = file_path,
            .has_build_stdout_golden = has_build_stdout_golden,
            .build_stdout_golden_path = build_stdout_golden_path,
            .build_stdout_content = build_stdout_content,
            .has_build_stderr_golden = has_build_stderr_golden,
            .build_stderr_golden_path = build_stderr_golden_path,
            .build_stderr_content = build_stderr_content,
            .has_build_exitcode = has_build_exitcode,
            .build_exitcode_path = build_exitcode_path,
            .expected_build_exit_code = expected_build_exit_code,
            .has_stdout_golden = has_stdout_golden,
            .stdout_golden_path = stdout_golden_path,
            .stdout_content = stdout_content,
            .has_stderr_golden = has_stderr_golden,
            .stderr_golden_path = stderr_golden_path,
            .stderr_content = stderr_content,
            .has_exitcode = has_exitcode,
            .exitcode_path = exitcode_path,
            .expected_exit_code = expected_exit_code,
            .build_flags = build_flags.items,
            .build_flags_path = build_flags_path,
        }) catch return error.OutOfMemory;
    }

    return entries.items;
}

fn addAotTests(
    b: *std.Build,
    artifact: *std.Build.Step.Compile,
    helper: *std.Build.Step.Compile,
    test_step: *std.Build.Step,
    update_files: **std.Build.Step.UpdateSourceFiles,
    status_files: *std.ArrayListUnmanaged(std.Build.LazyPath),
    aot_entries: []const AotTestEntry,
    has_diff: bool,
    timeout_secs: u32,
    verbose_test_reporting: bool,
    slow_test_threshold_ms: u64,
    test_filter: ?[]const u8,
) void {
    const exe_path = b.fmt("{s}/bin/1z", .{b.install_path});
    var matched_count: usize = 0;

    for (aot_entries) |te| {
        if (test_filter) |filter| {
            if (!matchesFilter(te.name_without_ext, filter)) continue;
        }
        matched_count += 1;
        const is_build_only = te.has_build_stdout_golden or te.has_build_stderr_golden or te.has_build_exitcode;
        const expected_build_exit: u8 = te.expected_build_exit_code orelse 0;
        const expected_exit: u8 = te.expected_exit_code orelse if (te.has_stderr_golden) 1 else 0;

        // Compile: 1z build <file.1z> -o <output>
        const compile_label = b.fmt("aot build: {s}", .{te.name_without_ext});
        const compile_run = addWrappedCommand(
            b,
            helper,
            compile_label,
            timeout_secs,
            verbose_test_reporting,
            slow_test_threshold_ms,
            null,
            status_files,
            &.{artifact.getEmittedBin()},
        );
        compile_run.addArg(exe_path);
        compile_run.setName(compile_label);
        compile_run.addArg("build");
        compile_run.addArg(b.fmt("--stdlib-path={s}/lib", .{b.build_root.path orelse "."}));
        compile_run.addFileArg(b.path(te.file_path));
        compile_run.addArg("-o");
        const aot_binary = compile_run.addOutputFileArg(b.fmt("aot_{s}", .{te.name_without_ext}));
        compile_run.expectExitCode(if (is_build_only) expected_build_exit else 0);
        compile_run.step.dependOn(b.getInstallStep());
        compile_run.addFileInput(artifact.getEmittedBin());

        addLibFileDeps(b, compile_run);
        compile_run.addFileInput(b.path("src/prelude.1z"));
        for (te.build_flags) |flag| compile_run.addArg(flag);
        if (te.build_flags.len > 0) compile_run.addFileInput(b.path(te.build_flags_path));

        if (is_build_only) {
            if (has_diff) {
                const captured_build_stdout = compile_run.captureStdOut();
                const build_stdout_diff = b.addSystemCommand(&.{
                    "sh", "-c",
                    b.fmt(
                        "diff -u -L 'expected: {s}' -L 'actual: {s}' -- \"$1\" \"$2\" >&2",
                        .{ if (te.has_build_stdout_golden) te.build_stdout_golden_path else "(empty)", te.file_path },
                    ),
                    "sh",
                });
                if (te.has_build_stdout_golden) {
                    build_stdout_diff.addFileArg(b.path(te.build_stdout_golden_path));
                } else {
                    build_stdout_diff.addArg("/dev/null");
                }
                build_stdout_diff.addFileArg(captured_build_stdout);
                test_step.dependOn(&build_stdout_diff.step);

                const captured_build_stderr = compile_run.captureStdErr();
                const normalize_build_stderr = b.addSystemCommand(&.{
                    "sed", "/^error(gpa):/,$d",
                });
                normalize_build_stderr.addFileArg(captured_build_stderr);
                const normalized_build_stderr = normalize_build_stderr.captureStdOut();
                const build_stderr_diff = b.addSystemCommand(&.{
                    "sh", "-c",
                    b.fmt(
                        "diff -u -L 'expected: {s}' -L 'actual: {s}' -- \"$1\" \"$2\" >&2",
                        .{ if (te.has_build_stderr_golden) te.build_stderr_golden_path else "(empty)", te.file_path },
                    ),
                    "sh",
                });
                if (te.has_build_stderr_golden) {
                    build_stderr_diff.addFileArg(b.path(te.build_stderr_golden_path));
                } else {
                    build_stderr_diff.addArg("/dev/null");
                }
                build_stderr_diff.addFileArg(normalized_build_stderr);
                test_step.dependOn(&build_stderr_diff.step);
            } else {
                if (te.has_build_stdout_golden) {
                    compile_run.expectStdOutEqual(te.build_stdout_content);
                } else {
                    compile_run.expectStdOutEqual("");
                }
                if (te.has_build_stderr_golden) {
                    const captured_build_stderr = compile_run.captureStdErr();
                    const normalize_build_stderr = b.addSystemCommand(&.{
                        "sed", "/^error(gpa):/,$d",
                    });
                    normalize_build_stderr.addFileArg(captured_build_stderr);
                    normalize_build_stderr.expectStdOutEqual(te.build_stderr_content);
                } else {
                    compile_run.expectStdErrEqual("");
                }
                test_step.dependOn(&compile_run.step);
            }

            {
                const update_compile = b.addSystemCommand(&.{exe_path});
                update_compile.addArg("build");
                update_compile.addArg(b.fmt("--stdlib-path={s}/lib", .{b.build_root.path orelse "."}));
                update_compile.addFileArg(b.path(te.file_path));
                update_compile.addArg("-o");
                _ = update_compile.addOutputFileArg(b.fmt("aot_{s}", .{te.name_without_ext}));
                update_compile.step.dependOn(b.getInstallStep());
                update_compile.addFileInput(artifact.getEmittedBin());

                addLibFileDeps(b, update_compile);
                update_compile.addFileInput(b.path("src/prelude.1z"));
                for (te.build_flags) |flag| update_compile.addArg(flag);
                if (te.build_flags.len > 0) update_compile.addFileInput(b.path(te.build_flags_path));
                if (expected_build_exit != 0) {
                    update_compile.expectExitCode(expected_build_exit);
                }

                update_files.*.addCopyFileToSource(update_compile.captureStdOut(), te.build_stdout_golden_path);
                if (te.has_build_stderr_golden or expected_build_exit != 0 or te.has_build_exitcode) {
                    const update_build_stderr = update_compile.captureStdErr();
                    const normalize_update_build_stderr = b.addSystemCommand(&.{
                        "sed", "/^error(gpa):/,$d",
                    });
                    normalize_update_build_stderr.addFileArg(update_build_stderr);
                    update_files.*.addCopyFileToSource(normalize_update_build_stderr.captureStdOut(), te.build_stderr_golden_path);
                }
            }
            continue;
        }

        // chmod +x the compiled binary
        const chmod = b.addSystemCommand(&.{ "chmod", "+x" });
        chmod.addFileArg(aot_binary);

        // Execute the compiled binary
        const exec_label = b.fmt("aot run: {s}", .{te.name_without_ext});
        const exec_run = addWrappedCommand(
            b,
            helper,
            exec_label,
            timeout_secs,
            verbose_test_reporting,
            slow_test_threshold_ms,
            null,
            status_files,
            &.{aot_binary},
        );
        exec_run.addFileArg(aot_binary);
        exec_run.setName(exec_label);
        exec_run.step.dependOn(&chmod.step);
        exec_run.expectExitCode(expected_exit);

        if (has_diff) {
            // Stdout: diff against golden
            const captured_stdout = exec_run.captureStdOut();
            const stdout_diff = b.addSystemCommand(&.{
                "sh", "-c",
                b.fmt(
                    "diff -u -L 'expected: {s}' -L 'actual: {s}' -- \"$1\" \"$2\" >&2",
                    .{ if (te.has_stdout_golden) te.stdout_golden_path else "(empty)", te.file_path },
                ),
                "sh",
            });
            if (te.has_stdout_golden) {
                stdout_diff.addFileArg(b.path(te.stdout_golden_path));
            } else {
                stdout_diff.addArg("/dev/null");
            }
            stdout_diff.addFileArg(captured_stdout);
            test_step.dependOn(&stdout_diff.step);

            // Stderr: normalize binary path, then diff against golden
            const captured_stderr = exec_run.captureStdErr();
            const normalize_stderr = b.addSystemCommand(&.{
                "sed", "s|[^ ]*/aot_[^ :]*|<aot>|g",
            });
            normalize_stderr.addFileArg(captured_stderr);
            const normalized_stderr = normalize_stderr.captureStdOut();

            const stderr_diff = b.addSystemCommand(&.{
                "sh", "-c",
                b.fmt(
                    "diff -u -L 'expected: {s}' -L 'actual: {s}' -- \"$1\" \"$2\" >&2",
                    .{ if (te.has_stderr_golden) te.stderr_golden_path else "(empty)", te.file_path },
                ),
                "sh",
            });
            if (te.has_stderr_golden) {
                stderr_diff.addFileArg(b.path(te.stderr_golden_path));
            } else {
                stderr_diff.addArg("/dev/null");
            }
            stderr_diff.addFileArg(normalized_stderr);
            test_step.dependOn(&stderr_diff.step);
        } else {
            if (te.has_stdout_golden) {
                exec_run.expectStdOutEqual(te.stdout_content);
            } else {
                exec_run.expectStdOutEqual("");
            }
            // Stderr normalization requires sed; without diff, use sed + expectStdOutEqual
            if (te.has_stderr_golden) {
                const captured_stderr = exec_run.captureStdErr();
                const normalize_stderr = b.addSystemCommand(&.{
                    "sed", "s|[^ ]*/aot_[^ :]*|<aot>|g",
                });
                normalize_stderr.addFileArg(captured_stderr);
                normalize_stderr.expectStdOutEqual(te.stderr_content);
                test_step.dependOn(&normalize_stderr.step);
            } else {
                test_step.dependOn(&exec_run.step);
            }
        }

        // Update golden
        {
            const update_compile = b.addSystemCommand(&.{exe_path});
            update_compile.addArg("build");
            update_compile.addArg(b.fmt("--stdlib-path={s}/lib", .{b.build_root.path orelse "."}));
            update_compile.addFileArg(b.path(te.file_path));
            update_compile.addArg("-o");
            const update_binary = update_compile.addOutputFileArg(b.fmt("aot_{s}", .{te.name_without_ext}));
            update_compile.step.dependOn(b.getInstallStep());
            update_compile.addFileInput(artifact.getEmittedBin());

            addLibFileDeps(b, update_compile);
            update_compile.addFileInput(b.path("src/prelude.1z"));
            for (te.build_flags) |flag| update_compile.addArg(flag);
            if (te.build_flags.len > 0) update_compile.addFileInput(b.path(te.build_flags_path));

            const update_chmod = b.addSystemCommand(&.{ "chmod", "+x" });
            update_chmod.addFileArg(update_binary);

            const update_exec = std.Build.Step.Run.create(b, b.fmt("update aot: {s}", .{te.name_without_ext}));
            update_exec.addFileArg(update_binary);
            update_exec.step.dependOn(&update_chmod.step);

            if (expected_exit != 0) {
                update_exec.expectExitCode(expected_exit);
            }

            update_files.*.addCopyFileToSource(update_exec.captureStdOut(), te.stdout_golden_path);

            if (te.has_stderr_golden or expected_exit != 0) {
                const update_stderr = update_exec.captureStdErr();
                const update_normalize = b.addSystemCommand(&.{
                    "sed", "s|[^ ]*/aot_[^ :]*|<aot>|g",
                });
                update_normalize.addFileArg(update_stderr);
                update_files.*.addCopyFileToSource(update_normalize.captureStdOut(), te.stderr_golden_path);
            }
        }
    }

    if (test_filter) |filter| {
        const summary_cmd = b.addSystemCommand(&.{ "echo", b.fmt("Filter active: {d}/{d} aot tests match '{s}'", .{ matched_count, aot_entries.len, filter }) });
        test_step.dependOn(&summary_cmd.step);
    }
}

fn addLibFileDeps(b: *std.Build, run: *std.Build.Step.Run) void {
    var lib_dir = b.build_root.handle.openDir("lib", .{ .iterate = true }) catch |err| {
        std.debug.print("Warning: Could not open lib/: {}\n", .{err});
        return;
    };
    defer lib_dir.close();
    var walker = lib_dir.walk(b.allocator) catch |err| {
        std.debug.print("Warning: Could not walk lib/: {}\n", .{err});
        return;
    };
    defer walker.deinit();
    while (walker.next() catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".1z")) continue;
        run.addFileInput(b.path(b.fmt("lib/{s}", .{entry.path})));
    }
}

const LspTestEntry = struct {
    name_without_ext: []const u8,
    jsonl_path: []const u8,
    formatted_stdin: []const u8,
    has_stdout_golden: bool,
    stdout_golden_path: []const u8,
    stdout_content: []const u8,
    has_stderr_golden: bool,
    stderr_golden_path: []const u8,
    stderr_content: []const u8,
    has_exitcode: bool,
    exitcode_path: []const u8,
    expected_exit_code: ?u8,
};

fn collectLspTestEntries(b: *std.Build, lsp_dir: *std.fs.Dir) ![]const LspTestEntry {
    var entries: std.ArrayListUnmanaged(LspTestEntry) = .{};

    var iter = lsp_dir.iterate();
    while (iter.next() catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".jsonl")) continue;

        const name_without_ext = b.dupe(entry.name[0 .. entry.name.len - 6]);
        const jsonl_path = b.fmt("tests/lsp/{s}", .{entry.name});

        var formatted_stdin: []const u8 = "";
        if (lsp_dir.openFile(entry.name, .{})) |file| {
            defer file.close();
            const content = file.readToEndAlloc(b.allocator, 1024 * 1024) catch "";
            formatted_stdin = formatLspStdin(b, content);
        } else |_| {}

        var has_stdout_golden = false;
        var stdout_content: []const u8 = "";
        const stdout_golden_path = b.fmt("tests/lsp/{s}.stdout.golden", .{name_without_ext});
        if (lsp_dir.openFile(b.fmt("{s}.stdout.golden", .{name_without_ext}), .{})) |file| {
            defer file.close();
            stdout_content = file.readToEndAlloc(b.allocator, 1024 * 1024) catch "";
            has_stdout_golden = true;
        } else |_| {}

        var has_stderr_golden = false;
        var stderr_content: []const u8 = "";
        const stderr_golden_path = b.fmt("tests/lsp/{s}.stderr.golden", .{name_without_ext});
        if (lsp_dir.openFile(b.fmt("{s}.stderr.golden", .{name_without_ext}), .{})) |file| {
            defer file.close();
            stderr_content = file.readToEndAlloc(b.allocator, 1024 * 1024) catch "";
            has_stderr_golden = true;
        } else |_| {}

        var has_exitcode = false;
        var expected_exit_code: ?u8 = null;
        const exitcode_path = b.fmt("tests/lsp/{s}.exitcode", .{name_without_ext});
        if (lsp_dir.openFile(b.fmt("{s}.exitcode", .{name_without_ext}), .{})) |file| {
            defer file.close();
            has_exitcode = true;
            const code_str = file.readToEndAlloc(b.allocator, 64) catch "";
            const trimmed_code = std.mem.trim(u8, code_str, " \t\r\n");
            if (trimmed_code.len > 0) {
                expected_exit_code = std.fmt.parseInt(u8, trimmed_code, 10) catch null;
            }
        } else |_| {}

        entries.append(b.allocator, .{
            .name_without_ext = name_without_ext,
            .jsonl_path = jsonl_path,
            .formatted_stdin = formatted_stdin,
            .has_stdout_golden = has_stdout_golden,
            .stdout_golden_path = stdout_golden_path,
            .stdout_content = stdout_content,
            .has_stderr_golden = has_stderr_golden,
            .stderr_golden_path = stderr_golden_path,
            .stderr_content = stderr_content,
            .has_exitcode = has_exitcode,
            .exitcode_path = exitcode_path,
            .expected_exit_code = expected_exit_code,
        }) catch return error.OutOfMemory;
    }

    return entries.items;
}

fn formatLspStdin(b: *std.Build, jsonl_content: []const u8) []const u8 {
    var buf: std.ArrayListUnmanaged(u8) = .{};
    var line_iter = std.mem.splitScalar(u8, jsonl_content, '\n');
    while (line_iter.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const header = b.fmt("Content-Length: {d}\r\n\r\n", .{trimmed.len});
        buf.appendSlice(b.allocator, header) catch continue;
        buf.appendSlice(b.allocator, trimmed) catch continue;
    }
    return buf.toOwnedSlice(b.allocator) catch "";
}

fn addLspTests(
    b: *std.Build,
    lsp_artifact: *std.Build.Step.Compile,
    helper: *std.Build.Step.Compile,
    test_step: *std.Build.Step,
    update_files: **std.Build.Step.UpdateSourceFiles,
    status_files: *std.ArrayListUnmanaged(std.Build.LazyPath),
    lsp_entries: []const LspTestEntry,
    has_diff: bool,
    timeout_secs: u32,
    verbose_test_reporting: bool,
    slow_test_threshold_ms: u64,
    test_filter: ?[]const u8,
) void {
    var stdin_files = b.addWriteFiles();
    var matched_count: usize = 0;
    for (lsp_entries) |te| {
        if (test_filter) |filter| {
            if (!matchesFilter(te.name_without_ext, filter)) continue;
        }
        matched_count += 1;
        const expected_exit: u8 = te.expected_exit_code orelse if (te.has_stderr_golden) 1 else 0;
        const stdin_file = stdin_files.add(b.fmt("lsp_{s}.stdin", .{te.name_without_ext}), te.formatted_stdin);

        const label = b.fmt("lsp: {s}", .{te.name_without_ext});
        const test_run = addWrappedCommand(
            b,
            helper,
            label,
            timeout_secs,
            verbose_test_reporting,
            slow_test_threshold_ms,
            stdin_file,
            status_files,
            &.{lsp_artifact.getEmittedBin()},
        );
        test_run.addArtifactArg(lsp_artifact);
        test_run.setName(label);
        test_run.expectExitCode(expected_exit);

        test_run.addFileInput(b.path(te.jsonl_path));
        if (te.has_stdout_golden) test_run.addFileInput(b.path(te.stdout_golden_path));
        if (te.has_stderr_golden) test_run.addFileInput(b.path(te.stderr_golden_path));
        if (te.has_exitcode) test_run.addFileInput(b.path(te.exitcode_path));

        if (has_diff) {
            const captured_stdout = test_run.captureStdOut();
            const stdout_diff = b.addSystemCommand(&.{
                "sh", "-c",
                b.fmt(
                    "diff -u -L 'expected: {s}' -L 'actual: {s}' -- \"$1\" \"$2\" >&2",
                    .{ if (te.has_stdout_golden) te.stdout_golden_path else "(empty)", te.jsonl_path },
                ),
                "sh",
            });
            if (te.has_stdout_golden) {
                stdout_diff.addFileArg(b.path(te.stdout_golden_path));
            } else {
                stdout_diff.addArg("/dev/null");
            }
            stdout_diff.addFileArg(captured_stdout);
            test_step.dependOn(&stdout_diff.step);

            if (te.has_stderr_golden) {
                const captured_stderr = test_run.captureStdErr();
                const stderr_diff = b.addSystemCommand(&.{
                    "sh", "-c",
                    b.fmt(
                        "diff -u -L 'expected: {s}' -L 'actual: {s}' -- \"$1\" \"$2\" >&2",
                        .{ te.stderr_golden_path, te.jsonl_path },
                    ),
                    "sh",
                });
                stderr_diff.addFileArg(b.path(te.stderr_golden_path));
                stderr_diff.addFileArg(captured_stderr);
                test_step.dependOn(&stderr_diff.step);
            }
        } else {
            if (te.has_stdout_golden) {
                test_run.expectStdOutEqual(te.stdout_content);
            } else {
                test_run.expectStdOutEqual("");
            }
            if (te.has_stderr_golden) {
                test_run.expectStdErrEqual(te.stderr_content);
            }
            test_step.dependOn(&test_run.step);
        }

        // Update golden
        {
            const update_run = b.addRunArtifact(lsp_artifact);
            update_run.setStdIn(.{ .bytes = te.formatted_stdin });

            if (expected_exit != 0) {
                update_run.expectExitCode(expected_exit);
            }

            update_files.*.addCopyFileToSource(update_run.captureStdOut(), te.stdout_golden_path);
            if (te.has_stderr_golden or expected_exit != 0) {
                update_files.*.addCopyFileToSource(update_run.captureStdErr(), te.stderr_golden_path);
            }
        }
    }

    if (test_filter) |filter| {
        const summary_cmd = b.addSystemCommand(&.{ "echo", b.fmt("Filter active: {d}/{d} lsp tests match '{s}'", .{ matched_count, lsp_entries.len, filter }) });
        test_step.dependOn(&summary_cmd.step);
    }
}

fn addIrSources(b: *std.Build, module: *std.Build.Module) void {
    // DynASM resolves `.if X64` in ir_x86.dasc when it generates the encoder, so x86_64 and 32-bit
    // x86 each need their own pregenerated ir_emit_x86.h. The directory holding the right one goes
    // on the include path ahead of generated/.
    const Arch = struct { flag: []const u8, emit_dir: ?[]const u8 };
    const arch: Arch = switch (module.resolved_target.?.result.cpu.arch) {
        .aarch64 => .{ .flag = "-DIR_TARGET_AARCH64", .emit_dir = null },
        .x86_64 => .{ .flag = "-DIR_TARGET_X64", .emit_dir = "ext/ir/generated/x64" },
        .x86 => .{ .flag = "-DIR_TARGET_X86", .emit_dir = "ext/ir/generated/x86" },
        else => @panic("unsupported architecture for ir JIT"),
    };

    const ir_c_files = [_][]const u8{
        "ir.c",
        "ir_strtab.c",
        "ir_cfg.c",
        "ir_sccp.c",
        "ir_gcm.c",
        "ir_ra.c",
        "ir_emit.c",
        "ir_save.c",
        "ir_dump.c",
        "ir_load.c",
        "ir_emit_c.c",
        "ir_emit_llvm.c",
        "ir_check.c",
        "ir_cpuinfo.c",
        "ir_gdb.c",
        "ir_perf.c",
        "ir_patch.c",
        "ir_mem2ssa.c",
        "ir_disasm_stub.c",
    };

    // DynASM biases each section's buffer pointer by `section << 24` slots, so for every section
    // after the first it computes a pointer far outside the allocation and only ever indexes it back
    // into range. Debug builds sanitize C pointer arithmetic, which traps on that biased pointer.
    const flags: []const []const u8 = &.{
        arch.flag,
        "-fno-sanitize=pointer-overflow",
        "-Wno-sign-compare",
        "-Wno-unused-parameter",
    };

    for (ir_c_files) |name| {
        module.addCSourceFile(.{
            .file = b.path(b.fmt("ext/ir/{s}", .{name})),
            .flags = flags,
        });
    }

    module.addIncludePath(b.path("ext/ir"));
    module.addIncludePath(b.path("ext/ir/dynasm"));

    if (arch.emit_dir) |dir| {
        module.addIncludePath(b.path(dir));
    }

    module.addIncludePath(b.path("ext/ir/generated"));
}
