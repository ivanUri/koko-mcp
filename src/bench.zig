const std = @import("std");
const mcp = @import("mcp");
pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const server: mcp.Server = .{ .info = .{ .name = "bench", .version = "1" }, .tools = &.{} };
    const input = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}";
    const iterations = 100000;
    for (0..1000) |_| {
        const out = (try server.handle(a, input)).?;
        a.free(out);
    }
    const start = std.Io.Timestamp.now(init.io, .awake);
    var bytes: usize = 0;
    for (0..iterations) |_| {
        const out = (try server.handle(a, input)).?;
        bytes += out.len;
        a.free(out);
    }
    const elapsed = start.untilNow(init.io, .awake).toNanoseconds();
    if (elapsed <= 0) return error.InvalidClock;
    const report = try std.json.Stringify.valueAlloc(a, .{ .iterations = iterations, .elapsed_ns = elapsed, .ns_per_request = @divTrunc(elapsed, iterations), .response_bytes = bytes }, .{});
    defer a.free(report);
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
    try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
}
