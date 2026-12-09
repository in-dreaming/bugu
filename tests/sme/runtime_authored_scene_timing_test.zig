//! Authored timing admission/lifecycle, separate from independent PCM qualification.
const std = @import("std");
const c = @import("sme-owned-scene-cycle-connected");
const bank = @import("sme-bank");
const clock = @import("sme-clock");
const tempo_compiler = @import("sme-tempo");
const f = c.f;
const Host = c.Host;
const t = std.testing;
const timing = f.music.authored_scene_timing;
const edges = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 0 } };
fn shape(second: bool) f.GraphSpec {
    return .{ .counts = &.{ 4, 4 }, .edges = &edges, .authored_bar_bpms = if (second) &.{ 120, 125, 150, 120 } else &.{ 120, 150, 120 }, .exit_ticks = if (second) &.{ 13440, 13440 } else &.{ 9600, 9600 } };
}
fn finish(host: *Host, done: *bool) !void {
    try host.finish();
    done.* = true;
}
fn waitUntil(host: *Host, ticket: f.Ticket, deadline: u64) !f.Terminal {
    while (host.frames <= deadline) {
        if (try host.pair(ticket)) |terminal| return terminal;
        try host.step();
    }
    return error.AuthoredTerminalDeadlineExceeded;
}

test "authored map authentic three and four regions plus strict timing and constructor rejection" {
    try f.beginBudget();
    defer f.endBudget();
    for ([_]bool{ false, true }) |second| {
        const bytes = try f.buildGraph(shape(second));
        defer f.a.free(bytes);
        var loaded = try bank.MusicBank.load(f.a, bytes);
        defer loaded.deinit();
        const tables = loaded.tables;
        const facts = try timing.validate(tables, .{});
        try t.expectEqual(@as(u32, if (second) 4 else 3), facts.region_count);
        try t.expectEqual(@as(u64, if (second) 360960 else 268800), facts.loop_frames);
        const exit = if (second) @as(u64, 13440) else 9600;
        try t.expectEqual(@as(u64, if (second) 312960 else 220800), try timing.frameAtTick(tables, .{}, exit));
        for (tables.transitions) |rule| try timing.validateExit(tables, .{}, tables.cues[rule.source_exit].segment, rule.source_exit, rule.fade_ticks, rule.overlap_frames);
        try t.expectError(error.UnsupportedCapability, timing.validate(tables, .{ .max_regions = 2 }));
        try t.expectError(error.UnsupportedCapability, timing.validate(tables, .{ .max_regions = 9 }));
        try t.expectError(error.UnsupportedCapability, timing.validate(tables, .{ .max_source_frames = 384001 }));
        try t.expectError(error.UnsupportedCapability, timing.validateExit(tables, .{}, 0, 1, 241, 6000));
        var changed = tables;
        const spans = try f.a.dupe(bank.schema.TempoSpan, tables.tempo_spans);
        defer f.a.free(spans);
        changed.tempo_spans = spans;
        spans[0].curve = .linear_seconds;
        try t.expectError(error.UnsupportedCapability, timing.validate(changed, .{}));
        spans[0] = tables.tempo_spans[0];
        spans[0].start_milli_bpm = 121000;
        spans[0].end_milli_bpm = 121000;
        try t.expectError(error.InvalidTempo, timing.validate(changed, .{}));
        _ = try clock.Map.init(changed, 0, &.{}, tables.platforms[0]); // Structural validity does not prove the BPM label.
        changed = tables;
        const queries = try f.a.dupe(bank.schema.TempoQuery, tables.tempo_queries);
        defer f.a.free(queries);
        changed.tempo_queries = queries;
        // Shift exact origin by 1/(100*d), leaving every rounded frame of this
        // integer-valued map unchanged. Map accepts the structure; admission
        // must still reject the exact cumulative discontinuity.
        queries[1].origin_numerator = queries[1].origin_numerator * 100 + 1;
        queries[1].step_numerator *= 100;
        queries[1].denominator *= 100;
        _ = try clock.Map.init(changed, 0, &.{}, tables.platforms[0]);
        try t.expectError(error.InvalidTempo, timing.validate(changed, .{}));
        if (!second) {
            // Real compiler maps, without media encoding: exact fractional
            // origins and nearest-ties-even must not collapse to A/B fixtures.
            for ([_][3]u32{ .{ 121000, 150000, 121000 }, .{ 128000, 125000, 128000 } }) |rates| {
                const regions = [_]bank.schema.TempoSpan{
                    .{ .end_tick = 3840, .start_milli_bpm = rates[0], .end_milli_bpm = rates[0] },
                    .{ .start_tick = 3840, .end_tick = 7680, .start_milli_bpm = rates[1], .end_milli_bpm = rates[1] },
                    .{ .start_tick = 7680, .end_tick = 11520, .start_milli_bpm = rates[2], .end_milli_bpm = rates[2] },
                };
                var fractional = try tempo_compiler.compile(f.a, .{ .header = .{ .key = tables.tempos[0].key, .loop_present = 1, .loop_end_tick = 11520 }, .regions = &regions }, .{});
                defer fractional.deinit();
                var fractional_tables = fractional.tables;
                fractional_tables.platforms = tables.platforms;
                const fractional_facts = try timing.validate(fractional_tables, .{});
                try t.expectEqual(@as(u32, 3), fractional_facts.region_count);
                try t.expectEqual(rates[2], fractional_facts.final_milli_bpm);
                if (rates[0] == 121000) {
                    const query = fractional_tables.tempo_queries[1];
                    try t.expect(query.origin_numerator % query.denominator != 0);
                } else {
                    try t.expectEqual(@as(u64, 188), try timing.frameAtTick(fractional_tables, .{}, 8));
                    try t.expectEqual(@as(u64, 562), try timing.frameAtTick(fractional_tables, .{}, 24));
                }
            }
        }
        const admission = try f.base.admissionFromBank(f.a, bytes);
        const ids = [_]u64{ f.graphTransition(0), f.graphTransition(1) };
        try t.expectError(error.UnsupportedCapability, f.Session.createSceneAuthoredTimingV1(f.a, f.config, admission, &ids, .{ .fixed_sidechain = .{} }));
        try t.expectError(error.UnsupportedCapability, f.Session.createSceneAuthoredTimingV1(f.a, f.config, admission, &ids, .{ .timing = .{ .max_regions = 9 } }));
        var live = f.config;
        live.kind = .shipping_game;
        try t.expectError(error.UnsupportedCapability, f.Session.createSceneAuthoredTimingV1(f.a, live, admission, &ids, .{}));
        // The ordinary constructor is not silently upgraded by matching IDs.
        const legacy = try Host.createGraphBytes(try f.a.dupe(u8, bytes), shape(second), .v3, null);
        var legacy_done = false;
        defer if (!legacy_done) legacy.cleanup();
        try t.expectError(error.ActualDirectStreamLoadFailed, legacy.load());
        try finish(legacy, &legacy_done);
    }
}

test "authored same owner two transitions and across region Stinger exact receipts then Stop" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [48000]f32 = @splat(0.25);
    const host = try Host.createGraphAuthored(shape(false), .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, .{});
    var done = false;
    defer if (!done) host.cleanup();
    try host.load();
    try t.expect((try host.session.sceneSourceObservation(host.bank.?)) == null);
    const installed = try host.session.fixedSidechainStatus();
    try t.expect(installed.installed and installed.install_phase.?.outcome == .executed);
    const start = try host.start();
    _ = try host.settled();
    try t.expect(start.effective_frame <= 16384);
    try host.renderTo(65536);
    try t.expectEqual(@as(u64, 65536), host.frames);
    const overlay = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .next_beat);
    host.overlay_ticket = overlay;
    try t.expect((try host.session.overlayFirstPrepare(overlay)) == null);
    try host.tick();
    const first_prepare = (try host.session.overlayFirstPrepare(overlay)) orelse return error.MissingActualPrepare;
    try t.expectEqual(@as(u64, 65536), first_prepare.position.accepted_control_frame);
    try t.expectEqual(@as(u64, 65536 + 128), first_prepare.minimum_frame);
    try host.renderTo(163840);
    const life = try host.session.overlayLifetime(overlay);
    try t.expect(life.accepted != null and life.physical_drained and life.preparation_failure == null);
    try t.expectEqualDeep(life.accepted.?, first_prepare.position);
    try t.expectEqualDeep(first_prepare, (try host.session.overlayFirstPrepare(overlay)).?);
    try t.expectEqual(start.effective_frame + 72000, life.start_phase.?.effective_frame);
    try t.expectEqual(.natural, life.terminal.?.reason);
    try t.expectEqual(start.effective_frame + 120000, life.terminal.?.boundary_frame);
    try host.session.acknowledgeOverlay(overlay);
    try t.expectError(error.InvalidHandle, host.session.overlayFirstPrepare(overlay));
    host.overlay_ticket = null;
    try t.expectEqual(@as(u64, 163840), host.frames);
    const first = try host.session.requestSceneState(host.bank.?, f.graphState(1));
    // A new overlay cannot bypass the unchanged scene stable gate.
    try t.expectError(error.RequestInProgress, host.session.triggerOverlay(host.bank.?, f.h.event_id, .immediate));
    const first_terminal = try waitUntil(host, first, 250000);
    try t.expect(first_terminal == .executed);
    try t.expectEqual(start.effective_frame + 220800, first_terminal.executed.effective_frame);
    _ = try host.settled();
    try host.renderTo(400128);
    try t.expectEqual(@as(u64, 400128), host.frames);
    const second = try host.session.requestSceneState(host.bank.?, f.graphState(0));
    const second_terminal = try waitUntil(host, second, 480000);
    try t.expect(second_terminal == .executed);
    try t.expectEqual(start.effective_frame + 441600, second_terminal.executed.effective_frame);
    _ = try host.settled();
    try host.renderTo(700416);
    try t.expectEqual(@as(u64, 700416), host.frames);
    const actual_before_stop = (try host.session.sceneSourceObservation(host.bank.?)) orelse return error.MissingActualSource;
    try t.expectEqual(host.bank.?.context, actual_before_stop.context);
    try t.expectEqualDeep(host.bank.?, actual_before_stop.bank);
    try t.expectEqual(host.frames, actual_before_stop.frame);
    try t.expectEqual(@as(u64, 0), actual_before_stop.loop_epoch);
    try t.expectEqual(actual_before_stop.frame - second_terminal.executed.effective_frame, actual_before_stop.cursor);
    try t.expectEqual((try host.session.sceneProgress(host.bank.?)).segment, actual_before_stop.segment);
    const stop = try host.session.stop(host.bank.?);
    try t.expect((try host.wait(stop)) == .executed);
    try host.stopped();
    try t.expect(host.frames < start.effective_frame + 710400);
    try t.expect((try host.session.sceneSourceObservation(host.bank.?)) == null);
    // Conservative post-Stop bound, not a claimed post-retirement cursor.
    const post_stop_cursor_upper_bound = actual_before_stop.cursor + (host.frames - actual_before_stop.frame);
    try t.expect(post_stop_cursor_upper_bound < 268800);
    const idle = try host.session.fixedSidechainStatus();
    try t.expect(idle.installed and idle.graphs == 1 and idle.routes == 1);
    try t.expectEqualDeep(installed.install_phase, idle.install_phase);
    try finish(host, &done);
}

test "authored prepared overlay cancellation and installed graph real render shutdown" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [1024]f32 = @splat(0.5);
    const host = try Host.createGraphAuthored(shape(true), .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, .{});
    var done = false;
    defer if (!done) host.cleanup();
    try host.load();
    const start = try host.start();
    _ = try host.settled();
    const overlay = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .next_bar);
    host.overlay_ticket = overlay;
    try host.tick();
    try host.step();
    const prepared = try host.session.overlayLifetime(overlay);
    try t.expect(prepared.accepted != null and prepared.start_phase == null);
    try t.expectEqual(.admitted, prepared.scheduler_admission.?.disposition);
    try host.session.stopOverlay(overlay);
    for (0..96) |_| {
        if ((try host.session.overlayLifetime(overlay)).physical_drained) break;
        try host.step();
    } else return error.AuthoredOverlayCancelNotDrained;
    const cancelled = try host.session.overlayLifetime(overlay);
    try t.expect(cancelled.start_phase == null and cancelled.terminal == null);
    try t.expectEqual(.cancelled, cancelled.preparation_failure.?);
    try t.expectEqual(.all_unexecuted, cancelled.cancellation_receipt.?.receipt.cancellation_scope);
    try t.expectEqual(@as(u32, 0), cancelled.cancellation_receipt.?.receipt.executed_prefix_count);
    try host.session.acknowledgeOverlay(overlay);
    host.overlay_ticket = null;
    try host.session.beginShutdown();
    for (0..96) |_| {
        if ((try host.session.fixedSidechainStatus()).reserved_bytes == 0) break;
        try host.step();
    } else return error.AuthoredGraphNotRetired;
    const retired = try host.session.fixedSidechainStatus();
    try t.expect(!retired.installed and retired.retire_phase == null);
    try t.expectEqual(.render_shutdown, retired.retirement.?.kind);
    try t.expect(retired.retirement.?.frame >= start.effective_frame);
    try t.expectEqual(@as(usize, 0), retired.graphs + retired.routes + retired.batches + retired.reserved_bytes + retired.graph_dsp_charged_bytes);
    try finish(host, &done);
}
