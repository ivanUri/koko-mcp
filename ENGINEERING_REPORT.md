# Engineering Report

## 1. Executive summary

The repository was audited and validated against Zig 0.17.1. The initial
checkout did not compile under the declared toolchain. The defects were fixed:
the prompts catalog had a missing allocation, the deep-nesting regression test
used incompatible syntax, an empty ping result was serialized as an array, and
session allocation failures could be retried as malformed input. Formatting and
CI checks were also completed.

The core test suite, all four optimization modes, STDIO smoke test, benchmark,
and cross-compilation checks pass on the available Windows host. SSE framing
now handles CRLF and multiline data fields, HTTP content negotiation covers
JSON-only and SSE-only clients, duplicate top-level JSON-RPC keys are rejected,
and the HTTP adapter dispatches the already parsed envelope without reparsing
the request body. This remains an experimental MCP subset and is not assessed
as a complete production MCP server.

## 2. Repository state before implementation

- Initial audited checkout: main at commit cd58573.
- Final validated checkout for this report: main at commit a77530c.
- Declared toolchain: Zig 0.17.1.
- Local baseline: Zig was absent from PATH; the exact 0.17.1 archive was
  installed under the workspace .tools directory for validation.
- Initial baseline: build/test failed in src/rpc.zig and src/server.zig.

## 3. Architecture overview

The library is dependency-free outside Zig standard library. rpc validates
single JSON-RPC messages, server dispatches MCP methods, session enforces
legacy lifecycle, framing and transport provide bounded NDJSON, http provides
a host-owned HTTP policy adapter, and client provides request correlation. The
executable is a bounded STDIO host around the library.

## 4. Findings

- P0: allocation failures in a legacy session could be treated as parse/input
  failures and retried.
- P1: the declared Zig 0.17.1 toolchain rejected two source defects, so the
  repository could not build from a clean checkout.
- P1: prompts/list referenced an undeclared wire catalog.
- P1: an empty ping result had ambiguous inferred type and serialized as [].
- P2: source and build files were not formatted under Zig 0.17.1.
- P2: roadmap and CI did not describe the current adapters and quality gates.
- P1: duplicate JSON object keys were accepted by the generic JSON parser, so
  last-write-wins envelope validation could be ambiguous.
- P1: the HTTP adapter parsed a request for metadata checks and then reparsed
  the same body in Server.handle().

## 5. Root causes

The code had drifted across Zig language/toolchain changes. A parser catch
branch did not distinguish resource exhaustion from invalid input. The prompt
branch was added without the corresponding arena allocation. Untyped empty
struct syntax was inferred differently by the current JSON serializer.
Formatting had not been enforced in CI.

## 6. Fixes implemented

- Added arena allocation for the prompt wire list.
- Replaced incompatible repeat-expression test construction with bounded stack
  storage and explicit initialization.
- Made the legacy ping result an explicit empty struct.
- Propagated OutOfMemory through session parsing.
- Preserved OutOfMemory from the convenience JSON conversion path where the
  allocating writer reports WriteFailed.
- Formatted all build.zig and src files with Zig 0.17.1.
- Added formatting and optimization-mode checks to GitHub Actions.
- Rejected duplicate top-level JSON-RPC envelope keys before semantic dispatch.
- Added Server.handleParsed() and changed HTTP dispatch to parse once while
  retaining arena-backed temporaries and allocator-owned responses.
- Updated roadmap, README validation notes, and this report.

## 7. Feature completeness

The implemented subset includes JSON-RPC validation, including duplicate
top-level key rejection, legacy initialization,
modern discovery, tools, resources, prompts, bounded schema validation,
cancellation hooks, bounded NDJSON, synchronous client exchange, STDIO, HTTP
policy checks, JSON/SSE content negotiation, and one-shot SSE encoding/decoding
with CRLF and multiline data support. Full Streamable HTTP sessions,
resumable SSE, network listeners, OAuth, pagination, subscriptions, and full
SDK conformance are not implemented.

## 8. Public API changes

No intentional breaking API change was made. The additive handleParsed() entry
point lets adapters dispatch an already validated envelope. Error propagation is stricter:
allocator exhaustion now returns error.OutOfMemory instead of being retried or
converted to an invalid-input response.

## 9. Memory-safety and resource audit

Allocator ownership was traced through parser documents, arena-backed dispatch,
response buffers, session retries, transport framing, and tests. Existing
defer/errdefer cleanup paths were retained. Allocation-failure regression tests
cover conversion and session parsing. No leak was reported by the Zig testing
allocator in the executed suite.

## 10. Security audit

The implementation bounds request bytes, JSON nesting, catalog sizes, tool text,
content items and frame lines. HTTP origin matching is exact and authorization
is host-supplied. Duplicate top-level JSON-RPC keys are rejected before the
standard-library object representation can collapse them. Tool schemas are validation metadata and do not replace host
authorization or sandboxing. There is no built-in TLS, OAuth, network listener,
concurrency limiter or callback timeout; hosts must provide those controls.

## 11. Test commands executed

    zig fmt --check build.zig src
    zig build
    zig build test
    zig build test -Doptimize=Debug
    zig build test -Doptimize=ReleaseSafe
    zig build test -Doptimize=ReleaseFast
    zig build test -Doptimize=ReleaseSmall
    py tests/stdio_smoke.py
    zig build bench -Doptimize=ReleaseFast
    zig build -Dtarget=x86_64-linux-gnu
    zig build -Dtarget=aarch64-linux-gnu
    zig build -Dtarget=x86_64-macos

## 12. Test results

- VERIFIED: all configured Zig tests pass in Debug; ReleaseSafe, ReleaseFast and
  ReleaseSmall test runs pass.
- VERIFIED: build and format checks pass.
- VERIFIED: STDIO smoke test passes.
- VERIFIED: cross-compilation builds pass for all three targets above.
- FAIL: 0 observed in the executed suite.
- SKIP: 0 test cases intentionally skipped.

## 13. Fuzzing

Coverage-guided fuzzing is NOT APPLICABLE to the current repository because it
has no Zig fuzz target. A deterministic malformed-input corpus of 2,048 inputs
is part of the RPC tests and passed. This is not represented as coverage-guided
fuzzing.

## 14. Benchmark

The current ReleaseFast in-process benchmark completed 100,000 ping requests:

    {"iterations":100000,"elapsed_ns":62787500,"ns_per_request":627,"response_bytes":3600000}

No pre-change benchmark was captured, so no before/after performance claim is
made. This is not a network or tail-latency measurement.

## 15. Validation environment

- OS: Windows 10 Pro 10.0.19045, x86_64.
- CPU: AMD Ryzen 9 5900X, 24 logical processors.
- RAM: 31.91 GiB visible.
- Zig: 0.17.1.
- Python: 3.11.9 via py.exe for the smoke test.

## 16. Cross-platform validation matrix

| Target | Evidence | Result |
|---|---|---|
| Windows x86_64 | Native build and tests executed | VERIFIED |
| Linux x86_64 | Zig cross-build | VERIFIED build only |
| Linux aarch64 | Zig cross-build | VERIFIED build only |
| macOS x86_64 | Zig cross-build | VERIFIED build only |

Cross-compilation is not a claim that tests ran on those operating systems.

## 17. CI changes

GitHub Actions now checks formatting, Debug/default tests, ReleaseSafe,
ReleaseFast and ReleaseSmall, the STDIO smoke test and the benchmark across its
existing Windows/Linux/macOS matrix.

## 18. Remaining limitations

The project remains an experimental protocol subset. It lacks a network/TLS
listener, full HTTP session semantics, OAuth, resumable SSE, pagination,
subscriptions, full cancellation semantics and official SDK interoperability.

## 19. Blockers

No known P0 blocker remains in the code paths exercised here. Production release
is blocked by the missing protocol and host-integration features listed above,
not by a claim of complete MCP conformance.

## 20. Release-readiness assessment

PARTIAL / NOT PRODUCTION-READY. Core bounded parsing, dispatch, lifecycle,
allocation cleanup and available validation are VERIFIED. The repository should
not be labeled production-ready until the remaining transport, authentication,
conformance and host-integration requirements are implemented and tested.
