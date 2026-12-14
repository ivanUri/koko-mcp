# Using the library

Import `@import("mcp")` from a Zig build that depends on koko-mcp. Register `protocol.Tool` instances using caller-owned catalog memory and callback function pointers; call `Server.handle(allocator, json_request)` for each transport-framed JSON-RPC message. Free every non-null response buffer with the same allocator.

See `src/server.zig` tests for complete self-contained request/response examples. The library deliberately does not read standard input or open TCP sockets: your adapter controls framing, permissions, concurrency and response delivery.
