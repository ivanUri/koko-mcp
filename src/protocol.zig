//! MCP feature types shared by stateless and legacy tool dispatch.
const std = @import("std");

pub const modern_version = "2026-07-28";
pub const legacy_version = "2025-11-25";

pub const Implementation = struct {
    name: []const u8,
    version: []const u8,
};

/// The wire content model used by tools, prompts and resource reads.
/// `data` is base64 for image/audio content, as required by MCP.  Keeping the
/// representation flat makes the common text path compact and lets callers
/// borrow all slices from their request arena.
pub const Content = struct {
    type: []const u8 = "text",
    text: []const u8 = "",
    data: []const u8 = "",
    mimeType: []const u8 = "",
    uri: []const u8 = "",
    resource: ?*const EmbeddedResource = null,

    pub fn jsonStringify(self: Content, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write(self.type);
        if (std.mem.eql(u8, self.type, "text")) {
            try jw.objectField("text");
            try jw.write(self.text);
        } else if (std.mem.eql(u8, self.type, "image") or std.mem.eql(u8, self.type, "audio")) {
            try jw.objectField("data");
            try jw.write(self.data);
            if (self.mimeType.len != 0) {
                try jw.objectField("mimeType");
                try jw.write(self.mimeType);
            }
        } else if (std.mem.eql(u8, self.type, "resource_link")) {
            try jw.objectField("uri");
            try jw.write(self.uri);
            if (self.mimeType.len != 0) {
                try jw.objectField("mimeType");
                try jw.write(self.mimeType);
            }
        } else if (self.resource) |resource| {
            try jw.objectField("resource");
            try jw.write(resource.*);
        }
        try jw.endObject();
    }
};
pub const TextContent = Content;

pub const EmbeddedResource = struct {
    uri: []const u8,
    mimeType: []const u8 = "",
    text: []const u8 = "",
    blob: []const u8 = "",
};

pub const ResourceLink = struct {
    type: []const u8 = "resource_link",
    uri: []const u8,
    name: []const u8 = "",
    description: []const u8 = "",
    mimeType: []const u8 = "",
};

pub const ToolAnnotations = struct {
    title: []const u8 = "",
    readOnlyHint: bool = false,
    destructiveHint: bool = true,
    idempotentHint: bool = false,
    openWorldHint: bool = true,
};

pub const ToolResult = struct {
    content: []const Content,
    isError: bool = false,
    structuredContent: ?std.json.Value = null,
};

/// Tools own their metadata. The catalog must outlive Server.handle calls.
/// Handlers allocate returned contents from the per-request allocator.
pub const Tool = struct {
    name: []const u8,
    description: []const u8 = "",
    input_schema: std.json.Value,
    output_schema: ?std.json.Value = null,
    annotations: ToolAnnotations = .{},
    context: ?*anyopaque = null,
    call: *const fn (?*anyopaque, std.mem.Allocator, std.json.Value) anyerror!ToolResult,
};

pub const ErrorCode = struct {
    pub const parse_error: i64 = -32700;
    pub const invalid_request: i64 = -32600;
    pub const method_not_found: i64 = -32601;
    pub const invalid_params: i64 = -32602;
    pub const internal_error: i64 = -32603;
    pub const unsupported_protocol_version: i64 = -32022;
};

pub const Resource = struct {
    uri: []const u8,
    name: []const u8,
    description: []const u8 = "",
    mimeType: []const u8 = "text/plain",
    context: ?*anyopaque = null,
    read: *const fn (?*anyopaque, std.mem.Allocator) anyerror![]const u8,
};
pub const ResourceTemplate = struct {
    uriTemplate: []const u8,
    name: []const u8,
    description: []const u8 = "",
    mimeType: []const u8 = "text/plain",
    context: ?*anyopaque = null,
    read: *const fn (?*anyopaque, std.mem.Allocator, []const u8) anyerror![]const u8,
};
pub const PromptArgument = struct { name: []const u8, description: []const u8 = "", required: bool = false };
pub const PromptMessage = struct { role: []const u8, content: Content };
pub const Prompt = struct {
    name: []const u8,
    description: []const u8 = "",
    arguments: []const PromptArgument = &.{},
    context: ?*anyopaque = null,
    get: *const fn (?*anyopaque, std.mem.Allocator, std.json.Value) anyerror![]const PromptMessage,
};

/// A small immutable-at-read-time registry.  Registration and removal are
/// explicit mutations; callers can keep the returned snapshot while serving
/// requests and publish a new snapshot after rebuilding it.
pub const Registry = struct {
    pub const Kind = enum { tools, resources, prompts };
    allocator: std.mem.Allocator,
    tools: std.ArrayList(Tool) = .empty,
    resources: std.ArrayList(Resource) = .empty,
    prompts: std.ArrayList(Prompt) = .empty,

    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *Registry) void {
        self.tools.deinit(self.allocator);
        self.resources.deinit(self.allocator);
        self.prompts.deinit(self.allocator);
    }
    pub fn addTool(self: *Registry, tool: Tool) !void {
        for (self.tools.items) |item| if (std.mem.eql(u8, item.name, tool.name)) return error.DuplicateName;
        try self.tools.append(self.allocator, tool);
    }
    pub fn removeTool(self: *Registry, name: []const u8) bool {
        for (self.tools.items, 0..) |item, i| if (std.mem.eql(u8, item.name, name)) {
            _ = self.tools.orderedRemove(i);
            return true;
        };
        return false;
    }
    pub fn addResource(self: *Registry, resource: Resource) !void {
        for (self.resources.items) |item| if (std.mem.eql(u8, item.uri, resource.uri)) return error.DuplicateName;
        try self.resources.append(self.allocator, resource);
    }
    pub fn removeResource(self: *Registry, uri: []const u8) bool {
        for (self.resources.items, 0..) |item, i| if (std.mem.eql(u8, item.uri, uri)) {
            _ = self.resources.orderedRemove(i);
            return true;
        };
        return false;
    }
    pub fn addPrompt(self: *Registry, prompt: Prompt) !void {
        for (self.prompts.items) |item| if (std.mem.eql(u8, item.name, prompt.name)) return error.DuplicateName;
        try self.prompts.append(self.allocator, prompt);
    }
    pub fn removePrompt(self: *Registry, name: []const u8) bool {
        for (self.prompts.items, 0..) |item, i| if (std.mem.eql(u8, item.name, name)) {
            _ = self.prompts.orderedRemove(i);
            return true;
        };
        return false;
    }
};

/// Cursor encoding is deliberately opaque to callers but deterministic and
/// bounded.  A cursor is only meaningful for the catalog and page size that
/// produced it, so callers should reject a cursor that points past the end.
pub fn encodeCursor(allocator: std.mem.Allocator, offset: usize) ![]u8 {
    return std.fmt.allocPrint(allocator, "koko:{d}", .{offset});
}
pub fn decodeCursor(cursor: []const u8) !usize {
    if (!std.mem.startsWith(u8, cursor, "koko:") or cursor.len == 5) return error.InvalidCursor;
    const value = std.fmt.parseUnsigned(usize, cursor[5..], 10) catch return error.InvalidCursor;
    return value;
}

test "registry rejects duplicates and cursor round trips" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    const tool: Tool = .{ .name = "one", .input_schema = .null, .call = undefined };
    try registry.addTool(tool);
    try std.testing.expectError(error.DuplicateName, registry.addTool(tool));
    try std.testing.expect(registry.removeTool("one"));
    const cursor = try encodeCursor(std.testing.allocator, 17);
    defer std.testing.allocator.free(cursor);
    try std.testing.expectEqual(@as(usize, 17), try decodeCursor(cursor));
    try std.testing.expectError(error.InvalidCursor, decodeCursor("bad"));
}
