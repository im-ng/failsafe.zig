//! failsafe.zig public API.
//! Resilience patterns for Zig: wrap a function in policies and let the
//! executor decide what happens after a failure.
//! This is the module root; it re-exports the public surface of every module.

/// Domain-level failures, outcomes, and result helpers.
pub const failure = @import("src/failure.zig");
/// A domain failure with a code, cause chain, type tag, and detail payload.
pub const Failure = failure.Failure;
/// Result of a user function: either a value (`ok`) or a `Failure` (`fail`).
pub const Outcome = failure.Outcome;
/// Builds a successful `Outcome` carrying `value`.
pub const success = failure.success;
/// Builds a failed `Outcome` carrying an error code.
pub const failureOf = failure.failure;

/// Time interface and concrete clocks used by executions.
pub const runtime = @import("src/runtime.zig");
/// Environment (I/O, allocator, clock, RNG) shared with every execution.
pub const Runtime = runtime.Runtime;
/// Pluggable clock interface with `now` and `sleep`.
pub const Clock = runtime.Clock;
/// Wall-clock backed by `std.Io`'s monotonic (`awake`) clock.
pub const RealClock = runtime.RealClock;
/// Virtual clock whose `sleep` advances time without blocking.
pub const ManualClock = runtime.ManualClock;

/// Small shared result type used inside the policy chain.
pub const common = @import("src/common.zig");
/// Internal result flowing outward through the policy chain.
pub const PolicyResult = common.PolicyResult;

/// One execution attempt and its cancellation/state helpers.
pub const execution = @import("src/execution.zig");
/// One execution attempt; copies share counters but own cancellation state.
pub const Execution = execution.Execution;

/// Policy interface, listeners, and execution events.
pub const policy = @import("src/policy.zig");
/// A resilience policy that can be composed into an executor.
pub const Policy = policy.Policy;
/// A configured policy bound to an allocator, ready to wrap the next policy.
pub const PolicyExecutor = policy.PolicyExecutor;
/// Classifies failures and decides whether the next attempt should be aborted.
pub const FailurePolicy = policy.FailurePolicy;
/// Context passed to abort decision functions.
pub const AbortPolicy = policy.AbortPolicy;
/// Event emitted to listeners when a policy runs.
pub const ExecutionEvent = policy.ExecutionEvent;
/// Event emitted to listeners when an execution finishes.
pub const ExecutionDoneEvent = policy.ExecutionDoneEvent;

/// Executor: composes policies and runs user tasks sync or async.
pub const executor = @import("src/executor.zig");
/// Runs a user task through a chain of policies.
pub const Executor = executor.Executor;
/// Handle for an in-flight async execution (`await`, `cancel`, `isDone`).
pub const ExecutionResult = executor.ExecutionResult;

/// Atomic retry and hedge accounting shared across attempts.
pub const budget = @import("src/budget.zig");

/// Policy chains loaded from JSON with `FAILSAFE_*` environment overrides.
pub const config = @import("src/config.zig");

/// Retry policy: backoff, jitter, abort conditions, and duration limits.
pub const retrypolicy = @import("src/retrypolicy.zig");
/// Fallback policy: static results, static errors, or fallback functions.
pub const fallback = @import("src/fallback.zig");
/// Timeout policy: races a task against a deadline and cancels it.
pub const timeout = @import("src/timeout.zig");
/// Circuit breaker: closed, open, and half-open states with failure stats.
pub const circuitbreaker = @import("src/circuitbreaker.zig");
/// Bulkhead: limits concurrent executions with a FIFO permit queue.
pub const bulkhead = @import("src/bulkhead.zig");
/// Rate limiter: smooth and bursty permit-based rate control.
pub const ratelimiter = @import("src/ratelimiter.zig");
/// Hedge policy: runs parallel attempts and cancels losing peers.
pub const hedgepolicy = @import("src/hedgepolicy.zig");
/// Cache policy: caches results by string key with conditions and listeners.
pub const cachepolicy = @import("src/cachepolicy.zig");
/// Adaptive throttler: rejects requests based on observed rejection rate.
pub const adaptivethrottler = @import("src/adaptivethrottler.zig");
/// Adaptive limiter: adjusts concurrency limits from observed RTTs.
pub const adaptivelimiter = @import("src/adaptivelimiter.zig");
/// Priority policy: level bands, trackers, and calibration.
pub const priority = @import("src/priority.zig");
/// HTTP adapter around `std.http.Client` with retry and `Retry-After`.
pub const failsafehttp = @import("src/failsafehttp.zig");

test {
    _ = @import("src/tests.zig");
}
