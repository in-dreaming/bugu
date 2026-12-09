const std = @import("std");
const audio = @import("bugu_audio");
const helper = @import("sme-policy-runtime");
const bank = @import("sme-bank");
const fixture = @import("sme-music-policy-fixture");
const clock = @import("sme-clock");
const t = std.testing;
test "TASK015 checked preparation helper rejects absent owner tick before mutation" {
    const session = try fixture.Session.create(t.allocator, true);
    defer session.deinit();
    try session.attach();
    var built = try session.build();
    defer built.deinit();
    var loaded = try bank.MusicBank.load(t.allocator, built.bytes);
    defer loaded.deinit();
    var policies = try bank.music_policy_adapter.Owned.init(t.allocator, loaded.metadata, loaded.tables, 48000);
    defer policies.deinit();
    const segment = loaded.tables.segments[policies.stingers[0].segment];
    const map = try clock.Map.init(loaded.tables, segment.tempo, loaded.tables.cues[segment.cues.first..][0..segment.cues.count], loaded.tables.platforms[loaded.metadata.profile]);
    const transport = clock.Clock.init(map, 0);
    const control = try audio.ControlRuntime.create(t.allocator);
    defer t.allocator.destroy(control);
    defer control.destroy() catch unreachable;
    const context: helper.Context = .{
        .tick = .{ .runtime = control, .serial = 0 },
        .ticket = .{ .context = 1, .request_id = 1, .bank = .{ .context = 1, .handle = .{ .index = 0, .generation = 1 }, .asset_generation = loaded.metadata.generation } },
        .accepted = .{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 0 },
        .command = .{ .command_id = 1, .group_id = 1, .phase_order = 0, .execute_frame = 128, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .asset_generation = @enumFromInt(loaded.metadata.generation), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1) } },
        .transport = &transport,
        .loaded = &loaded,
        .policies = &policies,
        .runtime_generation = loaded.metadata.generation,
    };
    const graph: helper.GraphBinding = .{ .handle = .{ .context = 1, .index = 0, .generation = 1 }, .generation = loaded.metadata.generation, .authored_generation = loaded.metadata.generation, .build_id = std.mem.readInt(u64, loaded.content_hash[0..8], .little) | 1, .bank_content_hash = loaded.content_hash };
    const before = try control.busResourceUsage();
    try t.expectError(error.InvalidState, helper.prepareDuckBegin(context, graph, policies.ducks[0].key.id, 1, 1));
    try t.expectError(error.InvalidState, helper.prepareDuckEnd(context, .{ .identity = context.identity(), .external_id = 1, .render_id = 1, .bus = 0, .attack_frames = 0, .hold_frames = 0, .release_frames = 0, .graph = graph }));
    try t.expectError(error.InvalidState, helper.stingerBoundary(context, policies.stingers[0]));
    try t.expectError(error.InvalidState, helper.prepareStinger(context, policies.stingers[0].id, .{ .segment = segment.key.id, .generation = loaded.metadata.generation, .layout = audio.runtime.channel_layout.mono, .layers = &.{} }, audio.runtime.channel_layout.mono));
    try t.expectEqualDeep(before, try control.busResourceUsage());
    try t.expectError(error.InvalidState, context.tick.prepareBusTargetBatch(graph.handle, &.{}));
    try t.expectError(error.InvalidState, context.tick.releaseBusTargetBatch(.{ .context = 1, .index = 0, .generation = 1 }));
}
