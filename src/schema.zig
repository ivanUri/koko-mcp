//! Bounded JSON Schema 2020-12 validator. Unsupported vocabulary fails closed.
const std = @import("std");
const Value = std.json.Value;

pub const Result = struct { valid: bool, unsupported: bool = false };
const State = struct { unsupported: bool = false };
const max_depth: usize = 96;

pub fn validate(schema: Value, value: Value) bool {
    const result = validateDetailed(schema, value);
    return result.valid and !result.unsupported;
}
pub fn validateDetailed(schema: Value, value: Value) Result {
    var state: State = .{};
    return .{ .valid = check(schema, schema, value, 0, &state), .unsupported = state.unsupported };
}

fn check(root: Value, schema: Value, value: Value, depth: usize, state: *State) bool {
    if (depth >= max_depth) return false;
    if (schema == .bool) return schema.bool;
    if (schema != .object) return false;
    const obj = schema.object;
    if (obj.get("$ref")) |ref| {
        if (ref != .string or !std.mem.startsWith(u8, ref.string, "#/$defs/")) {
            state.unsupported = true;
            return false;
        }
        const defs = root.object.get("$defs") orelse return false;
        if (defs != .object) return false;
        const target = defs.object.get(ref.string[8..]) orelse return false;
        return check(root, target, value, depth + 1, state);
    }
    var keys = obj.iterator();
    while (keys.next()) |entry| if (!supportedKeyword(entry.key_ptr.*)) {
        state.unsupported = true;
        return false;
    };
    if (obj.get("type")) |typ| if (!typeMatches(typ, value)) return false;
    if (obj.get("enum")) |enums| {
        if (enums != .array) return false;
        var found = false;
        for (enums.array.items) |candidate| {
            if (equal(candidate, value)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    if (obj.get("const")) |constant| if (!equal(constant, value)) return false;
    if (obj.get("allOf")) |all| {
        if (all != .array) return false;
        for (all.array.items) |child| {
            if (!check(root, child, value, depth + 1, state)) return false;
        }
    }
    if (obj.get("anyOf")) |any| {
        if (any != .array) return false;
        var ok = false;
        for (any.array.items) |child| {
            if (check(root, child, value, depth + 1, state)) {
                ok = true;
                break;
            }
        }
        if (!ok) return false;
    }
    if (obj.get("oneOf")) |one| {
        if (one != .array) return false;
        var count: usize = 0;
        for (one.array.items) |child| {
            if (check(root, child, value, depth + 1, state)) count += 1;
        }
        if (count != 1) return false;
    }
    if (obj.get("not")) |not_schema| if (check(root, not_schema, value, depth + 1, state)) return false;
    if (obj.get("if")) |if_schema| if (check(root, if_schema, value, depth + 1, state)) {
        if (obj.get("then")) |then_schema| if (!check(root, then_schema, value, depth + 1, state)) return false;
    } else if (obj.get("else")) |else_schema| if (!check(root, else_schema, value, depth + 1, state)) return false;
    if (value == .string) {
        const n = std.unicode.utf8CountCodepoints(value.string) catch return false;
        if (!bound(obj.get("minLength"), n, true) or !bound(obj.get("maxLength"), n, false)) return false;
        if (obj.get("pattern")) |pattern| if (pattern != .string or !safePattern(pattern.string, value.string)) return false;
    }
    if (isNumber(value)) {
        if (!compare(obj.get("minimum"), value, false) or !compare(obj.get("maximum"), value, true)) return false;
        if (!exclusive(obj.get("exclusiveMinimum"), value, false) or !exclusive(obj.get("exclusiveMaximum"), value, true)) return false;
        if (obj.get("multipleOf")) |multiple| if (!multipleOf(value, multiple)) return false;
    }
    if (value == .array) {
        if (!bound(obj.get("minItems"), value.array.items.len, true) or !bound(obj.get("maxItems"), value.array.items.len, false)) return false;
        if (obj.get("uniqueItems")) |unique| {
            if (unique != .bool) return false;
            if (unique.bool and !uniqueValues(value.array.items)) return false;
        }
        const prefix_n = prefixCount(obj.get("prefixItems"));
        if (obj.get("prefixItems")) |prefix| {
            if (prefix != .array or value.array.items.len < prefix.array.items.len) return false;
            for (prefix.array.items, 0..) |child, i| {
                if (!check(root, child, value.array.items[i], depth + 1, state)) return false;
            }
        }
        if (obj.get("items")) |items| {
            if (items == .bool and !items.bool) {
                if (value.array.items.len > prefix_n) return false;
            } else {
                for (value.array.items[prefix_n..]) |item| {
                    if (!check(root, items, item, depth + 1, state)) return false;
                }
            }
        }
        if (obj.get("contains")) |contains| {
            var matches: usize = 0;
            for (value.array.items) |item| {
                if (check(root, contains, item, depth + 1, state)) matches += 1;
            }
            const min = integerOption(obj.get("minContains")) orelse 1;
            const max = integerOption(obj.get("maxContains")) orelse std.math.maxInt(usize);
            if (matches < min or matches > max) return false;
        }
    }
    if (value == .object) {
        if (!bound(obj.get("minProperties"), value.object.count(), true) or !bound(obj.get("maxProperties"), value.object.count(), false)) return false;
        if (obj.get("required")) |required| {
            if (required != .array) return false;
            for (required.array.items) |key| if (key != .string or !value.object.contains(key.string)) return false;
        }
        const properties = obj.get("properties");
        if (properties) |p| if (p != .object) return false;
        const patterns = obj.get("patternProperties");
        if (patterns) |p| if (p != .object) return false;
        var fields = value.object.iterator();
        while (fields.next()) |field| {
            var matched = false;
            if (properties) |p| if (p.object.get(field.key_ptr.*)) |child| {
                matched = true;
                if (!check(root, child, field.value_ptr.*, depth + 1, state)) return false;
            };
            if (patterns) |p| {
                var pit = p.object.iterator();
                while (pit.next()) |pattern| {
                    if (safePattern(pattern.key_ptr.*, field.key_ptr.*)) {
                        matched = true;
                        if (!check(root, pattern.value_ptr.*, field.value_ptr.*, depth + 1, state)) return false;
                    }
                }
            }
            if (!matched) if (obj.get("additionalProperties")) |extra| {
                if (extra == .bool) {
                    if (!extra.bool) return false;
                } else if (!check(root, extra, field.value_ptr.*, depth + 1, state)) return false;
            };
        }
        if (obj.get("dependentRequired")) |dependent| {
            if (dependent != .object) return false;
            var it = dependent.object.iterator();
            while (it.next()) |entry| {
                if (value.object.contains(entry.key_ptr.*)) {
                    if (entry.value_ptr.* != .array) return false;
                    for (entry.value_ptr.*.array.items) |required| {
                        if (required != .string or !value.object.contains(required.string)) return false;
                    }
                }
            }
        }
        if (obj.get("dependentSchemas")) |dependent| {
            if (dependent != .object) return false;
            var it = dependent.object.iterator();
            while (it.next()) |entry| {
                if (value.object.contains(entry.key_ptr.*) and !check(root, entry.value_ptr.*, value, depth + 1, state)) return false;
            }
        }
    }
    return true;
}

fn supportedKeyword(key: []const u8) bool {
    const list = [_][]const u8{ "$ref", "$defs", "type", "properties", "required", "additionalProperties", "patternProperties", "items", "prefixItems", "contains", "minContains", "maxContains", "minItems", "maxItems", "uniqueItems", "minLength", "maxLength", "pattern", "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf", "enum", "const", "allOf", "anyOf", "oneOf", "not", "if", "then", "else", "minProperties", "maxProperties", "dependentRequired", "dependentSchemas", "title", "description", "$comment" };
    for (list) |candidate| if (std.mem.eql(u8, key, candidate)) return true;
    return false;
}
fn typeMatches(schema_type: Value, value: Value) bool {
    if (schema_type == .string) return typeName(schema_type.string, value);
    if (schema_type != .array) return false;
    for (schema_type.array.items) |candidate| if (candidate == .string and typeName(candidate.string, value)) return true;
    return false;
}
fn typeName(name: []const u8, value: Value) bool {
    if (std.mem.eql(u8, name, "number")) return isNumber(value);
    if (std.mem.eql(u8, name, "integer")) return value == .integer;
    return (std.mem.eql(u8, name, "object") and value == .object) or (std.mem.eql(u8, name, "array") and value == .array) or (std.mem.eql(u8, name, "string") and value == .string) or (std.mem.eql(u8, name, "boolean") and value == .bool) or (std.mem.eql(u8, name, "null") and value == .null);
}
fn isNumber(value: Value) bool {
    return value == .integer or value == .float or value == .number_string;
}
fn integerOption(value: ?Value) ?usize {
    if (value) |v| if (v == .integer and v.integer >= 0) return @intCast(v.integer);
    return null;
}
fn bound(v: ?Value, n: usize, is_min: bool) bool {
    if (v == null) return true;
    const x = integerOption(v.?) orelse return false;
    return if (is_min) n >= x else n <= x;
}
fn asFloat(value: Value) ?f64 {
    return switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        .number_string => std.fmt.parseFloat(f64, value.number_string) catch null,
        else => null,
    };
}
fn compare(bound_value: ?Value, value: Value, is_max: bool) bool {
    if (bound_value == null) return true;
    const a = asFloat(bound_value.?) orelse return false;
    const b = asFloat(value) orelse return false;
    return if (is_max) b <= a else b >= a;
}
fn exclusive(bound_value: ?Value, value: Value, is_max: bool) bool {
    if (bound_value == null) return true;
    if (bound_value.? == .bool) return false;
    const a = asFloat(bound_value.?) orelse return false;
    const b = asFloat(value) orelse return false;
    return if (is_max) b < a else b > a;
}
fn multipleOf(value: Value, multiple: Value) bool {
    const a = asFloat(value) orelse return false;
    const b = asFloat(multiple) orelse return false;
    if (b <= 0) return false;
    const q = a / b;
    return @abs(q - @round(q)) <= 1e-9;
}
fn prefixCount(value: ?Value) usize {
    return if (value) |v| if (v == .array) v.array.items.len else 0 else 0;
}
fn equal(a: Value, b: Value) bool {
    if (isNumber(a) and isNumber(b)) return asFloat(a).? == asFloat(b).?;
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .array => |items| blk: {
            if (items.items.len != b.array.items.len) break :blk false;
            for (items.items, 0..) |item, i| if (!equal(item, b.array.items[i])) break :blk false;
            break :blk true;
        },
        .object => |obj| blk: {
            if (obj.count() != b.object.count()) break :blk false;
            var it = obj.iterator();
            while (it.next()) |entry| if (b.object.get(entry.key_ptr.*)) |other| {
                if (!equal(entry.value_ptr.*, other)) break :blk false;
            } else break :blk false;
            break :blk true;
        },
        else => true,
    };
}
fn uniqueValues(items: []const Value) bool {
    for (items, 0..) |item, i| for (items[i + 1 ..]) |other| if (equal(item, other)) return false;
    return true;
}

// Safe regex subset for common schemas. It is linear, bounded, and fails
// closed for alternation/groups or malformed classes.
fn safePattern(pattern: []const u8, text: []const u8) bool {
    if (pattern.len * @max(text.len, 1) > (1 << 20)) return false;
    var p = pattern;
    var anchored_start = false;
    var anchored_end = false;
    if (p.len > 0 and p[0] == '^') {
        anchored_start = true;
        p = p[1..];
    }
    if (p.len > 0 and p[p.len - 1] == '$') {
        anchored_end = true;
        p = p[0 .. p.len - 1];
    }
    if (std.mem.indexOfAny(u8, p, "|()") != null) return false;
    var pos: usize = if (anchored_start) 0 else 0;
    while (true) {
        if (matchPattern(p, text[pos..], anchored_end)) return true;
        if (anchored_start or pos == text.len) break;
        pos += 1;
    }
    return false;
}
fn matchPattern(pattern: []const u8, text: []const u8, anchored_end: bool) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    while (pi < pattern.len) {
        const start = pi;
        if (pattern[pi] == '\\') {
            pi += 2;
        } else if (pattern[pi] == '[') {
            pi += 1;
            while (pi < pattern.len and pattern[pi] != ']') : (pi += 1) {}
            if (pi == pattern.len) return false;
            pi += 1;
        } else pi += 1;
        const atom = pattern[start..pi];
        var quant: u8 = 1;
        if (pi < pattern.len and (pattern[pi] == '*' or pattern[pi] == '+' or pattern[pi] == '?')) {
            quant = pattern[pi];
            pi += 1;
        }
        var n: usize = 0;
        while (ti + n < text.len and atomMatch(atom, text[ti + n])) : (n += 1) {}
        if (quant == '+' and n == 0) return false;
        if (quant == 1) {
            if (n == 0) return false;
            ti += 1;
        } else if (quant == '?') {
            if (n > 0) ti += 1;
        } else ti += n;
    }
    return !anchored_end or ti == text.len;
}
fn atomMatch(atom: []const u8, c: u8) bool {
    if (atom.len == 1 and atom[0] == '.') return true;
    if (atom.len == 2 and atom[0] == '\\') return atom[1] == c;
    if (atom.len >= 2 and atom[0] == '[') {
        var i: usize = 1;
        var negated = false;
        if (atom[i] == '^') {
            negated = true;
            i += 1;
        }
        var found = false;
        while (i + 1 < atom.len) : (i += 1) {
            if (atom[i] == '-' and i > 1 and i + 1 < atom.len - 1) {
                if (c >= atom[i - 1] and c <= atom[i + 1]) found = true;
            } else if (atom[i] == c) found = true;
        }
        return if (negated) !found else found;
    }
    return atom.len == 1 and atom[0] == c;
}

test "schema object, refs and arrays" {
    const a = std.testing.allocator;
    const schema = try std.json.parseFromSlice(Value, a, "{\"$defs\":{\"positive\":{\"type\":\"integer\",\"minimum\":1}},\"type\":\"array\",\"prefixItems\":[{\"const\":\"id\"}],\"items\":{\"$ref\":\"#/$defs/positive\"},\"minItems\":2}", .{});
    defer schema.deinit();
    const good = try std.json.parseFromSlice(Value, a, "[\"id\",2,3]", .{});
    defer good.deinit();
    try std.testing.expect(validate(schema.value, good.value));
    const bad = try std.json.parseFromSlice(Value, a, "[\"id\",0]", .{});
    defer bad.deinit();
    try std.testing.expect(!validate(schema.value, bad.value));
}
