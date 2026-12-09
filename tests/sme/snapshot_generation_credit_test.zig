//! Actual Control snapshot custody; readers only publish atomic releases.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const music = f.music;
const rt = f.audio.runtime;
const registry = music.MusicRuntime.RegistryTesting;
const t = std.testing;
const a = t.allocator;
fn count(run: *f.Run) !u64 {
    return (try registry.entry(run.owner, (try registry.view(run.owner)).active.?)).snapshot_slots;
}
fn prepare(run: *f.Run, owner: *rt.SampleOwner) !rt.GroupHandle {
    const layers = [_]rt.MusicGroupLayer{.{ .owner = owner, .layout = rt.channel_layout.mono, .generation = run.bank.?.asset_generation }};
    return run.control.prepareMusicGroup(.{ .segment = f.source.segment_sfx.value(), .generation = run.bank.?.asset_generation, .layout = rt.channel_layout.mono, .layers = &layers }, rt.channel_layout.stereo, 48000);
}
fn sample(run: *f.Run) *rt.SampleOwner { return &run.owner.generation.?.owners[f.source.sound_sfx_index]; }
fn credit(run: *f.Run, lease: rt.SnapshotLease) !music.MusicRuntime.SnapshotGenerationCredit {
    const handle = (try registry.view(run.owner)).active.?;
    return run.control.snapshots[lease.slot_index].generation_credits[handle.index].?;
}

test "R16 heap constructor initializes the first real snapshot credit publication with nonzero identity" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); defer run.finish() catch unreachable;
    try t.expectEqual(@as(u64, 1), run.control.next_snapshot_generation);
    try t.expectEqual(@as(u64, 0), run.control.telemetry().snapshot_generation);
    try run.load();
    const group = try prepare(run, sample(run));
    try t.expectEqual(@as(u64, 1), run.control.next_snapshot_generation);
    try run.pump();
    const lease = run.control.acquireSnapshot();
    var returned = false; defer if (!returned) lease.release();
    try t.expectEqual(@as(u64, 1), lease.snapshot.generation);
    try t.expectEqual(@as(u64, 2), run.control.next_snapshot_generation);
    try t.expectEqual(@as(usize, 1), lease.snapshot.voice_count);
    const token = try credit(run, lease);
    try t.expectEqual(lease.snapshot.generation, token.snapshot_generation);
    try t.expectEqual(run.bank.?.asset_generation, token.runtime_generation);
    try t.expectEqual(@as(u64, 1), try count(run));
    lease.release(); returned = true;
    try run.control.releaseMusicGroup(group);
    for (0..rt.snapshot_count) |_| try run.pump();
    try t.expectEqual(@as(u64, 0), try count(run));
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
}

test "R16 snapshot coalesces real same-generation pins and retains credit after prepared groups release" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); defer run.finish() catch unreachable; try run.load();
    const first = try prepare(run, sample(run)); const second = try prepare(run, sample(run));
    try run.pump();
    const leased = run.control.acquireSnapshot();
    try t.expectEqual(@as(usize, 2), leased.snapshot.voice_count);
    try t.expectEqual(@as(u64, 1), try count(run));
    try run.control.releaseMusicGroup(first); try run.control.releaseMusicGroup(second);
    try t.expectEqual(@as(u64, 1), try count(run));
    try t.expectEqual(@as(u64, 0), (try registry.entry(run.owner, (try registry.view(run.owner)).active.?)).prepared_music_groups);
    try t.expectError(error.DrainPending, run.owner.generation.?.requestRetirement());
    leased.release();
    try t.expectEqual(@as(u64, 1), try count(run)); // Reader release is not registry mutation.
    for (0..rt.snapshot_count) |_| try run.pump();
    try t.expectEqual(@as(u64, 0), try count(run));
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
}

test "R16 reader-held snapshots exhaust physical slots and late release cannot free a reused incarnation" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); defer run.finish() catch unreachable; try run.load();
    const group = try prepare(run, sample(run));
    try run.pump(); const first = run.control.acquireSnapshot(); const first_credit = try credit(run, first);
    try run.pump(); const second = run.control.acquireSnapshot(); const second_generation = second.snapshot.generation;
    try run.pump();
    try t.expectEqual(@as(u64, rt.snapshot_count), try count(run));
    try t.expectError(error.SnapshotBusy, run.pump());
    try t.expectEqual(second_generation, second.snapshot.generation);
    first.release(); try run.pump();
    const newer = run.control.acquireSnapshot(); const newer_credit = try credit(run, newer);
    try t.expectEqual(first_credit.slot_index, newer_credit.slot_index);
    try t.expect(newer_credit.snapshot_generation > first_credit.snapshot_generation);
    try t.expectEqual(second_generation, second.snapshot.generation);
    second.release(); // Genuine old reader, while another slot already has a newer incarnation.
    try t.expectEqual(@as(u64, rt.snapshot_count), try count(run));
    newer.release(); try run.control.releaseMusicGroup(group);
    for (0..rt.snapshot_count + 1) |_| try run.pump();
    try t.expectEqual(@as(u64, 0), try count(run));
}

test "R16 snapshot partial owner-pin failure rolls back acquired generation credit and consumes its attempted ID" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); defer run.finish() catch unreachable; try run.load();
    const good = try prepare(run, sample(run));
    var external = try rt.SampleOwner.init(&.{ 0.25, -0.25 });
    const bad = try prepare(run, &external);
    const before_refs = sample(run).referenceCount();
    const published = run.control.telemetry().snapshot_generation;
    const attempt = run.control.next_snapshot_generation;
    // White-box atomic saturation fault, using the unchanged production pin path.
    // Restore the real reference balance immediately; no fake Generation/receipt.
    const actual = external.references.swap(std.math.maxInt(u32), .acq_rel);
    const result = run.pump();
    external.references.store(actual, .release);
    try t.expectError(error.InvalidState, result);
    try t.expectEqual(published, run.control.telemetry().snapshot_generation);
    try t.expectEqual(attempt + 1, run.control.next_snapshot_generation);
    try t.expectEqual(before_refs, sample(run).referenceCount());
    try t.expectEqual(@as(u64, 0), try count(run));
    for (run.control.snapshots) |slot| {
        try t.expectEqual(@as(usize, 0), slot.snapshot.voice_count);
        for (slot.generation_credits) |entry| try t.expect(entry == null);
    }
    try run.control.releaseMusicGroup(bad); external.retire(); try t.expect(external.canDestroy());
    try run.control.releaseMusicGroup(good);
}

test "R16 closed external acquisition still permits derivative snapshots of actual Control-owned pins" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); defer run.finish() catch unreachable; try run.load();
    const group = try prepare(run, sample(run));
    try run.owner.generations.closeBorrowed((try registry.view(run.owner)).active.?);
    try run.pump(); try t.expectEqual(@as(u64, 1), try count(run));
    try run.control.releaseMusicGroup(group);
    for (0..rt.snapshot_count) |_| try run.pump();
    try t.expectEqual(@as(u64, 0), try count(run));
}

const Attempts = struct {
    owner: *music.MusicRuntime,
    token: music.MusicRuntime.SnapshotGenerationCredit,
    calls: u32 = 0,
    failure: ?anyerror = null,
    fn call(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
        if (stage != .after_prepare) return;
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.check() catch |err| { self.failure = err; };
    }
    fn check(self: *@This()) !void {
        try t.expectError(error.InvalidState, self.owner.releaseSnapshotCredit(self.owner.control, self.token));
        var bad = self.token; bad.context += 1;
        try t.expectError(error.InvalidState, self.owner.releaseSnapshotCredit(self.owner.control, bad));
        bad = self.token; bad.runtime_generation += 1;
        try t.expectError(error.InvalidState, self.owner.releaseSnapshotCredit(self.owner.control, bad));
        bad = self.token; bad.registry.incarnation += 1;
        try t.expectError(error.InvalidState, self.owner.releaseSnapshotCredit(self.owner.control, bad));
        bad = self.token; bad.snapshot_generation += 1;
        try t.expectError(error.InvalidState, self.owner.releaseSnapshotCredit(self.owner.control, bad));
        self.calls += 1;
    }
};
test "R16 snapshot credit rejects early altered and stale returns under genuine Control ownership" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); defer run.finish() catch unreachable; try run.load();
    const group = try prepare(run, sample(run)); try run.pump();
    const lease = run.control.acquireSnapshot();
    var attempts: Attempts = .{ .owner = run.owner, .token = try credit(run, lease) };
    run.owner.test_tick_hook = .{ .context = &attempts, .call = Attempts.call };
    try run.pump(); run.owner.test_tick_hook = null;
    if (attempts.failure) |err| return err;
    try t.expectEqual(@as(u32, 1), attempts.calls);
    try t.expectEqual(@as(u64, 2), try count(run));
    lease.release(); try run.control.releaseMusicGroup(group);
    for (0..rt.snapshot_count) |_| try run.pump();
    run.owner.test_tick_hook = .{ .context = &attempts, .call = Attempts.call };
    try run.pump(); run.owner.test_tick_hook = null;
    if (attempts.failure) |err| return err;
    try t.expectEqual(@as(u32, 2), attempts.calls);
    try t.expectEqual(@as(u64, 0), try count(run));
}

fn returnReader(lease: rt.SnapshotLease) void { lease.release(); }
test "R16 shutdown keeps actual snapshot storage until a cross-thread reader returns then Control destroys" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); try run.load();
    const group = try prepare(run, sample(run)); try run.pump();
    const lease = run.control.acquireSnapshot(); try run.control.releaseMusicGroup(group);
    try run.owner.shutdown(); for (0..3) |_| try run.pump();
    const output = try run.render(512); a.free(output); for (0..2) |_| try run.pump();
    try t.expectError(error.DrainPending, run.owner.destroyQuiescent());
    try t.expectEqual(@as(u64, 1), try count(run));
    const reader = try std.Thread.spawn(.{}, returnReader, .{lease}); reader.join();
    try t.expectEqual(@as(u64, 1), try count(run));
    try run.finish();
}

test "R16 snapshot incarnation exhaustion fails closed without publication or slot mutation" {
    const control = try rt.ControlRuntime.create(a); defer a.destroy(control); defer control.destroy() catch unreachable;
    control.next_snapshot_generation = std.math.maxInt(u64); // White-box bounded identity boundary.
    try t.expectError(error.InvalidState, control.controlTick(rt.max_control_drain));
    try t.expectEqual(@as(u64, 0), control.telemetry().snapshot_generation);
    for (control.snapshots) |slot| {
        try t.expectEqual(@as(usize, 0), slot.snapshot.voice_count);
        try t.expectEqual(@as(u32, 0), slot.readers.load(.acquire));
        for (slot.generation_credits) |entry| try t.expect(entry == null);
    }
}
