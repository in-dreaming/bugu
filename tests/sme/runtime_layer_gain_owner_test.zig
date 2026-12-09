//! Public parameter -> existing M2 -> actual PCM and physical generation custody.
const std = @import("std");
const f = @import("sme-runtime-layer-gain-fixture");
const rt = f.runtime.audio.runtime;
const music = f.music;
const t = std.testing;
const a = t.allocator;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
fn take(run: *f.runtime.Run, ticket: Ticket) !?Terminal {
    var result: ?Terminal = null;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket) and receipt.event == .terminal) {
        if (result != null) return error.DuplicateTerminal;
        result = receipt.event.terminal;
    };
    return result;
}

test "public copied gain bindings produce genuine four-stem M2 phase and exact post-ramp PCM" {
    const bytes = try f.build(0);
    defer a.free(bytes);
    var list = f.bindings(32);
    const baseline = try f.create(bytes, &list);
    defer f.finish(baseline);
    const changed = try f.runtime.Run.create(.{ .control_driver = .integrated, .quantum_frames = 64, .layer_gain = .{ .bindings = &list } });
    defer f.finish(changed);
    // Mutation happens before this owner's first Worker preparation.
    list[0].parameter = music.MusicParameterId.fromName("now-invalid") catch unreachable;
    try f.load(changed, bytes);
    try f.start(baseline);
    try f.start(changed);
    const ticket = try changed.owner.submitV1(changed.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = 0.5 } });
    try baseline.pump();
    try changed.pump();
    const left = try baseline.render(256);
    defer a.free(left);
    const right = try changed.render(256);
    defer a.free(right);
    try baseline.pump();
    try changed.pump();
    const terminal = (try take(changed, ticket)) orelse return error.MissingGainPhase;
    try t.expect(terminal == .executed);
    try t.expectEqual(changed.bank.?.asset_generation, terminal.executed.token.asset_generation.value());
    try t.expectEqual(@as(u64, 384), terminal.executed.effective_frame);
    const ratio = @as(f32, 0.125) / std.math.pow(f32, 10, @as(f32, -6.0 / 20.0));
    var nonzero: usize = 0;
    // Known submitted frontier384 + authored32 ramp ends416. The final64
    // frames are independently chosen, not derived from an observed terminal.
    for (left[192 * 2 ..], right[192 * 2 ..]) |source, actual| {
        try t.expectApproxEqAbs(source * ratio, actual, 0.00001);
        nonzero += @intFromBool(@abs(source) > 0.001);
    }
    try t.expect(nonzero > 8);
    try t.expectEqual(@as(u32, 1), (try changed.owner.drainStatusV1()).layer_controller_lifetimes);
    const current = (try changed.owner.generation.?.layer_owner.?.get(changed.owner.active_group.?)).?;
    try t.expect(current.last_terminal != null);
    try t.expectEqual(@as(u16, 4), current.last_terminal.?.track_count);
    for (current.last_terminal.?.tracks[0..4]) |track| try t.expectEqual(@as(f32, 0.125), @as(f32, @bitCast(track.gain_bits)));
}

test "unknown parameter rejects without persistent Director or controller mutation" {
    const bytes = try f.build(0);
    defer a.free(bytes);
    const list = f.bindings(32);
    const run = try f.create(bytes, &list);
    defer f.finish(run);
    try f.start(run);
    const generation = run.owner.generation.?;
    const group = run.owner.active_group.?;
    const current = (try generation.layer_owner.?.get(group)).?;
    const before_parameters = generation.director.?.parameters;
    const before_position = generation.director.?.last_position;
    const before_epoch = generation.director.?.request_epoch;
    const before_targets = current.controller.states;
    const before_credit = generation.layer_controller_leases;
    const unknown = try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = try music.MusicParameterId.fromName("missing"), .value = 0.25 } });
    try t.expectError(error.InvalidMusicGraph, run.pump());
    try t.expect((try take(run, unknown)).? == .rejected);
    try t.expectEqualDeep(before_parameters, generation.director.?.parameters);
    try t.expectEqualDeep(before_position, generation.director.?.last_position);
    try t.expectEqual(before_epoch, generation.director.?.request_epoch);
    try t.expect(!generation.director.?.paused);
    try t.expectEqualDeep(before_targets[0..4], current.controller.states[0..4]);
    try t.expectEqual(before_credit, generation.layer_controller_leases);
    try t.expect(!current.controller.preparedBusy());
}

test "real public gain plan exhaustion rolls back Director proposal and preserves exact controller credit" {
    const bytes = try f.build(0);
    defer a.free(bytes);
    const list = f.bindings(64);
    const run = try f.create(bytes, &list);
    defer f.finish(run);
    try f.start(run);
    const generation = run.owner.generation.?;
    const before_parameters = generation.director.?.parameters;
    const before_position = generation.director.?.last_position;
    const previous_plan = run.owner.next_plan_id;
    run.owner.next_plan_id = std.math.maxInt(u64);
    defer run.owner.next_plan_id = previous_plan;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = 0.5 } });
    try t.expectError(error.Overflow, run.pump());
    const terminal = (try take(run, ticket)).?;
    try t.expect(terminal == .rejected and terminal.rejected == .resource_limit);
    try t.expectEqualDeep(before_parameters, generation.director.?.parameters);
    try t.expectEqualDeep(before_position, generation.director.?.last_position);
    try t.expectEqual(@as(u32, 1), generation.layer_controller_leases);
    const current = (try generation.layer_owner.?.get(run.owner.active_group.?)).?;
    try t.expect(!current.controller.preparedBusy() and current.pending_request == null);
}

test "gain installation does not release generation custody and real music stop drains M2 while SFX stays audible" {
    const bytes = try f.build(0);
    defer a.free(bytes);
    const list = f.bindings(1000);
    const run = try f.create(bytes, &list);
    defer f.finish(run);
    try f.start(run);
    const generation = run.owner.generation.?;
    const group = run.owner.active_group.?;
    const sound = try run.owner.acquireSoundV1(run.bank.?, generation.loaded.tables.sounds[0].key.id);
    defer sound.release();
    const sfx = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = sfx, .owner = sound.owner, .params = .{ .loop = true } });
    const gain = try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = 0.5 } });
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try t.expect((try take(run, gain)).? == .executed);
    const current = (try generation.layer_owner.?.get(group)).?;
    try t.expect(current.last_terminal == null and current.controller.preparedBusy());
    try t.expectEqual(@as(u32, 1), generation.layer_controller_leases);
    const stopped = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    const stop_phase = (try take(run, stopped)).?;
    try t.expect(stop_phase == .executed);
    // Existing manager/terminal collection runs while the group still holds its
    // separate physical generation credit. A later real Control release returns it.
    const ending = (try generation.layer_owner.?.get(group)).?;
    const ended = ending.last_terminal orelse return error.MissingAutomationTerminal;
    for (ended.tracks[0..ended.track_count]) |track| try t.expect(track.reason == .group_stopped or track.reason == .group_ended);
    try run.pump();
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    const snapshot = run.control.acquireSnapshot();
    var found = false;
    for (snapshot.snapshot.voices[0..snapshot.snapshot.voice_count]) |voice| found = found or voice.instance.eql(sfx);
    snapshot.release();
    try t.expect(found);
    const pcm = try run.render(600);
    defer a.free(pcm);
    try t.expect(f.runtime.peak(pcm) > 0.001);
}

test "default profile still rejects curves and explicit bindings reject nonzero smoothing before group ownership" {
    const bytes = try f.build(16);
    defer a.free(bytes);
    const list = f.bindings(32);
    const run = try f.runtime.Run.create(.{ .control_driver = .integrated, .layer_gain = .{ .bindings = &list } });
    defer f.finish(run);
    const ticket = try run.owner.loadBank(bytes);
    try t.expect(try run.owner.workerOneV1());
    const status = try run.owner.pollLoad(ticket);
    try t.expect(status == .failed and status.failed == .unsupported_capability);
    try run.owner.acknowledgeLoad(ticket);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    const plain_bytes = try f.build(0);
    defer a.free(plain_bytes);
    const plain = try f.runtime.Run.create(.{ .control_driver = .integrated });
    defer f.finish(plain);
    const default_ticket = try plain.owner.loadBank(plain_bytes);
    try t.expect(try plain.owner.workerOneV1());
    const unsupported = try plain.owner.pollLoad(default_ticket);
    try t.expect(unsupported == .failed and unsupported.failed == .unsupported_capability);
    try plain.owner.acknowledgeLoad(default_ticket);
}

test "new copied binding allocation failure leaves constructor unattached and frees its prior heap storage" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    defer control.destroy() catch unreachable;
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = rt.RuntimeRenderer.init(control, 48000);
    const list = f.bindings(32);
    // Actual order: heap MusicRuntime, borrowed return anchor, then binding copy.
    var failing: t.FailingAllocator = .init(a, .{ .fail_index = 2 });
    try t.expectError(error.OutOfMemory, music.MusicRuntime.createV1(failing.allocator(), control, renderer, .{ .control_driver = .integrated, .layer_gain = .{ .bindings = &list } }));
    try t.expect(failing.has_induced_failure);
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try t.expect(control.music_runtime == null and renderer.music_trace == null);
}
