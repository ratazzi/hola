const std = @import("std");
const http = @import("../http.zig");
const global_io = @import("../global_io.zig");
const logger = @import("../logger.zig");
const base_resource = @import("../base_resource.zig");
const modern_display = @import("../modern_provision_display.zig");

pub const PROVISION_FETCH_TIMEOUT_S: u32 = 300;

pub const BagArgs = struct {
    data_bag: ?[]const u8 = null,
    data_bag_url: ?[]const u8 = null,
    secrets_bag: ?[]const u8 = null,
    secrets_bag_url: ?[]const u8 = null,
    client_cert: ?[]const u8 = null,
    client_key: ?[]const u8 = null,
    /// Script being run. An HTTP(S) URL is the only origin that receives credentials.
    script: ?[]const u8 = null,
};

pub const ResolvedBags = struct {
    allocator: std.mem.Allocator,
    data_bag: ?[]const u8,
    secrets_bag: ?[]const u8,
    owned_data_bag: ?[]const u8 = null,
    owned_secrets_bag: ?[]const u8 = null,

    pub fn deinit(self: *ResolvedBags) void {
        if (self.owned_data_bag) |value| self.allocator.free(value);
        if (self.owned_secrets_bag) |value| self.allocator.free(value);
        self.* = undefined;
    }
};

pub fn parseOutputMode(output_mode: ?[]const u8) !modern_display.OutputMode {
    if (output_mode) |mode| {
        if (std.mem.eql(u8, mode, "pretty")) return .pretty;
        if (std.mem.eql(u8, mode, "plain")) return .plain;
        std.debug.print("Invalid output mode: {s}\nValid modes: pretty, plain\n", .{mode});
        return error.InvalidOutputMode;
    }
    // Without a terminal, pretty output is identical to plain.
    return .pretty;
}

/// Download `url`, sending the origin's credentials only if it is same-origin.
/// On failure the reason is in `base_resource.getProvisionErrorDetail()`, with any password redacted.
pub fn fetch(allocator: std.mem.Allocator, origin: http.Origin, url: []const u8) ![]u8 {
    _ = std.Uri.parse(url) catch return error.InvalidUrl;
    var client = try http.Client.init(allocator, .{ .origin = origin, .max_timeout_s = PROVISION_FETCH_TIMEOUT_S });
    defer client.deinit();

    var response = client.get(url, null) catch |err| {
        var detail_buf: [1024]u8 = undefined;
        const detail = if (http.getLastError()) |text| http.redactPassword(url, text, &detail_buf) else @errorName(err);
        base_resource.recordProvisionErrorDetail("download failed: {s}", .{detail});
        return error.DownloadFailed;
    };
    defer response.deinit();

    if (response.status < 200 or response.status >= 300) {
        const hint = if (response.status >= 300 and response.status < 400 and origin.cert != null)
            " (redirects are not followed with a client certificate, use the final URL)"
        else
            "";
        base_resource.recordProvisionErrorDetail("download returned HTTP {d}{s}", .{ response.status, hint });
        return error.DownloadFailed;
    }
    return allocator.dupe(u8, response.body);
}

/// `fetch` for a CLI command, reporting progress and errors on stderr.
pub fn fetchPrinting(allocator: std.mem.Allocator, origin: http.Origin, url: []const u8) ![]u8 {
    var url_buf: [512]u8 = undefined;
    const display_url = http.maskUrlPassword(url, &url_buf);
    std.debug.print("[fetch] Downloading {s}\n", .{display_url});
    return fetch(allocator, origin, url) catch |err| {
        const detail = if (err == error.DownloadFailed) base_resource.getProvisionErrorDetail() else null;
        std.debug.print("Error: {s}\nURL: {s}\n", .{ detail orelse @errorName(err), display_url });
        return err;
    };
}

pub fn isHttpUrl(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "http://") or std.mem.startsWith(u8, path, "https://");
}

/// A remote script owns the credentials, so other origins get neither Basic nor
/// the client certificate. With a local script the certificate is for the bag URL.
fn bagOrigin(args: BagArgs, url: []const u8) http.Origin {
    const script = args.script orelse "";
    return .{ .endpoint = if (isHttpUrl(script)) script else url, .cert = args.client_cert, .key = args.client_key };
}

test "bag credentials belong to the remote script's origin" {
    const url = "https://bags.test/a.json";
    var args = BagArgs{ .client_cert = "c", .client_key = "k", .script = "https://u:p@hub.test/a.rb" };
    try std.testing.expect(!bagOrigin(args, url).matches(url));
    try std.testing.expect(bagOrigin(args, url).matches("https://hub.test/a.json"));
    args.script = "/tmp/a.rb";
    try std.testing.expect(bagOrigin(args, url).matches(url));
    args.script = null;
    try std.testing.expect(bagOrigin(args, url).matches(url));
}

pub fn resolveBags(allocator: std.mem.Allocator, args: BagArgs) !ResolvedBags {
    if (args.data_bag != null and args.data_bag_url != null) {
        std.debug.print("Error: --data-bag and --data-bag-url are mutually exclusive\n", .{});
        return error.InvalidArguments;
    }
    if (args.secrets_bag != null and args.secrets_bag_url != null) {
        std.debug.print("Error: --secrets-bag and --secrets-bag-url are mutually exclusive\n", .{});
        return error.InvalidArguments;
    }

    try http.validateClientAuthFiles(args.client_cert, args.client_key);

    var owned_data_bag: ?[]const u8 = null;
    errdefer if (owned_data_bag) |value| allocator.free(value);
    if (args.data_bag_url) |url| {
        owned_data_bag = fetchPrinting(allocator, bagOrigin(args, url), url) catch |err| {
            std.debug.print("Failed to fetch data_bag from URL\n", .{});
            if (logger.getLogPath()) |log_path| std.debug.print("Log file: {s}\n", .{log_path});
            return err;
        };
    }

    var owned_secrets_bag: ?[]const u8 = null;
    errdefer if (owned_secrets_bag) |value| allocator.free(value);
    if (args.secrets_bag_url) |url| {
        owned_secrets_bag = fetchPrinting(allocator, bagOrigin(args, url), url) catch |err| {
            std.debug.print("Failed to fetch secrets_bag from URL\n", .{});
            if (logger.getLogPath()) |log_path| std.debug.print("Log file: {s}\n", .{log_path});
            return err;
        };
    }

    return .{
        .allocator = allocator,
        .data_bag = owned_data_bag orelse args.data_bag,
        .secrets_bag = owned_secrets_bag orelse args.secrets_bag,
        .owned_data_bag = owned_data_bag,
        .owned_secrets_bag = owned_secrets_bag,
    };
}

test "output mode defaults to pretty and accepts plain" {
    try std.testing.expectEqual(modern_display.OutputMode.pretty, try parseOutputMode(null));
    try std.testing.expectEqual(modern_display.OutputMode.pretty, try parseOutputMode("pretty"));
    try std.testing.expectEqual(modern_display.OutputMode.plain, try parseOutputMode("plain"));
    try std.testing.expectError(error.InvalidOutputMode, parseOutputMode("verbose"));
}
