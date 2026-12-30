//! Terminal output split into append-only history and a transient live area.
//!
//! History lines are written exactly once and then belong to the scrollback.
//! Only the live area at the bottom is ever erased and redrawn. It is clipped
//! to the terminal so that erasing it can never miss rows that wrapped or
//! scrolled away. When stderr is not a terminal the live area is disabled and
//! only history is written, without any cursor control sequences.
const std = @import("std");
const global_io = @import("global_io.zig");

pub const Size = struct {
    cols: usize = 80,
    rows: usize = 24,
};

const RESET = "\x1b[0m";

pub const LiveRegion = struct {
    /// Destination for tests; stderr when null.
    capture: ?*std.Io.Writer = null,
    /// Fixed terminal size for tests; queried from stderr when null.
    fixed_size: ?Size = null,
    live: bool,
    /// Whether text was queued since the last render.
    dirty: bool = false,
    pending: std.Io.Writer.Allocating,
    /// Display width of every live line currently on screen.
    drawn_widths: std.ArrayList(usize) = .empty,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, live: bool) Self {
        return .{ .live = live, .pending = .init(allocator) };
    }

    /// Writes outstanding history and erases the live area.
    pub fn deinit(self: *Self) void {
        self.render(&.{}) catch {};
        self.drawn_widths.deinit(self.pending.allocator);
        self.pending.deinit();
    }

    /// Append history text. With a live area it is queued for the next render,
    /// by which time every line must be complete.
    pub fn print(self: *Self, comptime fmt: []const u8, args: anytype) void {
        if (self.live) {
            self.pending.writer.print(fmt, args) catch {};
            self.dirty = true;
        } else {
            self.write(fmt, args);
        }
    }

    fn write(self: *Self, comptime fmt: []const u8, args: anytype) void {
        if (self.capture) |writer| {
            writer.print(fmt, args) catch {};
        } else {
            std.debug.print(fmt, args);
        }
    }

    /// Write queued history, then replace the live area with `lines`.
    pub fn render(self: *Self, lines: []const []const u8) !void {
        const allocator = self.pending.allocator;
        self.dirty = false;
        if (!self.live) {
            if (self.pending.written().len > 0) self.write("{s}", .{self.pending.written()});
            self.pending.clearRetainingCapacity();
            return;
        }
        if (lines.len == 0 and self.drawn_widths.items.len == 0 and self.pending.written().len == 0) return;

        const size = self.terminalSize();
        const max_rows = size.rows -| 1;
        // The last column stays empty so no terminal enters its wrap state.
        const max_cols = size.cols -| 1;

        var frame: std.Io.Writer.Allocating = .init(allocator);
        defer frame.deinit();
        const writer = &frame.writer;

        const erase_rows = @min(self.drawnRows(size.cols), max_rows);
        if (erase_rows > 0) try writer.print("\x1b[{d}F\x1b[J", .{erase_rows});
        try writer.writeAll(self.pending.written());

        // The most important line (the active resource) comes last.
        const visible = lines[lines.len -| max_rows..];
        self.drawn_widths.clearRetainingCapacity();
        try self.drawn_widths.ensureTotalCapacity(allocator, visible.len);
        for (visible) |line| {
            self.drawn_widths.appendAssumeCapacity(try writeClipped(writer, line, max_cols));
            try writer.writeByte('\n');
        }

        self.pending.clearRetainingCapacity();
        self.write("{s}", .{frame.written()});
    }

    /// Rows occupied by the live area, accounting for lines that a terminal
    /// re-wrapped because it became narrower since they were drawn.
    fn drawnRows(self: *const Self, cols: usize) usize {
        var rows: usize = 0;
        for (self.drawn_widths.items) |width| {
            rows += @max(1, std.math.divCeil(usize, width, @max(cols, 1)) catch 1);
        }
        return rows;
    }

    fn terminalSize(self: *const Self) Size {
        if (self.fixed_size) |size| return size;
        var winsize: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        const result = global_io.io().operate(.{ .device_io_control = .{
            .file = .stderr(),
            .code = std.posix.T.IOCGWINSZ,
            .arg = &winsize,
        } }) catch return .{};
        if (result.device_io_control < 0 or winsize.col == 0 or winsize.row == 0) return .{};
        return .{ .cols = winsize.col, .rows = winsize.row };
    }
};

/// Write `text` on a single row of at most `max_cols` cells and return its
/// width. SGR sequences are kept; other control characters become spaces.
fn writeClipped(writer: *std.Io.Writer, text: []const u8, max_cols: usize) !usize {
    var width: usize = 0;
    var styled = false;
    var index: usize = 0;
    while (index < text.len) {
        if (sgrLength(text[index..])) |length| {
            try writer.writeAll(text[index..][0..length]);
            styled = true;
            index += length;
            continue;
        }

        const length = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
        const end = @min(index + length, text.len);
        const sequence = text[index..end];
        const codepoint: ?u21 = if (std.unicode.utf8ValidateSlice(sequence)) try std.unicode.utf8Decode(sequence) else null;
        const glyph: []const u8 = if (codepoint) |cp|
            (if (isControl(cp)) " " else sequence)
        else
            "?";
        const cells: usize = if (codepoint) |cp| (if (isControl(cp)) 1 else codepointWidth(cp)) else 1;
        if (width + cells > max_cols) break;
        try writer.writeAll(glyph);
        width += cells;
        index = if (codepoint == null) index + 1 else end;
    }
    if (styled) try writer.writeAll(RESET);
    return width;
}

fn sgrLength(text: []const u8) ?usize {
    if (!std.mem.startsWith(u8, text, "\x1b[")) return null;
    for (text[2..], 2..) |byte, index| {
        if (byte == 'm') return index + 1;
        if (!std.ascii.isDigit(byte) and byte != ';') return null;
    }
    return null;
}

fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0);
}

/// Conservative cell width: ambiguous wide ranges count as two, because
/// overestimating only clips early while underestimating would wrap.
fn codepointWidth(cp: u21) usize {
    return switch (cp) {
        0x0300...0x036f, 0x200b...0x200f, 0xfe00...0xfe0f => 0,
        0x1100...0x115f,
        0x2e80...0xa4cf,
        0xac00...0xd7a3,
        0xf900...0xfaff,
        0xfe30...0xfe6f,
        0xff00...0xff60,
        0xffe0...0xffe6,
        0x1f000...0x1faff,
        0x20000...0x3fffd,
        => 2,
        else => 1,
    };
}

/// Minimal terminal model: enough to prove that history survives redraws.
const TestScreen = struct {
    allocator: std.mem.Allocator,
    size: Size,
    lines: std.ArrayList(std.ArrayList(u8)) = .empty,
    row: usize = 0,

    fn deinit(self: *TestScreen) void {
        for (self.lines.items) |*line| line.deinit(self.allocator);
        self.lines.deinit(self.allocator);
    }

    fn feed(self: *TestScreen, bytes: []const u8) !void {
        var index: usize = 0;
        while (index < bytes.len) {
            while (self.lines.items.len <= self.row) try self.lines.append(self.allocator, .empty);
            if (std.mem.startsWith(u8, bytes[index..], "\x1b[")) {
                var end = index + 2;
                while (!std.ascii.isAlphabetic(bytes[end])) end += 1;
                switch (bytes[end]) {
                    // The cursor cannot move above the visible screen.
                    'F' => {
                        const up = try std.fmt.parseInt(usize, bytes[index + 2 .. end], 10);
                        const top = self.lines.items.len -| self.size.rows;
                        self.row = @max(top, self.row -| up);
                    },
                    'J' => for (self.lines.items[self.row..]) |*line| line.clearRetainingCapacity(),
                    'm' => {},
                    else => return error.UnexpectedSequence,
                }
                index = end + 1;
                continue;
            }
            if (bytes[index] == '\n') {
                self.row += 1;
            } else {
                if (self.lines.items[self.row].items.len >= self.size.cols) {
                    self.row += 1;
                    continue;
                }
                try self.lines.items[self.row].append(self.allocator, bytes[index]);
            }
            index += 1;
        }
    }

    fn count(self: *const TestScreen, text: []const u8) usize {
        var total: usize = 0;
        for (self.lines.items) |line| total += @intFromBool(std.mem.eql(u8, line.items, text));
        return total;
    }
};

test "history is written once even when it exceeds the terminal height" {
    const allocator = std.testing.allocator;
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const size: Size = .{ .cols = 20, .rows = 5 };
    var region = LiveRegion.init(allocator, true);
    region.capture = &output.writer;
    region.fixed_size = size;

    const long_line = "a live line that is much wider than the terminal";
    region.print("heading\n", .{});
    for (0..30) |index| {
        try region.render(&.{ long_line, long_line });
        region.print("row {d}\n", .{index});
        // More live lines than the terminal can show.
        try region.render(&@as([8][]const u8, @splat(long_line)));
    }
    region.deinit();

    var screen: TestScreen = .{ .allocator = allocator, .size = size };
    defer screen.deinit();
    try screen.feed(output.written());
    try std.testing.expectEqual(@as(usize, 1), screen.count("heading"));
    for (0..30) |index| {
        var buffer: [16]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 1), screen.count(try std.fmt.bufPrint(&buffer, "row {d}", .{index})));
    }
    for (screen.lines.items) |line| {
        try std.testing.expect(std.mem.indexOf(u8, line.items, "live") == null);
    }
}

test "narrowing the terminal accounts for re-wrapped live lines" {
    var region = LiveRegion.init(std.testing.allocator, true);
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    region.capture = &output.writer;
    region.fixed_size = .{ .cols = 40, .rows = 24 };
    defer region.deinit();

    try region.render(&.{&@as([30]u8, @splat('x'))});
    region.fixed_size = .{ .cols = 10, .rows = 24 };
    output.clearRetainingCapacity();
    try region.render(&.{});
    try std.testing.expectEqualStrings("\x1b[3F\x1b[J", output.written());
}

test "non-live output contains history without control sequences" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var region = LiveRegion.init(std.testing.allocator, false);
    region.capture = &output.writer;
    defer region.deinit();

    try region.render(&.{"spinner"});
    region.print("done\n", .{});
    try region.render(&.{"spinner"});
    try std.testing.expectEqualStrings("done\n", output.written());
}

test "clipping respects cell width, styles and control characters" {
    const cases = [_]struct { text: []const u8, cols: usize, expected: []const u8, width: usize }{
        .{ .text = "abcdef", .cols = 4, .expected = "abcd", .width = 4 },
        .{ .text = "中文字", .cols = 5, .expected = "中文", .width = 4 },
        .{ .text = "\x1b[2mabc\x1b[0m", .cols = 2, .expected = "\x1b[2mab\x1b[0m", .width = 2 },
        .{ .text = "a\nb\x1b[2Jc", .cols = 20, .expected = "a b [2Jc", .width = 8 },
        .{ .text = "a\xffb", .cols = 20, .expected = "a?b", .width = 3 },
    };
    for (cases) |case| {
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        try std.testing.expectEqual(case.width, try writeClipped(&output.writer, case.text, case.cols));
        try std.testing.expectEqualStrings(case.expected, output.written());
    }
}
