# Troubleshooting

This page collects the mistakes we see most often. Each entry gives the symptom, the
cause, and the fix.

## "The function did not retry"

Check three things.

1. The user function must return `Outcome(T)`, not `!T`.
2. The failure must be classified. By default any `.fail` is a failure. If you added
   `handleErrors`, only those codes are failures.
3. The policy must be in the executor's policy slice. A built policy that is never
   passed to `Executor` does nothing.

Also check `attempts()` and `executions()`. A blocked attempt increases `attempts` but
not `executions`. If `attempts` stays at 1, the retry loop never started.

## "The order changed the result"

The first policy in the list is outermost.

```text
With(fallback, retry) == Fallback(Retry(fn))
With(retry, fallback) == Retry(Fallback(fn))
```

In the second chain the fallback runs on every failed attempt. Retry then sees a
success and stops. That is usually wrong. Put the policy that should see the final
result first.

## "I forgot to free a policy"

Builders allocate. The fix is one line:

```zig
defer policy.deinit(allocator);
```

Per-execution allocations use an arena and need no cleanup. The arena is destroyed
after listeners fire.

## "The timeout did not stop my function"

A timeout cancels the execution. It does not kill a thread. Your function must
cooperate:

```zig
fn fn_(exec: *failsafe.Execution(i32), io: std.Io, delay: i128) failsafe.Outcome(i32) {
    if (exec.sleepOrCancel(io, delay)) |canceled| {
        return .{ .fail = canceled.failure.? };
    }
    return .{ .ok = 1 };
}
```

Use `exec.isCanceled()` in long loops. A blocking `recv` or syscall will finish at its
own pace.

## "My fake-clock test hangs"

`ManualClock` advances time only when something calls `sleep`. If you wait on a real
timer or a real socket, the clock never moves.

Use `RealClock` for tests where a timer races a running function. Use `ManualClock`
for delays, backoffs, and window arithmetic.

## "The breaker opened after a 404"

By default any failure opens the breaker. A 404 often means the dependency is healthy
and the resource is missing. Restrict failure classification:

```zig
const breaker = try failsafe.circuitbreaker.Builder(i32).init(allocator, clock.clock())
    .handleErrors(&.{ error.Timeout, error.ConnectionRefused })
    .build();
defer breaker.deinit(allocator);
```

## "The rate limiter rejected the first call"

The bursty limiter starts with a fixed number of permits. If you expected a smooth
stream, use `initSmooth`. If you configured `period = 0` or `maxExec = 0`, the bucket
has zero permits.

For smooth mode, `wait = nextFree − now − interval`. The subtraction is deliberate. It
spaces permits from the start of the current interval.

## "The bulkhead waited forever"

`maxWaitTime = 0` rejects immediately. A positive value waits with a deadline. `-1`
waits forever. If a call is stuck, check that every acquired permit is released. The
executor releases it for you; direct `acquirePermit` callers must call
`releasePermit(io)`.

## "Retry-After was ignored"

The HTTP delay function reads the failure detail on `Execution`. Make sure the user
function uses `failureFor(status, retry_after_ns)` from `failsafehttp`. A plain
`error.Boom` carries no status and no delay.

## "The docs site shows 404"

Pages live at the top level: `/started`, `/introduction`, and so on. If you host
under a subpath, set the base:

```bash
DOCS_BASE=/failsafe-zig/ bun run docs:build
```

If a page still 404s, check that the markdown file exists under `docs/`.
