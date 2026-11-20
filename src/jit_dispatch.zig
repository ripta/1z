const std = @import("std");
const Allocator = std.mem.Allocator;
const JitBuffer = @import("ffi/ir.zig").JitBuffer;
const pic_mod = @import("pic.zig");
const PicTable = pic_mod.PicTable;
const PolymorphicCache = pic_mod.PolymorphicCache;
const dictionary_mod = @import("dictionary.zig");
const StackEffect = @import("stack_effect.zig").StackEffect;
const Module = @import("value.zig").Module;

/// Cached per-word data letting `jitNativeWordCall` dispatch a hosted-AOT
/// native word with zero dictionary lookups. Populated exactly once, at
/// process startup, by `capi.registerNativeLeaf` resolving the word's
/// dictionary slot; thereafter `jitNativeWordCall` reads it as a pure
/// word_id-indexed pointer dereference.
pub const NativeLeafData = struct {
    fn_ptr: dictionary_mod.NativeFn,
    /// Mirrors `WordDefinition.dispatch_id`; passed to `tryDispatchGenericById`.
    dispatch_id: u64,
    /// Borrowed from the definition this leaf was resolved from. The definition boxes its own
    /// effect on a context arena, so the pointer is valid for the process's lifetime whether the
    /// leaf came from the dictionary or from a module's word map.
    stack_effect: ?*const StackEffect,
    source_file: ?[]const u8,
};

/// The identity of a compiled word's code, held where the code can read it after the identity
/// changes. `text` is the address of a NUL-terminated string that the owning table keeps alive.
pub const IdentityCell = struct {
    text: std.atomic.Value(usize),
};

pub const JitEntry = struct {
    code_ptr: ?*const anyopaque,
    jit_buf: ?JitBuffer,
    word_name: []const u8,
    /// The module segment of this word's compiled identity, or null for a
    /// module-less word. Set only by AOT registration, borrowing the binary's
    /// static `onez_word_modules[]` string. Resolution keys stay bare:
    /// `word_name` is the lookup key, the module scopes it.
    module: ?[]const u8 = null,
    /// The composed `<module>/<word>` display name, or null when the word has
    /// no module. Composed once at AOT registration and owned by the table;
    /// `deinit` frees it.
    qualified_name: ?[]const u8 = null,
    /// The module whose word this JIT id names, or null for a word with no module.
    ///
    /// Compiled identity is the module and the word, not the bare name. A fallback call out of
    /// compiled code resolves through this module first, so a module's code reaches its own
    /// private words even when it was entered from outside the module. `module` plays the same
    /// part for an AOT entry.
    defining_module: ?*const Module = null,
    call_count: u32 = 0,
    uncompilable: bool = false,
    /// Peak stack slots used above the current stack pointer during
    /// compiled execution. Used to ensure the value stack has enough
    /// capacity before entering compiled code.
    peak_stack_depth: u32 = 0,
    /// Snapshot of the interpreter's PIC table at compilation time.
    /// Captured so compiled code can benefit from type profiles
    /// observed during interpretation.
    pic_snapshot: ?*PicTable = null,
    /// Per-word PIC for generic dispatch consulted on the generic-marker
    /// paths of both `jitInterpretedCall` (compound fallback) and
    /// `jitNativeWordCall` (native dispatch). Lazily allocated on first
    /// call for a generic word. Caches dispatch table lookups so repeated
    /// calls avoid the full lookup.
    dispatch_pic: ?*PolymorphicCache = null,
    /// Present only when this word_id is a hosted-AOT native primitive.
    /// See `NativeLeafData`.
    native: ?*NativeLeafData = null,
    /// The word's own boxed declared effect, borrowed from its definition, so an error frame
    /// keyed by word_id carries the effect without resolving the name.
    ///
    /// Set with the definition in hand: at compile time on the JIT tier, at startup
    /// registration on the AOT tier.
    stack_effect: ?*const StackEffect = null,
    /// Names the compiled code reads from a park or an inlined helper rather than resolving,
    /// owned by the table. The strings borrow from the word's instruction stream.
    ///
    /// Module finalization reads them: a word compiled before its module was final revokes its
    /// code when one names a word the module defines, which outranks the local.
    local_read_names: []const []const u8 = &.{},
    /// Inputs the compiled code takes from the stack, recorded where JIT code is installed. A
    /// bail restores this many slots under the entry stack pointer. Null where no bail re-runs
    /// the body, as on an AOT entry.
    input_count: ?u8 = null,
    /// What shared compiled code baked in, owned by the table. Empty for code that one definition
    /// owns.
    baked: []const BakedCallee = &.{},
    /// The address of the body that shared code was compiled from, which decides which frames can
    /// shadow what it baked in. Zero when unknown.
    lexical_body: usize = 0,
    /// The names whose baked callee a definition has shadowed, owned by the table. The entry
    /// compiles these by name from then on, so it is revoked at most once per name. The strings
    /// are the interned names its baked records carried.
    revoked_names: []const []const u8 = &.{},

    /// The name traces, profiles, and error frames display for this word.
    pub fn displayName(self: JitEntry) []const u8 {
        return self.qualified_name orelse self.word_name;
    }
};

/// What a definition must match for the entry minted for its body to serve it too.
///
/// The id indexes this table, so the map that holds these lives with the table and not in a store
/// shared between contexts. The key is the address of a durable body, and the rest is every
/// definition fact that compiled code or the entry records.
pub const BodyEntry = struct {
    id: u32,
    len: usize,
    effect: ?*const StackEffect,
    markers_ptr: usize,
    markers_len: usize,
    module: ?*const Module,
};

/// A callee that code shared by several definitions resolved when it compiled.
///
/// The record is what a later definition of the same body must find again before it may run that
/// code. `ident` is the identity of the callee's body or native, and the counts are the arity the
/// code assumed. A callee reached by name bakes only the arity, so `ident` is not compared.
pub const BakedCallee = struct {
    name: []const u8,
    ident: usize,
    inputs: u8,
    outputs: u8,
    by_name: bool,
};

/// Names a word for the interpreter fallback of a compiled call, and nothing else.
const NameKey = struct {
    name: []const u8,
    module: ?*const Module,
};

const NameKeyContext = struct {
    pub fn hash(_: NameKeyContext, key: NameKey) u64 {
        var hasher = std.hash.Wyhash.init(@intFromPtr(key.module));
        hasher.update(key.name);
        return hasher.final();
    }

    pub fn eql(_: NameKeyContext, a: NameKey, b: NameKey) bool {
        return a.module == b.module and std.mem.eql(u8, a.name, b.name);
    }
};

pub const JitDispatchTable = struct {
    entries: std.ArrayListUnmanaged(JitEntry),
    allocator: Allocator,

    /// The entry minted for each durable body, by body address. An entry is never removed, so a
    /// key must outlive this table. See `Context.durableBodyKey`.
    body_entries: std.AutoHashMapUnmanaged(usize, BodyEntry) = .{},

    /// The code-less entry for each word a compiled call reaches through the interpreter by name.
    /// The name is borrowed and must outlive this table.
    name_entries: std.HashMapUnmanaged(NameKey, u32, NameKeyContext, 80) = .{},

    /// The shared entries whose code baked in the callee a name resolved to. The name is borrowed
    /// from a durable body.
    baked_index: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .{},

    /// Buffers of revoked code. A compiled frame below the revoking definition may still return
    /// into one, so they are freed with the table.
    retired: std.ArrayListUnmanaged(JitBuffer) = .{},

    /// The identity strings that compiled code bakes in for bail stats. Compiled code holds a
    /// pointer into one for as long as it can run, so each lives as long as the table that owns the
    /// code. A task reads a parent's code, and a parent's table outlives its tasks.
    identities: std.ArrayListUnmanaged([:0]u8) = .{},

    /// The cells compiled code reads its caller identity through, and the cell of the code installed
    /// under each word id. A word's module is only known when its module is final, so finalization
    /// re-points the cell at a qualified string. Every cell lives until the table is freed.
    identity_cells: std.ArrayListUnmanaged(*IdentityCell) = .{},
    identity_by_word: std.AutoHashMapUnmanaged(u32, *IdentityCell) = .{},

    pub fn init(allocator: Allocator) JitDispatchTable {
        return .{
            .entries = .{},
            .allocator = allocator,
        };
    }

    /// A NUL-terminated `<module>/<word>` string, or the bare word, that stays valid until the table
    /// is freed.
    pub fn ownIdentity(self: *JitDispatchTable, module: ?[]const u8, word: []const u8) Allocator.Error![:0]const u8 {
        const module_len = if (module) |m| m.len + 1 else 0;
        const text = try self.allocator.allocSentinel(u8, module_len + word.len, 0);
        errdefer self.allocator.free(text);

        if (module) |m| {
            @memcpy(text[0..m.len], m);
            text[m.len] = '/';
        }
        @memcpy(text[module_len..][0..word.len], word);

        try self.identities.append(self.allocator, text);
        return text;
    }

    /// A cell naming `word` under `module`, for compiled code to bake the address of.
    pub fn newIdentityCell(self: *JitDispatchTable, module: ?[]const u8, word: []const u8) Allocator.Error!*IdentityCell {
        const text = try self.ownIdentity(module, word);

        const cell = try self.allocator.create(IdentityCell);
        errdefer self.allocator.destroy(cell);
        cell.* = .{ .text = std.atomic.Value(usize).init(@intFromPtr(text.ptr)) };

        try self.identity_cells.append(self.allocator, cell);
        return cell;
    }

    /// Record that the code reading `cell` is installed under `word_id`.
    pub fn bindIdentityCell(self: *JitDispatchTable, word_id: u32, cell: *IdentityCell) void {
        self.identity_by_word.put(self.allocator, word_id, cell) catch {};
    }

    /// Re-point the cell of `word_id`'s code at `<module>/<word>`. A word with no cell, or one that
    /// already carries the name, is left alone. The old string stays valid until the table is freed,
    /// since a reader may hold it.
    pub fn restampIdentity(self: *JitDispatchTable, word_id: u32, module: []const u8) void {
        const cell = self.identity_by_word.get(word_id) orelse return;
        const entry = self.get(word_id) orelse return;

        const current: [*:0]const u8 = @ptrFromInt(cell.text.load(.acquire));
        const current_text = std.mem.span(current);
        if (current_text.len == module.len + 1 + entry.word_name.len and
            std.mem.startsWith(u8, current_text, module) and
            current_text[module.len] == '/' and
            std.mem.endsWith(u8, current_text, entry.word_name)) return;

        const text = self.ownIdentity(module, entry.word_name) catch return;
        cell.text.store(@intFromPtr(text.ptr), .release);
    }

    /// The entry recorded for the body at `key`, if any.
    pub fn bodyEntry(self: *const JitDispatchTable, key: usize) ?BodyEntry {
        return self.body_entries.get(key);
    }

    /// Record `entry` for the body at `key`. The first record for a key stays.
    pub fn rememberBody(self: *JitDispatchTable, key: usize, entry: BodyEntry) Allocator.Error!void {
        const gop = try self.body_entries.getOrPut(self.allocator, key);
        if (!gop.found_existing) gop.value_ptr.* = entry;
    }

    /// The one code-less entry that names `name` under `module`, minted on first use.
    ///
    /// A compiled call to a word whose body does not outlive its frame reaches the interpreter
    /// through this entry. The fallback looks the word up by name, so the entry carries no
    /// identity of any one definition and one serves every definition of the name.
    pub fn nameOnlyId(self: *JitDispatchTable, name: []const u8, module: ?*const Module) Allocator.Error!u32 {
        const gop = try self.name_entries.getOrPut(self.allocator, .{ .name = name, .module = module });
        if (gop.found_existing) return gop.value_ptr.*;

        errdefer _ = self.name_entries.remove(.{ .name = name, .module = module });

        const id = try self.assignId(name);
        self.entries.items[id].defining_module = module;
        self.entries.items[id].uncompilable = true;
        gop.value_ptr.* = id;
        return id;
    }

    /// Record what the shared code installed under `word_id` baked in, taking ownership of
    /// `baked`. The names of the callees whose identity it baked are indexed for `revokeBaked`.
    pub fn setBaked(self: *JitDispatchTable, word_id: u32, baked: []const BakedCallee, lexical_body: usize) Allocator.Error!void {
        const entry = &self.entries.items[word_id];

        for (baked) |callee| {
            if (callee.by_name) continue;

            const gop = try self.baked_index.getOrPut(self.allocator, callee.name);
            if (!gop.found_existing) gop.value_ptr.* = .{};

            for (gop.value_ptr.items) |id| {
                if (id == word_id) break;
            } else try gop.value_ptr.append(self.allocator, word_id);
        }

        self.allocator.free(entry.baked);
        entry.baked = baked;
        entry.lexical_body = lexical_body;
    }

    /// Stop dispatching to shared code that baked in the callee `name` resolved to, because a
    /// definition now shadows it.
    ///
    /// `scope.reaches(entry)` says whether the definition can be seen from the code the entry
    /// holds. Resolution is lexical, so a definition in an unrelated frame cannot shadow anything
    /// for that code, and it leaves the entry alone.
    ///
    /// The code is retired, not freed, since a compiled frame below the definition may still be
    /// running it. The entry can compile again, and a definition adopting it will see no code.
    pub fn revokeBaked(self: *JitDispatchTable, name: []const u8, scope: anytype) void {
        const ids = self.baked_index.getPtr(name) orelse return;

        var kept: usize = 0;
        for (ids.items) |id| {
            const entry = &self.entries.items[id];

            if (entry.code_ptr != null and !scope.reaches(entry.*)) {
                ids.items[kept] = id;
                kept += 1;
                continue;
            }
            if (entry.code_ptr == null) continue;

            if (!self.rememberRevoked(entry, name)) {
                // Without the record the entry would bake the name again and retire a buffer on
                // every call, so it stays out of the compiler.
                entry.code_ptr = null;
                entry.uncompilable = true;
                if (entry.jit_buf) |buf| {
                    self.retired.append(self.allocator, buf) catch continue;
                    entry.jit_buf = null;
                }
                continue;
            }

            if (entry.jit_buf) |buf| {
                self.retired.append(self.allocator, buf) catch {
                    // The buffer stays attached, so the table frees it.
                    entry.code_ptr = null;
                    entry.uncompilable = true;
                    continue;
                };
            }

            entry.code_ptr = null;
            entry.jit_buf = null;
            entry.call_count = 0;
            entry.uncompilable = false;
            self.allocator.free(entry.baked);
            entry.baked = &.{};
        }
        ids.shrinkRetainingCapacity(kept);
    }

    /// Record that `entry` must resolve `name` by name from now on. False when the record could
    /// not be kept.
    fn rememberRevoked(self: *JitDispatchTable, entry: *JitEntry, name: []const u8) bool {
        for (entry.revoked_names) |seen| {
            if (std.mem.eql(u8, seen, name)) return true;
        }

        // The baked record owns the interned copy, which outlives the entry's code.
        const interned = for (entry.baked) |callee| {
            if (!callee.by_name and std.mem.eql(u8, callee.name, name)) break callee.name;
        } else return false;

        const grown = self.allocator.alloc([]const u8, entry.revoked_names.len + 1) catch return false;
        @memcpy(grown[0..entry.revoked_names.len], entry.revoked_names);
        grown[entry.revoked_names.len] = interned;

        self.allocator.free(entry.revoked_names);
        entry.revoked_names = grown;
        return true;
    }

    pub fn deinit(self: *JitDispatchTable) void {
        var index_it = self.baked_index.valueIterator();
        while (index_it.next()) |ids| ids.deinit(self.allocator);
        self.baked_index.deinit(self.allocator);

        for (self.retired.items) |buf| buf.deinit();
        self.retired.deinit(self.allocator);

        for (self.identities.items) |text| self.allocator.free(text);
        self.identities.deinit(self.allocator);
        for (self.identity_cells.items) |cell| self.allocator.destroy(cell);
        self.identity_cells.deinit(self.allocator);
        self.identity_by_word.deinit(self.allocator);

        self.body_entries.deinit(self.allocator);
        self.name_entries.deinit(self.allocator);
        for (self.entries.items) |*entry| {
            if (entry.jit_buf) |buf| {
                buf.deinit();
            }
            if (entry.pic_snapshot) |ps| {
                ps.deinit();
                self.allocator.destroy(ps);
            }
            if (entry.dispatch_pic) |dp| {
                self.allocator.destroy(dp);
            }
            if (entry.native) |n| {
                self.allocator.destroy(n);
            }
            if (entry.qualified_name) |q| {
                self.allocator.free(q);
            }
            self.allocator.free(entry.local_read_names);
            self.allocator.free(entry.baked);
            self.allocator.free(entry.revoked_names);
        }
        self.entries.deinit(self.allocator);
    }

    /// Allocate a new word ID and return it. Entry starts with null code_ptr.
    pub fn assignId(self: *JitDispatchTable, word_name: []const u8) !u32 {
        const id: u32 = @intCast(self.entries.items.len);
        try self.entries.append(self.allocator, .{
            .code_ptr = null,
            .jit_buf = null,
            .word_name = word_name,
        });
        return id;
    }

    /// Get entry by word ID.
    pub fn get(self: *const JitDispatchTable, word_id: u32) ?JitEntry {
        if (word_id >= self.entries.items.len) return null;
        return self.entries.items[word_id];
    }

    /// Get mutable pointer to entry by word ID.
    pub fn getMut(self: *JitDispatchTable, word_id: u32) ?*JitEntry {
        if (word_id >= self.entries.items.len) return null;
        return &self.entries.items[word_id];
    }

    /// Mark a word as permanently uncompilable.
    pub fn markUncompilable(self: *JitDispatchTable, word_id: u32) void {
        if (word_id < self.entries.items.len) {
            self.entries.items[word_id].uncompilable = true;
        }
    }

    /// Update the code pointer and JitBuffer for a word ID.
    /// Frees the old JitBuffer if one exists.
    pub fn update(self: *JitDispatchTable, word_id: u32, code_ptr: *const anyopaque, buf: JitBuffer, peak: u32) void {
        if (self.entries.items[word_id].jit_buf) |old_buf| {
            old_buf.deinit();
        }
        self.entries.items[word_id].code_ptr = code_ptr;
        self.entries.items[word_id].jit_buf = buf;
        self.entries.items[word_id].peak_stack_depth = peak;
    }

    /// Clear the code pointer for a word ID. Frees the JitBuffer.
    /// Also resets call count and uncompilable flag so the word can be
    /// recompiled after module reload.
    pub fn invalidate(self: *JitDispatchTable, word_id: u32) void {
        if (self.entries.items[word_id].jit_buf) |buf| {
            buf.deinit();
        }
        if (self.entries.items[word_id].pic_snapshot) |ps| {
            ps.deinit();
            self.allocator.destroy(ps);
        }
        if (self.entries.items[word_id].dispatch_pic) |dp| {
            self.allocator.destroy(dp);
        }
        self.entries.items[word_id].code_ptr = null;
        self.entries.items[word_id].jit_buf = null;
        self.entries.items[word_id].call_count = 0;
        self.entries.items[word_id].uncompilable = false;
        self.entries.items[word_id].pic_snapshot = null;
        self.entries.items[word_id].dispatch_pic = null;
        self.allocator.free(self.entries.items[word_id].local_read_names);
        self.entries.items[word_id].local_read_names = &.{};
        self.allocator.free(self.entries.items[word_id].baked);
        self.entries.items[word_id].baked = &.{};

        // A redefinition invalidates the id its callers hold, and those callers then reach the
        // new definition by name. Left in place, the module would answer with the word replaced.
        self.entries.items[word_id].defining_module = null;
    }

    /// Stop dispatching to a word's compiled code without freeing it, and keep it from being
    /// compiled again automatically.
    ///
    /// A bail leaves references the abandoned body held that nothing can release soundly, so a
    /// word that bails runs interpreted from then on rather than leaking on every call. The buffer
    /// stays alive until teardown: a compiled frame that reached the code before the bail may
    /// still be returning through it. `compile!` replaces the code on request.
    pub fn disable(self: *JitDispatchTable, word_id: u32) void {
        const entry = &self.entries.items[word_id];
        entry.code_ptr = null;
        entry.uncompilable = true;
    }

    /// Replace the entry's local-read names with a copy of `names`.
    pub fn replaceLocalReadNames(self: *JitDispatchTable, word_id: u32, names: []const []const u8) Allocator.Error!void {
        const copy = try self.allocator.dupe([]const u8, names);
        self.allocator.free(self.entries.items[word_id].local_read_names);
        self.entries.items[word_id].local_read_names = copy;
    }

    pub fn replacePicSnapshot(self: *JitDispatchTable, word_id: u32, pic_snapshot: ?*PicTable) void {
        if (self.entries.items[word_id].pic_snapshot) |old_ps| {
            old_ps.deinit();
            self.allocator.destroy(old_ps);
        }
        self.entries.items[word_id].pic_snapshot = pic_snapshot;
    }

    /// Grow the entries array to at least `count` slots, filling new slots
    /// with null placeholders. Used by AOT to pre-allocate the dispatch table.
    pub fn ensureCapacity(self: *JitDispatchTable, count: u32) !void {
        while (self.entries.items.len < count) {
            try self.entries.append(self.allocator, .{
                .code_ptr = null,
                .jit_buf = null,
                .word_name = "",
            });
        }
    }

    /// Set the code pointer for a word ID without a JitBuffer. Used by AOT
    /// where compiled code lives in the executable's text segment.
    pub fn setCodePtr(self: *JitDispatchTable, word_id: u32, code_ptr: *const anyopaque) void {
        self.entries.items[word_id].code_ptr = code_ptr;
    }
};

// =============================================================================
// Tests
// =============================================================================

test "assignId returns sequential IDs starting from 0" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id0 = try table.assignId("foo");
    const id1 = try table.assignId("bar");
    const id2 = try table.assignId("baz");

    try std.testing.expectEqual(@as(u32, 0), id0);
    try std.testing.expectEqual(@as(u32, 1), id1);
    try std.testing.expectEqual(@as(u32, 2), id2);
}

test "get returns null code_ptr for newly assigned ID" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try table.assignId("foo");
    const entry = table.get(id);

    try std.testing.expect(entry != null);
    try std.testing.expectEqual(null, entry.?.code_ptr);
    try std.testing.expectEqual(null, entry.?.jit_buf);
    try std.testing.expectEqualStrings("foo", entry.?.word_name);
}

test "get returns null for out-of-bounds ID" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    try std.testing.expectEqual(null, table.get(0));
    try std.testing.expectEqual(null, table.get(42));
}

test "update sets code_ptr and jit_buf" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try table.assignId("foo");

    // Simulate a compiled code pointer (use a stack variable address for testing)
    var dummy: u8 = 0;
    const fake_ptr: *const anyopaque = &dummy;
    const fake_buf = JitBuffer{ .code = @constCast(fake_ptr), .size = 0 };

    table.update(id, fake_ptr, fake_buf, 0);

    const entry = table.get(id).?;
    try std.testing.expectEqual(fake_ptr, entry.code_ptr.?);
    try std.testing.expect(entry.jit_buf != null);
}

test "invalidate clears code_ptr and jit_buf" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try table.assignId("foo");

    var dummy: u8 = 0;
    const fake_ptr: *const anyopaque = &dummy;
    const fake_buf = JitBuffer{ .code = @constCast(fake_ptr), .size = 0 };

    table.update(id, fake_ptr, fake_buf, 0);
    table.invalidate(id);

    const entry = table.get(id).?;
    try std.testing.expectEqual(null, entry.code_ptr);
    try std.testing.expectEqual(null, entry.jit_buf);
}

test "disable stops dispatch, blocks recompilation, and keeps the buffer" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try table.assignId("foo");

    var dummy: u8 = 0;
    const fake_ptr: *const anyopaque = &dummy;
    const fake_buf = JitBuffer{ .code = @constCast(fake_ptr), .size = 0 };

    table.update(id, fake_ptr, fake_buf, 0);
    table.disable(id);

    const entry = table.get(id).?;
    try std.testing.expectEqual(null, entry.code_ptr);
    try std.testing.expect(entry.uncompilable);
    try std.testing.expect(entry.jit_buf != null);
}

test "getMut returns mutable pointer" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try table.assignId("foo");
    const entry = table.getMut(id).?;

    try std.testing.expectEqual(@as(u32, 0), entry.call_count);
    entry.call_count += 1;
    try std.testing.expectEqual(@as(u32, 1), table.get(id).?.call_count);
}

test "getMut returns null for out-of-bounds ID" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    try std.testing.expectEqual(null, table.getMut(0));
    try std.testing.expectEqual(null, table.getMut(42));
}

test "markUncompilable sets flag" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try table.assignId("foo");
    try std.testing.expect(!table.get(id).?.uncompilable);

    table.markUncompilable(id);
    try std.testing.expect(table.get(id).?.uncompilable);
}

test "invalidate resets call_count and uncompilable" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try table.assignId("foo");
    table.getMut(id).?.call_count = 50;
    table.markUncompilable(id);

    table.invalidate(id);

    const entry = table.get(id).?;
    try std.testing.expectEqual(@as(u32, 0), entry.call_count);
    try std.testing.expect(!entry.uncompilable);
}

test "new entries have zero call_count and uncompilable false" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try table.assignId("foo");
    const entry = table.get(id).?;

    try std.testing.expectEqual(@as(u32, 0), entry.call_count);
    try std.testing.expect(!entry.uncompilable);
    try std.testing.expectEqual(null, entry.pic_snapshot);
}

test "invalidate frees and nulls pic_snapshot" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try table.assignId("foo");

    var dummy: u8 = 0;
    const fake_ptr: *const anyopaque = &dummy;
    const fake_buf = JitBuffer{ .code = @constCast(fake_ptr), .size = 0 };
    table.update(id, fake_ptr, fake_buf, 0);

    // Attach a real PicTable snapshot
    const body: [3]@import("value.zig").Instruction = undefined;
    const ps = try std.testing.allocator.create(PicTable);
    ps.* = try PicTable.init(std.testing.allocator, &body);
    table.getMut(id).?.pic_snapshot = ps;

    table.invalidate(id);

    const entry = table.get(id).?;
    try std.testing.expectEqual(null, entry.pic_snapshot);
}

test "invalidate frees and nulls dispatch_pic" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try table.assignId("foo");

    // Attach a heap-allocated PolymorphicCache
    const dp = try std.testing.allocator.create(PolymorphicCache);
    dp.* = .{};
    table.getMut(id).?.dispatch_pic = dp;

    table.invalidate(id);

    const entry = table.get(id).?;
    try std.testing.expectEqual(null, entry.dispatch_pic);
}

test "multiple IDs coexist independently" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id0 = try table.assignId("alpha");
    const id1 = try table.assignId("beta");

    var dummy0: u8 = 0;
    const ptr0: *const anyopaque = &dummy0;
    const buf0 = JitBuffer{ .code = @constCast(ptr0), .size = 0 };
    table.update(id0, ptr0, buf0, 0);

    // id1 remains uncompiled
    const entry0 = table.get(id0).?;
    const entry1 = table.get(id1).?;

    try std.testing.expectEqual(ptr0, entry0.code_ptr.?);
    try std.testing.expectEqual(null, entry1.code_ptr);
    try std.testing.expectEqualStrings("alpha", entry0.word_name);
    try std.testing.expectEqualStrings("beta", entry1.word_name);
}

test "ensureCapacity grows table to requested size" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    try table.ensureCapacity(5);
    try std.testing.expectEqual(@as(usize, 5), table.entries.items.len);

    for (0..5) |i| {
        const entry = table.get(@intCast(i)).?;
        try std.testing.expectEqual(null, entry.code_ptr);
    }
}

test "ensureCapacity is no-op when already large enough" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    _ = try table.assignId("foo");
    _ = try table.assignId("bar");
    _ = try table.assignId("baz");

    try table.ensureCapacity(2);
    try std.testing.expectEqual(@as(usize, 3), table.entries.items.len);
}

test "displayName prefers qualified_name and falls back to word_name" {
    const bare = JitEntry{ .code_ptr = null, .jit_buf = null, .word_name = "encode" };
    try std.testing.expectEqualStrings("encode", bare.displayName());

    const qualified = JitEntry{
        .code_ptr = null,
        .jit_buf = null,
        .word_name = "encode",
        .module = "data/url",
        .qualified_name = "data/url/encode",
    };
    try std.testing.expectEqualStrings("data/url/encode", qualified.displayName());
}

test "deinit frees an owned qualified_name" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try table.assignId("encode");
    const q = try std.testing.allocator.dupe(u8, "data/url/encode");
    table.getMut(id).?.qualified_name = q;
}

test "setCodePtr sets pointer without JitBuffer" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    try table.ensureCapacity(3);

    var dummy: u8 = 0;
    const fake_ptr: *const anyopaque = &dummy;
    table.setCodePtr(1, fake_ptr);

    try std.testing.expectEqual(null, table.get(0).?.code_ptr);
    try std.testing.expectEqual(fake_ptr, table.get(1).?.code_ptr.?);
    try std.testing.expectEqual(null, table.get(1).?.jit_buf);
    try std.testing.expectEqual(null, table.get(2).?.code_ptr);
}

const ScopeReaches = struct {
    reaches_all: bool,

    pub fn reaches(self: ScopeReaches, _: JitEntry) bool {
        return self.reaches_all;
    }
};

fn entryBakingHelper(table: *JitDispatchTable, body: usize) !u32 {
    var dummy: u8 = 0;
    const fake_ptr: *const anyopaque = &dummy;

    const id = try table.assignId("caller");
    table.update(id, fake_ptr, .{ .code = @constCast(fake_ptr), .size = 0 }, 0);

    const baked = try std.testing.allocator.dupe(BakedCallee, &.{
        .{ .name = "helper", .ident = 1, .inputs = 1, .outputs = 1, .by_name = false },
    });
    try table.setBaked(id, baked, body);
    return id;
}

test "revokeBaked leaves code alone when the definition cannot be seen from it" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try entryBakingHelper(&table, 0x1000);

    table.revokeBaked("helper", ScopeReaches{ .reaches_all = false });
    try std.testing.expect(table.get(id).?.code_ptr != null);
    try std.testing.expectEqual(@as(usize, 0), table.retired.items.len);
    try std.testing.expectEqual(@as(usize, 1), table.get(id).?.baked.len);
}

test "revokeBaked retires code once and drops the entry from the index" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try entryBakingHelper(&table, 0x1000);

    table.revokeBaked("helper", ScopeReaches{ .reaches_all = true });
    try std.testing.expect(table.get(id).?.code_ptr == null);
    try std.testing.expectEqual(@as(usize, 1), table.retired.items.len);

    table.revokeBaked("helper", ScopeReaches{ .reaches_all = true });
    try std.testing.expectEqual(@as(usize, 1), table.retired.items.len);
}

test "revokeBaked remembers the name it revoked for the entry" {
    var table = JitDispatchTable.init(std.testing.allocator);
    defer table.deinit();

    const id = try entryBakingHelper(&table, 0x1000);

    table.revokeBaked("helper", ScopeReaches{ .reaches_all = true });
    try std.testing.expectEqual(@as(usize, 1), table.get(id).?.revoked_names.len);
    try std.testing.expectEqualStrings("helper", table.get(id).?.revoked_names[0]);
}
