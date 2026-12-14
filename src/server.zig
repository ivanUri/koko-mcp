//! Transport-neutral, single-request MCP tool dispatch engine.
//! No sockets, globals, thread creation, browser runtime or hidden I/O.
const std = @import("std");
const rpc = @import("rpc.zig");
const protocol = @import("protocol.zig");

const Mode = enum { legacy, modern };

fn supportedVersionError(allocator: std.mem.Allocator, id: std.json.Value, requested: []const u8) ![]u8 {
    return rpc.failureWithData(allocator, id, protocol.ErrorCode.unsupported_protocol_version, "Unsupported protocol version", .{
        .supported = [_][]const u8{ protocol.modern_version, protocol.legacy_version },
        .requested = requested,
    });
}

fn requestedVersion(params: ?std.json.Value) []const u8 {
    const value = params orelse return "";
    const object = switch (value) {
        .object => |v| v,
        else => return "",
    };
    const metadata = object.get("_meta") orelse return "";
    const metadata_object = switch (metadata) {
        .object => |v| v,
        else => return "",
    };
    const version = metadata_object.get("io.modelcontextprotocol/protocolVersion") orelse return "";
    return if (version == .string) version.string else "";
}

pub const Server = struct {
    info: protocol.Implementation,
    tools: []const protocol.Tool,
    resources: []const protocol.Resource = &.{},
    resource_templates: []const protocol.ResourceTemplate = &.{},
    prompts: []const protocol.Prompt = &.{},
    /// Host-controlled cooperative cancellation check; callbacks may poll the same token.
    cancel_context: ?*anyopaque = null,
    is_cancelled: ?*const fn (?*anyopaque, std.json.Value) bool = null,
    authorization_context: ?*anyopaque = null,
    authorize_tool: ?*const fn (?*anyopaque, []const u8, std.json.Value) bool = null,
    authorize_resource: ?*const fn (?*anyopaque, []const u8) bool = null,
    max_catalog_items: usize = 4096,
    /// Zero means return the complete catalog when it fits max_catalog_items.
    /// Larger catalogs are always paginated with an opaque cursor.
    catalog_page_size: usize = 0,
    max_content_items: usize = 4096,
    max_request_bytes: usize = 1024 * 1024,
    validate_tool_arguments: bool = false,
    max_tool_text_bytes: usize = 1024 * 1024,

    /// Validate caller-owned catalog metadata before publishing a server. The
    /// hot dispatch path remains a simple linear scan for small immutable
    /// catalogs; large applications can use protocol.Registry and publish its
    /// slices after this check.
    pub fn validateCatalog(self: *const Server) !void {
        for (self.tools, 0..) |tool, i| {
            if (tool.name.len == 0) return error.InvalidName;
            for (self.tools[i + 1 ..]) |other| if (std.mem.eql(u8, tool.name, other.name)) return error.DuplicateName;
        }
        for (self.resources, 0..) |resource, i| {
            if (resource.uri.len == 0) return error.InvalidUri;
            for (self.resources[i + 1 ..]) |other| if (std.mem.eql(u8, resource.uri, other.uri)) return error.DuplicateName;
        }
        for (self.prompts, 0..) |prompt, i| {
            if (prompt.name.len == 0) return error.InvalidName;
            for (self.prompts[i + 1 ..]) |other| if (std.mem.eql(u8, prompt.name, other.name)) return error.DuplicateName;
        }
    }

    /// Returns allocator-owned JSON response, or null for notifications.
    /// Caller must free the returned bytes. One call handles one message.
    pub fn handle(self: *const Server, allocator: std.mem.Allocator, input: []const u8) !?[]u8 {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const aa = arena.allocator();
        var parsed = rpc.parse(aa, input, self.max_request_bytes) catch |err| {
            if (err == error.OutOfMemory) return err;
            const invalid = err == error.InvalidEnvelope or err == error.MessageTooLarge or err == error.MessageTooDeep;
            return try rpc.failure(allocator, .null, if (invalid) protocol.ErrorCode.invalid_request else protocol.ErrorCode.parse_error, if (invalid) "Invalid request" else "Parse error");
        };
        defer parsed.deinit();
        return self.handleParsed(allocator, aa, parsed.envelope);
    }

    /// Dispatches an already parsed envelope. The workspace allocator is used
    /// for callback/catalog temporaries and may be an arena; response bytes are
    /// always allocated from allocator. HTTP adapters can therefore validate
    /// the envelope once and dispatch it without reparsing the request body.
    pub fn handleParsed(self: *const Server, allocator: std.mem.Allocator, workspace: std.mem.Allocator, req: rpc.Envelope) !?[]u8 {
        if (req.kind == .notification) return null;
        if (req.kind != .request) return try rpc.failure(allocator, .null, protocol.ErrorCode.invalid_request, "Expected request");

        const id = req.id.?;
        const method = req.method.?;
        if (self.is_cancelled) |check| {
            if (check(self.cancel_context, id)) return try rpc.failure(allocator, id, -32800, "Request cancelled");
        }
        if (std.mem.eql(u8, method, "server/discover")) {
            const discovery_mode = detectMode(req.params) catch |err| {
                if (err == error.UnsupportedProtocolVersion) return try supportedVersionError(allocator, id, requestedVersion(req.params));
                return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Invalid discovery metadata");
            };
            if (discovery_mode == .legacy and req.params != null) {
                return try supportedVersionError(allocator, id, requestedVersion(req.params));
            }
            return try rpc.success(allocator, id, .{
                .resultType = "complete",
                .supportedVersions = [_][]const u8{protocol.modern_version},
                .capabilities = .{ .tools = .{}, .resources = .{}, .prompts = .{} },
                .ttlMs = @as(u64, 60_000),
                .cacheScope = "public",
                ._meta = self.serverMeta(),
            });
        }
        if (std.mem.eql(u8, method, "initialize")) {
            const init_params = req.params orelse return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Missing initialize params");
            const p = switch (init_params) {
                .object => |v| v,
                else => return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Invalid initialize params"),
            };
            const version = p.get("protocolVersion") orelse return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Missing protocolVersion");
            if (version != .string or !std.mem.eql(u8, version.string, protocol.legacy_version))
                return try supportedVersionError(allocator, id, if (version == .string) version.string else "");
            return try rpc.success(allocator, id, .{
                .protocolVersion = protocol.legacy_version,
                .capabilities = .{ .tools = .{}, .resources = .{}, .prompts = .{} },
                .serverInfo = self.info,
            });
        }

        const mode = detectMode(req.params) catch |err| {
            if (err == error.UnsupportedProtocolVersion) return try supportedVersionError(allocator, id, requestedVersion(req.params));
            return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Invalid MCP request metadata");
        };

        if (std.mem.eql(u8, method, "ping") and mode == .legacy) {
            const EmptyResult = struct {};
            return try rpc.success(allocator, id, EmptyResult{});
        }
        if (std.mem.eql(u8, method, "resources/list")) {
            const Wire = struct { uri: []const u8, name: []const u8, description: []const u8, mimeType: []const u8 };
            const start = catalogStart(req.params, self.resources.len) catch return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Invalid cursor");
            const page = pageLength(self.resources.len - start, self.max_catalog_items, self.catalog_page_size);
            const list = try workspace.alloc(Wire, page);
            for (self.resources[start .. start + page], 0..) |r, i| list[i] = .{ .uri = r.uri, .name = r.name, .description = r.description, .mimeType = r.mimeType };
            if (start + page < self.resources.len) {
                const next = try protocol.encodeCursor(workspace, start + page);
                if (mode == .modern) return try rpc.success(allocator, id, .{ .resultType = "complete", .resources = list, .nextCursor = next, .ttlMs = @as(u64, 60_000), .cacheScope = "public", ._meta = self.serverMeta() });
                return try rpc.success(allocator, id, .{ .resources = list, .nextCursor = next });
            }
            if (mode == .modern) return try rpc.success(allocator, id, .{ .resultType = "complete", .resources = list, .ttlMs = @as(u64, 60_000), .cacheScope = "public", ._meta = self.serverMeta() });
            return try rpc.success(allocator, id, .{ .resources = list });
        }
        if (std.mem.eql(u8, method, "resources/templates/list")) {
            const Wire = struct { uriTemplate: []const u8, name: []const u8, description: []const u8, mimeType: []const u8 };
            const start = catalogStart(req.params, self.resource_templates.len) catch return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Invalid cursor");
            const page = pageLength(self.resource_templates.len - start, self.max_catalog_items, self.catalog_page_size);
            const list = try workspace.alloc(Wire, page);
            for (self.resource_templates[start .. start + page], 0..) |r, i| list[i] = .{ .uriTemplate = r.uriTemplate, .name = r.name, .description = r.description, .mimeType = r.mimeType };
            if (start + page < self.resource_templates.len) {
                const next = try protocol.encodeCursor(workspace, start + page);
                if (mode == .modern) return try rpc.success(allocator, id, .{ .resultType = "complete", .resourceTemplates = list, .nextCursor = next, .ttlMs = @as(u64, 60_000), .cacheScope = "public", ._meta = self.serverMeta() });
                return try rpc.success(allocator, id, .{ .resourceTemplates = list, .nextCursor = next });
            }
            if (mode == .modern) return try rpc.success(allocator, id, .{ .resultType = "complete", .resourceTemplates = list, .ttlMs = @as(u64, 60_000), .cacheScope = "public", ._meta = self.serverMeta() });
            return try rpc.success(allocator, id, .{ .resourceTemplates = list });
        }
        if (std.mem.eql(u8, method, "resources/read")) {
            const uri = stringParam(req.params, "uri") orelse return try rpc.failure(allocator, id, -32602, "Missing resource URI");
            if (self.authorize_resource) |authorize| if (!authorize(self.authorization_context, uri)) return try rpc.failure(allocator, id, -32003, "Resource access denied");
            for (self.resources) |r| {
                if (!std.mem.eql(u8, r.uri, uri)) continue;
                const body = r.read(r.context, workspace) catch return try rpc.failure(allocator, id, -32603, "Resource read failed");
                if (body.len > self.max_tool_text_bytes) return try rpc.failure(allocator, id, -32603, "Resource output limit exceeded");
                if (mode == .modern) return try rpc.success(allocator, id, .{ .resultType = "complete", .contents = .{try resourceContent(workspace, r.uri, r.mimeType, body)}, .ttlMs = @as(u64, 60_000), .cacheScope = "public", ._meta = self.serverMeta() });
                return try rpc.success(allocator, id, .{ .contents = .{try resourceContent(workspace, r.uri, r.mimeType, body)} });
            }
            for (self.resource_templates) |r| {
                if (!uriMatchesTemplate(r.uriTemplate, uri)) continue;
                const body = r.read(r.context, workspace, uri) catch return try rpc.failure(allocator, id, -32603, "Resource read failed");
                if (body.len > self.max_tool_text_bytes) return try rpc.failure(allocator, id, -32603, "Resource output limit exceeded");
                if (mode == .modern) return try rpc.success(allocator, id, .{ .resultType = "complete", .contents = .{try resourceContent(workspace, uri, r.mimeType, body)}, .ttlMs = @as(u64, 60_000), .cacheScope = "public", ._meta = self.serverMeta() });
                return try rpc.success(allocator, id, .{ .contents = .{try resourceContent(workspace, uri, r.mimeType, body)} });
            }
            return try rpc.failure(allocator, id, -32002, "Resource not found");
        }
        if (std.mem.eql(u8, method, "prompts/list")) {
            const Wire = struct { name: []const u8, description: []const u8, arguments: []const protocol.PromptArgument };
            const start = catalogStart(req.params, self.prompts.len) catch return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Invalid cursor");
            const page = pageLength(self.prompts.len - start, self.max_catalog_items, self.catalog_page_size);
            const list = try workspace.alloc(Wire, page);
            for (self.prompts[start .. start + page], 0..) |p, i| list[i] = .{ .name = p.name, .description = p.description, .arguments = p.arguments };
            if (start + page < self.prompts.len) {
                const next = try protocol.encodeCursor(workspace, start + page);
                if (mode == .modern) return try rpc.success(allocator, id, .{ .resultType = "complete", .prompts = list, .nextCursor = next, .ttlMs = @as(u64, 60_000), .cacheScope = "public", ._meta = self.serverMeta() });
                return try rpc.success(allocator, id, .{ .prompts = list, .nextCursor = next });
            }
            if (mode == .modern) return try rpc.success(allocator, id, .{ .resultType = "complete", .prompts = list, .ttlMs = @as(u64, 60_000), .cacheScope = "public", ._meta = self.serverMeta() });
            return try rpc.success(allocator, id, .{ .prompts = list });
        }
        if (std.mem.eql(u8, method, "prompts/get")) {
            const name = stringParam(req.params, "name") orelse return try rpc.failure(allocator, id, -32602, "Missing prompt name");
            const args = req.params.?.object.get("arguments") orelse std.json.Value{ .object = .{} };
            if (args != .object) return try rpc.failure(allocator, id, -32602, "Invalid prompt arguments");
            var iter = args.object.iterator();
            while (iter.next()) |entry| if (entry.value_ptr.* != .string) return try rpc.failure(allocator, id, -32602, "Prompt arguments must be strings");
            for (self.prompts) |p| {
                if (!std.mem.eql(u8, p.name, name)) continue;
                for (p.arguments) |arg| if (arg.required and !args.object.contains(arg.name)) return try rpc.failure(allocator, id, -32602, "Missing required prompt argument");
                const messages = p.get(p.context, workspace, args) catch return try rpc.failure(allocator, id, -32603, "Prompt failed");
                if (messages.len > self.max_content_items) return try rpc.failure(allocator, id, -32603, "Too many messages");
                var remaining = self.max_tool_text_bytes;
                for (messages) |msg| {
                    if (msg.content.text.len > remaining) return try rpc.failure(allocator, id, -32603, "Prompt output limit exceeded");
                    remaining -= msg.content.text.len;
                }
                if (mode == .modern) return try rpc.success(allocator, id, .{ .resultType = "complete", .description = p.description, .messages = messages, ._meta = self.serverMeta() });
                return try rpc.success(allocator, id, .{ .description = p.description, .messages = messages });
            }
            return try rpc.failure(allocator, id, -32602, "Unknown prompt");
        }
        if (std.mem.eql(u8, method, "tools/list")) {
            const WireTool = struct {
                name: []const u8,
                description: []const u8,
                inputSchema: std.json.Value,
                annotations: protocol.ToolAnnotations,
                outputSchema: ?std.json.Value,
            };
            const start = catalogStart(req.params, self.tools.len) catch return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Invalid cursor");
            const page = pageLength(self.tools.len - start, self.max_catalog_items, self.catalog_page_size);
            const list = try workspace.alloc(WireTool, page);
            for (self.tools[start .. start + page], 0..) |tool, index| {
                list[index] = .{
                    .name = tool.name,
                    .description = tool.description,
                    .inputSchema = tool.input_schema,
                    .annotations = tool.annotations,
                    .outputSchema = tool.output_schema,
                };
            }
            if (mode == .modern and start + page < self.tools.len) return try rpc.success(allocator, id, .{
                .resultType = "complete",
                .tools = list,
                .nextCursor = try protocol.encodeCursor(workspace, start + page),
                .ttlMs = @as(u64, 60_000),
                .cacheScope = "public",
                ._meta = self.serverMeta(),
            });
            if (mode == .modern) return try rpc.success(allocator, id, .{
                .resultType = "complete",
                .tools = list,
                .ttlMs = @as(u64, 60_000),
                .cacheScope = "public",
                ._meta = self.serverMeta(),
            });
            if (start + page < self.tools.len) return try rpc.success(allocator, id, .{ .tools = list, .nextCursor = try protocol.encodeCursor(workspace, start + page) });
            return try rpc.success(allocator, id, .{ .tools = list });
        }
        if (std.mem.eql(u8, method, "tools/call")) {
            const params = req.params orelse return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Missing params");
            const obj = switch (params) {
                .object => |v| v,
                else => return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Invalid params"),
            };
            const name = obj.get("name") orelse return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Missing tool name");
            if (name != .string or name.string.len == 0)
                return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Invalid tool name");
            const arguments: std.json.Value = obj.get("arguments") orelse .null;
            if (arguments != .object and arguments != .null)
                return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Tool arguments must be an object");

            for (self.tools) |tool| {
                if (std.mem.eql(u8, name.string, tool.name)) {
                    if (self.authorize_tool) |authorize| if (!authorize(self.authorization_context, tool.name, arguments)) return try rpc.failure(allocator, id, -32003, "Tool access denied");
                    if (self.validate_tool_arguments and tool.input_schema != .null and !@import("schema.zig").validate(tool.input_schema, arguments))
                        return try rpc.failure(allocator, id, protocol.ErrorCode.invalid_params, "Tool arguments failed schema validation");
                    const result = tool.call(tool.context, workspace, arguments) catch protocol.ToolResult{
                        .content = &[_]protocol.TextContent{.{ .text = "Tool execution failed" }},
                        .isError = true,
                    };
                    if (result.content.len > self.max_content_items) return try rpc.failure(allocator, id, -32603, "Too many content items");
                    if (self.is_cancelled) |check| {
                        if (check(self.cancel_context, id)) return try rpc.failure(allocator, id, -32800, "Request cancelled");
                    }
                    var remaining = self.max_tool_text_bytes;
                    for (result.content) |item| {
                        if (item.text.len > remaining)
                            return try rpc.failure(allocator, id, protocol.ErrorCode.internal_error, "Tool output limit exceeded");
                        remaining -= item.text.len;
                    }
                    if (mode == .modern) {
                        if (result.structuredContent) |structured| return try rpc.success(allocator, id, .{
                            .resultType = "complete",
                            .content = result.content,
                            .isError = result.isError,
                            .structuredContent = structured,
                            ._meta = self.serverMeta(),
                        });
                        return try rpc.success(allocator, id, .{
                            .resultType = "complete",
                            .content = result.content,
                            .isError = result.isError,
                            ._meta = self.serverMeta(),
                        });
                    }
                    if (result.structuredContent) |structured| return try rpc.success(allocator, id, .{ .content = result.content, .isError = result.isError, .structuredContent = structured });
                    return try rpc.success(allocator, id, .{ .content = result.content, .isError = result.isError });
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
    const obj = switch (value) {
        .object => |v| v,
        else => return error.InvalidMetadata,
    };
    const meta_value = obj.get("_meta") orelse return .legacy;
    const meta = switch (meta_value) {
        .object => |v| v,
        else => return error.InvalidMetadata,
    };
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
    var parsed = try rpc.parse(allocator, result, 4096);
    defer parsed.deinit();
    const data = parsed.envelope.fault.?.data.?;
    try std.testing.expect(data == .object);
    try std.testing.expect(data.object.get("supported") != null);
    try std.testing.expectEqualStrings("2099-01-01", data.object.get("requested").?.string);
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

fn stringParam(params: ?std.json.Value, key: []const u8) ?[]const u8 {
    const p = params orelse return null;
    if (p != .object) return null;
    const v = p.object.get(key) orelse return null;
    return if (v == .string and v.string.len != 0) v.string else null;
}

fn catalogStart(params: ?std.json.Value, len: usize) !usize {
    const p = params orelse return 0;
    if (p != .object) return error.InvalidCursor;
    const cursor = p.object.get("cursor") orelse return 0;
    if (cursor != .string) return error.InvalidCursor;
    const start = try protocol.decodeCursor(cursor.string);
    if (start > len) return error.InvalidCursor;
    return start;
}

fn pageLength(remaining: usize, max_items: usize, configured: usize) usize {
    const safe_max = if (max_items == 0) remaining else max_items;
    const limit = if (configured == 0) safe_max else @min(configured, safe_max);
    return @min(remaining, limit);
}

/// A deliberately conservative URI-template matcher.  It supports the common
/// `{name}` single-variable form and treats every other template literally;
/// no filesystem path is ever opened by this matcher.
fn uriMatchesTemplate(template: []const u8, uri: []const u8) bool {
    const open = std.mem.indexOfScalar(u8, template, '{') orelse return std.mem.eql(u8, template, uri);
    const close = std.mem.indexOfScalarPos(u8, template, open + 1, '}') orelse return false;
    if (close == open + 1) return false;
    const prefix = template[0..open];
    const suffix = template[close + 1 ..];
    if (!std.mem.startsWith(u8, uri, prefix) or !std.mem.endsWith(u8, uri, suffix)) return false;
    const middle_start = prefix.len;
    const middle_end = uri.len - suffix.len;
    if (middle_end < middle_start) return false;
    const variable = uri[middle_start..middle_end];
    return variable.len != 0 and std.mem.indexOfAny(u8, variable, "\r\n") == null;
}

fn resourceContent(a: std.mem.Allocator, uri: []const u8, mime: []const u8, body: []const u8) !protocol.Content {
    if (std.mem.startsWith(u8, mime, "text/") or mime.len == 0 or std.mem.eql(u8, mime, "application/json"))
        return .{ .type = "resource", .uri = uri, .mimeType = mime, .resource = blk: {
            const nested = try a.create(protocol.EmbeddedResource);
            nested.* = .{ .uri = uri, .mimeType = mime, .text = body };
            break :blk nested;
        } };
    const encoded = try a.alloc(u8, std.base64.standard.Encoder.calcSize(body.len));
    _ = std.base64.standard.Encoder.encode(encoded, body);
    const nested = try a.create(protocol.EmbeddedResource);
    nested.* = .{ .uri = uri, .mimeType = mime, .blob = encoded };
    return .{ .type = "resource", .uri = uri, .mimeType = mime, .resource = nested };
}
fn readExample(_: ?*anyopaque, _: std.mem.Allocator) ![]const u8 {
    return "resource body";
}
fn promptExample(_: ?*anyopaque, _: std.mem.Allocator, _: std.json.Value) ![]const protocol.PromptMessage {
    return &.{.{ .role = "user", .content = .{ .text = "prompt body" } }};
}
test "legacy resources and prompts dispatch" {
    const a = std.testing.allocator;
    const server: Server = .{ .info = .{ .name = "test", .version = "1" }, .tools = &.{}, .resources = &.{.{ .uri = "test://one", .name = "one", .read = readExample }}, .prompts = &.{.{ .name = "hello", .get = promptExample }} };
    const cases = [_]struct { request: []const u8, expected: []const u8 }{
        .{ .request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"resources/list\"}", .expected = "test://one" },
        .{ .request = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"resources/read\",\"params\":{\"uri\":\"test://one\"}}", .expected = "resource body" },
        .{ .request = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"prompts/list\"}", .expected = "hello" },
        .{ .request = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"prompts/get\",\"params\":{\"name\":\"hello\"}}", .expected = "prompt body" },
    };
    for (cases) |c| {
        const response = (try server.handle(a, c.request)).?;
        defer a.free(response);
        try std.testing.expect(std.mem.indexOf(u8, response, c.expected) != null);
    }
}
