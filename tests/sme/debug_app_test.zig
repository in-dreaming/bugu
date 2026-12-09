//! Readonly controller tests; numeric records are synthetic protocol fixtures,
//! not runtime/replay/GPU qualification. Real producer tests are separate.
const std = @import("std");
const app = @import("sme-debug-app");
const model = @import("sme-debug-model");
const ui = @import("sme-ui");
const trace = model.protocol.trace;
const t = std.testing;
fn header() trace.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .profile = 1, .seed = 7, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(3) };
}
test "debugger CLI accepts only explicit readonly sources" {
    try t.expect((try app.parseArguments(&.{ "--recording", "inputs.bin", "schedule.bin" })) == .recording);
    try t.expectEqualStrings("@explicit", (try app.parseArguments(&.{ "--connect", "@explicit" })).live);
    try t.expectError(error.ExpectedRecordingPairOrExplicitLocalAddress, app.parseArguments(&.{}));
    try t.expectError(error.ExpectedRecordingPairOrExplicitLocalAddress, app.parseArguments(&.{ "--connect", "tcp://localhost" }));
    try t.expectError(error.ExpectedRecordingPairOrExplicitLocalAddress, app.parseArguments(&.{ "--set-state", "1" }));
}
test "readonly navigation bounds pages and failed replacement clears previous rows" {
    var controller = try app.Controller.init(t.allocator);
    defer controller.deinit();
    var inputs: [65]trace.Input = undefined;
    for (&inputs, 0..) |*row, index| row.* = .{ .position = .{ .accepted_control_frame = index * 128, .control_tick = index + 1, .input_order = 1 }, .payload = .{ .request = .{ .request_id = index + 1, .producer = 1, .producer_order = index, .context = 1, .payload = .{ .set_state = .{ .state = 10, .priority = 1 } } } } };
    var input_storage: [65536]u8 = undefined;
    var schedule_storage: [4096]u8 = undefined;
    const input_bytes = try trace.encode(trace.Input, &input_storage, header(), &inputs);
    const schedule_bytes = try trace.encode(trace.ScheduleEntry, &schedule_storage, header(), &.{});
    try controller.open(input_bytes, schedule_bytes);
    try t.expectEqual(model.RecomputeState.not_run, controller.recording.recomputeState());
    try controller.page(true);
    try t.expectEqual(@as(usize, 32), controller.first_input);
    try controller.page(true);
    try controller.page(true);
    try t.expectEqual(@as(usize, 64), controller.first_input);
    try t.expectEqual(@as(usize, 0), controller.first_schedule);
    try controller.page(false);
    try t.expectEqual(@as(usize, 32), controller.first_input);
    var event: ui.input.Event = .{ .window_id = 1, .timestamp_ns = 0, .sequence = 1, .payload = .{ .focus = false } };
    try controller.handle(&event);
    event.sequence += 1;
    event.payload = .{ .key = .{ .code = 0, .scan = 78, .modifiers = .{}, .down = true, .repeat = false } };
    try controller.handle(&event);
    try t.expectEqual(@as(usize, 32), controller.first_input);
    if (controller.open("bad", schedule_bytes)) |_| return error.ExpectedRejection else |_| {}
    try t.expectEqual(@as(usize, 0), controller.recording.inputCount());
    try t.expectEqual(.failed, controller.panels.connection);
    for (0..controller.panels.count) |i| try t.expect(controller.panels.rowAt(i).?.fact == null);
    event.sequence += 1;
    event.payload = .close;
    try controller.handle(&event);
    try t.expect(controller.quit);
}

test "owned details pages expose exact values and never replace unavailable with prior data" {
    const panels = @import("sme-debug-panels");
    const p = try panels.Panels.create(t.allocator, @sizeOf(panels.Panels));
    defer p.destroy();
    const d = try t.allocator.create(panels.Details);
    defer t.allocator.destroy(d);
    d.* = .{ .context = 77, .sampled_render_frame = 8192 };
    const publication: panels.DetailsPublication = .{ .version = panels.details_version, .subscription = .{ .context = 77, .storage_id = 1, .incarnation = 1 }, .sequence = 9, .sample_state = .sampled };
    const total = try p.fromDetails(d, publication, .connected, 0);
    try t.expect(total > 10);
    var saw_context = false;
    for (0..p.count) |i| if (std.mem.eql(u8, p.rowAt(i).?.label(), "details.context: 77")) { saw_context = true; };
    try t.expect(saw_context);
    var saw_units = false;
    var saw_independent_frames = false;
    for (0..p.count) |i| {
        const label = p.rowAt(i).?.label();
        if (std.mem.indexOf(u8, label, "Hz for lowpass, linear gain for send") != null) saw_units = true;
        if (std.mem.indexOf(u8, label, "independent observations; not audible output") != null) saw_independent_frames = true;
    }
    try t.expect(saw_units and saw_independent_frames);
    var unavailable = publication;
    unavailable.sample_state = .owner_busy;
    try t.expectEqual(@as(usize, 0), try p.fromDetails(d, unavailable, .connected, 0));
    for (0..p.count) |i| try t.expect(std.mem.indexOf(u8, p.rowAt(i).?.label(), "details.context") == null);
}

test "explicit recompute requires bank and bounded quantum aligned tail" {
    const args = try app.parseArguments(&.{ "--recompute", "bank.bin", "512", "inputs.bin", "schedule.bin" });
    try t.expectEqual(@as(u32, 512), args.recompute.frames);
    try t.expectError(error.InvalidRecomputeFrameCount, app.parseArguments(&.{ "--recompute", "bank.bin", "0", "i", "s" }));
    try t.expectError(error.InvalidRecomputeFrameCount, app.parseArguments(&.{ "--recompute", "bank.bin", "257", "i", "s" }));
    try t.expectError(error.InvalidRecomputeFrameCount, app.parseArguments(&.{ "--recompute", "bank.bin", "99999999999", "i", "s" }));
}
test "typed fact details preserve accepted input distinct from expectation output" {
    const panels = @import("sme-debug-panels");
    const p = try panels.Panels.create(t.allocator, @sizeOf(panels.Panels));
    defer p.destroy();
    const fact: panels.Fact = .{ .input = .{ .position = .{ .accepted_control_frame = 1536, .control_tick = 7, .input_order = 2 }, .payload = .{ .request = .{ .request_id = 9, .producer = 1, .producer_order = 1, .context = 77, .payload = .{ .set_state = .{ .state = 10, .priority = 1 } } } } } };
    const total = try p.fromFact(&fact, .offline, 0);
    try t.expect(total > 5);
    var accepted = false;
    for (0..p.count) |i| if (std.mem.eql(u8, p.rowAt(i).?.label(), "fact.input.position.accepted_control_frame: 1536")) { accepted = true; };
    try t.expect(accepted);
    try t.expectEqual(total, try p.fromFact(&fact, .offline, 64));
    try t.expectEqual(@as(usize, 3), p.count);
}

test "live navigation freezes owned rows while actual publications advance and reconnect clears facts" {
    const fixture = @import("sme-runtime-v1-fixture");
    const music = @import("music");
    const run = try fixture.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    const host = try music.RuntimeDebugBridgeV1.Host.create(t.allocator, try music.RuntimeDebugBridgeV1.Host.requiredBytes());
    defer host.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    defer run.owner.detachObserverV1(handle) catch unreachable;
    try host.adopt(handle);
    const view = try model.LiveModel.create(t.allocator, handle, @sizeOf(model.LiveModel));
    defer view.destroy();
    _ = try host.poll();
    try run.load();
    while ((try host.poll()) == .frame) {}
    _ = try run.start();
    while ((try host.poll()) == .frame) {
        if (host.frame.header.record_count != 0) { try view.accept(&host.frame); break; }
    }
    try t.expect(view.latest.?.record_count > 0);
    var controller = try app.Controller.init(t.allocator);
    defer controller.deinit();
    try controller.live(view, .connected, 0);
    var target: usize = 0;
    for (0..controller.panels.count) |i| if (controller.panels.rows[i].fact != null) { target = i; break; };
    try t.expect(target > 2);
    var event: ui.input.Event = .{ .window_id = 1, .timestamp_ns = 0, .sequence = 1, .payload = .{ .key = .{ .code = 0, .scan = 81, .modifiers = .{}, .down = true, .repeat = false } } };
    for (0..target) |i| {
        event.sequence += 1;
        try controller.handle(&event);
        const prior_sequence = view.latest.?.sequence;
        try run.pump();
        while ((try host.poll()) == .frame) try view.accept(&host.frame);
        try t.expect(view.latest.?.sequence > prior_sequence);
        try controller.live(view, .connected, 0);
        try t.expect(controller.frozen_live);
        try t.expect(std.mem.startsWith(u8, controller.panels.rows[0].label(), "FROZEN owned view"));
        try t.expectEqual(@as(?usize, i + 1), controller.panels.selected);
    }
    event.payload.key.scan = 40;
    try controller.handle(&event);
    try controller.live(view, .connected, 0);
    try t.expect(controller.selected_fact != null);
    const captured_fact = controller.selected_fact.?;
    // Closure/failure is never hidden by the frozen owned view.
    inline for (.{ .disconnected, .runtime_closed, .failed }) |state| {
        controller.selected_fact = captured_fact;
        controller.frozen_live = true;
        try controller.live(view, state, 0);
        try t.expect(!controller.frozen_live and controller.selected_fact == null);
    }
    controller.selected_fact = captured_fact;
    controller.frozen_live = true;
    try controller.failed(error.GpuFailed);
    try t.expect(!controller.frozen_live and controller.selected_fact == null);
    try controller.live(null, .connecting, 0);
    try t.expect(controller.selected_fact == null);
    try t.expect(controller.panels.selected == null);
    try controller.live(view, .connected, 0);
    event.payload.key.scan = 22; // Full owned Status, not a new runtime read.
    try controller.handle(&event);
    try controller.live(view, .connected, 0);
    try t.expect(controller.show_status);
    var fault_count = false;
    var completeness = false;
    for (0..controller.panels.count) |i| {
        const label = controller.panels.rows[i].label();
        fault_count = fault_count or std.mem.startsWith(u8, label, "status.stream_fault_count:");
        completeness = completeness or std.mem.startsWith(u8, label, "status.diagnostics_complete:");
    }
    try t.expect(fault_count and completeness);
}

test "semantic GUI mode requires explicit profile and replaces stale verdict on new run or failure" {
    const semantic = @import("sme-debug-semantic-process");
    const args = try app.parseArguments(&.{ "--semantic-replay", "/bank", "7", "/tape", "joint_service_reads", "notified_v1" });
    try t.expectEqual(@as(u64, 7), args.semantic_replay.state);
    try t.expectError(error.UnsupportedSemanticReplayProfile, app.parseArguments(&.{ "--semantic-replay", "/bank", "7", "/tape", "native_attempt", "notified_v1" }));
    try t.expectError(error.InvalidSemanticState, app.parseArguments(&.{ "--semantic-replay", "/bank", "0", "/tape", "joint_service_reads", "notified_v1" }));
    var controller = try app.Controller.init(t.allocator);
    defer controller.deinit();
    try controller.beginSemantic();
    // Synthetic controller fixture only. Actual subprocess/strict JSON tests
    // separately establish the authority of a production Supervisor outcome.
    const report: semantic.Report = .{ .schema_version = 1, .executable_sha256 = @splat(4), .mode = .replay, .admission = .joint_service_reads, .pacing = .notified_v1, .wire_version = 6, .verdict = .replayed, .cleanup = .joined_destroyed, .failure = .none };
    try controller.semanticFinished(.{ .state = .complete, .report = report });
    try t.expectEqual(.replayed, controller.semantic_outcome.?.report.?.verdict);
    try controller.beginSemantic();
    try t.expect(controller.semantic_outcome == null);
    for (0..controller.panels.count) |i| try t.expect(std.mem.indexOf(u8, controller.panels.rowAt(i).?.label(), "replayed") == null);
    try controller.semanticFinished(.{ .state = .timed_out });
    try t.expect(controller.semantic_outcome.?.report == null);
    try controller.failed(error.InvalidReport);
    try controller.page(true);
    try t.expect(controller.semantic_outcome == null);
    try t.expectEqual(.failed, controller.panels.connection);
}


test "failed semantic cleanup is polled each frame but new retries are rate limited" {
    var retry: app.CleanupRetry = .{};
    try t.expect(retry.claim(10));
    try t.expect(!retry.claim(10));
    try t.expect(!retry.claim(9));
    try t.expect(!retry.claim(1009));
    try t.expect(retry.claim(1010));
    try t.expect(!retry.claim(1011));
    try t.expect(retry.claim(std.math.maxInt(u64)));
    try t.expect(!retry.claim(std.math.maxInt(u64)));
}
