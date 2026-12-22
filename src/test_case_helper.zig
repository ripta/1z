const std = @import("std");

const Status = enum {
    ok,
    fail,
    timeout,
};

const RelayTarget = enum {
    stdout,
    stderr,
};

const RelaySink = struct {
    list: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    // Set when the stream outgrew `max_case_output_bytes`. The relay keeps draining the pipe so
    // the child never blocks, but buffers nothing more.
    overflowed: *bool,
};

/// The most bytes buffered from one stream of a case, matching the build runner's own
/// `max_stdio_size`. A case that writes more fails instead of exhausting memory.
const max_case_output_bytes = 10 * 1024 * 1024;

const RelayContext = struct {
    source: std.fs.File,
    target: RelayTarget,
    capture: ?std.fs.File = null,
    // Written only by this stream's relay thread; the main thread reads it after join.
    sink: ?RelaySink = null,
    relay_to_tty: bool = true,
};

/// What one output stream of a case must hold: nothing at all, or exactly a golden file's bytes.
const Expectation = union(enum) {
    empty,
    file: []const u8,
};

const RunOptions = struct {
    label: []const u8,
    timeout_secs: u32,
    slow_ms: u64,
    print_slow: bool,
    status_file: []const u8,
    stdin_file: ?[]const u8,
    stdout_file: ?[]const u8,
    stderr_file: ?[]const u8,
    relay_to_tty: bool,
    stderr_on_failure: bool,
    expect_exit: ?u8,
    expect_stdout: ?Expectation,
    expect_stderr: ?Expectation,
    normalize_stderr: bool,
    actual_label: ?[]const u8,
    argv_start: usize,

    /// A case with any expectation is judged by the helper. It buffers both streams, prints
    /// nothing when it passes, and exits nonzero with the differences when it fails.
    fn comparesOutput(self: RunOptions) bool {
        return self.expect_exit != null or self.expect_stdout != null or self.expect_stderr != null;
    }
};

/// Goldens are small. The cap only keeps a corrupt or huge file from exhausting memory.
const max_golden_bytes = 64 * 1024 * 1024;

const SummaryEntry = struct {
    label: []const u8,
    status: Status,
    duration_ms: u64,
};

const WaitState = struct {
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    result: ?std.process.Child.Term = null,
    err: ?anyerror = null,
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 2) return error.InvalidArguments;

    if (std.mem.eql(u8, args[1], "run")) {
        const opts = try parseRunArgs(args);
        try runCase(allocator, args, opts);
        return;
    }
    if (std.mem.eql(u8, args[1], "summarize")) {
        try summarize(allocator, args[2..]);
        return;
    }
    if (std.mem.eql(u8, args[1], "write-if-nonempty")) {
        if (args.len != 4) return error.InvalidArguments;
        try writeIfNonempty(args[2], args[3]);
        return;
    }
    if (std.mem.eql(u8, args[1], "normalize")) {
        if (args.len != 3) return error.InvalidArguments;
        try normalizeFile(allocator, args[2]);
        return;
    }

    return error.InvalidArguments;
}

/// Writes `path`'s contents to stdout with the stderr normalization applied. A golden update runs
/// captured stderr through this, so it normalizes exactly as a case's comparison does.
fn normalizeFile(allocator: std.mem.Allocator, path: []const u8) !void {
    const raw = try std.fs.cwd().readFileAlloc(allocator, path, max_golden_bytes);
    defer allocator.free(raw);

    const normalized = try normalizeStderr(allocator, raw);
    defer allocator.free(normalized);

    try std.fs.File.stdout().writeAll(normalized);
}

/// Copy `src` over `dst` when `src` holds any bytes, and leave `dst` alone otherwise.
///
/// A golden update uses this for output the test has no golden for yet: output that appeared gets
/// a golden to review, and a test that stays silent gets no empty file.
fn writeIfNonempty(src: []const u8, dst: []const u8) !void {
    const cwd = std.fs.cwd();
    const stat = try cwd.statFile(src);
    if (stat.size == 0) return;

    try cwd.copyFile(src, cwd, dst, .{});
}

fn parseRunArgs(args: []const []const u8) !RunOptions {
    var label: ?[]const u8 = null;
    var timeout_secs: ?u32 = null;
    var slow_ms: u64 = 1000;
    var print_slow = false;
    var status_file: ?[]const u8 = null;
    var stdin_file: ?[]const u8 = null;
    var stdout_file: ?[]const u8 = null;
    var stderr_file: ?[]const u8 = null;
    var relay_to_tty = true;
    var stderr_on_failure = false;
    var expect_exit: ?u8 = null;
    var expect_stdout: ?Expectation = null;
    var expect_stderr: ?Expectation = null;
    var normalize_stderr = false;
    var actual_label: ?[]const u8 = null;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, arg, "--print-slow")) {
            print_slow = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--label")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            label = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--timeout-secs")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            timeout_secs = try std.fmt.parseInt(u32, args[i], 10);
            continue;
        }
        if (std.mem.eql(u8, arg, "--slow-ms")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            slow_ms = try std.fmt.parseInt(u64, args[i], 10);
            continue;
        }
        if (std.mem.eql(u8, arg, "--status-file")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            status_file = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--stdin-file")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            stdin_file = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--stdout-file")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            stdout_file = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--stderr-file")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            stderr_file = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-relay")) {
            relay_to_tty = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--stderr-on-failure")) {
            stderr_on_failure = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--expect-exit")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            expect_exit = try std.fmt.parseInt(u8, args[i], 10);
            continue;
        }
        if (std.mem.eql(u8, arg, "--expect-stdout")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            expect_stdout = .{ .file = args[i] };
            continue;
        }
        if (std.mem.eql(u8, arg, "--expect-stdout-empty")) {
            expect_stdout = .empty;
            continue;
        }
        if (std.mem.eql(u8, arg, "--expect-stderr")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            expect_stderr = .{ .file = args[i] };
            continue;
        }
        if (std.mem.eql(u8, arg, "--expect-stderr-empty")) {
            expect_stderr = .empty;
            continue;
        }
        if (std.mem.eql(u8, arg, "--normalize-stderr")) {
            normalize_stderr = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--actual-label")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            actual_label = args[i];
            continue;
        }
        return error.InvalidArguments;
    }
    if (i >= args.len or label == null or timeout_secs == null or status_file == null) {
        return error.InvalidArguments;
    }
    return .{
        .label = label.?,
        .timeout_secs = timeout_secs.?,
        .slow_ms = slow_ms,
        .print_slow = print_slow,
        .status_file = status_file.?,
        .stdin_file = stdin_file,
        .stdout_file = stdout_file,
        .stderr_file = stderr_file,
        .relay_to_tty = relay_to_tty,
        .stderr_on_failure = stderr_on_failure,
        .expect_exit = expect_exit,
        .expect_stdout = expect_stdout,
        .expect_stderr = expect_stderr,
        .normalize_stderr = normalize_stderr,
        .actual_label = actual_label,
        .argv_start = i,
    };
}

fn runCase(allocator: std.mem.Allocator, args: []const []const u8, opts: RunOptions) !void {
    var child = std.process.Child.init(args[opts.argv_start..], allocator);
    child.stdin_behavior = if (opts.stdin_file != null) .Pipe else .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;

    const started_ns = std.time.nanoTimestamp();
    try child.spawn();

    const child_stdout = child.stdout.?;
    child.stdout = null;
    const child_stderr = child.stderr.?;
    child.stderr = null;

    var stdout_capture: ?std.fs.File = null;
    defer if (stdout_capture) |file| file.close();
    if (opts.stdout_file) |stdout_file| {
        stdout_capture = try std.fs.cwd().createFile(stdout_file, .{ .truncate = true });
    }

    var stderr_capture: ?std.fs.File = null;
    defer if (stderr_capture) |file| file.close();
    if (opts.stderr_file) |stderr_file| {
        stderr_capture = try std.fs.cwd().createFile(stderr_file, .{ .truncate = true });
    }

    // With --stderr-on-failure the child's stderr is buffered instead of relayed live, so a
    // succeeding case stays quiet and a failing one replays the buffer below. A case the helper
    // judges buffers both streams the same way.
    const compares = opts.comparesOutput();
    const buffer_stderr = opts.stderr_on_failure or compares;

    var stdout_buffer: std.ArrayListUnmanaged(u8) = .empty;
    defer stdout_buffer.deinit(allocator);
    var stderr_buffer: std.ArrayListUnmanaged(u8) = .empty;
    defer stderr_buffer.deinit(allocator);
    var stdout_overflowed = false;
    var stderr_overflowed = false;

    var stdin_thread: ?std.Thread = null;
    if (opts.stdin_file) |stdin_file| {
        const child_stdin = child.stdin.?;
        child.stdin = null;
        stdin_thread = try std.Thread.spawn(.{}, writeInput, .{ child_stdin, stdin_file });
    }

    const stdout_thread = try std.Thread.spawn(.{}, relayOutput, .{RelayContext{
        .source = child_stdout,
        .target = .stdout,
        .capture = stdout_capture,
        .sink = if (compares) .{ .list = &stdout_buffer, .allocator = allocator, .overflowed = &stdout_overflowed } else null,
        .relay_to_tty = opts.relay_to_tty and !compares,
    }});
    const stderr_thread = try std.Thread.spawn(.{}, relayOutput, .{RelayContext{
        .source = child_stderr,
        .target = .stderr,
        .capture = stderr_capture,
        .sink = if (buffer_stderr) .{ .list = &stderr_buffer, .allocator = allocator, .overflowed = &stderr_overflowed } else null,
        .relay_to_tty = opts.relay_to_tty and !buffer_stderr,
    }});

    var wait_state = WaitState{};
    const wait_thread = try std.Thread.spawn(.{}, waitForChild, .{ &child, &wait_state });

    const timeout_ns: u64 = @as(u64, opts.timeout_secs) * std.time.ns_per_s;
    const sleep_ns = 10 * std.time.ns_per_ms;

    var timed_out = false;
    while (!wait_state.done.load(.acquire)) {
        const elapsed = @as(u64, @intCast(std.time.nanoTimestamp() - started_ns));
        if (elapsed >= timeout_ns) {
            timed_out = true;
            std.posix.kill(child.id, std.posix.SIG.KILL) catch |err| switch (err) {
                error.ProcessNotFound => {},
                else => return err,
            };
            break;
        }
        std.Thread.sleep(sleep_ns);
    }

    wait_thread.join();
    stdout_thread.join();
    stderr_thread.join();
    if (stdin_thread) |thread| thread.join();

    if (wait_state.err) |err| {
        replayBufferedStderr(stderr_buffer.items);
        return err;
    }
    const term = wait_state.result orelse return error.Unexpected;
    const ended_ns = std.time.nanoTimestamp();
    const duration_ms = @as(u64, @intCast(@divTrunc(ended_ns - started_ns, std.time.ns_per_ms)));

    if (timed_out) {
        try writeStatusFile(opts.status_file, opts.label, .timeout, duration_ms);
        replayBufferedStderr(stderr_buffer.items);
        std.debug.print("TIMEOUT: {s} exceeded {d}s\n", .{ opts.label, opts.timeout_secs });
        std.process.exit(1);
    }

    const exit_code = switch (term) {
        .Exited => |code| code,
        else => 1,
    };

    if (compares) {
        var report_buffer: [4096]u8 = undefined;
        var report = std.fs.File.stderr().writer(&report_buffer);
        const passed = try checkCase(allocator, &report.interface, opts, term, .{
            .stdout = stdout_buffer.items,
            .stderr = stderr_buffer.items,
            .stdout_overflowed = stdout_overflowed,
            .stderr_overflowed = stderr_overflowed,
        });
        try writeStatusFile(opts.status_file, opts.label, if (passed) .ok else .fail, duration_ms);
        if (!passed) std.process.exit(1);

        if (opts.print_slow and duration_ms >= opts.slow_ms) {
            printToTty("SLOW: {s} {d}ms\n", .{ opts.label, duration_ms });
        }
        return;
    }

    const status: Status = if (exit_code == 0) .ok else .fail;
    try writeStatusFile(opts.status_file, opts.label, status, duration_ms);

    if (opts.print_slow and status == .ok and duration_ms >= opts.slow_ms) {
        printToTty("SLOW: {s} {d}ms\n", .{ opts.label, duration_ms });
    }

    if (exit_code != 0) {
        replayBufferedStderr(stderr_buffer.items);
        std.process.exit(exit_code);
    }
}

fn replayBufferedStderr(bytes: []const u8) void {
    if (bytes.len == 0) return;
    const stderr = std.fs.File.stderr();
    stderr.writeAll(bytes) catch {};
}

/// What a finished case wrote. A stream that outgrew `max_case_output_bytes` holds only its
/// first part.
const CaseOutput = struct {
    stdout: []const u8,
    stderr: []const u8,
    stdout_overflowed: bool = false,
    stderr_overflowed: bool = false,
};

/// Judges a finished case against its expected exit code and output, and returns whether every
/// expectation held.
///
/// A failure writes one report to `out`: a line naming the case for each mismatch, a unified diff
/// for each stream that differs, then the child's raw stderr once. A pass writes nothing.
fn checkCase(
    allocator: std.mem.Allocator,
    out: *std.Io.Writer,
    opts: RunOptions,
    term: std.process.Child.Term,
    output: CaseOutput,
) !bool {
    const stderr_bytes = output.stderr;
    const stderr_text = if (opts.normalize_stderr)
        try normalizeStderr(allocator, stderr_bytes)
    else
        try allocator.dupe(u8, stderr_bytes);
    defer allocator.free(stderr_text);

    var report: std.Io.Writer.Allocating = .init(allocator);
    defer report.deinit();
    const writer = &report.writer;

    if (opts.expect_exit) |want| {
        switch (term) {
            .Exited => |code| if (code != want) {
                try writer.print("FAIL: {s} exited with code {d}, expected {d}\n", .{ opts.label, code, want });
            },
            .Signal => |sig| try writer.print("FAIL: {s} was killed by signal {d}\n", .{ opts.label, sig }),
            else => try writer.print("FAIL: {s} stopped abnormally\n", .{opts.label}),
        }
    }

    if (output.stdout_overflowed) {
        try writer.print("FAIL: {s} wrote more than {d} bytes to stdout\n", .{ opts.label, max_case_output_bytes });
    } else {
        try compareStream(allocator, writer, opts, "stdout", opts.expect_stdout, output.stdout);
    }

    if (output.stderr_overflowed) {
        try writer.print("FAIL: {s} wrote more than {d} bytes to stderr\n", .{ opts.label, max_case_output_bytes });
    } else {
        try compareStream(allocator, writer, opts, "stderr", opts.expect_stderr, stderr_text);
    }

    if (report.written().len == 0) return true;

    try out.writeAll(report.written());
    if (stderr_bytes.len > 0) {
        try out.writeAll("--- stderr of the case ---\n");
        try out.writeAll(stderr_bytes);
    }
    try out.flush();
    return false;
}

/// Compares one stream's whole bytes with its expectation, and on a difference writes a line
/// naming the case and a unified diff.
fn compareStream(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    opts: RunOptions,
    stream: []const u8,
    expectation: ?Expectation,
    actual: []const u8,
) !void {
    const want = expectation orelse return;

    const expected: []const u8, const golden_label: []const u8 = switch (want) {
        .empty => .{ "", "(empty)" },
        .file => |path| .{ try std.fs.cwd().readFileAlloc(allocator, path, max_golden_bytes), path },
    };
    defer if (want == .file) allocator.free(expected);

    if (std.mem.eql(u8, expected, actual)) return;

    try writer.print("FAIL: {s} {s} does not match {s}\n", .{ opts.label, stream, golden_label });

    const expected_label = try std.fmt.allocPrint(allocator, "expected: {s}", .{golden_label});
    defer allocator.free(expected_label);
    const actual_label = try std.fmt.allocPrint(allocator, "actual: {s}", .{opts.actual_label orelse opts.label});
    defer allocator.free(actual_label);

    try writeUnifiedDiff(allocator, writer, expected, actual, expected_label, actual_label);
}

fn summarize(allocator: std.mem.Allocator, files: []const []const u8) !void {
    var total: usize = 0;
    var slow: usize = 0;
    var failed: usize = 0;
    var timed_out: usize = 0;
    var slow_entries: std.ArrayList(SummaryEntry) = .empty;
    defer {
        for (slow_entries.items) |entry| allocator.free(entry.label);
        slow_entries.deinit(allocator);
    }

    for (files) |file_path| {
        const content = try std.fs.cwd().readFileAlloc(allocator, file_path, 1024);
        defer allocator.free(content);
        if (content.len == 0) continue;

        var iter = std.mem.splitScalar(u8, std.mem.trimRight(u8, content, "\n"), '\t');
        const label = iter.next() orelse continue;
        const status_str = iter.next() orelse continue;
        const duration_str = iter.next() orelse continue;

        const status = std.meta.stringToEnum(Status, status_str) orelse continue;
        const duration_ms = std.fmt.parseInt(u64, duration_str, 10) catch continue;

        total += 1;
        switch (status) {
            .ok => {
                if (duration_ms >= 1000) {
                    slow += 1;
                    try slow_entries.append(allocator, .{
                        .label = try allocator.dupe(u8, label),
                        .status = status,
                        .duration_ms = duration_ms,
                    });
                }
            },
            .fail => failed += 1,
            .timeout => timed_out += 1,
        }
    }

    if (slow_entries.items.len > 0) {
        for (slow_entries.items) |entry| {
            std.debug.print("SLOW: {s} {d}ms\n", .{ entry.label, entry.duration_ms });
        }
    }
    std.debug.print(
        "Test summary: total={d} slow={d} failed={d} timed_out={d}\n",
        .{ total, slow, failed, timed_out },
    );
}

fn writeStatusFile(path: []const u8, label: []const u8, status: Status, duration_ms: u64) !void {
    const file = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    var buffer: [256]u8 = undefined;
    var writer = file.writer(&buffer);
    try writer.interface.print("{s}\t{s}\t{d}\n", .{ label, @tagName(status), duration_ms });
    try writer.interface.flush();
}

fn writeInput(child_stdin: std.fs.File, stdin_file: []const u8) !void {
    defer child_stdin.close();
    const file = try std.fs.cwd().openFile(stdin_file, .{});
    defer file.close();
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = try file.read(&buf);
        if (n == 0) break;
        try child_stdin.writeAll(buf[0..n]);
    }
}

fn relayOutput(ctx: RelayContext) !void {
    defer ctx.source.close();
    var buf: [4096]u8 = undefined;
    var capture = ctx.capture;
    const out_file = switch (ctx.target) {
        .stdout => std.fs.File.stdout(),
        .stderr => std.fs.File.stderr(),
    };
    var out_buffer: [4096]u8 = undefined;
    var out = out_file.writer(&out_buffer);
    while (true) {
        const n = try ctx.source.read(&buf);
        if (n == 0) break;
        if (capture) |*file| {
            try file.writeAll(buf[0..n]);
        }
        if (ctx.sink) |sink| {
            if (sink.list.items.len + n > max_case_output_bytes) {
                sink.overflowed.* = true;
            } else {
                try sink.list.appendSlice(sink.allocator, buf[0..n]);
            }
        }
        if (ctx.relay_to_tty) {
            try out.interface.writeAll(buf[0..n]);
        }
    }
    if (ctx.relay_to_tty) {
        try out.interface.flush();
    }
}

fn waitForChild(child: *std.process.Child, state: *WaitState) void {
    state.result = child.wait() catch |err| {
        state.err = err;
        state.done.store(true, .release);
        return;
    };
    state.done.store(true, .release);
}

fn printToTty(comptime fmt: []const u8, args: anytype) void {
    const file = std.fs.openFileAbsolute("/dev/tty", .{ .mode = .write_only }) catch return;
    defer file.close();
    var buffer: [512]u8 = undefined;
    var writer = file.writer(&buffer);
    writer.interface.print(fmt, args) catch return;
    writer.interface.flush() catch {};
}

/// Returns a copy of `input` with `blocked_fd=<digits>` rewritten to `blocked_fd=<fd>` and
/// `scope=0x<lowercase hex>` rewritten to `scope=<scope>`. A key with no digits after it is left
/// alone. The caller owns the result.
///
/// The scheduler's task dump names the raw descriptor a parked task waits on. The multiplexer
/// holds descriptors of its own, and kqueue and epoll take a different number of them, so the
/// value differs between platforms. The dump's scope grouping token is a raw pointer, so ASLR
/// makes it differ between runs.
fn normalizeStderr(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const fd_key = "blocked_fd=";
    const scope_key = "scope=0x";

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) {
        const rest = input[i..];

        if (std.mem.startsWith(u8, rest, fd_key)) {
            var end = fd_key.len;
            while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
            if (end > fd_key.len) {
                try out.appendSlice(allocator, "blocked_fd=<fd>");
                i += end;
                continue;
            }
        } else if (std.mem.startsWith(u8, rest, scope_key)) {
            var end = scope_key.len;
            while (end < rest.len and isLowerHex(rest[end])) end += 1;
            if (end > scope_key.len) {
                try out.appendSlice(allocator, "scope=<scope>");
                i += end;
                continue;
            }
        }

        try out.append(allocator, input[i]);
        i += 1;
    }

    return out.toOwnedSlice(allocator);
}

fn isLowerHex(c: u8) bool {
    return std.ascii.isDigit(c) or (c >= 'a' and c <= 'f');
}

const DiffOp = enum { keep, remove, add };

const diff_context = 3;

/// Splits `text` into lines that keep their trailing newline. A final line without a newline is
/// kept as is, so it compares unequal to the same text with a newline.
fn splitDiffLines(allocator: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer lines.deinit(allocator);

    var start: usize = 0;
    while (start < text.len) {
        const end = if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |nl| nl + 1 else text.len;
        try lines.append(allocator, text[start..end]);
        start = end;
    }

    return lines.toOwnedSlice(allocator);
}

/// The most edit rounds the diff searches. Its backtracking snapshots grow with the square of the
/// rounds, about 32 MB at this cap. A runaway case can print far more lines than any golden holds.
const max_diff_rounds = 2000;

/// Computes a shortest edit script between two line lists with the Myers O(ND) algorithm. The
/// result has one op per line of the merged sequence, in order. Returns `error.DiffTooLarge` when
/// the lists need more than `max_diff_rounds` edits.
fn diffOps(allocator: std.mem.Allocator, a: []const []const u8, b: []const []const u8) ![]DiffOp {
    const n: isize = @intCast(a.len);
    const m: isize = @intCast(b.len);
    const max: isize = n + m;
    // Diagonal k lives at v[k + offset]. One extra slot each side keeps v[k +/- 1] in range.
    const offset: isize = max + 1;

    const v = try allocator.alloc(isize, @intCast(2 * max + 3));
    defer allocator.free(v);
    @memset(v, 0);

    // trace[d] holds diagonals -d-1..d+1 as they stood before round d, at index k + d + 1.
    var trace: std.ArrayListUnmanaged([]isize) = .empty;
    defer {
        for (trace.items) |snap| allocator.free(snap);
        trace.deinit(allocator);
    }

    var found_d: isize = 0;
    search: {
        var d: isize = 0;
        while (d <= max) : (d += 1) {
            if (d > max_diff_rounds) return error.DiffTooLarge;

            const snap = try allocator.dupe(isize, v[@intCast(offset - d - 1)..@intCast(offset + d + 2)]);
            errdefer allocator.free(snap);
            try trace.append(allocator, snap);

            var k: isize = -d;
            while (k <= d) : (k += 2) {
                const down = k == -d or (k != d and v[@intCast(offset + k - 1)] < v[@intCast(offset + k + 1)]);
                var x: isize = if (down) v[@intCast(offset + k + 1)] else v[@intCast(offset + k - 1)] + 1;
                var y: isize = x - k;

                while (x < n and y < m and std.mem.eql(u8, a[@intCast(x)], b[@intCast(y)])) {
                    x += 1;
                    y += 1;
                }

                v[@intCast(offset + k)] = x;

                if (x >= n and y >= m) {
                    found_d = d;
                    break :search;
                }
            }
        }
    }

    var reversed: std.ArrayListUnmanaged(DiffOp) = .empty;
    errdefer reversed.deinit(allocator);

    var x: isize = n;
    var y: isize = m;
    var d: isize = found_d;
    while (d > 0) : (d -= 1) {
        const snap = trace.items[@intCast(d)];
        const k = x - y;
        const down = k == -d or (k != d and snap[@intCast(k - 1 + d + 1)] < snap[@intCast(k + 1 + d + 1)]);
        const prev_k = if (down) k + 1 else k - 1;
        const prev_x = snap[@intCast(prev_k + d + 1)];
        const prev_y = prev_x - prev_k;

        while (x > prev_x and y > prev_y) {
            try reversed.append(allocator, .keep);
            x -= 1;
            y -= 1;
        }

        try reversed.append(allocator, if (down) .add else .remove);
        x = prev_x;
        y = prev_y;
    }

    while (x > 0 and y > 0) {
        try reversed.append(allocator, .keep);
        x -= 1;
        y -= 1;
    }

    std.mem.reverse(DiffOp, reversed.items);
    return reversed.toOwnedSlice(allocator);
}

fn writeDiffLine(writer: *std.Io.Writer, prefix: u8, line: []const u8) !void {
    try writer.writeByte(prefix);
    try writer.writeAll(line);
    if (line.len == 0 or line[line.len - 1] != '\n') {
        try writer.writeAll("\n\\ No newline at end of file\n");
    }
}

fn writeHunkRange(writer: *std.Io.Writer, sign: u8, start: usize, len: usize) !void {
    // A zero-length range names the line before the hunk, so it prints the 0-based start. A
    // one-line range omits its length.
    const first = if (len == 0) start else start + 1;
    try writer.print(" {c}{d}", .{ sign, first });
    if (len != 1) try writer.print(",{d}", .{len});
}

/// Writes a `diff -u` style unified diff from `expected` to `actual`, with three lines of
/// context. Identical inputs write nothing. Lines compare as whole bytes, so a missing final
/// newline is a difference and gets the `\ No newline at end of file` marker.
fn writeUnifiedDiff(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    expected: []const u8,
    actual: []const u8,
    expected_label: []const u8,
    actual_label: []const u8,
) !void {
    if (std.mem.eql(u8, expected, actual)) return;

    const a = try splitDiffLines(allocator, expected);
    defer allocator.free(a);
    const b = try splitDiffLines(allocator, actual);
    defer allocator.free(b);
    try writer.print("--- {s}\n+++ {s}\n", .{ expected_label, actual_label });

    const ops = diffOps(allocator, a, b) catch |err| switch (err) {
        error.DiffTooLarge => {
            try writer.print(
                "(more than {d} line edits apart: {d} expected lines, {d} actual lines)\n",
                .{ max_diff_rounds, a.len, b.len },
            );
            return;
        },
        else => return err,
    };
    defer allocator.free(ops);

    // Line counts consumed from each side before ops[i].
    var a_pos: usize = 0;
    var b_pos: usize = 0;
    var i: usize = 0;
    while (i < ops.len) {
        if (ops[i] == .keep) {
            a_pos += 1;
            b_pos += 1;
            i += 1;
            continue;
        }

        const hunk_start = i - @min(i, diff_context);
        const lead = i - hunk_start;

        // Two changes share a hunk when the unchanged gap between them fits both contexts.
        var last_change = i;
        var j = i;
        while (j < ops.len) : (j += 1) {
            if (ops[j] != .keep) {
                last_change = j;
            } else if (j - last_change > 2 * diff_context) {
                break;
            }
        }
        const hunk_end = @min(ops.len, last_change + 1 + diff_context);

        const a_start = a_pos - lead;
        const b_start = b_pos - lead;
        var a_len: usize = 0;
        var b_len: usize = 0;
        for (ops[hunk_start..hunk_end]) |op| {
            if (op != .add) a_len += 1;
            if (op != .remove) b_len += 1;
        }

        try writer.writeAll("@@");
        try writeHunkRange(writer, '-', a_start, a_len);
        try writeHunkRange(writer, '+', b_start, b_len);
        try writer.writeAll(" @@\n");

        var ai = a_start;
        var bi = b_start;
        for (ops[hunk_start..hunk_end]) |op| {
            switch (op) {
                .keep => {
                    try writeDiffLine(writer, ' ', a[ai]);
                    ai += 1;
                    bi += 1;
                },
                .remove => {
                    try writeDiffLine(writer, '-', a[ai]);
                    ai += 1;
                },
                .add => {
                    try writeDiffLine(writer, '+', b[bi]);
                    bi += 1;
                },
            }
        }

        a_pos = ai;
        b_pos = bi;
        i = hunk_end;
    }
}

fn expectNormalized(input: []const u8, expected: []const u8) !void {
    const got = try normalizeStderr(std.testing.allocator, input);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(expected, got);
}

fn expectDiff(expected: []const u8, actual: []const u8, want: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeUnifiedDiff(std.testing.allocator, &out.writer, expected, actual, "exp", "act");
    try std.testing.expectEqualStrings(want, out.written());
}

test "normalizeStderr rewrites blocked_fd and scope" {
    try expectNormalized("blocked_fd=12", "blocked_fd=<fd>");
    try expectNormalized("scope=0xdeadbeef", "scope=<scope>");
    try expectNormalized(
        "a blocked_fd=3 b scope=0x1f2e c blocked_fd=45 scope=0xa\n",
        "a blocked_fd=<fd> b scope=<scope> c blocked_fd=<fd> scope=<scope>\n",
    );
}

test "normalizeStderr leaves keys without digits alone" {
    try expectNormalized("blocked_fd= x", "blocked_fd= x");
    try expectNormalized("blocked_fd=", "blocked_fd=");
    try expectNormalized("scope=0x", "scope=0x");
    try expectNormalized("scope=0xg", "scope=0xg");
    try expectNormalized("scope=12", "scope=12");
    try expectNormalized("blocked_fd=x7", "blocked_fd=x7");
}

test "normalizeStderr stops scope at the first non-lowercase-hex byte" {
    try expectNormalized("scope=0xabCD", "scope=<scope>CD");
    try expectNormalized("scope=0xAB", "scope=0xAB");
    try expectNormalized("blocked_fd=12ab", "blocked_fd=<fd>ab");
}

test "normalizeStderr keeps surrounding text and handles empty input" {
    try expectNormalized("", "");
    try expectNormalized("plain text\nno keys\n", "plain text\nno keys\n");
    try expectNormalized("[blocked_fd=7]{scope=0x9}", "[blocked_fd=<fd>]{scope=<scope>}");
}

test "writeUnifiedDiff prints nothing for identical inputs" {
    try expectDiff("", "", "");
    try expectDiff("a\nb\n", "a\nb\n", "");
    try expectDiff("a\nb", "a\nb", "");
}

test "writeUnifiedDiff pure insertion and deletion" {
    try expectDiff(
        "a\nb\nc\n",
        "a\nb\nX\nc\n",
        "--- exp\n+++ act\n@@ -1,3 +1,4 @@\n a\n b\n+X\n c\n",
    );
    try expectDiff(
        "a\nb\nX\nc\n",
        "a\nb\nc\n",
        "--- exp\n+++ act\n@@ -1,4 +1,3 @@\n a\n b\n-X\n c\n",
    );
}

test "writeUnifiedDiff changed middle line keeps three lines of context" {
    try expectDiff(
        "a\nb\nc\nd\ne\nf\ng\nh\ni\n",
        "a\nb\nc\nd\nX\nf\ng\nh\ni\n",
        "--- exp\n+++ act\n@@ -2,7 +2,7 @@\n b\n c\n d\n-e\n+X\n f\n g\n h\n",
    );
    try expectDiff("x\n", "y\n", "--- exp\n+++ act\n@@ -1 +1 @@\n-x\n+y\n");
}

test "writeUnifiedDiff splits distant changes and merges close ones" {
    const base = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\nm\nn\n";
    try expectDiff(
        base,
        "a\nb\nX\nd\ne\nf\ng\nh\ni\nY\nk\nl\nm\nn\n",
        "--- exp\n+++ act\n@@ -1,13 +1,13 @@\n a\n b\n-c\n+X\n d\n e\n f\n g\n h\n i\n-j\n+Y\n k\n l\n m\n",
    );
    try expectDiff(
        base,
        "a\nb\nX\nd\ne\nf\ng\nh\ni\nj\nY\nl\nm\nn\n",
        "--- exp\n+++ act\n@@ -1,6 +1,6 @@\n a\n b\n-c\n+X\n d\n e\n f\n" ++
            "@@ -8,7 +8,7 @@\n h\n i\n j\n-k\n+Y\n l\n m\n n\n",
    );
}

test "writeUnifiedDiff handles an empty side" {
    try expectDiff("", "a\nb\n", "--- exp\n+++ act\n@@ -0,0 +1,2 @@\n+a\n+b\n");
    try expectDiff("a\nb\n", "", "--- exp\n+++ act\n@@ -1,2 +0,0 @@\n-a\n-b\n");
}

test "writeUnifiedDiff marks a missing final newline on either side" {
    try expectDiff(
        "a\nb",
        "a\nc\n",
        "--- exp\n+++ act\n@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+c\n",
    );
    try expectDiff(
        "a\nb\n",
        "a\nb",
        "--- exp\n+++ act\n@@ -1,2 +1,2 @@\n a\n-b\n+b\n\\ No newline at end of file\n",
    );
    try expectDiff("", "a\nb", "--- exp\n+++ act\n@@ -0,0 +1,2 @@\n+a\n+b\n\\ No newline at end of file\n");
}

test "writeUnifiedDiff reports sizes instead of a diff past the edit cap" {
    var expected: std.ArrayListUnmanaged(u8) = .empty;
    defer expected.deinit(std.testing.allocator);
    var actual: std.ArrayListUnmanaged(u8) = .empty;
    defer actual.deinit(std.testing.allocator);

    for (0..max_diff_rounds) |n| {
        try expected.writer(std.testing.allocator).print("e{d}\n", .{n});
        try actual.writer(std.testing.allocator).print("a{d}\n", .{n});
    }

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeUnifiedDiff(std.testing.allocator, &out.writer, expected.items, actual.items, "exp", "act");

    try std.testing.expectEqualStrings(
        "--- exp\n+++ act\n(more than 2000 line edits apart: 2000 expected lines, 2000 actual lines)\n",
        out.written(),
    );
}

fn testRunOptions() RunOptions {
    return .{
        .label = "case",
        .timeout_secs = 1,
        .slow_ms = 1000,
        .print_slow = false,
        .status_file = "",
        .stdin_file = null,
        .stdout_file = null,
        .stderr_file = null,
        .relay_to_tty = false,
        .stderr_on_failure = false,
        .expect_exit = null,
        .expect_stdout = null,
        .expect_stderr = null,
        .normalize_stderr = false,
        .actual_label = "case.1z",
        .argv_start = 0,
    };
}

/// Runs compareStream against a golden holding `golden`, and returns what it reported.
fn compareWithGolden(golden: []const u8, actual: []const u8) ![]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "case.stdout.golden", .data = golden });
    const path = try tmp.dir.realpathAlloc(std.testing.allocator, "case.stdout.golden");
    defer std.testing.allocator.free(path);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try compareStream(std.testing.allocator, &out.writer, testRunOptions(), "stdout", .{ .file = path }, actual);
    return out.toOwnedSlice();
}

test "compareStream passes only on an exact match with the golden" {
    const same = try compareWithGolden("a\nb\n", "a\nb\n");
    defer std.testing.allocator.free(same);
    try std.testing.expectEqualStrings("", same);

    // A prefix of the golden, a missing final newline, and extra output all fail.
    for ([_][]const u8{ "a\n", "a\nb", "a\nb\nc\n" }) |actual| {
        const report = try compareWithGolden("a\nb\n", actual);
        defer std.testing.allocator.free(report);
        try std.testing.expect(std.mem.startsWith(u8, report, "FAIL: case stdout does not match "));
        try std.testing.expect(std.mem.indexOf(u8, report, "+++ actual: case.1z\n") != null);
    }
}

test "compareStream with no golden fails on any output" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try compareStream(std.testing.allocator, &out.writer, testRunOptions(), "stderr", .empty, "");
    try std.testing.expectEqualStrings("", out.written());

    try compareStream(std.testing.allocator, &out.writer, testRunOptions(), "stderr", .empty, "oops\n");
    try std.testing.expectEqualStrings(
        "FAIL: case stderr does not match (empty)\n" ++
            "--- expected: (empty)\n+++ actual: case.1z\n@@ -0,0 +1 @@\n+oops\n",
        out.written(),
    );
}

test "checkCase judges the exit code and normalizes stderr before comparing" {
    var opts = testRunOptions();
    opts.expect_exit = 3;
    opts.expect_stdout = .empty;
    opts.expect_stderr = .empty;

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const a = std.testing.allocator;
    const w = &out.writer;

    try std.testing.expect(try checkCase(a, w, opts, .{ .Exited = 3 }, .{ .stdout = "", .stderr = "" }));
    try std.testing.expectEqualStrings("", out.written());

    try std.testing.expect(!try checkCase(a, w, opts, .{ .Exited = 0 }, .{ .stdout = "", .stderr = "boom\n" }));
    try std.testing.expectEqualStrings(
        "FAIL: case exited with code 0, expected 3\n" ++
            "FAIL: case stderr does not match (empty)\n" ++
            "--- expected: (empty)\n+++ actual: case.1z\n@@ -0,0 +1 @@\n+boom\n" ++
            "--- stderr of the case ---\nboom\n",
        out.written(),
    );
    out.clearRetainingCapacity();

    try std.testing.expect(!try checkCase(a, w, opts, .{ .Signal = 9 }, .{ .stdout = "", .stderr = "" }));
    try std.testing.expectEqualStrings("FAIL: case was killed by signal 9\n", out.written());
    out.clearRetainingCapacity();

    // An overflowed stream fails on its size alone, even when its buffered part would match.
    try std.testing.expect(!try checkCase(a, w, opts, .{ .Exited = 3 }, .{
        .stdout = "",
        .stderr = "",
        .stdout_overflowed = true,
    }));
    try std.testing.expectEqualStrings("FAIL: case wrote more than 10485760 bytes to stdout\n", out.written());
    out.clearRetainingCapacity();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "case.stderr.golden", .data = "blocked_fd=<fd>\n" });
    const path = try tmp.dir.realpathAlloc(a, "case.stderr.golden");
    defer a.free(path);
    opts.expect_stderr = .{ .file = path };

    const unnormalized: CaseOutput = .{ .stdout = "", .stderr = "blocked_fd=12\n" };
    opts.normalize_stderr = true;
    try std.testing.expect(try checkCase(a, w, opts, .{ .Exited = 3 }, unnormalized));
    opts.normalize_stderr = false;
    try std.testing.expect(!try checkCase(a, w, opts, .{ .Exited = 3 }, unnormalized));
}
