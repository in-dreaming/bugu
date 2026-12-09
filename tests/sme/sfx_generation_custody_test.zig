//! Genuine source-generation and foreign destination Control/Render consumers.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const rt = f.audio.runtime;
const t = std.testing;
const a = t.allocator;
const registry = f.music.MusicRuntime.RegistryTesting;
fn create(context: u64, tracked: bool) !*f.Run {
    const run = try f.Run.create(.{ .context = context, .control_driver = .integrated, .sfx_generation_custody = if (tracked) .bounded_v1 else .untracked });
    errdefer run.finish() catch unreachable;
    try run.load();
    return run;
}
fn sample(run: *f.Run) *rt.SampleOwner { return &run.owner.generation.?.owners[f.source.sound_sfx_index]; }
fn envelopes(run: *f.Run) !u64 { return (try registry.entry(run.owner, (try registry.view(run.owner)).active.?)).play_envelopes; }
fn clearSnapshots(run: *f.Run) !void { for (0..rt.snapshot_count + 1) |_| try run.pump(); }
fn stop(run: *f.Run, instance: rt.InstanceHandle) !void {
    try run.control.submitStop(.{ .instance = instance, .fade_frames = 8 });
    try run.pump();
    // Delivery of buffered PCM does not execute the newly submitted stop.
    // Drain the exact existing adapter remainder, then demand a new callback.
    const before = run.renderer.renderFrame();
    const pending = run.backend.adapter.accounting().pending_frames;
    const pcm = try run.render(@intCast(pending + 64)); a.free(pcm);
    try t.expectEqual(before + run.backend.adapter.quantum_frames, run.renderer.renderFrame());
    try clearSnapshots(run);
}
fn directPrefix192(run: *f.Run) !void {
    try t.expectEqual(@as(u64, 0), run.renderer.renderFrame());
    try t.expectEqual(@as(u64, 0), run.backend.adapter.accounting().pending_frames);
    var prefix: [192 * 2]f32 = undefined;
    run.renderer.render(&prefix, 192, 2);
    try t.expectEqual(@as(u64, 192), run.renderer.renderFrame());
    try t.expectEqual(@as(u64, 0), run.backend.adapter.accounting().pending_frames);
}
fn activeCells(anchor: *rt.PlayCustodyAnchor) u32 {
    var n: u32 = 0;
    for (&anchor.cells) |*cell| n += @intFromBool(cell.state.load(.acquire) & 7 != 0);
    return n;
}
fn bit(role: rt.play_custody.Role) u8 { return @as(u8, 1) << @intFromEnum(role); }

test "R16 SFX explicit source binding funds bounded envelopes and accounts actual anchor allocation once" {
    const run = try create(101, true); defer run.finish() catch unreachable;
    const generation = run.owner.generation.?;
    const anchor = generation.play_custody.?;
    try t.expect(sample(run).play_custody == anchor);
    try t.expectEqual(run.bank.?.context, anchor.source.context);
    try t.expectEqual(generation.loaded.metadata.generation, anchor.source.authored_generation);
    try t.expectEqual(run.bank.?.asset_generation, anchor.source.runtime_generation);
    try t.expectEqual(@as(u64, rt.play_custody.capacity), try envelopes(run));
    try t.expectEqual(@as(u32, 0), activeCells(anchor));
    const memory = try run.owner.memoryUsageV1();
    const view = try registry.view(run.owner);
    const entry = try registry.entry(run.owner, view.active.?);
    try t.expectEqual(entry.retained_bytes + view.shared_storage_bytes, memory.observedRetainedBytes());
    try t.expect(memory.control_state_bytes >= @sizeOf(rt.PlayCustodyAnchor));
    try t.expectError(error.OwnershipPending, run.owner.generations.withdraw(view.active.?));
}

test "R16 unregistered raw SFX keeps its original admission and exact audible PCM" {
    const tracked = try create(102, true); defer tracked.finish() catch unreachable;
    const reference = try create(103, false); defer reference.finish() catch unreachable;
    try t.expect(sample(reference).play_custody == null);
    const first = try tracked.control.submitNewPlay(sample(tracked), .{ .loop = true });
    const second = try reference.control.submitNewPlay(sample(reference), .{ .loop = true });
    try tracked.pump(); try reference.pump();
    const actual = try tracked.render(1536); defer a.free(actual);
    const expected = try reference.render(1536); defer a.free(expected);
    try t.expect(f.peak(actual) > 0.001 and f.peak(expected) > 0.001);
    try t.expectEqualSlices(f32, expected, actual);
    try stop(tracked, first); try stop(reference, second);
    try t.expectEqual(@as(u32, 1), sample(tracked).referenceCount());
    try t.expectEqual(@as(u32, 0), activeCells(tracked.owner.generation.?.play_custody.?));
}

test "R16 actual SFX ingress transfers distinct desired journal snapshot and Render roles" {
    const run = try create(104, true); defer run.finish() catch unreachable;
    const anchor = run.owner.generation.?.play_custody.?;
    const instance = try run.control.submitNewPlay(sample(run), .{ .loop = true });
    try t.expectEqual(@as(u32, 1), activeCells(anchor));
    try t.expectEqual(@as(u32, 2), sample(run).referenceCount());
    try run.pump();
    const token = run.control.desired[instance.index].custody.?;
    const mask = anchor.cells[token.cell].live_role_mask.load(.acquire);
    try t.expect(mask & bit(.desired) != 0 and mask & bit(.journal) != 0);
    const pcm = try run.render(128); a.free(pcm);
    const after = anchor.cells[token.cell].live_role_mask.load(.acquire);
    try t.expect(after & bit(.journal) == 0 and after & bit(.render) != 0);
    try stop(run, instance);
    try t.expectEqual(@as(u32, 0), activeCells(anchor));
    try t.expect(!token.releasePhysical()); // Anchor still belongs to live generation.
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
}

test "R16 raw source owner after real source closure rejects without destination reservation leakage" {
    const source = try create(105, true); defer source.finish() catch unreachable;
    const destination = try create(106, false); defer destination.finish() catch unreachable;
    const lease = try source.owner.acquireSoundV1(source.bank.?, f.source.sound_sfx);
    defer lease.release();
    try t.expectError(error.DrainPending, source.owner.unloadBank(source.bank.?));
    const refs = lease.owner.referenceCount();
    const instances = destination.control.telemetry().live_instances;
    try t.expectError(error.RuntimeStopped, destination.control.submitNewPlay(lease.owner, .{}));
    try t.expectEqual(refs, lease.owner.referenceCount());
    try t.expectEqual(instances, destination.control.telemetry().live_instances);
    try t.expectEqual(@as(u64, 0), (try source.owner.drainStatusV1()).play_envelope_reservations);
}

const PausedProducer = struct {
    destination: *rt.ControlRuntime,
    owner: *rt.SampleOwner,
    entered: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    instance: ?rt.InstanceHandle = null,
    failure: ?anyerror = null,
    fn hook(raw: *anyopaque, stage: rt.IngressQueueStageForTesting, command: rt.Command) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (stage != .reserved or command != .play) return;
        self.entered.store(true, .release);
        while (!self.proceed.load(.acquire)) std.atomic.spinLoopHint();
    }
    fn call(self: *@This()) void {
        defer self.finished.store(true, .release);
        self.instance = self.destination.submitNewPlay(self.owner, .{ .loop = true }) catch |err| { self.failure = err; return; };
    }
};
test "R16 source closure waits for genuinely entered foreign producer before actual MPSC publication" {
    const source = try create(107, true); defer source.finish() catch unreachable;
    const destination = try create(108, false); defer destination.finish() catch unreachable;
    const lease = try source.owner.acquireSoundV1(source.bank.?, f.source.sound_sfx);
    var returned = false; defer if (!returned) lease.release();
    var paused: PausedProducer = .{ .destination = destination.control, .owner = lease.owner };
    destination.control.normal.test_hook = .{ .context = &paused, .call = PausedProducer.hook };
    defer destination.control.normal.test_hook = null;
    const thread = try std.Thread.spawn(.{}, PausedProducer.call, .{&paused});
    var joined = false; defer if (!joined) { paused.proceed.store(true, .release); thread.join(); };
    while (!paused.entered.load(.acquire) and !paused.finished.load(.acquire)) std.atomic.spinLoopHint();
    try t.expect(paused.entered.load(.acquire));
    try t.expectError(error.DrainPending, source.owner.unloadBank(source.bank.?));
    const status = try source.owner.drainStatusV1();
    try t.expectEqual(@as(u64, 1), status.play_active_producers);
    try t.expectEqual(@as(u64, rt.play_custody.capacity), status.play_envelope_reservations);
    try source.pump(); try t.expect(source.owner.generation != null);
    paused.proceed.store(true, .release); thread.join(); joined = true;
    if (paused.failure) |err| return err;
    destination.control.normal.test_hook = null;
    try destination.pump();
    const pcm = try destination.render(256); defer a.free(pcm); try t.expect(f.peak(pcm) > 0.001);
    lease.release(); returned = true;
    try source.pump(); try t.expect(source.owner.generation != null);
    try stop(destination, paused.instance.?);
    try source.pump(); try t.expect(source.owner.generation == null);
}

test "R16 foreign reader-held destination snapshot retains source generation after real voice return" {
    const source = try create(109, true); defer source.finish() catch unreachable;
    const destination = try create(110, false); defer destination.finish() catch unreachable;
    const lease = try source.owner.acquireSoundV1(source.bank.?, f.source.sound_sfx);
    var returned = false; defer if (!returned) lease.release();
    const instance = try destination.control.submitNewPlay(lease.owner, .{ .loop = true });
    try destination.pump();
    const snapshot = destination.control.acquireSnapshot();
    var read_returned = false; defer if (!read_returned) snapshot.release();
    const token = snapshot.snapshot.voices[0].custody.?;
    try t.expectEqual(source.bank.?.context, token.anchor.source.context);
    const pcm = try destination.render(256); a.free(pcm);
    try t.expectError(error.DrainPending, source.owner.unloadBank(source.bank.?));
    lease.release(); returned = true;
    try stop(destination, instance);
    try source.pump(); try t.expect(source.owner.generation != null);
    try t.expectEqual(@as(u64, rt.play_custody.capacity), try envelopes(source));
    try t.expectEqual(@as(u8, bit(try rt.play_custody.snapshotRole(snapshot.slot_index))), token.anchor.cells[token.cell].live_role_mask.load(.acquire));
    snapshot.release(); read_returned = true;
    try source.pump(); try t.expect(source.owner.generation != null); // Reader return alone does not release PCM.
    try clearSnapshots(destination);
    try source.pump(); try t.expect(source.owner.generation == null);
    // No stale token operation after actual source/anchor destruction.
}

const PausedReturn = struct {
    renderer: *rt.RuntimeRenderer,
    entered: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    observation: ?rt.RuntimeRenderer.PlayReleaseObservation = null,
    output: [64 * 2]f32 = undefined,
    fn hook(raw: *anyopaque, observed: rt.RuntimeRenderer.PlayReleaseObservation) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.observation = observed;
        self.entered.store(true, .release);
        while (!self.proceed.load(.acquire)) std.atomic.spinLoopHint();
    }
    fn call(self: *@This()) void {
        self.renderer.render(&self.output, 64, 2);
        self.finished.store(true, .release);
    }
};
test "R16 SFX actual logical completion cannot return source funding before final Render PCM release" {
    const run = try create(111, true); defer run.finish() catch unreachable;
    const instance = try run.control.submitNewPlay(sample(run), .{ .loop = true });
    try run.pump(); try directPrefix192(run);
    try run.control.submitStop(.{ .instance = instance, .fade_frames = 8 }); try run.pump();
    var paused: PausedReturn = .{ .renderer = run.renderer };
    run.renderer.test_play_release_hook = .{ .context = &paused, .call = PausedReturn.hook };
    defer run.renderer.test_play_release_hook = null;
    const thread = try std.Thread.spawn(.{}, PausedReturn.call, .{&paused});
    var joined = false; defer if (!joined) { paused.proceed.store(true, .release); thread.join(); };
    while (!paused.entered.load(.acquire) and !paused.finished.load(.acquire)) std.atomic.spinLoopHint();
    try t.expect(paused.entered.load(.acquire));
    try clearSnapshots(run);
    const completed = run.control.pollCompletion() orelse return error.MissingCompletion;
    try t.expect(completed.instance.eql(instance) and completed.reason == .stopped);
    try t.expect(!run.control.desired[instance.index].active);
    const token = paused.observation.?.token;
    try t.expectEqual(@as(u8, bit(.render)), token.anchor.cells[token.cell].live_role_mask.load(.acquire));
    try t.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    try t.expectEqual(@as(u64, rt.play_custody.capacity), try envelopes(run));
    try t.expectEqual(@as(u32, 2), sample(run).referenceCount());
    paused.proceed.store(true, .release); thread.join(); joined = true;
    run.renderer.test_play_release_hook = null;
    try run.pump(); try t.expect(run.owner.generation == null);
    // Reference uses the same actual callback partition and stop; frame192 is
    // a genuine source pulse, so this tail contains nonzero audible samples.
    const reference = try create(112, false); defer reference.finish() catch unreachable;
    const wanted = try reference.control.submitNewPlay(sample(reference), .{ .loop = true });
    try reference.pump(); try directPrefix192(reference);
    try reference.control.submitStop(.{ .instance = wanted, .fade_frames = 8 }); try reference.pump();
    var expected: [64 * 2]f32 = undefined; reference.renderer.render(&expected, 64, 2);
    try t.expect(f.peak(&expected) > 0.001 and f.peak(&paused.output) > 0.001);
    try t.expectEqualSlices(f32, &expected, &paused.output);
}

test "R16 real full normal ingress rolls back the source cell PCM and newly reserved destination instance" {
    const run = try create(113, true); defer run.finish() catch unreachable;
    const before = try run.owner.memoryUsageV1();
    for (0..rt.normal_command_capacity) |_| try run.control.submitBus(.{ .bus = .sfx, .gain = 1, .ramp_frames = 0 });
    try t.expectError(error.CommandQueueFull, run.control.submitNewPlay(sample(run), .{}));
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
    try t.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
    try t.expectEqual(@as(u64, 0), (try run.owner.drainStatusV1()).play_active_producers);
    try run.pump();
    try t.expectEqual(@as(u32, 0), activeCells(run.owner.generation.?.play_custody.?));
    try t.expectEqual(before, try run.owner.memoryUsageV1());
}

test "R16 duplicate real ingress consumes bounded independent envelopes and failed claim acquires no PCM" {
    const run = try create(114, true); defer run.finish() catch unreachable;
    const instance = try run.control.reserveInstance();
    for (0..rt.play_custody.capacity) |_| try run.control.submitPlay(.{ .instance = instance, .owner = sample(run), .params = .{ .loop = true } });
    try t.expectEqual(@as(u32, rt.play_custody.capacity), activeCells(run.owner.generation.?.play_custody.?));
    try t.expectEqual(@as(u32, rt.play_custody.capacity + 1), sample(run).referenceCount());
    try t.expectError(error.CommandQueueFull, run.control.submitPlay(.{ .instance = instance, .owner = sample(run), .params = .{} }));
    try t.expectEqual(@as(u32, rt.play_custody.capacity + 1), sample(run).referenceCount());
    for (0..4) |_| try run.pump();
    try t.expectEqual(@as(u32, 1), activeCells(run.owner.generation.?.play_custody.?));
    const pcm = try run.render(128); a.free(pcm); try stop(run, instance);
    try t.expectEqual(@as(u32, 0), activeCells(run.owner.generation.?.play_custody.?));
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
}

test "R16 all actual funded cell incarnations exhausted reject without wrap or source retain" {
    const run = try create(115, true); defer run.finish() catch unreachable;
    const anchor = run.owner.generation.?.play_custody.?;
    // White-box placement at the bounded counter edge, not 2^61 executions.
    for (&anchor.cells) |*cell| cell.state.store(rt.play_custody.max_incarnation << 3, .release);
    try t.expectError(error.CommandQueueFull, run.control.submitNewPlay(sample(run), .{}));
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
    try t.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
    for (&anchor.cells) |*cell| try t.expectEqual(rt.play_custody.max_incarnation << 3, cell.state.load(.acquire));
}

test "R16 all desired role incarnations exhausted reject real submissions without reuse" {
    const run = try create(116, true); defer run.finish() catch unreachable;
    const anchor = run.owner.generation.?.play_custody.?;
    for (&anchor.cells) |*cell| cell.roles[@intFromEnum(rt.play_custody.Role.desired)].store((rt.play_custody.max_incarnation << 3) | 4, .release);
    try t.expectError(error.CommandQueueFull, run.control.submitNewPlay(sample(run), .{}));
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
    try t.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
    for (&anchor.cells) |*cell| {
        try t.expectEqual(@as(u8, 0), cell.live_role_mask.load(.acquire));
        try t.expectEqual((rt.play_custody.max_incarnation << 3) | 4, cell.roles[@intFromEnum(rt.play_custody.Role.desired)].load(.acquire));
    }
}

test "R16 stale returned snapshot token cannot release a newer actual role in the same play envelope" {
    const run = try create(117, true); defer run.finish() catch unreachable;
    const instance = try run.control.submitNewPlay(sample(run), .{ .loop = true }); try run.pump();
    const first = run.control.acquireSnapshot();
    const stale = first.snapshot.voices[0].custody.?; first.release();
    for (0..rt.snapshot_count) |_| try run.pump();
    const current = run.control.acquireSnapshot(); defer current.release();
    const newer = current.snapshot.voices[0].custody.?;
    try t.expectEqual(stale.cell, newer.cell); try t.expectEqual(stale.role, newer.role);
    try t.expect(newer.role_incarnation > stale.role_incarnation);
    const refs = sample(run).referenceCount();
    try t.expect(!stale.releasePhysical());
    try t.expectEqual(refs, sample(run).referenceCount());
    const pcm = try run.render(128); a.free(pcm); try stop(run, instance);
}

fn scheduledPlay(run: *f.Run, instance: rt.InstanceHandle, owner: *rt.SampleOwner, frame: u64, id: u64) rt.ScheduledCommand {
    return .{ .identity = .{ .command_id = id, .group_id = id, .phase_order = 0, .execute_frame = frame, .token = .{
        .context = @enumFromInt(run.bank.?.context), .asset_generation = @enumFromInt(run.bank.?.asset_generation), .transport_epoch = @enumFromInt(run.owner.generation.?.transport.transport_epoch), .plan_id = @enumFromInt(id), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1),
    } }, .payload = .{ .play = .{ .instance = instance, .owner = owner, .params = .{ .loop = true } } } };
}
test "R16 real prepared scheduled SFX cancellation returns distinct block and desired source roles" {
    const run = try create(118, true); defer run.finish() catch unreachable;
    const instance = try run.control.reserveInstance(); const frame = try run.control.earliestPlanFrame();
    const block = try run.control.prepareSchedule(frame, frame + 1, &.{scheduledPlay(run, instance, sample(run), frame, 1)});
    const token = run.control.desired[instance.index].custody.?;
    try t.expectEqual(@as(u8, bit(.desired) | bit(.prepared_block)), token.anchor.cells[token.cell].live_role_mask.load(.acquire));
    try t.expect((try run.control.cancelSchedule(.{ .target = block, .requested_frame = run.renderer.renderFrame() })) == null);
    try run.control.releaseSchedule(block); try run.pump();
    try t.expectEqual(@as(u32, 0), activeCells(run.owner.generation.?.play_custody.?));
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
    try t.expectEqual(@as(u64, 0), run.renderer.callObservation().sequence);
}

test "R16 foreign scheduled playback keeps source custody through actual block acknowledgement and Render drain" {
    const source = try create(119, true); defer source.finish() catch unreachable;
    const destination = try create(120, false); defer destination.finish() catch unreachable;
    const lease = try source.owner.acquireSoundV1(source.bank.?, f.source.sound_sfx);
    var returned = false; defer if (!returned) lease.release();
    const instance = try destination.control.reserveInstance(); const frame = try destination.control.earliestPlanFrame();
    const block = try destination.control.prepareSchedule(frame, frame + 1, &.{scheduledPlay(destination, instance, lease.owner, frame, 1)});
    try destination.control.submitSchedule(block); try destination.pump();
    const pcm = try destination.render(@intCast(frame + 256)); defer a.free(pcm); try t.expect(f.peak(pcm) > 0.001);
    try destination.pump(); const result = (try destination.control.scheduleResult(block)).?;
    try t.expect(result.receipts[0].result == .success);
    try destination.control.releaseSchedule(block);
    try t.expectError(error.DrainPending, source.owner.unloadBank(source.bank.?));
    lease.release(); returned = true; try source.pump(); try t.expect(source.owner.generation != null);
    try stop(destination, instance); try source.pump(); try t.expect(source.owner.generation == null);
}

fn createWithAllocator(allocator: std.mem.Allocator) !*f.Run {
    const control = try rt.ControlRuntime.create(a); errdefer a.destroy(control);
    const renderer = try a.create(rt.RuntimeRenderer); errdefer a.destroy(renderer);
    renderer.* = rt.RuntimeRenderer.init(control, 48000);
    const run = try a.create(f.Run); errdefer a.destroy(run);
    const backend = try f.audio.RuntimeOfflineBackend.init(renderer, 256, 2);
    const owner = try f.music.MusicRuntime.createV1(allocator, control, renderer, .{ .context = 121, .control_driver = .integrated, .sfx_generation_custody = .bounded_v1 });
    run.* = .{ .control = control, .renderer = renderer, .owner = owner, .backend = backend };
    return run;
}
test "R16 actual Control anchor allocation failure rolls back Worker-owned loaded bytes before adoption" {
    var failing = std.testing.FailingAllocator.init(a, .{});
    const run = try createWithAllocator(failing.allocator());
    var finished = false; defer if (!finished) { failing.fail_index = std.math.maxInt(usize); run.finish() catch unreachable; };
    const bytes = try f.source.build(a); defer a.free(bytes);
    const ticket = try run.owner.loadBank(bytes); try t.expect(try run.owner.workerOneV1());
    failing.fail_index = failing.alloc_index;
    const status = try run.owner.pollLoad(ticket);
    try t.expect(status == .failed and status.failed == .out_of_memory);
    try t.expect(run.owner.generation == null);
    try t.expectEqual(@as(usize, 0), (try registry.view(run.owner)).count);
    failing.fail_index = std.math.maxInt(usize); try run.owner.acknowledgeLoad(ticket);
    try run.finish(); finished = true;
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "R16 public source shutdown retains admitted foreign ingress and permits its real derivative pins" {
    const source = try create(122, true); defer source.finish() catch unreachable;
    const destination = try create(123, false); defer destination.finish() catch unreachable;
    const lease = try source.owner.acquireSoundV1(source.bank.?, f.source.sound_sfx);
    var returned = false; defer if (!returned) lease.release();
    const instance = try destination.control.submitNewPlay(lease.owner, .{ .loop = true });
    lease.release(); returned = true;
    try source.owner.shutdown(); for (0..3) |_| try source.pump();
    const quiet = try source.render(256); a.free(quiet); try source.pump();
    try t.expectError(error.DrainPending, source.owner.destroyQuiescent());
    try t.expect(sample(source).retired.load(.acquire));
    try t.expectEqual(@as(u64, rt.play_custody.capacity), try envelopes(source));
    // The genuine admitted ingress role, not a new external retain, authorizes
    // destination journal/snapshot/Render pins after source acquisition closes.
    try destination.pump(); const pcm = try destination.render(256); defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0.001);
    try stop(destination, instance);
    // Source finish acquires final returns before destroying PCM and anchor.
}

test "R16 retired physical source retain failure cancels actual reserved envelope without a PCM release" {
    const run = try create(124, true); defer run.finish() catch unreachable;
    const lease = try run.owner.acquireSoundV1(run.bank.?, f.source.sound_sfx);
    defer lease.release();
    lease.owner.retire(); // The genuine borrowed reference keeps this owner alive.
    const before = lease.owner.referenceCount();
    try t.expectError(error.InvalidState, run.control.submitNewPlay(lease.owner, .{}));
    try t.expectEqual(before, lease.owner.referenceCount());
    try t.expectEqual(@as(u32, 0), activeCells(run.owner.generation.?.play_custody.?));
    try t.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
    try t.expectEqual(@as(u64, 0), (try run.owner.drainStatusV1()).play_active_producers);
}

test "R16 real scheduled multi-command retain failure rolls back every earlier source role" {
    const run = try create(125, true); defer run.finish() catch unreachable;
    var rejected = try rt.SampleOwner.init(&.{1}); rejected.retire();
    const first = try run.control.reserveInstance(); defer stop(run, first) catch unreachable;
    const second = try run.control.reserveInstance(); defer stop(run, second) catch unreachable;
    const frame = try run.control.earliestPlanFrame();
    var later = scheduledPlay(run, second, &rejected, frame, 1); later.identity.command_id = 2;
    const commands = [_]rt.ScheduledCommand{ scheduledPlay(run, first, sample(run), frame, 1), later };
    const before = try run.owner.memoryUsageV1();
    try t.expectError(error.InvalidState, run.control.prepareSchedule(frame, frame + 1, &commands));
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
    try t.expect(!run.control.desired[first.index].active and !run.control.desired[second.index].active);
    try run.pump();
    try t.expectEqual(@as(u32, 0), activeCells(run.owner.generation.?.play_custody.?));
    try t.expectEqual(before, try run.owner.memoryUsageV1());
    try t.expectEqual(@as(u64, 0), (try run.owner.drainStatusV1()).play_active_producers);
}

test "R16 journal incarnation exhaustion rejects real Control handoff and returns ingress ownership" {
    const run = try create(126, true); defer run.finish() catch unreachable;
    const anchor = run.owner.generation.?.play_custody.?;
    for (&anchor.cells) |*cell| cell.roles[@intFromEnum(rt.play_custody.Role.journal)].store((rt.play_custody.max_incarnation << 3) | 4, .release);
    const instance = try run.control.submitNewPlay(sample(run), .{});
    try t.expectError(error.InvalidState, run.pump());
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
    try t.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
    const result = run.control.pollCompletion() orelse return error.MissingCompletion;
    try t.expect(result.instance.eql(instance) and result.reason == .rejected);
    try run.pump(); try t.expectEqual(@as(u32, 0), activeCells(anchor));
    for (&anchor.cells) |*cell| try t.expectEqual((rt.play_custody.max_incarnation << 3) | 4, cell.roles[@intFromEnum(rt.play_custody.Role.journal)].load(.acquire));
}

test "R16 real Render completion capacity failure preserves exact PCM role until retry succeeds once" {
    const run = try create(127, true); defer run.finish() catch unreachable;
    const instance = try run.control.submitNewPlay(sample(run), .{ .loop = true });
    try run.pump(); try directPrefix192(run);
    const token = run.control.desired[instance.index].custody.?;
    try run.control.submitStop(.{ .instance = instance, .fade_frames = 8 }); try run.pump();
    const before = sample(run).referenceCount();
    const queue = &run.control.render_completions;
    const read = queue.read_position.load(.acquire); const write = queue.write_position.load(.acquire);
    try t.expectEqual(read, write);
    // Capacity fault injection only, with Control quiescent. No fabricated
    // completion is consumed; original positions are restored before any pump.
    queue.write_position.store(read +% rt.max_instances, .release);
    var restored = false; defer if (!restored) { queue.read_position.store(read, .release); queue.write_position.store(write, .release); };
    var tail: [64 * 2]f32 = undefined; run.renderer.render(&tail, 64, 2);
    try t.expect(f.peak(&tail) > 0.001);
    try t.expectEqual(before, sample(run).referenceCount());
    try t.expectEqual(@as(u64, 1), run.control.telemetry().render_pins);
    try t.expect(token.anchor.cells[token.cell].live_role_mask.load(.acquire) & bit(.render) != 0);
    try t.expect(run.control.telemetry().completion_overflow > 0);
    queue.read_position.store(read, .release); queue.write_position.store(write, .release); restored = true;
    var retry: [2]f32 = undefined; run.renderer.render(&retry, 1, 2);
    try t.expectEqual(before - 1, sample(run).referenceCount());
    try t.expectEqual(@as(u64, 0), run.control.telemetry().render_pins);
    try t.expect(token.anchor.cells[token.cell].live_role_mask.load(.acquire) & bit(.render) == 0);
    const after = sample(run).referenceCount(); run.renderer.render(&retry, 1, 2);
    try t.expectEqual(after, sample(run).referenceCount());
    try clearSnapshots(run);
    const result = run.control.pollCompletion() orelse return error.MissingCompletion;
    try t.expect(result.instance.eql(instance) and result.reason == .stopped);
    try t.expect(run.control.pollCompletion() == null);
    try t.expectEqual(@as(u32, 0), activeCells(token.anchor));
}

test "R16 abort of a real staged generation retains candidate PCM and funding for foreign playback" {
    const source = try create(128, true); defer source.finish() catch unreachable;
    const destination = try create(129, false); defer destination.finish() catch unreachable;
    const replacement_source = try std.mem.replaceOwned(u8, a, f.source.source, "generation=26", "generation=27"); defer a.free(replacement_source);
    const bytes = try f.source.buildSource(a, replacement_source); defer a.free(bytes);
    const stage = f.music.MusicRuntime.ReloadTesting;
    const baseline = try source.owner.memoryUsageV1();
    const ticket = try stage.begin(source.owner, source.bank.?, bytes);
    try t.expect(try source.owner.workerOneV1());
    const prepared = try stage.poll(source.owner, ticket); try t.expect(prepared == .assets_prepared);
    const candidate = source.owner.reload.candidate.?;
    const handle = candidate.registry_handle.?;
    const pcm_owner = &candidate.owners[f.source.sound_sfx_index];
    const instance = try destination.control.submitNewPlay(pcm_owner, .{ .loop = true });
    try destination.pump(); const pcm = try destination.render(256); defer a.free(pcm); try t.expect(f.peak(pcm) > 0.001);
    try t.expect((try stage.abort(source.owner, ticket)) == .pending);
    try t.expectEqual(@as(u64, rt.play_custody.capacity), (try registry.entry(source.owner, handle)).play_envelopes);
    try t.expectError(error.RuntimeStopped, destination.control.submitNewPlay(pcm_owner, .{}));
    try source.pump(); try t.expect(source.owner.reload.candidate == candidate);
    try stop(destination, instance);
    const terminal = try stage.poll(source.owner, ticket); try t.expect(terminal == .aborted);
    try t.expectError(error.InvalidHandle, registry.entry(source.owner, handle));
    try t.expectEqual(baseline, try source.owner.memoryUsageV1());
    try stage.acknowledge(source.owner, ticket);
}

// Focused typed-anchor consumer over real source PCM. This does not publish a
// runtime command or manufacture a generation credit; its caller already owns
// the real funded source generation until every primitive reference is returned.
fn directPhysical(anchor: *rt.PlayCustodyAnchor, owner: *rt.SampleOwner, destination: rt.play_custody.Destination) !rt.PlayCustodyAnchor.Token {
    const producer = try anchor.enter(); defer producer.leave();
    const reserved = try producer.reserve(owner, destination);
    errdefer reserved.cancel();
    try owner.retain();
    return reserved.publish();
}

const DuplicateReturn = struct {
    token: rt.PlayCustodyAnchor.Token,
    start: *std.atomic.Value(bool),
    winners: *std.atomic.Value(u32),
    fn call(self: @This()) void {
        while (!self.start.load(.acquire)) std.atomic.spinLoopHint();
        if (self.token.releasePhysical()) _ = self.winners.fetchAdd(1, .monotonic);
    }
};
test "R16 source anchor duplicate contenders return one real reference while independent anchor lifetime is held" {
    const run = try create(130, true); defer run.finish() catch unreachable;
    const anchor = run.owner.generation.?.play_custody.?;
    // Direct typed-anchor consumer, not fabricated ingress or Render receipt.
    // The live source generation owns the anchor through every thread join.
    const token = try directPhysical(anchor, sample(run), .{ .control = run.control, .instance_index = 0, .instance_generation = 1, .reservation = 1 });
    defer _ = token.releasePhysical(); // Independent generation still owns anchor.
    var start: std.atomic.Value(bool) = .init(false); var winners: std.atomic.Value(u32) = .init(0);
    var threads: [16]std.Thread = undefined; var count: usize = 0;
    defer { start.store(true, .release); for (threads[0..count]) |thread| thread.join(); }
    for (&threads) |*thread| { thread.* = try std.Thread.spawn(.{}, DuplicateReturn.call, .{DuplicateReturn{ .token = token, .start = &start, .winners = &winners }}); count += 1; }
    start.store(true, .release);
    for (threads[0..count]) |thread| thread.join(); count = 0;
    try t.expectEqual(@as(u32, 1), winners.load(.acquire));
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
    try run.pump(); try t.expectEqual(@as(u32, 0), activeCells(anchor));
    try t.expect(!token.releasePhysical()); // Supported stale probe: anchor still alive.
}

const BatchReturn = struct {
    tokens: []const rt.PlayCustodyAnchor.Token,
    start: *std.atomic.Value(bool),
    completed: *std.atomic.Value(u32),
    failed: *std.atomic.Value(bool),
    fn call(self: @This()) void {
        while (!self.start.load(.acquire)) std.atomic.spinLoopHint();
        for (self.tokens) |token| {
            if (!token.releasePhysical()) self.failed.store(true, .release);
            _ = self.completed.fetchAdd(1, .release);
        }
    }
};
test "R16 all funded source anchor cells return concurrently with actual serialized Control collection and reuse" {
    const run = try create(131, true); defer run.finish() catch unreachable;
    const anchor = run.owner.generation.?.play_custody.?;
    var tokens: [rt.play_custody.capacity]rt.PlayCustodyAnchor.Token = undefined;
    var initialized: usize = 0;
    defer for (tokens[0..initialized]) |token| { _ = token.releasePhysical(); };
    for (&tokens, 0..) |*token, i| {
        token.* = try directPhysical(anchor, sample(run), .{ .control = run.control, .instance_index = @intCast(i), .instance_generation = 1, .reservation = i + 1 });
        initialized += 1;
    }
    try t.expectEqual(@as(u32, rt.play_custody.capacity + 1), sample(run).referenceCount());
    var start: std.atomic.Value(bool) = .init(false); var completed: std.atomic.Value(u32) = .init(0); var failed: std.atomic.Value(bool) = .init(false);
    var threads: [8]std.Thread = undefined; var count: usize = 0;
    defer { start.store(true, .release); for (threads[0..count]) |thread| thread.join(); }
    for (&threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, BatchReturn.call, .{BatchReturn{ .tokens = tokens[i * 128 .. (i + 1) * 128], .start = &start, .completed = &completed, .failed = &failed }}); count += 1;
    }
    start.store(true, .release);
    var reused: usize = 0;
    while (completed.load(.acquire) != tokens.len) {
        try run.pump();
        const fresh = directPhysical(anchor, sample(run), .{ .control = run.control, .instance_index = 0, .instance_generation = 2, .reservation = 2048 }) catch |err| { if (err == error.CapacityExceeded) continue; return err; };
        try t.expect(fresh.releasePhysical()); reused += 1;
    }
    for (threads[0..count]) |thread| thread.join(); count = 0;
    try t.expect(!failed.load(.acquire));
    // Scheduling may finish all returns before the first loop iteration. Always
    // exercise a final genuine reuse; the earlier iterations are not assumed.
    try run.pump();
    const fresh = try directPhysical(anchor, sample(run), .{ .control = run.control, .instance_index = 0, .instance_generation = 2, .reservation = 2049 });
    defer _ = fresh.releasePhysical();
    for (tokens) |stale| try t.expect(!stale.releasePhysical());
    try t.expect(fresh.releasePhysical()); reused += 1;
    try t.expect(reused >= 1); try run.pump();
    try t.expectEqual(@as(u32, 0), activeCells(anchor));
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
    try t.expectEqual(@as(u64, rt.play_custody.capacity), try envelopes(run));
}

test "R16 raw submitted token copies confer no custody and genuine destination identity remains exact" {
    const source = try create(132, true); defer source.finish() catch unreachable;
    const destination = try create(133, false); defer destination.finish() catch unreachable;
    const first = try source.control.submitNewPlay(sample(source), .{ .loop = true }); try source.pump();
    const copied = source.control.desired[first.index].custody.?;
    const second = try destination.control.reserveInstance();
    try destination.control.submitPlay(.{ .instance = second, .owner = sample(source), .params = .{ .loop = true }, .custody = copied, .block_custody = copied });
    try destination.pump();
    const actual = destination.control.desired[second.index].custody.?;
    try t.expect(actual.cell != copied.cell);
    const exact: rt.play_custody.Destination = .{ .control = destination.control, .instance_index = second.index, .instance_generation = second.generation, .reservation = destination.control.desired[second.index].reservation };
    try t.expect(actual.matches(sample(source), exact));
    var wrong = exact; wrong.control = source.control; try t.expect(!actual.matches(sample(source), wrong));
    wrong = exact; wrong.instance_generation +%= 1; try t.expect(!actual.matches(sample(source), wrong));
    wrong = exact; wrong.reservation += 1; try t.expect(!actual.matches(sample(source), wrong));
    try t.expect(!actual.matches(sample(destination), exact));
    const one = try source.render(256); a.free(one); const two = try destination.render(256); a.free(two);
    try stop(source, first); try stop(destination, second); try source.pump();
    try t.expectEqual(@as(u32, 0), activeCells(source.owner.generation.?.play_custody.?));
    try t.expectEqual(@as(u32, 1), sample(source).referenceCount());
}


test "R16 buffered offline delivery cannot execute stop until a genuine later Renderer callback" {
    const run = try create(134, true); defer run.finish() catch unreachable;
    const instance = try run.control.submitNewPlay(sample(run), .{ .loop = true });
    try run.pump();
    const prefix = try run.render(128); defer a.free(prefix);
    try t.expect(f.peak(prefix) > 0.001);
    try t.expectEqual(@as(u64, 256), run.renderer.renderFrame());
    try t.expectEqual(@as(u64, 128), run.backend.adapter.accounting().pending_frames);
    const token = run.control.desired[instance.index].custody.?;
    try run.control.submitStop(.{ .instance = instance, .fade_frames = 8 });
    try run.pump();
    const delivered = try run.render(64); defer a.free(delivered);
    // The original stop helper ended here. Its delivery did not call Render.
    try t.expectEqual(@as(u64, 256), run.renderer.renderFrame());
    try t.expectEqual(@as(u64, 64), run.backend.adapter.accounting().pending_frames);
    try t.expectEqual(@as(u64, 1), run.control.telemetry().render_pins);
    try t.expect(token.anchor.cells[token.cell].live_role_mask.load(.acquire) & bit(.render) != 0);
    try t.expect(run.control.desired[instance.index].active);
    try t.expect(run.control.pollCompletion() == null);
    const rest = try run.render(64 + 64); defer a.free(rest);
    try t.expectEqual(@as(u64, 512), run.renderer.renderFrame());
    try t.expectEqual(@as(u64, 0), run.control.telemetry().render_pins);
    try clearSnapshots(run);
    const completed = run.control.pollCompletion() orelse return error.MissingCompletion;
    try t.expect(completed.instance.eql(instance) and completed.reason == .stopped);
    try t.expectEqual(@as(u32, 0), activeCells(token.anchor));
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
}
