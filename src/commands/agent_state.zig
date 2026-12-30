const std = @import("std");
const global_io = @import("../global_io.zig");
const XDG = @import("../xdg.zig").XDG;
const State = @This();
pub const Key = [64]u8;
pub const Callback = struct { url: []const u8, body: []const u8 };

scope: Key,
tasks: std.Io.Dir,
pending: std.Io.Dir,
lock: std.Io.File,

fn digest(namespace: []const u8, value: []const u8) Key {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(namespace);
    hash.update("\x00");
    hash.update(value);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

pub fn open(allocator: std.mem.Allocator, endpoint: []const u8, node: []const u8) !State {
    const io = global_io.io();
    const home = try XDG.init(allocator).getStateHome();
    defer allocator.free(home);
    const scope = digest(endpoint, node);
    const path = try std.fs.path.join(allocator, &.{ home, "agent", &scope });
    defer allocator.free(path);
    const tasks = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{ .permissions = .fromMode(0o700) });
    errdefer tasks.close(io);
    const lock = try tasks.createFile(io, "lock", .{ .lock = .exclusive, .lock_nonblocking = true, .truncate = false, .permissions = .fromMode(0o600) });
    errdefer lock.close(io);
    const pending = try tasks.createDirPathOpen(io, "pending", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
    return .{ .scope = scope, .tasks = tasks, .pending = pending, .lock = lock };
}

pub fn close(self: State) void {
    const io = global_io.io();
    self.pending.close(io);
    self.lock.close(io);
    self.tasks.close(io);
}

/// An empty marker means execution may have started. Never infer that a retry is safe.
pub fn claim(self: State, id: []const u8) !?Key {
    const io = global_io.io();
    const key = digest(&self.scope, id);
    const file = self.tasks.createFile(io, &key, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |err| switch (err) {
        error.PathAlreadyExists => {
            const stat = try self.tasks.statFile(io, &key, .{});
            if (stat.size == 0) std.debug.print("[agent] task={s} outcome unknown, refusing to rerun\n", .{id});
            return null;
        },
        else => return err,
    };
    defer file.close(io);
    try file.sync(io);
    return key;
}

pub fn complete(self: State, key: Key) !void {
    const io = global_io.io();
    const file = try self.tasks.openFile(io, &key, .{ .mode = .write_only });
    defer file.close(io);
    try file.writeStreamingAll(io, "done");
    try file.sync(io);
}

pub fn save(self: State, allocator: std.mem.Allocator, key: Key, callback: Callback) !void {
    const io = global_io.io();
    const bytes = try allocator.print("{f}", .{std.json.fmt(callback, .{})});
    defer allocator.free(bytes);
    var tmp = try self.pending.createFileAtomic(io, &key, .{ .permissions = .fromMode(0o600), .replace = true });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, bytes);
    try tmp.file.sync(io);
    try tmp.replace(io);
    try self.complete(key);
}

pub fn load(self: State, allocator: std.mem.Allocator, key: Key) !std.json.Parsed(Callback) {
    const bytes = try self.pending.readFileAlloc(global_io.io(), &key, allocator, .unlimited);
    defer allocator.free(bytes);
    return std.json.parseFromSlice(Callback, allocator, bytes, .{ .allocate = .alloc_always });
}

pub fn acknowledge(self: State, key: Key) !void {
    try self.pending.deleteFile(global_io.io(), &key);
}

pub fn archive(self: State, key: Key) !void {
    const io = global_io.io();
    const failed = try self.tasks.createDirPathOpen(io, "failed", .{ .permissions = .fromMode(0o700) });
    defer failed.close(io);
    try self.pending.rename(&key, failed, &key, io);
}
