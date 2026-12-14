//! Minimal real STDIO server; stdout is reserved for protocol messages.
const std = @import("std");
const mcp = @import("mcp");
const Context = struct {
    io: std.Io,
    reader: *std.Io.Reader,
    fn read(ctx: ?*anyopaque, buf: []u8) !usize {
        const self: *Context = @ptrCast(@alignCast(ctx.?));
        // One byte is sufficient to make progress without waiting for a full pipe buffer.
        const byte = self.reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return 0,
            else => return err,
        };
        buf[0] = byte;
        return 1;
    }
    fn write(ctx: ?*anyopaque, bytes: []const u8) !void {
        const self: *Context = @ptrCast(@alignCast(ctx.?));
        try std.Io.File.stdout().writeStreamingAll(self.io, bytes);
    }
};
fn echo(_: ?*anyopaque, a: std.mem.Allocator, args: std.json.Value) !mcp.protocol.ToolResult {
    if (args != .object) return error.InvalidArguments;
    const text = args.object.get("text") orelse return error.InvalidArguments;
    if (text != .string) return error.InvalidArguments;
    const content = try a.alloc(mcp.protocol.TextContent, 1);
    content[0] = .{ .text = text.string };
    return .{ .content = content };
}
pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const schema = try std.json.parseFromSlice(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"],\"additionalProperties\":false}", .{});
    defer schema.deinit();
    const tools = [_]mcp.protocol.Tool{.{ .name = "echo", .description = "Echo text", .input_schema = schema.value, .call = echo }};
    const server: mcp.Server = .{ .info = .{ .name = "koko-mcp", .version = "0.1.0-dev" }, .tools = &tools, .validate_tool_arguments = true };
    var read_buffer: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(init.io, &read_buffer);
    var ctx: Context = .{ .io = init.io, .reader = &reader.interface };
    const frame = try a.alloc(u8, server.max_request_bytes);
    defer a.free(frame);
    try mcp.transport.serve(&server, a, .{ .context = &ctx, .read = Context.read, .writeAll = Context.write }, frame);
}
