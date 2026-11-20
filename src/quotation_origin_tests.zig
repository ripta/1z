//! Tests of how a context names quotation literals and counts their runs. They live apart from
//! `context.zig` because they drive its public surface only.

const std = @import("std");

const bail_stats_mod = @import("bail_stats.zig");
const container_backing = @import("container_backing.zig");
const context_mod = @import("context.zig");
const quotation_origin = @import("quotation_origin.zig");
const value_mod = @import("value.zig");

const Context = context_mod.Context;
const Instruction = value_mod.Instruction;

/// A word body holding a literal `[ [ 1 ] ]`, built on `ctx`'s arena. The outer literal sits at
/// 4:3 and the one inside it at 5:12.
fn originFixture(ctx: *Context) !struct { word_body: []const Instruction, outer: []const Instruction, inner: []const Instruction } {
    const alloc = ctx.arena.allocator();

    const inner = try alloc.alloc(Instruction, 1);
    inner[0] = .{ .op = .{ .push_literal = .{ .fixnum = 1 } }, .line = 5 };

    const outer = try alloc.alloc(Instruction, 1);
    outer[0] = .{ .op = .{ .push_literal = .{ .quotation = .{ .instructions = inner } } }, .line = 5, .column = 12 };

    const word_body = try alloc.alloc(Instruction, 1);
    word_body[0] = .{ .op = .{ .push_literal = .{ .quotation = .{ .instructions = outer } } }, .line = 4, .column = 3 };

    return .{ .word_body = word_body, .outer = outer, .inner = inner };
}

fn renderedOrigin(ctx: *Context, instructions: []const Instruction) ![]u8 {
    const site = ctx.body_stores.quotation_origin_store.lookup(@intFromPtr(instructions.ptr)) orelse return error.TestExpectedSite;

    var out: std.ArrayListUnmanaged(u8) = .{};
    errdefer out.deinit(std.testing.allocator);
    try site.render(&out, std.testing.allocator);
    return out.toOwnedSlice(std.testing.allocator);
}

test "stampQuotationOrigins names each nested literal by its word, and finalization binds the module" {
    var ctx = Context.init(std.testing.allocator);
    defer ctx.deinit();
    try ctx.enableBailStats();

    const fixture = try originFixture(&ctx);
    try ctx.stampQuotationOrigins("step", fixture.word_body);

    const outer_before = try renderedOrigin(&ctx, fixture.outer);
    defer std.testing.allocator.free(outer_before);
    try std.testing.expectEqualStrings("step/quot@4:3", outer_before);

    const inner_before = try renderedOrigin(&ctx, fixture.inner);
    defer std.testing.allocator.free(inner_before);
    try std.testing.expectEqualStrings("step/quot@5:12", inner_before);

    // A word's module is only known once its module is final. The stamp that finalization makes
    // binds it onto the sites `;` already named, so every holder of a site sees the qualified name.
    var module: value_mod.Module = .{ .name = "lexer", .words = .{} };
    try ctx.stampQuotationBodies(fixture.word_body, &module);

    const outer_after = try renderedOrigin(&ctx, fixture.outer);
    defer std.testing.allocator.free(outer_after);
    try std.testing.expectEqualStrings("lexer/step/quot@4:3", outer_after);

    const inner_after = try renderedOrigin(&ctx, fixture.inner);
    defer std.testing.allocator.free(inner_after);
    try std.testing.expectEqualStrings("lexer/step/quot@5:12", inner_after);
}

test "stampQuotationOrigins records nothing while bail stats are off, or for a body the arena does not own" {
    var off = Context.init(std.testing.allocator);
    defer off.deinit();

    const fixture = try originFixture(&off);
    try off.stampQuotationOrigins("step", fixture.word_body);
    try std.testing.expectEqual(@as(usize, 0), off.body_stores.quotation_origin_store.count());

    // A body outside the arena could be freed while its key stays in the store, so it is refused.
    var on = Context.init(std.testing.allocator);
    defer on.deinit();
    try on.enableBailStats();

    const stray_inner = [_]Instruction{.{ .op = .{ .push_literal = .{ .fixnum = 1 } }, .line = 1 }};
    const stray_body = [_]Instruction{.{ .op = .{ .push_literal = .{ .quotation = .{ .instructions = &stray_inner } } }, .line = 1, .column = 1 }};
    try on.stampQuotationOrigins("step", &stray_body);
    try std.testing.expectEqual(@as(usize, 0), on.body_stores.quotation_origin_store.count());
}

test "a quotation run counts under the compiled caller in flight, keyed by origin" {
    var ctx = Context.init(std.testing.allocator);
    defer ctx.deinit();
    try ctx.enableBailStats();

    const fixture = try originFixture(&ctx);
    try ctx.stampQuotationOrigins("step", fixture.word_body);

    const stats = ctx.bail_stats.?;
    const interpreted = &stats.calls[@intFromEnum(bail_stats_mod.CallKind.quotation_interpreted)];

    // A run that starts with no callback in flight was not started from compiled code.
    ctx.recordQuotationRun(.quotation_interpreted, fixture.outer, null);
    try std.testing.expectEqual(@as(u32, 0), interpreted.count());

    const saved = ctx.enterCompiledCaller(.{ .baked = @intFromPtr("host") });
    try std.testing.expectEqual(@as(?bail_stats_mod.CallerRef, null), saved);

    ctx.recordQuotationRun(.quotation_interpreted, fixture.outer, null);
    ctx.recordQuotationRun(.quotation_interpreted, fixture.outer, null);
    ctx.recordQuotationRun(.quotation_interpreted, fixture.inner, null);
    try std.testing.expectEqual(@as(u64, 2), interpreted.get("host\x00step/quot@4:3").?);
    try std.testing.expectEqual(@as(u64, 1), interpreted.get("host\x00step/quot@5:12").?);

    // A body no site names gets the explicit row, and never takes another body's.
    const nameless = [_]Instruction{.{ .op = .{ .push_literal = .{ .fixnum = 2 } }, .line = 1 }};
    ctx.recordQuotationRun(.quotation_interpreted, &nameless, null);
    try std.testing.expectEqual(@as(u64, 1), interpreted.get("host\x00" ++ bail_stats_mod.unknown_origin).?);

    // The slot is a stack: a nested callback names itself, and the outer one comes back.
    const outer_caller = ctx.enterCompiledCaller(.{ .baked = @intFromPtr("nested") });
    try std.testing.expect(outer_caller != null);
    ctx.recordQuotationRun(.quotation_compiled, fixture.inner, null);
    ctx.compiled_caller = outer_caller;
    ctx.recordQuotationRun(.quotation_compiled, fixture.inner, null);

    const compiled = &stats.calls[@intFromEnum(bail_stats_mod.CallKind.quotation_compiled)];
    try std.testing.expectEqual(@as(u64, 1), compiled.get("nested\x00step/quot@5:12").?);
    try std.testing.expectEqual(@as(u64, 1), compiled.get("host\x00step/quot@5:12").?);
}

test "an AOT quotation is named from its image row, by decoded body and by code pointer" {
    var ctx = Context.init(std.testing.allocator);
    defer ctx.deinit();
    try ctx.enableBailStats();

    const rows = [_]context_mod.ImageQuotationOrigin{
        .{ .quotation_id = 1, .line = 2, .column = 3, .word = "early" },
        .{ .quotation_id = 4, .line = 7, .column = 9, .word = "strings/trim" },
    };
    ctx.image_quotation_origins = &rows;

    const decoded = try ctx.arena.allocator().alloc(Instruction, 1);
    decoded[0] = .{ .op = .{ .push_literal = .{ .fixnum = 0 } }, .line = 1 };
    try ctx.stampDecodedOrigin(decoded, 4);

    const named = try renderedOrigin(&ctx, decoded);
    defer std.testing.allocator.free(named);
    try std.testing.expectEqualStrings("strings/trim/quot@7:9", named);

    // An id with no row leaves the body unnamed, so it reports as an unknown origin.
    const unnamed = try ctx.arena.allocator().alloc(Instruction, 1);
    unnamed[0] = .{ .op = .{ .push_literal = .{ .fixnum = 0 } }, .line = 1 };
    try ctx.stampDecodedOrigin(unnamed, 3);
    try std.testing.expect(ctx.body_stores.quotation_origin_store.lookup(@intFromPtr(unnamed.ptr)) == null);

    // A run that has only the function's code pointer finds the same row through the table.
    var marker: u8 = 0;
    const table = [_]?*const anyopaque{ null, null, null, null, &marker };
    ctx.aot_quotation_fns = .{ .table = &table, .size = table.len };
    try ctx.indexImageOrigins();

    ctx.recordCodePtrRun(@intFromPtr(&marker), .{ .baked = @intFromPtr("caller") });
    const compiled = &ctx.bail_stats.?.calls[@intFromEnum(bail_stats_mod.CallKind.quotation_compiled)];
    try std.testing.expectEqual(@as(u64, 1), compiled.get("caller\x00strings/trim/quot@7:9").?);
}

test "a closure's own origin names its owned body, and a quotation bail keys by it" {
    var ctx = Context.init(std.testing.allocator);
    defer ctx.deinit();
    try ctx.enableBailStats();

    const fixture = try originFixture(&ctx);
    try ctx.stampQuotationOrigins("step", fixture.word_body);
    const site = ctx.body_stores.quotation_origin_store.lookup(@intFromPtr(fixture.outer.ptr)).?;

    // A curry product owns a body the store never names. The origin rides the closure instead.
    const body = try std.testing.allocator.alloc(Instruction, 1);
    body[0] = .{ .op = .{ .push_literal = .{ .fixnum = 0 } }, .line = 0 };
    const origin = [_]*const quotation_origin.Site{site};
    const closure = try value_mod.Closure.create(std.testing.allocator, .{
        .instructions = body,
        .segments = &.{},
        .header = undefined,
        .owns_body = true,
        .origin = &origin,
    }, 0);
    defer container_backing.releaseValue(.{ .closure = closure });

    ctx.recordQuotationBail(body, closure);
    ctx.recordQuotationBail(fixture.outer, null);
    ctx.recordQuotationBail(&.{}, null);

    const bails = &ctx.bail_stats.?.quotation_bails;
    try std.testing.expectEqual(@as(u64, 2), bails.get("step/quot@4:3").?);
    try std.testing.expectEqual(@as(u64, 1), bails.get(bail_stats_mod.unknown_origin).?);
}
