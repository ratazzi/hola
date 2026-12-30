//! Append-only resource storage. Indices survive dynamic declarations during apply.
const std = @import("std");
const resources = @import("../resources.zig");
const Registry = @This();
const Id = resources.ResourceId;
const Entry = resources.ResourceWithMetadata;
const Scope = resources.DisplayScope;

allocator: std.mem.Allocator,
entries: std.ArrayList(Entry) = .empty,
index: std.HashMapUnmanaged(Id, usize, IdContext, std.hash_map.default_max_load_percentage) = .empty,
indexed_count: usize = 0,

const IdContext = struct {
    pub fn hash(_: @This(), id: Id) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, id.type_name), id.name);
    }

    pub fn eql(_: @This(), a: Id, b: Id) bool {
        return std.mem.eql(u8, a.type_name, b.type_name) and std.mem.eql(u8, a.name, b.name);
    }
};

pub fn deinit(self: *Registry) void {
    self.index.deinit(self.allocator);
    for (self.entries.items) |*entry| entry.deinit(self.allocator);
    self.entries.deinit(self.allocator);
}

pub fn items(self: *const Registry) []Entry {
    return self.entries.items;
}

pub const Declaration = struct {
    phase: ?[]const u8 = null,
    parent: ?usize = null,
    scopes: []const Scope = &.{},
};

/// Takes ownership of both resource and id, including on failure.
pub fn add(self: *Registry, resource: resources.Resource, id: Id, declaration: Declaration) !void {
    const allocator = self.allocator;
    var entry = Entry{ .resource = resource, .id = id, .notifications = .empty };
    errdefer entry.deinit(allocator);
    for (entry.resource.getCommonProps().notifications.items) |notification| {
        const target = try allocator.dupe(u8, notification.target_resource_id);
        errdefer allocator.free(target);
        const action = try allocator.dupe(u8, notification.action.action_name);
        errdefer allocator.free(action);
        try entry.notifications.append(allocator, .{
            .target_resource_id = target,
            .action = .{ .action_name = action },
            .timing = notification.timing,
        });
    }
    if (declaration.phase) |phase| entry.phase = try allocator.dupe(u8, phase);
    const parent = if (declaration.parent) |i| &self.entries.items[i] else null;
    entry.display_depth = declaration.scopes.len + if (parent) |p| p.display_depth + 1 else 0;
    entry.display_path = try clonePath(allocator, if (parent) |p| p.display_path else &.{}, declaration.scopes);
    try self.entries.append(allocator, entry);
}

fn clonePath(allocator: std.mem.Allocator, inherited: []const Scope, scopes: []const Scope) ![]Scope {
    if (inherited.len + scopes.len == 0) return &.{};
    const path = try allocator.alloc(Scope, inherited.len + scopes.len);
    var initialized: usize = 0;
    errdefer {
        for (path[0..initialized]) |scope| scope.deinit(allocator);
        allocator.free(path);
    }
    for ([_][]const Scope{ inherited, scopes }) |part| {
        for (part) |scope| {
            const type_name = try allocator.dupe(u8, scope.type_name);
            errdefer allocator.free(type_name);
            const name = try allocator.dupe(u8, scope.name);
            errdefer allocator.free(name);
            path[initialized] = .{ .type_name = type_name, .name = name, .action = try allocator.dupe(u8, scope.action) };
            initialized += 1;
        }
    }
    return path;
}

pub fn find(self: *Registry, id: Id) !?usize {
    // Keys borrow the strings owned by each entry. The first declaration wins.
    const list = self.entries.items;
    if (self.indexed_count < list.len) {
        try self.index.ensureTotalCapacity(self.allocator, @intCast(list.len));
        for (list[self.indexed_count..], self.indexed_count..) |*item, i| {
            const entry = self.index.getOrPutAssumeCapacity(item.id);
            if (!entry.found_existing) entry.value_ptr.* = i;
        }
        self.indexed_count = list.len;
    }
    return self.index.get(id);
}

test "registration releases partially cloned metadata on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var registry = Registry{ .allocator = allocator };
            defer registry.deinit();
            for (0..2) |i| {
                const entry = blk: {
                    var common = @import("../base_resource.zig").CommonProps.init(allocator);
                    errdefer common.deinit(allocator);
                    try common.notifications.ensureUnusedCapacity(allocator, 1);
                    const target = try allocator.dupe(u8, "execute[reload]");
                    errdefer allocator.free(target);
                    const action = try allocator.dupe(u8, "run");
                    common.notifications.appendAssumeCapacity(.{
                        .target_resource_id = target,
                        .action = .{ .action_name = action },
                        .timing = .delayed,
                    });
                    break :blk resources.Resource{ .directory = .{
                        .path = "",
                        .attrs = .{},
                        .recursive = false,
                        .action = .create,
                        .common = common,
                    } };
                };
                try registry.add(entry, .{ .type_name = "", .name = "" }, .{
                    .phase = "setup",
                    .parent = if (i == 0) null else 0,
                    .scopes = &.{.{ .type_name = "bundle", .name = "demo", .action = "create" }},
                });
            }
            try std.testing.expectEqual(2, registry.items()[1].display_path.len);
        }
    }.run, .{});
}
