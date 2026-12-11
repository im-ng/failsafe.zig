# Semantics reference

This page is the precise answer to three questions: what a result means, which policy
changes it, and where state lives. Read it after [Architecture](/architecture) and
before you write a custom composition.

## The result object

`PolicyResult(T)` has five fields.

| Field | Type | Meaning |
| ----- | ---- | ------- |
| `value` | `T` | The result, or the fallback value, or the zero value. |
| `failure` | `?Failure` | A domain failure, not a Zig error union. |
| `done` | `bool` | Stop. Do not call the inner function again. |
| `success` | `bool` | This policy accepted the result. |
| `success_all` | `bool` | Every policy accepted it. The executor fires `OnSuccess` only when this is true. |

The executor starts each call with this result, whether the user function returned
`.ok` or `.fail`:

```zig
.{
    .value = value,
    .failure = failure,
    .done = true,
    .success = true,
    .success_all = true,
};
```

The executor does not classify failures. A policy does. With an empty policy list,
a failed user function still arrives at the top with `success_all = true`. 

Take care when you register `OnSuccess` without policies. Add a classifier policy if you want
failures to reach `OnFailure`.

## The two transitions

```zig
result.withDone(done, success);
result.withFailure();
```

| Call | `done` | `success` | `success_all` |
| ---- | ------ | --------- | ------------- |
| `withDone(d, s)` | `d` | `s` | `s and old.success_all` |
| `withFailure()` | unchanged | `false` | `false` |

`withDone(true, true)` cannot turn a false `success_all` back into true. It can only
keep it true. Fallback is the one place that assigns `success_all` directly.

## Who classifies

A policy classifies a result when it calls `basePost`. `basePost` does this:

| Outcome | Listener | Result |
| ------- | -------- | ------ |
| `isFailure(value, failure)` is true | `OnFailure` | `withFailure()` |
| otherwise | `OnSuccess` | `withDone(true, true)` |

With default failure conditions, `isFailure` is simply `failure != null`. If you add
`handleResult`, that condition does not switch off default error handling. Only error
conditions and `handleIf` do that.

These policies call `basePost`: retry, fallback, timeout, circuit breaker, adaptive
throttler, adaptive limiter.

These policies do **not** classify: bulkhead, rate limiter, cache, hedge. They either
short-circuit with a fresh failure result, or pass the inner result through. If a
chain contains only non-classifying policies, `success_all` reflects the executor's
initial `true` value.

## Per-policy effect on the result

| Policy | On success | On failure |
| ------ | ---------- | ---------- |
| Retry | `basePost` returns `done=true, success=true`. Retry returns it. | `basePost` marks failure. Retry then sets `done=false` while retries remain. On abort or exhaustion it sets `done=true`. |
| Fallback | Passes the result through. | Runs the fallback. Assigns `done=true`, `success = !isFailure(fallback)`, `success_all = success`. |
| Timeout | Passes inner result through; `basePost` only treats `ErrExceeded` as failure. | `ErrExceeded` becomes `success=false`. Other errors pass with `success=true`. |
| Circuit breaker | `basePost` then records a success. | `basePost` then records a failure. Open calls skip `post` entirely. |
| Bulkhead | Passes inner result through. | Full rejects with `done=true, success=false`. No listener from `basePost`. |
| Rate limiter | Passes inner result through. | Exceeded rejects with `done=true, success=false`. |
| Cache | Hit returns `done=true, success=true, success_all=true`. Miss passes inner result through. | Non-cached failures pass through unchanged. |
| Hedge | Returns the winning attempt's result unchanged. | Same. The abort policy decides what is final, not `success`. |
| Adaptive throttler | `basePost` then records a success. | `basePost` then records a failure. |
| Adaptive limiter | `basePost` then records the RTT. | `basePost` then drops the permit if canceled. |

## Composition order

The policy list is outermost first. `Executor.execute` wraps the user function from
the last policy back to the first:

```text
policies = [fallback, retry, breaker]
chain    = Fallback(Retry(Breaker(userFn)))
```

| Direction | Hook order |
| --------- | ---------- |
| Outward call | pre hook of first → pre hook of second → … → user function |
| Inward return | user result → post hook of last → … → post hook of first |

A `pre` hook that returns a result skips the inner chain and that policy's `post`
hook. A breaker open is a `pre` short-circuit, so blocked calls never record stats.

Order changes observable behavior:

| Chain | Result |
| ----- | ------ |
| `[retry, breaker]` | Retry is outside. A blocked call yields `ErrOpen`, which retry sees and may retry. |
| `[breaker, retry]` | Breaker is outside. Retry handles failures inside, so the breaker sees one final result. |

`Executor.compose(policy)` appends `policy` as a new innermost policy.

## Where state lives

| State | Owner | Shared? | Guarded by |
| ----- | ----- | ------- | ---------- |
| Retry counters, last delay | per execution | no | nothing needed |
| Fallback function | config | yes, immutable | nothing |
| Timeout timer and child cancel | per execution | no | future + cancel state |
| Breaker state, stats, permits | config instance | yes | `Io.Mutex` |
| Bulkhead used count, FIFO queue | config instance | yes | `Io.Mutex` |
| Rate limiter next-free time or bucket | config instance | yes | `Io.Mutex` |
| Budget counters | config instance | yes | atomics |
| Hedge futures, children, results | per execution | no | local mutex + condition |
| Cache map | caller's store | yes | caller's implementation |
| Throttler buckets, rejection rate | config instance | yes | `Io.Mutex` |
| Limiter semaphore, windows | config instance | yes | `Io.Mutex` |
| Level tracker, usage tracker, threshold | prioritizer | yes | `Io.Mutex` |

All shared policy instances are safe to use from several executions. Listeners are
called outside locks so they may call back into the policy.

## Cancellation states

`Shared(T)` holds counters, the start time, and one cancel result slot. Each
`Execution(T)` copy has its own `Cancellation(T)`.

| State | Meaning |
| ----- | ------- |
| `0` | Running. |
| `1` | Canceled without a stored result. A completion signal. |
| `2` | Canceled with a stored result. |

`cancel(io, result)` is first-wins. It writes the result into the shared slot when
there is one, then broadcasts the condition so waiters wake.

`canceledResult(io)` returns the shared result when this copy is in state `2`. In
state `1`, or when no result was stored, it returns a synthesized
`Failure { .code = error.ExecutionCanceled }`.

| Copy method | Cancel state |
| ----------- | ------------ |
| `copyWithResult` | shares the parent state; used for listener snapshots |
| `copyForCancellable` | fresh child state; used by timeout |
| `copyForHedge` | fresh child state; increments hedges and attempts |

`initializeRetry` clears the stored cancel result but leaves the state set. Once a
copy is canceled, it stays canceled.

## What to remember

- The executor does not classify. Policies do.
- `success_all` is sticky unless fallback assigns it.
- `done` means "stop", `success` means "this policy accepted it".
- Only `basePost` fires the failure-policy listeners.
- The first policy in the list is outermost.
- Cancel state is per copy. Counters and the cancel result are shared.
- Allocation never aborts. `executor.get`, `getAsync`, `compose`, and every
  builder return `error.OutOfMemory`; on the async boundary the same failure
  arrives as a `Failure` whose code is the error.

The tests that pin these rules are listed in [Testing](/testing).
