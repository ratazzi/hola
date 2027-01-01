const std = @import("std");
const curl = @import("../curl.zig");
const global_io = @import("../global_io.zig");
const Origin = @This();

endpoint: []const u8,
cert: ?[]const u8 = null,
key: ?[]const u8 = null,

fn httpScheme(scheme: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "wss")) return "https";
    if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "ws")) return "http";
    return null;
}

pub fn matches(self: Origin, url: []const u8) bool {
    const base = std.Uri.parse(self.endpoint) catch return false;
    const target = std.Uri.parse(url) catch return false;
    const scheme = httpScheme(base.scheme) orelse return false;
    if (!std.mem.eql(u8, scheme, httpScheme(target.scheme) orelse return false)) return false;
    const port: u16 = if (std.mem.eql(u8, scheme, "https")) 443 else 80;
    if ((base.port orelse port) != (target.port orelse port)) return false;
    return std.ascii.eqlIgnoreCase((base.host orelse return false).percent_encoded, (target.host orelse return false).percent_encoded);
}

/// Resolve without copying endpoint credentials into task metadata or saved callbacks.
pub fn resolve(self: Origin, allocator: std.mem.Allocator, reference: []const u8) ![]u8 {
    if (reference.len == 0 or std.mem.indexOfAny(u8, reference, "\x00\r\n\\") != null) return error.InvalidUrl;
    const uri = try std.Uri.parse(self.endpoint);
    const base = std.Uri{
        .scheme = httpScheme(uri.scheme) orelse return error.InvalidUrl,
        .host = uri.host orelse return error.InvalidUrl,
        .port = uri.port,
        .path = uri.path,
        .query = uri.query,
    };
    const storage = try allocator.alloc(u8, self.endpoint.len + reference.len * 2 + 2);
    defer allocator.free(storage);
    @memcpy(storage[0..reference.len], reference);
    var buf = storage;
    const target = try std.Uri.resolveInPlace(base, reference.len, &buf);
    if (target.host == null or target.host.?.isEmpty() or
        !(std.mem.eql(u8, target.scheme, "https") or std.mem.eql(u8, target.scheme, "http"))) return error.InvalidUrl;
    return allocator.print("{f}", .{target});
}

pub fn applyTls(self: Origin, allocator: std.mem.Allocator, handle: *curl.CURL) !void {
    inline for (.{ self.cert, self.key, global_io.getEnv("SSL_CERT_FILE") }, .{ .CURLOPT_SSLCERT, .CURLOPT_SSLKEY, .CURLOPT_CAINFO }) |path, option| {
        if (path) |file| {
            const z = try allocator.dupeSentinel(u8, file, 0);
            defer allocator.free(z);
            if (curl.curl_easy_setopt(handle, option, z.ptr) != .CURLE_OK) return error.InvalidClientAuth;
        }
    }
}

pub fn authenticatedUrl(self: Origin, allocator: std.mem.Allocator, url: []const u8) !?[]u8 {
    if (!self.matches(url)) return null;
    const base = try std.Uri.parse(self.endpoint);
    var target = try std.Uri.parse(url);
    if (base.user == null or target.user != null) return null;
    target.user = base.user;
    target.password = base.password;
    return try allocator.print("{f}", .{target});
}

test "relative references use HTTP and credentials only reach the original authority" {
    const origin = Origin{ .endpoint = "wss://alice:p%40ss@Hub.test/api/connect" };
    const allocator = std.testing.allocator;
    const url = try origin.resolve(allocator, "../files/a.rb?rev=2");
    defer allocator.free(url);
    try std.testing.expectEqualStrings("https://Hub.test/files/a.rb?rev=2", url);
    const with_auth = (try origin.authenticatedUrl(allocator, url)).?;
    defer allocator.free(with_auth);
    try std.testing.expectEqualStrings("https://alice:p%40ss@Hub.test/files/a.rb?rev=2", with_auth);
    try std.testing.expect(origin.matches("https://hub.test:443/a"));
    try std.testing.expect(!origin.matches("not-a-url"));
    try std.testing.expect(!origin.matches("http://hub.test:443/a"));
    try std.testing.expect(!origin.matches("https://hub.test:8443/a"));
    try std.testing.expect(!origin.matches("https://other.test/a"));
    try std.testing.expectError(error.InvalidUrl, origin.resolve(allocator, "file:///tmp/test.rb"));
}
