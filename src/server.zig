//! Transport-neutral, single-request MCP tool dispatch engine.
//! No sockets, globals, thread creation, browser runtime or hidden I/O.
const std = @import("std");
const rpc = @import("rpc.zig");
const protocol = @import("protocol.zig");

const Mode = enum { legacy, modern };

pub const Server = struct {
    info: protocol.Implementation,
    tools: []const protocol.Tool,
    max_request_bytes: usize = 1024 * 1024,
    validate_tool_arguments: bool = false,
    max_tool_text_bytes: usize = 1024 * 1024,

    /// Returns allocator-owned JSON response, or null for notifications.
    /// Caller must free the returned bytes. One call handles one message.
    pub fn handle(self: *const Server, allocator: std.mem.Allocator, input: []const u8) !?[]u8 {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        var parsed = rpc.parse(aa, input, self.max_request_bytes) catch |err| {
            if (err == error.OutOfMemory) return err;
            const invalid = err == error.InvalidEnvelope or err == error.MessageTooLarge;
            return try rpc.failure(allocator, .null, if (invalid) protocol.ErrorCode.invalid_request else protocol.ErrorCode.parse_error, if (invalid) "Invalid request" else "Parse error");
        };
        defer parsed.deinit();

        const req = parsed.envelope;
        if (req.kind == .notification) return null;
        if (req.kind != .request) return try rpc.failure(allocator, .null, protocol.ErrorCode.invalid_request, "Expected request");

        const id = req.id.?;
        const method = req.method.?;
        if (std.mem.eql(u8, method, "server/discover")) {
            const discovery_mode = detectMode(req.params) catch |err| {
                return try rpc.failure(allocator, id, if (err == error.UnsupportedProtocolVersion) protocol.ErrorCode.unsupported_protocol_version else protocol.ErrorCode.invalid_params, "Invalid discovery metadata");
            };
            if (discovery_mode == .legacy and req.params != null) {
                return try rpc.failure(allocator, id, protocol.ErrorCode.unsupported_protocol_version, "Unsupported protocol version");
            }
            return try rpc.success(allocator, id, .{
                .resultType = "complete",
                .supportedVersions = [_][]const u8{protocol.modern_version},
                .capabilities = .{ .tools = .{} },
                .ttlMs = @as(u64, 60_000),
                .cacheScope = "public",
                .@"_meta" = self.serverMeta(),
            });
        }
        if (std.mem.eql(u8, method, "initialize")) {
            const init_params = req.params orelse return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Missing initialize params");
            const p = switch (init_params) { .object => |v| v, else => return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Invalid initialize params") };
            const version = p.get("protocolVersion") orelse return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Missing protocolVersion");
            if (version != .string or !std.mem.eql(u8, version.string, protocol.legacy_version))
                return try rpc.failure(allocator, id, protocol.ErrorCode.unsupported_protocol_version, "Unsupported protocol version");
            return try rpc.success(allocator, id, .{
                .protocolVersion = protocol.legacy_version,
                .capabilities = .{ .tools = .{} },
                .serverInfo = self.info,
            });
        }

        const mode = detectMode(req.params) catch |err| {
            return try rpc.failure(allocator, id, if (err == error.UnsupportedProtocolVersion) protocol.ErrorCode.unsupported_protocol_version else protocol.ErrorCode.invalid_params, if (err == error.UnsupportedProtocolVersion) "Unsupported protocol version" else "Invalid MCP request metadata");
        };

        if (std.mem.eql(u8, method, "ping") and mode == .legacy) {
            return try rpc.success(allocator, id, .{});
        }
        if (std.mem.eql(u8, method, "tools/list")) {
            const WireTool = struct {
                name: []const u8,
                description: []const u8,
                inputSchema: std.json.Value,
            };
            const list = try aa.alloc(WireTool, self.tools.len);
            for (self.tools, 0..) |tool, index| {
                list[index] = .{
                    .name = tool.name,
                    .description = tool.description,
                    .inputSchema = tool.input_schema,
                };
            }
            if (mode == .modern) return try rpc.success(allocator, id, .{
                .resultType = "complete",
                .tools = list,
                .ttlMs = @as(u64, 60_000),
                .cacheScope = "public",
                .@"_meta" = self.serverMeta(),
            });
            return try rpc.success(allocator, id, .{ .tools = list });
        }
        if (std.mem.eql(u8, method, "tools/call")) {
            const params = req.params orelse return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Missing params");
            const obj = switch (params) { .object => |v| v, else => return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Invalid params") };
            const name = obj.get("name") orelse return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Missing tool name");
            if (name != .string or name.string.len == 0)
                return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Invalid tool name");
            const arguments: std.json.Value = obj.get("arguments") orelse .null;
            if (arguments != .object and arguments != .null)
                return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Tool arguments must be an object");

            for (self.tools) |tool| {
                if (std.mem.eql(u8, name.string, tool.name)) {
                    if (self.validate_tool_arguments and !@import("schema.zig").validate(tool.input_schema, arguments))
                        return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Tool arguments failed schema validation");
                    const result = tool.call(tool.context, aa, arguments) catch protocol.ToolResult{
                        .content = &[_]protocol.TextContent{.{ .text = "Tool execution failed" }},
                        .isError = true,
                    };
                    var remaining = self.max_tool_text_bytes;
                    for (result.content) |item| {
                        if (item.text.len > remaining)
                            return try rpc.failure(allocator, id, protocol.ErrorCode.internal_error, "Tool output limit exceeded");
                        remaining -= item.text.len;
                    }
                    if (mode == .modern) return try rpc.success(allocator, id, .{
                        .resultType = "complete",
                        .content = result.content,
                        .isError = result.isError,
                        .@"_meta" = self.serverMeta(),
                    });
                    return try rpc.success(allocator, id, result);
                }
            }
            return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Unknown tool");
        }
        return try rpc.failure(allocator, id, protocol.ErrorCode.method_not_found, "Method not found");
    }

    fn serverMeta(self: *const Server) struct {
        @"io.modelcontextprotocol/serverInfo": protocol.Implementation,
    } {
        return .{ .@"io.modelcontextprotocol/serverInfo" = self.info };
    }
};

/// Without modern per-request metadata this small engine assumes the legacy
/// message shape. A legacy STDIO transport must enforce initialize lifecycle.
fn detectMode(params: ?std.json.Value) error{ InvalidMetadata, UnsupportedProtocolVersion }!Mode {
    const value = params orelse return .legacy;
    const obj = switch (value) { .object => |v| v, else => return error.InvalidMetadata };
    const meta_value = obj.get("_meta") orelse return .legacy;
    const meta = switch (meta_value) { .object => |v| v, else => return error.InvalidMetadata };
    const version = meta.get("io.modelcontextprotocol/protocolVersion") orelse return .legacy;
    if (version != .string) return error.InvalidMetadata;
    if (std.mem.eql(u8, version.string, protocol.legacy_version)) return .legacy;
    if (!std.mem.eql(u8, version.string, protocol.modern_version)) return error.UnsupportedProtocolVersion;
    const caps = meta.get("io.modelcontextprotocol/clientCapabilities") orelse return error.InvalidMetadata;
    if (caps != .object) return error.InvalidMetadata;
    return .modern;
}

fn echo(_: ?*anyopaque, allocator: std.mem.Allocator, args: std.json.Value) !protocol.ToolResult {
    if (args != .object) return error.InvalidArguments;
    const text_val = args.object.get("text") orelse return error.InvalidArguments;
    if (text_val != .string) return error.InvalidArguments;
    const content = try allocator.alloc(protocol.TextContent, 1);
    content[0] = .{ .text = text_val.string };
    return .{ .content = content };
}

test "legacy initialize and list/call" {
    const allocator = std.testing.allocator;
    const catalog = [_]protocol.Tool{.{
        .name = "echo",
        .description = "Echo a string",
        .input_schema = .null,
        .call = echo,
    }};
    const server: Server = .{
        .info = .{ .name = "koko-mcp-test", .version = "0.1" },
        .tools = &catalog,
    };
    const initialized = (try server.handle(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\"}}")).?;
    defer allocator.free(initialized);
    try std.testing.expect(std.mem.indexOf(u8, initialized, "2025-11-25") != null);

    const list = (try server.handle(allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    defer allocator.free(list);
    try std.testing.expect(std.mem.indexOf(u8, list, "\"echo\"") != null);

    const called = (try server.handle(allocator, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"hello\"}}}")).?;
    defer allocator.free(called);
    try std.testing.expect(std.mem.indexOf(u8, called, "\"hello\"") != null);
}

test "modern stateless discovery and tools" {
    const allocator = std.testing.allocator;
    const server: Server = .{ .info = .{ .name = "example", .version = "1" }, .tools = &.{} };
    const request = "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"server/discover\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}";
    const result = (try server.handle(allocator, request)).?;
    defer allocator.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "supportedVersions") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "io.modelcontextprotocol/serverInfo") != null);

    const listing = (try server.handle(allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")).?;
    defer allocator.free(listing);
    try std.testing.expect(std.mem.indexOf(u8, listing, "\"resultType\":\"complete\"") != null);
}

test "notifications have no response; wrong protocol is rejected" {
    const allocator = std.testing.allocator;
    const server: Server = .{ .info = .{ .name = "example", .version = "1" }, .tools = &.{} };
    try std.testing.expect((try server.handle(allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")) == null);
    const result = (try server.handle(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2099-01-01\"}}}")).?;
    defer allocator.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "-32022") != null);
}

test "discovery rejects unsupported version and malformed metadata" {
    const allocator = std.testing.allocator;
    const server: Server = .{ .info = .{ .name = "test", .version = "1" }, .tools = &.{} };
    const cases = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"params\":{\"_meta\":false}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2099-01-01\"}}}",
    };
    for (cases) |request| {
        const response = (try server.handle(allocator, request)).?;
        defer allocator.free(response);
        var parsed = try rpc.parse(allocator, response, 4096);
        defer parsed.deinit();
        try std.testing.expectEqual(rpc.Kind.failure, parsed.envelope.kind);
    }
}
test "tool text budget rejects oversized output" {
    const allocator = std.testing.allocator;
    const catalog = [_]protocol.Tool{.{ .name = "echo", .input_schema = .null, .call = echo }};
    const server: Server = .{ .info = .{ .name = "test", .version = "1" }, .tools = &catalog, .max_tool_text_bytes = 2 };
    const response = (try server.handle(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"hello\"}}}")).?;
    defer allocator.free(response);
    var parsed = try rpc.parse(allocator, response, 4096);
    defer parsed.deinit();
    try std.testing.expectEqual(rpc.Kind.failure, parsed.envelope.kind);
}
