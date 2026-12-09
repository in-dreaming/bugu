//! Resident hard-cut fill slice only: ordinary authored source to public V1
//! owner, real scheduler receipts and RuntimeOfflineBackend PCM. No streaming fills,
//! overlap/tails, hot reload, capture/restore or complete R14-B claim.
const std = @import("std");
const f = @import("sme-runtime-resident-fills-fixture");
const music = f.music;
const rt = f.audio.runtime;
const t = std.testing;
const a = t.allocator;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");

const Phases = struct {
    items: [16]music.PhaseReceipt = undefined,
    count: usize = 0,
    fn collect(self: *Phases, run: *f.Run) !void {
        while (try run.owner.pollPhaseReceiptV1()) |phase| {
            if (self.count == self.items.len) return error.TooManyPhases;
            self.items[self.count] = phase;
            self.count += 1;
        }
    }
};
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
    return terminal orelse error.MissingTerminal;
}
fn expectPair(run: *f.Run, original: Ticket, interruption: Ticket, original_executed: bool) !void {
    var accepted = [_]usize{ 0, 0 };
    var terminal = [_]usize{ 0, 0 };
    while (try run.owner.pollReceiptV1()) |receipt| {
        const index: usize = if (std.meta.eql(receipt.ticket, original)) 0 else 1;
        if (index == 1) try t.expectEqual(interruption, receipt.ticket);
        if (receipt.event == .accepted) {
            accepted[index] += 1;
        } else {
            terminal[index] += 1;
            if (index == 0 and !original_executed) {
                try t.expect(receipt.event.terminal == .rejected);
                try t.expectEqual(.cancelled, receipt.event.terminal.rejected);
            } else try t.expect(receipt.event.terminal == .executed);
        }
    }
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &accepted);
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &terminal);
}
fn preparedGroups(run: *f.Run) usize {
    var count: usize = 0;
    for (&run.control.prepared_groups) |*group| count += @intFromBool(group.occupied);
    return count;
}
fn groupCredits(run: *f.Run) usize {
    var count: usize = 0;
    for (run.owner.group_generation_credits) |credit| count += @intFromBool(credit != null);
    return count;
}
fn advanceAndPump(run: *f.Run, frames: u32) !void {
    try f.advance(run, frames);
    try run.pump();
}
fn expectSfx(run: *f.Run, instance: rt.InstanceHandle) !void {
    try t.expect(run.control.desired[instance.index].active);
    try t.expect(run.control.desired[instance.index].instance.eql(instance));
    const pcm = try run.render(256);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0.001);
    try run.pump();
}
fn expectEnteredLayers(run: *f.Run, phase: music.PhaseReceipt, segment: music.SegmentId) !void {
    var layers: usize = 0;
    for (run.owner.scheduleRecords()) |entry| {
        if (entry != .event) continue;
        const event = entry.event;
        if (event.kind != .layer or event.plan_id != phase.token.plan_id.value() or event.phase_id != phase.token.phase_id.value() or event.source_segment != segment.value()) continue;
        try t.expectEqual(phase.effective_frame, event.executed_frame);
        try t.expectEqual(phase.effective_frame, event.planned_frame);
        try t.expectEqual(@as(u64, 0), event.cursor);
        try t.expectEqual(.success, event.result);
        layers += 1;
    }
    try t.expectEqual(@as(usize, f.music_stems), layers);
}

fn pausedFill() !*f.Run {
    return pausedFillAt(1, .integrated);
}
fn pausedFillAt(fill: usize, driver: f.Driver) !*f.Run {
    const run = try f.create(.{}, driver);
    errdefer run.finish() catch unreachable;
    try pauseRunInFill(run, fill);
    return run;
}
fn pauseRunInFill(run: *f.Run, fill: usize) !void {
    const initial = try f.start(run);
    a.free(initial);
    const original = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    try f.renderTo(run, f.start_frame + f.bar_frames * fill + 64);
    try run.pump();
    const pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    for (0..4) |_| try advanceAndPump(run, 256);
    const status = try run.owner.snapshotV1();
    try t.expectEqual(.paused, status.state);
    try t.expectEqual(f.segments[fill], status.rendering_segment);
    try t.expectEqual(f.state_source, status.committed_state);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).pending_plans);
    try t.expectEqual(@as(u32, 1), run.owner.generation.?.pending_plan_leases);
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    try expectPair(run, original, pause, false);
    try f.clearReceipts(run);
}

test "resident zero one and two authored fill routes execute exact phases PCM and target-only commitment" {
    for ([_]f.Driver{ .resident_split, .integrated }) |driver| {
        for ([_]f.Sync{ .next_bar, .authored_exit_cue }) |sync| {
            for ([_]u2{ 0, 1, 2 }) |fills| {
                const run = try f.create(.{ .fills = fills, .sync = sync }, driver);
                defer run.finish() catch unreachable;
                const initial = try f.start(run);
                defer a.free(initial);
                try t.expectEqual(@as(f32, 0), f.peak(initial[0 .. f.start_frame * 2]));
                const reference = initial[f.start_frame * 2 ..][0 .. 64 * 2];
                try t.expect(f.peak(reference) > 0.005);
                const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
                try run.pump();
                try t.expectEqual(@as(usize, fills) + 2, preparedGroups(run));
                var phases: Phases = .{};
                var predecessor = run.owner.active_group.?;
                var retired: [3]rt.GroupHandle = undefined;
                for (0..@as(usize, fills) + 1) |index| {
                    const frame = f.start_frame + f.bar_frames * (index + 1);
                    try f.renderTo(run, frame);
                    try run.pump();
                    try phases.collect(run);
                    try t.expectEqual(index, phases.count);
                    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
                    const pcm = try run.render(64);
                    defer a.free(pcm);
                    // The source and all destinations start from cursor zero.
                    // Gain-ratio comparison uses actual earlier source PCM,
                    // independent of the scheduler's observed effective frame.
                    const segment: usize = if (index < fills) index + 1 else 3;
                    const ratio = std.math.pow(f32, 10, (f.gains_db[segment] - f.gains_db[0]) / 20);
                    for (reference, pcm) |before, after| try t.expectApproxEqAbs(before * ratio, after, 0.00001);
                    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
                    try run.pump();
                    try phases.collect(run);
                    try t.expectEqual(index + 1, phases.count);
                    const actual = phases.items[index];
                    try t.expectEqual(.executed, actual.outcome);
                    try t.expectEqual(frame, actual.effective_frame);
                    if (index > 0) {
                        try t.expectEqual(phases.items[0].token.plan_id, actual.token.plan_id);
                        try t.expect(actual.token.phase_id.value() > phases.items[index - 1].token.phase_id.value());
                    }
                    const status = try run.owner.snapshotV1();
                    try t.expectEqual(f.segments[segment], status.rendering_segment);
                    try t.expectEqual(if (index < fills) f.state_source else f.state_target, status.committed_state);
                    try t.expectEqual(if (index < fills) f.segments[0] else f.segments[3], status.committed_segment);
                    try t.expectEqual(index < fills, status.pending);
                    retired[index] = predecessor;
                    if (index < fills) {
                        // The completed predecessor still belongs to this
                        // immutable multi-phase block. Actual lower references
                        // and full-handle generation credit must survive until
                        // block terminal collection releases those commands.
                        const slot = &run.control.prepared_groups[predecessor.index];
                        try t.expect(slot.occupied);
                        try t.expectEqual(predecessor.generation, slot.generation);
                        try t.expect(slot.references > 0);
                        const ended = (try run.control.musicGroupTerminal(predecessor)).?;
                        try t.expect(ended.group.eql(predecessor));
                        try t.expectEqual(.stopped, ended.reason);
                        try t.expectEqual(frame, ended.boundary_frame);
                        var referenced = false;
                        for (run.owner.pending.?.transition.?.referenced_groups) |entry| {
                            if (entry) |handle| referenced = referenced or handle.eql(predecessor);
                        }
                        try t.expect(referenced);
                        try t.expect(run.owner.group_generation_credits[predecessor.index].?.group.eql(predecessor));
                    }
                    predecessor = run.owner.active_group.?;
                    try t.expectEqual(@as(usize, f.music_stems), run.renderer.activeVoiceCount());
                    const observed = try run.control.musicVoiceObservation(run.owner.active_group.?);
                    try t.expectEqual(@as(u64, 64), observed.cursor);
                    try t.expectEqual(f.music_stems, observed.layer_count);
                    try expectEnteredLayers(run, actual, f.segments[segment]);
                }
                const done = try oneTerminal(run, ticket);
                try t.expect(done == .executed);
                try t.expectEqual(phases.items[phases.count - 1], done.executed);
                try advanceAndPump(run, 256);
                try t.expect((try run.owner.pollReceiptV1()) == null);
                try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
                try t.expectEqual(@as(usize, 1), preparedGroups(run));
                try t.expectEqual(@as(usize, 1), groupCredits(run));
                for (retired[0 .. @as(usize, fills) + 1]) |handle| {
                    const slot = &run.control.prepared_groups[handle.index];
                    try t.expect(!slot.occupied or slot.generation != handle.generation);
                    if (run.owner.group_generation_credits[handle.index]) |credit| try t.expect(!credit.group.eql(handle));
                }
                try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
            }
        }
    }
}

fn interruptFill(driver: f.Driver, fill: usize, pause: bool, late_collection: bool) !void {
    const run = try f.create(.{}, driver);
    defer run.finish() catch unreachable;
    const initial = try f.start(run);
    a.free(initial);
    const instance = try f.startSfx(run);
    const original = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    const old_plan = run.owner.pending.?.token.plan_id;
    const old_epoch = (try run.owner.snapshotV1()).transport_epoch;
    const reached = f.start_frame + f.bar_frames * fill + 64;
    try f.renderTo(run, reached);
    if (!late_collection) {
        try run.pump();
        const status = try run.owner.snapshotV1();
        try t.expectEqual(f.segments[fill], status.rendering_segment);
        try t.expectEqual(f.state_source, status.committed_state);
    } else try t.expectEqual(f.segments[0], (try run.owner.snapshotV1()).rendering_segment);
    // Even in the late case, this pump must collect the real fill prefix before
    // choosing the group to pause/stop and cancelling only its unexecuted tail.
    const interruption = try run.owner.submitV1(run.bank.?, if (pause) .pause else .{ .stop = .emergency_ramp });
    try run.pump();
    for (0..4) |_| try advanceAndPump(run, 256);
    const settled = try run.owner.snapshotV1();
    try t.expectEqual(if (pause) music.MusicRuntimeState.paused else music.MusicRuntimeState.ready, settled.state);
    try t.expectEqual(f.state_source, settled.committed_state);
    const group = run.owner.active_group;
    const frozen = if (pause) try run.control.musicVoiceObservation(group.?) else null;
    if (pause) {
        try t.expectEqual(f.segments[fill], settled.rendering_segment);
        try t.expect(frozen.?.paused);
    }
    // Pass every old phase time: no retained immutable suffix may resurrect.
    try f.renderTo(run, f.start_frame + f.bar_frames * 4);
    try run.pump();
    if (frozen) |before| {
        const after = try run.control.musicVoiceObservation(group.?);
        try t.expect(after.paused);
        try t.expectEqual(before.cursor, after.cursor);
        try t.expectEqual(before.loop_epoch, after.loop_epoch);
        for (before.layers[0..before.layer_count], after.layers[0..after.layer_count]) |x, y| try t.expectEqual(x.sample_reads, y.sample_reads);
    }
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try expectPair(run, original, interruption, false);
    try expectSfx(run, instance);
    var phases: Phases = .{};
    try phases.collect(run);
    var prefix: usize = 0;
    for (phases.items[0..phases.count]) |phase| {
        if (phase.token.plan_id == old_plan and phase.outcome == .executed) {
            try t.expectEqual(f.start_frame + f.bar_frames * (prefix + 1), phase.effective_frame);
            prefix += 1;
        }
    }
    try t.expectEqual(fill, prefix);
    if (!pause) {
        try t.expectEqual(@as(usize, 0), preparedGroups(run));
        try t.expectEqual(@as(usize, 0), groupCredits(run));
        try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
        try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).live_instances);
        return;
    }

    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try advanceAndPump(run, 256);
    const resumed = try oneTerminal(run, resume_ticket);
    try t.expect(resumed == .executed);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expect((try run.owner.snapshotV1()).transport_epoch > old_epoch);
    // The old public request remains terminal. Resume has its own terminal at
    // its actual phase; the rebuilt route is internal and commits only at target.
    var continuation: Phases = .{};
    try continuation.collect(run);
    for (0..24) |_| try advanceAndPump(run, 256);
    try continuation.collect(run);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(f.segments[3], (try run.owner.snapshotV1()).rendering_segment);
    try t.expect((try run.owner.pollReceiptV1()) == null);
    var rebuilt_entries: usize = 0;
    var target_seen = false;
    for (continuation.items[0..continuation.count]) |phase| {
        if (phase.token.plan_id == resumed.executed.token.plan_id or phase.outcome != .executed) continue;
        try t.expect(phase.token.plan_id.value() > old_plan.value());
        try t.expect(phase.token.transport_epoch.value() > old_epoch);
        const remaining = f.bar_frames - frozen.?.cursor;
        try t.expectEqual(resumed.executed.effective_frame + remaining + f.bar_frames * rebuilt_entries, phase.effective_frame);
        const segment: usize = if (fill == 1 and rebuilt_entries == 0) 2 else 3;
        try expectEnteredLayers(run, phase, f.segments[segment]);
        target_seen = target_seen or segment == 3;
        rebuilt_entries += 1;
    }
    try t.expectEqual(@as(usize, 3) - fill, rebuilt_entries);
    try t.expect(target_seen);
    try expectSfx(run, instance);
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    try t.expectEqual(@as(usize, 1), groupCredits(run));
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
}

test "resident stop after either fill cancels only the real suffix and leaves SFX playing" {
    for ([_]f.Driver{ .resident_split, .integrated }) |driver| {
        for ([_]usize{ 1, 2 }) |fill| {
            try interruptFill(driver, fill, false, false);
            try interruptFill(driver, fill, false, true);
        }
    }
}
test "resident pause after either fill freezes its cursor and resume replans a new suffix from that fill" {
    for ([_]f.Driver{ .resident_split, .integrated }) |driver| {
        for ([_]usize{ 1, 2 }) |fill| {
            try interruptFill(driver, fill, true, false);
            try interruptFill(driver, fill, true, true);
        }
    }
}

test "pause before any fill executes cancels the future route and resume does not revive that desire" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    const initial = try f.start(run);
    a.free(initial);
    const original = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    const pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    for (0..4) |_| try advanceAndPump(run, 256);
    try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    try t.expectEqual(f.segments[0], (try run.owner.snapshotV1()).rendering_segment);
    try expectPair(run, original, pause, false);
    try f.clearReceipts(run);
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try advanceAndPump(run, 256);
    try t.expect((try oneTerminal(run, resume_ticket)) == .executed);
    try f.renderTo(run, f.start_frame + f.bar_frames * 4);
    try run.pump();
    try t.expectEqual(.playing, (try run.owner.snapshotV1()).state);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(f.segments[0], (try run.owner.snapshotV1()).rendering_segment);
    try t.expect(!(try run.owner.snapshotV1()).pending);
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    try t.expectEqual(@as(usize, 1), groupCredits(run));
    try t.expect((try run.owner.pollReceiptV1()) == null);
}

test "resume without an authored continuation from the confirmed fill performs a real controlled music stop" {
    const run = try f.create(.{ .continue_after_a = false }, .integrated);
    defer run.finish() catch unreachable;
    const initial = try f.start(run);
    a.free(initial);
    const instance = try f.startSfx(run);
    const original = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    try f.renderTo(run, f.start_frame + f.bar_frames + 64);
    try run.pump();
    try t.expectEqual(f.segments[1], (try run.owner.snapshotV1()).rendering_segment);
    const pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    for (0..4) |_| try advanceAndPump(run, 256);
    try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    try expectPair(run, original, pause, false);
    try f.clearReceipts(run);
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    for (0..8) |_| {
        try f.advance(run, 256);
        run.pump() catch |err| switch (err) {
            error.TransitionNotFound => {},
            else => return err,
        };
    }
    const resumed = try oneTerminal(run, resume_ticket);
    try t.expect(resumed == .executed);
    const status = try run.owner.snapshotV1();
    try t.expectEqual(.ready, status.state);
    try t.expectEqual(f.state_source, status.committed_state);
    try t.expectEqual(f.segments[0], status.committed_segment);
    try t.expect(!status.rendering_segment.isValid());
    try t.expectEqual(.transition_not_found, (try run.owner.drainStatusV1()).last_error.?);
    try t.expectEqual(@as(usize, 0), preparedGroups(run));
    try t.expectEqual(@as(usize, 0), groupCredits(run));
    try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
    var phases: Phases = .{};
    try phases.collect(run);
    try t.expectEqual(@as(usize, 2), phases.count);
    try t.expectEqual(resumed.executed, phases.items[0]);
    try t.expectEqual(.executed, phases.items[1].outcome);
    try t.expect(phases.items[1].effective_frame > phases.items[0].effective_frame);
    try t.expect(phases.items[1].token.plan_id.value() > phases.items[0].token.plan_id.value());
    // Cross the cancelled target's original time after physical cleanup.
    try f.renderTo(run, f.start_frame + f.bar_frames * 4);
    try run.pump();
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try expectSfx(run, instance);
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
}

test "stop while a fill continuation is paused releases its retained generation credit" {
    const run = try pausedFill();
    defer run.finish() catch unreachable;
    const instance = try f.startSfx(run);
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    for (0..4) |_| try advanceAndPump(run, 256);
    try t.expect((try oneTerminal(run, stop)) == .executed);
    try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).pending_plans);
    try t.expectEqual(@as(usize, 0), preparedGroups(run));
    try t.expectEqual(@as(usize, 0), groupCredits(run));
    try f.renderTo(run, f.start_frame + f.bar_frames * 4);
    try run.pump();
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try expectSfx(run, instance);
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
}

test "a newer pause after real resume but before collection preserves continuation for a second resume" {
    const run = try pausedFill();
    defer run.finish() catch unreachable;
    const group = run.owner.active_group.?;
    const first_resume = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try f.advance(run, 256);
    // Actual Render has resumed this same fill; Control still exposes pause.
    try t.expect(!(try run.control.musicVoiceObservation(group)).paused);
    try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    const next_pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    for (0..4) |_| try advanceAndPump(run, 256);
    try expectPair(run, first_resume, next_pause, true);
    const paused = try run.owner.snapshotV1();
    const frozen = try run.control.musicVoiceObservation(group);
    try t.expectEqual(.paused, paused.state);
    try t.expectEqual(f.segments[1], paused.rendering_segment);
    try t.expectEqual(f.state_source, paused.committed_state);
    try t.expect(frozen.paused);
    try t.expectEqual(@as(u32, 1), run.owner.generation.?.pending_plan_leases);
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    var first_phases: Phases = .{};
    try first_phases.collect(run);
    try t.expectEqual(@as(usize, 2), first_phases.count);
    for (first_phases.items[0..2]) |phase| try t.expectEqual(.executed, phase.outcome);
    try t.expect(first_phases.items[1].effective_frame > first_phases.items[0].effective_frame);

    const second_resume = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try advanceAndPump(run, 256);
    const resumed = try oneTerminal(run, second_resume);
    try t.expect(resumed == .executed);
    const newest_epoch = (try run.owner.snapshotV1()).transport_epoch;
    try t.expect(newest_epoch > paused.transport_epoch);
    for (0..24) |_| try advanceAndPump(run, 256);
    const status = try run.owner.snapshotV1();
    try t.expectEqual(f.state_target, status.committed_state);
    try t.expectEqual(f.segments[3], status.rendering_segment);
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    try t.expectEqual(@as(usize, 1), groupCredits(run));
    var final_phases: Phases = .{};
    try final_phases.collect(run);
    try t.expectEqual(@as(usize, 3), final_phases.count);
    try t.expectEqual(resumed.executed, final_phases.items[0]);
    for (final_phases.items[1..3], 0..) |phase, index| {
        try t.expectEqual(.executed, phase.outcome);
        try t.expectEqual(newest_epoch, phase.token.transport_epoch.value());
        try t.expect(phase.token.plan_id.value() > resumed.executed.token.plan_id.value());
        try t.expectEqual(resumed.executed.effective_frame + f.bar_frames - frozen.cursor + f.bar_frames * index, phase.effective_frame);
        try expectEnteredLayers(run, phase, f.segments[index + 2]);
    }
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
}

test "pause cancels an unexecuted retained-fill resume without inventing a pause phase and later resume continues once" {
    const run = try pausedFill();
    defer run.finish() catch unreachable;
    const group = run.owner.active_group.?;
    const before = try run.control.musicVoiceObservation(group);
    const prior_epoch = (try run.owner.snapshotV1()).transport_epoch;
    const first_resume = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    // Publication has happened, but there has been no Render call to execute
    // the resume. The newer pause must acquire real cancellation of that block.
    try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    try t.expect((try run.control.musicVoiceObservation(group)).paused);
    const next_pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    for (0..4) |_| try advanceAndPump(run, 256);
    var accepted = [_]usize{ 0, 0 };
    var terminals = [_]usize{ 0, 0 };
    while (try run.owner.pollReceiptV1()) |receipt| {
        const index: usize = if (std.meta.eql(receipt.ticket, first_resume)) 0 else 1;
        if (index == 1) try t.expectEqual(next_pause, receipt.ticket);
        if (receipt.event == .accepted) {
            accepted[index] += 1;
        } else {
            terminals[index] += 1;
            if (index == 0) {
                try t.expect(receipt.event.terminal == .rejected);
                try t.expectEqual(.cancelled, receipt.event.terminal.rejected);
            } else try t.expect(receipt.event.terminal == .unchanged);
        }
    }
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &accepted);
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &terminals);
    const after = try run.control.musicVoiceObservation(group);
    try t.expect(after.paused);
    try t.expectEqual(before.cursor, after.cursor);
    try t.expectEqual(before.loop_epoch, after.loop_epoch);
    try t.expectEqual(before.transport_epoch, after.transport_epoch);
    for (before.layers[0..before.layer_count], after.layers[0..after.layer_count]) |x, y| try t.expectEqual(x.sample_reads, y.sample_reads);
    const paused = try run.owner.snapshotV1();
    try t.expectEqual(.paused, paused.state);
    try t.expectEqual(prior_epoch, paused.transport_epoch);
    try t.expectEqual(f.segments[1], paused.rendering_segment);
    try t.expectEqual(f.state_source, paused.committed_state);
    try t.expectEqual(@as(u32, 1), run.owner.generation.?.pending_plan_leases);
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    var cancelled: Phases = .{};
    try cancelled.collect(run);
    try t.expectEqual(@as(usize, 1), cancelled.count);
    try t.expectEqual(.cancelled, cancelled.items[0].outcome);

    const second_resume = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try advanceAndPump(run, 256);
    const resumed = try oneTerminal(run, second_resume);
    try t.expect(resumed == .executed);
    const newest_epoch = (try run.owner.snapshotV1()).transport_epoch;
    try t.expect(newest_epoch > prior_epoch);
    for (0..24) |_| try advanceAndPump(run, 256);
    var continued: Phases = .{};
    try continued.collect(run);
    try t.expectEqual(@as(usize, 3), continued.count);
    try t.expectEqual(resumed.executed, continued.items[0]);
    for (continued.items[1..3], 0..) |phase, index| {
        try t.expectEqual(.executed, phase.outcome);
        try t.expectEqual(newest_epoch, phase.token.transport_epoch.value());
        try t.expect(phase.token.plan_id.value() > resumed.executed.token.plan_id.value());
        try t.expectEqual(resumed.executed.effective_frame + f.bar_frames - before.cursor + f.bar_frames * index, phase.effective_frame);
        try expectEnteredLayers(run, phase, f.segments[index + 2]);
    }
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(f.segments[3], (try run.owner.snapshotV1()).rendering_segment);
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    try t.expectEqual(@as(usize, 1), groupCredits(run));
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
}

test "shutdown while a fill continuation is paused drains its retained generation and all groups" {
    const run = try pausedFill();
    var finished = false;
    defer if (!finished) run.finish() catch unreachable;
    try run.owner.shutdown();
    for (0..8) |_| try advanceAndPump(run, 256);
    const draining = try run.owner.drainStatusV1();
    try t.expectEqual(@as(u32, 0), draining.pending_plans);
    try t.expectEqual(@as(u32, 0), draining.in_flight_requests);
    try t.expectEqual(@as(u32, 0), draining.active_music_groups);
    try t.expectEqual(@as(u32, 0), draining.retired_music_groups);
    if (run.owner.generation) |generation| try t.expectEqual(@as(u32, 0), generation.pending_plan_leases);
    try t.expectEqual(@as(usize, 0), preparedGroups(run));
    try t.expectEqual(@as(usize, 0), groupCredits(run));
    try f.clearReceipts(run);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
    try run.finish();
    finished = true;
}

test "late Control collection keeps executed two-fill target terminal when pause arrives after target PCM" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    const initial = try f.start(run);
    a.free(initial);
    const original = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    try f.renderTo(run, f.start_frame + f.bar_frames * 3 + 64);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    const pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    for (0..4) |_| try advanceAndPump(run, 256);
    try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(f.segments[3], (try run.owner.snapshotV1()).rendering_segment);
    try expectPair(run, original, pause, true);
    var phases: Phases = .{};
    try phases.collect(run);
    try t.expectEqual(@as(usize, 4), phases.count);
    for (phases.items[0..3], 0..) |phase, index| {
        try t.expectEqual(.executed, phase.outcome);
        try t.expectEqual(f.start_frame + f.bar_frames * (index + 1), phase.effective_frame);
        try expectEnteredLayers(run, phase, f.segments[index + 1]);
    }
}

test "real scheduler exhaustion after all destination preparation publishes no fill and returns every group credit" {
    const run = try f.create(.{}, .resident_split);
    defer run.finish() catch unreachable;
    const initial = try f.start(run);
    a.free(initial);
    // Fill the actual scheduler with one real, fully prepared multipart plan.
    // No part is submitted or given a manufactured execution result. Reusing
    // the previous plan ID with a higher epoch leaves the owner's next ID valid.
    var blocks: [rt.scheduler.block_capacity]rt.scheduler.Handle = undefined;
    var count: usize = 0;
    var released = false;
    defer if (!released and count != 0) {
        _ = run.control.cancelSchedule(.{ .target = blocks[0], .requested_frame = run.renderer.renderFrame() }) catch unreachable;
        for (blocks[0..count]) |block| run.control.releaseSchedule(block) catch unreachable;
    };
    const status = try run.owner.snapshotV1();
    for (&blocks, 0..) |*block, index| {
        const frame: u64 = 100_000 + index;
        const command: rt.ScheduledCommand = .{
            .identity = .{
                .command_id = index + 1,
                .token = .{ .context = @enumFromInt(status.context), .transport_epoch = @enumFromInt(status.transport_epoch), .asset_generation = @enumFromInt(run.bank.?.asset_generation), .plan_id = @enumFromInt(run.owner.next_plan_id - 1), .plan_epoch = @enumFromInt(2), .phase_id = @enumFromInt(index + 1) },
                .phase_order = @intCast(index),
                .execute_frame = frame,
                .group_id = index + 1,
            },
            .payload = .{ .bus = .{ .bus = .sfx, .gain = 1, .ramp_frames = 0 } },
        };
        block.* = try run.control.prepareSchedulePart(frame, frame + 1, &.{command}, rt.scheduler.block_capacity);
        count += 1;
    }
    const groups_before = run.control.next_group_generation;
    const batches_before = run.control.scheduled.next_batch_id;
    const request = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try t.expectError(error.CommandQueueFull, run.pump());
    try t.expectEqual(groups_before + 3, run.control.next_group_generation);
    try t.expectEqual(batches_before, run.control.scheduled.next_batch_id);
    try t.expect(run.owner.pending == null);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    const rejected = try oneTerminal(run, request);
    try t.expect(rejected == .rejected);
    try t.expectEqual(.command_queue_full, rejected.rejected);
    _ = try run.control.cancelSchedule(.{ .target = blocks[0], .requested_frame = run.renderer.renderFrame() });
    for (blocks[0..count]) |block| try run.control.releaseSchedule(block);
    released = true;
    for (0..3) |_| try advanceAndPump(run, 256);
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    try t.expectEqual(@as(usize, 1), groupCredits(run));
    try t.expectEqual(@as(u32, f.music_stems), (try run.owner.drainStatusV1()).live_instances);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
    try f.renderTo(run, f.start_frame + f.bar_frames * 4);
    try run.pump();
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(f.segments[0], (try run.owner.snapshotV1()).rendering_segment);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
}

test "shutdown during a real fill drains future groups phases and owned request credits" {
    const run = try f.create(.{}, .integrated);
    var finished = false;
    defer if (!finished) run.finish() catch unreachable;
    const initial = try f.start(run);
    a.free(initial);
    _ = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    try f.renderTo(run, f.start_frame + f.bar_frames + 64);
    try run.pump();
    try t.expectEqual(f.segments[1], (try run.owner.snapshotV1()).rendering_segment);
    try run.owner.shutdown();
    for (0..8) |_| try advanceAndPump(run, 256);
    const draining = try run.owner.drainStatusV1();
    try t.expectEqual(@as(u32, 0), draining.pending_plans);
    try t.expectEqual(@as(u32, 0), draining.in_flight_requests);
    try t.expectEqual(@as(u32, 0), draining.active_music_groups);
    try t.expectEqual(@as(u32, 0), draining.retired_music_groups);
    try t.expectEqual(@as(usize, 0), preparedGroups(run));
    try t.expectEqual(@as(usize, 0), groupCredits(run));
    try f.clearReceipts(run);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
    try run.finish();
    finished = true;
}

fn expectResumeAndRejectedState(run: *f.Run, resume_ticket: Ticket, state_ticket: Ticket, reason: music.MusicRuntimeFailureV1) !music.PhaseReceipt {
    var accepted = [_]usize{ 0, 0 };
    var terminals = [_]usize{ 0, 0 };
    var resumed: ?music.PhaseReceipt = null;
    while (try run.owner.pollReceiptV1()) |receipt| {
        const index: usize = if (std.meta.eql(receipt.ticket, resume_ticket)) 0 else 1;
        if (index == 1) try t.expectEqual(state_ticket, receipt.ticket);
        if (receipt.event == .accepted) {
            accepted[index] += 1;
        } else {
            terminals[index] += 1;
            if (index == 0) {
                try t.expect(receipt.event.terminal == .executed);
                resumed = receipt.event.terminal.executed;
            } else {
                try t.expect(receipt.event.terminal == .rejected);
                try t.expectEqual(reason, receipt.event.terminal.rejected);
            }
        }
    }
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &accepted);
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &terminals);
    return resumed orelse error.MissingTerminal;
}

// Capacity is held by actual prepared scheduler slots, never by editing counters
// or injecting an execution result. These unsent parts cannot affect music PCM.
const SchedulePressure = struct {
    blocks: [rt.scheduler.block_capacity]rt.scheduler.Handle = undefined,
    count: usize = 0,
    fn hold(run: *f.Run) !SchedulePressure {
        var self: SchedulePressure = .{};
        errdefer self.release(run) catch unreachable;
        const status = try run.owner.snapshotV1();
        for (&self.blocks, 0..) |*block, index| {
            const frame: u64 = 100_000 + index;
            const command: rt.ScheduledCommand = .{
                .identity = .{
                    .command_id = index + 1,
                    .token = .{ .context = @enumFromInt(status.context), .transport_epoch = @enumFromInt(status.transport_epoch), .asset_generation = @enumFromInt(run.bank.?.asset_generation), .plan_id = @enumFromInt(run.owner.next_plan_id - 1), .plan_epoch = @enumFromInt(2), .phase_id = @enumFromInt(index + 1) },
                    .phase_order = @intCast(index),
                    .execute_frame = frame,
                    .group_id = index + 1,
                },
                .payload = .{ .bus = .{ .bus = .sfx, .gain = 1, .ramp_frames = 0 } },
            };
            block.* = try run.control.prepareSchedulePart(frame, frame + 1, &.{command}, rt.scheduler.block_capacity);
            self.count += 1;
        }
        return self;
    }
    fn release(self: *SchedulePressure, run: *f.Run) !void {
        if (self.count == 0) return;
        _ = try run.control.cancelSchedule(.{ .target = self.blocks[0], .requested_frame = run.renderer.renderFrame() });
        for (self.blocks[0..self.count]) |block| try run.control.releaseSchedule(block);
        self.count = 0;
    }
};

fn expectCleanedFill(run: *f.Run) !void {
    const status = try run.owner.snapshotV1();
    try t.expectEqual(.ready, status.state);
    try t.expectEqual(f.state_source, status.committed_state);
    try t.expect(!status.rendering_segment.isValid());
    try t.expect(run.owner.preparing == null);
    try t.expect(run.owner.fill_continuation == null);
    try t.expect(run.owner.confirmed_fill == null);
    try t.expect(!run.owner.cleanup_stop_pending);
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).pending_plans);
    try t.expectEqual(@as(usize, 0), preparedGroups(run));
    try t.expectEqual(@as(usize, 0), groupCredits(run));
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
}

test "second pause before a fresh internal suffix enters retains the actual prior fill provenance" {
    for ([_]f.Driver{ .resident_split, .integrated }) |driver| {
        for ([_]usize{ 1, 2 }) |fill| {
            const run = try pausedFillAt(fill, driver);
            defer run.finish() catch unreachable;
            const group = run.owner.active_group.?;
            const first_resume = try run.owner.submitV1(run.bank.?, .@"resume");
            try run.pump();
            try advanceAndPump(run, 256);
            const first = try oneTerminal(run, first_resume);
            try t.expect(first == .executed);
            const suffix = run.owner.pending.?;
            try t.expectEqual(.transition, suffix.operation);
            try t.expectEqual(@as(u16, 0), suffix.phase_cursor);
            try t.expect(suffix.request_ticket == null);
            try t.expect(suffix.source_fill.?.group.eql(group));
            try t.expectEqual(.executed, suffix.source_fill.?.entry.outcome);
            try t.expect(suffix.source_fill.?.entry.effective_frame < first.executed.effective_frame);
            try t.expectEqual(f.segments[fill], (try run.owner.snapshotV1()).rendering_segment);
            try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
            const next_pause = try run.owner.submitV1(run.bank.?, .pause);
            try run.pump();
            for (0..4) |_| try advanceAndPump(run, 256);
            try t.expect((try oneTerminal(run, next_pause)) == .executed);
            const frozen = try run.control.musicVoiceObservation(group);
            const paused = try run.owner.snapshotV1();
            try t.expect(frozen.paused);
            try t.expectEqual(.paused, paused.state);
            try t.expectEqual(f.segments[fill], paused.rendering_segment);
            try t.expectEqual(@as(u32, 1), run.owner.generation.?.pending_plan_leases);
            try t.expectEqual(@as(usize, 1), preparedGroups(run));
            var cancelled: Phases = .{};
            try cancelled.collect(run);
            var cancelled_count: usize = 0;
            for (cancelled.items[0..cancelled.count]) |phase| {
                if (phase.token.plan_id == suffix.token.plan_id) {
                    try t.expectEqual(.cancelled, phase.outcome);
                    cancelled_count += 1;
                }
            }
            try t.expectEqual(3 - fill, cancelled_count);

            const second_resume = try run.owner.submitV1(run.bank.?, .@"resume");
            try run.pump();
            try advanceAndPump(run, 256);
            const resumed = try oneTerminal(run, second_resume);
            try t.expect(resumed == .executed);
            const newest_epoch = (try run.owner.snapshotV1()).transport_epoch;
            try t.expect(newest_epoch > paused.transport_epoch);
            for (0..24) |_| try advanceAndPump(run, 256);
            var completed: Phases = .{};
            try completed.collect(run);
            try t.expectEqual(4 - fill, completed.count);
            try t.expectEqual(resumed.executed, completed.items[0]);
            for (completed.items[1..completed.count], 0..) |phase, index| {
                try t.expectEqual(.executed, phase.outcome);
                try t.expectEqual(newest_epoch, phase.token.transport_epoch.value());
                try t.expect(phase.token.plan_id.value() > suffix.token.plan_id.value());
                try t.expectEqual(resumed.executed.effective_frame + f.bar_frames - frozen.cursor + f.bar_frames * index, phase.effective_frame);
                try expectEnteredLayers(run, phase, f.segments[fill + index + 1]);
            }
            try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
            try t.expect((try run.owner.pollReceiptV1()) == null);
            try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
            const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
            try run.pump();
            for (0..4) |_| try advanceAndPump(run, 256);
            try t.expect((try oneTerminal(run, stop)) == .executed);
            try t.expectEqual(@as(usize, 0), preparedGroups(run));
            try t.expectEqual(@as(usize, 0), groupCredits(run));
            try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
        }
    }
}

test "missing resident continuation with a real unrelated streaming Service clears preparing alias once" {
    const files = try f.StreamingRun.create(.{ .continue_after_a = false });
    defer files.finish() catch unreachable;
    const run = files.run;
    try pauseRunInFill(run, 1);
    const instance = try f.startSfx(run);
    try t.expect(run.owner.generation.?.service != null);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try advanceAndPump(run, 256);
    const resumed = try oneTerminal(run, resume_ticket);
    try t.expect(resumed == .executed);
    try t.expectEqual(.transition_not_found, (try run.owner.drainStatusV1()).last_error.?);
    try t.expect(run.owner.preparing == null);
    try t.expect(run.owner.fill_continuation == null);
    try t.expect(run.owner.generation.?.director.?.desired == null);
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    for (0..8) |_| try advanceAndPump(run, 256);
    try expectCleanedFill(run);
    var phases: Phases = .{};
    try phases.collect(run);
    try t.expectEqual(@as(usize, 2), phases.count);
    try t.expectEqual(resumed.executed, phases.items[0]);
    try t.expectEqual(.executed, phases.items[1].outcome);
    try t.expect(phases.items[1].effective_frame > resumed.executed.effective_frame);
    try expectSfx(run, instance);
    // This is zero-window Service/preparing-alias coverage, not stream fills.
    try t.expectEqual(@as(usize, 1), files.opens);
    try t.expect(files.reads > 0);
    try t.expectEqual(@as(usize, 0), files.closes);
    try t.expect(!files.wrong_owner);
}

test "missing continuation cleanup stop persists across real scheduler capacity pressure" {
    const run = try f.create(.{ .continue_after_a = false }, .integrated);
    defer run.finish() catch unreachable;
    try pauseRunInFill(run, 1);
    const instance = try f.startSfx(run);
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try advanceAndPump(run, 256);
    const resumed = try oneTerminal(run, resume_ticket);
    try t.expect(resumed == .executed);
    try t.expect(run.owner.preparing == null);
    try t.expect(run.owner.cleanup_stop_pending);
    var pressure = try SchedulePressure.hold(run);
    defer pressure.release(run) catch unreachable;
    const overflow = run.control.scheduled.counters.overflow.load(.acquire);
    try t.expectError(error.CommandQueueFull, run.pump());
    try t.expect(run.control.scheduled.counters.overflow.load(.acquire) > overflow);
    try t.expect(run.owner.cleanup_stop_pending);
    try t.expect(run.owner.pending == null);
    try t.expect(run.owner.preparing == null);
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try pressure.release(run);
    for (0..8) |_| try advanceAndPump(run, 256);
    try expectCleanedFill(run);
    var phases: Phases = .{};
    try phases.collect(run);
    try t.expectEqual(@as(usize, 2), phases.count);
    try t.expectEqual(resumed.executed, phases.items[0]);
    try t.expectEqual(.executed, phases.items[1].outcome);
    try expectSfx(run, instance);
}

test "same committed state arriving after actual fill resume rejects explicitly and physically cleans fill" {
    const run = try pausedFill();
    defer run.finish() catch unreachable;
    const instance = try f.startSfx(run);
    const group = run.owner.active_group.?;
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try f.advance(run, 256);
    try t.expect(!(try run.control.musicVoiceObservation(group)).paused);
    try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    const state_ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_source } });
    try run.pump();
    _ = try expectResumeAndRejectedState(run, resume_ticket, state_ticket, .unsupported_capability);
    try t.expect(run.owner.preparing == null);
    try t.expect(run.owner.fill_continuation == null);
    for (0..8) |_| try advanceAndPump(run, 256);
    try expectCleanedFill(run);
    try expectSfx(run, instance);
}

test "new state planning failure after actual fill resume retires its intent and physically cleans fill" {
    const run = try f.create(.{ .continue_after_a = false }, .integrated);
    defer run.finish() catch unreachable;
    try pauseRunInFill(run, 1);
    const instance = try f.startSfx(run);
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try f.advance(run, 256);
    const state_ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    run.pump() catch |err| switch (err) {
        error.TransitionNotFound => {},
        else => return err,
    };
    _ = try expectResumeAndRejectedState(run, resume_ticket, state_ticket, .transition_not_found);
    try t.expect(run.owner.preparing == null);
    try t.expect(run.owner.fill_continuation == null);
    try t.expect(run.owner.generation.?.director.?.desired == null);
    for (0..8) |_| try advanceAndPump(run, 256);
    try expectCleanedFill(run);
    try expectSfx(run, instance);
}

test "real late acquisition rejects the automatic suffix and cleans its confirmed physical fill" {
    const run = try pausedFill();
    defer run.finish() catch unreachable;
    const instance = try f.startSfx(run);
    const DelayedPublication = struct {
        run: *f.Run,
        block: ?rt.scheduler.Handle = null,
        plan: ?music.PlanId = null,
        first_entry: u64 = 0,
        failure: ?anyerror = null,
        fn hook(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .after_prepare or self.block != null or self.failure != null) return;
            const pending = self.run.owner.pending orelse return;
            if (pending.operation != .transition or pending.request_ticket != null or pending.phase_cursor != 0) return;
            const slot = self.run.control.scheduled.get(pending.block) catch |err| {
                self.failure = err;
                return;
            };
            if (slot.state.load(.acquire) != .queued) {
                self.failure = error.ExpectedQueuedSuffix;
                return;
            }
            self.block = pending.block;
            self.plan = pending.token.plan_id;
            self.first_entry = slot.block.commands[0].identity.execute_frame;
            // A genuine callback advances PCM while the normal Control queue
            // still owns publication. Returning lets normal publication happen
            // after the deadline; only the next Render acquire can reject it.
            f.renderTo(self.run, self.first_entry + 32) catch |err| {
                self.failure = err;
            };
        }
    };
    var delayed: DelayedPublication = .{ .run = run };
    run.owner.test_tick_hook = .{ .context = &delayed, .call = DelayedPublication.hook };
    defer run.owner.test_tick_hook = null;
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    if (delayed.failure) |err| return err;
    const block = delayed.block orelse return error.MissingDelayedSuffix;
    try t.expectEqual(.published, (try run.control.scheduled.get(block)).state.load(.acquire));
    const resumed = try oneTerminal(run, resume_ticket);
    try t.expect(resumed == .executed);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try f.advance(run, 32);
    const result = (try run.control.scheduleResult(block)) orelse return error.MissingActualRejection;
    try t.expectEqual(.late, result.admission.?.disposition);
    try t.expectEqual(delayed.first_entry + 32, result.admission.?.frame);
    try t.expectEqual(@as(u16, 4), result.count);
    for (result.receipts[0..result.count]) |receipt| {
        try t.expectEqual(.rejected, receipt.result);
        try t.expectEqual(.late, receipt.reason);
        try t.expectEqual(@as(u64, 0), receipt.executed_frame);
    }
    try run.pump();
    for (0..8) |_| try advanceAndPump(run, 256);
    try expectCleanedFill(run);
    var phases: Phases = .{};
    try phases.collect(run);
    try t.expectEqual(@as(usize, 4), phases.count);
    try t.expectEqual(resumed.executed, phases.items[0]);
    for (phases.items[1..3]) |phase| {
        try t.expectEqual(delayed.plan.?, phase.token.plan_id);
        try t.expectEqual(.cancelled, phase.outcome);
    }
    try t.expectEqual(.executed, phases.items[3].outcome);
    try t.expect(phases.items[3].effective_frame > delayed.first_entry);
    try expectSfx(run, instance);
    try t.expect((try run.owner.pollReceiptV1()) == null);
}

test "lower scheduler finite fill natural terminal drains cleanup under actual capacity pressure" {
    const run = try f.create(.{ .continue_after_a = false }, .integrated);
    defer run.finish() catch unreachable;
    try pauseRunInFill(run, 1);
    const instance = try f.startSfx(run);
    const group = run.owner.active_group.?;
    const status = try run.owner.snapshotV1();
    const frozen = try run.control.musicVoiceObservation(group);
    // Explicit lower-scheduler test mutation. The ordinary authored pipeline
    // currently requires a loop, so this does NOT claim authored finite-fill
    // admission. A real Control command removes that loop; no bank, frame,
    // generation credit, terminal cell or receipt is modified by the test.
    const at = try run.control.earliestPlanFrame();
    const command: rt.ScheduledCommand = .{
        .identity = .{
            .command_id = 1,
            .token = .{ .context = @enumFromInt(status.context), .transport_epoch = @enumFromInt(status.transport_epoch), .asset_generation = @enumFromInt(run.bank.?.asset_generation), .plan_id = @enumFromInt(run.owner.next_plan_id - 1), .plan_epoch = @enumFromInt(2), .phase_id = @enumFromInt(1) },
            .phase_order = 0,
            .execute_frame = at,
            .group_id = 1,
        },
        .payload = .{ .group_loop = .{ .group = group, .loop = null } },
    };
    const block = try run.control.prepareSchedule(at, at + 1, &.{command});
    try run.control.submitSchedule(block);
    try run.pump();
    try f.advance(run, 256);
    const loop_result = (try run.control.scheduleResult(block)) orelse return error.MissingLoopReceipt;
    try t.expectEqual(@as(u16, 1), loop_result.count);
    try t.expectEqual(.success, loop_result.receipts[0].result);
    try t.expectEqual(at, loop_result.receipts[0].executed_frame);
    try run.control.releaseSchedule(block);
    try run.pump();
    const finite = try run.control.musicVoiceObservation(group);
    try t.expect(finite.loop == null);
    try t.expect(finite.paused);
    try t.expectEqual(frozen.cursor, finite.cursor);
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try advanceAndPump(run, 256);
    const resumed = try oneTerminal(run, resume_ticket);
    try t.expect(resumed == .executed);
    try t.expect(run.owner.cleanup_stop_pending);
    try t.expect(run.owner.preparing == null);
    var pressure = try SchedulePressure.hold(run);
    defer pressure.release(run) catch unreachable;
    try t.expectError(error.CommandQueueFull, run.pump());
    try t.expect(run.owner.cleanup_stop_pending);
    const overflow = run.control.scheduled.counters.overflow.load(.acquire);
    const next_plan = run.owner.next_plan_id;
    const end = resumed.executed.effective_frame + f.bar_frames - frozen.cursor;
    try f.renderTo(run, end + 32);
    const terminal = (try run.control.musicGroupTerminal(group)) orelse return error.MissingNaturalTerminal;
    try t.expect(terminal.group.eql(group));
    try t.expectEqual(run.bank.?.asset_generation, terminal.bank_generation);
    try t.expectEqual(.natural, terminal.reason);
    try t.expectEqual(end, terminal.boundary_frame);
    try t.expectEqual(@as(?u64, end - 1), terminal.last_sample_frame);
    const credit = run.owner.group_generation_credits[group.index].?;
    try t.expect(credit.group.eql(group));
    try t.expectEqual(terminal.bank_generation, credit.runtime_generation);
    // Actual full-handle terminal collection must drain without a new stop
    // reservation, while every scheduler slot remains held by real pressure.
    try run.pump();
    try t.expectEqual(next_plan, run.owner.next_plan_id);
    try t.expectEqual(overflow, run.control.scheduled.counters.overflow.load(.acquire));
    try expectCleanedFill(run);
    var phases: Phases = .{};
    try phases.collect(run);
    try t.expectEqual(@as(usize, 1), phases.count);
    try t.expectEqual(resumed.executed, phases.items[0]);
    try pressure.release(run);
    for (0..4) |_| try advanceAndPump(run, 256);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try expectSfx(run, instance);
}
test "streaming fixture initialization failure retains context through actual provider close and drains owners" {
    // A single known allocation boundary after real Run.create, not an
    // allocation sweep and not a failing allocator installed in production.
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var allocation: f.StreamingRun.InitProbe = .{};
    try t.expectError(error.OutOfMemory, f.StreamingRun.createWithInit(.{}, .{ .self_allocator = failing.allocator(), .probe = &allocation }));
    try t.expect(failing.has_induced_failure);
    try t.expect(allocation.run_created);
    try t.expect(allocation.run_drained);
    try t.expect(!allocation.temporary_cleaned);
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);

    // Genuine initialization I/O failure: valid authored/compiled metadata,
    // successfully opened provider, but an actually truncated file makes the
    // actual Worker positional read short. No scheduler fact is fabricated.
    var io_failure: f.StreamingRun.InitProbe = .{};
    try t.expectError(error.SourceInitializationFailed, f.StreamingRun.createWithInit(.{}, .{ .truncate_source = true, .probe = &io_failure }));
    try t.expect(io_failure.run_created);
    try t.expect(io_failure.run_drained);
    try t.expect(io_failure.temporary_cleaned);
    try t.expectEqual(@as(usize, 1), io_failure.opens);
    try t.expect(io_failure.read_attempts > 0);
    try t.expectEqual(io_failure.opens, io_failure.closes);
    try t.expect(!io_failure.wrong_owner);
    try t.expectEqual(@as(?u64, 0), io_failure.sample_leases);
    try t.expectEqual(@as(?u64, 0), io_failure.live_instances);
    // SourceRecord's encoded-byte adapter converts this short container read
    // to TruncatedContainer; failureV1 reports malformed encoded content as
    // invalid_bank. Direct provider identity/open errors have separate classes.
    try t.expectEqual(.invalid_bank, io_failure.load_failure.?);
}
