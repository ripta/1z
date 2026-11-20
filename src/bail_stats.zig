const std = @import("std");
const builtin = @import("builtin");

const lock_order = @import("lock_order.zig");
const LockOrderTracker = lock_order.LockOrderTracker;

const is_freestanding = builtin.os.tag == .freestanding;

/// Counters for calls from compiled code back into the interpreter, and for compiled code that
/// gave up and reran in the interpreter.
///
/// Each `Context` that runs with bail stats on owns one instance behind a null-checked pointer, as
/// `--profile` owns its sample buffer. A task records into its own counters, so workers never share
/// one. The counters own their word names, because a reaped task frees the bytes behind its words'
/// names. `drainInto` moves them into a longer-lived collection before that happens.
pub const BailStats = struct {
    allocator: std.mem.Allocator,
    /// Callbacks that `jitInterpretedCall` and `jitNativeWordCall` dispatch from compiled code.
    interpreted_calls: u64 = 0,
    /// Compiled quotation bodies that bailed to the interpreter.
    quotation_bails: u64 = 0,
    /// Compiled word bodies that bailed, keyed by an owned copy of the word's display name.
    word_bails: std.StringHashMapUnmanaged(u64) = .{},

    pub fn init(allocator: std.mem.Allocator) BailStats {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *BailStats) void {
        self.freeNames();
        self.word_bails.deinit(self.allocator);
    }

    fn freeNames(self: *BailStats) void {
        var keys = self.word_bails.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
    }

    pub fn recordBail(self: *BailStats, word_name: []const u8) void {
        self.addWordBails(word_name, 1);
    }

    pub fn recordQuotationBail(self: *BailStats) void {
        self.quotation_bails += 1;
    }

    pub fn recordInterpretedCall(self: *BailStats) void {
        self.interpreted_calls += 1;
    }

    /// Add `count` bails to the named word. An allocation failure drops the count, since a
    /// diagnostic counter must not fail the program it measures.
    fn addWordBails(self: *BailStats, word_name: []const u8, count: u64) void {
        if (self.word_bails.getPtr(word_name)) |existing| {
            existing.* += count;
            return;
        }

        const owned = self.allocator.dupe(u8, word_name) catch return;
        self.word_bails.put(self.allocator, owned, count) catch self.allocator.free(owned);
    }

    pub fn isEmpty(self: *const BailStats) bool {
        return self.interpreted_calls == 0 and self.quotation_bails == 0 and self.word_bails.count() == 0;
    }

    /// Move every count into `dest` and leave `self` empty.
    ///
    /// Names are copied onto `dest`'s allocator, so `dest` outlives the context that `self` belongs
    /// to. Draining twice never counts anything twice.
    pub fn drainInto(self: *BailStats, dest: *BailStats) void {
        dest.interpreted_calls += self.interpreted_calls;
        dest.quotation_bails += self.quotation_bails;
        self.interpreted_calls = 0;
        self.quotation_bails = 0;

        var it = self.word_bails.iterator();
        while (it.next()) |kv| dest.addWordBails(kv.key_ptr.*, kv.value_ptr.*);

        self.freeNames();
        self.word_bails.clearRetainingCapacity();
    }

    pub fn totalWordBails(self: *const BailStats) u64 {
        var total: u64 = 0;
        var it = self.word_bails.valueIterator();
        while (it.next()) |count| total += count.*;
        return total;
    }

    const Row = struct {
        name: []const u8,
        count: u64,

        fn before(_: void, a: Row, b: Row) bool {
            if (a.count != b.count) return a.count > b.count;
            return std.mem.lessThan(u8, a.name, b.name);
        }
    };

    /// Write the report text. Rows sort by count descending, then by name, so equal counts print
    /// in a stable order.
    pub fn format(self: *const BailStats, allocator: std.mem.Allocator, writer: anytype) !void {
        try writer.writeAll("\n=== BAIL STATS ===\n");
        try writer.print("Total interpreter fallback calls: {d}\n", .{self.interpreted_calls});
        try writer.print("Total quotation bails: {d}\n", .{self.quotation_bails});

        const total = self.totalWordBails();
        try writer.print("Total word bails: {d}\n", .{total});

        if (total > 0) {
            const rows = try allocator.alloc(Row, self.word_bails.count());
            defer allocator.free(rows);

            var i: usize = 0;
            var it = self.word_bails.iterator();
            while (it.next()) |kv| : (i += 1) {
                rows[i] = .{ .name = kv.key_ptr.*, .count = kv.value_ptr.* };
            }
            std.mem.sort(Row, rows, {}, Row.before);

            try writer.writeAll("\nPer-word bail counts:\n");
            for (rows) |row| try writer.print("  {s}: {d} bails\n", .{ row.name, row.count });
        }

        try writer.writeAll("=== END BAIL STATS ===\n");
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
    stats.recordBail(name);
    @memset(name, 'x');
    std.testing.allocator.free(name);

    stats.recordBail("lexer-step");
    try std.testing.expectEqual(@as(u64, 2), stats.word_bails.get("lexer-step").?);
    try std.testing.expectEqual(@as(u64, 2), stats.totalWordBails());
}

test "drainInto moves counts with copied names and leaves the source empty" {
    var src = BailStats.init(std.testing.allocator);
    defer src.deinit();
    var dest = BailStats.init(std.testing.allocator);
    defer dest.deinit();

    src.recordInterpretedCall();
    src.recordInterpretedCall();
    src.recordQuotationBail();
    src.recordBail("alpha");
    dest.recordBail("alpha");
    dest.recordBail("beta");

    src.drainInto(&dest);

    try std.testing.expect(src.isEmpty());
    try std.testing.expectEqual(@as(u64, 2), dest.interpreted_calls);
    try std.testing.expectEqual(@as(u64, 1), dest.quotation_bails);
    try std.testing.expectEqual(@as(u64, 2), dest.word_bails.get("alpha").?);
    try std.testing.expectEqual(@as(u64, 1), dest.word_bails.get("beta").?);

    src.drainInto(&dest);
    try std.testing.expectEqual(@as(u64, 2), dest.interpreted_calls);
    try std.testing.expectEqual(@as(u64, 2), dest.word_bails.get("alpha").?);
}

test "format prints totals and sorts rows by count then name" {
    var stats = BailStats.init(std.testing.allocator);
    defer stats.deinit();

    stats.recordInterpretedCall();
    stats.recordQuotationBail();
    stats.recordBail("zeta");
    stats.recordBail("alpha");
    stats.recordBail("big");
    stats.recordBail("big");

    var buf: std.ArrayListUnmanaged(u8) = .{};
    defer buf.deinit(std.testing.allocator);
    try stats.format(std.testing.allocator, buf.writer(std.testing.allocator));

    try std.testing.expectEqualStrings(
        \\
        \\=== BAIL STATS ===
        \\Total interpreter fallback calls: 1
        \\Total quotation bails: 1
        \\Total word bails: 4
        \\
        \\Per-word bail counts:
        \\  big: 2 bails
        \\  alpha: 1 bails
        \\  zeta: 1 bails
        \\=== END BAIL STATS ===
        \\
    , buf.items);
}
