//! Shared result plumbing for the policy chain.
//! `PolicyResult` carries a value, optional failure, and success flags outward.

const std = @import("std");

/// Internal result flowing outward through the policy chain.
/// Mirrors common.PolicyResult from failsafe-go.
pub fn PolicyResult(comptime T: type) type {
    return struct {
        /// Value produced by the execution.
        value: T,
        /// Failure produced by the execution, if any.
        failure: ?Failure = null,
        /// Stop processing; no further retries are needed.
        done: bool = false,
        /// The current policy considered this a success.
        success: bool = false,
        /// Every policy in the chain considered this a success.
        success_all: bool = false,

        /// Returns a copy with `done` and `success` updated.
        pub fn withDone(self: PolicyResult(T), done: bool, success: bool) PolicyResult(T) {
            var result = self;
            result.done = done;
            result.success = success;
            result.success_all = success and self.success_all;
            return result;
        }

        /// Returns a copy marked as a failure, clearing success flags.
        pub fn withFailure(self: PolicyResult(T)) PolicyResult(T) {
            var result = self;
            result.success = false;
            result.success_all = false;
            return result;
        }
    };
}

const Failure = @import("failure.zig").Failure;

/// Returns a done `PolicyResult` whose failure carries `err`.
pub fn failureResult(comptime T: type, err: anyerror) PolicyResult(T) {
    return .{
        .value = std.mem.zeroes(T),
        .failure = .{ .code = err },
        .done = true,
    };
}
