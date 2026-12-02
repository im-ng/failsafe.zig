//! Domain-level failures and success outcomes.
//! Failures carry a code, optional cause chain, type tag, and detail pointer,
//! providing the equivalent of Go's errors.Is/errors.As.

const std = @import("std");

/// Domain-level failure. Unlike a Zig error set it can carry a cause chain and
/// a typed detail payload, which is what Go's errors.Is/errors.As provide.
pub const Failure = struct {
    /// Primary error code of the failure.
    code: anyerror,
    /// Underlying failure in the cause chain.
    cause: ?*const Failure = null,
    /// Opaque type token used by `isType` (analogue of errors.As).
    tag: ?*const anyopaque = null,
    /// Opaque payload; cast back using the tag.
    detail: ?*const anyopaque = null,

    /// Returns a failure with only `code` set.
    pub fn simple(code: anyerror) Failure {
        return .{ .code = code };
    }

    /// Returns whether this failure or any cause has code `target`.
    pub fn is(self: Failure, target: anyerror) bool {
        var copy = self;
        var current: ?*const Failure = &copy;
        while (current) |f| {
            if (f.code == target) return true;
            current = f.cause;
        }
        return false;
    }

    /// Returns whether this failure or any cause carries type tag `target`.
    pub fn isType(self: Failure, target: *const anyopaque) bool {
        var copy = self;
        var current: ?*const Failure = &copy;
        while (current) |f| {
            if (f.tag) |tag| {
                if (tag == target) return true;
            }
            current = f.cause;
        }
        return false;
    }
};

/// Result of an operation: either a value of `T` or a `Failure`.
pub fn Outcome(comptime T: type) type {
    return union(enum) {
        /// Successful value.
        ok: T,
        /// Failure describing why the operation did not succeed.
        fail: Failure,
    };
}

/// Returns a successful `Outcome` carrying `value`.
pub fn success(comptime T: type, value: T) Outcome(T) {
    return .{ .ok = value };
}

/// Returns a failed `Outcome` carrying `err`.
pub fn failure(comptime T: type, err: anyerror) Outcome(T) {
    return .{ .fail = .{ .code = err } };
}

/// Returns a zero-initialized value of `T`.
pub fn zero(comptime T: type) T {
    return std.mem.zeroes(T);
}
