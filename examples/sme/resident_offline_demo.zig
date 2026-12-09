//! Bounded authored-bank resident/offline intermediate. Only the public facade
//! and production offline backend are used. No fixture, compiler or private
//! owner field is imported. Full TASK-020 and complete replay remain separate.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const max_bank_bytes = 32 * 1024 * 1024;
const max_script_bytes = 64 * 1024;
const max_frames = 2_880_000; // Sixty seconds at the explicit 48 kHz profile.
const max_actions = 16;
const max_receipts = 64;
const max_schedule_facts = 256;
const max_report_bytes = 256 * 1024;
const max_output_bytes = 16 * 1024 * 1024;
const host_allocator_bytes = 256 * 1024 * 1024;
const quantum = 256;
const block_frames = 4096;
const channels = 2;

const Expected = struct {
    request_id: ?u64,
    terminal: enum { executed, capture_ready },
    committed_state: []const u8,
};
const Action = struct {
    action_id: u32,
    at_frame: u32,
    deadline_frame: u32,
    operation: enum { start, set_state, capture, restore },
    state: ?[]const u8 = null,
    expected: Expected,
};
const Script = struct {
    schema: []const u8,
    sample_rate: u32,
    quantum_frames: u32,
    control_block_frames: u32,
    seed: u64,
    total_frames: u32,
    actions: []const Action,
    fn validate(self: Script) !void {
        if (!std.mem.eql(u8, self.schema, "bugu.sme.resident-script/v1") or self.sample_rate != 48000 or self.quantum_frames != quantum or self.control_block_frames != block_frames) return error.UnsupportedScriptProfile;
        if (self.total_frames == 0 or self.total_frames > max_frames or self.total_frames % quantum != 0 or self.actions.len == 0 or self.actions.len > max_actions) return error.ScriptBudget;
        var end: u32 = 0;
        var capture_seen = false;
        var next_request: u64 = 1;
        for (self.actions, 0..) |action, index| {
            if (action.action_id != index + 1 or action.at_frame < end or action.deadline_frame <= action.at_frame or action.deadline_frame > self.total_frames or action.at_frame % quantum != 0 or action.deadline_frame % quantum != 0) return error.InvalidScriptTimeline;
            if (action.expected.committed_state.len == 0 or action.expected.committed_state.len > 64) return error.InvalidScriptState;
            switch (action.operation) {
                .start, .set_state => {
                    const name = action.state orelse return error.InvalidScriptState;
                    if (name.len == 0 or name.len > 64 or (action.operation == .start) != (index == 0)) return error.InvalidScriptState;
                },
                .capture => {
                    if (capture_seen or action.state != null or action.expected.request_id != null or action.expected.terminal != .capture_ready) return error.InvalidCaptureScript;
                    capture_seen = true;
                },
                .restore => if (!capture_seen or action.state != null) return error.InvalidRestoreScript,
            }
            if (action.operation != .capture) {
                if (action.expected.request_id != next_request or action.expected.terminal != .executed) return error.InvalidExpectedTicket;
                next_request += 1;
            }
            end = action.deadline_frame;
        }
        if (self.actions[0].operation != .start or self.actions[0].at_frame != 0) return error.InvalidScriptTimeline;
    }
};
const Phase = struct {
    context: u64,
    asset_generation: u64,
    transport_epoch: u64,
    plan_id: u64,
    plan_epoch: u64,
    phase_id: u64,
    outcome: []const u8,
    effective_frame: u64,
    fn from(value: music.PhaseReceipt) Phase {
        return .{ .context = value.token.context.value(), .asset_generation = value.token.asset_generation.value(), .transport_epoch = value.token.transport_epoch.value(), .plan_id = value.token.plan_id.value(), .plan_epoch = value.token.plan_epoch.value(), .phase_id = value.token.phase_id.value(), .outcome = @tagName(value.outcome), .effective_frame = value.effective_frame };
    }
};
const Ticket = struct {
    context: u64,
    request_id: u64,
    bank_context: u64,
    bank_index: u32,
    bank_incarnation: u32,
    asset_generation: u64,
    fn from(value: music.MusicRequestTicketV1) Ticket {
        return .{ .context = value.context, .request_id = value.request_id, .bank_context = value.bank.context, .bank_index = value.bank.handle.index, .bank_incarnation = value.bank.handle.generation, .asset_generation = value.bank.asset_generation };
    }
};
const Receipt = struct {
    ticket: Ticket,
    event: []const u8,
    accepted_control_tick: ?u64 = null,
    accepted_render_frame: ?u64 = null,
    terminal: ?[]const u8 = null,
    failure: ?[]const u8 = null,
    phase: ?Phase = null,
    collected_render_frame: u64,
};
const StateFact = struct {
    render_frame: u64,
    state: []const u8,
    committed_state: u64,
    committed_segment: u64,
    rendering_segment: u64,
    transport_epoch: u64,
    pending: bool,
    observation_complete: bool,
    dropped_observations: u64,
    stream_fault_count: u64,
    fn from(value: music.MusicRuntimeStatusV1) StateFact {
        return .{ .render_frame = value.render_frame, .state = @tagName(value.state), .committed_state = value.committed_state.value(), .committed_segment = value.committed_segment.value(), .rendering_segment = value.rendering_segment.value(), .transport_epoch = value.transport_epoch, .pending = value.pending, .observation_complete = value.complete, .dropped_observations = value.dropped_observations, .stream_fault_count = value.stream_fault_count };
    }
};
const ActionFact = struct {
    action_id: u32,
    submitted_render_frame: u64,
    ticket: ?Ticket = null,
    capture_ticket: ?music.MusicCaptureTicketV1 = null,
    observed_terminal: ?[]const u8 = null,
    failure: ?[]const u8 = null,
    capture_frame: ?u64 = null,
    snapshot_bytes: ?u32 = null,
    snapshot_sha256: ?[64]u8 = null,
    restore_phase: ?Phase = null,
    accepted_count: usize = 0,
    terminal_count: usize = 0,
    deadline_state: ?StateFact = null,
    post_terminal_frame: ?u64 = null,
    post_terminal_metrics: ?Metrics = null,
    expected_conditions_passed: bool = false,
};
const ScheduleFact = struct {
    context: u64,
    command_id: u64,
    kind: []const u8,
    request_id: u64,
    plan_id: u64,
    phase_id: u64,
    transport_epoch: u64,
    asset_generation: u64,
    planned_frame: u64,
    executed_frame: u64,
    observed_render_frame: u64,
    effective_frame: u64,
    target_segment: u64,
    result: []const u8,
    reason: []const u8,
};
const Metrics = struct {
    sample_count: usize = 0,
    finite: bool = true,
    peak: f64 = 0,
    rms: f64 = 0,
    clipped_samples: usize = 0,
    nonzero_samples: usize = 0,
    non_silent: bool = false,
};
const Artifact = struct { name: []const u8, bytes: usize, sha256: [64]u8 };
const Report = struct {
    schema: []const u8 = "bugu.sme.resident-report/v1",
    scope: []const u8 = "authored_resident_offline_intermediate",
    resident_execution_passed: bool = false,
    result: []const u8 = "failed",
    schedule_coverage_complete: bool = false,
    all_requested_gates_verified: bool = false,
    schedule_coverage: []const u8 = "no_events",
    observed_planned_commands: usize = 0,
    observed_executed_commands: usize = 0,
    executed_command_frame_mismatches: usize = 0,
    schedule_duplicate_identities: usize = 0,
    error_name: ?[]const u8 = null,
    cleanup_error: ?[]const u8 = null,
    load_failure: ?[]const u8 = null,
    sample_rate: u32 = 48000,
    channels: u32 = channels,
    quantum_frames: u32 = quantum,
    control_block_frames: u32 = block_frames,
    rendered_frames: u64 = 0,
    cleanup_rendered_frames: u64 = 0,
    host_allocator_reservation_bytes: usize = host_allocator_bytes,
    host_allocator_consumed_at_report_bytes: usize = 0,
    caller_pcm_capacity_bytes: usize = 0,
    runtime_memory_after_load: ?music.MusicRuntimeMemoryUsageV1 = null,
    runtime_peak_observed_retained_bytes: u64 = 0,
    bank_bytes: usize = 0,
    bank_sha256: [64]u8 = @splat('0'),
    bank_content_sha256: [64]u8 = @splat('0'),
    script_sha256: [64]u8 = @splat('0'),
    pcm_float32le_sha256: [64]u8 = @splat('0'),
    metrics: Metrics = .{},
    final_state: ?StateFact = null,
    runtime_recording_header_complete: ?bool = null,
    complete_replay_recording: bool = false,
    fresh_owner_replay_verified: bool = false,
    full_task020_complete: bool = false,
    device_verified: bool = false,
    planned_execution_pairs: usize = 0,
    schedule_frame_mismatches: usize = 0,
    shutdown: ?struct { sample_leases: u64, live_instances: u64 } = null,
    expected: Script,
    observed_actions: []const ActionFact = &.{},
    observed_receipts: []const Receipt = &.{},
    observed_schedule: []const ScheduleFact = &.{},
    artifacts: []const Artifact = &.{},
    limits: struct { bank_bytes: usize = max_bank_bytes, script_bytes: usize = max_script_bytes, rendered_frames: usize = max_frames, actions: usize = max_actions, receipts: usize = max_receipts, schedule_facts: usize = max_schedule_facts, report_bytes: usize = max_report_bytes, output_bundle_bytes: usize = max_output_bytes } = .{},
    gaps: []const []const u8 = &.{ "device_and_device_loss", "complete_ReplayInputV2_and_fresh_owner_replay", "streaming_seek_and_pressure", "nonzero_multifill", "layer_gain_policy_and_virtualization", "dialogue_sidechain_stinger_acoustics", "tempo_ramps_meter_changes_weighted_selection", "reload_rollback", "multichannel_device_layouts", "full_TASK020_TASK021_TASK022_acceptance" },
};

const Session = struct {
    allocator: std.mem.Allocator,
    control: *audio.ControlRuntime,
    renderer: *audio.RuntimeRenderer,
    owner: *music.MusicRuntime,
    backend: audio.RuntimeOfflineBackend,
    bank: ?music.MusicBankRefV1 = null,
    receipts: [max_receipts]Receipt = undefined,
    receipt_count: usize = 0,
    fn create(allocator: std.mem.Allocator, seed: u64) !*Session {
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        const control = try audio.ControlRuntime.create(allocator);
        errdefer allocator.destroy(control);
        const renderer = try allocator.create(audio.RuntimeRenderer);
        errdefer allocator.destroy(renderer);
        renderer.* = audio.RuntimeRenderer.init(control, 48000);
        const backend = try audio.RuntimeOfflineBackend.init(renderer, quantum, channels);
        const owner = try music.MusicRuntime.createV1(allocator, control, renderer, .{ .kind = .offline, .seed = seed, .quantum_frames = quantum, .control_driver = .integrated });
        self.* = .{ .allocator = allocator, .control = control, .renderer = renderer, .owner = owner, .backend = backend };
        return self;
    }
    fn pump(self: *Session) !void {
        _ = try self.control.controlTickV1(audio.runtime.max_control_drain);
        while (try self.owner.pollReceiptV1()) |value| {
            if (self.receipt_count == max_receipts) return error.ReceiptBudget;
            var row: Receipt = .{ .ticket = Ticket.from(value.ticket), .event = @tagName(value.event), .collected_render_frame = self.renderer.renderFrame() };
            switch (value.event) {
                .accepted => |v| {
                    row.accepted_control_tick = v.control_tick;
                    row.accepted_render_frame = v.render_frame;
                },
                .terminal => |v| {
                    row.terminal = @tagName(v);
                    switch (v) {
                        .executed, .cancelled_before_entry => |phase| row.phase = Phase.from(phase),
                        .rejected => |reason| row.failure = @tagName(reason),
                        .unchanged => {},
                        .control_applied => return error.UnexpectedControlReceipt,
                    }
                },
            }
            self.receipts[self.receipt_count] = row;
            self.receipt_count += 1;
        }
        // The separate phase channel is consumed too; request-linked facts above
        // retain the actual public terminal and its full identity.
        while (try self.owner.pollPhaseReceiptV1() != null) {}
    }
    fn renderTo(self: *Session, pcm: []f32, end: u32, rendered: *u64) !void {
        while (self.renderer.renderFrame() < end) {
            const begin = self.renderer.renderFrame();
            const count: u32 = @intCast(@min(block_frames, end - begin));
            if (begin != rendered.* or count % quantum != 0) return error.UnexpectedRenderFrontier;
            const output = try self.backend.renderFrames(self.allocator, count);
            defer self.allocator.free(output);
            @memcpy(pcm[@as(usize, @intCast(begin)) * channels ..][0..output.len], output);
            rendered.* += count;
            if (self.renderer.renderFrame() != rendered.*) return error.UnexpectedRenderAhead;
            try self.pump();
        }
    }
    fn close(self: *Session, report: *Report) !void {
        try self.owner.shutdown();
        // Bounded driver drain. Host destruction remains the authoritative
        // success condition; elapsed iterations never manufacture quiescence.
        for (0..16) |_| {
            try self.pump();
            const output = try self.backend.renderFrames(self.allocator, quantum * 2);
            self.allocator.free(output);
            report.cleanup_rendered_frames += quantum * 2;
            try self.pump();
            const result = self.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            report.shutdown = .{ .sample_leases = result.sample_leases, .live_instances = result.live_instances };
            self.allocator.destroy(self.renderer);
            self.allocator.destroy(self.control);
            return;
        }
        return error.CleanupPending;
    }
};
fn digest(bytes: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}
fn createOutputDir(io: std.Io, path: []const u8) !std.Io.Dir {
    if (path.len == 0 or path.len > 4096) return error.InvalidOutputPath;
    var components = std.fs.path.componentIterator(path);
    var parent = try std.Io.Dir.cwd().openDir(io, components.root() orelse ".", .{ .follow_symlinks = false });
    defer parent.close(io);
    var current = components.next() orelse return error.InvalidOutputPath;
    while (true) {
        if (std.mem.eql(u8, current.name, ".") or std.mem.eql(u8, current.name, "..")) return error.InvalidOutputPath;
        if (components.next()) |next| {
            const child = try parent.openDir(io, current.name, .{ .follow_symlinks = false });
            parent.close(io);
            parent = child;
            current = next;
        } else {
            try parent.createDir(io, current.name, .default_dir);
            return parent.openDir(io, current.name, .{ .follow_symlinks = false });
        }
    }
}
fn readSaved(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) ![]u8 {
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
    defer file.close(io);
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemaining(allocator, .limited(music.ResidentStateCodecV1.capacity));
}
fn writeFresh(io: std.Io, dir: std.Io.Dir, name: []const u8, bytes: []const u8) !Artifact {
    const file = try dir.createFile(io, name, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    return .{ .name = name, .bytes = bytes.len, .sha256 = digest(bytes) };
}
fn boundedJson(allocator: std.mem.Allocator, value: anytype, limit: usize) ![]u8 {
    const buffer = try allocator.alloc(u8, limit);
    defer allocator.free(buffer);
    var writer = std.Io.Writer.fixed(buffer);
    try std.json.Stringify.value(value, .{ .whitespace = .indent_2, .emit_null_optional_fields = true }, &writer);
    try writer.writeByte('\n');
    return allocator.dupe(u8, writer.buffered());
}
fn sameScheduleIdentity(a: ScheduleFact, b: ScheduleFact) bool {
    return a.context == b.context and a.command_id == b.command_id and a.plan_id == b.plan_id and a.phase_id == b.phase_id and a.transport_epoch == b.transport_epoch and a.asset_generation == b.asset_generation;
}
fn collectSchedule(session: *Session, output: *[max_schedule_facts]ScheduleFact, report: *Report) ![]const ScheduleFact {
    var count: usize = 0;
    for (session.owner.scheduleRecords()) |entry| {
        if (entry != .event) continue;
        const row = entry.event;
        if (row.kind != .planned and row.kind != .executed and row.kind != .rejected) continue;
        if (count == output.len) return error.ScheduleBudget;
        output[count] = .{ .context = row.context, .command_id = row.command_id, .kind = @tagName(row.kind), .request_id = row.request_id, .plan_id = row.plan_id, .phase_id = row.phase_id, .transport_epoch = row.transport_epoch, .asset_generation = row.asset_generation, .planned_frame = row.planned_frame, .executed_frame = row.executed_frame, .observed_render_frame = row.observed_render_frame, .effective_frame = row.effective_frame, .target_segment = row.target_segment, .result = @tagName(row.result), .reason = @tagName(row.reason) };
        if (row.kind == .planned or row.kind == .executed) {
            for (output[0..count]) |earlier| {
                if (std.mem.eql(u8, earlier.kind, output[count].kind) and sameScheduleIdentity(earlier, output[count])) {
                    report.schedule_duplicate_identities += 1;
                    break;
                }
            }
        }
        if (row.kind == .planned) report.observed_planned_commands += 1;
        if (row.kind == .executed) {
            report.observed_executed_commands += 1;
            report.executed_command_frame_mismatches += @intFromBool(row.planned_frame != row.executed_frame);
        }
        count += 1;
    }
    // Compare only genuine matching planned/executed events. Missing events are
    // left missing, never synthesized from an expected frame or receipt.
    for (output[0..count]) |executed| {
        if (!std.mem.eql(u8, executed.kind, "executed")) continue;
        for (output[0..count]) |planned| {
            if (!std.mem.eql(u8, planned.kind, "planned") or planned.context != executed.context or planned.command_id != executed.command_id or planned.plan_id != executed.plan_id or planned.phase_id != executed.phase_id or planned.transport_epoch != executed.transport_epoch or planned.asset_generation != executed.asset_generation) continue;
            report.planned_execution_pairs += 1;
            report.schedule_frame_mismatches += @intFromBool(planned.planned_frame != executed.executed_frame);
            break;
        }
    }
    report.schedule_coverage_complete = report.schedule_duplicate_identities == 0 and report.observed_executed_commands != 0 and report.planned_execution_pairs == report.observed_executed_commands and report.observed_planned_commands == report.observed_executed_commands;
    report.schedule_coverage = if (report.schedule_coverage_complete) "paired_events_complete" else if (report.observed_planned_commands != 0) "paired_events_incomplete" else if (report.observed_executed_commands != 0) "executed_events_only" else "no_events";
    return output[0..count];
}
fn checkAction(session: *Session, action: Action, fact: *ActionFact) !void {
    const status = try session.owner.snapshotV1();
    fact.deadline_state = StateFact.from(status);
    if (fact.ticket) |ticket| for (session.receipts[0..session.receipt_count]) |receipt| {
        if (receipt.ticket.request_id != ticket.request_id or receipt.ticket.context != ticket.context) continue;
        if (std.mem.eql(u8, receipt.event, "accepted")) {
            fact.accepted_count += 1;
        } else {
            fact.terminal_count += 1;
            fact.observed_terminal = receipt.terminal;
            if (receipt.phase) |phase| {
                fact.post_terminal_frame = phase.effective_frame;
            }
            if (receipt.phase) |phase| if (phase.effective_frame < action.at_frame or phase.effective_frame > action.deadline_frame or !std.mem.eql(u8, phase.outcome, "executed")) return error.TerminalFrameMismatch;
        }
    };
    if (status.render_frame != action.deadline_frame or status.committed_state.value() != try music.hashName(action.expected.committed_state) or status.pending or status.stream_fault_count != 0 or status.dropped_observations != 0) return error.DeadlineStateMismatch;
    if (action.operation == .capture) {
        if (fact.capture_frame == null or fact.capture_frame.? < action.at_frame or fact.capture_frame.? > action.deadline_frame or fact.observed_terminal == null or !std.mem.eql(u8, fact.observed_terminal.?, "capture_ready")) return error.CaptureDeadlineMissed;
    } else {
        if (fact.ticket == null or fact.ticket.?.request_id != action.expected.request_id or fact.accepted_count != 1 or fact.terminal_count != 1 or fact.observed_terminal == null or !std.mem.eql(u8, fact.observed_terminal.?, "executed")) return error.ReceiptExpectationMismatch;
    }
    fact.expected_conditions_passed = true;
}
fn runScript(session: *Session, io: std.Io, output: std.Io.Dir, bank: []const u8, pcm: []f32, report: *Report, facts: *[max_actions]ActionFact, snapshot_artifact: *?Artifact) !void {
    const load = try session.owner.loadBank(bank);
    if (!try session.owner.workerOneV1()) return error.NoLoadWork;
    const loaded = try session.owner.pollLoad(load);
    switch (loaded) {
        .pending => return error.UnexpectedResidentLoadPending,
        .failed => |reason| {
            report.load_failure = @tagName(reason);
            try session.owner.acknowledgeLoad(load);
            return error.BankAdmissionFailed;
        },
        .ready => |value| {
            session.bank = value.bank;
            report.bank_content_sha256 = std.fmt.bytesToHex(value.content_hash, .lower);
            try session.owner.acknowledgeLoad(load);
        },
    }
    try session.pump();
    report.runtime_memory_after_load = try session.owner.memoryUsageV1();
    report.runtime_peak_observed_retained_bytes = report.runtime_memory_after_load.?.observedRetainedBytes();
    const saved = try session.allocator.create(music.MusicResidentSnapshotV1);
    defer session.allocator.destroy(saved);
    saved.* = .{};
    for (report.expected.actions, 0..) |action, index| {
        try session.renderTo(pcm, action.at_frame, &report.rendered_frames);
        facts[index] = .{ .action_id = action.action_id, .submitted_render_frame = session.renderer.renderFrame() };
        report.observed_actions = facts[0 .. index + 1];
        const fact = &facts[index];
        var restore_ticket: ?music.MusicRequestTicketV1 = null;
        switch (action.operation) {
            .start, .set_state => {
                const state = try music.MusicStateId.fromName(action.state.?);
                const ticket = if (action.operation == .start) try session.owner.start(session.bank.?, state) else try session.owner.submitV1(session.bank.?, .{ .set_state = .{ .state = state } });
                fact.ticket = Ticket.from(ticket);
            },
            .capture => fact.capture_ticket = try session.owner.captureStateV1(session.bank.?),
            .restore => {
                const artifact = snapshot_artifact.* orelse return error.MissingSavedSnapshot;
                const bytes = try readSaved(session.allocator, io, output, artifact.name);
                defer session.allocator.free(bytes);
                if (!std.mem.eql(u8, &digest(bytes), &artifact.sha256) or bytes.len != artifact.bytes) return error.SavedSnapshotChanged;
                restore_ticket = try session.owner.restoreStateV1(session.bank.?, bytes);
                fact.ticket = Ticket.from(restore_ticket.?);
                fact.snapshot_bytes = @intCast(bytes.len);
                fact.snapshot_sha256 = digest(bytes);
            },
        }
        try session.pump();
        report.runtime_peak_observed_retained_bytes = @max(report.runtime_peak_observed_retained_bytes, (try session.owner.memoryUsageV1()).observedRetainedBytes());
        while (session.renderer.renderFrame() < action.deadline_frame) {
            try session.renderTo(pcm, @intCast(@min(action.deadline_frame, session.renderer.renderFrame() + block_frames)), &report.rendered_frames);
            if (fact.capture_ticket) |ticket| {
                const result = try session.owner.pollCaptureStateV1(ticket, saved);
                switch (result) {
                    .pending => {},
                    .failed => |reason| {
                        fact.failure = @tagName(reason);
                        return error.CaptureFailed;
                    },
                    .ready => |value| {
                        fact.capture_frame = value.capture_frame;
                        fact.snapshot_bytes = value.byte_size;
                        fact.snapshot_sha256 = std.fmt.bytesToHex(value.hash, .lower);
                        fact.observed_terminal = "capture_ready";
                        snapshot_artifact.* = try writeFresh(io, output, "resident-state.bin", saved.slice());
                        try session.owner.acknowledgeCaptureV1(ticket);
                        // Keep the observed ticket in the report; use terminal
                        // state to prevent a second read after acknowledgement.
                        break;
                    },
                }
            }
            if (restore_ticket) |ticket| {
                switch (try session.owner.pollRestoreStateV1(ticket)) {
                    .pending => {},
                    .failed => |reason| {
                        fact.failure = @tagName(reason);
                        return error.RestoreFailed;
                    },
                    .installed => |value| {
                        fact.restore_phase = Phase.from(value);
                        try session.owner.acknowledgeRestoreV1(ticket);
                        restore_ticket = null;
                        break;
                    },
                }
            }
        }
        try session.renderTo(pcm, action.deadline_frame, &report.rendered_frames);
        try session.pump();
        if (restore_ticket != null) return error.RestoreDeadlineMissed;
        try checkAction(session, action, fact);
        const begin = fact.post_terminal_frame orelse fact.capture_frame.?;
        fact.post_terminal_frame = begin;
        fact.post_terminal_metrics = analyze(pcm[@as(usize, @intCast(begin)) * channels .. @as(usize, action.deadline_frame) * channels]);
        if (!fact.post_terminal_metrics.?.finite or !fact.post_terminal_metrics.?.non_silent or fact.post_terminal_metrics.?.clipped_samples != 0) return error.ActionPcmQualityFailed;
    }
    try session.renderTo(pcm, report.expected.total_frames, &report.rendered_frames);
    try session.pump();
    report.final_state = StateFact.from(try session.owner.snapshotV1());
    report.runtime_recording_header_complete = session.owner.recordingHeader().complete;
}
fn analyze(pcm: []const f32) Metrics {
    var metrics: Metrics = .{ .sample_count = pcm.len };
    var sum: f64 = 0;
    for (pcm) |sample| {
        if (!std.math.isFinite(sample)) {
            metrics.finite = false;
            continue;
        }
        const value: f64 = sample;
        metrics.peak = @max(metrics.peak, @abs(value));
        metrics.clipped_samples += @intFromBool(@abs(value) >= 1);
        metrics.nonzero_samples += @intFromBool(value != 0);
        sum += value * value;
    }
    if (pcm.len != 0) metrics.rms = @sqrt(sum / @as(f64, @floatFromInt(pcm.len)));
    metrics.non_silent = metrics.rms > 0.00001;
    return metrics;
}
fn measure(pcm: []const f32, report: *Report) void {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (pcm) |sample| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, @bitCast(sample), .little);
        hash.update(&bytes);
    }
    report.metrics = analyze(pcm);
    report.pcm_float32le_sha256 = std.fmt.bytesToHex(hash.finalResult(), .lower);
}
fn execute(init: std.process.Init, bank_path: []const u8, script_path: []const u8, output_path: []const u8) !bool {
    // A real, hard application allocation ceiling, sized for the authored
    // 24.6 MB bank, copied/decoded resident PCM and bounded render artifacts.
    // The runtime still performs its unchanged own capability/admission checks.
    const backing = try init.gpa.alloc(u8, host_allocator_bytes);
    var retain_storage = false;
    defer if (!retain_storage) init.gpa.free(backing);
    var fixed = std.heap.FixedBufferAllocator.init(backing);
    const allocator = fixed.allocator();
    const io = init.io;
    const bank = try std.Io.Dir.cwd().readFileAlloc(io, bank_path, allocator, .limited(max_bank_bytes));
    defer if (!retain_storage) allocator.free(bank);
    const script_bytes = try std.Io.Dir.cwd().readFileAlloc(io, script_path, allocator, .limited(max_script_bytes));
    defer allocator.free(script_bytes);
    const parsed = try std.json.parseFromSlice(Script, allocator, script_bytes, .{ .allocate = .alloc_always, .max_value_len = max_script_bytes });
    defer parsed.deinit();
    try parsed.value.validate();
    // An exclusive directory is the publication boundary. A failed run leaves
    // its truthful partial report and never overwrites an earlier result.
    var output = try createOutputDir(io, output_path);
    defer output.close(io);
    var report: Report = .{ .expected = parsed.value, .bank_bytes = bank.len, .bank_sha256 = digest(bank), .script_sha256 = digest(script_bytes) };
    var artifacts: [4]Artifact = undefined;
    var artifact_count: usize = 0;
    artifacts[artifact_count] = try writeFresh(io, output, "input-script.json", script_bytes);
    artifact_count += 1;
    const pcm = try allocator.alloc(f32, @as(usize, parsed.value.total_frames) * channels);
    defer allocator.free(pcm);
    var facts: [max_actions]ActionFact = undefined;
    var schedule_facts: [max_schedule_facts]ScheduleFact = undefined;
    var snapshot_artifact: ?Artifact = null;
    const session = try Session.create(allocator, parsed.value.seed);
    // If destruction fails, retain all live owner/host storage until process
    // exit. Do not label process exit as successful drain.
    defer if (!retain_storage) allocator.destroy(session);
    runScript(session, io, output, bank, pcm, &report, &facts, &snapshot_artifact) catch |err| {
        report.error_name = @errorName(err);
    };
    report.observed_schedule = collectSchedule(session, &schedule_facts, &report) catch |err| blk: {
        if (report.error_name == null) report.error_name = @errorName(err);
        break :blk &.{};
    };
    session.close(&report) catch |err| {
        report.cleanup_error = @errorName(err);
        retain_storage = true;
    };
    report.observed_receipts = session.receipts[0..session.receipt_count];
    const rendered_pcm = pcm[0 .. @as(usize, @intCast(report.rendered_frames)) * channels];
    measure(rendered_pcm, &report);
    if (!report.metrics.finite or !report.metrics.non_silent or report.metrics.clipped_samples != 0) {
        if (report.error_name == null) report.error_name = "PcmQualityFailed";
    }
    if (report.schedule_duplicate_identities != 0 and report.error_name == null) report.error_name = "ScheduleDuplicateIdentity";
    if ((report.schedule_frame_mismatches != 0 or report.executed_command_frame_mismatches != 0) and report.error_name == null) report.error_name = "ScheduleFrameMismatch";
    if (snapshot_artifact) |value| {
        artifacts[artifact_count] = value;
        artifact_count += 1;
    }
    if (report.metrics.finite) {
        const wav_buffer = try allocator.alloc(u8, rendered_pcm.len * 2 + 128);
        defer allocator.free(wav_buffer);
        var writer = std.Io.Writer.fixed(wav_buffer);
        try audio.device.writeWavHeader(&writer, @intCast(report.rendered_frames), 48000, audio.device.channel_layout.stereo);
        try audio.device.writeWavSamples(&writer, rendered_pcm);
        artifacts[artifact_count] = try writeFresh(io, output, "output.wav", writer.buffered());
        artifact_count += 1;
    }
    report.artifacts = artifacts[0..artifact_count];
    report.caller_pcm_capacity_bytes = pcm.len * @sizeOf(f32);
    report.host_allocator_consumed_at_report_bytes = fixed.end_index;
    report.resident_execution_passed = report.error_name == null and report.cleanup_error == null and report.shutdown != null and report.shutdown.?.sample_leases == 0 and report.shutdown.?.live_instances == 0 and report.rendered_frames == parsed.value.total_frames;
    report.all_requested_gates_verified = report.resident_execution_passed and report.schedule_coverage_complete;
    report.result = if (!report.resident_execution_passed) "failed" else if (report.all_requested_gates_verified) "passed" else "partial";
    const report_bytes = try boundedJson(allocator, report, max_report_bytes);
    defer allocator.free(report_bytes);
    artifacts[artifact_count] = try writeFresh(io, output, "report.json", report_bytes);
    artifact_count += 1;
    var total: usize = 0;
    for (artifacts[0..artifact_count]) |artifact| total += artifact.bytes;
    const manifest = try boundedJson(allocator, .{ .schema = "bugu.sme.resident-artifacts/v1", .resident_execution_passed = report.resident_execution_passed, .all_requested_gates_verified = report.all_requested_gates_verified, .result = report.result, .files = artifacts[0..artifact_count], .listed_bytes = total, .output_budget_bytes = max_output_bytes, .self_hash_excluded = true }, 8192);
    defer allocator.free(manifest);
    if (total + manifest.len > max_output_bytes) return error.OutputBudgetExceeded;
    _ = try writeFresh(io, output, "artifacts.json", manifest);
    return report.resident_execution_passed;
}
pub fn main(init: std.process.Init) void {
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &.{});
    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch {
        std.process.exit(2);
    };
    defer args.deinit();
    _ = args.skip();
    var bank: ?[]const u8 = null;
    var script: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var offline = false;
    var invalid = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--offline") and !offline) {
            offline = true;
        } else if (std.mem.eql(u8, arg, "--bank") and bank == null) {
            bank = args.next() orelse {
                invalid = true;
                break;
            };
        } else if (std.mem.eql(u8, arg, "--script") and script == null) {
            script = args.next() orelse {
                invalid = true;
                break;
            };
        } else if (std.mem.eql(u8, arg, "--output-dir") and output == null) {
            output = args.next() orelse {
                invalid = true;
                break;
            };
        } else {
            invalid = true;
            break;
        }
    }
    if (invalid or !offline or bank == null or script == null or output == null) {
        stderr.interface.writeAll("Usage: sme-resident-offline-demo --offline --bank <compiled.smebank> --script <resident-v1.json> --output-dir <new-directory>\nResident/offline intermediate only; no device or full TASK-020 claim.\n") catch {};
        stderr.interface.flush() catch {};
        std.process.exit(2);
    }
    const success = execute(init, bank.?, script.?, output.?) catch |err| {
        stderr.interface.print("resident-offline: {s}; no successful run claimed.\n", .{@errorName(err)}) catch {};
        stderr.interface.flush() catch {};
        std.process.exit(1);
    };
    stderr.interface.print("resident-offline: {s}; inspect report.json and artifacts.json in the supplied output directory.\n", .{if (success) "resident actions/PCM/cleanup passed; inspect separate schedule-coverage gate" else "failed; partial observations retained"}) catch {};
    stderr.interface.flush() catch {};
    std.process.exit(if (success) 0 else 1);
}
