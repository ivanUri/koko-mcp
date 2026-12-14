# Roadmap and quality gates

## Phase 0 — protocol foundation (this commit)
- JSON-RPC 2.0 envelope validation and response serialization.
- Transport-neutral tools catalog and one-shot callback dispatch.
- Legacy 2025-11-25 initialization response helper.
- Modern 2026-07-28 discovery and stateless tools subset.
- Unit tests, multi-platform CI, explicit allocator ownership.

## Phase 1 — correctness
- Strict legacy lifecycle state in transport adapters.
- JSON Schema 2020-12 validation for tool arguments and schemas.
- Prompt and resource registry, pagination, error types and authorization hooks.
- Modern protocol metadata, cancellation, limits and advanced input requests.
- Official SDK interoperability/conformance tests and fuzzing.

## Phase 2 — transports
- Bounded STDIO NDJSON transport.
- Streamable HTTP with protocol headers, auth and SSE response streams.
- Nonblocking I/O support and benchmark harness.

## Phase 3 — integration
- Migrate Koko Core MCP transport/protocol incrementally, preserve existing browser behavior and WPT/agent regression suites.
- Publish a stable version only after compatibility/security gates.
