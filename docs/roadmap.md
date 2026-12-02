# Roadmap

We build the port in slices. Each slice must compile and have tests before we start the
next one.

## Done

- Build files, module layout, MIT notice.
- Execution kernel: composition, listeners, sync and async, cancellation.
- Retry, fallback, timeout, breaker, bulkhead, rate limiter, budget, hedge, cache.
- Adaptive limiter and throttler.
- Priority levels, usage tracking, calibration, and prioritized adaptive policies.
- Child execution copies and condition-based wakeup.
- Parity tests and a cross-target compile check.

## Next

1. **Behavior checks.** Keep running the test suite as policies change.
2. **Richer HTTP integration.** Add server-side helpers or interceptors if a
   consuming service needs them. gRPC is not planned.

## Out of scope

The HTTP adapter uses `std.http.Client`. gRPC is out of scope for now. A service should
attach resilience at its own transport boundary.
