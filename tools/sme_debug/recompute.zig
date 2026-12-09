//! TASK017 compatibility-preview recomputation only, not general live replay.
//! Input records drive the existing owner replayUpdate; expected schedule bytes
//! are compared after fresh execution, never injected as engine commands.
const std = @import("std");
const preview = @import("sme-author-preview");
pub const Outcome = preview.RecomputeOutcome;
pub const Failure = preview.Failure;
pub const max_frames = preview.max_frames;
pub const quantum_frames = preview.quantum_frames;
pub fn run(allocator: std.mem.Allocator, compiled_bank: []const u8, frame_count: u32, input_bytes: []const u8, schedule_bytes: []const u8, failure: *Failure) !Outcome {
    return preview.recompute(allocator, compiled_bank, frame_count, input_bytes, schedule_bytes, failure);
}

/// Unique value owner, matching offline_preview's guarded teardown contract.
/// Do not copy after use. This object owns Failure's retained Session, not the
/// caller's bank/input/schedule buffers. Keep all three buffers and allocator
/// alive until cleanupPending()==false. Run explicitly outside UI frame work.
pub const Runner = struct {
    allocator: std.mem.Allocator,
    failure: Failure = .{},
    outcome: ?Outcome = null,
    last_error: ?anyerror = null,

    pub fn init(allocator: std.mem.Allocator) Runner {
        return .{ .allocator = allocator };
    }
    pub fn cleanupPending(self: *const Runner) bool {
        return self.failure.retained_session != null;
    }
    /// One synchronous attempt, never automatic scheduling or a background job.
    /// A failed replacement clears a previous success before calling execution.
    pub fn run(self: *Runner, compiled_bank: []const u8, frame_count: u32, input_bytes: []const u8, schedule_bytes: []const u8) !void {
        if (self.cleanupPending()) return error.RecomputeCleanupPending;
        self.outcome = null;
        self.last_error = null;
        self.outcome = preview.recompute(self.allocator, compiled_bank, frame_count, input_bytes, schedule_bytes, &self.failure) catch |err| {
            self.last_error = err;
            return err;
        };
    }
    /// Exactly one original bounded cleanup attempt (Session.close: at most8
    /// real drain iterations). Failure preserves the retained Session for later
    /// retry; success never turns the failed recomputation into a verified one.
    pub fn retryCleanup(self: *Runner) !preview.ShutdownReport {
        return self.failure.retryCleanup();
    }
    /// No bytes are freed or state discarded while a real Session remains live.
    /// Caller may free its backing buffers/heap-allocated Runner only on success.
    pub fn deinit(self: *Runner) !void {
        if (self.cleanupPending()) return error.RecomputeCleanupPending;
        self.* = undefined;
    }
};
