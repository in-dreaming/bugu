//! Real-bank borrowed PCM custody; no fabricated generation or Render receipt.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const music = f.music;
const a = std.testing.allocator;
const registry = music.MusicRuntime.RegistryTesting;
const borrowed = music.MusicRuntime.BorrowedSoundTesting;
const Lease = @typeInfo(@typeInfo(@TypeOf(music.MusicRuntime.acquireSound)).@"fn".return_type.?).error_union.payload;
const capacity = (music.MusicRuntimeCapacityV1{}).borrowed_sound_lease_slots;
fn acquire(run: *f.Run) !Lease { return run.owner.acquireSound(run.owner.bankGeneration(), f.source.sound_sfx); }
fn releaseElsewhere(lease: Lease) void { lease.release(); }
fn physicalReferences(run: *f.Run) !u32 { return (try borrowed.owner(run.owner, f.source.sound_sfx)).references; }
fn credit(run: *f.Run) !u64 {
    return (try registry.entry(run.owner, (try registry.view(run.owner)).active.?)).borrowed_resident_pcm;
}

test "R16-borrow actual PCM acquires exact generation credit and fixed anchor bytes once" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const empty = try run.owner.memoryUsageV1();
    try std.testing.expectEqual(@as(u64, borrowed.anchor_bytes), empty.borrowed_sound_storage_bytes);
    try run.load();
    const before = try run.owner.memoryUsageV1();
    const view = try registry.view(run.owner);
    const entry = try registry.entry(run.owner, view.active.?);
    try std.testing.expectEqual(entry.retained_bytes + view.shared_storage_bytes, before.observedRetainedBytes());
    const lease = try acquire(run);
    try std.testing.expectEqual(@as(u32, 2), try physicalReferences(run));
    try std.testing.expectEqual(@as(u64, 1), try credit(run));
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
    try std.testing.expectEqual(@as(u32, 1), (try borrowed.snapshot(run.owner)).outstanding);
    lease.release();
    try std.testing.expectEqual(@as(u32, 1), try physicalReferences(run)); // Storage still pinned by exact credit.
    try std.testing.expectEqual(@as(u64, 1), try credit(run));
    try borrowed.collect(run.owner);
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
}

test "R16-borrow cross-thread real atomic release waits for acquired Control return" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const lease = try acquire(run);
    const thread = try std.Thread.spawn(.{}, releaseElsewhere, .{lease});
    thread.join();
    try std.testing.expectEqual(@as(u32, 1), try physicalReferences(run));
    const pending = try run.owner.drainStatusV1();
    try std.testing.expectEqual(@as(u32, 1), pending.borrowed_sound_leases);
    try std.testing.expectEqual(@as(u32, 1), pending.borrowed_sound_returns_pending);
    try std.testing.expectEqual(@as(u64, 1), try credit(run));
    try run.pump();
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
    try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).borrowed_sound_returns_pending);
}

test "R16-borrow live-anchor duplicates and reused-cell stale tokens cannot drop new PCM" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const first = try acquire(run);
    try std.testing.expect(first.return_token.release());
    try std.testing.expect(!first.return_token.release());
    try borrowed.collect(run.owner);
    const next = try acquire(run);
    try std.testing.expectEqual(first.return_token.index, next.return_token.index);
    try std.testing.expect(next.return_token.incarnation > first.return_token.incarnation);
    try std.testing.expect(!first.return_token.release());
    try std.testing.expectEqual(@as(u32, 2), next.owner.referenceCount());
    try std.testing.expectEqual(@as(u64, 1), try credit(run));
    try std.testing.expect(next.return_token.release());
    try borrowed.collect(run.owner);
    try std.testing.expect(!next.return_token.release());
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
    // Deliberately no use of either copied token after runtime destruction.
}

test "R16-borrow full reserved return capacity rejects without reference credit or byte growth" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const before = try run.owner.memoryUsageV1();
    const leases = try a.alloc(Lease, capacity);
    defer a.free(leases);
    for (leases) |*lease| lease.* = try acquire(run);
    try std.testing.expectEqual(@as(u64, capacity), try credit(run));
    try std.testing.expectEqual(@as(u32, capacity + 1), try physicalReferences(run));
    try std.testing.expectError(error.BorrowedLeaseCapacityExceeded, acquire(run));
    try std.testing.expectEqual(@as(u64, capacity), try credit(run));
    try std.testing.expectEqual(@as(u32, capacity + 1), try physicalReferences(run));
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
    for (leases) |lease| lease.release();
    try std.testing.expectEqual(@as(u32, capacity), (try borrowed.snapshot(run.owner)).returned_uncollected);
    try std.testing.expectEqual(@as(u32, 1), try physicalReferences(run));
    try borrowed.collect(run.owner);
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
    const reused = try acquire(run);
    reused.release();
    try borrowed.collect(run.owner);
}

test "R16-borrow stale generation missing sound and wrong thread leave inventory unchanged" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const before = try run.owner.memoryUsageV1();
    try std.testing.expectError(error.StaleAssetGeneration, run.owner.acquireSound(@enumFromInt(run.owner.bankGeneration().value() + 1), f.source.sound_sfx));
    try std.testing.expectError(error.InvalidMusicGraph, run.owner.acquireSound(run.owner.bankGeneration(), 0));
    const Attempt = struct {
        owner: *music.MusicRuntime,
        failure: ?anyerror = null,
        fn call(self: *@This()) void {
            const lease = self.owner.acquireSound(self.owner.bankGeneration(), f.source.sound_sfx) catch |err| { self.failure = err; return; };
            lease.release();
        }
    };
    var attempt = Attempt{ .owner = run.owner };
    const thread = try std.Thread.spawn(.{}, Attempt.call, .{&attempt});
    thread.join();
    try std.testing.expectEqual(error.WrongThread, attempt.failure.?);
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
    try std.testing.expectEqual(@as(u32, 0), (try borrowed.snapshot(run.owner)).outstanding);
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
}

test "R16-borrow production incarnation arithmetic reaches maximum then fails closed without wrap" {
    try std.testing.expectEqual(@as(u64, 1), try borrowed.nextIncarnation(0));
    try std.testing.expectEqual(@as(u64, borrowed.max_incarnation), try borrowed.nextIncarnation(borrowed.max_incarnation - 1));
    try std.testing.expectError(error.IdentityExhausted, borrowed.nextIncarnation(borrowed.max_incarnation));
    try std.testing.expectError(error.IdentityExhausted, borrowed.nextIncarnation(std.math.maxInt(u64)));
}

test "R16-borrow every free cell at terminal incarnation rejects actual acquisition without wrap" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const lease = try acquire(run);
    const anchor = lease.return_token.anchor;
    lease.release();
    try borrowed.collect(run.owner);
    // Deterministic placement at the true counter boundary, not a claim that
    // 2^61 returns ran. The host is sole Control; no borrower remains in flight.
    for (&anchor.cells) |*cell| {
        try std.testing.expectEqual(@as(u64, 0), cell.state.load(.acquire) & 7);
        cell.state.store(borrowed.max_incarnation << 3, .monotonic);
    }
    const before = try run.owner.memoryUsageV1();
    try std.testing.expectError(error.BorrowedLeaseCapacityExceeded, acquire(run));
    for (&anchor.cells) |*cell| try std.testing.expectEqual(@as(u64, borrowed.max_incarnation << 3), cell.state.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), try physicalReferences(run));
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
    try std.testing.expectEqual(@as(u32, 0), (try borrowed.snapshot(run.owner)).outstanding);
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
}

test "R16-borrow real runtime and anchor allocation failures leave no attached owner or bytes" {
    for ([_]usize{ 0, 1 }) |failure_index| {
        const control = try f.audio.ControlRuntime.create(a);
        defer a.destroy(control);
        const renderer = try a.create(f.audio.RuntimeRenderer);
        defer a.destroy(renderer);
        renderer.* = f.audio.RuntimeRenderer.init(control, 48000);
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = failure_index });
        try std.testing.expectError(error.OutOfMemory, music.MusicRuntime.createV1(failing.allocator(), control, renderer, .{}));
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expect(control.music_runtime == null and renderer.music_trace == null);
        try control.destroy();
    }
}

test "R16-borrow actual retired SampleOwner retain failure rolls back cell and registry credit" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const lease = try acquire(run);
    // Exercise the real physical owner's rejection, not a fake failing retain.
    // Existing lease keeps its PCM alive after the intrinsic owner is retired.
    lease.owner.retire();
    const before = try run.owner.memoryUsageV1();
    try std.testing.expectEqual(@as(u32, 1), try physicalReferences(run));
    try std.testing.expectError(error.InvalidState, acquire(run));
    try std.testing.expectEqual(@as(u64, 1), try credit(run));
    try std.testing.expectEqual(@as(u32, 1), (try borrowed.snapshot(run.owner)).outstanding);
    try std.testing.expectEqual(@as(u32, 1), try physicalReferences(run));
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
    lease.release();
    try borrowed.collect(run.owner);
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
    try std.testing.expectEqual(@as(u32, 0), try physicalReferences(run));
}

test "R16-borrow unload closes exact generation but retains PCM until actual cross-thread return" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const lease = try acquire(run);
    const handle = (try registry.view(run.owner)).active.?;
    const before = try run.owner.memoryUsageV1();
    try std.testing.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    try std.testing.expect(!(try registry.entry(run.owner, handle)).borrowed_acquisition_open);
    try std.testing.expectError(error.InvalidState, acquire(run));
    try run.pump();
    try std.testing.expect((try run.owner.drainStatusV1()).unloading);
    try std.testing.expectEqual(before.resident_pcm_bytes, (try run.owner.memoryUsageV1()).resident_pcm_bytes);
    try std.testing.expectEqual(@as(u64, 1), try credit(run));
    const thread = try std.Thread.spawn(.{}, releaseElsewhere, .{lease});
    thread.join();
    try std.testing.expectEqual(@as(u64, 1), try credit(run));
    try run.pump();
    try std.testing.expectError(error.InvalidHandle, registry.entry(run.owner, handle));
    const after = try run.owner.memoryUsageV1();
    try std.testing.expectEqual(@as(u64, 0), after.resident_pcm_bytes);
    try std.testing.expectEqual(before.borrowed_sound_storage_bytes, after.borrowed_sound_storage_bytes);
    try std.testing.expectEqual(@as(u32, 0), (try borrowed.snapshot(run.owner)).outstanding);
}

test "R16-borrow shutdown returns while lease lives and destroy waits for final return collection" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const lease = try acquire(run);
    const before = try run.owner.memoryUsageV1();
    try run.owner.shutdown();
    try std.testing.expect(!(try borrowed.snapshot(run.owner)).accepting);
    try std.testing.expectError(error.RuntimeStopped, acquire(run));
    try run.pump();
    const silence = try run.render(512); a.free(silence);
    try run.pump();
    try std.testing.expectError(error.DrainPending, run.owner.destroyQuiescent());
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
    try std.testing.expectEqual(@as(u32, 1), try physicalReferences(run));
    const thread = try std.Thread.spawn(.{}, releaseElsewhere, .{lease});
    thread.join();
    const pending = try run.owner.drainStatusV1();
    try std.testing.expectEqual(@as(u32, 1), pending.borrowed_sound_returns_pending);
    try std.testing.expectEqual(@as(u32, 1), pending.borrowed_sound_leases);
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
    // finish drives real Control collection and frees the anchor last. No token
    // or alias access follows destruction, including duplicate-release attempts.
}

test "R16-borrow integrated Control collects returns using the same exact credit path" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    const lease = try acquire(run);
    const thread = try std.Thread.spawn(.{}, releaseElsewhere, .{lease});
    thread.join();
    try std.testing.expectEqual(@as(u64, 1), try credit(run));
    try run.pump();
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
    try std.testing.expectEqual(@as(u32, 0), (try borrowed.snapshot(run.owner)).outstanding);
}

test "R16-borrow acquisition from an actual Control collection hook is rejected as reentrant" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const Attempt = struct {
        owner: *music.MusicRuntime,
        attempted: bool = false,
        failure: ?anyerror = null,
        fn call(raw: *anyopaque, stage: music.MusicRuntime.CollectStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .after_frame_observation or self.attempted) return;
            self.attempted = true;
            const lease = self.owner.acquireSound(self.owner.bankGeneration(), f.source.sound_sfx) catch |err| { self.failure = err; return; };
            lease.release();
        }
    };
    var attempt = Attempt{ .owner = run.owner };
    run.owner.test_collect_hook = .{ .context = &attempt, .call = Attempt.call };
    defer run.owner.test_collect_hook = null;
    try run.pump();
    try std.testing.expect(attempt.attempted);
    try std.testing.expectEqual(error.ConcurrentControl, attempt.failure.?);
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
}

fn playSfx(run: *f.Run, keep: bool) !struct { instance: f.audio.runtime.InstanceHandle, lease: ?Lease } {
    const lease = try acquire(run);
    errdefer lease.release();
    const instance = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = instance, .owner = lease.owner, .params = .{ .loop = true, .bus = .sfx, .gain = 0.25, .lowpass_hz = 24000, .pan = -1 } });
    if (!keep) lease.release();
    return .{ .instance = instance, .lease = if (keep) lease else null };
}

test "R16-borrow release credit is independent of real SFX voice lifetime and exact audible PCM" {
    const actual = try f.Run.create(.{}); defer actual.finish() catch unreachable;
    const reference = try f.Run.create(.{}); defer reference.finish() catch unreachable;
    try actual.load(); try reference.load();
    const released = try playSfx(actual, false);
    const held = try playSfx(reference, true);
    defer held.lease.?.release();
    try actual.pump(); try reference.pump();
    try std.testing.expectEqual(@as(u64, 0), try credit(actual));
    try std.testing.expectEqual(@as(u64, 1), try credit(reference));
    const got = try actual.render(768); defer a.free(got);
    const want = try reference.render(768); defer a.free(want);
    try std.testing.expectEqualSlices(f32, want, got);
    try std.testing.expect(f.peak(got) > 0.001);
    try actual.pump();
    try std.testing.expectError(error.DrainPending, actual.owner.unloadBank(actual.bank.?));
    try actual.pump();
    try std.testing.expect((try actual.owner.drainStatusV1()).unloading);
    try std.testing.expect(actual.control.desired[released.instance.index].active);
    try std.testing.expect((try actual.owner.memoryUsageV1()).resident_pcm_bytes > 0);
    try actual.control.submitStop(.{ .instance = released.instance, .fade_frames = 0 });
    for (0..4) |_| {
        try actual.pump();
        const pcm = try actual.render(256); a.free(pcm);
    }
    try actual.pump();
    try std.testing.expectEqual(@as(u64, 0), (try actual.owner.memoryUsageV1()).resident_pcm_bytes);
}

test "R16-borrow actual generation retirement rejection rolls back reserved return cell" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const handle = (try registry.view(run.owner)).active.?;
    // Sole serialized Control invokes the same production registry retirement
    // operation that unload uses. No generation/credit/return is fabricated.
    try run.owner.generations.closeBorrowed(handle);
    const before = try run.owner.memoryUsageV1();
    try std.testing.expectError(error.AcquisitionClosed, acquire(run));
    try std.testing.expectEqual(@as(u64, 0), try credit(run));
    try std.testing.expectEqual(@as(u32, 0), (try borrowed.snapshot(run.owner)).outstanding);
    try std.testing.expectEqual(@as(u32, 1), try physicalReferences(run));
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
}

fn createWithAllocator(allocator: std.mem.Allocator) !*f.Run {
    const control = try f.audio.ControlRuntime.create(a); errdefer a.destroy(control);
    const renderer = try a.create(f.audio.RuntimeRenderer); errdefer a.destroy(renderer);
    renderer.* = f.audio.RuntimeRenderer.init(control, 48000);
    const run = try a.create(f.Run); errdefer a.destroy(run);
    const backend = try f.audio.RuntimeOfflineBackend.init(renderer, 256, 2);
    const owner = try music.MusicRuntime.createV1(allocator, control, renderer, .{});
    run.* = .{ .control = control, .renderer = renderer, .owner = owner, .backend = backend };
    return run;
}

test "R16-borrow acquire any-thread release and collection neither allocate nor free owner storage" {
    var failing = std.testing.FailingAllocator.init(a, .{});
    const run = try createWithAllocator(failing.allocator());
    try run.load();
    const before = try run.owner.memoryUsageV1();
    const alloc_index = failing.alloc_index;
    const allocated = failing.allocated_bytes;
    const freed = failing.freed_bytes;
    failing.fail_index = alloc_index;
    const lease = try acquire(run);
    const thread = try std.Thread.spawn(.{}, releaseElsewhere, .{lease});
    thread.join();
    try borrowed.collect(run.owner);
    try std.testing.expectEqual(alloc_index, failing.alloc_index);
    try std.testing.expectEqual(allocated, failing.allocated_bytes);
    try std.testing.expectEqual(freed, failing.freed_bytes);
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
    failing.fail_index = std.math.maxInt(usize);
    try run.finish();
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "R16-borrow compatibility owner preserves shutdown drain and accepts actual cross-thread return" {
    const bytes = try f.source.build(a); defer a.free(bytes);
    const control = try f.audio.ControlRuntime.create(a); defer a.destroy(control);
    const renderer = try a.create(f.audio.RuntimeRenderer); defer a.destroy(renderer);
    renderer.* = f.audio.RuntimeRenderer.init(control, 48000);
    const owner = try music.MusicRuntime.create(a, control, renderer, bytes, .{});
    var backend = try f.audio.RuntimeOfflineBackend.init(renderer, 256, 2);
    const lease = try owner.acquireSound(owner.bankGeneration(), f.source.sound_sfx);
    try owner.beginShutdown();
    try std.testing.expectError(error.RuntimeStopped, owner.acquireSound(owner.bankGeneration(), f.source.sound_sfx));
    _ = try control.controlTick(f.audio.runtime.max_control_drain);
    const output = try backend.renderFrames(a, 512); a.free(output);
    try std.testing.expectError(error.DrainPending, owner.destroyQuiescent());
    try std.testing.expectEqual(@as(u32, 1), (try borrowed.owner(owner, f.source.sound_sfx)).references);
    const thread = try std.Thread.spawn(.{}, releaseElsewhere, .{lease});
    thread.join();
    try std.testing.expectEqual(@as(u32, 1), (try borrowed.snapshot(owner)).returned_uncollected);
    const report = try owner.destroyQuiescent();
    try std.testing.expectEqual(@as(u64, 0), report.sample_leases);
    try std.testing.expectEqual(@as(u64, 0), report.live_instances);
    // owner, its generations and anchor are gone; no token use after this point.
}
