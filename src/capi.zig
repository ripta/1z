const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const is_freestanding = builtin.os.tag == .freestanding;

// Hosted optimized builds use libc malloc to avoid the per-allocation page
// mapping cost; Debug keeps the safety-checked allocator for leak detection.
// Freestanding always uses its static buffer regardless of mode.
const use_libc_allocator = !is_freestanding and builtin.mode != .Debug;

const context_mod = @import("context.zig");
const Context = context_mod.Context;

const statement_mod = @import("statement.zig");
const StatementProcessor = statement_mod.StatementProcessor;
const SourceLineReader = @import("source_line.zig").SourceLineReader;

const capi_core = @import("capi_core.zig");

const analysis_build = @import("analysis_build.zig");

const effect_inference = @import("effect_inference.zig");

const errors_mod = @import("primitives/errors.zig");
const pascalToKebabRuntime = errors_mod.pascalToKebabRuntime;

const misc = @import("primitives/misc.zig");
const protocols = @import("primitives/protocols.zig");
const hooks = @import("primitives/hooks.zig");
const dictionary_mod = @import("dictionary.zig");
const HostCallback = dictionary_mod.HostCallback;
const HostCallbackFn = dictionary_mod.HostCallbackFn;
const jit_dispatch_mod = @import("jit_dispatch.zig");

const helpers = @import("primitives/helpers.zig");
const StackEffect = @import("stack_effect.zig").StackEffect;

const dispatch_mod = @import("dispatch.zig");
const DispatchKey = dispatch_mod.DispatchKey;
const DispatchEntry = dispatch_mod.DispatchEntry;

const value_mod = @import("value.zig");
const MutableMap = value_mod.MutableMap;
const Value = value_mod.Value;
const TypeValue = value_mod.TypeValue;
const container_backing = @import("container_backing.zig");
const task_mod = @import("task.zig");

const debugger_mod = @import("debugger/mod.zig");

const aot_image_loader = @import("aot_image_loader.zig");
const aot_lexical_sites = @import("aot_lexical_sites.zig");
const AotArrayLiteralCache = @import("aot_array_literal_cache.zig").AotArrayLiteralCache;

/// Handle-owned snapshot of an InferenceEngine diagnostic. The engine frees
/// `message` in its `deinit`, and `word_name`/`source_file` are borrowed
/// references into the dictionary and source arena; copying all three gives
/// a single lifetime contract for `onez_diag_*` callers: each pointer is
/// valid until the next `onez_check` call on the same handle.
const OwnedDiagnostic = struct {
    severity: effect_inference.Severity,
    message: [:0]const u8,
    source_file: ?[:0]const u8,
    source_line: usize,
    word_name: [:0]const u8,
};

// Freestanding builds have no page allocator and no GeneralPurposeAllocator
// backed by the OS. The runtime carves all dynamic allocations out of a
// statically reserved region whose size is fixed at build time via the
// `freestanding-heap-mib` build option. Running out of this region throws a
// 1z-level OutOfMemory just like a hosted heap exhaustion would.
const HostGpa = if (is_freestanding) std.heap.FixedBufferAllocator else std.heap.GeneralPurposeAllocator(.{});

const freestanding_heap_size: usize = @as(usize, build_options.freestanding_heap_mib) << 20;
var freestanding_heap_buf: [if (is_freestanding) freestanding_heap_size else 0]u8 align(16) = undefined;
var freestanding_root_fba: std.heap.FixedBufferAllocator = undefined;
var freestanding_root_inited: bool = false;

fn rootAllocator() std.mem.Allocator {
    if (is_freestanding) {
        if (!freestanding_root_inited) {
            freestanding_root_fba = std.heap.FixedBufferAllocator.init(&freestanding_heap_buf);
            freestanding_root_inited = true;
        }
        return freestanding_root_fba.allocator();
    } else {
        return std.heap.page_allocator;
    }
}

const OnezHandle = struct {
    /// The GPA object backing `allocator` on the Debug-hosted path; null when
    /// the root is `c_allocator` (release) or the freestanding static buffer,
    /// neither of which has a stateful object to deinit or free.
    gpa: ?*HostGpa,
    /// The resolved root allocator for this handle, used directly everywhere
    /// instead of re-deriving it from `gpa` per call.
    allocator: std.mem.Allocator,
    ctx: *Context,
    last_error: ?[:0]const u8 = null,

    /// Value boxes handed out by `onez_pop_value`. Each box carries the owning reference its stack
    /// slot transferred at pop. Deïnit must release them or a popped container's refcounted
    /// backing leaks.
    popped_values: std.ArrayListUnmanaged(*Value) = .{},

    /// One entry per open isolation, innermost last. Null for an isolation begun outside a load,
    /// which opens no sink.
    saved_sink_scopes: std.ArrayListUnmanaged(?context_mod.ObligationSinkScope) = .{},
    diagnostics: std.ArrayListUnmanaged(OwnedDiagnostic) = .{},

    /// Heap-allocated debugger, created by onez_debug_enable. Persists across
    /// enable/disable cycles so breakpoints and callbacks survive re-enable.
    debugger: ?*debugger_mod.Debugger = null,

    /// Stored C debug callback and userdata, wired into the debugger's
    /// EventEmitter when the debugger is active.
    debug_callback: ?OnezDebugCallbackFn = null,
    debug_userdata: ?*anyopaque = null,
};

// Type constants for onez_stack_type return values.
pub const ONEZ_TYPE_UNKNOWN: c_int = capi_core.ONEZ_TYPE_UNKNOWN;
pub const ONEZ_TYPE_FIXNUM: c_int = capi_core.ONEZ_TYPE_FIXNUM;
pub const ONEZ_TYPE_FLOAT: c_int = capi_core.ONEZ_TYPE_FLOAT;
pub const ONEZ_TYPE_BOOLEAN: c_int = capi_core.ONEZ_TYPE_BOOLEAN;
pub const ONEZ_TYPE_STRING: c_int = capi_core.ONEZ_TYPE_STRING;
pub const ONEZ_TYPE_SYMBOL: c_int = capi_core.ONEZ_TYPE_SYMBOL;
pub const ONEZ_TYPE_ARRAY: c_int = capi_core.ONEZ_TYPE_ARRAY;
pub const ONEZ_TYPE_QUOTATION: c_int = capi_core.ONEZ_TYPE_QUOTATION;
pub const ONEZ_TYPE_HASH: c_int = capi_core.ONEZ_TYPE_HASH;
pub const ONEZ_TYPE_VECTOR: c_int = capi_core.ONEZ_TYPE_VECTOR;
pub const ONEZ_TYPE_BYTE_ARRAY: c_int = capi_core.ONEZ_TYPE_BYTE_ARRAY;
pub const ONEZ_TYPE_SET: c_int = capi_core.ONEZ_TYPE_SET;
pub const ONEZ_TYPE_MUTABLE_MAP: c_int = capi_core.ONEZ_TYPE_MUTABLE_MAP;
pub const ONEZ_TYPE_STREAM: c_int = capi_core.ONEZ_TYPE_STREAM;
pub const ONEZ_TYPE_RESOURCE: c_int = capi_core.ONEZ_TYPE_RESOURCE;
pub const ONEZ_TYPE_TAGGED: c_int = capi_core.ONEZ_TYPE_TAGGED;
pub const ONEZ_TYPE_ITERATOR: c_int = capi_core.ONEZ_TYPE_ITERATOR;
pub const ONEZ_TYPE_TYPE_VAL: c_int = capi_core.ONEZ_TYPE_TYPE_VAL;
pub const ONEZ_TYPE_UNIT: c_int = capi_core.ONEZ_TYPE_UNIT;
pub const ONEZ_TYPE_STRUCT: c_int = capi_core.ONEZ_TYPE_STRUCT;
pub const ONEZ_TYPE_VALUE_MAP: c_int = capi_core.ONEZ_TYPE_VALUE_MAP;
pub const ONEZ_TYPE_MUTABLE_VALUE_MAP: c_int = capi_core.ONEZ_TYPE_MUTABLE_VALUE_MAP;

// Error code constants.
pub const ONEZ_OK: c_int = 0;
pub const ONEZ_ERR_NULL_HANDLE: c_int = -1;
pub const ONEZ_ERR_TYPE_MISMATCH: c_int = 1;
pub const ONEZ_ERR_STACK_UNDERFLOW: c_int = 2;
pub const ONEZ_ERR_ALLOC: c_int = 3;
pub const ONEZ_ERR_NULL_VALUE: c_int = -2;
pub const ONEZ_ERR_INDEX_OUT_OF_RANGE: c_int = 4;
pub const ONEZ_ERR_KEY_NOT_FOUND: c_int = 5;
pub const ONEZ_ERR_LOAD_FAILED: c_int = 6;
pub const ONEZ_ERR_NOT_HOST_WORD: c_int = 7;
pub const ONEZ_ERR_INVALID_EFFECT: c_int = 8;
pub const ONEZ_ERR_WORD_NOT_FOUND: c_int = 9;
pub const ONEZ_ERR_ISOLATION_UNDERFLOW: c_int = 10;
pub const ONEZ_ERR_DEBUGGER_NOT_ACTIVE: c_int = 11;
pub const ONEZ_ERR_BREAKPOINT_NOT_FOUND: c_int = 12;
pub const ONEZ_ERR_INVALID_VALUE: c_int = 13;

// Debug event constants for onez_debug_set_callback.
pub const ONEZ_EVENT_PAUSED: c_int = 0;
pub const ONEZ_EVENT_RESUMED: c_int = 1;
pub const ONEZ_EVENT_BREAKPOINT_HIT: c_int = 2;
pub const ONEZ_EVENT_STEP_COMPLETED: c_int = 3;

// Debug callback function type.
pub const OnezDebugCallbackFn = *const fn (c_int, ?*anyopaque, ?*anyopaque) callconv(.c) void;

// Diagnostic severity constants returned by onez_diag_severity.
// These match @intFromEnum of effect_inference.Severity by declaration order.
pub const ONEZ_DIAG_ERROR: c_int = 0;
pub const ONEZ_DIAG_WARNING: c_int = 1;
pub const ONEZ_DIAG_NOTE: c_int = 2;

comptime {
    std.debug.assert(@intFromEnum(effect_inference.Severity.err) == ONEZ_DIAG_ERROR);
    std.debug.assert(@intFromEnum(effect_inference.Severity.warning) == ONEZ_DIAG_WARNING);
    std.debug.assert(@intFromEnum(effect_inference.Severity.note) == ONEZ_DIAG_NOTE);
}

/// Initialize the 1z runtime with primitives only; no prelude is loaded.
///
/// Call onez_load_prelude() afterwards to load the default or a custom
/// prelude, or skip the prelude entirely for bare-metal embedding.
export fn onez_init_no_prelude() ?*anyopaque {
    const root = acquireRootAllocator() orelse return null;
    const allocator = root.allocator;

    const ctx = allocator.create(Context) catch return null;
    ctx.* = Context.init(allocator);

    // Freestanding builds have no filesystem to discover the stdlib from;
    // ctx.stdlib_path stays null and any `use` of a stdlib module relies on
    // the embedded fallback (or fails fast).
    if (!is_freestanding) {
        var self_exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fs.selfExeDirPath(&self_exe_buf)) |exe_dir| {
            const lib_path = std.fs.path.join(ctx.quotationAllocator(), &.{ exe_dir, "../lib" }) catch null;
            if (lib_path) |lp| {
                var real_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (std.fs.cwd().realpath(lp, &real_buf)) |real| {
                    ctx.stdlib_path = ctx.quotationAllocator().dupe(u8, real) catch null;
                } else |_| {}
            }
        } else |_| {}
    }

    const handle = allocator.create(OnezHandle) catch return null;
    handle.* = .{
        .gpa = root.gpa,
        .allocator = allocator,
        .ctx = ctx,
    };
    return handle;
}

const RootAllocator = struct {
    allocator: std.mem.Allocator,
    /// Non-null only on the Debug-hosted path, where the GPA is a heap-allocated
    /// stateful object that `onez_deinit` leak-checks and frees. The release
    /// `c_allocator` and freestanding static-buffer paths carry no such object.
    gpa: ?*HostGpa,
};

fn acquireRootAllocator() ?RootAllocator {
    if (is_freestanding) {
        if (!freestanding_root_inited) {
            freestanding_root_fba = std.heap.FixedBufferAllocator.init(&freestanding_heap_buf);
            freestanding_root_inited = true;
        }
        return .{ .allocator = freestanding_root_fba.allocator(), .gpa = null };
    }
    if (use_libc_allocator) {
        return .{ .allocator = std.heap.c_allocator, .gpa = null };
    }
    const gpa = std.heap.smp_allocator.create(HostGpa) catch return null;
    gpa.* = .{};
    return .{ .allocator = gpa.allocator(), .gpa = gpa };
}

/// Initialize the 1z runtime and load the default embedded prelude.
///
/// Equivalent to onez_init_no_prelude() followed by
/// onez_load_prelude(handle, NULL).
export fn onez_init() ?*anyopaque {
    const handle = onez_init_no_prelude() orelse return null;
    if (onez_load_prelude(handle, null) != ONEZ_OK) {
        onez_deinit(handle);
        return null;
    }
    return handle;
}

/// Push the entry file's durable local frame and point `import_frame_index`,
/// `durable_frame_floor`, and `image_entry_import_frame` at it.
///
/// The generated AOT `main` calls this once, right after init and before any image load, on every
/// tier. Without the frame, a definition made at binary runtime lands in the prelude frame or in
/// the native dictionary, where `Dictionary.put` replaces a native's slot in place, and neither
/// collision guard can fire.
///
/// The frame is deliberately not pushed inside `onez_init`, so a C host embedder keeps the
/// context shape it sees today.
export fn onez_push_entry_frame(ptr: ?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;

    ctx.pushLocalFrame() catch return ONEZ_ERR_ALLOC;
    ctx.import_frame_index = ctx.local_frames.items.len - 1;
    ctx.durable_frame_floor = ctx.import_frame_index;
    ctx.image_entry_import_frame = ctx.import_frame_index;
    return ONEZ_OK;
}

/// Seed the durable entry frame with the entry file's own top-level names, from the baked tables
/// the freeze emitted. The generated AOT `main` calls this once, after the image hookup restored
/// the entry imports and before `onez_runtime_register_compiled`.
///
/// `effects` entries are bare-name effect bodies ("x y -- z") or NULL for a word that declared
/// none; each is parsed onto the process-lifetime allocator, so the boxed effect outlives every
/// copy of the binding. `word_ids` entries are the freeze-assigned ids, -1 for a word that was
/// never compiled. `dispatch_ids` entries are each word's own freeze-time dispatch id. `flags`
/// bit 0 marks a generated word, bit 1 a const one, and bit 2 a generic one.
///
/// A boot that never pushed the frame, an embedder's shape, is a no-op success.
export fn onez_seed_entry_words(
    ptr: ?*anyopaque,
    names: ?[*]const [*:0]const u8,
    effects: ?[*]const ?[*:0]const u8,
    word_ids: ?[*]const i32,
    dispatch_ids: ?[*]const u64,
    flags: ?[*]const u8,
    count: u32,
) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;
    if (ctx.image_entry_import_frame == null) return ONEZ_OK;
    if (count == 0) return ONEZ_OK;

    const names_arr = names orelse return ONEZ_ERR_NULL_VALUE;
    const effects_arr = effects orelse return ONEZ_ERR_NULL_VALUE;
    const ids_arr = word_ids orelse return ONEZ_ERR_NULL_VALUE;
    const dispatch_ids_arr = dispatch_ids orelse return ONEZ_ERR_NULL_VALUE;
    const flags_arr = flags orelse return ONEZ_ERR_NULL_VALUE;

    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const effect: ?*const StackEffect = if (effects_arr[i]) |eptr|
            helpers.makeBoxedEffect(ctx.quotationAllocator(), std.mem.span(eptr)) catch return ONEZ_ERR_ALLOC
        else
            null;

        ctx.seedEntryWord(.{
            .name = std.mem.span(names_arr[i]),
            .effect = effect,
            .word_id = if (ids_arr[i] >= 0) @intCast(ids_arr[i]) else null,
            .dispatch_id = dispatch_ids_arr[i],
            .generated = flags_arr[i] & 1 != 0,
            .is_const = flags_arr[i] & 2 != 0,
            .is_generic = flags_arr[i] & 4 != 0,
        }) catch return ONEZ_ERR_ALLOC;
    }
    return ONEZ_OK;
}

/// Give the seeded entry words the interpreted bodies the build kept, from baked tables parallel
/// to the ones `onez_seed_entry_words` read. A word's compiled entry check runs its kept body in
/// place. A NULL `bodies` row keeps no body.
///
/// The bodies are image-encoded, so the generated `main` calls this after the image load patched
/// the slot tables they name. A body that fails to decode fails the boot.
export fn onez_seed_entry_word_bodies(
    ptr: ?*anyopaque,
    names: ?[*]const [*:0]const u8,
    bodies: ?[*]const ?[*]const u8,
    body_lens: ?[*]const u32,
    count: u32,
) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;
    if (ctx.image_entry_import_frame == null) return ONEZ_OK;
    if (count == 0) return ONEZ_OK;

    const names_arr = names orelse return ONEZ_ERR_NULL_VALUE;
    const bodies_arr = bodies orelse return ONEZ_ERR_NULL_VALUE;
    const lens_arr = body_lens orelse return ONEZ_ERR_NULL_VALUE;

    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const bytes = bodies_arr[i] orelse continue;
        const body = aot_image_loader.decodeImageEncodedBody(ctx, bytes[0..lens_arr[i]]) catch |err| return switch (err) {
            error.OutOfMemory => ONEZ_ERR_ALLOC,
            else => ONEZ_ERR_LOAD_FAILED,
        };
        ctx.seedEntryWordBody(std.mem.span(names_arr[i]), body);
    }
    return ONEZ_OK;
}

/// Seed the durable entry frame with the entry file's `use` imports, from the baked tables the
/// freeze emitted. Only a tier whose image carries no entry-import rows emits the call, so a
/// runtime-image interpreter-linked binary keeps the loader's bindings and their real bodies.
///
/// `sources` names each import's defining module, which must already be in the module cache: the
/// generated `main` calls this after the image hookup for that reason. A row whose module or word
/// is absent is skipped rather than guessed at.
///
/// A boot that never pushed the frame, an embedder's shape, is a no-op success.
export fn onez_seed_entry_imports(
    ptr: ?*anyopaque,
    names: ?[*]const [*:0]const u8,
    sources: ?[*]const [*:0]const u8,
    count: u32,
) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;
    if (ctx.image_entry_import_frame == null) return ONEZ_OK;
    if (count == 0) return ONEZ_OK;

    const names_arr = names orelse return ONEZ_ERR_NULL_VALUE;
    const sources_arr = sources orelse return ONEZ_ERR_NULL_VALUE;

    var i: u32 = 0;
    while (i < count) : (i += 1) {
        ctx.seedEntryImport(
            std.mem.span(names_arr[i]),
            std.mem.span(sources_arr[i]),
        ) catch return ONEZ_ERR_ALLOC;
    }
    return ONEZ_OK;
}

/// Attach the baked base scope to the context, from the tables the freeze emitted: the words the
/// interpreted probes find in the frames below the durable floor, with their sources and marker
/// bits. The generated AOT `main` calls this once at boot; the shadow guard's baked rung and the
/// const guard read it so a binary reports the same collisions `1z run` reports.
///
/// A plain field store borrowing the binary's static arrays. Interpreter sessions never call
/// this, which is what keeps both readers inert there.
export fn onez_register_base_scope(
    ptr: ?*anyopaque,
    names: ?[*]const [*:0]const u8,
    sources: ?[*]const ?[*:0]const u8,
    flags: ?[*]const u8,
    count: u32,
) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    if (count == 0) return ONEZ_OK;

    const names_arr = names orelse return ONEZ_ERR_NULL_VALUE;
    const sources_arr = sources orelse return ONEZ_ERR_NULL_VALUE;
    const flags_arr = flags orelse return ONEZ_ERR_NULL_VALUE;

    const scope: context_mod.AotBaseScope = .{
        .names = names_arr,
        .sources = sources_arr,
        .flags = flags_arr,
        .count = count,
    };
    scope.assertSorted();

    handle.ctx.aot_base_scope = scope;
    return ONEZ_OK;
}

export fn onez_deinit(ptr: ?*anyopaque) void {
    const handle = castHandle(ptr) orelse return;
    const allocator = handle.allocator;

    handle.ctx.reportBailStats();

    clearLastError(handle);
    clearDiagnostics(handle);
    handle.diagnostics.deinit(allocator);

    if (handle.debugger) |dbg| {
        handle.ctx.debugger = null;
        dbg.deinit();
        allocator.destroy(dbg);
        handle.debugger = null;
    }

    // Release the owning references carried by popped-value boxes before the context teardown
    // that would report their backings as leaked.
    for (handle.popped_values.items) |slot| {
        container_backing.releaseValue(slot.*);
    }
    handle.popped_values.deinit(allocator);

    // XXX(ripta): forcefully close any unclosed isolation frames to avoid leaks. This
    //             is a bit hacky but it avoids the need for a more complex ownership
    //             model for sink scopes.
    for (handle.saved_sink_scopes.items) |frame| {
        const scope = frame orelse continue;
        scope.sink.discard();
        scope.sink.release();
    }
    handle.saved_sink_scopes.deinit(allocator);

    if (handle.ctx.program_args.len > 0) {
        allocator.free(handle.ctx.program_args);
        handle.ctx.program_args = &.{};
    }

    handle.ctx.deinit();
    if (is_freestanding) {
        // The static FBA-backed heap is never freed; the bare-metal program
        // either runs to completion or hangs. Nothing to tear down beyond the
        // ctx-level deinit above.
        return;
    }
    allocator.destroy(handle.ctx);
    const maybe_gpa = handle.gpa;
    allocator.destroy(handle);
    // Under c_allocator there is no GPA object: the leak check and the
    // smp_allocator destroy are mode-gated no-ops. The Debug path retains both.
    if (maybe_gpa) |gpa| {
        _ = gpa.deinit();
        std.heap.smp_allocator.destroy(gpa);
    }
}

/// Load a prelude into a context.
///
/// If path is null, the default embedded prelude is loaded. If path is
/// non-null, the file at the given null-terminated path is read and used
/// as the prelude source.
export fn onez_load_prelude(ptr: ?*anyopaque, path: ?[*:0]const u8) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;

    ctx.clearExecutionDetails();
    clearLastError(handle);

    if (path) |p| {
        if (is_freestanding) {
            setLastError(handle, "file-based prelude loading is not available on this build", .{});
            return ONEZ_ERR_LOAD_FAILED;
        }
        const filepath = std.mem.span(p);
        const alloc = ctx.quotationAllocator();

        const file = std.fs.cwd().openFile(filepath, .{}) catch {
            setLastError(handle, "failed to open prelude file: {s}", .{filepath});
            return ONEZ_ERR_LOAD_FAILED;
        };
        defer file.close();

        const source = file.readToEndAlloc(alloc, 10 * 1024 * 1024) catch {
            setLastError(handle, "failed to read prelude file: {s}", .{filepath});
            return ONEZ_ERR_LOAD_FAILED;
        };

        ctx.loadPrelude(source) catch |err| {
            captureError(handle, err);
            return ONEZ_ERR_LOAD_FAILED;
        };
    } else {
        ctx.loadPrelude(null) catch |err| {
            captureError(handle, err);
            return ONEZ_ERR_LOAD_FAILED;
        };
    }

    return ONEZ_OK;
}

/// Load the AOT runtime image after the prelude is in place. The
/// generated `main()` for runtime-image AOT binaries calls this once
/// between `onez_init` and `onez_set_args`.
///
/// `header_ptr` points at the embedded `onez_image_v1` symbol; the
/// slot-table pointers point at the first element of the
/// corresponding `onez_image_*_slots[]` arrays. All pointers must
/// remain valid for the lifetime of the runtime. Any slot-table
/// pointer may be NULL when its table was not emitted (zero slots).
export fn onez_load_runtime_image(
    ptr: ?*anyopaque,
    header_ptr: ?*const anyopaque,
    typevalue_slots_ptr: ?*anyopaque,
    struct_type_slots_ptr: ?*anyopaque,
    marker_slots_ptr: ?*anyopaque,
    parameter_slots_ptr: ?*anyopaque,
    tagged_slots_ptr: ?*anyopaque,
    mutable_map_slots_ptr: ?*anyopaque,
    mutable_value_map_slots_ptr: ?*anyopaque,
    struct_instance_slots_ptr: ?*anyopaque,
    vector_slots_ptr: ?*anyopaque,
    once_cell_slots_ptr: ?*anyopaque,
    protocoldescriptor_slots_ptr: ?*anyopaque,
    constraintcombinator_slots_ptr: ?*anyopaque,
) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;

    const hp = header_ptr orelse {
        setLastError(handle, "onez_load_runtime_image: NULL header pointer", .{});
        return ONEZ_ERR_LOAD_FAILED;
    };
    const header: *const aot_image_loader.Header = @ptrCast(@alignCast(hp));

    const typevalue_slots: ?aot_image_loader.SlotTable = if (typevalue_slots_ptr) |sp|
        @ptrCast(@alignCast(sp))
    else
        null;
    const struct_type_slots: ?aot_image_loader.StructTypeSlotTable = if (struct_type_slots_ptr) |sp|
        @ptrCast(@alignCast(sp))
    else
        null;
    const marker_slots: ?aot_image_loader.MarkerSlotTable = if (marker_slots_ptr) |sp|
        @ptrCast(@alignCast(sp))
    else
        null;
    const parameter_slots: ?aot_image_loader.ParameterSlotTable = if (parameter_slots_ptr) |sp|
        @ptrCast(@alignCast(sp))
    else
        null;
    const tagged_slots: ?aot_image_loader.TaggedSlotTable = if (tagged_slots_ptr) |sp|
        @ptrCast(@alignCast(sp))
    else
        null;
    const mutable_map_slots: ?aot_image_loader.MutableMapSlotTable = if (mutable_map_slots_ptr) |sp|
        @ptrCast(@alignCast(sp))
    else
        null;
    const mutable_value_map_slots: ?aot_image_loader.MutableValueMapSlotTable = if (mutable_value_map_slots_ptr) |sp|
        @ptrCast(@alignCast(sp))
    else
        null;
    const struct_instance_slots: ?aot_image_loader.StructInstanceSlotTable = if (struct_instance_slots_ptr) |sp|
        @ptrCast(@alignCast(sp))
    else
        null;
    const vector_slots: ?aot_image_loader.VectorSlotTable = if (vector_slots_ptr) |sp|
        @ptrCast(@alignCast(sp))
    else
        null;
    const once_cell_slots: ?aot_image_loader.OnceCellSlotTable = if (once_cell_slots_ptr) |sp|
        @ptrCast(@alignCast(sp))
    else
        null;
    const protocoldescriptor_slots: ?aot_image_loader.ProtocolDescriptorSlotTable = if (protocoldescriptor_slots_ptr) |sp|
        @ptrCast(@alignCast(sp))
    else
        null;
    const constraintcombinator_slots: ?aot_image_loader.ConstraintCombinatorSlotTable = if (constraintcombinator_slots_ptr) |sp|
        @ptrCast(@alignCast(sp))
    else
        null;

    aot_image_loader.loadIntoContext(ctx, header, .{
        .typevalues = typevalue_slots,
        .struct_types = struct_type_slots,
        .markers = marker_slots,
        .parameters = parameter_slots,
        .tagged = tagged_slots,
        .mutable_maps = mutable_map_slots,
        .mutable_value_maps = mutable_value_map_slots,
        .struct_instances = struct_instance_slots,
        .vectors = vector_slots,
        .once_cells = once_cell_slots,
        .protocol_descriptors = protocoldescriptor_slots,
        .constraint_combinators = constraintcombinator_slots,
    }, null) catch |err| {
        captureError(handle, err);
        return ONEZ_ERR_LOAD_FAILED;
    };
    return ONEZ_OK;
}

export fn onez_eval(ptr: ?*anyopaque, code: [*]const u8, len: usize) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;
    const alloc = ctx.quotationAllocator();
    const source = code[0..len];

    ctx.clearExecutionDetails();
    clearLastError(handle);

    // Scopes a `pragma{ }` in the evaluated source to this call, the same way a loaded file's
    // pragmas are scoped to the file.
    ctx.pushPragmaFrame() catch return ONEZ_ERR_ALLOC;
    defer ctx.popPragmaFrame();

    // Label evaluated code with a distinct source name so source-location
    // features (debugger breakpoints, current-source inspection) can target
    // it, mirroring onez_eval_file labelling with the file path.
    const old_source = ctx.current_source;
    ctx.current_source = "<eval>";
    defer ctx.current_source = old_source;

    var processor: StatementProcessor = .{};
    defer processor.deinit();

    var start: usize = 0;
    while (start < source.len) {
        const end = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
        const line = source[start..end];
        start = end + 1;

        switch (capi_core.evalStep(ctx, &processor, alloc, line)) {
            .needs_more_input => continue,
            .parse_error, .exec_error => |err| {
                captureError(handle, err);
                return 1;
            },
            .complete => {},
        }
    }

    switch (capi_core.evalFlush(ctx, &processor, alloc)) {
        .needs_more_input => {},
        .parse_error, .exec_error => |err| {
            captureError(handle, err);
            return 1;
        },
        .complete => {},
    }

    return ONEZ_OK;
}

/// Evaluate a .1z file by path. The null-terminated path is opened, read
/// line-by-line, and executed as if passed to onez_eval. No module is
/// created; definitions become visible in the current scope.
export fn onez_eval_file(ptr: ?*anyopaque, path: ?[*:0]const u8) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;
    const alloc = ctx.quotationAllocator();

    ctx.clearExecutionDetails();
    clearLastError(handle);

    // Scopes a `pragma{ }` in the evaluated file to this call, the same way a loaded file's
    // pragmas are scoped to the file.
    ctx.pushPragmaFrame() catch return ONEZ_ERR_ALLOC;
    defer ctx.popPragmaFrame();

    if (is_freestanding) {
        setLastError(handle, "onez_eval_file is not available on this build", .{});
        return ONEZ_ERR_LOAD_FAILED;
    }

    const filepath = std.mem.span(path orelse {
        setLastError(handle, "null path passed to onez_eval_file", .{});
        return ONEZ_ERR_NULL_HANDLE;
    });

    const file = std.fs.cwd().openFile(filepath, .{}) catch {
        setLastError(handle, "file not found: {s}", .{filepath});
        return ONEZ_ERR_LOAD_FAILED;
    };
    defer file.close();

    // Definitions made by the evaluated file freeze `def.source_file = current_source` and
    // outlive this call, so the path is duped onto the context arena rather than borrowed from
    // the host's buffer.
    const source_name = alloc.dupe(u8, filepath) catch {
        setLastError(handle, "allocation failure copying source path", .{});
        return ONEZ_ERR_ALLOC;
    };

    const old_source = ctx.current_source;
    ctx.current_source = source_name;
    defer ctx.current_source = old_source;

    const old_source_dir = ctx.current_source_dir;
    ctx.current_source_dir = std.fs.path.dirname(source_name);
    defer ctx.current_source_dir = old_source_dir;

    var file_buf: [4096]u8 = undefined;
    var reader = file.reader(&file_buf);

    var processor: StatementProcessor = .{};
    defer processor.deinit();

    var line_reader: SourceLineReader = .{};
    defer line_reader.deinit(alloc);

    while (true) {
        const line = line_reader.next(alloc, &reader.interface) catch |err| switch (err) {
            error.EndOfStream => {
                switch (capi_core.evalFlush(ctx, &processor, alloc)) {
                    .needs_more_input => {},
                    .parse_error, .exec_error => |e| {
                        captureError(handle, e);
                        return 1;
                    },
                    .complete => {},
                }
                break;
            },
            else => {
                setLastError(handle, "failed to read file: {s}", .{filepath});
                return ONEZ_ERR_LOAD_FAILED;
            },
        };

        switch (capi_core.evalStep(ctx, &processor, alloc, line)) {
            .needs_more_input => continue,
            .parse_error, .exec_error => |err| {
                captureError(handle, err);
                return 1;
            },
            .complete => {},
        }
    }

    return ONEZ_OK;
}

/// Push an isolation frame. Word definitions, type registrations, dispatch
/// entries, and protocol obligations created after this call are scoped: the
/// definitions are discarded when onez_isolation_end is called, and the
/// obligations are validated then. Stack values are
/// not affected.
///
/// The local frame mirrors what `with-isolation` already does for 1z-level
/// scoped eval: it runs its body through executeQuotationWithFrame, so words
/// defined inside land in a per-scope frame and vanish on exit. Without it, a
/// virtual type's generated constructor would survive into the dictionary and
/// keep constructing after the scope ended.
export fn onez_isolation_begin(ptr: ?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;

    clearLastError(handle);

    // Registrations write to the state target, so the isolation's frames go there.
    const target = ctx.stateTarget();

    target.pushTypeRegistryFrame() catch {
        setLastError(handle, "isolation begin: type registry frame alloc failed", .{});
        return ONEZ_ERR_ALLOC;
    };

    target.pushDispatchFrame() catch {
        target.popTypeRegistryFrame();
        setLastError(handle, "isolation begin: dispatch frame alloc failed", .{});
        return ONEZ_ERR_ALLOC;
    };

    // Under an open sink the isolation drains a nested sink of its own at its end. Outside a load,
    // or under a sink that already closed, no sink opens.
    var sink_scope: ?context_mod.ObligationSinkScope = null;
    if (ctx.obligation_sink) |enclosing| {
        if (enclosing.isOpen()) {
            sink_scope = ctx.enterObligationSink() catch {
                target.popDispatchFrame();
                target.popTypeRegistryFrame();
                setLastError(handle, "isolation begin: obligation sink alloc failed", .{});
                return ONEZ_ERR_ALLOC;
            };
        }
    }

    handle.saved_sink_scopes.append(handle.allocator, sink_scope) catch {
        if (sink_scope) |scope| ctx.leaveObligationSink(scope);
        target.popDispatchFrame();
        target.popTypeRegistryFrame();
        setLastError(handle, "isolation begin: obligation frame alloc failed", .{});
        return ONEZ_ERR_ALLOC;
    };

    ctx.pushLocalFrame() catch {
        if (handle.saved_sink_scopes.pop().?) |scope| ctx.leaveObligationSink(scope);
        target.popDispatchFrame();
        target.popTypeRegistryFrame();
        setLastError(handle, "isolation begin: local frame alloc failed", .{});
        return ONEZ_ERR_ALLOC;
    };

    return ONEZ_OK;
}

/// Pop an isolation frame, discarding type-system side effects created
/// since the matching onez_isolation_begin call.
///
/// Under a nested sink, the deferred protocol checks are validated first, while the isolation's
/// definitions are still in scope. A failed check is reported after every frame has popped, so a
/// failed end leaves nothing behind.
///
/// A failed check returns 1, the literal `onez_eval` returns for an error. No named code covers a
/// user-level evaluation failure.
export fn onez_isolation_end(ptr: ?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;

    clearLastError(handle);

    if (handle.saved_sink_scopes.items.len == 0) {
        setLastError(handle, "onez_isolation_end called without matching begin", .{});
        return ONEZ_ERR_ISOLATION_UNDERFLOW;
    }

    const target = ctx.stateTarget();
    const sink_scope = handle.saved_sink_scopes.pop().?;

    var drain_error: ?anyerror = null;
    if (sink_scope) |scope| {
        protocols.drainObligationSink(ctx, scope.sink) catch |err| {
            drain_error = err;
            captureError(handle, err);
        };
        ctx.leaveObligationSink(scope);
    }

    ctx.popLocalFrame();
    target.popDispatchFrame();
    target.popTypeRegistryFrame();

    if (drain_error != null) return 1;

    return ONEZ_OK;
}

/// Convenience wrapper: evaluate code within an isolation scope.
/// Equivalent to begin + eval + end. The end always runs, even if eval failed.
export fn onez_eval_isolated(ptr: ?*anyopaque, code: [*]const u8, len: usize) c_int {
    const begin_rc = onez_isolation_begin(ptr);
    if (begin_rc != ONEZ_OK) return begin_rc;

    const eval_rc = onez_eval(ptr, code, len);
    const end_rc = onez_isolation_end(ptr);

    if (eval_rc != ONEZ_OK) return eval_rc;
    return end_rc;
}

/// Test seam. Runs while a check's child is still alive, after analysis.
var check_probe: if (builtin.is_test) ?*const fn (*Context) void else void = if (builtin.is_test) null else {};

/// Run static analysis on a chunk of 1z source without executing
/// non-definition statements.
///
/// The call analyzes on a child of the handle's context that it builds and tears down. It parses
/// the buffer line-by-line using the same statement processor as `onez_eval`. Definition
/// statements (those ending in `;`) register on the child. Non-definition statements are parsed
/// and dropped. After parsing, stack-effect inference, type checking, and arity validation run
/// over every compound word the checked source defines, attributed to the handle's current source
/// name. Diagnostics are copied onto the handle and can be iterated with the `onez_diag_*`
/// accessors.
///
/// Nothing the checked source registers survives the call: not its words, its `method{` arms, nor
/// its types. The handle's own definitions are read but not analyzed, even when they carry the
/// same source name. A module the host already loaded is reused. A module the checked source
/// loads itself is read again on each call.
///
/// Returns `ONEZ_OK` (0) when no error-severity diagnostics were produced
/// and parsing succeeded; returns `1` if any error diagnostic was produced
/// or parsing failed. Warnings and notes do not affect the return code.
/// A parse or execution error stops the check. It surfaces through `onez_last_error` and
/// `onez_print_error` and does not populate the diagnostics list.
export fn onez_check(ptr: ?*anyopaque, code: [*]const u8, len: usize) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;
    const source = code[0..len];

    ctx.clearExecutionDetails();
    clearLastError(handle);
    clearDiagnostics(handle);

    var child = Context.initChild(handle.allocator, ctx, .analysis_reusing) catch return ONEZ_ERR_ALLOC;
    defer child.deinit();

    analysis_build.begin(&child, ctx.current_source, ctx.current_source_dir) catch return ONEZ_ERR_ALLOC;

    const alloc = child.quotationAllocator();

    var processor: StatementProcessor = .{};
    defer processor.deinit();

    var start: usize = 0;
    while (start < source.len) {
        const end = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
        const line = source[start..end];
        start = end + 1;

        switch (processor.feedLine(alloc, line, &child)) {
            .needs_more_input => continue,
            .parse_error => |err| {
                captureChildError(handle, &child, err);
                return 1;
            },
            .complete => |instrs| {
                if (instrs.len > 0 and Context.isCheckStatement(instrs)) {
                    child.executeQuotation(.{ .instructions = instrs }) catch |err| {
                        captureChildError(handle, &child, err);
                        return 1;
                    };
                }
                processor.reset();
            },
        }
    }

    switch (processor.flush(alloc, &child)) {
        .needs_more_input => {},
        .parse_error => |err| {
            captureChildError(handle, &child, err);
            return 1;
        },
        .complete => |instrs| {
            if (instrs.len > 0 and Context.isCheckStatement(instrs)) {
                child.executeQuotation(.{ .instructions = instrs }) catch |err| {
                    captureChildError(handle, &child, err);
                    return 1;
                };
            }
        },
    }

    const settings = effect_inference.readCheckPragmas(&child);

    var engine = effect_inference.InferenceEngine.init(
        &child,
        child.quotationAllocator(),
        settings.severity_override,
        settings.suppressed,
        settings.suppress_undeclared,
        child.getAnyTypeSentinel(),
        settings.type_check_mode,
        settings.arity_check_mode,
        settings.default_arm_mode,
        settings.never_returns_mode,
    );
    defer engine.deinit();

    engine.analyzeAll(child.current_source) catch {
        setLastError(handle, "onez_check: effect inference failed", .{});
        return 1;
    };

    if (comptime builtin.is_test) {
        if (check_probe) |probe| probe(&child);
    }

    // Deep-copy diagnostics BEFORE engine.deinit frees their `message` slices.
    const handle_alloc = handle.allocator;
    handle.diagnostics.ensureTotalCapacity(handle_alloc, engine.getDiagnostics().len) catch {
        setLastError(handle, "onez_check: failed to allocate diagnostics buffer", .{});
        return 1;
    };

    var any_error = false;
    for (engine.getDiagnostics()) |diag| {
        const msg_copy = handle_alloc.dupeZ(u8, diag.message) catch {
            setLastError(handle, "onez_check: failed to copy diagnostic message", .{});
            return 1;
        };
        const word_copy = handle_alloc.dupeZ(u8, diag.word_name) catch {
            freeZ(handle_alloc, msg_copy);
            setLastError(handle, "onez_check: failed to copy diagnostic word", .{});
            return 1;
        };
        var source_copy: ?[:0]const u8 = null;
        if (diag.source_file) |sf| {
            source_copy = handle_alloc.dupeZ(u8, sf) catch {
                freeZ(handle_alloc, msg_copy);
                freeZ(handle_alloc, word_copy);
                setLastError(handle, "onez_check: failed to copy diagnostic source", .{});
                return 1;
            };
        }

        handle.diagnostics.appendAssumeCapacity(.{
            .severity = diag.severity,
            .message = msg_copy,
            .source_file = source_copy,
            .source_line = diag.source_line,
            .word_name = word_copy,
        });

        if (diag.severity == .err) any_error = true;
    }

    return if (any_error) 1 else ONEZ_OK;
}

/// Return the number of diagnostics produced by the most recent
/// `onez_check` call on this handle.
export fn onez_diag_count(ptr: ?*anyopaque) usize {
    const handle = castHandle(ptr) orelse return 0;
    return handle.diagnostics.items.len;
}

/// Return the severity of the diagnostic at `index`, one of
/// `ONEZ_DIAG_ERROR`, `ONEZ_DIAG_WARNING`, `ONEZ_DIAG_NOTE`. Returns `-1`
/// if the handle is null or the index is out of range.
export fn onez_diag_severity(ptr: ?*anyopaque, index: usize) c_int {
    const handle = castHandle(ptr) orelse return -1;
    if (index >= handle.diagnostics.items.len) return -1;
    return @intFromEnum(handle.diagnostics.items[index].severity);
}

/// Return the human-readable message of the diagnostic at `index`. The
/// returned pointer is valid until the next `onez_check` call on this
/// handle. Returns null on null handle or out-of-range index.
export fn onez_diag_message(ptr: ?*anyopaque, index: usize) ?[*:0]const u8 {
    const handle = castHandle(ptr) orelse return null;
    if (index >= handle.diagnostics.items.len) return null;
    return handle.diagnostics.items[index].message.ptr;
}

/// Return the source file attributed to the diagnostic at `index`, or
/// null if the diagnostic has no associated source file or the index is
/// out of range. The returned pointer is valid until the next
/// `onez_check` call on this handle.
export fn onez_diag_source(ptr: ?*anyopaque, index: usize) ?[*:0]const u8 {
    const handle = castHandle(ptr) orelse return null;
    if (index >= handle.diagnostics.items.len) return null;
    const src = handle.diagnostics.items[index].source_file orelse return null;
    return src.ptr;
}

/// Return the source line of the diagnostic at `index`, or `0` if the
/// line is unknown, the handle is null, or the index is out of range.
export fn onez_diag_line(ptr: ?*anyopaque, index: usize) usize {
    const handle = castHandle(ptr) orelse return 0;
    if (index >= handle.diagnostics.items.len) return 0;
    return handle.diagnostics.items[index].source_line;
}

/// Return the name of the word the diagnostic at `index` was reported
/// against. The returned pointer is valid until the next `onez_check`
/// call on this handle. Returns null on null handle or out-of-range
/// index.
export fn onez_diag_word(ptr: ?*anyopaque, index: usize) ?[*:0]const u8 {
    const handle = castHandle(ptr) orelse return null;
    if (index >= handle.diagnostics.items.len) return null;
    return handle.diagnostics.items[index].word_name.ptr;
}

/// Register a host callback as a 1z word.
///
/// The callback receives a pointer to the 1z handle, allowing it to manipulate the 1z stack
/// and call other API functions. The callback can return a non-zero error code to indicate
/// failure, which will propagate as a runtime error in 1z.
///
/// The callback can also set the last error message on the handle to provide more details
/// about the failure, which will be included in the 1z error report.
export fn onez_register_word(ptr: ?*anyopaque, name: ?[*:0]const u8, callback: ?HostCallbackFn, user_data: ?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    clearLastError(handle);
    handle.ctx.clearExecutionDetails();

    const name_ptr = name orelse {
        setLastError(handle, "null name passed to onez_register_word", .{});
        return ONEZ_ERR_NULL_VALUE;
    };
    const callback_fn = callback orelse {
        setLastError(handle, "null callback passed to onez_register_word", .{});
        return ONEZ_ERR_NULL_VALUE;
    };

    const name_slice = std.mem.span(name_ptr);
    if (name_slice.len == 0) {
        setLastError(handle, "empty name passed to onez_register_word", .{});
        return ONEZ_ERR_TYPE_MISMATCH;
    }

    capi_core.defineHostWord(handle.ctx, name_slice, null, callback_fn, ptr, user_data) catch |err| {
        if (handle.ctx.pending_error_message) |msg| {
            setLastError(handle, "{s}", .{msg});
        } else {
            captureError(handle, err);
        }
        return 1;
    };

    return ONEZ_OK;
}

/// Strip optional surrounding parentheses and whitespace from an effect string.
/// "( a b -- c )" -> "a b -- c"
/// "a b -- c"     -> "a b -- c"  (no change)
fn stripEffectParens(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t");
    if (s.len >= 2 and s[0] == '(' and s[s.len - 1] == ')') {
        s = std.mem.trim(u8, s[1 .. s.len - 1], " \t");
    }
    return s;
}

/// Register a host callback as a 1z word with an optional stack effect annotation.
///
/// The effect_str may be NULL (no effect), empty (no effect), or a stack effect
/// string such as "a b -- c" or "( a b -- c )". Parentheses are stripped
/// automatically. The effect is visible through `help` and `>word-info`.
export fn onez_register_word_with_effect(
    ptr: ?*anyopaque,
    name: ?[*:0]const u8,
    effect_str: ?[*:0]const u8,
    callback: ?HostCallbackFn,
    user_data: ?*anyopaque,
) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    clearLastError(handle);
    handle.ctx.clearExecutionDetails();

    const name_ptr = name orelse {
        setLastError(handle, "null name passed to onez_register_word_with_effect", .{});
        return ONEZ_ERR_NULL_VALUE;
    };
    const callback_fn = callback orelse {
        setLastError(handle, "null callback passed to onez_register_word_with_effect", .{});
        return ONEZ_ERR_NULL_VALUE;
    };

    const name_slice = std.mem.span(name_ptr);
    if (name_slice.len == 0) {
        setLastError(handle, "empty name passed to onez_register_word_with_effect", .{});
        return ONEZ_ERR_TYPE_MISMATCH;
    }

    const parsed_effect: ?*const StackEffect = if (effect_str) |eptr| blk: {
        const raw = std.mem.span(eptr);
        if (raw.len == 0) break :blk null;
        const stripped = stripEffectParens(raw);
        if (std.mem.indexOf(u8, stripped, "--") == null) {
            setLastError(handle, "stack effect string must contain '--'", .{});
            return ONEZ_ERR_INVALID_EFFECT;
        }
        break :blk helpers.makeBoxedEffect(handle.ctx.quotationAllocator(), stripped) catch {
            setLastError(handle, "invalid stack effect string", .{});
            return ONEZ_ERR_INVALID_EFFECT;
        };
    } else null;

    capi_core.defineHostWord(handle.ctx, name_slice, parsed_effect, callback_fn, ptr, user_data) catch |err| {
        if (handle.ctx.pending_error_message) |msg| {
            setLastError(handle, "{s}", .{msg});
        } else {
            captureError(handle, err);
        }
        return 1;
    };

    return ONEZ_OK;
}

/// Remove a previously registered host word from the dictionary.
export fn onez_unregister_word(ptr: ?*anyopaque, name: ?[*:0]const u8) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    clearLastError(handle);
    handle.ctx.clearExecutionDetails();

    const name_ptr = name orelse {
        setLastError(handle, "null name passed to onez_unregister_word", .{});
        return ONEZ_ERR_NULL_VALUE;
    };
    const name_slice = std.mem.span(name_ptr);

    const definition = handle.ctx.lookupWord(name_slice) orelse {
        setLastError(handle, "word '{s}' not found", .{name_slice});
        return ONEZ_ERR_KEY_NOT_FOUND;
    };

    switch (definition.action) {
        .host_callback => {},
        else => {
            setLastError(handle, "word '{s}' is not a host callback", .{name_slice});
            return ONEZ_ERR_NOT_HOST_WORD;
        },
    }

    const removed = handle.ctx.removeWord(name_slice) catch |err| {
        captureError(handle, err);
        return ONEZ_ERR_ALLOC;
    };
    if (!removed) {
        setLastError(handle, "word '{s}' could not be removed", .{name_slice});
        return ONEZ_ERR_KEY_NOT_FOUND;
    }

    return ONEZ_OK;
}

/// Set a custom error message from within a host callback.
// ( ctx msg len -- )
export fn onez_set_error(ptr: ?*anyopaque, msg: ?[*]const u8, len: usize) void {
    const handle = castHandle(ptr) orelse return;
    const msg_ptr = msg orelse return;
    handle.ctx.pending_error_message = std.fmt.allocPrint(
        handle.ctx.arena.allocator(),
        "{s}",
        .{msg_ptr[0..len]},
    ) catch null;
}

/// Look up a type by name. Returns an opaque handle for use with
/// onez_register_method, or NULL if the type is not found.
export fn onez_lookup_type(ptr: ?*anyopaque, name: ?[*:0]const u8) ?*anyopaque {
    const handle = castHandle(ptr) orelse return null;
    const name_ptr = name orelse return null;
    const name_slice = std.mem.span(name_ptr);

    if (name_slice.len == 0) return null;
    const tv = handle.ctx.lookupTypeValueByName(name_slice) orelse return null;

    return @ptrCast(@constCast(tv));
}

/// Register a host callback as a method on an existing generic word for
/// a specific type combination.
export fn onez_register_method(
    ptr: ?*anyopaque,
    word_name: ?[*:0]const u8,
    type_a: ?*anyopaque,
    type_b: ?*anyopaque,
    callback: ?HostCallbackFn,
    user_data: ?*anyopaque,
) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    clearLastError(handle);
    handle.ctx.clearExecutionDetails();

    const name_ptr = word_name orelse {
        setLastError(handle, "null word_name passed to onez_register_method", .{});
        return ONEZ_ERR_NULL_VALUE;
    };
    const callback_fn = callback orelse {
        setLastError(handle, "null callback passed to onez_register_method", .{});
        return ONEZ_ERR_NULL_VALUE;
    };

    const name_slice = std.mem.span(name_ptr);
    if (name_slice.len == 0) {
        setLastError(handle, "empty word_name passed to onez_register_method", .{});
        return ONEZ_ERR_NULL_VALUE;
    }

    const dispatch_id = handle.ctx.resolveDispatchId(name_slice) orelse {
        setLastError(handle, "word '{s}' not found in dictionary", .{name_slice});
        return ONEZ_ERR_WORD_NOT_FOUND;
    };

    const any_sentinel = handle.ctx.getDispatchAnySentinel();
    const unary_sentinel = handle.ctx.getDispatchUnarySentinel();

    const desc_a: *const value_mod.TypeDescriptor = if (type_a) |ta|
        (@as(*const TypeValue, @ptrCast(@alignCast(ta)))).descriptor orelse {
            setLastError(handle, "type_a has no descriptor", .{});
            return ONEZ_ERR_TYPE_MISMATCH;
        }
    else
        any_sentinel.descriptor.?;

    // A null type_b means a unary registration: "unary method for type T"
    // (type_a set) or "unary wildcard" (type_a null). Both key the second
    // slot with the unary sentinel; only the first slot distinguishes them.
    // Keying it with the any sentinel instead would record a binary
    // (type_a, any) method that unary dispatch never consults.
    const desc_b: *const value_mod.TypeDescriptor = if (type_b) |tb|
        (@as(*const TypeValue, @ptrCast(@alignCast(tb)))).descriptor orelse {
            setLastError(handle, "type_b has no descriptor", .{});
            return ONEZ_ERR_TYPE_MISMATCH;
        }
    else
        unary_sentinel.descriptor.?;

    const key = DispatchKey{
        .dispatch_id = dispatch_id,
        .type_a = desc_a,
        .type_b = desc_b,
    };

    // The host's name buffer is borrowed, and the method outlives this call.
    const method_name = handle.ctx.quotationAllocator().dupe(u8, name_slice) catch {
        setLastError(handle, "allocation failure copying method name", .{});
        return ONEZ_ERR_ALLOC;
    };

    const entry = DispatchEntry{
        .body = .{ .host_callback = HostCallback{
            .handle = ptr,
            .callback = callback_fn,
            .user_data = user_data,
            .name = method_name,
        } },
    };

    handle.ctx.registerDispatch(key, entry, true) catch |err| {
        captureError(handle, err);
        return ONEZ_ERR_ALLOC;
    };

    return ONEZ_OK;
}

export fn onez_push_int(ptr: ?*anyopaque, value: i64) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    capi_core.pushInt(handle.ctx, value) catch {
        setLastError(handle, "allocation failure pushing int", .{});
        return ONEZ_ERR_ALLOC;
    };
    return ONEZ_OK;
}

export fn onez_push_double(ptr: ?*anyopaque, value: f64) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    capi_core.pushDouble(handle.ctx, value) catch {
        setLastError(handle, "allocation failure pushing double", .{});
        return ONEZ_ERR_ALLOC;
    };
    return ONEZ_OK;
}

export fn onez_push_bool(ptr: ?*anyopaque, value: bool) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    capi_core.pushBool(handle.ctx, value) catch {
        setLastError(handle, "allocation failure pushing bool", .{});
        return ONEZ_ERR_ALLOC;
    };
    return ONEZ_OK;
}

export fn onez_push_string(ptr: ?*anyopaque, data: [*]const u8, len: usize) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    capi_core.pushString(handle.ctx, data[0..len]) catch {
        setLastError(handle, "allocation failure pushing string", .{});
        return ONEZ_ERR_ALLOC;
    };
    return ONEZ_OK;
}

export fn onez_pop_value(ptr: ?*anyopaque, out: *?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const slot = capi_core.popValueBoxed(handle.ctx) catch |err| switch (err) {
        error.StackUnderflow => {
            setLastError(handle, "stack underflow: cannot pop value from empty stack", .{});
            return ONEZ_ERR_STACK_UNDERFLOW;
        },
        else => {
            setLastError(handle, "allocation failure creating value handle", .{});
            return ONEZ_ERR_ALLOC;
        },
    };
    handle.popped_values.append(handle.allocator, slot) catch {
        handle.ctx.stack.pushMoved(slot.*) catch {};
        setLastError(handle, "allocation failure tracking value handle", .{});
        return ONEZ_ERR_ALLOC;
    };
    out.* = slot;
    return ONEZ_OK;
}

export fn onez_push_value(ptr: ?*anyopaque, val_ptr: ?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const vp = val_ptr orelse {
        setLastError(handle, "null value handle passed to onez_push_value", .{});
        return ONEZ_ERR_NULL_VALUE;
    };
    const value: *const Value = @ptrCast(@alignCast(vp));
    capi_core.pushBoxedValue(handle.ctx, value) catch {
        setLastError(handle, "allocation failure pushing value", .{});
        return ONEZ_ERR_ALLOC;
    };
    return ONEZ_OK;
}

export fn onez_value_type(val_ptr: ?*anyopaque) c_int {
    const vp = val_ptr orelse return ONEZ_TYPE_UNKNOWN;
    const value: *const Value = @ptrCast(@alignCast(vp));
    return valueTypeToInt(value.*);
}

export fn onez_array_length(val_ptr: ?*anyopaque) usize {
    const vp = val_ptr orelse return 0;
    const value: *const Value = @ptrCast(@alignCast(vp));
    return switch (value.*) {
        .array => |a| a.items.len,
        else => 0,
    };
}

export fn onez_array_get(ptr: ?*anyopaque, val_ptr: ?*anyopaque, index: usize, out: *?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const vp = val_ptr orelse {
        setLastError(handle, "null value handle passed to onez_array_get", .{});
        return ONEZ_ERR_NULL_VALUE;
    };
    const value: *const Value = @ptrCast(@alignCast(vp));
    switch (value.*) {
        .array => |a| {
            if (index >= a.items.len) {
                setLastError(handle, "index {d} out of range for array of length {d}", .{ index, a.items.len });
                return ONEZ_ERR_INDEX_OUT_OF_RANGE;
            }
            const slot = handle.ctx.quotationAllocator().create(Value) catch {
                setLastError(handle, "allocation failure creating value handle", .{});
                return ONEZ_ERR_ALLOC;
            };
            slot.* = a.items[index];
            out.* = slot;
            return ONEZ_OK;
        },
        else => {
            setLastError(handle, "type mismatch: expected array, got {s}", .{@tagName(value.*)});
            return ONEZ_ERR_TYPE_MISMATCH;
        },
    }
}

export fn onez_hash_get(ptr: ?*anyopaque, val_ptr: ?*anyopaque, key: [*]const u8, key_len: usize, out: *?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const vp = val_ptr orelse {
        setLastError(handle, "null value handle passed to onez_hash_get", .{});
        return ONEZ_ERR_NULL_VALUE;
    };
    const value: *const Value = @ptrCast(@alignCast(vp));
    switch (value.*) {
        .hash => |h| {
            const found = h.map.get(key[0..key_len]) orelse {
                setLastError(handle, "key not found", .{});
                return ONEZ_ERR_KEY_NOT_FOUND;
            };
            const slot = handle.ctx.quotationAllocator().create(Value) catch {
                setLastError(handle, "allocation failure creating value handle", .{});
                return ONEZ_ERR_ALLOC;
            };
            slot.* = found;
            out.* = slot;
            return ONEZ_OK;
        },
        else => {
            setLastError(handle, "type mismatch: expected hash, got {s}", .{@tagName(value.*)});
            return ONEZ_ERR_TYPE_MISMATCH;
        },
    }
}

export fn onez_hash_keys(ptr: ?*anyopaque, val_ptr: ?*anyopaque, out: *?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const vp = val_ptr orelse {
        setLastError(handle, "null value handle passed to onez_hash_keys", .{});
        return ONEZ_ERR_NULL_VALUE;
    };
    const value: *const Value = @ptrCast(@alignCast(vp));
    switch (value.*) {
        .hash => |h| {
            const alloc = handle.ctx.allocator;
            const count = h.map.count();
            const keys = alloc.alloc(Value, count) catch {
                setLastError(handle, "allocation failure creating keys array", .{});
                return ONEZ_ERR_ALLOC;
            };
            var i: usize = 0;
            var it = h.map.iterator();
            while (it.next()) |entry| {
                const key_copy = alloc.dupe(u8, entry.key_ptr.*) catch {
                    container_backing.releaseValues(keys[0..i]);
                    alloc.free(keys);
                    setLastError(handle, "allocation failure creating keys array", .{});
                    return ONEZ_ERR_ALLOC;
                };
                keys[i] = value_mod.ownedSymbolValue(alloc, key_copy, handle.ctx.containerOwnerTag()) catch {
                    alloc.free(key_copy);
                    container_backing.releaseValues(keys[0..i]);
                    alloc.free(keys);
                    setLastError(handle, "allocation failure creating keys array", .{});
                    return ONEZ_ERR_ALLOC;
                };
                i += 1;
            }
            const keys_arr = value_mod.Array.fromOwnedSlice(alloc, keys, handle.ctx.containerOwnerTag()) catch {
                container_backing.releaseValues(keys);
                alloc.free(keys);
                setLastError(handle, "allocation failure creating array", .{});
                return ONEZ_ERR_ALLOC;
            };
            const slot = handle.ctx.quotationAllocator().create(Value) catch {
                container_backing.releaseValue(.{ .array = keys_arr });
                setLastError(handle, "allocation failure creating value handle", .{});
                return ONEZ_ERR_ALLOC;
            };
            slot.* = .{ .array = keys_arr };
            handle.popped_values.append(handle.allocator, slot) catch {
                container_backing.releaseValue(slot.*);
                setLastError(handle, "allocation failure tracking value handle", .{});
                return ONEZ_ERR_ALLOC;
            };
            out.* = slot;
            return ONEZ_OK;
        },
        else => {
            setLastError(handle, "type mismatch: expected hash, got {s}", .{@tagName(value.*)});
            return ONEZ_ERR_TYPE_MISMATCH;
        },
    }
}

export fn onez_struct_get(ptr: ?*anyopaque, val_ptr: ?*anyopaque, field: [*]const u8, field_len: usize, out: *?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const vp = val_ptr orelse {
        setLastError(handle, "null value handle passed to onez_struct_get", .{});
        return ONEZ_ERR_NULL_VALUE;
    };
    const value: *const Value = @ptrCast(@alignCast(vp));
    switch (value.*) {
        .struct_instance => |si| {
            const field_name = field[0..field_len];
            for (si.struct_type.fields, 0..) |f, i| {
                if (std.mem.eql(u8, f, field_name)) {
                    const slot = handle.ctx.quotationAllocator().create(Value) catch {
                        setLastError(handle, "allocation failure creating value handle", .{});
                        return ONEZ_ERR_ALLOC;
                    };
                    slot.* = si.fields[i];
                    out.* = slot;
                    return ONEZ_OK;
                }
            }
            setLastError(handle, "field not found: {s}", .{field_name});
            return ONEZ_ERR_KEY_NOT_FOUND;
        },
        else => {
            setLastError(handle, "type mismatch: expected struct, got {s}", .{@tagName(value.*)});
            return ONEZ_ERR_TYPE_MISMATCH;
        },
    }
}

export fn onez_push_symbol(ptr: ?*anyopaque, data: [*]const u8, len: usize) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    capi_core.pushSymbol(handle.ctx, data[0..len]) catch {
        setLastError(handle, "allocation failure pushing symbol", .{});
        return ONEZ_ERR_ALLOC;
    };
    return ONEZ_OK;
}

export fn onez_push_array(ptr: ?*anyopaque, handles: [*]const ?*anyopaque, count: usize) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const alloc = handle.ctx.allocator;
    const values = alloc.alloc(Value, count) catch {
        setLastError(handle, "allocation failure creating array", .{});
        return ONEZ_ERR_ALLOC;
    };
    for (0..count) |i| {
        const elem_ptr = handles[i] orelse {
            alloc.free(values);
            setLastError(handle, "null element handle at index {d}", .{i});
            return ONEZ_ERR_NULL_VALUE;
        };
        const elem: *const Value = @ptrCast(@alignCast(elem_ptr));
        values[i] = elem.*;
    }
    // The copied elements are borrowed from the caller's boxes; the fresh
    // array must own its own references.
    container_backing.retainValues(values);
    const arr = value_mod.Array.fromOwnedSlice(alloc, values, handle.ctx.containerOwnerTag()) catch {
        setLastError(handle, "allocation failure creating array", .{});
        container_backing.releaseValues(values);
        alloc.free(values);
        return ONEZ_ERR_ALLOC;
    };
    handle.ctx.stack.pushMoved(.{ .array = arr }) catch {
        setLastError(handle, "allocation failure pushing array", .{});
        container_backing.releaseValue(.{ .array = arr });
        return ONEZ_ERR_ALLOC;
    };
    return ONEZ_OK;
}

export fn onez_virtual_type_name(val_ptr: ?*anyopaque, out_ptr: *[*]const u8, out_len: *usize) c_int {
    const vp = val_ptr orelse return ONEZ_ERR_NULL_VALUE;
    const value: *const Value = @ptrCast(@alignCast(vp));
    switch (value.*) {
        .tagged => |t| {
            out_ptr.* = t.tag.name.ptr;
            out_len.* = t.tag.name.len;
            return ONEZ_OK;
        },
        else => return ONEZ_ERR_TYPE_MISMATCH,
    }
}

export fn onez_virtual_unwrap(ptr: ?*anyopaque, val_ptr: ?*anyopaque, out: *?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const vp = val_ptr orelse {
        setLastError(handle, "null value handle passed to onez_virtual_unwrap", .{});
        return ONEZ_ERR_NULL_VALUE;
    };
    const value: *const Value = @ptrCast(@alignCast(vp));
    switch (value.*) {
        .tagged => |t| {
            const slot = handle.ctx.quotationAllocator().create(Value) catch {
                setLastError(handle, "allocation failure creating value handle", .{});
                return ONEZ_ERR_ALLOC;
            };
            slot.* = t.inner.*;
            out.* = slot;
            return ONEZ_OK;
        },
        else => {
            setLastError(handle, "type mismatch: expected tagged, got {s}", .{@tagName(value.*)});
            return ONEZ_ERR_TYPE_MISMATCH;
        },
    }
}

export fn onez_pop_int(ptr: ?*anyopaque, out: *i64) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    var mismatched: Value = undefined;
    out.* = capi_core.popInt(handle.ctx, &mismatched) catch |err| switch (err) {
        error.TypeMismatch => {
            setLastError(handle, "type mismatch: expected fixnum, got {s}", .{@tagName(mismatched)});
            return ONEZ_ERR_TYPE_MISMATCH;
        },
        else => {
            setLastError(handle, "stack underflow: cannot pop int from empty stack", .{});
            return ONEZ_ERR_STACK_UNDERFLOW;
        },
    };
    return ONEZ_OK;
}

export fn onez_pop_double(ptr: ?*anyopaque, out: *f64) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    var mismatched: Value = undefined;
    out.* = capi_core.popDouble(handle.ctx, &mismatched) catch |err| switch (err) {
        error.TypeMismatch => {
            setLastError(handle, "type mismatch: expected float, got {s}", .{@tagName(mismatched)});
            return ONEZ_ERR_TYPE_MISMATCH;
        },
        else => {
            setLastError(handle, "stack underflow: cannot pop double from empty stack", .{});
            return ONEZ_ERR_STACK_UNDERFLOW;
        },
    };
    return ONEZ_OK;
}

export fn onez_pop_bool(ptr: ?*anyopaque, out: *bool) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    var mismatched: Value = undefined;
    out.* = capi_core.popBool(handle.ctx, &mismatched) catch |err| switch (err) {
        error.TypeMismatch => {
            setLastError(handle, "type mismatch: expected boolean, got {s}", .{@tagName(mismatched)});
            return ONEZ_ERR_TYPE_MISMATCH;
        },
        else => {
            setLastError(handle, "stack underflow: cannot pop bool from empty stack", .{});
            return ONEZ_ERR_STACK_UNDERFLOW;
        },
    };
    return ONEZ_OK;
}

export fn onez_pop_string(ptr: ?*anyopaque, out_ptr: *[*]const u8, out_len: *usize) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    var mismatched: Value = undefined;
    const s = capi_core.popString(handle.ctx, &mismatched) catch |err| switch (err) {
        error.TypeMismatch => {
            setLastError(handle, "type mismatch: expected string, got {s}", .{@tagName(mismatched)});
            return ONEZ_ERR_TYPE_MISMATCH;
        },
        else => {
            setLastError(handle, "stack underflow: cannot pop string from empty stack", .{});
            return ONEZ_ERR_STACK_UNDERFLOW;
        },
    };
    out_ptr.* = s.ptr;
    out_len.* = s.len;
    return ONEZ_OK;
}

export fn onez_stack_depth(ptr: ?*anyopaque) usize {
    const handle = castHandle(ptr) orelse return 0;
    return handle.ctx.stack.depth();
}

export fn onez_stack_type(ptr: ?*anyopaque, index: usize) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const val = handle.ctx.stack.peekN(index) catch return ONEZ_ERR_NULL_HANDLE;
    return valueTypeToInt(val);
}

export fn onez_last_error(ptr: ?*anyopaque) ?[*:0]const u8 {
    const handle = castHandle(ptr) orelse return null;
    if (handle.last_error) |err| return err.ptr else return null;
}

export fn onez_set_stdlib_path(ptr: ?*anyopaque, data: [*]const u8, len: usize) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const copy = handle.ctx.quotationAllocator().dupe(u8, data[0..len]) catch {
        setLastError(handle, "allocation failure copying stdlib path", .{});
        return ONEZ_ERR_ALLOC;
    };
    handle.ctx.stdlib_path = copy;
    return ONEZ_OK;
}

/// Null-terminated convenience form of `onez_set_stdlib_path`, mirroring
/// `onez_set_trace_words`. Used by the generated AOT `main` shim to honor the
/// `ONEZ_STDLIB` environment variable so a runtime `use`/`load` (e.g. an AOT
/// lint binary parsing a source file with its own imports) resolves stdlib
/// modules, just as the interpreter does.
export fn onez_set_stdlib_path_z(ptr: ?*anyopaque, path: [*:0]const u8) c_int {
    return onez_set_stdlib_path(ptr, path, std.mem.span(path).len);
}

export fn onez_set_source(ptr: ?*anyopaque, data: [*]const u8, len: usize) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const copy = handle.ctx.quotationAllocator().dupe(u8, data[0..len]) catch {
        setLastError(handle, "allocation failure copying source name", .{});
        return ONEZ_ERR_ALLOC;
    };
    handle.ctx.current_source = copy;
    return ONEZ_OK;
}

export fn onez_set_args(ptr: ?*anyopaque, argc: c_int, argv: [*]const [*:0]const u8) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const allocator = handle.allocator;

    if (argc > 0) {
        const count: usize = @intCast(argc);
        const args = allocator.alloc([]const u8, count) catch return ONEZ_ERR_ALLOC;
        for (0..count) |idx| {
            args[idx] = std.mem.span(argv[idx]);
        }
        handle.ctx.program_args = args;

        const argv0 = std.mem.span(argv[0]);
        handle.ctx.current_source = handle.ctx.quotationAllocator().dupe(u8, argv0) catch argv0;
    }

    return ONEZ_OK;
}

/// Register library names that are statically linked into the executable.
///
/// When `lib-open` encounters one of these names at runtime, it uses
/// `dlopen(NULL)`, relying on the main executable's symbol table, instead of
/// loading a shared library. This enables AOT executables built with
/// `--link-static=LIB` to resolve FFI symbols without a runtime .so/.dylib.
///
/// This is a single-shot, non-additive call: it replaces any previously
/// registered list rather than appending to it. Must be called before
/// running any 1z code.
///
/// Also usable from the C embedding API -- any host that statically links
/// a library can call this to get the same behavior.
export fn onez_set_static_libs(ptr: ?*anyopaque, names: [*]const [*:0]const u8, count: u32) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const allocator = handle.allocator;
    const n: usize = @intCast(count);

    const libs = allocator.alloc([]const u8, n) catch return ONEZ_ERR_ALLOC;
    for (0..n) |i| {
        const name = std.mem.span(names[i]);
        libs[i] = allocator.dupe(u8, name) catch {
            for (0..i) |j| allocator.free(libs[j]);
            allocator.free(libs);
            return ONEZ_ERR_ALLOC;
        };
    }

    for (handle.ctx.static_ffi_libs) |old| allocator.free(old);
    if (handle.ctx.static_ffi_libs.len > 0) allocator.free(handle.ctx.static_ffi_libs);

    handle.ctx.static_ffi_libs = libs;
    return ONEZ_OK;
}

// =========================================================================
// Interpreter fallback control
// =========================================================================

export fn onez_set_interpreter_fallback(ptr: ?*anyopaque, allowed: bool) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    handle.ctx.allow_interpreted_fallback = allowed;
    return ONEZ_OK;
}

/// Count calls from compiled code back into the interpreter, and print the report to stderr when
/// the runtime is torn down.
///
/// The C API reads no environment variable. The generated AOT `main` reads `ONEZ_BAIL_STATS` and
/// calls this. Call it before any code runs, since counting starts here.
export fn onez_set_bail_stats(ptr: ?*anyopaque, enabled: bool) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    if (!enabled) return ONEZ_OK;

    handle.ctx.enableBailStats() catch return ONEZ_ERR_ALLOC;
    return ONEZ_OK;
}

// =========================================================================
// Task stack cap
// =========================================================================

/// Set the native stack cap every task spawned from this runtime reserves, from a size string such
/// as `4M`.
///
/// A rejected value is reported as an `ONEZ_TASK_STACK_CAP` error, since that variable is the
/// source this setter exists to honor and the message then matches the interpreter's.
export fn onez_set_task_stack_cap_z(ptr: ?*anyopaque, value: [*:0]const u8) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const text = std.mem.span(value);

    handle.ctx.task_stack_cap = task_mod.parseTaskStackCap(text) orelse {
        setLastError(handle, "invalid value for ONEZ_TASK_STACK_CAP: '{s}' ({s})", .{ text, task_mod.task_stack_cap_expectation });
        return ONEZ_ERR_INVALID_VALUE;
    };
    return ONEZ_OK;
}

// =====================================================================
// Tracing
// =====================================================================

/// Enable word tracing, optionally filtered by a comma-separated pattern.
///
/// This carries the same shape shape as the CLI's `--trace-words=` flag. A NULL or empty pattern
/// traces every word, matching the bare flag.
export fn onez_set_trace_words(ptr: ?*anyopaque, pattern: ?[*:0]const u8) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    handle.ctx.trace.trace_words = true;
    if (pattern) |p| {
        const span = std.mem.span(p);
        if (span.len > 0) {
            const copy = handle.ctx.quotationAllocator().dupe(u8, span) catch {
                setLastError(handle, "allocation failure copying trace pattern", .{});
                return ONEZ_ERR_ALLOC;
            };

            handle.ctx.trace.trace_words_pattern = copy;
        }
    }

    return ONEZ_OK;
}

// =========================================================================
// Debugger
// =========================================================================

/// Activate the debugger. Allocates and attaches a Debugger to the context.
/// If the debugger was previously disabled, reättaches the existing instance,
/// preserving breakpoints and callbacks.
export fn onez_debug_enable(ptr: ?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const allocator = handle.allocator;

    if (handle.debugger == null) {
        const dbg = allocator.create(debugger_mod.Debugger) catch return ONEZ_ERR_ALLOC;
        dbg.* = debugger_mod.Debugger.init(allocator);
        handle.debugger = dbg;
    }

    const dbg = handle.debugger.?;

    // Wire up stored C callback if present.
    if (handle.debug_callback) |cb| {
        dbg.events.c_callback = cb;
        dbg.events.c_handle = ptr;
        dbg.events.c_userdata = handle.debug_userdata;
    }

    handle.ctx.debugger = dbg;
    return ONEZ_OK;
}

/// Deactivate the debugger. Detaches from the context but preserves the
/// debugger instance so breakpoints and callbacks survive re-enable.
export fn onez_debug_disable(ptr: ?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    if (handle.debugger == null) return ONEZ_ERR_DEBUGGER_NOT_ACTIVE;

    handle.ctx.debugger = null;
    return ONEZ_OK;
}

/// Register or replace the debug event callback. May be called before or
/// after onez_debug_enable. The callback fires from within the execution
/// loop when the debugger pauses; the host calls stepping APIs from within
/// the callback to control what happens next.
export fn onez_debug_set_callback(
    ptr: ?*anyopaque,
    callback: ?OnezDebugCallbackFn,
    userdata: ?*anyopaque,
) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;

    handle.debug_callback = callback;
    handle.debug_userdata = userdata;

    // If the debugger is already active, update the emitter immediately.
    if (handle.debugger) |dbg| {
        dbg.events.c_callback = callback;
        dbg.events.c_handle = ptr;
        dbg.events.c_userdata = userdata;
    }

    return ONEZ_OK;
}

/// Set stepper mode to step_into. Pauses before the next instruction.
export fn onez_debug_step_into(ptr: ?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const dbg = handle.ctx.debugger orelse return ONEZ_ERR_DEBUGGER_NOT_ACTIVE;
    dbg.stepper.mode = .step_into;
    return ONEZ_OK;
}

/// Set stepper mode to step_over. Pauses when returning to the current
/// call depth or shallower.
export fn onez_debug_step_over(ptr: ?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const dbg = handle.ctx.debugger orelse return ONEZ_ERR_DEBUGGER_NOT_ACTIVE;
    dbg.stepper.mode = .step_over;
    dbg.stepper.target_depth = handle.ctx.call_stack.items.len;
    return ONEZ_OK;
}

/// Set stepper mode to step_finish. Runs until the current word returns.
export fn onez_debug_step_finish(ptr: ?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const dbg = handle.ctx.debugger orelse return ONEZ_ERR_DEBUGGER_NOT_ACTIVE;
    dbg.stepper.mode = .step_finish;
    dbg.stepper.target_depth = handle.ctx.call_stack.items.len;
    return ONEZ_OK;
}

/// Set stepper mode to continue. Runs until the next breakpoint or end.
export fn onez_debug_continue(ptr: ?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const dbg = handle.ctx.debugger orelse return ONEZ_ERR_DEBUGGER_NOT_ACTIVE;
    dbg.stepper.mode = .continue_running;
    return ONEZ_OK;
}

// =========================================================================
// Breakpoints
// =========================================================================

/// Add a word-name breakpoint. Returns the breakpoint ID (>= 1), or 0
/// if the debugger is not active or allocation fails.
export fn onez_breakpoint_add_word(ptr: ?*anyopaque, name: ?[*:0]const u8) u32 {
    const handle = castHandle(ptr) orelse return 0;
    const dbg = handle.debugger orelse return 0;
    const n = name orelse return 0;
    return dbg.breakpoints.addWord(std.mem.sliceTo(n, 0));
}

/// Add a source-location breakpoint. Returns the breakpoint ID (>= 1),
/// or 0 if the debugger is not active or allocation fails.
export fn onez_breakpoint_add_source(
    ptr: ?*anyopaque,
    file: ?[*]const u8,
    file_len: usize,
    line: usize,
) u32 {
    const handle = castHandle(ptr) orelse return 0;
    const dbg = handle.debugger orelse return 0;
    const f = file orelse return 0;
    return dbg.breakpoints.addSourceLocation(f[0..file_len], line);
}

/// Add a conditional breakpoint. Breaks on the named word when the 1z
/// condition expression evaluates to true on a cloned stack. Returns the
/// breakpoint ID (>= 1), or 0 on failure.
export fn onez_breakpoint_add_conditional(
    ptr: ?*anyopaque,
    word: ?[*:0]const u8,
    condition: ?[*:0]const u8,
) u32 {
    const handle = castHandle(ptr) orelse return 0;
    const dbg = handle.debugger orelse return 0;
    const w = word orelse return 0;
    const c = condition orelse return 0;
    return dbg.breakpoints.addConditional(
        std.mem.sliceTo(w, 0),
        std.mem.sliceTo(c, 0),
    );
}

/// Enable a breakpoint by ID.
export fn onez_breakpoint_enable(ptr: ?*anyopaque, id: u32) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const dbg = handle.debugger orelse return ONEZ_ERR_DEBUGGER_NOT_ACTIVE;
    if (dbg.breakpoints.enable(id)) return ONEZ_OK;
    return ONEZ_ERR_BREAKPOINT_NOT_FOUND;
}

/// Disable a breakpoint by ID.
export fn onez_breakpoint_disable(ptr: ?*anyopaque, id: u32) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const dbg = handle.debugger orelse return ONEZ_ERR_DEBUGGER_NOT_ACTIVE;
    if (dbg.breakpoints.disable(id)) return ONEZ_OK;
    return ONEZ_ERR_BREAKPOINT_NOT_FOUND;
}

/// Delete a breakpoint by ID.
export fn onez_breakpoint_delete(ptr: ?*anyopaque, id: u32) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const dbg = handle.debugger orelse return ONEZ_ERR_DEBUGGER_NOT_ACTIVE;
    if (dbg.breakpoints.delete(id)) return ONEZ_OK;
    return ONEZ_ERR_BREAKPOINT_NOT_FOUND;
}

// =========================================================================
// Debug state inspection
// =========================================================================

const ONEZ_LOCAL_COMPOUND: c_int = 0;
const ONEZ_LOCAL_NATIVE: c_int = 1;
const ONEZ_LOCAL_LITERAL: c_int = 2;

/// Return the name of the word currently being executed.
export fn onez_debug_current_word(ptr: ?*anyopaque) ?[*:0]const u8 {
    const handle = castHandle(ptr) orelse return null;
    if (handle.debugger == null) return null;
    const stack = handle.ctx.call_stack.items;
    if (stack.len == 0) return null;
    const frame = stack[stack.len - 1];
    const duped = handle.ctx.quotationAllocator().dupeZ(u8, frame.word_name) catch return null;
    return duped.ptr;
}

/// Return the source location of the current instruction.
export fn onez_debug_current_source(ptr: ?*anyopaque, out_file: *?[*:0]const u8, out_line: *c_uint, out_col: *c_uint) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    if (handle.debugger == null) return ONEZ_ERR_DEBUGGER_NOT_ACTIVE;
    const stack = handle.ctx.call_stack.items;
    if (stack.len == 0) return ONEZ_ERR_INDEX_OUT_OF_RANGE;
    const frame = stack[stack.len - 1];
    const duped = handle.ctx.quotationAllocator().dupeZ(u8, frame.source) catch return ONEZ_ERR_ALLOC;
    out_file.* = duped.ptr;
    out_line.* = @intCast(frame.line);
    out_col.* = @intCast(frame.column);
    return ONEZ_OK;
}

/// Return the number of frames on the call stack.
export fn onez_debug_frame_count(ptr: ?*anyopaque) usize {
    const handle = castHandle(ptr) orelse return 0;
    if (handle.debugger == null) return 0;
    return handle.ctx.call_stack.items.len;
}

/// Helper to access a call stack frame by debugger index (0 = innermost).
fn getCallFrame(handle: *OnezHandle, index: usize) ?context_mod.CallFrame {
    const stack = handle.ctx.call_stack.items;
    if (index >= stack.len) return null;
    return stack[stack.len - 1 - index];
}

/// Return the word name at call stack frame `index` (0 = innermost).
export fn onez_debug_frame_word(ptr: ?*anyopaque, index: usize) ?[*:0]const u8 {
    const handle = castHandle(ptr) orelse return null;
    if (handle.debugger == null) return null;
    const frame = getCallFrame(handle, index) orelse return null;
    const duped = handle.ctx.quotationAllocator().dupeZ(u8, frame.word_name) catch return null;
    return duped.ptr;
}

/// Return the source file at call stack frame `index` (0 = innermost).
export fn onez_debug_frame_file(ptr: ?*anyopaque, index: usize) ?[*:0]const u8 {
    const handle = castHandle(ptr) orelse return null;
    if (handle.debugger == null) return null;
    const frame = getCallFrame(handle, index) orelse return null;
    const duped = handle.ctx.quotationAllocator().dupeZ(u8, frame.source) catch return null;
    return duped.ptr;
}

/// Return the source line number at call stack frame `index` (0 = innermost).
export fn onez_debug_frame_line(ptr: ?*anyopaque, index: usize) c_int {
    const handle = castHandle(ptr) orelse return -1;
    if (handle.debugger == null) return -1;
    const frame = getCallFrame(handle, index) orelse return -1;
    return @intCast(frame.line);
}

/// Return the source column at call stack frame `index` (0 = innermost).
export fn onez_debug_frame_column(ptr: ?*anyopaque, index: usize) c_int {
    const handle = castHandle(ptr) orelse return -1;
    if (handle.debugger == null) return -1;
    const frame = getCallFrame(handle, index) orelse return -1;
    return @intCast(frame.column);
}

/// Helper to get the nth entry from the innermost local frame.
fn getLocalEntry(handle: *OnezHandle, index: usize) ?struct { name: []const u8, kind: c_int } {
    const frames = handle.ctx.local_frames.items;
    if (frames.len == 0) return null;
    const frame = frames[frames.len - 1];
    var iter = frame.iterator();
    var i: usize = 0;
    while (iter.next()) |entry| {
        if (i == index) {
            const kind: c_int = switch (entry.value_ptr.*.action) {
                .native, .host_callback => ONEZ_LOCAL_NATIVE,
                .compound => ONEZ_LOCAL_COMPOUND,
                .literal => ONEZ_LOCAL_LITERAL,
            };
            return .{ .name = entry.key_ptr.*, .kind = kind };
        }
        i += 1;
    }
    return null;
}

/// Return the number of local bindings in the innermost local frame.
export fn onez_debug_local_count(ptr: ?*anyopaque) usize {
    const handle = castHandle(ptr) orelse return 0;
    if (handle.debugger == null) return 0;
    const frames = handle.ctx.local_frames.items;
    if (frames.len == 0) return 0;
    return frames[frames.len - 1].count();
}

/// Return the name of the local binding at `index` in the innermost frame.
export fn onez_debug_local_name(ptr: ?*anyopaque, index: usize) ?[*:0]const u8 {
    const handle = castHandle(ptr) orelse return null;
    if (handle.debugger == null) return null;
    const entry = getLocalEntry(handle, index) orelse return null;
    const duped = handle.ctx.quotationAllocator().dupeZ(u8, entry.name) catch return null;
    return duped.ptr;
}

/// Return the kind of the local binding at `index` in the innermost frame.
export fn onez_debug_local_kind(ptr: ?*anyopaque, index: usize) c_int {
    const handle = castHandle(ptr) orelse return -1;
    if (handle.debugger == null) return -1;
    const entry = getLocalEntry(handle, index) orelse return -1;
    return entry.kind;
}

/// Non-destructive read of the value at stack position `index` (0 = top).
export fn onez_stack_peek(ptr: ?*anyopaque, index: usize, out: *?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const slot = capi_core.peekBoxed(handle.ctx, index) catch |err| switch (err) {
        error.StackUnderflow => return ONEZ_ERR_INDEX_OUT_OF_RANGE,
        else => return ONEZ_ERR_ALLOC,
    };
    out.* = slot;
    return ONEZ_OK;
}

// =========================================================================
// Module loading
// =========================================================================

/// Read the module cache under its header mutex.
///
/// The probe belongs inside the load's hold. A caller that waited on the lock lost the
/// probe-to-lock window to whoever held it, and reading beforehand would re-execute a module
/// the winner has already finished.
fn probeModuleCache(ctx: *Context, resolved: []const u8) ?Value {
    ctx.module_cache_value.header.lock();
    defer ctx.module_cache_value.header.unlock();
    return ctx.module_cache_value.map.get(resolved);
}

export fn onez_load_file(ptr: ?*anyopaque, path: [*]const u8, path_len: usize) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;
    const filepath = path[0..path_len];

    ctx.clearExecutionDetails();
    clearLastError(handle);

    const guard = misc.beginLoad(ctx) catch |err| {
        captureError(handle, err);
        return ONEZ_ERR_LOAD_FAILED;
    };
    defer guard.end();

    const alloc = ctx.quotationAllocator();

    const resolved = misc.resolveLoadPath(ctx, filepath, alloc) orelse {
        setLastError(handle, "file not found: {s}", .{filepath});
        return ONEZ_ERR_LOAD_FAILED;
    };

    if (probeModuleCache(ctx, resolved)) |cached| {
        if (cached == .module) {
            ctx.stack.push(cached) catch |err| {
                captureError(handle, err);
                return ONEZ_ERR_LOAD_FAILED;
            };
            return ONEZ_OK;
        }
    }

    const resolved_module = misc.classifyResolved(resolved) orelse {
        setLastError(handle, "file not found: {s}", .{filepath});
        return ONEZ_ERR_LOAD_FAILED;
    };

    misc.nativeLoadImpl(ctx, ctx.module_cache_value, filepath, alloc, resolved_module) catch |err| {
        captureError(handle, err);
        return ONEZ_ERR_LOAD_FAILED;
    };

    return ONEZ_OK;
}

export fn onez_use_module(ptr: ?*anyopaque, name: [*]const u8, name_len: usize) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;
    const mod_name = name[0..name_len];

    ctx.clearExecutionDetails();
    clearLastError(handle);

    const guard = misc.beginLoad(ctx) catch |err| {
        captureError(handle, err);
        return ONEZ_ERR_LOAD_FAILED;
    };
    defer guard.end();

    const alloc = ctx.quotationAllocator();

    const resolved = misc.resolveLoadPath(ctx, mod_name, alloc) orelse {
        setLastError(handle, "module not found: {s}", .{mod_name});
        return ONEZ_ERR_LOAD_FAILED;
    };

    const module = if (probeModuleCache(ctx, resolved)) |cached| blk: {
        switch (cached) {
            .module => |m| break :blk m,
            else => {
                setLastError(handle, "cached value for '{s}' is not a module", .{mod_name});
                return ONEZ_ERR_LOAD_FAILED;
            },
        }
    } else blk: {
        // Load the module
        const resolved_module = misc.classifyResolved(resolved) orelse {
            setLastError(handle, "module not found: {s}", .{mod_name});
            return ONEZ_ERR_LOAD_FAILED;
        };
        misc.nativeLoadImpl(ctx, ctx.module_cache_value, mod_name, alloc, resolved_module) catch |err| {
            captureError(handle, err);
            return ONEZ_ERR_LOAD_FAILED;
        };
        // Pop the module from stack
        const val = ctx.stack.pop() catch {
            setLastError(handle, "internal error: module not on stack after load", .{});
            return ONEZ_ERR_LOAD_FAILED;
        };
        switch (val) {
            .module => |m| break :blk m,
            else => {
                setLastError(handle, "internal error: loaded value is not a module", .{});
                return ONEZ_ERR_LOAD_FAILED;
            },
        }
    };

    // Import all public words from the module
    var iter = module.words.iterator();
    while (iter.next()) |entry| {
        misc.importWord(ctx, entry.key_ptr.*, entry.value_ptr.*, module) catch |err| {
            captureError(handle, err);
            return ONEZ_ERR_LOAD_FAILED;
        };
    }

    return ONEZ_OK;
}

// =========================================================================
// AOT Runtime API
// =========================================================================

const ir_codegen = @import("ir_codegen.zig");
const JitContext = ir_codegen.JitContext;

export fn onez_runtime_register_compiled(ptr: ?*anyopaque, table: [*]const ?*const anyopaque, names: [*]const ?[*:0]const u8, modules: [*]const ?[*:0]const u8, size: u32) i32 {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;

    ctx.jit_dispatch.ensureCapacity(size) catch return ONEZ_ERR_ALLOC;
    for (0..size) |i| {
        const module_segment: ?[]const u8 = if (modules[i]) |m| std.mem.span(m) else null;
        if (names[i]) |name_ptr| {
            const entry = ctx.jit_dispatch.getMut(@intCast(i)) orelse continue;
            entry.word_name = std.mem.span(name_ptr);
            if (entry.qualified_name) |old| ctx.jit_dispatch.allocator.free(old);
            entry.qualified_name = null;
            entry.module = module_segment;
            if (module_segment) |segment| {
                // Composing here keeps traces and profiles off a per-call composition.
                entry.qualified_name = std.fmt.allocPrint(
                    ctx.jit_dispatch.allocator,
                    "{s}/{s}",
                    .{ segment, entry.word_name },
                ) catch null;
            }
        }
        if (names[i]) |name_ptr| {
            registerEntryStackEffect(ctx, @intCast(i), std.mem.span(name_ptr), module_segment, table[i] != null);
        }
        if (table[i]) |code_ptr| {
            ctx.jit_dispatch.setCodePtr(@intCast(i), code_ptr);
        } else if (names[i]) |name_ptr| {
            registerNativeLeaf(ctx, @intCast(i), std.mem.span(name_ptr), module_segment);
        }
    }
    return ONEZ_OK;
}

/// Record `word_id`'s own boxed effect on its entry, resolved once at startup, so an error frame
/// keyed by word_id carries the word's effect without a by-name lookup at raise time.
///
/// A module-carrying word resolves through its cached module's own scope. A module-less word is
/// either a dictionary native, probed only when the entry is uncompiled so a compiled compound
/// named like a native never inherits the native's effect, or a compiled word living in a cached
/// module's word map -- the synthesized entry module is the standard case -- matched by its own
/// word_id rather than its name.
fn registerEntryStackEffect(ctx: *Context, word_id: u32, name: []const u8, module_segment: ?[]const u8, compiled: bool) void {
    const effect: ?*const StackEffect = blk: {
        if (module_segment) |segment| {
            const module = ctx.cachedModuleBySegment(segment) orelse break :blk null;
            const mod_word = module.words.get(name) orelse module.deps.get(name) orelse break :blk null;
            break :blk mod_word.stack_effect;
        }
        if (!compiled) {
            if (ctx.dictionary.getSlot(name)) |slot| {
                const def = dictionary_mod.loadSlot(slot);
                if (def.action == .native) break :blk def.stack_effect;
            }
        }
        break :blk moduleCacheEffectById(ctx, word_id, name);
    };
    if (effect) |e| {
        if (ctx.jit_dispatch.getMut(word_id)) |entry| entry.stack_effect = e;
    }
}

/// The effect of the cached-module word whose own word_id is `word_id`, or null.
///
/// The id match is the identity check: a same-named word in an unrelated module carries a
/// different id or none, so nothing here answers by name alone.
fn moduleCacheEffectById(ctx: *Context, word_id: u32, name: []const u8) ?*const StackEffect {
    ctx.module_cache_value.header.lock();
    defer ctx.module_cache_value.header.unlock();
    var iter = ctx.module_cache_value.map.iterator();
    while (iter.next()) |entry| {
        if (entry.value_ptr.* != .module) continue;
        const module = entry.value_ptr.*.module;
        const mw = module.words.get(name) orelse continue;
        const wid = mw.word_id orelse continue;
        if (wid == word_id) return mw.stack_effect;
    }
    return null;
}

/// Resolve `name`'s dictionary slot once, at startup, caching leaf-dispatch
/// data on `word_id`'s `JitEntry` so `jitNativeWordCall` can dispatch the
/// common case -- a generic-marked global-dictionary primitive (see
/// `aot_wrappers.registryWrapperSymbol`'s codegen-time fork) -- without a
/// per-call `ctx.lookupWord`. A no-op when `name` doesn't resolve in
/// `ctx.dictionary` to a `.native` action: that covers both an uncompiled
/// compound word_id (handled by the pre-existing `jitInterpretedCall`
/// fallback) and a dot-qualified module-private native such as
/// `native.virtual-struct-wrap`, which lives only in a module's own word
/// map and which `jitNativeWordCall` still resolves via its
/// `ctx.lookupWord`/`lookupAnyModuleWord` slow path.
///
/// A word registered with a module segment never probes the global
/// dictionary: its bare name could hit an unrelated same-named global
/// native.
fn registerNativeLeaf(ctx: *Context, word_id: u32, name: []const u8, module_segment: ?[]const u8) void {
    if (module_segment) |segment| {
        registerModuleNativeLeaf(ctx, word_id, name, segment);
        return;
    }
    const slot = ctx.dictionary.getSlot(name) orelse return;
    const def = dictionary_mod.loadSlot(slot);
    if (def.action != .native) return;
    const leaf = ctx.allocator.create(jit_dispatch_mod.NativeLeafData) catch return;
    leaf.* = .{
        .fn_ptr = def.action.native,
        .dispatch_id = def.dispatch_id,
        .stack_effect = def.stack_effect,
        .source_file = def.source_file,
    };
    attachNativeLeaf(ctx, word_id, leaf);
}

/// Bind a module-carrying word's native leaf from the cached module's own scope.
///
/// A no-op when the segment names no cached module -- a build embedding no image registers
/// before anything populates the cache -- or when the module's word is not a native; the
/// call-time slow path resolves those.
fn registerModuleNativeLeaf(ctx: *Context, word_id: u32, name: []const u8, segment: []const u8) void {
    const module = ctx.cachedModuleBySegment(segment) orelse return;
    const mod_word = module.words.get(name) orelse module.deps.get(name) orelse return;
    if (mod_word.action != .native) return;

    const leaf = ctx.allocator.create(jit_dispatch_mod.NativeLeafData) catch return;
    leaf.* = .{
        .fn_ptr = mod_word.action.native,
        .dispatch_id = mod_word.dispatch_id,
        .stack_effect = mod_word.stack_effect,
        .source_file = mod_word.source_file,
    };
    attachNativeLeaf(ctx, word_id, leaf);
}

/// Store `leaf` on `word_id`'s entry. A replaced leaf, or `leaf` itself when the entry does not
/// exist, is freed here.
fn attachNativeLeaf(ctx: *Context, word_id: u32, leaf: *jit_dispatch_mod.NativeLeafData) void {
    if (ctx.jit_dispatch.getMut(word_id)) |entry| {
        if (entry.native) |old| ctx.allocator.destroy(old);
        entry.native = leaf;
    } else {
        ctx.allocator.destroy(leaf);
    }
}

test "registerNativeLeaf: populates JitEntry.native from the dictionary for a generic native" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const handle = castHandle(handle_ptr).?;
    const ctx = handle.ctx;

    var names: [1]?[*:0]const u8 = .{"+"};
    var modules: [1]?[*:0]const u8 = .{null};
    var table: [1]?*const anyopaque = .{null};
    try std.testing.expectEqual(ONEZ_OK, onez_runtime_register_compiled(handle_ptr, &table, &names, &modules, 1));

    const entry = ctx.jit_dispatch.get(0).?;
    const leaf = entry.native orelse return error.TestExpectedLeafData;

    const def = ctx.dictionary.get("+").?;
    try std.testing.expectEqual(def.action.native, leaf.fn_ptr);
    try std.testing.expectEqual(def.dispatch_id, leaf.dispatch_id);
    try std.testing.expect(leaf.stack_effect != null);
    try std.testing.expectEqual(def.source_file, leaf.source_file);
}

test "registerNativeLeaf: no-op for a compound (non-native) word" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const handle = castHandle(handle_ptr).?;
    const ctx = handle.ctx;

    try ctx.dictionary.put("a-compound-word-for-testing", .{
        .name = "a-compound-word-for-testing",
        .action = .{ .compound = &.{} },
    });

    var names: [1]?[*:0]const u8 = .{"a-compound-word-for-testing"};
    var modules: [1]?[*:0]const u8 = .{null};
    var table: [1]?*const anyopaque = .{null};
    try std.testing.expectEqual(ONEZ_OK, onez_runtime_register_compiled(handle_ptr, &table, &names, &modules, 1));

    const entry = ctx.jit_dispatch.get(0).?;
    try std.testing.expectEqual(null, entry.native);
}

test "register_compiled: a module segment sets entry.module and composes the qualified name" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const handle = castHandle(handle_ptr).?;
    const ctx = handle.ctx;

    var names: [2]?[*:0]const u8 = .{ "encode", "top-word" };
    var modules: [2]?[*:0]const u8 = .{ "data/url", null };
    var table: [2]?*const anyopaque = .{ null, null };
    try std.testing.expectEqual(ONEZ_OK, onez_runtime_register_compiled(handle_ptr, &table, &names, &modules, 2));

    const module_entry = ctx.jit_dispatch.get(0).?;
    try std.testing.expectEqualStrings("encode", module_entry.word_name);
    try std.testing.expectEqualStrings("data/url", module_entry.module.?);
    try std.testing.expectEqualStrings("data/url/encode", module_entry.qualified_name.?);
    try std.testing.expectEqualStrings("data/url/encode", module_entry.displayName());

    const bare_entry = ctx.jit_dispatch.get(1).?;
    try std.testing.expectEqual(@as(?[]const u8, null), bare_entry.module);
    try std.testing.expectEqual(@as(?[]const u8, null), bare_entry.qualified_name);
    try std.testing.expectEqualStrings("top-word", bare_entry.displayName());

    // Re-registering a slot without a module frees and clears the stale identity.
    modules[0] = null;
    try std.testing.expectEqual(ONEZ_OK, onez_runtime_register_compiled(handle_ptr, &table, &names, &modules, 2));
    const cleared = ctx.jit_dispatch.get(0).?;
    try std.testing.expectEqual(@as(?[]const u8, null), cleared.module);
    try std.testing.expectEqual(@as(?[]const u8, null), cleared.qualified_name);
}

test "registerNativeLeaf: a module word does not bind a same-named global native" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const handle = castHandle(handle_ptr).?;
    const ctx = handle.ctx;

    // `+` is a global dictionary native; the module segment must keep the
    // probe out of the dictionary, and the segment names no cached module,
    // so no leaf binds at all.
    var names: [1]?[*:0]const u8 = .{"+"};
    var modules: [1]?[*:0]const u8 = .{"some-module"};
    var table: [1]?*const anyopaque = .{null};
    try std.testing.expectEqual(ONEZ_OK, onez_runtime_register_compiled(handle_ptr, &table, &names, &modules, 1));

    const entry = ctx.jit_dispatch.get(0).?;
    try std.testing.expectEqual(null, entry.native);
}

test "registerNativeLeaf: binds a cached module's own native through the segment" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const handle = castHandle(handle_ptr).?;
    const ctx = handle.ctx;

    const noop: dictionary_mod.NativeFn = struct {
        fn f(_: *Context) anyerror!void {}
    }.f;

    const probe_effect: StackEffect = .{ .inputs = &.{}, .outputs = &.{} };

    const arena_alloc = ctx.arena.allocator();
    const module = try arena_alloc.create(value_mod.Module);
    module.* = .{ .name = "mod-native", .words = .{} };
    try module.words.put(arena_alloc, "probe", .{
        .source_module = module,
        .action = .{ .native = noop },
        .stack_effect = &probe_effect,
        .dispatch_id = 7,
    });

    const cache_alloc = ctx.module_cache_value.header.allocator;
    try ctx.module_cache_value.map.put(
        cache_alloc,
        try cache_alloc.dupe(u8, "mod-native"),
        .{ .module = module },
    );

    var names: [1]?[*:0]const u8 = .{"probe"};
    var modules: [1]?[*:0]const u8 = .{"mod-native"};
    var table: [1]?*const anyopaque = .{null};
    try std.testing.expectEqual(ONEZ_OK, onez_runtime_register_compiled(handle_ptr, &table, &names, &modules, 1));

    const entry = ctx.jit_dispatch.get(0).?;
    const leaf = entry.native orelse return error.TestExpectedLeafData;
    try std.testing.expectEqual(noop, leaf.fn_ptr);
    try std.testing.expectEqual(@as(u64, 7), leaf.dispatch_id);
    // The leaf borrows the module word's own boxed effect rather than copying it, so a caller
    // reading the leaf and a caller reading the module word see one address.
    try std.testing.expectEqual(&probe_effect, leaf.stack_effect.?);
}

export fn onez_runtime_register_quotations(ptr: ?*anyopaque, table: [*]const ?*const anyopaque, size: u32) i32 {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    handle.ctx.aot_quotation_fns = context_mod.AotQuotationFnTable{ .table = table, .size = size };
    return ONEZ_OK;
}

/// Record how many inputs each compiled quotation function takes, so a bail out of one called
/// from native code can put its operands back. `counts` runs parallel to `table`; a slot with no
/// function is skipped. Called once, after onez_runtime_register_quotations.
export fn onez_runtime_register_quotation_input_counts(ptr: ?*anyopaque, table: [*]const ?*const anyopaque, counts: [*]const u8, size: u32) i32 {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;

    const states = ctx.allocator.create(context_mod.AotQuotationFnStates) catch return ONEZ_ERR_ALLOC;
    states.* = .{};

    for (0..size) |i| {
        const fn_ptr = table[i] orelse continue;
        if (counts[i] == ir_codegen.aot_quotation_no_input_count) continue;
        states.put(ctx.allocator, @intFromPtr(fn_ptr), .{ .input_count = counts[i] }) catch {
            states.deinit(ctx.allocator);
            ctx.allocator.destroy(states);
            return ONEZ_ERR_ALLOC;
        };
    }

    ctx.aot_quotation_fn_states = states;
    return ONEZ_OK;
}

/// Give the root one cache slot per compiled container-literal push site. Must run before any
/// compiled code, and only once: a second registration would orphan the quotation bodies of
/// literals already handed out.
export fn onez_runtime_register_array_literals(ptr: ?*anyopaque, site_count: u32) i32 {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    const ctx = handle.ctx;
    if (ctx.aot_array_literal_cache != null) return ONEZ_ERR_LOAD_FAILED;

    ctx.aot_array_literal_cache = AotArrayLiteralCache.create(ctx.allocator, site_count) catch |err| {
        captureError(handle, err);
        return ONEZ_ERR_ALLOC;
    };
    return ONEZ_OK;
}

/// Install the program's lexical site table, so its compiled frames and decoded literals are
/// placed in the nesting their build recorded. Must run before any compiled code.
export fn onez_runtime_register_lexical_sites(ptr: ?*anyopaque, rows: [*]const u64, count: u32) i32 {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    aot_lexical_sites.registerSites(&handle.ctx.body_stores.lexical_parents, rows[0..count]) catch |err| {
        captureError(handle, err);
        return ONEZ_ERR_LOAD_FAILED;
    };
    return ONEZ_OK;
}

/// Replay the AOT image's freeze-time method dispatch entries into the
/// runtime dispatch table. Must run after `onez_load_runtime_image` (which
/// stashes the entry table and populates the typevalue slots and module
/// surface) and after `onez_runtime_register_quotations` (which registers
/// the compiled bodies each entry references by id).
export fn onez_replay_method_dispatch(ptr: ?*anyopaque) c_int {
    const handle = castHandle(ptr) orelse return ONEZ_ERR_NULL_HANDLE;
    aot_image_loader.replayMethodDispatch(handle.ctx) catch |err| {
        captureError(handle, err);
        return ONEZ_ERR_LOAD_FAILED;
    };
    return ONEZ_OK;
}

/// Count a bail of the program's entry chain and return the run's failure status.
fn recordEntryBail(ctx: *Context, entry: jit_dispatch_mod.JitEntry) i32 {
    if (ctx.bail_stats) |b| b.recordBail(ir_codegen.entryIdentity(entry));
    return 1;
}

export fn onez_runtime_run(ptr: ?*anyopaque, entry_word_id: u32) i32 {
    const handle = castHandle(ptr) orelse return 1;
    const ctx = handle.ctx;

    // A failed earlier run whose host never printed it leaves its pending state behind.
    ctx.clearExecutionDetails();

    // The binary's outermost compiled-entry boundary. A spliced quotation body the may-define
    // analysis flagged opens a transient lexical frame, and an error return leaves before its
    // pop, so the depth is restored here. The generated `main` fires the `on:exit` hooks after
    // this returns, and a stray frame would put that interpreted code in a scope the failed run
    // bound names into.
    const frame_mark = ctx.local_frames.items.len;
    defer ctx.truncateLocalFrames(frame_mark);

    // The entry program's own pragma frame, as the interpreter pushes one for the file it runs. A
    // `pragma{ }` the program evaluates at runtime, through `eval-string`, writes this frame.
    ctx.pushPragmaFrame() catch return 1;
    defer ctx.popPragmaFrame();

    // Nothing else arms the native stack guard for a binary's main thread, so without this a deep
    // recursion runs into the OS guard page rather than raising `stack-overflow`.
    //
    // The bounds are the calling thread's. They are restored for a host that later runs the same
    // context on another thread.
    const saved_stack_high = ctx.stack_high;
    const saved_stack_limit = ctx.stack_limit;
    const saved_stack_floor = ctx.stack_floor;
    const saved_stack_low = ctx.stack_low;
    defer {
        ctx.stack_high = saved_stack_high;
        ctx.stack_limit = saved_stack_limit;
        ctx.stack_floor = saved_stack_floor;
        ctx.stack_low = saved_stack_low;
    }
    if (comptime !is_freestanding) {
        if (ctx.stack_limit == 0) ctx.setStackBoundsFromCurrentThread();
    }

    const entry = ctx.jit_dispatch.get(entry_word_id) orelse return 1;
    var code_ptr = entry.code_ptr orelse return 1;

    var jit_ctx = JitContext{
        .items_ptr = ctx.stack.items.items.ptr,
        .sp_ptr = &ctx.stack.items.items.len,
        .capacity = ctx.stack.items.capacity,
        .ctx = ctx,
        .stack_limit = ctx.stack_limit,
    };
    var func: *const fn (*JitContext) callconv(.c) i32 = @ptrCast(@alignCast(code_ptr));
    var status = func(&jit_ctx);

    // Trampoline loop for tail calls (status 3).
    while (status == 3) {
        const target_id = jit_ctx.trampoline_target;
        const target_entry = ctx.jit_dispatch.get(target_id) orelse return recordEntryBail(ctx, entry);
        code_ptr = target_entry.code_ptr orelse return recordEntryBail(ctx, entry);
        jit_ctx.items_ptr = ctx.stack.items.items.ptr;
        jit_ctx.capacity = ctx.stack.items.capacity;
        func = @ptrCast(@alignCast(code_ptr));
        status = func(&jit_ctx);
    }

    // The entry word is charged with a bail the way `executeCompiled` charges the word it enters,
    // because a callee's bail comes back as the status of the whole chain.
    if (status != 0 and status != 2) _ = recordEntryBail(ctx, entry);

    // A propagated error (status 2) arrives here with its details uncaptured. Fold the pending
    // frames into error_details so onez_print_error renders the message and chain instead of the
    // bare fallback line.
    //
    // The entry frame is a last resort: with zero frames anywhere, the fold appends nothing and
    // the pending message never renders as a row. When any real frame exists the push is skipped,
    // since the interpreter renders no frame for top-level code.
    //
    // jit_pending_error stays set: it remains the fallback channel if the fold appended nothing.
    if (comptime !is_freestanding) {
        if (status == 2) {
            const err = ctx.jit_pending_error orelse error.UserThrown;
            const frameless = ctx.call_stack.items.len == 0 and ctx.jit_pending_trace_frames.items.len == 0;
            if (frameless) {
                const word = ctx.lookupWord(entry.word_name);
                const source = if (word) |w| (w.source_file orelse ctx.current_source) else ctx.current_source;
                const line = if (word) |w| w.source_line else 0;
                const effect = if (word) |w| w.stack_effect else null;
                ctx.pushCallFrame(entry.displayName(), source, line, 0, effect);
            }
            ctx.finalizeErrorDetails(err);
            if (frameless) ctx.popCallFrame();
        }
    }

    return if (status == 0) 0 else 1;
}

/// Fire the registered `on:exit` hooks with the exit code, matching the
/// interpreter's fire-at-exit behavior. The AOT-generated main calls this
/// after the entry word finishes and before `onez_deinit`; embedders may
/// call it when the host process is about to terminate.
export fn onez_fire_exit_hooks(ptr: ?*anyopaque, code: i32) void {
    const handle = castHandle(ptr) orelse return;
    hooks.fireHooks(handle.ctx, "on:exit", &.{.{ .fixnum = code }});
}

export fn onez_print_error(ptr: ?*anyopaque) void {
    const handle = castHandle(ptr) orelse return;
    const ctx = handle.ctx;

    // No stderr on freestanding; the bare-metal program has its own routing.
    if (is_freestanding) return;

    const stderr_file: std.fs.File = .stderr();
    var stderr_buf: [4096]u8 = undefined;
    var stderr = stderr_file.writerStreaming(&stderr_buf);

    ctx.finalizeErrorDetails(ctx.jit_pending_error orelse error.UserThrown);

    const details = ctx.error_details.items;
    if (details.len > 0) {
        const detail = details[0];
        stderr.interface.print("{s}:{d}: error '{s}'", .{ detail.source, detail.line, detail.error_type }) catch {};

        if (detail.word_name == null or !std.mem.eql(u8, detail.message, detail.word_name.?)) {
            stderr.interface.print(" {s}", .{detail.message}) catch {};
        }

        if (detail.word_name) |word_name| {
            stderr.interface.print(" at word '{s}'", .{word_name}) catch {};
        }
        stderr.interface.writeAll("\n") catch {};

        if (detail.stack_effect_str) |se| {
            stderr.interface.print("  stack effect: {s}\n", .{se}) catch {};
        }
        if (detail.hint) |hint| {
            stderr.interface.print("  hint: {s}\n", .{hint}) catch {};
        }

        if (details.len > 1) {
            for (details[1..]) |frame| {
                if (frame.elided_frames > 0) {
                    stderr.interface.print("  ... {d} frames elided\n", .{frame.elided_frames}) catch {};
                    continue;
                }
                stderr.interface.print("  called from {s}:{d}: {s}\n", .{
                    frame.source,
                    frame.line,
                    frame.word_name orelse frame.message,
                }) catch {};
            }
        }
    } else if (ctx.jit_pending_error) |err| {
        var kebab_buf: [128]u8 = undefined;
        const kebab_name = pascalToKebabRuntime(@errorName(err), &kebab_buf);
        stderr.interface.print("error.{s}\n", .{kebab_name}) catch {};
    } else {
        stderr.interface.writeAll("error: unknown runtime error\n") catch {};
    }

    stderr.interface.flush() catch {};
    ctx.clearExecutionDetails();
}

fn castHandle(ptr: ?*anyopaque) ?*OnezHandle {
    const p = ptr orelse return null;
    return @ptrCast(@alignCast(p));
}

fn clearLastError(handle: *OnezHandle) void {
    if (handle.last_error) |msg| {
        handle.allocator.free(@as([]const u8, msg.ptr[0 .. msg.len + 1]));
        handle.last_error = null;
    }
}

fn freeZ(allocator: std.mem.Allocator, s: [:0]const u8) void {
    allocator.free(@as([]const u8, s.ptr[0 .. s.len + 1]));
}

fn clearDiagnostics(handle: *OnezHandle) void {
    const allocator = handle.allocator;
    for (handle.diagnostics.items) |entry| {
        freeZ(allocator, entry.message);
        freeZ(allocator, entry.word_name);
        if (entry.source_file) |src| {
            freeZ(allocator, src);
        }
    }
    handle.diagnostics.clearRetainingCapacity();
}

fn setLastError(handle: *OnezHandle, comptime fmt: []const u8, args: anytype) void {
    clearLastError(handle);
    handle.last_error = allocPrintZ(handle.allocator, fmt, args) catch null;
}

fn captureError(handle: *OnezHandle, err: anyerror) void {
    clearLastError(handle);
    handle.last_error = capi_core.formatCapturedError(handle.ctx, handle.allocator, err);
}

/// Record `err` from a failed check on the handle. The child's error details are copied onto the
/// handle's context before the child is torn down, so `onez_print_error` still renders them.
fn captureChildError(handle: *OnezHandle, child: *Context, err: anyerror) void {
    clearLastError(handle);
    handle.last_error = capi_core.formatCapturedError(child, handle.allocator, err);
    handle.ctx.adoptErrorDetails(child, err);
}

const allocPrintZ = capi_core.allocPrintZ;

fn valueTypeToInt(val: Value) c_int {
    return capi_core.valueTypeToInt(val);
}

var test_host_callback_expected_handle: ?*anyopaque = null;
var test_host_callback_seen_handle: ?*anyopaque = null;
var test_host_callback_invocations: usize = 0;

fn resetHostCallbackTestState() void {
    test_host_callback_expected_handle = null;
    test_host_callback_seen_handle = null;
    test_host_callback_invocations = 0;
}

fn doublingHostCallback(ctx: ?*anyopaque, user_data: ?*anyopaque) callconv(.c) c_int {
    test_host_callback_seen_handle = ctx;
    test_host_callback_invocations += 1;

    var input: i64 = 0;
    if (onez_pop_int(ctx, &input) != ONEZ_OK) return 1;

    const factor_ptr: *const i64 = @ptrCast(@alignCast(user_data orelse return 1));
    return onez_push_int(ctx, input * factor_ptr.*);
}

fn constantHostCallback(ctx: ?*anyopaque, user_data: ?*anyopaque) callconv(.c) c_int {
    test_host_callback_seen_handle = ctx;
    test_host_callback_invocations += 1;

    const value_ptr: *const i64 = @ptrCast(@alignCast(user_data orelse return 1));
    return onez_push_int(ctx, value_ptr.*);
}

fn failingHostCallback(ctx: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    const msg = "custom host error message";
    onez_set_error(ctx, msg.ptr, msg.len);
    return 1;
}

const NestedLoadProbe = struct {
    inner_path: []const u8,
    calls: usize = 0,
    nested_rc: c_int = -1,
    /// When the callback body began. The contention test's guard against running uncontended.
    entered_ns: ?i128 = null,
};

/// Re-enter the library through `onez_load_file` from inside a host word call.
fn nestedLoadHostCallback(ctx: ?*anyopaque, user_data: ?*anyopaque) callconv(.c) c_int {
    const probe: *NestedLoadProbe = @ptrCast(@alignCast(user_data orelse return 1));
    probe.calls += 1;
    probe.entered_ns = std.time.nanoTimestamp();
    probe.nested_rc = onez_load_file(ctx, probe.inner_path.ptr, probe.inner_path.len);
    return 0;
}

/// Drop the module a successful nested load pushed, so the 1z body that called this word can
/// go on using the stack.
///
/// Gated on success: a failed `onez_load_file` pushes nothing, and popping anyway would take
/// the caller's own top of stack.
fn nestedLoadAndDropHostCallback(ctx: ?*anyopaque, user_data: ?*anyopaque) callconv(.c) c_int {
    const rc = nestedLoadHostCallback(ctx, user_data);

    const handle = castHandle(ctx) orelse return 1;
    const probe: *NestedLoadProbe = @ptrCast(@alignCast(user_data orelse return 1));
    if (probe.nested_rc == ONEZ_OK) {
        if (handle.ctx.stack.pop()) |val| {
            container_backing.releaseValue(val);
        } else |_| {}
    }

    return rc;
}

const PragmaReentryProbe = struct {
    iterations: usize,
    inside: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    max_inside: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    failures: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    thread_ids: [2]std.atomic.Value(std.Thread.Id) = .{
        std.atomic.Value(std.Thread.Id).init(0),
        std.atomic.Value(std.Thread.Id).init(0),
    },
};

/// Evaluate `pragma{` on the root handle repeatedly and read each setting back, recording how many
/// callbacks are inside at once and which thread each call ran on.
fn pragmaReentryHostCallback(ctx: ?*anyopaque, user_data: ?*anyopaque) callconv(.c) c_int {
    const probe: *PragmaReentryProbe = @ptrCast(@alignCast(user_data orelse return 1));
    const handle = castHandle(ctx) orelse return 1;

    const now_inside = probe.inside.fetchAdd(1, .acq_rel) + 1;
    defer _ = probe.inside.fetchSub(1, .acq_rel);
    _ = probe.max_inside.fetchMax(now_inside, .acq_rel);

    const call = probe.calls.fetchAdd(1, .acq_rel);
    if (call < probe.thread_ids.len) probe.thread_ids[call].store(std.Thread.getCurrentId(), .release);

    const modes = [_][]const u8{ "off", "warning" };
    for (0..probe.iterations) |i| {
        const mode = modes[(i + call) % modes.len];

        var buf: [128]u8 = undefined;
        const code = std.fmt.bufPrint(&buf, "pragma{{ type-check: \"{s}\" }}\n\"type-check\" pragma-get", .{mode}) catch return 1;
        if (onez_eval(ctx, code.ptr, code.len) != ONEZ_OK) {
            _ = probe.failures.fetchAdd(1, .acq_rel);
            continue;
        }

        const got = handle.ctx.stack.pop() catch {
            _ = probe.failures.fetchAdd(1, .acq_rel);
            continue;
        };
        defer container_backing.releaseValue(got);
        if (got != .string or !std.mem.eql(u8, got.string.bytes, mode)) _ = probe.failures.fetchAdd(1, .acq_rel);
    }

    return 0;
}

const HoldingProbe = struct {
    holding: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    max_hold_ms: u64,
};

/// Hold the root handle by staying inside the callback, for at most `max_hold_ms`.
fn holdingHostCallback(_: ?*anyopaque, user_data: ?*anyopaque) callconv(.c) c_int {
    const probe: *HoldingProbe = @ptrCast(@alignCast(user_data orelse return 1));
    probe.holding.store(true, .release);
    std.Thread.sleep(probe.max_hold_ms * std.time.ns_per_ms);
    return 0;
}

fn noopHostCallback(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    return 0;
}

// =============================================================================
// Tests
// =============================================================================

test "init/eval/deinit round-trip" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);

    const rc = onez_eval(handle_ptr, "1 2 +", 5);
    try std.testing.expectEqual(@as(c_int, 0), rc);

    onez_deinit(handle_ptr);
}

test "push_entry_frame: a no-prelude boot gets frame 0 as the durable entry frame" {
    const handle_ptr = onez_init_no_prelude();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_entry_frame(handle_ptr));

    const ctx = castHandle(handle_ptr).?.ctx;
    try std.testing.expectEqual(@as(usize, 1), ctx.local_frames.items.len);
    try std.testing.expectEqual(@as(?usize, 0), ctx.import_frame_index);
    try std.testing.expectEqual(@as(?usize, 0), ctx.durable_frame_floor);
    try std.testing.expectEqual(@as(?usize, 0), ctx.image_entry_import_frame);
}

test "push_entry_frame: a prelude boot gets the entry frame above the prelude frame" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_entry_frame(handle_ptr));

    const ctx = castHandle(handle_ptr).?.ctx;
    try std.testing.expectEqual(@as(usize, 2), ctx.local_frames.items.len);
    try std.testing.expectEqual(@as(?usize, 1), ctx.import_frame_index);
    try std.testing.expectEqual(@as(?usize, 1), ctx.durable_frame_floor);
    try std.testing.expectEqual(@as(?usize, 1), ctx.image_entry_import_frame);
}

test "seed_entry_words: a runtime redefinition of a seeded word takes the interpreted arity path" {
    const handle_ptr = onez_init_no_prelude();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);
    try std.testing.expectEqual(ONEZ_OK, onez_push_entry_frame(handle_ptr));

    const names = [_][*:0]const u8{"val"};
    const effects = [_]?[*:0]const u8{" -- s"};
    const ids = [_]i32{-1};
    const dids = [_]u64{900};
    const flags = [_]u8{0};
    try std.testing.expectEqual(ONEZ_OK, onez_seed_entry_words(handle_ptr, &names, &effects, &ids, &dids, &flags, 1));

    const ctx = castHandle(handle_ptr).?.ctx;
    const seeded = ctx.lookupWord("val").?;
    try std.testing.expect(!seeded.imported);
    try std.testing.expectEqual(@as(usize, 0), seeded.stack_effect.?.concreteInputCount());
    try std.testing.expectEqual(@as(usize, 1), seeded.stack_effect.?.concreteOutputCount());

    // A mismatched redefinition throws the interpreted message; a matched one lands silently.
    try std.testing.expectError(error.ArityMismatch, ctx.defineWord("val", .{
        .name = "val",
        .stack_effect = try helpers.makeBoxedEffect(ctx.quotationAllocator(), "x y -- s"),
        .action = .{ .literal = .{ .fixnum = 1 } },
    }));
    try std.testing.expectEqualStrings(
        "arity mismatch on redefinition of 'val' (was 0 -> 1, now 2 -> 1)",
        ctx.pending_error_message.?,
    );

    ctx.pending_error_message = null;
    try ctx.defineWord("val", .{
        .name = "val",
        .stack_effect = try helpers.makeBoxedEffect(ctx.quotationAllocator(), " -- s"),
        .action = .{ .literal = .{ .fixnum = 2 } },
    });
    try std.testing.expect(ctx.lookupWord("val").?.action == .literal);
}

test "seed_entry_words: the generated flag keeps the arity exemption and the const flag refuses" {
    const handle_ptr = onez_init_no_prelude();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);
    try std.testing.expectEqual(ONEZ_OK, onez_push_entry_frame(handle_ptr));

    const names = [_][*:0]const u8{ "acc>>", "PI" };
    const effects = [_]?[*:0]const u8{ "s -- v", null };
    const ids = [_]i32{ -1, -1 };
    const dids = [_]u64{ 901, 902 };
    const flags = [_]u8{ 1, 2 };
    try std.testing.expectEqual(ONEZ_OK, onez_seed_entry_words(handle_ptr, &names, &effects, &ids, &dids, &flags, 2));

    const ctx = castHandle(handle_ptr).?.ctx;

    // Interpreted, a generated word's redefinition skips the arity check outright.
    try ctx.defineWord("acc>>", .{
        .name = "acc>>",
        .stack_effect = try helpers.makeBoxedEffect(ctx.quotationAllocator(), "a b c -- v"),
        .action = .{ .literal = .{ .fixnum = 1 } },
    });

    try std.testing.expectError(error.CannotRedefineConst, ctx.defineWord("PI", .{
        .name = "PI",
        .action = .{ .literal = .{ .fixnum = 3 } },
    }));
}

test "seed_entry_words: a boot that never pushed is a no-op, and a present name is left alone" {
    const handle_ptr = onez_init_no_prelude();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const names = [_][*:0]const u8{"taken"};
    const effects = [_]?[*:0]const u8{null};
    const ids = [_]i32{-1};
    const dids = [_]u64{903};
    const flags = [_]u8{0};

    // No push: the embedder shape. The seed succeeds without touching anything.
    try std.testing.expectEqual(ONEZ_OK, onez_seed_entry_words(handle_ptr, &names, &effects, &ids, &dids, &flags, 1));
    const ctx = castHandle(handle_ptr).?.ctx;
    try std.testing.expectEqual(@as(usize, 0), ctx.local_frames.items.len);

    // A restored entry import already in the frame wins over the seed's stub.
    try std.testing.expectEqual(ONEZ_OK, onez_push_entry_frame(handle_ptr));
    try ctx.local_frames.items[0].put(ctx.allocator, "taken", .{
        .name = "taken",
        .imported = true,
        .action = .{ .native = undefined },
    });
    try std.testing.expectEqual(ONEZ_OK, onez_seed_entry_words(handle_ptr, &names, &effects, &ids, &dids, &flags, 1));
    try std.testing.expect(ctx.local_frames.items[0].get("taken").?.imported);
}

test "seed_entry_words: a name the base scope resolves is not seeded" {
    const handle_ptr = onez_init_no_prelude();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);
    try std.testing.expectEqual(ONEZ_OK, onez_push_entry_frame(handle_ptr));

    // An entry word named `dup` exists at freeze only through `override`. Seeding it would put a
    // stub in front of the native that by-name execution still reaches.
    const names = [_][*:0]const u8{"dup"};
    const effects = [_]?[*:0]const u8{"a b -- c"};
    const ids = [_]i32{-1};
    const dids = [_]u64{904};
    const flags = [_]u8{0};
    try std.testing.expectEqual(ONEZ_OK, onez_seed_entry_words(handle_ptr, &names, &effects, &ids, &dids, &flags, 1));

    const ctx = castHandle(handle_ptr).?.ctx;
    try std.testing.expectEqual(@as(usize, 0), ctx.local_frames.items[0].count());
    try std.testing.expect(ctx.lookupWord("dup").?.action == .native);
}

test "seed_entry_words: a seeded binding carries the compiled-dispatch shape" {
    const handle_ptr = onez_init_no_prelude();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);
    try std.testing.expectEqual(ONEZ_OK, onez_push_entry_frame(handle_ptr));

    const names = [_][*:0]const u8{"greet"};
    const effects = [_]?[*:0]const u8{" -- "};
    const ids = [_]i32{5};
    const dids = [_]u64{905};
    const flags = [_]u8{0};
    try std.testing.expectEqual(ONEZ_OK, onez_seed_entry_words(handle_ptr, &names, &effects, &ids, &dids, &flags, 1));

    // The shape `lookupAotCompiledWordLocked` synthesizes for the same word today: the word_id
    // drives the compiled dispatch in `executeResolvedWord`, and the native action is the bail
    // sentinel behind it. The dispatch id is the baked freeze-time one, not a minted value.
    const ctx = castHandle(handle_ptr).?.ctx;
    const seeded = ctx.lookupWord("greet").?;
    try std.testing.expectEqual(@as(?u32, 5), seeded.word_id);
    try std.testing.expect(seeded.action == .native);
    try std.testing.expectEqual(@as(u64, 905), seeded.dispatch_id);
}

test "root allocator gate matches build mode" {
    try std.testing.expectEqual(!is_freestanding and builtin.mode != .Debug, use_libc_allocator);
}

test "Debug build retains the leak-checking GPA on the handle" {
    // The unit suite runs under Debug, where the safety-checked GPA and its
    // deinit leak check are retained; a release build would carry no GPA object
    // and use libc malloc instead.
    try std.testing.expect(!use_libc_allocator);

    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const handle = castHandle(handle_ptr).?;
    try std.testing.expect(handle.gpa != null);
}

test "register host word and invoke via dictionary lookup" {
    resetHostCallbackTestState();

    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    test_host_callback_expected_handle = handle_ptr;
    const factor: i64 = 3;
    try std.testing.expectEqual(ONEZ_OK, onez_register_word(handle_ptr, "triple", doublingHostCallback, @constCast(&factor)));

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 14));
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "triple", 6));

    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 42), out);
    try std.testing.expectEqual(@as(usize, 1), test_host_callback_invocations);
    try std.testing.expect(test_host_callback_seen_handle == test_host_callback_expected_handle);
}

test "register host word passes user_data and handle to callback" {
    resetHostCallbackTestState();

    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    test_host_callback_expected_handle = handle_ptr;
    const value: i64 = 77;
    try std.testing.expectEqual(ONEZ_OK, onez_register_word(handle_ptr, "host-const", constantHostCallback, @constCast(&value)));
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "host-const", 10));

    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(value, out);
    try std.testing.expectEqual(@as(usize, 1), test_host_callback_invocations);
    try std.testing.expect(test_host_callback_seen_handle == test_host_callback_expected_handle);
}

test "register host word rejects invalid arguments" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const value: i64 = 5;
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_register_word(null, "x", constantHostCallback, @constCast(&value)));
    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_register_word(handle_ptr, null, constantHostCallback, @constCast(&value)));
    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_register_word(handle_ptr, "x", null, @constCast(&value)));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "method arm on a host word is refused" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const value: i64 = 5;
    try std.testing.expectEqual(ONEZ_OK, onez_register_word(handle_ptr, "host-const", constantHostCallback, @constCast(&value)));

    const src = "host-const: method{ fixnum } [ drop 1 ] ;";
    try std.testing.expect(onez_eval(handle_ptr, src, src.len) != ONEZ_OK);

    const err_msg = onez_last_error(handle_ptr);
    try std.testing.expect(err_msg != null);
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(err_msg.?), "cannot register method for host callback 'host-const'") != null);
}

test "set_error provides custom message on callback failure" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_register_word(handle_ptr, "fail-custom", failingHostCallback, null));

    const rc = onez_eval(handle_ptr, "fail-custom", 11);
    try std.testing.expect(rc != ONEZ_OK);

    const err_msg = onez_last_error(handle_ptr);
    try std.testing.expect(err_msg != null);
    const err_str = std.mem.span(err_msg.?);
    try std.testing.expect(std.mem.indexOf(u8, err_str, "custom host error message") != null);
}

test "unregister_word removes host word" {
    resetHostCallbackTestState();

    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const value: i64 = 99;
    try std.testing.expectEqual(ONEZ_OK, onez_register_word(handle_ptr, "temp-word", constantHostCallback, @constCast(&value)));

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "temp-word", 9));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 99), out);

    try std.testing.expectEqual(ONEZ_OK, onez_unregister_word(handle_ptr, "temp-word"));

    const rc = onez_eval(handle_ptr, "temp-word", 9);
    try std.testing.expect(rc != ONEZ_OK);
}

test "unregister_word makes a pre-resolved caller raise unknown-word" {
    resetHostCallbackTestState();

    const handle_ptr = onez_init_no_prelude();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const value: i64 = 99;
    try std.testing.expectEqual(ONEZ_OK, onez_register_word(handle_ptr, "temp-word", constantHostCallback, @constCast(&value)));

    const define = "use-temp: [ temp-word ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, define, define.len));
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "use-temp", 8));

    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 99), out);

    try std.testing.expectEqual(ONEZ_OK, onez_unregister_word(handle_ptr, "temp-word"));

    try std.testing.expect(onez_eval(handle_ptr, "use-temp", 8) != ONEZ_OK);
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(onez_last_error(handle_ptr).?), "unknown-word") != null);
}

test "unregister_word then register again revives a pre-resolved caller" {
    resetHostCallbackTestState();

    const handle_ptr = onez_init_no_prelude();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const first: i64 = 1;
    try std.testing.expectEqual(ONEZ_OK, onez_register_word(handle_ptr, "temp-word", constantHostCallback, @constCast(&first)));

    const define = "use-temp: [ temp-word ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, define, define.len));
    try std.testing.expectEqual(ONEZ_OK, onez_unregister_word(handle_ptr, "temp-word"));

    const second: i64 = 2;
    try std.testing.expectEqual(ONEZ_OK, onez_register_word(handle_ptr, "temp-word", constantHostCallback, @constCast(&second)));
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "use-temp", 8));

    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 2), out);
}

test "unregister_word returns KEY_NOT_FOUND for unknown word" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_ERR_KEY_NOT_FOUND, onez_unregister_word(handle_ptr, "no-such-word"));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "unregister_word returns NOT_HOST_WORD for native word" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_ERR_NOT_HOST_WORD, onez_unregister_word(handle_ptr, "+"));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "unregister_word rejects null arguments" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_unregister_word(null, "x"));
    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_unregister_word(handle_ptr, null));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "unregister_word double unregister returns KEY_NOT_FOUND" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const value: i64 = 1;
    try std.testing.expectEqual(ONEZ_OK, onez_register_word(handle_ptr, "once-word", constantHostCallback, @constCast(&value)));
    try std.testing.expectEqual(ONEZ_OK, onez_unregister_word(handle_ptr, "once-word"));
    try std.testing.expectEqual(ONEZ_ERR_KEY_NOT_FOUND, onez_unregister_word(handle_ptr, "once-word"));
}

test "eval error returns 1" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const rc = onez_eval(handle_ptr, "1 0 /", 5);
    try std.testing.expectEqual(@as(c_int, 1), rc);

    const handle = castHandle(handle_ptr).?;
    try std.testing.expect(handle.last_error != null);
}

test "eval of an invalid escape returns 1 and names the error" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const source = "\"a\\qb\"";
    try std.testing.expectEqual(@as(c_int, 1), onez_eval(handle_ptr, source, source.len));

    const handle = castHandle(handle_ptr).?;
    try std.testing.expectEqualStrings("InvalidEscapeSequence", handle.last_error.?);
}

test "null handle returns error" {
    try std.testing.expectEqual(@as(c_int, ONEZ_ERR_NULL_HANDLE), onez_eval(null, "", 0));
    onez_deinit(null); // should not crash!
}

test "push/pop int round-trip" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 42), out);
}

test "push/pop double round-trip" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_double(handle_ptr, 3.14));
    var out: f64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_double(handle_ptr, &out));
    try std.testing.expectEqual(@as(f64, 3.14), out);
}

test "push/pop bool round-trip" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_bool(handle_ptr, true));
    var out: bool = false;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_bool(handle_ptr, &out));
    try std.testing.expect(out);
}

test "push/pop string round-trip" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const input = "hello";
    try std.testing.expectEqual(ONEZ_OK, onez_push_string(handle_ptr, input.ptr, input.len));
    var out_ptr: [*]const u8 = undefined;
    var out_len: usize = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_string(handle_ptr, &out_ptr, &out_len));
    try std.testing.expectEqual(@as(usize, 5), out_len);
    try std.testing.expectEqualStrings("hello", out_ptr[0..out_len]);
}

test "pop type mismatch preserves stack" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    var out: f64 = 0;
    try std.testing.expectEqual(ONEZ_ERR_TYPE_MISMATCH, onez_pop_double(handle_ptr, &out));
    try std.testing.expectEqual(@as(usize, 1), onez_stack_depth(handle_ptr));

    const handle = castHandle(handle_ptr).?;
    try std.testing.expect(handle.last_error != null);
}

test "pop stack underflow" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_ERR_STACK_UNDERFLOW, onez_pop_int(handle_ptr, &out));

    const handle = castHandle(handle_ptr).?;
    try std.testing.expect(handle.last_error != null);
}

test "stack depth" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 1));
    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 2));
    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 3));
    try std.testing.expectEqual(@as(usize, 3), onez_stack_depth(handle_ptr));
}

test "stack type at index" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    try std.testing.expectEqual(ONEZ_OK, onez_push_string(handle_ptr, "hi", 2));

    // index 0 = top = string, index 1 = int
    try std.testing.expectEqual(ONEZ_TYPE_STRING, onez_stack_type(handle_ptr, 0));
    try std.testing.expectEqual(ONEZ_TYPE_FIXNUM, onez_stack_type(handle_ptr, 1));
}

test "last_error null initially, non-null after failure" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expect(onez_last_error(handle_ptr) == null);

    var out: i64 = 0;
    _ = onez_pop_int(handle_ptr, &out);
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "set_stdlib_path updates ctx" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const path = "/custom/stdlib";
    try std.testing.expectEqual(ONEZ_OK, onez_set_stdlib_path(handle_ptr, path.ptr, path.len));

    const handle = castHandle(handle_ptr).?;
    try std.testing.expectEqualStrings("/custom/stdlib", handle.ctx.stdlib_path.?);
}

test "set_source updates current_source" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const handle = castHandle(handle_ptr).?;
    try std.testing.expectEqualStrings("<repl>", handle.ctx.current_source);

    const name = "my-program";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, name.ptr, name.len));
    try std.testing.expectEqualStrings("my-program", handle.ctx.current_source);
}

test "null handle returns appropriate defaults" {
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_push_int(null, 42));
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_push_double(null, 3.14));
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_push_bool(null, true));
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_push_string(null, "x", 1));

    var i: i64 = 0;
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_pop_int(null, &i));
    var f: f64 = 0;
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_pop_double(null, &f));
    var b: bool = false;
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_pop_bool(null, &b));
    var sp: [*]const u8 = undefined;
    var sl: usize = 0;
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_pop_string(null, &sp, &sl));

    try std.testing.expectEqual(@as(usize, 0), onez_stack_depth(null));
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_stack_type(null, 0));
    try std.testing.expect(onez_last_error(null) == null);
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_set_stdlib_path(null, "x", 1));
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_set_args(null, 0, undefined));

    var vh: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_pop_value(null, &vh));

    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_load_file(null, "x", 1));
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_use_module(null, "x", 1));
}

test "set_args populates program_args and source" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const argv = [_][*:0]const u8{ "my-program", "--flag" };
    try std.testing.expectEqual(ONEZ_OK, onez_set_args(handle_ptr, 2, &argv));

    const handle = castHandle(handle_ptr).?;
    try std.testing.expectEqual(@as(usize, 2), handle.ctx.program_args.len);
    try std.testing.expectEqualStrings("my-program", handle.ctx.program_args[0]);
    try std.testing.expectEqualStrings("--flag", handle.ctx.program_args[1]);
    try std.testing.expectEqualStrings("my-program", handle.ctx.current_source);
}

test "pop_value/push_value round-trip" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));
    try std.testing.expect(val_handle != null);
    try std.testing.expectEqual(@as(usize, 0), onez_stack_depth(handle_ptr));

    try std.testing.expectEqual(ONEZ_OK, onez_push_value(handle_ptr, val_handle));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 42), out);
}

test "pop_value stack underflow" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_STACK_UNDERFLOW, onez_pop_value(handle_ptr, &val_handle));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "value_type returns correct type code" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    var val_handle: ?*anyopaque = null;

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 7));
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));
    try std.testing.expectEqual(ONEZ_TYPE_FIXNUM, onez_value_type(val_handle));

    try std.testing.expectEqual(ONEZ_OK, onez_push_double(handle_ptr, 1.5));
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));
    try std.testing.expectEqual(ONEZ_TYPE_FLOAT, onez_value_type(val_handle));

    try std.testing.expectEqual(ONEZ_OK, onez_push_bool(handle_ptr, true));
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));
    try std.testing.expectEqual(ONEZ_TYPE_BOOLEAN, onez_value_type(val_handle));

    try std.testing.expectEqual(ONEZ_OK, onez_push_string(handle_ptr, "hi", 2));
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));
    try std.testing.expectEqual(ONEZ_TYPE_STRING, onez_value_type(val_handle));
}

test "value_type null handle returns UNKNOWN" {
    try std.testing.expectEqual(ONEZ_TYPE_UNKNOWN, onez_value_type(null));
}

test "push_value null ctx returns ERR_NULL_HANDLE" {
    var dummy: Value = .{ .fixnum = 0 };
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_push_value(null, &dummy));
}

test "push_value null value returns ERR_NULL_VALUE" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_push_value(handle_ptr, null));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "pop_value with eval-produced array" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "{ 1 2 3 }", 9));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));
    try std.testing.expectEqual(ONEZ_TYPE_ARRAY, onez_value_type(val_handle));

    try std.testing.expectEqual(ONEZ_OK, onez_push_value(handle_ptr, val_handle));
    try std.testing.expectEqual(@as(usize, 1), onez_stack_depth(handle_ptr));
}

test "handle survives eval call" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 99));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "1 2 +", 5));
    var discard: i64 = 0;
    _ = onez_pop_int(handle_ptr, &discard);

    try std.testing.expectEqual(ONEZ_OK, onez_push_value(handle_ptr, val_handle));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 99), out);
}

test "handle can be pushed multiple times" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 55));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));

    try std.testing.expectEqual(ONEZ_OK, onez_push_value(handle_ptr, val_handle));
    try std.testing.expectEqual(ONEZ_OK, onez_push_value(handle_ptr, val_handle));
    try std.testing.expectEqual(@as(usize, 2), onez_stack_depth(handle_ptr));

    var out1: i64 = 0;
    var out2: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out1));
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out2));
    try std.testing.expectEqual(@as(i64, 55), out1);
    try std.testing.expectEqual(@as(i64, 55), out2);
}

test "array_length basic" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "{ 1 2 3 }", 9));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));
    try std.testing.expectEqual(@as(usize, 3), onez_array_length(val_handle));
}

test "array_length null handle" {
    try std.testing.expectEqual(@as(usize, 0), onez_array_length(null));
}

test "array_length non-array" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));
    try std.testing.expectEqual(@as(usize, 0), onez_array_length(val_handle));
}

test "array_get basic" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "{ 10 20 30 }", 12));
    var arr_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &arr_handle));

    var elem: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_array_get(handle_ptr, arr_handle, 1, &elem));
    try std.testing.expectEqual(ONEZ_TYPE_FIXNUM, onez_value_type(elem));

    try std.testing.expectEqual(ONEZ_OK, onez_push_value(handle_ptr, elem));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 20), out);
}

test "array_get out of range" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "{ 1 2 }", 7));
    var arr_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &arr_handle));

    var elem: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_INDEX_OUT_OF_RANGE, onez_array_get(handle_ptr, arr_handle, 5, &elem));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "array_get type mismatch" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));

    var elem: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_TYPE_MISMATCH, onez_array_get(handle_ptr, val_handle, 0, &elem));
}

test "array_get null handle and null value" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    var elem: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_array_get(null, null, 0, &elem));
    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_array_get(handle_ptr, null, 0, &elem));
}

test "hash_get basic" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const src = "H{ \"x\" 1 \"y\" 2 }";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src, src.len));
    var hash_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &hash_handle));
    try std.testing.expectEqual(ONEZ_TYPE_HASH, onez_value_type(hash_handle));

    var elem: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_hash_get(handle_ptr, hash_handle, "x", 1, &elem));
    try std.testing.expectEqual(ONEZ_TYPE_FIXNUM, onez_value_type(elem));

    try std.testing.expectEqual(ONEZ_OK, onez_push_value(handle_ptr, elem));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 1), out);
}

test "hash_get key not found" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "H{ \"a\" 1 }", 10));
    var hash_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &hash_handle));

    var elem: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_KEY_NOT_FOUND, onez_hash_get(handle_ptr, hash_handle, "z", 1, &elem));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "hash_get type mismatch" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));

    var elem: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_TYPE_MISMATCH, onez_hash_get(handle_ptr, val_handle, "x", 1, &elem));
}

test "hash_get null handle and null value" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    var elem: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_hash_get(null, null, "x", 1, &elem));
    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_hash_get(handle_ptr, null, "x", 1, &elem));
}

test "hash_keys basic" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "H{ \"a\" 1 \"b\" 2 }", 16));
    var hash_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &hash_handle));

    var keys_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_hash_keys(handle_ptr, hash_handle, &keys_handle));
    try std.testing.expectEqual(ONEZ_TYPE_ARRAY, onez_value_type(keys_handle));
    try std.testing.expectEqual(@as(usize, 2), onez_array_length(keys_handle));
}

test "hash_keys empty hash" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "H{ }", 4));
    var hash_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &hash_handle));

    var keys_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_hash_keys(handle_ptr, hash_handle, &keys_handle));
    try std.testing.expectEqual(ONEZ_TYPE_ARRAY, onez_value_type(keys_handle));
    try std.testing.expectEqual(@as(usize, 0), onez_array_length(keys_handle));
}

test "hash_keys type mismatch" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));

    var keys_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_TYPE_MISMATCH, onez_hash_keys(handle_ptr, val_handle, &keys_handle));
}

test "struct_get basic field access" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const code = "point: struct{ x y } ;\n10 20 make-point";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code.ptr, code.len));
    var struct_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &struct_handle));
    try std.testing.expectEqual(ONEZ_TYPE_STRUCT, onez_value_type(struct_handle));

    var field_val: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_struct_get(handle_ptr, struct_handle, "x", 1, &field_val));
    try std.testing.expectEqual(ONEZ_TYPE_FIXNUM, onez_value_type(field_val));

    try std.testing.expectEqual(ONEZ_OK, onez_push_value(handle_ptr, field_val));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 10), out);

    var field_y: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_struct_get(handle_ptr, struct_handle, "y", 1, &field_y));
    try std.testing.expectEqual(ONEZ_OK, onez_push_value(handle_ptr, field_y));
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 20), out);
}

test "struct_get field not found" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const code = "point2: struct{ x y } ;\n1 2 make-point2";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code.ptr, code.len));
    var struct_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &struct_handle));

    var field_val: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_KEY_NOT_FOUND, onez_struct_get(handle_ptr, struct_handle, "z", 1, &field_val));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "struct_get type mismatch" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));

    var field_val: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_TYPE_MISMATCH, onez_struct_get(handle_ptr, val_handle, "x", 1, &field_val));
}

test "struct_get null handle and null value" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    var field_val: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_struct_get(null, null, "x", 1, &field_val));
    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_struct_get(handle_ptr, null, "x", 1, &field_val));
}

test "push_symbol round-trip" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_symbol(handle_ptr, "foo", 3));
    try std.testing.expectEqual(ONEZ_TYPE_SYMBOL, onez_stack_type(handle_ptr, 0));

    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));
    try std.testing.expectEqual(ONEZ_TYPE_SYMBOL, onez_value_type(val_handle));
}

test "push_symbol null handle" {
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_push_symbol(null, "x", 1));
}

test "push_array from handles" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    // Create three value handles
    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 10));
    var h0: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &h0));

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 20));
    var h1: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &h1));

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 30));
    var h2: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &h2));

    const handles = [_]?*anyopaque{ h0, h1, h2 };
    try std.testing.expectEqual(ONEZ_OK, onez_push_array(handle_ptr, &handles, 3));

    var arr_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &arr_handle));
    try std.testing.expectEqual(ONEZ_TYPE_ARRAY, onez_value_type(arr_handle));
    try std.testing.expectEqual(@as(usize, 3), onez_array_length(arr_handle));

    var elem: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_array_get(handle_ptr, arr_handle, 1, &elem));
    try std.testing.expectEqual(ONEZ_OK, onez_push_value(handle_ptr, elem));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 20), out);
}

test "push_array empty" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const handles = [_]?*anyopaque{};
    try std.testing.expectEqual(ONEZ_OK, onez_push_array(handle_ptr, &handles, 0));

    var arr_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &arr_handle));
    try std.testing.expectEqual(ONEZ_TYPE_ARRAY, onez_value_type(arr_handle));
    try std.testing.expectEqual(@as(usize, 0), onez_array_length(arr_handle));
}

test "push_array null element" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 1));
    var h0: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &h0));

    const handles = [_]?*anyopaque{ h0, null };
    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_push_array(handle_ptr, &handles, 2));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "push_array null handle" {
    const handles = [_]?*anyopaque{};
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_push_array(null, &handles, 0));
}

test "virtual_type_name basic" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const code = "duration: virtual{ fixnum } ;\n42 make-duration";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code.ptr, code.len));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));
    try std.testing.expectEqual(ONEZ_TYPE_TAGGED, onez_value_type(val_handle));

    var name_ptr: [*]const u8 = undefined;
    var name_len: usize = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_virtual_type_name(val_handle, &name_ptr, &name_len));
    try std.testing.expectEqualStrings("duration", name_ptr[0..name_len]);
}

test "virtual_type_name type mismatch" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));

    var name_ptr: [*]const u8 = undefined;
    var name_len: usize = 0;
    try std.testing.expectEqual(ONEZ_ERR_TYPE_MISMATCH, onez_virtual_type_name(val_handle, &name_ptr, &name_len));
}

test "virtual_type_name null handle" {
    var name_ptr: [*]const u8 = undefined;
    var name_len: usize = 0;
    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_virtual_type_name(null, &name_ptr, &name_len));
}

test "virtual_unwrap basic" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const code = "wrapper: virtual{ fixnum } ;\n99 make-wrapper";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code.ptr, code.len));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));
    try std.testing.expectEqual(ONEZ_TYPE_TAGGED, onez_value_type(val_handle));

    var inner: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_virtual_unwrap(handle_ptr, val_handle, &inner));
    try std.testing.expectEqual(ONEZ_TYPE_FIXNUM, onez_value_type(inner));

    try std.testing.expectEqual(ONEZ_OK, onez_push_value(handle_ptr, inner));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 99), out);
}

test "virtual_unwrap type mismatch" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_value(handle_ptr, &val_handle));

    var inner: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_TYPE_MISMATCH, onez_virtual_unwrap(handle_ptr, val_handle, &inner));
}

test "virtual_unwrap null handle and null value" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    var inner: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_virtual_unwrap(null, null, &inner));
    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_virtual_unwrap(handle_ptr, null, &inner));
}

test "struct_instance returns ONEZ_TYPE_STRUCT" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const code = "pt: struct{ a b } ;\n1 2 make-pt";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code.ptr, code.len));
    try std.testing.expectEqual(ONEZ_TYPE_STRUCT, onez_stack_type(handle_ptr, 0));
}

test "load_file loads a file and pushes module" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const handle = castHandle(handle_ptr).?;
    const stdlib = handle.ctx.stdlib_path orelse return error.SkipZigTest;
    const path = std.fs.path.join(std.testing.allocator, &.{ stdlib, "testing.1z" }) catch return error.SkipZigTest;
    defer std.testing.allocator.free(path);

    const depth_before = onez_stack_depth(handle_ptr);
    try std.testing.expectEqual(ONEZ_OK, onez_load_file(handle_ptr, path.ptr, path.len));
    try std.testing.expectEqual(depth_before + 1, onez_stack_depth(handle_ptr));
}

/// Stage a one-word module in `dir` and return its absolute path, owned by the caller.
fn stageModuleFile(dir: std.fs.Dir, name: []const u8, source: []const u8) ![]const u8 {
    var file = try dir.createFile(name, .{});
    defer file.close();
    try file.writeAll(source);

    const dir_path = try dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(dir_path);
    return std.fs.path.join(std.testing.allocator, &.{ dir_path, name });
}

test "load_file returns the cached module on a repeat call" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try stageModuleFile(tmp.dir, "repeat.1z", "repeat-word: [ 5 ] ;\n");
    defer std.testing.allocator.free(path);

    const ctx = castHandle(handle_ptr).?.ctx;
    try std.testing.expectEqual(ONEZ_OK, onez_load_file(handle_ptr, path.ptr, path.len));
    const first = try ctx.stack.pop();
    defer container_backing.releaseValue(first);
    try std.testing.expectEqual(ONEZ_OK, onez_load_file(handle_ptr, path.ptr, path.len));
    const second = try ctx.stack.pop();
    defer container_backing.releaseValue(second);

    // A second execution of the file would build a distinct module and lose it to the
    // first-write-wins cache insert.
    try std.testing.expect(first == .module);
    try std.testing.expect(second == .module);
    try std.testing.expectEqual(first.module, second.module);
}

test "load_file leaves the load lock and load_target as it found them" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try stageModuleFile(tmp.dir, "balanced.1z", "balanced-word: [ 6 ] ;\n");
    defer std.testing.allocator.free(path);

    const ctx = castHandle(handle_ptr).?.ctx;
    const target_before = ctx.load_target;
    try std.testing.expectEqual(ONEZ_OK, onez_load_file(handle_ptr, path.ptr, path.len));

    try std.testing.expectEqual(target_before, ctx.load_target);
    try std.testing.expect(!ctx.load_lock.isHeldBy(.main));
    try std.testing.expectEqual(@as(usize, 0), ctx.module_load_record.entries.items.len);
}

test "load_file returns error for nonexistent file" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const bad = "/nonexistent/path/file.1z";
    try std.testing.expectEqual(ONEZ_ERR_LOAD_FAILED, onez_load_file(handle_ptr, bad.ptr, bad.len));
    try std.testing.expect(onez_last_error(handle_ptr) != null);

    const ctx = castHandle(handle_ptr).?.ctx;
    try std.testing.expect(!ctx.load_lock.isHeldBy(.main));
}

test "load_file null handle" {
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_load_file(null, "x", 1));
}

test "use_module loads and imports stdlib module" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const name = "testing";
    try std.testing.expectEqual(ONEZ_OK, onez_use_module(handle_ptr, name.ptr, name.len));

    const code = "3 3 \"eq\" assert=";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code.ptr, code.len));
}

test "use_module cached reuse" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const name = "testing";
    try std.testing.expectEqual(ONEZ_OK, onez_use_module(handle_ptr, name.ptr, name.len));
    try std.testing.expectEqual(ONEZ_OK, onez_use_module(handle_ptr, name.ptr, name.len));
}

test "use_module leaves the load lock and load_target as it found them" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const ctx = castHandle(handle_ptr).?.ctx;
    const target_before = ctx.load_target;

    const name = "testing";
    try std.testing.expectEqual(ONEZ_OK, onez_use_module(handle_ptr, name.ptr, name.len));

    try std.testing.expectEqual(target_before, ctx.load_target);
    try std.testing.expect(!ctx.load_lock.isHeldBy(.main));
    try std.testing.expectEqual(@as(usize, 0), ctx.module_load_record.entries.items.len);
}

test "use_module returns error for nonexistent module" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const name = "nonexistent-module-xyz";
    try std.testing.expectEqual(ONEZ_ERR_LOAD_FAILED, onez_use_module(handle_ptr, name.ptr, name.len));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "use_module null handle" {
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_use_module(null, "x", 1));
}

test "load_file from a host callback during a task-driven load" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const outer_path = try stageModuleFile(tmp.dir, "outer.1z", "nested-host-load\nouter-word: [ 8 ] ;\n");
    defer std.testing.allocator.free(outer_path);
    const inner_path = try stageModuleFile(tmp.dir, "inner.1z", "inner-word: [ 7 ] ;\n");
    defer std.testing.allocator.free(inner_path);

    var probe = NestedLoadProbe{ .inner_path = inner_path };
    try std.testing.expectEqual(
        ONEZ_OK,
        onez_register_word(handle_ptr, "nested-host-load", nestedLoadHostCallback, &probe),
    );

    // The spawned task owns the load lock for `outer.1z`, and the callback re-enters the
    // library on that task's worker thread through the handle's context. Naming that call
    // anything but the spawned task parks the worker on a hold only the task it is running
    // could release.
    const code = try std.fmt.allocPrint(
        std.testing.allocator,
        "[ [ \"{s}\" load drop ] spawn drop ] task-scope",
        .{outer_path},
    );
    defer std.testing.allocator.free(code);
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code.ptr, code.len));

    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(ONEZ_OK, probe.nested_rc);

    const ctx = castHandle(handle_ptr).?.ctx;
    try std.testing.expect(!ctx.load_lock.isHeldBy(.main));
    try std.testing.expectEqual(@as(usize, 0), ctx.module_load_record.entries.items.len);
}

test "a host word called from a task waits for a concurrent task load" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The holder's own top level parks it mid-load, through an inner scope. That is what holds
    // the lock open across a suspension for the contender to arrive in.
    //
    // A load may park directly too. The nested route is kept on purpose, because
    // `tests/integration/fixtures/task_load_lock_slow_mod.1z` already covers the direct park.
    const slow_path = try stageModuleFile(
        tmp.dir,
        "slow.1z",
        "use \"time\" ;\n[ 50 milliseconds sleep ] task-scope\nslow-word: ( -- s ) [ \"slow\" ] ;\n",
    );
    defer std.testing.allocator.free(slow_path);
    const contended_path = try stageModuleFile(tmp.dir, "contended.1z", "contended-word: [ 9 ] ;\n");
    defer std.testing.allocator.free(contended_path);

    var probe = NestedLoadProbe{ .inner_path = contended_path };
    try std.testing.expectEqual(
        ONEZ_OK,
        onez_register_word(handle_ptr, "contend-host-load", nestedLoadAndDropHostCallback, &probe),
    );

    // The scope body is itself a task, and it is the contender. Spawning the holder and then
    // sleeping hands the holder the lock first; the 5 ms head start against the holder's
    // 50 ms park is what makes the contention ordered rather than raced. Neither task is in
    // the other's wait chain, so the contender queues and suspends instead of borrowing the
    // hold, and the holder's release has to wake it. The contender waits at the host word's
    // entry, which takes the same lock before the callback runs.
    //
    // `probe.entered_ns` is the guard on all of that. A callback that starts before the holder's
    // 50 ms park ends did not wait, which means a scheduling shift made the test uncontended.
    const code = try std.fmt.allocPrint(
        std.testing.allocator,
        "use \"time\" ;\n" ++
            "[ done: 1 <buffered-channel> ;" ++
            " [ \"{s}\" load drop t done send ] spawn drop" ++
            " 5 milliseconds sleep" ++
            " contend-host-load" ++
            " done receive drop ] task-scope",
        .{slow_path},
    );
    defer std.testing.allocator.free(code);
    const started_ns = std.time.nanoTimestamp();
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code.ptr, code.len));

    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(ONEZ_OK, probe.nested_rc);
    try std.testing.expect(probe.entered_ns.? - started_ns >= 50 * std.time.ns_per_ms);

    const ctx = castHandle(handle_ptr).?.ctx;
    try std.testing.expect(!ctx.load_lock.isHeldBy(.main));
    try std.testing.expectEqual(@as(usize, 0), ctx.module_load_record.entries.items.len);
}

test "host callbacks evaluating pragma{ from tasks on different workers take turns on the root" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    // The scope body occupies the primary worker, so least-loaded picking sends the two spawns to
    // the two background workers.
    const ctx = castHandle(handle_ptr).?.ctx;
    ctx.worker_count = 3;

    var probe = PragmaReentryProbe{ .iterations = 200 };
    try std.testing.expectEqual(
        ONEZ_OK,
        onez_register_word(handle_ptr, "pragma-host", pragmaReentryHostCallback, &probe),
    );

    const frames_before = ctx.pragma_frames.items.len;

    const code = "[ [ pragma-host ] spawn drop [ pragma-host ] spawn drop ] task-scope";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code.ptr, code.len));

    try std.testing.expectEqual(@as(u32, 2), probe.calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), probe.failures.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), probe.max_inside.load(.acquire));
    try std.testing.expect(probe.thread_ids[0].load(.acquire) != probe.thread_ids[1].load(.acquire));

    try std.testing.expectEqual(frames_before, ctx.pragma_frames.items.len);
    try std.testing.expect(!ctx.load_lock.isHeld());
}

test "a host word called at parse time while another task holds the handle names the host word" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const ctx = castHandle(handle_ptr).?.ctx;
    ctx.worker_count = 3;

    var holder = HoldingProbe{ .max_hold_ms = 300 };
    try std.testing.expectEqual(ONEZ_OK, onez_register_word(handle_ptr, "hold-host", holdingHostCallback, &holder));
    try std.testing.expectEqual(ONEZ_OK, onez_register_word(handle_ptr, "probe-host", noopHostCallback, null));

    // The holder blocks its worker inside its callback. The second task waits until the hold is
    // surely taken, then runs a parse-time word that calls the second host word. A parse-time call
    // cannot park, so it must refuse rather than wait. `eval-string` parses a whole line before
    // running it, so the definition and the call sit on separate lines.
    const code =
        "use \"time\" ;\n" ++
        "[ [ hold-host ] spawn drop" ++
        " [ 50 milliseconds sleep \"(pt): parse-time [ probe-host ] ;\\n(pt)\" eval-string ] spawn drop" ++
        " ] task-scope";
    try std.testing.expect(onez_eval(handle_ptr, code.ptr, code.len) != ONEZ_OK);
    try std.testing.expect(holder.holding.load(.acquire));

    const message = std.mem.span(onez_last_error(handle_ptr).?);
    try std.testing.expect(std.mem.indexOf(u8, message, "host word 'probe-host'") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "parse-time") != null);
    try std.testing.expect(!ctx.load_lock.isHeld());
}

test "register_word_with_effect attaches stack effect visible via introspection" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const value: i64 = 99;
    try std.testing.expectEqual(ONEZ_OK, onez_register_word_with_effect(
        handle_ptr,
        "my-add",
        "a b -- c",
        constantHostCallback,
        @constCast(&value),
    ));

    const code = "my-add: >word-info stack-effect>> f =";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code.ptr, code.len));

    var out: bool = true;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_bool(handle_ptr, &out));
    try std.testing.expectEqual(false, out); // stack-effect>> is not false
}

test "register_word_with_effect parenthesized form" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const value: i64 = 1;
    try std.testing.expectEqual(ONEZ_OK, onez_register_word_with_effect(
        handle_ptr,
        "paren-word",
        "( x y -- z )",
        constantHostCallback,
        @constCast(&value),
    ));

    const code = "paren-word: >word-info stack-effect>> f =";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code.ptr, code.len));

    var out: bool = true;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_bool(handle_ptr, &out));
    try std.testing.expectEqual(false, out); // stack-effect>> is not false
}

test "register_word_with_effect null effect behaves like register_word" {
    resetHostCallbackTestState();
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    test_host_callback_expected_handle = handle_ptr;
    const value: i64 = 42;
    try std.testing.expectEqual(ONEZ_OK, onez_register_word_with_effect(
        handle_ptr,
        "no-effect",
        null,
        constantHostCallback,
        @constCast(&value),
    ));

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "no-effect", 9));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 42), out);
}

test "register_word_with_effect empty string means no effect" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const value: i64 = 1;
    try std.testing.expectEqual(ONEZ_OK, onez_register_word_with_effect(
        handle_ptr,
        "empty-effect",
        "",
        constantHostCallback,
        @constCast(&value),
    ));

    const code = "empty-effect: >word-info stack-effect>>";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code.ptr, code.len));

    var out: bool = true;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_bool(handle_ptr, &out));
    try std.testing.expectEqual(false, out); // no effect = false
}

test "register_word_with_effect rejects effect without --" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const value: i64 = 1;
    try std.testing.expectEqual(ONEZ_ERR_INVALID_EFFECT, onez_register_word_with_effect(
        handle_ptr,
        "bad-effect",
        "no separator here",
        constantHostCallback,
        @constCast(&value),
    ));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "register_word_with_effect rejects null handle and null name" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const value: i64 = 1;
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_register_word_with_effect(
        null,
        "x",
        "a -- b",
        constantHostCallback,
        @constCast(&value),
    ));
    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_register_word_with_effect(
        handle_ptr,
        null,
        "a -- b",
        constantHostCallback,
        @constCast(&value),
    ));
    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_register_word_with_effect(
        handle_ptr,
        "x",
        "a -- b",
        null,
        @constCast(&value),
    ));
}

// =============================================================================
// onez_lookup_type tests
// =============================================================================

test "lookup_type returns non-null for builtin type" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const fixnum_type = onez_lookup_type(handle_ptr, "fixnum");
    try std.testing.expect(fixnum_type != null);
}

test "lookup_type returns different handles for different types" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const fixnum_type = onez_lookup_type(handle_ptr, "fixnum");
    const string_type = onez_lookup_type(handle_ptr, "string");
    try std.testing.expect(fixnum_type != null);
    try std.testing.expect(string_type != null);
    try std.testing.expect(fixnum_type != string_type);
}

test "lookup_type returns same handle for same type" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const t1 = onez_lookup_type(handle_ptr, "fixnum");
    const t2 = onez_lookup_type(handle_ptr, "fixnum");
    try std.testing.expect(t1 != null);
    try std.testing.expectEqual(t1, t2);
}

test "lookup_type returns null for nonexistent type" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(@as(?*anyopaque, null), onez_lookup_type(handle_ptr, "nonexistent-type-xyz"));
}

test "lookup_type returns null for null handle and null name" {
    try std.testing.expectEqual(@as(?*anyopaque, null), onez_lookup_type(null, "fixnum"));
    const handle_ptr = onez_init();
    defer onez_deinit(handle_ptr);
    try std.testing.expectEqual(@as(?*anyopaque, null), onez_lookup_type(handle_ptr, null));
    try std.testing.expectEqual(@as(?*anyopaque, null), onez_lookup_type(handle_ptr, ""));
}

test "lookup_type finds user-defined struct type" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const code = "point: struct{ x y } ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code.ptr, code.len));

    const point_type = onez_lookup_type(handle_ptr, "point");
    try std.testing.expect(point_type != null);
}

// =============================================================================
// onez_register_method tests
// =============================================================================

test "register_method unary method invoked via dispatch" {
    resetHostCallbackTestState();

    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    // inspect is a generic word with methods per type
    const fixnum_type = onez_lookup_type(handle_ptr, "fixnum");
    try std.testing.expect(fixnum_type != null);

    const value: i64 = 99;
    try std.testing.expectEqual(ONEZ_OK, onez_register_method(
        handle_ptr,
        "inspect",
        fixnum_type,
        null,
        constantHostCallback,
        @constCast(&value),
    ));

    // Push a fixnum and call inspect, which should invoke our callback
    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "inspect", 7));

    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 99), out);
    try std.testing.expectEqual(@as(usize, 1), test_host_callback_invocations);
}

test "register_method binary method invoked via dispatch" {
    resetHostCallbackTestState();

    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const fixnum_type = onez_lookup_type(handle_ptr, "fixnum");
    try std.testing.expect(fixnum_type != null);

    // register a binary method on + for (fixnum, fixnum) that returns a constant
    const value: i64 = 777;
    try std.testing.expectEqual(ONEZ_OK, onez_register_method(
        handle_ptr,
        "+",
        fixnum_type,
        fixnum_type,
        constantHostCallback,
        @constCast(&value),
    ));

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 1));
    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 2));
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "+", 1));

    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 777), out);
}

test "register_method rejects null arguments" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const value: i64 = 1;
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_register_method(
        null,
        "inspect",
        null,
        null,
        constantHostCallback,
        @constCast(&value),
    ));
    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_register_method(
        handle_ptr,
        null,
        null,
        null,
        constantHostCallback,
        @constCast(&value),
    ));
    try std.testing.expectEqual(ONEZ_ERR_NULL_VALUE, onez_register_method(
        handle_ptr,
        "inspect",
        null,
        null,
        null,
        @constCast(&value),
    ));
}

test "register_method returns WORD_NOT_FOUND for unknown word" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const value: i64 = 1;
    try std.testing.expectEqual(ONEZ_ERR_WORD_NOT_FOUND, onez_register_method(
        handle_ptr,
        "nonexistent-word-xyz",
        null,
        null,
        constantHostCallback,
        @constCast(&value),
    ));
}

test "register_method passes user_data to callback" {
    resetHostCallbackTestState();

    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const fixnum_type = onez_lookup_type(handle_ptr, "fixnum");
    try std.testing.expect(fixnum_type != null);

    test_host_callback_expected_handle = handle_ptr;
    const value: i64 = 42;
    try std.testing.expectEqual(ONEZ_OK, onez_register_method(
        handle_ptr,
        "inspect",
        fixnum_type,
        null,
        constantHostCallback,
        @constCast(&value),
    ));

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 0));
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "inspect", 7));

    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 42), out);
    try std.testing.expect(test_host_callback_seen_handle == test_host_callback_expected_handle);
}

// =============================================================================
// Eval Modes: Foundation
// =============================================================================

test "init_no_prelude returns non-null handle" {
    const handle_ptr = onez_init_no_prelude();
    try std.testing.expect(handle_ptr != null);
    onez_deinit(handle_ptr);
}

test "init_no_prelude: native primitives work without prelude" {
    const handle_ptr = onez_init_no_prelude();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "1 2 +", 5));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 3), out);
}

test "init_no_prelude: prelude-only words are unavailable" {
    const handle_ptr = onez_init_no_prelude();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const rc = onez_eval(handle_ptr, "1 2 bi", 6);
    try std.testing.expect(rc != ONEZ_OK);
}

test "load_prelude with null loads embedded prelude" {
    const handle_ptr = onez_init_no_prelude();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_load_prelude(handle_ptr, null));

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "1 2 +", 5));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 3), out);
}

test "load_prelude with invalid path returns LOAD_FAILED" {
    const handle_ptr = onez_init_no_prelude();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_ERR_LOAD_FAILED, onez_load_prelude(handle_ptr, "/nonexistent/prelude.1z"));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "load_prelude with null handle returns NULL_HANDLE" {
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_load_prelude(null, null));
}

test "onez_init equals init_no_prelude + load_prelude" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "1 2 +", 5));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 3), out);
}

test "eval_file with null path returns error" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_eval_file(handle_ptr, null));
}

test "eval_file with nonexistent path returns LOAD_FAILED" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_ERR_LOAD_FAILED, onez_eval_file(handle_ptr, "/no/such/file.1z"));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "eval_file with null handle returns NULL_HANDLE" {
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_eval_file(null, null));
}

test "eval_file executes file contents" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tmp_path = "/private/tmp/claude-501/capi_eval_file_test.1z";
    const tmp_file = std.fs.cwd().createFile(tmp_path, .{}) catch return;
    defer std.fs.cwd().deleteFile(tmp_path) catch {};
    tmp_file.writeAll("1 2 +\n") catch return;
    tmp_file.close();

    try std.testing.expectEqual(ONEZ_OK, onez_eval_file(handle_ptr, tmp_path));

    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 3), out);
}

test "eval_file does not create a module" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tmp_path = "/private/tmp/claude-501/capi_eval_file_no_module.1z";
    const tmp_file = std.fs.cwd().createFile(tmp_path, .{}) catch return;
    defer std.fs.cwd().deleteFile(tmp_path) catch {};
    tmp_file.writeAll("42\n") catch return;
    tmp_file.close();

    try std.testing.expectEqual(ONEZ_OK, onez_eval_file(handle_ptr, tmp_path));

    // Stack should have the fixnum 42, not a module value
    try std.testing.expectEqual(ONEZ_TYPE_FIXNUM, onez_stack_type(handle_ptr, 0));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 42), out);
}

// =============================================================================
// Eval Modes: Isolation
// =============================================================================

test "isolation_begin null handle returns NULL_HANDLE" {
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_isolation_begin(null));
}

test "isolation_end null handle returns NULL_HANDLE" {
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_isolation_end(null));
}

test "isolation_end without begin returns underflow" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_ERR_ISOLATION_UNDERFLOW, onez_isolation_end(handle_ptr));
}

test "isolation preserves stack values across boundary" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    try std.testing.expectEqual(ONEZ_OK, onez_isolation_begin(handle_ptr));
    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 99));
    try std.testing.expectEqual(ONEZ_OK, onez_isolation_end(handle_ptr));

    try std.testing.expectEqual(@as(usize, 2), onez_stack_depth(handle_ptr));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 99), out);
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 42), out);
}

test "isolation discards type registrations" {
    // Isolation pushes a local frame, so definitions made inside the scope --
    // including a virtual type's generated constructor (>iso-color) and a plain
    // compound word -- are discarded on isolation end and no longer resolve,
    // matching the 1z-level with-isolation combinator.
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_begin(handle_ptr));

    // Define a virtual type and a plain word, and use them inside isolation.
    const define_code = "iso-color: virtual{ string } ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, define_code, define_code.len));
    const define_plain = "iso-plain: [ 1 ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, define_plain, define_plain.len));
    const inside_code = "\"red\" >iso-color drop iso-plain drop";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, inside_code, inside_code.len));

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_end(handle_ptr));

    // After isolation, neither definition should resolve.
    const outside_code = "\"red\" >iso-color";
    try std.testing.expect(onez_eval(handle_ptr, outside_code, outside_code.len) != ONEZ_OK);
    const outside_plain = "iso-plain";
    try std.testing.expect(onez_eval(handle_ptr, outside_plain, outside_plain.len) != ONEZ_OK);
}

test "isolation discards dispatch entries" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    // Define a generic word at the top level.
    const generic_code = "iso-op: generic ( a -- b ) [ ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, generic_code, generic_code.len));

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_begin(handle_ptr));

    // Register a method inside isolation and verify it dispatches.
    const method_code = "iso-op: method{ fixnum } [ 1 + ] ; 42 iso-op";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, method_code, method_code.len));
    var inside_out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &inside_out));
    try std.testing.expectEqual(@as(i64, 43), inside_out);

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_end(handle_ptr));

    // After isolation, dispatch should fail (no method for fixnum).
    const outside_code = "42 iso-op";
    try std.testing.expect(onez_eval(handle_ptr, outside_code, outside_code.len) != ONEZ_OK);
}

test "eval_isolated executes code and isolates" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const code = "1 2 +";
    try std.testing.expectEqual(ONEZ_OK, onez_eval_isolated(handle_ptr, code, code.len));

    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 3), out);
}

test "eval_isolated cleans up frames on eval error" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const code = "nonexistent-word-xyz";
    try std.testing.expect(onez_eval_isolated(handle_ptr, code, code.len) != ONEZ_OK);

    // The end ran inside eval_isolated; calling end again must underflow.
    try std.testing.expectEqual(ONEZ_ERR_ISOLATION_UNDERFLOW, onez_isolation_end(handle_ptr));
}

test "isolation under an open sink validates its checks against its own definitions at end" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const ctx = castHandle(handle_ptr).?.ctx;

    const setup = "showable: protocol{ show: } ; show: generic ( v -- s ) [ drop \"\" ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, setup, setup.len));

    const outer = try ctx.enterObligationSink();
    defer ctx.leaveObligationSink(outer);

    const type_frames = ctx.type_registry_frames.items.len;
    const dispatch_frames = ctx.dispatch_frames.items.len;

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_begin(handle_ptr));
    try std.testing.expect(ctx.obligation_sink.? != outer.sink);

    const code = "thing: virtual{ fixnum } ; thing: showable assert-satisfies show: method{ thing } [ unmake-thing >string ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code, code.len));
    try std.testing.expect(ctx.obligation_sink.?.isOpen());

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_end(handle_ptr));

    try std.testing.expectEqual(outer.sink, ctx.obligation_sink.?);
    try std.testing.expect(outer.sink.isOpen());
    try std.testing.expectEqual(type_frames, ctx.type_registry_frames.items.len);
    try std.testing.expectEqual(dispatch_frames, ctx.dispatch_frames.items.len);
}

test "isolation under an open sink fails at end on an unmet check and still pops every frame" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const ctx = castHandle(handle_ptr).?.ctx;

    const setup = "showable: protocol{ show: } ; show: generic ( v -- s ) [ drop \"\" ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, setup, setup.len));

    const outer = try ctx.enterObligationSink();
    defer ctx.leaveObligationSink(outer);

    const type_frames = ctx.type_registry_frames.items.len;
    const dispatch_frames = ctx.dispatch_frames.items.len;
    const local_frames = ctx.local_frames.items.len;

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_begin(handle_ptr));

    const code = "thing: virtual{ fixnum } ; thing: showable assert-satisfies";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, code, code.len));

    try std.testing.expectEqual(@as(c_int, 1), onez_isolation_end(handle_ptr));
    try std.testing.expect(castHandle(handle_ptr).?.last_error != null);

    try std.testing.expectEqual(outer.sink, ctx.obligation_sink.?);
    try std.testing.expectEqual(type_frames, ctx.type_registry_frames.items.len);
    try std.testing.expectEqual(dispatch_frames, ctx.dispatch_frames.items.len);
    try std.testing.expectEqual(local_frames, ctx.local_frames.items.len);
    try std.testing.expectEqual(ONEZ_ERR_ISOLATION_UNDERFLOW, onez_isolation_end(handle_ptr));
}

test "isolation outside a load opens no sink and keeps its checks eager" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const ctx = castHandle(handle_ptr).?.ctx;

    const setup = "showable: protocol{ show: } ; show: generic ( v -- s ) [ drop \"\" ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, setup, setup.len));

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_begin(handle_ptr));
    try std.testing.expect(ctx.obligation_sink == null);

    const code = "thing: virtual{ fixnum } ; thing: showable assert-satisfies";
    try std.testing.expect(onez_eval(handle_ptr, code, code.len) != ONEZ_OK);

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_end(handle_ptr));
}

test "isolation nests" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_begin(handle_ptr));
    try std.testing.expectEqual(ONEZ_OK, onez_isolation_begin(handle_ptr));
    try std.testing.expectEqual(ONEZ_OK, onez_isolation_end(handle_ptr));
    try std.testing.expectEqual(ONEZ_OK, onez_isolation_end(handle_ptr));
    try std.testing.expectEqual(ONEZ_ERR_ISOLATION_UNDERFLOW, onez_isolation_end(handle_ptr));
}

// =============================================================================
// Eval Modes: Static analysis
// =============================================================================

test "check with null handle returns NULL_HANDLE" {
    const src = "";
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_check(null, src, src.len));
}

test "check on clean code returns OK with zero diagnostics" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-clean";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const src = "dbl: ( n -- n ) [ 2 * ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));
    try std.testing.expectEqual(@as(usize, 0), onez_diag_count(handle_ptr));
}

test "check on arity-mismatched definition reports error diagnostic" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-arity";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    // Declared to leave one value on the stack but leaves none.
    const src = "bad: ( -- n ) [ ] ;";
    try std.testing.expectEqual(@as(c_int, 1), onez_check(handle_ptr, src, src.len));

    try std.testing.expect(onez_diag_count(handle_ptr) > 0);
    try std.testing.expectEqual(@as(c_int, ONEZ_DIAG_ERROR), onez_diag_severity(handle_ptr, 0));
}

test "check diagnostic accessors return expected fields" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-accessors";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const src = "bad: ( -- n ) [ ] ;";
    try std.testing.expectEqual(@as(c_int, 1), onez_check(handle_ptr, src, src.len));
    try std.testing.expect(onez_diag_count(handle_ptr) > 0);

    try std.testing.expect(onez_diag_message(handle_ptr, 0) != null);
    try std.testing.expect(onez_diag_word(handle_ptr, 0) != null);

    const source_ptr = onez_diag_source(handle_ptr, 0);
    try std.testing.expect(source_ptr != null);
    const source_slice = std.mem.span(source_ptr.?);
    try std.testing.expectEqualStrings(tag, source_slice);

    try std.testing.expect(onez_diag_line(handle_ptr, 0) > 0);
}

test "check honors type-check warning pragma" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-warning";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const src =
        "pragma{ type-check: \"warning\" }\n" ++
        "pragma{ suppress-undeclared: t }\n" ++
        "typed-add: ( n: fixnum -- m ) [ 1 + ] ;\n" ++
        "bad-caller: ( -- ) [ \"hello\" typed-add drop ] ;\n";

    // Warning-only: return code is OK.
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));

    const count = onez_diag_count(handle_ptr);
    try std.testing.expect(count > 0);

    var saw_warning = false;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (onez_diag_severity(handle_ptr, i) == ONEZ_DIAG_WARNING) saw_warning = true;
    }
    try std.testing.expect(saw_warning);
}

test "check clears prior diagnostics on repeated call" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-repeat";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const bad_src = "bad: ( -- n ) [ ] ;";
    try std.testing.expectEqual(@as(c_int, 1), onez_check(handle_ptr, bad_src, bad_src.len));
    try std.testing.expect(onez_diag_count(handle_ptr) > 0);

    // Use a fresh source name so the second check only analyzes the clean word.
    const tag2 = "check-repeat-clean";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag2, tag2.len));

    const good_src = "good: ( n -- n ) [ 1 + ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, good_src, good_src.len));
    try std.testing.expectEqual(@as(usize, 0), onez_diag_count(handle_ptr));
}

test "check out-of-range accessors return documented fallbacks" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-oor";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    // Start from a clean state; diagnostics list is empty.
    try std.testing.expectEqual(@as(usize, 0), onez_diag_count(handle_ptr));

    try std.testing.expectEqual(@as(c_int, -1), onez_diag_severity(handle_ptr, 0));
    try std.testing.expectEqual(@as(?[*:0]const u8, null), onez_diag_message(handle_ptr, 0));
    try std.testing.expectEqual(@as(?[*:0]const u8, null), onez_diag_source(handle_ptr, 0));
    try std.testing.expectEqual(@as(?[*:0]const u8, null), onez_diag_word(handle_ptr, 0));
    try std.testing.expectEqual(@as(usize, 0), onez_diag_line(handle_ptr, 0));
}

test "check accessors with null handle return fallbacks" {
    try std.testing.expectEqual(@as(usize, 0), onez_diag_count(null));
    try std.testing.expectEqual(@as(c_int, -1), onez_diag_severity(null, 0));
    try std.testing.expectEqual(@as(?[*:0]const u8, null), onez_diag_message(null, 0));
    try std.testing.expectEqual(@as(?[*:0]const u8, null), onez_diag_source(null, 0));
    try std.testing.expectEqual(@as(?[*:0]const u8, null), onez_diag_word(null, 0));
    try std.testing.expectEqual(@as(usize, 0), onez_diag_line(null, 0));
}

test "check with parse error reports via last_error, not diagnostics" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-parse-error";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    // Mismatched bracket -- the parser should reject this.
    const src = "oops: ( -- ) [ [ ] ;";
    try std.testing.expectEqual(@as(c_int, 1), onez_check(handle_ptr, src, src.len));

    try std.testing.expect(onez_last_error(handle_ptr) != null);
    try std.testing.expectEqual(@as(usize, 0), onez_diag_count(handle_ptr));
}

test "check diagnostics survive intervening eval" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-survives";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const src = "bad: ( -- n ) [ ] ;";
    try std.testing.expectEqual(@as(c_int, 1), onez_check(handle_ptr, src, src.len));

    const count_before = onez_diag_count(handle_ptr);
    try std.testing.expect(count_before > 0);

    // Snapshot message pointer and content before the eval.
    const msg_before_ptr = onez_diag_message(handle_ptr, 0);
    try std.testing.expect(msg_before_ptr != null);
    const msg_before_copy = try std.testing.allocator.dupe(u8, std.mem.span(msg_before_ptr.?));
    defer std.testing.allocator.free(msg_before_copy);

    // onez_eval does not clear the diagnostics list.
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "1 2 +", 5));

    try std.testing.expectEqual(count_before, onez_diag_count(handle_ptr));
    const msg_after_ptr = onez_diag_message(handle_ptr, 0);
    try std.testing.expect(msg_after_ptr != null);
    try std.testing.expectEqualStrings(msg_before_copy, std.mem.span(msg_after_ptr.?));

    // Drain the stack so deinit sees a clean slate.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
}

test "check analyzes past a native shadow and leaves the native in place" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-shadow-native";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const src = "+: ( a b -- c ) [ 2drop 42 ] ;\nbad: ( -- n ) [ ] ;";
    try std.testing.expectEqual(@as(c_int, 1), onez_check(handle_ptr, src, src.len));

    // The failure is the diagnostic on `bad`, not a collision raised from `;`.
    try std.testing.expect(onez_last_error(handle_ptr) == null);
    try std.testing.expectEqual(@as(usize, 1), onez_diag_count(handle_ptr));
    try std.testing.expectEqualStrings("bad", std.mem.span(onez_diag_word(handle_ptr, 0).?));

    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, "1 2 +", 5));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 3), out);
}

test "check redefines a prelude const and a prelude word at another arity without a collision" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-redefine-prelude";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const src = "fixnum: ( -- n ) [ 1 ] ;\nnip: ( a -- a ) [ ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));
    try std.testing.expectEqual(@as(usize, 0), onez_diag_count(handle_ptr));

    const use = "1 2 nip";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, use, use.len));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 2), out);
    try std.testing.expect(onez_pop_int(handle_ptr, &out) != ONEZ_OK);
}

test "check still rejects an arity-mismatched redefinition within the checked source" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-redefine-within";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const src = "foo: ( -- ) [ ] ;\nfoo: ( a -- ) [ drop ] ;";
    try std.testing.expectEqual(@as(c_int, 1), onez_check(handle_ptr, src, src.len));
    try std.testing.expect(onez_last_error(handle_ptr) != null);
}

test "check leaves no checked word callable afterwards" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-transient";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const src = "dbl: ( n -- n ) [ 2 * ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));

    const use = "3 dbl";
    try std.testing.expect(onez_eval(handle_ptr, use, use.len) != ONEZ_OK);
}

test "check analyzes past a native shadow on a handle with an entry frame" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);
    try std.testing.expectEqual(ONEZ_OK, onez_push_entry_frame(handle_ptr));

    const tag = "check-entry-frame";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const src = "+: ( a b -- c ) [ 2drop 42 ] ;\nnip: ( x y -- y ) [ swap drop ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));
    try std.testing.expect(onez_last_error(handle_ptr) == null);
}

test "check leaves the method arms the checked source wrote off the handle" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-method-arm";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    // The first arm shadows the prelude's, and the second fills a key nothing held.
    const src = "#in?: method{ array any } [ 2drop f ] ;\n#in?: method{ fixnum any } [ 2drop t ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));

    var found = false;
    const probe = "{ 1 2 } 1 #in?";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, probe, probe.len));
    try std.testing.expectEqual(ONEZ_OK, onez_pop_bool(handle_ptr, &found));
    try std.testing.expect(found);

    const unfilled = "5 1 #in?";
    try std.testing.expect(onez_eval(handle_ptr, unfilled, unfilled.len) != ONEZ_OK);
}

test "check leaves no type the checked source registered" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-type";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const src = "checked-wrapper: virtual{ fixnum } ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));

    const use = "1 make-checked-wrapper";
    try std.testing.expect(onez_eval(handle_ptr, use, use.len) != ONEZ_OK);

    const type_probe = "checked-wrapper";
    try std.testing.expect(onez_eval(handle_ptr, type_probe, type_probe.len) != ONEZ_OK);
}

test "check analyzes only the words the checked source defines" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-own-words";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    // The host defines a word under the same source name that would fail analysis.
    const host = "host-bad: ( -- n ) [ ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, host, host.len));

    const src = "good: ( n -- n ) [ 1 + ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));
    try std.testing.expectEqual(@as(usize, 0), onez_diag_count(handle_ptr));
}

test "check reads a word the host defined" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-host-word";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const host = "host-inc: ( n -- n ) [ 1 + ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, host, host.len));

    const src = "use-inc: ( n -- n ) [ host-inc ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));
    try std.testing.expectEqual(@as(usize, 0), onez_diag_count(handle_ptr));
}

test "check reuses a module the host loaded and sees its types" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const name = "time";
    try std.testing.expectEqual(ONEZ_OK, onez_use_module(handle_ptr, name.ptr, name.len));

    const tag = "check-host-module";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const src = "wait-for: ( d: duration -- d ) [ ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));
    try std.testing.expectEqual(@as(usize, 0), onez_diag_count(handle_ptr));

    // The host's module is still the one it loaded.
    const use = "5 make-duration";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, use, use.len));
}

test "check failure keeps the error details on the handle" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-error-details";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const src = "foo: ( -- ) [ ] ;\nfoo: ( a -- ) [ drop ] ;";
    try std.testing.expectEqual(@as(c_int, 1), onez_check(handle_ptr, src, src.len));

    const message = onez_last_error(handle_ptr) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.span(message).len > 0);

    // Every row the handle holds is a copy that outlives the torn-down child.
    const handle = castHandle(handle_ptr).?;
    for (handle.ctx.error_details.items) |row| {
        try std.testing.expect(row.error_type.len > 0);
        try std.testing.expect(row.message.len > 0);
    }

    onez_print_error(handle_ptr);
    try std.testing.expectEqual(@as(usize, 0), handle.ctx.error_details.items.len);
}

var probed_child_cache_count: ?usize = null;

fn probeChildCache(child: *Context) void {
    probed_child_cache_count = child.module_cache_value.map.count();
}

/// Read `host-box` back through the handle, the way a host would observe its own state.
fn hostBoxLength(handle_ptr: ?*anyopaque) !i64 {
    const probe = "host-box #len";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, probe, probe.len));
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    return out;
}

test "check reuses the host's module without loading it again" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const name = "time";
    try std.testing.expectEqual(ONEZ_OK, onez_use_module(handle_ptr, name.ptr, name.len));

    const tag = "check-module-reuse";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    probed_child_cache_count = null;
    check_probe = probeChildCache;
    defer check_probe = null;

    const src = "use \"time\" ;\nwait-for: ( d: duration -- d ) [ ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));
    try std.testing.expectEqual(@as(?usize, 0), probed_child_cache_count);
}

test "check sees words, types, and arms the host defined inside an isolation frame" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-isolated-host";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const generic = "iso-gen: generic ( a -- b ) [ ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, generic, generic.len));

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_begin(handle_ptr));
    const word = "iso-inc: ( n -- n ) [ 1 + ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, word, word.len));
    const ty = "iso-wrapper: virtual{ fixnum } ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, ty, ty.len));
    const arm = "iso-gen: method{ fixnum } [ 1 + ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, arm, arm.len));

    const src =
        "call-word: ( n -- n ) [ iso-inc ] ;\n" ++
        "take-type: ( w: iso-wrapper -- w ) [ ] ;\n" ++
        "call-arm: ( n: fixnum -- n ) [ iso-gen ] ;\n";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));
    try std.testing.expectEqual(@as(usize, 0), onez_diag_count(handle_ptr));
    try std.testing.expect(onez_last_error(handle_ptr) == null);

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_end(handle_ptr));
}

test "check sees words from nested isolation frames" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-nested-isolation";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_begin(handle_ptr));
    const outer = "outer-inc: ( n -- n ) [ 1 + ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, outer, outer.len));

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_begin(handle_ptr));
    const inner = "inner-inc: ( n -- n ) [ 2 + ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, inner, inner.len));

    // The one diagnostic is the unknown word. The host's two words are found.
    const src = "both: ( n -- n ) [ outer-inc inner-inc nonexistent-zzz ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));
    try std.testing.expectEqual(@as(usize, 1), onez_diag_count(handle_ptr));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(onez_diag_message(handle_ptr, 0).?), "nonexistent-zzz") != null);

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_end(handle_ptr));
    try std.testing.expectEqual(ONEZ_OK, onez_isolation_end(handle_ptr));
}

test "check does not analyze a host word defined inside an isolation frame under the same source" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const path = "/private/tmp/claude-501/capi_check_isolated_same_source.1z";
    const file = std.fs.cwd().createFile(path, .{}) catch return;
    defer std.fs.cwd().deleteFile(path) catch {};
    file.writeAll("iso-bad: ( n -- ) [ 1 + ] ;\n") catch return;
    file.close();

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_begin(handle_ptr));
    try std.testing.expectEqual(ONEZ_OK, onez_eval_file(handle_ptr, path));
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, path.ptr, path.len));

    const clean = "clean: ( n -- n ) [ ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, clean, clean.len));
    try std.testing.expectEqual(@as(usize, 0), onez_diag_count(handle_ptr));

    const own_bad = "own-bad: ( n -- ) [ 1 + ] ;";
    try std.testing.expectEqual(@as(c_int, 1), onez_check(handle_ptr, own_bad, own_bad.len));
    try std.testing.expectEqual(@as(usize, 1), onez_diag_count(handle_ptr));

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_end(handle_ptr));
}

test "check leaves the handle's frame indices as it found them" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const handle = castHandle(handle_ptr).?;
    const ctx = handle.ctx;

    const tag = "check-indices";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));
    try std.testing.expectEqual(ONEZ_OK, onez_isolation_begin(handle_ptr));

    const floor = ctx.durable_frame_floor;
    const import_index = ctx.import_frame_index;
    const frames = ctx.local_frames.items.len;

    const good = "ok-word: ( n -- n ) [ ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, good, good.len));
    try std.testing.expectEqual(floor, ctx.durable_frame_floor);
    try std.testing.expectEqual(import_index, ctx.import_frame_index);
    try std.testing.expectEqual(frames, ctx.local_frames.items.len);

    const failing = "foo: ( -- ) [ ] ;\nfoo: ( a -- ) [ drop ] ;";
    try std.testing.expectEqual(@as(c_int, 1), onez_check(handle_ptr, failing, failing.len));
    try std.testing.expectEqual(floor, ctx.durable_frame_floor);
    try std.testing.expectEqual(import_index, ctx.import_frame_index);
    try std.testing.expectEqual(frames, ctx.local_frames.items.len);

    try std.testing.expectEqual(ONEZ_OK, onez_isolation_end(handle_ptr));
}

test "check runs a binding statement on its own container and reads its own write back" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-own-write";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    // A binding statement runs its value expression. The last one fails unless `grow` took effect.
    const src =
        "own: V{ 1 } ;\n" ++
        "grow: own 5 #push! ;\n" ++
        "verify: own #len 2 = [ 0 ] [ 1 0 / ] if ;\n";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));
    try std.testing.expect(onez_last_error(handle_ptr) == null);

    // The same check fails when the length is wrong, so the pass above is not vacuous.
    const wrong =
        "own: V{ 1 } ;\n" ++
        "grow: own 5 #push! ;\n" ++
        "verify: own #len 3 = [ 0 ] [ 1 0 / ] if ;\n";
    try std.testing.expectEqual(@as(c_int, 1), onez_check(handle_ptr, wrong, wrong.len));
}

test "check cannot change a container the host owns through a binding statement" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-binding-write";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const host = "host-box: V{ 1 } ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, host, host.len));
    try std.testing.expectEqual(@as(i64, 1), try hostBoxLength(handle_ptr));

    const src = "touch: host-box 99 #push! ;\nverify: host-box #len 2 = [ 0 ] [ 1 0 / ] if ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));
    try std.testing.expectEqual(@as(i64, 1), try hostBoxLength(handle_ptr));
}

test "check cannot change a host container through a host word a binding calls" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-word-write";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const host = "host-box: V{ 1 } ;\nhost-bump: ( -- ) [ host-box 99 #push! drop ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, host, host.len));

    const src = "touch: host-bump 1 ;\nverify: host-box #len 2 = [ 0 ] [ 1 0 / ] if ;";
    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src, src.len));
    try std.testing.expectEqual(@as(i64, 1), try hostBoxLength(handle_ptr));
}

test "check cannot change a host container through a module body it loads" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    const tag = "check-module-write";
    try std.testing.expectEqual(ONEZ_OK, onez_set_source(handle_ptr, tag, tag.len));

    const host = "host-box: V{ 1 } ;\nhost-bump: ( -- ) [ host-box 99 #push! drop ] ;";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, host, host.len));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try stageModuleFile(tmp.dir, "writer.1z", "touched: host-bump 1 ;\n");
    defer std.testing.allocator.free(path);

    const src = try std.fmt.allocPrint(std.testing.allocator, "\"{s}\" load reexport", .{path});
    defer std.testing.allocator.free(src);

    try std.testing.expectEqual(ONEZ_OK, onez_check(handle_ptr, src.ptr, src.len));
    try std.testing.expectEqual(@as(i64, 1), try hostBoxLength(handle_ptr));
}

// =========================================================================
// Debugger tests
// =========================================================================

test "debug stepping APIs return DEBUGGER_NOT_ACTIVE before enable" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_ERR_DEBUGGER_NOT_ACTIVE, onez_debug_step_into(handle_ptr));
    try std.testing.expectEqual(ONEZ_ERR_DEBUGGER_NOT_ACTIVE, onez_debug_step_over(handle_ptr));
    try std.testing.expectEqual(ONEZ_ERR_DEBUGGER_NOT_ACTIVE, onez_debug_step_finish(handle_ptr));
    try std.testing.expectEqual(ONEZ_ERR_DEBUGGER_NOT_ACTIVE, onez_debug_continue(handle_ptr));
    try std.testing.expectEqual(ONEZ_ERR_DEBUGGER_NOT_ACTIVE, onez_debug_disable(handle_ptr));
}

test "debug enable and disable lifecycle" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_step_into(handle_ptr));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_disable(handle_ptr));

    // After disable, stepping fails again.
    try std.testing.expectEqual(ONEZ_ERR_DEBUGGER_NOT_ACTIVE, onez_debug_step_into(handle_ptr));

    // Re-enable works -- the debugger instance is preserved.
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_step_into(handle_ptr));
}

test "debug null handle returns NULL_HANDLE" {
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_debug_enable(null));
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_debug_disable(null));
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_debug_step_into(null));
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_debug_step_over(null));
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_debug_step_finish(null));
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_debug_continue(null));
    try std.testing.expectEqual(ONEZ_ERR_NULL_HANDLE, onez_debug_set_callback(null, null, null));
}

var test_debug_event_count: usize = 0;
var test_debug_last_event: c_int = -1;
var test_debug_seen_handle: ?*anyopaque = null;

fn resetDebugTestState() void {
    test_debug_event_count = 0;
    test_debug_last_event = -1;
    test_debug_seen_handle = null;
}

fn debugTestCallback(event: c_int, handle: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    test_debug_event_count += 1;
    test_debug_last_event = event;
    test_debug_seen_handle = handle;

    // On pause, set continue so execution doesn't stay in step_into forever.
    if (event == ONEZ_EVENT_PAUSED) {
        _ = onez_debug_continue(handle);
    }
}

test "debug callback fires during eval" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    resetDebugTestState();

    try std.testing.expectEqual(ONEZ_OK, onez_debug_set_callback(handle_ptr, &debugTestCallback, null));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    // step_into is the default mode, so the first instruction will pause.
    const src = "1 2 +";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src, src.len));

    // The callback should have been invoked at least once with a paused event.
    try std.testing.expect(test_debug_event_count > 0);
    try std.testing.expectEqual(handle_ptr, test_debug_seen_handle);

    // Drain the stack.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 3), out);
}

var test_debug_step_into_pauses: usize = 0;

fn debugStepIntoCallback(event: c_int, handle: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (event == ONEZ_EVENT_PAUSED) {
        test_debug_step_into_pauses += 1;
        // Keep stepping into so we pause on every instruction.
        _ = onez_debug_step_into(handle);
    }
}

test "debug step_into pauses on every instruction" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    test_debug_step_into_pauses = 0;

    try std.testing.expectEqual(ONEZ_OK, onez_debug_set_callback(handle_ptr, &debugStepIntoCallback, null));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    // "1 2 +" has 3 instructions (push 1, push 2, call +).
    const src = "1 2 +";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src, src.len));

    // Should pause at least 3 times (one per instruction in the top-level quotation).
    try std.testing.expect(test_debug_step_into_pauses >= 3);

    // Drain the stack.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
}

test "debug set_callback before enable wires up on enable" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    resetDebugTestState();

    // Set callback BEFORE enable.
    try std.testing.expectEqual(ONEZ_OK, onez_debug_set_callback(handle_ptr, &debugTestCallback, null));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    const src = "1";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src, src.len));

    try std.testing.expect(test_debug_event_count > 0);

    // Drain.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
}

test "debug re-enable after disable preserves callback" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    resetDebugTestState();

    try std.testing.expectEqual(ONEZ_OK, onez_debug_set_callback(handle_ptr, &debugTestCallback, null));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_disable(handle_ptr));

    // Re-enable.
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    const src = "1";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src, src.len));

    try std.testing.expect(test_debug_event_count > 0);

    // Drain.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
}

// Event sequence tracking for event-order tests.
const max_tracked_events = 64;
var tracked_events: [max_tracked_events]c_int = undefined;
var tracked_event_count: usize = 0;

fn resetTrackedEvents() void {
    tracked_event_count = 0;
}

fn trackingCallback(event: c_int, handle: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (tracked_event_count < max_tracked_events) {
        tracked_events[tracked_event_count] = event;
        tracked_event_count += 1;
    }
    // Continue on pause so execution proceeds.
    if (event == ONEZ_EVENT_PAUSED) {
        _ = onez_debug_continue(handle);
    }
}

test "debug callback receives RESUMED after PAUSED" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    resetTrackedEvents();

    try std.testing.expectEqual(ONEZ_OK, onez_debug_set_callback(handle_ptr, &trackingCallback, null));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    const src = "1";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src, src.len));

    // Should have at least PAUSED, RESUMED, STEP_COMPLETED.
    try std.testing.expect(tracked_event_count >= 3);

    // Find the first PAUSED and verify RESUMED follows it.
    var found_paused = false;
    for (0..tracked_event_count - 1) |i| {
        if (tracked_events[i] == ONEZ_EVENT_PAUSED) {
            found_paused = true;
            try std.testing.expectEqual(ONEZ_EVENT_RESUMED, tracked_events[i + 1]);
            break;
        }
    }
    try std.testing.expect(found_paused);

    // Drain.
    var out_val: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out_val));
}

test "debug callback receives STEP_COMPLETED" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    resetTrackedEvents();

    try std.testing.expectEqual(ONEZ_OK, onez_debug_set_callback(handle_ptr, &trackingCallback, null));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    const src = "1 2 +";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src, src.len));

    // Verify STEP_COMPLETED appears in the event stream.
    var found_step_completed = false;
    for (0..tracked_event_count) |i| {
        if (tracked_events[i] == ONEZ_EVENT_STEP_COMPLETED) {
            found_step_completed = true;
            break;
        }
    }
    try std.testing.expect(found_step_completed);

    // Verify event triplet pattern: PAUSED -> RESUMED -> STEP_COMPLETED.
    var found_triplet = false;
    if (tracked_event_count >= 3) {
        for (0..tracked_event_count - 2) |i| {
            if (tracked_events[i] == ONEZ_EVENT_PAUSED and
                tracked_events[i + 1] == ONEZ_EVENT_RESUMED and
                tracked_events[i + 2] == ONEZ_EVENT_STEP_COMPLETED)
            {
                found_triplet = true;
                break;
            }
        }
    }
    try std.testing.expect(found_triplet);

    // Drain.
    var out_val: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out_val));
}

// =========================================================================
// Breakpoint tests
// =========================================================================

// Callback that tracks BREAKPOINT_HIT events and continues.
var bp_hit_count: usize = 0;

fn resetBpTestState() void {
    bp_hit_count = 0;
    resetTrackedEvents();
}

fn bpTrackingCallback(event: c_int, handle: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (event == ONEZ_EVENT_BREAKPOINT_HIT) {
        bp_hit_count += 1;
    }
    if (tracked_event_count < max_tracked_events) {
        tracked_events[tracked_event_count] = event;
        tracked_event_count += 1;
    }
    if (event == ONEZ_EVENT_PAUSED) {
        _ = onez_debug_continue(handle);
    }
}

test "breakpoint APIs return DEBUGGER_NOT_ACTIVE before enable" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    // add functions return 0 when debugger is not active.
    try std.testing.expectEqual(@as(u32, 0), onez_breakpoint_add_word(handle_ptr, "+"));
    const f = "test.1z";
    try std.testing.expectEqual(@as(u32, 0), onez_breakpoint_add_source(handle_ptr, f, f.len, 1));
    try std.testing.expectEqual(@as(u32, 0), onez_breakpoint_add_conditional(handle_ptr, "+", "t"));

    // Management functions return error code.
    try std.testing.expectEqual(ONEZ_ERR_DEBUGGER_NOT_ACTIVE, onez_breakpoint_enable(handle_ptr, 1));
    try std.testing.expectEqual(ONEZ_ERR_DEBUGGER_NOT_ACTIVE, onez_breakpoint_disable(handle_ptr, 1));
    try std.testing.expectEqual(ONEZ_ERR_DEBUGGER_NOT_ACTIVE, onez_breakpoint_delete(handle_ptr, 1));
}

test "breakpoint enable/disable/delete lifecycle" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    const id = onez_breakpoint_add_word(handle_ptr, "dup");
    try std.testing.expect(id >= 1);

    try std.testing.expectEqual(ONEZ_OK, onez_breakpoint_disable(handle_ptr, id));
    try std.testing.expectEqual(ONEZ_OK, onez_breakpoint_enable(handle_ptr, id));
    try std.testing.expectEqual(ONEZ_OK, onez_breakpoint_delete(handle_ptr, id));

    // Second delete fails: breakpoint no longer exists.
    try std.testing.expectEqual(ONEZ_ERR_BREAKPOINT_NOT_FOUND, onez_breakpoint_delete(handle_ptr, id));

    // Enable/disable also fail for deleted breakpoint.
    try std.testing.expectEqual(ONEZ_ERR_BREAKPOINT_NOT_FOUND, onez_breakpoint_enable(handle_ptr, id));
    try std.testing.expectEqual(ONEZ_ERR_BREAKPOINT_NOT_FOUND, onez_breakpoint_disable(handle_ptr, id));
}

test "breakpoint add_word triggers BREAKPOINT_HIT on matching word" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    resetBpTestState();

    try std.testing.expectEqual(ONEZ_OK, onez_debug_set_callback(handle_ptr, &bpTrackingCallback, null));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    const id = onez_breakpoint_add_word(handle_ptr, "+");
    try std.testing.expect(id >= 1);

    // Set continue mode so we don't pause on every instruction before
    // hitting the breakpoint.
    try std.testing.expectEqual(ONEZ_OK, onez_debug_continue(handle_ptr));

    const src = "1 2 +";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src, src.len));

    // The "+" word should have triggered BREAKPOINT_HIT.
    try std.testing.expect(bp_hit_count >= 1);

    // Verify BREAKPOINT_HIT appears in the event stream.
    var found = false;
    for (0..tracked_event_count) |i| {
        if (tracked_events[i] == ONEZ_EVENT_BREAKPOINT_HIT) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);

    // Drain.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
}

test "breakpoint persists across disable/enable cycle" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    resetBpTestState();

    try std.testing.expectEqual(ONEZ_OK, onez_debug_set_callback(handle_ptr, &bpTrackingCallback, null));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    const id = onez_breakpoint_add_word(handle_ptr, "+");
    try std.testing.expect(id >= 1);

    // Disable and re-enable the debugger.
    try std.testing.expectEqual(ONEZ_OK, onez_debug_disable(handle_ptr));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    // Set continue so we run to the breakpoint.
    try std.testing.expectEqual(ONEZ_OK, onez_debug_continue(handle_ptr));

    const src = "1 2 +";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src, src.len));

    // Breakpoint should still fire after re-enable.
    try std.testing.expect(bp_hit_count >= 1);

    // Drain.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
}

test "breakpoint add_source triggers at file and line" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    resetBpTestState();

    try std.testing.expectEqual(ONEZ_OK, onez_debug_set_callback(handle_ptr, &bpTrackingCallback, null));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    // Source breakpoints match on ctx.current_source and instruction line.
    // onez_eval sets current_source to "<eval>".
    const source = "<eval>";
    const id = onez_breakpoint_add_source(handle_ptr, source, source.len, 1);
    try std.testing.expect(id >= 1);

    // Set continue so we run to the breakpoint.
    try std.testing.expectEqual(ONEZ_OK, onez_debug_continue(handle_ptr));

    const src = "1 2 +";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src, src.len));

    try std.testing.expect(bp_hit_count >= 1);

    // Drain.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
}

test "breakpoint add_conditional triggers when condition is true" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    resetBpTestState();

    try std.testing.expectEqual(ONEZ_OK, onez_debug_set_callback(handle_ptr, &bpTrackingCallback, null));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    // Break on "+" only when top of stack is > 2.
    const id = onez_breakpoint_add_conditional(handle_ptr, "+", "dup 2 >");
    try std.testing.expect(id >= 1);

    // Set continue so we run to the breakpoint.
    try std.testing.expectEqual(ONEZ_OK, onez_debug_continue(handle_ptr));

    // "1 2 +" -- top of stack when "+" executes is 2, not > 2, so no hit.
    const src1 = "1 2 +";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src1, src1.len));
    try std.testing.expectEqual(@as(usize, 0), bp_hit_count);

    // Drain result of first eval.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));

    // "1 3 +" -- top of stack when "+" executes is 3, which is > 2.
    try std.testing.expectEqual(ONEZ_OK, onez_debug_continue(handle_ptr));
    const src2 = "1 3 +";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src2, src2.len));
    try std.testing.expect(bp_hit_count >= 1);

    // Drain.
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
}

// =========================================================================
// Debug state inspection tests
// =========================================================================

var test_inspect_current_word: ?[*:0]const u8 = null;
var test_inspect_frame_count: usize = 0;
var test_inspect_handle: ?*anyopaque = null;

fn inspectCurrentWordCallback(event: c_int, handle: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (event == ONEZ_EVENT_PAUSED) {
        // The first pauses are at top-level instructions where the call stack
        // is empty and current_word is null. Keep stepping until execution is
        // inside a word, then capture and let it finish.
        if (onez_debug_current_word(handle)) |word| {
            test_inspect_current_word = word;
            test_inspect_frame_count = onez_debug_frame_count(handle);
            test_inspect_handle = handle;
            _ = onez_debug_continue(handle);
        } else {
            _ = onez_debug_step_into(handle);
        }
    }
}

test "debug current_word returns word name during callback" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    test_inspect_current_word = null;
    test_inspect_frame_count = 0;

    try std.testing.expectEqual(ONEZ_OK, onez_debug_set_callback(handle_ptr, &inspectCurrentWordCallback, null));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    // Define a word "my-add" and call it. When the debugger pauses inside
    // "my-add", current_word should return "my-add". The trailing "dup drop"
    // keeps the my-add call out of tail position so tail-call optimization does
    // not elide its frame; the result (3) is preserved.
    const src = "my-add: [ + ] ; 1 2 my-add dup drop";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src, src.len));

    // The callback should have captured a non-null word name.
    try std.testing.expect(test_inspect_current_word != null);

    // Drain.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 3), out);
}

var test_inspect_source_file: ?[*:0]const u8 = null;
var test_inspect_source_line: c_uint = 0;
var test_inspect_source_col: c_uint = 0;
var test_inspect_source_rc: c_int = -1;

fn inspectSourceCallback(event: c_int, handle: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (event == ONEZ_EVENT_PAUSED) {
        // current_source needs a frame on the call stack; the first top-level
        // pauses have none. Step until execution is inside a word, then read.
        if (onez_debug_frame_count(handle) > 0) {
            test_inspect_source_rc = onez_debug_current_source(handle, &test_inspect_source_file, &test_inspect_source_line, &test_inspect_source_col);
            _ = onez_debug_continue(handle);
        } else {
            _ = onez_debug_step_into(handle);
        }
    }
}

test "debug current_source returns source info during callback" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    test_inspect_source_file = null;
    test_inspect_source_line = 0;
    test_inspect_source_col = 0;
    test_inspect_source_rc = -1;

    try std.testing.expectEqual(ONEZ_OK, onez_debug_set_callback(handle_ptr, &inspectSourceCallback, null));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    // "dup drop" keeps the my-word call out of tail position so its frame is
    // not elided by tail-call optimization, leaving source info to inspect.
    const src = "my-word: [ 42 ] ; my-word dup drop";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src, src.len));

    // current_source should have returned OK at some point during execution.
    try std.testing.expectEqual(ONEZ_OK, test_inspect_source_rc);
    try std.testing.expect(test_inspect_source_file != null);

    // Drain.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
}

var test_inspect_frame_words: [8]?[*:0]const u8 = .{null} ** 8;
var test_inspect_frame_total: usize = 0;

fn inspectFrameCallback(event: c_int, handle: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (event == ONEZ_EVENT_PAUSED) {
        const count = onez_debug_frame_count(handle);
        if (count >= 2) {
            // We're inside a nested call; capture frame info.
            test_inspect_frame_total = count;
            const n = @min(count, 8);
            for (0..n) |i| {
                test_inspect_frame_words[i] = onez_debug_frame_word(handle, i);
            }
            _ = onez_debug_continue(handle);
        } else {
            // Keep stepping until we get a deeper call stack.
            _ = onez_debug_step_into(handle);
        }
    }
}

test "debug frame_count and frame accessors" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    test_inspect_frame_total = 0;
    test_inspect_frame_words = .{null} ** 8;

    try std.testing.expectEqual(ONEZ_OK, onez_debug_set_callback(handle_ptr, &inspectFrameCallback, null));
    try std.testing.expectEqual(ONEZ_OK, onez_debug_enable(handle_ptr));

    // Define nested words so we get a multi-frame call stack. Both calls are
    // kept out of tail position so tail-call optimization does not elide their
    // frames: `inner` is followed by `1 +` inside `outer`, and the top-level
    // `outer` call is followed by `dup drop`. Otherwise the call stack never
    // reaches two frames.
    const src = "inner: [ 42 ] ; outer: [ inner 1 + ] ; outer dup drop";
    try std.testing.expectEqual(ONEZ_OK, onez_eval(handle_ptr, src, src.len));

    // We should have seen at least 2 frames (outer calling inner).
    try std.testing.expect(test_inspect_frame_total >= 2);
    // Frame 0 (innermost) should be non-null.
    try std.testing.expect(test_inspect_frame_words[0] != null);

    // Also test out-of-range returns null.
    try std.testing.expectEqual(@as(?[*:0]const u8, null), onez_debug_frame_word(handle_ptr, 9999));

    // frame_line and frame_column should return -1 for out-of-range.
    try std.testing.expectEqual(@as(c_int, -1), onez_debug_frame_line(handle_ptr, 9999));
    try std.testing.expectEqual(@as(c_int, -1), onez_debug_frame_column(handle_ptr, 9999));

    // Drain.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
}

test "stack_peek reads without popping" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    // Push two values.
    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 10));
    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 20));

    // Peek at top (index 0).
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_stack_peek(handle_ptr, 0, &val_handle));
    try std.testing.expect(val_handle != null);
    try std.testing.expectEqual(ONEZ_TYPE_FIXNUM, onez_value_type(val_handle));

    // Stack depth should still be 2.
    try std.testing.expectEqual(@as(usize, 2), onez_stack_depth(handle_ptr));

    // Peek at index 1 (second from top).
    var val_handle2: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_OK, onez_stack_peek(handle_ptr, 1, &val_handle2));
    try std.testing.expect(val_handle2 != null);

    // Stack depth unchanged.
    try std.testing.expectEqual(@as(usize, 2), onez_stack_depth(handle_ptr));

    // Drain.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 20), out);
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
    try std.testing.expectEqual(@as(i64, 10), out);
}

test "stack_peek out of range returns error" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    // Empty stack -- peek should fail.
    var val_handle: ?*anyopaque = null;
    try std.testing.expectEqual(ONEZ_ERR_INDEX_OUT_OF_RANGE, onez_stack_peek(handle_ptr, 0, &val_handle));

    // Push one value, peek at index 1 should fail.
    try std.testing.expectEqual(ONEZ_OK, onez_push_int(handle_ptr, 42));
    try std.testing.expectEqual(ONEZ_ERR_INDEX_OUT_OF_RANGE, onez_stack_peek(handle_ptr, 1, &val_handle));

    // Peek at index 0 should succeed.
    try std.testing.expectEqual(ONEZ_OK, onez_stack_peek(handle_ptr, 0, &val_handle));

    // Drain.
    var out: i64 = 0;
    try std.testing.expectEqual(ONEZ_OK, onez_pop_int(handle_ptr, &out));
}

test "debug inspection APIs return defaults before enable" {
    const handle_ptr = onez_init();
    try std.testing.expect(handle_ptr != null);
    defer onez_deinit(handle_ptr);

    // current_word returns null when debugger not active.
    try std.testing.expectEqual(@as(?[*:0]const u8, null), onez_debug_current_word(handle_ptr));

    // current_source returns DEBUGGER_NOT_ACTIVE.
    var file: ?[*:0]const u8 = null;
    var line: c_uint = 0;
    var col: c_uint = 0;
    try std.testing.expectEqual(ONEZ_ERR_DEBUGGER_NOT_ACTIVE, onez_debug_current_source(handle_ptr, &file, &line, &col));

    // frame_count returns 0.
    try std.testing.expectEqual(@as(usize, 0), onez_debug_frame_count(handle_ptr));

    // frame accessors return null / -1.
    try std.testing.expectEqual(@as(?[*:0]const u8, null), onez_debug_frame_word(handle_ptr, 0));
    try std.testing.expectEqual(@as(?[*:0]const u8, null), onez_debug_frame_file(handle_ptr, 0));
    try std.testing.expectEqual(@as(c_int, -1), onez_debug_frame_line(handle_ptr, 0));
    try std.testing.expectEqual(@as(c_int, -1), onez_debug_frame_column(handle_ptr, 0));

    // local_count returns 0.
    try std.testing.expectEqual(@as(usize, 0), onez_debug_local_count(handle_ptr));

    // local accessors return null / -1.
    try std.testing.expectEqual(@as(?[*:0]const u8, null), onez_debug_local_name(handle_ptr, 0));
    try std.testing.expectEqual(@as(c_int, -1), onez_debug_local_kind(handle_ptr, 0));
}
