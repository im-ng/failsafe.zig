# Failure-path walkthroughs

The happy path is easy to imagine. The interesting behavior happens when something
fails. This page walks three failures one step at a time. After each step we say what
the result flags are and why.

Read [Semantics reference](/semantics) first if the fields `done`, `success`, and
`success_all` are new. The code snippets are excerpts from
`examples/docs_examples.zig`, compiled by `zig build docs-examples`.

## 1. Retry exhaustion, then fallback recovery

We build this chain:

```zig
const retry = try failsafe.retrypolicy
    .Builder(i32)
    .init(allocator)
    .withMaxRetries(1)
    .build();
defer retry.deinit(allocator);

const fallback_policy = try failsafe.fallback
    .Builder(i32)
    .initWithResult(allocator, 99)
    .build();
defer fallback_policy.deinit(allocator);

const policies = [_]failsafe.Policy(i32){ fallback_policy, retry };

var executor = failsafe.Executor(i32).init(runtime, &policies);
const outcome = try executor.get(alwaysFails, .{});
```

The function always returns `.fail`. The chain is
`Fallback(Retry(alwaysFails))`.

### Step by step

| Step | What happens                                                                        | Result flags after the step                                                                      |
| ---- | ----------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| 1    | Executor starts the attempt. `attempts = 1`.                                        | `done=true success=true success_all=true` with `failure = Boom`.                                 |
| 2    | Retry's inner call returns. `basePost` classifies `Boom` as a failure.              | `done=true success=false success_all=false`.                                                     |
| 3    | Retry counts one failed attempt. One retry remains.                                 | `withDone(false, false)` → `done=false success=false success_all=false`.                         |
| 4    | Retry records the result, sleeps, calls `initializeRetry()`. `attempts = 2`.        | same flags.                                                                                      |
| 5    | Second attempt fails. `basePost` marks failure again.                               | `done=true success=false success_all=false`.                                                     |
| 6    | Retry counts two failed attempts. The limit is one retry, so it is exceeded.        | Retry returns a fresh result with `code=RetriesExceeded`. `done=true`, both success flags false. |
| 7    | Fallback sees a failure. It checks cancellation, then calls its function.           | The fallback returns `.ok = 99`.                                                                 |
| 8    | Fallback re-checks its own failure conditions. The fallback value is not a failure. | `done=true success=true success_all=true`.                                                       |
| 9    | Executor fires `OnSuccess`.                                                         | The user receives `.ok = 99`.                                                                    |

The important line is step 8. Fallback does not AND its success into the incoming
result. It assigns `success_all = success`. That is how a chain that already failed
can finish as a success.

### What to change

- `returnLastFailure()` makes retry return `Boom` instead of `RetriesExceeded`.
  Fallback still runs, because both are failures.
- `handleErrors` on the retry policy limits which failures get retried. A failure
  outside that list returns after one attempt.
- Put retry outside fallback and the fallback runs before each retry attempt. The
  final result is often the same, but the number of fallback calls changes.

## 2. Breaker trip, then half-open recovery

We use one breaker:

```zig
const breaker_policy = try failsafe.circuitbreaker
    .Builder(i32).init(allocator, runtime.clock)
    .withFailureThreshold(1)
    .withDelay(0)
    .withSuccessThreshold(1)
    .build();
defer breaker_policy.deinit(allocator);
```

The delay is zero so the example does not wait. A real service uses a real cooldown.

### Step by step

| Step | State     | What happens                                                                                                                                                                                          |
| ---- | --------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1    | closed    | `tryAcquirePermit` returns true. The user function fails.                                                                                                                                             |
| 2    | closed    | `basePost` marks failure. The breaker records one failure and opens. `open_stats` keeps the closed stats.                                                                                             |
| 3    | open      | A new call reaches `pre`. `now - state_start < delay`, so the permit is refused. The result is `ErrOpen` with `done=true` and both success flags false. No user function runs; no stats are recorded. |
| 4    | open      | After the delay, `tryAcquirePermit` transitions to half-open and consumes one trial permit.                                                                                                           |
| 5    | half-open | The user function succeeds. `basePost` marks success and the breaker records it. `successes >= success_threshold`, so the breaker closes.                                                             |
| 6    | closed    | Later calls run normally.                                                                                                                                                                             |

Two details matter.

First, a blocked attempt does not count as an execution. It increments `attempts` but
not `executions`. If you log counters, those numbers differ.

Second, stats are recorded by the breaker's `post` hook. A `pre` short-circuit skips
`post`, so open calls cannot keep a breaker open by themselves.

### Half-open thresholds

The breaker uses `>=` for failures and `>` for successes, and checks success first.
With a failure threshold of 1 and a capacity of 1, one success closes the breaker and
one failure reopens it. With a ratio such as 2 of 3, two successes close it and two
failures reopen it.

## 3. Timeout cancels a retry delay

The chain is `Timeout(Retry(fn))`. Retry waits 5 seconds between attempts. The timeout
is 20 ms.

| Step | What happens                                                                                                                 |
| ---- | ---------------------------------------------------------------------------------------------------------------------------- |
| 1    | Timeout creates a child execution with fresh cancel state.                                                                   |
| 2    | Retry calls the user function. It fails fast.                                                                                |
| 3    | Retry records the failure and starts its delay.                                                                              |
| 4    | The timer fires. It calls `child.cancel(timeoutResult)`. The state becomes `2` and the result is written to the shared slot. |
| 5    | The delay is waiting on a condition. The broadcast wakes it. `sleepOrCancel` returns the stored result.                      |
| 6    | Retry returns that result. It does not call `initializeRetry()`. There is no second attempt.                                 |
| 7    | Timeout sees that the child was canceled with a result. `basePost` classifies `ErrExceeded` as a failure.                    |
| 8    | The executor returns `.fail` with `code=ErrExceeded`.                                                                        |

The test `timeout cancels a retry during its delay` pins this behavior. It uses a
5-second delay and a 20 ms timeout, then asserts the result arrives in under one
second.

A timeout cannot stop a blocking syscall. It stops the cooperative parts of the
chain. Your function should check `exec.isCanceled()` or call `exec.sleepOrCancel(...)`.

## How to read a failure yourself

Use listeners when you want the exact intermediate values:

Listeners receive a snapshot of the execution with the last result attached.

`OnRetryScheduled` gives the delay before sleeping. 

Policy-level `OnFailure` gives the classified result. 

Executor-level `OnDone` gives the final result. See `recordDelay`
and `onCacheHit` in `src/tests.zig` for listener signatures.

`OnRetryScheduled` gives the delay before sleeping. 

`OnFailure` on a policy gives the classified result. Executor-level `OnDone` gives the final result.

## 4. Allocation failure

There is a fourth path that is not a domain failure. If an allocation fails, the
executor returns `error.OutOfMemory` as a Zig error, it never panics and never
disguises OOM as a `Failure`. 

On the async boundary the error cannot cross the future, so it arrives as 
a `Failure` whose code is the error.
