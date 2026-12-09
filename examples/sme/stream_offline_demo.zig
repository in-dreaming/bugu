//! Bounded authored-bank streamed/offline intermediate. Only the public facade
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
const max_trace_bytes = 7 * 1024 * 1024;
const max_trace_logical_bytes = 48 * 1024 * 1024;
const max_trace_line_bytes = 16 * 1024;
const trace_history_bytes = std.compress.flate.max_window_len;
const TraceCompressor = std.compress.flate.Compress;
const trace_slots = 4096;
const host_allocator_bytes = 256 * 1024 * 1024;
const quantum = 256;
const block_frames = 256; // Worker/Control service each real Render visibility quantum.
const channels = 2;

const Expected = struct {
    request_id: ?u64,
    terminal: enum { executed, capture_ready, rejected_cancelled },
    committed_state: []const u8,
};
const Action = struct {
    action_id: u32,
    at_frame: u32,
    deadline_frame: u32,
    operation: enum { start, set_state, capture, restore, cancel_restore },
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
        if (!std.mem.eql(u8, self.schema, "bugu.sme.stream-script/v1") or self.sample_rate != 48000 or self.quantum_frames != quantum or self.control_block_frames != block_frames) return error.UnsupportedScriptProfile;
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
                .restore, .cancel_restore => if (!capture_seen or action.state != null) return error.InvalidRestoreScript,
            }
            if (action.operation != .capture) {
                if (action.expected.request_id != next_request or action.expected.terminal != (if (action.operation == .cancel_restore) @as(@FieldType(Expected, "terminal"), .rejected_cancelled) else .executed)) return error.InvalidExpectedTicket;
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
    diagnostics_complete: bool,
    replay_unsupported: bool,
    trace_inputs_dropped: u64,
    trace_schedule_dropped: u64,
    trace_counter_exhausted: bool,
    dropped_observations: u64,
    stream_fault_count: u64,
    fn from(value: music.MusicRuntimeStatusV1) StateFact {
        return .{ .render_frame = value.render_frame, .state = @tagName(value.state), .committed_state = value.committed_state.value(), .committed_segment = value.committed_segment.value(), .rendering_segment = value.rendering_segment.value(), .transport_epoch = value.transport_epoch, .pending = value.pending, .observation_complete = value.complete, .diagnostics_complete = value.diagnostics_complete, .replay_unsupported = value.replay_unsupported, .trace_inputs_dropped = value.trace_inputs_dropped, .trace_schedule_dropped = value.trace_schedule_dropped, .trace_counter_exhausted = value.trace_counter_exhausted, .dropped_observations = value.dropped_observations, .stream_fault_count = value.stream_fault_count };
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
    cancel_requested_render_frame: ?u64 = null,
    drain_before_cancel: ?music.MusicRuntimeDrainStatusV1 = null,
    drain_after_ack: ?music.MusicRuntimeDrainStatusV1 = null,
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
const SnapshotHeader = struct {
    value: music.ResidentStateCodecV1.Header,
    // Fixed byte arrays otherwise stringify conditionally as UTF-8 strings.
    // Preserve one unambiguous JSON representation of the actual binary hash.
    pub fn jsonStringify(self: SnapshotHeader, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (std.meta.fields(music.ResidentStateCodecV1.Header)) |field| {
            try writer.objectField(field.name);
            if (comptime std.mem.eql(u8, field.name, "bank_content_hash")) {
                try writer.beginArray();
                for (self.value.bank_content_hash) |byte| try writer.write(byte);
                try writer.endArray();
            } else try writer.write(@field(self.value, field.name));
        }
        try writer.endObject();
    }
};
const MemoryObservation = struct { render_frame: u64, usage: music.MusicRuntimeMemoryUsageV1 };
const TraceSummary = struct {
    input_records: u64 = 0,
    schedule_records: u64 = 0,
    drain_calls: u64 = 0,
    max_input_batch: usize = 0,
    max_schedule_batch: usize = 0,
    input_record_bytes: usize = @sizeOf(music.trace.Input),
    schedule_record_bytes: usize = @sizeOf(music.trace.ScheduleEntry),
    buffer_capacity_bytes: usize = max_trace_bytes,
    copy_buffer_bytes: usize = trace_slots * (@sizeOf(music.trace.Input) + @sizeOf(music.trace.ScheduleEntry)),
    serialized_bytes: usize = 0,
    compressed_bytes: usize = 0,
    compressor_bytes: usize = @sizeOf(TraceCompressor),
    compressor_history_bytes: usize = trace_history_bytes,
    serialization_scratch_bytes: usize = max_trace_line_bytes,
    inputs_dropped: u64 = 0,
    schedule_dropped: u64 = 0,
    counter_exhausted: bool = false,
};
const Report = struct {
    schema: []const u8 = "bugu.sme.stream-report/v2",
    trace: TraceSummary = .{},
    scope: []const u8 = "authored_stream_offline_intermediate",
    stream_execution_passed: bool = false,
    snapshot_profile: []const u8 = "stream_direct_v1",
    snapshot_wire_version: u16 = 1,
    snapshot_semantic_profile_version: u16 = 2,
    snapshot_header: ?SnapshotHeader = null,
    full_streaming: bool = false,
    full_save_restore: bool = false,
    full_replay: bool = false,
    provider_stream_count: usize = 0,
    provider_retained_bytes: u64 = 0,
    provider_counts: @FieldType(music.BankSourceProviderV2, "counts") = .{},
    provider_destroyed: bool = false,
    provider_fail_open_call: ?usize = null,
    worker_pumps: u64 = 0,
    restore_pcm: ?struct { frames: u32 = quantum, capture_frame: u64, restored_frame: u64, max_abs_error: f64, tolerance: f64 = 0.0001, passed: bool } = null,
    result: []const u8 = "failed",
    schedule_coverage_complete: bool = false,
    all_requested_gates_verified: bool = false,
    schedule_coverage: []const u8 = "no_events",
    observed_planned_commands: usize = 0,
    observed_executed_commands: usize = 0,
    executed_command_frame_mismatches: usize = 0,
    schedule_duplicate_identities: usize = 0,
    successful_terminal_phases: usize = 0,
    terminal_phases_with_executed_events: usize = 0,
    terminal_phases_with_paired_events: usize = 0,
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
    runtime_memory_observations: []const MemoryObservation = &.{},
    runtime_peak_observed_retained_bytes: u64 = 0,
    bank_bytes: usize = 0,
    bank_sha256: [64]u8 = @splat('0'),
    bank_content_sha256: [64]u8 = @splat('0'),
    script_sha256: [64]u8 = @splat('0'),
    pcm_float32le_sha256: [64]u8 = @splat('0'),
    metrics: Metrics = .{},
    final_state: ?StateFact = null,
    tail_pcm: ?struct { begin_frame: u64, end_frame: u64, metrics: Metrics } = null,
    final_validation_passed: bool = false,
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
    gaps: []const []const u8 = &.{ "device_and_device_loss", "complete_ReplayInputV2_and_fresh_owner_replay", "full_streaming_seek_pressure_and_composition", "nonzero_multifill", "layer_gain_policy_and_virtualization", "dialogue_sidechain_stinger_acoustics", "tempo_ramps_meter_changes_weighted_selection", "reload_rollback", "multichannel_device_layouts", "full_TASK020_TASK021_TASK022_acceptance" },
};

const Session = struct {
    allocator: std.mem.Allocator,
    control: *audio.ControlRuntime,
    renderer: *audio.RuntimeRenderer,
    owner: *music.MusicRuntime,
    backend: audio.RuntimeOfflineBackend,
    bank: ?music.MusicBankRefV1 = null,
    provider: *music.BankSourceProviderV2,
    worker_pumps: u64 = 0,
    live_capture: ?music.MusicCaptureTicketV1 = null,
    live_restore: ?music.MusicRequestTicketV1 = null,
    snapshot_buffer: ?*music.MusicResidentSnapshotV1 = null,
    memory_observations: [max_actions + 2]MemoryObservation = undefined,
    memory_count: usize = 0,
    receipts: [max_receipts]Receipt = undefined,
    receipt_count: usize = 0,
    trace_inputs: []music.trace.Input,
    trace_schedule: []music.trace.ScheduleEntry,
    trace_writer: std.Io.Writer,
    trace_compressor: *TraceCompressor,
    trace_line_buffer: []u8,
    trace_summary: TraceSummary = .{},
    trace_error: ?[]const u8 = null,
    trace_compressor_failed: bool = false,
    cleanup_mode: bool = false,
    events: [max_schedule_facts]music.trace.ScheduleRecord = undefined,
    event_count: usize = 0,
    fn create(allocator: std.mem.Allocator, seed: u64, provider: *music.BankSourceProviderV2) !*Session {
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        const control = try audio.ControlRuntime.create(allocator);
        errdefer allocator.destroy(control);
        const renderer = try allocator.create(audio.RuntimeRenderer);
        errdefer allocator.destroy(renderer);
        renderer.* = audio.RuntimeRenderer.init(control, 48000);
        const backend = try audio.RuntimeOfflineBackend.init(renderer, quantum, channels);
        const inputs = try allocator.alloc(music.trace.Input, trace_slots);
        errdefer allocator.free(inputs);
        const schedule = try allocator.alloc(music.trace.ScheduleEntry, trace_slots);
        errdefer allocator.free(schedule);
        const trace_bytes = try allocator.alloc(u8, max_trace_bytes);
        errdefer allocator.free(trace_bytes);
        const compressor = try allocator.create(TraceCompressor);
        errdefer allocator.destroy(compressor);
        const history = try allocator.alloc(u8, trace_history_bytes);
        errdefer allocator.free(history);
        const line_buffer = try allocator.alloc(u8, max_trace_line_bytes);
        errdefer allocator.free(line_buffer);
        self.* = .{ .allocator = allocator, .control = control, .renderer = renderer, .owner = undefined, .backend = backend, .provider = provider, .trace_inputs = inputs, .trace_schedule = schedule, .trace_writer = .fixed(trace_bytes), .trace_compressor = compressor, .trace_line_buffer = line_buffer };
        // The output writer has its final address before Compress retains it.
        compressor.* = try .init(&self.trace_writer, history, .gzip, .default);
        try self.traceLine(.{ .schema = "bugu.sme.retained-trace/v1" });
        self.owner = try music.MusicRuntime.createV1(allocator, control, renderer, .{ .kind = .offline, .seed = seed, .quantum_frames = quantum, .control_driver = .integrated, .snapshot_profile = .stream_direct_v1, .streaming_reservation = .release_profile });
        return self;
    }
    fn controlPump(self: *Session) !void {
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
        self.drainTrace() catch |err| {
            if (self.trace_error == null) self.trace_error = @errorName(err);
            // Evidence failure must not prevent real cancellation/destruction.
            if (!self.cleanup_mode) return err;
        };
    }
    fn traceLine(self: *Session, value: anytype) !void {
        var line = std.Io.Writer.fixed(self.trace_line_buffer);
        try std.json.Stringify.value(value, .{ .emit_null_optional_fields = true }, &line);
        try line.writeByte('\n');
        const bytes = line.buffered();
        if (bytes.len > max_trace_logical_bytes - self.trace_summary.serialized_bytes) return error.TraceLogicalBudget;
        self.trace_compressor.writer.writeAll(bytes) catch |err| {
            self.trace_compressor_failed = true;
            return err;
        };
        self.trace_summary.serialized_bytes += bytes.len;
    }
    fn drainTrace(self: *Session) !void {
        const batch = try self.owner.copyAndDrainTraceV1(self.trace_inputs, self.trace_schedule);
        const summary = &self.trace_summary;
        if (batch.input_begin != summary.input_records or batch.schedule_begin != summary.schedule_records) return error.TraceOrdinalMismatch;
        summary.input_records += batch.input_count;
        summary.schedule_records += batch.schedule_count;
        summary.drain_calls += 1;
        summary.max_input_batch = @max(summary.max_input_batch, batch.input_count);
        summary.max_schedule_batch = @max(summary.max_schedule_batch, batch.schedule_count);
        summary.inputs_dropped = batch.inputs_dropped;
        summary.schedule_dropped = batch.schedule_dropped;
        summary.counter_exhausted = batch.counter_exhausted;
        // Original producer order is retained separately for both channels. This
        // JSONL is owned diagnostic data, never a claimed complete replay envelope.
        if (self.trace_error == null and (batch.input_count != 0 or batch.schedule_count != 0)) {
            try self.traceLine(.{ .kind = "batch", .input_begin = batch.input_begin, .input_count = batch.input_count, .schedule_begin = batch.schedule_begin, .schedule_count = batch.schedule_count });
            for (self.trace_inputs[0..batch.input_count], 0..) |record, i| try self.traceLine(.{ .kind = "input", .ordinal = batch.input_begin + i, .record = record });
            for (self.trace_schedule[0..batch.schedule_count], 0..) |record, i| {
                try self.traceLine(.{ .kind = "schedule", .ordinal = batch.schedule_begin + i, .record = record });
                if (record != .event) continue;
                const row = record.event;
                if (row.kind != .planned and row.kind != .executed and row.kind != .rejected) continue;
                if (self.event_count == self.events.len) return error.ScheduleBudget;
                self.events[self.event_count] = row;
                self.event_count += 1;
            }
        }
        if (batch.inputs_dropped != 0 or batch.schedule_dropped != 0 or batch.counter_exhausted) return error.TraceLoss;
    }
    fn observeMemory(self: *Session, report: *Report) !void {
        if (self.memory_count == self.memory_observations.len) return error.MemoryObservationBudget;
        const usage = try self.owner.memoryUsageV1();
        if (usage.worker_allocations_unobserved or usage.stream_service_bytes == 0) return error.IncompleteMemoryObservation;
        self.memory_observations[self.memory_count] = .{ .render_frame = self.renderer.renderFrame(), .usage = usage };
        self.memory_count += 1;
        report.runtime_memory_observations = self.memory_observations[0..self.memory_count];
        report.runtime_peak_observed_retained_bytes = @max(report.runtime_peak_observed_retained_bytes, usage.observedRetainedBytes());
    }
    fn workerDrain(self: *Session) !void {
        // Existing finite job bound; readiness stays owned by Service and Render.
        for (0..audio.runtime.streaming.release_profile.job_capacity) |_| {
            self.worker_pumps += 1;
            if (!try self.owner.workerOneV1()) break;
        }
    }
    fn pump(self: *Session) !void {
        try self.controlPump();
        try self.workerDrain();
        try self.controlPump();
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
        self.cleanup_mode = true;
        try self.owner.shutdown();
        // Bounded driver drain. Host destruction remains the authoritative
        // success condition; elapsed iterations never manufacture quiescence.
        for (0..128) |_| {
            try self.pump();
            const output = try self.backend.renderFrames(self.allocator, quantum * 2);
            self.allocator.free(output);
            report.cleanup_rendered_frames += quantum * 2;
            try self.pump();
            if (self.live_capture) |ticket| {
                const result = try self.owner.pollCaptureStateV1(ticket, self.snapshot_buffer.?);
                if (result != .pending) {
                    self.owner.acknowledgeCaptureV1(ticket) catch |err| switch (err) {
                        error.DrainPending => continue,
                        else => return err,
                    };
                    self.live_capture = null;
                }
            }
            if (self.live_restore) |ticket| {
                const result = try self.owner.pollRestoreStateV1(ticket);
                if (result != .pending) {
                    self.owner.acknowledgeRestoreV1(ticket) catch |err| switch (err) {
                        error.DrainPending => continue,
                        else => return err,
                    };
                    self.live_restore = null;
                }
            }
            const result = self.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            report.shutdown = .{ .sample_leases = result.sample_leases, .live_instances = result.live_instances };
            report.provider_counts = self.provider.counts;
            try self.provider.destroy();
            report.provider_destroyed = true;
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
    // Match the repository's source-reader admission: std.Io general open
    // has no NONBLOCK option, so a FIFO must be rejected via the opened handle.
    const file: std.Io.File = if (@import("builtin").os.tag == .windows)
        try dir.openFile(io, name, .{ .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false })
    else if (@hasField(std.posix.O, "NONBLOCK") and @hasField(std.posix.O, "NOFOLLOW")) blk: {
        var flags: std.posix.O = .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true };
        if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
        if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;
        break :blk .{ .handle = try std.posix.openat(dir.handle, name, flags, 0), .flags = .{ .nonblocking = true } };
    } else return error.UnsupportedSnapshotFilesystem;
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size > music.ResidentStateCodecV1.capacity) return error.InvalidSavedSnapshotFile;
    var reader = file.reader(io, &.{});
    const bytes = try reader.interface.allocRemaining(allocator, .limited(music.ResidentStateCodecV1.capacity));
    errdefer allocator.free(bytes);
    if (bytes.len != stat.size) return error.SavedSnapshotChanged;
    return bytes;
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
    for (session.events[0..session.event_count]) |row| {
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
    // The authoritative requested scope comes from real successful terminals,
    // not merely whichever schedule rows survived the bounded producer trace.
    for (session.receipts[0..session.receipt_count]) |receipt| {
        if (receipt.terminal == null or !std.mem.eql(u8, receipt.terminal.?, "executed")) continue;
        const phase = receipt.phase orelse continue;
        report.successful_terminal_phases += 1;
        var found = false;
        var paired = true;
        for (output[0..count]) |executed| {
            if (!std.mem.eql(u8, executed.kind, "executed") or executed.context != phase.context or executed.asset_generation != phase.asset_generation or executed.transport_epoch != phase.transport_epoch or executed.plan_id != phase.plan_id or executed.phase_id != phase.phase_id or executed.executed_frame != phase.effective_frame or !std.mem.eql(u8, executed.result, "success")) continue;
            found = true;
            var matched = false;
            for (output[0..count]) |planned| if (std.mem.eql(u8, planned.kind, "planned") and sameScheduleIdentity(planned, executed) and planned.planned_frame == phase.effective_frame) {
                matched = true;
                break;
            };
            paired = paired and matched;
        }
        report.terminal_phases_with_executed_events += @intFromBool(found);
        report.terminal_phases_with_paired_events += @intFromBool(found and paired);
    }
    report.schedule_coverage_complete = report.schedule_duplicate_identities == 0 and report.successful_terminal_phases != 0 and report.terminal_phases_with_paired_events == report.successful_terminal_phases and report.observed_executed_commands != 0 and report.planned_execution_pairs == report.observed_executed_commands and report.observed_planned_commands == report.observed_executed_commands;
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
            fact.failure = receipt.failure;
            if (action.operation == .cancel_restore) fact.post_terminal_frame = receipt.collected_render_frame;
            if (receipt.phase) |phase| {
                fact.post_terminal_frame = phase.effective_frame;
            }
            if (receipt.phase) |phase| if (phase.effective_frame < action.at_frame or phase.effective_frame > action.deadline_frame or !std.mem.eql(u8, phase.outcome, "executed")) return error.TerminalFrameMismatch;
        }
    };
    if (status.render_frame != action.deadline_frame or status.committed_state.value() != try music.hashName(action.expected.committed_state) or status.state != .playing or status.pending or !status.diagnostics_complete or status.trace_inputs_dropped != 0 or status.trace_schedule_dropped != 0 or status.trace_counter_exhausted or status.committed_segment.value() == 0 or status.rendering_segment != status.committed_segment or status.stream_fault_count != 0 or status.dropped_observations != 0) {
        // Preserve actual legacy completeness as a diagnostic; the explicit
        // health contract excludes only truthful unsupported replay/history.
        if (!status.diagnostics_complete) std.debug.print("stream_deadline_incomplete action={d} frame={d} state={s} committed_state={d} committed_segment={d} rendering_segment={d} transport_epoch={d} pending={} complete={} diagnostics_complete={} trace_inputs_dropped={d} trace_schedule_dropped={d} dropped_observations={d} stream_fault_count={d} replay_inputs={d} schedule_records={d}\n", .{ action.action_id, status.render_frame, @tagName(status.state), status.committed_state.value(), status.committed_segment.value(), status.rendering_segment.value(), status.transport_epoch, status.pending, status.complete, status.diagnostics_complete, status.trace_inputs_dropped, status.trace_schedule_dropped, status.dropped_observations, status.stream_fault_count, session.owner.replayInputs().len, session.owner.scheduleRecords().len });
        return error.DeadlineStateMismatch;
    }
    if (action.operation == .capture) {
        if (fact.capture_frame == null or fact.capture_frame.? < action.at_frame or fact.capture_frame.? > action.deadline_frame or fact.observed_terminal == null or !std.mem.eql(u8, fact.observed_terminal.?, "capture_ready")) return error.CaptureDeadlineMissed;
    } else if (action.operation == .cancel_restore) {
        if (fact.ticket == null or fact.ticket.?.request_id != action.expected.request_id or fact.accepted_count != 1 or fact.terminal_count != 1 or fact.observed_terminal == null or !std.mem.eql(u8, fact.observed_terminal.?, "rejected") or fact.failure == null or !std.mem.eql(u8, fact.failure.?, "cancelled") or fact.cancel_requested_render_frame == null or fact.drain_before_cancel == null or fact.drain_after_ack == null or fact.drain_after_ack.?.resident_state_transactions != 0 or fact.drain_after_ack.?.prepared_stream_windows != 4) return error.CancelExpectationMismatch;
    } else {
        if (fact.ticket == null or fact.ticket.?.request_id != action.expected.request_id or fact.accepted_count != 1 or fact.terminal_count != 1 or fact.observed_terminal == null or !std.mem.eql(u8, fact.observed_terminal.?, "executed")) return error.ReceiptExpectationMismatch;
    }
    fact.expected_conditions_passed = true;
}
fn runScript(session: *Session, io: std.Io, output: std.Io.Dir, bank: []const u8, pcm: []f32, report: *Report, facts: *[max_actions]ActionFact, snapshot_artifact: *?Artifact) !void {
    const load = try session.owner.loadBankWithSourcesV2(bank, session.provider.provider());
    var admitted = false;
    for (0..64) |_| {
        session.worker_pumps += 1;
        _ = try session.owner.workerOneV1();
        switch (try session.owner.pollLoad(load)) {
            .pending => {},
            .failed => |reason| {
                report.load_failure = @tagName(reason);
                try session.owner.acknowledgeLoad(load);
                return error.BankAdmissionFailed;
            },
            .ready => |value| {
                session.bank = value.bank;
                report.bank_content_sha256 = std.fmt.bytesToHex(value.content_hash, .lower);
                try session.owner.acknowledgeLoad(load);
                admitted = true;
                break;
            },
        }
    }
    if (!admitted) return error.StreamLoadDeadlineMissed;
    try session.pump();
    report.runtime_memory_after_load = try session.owner.memoryUsageV1();
    try session.observeMemory(report);
    const saved = try session.allocator.create(music.MusicResidentSnapshotV1);
    // Kept until close: an interrupted capture still owns this caller buffer.
    session.snapshot_buffer = saved;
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
            .capture => {
                fact.capture_ticket = try session.owner.captureStateV1(session.bank.?);
                session.live_capture = fact.capture_ticket;
            },
            .restore, .cancel_restore => {
                const artifact = snapshot_artifact.* orelse return error.MissingSavedSnapshot;
                const bytes = try readSaved(session.allocator, io, output, artifact.name);
                defer session.allocator.free(bytes);
                if (!std.mem.eql(u8, &digest(bytes), &artifact.sha256) or bytes.len != artifact.bytes) return error.SavedSnapshotChanged;
                restore_ticket = try session.owner.restoreStateV1(session.bank.?, bytes);
                session.live_restore = restore_ticket;
                fact.ticket = Ticket.from(restore_ticket.?);
                fact.snapshot_bytes = @intCast(bytes.len);
                fact.snapshot_sha256 = digest(bytes);
                if (action.operation == .cancel_restore) {
                    // Accept and open real request windows, before Worker fills.
                    try session.controlPump();
                    fact.drain_before_cancel = try session.owner.drainStatusV1();
                    if (fact.drain_before_cancel.?.resident_state_transactions != 1 or fact.drain_before_cancel.?.prepared_stream_windows <= 4) return error.RestorePreparationNotObserved;
                    fact.cancel_requested_render_frame = session.renderer.renderFrame();
                    try session.owner.cancelRestoreV1(restore_ticket.?);
                }
            },
        }
        try session.pump();
        try session.observeMemory(report);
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
                        const decoded = try session.allocator.create(music.ResidentStateCodecV1.Decoded);
                        defer session.allocator.destroy(decoded);
                        try music.ResidentStateCodecV1.decode(saved.slice(), decoded);
                        if (decoded.header.version != 1 or decoded.header.profile_version != 2 or decoded.header.entry_count != 0 or decoded.header.executed_prefix != 0) return error.WrongSnapshotProfile;
                        report.snapshot_header = .{ .value = decoded.header };
                        snapshot_artifact.* = try writeFresh(io, output, "stream-state.bin", saved.slice());
                        try session.owner.acknowledgeCaptureV1(ticket);
                        session.live_capture = null;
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
                        if (action.operation != .cancel_restore or reason != .cancelled) return error.RestoreFailed;
                        session.owner.acknowledgeRestoreV1(ticket) catch |err| switch (err) {
                            error.DrainPending => continue,
                            else => return err,
                        };
                        session.live_restore = null;
                        restore_ticket = null;
                        fact.drain_after_ack = try session.owner.drainStatusV1();
                        if (fact.drain_after_ack.?.resident_state_transactions != 0 or fact.drain_after_ack.?.prepared_stream_windows != 4) return error.RestoreOwnershipNotDrained;
                        break;
                    },
                    .installed => |value| {
                        fact.restore_phase = Phase.from(value);
                        if (action.operation == .cancel_restore) return error.CancelLostToExecution;
                        session.owner.acknowledgeRestoreV1(ticket) catch |err| switch (err) {
                            error.DrainPending => continue,
                            else => return err,
                        };
                        session.live_restore = null;
                        restore_ticket = null;
                        fact.drain_after_ack = try session.owner.drainStatusV1();
                        if (fact.drain_after_ack.?.resident_state_transactions != 0 or fact.drain_after_ack.?.prepared_stream_windows != 4) return error.RestoreOwnershipNotDrained;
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
        if (action.operation == .restore) {
            const capture_frame = (report.snapshot_header orelse return error.MissingSavedSnapshot).value.capture_frame;
            if (begin + quantum > action.deadline_frame or capture_frame + quantum > begin) return error.InvalidPcmComparison;
            const reference = pcm[@as(usize, @intCast(capture_frame)) * channels ..][0 .. quantum * channels];
            const actual = pcm[@as(usize, @intCast(begin)) * channels ..][0 .. quantum * channels];
            var max_error: f64 = 0;
            for (reference, actual) |expected, observed| max_error = @max(max_error, @abs(@as(f64, expected) - observed));
            report.restore_pcm = .{ .capture_frame = capture_frame, .restored_frame = begin, .max_abs_error = max_error, .passed = max_error <= 0.0001 };
            if (!report.restore_pcm.?.passed) return error.RestorePcmMismatch;
        }
    }
    try session.renderTo(pcm, report.expected.total_frames, &report.rendered_frames);
    try session.pump();
    report.final_state = StateFact.from(try session.owner.snapshotV1());
    const final = report.final_state.?;
    const last_index = report.expected.actions.len - 1;
    const last_action = report.expected.actions[last_index];
    const last_state = facts[last_index].deadline_state orelse return error.MissingFinalDeadlineState;
    const tail = pcm[@as(usize, last_action.deadline_frame) * channels .. @as(usize, report.expected.total_frames) * channels];
    report.tail_pcm = .{ .begin_frame = last_action.deadline_frame, .end_frame = report.expected.total_frames, .metrics = analyze(tail) };
    if (final.render_frame != report.expected.total_frames or !std.mem.eql(u8, final.state, "playing") or final.committed_state != try music.hashName(last_action.expected.committed_state) or final.committed_segment == 0 or final.committed_segment != last_state.committed_segment or final.rendering_segment != final.committed_segment or final.transport_epoch != last_state.transport_epoch or final.pending or !final.diagnostics_complete or final.trace_inputs_dropped != 0 or final.trace_schedule_dropped != 0 or final.trace_counter_exhausted or final.stream_fault_count != 0 or final.dropped_observations != 0) return error.FinalStateMismatch;
    const tail_metrics = report.tail_pcm.?.metrics;
    if (!tail_metrics.finite or tail_metrics.clipped_samples != 0 or (tail.len != 0 and !tail_metrics.non_silent)) return error.TailPcmQualityFailed;
    try session.observeMemory(report);
    report.final_validation_passed = true;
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
fn execute(init: std.process.Init, bank_path: []const u8, script_path: []const u8, output_path: []const u8, fail_open: ?usize) !bool {
    // A real, hard application allocation ceiling, sized for the authored
    // compressed bank copies, provider, Service rings/windows and bounded PCM.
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
    var artifacts: [5]Artifact = undefined;
    var artifact_count: usize = 0;
    artifacts[artifact_count] = try writeFresh(io, output, "input-script.json", script_bytes);
    artifact_count += 1;
    const pcm = try allocator.alloc(f32, @as(usize, parsed.value.total_frames) * channels);
    defer allocator.free(pcm);
    var facts: [max_actions]ActionFact = undefined;
    var schedule_facts: [max_schedule_facts]ScheduleFact = undefined;
    var snapshot_artifact: ?Artifact = null;
    const provider = try music.BankSourceProviderV2.create(allocator, bank, .{ .fail_open_call = fail_open });
    var provider_owned = false;
    errdefer if (!provider_owned) provider.destroy() catch {};
    report.provider_fail_open_call = fail_open;
    report.provider_stream_count = provider.stream_count;
    report.provider_retained_bytes = try provider.retainedBytes();
    if (provider.stream_count != 16) return error.ExpectedSixteenStreamedSources;
    const session = try Session.create(allocator, parsed.value.seed, provider);
    provider_owned = true;
    // If destruction fails, retain all live owner/host storage until process
    // exit. Do not label process exit as successful drain.
    defer if (!retain_storage) allocator.destroy(session);
    runScript(session, io, output, bank, pcm, &report, &facts, &snapshot_artifact) catch |err| {
        report.error_name = @errorName(err);
    };
    session.close(&report) catch |err| {
        report.cleanup_error = @errorName(err);
        retain_storage = true;
    };
    // Compress.finish requires its live history buffer. After a backing-write
    // failure std replaces that writer with .failing; do not call finish then.
    if (!session.trace_compressor_failed) session.trace_compressor.finish() catch |err| {
        if (session.trace_error == null) session.trace_error = @errorName(err);
    };
    if (report.error_name == null) report.error_name = session.trace_error;
    report.observed_schedule = collectSchedule(session, &schedule_facts, &report) catch |err| blk: {
        if (report.error_name == null) report.error_name = @errorName(err);
        break :blk &.{};
    };
    report.trace = session.trace_summary;
    report.trace.compressed_bytes = session.trace_writer.buffered().len;
    if (report.error_name == null and report.trace.input_records <= trace_slots) report.error_name = "InsufficientRealTraceCoverage";
    artifacts[artifact_count] = try writeFresh(io, output, "trace.jsonl.gz", session.trace_writer.buffered());
    artifact_count += 1;
    report.worker_pumps = session.worker_pumps;
    if (!report.provider_destroyed) report.provider_counts = provider.counts;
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
    report.stream_execution_passed = report.final_validation_passed and report.final_state != null and report.tail_pcm != null and report.error_name == null and report.cleanup_error == null and report.shutdown != null and report.shutdown.?.sample_leases == 0 and report.shutdown.?.live_instances == 0 and report.provider_destroyed and report.provider_counts.live == 0 and report.provider_counts.opened == report.provider_counts.closed and report.provider_counts.binds == report.provider_counts.unbound and report.rendered_frames == parsed.value.total_frames;
    report.all_requested_gates_verified = report.stream_execution_passed and report.schedule_coverage_complete;
    report.result = if (!report.stream_execution_passed) "failed" else if (report.all_requested_gates_verified) "passed" else "partial";
    const report_bytes = try boundedJson(allocator, report, max_report_bytes);
    defer allocator.free(report_bytes);
    artifacts[artifact_count] = try writeFresh(io, output, "report.json", report_bytes);
    artifact_count += 1;
    var total: usize = 0;
    for (artifacts[0..artifact_count]) |artifact| total += artifact.bytes;
    const manifest = try boundedJson(allocator, .{ .schema = "bugu.sme.stream-artifacts/v2", .stream_execution_passed = report.stream_execution_passed, .all_requested_gates_verified = report.all_requested_gates_verified, .result = report.result, .files = artifacts[0..artifact_count], .listed_bytes = total, .output_budget_bytes = max_output_bytes, .self_hash_excluded = true }, 8192);
    defer allocator.free(manifest);
    if (total + manifest.len > max_output_bytes) return error.OutputBudgetExceeded;
    _ = try writeFresh(io, output, "artifacts.json", manifest);
    return report.stream_execution_passed;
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
    var fail_open: ?usize = null;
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
        } else if (std.mem.eql(u8, arg, "--fail-provider-open") and fail_open == null) {
            fail_open = std.fmt.parseInt(usize, args.next() orelse "", 10) catch {
                invalid = true;
                break;
            };
            if (fail_open.? == 0 or fail_open.? > 16) {
                invalid = true;
                break;
            }
        } else {
            invalid = true;
            break;
        }
    }
    if (invalid or !offline or bank == null or script == null or output == null) {
        stderr.interface.writeAll("Usage: sme-stream-offline-demo --offline --bank <compiled.smebank> --script <stream-v1.json> --output-dir <new-directory> [--fail-provider-open <1..16>]\nStream-direct/offline intermediate only; no device or full TASK-020 claim.\n") catch {};
        stderr.interface.flush() catch {};
        std.process.exit(2);
    }
    const success = execute(init, bank.?, script.?, output.?, fail_open) catch |err| {
        stderr.interface.print("stream-offline: {s}; no successful run claimed.\n", .{@errorName(err)}) catch {};
        stderr.interface.flush() catch {};
        std.process.exit(1);
    };
    stderr.interface.print("stream-offline: {s}; inspect report.json and artifacts.json in the supplied output directory.\n", .{if (success) "stream actions/PCM/cleanup passed; inspect separate schedule-coverage gate" else "failed; partial observations retained"}) catch {};
    stderr.interface.flush() catch {};
    std.process.exit(if (success) 0 else 1);
}
