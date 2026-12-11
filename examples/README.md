### failsafe.zig examples

All examples are standalone Zig 0.17 programs in one package. From this directory,
run `zig build <name>` to build and execute one. The package takes `failsafe` as a
path dependency on `../.`, so the examples stay outside the root build module.

| Name | Source | What it demonstrates |
| ---- | ------ | -------------------- |
| `01-basic` | [`01-basic/main.zig`](./01-basic/main.zig) | Composition: fallback outside retry. |
| `02-retry-backoff` | [`02-retry-backoff/main.zig`](./02-retry-backoff/main.zig) | Backoff, jitter, and recovered value. |
| `03-retry-fallback` | [`03-retry-fallback/main.zig`](./03-retry-fallback/main.zig) | Fallback answers after retries fail. |
| `04-timeout` | [`04-timeout/main.zig`](./04-timeout/main.zig) | Deadline cancels a slow call. |
| `05-breaker-bulkhead` | [`05-breaker-bulkhead/main.zig`](./05-breaker-bulkhead/main.zig) | Breaker trips; bulkhead caps concurrency. |
| `06-rate-limiter` | [`06-rate-limiter/main.zig`](./06-rate-limiter/main.zig) | Smooth rate limiting. |
| `07-cache-retry` | [`07-cache-retry/main.zig`](./07-cache-retry/main.zig) | A cache hit skips the retry chain. |
| `08-budget` | [`08-budget/main.zig`](./08-budget/main.zig) | Budget caps the share of retrying executions. |
| `09-hedge` | [`09-hedge/main.zig`](./09-hedge/main.zig) | Hedge wins before the slow attempt. |
| `10-adaptive-throttler` | [`10-adaptive-throttler/main.zig`](./10-adaptive-throttler/main.zig) | Rejection rate follows observed failures. |
| `11-adaptive-limiter` | [`11-adaptive-limiter/main.zig`](./11-adaptive-limiter/main.zig) | Concurrency follows observed latency. |
| `12-priority` | [`12-priority/main.zig`](./12-priority/main.zig) | Level threshold from registered statistics. |
| `13-async` | [`13-async/main.zig`](./13-async/main.zig) | Eight overlapping async calls. |
| `14-http-retry` | [`14-http-retry/main.zig`](./14-http-retry/main.zig) | Offline HTTP retry with Retry-After. |
| `15-http` | [`15-http/main.zig`](./15-http/main.zig) | Live HTTP endpoint (needs network). |
| `16-http-server` | [`16-http-server/main.zig`](./16-http-server/main.zig) | Local server with 503, 503, 200. |
| `17-config` | [`17-config/main.zig`](./17-config/main.zig) | Chain from JSON plus `FAILSAFE_*` overrides. |

```bash
cd examples
zig build 01-basic
./zig-out/bin/01-basic
```

Arguments after `--` reach the program, for example
`zig build 17-config -- policies.json`. From the repository root, point
`--build-file` at this package: `zig build --build-file examples/build.zig 01-basic`.

Every example uses the Zig 0.17 entry point:

```zig
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    // ...
}
```

Run `zig build test` here to exercise the public API through this package.
`docs_examples.zig` stays at this level; the root build uses it for
`zig build docs-examples` to compile-check the snippets in `docs/`.
