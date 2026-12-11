# Architecture

This page opens the `kernel`. We start with the result object, then follow one call
through a chain of policies. 

By the end you should be able to predict what a given chain will do before you run it.

Snippets are excerpts from `examples/docs_examples.zig`, compiled by
`zig build docs-examples`.

## The shape of the library

The library is small. Four objects carry almost all the behavior.

```mermaid
flowchart TB
    Executor["Executor(T)<br/>sync and async"]
    Execution["Execution(T)<br/>counters, cancellation"]
    Result["PolicyResult(T)<br/>value, failure, done,<br/>success, success_all"]
    Base["BaseExecutor<br/>pre, inner, post"]
    Policies["retry, fallback, timeout<br/>breaker, bulkhead, rate limiter"]

    Executor --> Execution
    Execution --> Result
    Executor --> Base
    Base --> Policies
    Policies --> Result
```

`Executor(T)` owns the policy list and the user function. 

`Execution(T)` owns the state of one logical call. `PolicyResult(T)` flows outward through the chain.

`BaseExecutor` is the default policy template.

## The result protocol

Every policy passes a `PolicyResult(T)` outward.

| Field | Meaning |
| ----- | ------- |
| `value` | The result or fallback value. |
| `failure` | `?Failure`. A domain error, not a Zig error union. |
| `done` | Stop. We do not need more retries. |
| `success` | This policy accepted the attempt. |
| `success_all` | Every policy accepted it. This drives `OnSuccess`. |

Two helpers create new results:

```zig
result.withDone(true, true);  // done = true, success = true, success_all = true && old
result.withFailure();         // success = false, success_all = false
```

`withDone` keeps `success_all` sticky. Once one policy fails, the top-level executor
will fire `OnFailure`, not `OnSuccess`. 

A successful fallback is the exception. It assigns `success_all = true` again.

## How composition works

`Policy(T)` is a runtime value with a vtable. `Executor.execute` wraps the function
from the innermost policy outward.

```text
CALL      Fallback.pre  →  Retry.pre  →  Breaker.pre  →  user fn
                                                          │
RESULT    user result   →  Breaker.post →  Retry.post →  Fallback.post →  Outcome
```

This call runs `Fallback(Retry(Breaker(fn)))`:

```zig
const policies = [_]failsafe.Policy(i32){ fallback, retry, breaker };
var executor = failsafe.Executor(i32).init(runtime, &policies);
```

The first policy in the list is outermost. The chain reads from the outside in:
fallback sees the final result, retry sees every attempt, and the breaker sees each
call that reaches it.

## The policy hooks

Most policies use the default template:

```text
preExecute  ->  innerFn  ->  postExecute
```

| Hook | Job |
| ---- | --- |
| `preExecute` | Stop early. The breaker is open, the bulkhead is full, the rate is exceeded, or the cache has a hit. |
| `innerFn` | The next policy, or the user function at the center. |
| `postExecute` | Classify the result, fire listeners, and record stats. |

Retry and timeout replace the template. Retry needs to loop. Timeout needs to race a
timer against the inner function.

## Walk one call through the chain

Assume the chain is `Fallback(Retry(Breaker(fn)))` and `fn` fails twice, then returns
`7`. The breaker threshold is high enough to stay closed.

1. **Executor** creates an arena, a `Shared(T)`, and one `Execution(T)`. It sets
   `attempts = 1` and starts the clock.

2. **Fallback** calls its inner function, which is Retry.

3. **Retry** calls its inner function, which is Breaker.

4. **Breaker** calls `tryAcquirePermit()`. Closed, so the permit is granted. It calls
   `fn`.

5. **fn** returns a failure. The executor's task wrapper records one execution and
   returns `done = true`, `success = true`, `success_all = true` with the failure set.
   
6. **Breaker's** post hook classifies the failure. It records a failure in its stats.
   It returns the same value with `success = false` and `success_all = false`.

7. **Retry's** post hook classifies it again. Two retries remain, so it returns
   `done = false`. It sleeps, then calls `initializeRetry()`.

8. `attempts` becomes `2`. Steps 4 to 7 repeat. The second failure leaves one retry.

9. On attempt 3, `fn` returns `.ok = 7`. Each post hook marks the result successful.
   The result reaching Fallback has `success_all = true`.
   
10. **Fallback** sees success and passes the result through. The executor fires
    `OnSuccess`.

Now change one thing: the breaker opens on attempt 2. The blocked attempt increases
`attempts` but never calls `fn`. Retry sees `ErrOpen` and may retry into another
blocked call. That is why `attempts` and `executions` can differ.

## State and memory

Counters, start time, and the cancel result live in `Shared(T)`. Each execution copy
owns its cancel state. See [Cancellation and time](/cancellation-and-time).

Each execution gets an arena. Listener snapshots, closure contexts, and copies live
there. We free the arena when the execution ends. Builders allocate policies; call
`policy.deinit(allocator)` when you no longer need them.

Allocation failures do not abort. Every call that can allocate returns an error
union: builders, `executor.get`, `getAsync`, and `compose`. Handle
`error.OutOfMemory` like any other Zig error. On the async boundary, where Zig
errors cannot cross a future, an allocation failure is delivered as a `Failure`
whose code is the error.
