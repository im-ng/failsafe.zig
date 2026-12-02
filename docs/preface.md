# Preface

This guide is about a small library for a practical problem. Calls fail. We want our
Zig programs to handle that without scattering retry loops, timers, and counters
through every service.

`failsafe.zig` gives us one place to describe what should happen after a failure. The
descriptions are values we can pass around, test, and compose. The runtime cost is a
few function pointers and an arena per call.

## What you will be able to do

By the end of this guide you can:

- wrap a Zig function with retry, fallback, timeout, breaker, bulkhead, rate
  limiting, hedge, cache, and adaptive policies;
- explain how policies compose and why order changes the result;
- use a fake clock to test a 30-second backoff in milliseconds;
- run work synchronously or with `std.Io.async` and cancel it safely;
- attach the patterns to `std.http.Client`;
- defend the design in a review: error model, cancellation, memory ownership, and
  the rules that govern each result flag.

## What this guide is not

It is not a Zig language manual. The [Zig primer](/zig-primer) covers only the
constructs this library uses. When Zig does something clever, we explain enough to
unblock you and point at the pinned standard library.

It is not a service framework. There is no config file to learn and no router to
register. You call the library from code you already own.

It does not promise that a slow dependency becomes fast. The policies make failures
cheaper and more predictable. They do not remove the failure.

## The environment this guide was written against

- Zig **0.17.0**
- no runtime dependencies outside the Zig standard library
- a pinned source revision recorded in `UPSTREAM.md`

Version drift matters. Zig 0.17 introduced the current `std.Io` API. Older versions
will not compile this code.

## How the parts fit

The guides follow the path a service actually takes:

1. [Introduction](/introduction) explains the problem and the core model.
2. [Zig primer](/zig-primer) gives you the vocabulary.
3. [Getting started](/started) builds a first executor.
4. [Architecture](/architecture) opens the kernel.
5. [Semantics reference](/semantics) states the exact rules the kernel follows.
6. [Failure paths](/failure-paths) walks three failures in detail.
7. [Policies](/policies) is the configuration reference.
8. [Recipes](/recipes) shows complete, copyable setups.
9. [Cancellation and time](/cancellation-and-time) explains the hard part.
10. [Testing](/testing) and [Troubleshooting](/troubleshooting) keep you out of trouble.
11. [Implementation status](/parity) and [Roadmap](/roadmap) close the loop.

Pick the path that matches your week. The [reading paths](/reading-paths) page spells
out three of them.
