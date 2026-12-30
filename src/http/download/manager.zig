const std = @import("std");
const http_client = @import("../client.zig");
const config_mod = @import("../config.zig");
const Task = @import("task.zig").Task;
const downloader = @import("downloader.zig");
const logger = @import("../../logger.zig");
const utils = @import("../utils.zig");
const global_io = @import("../../global_io.zig");

// Thread-local storage for current Manager (for use in remote_file resource)
threadlocal var current_manager: ?*Manager = null;

/// Download manager with worker pool and queue
pub const Manager = struct {
    allocator: std.mem.Allocator,
    client: http_client.Client,
    tasks: std.ArrayList(Task),

    // Worker pool
    workers: []std.Thread,
    max_concurrent: usize,
    mutex: std.Io.Mutex,
    condition: std.Io.Condition,
    shutdown: bool,
    next_task_index: usize,

    // Counters
    completed_counter: std.atomic.Value(usize),
    failed_counter: std.atomic.Value(usize),

    // Display integration (optional)
    display: ?*anyopaque = null,
    display_update_fn: ?*const fn (*anyopaque, usize, usize, usize) void = null,

    pub const Config = struct {
        max_concurrent: usize = 5,
        http_config: config_mod.Config = .{},
    };

    pub fn init(allocator: std.mem.Allocator, cfg: Config) !Manager {
        const client = try http_client.Client.init(allocator, cfg.http_config);

        return Manager{
            .allocator = allocator,
            .client = client,
            .tasks = std.ArrayList(Task).empty,
            .workers = &.{},
            .max_concurrent = cfg.max_concurrent,
            .mutex = .init,
            .condition = .init,
            .shutdown = false,
            .next_task_index = 0,
            .completed_counter = std.atomic.Value(usize).init(0),
            .failed_counter = std.atomic.Value(usize).init(0),
        };
    }

    /// Get temporary download directory
    pub fn getDownloadTempDir(allocator: std.mem.Allocator) ![]const u8 {
        const xdg = @import("../../xdg.zig").XDG.init(allocator);
        return try xdg.getDownloadsDir();
    }

    /// Get current thread-local manager (for use in remote_file resource)
    pub fn getCurrent() ?*Manager {
        return current_manager;
    }

    /// Set current thread-local manager
    pub fn setCurrent(self: *Manager) void {
        current_manager = self;
    }

    /// Clear current thread-local manager
    pub fn clearCurrent() void {
        current_manager = null;
    }

    pub fn deinit(self: *Manager) void {
        for (self.tasks.items) |*task| {
            task.deinit(self.allocator);
        }
        self.tasks.deinit(self.allocator);
        self.client.deinit();

        if (self.workers.len > 0) {
            self.allocator.free(self.workers);
        }
    }

    /// Add task to queue
    pub fn addTask(self: *Manager, task: Task) !void {
        const io = global_io.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.tasks.append(self.allocator, task);
    }

    /// Pop next task in queue (used by tests and single-threaded flows)
    pub fn getNextTask(self: *Manager) ?*Task {
        const io = global_io.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.next_task_index >= self.tasks.items.len) {
            return null;
        }

        const task = &self.tasks.items[self.next_task_index];
        self.next_task_index += 1;
        return task;
    }

    /// Get task by ID
    pub fn getTask(self: *Manager, id: []const u8) ?*Task {
        const io = global_io.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        for (self.tasks.items) |*task| {
            if (std.mem.eql(u8, task.id, id)) {
                return task;
            }
        }
        return null;
    }

    /// Only the display needs a wakeup deadline. libcurl bounds each active transfer.
    pub fn waitForTask(
        self: *Manager,
        task: *const Task,
        refresh: ?std.Io.Clock.Timestamp,
    ) !enum { finished, refresh } {
        const io = global_io.io();
        const timeout: std.Io.Timeout = if (refresh) |tick| .{ .deadline = tick } else .none;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (true) {
            const status = task.status.load(.acquire);
            if (status == .completed or status == .failed) return .finished;
            if (self.shutdown) return error.DownloadCanceled;

            self.condition.waitTimeout(io, &self.mutex, timeout) catch |err| switch (err) {
                error.Timeout => return .refresh,
                error.Canceled => return err,
            };
        }
    }

    /// Start worker pool and process all tasks
    pub fn processAll(self: *Manager) !void {
        if (self.tasks.items.len == 0) {
            return;
        }

        // Determine worker count
        const worker_count = @min(self.max_concurrent, self.tasks.items.len);

        var started: usize = 0;
        defer for (self.workers[0..started]) |thread| thread.join();
        errdefer self.cancel();
        if (worker_count == 0) return error.NoDownloadWorkers;
        self.workers = try self.allocator.alloc(std.Thread, worker_count);

        // Spawn workers
        for (0..worker_count) |i| {
            const ctx = WorkerContext{
                .worker_id = i,
                .manager = self,
            };
            self.workers[i] = try std.Thread.spawn(.{}, workerLoop, .{ctx});
            started += 1;
        }
    }

    /// Cancel all pending tasks
    pub fn cancel(self: *Manager) void {
        const io = global_io.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.shutdown = true;
        self.condition.broadcast(io);
    }

    /// Get progress statistics
    pub fn getStats(self: *const Manager) Stats {
        return .{
            .total = self.tasks.items.len,
            .completed = self.completed_counter.load(.acquire),
            .failed = self.failed_counter.load(.acquire),
        };
    }

    pub const Stats = struct {
        total: usize,
        completed: usize,
        failed: usize,

        pub fn inProgress(self: Stats) usize {
            return self.total -| self.completed -| self.failed;
        }
    };

    /// Set display integration callbacks
    pub fn setDisplay(
        self: *Manager,
        display: *anyopaque,
        update_fn: *const fn (*anyopaque, usize, usize, usize) void,
    ) void {
        self.display = display;
        self.display_update_fn = update_fn;
    }

    // Internal: notify display of progress update
    fn notifyDisplay(self: *Manager, task_index: usize, downloaded: usize, total: usize) void {
        if (self.display_update_fn) |update_fn| {
            if (self.display) |display| {
                update_fn(display, task_index, downloaded, total);
            }
        }
    }
};

/// Worker context
const WorkerContext = struct {
    worker_id: usize,
    manager: *Manager,
};

/// Worker loop - processes tasks from queue
fn workerLoop(ctx: WorkerContext) void {
    const mgr = ctx.manager;

    const io = global_io.io();
    while (true) {
        // Get next task index
        mgr.mutex.lockUncancelable(io);

        if (mgr.shutdown) {
            mgr.mutex.unlock(io);
            break;
        }

        const task_index = mgr.next_task_index;
        if (task_index >= mgr.tasks.items.len) {
            mgr.mutex.unlock(io);
            break;
        }

        mgr.next_task_index += 1;
        mgr.tasks.items[task_index].status.store(.downloading, .release);
        mgr.mutex.unlock(io);

        // Process task (without holding lock)
        processTask(mgr, task_index);
        mgr.mutex.lockUncancelable(io);
        mgr.condition.broadcast(io);
        mgr.mutex.unlock(io);
    }
}

/// Progress callback wrapper for tasks
const TaskProgressContext = struct {
    manager: *Manager,
    task_index: usize,
    task: *Task,
};

fn taskProgressWrapper(downloaded: usize, total: usize, context: *anyopaque) void {
    const ctx: *TaskProgressContext = @ptrCast(@alignCast(context));
    ctx.task.updateProgress(downloaded, total);
    ctx.manager.notifyDisplay(ctx.task_index, downloaded, total);
}

/// Process single task
fn processTask(mgr: *Manager, task_index: usize) void {
    const io = global_io.io();
    mgr.mutex.lockUncancelable(io);
    const task = &mgr.tasks.items[task_index];
    mgr.mutex.unlock(io);

    logger.debug("Worker processing task {d}: {s}", .{ task_index, task.display_name });

    // Create progress context
    var progress_ctx = TaskProgressContext{
        .manager = mgr,
        .task_index = task_index,
        .task = task,
    };

    // Download with progress callback
    const opts = downloader.Options{
        .headers = task.headers,
        .progress_callback = taskProgressWrapper,
        .progress_context = @ptrCast(&progress_ctx),
    };

    const result = downloader.downloadFileWithClient(
        mgr.allocator,
        &mgr.client,
        task.url,
        task.temp_path,
        opts,
    ) catch |err| {
        const err_msg_owned = if (downloader.getLastDownloadError()) |detail|
            mgr.allocator.dupe(u8, detail) catch null
        else blk: {
            var url_buf: [512]u8 = undefined;
            break :blk mgr.allocator.print(
                "Download failed: {s} - {s}",
                .{ @errorName(err), utils.maskUrlPassword(task.url, &url_buf) },
            ) catch null;
        };
        defer if (err_msg_owned) |msg| mgr.allocator.free(msg);
        const err_msg = err_msg_owned orelse "Unknown error";

        logger.err("Task {d} download failed: {s}", .{ task_index, err_msg });
        task.setError(mgr.allocator, err_msg) catch {};
        _ = mgr.failed_counter.fetchAdd(1, .seq_cst);
        mgr.notifyDisplay(task_index, 0, 0);
        return;
    };
    defer {
        var mut_result = result;
        mut_result.deinit(mgr.allocator);
    }

    // Verify checksum if provided
    if (task.checksum) |expected_checksum| {
        downloader.verifyChecksum(mgr.allocator, task.temp_path, expected_checksum) catch |err| {
            const err_msg_owned = if (downloader.getLastDownloadError()) |detail|
                mgr.allocator.dupe(u8, detail) catch null
            else
                mgr.allocator.print(
                    "Checksum verification failed: {s}",
                    .{@errorName(err)},
                ) catch null;
            defer if (err_msg_owned) |msg| mgr.allocator.free(msg);
            const err_msg = err_msg_owned orelse "Checksum mismatch";

            logger.err("Task {d} checksum failed: {s}", .{ task_index, err_msg });
            task.setError(mgr.allocator, err_msg) catch {};
            _ = mgr.failed_counter.fetchAdd(1, .seq_cst);
            mgr.notifyDisplay(task_index, 0, 0);
            return;
        };
    }

    // Don't move or chmod here - let the resource handle that
    // Manager's job is just to download to temp_path
    // The resource will move from temp_path to final_path and apply attributes

    // Success
    task.status.store(.completed, .release);
    _ = mgr.completed_counter.fetchAdd(1, .seq_cst);

    // Final progress update
    const progress = task.getProgress();
    mgr.notifyDisplay(task_index, progress.downloaded, progress.total);

    logger.debug("Task {d} completed: {s}", .{ task_index, task.display_name });
}

// Tests
const testing = @import("std").testing;

test "Manager task queue operations" {
    const allocator = testing.allocator;
    const cfg = Manager.Config{};
    var manager = try Manager.init(allocator, cfg);
    defer manager.deinit();

    // Add multiple tasks
    for (0..3) |i| {
        const id = try allocator.print("task-{d}", .{i});
        defer allocator.free(id);
        const task = try Task.init(
            allocator,
            id,
            "https://example.com/file.zip",
            "file.zip",
            "/tmp/file.zip.tmp",
            "/home/user/file.zip",
        );
        try manager.addTask(task);
    }

    // Verify queue ordering
    var next = manager.getNextTask();
    try testing.expect(next != null);
    try testing.expectEqualStrings("task-0", next.?.id);

    next = manager.getNextTask();
    try testing.expectEqualStrings("task-1", next.?.id);

    // Find specific task
    const found = manager.getTask("task-2");
    try testing.expect(found != null);
    try testing.expectEqualStrings("task-2", found.?.id);
}

test "Manager thread-local storage" {
    const allocator = testing.allocator;
    const cfg = Manager.Config{};
    var manager = try Manager.init(allocator, cfg);
    defer manager.deinit();

    try testing.expect(Manager.getCurrent() == null);

    manager.setCurrent();
    try testing.expect(Manager.getCurrent() == &manager);

    Manager.clearCurrent();
    try testing.expect(Manager.getCurrent() == null);
}

test "Manager atomic counters" {
    const allocator = testing.allocator;
    const cfg = Manager.Config{};
    var manager = try Manager.init(allocator, cfg);
    defer manager.deinit();

    // Simulate concurrent counter updates
    _ = manager.completed_counter.fetchAdd(1, .acq_rel);
    _ = manager.completed_counter.fetchAdd(2, .acq_rel);
    try testing.expectEqual(@as(usize, 3), manager.completed_counter.load(.acquire));

    _ = manager.failed_counter.fetchAdd(1, .acq_rel);
    try testing.expectEqual(@as(usize, 1), manager.failed_counter.load(.acquire));
}

test "display refresh keeps queued and active downloads pending" {
    const allocator = testing.allocator;
    var manager = try Manager.init(allocator, .{});
    defer manager.deinit();
    var task = try Task.init(allocator, "id", "url", "name", "tmp", "dest");
    defer task.deinit(allocator);
    const expired = std.Io.Clock.Timestamp.now(global_io.io(), .awake);
    try testing.expectEqual(.refresh, try manager.waitForTask(&task, expired));
    task.status.store(.downloading, .release);
    try testing.expectEqual(.refresh, try manager.waitForTask(&task, expired));
    task.status.store(.completed, .release);
    try testing.expectEqual(.finished, try manager.waitForTask(&task, expired));
    try task.setError(allocator, "failed");
    try testing.expectEqual(.finished, try manager.waitForTask(&task, null));
}

test "worker startup failure cancels queued downloads" {
    const allocator = testing.allocator;
    var manager = try Manager.init(allocator, .{ .max_concurrent = 0 });
    defer manager.deinit();
    try manager.addTask(try Task.init(allocator, "id", "url", "name", "tmp", "dest"));
    try testing.expectError(error.NoDownloadWorkers, manager.processAll());
    try testing.expectError(error.DownloadCanceled, manager.waitForTask(&manager.tasks.items[0], null));
}
