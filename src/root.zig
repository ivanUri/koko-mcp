//! Pure Zig Model Context Protocol primitives.
pub const rpc = @import("rpc.zig");
pub const protocol = @import("protocol.zig");
pub const Server = @import("server.zig").Server;
pub const Session = @import("session.zig").Session;
pub const Framer = @import("framing.zig").Framer;
pub const client = @import("client.zig");
pub const schema = @import("schema.zig");
pub const transport = @import("transport.zig");
pub const http = @import("http.zig");
pub const sse = @import("sse.zig");
test {
    _ = @import("sse.zig");
    _ = @import("http.zig");
    _ = @import("transport.zig");
    _ = @import("schema.zig");
    _ = @import("session.zig");
    _ = @import("framing.zig");
    _ = @import("client.zig");
    _ = @import("rpc.zig");
    _ = @import("server.zig");
}
