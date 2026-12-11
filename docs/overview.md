# Overview

We'll answer four questions here: `what` this is, `how` we built it, `what to` watch out
for, and `what comes` next.

## What is it?

`failsafe.zig` is a resilience library for Zig 0.17. We wrap a function with policies.
Each policy handles a result or a failure.

The policy list is outermost first. The call enters through each `pre` hook and the
result returns through each `post` hook. 

The [Introduction](/introduction) draws both directions; [Architecture](/architecture) walks one call step by step.

Written as nesting:

`With(fallback, retry, breaker)` runs `Fallback(Retry(Breaker(fn)))`.

The library covers retry, fallback, timeout, circuit breaker, bulkhead, rate limiter,
budget, hedge, cache, adaptive control, priority, and an HTTP adapter on
`std.http.Client`. 

It also has a sync and async execution kernel. See [Parity](/parity) for the full list.

## How did we implement it?

We built a small kernel and put policies on top of it.

1. A user function returns `Outcome(T)`: either `.ok` with a value, or `.fail` with a
   `Failure`.

2. An `Executor(T)` holds a list of `Policy(T)` values. Each policy is a runtime value
   with a vtable, so Zig generics still give us a typed result.

3. We wrap the function from the innermost policy outward. Each policy gets a
   `preExecute` → inner → `postExecute` hook. Retry and timeout replace the default
   `Apply` because they need a loop or a race.

4. Results travel outward as `PolicyResult(T)`. It carries the value, the failure, and
   three flags. `success_all` tells the top-level executor whether every policy
   accepted the result.

5. A `Runtime` holds `std.Io`, an allocator, a clock, and a seeded RNG. Each execution
   uses an arena, so snapshots and copies are freed together.

6. Copies share counters and the cancel result, but own their cancel state. A child
   can be canceled without canceling its parent.

7. Async execution uses `std.Io.async` and a future. `ExecutionResult(T)` exposes
   `await()`, `cancel()`, and `isDone()`.

The code lives in `src/`. Start with `executor.zig` and `execution.zig`, then read
`policy.zig` and one policy file. See [Architecture](/architecture) for diagrams.

## What are the caveats?

- Zig error sets cannot carry a payload. We use `Failure { code, cause, tag, detail }`.
  `Failure.is` and `isType` walk the cause chain.

- There is no built-in request context. Config fields and builder functions carry
  keys, levels, and priorities.

- Result equality is bytewise. Works for plain values, not for pointer graphs.

- Quantile delays and RTT quantiles use a bounded sample instead of a streaming
  estimator. The decision logic is unchanged.

- A few tests use short real sleeps, because a timer must race with a running
  function. Most tests use `ManualClock` and run instantly.

- Allocation failures do not abort. Builders, `executor.get`, and async starts
  return `error.OutOfMemory`; on the async boundary the error arrives as a
  `Failure` whose code is the error. Other failures flow through `Outcome` or Zig
  error unions.

- Builders allocate. Call `policy.deinit(allocator)` when a policy is no longer used.

## What is next?

We work in slices. Each slice must compile and have tests before the next one starts.

1. Keep checking the behavior against the test suite.

2. Add a richer HTTP adapter if a consuming service needs one.

See [Roadmap](/roadmap) for the current state.

## Run it

```bash
zig build test
zig build test -Doptimize=ReleaseSafe
cd examples && zig build 01-basic
bun install
bun run docs:dev
```
