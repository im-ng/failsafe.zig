# Testing

The suite lives in `src/tests.zig`. `zig build test` runs it. It covers composition,
result flags, cancellation, and every policy. The snippet in this page is an excerpt
from that test file.

```bash [shell]
zig build test
zig build test -Doptimize=ReleaseSafe
```

| Layer | Command | What it checks |
| ----- | ------- | -------------- |
| Unit | `zig build test` | All inline `test` blocks. |
| Release | `zig build test -Doptimize=ReleaseSafe` | The same tests with runtime safety on. |
| Cross target | `zig test -target x86_64-linux -OReleaseSafe -fno-emit-bin failsafe.zig` | Compiles for Linux without running. |
| Documentation examples | `zig build docs-examples` | Type-checks every Zig snippet used in the guides. |
| Local HTTP example | `cd examples && zig build 16-http-server` | Runs a local server and an HTTP retry chain offline. |
| Documentation links | `python3 scripts/check_docs.py` | Checks internal links and balanced code fences. |

## Continuous integration

Both `.github/workflows/ci.yml` and `.gitea/workflows/ci.yml` run the format check,
both test modes, the documentation examples, the cross-target compile, the link
audit, and the VitePress build. The job pins Zig 0.17.0.

## Deterministic time

`ManualClock` makes delays and windows instant:

```zig
var clock = failsafe.ManualClock{};
const runtime = failsafe.Runtime.init(
    std.Io.Threaded.global_single_threaded.io(),
    std.testing.allocator,
    clock.clock(),
    1,
);
```

`Runtime.rng` is seeded. Jitter and random delays stay the same on every run.

## Sync and async

We keep both execution modes under test. Most tests run sync. Dedicated async tests
cover futures, cancellation, and concurrent breaker access.

## What we verify

| Area | Examples |
| ---- | -------- |
| Composition | Order changes the outcome. |
| Retry | Backoff sequence, default `ExceededError`, abort, `HandleErrors`. |
| Fallback | Result replacement, `success_all` recovery, cancellation. |
| Timeout | Fast pass-through, slow-function interruption, retry-delay cancel. |
| Breaker | Open, block, half-open recovery, concurrent calls. |
| Bulkhead | Permit cap, rejection, queueing. |
| Rate limiter | Smooth and bursty reservation sequences. |
| Budget | Rate check against minimum concurrency. |
