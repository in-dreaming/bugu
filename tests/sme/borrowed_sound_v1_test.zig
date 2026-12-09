//! Public BankRef and actual event adapter consumers of the shared borrow path.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const music = f.music;
const a = std.testing.allocator;
const registry = music.MusicRuntime.RegistryTesting;
const borrowed = music.MusicRuntime.BorrowedSoundTesting;
const Lease = @typeInfo(@typeInfo(@TypeOf(music.MusicRuntime.acquireSoundV1)).@"fn".return_type.?).error_union.payload;
fn releaseElsewhere(lease: Lease) void { lease.release(); }
fn credit(run: *f.Run) !u64 {
    return (try registry.entry(run.owner, (try registry.view(run.owner)).active.?)).borrowed_resident_pcm;
}

test "R16-borrow-v1 exact BankRef acquisition publishes real credit and cross-thread return" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const before = try run.owner.memoryUsageV1();
    const lease = try run.owner.acquireSoundV1(run.bank.?, f.source.sound_sfx);
    try std.testing.expectEqual(@as(u64, 1), try credit(run));
    try std.testing.expectEqual(@as(u32, 2), lease.owner.referenceCount());
    const thread = try std.Thread.spawn(.{}, releaseElsewhere, .{lease});
    thread.join();
    try std.testing.expectEqual(@as(u32, 1), (try borrowed.owner(run.owner, f.source.sound_sfx)).references);
    try std.testing.expectEqual(@as(u64, 1), try credit(run));
    try std.testing.expectEqual(@as(u32, 1), (try borrowed.snapshot(run.owner)).returned_uncollected);
    try borrowed.collect(run.owner);
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
}

test "R16-borrow-v1 stale BankRef and closed acquisition leave no cell credit or reference" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const before = try run.owner.memoryUsageV1();
    var stale = run.bank.?;
    stale.asset_generation += 1;
    try std.testing.expectError(error.StaleAssetGeneration, run.owner.acquireSoundV1(stale, f.source.sound_sfx));
    stale = run.bank.?;
    stale.handle.generation += 1;
    try std.testing.expectError(error.StaleAssetGeneration, run.owner.acquireSoundV1(stale, f.source.sound_sfx));
    stale = run.bank.?;
    stale.context += 1;
    try std.testing.expectError(error.WrongContext, run.owner.acquireSoundV1(stale, f.source.sound_sfx));
    try std.testing.expectError(error.InvalidMusicGraph, run.owner.acquireSoundV1(run.bank.?, 0));
    const handle = (try registry.view(run.owner)).active.?;
    try run.owner.generations.closeBorrowed(handle);
    try std.testing.expectError(error.AcquisitionClosed, run.owner.acquireSoundV1(run.bank.?, f.source.sound_sfx));
    try std.testing.expectEqual(@as(u32, 0), (try borrowed.snapshot(run.owner)).outstanding);
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
    try std.testing.expectEqual(@as(u32, 1), (try borrowed.owner(run.owner, f.source.sound_sfx)).references);
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
}

test "R16-borrow-v1 real event adapter returns temporary credit while actual SFX keeps PCM" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    const reference = try f.Run.create(.{ .control_driver = .integrated });
    defer reference.finish() catch unreachable;
    try reference.load();
    const held = try reference.owner.acquireSound(reference.owner.bankGeneration(), f.source.sound_sfx);
    defer held.release();
    const reference_instance = try reference.control.submitNewPlay(held.owner, .{ .loop = true, .bus = .sfx });
    const choices = [_]f.audio.events.runtime_adapter.Choice{.{ .sound_id = f.source.sound_sfx }};
    const events = [_]f.audio.events.runtime_adapter.Event{.{ .id = 71, .choices = &choices, .loop = true }};
    const adapter = try f.audio.events.RuntimeAdapterV1.create(a, run.owner, run.bank.?, &events, .{});
    defer adapter.destroy() catch unreachable;
    const instance = try adapter.postEvent(71);
    try std.testing.expectEqual(@as(u64, 1), try credit(run));
    try std.testing.expectEqual(@as(u32, 1), (try borrowed.snapshot(run.owner)).returned_uncollected);
    try run.pump();
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
    try reference.pump();
    const pcm = try run.render(768);
    defer a.free(pcm);
    const expected = try reference.render(768);
    defer a.free(expected);
    try std.testing.expectEqualSlices(f32, expected, pcm);
    try std.testing.expect(f.peak(pcm) > 0.001);
    try run.pump();
    try adapter.stop(instance, 0);
    try reference.control.submitStop(.{ .instance = reference_instance, .fade_frames = 0 });
    try reference.pump();
    const reference_tail = try reference.render(256);
    defer a.free(reference_tail);
    try reference.pump();
    try run.pump();
    const tail = try run.render(256);
    defer a.free(tail);
    try run.pump();
    const terminal = (try adapter.pollCompletion()).?;
    try std.testing.expect(terminal.instance.eql(instance));
    try std.testing.expectEqual(@as(usize, 0), adapter.active);
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
}

test "R16-borrow-v1 actual physical retain failure rolls back reserved cell and credit" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const held = try run.owner.acquireSoundV1(run.bank.?, f.source.sound_sfx);
    held.owner.retire();
    const before = try run.owner.memoryUsageV1();
    try std.testing.expectError(error.InvalidState, run.owner.acquireSoundV1(run.bank.?, f.source.sound_sfx));
    try std.testing.expectEqual(@as(u64, 1), try credit(run));
    try std.testing.expectEqual(@as(u32, 1), (try borrowed.snapshot(run.owner)).outstanding);
    try std.testing.expectEqual(@as(u32, 1), held.owner.referenceCount());
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
    held.release();
    try borrowed.collect(run.owner);
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
}
