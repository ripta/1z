const std = @import("std");
const builtin = @import("builtin");

const lock_order = @import("lock_order.zig");
const LockOrderTracker = lock_order.LockOrderTracker;

const is_freestanding = builtin.os.tag == .freestanding;

/// A word named the way the interpreter names it: the module that defines it, when it has one, and
/// its own name. It renders as `<module>/<word>`, or as the bare name for a module-less word.
///
/// Word ids are per context, so an identity is the only key that means the same thing in every
/// task. Both parts are borrowed for the length of one record call.
pub const Identity = struct {
    module: ?[]const u8 = null,
    name: []const u8,

    /// The identity a callback is charged to when its caller is not known.
    pub const unknown: Identity = .{ .name = "<unknown>" };
};

/// The kinds of callback from compiled code that carry a caller and a callee.
pub const CallKind = enum {
    /// Compiled code calls a word the interpreter runs, through `jitInterpretedCall`.
    interpreter_fallback,
    /// Compiled code calls a native. The JIT counts these in its instrumented native helper. AOT
    /// counts the ones that reach `jitNativeWordCall`.
    native_call,

    fn title(self: CallKind) []const u8 {
        return switch (self) {
            .interpreter_fallback => "Interpreter fallback calls",
            .native_call => "Native calls",
        };
    }

    fn coverage(self: CallKind) []const u8 {
        return switch (self) {
            .interpreter_fallback => "JIT (hybrid and eager) and AOT calls from compiled code into words that run in the interpreter.",
            .native_call => "JIT (hybrid and eager) native calls, and AOT calls to generic natives. AOT direct native " ++
                "wrappers are not callbacks and are not counted. The iterator operations are not counted yet.",
        };
    }
};

const call_kind_count = @typeInfo(CallKind).@"enum".fields.len;

/// How many pairs a section lists.
const top_pairs = 20;

/// Counters for calls from compiled code back into the interpreter or into natives, and for compiled
/// code that gave up and reran in the interpreter.
///
/// Each `Context` that runs with bail stats on owns one instance behind a null-checked pointer, as
/// `--profile` owns its sample buffer. A task records into its own counters, so workers never share
/// one. The counters own every name they key by, because a reaped task frees the bytes behind its
/// words' names. `drainInto` moves them into a longer-lived collection before that happens.
///
/// A call is keyed by its caller and callee identities, joined by a NUL byte. The rollups by caller
/// and by callee are derived from those pairs when the report prints.
pub const BailStats = struct {
    allocator: std.mem.Allocator,
    /// Calls by kind, keyed by an owned `caller NUL callee` string.
    calls: [call_kind_count]std.StringHashMapUnmanaged(u64) = .{ .{}, .{} },
    /// Compiled quotation bodies that bailed to the interpreter.
    quotation_bails: u64 = 0,
    /// Compiled word bodies that bailed, keyed by an owned copy of the word's identity string.
    word_bails: std.StringHashMapUnmanaged(u64) = .{},
    /// Where a key is composed before its lookup, so a repeat count allocates nothing.
    scratch: std.ArrayListUnmanaged(u8) = .{},

    pub fn init(allocator: std.mem.Allocator) BailStats {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *BailStats) void {
        self.freeNames();
        for (&self.calls) |*map| map.deinit(self.allocator);
        self.word_bails.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
    }

    fn freeNames(self: *BailStats) void {
        for (&self.calls) |*map| freeKeys(self.allocator, map);
        freeKeys(self.allocator, &self.word_bails);
    }

    fn freeKeys(allocator: std.mem.Allocator, map: *std.StringHashMapUnmanaged(u64)) void {
        var keys = map.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
    }

    /// Count one compiled word body that bailed.
    pub fn recordBail(self: *BailStats, word: Identity) void {
        self.scratch.clearRetainingCapacity();
        self.appendIdentity(word) catch return;
        self.addCount(&self.word_bails, self.scratch.items, 1);
    }

    pub fn recordQuotationBail(self: *BailStats) void {
        self.quotation_bails += 1;
    }

    /// Count one callback from `caller`'s compiled code to `callee`.
    pub fn recordCall(self: *BailStats, kind: CallKind, caller: Identity, callee: Identity) void {
        self.scratch.clearRetainingCapacity();
        self.appendIdentity(caller) catch return;
        self.scratch.append(self.allocator, 0) catch return;
        self.appendIdentity(callee) catch return;
        self.addCount(&self.calls[@intFromEnum(kind)], self.scratch.items, 1);
    }

    fn appendIdentity(self: *BailStats, id: Identity) std.mem.Allocator.Error!void {
        if (id.module) |m| {
            try self.scratch.appendSlice(self.allocator, m);
            try self.scratch.append(self.allocator, '/');
        }
        try self.scratch.appendSlice(self.allocator, id.name);
    }

    /// Add `count` to the key's entry. An allocation failure drops the count, since a diagnostic
    /// counter must not fail the program it measures.
    fn addCount(self: *BailStats, map: *std.StringHashMapUnmanaged(u64), key: []const u8, count: u64) void {
        if (map.getPtr(key)) |existing| {
            existing.* += count;
            return;
        }

        const owned = self.allocator.dupe(u8, key) catch return;
        map.put(self.allocator, owned, count) catch self.allocator.free(owned);
    }

    pub fn isEmpty(self: *const BailStats) bool {
        for (self.calls) |map| {
            if (map.count() != 0) return false;
        }
        return self.quotation_bails == 0 and self.word_bails.count() == 0;
    }

    /// Move every count into `dest` and leave `self` empty.
    ///
    /// Names are copied onto `dest`'s allocator, so `dest` outlives the context that `self` belongs
    /// to. Draining twice never counts anything twice.
    pub fn drainInto(self: *BailStats, dest: *BailStats) void {
        dest.quotation_bails += self.quotation_bails;
        self.quotation_bails = 0;

        for (&self.calls, &dest.calls) |*src_map, *dest_map| {
            var it = src_map.iterator();
            while (it.next()) |kv| dest.addCount(dest_map, kv.key_ptr.*, kv.value_ptr.*);
        }

        var it = self.word_bails.iterator();
        while (it.next()) |kv| dest.addCount(&dest.word_bails, kv.key_ptr.*, kv.value_ptr.*);

        self.freeNames();
        for (&self.calls) |*map| map.clearRetainingCapacity();
        self.word_bails.clearRetainingCapacity();
    }

    pub fn totalCalls(self: *const BailStats, kind: CallKind) u64 {
        return sumValues(&self.calls[@intFromEnum(kind)]);
    }

    pub fn totalWordBails(self: *const BailStats) u64 {
        return sumValues(&self.word_bails);
    }

    fn sumValues(map: *const std.StringHashMapUnmanaged(u64)) u64 {
        var total: u64 = 0;
        var it = map.valueIterator();
        while (it.next()) |count| total += count.*;
        return total;
    }

    const Row = struct {
        first: []const u8,
        second: []const u8 = "",
        count: u64,

        fn before(_: void, a: Row, b: Row) bool {
            if (a.count != b.count) return a.count > b.count;
            const by_first = std.mem.order(u8, a.first, b.first);
            if (by_first != .eq) return by_first == .lt;
            return std.mem.lessThan(u8, a.second, b.second);
        }
    };

    /// Write the report text. Rows sort by count descending, then by name, so equal counts print
    /// in a stable order.
    pub fn format(self: *const BailStats, allocator: std.mem.Allocator, writer: anytype) !void {
        try writer.writeAll("\n=== BAIL STATS ===\n");
        try writer.writeAll(
            "Callbacks and bails from compiled code, counted by word. A callback made by an inlined " ++
                "body is charged to the word it was inlined into.\n",
        );

        inline for (@typeInfo(CallKind).@"enum".fields) |field| {
            const kind: CallKind = @enumFromInt(field.value);
            try self.formatCalls(allocator, writer, kind);
        }

        try self.formatWordBails(allocator, writer);

        try writer.print("\n--- Quotation bails: {d} ---\n", .{self.quotation_bails});
        try writer.writeAll("Covers: compiled quotation bodies in JIT (hybrid and eager) and AOT that gave up and reran in the interpreter. " ++
            "Not keyed by word.\n");

        try writer.writeAll("=== END BAIL STATS ===\n");
    }

    fn formatCalls(self: *const BailStats, allocator: std.mem.Allocator, writer: anytype, kind: CallKind) !void {
        const map = &self.calls[@intFromEnum(kind)];
        const total = self.totalCalls(kind);

        try writer.print("\n--- {s}: {d} ---\n", .{ kind.title(), total });
        try writer.print("Covers: {s} Zero means none were made.\n", .{kind.coverage()});
        if (total == 0) return;

        var pairs: std.ArrayListUnmanaged(Row) = .{};
        defer pairs.deinit(allocator);
        var by_callee: std.StringHashMapUnmanaged(u64) = .{};
        defer by_callee.deinit(allocator);
        var by_caller: std.StringHashMapUnmanaged(u64) = .{};
        defer by_caller.deinit(allocator);

        var it = map.iterator();
        while (it.next()) |kv| {
            const split = std.mem.indexOfScalar(u8, kv.key_ptr.*, 0) orelse continue;
            const caller = kv.key_ptr.*[0..split];
            const callee = kv.key_ptr.*[split + 1 ..];
            const count = kv.value_ptr.*;

            try pairs.append(allocator, .{ .first = caller, .second = callee, .count = count });
            (try by_callee.getOrPutValue(allocator, callee, 0)).value_ptr.* += count;
            (try by_caller.getOrPutValue(allocator, caller, 0)).value_ptr.* += count;
        }

        try writeRollup(allocator, writer, "By callee:", &by_callee);
        try writeRollup(allocator, writer, "By caller:", &by_caller);

        std.mem.sort(Row, pairs.items, {}, Row.before);
        try writer.print("Top {d} pairs, caller to callee:\n", .{top_pairs});
        for (pairs.items[0..@min(pairs.items.len, top_pairs)]) |row| {
            try writer.print("  {s} -> {s}: {d}\n", .{ row.first, row.second, row.count });
        }
    }

    fn writeRollup(allocator: std.mem.Allocator, writer: anytype, title: []const u8, map: *const std.StringHashMapUnmanaged(u64)) !void {
        const rows = try allocator.alloc(Row, map.count());
        defer allocator.free(rows);

        var i: usize = 0;
        var it = map.iterator();
        while (it.next()) |kv| : (i += 1) rows[i] = .{ .first = kv.key_ptr.*, .count = kv.value_ptr.* };
        std.mem.sort(Row, rows, {}, Row.before);

        try writer.print("{s}\n", .{title});
        for (rows) |row| try writer.print("  {s}: {d}\n", .{ row.first, row.count });
    }

    fn formatWordBails(self: *const BailStats, allocator: std.mem.Allocator, writer: anytype) !void {
        const total = self.totalWordBails();

        try writer.print("\n--- Word bails: {d} ---\n", .{total});
        try writer.writeAll(
            "Covers: compiled word bodies in JIT (hybrid and eager) and AOT that gave up. The word named is " ++
                "the one whose compiled code was entered from the interpreter or from the program's entry. " ++
                "Zero means none bailed.\n",
        );
        if (total == 0) return;

        try writeRollup(allocator, writer, "By word:", &self.word_bails);
    }

    /// Print the report to stderr. A freestanding build has no stderr, and has no bail stats.
    pub fn printReport(self: *const BailStats) void {
        if (is_freestanding) return;

        var buf: std.ArrayListUnmanaged(u8) = .{};
        defer buf.deinit(self.allocator);

        self.format(self.allocator, buf.writer(self.allocator)) catch return;

        const stderr_file: std.fs.File = .stderr();
        stderr_file.writeAll(buf.items) catch {};
    }
};

/// The process-wide collection that every context's counters drain into.
///
/// Workers reap tasks concurrently, so a drain holds the mutex. The root context's own counters
/// stay out of the sink until the report, because the main thread records into them without a
/// lock while workers drain.
pub const Sink = struct {
    mutex: std.Thread.Mutex = .{},
    stats: BailStats,
    tracker: *LockOrderTracker,

    pub fn init(allocator: std.mem.Allocator, tracker: *LockOrderTracker) Sink {
        return .{ .stats = BailStats.init(allocator), .tracker = tracker };
    }

    pub fn deinit(self: *Sink) void {
        self.stats.deinit();
    }

    /// Move every count in `src` into the sink and leave `src` empty.
    pub fn absorb(self: *Sink, src: *BailStats) void {
        if (src.isEmpty()) return;

        self.tracker.acquire(.bail_stats);
        defer self.tracker.release(.bail_stats);
        self.mutex.lock();
        defer self.mutex.unlock();

        src.drainInto(&self.stats);
    }

    pub fn printReport(self: *Sink) void {
        self.tracker.acquire(.bail_stats);
        defer self.tracker.release(.bail_stats);
        self.mutex.lock();
        defer self.mutex.unlock();

        self.stats.printReport();
    }
};

test "recordBail owns the name it counts under" {
    var stats = BailStats.init(std.testing.allocator);
    defer stats.deinit();

    const name = try std.testing.allocator.dupe(u8, "lexer-step");
    stats.recordBail(.{ .name = name });
    @memset(name, 'x');
    std.testing.allocator.free(name);

    stats.recordBail(.{ .name = "lexer-step" });
    try std.testing.expectEqual(@as(u64, 2), stats.word_bails.get("lexer-step").?);
    try std.testing.expectEqual(@as(u64, 2), stats.totalWordBails());
}

test "a module-qualified identity keys apart from a bare word of the same name" {
    var stats = BailStats.init(std.testing.allocator);
    defer stats.deinit();

    stats.recordBail(.{ .module = "lexer", .name = "step" });
    stats.recordBail(.{ .name = "step" });
    stats.recordBail(.{ .module = "lexer", .name = "step" });

    try std.testing.expectEqual(@as(u64, 2), stats.word_bails.get("lexer/step").?);
    try std.testing.expectEqual(@as(u64, 1), stats.word_bails.get("step").?);
}

test "recordCall keys a call by its caller and callee, per kind" {
    var stats = BailStats.init(std.testing.allocator);
    defer stats.deinit();

    stats.recordCall(.interpreter_fallback, .{ .name = "a" }, .{ .module = "m", .name = "b" });
    stats.recordCall(.interpreter_fallback, .{ .name = "a" }, .{ .module = "m", .name = "b" });
    stats.recordCall(.native_call, .{ .name = "a" }, .{ .name = "b" });

    try std.testing.expectEqual(@as(u64, 2), stats.calls[@intFromEnum(CallKind.interpreter_fallback)].get("a\x00m/b").?);
    try std.testing.expectEqual(@as(u64, 1), stats.calls[@intFromEnum(CallKind.native_call)].get("a\x00b").?);
    try std.testing.expectEqual(@as(u64, 2), stats.totalCalls(.interpreter_fallback));
    try std.testing.expectEqual(@as(u64, 1), stats.totalCalls(.native_call));
}

test "drainInto moves counts with copied names and leaves the source empty" {
    var src = BailStats.init(std.testing.allocator);
    defer src.deinit();
    var dest = BailStats.init(std.testing.allocator);
    defer dest.deinit();

    src.recordCall(.interpreter_fallback, .{ .name = "x" }, .{ .name = "y" });
    src.recordCall(.native_call, .{ .name = "x" }, .{ .name = "z" });
    src.recordQuotationBail();
    src.recordBail(.{ .name = "alpha" });
    dest.recordCall(.interpreter_fallback, .{ .name = "x" }, .{ .name = "y" });
    dest.recordBail(.{ .name = "alpha" });
    dest.recordBail(.{ .name = "beta" });

    src.drainInto(&dest);

    try std.testing.expect(src.isEmpty());
    try std.testing.expectEqual(@as(u64, 2), dest.calls[@intFromEnum(CallKind.interpreter_fallback)].get("x\x00y").?);
    try std.testing.expectEqual(@as(u64, 1), dest.calls[@intFromEnum(CallKind.native_call)].get("x\x00z").?);
    try std.testing.expectEqual(@as(u64, 1), dest.quotation_bails);
    try std.testing.expectEqual(@as(u64, 2), dest.word_bails.get("alpha").?);
    try std.testing.expectEqual(@as(u64, 1), dest.word_bails.get("beta").?);

    src.drainInto(&dest);
    try std.testing.expectEqual(@as(u64, 2), dest.calls[@intFromEnum(CallKind.interpreter_fallback)].get("x\x00y").?);
    try std.testing.expectEqual(@as(u64, 2), dest.word_bails.get("alpha").?);
}

test "format sections each kind, rolls up by callee and caller, and sorts by count then name" {
    var stats = BailStats.init(std.testing.allocator);
    defer stats.deinit();

    stats.recordCall(.interpreter_fallback, .{ .name = "main" }, .{ .module = "strings", .name = "join" });
    stats.recordCall(.interpreter_fallback, .{ .name = "main" }, .{ .module = "strings", .name = "join" });
    stats.recordCall(.interpreter_fallback, .{ .name = "helper" }, .{ .module = "strings", .name = "join" });
    stats.recordCall(.interpreter_fallback, .{ .name = "helper" }, .{ .name = "zeta" });
    stats.recordQuotationBail();
    stats.recordBail(.{ .name = "zeta" });
    stats.recordBail(.{ .name = "alpha" });
    stats.recordBail(.{ .name = "big" });
    stats.recordBail(.{ .name = "big" });

    var buf: std.ArrayListUnmanaged(u8) = .{};
    defer buf.deinit(std.testing.allocator);
    try stats.format(std.testing.allocator, buf.writer(std.testing.allocator));

    try std.testing.expectEqualStrings(
        \\
        \\=== BAIL STATS ===
        \\Callbacks and bails from compiled code, counted by word. A callback made by an inlined body is charged to the word it was inlined into.
        \\
        \\--- Interpreter fallback calls: 4 ---
        \\Covers: JIT (hybrid and eager) and AOT calls from compiled code into words that run in the interpreter. Zero means none were made.
        \\By callee:
        \\  strings/join: 3
        \\  zeta: 1
        \\By caller:
        \\  helper: 2
        \\  main: 2
        \\Top 20 pairs, caller to callee:
        \\  main -> strings/join: 2
        \\  helper -> strings/join: 1
        \\  helper -> zeta: 1
        \\
        \\--- Native calls: 0 ---
        \\Covers: JIT (hybrid and eager) native calls, and AOT calls to generic natives. AOT direct native wrappers are not callbacks and are not counted. The iterator operations are not counted yet. Zero means none were made.
        \\
        \\--- Word bails: 4 ---
        \\Covers: compiled word bodies in JIT (hybrid and eager) and AOT that gave up. The word named is the one whose compiled code was entered from the interpreter or from the program's entry. Zero means none bailed.
        \\By word:
        \\  big: 2
        \\  alpha: 1
        \\  zeta: 1
        \\
        \\--- Quotation bails: 1 ---
        \\Covers: compiled quotation bodies in JIT (hybrid and eager) and AOT that gave up and reran in the interpreter. Not keyed by word.
        \\=== END BAIL STATS ===
        \\
    , buf.items);
}

test "format lists only the top 20 pairs but rolls up every one" {
    var stats = BailStats.init(std.testing.allocator);
    defer stats.deinit();

    var i: usize = 0;
    while (i < 25) : (i += 1) {
        var name_buf: [16]u8 = undefined;
        const callee = try std.fmt.bufPrint(&name_buf, "callee-{d:0>2}", .{i});
        stats.recordCall(.native_call, .{ .name = "caller" }, .{ .name = callee });
    }

    var buf: std.ArrayListUnmanaged(u8) = .{};
    defer buf.deinit(std.testing.allocator);
    try stats.format(std.testing.allocator, buf.writer(std.testing.allocator));

    const pairs_at = std.mem.indexOf(u8, buf.items, "Top 20 pairs").?;
    const pair_lines = std.mem.count(u8, buf.items[pairs_at..], "caller -> callee-");
    try std.testing.expectEqual(@as(usize, 20), pair_lines);

    const rollup = std.mem.count(u8, buf.items[0..pairs_at], "  callee-");
    try std.testing.expectEqual(@as(usize, 25), rollup);
}
