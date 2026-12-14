# Roadmap and quality gates

## Implemented in 0.1.0-dev

- Strict JSON-RPC 2.0 envelope validation with bounded depth and message size.
- Legacy `2025-11-25` lifecycle, tools, resources, prompts and schema validation.
- Modern `2026-07-28` discovery metadata, tools, resources, prompts, cache hints,
  cancellation hook and bounded catalogs.
- Rich content types, tool annotations, structured tool output, resource
  templates, deterministic pagination and an explicit mutable registry API.
- Bounded NDJSON framing, synchronous client correlation and a real STDIO executable.
- Stateless HTTP request policy with exact origin/host matching, authorization
  callback, protocol-header correlation, JSON/SSE content negotiation, GET
  heartbeats and one-shot JSON/SSE responses. SSE decoding handles CRLF,
  multiline data fields, partial chunks and event IDs.
- Explicit allocator ownership, allocation-failure regression coverage and a
  reproducible in-process benchmark.

## Remaining before a stable release

- Full MCP Streamable HTTP session/event semantics and resumable SSE streams.
- Network listener, TLS, OAuth and host-level authentication integration.
- Complete protocol surface: subscriptions, live/resumable event retention,
  advanced request types and bidirectional/async lifecycle support.
- Official SDK interoperability/conformance tests and coverage-guided fuzzing.
- Integration with Koko Core while preserving its browser, WPT and agent suites.

Do not describe the current adapters as a complete MCP implementation. Hosts must
continue to bound transport lines, concurrent work, callback duration and output,
and must authorize tool execution independently.
