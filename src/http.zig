//! Stateless HTTP JSON endpoint adapter. Host owns sockets, TLS and header parsing.
const std = @import("std");
const rpc = @import("rpc.zig");
const protocol = @import("protocol.zig");
const Server = @import("server.zig").Server;
pub const Request = struct {
    method: []const u8 = "POST",
    path: []const u8 = "/mcp",
    origin: ?[]const u8 = null,
    host: ?[]const u8 = null,
    authorization: ?[]const u8 = null,
    content_type: []const u8 = "application/json",
    accept_json: bool = true,
    accept_sse: bool = true,
    prefer_sse: bool = false,
    last_event_id: ?[]const u8 = null,
    version: ?[]const u8 = null,
    rpc_method: ?[]const u8 = null,
    rpc_name: ?[]const u8 = null,
    body: []const u8,
};
pub const Response = struct {
    status: u16,
    body: ?[]u8 = null,
    content_type: []const u8 = "application/json",
    pub fn deinit(self: Response, a: std.mem.Allocator) void {
        if (self.body) |b| a.free(b);
    }
};
pub const Policy = struct {
    path: []const u8 = "/mcp",
    origins: []const []const u8 = &.{},
    hosts: []const []const u8 = &.{},
    max_authorization_bytes: usize = 16 * 1024,
    allow_get_stream: bool = true,
    context: ?*anyopaque = null,
    authorize: ?*const fn (?*anyopaque, ?[]const u8) bool = null,
};
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn field(v: std.json.Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    return if (x == .string) x.string else null;
}
fn match(actual: ?[]const u8, expected: ?[]const u8) bool {
    if (actual == null or expected == null) return actual == null and expected == null;
    return eq(actual.?, expected.?);
}
pub fn handle(server: *const Server, a: std.mem.Allocator, policy: Policy, req: Request) !Response {
    if (req.origin) |origin| {
        var allowed = false;
        for (policy.origins) |candidate| if (eq(origin, candidate)) {
            allowed = true;
            break;
        };
        if (!allowed) return .{ .status = 403 };
    }
    if (req.host) |host| {
        if (policy.hosts.len != 0) {
            var allowed = false;
            for (policy.hosts) |candidate| if (eq(host, candidate)) {
                allowed = true;
                break;
            };
            if (!allowed) return .{ .status = 421 };
        }
    }
    if (req.authorization) |authorization| if (authorization.len > policy.max_authorization_bytes) return .{ .status = 431 };
    if (policy.authorize) |auth| {
        if (!auth(policy.context, req.authorization)) return .{ .status = 401 };
    }
    if (!eq(req.path, policy.path)) return .{ .status = 404 };
    if (eq(req.method, "GET")) {
        if (!policy.allow_get_stream or !req.accept_sse) return .{ .status = 406 };
        // A host can replace this initial heartbeat with a live event pump.
        // Returning a valid event stream keeps transport policy separate from
        // connection ownership and prevents a request from hanging forever.
        const heartbeat = try a.dupe(u8, ": connected\n\n");
        return .{ .status = 200, .content_type = "text/event-stream", .body = heartbeat };
    }
    if (!eq(req.method, "POST")) return .{ .status = 405 };
    if (!isJsonContentType(req.content_type)) return .{ .status = 415 };
    if (!req.accept_json and !req.accept_sse) return .{ .status = 406 };
    if (req.prefer_sse and !req.accept_sse) return .{ .status = 406 };
    if (req.body.len > server.max_request_bytes) return .{ .status = 413 };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const workspace = arena.allocator();
    var parsed = rpc.parse(workspace, req.body, server.max_request_bytes) catch |err| {
        if (err == error.OutOfMemory) return err;
        return .{ .status = 400, .body = try rpc.failure(a, .null, -32600, "Invalid request") };
    };
    defer parsed.deinit();
    const env = parsed.envelope;
    if (env.kind != .request and env.kind != .notification) return .{ .status = 400 };
    if (env.kind == .notification) return .{ .status = 202 };
    const params = env.params orelse std.json.Value.null;
    const meta = if (params == .object) params.object.get("_meta") orelse .null else .null;
    const version = field(meta, "io.modelcontextprotocol/protocolVersion");
    const method = env.method.?;
    const name = if (eq(method, "tools/call") or eq(method, "prompts/get")) field(params, "name") else if (eq(method, "resources/read")) field(params, "uri") else null;
    if (version == null or !match(req.version, version) or !match(req.rpc_method, method) or !match(req.rpc_name, name))
        return .{ .status = 400, .body = try rpc.failure(a, env.id.?, -32020, "Header mismatch") };
    if (!eq(version.?, protocol.modern_version)) return .{ .status = 400, .body = try rpc.failureWithData(a, env.id.?, -32022, "Unsupported protocol version", .{ .supported = [_][]const u8{protocol.modern_version}, .requested = version.? }) };
    const body = (try server.handleParsed(a, workspace, env)) orelse return .{ .status = 202 };
    const use_sse = req.prefer_sse or (!req.accept_json and req.accept_sse);
    if (!use_sse) return .{ .status = 200, .body = body };
    defer a.free(body);
    return .{ .status = 200, .content_type = "text/event-stream", .body = try @import("sse.zig").encode(a, body) };
}
fn isJsonContentType(value: []const u8) bool {
    const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    return eq(std.mem.trim(u8, value[0..end], " \t"), "application/json") or eq(std.mem.trim(u8, value[0..end], " \t"), "application/json-rpc");
}
test "HTTP origin, method and metadata checks" {
    const a = std.testing.allocator;
    const server: Server = .{ .info = .{ .name = "test", .version = "1" }, .tools = &.{} };
    var req: Request = .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}", .version = protocol.modern_version, .rpc_method = "tools/list" };
    req.origin = "https://untrusted.example";
    try std.testing.expectEqual(@as(u16, 403), (try handle(&server, a, .{}, req)).status);
    req.origin = null;
    const ok = try handle(&server, a, .{}, req);
    defer ok.deinit(a);
    try std.testing.expectEqual(@as(u16, 200), ok.status);
    req.rpc_method = "tools/call";
    const bad = try handle(&server, a, .{}, req);
    defer bad.deinit(a);
    try std.testing.expectEqual(@as(u16, 400), bad.status);
}

test "HTTP negotiates JSON-only and SSE-only clients" {
    const a = std.testing.allocator;
    const server: Server = .{ .info = .{ .name = "test", .version = "1" }, .tools = &.{} };
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}";

    const json = try handle(&server, a, .{}, .{ .body = body, .version = protocol.modern_version, .rpc_method = "tools/list", .accept_json = true, .accept_sse = false });
    defer json.deinit(a);
    try std.testing.expectEqual(@as(u16, 200), json.status);
    try std.testing.expectEqualStrings("application/json", json.content_type);

    const sse = try handle(&server, a, .{}, .{ .body = body, .version = protocol.modern_version, .rpc_method = "tools/list", .accept_json = false, .accept_sse = true });
    defer sse.deinit(a);
    try std.testing.expectEqual(@as(u16, 200), sse.status);
    try std.testing.expectEqualStrings("text/event-stream", sse.content_type);
    try std.testing.expect(std.mem.startsWith(u8, sse.body.?, "event: message\n"));

    try std.testing.expectEqual(@as(u16, 406), (try handle(&server, a, .{}, .{ .body = body, .version = protocol.modern_version, .rpc_method = "tools/list", .accept_json = false, .accept_sse = false })).status);
}
