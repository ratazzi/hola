const std = @import("std");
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
    \\-m, --mode <MODE>          Mode: ws (default) or watch
    \\-i, --interval <SECONDS>   Watch polling interval in seconds (default: 10)
    \\-c, --callback <URL>       Default callback URL (overridden by event)
    \\    --client-cert <PATH>   Client certificate for mTLS
    \\    --client-key <PATH>    Client private key for mTLS
    \\    --ws-heartbeat         Enable app-level heartbeat (30s ping / 90s idle teardown; hub must auto-reply "pong")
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

/// Return a display-safe URL with password masked as "***".
/// If the URL has no password or parsing fails, returns the original string.
const TlsClientAuth = struct {
    cert: ?[]const u8 = null,
    key: ?[]const u8 = null,
};

fn effectivePort(uri: std.Uri) u16 {
    if (uri.port) |p| return p;
    if (std.mem.eql(u8, uri.scheme, "https") or std.mem.eql(u8, uri.scheme, "wss")) return 443;
    if (std.mem.eql(u8, uri.scheme, "http") or std.mem.eql(u8, uri.scheme, "ws")) return 80;
    return 0;
}

fn originMatches(url_a: []const u8, url_b: []const u8) bool {
    const uri_a = std.Uri.parse(url_a) catch return false;
    const uri_b = std.Uri.parse(url_b) catch return false;
    const host_a = if (uri_a.host) |h| h.percent_encoded else return false;
    const host_b = if (uri_b.host) |h| h.percent_encoded else return false;
    if (!std.mem.eql(u8, host_a, host_b)) return false;
    if (effectivePort(uri_a) != effectivePort(uri_b)) return false;
    // Treat https/wss and http/ws as equivalent scheme pairs
    const secure_a = std.mem.eql(u8, uri_a.scheme, "https") or std.mem.eql(u8, uri_a.scheme, "wss");
    const secure_b = std.mem.eql(u8, uri_b.scheme, "https") or std.mem.eql(u8, uri_b.scheme, "wss");
    return secure_a == secure_b;
}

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
    if (s.len < 20) return error.InvalidFormat;
    if (s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != 't') or s[13] != ':' or s[16] != ':')
        return error.InvalidFormat;

    const year = std.fmt.parseInt(i32, s[0..4], 10) catch return error.InvalidFormat;
    const month = std.fmt.parseInt(u8, s[5..7], 10) catch return error.InvalidFormat;
    const day = std.fmt.parseInt(u8, s[8..10], 10) catch return error.InvalidFormat;
    const hour = std.fmt.parseInt(u8, s[11..13], 10) catch return error.InvalidFormat;
    const min = std.fmt.parseInt(u8, s[14..16], 10) catch return error.InvalidFormat;
    const sec = std.fmt.parseInt(u8, s[17..19], 10) catch return error.InvalidFormat;

    if (month < 1 or month > 12 or day < 1 or day > 31) return error.InvalidFormat;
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
    var m: u8 = 1;
    while (m < month) : (m += 1) {
        days += month_days[m - 1];
        if (m == 2 and leap) days += 1;
    }
    days += day - 1;

    return days * 86400 + @as(i64, hour) * 3600 + @as(i64, min) * 60 + sec;
}

fn handleTaskJson(allocator: std.mem.Allocator, data: []const u8, default_callback: ?[]const u8, endpoint: []const u8, tls_auth: TlsClientAuth) void {
    // Start each task with a clean provision-error-detail buffer so a previous
    // task's friendly error message can't leak into this task's failure callback.
    base_resource.clearProvisionErrorDetail();

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, data, .{}) catch |err| {
        std.debug.print("[agent] failed to parse task: {}\n", .{err});
        return;
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        std.debug.print("[agent] task is not a JSON object\n", .{});
        return;
    }
    const obj = parsed.value.object;

    // Check expiration
    if (obj.get("expires_at")) |ea| {
        if (ea == .string) {
            const now = std.Io.Timestamp.now(global_io.io(), .real).toSeconds();
            const expires = parseIso8601(ea.string) catch |err| {
                std.debug.print("[agent] invalid expires_at: {s} ({})\n", .{ ea.string, err });
                return;
            };
            if (now > expires) {
                std.debug.print("[agent] task expired (expires_at={s}), skipping\n", .{ea.string});
                return;
            }
        }
    }

    const url_val = obj.get("url") orelse {
        std.debug.print("[agent] task missing 'url' field\n", .{});
        return;
    };
    if (url_val != .string) {
        std.debug.print("[agent] 'url' field is not a string\n", .{});
        return;
    }
    const url = url_val.string;

    const callback_url = blk: {
        if (obj.get("callback")) |v| {
            if (v == .string) break :blk @as(?[]const u8, v.string);
        }
        break :blk default_callback;
    };

    const task_id = blk: {
        if (obj.get("id")) |v| {
            if (v == .string) break :blk v.string;
        }
        break :blk "unknown";
    };
    const action_name = blk: {
        if (obj.get("action")) |v| {
            if (v == .string) break :blk v.string;
        }
        break :blk "unknown";
    };
    const phase: ?[]const u8 = blk: {
        if (obj.get("phase")) |value| {
            if (value != .string or value.string.len == 0) {
                const detail = "'phase' field must be a non-empty string";
                std.debug.print("[agent] {s}\n", .{detail});
                if (callback_url) |cb| {
                    sendCallback(allocator, cb, data, "error", "InvalidPhase", detail, null, endpoint, tls_auth);
                }
                return;
            }
            break :blk value.string;
        }
        break :blk null;
    };
    // Extract params field as JSON string for data_bag injection
    const params_json: ?[]const u8 = blk: {
        if (obj.get("params")) |v| {
            if (v == .object) {
                const json_str = std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(v, .{})}) catch break :blk null;
                break :blk json_str;
            }
        }
        break :blk null;
    };
    defer if (params_json) |p| allocator.free(p);

    // Extract secrets field as JSON string for secrets_bag injection
    const secrets_json: ?[]const u8 = blk: {
        if (obj.get("secrets")) |v| {
            if (v == .object) {
                const json_str = std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(v, .{})}) catch break :blk null;
                break :blk json_str;
            }
        }
        break :blk null;
    };
    defer if (secrets_json) |s| allocator.free(s);

    var url_buf: [512]u8 = undefined;
    const display_url = http.maskUrlPassword(url, &url_buf);
    std.debug.print("[agent] task={s} action={s} provisioning: {s}\n", .{ task_id, action_name, display_url });

    // Only pass mTLS credentials if script URL matches agent endpoint origin
    const use_tls_for_download = originMatches(url, endpoint);
    var prov_result = provision_cmd.runScript(allocator, url, .normal, params_json, secrets_json, .{
        .cert = if (use_tls_for_download) tls_auth.cert else null,
        .key = if (use_tls_for_download) tls_auth.key else null,
    }, phase) catch |err| {
        std.debug.print("[agent] provision failed: {}\n", .{err});
        if (callback_url) |cb| {
            sendCallback(allocator, cb, data, "error", @errorName(err), base_resource.getProvisionErrorDetail(), null, endpoint, tls_auth);
        }
        return;
    };
    defer prov_result.deinit(allocator);

    std.debug.print("[agent] provision complete\n", .{});
    if (callback_url) |cb| {
        sendCallback(allocator, cb, data, "ok", null, null, &prov_result, endpoint, tls_auth);
    }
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
        try result.put(aa, "error_message", .{ .string = detail });
    }

    if (prov_result) |pr| {
        try result.put(aa, "executed", .{ .integer = @intCast(pr.executed_count) });
        try result.put(aa, "updated", .{ .integer = @intCast(pr.updated_count) });
        try result.put(aa, "skipped", .{ .integer = @intCast(pr.skipped_count) });
        try result.put(aa, "failed", .{ .integer = @intCast(pr.failed_count) });
        try result.put(aa, "duration_ms", .{ .integer = pr.duration_ms });

        var resources_arr = std.json.Array.init(aa);
        for (pr.resource_results.items) |rr| {
            var res_obj: std.json.ObjectMap = .empty;
            try res_obj.put(aa, "type", .{ .string = rr.type_name });
            try res_obj.put(aa, "name", .{ .string = rr.name });
            if (rr.phase) |phase_name| {
                try res_obj.put(aa, "phase", .{ .string = phase_name });
            }
            try res_obj.put(aa, "action", .{ .string = rr.action });
            try res_obj.put(aa, "updated", .{ .bool = rr.was_updated });
            if (rr.skipped) {
                try res_obj.put(aa, "skipped", .{ .bool = true });
            }
            if (rr.skip_reason) |sr| {
                try res_obj.put(aa, "skip_reason", .{ .string = sr });
            }
            if (rr.error_name) |en| {
                try res_obj.put(aa, "error", .{ .string = en });
            }
            if (rr.error_message) |em| {
                try res_obj.put(aa, "error_message", .{ .string = em });
            }
            if (rr.output) |o| {
                try res_obj.put(aa, "output", .{ .string = o });
            }
            try resources_arr.append(.{ .object = res_obj });
        }
        try result.put(aa, "resources", .{ .array = resources_arr });
    }

    try obj.put(aa, "result", .{ .object = result });

    const node = node_info.getNodeInfo(aa) catch null;
    if (node) |n| {
        const node_json = try std.fmt.allocPrint(aa, "{f}", .{std.json.fmt(n, .{})});
        const node_parsed = try std.json.parseFromSlice(std.json.Value, aa, node_json, .{});
        const node_clone = try cloneJsonValue(aa, node_parsed.value);
        try obj.put(aa, "node", node_clone);
    }

    const body = try std.fmt.allocPrint(aa, "{f}", .{std.json.fmt(std.json.Value{ .object = obj }, .{})});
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

fn sendCallback(allocator: std.mem.Allocator, callback_url: []const u8, event_data: []const u8, status: []const u8, err_msg: ?[]const u8, err_detail: ?[]const u8, prov_result: ?*const provision.ProvisionResult, endpoint: []const u8, tls_auth: TlsClientAuth) void {
    const body = buildCallbackBody(allocator, event_data, status, err_msg, err_detail, prov_result) catch |err| {
        std.debug.print("[agent] failed to build callback body: {}\n", .{err});
        return;
    };
    defer allocator.free(body);

    var callback_url_buf: [512]u8 = undefined;
    std.debug.print("[agent] callback POST {s}\n", .{http.maskUrlPassword(callback_url, &callback_url_buf)});

    // Use mTLS if callback host matches endpoint host
    const use_tls_auth = originMatches(callback_url, endpoint);
    const cfg = http.Config{
        .max_timeout_s = AGENT_CALLBACK_TIMEOUT_S,
        .client_cert = if (use_tls_auth) tls_auth.cert else null,
        .client_key = if (use_tls_auth) tls_auth.key else null,
        .retry = .{ .max_attempts = 3, .initial_backoff_ms = 1000 },
    };
    var client = http.Client.init(allocator, cfg) catch |err| {
        std.debug.print("[agent] failed to init HTTP client: {}\n", .{err});
        return;
    };
    defer client.deinit();

    var req = http.Request.build(allocator, .POST, callback_url, .{
        .body = body,
        .headers = .{ .@"Content-Type" = "application/json" },
    }) catch |err| {
        std.debug.print("[agent] failed to build request: {}\n", .{err});
        return;
    };
    defer req.deinit();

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

fn runSseMode(allocator: std.mem.Allocator, endpoint: []const u8, node_name: []const u8, default_callback: ?[]const u8, tls_auth: TlsClientAuth, heartbeat: bool) void {
    // Convert http(s) URL to ws(s) URL
    const ws_endpoint = blk: {
        if (std.mem.startsWith(u8, endpoint, "https://")) {
            break :blk std.fmt.allocPrint(allocator, "wss://{s}", .{endpoint["https://".len..]}) catch endpoint;
        } else if (std.mem.startsWith(u8, endpoint, "http://")) {
            break :blk std.fmt.allocPrint(allocator, "ws://{s}", .{endpoint["http://".len..]}) catch endpoint;
        }
        break :blk endpoint;
    };
    defer if (ws_endpoint.ptr != endpoint.ptr) allocator.free(ws_endpoint);

    var endpoint_buf: [512]u8 = undefined;
    const display_endpoint = http.maskUrlPassword(ws_endpoint, &endpoint_buf);
    std.debug.print("[agent] node={s}, connecting to {s}\n", .{ node_name, display_endpoint });

    var backoff_ms: u64 = INITIAL_BACKOFF_MS;
    while (true) {
        wsConnect(allocator, ws_endpoint, node_name, default_callback, tls_auth, heartbeat) catch {
            std.debug.print("[agent] reconnecting in {d}ms...\n", .{backoff_ms});
            global_io.io().sleep(.fromNanoseconds(backoff_ms * std.time.ns_per_ms), .awake) catch {};
            backoff_ms = @min(backoff_ms * 2, MAX_BACKOFF_MS);
            continue;
        };

        backoff_ms = INITIAL_BACKOFF_MS;
        std.debug.print("[agent] connection closed, reconnecting...\n", .{});
    }
}

fn wsConnect(allocator: std.mem.Allocator, endpoint: []const u8, node_name: []const u8, default_callback: ?[]const u8, tls_auth: TlsClientAuth, heartbeat: bool) !void {
    const curl = @import("../curl.zig");
    const io = global_io.io();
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

    // mTLS client certificate
    if (tls_auth.cert) |cert| {
        const cert_z = try allocator.dupeSentinel(u8, cert, 0);
        defer allocator.free(cert_z);
        _ = curl.curl_easy_setopt(handle, .CURLOPT_SSLCERT, cert_z.ptr);
    }
    if (tls_auth.key) |key| {
        const key_z = try allocator.dupeSentinel(u8, key, 0);
        defer allocator.free(key_z);
        _ = curl.curl_easy_setopt(handle, .CURLOPT_SSLKEY, key_z.ptr);
    }

    // Custom headers
    var headers: ?*curl.curl_slist = null;
    const node_header = try std.fmt.allocPrint(allocator, "X-Hola-Node: {s}\x00", .{node_name});
    defer allocator.free(node_header);
    headers = curl.curl_slist_append(headers, @ptrCast(node_header.ptr));
    const platform_header = try std.fmt.allocPrint(allocator, "X-Hola-Platform: {s}\x00", .{node_info.getOs()});
    defer allocator.free(platform_header);
    headers = curl.curl_slist_append(headers, @ptrCast(platform_header.ptr));
    const arch_header = try std.fmt.allocPrint(allocator, "X-Hola-Arch: {s}\x00", .{node_info.getCpuArch()});
    defer allocator.free(arch_header);
    headers = curl.curl_slist_append(headers, @ptrCast(arch_header.ptr));
    if (headers) |h| {
        _ = curl.curl_easy_setopt(handle, .CURLOPT_HTTPHEADER, h);
    }
    defer if (headers) |h| curl.curl_slist_free_all(h);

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

    var sockfd: curl.curl_socket_t = curl.CURL_SOCKET_BAD;
    if (curl.curl_easy_getinfo(handle, .CURLINFO_ACTIVESOCKET, &sockfd) != .CURLE_OK or sockfd == curl.CURL_SOCKET_BAD) {
        std.debug.print("[agent] failed to get WebSocket socket\n", .{});
        return error.ConnectionFailed;
    }

    std.debug.print("[agent] WebSocket connected, receiving frames\n", .{});

    // Reassembly buffer: a message may span multiple recv chunks and frames.
    var msg_buf = std.ArrayList(u8).empty;
    defer msg_buf.deinit(allocator);

    var last_rx: i64 = std.Io.Timestamp.now(io, .real).toMilliseconds();
    var last_ping: i64 = last_rx;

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
            last_rx = std.Io.Timestamp.now(io, .real).toMilliseconds();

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
                if (!std.mem.eql(u8, msg_buf.items, "pong")) {
                    handleWsMessage(allocator, msg_buf.items, default_callback, endpoint, tls_auth);
                }
                msg_buf.clearRetainingCapacity();
                // A task can run for minutes inside handleWsMessage; don't
                // count that time as idle or we'd tear down a live connection.
                last_rx = std.Io.Timestamp.now(io, .real).toMilliseconds();
                last_ping = last_rx;
            }
        }

        const now = std.Io.Timestamp.now(io, .real).toMilliseconds();
        if (heartbeat and now - last_rx > WS_IDLE_TIMEOUT_MS) {
            std.debug.print("[agent] no data for {d}s, assuming dead connection\n", .{@divTrunc(now - last_rx, 1000)});
            return error.ConnectionFailed;
        }
        if (heartbeat and now - last_ping >= WS_PING_INTERVAL_MS) {
            var sent: usize = 0;
            const send_rc = curl.curl_ws_send(handle, "ping", 4, &sent, 0, curl.CURLWS_TEXT);
            if (send_rc != .CURLE_OK and send_rc != .CURLE_AGAIN) {
                std.debug.print("[agent] WebSocket ping failed: {s}\n", .{std.mem.span(curl.curl_easy_strerror(send_rc))});
                return error.ConnectionFailed;
            }
            last_ping = now;
        }

        var pfds = [_]std.posix.pollfd{.{ .fd = sockfd, .events = std.posix.POLL.IN, .revents = 0 }};
        _ = std.posix.poll(&pfds, WS_POLL_TIMEOUT_MS) catch |err| {
            std.debug.print("[agent] poll failed: {}\n", .{err});
            return error.ConnectionFailed;
        };
    }
}

fn handleWsMessage(allocator: std.mem.Allocator, msg: []const u8, default_callback: ?[]const u8, endpoint: []const u8, tls_auth: TlsClientAuth) void {
    // Parse {"type": "task"|"snapshot-task", "data": {...}}
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, msg, .{}) catch |err| {
        std.debug.print("[agent] failed to parse WS message: {}\n", .{err});
        return;
    };
    defer parsed.deinit();

    if (parsed.value != .object) return;
    const obj = parsed.value.object;

    const msg_type = blk: {
        if (obj.get("type")) |v| {
            if (v == .string) break :blk v.string;
        }
        break :blk "";
    };

    if (std.mem.eql(u8, msg_type, "task") or std.mem.eql(u8, msg_type, "snapshot-task")) {
        if (obj.get("data")) |data_val| {
            const task_json = std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(data_val, .{})}) catch return;
            defer allocator.free(task_json);
            handleTaskJson(allocator, task_json, default_callback, endpoint, tls_auth);
        }
    }
}

// -- Watch (polling) mode --

fn runWatchMode(allocator: std.mem.Allocator, endpoint: []const u8, node_name: []const u8, interval_s: u32, default_callback: ?[]const u8, tls_auth: TlsClientAuth) void {
    var endpoint_buf: [512]u8 = undefined;
    const display_endpoint = http.maskUrlPassword(endpoint, &endpoint_buf);
    std.debug.print("[agent] watch mode, node={s}, polling {s} every {d}s\n", .{ node_name, display_endpoint, interval_s });

    while (true) {
        pollOnce(allocator, endpoint, node_name, default_callback, tls_auth);
        global_io.io().sleep(.fromNanoseconds(@as(u64, interval_s) * std.time.ns_per_s), .awake) catch {};
    }
}

fn pollOnce(allocator: std.mem.Allocator, endpoint: []const u8, node_name: []const u8, default_callback: ?[]const u8, tls_auth: TlsClientAuth) void {
    const cfg = http.Config{
        .max_timeout_s = AGENT_POLL_TIMEOUT_S,
        .client_cert = tls_auth.cert,
        .client_key = tls_auth.key,
    };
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
                const task_json = std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(item, .{})}) catch continue;
                defer allocator.free(task_json);
                handleTaskJson(allocator, task_json, default_callback, endpoint, tls_auth);
            }
        },
        .object => {
            handleTaskJson(allocator, resp.body, default_callback, endpoint, tls_auth);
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
    const tls_auth = TlsClientAuth{
        .cert = res.args.@"client-cert",
        .key = res.args.@"client-key",
    };
    // Fail fast (with a specific reason) if cert/key aren't readable by us;
    // libcurl would otherwise report only a generic "unable to set private
    // key file". Message is already printed inside the helper.
    http.validateClientAuthFiles(tls_auth.cert, tls_auth.key) catch std.process.exit(1);

    const ws_heartbeat = res.args.@"ws-heartbeat" != 0;

    const agent_mode = res.args.mode orelse "ws";
    if (std.mem.eql(u8, agent_mode, "ws") or std.mem.eql(u8, agent_mode, "sse")) {
        runSseMode(allocator, endpoint, node_name, default_callback, tls_auth, ws_heartbeat);
    } else if (std.mem.eql(u8, agent_mode, "watch")) {
        runWatchMode(allocator, endpoint, node_name, interval, default_callback, tls_auth);
    } else {
        std.debug.print("Invalid mode: {s}\n", .{agent_mode});
        std.debug.print("Valid modes: ws, watch\n", .{});
        return error.InvalidMode;
    }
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
        \\      --ws-heartbeat       Enable app-level heartbeat: send "ping" every 30s and drop
        \\                           the connection after 90s without any inbound data. Requires
        \\                           the hub to auto-reply "pong" (e.g. Durable Object
        \\                           setWebSocketAutoResponse). Off by default: without it, dead
        \\                           connections are only detected by TCP keepalive / send errors.
        \\
        \\Task JSON Format:
        \\  {"url": "https://r2.example.com/task.rb", "phase": "deploy", "callback": "https://example.com/done", ...}
        \\
        \\  - url       (required) Provision script URL
        \\  - phase     (optional) Execute only this provisioning phase
        \\  - callback  (optional) Callback URL for this task (overrides --callback)
        \\  - ...       All other fields are passed through to callback
        \\
        \\Callback POST Body:
        \\  Original fields (minus url/callback) + result + node info
        \\  {"task_id": "abc", "result": {"status": "ok"}, "node": {"hostname": "...", ...}}
        \\
        \\WebSocket Mode (default):
        \\  hola agent https://hub.example.com/nodes/mynode/events
        \\  hola agent --node-name web-01 https://hub.example.com/nodes/web-01/events
        \\
        \\Watch Mode:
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

test "originMatches same origin" {
    try std.testing.expect(originMatches("https://hub.example.com/events", "https://hub.example.com/callback"));
}

test "originMatches implicit vs explicit port 443" {
    try std.testing.expect(originMatches("https://hub.example.com/a", "https://hub.example.com:443/b"));
}

test "originMatches wss equals https" {
    try std.testing.expect(originMatches("wss://hub.example.com:443/ws", "https://hub.example.com/callback"));
}

test "originMatches different port" {
    try std.testing.expect(!originMatches("https://hub.example.com/a", "https://hub.example.com:8443/b"));
}

test "originMatches https vs http" {
    try std.testing.expect(!originMatches("https://hub.example.com/a", "http://hub.example.com/b"));
}

test "originMatches different host" {
    try std.testing.expect(!originMatches("https://a.example.com/x", "https://b.example.com/x"));
}

test "originMatches invalid url" {
    try std.testing.expect(!originMatches("not-a-url", "https://hub.example.com/x"));
}
