//! MCP feature types shared by stateless and legacy tool dispatch.
const std = @import("std");

pub const modern_version = "2026-07-28";
pub const legacy_version = "2025-11-25";

pub const Implementation = struct {
    name: []const u8,
    version: []const u8,
};

pub const TextContent = struct {
    type: []const u8 = "text",
    text: []const u8,
};

pub const ToolResult = struct {
    content: []const TextContent,
    isError: bool = false,
};

/// Tools own their metadata. The catalog must outlive Server.handle calls.
/// Handlers allocate returned contents from the per-request allocator.
pub const Tool = struct {
    name: []const u8,
    description: []const u8 = "",
    input_schema: std.json.Value,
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
pub const PromptArgument = struct { name: []const u8, description: []const u8 = "", required: bool = false };
pub const PromptMessage = struct { role: []const u8, content: TextContent };
pub const Prompt = struct {
    name: []const u8,
    description: []const u8 = "",
    arguments: []const PromptArgument = &.{},
    context: ?*anyopaque = null,
    get: *const fn (?*anyopaque, std.mem.Allocator, std.json.Value) anyerror![]const PromptMessage,
};
