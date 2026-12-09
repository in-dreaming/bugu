//! Bounded exit-Cue timing for an explicit opt-in authoring profile.
//! Pure arithmetic and identity qualification only: not policy, source or bank
//! authority. Legacy V1/V2/fixed-V3 code must not call this implicitly.
const std = @import("std");
pub const min_tick: u64 = 2880;
pub const max_tick: u64 = 4608;
pub const frames_per_tick: u64 = 25; // 48kHz * 60 / (120 BPM * 960 PPQ).
pub const default_tick: u64 = 3840;
pub const quantum: u64 = 256;
pub const max_render_frames: u64 = 1_048_576;
pub const max_states: usize = 8;
pub const max_hops: usize = 8;
pub const State = struct { state_id: u64, exit_tick: u64 };
pub const Window = struct { at_frame: u64, deadline_frame: u64 };
pub const Schedule = struct {
    transitions: [max_hops]Window = @splat(.{ .at_frame = 0, .deadline_frame = 0 }),
    count: usize = 0,
    stop: Window,
};
pub fn exitFrame(tick: u64) !u64 {
    if (tick < min_tick or tick > max_tick) return error.ExitCueTickOutOfRange;
    return tick * frames_per_tick;
}
/// UI proposal only. The caller must show the proposed tick/frame and require
/// an explicit edit action. No clamping: selections outside the range fail.
/// Nearest tick; a 25-frame tick has no integer-frame tie.
pub fn proposeTick(frame: u64) !u64 {
    if (frame > max_tick * frames_per_tick + frames_per_tick / 2) return error.ExitCueTickOutOfRange;
    const tick = (frame + frames_per_tick / 2) / frames_per_tick;
    _ = try exitFrame(tick);
    return tick;
}
pub fn validate(states: []const State) !void {
    if (states.len < 2 or states.len > max_states) return error.InvalidCueStateCount;
    for (states, 0..) |state, i| {
        if (state.state_id == 0) return error.ZeroCueStateId;
        _ = try exitFrame(state.exit_tick);
        for (states[0..i]) |prior| if (prior.state_id == state.state_id) return error.DuplicateCueStateId;
    }
}
pub fn stateExit(states: []const State, id: u64) !u64 {
    try validate(states);
    for (states) |state| if (state.state_id == id) return exitFrame(state.exit_tick);
    return error.UnknownCueState;
}
/// Graph/route validity is independently checked by the caller. This checks all
/// timing identities and arithmetic, including repeated states. The first-state
/// start request remains at0/deadline16384. Requests occur about49152 frames
/// after each state's predicted entry, safely before the minimum72000 exit.
/// Actions stay quantum-aligned; musical transition onsets need not be.
pub fn schedule(states: []const State, route: []const u64) !Schedule {
    try validate(states);
    if (route.len == 0 or route.len > max_hops + 1) return error.InvalidCueRoute;
    for (route) |id| _ = try stateExit(states, id);
    var cumulative: u64 = 0;
    var result: Schedule = .{ .count = route.len - 1, .stop = undefined };
    for (route[0 .. route.len - 1], 0..) |id, i| {
        const at = (cumulative / quantum) * quantum + 49_152;
        result.transitions[i] = .{ .at_frame = at, .deadline_frame = at + 120_064 };
        cumulative += try stateExit(states, id);
    }
    const stop = (cumulative / quantum) * quantum + 51_200;
    result.stop = .{ .at_frame = stop, .deadline_frame = stop + 50_944 };
    if (result.stop.deadline_frame > max_render_frames) return error.CueRenderBudgetExceeded;
    return result;
}

test "exit Cue ticks and source sample proposals are exact and bounded" {
    const t = std.testing;
    try t.expectEqual(@as(u64, 96000), try exitFrame(3840));
    try t.expectEqual(@as(u64, 3840), try proposeTick(96012));
    try t.expectEqual(@as(u64, 3841), try proposeTick(96013));
    try t.expectError(error.ExitCueTickOutOfRange, proposeTick(std.math.maxInt(u64)));
    try t.expectError(error.ExitCueTickOutOfRange, exitFrame(2879));
    try t.expectError(error.ExitCueTickOutOfRange, exitFrame(4609));
    try t.expectError(error.ExitCueTickOutOfRange, proposeTick(0));
}
test "default timing schedule exactly retains legacy program frame windows" {
    const t = std.testing;
    const s = try schedule(&.{ .{ .state_id = 1, .exit_tick = 3840 }, .{ .state_id = 2, .exit_tick = 3840 } }, &.{ 1, 2, 1 });
    try t.expectEqual(@as(u64, 49152), s.transitions[0].at_frame);
    try t.expectEqual(@as(u64, 145152), s.transitions[1].at_frame);
    try t.expectEqual(@as(u64, 243200), s.stop.at_frame);
    try t.expectEqual(@as(u64, 294144), s.stop.deadline_frame);
}
test "heterogeneous non-quantized exits accumulate before action quantization" {
    const t = std.testing;
    const s = try schedule(&.{ .{ .state_id = 1, .exit_tick = 3001 }, .{ .state_id = 2, .exit_tick = 4003 } }, &.{ 1, 2, 1 });
    try t.expectEqual(@as(u64, (75025 / 256) * 256 + 49152), s.transitions[1].at_frame);
    try t.expectEqual(@as(u64, ((75025 + 100075) / 256) * 256 + 51200), s.stop.at_frame);
}
test "maximum route remains inside unchanged render budget and rejects identities" {
    const t = std.testing;
    const states = [_]State{ .{ .state_id = 1, .exit_tick = max_tick }, .{ .state_id = 2, .exit_tick = max_tick } };
    const s = try schedule(&states, &.{ 1, 2, 1, 2, 1, 2, 1, 2, 1 });
    try t.expectEqual(@as(u64, 1_023_744), s.stop.deadline_frame);
    try t.expectError(error.UnknownCueState, schedule(&states, &.{ 1, 3 }));
    try t.expectError(error.InvalidCueRoute, schedule(&states, &.{}));
    try t.expectError(error.InvalidCueRoute, schedule(&states, &.{ 1, 2, 1, 2, 1, 2, 1, 2, 1, 2 }));
    try t.expectError(error.DuplicateCueStateId, validate(&.{ states[0], states[0] }));
}
