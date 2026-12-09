//! Versioned public rolling-fill example. Real authored CLI bank and provider.
//! Default full-span admission remains strict. No replay/capture qualification.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const max_bank_bytes = 32 * 1024 * 1024;
const max_script_bytes = 64 * 1024;
const max_frames = 2_880_000; // Sixty seconds at the explicit 48 kHz profile.
const max_memory_observations = 34;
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
const channels = 2;

const Mode = @FieldType(music.MusicRuntimeConfigV1, "streamed_fill_mode");
const Case = enum { normal, slow, undersupply, @"pause-resume" };
const Script = struct {
    schema: []const u8,
    sample_rate: u32,
    quantum_frames: u32,
    seed: u64,
    request_ids: struct { start: u64, transition: u64, pause: u64, @"resume": u64 },
    total_frames: u32,
    start_state: []const u8,
    target_state: []const u8,
    transition_at_frame: u32,
    start_deadline_frame: u32,
    fill_frames: u32,
    intervention_after_fill_frames: u32,
    pause_frames: u32,
    slow_worker_interval_quanta: u32,
    fault_deadline_frames: u32,
    fn validate(self: Script) !void {
        if (!std.mem.eql(u8, self.schema, "bugu.sme.rolling-fill-script/v1") or self.sample_rate != 48000 or self.quantum_frames != quantum or self.seed != 20) return error.UnsupportedScriptProfile;
        if (self.total_frames != 1_310_720 or self.start_deadline_frame != 8192 or self.transition_at_frame != 65536 or self.fill_frames != 384000 or self.intervention_after_fill_frames != 16384 or self.pause_frames != 8192 or self.slow_worker_interval_quanta != 4 or self.fault_deadline_frames != 32768) return error.UnsupportedScriptTimeline;
        if (self.request_ids.start != 1 or self.request_ids.transition != 2 or self.request_ids.pause != 3 or self.request_ids.@"resume" != 4) return error.UnsupportedRequestIds;
        if (!std.mem.eql(u8, self.start_state, "explore") or !std.mem.eql(u8, self.target_state, "dialogue")) return error.UnsupportedScriptState;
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
    stream_fault: @FieldType(music.MusicRuntimeStatusV1, "stream_fault") = null,
    stream_fault_details_dropped: u64,
    source_switch_count: u64,
    degraded: bool,
    fn from(value: music.MusicRuntimeStatusV1) StateFact {
        return .{ .render_frame = value.render_frame, .state = @tagName(value.state), .committed_state = value.committed_state.value(), .committed_segment = value.committed_segment.value(), .rendering_segment = value.rendering_segment.value(), .transport_epoch = value.transport_epoch, .pending = value.pending, .observation_complete = value.complete, .diagnostics_complete = value.diagnostics_complete, .replay_unsupported = value.replay_unsupported, .trace_inputs_dropped = value.trace_inputs_dropped, .trace_schedule_dropped = value.trace_schedule_dropped, .trace_counter_exhausted = value.trace_counter_exhausted, .dropped_observations = value.dropped_observations, .stream_fault_count = value.stream_fault_count, .stream_fault = value.stream_fault, .stream_fault_details_dropped = value.stream_fault_details_dropped, .source_switch_count = value.source_switch_count, .degraded = value.degraded };
    }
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
const SegmentFact = struct { segment: u64, observed_frame: u64, effective_frame: u64, phase: Phase, end_frame: u64 = 0, metrics: Metrics = .{} };
const PauseFact = struct { submitted_frame: u64, settled_frame: u64, hold_end_frame: u64, pause_ticket: Ticket, resume_ticket: ?Ticket = null, paused_state: StateFact, held_state: ?StateFact = null, held_pcm: ?Metrics = null };
const Report = struct {
    schema: []const u8 = "bugu.sme.rolling-fill-report/v1",
    scope: []const u8 = "authored_four_stem_rolling_fill_offline",
    result: []const u8 = "failed",
    scenario_verified: bool = false,
    healthy_playback: bool = false,
    selected_fill_mode: []const u8,
    case: []const u8,
    supply_model: []const u8 = "deterministic_offline_worker_cadence_not_disk_latency",
    control_driver: []const u8 = "integrated",
    streaming_reservation: []const u8 = "release_profile",
    expected: Script,
    bank_bytes: usize,
    bank_sha256: [64]u8,
    bank_content_sha256: ?[64]u8 = null,
    script_sha256: [64]u8,
    full_task020_complete: bool = false,
    full_streaming: bool = false,
    full_save_restore: bool = false,
    full_replay: bool = false,
    device_verified: bool = false,
    error_name: ?[]const u8 = null,
    cleanup_error: ?[]const u8 = null,
    load_failure: ?[]const u8 = null,
    rendered_frames: u64 = 0,
    cleanup_rendered_frames: u64 = 0,
    provider_fail_open_call: ?usize = null,
    provider_stream_count: usize = 0,
    provider_retained_bytes: u64 = 0,
    provider_counts: @FieldType(music.BankSourceProviderV2, "counts") = .{},
    provider_destroyed: bool = false,
    worker_pumps: u64 = 0,
    worker_service_rounds: u64 = 0,
    worker_skipped_quanta: u64 = 0,
    undersupply_begin_frame: ?u64 = null,
    fault_observed_frame: ?u64 = null,
    observed_stream_underruns: u64 = 0,
    fault_state: ?StateFact = null,
    pause: ?PauseFact = null,
    start_ticket: ?Ticket = null,
    transition_ticket: ?Ticket = null,
    final_state: ?StateFact = null,
    final_drain: ?music.MusicRuntimeDrainStatusV1 = null,
    max_prepared_stream_windows: u32 = 0,
    shutdown: ?struct { sample_leases: u64, live_instances: u64 } = null,
    metrics: Metrics = .{},
    pcm_float32le_sha256: ?[64]u8 = null,
    tail_pcm: ?struct { begin_frame: u64, end_frame: u64, metrics: Metrics } = null,
    observed_segments: []const SegmentFact = &.{},
    observed_receipts: []const Receipt = &.{},
    observed_phases: []const Phase = &.{},
    observed_schedule: []const ScheduleFact = &.{},
    trace: TraceSummary = .{},
    schedule_coverage_complete: bool = false,
    schedule_coverage: []const u8 = "no_events",
    observed_planned_commands: usize = 0,
    observed_executed_commands: usize = 0,
    executed_command_frame_mismatches: usize = 0,
    schedule_duplicate_identities: usize = 0,
    successful_terminal_phases: usize = 0,
    terminal_phases_with_executed_events: usize = 0,
    terminal_phases_with_paired_events: usize = 0,
    planned_execution_pairs: usize = 0,
    schedule_frame_mismatches: usize = 0,
    host_allocator_reservation_bytes: usize = host_allocator_bytes,
    host_allocator_consumed_at_report_bytes: usize = 0,
    caller_pcm_capacity_bytes: usize = 0,
    runtime_memory_after_load: ?music.MusicRuntimeMemoryUsageV1 = null,
    runtime_memory_observations: []const MemoryObservation = &.{},
    runtime_peak_observed_retained_bytes: u64 = 0,
    limits: struct { bank_bytes: usize = max_bank_bytes, script_bytes: usize = max_script_bytes, rendered_frames: usize = max_frames, receipts: usize = max_receipts, schedule_facts: usize = max_schedule_facts, report_bytes: usize = max_report_bytes, output_bundle_bytes: usize = max_output_bytes, prefix_frames: u32 = 6144, ring_frames: u32 = 8192, source_windows: u32 = 48, service_admission_bytes: u64 = 192 * 1024 * 1024 } = .{},
    artifacts: []const Artifact = &.{},
    gaps: []const []const u8 = &.{ "full_TASK020_acceptance", "device_and_physical_glitches", "complete_stream_replay_and_capture", "slow_disk_network_latency", "fade_overlap_nonzero_entry_and_tail_expansion", "eight_hour_stress" },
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
    memory_observations: [max_memory_observations]MemoryObservation = undefined,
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
    phases: [max_receipts]Phase = undefined,
    phase_count: usize = 0,
    fn create(allocator: std.mem.Allocator, seed: u64, provider: *music.BankSourceProviderV2, mode: Mode) !*Session {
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
        self.owner = try music.MusicRuntime.createV1(allocator, control, renderer, .{ .kind = .offline, .seed = seed, .quantum_frames = quantum, .control_driver = .integrated, .snapshot_profile = .stream_direct_v1, .streaming_reservation = .release_profile, .streamed_fill_mode = mode });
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
        // Keep the separate genuine phase channel, including intermediate fills.
        while (try self.owner.pollPhaseReceiptV1()) |phase| {
            if (self.phase_count == self.phases.len) return error.PhaseBudget;
            self.phases[self.phase_count] = Phase.from(phase);
            self.phase_count += 1;
        }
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
fn requireTerminal(session: *Session, ticket: Ticket, expected: []const u8, failure: ?[]const u8) !void {
    var accepted: usize = 0;
    var terminal: usize = 0;
    for (session.receipts[0..session.receipt_count]) |row| {
        if (row.ticket.context != ticket.context or row.ticket.request_id != ticket.request_id) continue;
        if (std.mem.eql(u8, row.event, "accepted")) accepted += 1 else {
            terminal += 1;
            if (row.terminal == null or !std.mem.eql(u8, row.terminal.?, expected)) return error.UnexpectedTerminal;
            if (failure) |reason| {
                if (row.failure == null or !std.mem.eql(u8, row.failure.?, reason)) return error.UnexpectedFailure;
            } else if (row.failure != null) return error.UnexpectedFailure;
        }
    }
    if (accepted != 1 or terminal != 1) return error.ReceiptConservation;
}
fn executedPhase(session: *Session, ticket: Ticket) !Phase {
    try requireTerminal(session, ticket, "executed", null);
    for (session.receipts[0..session.receipt_count]) |row| {
        if (row.ticket.context == ticket.context and row.ticket.request_id == ticket.request_id and row.phase != null and row.terminal != null and std.mem.eql(u8, row.terminal.?, "executed")) return row.phase.?;
    }
    return error.MissingExecutedPhase;
}
fn samePlan(a: Phase, b: Phase) bool {
    return a.context == b.context and a.asset_generation == b.asset_generation and a.transport_epoch == b.transport_epoch and a.plan_id == b.plan_id and a.plan_epoch == b.plan_epoch;
}
fn cancelledFillSuffix(session: *Session, original: Phase, earliest: u64, latest: u64) bool {
    if (original.phase_id != 1 or !std.mem.eql(u8, original.outcome, "executed")) return false;
    var suffix: [2]bool = .{ false, false };
    for (session.phases[0..session.phase_count]) |phase| {
        if (!samePlan(phase, original) or phase.phase_id == original.phase_id) continue;
        if (phase.phase_id < 2 or phase.phase_id > 3 or !std.mem.eql(u8, phase.outcome, "cancelled") or phase.effective_frame < earliest or phase.effective_frame > latest) return false;
        const index: usize = @intCast(phase.phase_id - 2);
        if (suffix[index]) return false;
        suffix[index] = true;
    }
    return suffix[0] and suffix[1];
}
fn continuityExpected(session: *Session, report: *const Report, segments: []const SegmentFact, pause_ticket: ?Ticket, submitted: u64, observed: u64) !bool {
    if (!std.mem.eql(u8, report.case, "pause-resume") or pause_ticket == null or segments.len < 2) return false;
    const ticket = pause_ticket.?;
    var accepted: usize = 0;
    for (session.receipts[0..session.receipt_count]) |row| {
        if (row.ticket.context == ticket.context and row.ticket.request_id == ticket.request_id and std.mem.eql(u8, row.event, "accepted") and row.accepted_render_frame == submitted) accepted += 1;
    }
    if (accepted != 1 or !cancelledFillSuffix(session, segments[1].phase, submitted, observed)) return false;
    try requireTerminal(session, report.transition_ticket orelse return false, "rejected", "cancelled");
    return true;
}
fn healthyStatus(status: music.MusicRuntimeStatusV1, expected_fault: bool, expected_continuity: bool) !void {
    // Public streaming continuity and underrun recovery conservatively mark the
    // recorder incomplete. Preserve that fact, and never excuse trace loss.
    const continuity = expected_continuity and !status.complete and !status.diagnostics_complete and status.stream_fault_count == 0 and status.stream_fault == null and status.source_switch_count == 0 and !status.degraded;
    if ((!status.diagnostics_complete and !(expected_fault and status.stream_fault_count == 1) and !continuity) or status.trace_inputs_dropped != 0 or status.trace_schedule_dropped != 0 or status.trace_counter_exhausted or status.dropped_observations != 0 or status.stream_fault_details_dropped != 0) return error.IncompleteDiagnostics;
}
fn observe(session: *Session, report: *Report, segments: *[8]SegmentFact, count: *usize, pause_ticket: ?Ticket, pause_submitted: u64) !music.MusicRuntimeStatusV1 {
    const status = try session.owner.snapshotV1();
    const continuity = !status.diagnostics_complete and try continuityExpected(session, report, segments[0..count.*], pause_ticket, pause_submitted, status.render_frame);
    try healthyStatus(status, std.mem.eql(u8, report.case, "undersupply"), continuity);
    const drain = try session.owner.drainStatusV1();
    report.max_prepared_stream_windows = @max(report.max_prepared_stream_windows, drain.prepared_stream_windows);
    if (drain.prepared_stream_windows > 48) return error.WindowBudget;
    if (status.rendering_segment.value() != 0 and (count.* == 0 or segments[count.* - 1].segment != status.rendering_segment.value())) {
        if (count.* == segments.len) return error.SegmentBudget;
        var actual: ?Phase = null;
        for (session.phases[0..session.phase_count]) |phase| {
            if (std.mem.eql(u8, phase.outcome, "executed") and phase.effective_frame <= status.render_frame and status.render_frame - phase.effective_frame <= quantum) actual = phase;
        }
        const phase = actual orelse return error.MissingSegmentPhase;
        segments[count.*] = .{ .segment = status.rendering_segment.value(), .observed_frame = status.render_frame, .effective_frame = phase.effective_frame, .phase = phase };
        if (count.* != 0) segments[count.* - 1].end_frame = phase.effective_frame;
        count.* += 1;
        report.observed_segments = segments[0..count.*];
        try session.observeMemory(report);
    }
    report.observed_stream_underruns = status.stream_fault_count;
    if (status.stream_fault_count != 0 and report.fault_state == null) {
        report.fault_state = StateFact.from(status);
        report.fault_observed_frame = status.render_frame;
        try session.observeMemory(report);
    }
    return status;
}
fn renderQuantum(session: *Session, pcm: []f32, report: *Report, service_worker: bool) !void {
    const before = session.renderer.renderFrame();
    if (before != report.rendered_frames) return error.UnexpectedRenderFrontier;
    const output = try session.backend.renderFrames(session.allocator, quantum);
    defer session.allocator.free(output);
    @memcpy(pcm[@as(usize, @intCast(before)) * channels ..][0..output.len], output);
    report.rendered_frames += quantum;
    if (session.renderer.renderFrame() != report.rendered_frames) return error.UnexpectedRenderAhead;
    try session.controlPump();
    if (service_worker) {
        report.worker_service_rounds += 1;
        try session.workerDrain();
        try session.controlPump();
    } else report.worker_skipped_quanta += 1;
}
fn runScript(session: *Session, bank: []const u8, pcm: []f32, report: *Report, segments: *[8]SegmentFact, case: Case) !void {
    const script = report.expected;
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
    report.start_ticket = Ticket.from(try session.owner.start(session.bank.?, try music.MusicStateId.fromName(script.start_state)));
    if (report.start_ticket.?.request_id != script.request_ids.start) return error.UnexpectedRequestId;
    try session.pump();
    var segment_count: usize = 0;
    var pause_requested = false;
    var pause_ticket: ?Ticket = null;
    var pause_submitted_frame: u64 = 0;
    var first_fill_entry: ?u64 = null;
    while (report.rendered_frames < script.total_frames) {
        const frame = report.rendered_frames;
        if (frame == script.start_deadline_frame) {
            try requireTerminal(session, report.start_ticket.?, "executed", null);
            const state = try session.owner.snapshotV1();
            if (state.committed_state.value() != try music.hashName(script.start_state) or state.state != .playing) return error.StartDeadline;
        }
        if (frame == script.transition_at_frame) {
            report.transition_ticket = Ticket.from(try session.owner.submitV1(session.bank.?, .{ .set_state = .{ .state = try music.MusicStateId.fromName(script.target_state) } }));
            if (report.transition_ticket.?.request_id != script.request_ids.transition) return error.UnexpectedRequestId;
            try session.pump();
        }
        if (first_fill_entry) |entry| {
            if (frame >= entry + script.intervention_after_fill_frames) {
                if (case == .undersupply and report.undersupply_begin_frame == null) report.undersupply_begin_frame = frame;
                if (case == .@"pause-resume" and !pause_requested) {
                    pause_requested = true;
                    pause_submitted_frame = frame;
                    pause_ticket = Ticket.from(try session.owner.submitV1(session.bank.?, .pause));
                    if (pause_ticket.?.request_id != script.request_ids.pause) return error.UnexpectedRequestId;
                    try session.pump();
                }
            }
        }
        if (report.pause) |*pause| {
            if (frame == pause.hold_end_frame and pause.resume_ticket == null) {
                const state = try session.owner.snapshotV1();
                pause.held_state = StateFact.from(state);
                pause.held_pcm = analyze(pcm[@as(usize, @intCast(pause.settled_frame)) * channels .. @as(usize, @intCast(frame)) * channels]);
                if (state.state != .paused or !state.pending or state.rendering_segment.value() != pause.paused_state.rendering_segment or pause.held_pcm.?.peak != 0) return error.PauseDidNotHold;
                // Public pending includes the retained fill continuation. It
                // is not an unfinished pause request or a reason to deadlock.
                const held_drain = try session.owner.drainStatusV1();
                if (held_drain.queued_requests != 0 or held_drain.in_flight_requests != 0 or held_drain.pending_plans != 1) return error.PauseRequestNotSettled;
                pause.resume_ticket = Ticket.from(try session.owner.submitV1(session.bank.?, .@"resume"));
                if (pause.resume_ticket.?.request_id != script.request_ids.@"resume") return error.UnexpectedRequestId;
                try session.pump();
            }
        }
        var service = true;
        if (case == .slow) service = (frame / quantum + 1) % script.slow_worker_interval_quanta == 0;
        if (report.undersupply_begin_frame != null and report.fault_state == null) service = false;
        try renderQuantum(session, pcm, report, service);
        const status = try observe(session, report, segments, &segment_count, pause_ticket, pause_submitted_frame);
        if (status.rendering_segment.value() == try music.hashName("rolling-tension-fill") and first_fill_entry == null) first_fill_entry = segments[segment_count - 1].effective_frame;
        if (pause_requested and report.pause == null and status.state == .paused) {
            try requireTerminal(session, pause_ticket.?, "executed", null);
            if (!status.pending) return error.MissingPausedFillContinuation;
            report.pause = .{ .submitted_frame = pause_submitted_frame, .settled_frame = report.rendered_frames, .hold_end_frame = report.rendered_frames + script.pause_frames, .pause_ticket = pause_ticket.?, .paused_state = StateFact.from(status) };
            try session.observeMemory(report);
        }
        if (case != .undersupply and status.stream_fault_count != 0) return error.UnexpectedStreamUnderrun;
        if (report.undersupply_begin_frame) |begin| {
            if (report.fault_state == null and report.rendered_frames >= begin + script.fault_deadline_frames) return error.MissingRealUnderrun;
        }
    }
    if (segment_count != 0) segments[segment_count - 1].end_frame = if (report.fault_state) |fault| (fault.stream_fault orelse return error.MissingFaultDetails).boundary_frame else report.rendered_frames;
    for (segments[0..segment_count]) |*segment| segment.metrics = analyze(pcm[@as(usize, @intCast(segment.effective_frame)) * channels .. @as(usize, @intCast(segment.end_frame)) * channels]);
    report.final_state = StateFact.from(try session.owner.snapshotV1());
    report.final_drain = try session.owner.drainStatusV1();
    try session.observeMemory(report);
    const final = report.final_state.?;
    const tail_begin = report.rendered_frames - 8192;
    report.tail_pcm = .{ .begin_frame = tail_begin, .end_frame = report.rendered_frames, .metrics = analyze(pcm[@as(usize, @intCast(tail_begin)) * channels .. @as(usize, @intCast(report.rendered_frames)) * channels]) };
    if (final.pending or final.render_frame != script.total_frames or report.transition_ticket == null or first_fill_entry == null) return error.FinalStateMismatch;
    try requireTerminal(session, report.start_ticket.?, "executed", null);
    if (case == .undersupply) {
        try requireTerminal(session, report.transition_ticket.?, "rejected", "cancelled");
        const fault = report.fault_state orelse return error.MissingRealUnderrun;
        if (report.observed_stream_underruns != 1 or fault.stream_fault == null or fault.stream_fault.?.segment.value() != try music.hashName("rolling-tension-fill") or fault.stream_fault.?.boundary_frame <= first_fill_entry.? + 8192 or fault.stream_fault.?.boundary_frame >= first_fill_entry.? + script.fill_frames or segment_count != 2 or final.committed_state != try music.hashName(script.start_state) or report.tail_pcm.?.metrics.peak != 0 or report.final_drain.?.prepared_stream_windows != 0) return error.FaultTerminationMismatch;
    } else {
        if (case == .@"pause-resume") {
            const pause = report.pause orelse return error.MissingPause;
            try requireTerminal(session, report.transition_ticket.?, "rejected", "cancelled");
            try requireTerminal(session, pause.pause_ticket, "executed", null);
            try requireTerminal(session, pause.resume_ticket orelse return error.MissingResume, "executed", null);
            if (pause.held_pcm == null or pause.held_state == null or pause.held_state.?.transport_epoch != pause.paused_state.transport_epoch or final.transport_epoch <= pause.paused_state.transport_epoch) return error.ResumeEpochMismatch;
            const paused_phase = try executedPhase(session, pause.pause_ticket);
            const resumed_phase = try executedPhase(session, pause.resume_ticket.?);
            if (resumed_phase.effective_frame <= paused_phase.effective_frame or segments[1].end_frame != segments[1].effective_frame + script.fill_frames + resumed_phase.effective_frame - paused_phase.effective_frame) return error.ResumeCursorMismatch;
            const original = segments[1].phase;
            if (!cancelledFillSuffix(session, original, pause.submitted_frame, paused_phase.effective_frame)) return error.MissingCancelledFillSuffix;
            for ([_]StateFact{ pause.paused_state, pause.held_state.?, final }) |state| {
                if (state.diagnostics_complete or state.observation_complete or state.stream_fault_count != 0 or state.stream_fault != null or state.source_switch_count != 0 or state.degraded) return error.ContinuityDiagnosticsMismatch;
            }
            for (session.phases[0..session.phase_count]) |phase| {
                if (phase.context == original.context and phase.asset_generation == original.asset_generation and phase.transport_epoch == original.transport_epoch and phase.plan_id == original.plan_id and phase.plan_epoch == original.plan_epoch and std.mem.eql(u8, phase.outcome, "executed") and phase.effective_frame > paused_phase.effective_frame) return error.StaleFuturePhaseExecuted;
            }
        } else try requireTerminal(session, report.transition_ticket.?, "executed", null);
        if (segment_count != 4 or final.state.len == 0 or !std.mem.eql(u8, final.state, "playing") or final.committed_state != try music.hashName(script.target_state) or final.rendering_segment != try music.hashName("dialogue-loop") or report.observed_stream_underruns != 0 or report.final_drain.?.prepared_stream_windows != 4 or !report.tail_pcm.?.metrics.non_silent) return error.FinalTargetMismatch;
        for (segments[0..segment_count], 0..) |segment, index| {
            const name = ([_][]const u8{ "explore-loop", "rolling-tension-fill", "rolling-combat-fill", "dialogue-loop" })[index];
            if (segment.segment != try music.hashName(name) or !segment.metrics.non_silent or !segment.metrics.finite or segment.metrics.clipped_samples != 0) return error.SegmentPcmMismatch;
            if (index < 3 and (case != .@"pause-resume" or index != 1) and segment.end_frame - segment.effective_frame != script.fill_frames) return error.FillDurationMismatch;
            if (case == .@"pause-resume" and index == 1 and segment.end_frame - segment.effective_frame < script.fill_frames + script.pause_frames) return error.MissingPauseExtension;
        }
    }
}
fn execute(init: std.process.Init, bank_path: []const u8, script_path: []const u8, output_path: []const u8, mode: Mode, case: Case, fail_open: ?usize) !bool {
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
    var output = try createOutputDir(io, output_path);
    defer output.close(io);
    var report: Report = .{ .selected_fill_mode = @tagName(mode), .case = @tagName(case), .expected = parsed.value, .bank_bytes = bank.len, .bank_sha256 = digest(bank), .script_sha256 = digest(script_bytes) };
    var artifacts: [4]Artifact = undefined;
    var artifact_count: usize = 0;
    artifacts[artifact_count] = try writeFresh(io, output, "input-script.json", script_bytes);
    artifact_count += 1;
    const pcm = try allocator.alloc(f32, @as(usize, parsed.value.total_frames) * channels);
    defer allocator.free(pcm);
    var segments: [8]SegmentFact = undefined;
    var schedule_facts: [max_schedule_facts]ScheduleFact = undefined;
    const provider = try music.BankSourceProviderV2.create(allocator, bank, .{ .fail_open_call = fail_open });
    var provider_owned = false;
    errdefer if (!provider_owned) provider.destroy() catch {};
    report.provider_fail_open_call = fail_open;
    report.provider_stream_count = provider.stream_count;
    report.provider_retained_bytes = try provider.retainedBytes();
    if (provider.stream_count != 16) return error.ExpectedSixteenStreamedSources;
    const session = try Session.create(allocator, parsed.value.seed, provider, mode);
    provider_owned = true;
    defer if (!retain_storage) allocator.destroy(session);
    runScript(session, bank, pcm, &report, &segments, case) catch |err| {
        report.error_name = @errorName(err);
    };
    session.close(&report) catch |err| {
        report.cleanup_error = @errorName(err);
        retain_storage = true;
    };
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
    artifacts[artifact_count] = try writeFresh(io, output, "trace.jsonl.gz", session.trace_writer.buffered());
    artifact_count += 1;
    report.worker_pumps = session.worker_pumps;
    if (!report.provider_destroyed) report.provider_counts = provider.counts;
    report.observed_receipts = session.receipts[0..session.receipt_count];
    report.observed_phases = session.phases[0..session.phase_count];
    const rendered_pcm = pcm[0 .. @as(usize, @intCast(report.rendered_frames)) * channels];
    measure(rendered_pcm, &report);
    if (report.rendered_frames != 0 and (!report.metrics.finite or !report.metrics.non_silent or report.metrics.clipped_samples != 0)) {
        if (report.error_name == null) report.error_name = "PcmQualityFailed";
    }
    if ((report.schedule_duplicate_identities != 0 or report.schedule_frame_mismatches != 0 or report.executed_command_frame_mismatches != 0) and report.error_name == null) report.error_name = "ScheduleFactMismatch";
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
    report.scenario_verified = report.error_name == null and report.cleanup_error == null and report.final_state != null and report.shutdown != null and report.shutdown.?.sample_leases == 0 and report.shutdown.?.live_instances == 0 and report.provider_destroyed and report.provider_counts.live == 0 and report.provider_counts.opened == report.provider_counts.closed and report.provider_counts.binds == report.provider_counts.unbound and report.rendered_frames == parsed.value.total_frames;
    report.healthy_playback = report.scenario_verified and report.observed_stream_underruns == 0;
    report.result = if (report.scenario_verified) (if (report.healthy_playback) "verified_healthy" else "verified_fault_termination") else if (mode == .full_span and report.load_failure != null and std.mem.eql(u8, report.load_failure.?, "unsupported_capability") and report.cleanup_error == null and report.provider_destroyed and report.rendered_frames == 0) "strict_refusal" else "failed";
    const report_bytes = try boundedJson(allocator, report, max_report_bytes);
    defer allocator.free(report_bytes);
    artifacts[artifact_count] = try writeFresh(io, output, "report.json", report_bytes);
    artifact_count += 1;
    var total: usize = 0;
    for (artifacts[0..artifact_count]) |artifact| total += artifact.bytes;
    const manifest = try boundedJson(allocator, .{ .schema = "bugu.sme.rolling-fill-artifacts/v1", .scenario_verified = report.scenario_verified, .healthy_playback = report.healthy_playback, .result = report.result, .files = artifacts[0..artifact_count], .listed_bytes = total, .output_budget_bytes = max_output_bytes, .self_hash_excluded = true }, 8192);
    defer allocator.free(manifest);
    if (total + manifest.len > max_output_bytes) return error.OutputBudgetExceeded;
    _ = try writeFresh(io, output, "artifacts.json", manifest);
    return report.scenario_verified;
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
    var mode: Mode = .full_span;
    var mode_seen = false;
    var case: ?Case = null;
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
        } else if (std.mem.eql(u8, arg, "--fill-mode") and !mode_seen) {
            mode_seen = true;
            const value = args.next() orelse {
                invalid = true;
                break;
            };
            if (std.mem.eql(u8, value, "rolling_high_watermark")) mode = .rolling_high_watermark else if (!std.mem.eql(u8, value, "full_span")) {
                invalid = true;
                break;
            }
        } else if (std.mem.eql(u8, arg, "--case") and case == null) {
            const value = args.next() orelse {
                invalid = true;
                break;
            };
            case = std.meta.stringToEnum(Case, value) orelse {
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
    if (invalid or !offline or bank == null or script == null or output == null or case == null) {
        stderr.interface.writeAll("Usage: sme-rolling-fill-demo --offline --bank <compiled.smebank> --script <rolling-fill-v1.json> --case normal|slow|undersupply|pause-resume --output-dir <new-directory> [--fill-mode full_span|rolling_high_watermark] [--fail-provider-open <1..16>]\nDefault full_span remains strict. Slow means Worker cadence, not disk timing.\n") catch {};
        stderr.interface.flush() catch {};
        std.process.exit(2);
    }
    const passed = execute(init, bank.?, script.?, output.?, mode, case.?, fail_open) catch |err| {
        stderr.interface.print("rolling-fill: {s}; no verified scenario claimed.\n", .{@errorName(err)}) catch {};
        stderr.interface.flush() catch {};
        std.process.exit(1);
    };
    stderr.interface.print("rolling-fill: {s}; inspect selected mode, observed faults and coverage in report.json.\n", .{if (passed) "scenario verified" else "failed or refused"}) catch {};
    stderr.interface.flush() catch {};
    std.process.exit(if (passed) 0 else 1);
}
