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

pub const DecodedEvent = struct {
    data: []u8,
    id: ?[]u8 = null,
    event: ?[]u8 = null,

    pub fn deinit(self: *DecodedEvent, a: std.mem.Allocator) void {
        a.free(self.data);
        if (self.id) |id| a.free(id);
        if (self.event) |event| a.free(event);
    }
};

/// Decode one complete event while retaining the standard SSE event and id
/// fields. Unknown fields and comments are ignored as required by SSE.
pub fn decodeEventAlloc(a: std.mem.Allocator, bytes: []const u8, limit: usize) !DecodedEvent {
    if (bytes.len > limit) return error.MessageTooLarge;
    var offset: usize = 0;
    var data = std.ArrayList(u8).empty;
    errdefer data.deinit(a);
    var id: ?[]u8 = null;
    var event: ?[]u8 = null;
    errdefer if (id) |value| a.free(value);
    errdefer if (event) |value| a.free(value);
    var saw_data = false;
    while (nextLine(bytes, &offset)) |line| {
        if (line.len == 0) {
            if (!saw_data) return error.MissingData;
            return .{ .data = try data.toOwnedSlice(a), .id = id, .event = event };
        }
        const field_end = std.mem.indexOfScalar(u8, line, ':') orelse line.len;
        const name = line[0..field_end];
        var value = if (field_end == line.len) line[field_end..] else line[field_end + 1 ..];
        if (value.len > 0 and value[0] == ' ') value = value[1..];
        if (std.mem.eql(u8, name, "data")) {
            if (saw_data) try data.append(a, '\n');
            try data.appendSlice(a, value);
            saw_data = true;
        } else if (std.mem.eql(u8, name, "id")) {
            if (std.mem.indexOfScalar(u8, value, 0) != null) continue;
            const replacement = try a.dupe(u8, value);
            if (id) |old| a.free(old);
            id = replacement;
        } else if (std.mem.eql(u8, name, "event")) {
            const replacement = try a.dupe(u8, value);
            if (event) |old| a.free(old);
            event = replacement;
        }
    }
    return error.IncompleteEvent;
}

pub const Decoder = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8) = .empty,
    limit: usize,
    skip_lf: bool = false,

    pub fn init(allocator: std.mem.Allocator, limit: usize) Decoder {
        return .{ .allocator = allocator, .limit = limit };
    }
    pub fn deinit(self: *Decoder) void {
        self.buffer.deinit(self.allocator);
    }

    pub fn feed(self: *Decoder, bytes: []const u8, context: ?*anyopaque, callback: *const fn (?*anyopaque, DecodedEvent) anyerror!void) !void {
        // Limit each event, not the total size of a transport read.
        for (bytes) |byte| {
            if (self.skip_lf) {
                self.skip_lf = false;
                if (byte == '\n') continue;
            }
            if (self.buffer.items.len >= self.limit) return error.MessageTooLarge;
            try self.buffer.append(self.allocator, byte);
            if (byte != '\n' and byte != '\r') continue;
            if (!completeEvent(self.buffer.items)) continue;
            self.skip_lf = byte == '\r';
            const event = decodeEventAlloc(self.allocator, self.buffer.items, self.limit) catch |err| {
                if (err != error.MissingData) return err;
                self.buffer.clearRetainingCapacity();
                continue;
            };
            self.buffer.clearRetainingCapacity();
            // The callback owns the event, including on callback failure.
            try callback(context, event);
        }
    }
};

fn completeEvent(bytes: []const u8) bool {
    var offset: usize = 0;
    while (nextLine(bytes, &offset)) |line| {
        if (line.len == 0) return true;
    }
    return false;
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

test "incremental SSE dispatches complete events and skips heartbeat comments" {
    const Harness = struct {
        fn receive(context: ?*anyopaque, incoming: DecodedEvent) !void {
            var event = incoming;
            defer event.deinit(std.testing.allocator);
            const count: *usize = @ptrCast(@alignCast(context.?));
            try std.testing.expectEqualStrings("x", event.data);
            count.* += 1;
        }
    };
    var count: usize = 0;
    var decoder = Decoder.init(std.testing.allocator, 32);
    defer decoder.deinit();
    const wire = ": heartbeat\r\n\r\ndata: x\r\n\r\ndata: x\n\n";
    for (wire) |byte| try decoder.feed(&.{byte}, &count, Harness.receive);
    try std.testing.expectEqual(@as(usize, 2), count);
}
