//! Synchronous NDJSON stream pump with caller-supplied I/O callbacks.
const std = @import("std");
const Server = @import("server.zig").Server;
const Session = @import("session.zig").Session;
const Framer = @import("framing.zig").Framer;
const rpc = @import("rpc.zig");
pub const Stream = struct {
    context: ?*anyopaque = null,
    read: *const fn (?*anyopaque, []u8) anyerror!usize,
    writeAll: *const fn (?*anyopaque, []const u8) anyerror!void,
};
pub fn serve(server: *const Server, allocator: std.mem.Allocator, stream: Stream, frame_buffer: []u8) !void {
    if (frame_buffer.len == 0 or frame_buffer.len > server.max_request_bytes) return error.InvalidBuffer;
    var session: Session = .{};
    defer session.close();
    var framer: Framer = .{ .buffer = frame_buffer };
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = try stream.read(stream.context, &chunk);
        if (n > chunk.len) return error.InvalidRead;
        if (n == 0) {
            if (framer.used != 0 or framer.discarding) return error.TruncatedFrame;
            return;
        }
        for (chunk[0..n]) |byte| {
            const response = switch (framer.push(byte)) {
                .pending => continue,
                .oversized => try rpc.failure(allocator, .null, -32600, "Frame too large"),
                .line => |line| (try session.handle(server, allocator, line)) orelse continue,
            };
            defer allocator.free(response);
            try stream.writeAll(stream.context, response);
            try stream.writeAll(stream.context, "\n");
        }
    }
}
const TestStream = struct {
    input: []const u8,
    output: [2048]u8 = undefined,
    used: usize = 0,
    fn read(ctx: ?*anyopaque, buf: []u8) !usize {
        const self: *TestStream = @ptrCast(@alignCast(ctx.?));
        const n = @min(buf.len, self.input.len);
        @memcpy(buf[0..n], self.input[0..n]);
        self.input = self.input[n..];
        return n;
    }
    fn write(ctx: ?*anyopaque, bytes: []const u8) !void {
        const self: *TestStream = @ptrCast(@alignCast(ctx.?));
        if (bytes.len > self.output.len - self.used) return error.NoSpace;
        @memcpy(self.output[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
    }
};
test "stream pump handles ping and notification" {
    var io: TestStream = .{ .input = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n{\"jsonrpc\":\"2.0\",\"method\":\"ping\"}\n" };
    var buffer: [256]u8 = undefined;
    const server: Server = .{ .info = .{ .name = "test", .version = "1" }, .tools = &.{} };
    try serve(&server, std.testing.allocator, .{ .context = &io, .read = TestStream.read, .writeAll = TestStream.write }, &buffer);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n", io.output[0..io.used]);
}
