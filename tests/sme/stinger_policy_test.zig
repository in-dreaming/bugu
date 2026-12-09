const std = @import("std");
const p = @import("sme-stinger-policy");
const compiler = @import("sme-acoustic-policy-compiler");
const t = std.testing;
const id: p.Identity = .{ .context = 1, .asset_generation = 2, .transport_epoch = 3, .device_epoch = 4 };
fn request(frame: u64) p.Request {
    return .{ .identity = id, .position = .{ .accepted_control_frame = frame, .control_tick = 7, .input_order = 2 }, .request_id = 50, .stinger_id = 10 };
}
fn policy() !p.Policy {
    return (try compiler.compile(48000, .{}, .{})).stinger.value;
}
fn decide(value: p.Policy, frame: u64, active: []const p.Active, previous: ?p.Previous, ready: bool) !p.Decision {
    return p.decide(value, 8, request(frame), .{ .identity = id, .active = active, .previous = previous }, .{ .sync = value.sync, .frame = frame }, frame, ready);
}
test "TASK015 stinger immediate beat bar candidates preserve accepted identity without scheduling" {
    var value = try policy();
    for ([_]p.Sync{ .immediate, .next_beat, .next_bar }) |sync| {
        value.sync = sync;
        const result = try p.decide(value, 8, request(100), .{ .identity = id, .active = &.{} }, .{ .sync = sync, .frame = 101 }, 100, true);
        try t.expectEqual(@as(u64, 101), result.proposal.admit.frame);
        try t.expectEqualDeep(request(100), result.request);
    }
}
test "TASK015 stinger inclusive deadline and wrong or stale boundary" {
    const value = try policy();
    const snap: p.Snapshot = .{ .identity = id, .active = &.{} };
    _ = try p.decide(value, 8, request(10), snap, .{ .sync = .immediate, .frame = 24010 }, 10, true);
    const late = try p.decide(value, 8, request(10), snap, .{ .sync = .immediate, .frame = 24011 }, 10, true);
    try t.expectEqual(p.Reason.deadline, late.proposal.drop);
    try t.expectError(error.InvalidBoundary, p.decide(value, 8, request(10), snap, .{ .sync = .next_beat, .frame = 10 }, 10, true));
    try t.expectError(error.InvalidBoundary, p.decide(value, 8, request(10), snap, .{ .sync = .immediate, .frame = 10 }, 11, true));
    try t.expectError(error.Overflow, decide(value, std.math.maxInt(u64), &.{}, null, true));
}
test "TASK015 repeat boundary drop defer and exhausted deadline" {
    var value = try policy();
    const previous: p.Previous = .{ .request_id = 1, .accepted_frame = 100 };
    try t.expectEqual(p.Reason.repeat_window, (try decide(value, 4899, &.{}, previous, true)).proposal.drop);
    _ = (try decide(value, 4900, &.{}, previous, true)).proposal.admit;
    value.conflict = .@"defer";
    const delayed = (try decide(value, 200, &.{}, previous, true)).proposal.@"defer";
    try t.expectEqual(@as(u64, 4900), delayed.not_before);
    try t.expectEqual(@as(u64, 24200), delayed.deadline);
    value.deadline_frames = 10;
    try t.expectEqual(p.Reason.deadline, (try decide(value, 200, &.{}, previous, true)).proposal.drop);
    try t.expectError(error.InvalidOrder, decide(value, 99, &.{}, previous, true));
}
test "TASK015 replacement is deterministic protected aware and same-stinger constrained" {
    var value = try policy();
    value.conflict = .replace;
    value.priority = 9;
    const entries = [_]p.Active{
        .{ .request_id = 5, .stinger_id = 10, .accepted_frame = 100, .priority = 2, .protected = false },
        .{ .request_id = 3, .stinger_id = 10, .accepted_frame = 100, .priority = 2, .protected = false },
        .{ .request_id = 1, .stinger_id = 10, .accepted_frame = 90, .priority = 1, .protected = true },
        .{ .request_id = 2, .stinger_id = 99, .accepted_frame = 90, .priority = 0, .protected = false },
    };
    const result = try decide(value, 200, &entries, null, true);
    try t.expectEqual(@as(u64, 3), result.proposal.replace.victim_request_id);
    const reversed = [_]p.Active{ entries[3], entries[2], entries[1], entries[0] };
    try t.expectEqualDeep(result, try decide(value, 200, &reversed, null, true));
    value.priority = 0;
    try t.expectEqual(p.Reason.no_replaceable_victim, (try decide(value, 200, &entries, null, true)).proposal.drop);
}
test "TASK015 separate global capacity per-stinger and unready outcomes" {
    var value = try policy();
    const entry: p.Active = .{ .request_id = 1, .stinger_id = 99, .accepted_frame = 0, .priority = 0, .protected = false };
    const result = try p.decide(value, 1, request(10), .{ .identity = id, .active = &.{entry} }, .{ .sync = .immediate, .frame = 10 }, 10, true);
    try t.expectEqual(p.Reason.platform_limit, result.proposal.drop);
    try t.expectEqual(p.Reason.media_unready, (try decide(value, 10, &.{}, null, false)).proposal.drop);
    value.conflict = .@"defer";
    try t.expectEqual(p.Reason.media_unready, (try decide(value, 10, &.{}, null, false)).proposal.@"defer".reason);
    value.conflict = .replace;
    try t.expectEqual(p.Reason.media_unready, (try decide(value, 10, &.{entry}, .{ .request_id = 1, .accepted_frame = 0 }, false)).proposal.drop);
}
test "TASK015 bad capacities epochs duplicates and history rejected without repair" {
    var value = try policy();
    value.max_polyphony = 9;
    try t.expectError(error.InvalidPolicy, decide(value, 0, &.{}, null, true));
    value = try policy();
    var foreign = id;
    foreign.device_epoch += 1;
    try t.expectError(error.InvalidSnapshot, p.decide(value, 8, request(0), .{ .identity = foreign, .active = &.{} }, .{ .sync = .immediate, .frame = 0 }, 0, true));
    const entry: p.Active = .{ .request_id = 1, .stinger_id = 10, .accepted_frame = 0, .priority = 0, .protected = false };
    try t.expectError(error.InvalidSnapshot, decide(value, 0, &.{ entry, entry }, null, true));
    try t.expectError(error.InvalidOrder, decide(value, 0, &.{}, .{ .request_id = 50, .accepted_frame = 0 }, true));
}
