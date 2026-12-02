# Implementation status

This page lists what is implemented, what is not, and where the boundaries are. It is
a status page, not a comparison.

## Implemented

| Area | Module | What it provides |
| ---- | ------ | ---------------- |
| Kernel | `src/executor.zig`, `src/execution.zig`, `src/policy.zig`, `src/common.zig`, `src/failure.zig`, `src/runtime.zig` | composition, sync and async execution, listeners, cancellation, arenas |
| Retry | `src/retrypolicy.zig` | backoff, jitter, abort conditions, duration limits, budget, listeners |
| Fallback | `src/fallback.zig` | static results, static errors, fallback functions, recovery |
| Timeout | `src/timeout.zig` | timer race, child cancellation, `ErrExceeded` |
| Circuit breaker | `src/circuitbreaker.zig` | closed, open, half-open, count and timed stats |
| Bulkhead | `src/bulkhead.zig` | FIFO permit queue, max wait |
| Rate limiter | `src/ratelimiter.zig` | smooth and bursty modes |
| Budget | `src/budget.zig` | atomic retry and hedge accounting |
| Hedge | `src/hedgepolicy.zig` | parallel attempts, winner cancels peers, budget |
| Cache | `src/cachepolicy.zig` | string cache, conditions, listeners |
| Adaptive throttler | `src/adaptivethrottler.zig` | rejection rate, timed stats, levels |
| Adaptive limiter | `src/adaptivelimiter.zig` | RTT-based limit, queueing, permits, levels |
| Priority | `src/priority.zig` | level bands, trackers, calibration |
| HTTP | `src/failsafehttp.zig` | `std.http.Client` adapter, status classification |

## Not implemented

- gRPC adapters.
- Framework-specific middleware for HTTP servers. A Zig service should attach the
  patterns at its own boundary.

## Design notes

- Failures carry `code`, `cause`, `tag`, and `detail`. The cause chain supports
  matching by code and by type tag.
- Configuration replaces context values. A cache key or priority level is passed
  explicitly through a builder function.
- Result equality is bytewise. Plain values work well. Pointer identity is not
  followed.
- Quantile delays and RTT quantiles use a bounded sample with a sorted copy. The
  decision logic is the part that matters.
- `std.Io` futures replace threads and result channels. `ExecutionResult(T)` exposes
  `await()`, `cancel()`, and `isDone()`.
- Counters and the cancel result are shared. Cancel state belongs to each execution
  copy.

The repository keeps a single provenance record in `UPSTREAM.md` and `LICENSE`.
