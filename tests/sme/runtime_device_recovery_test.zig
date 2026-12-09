//! Actual public backend loss -> host quiescence -> Control recovery.
//! Source banks, PCM, cancellation and phase receipts are never fabricated.
const std = @import("std");
const f = @import("sme-runtime-resident-fills-fixture");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const music = f.music;
const reload = music.ResidentReloadV1;
const t = std.testing;
const a = t.allocator;
const Maps = struct {
    map: reload.migration.MigrationMapV1,
    rules: reload.epoch_policy.RuntimeMigrationPolicyV1,
    fn init(old_bytes: []const u8, new_bytes: []const u8) !Maps {
        var old = try bank.MusicBank.load(a, old_bytes);
        defer old.deinit();
        var fresh = try bank.MusicBank.load(a, new_bytes);
        defer fresh.deinit();
        var old_states: [32]music.MusicStateId = undefined;
        var new_states: [32]music.MusicStateId = undefined;
        var old_segments: [32]music.SegmentId = undefined;
        var new_segments: [32]music.SegmentId = undefined;
        var old_selectors: [32]music.SegmentSelectorId = undefined;
        var new_selectors: [32]music.SegmentSelectorId = undefined;
        var states: [32]reload.migration.StateMapping = undefined;
        var segments: [32]reload.migration.SegmentMapping = undefined;
        var selectors: [32]reload.migration.SelectorMapping = undefined;
        var kinds: [32]reload.epoch_policy.Selector = undefined;
        for (old.tables.states, 0..) |row, i| {
            old_states[i] = @enumFromInt(row.key.id);
            states[i] = .{ .from = old_states[i], .to = old_states[i] };
        }
        for (fresh.tables.states, 0..) |row, i| new_states[i] = @enumFromInt(row.key.id);
        for (old.tables.segments, 0..) |row, i| {
            old_segments[i] = @enumFromInt(row.key.id);
            segments[i] = .{ .from = old_segments[i], .to = old_segments[i] };
        }
        for (fresh.tables.segments, 0..) |row, i| new_segments[i] = @enumFromInt(row.key.id);
        for (old.tables.selectors, 0..) |row, i| {
            old_selectors[i] = @enumFromInt(row.key.id);
            selectors[i] = .{ .from = old_selectors[i], .to = old_selectors[i] };
            kinds[i] = .{ .id = old_selectors[i], .stochastic = switch (row.kind) {
                .weighted_random, .shuffle, .no_repeat => true,
                else => false,
            } };
        }
        for (fresh.tables.selectors, 0..) |row, i| new_selectors[i] = @enumFromInt(row.key.id);
        const source: reload.migration.Inventory = .{ .states = old_states[0..old.tables.states.len], .segments = old_segments[0..old.tables.segments.len], .selectors = old_selectors[0..old.tables.selectors.len] };
        const context: reload.migration.ValidationContext = .{ .from_build_id = buildId(old.content_hash), .to_build_id = buildId(fresh.content_hash), .source = source, .target = .{ .states = new_states[0..fresh.tables.states.len], .segments = new_segments[0..fresh.tables.segments.len], .selectors = new_selectors[0..fresh.tables.selectors.len] }, .required = source };
        var map = try reload.migration.MigrationMapV1.init(a, .{ .from_build_id = context.from_build_id, .to_build_id = context.to_build_id, .required_capabilities = 15, .history_policy = .remap_exact, .states = states[0..old.tables.states.len], .segments = segments[0..old.tables.segments.len], .selectors = selectors[0..old.tables.selectors.len] }, context);
        errdefer map.deinit();
        const rules = try reload.epoch_policy.RuntimeMigrationPolicyV1.init(a, .{ .from_build_id = context.from_build_id, .to_build_id = context.to_build_id, .map_hash = map.content_hash, .required_capabilities = 0 }, &map, context, .{ .source = kinds[0..old.tables.selectors.len], .target = kinds[0..old.tables.selectors.len] }, null);
        return .{ .map = map, .rules = rules };
    }
    fn deinit(self: *Maps) void {
        self.map.deinit();
        self.rules.deinit();
    }
};
fn buildId(hash: [32]u8) u64 {
    return std.mem.readInt(u64, hash[0..8], .little) | 1;
}
const Sources = struct {
    divisor: i16,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        if (!std.mem.eql(u8, input.path, "mono.wav") or f.wav.len > limit) return error.SourceReadFailed;
        const bytes = try allocator.dupe(u8, f.wav);
        // Same actual CC0 PCM16 WAV and exact duration/layout. Source media is
        // scaled before the unchanged public media/compiler pipeline validates it.
        var offset: usize = 44;
        while (offset + 2 <= bytes.len) : (offset += 2) std.mem.writeInt(i16, bytes[offset..][0..2], @divTrunc(std.mem.readInt(i16, bytes[offset..][0..2], .little), self.divisor), .little);
        return bytes;
    }
};
fn build(divisor: i16, changed_topology: bool) ![]u8 {
    return buildConfigured(divisor, changed_topology, false);
}
fn buildConfigured(divisor: i16, changed_topology: bool, history: bool) ![]u8 {
    const original = try f.sourceText(a, .{});
    defer a.free(original);
    var text = if (changed_topology) try std.mem.replaceOwned(u8, a, original, "gain_db=-24", "gain_db=-23") else try a.dupe(u8, original);
    defer a.free(text);
    if (history) {
        for ([_][2][]const u8{
            .{ "id=\"source-selector\"\ncandidates={first=0,count=1}", "id=\"source-selector\"\nkind=\"sequence\"\nhistory_capacity=4\nexhaustion=\"reset\"\ncandidates={first=0,count=2}" },
            .{ "id=\"target-selector\"\ncandidates={first=1,count=1}", "id=\"target-selector\"\ncandidates={first=2,count=1}" },
            .{ "id=\"target-candidate\"\nsegment=\"target\"", "id=\"target-candidate\"\nsegment=\"target\"\nauthored_order=1\n[[candidates]]\nid=\"target-copy\"\nsegment=\"target\"\nauthored_order=2" },
        }) |replacement| {
            const changed = try std.mem.replaceOwned(u8, a, text, replacement[0], replacement[1]);
            a.free(text);
            text = changed;
        }
    }
    var sources: Sources = .{ .divisor = divisor };
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&registry);
    try @import("sme-selection-compiler").install(&registry);
    try @import("sme-transition-compiler").install(&registry);
    try @import("sme-bus-compiler").install(&registry);
    var result = try registry.buildSource(a, text);
    errdefer result.deinit();
    a.free(result.report.storage_decisions);
    return result.bytes;
}
fn create(bytes: []const u8, driver: f.Driver) !*f.Run {
    const run = try f.Run.create(.{ .kind = .offline, .control_driver = driver, .quantum_frames = 32 });
    errdefer run.finish() catch unreachable;
    const ticket = try run.owner.loadBank(bytes);
    try t.expect(try run.owner.workerOneV1());
    const loaded = try run.owner.pollLoad(ticket);
    try t.expect(loaded == .ready);
    run.bank = loaded.ready.bank;
    try run.owner.acknowledgeLoad(ticket);
    const pcm = try f.start(run);
    a.free(pcm);
    return run;
}
fn to(run: *f.Run, frame: u64) !void {
    if (run.renderer.renderFrame() < frame) try f.advance(run, @intCast(frame - run.renderer.renderFrame()));
}
fn prepared(run: *f.Run, bytes: []const u8, maps: *Maps, options: music.MusicReloadOptionsV1) !music.MusicRequestTicketV1 {
    const ticket = try run.owner.hotReloadV1(run.bank.?, bytes, &maps.map, &maps.rules, options);
    try t.expect(try run.owner.workerOneV1());
    try run.pump();
    return ticket;
}

fn snapshotPins(run: *f.Run, owner: *f.audio.runtime.SampleOwner) u32 {
    var count: u32 = 0;
    // Quiescent offline inspection of actual retained snapshot owners. A normal
    // Control publish can add one pin without changing the existing SFX voice.
    for (&run.control.snapshots) |*slot| {
        std.debug.assert(slot.readers.load(.acquire) == 0);
        for (slot.snapshot.voices[0..slot.snapshot.voice_count]) |voice| {
            if (voice.owner == owner) count += 1;
        }
    }
    return count;
}
fn account(run: *f.Run) !void {
    const value = run.backend.adapter.accounting();
    try t.expectEqual(value.generated_frames, value.submitted_frames + value.pending_frames + value.flushed_frames);
}
fn lose(run: *f.Run, policy: music.DeviceRecoveryPolicy) !music.DeviceRecoveryV1.Status {
    try t.expect(run.backend.signalLost());
    try t.expect(!run.backend.signalLost()); // full/coalesced callback cell
    try run.backend.serviceDeviceLoss(policy);
    // Resubmitting the SAME actual backend fact cannot overwrite its one
    // reserved Control slot. No generation/receipt/PCM state is synthesized.
    try t.expectError(error.CommandQueueFull, run.owner.enqueueDeviceLossV1(run.backend.loss.?, run.owner.device_event.?.token));
    const epoch = run.backend.adapter.device_epoch;
    try t.expectError(error.DrainPending, run.backend.reopen(epoch));
    try run.pump();
    const status = try run.owner.deviceRecoveryStatusV1();
    try t.expectEqual(epoch, status.device_epoch);
    try run.backend.reopen(epoch);
    return status;
}
fn recover(run: *f.Run) !music.DeviceRecoveryV1.Status {
    for (0..8) |_| {
        const status = try run.owner.deviceRecoveryStatusV1();
        if (status.stage == .recovered or status.stage == .policy_required or status.stage == .stopped) return status;
        if (status.restart_frame) |frame| try to(run, frame + 32) else try f.advance(run, 32);
        try run.pump();
    }
    return error.RecoveryDidNotFinish;
}
test "public device pending PCM loss restarts at a real legal bar and keeps raw SFX" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    for ([_]f.Driver{ .resident_split, .integrated }) |driver| {
        const run = try create(bytes, driver);
        defer run.finish() catch unreachable;
        const samples = [_]f32{0.125} ** 1024;
        var owner = try f.audio.runtime.SampleOwner.init(&samples);
        const instance = try run.control.reserveInstance();
        try run.control.submitPlay(.{ .instance = instance, .owner = &owner, .params = .{ .loop = true, .bus = .sfx, .gain = 1, .lowpass_hz = 24000, .pan = -1 } });
        try run.pump();
        // Ordinary voices have a real 128-frame startup ramp. Finish that
        // production ramp before using unity-gain PCM as the loss oracle.
        try f.advance(run, 128);
        const first = try run.render(1);
        a.free(first);
        const before = run.backend.adapter.accounting();
        try t.expect(before.pending_frames > 0);
        const render_frame = run.renderer.renderFrame();
        const sfx_before = for (run.renderer.voices) |voice| {
            if (voice.active and std.meta.eql(voice.instance, instance)) break voice;
        } else return error.MissingSfx;
        const cursor_before = run.renderer.mixer.voices[sfx_before.handle.index].cursor;
        const non_snapshot_refs = owner.referenceCount() - snapshotPins(run, &owner);
        try t.expectEqual(@as(u32, 3), non_snapshot_refs); // host + desired + Render
        try t.expect(run.control.desired[instance.index].active);
        try t.expect(run.control.desired[instance.index].owner == &owner);
        const status = try lose(run, .restart_at_bar);
        const sfx_after = for (run.renderer.voices) |voice| {
            if (voice.active and std.meta.eql(voice.instance, instance)) break voice;
        } else return error.MissingSfx;
        try t.expect(std.meta.eql(sfx_before, sfx_after));
        try t.expect(sfx_after.owner == &owner);
        try t.expectEqual(cursor_before, run.renderer.mixer.voices[sfx_after.handle.index].cursor);
        try t.expectEqual(non_snapshot_refs + snapshotPins(run, &owner), owner.referenceCount());
        try t.expectEqual(render_frame, run.renderer.renderFrame());
        try t.expectEqual(before.pending_frames, status.discarded_frames);
        try t.expectEqual(@as(u64, 0), run.backend.adapter.accounting().pending_frames);
        try t.expect(status.restart_frame.? > render_frame);
        try t.expectEqual(@as(u64, 0), (status.restart_frame.? - f.start_frame) % f.bar_frames);
        try account(run);
        const quiet = try run.render(32);
        defer a.free(quiet);
        // Centered music is stopped. SFX keeps its existing audible voice.
        try t.expectApproxEqAbs(@as(f32, 0.125), quiet[0], 0.00001);
        try t.expectApproxEqAbs(@as(f32, 0), quiet[1], 0.00001);
        try t.expectEqual(cursor_before + 32, run.renderer.mixer.voices[sfx_after.handle.index].cursor);
        try t.expectEqual(non_snapshot_refs + snapshotPins(run, &owner), owner.referenceCount());
        const done = try recover(run);
        try t.expectEqual(.recovered, done.stage);
        try t.expectEqual(done.restart_frame.?, done.phase.?.effective_frame);
        try t.expectEqual(run.bank.?, (try run.owner.snapshotV1()).bank.?);
        try t.expect(run.renderer.renderFrame() >= render_frame);
        try account(run);
        try run.control.submitStop(.{ .instance = instance, .fade_frames = 1 });
        try run.pump();
        try f.advance(run, 32);
        // The three ordinary snapshot slots release their retained sample pins
        // on actual Control publication, independently of music/device loss.
        for (run.control.snapshots) |_| try run.pump();
        try t.expectEqual(@as(u32, 0), snapshotPins(run, &owner));
        try t.expect(!run.control.desired[instance.index].active);
        try t.expectEqual(@as(u32, 1), owner.referenceCount());
        owner.retire();
        try t.expect(owner.canDestroy());
    }
}
test "public device loss cancels a published reload and a late prepared worker result" {
    const old = try build(1, false);
    defer a.free(old);
    const fresh = try build(2, false);
    defer a.free(fresh);
    var maps = try Maps.init(old, fresh);
    defer maps.deinit();
    for ([_]bool{ false, true }) |prepared_first| {
        const run = try create(old, .integrated);
        defer run.finish() catch unreachable;
        const original = run.bank.?;
        const ticket = try run.owner.hotReloadV1(original, fresh, &maps.map, &maps.rules, .{});
        // Completed Worker data can arrive before loss but remain unaccepted by
        // Control; the other case has a genuinely published candidate gate.
        try t.expect(try run.owner.workerOneV1());
        if (prepared_first) try run.pump();
        const stopped_frame = run.renderer.renderFrame();
        try run.backend.notifyLost(); // actual offline closure and quiescence
        try run.pump();
        for (0..4) |_| try run.pump();
        try t.expect(run.backend.lost); // no reopen and no future callback
        try t.expectEqual(stopped_frame, run.renderer.renderFrame());
        const result = try run.owner.pollReloadV1(ticket);
        try t.expect(result == .failed);
        try t.expectEqual(original, (try run.owner.snapshotV1()).bank.?);
        try run.owner.acknowledgeReloadV1(ticket);
        try run.backend.reopen(run.backend.adapter.device_epoch);
        try t.expectEqual(.recovered, (try recover(run)).stage);
        try account(run);
        var accepted: u32 = 0;
        var terminal: u32 = 0;
        while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket)) {
            if (receipt.event == .accepted) accepted += 1 else terminal += 1;
        };
        try t.expectEqual(@as(u32, 1), accepted);
        try t.expectEqual(@as(u32, 1), terminal);
    }
}
test "public loss after activation collects its truthful old receipt before recovery" {
    const old = try build(1, false);
    defer a.free(old);
    const fresh = try build(2, false);
    defer a.free(fresh);
    var maps = try Maps.init(old, fresh);
    defer maps.deinit();
    const run = try create(old, .integrated);
    defer run.finish() catch unreachable;
    const ticket = try prepared(run, fresh, &maps, .{});
    // Actual Render crosses the reload gate. There is deliberately no Control
    // pump before the real backend discontinuity is queued.
    try f.advance(run, 4800);
    _ = try lose(run, .restart_at_bar);
    const result = try run.owner.pollReloadV1(ticket);
    try t.expect(result == .activated);
    run.bank = result.activated.bank;
    try run.owner.acknowledgeReloadV1(ticket);
    try t.expectEqual(.recovered, (try recover(run)).stage);
    try t.expectEqual(run.bank.?, (try run.owner.snapshotV1()).bank.?);
}
test "public device resume accepts a real resident cursor and rejects paused profile" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    try f.advance(run, 97);
    try run.pump();
    const prior = try run.control.musicVoiceObservation(run.owner.active_group.?);
    _ = try lose(run, .resume_phase);
    const done = try recover(run);
    try t.expectEqual(.recovered, done.stage);
    const after = try run.control.musicVoiceObservation(run.owner.active_group.?);
    try t.expectEqual(prior.cursor + after.frame - done.phase.?.effective_frame, after.cursor);
    _ = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    const refused = try lose(run, .resume_phase);
    try t.expectEqual(.policy_required, refused.stage);
    try t.expectError(error.UnsupportedCapability, run.owner.chooseDeviceRecoveryV1(refused.device_epoch, .resume_phase));
    try t.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
}
test "lost offline device drains shutdown without another driver callback" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const run = try create(bytes, .integrated);
    const small = try run.render(1);
    a.free(small);
    try run.backend.notifyLost();
    try run.owner.shutdown();
    for (0..16) |_| {
        try run.pump();
        try run.backend.drainShutdown();
    }
    try run.pump();
    try account(run);
    const report = try run.owner.destroyQuiescent();
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
    a.destroy(run.renderer);
    a.destroy(run.control);
    a.destroy(run);
}

test "real null device callback notification is coalesced and host service proves quiescence" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const run = try create(bytes, .integrated);
    var destroyed = false;
    defer if (!destroyed) run.finish() catch unreachable;
    const backend = try a.create(f.audio.RuntimeMiniaudioBackend);
    defer a.destroy(backend);
    backend.* = try f.audio.RuntimeMiniaudioBackend.init(run.renderer, 32, 2);
    defer backend.deinit();
    try backend.open(.{ .channels = 2, .period_frames = 32, .backend = .null_backend });
    const callbacks = run.renderer.telemetry.snapshot().callback_count;
    try backend.start();
    for (0..100) |_| {
        if (run.renderer.telemetry.snapshot().callback_count > callbacks) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
    try t.expect(run.renderer.telemetry.snapshot().callback_count > callbacks);
    try t.expectError(error.DrainPending, run.renderer.acquireDeviceQuiescence());
    try t.expect(backend.signalLost());
    try t.expect(!backend.signalLost());
    try t.expectEqual(.running, backend.state); // signal makes no device call
    try backend.serviceDeviceLoss(.restart_at_bar);
    try t.expectEqual(.lost, backend.state);
    try t.expect(!backend.context_initialized); // real uninit has joined worker
    try t.expectError(error.InvalidState, backend.reopenEpoch(1));
    try t.expectError(error.InvalidState, backend.reopen()); // pending Control fact
    try run.pump();
    try t.expect(run.owner.deviceEpochAcceptedV1(2));
    // No reopened callback is needed for shutdown. Host generates only the
    // actual bounded teardown spans, all charged to discarded accounting.
    try run.owner.shutdown();
    for (0..16) |_| {
        try run.pump();
        try backend.drainShutdown();
    }
    try run.pump();
    const accounting = backend.adapter.accounting();
    try t.expectEqual(accounting.generated_frames, accounting.submitted_frames + accounting.pending_frames + accounting.flushed_frames);
    const report = try run.owner.destroyQuiescent();
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    backend.deinit();
    a.destroy(run.renderer);
    a.destroy(run.control);
    a.destroy(run);
    destroyed = true;
}

test "real render overlap rejects quiescence and released tokens cannot be reused" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const Probe = struct {
        renderer: *f.audio.RuntimeRenderer,
        rejected: bool = false,
        fn hook(raw: *anyopaque, stage: f.audio.runtime.scheduler.GateStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .before_span) return;
            if (self.renderer.acquireDeviceQuiescence()) |_| unreachable else |err| {
                std.debug.assert(err == error.DrainPending);
                self.rejected = true;
            }
        }
    };
    var probe: Probe = .{ .renderer = run.renderer };
    run.control.scheduled.test_hook = .{ .context = &probe, .call = Probe.hook };
    try f.advance(run, 32);
    run.control.scheduled.test_hook = null;
    try t.expect(probe.rejected);
    const token = try run.renderer.acquireDeviceQuiescence();
    try run.renderer.releaseDeviceQuiescence(token);
    try t.expectError(error.InvalidState, run.renderer.releaseDeviceQuiescence(token));
}

const ReloadWorker = struct {
    owner: *music.MusicRuntime,
    barrier: music.MusicRuntime.LoadStage,
    requested: std.atomic.Value(u32) = .init(0),
    completed: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    armed: std.atomic.Value(bool) = .init(false),
    entered: std.atomic.Value(bool) = .init(false),
    resume_thread: std.atomic.Value(bool) = .init(false),
    fn hook(raw: *anyopaque, stage: music.MusicRuntime.LoadStage) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (stage != self.barrier or !self.armed.load(.acquire)) return;
        self.entered.store(true, .release);
        while (!self.resume_thread.load(.acquire)) std.atomic.spinLoopHint();
    }
    fn main(self: *@This()) void {
        while (!self.stop.load(.acquire)) {
            const request = self.requested.load(.acquire);
            if (request == self.completed.load(.acquire)) {
                std.atomic.spinLoopHint();
                continue;
            }
            std.debug.assert(self.owner.workerOneV1() catch unreachable);
            self.completed.store(request, .release);
        }
    }
    fn wait(self: *@This(), count: u32) void {
        while (self.completed.load(.acquire) != count) std.atomic.spinLoopHint();
    }
};

test "public device loss retains a late real Worker until its result is retired" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const fresh = try build(2, false);
    defer a.free(fresh);
    var maps = try Maps.init(bytes, fresh);
    defer maps.deinit();
    for ([_]music.MusicRuntime.LoadStage{ .claimed, .prepared }) |barrier| {
        const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 32 });
        defer run.finish() catch unreachable;
        var worker: ReloadWorker = .{ .owner = run.owner, .barrier = barrier };
        run.owner.test_load_hook = .{ .context = &worker, .call = ReloadWorker.hook };
        const thread = try std.Thread.spawn(.{}, ReloadWorker.main, .{&worker});
        var joined = false;
        defer if (!joined) {
            worker.resume_thread.store(true, .release);
            worker.stop.store(true, .release);
            thread.join();
        };
        const load = try run.owner.loadBank(bytes);
        worker.requested.store(1, .release);
        worker.wait(1);
        run.bank = (try run.owner.pollLoad(load)).ready.bank;
        try run.owner.acknowledgeLoad(load);
        const pcm = try f.start(run);
        a.free(pcm);
        const ticket = try run.owner.hotReloadV1(run.bank.?, fresh, &maps.map, &maps.rules, .{});
        worker.armed.store(true, .release);
        worker.requested.store(2, .release);
        while (!worker.entered.load(.acquire)) std.atomic.spinLoopHint();
        _ = try lose(run, .restart_at_bar);
        try t.expect((try run.owner.memoryUsageV1()).worker_allocations_unobserved);
        worker.resume_thread.store(true, .release);
        worker.wait(2);
        worker.stop.store(true, .release);
        thread.join();
        joined = true;
        run.owner.test_load_hook = null;
        for (0..4) |_| try run.pump();
        const result = try run.owner.pollReloadV1(ticket);
        try t.expect(result == .failed);
        try run.owner.acknowledgeReloadV1(ticket);
        try t.expectEqual(.recovered, (try recover(run)).stage);
    }
}

test "repeated real loss while restart is pending preserves the original recovery source" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const first = try lose(run, .restart_at_bar);
    try t.expectEqual(.scheduled, first.stage);
    try run.backend.notifyLost();
    try t.expectError(error.DrainPending, run.pump());
    try run.pump();
    const second = try run.owner.deviceRecoveryStatusV1();
    try t.expectEqual(@as(u64, 3), second.device_epoch);
    try t.expectEqual(.scheduled, second.stage);
    try run.backend.reopen(3);
    try t.expectEqual(.recovered, (try recover(run)).stage);
    try account(run);
}

fn waitCallback(backend: *f.audio.RuntimeMiniaudioBackend, previous: u64) !void {
    for (0..100) |_| {
        if (backend.renderer.telemetry.snapshot().callback_count > previous) return;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
    return error.NoRealCallback;
}

test "normal null stop open start and reopened early driver loss stay observable" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const backend = try a.create(f.audio.RuntimeMiniaudioBackend);
    defer a.destroy(backend);
    backend.* = try f.audio.RuntimeMiniaudioBackend.init(run.renderer, 32, 2);
    defer backend.deinit();
    const config: f.audio.DeviceConfig = .{ .channels = 2, .period_frames = 32, .backend = .null_backend };
    try backend.open(config);
    const callbacks = run.renderer.telemetry.snapshot().callback_count;
    try backend.start();
    try waitCallback(backend, callbacks);
    backend.stop();
    try t.expectEqual(.stopped, backend.state);
    try t.expect(!backend.loss_signal.pending.load(.acquire)); // intentional stop
    try backend.open(config);
    const Driver = struct {
        fn stopAtStart(value: *f.audio.RuntimeMiniaudioBackend) void {
            // A real driver stopped notification occurs before public start
            // returns, at the same boundary allowed to race on real hardware.
            f.audio.RuntimeMiniaudioBackend.DriverTest.stopDriver(value) catch unreachable;
        }
    };
    backend.test_started_hook = Driver.stopAtStart;
    try backend.start();
    try t.expect(backend.loss_signal.pending.load(.acquire));
    try t.expect(!backend.expected_stop.load(.acquire));
    try backend.serviceDeviceLoss(.restart_at_bar);
    try t.expectEqual(.lost, backend.state);
    try t.expectError(error.InvalidState, backend.open(config));
    try run.pump();
    const first_epoch = backend.adapter.device_epoch;
    try backend.reopen(); // hook reports another genuine loss before return
    try t.expect(backend.loss_signal.pending.load(.acquire));
    try t.expect(backend.loss == null and !backend.loss_queued);
    try backend.serviceDeviceLoss(.restart_at_bar);
    // The first recovery may be pending; its actual plan must retire first.
    run.pump() catch |err| if (err != error.DrainPending) return err;
    try run.pump();
    try t.expectEqual(first_epoch + 1, backend.adapter.device_epoch);
    try t.expect(run.owner.deviceEpochAcceptedV1(first_epoch + 1));
    try t.expectEqual(@as(u64, 2), backend.lost_count);
}

test "compatibility create retains real null notifyLost and reopen contract" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const control = try f.audio.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(f.audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.initInPlace(control, 48000);
    const owner = try music.MusicRuntime.create(a, control, renderer, bytes, .{ .seed = 26, .quantum_frames = 32 });
    const backend = try a.create(f.audio.RuntimeMiniaudioBackend);
    defer a.destroy(backend);
    backend.* = try f.audio.RuntimeMiniaudioBackend.init(renderer, 32, 2);
    defer backend.deinit();
    defer {
        backend.stop();
        owner.beginShutdown() catch unreachable;
        _ = control.controlTick(f.audio.runtime.max_control_drain) catch unreachable;
        backend.drainShutdown() catch unreachable;
        const report = owner.destroyQuiescent() catch unreachable;
        t.expectEqual(@as(u64, 0), report.sample_leases) catch unreachable;
    }
    try backend.open(.{ .channels = 2, .period_frames = 32, .backend = .null_backend });
    var callbacks = renderer.telemetry.snapshot().callback_count;
    try backend.start();
    try waitCallback(backend, callbacks);
    backend.notifyLost();
    try t.expectEqual(.lost, backend.state);
    try t.expect(backend.loss_queued);
    try t.expect(owner.device_event == null);
    try t.expectEqual(@as(u64, 2), backend.adapter.device_epoch);
    callbacks = renderer.telemetry.snapshot().callback_count;
    try backend.reopen();
    try waitCallback(backend, callbacks);
    try t.expectEqual(.running, backend.state);
    backend.stop();
    const value = backend.adapter.accounting();
    try t.expectEqual(value.generated_frames, value.submitted_frames + value.pending_frames + value.flushed_frames);
}

test "quiescence tokens bind their renderer and cannot resurrect during real registration" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const one = try create(bytes, .integrated);
    defer one.finish() catch unreachable;
    const two = try create(bytes, .integrated);
    defer two.finish() catch unreachable;
    const token_one = try one.renderer.acquireDeviceQuiescence();
    const token_two = try two.renderer.acquireDeviceQuiescence();
    try t.expectEqual(token_one.incarnation, token_two.incarnation);
    try t.expectError(error.InvalidState, two.renderer.validateDeviceQuiescence(token_one));
    try t.expectError(error.InvalidState, two.renderer.releaseDeviceQuiescence(token_one));
    try two.renderer.validateDeviceQuiescence(token_two);
    try one.renderer.releaseDeviceQuiescence(token_one);
    try two.renderer.releaseDeviceQuiescence(token_two);

    const Registration = struct {
        backend: *f.audio.RuntimeMiniaudioBackend,
        entered: std.atomic.Value(bool) = .init(false),
        resume_thread: std.atomic.Value(bool) = .init(false),
        fn hook(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.entered.store(true, .release);
            while (!self.resume_thread.load(.acquire)) std.atomic.spinLoopHint();
        }
        fn main(self: *@This()) void {
            self.backend.start() catch unreachable;
        }
    };
    const backend = try a.create(f.audio.RuntimeMiniaudioBackend);
    defer a.destroy(backend);
    backend.* = try f.audio.RuntimeMiniaudioBackend.init(one.renderer, 32, 2);
    defer backend.deinit();
    try backend.open(.{ .channels = 2, .period_frames = 32, .backend = .null_backend });
    var registration: Registration = .{ .backend = backend };
    one.renderer.test_device_registration_hook = .{ .context = &registration, .call = Registration.hook };
    const thread = try std.Thread.spawn(.{}, Registration.main, .{&registration});
    var joined = false;
    defer if (!joined) {
        registration.resume_thread.store(true, .release);
        thread.join();
    };
    while (!registration.entered.load(.acquire)) std.atomic.spinLoopHint();
    try t.expectError(error.InvalidState, one.renderer.validateDeviceQuiescence(token_one));
    try t.expectError(error.InvalidState, one.renderer.releaseDeviceQuiescence(token_one));
    try t.expectError(error.DrainPending, one.renderer.acquireDeviceQuiescence());
    registration.resume_thread.store(true, .release);
    thread.join();
    joined = true;
    one.renderer.test_device_registration_hook = null;
    backend.stop(); // actual worker joined before the next token can be issued

    const Release = struct {
        renderer: *f.audio.RuntimeRenderer,
        token: f.audio.RuntimeRenderer.DeviceQuiescence,
        go: std.atomic.Value(bool) = .init(false),
        success: std.atomic.Value(u32) = .init(0),
        rejected: std.atomic.Value(u32) = .init(0),
        fn main(self: *@This()) void {
            while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
            self.renderer.releaseDeviceQuiescence(self.token) catch |err| {
                std.debug.assert(err == error.InvalidState);
                _ = self.rejected.fetchAdd(1, .monotonic);
                return;
            };
            _ = self.success.fetchAdd(1, .monotonic);
        }
    };
    var release: Release = .{ .renderer = one.renderer, .token = try one.renderer.acquireDeviceQuiescence() };
    {
        const first = try std.Thread.spawn(.{}, Release.main, .{&release});
        errdefer {
            release.go.store(true, .release);
            first.join();
        }
        const second = try std.Thread.spawn(.{}, Release.main, .{&release});
        release.go.store(true, .release);
        first.join();
        second.join();
    }
    try t.expectEqual(@as(u32, 1), release.success.load(.acquire));
    try t.expectEqual(@as(u32, 1), release.rejected.load(.acquire));
    try t.expectError(error.InvalidState, one.renderer.validateDeviceQuiescence(release.token));
    const next = try one.renderer.acquireDeviceQuiescence();
    try t.expectError(error.InvalidState, one.renderer.releaseDeviceQuiescence(release.token));
    try one.renderer.releaseDeviceQuiescence(next);
}

test "versioned loss service rejects another host thread before device mutation" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const backend = try a.create(f.audio.RuntimeMiniaudioBackend);
    defer a.destroy(backend);
    backend.* = try f.audio.RuntimeMiniaudioBackend.init(run.renderer, 32, 2);
    defer backend.deinit();
    try backend.open(.{ .channels = 2, .period_frames = 32, .backend = .null_backend });
    const callbacks = run.renderer.telemetry.snapshot().callback_count;
    try backend.start();
    try waitCallback(backend, callbacks);
    const epoch = backend.adapter.tryAccounting().?.device_epoch;
    const Host = struct {
        backend: *f.audio.RuntimeMiniaudioBackend,
        failure: ?anyerror = null,
        fn main(self: *@This()) void {
            _ = self.backend.signalLost();
            self.backend.serviceDeviceLoss(.restart_at_bar) catch |err| {
                self.failure = err;
            };
            self.backend.notifyLost(); // preserved void wrapper must retain fact
        }
    };
    var host: Host = .{ .backend = backend };
    const thread = try std.Thread.spawn(.{}, Host.main, .{&host});
    thread.join();
    try t.expectEqual(error.WrongThread, host.failure.?);
    try t.expectEqual(.running, backend.state);
    try t.expect(backend.context_initialized and backend.callback_registered);
    try t.expect(backend.loss_signal.pending.load(.acquire));
    try t.expect(backend.loss == null and !backend.loss_queued);
    try t.expectEqual(epoch, backend.adapter.tryAccounting().?.device_epoch);
    try t.expectEqual(@as(u64, 0), backend.adapter.tryAccounting().?.flushed_frames);
    try backend.serviceDeviceLoss(.restart_at_bar); // original Control thread
    try t.expectEqual(.lost, backend.state);
    try run.pump();
    try t.expect(run.owner.deviceEpochAcceptedV1(epoch + 1));

    // The offline injection path has the same explicit thread contract.
    const OfflineHost = struct {
        backend: *f.audio.RuntimeOfflineBackend,
        failure: ?anyerror = null,
        fn main(self: *@This()) void {
            self.backend.notifyLost() catch |err| {
                self.failure = err;
            };
        }
    };
    const other = try create(bytes, .integrated);
    defer other.finish() catch unreachable;
    var offline: OfflineHost = .{ .backend = &other.backend };
    const offline_thread = try std.Thread.spawn(.{}, OfflineHost.main, .{&offline});
    offline_thread.join();
    try t.expectEqual(error.WrongThread, offline.failure.?);
    try t.expect(!other.backend.lost and other.backend.loss_signal.pending.load(.acquire));
    try t.expectEqual(@as(u64, 1), other.backend.adapter.device_epoch);
    try other.backend.serviceDeviceLoss(.restart_at_bar);
    try other.pump();
    try other.backend.reopen(2);
}

test "stop failure injection still joins a real null worker before service stop or deinit returns" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    for ([_]enum { service, stop, deinit }{ .service, .stop, .deinit }) |operation| {
        const run = try create(bytes, .integrated);
        defer run.finish() catch unreachable;
        const backend = try a.create(f.audio.RuntimeMiniaudioBackend);
        defer a.destroy(backend);
        backend.* = try f.audio.RuntimeMiniaudioBackend.init(run.renderer, 32, 2);
        defer backend.deinit();
        try backend.open(.{ .channels = 2, .period_frames = 32, .backend = .null_backend });
        const callbacks = run.renderer.telemetry.snapshot().callback_count;
        try backend.start();
        try waitCallback(backend, callbacks);
        _ = backend.signalLost();
        // Controlled failure at the driver's stop-call boundary. The genuine
        // null worker is still alive; only real uninit can join and retire it.
        backend.test_fail_stop_once = true;
        switch (operation) {
            .service => try t.expectError(error.DeviceStopFailed, backend.serviceDeviceLoss(.restart_at_bar)),
            .stop => backend.stop(),
            .deinit => backend.deinit(),
        }
        try t.expect(!backend.context_initialized and !backend.callback_registered);
        try t.expect(backend.state == .lost or backend.state == .stopped);
        try t.expect(backend.loss_queued);
        try t.expect(!backend.test_fail_stop_once);
        try run.pump();
        const token = try run.renderer.acquireDeviceQuiescence();
        try run.renderer.releaseDeviceQuiescence(token);
        try t.expect(run.owner.deviceEpochAcceptedV1(2));
        const value = backend.adapter.accounting();
        try t.expectEqual(value.generated_frames, value.submitted_frames + value.pending_frames + value.flushed_frames);
    }
}

test "failed reopened start flushes genuine new callback PCM and requires a fresh loss epoch" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const backend = try a.create(f.audio.RuntimeMiniaudioBackend);
    defer a.destroy(backend);
    backend.* = try f.audio.RuntimeMiniaudioBackend.init(run.renderer, 32, 2);
    defer backend.deinit();
    try backend.open(.{ .channels = 2, .period_frames = 32, .backend = .null_backend });
    const callbacks = run.renderer.telemetry.snapshot().callback_count;
    try backend.start();
    try waitCallback(backend, callbacks);
    backend.notifyLost();
    try run.pump();
    const before = backend.adapter.accounting();
    const frame = run.renderer.renderFrame();
    try t.expectEqual(@as(u64, 0), before.pending_frames);
    backend.test_start_driver = f.audio.RuntimeMiniaudioBackend.DriverTest.renderThenFailStart;
    try t.expectError(error.DeviceStartFailed, backend.reopen());
    try t.expectEqual(.lost, backend.state);
    try t.expect(!backend.context_initialized and !backend.callback_registered);
    try t.expect(backend.loss_queued);
    const failed = backend.adapter.accounting();
    try t.expectEqual(frame + 32, run.renderer.renderFrame());
    try t.expectEqual(before.device_epoch + 1, failed.device_epoch);
    try t.expectEqual(before.submitted_frames + 1, failed.submitted_frames);
    try t.expectEqual(before.flushed_frames + 31, failed.flushed_frames);
    try t.expectEqual(@as(u64, 0), failed.pending_frames);
    try t.expectEqual(failed.generated_frames, failed.submitted_frames + failed.pending_frames + failed.flushed_frames);
    try t.expectEqual(frame + 1, backend.loss.?.flush.discarded.start);
    try t.expectEqual(frame + 32, backend.loss.?.flush.discarded.end);
    try t.expectError(error.InvalidState, backend.reopen());
    try backend.serviceDeviceLoss(.restart_at_bar); // retry cannot reuse old fact
    try t.expectEqual(failed.device_epoch, backend.adapter.device_epoch);
    run.pump() catch |err| if (err != error.DrainPending) return err;
    try run.pump();
    try t.expect(run.owner.deviceEpochAcceptedV1(failed.device_epoch));
    backend.test_start_driver = null;
    const fresh_callbacks = run.renderer.telemetry.snapshot().callback_count;
    try backend.reopenEpoch(failed.device_epoch);
    try waitCallback(backend, fresh_callbacks);
    backend.stop();
    const final = backend.adapter.accounting();
    try t.expect(run.renderer.renderFrame() > frame + 32);
    try t.expectEqual(final.generated_frames, final.submitted_frames + final.pending_frames + final.flushed_frames);
    try t.expect(final.pending_start_frame >= frame + 32);
}

fn unrelatedSfxBlock(run: *f.Run, at: u64, payload: f.audio.runtime.ScheduledPayload) !f.audio.runtime.scheduler.Handle {
    const schedule = &run.control.scheduled;
    // A distinct raw plan epoch, admitted through the existing public API.
    // Do not edit the MusicRuntime's own plan/generation bookkeeping.
    const command: f.audio.runtime.ScheduledCommand = .{ .identity = .{ .command_id = 1, .token = .{
        .context = @enumFromInt(run.bank.?.context),
        .asset_generation = @enumFromInt(run.bank.?.asset_generation),
        .transport_epoch = @enumFromInt((try run.owner.snapshotV1()).transport_epoch),
        .plan_id = @enumFromInt(schedule.latest_plan_id),
        .plan_epoch = @enumFromInt(schedule.latest_plan_epoch + 1),
        .phase_id = @enumFromInt(1),
    }, .phase_order = 0, .execute_frame = at, .group_id = 1 }, .payload = payload };
    const block = try run.control.prepareSchedule(at, at + 1, &.{command});
    try run.control.submitSchedule(block);
    return block;
}

test "music-only loss preserves unrelated scheduled SFX and invalidation FIFO until real Render" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    for ([_]bool{ false, true }) |acquired| {
        for ([_]bool{ false, true }) |shutdown_pending| {
            const run = try create(bytes, .integrated);
            defer finishDeviceRun(run) catch |err| std.debug.print("device test cleanup: {t}\n", .{err});
            const samples = [_]f32{0.125} ** 1024;
            var sample_owner = try f.audio.runtime.SampleOwner.init(&samples);
            const instance = try run.control.reserveInstance();
            const at = run.renderer.renderFrame() + 4800;
            const block_a = try unrelatedSfxBlock(run, at, .{ .play = .{ .instance = instance, .owner = &sample_owner, .params = .{ .bus = .sfx, .loop = true } } });
            const block_c = try unrelatedSfxBlock(run, at, .{ .bus = .{ .bus = .sfx, .gain = 0.8, .ramp_frames = 0 } });
            // B has the newest real raw-plan fence and is not cancelled; a
            // non-shutdown callback must later execute this unchanged command.
            const block_b = try unrelatedSfxBlock(run, at, .{ .bus = .{ .bus = .sfx, .gain = 0.4, .ramp_frames = 0 } });
            const blocks = [_]f.audio.runtime.scheduler.Handle{ block_a, block_b, block_c };
            try run.pump();
            if (acquired) try f.advance(run, 32);
            const output = try a.create(music.MusicResidentSnapshotV1);
            defer a.destroy(output);
            output.* = .{};
            const ticket = try run.owner.captureStateV1(run.bank.?);
            try run.pump();
            try t.expect((try run.owner.pollCaptureStateV1(ticket, output)) == .pending);
            const schedule = &run.control.scheduled;
            const transport = schedule.transport_epoch;
            const asset = schedule.asset_generation;
            const first = (try run.control.cancelSchedule(.{ .target = blocks[0], .requested_frame = run.renderer.renderFrame(), .next_transport_epoch = if (shutdown_pending) transport + 10 else 0, .next_asset_generation = if (shutdown_pending) asset + 10 else 0 })).?;
            try run.pump();
            try run.owner.cancelCaptureV1(ticket);
            try run.pump(); // genuine music invalidation between two SFX intents
            const music_intent = run.owner.resident_state.?.invalidation.?;
            const last = (try run.control.cancelSchedule(.{ .target = blocks[2], .requested_frame = run.renderer.renderFrame() })).?;
            try run.pump();
            if (shutdown_pending) {
                try run.owner.shutdown();
                try run.pump(); // publish a real whole-context shutdown obligation
                try t.expect(schedule.shutdown_requested.load(.acquire));
            }
            try t.expectEqual(@as(usize, 3), schedule.intent_write.load(.acquire) -% schedule.intent_read.load(.acquire));
            try t.expectEqual(@as(u8, 2), schedule.intents[music_intent.index].state.load(.acquire));
            const frame = run.renderer.renderFrame();
            const non_snapshot_refs = sample_owner.referenceCount() - snapshotPins(run, &sample_owner);
            const expected_state: f.audio.runtime.scheduler.State = if (acquired) .acquired else .published;
            for (blocks) |block| try t.expectEqual(expected_state, (try schedule.get(block)).state.load(.acquire));
            try run.backend.notifyLost();
            try run.pump();
            // No reopen or callback: only music terminals/old-ticket credits may
            // finish here. The unrelated FIFO and all global epochs stay intact.
            try t.expect(run.backend.lost);
            try t.expectEqual(frame, run.renderer.renderFrame());
            try t.expectEqual(transport, schedule.transport_epoch);
            try t.expectEqual(asset, schedule.asset_generation);
            try t.expectEqual(non_snapshot_refs + snapshotPins(run, &sample_owner), sample_owner.referenceCount());
            for (blocks) |block| {
                const slot = try schedule.get(block);
                try t.expectEqual(expected_state, slot.state.load(.acquire));
                try t.expect(!schedule.plans[slot.plan_index].cancelled.load(.acquire));
                try t.expect((try run.control.scheduleResult(block)) == null);
            }
            try t.expect((try run.control.cancellationResult(first)) == null);
            try t.expect((try run.control.cancellationResult(last)) == null);
            const read = schedule.intent_read.load(.acquire);
            try t.expectEqual(@as(usize, 2), schedule.intent_write.load(.acquire) -% read);
            try t.expectEqual(first.index, schedule.intent_order[read % f.audio.runtime.scheduler.emergency_capacity]);
            try t.expectEqual(last.index, schedule.intent_order[(read +% 1) % f.audio.runtime.scheduler.emergency_capacity]);
            try t.expectEqual(shutdown_pending, schedule.shutdown_requested.load(.acquire));
            try t.expect((try run.owner.pollCaptureStateV1(ticket, output)) == .failed);
            try run.owner.acknowledgeCaptureV1(ticket);

            // Only now allow normal callbacks. Without a shutdown request,
            // retained SFX cancellation executes in original order and B really
            // executes exactly once. The other branch retains full shutdown.
            try run.backend.reopen(run.backend.adapter.device_epoch);
            if (shutdown_pending) {
                try run.owner.shutdown();
                try run.pump();
                try f.advance(run, 256);
            } else {
                try t.expect(!schedule.shutdown_requested.load(.acquire));
                try to(run, at + 32);
            }
            try run.pump();
            const first_result = (try run.control.cancellationResult(first)).?;
            const last_result = (try run.control.cancellationResult(last)).?;
            try t.expectEqual(first_result.admission.gate, last_result.admission.gate);
            try t.expect(first_result.admission.gate_order < last_result.admission.gate_order);
            try t.expectError(error.InvalidState, run.control.cancellationResult(first));
            try t.expectError(error.InvalidState, run.control.cancellationResult(last));
            try t.expectEqual(transport + @as(u64, if (shutdown_pending) 10 else 0), schedule.transport_epoch);
            try t.expectEqual(asset + @as(u64, if (shutdown_pending) 10 else 0), schedule.asset_generation);
            if (!shutdown_pending) {
                try t.expect(!schedule.shutdown_requested.load(.acquire));
                const result_b = (try run.control.scheduleResult(block_b)).?;
                try t.expectEqual(@as(u16, 1), result_b.count);
                try t.expectEqual(.success, result_b.receipts[0].result);
                try t.expectEqual(at, result_b.receipts[0].effective_frame);
                try run.owner.shutdown();
                try run.pump();
                try f.advance(run, 256);
                try run.pump();
            }
            for (blocks) |block| {
                try t.expect((try run.control.scheduleResult(block)) != null);
                try run.control.releaseSchedule(block);
            }
            for (run.control.snapshots) |_| try run.pump();
            try t.expectEqual(@as(u32, 0), snapshotPins(run, &sample_owner));
            try t.expectEqual(@as(u32, 1), sample_owner.referenceCount());
            sample_owner.retire();
            try t.expect(sample_owner.canDestroy());
            try account(run);
        }
    }
}

fn finishDeviceRun(run: *f.Run) !void {
    if (!run.backend.lost) return run.finish();
    // Error cleanup must not obscure the first test failure by requesting a
    // callback from a genuinely closed device. Explicit full shutdown uses the
    // real quiescent drain; it is outside all music-only preservation assertions.
    try run.owner.shutdown();
    for (0..16) |_| {
        run.pump() catch |err| {
            if (err == error.DrainPending) continue;
            return err;
        };
        try run.backend.drainShutdown();
    }
    try run.pump();
    const report = try run.owner.destroyQuiescent();
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
    a.destroy(run.renderer);
    a.destroy(run.control);
    a.destroy(run);
}

fn realSavedState(run: *f.Run) !*music.MusicResidentSnapshotV1 {
    const saved = try a.create(music.MusicResidentSnapshotV1);
    errdefer a.destroy(saved);
    saved.* = .{};
    try t.expect(run.owner.deviceEpochAcceptedV1(1));
    const ticket = try run.owner.captureStateV1(run.bank.?);
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try t.expect((try run.owner.pollCaptureStateV1(ticket, saved)) == .ready);
    try run.owner.acknowledgeCaptureV1(ticket);
    return saved;
}

test "pending real capture fails on closed-device loss without overwriting older owned bytes" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    for ([_]f.Driver{ .resident_split, .integrated }) |driver| {
        const run = try create(bytes, driver);
        defer finishDeviceRun(run) catch |err| std.debug.print("device test cleanup: {t}\n", .{err});
        const saved = try realSavedState(run);
        defer a.destroy(saved);
        const prior_hash = music.ResidentStateCodecV1.hash(saved.slice());
        const prior_len = saved.length;
        const ticket = try run.owner.captureStateV1(run.bank.?);
        try run.pump(); // actual published capture, no Render gate yet
        try t.expect((try run.owner.pollCaptureStateV1(ticket, saved)) == .pending);
        const lower = run.owner.resident_state.?.lower.?;
        const block = run.owner.resident_state.?.block.?;
        try t.expectEqual(.published, (try run.control.scheduled.get(block)).state.load(.acquire));
        const frame = run.renderer.renderFrame();
        try run.backend.notifyLost();
        try run.pump();
        try t.expect(run.backend.lost);
        try t.expectEqual(frame, run.renderer.renderFrame());
        const result = try run.owner.pollCaptureStateV1(ticket, saved);
        try t.expect(result == .failed and result.failed == .cancelled);
        try t.expectEqual(prior_len, saved.length);
        try t.expectEqual(prior_hash, music.ResidentStateCodecV1.hash(saved.slice()));
        try t.expectEqual(.free, run.control.resident_transaction_slot.state.load(.acquire));
        try t.expectError(error.StaleResidentTransaction, run.control.pollResidentTransaction(lower));
        try t.expect(run.owner.resident_state.?.lower == null and run.owner.resident_state.?.block == null);
        try t.expect((try run.owner.memoryUsageV1()).resident_state_storage_bytes > 0);
        const credits = run.owner.generation.?.pending_plan_leases;
        try run.owner.acknowledgeCaptureV1(ticket);
        try t.expectEqual(credits - 1, run.owner.generation.?.pending_plan_leases);
        try t.expectEqual(@as(u64, 0), (try run.owner.memoryUsageV1()).resident_state_storage_bytes);
        try t.expectError(error.StaleResidentTransaction, run.owner.pollCaptureStateV1(ticket, saved));
        try t.expect(run.owner.deviceEpochAcceptedV1(2));
        try run.backend.reopen(2);
        try t.expectEqual(.recovered, (try recover(run)).stage);
        // The existing resident snapshot profile is explicitly epoch-1 only.
        // Historical bytes are unchanged, never relabelled as a new-device save.
        try t.expectError(error.UnsupportedCapability, run.owner.restoreStateV1(run.bank.?, saved.slice()));
        try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
        try account(run);
    }
}

test "published real restore fails at device loss and returns its bytes ticket and credits exactly once" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    for ([_]f.Driver{ .resident_split, .integrated }) |driver| {
        const run = try create(bytes, driver);
        defer finishDeviceRun(run) catch |err| std.debug.print("device test cleanup: {t}\n", .{err});
        const saved = try realSavedState(run);
        defer a.destroy(saved);
        const prior_hash = music.ResidentStateCodecV1.hash(saved.slice());
        const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
        try run.pump(); // real owned copied bytes, lower descriptor, group/block
        try t.expect((try run.owner.pollRestoreStateV1(ticket)) == .pending);
        const state = run.owner.resident_state.?;
        const lower = state.lower.?;
        const block = state.block.?;
        try t.expect(state.replacement != null);
        try t.expectEqual(prior_hash, music.ResidentStateCodecV1.hash(state.snapshot.slice()));
        try t.expectEqual(.published, (try run.control.scheduled.get(block)).state.load(.acquire));
        const frame = run.renderer.renderFrame();
        const transport = (try run.owner.snapshotV1()).transport_epoch;
        try run.backend.notifyLost();
        try run.pump();
        try t.expect(run.backend.lost);
        try t.expectEqual(frame, run.renderer.renderFrame());
        const result = try run.owner.pollRestoreStateV1(ticket);
        try t.expect(result == .failed and result.failed == .cancelled);
        try t.expectEqual(transport, (try run.owner.snapshotV1()).transport_epoch);
        try t.expectEqual(prior_hash, music.ResidentStateCodecV1.hash(saved.slice()));
        try t.expectEqual(prior_hash, music.ResidentStateCodecV1.hash(state.snapshot.slice()));
        try t.expect(state.lower == null and state.block == null and state.replacement == null and state.execution == null);
        try t.expectEqual(.free, run.control.resident_transaction_slot.state.load(.acquire));
        try t.expectError(error.StaleResidentTransaction, run.control.pollResidentTransaction(lower));
        var accepted: u32 = 0;
        var terminal: u32 = 0;
        while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket)) {
            if (receipt.event == .accepted) accepted += 1 else {
                terminal += 1;
                try t.expectEqual(.rejected, std.meta.activeTag(receipt.event.terminal));
                try t.expectEqual(.cancelled, receipt.event.terminal.rejected);
            }
        };
        try t.expectEqual(@as(u32, 1), accepted);
        try t.expectEqual(@as(u32, 1), terminal);
        try t.expect((try run.owner.memoryUsageV1()).resident_state_storage_bytes > 0);
        const credits = run.owner.generation.?.pending_plan_leases;
        try run.owner.acknowledgeRestoreV1(ticket);
        try t.expectEqual(credits - 1, run.owner.generation.?.pending_plan_leases);
        try t.expectEqual(@as(u64, 0), (try run.owner.memoryUsageV1()).resident_state_storage_bytes);
        try t.expectError(error.StaleResidentTransaction, run.owner.acknowledgeRestoreV1(ticket));
        try run.backend.reopen(2);
        try t.expectEqual(.recovered, (try recover(run)).stage);
        try t.expectError(error.UnsupportedCapability, run.owner.restoreStateV1(run.bank.?, saved.slice()));
        try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
        try t.expect((try run.owner.pollReceiptV1()) == null);
        try account(run);
    }
}

test "loss retires real reserved-ingress music cancellation without another callback or stale handle" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const fresh = try build(2, false);
    defer a.free(fresh);
    var maps = try Maps.init(bytes, fresh);
    defer maps.deinit();
    for ([_]f.Driver{ .resident_split, .integrated }) |driver| {
        const run = try create(bytes, driver);
        defer finishDeviceRun(run) catch |err| std.debug.print("device test cleanup: {t}\n", .{err});
        const ticket = try prepared(run, fresh, &maps, .{});
        const transport = run.control.scheduled.transport_epoch;
        const asset = run.control.scheduled.asset_generation;
        try run.owner.cancelReloadV1(ticket);
        const intent = run.owner.live_reload.?.invalidation.?;
        try t.expectEqual(@as(u8, 1), run.control.scheduled.intents[intent.index].state.load(.acquire));
        const frame = run.renderer.renderFrame();
        try run.backend.notifyLost(); // deliberately NO intervening Control pump
        try run.pump();
        const published = &run.control.scheduled.intents[intent.index];
        var encoded: [256]u8 = undefined;
        const canonical = try f.audio.runtime.encodeInvalidationBatch(published, &encoded);
        var canonical_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(canonical, &canonical_hash, .{});
        try t.expectEqual(canonical_hash, published.content_hash);
        try t.expectEqual(canonical_hash, published.admission.?.content_hash);
        try t.expectEqual(frame, published.admission.?.frame);
        try t.expectEqual(.rejected, published.admission.?.disposition);
        try t.expectEqual(.stale_epoch, published.receipt.?.reason);
        // The original reserved-queue handle is consumed by normal Control;
        // collection on its next tick releases exactly the original credits.
        try run.pump();
        try t.expectEqual(true, run.backend.lost);
        try t.expectEqual(frame, run.renderer.renderFrame());
        try t.expectEqual(transport, run.control.scheduled.transport_epoch);
        try t.expectEqual(asset, run.control.scheduled.asset_generation);
        // The original handle and all physical preparation ownership have
        // already returned. Only one genuine cached snapshot still pins the
        // candidate; a terminal before actual slot reuse would free live PCM.
        try t.expectEqual(.pending, try run.owner.pollReloadV1(ticket));
        const live = run.owner.live_reload.?;
        try t.expect(live.lower == null and live.block == null and live.replacement == null and live.invalidation == null);
        try t.expectEqual(@as(u8, 0), run.control.scheduled.intents[intent.index].state.load(.acquire));
        try t.expectEqual(.free, run.control.resident_transaction_slot.state.load(.acquire));
        const candidate = run.owner.reload.candidate.?;
        const registry = candidate.registry_handle.?;
        const entry = try run.owner.generations.get(registry);
        try t.expectEqual(@as(u64, 1), entry.snapshot_slots);
        try t.expectEqual(@as(u64, 0), entry.prepared_music_groups);
        try t.expectEqual(@as(u64, 0), entry.control_plan_leases);
        try t.expectEqual(@as(u64, 0), entry.play_envelopes);
        try t.expectEqual(@as(u64, 0), entry.borrowed_resident_pcm);
        const next_slot = (run.control.published_slot.load(.acquire) + 1) % run.control.snapshots.len;
        const previous_snapshot = run.control.snapshots[next_slot].snapshot.generation;
        for (&run.control.snapshots, 0..) |*slot, index| {
            try t.expectEqual(@as(u32, 0), slot.readers.load(.acquire));
            if (index == next_slot) {
                const credit = slot.generation_credits[registry.index].?;
                try t.expectEqual(registry, credit.registry);
                try t.expectEqual(previous_snapshot, credit.snapshot_generation);
            } else try t.expect(slot.generation_credits[registry.index] == null);
        }
        // One ordinary Control publication reuses that exact next slot. There
        // is no callback, reopen, shutdown or synthetic release in this drain.
        try run.pump();
        try t.expectEqual(next_slot, run.control.published_slot.load(.acquire));
        try t.expect(run.control.snapshots[next_slot].snapshot.generation > previous_snapshot);
        try t.expect(run.control.snapshots[next_slot].generation_credits[registry.index] == null);
        try t.expectEqual(@as(u64, 0), (try run.owner.generations.get(registry)).snapshot_slots);
        const result = try run.owner.pollReloadV1(ticket);
        try t.expect(run.owner.reload.candidate == null);
        try t.expectError(error.InvalidHandle, run.owner.generations.get(registry));
        try t.expectEqual(true, run.backend.lost);
        try t.expectEqual(frame, run.renderer.renderFrame());
        try t.expectEqual(.failed, std.meta.activeTag(result));
        try t.expectEqual(.cancelled, result.failed);
        try t.expectEqual(@as(u8, 0), run.control.scheduled.intents[intent.index].state.load(.acquire));
        try t.expectEqual(intent.generation, run.control.scheduled.intents[intent.index].generation);
        try t.expectError(error.InvalidState, run.control.cancellationResult(intent));
        try t.expectEqual(run.control.scheduled.intent_read.load(.acquire), run.control.scheduled.intent_write.load(.acquire));
        try t.expectEqual(.free, run.control.resident_transaction_slot.state.load(.acquire));
        try run.owner.acknowledgeReloadV1(ticket);
        try t.expectError(error.StaleResidentTransaction, run.owner.acknowledgeReloadV1(ticket));
        var accepted: u32 = 0;
        var terminal: u32 = 0;
        while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket)) {
            if (receipt.event == .accepted) accepted += 1 else terminal += 1;
        };
        try t.expectEqual(@as(u32, 1), accepted);
        try t.expectEqual(@as(u32, 1), terminal);
        try run.backend.reopen(2);
        try t.expectEqual(.recovered, (try recover(run)).stage);
        try t.expectEqual(transport, run.control.scheduled.transport_epoch);
        try t.expectEqual(asset, run.control.scheduled.asset_generation);
        try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
        try account(run);
    }
}

test "repeated accepted loss while cancellation is draining retains the real source but completed stop does not" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const fresh = try build(2, false);
    defer a.free(fresh);
    var maps = try Maps.init(bytes, fresh);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer finishDeviceRun(run) catch |err| std.debug.print("device test cleanup: {t}\n", .{err});
    const original = try run.control.musicVoiceObservation(run.owner.active_group.?);
    const original_segment = (try run.owner.snapshotV1()).rendering_segment;
    const ticket = try prepared(run, fresh, &maps, .{});
    try run.owner.cancelReloadV1(ticket);
    const intent = run.owner.live_reload.?.invalidation.?;
    try run.backend.notifyLost();
    _ = try run.owner.controlTickV1(0); // actual acceptance, zero ingress budget
    try t.expectEqual(.draining, (try run.owner.deviceRecoveryStatusV1()).stage);
    try t.expectEqual(@as(u8, 1), run.control.scheduled.intents[intent.index].state.load(.acquire));
    try t.expect(run.owner.deviceEpochAcceptedV1(2));
    try run.backend.reopen(2);
    const frame = run.renderer.renderFrame();
    try run.backend.notifyLost(); // no callback or cancellation drain in between
    _ = try run.owner.controlTickV1(0);
    try t.expect(run.owner.deviceEpochAcceptedV1(3));
    try t.expectEqual(.draining, (try run.owner.deviceRecoveryStatusV1()).stage);
    try t.expectEqual(frame, run.renderer.renderFrame());
    try run.pump();
    try run.pump();
    const pending = try run.owner.deviceRecoveryStatusV1();
    try t.expectEqual(.scheduled, pending.stage);
    try t.expect(pending.restart_frame.? > frame);
    try t.expectEqual(original_segment.value(), run.owner.device_recovery_state.?.physical.?.segment);
    try t.expectEqual(original.cursor, run.owner.device_recovery_state.?.physical.?.cursor);
    try t.expect((try run.owner.pollReloadV1(ticket)) == .failed);
    try run.owner.acknowledgeReloadV1(ticket);
    try run.backend.reopen(3);
    try t.expectEqual(.recovered, (try recover(run)).stage);
    try t.expectEqual(original_segment, (try run.owner.snapshotV1()).rendering_segment);
    _ = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    try t.expect(run.owner.active_group == null);
    try run.backend.notifyLost();
    try run.pump();
    const stopped = try run.owner.deviceRecoveryStatusV1();
    try t.expectEqual(@as(u64, 4), stopped.device_epoch);
    try t.expectEqual(.stopped, stopped.stage);
    try t.expect(stopped.restart_frame == null);
    try run.backend.reopen(4);
    try t.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
    try account(run);
}
