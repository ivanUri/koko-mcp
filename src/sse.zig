//! Single-event SSE encoding and bounded decoding for JSON-RPC messages.
const std = @import("std");
pub fn encode(a: std.mem.Allocator, json: []const u8) ![]u8 {
    if (std.mem.indexOfAny(u8, json, "\r\n") != null) return error.MultilineJson;
    return std.fmt.allocPrint(a, "event: message\ndata: {s}\n\n", .{json});
}
/// Extract one complete event; borrowed result. Multiline data is unsupported.
pub fn decode(bytes: []const u8, limit: usize) ![]const u8 {
    if (bytes.len > limit) return error.MessageTooLarge;
    if (!std.mem.endsWith(u8, bytes, "\n\n")) return error.IncompleteEvent;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var data: ?[]const u8 = null;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "data:")) {
            if (data != null) return error.MultipleDataLines;
            const value = line[5..];
            data = if (value.len > 0 and value[0] == ' ') value[1..] else value;
        }
    }
    return data orelse error.MissingData;
}
test "SSE round trip" {
    const a = std.testing.allocator;
    const wire = try encode(a, "{\"id\":1}");
    defer a.free(wire);
    try std.testing.expectEqualStrings("{\"id\":1}", try decode(wire, 1024));
    try std.testing.expectError(error.IncompleteEvent, decode("data: x", 1024));
}
