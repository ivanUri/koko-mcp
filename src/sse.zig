//! Single-event SSE encoding and bounded decoding for JSON-RPC messages.
const std = @import("std");
pub fn encode(a: std.mem.Allocator, json: []const u8) ![]u8 {
    if (std.mem.indexOfAny(u8, json, "\r\n") != null) return error.MultilineJson;
    return std.fmt.allocPrint(a, "event: message\ndata: {s}\n\n", .{json});
}
/// Extract one complete event without allocating. This zero-copy helper accepts
/// only one data field; use decodeAlloc when an event contains multiple data
/// fields (the SSE wire format joins them with a newline).
pub fn decode(bytes: []const u8, limit: usize) ![]const u8 {
    if (bytes.len > limit) return error.MessageTooLarge;
    var offset: usize = 0;
    var data: ?[]const u8 = null;
    while (nextLine(bytes, &offset)) |line| {
        if (line.len == 0) return data orelse error.MissingData;
        if (std.mem.startsWith(u8, line, "data:")) {
            if (data != null) return error.MultipleDataLines;
            const value = line[5..];
            data = if (value.len > 0 and value[0] == ' ') value[1..] else value;
        }
    }
    return error.IncompleteEvent;
}

/// Decode one complete SSE event, joining multiple data fields as required by
/// the SSE specification. The returned buffer belongs to the caller.
pub fn decodeAlloc(a: std.mem.Allocator, bytes: []const u8, limit: usize) ![]u8 {
    if (bytes.len > limit) return error.MessageTooLarge;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var offset: usize = 0;
    var saw_data = false;
    while (nextLine(bytes, &offset)) |line| {
        if (line.len == 0) {
            if (!saw_data) return error.MissingData;
            return out.toOwnedSlice(a);
        }
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        if (saw_data) try out.append(a, '\n');
        const value = line[5..];
        const body = if (value.len > 0 and value[0] == ' ') value[1..] else value;
        try out.appendSlice(a, body);
        saw_data = true;
    }
    return error.IncompleteEvent;
}

fn nextLine(bytes: []const u8, offset: *usize) ?[]const u8 {
    if (offset.* >= bytes.len) return null;
    const start = offset.*;
    var i = start;
    while (i < bytes.len and bytes[i] != '\n' and bytes[i] != '\r') : (i += 1) {}
    if (i == bytes.len) return null;
    const line = bytes[start..i];
    if (bytes[i] == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') {
        offset.* = i + 2;
    } else {
        offset.* = i + 1;
    }
    return line;
}
test "SSE round trip" {
    const a = std.testing.allocator;
    const wire = try encode(a, "{\"id\":1}");
    defer a.free(wire);
    try std.testing.expectEqualStrings("{\"id\":1}", try decode(wire, 1024));
    try std.testing.expectError(error.IncompleteEvent, decode("data: x", 1024));
}

test "SSE joins multiline data and accepts CRLF" {
    const a = std.testing.allocator;
    const wire = "comment\r\nevent: message\r\ndata: {\"id\":\r\ndata: 1}\r\n\r\n";
    const decoded = try decodeAlloc(a, wire, 1024);
    defer a.free(decoded);
    try std.testing.expectEqualStrings("{\"id\":\n1}", decoded);
}

test "zero-copy SSE decoder rejects multiple data fields" {
    try std.testing.expectError(error.MultipleDataLines, decode("data: one\ndata: two\n\n", 1024));
    try std.testing.expectError(error.MessageTooLarge, decode("data: x\n\n", 3));
}
