//! Explicit copied beat/bar stop binding on the existing public integrated owner.
//! Original four-stem Opus and independent decoders, genuine rolling supply,
//! exact public tickets, real scheduler phases and physical group terminals.
const std = @import("std");
const f = @import("sme-stream-reload-fixture");
const resident = @import("sme-runtime-v1-fixture");
const music = f.music;
const rt = f.rt;
const t = std.testing;
const a = t.allocator;
const Config = music.MusicRuntimeConfigV1;
const Binding = std.meta.Child(@FieldType(Config, "boundary_stop"));
const Ticket = music.MusicRequestTicketV1;
const Receipt = music.MusicRuntimeReceiptV1;
const Terminal = @FieldType(@FieldType(Receipt, "event"), "terminal");
const beat_frames: u64 = 24_000;
const ramp_frames: u64 = 32;

fn config(binding: Binding) Config {
    return .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 32, .streaming_reservation = .release_profile, .boundary_stop = binding };
}

const Ledger = struct {
    const Entry = struct {
        ticket: Ticket,
        accepted: usize = 0,
        accepted_frame: ?u64 = null,
        terminals: usize = 0,
        result: ?Terminal = null,
    };
    entries: [16]Entry = undefined,
    count: usize = 0,
    fn add(self: *Ledger, ticket: Ticket) usize {
        std.debug.assert(self.count < self.entries.len);
        const index = self.count;
        self.entries[index] = .{ .ticket = ticket };
        self.count += 1;
        return index;
    }
    fn collect(self: *Ledger, run: *resident.Run) !void {
        while (try run.owner.pollReceiptV1()) |receipt| {
            const entry = for (self.entries[0..self.count]) |*value| {
                if (std.meta.eql(value.ticket, receipt.ticket)) break value;
            } else return error.UnexpectedTicket;
            switch (receipt.event) {
                .accepted => |accepted| {
                    entry.accepted += 1;
                    try t.expect(entry.accepted_frame == null);
                    entry.accepted_frame = accepted.render_frame;
                },
                .terminal => |result| {
                    entry.terminals += 1;
                    try t.expect(entry.result == null);
                    entry.result = result;
                },
            }
        }
    }
    fn exact(self: *const Ledger) !void {
        for (self.entries[0..self.count]) |entry| {
            try t.expectEqual(@as(usize, 1), entry.accepted);
            try t.expectEqual(@as(usize, 1), entry.terminals);
            try t.expect(entry.result != null);
        }
    }
};

fn clear(run: *resident.Run) !void {
    while (try run.owner.pollReceiptV1()) |_| {}
    while (try run.owner.pollPhaseReceiptV1()) |_| {}
}
fn renderPump(run: *resident.Run, frames: u32) !void {
    a.free(try run.render(frames));
    try run.pump();
}
fn residentTo(run: *resident.Run, frame: u64) !void {
    try t.expect(run.renderer.renderFrame() <= frame);
    while (run.renderer.renderFrame() < frame) {
        try renderPump(run, @intCast(@min(256, frame - run.renderer.renderFrame())));
    }
}
fn createStream(bytes: []const u8, binding: Binding) !*f.Rig {
    const rig = try f.Rig.createWithConfig(config(binding));
    errdefer rig.finish() catch @panic("boundary stream construction cleanup failed");
    const provider = try rig.addProvider(0, bytes);
    try rig.load(bytes, provider);
    try rig.start();
    try clear(rig.run);
    return rig;
}

/// Only fixture BPM/meter, a real start anchor, original acceptance and the
/// actual scheduling frontier enter this oracle. Never calls Clock.strictNext.
fn expectedBoundary(start: u64, accepted: u64, frontier: u64, period: u64) !u64 {
    try t.expect(accepted >= start);
    var n = (accepted - start) / period + 1;
    if (frontier > start) n = @max(n, std.math.divCeil(u64, frontier - start, period) catch unreachable);
    return try std.math.add(u64, start, try std.math.mul(u64, n, period));
}

const Scheduled = struct { ledger_index: usize, boundary: u64, group: rt.GroupHandle };
fn schedule(rig: *f.Rig, ledger: *Ledger, binding: Binding) !Scheduled {
    const group = rig.run.owner.active_group.?;
    const frontier = try rig.run.control.earliestPlanFrame();
    const index = ledger.add(try rig.run.owner.submitV1(rig.run.bank.?, .{ .stop = .next_boundary }));
    try rig.run.pump();
    try ledger.collect(rig.run);
    const entry = ledger.entries[index];
    try t.expectEqual(@as(usize, 1), entry.accepted);
    try t.expectEqual(@as(usize, 0), entry.terminals);
    const boundary = try expectedBoundary(rig.start_frame, entry.accepted_frame.?, frontier, if (binding == .next_beat) beat_frames else f.bar_frames);
    const status = try rig.run.owner.snapshotV1();
    try t.expectEqual(.playing, status.state);
    try t.expect(status.pending);
    try t.expectEqual(group, rig.run.owner.active_group.?);
    try t.expect((try rig.run.control.musicGroupTerminal(group)) == null);
    return .{ .ledger_index = index, .boundary = boundary, .group = group };
}

const Stream = struct {
    handle: rt.streaming.Handle,
    identity: rt.streaming.SourceIdentity,
    ring: *rt.streaming.Ring,
    consumed: u64,
    produced: u64,
};
fn streams(rig: *f.Rig, oracle: *const f.Oracle, group: rt.GroupHandle) ![f.stem_count]Stream {
    const physical = rig.run.renderer.musicGroup(group) orelse return error.MissingGroup;
    const service = rig.run.owner.owned_streaming.?;
    try t.expectEqual(@as(u16, f.stem_count), physical.layer_count);
    var result: [f.stem_count]Stream = undefined;
    for (&result, 0..) |*entry, i| {
        const handle = try service.handleForSource(physical.layers[i].stream().?);
        const source = try service.renderSource(handle);
        const consumed = source.ring.consumed.load(.acquire);
        const produced = source.ring.produced.load(.acquire);
        try t.expectEqual(oracle.sound_ids[i], source.identity.asset);
        try t.expectEqual(service.profile.ring_frames, source.ring.capacity_frames);
        try t.expect(produced - consumed <= source.ring.capacity_frames);
        try t.expect(consumed <= source.ring.renderProduced());
        entry.* = .{ .handle = handle, .identity = source.identity, .ring = source.ring, .consumed = consumed, .produced = produced };
        if (i != 0) try t.expectEqual(result[0].consumed, consumed);
    }
    return result;
}

fn stoppedPcm(rig: *f.Rig, oracle: *const f.Oracle, frames: u32, boundary: u64) !void {
    const first = rig.run.renderer.renderFrame();
    const reads = rig.providers[0].?.reads;
    const pcm = try rig.run.render(frames);
    defer a.free(pcm);
    try t.expectEqual(reads, rig.providers[0].?.reads); // Render never performs source I/O.
    for (0..frames) |i| {
        const frame = first + i;
        const gain: f32 = if (frame < boundary) 1 else if (frame < boundary + ramp_frames) @as(f32, @floatFromInt(boundary + ramp_frames - frame)) / 32 else 0;
        const want = oracle.sampleAt((frame - rig.start_frame) % f.loop_frames) * gain;
        for (pcm[i * 2 ..][0..2]) |got| try t.expectApproxEqAbs(want, got, f.Oracle.tolerance);
    }
}

fn execute(rig: *f.Rig, oracle: *const f.Oracle, ledger: *Ledger, scheduled: Scheduled) !void {
    try rig.advance(scheduled.boundary - 32, oracle);
    try stoppedPcm(rig, oracle, 32, scheduled.boundary);
    try ledger.collect(rig.run);
    try t.expect(ledger.entries[scheduled.ledger_index].result == null);
    const before = try streams(rig, oracle, scheduled.group);
    try t.expect((try rig.run.control.musicGroupTerminal(scheduled.group)) == null);
    // Deliberately no Control collection between actual phase and physical tail.
    try stoppedPcm(rig, oracle, 32, scheduled.boundary);
    const terminal = (try rig.run.control.musicGroupTerminal(scheduled.group)) orelse return error.MissingGroupTerminal;
    try t.expectEqual(.stopped, terminal.reason);
    try t.expectEqual(scheduled.boundary + 32, terminal.boundary_frame);
    try t.expectEqual(@as(?u64, scheduled.boundary + 31), terminal.last_sample_frame);
    const after = try streams(rig, oracle, scheduled.group);
    for (before, after) |old, fresh| {
        try t.expectEqual(old.handle, fresh.handle);
        try t.expectEqual(old.identity, fresh.identity);
        try t.expectEqual(old.consumed + 32, fresh.consumed);
    }
    try stoppedPcm(rig, oracle, 64, scheduled.boundary);
    for (after) |entry| try t.expectEqual(entry.consumed, entry.ring.consumed.load(.acquire));
    try rig.run.pump();
    try ledger.collect(rig.run);
    const result = ledger.entries[scheduled.ledger_index].result orelse return error.MissingTerminal;
    try t.expect(result == .executed);
    try t.expectEqual(scheduled.boundary, result.executed.effective_frame);
    try t.expectEqual(.executed, result.executed.outcome);
    var phases: usize = 0;
    while (try rig.run.owner.pollPhaseReceiptV1()) |phase| {
        if (std.meta.eql(phase.token, result.executed.token)) {
            phases += 1;
            try t.expectEqualDeep(result.executed, phase);
        }
    }
    try t.expectEqual(@as(usize, 1), phases);
    try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
}

fn drain(rig: *f.Rig, ledger: *Ledger) !void {
    const unloading = (try rig.run.owner.drainStatusV1()).unloading;
    for (0..32) |_| {
        try rig.settle();
        a.free(try rig.run.render(64));
        try rig.run.pump();
        try ledger.collect(rig.run);
        const status = try rig.run.owner.drainStatusV1();
        if (status.pending_plans == 0 and status.prepared_stream_windows == 0 and status.in_flight_requests == 0 and status.active_music_groups == 0 and status.retired_music_groups == 0) {
            if (status.sample_leases != 0) {
                // Group release precedes rotation of the last Control snapshot
                // slots. Prove these retained tokens rather than skipping them.
                if (unloading) {
                    const generation = rig.run.owner.generation.?;
                    var snapshot_leases: u64 = 0;
                    for (&rig.run.control.snapshots) |*slot| {
                        for (slot.snapshot.voices[0..slot.snapshot.voice_count]) |voice| {
                            if (generation.ownsSampleOwner(voice.owner)) snapshot_leases += 1;
                        }
                    }
                    try t.expectEqual(status.sample_leases, snapshot_leases);
                }
                continue;
            }
            // Provider retirement needs genuine Worker close/unbind and the
            // subsequent Control generation handoff, even after PCM is silent.
            if (unloading and (status.unloading or status.provider_sources != 0 or status.source_close_pending)) continue;
            if (unloading) try t.expectEqual(.uninitialized, (try rig.run.owner.snapshotV1()).state);
            try t.expectEqual(@as(u32, 0), status.queued_requests);
            try t.expectEqual(@as(u32, 0), status.live_instances);
            try t.expectEqual(@as(u32, 0), status.source_continuity_descriptors);
            try t.expectEqual(@as(u64, 0), status.sample_leases);
            return;
        }
    }
    return error.BoundaryStopDidNotDrain;
}

test "boundary stop null stays unsupported and copied opt-in rejects unknown and unsupported config" {
    const plain = try resident.Run.create(.{ .kind = .offline, .control_driver = .integrated });
    defer plain.finish() catch @panic("default boundary cleanup failed");
    try plain.load();
    try t.expectError(error.UnsupportedOperation, plain.owner.submitV1(plain.bank.?, .{ .stop = .next_boundary }));
    try t.expect((try plain.owner.pollReceiptV1()) == null);
    var invalid = config(.next_beat);
    invalid.boundary_stop = @as(Binding, @enumFromInt(255));
    try t.expectError(error.UnsupportedCapability, invalid.validate());
    invalid = config(.next_beat);
    invalid.control_driver = .resident_split;
    try t.expectError(error.InvalidMode, invalid.validate());
    invalid = config(.next_beat);
    invalid.policy_support = .duck_v1;
    try t.expectError(error.UnsupportedCapability, invalid.validate());
    invalid = config(.next_beat);
    invalid.layer_gain.bindings = &.{.{ .layer = @enumFromInt(1), .parameter = @enumFromInt(2) }};
    try t.expectError(error.UnsupportedCapability, invalid.validate());
    invalid = config(.next_beat);
    invalid.crossfade.bindings = &.{.{ .transition_id = 1, .curve = .linear }};
    try t.expectError(error.UnsupportedCapability, invalid.validate());
    invalid = config(.next_beat);
    invalid.snapshot_profile = .stream_direct_v1;
    try t.expectError(error.UnsupportedCapability, invalid.validate());
    invalid = config(.next_beat);
    invalid.streamed_fill_mode = .rolling_high_watermark;
    try t.expectError(error.UnsupportedCapability, invalid.validate());
    var caller = config(.next_beat);
    const copied = try resident.Run.create(caller);
    defer copied.finish() catch @panic("copied binding cleanup failed");
    caller.boundary_stop = .next_bar;
    try t.expectEqual(@as(?Binding, .next_beat), copied.owner.config_v1.boundary_stop);
}

test "boundary stop opt-in does not admit recording or resident snapshot composition" {
    const run = try resident.Run.create(config(.next_bar));
    defer run.finish() catch @panic("boundary capture cleanup failed");
    try run.load();
    try t.expectError(error.UnsupportedCapability, run.owner.beginRecordingV1(.resident_serial_v1));
    try t.expectError(error.UnsupportedCapability, run.owner.captureStateV1(run.bank.?));
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).resident_state_transactions);
}

test "boundary stop resident ready and paused reject while music-only success preserves ordinary SFX" {
    const run = try resident.Run.create(config(.next_beat));
    defer run.finish() catch @panic("resident boundary cleanup failed");
    try run.load();
    // The normal compiler's verified fixture has a 4,800-frame looping tempo;
    // one beat is one 1/4 bar. Pause/resume changes the anchor, not its period.
    const source = run.owner.generation.?.loaded.tables.segments[resident.source.segment_calm_index];
    try t.expectEqual(@as(u64, 0), source.loop_start);
    try t.expectEqual(resident.source.bar_frames, source.loop_end);
    var ledger: Ledger = .{};
    const empty = ledger.add(try run.owner.submitV1(run.bank.?, .{ .stop = .next_boundary }));
    try run.pump();
    try ledger.collect(run);
    try t.expectEqual(.invalid_state, ledger.entries[empty].result.?.rejected);
    _ = try run.start();
    try clear(run);
    const pause = ledger.add(try run.owner.submitV1(run.bank.?, .pause));
    try run.pump();
    try renderPump(run, 256);
    try ledger.collect(run);
    try t.expect(ledger.entries[pause].result.? == .executed);
    const paused = ledger.add(try run.owner.submitV1(run.bank.?, .{ .stop = .next_boundary }));
    try run.pump();
    try ledger.collect(run);
    try t.expectEqual(.invalid_state, ledger.entries[paused].result.?.rejected);
    const resumed = ledger.add(try run.owner.submitV1(run.bank.?, .@"resume"));
    try run.pump();
    try renderPump(run, 256);
    try ledger.collect(run);
    try t.expect(ledger.entries[resumed].result.? == .executed);
    const lease = try run.owner.acquireSound(@enumFromInt(run.bank.?.asset_generation), resident.source.sound_sfx);
    const instance = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = instance, .owner = lease.owner, .params = .{ .loop = true, .bus = .sfx, .gain = 0.25, .lowpass_hz = 24000, .pan = -1 } });
    lease.release();
    const stopped = ledger.add(try run.owner.submitV1(run.bank.?, .{ .stop = .next_boundary }));
    try run.pump();
    for (0..32) |_| try renderPump(run, 256);
    try ledger.collect(run);
    try t.expect(ledger.entries[stopped].result.? == .executed);
    const pcm = try run.render(256);
    defer a.free(pcm);
    try t.expect(resident.peak(pcm) > 0.001);
    try t.expect(run.control.desired[instance.index].active);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).live_instances);
    try run.control.submitStop(.{ .instance = instance, .fade_frames = 0 });
    for (0..4) |_| try renderPump(run, 256);
    try ledger.collect(run);
    try ledger.exact();
}

test "boundary stop real four-stem beat uses strict before on after and actual frontier" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    // First is committable, second misses only because the actual 128-frame
    // frontier crosses the beat, and the final two prove strict acceptance.
    for ([_]u64{ beat_frames - 256, beat_frames - 64, beat_frames, beat_frames + 32 }) |offset| {
        const rig = try createStream(bytes, .next_beat);
        defer rig.finish() catch @panic("beat boundary cleanup failed");
        try rig.advance(rig.start_frame + offset, &oracle);
        var ledger: Ledger = .{};
        const scheduled = try schedule(rig, &ledger, .next_beat);
        try t.expectEqual(rig.start_frame + if (offset == beat_frames - 256) beat_frames else 2 * beat_frames, scheduled.boundary);
        try execute(rig, &oracle, &ledger, scheduled);
        try drain(rig, &ledger);
        try ledger.exact();
    }
}

test "boundary stop future bar preserves four rolling stems through loop seam and exact 32-frame ramp" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createStream(bytes, .next_bar);
    defer rig.finish() catch @panic("bar boundary cleanup failed");
    try rig.advance(rig.start_frame + f.loop_frames - f.bar_frames + 1024, &oracle);
    var ledger: Ledger = .{};
    const scheduled = try schedule(rig, &ledger, .next_bar);
    try t.expectEqual(rig.start_frame + f.loop_frames, scheduled.boundary);
    const before = try streams(rig, &oracle, scheduled.group);
    const reads = rig.providers[0].?.reads;
    try rig.advance(scheduled.boundary - 256, &oracle);
    const after = try streams(rig, &oracle, scheduled.group);
    for (before, after) |old, fresh| {
        try t.expectEqual(old.handle, fresh.handle);
        try t.expectEqual(old.identity, fresh.identity);
        try t.expect(fresh.produced > old.produced + 3 * rt.streaming.release_profile.ring_frames);
    }
    try t.expect(rig.providers[0].?.reads > reads);
    try t.expectEqual(.playing, (try rig.run.owner.snapshotV1()).state);
    for (rig.run.owner.generation.?.windows) |entry| if (entry) |window| try t.expect(!window.retiring);
    try execute(rig, &oracle, &ledger, scheduled);
    try drain(rig, &ledger);
    try ledger.exact();
}

test "boundary stop pending Busy tickets cannot overwrite original acceptance or stop custody" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createStream(bytes, .next_beat);
    defer rig.finish() catch @panic("busy boundary cleanup failed");
    var ledger: Ledger = .{};
    const scheduled = try schedule(rig, &ledger, .next_beat);
    const accepted = ledger.entries[scheduled.ledger_index].accepted_frame.?;
    const token = rig.run.owner.pending.?.token;
    try rig.advance(rig.run.renderer.renderFrame() + 512, &oracle);
    for ([_]music.MusicRequestPayload{ .pause, .{ .stop = .next_boundary }, .{ .set_state = .{ .state = f.state } }, .{ .set_context = .{ .key = @enumFromInt(1), .value = .{ .boolean = true } } } }) |payload| {
        const index = ledger.add(try rig.run.owner.submitV1(rig.run.bank.?, payload));
        try rig.run.pump();
        try ledger.collect(rig.run);
        try t.expectEqual(.request_in_progress, ledger.entries[index].result.?.rejected);
        try t.expect(ledger.entries[index].accepted_frame.? > accepted);
        try t.expectEqual(token, rig.run.owner.pending.?.token);
        try t.expectEqual(scheduled.group, rig.run.owner.active_group.?);
    }
    try execute(rig, &oracle, &ledger, scheduled);
    try drain(rig, &ledger);
    try ledger.exact();
}

test "boundary stop emergency supersedes future work with separate exact terminals" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createStream(bytes, .next_bar);
    defer rig.finish() catch @panic("emergency boundary cleanup failed");
    var ledger: Ledger = .{};
    const scheduled = try schedule(rig, &ledger, .next_bar);
    const emergency = ledger.add(try rig.run.owner.submitV1(rig.run.bank.?, .{ .stop = .emergency_ramp }));
    try rig.run.pump();
    try drain(rig, &ledger);
    try t.expectEqual(.cancelled, ledger.entries[scheduled.ledger_index].result.?.rejected);
    try t.expect(ledger.entries[emergency].result.? == .executed);
    try t.expect(ledger.entries[emergency].result.?.executed.effective_frame < scheduled.boundary);
    // The old future gate remains dead even after a fresh source incarnation.
    try rig.start();
    try t.expect(!rig.run.owner.active_group.?.eql(scheduled.group));
    try rig.advance(scheduled.boundary + 256, &oracle);
    try t.expectEqual(.playing, (try rig.run.owner.snapshotV1()).state);
    try ledger.collect(rig.run);
    try ledger.exact();
}

test "boundary stop phase that wins before emergency collection stays executed" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createStream(bytes, .next_beat);
    defer rig.finish() catch @panic("phase race boundary cleanup failed");
    var ledger: Ledger = .{};
    const scheduled = try schedule(rig, &ledger, .next_beat);
    try rig.advance(scheduled.boundary - 32, &oracle);
    try stoppedPcm(rig, &oracle, 32, scheduled.boundary);
    // The adapter has no buffered samples here. One real Render frame executes
    // the phase while leaving 31 tail frames and its receipt uncollected.
    try t.expectEqual(@as(usize, 0), rig.run.backend.adapter.pending_len);
    var onset: [2]f32 = undefined;
    rig.run.renderer.render(&onset, 1, 2);
    const want = oracle.sampleAt((scheduled.boundary - rig.start_frame) % f.loop_frames);
    for (onset) |got| try t.expectApproxEqAbs(want, got, f.Oracle.tolerance);
    const emergency = ledger.add(try rig.run.owner.submitV1(rig.run.bank.?, .{ .stop = .emergency_ramp }));
    try rig.run.pump();
    try drain(rig, &ledger);
    const actual = ledger.entries[scheduled.ledger_index].result.?;
    try t.expect(actual == .executed);
    try t.expectEqual(scheduled.boundary, actual.executed.effective_frame);
    try t.expect(ledger.entries[emergency].result != null);
    try ledger.exact();
}

test "boundary stop unload invalidates the future phase and closes every provider token" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    const rig = try createStream(bytes, .next_bar);
    defer rig.finish() catch @panic("unload boundary cleanup failed");
    var ledger: Ledger = .{};
    const scheduled = try schedule(rig, &ledger, .next_bar);
    try t.expectError(error.DrainPending, rig.run.owner.unloadBank(rig.run.bank.?));
    try drain(rig, &ledger);
    for (0..32) |_| {
        try rig.settle();
        a.free(try rig.run.render(64));
        if ((try rig.run.owner.snapshotV1()).state == .uninitialized) break;
    }
    try t.expectEqual(.uninitialized, (try rig.run.owner.snapshotV1()).state);
    try rig.providers[0].?.expectReleased();
    try ledger.collect(rig.run);
    try t.expect(ledger.entries[scheduled.ledger_index].result.? != .executed);
    try ledger.exact();
    try residentTo(rig.run, scheduled.boundary + 64);
    try ledger.collect(rig.run);
    try ledger.exact();
}

fn queuedJob(rig: *f.Rig) !u64 {
    for (rig.run.owner.owned_streaming.?.jobs) |job| {
        if (job.state.load(.acquire) == .queued) return job.descriptor.job;
    }
    return error.MissingRealWorkerJob;
}
fn queueRefill(rig: *f.Rig, oracle: *const f.Oracle) !u64 {
    // No Worker during this short progression. Real consumed demand creates a
    // refill; no ring coordinates, readiness bits or job outcomes are edited.
    for (0..256) |_| {
        if (queuedJob(rig)) |job| return job else |err| if (err != error.MissingRealWorkerJob) return err;
        try rig.render(32, oracle);
        try rig.run.pump();
    }
    return error.MissingRealWorkerJob;
}

test "boundary stop shutdown retains a running real refill until its late completion drains" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try f.Rig.createWithConfig(config(.next_bar));
    defer rig.finish() catch @panic("shutdown boundary cleanup failed");
    try rig.enableWorkerThread();
    const provider = try rig.addProvider(0, bytes);
    try rig.load(bytes, provider);
    try rig.start();
    try clear(rig.run);
    var ledger: Ledger = .{};
    const scheduled = try schedule(rig, &ledger, .next_bar);
    var barrier: f.JobBarrier = .{ .job_id = try queueRefill(rig, &oracle) };
    try rig.blockJob(&barrier);
    defer if (rig.held_job != null) rig.releaseJob(&barrier) catch @panic("held shutdown job did not return");
    try rig.run.owner.shutdown();
    for (0..8) |_| try renderPump(rig.run, 64);
    try ledger.collect(rig.run);
    try t.expectError(error.DrainPending, rig.run.owner.destroyQuiescent());
    try t.expect(barrier.entered.load(.acquire));
    try t.expectEqual(@as(usize, 0), provider.actual.counts.closed);
    try rig.releaseJob(&barrier);
    try drain(rig, &ledger);
    try t.expect(ledger.entries[scheduled.ledger_index].result.? != .executed);
    try ledger.exact();
}

test "boundary stop real failed provider read cancels before the future phase without forged execution" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createStream(bytes, .next_bar);
    defer rig.finish() catch @panic("failed provider boundary cleanup failed");
    var ledger: Ledger = .{};
    const scheduled = try schedule(rig, &ledger, .next_bar);
    const provider = rig.providers[0].?;
    provider.fail_read_call = provider.reads + 1;
    var raw_failure = false;
    var provider_failed = false;
    for (0..1024) |_| {
        _ = try rig.workerOne();
        rig.run.pump() catch |err| {
            if (err != error.SourceReadFailed) return err;
            raw_failure = true;
        };
        a.free(try rig.run.render(64));
        try ledger.collect(rig.run);
        for (provider.events[0..provider.event_count]) |event| {
            if (event.operation == .read) if (event.failure) |failure| {
                if (failure == error.SourceReadFailed) provider_failed = true;
            };
        }
        if (provider_failed and (try rig.run.owner.snapshotV1()).stream_fault_count != 0 and ledger.entries[scheduled.ledger_index].result != null) break;
    }
    try t.expect(provider_failed and raw_failure);
    try t.expect(rig.run.renderer.renderFrame() < scheduled.boundary);
    try t.expect((try rig.run.owner.snapshotV1()).stream_fault_count != 0);
    try t.expect(ledger.entries[scheduled.ledger_index].result.? != .executed);
    try drain(rig, &ledger);
    try ledger.exact();
}

test "boundary stop slow real refill faults before boundary and late Worker cannot revive it" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try f.Rig.createWithConfig(config(.next_bar));
    defer rig.finish() catch @panic("slow provider boundary cleanup failed");
    try rig.enableWorkerThread();
    const provider = try rig.addProvider(0, bytes);
    try rig.load(bytes, provider);
    try rig.start();
    try clear(rig.run);
    var ledger: Ledger = .{};
    const scheduled = try schedule(rig, &ledger, .next_bar);
    var barrier: f.JobBarrier = .{ .job_id = try queueRefill(rig, &oracle) };
    try rig.blockJob(&barrier);
    defer if (rig.held_job != null) rig.releaseJob(&barrier) catch @panic("held slow job did not return");
    const reserve = try rig.minimumReserve();
    try t.expect(rig.run.renderer.renderFrame() + reserve + 64 < scheduled.boundary);
    a.free(try rig.run.render(@intCast(reserve + 64)));
    for (0..8) |_| try renderPump(rig.run, 64);
    try ledger.collect(rig.run);
    const status = try rig.run.owner.snapshotV1();
    try t.expectEqual(@as(u64, 1), status.stream_fault_count);
    try t.expectEqual(scheduled.group.generation, status.stream_fault.?.group_incarnation);
    try rig.releaseJob(&barrier);
    var late_seen = false;
    for (rig.run.owner.owned_streaming.?.jobs) |job| if (job.descriptor.job == barrier.job_id and job.state.load(.acquire) == .completed) {
        late_seen = true;
        try t.expectEqual(.cancelled, job.outcome);
    };
    try t.expect(late_seen);
    try drain(rig, &ledger);
    try t.expect(ledger.entries[scheduled.ledger_index].result.? != .executed);
    try residentTo(rig.run, scheduled.boundary + 64);
    try ledger.collect(rig.run);
    try ledger.exact();
}
// Append to tests/sme/runtime_boundary_stop_test.zig after the frozen run.
// Reuses its real fixtures, independent PCM oracle, ticket ledger and drain.

test "boundary stop observation-gap retry preserves acceptance and resamples the real frontier" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createStream(bytes, .next_beat);
    defer rig.finish() catch @panic("deferred boundary cleanup failed");
    const group = rig.run.owner.active_group.?;
    rig.run.owner.test_source_observation_unavailable = true;
    defer rig.run.owner.test_source_observation_unavailable = false;
    var ledger: Ledger = .{};
    const index = ledger.add(try rig.run.owner.submitV1(rig.run.bank.?, .{ .stop = .next_boundary }));
    try rig.run.pump();
    try ledger.collect(rig.run);
    const accepted = ledger.entries[index].accepted_frame.?;
    const original = rig.run.owner.action_boundary_stop.?;
    try t.expectEqual(accepted, original.accepted.accepted_control_frame);
    try t.expectEqual(group, original.group);
    try t.expectEqual(@as(usize, 1), ledger.entries[index].accepted);
    try t.expect(ledger.entries[index].result == null);
    try t.expect(rig.run.owner.pending == null);
    try t.expectEqual(.playing, (try rig.run.owner.snapshotV1()).state);

    // The first beat was feasible at acceptance. Keep decoding and comparing
    // real PCM while the genuine observation seam prevents publication.
    try rig.advance(rig.start_frame + beat_frames - 64, &oracle);
    try t.expectEqualDeep(original, rig.run.owner.action_boundary_stop.?);
    try t.expect(rig.run.owner.pending == null);
    const paused = ledger.add(try rig.run.owner.submitV1(rig.run.bank.?, .pause));
    try rig.run.pump();
    try ledger.collect(rig.run);
    try t.expectEqual(.request_in_progress, ledger.entries[paused].result.?.rejected);
    try t.expect(ledger.entries[paused].accepted_frame.? > accepted);
    try t.expectEqualDeep(original, rig.run.owner.action_boundary_stop.?);
    try t.expectEqual(group, rig.run.owner.active_group.?);
    try t.expect(ledger.entries[index].result == null);

    const frontier = try rig.run.control.earliestPlanFrame();
    const boundary = try expectedBoundary(rig.start_frame, accepted, frontier, beat_frames);
    try t.expectEqual(rig.start_frame + 2 * beat_frames, boundary);
    rig.run.owner.test_source_observation_unavailable = false;
    try rig.run.pump();
    try ledger.collect(rig.run);
    try t.expect(rig.run.owner.action_boundary_stop == null);
    try t.expectEqualDeep(original, rig.run.owner.pending.?.boundary_stop.?);
    try t.expectEqual(@as(usize, 1), ledger.entries[index].accepted);
    try t.expectEqual(@as(usize, 0), ledger.entries[index].terminals);
    try execute(rig, &oracle, &ledger, .{ .ledger_index = index, .boundary = boundary, .group = group });
    try drain(rig, &ledger);
    try ledger.exact();
}

test "boundary stop unpublished observation-gap action is superseded by a real emergency" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createStream(bytes, .next_bar);
    defer rig.finish() catch @panic("unpublished emergency cleanup failed");
    rig.run.owner.test_source_observation_unavailable = true;
    defer rig.run.owner.test_source_observation_unavailable = false;
    var ledger: Ledger = .{};
    const deferred = ledger.add(try rig.run.owner.submitV1(rig.run.bank.?, .{ .stop = .next_boundary }));
    try rig.run.pump();
    try ledger.collect(rig.run);
    const original = rig.run.owner.action_boundary_stop.?;
    try t.expect(rig.run.owner.pending == null);
    try t.expect(ledger.entries[deferred].result == null);
    try rig.advance(rig.run.renderer.renderFrame() + 512, &oracle);
    try t.expectEqualDeep(original, rig.run.owner.action_boundary_stop.?);
    const emergency = ledger.add(try rig.run.owner.submitV1(rig.run.bank.?, .{ .stop = .emergency_ramp }));
    try rig.run.pump();
    try ledger.collect(rig.run);
    try t.expectEqual(.cancelled, ledger.entries[deferred].result.?.rejected);
    try t.expect(rig.run.owner.action_boundary_stop == null);
    try drain(rig, &ledger);
    const result = ledger.entries[emergency].result.?;
    try t.expect(result == .executed);
    try t.expect(result.executed.effective_frame < rig.start_frame + f.bar_frames);
    try ledger.exact();
    try residentTo(rig.run, rig.start_frame + f.bar_frames + 64);
    try ledger.collect(rig.run);
    try ledger.exact();
}

test "boundary stop unload cancellation queue pressure preserves admission and live supply until retry" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    // A genuine silent ordinary SFX voice supplies legal reserved-lane stop
    // commands. No queue positions, scheduler cells or readiness are patched.
    var silence = try rt.SampleOwner.init(&.{ 0, 0 });
    defer silence.retire();
    const rig = try createStream(bytes, .next_bar);
    defer rig.finish() catch @panic("pressure unload cleanup failed");
    const instance = try rig.run.control.reserveInstance();
    try rig.run.control.submitPlay(.{ .instance = instance, .owner = &silence, .params = .{ .loop = true, .bus = .sfx } });
    try rig.run.pump();
    try rig.advance(rig.run.renderer.renderFrame() + 64, &oracle);
    try t.expect(rig.run.control.desired[instance.index].active);
    var ledger: Ledger = .{};
    const scheduled = try schedule(rig, &ledger, .next_bar);
    const before = try streams(rig, &oracle, scheduled.group);
    const admission = rig.run.owner.admission_handle.load(.acquire);
    const token = rig.run.owner.pending.?.token;
    const retirement = rig.run.owner.generation.?.retirement.load(.acquire);
    try t.expect(admission != 0);
    try t.expect(!rig.run.owner.unloading);
    try t.expect(rig.run.owner.pending.?.invalidation == null);
    for (rig.run.owner.generation.?.windows) |entry| if (entry) |window| try t.expect(!window.retiring);
    for (before) |stream| try t.expect(!stream.ring.stopped.load(.acquire));
    for (0..rt.reserved_command_capacity) |_| try rig.run.control.submitStop(.{ .instance = instance, .fade_frames = 0 });
    try t.expectError(error.CommandQueueFull, rig.run.control.submitStop(.{ .instance = instance, .fade_frames = 0 }));
    try t.expectError(error.CommandQueueFull, rig.run.owner.unloadBank(rig.run.bank.?));
    try t.expectEqual(admission, rig.run.owner.admission_handle.load(.acquire));
    try t.expect(!rig.run.owner.unloading);
    try t.expectEqual(.playing, (try rig.run.owner.snapshotV1()).state);
    try t.expectEqual(scheduled.group, rig.run.owner.active_group.?);
    try t.expectEqual(token, rig.run.owner.pending.?.token);
    try t.expect(rig.run.owner.pending.?.invalidation == null);
    try t.expectEqual(retirement, rig.run.owner.generation.?.retirement.load(.acquire));
    try t.expectEqualDeep(before, try streams(rig, &oracle, scheduled.group));
    for (rig.run.owner.generation.?.windows) |entry| if (entry) |window| try t.expect(!window.retiring);
    for (before) |stream| try t.expect(!stream.ring.stopped.load(.acquire));
    try ledger.collect(rig.run);
    try t.expect(ledger.entries[scheduled.ledger_index].result == null);

    // Drain the real reserved lane, then prove that failed unload left enough
    // custody for fresh decode and consumption beyond two complete ring spans.
    const reads = rig.providers[0].?.reads;
    try rig.run.pump();
    try rig.advance(rig.run.renderer.renderFrame() + 2 * rt.streaming.release_profile.ring_frames, &oracle);
    const after = try streams(rig, &oracle, scheduled.group);
    for (before, after) |old, fresh| {
        try t.expectEqual(old.handle, fresh.handle);
        try t.expectEqual(old.identity, fresh.identity);
        try t.expect(fresh.produced > old.produced);
    }
    try t.expect(rig.providers[0].?.reads > reads);
    try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
    try t.expectError(error.DrainPending, rig.run.owner.unloadBank(rig.run.bank.?));
    try drain(rig, &ledger);
    try t.expectEqual(.uninitialized, (try rig.run.owner.snapshotV1()).state);
    try rig.providers[0].?.expectReleased();
    try t.expect(ledger.entries[scheduled.ledger_index].result.? != .executed);
    try t.expectEqual(@as(u32, 1), silence.referenceCount());
    try ledger.exact();
    try residentTo(rig.run, scheduled.boundary + 64);
    try ledger.collect(rig.run);
    try ledger.exact();
}
// Append to runtime_boundary_stop_test.zig only after review/build approval.
// One source-only derivative; no completed bank or runtime state is patched.

test "boundary stop rejects a genuinely armed authored resident fallback and returns all custody" {
    const source = resident.source;
    const original_segment = "id=\"early-calm-segment\"\n";
    const fallback_segment = "id=\"early-sfx-asset\"\n";
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, source.source, original_segment));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, source.source, fallback_segment));
    const with_edge = try std.mem.replaceOwned(u8, a, source.source, original_segment, original_segment ++ "fallback_segment=\"early-sfx-asset\"\n");
    defer a.free(with_edge);
    const authored = try std.mem.replaceOwned(u8, a, with_edge, fallback_segment, fallback_segment ++ "emergency=true\n");
    defer a.free(authored);
    const bytes = try source.buildSource(a, authored);
    defer a.free(bytes);
    for ([_]Binding{ .next_beat, .next_bar }) |binding| {
        const run = try resident.Run.create(config(binding));
        defer run.finish() catch @panic("authored fallback boundary cleanup failed");
        const load = try run.owner.loadBank(bytes);
        try t.expect(try run.owner.workerOneV1());
        const loaded = try run.owner.pollLoad(load);
        try t.expect(loaded == .ready);
        run.bank = loaded.ready.bank;
        try run.owner.acknowledgeLoad(load);
        _ = try run.start();
        try clear(run);
        const group = run.owner.active_group.?;
        const generation = run.owner.generation.?;
        try t.expect(generation.layer_owner == null);
        try t.expectEqual(source.segment_sfx_index, generation.loaded.tables.segments[source.segment_calm_index].fallback_segment);
        try t.expectEqual(@as(u8, 1), generation.loaded.tables.segments[source.segment_sfx_index].emergency);
        try t.expect(run.control.prepared_groups[group.index].emergency != null);
        // The real pre-armed fallback retains its resident PCM before any
        // negative request. Mere authored metadata is not our readiness proof.
        try t.expect(generation.owners[source.sound_sfx_index].referenceCount() > 1);
        const before = try run.control.musicGroupSource(group);
        var ledger: Ledger = .{};
        const boundary = ledger.add(try run.owner.submitV1(run.bank.?, .{ .stop = .next_boundary }));
        try run.pump();
        try ledger.collect(run);
        try t.expectEqual(.unsupported_capability, ledger.entries[boundary].result.?.rejected);
        try ledger.exact();
        try t.expect(run.owner.pending == null and run.owner.action_boundary_stop == null);
        try t.expectEqual(group, run.owner.active_group.?);
        try t.expectEqual(.playing, (try run.owner.snapshotV1()).state);
        try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
        // Pass two genuine musical boundaries; rejection must not arm a stop
        // or adopt the fallback, and the original resident loop stays audible.
        const pcm = try run.render(@intCast(2 * source.bar_frames));
        defer a.free(pcm);
        try t.expect(resident.peak(pcm) > 0.001);
        try run.pump();
        try t.expectEqualDeep(before, try run.control.musicGroupSource(group));
        try t.expect((try run.control.musicGroupTerminal(group)) == null);
        try ledger.collect(run);
        try ledger.exact();

        const emergency = ledger.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
        try run.pump();
        for (0..8) |_| try renderPump(run, 256);
        try ledger.collect(run);
        try t.expect(ledger.entries[emergency].result.? == .executed);
        try ledger.exact();
        try t.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
        for (0..32) |_| {
            try run.pump();
            _ = try run.owner.workerOneV1();
            try renderPump(run, 64);
            try ledger.collect(run);
            if ((try run.owner.snapshotV1()).state == .uninitialized) break;
        }
        try t.expectEqual(.uninitialized, (try run.owner.snapshotV1()).state);
        const drained = try run.owner.drainStatusV1();
        try t.expectEqual(@as(u64, 0), drained.sample_leases);
        try t.expectEqual(@as(u32, 0), drained.live_instances);
        try t.expectEqual(@as(u32, 0), drained.pending_plans);
        try t.expectEqual(@as(u32, 0), drained.active_music_groups);
        try t.expectEqual(@as(u32, 0), drained.retired_music_groups);
        try t.expectEqual(@as(u32, 0), drained.in_flight_requests);
        try t.expectEqual(@as(u32, 0), drained.provider_sources);
        try t.expectEqual(@as(u32, 0), drained.prepared_stream_windows);
        try t.expect(!drained.source_close_pending and !drained.unloading);
        try ledger.exact();
    }
}
