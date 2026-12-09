//! Actual group Render pins and the serialized Control physical-release boundary.
//! The only timing hook pauses after a real completion is published. It neither
//! substitutes a receipt nor changes the production release operation.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const rt = f.audio.runtime;
const t = std.testing;
const a = t.allocator;
const registry = f.music.MusicRuntime.RegistryTesting;

fn credits(run: *f.Run) !u64 {
    return (try registry.entry(run.owner, (try registry.view(run.owner)).active.?)).prepared_music_groups;
}
fn owner(run: *f.Run) *rt.SampleOwner {
    return &run.owner.generation.?.owners[f.source.sound_sfx_index];
}
fn prepare(run: *f.Run, emergency_spares: bool) !rt.GroupHandle {
    const layer: rt.MusicGroupLayer = .{ .owner = owner(run), .layout = rt.channel_layout.mono, .generation = run.bank.?.asset_generation };
    const emergency = [_]rt.MusicGroupLayer{ layer, layer, layer };
    return run.control.prepareMusicGroup(.{
        .segment = f.source.segment_sfx.value(), .segment_frames = 768,
        .generation = run.bank.?.asset_generation, .layout = rt.channel_layout.mono, .layers = &.{layer},
        .emergency = if (emergency_spares) .{ .segment = f.source.segment_calm.value(), .segment_frames = 768, .layout = rt.channel_layout.mono, .layers = &emergency } else null,
    }, rt.channel_layout.stereo, 48000);
}
fn command(run: *f.Run, group: rt.GroupHandle, frame: u64, id: u64) rt.ScheduledCommand {
    return .{ .identity = .{ .command_id = id, .group_id = id, .phase_order = 0, .execute_frame = frame, .token = .{
        .context = @enumFromInt(run.bank.?.context), .asset_generation = @enumFromInt(run.bank.?.asset_generation),
        .transport_epoch = @enumFromInt(run.owner.generation.?.transport.transport_epoch),
        .plan_id = @enumFromInt(id), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1),
    } }, .payload = .{ .group_start = .{ .group = group } } };
}
fn start(run: *f.Run, group: rt.GroupHandle, id: u64) !void {
    const frame = try run.control.earliestPlanFrame();
    const block = try run.control.prepareSchedule(frame, frame + 1, &.{command(run, group, frame, id)});
    try run.control.submitSchedule(block);
    try run.pump();
    const prefix = try run.render(@intCast(frame + 256 - run.renderer.renderFrame()));
    a.free(prefix);
    try run.pump();
    const result = (try run.control.scheduleResult(block)) orelse return error.MissingStartReceipt;
    try t.expectEqual(@as(usize, 1), result.count);
    try t.expect(result.receipts[0].result == .success);
    try run.control.releaseSchedule(block);
    try t.expectEqual(@as(u16, 0), run.control.prepared_groups[group.index].references);
}
fn finishVoice(run: *f.Run) !void {
    var output: [1024 * 2]f32 = undefined;
    run.renderer.render(&output, 1024, 2);
    try run.pump();
}
const PausedReturn = struct {
    renderer: *rt.RuntimeRenderer,
    group: rt.GroupHandle,
    output: [1024 * 2]f32 = undefined,
    observation: ?rt.RuntimeRenderer.GroupReleaseObservation = null,
    entered: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    fn hook(raw: *anyopaque, observed: rt.RuntimeRenderer.GroupReleaseObservation) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (!observed.group.eql(self.group)) return;
        self.observation = observed;
        self.entered.store(true, .release);
        while (!self.proceed.load(.acquire)) std.atomic.spinLoopHint();
    }
    fn render(self: *@This()) void {
        self.renderer.render(&self.output, 1024, 2);
        self.finished.store(true, .release);
    }
};

test "R16 actual logical completion consumed before physical pin return keeps exact generation credit" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    const group = try prepare(run, false);
    try start(run, group, 1);
    const instance = run.control.prepared_groups[group.index].plays[0].instance;
    var paused: PausedReturn = .{ .renderer = run.renderer, .group = group };
    run.renderer.test_group_release_hook = .{ .context = &paused, .call = PausedReturn.hook };
    defer run.renderer.test_group_release_hook = null;
    const thread = try std.Thread.spawn(.{}, PausedReturn.render, .{&paused});
    var joined = false;
    defer if (!joined) { paused.proceed.store(true, .release); thread.join(); };
    while (!paused.entered.load(.acquire) and !paused.finished.load(.acquire)) std.atomic.spinLoopHint();
    try t.expect(paused.entered.load(.acquire));
    const observed = paused.observation.?;
    try t.expectEqual(run.bank.?.context, observed.context);
    try t.expectEqual(run.bank.?.asset_generation, observed.runtime_generation);
    try t.expect(observed.instance.eql(instance));
    try t.expectEqual(run.control.prepared_groups[group.index].generation_credit.?, observed.generation_credit.?);
    // Consume the actual RenderCompletion through the actual Control tick.
    try run.pump();
    const completed = run.control.pollCompletion() orelse return error.MissingLogicalCompletion;
    try t.expect(completed.instance.eql(instance));
    try t.expect(completed.reason == .finished);
    try t.expect(!run.control.desired[instance.index].active);
    try t.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
    try t.expectEqual(@as(u16, 1), run.control.prepared_groups[group.index].render_pin_mask.load(.acquire));
    try t.expectError(error.DrainPending, run.control.releaseMusicGroup(group));
    try t.expectEqual(@as(u64, 1), try credits(run));
    paused.proceed.store(true, .release);
    thread.join(); joined = true;
    run.renderer.test_group_release_hook = null;
    try t.expectEqual(@as(u16, 0), run.control.prepared_groups[group.index].render_pin_mask.load(.acquire));
    try t.expectEqual(@as(u64, 0), run.control.telemetry().render_pins);
    try run.control.releaseMusicGroup(group);
    try t.expectEqual(@as(u64, 0), try credits(run));

    // Same bank, commands and callback partition: exact per-sample PCM oracle.
    // The fixture pulses every96 frames; [256,768) contains genuine signal.
    const reference = try f.Run.create(.{ .control_driver = .integrated });
    defer reference.finish() catch unreachable;
    try reference.load();
    const reference_group = try prepare(reference, false);
    try start(reference, reference_group, 1);
    var expected: [1024 * 2]f32 = undefined;
    reference.renderer.render(&expected, 1024, 2);
    try t.expect(f.peak(&expected) > 0.001);
    try t.expect(f.peak(&paused.output) > 0.001);
    try t.expectEqualSlices(f32, &expected, &paused.output);
    try reference.pump();
    try reference.control.releaseMusicGroup(reference_group);
}

test "R16 full completion capacity retries preserve one actual owner release and generation credit" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); defer run.finish() catch unreachable; try run.load();
    const group = try prepare(run, false); try start(run, group, 1);
    const before = owner(run).referenceCount();
    const queue = &run.control.render_completions;
    const read = queue.read_position.load(.acquire);
    const write = queue.write_position.load(.acquire);
    try t.expectEqual(read, write);
    // Explicit capacity fault injection while the consumer is quiescent. No
    // invented entries are ever read: restore both positions before Control.
    queue.write_position.store(read +% rt.max_instances, .release);
    var restored = false;
    defer if (!restored) { queue.read_position.store(read, .release); queue.write_position.store(write, .release); };
    var tail: [1024 * 2]f32 = undefined;
    run.renderer.render(&tail, 1024, 2);
    try t.expectEqual(before, owner(run).referenceCount());
    try t.expectEqual(@as(u64, 1), run.control.telemetry().render_pins);
    try t.expectEqual(@as(u16, 1), run.control.prepared_groups[group.index].render_pin_mask.load(.acquire));
    try t.expectEqual(@as(u64, 1), try credits(run));
    try t.expect(run.control.telemetry().completion_overflow > 0);
    queue.read_position.store(read, .release); queue.write_position.store(write, .release); restored = true;
    var retry: [2]f32 = undefined;
    run.renderer.render(&retry, 1, 2);
    try t.expectEqual(before - 1, owner(run).referenceCount());
    try t.expectEqual(@as(u16, 0), run.control.prepared_groups[group.index].render_pin_mask.load(.acquire));
    try t.expectEqual(@as(u64, 0), run.control.telemetry().render_pins);
    const after = owner(run).referenceCount();
    run.renderer.render(&retry, 1, 2);
    try t.expectEqual(after, owner(run).referenceCount());
    try run.pump();
    try t.expect(run.control.pollCompletion() != null);
    try t.expect(run.control.pollCompletion() == null);
    try run.control.releaseMusicGroup(group);
    try t.expectEqual(@as(u64, 0), try credits(run));
}

test "R16 duplicate starts cannot acquire a second pin behind one prepared play bit" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); defer run.finish() catch unreachable; try run.load();
    const group = try prepare(run, false);
    var frame = try run.control.earliestPlanFrame();
    const first = command(run, group, frame, 1);
    var duplicate = first; duplicate.identity.command_id = 2;
    try t.expectError(error.DuplicateInstance, run.control.prepareSchedule(frame, frame + 1, &.{ first, duplicate }));
    try t.expectEqual(@as(u16, 0), run.control.prepared_groups[group.index].render_pin_mask.load(.acquire));
    try start(run, group, 1);
    frame = try run.control.earliestPlanFrame();
    try t.expectError(error.DuplicateInstance, run.control.prepareSchedule(frame, frame + 1, &.{command(run, group, frame, 2)}));
    try t.expectEqual(@as(u16, 1), run.control.prepared_groups[group.index].render_pin_mask.load(.acquire));
    try t.expectEqual(@as(u64, 1), run.control.telemetry().render_pins);
    try finishVoice(run);
    frame = try run.control.earliestPlanFrame();
    try t.expectError(error.StaleInstance, run.control.prepareSchedule(frame, frame + 1, &.{command(run, group, frame, 3)}));
    try t.expect(run.control.prepared_groups[group.index].render_pins_started.load(.acquire));
    try t.expectEqual(@as(u16, 0), run.control.prepared_groups[group.index].render_pin_mask.load(.acquire));
    try run.control.releaseMusicGroup(group);
}

test "R16 emergency spare reservations each retain their own actual Render pin bit" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); defer run.finish() catch unreachable; try run.load();
    const group = try prepare(run, true); try start(run, group, 1);
    try t.expectEqual(@as(u16, 3), run.control.prepared_groups[group.index].prepared.voice_count);
    try t.expectEqual(@as(u16, 7), run.control.prepared_groups[group.index].render_pin_mask.load(.acquire));
    try t.expectEqual(@as(u64, 3), run.control.telemetry().render_pins);
    try t.expectEqual(@as(u64, 1), try credits(run));
    try t.expectError(error.DrainPending, run.control.releaseMusicGroup(group));
    try finishVoice(run);
    try t.expectEqual(@as(u16, 0), run.control.prepared_groups[group.index].render_pin_mask.load(.acquire));
    try t.expectEqual(@as(u64, 0), run.control.telemetry().render_pins);
    try run.control.releaseMusicGroup(group);
    try t.expectEqual(@as(u64, 0), try credits(run));
}

test "R16 prepared slot reuse carries a fresh incarnation and independent physical return" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); defer run.finish() catch unreachable; try run.load();
    const old = try prepare(run, false); try start(run, old, 1); try finishVoice(run);
    const stale_credit = run.control.prepared_groups[old.index].generation_credit.?;
    try run.control.releaseMusicGroup(old);
    const current = try prepare(run, false);
    try t.expectEqual(old.index, current.index); try t.expect(old.generation != current.generation);
    try t.expect(!run.control.prepared_groups[current.index].render_pins_started.load(.acquire));
    try t.expectEqual(@as(u16, 0), run.control.prepared_groups[current.index].render_pin_mask.load(.acquire));
    try t.expect(!std.meta.eql(stale_credit, run.control.prepared_groups[current.index].generation_credit.?));
    try start(run, current, 2);
    try t.expectError(error.StaleInstance, run.control.releaseMusicGroup(old));
    try t.expectError(error.DrainPending, run.control.releaseMusicGroup(current));
    try t.expectEqual(@as(u16, 1), run.control.prepared_groups[current.index].render_pin_mask.load(.acquire));
    try t.expectEqual(@as(u64, 1), try credits(run));
    try finishVoice(run); try run.control.releaseMusicGroup(current);
    try t.expectEqual(@as(u64, 0), try credits(run));
}
