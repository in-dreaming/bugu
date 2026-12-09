//! Bounded public integrated set_context coverage. Every selection is compiled
//! from authored source and rendered by the genuine RuntimeOfflineBackend.
const std = @import("std");
const f = @import("sme-runtime-context-fixture");
const music = f.music;
const t = std.testing;
const a = t.allocator;
const Ticket = music.MusicRequestTicketV1;
const Receipt = music.MusicRuntimeReceiptV1;
const Terminal = @FieldType(@FieldType(Receipt, "event"), "terminal");
const Applied = @FieldType(Terminal, "control_applied");
const config: music.MusicRuntimeConfigV1 = .{ .control_driver = .integrated, .kind = .offline };

fn next(run: *f.Run, ticket: Ticket) !Receipt {
    const result = (try run.owner.pollReceiptV1()) orelse return error.MissingReceipt;
    try t.expectEqual(@as(u16, 1), result.version);
    try t.expectEqual(ticket, result.ticket);
    return result;
}
fn empty(run: *f.Run) !void {
    try t.expect((try run.owner.pollReceiptV1()) == null);
}
fn clearPhases(run: *f.Run) !void {
    while (try run.owner.pollPhaseReceiptV1()) |_| {}
}
fn pair(run: *f.Run, ticket: Ticket) !Terminal {
    const accepted = try next(run, ticket);
    try t.expect(accepted.event == .accepted);
    const terminal = try next(run, ticket);
    try t.expect(terminal.event == .terminal);
    try empty(run);
    return terminal.event.terminal;
}
fn controlApplied(run: *f.Run, payload: music.MusicRequestPayload) !Applied {
    const before = try run.owner.snapshotV1();
    const ticket = try run.owner.submitV1(run.bank.?, payload);
    try run.pump();
    const accepted = try next(run, ticket);
    try t.expect(accepted.event == .accepted);
    const terminal = try next(run, ticket);
    try t.expect(terminal.event == .terminal);
    try t.expect(terminal.event.terminal == .control_applied);
    const applied = terminal.event.terminal.control_applied;
    try t.expectEqual(accepted.event.accepted.control_tick, applied.control_tick);
    try t.expectEqual(accepted.event.accepted.render_frame, applied.render_frame);
    try t.expectEqual(before.render_frame, applied.render_frame);
    // Exact canonical Position comes from a public retained input API, never
    // private tick fields or a fabricated Render phase.
    var matches: usize = 0;
    for (run.owner.replayInputs()) |input| {
        if (input.payload != .request or input.payload.request.request_id != ticket.request_id) continue;
        matches += 1;
        try t.expectEqual(input.position.control_tick, applied.control_tick);
        try t.expectEqual(input.position.accepted_control_frame, applied.render_frame);
        try t.expectEqual(input.position.input_order, applied.input_order);
    }
    try t.expectEqual(@as(usize, 1), matches);
    try empty(run);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    const after = try run.owner.snapshotV1();
    try t.expectEqual(before.state, after.state);
    try t.expectEqual(before.committed_state, after.committed_state);
    try t.expectEqual(before.committed_segment, after.committed_segment);
    try t.expectEqual(before.transport_epoch, after.transport_epoch);
    try t.expectEqual(before.render_frame, after.render_frame);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).in_flight_requests);
    return applied;
}
fn allTrue(run: *f.Run) !void {
    for (0..4) |i| _ = try controlApplied(run, f.payload(i, true));
}
fn renderPump(run: *f.Run, frames: u32) !void {
    const pcm = try run.render(frames);
    defer a.free(pcm);
    try run.pump();
}

/// Proves the actually entered source from its authored pulse shape. High is a
/// 96-frame pulse; low has a second stem at frame 40 and no pulse at frame 96.
/// Uses frame offsets anchored to the genuine public executed phase receipt.
fn selection(run: *f.Run, ticket: Ticket, expected: music.SegmentId, initial: bool) !void {
    try run.pump();
    const accepted = try next(run, ticket);
    try t.expect(accepted.event == .accepted);
    const begin = (try run.owner.snapshotV1()).render_frame;
    const pcm = try run.render(5632);
    defer a.free(pcm);
    try run.pump();
    const result = try next(run, ticket);
    try t.expect(result.event == .terminal and result.event.terminal == .executed);
    const phase = result.event.terminal.executed;
    try t.expectEqual(.executed, phase.outcome);
    try t.expect(phase.effective_frame >= begin);
    const at: usize = @intCast((phase.effective_frame - begin) * 2);
    try t.expect(at + 97 * 2 <= pcm.len);
    if (initial) for (pcm[0..at]) |sample| try t.expectEqual(@as(f32, 0), sample);
    try t.expect(pcm[at] > 0.001);
    if (expected == f.segment_high) {
        try t.expectApproxEqAbs(@as(f32, 0), pcm[at + 40 * 2], 0.000001);
        try t.expectApproxEqAbs(pcm[at], pcm[at + 96 * 2], 0.000001);
    } else if (expected == f.segment_low) {
        try t.expect(pcm[at + 40 * 2] > pcm[at]);
        try t.expectApproxEqAbs(@as(f32, 0), pcm[at + 96 * 2], 0.000001);
    }
    const status = try run.owner.snapshotV1();
    try t.expectEqual(.playing, status.state);
    try t.expectEqual(expected, status.committed_segment);
    try t.expectEqual(if (expected == f.segment_source) f.state_source else f.state_target, status.committed_state);
    try t.expect(!status.pending);
    try empty(run);
    try clearPhases(run);
}

fn startSource(run: *f.Run) !void {
    try selection(run, try run.owner.start(run.bank.?, f.state_source), f.segment_source, true);
}

test "public context Ready applies all four typed values and directly selects alternative start PCM" {
    const bytes = try f.build();
    defer a.free(bytes);
    const run = try f.create(bytes, config);
    defer run.finish() catch unreachable;
    try allTrue(run);
    // Repeating a value is a real accepted Control operation, still no phase.
    _ = try controlApplied(run, f.payload(0, true));
    const before = try run.owner.drainStatusV1();
    try t.expectEqual(@as(u32, 0), before.active_music_groups + before.pending_plans + before.live_instances);
    const silence = try run.render(256);
    defer a.free(silence);
    for (silence) |sample| try t.expectEqual(@as(f32, 0), sample);
    try run.pump();
    try selection(run, try run.owner.start(run.bank.?, f.state_target), f.segment_high, true);
}

test "public context boolean integer scalar and full-width ID each independently control selection" {
    const bytes = try f.build();
    defer a.free(bytes);
    for (0..4) |missing| {
        const run = try f.create(bytes, config);
        defer run.finish() catch unreachable;
        for (0..4) |i| _ = try controlApplied(run, f.payload(i, i != missing));
        try selection(run, try run.owner.start(run.bank.?, f.state_target), f.segment_low, true);
    }
}

test "public context stable Playing waits for next set_state before audible selection" {
    const bytes = try f.build();
    defer a.free(bytes);
    const run = try f.create(bytes, config);
    defer run.finish() catch unreachable;
    try startSource(run);
    try allTrue(run);
    try renderPump(run, 256);
    try t.expectEqual(f.segment_source, (try run.owner.snapshotV1()).committed_segment);
    try selection(run, try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } }), f.segment_high, false);
}

test "public context stable Paused applies without phase or audio and survives resume" {
    const bytes = try f.build();
    defer a.free(bytes);
    const run = try f.create(bytes, config);
    defer run.finish() catch unreachable;
    try startSource(run);
    const pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    try renderPump(run, 512);
    try t.expect((try pair(run, pause)) == .executed);
    try clearPhases(run);
    try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    try allTrue(run);
    const silence = try run.render(256);
    defer a.free(silence);
    for (silence) |sample| try t.expectEqual(@as(f32, 0), sample);
    try run.pump();
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try renderPump(run, 512);
    try t.expect((try pair(run, resume_ticket)) == .executed);
    try clearPhases(run);
    try selection(run, try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } }), f.segment_high, false);
}

test "public context unknown key wrong type and finite scalar overflow reject with exact terminals without mutation" {
    const bytes = try f.build();
    defer a.free(bytes);
    const run = try f.create(bytes, config);
    defer run.finish() catch unreachable;
    try allTrue(run);
    const invalid = [_]music.MusicRequestPayload{
        .{ .set_context = .{ .key = music.MusicContextId.fromName("not-in-this-bank") catch unreachable, .value = .{ .boolean = false } } },
        .{ .set_context = .{ .key = f.keys[0], .value = .{ .integer = 0 } } },
        .{ .set_context = .{ .key = f.keys[2], .value = .{ .scalar = 32768 } } },
    };
    for (invalid, 0..) |payload, i| {
        const ticket = try run.owner.submitV1(run.bank.?, payload);
        try t.expectError(if (i == 2) error.InvalidScalar else error.InvalidMusicGraph, run.pump());
        const terminal = try pair(run, ticket);
        try t.expect(terminal == .rejected);
        // Existing Director/normalizer failure mapping is intentionally retained.
        try t.expectEqual(.invalid_bank, terminal.rejected);
        try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).in_flight_requests);
    }
    try selection(run, try run.owner.start(run.bank.?, f.state_target), f.segment_high, true);
}

test "public context invalid zero nonfinite wrong-context and stale-generation inputs consume no ticket" {
    const bytes = try f.build();
    defer a.free(bytes);
    const run = try f.create(bytes, config);
    defer run.finish() catch unreachable;
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |value| {
        try t.expectError(error.InvalidState, run.owner.submitV1(run.bank.?, .{ .set_context = .{ .key = f.keys[2], .value = .{ .scalar = value } } }));
    }
    try t.expectError(error.InvalidState, run.owner.submitV1(run.bank.?, .{ .set_context = .{ .key = @enumFromInt(0), .value = .{ .boolean = true } } }));
    try t.expectError(error.InvalidState, run.owner.submitV1(run.bank.?, .{ .set_context = .{ .key = f.keys[3], .value = .{ .id = @enumFromInt(0) } } }));
    var wrong = run.bank.?;
    wrong.context += 1;
    try t.expectError(error.WrongContext, run.owner.submitV1(wrong, f.payload(0, true)));
    wrong = run.bank.?;
    wrong.asset_generation += @as(u64, 1) << 32;
    try t.expectError(error.StaleAssetGeneration, run.owner.submitV1(wrong, f.payload(0, true)));
    wrong = run.bank.?;
    wrong.handle.generation += 1;
    try t.expectError(error.StaleAssetGeneration, run.owner.submitV1(wrong, f.payload(0, true)));
    try empty(run);
    const ticket = try run.owner.submitV1(run.bank.?, f.payload(0, true));
    try t.expectEqual(@as(u64, 1), ticket.request_id);
    try run.pump();
    try t.expect((try pair(run, ticket)) == .control_applied);
}

test "public context Busy rejection preserves original future transition ticket and selected PCM" {
    const bytes = try f.build();
    defer a.free(bytes);
    const run = try f.create(bytes, config);
    defer run.finish() catch unreachable;
    try startSource(run);
    try allTrue(run);
    const original = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    try t.expect((try next(run, original)).event == .accepted);
    try t.expect((try run.owner.snapshotV1()).pending);
    const rejected = try run.owner.submitV1(run.bank.?, f.payload(0, false));
    try run.pump();
    const terminal = try pair(run, rejected);
    try t.expect(terminal == .rejected);
    try t.expectEqual(.request_in_progress, terminal.rejected);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).in_flight_requests);
    try t.expectEqual(f.segment_source, (try run.owner.snapshotV1()).committed_segment);
    // The original accepted event was already consumed. Preserve that exact
    // ticket until its one real terminal, then inspect the committed source.
    try renderPump(run, 5632);
    const completed = try next(run, original);
    try t.expect(completed.event == .terminal and completed.event.terminal == .executed);
    try t.expectEqual(f.segment_high, (try run.owner.snapshotV1()).committed_segment);
    try empty(run);
    try clearPhases(run);
    // Busy must not have applied false behind the pending plan. Stop/restart
    // performs a fresh selector read rather than reusing the bound transition.
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try renderPump(run, 512);
    try t.expect((try pair(run, stop)) == .executed);
    try clearPhases(run);
    try selection(run, try run.owner.start(run.bank.?, f.state_target), f.segment_high, true);
}

test "public context unsupported split and active serial recording have no successful Control terminal" {
    const bytes = try f.build();
    defer a.free(bytes);
    const split = try f.create(bytes, .{});
    defer split.finish() catch unreachable;
    try t.expectError(error.UnsupportedOperation, split.owner.submitV1(split.bank.?, f.payload(0, true)));
    try empty(split);
    const run = try f.create(bytes, config);
    defer {
        run.owner.failRecordingV1();
        run.finish() catch unreachable;
    }
    try run.owner.beginRecordingV1(.resident_serial_v1);
    const ticket = try run.owner.submitV1(run.bank.?, f.payload(0, true));
    _ = run.owner.recordControlTickV1(f.runtime.audio.runtime.max_control_drain) catch |err| switch (err) {
        error.IncompleteTrace => 0,
        else => return err,
    };
    const terminal = try pair(run, ticket);
    try t.expect(terminal == .rejected);
    try t.expectEqual(.unsupported_capability, terminal.rejected);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
}

test "public context queued shutdown yields exactly one accepted and stopped terminal per ticket" {
    const bytes = try f.build();
    defer a.free(bytes);
    const run = try f.create(bytes, config);
    defer run.finish() catch unreachable;
    var tickets: [4]Ticket = undefined;
    for (&tickets, 0..) |*ticket, i| ticket.* = try run.owner.submitV1(run.bank.?, f.payload(i, true));
    try run.owner.shutdown();
    try run.pump();
    for (tickets) |ticket| {
        try t.expect((try next(run, ticket)).event == .accepted);
        const result = try next(run, ticket);
        try t.expect(result.event == .terminal and result.event.terminal == .rejected);
        try t.expectEqual(.runtime_stopped, result.event.terminal.rejected);
    }
    try empty(run);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try t.expectError(error.RuntimeStopped, run.owner.submitV1(run.bank.?, f.payload(0, true)));
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).queued_requests);
}

test "public context explicitly configured crossfade rejects before ticket allocation" {
    const cross = @import("runtime_stream_crossfade_fixture.zig");
    const bindings = [_]std.meta.Child(@FieldType(@FieldType(music.MusicRuntimeConfigV1, "crossfade"), "bindings")){
        .{ .transition_id = cross.transition_id, .curve = .linear },
    };
    var value = cross.default_config;
    value.streaming_reservation = .release_profile;
    value.crossfade = .{ .bindings = &bindings };
    const files = try cross.Files.create(.{}, value);
    defer files.finish() catch unreachable;
    try files.load();
    try t.expectError(error.UnsupportedOperation, files.run.owner.submitV1(files.run.bank.?, f.payload(0, true)));
    try empty(files.run);
    const start = try files.run.owner.start(files.run.bank.?, cross.state_source);
    try t.expectEqual(@as(u64, 1), start.request_id);
}
