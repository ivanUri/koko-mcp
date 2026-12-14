//! Strict, allocation-owned JSON-RPC 2.0 single-message envelope.
const std = @import("std");

pub const Kind = enum { request, notification, success, failure };

pub const RpcError = struct {
    code: i64,
    message: []const u8,
    data: ?std.json.Value = null,
};

pub const Envelope = struct {
    kind: Kind,
    id: ?std.json.Value = null,
    method: ?[]const u8 = null,
    params: ?std.json.Value = null,
    result: ?std.json.Value = null,
    fault: ?RpcError = null,
};

pub const Parsed = struct {
    document: std.json.Parsed(std.json.Value),
    envelope: Envelope,

    pub fn deinit(self: *Parsed) void {
        self.document.deinit();
    }
};

fn validId(value: std.json.Value, allow_null: bool) bool {
    return switch (value) {
        .integer, .string => true,
        .null => allow_null,
        else => false,
    };
}

pub fn parse(allocator: std.mem.Allocator, bytes: []const u8, max_bytes: usize) !Parsed {
    if (bytes.len > max_bytes) return error.MessageTooLarge;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidEnvelope;
    if (hasDuplicateTopLevelKey(bytes)) return error.InvalidEnvelope;
    // Bound structural nesting before the allocating parser. Strings are skipped.
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (bytes) |c| {
        if (quoted) {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
                continue;
            }
            if (c == '"') quoted = false;
        } else switch (c) {
            '"' => quoted = true,
            '{', '[' => {
                depth += 1;
                if (depth > 128) return error.MessageTooDeep;
            },
            '}', ']' => {
                if (depth > 0) depth -= 1;
            },
            else => {},
        }
    }
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidEnvelope,
    };
    const version = obj.get("jsonrpc") orelse return error.InvalidEnvelope;
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return error.InvalidEnvelope;

    const method = obj.get("method");
    const id = obj.get("id");
    const result = obj.get("result");
    const fault = obj.get("error");

    var envelope: Envelope = undefined;
    if (method) |m| {
        if (result != null or fault != null) return error.InvalidEnvelope;
        if (m != .string or m.string.len == 0) return error.InvalidEnvelope;
        if (id) |v| {
            if (!validId(v, false)) return error.InvalidEnvelope;
        }
        const params = obj.get("params");
        if (params) |p| {
            if (p != .object and p != .array) return error.InvalidEnvelope;
        }
        envelope = .{
            .kind = if (id == null) .notification else .request,
            .id = id,
            .method = m.string,
            .params = params,
        };
    } else {
        if (id == null or !validId(id.?, true)) return error.InvalidEnvelope;
        if ((result == null) == (fault == null)) return error.InvalidEnvelope;
        if (fault) |err_value| {
            const err_obj = switch (err_value) {
                .object => |object| object,
                else => return error.InvalidEnvelope,
            };
            const code = err_obj.get("code") orelse return error.InvalidEnvelope;
            const message = err_obj.get("message") orelse return error.InvalidEnvelope;
            if (code != .integer or message != .string) return error.InvalidEnvelope;
            envelope = .{
                .kind = .failure,
                .id = id,
                .fault = .{
                    .code = code.integer,
                    .message = message.string,
                    .data = err_obj.get("data"),
                },
            };
        } else {
            envelope = .{ .kind = .success, .id = id, .result = result };
        }
    }
    return .{ .document = parsed, .envelope = envelope };
}

fn hasDuplicateTopLevelKey(bytes: []const u8) bool {
    var i: usize = 0;
    while (i < bytes.len and std.ascii.isWhitespace(bytes[i])) : (i += 1) {}
    if (i == bytes.len or bytes[i] != '{') return false;
    i += 1;
    var depth: usize = 1;
    var expecting_key = true;
    var keys: [64][]const u8 = undefined;
    var key_count: usize = 0;
    while (i < bytes.len and depth != 0) {
        while (i < bytes.len and std.ascii.isWhitespace(bytes[i])) : (i += 1) {}
        if (i >= bytes.len) break;
        if (depth == 1 and expecting_key) {
            if (bytes[i] == '}') break;
            if (bytes[i] != '"') return false;
            const end = stringEnd(bytes, i) orelse return false;
            const key = bytes[i + 1 .. end - 1];
            for (keys[0..key_count]) |previous| if (std.mem.eql(u8, previous, key)) return true;
            if (key_count == keys.len) return true;
            keys[key_count] = key;
            key_count += 1;
            expecting_key = false;
            i = end;
            continue;
        }
        switch (bytes[i]) {
            '"' => i = stringEnd(bytes, i) orelse return false,
            '{', '[' => {
                depth += 1;
                i += 1;
            },
            '}', ']' => {
                depth -= 1;
                i += 1;
            },
            ',' => {
                if (depth == 1) expecting_key = true;
                i += 1;
            },
            else => i += 1,
        }
    }
    return false;
}

fn stringEnd(bytes: []const u8, start: usize) ?usize {
    var i = start + 1;
    var escaped = false;
    while (i < bytes.len) : (i += 1) {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (bytes[i] == '\\') {
            escaped = true;
        } else if (bytes[i] == '"') {
            return i + 1;
        }
    }
    return null;
}

pub fn success(allocator: std.mem.Allocator, id: std.json.Value, result: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .result = result,
    }, .{});
}

pub fn failure(allocator: std.mem.Allocator, id: std.json.Value, code: i64, message: []const u8) ![]u8 {
    return failureWithData(allocator, id, code, message, null);
}

pub fn failureWithData(allocator: std.mem.Allocator, id: std.json.Value, code: i64, message: []const u8, data: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = .{ .code = code, .message = message, .data = data },
    }, .{});
}

test "decode requests, notifications and results" {
    const allocator = std.testing.allocator;
    var req = try parse(allocator, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/list\",\"params\":{}}", 1024);
    defer req.deinit();
    try std.testing.expectEqual(Kind.request, req.envelope.kind);
    try std.testing.expectEqualStrings("tools/list", req.envelope.method.?);
    var notification = try parse(allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", 1024);
    defer notification.deinit();
    try std.testing.expectEqual(Kind.notification, notification.envelope.kind);
    var response = try parse(allocator, "{\"jsonrpc\":\"2.0\",\"id\":\"abc\",\"result\":{}}", 1024);
    defer response.deinit();
    try std.testing.expectEqual(Kind.success, response.envelope.kind);
}

test "reject invalid JSON-RPC envelopes" {
    const allocator = std.testing.allocator;
    const bad = [_][]const u8{
        "[]",
        "{\"jsonrpc\":\"1.0\",\"method\":\"hi\",\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"hi\",\"id\":null}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"hi\",\"id\":1.5}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{},\"error\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"hi\",\"params\":false}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":\"-1\",\"message\":\"x\"}}",
    };
    for (bad) |line| {
        try std.testing.expectError(error.InvalidEnvelope, parse(allocator, line, 1024));
    }
    try std.testing.expectError(error.MessageTooLarge, parse(allocator, "{}", 1));
    try std.testing.expectError(error.InvalidEnvelope, parse(allocator, "{\"jsonrpc\":\"2.0\",\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", 1024));
}

test "roundtrip result and error encoding" {
    const allocator = std.testing.allocator;
    const id: std.json.Value = .{ .integer = 3 };
    const encoded = try success(allocator, id, .{ .ok = true });
    defer allocator.free(encoded);
    var success_msg = try parse(allocator, encoded, 1024);
    defer success_msg.deinit();
    try std.testing.expectEqual(Kind.success, success_msg.envelope.kind);

    const encoded_err = try failure(allocator, id, -32601, "Method not found");
    defer allocator.free(encoded_err);
    var error_msg = try parse(allocator, encoded_err, 1024);
    defer error_msg.deinit();
    try std.testing.expectEqual(Kind.failure, error_msg.envelope.kind);
}

test "reject deep nesting before allocating parser" {
    var bytes: [258]u8 = undefined;
    @memset(bytes[0..129], '[');
    @memset(bytes[129..], ']');
    try std.testing.expectError(error.MessageTooDeep, parse(std.testing.allocator, &bytes, 1024));
}
test "deterministic malformed input corpus" {
    var state: u32 = 12345;
    var buf: [128]u8 = undefined;
    for (0..2048) |i| {
        const len = i % buf.len;
        for (buf[0..len]) |*b| {
            state = state *% 1664525 +% 1013904223;
            b.* = @truncate(state >> 16);
        }
        var parsed = parse(std.testing.allocator, buf[0..len], buf.len) catch continue;
        parsed.deinit();
    }
}
