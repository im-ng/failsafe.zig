# Recipes

These are excerpts from `examples/docs_examples.zig`, which is compiled by
`zig build docs-examples`. Each recipe is a complete function in that file. Each
recipe also has a standalone runnable example; the Run it line under the heading
shows the build step. Read the [Policies](/policies) page when you want to change
a number.

Put this runtime setup at the start of each recipe function:

```zig
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);
    // recipe goes here
}
```

`flaky`, `loadFromRemote`, `fetchWithCancellation`, and `perform` are user functions
defined in the same example file. They are not library types.

## Retry with backoff

**Use when.** A call fails transiently and a short delay helps.

Run it: `cd examples && zig build 02-retry-backoff`.

```zig
const retry = try failsafe.retrypolicy.Builder(i32).init(allocator)
    .withMaxRetries(3)
    .withBackoff(10 * std.time.ns_per_ms, 1 * std.time.ns_per_s)
    .withJitter(5 * std.time.ns_per_ms)
    .build();
defer retry.deinit(allocator);

const policies = [_]failsafe.Policy(i32){retry};
var executor = failsafe.Executor(i32).init(runtime, &policies);
const outcome = try executor.get(flaky, .{});
```

Delays are 10, 20, 40, and 80 ms, each with up to 5 ms of jitter. After the fourth
failure the result is `RetriesExceeded`. Use `returnLastFailure()` if you want the
original error instead.

## Retry plus fallback

**Use when.** Retries may fail and a safe default exists.

Run it: `cd examples && zig build 03-retry-fallback`.

```zig
const retry = try failsafe.retrypolicy.Builder(i32).init(allocator)
    .withMaxRetries(2)
    .build();
defer retry.deinit(allocator);

var fb_ctx = FallbackCtx{};
const fallback_builder = try failsafe.fallback.Builder(i32)
    .initWithFunc(allocator, &fb_ctx, FallbackCtx.fallback);
const fallback_policy = try fallback_builder.build();
defer fallback_policy.deinit(allocator);

// Fallback is outermost. It sees the final result after all retries.
const policies = [_]failsafe.Policy(i32){ fallback_policy, retry };
var executor = failsafe.Executor(i32).init(runtime, &policies);
const outcome = try executor.get(loadFromRemote, .{});
```

If the order is reversed, the fallback runs before each retry attempt. That is rarely
what we want. The first policy in the list is the outermost one.

## Timeout around a slow call

**Use when.** A call must give up after a deadline.

Run it: `cd examples && zig build 04-timeout`.

```zig
const timeout_policy = try failsafe.timeout.Builder(i32).init(allocator, 200 * std.time.ns_per_ms).build();
defer timeout_policy.deinit(allocator);

const policies = [_]failsafe.Policy(i32){timeout_policy};
var executor = failsafe.Executor(i32).init(runtime, &policies);
const outcome = try executor.getWithExecution(fetchWithCancellation, .{});
```

`fetchWithCancellation` takes `*Execution(i32)` and checks `exec.isCanceled()` during
its work. Timeout cancels the execution; it cannot kill a thread.

## Breaker plus bulkhead

**Use when.** A dependency is unhealthy and you also need to cap concurrency.

Run it: `cd examples && zig build 05-breaker-bulkhead`.

```zig
const breaker_policy = try failsafe.circuitbreaker.Builder(i32).init(allocator, clock.clock())
    .withFailureThreshold(3)
    .withDelay(30 * std.time.ns_per_s)
    .withSuccessThreshold(1)
    .build();
defer breaker_policy.deinit(allocator);

const bulkhead_policy = try failsafe.bulkhead.Builder(i32).init(allocator, 8)
    .withMaxWaitTime(100 * std.time.ns_per_ms)
    .build();
defer bulkhead_policy.deinit(allocator);

// Breaker first: blocked calls never consume a bulkhead permit.
const policies = [_]failsafe.Policy(i32){ breaker_policy, bulkhead_policy };
var executor = failsafe.Executor(i32).init(runtime, &policies);
```

Put the breaker outside the bulkhead. If the breaker is open, the inner bulkhead is
not reached and no permit is taken.

## Cache plus retry

**Use when.** Repeated calls with the same key should hit a cache, and misses should
be retried.

Run it: `cd examples && zig build 07-cache-retry`.

```zig
var store = failsafe.cachepolicy.StringCache(i32).init(allocator);
defer store.deinit();

const cache_policy = try failsafe.cachepolicy.Builder(i32).init(allocator, store.cache())
    .withKey("user:42")
    .build();
defer cache_policy.deinit(allocator);

const retry = try failsafe.retrypolicy.Builder(i32).init(allocator).withMaxRetries(2).build();
defer retry.deinit(allocator);

// Cache outside retry: a hit skips the retry chain entirely.
const policies = [_]failsafe.Policy(i32){ cache_policy, retry };
var executor = failsafe.Executor(i32).init(runtime, &policies);
```

## HTTP retry with Retry-After

**Use when.** An HTTP endpoint returns 429 or 5xx and tells us when to retry.

Run it: `cd examples && zig build 14-http-retry`.

```zig
var client = std.http.Client{ .allocator = allocator, .io = io };
defer client.deinit();
const uri = std.Uri.parse("https://example.com/api") catch unreachable;
var ctx = failsafe.failsafehttp.FetchContext{ .client = &client, .uri = uri };

const retry = try failsafe.failsafehttp.retryBuilder(allocator, 100 * std.time.ns_per_ms).build();
defer retry.deinit(allocator);

const policies = [_]failsafe.Policy(failsafe.failsafehttp.HttpResult){retry};
var executor = failsafe.Executor(failsafe.failsafehttp.HttpResult).init(runtime, &policies);
const outcome = try executor.get(perform, .{&ctx});
```

`perform` calls `failsafehttp.fetch(ctx)` and converts non-2xx statuses into failures
with `failureFor(status, retry_after)`. `examples/15-http` calls a public endpoint;
`examples/16-http-server` starts a local server that returns 503 twice and then 200.
Run the offline version with `cd examples && zig build 16-http-server`. It needs
no network.

## Hedge a slow call

**Use when.** Tail latency matters more than one extra request.

Run it: `cd examples && zig build 09-hedge`.

```zig
const hedge = try failsafe.hedgepolicy.Builder(i32).init(allocator, clock.clock())
    .withDelay(50 * std.time.ns_per_ms)
    .withMaxHedges(1)
    .build();
defer hedge.deinit(allocator);

const policies = [_]failsafe.Policy(i32){hedge};
var executor = failsafe.Executor(i32).init(runtime, &policies);
const outcome = try executor.get(flaky, .{});
```

At 50 ms we start a second attempt. The first final result wins. We cancel the other
attempt with the winner's result.

## Run many calls at once

**Use when.** Independent calls can overlap.

Run it: `cd examples && zig build 13-async`.

```zig
var results: [8]failsafe.ExecutionResult(i32) = undefined;
for (&results) |*result| {
    result.* = try executor.getAsync(flaky, .{});
}
for (&results) |*result| {
    const outcome = result.await();
    _ = outcome;
}
```

Call `result.cancel()` instead of `await()` to stop a call. gRPC is not part of this
library.

## Rate limiter

**Use when.** Calls must stay within a fixed rate even when they arrive in bursts.

Run it: `cd examples && zig build 06-rate-limiter`.

```zig
const policy = try failsafe.ratelimiter.Builder(i32).initSmooth(allocator, clock.clock(), 10, std.time.ns_per_s)
    .withMaxWaitTime(10 * std.time.ns_per_ms)
    .build();
defer policy.deinit(allocator);
```

Smooth mode spaces calls evenly; bursty mode allows a batch per period. A wait
longer than `max_wait` fails with `ErrExceeded`.

## Budget

**Use when.** Retries and hedges across many executions must stay within a share
of all calls.

Run it: `cd examples && zig build 08-budget`.

```zig
const budget = try failsafe.budget.Builder.init()
    .withMaxRate(0.2)
    .withMinConcurrency(3)
    .build(allocator);
defer allocator.destroy(budget);
```

Attach it to retry or hedge with `withBudget(budget)`. `withMinConcurrency(3)`
lets the first few executions through before the rate cap applies.

## Adaptive throttler

**Use when.** Rejections should rise and fall with the observed failure rate.

Run it: `cd examples && zig build 10-adaptive-throttler`.

```zig
const policy = try failsafe.adaptivethrottler.Builder(i32).init(allocator, clock.clock())
    .withFailureRateThreshold(0.1, 1, 60 * std.time.ns_per_s)
    .withMaxRejectionRate(0.9)
    .build();
defer policy.deinit(allocator);
```

The throttler computes a rejection probability from recent successes and
failures. It does not queue callers.

## Adaptive limiter

**Use when.** Concurrency should follow observed latency instead of a fixed cap.

Run it: `cd examples && zig build 11-adaptive-limiter`.

```zig
const policy = try failsafe.adaptivelimiter.Builder(i32).init(allocator, clock.clock())
    .withLimits(1, 200, 20)
    .withRecentWindow(std.time.ns_per_s, 30 * std.time.ns_per_s, 50)
    .build();
defer policy.deinit(allocator);
```

The limit starts at 20 and moves between 1 and 200 as round-trip samples arrive.

## Priority

**Use when.** Some callers should be shed before others under load.

Run it: `cd examples && zig build 12-priority`.

```zig
var levels = try failsafe.priority.LevelTracker.init(allocator, 1000);
defer levels.deinit();
var prioritizer = failsafe.priority.Prioritizer.init(allocator, io, &levels);
defer prioritizer.deinit();
prioritizer.calibrate();
```

Register statistic sources with `prioritizer.register`, then feed observed
levels with `recordLevel`. `rejectionThreshold()` is the current cutoff.

## Config from JSON

**Use when.** The chain should change with deployment settings instead of code.

Run it: `cd examples && zig build 17-config`.

```zig
const env = failsafe.config.environMapSource(init.environ_map);
var loaded = try failsafe.config.load(i32, allocator, clock.clock(), policies_json, env);
defer loaded.deinit();

const policies = loaded.policies;
var executor = failsafe.Executor(i32).init(runtime, policies);
defer executor.deinit();
```

`policies_json` is an array of policies, outermost first. `FAILSAFE_<TYPE>_<FIELD>`
environment variables override individual fields. Listeners, delay functions,
budgets, and custom error codes stay in code.
