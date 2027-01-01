const std = @import("std");
const clap = @import("clap");
const provision = @import("../provision.zig");
const http = @import("../http.zig");
const global_io = @import("../global_io.zig");
const common = @import("common.zig");
const base_resource = @import("../base_resource.zig");
const remote = @import("../remote_provision.zig");
const remote_protocol = @import("../remote_protocol.zig");

const params = clap.parseParamsComptime(
    \\-h, --help            Show help for provision
    \\-o, --output <MODE>   Output mode: pretty (default) or plain
    \\    --phase <NAME>     Execute only the named phase
    \\    --data-bag <JSON>        JSON string to inject as data_bag
    \\    --data-bag-url <URL>     Fetch data_bag JSON from URL
    \\    --secrets-bag <JSON>     JSON string to inject as secrets_bag
    \\    --secrets-bag-url <URL>  Fetch secrets_bag JSON from URL
    \\    --client-cert <PATH>     Client certificate for mTLS
    \\    --client-key <PATH>      Client private key for mTLS
    \\    --host <HOST>            Provision over SSH ([user@]hostname)
    \\    --port <PORT>            SSH port (default: ~/.ssh/config, then 22)
    \\    --identity <PATH>        SSH private key (default: agent, then ~/.ssh/config IdentityFile)
    \\    --known-hosts <PATH>     OpenSSH known_hosts file
    \\    --remote-binary <PATH>   Local Hola build to upload instead of the GitHub release
    \\    --bundle <PATH>          Upload this directory with the script
    \\    --sudo                   Run remote provision using sudo -n
    \\    --request-stdin          Internal remote worker protocol
    \\<path>                Path to provision file (.rb)
    \\
);

const parsers = .{
    .path = clap.parsers.string,
    .MODE = clap.parsers.string,
    .NAME = clap.parsers.string,
    .JSON = clap.parsers.string,
    .PATH = clap.parsers.string,
    .URL = clap.parsers.string,
    .HOST = clap.parsers.string,
    .PORT = clap.parsers.string,
};

/// Run a local script, or download it first when the path is an HTTP(S) URL.
fn runScript(allocator: std.mem.Allocator, cert: ?[]const u8, key: ?[]const u8, options: provision.Options) !provision.ProvisionResult {
    const path = options.script_path;
    if (!common.isHttpUrl(path)) return provision.run(allocator, options);
    var opts = options;
    opts.origin = .{ .endpoint = path, .cert = cert, .key = key };
    const body = try common.fetchPrinting(allocator, opts.origin.?, path);
    defer allocator.free(body);
    return runDownloaded(allocator, body, opts);
}

/// Run a downloaded script from a private temp file, then delete the file.
pub fn runDownloaded(allocator: std.mem.Allocator, body: []const u8, options: provision.Options) !provision.ProvisionResult {
    const io = global_io.io();
    const temp_dir = global_io.getEnvOwned(allocator, "TMPDIR") catch
        try allocator.dupe(u8, "/tmp");
    defer allocator.free(temp_dir);

    var rand_buf: [8]u8 = undefined;
    io.random(&rand_buf);
    const rand_hex = std.fmt.bytesToHex(rand_buf, .lower);
    const temp_file = try allocator.print("{s}/provision-{d}-{s}.rb", .{ temp_dir, std.Io.Timestamp.now(io, .real).toSeconds(), &rand_hex });
    defer allocator.free(temp_file);

    const file = try std.Io.Dir.cwd().createFile(io, temp_file, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer std.Io.Dir.cwd().deleteFile(io, temp_file) catch {};
    {
        defer file.close(io);
        try file.writeStreamingAll(io, body);
    }
    var opts = options;
    opts.script_path = temp_file;
    return provision.run(allocator, opts);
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

    if (res.args.@"request-stdin" != 0) return runRemoteWorker(allocator);

    if (res.args.host == null and (res.args.port != null or res.args.identity != null or
        res.args.@"known-hosts" != null or res.args.@"remote-binary" != null or
        res.args.bundle != null or res.args.sudo != 0))
    {
        std.debug.print("SSH options require --host.\n", .{});
        return error.InvalidArguments;
    }

    const script_path_or_url = res.positionals[0] orelse return printHelp("Missing provision file path or URL.");

    const output_mode = try common.parseOutputMode(res.args.output);
    const logger = @import("../logger.zig");
    var bags = try common.resolveBags(allocator, .{
        .data_bag = res.args.@"data-bag",
        .data_bag_url = res.args.@"data-bag-url",
        .secrets_bag = res.args.@"secrets-bag",
        .secrets_bag_url = res.args.@"secrets-bag-url",
        .client_cert = res.args.@"client-cert",
        .client_key = res.args.@"client-key",
        .script = script_path_or_url,
    });
    defer bags.deinit();

    if (res.args.host) |host| {
        const port: ?u16 = if (res.args.port) |value| std.fmt.parseInt(u16, value, 10) catch return error.InvalidSshPort else null;
        remote.run(allocator, .{
            .host = host,
            .port = port,
            .identity = res.args.identity,
            .known_hosts = res.args.@"known-hosts",
            .binary = res.args.@"remote-binary",
            .bundle = res.args.bundle,
            .sudo = res.args.sudo != 0,
            .script = script_path_or_url,
            .phase = res.args.phase,
            .output_mode = output_mode,
            .params_json = bags.data_bag,
            .secrets_json = bags.secrets_bag,
        }) catch |err| {
            std.debug.print("Remote provision failed: {s}\n", .{@errorName(err)});
            if (err == error.UnknownHostKey or err == error.HostKeyMismatch or err == error.KnownHostsUnreadable)
                std.debug.print("Verify the server's host key and add it to known_hosts before retrying.\n", .{});
            std.process.exit(1);
        };
        return;
    }

    var result = runScript(allocator, res.args.@"client-cert", res.args.@"client-key", .{
        .script_path = script_path_or_url,
        .output_mode = output_mode,
        .phase = res.args.phase,
        .params_json = bags.data_bag,
        .secrets_json = bags.secrets_bag,
    }) catch |err| {
        if (err == error.UnknownPhase) std.process.exit(1);
        if (err == error.MRubyException) {
            if (logger.getLogPath()) |log_path| {
                std.debug.print("\nLog file: {s}\n", .{log_path});
            }
            std.process.exit(1);
        }
        std.debug.print("Provision failed: {s}\n", .{base_resource.userFacingError(err)});
        if (logger.getLogPath()) |log_path| {
            std.debug.print("Log file: {s}\n", .{log_path});
        }
        std.process.exit(1);
    };
    defer result.deinit(allocator);
}

fn runRemoteWorker(allocator: std.mem.Allocator) !void {
    const io = global_io.io();
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    var buffer: [4096]u8 = undefined;
    while (true) {
        const count = std.Io.File.stdin().readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (count == 0) break;
        if (input.items.len + count > remote_protocol.MAX_REQUEST_BYTES) return error.RemoteRequestTooLarge;
        try input.appendSlice(allocator, buffer[0..count]);
    }
    const parsed = try std.json.parseFromSlice(remote_protocol.Request, allocator, input.items, .{});
    defer parsed.deinit();
    const request = parsed.value;
    if (request.version != remote_protocol.VERSION) return error.RemoteProtocolMismatch;
    const output_mode = try common.parseOutputMode(request.output_mode);
    // Open the controller-created file without replacing its owner or permissions.
    const result_file = try std.Io.Dir.cwd().openFile(io, request.result_path, .{ .mode = .write_only });
    defer result_file.close(io);
    var result = provision.run(allocator, .{
        .script_path = request.script_path,
        .phase = request.phase,
        .output_mode = output_mode,
        .params_json = request.params_json,
        .secrets_json = request.secrets_json,
    }) catch |err| {
        try writeCompletion(allocator, result_file, .{ .success = false, .error_name = @errorName(err) });
        return error.RemoteProvisionFailed;
    };
    defer result.deinit(allocator);
    try writeCompletion(allocator, result_file, .{
        .success = true,
        .executed_count = result.executed_count,
        .updated_count = result.updated_count,
        .skipped_count = result.skipped_count,
        .failed_count = result.failed_count,
        .duration_ms = result.duration_ms,
        .resource_results = result.resource_results.items,
    });
}

fn writeCompletion(allocator: std.mem.Allocator, file: std.Io.File, completion: remote_protocol.Completion) !void {
    const json = try allocator.print("{f}", .{std.json.fmt(completion, .{})});
    defer allocator.free(json);
    try file.writeStreamingAll(global_io.io(), json);
}

fn printHelp(reason: ?[]const u8) !void {
    const io = global_io.io();
    const out = std.Io.File.stdout();
    if (reason) |msg| {
        try out.writeStreamingAll(io, msg);
        try out.writeStreamingAll(io, "\n\n");
    }
    try out.writeStreamingAll(io,
        \\provision
        \\  hola provision [OPTIONS] <file-or-url>
        \\
        \\Run a provisioning script that defines infrastructure resources.
        \\Supports both local files and remote URLs.
        \\
        \\Options:
        \\  -o, --output MODE          Output mode: pretty (default) or plain
        \\      --phase NAME           Execute only the named phase
        \\      --data-bag JSON        JSON string to inject as data_bag
        \\      --data-bag-url URL     Fetch data_bag JSON from URL
        \\      --secrets-bag JSON     JSON string to inject as secrets_bag
        \\      --secrets-bag-url URL  Fetch secrets_bag JSON from URL
        \\      --client-cert PATH     Client certificate for mTLS (PEM)
        \\      --client-key PATH      Client private key for mTLS (PEM)
        \\      --host HOST            Execute on [user@]hostname over SSH
        \\      --port PORT            SSH port (default: ~/.ssh/config, then 22)
        \\      --identity PATH        Private key; otherwise agent, then ~/.ssh/config keys
        \\      --known-hosts PATH     Defaults to ~/.ssh/known_hosts; strict checking
        \\      --remote-binary PATH   Upload this local build instead of the GitHub release
        \\      --bundle DIR           Upload DIR; script must be inside it
        \\      --sudo                 Non-interactive remote sudo -n
        \\
        \\Examples
        \\  # Local file
        \\  hola provision provision.rb
        \\  hola provision ~/.config/hola/provision.rb
        \\
        \\  # Remote URL
        \\  hola provision https://example.com/provision.rb
        \\  hola provision https://username:password@example.com/provision.rb
        \\
        \\  # With data_bag / secrets_bag
        \\  hola provision --data-bag '{"env":"prod"}' provision.rb
        \\  hola provision --secrets-bag '{"token":"sk-xxx"}' provision.rb
        \\
        \\  # Fetch from URL (supports mTLS)
        \\  hola provision --data-bag-url https://config.example.com/params.json provision.rb
        \\  hola provision --secrets-bag-url https://vault.example.com/secrets.json \
        \\    --client-cert cert.pem --client-key key.pem provision.rb
        \\
        \\  # With output mode
        \\  hola provision --output plain provision.rb
        \\  hola provision --phase deploy scripts/deploy.rb
        \\
        \\  # Remote provision (uploads this binary, or downloads the matching release)
        \\  hola provision provision.rb --host deploy@example.com
        \\  hola provision deploy/provision.rb --host deploy@example.com --bundle deploy --sudo
        \\  hola provision provision.rb --host deploy@example.com --remote-binary ./hola-linux-x86_64
        \\
        \\Ruby DSL:
        \\  file \"/tmp/config\" do
        \\    content \"hello\\n\"
        \\    mode \"0644\"
        \\    notifies :run, \"execute[reload]\", :delayed
        \\  end
        \\
        \\  execute \"deploy\" do
        \\    command \"bash deploy.sh\"
        \\    cwd \"/opt/app\"
        \\    only_if { File.exist?(\"/opt/app\") }
        \\  end
        \\
        \\  # Subscribes (alternative to notifies)
        \\  execute \"restart\" do
        \\    command \"systemctl restart app\"
        \\    action :nothing
        \\    subscribes :run, \"file[/etc/app/config]\", :delayed
        \\  end
        \\
    );
}
