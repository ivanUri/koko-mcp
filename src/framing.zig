//! Bounded NDJSON framing, independent of OS I/O.
const std = @import("std");
pub const Framer = struct {
    buffer: []u8,
    used: usize = 0,
    discarding: bool = false,

    pub const Event = union(enum) { pending, line: []const u8, oversized };
    /// Returned line borrows buffer until the next push.
    pub fn push(self: *Framer, byte: u8) Event {
        if (byte == '\n') {
            const dropped = self.discarding;
            const n = self.used;
            self.used = 0;
            self.discarding = false;
            if (dropped) return .oversized;
            return .{ .line = self.buffer[0..if (n > 0 and self.buffer[n - 1] == '\r') n - 1 else n] };
        }
        if (self.discarding) return .pending;
        if (self.used == self.buffer.len) {
            self.discarding = true;
            return .pending;
        }
        self.buffer[self.used] = byte;
        self.used += 1;
        return .pending;
    }

    /// Feed a read chunk without requiring transports to perform a byte-sized
    /// read. The callback must consume a line before the next byte is pushed;
    /// line slices remain borrowed from `buffer` until then.
    pub fn pushChunk(self: *Framer, bytes: []const u8, context: ?*anyopaque, callback: *const fn (?*anyopaque, Event) anyerror!void) !void {
        for (bytes) |byte| {
            const event = self.push(byte);
            switch (event) {
                .pending => {},
                else => try callback(context, event),
            }
        }
    }

    pub fn finish(self: *const Framer) !void {
        if (self.used != 0 or self.discarding) return error.TruncatedFrame;
    }
};
test "bounded framing recovers after oversized line" {
    var buf: [2]u8 = undefined;
    var framer: Framer = .{ .buffer = &buf };
    for ("abc") |b| _ = framer.push(b);
    try std.testing.expect(framer.push('\n') == .oversized);
    _ = framer.push('x');
    const event = framer.push('\n');
    try std.testing.expectEqualStrings("x", event.line);
}
