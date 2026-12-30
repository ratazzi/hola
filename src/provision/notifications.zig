const std = @import("std");
const base = @import("../base_resource.zig");
const resources = @import("../resources.zig");
const Registry = @import("registry.zig");
const Notifications = @This();

allocator: std.mem.Allocator,
delayed: std.array_hash_map.Custom(Pending, void, DelayedContext, true) = .empty,
active: std.ArrayList(usize) = .empty,

pub const Pending = struct {
    notification: resources.Notification,
    source_id: []const u8,
};

// The first source owns the queue position and the diagnostic shown on flush.
const DelayedContext = struct {
    pub fn hash(_: @This(), pending: Pending) u32 {
        const n = pending.notification;
        return @truncate(std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, n.target_resource_id), n.action.action_name));
    }

    pub fn eql(_: @This(), a: Pending, b: Pending, _: usize) bool {
        return std.mem.eql(u8, a.notification.target_resource_id, b.notification.target_resource_id) and
            std.mem.eql(u8, a.notification.action.action_name, b.notification.action.action_name);
    }
};

pub const Immediate = struct {
    pending: std.ArrayList(Pending) = .empty,

    pub fn clear(self: *Immediate, allocator: std.mem.Allocator) void {
        for (self.pending.items) |item| allocator.free(item.source_id);
        self.pending.clearRetainingCapacity();
    }

    pub fn deinit(self: *Immediate, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.pending.deinit(allocator);
    }
};

pub fn deinit(self: *Notifications) void {
    self.clearDelayed();
    self.delayed.deinit(self.allocator);
    self.active.deinit(self.allocator);
}

pub fn resolveSubscriptions(registry: *Registry) !void {
    const allocator = registry.allocator;
    for (registry.items()) |*subscriber| {
        if (subscriber.subscriptions_resolved) continue;
        subscriber.subscriptions_resolved = true;
        const common = subscriber.resource.getCommonProps();
        for (common.subscriptions.items) |subscription| {
            const source_id = resources.ResourceId.parse(allocator, subscription.target_resource_id) catch |err| switch (err) {
                error.InvalidResourceId => continue,
                else => return err,
            };
            defer source_id.deinit(allocator);
            const index = try registry.find(source_id) orelse continue;
            const subscriber_id = try subscriber.id.toString(allocator);
            errdefer allocator.free(subscriber_id);
            const action_name = try allocator.dupe(u8, subscription.action.action_name);
            errdefer allocator.free(action_name);
            try registry.items()[index].notifications.append(allocator, .{
                .target_resource_id = subscriber_id,
                .action = .{ .action_name = action_name },
                .timing = subscription.timing,
            });
        }
    }
}

pub fn enqueue(self: *Notifications, immediate: *Immediate, source: resources.ResourceId, notification: resources.Notification) !bool {
    const source_id = try source.toString(self.allocator);
    errdefer self.allocator.free(source_id);
    const pending = Pending{ .notification = notification, .source_id = source_id };
    if (notification.timing == .immediate) {
        try immediate.pending.append(self.allocator, pending);
    } else {
        const entry = try self.delayed.getOrPut(self.allocator, pending);
        if (entry.found_existing) {
            self.allocator.free(source_id);
            return false;
        }
    }
    return true;
}

pub fn delayedCount(self: *const Notifications) usize {
    return self.delayed.count();
}

pub fn delayedAt(self: *const Notifications, index: usize) ?Pending {
    if (index >= self.delayed.count()) return null;
    return self.delayed.keys()[index];
}

pub fn clearDelayed(self: *Notifications) void {
    for (self.delayed.keys()) |pending| self.allocator.free(pending.source_id);
    self.delayed.clearRetainingCapacity();
}

/// Pair each successful lookup with leave(), including when the action fails.
pub fn enter(self: *Notifications, registry: *Registry, target: []const u8) !usize {
    const id = resources.ResourceId.parse(self.allocator, target) catch |err| {
        base.recordProvisionErrorDetail("Invalid notification target '{s}': {s}", .{ target, @errorName(err) });
        return err;
    };
    defer id.deinit(self.allocator);
    const index = try registry.find(id) orelse {
        base.recordProvisionErrorDetail("Notification target '{s}' not found", .{target});
        return error.NotificationTargetNotFound;
    };
    if (std.mem.indexOfScalar(usize, self.active.items, index) != null) {
        base.recordProvisionErrorDetail("Notification cycle at {s}", .{target});
        return error.NotificationCycle;
    }
    try self.active.append(self.allocator, index);
    return index;
}

pub fn leave(self: *Notifications) void {
    _ = self.active.pop();
}
