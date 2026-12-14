# koko-mcp

Experimental, dependency-free (outside Zig std) **Model Context Protocol**
library for Zig 0.17.1, with bounded JSON-RPC parsing, legacy/modern dispatch,
STDIO, host-owned HTTP policy and synchronous client adapters.

This is a new, independently written Zig implementation. It is **not** a copy of `koko-core/src/protocols/mcp`; browser operations, V8, HTTP transports, networking, and Koko-specific tools remain in Koko Core.

## Protocol compatibility

- JSON-RPC 2.0 single-message parsing, validation, serialization, and errors.
- MCP `2025-11-25` lifecycle: initialization, tools, resources, resource templates, prompts and pagination.
- MCP `2026-07-28` stateless dispatch: discovery, tools, resources, prompts, pagination, cache hints and server identity.
- Rich text/image/audio/resource content, tool annotations, structured output metadata, bounded schemas and caller-owned registries.

**Not a full MCP implementation.** The library includes bounded STDIO NDJSON,
legacy sessions, stateless HTTP policy, one-shot JSON/SSE responses, incremental
SSE decoding, cooperative cancellation hooks and optional authorization
callbacks. Full network listeners, TLS, OAuth, resumable event retention,
subscriptions, asynchronous execution and complete SDK conformance remain
outside the current scope.

## Build

Target **Zig 0.17.1**.

```sh
zig build test
zig build test -Doptimize=ReleaseFast
```

Add the package to `build.zig.zon` and import `@import("mcp")`. See `examples/README.md` and `docs/ROADMAP.md`.

## Security

`Server.handle` enforces a configurable maximum JSON request size and can
validate tool arguments against the supported schema vocabulary. The caller
MUST independently bound transport line sizes, concurrent requests, callback
execution time, permissions, and tool-output size. Schema validation is not
authorization; use the server authorization callbacks for host policy.

Never run untrusted MCP tools without appropriate sandboxing and authorization.

## Source & licensing

MIT licensed original code, independently written against public MCP/JSON-RPC specifications. See `NOTICE.md`.

- [MCP 2026-07-28 specification](https://modelcontextprotocol.io/specification/2026-07-28)
- [MCP 2025-11-25 specification](https://modelcontextprotocol.io/specification/2025-11-25)

## Embedding adapters (experimental)

`transport.serve` pumps bounded NDJSON over caller-supplied read/write callbacks.
`client.Client` provides synchronous request correlation over a caller-supplied
exchange. `http.handle` is a stateless modern JSON HTTP endpoint adapter with
exact origin/host matching, optional authorization, correct JSON/SSE content
negotiation and one-shot SSE encoding. It validates the JSON-RPC envelope once
and dispatches that parsed envelope through `Server.handleParsed`. `sse.decodeAlloc`
accepts CRLF and multiline `data:` fields; `sse.Decoder` handles partial chunks
and event IDs. The repository also
ships a real STDIO executable. Hosts still implement HTTP parsing, sockets,
TLS, response headers, authentication and concurrency policy.
These adapters are experimental and not production-ready.

### STDIO executable

Run `zig build` then `zig-out/bin/koko-mcp` (append `.exe` on Windows). The executable exposes an echo tool with schema validation. Run `python tests/stdio_smoke.py` after building to check the real process transport. Cancellation is cooperative via a host callback, not concurrent notification-driven interruption. The parser also rejects nesting beyond 128 levels. The deterministic malformed-input corpus is not coverage-guided fuzzing.

Run `zig build bench -Doptimize=ReleaseFast` for a warmed, 100,000-request in-process ping baseline (JSON output). This measures parsing, dispatch, response encoding and allocation together; it is not a network throughput or tail-latency benchmark.

The HTTP adapter can return a single complete SSE event (`prefer_sse`), not a
live or resumable stream. Clients that advertise only SSE are selected
automatically; clients that advertise only JSON receive JSON. `client.LegacyClient`
performs initialize/initialized negotiation over host callbacks. Catalog listing
has a configurable item limit. Network listeners, full OAuth, asynchronous
cancellation and interoperability remain outstanding.

### Validation

CI runs formatting, Debug, ReleaseSafe, ReleaseFast and ReleaseSmall tests on
Windows, Linux and macOS. The STDIO smoke test and benchmark run on each matrix
entry. This project does not currently provide a coverage-guided fuzz target;
the parser includes a deterministic malformed-input corpus instead.
