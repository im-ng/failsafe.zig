# Policies

A policy is one answer to one failure question. "Try again?" is retry. "Use a
different value?" is fallback. "Stop calling for a minute?" is the breaker.

Each builder returns a `failsafe.Policy(T)`. Builders allocate on the heap. Call
`deinit(allocator)` when you no longer need the policy.

Snippets are excerpts from `examples/docs_examples.zig`, compiled by
`zig build docs-examples`.

## How to read a policy

For every policy we answer four questions:

1. What problem does it solve?
2. What state does it keep?
3. What does it do before and after the inner function?
4. What can go wrong if we configure it badly?

## Retry

**Problem.** A transient failure should be retried. A permanent one should not.

**State.** One executor per execution holds `failedAttempts`, `retriesExceeded`, and
the last delay. No lock is needed because one execution owns it.

**Before and after.** Retry has no pre hook. After the inner call it classifies the
result. If the result is still retryable, it records the failure, sleeps, increments
`attempts`, and calls the inner function again.

| Method | Default | What it does |
| ------ | ------- | ------------ |
| `withMaxRetries(n)` | `2` | Three attempts. Use `-1` for no limit. |
| `withMaxAttempts(n)` | — | Sets retries to `n - 1`. |
| `withMaxDuration(ns)` | `0` | Stops when elapsed time passes the limit. |
| `withDelay(ns)` | `0` | Fixed delay between attempts. |
| `withBackoff(delay, max)` | — | Doubles the delay and caps it at `max`. |
| `withBackoffFactor(delay, max, factor)` | — | Uses your factor. |
| `withRandomDelay(min, max)` | — | Picks a delay in the range. |
| `withJitter(ns)`, `withJitterFactor(f)` | `0` | Duration jitter wins over factor jitter. |
| `returnLastFailure()` | off | Returns the last failure instead of `RetriesExceeded`. |
| `withBudget(budget)` | — | Adds budget permits and aborts on `budget.ErrExceeded`. |
| `abortOnErrors`, `abortIf` | — | Stops retrying. |
| `handleErrors`, `handleResult`, `handleIf` | any error | Decides what counts as a failure. |
| `onRetry`, `onRetryScheduled`, `onRetriesExceeded`, `onAbort` | — | Listeners. |

```zig
const retry = try failsafe.retrypolicy.Builder(i32).init(allocator)
    .withMaxRetries(3)
    .withBackoff(10 * std.time.ns_per_ms, 1 * std.time.ns_per_s)
    .withJitter(5 * std.time.ns_per_ms)
    .abortOnErrors(&.{error.Permanent})
    .build();
defer retry.deinit(allocator);
```

With `withBackoffFactor(2s, 30s, 2)`, the delays are `2, 4, 8, 16, 30, 30, …`
seconds.

**Caveat.** Retry is outer policy material. Put it outside a breaker so one logical
call records one failure. [Recipes](/recipes) shows both orders.

## Fallback

**Problem.** We have a safe answer when the real answer fails.

**State.** None. The fallback function is shared config.

**Before and after.** Fallback calls the inner chain. If that result is a failure, it
checks cancellation, calls the fallback function, and checks cancellation again. The
fallback value replaces the original failure completely.

```zig
const FallbackCtx = struct {
    value: i32 = -1,

    fn fallback(self: *FallbackCtx) failsafe.Outcome(i32) {
        return .{ .ok = self.value };
    }
};

var fb_ctx = FallbackCtx{};
const fallback_policy = try failsafe.fallback.Builder(i32)
    .initWithFunc(allocator, &fb_ctx, FallbackCtx.fallback)
    .build();
defer fallback_policy.deinit(allocator);
```

Build with `initWithResult`, `initWithError`, or `initWithFunc`. A successful
fallback also restores `success_all`, so the executor fires `OnSuccess`.

**Caveat.** A timeout wins the race. If cancellation happens before or during the
fallback call, the fallback result is discarded.

## Timeout

**Problem.** A call must not run forever.

**State.** A timer task and the inner function race through first-wins cancellation.
The child execution gets fresh cancel state.

```zig
const policy = try failsafe.timeout.Builder(i32).init(allocator, 50 * std.time.ns_per_ms).build();
```

Only `ErrExceeded` counts as a timeout failure. Other errors pass through. Your
function must cooperate: check `exec.isCanceled()` or use `exec.sleepOrCancel(...)`.
A blocking syscall cannot be stopped for you.

## Circuit breaker

**Problem.** Stop calling a dependency that is clearly unhealthy.

**State.** A state enum, stats, a state start time, and a small number of half-open
permits. All of it is behind a mutex because the breaker is shared.

The states go `closed → open → half-open → closed`. While open, calls fail with
`ErrOpen` and we record no stats. The first acquire after the delay moves to
half-open. There we allow a limited number of trial calls.

| Setting | Default |
| ------- | ------- |
| Failure threshold | `1` |
| Delay before half-open | `60s` |
| Half-open success threshold | `1` |
| Stats | ring buffer, or ten buckets with a period |

Failures use `>=` against the threshold. Successes use `>`. We check success first.
Listeners: `onStateChanged`, `onOpen`, `onHalfOpen`, `onClose`.

**Caveat.** A 404 is often a business answer, not an outage. Use `handleErrors` so it
does not trip the breaker.

## Bulkhead

**Problem.** Cap concurrent work so one slow dependency cannot exhaust the process.

**State.** A permit count and a FIFO ticket queue.

`maxWaitTime = 0` rejects a call when the bulkhead is full. A positive value queues
it. `-1` waits forever.

```zig
const policy = try failsafe.bulkhead.Builder(i32).init(allocator, 10)
    .withMaxWaitTime(500 * std.time.ns_per_ms)
    .build();
defer policy.deinit(allocator);
```

`buildBulkhead()` returns a handle with `tryAcquirePermit`, `acquirePermit(exec)`, and
`releasePermit(io)` for code that manages permits directly.

## Rate limiter

**Problem.** Spread calls over time instead of letting them arrive in a burst.

| Constructor | Algorithm |
| ----------- | --------- |
| `initSmooth(allocator, clock, maxExec, period)` | Even spacing. `interval = period / maxExec`. |
| `initSmoothWithMaxRate(allocator, clock, interval)` | Even spacing at a fixed interval. |
| `initBursty(allocator, clock, maxExec, period)` | A bucket. Deficits go negative and we pay them back over later periods. |

`reserve(permits, maxWait)` returns wait nanoseconds. It returns `-1` when the wait is
too long. The policy uses `maxWaitTime = 0` by default, so excess calls fail with
`ErrExceeded`.

## Budget

**Problem.** Limit retries and hedges as a share of all executions.

```zig
const budget = failsafe.budget.Builder.init()
    .withMaxRate(0.2)    // retries divided by all executions
    .withMinConcurrency(3)
    .build(allocator);
defer allocator.destroy(budget);
```

`Rate()` returns `inflight / executions`. Retry acquires a permit only for retries.
The minimum concurrency floor keeps small services from blocking all retries.

## Hedge

**Problem.** One slow attempt can dominate latency. Start another one after a delay.

**State.** A per-execution list of child executions, futures, and results.

```zig
const policy = try failsafe.hedgepolicy.Builder(i32).init(allocator, clock.clock())
    .withDelay(20 * std.time.ns_per_ms)
    .withMaxHedges(1)
    .build();
defer policy.deinit(allocator);
```

| Method | Default | What it does |
| ------ | ------- | ------------ |
| `withDelay(ns)` | `0` | Delay before the next attempt. |
| `withDelayFunc(ctx, fn)` | — | Computes the delay. Return `-1` to skip. |
| `withQuantileDelay(q, age, threshold)` | — | Uses recent execution times. |
| `withMaxHedges(n)` | `1` | Extra attempts after the first. |
| `withBudget(budget)` | — | Caps hedges against total executions. |
| `cancelIf(ctx, fn)` | any result | Decides that a result is final. |
| `onHedge(ctx, fn)` | — | Called when a hedge starts. |

By default, any result is final. A full budget does not fail the execution. We stop
starting hedges and wait for the attempts already running.

## Adaptive throttler

**Problem.** Reject traffic when the failure rate rises.

The rejection rate is
`(executions − successes / successThreshold) / (executions + 1)`. We cap it at
`maxRejectionRate`. Stats use ten buckets over the thresholding period.

```zig
const policy = try failsafe.adaptivethrottler.Builder(i32).init(allocator, clock.clock())
    .withFailureRateThreshold(0.1, 1, 60 * std.time.ns_per_s)
    .withMaxRejectionRate(0.9)
    .build();
defer policy.deinit(allocator);
```

## Adaptive limiter

**Problem.** Find a concurrency limit from observed round-trip times instead of
guessing one.

It records one RTT per attempt. After enough samples, it compares the smoothed recent
RTT with a baseline. A growing queue lowers the limit. Stable RTTs raise it.

| Setting | Default |
| ------- | ------- |
| Min / max / initial limit | `1 / 200 / 20` |
| Max limit factor | `5` |
| Recent window | `1s` to `30s`, at least `50` samples |
| Recent quantile | `0.9` |

A permit records its RTT on success and drops on cancellation. The prioritized
variant uses `withPrioritizer` and `withLevelFn`.

## Priority

`priority` holds the level machinery used by the adaptive policies.

| Type | Job |
| ---- | --- |
| `Priority` | Five bands: `very_low` to `very_high`. Each has 100 levels. |
| `LevelTracker` | Sliding window of levels. `getLevel(q)` returns the level at quantile `q`. |
| `UsageTracker` | 30-bucket usage per user. Heavy users get a lower level and shed first. |
| `Prioritizer` | Combines policy rates and calibrates a threshold. |

Levels are passed explicitly with `withLevelFn`.

## Cache

**Problem.** Avoid doing the same work twice.

```zig
var store = failsafe.cachepolicy.StringCache(i32).init(allocator);
defer store.deinit();
const policy = try failsafe.cachepolicy.Builder(i32).init(allocator, store.cache())
    .withKey("connection")
    .build();
defer policy.deinit(allocator);
```

A hit returns the stored value without calling the inner function. A miss caches only
error-free results unless `cacheIf` conditions are present. The cache is owned by the
caller. The key comes from `withKey` or `withKeyFunc`.

## HTTP integration

`failsafehttp` wraps `std.http.Client`. Non-2xx statuses become failures that carry
the status and any `Retry-After` value. The retry builder handles 429 and every 5xx
except 501.

See [Recipes](/recipes) for complete programs.
