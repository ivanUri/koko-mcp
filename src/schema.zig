//! Small, explicit JSON Schema subset. Unsupported keywords fail closed.
const std = @import("std");
const Value = std.json.Value;
pub fn validate(schema: Value, value: Value) bool {
    return check(schema, value, 0);
}
fn check(schema: Value, value: Value, depth: usize) bool {
    if (depth >= 64) return false;
    if (schema == .bool) return schema.bool;
    if (schema != .object) return false;
    const obj = schema.object;
    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!std.mem.eql(u8, key, "type") and !std.mem.eql(u8, key, "properties") and !std.mem.eql(u8, key, "required") and !std.mem.eql(u8, key, "additionalProperties") and !std.mem.eql(u8, key, "items") and !std.mem.eql(u8, key, "description") and !std.mem.eql(u8, key, "title") and !std.mem.eql(u8, key, "minLength") and !std.mem.eql(u8, key, "maxLength") and !std.mem.eql(u8, key, "minItems") and !std.mem.eql(u8, key, "maxItems") and !std.mem.eql(u8, key, "minProperties") and !std.mem.eql(u8, key, "maxProperties")) return false;
    }
    if (obj.get("type")) |t| {
        if (t != .string) return false;
        const name = t.string;
        const actual: []const u8 = switch (value) {
            .object => "object",
            .array => "array",
            .string => "string",
            .integer => "integer",
            .float, .number_string => "number",
            .bool => "boolean",
            .null => "null",
        };
        if (!std.mem.eql(u8, name, actual) and !(value == .integer and std.mem.eql(u8, name, "number"))) return false;
    }
    if (value == .string) {
        const len = std.unicode.utf8CountCodepoints(value.string) catch return false;
        if (!bounds(obj.get("minLength"), obj.get("maxLength"), len)) return false;
    }
    if (value == .array and !bounds(obj.get("minItems"), obj.get("maxItems"), value.array.items.len)) return false;
    if (value == .object) {
        if (!bounds(obj.get("minProperties"), obj.get("maxProperties"), value.object.count())) return false;
        const properties = obj.get("properties");
        if (properties) |p| if (p != .object) return false;
        if (obj.get("required")) |required| {
            if (required != .array) return false;
            for (required.array.items) |key| {
                if (key != .string or !value.object.contains(key.string)) return false;
            }
        }
        var fields = value.object.iterator();
        while (fields.next()) |field| {
            if (properties) |p| {
                if (p.object.get(field.key_ptr.*)) |child| {
                    if (!check(child, field.value_ptr.*, depth + 1)) return false;
                    continue;
                }
            }
            if (obj.get("additionalProperties")) |extra| {
                if (!check(extra, field.value_ptr.*, depth + 1)) return false;
            }
        }
    }
    if (value == .array) {
        if (obj.get("items")) |items| {
            for (value.array.items) |item| if (!check(items, item, depth + 1)) return false;
        }
    }
    return true;
}
test "object schema required and additional properties" {
    const a = std.testing.allocator;
    const schema = try std.json.parseFromSlice(Value, a, "{\"type\":\"object\",\"required\":[\"x\"],\"properties\":{\"x\":{\"type\":\"integer\"}},\"additionalProperties\":false}", .{});
    defer schema.deinit();
    const good = try std.json.parseFromSlice(Value, a, "{\"x\":1}", .{});
    defer good.deinit();
    try std.testing.expect(validate(schema.value, good.value));
    const bad = try std.json.parseFromSlice(Value, a, "{\"x\":\"1\"}", .{});
    defer bad.deinit();
    try std.testing.expect(!validate(schema.value, bad.value));
}

fn bounds(min: ?Value, max: ?Value, n: usize) bool {
    if (min) |v| {
        if (v != .integer or v.integer < 0 or n < @as(u64, @intCast(v.integer))) return false;
    }
    if (max) |v| {
        if (v != .integer or v.integer < 0 or n > @as(u64, @intCast(v.integer))) return false;
    }
    return true;
}
test "unicode string bounds" {
    const a = std.testing.allocator;
    const s = try std.json.parseFromSlice(Value, a, "{\"type\":\"string\",\"minLength\":1,\"maxLength\":1}", .{});
    defer s.deinit();
    try std.testing.expect(validate(s.value, .{ .string = "é" }));
    try std.testing.expect(!validate(s.value, .{ .string = "ab" }));
}
