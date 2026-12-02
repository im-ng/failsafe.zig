# A Zig primer for this library

We use five Zig ideas over and over. This page explains only those five. If you know
them, skim it. If you don't, read it once before [Getting started](/started).

Snippets here are excerpts from `examples/docs_examples.zig`. Run
`zig build docs-examples` to type-check every one of them.

## 1. Comptime generics

Zig has no classes and no runtime generics. We write a function that takes a type and
returns a struct:

```zig
fn Box(comptime T: type) type {
    return struct {
        value: T,
    };
}

const IntBox = Box(i32);
var box = IntBox{ .value = 42 };
```

`comptime` means "known while compiling". `T` disappears from the binary. There is no
box at runtime, only `IntBox`.

Every main type here works the same way: `Executor(i32)`, `Policy(i32)`,
`Execution(i32)`, `Outcome(i32)`. The result type is fixed at compile time.

::: tip
If you see `comptime T: type`, read it as "this function builds a type for T".
:::

## 2. Error unions are not enough

Native Zig errors cannot carry a value.

```zig
const Err = error{Boom, Closed};

fn fetch() Err!i32 {
    return error.Boom;
}
```

`error.Boom` tells us *that* something failed. It cannot tell us the HTTP status, the
last result, or the underlying cause. We need a value that carries those details.

So we use a struct:

```zig
const Failure = struct {
    code: anyerror,
    cause: ?*const Failure = null,
    tag: ?*const anyopaque = null,
    detail: ?*const anyopaque = null,
};

fn Outcome(comptime T: type) type {
    return union(enum) {
        ok: T,
        fail: Failure,
    };
}

const IntOutcome = Outcome(i32);
```

`anyerror` is any error value. `cause` walks a chain. `tag` says what `detail` points
to. `Failure.is(error.Boom)` walks the chain, like `errors.Is`.

A user function returns `Outcome(T)`:

```zig
fn fetch() failsafe.Outcome(i32) {
    return .{ .fail = .{ .code = error.Boom } };
}
```

We never write `try` inside a policy callback. We return `.ok` or `.fail`, and the
executor decides what happens next.

## 3. A vtable for runtime policies

Generics are compile-time. A policy list is runtime. We bridge the two with a vtable:
a struct of function pointers.

```zig
// Simplified shape, not the library type.
fn Policy(comptime T: type) type {
    _ = T;
    return struct {
        impl: *anyopaque,
        vtable: VTable,

        const VTable = struct {
            to_executor: *const fn (*anyopaque, std.mem.Allocator) void,
        };
    };
}
```

`impl` points to the concrete policy. `vtable` says how to turn it into an executor.
Zig does the cast once, inside the policy. The user holds one `Policy(T)` value and
does not care which policy it is.

We use the same trick for callbacks:

```zig
fn Listener(comptime E: type) type {
    return struct {
        ctx: *anyopaque,
        call: *const fn (*anyopaque, E) void,
    };
}
```

`ctx` carries your state. `call` is the function. This is how Zig expresses
"a function with a captured value" without a closure allocation.

## 4. Allocators and arenas

Zig does not hide allocation. Every builder takes an allocator.

```zig
const policy = failsafe.retrypolicy.Builder(i32).init(allocator).build();
defer policy.deinit(allocator);
```

An execution creates an arena. All snapshots, copies, and closure contexts come from
that arena. We destroy the arena when the execution ends. That is why you do not see
a `deinit` call for an `Execution`.

::: danger
Builders allocate policy state on the heap. Call `policy.deinit(allocator)` when you
no longer need it. Forgetting it leaks.
:::

## 5. `std.Io`, clocks, and futures

Zig 0.17 moved I/O into `std.Io`. We pass an `Io` value into `Runtime`.

```zig
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);
}
```

`Io` gives us clocks, sleeps, mutexes, conditions, and `async`. A `Clock` is our own
small interface on top of it. `RealClock` uses monotonic time. `ManualClock` advances
a number so tests finish instantly.

For async execution we call `io.async`. The result is a future:

```zig
var result = executor.getAsync(userFetch, .{});
const outcome = result.await();
```

## What to remember

- Types are built at compile time.
- Failures are values, not error unions.
- Policies are runtime values behind a vtable.
- The allocator is yours. The per-execution arena is ours.
- `std.Io` replaces goroutines, channels, and timers.

Now build something in [Getting started](/started).
