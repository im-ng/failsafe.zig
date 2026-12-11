# Getting started

This page builds one small program. A function fails twice, then succeeds. A retry
policy keeps calling it. We explain each line once, then show what happens when you
run it. The snippets are type-checked by `zig build docs-examples`.

The details live in [Architecture](/architecture). If a Zig construct is new, open
the [Zig primer](/zig-primer) first.

## Prerequisites

- Zig 0.17.0. Check with `zig version`.
- A terminal.
- No other dependency.

::: danger Requires Zig 0.17.0
This library uses `std.Io`. Zig 0.16 and older will not compile it.
:::

## 1. Point your build at the module

`build.zig` in this repository publishes a module named `failsafe`. Add it to
your executable:

```zig [build.zig]
const failsafe = b.dependency("failsafe", .{});

const exe = b.addExecutable(.{
    .name = "hello_failsafe",
    .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "failsafe", .module = failsafe.module("failsafe") }},
    }),
});

b.installArtifact(exe);
```

If you work inside this repository, the existing `build.zig` already does this for
the examples. Skip this step.

## 2. Write the function

A user function returns `Outcome(T)`. We write a function that fails on the first two
calls.

```zig [src/main.zig]
const std = @import("std");
const failsafe = @import("failsafe");

const CallCtx = struct { calls: usize = 0 };

fn flaky(ctx: *CallCtx) failsafe.Outcome(i32) {
    ctx.calls += 1;
    if (ctx.calls < 3) {
        return .{ .fail = .{ .code = error.Boom } };
    }
    return .{ .ok = 42 };
}
```

`ctx` is ordinary state we own. We pass a pointer to it. The function reads it on
every attempt. `error.Boom` is a domain failure. It is not a Zig error union; it is
the `code` field of a `Failure`.

## 3. Build a runtime

A `Runtime` holds four things the library needs: I/O, an allocator, a clock, and a
random generator.

Inside `pub fn main(init: std.process.Init) !void`:

```zig [src/main.zig]
const allocator = init.gpa;
const io = init.io;
var clock = failsafe.RealClock{ .io = io };
const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);
```

Zig 0.17 passes an `Init` value to `main`. It carries the default `Io`, an allocator,
and the environment. We do not build our own `Threaded` runtime here.

The seed is `42`, so jitter is repeatable. In a test we would use `ManualClock` and
get instant delays.

## 4. Add a retry policy

```zig [src/main.zig]
const retry = try failsafe.retrypolicy
    .Builder(i32)
    .init(allocator)
    .withMaxRetries(2)
    .withBackoff(std.time.ns_per_ms, 10 * std.time.ns_per_ms)
    .build();
defer retry.deinit(allocator);
```

`withMaxRetries(2)` means two retries after the first call. That is three attempts in
total. `withBackoff(1ms, 10ms)` waits 1 ms after the first failure and 2 ms after the
second. The delay doubles until it reaches the cap.

## 5. Run it

```zig [src/main.zig]
const policies = [_]failsafe.Policy(i32){retry};

var executor = failsafe.Executor(i32).init(runtime, &policies);
defer executor.deinit();

var ctx = CallCtx{};
const outcome = try executor.get(flaky, .{&ctx});

switch (outcome) {
    .ok => |value| std.debug.print("value: {d}\n", .{value}),
    .fail => |err| std.debug.print("failed: {s}\n", .{@errorName(err.code)}),
}
```

The output is `value: 42`. If you print `ctx.calls`, you get `3`.

## What just happened

The executor built one chain: `Retry(flaky)`.

1. The retry policy called `flaky`. It returned `.fail`.
2. The policy classified the failure, scheduled a delay, and called `flaky` again.
3. The second call failed. The policy doubled the delay and tried once more.
4. The third call returned `.ok`. The retry policy stopped.
5. The executor returned `.ok = 42`.

When a policy succeeds, it marks the result `done` and `success`. The retry loop
stops. When it fails and retries remain, it marks the result as not done. The loop
continues.

## Seeing the attempts

Take `*Execution(i32)` as the first or last parameter:

```zig
fn report(exec: *failsafe.Execution(i32), ctx: *CallCtx) failsafe.Outcome(i32) {
    std.debug.print("attempt {d}\n", .{exec.attempts()});
    return flaky(ctx);
}
```

`exec.attempts()` counts blocked attempts, retries, and hedges. `exec.executions()`
counts completed user-function calls. They are not the same number. A blocked call
increases `attempts` but not `executions`.

## Running asynchronously

`getAsync` does not block. It returns a handle:

```zig
var result = try executor.getAsync(flaky, .{&ctx});
const outcome = result.await(); // or result.cancel()
```

`cancel()` writes `ExecutionCanceled` and asks the running task to stop. See
[Cancellation and time](/cancellation-and-time).

## Configuring policies from JSON

Builders are one way to configure policies. `failsafe.config.load` reads a chain
from JSON, so the same binary can run different settings per environment. Array
order is outermost first, so here `retry` wraps `bulkhead`, which wraps the
fallback. Durations take milliseconds (`*_ms`) or nanoseconds (`*_ns`).

```zig [src/main.zig]
const policies_json =
    \\[
    \\  {"type": "retry", "max_retries": 3, "delay_ms": 1, "max_delay_ms": 2},
    \\  {"type": "bulkhead", "max_concurrency": 4, "max_wait_ms": 100},
    \\  {"type": "fallback", "value": 0}
    \\]
;

const env = failsafe.config.environMapSource(init.environ_map);

var loaded = try failsafe.config.load(i32, allocator, clock.clock(), policies_json, env);
defer loaded.deinit();

const policies = loaded.policies;

var executor = failsafe.Executor(i32).init(runtime, policies);
defer executor.deinit();
```

Supported types are `retry`, `fallback`, `timeout`, `circuitbreaker`,
`bulkhead`, `ratelimiter` and `hedge`. 

Error codes are referenced by name, for example `"abort_on_errors": ["TimeoutExceeded"]`; 
the known names are listed by `failsafe.config.codeFromName`.

`FAILSAFE_<TYPE>_<FIELD>` environment variables override single fields on the
first spec of each type, so operations can tune a deployment without touching
the JSON:

```console
FAILSAFE_RETRY_MAX_RETRIES=1 ./main
FAILSAFE_BULKHEAD_MAX_CONCURRENCY=2 ./main
```

Listeners, delay functions, budgets, and custom error codes cannot be expressed
in JSON; attach them with builders after loading. 

The runnable version of this snippet is `cd examples && zig build 17-config`, 
which reads its chain from `policies.json`; pass a path to load your own, e.g.
`zig build 17-config -- policies.json`.

## Common mistakes

- Forgetting `defer retry.deinit(allocator)`. The policy leaks.
- Returning a Zig error union from the user function. Return `Outcome(T)` instead.
- Ignoring the error from `executor.get`. It returns an error union now, so a call
  site needs `try` (or `catch`). Allocation failures arrive as `error.OutOfMemory`.
- Expecting a timeout to stop a blocking syscall. It cancels the execution; your
  function must check `exec.isCanceled()` or use a cancellable sleep.
- Using `ManualClock` to test a timer race. It advances time without waiting. Use
  `RealClock` for that case.
