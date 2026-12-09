//! Real authored Product -> synthetic pointer -> Controller -> live app owner.
//! Only miniaudio's explicit test null backend is used. No manual live Render,
//! fabricated receipt/readiness, native GUI, physical output or timing claim.
const std = @import("std");
const app = @import("sme-author-app");
const observation = @import("author_live_panel_observation.zig");
const work = @import("sme-author-workspace");
const ui = @import("sme-ui");
const f = @import("sme-stream-reload-fixture");
const bridge = app.live_session;
const live = bridge.live;
const music = bridge.music;
const t = std.testing;
const a = t.allocator;
// Use the native host's pinned Threaded adapter for real no-follow project
// reads. Static adapter storage outlives all live callbacks/joins; the test
// runner still owns io_instance and is solely responsible for its teardown.
const io_adapter = app.threaded_io_compat.Adapter.init(&t.io_instance);
const io = io_adapter.io();
const observation_turns = 20_000;
const null_options: live.Options = .{ .io = io, .device = .{ .backend = .null_backend } };
const states = [_][]const u8{ "explore", "tension", "combat", "dialogue" };
const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };

fn pause() !void {
    try std.Io.sleep(io, .fromMilliseconds(1), .awake);
}
fn writeProject(root: std.Io.Dir) !void {
    const source = try std.mem.replaceOwned(u8, a, f.authored_source, "max_chunk_bytes=262144", "max_chunk_bytes=65536");
    defer a.free(source);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, f.authored_source, "max_chunk_bytes=262144"));
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
    var copied: usize = 0;
    for (states) |state| for (stems) |stem| {
        const path = try std.fmt.allocPrint(a, "audio/{s}-{s}.wav", .{ state, stem });
        defer a.free(path);
        const original = try std.mem.concat(a, u8, &.{ "tests/fixtures/sme/readiness_causal/four_stem/", path });
        defer a.free(original);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, original, a, .limited(1024 * 1024));
        defer a.free(bytes);
        try t.expectEqual(@as(usize, 44 + f.loop_frames * 2), bytes.len);
        try root.writeFile(io, .{ .sub_path = path, .data = bytes });
        copied += 1;
    };
    try t.expectEqual(@as(usize, f.resource_count), copied);
}

// This observer is reached by the actual shared compiler after measuring a
// source. Only this test's UI-side observer waits; Control/Worker never wait on
// it. The existing live tick hook counts real Control turns with atomics.
const UiWorkProbe = struct {
    observing: std.atomic.Value(bool) = .init(false),
    // Control alone writes this pointer. UI sees only bounded copied facts.
    owner: ?*music.MusicRuntime = null,
    diagnostic: live.mailbox.StatusCell(Diagnostic) = .{},
    control_turns: std.atomic.Value(u64) = .init(0),
    // UI-only fields. The Control hook below never reads these pointers/values.
    host: ?*live.Host = null,
    failure_status: ?live.Status = null, // Exact UI read that caused Validate observation to fail.
    quality_reports: usize = 0,
    normalized_reports: usize = 0,
    decoded_reports: usize = 0,
    observed: bool = false,
    failure: ?anyerror = null,

    const Diagnostic = struct {
        snapshot_error: ?anyerror = null,
        drain_error: ?anyerror = null,
        render_frame: u64 = 0,
        runtime_state: ?@FieldType(music.MusicRuntime, "state") = null,
        stream_fault_count: u64 = 0,
        stream_fault: @FieldType(music.MusicRuntime, "last_stream_fault") = null,
        active_groups: u32 = 0,
        retired_groups: u32 = 0,
        live_instances: u64 = 0,
    };
    fn setup(raw: *anyopaque, owner: *music.MusicRuntime) void {
        const self: *UiWorkProbe = @ptrCast(@alignCast(raw));
        self.owner = owner;
    }
    fn capture(self: *UiWorkProbe) void {
        const owner = self.owner orelse return;
        var fact: Diagnostic = .{};
        if (owner.snapshotV1()) |snapshot| {
            fact.render_frame = snapshot.render_frame;
            fact.runtime_state = snapshot.state;
            fact.stream_fault_count = snapshot.stream_fault_count;
            fact.stream_fault = snapshot.stream_fault;
        } else |err| fact.snapshot_error = err;
        // Sequential public reads on Control, not a claimed atomic snapshot.
        if (owner.drainStatusV1()) |drain| {
            fact.active_groups = drain.active_music_groups;
            fact.retired_groups = drain.retired_music_groups;
            fact.live_instances = drain.live_instances;
        } else |err| fact.drain_error = err;
        _ = self.diagnostic.publish(fact); // no wait/retry on UI contention
    }
    fn onControl(raw: *anyopaque, _: music.MusicRuntime.LiveControlTickOutcomeV1) void {
        const self: *UiWorkProbe = @ptrCast(@alignCast(raw));
        if (self.observing.load(.acquire)) _ = self.control_turns.fetchAdd(1, .acq_rel);
        self.capture();
    }
    fn onQuality(raw: *anyopaque, _: u64, report: work.document.pipeline.quality.Report) void {
        const self: *UiWorkProbe = @ptrCast(@alignCast(raw));
        self.quality_reports += 1;
        switch (report.stage) {
            .normalized => self.normalized_reports += 1,
            .decoded_encoded => self.decoded_reports += 1,
        }
        if (self.quality_reports != 1) return;
        const host = self.host orelse {
            self.failure = error.MissingValidationLiveHost;
            return;
        };
        var baseline: ?live.Status = null;
        var before_turns: u64 = 0;
        self.observing.store(true, .release);
        defer self.observing.store(false, .release);
        for (0..observation_turns) |_| {
            // This is the single UI thread, inside synchronous Validate. Only
            // copied public status is read; no runtime/provider field is read.
            if (host.readStatus()) |snapshot| {
                if (snapshot.value.first_error) |err| {
                    self.failure_status = snapshot.value;
                    self.failure = err;
                    return;
                }
                // Establish the baseline only after the real compiler has
                // entered this observer. Earlier callback/Worker progress is
                // ineligible; later copied facts must advance all three actors.
                if (baseline == null) {
                    baseline = snapshot.value;
                    before_turns = self.control_turns.load(.acquire);
                    continue;
                }
                if (self.control_turns.load(.acquire) > before_turns and
                    snapshot.value.callback_sequence > baseline.?.callback_sequence and
                    snapshot.value.worker_calls > baseline.?.worker_calls)
                {
                    self.observed = true;
                    return;
                }
            }
            pause() catch |err| {
                self.failure = err;
                return;
            };
        }
        self.failure = error.LiveDuringValidationObservationTimedOut;
    }
};

const Harness = struct {
    workspace: work.Workspace,
    inspector: app.inspector.Model,
    preview: app.preview.Model,
    resident: ?app.resident_state.Model = null,
    live_model: bridge.Model = bridge.Model.init(),
    controller: ?*app.Controller = null,
    id: u64 = 0,
    sequence: u64 = 0,
    editor_alive: bool = true,
    ui_work_probe: UiWorkProbe = .{},
    failure_reported: bool = false, // UI-only; one first-failure report per harness.

    fn create(root: std.Io.Dir) !*Harness {
        try writeProject(root);
        const self = try a.create(Harness);
        self.* = .{ .workspace = work.Workspace.init(a), .inspector = app.inspector.Model.init(a), .preview = app.preview.Model.init(a) };
        errdefer self.deinit();
        self.id = try self.workspace.open(io, root, .{});
        const controller = try a.create(app.Controller);
        controller.* = app.Controller.init(&self.workspace, self.id, 7, 960, 640) catch |err| {
            a.destroy(controller);
            return err;
        };
        self.controller = controller;
        try controller.attachInspector(&self.inspector);
        try controller.attachPreview(&self.preview);
        self.resident = try app.resident_state.Model.init(a, io, &self.workspace, self.id);
        try controller.attachResident(&self.resident.?);
        try self.live_model.setTestOptions(null_options);
        try controller.attachLive(&self.live_model);
        controller.dispatcher.window_focused = true;
        controller.focusSource();
        try controller.dispatcher.beginSession(@intFromEnum(app.layout.Widget.source), 0, .initial);
        return self;
    }
    // Observation expiry never authorizes destruction. Leave the entire heap
    // harness retained on an incomplete cleanup; testing's leak report is red.
    // No UI-owned allocator or borrowed Io is freed while Host has custody.
    fn deinit(self: *Harness) void {
        if (!self.live_model.fullyClosed()) {
            if (self.live_model.identity) |identity| self.live_model.requestClose(identity) catch {};
            for (0..observation_turns) |_| {
                self.live_model.tick() catch {};
                if (self.live_model.fullyClosed()) break;
                pause() catch break;
            }
            if (!self.live_model.fullyClosed()) {
                std.debug.print("live panel cleanup observation expired; retaining all harness custody\n", .{});
                return;
            }
        }
        self.live_model.deinit() catch @panic("live panel model still retained");
        self.destroyEditor() catch @panic("offline editor cleanup retained");
        a.destroy(self);
    }
    fn destroyEditor(self: *Harness) !void {
        if (!self.editor_alive) return;
        // Preflight every fallible custody gate before invalidating the editor.
        // The test only uses this while the independent offline owners are empty.
        if (self.resident) |*model| if (!model.fullyClosed()) return error.ResidentCleanupPending;
        if (self.preview.cleanupPending()) return error.PreviewCleanupPending;
        if (self.resident) |*model| {
            try model.deinit(io);
            self.resident = null;
        }
        try self.preview.deinit();
        self.inspector.deinit();
        if (self.controller) |controller| a.destroy(controller);
        self.controller = null;
        self.workspace.deinit();
        self.editor_alive = false;
    }
    fn document(self: *Harness) !*work.Document {
        return self.workspace.get(self.id);
    }
    fn validate(self: *Harness) !void {
        try self.controller.?.action(.validate);
        try self.controller.?.runRequested(io, .{});
        const doc = try self.document();
        if (doc.validation == .failed) return doc.validation.failed.cause;
        try t.expect(self.inspector.product != null and self.inspector.product.?.current(doc));
    }
    fn send(self: *Harness, window: u32, payload: @FieldType(ui.input.Event, "payload")) !void {
        self.sequence += 1;
        const event: ui.input.Event = .{ .window_id = window, .timestamp_ns = self.sequence, .sequence = self.sequence, .session_epoch = self.controller.?.dispatcher.epoch, .payload = payload };
        try self.controller.?.handle(&event);
    }
    fn click(self: *Harness, window: u32, rectangle: ui.geometry.Rect) !void {
        const point: ui.geometry.Point = .{ .x = rectangle.x + 2, .y = rectangle.y + 2 };
        try self.send(window, .{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
        try self.send(window, .{ .pointer_up = .{ .point = point, .button = 1 } });
    }
    fn rect(self: *Harness, widget: app.layout.Widget) !ui.geometry.Rect {
        for (app.layout.resident_widgets, self.controller.?.layout.residentButtons()) |id, rectangle| {
            if (id == widget) return rectangle;
        }
        return error.MissingPanelWidget;
    }
    fn panel(self: *Harness) !void {
        for (0..4) |_| {
            if (self.inspector.page == .resident) return;
            try self.click(7, self.controller.?.layout.inspector_buttons[2]);
        }
        return error.ResidentPanelUnavailable;
    }
    fn press(self: *Harness, widget: app.layout.Widget) !void {
        try self.panel();
        try self.click(7, try self.rect(widget));
    }
    fn perform(self: *Harness, widget: app.layout.Widget) !void {
        try self.press(widget);
        try self.controller.?.runRequested(io, .{});
    }
    fn selectState(self: *Harness, name: []const u8) !music.MusicStateId {
        const initial = if (self.inspector.parsed) |*value| value else return error.InvalidDraft;
        const count = initial.sourceAST().authors.len;
        for (0..count) |_| {
            const parsed = if (self.inspector.parsed) |*value| value else return error.InvalidDraft;
            const selected = parsed.sourceAST().authors[self.inspector.selected];
            if (selected.table == .states and std.mem.eql(u8, selected.id, name))
                return app.preview.Model.selectedState(&self.inspector, try self.document());
            try self.click(7, self.controller.?.layout.inspector_buttons[1]);
        }
        return error.MissingAuthoredState;
    }
    fn selectLive(self: *Harness) !void {
        try t.expectEqual(.offline, self.controller.?.session_mode);
        const epoch = self.controller.?.mode_epoch;
        try self.perform(.resident_session_mode);
        try t.expectEqual(.live, self.controller.?.session_mode);
        try t.expect(self.controller.?.mode_epoch > epoch);
    }
    fn open(self: *Harness) !void {
        try self.validate();
        try t.expectEqual(f.state, try self.selectState("explore"));
        try self.selectLive();
        try self.press(.resident_open);
        try t.expectEqual(.live_open, self.controller.?.requested.?.action);
        try t.expect(self.live_model.fullyClosed());
        try self.controller.?.runRequested(io, .{});
        try t.expect(!self.live_model.fullyClosed());
        try t.expect(self.live_model.play_evidence.command == null);
        try t.expect(self.resident.?.session == null);
    }
    fn edit(self: *Harness) !void {
        const doc = try self.document();
        const changed = try std.mem.concat(a, u8, &.{ doc.source(), "\n# edited after immutable live launch\n" });
        defer a.free(changed);
        _ = try doc.replace(doc.revision, changed);
        self.controller.?.revision = doc.revision;
        try self.controller.?.buffer.set(doc.source());
        try self.controller.?.syncInspectorControls();
    }
    fn reportExecutionFailure(self: *Harness, stopping: bool) void {
        if (self.failure_reported) return;
        self.failure_reported = true;
        const evidence = if (stopping) self.live_model.stop_evidence else self.live_model.play_evidence;
        const current = if (self.live_model.host) |host| host.readStatus() else null;
        if (evidence.terminal) |event| if (event.receipt) |receipt| {
            if (receipt.event == .terminal) {
                std.debug.print("live panel terminal: tag={s} acknowledged={}\n", .{ @tagName(receipt.event.terminal), evidence.terminal_acknowledged });
                if (receipt.event.terminal == .rejected)
                    std.debug.print("live panel terminal rejection: {s}\n", .{@tagName(receipt.event.terminal.rejected)});
            }
        };
        if (current) |snapshot| if (snapshot.value.last_live_defer) |deferred| {
            const observed = deferred.observation;
            std.debug.print("live panel last defer: stage={s} tick={d} accepted_frame={d} reason={s} operation={s} handle={d}/{d} requested={any} observed={any} sequence_before={any} sequence_after={any}\n", .{ @tagName(deferred.stage), deferred.control_tick, deferred.accepted_control_frame, @tagName(observed.reason), @tagName(observed.operation), observed.handle.index, observed.handle.generation, observed.requested_frame, observed.observed_frame, observed.sequence_before, observed.sequence_after });
        };
        std.debug.print("live panel execution failure: stopping={} evidence={any} model_status={any} current_host_status={any} validate_failure_status={any} control_diagnostic={any}\n", .{ stopping, evidence, self.live_model.status, current, self.ui_work_probe.failure_status, self.ui_work_probe.diagnostic.read() });
    }
    fn awaitExecuted(self: *Harness, stopping: bool) !live.Status {
        for (0..observation_turns) |_| {
            self.controller.?.tickLive() catch |err| {
                self.reportExecutionFailure(stopping);
                return err;
            };
            if (self.live_model.status) |snapshot| {
                const status = snapshot.value;
                if (status.first_error) |err| {
                    self.reportExecutionFailure(stopping);
                    return err;
                }
                const evidence = if (stopping) self.live_model.stop_evidence else self.live_model.play_evidence;
                if (evidence.terminal) |event| {
                    if (event.receipt) |receipt| {
                        if (receipt.event != .terminal) {
                            self.reportExecutionFailure(stopping);
                            return error.InvalidLiveReceipt;
                        }
                        observation.requireExecuted(receipt.event.terminal) catch |err| {
                            self.reportExecutionFailure(stopping);
                            return err;
                        };
                        if (receipt.event == .terminal and receipt.event.terminal == .executed and status.callback_sequence > 0 and
                            (if (stopping) status.stop_executed and status.phase == .stopped else status.play_executed)) return status;
                    } else {
                        self.reportExecutionFailure(stopping);
                        return error.LivePanelHostTerminalWithoutRuntimeReceipt;
                    }
                }
            }
            try pause();
        }
        self.reportExecutionFailure(stopping);
        return error.LivePanelExecutionObservationTimedOut;
    }
    fn awaitClosed(self: *Harness) !live.Status {
        for (0..observation_turns) |_| {
            // Async runtime failures are preserved in copied status. Continue
            // normal bounded cleanup, never force a successful phase or free.
            self.controller.?.tickLive() catch {};
            if (self.live_model.fullyClosed()) {
                const status = (self.live_model.status orelse return error.MissingFinalLiveStatus).value;
                try expectReleased(status);
                try t.expect(self.live_model.joined and self.live_model.close_acknowledged);
                try t.expect(self.live_model.host == null);
                return status;
            }
            try pause();
        }
        return error.LivePanelCloseObservationTimedOut;
    }
    fn close(self: *Harness) !live.Status {
        try self.press(.resident_close);
        try self.controller.?.runRequested(io, .{});
        return self.awaitClosed();
    }
};

fn expectReleased(status: live.Status) !void {
    try t.expectEqual(.closed, status.phase);
    try t.expect(status.worker_joined);
    try t.expect(status.control_thread_id != 0 and status.worker_thread_id != 0);
    try t.expect(status.control_thread_id != status.worker_thread_id);
    try t.expect(status.control_thread_id != @as(u64, @intCast(std.Thread.getCurrentId())));
    try t.expect(status.worker_thread_id != @as(u64, @intCast(std.Thread.getCurrentId())));
    try t.expectEqual(@as(usize, 0), status.provider.live);
    try t.expectEqual(status.provider.opened, status.provider.closed);
    try t.expectEqual(@as(u64, 0), status.sample_leases);
    try t.expectEqual(@as(u64, 0), status.live_instances);
}
fn expectExecutedEvidence(evidence: bridge.Evidence, identity: live.Identity) !void {
    const command = evidence.command orelse return error.MissingLiveCommand;
    const accepted = evidence.accepted orelse return error.MissingLiveAccepted;
    const terminal = evidence.terminal orelse return error.MissingLiveTerminal;
    try t.expectEqualDeep(identity, command.identity);
    try t.expectEqualDeep(command, accepted.command);
    try t.expectEqualDeep(command, terminal.command);
    const ar = accepted.receipt orelse return error.MissingRuntimeAccepted;
    const tr = terminal.receipt orelse return error.MissingRuntimeTerminal;
    try t.expect(ar.event == .accepted);
    try t.expect(tr.event == .terminal and tr.event.terminal == .executed);
    try t.expectEqualDeep(ar.ticket, tr.ticket);
    try t.expect(evidence.terminal_acknowledged);
}

test "live panel pointer Open Play Stop Close owns real null callbacks and immutable compiler identity" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    // Covers Validate/observer/identity failures as well as Play/Stop waits.
    // Capture before cleanup can change the evidence or release the Host.
    errdefer |err| {
        std.debug.print("live panel first scenario failure: {s}\n", .{@errorName(err)});
        h.reportExecutionFailure(h.live_model.stop_evidence.command != null);
    }
    const c = h.controller.?;
    try t.expectEqual(.offline, c.session_mode);
    try t.expectEqual(.legacy_v1, h.resident.?.source_mode);
    try t.expectEqual(.resident_v1, h.resident.?.snapshot_profile);
    try t.expectEqual(.full_span, h.resident.?.streamed_fill_mode);
    var options = null_options;
    options.test_setup = .{ .context = &h.ui_work_probe, .call = UiWorkProbe.setup };
    options.test_tick_outcome = .{ .context = &h.ui_work_probe, .call = UiWorkProbe.onControl };
    try h.live_model.setTestOptions(options);
    try h.open();
    const identity = h.live_model.identity.?;
    const doc = try h.document();
    var draft_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(doc.source(), &draft_hash, .{});
    try t.expectEqual(doc.id, identity.document_id);
    try t.expectEqual(doc.revision, identity.revision);
    try t.expectEqualDeep(draft_hash, identity.draft_hash);
    try t.expectEqualDeep(h.inspector.product.?.receipt.artifact_hash, identity.artifact_hash);
    try t.expectEqual(f.state, identity.state);
    try t.expectError(error.SessionModeLocked, c.setSessionMode(.offline));
    try h.press(.resident_set_state);
    try t.expectEqual(.live_play, c.requested.?.action);
    try t.expect(h.live_model.play_evidence.command == null);
    try c.runRequested(io, .{});
    const playing = try h.awaitExecuted(false);
    try expectExecutedEvidence(h.live_model.play_evidence, identity);
    try t.expect(playing.worker_calls > 0 and playing.output != null);
    // Public copied status only: real callbacks keep progressing without UI.
    try std.Io.sleep(io, .fromMilliseconds(40), .awake);
    var progressed = false;
    for (0..observation_turns) |_| {
        try c.tickLive();
        if (h.live_model.status.?.value.callback_sequence > playing.callback_sequence) {
            progressed = true;
            break;
        }
        try pause();
    }
    try t.expect(progressed);
    // Real Validate replaces the actual compiler Product while this immutable
    // Host runs. A bounded quality-observer pause establishes independent
    // Control/Worker/callback progress inside that synchronous compiler call,
    // without relying on how long an uninstrumented compile happens to take.
    h.ui_work_probe.host = h.live_model.host;
    try c.action(.validate);
    try c.runRequested(io, .{ .quality_observer = .{ .context = &h.ui_work_probe, .report = UiWorkProbe.onQuality } });
    h.ui_work_probe.host = null;
    if (h.ui_work_probe.failure) |err| return @as(anyerror!void, err);
    try t.expect(h.ui_work_probe.observed);
    try t.expect(h.ui_work_probe.control_turns.load(.acquire) > 0);
    // media_pipeline emits one normalized scan per source (line 367) and
    // another decoded-encoded scan for each streaming source (line 427).
    // This fixture has sixteen WAV sources, all actually compiled to Opus.
    try t.expectEqual(@as(usize, f.resource_count), h.ui_work_probe.normalized_reports);
    try t.expectEqual(@as(usize, f.resource_count), h.ui_work_probe.decoded_reports);
    try t.expectEqual(@as(usize, 2 * f.resource_count), h.ui_work_probe.quality_reports);
    try t.expect(h.inspector.product != null and h.inspector.product.?.current(try h.document()));
    try t.expectEqualDeep(identity, h.live_model.identity.?);
    try expectExecutedEvidence(h.live_model.play_evidence, identity);
    const play_command = h.live_model.play_evidence.command.?;
    try t.expectError(error.LivePlayAlreadyQueued, h.live_model.play(identity));
    try t.expectEqualDeep(play_command, h.live_model.play_evidence.command.?);
    _ = try h.selectState("tension");
    try h.edit();
    // Release both mutable compiler/parse resources while Host retains launch.
    h.inspector.product.?.deinit();
    h.inspector.product = null;
    try t.expectEqualDeep(identity, h.live_model.identity.?);
    try h.press(.resident_stop);
    try t.expectEqual(.live_stop, c.requested.?.action);
    try c.runRequested(io, .{});
    _ = try h.awaitExecuted(true);
    try expectExecutedEvidence(h.live_model.stop_evidence, identity);
    try t.expectError(error.SessionModeLocked, c.setSessionMode(.offline));
    const stop_command = h.live_model.stop_evidence.command.?;
    try t.expectError(error.LiveStopAlreadyQueued, h.live_model.stop(identity));
    try t.expectEqualDeep(stop_command, h.live_model.stop_evidence.command.?);
    const closed = try h.close();
    try t.expect(closed.first_error == null and closed.provider.opened >= 4);
    try t.expect(closed.provider.read_attempts > 0);
    try expectExecutedEvidence(h.live_model.play_evidence, identity);
    try expectExecutedEvidence(h.live_model.stop_evidence, identity);
    try c.setSessionMode(.offline);
    try t.expectEqual(.legacy_v1, h.resident.?.source_mode);
    try t.expectEqual(.resident_v1, h.resident.?.snapshot_profile);
    try t.expectEqual(.full_span, h.resident.?.streamed_fill_mode);
}

test "live selection rejects every offline entry and mode ABA invalidates captured queued work" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    const c = h.controller.?;
    try h.validate();
    _ = try h.selectState("explore");
    try h.panel();
    // Capture a genuine queued offline Step and dispatch it normally. Replaying
    // that same host message after a mode roundtrip tests stale delivery only;
    // no runtime ticket, readiness or mailbox state is fabricated.
    try h.press(.resident_step);
    const old_step = c.requested.?;
    try t.expectError(error.SessionModeLocked, c.setSessionMode(.live));
    try t.expectError(error.ResidentSessionUnavailable, c.runRequested(io, .{}));
    try h.selectLive();
    const unsupported = [_]app.controller.Action{
        .resident_open,    .resident_step,     .resident_capture,        .resident_cancel,
        .resident_load,    .resident_restore,  .resident_save,           .resident_set_state,
        .resident_stop,    .resident_profile,  .resident_streamed_fills, .resident_source_mode,
        .resident_publish, .resident_rollback, .resident_set_context,    .resident_seek_preview,
        .resident_close,   .preview_render,    .profile_layer,           .profile_parameter,
        .profile_bind,     .profile_sampling,  .profile_sfx,             .profile_reset,
    };
    for (unsupported) |action| try t.expectError(error.OfflineAudioUnavailable, c.action(action));
    const context = try music.MusicContextId.fromName("never-look-up-offline-context");
    const segment = try music.SegmentId.fromName("explore-loop");
    try t.expectError(error.OfflineAudioUnavailable, c.requestResidentContext(context, .{ .integer = 1 }));
    try t.expectError(error.OfflineAudioUnavailable, c.requestResidentSeek(segment, .{ .frame = 0 }));
    try t.expect(c.requested == null and h.resident.?.session == null and h.preview.owner.identity == null);
    c.requested = old_step;
    try t.expectError(error.StaleSessionMode, c.runRequested(io, .{}));
    try c.setSessionMode(.offline);
    c.requested = old_step;
    try t.expectError(error.StaleSessionMode, c.runRequested(io, .{}));
    try t.expect(h.resident.?.session == null and h.live_model.fullyClosed());
    // A real queued finite Render carries the same audition binding. Cancel it
    // by changing the source before dispatch, then replay after a mode roundtrip.
    try c.action(.preview_render);
    const old_render = c.requested.?;
    try h.edit();
    try t.expectError(error.StaleRevision, c.runRequested(io, .{}));
    try c.setSessionMode(.live);
    try c.setSessionMode(.offline);
    c.requested = old_render;
    try t.expectError(error.StaleSessionMode, c.runRequested(io, .{}));
    try t.expect(h.preview.owner.identity == null);
}

test "live queued Open rejects selected state artifact revision and attachment changes before create" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    const c = h.controller.?;
    try h.validate();
    _ = try h.selectState("explore");
    try h.selectLive();
    try h.press(.resident_open);
    _ = try h.selectState("tension");
    try t.expectError(error.StaleLiveState, c.runRequested(io, .{}));
    try t.expect(h.live_model.fullyClosed());
    _ = try h.selectState("explore");
    try h.press(.resident_open);
    h.inspector.product.?.receipt.artifact_hash[0] ^= 1;
    try t.expectError(error.CompiledIdentityMismatch, c.runRequested(io, .{}));
    h.inspector.product.?.receipt.artifact_hash[0] ^= 1;
    try t.expect(h.live_model.fullyClosed());
    try h.press(.resident_open);
    const old_open = c.requested.?;
    try c.attachLive(&h.live_model);
    try t.expectError(error.StaleLiveAttachment, c.runRequested(io, .{}));
    try t.expect(h.live_model.fullyClosed());
    // Replayed old Open cannot escape through pointer/model address equality.
    c.requested = old_open;
    try t.expectError(error.StaleLiveAttachment, c.runRequested(io, .{}));
    try h.press(.resident_open);
    try h.edit();
    try t.expectError(error.StaleRevision, c.runRequested(io, .{}));
    try t.expect(h.live_model.fullyClosed() and h.resident.?.session == null);
}

test "live priority Close cancels local Open Play and Validate without inventing terminals" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    const c = h.controller.?;
    try h.validate();
    _ = try h.selectState("explore");
    try h.selectLive();
    try h.press(.resident_open);
    const cancelled_open = c.requested.?;
    const closed_epoch = h.live_model.closed_epoch;
    try h.press(.resident_close);
    try t.expect(c.requested == null and h.live_model.fullyClosed());
    try t.expect(h.live_model.closed_epoch > closed_epoch);
    try c.runRequested(io, .{});
    try t.expect(h.live_model.host == null);
    c.requested = cancelled_open;
    try t.expectError(error.StaleLiveOpen, c.runRequested(io, .{}));
    try h.perform(.resident_open);
    try h.press(.resident_set_state);
    try t.expectEqual(.live_play, c.requested.?.action);
    const cancelled_play = c.requested.?;
    try h.press(.resident_close);
    try t.expect(c.requested == null);
    try t.expect(h.live_model.play_evidence.command == null);
    _ = try h.awaitClosed();
    try t.expect(h.live_model.play_evidence.terminal == null);
    try h.perform(.resident_open);
    const fresh = h.live_model.identity.?;
    c.requested = cancelled_play;
    try t.expectError(error.StaleLiveOpen, c.runRequested(io, .{}));
    try t.expectEqualDeep(fresh, h.live_model.identity.?);
    try t.expect(h.live_model.play_evidence.command == null);
    try c.action(.validate);
    try t.expect(c.requested != null);
    try h.press(.resident_close);
    try t.expect(c.requested == null);
    _ = try h.awaitClosed();
}

test "live asynchronous open failure is copied through pointer path and cleanup releases exact owner" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    var options = null_options;
    options.test_fault = .open;
    try h.live_model.setTestOptions(options);
    try h.open();
    try h.perform(.resident_set_state);
    const id = h.live_model.identity.?;
    try t.expectError(error.SessionModeLocked, h.controller.?.setSessionMode(.offline));
    const status = try h.awaitClosed();
    try t.expectEqualDeep(id, status.identity);
    try t.expect(status.first_error != null);
    try t.expectEqual(.device_open, status.first_error_site);
    try t.expectEqual(@as(u64, 0), status.callback_sequence);
    try t.expect(!status.play_executed);
    try t.expect(h.live_model.first_runtime_error != null);
    const terminal = h.live_model.play_evidence.terminal orelse return error.MissingFailedPlayTerminal;
    try t.expectEqualDeep(id, terminal.command.identity);
    try t.expect(h.live_model.play_evidence.terminal_acknowledged);
    var row: [256]u8 = undefined;
    var found_error = false;
    for (0..8) |index| {
        const text = try h.live_model.row(index, &row);
        if (std.mem.indexOf(u8, text, @errorName(status.first_error.?)) != null) found_error = true;
    }
    try t.expect(found_error);
    try h.controller.?.setSessionMode(.offline);
    try t.expect(h.live_model.first_runtime_error != null);
}

fn awaitModelClosed(model: *bridge.Model) !void {
    // Deliberately avoid Controller.tickLive: a separate permitted owner caller
    // closes/reopens between one real pointer-down and its delayed pointer-up.
    for (0..observation_turns) |_| {
        try model.tick();
        if (model.fullyClosed()) {
            try expectReleased(model.status.?.value);
            return;
        }
        try pause();
    }
    return error.LivePanelCloseObservationTimedOut;
}
fn reopenThroughModel(h: *Harness) !void {
    const doc = try h.document();
    const product = if (h.inspector.product) |*value| value else return error.ProductUnavailable;
    const state = try app.preview.Model.selectedState(&h.inspector, doc);
    const expected = try h.live_model.captureOpenIdentity(doc, product, state);
    try h.live_model.open(io, doc, product, state, expected);
}

test "live shared pointer identity survives mode attachment and Host ABA and fault Close remains real" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    const c = h.controller.?;
    try h.validate();
    _ = try h.selectState("explore");
    try h.panel();
    const play_rect = try h.rect(.resident_set_state);
    const play_point: ui.geometry.Point = .{ .x = play_rect.x + 2, .y = play_rect.y + 2 };
    try h.send(7, .{ .pointer_down = .{ .point = play_point, .button = 1, .clicks = 1 } });
    try t.expect(c.pressed != null);
    try c.setSessionMode(.live);
    try t.expect(c.pressed == null and c.dispatcher.focused == null);
    try h.send(7, .{ .pointer_up = .{ .point = play_point, .button = 1 } });
    try t.expect(c.requested == null and h.live_model.fullyClosed());
    const open_rect = try h.rect(.resident_open);
    const open_point: ui.geometry.Point = .{ .x = open_rect.x + 2, .y = open_rect.y + 2 };
    try h.send(7, .{ .pointer_down = .{ .point = open_point, .button = 1, .clicks = 1 } });
    try c.attachLive(&h.live_model);
    try t.expect(c.pressed == null and c.dispatcher.focused == null);
    try h.send(7, .{ .pointer_up = .{ .point = open_point, .button = 1 } });
    try t.expect(c.requested == null and h.live_model.fullyClosed());
    try h.perform(.resident_open);
    const first = h.live_model.identity.?;
    try h.send(7, .{ .pointer_down = .{ .point = play_point, .button = 1, .clicks = 1 } });
    try t.expect(c.pressed == @intFromEnum(app.layout.Widget.resident_set_state));
    try h.live_model.requestClose(first);
    try awaitModelClosed(&h.live_model);
    try reopenThroughModel(h);
    const second = h.live_model.identity.?;
    try t.expect(first.epoch != second.epoch);
    try t.expectEqual(first.revision, second.revision);
    try t.expectError(error.StaleLiveOpen, h.send(7, .{ .pointer_up = .{ .point = play_point, .button = 1 } }));
    try t.expect(c.requested == null and h.live_model.play_evidence.command == null);
    try h.perform(.resident_set_state);
    _ = try h.awaitExecuted(false);
    try h.press(.resident_stop);
    const old_stop = c.requested.?;
    try t.expectEqual(.live_stop, old_stop.action);
    // Priority Close cancels only this unsubmitted Stop. Play retains its real
    // terminal while an old Close press remains pending over a second reopen.
    const close_rect = try h.rect(.resident_close);
    const close_point: ui.geometry.Point = .{ .x = close_rect.x + 2, .y = close_rect.y + 2 };
    try h.send(7, .{ .pointer_down = .{ .point = close_point, .button = 1, .clicks = 1 } });
    try h.live_model.requestClose(second);
    try awaitModelClosed(&h.live_model);
    // Consume the obsolete captured Stop through the actual dispatch gate.
    try t.expectError(error.StaleLiveOpen, c.runRequested(io, .{}));
    try reopenThroughModel(h);
    const third = h.live_model.identity.?;
    try t.expect(second.epoch != third.epoch);
    try t.expectError(error.StaleLiveOpen, h.send(7, .{ .pointer_up = .{ .point = close_point, .button = 1 } }));
    try t.expect(!h.live_model.close_requested and h.live_model.stop_evidence.command == null);
    c.requested = old_stop;
    try t.expectError(error.StaleLiveOpen, c.runRequested(io, .{}));
    try t.expectEqualDeep(third, h.live_model.identity.?);
    _ = c.dispatcher.inputFault();
    try h.click(8, close_rect);
    try t.expect(!h.live_model.close_requested);
    try h.click(7, play_rect);
    try t.expect(c.requested == null and h.live_model.play_evidence.command == null);
    try h.click(7, close_rect);
    try t.expect(h.live_model.close_requested);
    _ = try h.awaitClosed();
    try t.expect(c.dispatcher.faulted);
    try t.expect(!c.quit_requested);
}

test "live panel real frame removes disabled omitted and resized pointer targets" {
    const render = @import("sme-ui-renderer");
    const view = @import("sme-author-app-host").view;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    const c = h.controller.?;
    var font = try ui.font.Font.initFile(ui.font.default_font_path);
    defer font.deinit();
    const pixels = try a.alloc(u8, ui.profile.atlas_width * ui.profile.atlas_height);
    defer a.free(pixels);
    const entries = try a.alloc(ui.atlas.Entry, ui.profile.glyph_entries);
    defer a.free(entries);
    var atlas = try ui.atlas.Atlas.init(&font, ui.profile.atlas_width, ui.profile.atlas_height, pixels, entries);
    const quads = try a.alloc(render.Quad, ui.profile.draw_quads);
    defer a.free(quads);
    const hits = try a.alloc(view.Hit, ui.profile.draw_quads);
    defer a.free(hits);
    var frame: view.Frame = .{ .atlas = &atlas, .quads = quads, .hits = hits, .metrics = try ui.geometry.Metrics.init(.{ .x = 960, .y = 640 }, .{ .x = 960, .y = 640 }, 1) };
    _ = try frame.buildRecovering(c, "headless live panel");
    try t.expect(frame.resident_budget_complete and !c.resident_render_suspended);
    var label: [256]u8 = undefined;
    try t.expectEqualStrings("Play", try c.residentControlLabel(.resident_set_state, &label));
    try t.expectEqualStrings("Session: Live", try c.residentControlLabel(.resident_session_mode, &label));
    const play_rect = try h.rect(.resident_set_state);
    const point: ui.geometry.Point = .{ .x = play_rect.x + 2, .y = play_rect.y + 2 };
    try t.expectEqual(@intFromEnum(app.layout.Widget.resident_set_state), c.registry.hit(point).?);
    for ([_]app.layout.Widget{ .resident_step, .resident_capture, .resident_restore, .resident_save, .resident_publish, .resident_rollback, .resident_session_mode }) |widget| {
        const rect = try h.rect(widget);
        try t.expect(c.registry.hit(.{ .x = rect.x + 2, .y = rect.y + 2 }) == null);
    }
    try h.send(7, .{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
    frame.quads = quads[0..1024];
    _ = try frame.buildRecovering(c, "headless live panel");
    try t.expect(c.resident_render_suspended);
    try t.expect(c.registry.hit(point) == null and c.pressed == null);
    frame.quads = quads;
    _ = try frame.buildRecovering(c, "headless live panel");
    try h.send(7, .{ .pointer_up = .{ .point = point, .button = 1 } });
    try t.expect(c.requested == null and h.live_model.play_evidence.command == null);
    const minimum_height = app.layout.resident_state_y + 26 + 100;
    try h.send(7, .{ .resize = .{ .x = 720, .y = minimum_height } });
    frame.metrics = try ui.geometry.Metrics.init(.{ .x = 720, .y = minimum_height }, .{ .x = 720, .y = minimum_height }, 1);
    _ = try frame.buildRecovering(c, "headless live panel");
    try t.expect(frame.resident_budget_complete and c.layout.residentFits());
    const narrow = try h.rect(.resident_set_state);
    const narrow_point: ui.geometry.Point = .{ .x = narrow.x + 2, .y = narrow.y + 2 };
    try h.send(7, .{ .pointer_down = .{ .point = narrow_point, .button = 1, .clicks = 1 } });
    try h.send(7, .{ .resize = .{ .x = 720, .y = minimum_height - 1 } });
    frame.metrics = try ui.geometry.Metrics.init(.{ .x = 720, .y = minimum_height - 1 }, .{ .x = 720, .y = minimum_height - 1 }, 1);
    _ = try frame.buildRecovering(c, "headless live panel");
    try t.expect(c.resident_render_suspended and c.registry.hit(narrow_point) == null);
    try t.expect(c.pressed == null and c.dispatcher.focused == null);
    try h.send(7, .{ .pointer_up = .{ .point = narrow_point, .button = 1 } });
    try t.expect(c.requested == null and h.live_model.play_evidence.command == null);
    // Application close is independent of an omitted panel. Actual joins and
    // release must precede quit_requested, even with no Play ever submitted.
    try h.send(7, .close);
    try t.expect(!c.quit_requested and h.live_model.close_requested);
    _ = try h.awaitClosed();
    try t.expect(c.quit_requested);
}

test "live pointer launch survives complete editor teardown before actual owner joins" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    try h.perform(.resident_set_state);
    _ = try h.awaitExecuted(false);
    const identity = h.live_model.identity.?;
    try expectExecutedEvidence(h.live_model.play_evidence, identity);
    // Actually free all mutable editor resources while the live Host exists.
    // Model remains in stable heap storage with adapted runner I/O alive through joins.
    try h.destroyEditor();
    try t.expect(!h.editor_alive and h.controller == null and h.resident == null);
    try t.expect(!h.live_model.fullyClosed());
    var text: [256]u8 = undefined;
    for (0..8) |index| _ = try h.live_model.row(index, &text);
    try h.live_model.requestClose(identity);
    try awaitModelClosed(&h.live_model);
    try t.expect(h.live_model.joined and h.live_model.close_acknowledged);
    try t.expectEqualDeep(identity, h.live_model.status.?.value.identity);
    try expectExecutedEvidence(h.live_model.play_evidence, identity);
    try t.expect(h.live_model.host == null);
    // The deferred harness cleanup sees editor_alive=false and does not touch
    // already-deinitialized Workspace/Inspector/Preview or Controller storage.
}
