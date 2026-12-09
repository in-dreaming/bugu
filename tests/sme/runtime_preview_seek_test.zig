//! Integration README: public streamed preview-seek candidate, NOT RUN.
//!
//! Prepared against c5cfbbc749a93fdb3719a7cf60029eba6bf7afc7. This external
//! source has not been added to the checkout or build registry, or compiled.
//! Import this root with existing sme-stream-reload-fixture and
//! sme-runtime-v1-fixture modules after integrating the preview-seek owner.
//! Expected API: ConfigV1.preview_seek = .stream_same_segment_v1;
//! submitV1(bank, .{ .seek_preview = .{ .segment = id, .frame = frame } });
//! cancelSeekPreviewV1(ticket), after its real acceptance.
//!
//! Baseline SHA-256:
//! tests/fixtures/sme/stream_reload/fixture.zig
//!   6ce77883288d4149e23d7193b59883fad5571158e93f04c556042e08011afc8f
//! tests/fixtures/sme/runtime-v1/fixture.zig
//!   5b82b7c06fc04d25a85fbbd22404d5dfd330f089964c5848b727bab1955c4cfa
//! src/music/runtime_contract.zig
//!   11a9b0de60fdb13a11acbcc1627f9564c361e0e39b2c84b3c1ab53b63d4be8cb
//! src/music/resident_runtime.zig
//!   416709eb3d88585e0fead26d2edf7206c8e978f605b9e273ec76946d0f3c5398
//!
//! Scope: unchanged original four 8-second Opus stems; real sole Worker,
//! accepted Render visibility, exact request/phase receipts, independent full
//! decoder PCM at tolerance 2e-5, genuine ring wrap and authored loop wrap.
//! No readiness synthesis, live config patch, table mutation, shortened media,
//! whole-media runtime predecode, tick round-trip oracle, or bit-exact claim.
//! Nonzero source origins/intro need a separate source/oracle derivative:
//! current fixture Oracle requires source_start=0 and buildSource loop_start=0.
//! Gate-race/stale-source and Director-history coverage belongs to other roots.
const std = @import("std");
const f = @import("sme-stream-reload-fixture");
const resident = @import("sme-runtime-v1-fixture");
const music = f.music;
const rt = f.rt;
const t = std.testing;
const a = t.allocator;
const Config = music.MusicRuntimeConfigV1;
const Ticket = music.MusicRequestTicketV1;
const Receipt = music.MusicRuntimeReceiptV1;
const Terminal = @FieldType(@FieldType(Receipt, "event"), "terminal");
const Phase = @FieldType(Terminal, "executed");
const segment: music.SegmentId = @enumFromInt(f.segment_id);
const non_grid: u64 = 12_345;
const quantum: u32 = 32;

fn config() Config {
    return .{
        .kind = .offline,
        .control_driver = .integrated,
        .quantum_frames = quantum,
        .streaming_reservation = .release_profile,
        .preview_seek = .stream_same_segment_v1,
    };
}
fn frameRequest(target: u64) music.MusicRequestPayload {
    return .{ .seek_preview = .{ .segment = segment, .frame = target } };
}

const Ledger = struct {
    const Entry = struct {
        ticket: Ticket,
        accepted: usize = 0,
        accepted_frame: ?u64 = null,
        terminals: usize = 0,
        result: ?Terminal = null,
        phases: usize = 0,
    };
    entries: [16]Entry = undefined,
    count: usize = 0,
    unload_stop: ?struct { token: music.PhaseToken, frame: u64, phases: usize = 0 } = null,
    fn armUnloadStop(self: *Ledger, run: *resident.Run, group: rt.GroupHandle, bank: music.MusicBankRefV1) !void {
        try t.expect(self.unload_stop == null and run.owner.unloading);
        const pending = run.owner.pending orelse return error.MissingUnloadStop;
        try t.expectEqual(.stop, pending.operation);
        try t.expect(pending.request_ticket == null and pending.boundary_stop == null);
        try t.expect(run.owner.active_group.?.eql(group));
        const scheduled = try run.control.scheduled.get(pending.block);
        try t.expectEqual(@as(u16, 1), scheduled.block.count);
        const command = scheduled.block.commands[0];
        try t.expect(command.payload == .group_stop);
        try t.expect(command.payload.group_stop.group.eql(group));
        try t.expectEqual(rt.scheduler.default_profile.emergency_ramp_frames, command.payload.group_stop.release_frames);
        try t.expectEqualDeep(pending.token, command.identity.token);
        try t.expectEqual(bank.context, pending.token.context.value());
        try t.expectEqual(bank.asset_generation, pending.token.asset_generation.value());
        try t.expectEqual((try run.owner.snapshotV1()).transport_epoch, pending.token.transport_epoch.value());
        try t.expect(command.identity.execute_frame >= run.renderer.renderFrame());
        for (self.entries[0..self.count]) |entry| if (entry.result) |result| {
            if (result == .executed) try t.expect(!std.meta.eql(result.executed.token, pending.token));
        };
        // Unload has no public request ticket, but its genuine internal stop
        // publishes a phase diagnostic. Authenticate exactly that scheduled
        // command before Render runs; no unrelated phase is permitted.
        self.unload_stop = .{ .token = pending.token, .frame = command.identity.execute_frame };
    }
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
        while (try run.owner.pollPhaseReceiptV1()) |phase| {
            if (self.unload_stop) |*cleanup| if (std.meta.eql(cleanup.token, phase.token)) {
                try t.expectEqualDeep(Phase{ .token = cleanup.token, .outcome = .executed, .effective_frame = cleanup.frame }, phase);
                cleanup.phases += 1;
                try t.expectEqual(@as(usize, 1), cleanup.phases);
                continue;
            };
            const entry = for (self.entries[0..self.count]) |*value| {
                if (value.result) |result| {
                    if (result == .executed and std.meta.eql(result.executed.token, phase.token)) break value;
                }
            } else return error.UnexpectedPhase;
            try t.expectEqualDeep(entry.result.?.executed, phase);
            entry.phases += 1;
            try t.expectEqual(@as(usize, 1), entry.phases);
        }
    }
    fn exact(self: *const Ledger) !void {
        if (self.unload_stop) |cleanup| try t.expectEqual(@as(usize, 1), cleanup.phases);
        for (self.entries[0..self.count]) |entry| {
            try t.expectEqual(@as(usize, 1), entry.accepted);
            try t.expectEqual(@as(usize, 1), entry.terminals);
            try t.expect(entry.result != null);
            try t.expectEqual(@as(usize, @intFromBool(entry.result.? == .executed)), entry.phases);
        }
    }
};

/// Independent coordinate: a real executed frame and the requested exact frame.
/// Never derives expected PCM from owner clocks, physical cursor, or ring data.
const Timeline = struct {
    install: u64,
    target: u64 = 0,
    fn cursor(self: Timeline, frame: u64) u64 {
        std.debug.assert(frame >= self.install);
        return (self.target + frame - self.install) % f.loop_frames;
    }
    fn expectPcm(self: Timeline, oracle: *const f.Oracle, first: u64, pcm: []const f32) !void {
        try t.expectEqual(@as(usize, 0), pcm.len % 2);
        for (0..pcm.len / 2) |offset| {
            const want = oracle.sampleAt(self.cursor(first + offset));
            for (pcm[offset * 2 ..][0..2]) |got| try t.expectApproxEqAbs(want, got, f.Oracle.tolerance);
        }
    }
};
fn render(rig: *f.Rig, oracle: *const f.Oracle, timeline: Timeline, frames: u32) !void {
    try t.expectEqual(@as(u32, 0), frames % quantum);
    try t.expectEqual(@as(usize, 0), rig.run.backend.adapter.pending_len);
    const first = rig.run.renderer.renderFrame();
    const pcm = try rig.run.render(frames);
    defer a.free(pcm);
    try timeline.expectPcm(oracle, first, pcm);
}
fn advance(rig: *f.Rig, oracle: *const f.Oracle, timeline: Timeline, end: u64, ledger: *Ledger) !void {
    try t.expect(rig.run.renderer.renderFrame() <= end);
    // Whole backend quanta keep generated and delivered PCM coordinates equal.
    const aligned_end = (try std.math.divCeil(u64, end, quantum)) * quantum;
    while (rig.run.renderer.renderFrame() < aligned_end) {
        try rig.settle();
        try ledger.collect(rig.run);
        try render(rig, oracle, timeline, @intCast(@min(256, aligned_end - rig.run.renderer.renderFrame())));
    }
    try rig.settle();
    try ledger.collect(rig.run);
}
fn createStream(bytes: []const u8, oracle: *const f.Oracle, threaded: bool) !*f.Rig {
    const rig = try f.Rig.createWithConfig(config());
    errdefer rig.finish() catch @panic("preview seek construction cleanup failed");
    if (threaded) try rig.enableWorkerThread();
    const provider = try rig.addProvider(0, bytes);
    try rig.load(bytes, provider);
    try rig.start();
    while (try rig.run.owner.pollReceiptV1()) |_| {}
    while (try rig.run.owner.pollPhaseReceiptV1()) |_| {}
    try rig.advance(rig.start_frame + 2_048, oracle);
    return rig;
}

/// Store identities and ring addresses as values; an outgoing ring may already
/// be reclaimed when the subsequent executed receipt is collected.
const Stream = struct {
    handle: rt.streaming.Handle,
    identity: rt.streaming.SourceIdentity,
    ring_address: usize,
    capacity: u32,
    consumed: u64,
    produced: u64,
};
fn activeStreams(rig: *f.Rig, oracle: *const f.Oracle) ![f.stem_count]Stream {
    const group = rig.run.renderer.musicGroup(rig.run.owner.active_group.?) orelse return error.MissingGroup;
    const service = rig.run.owner.owned_streaming.?;
    try t.expectEqual(@as(u16, f.stem_count), group.layer_count);
    var result: [f.stem_count]Stream = undefined;
    for (&result, 0..) |*entry, index| {
        const handle = try service.handleForSource(group.layers[index].stream().?);
        const source = try service.renderSource(handle);
        try t.expectEqual(oracle.sound_ids[index], source.identity.asset);
        const consumed = source.ring.consumed.load(.acquire);
        const produced = source.ring.produced.load(.acquire);
        try t.expect(consumed <= source.ring.renderProduced());
        try t.expect(produced - consumed <= source.ring.capacity_frames);
        entry.* = .{ .handle = handle, .identity = source.identity, .ring_address = @intFromPtr(source.ring), .capacity = source.ring.capacity_frames, .consumed = consumed, .produced = produced };
    }
    return result;
}
const Pending = struct {
    index: usize,
    ticket: Ticket,
    target: u64,
    old_group: rt.GroupHandle,
    old_epoch: u64,
    old_streams: [f.stem_count]Stream,
};
fn expectFresh(rig: *f.Rig, pending: Pending, ready: ?bool) !void {
    const generation = rig.run.owner.generation.?;
    const bindings = generation.requestBindings(pending.ticket.request_id);
    try t.expectEqual(@as(usize, f.stem_count), bindings.len);
    for (bindings, 0..) |binding, index| {
        try t.expectEqual(f.segment_id, binding.segment);
        try t.expectEqual(pending.target, binding.source_cursor);
        const source = try generation.sourceFor(pending.ticket.request_id, binding.layer);
        try t.expectEqual(generation.runtime_generation, source.identity.asset_generation);
        try t.expectEqual(pending.old_epoch + 1, source.identity.transport_epoch);
        try t.expectEqual(pending.target, source.identity.start_cursor);
        try t.expectEqual(@as(u64, 0), source.identity.start_loop_epoch);
        try t.expectEqual(binding.sound, source.identity.asset);
        try t.expectEqual(@as(u64, 0), source.ring.consumed.load(.acquire));
        if (ready) |value| try t.expectEqual(value, source.ready(pending.target, 0));
        for (pending.old_streams) |old| {
            try t.expect(!std.meta.eql(binding.handle, old.handle));
            try t.expect(@intFromPtr(source.ring) != old.ring_address);
            try t.expect(source.identity.stream_generation != old.identity.stream_generation);
        }
        for (bindings[0..index]) |prior| {
            const other = try generation.sourceFor(pending.ticket.request_id, prior.layer);
            try t.expect(source.ring != other.ring);
            try t.expect(source.identity.stream_generation != other.identity.stream_generation);
        }
    }
}
fn begin(rig: *f.Rig, oracle: *const f.Oracle, ledger: *Ledger, payload: music.MusicRequestPayload, target: u64) !Pending {
    const old_group = rig.run.owner.active_group.?;
    const old_epoch = (try rig.run.owner.snapshotV1()).transport_epoch;
    const old_streams = try activeStreams(rig, oracle);
    const ticket = try rig.run.owner.submitV1(rig.run.bank.?, payload);
    const index = ledger.add(ticket);
    try rig.run.pump();
    try ledger.collect(rig.run);
    try t.expectEqual(@as(usize, 1), ledger.entries[index].accepted);
    try t.expect(ledger.entries[index].result == null);
    try t.expect(rig.run.owner.active_group.?.eql(old_group));
    try t.expectEqual(old_epoch, (try rig.run.owner.snapshotV1()).transport_epoch);
    try t.expectEqual(@as(u32, 2 * f.stem_count), rig.run.owner.generation.?.windowCount());
    const pending: Pending = .{ .index = index, .ticket = ticket, .target = target, .old_group = old_group, .old_epoch = old_epoch, .old_streams = old_streams };
    try expectFresh(rig, pending, false);
    return pending;
}

/// Buffer the whole crossing until the real executed receipt exists. This also
/// checks gate-1 and gate without guessing when Control plans an install.
fn execute(rig: *f.Rig, oracle: *const f.Oracle, ledger: *Ledger, pending: Pending, before: Timeline) !Timeline {
    try t.expectEqual(@as(usize, 0), rig.run.backend.adapter.pending_len);
    const first = rig.run.renderer.renderFrame();
    const storage = try a.alloc(f32, 512 * quantum * 2);
    defer a.free(storage);
    var used: usize = 0;
    for (0..512) |_| {
        try rig.settle();
        try ledger.collect(rig.run);
        const pcm = try rig.run.render(quantum);
        @memcpy(storage[used..][0..pcm.len], pcm);
        used += pcm.len;
        a.free(pcm);
        try rig.run.pump();
        try ledger.collect(rig.run);
        if (ledger.entries[pending.index].result != null) break;
    }
    const result = ledger.entries[pending.index].result orelse return error.SeekDidNotExecute;
    try t.expect(result == .executed);
    const phase: Phase = result.executed;
    try t.expectEqual(.executed, phase.outcome);
    try t.expectEqual(pending.ticket.context, phase.token.context.value());
    try t.expectEqual(pending.ticket.bank.asset_generation, phase.token.asset_generation.value());
    try t.expectEqual(pending.old_epoch + 1, phase.token.transport_epoch.value());
    const gate = phase.effective_frame;
    const after: Timeline = .{ .install = gate, .target = pending.target };
    try t.expect(gate > first and gate < first + used / 2);
    for (0..used / 2) |offset| {
        const frame = first + offset;
        const want = oracle.sampleAt(if (frame < gate) before.cursor(frame) else after.cursor(frame));
        for (storage[offset * 2 ..][0..2]) |got| try t.expectApproxEqAbs(want, got, f.Oracle.tolerance);
    }
    // A wrong old cursor and a one-frame rounding error are distinguishable in
    // these actual source samples, rather than being hidden by a silent window.
    var old_difference: f32 = 0;
    var rounded_difference: f32 = 0;
    for (0..1_024) |offset| {
        const expected = oracle.sampleAt(after.cursor(gate + offset));
        old_difference = @max(old_difference, @abs(expected - oracle.sampleAt(before.cursor(gate + offset))));
        rounded_difference = @max(rounded_difference, @abs(expected - oracle.sampleAt((pending.target + offset + 1) % f.loop_frames)));
    }
    try t.expect(old_difference > f.Oracle.tolerance * 8);
    try t.expect(rounded_difference > f.Oracle.tolerance * 8);
    try t.expect(!rig.run.owner.active_group.?.eql(pending.old_group));
    const snapshot = try rig.run.owner.snapshotV1();
    try t.expectEqual(pending.ticket.bank, snapshot.bank.?);
    try t.expectEqual(pending.old_epoch + 1, snapshot.transport_epoch);
    try t.expectEqual(f.segment_id, snapshot.committed_segment.value());
    try t.expectEqual(.playing, snapshot.state);
    const now = rig.run.renderer.renderFrame();
    const physical = try rig.run.control.musicVoiceObservation(rig.run.owner.active_group.?);
    try t.expectEqual(after.cursor(now), physical.cursor);
    try t.expectEqual((pending.target + now - gate) / f.loop_frames, physical.loop_epoch);
    const installed = try activeStreams(rig, oracle);
    for (installed) |fresh| {
        try t.expectEqual(pending.target, fresh.identity.start_cursor);
        try t.expectEqual(@as(u64, 0), fresh.identity.start_loop_epoch);
        try t.expectEqual(now - gate, fresh.consumed);
        for (pending.old_streams) |old| {
            try t.expect(fresh.ring_address != old.ring_address);
            try t.expect(fresh.identity.stream_generation != old.identity.stream_generation);
        }
    }
    return after;
}
fn drainTransient(rig: *f.Rig, oracle: *const f.Oracle, ledger: *Ledger, timeline: Timeline) !void {
    for (0..128) |_| {
        try rig.settle();
        try ledger.collect(rig.run);
        const status = try rig.run.owner.drainStatusV1();
        if (status.prepared_stream_windows == f.stem_count and status.retired_music_groups == 0 and status.in_flight_requests == 0 and status.pending_plans == 0) {
            try t.expectEqual(@as(u32, 1), status.active_music_groups);
            try t.expectEqual(@as(u32, 0), status.queued_requests);
            try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
            try ledger.exact();
            return;
        }
        try render(rig, oracle, timeline, quantum);
    }
    return error.SeekResourcesDidNotDrain;
}
fn expectRejected(rig: *f.Rig, oracle: *const f.Oracle, ledger: *Ledger, index: usize, timeline: Timeline, reason: @FieldType(Terminal, "rejected")) !void {
    for (0..128) |_| {
        try rig.settle();
        try ledger.collect(rig.run);
        if (ledger.entries[index].result) |result| {
            try t.expect(result == .rejected);
            try t.expectEqual(reason, result.rejected);
            try drainTransient(rig, oracle, ledger, timeline);
            return;
        }
        try render(rig, oracle, timeline, quantum);
    }
    return error.SeekDidNotReject;
}
fn unloadAndVerify(rig: *f.Rig, ledger: *Ledger) !void {
    const group = rig.run.owner.active_group.?;
    const bank = rig.run.bank.?;
    try t.expectError(error.DrainPending, rig.run.owner.unloadBank(bank));
    try rig.run.pump();
    try ledger.armUnloadStop(rig.run, group, bank);
    for (0..128) |_| {
        try rig.settle();
        a.free(try rig.run.render(64));
        try rig.run.pump();
        try ledger.collect(rig.run);
        const status = try rig.run.owner.drainStatusV1();
        if ((try rig.run.owner.snapshotV1()).state != .uninitialized or status.sample_leases != 0) continue;
        try t.expectEqual(@as(u32, 0), status.prepared_stream_windows);
        try t.expectEqual(@as(u32, 0), status.provider_sources);
        try t.expect(!status.source_close_pending and !status.unloading);
        try t.expectEqual(@as(u32, 0), status.pending_plans);
        try t.expectEqual(@as(u32, 0), status.active_music_groups);
        try t.expectEqual(@as(u32, 0), status.retired_music_groups);
        try t.expectEqual(@as(u32, 0), status.in_flight_requests);
        try t.expectEqual(@as(u32, 0), status.live_instances);
        try rig.providers[0].?.expectReleased();
        try ledger.exact();
        return;
    }
    return error.SeekFinalCleanupDidNotConverge;
}

test "preview seek default and shipping reject before ingress and integrated mode is required" {
    const plain = try resident.Run.create(.{ .kind = .offline, .control_driver = .integrated });
    defer plain.finish() catch @panic("default preview cleanup failed");
    try plain.load();
    try t.expect(plain.owner.config_v1.preview_seek == null);
    try t.expectError(error.UnsupportedOperation, plain.owner.submitV1(plain.bank.?, frameRequest(0)));
    try t.expect((try plain.owner.pollReceiptV1()) == null);
    var shipping_config = config();
    shipping_config.kind = .shipping_game;
    const shipping = try resident.Run.create(shipping_config);
    defer shipping.finish() catch @panic("shipping preview cleanup failed");
    try shipping.load();
    try t.expectError(error.UnsupportedOperation, shipping.owner.submitV1(shipping.bank.?, frameRequest(0)));
    try t.expect((try shipping.owner.pollReceiptV1()) == null);
    var split = config();
    split.control_driver = .resident_split;
    try t.expectError(error.InvalidMode, split.validate());
}

test "preview seek exact non-grid frame zero cue and loop survive fresh ring wraps with one terminal each" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createStream(bytes, &oracle, false);
    defer rig.finish() catch @panic("preview PCM cleanup failed");
    const generation = rig.run.owner.generation.?;
    const provider = rig.providers[0].?;
    const provider_binding = provider.actual.binding.?.token;
    const opens = provider.actual.counts.opened;
    var ledger: Ledger = .{};
    var timeline: Timeline = .{ .install = rig.start_frame };
    const targets = [_]u64{ non_grid, 0, 0, f.loop_frames - 1_024 };
    for (targets, 0..) |target, index| {
        const payload: music.MusicRequestPayload = if (index == 2)
            .{ .seek_preview = .{ .segment = segment, .cue = @enumFromInt(f.bank.schema.music.hashName("explore-entry") catch unreachable) } }
        else
            frameRequest(target);
        const pending = try begin(rig, &oracle, &ledger, payload, target);
        // Completed Worker jobs and accepted Control publication still are not
        // Render-visible readiness. No render has occurred since submission.
        try rig.workers();
        try expectFresh(rig, pending, false);
        try rig.run.pump();
        try expectFresh(rig, pending, false);
        timeline = try execute(rig, &oracle, &ledger, pending, timeline);
        try drainTransient(rig, &oracle, &ledger, timeline);
        try t.expectEqual(generation, rig.run.owner.generation.?);
        try t.expectEqual(provider_binding, provider.actual.binding.?.token);
        try t.expectEqual(opens, provider.actual.counts.opened);
        // First and final installs cross two genuine 8192-frame ring wraps.
        // The final target also crosses the authored 384000-frame loop quickly.
        const span: u64 = if (index == 0 or index == targets.len - 1) @as(u64, rt.streaming.release_profile.ring_frames) * 2 + 256 else 1_024;
        try advance(rig, &oracle, timeline, @max(timeline.install + span, rig.run.renderer.renderFrame() + quantum), &ledger);
        if (index == 0 or index == targets.len - 1) {
            for (try activeStreams(rig, &oracle)) |stream| {
                try t.expect(stream.consumed > @as(u64, stream.capacity) * 2);
                try t.expect(stream.produced > @as(u64, stream.capacity) * 2);
            }
        }
        const now = rig.run.renderer.renderFrame();
        const observed = try rig.run.control.musicVoiceObservation(rig.run.owner.active_group.?);
        try t.expectEqual(timeline.cursor(now), observed.cursor);
        try t.expectEqual((target + now - timeline.install) / f.loop_frames, observed.loop_epoch);
        if (index == targets.len - 1) try t.expect(observed.loop_epoch > 0);
    }
    try ledger.exact();
    try unloadAndVerify(rig, &ledger);
}

test "preview seek rejects wrong segment frame range and foreign cue without publishing fresh windows" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createStream(bytes, &oracle, false);
    defer rig.finish() catch @panic("preview rejection cleanup failed");
    var ledger: Ledger = .{};
    const timeline: Timeline = .{ .install = rig.start_frame };
    const old_group = rig.run.owner.active_group.?;
    const old_epoch = (try rig.run.owner.snapshotV1()).transport_epoch;
    var stale = rig.run.bank.?;
    stale.asset_generation += 1;
    try t.expectError(error.StaleAssetGeneration, rig.run.owner.submitV1(stale, frameRequest(0)));
    try t.expect((try rig.run.owner.pollReceiptV1()) == null);
    const invalid = [_]music.MusicRequestPayload{
        .{ .seek_preview = .{ .segment = @enumFromInt(f.bank.schema.music.hashName("tension-loop") catch unreachable), .frame = 0 } },
        frameRequest(f.loop_frames),
        frameRequest(std.math.maxInt(u64)),
        .{ .seek_preview = .{ .segment = segment, .cue = @enumFromInt(f.bank.schema.music.hashName("tension-entry") catch unreachable) } },
    };
    for (invalid) |payload| {
        const reads = rig.providers[0].?.reads;
        const ticket = try rig.run.owner.submitV1(rig.run.bank.?, payload);
        const index = ledger.add(ticket);
        try rig.run.pump();
        try ledger.collect(rig.run);
        try t.expectEqual(@as(u32, 0), rig.run.owner.generation.?.requestWindowCount(ticket.request_id));
        try t.expectEqual(@as(u32, f.stem_count), rig.run.owner.generation.?.windowCount());
        try t.expectEqual(reads, rig.providers[0].?.reads);
        try t.expect(ledger.entries[index].result != null);
        try t.expectEqual(.invalid_state, ledger.entries[index].result.?.rejected);
        try t.expect(rig.run.owner.active_group.?.eql(old_group));
        try t.expectEqual(old_epoch, (try rig.run.owner.snapshotV1()).transport_epoch);
        try render(rig, &oracle, timeline, quantum);
    }
    try rig.settle();
    try ledger.collect(rig.run);
    try ledger.exact();
    try unloadAndVerify(rig, &ledger);
}

test "preview seek holds fourth real Worker job while old four-stem PCM continues then installs all four" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createStream(bytes, &oracle, true);
    defer rig.finish() catch @panic("held preview cleanup failed");
    var ledger: Ledger = .{};
    const before: Timeline = .{ .install = rig.start_frame };
    for (0..32) |_| {
        try rig.settle();
        if (try rig.minimumReserve() > 2_048) break;
        try render(rig, &oracle, before, quantum);
    }
    try t.expect(try rig.minimumReserve() > 2_048);
    const pending = try begin(rig, &oracle, &ledger, frameRequest(non_grid), non_grid);
    const service = rig.run.owner.owned_streaming.?;
    var jobs: [f.stem_count]u64 = undefined;
    var count: usize = 0;
    for (service.jobs) |job| {
        if (job.state.load(.acquire) != .queued or job.descriptor.group != pending.ticket.request_id) continue;
        try t.expectEqual(pending.ticket.bank.asset_generation, job.descriptor.generation);
        try t.expect(count < jobs.len);
        jobs[count] = job.descriptor.job;
        count += 1;
    }
    try t.expectEqual(@as(usize, f.stem_count), count);
    std.mem.sort(u64, &jobs, {}, std.sort.asc(u64));
    var barrier: f.JobBarrier = .{ .job_id = jobs[3] };
    try rig.blockJob(&barrier);
    defer if (rig.held_job != null) rig.releaseJob(&barrier) catch @panic("held preview Worker release failed");
    var completed: usize = 0;
    for (service.jobs) |job| {
        if (job.state.load(.acquire) == .completed and job.descriptor.group == pending.ticket.request_id) completed += 1;
    }
    try t.expectEqual(@as(usize, 3), completed);
    var observed_three = false;
    for (0..16) |_| {
        // No second Worker while the actual fourth decoder owns its job.
        try rig.run.pump();
        try render(rig, &oracle, before, quantum);
        try ledger.collect(rig.run);
        const generation = rig.run.owner.generation.?;
        var ready: usize = 0;
        for (generation.requestBindings(pending.ticket.request_id)) |binding| {
            const source = try generation.sourceFor(pending.ticket.request_id, binding.layer);
            ready += @intFromBool(source.ready(non_grid, 0));
        }
        try t.expect(ready <= 3);
        observed_three = observed_three or ready == 3;
        try t.expect(ledger.entries[pending.index].result == null);
        try t.expect(rig.run.owner.active_group.?.eql(pending.old_group));
        try t.expectEqual(pending.old_epoch, (try rig.run.owner.snapshotV1()).transport_epoch);
    }
    try t.expect(observed_three);
    try expectFresh(rig, pending, null);
    try rig.releaseJob(&barrier);
    const after = try execute(rig, &oracle, &ledger, pending, before);
    try drainTransient(rig, &oracle, &ledger, after);
    try advance(rig, &oracle, after, rig.run.renderer.renderFrame() + 2_048, &ledger);
    try unloadAndVerify(rig, &ledger);
}

test "preview seek fresh read failure and accepted cancellation preserve old PCM and drain before retry" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createStream(bytes, &oracle, false);
    defer rig.finish() catch @panic("failed preview cleanup failed");
    var ledger: Ledger = .{};
    const before: Timeline = .{ .install = rig.start_frame };
    try rig.settle();
    const provider = rig.providers[0].?;
    const failed = try begin(rig, &oracle, &ledger, frameRequest(f.loop_frames - 4_096), f.loop_frames - 4_096);
    const event_begin = provider.event_count;
    provider.fail_read_call = provider.reads + 1;
    try rig.workers();
    provider.fail_read_call = null;
    var actual_failure = false;
    for (provider.events[event_begin..provider.event_count]) |event| {
        if (event.operation == .read and event.failure != null and event.failure.? == error.SourceReadFailed) actual_failure = true;
    }
    try t.expect(actual_failure);
    // Prove this was fresh request work, not an injected old-source failure.
    var failed_job = false;
    for (rig.run.owner.owned_streaming.?.jobs) |job| {
        if (job.state.load(.acquire) != .completed or job.failure == .none) continue;
        try t.expectEqual(failed.ticket.request_id, job.descriptor.group);
        failed_job = true;
    }
    try t.expect(failed_job);
    try expectRejected(rig, &oracle, &ledger, failed.index, before, .source_io);
    try t.expect(rig.run.owner.active_group.?.eql(failed.old_group));
    try t.expectEqual(failed.old_epoch, (try rig.run.owner.snapshotV1()).transport_epoch);
    try t.expectEqual(@as(u32, 0), rig.run.owner.generation.?.requestWindowCount(failed.ticket.request_id));
    try advance(rig, &oracle, before, rig.run.renderer.renderFrame() + 512, &ledger);
    const cancelled = try begin(rig, &oracle, &ledger, frameRequest(non_grid), non_grid);
    try rig.run.owner.cancelSeekPreviewV1(cancelled.ticket);
    try expectRejected(rig, &oracle, &ledger, cancelled.index, before, .cancelled);
    try t.expect(rig.run.owner.active_group.?.eql(cancelled.old_group));
    try t.expectEqual(cancelled.old_epoch, (try rig.run.owner.snapshotV1()).transport_epoch);
    try t.expectEqual(@as(u32, 0), rig.run.owner.generation.?.requestWindowCount(cancelled.ticket.request_id));
    try advance(rig, &oracle, before, rig.run.renderer.renderFrame() + 512, &ledger);
    const retry = try begin(rig, &oracle, &ledger, frameRequest(non_grid), non_grid);
    const after = try execute(rig, &oracle, &ledger, retry, before);
    try drainTransient(rig, &oracle, &ledger, after);
    try advance(rig, &oracle, after, rig.run.renderer.renderFrame() + 2_048, &ledger);
    try unloadAndVerify(rig, &ledger);
}

// Additional candidate negatives. Prepared as an external patch only against
// test-root SHA-256 a26bfdbc3884c91535311ca8399b46db9647fcd0f29a1c5cae93fb7622c25fae.
// NOT COMPILED OR RUN. Allocation rejection still has an ingress accepted/
// rejected pair; it does not imply a PreviewSeek owner was allocated. A
// cancelled lower command currently has no public phase diagnostic: only real
// executed phases enter that feed. Preserve the original strict Ledger.
const PublishedSeek = struct {
    token: music.PhaseToken,
    lower: rt.resident_transaction.Handle,
    block: rt.scheduler.Handle,
    replacement: rt.GroupHandle,
    frame: u64,
};
fn waitPublished(rig: *f.Rig, oracle: *const f.Oracle, ledger: *Ledger, pending: Pending, before: Timeline) !PublishedSeek {
    for (0..128) |_| {
        try rig.settle();
        try ledger.collect(rig.run);
        const state = rig.run.owner.preview_seek orelse return error.SeekEndedBeforePublication;
        try t.expect(std.meta.eql(state.ticket, pending.ticket));
        try t.expect(ledger.entries[pending.index].result == null);
        try t.expect(rig.run.owner.active_group.?.eql(pending.old_group));
        if (state.published) {
            const block = state.block orelse return error.MissingSeekBlock;
            const scheduled = try rig.run.control.scheduled.get(block);
            try t.expectEqual(@as(u16, 1), scheduled.block.count);
            const command = scheduled.block.commands[0];
            try t.expect(command.payload == .resident_restore);
            try t.expectEqual(state.lower.?, command.payload.resident_restore.transaction);
            try t.expectEqualDeep(state.token, command.identity.token);
            try t.expect(command.identity.execute_frame > rig.run.renderer.renderFrame());
            try expectFresh(rig, pending, true);
            return .{ .token = state.token, .lower = state.lower.?, .block = block, .replacement = state.replacement.?, .frame = command.identity.execute_frame };
        }
        try render(rig, oracle, before, quantum);
    }
    return error.SeekDidNotPublish;
}

/// Authenticate the cancelled exact command before the owner acknowledges and
/// releases its actual lower transaction/block. This observes, never invents,
/// a cancellation receipt. No public cancelled phase is manufactured.
fn awaitCancelledLower(rig: *f.Rig, oracle: *const f.Oracle, before: Timeline, published: PublishedSeek, shutdown: bool) !void {
    for (0..128) |_| {
        if (try rig.run.control.pollResidentTransaction(published.lower)) |actual| {
            try t.expectEqual(.cancelled, actual.outcome);
            try t.expect(actual.frame <= rig.run.renderer.renderFrame());
            try t.expect(actual.frame < published.frame);
            const result = (try rig.run.control.scheduleResult(published.block)) orelse return error.MissingCancelledSchedule;
            try t.expectEqual(.cancelled, result.disposition);
            try t.expectEqual(@as(u16, 1), result.count);
            const receipt = result.receipts[0];
            try t.expectEqual(.cancelled, receipt.result);
            try t.expectEqual(actual.frame, receipt.effective_frame);
            try t.expectEqual(published.token.context.value(), receipt.context);
            try t.expectEqual(published.token.asset_generation.value(), receipt.asset_generation);
            try t.expectEqual(published.token.transport_epoch.value(), receipt.transport_epoch);
            try t.expectEqual(published.token.plan_id.value(), receipt.plan_id);
            try t.expectEqual(published.token.plan_epoch.value(), receipt.plan_epoch);
            try t.expectEqual(published.token.phase_id.value(), receipt.phase_id);
            return;
        }
        if (shutdown) a.free(try rig.run.render(quantum)) else try render(rig, oracle, before, quantum);
        // Do not let owner collection release the result before authenticating
        // it. Invalidation was already published by the caller's Control tick.
    }
    return error.SeekCancellationGateDidNotFinish;
}
fn createStreamAllocator(bytes: []const u8, oracle: *const f.Oracle, allocator: std.mem.Allocator) !*f.Rig {
    const rig = try a.create(f.Rig);
    var initialized = false;
    errdefer {
        if (initialized) rig.finish() catch @panic("allocated preview construction cleanup failed") else a.destroy(rig);
    }
    rig.* = .{ .run = try resident.Run.createWithOwnerAllocator(config(), allocator) };
    initialized = true;
    const provider = try rig.addProvider(0, bytes);
    try rig.load(bytes, provider);
    try rig.start();
    while (try rig.run.owner.pollReceiptV1()) |_| {}
    while (try rig.run.owner.pollPhaseReceiptV1()) |_| {}
    try rig.advance(rig.start_frame + 2_048, oracle);
    return rig;
}
fn drainShutdownSeek(rig: *f.Rig, ledger: *Ledger, index: usize) !void {
    for (0..128) |_| {
        try rig.settle();
        a.free(try rig.run.render(64));
        try rig.run.pump();
        try ledger.collect(rig.run);
        const status = try rig.run.owner.drainStatusV1();
        if (status.preview_seek_transactions != 0 or status.prepared_stream_windows != 0 or
            status.active_music_groups != 0 or status.retired_music_groups != 0 or
            status.pending_plans != 0 or status.in_flight_requests != 0) continue;
        const result = ledger.entries[index].result orelse return error.MissingShutdownSeekTerminal;
        try t.expect(result == .rejected);
        try t.expectEqual(.cancelled, result.rejected);
        try t.expectEqual(@as(u32, 0), status.queued_requests);
        try t.expectEqual(@as(u32, 0), status.live_instances);
        try t.expectEqual(.shutting_down, (try rig.run.owner.snapshotV1()).state);
        const silence = try rig.run.render(64);
        defer a.free(silence);
        try t.expectEqual(@as(f32, 0), resident.peak(silence));
        try ledger.exact();
        // The fixture's subsequent finish proves destroyQuiescent leases/live
        // instances are zero and every provider source is closed/unbound.
        return;
    }
    return error.ShutdownSeekDidNotDrain;
}

test "preview seek allocation rejection preserves old PCM before any fresh window or owner exists" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    var failing = t.FailingAllocator.init(a, .{});
    const rig = try createStreamAllocator(bytes, &oracle, failing.allocator());
    defer {
        failing.fail_index = std.math.maxInt(usize);
        rig.finish() catch @panic("preview allocation cleanup failed");
    }
    var ledger: Ledger = .{};
    const before: Timeline = .{ .install = rig.start_frame };
    try rig.settle();
    const old_group = rig.run.owner.active_group.?;
    const old_epoch = (try rig.run.owner.snapshotV1()).transport_epoch;
    const reads = rig.providers[0].?.reads;
    const ticket = try rig.run.owner.submitV1(rig.run.bank.?, frameRequest(non_grid));
    const index = ledger.add(ticket);
    const frontier = failing.alloc_index;
    failing.fail_index = frontier;
    const pumped = rig.run.pump();
    failing.fail_index = std.math.maxInt(usize);
    try pumped;
    try t.expect(failing.has_induced_failure);
    try t.expectEqual(frontier, failing.alloc_index);
    try ledger.collect(rig.run);
    try t.expect(ledger.entries[index].result.? == .rejected);
    try t.expectEqual(.out_of_memory, ledger.entries[index].result.?.rejected);
    try ledger.exact();
    try t.expect(rig.run.owner.preview_seek == null);
    try t.expectEqual(@as(u32, 0), rig.run.owner.generation.?.requestWindowCount(ticket.request_id));
    try t.expectEqual(@as(u32, f.stem_count), rig.run.owner.generation.?.windowCount());
    try t.expectEqual(reads, rig.providers[0].?.reads);
    try t.expect(rig.run.owner.active_group.?.eql(old_group));
    try t.expectEqual(old_epoch, (try rig.run.owner.snapshotV1()).transport_epoch);
    try advance(rig, &oracle, before, rig.run.renderer.renderFrame() + 1_024, &ledger);
    const retry = try begin(rig, &oracle, &ledger, frameRequest(non_grid), non_grid);
    const after = try execute(rig, &oracle, &ledger, retry, before);
    try drainTransient(rig, &oracle, &ledger, after);
    try unloadAndVerify(rig, &ledger);
}

test "preview seek published cancellation authenticates real lower command and preserves old PCM" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createStream(bytes, &oracle, false);
    defer rig.finish() catch @panic("published preview cancellation cleanup failed");
    var ledger: Ledger = .{};
    const before: Timeline = .{ .install = rig.start_frame };
    const pending = try begin(rig, &oracle, &ledger, frameRequest(non_grid), non_grid);
    const published = try waitPublished(rig, &oracle, &ledger, pending, before);
    try rig.run.owner.cancelSeekPreviewV1(pending.ticket);
    try rig.run.pump(); // Publish the actual invalidation before its Render gate.
    try t.expect(rig.run.owner.preview_seek.?.invalidation != null);
    try awaitCancelledLower(rig, &oracle, before, published, false);
    try expectRejected(rig, &oracle, &ledger, pending.index, before, .cancelled);
    try t.expectEqual(@as(usize, 0), ledger.entries[pending.index].phases);
    try t.expect(rig.run.owner.active_group.?.eql(pending.old_group));
    try t.expectEqual(pending.old_epoch, (try rig.run.owner.snapshotV1()).transport_epoch);
    try advance(rig, &oracle, before, rig.run.renderer.renderFrame() + 2_048, &ledger);
    try unloadAndVerify(rig, &ledger);
}

test "preview seek real execution wins cancellation without stopping newly installed rings" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createStream(bytes, &oracle, false);
    defer rig.finish() catch @panic("execution winning preview cleanup failed");
    var ledger: Ledger = .{};
    const before: Timeline = .{ .install = rig.start_frame };
    const pending = try begin(rig, &oracle, &ledger, frameRequest(non_grid), non_grid);
    const published = try waitPublished(rig, &oracle, &ledger, pending, before);
    try advance(rig, &oracle, before, published.frame, &ledger);
    try t.expectEqual(published.frame, rig.run.renderer.renderFrame());
    const pcm = try rig.run.render(quantum); // Execute, deliberately no owner collection.
    defer a.free(pcm);
    const actual = (try rig.run.control.pollResidentTransaction(published.lower)) orelse return error.MissingWinningSeekResult;
    try t.expectEqual(.executed, actual.outcome);
    try t.expectEqual(published.frame, actual.frame);
    const after: Timeline = .{ .install = actual.frame, .target = non_grid };
    try after.expectPcm(&oracle, actual.frame, pcm);
    try t.expect(rig.run.owner.active_group.?.eql(pending.old_group));
    try t.expect(ledger.entries[pending.index].result == null);
    try t.expectError(error.AlreadyExecuted, rig.run.owner.cancelSeekPreviewV1(pending.ticket));
    try t.expect(!rig.run.owner.preview_seek.?.cancel_requested);
    try rig.run.pump();
    try ledger.collect(rig.run);
    const phase = ledger.entries[pending.index].result.?.executed;
    try t.expectEqualDeep(published.token, phase.token);
    try t.expectEqual(actual.frame, phase.effective_frame);
    try t.expect(rig.run.owner.active_group.?.eql(published.replacement));
    try drainTransient(rig, &oracle, &ledger, after);
    try advance(rig, &oracle, after, rig.run.renderer.renderFrame() + 2 * rt.streaming.release_profile.ring_frames, &ledger);
    try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
    try unloadAndVerify(rig, &ledger);
}

test "preview seek unload refusal during preparation or publication has no side effects before explicit cancel retry" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    for ([_]bool{ false, true }) |publish| {
        const rig = try createStream(bytes, &oracle, false);
        defer rig.finish() catch @panic("preview unload refusal cleanup failed");
        var ledger: Ledger = .{};
        const before: Timeline = .{ .install = rig.start_frame };
        const pending = try begin(rig, &oracle, &ledger, frameRequest(non_grid), non_grid);
        const published = if (publish) try waitPublished(rig, &oracle, &ledger, pending, before) else null;
        const source_count = rig.providers[0].?.actual.counts.live;
        const window_count = rig.run.owner.generation.?.windowCount();
        try t.expectError(error.DrainPending, rig.run.owner.unloadBank(rig.run.bank.?));
        try t.expect(!rig.run.owner.unloading and !rig.run.owner.preview_seek.?.cancel_requested);
        try t.expect(rig.run.owner.active_group.?.eql(pending.old_group));
        try t.expectEqual(pending.old_epoch, (try rig.run.owner.snapshotV1()).transport_epoch);
        try t.expectEqual(source_count, rig.providers[0].?.actual.counts.live);
        try t.expectEqual(window_count, rig.run.owner.generation.?.windowCount());
        try t.expectEqual(@as(usize, 0), ledger.entries[pending.index].terminals);
        try render(rig, &oracle, before, quantum);
        try rig.run.owner.cancelSeekPreviewV1(pending.ticket);
        if (published) |value| {
            try rig.run.pump();
            try awaitCancelledLower(rig, &oracle, before, value, false);
        }
        try expectRejected(rig, &oracle, &ledger, pending.index, before, .cancelled);
        try advance(rig, &oracle, before, rig.run.renderer.renderFrame() + 512, &ledger);
        try unloadAndVerify(rig, &ledger);
    }
}

test "preview seek shutdown during preparation or publication collects exact cancellation before final custody release" {
    const bytes = try f.build(.a);
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    for ([_]bool{ false, true }) |publish| {
        const rig = try createStream(bytes, &oracle, false);
        var finished = false;
        defer if (!finished) rig.finish() catch @panic("preview shutdown fallback cleanup failed");
        var ledger: Ledger = .{};
        const before: Timeline = .{ .install = rig.start_frame };
        const pending = try begin(rig, &oracle, &ledger, frameRequest(non_grid), non_grid);
        const published = if (publish) try waitPublished(rig, &oracle, &ledger, pending, before) else null;
        try render(rig, &oracle, before, quantum);
        try rig.run.owner.shutdown();
        if (published) |value| {
            try rig.run.pump();
            try awaitCancelledLower(rig, &oracle, before, value, true);
        }
        try drainShutdownSeek(rig, &ledger, pending.index);
        finished = true;
        try rig.finish(); // Also proves zero final leases and exact provider close/unbind.
    }
}
// Source-authored nonzero-intro candidate. Do not use Timeline/render/advance/
// execute/drainTransient or Rig.advance here: those helpers wrap to frame zero.
// Oracle.decode remains valid because all admitted source origins are zero and
// the complete original 384000-frame Opus payloads are decoded independently.
const IntroSeek = struct {
    const first_loop_frame = f.PreviewSeekGeometry.intro_frames;
    const end_frame = f.PreviewSeekGeometry.end_frame;
    const loop_length = end_frame - first_loop_frame;
    const Position = struct { cursor: u64, epoch: u64 };
    const Track = struct {
        install: u64,
        target: u64 = 0,
        fn position(self: @This(), frame: u64) Position {
            std.debug.assert(frame >= self.install and self.target < end_frame);
            const elapsed = self.target + frame - self.install;
            if (elapsed < end_frame) return .{ .cursor = elapsed, .epoch = 0 };
            const wrapped = elapsed - end_frame;
            return .{ .cursor = first_loop_frame + wrapped % loop_length, .epoch = 1 + wrapped / loop_length };
        }
        fn sample(self: @This(), oracle: *const f.Oracle, frame: u64) f32 {
            return oracle.sampleAt(self.position(frame).cursor);
        }
        fn expectPcm(self: @This(), oracle: *const f.Oracle, first: u64, pcm: []const f32) !void {
            try t.expectEqual(@as(usize, 0), pcm.len % 2);
            for (0..pcm.len / 2) |offset| {
                const want = self.sample(oracle, first + offset);
                for (pcm[offset * 2 ..][0..2]) |got| try t.expectApproxEqAbs(want, got, f.Oracle.tolerance);
            }
        }
    };
    fn renderPcm(rig: *f.Rig, oracle: *const f.Oracle, timeline: Track, frames: u32) !void {
        try t.expectEqual(@as(u32, 0), frames % quantum);
        try t.expectEqual(@as(usize, 0), rig.run.backend.adapter.pending_len);
        const first = rig.run.renderer.renderFrame();
        const pcm = try rig.run.render(frames);
        defer a.free(pcm);
        try timeline.expectPcm(oracle, first, pcm);
    }
    fn advancePcm(rig: *f.Rig, oracle: *const f.Oracle, timeline: Track, end: u64, ledger: *Ledger) !void {
        try t.expect(rig.run.renderer.renderFrame() <= end);
        const aligned = (try std.math.divCeil(u64, end, quantum)) * quantum;
        while (rig.run.renderer.renderFrame() < aligned) {
            try rig.settle();
            try ledger.collect(rig.run);
            try renderPcm(rig, oracle, timeline, @intCast(@min(256, aligned - rig.run.renderer.renderFrame())));
        }
        try rig.settle();
        try ledger.collect(rig.run);
    }
    fn executeSeek(rig: *f.Rig, oracle: *const f.Oracle, ledger: *Ledger, pending: Pending, before: Track) !Track {
        try t.expectEqual(@as(usize, 0), rig.run.backend.adapter.pending_len);
        const first = rig.run.renderer.renderFrame();
        const storage = try a.alloc(f32, 512 * quantum * 2);
        defer a.free(storage);
        var used: usize = 0;
        for (0..512) |_| {
            try rig.settle();
            try ledger.collect(rig.run);
            const pcm = try rig.run.render(quantum);
            @memcpy(storage[used..][0..pcm.len], pcm);
            used += pcm.len;
            a.free(pcm);
            try rig.run.pump();
            try ledger.collect(rig.run);
            if (ledger.entries[pending.index].result != null) break;
        }
        const result = ledger.entries[pending.index].result orelse return error.IntroSeekDidNotExecute;
        try t.expect(result == .executed);
        const phase: Phase = result.executed;
        try t.expectEqual(.executed, phase.outcome);
        try t.expectEqual(pending.ticket.context, phase.token.context.value());
        try t.expectEqual(pending.ticket.bank.asset_generation, phase.token.asset_generation.value());
        try t.expectEqual(pending.old_epoch + 1, phase.token.transport_epoch.value());
        const gate = phase.effective_frame;
        const after: Track = .{ .install = gate, .target = pending.target };
        try t.expect(gate > first and gate < first + used / 2);
        // Preserve and compare the complete old/new crossing, including gate-1
        // and gate. The only runtime-derived oracle input is the executed frame.
        for (0..used / 2) |offset| {
            const frame = first + offset;
            const want = if (frame < gate) before.sample(oracle, frame) else after.sample(oracle, frame);
            for (storage[offset * 2 ..][0..2]) |got| try t.expectApproxEqAbs(want, got, f.Oracle.tolerance);
        }
        var old_difference: f32 = 0;
        var rounded_difference: f32 = 0;
        for (0..1_024) |offset| {
            const at = gate + offset;
            const expected = after.sample(oracle, at);
            old_difference = @max(old_difference, @abs(expected - before.sample(oracle, at)));
            rounded_difference = @max(rounded_difference, @abs(expected - after.sample(oracle, at + 1)));
        }
        try t.expect(old_difference > f.Oracle.tolerance * 8);
        try t.expect(rounded_difference > f.Oracle.tolerance * 8);
        try t.expect(!rig.run.owner.active_group.?.eql(pending.old_group));
        const snapshot = try rig.run.owner.snapshotV1();
        try t.expectEqual(pending.ticket.bank, snapshot.bank.?);
        try t.expectEqual(pending.old_epoch + 1, snapshot.transport_epoch);
        try t.expectEqual(f.segment_id, snapshot.committed_segment.value());
        try t.expectEqual(.playing, snapshot.state);
        const now = rig.run.renderer.renderFrame();
        const wanted = after.position(now);
        const observed = try rig.run.control.musicVoiceObservation(rig.run.owner.active_group.?);
        try t.expectEqual(wanted.cursor, observed.cursor);
        try t.expectEqual(wanted.epoch, observed.loop_epoch);
        for (try activeStreams(rig, oracle)) |fresh| {
            try t.expectEqual(pending.target, fresh.identity.start_cursor);
            try t.expectEqual(@as(u64, 0), fresh.identity.start_loop_epoch);
            const loop = fresh.identity.loop orelse return error.IntroLoopMissing;
            try t.expectEqual(first_loop_frame, loop.start);
            try t.expectEqual(end_frame, loop.end);
            try t.expectEqual(now - gate, fresh.consumed);
            for (pending.old_streams) |old| {
                try t.expect(fresh.ring_address != old.ring_address);
                try t.expect(fresh.identity.stream_generation != old.identity.stream_generation);
            }
        }
        return after;
    }
    fn drainSeek(rig: *f.Rig, oracle: *const f.Oracle, timeline: Track, ledger: *Ledger) !void {
        for (0..128) |_| {
            try rig.settle();
            try ledger.collect(rig.run);
            const status = try rig.run.owner.drainStatusV1();
            if (status.prepared_stream_windows == f.stem_count and status.retired_music_groups == 0 and status.in_flight_requests == 0 and status.pending_plans == 0) {
                try t.expectEqual(@as(u32, 1), status.active_music_groups);
                try t.expectEqual(@as(u32, 0), status.queued_requests);
                try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
                try ledger.exact();
                return;
            }
            try renderPcm(rig, oracle, timeline, quantum);
        }
        return error.IntroSeekResourcesDidNotDrain;
    }
};

test "preview seek source-authored intro preserves exact zero intro and loop frames through later loop wrap" {
    const bytes = try f.PreviewSeekGeometry.buildIntro();
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try f.Rig.createWithConfig(config());
    defer rig.finish() catch @panic("intro preview cleanup failed");
    const provider = try rig.addProvider(0, bytes);
    try rig.load(bytes, provider);
    try rig.start();
    while (try rig.run.owner.pollReceiptV1()) |_| {}
    while (try rig.run.owner.pollPhaseReceiptV1()) |_| {}
    var ledger: Ledger = .{};
    var timeline: IntroSeek.Track = .{ .install = rig.start_frame };
    try IntroSeek.advancePcm(rig, &oracle, timeline, rig.start_frame + 2_048, &ledger);
    const generation = rig.run.owner.generation.?;
    const provider_binding = provider.actual.binding.?.token;
    const opens = provider.actual.counts.opened;
    const targets = [_]u64{ 0, non_grid, IntroSeek.first_loop_frame + non_grid, IntroSeek.end_frame - 1_024 };
    for (targets, 0..) |target, index| {
        // These shared helpers inspect fresh identities and receipts only;
        // their zero-origin assumptions are explicitly asserted by buildIntro.
        const pending = try begin(rig, &oracle, &ledger, frameRequest(target), target);
        try rig.workers();
        try expectFresh(rig, pending, false);
        try rig.run.pump();
        try expectFresh(rig, pending, false);
        timeline = try IntroSeek.executeSeek(rig, &oracle, &ledger, pending, timeline);
        try IntroSeek.drainSeek(rig, &oracle, timeline, &ledger);
        try t.expectEqual(generation, rig.run.owner.generation.?);
        try t.expectEqual(provider_binding, provider.actual.binding.?.token);
        try t.expectEqual(opens, provider.actual.counts.opened);
        const last = index == targets.len - 1;
        const span: u64 = if (last) @as(u64, rt.streaming.release_profile.ring_frames) * 2 + 256 else 2_048;
        try IntroSeek.advancePcm(rig, &oracle, timeline, @max(timeline.install + span, rig.run.renderer.renderFrame() + quantum), &ledger);
        const wanted = timeline.position(rig.run.renderer.renderFrame());
        const observed = try rig.run.control.musicVoiceObservation(rig.run.owner.active_group.?);
        try t.expectEqual(wanted.cursor, observed.cursor);
        try t.expectEqual(wanted.epoch, observed.loop_epoch);
        if (last) {
            try t.expectEqual(@as(u64, 1), wanted.epoch);
            try t.expect(wanted.cursor >= IntroSeek.first_loop_frame);
            for (try activeStreams(rig, &oracle)) |stream| {
                try t.expect(stream.consumed > @as(u64, stream.capacity) * 2);
                try t.expect(stream.produced > @as(u64, stream.capacity) * 2);
            }
            // Ensure a wrong zero-based wrap would produce observably different
            // audio in the precise post-wrap window compared above.
            var zero_wrap_difference: f32 = 0;
            for (0..1_024) |offset| {
                const correct = oracle.sampleAt(IntroSeek.first_loop_frame + offset);
                zero_wrap_difference = @max(zero_wrap_difference, @abs(correct - oracle.sampleAt(offset)));
            }
            try t.expect(zero_wrap_difference > f.Oracle.tolerance * 8);
        } else {
            try t.expectEqual(@as(u64, 0), wanted.epoch);
            if (target < IntroSeek.first_loop_frame) try t.expect(wanted.cursor < IntroSeek.first_loop_frame);
        }
    }
    try ledger.exact();
    try unloadAndVerify(rig, &ledger);
}

test "preview seek geometry source compiler explicitly refuses nonzero per-layer origins" {
    try f.PreviewSeekGeometry.expectSourceOriginsRejected();
}
