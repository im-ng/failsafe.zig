# AGENTS.md

**This project is developed with AI assistance.** AI coding agents helped draft
and review parts of the code, documentation, and tests; humans authored,
curated, and signed off on everything that lands here. Treat this file as the
agent handbook: it records the conventions, commands, and gotchas that keep
contributions (human or AI) consistent.

## What this is

`failsafe.zig` is a resilience-patterns library for **Zig 0.17.0**, ported from
the ideas in [failsafe-go](https://github.com/failsafe-go/failsafe-go) (see
`attribution.md`). Wrap a function in policies (retry, timeout, circuit breaker,
hedge, limiter, ...) and let the executor decide what happens after a failure.

`STATUS.md` lists what is implemented. Module map:

- Kernel: `src/executor.zig`, `src/execution.zig`, `src/policy.zig`,
  `src/common.zig`, `src/failure.zig`, `src/runtime.zig`
- Policies: `retrypolicy`, `fallback`, `timeout`, `circuitbreaker`, `bulkhead`,
  `ratelimiter`, `hedgepolicy`, `cachepolicy`, `adaptivethrottler`,
  `adaptivelimiter`, `priority`, `budget`
- HTTP adapter: `src/failsafehttp.zig`
- Policy config: `src/config.zig` (JSON chains with `FAILSAFE_*` env overrides)
- Tests: `src/tests.zig` (all tests live here, one file)
- Examples: `examples/` — `basic.zig`, `http.zig`, `http_server.zig`,
  `config.zig`, `docs_examples.zig`, plus one runnable file per recipe in
  `docs/recipes.md` (`retry_backoff`, `retry_fallback`, `timeout`,
  `breaker_bulkhead`, `cache_retry`, `http_retry`, `hedge`, `async`)

## Commands

```bash
zig build test              # run the test suite
zig build test -Doptimize=ReleaseSafe   # CI also runs this
zig build docs-examples     # type-checks every Zig snippet in docs/ and guides/
zig fmt --check build.zig src examples  # CI requires this to pass
# Runnable examples live in one package under examples/, with a numbered trail:
cd examples && zig build 01-basic
python3 scripts/check_docs.py   # checks internal links + code fences in docs/
bun install && bun run docs:build   # build the docs site (docs/.vitepress/dist)
```

Always run at minimum `zig build test` and `zig fmt --check` before finishing.
CI additionally runs `docs-examples`, `check_docs.py`, ReleaseSafe tests, and a
cross-target compile.

## Conventions

- **Formatting**: run `zig fmt`. CI fails on unformatted files.
- **Doc comments**: every public declaration carries a concise one-line `///`
  comment; every module starts with a 1–4 line `//!` overview. One line per
  comment, no wrapping.
- **Failures are values, not panics.** User functions return `Outcome(T)`
  (`.ok` value or `.fail` `Failure`). A `Failure` carries a `code`, optional
  `cause` chain, type `tag`, and `detail` pointer. Allocation failures surface
  as `error.OutOfMemory`; on the async boundary they arrive as a `Failure`
  whose code is the error, because Zig errors cannot cross futures.
- **Builders are fluent and value-typed**: each `withX` returns a copy of the
  builder. `build()` heap-allocates the policy; the caller must call
  `policy.deinit(allocator)` when done.
- **Every execution runs on an arena.** Per-execution allocations are freed
  automatically; do not store arena memory beyond the execution.
- **`Executor.compose` invalidates the previous copy**: when composing, always
  continue from the returned executor, not the original, or the policy list may
  be freed under you.
- **Async executions reseed the RNG** (`async_serial` in `executor.zig`) so
  concurrent executions produce independent jitter sequences.

## Testing guidelines (important)

Tests must be **deterministic**. Two lessons are encoded in `src/tests.zig`:

1. **Do not test concurrency limits through real-thread scheduling.** A test
   that launches N async tasks on the real clock can pass or fail depending on
   which tasks start before others release their permits. Prefer driving the
   policy directly through its public API (e.g. `AdaptiveLimiter.acquirePermitInto`)
   on a `ManualClock`, or assert robust invariants (peak concurrency ≤ limit,
   `exceeded > 0`) instead of exact counts.
2. **Use `ManualClock`** (`failsafe.ManualClock`) so delays are instant, unless
   the test specifically exercises real-time behavior (timeouts, wakeups).
   Use an `ArenaAllocator` over `std.testing.allocator` for fixtures that
   allocate per-attempt state.

Tests are expected to pass on both x86_64 Linux (CI) and aarch64 macOS, with
the suite run repeatedly locally to rule out flakiness.

## Docs site

- VitePress + mermaid, sources in `docs/`, theme in `docs/.vitepress/theme/`.
- The build base path is auto-derived in CI from `GITHUB_REPOSITORY`;
  override locally with `DOCS_BASE=/subpath/ bun run docs:build`.
- Every Zig snippet inside `docs/*.md` and `guides/*.md` must compile: keep
  them in sync with the API and run `zig build docs-examples`.
- `python3 scripts/check_docs.py` validates internal links.

## Provenance

- Upstream inspiration and what was deliberately not ported: `attribution.md`.
- Implementation status: `STATUS.md`. License: `LICENSE` (MIT) and
  `LICENSE-UPSTREAM`.
