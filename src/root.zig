//! Pure Zig Model Context Protocol primitives.
pub const rpc = @import("rpc.zig");
pub const protocol = @import("protocol.zig");
pub const Server = @import("server.zig").Server;
test {
    _ = @import("rpc.zig");
    _ = @import("server.zig");
}
