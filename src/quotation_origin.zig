const std = @import("std");
const builtin = @import("builtin");

const AtomicSlotMap = @import("atomic_slot_map.zig").AtomicSlotMap;
const value_mod = @import("value.zig");

const Module = value_mod.Module;

/// Where one quotation literal was written: the word that encloses it and its line and column.
///
/// A literal's origin names a quotation in bail stats. Source position alone is no key, because a
/// body that `curry` builds has no position of its own and an AOT body carries no file.
///
/// The enclosing word is known when `;` defines it, but its module is not known until the module
/// is final. The module therefore starts null and is set once, by the module finalization that
/// stamps the same body. A reader resolves the name only when it prints or keys a count.
pub const Site = struct {
    /// The enclosing word's bare name, or the identity of a top-level literal. For a site built
    /// from an AOT image the module is already part of the text and `module` stays null.
    word: []const u8,
    line: u32,
    column: u32,
    module_addr: std.atomic.Value(usize) = .init(0),

    /// Record the defining module the first time one is known.
    pub fn bindModule(self: *Site, module: *const Module) void {
        _ = self.module_addr.cmpxchgStrong(0, @intFromPtr(module), .release, .monotonic);
    }

    /// The module bound onto this site, or null before module finalization.
    pub fn boundModule(self: *const Site) ?*const Module {
        const addr = self.module_addr.load(.acquire);
        if (addr == 0) return null;
        return @ptrFromInt(addr);
    }

    /// Append `<module>/<word>/quot@<line>:<column>`, or `<word>/quot@<line>:<column>` when no
    /// real module names the word. A synthetic scope module is no real module.
    pub fn render(self: *const Site, out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
        if (self.boundModule()) |m| {
            if (m.name.len > 0 and m.name[0] != '<') {
                try out.appendSlice(allocator, m.name);
                try out.append(allocator, '/');
            }
        }

        try out.appendSlice(allocator, self.word);

        var buf: [48]u8 = undefined;
        const tail = std.fmt.bufPrint(&buf, "/quot@{d}:{d}", .{ self.line, self.column }) catch unreachable;
        try out.appendSlice(allocator, tail);
    }
};

/// The origin a closure carries: one site for a `curry` product, and the sites of its bases in
/// order for a `compose` product. Nested compositions flatten into one list.
///
/// The sites are borrowed from the store that holds them. The slice itself belongs to the closure.
pub const Origin = []const *const Site;

/// Append a whole origin, its sites joined by ` + `.
pub fn renderOrigin(origin: Origin, out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
    for (origin, 0..) |site, i| {
        if (i != 0) try out.appendSlice(allocator, " + ");
        try site.render(out, allocator);
    }
}

/// Write-once map, one layer per load owner, from a body's instruction-slice pointer to the site
/// it was written at.
///
/// It follows `QuotationSourceStore`: a key must outlive the layer it enters, so only a body that
/// the load owner's arena owns may be stamped. A body a closure owns never enters. It carries its
/// origin on the value instead.
///
/// The first stamp for a body wins. A body can be reached again, since `;` walks every literal of
/// a definition and a reexport reprocesses the same bodies. Two definitions can also share one
/// literal body, as `use` and the word that validates it do, so a second word is not an error.
/// A second stamp at another position means a key outlived its body, and a Debug build says so.
pub const QuotationOriginStore = struct {
    map: AtomicSlotMap(?*Site),

    /// Owned sites. Guarded by `write_mu`.
    sites: std.ArrayListUnmanaged(*Site) = .{},

    write_mu: std.Thread.Mutex = .{},

    const initial_capacity: usize = 1024;

    pub fn init(allocator: std.mem.Allocator, parent: ?*const QuotationOriginStore) error{OutOfMemory}!QuotationOriginStore {
        const map = try AtomicSlotMap(?*Site).initLayered(
            allocator,
            initial_capacity,
            if (parent) |p| &p.map else null,
        );
        return .{ .map = map };
    }

    pub fn deinit(self: *QuotationOriginStore) void {
        const allocator = self.map.allocator;

        for (self.sites.items) |site| {
            allocator.free(site.word);
            allocator.destroy(site);
        }
        self.sites.deinit(allocator);

        self.map.deinit();
    }

    /// The site the body at `key` was written at, or null when it was never stamped.
    pub fn lookup(self: *const QuotationOriginStore, key: usize) ?*Site {
        return self.map.lookup(key);
    }

    /// Record the site of the body at `key`, unless it already has one. Reports whether this call
    /// recorded it.
    pub fn stamp(self: *QuotationOriginStore, key: usize, word: []const u8, line: usize, column: usize) error{OutOfMemory}!bool {
        std.debug.assert(key != 0);

        self.write_mu.lock();
        defer self.write_mu.unlock();

        if (self.map.lookup(key)) |existing| {
            if (comptime builtin.mode == .Debug) {
                if (existing.line != line or existing.column != column) {
                    std.debug.panic(
                        "quotation origin for 0x{x} is {s}@{d}:{d}, and a stamp names {s}@{d}:{d}",
                        .{ key, existing.word, existing.line, existing.column, word, line, column },
                    );
                }
            }
            return false;
        }

        const allocator = self.map.allocator;

        const text = try allocator.dupe(u8, word);
        errdefer allocator.free(text);

        const site = try allocator.create(Site);
        errdefer allocator.destroy(site);
        site.* = .{ .word = text, .line = @intCast(line), .column = @intCast(column) };

        try self.sites.append(allocator, site);
        errdefer _ = self.sites.pop();

        _ = try self.map.insert(key, site);
        return true;
    }

    /// Whether this layer, parents excluded, owns `site`. Debug assertions only.
    pub fn ownsSite(self: *QuotationOriginStore, site: *const Site) bool {
        self.write_mu.lock();
        defer self.write_mu.unlock();

        for (self.sites.items) |owned| {
            if (owned == site) return true;
        }
        return false;
    }

    /// Occupied slot count. Diagnostics and tests.
    pub fn count(self: *QuotationOriginStore) usize {
        self.write_mu.lock();
        defer self.write_mu.unlock();
        return self.map.count();
    }
};

const testing = std.testing;

test "QuotationOriginStore: a stamped body resolves to its site" {
    var store = try QuotationOriginStore.init(testing.allocator, null);
    defer store.deinit();

    try testing.expect(try store.stamp(0x1000, "step", 12, 5));

    const site = store.lookup(0x1000).?;
    try testing.expectEqualStrings("step", site.word);
    try testing.expectEqual(@as(u32, 12), site.line);
    try testing.expectEqual(@as(u32, 5), site.column);
    try testing.expect(store.lookup(0x2000) == null);
    try testing.expectEqual(@as(usize, 1), store.count());
}

test "QuotationOriginStore: the first stamp wins, and a second word at the same position is quiet" {
    var store = try QuotationOriginStore.init(testing.allocator, null);
    defer store.deinit();

    try testing.expect(try store.stamp(0x1000, "step", 12, 5));
    try testing.expect(!try store.stamp(0x1000, "step", 12, 5));
    try testing.expect(!try store.stamp(0x1000, "other", 12, 5));
    try testing.expectEqualStrings("step", store.lookup(0x1000).?.word);
    try testing.expectEqual(@as(usize, 1), store.count());
}

test "QuotationOriginStore: a layer reads through its parent and refuses a held key" {
    var base = try QuotationOriginStore.init(testing.allocator, null);
    defer base.deinit();
    var layer = try QuotationOriginStore.init(testing.allocator, &base);
    defer layer.deinit();

    try testing.expect(try base.stamp(0x1000, "base", 1, 1));
    try testing.expect(try layer.stamp(0x2000, "layer", 2, 2));

    try testing.expectEqualStrings("base", layer.lookup(0x1000).?.word);
    try testing.expectEqualStrings("layer", layer.lookup(0x2000).?.word);
    try testing.expect(base.lookup(0x2000) == null);
    try testing.expect(!try layer.stamp(0x1000, "base", 1, 1));
    try testing.expectEqual(@as(usize, 1), layer.count());
}

test "Site: the module binds once and renders as a prefix, except for a synthetic scope" {
    var store = try QuotationOriginStore.init(testing.allocator, null);
    defer store.deinit();

    _ = try store.stamp(0x1000, "step", 3, 7);
    const site = store.lookup(0x1000).?;

    var out: std.ArrayListUnmanaged(u8) = .{};
    defer out.deinit(testing.allocator);

    try site.render(&out, testing.allocator);
    try testing.expectEqualStrings("step/quot@3:7", out.items);

    var first: Module = .{ .name = "lexer", .words = .{} };
    var second: Module = .{ .name = "other", .words = .{} };
    site.bindModule(&first);
    site.bindModule(&second);

    out.clearRetainingCapacity();
    try site.render(&out, testing.allocator);
    try testing.expectEqualStrings("lexer/step/quot@3:7", out.items);

    _ = try store.stamp(0x2000, "helper", 1, 1);
    var scope: Module = .{ .name = "<local-scope>", .words = .{} };
    const scoped = store.lookup(0x2000).?;
    scoped.bindModule(&scope);

    out.clearRetainingCapacity();
    try scoped.render(&out, testing.allocator);
    try testing.expectEqualStrings("helper/quot@1:1", out.items);
}

test "renderOrigin joins a composition's sites in order" {
    var store = try QuotationOriginStore.init(testing.allocator, null);
    defer store.deinit();

    _ = try store.stamp(0x1000, "a", 1, 1);
    _ = try store.stamp(0x2000, "b", 2, 2);

    const origin: Origin = &.{ store.lookup(0x1000).?, store.lookup(0x2000).? };

    var out: std.ArrayListUnmanaged(u8) = .{};
    defer out.deinit(testing.allocator);
    try renderOrigin(origin, &out, testing.allocator);
    try testing.expectEqualStrings("a/quot@1:1 + b/quot@2:2", out.items);
}
