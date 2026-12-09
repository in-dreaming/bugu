//! Narrow public context witnesses on four real Opus stems and V2 sources.
//! Context is Control-only. This no-transition fixture selects again only at
//! an explicit start after stop has genuinely drained back to Ready.
const std = @import("std");
const f = @import("sme-runtime-stream-context-fixture");
const music = f.music;
const t = std.testing;
const a = t.allocator;
const Ticket = music.MusicRequestTicketV1;
const Receipt = music.MusicRuntimeReceiptV1;
const Terminal = @FieldType(@FieldType(Receipt, "event"), "terminal");
const Phase = @FieldType(Terminal, "executed");
const Observation = f.rt.MusicGroupObservation;
const playback_frames = 3 * f.rt.streaming.release_profile.ring_frames + 256;

fn next(rig: *f.Rig, ticket: Ticket) !Receipt {
    const receipt = (try rig.run.owner.pollReceiptV1()) orelse return error.MissingReceipt;
    try t.expectEqual(@as(u16, 1), receipt.version);
    try t.expectEqual(ticket, receipt.ticket);
    return receipt;
}
fn empty(rig: *f.Rig) !void {
    try t.expect((try rig.run.owner.pollReceiptV1()) == null);
}
fn clearPhases(rig: *f.Rig) !void {
    while (try rig.run.owner.pollPhaseReceiptV1()) |_| {}
}
fn samePhysical(before: Observation, after: Observation) !void {
    try t.expectEqual(before.group, after.group);
    try t.expectEqual(before.generation, after.generation);
    try t.expectEqual(before.mutation_epoch, after.mutation_epoch);
    try t.expectEqual(before.transport_epoch, after.transport_epoch);
    try t.expectEqual(before.source_incarnation, after.source_incarnation);
    try t.expectEqual(before.cursor, after.cursor);
    try t.expectEqual(before.loop_epoch, after.loop_epoch);
    try t.expectEqual(before.paused, after.paused);
    try t.expectEqual(before.state, after.state);
    try t.expectEqual(before.layer_count, after.layer_count);
    for (before.layers[0..before.layer_count], after.layers[0..after.layer_count]) |old, fresh| {
        try t.expectEqual(old.stream_generation, fresh.stream_generation);
        try t.expectEqual(old.sample_reads, fresh.sample_reads);
        try t.expectEqual(old.gain, fresh.gain);
    }
}
fn applyContext(rig: *f.Rig, enabled: bool) !void {
    const before = try rig.run.owner.snapshotV1();
    const group = rig.run.owner.active_group;
    const physical: ?Observation = if (group) |handle| try rig.run.control.musicVoiceObservation(handle) else null;
    const reads = rig.providers[0].?.reads;
    const ticket = try rig.run.owner.submitV1(rig.run.bank.?, f.payload(enabled));
    try rig.run.pump();
    const accepted = try next(rig, ticket);
    try t.expect(accepted.event == .accepted);
    const result = try next(rig, ticket);
    try t.expect(result.event == .terminal and result.event.terminal == .control_applied);
    const applied = result.event.terminal.control_applied;
    try t.expectEqual(accepted.event.accepted.control_tick, applied.control_tick);
    try t.expectEqual(accepted.event.accepted.render_frame, applied.render_frame);
    try t.expectEqual(before.render_frame, applied.render_frame);
    var matched: usize = 0;
    for (rig.run.owner.replayInputs()) |input| {
        if (input.payload != .request or input.payload.request.request_id != ticket.request_id) continue;
        matched += 1;
        try t.expectEqual(input.position.control_tick, applied.control_tick);
        try t.expectEqual(input.position.accepted_control_frame, applied.render_frame);
        try t.expectEqual(input.position.input_order, applied.input_order);
    }
    try t.expectEqual(@as(usize, 1), matched);
    try empty(rig);
    try t.expect((try rig.run.owner.pollPhaseReceiptV1()) == null);
    const after = try rig.run.owner.snapshotV1();
    try t.expectEqual(before.state, after.state);
    try t.expectEqual(before.committed_state, after.committed_state);
    try t.expectEqual(before.committed_segment, after.committed_segment);
    try t.expectEqual(before.rendering_segment, after.rendering_segment);
    try t.expectEqual(before.source_incarnation, after.source_incarnation);
    try t.expectEqual(before.transport_epoch, after.transport_epoch);
    try t.expectEqual(before.render_frame, after.render_frame);
    try t.expectEqual(before.bank, after.bank);
    try t.expectEqual(group, rig.run.owner.active_group);
    if (physical) |old| try samePhysical(old, try rig.run.control.musicVoiceObservation(group.?));
    try t.expectEqual(reads, rig.providers[0].?.reads);
    try t.expectEqual(@as(u32, 0), (try rig.run.owner.drainStatusV1()).in_flight_requests);
}

fn create(bytes: []const u8) !*f.Rig {
    const rig = try f.Rig.create();
    errdefer rig.finish() catch unreachable;
    const provider = try rig.addProvider(0, bytes);
    try rig.load(bytes, provider);
    try t.expectEqual(@as(usize, f.base.resource_count), provider.actual.counts.live);
    try t.expectEqual(.ready, (try rig.run.owner.snapshotV1()).state);
    return rig;
}
fn beginStart(rig: *f.Rig) !Ticket {
    const ticket = try rig.run.owner.start(rig.run.bank.?, f.state);
    try rig.run.pump();
    try t.expect((try next(rig, ticket)).event == .accepted);
    return ticket;
}
/// Retain the entire bounded entry window, so even the first audible quantum
/// is compared after the real executed receipt supplies its exact anchor.
fn completeEntry(rig: *f.Rig, ticket: Ticket, oracle: *const f.Oracle, segment: music.SegmentId, cursor: u64) !void {
    const begin = rig.run.renderer.renderFrame();
    var pcm: [128 * 32 * 2]f32 = undefined;
    var count: usize = 0;
    for (0..128) |_| {
        try rig.settle();
        const reads = rig.providers[0].?.reads;
        const block = try rig.run.render(32);
        defer a.free(block);
        try t.expectEqual(reads, rig.providers[0].?.reads);
        @memcpy(pcm[count..][0..block.len], block);
        count += block.len;
        try rig.run.pump();
        if (try rig.run.owner.pollReceiptV1()) |receipt| {
            try t.expectEqual(ticket, receipt.ticket);
            try t.expect(receipt.event == .terminal and receipt.event.terminal == .executed);
            const phase = receipt.event.terminal.executed;
            try t.expectEqual(.executed, phase.outcome);
            try t.expect(phase.effective_frame >= begin and phase.effective_frame < rig.run.renderer.renderFrame());
            const prefix: usize = @intCast((phase.effective_frame - begin) * 2);
            for (pcm[0..prefix]) |sample| try t.expectEqual(@as(f32, 0), sample);
            rig.start_frame = phase.effective_frame - cursor;
            try rig.evidence.expectPcm(oracle, phase.effective_frame, rig.start_frame, pcm[prefix..count]);
            const status = try rig.run.owner.snapshotV1();
            try t.expectEqual(.playing, status.state);
            try t.expectEqual(f.state, status.committed_state);
            try t.expectEqual(segment, status.committed_segment);
            try t.expectEqual(segment, status.rendering_segment);
            try t.expect(!status.pending);
            try t.expectEqual(@as(u16, f.base.stem_count), (try rig.run.control.musicVoiceObservation(rig.run.owner.active_group.?)).layer_count);
            try empty(rig);
            try clearPhases(rig);
            return;
        }
    }
    return error.EntryDidNotExecute;
}
fn start(rig: *f.Rig, oracle: *const f.Oracle, segment: music.SegmentId) !void {
    try completeEntry(rig, try beginStart(rig), oracle, segment, 0);
}

const StreamPosition = struct {
    handle: f.rt.streaming.Handle,
    identity: f.rt.streaming.SourceIdentity,
    ring: *f.rt.streaming.Ring,
    consumed: u64,
    produced: u64,
};
fn streams(rig: *f.Rig, oracle: *const f.Oracle) ![f.base.stem_count]StreamPosition {
    const group = rig.run.renderer.musicGroup(rig.run.owner.active_group.?).?;
    const service = rig.run.owner.owned_streaming.?;
    try t.expectEqual(@as(u32, 8192), service.profile.ring_frames);
    var result: [f.base.stem_count]StreamPosition = undefined;
    for (&result, 0..) |*entry, i| {
        const handle = try service.handleForSource(group.layers[i].stream().?);
        const source = try service.renderSource(handle);
        try t.expectEqual(oracle.sound_ids[i], source.identity.asset);
        const consumed = source.ring.consumed.load(.acquire);
        const produced = source.ring.produced.load(.acquire);
        try t.expect(consumed <= source.ring.renderProduced() and source.ring.renderProduced() <= produced);
        try t.expect(produced - consumed <= source.ring.capacity_frames);
        try t.expectEqual(service.profile.ring_frames, source.ring.capacity_frames);
        // Runtime keeps bounded windows; the independent oracle alone performs
        // a full asset decode. These witnesses render only about half a second.
        try t.expect(produced < f.base.loop_frames);
        entry.* = .{ .handle = handle, .identity = source.identity, .ring = source.ring, .consumed = consumed, .produced = produced };
        for (result[0..i]) |prior| {
            try t.expect(!std.meta.eql(prior.handle, entry.handle));
            try t.expect(prior.ring != entry.ring);
        }
    }
    return result;
}
fn advanceWrapped(rig: *f.Rig, oracle: *const f.Oracle) !void {
    const before = try streams(rig, oracle);
    const group = rig.run.owner.active_group.?;
    const epoch = (try rig.run.owner.snapshotV1()).transport_epoch;
    const physical = try rig.run.control.musicVoiceObservation(group);
    const reads = rig.providers[0].?.reads;
    try rig.advance(rig.run.renderer.renderFrame() + playback_frames, oracle);
    const after = try streams(rig, oracle);
    for (before, after) |old, fresh| {
        try t.expectEqual(old.handle, fresh.handle);
        try t.expectEqual(old.identity, fresh.identity);
        try t.expectEqual(old.ring, fresh.ring);
        try t.expectEqual(old.consumed + playback_frames, fresh.consumed);
        try t.expect(fresh.produced > old.produced + 2 * f.rt.streaming.release_profile.ring_frames);
        try t.expect(fresh.consumed >= 3 * fresh.ring.capacity_frames);
    }
    try t.expect(rig.providers[0].?.reads > reads);
    try t.expectEqual(group, rig.run.owner.active_group.?);
    try t.expectEqual(epoch, (try rig.run.owner.snapshotV1()).transport_epoch);
    const continued = try rig.run.control.musicVoiceObservation(group);
    try t.expectEqual(physical.mutation_epoch, continued.mutation_epoch);
    try t.expectEqual(physical.source_incarnation, continued.source_incarnation);
    try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
    try t.expect(rig.evidence.nonzero > 1000);
    try empty(rig);
}
fn terminal(rig: *f.Rig, ticket: Ticket) !Phase {
    try rig.run.pump();
    try t.expect((try next(rig, ticket)).event == .accepted);
    for (0..128) |_| {
        try rig.settle();
        a.free(try rig.run.render(32));
        try rig.run.pump();
        if (try rig.run.owner.pollReceiptV1()) |receipt| {
            try t.expectEqual(ticket, receipt.ticket);
            try t.expect(receipt.event == .terminal and receipt.event.terminal == .executed);
            try empty(rig);
            try clearPhases(rig);
            return receipt.event.terminal.executed;
        }
    }
    return error.RequestDidNotExecute;
}
fn stopReady(rig: *f.Rig) !void {
    _ = try terminal(rig, try rig.run.owner.submitV1(rig.run.bank.?, .{ .stop = .emergency_ramp }));
    for (0..128) |_| {
        try rig.settle();
        const status = try rig.run.owner.snapshotV1();
        const drain = try rig.run.owner.drainStatusV1();
        if (status.state == .ready and !status.pending and drain.in_flight_requests == 0 and drain.prepared_stream_windows == 0) {
            try t.expect(rig.run.owner.active_group == null);
            try empty(rig);
            try clearPhases(rig);
            return;
        }
        a.free(try rig.run.render(32));
    }
    return error.StopDidNotDrainToReady;
}

/// Discriminate over the same initial 24,832-frame interval that is actually
/// rendered below. The score places tension's first motif at subdivision 1
/// (6,000 frames, or 125 ms); a 1,024-frame onset-only check cannot hear it.
/// Keep the reload oracle's eight-tolerance margin and every wrong-source,
/// missing/mixed stem, one-sample skew, and one-bar alternative unchanged.
fn distinguishPlayback(oracle: *const f.Oracle, other: *const f.Oracle) !void {
    var wrong_segment: f64 = 0;
    var wrong_cursor: f64 = 0;
    var one_bar: f64 = 0;
    var missing: [f.base.stem_count]f64 = @splat(0);
    var mixed: [f.base.stem_count]f64 = @splat(0);
    for (0..playback_frames) |at| {
        const expected = oracle.sampleAt(at);
        wrong_segment = @max(wrong_segment, @abs(expected - other.sampleAt(at)));
        wrong_cursor = @max(wrong_cursor, @abs(expected - oracle.sampleAt((at + 1) % f.base.loop_frames)));
        one_bar = @max(one_bar, @abs(expected - oracle.sampleAt((at + f.base.bar_frames) % f.base.loop_frames)));
        for (0..f.base.stem_count) |i| {
            missing[i] = @max(missing[i], @abs(oracle.stemAt(i, at)));
            mixed[i] = @max(mixed[i], @abs(oracle.stemAt(i, at) - other.stemAt(i, at)));
        }
    }
    const threshold = f.Oracle.tolerance * 8;
    var discriminated = wrong_segment > threshold and wrong_cursor > threshold and one_bar > threshold;
    for (missing, mixed) |absent, replaced| discriminated = discriminated and absent > threshold and replaced > threshold;
    if (!discriminated) std.debug.print("stream context discrimination over {d} frames: wrong segment {e}, one-sample skew {e}, one-bar skew {e}, missing {any}, mixed {any}, required > {e}\n", .{ playback_frames, wrong_segment, wrong_cursor, one_bar, missing, mixed, threshold });
    try t.expect(wrong_segment > threshold);
    try t.expect(wrong_cursor > threshold);
    try t.expect(one_bar > threshold);
    for (missing, mixed) |absent, replaced| {
        try t.expect(absent > threshold);
        try t.expect(replaced > threshold);
    }
}

test "public stream context Ready false and true select independently decoded four-stem PCM" {
    const bytes = try f.build();
    defer a.free(bytes);
    var low = try f.Oracle.decodeSegment(bytes, f.segment_low.value());
    defer low.deinit();
    var high = try f.Oracle.decodeSegment(bytes, f.segment_high.value());
    defer high.deinit();
    try distinguishPlayback(&low, &high);
    try distinguishPlayback(&high, &low);
    for ([_]bool{ false, true }) |enabled| {
        const rig = try create(bytes);
        defer rig.finish() catch unreachable;
        try applyContext(rig, enabled);
        const oracle = if (enabled) &high else &low;
        try start(rig, oracle, if (enabled) f.segment_high else f.segment_low);
        try advanceWrapped(rig, oracle);
    }
}

test "public stream context Playing preserves source through refills until stop Ready and new start" {
    const bytes = try f.build();
    defer a.free(bytes);
    var low = try f.Oracle.decodeSegment(bytes, f.segment_low.value());
    defer low.deinit();
    var high = try f.Oracle.decodeSegment(bytes, f.segment_high.value());
    defer high.deinit();
    const rig = try create(bytes);
    defer rig.finish() catch unreachable;
    try start(rig, &low, f.segment_low);
    const original_streams = try streams(rig, &low);
    try applyContext(rig, true);
    for (original_streams, try streams(rig, &low)) |old, fresh| try t.expectEqual(old, fresh);
    try advanceWrapped(rig, &low);
    try t.expectEqual(f.segment_low, (try rig.run.owner.snapshotV1()).committed_segment);
    try stopReady(rig);
    try start(rig, &high, f.segment_high);
    try advanceWrapped(rig, &high);
}

test "public stream context Paused remains silent and resumes original PCM before explicit restart" {
    const bytes = try f.build();
    defer a.free(bytes);
    var low = try f.Oracle.decodeSegment(bytes, f.segment_low.value());
    defer low.deinit();
    var high = try f.Oracle.decodeSegment(bytes, f.segment_high.value());
    defer high.deinit();
    const rig = try create(bytes);
    defer rig.finish() catch unreachable;
    try start(rig, &low, f.segment_low);
    try advanceWrapped(rig, &low);
    _ = try terminal(rig, try rig.run.owner.submitV1(rig.run.bank.?, .pause));
    try t.expectEqual(.paused, (try rig.run.owner.snapshotV1()).state);
    const group = rig.run.owner.active_group.?;
    const frozen = try rig.run.control.musicVoiceObservation(group);
    try t.expect(frozen.paused);
    try applyContext(rig, true);
    for (0..8) |_| {
        try rig.settle();
        const pcm = try rig.run.render(256);
        defer a.free(pcm);
        for (pcm) |sample| try t.expectEqual(@as(f32, 0), sample);
        try rig.run.pump();
        try samePhysical(frozen, try rig.run.control.musicVoiceObservation(group));
    }
    const resume_ticket = try rig.run.owner.submitV1(rig.run.bank.?, .@"resume");
    try rig.run.pump();
    try t.expect((try next(rig, resume_ticket)).event == .accepted);
    try completeEntry(rig, resume_ticket, &low, f.segment_low, frozen.cursor);
    try advanceWrapped(rig, &low);
    try stopReady(rig);
    try start(rig, &high, f.segment_high);
    try advanceWrapped(rig, &high);
}

test "public stream context Busy preserves real entry preparation ticket and next selector value" {
    const bytes = try f.build();
    defer a.free(bytes);
    var high = try f.Oracle.decodeSegment(bytes, f.segment_high.value());
    defer high.deinit();
    const rig = try create(bytes);
    defer rig.finish() catch unreachable;
    try applyContext(rig, true);
    const original = try beginStart(rig);
    // Worker has not decoded these real request-owned windows yet. No ready
    // flag, job completion, bank record, or ring contents are manufactured.
    const preparation = rig.run.owner.preparing orelse return error.MissingRealPreparation;
    try t.expectEqual(original.request_id, preparation.intent.request_id);
    const bindings = rig.run.owner.generation.?.requestBindings(original.request_id);
    try t.expectEqual(@as(usize, f.base.stem_count), bindings.len);
    for (bindings) |binding| try t.expectEqual(f.segment_high.value(), binding.segment);
    const rejected = try rig.run.owner.submitV1(rig.run.bank.?, f.payload(false));
    try rig.run.pump();
    try t.expect((try next(rig, rejected)).event == .accepted);
    const result = try next(rig, rejected);
    try t.expect(result.event == .terminal and result.event.terminal == .rejected);
    try t.expectEqual(.request_in_progress, result.event.terminal.rejected);
    try empty(rig);
    try t.expect((try rig.run.owner.pollPhaseReceiptV1()) == null);
    try t.expectEqual(original, rig.run.owner.in_flight.?);
    try t.expectEqual(preparation, rig.run.owner.preparing.?);
    try t.expectEqual(@as(u32, 1), (try rig.run.owner.drainStatusV1()).in_flight_requests);
    try completeEntry(rig, original, &high, f.segment_high, 0);
    try advanceWrapped(rig, &high);
    // A new selector read proves Busy did not secretly apply false after the
    // already-chosen entry. The original state remains explore in both starts.
    try stopReady(rig);
    try start(rig, &high, f.segment_high);
    try advanceWrapped(rig, &high);
}
