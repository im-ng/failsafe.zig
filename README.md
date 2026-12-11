# failsafe.zig

Resilience patterns for **Zig 0.17.0**. Wrap a function in policies and let the
executor decide what happens after a failure.

```bash
zig build test           # run the test suite
zig build docs-examples  # type-check every documentation snippet
zig build docs-examples  # type-check every documentation snippet

# Runnable examples live in one package; start the trail here:
cd examples && zig build 01-basic
zig build --build-file examples/build.zig 17-config  # JSON config example

bun install              # once, for the documentation site
bun run docs:dev         # VitePress guides in docs/
```

Start with [Introduction](docs/introduction.md). It explains the problem, the core
model, and what the library is not. When hosting under a subpath, set `DOCS_BASE`, 
for example `DOCS_BASE=/failsafe-zig/ bun run docs:build`. CI derives the subpath 
from the repository name automatically, so Pages builds need no extra configuration.

## What is implemented

| Area               | Module                                                                                                            | What it provides                                                       |
| ------------------ | ----------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| Kernel             | `src/executor.zig`, `src/execution.zig`, `src/policy.zig`, `src/common.zig`, `src/failure.zig`, `src/runtime.zig` | composition, sync and async execution, listeners, cancellation, arenas |
| Retry              | `src/retrypolicy.zig`                                                                                             | backoff, jitter, abort conditions, duration limits, budget             |
| Fallback           | `src/fallback.zig`                                                                                                | static results, static errors, fallback functions                      |
| Timeout            | `src/timeout.zig`                                                                                                 | timer race, child cancellation, `ErrExceeded`                          |
| Circuit breaker    | `src/circuitbreaker.zig`                                                                                          | closed, open, half-open, count and timed stats                         |
| Bulkhead           | `src/bulkhead.zig`                                                                                                | FIFO permit queue, max wait                                            |
| Rate limiter       | `src/ratelimiter.zig`                                                                                             | smooth and bursty modes                                                |
| Budget             | `src/budget.zig`                                                                                                  | atomic retry and hedge accounting                                      |
| Hedge              | `src/hedgepolicy.zig`                                                                                             | parallel attempts, winner cancels peers, budget                        |
| Cache              | `src/cachepolicy.zig`                                                                                             | string cache, conditions, listeners                                    |
| Adaptive throttler | `src/adaptivethrottler.zig`                                                                                       | rejection rate, timed stats, levels                                    |
| Adaptive limiter   | `src/adaptivelimiter.zig`                                                                                         | RTT-based limit, queueing, permits, levels                             |
| Priority           | `src/priority.zig`                                                                                                | level bands, trackers, calibration                                     |
| HTTP               | `src/failsafehttp.zig`                                                                                            | `std.http.Client` adapter with retry and `Retry-After`                 |
| Config             | `src/config.zig`                                                                                                  | JSON policy chains with `FAILSAFE_*` env overrides                     |

gRPC adapters are not implemented.

## Quick start

```zig
const std = @import("std");
const failsafe = @import("failsafe");

fn flaky() failsafe.Outcome(i32) {
    return .{ .fail = .{ .code = error.Boom } };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);

    const retry = try failsafe.retrypolicy.Builder(i32).init(allocator)
        .withMaxRetries(2)
        .withBackoff(std.time.ns_per_ms, 10 * std.time.ns_per_ms)
        .build();
    defer retry.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){retry};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    defer executor.deinit();

    const outcome = try executor.get(flaky, .{});
    // .ok => value, .fail => Failure { code, cause, tag, detail }
}
```

A user function can take `*Execution(T)` as its first or last parameter. `getAsync`
and `runAsync` return an `ExecutionResult(T)` with `await()`, `cancel()`, and
`isDone()`.

## Configuring policies from JSON

`failsafe.config.load` builds a chain from a JSON document, with
`FAILSAFE_<TYPE>_<FIELD>` environment variables overriding single fields:

```zig
const env = failsafe.config.environMapSource(init.environ_map);
var loaded = try failsafe.config.load(i32, allocator, clock.clock(), policies_json, env);
defer loaded.deinit();
var executor = failsafe.Executor(i32).init(runtime, loaded.policies);
```

```json
[
  { "type": "retry", "max_retries": 3, "delay_ms": 50, "max_delay_ms": 500 },
  { "type": "bulkhead", "max_concurrency": 4, "max_wait_ms": 100 },
  { "type": "fallback", "value": 0 }
]
```

Array order is outermost first. Supported types: `retry`, `fallback`,
`timeout`, `circuitbreaker`, `bulkhead`, `ratelimiter`, `hedge`. Durations are
milliseconds (`*_ms`) or nanoseconds (`*_ns`); error codes are referenced by
name (`TimeoutExceeded`, `RetriesExceeded`, `CircuitBreakerOpen`, ...).
Listeners, delay functions, budgets, and custom error codes stay in code —
attach them with builders after loading. Run `cd examples && zig build 17-config`
for a working example; it reads its chain from `policies.json` and accepts a
custom path after `--`.

## Design decisions

- Failures are values with a code, a cause chain, a type tag, and a detail pointer.
  User functions return `Outcome(T)`.
- Keys, levels, and priorities are passed explicitly through builder functions.
- Real time uses `std.Io.Clock.awake`. `ManualClock` makes delay tests instant.
- Counters and the cancel result are shared. Each execution copy owns its cancel
  state. Real-clock waits wake on cancellation through `std.Io.Condition`.
- Every execution uses an arena. Policies are heap allocated; call
  `policy.deinit(allocator)` when done.
- Async work uses `std.Io.async` and futures. Execution copies get distinct RNG
  seeds, so concurrent executions produce independent jitter sequences.
- Allocation failures never abort. Executor calls, async starts, and builders
  surface `error.OutOfMemory`; on the async boundary, where Zig errors cannot
  cross the future, an allocation failure arrives as a `Failure` carrying the
  error as its code. Domain failures flow through `Outcome` or Zig error unions.

## Attribution

Refer the [attribution](./attribution.md)

## License

MIT — see `LICENSE`.
