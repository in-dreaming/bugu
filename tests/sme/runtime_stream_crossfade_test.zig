//! Public authored explicitly selected DIRECT playback with four real file-backed Opus
//! stems on each side. PCM is checked against independent complete decodes,
//! not observed group gains, injected readiness or fabricated phase tokens.
const std = @import("std");
const f = @import("runtime_stream_crossfade_fixture.zig");
const music = f.music;
const rt = f.rt;
const t = std.testing;
const a = t.allocator;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
const CrossfadeConfig = @FieldType(music.MusicRuntimeConfigV1, "crossfade");
const Binding = std.meta.Child(@FieldType(CrossfadeConfig, "bindings"));
const bindings = [_]Binding{.{ .transition_id = f.transition_id, .curve = .linear }};
const equal_power_bindings = [_]Binding{.{ .transition_id = f.transition_id, .curve = .equal_power }};

fn config() music.MusicRuntimeConfigV1 {
    return configFor(.linear);
}
fn configFor(curve: f.Curve) music.MusicRuntimeConfigV1 {
    var value = f.default_config;
    value.streaming_reservation = .release_profile;
    value.crossfade = .{ .bindings = switch (curve) {
        .linear => &bindings,
        .equal_power => &equal_power_bindings,
        else => unreachable,
    } };
    return value;
}

fn oneTerminal(run: *f.Run, ticket: Ticket) !Terminal {
    var accepted: usize = 0;
    var terminal: ?Terminal = null;
    while (try run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqual(ticket, receipt.ticket);
        if (receipt.event == .accepted) {
            accepted += 1;
        } else {
            try t.expect(terminal == null);
            terminal = receipt.event.terminal;
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    return terminal orelse error.MissingRequestTerminal;
}

fn onePhase(run: *f.Run, expected: music.PhaseReceipt) !void {
    const phase = (try run.owner.pollPhaseReceiptV1()) orelse return error.MissingPhaseReceipt;
    try t.expectEqualDeep(expected, phase);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
}

fn checkedRender(files: *f.Files, oracle: *const f.Oracle, timeline: ?f.Timeline, evidence: *f.PcmEvidence, frames: u32) !void {
    const before = files.run.renderer.renderFrame();
    const pcm = try files.render(frames);
    defer a.free(pcm);
    try t.expectEqual(before + frames, files.run.renderer.renderFrame());
    if (timeline) |position| {
        evidence.add(try oracle.expectPcm(position, before, pcm));
    } else {
        for (pcm) |sample| try t.expectEqual(@as(f32, 0), sample);
    }
}

fn renderTo(files: *f.Files, oracle: *const f.Oracle, timeline: f.Timeline, evidence: *f.PcmEvidence, end: u64) !void {
    const run = files.run;
    if (end < run.renderer.renderFrame() or (end - run.renderer.renderFrame()) % 32 != 0) return error.InvalidFixtureFrame;
    while (run.renderer.renderFrame() < end) {
        try files.workerDrain();
        try run.pump();
        try checkedRender(files, oracle, timeline, evidence, @intCast(@min(@as(u64, 256), end - run.renderer.renderFrame())));
        try run.pump();
    }
}

fn waitPrepared(files: *f.Files, oracle: *const f.Oracle, timeline: ?f.Timeline, evidence: *f.PcmEvidence) !void {
    const run = files.run;
    for (0..16) |_| {
        if (run.owner.pending != null) return;
        try files.workerDrain();
        try run.pump();
        // Stop at actual Control publication, before a later Render gate can
        // execute and release the exact pending plan being inspected.
        if (run.owner.pending != null) return;
        try checkedRender(files, oracle, timeline, evidence, 32);
        try run.pump();
    }
    return error.NoPreparedTransition;
}

fn expectFourStreams(run: *f.Run, group: rt.GroupHandle, segment: music.SegmentId, layer_ids: []const u64) !void {
    const source = try run.control.musicGroupSource(group);
    try t.expectEqual(segment.value(), source.segment);
    try t.expectEqual(@as(u16, 4), source.layer_count);
    for (source.layers[0..source.layer_count], layer_ids) |layer, id| {
        try t.expectEqual(id, layer.stable_layer_id);
        try t.expect(layer.streamed and layer.required);
    }
}

fn expectRetained(run: *f.Run, group: rt.GroupHandle) !void {
    const slot = &run.control.prepared_groups[group.index];
    try t.expect(slot.occupied);
    try t.expectEqual(group.generation, slot.generation);
}

fn begin(files: *f.Files, oracle: *const f.Oracle, evidence: *f.PcmEvidence) !music.PhaseReceipt {
    try files.load();
    const run = files.run;
    const ticket = try run.owner.start(run.bank.?, f.state_source);
    try run.pump();
    try waitPrepared(files, oracle, null, evidence);
    const planned = run.owner.pending.?.transition.?.cursor.phases.items[0];
    try t.expectEqual(.target_entry, planned.kind);
    const timeline: f.Timeline = .{ .source_start = planned.execute_frame };
    try renderTo(files, oracle, timeline, evidence, planned.execute_frame + 64);
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .executed);
    const actual = terminal.executed;
    try t.expectEqualDeep(planned.token, actual.token);
    try t.expectEqual(planned.execute_frame, actual.effective_frame);
    try onePhase(run, actual);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(usize, 4), run.renderer.activeVoiceCount());
    try expectFourStreams(run, run.owner.active_group.?, f.segment_source, &f.source_layer_ids);
    return actual;
}

fn stopAndDrain(files: *f.Files) !void {
    const run = files.run;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    var drained = false;
    for (0..16) |_| {
        try files.step(64);
        const status = try run.owner.drainStatusV1();
        if (status.active_music_groups + status.retired_music_groups + status.pending_plans + status.prepared_stream_windows + status.in_flight_requests + status.queued_requests + status.live_instances == 0) {
            drained = true;
            break;
        }
    }
    try t.expect(drained);
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .executed);
    try onePhase(run, terminal.executed);
    try t.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
    try t.expect(run.owner.active_group == null and run.owner.pending == null);
    const pcm = try files.render(64);
    defer a.free(pcm);
    for (pcm) |sample| try t.expectEqual(@as(f32, 0), sample);
}

fn exercise(options: f.Options) !void {
    var measured = t.FailingAllocator.init(a, .{});
    const files = try f.Files.createWithOwnerAllocator(options, configFor(options.curve), measured.allocator());
    var live = true;
    defer if (live) files.finish() catch @panic("public crossfade playback cleanup failed");
    var oracle = try f.Oracle.decode(files.bytes);
    defer oracle.deinit();
    var evidence: f.PcmEvidence = .{};
    const initial = try begin(files, &oracle, &evidence);
    const run = files.run;
    const source_group = run.owner.active_group.?;
    var timeline: f.Timeline = .{
        .curve = options.curve,
        .source_start = initial.effective_frame,
        .fade = try options.fadeFrames(),
        .source_loop = try options.loopFrames(),
        .target_loop = try options.loopFrames(),
        .target_entry = try options.targetEntryFrame(),
    };
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    try waitPrepared(files, &oracle, timeline, &evidence);
    const pending = run.owner.pending.?;
    const execution = pending.transition.?;
    const original = run.owner.generation.?.scratch_plan.?;
    try t.expectEqual(@as(u16, 3), original.phases.count);
    try t.expectEqual(.source_tail, original.phases.items[0].kind);
    try t.expectEqual(.target_entry, original.phases.items[1].kind);
    try t.expectEqual(.source_stop, original.phases.items[2].kind);
    try t.expectEqual(f.transition_id, original.rule_id);
    try t.expectEqual(ticket.request_id, original.request_id);
    try t.expect(original.fill_route == null);
    try t.expectEqual(timeline.fade, original.fade_frames);
    const target_phase = original.phases.items[1];
    const onset = target_phase.execute_frame;
    const fade_end = onset + timeline.fade;
    try t.expectEqual(initial.effective_frame + try options.sourceExitFrame(), onset);
    try t.expectEqual(onset, original.phases.items[0].execute_frame);
    try t.expectEqual(fade_end, original.phases.items[0].end_frame);
    try t.expectEqual(fade_end, original.phases.items[2].execute_frame);
    try t.expectEqual(try options.sourceExitFrame(), original.phases.items[0].source_cursor);
    try t.expectEqual(try options.sourceExitFrame() + timeline.fade, original.phases.items[2].source_cursor);
    // Projection keeps the real target token, not its original array index.
    // The immutable full solver plan remains three phases for proof checking.
    try t.expectEqual(@as(u16, 1), execution.cursor.phases.count);
    try t.expectEqualDeep(target_phase, execution.cursor.phases.items[0]);
    try t.expectEqual(@as(u64, 2), target_phase.token.phase_id.value());
    try t.expectEqualDeep(target_phase.token, pending.token);
    const target_group = execution.groups[0].?;
    try t.expectEqualDeep(target_group, pending.target_group.?);
    try t.expect(!source_group.eql(target_group));
    try expectFourStreams(run, target_group, f.segment_target, &f.target_layer_ids);
    const onset_block = &(try run.control.scheduled.get(pending.block)).block;
    try t.expectEqual(@as(u16, 2), onset_block.count);
    const source_stop = onset_block.commands[0].payload.group_stop;
    const target_start = onset_block.commands[1].payload.group_start;
    try t.expectEqualDeep(source_group, source_stop.group);
    try t.expectEqualDeep(target_group, target_start.group);
    try t.expectEqual(timeline.fade, source_stop.release_frames);
    try t.expectEqual(@as(rt.music_group.GainCurve, if (options.curve == .equal_power) .equal_power_out else .linear), source_stop.release_curve);
    try t.expectEqual(@as(rt.music_group.GainCurve, if (options.curve == .equal_power) .equal_power_in else .linear), target_start.start_curve);
    timeline.target_start = onset;
    try renderTo(files, &oracle, timeline, &evidence, onset);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try t.expect((try run.control.musicGroupTerminal(source_group)) == null);
    var receipt_index: u16 = 0;
    try t.expect((try run.control.pollPlanPhase(pending.plan, &receipt_index)) == null);
    try t.expectEqual(@as(u16, 0), receipt_index);

    // Render produces actual overlap and its sole target-entry receipt. Until
    // Control collects that fact, the public committed state remains source.
    try checkedRender(files, &oracle, timeline, &evidence, 32);
    const entered = (try run.control.pollPlanPhase(pending.plan, &receipt_index)) orelse return error.MissingExecutedTarget;
    try t.expectEqual(@as(u16, 1), receipt_index);
    try t.expectEqualDeep(target_phase.token, entered.token);
    try t.expectEqual(.executed, entered.outcome);
    try t.expectEqual(onset, entered.effective_frame);
    try t.expect((try run.control.pollPlanPhase(pending.plan, &receipt_index)) == null);
    try t.expectEqual(@as(usize, 8), run.renderer.activeVoiceCount());
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try expectRetained(run, source_group);
    try t.expect((try run.control.musicGroupTerminal(source_group)) == null);
    try run.pump();
    try onePhase(run, entered);
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .executed);
    try t.expectEqualDeep(entered, terminal.executed);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(f.segment_target, (try run.owner.snapshotV1()).rendering_segment);
    try t.expectEqualDeep(target_group, run.owner.active_group.?);

    // Source retirement must retain the live tail even after target commitment.
    try renderTo(files, &oracle, timeline, &evidence, fade_end - 32);
    try expectRetained(run, source_group);
    try t.expect((try run.control.musicGroupTerminal(source_group)) == null);
    try t.expectEqual(@as(usize, 8), run.renderer.activeVoiceCount());
    // No Control collection between the last source sample and the first full
    // target sample. The durable source terminal must preserve its exact end.
    try checkedRender(files, &oracle, timeline, &evidence, 64);
    try expectRetained(run, source_group);
    const stopped = (try run.control.musicGroupTerminal(source_group)) orelse return error.MissingSourceFadeTerminal;
    try t.expectEqual(source_group.index, stopped.group.index);
    try t.expectEqual(source_group.generation, stopped.group.generation);
    try t.expectEqual(.stopped, stopped.reason);
    try t.expectEqual(fade_end, stopped.boundary_frame);
    try t.expectEqual(@as(?u64, fade_end - 1), stopped.last_sample_frame);
    try t.expectEqual(entered.token.asset_generation.value(), stopped.bank_generation);
    try t.expectEqual(@as(usize, 4), run.renderer.activeVoiceCount());
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expectEqual(@as(usize, @intCast(timeline.fade)), evidence.overlap_frames);
    try t.expectEqual(@as(usize, 1), evidence.first_overlap);
    try t.expectEqual(@as(usize, 1), evidence.last_overlap);
    try t.expectEqual(@as(usize, 1), evidence.first_full_target);
    try t.expect(evidence.source_frames > 0 and evidence.target_frames > 0 and evidence.nonzero_expected > 0);

    try run.pump();
    try renderTo(files, &oracle, timeline, &evidence, fade_end + 288);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).retired_music_groups);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try stopAndDrain(files);
    try files.finish();
    live = false;
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);
}

test "public four-stem authored linear crossfade renders all 640 overlap samples and one target receipt" {
    try exercise(.{});
}

test "public four-stem linear crossfade retires exactly at the source loop end without wrapping its tail" {
    try exercise(f.exact_loop_end);
}
test "public four-stem explicit equal-power crossfade checks all 640 samples and one target receipt" {
    try exercise(.{ .curve = .equal_power });
}

test "public four-stem explicit equal-power crossfade retires at the exact 960-frame source loop end" {
    var options = f.exact_loop_end;
    options.curve = .equal_power;
    try exercise(options);
}

fn sourceTimeline(initial: music.PhaseReceipt) f.Timeline {
    return .{ .source_start = initial.effective_frame };
}

fn prepareTarget(files: *f.Files, oracle: *const f.Oracle, timeline: f.Timeline, evidence: *f.PcmEvidence) !Ticket {
    const ticket = try files.run.owner.submitV1(files.run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try files.run.pump();
    try waitPrepared(files, oracle, timeline, evidence);
    return ticket;
}

fn completeTarget(files: *f.Files, oracle: *const f.Oracle, initial: music.PhaseReceipt, evidence: *f.PcmEvidence, ticket: Ticket) !void {
    const run = files.run;
    const phase = run.owner.pending.?.transition.?.cursor.phases.items[0];
    var timeline = sourceTimeline(initial);
    timeline.target_start = phase.execute_frame;
    timeline.curve = files.options.curve;
    try renderTo(files, oracle, timeline, evidence, phase.execute_frame + f.fade_frames + 64);
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .executed);
    try t.expectEqualDeep(phase.token, terminal.executed.token);
    try t.expectEqual(phase.execute_frame, terminal.executed.effective_frame);
    try onePhase(run, terminal.executed);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    try stopAndDrain(files);
}

// Preserve the initial low-watermark start rather than opportunistically running
// more Worker jobs during the otherwise silent lead to its actual entry.
fn beginSparse(files: *f.Files, oracle: *const f.Oracle, evidence: *f.PcmEvidence) !music.PhaseReceipt {
    try files.load();
    const run = files.run;
    const ticket = try run.owner.start(run.bank.?, f.state_source);
    try run.pump();
    try waitPrepared(files, oracle, null, evidence);
    const phase = run.owner.pending.?.transition.?.cursor.phases.items[0];
    const timeline: f.Timeline = .{ .source_start = phase.execute_frame };
    try checkedRender(files, oracle, timeline, evidence, @intCast(phase.execute_frame + 64 - run.renderer.renderFrame()));
    try run.pump();
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .executed);
    try t.expectEqual(phase.execute_frame, terminal.executed.effective_frame);
    try onePhase(run, terminal.executed);
    return terminal.executed;
}

fn visibleMinimum(files: *f.Files, group: ?rt.GroupHandle, request: ?u64) !u64 {
    var minimum: u64 = std.math.maxInt(u64);
    var count: usize = 0;
    for (files.run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.retiring) continue;
        if (group) |owned| {
            if (window.group == null or !window.group.?.eql(owned)) continue;
        }
        if (request) |id| if (window.request_id != id) continue;
        const source = try files.run.owner.owned_streaming.?.renderSource(window.binding.handle);
        minimum = @min(minimum, source.ring.renderProduced());
        count += 1;
    };
    try t.expectEqual(@as(usize, 4), count);
    return minimum;
}

test "public crossfade waits for original source tail PCM then retries a fresh plan after real Worker supply" {
    const files = try f.Files.create(.{}, config());
    defer files.finish() catch unreachable;
    var oracle = try f.Oracle.decode(files.bytes);
    defer oracle.deinit();
    var evidence: f.PcmEvidence = .{};
    const initial = try beginSparse(files, &oracle, &evidence);
    const run = files.run;
    const source_group = run.owner.active_group.?;
    const groups_before = run.control.next_group_generation;
    const timeline = sourceTimeline(initial);
    try t.expect(try visibleMinimum(files, source_group, null) < f.exit_frame + f.fade_frames);
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    const first_id = run.owner.preparing.?.plan_id;
    // Accept genuine completed source PCM while withholding only its next
    // Render visibility gate. Planner can certify its real accepted coverage,
    // but the consuming source rings must still prevent publication.
    var discarded_id: ?u64 = null;
    for (0..8) |_| {
        try files.workerDrain();
        try run.pump();
        try t.expect(run.owner.pending == null);
        const attempted = run.owner.generation.?.scratch_plan.?;
        if (attempted.rule_id == f.transition_id and attempted.phases.count == 3 and
            run.owner.preparing.?.plan_id > attempted.plan_id)
        {
            discarded_id = attempted.plan_id;
            break;
        }
        try checkedRender(files, &oracle, timeline, &evidence, 32);
        try run.pump();
    }
    const unpublishable = discarded_id orelse return error.MissingLiveTailVisibilityWait;
    try t.expect(unpublishable >= first_id);
    try t.expect(try visibleMinimum(files, null, ticket.request_id) >= f.fade_frames);
    try t.expect(try visibleMinimum(files, source_group, null) < f.exit_frame + f.fade_frames);
    try t.expect(run.owner.pending == null and run.owner.preparing != null);
    try t.expectEqual(groups_before, run.control.next_group_generation);
    try t.expectEqualDeep(source_group, run.owner.active_group.?);
    try t.expect((try run.control.musicGroupTerminal(source_group)) == null);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    // Resume only the genuine Worker/Control/Render path. No ring or readiness
    // field is rewritten, and normal scheduling lead remains in force.
    try waitPrepared(files, &oracle, timeline, &evidence);
    const pending = run.owner.pending.?;
    try t.expect(pending.token.plan_id.value() > unpublishable);
    const onset = pending.transition.?.cursor.phases.items[0].execute_frame;
    try t.expectEqual(initial.effective_frame + f.exit_frame, onset);
    try t.expect(onset >= try run.control.earliestPlanFrame());
    try completeTarget(files, &oracle, initial, &evidence, ticket);
}

fn preparationFails(files: *f.Files, oracle: *const f.Oracle, timeline: f.Timeline, evidence: *f.PcmEvidence, expected: anyerror) !void {
    for (0..16) |_| {
        try files.workerDrain();
        files.run.pump() catch |err| {
            try t.expectEqual(expected, err);
            return;
        };
        try checkedRender(files, oracle, timeline, evidence, 32);
    }
    return error.MissingPreparationFailure;
}

fn rejectedPreservesSource(files: *f.Files, oracle: *const f.Oracle, initial: music.PhaseReceipt, evidence: *f.PcmEvidence, source_group: rt.GroupHandle, ticket: Ticket, expected: music.MusicRuntimeFailureV1) !void {
    const run = files.run;
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .rejected);
    try t.expectEqual(expected, terminal.rejected);
    try t.expect(run.owner.pending == null);
    try t.expectEqualDeep(source_group, run.owner.active_group.?);
    try t.expect((try run.control.musicGroupTerminal(source_group)) == null);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    const timeline = sourceTimeline(initial);
    for (0..16) |_| {
        if (run.owner.generation.?.requestWindowCount(ticket.request_id) == 0) break;
        try renderTo(files, oracle, timeline, evidence, run.renderer.renderFrame() + 32);
    }
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.requestWindowCount(ticket.request_id));
    try renderTo(files, oracle, timeline, evidence, run.renderer.renderFrame() + 256);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(usize, 4), run.renderer.activeVoiceCount());
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expect((try run.owner.pollReceiptV1()) == null);
}

test "public crossfade target fourth-stem read failure rejects once without stopping source music" {
    try exerciseTargetReadFailure(.linear);
}

test "public equal-power target fourth-stem read failure preserves the real source" {
    try exerciseTargetReadFailure(.equal_power);
}

fn exerciseTargetReadFailure(curve: f.Curve) !void {
    const files = try f.Files.create(.{ .curve = curve }, configFor(curve));
    defer files.finish() catch unreachable;
    var oracle = try f.Oracle.decode(files.bytes);
    defer oracle.deinit();
    var evidence: f.PcmEvidence = .{};
    const initial = try begin(files, &oracle, &evidence);
    const run = files.run;
    const source_group = run.owner.active_group.?;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    files.read_failure = .{ .request_id = ticket.request_id, .layer_id = f.target_layer_ids[3] };
    try preparationFails(files, &oracle, sourceTimeline(initial), &evidence, error.SourceReadFailed);
    try t.expect(files.failed_reads > 0);
    try rejectedPreservesSource(files, &oracle, initial, &evidence, source_group, ticket, .source_io);
    try stopAndDrain(files);
}

test "public crossfade partial target voice reservation failure returns windows and preserves source" {
    const files = try f.Files.create(.{}, config());
    defer files.finish() catch unreachable;
    var oracle = try f.Oracle.decode(files.bytes);
    defer oracle.deinit();
    var evidence: f.PcmEvidence = .{};
    const initial = try begin(files, &oracle, &evidence);
    const run = files.run;
    const source_group = run.owner.active_group.?;
    const lease = try run.owner.acquireSound(@enumFromInt(run.bank.?.asset_generation), f.source.sound_sfx);
    defer lease.release();
    var held: [58]rt.GroupHandle = undefined;
    var count: usize = 0;
    defer for (held[0..count]) |handle| run.control.releaseMusicGroup(handle) catch unreachable;
    // Four live source voices plus 58 genuine unsubmitted SFX reservations
    // leave only two credits: the real four-stem target preparation rolls back.
    for (&held, 0..) |*handle, index| {
        handle.* = try run.control.prepareMusicGroup(.{ .segment = 20_000 + index, .generation = run.bank.?.asset_generation, .layout = rt.channel_layout.mono, .segment_frames = f.loop_frames, .layers = &.{.{ .owner = lease.owner, .layout = rt.channel_layout.mono, .generation = run.bank.?.asset_generation }} }, run.renderer.mixer.output_layout, 48000);
        count += 1;
    }
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try preparationFails(files, &oracle, sourceTimeline(initial), &evidence, error.VoiceBudgetExceeded);
    try rejectedPreservesSource(files, &oracle, initial, &evidence, source_group, ticket, .voice_budget_exceeded);
    for (held[0..count]) |handle| try run.control.releaseMusicGroup(handle);
    count = 0;
    try stopAndDrain(files);
}

fn waitStopped(files: *f.Files) !void {
    for (0..24) |_| {
        try files.step(32);
        const status = try files.run.owner.drainStatusV1();
        if (status.active_music_groups + status.retired_music_groups + status.pending_plans + status.prepared_stream_windows + status.in_flight_requests + status.queued_requests + status.live_instances == 0) return;
    }
    return error.MusicDidNotDrain;
}

fn cancelledPair(run: *f.Run, target: Ticket, target_token: music.PhaseToken, stop: Ticket) !void {
    var accepted = [_]usize{ 0, 0 };
    var terminals = [_]usize{ 0, 0 };
    var stopped: ?music.PhaseReceipt = null;
    while (try run.owner.pollReceiptV1()) |receipt| {
        const index: usize = if (std.meta.eql(receipt.ticket, target)) 0 else 1;
        if (index == 1) try t.expectEqual(stop, receipt.ticket);
        if (receipt.event == .accepted) {
            accepted[index] += 1;
        } else {
            terminals[index] += 1;
            if (index == 0) {
                try t.expect(receipt.event.terminal == .rejected);
                try t.expectEqual(.cancelled, receipt.event.terminal.rejected);
            } else {
                try t.expect(receipt.event.terminal == .executed);
                stopped = receipt.event.terminal.executed;
            }
        }
    }
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &accepted);
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &terminals);
    var phases = [_]usize{ 0, 0 };
    while (try run.owner.pollPhaseReceiptV1()) |phase| {
        if (std.meta.eql(phase.token, target_token)) {
            try t.expectEqual(.cancelled, phase.outcome);
            phases[0] += 1;
        } else {
            try t.expectEqualDeep(stopped.?, phase);
            phases[1] += 1;
        }
    }
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &phases);
}

test "public crossfade pre-onset stop cancels target once and never plays its four stems" {
    try exercisePreOnsetStop(.linear);
}

test "public equal-power pre-onset cancellation never starts target stems" {
    try exercisePreOnsetStop(.equal_power);
}

fn exercisePreOnsetStop(curve: f.Curve) !void {
    const files = try f.Files.create(.{ .curve = curve }, configFor(curve));
    defer files.finish() catch unreachable;
    var oracle = try f.Oracle.decode(files.bytes);
    defer oracle.deinit();
    var evidence: f.PcmEvidence = .{};
    const initial = try begin(files, &oracle, &evidence);
    const run = files.run;
    const ticket = try prepareTarget(files, &oracle, sourceTimeline(initial), &evidence);
    const pending = run.owner.pending.?;
    const onset = pending.transition.?.cursor.phases.items[0].execute_frame;
    const target = pending.target_group.?;
    try t.expect(run.renderer.musicGroup(target) == null);
    try t.expect((try run.control.scheduleAdmission(pending.block)) == null);
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try waitStopped(files);
    try cancelledPair(run, ticket, pending.token, stop);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
    try t.expect(run.renderer.renderFrame() < onset);
    const pcm = try files.render(@intCast(onset + 64 - run.renderer.renderFrame()));
    defer a.free(pcm);
    for (pcm) |sample| try t.expectEqual(@as(f32, 0), sample);
    try run.pump();
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try t.expect((try run.owner.pollReceiptV1()) == null);
}

const StopPoint = enum { during_tail, source_finishes_before_stop, remaining_shorter_than_release };
fn exerciseDualStop(curve: f.Curve, point: StopPoint) !void {
    // N625 places the natural end seventeen frames after the aligned stop at
    // B+608. The requested R32 release must keep that old source deadline.
    const options: f.Options = if (point == .remaining_shorter_than_release)
        .{ .curve = curve, .fade_ticks = 125, .tail_frames = 625, .overlap_frames = 625 }
    else
        .{ .curve = curve };
    const files = try f.Files.create(options, configFor(curve));
    defer files.finish() catch unreachable;
    var oracle = try f.Oracle.decode(files.bytes);
    defer oracle.deinit();
    var evidence: f.PcmEvidence = .{};
    const initial = try begin(files, &oracle, &evidence);
    const run = files.run;
    const source_group = run.owner.active_group.?;
    const ticket = try prepareTarget(files, &oracle, sourceTimeline(initial), &evidence);
    const target = run.owner.pending.?.target_group.?;
    const onset = run.owner.pending.?.transition.?.cursor.phases.items[0].execute_frame;
    const duration = try options.fadeFrames();
    const fade_end = onset + duration;
    var timeline = sourceTimeline(initial);
    timeline.curve = curve;
    timeline.fade = duration;
    timeline.target_start = onset;
    try renderTo(files, &oracle, timeline, &evidence, switch (point) {
        .during_tail => onset + 32,
        .source_finishes_before_stop => fade_end - 32,
        .remaining_shorter_than_release => onset + 480,
    });
    const entered = try oneTerminal(run, ticket);
    try t.expect(entered == .executed);
    try onePhase(run, entered.executed);
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    const pending = run.owner.pending.?;
    const block = &(try run.control.scheduled.get(pending.block)).block;
    try t.expectEqual(@as(u16, 2), block.count);
    const stop_frame = block.start_frame;
    const release = rt.scheduler.default_profile.emergency_ramp_frames;
    try t.expectEqualDeep(target, block.commands[0].payload.group_stop.group);
    try t.expectEqualDeep(source_group, block.commands[1].payload.group_stop.group);
    try t.expect(block.commands[1].payload.group_stop.allow_crossfade_source_stop);
    // Stopping an explicit curved pair still requests ordinary linear release
    // for both actual group commands; it must not continue either trig curve.
    for (block.commands[0..block.count]) |command| {
        try t.expectEqual(.linear, command.payload.group_stop.release_curve);
        try t.expectEqual(release, command.payload.group_stop.release_frames);
    }
    var natural: ?rt.music_group.Terminal = null;
    if (point == .source_finishes_before_stop) {
        try t.expect(stop_frame > fade_end + 32);
        try checkedRender(files, &oracle, timeline, &evidence, 64);
        natural = (try run.control.musicGroupTerminal(source_group)) orelse return error.MissingSourceFadeTerminal;
        try t.expectEqual(fade_end, natural.?.boundary_frame);
        try t.expectEqual(@as(?u64, fade_end - 1), natural.?.last_sample_frame);
        // This Control collection is strictly between the source's real
        // terminal and both scheduled stop commands. It must retain the
        // exact source slot and stream windows still referenced by the block.
        try run.pump();
        try t.expectEqualDeep(pending.block, run.owner.pending.?.block);
        try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).pending_plans);
        try expectRetained(run, source_group);
        try t.expectEqualDeep(natural.?, (try run.control.musicGroupTerminal(source_group)).?);
        try t.expectEqual(@as(u32, 4), run.owner.generation.?.groupWindowCount(source_group));
        try t.expect((try run.control.scheduleResult(pending.block)) == null);
    } else {
        try t.expect(stop_frame > onset and stop_frame < fade_end);
        if (point == .remaining_shorter_than_release) {
            try t.expectEqual(@as(u64, 17), fade_end - stop_frame);
            try t.expect(fade_end - stop_frame < release);
        } else {
            try t.expectEqual(onset + 160, stop_frame);
            try t.expect(fade_end - stop_frame > release);
        }
    }
    try renderTo(files, &oracle, timeline, &evidence, stop_frame);
    timeline.emergency_stop = .{ .frame = stop_frame, .release_frames = release };
    // Previously these real post-stop samples were discarded. Every sample is
    // now compared against independent decoded PCM and the restarted f32 ramp,
    // including both different release endpoints and the first silent frame.
    try checkedRender(files, &oracle, timeline, &evidence, 64);
    const source_release = @min(@as(u64, release), fade_end -| stop_frame);
    try t.expectEqual(@as(usize, 64), evidence.emergency_frames);
    try t.expectEqual(@as(usize, @intCast(source_release)), evidence.source_release_frames);
    try t.expectEqual(@as(usize, release), evidence.target_release_frames);
    try t.expectEqual(@as(usize, 1), evidence.first_emergency);
    try t.expectEqual(@as(usize, @intFromBool(source_release != 0)), evidence.last_source_release);
    try t.expectEqual(@as(usize, 1), evidence.last_target_release);
    try t.expectEqual(@as(usize, 1), evidence.first_silent);
    const result = (try run.control.scheduleResult(pending.block)) orelse return error.MissingStopResult;
    try t.expectEqual(@as(u16, 2), result.count);
    for (result.receipts[0..result.count]) |record| {
        try t.expectEqual(.success, record.result);
        try t.expectEqual(stop_frame, record.executed_frame);
    }
    const source_terminal = (try run.control.musicGroupTerminal(source_group)).?;
    const target_terminal = (try run.control.musicGroupTerminal(target)).?;
    if (natural) |prior| {
        try t.expectEqualDeep(prior, source_terminal);
    } else {
        try t.expectEqual(stop_frame + source_release, source_terminal.boundary_frame);
        try t.expectEqual(@as(?u64, stop_frame + source_release - 1), source_terminal.last_sample_frame);
    }
    try t.expectEqual(stop_frame + release, target_terminal.boundary_frame);
    try t.expectEqual(@as(?u64, stop_frame + release - 1), target_terminal.last_sample_frame);
    try t.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
    try run.pump();
    try waitStopped(files);
    const stopped = try oneTerminal(run, stop);
    try t.expect(stopped == .executed);
    try t.expectEqual(stop_frame, stopped.executed.effective_frame);
    try onePhase(run, stopped.executed);
}

test "public crossfade dual stop retains outgoing source through its intervening natural fade terminal" {
    try exerciseDualStop(.linear, .during_tail);
    try exerciseDualStop(.linear, .source_finishes_before_stop);
}

test "public equal-power dual emergency stop restarts both linear ramps at nontrivial curved gains" {
    try exerciseDualStop(.equal_power, .during_tail);
}

test "public equal-power emergency stop keeps the shorter old source deadline and target release" {
    try exerciseDualStop(.equal_power, .remaining_shorter_than_release);
}

test "public equal-power dual stop preserves a natural terminal and source custody before execution" {
    try exerciseDualStop(.equal_power, .source_finishes_before_stop);
}

const ObservationRace = struct {
    files: *f.Files,
    oracle: *const f.Oracle,
    timeline: f.Timeline,
    evidence: *f.PcmEvidence,
    issued_id: ?u64 = null,
    failure: ?anyerror = null,
    fn hook(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
        const self: *ObservationRace = @ptrCast(@alignCast(raw));
        if (stage != .before_crossfade_source_observation or self.issued_id != null) return;
        self.issued_id = self.files.run.owner.generation.?.scratch_plan.?.plan_id;
        // Real Render progresses after Planner verifyPcm and before its coherent
        // source observation. This changes frames, not an injected ready flag.
        checkedRender(self.files, self.oracle, self.timeline, self.evidence, 32) catch |err| {
            self.failure = err;
        };
    }
};

test "public crossfade retries a fresh plan after one real post-proof source observation race" {
    try exerciseObservationRace(.linear);
}

test "public equal-power source observation race preserves strict prefetch and retries fresh plan" {
    try exerciseObservationRace(.equal_power);
}

fn exerciseObservationRace(curve: f.Curve) !void {
    const files = try f.Files.create(.{ .curve = curve }, configFor(curve));
    defer files.finish() catch unreachable;
    var oracle = try f.Oracle.decode(files.bytes);
    defer oracle.deinit();
    var evidence: f.PcmEvidence = .{};
    const initial = try begin(files, &oracle, &evidence);
    const run = files.run;
    const timeline = sourceTimeline(initial);
    // Real refill/accept/visibility cycles establish ample original-source PCM.
    for (0..8) |_| try renderTo(files, &oracle, timeline, &evidence, run.renderer.renderFrame() + 32);
    const source_group = run.owner.active_group.?;
    const groups_before = run.control.next_group_generation;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    var race: ObservationRace = .{ .files = files, .oracle = &oracle, .timeline = timeline, .evidence = &evidence };
    run.owner.test_tick_hook = .{ .context = &race, .call = ObservationRace.hook };
    defer run.owner.test_tick_hook = null;
    var raced_failures: usize = 0;
    for (0..16) |_| {
        try files.workerDrain();
        const issued_before = race.issued_id;
        const frame_before = run.renderer.renderFrame();
        const result = run.pump();
        if (race.failure) |err| return err;
        if (race.issued_id != null) {
            try t.expect(issued_before == null);
            try t.expectEqual(frame_before + 32, run.renderer.renderFrame());
            // The real Render step invalidates this tick's previously accepted
            // prefetch frame after its plan was deferred. Keep the existing
            // strict prefetch error: effects already performed aren't undone.
            try t.expectError(error.InvalidState, result);
            raced_failures += 1;
            break;
        }
        try result; // An InvalidState outside that exact raced tick still fails.
        try checkedRender(files, &oracle, timeline, &evidence, 32);
    }
    try t.expectEqual(@as(usize, 1), raced_failures);
    const rejected_plan = race.issued_id orelse return error.MissingObservationRace;
    run.owner.test_tick_hook = null;
    try t.expect(run.owner.pending == null and run.owner.preparing != null);
    try t.expect(run.owner.preparing.?.plan_id > rejected_plan);
    try t.expectEqual(groups_before, run.control.next_group_generation);
    try t.expectEqualDeep(source_group, run.owner.active_group.?);
    try t.expect((try run.control.musicGroupTerminal(source_group)) == null);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try waitPrepared(files, &oracle, timeline, &evidence);
    try t.expect(run.owner.pending.?.token.plan_id.value() > rejected_plan);
    try t.expectEqual(groups_before + 1, run.control.next_group_generation);
    try completeTarget(files, &oracle, initial, &evidence, ticket);
}

test "public crossfade cancellation retains a real blocked target Worker until late return and complete drain" {
    try exerciseBlockedTargetCancellation(.linear);
}

test "public equal-power cancellation retains blocked Worker custody through complete drain" {
    try exerciseBlockedTargetCancellation(.equal_power);
}

fn exerciseBlockedTargetCancellation(curve: f.Curve) !void {
    const files = try f.Files.create(.{ .curve = curve }, configFor(curve));
    defer files.finish() catch unreachable;
    // The persistent Worker owns every call from initial load onward.
    try files.enableWorkerThread();
    var oracle = try f.Oracle.decode(files.bytes);
    defer oracle.deinit();
    var evidence: f.PcmEvidence = .{};
    _ = try begin(files, &oracle, &evidence);
    const run = files.run;
    const groups_before = run.control.next_group_generation;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    var barrier: f.ReadBarrier = .{ .selection = .{ .request_id = ticket.request_id, .layer_id = f.target_layer_ids[3] } };
    try files.blockRead(&barrier);
    var released = false;
    defer if (!released) files.releaseRead(&barrier) catch unreachable;
    try t.expect(barrier.entered.load(.acquire));
    try t.expect(run.owner.pending == null and run.owner.preparing != null);
    const service = run.owner.owned_streaming.?;
    const job_index = for (service.jobs, 0..) |job, index| {
        if (job.state.load(.acquire) == .running and job.descriptor.group == ticket.request_id and job.descriptor.layer == f.target_layer_ids[3]) break index;
    } else return error.MissingBlockedTargetJob;
    const descriptor = service.jobs[job_index].descriptor;
    const handle = service.jobs[job_index].handle;
    const ordinal = service.jobs[job_index].ordinal;

    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    // Never call step/workerDrain while this real provider callback is held.
    // Stop executes from Control/Render alone; the read still owns its job.
    const pcm = try files.render(512);
    defer a.free(pcm);
    try run.pump();
    try t.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
    for (pcm[pcm.len - 128 ..]) |sample| try t.expectEqual(@as(f32, 0), sample);
    try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(groups_before, run.control.next_group_generation);
    var accepted = [_]usize{ 0, 0 };
    var terminals = [_]usize{ 0, 0 };
    var stopped: ?music.PhaseReceipt = null;
    while (try run.owner.pollReceiptV1()) |receipt| {
        const index: usize = if (std.meta.eql(receipt.ticket, ticket)) 0 else 1;
        if (index == 1) try t.expectEqual(stop, receipt.ticket);
        if (receipt.event == .accepted) {
            accepted[index] += 1;
        } else {
            terminals[index] += 1;
            if (index == 0) {
                try t.expect(receipt.event.terminal == .rejected);
                try t.expectEqual(.cancelled, receipt.event.terminal.rejected);
            } else {
                try t.expect(receipt.event.terminal == .executed);
                stopped = receipt.event.terminal.executed;
            }
        }
    }
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &accepted);
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &terminals);
    // Cold cancellation had no published target phase. Only the actual stop
    // phase exists; inventing a cancelled target token would conceal that fact.
    try onePhase(run, stopped orelse return error.MissingExecutedStop);
    try t.expect(run.owner.worker_guard.load(.acquire));
    try t.expect((try run.owner.drainStatusV1()).worker_active);
    try t.expect(run.owner.generation.?.requestWindowCount(ticket.request_id) > 0);
    try t.expectEqual(.running, service.jobs[job_index].state.load(.acquire));
    try t.expectEqualDeep(descriptor, service.jobs[job_index].descriptor);
    try t.expectEqualDeep(handle, service.jobs[job_index].handle);
    try t.expectEqual(ordinal, service.jobs[job_index].ordinal);
    const slot = &service.slots[handle.index];
    try t.expect(slot.occupied and slot.cancel.load(.acquire));
    try t.expectEqual(handle.generation, slot.generation);
    try t.expectEqual(@as(?u16, @intCast(job_index)), slot.pending_job);
    var retained_window = false;
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.request_id != ticket.request_id or window.binding.layer != f.target_layer_ids[3]) continue;
        try t.expectEqualDeep(handle, window.binding.handle);
        try t.expect(window.retiring);
        retained_window = true;
    };
    try t.expect(retained_window);
    try t.expectEqual(@as(usize, 0), files.closes);

    try files.releaseRead(&barrier);
    released = true;
    try t.expect(!run.owner.worker_guard.load(.acquire));
    try t.expect(service.jobs[job_index].state.load(.acquire) != .running);
    var drained = false;
    for (0..16) |_| {
        try files.step(32);
        const status = try run.owner.drainStatusV1();
        if (status.active_music_groups + status.retired_music_groups + status.pending_plans + status.prepared_stream_windows + status.in_flight_requests + status.queued_requests + status.live_instances == 0) {
            drained = true;
            break;
        }
    }
    try t.expect(drained);
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.requestWindowCount(ticket.request_id));
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    // Files.finish performs the real shutdown/close path, checks all four
    // provider files close and destroys only with zero sample/instance custody.
}
