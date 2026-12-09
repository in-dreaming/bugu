const std = @import("std");
const voice = @import("sme-virtual-voice");
const t = std.testing;
test "occupied virtual capacity is global while plan counts remain scope local" {
    var p = voice.releaseProfile();
    p.max_real_voices = 2;
    p.max_stingers = 1;
    p.max_virtual_voices = 2;
    const candidates = [_]voice.Candidate{
        .{ .authored = .{ .layer_id = 1, .protection = .base }, .instance_id = 8, .state = .real, .audibility_q24 = voice.amplitude_one, .required = true },
        .{ .authored = .{ .layer_id = 2 }, .instance_id = 8, .state = .real, .audibility_q24 = 0 },
        .{ .authored = .{ .layer_id = 3 }, .instance_id = 8, .state = .real, .audibility_q24 = 0 },
    };
    const plan = try voice.planWithOccupancy(p, 4800, &candidates, 1, 1);
    try t.expectEqual(@as(u16, 1), plan.real);
    try t.expectEqual(@as(u16, 1), plan.virtual);
    try t.expectEqual(voice.State.virtual, plan.decisions[1].to);
    try t.expectEqual(voice.State.stolen, plan.decisions[2].to);
    try t.expectEqual(@as(u32, 3), plan.decisions[2].required);
    try t.expectEqual(@as(u32, 2), plan.decisions[2].available);
    try t.expectError(error.VoiceBudgetExceeded, voice.planWithOccupancy(p, 4800, &candidates, 1, 3));
}
test "legacy planner output is unchanged with zero foreign virtual reservation" {
    const p = voice.releaseProfile();
    const candidates = [_]voice.Candidate{
        .{ .authored = .{ .layer_id = 1 }, .state = .real, .audibility_q24 = 0 },
        .{ .authored = .{ .layer_id = 2, .priority = 4 }, .state = .virtual, .audibility_q24 = voice.amplitude_one },
    };
    const old = try voice.plan(p, 4800, &candidates, 2);
    const explicit = try voice.planWithOccupancy(p, 4800, &candidates, 2, 0);
    try t.expectEqual(old.count, explicit.count);
    try t.expectEqual(old.real, explicit.real);
    try t.expectEqual(old.virtual, explicit.virtual);
    try t.expectEqualDeep(old.failure, explicit.failure);
    try t.expectEqualDeep(old.decisions[0..old.count], explicit.decisions[0..explicit.count]);
    // An explicit expected vector guards against both entry points changing.
    try t.expectEqual(@as(usize, 2), old.count);
    try t.expectEqual(@as(u16, 1), old.real);
    try t.expectEqual(@as(u16, 1), old.virtual);
    try t.expectEqual(@as(u64, 2), old.decisions[0].layer_id);
    try t.expectEqual(voice.State.real, old.decisions[0].to);
    try t.expectEqual(@as(u64, 1), old.decisions[1].layer_id);
    try t.expectEqual(voice.State.virtual, old.decisions[1].to);
}
