//! Request encoding and response correlation; caller owns transport and IDs.
const std = @import("std");
const rpc = @import("rpc.zig");
pub fn request(allocator: std.mem.Allocator, id: i64, method: []const u8, params: std.json.Value) ![]u8 {
    if (method.len == 0) return error.InvalidMethod;
    if (params == .null) return std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .method = method }, .{});
    if (params != .object and params != .array) return error.InvalidParams;
    return std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params }, .{});
}
pub fn response(allocator: std.mem.Allocator, bytes: []const u8, max_bytes: usize, id: i64) !rpc.Parsed {
    var parsed = try rpc.parse(allocator, bytes, max_bytes);
    errdefer parsed.deinit();
    const envelope = parsed.envelope;
    if (envelope.kind != .success and envelope.kind != .failure) return error.ExpectedResponse;
    const actual = envelope.id orelse return error.MismatchedId;
    if (actual != .integer or actual.integer != id) return error.MismatchedId;
    return parsed;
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
