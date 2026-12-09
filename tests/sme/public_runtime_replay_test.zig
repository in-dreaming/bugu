//! New bounded public recorder/recompute tests. These do not replace TASK-021's
//! stopped whole-workflow acceptance or claim streaming/device replay coverage.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const fills = @import("sme-runtime-resident-fills-fixture");
const music = f.music;
const trace = music.trace;
const public = music.PublicReplayV1;
const a = std.testing.allocator;
const t = std.testing;
const limit = f.audio.runtime.max_control_drain;

fn finish(run: *f.Run) void {
    // Cleanup follows capture/export and cannot retroactively certify a trace.
    run.owner.failRecordingV1();
    run.finish() catch unreachable;
}
fn create() !*f.Run {
    return createFillMode(.full_span);
}
fn createFillMode(mode: @FieldType(music.MusicRuntimeConfigV1, "streamed_fill_mode")) !*f.Run {
    const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated, .streamed_fill_mode = mode });
    errdefer finish(run);
    try run.load();
    return run;
}
fn tick(run: *f.Run) !void {
    _ = try run.owner.recordControlTickV1(limit);
}
fn render(run: *f.Run, pcm: *std.ArrayList(f32), frames: u32) !void {
    const old = pcm.items.len;
    try pcm.resize(a, old + @as(usize, frames) * 2);
    try run.owner.recordRenderV1(pcm.items[old..], frames);
}
fn session(run: *f.Run, pcm: *std.ArrayList(f32)) !void {
    try run.owner.beginRecordingV1(.resident_serial_v1);
    try t.expect(!run.owner.recordingHeader().complete);
    _ = try run.owner.start(run.bank.?, f.source.state_calm);
    try tick(run);
    // Commands are copied before the first renderer call, not from its results.
    var prepared: usize = 0;
    var planned: usize = 0;
    var published: usize = 0;
    for (run.owner.scheduleRecords()) |entry| if (entry == .event) {
        const event = entry.event;
        switch (event.kind) {
            .plan_prepared => {
                prepared += 1;
                try t.expectEqual(@as(u64, 0), event.sequence);
            },
            .planned => {
                planned += 1;
                try t.expectEqual(@as(u64, 128), event.planned_frame);
                try t.expectEqual(@as(u64, 1), event.sequence);
            },
            .published => published += 1,
            .executed => return error.EarlyExecution,
            else => {},
        }
    };
    try t.expectEqual(@as(usize, 1), prepared);
    try t.expectEqual(prepared, planned);
    try t.expectEqual(planned, published);
    try render(run, pcm, 64);
    try tick(run); // real empty tick with the initial command still pending
    try render(run, pcm, 192);
    try tick(run);
    try t.expectEqual(f.source.state_calm, (try run.owner.snapshotV1()).committed_state);
    _ = try run.owner.submitV1(run.bank.?, .pause);
    try tick(run);
    try render(run, pcm, 256);
    try tick(run);
    try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    _ = try run.owner.submitV1(run.bank.?, .@"resume");
    try tick(run);
    try render(run, pcm, 256);
    try tick(run);
    try t.expectEqual(.playing, (try run.owner.snapshotV1()).state);
    _ = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try tick(run);
    try render(run, pcm, 256);
    try tick(run);
    try run.owner.endRecordingV1();
    try t.expect(run.owner.recordingHeader().complete);
    try t.expect(f.peak(pcm.items) > 0.001);
}
fn encode(run: *f.Run, inputs: []const trace.Input) ![]u8 {
    const bytes = try a.alloc(u8, 1024 * 1024);
    errdefer a.free(bytes);
    const encoded = try trace.encode(trace.Input, bytes, run.owner.recordingHeader(), inputs);
    const owned = try a.dupe(u8, encoded);
    a.free(bytes);
    return owned;
}
fn replay(run: *f.Run, original: *f.Run, inputs: []const trace.Input, schedule: []const trace.ScheduleEntry) !public.Result {
    const bytes = try encode(original, inputs);
    defer a.free(bytes);
    return public.recompute(run.owner, a, trace.inputEnvelope(original.owner.recordingHeader(), bytes), schedule);
}

test "public resident profile records actual plans gates empty ticks and irregular render partitions" {
    // An unused rolling opt-in is deliberately absent from the resident replay
    // wire. Both originals must normalize to identical full-span planning and
    // replay through a fresh strict-default runtime without an extra input.
    const Mode = @FieldType(music.MusicRuntimeConfigV1, "streamed_fill_mode");
    for ([_]Mode{ .full_span, .rolling_high_watermark }) |mode| {
        const original = try createFillMode(mode);
        defer finish(original);
        var pcm: std.ArrayList(f32) = .empty;
        defer pcm.deinit(a);
        try t.expectEqual(mode, original.owner.config_v1.streamed_fill_mode);
        try t.expectEqual(.full_span, original.owner.generation.?.fill_pcm_mode);
        try session(original, &pcm);
        try t.expectEqual(.full_span, original.owner.generation.?.scratch_plan.?.fill_pcm_mode);
        try public.validate(original.owner.replayInputs());
        var request_count: usize = 0;
        var admission_count: usize = 0;
        for (original.owner.replayInputs()) |input| switch (input.payload) {
            .request => |request| {
                request_count += 1;
                try t.expectEqual(request_count, request.request_id);
            },
            .admission => admission_count += 1,
            else => {},
        };
        try t.expectEqual(@as(usize, 4), request_count);
        try t.expectEqual(@as(usize, 4), admission_count);
        const candidate = try create();
        defer finish(candidate);
        try t.expectEqual(.full_span, candidate.owner.config_v1.streamed_fill_mode);
        try t.expectEqual(.full_span, candidate.owner.generation.?.fill_pcm_mode);
        var result = try replay(candidate, original, original.owner.replayInputs(), original.owner.scheduleRecords());
        defer result.deinit();
        try t.expectEqual(.full_span, candidate.owner.generation.?.scratch_plan.?.fill_pcm_mode);
        try t.expectEqualSlices(f32, pcm.items, result.samples);
        const left = try a.alloc(u8, 1024 * 1024);
        defer a.free(left);
        const right = try a.alloc(u8, 1024 * 1024);
        defer a.free(right);
        try t.expectEqualSlices(u8, try trace.encode(trace.ScheduleEntry, left, original.owner.recordingHeader(), original.owner.scheduleRecords()), try trace.encode(trace.ScheduleEntry, right, candidate.owner.recordingHeader(), candidate.owner.scheduleRecords()));
        const envelope = try original.owner.exportReplayV1(left);
        var decoded = try trace.decodeInputEnvelope(a, envelope, 4096);
        defer decoded.deinit();
        try t.expectEqualDeep(original.owner.replayInputs(), decoded.records);
        try t.expect(!music.capabilities.full_runtime);
    }
}

test "public replay rejects changed acceptance order frame batch hash gate and canonical command identity" {
    const original = try create();
    defer finish(original);
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(a);
    try session(original, &pcm);
    for (0..5) |mutation| {
        const changed = try a.dupe(trace.Input, original.owner.replayInputs());
        defer a.free(changed);
        for (changed) |*input| {
            if (mutation < 3 and input.payload == .request) {
                switch (mutation) {
                    0 => input.payload.request.producer_order += 1,
                    1 => input.position.accepted_control_frame += 1,
                    2 => input.payload.request.request_id += 1,
                    else => unreachable,
                }
                break;
            }
            if (mutation >= 3 and input.payload == .admission) {
                if (mutation == 3) input.payload.admission.content_hash[0] ^= 1 else input.payload.admission.gate += 1;
                break;
            }
        }
        const candidate = try create();
        defer finish(candidate);
        if (replay(candidate, original, changed, original.owner.scheduleRecords())) |result| {
            a.free(result.samples);
            return error.AcceptedCorruptRecording;
        } else |_| {}
        try t.expect(!candidate.owner.recordingHeader().complete);
    }
    const changed = try a.dupe(trace.ScheduleEntry, original.owner.scheduleRecords());
    defer a.free(changed);
    for (changed) |*entry| if (entry.* == .event and entry.event.kind == .planned) {
        entry.event.command_id += 1;
        break;
    };
    const candidate = try create();
    defer finish(candidate);
    try t.expectError(error.ScheduleMismatch, replay(candidate, original, original.owner.replayInputs(), changed));
}

test "public replay missing marker EOF admission and unfinished batch cannot certify a prefix" {
    const original = try create();
    defer finish(original);
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(a);
    try session(original, &pcm);
    const inputs = original.owner.replayInputs();
    try t.expectError(error.IncompleteTrace, public.validate(inputs[1..]));
    try t.expectError(error.IncompleteTrace, public.validate(inputs[0 .. inputs.len - 1]));
    for ([_]bool{ false, true }) |remove_gate| {
        var changed: std.ArrayList(trace.Input) = .empty;
        defer changed.deinit(a);
        var removed = false;
        for (inputs) |input| {
            if (!removed and (if (remove_gate) input.payload == .admission else input.payload == .runtime_step and input.payload.runtime_step.kind == .control_tick)) {
                removed = true;
                continue;
            }
            try changed.append(a, input);
        }
        const candidate = try create();
        defer finish(candidate);
        if (replay(candidate, original, changed.items, original.owner.scheduleRecords())) |result| {
            a.free(result.samples);
            return error.AcceptedMissingFact;
        } else |_| {}
    }
    const pending = try create();
    defer finish(pending);
    try pending.owner.beginRecordingV1(.resident_serial_v1);
    _ = try pending.owner.start(pending.bank.?, f.source.state_calm);
    try tick(pending);
    try t.expectError(error.IncompleteTrace, pending.owner.endRecordingV1());
    try t.expect(!pending.owner.recordingHeader().complete);
}

test "public recorder rejects unsupported driver foreign lower ingress unrecorded calls and real overflow" {
    const split = try f.Run.create(.{});
    defer finish(split);
    try split.load();
    try t.expectError(error.UnsupportedCapability, split.owner.beginRecordingV1(.resident_serial_v1));
    const foreign = try create();
    defer finish(foreign);
    try foreign.owner.beginRecordingV1(.resident_serial_v1);
    try foreign.control.submitBus(.{ .bus = .master, .gain = 0.5, .ramp_frames = 1 });
    try t.expectError(error.IncompleteTrace, tick(foreign));
    const missed = try create();
    defer finish(missed);
    try missed.owner.beginRecordingV1(.resident_serial_v1);
    var pcm: [64]f32 = undefined;
    missed.renderer.render(&pcm, 32, 2);
    try t.expectError(error.IncompleteTrace, tick(missed));
    const overflow = try create();
    defer finish(overflow);
    try overflow.owner.beginRecordingV1(.resident_serial_v1);
    var saw_overflow = false;
    for (0..4096) |_| tick(overflow) catch |err| {
        try t.expectEqual(error.IncompleteTrace, err);
        saw_overflow = true;
        break;
    };
    try t.expect(saw_overflow and !overflow.owner.recordingHeader().complete);
}

const wire_marker: trace.Input = .{
    .position = .{ .accepted_control_frame = 0, .control_tick = 0, .input_order = 0 },
    .payload = .{ .runtime_step = .{ .kind = .begin, .context = 7, .render_call_sequence = 0, .render_gate = 0, .next_command_sequence = 1, .next_request_id = 1 } },
};
test "public step additive fixed-width golden export roundtrip and explicit unknown profile rejection" {
    var bytes: [512]u8 = undefined;
    var encoder: trace.codec.Encoder = .{ .bytes = &bytes };
    try encoder.put(wire_marker);
    try t.expectEqualSlices(u8, @embedFile("public_runtime_step_v1.golden"), bytes[0..encoder.offset]);
    try t.expectEqual(@as(u16, 11), @intFromEnum(trace.schema.InputTag.acoustic_observation));
    try t.expectEqual(@as(u16, 12), @intFromEnum(trace.schema.InputTag.runtime_step));
    var bad = wire_marker;
    bad.payload.runtime_step.profile = @enumFromInt(65535);
    try t.expectError(error.UnknownVersion, bad.validate());
    bad = wire_marker;
    bad.payload.runtime_step.version = 2;
    try t.expectError(error.UnknownVersion, bad.validate());
    const run = try create();
    defer finish(run);
    try run.owner.beginRecordingV1(.resident_serial_v1);
    try tick(run);
    try run.owner.endRecordingV1();
    const json = try trace.exportJson(trace.Input, a, run.owner.recordingHeader(), run.owner.replayInputs(), .{ .path = "/private/no-export.wav" });
    defer a.free(json);
    try t.expect(std.mem.indexOf(u8, json, "/private/no-export.wav") == null);
    var decoded = try trace.importJson(trace.Input, a, json, 4096);
    defer decoded.deinit();
    try t.expectEqualDeep(run.owner.replayInputs(), decoded.records);
    const csv = try trace.exportCsv(trace.Input, a, run.owner.recordingHeader(), run.owner.replayInputs(), .{});
    defer a.free(csv);
    try t.expect(std.mem.indexOf(u8, csv, "ReplayInputV2") != null);
}

fn renderTo(run: *f.Run, pcm: *std.ArrayList(f32), frame: u64) !void {
    while (run.renderer.renderFrame() < frame) try render(run, pcm, @intCast(@min(run.owner.config.quantum_frames, frame - run.renderer.renderFrame())));
}
fn awaitFillPause(run: *f.Run, pcm: *std.ArrayList(f32), pause: music.MusicRequestTicketV1, interrupted: music.MusicRequestTicketV1) !music.PhaseReceipt {
    var accepted: usize = 0;
    var cancellations: usize = 0;
    var phase: ?music.PhaseReceipt = null;
    for (0..64) |_| {
        try render(run, pcm, 32);
        try tick(run);
        while (try run.owner.pollReceiptV1()) |receipt| {
            if (std.meta.eql(receipt.ticket, pause)) switch (receipt.event) {
                .accepted => accepted += 1,
                .terminal => |terminal| {
                    try t.expect(phase == null);
                    try t.expect(terminal == .executed);
                    phase = terminal.executed;
                },
            } else if (std.meta.eql(receipt.ticket, interrupted) and receipt.event == .terminal) {
                try t.expect(receipt.event.terminal == .rejected);
                try t.expectEqual(.cancelled, receipt.event.terminal.rejected);
                cancellations += 1;
            }
        }
        if (phase != null) break;
    }
    const actual = phase orelse return error.MissingPauseTerminal;
    try t.expectEqual(@as(usize, 1), accepted);
    try t.expectEqual(@as(usize, 1), cancellations);
    try t.expectEqual(.executed, actual.outcome);
    try t.expect(actual.effective_frame <= run.renderer.renderFrame());
    const status = try run.owner.snapshotV1();
    try t.expectEqual(.paused, status.state);
    try t.expectEqual(fills.segments[1], status.rendering_segment);
    try t.expectEqual(fills.state_source, status.committed_state);
    var actual_partial: usize = 0;
    for (run.owner.scheduleRecords()) |entry| if (entry == .event and entry.event.kind == .superseded_after_partial) {
        try t.expect(entry.event.effective_frame <= actual.effective_frame);
        actual_partial += 1;
    };
    try t.expectEqual(@as(usize, 1), actual_partial);
    return actual;
}

test "public resident two-fill planner recomputes actual partial cancellation and resumed suffix" {
    const original = try fills.create(.{}, .integrated);
    defer finish(original);
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(a);
    try original.owner.beginRecordingV1(.resident_serial_v1);
    _ = try original.owner.start(original.bank.?, fills.state_source);
    try tick(original);
    try renderTo(original, &pcm, 256);
    try tick(original);
    const interrupted = try original.owner.submitV1(original.bank.?, .{ .set_state = .{ .state = fills.state_target } });
    try tick(original);
    try renderTo(original, &pcm, fills.start_frame + fills.bar_frames + 64);
    try tick(original);
    const pause = try original.owner.submitV1(original.bank.?, .pause);
    const requested_frame = original.renderer.renderFrame();
    try tick(original);
    const paused = try awaitFillPause(original, &pcm, pause, interrupted);
    try t.expect(paused.effective_frame > requested_frame);
    _ = try original.owner.submitV1(original.bank.?, .@"resume");
    try tick(original);
    // Resume is one request; its real follow-on fill plan is internally owned.
    for (0..220) |_| {
        try render(original, &pcm, 32);
        try tick(original);
        if ((try original.owner.snapshotV1()).committed_state == fills.state_target) break;
    }
    try t.expectEqual(fills.state_target, (try original.owner.snapshotV1()).committed_state);
    try original.owner.endRecordingV1();
    var cancelled: usize = 0;
    for (original.owner.scheduleRecords()) |entry| if (entry == .event and entry.event.kind == .superseded_after_partial) {
        cancelled += 1;
    };
    try t.expect(cancelled != 0);
    const candidate = try fills.create(.{}, .integrated);
    defer finish(candidate);
    var result = try replay(candidate, original, original.owner.replayInputs(), original.owner.scheduleRecords());
    defer result.deinit();
    try t.expectEqualSlices(f32, pcm.items, result.samples);
}

test "public queued preparation stays distinct from later real publication and late admission" {
    const original = try create();
    defer finish(original);
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(a);
    try original.owner.beginRecordingV1(.resident_serial_v1);
    _ = try original.owner.start(original.bank.?, f.source.state_calm);
    _ = try original.owner.recordControlTickV1(0);
    var prepared: usize = 0;
    for (original.owner.scheduleRecords()) |entry| if (entry == .event) {
        if (entry.event.kind == .plan_prepared) prepared += 1;
        try t.expect(entry.event.kind != .planned and entry.event.kind != .published and entry.event.kind != .executed);
    };
    try t.expectEqual(@as(usize, 1), prepared);
    // Rendering before actual lower publication makes this real batch late.
    try render(original, &pcm, 256);
    try tick(original);
    try render(original, &pcm, 256);
    try tick(original);
    try original.owner.endRecordingV1();
    var late: usize = 0;
    for (original.owner.replayInputs()) |input| if (input.payload == .admission and input.payload.admission.disposition == .late) {
        late += 1;
    };
    try t.expectEqual(@as(usize, 1), late);
    try t.expectEqual(@as(f32, 0), f.peak(pcm.items));
    const candidate = try create();
    defer finish(candidate);
    var result = try replay(candidate, original, original.owner.replayInputs(), original.owner.scheduleRecords());
    defer result.deinit();
    try t.expectEqualSlices(f32, pcm.items, result.samples);
}

test "public accepted tickets recompute cancellation without depending on earlier enqueue time" {
    const original = try create();
    defer finish(original);
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(a);
    try original.owner.beginRecordingV1(.resident_serial_v1);
    _ = try original.owner.start(original.bank.?, f.source.state_calm);
    _ = try original.owner.submitV1(original.bank.?, .pause);
    try tick(original);
    // Both tickets were enqueued earlier, but each has its real separate
    // acceptance tick. Recompute enqueues only at those accepted ticks.
    try tick(original);
    try render(original, &pcm, 256);
    try tick(original);
    var acquired: [2]trace.schema.Admission = undefined;
    var acquired_count: usize = 0;
    for (original.owner.replayInputs()) |input| if (input.payload == .admission) {
        try t.expect(acquired_count < acquired.len);
        acquired[acquired_count] = input.payload.admission;
        acquired_count += 1;
    };
    try t.expectEqual(@as(usize, 2), acquired_count);
    try t.expectEqual(.invalidations, acquired[0].kind);
    try t.expectEqual(.commands, acquired[1].kind);
    try t.expectEqual(acquired[0].gate, acquired[1].gate);
    try t.expect(acquired[0].gate_order < acquired[1].gate_order);
    try original.owner.endRecordingV1();
    try t.expectEqual(@as(f32, 0), f.peak(pcm.items));
    var executed: usize = 0;
    for (original.owner.scheduleRecords()) |entry| if (entry == .event and entry.event.kind == .executed) {
        executed += 1;
    };
    try t.expectEqual(@as(usize, 0), executed);
    const candidate = try create();
    defer finish(candidate);
    var result = try replay(candidate, original, original.owner.replayInputs(), original.owner.scheduleRecords());
    defer result.deinit();
    try t.expectEqualSlices(f32, pcm.items, result.samples);
}

test "public submit then render then accept replays the accepted frontier instead of enqueue timing" {
    const original = try create();
    defer finish(original);
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(a);
    try original.owner.beginRecordingV1(.resident_serial_v1);
    _ = try original.owner.start(original.bank.?, f.source.state_calm);
    try render(original, &pcm, 256);
    try t.expectEqual(@as(f32, 0), f.peak(pcm.items));
    try tick(original);
    try render(original, &pcm, 256);
    try tick(original);
    try original.owner.endRecordingV1();
    var accepted = false;
    for (original.owner.replayInputs()) |input| if (input.payload == .request) {
        accepted = true;
        try t.expectEqual(@as(u64, 256), input.position.accepted_control_frame);
    };
    try t.expect(accepted and f.peak(pcm.items) > 0.001);
    const candidate = try create();
    defer finish(candidate);
    var result = try replay(candidate, original, original.owner.replayInputs(), original.owner.scheduleRecords());
    defer result.deinit();
    try t.expectEqualSlices(f32, pcm.items, result.samples);
}

test "public recorder rejects actual foreign reservations before begin and between owned steps" {
    for ([_]bool{ false, true }) |during| {
        const run = try create();
        defer finish(run);
        if (during) {
            try run.owner.beginRecordingV1(.resident_serial_v1);
            _ = try run.owner.start(run.bank.?, f.source.state_calm);
            try tick(run);
        }
        const foreign = try run.control.reserveInstance();
        defer {
            run.owner.failRecordingV1();
            run.control.submitStop(.{ .instance = foreign, .fade_frames = 0 }) catch unreachable;
            run.pump() catch unreachable;
        }
        if (during) try t.expectError(error.UnsupportedCapability, tick(run)) else try t.expectError(error.UnsupportedCapability, run.owner.beginRecordingV1(.resident_serial_v1));
        try t.expect(!run.owner.recordingHeader().complete);
    }
}

test "public recorder rejects transient reservation identities from real failed SFX submission" {
    for ([_]bool{ false, true }) |during| {
        const run = try create();
        defer finish(run);
        if (during) try run.owner.beginRecordingV1(.resident_serial_v1);
        const lease = try run.owner.acquireSoundV1(run.bank.?, f.source.sound_sfx);
        defer lease.release();
        try t.expectError(error.InvalidArgument, run.control.submitNewPlay(lease.owner, .{ .gain = std.math.nan(f32) }));
        try t.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
        if (during) try t.expectError(error.IncompleteTrace, tick(run)) else try t.expectError(error.InvalidState, run.owner.beginRecordingV1(.resident_serial_v1));
        try t.expect(!run.owner.recordingHeader().complete);
    }
}

test "public recompute drains actual diagnostic phases beyond the finite copy queue" {
    const original = try create();
    defer finish(original);
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(a);
    try original.owner.beginRecordingV1(.resident_serial_v1);
    _ = try original.owner.start(original.bank.?, f.source.state_calm);
    try tick(original);
    try render(original, &pcm, 256);
    try tick(original);
    var phase_count: usize = 0;
    while (try original.owner.pollPhaseReceiptV1() != null) {
        phase_count += 1;
    }
    for (0..260) |i| {
        _ = try original.owner.submitV1(original.bank.?, if (i % 2 == 0) .pause else .@"resume");
        try tick(original);
        try render(original, &pcm, 256);
        try tick(original);
        while (try original.owner.pollPhaseReceiptV1() != null) {
            phase_count += 1;
        }
        while (try original.owner.pollReceiptV1() != null) {}
    }
    try t.expect(phase_count > 256);
    try original.owner.endRecordingV1();
    try t.expect(original.owner.recordingHeader().complete);
    const candidate = try create();
    defer finish(candidate);
    var result = try replay(candidate, original, original.owner.replayInputs(), original.owner.scheduleRecords());
    defer result.deinit();
    try t.expectEqualSlices(f32, pcm.items, result.samples);
}

test "public recorder foreign thread rejection does not read or poison Control evidence" {
    const run = try create();
    defer finish(run);
    try run.owner.beginRecordingV1(.resident_serial_v1);
    const before = run.owner.replayInputs().len;
    const Foreign = struct {
        run: *f.Run,
        failure: ?anyerror = null,
        fn call(self: *@This()) void {
            self.check() catch |err| {
                self.failure = err;
            };
        }
        fn check(self: *@This()) !void {
            var output: [64]f32 = undefined;
            var bytes: [512]u8 = undefined;
            try t.expectError(error.WrongThread, self.run.owner.recordRenderV1(&output, 32));
            try t.expectError(error.WrongThread, self.run.owner.recordControlTickV1(limit));
            try t.expectError(error.WrongThread, self.run.owner.endRecordingV1());
            try t.expectError(error.WrongThread, self.run.owner.beginRecordingV1(.resident_serial_v1));
            try t.expectError(error.WrongThread, self.run.owner.exportReplayV1(&bytes));
            self.run.owner.failRecordingV1();
        }
    };
    var foreign: Foreign = .{ .run = run };
    const thread = try std.Thread.spawn(.{}, Foreign.call, .{&foreign});
    thread.join();
    try t.expect(foreign.failure == null);
    try t.expectEqual(before, run.owner.replayInputs().len);
    try t.expect(!run.owner.incomplete);
    try tick(run);
    try run.owner.endRecordingV1();
    try t.expect(run.owner.recordingHeader().complete);
}

test "public recorder rejects prepared locally cancelled released external batch history" {
    for ([_]bool{ false, true }) |during| {
        const run = try create();
        defer finish(run);
        var pcm: std.ArrayList(f32) = .empty;
        defer pcm.deinit(a);
        if (during) {
            try run.owner.beginRecordingV1(.resident_serial_v1);
            _ = try run.owner.start(run.bank.?, f.source.state_calm);
            try tick(run);
            try render(run, &pcm, 256);
            try tick(run);
        }
        const sequence = run.control.next_sequence.load(.acquire);
        const reservation = run.control.instanceReservationFrontier();
        const batch = run.control.scheduled.next_batch_id;
        const at = try run.control.earliestPlanFrame();
        const token: music.PhaseToken = .{
            .context = @enumFromInt(run.owner.config.context),
            .asset_generation = @enumFromInt(run.bank.?.asset_generation),
            .transport_epoch = @enumFromInt(1),
            .plan_id = @enumFromInt(1),
            .plan_epoch = @enumFromInt(if (during) @as(u64, 2) else 1),
            .phase_id = @enumFromInt(1),
        };
        const external = try run.control.prepareSchedule(at, at + 1, &.{.{
            .identity = .{ .command_id = 1, .token = token, .phase_order = 0, .execute_frame = at, .group_id = 1 },
            .payload = .{ .bus = .{ .bus = .master, .gain = 1, .ramp_frames = 1 } },
        }});
        try t.expectEqual(@as(?f.audio.runtime.scheduler.Handle, null), try run.control.cancelSchedule(.{ .target = external, .requested_frame = run.renderer.renderFrame() }));
        try run.control.releaseSchedule(external);
        try t.expectEqual(sequence, run.control.next_sequence.load(.acquire));
        try t.expectEqual(reservation, run.control.instanceReservationFrontier());
        try t.expectEqual(batch + 1, run.control.scheduled.next_batch_id);
        if (during) try t.expectError(error.IncompleteTrace, tick(run)) else try t.expectError(error.InvalidState, run.owner.beginRecordingV1(.resident_serial_v1));
        try t.expect(!run.owner.recordingHeader().complete);
    }
}

test "public no-op state acceptance creates no extra planned or published command" {
    const original = try create();
    defer finish(original);
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(a);
    try original.owner.beginRecordingV1(.resident_serial_v1);
    _ = try original.owner.start(original.bank.?, f.source.state_calm);
    try tick(original);
    try render(original, &pcm, 256);
    try tick(original);
    const before = original.owner.scheduleRecords().len;
    const unchanged = try original.owner.submitV1(original.bank.?, .{ .set_state = .{ .state = f.source.state_calm } });
    try tick(original);
    var seen = false;
    while (try original.owner.pollReceiptV1()) |receipt| if (receipt.ticket.request_id == unchanged.request_id and receipt.event == .terminal) {
        try t.expect(receipt.event.terminal == .unchanged);
        seen = true;
    };
    try t.expect(seen);
    for (original.owner.scheduleRecords()[before..]) |entry| if (entry == .event) {
        try t.expect(entry.event.kind != .plan_prepared and entry.event.kind != .planned and entry.event.kind != .published);
    };
    try original.owner.endRecordingV1();
    const candidate = try create();
    defer finish(candidate);
    var result = try replay(candidate, original, original.owner.replayInputs(), original.owner.scheduleRecords());
    defer result.deinit();
    try t.expectEqualSlices(f32, pcm.items, result.samples);
}

// The allocator belongs to the real owner from construction onward. Only its
// genuine next allocation is failed; no planner result or error is injected.
fn createFillsWithAllocator(allocator: std.mem.Allocator) !*f.Run {
    const run = blk: {
        const control = try f.audio.ControlRuntime.create(a);
        errdefer a.destroy(control);
        const renderer = try a.create(f.audio.RuntimeRenderer);
        errdefer a.destroy(renderer);
        renderer.* = f.audio.RuntimeRenderer.init(control, 48000);
        const config: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 32 };
        const backend = try f.audio.RuntimeOfflineBackend.init(renderer, 32, 2);
        const run = try a.create(f.Run);
        errdefer a.destroy(run);
        const owner = try music.MusicRuntime.createV1(allocator, control, renderer, config);
        run.* = .{ .control = control, .renderer = renderer, .owner = owner, .backend = backend };
        break :blk run;
    };
    errdefer finish(run);
    const owner = run.owner;
    const bytes = try fills.build(a, .{});
    defer a.free(bytes);
    const ticket = try owner.loadBank(bytes);
    try t.expect(try owner.workerOneV1());
    const loaded = try owner.pollLoad(ticket);
    try t.expect(loaded == .ready);
    run.bank = loaded.ready.bank;
    try owner.acknowledgeLoad(ticket);
    return run;
}

test "public resumed fill real allocation failure poisons capture while ordinary recovery stays available" {
    var failing = std.testing.FailingAllocator.init(a, .{});
    const run = try createFillsWithAllocator(failing.allocator());
    defer {
        failing.fail_index = std.math.maxInt(usize);
        finish(run);
    }
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(a);
    try run.owner.beginRecordingV1(.resident_serial_v1);
    _ = try run.owner.start(run.bank.?, fills.state_source);
    try tick(run);
    try renderTo(run, &pcm, 256);
    try tick(run);
    const interrupted = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = fills.state_target } });
    try tick(run);
    try renderTo(run, &pcm, fills.start_frame + fills.bar_frames + 64);
    try tick(run);
    const pause = try run.owner.submitV1(run.bank.?, .pause);
    const requested_frame = run.renderer.renderFrame();
    try tick(run);
    const paused = try awaitFillPause(run, &pcm, pause, interrupted);
    try t.expect(paused.effective_frame > requested_frame);
    _ = try run.owner.submitV1(run.bank.?, .@"resume");
    try tick(run);
    const reservation = run.control.instanceReservationFrontier();
    const batches = run.control.scheduled.next_batch_id;
    failing.fail_index = failing.alloc_index;
    for (0..16) |_| {
        try render(run, &pcm, 32);
        if (run.owner.recordControlTickV1(limit)) |_| {
            try t.expect(!failing.has_induced_failure);
        } else |err| {
            try t.expectEqual(error.IncompleteTrace, err);
            break;
        }
    }
    try t.expect(failing.has_induced_failure);
    // TransitionExecution allocation failed before new group reservations or
    // batch preparation. The real continuation recovery swallowed its error,
    // but the enclosing recorded tick and all future sealing fail closed.
    try t.expectEqual(reservation, run.control.instanceReservationFrontier());
    try t.expectEqual(batches, run.control.scheduled.next_batch_id);
    try t.expectEqual(.out_of_memory, run.owner.last_error.?);
    try t.expectEqual(.failed, run.owner.public_recording.phase);
    try t.expect(run.owner.cleanup_stop_pending);
    try t.expect(run.owner.fill_continuation == null);
    try t.expect(!run.owner.recordingHeader().complete);
    try t.expectError(error.InvalidState, run.owner.endRecordingV1());
    var bytes: [4096]u8 = undefined;
    try t.expectError(error.IncompleteTrace, run.owner.exportReplayV1(&bytes));
    // Real playback cleanup can still execute on the ordinary integrated path;
    // it cannot turn this unsupported resource-failure recording complete.
    failing.fail_index = std.math.maxInt(usize);
    for (0..16) |_| {
        try run.pump();
        const output = try run.render(32);
        a.free(output);
    }
    try run.pump();
    try t.expect(!run.owner.cleanup_stop_pending);
    try t.expect(run.owner.active_group == null);
    try t.expect(!run.owner.recordingHeader().complete);
}
