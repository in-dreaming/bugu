//! Integration identity guard: branch-local additions must not renumber existing payloads.
const std = @import("std");
const rt = @import("bugu_audio").runtime;
test "production payload identities preserve voice pause gain and appended graph operations" {
    const Tag = std.meta.Tag(rt.ScheduledPayload);
    inline for (.{ "play", "update", "stop", "bus", "group_start", "group_seek", "group_loop", "group_gain", "group_stop", "group_layer", "group_pause", "group_layer_gain", "graph_install", "graph_retire", "graph_targets", "group_bus_route" }, 0..) |name, index| {
        try std.testing.expectEqual(index, @as(usize, @intFromEnum(@field(Tag, name))));
    }
}
const channels = @import("sme-channels");
const voice = @import("sme-virtual-voice");
const sched = @import("sme-scheduler");
fn execute(control: *rt.ControlRuntime, renderer: *rt.RuntimeRenderer, id: u64, epoch: u64, payload: rt.ScheduledPayload, expected: sched.trace.Reason) ![64]f32 {
    const frame = if (renderer.renderFrame() == 0) 0 else try control.earliestPlanFrame();
    const command: rt.ScheduledCommand = .{ .identity = .{ .command_id = id, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(epoch), .plan_id = @enumFromInt(id), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) }, .phase_order = 0, .execute_frame = frame, .group_id = id }, .payload = payload };
    const handle = try control.prepareSchedule(frame, frame + 64, &.{command});
    try control.submitSchedule(handle);
    _ = try control.controlTick(rt.max_control_drain);
    // Follow-on publication must respect the production planning lead. Render
    // that gap normally; do not weaken scheduler admission for this fixture.
    var gap: [64]f32 = undefined;
    while (renderer.renderFrame() < frame) {
        const count: u32 = @intCast(@min(gap.len, frame - renderer.renderFrame()));
        renderer.render(gap[0..count], count, 1);
    }
    var pcm: [64]f32 = undefined;
    renderer.render(&pcm, 64, 1);
    const result = (try control.scheduleResult(handle)).?;
    try std.testing.expectEqual(expected, result.receipts[0].reason);
    try control.releaseSchedule(handle);
    _ = try control.controlTick(rt.max_control_drain);
    return pcm;
}
fn expectSound(pcm: []const f32, audible: bool) !void {
    var peak: f32 = 0;
    for (pcm) |sample| peak = @max(peak, @abs(sample));
    if (audible) try std.testing.expect(peak > 0.1) else try std.testing.expectEqual(@as(f32, 0), peak);
}
test "merged group-only and public transport pause retain mutation and epoch semantics" {
    const allocator = std.testing.allocator;
    const control = try rt.ControlRuntime.create(allocator);
    defer allocator.destroy(control);
    try control.admitVoiceCapacity(voice.releasePlatform(), voice.releaseProfile());
    var owner = try rt.SampleOwner.init(&.{ 0.5, 0.5, 0.5, 0.5 });
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .loop = .{ .start = 0, .end = 4 }, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .required = true, .authored = .{ .layer_id = 1, .protection = .base } }} }, channels.mono, 48000);
    owner.retire();
    const renderer = try allocator.create(rt.RuntimeRenderer);
    defer allocator.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, channels.mono);
    var pcm = try execute(control, renderer, 1, 1, .{ .group_start = .{ .group = group } }, .none);
    try expectSound(&pcm, true);
    const initial = try control.musicVoiceObservation(group);
    pcm = try execute(control, renderer, 2, 1, .{ .group_pause = .{ .group = group, .paused = true } }, .none);
    try expectSound(&pcm, false);
    var observed = try control.musicVoiceObservation(group);
    try std.testing.expect(observed.paused);
    try std.testing.expectEqual(initial.cursor, observed.cursor);
    try std.testing.expectEqual(initial.mutation_epoch + 1, observed.mutation_epoch);
    try std.testing.expectEqual(@as(u64, 1), observed.transport_epoch);
    pcm = try execute(control, renderer, 3, 1, .{ .group_pause = .{ .group = group, .paused = false } }, .none);
    try expectSound(&pcm, true);
    observed = try control.musicVoiceObservation(group);
    try std.testing.expect(!observed.paused);
    try std.testing.expectEqual(initial.mutation_epoch + 2, observed.mutation_epoch);
    pcm = try execute(control, renderer, 4, 1, .{ .group_pause = .{ .group = group, .paused = true, .next_transport_epoch = 2 } }, .none);
    try expectSound(&pcm, false);
    observed = try control.musicVoiceObservation(group);
    try std.testing.expectEqual(initial.mutation_epoch + 3, observed.mutation_epoch);
    try std.testing.expectEqual(@as(u64, 2), observed.transport_epoch);
    pcm = try execute(control, renderer, 5, 2, .{ .group_pause = .{ .group = group, .paused = false, .next_transport_epoch = 3 } }, .none);
    try expectSound(&pcm, true);
    observed = try control.musicVoiceObservation(group);
    try std.testing.expectEqual(initial.mutation_epoch + 4, observed.mutation_epoch);
    try std.testing.expectEqual(@as(u64, 3), observed.transport_epoch);
    pcm = try execute(control, renderer, 6, 3, .{ .group_pause = .{ .group = group, .paused = true, .next_transport_epoch = 5 } }, .invalid_state);
    try expectSound(&pcm, true);
    observed = try control.musicVoiceObservation(group);
    try std.testing.expect(!observed.paused);
    try std.testing.expectEqual(initial.mutation_epoch + 4, observed.mutation_epoch);
    try std.testing.expectEqual(@as(u64, 3), observed.transport_epoch);
    _ = try execute(control, renderer, 7, 3, .{ .group_stop = .{ .group = group, .release_frames = 0 } }, .none);
    try control.releaseMusicGroup(group);
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}
