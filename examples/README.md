# Examples

Each example imports the module name `failsafe`. Run them through `build.zig`,
which declares that module. Plain `zig run http.zig` does not work because no module
named `failsafe` exists in that invocation.

From the repository root:

```bash
zig build example              # composition example
zig build example-http         # HTTP retry example
zig build example-http-server  # offline HTTP retry against a local server
zig build example-config       # JSON config example
zig build docs-examples        # compile-check every Zig snippet in the guides

# One runnable example per recipe in docs/recipes.md:
zig build example-retry-backoff     # retry with backoff and jitter
zig build example-retry-fallback    # fallback answers after retries fail
zig build example-timeout           # deadline cancels a slow call
zig build example-breaker-bulkhead  # breaker trips, bulkhead caps concurrency
zig build example-cache-retry       # cache hit skips the retry chain
zig build example-http-retry        # offline HTTP retry with Retry-After
zig build example-hedge             # hedge wins before the slow attempt
zig build example-async             # eight overlapping async calls
```

If you want a direct compiler invocation, declare the module explicitly:

```bash
zig build-exe -Odebug \
  --dep failsafe \
  -Mroot=examples/http.zig \
  -Mfailsafe=failsafe.zig \
  -femit-bin=/tmp/failsafe_http_example

/tmp/failsafe_http_example
```

All examples use the Zig 0.17 entry point:

```zig
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    // ...
}
```
