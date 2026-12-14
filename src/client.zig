//! Request encoding and response correlation; caller owns transport and IDs.
const std = @import("std");
const rpc = @import("rpc.zig");
pub fn requestValue(allocator: std.mem.Allocator, id: std.json.Value, method: []const u8, params: std.json.Value) ![]u8 {
    if (method.len == 0) return error.InvalidMethod;
    if (id != .integer and id != .string) return error.InvalidId;
    if (params == .null) return std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .method = method }, .{});
    if (params != .object and params != .array) return error.InvalidParams;
    return std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params }, .{});
}
pub fn request(allocator: std.mem.Allocator, id: i64, method: []const u8, params: std.json.Value) ![]u8 {
    return requestValue(allocator, .{ .integer = id }, method, params);
}
pub fn response(allocator: std.mem.Allocator, bytes: []const u8, max_bytes: usize, id: i64) !rpc.Parsed {
    return responseValue(allocator, bytes, max_bytes, .{ .integer = id });
}
pub fn responseValue(allocator: std.mem.Allocator, bytes: []const u8, max_bytes: usize, id: std.json.Value) !rpc.Parsed {
    var parsed = try rpc.parse(allocator, bytes, max_bytes);
    errdefer parsed.deinit();
    const envelope = parsed.envelope;
    if (envelope.kind != .success and envelope.kind != .failure) return error.ExpectedResponse;
    const actual = envelope.id orelse return error.MismatchedId;
    if (!sameId(actual, id)) return error.MismatchedId;
    return parsed;
}
fn sameId(a: std.json.Value, b: std.json.Value) bool {
    if (a == .integer and b == .integer) return a.integer == b.integer;
    if (a == .string and b == .string) return std.mem.eql(u8, a.string, b.string);
    return false;
}
test "correlate response" {
    const a = std.testing.allocator;
    const bytes = try request(a, 3, "ping", .null);
    defer a.free(bytes);
    var req = try rpc.parse(a, bytes, 1024);
    defer req.deinit();
    try std.testing.expectEqual(rpc.Kind.request, req.envelope.kind);
    const reply = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}";
    var parsed = try response(a, reply, 1024, 3);
    defer parsed.deinit();
    try std.testing.expectError(error.MismatchedId, response(a, reply, 1024, 4));
}

pub const Client = struct {
    context: ?*anyopaque = null,
    exchange: *const fn (?*anyopaque, std.mem.Allocator, []const u8) anyerror![]u8,
    next_id: i64 = 1,
    max_response_bytes: usize = 1024 * 1024,
    /// Exchange must return allocator-owned response bytes.
    pub fn call(self: *Client, a: std.mem.Allocator, method: []const u8, params: std.json.Value) !rpc.Parsed {
        if (self.next_id == std.math.maxInt(i64)) return error.IdExhausted;
        const id = self.next_id;
        self.next_id += 1;
        const bytes = try request(a, id, method, params);
        defer a.free(bytes);
        const reply = try self.exchange(self.context, a, bytes);
        defer a.free(reply);
        return response(a, reply, self.max_response_bytes, id);
    }

    pub fn callWithId(self: *Client, a: std.mem.Allocator, id: std.json.Value, method: []const u8, params: std.json.Value) !rpc.Parsed {
        const bytes = try requestValue(a, id, method, params);
        defer a.free(bytes);
        const reply = try self.exchange(self.context, a, bytes);
        defer a.free(reply);
        return responseValue(a, reply, self.max_response_bytes, id);
    }

    pub fn listTools(self: *Client, a: std.mem.Allocator) !rpc.Parsed {
        return self.call(a, "tools/list", .null);
    }

    pub fn readResource(self: *Client, a: std.mem.Allocator, uri: []const u8) !rpc.Parsed {
        const raw = try std.json.Stringify.valueAlloc(a, .{ .uri = uri }, .{});
        defer a.free(raw);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        return self.call(a, "resources/read", parsed.value);
    }
};
fn loopback(ctx: ?*anyopaque, a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const server: *const @import("server.zig").Server = @ptrCast(@alignCast(ctx.?));
    return (try server.handle(a, bytes)) orelse error.MissingResponse;
}
test "client loopback call" {
    const a = std.testing.allocator;
    var server: @import("server.zig").Server = .{ .info = .{ .name = "test", .version = "1" }, .tools = &.{} };
    var c: Client = .{ .context = &server, .exchange = loopback };
    var result = try c.call(a, "ping", .null);
    defer result.deinit();
    try std.testing.expectEqual(rpc.Kind.success, result.envelope.kind);
}

pub fn notification(a: std.mem.Allocator, method: []const u8, params: std.json.Value) ![]u8 {
    if (method.len == 0) return error.InvalidMethod;
    if (params == .null) return std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = method }, .{});
    if (params != .object and params != .array) return error.InvalidParams;
    return std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = method, .params = params }, .{});
}
/// Legacy client lifecycle over caller-provided exchange and notification callbacks.
pub const LegacyClient = struct {
    client: Client,
    send: *const fn (?*anyopaque, []const u8) anyerror!void,
    ready: bool = false,
    pub fn initialize(self: *LegacyClient, a: std.mem.Allocator, info: @import("protocol.zig").Implementation) !void {
        if (self.ready) return error.AlreadyInitialized;
        const version = @import("protocol.zig").legacy_version;
        const raw = try std.json.Stringify.valueAlloc(a, .{ .protocolVersion = version, .capabilities = .{}, .clientInfo = info }, .{});
        defer a.free(raw);
        const params = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer params.deinit();
        var reply = try self.client.call(a, "initialize", params.value);
        defer reply.deinit();
        if (reply.envelope.kind != .success) return error.InitializeFailed;
        const result = reply.envelope.result orelse return error.InitializeFailed;
        if (result != .object) return error.InitializeFailed;
        const negotiated = result.object.get("protocolVersion") orelse return error.InitializeFailed;
        if (negotiated != .string or !std.mem.eql(u8, negotiated.string, version)) return error.UnsupportedVersion;
        const msg = try notification(a, "notifications/initialized", .null);
        defer a.free(msg);
        try self.send(self.client.context, msg);
        self.ready = true;
    }
    pub fn call(self: *LegacyClient, a: std.mem.Allocator, method: []const u8, params: std.json.Value) !rpc.Parsed {
        if (!self.ready) return error.NotInitialized;
        return self.client.call(a, method, params);
    }
};
