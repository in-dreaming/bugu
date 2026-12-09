//! Real public clock transactions; no alternate mixer or manufactured phase.
const std = @import("std");
const f = @import("sme-runtime-layer-gain-fixture");
const music = f.music;
const rt = f.runtime.audio.runtime;
const t = std.testing;
const a = t.allocator;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
fn terminal(run: *f.runtime.Run, wanted: Ticket) !Terminal {
    var found: ?Terminal = null;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, wanted) and receipt.event == .terminal) {
        if (found != null) return error.DuplicateTerminal;
        found = receipt.event.terminal;
    };
    return found orelse error.MissingTerminal;
}
// The public observation defines only the live prefix. Every header/scalar
// remains compared, including the actual completed frame and full identities.
fn expectLayerObservationEqual(before: rt.ControlRuntime.LayerProgramObservation, after: rt.ControlRuntime.LayerProgramObservation) !void {
    inline for (std.meta.fields(rt.ControlRuntime.LayerProgramObservation)) |field| {
        if (comptime !std.mem.eql(u8, field.name, "group")) try t.expectEqualDeep(@field(before, field.name), @field(after, field.name));
    }
    inline for (std.meta.fields(rt.MusicGroupObservation)) |field| {
        if (comptime !std.mem.eql(u8, field.name, "layers")) try t.expectEqualDeep(@field(before.group, field.name), @field(after.group, field.name));
    }
    try t.expectEqual(@as(u16, 4), before.group.layer_count);
    try t.expectEqualDeep(before.group.layers[0..before.group.layer_count], after.group.layers[0..after.group.layer_count]);
}

fn operation(run: *f.runtime.Run, payload: music.MusicRequestPayload) !music.PhaseReceipt {
    const expected = try run.control.earliestPlanFrame();
    const ticket = try run.owner.submitV1(run.bank.?, payload);
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    const done = try terminal(run, ticket);
    try t.expect(done == .executed);
    try t.expectEqual(expected, done.executed.effective_frame);
    return done.executed;
}
fn gain(run: *f.runtime.Run, value: f32) !music.PhaseReceipt {
    return operation(run, .{ .set_parameter = .{ .parameter = f.parameter, .value = value } });
}

test "public resident pause holds actual M2 source progress and resumes exact remaining PCM endpoint" {
    const bytes = try f.build(0);
    defer a.free(bytes);
    const bindings = f.bindings(1000);
    const baseline = try f.create(bytes, &bindings);
    defer f.finish(baseline);
    const changed = try f.create(bytes, &bindings);
    defer f.finish(changed);
    try f.start(baseline);
    try f.start(changed);
    try f.advance(baseline, 256);
    try baseline.pump();
    const original = try gain(changed, 0.5);
    const group = changed.owner.active_group.?;
    const current = (try changed.owner.generation.?.layer_owner.?.get(group)).?;
    const program = current.controller.preparedProgram().?;
    const immutable = (try changed.control.layerProgramObservation(program)).content_hash;
    const pause_base = try operation(baseline, .pause);
    const pause = try operation(changed, .pause);
    try t.expectEqual(pause_base.effective_frame, pause.effective_frame);
    const stopped_coordinate = changed.owner.paused_coordinate.?;
    const frozen = try changed.control.musicVoiceObservation(group);
    const held = try changed.render(256);
    defer a.free(held);
    for (held) |sample| try t.expectEqual(@as(f32, 0), sample);
    try f.advance(baseline, 256);
    try baseline.pump();
    try changed.pump();
    const held_observation = try changed.control.musicVoiceObservation(group);
    try t.expectEqual(frozen.cursor, held_observation.cursor);
    try t.expectEqual(frozen.loop_epoch, held_observation.loop_epoch);
    for (frozen.layers[0..4], held_observation.layers[0..4]) |before, after| {
        try t.expectEqual(before.automation_elapsed, after.automation_elapsed);
        try t.expectEqual(before.gain, after.gain);
    }
    try t.expect(current.last_terminal == null);
    try t.expectEqual(pause.effective_frame, stopped_coordinate.frame);
    const resume_base = try operation(baseline, .@"resume");
    const resumed = try operation(changed, .@"resume");
    try t.expectEqual(resume_base.effective_frame, resumed.effective_frame);
    try t.expect(program.eql(current.controller.preparedProgram().?));
    try t.expectEqual(immutable, (try changed.control.layerProgramObservation(program)).content_hash);
    try t.expectEqual(@as(u64, 1), original.token.transport_epoch.value());
    try t.expectEqual(@as(u64, 3), (try changed.control.musicVoiceObservation(group)).transport_epoch);
    const expected_endpoint = original.effective_frame + 1000 + resumed.effective_frame - pause.effective_frame;
    const left = try baseline.render(768);
    defer a.free(left);
    const right = try changed.render(768);
    defer a.free(right);
    try baseline.pump();
    try changed.pump();
    const ended = current.last_terminal orelse return error.MissingAutomationTerminal;
    try t.expect(ended.program.eql(program));
    for (ended.tracks[0..4]) |track| {
        try t.expectEqual(expected_endpoint, track.frame);
        try t.expectEqual(@as(u64, 1000), track.elapsed_source_frames);
        try t.expectEqual(@as(f32, 0.125), @as(f32, @bitCast(track.gain_bits)));
    }
    const ratio = @as(f32, 0.125) / std.math.pow(f32, 10, @as(f32, -6.0 / 20.0));
    var nonzero: usize = 0;
    for (left[left.len - 128 ..], right[right.len - 128 ..]) |source, actual| {
        try t.expectApproxEqAbs(source * ratio, actual, 0.00001);
        nonzero += @intFromBool(@abs(source) > 0.001);
    }
    try t.expect(nonzero > 8);
}

test "public retarget after continuity uses current binding while foreign SFX stays audible through pause" {
    const bytes = try f.build(0);
    defer a.free(bytes);
    const bindings = f.bindings(1000);
    const run = try f.create(bytes, &bindings);
    defer f.finish(run);
    try f.start(run);
    const original = try gain(run, 0.5);
    const group = run.owner.active_group.?;
    const current = (try run.owner.generation.?.layer_owner.?.get(group)).?;
    const program = current.controller.preparedProgram().?;
    const sound = try run.owner.acquireSoundV1(run.bank.?, run.owner.generation.?.loaded.tables.sounds[0].key.id);
    defer sound.release();
    const sfx = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = sfx, .owner = sound.owner, .params = .{ .loop = true } });
    _ = try operation(run, .pause);
    const cursor = (try run.control.musicVoiceObservation(group)).cursor;
    const pcm = try run.render(256);
    defer a.free(pcm);
    try t.expect(f.runtime.peak(pcm) > 0.001);
    try run.pump();
    try t.expectEqual(cursor, (try run.control.musicVoiceObservation(group)).cursor);
    _ = try operation(run, .@"resume");
    try t.expect(program.eql(current.controller.preparedProgram().?));
    const retarget = try gain(run, 0.75);
    try t.expectEqual(@as(u64, 3), retarget.token.transport_epoch.value());
    try t.expectEqual(@as(u64, 1), original.token.transport_epoch.value());
    const successor = current.controller.preparedProgram().?;
    try t.expect(!successor.eql(program));
    try f.advance(run, 1024);
    try run.pump();
    const ended = current.last_terminal orelse return error.MissingAutomationTerminal;
    try t.expect(ended.program.eql(successor));
    for (ended.tracks[0..4]) |track| try t.expectEqual(@as(f32, 0.1875), @as(f32, @bitCast(track.gain_bits)));
    const snapshot = run.control.acquireSnapshot();
    var found = false;
    for (snapshot.snapshot.voices[0..snapshot.snapshot.voice_count]) |voice| found = found or voice.instance.eql(sfx);
    snapshot.release();
    try t.expect(found);
}

test "failed public continuity preparation preserves live gain source and exact physical credit" {
    const bytes = try f.build(0);
    defer a.free(bytes);
    const bindings = f.bindings(1000);
    const run = try f.create(bytes, &bindings);
    defer f.finish(run);
    try f.start(run);
    _ = try gain(run, 0.5);
    const group = run.owner.active_group.?;
    const current = (try run.owner.generation.?.layer_owner.?.get(group)).?;
    const program = current.controller.preparedProgram().?;
    const before = try run.control.layerProgramObservation(program);
    const plan = run.owner.next_plan_id;
    run.owner.next_plan_id = std.math.maxInt(u64);
    defer run.owner.next_plan_id = plan;
    const ticket = try run.owner.submitV1(run.bank.?, .pause);
    try t.expectError(error.Overflow, run.pump());
    const rejected = try terminal(run, ticket);
    try t.expect(rejected == .rejected and rejected.rejected == .resource_limit);
    const after = try run.control.layerProgramObservation(program);
    try expectLayerObservationEqual(before, after);
    try t.expect(!run.owner.generation.?.director.?.paused);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expectEqual(@as(usize, 0), run.control.source_continuity_manager.?.retained());
}

test "repeated public resident continuity stays bounded and actual stop returns M2 and controller owners" {
    const bytes = try f.build(0);
    defer a.free(bytes);
    const bindings = f.bindings(10000);
    const run = try f.create(bytes, &bindings);
    defer f.finish(run);
    try f.start(run);
    _ = try gain(run, 0.5);
    const group = run.owner.active_group.?;
    const current = (try run.owner.generation.?.layer_owner.?.get(group)).?;
    const program = current.controller.preparedProgram().?;
    for (0..4) |_| {
        _ = try operation(run, .pause);
        const before = try run.control.musicVoiceObservation(group);
        try f.advance(run, 64);
        try run.pump();
        try t.expectEqual(before.cursor, (try run.control.musicVoiceObservation(group)).cursor);
        _ = try operation(run, .@"resume");
        try run.pump();
        try t.expect(program.eql(current.controller.preparedProgram().?));
        try t.expect(run.control.source_continuity_manager.?.retained() <= 1);
        try t.expectEqual(@as(usize, 1), (try run.control.layerProgramUsage()).programs);
        try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    }
    _ = try operation(run, .{ .stop = .emergency_ramp });
    try run.pump();
    try t.expectEqual(@as(usize, 0), (try run.control.layerProgramUsage()).programs);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expectEqual(@as(usize, 0), run.control.source_continuity_manager.?.retained());
}
