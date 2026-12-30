const std = @import("std");
const global_io = @import("global_io.zig");
const Session = @import("provision.zig").Session;
const Display = @import("modern_provision_display.zig").ModernProvisionDisplay;

fn now() i96 {
    return std.Io.Timestamp.now(global_io.io(), .awake).toNanoseconds();
}

fn resources(allocator: std.mem.Allocator, count: usize, subscribed: bool) !void {
    const session = try Session.open(allocator, .{});
    defer session.close();
    const script = try allocator.print(
        \\n = {d}
        \\n.times do |i|
        \\  execute "item-#{{i}}" do
        \\    action :nothing
        \\    {s}
        \\  end
        \\end
    , .{ count, if (subscribed) "subscribes :run, \"execute[item-#{(i+1)%n}]\", :delayed" else "" });
    defer allocator.free(script);
    const start = now();
    try session.evalString(script);
    const registered = now();
    try session.runner.resolveSubscriptions();
    const resolved = now();
    if (session.runner.registry.items().len != count) return error.WrongResourceCount;
    for (session.runner.registry.items()) |item| {
        if (item.notifications.items.len != @as(usize, @intFromBool(subscribed))) return error.WrongNotificationCount;
    }
    std.debug.print("{d} {d}\n", .{ registered - start, resolved - registered });
}

fn delayed(allocator: std.mem.Allocator, count: usize) !void {
    const session = try Session.open(allocator, .{});
    defer session.close();
    const script = try allocator.print(
        \\ruby_block 'source' do
        \\  block {{ true }}
        \\  2.times do
        \\    {d}.times do |i|
        \\      notifies :run, "execute[item-#{{i}}]", :delayed
        \\    end
        \\  end
        \\end
    , .{count});
    defer allocator.free(script);
    try session.evalString(script);
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var display = try Display.init(allocator, .plain);
    defer display.deinit();
    display.region.capture = &output.writer;
    session.runner.attachDisplay(&display);
    defer session.runner.detachDisplay();
    const start = now();
    try session.runner.convergeFrom(0);
    const elapsed = now() - start;
    if (session.runner.notifications.delayedCount() != count) return error.WrongNotificationCount;
    std.debug.print("{d}\n", .{elapsed});
}

fn render(allocator: std.mem.Allocator, count: usize, live: bool) !void {
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var display = try Display.init(allocator, if (live) .pretty else .plain);
    defer display.deinit();
    display.region.fixed_size = .{ .cols = 100, .rows = 24 };
    display.region.capture = &output.writer;
    display.terminal = live;
    display.colorize = live;
    try display.startTimer(now());
    try display.startResource("execute", "stream", "run", 0, &.{});
    const start = now();
    for (0..count) |_| {
        try display.printCommandLine(.stdout, "benchmark output");
        try display.update();
    }
    try display.prepareForDirectOutput();
    const elapsed = now() - start;
    if (std.mem.count(u8, output.written(), "benchmark output") != count) return error.WrongLineCount;
    std.debug.print("{d}\n", .{elapsed});
}

pub fn main(init: std.process.Init) !void {
    global_io.set(init.io);
    global_io.setEnviron(init.environ_map);
    @import("json.zig").setAllocator(init.gpa);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.InvalidArguments;
    const mode = std.meta.stringToEnum(enum { register, subscribe, delayed, plain, live }, args[1]) orelse return error.InvalidMode;
    const count = try std.fmt.parseInt(usize, args[2], 10);
    switch (mode) {
        .register, .subscribe => try resources(init.gpa, count, mode == .subscribe),
        .delayed => try delayed(init.gpa, count),
        .plain, .live => try render(init.gpa, count, mode == .live),
    }
}
