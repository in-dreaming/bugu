//! Actual Control prepared-group ownership, independent of aggregate refcounts.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const music = f.music;
const rt = f.audio.runtime;
const registry = music.MusicRuntime.RegistryTesting;
const t = std.testing;
const a = t.allocator;
fn count(run: *f.Run) !u64 {
    return (try registry.entry(run.owner, (try registry.view(run.owner)).active.?)).prepared_music_groups;
}
fn prepare(run: *f.Run, generation: u64) !rt.GroupHandle {
    const owned = run.owner.generation.?;
    const layers = [_]rt.MusicGroupLayer{.{ .owner = &owned.owners[f.source.sound_sfx_index], .layout = rt.channel_layout.mono, .generation = generation }};
    return run.control.prepareMusicGroup(.{ .segment = f.source.segment_sfx.value(), .generation = generation, .layout = rt.channel_layout.mono, .layers = &layers }, rt.channel_layout.stereo, 48000);
}
fn reference(run: *f.Run) *rt.SampleOwner { return &run.owner.generation.?.owners[f.source.sound_sfx_index]; }

test "R16 prepared group acquires authoritative generation credit before slot visibility and returns after release" {
    const run = try f.Run.create(.{}); defer run.finish() catch unreachable; try run.load();
    const group = try prepare(run, run.bank.?.asset_generation);
    try t.expectEqual(@as(u64, 1), try count(run));
    const credit = run.control.prepared_groups[group.index].generation_credit.?;
    try t.expectEqual(run.bank.?.context, credit.context);
    try t.expectEqual(run.bank.?.asset_generation, credit.runtime_generation);
    try t.expectEqual(group, credit.group);
    try t.expectError(error.OwnershipPending, run.owner.generations.withdraw(credit.registry));
    try t.expectError(error.DrainPending, run.owner.generation.?.requestRetirement());
    try run.control.releaseMusicGroup(group);
    try t.expectEqual(@as(u64, 0), try count(run));
    try t.expect(run.owner.group_generation_credits[group.index] == null);
    try t.expectEqual(@as(u32, 1), reference(run).referenceCount());
}

test "R16 prepared group wrong runtime identity rolls back actual instance and sample reservations" {
    const run = try f.Run.create(.{}); defer run.finish() catch unreachable; try run.load();
    const refs = reference(run).referenceCount(); const instances = run.control.telemetry().live_instances;
    const group_identity = run.control.next_group_generation;
    try t.expectError(error.InvalidState, prepare(run, run.bank.?.asset_generation + 1));
    try t.expectEqual(refs, reference(run).referenceCount());
    try t.expectEqual(instances, run.control.telemetry().live_instances);
    try t.expectEqual(group_identity, run.control.next_group_generation);
    try t.expectEqual(@as(u64, 0), try count(run));
    for (run.owner.group_generation_credits) |credit| try t.expect(credit == null);
}

test "R16 prepared group closed generation acquisition leaves no physical reservation or credit" {
    const run = try f.Run.create(.{}); defer run.finish() catch unreachable; try run.load();
    try run.owner.generations.closeBorrowed((try registry.view(run.owner)).active.?);
    try t.expectError(error.InvalidState, prepare(run, run.bank.?.asset_generation));
    try t.expectEqual(@as(u64, 0), try count(run));
    try t.expectEqual(@as(u32, 1), reference(run).referenceCount());
    try t.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
}

test "R16 prepared group real capacity exhaustion rolls back only failed preparation" {
    const run = try f.Run.create(.{}); defer run.finish() catch unreachable; try run.load();
    var handles: [rt.music_group.max_groups]rt.GroupHandle = undefined; var prepared: usize = 0;
    while (prepared < handles.len) {
        handles[prepared] = prepare(run, run.bank.?.asset_generation) catch |err| switch (err) {
            error.VoiceBudgetExceeded => break,
            else => return err,
        };
        prepared += 1;
    }
    try t.expect(prepared != 0);
    try t.expectError(error.VoiceBudgetExceeded, prepare(run, run.bank.?.asset_generation));
    try t.expectEqual(@as(u64, @intCast(prepared)), try count(run));
    try t.expectEqual(@as(u32, @intCast(1 + 2 * prepared)), reference(run).referenceCount());
    for (handles[0..prepared]) |handle| try run.control.releaseMusicGroup(handle);
    try t.expectEqual(@as(u64, 0), try count(run));
    try t.expectEqual(@as(u32, 1), reference(run).referenceCount());
}

const Attempts = struct {
    owner: *music.MusicRuntime,
    stale: music.MusicRuntime.GroupGenerationCredit,
    current: music.MusicRuntime.GroupGenerationCredit,
    checked: u32 = 0,
    failure: ?anyerror = null,
    fn call(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
        if (stage != .after_prepare) return;
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.check() catch |err| { self.failure = err; };
    }
    fn check(self: *@This()) !void {
        // Actual integrated Control guard, no fabricated owned tick or release.
        try t.expectError(error.InvalidState, self.owner.releasePreparedGroupCredit(self.owner.control, self.stale));
        var wrong = self.current; wrong.context += 1;
        try t.expectError(error.InvalidState, self.owner.releasePreparedGroupCredit(self.owner.control, wrong));
        wrong = self.current; wrong.runtime_generation += 1;
        try t.expectError(error.InvalidState, self.owner.releasePreparedGroupCredit(self.owner.control, wrong));
        wrong = self.current; wrong.registry.incarnation += 1;
        try t.expectError(error.InvalidState, self.owner.releasePreparedGroupCredit(self.owner.control, wrong));
        // Even the current token cannot return before the physical release path.
        try t.expectError(error.InvalidState, self.owner.releasePreparedGroupCredit(self.owner.control, self.current));
        self.checked += 1;
    }
};
test "R16 prepared group duplicate stale slot context and generation releases cannot debit a live incarnation" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); defer run.finish() catch unreachable; try run.load();
    const old = try prepare(run, run.bank.?.asset_generation);
    const stale = run.control.prepared_groups[old.index].generation_credit.?;
    try run.control.releaseMusicGroup(old);
    try t.expectError(error.StaleInstance, run.control.releaseMusicGroup(old));
    const current = try prepare(run, run.bank.?.asset_generation);
    try t.expectEqual(old.index, current.index); try t.expect(old.generation != current.generation);
    try t.expectError(error.StaleInstance, run.control.releaseMusicGroup(old));
    var attempts: Attempts = .{ .owner = run.owner, .stale = stale, .current = run.control.prepared_groups[current.index].generation_credit.? };
    run.owner.test_tick_hook = .{ .context = &attempts, .call = Attempts.call };
    try run.pump(); run.owner.test_tick_hook = null;
    if (attempts.failure) |err| return err;
    try t.expectEqual(@as(u32, 1), attempts.checked);
    try t.expectEqual(@as(u64, 1), try count(run));
    try run.control.releaseMusicGroup(current);
    try t.expectEqual(@as(u64, 0), try count(run));
}

test "R16 prepared group real scheduler cancellation retains credit until block physical release" {
    const run = try f.Run.create(.{}); defer run.finish() catch unreachable; try run.load();
    const group = try prepare(run, run.bank.?.asset_generation);
    const frame = try run.control.earliestPlanFrame();
    const command: rt.ScheduledCommand = .{ .identity = .{ .command_id = 1, .group_id = 1, .phase_order = 0, .execute_frame = frame, .token = .{ .context = @enumFromInt(run.bank.?.context), .asset_generation = @enumFromInt(run.bank.?.asset_generation), .transport_epoch = @enumFromInt(run.owner.generation.?.transport.transport_epoch), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1) } }, .payload = .{ .group_start = .{ .group = group } } };
    const block = try run.control.prepareSchedule(frame, frame + 1, &.{command});
    try t.expectError(error.InvalidState, run.control.releaseMusicGroup(group));
    try t.expectEqual(@as(u64, 1), try count(run));
    try t.expect((try run.control.cancelSchedule(.{ .target = block, .requested_frame = run.renderer.renderFrame() })) == null);
    try t.expect((try run.control.scheduleResult(block)) != null);
    try t.expectEqual(@as(u64, 1), try count(run));
    try run.control.releaseSchedule(block); try run.control.releaseMusicGroup(group);
    try t.expectEqual(@as(u64, 0), try count(run));
    try t.expectEqual(@as(u64, 0), run.renderer.callObservation().sequence);
}

test "R16 prepared group public playing generation keeps credit through real stop and shutdown" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); try run.load();
    _ = try run.start();
    try t.expectEqual(@as(u64, 1), try count(run));
    const group = run.owner.active_group.?;
    try t.expect(run.control.prepared_groups[group.index].generation_credit != null);
    const output = try run.render(768); defer a.free(output); try t.expect(f.peak(output) > 0.001);
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try t.expectEqual(@as(u64, 1), try count(run));
    const tail = try run.render(512); a.free(tail);
    for (0..4) |_| try run.pump();
    var stopped = false;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, stop) and receipt.event == .terminal) { try t.expect(receipt.event.terminal == .executed); stopped = true; };
    try t.expect(stopped);
    try t.expectEqual(@as(u64, 0), try count(run));
    try run.finish();
}
