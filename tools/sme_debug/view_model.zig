//! Read-only view values from existing typed facts. No controls, runtime reads,
//! alternative scheduler, synthetic meters or determinism-success verdicts.
const std = @import("std");
const music = @import("music");
pub const protocol = @import("protocol.zig");
const trace = protocol.trace;
const s = trace.schema;

pub const RecordingState = enum { empty, inspected, rejected };
pub const Issue = enum { incomplete, truncated_or_invalid_length, malformed, incompatible, capacity, allocation };
/// Inspection cannot establish determinism. This type intentionally has no
/// passed/equal case; actual fresh-runtime recomputation remains a later gate.
pub const RecomputeState = enum { unavailable, not_run, incomplete };

/// The row index is an inspector ordinal, NOT a scheduler sequence. Preserve
/// exact accepted frame/tick/order and payload, including worker readiness and
/// renderer-admission facts. Recorded readiness.expected remains an expectation.
pub const InputRow = struct {
    ordinal: usize,
    fact: trace.Input,

    pub fn tag(self: InputRow) s.InputTag {
        return std.meta.activeTag(self.fact.payload);
    }
};
/// Preserve the whole union. In particular planned_frame and executed_frame
/// are never collapsed; BusEvent is execution output, not a bus-meter snapshot.
pub const ScheduleRow = struct {
    ordinal: usize,
    fact: trace.ScheduleEntry,

    pub fn tag(self: ScheduleRow) s.ScheduleEntryTag {
        return std.meta.activeTag(self.fact);
    }
};

pub const RecordingModel = struct {
    owned: ?protocol.Recording = null,
    state: RecordingState = .empty,
    issue: ?Issue = null,

    pub fn deinit(self: *RecordingModel) void {
        if (self.owned) |*recording| recording.deinit();
        self.* = .{};
    }

    /// A failed replacement clears old rows, so a rejected new source cannot
    /// accidentally appear to have the previous source's successful inspection.
    pub fn open(self: *RecordingModel, allocator: std.mem.Allocator, inputs: []const u8, schedule: []const u8, limits: protocol.Limits) !void {
        self.deinit();
        self.owned = protocol.Recording.open(allocator, inputs, schedule, limits) catch |err| {
            self.state = .rejected;
            self.issue = classify(err);
            return err;
        };
        self.state = .inspected;
    }

    pub fn recomputeState(self: *const RecordingModel) RecomputeState {
        if (self.issue == .incomplete or self.issue == .truncated_or_invalid_length) return .incomplete;
        return if (self.state == .inspected) .not_run else .unavailable;
    }

    pub fn inputCount(self: *const RecordingModel) usize {
        if (self.owned) |*recording| return recording.inputCount();
        return 0;
    }

    pub fn scheduleCount(self: *const RecordingModel) usize {
        if (self.owned) |*recording| return recording.scheduleCount();
        return 0;
    }

    pub fn inputAt(self: *const RecordingModel, index: usize) ?InputRow {
        const recording = if (self.owned) |*value| value else return null;
        return .{ .ordinal = index, .fact = recording.inputAt(index) orelse return null };
    }

    pub fn scheduleAt(self: *const RecordingModel, index: usize) ?ScheduleRow {
        const recording = if (self.owned) |*value| value else return null;
        return .{ .ordinal = index, .fact = recording.scheduleAt(index) orelse return null };
    }
};

fn classify(err: anyerror) Issue {
    return switch (err) {
        error.IncompleteTrace, error.Truncated => .incomplete,
        error.InvalidLength => .truncated_or_invalid_length,
        error.UnknownVersion, error.InvalidHeader => .incompatible,
        error.MessageTooLarge, error.RetainedLimitExceeded, error.RecordLimitExceeded, error.InvalidCapacity => .capacity,
        error.OutOfMemory => .allocation,
        else => .malformed,
    };
}

pub const StatusUpdate = enum { initial, unchanged, advanced };
/// A caller supplies the existing safe by-value StatusV1, after acquisition on
/// its permitted owner. This model does not acquire snapshots or subscribe.
/// Scope is one runtime lifetime; a new runtime needs a new StatusModel.
pub const StatusModel = struct {
    latest: ?music.MusicRuntimeStatusV1 = null,
    skipped_publications: u64 = 0,
    saw_incomplete: bool = false,
    saw_dropped_observations: bool = false,

    pub fn accept(self: *StatusModel, value: music.MusicRuntimeStatusV1) !StatusUpdate {
        if (value.version != 1) return error.SnapshotVersionMismatch;
        if (value.context == 0) return error.InvalidStatus;
        if (value.bank) |bank| {
            if (bank.context != value.context or bank.asset_generation == 0 or !bank.handle.isValid()) return error.InvalidStatus;
        }
        var update: StatusUpdate = .initial;
        var skipped: u64 = 0;
        if (self.latest) |previous| {
            if (previous.context != value.context or previous.kind != value.kind) return error.WrongContext;
            if (value.observation_sequence < previous.observation_sequence or
                value.render_frame < previous.render_frame or
                value.dropped_observations < previous.dropped_observations)
                return error.InvalidOrder;
            if (value.observation_sequence == previous.observation_sequence) {
                if (!std.meta.eql(previous, value)) return error.ConflictingObservation;
                return .unchanged;
            }
            // A slow reader may intentionally skip latest-value publications.
            // This is NOT proof that canonical trace records were dropped.
            skipped = value.observation_sequence - previous.observation_sequence - 1;
            update = .advanced;
        }
        self.latest = value;
        self.skipped_publications +|= skipped;
        self.saw_incomplete = self.saw_incomplete or !value.complete;
        self.saw_dropped_observations = self.saw_dropped_observations or value.dropped_observations != 0;
        return update;
    }
};

/// Actual live owned-copy receiver; opt-in host bridge is separate from offline
/// RecordingModel and never implies a network endpoint or GPU acceptance.
pub const LiveModel = @import("live_model.zig").LiveModel;

/// Length-delimited local-provider receiver; no connection is opened by it.
pub const WireReceiver = @import("wire_receiver.zig").Receiver;
pub const WireReceiverState = @import("wire_receiver.zig").State;

/// Read-only saved scene artifacts. Separate from trace, replay and live models.
pub const scene = @import("sme-scene-artifact");
pub const SceneRunModel = scene.Model;
