//! Retained-request consumer contract only; no schedule or PCM claim.
const std = @import("std");
const p = @import("sme-stinger-policy");
const t = std.testing;
const identity: p.Identity = .{ .context = 1, .asset_generation = 7, .transport_epoch = 2, .device_epoch = 3 };
const original: p.Request = .{ .identity = identity, .position = .{ .accepted_control_frame = 100, .control_tick = 5, .input_order = 2 }, .request_id = 10, .stinger_id = 42 };
fn policy() p.Policy {
    return .{ .max_polyphony = 1, .repeat_frames = 80, .deadline_frames = 400, .sync = .immediate, .conflict = .@"defer", .priority = 5, .protected = false, .duck_preset = null };
}
fn retry(frame: u64) p.Retry {
    return .{ .identity = identity, .position = .{ .accepted_control_frame = frame, .control_tick = 6, .input_order = 0 } };
}
fn candidate(frame: u64) p.BoundaryCandidate {
    return .{ .sync = .immediate, .frame = frame };
}

test "retained repeat deferral becomes eligible at the real boundary without restamping acceptance" {
    const snapshot: p.Snapshot = .{ .identity = identity, .active = &.{}, .previous = .{ .request_id = 9, .accepted_frame = 80 } };
    const first = try p.decide(policy(), 4, original, snapshot, candidate(100), 100, true);
    try t.expectEqual(.@"defer", std.meta.activeTag(first.proposal));
    try t.expectEqual(@as(u64, 160), first.proposal.@"defer".not_before);
    const still = try p.decideRetained(policy(), 4, original, snapshot, candidate(159), 159, true, retry(159));
    try t.expectEqual(.@"defer", std.meta.activeTag(still.proposal));
    const result = try p.decideRetained(policy(), 4, original, snapshot, candidate(160), 160, true, retry(160));
    try t.expectEqual(.admit, std.meta.activeTag(result.proposal));
    try t.expectEqualDeep(original, result.request);
    try t.expectEqual(@as(u64, 500), result.proposal.admit.deadline);
}

test "retained trigger can observe newer active requests while preserving deterministic victim identity" {
    var config = policy();
    config.conflict = .replace;
    const snapshot: p.Snapshot = .{ .identity = identity, .active = &.{
        .{ .request_id = 12, .stinger_id = 42, .accepted_frame = 120, .priority = 1, .protected = false },
        .{ .request_id = 11, .stinger_id = 42, .accepted_frame = 120, .priority = 1, .protected = false },
    } };
    try t.expectError(error.InvalidSnapshot, p.decide(config, 4, original, snapshot, candidate(180), 180, true));
    const result = try p.decideRetained(config, 4, original, snapshot, candidate(180), 180, true, retry(180));
    try t.expectEqual(.replace, std.meta.activeTag(result.proposal));
    try t.expectEqual(@as(u64, 11), result.proposal.replace.victim_request_id);
    try t.expectEqualDeep(original, result.request);
}

test "retained deadline is the original acceptance deadline across readiness retries" {
    const snapshot: p.Snapshot = .{ .identity = identity, .active = &.{} };
    const cold = try p.decideRetained(policy(), 4, original, snapshot, candidate(499), 499, false, retry(499));
    try t.expectEqual(.@"defer", std.meta.activeTag(cold.proposal));
    const at = try p.decideRetained(policy(), 4, original, snapshot, candidate(500), 500, true, retry(500));
    try t.expectEqual(.admit, std.meta.activeTag(at.proposal));
    const late = try p.decideRetained(policy(), 4, original, snapshot, candidate(501), 501, true, retry(501));
    try t.expectEqual(p.Reason.deadline, late.proposal.drop);
    try t.expectEqualDeep(original, late.request);
}

test "resume retry changes only the checked current transport and retains original request identity" {
    var current = retry(200);
    current.identity.transport_epoch = 4;
    const snapshot: p.Snapshot = .{ .identity = current.identity, .active = &.{} };
    const result = try p.decideRetained(policy(), 4, original, snapshot, candidate(200), 200, true, current);
    try t.expectEqualDeep(original, result.request);
    inline for (.{ "context", "asset_generation", "device_epoch" }) |field| {
        var invalid = current;
        @field(invalid.identity, field) += 1;
        try t.expectError(error.InvalidIdentity, p.decideRetained(policy(), 4, original, .{ .identity = invalid.identity, .active = &.{} }, candidate(200), 200, true, invalid));
    }
    current.identity.transport_epoch = 1;
    try t.expectError(error.InvalidIdentity, p.decideRetained(policy(), 4, original, snapshot, candidate(200), 200, true, current));
}

test "retained observations reject backwards future and duplicate-self facts" {
    const snapshot: p.Snapshot = .{ .identity = identity, .active = &.{} };
    var backwards = retry(100);
    backwards.position.control_tick = 5;
    backwards.position.input_order = 1;
    try t.expectError(error.InvalidOrder, p.decideRetained(policy(), 4, original, snapshot, candidate(100), 100, true, backwards));
    try t.expectError(error.InvalidBoundary, p.decideRetained(policy(), 4, original, snapshot, candidate(150), 150, true, retry(151)));
    const self_active: p.Snapshot = .{ .identity = identity, .active = &.{.{ .request_id = 10, .stinger_id = 42, .accepted_frame = 100, .priority = 1, .protected = false }} };
    try t.expectError(error.InvalidSnapshot, p.decideRetained(policy(), 4, original, self_active, candidate(200), 200, true, retry(200)));
    const future: p.Snapshot = .{ .identity = identity, .active = &.{.{ .request_id = 11, .stinger_id = 42, .accepted_frame = 201, .priority = 1, .protected = false }} };
    try t.expectError(error.InvalidSnapshot, p.decideRetained(policy(), 4, original, future, candidate(200), 200, true, retry(200)));
    const duplicate: p.Snapshot = .{ .identity = identity, .active = &.{}, .previous = .{ .request_id = 10, .accepted_frame = 100 } };
    try t.expectError(error.InvalidOrder, p.decideRetained(policy(), 4, original, duplicate, candidate(200), 200, true, retry(200)));
}
