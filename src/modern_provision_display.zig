const std = @import("std");
const global_io = @import("global_io.zig");
const ansi_constants = @import("ansi_constants.zig");
const ANSI = ansi_constants.ANSI;
const live_region = @import("live_region.zig");
const output_channel = @import("output_channel.zig");
const resources = @import("resources.zig");

const SECTION_MARKER = "›";

const SPINNER_FRAMES = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
pub const SPINNER_INTERVAL_NS = 80 * std.time.ns_per_ms;

pub const ResourceFailure = struct {
    resource_type: []const u8,
    resource_name: []const u8,
    action: []const u8,
    depth: usize,
    error_name: []const u8,
    message: []const u8,
    command: ?[]const u8 = null,
    stdout: ?[]const u8 = null,
    stderr: ?[]const u8 = null,
    backtrace: ?[]const u8 = null,
};

pub const OutputMode = enum {
    /// Numbered log of every resource, with the running one and the elapsed
    /// time animated below it. Without a terminal it is identical to `plain`.
    pretty,
    /// The same log, strictly append-only.
    plain,
};

/// Renders provision and task progress in the selected output mode.
pub const ModernProvisionDisplay = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    region: live_region.LiveRegion,
    mode: OutputMode,
    /// Whether stderr is a terminal that can show a live area.
    terminal: bool,
    colorize: bool,
    at_gap: bool = false,

    /// Counter and identity of the running resource, e.g. "[ 6/73]  file[/a]".
    resource_label: ?[]u8 = null,
    resource_action: ?[]u8 = null,
    /// Whether the running resource already has a permanent start line.
    resource_announced: bool = false,
    resource_depth: usize = 0,
    display_path: []const resources.DisplayScope = &.{},
    last_draw: i128 = 0,

    total_resources: usize = 0,
    executed_count: usize = 0,
    updated_count: usize = 0,
    up_to_date_count: usize = 0,
    /// Resources that did not run: guards, `:nothing`, unsupported platform.
    skipped_count: usize = 0,
    failed_count: usize = 0,
    handled_failure_count: usize = 0,
    run_failed: bool = false,
    start_time: i128 = 0,

    pub fn init(allocator: std.mem.Allocator, mode: OutputMode) !Self {
        const terminal = isCapableTerminal();
        return .{
            .allocator = allocator,
            .region = live_region.LiveRegion.init(allocator, false),
            .mode = mode,
            .terminal = terminal,
            .colorize = terminal and global_io.getEnv("NO_COLOR") == null,
        };
    }

    pub fn deinit(self: *Self) void {
        self.clearResource();
        self.region.deinit();
    }

    fn isCapableTerminal() bool {
        if (global_io.getEnv("TERM")) |term| {
            if (std.mem.eql(u8, term, "dumb")) return false;
        }
        return std.Io.File.stderr().isTty(global_io.io()) catch false;
    }

    fn style(self: *const Self, ansi_code: []const u8) []const u8 {
        return if (self.colorize) ansi_code else "";
    }

    /// Record when the run started, as a monotonic (`.awake`) timestamp, and
    /// allow the elapsed time to be shown below the output on a terminal.
    pub fn startTimer(self: *Self, start_time: i128) !void {
        self.start_time = start_time;
        self.region.live = self.terminal and self.mode != .plain;
    }

    fn now() i128 {
        return std.Io.Timestamp.now(global_io.io(), .awake).toNanoseconds();
    }

    fn elapsedMs(self: *const Self) u64 {
        return @intCast(@max(0, @divTrunc(now() - self.start_time, std.time.ns_per_ms)));
    }

    fn didSucceed(self: *const Self) bool {
        return !self.run_failed and self.failed_count == 0;
    }

    /// Set the number of resources shown in the counter; zero when unknown.
    pub fn setTotalResources(self: *Self, total: usize) void {
        self.total_resources = total;
    }

    /// Count a resource run that a notification added to the initial total.
    pub fn addNotifiedRun(self: *Self) void {
        if (self.total_resources > 0) self.total_resources += 1;
    }

    fn formatCounter(self: *const Self, buffer: []u8) []const u8 {
        if (self.total_resources == 0) {
            return std.fmt.bufPrint(buffer, "[{d}]", .{self.executed_count}) catch "[?]";
        }
        const width = std.math.log10_int(self.total_resources) + 1;
        return std.fmt.bufPrint(buffer, "[{d: >[2]}/{d}]", .{ self.executed_count, self.total_resources, width }) catch "[?]";
    }

    fn clearResource(self: *Self) void {
        if (self.resource_label) |label| self.allocator.free(label);
        if (self.resource_action) |action| self.allocator.free(action);
        self.resource_label = null;
        self.resource_action = null;
        self.resource_announced = false;
    }

    /// Print the running resource as one history line, e.g.
    /// " ✓ [ 6/73]  file[/a] action create (updated)".
    fn printResource(self: *Self, colors: []const []const u8, marker: []const u8, action: ?[]const u8, status: ?[]const u8) void {
        const label = self.resource_label orelse return;
        for (colors) |color| self.region.print("{s}", .{self.style(color)});
        self.printIndent(self.resource_depth);
        self.region.print(" {s} {s} action {s}", .{ marker, label, action orelse self.resource_action orelse "" });
        if (status) |text| self.region.print(" ({s})", .{text});
        self.region.print("{s}\n", .{if (colors.len > 0) self.style(ANSI.RESET) else ""});
        self.at_gap = false;
    }

    fn ensureGap(self: *Self) void {
        if (self.at_gap) return;
        self.region.print("\n", .{});
        self.at_gap = true;
    }

    fn printIndent(self: *Self, units: usize) void {
        for (0..units) |_| self.region.print("  ", .{});
    }

    fn displayScopeEqual(a: resources.DisplayScope, b: resources.DisplayScope) bool {
        return std.mem.eql(u8, a.type_name, b.type_name) and
            std.mem.eql(u8, a.name, b.name) and
            std.mem.eql(u8, a.action, b.action);
    }

    fn syncDisplayPath(self: *Self, path: []const resources.DisplayScope, resource_depth: usize) void {
        var shared: usize = 0;
        while (shared < self.display_path.len and shared < path.len and
            displayScopeEqual(self.display_path[shared], path[shared])) : (shared += 1)
        {}

        for (path[shared..], shared..) |scope, index| {
            const scope_depth = resource_depth - (path.len - index);
            self.printIndent(scope_depth);
            self.region.print(" * {s}[{s}] action {s}\n", .{ scope.type_name, scope.name, scope.action });
        }
        self.display_path = path;
    }

    fn printText(self: *Self, depth: usize, text: []const u8) void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            self.printIndent(depth + 1);
            self.region.print("{s}\n", .{line});
        }
    }

    fn isUnifiedDiff(text: []const u8) bool {
        return std.mem.startsWith(u8, text, "diff --git ") or
            (std.mem.startsWith(u8, text, "--- ") and std.mem.indexOf(u8, text, "\n+++ ") != null);
    }

    fn diffLineStyle(line: []const u8) []const u8 {
        if (std.mem.startsWith(u8, line, "diff --git ") or std.mem.startsWith(u8, line, "index ")) return ANSI.DIM;
        if (std.mem.startsWith(u8, line, "--- ") or std.mem.startsWith(u8, line, "-")) return ANSI.RED;
        if (std.mem.startsWith(u8, line, "+++ ") or std.mem.startsWith(u8, line, "+")) return ANSI.GREEN;
        if (std.mem.startsWith(u8, line, "@@")) return ANSI.MAGENTA;
        if (std.mem.startsWith(u8, line, "\\ No newline at end of file")) return ANSI.YELLOW;
        return "";
    }

    fn printOutput(self: *Self, depth: usize, text: []const u8) void {
        if (!isUnifiedDiff(text)) {
            self.printText(depth, text);
            return;
        }

        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const ansi_code = self.style(diffLineStyle(line));
            self.printIndent(depth + 1);
            self.region.print("{s}{s}{s}\n", .{
                ansi_code,
                line,
                if (ansi_code.len > 0) self.style(ANSI.RESET) else "",
            });
        }
    }

    /// Show a primary section header.
    pub fn showSection(self: *Self, header: []const u8) !void {
        try self.showHeading("", header, "", true);
    }

    /// Show a header for part of a run.
    pub fn showSubsection(self: *Self, header: []const u8) !void {
        try self.showHeading("", header, ":", true);
    }

    /// Notification headings introduce an attached list, so unlike ordinary
    /// section headings they must not leave a blank line before their content.
    pub fn showNotificationSection(self: *Self, header: []const u8) !void {
        try self.showHeading("", header, ":", false);
    }

    pub fn showTaskSection(self: *Self, name: []const u8) !void {
        try self.showHeading("Task: ", name, "", true);
    }

    fn showHeading(self: *Self, prefix: []const u8, header: []const u8, suffix: []const u8, gap_after: bool) !void {
        const format = "{s}{s}{s} {s}{s}{s}{s}";
        const args = .{ self.style(ANSI.BOLD), self.style(ANSI.MAGENTA), SECTION_MARKER, prefix, header, suffix, self.style(ANSI.RESET) };
        self.display_path = &.{};
        self.ensureGap();
        self.region.print(format ++ "\n", args);
        self.at_gap = false;
        if (gap_after) self.ensureGap();
        try self.flush();
    }

    /// Show info message
    pub fn showInfo(self: *Self, message: []const u8) !void {
        self.region.print("  - {s}\n", .{message});
        self.at_gap = false;
        try self.flush();
    }

    pub fn printLine(self: *Self, text: []const u8) !void {
        self.region.print("{s}\n", .{text});
        self.at_gap = false;
        try self.flush();
    }

    fn announceResource(self: *Self) void {
        if (self.resource_announced) return;
        self.printResource(&.{}, "▸", null, null);
        self.resource_announced = true;
    }

    /// Ruby callbacks can write straight to the terminal. Clear the live rows
    /// while the cursor is still below them, before any such output arrives.
    pub fn prepareForDirectOutput(self: *Self) !void {
        self.announceResource();
        try self.region.render(&.{});
    }

    pub fn printCommandLine(self: *Self, stream: output_channel.Stream, line: []const u8) !void {
        self.announceResource();
        self.printIndent(self.resource_depth + 2);
        const stream_color = if (stream == .stdout) ANSI.DIM else ANSI.RED;
        self.region.print("{s}[{s}] {s}{s}\n", .{
            self.style(stream_color),
            if (stream == .stdout) "stdout" else "stderr",
            line,
            self.style(ANSI.RESET),
        });
        self.at_gap = false;
    }

    /// Start a resource execution
    pub fn startResource(
        self: *Self,
        resource_type: []const u8,
        resource_name: []const u8,
        action: []const u8,
        depth: usize,
        display_path: []const resources.DisplayScope,
    ) !void {
        self.executed_count += 1;
        // A ruby_block may declare further resources while the run is active.
        if (self.total_resources > 0) self.total_resources = @max(self.total_resources, self.executed_count);

        self.syncDisplayPath(display_path, depth);
        self.resource_depth = depth;
        self.clearResource();
        var counter_buffer: [64]u8 = undefined;
        self.resource_label = try self.allocator.print("{s}  {s}[{s}]", .{ self.formatCounter(&counter_buffer), resource_type, resource_name });
        self.resource_action = try self.allocator.dupe(u8, action);
        if (!self.region.live) self.announceResource();
        try self.flush();
    }

    /// Mark the started resource as changed. `action` is what was performed,
    /// which can be more specific than the declared one.
    pub fn resourceUpdated(self: *Self, resource_type: []const u8, action: []const u8, output: ?[]const u8) !void {
        self.updated_count += 1;

        self.printResource(&.{ ANSI.BOLD, ANSI.GREEN }, "✓", action, "updated");
        self.clearResource();
        if (output) |detail| {
            // Command output has already been streamed line by line.
            if (!std.mem.eql(u8, resource_type, "execute")) {
                self.printOutput(self.resource_depth + 1, detail);
            }
        }
        try self.flush();
    }

    /// Mark the started resource as unchanged, either because it already was in
    /// the desired state or because it did not run.
    pub fn resourceSkipped(self: *Self, action: []const u8, skip_reason: ?[]const u8) !void {
        const up_to_date = isUpToDate(skip_reason);
        if (up_to_date) {
            self.up_to_date_count += 1;
        } else {
            self.skipped_count += 1;
        }

        const colors: []const []const u8 = if (up_to_date) &.{ ANSI.DIM, ANSI.GREEN } else &.{ANSI.DIM};
        self.printResource(colors, "○", action, skip_reason orelse "up to date");
        self.clearResource();
        try self.flush();
    }

    fn isUpToDate(skip_reason: ?[]const u8) bool {
        const reason = skip_reason orelse return true;
        // The signing resources report a more specific verified state.
        for ([_][]const u8{ "up to date", "signature valid", "ticket valid" }) |unchanged| {
            if (std.mem.eql(u8, reason, unchanged)) return true;
        }
        return false;
    }

    /// Mark resource as failed
    pub fn resourceError(self: *Self, failure: ResourceFailure) !void {
        self.failed_count += 1;
        self.printResource(&.{ ANSI.BOLD, ANSI.RED }, "✗", null, null);
        self.clearResource();
        self.printFailure(failure);
        try self.flush();
    }

    /// Captured stderr is shown separately, so drop the inlined copy.
    fn failureMessage(failure: ResourceFailure) []const u8 {
        if (failure.stderr == null) return failure.message;
        const end = std.mem.indexOf(u8, failure.message, "; stderr:") orelse failure.message.len;
        return failure.message[0..end];
    }

    fn printFailure(self: *Self, failure: ResourceFailure) void {
        const detail_indent = failure.depth + 2;
        const message = failureMessage(failure);
        const message_includes_title = std.mem.indexOf(u8, message, failure.error_name) != null;
        self.printIndent(detail_indent);
        self.region.print("{s}{s}Error: {s}{s}\n", .{
            self.style(ANSI.BOLD),
            self.style(ANSI.RED),
            if (message_includes_title) message else failure.error_name,
            self.style(ANSI.RESET),
        });
        if (!message_includes_title) self.printText(failure.depth + 2, message);

        if (failure.command) |command| {
            self.printIndent(detail_indent);
            self.region.print("{s}Command:{s}\n", .{ self.style(ANSI.BOLD), self.style(ANSI.RESET) });
            self.printText(failure.depth + 2, command);
        }

        if (failure.stdout != null or failure.stderr != null) {
            self.printIndent(detail_indent);
            self.region.print("{s}Output:{s}\n", .{ self.style(ANSI.BOLD), self.style(ANSI.RESET) });
            if (failure.stdout) |stdout| {
                self.printIndent(detail_indent + 1);
                self.region.print("{s}stdout:{s}\n", .{ self.style(ANSI.DIM), self.style(ANSI.RESET) });
                self.printText(failure.depth + 3, stdout);
            }
            if (failure.stderr) |stderr| {
                self.printIndent(detail_indent + 1);
                self.region.print("{s}stderr:{s}\n", .{ self.style(ANSI.RED), self.style(ANSI.RESET) });
                self.printText(failure.depth + 3, stderr);
            }
        }
        if (failure.backtrace) |backtrace| {
            self.printIndent(detail_indent);
            self.region.print("{s}Backtrace:{s}\n", .{ self.style(ANSI.BOLD), self.style(ANSI.RESET) });
            self.printText(failure.depth + 2, backtrace);
        }
    }

    /// Show notification
    pub fn showNotification(self: *Self, source_id: []const u8, target: []const u8, action: []const u8) !void {
        self.printIndent(1);
        self.region.print("- notify {s} -> {s} ({s})\n", .{ source_id, target, action });
        self.at_gap = false;
    }

    pub fn markRunFailed(self: *Self) void {
        self.run_failed = true;
    }

    pub fn failureCheckpoint(self: *const Self) usize {
        return self.failed_count;
    }

    /// Reclassify failures raised and handled inside a successful task action.
    /// The resource row remains visible as a failure, but it no longer makes the
    /// overall task run fail.
    pub fn handleFailuresSince(self: *Self, checkpoint: usize) void {
        if (self.failed_count <= checkpoint) return;
        self.handled_failure_count += self.failed_count - checkpoint;
        self.failed_count = checkpoint;
    }

    /// Show the final result, e.g. "Provisioning complete in 1.234s - ...".
    pub fn showSummary(self: *Self, label: []const u8) !void {
        const summary = try self.formatSummary(label, self.elapsedMs());
        defer self.allocator.free(summary);
        const succeeded = self.didSucceed();
        const format = "{s}{s}{s} {s}";
        const args = .{
            self.style(if (succeeded) ANSI.BRIGHT_GREEN else ANSI.RED),
            if (succeeded) "✓" else "✗",
            self.style(ANSI.RESET),
            summary,
        };
        self.region.print("\n" ++ format ++ "\n", args);
        self.at_gap = false;
        self.clearResource();
        try self.flush();
    }

    fn formatSummary(self: *const Self, label: []const u8, elapsed_ms: u64) ![]u8 {
        var text: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer text.deinit();
        const writer = &text.writer;
        try writer.print("{s} {s} in {d}.{d:0>3}s - {d} updated, {d} up to date, {d} skipped", .{
            label,
            if (self.didSucceed()) "complete" else "failed",
            elapsed_ms / std.time.ms_per_s,
            elapsed_ms % std.time.ms_per_s,
            self.updated_count,
            self.up_to_date_count,
            self.skipped_count,
        });
        if (self.failed_count > 0) try writer.print(", {d} failed", .{self.failed_count});
        if (self.handled_failure_count > 0) {
            try writer.print(", {d} handled failure{s}", .{ self.handled_failure_count, if (self.handled_failure_count == 1) "" else "s" });
        }
        return text.toOwnedSlice();
    }

    /// Animate the timer. Called frequently while a resource is running.
    pub fn update(self: *Self) !void {
        if (!self.region.live) return;
        if (!self.region.dirty and now() - self.last_draw < SPINNER_INTERVAL_NS) return;
        try self.draw();
    }

    /// Output is written directly until the timer enables the live area.
    fn flush(self: *Self) !void {
        if (self.region.live) try self.draw();
    }

    /// Write queued output and redraw the running resource and timer. They are only
    /// shown while a resource runs, so output written directly to stderr between resources
    /// cannot be erased by a later redraw.
    fn draw(self: *Self) !void {
        self.last_draw = now();
        const label = self.resource_label orelse return self.region.render(&.{});

        const elapsed_ms = self.elapsedMs();
        const frame = SPINNER_FRAMES[elapsed_ms * std.time.ns_per_ms / SPINNER_INTERVAL_NS % SPINNER_FRAMES.len];
        var buffer: [64]u8 = undefined;
        const timer = try std.fmt.bufPrint(&buffer, "{s} ⏱️ Elapsed: {d}.{d:0>3}s", .{ frame, elapsed_ms / std.time.ms_per_s, elapsed_ms % std.time.ms_per_s });
        const running = try self.allocator.print(" {s} {s} action {s}", .{ frame, label, self.resource_action orelse "" });
        defer self.allocator.free(running);
        try self.region.render(&.{ running, timer });
    }
};

/// Display whose output is captured instead of written to stderr.
const TestDisplay = struct {
    output: std.Io.Writer.Allocating,
    display: ModernProvisionDisplay,

    fn create(mode: OutputMode, live: bool) !*TestDisplay {
        const self = try std.testing.allocator.create(TestDisplay);
        self.output = .init(std.testing.allocator);
        self.display = try .init(std.testing.allocator, mode);
        self.display.colorize = false;
        self.display.region.live = live;
        self.display.region.capture = &self.output.writer;
        self.display.region.fixed_size = .{ .cols = 80, .rows = 24 };
        self.display.start_time = ModernProvisionDisplay.now();
        return self;
    }

    fn destroy(self: *TestDisplay) void {
        self.display.deinit();
        self.output.deinit();
        std.testing.allocator.destroy(self);
    }
};

test "counter pads to the total and grows with added runs" {
    const t = try TestDisplay.create(.plain, false);
    defer t.destroy();
    var buffer: [64]u8 = undefined;

    t.display.executed_count = 3;
    t.display.addNotifiedRun();
    try std.testing.expectEqualStrings("[3]", t.display.formatCounter(&buffer));
    t.display.setTotalResources(9);
    t.display.addNotifiedRun();
    try std.testing.expectEqualStrings("[ 3/10]", t.display.formatCounter(&buffer));

    t.display.executed_count = 10;
    try t.display.startResource("file", "/tmp/late", "create", 0, &.{});
    try std.testing.expectEqualStrings("[11/11]", t.display.formatCounter(&buffer));
}

test "unified diff lines use semantic terminal colors" {
    const diff =
        \\diff --git a/config b/config
        \\index 1111111..2222222 100644
        \\--- a/config
        \\+++ b/config
        \\@@ -1 +1 @@
        \\-old
        \\+new
    ;
    try std.testing.expect(ModernProvisionDisplay.isUnifiedDiff(diff));
    try std.testing.expectEqualStrings(ANSI.DIM, ModernProvisionDisplay.diffLineStyle("diff --git a/config b/config"));
    try std.testing.expectEqualStrings(ANSI.DIM, ModernProvisionDisplay.diffLineStyle("index 1111111..2222222 100644"));
    try std.testing.expectEqualStrings(ANSI.RED, ModernProvisionDisplay.diffLineStyle("--- a/config"));
    try std.testing.expectEqualStrings(ANSI.RED, ModernProvisionDisplay.diffLineStyle("-old"));
    try std.testing.expectEqualStrings(ANSI.GREEN, ModernProvisionDisplay.diffLineStyle("+++ b/config"));
    try std.testing.expectEqualStrings(ANSI.GREEN, ModernProvisionDisplay.diffLineStyle("+new"));
    try std.testing.expectEqualStrings(ANSI.MAGENTA, ModernProvisionDisplay.diffLineStyle("@@ -1 +1 @@"));
    try std.testing.expectEqualStrings("", ModernProvisionDisplay.diffLineStyle(" unchanged"));
}

test "summary separates up-to-date resources from skipped ones" {
    const t = try TestDisplay.create(.pretty, false);
    defer t.destroy();
    for ([_]?[]const u8{ null, "up to date", "signature valid", "skipped due to only_if", "skipped due to action :nothing" }) |reason| {
        try t.display.startResource("file", "/tmp/a", "create", 0, &.{});
        try t.display.resourceSkipped("create", reason);
    }
    try t.display.startResource("file", "/tmp/b", "create", 0, &.{});
    try t.display.resourceUpdated("file", "create", null);

    const summary = try t.display.formatSummary("Provisioning", 5210);
    defer std.testing.allocator.free(summary);
    try std.testing.expectEqualStrings("Provisioning complete in 5.210s - 1 updated, 3 up to date, 2 skipped", summary);

    t.display.failed_count = 3;
    t.display.handleFailuresSince(1);
    const failed = try t.display.formatSummary("Task run", 7);
    defer std.testing.allocator.free(failed);
    try std.testing.expectEqualStrings("Task run failed in 0.007s - 1 updated, 3 up to date, 2 skipped, 1 failed, 2 handled failures", failed);
}

test "plain output never enables the live area" {
    for ([_]OutputMode{ .pretty, .plain }) |mode| {
        const t = try TestDisplay.create(mode, false);
        defer t.destroy();
        t.display.terminal = true;
        try t.display.startTimer(ModernProvisionDisplay.now());
        try std.testing.expectEqual(mode != .plain, t.display.region.live);
    }
}

test "pretty output keeps the timer below a running resource" {
    const t = try TestDisplay.create(.pretty, true);
    defer t.destroy();

    try t.display.startResource("execute", "build", "run", 0, &.{});
    try std.testing.expect(std.mem.startsWith(u8, t.output.written()[" ⠋".len..], " [1]  execute[build] action run\n"));
    try std.testing.expect(std.mem.indexOf(u8, t.output.written(), "Elapsed: ") != null);

    t.output.clearRetainingCapacity();
    try t.display.resourceUpdated("execute", "run", null);
    try std.testing.expectEqualStrings("\x1b[2F\x1b[J ✓ [1]  execute[build] action run (updated)\n", t.output.written());
}

test "a direct write survives resource completion and the next timer starts" {
    const t = try TestDisplay.create(.pretty, true);
    defer t.destroy();
    try t.display.startResource("ruby_block", "report", "run", 0, &.{});
    try t.display.prepareForDirectOutput();
    try std.testing.expect(std.mem.endsWith(u8, t.output.written(), "\x1b[2F\x1b[J ▸ [1]  ruby_block[report] action run\n"));
    t.output.clearRetainingCapacity();
    try t.output.writer.writeAll("direct output\n");
    try t.display.resourceUpdated("ruby_block", "run", null);
    try std.testing.expectEqualStrings("direct output\n ✓ [1]  ruby_block[report] action run (updated)\n", t.output.written());
    try t.display.startResource("execute", "next", "run", 0, &.{});
    try std.testing.expect(std.mem.indexOf(u8, t.output.written(), "Elapsed: ") != null);
}

test "non-live output announces a silent resource before it finishes" {
    for ([_]OutputMode{ .pretty, .plain }) |mode| {
        const t = try TestDisplay.create(mode, false);
        defer t.destroy();
        try t.display.startResource("execute", "wait", "run", 0, &.{});
        try std.testing.expectEqualStrings(" ▸ [1]  execute[wait] action run\n", t.output.written());
        try t.display.printCommandLine(.stdout, "ready");
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, t.output.written(), "execute[wait]"));
    }
}

test "failures expand captured command diagnostics" {
    const t = try TestDisplay.create(.plain, false);
    defer t.destroy();

    try t.display.startResource("execute", "compile", "run", 0, &.{});
    try t.display.resourceError(.{
        .resource_type = "execute",
        .resource_name = "compile",
        .action = "run",
        .depth = 0,
        .error_name = "Command failed",
        .message = "command exited with status 1; stderr: compile failed",
        .command = "cc main.c",
        .stdout = "compiling main.c\n",
        .stderr = "compile failed\n",
        .backtrace = "Holafile:12",
    });
    try std.testing.expectEqualStrings(
        \\ ▸ [1]  execute[compile] action run
        \\ ✗ [1]  execute[compile] action run
        \\    Error: Command failed
        \\      command exited with status 1
        \\    Command:
        \\      cc main.c
        \\    Output:
        \\      stdout:
        \\        compiling main.c
        \\      stderr:
        \\        compile failed
        \\    Backtrace:
        \\      Holafile:12
        \\
    , t.output.written());
}

test "unchanged resources are pale green and skipped ones only dim" {
    const t = try TestDisplay.create(.plain, false);
    defer t.destroy();
    t.display.colorize = true;

    try t.display.startResource("file", "/a", "create", 0, &.{});
    try t.display.resourceSkipped("create", null);
    try t.display.startResource("file", "/b", "create", 0, &.{});
    try t.display.resourceSkipped("create", "skipped due to only_if");
    try std.testing.expectEqualStrings(
        " ▸ [1]  file[/a] action create\n" ++
            ANSI.DIM ++ ANSI.GREEN ++ " ○ [1]  file[/a] action create (up to date)" ++ ANSI.RESET ++ "\n" ++
            " ▸ [2]  file[/b] action create\n" ++
            ANSI.DIM ++ " ○ [2]  file[/b] action create (skipped due to only_if)" ++ ANSI.RESET ++ "\n",
        t.output.written(),
    );
}

test "output lists every resource with its status" {
    const t = try TestDisplay.create(.pretty, false);
    defer t.destroy();

    t.display.setTotalResources(12);
    try t.display.showSection("Applying configuration");
    try t.display.startResource("file", "/etc/app", "create", 0, &.{});
    try t.display.resourceUpdated("file", "create", "+new");
    try t.display.startResource("file", "/etc/same", "create", 0, &.{});
    try t.display.resourceSkipped("create", null);
    try t.display.startResource("execute", "build", "run", 0, &.{});
    try t.display.printCommandLine(.stdout, "building");
    try t.display.resourceUpdated("execute", "run", "building");
    try t.display.startResource("execute", "reload", "nothing", 0, &.{});
    try t.display.resourceSkipped("nothing", "skipped due to action :nothing");

    try std.testing.expectEqualStrings(
        \\
        \\› Applying configuration
        \\
        \\ ▸ [ 1/12]  file[/etc/app] action create
        \\ ✓ [ 1/12]  file[/etc/app] action create (updated)
        \\    +new
        \\ ▸ [ 2/12]  file[/etc/same] action create
        \\ ○ [ 2/12]  file[/etc/same] action create (up to date)
        \\ ▸ [ 3/12]  execute[build] action run
        \\    [stdout] building
        \\ ✓ [ 3/12]  execute[build] action run (updated)
        \\ ▸ [ 4/12]  execute[reload] action nothing
        \\ ○ [ 4/12]  execute[reload] action nothing (skipped due to action :nothing)
        \\
    , t.output.written());
}
