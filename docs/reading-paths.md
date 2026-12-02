# How to read these guides

Pick the path that matches your week, not the order of the files.

## The beginner path

You are learning Zig and resilience together.

1. Read the [Zig primer](/zig-primer). Stop when `Outcome(T)`, the arena, and
   `std.Io` feel familiar.
2. Read [Getting started](/started) with the editor open. Type the example.
3. Read [Architecture](/architecture) once. Draw the chain on paper.
4. Read [Recipes](/recipes) and copy the first two.
5. Read [Testing](/testing) before you change any defaults.

Do not read the adaptive policies yet. They need the kernel vocabulary.

## The intermediate path

You know Zig and you know what a circuit breaker does.

1. Skim the [Zig primer](/zig-primer) for the `Failure` model only.
2. Read [Architecture](/architecture), then [Cancellation and time](/cancellation-and-time).
3. Jump to [Policies](/policies) for the knobs you need.
4. Read [Recipes](/recipes) for composition order and HTTP usage.
5. Use [Troubleshooting](/troubleshooting) when a test surprises you.

## The ship-this-week path

You have a deadline and one specific problem.

1. Find your case in [Recipes](/recipes).
2. Copy the recipe and change the result type.
3. Read the matching section in [Policies](/policies) to pick numbers.
4. Read [Troubleshooting](/troubleshooting) before you ship.

Come back to [Architecture](/architecture) after the deadline. It will explain the
behavior you observed.

## Prerequisites

- Basic Zig: structs, error unions, function pointers.
- Comfort with the idea that a network call can fail twice and then work.
- A terminal and Zig 0.17.0. The [Getting started](/started) page checks the version.

A note on versions: this guide pins Zig 0.17.0. The `std.Io` API changed in 0.17. If
you use a newer Zig, check `UPSTREAM.md` and the changelog before you trust an
example.
