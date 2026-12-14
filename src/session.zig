//! Explicit legacy connection lifecycle; one instance per connection.
const std = @import("std");
const rpc = @import("rpc.zig");
const Server = @import("server.zig").Server;

pub const Session = struct {
    state: enum { fresh, awaiting_initialized, ready, closed } = .fresh,

    pub fn close(self: *Session) void {
        self.state = .closed;
    }

    pub fn handle(self: *Session, server: *const Server, allocator: std.mem.Allocator, input: []const u8) !?[]u8 {
        if (self.state == .closed) return error.SessionClosed;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const workspace = arena.allocator();
        var parsed = rpc.parse(workspace, input, server.max_request_bytes) catch |err| {
            if (err == error.OutOfMemory) return err;
            return server.handle(allocator, input);
        };
        defer parsed.deinit();
        const req = parsed.envelope;
        const method = req.method orelse return server.handle(allocator, input);
        if (req.kind == .notification) {
            if (self.state == .awaiting_initialized and std.mem.eql(u8, method, "notifications/initialized")) self.state = .ready;
            return null;
        }
        if (req.kind != .request) return server.handle(allocator, input);
        const initialize = std.mem.eql(u8, method, "initialize");
        const ping = std.mem.eql(u8, method, "ping");
        if ((initialize and self.state != .fresh) or (!initialize and !ping and self.state != .ready))
            return try rpc.failure(allocator, req.id.?, -32600, "Invalid session lifecycle");
        // The envelope is already validated and owns its document through the
        // duration of this call; dispatch it directly to avoid a second JSON
        // parse on every STDIO/session request.
        const response = try server.handleParsed(allocator, workspace, req);
        if (initialize) {
            if (response) |bytes| {
                errdefer allocator.free(bytes);
                var result = try rpc.parse(allocator, bytes, bytes.len);
                defer result.deinit();
                if (result.envelope.kind == .success) self.state = .awaiting_initialized;
            }
        }
        return response;
    }
};

test "legacy lifecycle" {
    const a = std.testing.allocator;
    const server: Server = .{ .info = .{ .name = "test", .version = "1" }, .tools = &.{} };
    var session: Session = .{};
    const denied = (try session.handle(&server, a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")).?;
    defer a.free(denied);
    try std.testing.expect(std.mem.indexOf(u8, denied, "-32600") != null);
    const initialized = (try session.handle(&server, a, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\"}}")).?;
    defer a.free(initialized);
    try std.testing.expect(session.state == .awaiting_initialized);
    try std.testing.expect((try session.handle(&server, a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")) == null);
    try std.testing.expect(session.state == .ready);
    session.close();
    try std.testing.expectError(error.SessionClosed, session.handle(&server, a, ""));
}

test "propagates session allocation failure" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const server: Server = .{ .info = .{ .name = "test", .version = "1" }, .tools = &.{} };
    var session: Session = .{};
    try std.testing.expectError(error.OutOfMemory, session.handle(&server, failing.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}"));
}
