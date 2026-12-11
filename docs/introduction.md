# Introduction

A call to another process will fail. It may fail once because a connection was being
recycled. It may fail for ten minutes because a dependency is sick. It may succeed so
slowly that the caller gives up.

`Resilience` is what we do about those cases. It is not one feature.

It is a small setcof answers to specific questions:

- Should we call again? That is **`retry`**.
- Is there a safe answer we can use instead? That is **`fallback`**.
- How long do we wait before giving up? That is **`timeout`**.
- Should we stop calling for a while? That is **`circuit breaker`**.
- How many calls may run at once? That is **`bulkhead`**.
- How fast may calls start? That is **`rate limiting`**.
- Should we start a second attempt before the first one finishes? That is **`hedge`**.
- Have we answered this question already? That is **`cache`**.
- What should the limits be when we do not know them? That is **`adaptive control`**.

`failsafe.zig` puts those answers behind one small interface.

- We write a function thatreturns `Outcome(T)`.
- We wrap it in policies.
- The executor runs the chain and gives us one result.

## How a policy chain runs

The policy list is outermost first. There are two directions to follow:

```text
CALL      Fallback.pre  →  Retry.pre  →  Breaker.pre  →  user fn
                                                          │
RESULT    user result   →  Breaker.post →  Retry.post →  Fallback.post →  Outcome
```

| Position | Policy   | What it sees                                              |
| -------- | -------- | --------------------------------------------------------- |
| 0        | Fallback | The final result after all inner policies.                |
| 1        | Retry    | Each result from the breaker, including blocked attempts. |
| 2        | Breaker  | The raw result from the user function.                    |

Written as nesting, the same chain is `Fallback(Retry(Breaker(fn)))`.

The nesting notation is compact. The diagram is the part worth remembering:
the first policy in the list is the last one to see the result.

## Why a library at all

The first `retry` loop is easy. The second one is where the trouble starts.

A real retry loop needs a delay that can be interrupted. It needs to stop after a
deadline. It needs to know whether the failure was transient. It needs to avoid
retrying a call that a circuit breaker already refused. It needs to report what
happened to metrics and logs. Written by hand, in every service, those details drift.

Zig adds its own constraints. Error unions are fast and small, but they cannot carry
a status code or a cause chain. There is no built-in notion of a request context.
There is no garbage collector to clean up the snapshots a listener might keep. We
have to decide those things explicitly.

This library makes those decisions once:

- Failures are values: `Failure { code, cause, tag, detail }`.
- User functions return `Outcome(T)`.
- Every execution uses an arena, so snapshots have a clear lifetime.
- Time and concurrency come from `std.Io`, which we can replace with a fake clock in
  tests.
- Cancellation belongs to an execution copy, not to a global flag.

## What you will be able to do

By the end of these guides you can:

- wrap any Zig function with one or more resilience policies
- explain why policy order changes the result
- test delays of minutes in a few milliseconds
- cancel an execution without leaking its work
- attach the patterns to `std.http.Client`
- choose numbers for a `breaker`, a `bulkhead`, or an `adaptive limiter`, and
  defend those numbers in a review.

## The core model

There are four objects worth learning first.

| Object            | Job                                                       |
| ----------------- | --------------------------------------------------------- |
| `Outcome(T)`      | What a user function returns: a value or a `Failure`.     |
| `Policy(T)`       | One answer to one failure question. A runtime value.      |
| `Executor(T)`     | Owns the policy list and runs the chain.                  |
| `PolicyResult(T)` | The internal result that flows outward through the chain. |

A minimal call looks like this:

```zig
const retry = try failsafe.retrypolicy
    .Builder(i32)
    .init(allocator)
    .withMaxRetries(2)
    .build();
defer retry.deinit(allocator);

const policies = [_]failsafe.Policy(i32){retry};

var executor = failsafe.Executor(i32).init(runtime, &policies);
const outcome = try executor.get(flaky, .{});
```

We write the function. The policy decides what happens after a failure. The executor
owns the chain and the result.

## What this library is not

It does not make a slow dependency fast. A hedge can hide latency, but the dependency
is still slow.

It cannot stop a blocking syscall. A timeout cancels the execution. Your function has
to check `exec.isCanceled()` or use a cancellable sleep.

It is not a service framework. It does not read configuration files or register HTTP
routes. It is a library you call from code you already own.

## Where to go next

- [Getting started](/started) builds the first program.
- [Zig primer](/zig-primer) explains the Zig constructs we use.
- [Architecture](/architecture) opens the kernel.
- [Semantics reference](/semantics) states the exact rules.
- [Policies](/policies) is the configuration reference.
- [Recipes](/recipes) gives copyable setups.