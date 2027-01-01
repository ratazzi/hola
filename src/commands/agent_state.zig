const std = @import("std");
const global_io = @import("../global_io.zig");
const XDG = @import("../xdg.zig").XDG;
const State = @This();
pub const Key = [64]u8;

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
    // The prefix keeps these frames apart from state written by older versions.
    const v2_endpoint = try allocator.print("ws-v2:{s}", .{endpoint});
    defer allocator.free(v2_endpoint);
    const scope = digest(v2_endpoint, node);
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

pub fn savePending(self: State, key: Key, bytes: []const u8) !void {
    try writeAtomic(self.pending, key, bytes);
}

fn writeAtomic(dir: std.Io.Dir, key: Key, bytes: []const u8) !void {
    const io = global_io.io();
    var tmp = try dir.createFileAtomic(io, &key, .{ .permissions = .fromMode(0o600), .replace = true });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, bytes);
    try tmp.file.sync(io);
    try tmp.replace(io);
}

pub fn runKey(self: State, id: []const u8) Key {
    return digest(&self.scope, id);
}

pub fn readDone(self: State, allocator: std.mem.Allocator, key: Key, limit: usize) !?[]u8 {
    for ([_]std.Io.Dir{ self.pending, self.tasks }) |dir| {
        return dir.readFileAlloc(global_io.io(), &key, allocator, .limited(limit)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    return null;
}

pub fn confirmDone(self: State, allocator: std.mem.Allocator, key: Key, frame: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, frame, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResult;
    var obj = parsed.value.object;
    _ = obj.fetchSwapRemove("node");
    _ = obj.fetchSwapRemove("resources");
    _ = obj.fetchSwapRemove("error_detail");
    try obj.put(parsed.arena.allocator(), "truncated", .{ .bool = true });
    const summary = try allocator.print("{f}", .{std.json.fmt(std.json.Value{ .object = obj }, .{})});
    defer allocator.free(summary);
    try writeAtomic(self.tasks, key, summary);
    try self.acknowledge(key);
}

pub fn acknowledge(self: State, key: Key) !void {
    try self.pending.deleteFile(global_io.io(), &key);
}
