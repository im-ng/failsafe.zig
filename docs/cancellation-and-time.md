# Cancellation and time

We use a `Runtime` and cancel state that belongs to each execution copy. There is no
global cancellation flag and no built-in request context.

```mermaid
flowchart TB
    Shared["Shared(T)<br/>counters, start, cancel result"]
    Parent["parent Execution"]
    Child["child Execution<br/>timeout or hedge"]
    Snapshot["listener snapshot"]

    Shared --- Parent
    Shared --- Child
    Shared --- Snapshot
    Parent -.->|copyForCancellable| Child
    Parent -.->|copyWithResult| Snapshot
```

::: tip
The first canceller writes the result into the shared slot. A timeout can cancel its
child without canceling the parent.
:::

## Runtime

```zig
const runtime = failsafe.Runtime.init(io, allocator, clock, 42);
```

| Field | Job |
| ----- | --- |
| `io` | `std.Io` for clocks, sleeps, futures, mutexes, and conditions. |
| `allocator` | The owner allocator. Each execution uses its own arena. |
| `clock` | `RealClock` or `ManualClock`. |
| `rng` | A seeded generator for jitter and random delays. |

## Copies

| Copy | Cancel state |
| ---- | ------------ |
| `copyWithResult` | Shares the parent state. Used for listener snapshots. |
| `copyForCancellable` | New child state. Used by timeout. |
| `copyForHedge` | New child state. Also increments hedges and attempts. |

## Waiting

`sleepOrCancel` waits for a duration. It returns the stored cancel result if this copy
is canceled.

- On a real clock, we wait on `std.Io.Condition.waitTimeout`. Cancellation wakes us at
  once.
- On a virtual clock, we advance `ManualClock`. No futex wait is needed.

The test `timeout cancels a retry during its delay` uses a 5-second retry delay and a
20 ms timeout. It asserts that `ErrExceeded` arrives in under one second.

## Async

`getAsync` and `runAsync` start the execution with `std.Io.async`. Both return an
error union — handle `error.OutOfMemory` from the start call. The returned
`ExecutionResult(T)` has `await()`, `cancel()`, and `isDone()`. Cancel writes
`ExecutionCanceled` and waits for the task to observe it before we free the arena.
Inside the async task, an allocation failure cannot cross the future, so it arrives
from `await()` as a `Failure` whose code is the error.
