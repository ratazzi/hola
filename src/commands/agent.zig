const std = @import("std");
const curl = @import("../curl.zig");
const common = @import("common.zig");
const State = @import("agent_state.zig");
const clap = @import("clap");
const http = @import("../http.zig");
const provision_cmd = @import("provision.zig");
const provision = @import("../provision.zig");
const base_resource = @import("../base_resource.zig");
const node_info = @import("../node_info.zig");
const global_io = @import("../global_io.zig");

const params = clap.parseParamsComptime(
    \\-h, --help                 Show help for agent
    \\-n, --node-name <NAME>     Node name (default: hostname)
    \\-m, --mode <MODE>          Mode: ws (default, alias: sse) or watch
    \\-i, --interval <SECONDS>   Watch polling interval in seconds (default: 10)
    \\-c, --callback <URL>       Default callback URL (overridden by event)
    \\    --client-cert <PATH>   Client certificate for mTLS
    \\    --client-key <PATH>    Client private key for mTLS
    \\    --ws-heartbeat         Enable heartbeats with a v1 hub (always on with v2)
    \\<endpoint>                  Endpoint URL
    \\
);

const parsers = .{
    .endpoint = clap.parsers.string,
    .URL = clap.parsers.string,
    .NAME = clap.parsers.string,
    .MODE = clap.parsers.string,
    .PATH = clap.parsers.string,
    .SECONDS = clap.parsers.int(u32, 10),
};

const INITIAL_BACKOFF_MS: u64 = 1000;
const MAX_BACKOFF_MS: u64 = 30_000;
/// Application-level heartbeat: send "ping" this often; the hub's Durable
/// Object auto-responds "pong" (setWebSocketAutoResponse), proving the full
/// agent -> edge -> DO path is alive, not just the TCP hop to the proxy.
const WS_PING_INTERVAL_MS: i64 = 30_000;
/// If nothing (pong, task, control frame) arrives for this long, the stream
/// is considered dead and we reconnect.
const WS_IDLE_TIMEOUT_MS: i64 = 90_000;
const WS_POLL_TIMEOUT_MS: i32 = 1_000;
const WS_RECV_CHUNK_SIZE: usize = 4096;
const WS_MAX_MESSAGE_SIZE: usize = 4 * 1024 * 1024;
const DEFAULT_WATCH_INTERVAL: u32 = 10;
const AGENT_CALLBACK_TIMEOUT_S: u32 = 60;
const AGENT_POLL_TIMEOUT_S: u32 = 60;

// -- Shared task handling --

/// Parse ISO 8601 UTC timestamp (e.g. "2026-03-11T12:00:00Z") to epoch seconds.
fn parseIso8601(s: []const u8) !i64 {
    if (s.len < 20 or std.ascii.toUpper(s[s.len - 1]) != 'Z') return error.InvalidFormat;
    if (s.len > 20) {
        if (s[19] != '.' or s.len < 22) return error.InvalidFormat;
        for (s[20 .. s.len - 1]) |c| if (!std.ascii.isDigit(c)) return error.InvalidFormat;
    }
    if (s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != 't') or s[13] != ':' or s[16] != ':')
        return error.InvalidFormat;

    const year = std.fmt.parseInt(i32, s[0..4], 10) catch return error.InvalidFormat;
    const month = std.fmt.parseInt(u8, s[5..7], 10) catch return error.InvalidFormat;
    const day = std.fmt.parseInt(u8, s[8..10], 10) catch return error.InvalidFormat;
    const hour = std.fmt.parseInt(u8, s[11..13], 10) catch return error.InvalidFormat;
    const min = std.fmt.parseInt(u8, s[14..16], 10) catch return error.InvalidFormat;
    const sec = std.fmt.parseInt(u8, s[17..19], 10) catch return error.InvalidFormat;

    if (year < 1970 or month < 1 or month > 12 or day < 1 or day > 31) return error.InvalidFormat;
    if (hour > 23 or min > 59 or sec > 59) return error.InvalidFormat;

    // Days from year 1970 to start of given year
    var days: i64 = 0;
    var y: i32 = 1970;
    while (y < year) : (y += 1) {
        days += if (@mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0)) @as(i64, 366) else 365;
    }

    // Days from start of year to start of given month
    const month_days = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    const leap: bool = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    if (day > month_days[month - 1] + @as(u8, @intFromBool(leap and month == 2))) return error.InvalidFormat;
    var m: u8 = 1;
    while (m < month) : (m += 1) {
        days += month_days[m - 1];
        if (m == 2 and leap) days += 1;
    }
    days += day - 1;

    return days * 86400 + @as(i64, hour) * 3600 + @as(i64, min) * 60 + sec;
}

const Agent = struct {
    allocator: std.mem.Allocator,
    origin: http.Origin,
    node_name: []const u8,
    default_callback: ?[]const u8,
    /// WebSocket v2 only. Null in watch mode or without a state directory.
    state: ?State,
    v1_heartbeat: bool = false,
};

fn handleTaskJson(agent: *Agent, data: []const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, agent.allocator, data, .{}) catch |err| {
        std.debug.print("[agent] failed to parse task: {}\n", .{err});
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const obj = parsed.value.object;
    checkDeadline(obj, "expires_at") catch |err| {
        std.debug.print("[agent] skipping task: {}\n", .{err});
        return;
    };
    const url = getStringField(obj, "url") orelse {
        std.debug.print("[agent] task missing script URL\n", .{});
        return;
    };
    const callback = getStringField(obj, "callback") orelse agent.default_callback;
    runTaskWithCallback(agent, data, obj, url, null, callback);
}

fn runTaskWithCallback(agent: *Agent, data: []const u8, obj: std.json.ObjectMap, url: []const u8, body: ?[]const u8, callback: ?[]const u8) void {
    const allocator = agent.allocator;
    base_resource.clearProvisionErrorDetail();
    var failure: ?provision.ProvisionResult = null;
    defer if (failure) |*partial| partial.deinit(allocator);
    var result = executeScript(agent, obj, url, body, &failure) catch |err| {
        if (callback) |cb| sendCallback(agent, cb, data, "error", @errorName(err), base_resource.getProvisionErrorDetail(), if (failure) |*partial| partial else null);
        return;
    };
    defer result.deinit(allocator);
    if (callback) |cb| sendCallback(agent, cb, data, "ok", null, null, &result);
}

fn checkDeadline(obj: std.json.ObjectMap, field: []const u8) !void {
    const value = obj.get(field) orelse return;
    if (value == .null) return;
    if (value != .string) return error.InvalidDeadline;
    const deadline = parseIso8601(value.string) catch return error.InvalidDeadline;
    if (std.Io.Timestamp.now(global_io.io(), .real).toSeconds() >= deadline) return error.TaskExpired;
}

fn bag(allocator: std.mem.Allocator, obj: std.json.ObjectMap, name: []const u8) !?[]u8 {
    const value = obj.get(name) orelse return null;
    if (value == .null) return null;
    if (value != .object) return error.InvalidTask;
    return try allocator.print("{f}", .{std.json.fmt(value, .{})});
}

/// Log the start and outcome of a task in every mode.
fn executeScript(agent: *Agent, obj: std.json.ObjectMap, reference: []const u8, body: ?[]const u8, failure: *?provision.ProvisionResult) !provision.ProvisionResult {
    const id = getStringField(obj, "id") orelse "none";
    var url_buf: [512]u8 = undefined;
    std.debug.print("[agent] task={s} action={s} phase={s} running {s}\n", .{
        id,
        getStringField(obj, "action") orelse "none",
        getStringField(obj, "phase") orelse "all",
        http.maskUrlPassword(reference, &url_buf),
    });
    const result = fetchAndRun(agent, obj, reference, body, failure) catch |err| {
        std.debug.print("[agent] task={s} failed: {s}: {s}\n", .{ id, @errorName(err), base_resource.getProvisionErrorDetail() orelse "no details" });
        return err;
    };
    std.debug.print("[agent] task={s} ok: {d} updated, {d} skipped, {d} failed in {d}ms\n", .{ id, result.updated_count, result.skipped_count, result.failed_count, result.duration_ms });
    return result;
}

fn fetchAndRun(agent: *Agent, obj: std.json.ObjectMap, reference: []const u8, body: ?[]const u8, failure: *?provision.ProvisionResult) !provision.ProvisionResult {
    const allocator = agent.allocator;
    const phase = getStringField(obj, "phase");
    if (obj.contains("phase") and (phase == null or phase.?.len == 0)) return error.InvalidPhase;
    const data = try bag(allocator, obj, "params");
    defer if (data) |json| allocator.free(json);
    const secrets = try bag(allocator, obj, "secrets");
    defer if (secrets) |json| allocator.free(json);
    const opts = provision.Options{ .script_path = reference, .phase = phase, .params_json = data, .secrets_json = secrets, .origin = agent.origin, .failure = failure };
    if (body) |bytes| return provision_cmd.runDownloaded(allocator, bytes, opts);
    const url = try agent.origin.resolve(allocator, reference);
    defer allocator.free(url);
    const script = try common.fetch(allocator, agent.origin, url);
    defer allocator.free(script);
    return provision_cmd.runDownloaded(allocator, script, opts);
}

/// Cut `s` to at most `max` bytes without splitting a UTF-8 sequence.
fn truncateUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

/// JSON string value for text from commands or files. std.json writes invalid
/// UTF-8 as an array of bytes, so replace bad sequences with U+FFFD.
fn textValue(aa: std.mem.Allocator, s: []const u8) !std.json.Value {
    if (std.unicode.utf8ValidateSlice(s)) return .{ .string = s };
    return .{ .string = try aa.print("{f}", .{std.unicode.fmtUtf8(s)}) };
}

fn getStringField(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = obj.get(name) orelse return null;
    return if (v == .string) v.string else null;
}

/// Build a `done` frame no larger than MAX_DONE_FRAME_SIZE when possible,
/// shrinking per-resource output until it fits (JSON escaping can make the
/// serialized output much larger than the raw bytes).
fn buildDoneFrame(allocator: std.mem.Allocator, task_id: []const u8, action: []const u8, ok: bool, err_msg: ?[]const u8, err_detail: ?[]const u8, prov_result: ?*const provision.ProvisionResult) ![]u8 {
    for (DONE_OUTPUT_CAPS) |cap| {
        const frame = try buildDoneFrameCapped(allocator, task_id, action, ok, err_msg, err_detail, prov_result, cap);
        if (frame.len <= MAX_DONE_FRAME_SIZE) return frame;
        allocator.free(frame);
    }
    return allocator.print("{f}", .{std.json.fmt(.{ .type = "done", .id = task_id, .ok = ok, .@"error" = err_msg, .truncated = true }, .{})});
}

fn buildDoneFrameCapped(allocator: std.mem.Allocator, task_id: []const u8, action: []const u8, ok: bool, err_msg: ?[]const u8, err_detail: ?[]const u8, prov_result: ?*const provision.ProvisionResult, output_cap: usize) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var obj: std.json.ObjectMap = .empty;
    try obj.put(aa, "type", .{ .string = "done" });
    try obj.put(aa, "id", .{ .string = task_id });
    try obj.put(aa, "action", .{ .string = action });
    try obj.put(aa, "ok", .{ .bool = ok });
    if (err_msg) |msg| try obj.put(aa, "error", .{ .string = msg });
    if (err_detail) |detail| try obj.put(aa, "error_detail", try textValue(aa, detail));

    if (prov_result) |pr| {
        var summary: std.json.ObjectMap = .empty;
        try putSummary(aa, &summary, pr);
        try obj.put(aa, "summary", .{ .object = summary });
        try obj.put(aa, "resources", .{ .array = try resourcesJson(aa, pr, output_cap) });
    }

    if (try nodeJson(aa)) |node| try obj.put(aa, "node", node);

    const body = try aa.print("{f}", .{std.json.fmt(std.json.Value{ .object = obj }, .{})});
    return try allocator.dupe(u8, body);
}

fn putSummary(aa: std.mem.Allocator, target: *std.json.ObjectMap, pr: *const provision.ProvisionResult) !void {
    try target.put(aa, "executed", .{ .integer = @intCast(pr.executed_count) });
    try target.put(aa, "updated", .{ .integer = @intCast(pr.updated_count) });
    try target.put(aa, "skipped", .{ .integer = @intCast(pr.skipped_count) });
    try target.put(aa, "failed", .{ .integer = @intCast(pr.failed_count) });
    try target.put(aa, "duration_ms", .{ .integer = pr.duration_ms });
}

/// Per-resource results; `max_output` caps each resource's output.
fn resourcesJson(aa: std.mem.Allocator, pr: *const provision.ProvisionResult, max_output: ?usize) !std.json.Array {
    var resources_arr = std.json.Array.init(aa);
    for (pr.resource_results.items) |rr| {
        var res_obj: std.json.ObjectMap = .empty;
        try res_obj.put(aa, "type", .{ .string = rr.type_name });
        try res_obj.put(aa, "name", try textValue(aa, rr.name));
        if (rr.phase) |phase_name| {
            try res_obj.put(aa, "phase", try textValue(aa, phase_name));
        }
        try res_obj.put(aa, "action", .{ .string = rr.action });
        try res_obj.put(aa, "updated", .{ .bool = rr.was_updated });
        if (rr.skipped) {
            try res_obj.put(aa, "skipped", .{ .bool = true });
        }
        if (rr.skip_reason) |sr| {
            try res_obj.put(aa, "skip_reason", try textValue(aa, sr));
        }
        if (rr.error_name) |en| {
            try res_obj.put(aa, "error", .{ .string = en });
        }
        if (rr.error_message) |em| {
            try res_obj.put(aa, "error_message", try textValue(aa, em));
        }
        if (rr.output) |o| {
            const text = (try textValue(aa, o)).string;
            const out = if (max_output) |max| truncateUtf8(text, max) else text;
            try res_obj.put(aa, "output", .{ .string = out });
        }
        try resources_arr.append(.{ .object = res_obj });
    }
    return resources_arr;
}

fn nodeJson(aa: std.mem.Allocator) !?std.json.Value {
    const node = node_info.getNodeInfo(aa) catch return null;
    const node_json = try aa.print("{f}", .{std.json.fmt(node, .{})});
    const node_parsed = try std.json.parseFromSlice(std.json.Value, aa, node_json, .{});
    return try cloneJsonValue(aa, node_parsed.value);
}

fn buildCallbackBody(allocator: std.mem.Allocator, event_data: []const u8, status: []const u8, err_msg: ?[]const u8, err_detail: ?[]const u8, prov_result: ?*const provision.ProvisionResult) ![]const u8 {
    // Use arena for all intermediate JSON allocations; only the final string is duped to caller's allocator.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const parsed = try std.json.parseFromSlice(std.json.Value, aa, event_data, .{});

    var obj = parsed.value.object;

    _ = obj.fetchSwapRemove("url");
    _ = obj.fetchSwapRemove("callback");
    _ = obj.fetchSwapRemove("secrets");

    var result: std.json.ObjectMap = .empty;
    try result.put(aa, "status", .{ .string = status });
    if (err_msg) |msg| {
        try result.put(aa, "error", .{ .string = msg });
    }
    if (err_detail) |detail| {
        try result.put(aa, "error_message", try textValue(aa, detail));
    }

    if (prov_result) |pr| {
        try putSummary(aa, &result, pr);
        try result.put(aa, "resources", .{ .array = try resourcesJson(aa, pr, null) });
    }

    try obj.put(aa, "result", .{ .object = result });

    if (try nodeJson(aa)) |node| try obj.put(aa, "node", node);

    const body = try aa.print("{f}", .{std.json.fmt(std.json.Value{ .object = obj }, .{})});
    return try allocator.dupe(u8, body);
}

fn cloneJsonValue(allocator: std.mem.Allocator, value: std.json.Value) !std.json.Value {
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .number_string => |s| .{ .number_string = try allocator.dupe(u8, s) },
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .array => |arr| blk: {
            var new_arr = std.json.Array.init(allocator);
            try new_arr.ensureTotalCapacity(arr.items.len);
            for (arr.items) |item| {
                try new_arr.append(try cloneJsonValue(allocator, item));
            }
            break :blk .{ .array = new_arr };
        },
        .object => |obj| blk: {
            var new_obj: std.json.ObjectMap = .empty;
            var it = obj.iterator();
            while (it.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                const val = try cloneJsonValue(allocator, entry.value_ptr.*);
                try new_obj.put(allocator, key, val);
            }
            break :blk .{ .object = new_obj };
        },
    };
}

fn sendCallback(agent: *Agent, callback_ref: []const u8, event_data: []const u8, status: []const u8, err_msg: ?[]const u8, err_detail: ?[]const u8, prov_result: ?*const provision.ProvisionResult) void {
    const allocator = agent.allocator;
    const body = buildCallbackBody(allocator, event_data, status, err_msg, err_detail, prov_result) catch |err| {
        std.debug.print("[agent] failed to build callback body: {}\n", .{err});
        return;
    };
    defer allocator.free(body);

    const callback_url = agent.origin.resolve(allocator, callback_ref) catch |err| {
        std.debug.print("[agent] invalid callback URL: {}\n", .{err});
        return;
    };
    defer allocator.free(callback_url);
    const cfg = http.Config{
        .max_timeout_s = AGENT_CALLBACK_TIMEOUT_S,
        .origin = agent.origin,
        .retry = .{ .max_attempts = 3, .initial_backoff_ms = 1000 },
    };
    var client = http.Client.init(allocator, cfg) catch |err| {
        std.debug.print("[agent] failed to init HTTP client: {}\n", .{err});
        return;
    };
    defer client.deinit();

    var headers = std.StringHashMap([]const u8).init(allocator);
    defer headers.deinit();
    headers.put("Content-Type", "application/json") catch return;
    var req = http.Request.init(.POST, callback_url);
    req.body = body;
    req.headers = headers;

    var resp = client.request(req) catch |err| {
        std.debug.print("[agent] callback POST failed: {}\n", .{err});
        if (http.getLastError()) |detail| {
            var detail_buf: [1024]u8 = undefined;
            std.debug.print("[agent]   {s}\n", .{http.redactPassword(callback_url, detail, &detail_buf)});
        }
        return;
    };
    defer resp.deinit();

    std.debug.print("[agent] callback response: {d}\n", .{resp.status});
}

// -- WebSocket mode --

fn runWsMode(agent: *Agent) void {
    const allocator = agent.allocator;
    const endpoint = agent.origin.endpoint;
    const node_name = agent.node_name;
    // Convert http(s) URL to ws(s) URL
    const ws_endpoint = blk: {
        if (std.mem.startsWith(u8, endpoint, "https://")) {
            break :blk allocator.print("wss://{s}", .{endpoint["https://".len..]}) catch endpoint;
        } else if (std.mem.startsWith(u8, endpoint, "http://")) {
            break :blk allocator.print("ws://{s}", .{endpoint["http://".len..]}) catch endpoint;
        }
        break :blk endpoint;
    };
    defer if (ws_endpoint.ptr != endpoint.ptr) allocator.free(ws_endpoint);

    var endpoint_buf: [512]u8 = undefined;
    const display_endpoint = http.maskUrlPassword(ws_endpoint, &endpoint_buf);
    std.debug.print("[agent] node={s}, connecting to {s}\n", .{ node_name, display_endpoint });

    var recent: RecentResults = .empty;
    defer {
        for (recent.values()) |bytes| allocator.free(bytes);
        recent.deinit(allocator);
    }
    var backoff_ms: u64 = INITIAL_BACKOFF_MS;
    while (true) {
        wsConnect(agent, ws_endpoint, &recent) catch |err| {
            std.debug.print("[agent] websocket: {}\n", .{err});
            std.debug.print("[agent] reconnecting in {d}ms...\n", .{backoff_ms});
            global_io.io().sleep(.fromNanoseconds(backoff_ms * std.time.ns_per_ms), .awake) catch {};
            backoff_ms = @min(backoff_ms * 2, MAX_BACKOFF_MS);
            continue;
        };

        backoff_ms = INITIAL_BACKOFF_MS;
        std.debug.print("[agent] connection closed, reconnecting...\n", .{});
    }
}

fn wsConnect(agent: *Agent, endpoint: []const u8, recent: *RecentResults) !void {
    const allocator = agent.allocator;
    const node_name = agent.node_name;
    const handle = curl.curl_easy_init() orelse return error.ConnectionFailed;
    defer curl.curl_easy_cleanup(handle);

    const url_z = try allocator.dupeSentinel(u8, endpoint, 0);
    defer allocator.free(url_z);
    _ = curl.curl_easy_setopt(handle, .CURLOPT_URL, url_z.ptr);

    // Bound the connection/handshake phase so a stalled connect can't hang forever.
    _ = curl.curl_easy_setopt(handle, .CURLOPT_CONNECTTIMEOUT, @as(c_long, 15));

    // TCP keepalive detects a dead network path (NAT timeout, network change,
    // peer power loss) within a few minutes. It cannot detect a logically dead
    // stream behind a live intermediary (e.g. a CDN edge that keeps answering
    // probes after the upstream is gone) — that's what the application-level
    // ping/idle-timeout in the receive loop below is for.
    _ = curl.curl_easy_setopt(handle, .CURLOPT_TCP_KEEPALIVE, @as(c_long, 1));
    _ = curl.curl_easy_setopt(handle, .CURLOPT_TCP_KEEPIDLE, @as(c_long, 60));
    _ = curl.curl_easy_setopt(handle, .CURLOPT_TCP_KEEPINTVL, @as(c_long, 15));

    try agent.origin.applyTls(allocator, handle);

    // Custom headers
    var headers: ?*curl.curl_slist = null;
    const node_header = try allocator.print("X-Hola-Node: {s}\x00", .{node_name});
    defer allocator.free(node_header);
    headers = curl.curl_slist_append(headers, @ptrCast(node_header.ptr));
    const platform_header = try allocator.print("X-Hola-Platform: {s}\x00", .{node_info.getOs()});
    defer allocator.free(platform_header);
    headers = curl.curl_slist_append(headers, @ptrCast(platform_header.ptr));
    const arch_header = try allocator.print("X-Hola-Arch: {s}\x00", .{node_info.getCpuArch()});
    defer allocator.free(arch_header);
    headers = curl.curl_slist_append(headers, @ptrCast(arch_header.ptr));
    // v2 needs durable state. Without it, connect like an older agent so the hub uses v1.
    if (agent.state != null) headers = curl.curl_slist_append(headers, PROTOCOL_HEADER ++ ": " ++ PROTOCOL_VERSION);
    if (headers) |h| {
        _ = curl.curl_easy_setopt(handle, .CURLOPT_HTTPHEADER, h);
    }
    defer if (headers) |h| curl.curl_slist_free_all(h);

    // Set when the hub echoes X-Hola-Protocol: 2 in the 101 response.
    var hub_v2 = false;
    _ = curl.curl_easy_setopt(handle, .CURLOPT_HEADERFUNCTION, @as(*const fn ([*]const u8, usize, usize, *anyopaque) callconv(.c) usize, @ptrCast(&protocolHeaderCallback)));
    _ = curl.curl_easy_setopt(handle, .CURLOPT_HEADERDATA, @as(*anyopaque, @ptrCast(&hub_v2)));

    // Connect-only WebSocket mode: perform() completes the handshake and
    // returns; we then drive the connection with curl_ws_recv/curl_ws_send.
    // The previous write-callback mode blocked inside perform() forever, so
    // it could neither send heartbeats nor notice a stream that went silent.
    _ = curl.curl_easy_setopt(handle, .CURLOPT_CONNECT_ONLY, @as(c_long, 2));

    const rc = curl.curl_easy_perform(handle);
    if (rc != .CURLE_OK) {
        const err_msg = curl.curl_easy_strerror(rc);
        std.debug.print("[agent] WebSocket error: {s}\n", .{std.mem.span(err_msg)});
        return error.ConnectionFailed;
    }

    const v2 = hub_v2 and agent.state != null;
    const heartbeat = v2 or agent.v1_heartbeat;
    var sockfd: curl.curl_socket_t = curl.CURL_SOCKET_BAD;
    if (curl.curl_easy_getinfo(handle, .CURLINFO_ACTIVESOCKET, &sockfd) != .CURLE_OK or sockfd == curl.CURL_SOCKET_BAD) {
        std.debug.print("[agent] failed to get WebSocket socket\n", .{});
        return error.ConnectionFailed;
    }

    var session = WsSession{ .agent = agent, .conn = .{ .handle = handle, .sockfd = sockfd }, .recent = recent };
    defer session.unacked.deinit(allocator);
    if (v2) try session.hello();
    std.debug.print("[agent] WebSocket connected (protocol {s})\n", .{if (v2) "v2" else "v1"});

    // Reassembly buffer: a message may span multiple recv chunks and frames.
    var msg_buf = std.ArrayList(u8).empty;
    defer msg_buf.deinit(allocator);

    var last_rx = nowMs();
    var last_ping = last_rx;
    while (true) {
        // Drain everything curl has buffered before waiting in poll: with TLS,
        // decrypted data can sit in curl's buffers while the socket itself is
        // not readable.
        drain: while (true) {
            var chunk: [WS_RECV_CHUNK_SIZE]u8 = undefined;
            var nread: usize = 0;
            var meta: ?*const curl.curl_ws_frame = null;
            const recv_rc = curl.curl_ws_recv(handle, &chunk, chunk.len, &nread, &meta);
            if (recv_rc == .CURLE_AGAIN) break :drain;
            if (recv_rc != .CURLE_OK) {
                std.debug.print("[agent] WebSocket recv error: {s}\n", .{std.mem.span(curl.curl_easy_strerror(recv_rc))});
                return error.ConnectionFailed;
            }
            last_rx = nowMs();

            const m = meta orelse continue :drain;
            const flags: c_uint = @bitCast(m.flags);
            if (flags & curl.CURLWS_CLOSE != 0) return; // clean close, caller reconnects
            if (flags & curl.CURLWS_PING != 0) {
                var sent: usize = 0;
                _ = curl.curl_ws_send(handle, &chunk, nread, &sent, 0, curl.CURLWS_PONG);
                continue :drain;
            }
            if (flags & curl.CURLWS_PONG != 0) continue :drain;

            if (msg_buf.items.len + nread > WS_MAX_MESSAGE_SIZE) {
                std.debug.print("[agent] WebSocket message exceeds {d} bytes, reconnecting\n", .{WS_MAX_MESSAGE_SIZE});
                return error.ConnectionFailed;
            }
            try msg_buf.appendSlice(allocator, chunk[0..nread]);

            // Message complete: frame fully consumed and no continuation follows.
            if (m.bytesleft == 0 and (flags & curl.CURLWS_CONT) == 0) {
                const started = nowMs();
                if (!std.mem.eql(u8, msg_buf.items, "pong")) {
                    if (v2) try session.receive(msg_buf.items) else handleV1Message(agent, msg_buf.items);
                }
                msg_buf.clearRetainingCapacity();
                last_rx = nowMs();
                if (last_rx - started >= WS_POLL_TIMEOUT_MS) last_ping = last_rx - WS_PING_INTERVAL_MS;
            }
        }

        const now = nowMs();
        if (session.unacked.count() > 0 and now - session.unacked.values()[0] >= ACK_TIMEOUT_MS) {
            std.debug.print("[agent] no ack for {d}s, reconnecting to re-send\n", .{@divTrunc(ACK_TIMEOUT_MS, 1000)});
            return error.AckTimeout;
        }
        if (heartbeat and now - last_rx > WS_IDLE_TIMEOUT_MS) return error.ConnectionFailed;
        if (heartbeat and now - last_ping >= WS_PING_INTERVAL_MS) {
            try session.conn.sendText("ping");
            last_ping = now;
        }

        var pfds = [_]std.posix.pollfd{.{ .fd = sockfd, .events = std.posix.POLL.IN, .revents = 0 }};
        _ = std.posix.poll(&pfds, WS_POLL_TIMEOUT_MS) catch |err| {
            std.debug.print("[agent] poll failed: {}\n", .{err});
            return error.ConnectionFailed;
        };
    }
}

/// Hubs without protocol v2 push tasks here and take results over HTTP callbacks.
/// Remove once every hub speaks v2.
fn handleV1Message(agent: *Agent, msg: []const u8) void {
    const allocator = agent.allocator;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, msg, .{}) catch |err| {
        std.debug.print("[agent] ignoring invalid WebSocket message: {}\n", .{err});
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const kind = getStringField(parsed.value.object, "type") orelse return;
    if (!std.mem.eql(u8, kind, "task") and !std.mem.eql(u8, kind, "snapshot-task")) return;
    const data = parsed.value.object.get("data") orelse return;
    const task = allocator.print("{f}", .{std.json.fmt(data, .{})}) catch return;
    defer allocator.free(task);
    handleTaskJson(agent, task);
}

const PROTOCOL_HEADER = "X-Hola-Protocol";
const PROTOCOL_VERSION = "2";

/// Upper bound for one `done` frame, well under the hub's WebSocket message
/// limit. Per-resource output is cut to the first cap that fits.
const MAX_DONE_FRAME_SIZE: usize = 512 * 1024;
/// File reads fail when they reach the limit, not only when they exceed it.
const DONE_READ_LIMIT = MAX_DONE_FRAME_SIZE + 1;
const DONE_OUTPUT_CAPS = [_]usize{ 64 * 1024, 16 * 1024, 4 * 1024, 0 };
/// A `done` not acked within this long means the link is dead (or the hub
/// dropped it): reconnect, which re-sends it.
const ACK_TIMEOUT_MS: i64 = 20_000;
const HELLO_FRAME = "{\"type\":\"hello\",\"running\":null}";
const WS_SEND_TIMEOUT_MS: i32 = 30_000;

fn nowMs() i64 {
    return std.Io.Timestamp.now(global_io.io(), .awake).toMilliseconds();
}

const RecentResults = std.array_hash_map.Auto(State.Key, []u8);
const RECENT_RESULTS_LIMIT = 32;

const WsSession = struct {
    agent: *Agent,
    conn: WsConn,
    recent: *RecentResults,
    unacked: std.array_hash_map.Auto(State.Key, i64) = .empty,

    fn send(self: *WsSession, key: State.Key, bytes: []const u8) !void {
        try self.conn.sendText(bytes);
        const slot = try self.unacked.getOrPut(self.agent.allocator, key);
        if (!slot.found_existing) slot.value_ptr.* = nowMs();
    }

    fn hello(self: *WsSession) !void {
        const pending = self.agent.state.?.pending;
        const io = global_io.io();
        var it = pending.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or entry.name.len != @sizeOf(State.Key)) continue;
            const key = entry.name[0..@sizeOf(State.Key)].*;
            const frame = try pending.readFileAlloc(io, &key, self.agent.allocator, .limited(DONE_READ_LIMIT));
            defer self.agent.allocator.free(frame);
            try self.send(key, frame);
        }
        const resent = self.unacked.count();
        if (resent > 0) std.debug.print("[agent] re-sent {d} result(s)\n", .{resent});
        try self.conn.sendText(HELLO_FRAME);
    }

    fn receive(self: *WsSession, msg: []const u8) !void {
        const allocator = self.agent.allocator;
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, msg, .{}) catch |err| {
            std.debug.print("[agent] ignoring invalid WebSocket message: {}\n", .{err});
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const kind = getStringField(obj, "type") orelse return;
        const id = getStringField(obj, "id") orelse return;
        if (id.len == 0 or id.len > 4096) {
            std.debug.print("[agent] ignoring message with an invalid id\n", .{});
            return;
        }
        const state = self.agent.state.?;
        const key = state.runKey(id);
        if (std.mem.eql(u8, kind, "ack")) {
            if (self.unacked.orderedRemove(key)) try self.confirm(key);
            return;
        }
        if (!std.mem.eql(u8, kind, "run")) return;
        if (self.recent.get(key)) |frame| {
            std.debug.print("[agent] task={s} already handled, resending its result\n", .{id});
            if (!self.unacked.contains(key)) try state.savePending(key, frame);
            return self.send(key, frame);
        }
        if (try state.readDone(allocator, key, DONE_READ_LIMIT)) |frame| {
            defer allocator.free(frame);
            std.debug.print("[agent] task={s} already handled, resending its result\n", .{id});
            if (!self.unacked.contains(key)) try state.savePending(key, frame);
            return self.send(key, frame);
        }
        const action = getStringField(obj, "action") orelse "unknown";
        const frame = try self.runTask(obj, key, id, action);
        defer allocator.free(frame);
        try state.savePending(key, frame);
        try self.send(key, frame);
    }

    fn confirm(self: *WsSession, key: State.Key) !void {
        const state = self.agent.state.?;
        if (self.recent.contains(key)) return state.acknowledge(key);
        const allocator = self.agent.allocator;
        const frame = try state.pending.readFileAlloc(global_io.io(), &key, allocator, .limited(DONE_READ_LIMIT));
        errdefer allocator.free(frame);
        try state.confirmDone(allocator, key, frame);
        if (self.recent.count() == RECENT_RESULTS_LIMIT) {
            allocator.free(self.recent.values()[0]);
            self.recent.orderedRemoveAt(0);
        }
        try self.recent.put(allocator, key, frame);
    }

    fn runTask(self: *WsSession, obj: std.json.ObjectMap, key: State.Key, id: []const u8, action: []const u8) ![]u8 {
        const allocator = self.agent.allocator;
        checkDeadline(obj, "deadline") catch |err| {
            std.debug.print("[agent] task={s} rejected: {s}\n", .{ id, @errorName(err) });
            return buildDoneFrame(allocator, id, action, false, @errorName(err), null, null);
        };
        const script = getStringField(obj, "script") orelse {
            std.debug.print("[agent] task={s} rejected: missing script\n", .{id});
            return buildDoneFrame(allocator, id, action, false, "InvalidTask", "missing script", null);
        };
        // A crash after side effects but before recording the result must not trigger another run.
        const unknown = try allocator.print("{f}", .{std.json.fmt(.{ .type = "done", .id = id, .ok = false, .@"error" = "OutcomeUnknown" }, .{})});
        defer allocator.free(unknown);
        try self.agent.state.?.savePending(key, unknown);
        base_resource.clearProvisionErrorDetail();
        var failure: ?provision.ProvisionResult = null;
        defer if (failure) |*partial| partial.deinit(allocator);
        var result = executeScript(self.agent, obj, script, null, &failure) catch |err| {
            return buildDoneFrame(allocator, id, action, false, @errorName(err), base_resource.getProvisionErrorDetail(), if (failure) |*partial| partial else null);
        };
        defer result.deinit(allocator);
        return buildDoneFrame(allocator, id, action, true, null, null, &result);
    }
};

/// A connected WebSocket driven in CONNECT_ONLY mode.
const WsConn = struct {
    handle: *curl.CURL,
    sockfd: curl.curl_socket_t,

    /// Send one text message, waiting for the socket when libcurl can only
    /// take part of it.
    fn sendText(self: WsConn, data: []const u8) !void {
        var off: usize = 0;
        while (true) {
            var sent: usize = 0;
            const rc = curl.curl_ws_send(self.handle, data[off..].ptr, data.len - off, &sent, 0, curl.CURLWS_TEXT);
            off += sent;
            if (rc == .CURLE_OK and off >= data.len) return;
            if (rc != .CURLE_OK and rc != .CURLE_AGAIN) return error.SendFailed;
            var pfds = [_]std.posix.pollfd{.{ .fd = self.sockfd, .events = std.posix.POLL.OUT, .revents = 0 }};
            const ready = std.posix.poll(&pfds, WS_SEND_TIMEOUT_MS) catch return error.SendFailed;
            if (ready == 0) return error.SendFailed;
        }
    }
};

/// True for a response header line `X-Hola-Protocol: 2`.
fn isProtocolV2Header(line: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return false;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), PROTOCOL_HEADER)) return false;
    return std.mem.eql(u8, std.mem.trim(u8, line[colon + 1 ..], " \t\r\n"), PROTOCOL_VERSION);
}

fn protocolHeaderCallback(ptr: [*]const u8, size: usize, nmemb: usize, userdata: *anyopaque) callconv(.c) usize {
    const len = size * nmemb;
    const hub_v2: *bool = @ptrCast(@alignCast(userdata));
    if (std.mem.startsWith(u8, ptr[0..len], "HTTP/")) hub_v2.* = false;
    if (isProtocolV2Header(ptr[0..len])) hub_v2.* = true;
    return len;
}

// -- Watch (polling) mode --

fn runWatchMode(agent: *Agent, interval_s: u32) void {
    const endpoint = agent.origin.endpoint;
    const node_name = agent.node_name;
    var endpoint_buf: [512]u8 = undefined;
    const display_endpoint = http.maskUrlPassword(endpoint, &endpoint_buf);
    std.debug.print("[agent] watch mode, node={s}, polling {s} every {d}s\n", .{ node_name, display_endpoint, interval_s });

    while (true) {
        pollOnce(agent);
        global_io.io().sleep(.fromNanoseconds(@as(u64, interval_s) * std.time.ns_per_s), .awake) catch {};
    }
}

fn pollOnce(agent: *Agent) void {
    const allocator = agent.allocator;
    const endpoint = agent.origin.endpoint;
    const node_name = agent.node_name;
    const cfg = http.Config{ .max_timeout_s = AGENT_POLL_TIMEOUT_S, .origin = agent.origin };
    var client = http.Client.init(allocator, cfg) catch |err| {
        std.debug.print("[agent] failed to init HTTP client: {}\n", .{err});
        return;
    };
    defer client.deinit();

    var req = http.Request.build(allocator, .GET, endpoint, .{
        .headers = .{
            .@"X-Hola-Node" = node_name,
            .@"X-Hola-Platform" = node_info.getOs(),
            .@"X-Hola-Arch" = node_info.getCpuArch(),
        },
    }) catch |err| {
        std.debug.print("[agent] failed to build request: {}\n", .{err});
        return;
    };
    defer req.deinit();

    var resp = client.request(req) catch |err| {
        std.debug.print("[agent] poll failed: {}\n", .{err});
        if (http.getLastError()) |detail| {
            var detail_buf: [1024]u8 = undefined;
            std.debug.print("[agent]   {s}\n", .{http.redactPassword(endpoint, detail, &detail_buf)});
        }
        return;
    };
    defer resp.deinit();

    if (resp.status < 200 or resp.status >= 300) {
        std.debug.print("[agent] poll returned HTTP {d}\n", .{resp.status});
        return;
    }

    if (resp.status == 204) return;
    const uri = std.Uri.parse(endpoint) catch return;
    if (std.mem.endsWith(u8, uri.path.percent_encoded, ".rb")) {
        runTaskWithCallback(agent, "{}", .empty, endpoint, resp.body, agent.default_callback);
        return;
    }
    if (resp.body.len == 0) return;

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{}) catch |err| {
        std.debug.print("[agent] failed to parse poll response: {}\n", .{err});
        return;
    };
    defer parsed.deinit();

    switch (parsed.value) {
        .array => |arr| {
            for (arr.items) |item| {
                if (item != .object) continue;
                const task_json = allocator.print("{f}", .{std.json.fmt(item, .{})}) catch continue;
                defer allocator.free(task_json);
                handleTaskJson(agent, task_json);
            }
        },
        .object => {
            handleTaskJson(agent, resp.body);
        },
        else => {
            std.debug.print("[agent] poll response is not a JSON object or array\n", .{});
        },
    }
}

// -- Entry point --

fn getDefaultNodeName(allocator: std.mem.Allocator) []const u8 {
    return node_info.getHostname(allocator) catch "unknown";
}

pub fn run(allocator: std.mem.Allocator, iter: *std.process.Args.Iterator) !void {
    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &params, parsers, iter, .{
        .allocator = allocator,
        .diagnostic = &diag,
    }) catch |err| {
        try diag.reportToFile(global_io.io(), std.Io.File.stderr(), err);
        return;
    };
    defer res.deinit();

    if (res.args.help != 0) return printHelp(null);

    const endpoint = res.positionals[0] orelse return printHelp("Missing endpoint URL.");

    const node_name = res.args.@"node-name" orelse getDefaultNodeName(allocator);
    const default_callback = res.args.callback;
    const interval = res.args.interval orelse DEFAULT_WATCH_INTERVAL;
    const origin = http.Origin{
        .endpoint = endpoint,
        .cert = res.args.@"client-cert",
        .key = res.args.@"client-key",
    };
    // Fail fast (with a specific reason) if cert/key aren't readable by us;
    // libcurl would otherwise report only a generic "unable to set private
    // key file". Message is already printed inside the helper.
    http.validateClientAuthFiles(origin.cert, origin.key) catch std.process.exit(1);

    const mode = res.args.mode orelse "ws";
    const watch = std.mem.eql(u8, mode, "watch");
    if (!watch and !std.mem.eql(u8, mode, "ws") and !std.mem.eql(u8, mode, "sse")) {
        try printHelp("Valid modes: ws, watch");
        std.process.exit(1);
    }
    const state: ?State = if (watch) null else if (global_io.getEnv("HOME") == null and global_io.getEnv("XDG_STATE_HOME") == null) blk: {
        std.debug.print("[agent] HOME and XDG_STATE_HOME are unset, using WebSocket v1 without recovery\n", .{});
        break :blk null;
    } else State.open(allocator, endpoint, node_name) catch |err| {
        if (err == error.WouldBlock) {
            std.debug.print("[agent] another agent is already running for node {s} at this endpoint\n", .{node_name});
        } else {
            std.debug.print("[agent] cannot open state directory ({s}), set XDG_STATE_HOME to a writable directory\n", .{@errorName(err)});
        }
        std.process.exit(1);
    };
    defer if (state) |s| s.close();
    var agent = Agent{
        .allocator = allocator,
        .origin = origin,
        .node_name = node_name,
        .default_callback = default_callback,
        .state = state,
        .v1_heartbeat = res.args.@"ws-heartbeat" != 0,
    };
    if (watch) runWatchMode(&agent, interval) else runWsMode(&agent);
}

fn printHelp(reason: ?[]const u8) !void {
    const io = global_io.io();
    const out = std.Io.File.stdout();
    if (reason) |msg| {
        try out.writeStreamingAll(io, msg);
        try out.writeStreamingAll(io, "\n\n");
    }
    try out.writeStreamingAll(io,
        \\agent
        \\  hola agent [OPTIONS] <endpoint>
        \\
        \\Connect to an endpoint and execute provision scripts as tasks arrive.
        \\Supports WebSocket (streaming) and watch (polling) modes.
        \\
        \\Options:
        \\  -n, --node-name NAME     Node name sent as X-Hola-Node header (default: hostname)
        \\  -m, --mode MODE          Mode: ws (default) or watch
        \\  -i, --interval SECS      Watch polling interval in seconds (default: 10)
        \\  -c, --callback URL       Default callback URL (overridden by event payload)
        \\      --client-cert PATH   Client certificate for mTLS (PEM)
        \\      --client-key PATH    Client private key for mTLS (PEM)
        \\      --ws-heartbeat       Enable heartbeats with a v1 hub that replies "pong"
        \\
        \\WebSocket mode uses protocol v2 when the hub echoes X-Hola-Protocol: 2, and
        \\v1 otherwise. With v2, results return over the socket and --callback is unused.
        \\Watch accepts a .rb URL or a JSON task or array.
        \\Relative script and callback URLs resolve against the endpoint. Same-origin
        \\requests reuse HTTP Basic and mTLS credentials.
        \\
        \\Watch task JSON:
        \\  {"url": "https://r2.example.com/task.rb", "phase": "deploy", "callback": "https://example.com/done", ...}
        \\
        \\  - url       (required) Provision script URL
        \\  - phase     (optional) Execute only this provisioning phase
        \\  - callback  (optional) Callback URL for this task (overrides --callback)
        \\  - ...       All other fields are passed through to callback
        \\
        \\Callback POST Body:
        \\  Original fields (minus url/callback/secrets) + result + node info
        \\  {"id": "abc", "result": {"status": "ok"}, "node": {"hostname": "...", ...}}
        \\
        \\WebSocket Mode (default):
        \\  hola agent wss://hub.example.com/connect
        \\  hola agent --node-name web-01 wss://hub.example.com/connect
        \\
        \\Watch Mode:
        \\  hola agent --mode watch https://example.com/setup.rb
        \\  hola agent --mode watch https://worker.example.com/pending
        \\  hola agent --mode watch --interval 30 --node-name db-01 https://worker.example.com/pending
        \\
    );
}

test "buildCallbackBody with ProvisionResult" {
    const allocator = std.testing.allocator;

    var resource_results = std.ArrayList(provision.ResourceResult).empty;
    defer resource_results.deinit(allocator);

    const type1 = try allocator.dupe(u8, "file");
    const name1 = try allocator.dupe(u8, "/tmp/config");
    const phase1 = try allocator.dupe(u8, "prepare");
    const action1 = try allocator.dupe(u8, "create");
    try resource_results.append(allocator, .{
        .type_name = type1,
        .name = name1,
        .phase = phase1,
        .action = action1,
        .was_updated = true,
        .skipped = false,
        .skip_reason = null,
        .error_name = null,
        .output = null,
    });

    const type2 = try allocator.dupe(u8, "execute");
    const name2 = try allocator.dupe(u8, "reload");
    const action2 = try allocator.dupe(u8, "run");
    const skip2 = try allocator.dupe(u8, "up to date");
    try resource_results.append(allocator, .{
        .type_name = type2,
        .name = name2,
        .action = action2,
        .was_updated = false,
        .skipped = true,
        .skip_reason = skip2,
        .error_name = null,
        .output = null,
    });

    var prov_result = provision.ProvisionResult{
        .executed_count = 2,
        .updated_count = 1,
        .skipped_count = 1,
        .failed_count = 0,
        .duration_ms = 142,
        .resource_results = resource_results,
    };

    const event_data =
        \\{"id":"task-1","url":"https://example.com/script.rb","callback":"https://example.com/done","secrets":{"api_key":"sk-123"}}
    ;

    const body = try buildCallbackBody(allocator, event_data, "ok", null, null, &prov_result);
    defer allocator.free(body);

    // Verify key fields exist in the JSON output
    try std.testing.expect(std.mem.indexOf(u8, body, "\"status\":\"ok\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"executed\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"updated\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"skipped\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"failed\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"duration_ms\":142") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"resources\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"/tmp/config\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"phase\":\"prepare\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"skip_reason\":\"up to date\"") != null);
    // url, callback, and secrets should be removed
    try std.testing.expect(std.mem.indexOf(u8, body, "\"url\":") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"callback\":") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"secrets\":") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "sk-123") == null);

    // Free the duped strings
    allocator.free(type1);
    allocator.free(name1);
    allocator.free(phase1);
    allocator.free(action1);
    allocator.free(type2);
    allocator.free(name2);
    allocator.free(action2);
    allocator.free(skip2);
}

test "isProtocolV2Header" {
    try std.testing.expect(isProtocolV2Header("X-Hola-Protocol: 2\r\n"));
    try std.testing.expect(isProtocolV2Header("x-hola-protocol:2\r\n"));
    try std.testing.expect(!isProtocolV2Header("X-Hola-Protocol: 1\r\n"));
    try std.testing.expect(!isProtocolV2Header("X-Hola-Node: 2\r\n"));
    try std.testing.expect(!isProtocolV2Header("HTTP/1.1 101 Switching Protocols\r\n"));
}

test "truncateUtf8 keeps whole code points" {
    try std.testing.expectEqualStrings("abc", truncateUtf8("abc", 10));
    try std.testing.expectEqualStrings("ab", truncateUtf8("abcd", 2));
    // "é" is 2 bytes: cutting in the middle drops it whole.
    try std.testing.expectEqualStrings("a", truncateUtf8("a\xc3\xa9", 2));
    try std.testing.expectEqualStrings("a\xc3\xa9", truncateUtf8("a\xc3\xa9b", 3));
}

test "buildDoneFrame puts status at the top level and caps output" {
    const allocator = std.testing.allocator;

    var resource_results = std.ArrayList(provision.ResourceResult).empty;
    defer resource_results.deinit(allocator);
    const big = try allocator.alloc(u8, DONE_OUTPUT_CAPS[0] + 100);
    defer allocator.free(big);
    @memset(big, 'x');
    try resource_results.append(allocator, .{
        .type_name = "execute",
        .name = "migrate",
        .action = "run",
        .was_updated = false,
        .skipped = false,
        .skip_reason = null,
        .error_name = "CommandFailed",
        .output = big,
    });
    var prov_result = provision.ProvisionResult{
        .executed_count = 1,
        .updated_count = 0,
        .skipped_count = 0,
        .failed_count = 1,
        .duration_ms = 7,
        .resource_results = resource_results,
    };

    const frame = try buildDoneFrame(allocator, "demo:1:prepare:i-a:x", "deploy", false, "ProvisionFailed", "migrate exited 1", &prov_result);
    defer allocator.free(frame);
    try std.testing.expect(frame.len <= MAX_DONE_FRAME_SIZE);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, frame, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("done", obj.get("type").?.string);
    try std.testing.expectEqualStrings("demo:1:prepare:i-a:x", obj.get("id").?.string);
    try std.testing.expectEqual(false, obj.get("ok").?.bool);
    try std.testing.expectEqualStrings("ProvisionFailed", obj.get("error").?.string);
    try std.testing.expectEqualStrings("migrate exited 1", obj.get("error_detail").?.string);
    try std.testing.expectEqual(@as(i64, 1), obj.get("summary").?.object.get("failed").?.integer);
    const res = obj.get("resources").?.array.items[0].object;
    try std.testing.expectEqual(DONE_OUTPUT_CAPS[0], res.get("output").?.string.len);
    try std.testing.expect(obj.get("result") == null);
}

test "buildDoneFrame shrinks output to fit the frame budget" {
    const allocator = std.testing.allocator;

    // 12 resources x 64 KiB of raw output would be ~768 KiB.
    var resource_results = std.ArrayList(provision.ResourceResult).empty;
    defer resource_results.deinit(allocator);
    const big = try allocator.alloc(u8, 100 * 1024);
    defer allocator.free(big);
    @memset(big, 'x');
    for (0..12) |_| {
        try resource_results.append(allocator, .{
            .type_name = "execute",
            .name = "step",
            .action = "run",
            .was_updated = true,
            .skipped = false,
            .skip_reason = null,
            .error_name = null,
            .output = big,
        });
    }
    var prov_result = provision.ProvisionResult{
        .executed_count = 12,
        .updated_count = 12,
        .skipped_count = 0,
        .failed_count = 0,
        .duration_ms = 1,
        .resource_results = resource_results,
    };

    const frame = try buildDoneFrame(allocator, "id", "deploy", true, null, null, &prov_result);
    defer allocator.free(frame);
    try std.testing.expect(frame.len <= MAX_DONE_FRAME_SIZE);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, frame, .{});
    defer parsed.deinit();
    const res = parsed.value.object.get("resources").?.array.items;
    try std.testing.expectEqual(@as(usize, 12), res.len);
    try std.testing.expectEqual(DONE_OUTPUT_CAPS[1], res[0].object.get("output").?.string.len);
}
