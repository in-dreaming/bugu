//! Public bounded DIRECT source tails through one authored loop seam. All four
//! original streams have genuinely consumed more than one ring capacity before
//! the transition. No Worker runs after publication through the source terminal.
//! Expected PCM and coordinates come from separate complete Opus decodes, the
//! initial entry frame and authored geometry, never production ring predictions.
const std = @import("std");
const f = @import("runtime_stream_crossfade_fixture.zig");
const music = f.music;
const rt = f.rt;
const t = std.testing;
const a = t.allocator;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
const Binding = std.meta.Child(@FieldType(@FieldType(music.MusicRuntimeConfigV1, "crossfade"), "bindings"));
const linear = [_]Binding{.{ .transition_id = f.transition_id, .curve = .linear }};
const equal_power = [_]Binding{.{ .transition_id = f.transition_id, .curve = .equal_power }};
const whole_file: f.Options = .{ .direct_only = true, .source_exit_tick = 896 };
const interior: f.Options = .{ .direct_only = true, .source_exit_tick = 640, .loop_start_tick = 240, .loop_end_tick = 720, .meter_denominator = 16 };

fn config(curve: f.Curve) music.MusicRuntimeConfigV1 {
    var value = f.default_config;
    value.streaming_reservation = .release_profile;
    value.crossfade.bindings = if (curve == .linear) &linear else &equal_power;
    return value;
}
fn oneTerminal(run: *f.Run, ticket: Ticket) !Terminal {
    var accepted: usize = 0;
    var terminal: ?Terminal = null;
    while (try run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqualDeep(ticket, receipt.ticket);
        switch (receipt.event) {
            .accepted => accepted += 1,
            .terminal => |value| {
                try t.expect(terminal == null);
                terminal = value;
            },
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    return terminal orelse error.MissingRequestTerminal;
}
fn onePhase(run: *f.Run, expected: music.PhaseReceipt) !void {
    const actual = (try run.owner.pollPhaseReceiptV1()) orelse return error.MissingPhaseReceipt;
    try t.expectEqualDeep(expected, actual);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
}
const Coordinate = struct { cursor: u64, epoch: u64 };
const Oracle = struct {
    decoded: f.Oracle,
    options: f.Options,
    initial: ?u64 = null,
    onset: ?u64 = null,
    stop: ?f.EmergencyStop = null,
    overlap: usize = 0,
    first: usize = 0,
    before_seam: usize = 0,
    after_seam: usize = 0,
    last: usize = 0,
    first_target: usize = 0,
    audible_before_seam: usize = 0,
    audible_after_seam: usize = 0,

    fn init(bytes: []const u8, options: f.Options) !Oracle {
        return .{ .decoded = try f.Oracle.decode(bytes), .options = options };
    }
    fn coordinate(self: *const Oracle, elapsed: u64) !Coordinate {
        const first = try self.options.loopStartFrame();
        const end = try self.options.loopFrames();
        if (elapsed < end) return .{ .cursor = elapsed, .epoch = 0 };
        const after = elapsed - end;
        return .{ .cursor = first + after % (end - first), .epoch = 1 + after / (end - first) };
    }
    fn nextOnset(self: *const Oracle, frame: u64) !u64 {
        const initial = self.initial orelse return error.MissingInitialEntry;
        const exit = try self.options.sourceExitFrame();
        const elapsed = frame - initial;
        const length = try self.options.loopFrames() - try self.options.loopStartFrame();
        return initial + exit + if (elapsed <= exit) @as(u64, 0) else ((elapsed - exit + length - 1) / length) * length;
    }
    fn seam(self: *const Oracle) !u64 {
        return (self.onset orelse return error.MissingOnset) + try self.options.loopFrames() - try self.options.sourceExitFrame();
    }
    const Gains = struct { source: f64, target: f64 };
    fn gains(self: *const Oracle, elapsed: u64) !Gains {
        const fade = try self.options.fadeFrames();
        if (elapsed >= fade) return .{ .source = 0, .target = 1 };
        const progress = @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(fade));
        return if (self.options.curve == .linear)
            .{ .source = 1 - progress, .target = progress }
        else
            .{ .source = @cos(std.math.pi * progress / 2), .target = @sin(std.math.pi * progress / 2) };
    }
    fn release(initial: f32, duration: u64, elapsed: u64) f64 {
        if (duration == 0 or elapsed >= duration) return 0;
        const step = -initial / @as(f32, @floatFromInt(duration));
        var result = initial;
        for (0..@intCast(elapsed)) |_| result += step;
        return result;
    }
    fn expected(self: *const Oracle, frame: u64) !f32 {
        const initial = self.initial orelse return 0;
        if (frame < initial) return 0;
        const source = try self.coordinate(frame - initial);
        var value = try self.decoded.sumAt(source.cursor);
        if (self.onset == null) {
            if (self.stop) |stop| if (frame >= stop.frame) {
                value *= release(1, stop.release_frames, frame - stop.frame);
            };
        }
        if (self.onset) |onset| if (frame >= onset) {
            const elapsed = frame - onset;
            const target = try self.coordinate(elapsed);
            var weight = try self.gains(elapsed);
            if (self.stop) |stop| if (frame >= stop.frame) {
                const captured = try self.gains(stop.frame - onset);
                const remaining = (onset + try self.options.fadeFrames()) -| stop.frame;
                weight = .{
                    .source = release(@floatCast(captured.source), @min(remaining, stop.release_frames), frame - stop.frame),
                    .target = release(@floatCast(captured.target), stop.release_frames, frame - stop.frame),
                };
            };
            value = weight.source * value + weight.target * try self.decoded.sumAt(target.cursor);
        };
        return @floatCast(value * @sqrt(@as(f64, 0.5)));
    }
    fn check(self: *Oracle, first_frame: u64, pcm: []const f32) !void {
        try t.expectEqual(@as(usize, 0), pcm.len % 2);
        for (0..pcm.len / 2) |offset| {
            const frame = first_frame + offset;
            const expected_sample = try self.expected(frame);
            try t.expectApproxEqAbs(expected_sample, pcm[offset * 2], 0.00002);
            try t.expectApproxEqAbs(expected_sample, pcm[offset * 2 + 1], 0.00002);
            if (self.onset) |onset| if (frame >= onset) {
                const end = onset + try self.options.fadeFrames();
                const seam_frame = try self.seam();
                self.overlap += @intFromBool(frame < end);
                self.first += @intFromBool(frame == onset);
                self.before_seam += @intFromBool(frame + 1 == seam_frame);
                self.after_seam += @intFromBool(frame == seam_frame);
                self.last += @intFromBool(frame + 1 == end);
                self.first_target += @intFromBool(frame == end);
                if (@abs(expected_sample) > 0.0001 and frame < end) {
                    self.audible_before_seam += @intFromBool(frame < seam_frame);
                    self.audible_after_seam += @intFromBool(frame >= seam_frame);
                }
            };
        }
    }
};
fn render(files: *f.Files, oracle: *Oracle, frames: u32) !void {
    const before = files.run.renderer.renderFrame();
    const pcm = try files.render(frames);
    defer a.free(pcm);
    try t.expectEqual(before + frames, files.run.renderer.renderFrame());
    try oracle.check(before, pcm);
}
fn renderSuppliedTo(files: *f.Files, oracle: *Oracle, end: u64) !void {
    const run = files.run;
    if (end < run.renderer.renderFrame() or (end - run.renderer.renderFrame()) % 32 != 0) return error.InvalidFixtureFrame;
    while (run.renderer.renderFrame() < end) {
        try files.workerDrain();
        try run.pump();
        try render(files, oracle, @intCast(@min(@as(u64, 256), end - run.renderer.renderFrame())));
        try run.pump();
    }
}
/// Deliberately does not call the Worker, including inside the helper path.
fn renderNoWorkerTo(files: *f.Files, oracle: *Oracle, end: u64) !void {
    const run = files.run;
    const reads = files.reads;
    if (end < run.renderer.renderFrame() or (end - run.renderer.renderFrame()) % 32 != 0) return error.InvalidFixtureFrame;
    while (run.renderer.renderFrame() < end) {
        try run.pump();
        try render(files, oracle, @intCast(@min(@as(u64, 256), end - run.renderer.renderFrame())));
        try run.pump();
    }
    try t.expectEqual(reads, files.reads);
}
fn waitPrepared(files: *f.Files, oracle: *Oracle) !void {
    for (0..128) |_| {
        if (files.run.owner.pending != null) return;
        try files.workerDrain();
        try files.run.pump();
        if (files.run.owner.pending != null) return;
        try render(files, oracle, 32);
        try files.run.pump();
    }
    return error.NoPreparedTransition;
}
const Streams = struct {
    group: rt.GroupHandle,
    handles: [4]rt.streaming.Handle,
    sources: [4]rt.streaming.Source,
    request_id: u64,

    fn capture(files: *f.Files, group: rt.GroupHandle, layer_ids: *const [4]u64) !Streams {
        var result: Streams = .{ .group = group, .handles = undefined, .sources = undefined, .request_id = 0 };
        for (layer_ids, 0..) |layer, index| {
            var found = false;
            for (files.run.owner.generation.?.windows) |entry| if (entry) |window| {
                if (window.group == null or !window.group.?.eql(group) or window.binding.layer != layer) continue;
                try t.expect(!found);
                found = true;
                result.handles[index] = window.binding.handle;
                result.sources[index] = try files.run.owner.owned_streaming.?.renderSource(window.binding.handle);
                if (index == 0) result.request_id = window.request_id else try t.expectEqual(result.request_id, window.request_id);
            };
            try t.expect(found);
        }
        try t.expectEqual(@as(u32, 4), files.run.owner.generation.?.groupWindowCount(group));
        return result;
    }
    fn retained(self: *const Streams, files: *f.Files, layer_ids: *const [4]u64) !void {
        const fresh = try capture(files, self.group, layer_ids);
        try t.expectEqualDeep(self.handles, fresh.handles);
        try t.expectEqual(self.request_id, fresh.request_id);
        for (self.sources, fresh.sources, self.handles) |old, current, handle| {
            try t.expectEqual(old.ring, current.ring);
            try t.expectEqualDeep(old.identity, current.identity);
            const slot = &files.run.owner.owned_streaming.?.slots[handle.index];
            try t.expect(slot.occupied);
            try t.expectEqual(handle.generation, slot.generation);
        }
        const prepared = &files.run.control.prepared_groups[self.group.index];
        try t.expect(prepared.occupied);
        try t.expectEqual(self.group.generation, prepared.generation);
    }
    fn visibleThrough(self: *const Streams, files: *f.Files, oracle: *const Oracle, end: u64) !void {
        const observed = try files.run.control.musicVoiceObservation(self.group);
        const expected = try oracle.coordinate(observed.frame - oracle.initial.?);
        try t.expectEqual(expected.cursor, observed.cursor);
        try t.expectEqual(expected.epoch, observed.loop_epoch);
        try t.expect(expected.epoch != 0);
        try t.expectEqual(@as(u16, 4), observed.layer_count);
        for (self.sources, self.handles, 0..) |source, handle, index| {
            const consumed = source.ring.consumed.load(.acquire);
            try t.expect(consumed > rt.streaming.release_profile.ring_frames);
            try t.expectEqual(observed.frame - oracle.initial.?, consumed);
            try t.expectEqual(consumed, source.ring.control_consumed.load(.acquire));
            try t.expectEqual(handle.generation, observed.layers[index].stream_generation);
            const needed = end - observed.frame;
            try t.expect(needed <= source.ring.capacity_frames);
            // Includes the fourth original stem and its post-seam PCM.
            try t.expect(source.ring.renderProduced() >= consumed + needed);
            try t.expectEqual(@as(u32, 1), source.ring.references.load(.acquire));
        }
    }
};
fn begin(files: *f.Files, oracle: *Oracle) !Streams {
    try files.load();
    const run = files.run;
    const ticket = try run.owner.start(run.bank.?, f.state_source);
    try run.pump();
    try waitPrepared(files, oracle);
    const planned = run.owner.pending.?.transition.?.cursor.phases.items[0];
    oracle.initial = planned.execute_frame;
    try renderSuppliedTo(files, oracle, planned.execute_frame + 64);
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .executed);
    try t.expectEqual(planned.execute_frame, terminal.executed.effective_frame);
    try t.expectEqualDeep(planned.token, terminal.executed.token);
    try onePhase(run, terminal.executed);
    const streams = try Streams.capture(files, run.owner.active_group.?, &f.source_layer_ids);
    try t.expectEqual(ticket.request_id, streams.request_id);
    const length = try oracle.options.loopFrames() - try oracle.options.loopStartFrame();
    const preplay = std.mem.alignForward(u64, try oracle.options.loopFrames() + 3 * length, 32);
    try renderSuppliedTo(files, oracle, planned.execute_frame + preplay);
    try streams.retained(files, &f.source_layer_ids);
    const expected = try oracle.coordinate(preplay);
    const group = run.renderer.musicGroup(streams.group).?;
    try t.expectEqual(expected.cursor, group.cursor);
    try t.expectEqual(expected.epoch, group.loop_epoch);
    for (streams.sources) |source| try t.expect(source.ring.consumed.load(.acquire) > rt.streaming.release_profile.ring_frames);
    return streams;
}
fn prepareTarget(files: *f.Files, oracle: *Oracle, sources: *const Streams) !Ticket {
    const run = files.run;
    const expected_onset = try oracle.nextOnset(run.renderer.renderFrame() + 128);
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    try waitPrepared(files, oracle);
    const pending = run.owner.pending.?;
    const original = run.owner.generation.?.scratch_plan.?;
    try t.expectEqual(@as(u16, 3), original.phases.count);
    try t.expectEqual(.source_tail, original.phases.items[0].kind);
    try t.expectEqual(.target_entry, original.phases.items[1].kind);
    try t.expectEqual(.source_stop, original.phases.items[2].kind);
    try t.expectEqual(@as(u16, 1), pending.transition.?.cursor.phases.count);
    try t.expectEqualDeep(original.phases.items[1], pending.transition.?.cursor.phases.items[0]);
    try t.expectEqual(@as(u64, 2), pending.token.phase_id.value());
    try t.expectEqual(expected_onset, original.execute_frame);
    oracle.onset = expected_onset;
    const end = expected_onset + try oracle.options.fadeFrames();
    const end_coordinate = try oracle.coordinate(end - oracle.initial.?);
    try t.expectEqual(end_coordinate.cursor, original.phases.items[2].source_cursor);
    try t.expectEqual(end, original.phases.items[2].execute_frame);
    try sources.retained(files, &f.source_layer_ids);
    try sources.visibleThrough(files, oracle, end);
    const target = try Streams.capture(files, pending.target_group.?, &f.target_layer_ids);
    try t.expect(!target.group.eql(sources.group));
    for (target.handles, target.sources) |handle, source| {
        for (sources.handles) |old| try t.expect(!std.meta.eql(handle, old));
        try t.expect(source.ring.renderProduced() >= try oracle.options.fadeFrames());
    }
    const block = &(try run.control.scheduled.get(pending.block)).block;
    try t.expectEqual(@as(u16, 2), block.count);
    try t.expectEqualDeep(sources.group, block.commands[0].payload.group_stop.group);
    try t.expectEqualDeep(target.group, block.commands[1].payload.group_start.group);
    try t.expectEqual(try oracle.options.fadeFrames(), block.commands[0].payload.group_stop.release_frames);
    return ticket;
}
fn stopAndDrain(files: *f.Files) !void {
    const run = files.run;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    for (0..32) |_| {
        try files.step(64);
        const status = try run.owner.drainStatusV1();
        if (status.active_music_groups + status.retired_music_groups + status.pending_plans + status.prepared_stream_windows + status.in_flight_requests + status.queued_requests + status.live_instances + status.layer_controller_lifetimes == 0) {
            const terminal = try oneTerminal(run, ticket);
            try t.expect(terminal == .executed);
            try onePhase(run, terminal.executed);
            try t.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
            try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
            return;
        }
    }
    return error.MusicDidNotDrain;
}
fn exercise(options: f.Options) !void {
    var measured = t.FailingAllocator.init(a, .{});
    const files = try f.Files.createWithOwnerAllocator(options, config(options.curve), measured.allocator());
    var live = true;
    defer if (live) files.finish() catch @panic("one-loop crossfade cleanup failed");
    var oracle = try Oracle.init(files.bytes, options);
    defer oracle.decoded.deinit();
    const source = try begin(files, &oracle);
    const ticket = try prepareTarget(files, &oracle, &source);
    const run = files.run;
    const pending = run.owner.pending.?;
    const target = try Streams.capture(files, pending.target_group.?, &f.target_layer_ids);
    const onset = oracle.onset.?;
    const fade = try options.fadeFrames();
    const end = onset + fade;
    const reads = files.reads;
    try renderNoWorkerTo(files, &oracle, onset);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expect((try run.control.musicGroupTerminal(source.group)) == null);
    try render(files, &oracle, 32);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try run.pump();
    const entered = try oneTerminal(run, ticket);
    try t.expect(entered == .executed);
    try t.expectEqualDeep(pending.token, entered.executed.token);
    try t.expectEqual(onset, entered.executed.effective_frame);
    try onePhase(run, entered.executed);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqualDeep(target.group, run.owner.active_group.?);
    try t.expectEqual(@as(usize, 8), run.renderer.activeVoiceCount());
    try renderNoWorkerTo(files, &oracle, end - 32);
    try source.retained(files, &f.source_layer_ids);
    try t.expect((try run.control.musicGroupTerminal(source.group)) == null);
    // No Control collection across the last source sample and terminal.
    try render(files, &oracle, 64);
    try t.expectEqual(reads, files.reads);
    const stopped = (try run.control.musicGroupTerminal(source.group)) orelse return error.MissingSourceTerminal;
    try t.expectEqualDeep(source.group, stopped.group);
    try t.expectEqual(entered.executed.token.asset_generation.value(), stopped.bank_generation);
    try t.expectEqual(.stopped, stopped.reason);
    try t.expectEqual(end, stopped.boundary_frame);
    try t.expectEqual(@as(?u64, end - 1), stopped.last_sample_frame);
    const expected = try oracle.coordinate(end - oracle.initial.?);
    const actual = run.renderer.musicGroup(source.group) orelse return error.MissingRetainedSource;
    try t.expectEqual(.finished, actual.state);
    try t.expectEqual(expected.cursor, actual.cursor);
    try t.expectEqual(expected.epoch, actual.loop_epoch);
    const onset_coordinate = try oracle.coordinate(onset - oracle.initial.?);
    try t.expectEqual(onset_coordinate.epoch + 1, actual.loop_epoch);
    try source.retained(files, &f.source_layer_ids);
    try target.retained(files, &f.target_layer_ids);
    for (source.sources) |stream| try t.expectEqual(end - oracle.initial.?, stream.ring.consumed.load(.acquire));
    try t.expectEqual(@as(usize, 4), run.renderer.activeVoiceCount());
    try t.expectEqual(@as(usize, @intCast(fade)), oracle.overlap);
    inline for (.{ "first", "before_seam", "after_seam", "last", "first_target" }) |field| try t.expectEqual(@as(usize, 1), @field(oracle, field));
    try t.expect(oracle.audible_before_seam > 0 and oracle.audible_after_seam > 0);
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try run.pump();
    try renderSuppliedTo(files, &oracle, end + 288);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).retired_music_groups);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try stopAndDrain(files);
    try files.finish();
    live = false;
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);
}
test "public linear whole-file loop tail crosses physical Opus EOF without future Worker" {
    try exercise(whole_file);
}
test "public equal-power whole-file loop tail crosses physical Opus EOF without future Worker" {
    var options = whole_file;
    options.curve = .equal_power;
    try exercise(options);
}
test "public linear interior loop tail preserves its nonzero loop start without future Worker" {
    try exercise(interior);
}
test "public equal-power interior loop tail preserves its nonzero loop start without future Worker" {
    var options = interior;
    options.curve = .equal_power;
    try exercise(options);
}
test "public one-loop fade equals its loop length after original ring ordinals exceed capacity" {
    var options = interior;
    options.curve = .equal_power;
    options.fade_ticks = 480;
    options.tail_frames = 2400;
    options.overlap_frames = 2400;
    try exercise(options);
}

const PublicationRace = struct {
    files: *f.Files,
    oracle: *Oracle,
    source: *const Streams,
    issued_id: ?u64 = null,
    block: ?rt.scheduler.Handle = null,
    target: ?Streams = null,
    rejected_onset: u64 = 0,
    failure: ?anyerror = null,

    fn hook(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
        const self: *PublicationRace = @ptrCast(@alignCast(raw));
        if (stage != .before_loop_crossfade_publish or self.issued_id != null) return;
        self.advance() catch |err| {
            self.failure = err;
        };
    }
    fn advance(self: *PublicationRace) !void {
        const run = self.files.run;
        const plan = run.owner.generation.?.scratch_plan.?;
        self.issued_id = plan.plan_id;
        self.rejected_onset = plan.execute_frame;
        for (&run.control.scheduled.slots, 0..) |*slot, index| {
            if (slot.state.load(.acquire) != .prepared or slot.block.count != 2 or
                slot.block.commands[0].identity.token.plan_id.value() != plan.plan_id) continue;
            try t.expect(self.block == null);
            self.block = .{ .index = @intCast(index), .generation = slot.generation };
            try t.expectEqualDeep(self.source.group, slot.block.commands[0].payload.group_stop.group);
            self.target = try Streams.capture(self.files, slot.block.commands[1].payload.group_start.group, &f.target_layer_ids);
        }
        try t.expect(self.block != null and self.target != null);
        try self.source.visibleThrough(self.files, self.oracle, plan.execute_frame + try self.oracle.options.fadeFrames());
        // The block and its target group really exist, but are unpublished.
        // Advance real Render beyond B and the physical EOF seam. The independent
        // oracle remains source-only; a partial fade or target entry fails PCM.
        const end = plan.execute_frame + try self.oracle.options.loopFrames() - try self.oracle.options.sourceExitFrame() + 32;
        const reads = self.files.reads;
        while (run.renderer.renderFrame() < end) try render(self.files, self.oracle, @intCast(@min(@as(u64, 256), end - run.renderer.renderFrame())));
        try t.expectEqual(reads, self.files.reads);
        try t.expectEqual(@as(usize, 4), run.renderer.activeVoiceCount());
        const actual = run.renderer.musicGroup(self.source.group).?;
        const expected = try self.oracle.coordinate(end - self.oracle.initial.?);
        try t.expectEqual(expected.cursor, actual.cursor);
        try t.expectEqual(expected.epoch, actual.loop_epoch);
        try t.expectEqual(.playing, actual.state);
        // Public Control methods cannot be re-entered from its own tick hook.
        // The retained terminal is checked after this tick releases Control.
    }
};

test "public one-loop final recheck cancels an unpublished block after real Render passes onset and seam" {
    var options = whole_file;
    options.curve = .equal_power;
    var measured = t.FailingAllocator.init(a, .{});
    const files = try f.Files.createWithOwnerAllocator(options, config(options.curve), measured.allocator());
    var live = true;
    defer if (live) files.finish() catch @panic("one-loop race cleanup failed");
    var oracle = try Oracle.init(files.bytes, options);
    defer oracle.decoded.deinit();
    const source = try begin(files, &oracle);
    const run = files.run;
    const groups_before = run.control.next_group_generation;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    var race: PublicationRace = .{ .files = files, .oracle = &oracle, .source = &source };
    run.owner.test_tick_hook = .{ .context = &race, .call = PublicationRace.hook };
    defer if (live) {
        run.owner.test_tick_hook = null;
    };
    var raced_ticks: usize = 0;
    for (0..128) |_| {
        try files.workerDrain();
        const result = run.pump();
        if (race.failure) |err| return err;
        if (race.issued_id != null) {
            // Advancing Render also invalidates the old background-prefetch
            // observation in this exact tick. Preserve its strict error.
            try t.expectError(error.InvalidState, result);
            raced_ticks += 1;
            break;
        }
        try result;
        try render(files, &oracle, 32);
    }
    run.owner.test_tick_hook = null;
    try t.expectEqual(@as(usize, 1), raced_ticks);
    const rejected = race.issued_id orelse return error.MissingPublicationRace;
    const rejected_block = race.block.?;
    const rejected_target = race.target.?;
    try t.expect(run.owner.pending == null and run.owner.preparing != null);
    try t.expect(run.owner.preparing.?.plan_id > rejected);
    try t.expectEqual(groups_before + 1, run.control.next_group_generation);
    try t.expectEqual(.free, run.control.scheduled.slots[rejected_block.index].state.load(.acquire));
    try t.expectEqual(rejected_block.generation, run.control.scheduled.slots[rejected_block.index].generation);
    try t.expectEqualDeep(source.group, run.owner.active_group.?);
    try t.expect((try run.control.musicGroupTerminal(source.group)) == null);
    try source.retained(files, &f.source_layer_ids);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    // The failed transaction enqueues the actual target for normal retirement.
    try t.expect(for (run.owner.retired_groups) |group| {
        if (group != null and group.?.eql(rejected_target.group)) break true;
    } else false);
    const expected_onset = try oracle.nextOnset(run.renderer.renderFrame() + 128);
    try waitPrepared(files, &oracle);
    const pending = run.owner.pending.?;
    try t.expect(pending.token.plan_id.value() > rejected);
    try t.expectEqual(expected_onset, pending.transition.?.cursor.phases.items[0].execute_frame);
    try t.expect(expected_onset > race.rejected_onset);
    try t.expect(!pending.target_group.?.eql(rejected_target.group));
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.groupWindowCount(rejected_target.group));
    for (rejected_target.handles) |handle| {
        const slot = &run.owner.owned_streaming.?.slots[handle.index];
        try t.expect(!slot.occupied or slot.generation != handle.generation);
    }
    oracle.onset = expected_onset;
    const end = expected_onset + try options.fadeFrames();
    try source.visibleThrough(files, &oracle, end);
    const target = try Streams.capture(files, pending.target_group.?, &f.target_layer_ids);
    try renderNoWorkerTo(files, &oracle, expected_onset + 32);
    const entered = try oneTerminal(run, ticket);
    try t.expect(entered == .executed);
    try t.expectEqualDeep(pending.token, entered.executed.token);
    try t.expectEqual(expected_onset, entered.executed.effective_frame);
    try onePhase(run, entered.executed);
    try renderNoWorkerTo(files, &oracle, end - 32);
    try render(files, &oracle, 64);
    const terminal = (try run.control.musicGroupTerminal(source.group)) orelse return error.MissingSourceTerminal;
    try t.expectEqual(end, terminal.boundary_frame);
    try t.expectEqual(@as(?u64, end - 1), terminal.last_sample_frame);
    const expected = try oracle.coordinate(end - oracle.initial.?);
    const actual = run.renderer.musicGroup(source.group).?;
    try t.expectEqual(expected.cursor, actual.cursor);
    try t.expectEqual(expected.epoch, actual.loop_epoch);
    try source.retained(files, &f.source_layer_ids);
    try target.retained(files, &f.target_layer_ids);
    try run.pump();
    try stopAndDrain(files);
    try files.finish();
    live = false;
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);
}

test "public equal-power emergency stop after the real source seam preserves both stream generations through release" {
    var options = whole_file;
    options.curve = .equal_power;
    var measured = t.FailingAllocator.init(a, .{});
    const files = try f.Files.createWithOwnerAllocator(options, config(options.curve), measured.allocator());
    var live = true;
    defer if (live) files.finish() catch @panic("one-loop seam stop cleanup failed");
    var oracle = try Oracle.init(files.bytes, options);
    defer oracle.decoded.deinit();
    const source = try begin(files, &oracle);
    const ticket = try prepareTarget(files, &oracle, &source);
    const run = files.run;
    const target = try Streams.capture(files, run.owner.pending.?.target_group.?, &f.target_layer_ids);
    const onset = oracle.onset.?;
    try renderNoWorkerTo(files, &oracle, onset + 352);
    try t.expect(run.renderer.renderFrame() > try oracle.seam());
    const entered = try oneTerminal(run, ticket);
    try t.expect(entered == .executed);
    try onePhase(run, entered.executed);
    const stop_ticket = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    const pending = run.owner.pending.?;
    const block = &(try run.control.scheduled.get(pending.block)).block;
    try t.expectEqual(@as(u16, 2), block.count);
    const stop_frame = block.start_frame;
    const release = rt.scheduler.default_profile.emergency_ramp_frames;
    try t.expectEqual(onset + 480, stop_frame);
    try t.expect(stop_frame > try oracle.seam());
    try t.expect(stop_frame + release < onset + try options.fadeFrames());
    try t.expectEqualDeep(target.group, block.commands[0].payload.group_stop.group);
    try t.expectEqualDeep(source.group, block.commands[1].payload.group_stop.group);
    try t.expect(block.commands[1].payload.group_stop.allow_crossfade_source_stop);
    for (block.commands[0..block.count]) |command| {
        try t.expectEqual(.linear, command.payload.group_stop.release_curve);
        try t.expectEqual(release, command.payload.group_stop.release_frames);
    }
    oracle.stop = .{ .frame = stop_frame, .release_frames = release };
    try renderNoWorkerTo(files, &oracle, stop_frame);
    try source.retained(files, &f.source_layer_ids);
    try target.retained(files, &f.target_layer_ids);
    try render(files, &oracle, 64);
    const result = (try run.control.scheduleResult(pending.block)) orelse return error.MissingStopResult;
    try t.expectEqual(@as(u16, 2), result.count);
    for (result.receipts[0..result.count]) |receipt| {
        try t.expectEqual(.success, receipt.result);
        try t.expectEqual(stop_frame, receipt.executed_frame);
    }
    for ([_]Streams{ source, target }, 0..) |streams, index| {
        const terminal = (try run.control.musicGroupTerminal(streams.group)) orelse return error.MissingStopTerminal;
        try t.expectEqual(.stopped, terminal.reason);
        try t.expectEqual(stop_frame + release, terminal.boundary_frame);
        try t.expectEqual(@as(?u64, stop_frame + release - 1), terminal.last_sample_frame);
        const elapsed = stop_frame + release - if (index == 0) oracle.initial.? else onset;
        const expected = try oracle.coordinate(elapsed);
        const actual = run.renderer.musicGroup(streams.group).?;
        try t.expectEqual(.finished, actual.state);
        try t.expectEqual(expected.cursor, actual.cursor);
        try t.expectEqual(expected.epoch, actual.loop_epoch);
        try streams.retained(files, if (index == 0) &f.source_layer_ids else &f.target_layer_ids);
        for (streams.sources) |stream| try t.expectEqual(elapsed, stream.ring.consumed.load(.acquire));
    }
    try t.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
    try run.pump();
    const stopped = try oneTerminal(run, stop_ticket);
    try t.expect(stopped == .executed);
    try t.expectEqual(stop_frame, stopped.executed.effective_frame);
    try onePhase(run, stopped.executed);
    var drained = false;
    for (0..32) |_| {
        try files.step(64);
        const status = try run.owner.drainStatusV1();
        if (status.active_music_groups + status.retired_music_groups + status.pending_plans + status.prepared_stream_windows + status.in_flight_requests + status.queued_requests + status.live_instances + status.layer_controller_lifetimes == 0) {
            drained = true;
            break;
        }
    }
    try t.expect(drained);
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
    try files.finish();
    live = false;
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);
}

test "public one-loop tail waits for the fourth original post-seam job then proves the same request from real visibility" {
    try exerciseFourthSourceGap(false);
}

test "public one-loop preparation cancellation retains a blocked original source job until its real late return" {
    try exerciseFourthSourceGap(true);
}

fn exerciseFourthSourceGap(cancel: bool) !void {
    var options = whole_file;
    options.fade_ticks = 960;
    options.tail_frames = 4800;
    options.overlap_frames = 4800;
    var measured = t.FailingAllocator.init(a, .{});
    const files = try f.Files.createWithOwnerAllocator(options, config(options.curve), measured.allocator());
    var live = true;
    defer if (live) files.finish() catch @panic("one-loop fourth-source job cleanup failed");
    try files.enableWorkerThread();
    var oracle = try Oracle.init(files.bytes, options);
    defer oracle.decoded.deinit();
    const source = try begin(files, &oracle);
    const run = files.run;
    const service = run.owner.owned_streaming.?;
    const groups_before = run.control.next_group_generation;
    const onset = try oracle.nextOnset(run.renderer.renderFrame() + 128);
    const end = onset + try options.fadeFrames();
    const end_ordinal = end - oracle.initial.?;
    const seam_ordinal = onset - oracle.initial.? + try options.loopFrames() - try options.sourceExitFrame();
    // At this early observation the long, bounded N4800 tail cannot already
    // fit the original visible horizon. Advance only the real playback path.
    try t.expect(source.sources[3].ring.renderProduced() < end_ordinal);
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    var selected_job: ?usize = null;
    for (0..160) |_| {
        try t.expect(run.owner.pending == null and run.owner.preparing != null);
        for (service.jobs, 0..) |job, index| {
            if (job.state.load(.acquire) != .queued or !std.meta.eql(job.handle, source.handles[3]) or
                job.descriptor.group != source.request_id or job.descriptor.layer != f.source_layer_ids[3]) continue;
            // Select the genuine job covering the independent authored end,
            // not a queue position or an assumed 1024-frame decode alignment.
            if (job.ordinal < end_ordinal and job.count >= end_ordinal - job.ordinal) {
                selected_job = index;
                break;
            }
        }
        if (selected_job != null) break;
        try t.expect(run.renderer.renderFrame() + 160 < onset);
        try files.workerDrain();
        try run.pump();
        try t.expect(run.owner.pending == null);
        try render(files, &oracle, 32);
        try run.pump();
    }
    const job_index = selected_job orelse return error.MissingFourthPostSeamJob;
    const descriptor = service.jobs[job_index].descriptor;
    const handle = service.jobs[job_index].handle;
    const ordinal = service.jobs[job_index].ordinal;
    const count = service.jobs[job_index].count;
    try t.expect(ordinal >= seam_ordinal and ordinal < end_ordinal);
    try t.expect(ordinal + count >= end_ordinal);
    const job_coordinate = try oracle.coordinate(ordinal);
    try t.expectEqual(job_coordinate.cursor, descriptor.target_cursor);
    try t.expectEqual(job_coordinate.epoch, descriptor.loop_epoch);
    try t.expectEqualDeep(source.handles[3], handle);
    var barrier: f.JobBarrier = .{ .job_id = descriptor.job };
    try files.blockJob(&barrier);
    var released = false;
    defer if (!released) files.releaseJob(&barrier) catch unreachable;
    try t.expect(barrier.entered.load(.acquire));
    try t.expectEqual(.running, service.jobs[job_index].state.load(.acquire));
    try t.expectEqualDeep(descriptor, service.jobs[job_index].descriptor);
    try t.expectEqualDeep(handle, service.jobs[job_index].handle);
    try t.expectEqual(ordinal, service.jobs[job_index].ordinal);
    // Accept only actual completed jobs, then let Render open their normal
    // visibility gate. The fourth genuine job is running, paused before decode.
    // No queue ordering, ready field, decoder cache or completion is rewritten.
    try run.pump();
    try render(files, &oracle, 32);
    try run.pump();
    const gap_observation = run.renderer.renderFrame();
    for (source.sources, 0..) |stream, index| {
        try t.expect(stream.ring.consumed.load(.acquire) > rt.streaming.release_profile.ring_frames);
        if (index < 3) {
            try t.expect(stream.ring.renderProduced() >= end_ordinal);
        } else {
            try t.expectEqual(ordinal, stream.ring.renderProduced());
            try t.expect(stream.ring.renderProduced() < end_ordinal);
        }
    }
    var target_count: usize = 0;
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.request_id != ticket.request_id or window.retiring) continue;
        try t.expect(window.group == null);
        const stream = try service.renderSource(window.binding.handle);
        try t.expect(stream.ring.renderProduced() >= try options.fadeFrames());
        target_count += 1;
    };
    try t.expectEqual(@as(usize, 4), target_count);
    try t.expect(run.owner.pending == null and run.owner.preparing != null);
    try t.expectEqual(ticket.request_id, run.owner.preparing.?.intent.request_id);
    try t.expectEqual(groups_before, run.control.next_group_generation);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(usize, 4), run.renderer.activeVoiceCount());
    try t.expect((try run.control.musicGroupTerminal(source.group)) == null);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try source.retained(files, &f.source_layer_ids);
    try t.expect((try run.owner.drainStatusV1()).worker_active);
    if (cancel) {
        const stop_ticket = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
        try run.pump();
        const stop_pending = run.owner.pending.?;
        const block = &(try run.control.scheduled.get(stop_pending.block)).block;
        try t.expectEqual(@as(u16, 1), block.count);
        try t.expectEqualDeep(source.group, block.commands[0].payload.group_stop.group);
        const stop_frame = block.start_frame;
        const release = rt.scheduler.default_profile.emergency_ramp_frames;
        try t.expectEqual(.linear, block.commands[0].payload.group_stop.release_curve);
        try t.expectEqual(release, block.commands[0].payload.group_stop.release_frames);
        try t.expect(stop_frame + release < onset);
        oracle.stop = .{ .frame = stop_frame, .release_frames = release };
        const reads = files.reads;
        try renderNoWorkerTo(files, &oracle, stop_frame);
        try render(files, &oracle, 64);
        try t.expectEqual(reads, files.reads);
        const terminal = (try run.control.musicGroupTerminal(source.group)) orelse return error.MissingStopTerminal;
        try t.expectEqual(.stopped, terminal.reason);
        try t.expectEqual(stop_frame + release, terminal.boundary_frame);
        try t.expectEqual(@as(?u64, stop_frame + release - 1), terminal.last_sample_frame);
        const expected = try oracle.coordinate(stop_frame + release - oracle.initial.?);
        const actual = run.renderer.musicGroup(source.group).?;
        try t.expectEqual(.finished, actual.state);
        try t.expectEqual(expected.cursor, actual.cursor);
        try t.expectEqual(expected.epoch, actual.loop_epoch);
        try source.retained(files, &f.source_layer_ids);
        try t.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
        try run.pump();
        var accepted = [_]usize{ 0, 0 };
        var terminals = [_]usize{ 0, 0 };
        var stopped: ?music.PhaseReceipt = null;
        while (try run.owner.pollReceiptV1()) |receipt| {
            const index: usize = if (std.meta.eql(receipt.ticket, ticket)) 0 else 1;
            if (index == 1) try t.expectEqualDeep(stop_ticket, receipt.ticket);
            switch (receipt.event) {
                .accepted => accepted[index] += 1,
                .terminal => |value| {
                    terminals[index] += 1;
                    if (index == 0) {
                        try t.expect(value == .rejected);
                        try t.expectEqual(.cancelled, value.rejected);
                    } else {
                        try t.expect(value == .executed);
                        stopped = value.executed;
                    }
                },
            }
        }
        try t.expectEqualSlices(usize, &.{ 1, 1 }, &accepted);
        try t.expectEqualSlices(usize, &.{ 1, 1 }, &terminals);
        try t.expectEqual(stop_frame, stopped.?.effective_frame);
        try onePhase(run, stopped.?);
        // No target phase/group was published, and the stop did not take the
        // running Worker's original stream/window custody away from it.
        try t.expectEqual(groups_before, run.control.next_group_generation);
        try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
        try t.expect((try run.owner.drainStatusV1()).worker_active);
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
            if (!std.meta.eql(window.binding.handle, handle)) continue;
            try t.expect(window.retiring);
            try t.expectEqual(source.request_id, window.request_id);
            try t.expectEqualDeep(source.group, window.group.?);
            retained_window = true;
        };
        try t.expect(retained_window);
        try t.expectEqual(@as(usize, 0), files.closes);
        try files.releaseJob(&barrier);
        released = true;
        try t.expectEqual(.completed, service.jobs[job_index].state.load(.acquire));
        try t.expectEqual(.cancelled, service.jobs[job_index].outcome);
        var drained = false;
        for (0..32) |_| {
            try files.step(64);
            const status = try run.owner.drainStatusV1();
            if (status.active_music_groups + status.retired_music_groups + status.pending_plans + status.prepared_stream_windows + status.in_flight_requests + status.queued_requests + status.live_instances + status.layer_controller_lifetimes == 0) {
                drained = true;
                break;
            }
        }
        try t.expect(drained);
        try t.expectEqual(@as(u32, 0), run.owner.generation.?.requestWindowCount(ticket.request_id));
        try t.expectEqual(@as(u32, 0), run.owner.generation.?.groupWindowCount(source.group));
        try t.expect((try run.owner.pollReceiptV1()) == null);
        try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
        try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
        try files.finish();
        live = false;
        try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);
        return;
    }
    try files.releaseJob(&barrier);
    released = true;
    try waitPrepared(files, &oracle);
    const pending = run.owner.pending.?;
    try t.expectEqualDeep(ticket, pending.request_ticket.?);
    try t.expectEqual(onset, pending.transition.?.cursor.phases.items[0].execute_frame);
    const proof = run.owner.generation.?.scratch_plan.?.source_tail_obligation.?;
    try t.expect(proof.observed_frame > gap_observation);
    try t.expectEqualDeep(source.handles[3], proof.layers[3].handle);
    try t.expectEqual(end_ordinal, proof.layers[3].end_ordinal);
    oracle.onset = onset;
    try source.visibleThrough(files, &oracle, end);
    const target = try Streams.capture(files, pending.target_group.?, &f.target_layer_ids);
    try renderNoWorkerTo(files, &oracle, onset + 32);
    const entered = try oneTerminal(run, ticket);
    try t.expect(entered == .executed);
    try t.expectEqualDeep(pending.token, entered.executed.token);
    try t.expectEqual(onset, entered.executed.effective_frame);
    try onePhase(run, entered.executed);
    try renderNoWorkerTo(files, &oracle, end - 32);
    try render(files, &oracle, 64);
    const terminal = (try run.control.musicGroupTerminal(source.group)) orelse return error.MissingSourceTerminal;
    try t.expectEqual(.stopped, terminal.reason);
    try t.expectEqual(end, terminal.boundary_frame);
    try t.expectEqual(@as(?u64, end - 1), terminal.last_sample_frame);
    const expected = try oracle.coordinate(end_ordinal);
    const actual = run.renderer.musicGroup(source.group).?;
    try t.expectEqual(expected.cursor, actual.cursor);
    try t.expectEqual(expected.epoch, actual.loop_epoch);
    try source.retained(files, &f.source_layer_ids);
    try target.retained(files, &f.target_layer_ids);
    for (source.sources) |stream| try t.expectEqual(end_ordinal, stream.ring.consumed.load(.acquire));
    try t.expectEqual(@as(usize, 4800), oracle.overlap);
    inline for (.{ "first", "before_seam", "after_seam", "last", "first_target" }) |field| try t.expectEqual(@as(usize, 1), @field(oracle, field));
    try t.expect(oracle.audible_before_seam > 0 and oracle.audible_after_seam > 0);
    try run.pump();
    try stopAndDrain(files);
    try files.finish();
    live = false;
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);
}
