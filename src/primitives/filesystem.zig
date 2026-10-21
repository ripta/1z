const std = @import("std");
const builtin = @import("builtin");
const Context = @import("../context.zig").Context;
const value_mod = @import("../value.zig");
const Value = value_mod.Value;
const HashTable = value_mod.HashTable;
const helpers = @import("helpers.zig");
const container_backing = @import("../container_backing.zig");
const mapFileOpenError = @import("error_mapping.zig").mapFileOpenError;
const mapFileCreateError = @import("error_mapping.zig").mapFileCreateError;
const Primitive = @import("types.zig").Primitive;
const RegistryEntry = @import("types.zig").RegistryEntry;

const is_freestanding = builtin.os.tag == .freestanding;

pub const primitives = [_]Primitive{
    .{ .name = "create-directory", .stack_effect = "path --", .doc = "Create a directory and all parent directories (mkdir -p behavior).", .func = nativeCreateDirectory, .capability = .io_fs },
    .{ .name = "delete-directory", .stack_effect = "path --", .doc = "Delete an empty directory.", .func = nativeDeleteDirectory, .capability = .io_fs },
    .{ .name = "list-directory", .stack_effect = "path -- array", .doc = "List directory entries as an array of { name type-symbol } pairs.", .func = nativeListDirectory, .capability = .io_fs },
    .{ .name = "delete-file", .stack_effect = "path --", .doc = "Delete a file.", .func = nativeDeleteFile, .capability = .io_fs },
    .{ .name = "rename-path", .stack_effect = "old new --", .doc = "Rename or move a path.", .func = nativeRenamePath, .capability = .io_fs },
    .{ .name = "copy-file", .stack_effect = "src dst --", .doc = "Copy a file from src to dst.", .func = nativeCopyFile, .capability = .io_fs },
    .{ .name = "path-exists?", .stack_effect = "path -- bool", .doc = "Return true if the path exists, false otherwise.", .func = nativePathExists, .capability = .io_fs },
    .{ .name = "file-info", .stack_effect = "path -- hash", .doc = "Return a hash with file metadata: size, type, modified, accessed, permissions.", .func = nativeFileInfo, .capability = .io_fs },
    .{ .name = "create-symlink", .stack_effect = "target link-path --", .doc = "Create a symbolic link at link-path pointing to target.", .func = nativeCreateSymlink, .capability = .io_fs },
    .{ .name = "read-symlink", .stack_effect = "path -- target-path", .doc = "Read the target of a symbolic link.", .func = nativeReadSymlink, .capability = .io_fs },
    .{ .name = "canonical-path", .stack_effect = "path -- canonical", .doc = "Resolve a path to its canonical absolute form, following symlinks. A relative path is resolved against the working directory.", .func = nativeCanonicalPath, .capability = .io_fs },
    .{ .name = "set-permissions", .stack_effect = "path mode --", .doc = "Set file or directory permissions (octal mode bits).", .func = nativeSetPermissions, .capability = .io_fs },
};

pub const registry_entries = [_]RegistryEntry{
    .{ .name = "file-info", .func = nativeFileInfo, .capability = .io_fs },
    .{ .name = "list-directory", .func = nativeListDirectory, .capability = .io_fs },
};

/// create-directory ( path -- )
fn nativeCreateDirectory(ctx: *Context) anyerror!void {
    if (is_freestanding) return helpers.throwBuildUnsupported(ctx, "create-directory");
    const path = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = path });
    std.fs.cwd().makePath(path.bytes) catch |err| {
        helpers.setErrorContext(ctx, "create-directory: {s}", .{@errorName(err)});
        return mapFileCreateError(err);
    };
}

/// delete-directory ( path -- )
fn nativeDeleteDirectory(ctx: *Context) anyerror!void {
    if (is_freestanding) return helpers.throwBuildUnsupported(ctx, "delete-directory");
    const path = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = path });
    std.fs.cwd().deleteDir(path.bytes) catch |err| {
        helpers.setErrorContext(ctx, "delete-directory: {s}", .{@errorName(err)});
        return mapFileOpenError(err);
    };
}

/// list-directory ( path -- array )
fn nativeListDirectory(ctx: *Context) anyerror!void {
    if (is_freestanding) return helpers.throwBuildUnsupported(ctx, "list-directory");
    const path = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = path });
    const alloc = ctx.allocator;

    var dir = std.fs.cwd().openDir(path.bytes, .{ .iterate = true }) catch |err| {
        helpers.setErrorContext(ctx, "list-directory: {s}", .{@errorName(err)});
        return mapFileOpenError(err);
    };
    defer dir.close();

    var entries: std.ArrayListUnmanaged(Value) = .{};
    defer entries.deinit(alloc);
    errdefer container_backing.releaseValues(entries.items);

    var iter = dir.iterate();
    while (iter.next() catch |err| {
        helpers.setErrorContext(ctx, "list-directory: {s}", .{@errorName(err)});
        return error.IOFailed;
    }) |entry| {
        const type_sym: []const u8 = switch (entry.kind) {
            .file => "file",
            .directory => "directory",
            .sym_link => "symlink",
            else => "unknown",
        };

        const pair_val = try makeEntryPair(alloc, entry.name, type_sym);
        entries.append(alloc, pair_val) catch |e| {
            container_backing.releaseValue(pair_val);
            return e;
        };
    }

    // The OS returns entries in on-disk order, which differs between filesystems. Sorting by name
    // gives every platform the same listing.
    std.mem.sort(Value, entries.items, {}, entryNameLessThan);

    const items = try alloc.dupe(Value, entries.items);
    entries.clearRetainingCapacity();
    try helpers.pushAdoptedArray(ctx, alloc, items);
}

fn entryNameLessThan(_: void, a: Value, b: Value) bool {
    return std.mem.lessThan(u8, a.array.items[0].string.bytes, b.array.items[0].string.bytes);
}

/// Build a `{ name type }` pair whose name is an owned string, so the pair outlives any arena.
fn makeEntryPair(alloc: std.mem.Allocator, name: []const u8, type_sym: []const u8) !Value {
    const name_copy = try alloc.dupe(u8, name);
    const name_val = value_mod.ownedStringValue(alloc, name_copy, 0) catch |e| {
        alloc.free(name_copy);
        return e;
    };

    const pair = alloc.alloc(Value, 2) catch |e| {
        container_backing.releaseValue(name_val);
        return e;
    };
    pair[0] = name_val;
    pair[1] = value_mod.symbolValue(type_sym);

    const pair_arr = value_mod.Array.fromOwnedSlice(alloc, pair, 0) catch |e| {
        container_backing.releaseValue(name_val);
        alloc.free(pair);
        return e;
    };
    return .{ .array = pair_arr };
}

/// delete-file ( path -- )
fn nativeDeleteFile(ctx: *Context) anyerror!void {
    if (is_freestanding) return helpers.throwBuildUnsupported(ctx, "delete-file");
    const path = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = path });
    std.fs.cwd().deleteFile(path.bytes) catch |err| {
        helpers.setErrorContext(ctx, "delete-file: {s}", .{@errorName(err)});
        return mapFileOpenError(err);
    };
}

/// rename-path ( old new -- )
fn nativeRenamePath(ctx: *Context) anyerror!void {
    if (is_freestanding) return helpers.throwBuildUnsupported(ctx, "rename-path");
    const new = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = new });
    const old = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = old });
    std.fs.cwd().rename(old.bytes, new.bytes) catch |err| {
        helpers.setErrorContext(ctx, "rename-path: {s}", .{@errorName(err)});
        return mapFileOpenError(err);
    };
}

/// copy-file ( src dst -- )
fn nativeCopyFile(ctx: *Context) anyerror!void {
    if (is_freestanding) return helpers.throwBuildUnsupported(ctx, "copy-file");
    const dst = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = dst });
    const src = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = src });
    const cwd = std.fs.cwd();
    cwd.copyFile(src.bytes, cwd, dst.bytes, .{}) catch |err| {
        helpers.setErrorContext(ctx, "copy-file: {s}", .{@errorName(err)});
        return switch (err) {
            error.FileNotFound => error.FileNotFound,
            error.AccessDenied => error.PermissionDenied,
            else => error.IOFailed,
        };
    };
}

/// path-exists? ( path -- bool )
fn nativePathExists(ctx: *Context) anyerror!void {
    if (is_freestanding) return helpers.throwBuildUnsupported(ctx, "path-exists?");
    const path = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = path });
    std.fs.cwd().access(path.bytes, .{}) catch |err| {
        if (err == error.FileNotFound) {
            try ctx.stack.push(.{ .boolean = false });
            return;
        }
        helpers.setErrorContext(ctx, "path-exists?: {s}", .{@errorName(err)});
        return error.IOFailed;
    };
    try ctx.stack.push(.{ .boolean = true });
}

/// file-info ( path -- hash )
fn nativeFileInfo(ctx: *Context) anyerror!void {
    if (is_freestanding) return helpers.throwBuildUnsupported(ctx, "file-info");
    const path = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = path });

    const stat = std.fs.cwd().statFile(path.bytes) catch |err| {
        helpers.setErrorContext(ctx, "file-info: {s}", .{@errorName(err)});
        return mapFileOpenError(err);
    };

    const hash = HashTable.create(ctx.allocator, ctx.containerOwnerTag()) catch return error.OutOfMemory;
    errdefer hash.header.release();
    const hash_alloc = hash.header.allocator;

    // size
    const size_key = hash_alloc.dupe(u8, "size") catch return error.OutOfMemory;
    hash.map.put(hash_alloc, size_key, .{ .fixnum = @intCast(stat.size) }) catch return error.OutOfMemory;

    // type
    const type_key = hash_alloc.dupe(u8, "type") catch return error.OutOfMemory;
    const type_sym: []const u8 = switch (stat.kind) {
        .file => "file",
        .directory => "directory",
        .sym_link => "symlink",
        else => "unknown",
    };
    hash.map.put(hash_alloc, type_key, value_mod.symbolValue(type_sym)) catch return error.OutOfMemory;

    // modified (epoch seconds from nanoseconds)
    const mod_key = hash_alloc.dupe(u8, "modified") catch return error.OutOfMemory;
    const mtime_secs: i64 = @intCast(@divFloor(stat.mtime, std.time.ns_per_s));
    hash.map.put(hash_alloc, mod_key, .{ .fixnum = mtime_secs }) catch return error.OutOfMemory;

    // accessed (epoch seconds from nanoseconds)
    const acc_key = hash_alloc.dupe(u8, "accessed") catch return error.OutOfMemory;
    const atime_secs: i64 = @intCast(@divFloor(stat.atime, std.time.ns_per_s));
    hash.map.put(hash_alloc, acc_key, .{ .fixnum = atime_secs }) catch return error.OutOfMemory;

    // permissions
    const perm_key = hash_alloc.dupe(u8, "permissions") catch return error.OutOfMemory;
    const mode: i64 = @intCast(stat.mode & 0o7777);
    hash.map.put(hash_alloc, perm_key, .{ .fixnum = mode }) catch return error.OutOfMemory;

    try ctx.stack.pushMoved(.{ .hash = hash });
}

/// create-symlink ( target link-path -- )
fn nativeCreateSymlink(ctx: *Context) anyerror!void {
    if (is_freestanding) return helpers.throwBuildUnsupported(ctx, "create-symlink");
    const link_path = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = link_path });
    const target = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = target });
    std.fs.cwd().symLink(target.bytes, link_path.bytes, .{}) catch |err| {
        helpers.setErrorContext(ctx, "create-symlink: {s}", .{@errorName(err)});
        return mapFileCreateError(err);
    };
}

/// read-symlink ( path -- target-path )
fn nativeReadSymlink(ctx: *Context) anyerror!void {
    if (is_freestanding) return helpers.throwBuildUnsupported(ctx, "read-symlink");
    const path = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = path });
    const alloc = ctx.quotationAllocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = std.fs.cwd().readLink(path.bytes, &buf) catch |err| {
        helpers.setErrorContext(ctx, "read-symlink: {s}", .{@errorName(err)});
        return mapFileOpenError(err);
    };
    const result = alloc.dupe(u8, target) catch return error.OutOfMemory;
    try ctx.stack.push(value_mod.stringValue(result));
}

/// canonical-path ( path -- canonical )
///
/// Resolves against the working directory rather than the importing file's directory, which is
/// what a caller holding paths from a command line needs. `resolve-load-path` answers the other
/// question, resolving an import the way the loader would.
fn nativeCanonicalPath(ctx: *Context) anyerror!void {
    if (is_freestanding) return helpers.throwBuildUnsupported(ctx, "canonical-path");
    const path = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = path });
    const alloc = ctx.quotationAllocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const canonical = std.fs.cwd().realpath(path.bytes, &buf) catch |err| {
        helpers.setErrorContext(ctx, "canonical-path: {s}", .{@errorName(err)});
        return mapFileOpenError(err);
    };
    const result = alloc.dupe(u8, canonical) catch return error.OutOfMemory;
    try ctx.stack.push(value_mod.stringValue(result));
}

/// set-permissions ( path mode -- )
fn nativeSetPermissions(ctx: *Context) anyerror!void {
    if (is_freestanding) return helpers.throwBuildUnsupported(ctx, "set-permissions");
    const mode = try helpers.popFixnum(ctx);
    const path = try helpers.popString(ctx);
    defer container_backing.releaseValue(.{ .string = path });
    std.posix.fchmodat(std.fs.cwd().fd, path.bytes, @intCast(mode), 0) catch |err| {
        helpers.setErrorContext(ctx, "set-permissions: {s}", .{@errorName(err)});
        return switch (err) {
            error.FileNotFound => error.FileNotFound,
            error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
            else => error.IOFailed,
        };
    };
}
