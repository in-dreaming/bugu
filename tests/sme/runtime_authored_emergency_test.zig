//! Source-correct public-owner emergency consumers. Not a qualification claim.
//! No direct group preparation, edited bank, injected ring, or fabricated fact.
const std = @import("std");
const f = @import("sme-runtime-authored-emergency-fixture");
const audio = f.runtime.audio;
const music = f.music;
const a = std.testing.allocator;
const t = std.testing;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");

fn advance(run: *f.runtime.Run, frames: u32) !void {
    const pcm = try run.render(frames);
    a.free(pcm);
    try run.pump();
}
fn workerDrain(files: *f.Files) !void {
    for (0..audio.runtime.streaming.release_profile.job_capacity) |_| {
        if (!try files.run.owner.workerOneV1()) break;
    }
}
fn take(run: *f.runtime.Run, ticket: Ticket) !Terminal {
    var terminal: ?Terminal = null;
    while (try run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqual(ticket, receipt.ticket);
        if (receipt.event == .terminal) {
            try t.expect(terminal == null);
            terminal = receipt.event.terminal;
        }
    }
    return terminal orelse error.MissingTerminal;
}
fn prepareStart(files: *f.Files) !Ticket {
    try files.load();
    const run = files.run;
    const ticket = try run.owner.start(run.bank.?, f.state);
    try run.pump();
    try workerDrain(files);
    try run.pump();
    return ticket;
}
fn begin(files: *f.Files) !void {
    const ticket = try prepareStart(files);
    try advance(files.run, 512);
    try t.expect((try take(files.run, ticket)) == .executed);
    try t.expectEqual(.playing, (try files.run.owner.snapshotV1()).state);
}
fn starve(files: *f.Files) !void {
    const reads = files.reads;
    try advance(files.run, 2048); // Worker withheld: actual required-set underrun.
    try t.expectEqual(reads, files.reads);
    try t.expect((try files.run.owner.snapshotV1()).degraded);
}
fn collect(files: *f.Files) !void {
    try workerDrain(files);
    for (0..4) |_| {
        try advance(files.run, 256);
        try workerDrain(files);
    }
    try files.run.pump();
}
fn sfxCursor(run: *f.runtime.Run, instance: audio.runtime.InstanceHandle) !f32 {
    for (run.renderer.voices) |voice| if (voice.active and voice.instance.eql(instance)) return run.renderer.mixer.voices[voice.handle.index].cursor;
    return error.StaleInstance;
}
fn postSfx(run: *f.runtime.Run) !audio.runtime.InstanceHandle {
    const sound = try run.owner.acquireSoundV1(run.bank.?, f.fallback_sound);
    defer sound.release();
    const instance = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = instance, .owner = sound.owner, .params = .{ .loop = true, .gain = 0.1 } });
    try run.pump();
    return instance;
}

test "public authored fallback keeps original commit while exact resident PCM and durable source status replace four streams" {
    const files = try f.Files.create(true);
    defer files.finish() catch @panic("authored emergency cleanup failed");
    try begin(files);
    const run = files.run;
    const group = run.owner.active_group.?;
    const before = try run.owner.snapshotV1();
    try t.expect(!before.degraded and before.source_switch == null);
    try t.expectEqual(f.original, before.rendering_segment);
    const sound = try run.owner.acquireSoundV1(run.bank.?, f.fallback_sound);
    defer sound.release();
    const start_frame = run.renderer.renderFrame();
    const reads = files.reads;
    const pcm = try run.render(2048);
    defer a.free(pcm);
    const actual = (try run.control.musicGroupSourceSwitch(group)).?;
    try t.expectEqual(reads, files.reads);
    try t.expectEqual(@as(?audio.runtime.music_group.Terminal, null), try run.control.musicGroupTerminal(group));
    // A switch is not permission to free old source windows before Control
    // consumes the actual lower ownership frontier and Worker cancellation.
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    const first: usize = @intCast(actual.frame - start_frame);
    const authored_gain = std.math.pow(f32, 10, @as(f32, -6.0 / 20.0));
    var nonzero: usize = 0;
    for (first..2048) |frame| {
        const sample = sound.owner.samples[(frame - first) % sound.owner.samples.len];
        const expected = (sample * authored_gain + sample * authored_gain) * @as(f32, 0.7071067811865475);
        try t.expectApproxEqAbs(expected, pcm[frame * 2], 0.00001);
        try t.expectApproxEqAbs(expected, pcm[frame * 2 + 1], 0.00001);
        nonzero += @intFromBool(@abs(expected) > 0.001);
    }
    try t.expect(nonzero > 8);
    try run.pump();
    const status = try run.owner.snapshotV1();
    const switched = status.source_switch.?;
    try t.expect(status.degraded and status.state == .playing);
    try t.expectEqual(f.state, status.committed_state);
    try t.expectEqual(f.original, status.committed_segment);
    try t.expectEqual(f.fallback, status.rendering_segment);
    try t.expectEqual(@as(u64, 2), status.source_incarnation);
    try t.expectEqual(@as(u64, 1), status.source_switch_count);
    try t.expectEqual(group.index, switched.group_index);
    try t.expectEqual(group.generation, switched.group_incarnation);
    try t.expectEqual(run.bank.?.asset_generation, switched.asset_generation);
    try t.expectEqual(f.original, switched.original_segment);
    try t.expectEqual(f.fallback, switched.fallback_segment);
    try t.expectEqual(actual.frame, switched.frame);
    try t.expectEqual(actual.cursor, switched.cursor);
    try t.expectEqual(actual.loop_epoch, switched.loop_epoch);
    try t.expectEqual(actual.layer, switched.layer);
    try t.expectEqual(actual.source_incarnation, switched.source_incarnation);
    const source = try run.control.musicGroupSource(group);
    try t.expectEqual(@as(u16, 2), source.layer_count);
    for (source.layers[0..2], f.fallback_layers) |layer, id| {
        try t.expect(!layer.streamed);
        try t.expectEqual(id.value(), layer.stable_layer_id);
    }
    try collect(files);
    const drained = try run.owner.snapshotV1();
    try t.expect(!drained.source_switch_retirement_pending);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqualDeep(switched, drained.source_switch.?);
    try t.expectEqual(@as(u64, 1), drained.source_switch_count);
    try t.expect(run.owner.active_group.?.eql(group));
    try t.expectEqual(@as(?music.MusicRuntimeReceiptV1, null), try run.owner.pollReceiptV1());
}

test "public fallback parameter binds two new layer IDs and actual source clock pause resume holds exact cursor" {
    const baseline = try f.Files.create(true);
    defer baseline.finish() catch @panic("baseline cleanup failed");
    const changed = try f.Files.create(true);
    defer changed.finish() catch @panic("gain fallback cleanup failed");
    try begin(baseline);
    try begin(changed);
    try starve(baseline);
    try starve(changed);
    const run = changed.run;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = 0.5 } });
    try run.pump();
    try baseline.run.pump();
    const left = try baseline.run.render(512);
    defer a.free(left);
    const right = try run.render(512);
    defer a.free(right);
    try baseline.run.pump();
    try run.pump();
    try t.expect((try take(run, ticket)) == .executed);
    const ratio = @as(f32, 0.125) / std.math.pow(f32, 10, @as(f32, -6.0 / 20.0));
    var nonzero: usize = 0;
    for (left[384 * 2 ..], right[384 * 2 ..]) |original, actual| {
        try t.expectApproxEqAbs(original * ratio, actual, 0.00001);
        nonzero += @intFromBool(@abs(original) > 0.001);
    }
    try t.expect(nonzero > 8);
    const group = run.owner.active_group.?;
    const source = try run.control.musicGroupSource(group);
    try t.expectEqual(@as(u16, 2), source.layer_count);
    const observation = try run.control.musicVoiceObservation(group);
    for (observation.layers[0..2]) |layer| try t.expectApproxEqAbs(@as(f32, 0.125), layer.gain, 0.00001);
    const pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    try advance(run, 256);
    try t.expect((try take(run, pause)) == .executed);
    const held = run.owner.paused_coordinate.?;
    try advance(run, 512);
    const paused = run.renderer.musicGroup(group).?;
    try t.expect(paused.paused);
    try t.expectEqual(held.cursor, paused.cursor);
    try t.expectEqual(held.loop_epoch, paused.loop_epoch);
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try advance(run, 256);
    const resumed = try take(run, resume_ticket);
    try t.expect(resumed == .executed);
    const voice = run.renderer.musicGroup(group).?;
    const expected = try audio.runtime.virtual_voice.predict(held.cursor, held.loop_epoch, source.frames, if (source.loop) |loop| .{ .start = loop.start, .end = loop.end } else null, run.renderer.renderFrame() - resumed.executed.effective_frame);
    try t.expectEqual(expected.cursor, voice.cursor);
    try t.expectEqual(expected.loop_epoch, voice.loop_epoch);
    try t.expect((try run.owner.snapshotV1()).degraded);
    try t.expectEqual(@as(u64, 2), (try run.owner.snapshotV1()).source_incarnation);
}

test "public start and original-source parameter receipt truth survives fallback before Control collection" {
    for ([_]bool{ false, true }) |parameter_pending| {
        const files = try f.Files.createWithRamp(true, 4096);
        defer files.finish() catch @panic("receipt fallback cleanup failed");
        const start = try prepareStart(files);
        const run = files.run;
        var ticket = start;
        if (parameter_pending) {
            try advance(run, 512);
            try t.expect((try take(run, start)) == .executed);
            ticket = try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = 0.5 } });
            try run.pump();
        }
        // The pending public phase executes on the original source. Render
        // then exhausts its genuine rings before Control collects that phase.
        // The parameter ramp is still active: its old-source physical terminal
        // must retire independently without rewriting its executed receipt.
        try starve(files);
        try t.expect((try take(run, ticket)) == .executed);
        try run.pump();
        try t.expectEqual(@as(?music.MusicRuntimeReceiptV1, null), try run.owner.pollReceiptV1());
        try t.expectEqual(@as(u64, 1), (try run.owner.snapshotV1()).source_switch_count);
        try t.expectEqual(f.original, (try run.owner.snapshotV1()).committed_segment);
        try t.expectEqual(f.fallback, (try run.owner.snapshotV1()).rendering_segment);
    }
}

test "public degraded stop and unload drain old windows without stopping ordinary same-bank SFX" {
    for ([_]bool{ false, true }) |unload| {
        const files = try f.Files.create(true);
        defer files.finish() catch @panic("lifecycle fallback cleanup failed");
        try begin(files);
        try starve(files);
        const run = files.run;
        const instance = try postSfx(run);
        try advance(run, 64);
        const before = try sfxCursor(run, instance);
        const start_frame = run.renderer.renderFrame();
        const switched = (try run.owner.snapshotV1()).source_switch.?;
        var stop: ?Ticket = null;
        if (unload) {
            try t.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
        } else stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
        try run.pump();
        try collect(files);
        if (stop) |ticket| try t.expect((try take(run, ticket)) == .executed);
        const after = try run.owner.snapshotV1();
        try t.expect(!after.degraded and !after.source_switch_retirement_pending);
        try t.expectEqualDeep(switched, after.source_switch.?);
        try t.expectEqual(@as(u64, 1), after.source_switch_count);
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
        const elapsed: f32 = @floatFromInt(run.renderer.renderFrame() - start_frame);
        try t.expectEqual(before + elapsed, try sfxCursor(run, instance));
        try t.expectEqual(@as(usize, 0), files.closes); // SFX still owns its bank.
    }
}

test "public source with no authored fallback retains terminal underrun behavior" {
    const files = try f.Files.create(false);
    defer files.finish() catch @panic("plain underrun cleanup failed");
    try begin(files);
    const run = files.run;
    const group = run.owner.active_group.?;
    const pcm = try run.render(2048);
    a.free(pcm);
    try t.expectEqual(.underrun, (try run.control.musicGroupTerminal(group)).?.reason);
    try run.pump();
    const status = try run.owner.snapshotV1();
    try t.expect(!status.degraded and status.source_switch == null);
    try t.expectEqual(@as(u64, 0), status.source_switch_count);
    try t.expectEqual(@as(u64, 1), status.stream_fault_count);
    try collect(files);
    try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
}

test "public degraded state selection rejects until explicit stop and fresh start" {
    const files = try f.Files.create(true);
    defer files.finish() catch @panic("restart fallback cleanup failed");
    try begin(files);
    try starve(files);
    const run = files.run;
    const old = run.owner.active_group.?;
    const request = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state } });
    try run.pump();
    const rejected = try take(run, request);
    try t.expect(rejected == .rejected);
    try t.expectEqual(.unsupported_capability, rejected.rejected);
    try t.expect(run.owner.active_group.?.eql(old));
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try collect(files);
    try t.expect((try take(run, stop)) == .executed);
    const restarted = try run.owner.start(run.bank.?, f.state);
    try run.pump();
    try workerDrain(files);
    try run.pump();
    try advance(run, 512);
    try t.expect((try take(run, restarted)) == .executed);
    const status = try run.owner.snapshotV1();
    try t.expect(!status.degraded and status.state == .playing);
    try t.expectEqual(f.original, status.rendering_segment);
    try t.expectEqual(@as(u64, 1), status.source_incarnation);
    try t.expectEqual(@as(u64, 1), status.source_switch_count);
    try t.expectEqual(old.generation, status.source_switch.?.group_incarnation);
    try t.expect(!run.owner.active_group.?.eql(old));
}

test "public shutdown preserves real switch history even when live source observation is unavailable" {
    for ([_]bool{ false, true }) |unavailable| {
        const files = try f.Files.create(true);
        defer files.finish() catch @panic("shutdown fallback cleanup failed");
        try begin(files);
        const run = files.run;
        const group = run.owner.active_group.?;
        _ = try postSfx(run);
        const pcm = try run.render(2048);
        a.free(pcm);
        const actual = (try run.control.musicGroupSourceSwitch(group)).?;
        const clock_before = run.owner.generation.?.transport;
        // Explicit test-only simulation of unavailable end-of-span observation.
        // The real Render switch, cursor, PCM, and terminal cells remain intact.
        run.owner.test_source_observation_unavailable = unavailable;
        defer run.owner.test_source_observation_unavailable = false;
        try run.owner.shutdown(); // No integrated collection tick after fallback.
        const immediate = try run.owner.snapshotV1();
        try t.expectEqual(actual.frame, immediate.source_switch.?.frame);
        try t.expectEqual(actual.cursor, immediate.source_switch.?.cursor);
        try t.expectEqual(actual.loop_epoch, immediate.source_switch.?.loop_epoch);
        try t.expectEqual(group.generation, immediate.source_switch.?.group_incarnation);
        try t.expectEqual(@as(u64, 1), immediate.source_switch_count);
        if (unavailable) try t.expectEqualDeep(clock_before, run.owner.generation.?.transport);
        try run.pump();
        try collect(files);
        const status = try run.owner.snapshotV1();
        try t.expectEqualDeep(immediate.source_switch, status.source_switch);
        try t.expectEqual(@as(u64, 1), status.source_switch_count);
        try t.expect(!status.degraded and !status.source_switch_retirement_pending);
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
        try t.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
    }
}

/// A real caller allocator: it observes, but never alters, prepared ownership.
/// Failure is armed only after successful normal bank load. The first matching
/// allocation with a live original controller is the paired fallback Instance.
const FailFallbackAllocator = struct {
    run: ?*f.runtime.Run = null,
    armed: bool = false,
    failures: usize = 0,
    original_bindings: usize = 0,
    fn allocator(self: *FailFallbackAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FailFallbackAllocator = @ptrCast(@alignCast(raw));
        if (self.armed) if (self.run) |run| if (run.owner.generation) |generation| if (generation.layer_owner) |owner| {
            for (owner.instances, owner.fallback_instances) |original, fallback| if (original) |instance| {
                if (fallback == null and instance.source_incarnation == 1 and len == @sizeOf(@TypeOf(instance.*))) {
                    self.original_bindings = instance.controller.bindings.len;
                    self.failures += 1;
                    return null;
                }
            };
        };
        return a.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        return a.rawResize(memory, alignment, new_len, ra);
    }
    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return a.rawRemap(memory, alignment, new_len, ra);
    }
    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        a.rawFree(memory, alignment, ra);
    }
};

test "public fallback controller allocation failure rolls back the real original pair and permits retry" {
    var fail: FailFallbackAllocator = .{};
    const files = try f.Files.createWithOwnerAllocator(true, 32, fail.allocator());
    defer files.finish() catch @panic("paired rollback cleanup failed");
    try files.load();
    const run = files.run;
    fail.run = run;
    fail.armed = true;
    defer fail.armed = false;
    const ticket = try run.owner.start(run.bank.?, f.state);
    try run.pump(); // Genuine streaming preparation precedes group/controller creation.
    try workerDrain(files);
    try t.expectError(error.OutOfMemory, run.pump());
    fail.armed = false;
    try t.expectEqual(@as(usize, 1), fail.failures);
    try t.expectEqual(@as(usize, 4), fail.original_bindings);
    const result = try take(run, ticket);
    try t.expect(result == .rejected);
    try t.expectEqual(.out_of_memory, result.rejected);
    try t.expectEqual(@as(?audio.runtime.GroupHandle, null), run.owner.active_group);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    for (run.owner.group_generation_credits) |credit| try t.expect(credit == null);
    const owner = run.owner.generation.?.layer_owner.?;
    try t.expectEqual(@as(usize, 0), owner.instance_count);
    for (owner.instances, owner.fallback_instances) |original, fallback| try t.expect(original == null and fallback == null);
    try collect(files); // Actual Worker cancellation completes before window retirement.
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    const retry = try run.owner.start(run.bank.?, f.state);
    try run.pump();
    try workerDrain(files);
    try run.pump();
    try advance(run, 512);
    try t.expect((try take(run, retry)) == .executed);
    try starve(files);
    try t.expectEqual(f.fallback, (try run.owner.snapshotV1()).rendering_segment);
}

test "public stop retains real switch history without adopting an unavailable source coordinate" {
    const files = try f.Files.create(true);
    defer files.finish() catch @panic("unavailable observation stop cleanup failed");
    try begin(files);
    const run = files.run;
    const group = run.owner.active_group.?;
    const pcm = try run.render(2048);
    a.free(pcm);
    const actual = (try run.control.musicGroupSourceSwitch(group)).?;
    const clock_before = run.owner.generation.?.transport;
    // Author-controlled observation unavailability only; starvation and every
    // switch/stop/retirement fact below come from genuine Render execution.
    run.owner.test_source_observation_unavailable = true;
    defer run.owner.test_source_observation_unavailable = false;
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    const recorded = try run.owner.snapshotV1();
    try t.expectEqual(actual.frame, recorded.source_switch.?.frame);
    try t.expectEqual(actual.cursor, recorded.source_switch.?.cursor);
    try t.expectEqual(actual.loop_epoch, recorded.source_switch.?.loop_epoch);
    try t.expectEqual(@as(u64, 1), recorded.source_switch_count);
    try t.expectEqual(@as(u64, 1), run.owner.active_source_incarnation);
    try t.expectEqualDeep(clock_before, run.owner.generation.?.transport);
    try advance(run, 256);
    try t.expect((try take(run, stop)) == .executed);
    try collect(files);
    const stopped = try run.owner.snapshotV1();
    try t.expectEqualDeep(recorded.source_switch, stopped.source_switch);
    try t.expectEqual(@as(u64, 1), stopped.source_switch_count);
    try t.expect(!stopped.degraded and !stopped.source_switch_retirement_pending);
    try t.expectEqual(@as(?audio.runtime.GroupHandle, null), run.owner.active_group);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
}

test "late original-source resume phase collection cannot overwrite already adopted fallback clock" {
    const files = try f.Files.create(true);
    defer files.finish() catch @panic("late resume fallback cleanup failed");
    try begin(files);
    const run = files.run;
    const group = run.owner.active_group.?;
    const pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    try advance(run, 256);
    try t.expect((try take(run, pause)) == .executed);
    try workerDrain(files);
    try run.pump();
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try workerDrain(files);
    try run.pump();
    try advance(run, 256); // Real fresh-source visibility, then resume publication.
    try t.expect(run.owner.pending != null);
    try t.expectEqual(@as(u64, 1), run.owner.pending.?.source_incarnation);
    try t.expect(run.renderer.musicGroup(group).?.paused);
    const Probe = struct {
        run: *f.runtime.Run,
        called: bool = false,
        failure: ?anyerror = null,
        fn call(raw: *anyopaque, stage: music.MusicRuntime.CollectStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .after_phase_poll or self.called) return;
            self.called = true;
            // Real Render runs after this tick's phase poll. It executes the
            // published resume, then exhausts actual fresh PCM without Worker.
            const pcm = self.run.render(2048) catch |err| {
                self.failure = err;
                return;
            };
            a.free(pcm);
        }
    };
    var probe: Probe = .{ .run = run };
    run.owner.test_collect_hook = .{ .context = &probe, .call = Probe.call };
    defer run.owner.test_collect_hook = null;
    try run.pump();
    run.owner.test_collect_hook = null;
    try t.expect(probe.called and probe.failure == null);
    const actual = (try run.control.musicGroupSourceSwitch(group)).?;
    try t.expectEqual(@as(u64, 2), run.owner.active_source_incarnation);
    const adopted = run.owner.generation.?.transport;
    const observed = try run.control.musicVoiceObservation(group);
    try t.expectEqual(observed.frame, adopted.anchor_render);
    try t.expect(!adopted.paused);
    const count = (try run.owner.snapshotV1()).source_switch_count;
    // Keep the genuine refill already queued by normal prefetch, or request
    // one only if absent. Its real Worker obligation survives cancellation.
    // No job, visibility, cursor or reference field is fabricated.
    const pending_resume = run.owner.pending.?;
    const invalidation = pending_resume.invalidation orelse return error.MissingRealInvalidation;
    const continuity = pending_resume.continuity orelse return error.MissingRealContinuity;
    const service = run.owner.owned_streaming.?;
    const held = for (run.owner.generation.?.windows) |maybe| {
        if (maybe) |window| if (window.request_id == resume_ticket.request_id) {
            if (service.slots[window.binding.handle.index].pending_job == null)
                _ = try service.request(window.binding.handle);
            try t.expect(service.slots[window.binding.handle.index].pending_job != null);
            break window.binding.handle;
        };
    } else return error.MissingResumeWindow;
    try t.expect(service.slots[held.index].pending_job != null);
    try run.pump(); // The actual original-source resume receipt is acquired now.
    const resumed = try take(run, resume_ticket);
    try t.expect(resumed == .executed);
    try t.expect(resumed.executed.effective_frame < actual.frame);
    try t.expectEqualDeep(adopted, run.owner.generation.?.transport);
    try t.expectEqual(count, (try run.owner.snapshotV1()).source_switch_count);
    try t.expectEqual(@as(u64, 1), count);
    try t.expectEqual(f.original, (try run.owner.snapshotV1()).committed_segment);
    try t.expectEqual(f.fallback, (try run.owner.snapshotV1()).rendering_segment);
    try t.expectEqual(@as(?music.MusicRuntimeReceiptV1, null), try run.owner.pollReceiptV1());
    try t.expect((try run.owner.snapshotV1()).source_switch_retirement_pending);
    var found_held = false;
    for (run.owner.generation.?.windows) |maybe| if (maybe) |window| {
        if (window.binding.handle.index == held.index and window.binding.handle.generation == held.generation) {
            found_held = true;
            try t.expect(window.retiring and window.group != null and window.group.?.eql(group));
            try t.expectEqual(resume_ticket.request_id, window.request_id);
        }
    };
    try t.expect(found_held and service.slots[held.index].pending_job != null);
    // The after-phase-poll interleaving also queued a REAL invalidation. A
    // Control-only pump cannot execute that Render gate or return its schedule
    // reference; do not mislabel continuity custody as solely a Worker pin.
    try t.expect(run.owner.pending != null);
    try t.expectEqual(invalidation, run.owner.pending.?.invalidation.?);
    const manager = run.control.source_continuity_manager.?;
    try t.expect((try manager.get(continuity)).schedule_ref);
    const intent = &run.control.scheduled.intents[invalidation.index];
    try t.expectEqual(invalidation.generation, intent.generation);
    try t.expect(intent.state.load(.acquire) != 3);
    const pcm = try run.render(256); // Actual invalidation execution, no Worker.
    a.free(pcm);
    try t.expectEqual(@as(u8, 3), intent.state.load(.acquire));
    const cancelled = intent.receipt orelse return error.MissingInvalidationReceipt;
    try t.expectEqual(.cancel_too_late, cancelled.kind);
    try t.expectEqual(.too_late, cancelled.result);
    try t.expect(cancelled.effective_frame >= actual.frame);
    // Read the real receipt without calling cancellationResult, which would
    // consume the owner's intent before its ordinary collection can do so.
    try run.pump();
    try t.expect(run.owner.pending == null);
    try t.expectError(error.InvalidState, run.control.scheduleResult(pending_resume.block));
    try t.expectError(error.StaleContinuity, manager.get(continuity));
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).source_continuity_descriptors);
    const slot = &service.slots[held.index];
    try t.expect(slot.occupied and slot.generation == held.generation);
    try t.expectEqual(@as(u32, 0), slot.pcm_ring.references.load(.acquire));
    try t.expectEqual(@as(u32, 0), slot.visibility_refs);
    try t.expect(slot.pending_job != null);
    try t.expectError(error.DrainPending, service.close(held));
    try t.expect((try run.owner.snapshotV1()).source_switch_retirement_pending);
    // Only the real queued job/window remains now. Worker acknowledges actual
    // cancellation; subsequent normal collections can close its source window.
    try workerDrain(files);
    try run.pump();
    try run.pump();
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expect(!(try run.owner.snapshotV1()).source_switch_retirement_pending);
    try t.expectEqual(@as(?music.MusicRuntimeReceiptV1, null), try run.owner.pollReceiptV1());
}

fn leaveOriginalFrames(run: *f.runtime.Run, remaining: u64) !void {
    const group = run.renderer.musicGroup(run.owner.active_group.?).?;
    var available: ?u64 = null;
    for (group.layers[0..group.layer_count]) |layer| {
        const ring = layer.stream().?.ring;
        const actual = ring.renderProduced() - ring.consumed.load(.acquire);
        if (available) |first| try t.expectEqual(first, actual) else available = actual;
    }
    try t.expect(available.? > remaining);
    const pcm = try run.render(@intCast(available.? - remaining));
    a.free(pcm);
    // Read-only setup: render consumes real Worker PCM. No ring state is edited.
    for (group.layers[0..group.layer_count]) |layer| {
        const ring = layer.stream().?.ring;
        try t.expectEqual(remaining, ring.renderProduced() - ring.consumed.load(.acquire));
    }
}

fn admittedTransitionFrame(run: *f.runtime.Run) !u64 {
    const block = &(try run.control.scheduled.get(run.owner.pending.?.block)).block;
    try t.expectEqual(@as(u16, 2), block.count);
    try t.expect(block.commands[0].payload == .group_stop);
    try t.expectEqual(@as(u32, 0), block.commands[0].payload.group_stop.release_frames);
    try t.expect(block.commands[1].payload == .group_start);
    const frame = block.commands[0].identity.execute_frame;
    try t.expectEqual(frame, block.commands[1].identity.execute_frame);
    return frame;
}

// Render whole public offline quanta, without assuming requested delivery is
// identical to the renderer's generated frontier for a partial quantum.
fn framesThrough(run: *f.runtime.Run, frame: u64) u32 {
    const quantum: u64 = run.backend.adapter.quantum_frames;
    std.debug.assert(run.backend.adapter.pending_len == 0);
    const needed = frame - run.renderer.renderFrame();
    return @intCast(((needed + quantum - 1) / quantum) * quantum);
}

test "admitted hard-cut transition retires switched predecessor after genuine same-phase mixer slot reuse" {
    const files = try f.Files.createTransition();
    defer files.finish() catch @panic("transition source retirement cleanup failed");
    try begin(files);
    const run = files.run;
    const old = run.owner.active_group.?;
    const old_voice = run.renderer.musicGroup(old).?;
    try leaveOriginalFrames(run, 64);
    const before = run.renderer.renderFrame();
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.transition_state } });
    try run.pump(); // Admitted while original source is still live, before fallback.
    const pending = run.owner.pending.?;
    const target = pending.target_group.?;
    try t.expect(!target.eql(old));
    try t.expectEqual(@as(?audio.runtime.music_group.SourceSwitch, null), try run.control.musicGroupSourceSwitch(old));
    const entry_frame = try admittedTransitionFrame(run);
    try t.expectEqual(run.owner.generation.?.transport.anchor_render + 2400, entry_frame);
    try t.expect(entry_frame > before + 64);
    const reads = files.reads;
    // The admitted next-bar entry is later than the original 512-frame span.
    // One real callback interval switches A, then executes stop(A,0)+start(B).
    const pcm = try run.render(framesThrough(run, entry_frame + 64));
    a.free(pcm);
    try t.expectEqual(reads, files.reads);
    const switched = (try run.control.musicGroupSourceSwitch(old)).?;
    const terminal = (try run.control.musicGroupTerminal(old)).?;
    try t.expectEqual(before + 64, switched.frame);
    try t.expect(terminal.boundary_frame > switched.frame);
    try t.expectEqual(entry_frame, terminal.boundary_frame);
    const result = (try run.control.scheduleResult(pending.block)).?;
    try t.expectEqual(@as(u16, 2), result.count);
    for (result.receipts[0..result.count]) |record| {
        try t.expectEqual(.success, record.result);
        try t.expectEqual(.none, record.reason);
    }
    // Same mixer slot is genuinely reused; A's immutable observation can still
    // say playing. Its exact terminal and completed frontier permit retirement.
    try t.expect(old_voice == run.renderer.musicGroup(target).?);
    try t.expectEqual(.playing, (try run.control.musicVoiceObservation(old)).state);
    try run.pump();
    const receipt = try take(run, ticket);
    try t.expect(receipt == .executed);
    const status = try run.owner.snapshotV1();
    try t.expectEqual(f.transition_state, status.committed_state);
    try t.expectEqual(f.transition_segment, status.committed_segment);
    try t.expectEqual(f.transition_segment, status.rendering_segment);
    try t.expect(!status.degraded);
    try t.expectEqual(@as(u64, 1), status.source_incarnation);
    try t.expectEqual(@as(u64, 1), status.source_switch_count);
    try t.expectEqual(old.generation, status.source_switch.?.group_incarnation);
    try t.expectEqual(switched.frame, status.source_switch.?.frame);
    // The committed B clock comes from its actual transition receipt, never
    // from adopting A's already-terminal emergency coordinate during collection.
    try t.expectEqual(receipt.executed.effective_frame, run.owner.generation.?.transport.anchor_render);
    try t.expectEqual(@as(u64, 0), run.owner.generation.?.transport.anchor_elapsed);
    try collect(files);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).source_continuity_descriptors);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expect(run.owner.group_generation_credits[old.index] == null);
    try t.expect(run.owner.active_group.?.eql(target));
    try t.expect(!(try run.owner.snapshotV1()).source_switch_retirement_pending);
}

test "actual switch during remaining stop ramp survives active clear and final release proof ordering" {
    const Mode = enum { before_collection, during_tick_release, during_shutdown_release };
    for ([_]Mode{ .before_collection, .during_tick_release, .during_shutdown_release }) |mode| {
        const files = try f.Files.createExactStopRamp();
        defer files.finish() catch @panic("late stop-ramp switch cleanup failed");
        try begin(files);
        const run = files.run;
        try t.expectEqual(@as(u32, 1), run.backend.adapter.quantum_frames);
        const old = run.owner.active_group.?;
        const lead = (try run.control.earliestPlanFrame()) - run.renderer.renderFrame();
        try t.expect(audio.runtime.scheduler.default_profile.emergency_ramp_frames > 16);
        try leaveOriginalFrames(run, lead + 16);
        const before = run.renderer.renderFrame();
        const expected_stop = try run.control.earliestPlanFrame();
        try t.expectEqual(lead, expected_stop - before);
        const ticket = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
        try run.pump();
        // Collect the real stop receipt with fifteen original frames still
        // available. No fallback exists yet, although active_group is cleared.
        try advance(run, @intCast(expected_stop - before + 1));
        const receipt = try take(run, ticket);
        try t.expect(receipt == .executed);
        try t.expectEqual(expected_stop, receipt.executed.effective_frame);
        try t.expectEqual(@as(?audio.runtime.GroupHandle, null), run.owner.active_group);
        try t.expectEqual(@as(?audio.runtime.music_group.SourceSwitch, null), try run.control.musicGroupSourceSwitch(old));
        try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).source_switch_count);
        try t.expect(run.owner.group_generation_credits[old.index] != null);
        const service = run.owner.generation.?.service.?;
        var supplying_windows: usize = 0;
        for (run.owner.generation.?.windows) |entry| if (entry) |window| if (window.group) |group| {
            if (!group.eql(old)) continue;
            // A stop receipt is not source retirement: its remaining ramp can
            // still read original PCM and its Window must remain supplyable.
            try t.expect(!window.retiring);
            try t.expect(!(try service.ringFor(window.binding.handle)).stopped.load(.acquire));
            supplying_windows += 1;
        };
        try t.expectEqual(@as(usize, f.source_count), supplying_windows);
        const Probe = struct {
            run: *f.runtime.Run,
            group: audio.runtime.GroupHandle,
            called: bool = false,
            absent_before_render: bool = false,
            final_pins_returned: bool = false,
            switched: ?audio.runtime.music_group.SourceSwitch = null,
            terminal: ?audio.runtime.music_group.Terminal = null,
            failure: ?anyerror = null,
            fn render(self: *@This()) void {
                // Read the actual retained cell while the caller is serialized;
                // public Control entry points cannot be nested in its live tick.
                const slot = &self.run.control.prepared_groups[self.group.index];
                self.absent_before_render = slot.source_switch.read() == null and self.run.owner.last_source_switch == null and self.run.owner.source_switch_count == 0;
                const pcm = self.run.render(64) catch |err| {
                    self.failure = err;
                    return;
                };
                a.free(pcm);
                self.switched = slot.source_switch.read();
                self.terminal = slot.terminal.read();
                self.final_pins_returned = slot.render_pin_mask.load(.acquire) == 0;
            }
            fn call(raw: *anyopaque, stage: music.MusicRuntime.CollectStage) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (stage != .before_group_release or self.called) return;
                self.called = true;
                // Genuine Render is forced AFTER the public early history read
                // and BEFORE the lower final proof and possible slot reset.
                self.render();
            }
        };
        var probe: Probe = .{ .run = run, .group = old };
        if (mode == .before_collection) {
            probe.render();
            try run.pump();
        } else {
            run.owner.test_collect_hook = .{ .context = &probe, .call = Probe.call };
            defer run.owner.test_collect_hook = null;
            if (mode == .during_tick_release) try run.pump() else try run.owner.shutdown();
            run.owner.test_collect_hook = null;
            try t.expect(probe.called);
            if (mode == .during_tick_release) {
                // This real tick already consumed desired-voice completions
                // before the hook. Fresh completion remains pending, so lower
                // release must retain the slot; this mode is retry coverage.
                try t.expect(run.control.prepared_groups[old.index].occupied);
                try t.expect(run.owner.group_generation_credits[old.index] != null);
                try t.expect(run.owner.group_generation_credits[old.index].?.layer_controller);
                try t.expectEqual(@as(u8, 2), run.owner.group_generation_credits[old.index].?.layer_controller_count);
                var retiring_windows: usize = 0;
                for (run.owner.generation.?.windows) |entry| if (entry) |window| if (window.group) |group| {
                    if (!group.eql(old)) continue;
                    // Real source retirement has completed inside the lower
                    // DrainPending release attempt. Window admission is closed
                    // although the group/controller credit is still retained.
                    try t.expect(window.retiring);
                    try t.expect((try service.ringFor(window.binding.handle)).stopped.load(.acquire));
                    const stream_slot = &service.slots[window.binding.handle.index];
                    try t.expectEqual(window.binding.handle.generation, stream_slot.generation);
                    try t.expect(stream_slot.cancel.load(.acquire));
                    try t.expect(stream_slot.pending_job != null);
                    retiring_windows += 1;
                };
                try t.expectEqual(supplying_windows, retiring_windows);
                try run.pump(); // Actual queued completions now permit release.
            } else {
                // Host shutdown uses the ordinary guarded lower release API:
                // it consumes real completions after the hook. This is the
                // same-attempt final-proof/reset witness, without forged facts.
                try t.expect(!run.control.prepared_groups[old.index].occupied);
                try t.expect(run.owner.group_generation_credits[old.index] == null);
            }
        }
        try t.expect(probe.failure == null and probe.absent_before_render and probe.final_pins_returned);
        const switched = probe.switched orelse return error.MissingRealSwitch;
        const terminal = probe.terminal orelse return error.MissingRealTerminal;
        try t.expectEqual(expected_stop + 16, switched.frame);
        try t.expect(terminal.boundary_frame > switched.frame);
        const status = try run.owner.snapshotV1();
        try t.expectEqual(switched.frame, status.source_switch.?.frame);
        try t.expectEqual(switched.cursor, status.source_switch.?.cursor);
        try t.expectEqual(old.generation, status.source_switch.?.group_incarnation);
        try t.expectEqual(@as(u64, 1), status.source_switch_count);
        try t.expect(!status.degraded);
        try collect(files);
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
        try t.expect(run.owner.group_generation_credits[old.index] == null);
        try t.expect(!(try run.owner.snapshotV1()).source_switch_retirement_pending);
        try t.expectEqual(@as(u64, 1), (try run.owner.snapshotV1()).source_switch_count);
        try t.expectEqual(@as(?music.MusicRuntimeReceiptV1, null), try run.owner.pollReceiptV1());
    }
}

test "observed-control deferred fallback adoption holds proven bar across real boundary and preserves accepted pause" {
    const files = try f.Files.createObservedBar();
    defer files.finish() catch @panic("observed bar fallback cleanup failed");
    try begin(files);
    const run = files.run;
    const group = run.owner.active_group.?;
    const initial_parameter = try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = 0.5 } });
    try run.pump();
    try advance(run, 256);
    try t.expect((try take(run, initial_parameter)) == .executed);
    // Three real additional decode/accept rounds yield 4096 original frames.
    // The next queued refill is withheld; source starvation is before the
    // authored 4800-frame first bar, while the callback ends beyond that bar.
    for (0..3) |_| {
        try workerDrain(files);
        try run.pump();
    }
    const original_clock = run.owner.generation.?.transport;
    const first_bar = original_clock.anchor_render + 4800;
    run.owner.test_source_observation_unavailable = true;
    defer run.owner.test_source_observation_unavailable = false;
    const pcm = try run.render(4608);
    a.free(pcm);
    const actual = (try run.control.musicGroupSourceSwitch(group)).?;
    try t.expect(actual.frame < first_bar and actual.frame >= first_bar - 1024);
    try t.expect(run.renderer.renderFrame() > first_bar);
    try run.pump();
    try t.expectEqual(@as(u64, 1), run.owner.active_source_incarnation);
    try t.expectEqualDeep(original_clock, run.owner.generation.?.transport);
    try t.expectEqual(@as(u64, 0), run.owner.generation.?.director.?.current_bar);
    try t.expectEqual(@as(u64, 1), (try run.owner.snapshotV1()).source_switch_count);
    const pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    const accepted = (try run.owner.pollReceiptV1()).?;
    try t.expectEqual(pause, accepted.ticket);
    try t.expect(accepted.event == .accepted);
    try t.expectEqual(@as(?music.MusicRuntimeReceiptV1, null), try run.owner.pollReceiptV1());
    try t.expect(run.owner.paused_coordinate == null);
    try t.expectEqual(@as(u64, 0), run.owner.generation.?.director.?.current_bar);
    run.owner.test_source_observation_unavailable = false;
    try run.pump();
    try t.expectEqual(@as(u64, 2), run.owner.active_source_incarnation);
    try advance(run, 256);
    try t.expect((try take(run, pause)) == .executed);
    try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try advance(run, 256);
    try t.expect((try take(run, resume_ticket)) == .executed);
    const parameter = try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = 0.25 } });
    try run.pump();
    try advance(run, 256);
    try t.expect((try take(run, parameter)) == .executed);
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try collect(files);
    try t.expect((try take(run, stop)) == .executed);
    try t.expectEqual(@as(u64, 1), (try run.owner.snapshotV1()).source_switch_count);
}

test "late streamed target entry then fallback keeps physical Director time current and skips ended predecessor driver" {
    const files = try f.Files.createStreamingTransition();
    defer files.finish() catch @panic("streamed target fallback cleanup failed");
    try begin(files);
    const run = files.run;
    const old = run.owner.active_group.?;
    const parameter = try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = 0.5 } });
    try run.pump();
    try advance(run, 256);
    try t.expect((try take(run, parameter)) == .executed);
    // Keep A genuinely supplied up to its authored next-bar boundary. Without
    // these Worker/capture gates, the longer legal next_bar plan would starve A
    // first and exercise a different race from the intended B-only switch.
    const expected_entry = run.owner.generation.?.transport.anchor_render + 4800;
    while (true) {
        const voice = run.renderer.musicGroup(old).?;
        var available: u64 = std.math.maxInt(u64);
        for (voice.layers[0..voice.layer_count]) |layer| {
            const ring = layer.stream().?.ring;
            available = @min(available, ring.renderProduced() - ring.consumed.load(.acquire));
        }
        try t.expect((try run.control.musicGroupSourceSwitch(old)) == null);
        try t.expect(expected_entry >= try run.control.earliestPlanFrame());
        if (available >= expected_entry - run.renderer.renderFrame()) break;
        try workerDrain(files);
        try run.pump();
        try advance(run, 64); // Actual accepted-PCM visibility gate.
    }
    const transition = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.transition_state } });
    try run.pump();
    try workerDrain(files);
    try run.pump();
    const target = run.owner.pending.?.target_group.?;
    const entry_frame = try admittedTransitionFrame(run);
    try t.expectEqual(expected_entry, entry_frame);
    const prepared = &run.control.prepared_groups[target.index].prepared;
    var target_available: u64 = std.math.maxInt(u64);
    for (prepared.layers[0..prepared.layer_count]) |layer| {
        const ring = layer.stream.?.ring;
        // Actual accepted Worker PCM; its visibility is applied by the genuine
        // upcoming Render gate. No further Worker runs inside the hook.
        target_available = @min(target_available, ring.produced.load(.acquire) - ring.consumed.load(.acquire));
    }
    try t.expect(target_available > 0);
    const old_clock = run.owner.generation.?.transport;
    const Probe = struct {
        run: *f.runtime.Run,
        render_frames: u32,
        called: bool = false,
        failure: ?anyerror = null,
        fn call(raw: *anyopaque, stage: music.MusicRuntime.CollectStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .after_phase_poll or self.called) return;
            self.called = true;
            const pcm = self.run.render(self.render_frames) catch |err| {
                self.failure = err;
                return;
            };
            a.free(pcm);
        }
    };
    var probe: Probe = .{ .run = run, .render_frames = framesThrough(run, entry_frame + target_available + 64) };
    run.owner.test_collect_hook = .{ .context = &probe, .call = Probe.call };
    defer run.owner.test_collect_hook = null;
    try run.pump();
    run.owner.test_collect_hook = null;
    try t.expect(probe.called and probe.failure == null);
    const actual = (try run.control.musicGroupSourceSwitch(target)).?;
    try t.expectEqual(entry_frame + target_available, actual.frame);
    try t.expect((try run.control.musicGroupSourceSwitch(old)) == null);
    try t.expectEqual(entry_frame, (try run.control.musicGroupTerminal(old)).?.boundary_frame);
    try t.expect(run.owner.active_group.?.eql(old)); // Its entry receipt is still uncollected.
    try t.expectEqualDeep(old_clock, run.owner.generation.?.transport);
    try t.expectEqual(@as(u64, 0), run.owner.generation.?.director.?.current_bar);
    try t.expect(run.renderer.renderFrame() > old_clock.anchor_render + 4800);
    try run.pump();
    const entered = try take(run, transition);
    try t.expect(entered == .executed);
    try t.expectEqual(entry_frame, entered.executed.effective_frame);
    try t.expect(entered.executed.effective_frame < actual.frame);
    try t.expectEqual(run.renderer.renderFrame(), run.owner.generation.?.director.?.current_frame);
    const status = try run.owner.snapshotV1();
    try t.expectEqual(f.transition_state, status.committed_state);
    try t.expectEqual(f.transition_segment, status.committed_segment);
    try t.expectEqual(f.fallback, status.rendering_segment);
    try t.expectEqual(@as(u64, 2), status.source_incarnation);
    try t.expectEqual(@as(u64, 1), status.source_switch_count);
    try t.expectEqual(f.transition_segment, status.source_switch.?.original_segment);
    try t.expectEqual(actual.frame, status.source_switch.?.frame);
    const changed = try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = 0.25 } });
    try run.pump();
    try advance(run, 256);
    try t.expect((try take(run, changed)) == .executed);
    try collect(files);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(u64, 1), (try run.owner.snapshotV1()).source_switch_count);
}

test "ordinary resident transition entry and global bars are independent of irregular Control collection" {
    const resident = f.runtime.source;
    var entry_frames: [2]u64 = undefined;
    var entered_bars: [2]u64 = undefined;
    var global_bars: [2]u64 = undefined;
    for ([_]bool{ false, true }, 0..) |irregular, index| {
        const run = try f.runtime.Run.create(.{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 64 });
        defer run.finish() catch @panic("resident transition cadence cleanup failed");
        // Existing genuine authored resident bank: no streaming, emergency
        // fallback, fabricated clock, or changes to completed bank metadata.
        try run.load();
        const start = try run.start();
        const started = try take(run, start);
        try t.expect(started == .executed);
        const start_frame = started.executed.effective_frame;
        const old = run.owner.active_group.?;
        const transition = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = resident.state_active } });
        try run.pump();
        try t.expect(run.owner.pending != null);
        const expected_entry_frame = start_frame + resident.bar_frames;
        const span: u32 = @intCast(3 * resident.bar_frames);
        if (irregular) {
            const pcm = try run.render(span);
            a.free(pcm);
            const ended = (try run.control.musicGroupTerminal(old)).?;
            try t.expectEqual(expected_entry_frame, ended.boundary_frame);
            // The old Director has not observed any intervening musical bar.
            // Its actual retained terminal is nevertheless at the first bar.
            try t.expectEqual(@as(u64, 0), run.owner.generation.?.director.?.current_bar);
            try run.pump();
        } else {
            var remaining = span;
            while (remaining != 0) {
                const frames = @min(remaining, 256);
                try advance(run, frames);
                remaining -= frames;
            }
        }
        const entered = try take(run, transition);
        try t.expect(entered == .executed);
        const director = run.owner.generation.?.director.?;
        const expected_entered_bar = (entered.executed.effective_frame - start_frame) / resident.bar_frames;
        const expected_global_bar = (run.renderer.renderFrame() - start_frame) / resident.bar_frames;
        try t.expectEqual(expected_entry_frame, entered.executed.effective_frame);
        try t.expectEqual(@as(u64, 1), expected_entered_bar);
        try t.expectEqual(@as(u64, 3), expected_global_bar);
        try t.expectEqual(expected_entered_bar, director.entered_bar);
        try t.expectEqual(expected_global_bar, director.current_bar);
        try t.expectEqual(run.renderer.renderFrame(), director.current_frame);
        try t.expectEqual(entered.executed.effective_frame, run.owner.generation.?.transport.anchor_render);
        const status = try run.owner.snapshotV1();
        try t.expectEqual(resident.state_active, status.committed_state);
        try t.expectEqual(resident.segment_active, status.committed_segment);
        try t.expectEqual(resident.segment_active, status.rendering_segment);
        try t.expect(!status.degraded and status.source_switch == null);
        try t.expectEqual(@as(u64, 0), status.source_switch_count);
        entry_frames[index] = entered.executed.effective_frame;
        entered_bars[index] = director.entered_bar;
        global_bars[index] = director.current_bar;
    }
    try t.expectEqual(entry_frames[0], entry_frames[1]);
    try t.expectEqual(entered_bars[0], entered_bars[1]);
    try t.expectEqual(global_bars[0], global_bars[1]);
}
