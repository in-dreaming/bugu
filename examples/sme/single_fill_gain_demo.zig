//! Standalone game-host integration: one public MusicRuntime, real file-backed
//! Opus Worker, accepted-only layer gain and independent SFX on the same mixer.
//! Usage: sme-single-fill-gain-demo <compiled.smebank> <new-output-directory>
//! This is diagnostic offline PCM, not a recording/replay or device claim.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const files = @import("rolling_record_files.zig");
const quantum = 64;
const channels = 2;
const span = 384000;
const ramp = 256;
const target_frames = 16384;
const max_frames = 900000;
const max_bank_bytes = 32 * 1024 * 1024;
const host_bytes = 256 * 1024 * 1024;
const max_requests = 16;
const trace_slots = 4096;
const parameter = music.MusicParameterId.fromName("scene-gain") catch unreachable;
const source_segment = music.SegmentId.fromName("explore-loop") catch unreachable;
const fill_segment = music.SegmentId.fromName("rolling-tension-fill") catch unreachable;
const target_segment = music.SegmentId.fromName("dialogue-loop") catch unreachable;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");

fn bindings() ![12]music.MusicLayerGainBindingV1 {
    var result: [12]music.MusicLayerGainBindingV1 = undefined;
    for ([_][]const u8{ "explore", "rolling-tension-fill", "dialogue" }, 0..) |prefix, group| {
        for ([_][]const u8{ "harmony", "bass", "motif", "percussion" }, 0..) |stem, layer| {
            var name: [80]u8 = undefined;
            result[group * 4 + layer] = .{
                .layer = try music.LayerId.fromName(try std.fmt.bufPrint(&name, "{s}-{s}-layer", .{ prefix, stem })),
                .parameter = parameter,
                .ramps = .{ .attack = .{ .frames = ramp }, .release = .{ .frames = ramp } },
                .output_policy = .reject,
            };
        }
    }
    return result;
}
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
const Request = struct {
    label: []const u8,
    ticket: Ticket,
    submitted_frame: u64,
    parameter_value: ?f32 = null,
    accepted_count: u32 = 0,
    terminal_count: u32 = 0,
    accepted_control_tick: ?u64 = null,
    accepted_render_frame: ?u64 = null,
    terminal: ?[]const u8 = null,
    failure: ?[]const u8 = null,
    phase: ?Phase = null,
    terminal_collected_frame: ?u64 = null,
    // Actual union retained for host decisions; JSON uses the fields above.
    actual: ?Terminal = null,
};
const RequestFact = struct {
    label: []const u8,
    ticket: Ticket,
    submitted_frame: u64,
    parameter_value: ?f32,
    accepted_count: u32,
    terminal_count: u32,
    accepted_control_tick: ?u64,
    accepted_render_frame: ?u64,
    terminal: ?[]const u8,
    failure: ?[]const u8,
    phase: ?Phase,
    terminal_collected_frame: ?u64,
    fn from(row: Request) RequestFact {
        return .{ .label = row.label, .ticket = row.ticket, .submitted_frame = row.submitted_frame, .parameter_value = row.parameter_value, .accepted_count = row.accepted_count, .terminal_count = row.terminal_count, .accepted_control_tick = row.accepted_control_tick, .accepted_render_frame = row.accepted_render_frame, .terminal = row.terminal, .failure = row.failure, .phase = row.phase, .terminal_collected_frame = row.terminal_collected_frame };
    }
};
const Stage = struct { name: []const u8, segment: u64, effective_frame: u64, observed_frame: u64, committed_state: u64, transition_pending: bool };
const Metrics = struct {
    frames: u64 = 0,
    peak: f32 = 0,
    right_peak: f32 = 0,
    left_minus_right_peak: f32 = 0,
    fn add(self: *Metrics, pcm: []const f32) !void {
        for (0..pcm.len / 2) |i| {
            const left = pcm[i * 2];
            const right = pcm[i * 2 + 1];
            if (!std.math.isFinite(left) or !std.math.isFinite(right)) return error.NonFinitePcm;
            self.peak = @max(self.peak, @max(@abs(left), @abs(right)));
            self.right_peak = @max(self.right_peak, @abs(right));
            self.left_minus_right_peak = @max(self.left_minus_right_peak, @abs(left - right));
        }
        self.frames += pcm.len / 2;
    }
};
const Report = struct {
    schema: []const u8 = "bugu.sme.single-fill-gain-demo/v1",
    result: []const u8 = "failed",
    error_name: ?[]const u8 = null,
    cleanup_error: ?[]const u8 = null,
    load_failure: ?[]const u8 = null,
    scope: []const u8 = "public_offline_host_composition_not_device_or_complete_recording",
    bank_sha256: [64]u8,
    bank_bytes: usize,
    bank_content_sha256: ?[64]u8 = null,
    sample_rate: u32 = 48000,
    quantum_frames: u32 = quantum,
    channels: u16 = channels,
    seed: u64 = 20,
    fill_mode: []const u8 = "rolling_high_watermark",
    streaming_reservation: []const u8 = "release_profile",
    gain_sampling: []const u8 = "accepted_only",
    gain_bindings: u32 = 12,
    gain_ramp_frames: u32 = ramp,
    entry_gain_semantics: []const u8 = "each_group_starts_at_authored_unity_until_its_explicit_parameter_request",
    original_source_cue_frames: u64 = span,
    fill_frames: u64 = span,
    target_observed_frames: u64 = 0,
    ring_capacity_frames: u32 = audio.runtime.streaming.release_profile.ring_frames,
    ring_high_watermark_frames: u32 = audio.runtime.streaming.release_profile.high_frames,
    ring_wrap_observation: []const u8 = "not_exposed_by_public_host_status_separate_internal_test_required",
    requests: []const RequestFact = &.{},
    phases: []const Phase = &.{},
    stages: []const Stage = &.{},
    schedule: []const music.trace.ScheduleRecord = &.{},
    layer_automation: []const music.trace.LayerAutomationEvent = &.{},
    transition_ticket_preserved_in_source_and_fill: bool = false,
    transition_prepared_drain: ?music.MusicRuntimeDrainStatusV1 = null,
    output: []const u8 = "output.wav",
    output_format: []const u8 = "ieee_float32_le_stereo_wav",
    output_frames: u64 = 0,
    output_sha256: ?[64]u8 = null,
    pcm: Metrics = .{},
    sfx_only: Metrics = .{},
    sfx_submitted_frame: ?u64 = null,
    sfx_stop_submitted_frame: ?u64 = null,
    sfx_stop_fade_frames: u32 = 64,
    sfx_samples: [8]f32 = .{ 0.08, 0.12, 0.08, 0, -0.08, -0.12, -0.08, 0 },
    sfx_gain: f32 = 1,
    sfx_pan: f32 = -1,
    sfx_lowpass_hz: f32 = 24000,
    sfx_only_start_frame: ?u64 = null,
    sfx_only_end_frame: ?u64 = null,
    sfx_active_voices_after_music_stop: usize = 0,
    sfx_sample_references_after_shutdown: u32 = 1,
    sfx_destroyable: bool = false,
    host_allocator_capacity_bytes: usize = host_bytes,
    host_allocator_consumed_bytes: usize = 0,
    duration_sized_pcm_memory: bool = false,
    host_pcm_buffer_bytes: usize = quantum * channels * @sizeOf(f32),
    runtime_memory_samples: u64 = 0,
    runtime_peak_observed_retained_bytes: u64 = 0,
    runtime_memory_at_load: ?music.MusicRuntimeMemoryUsageV1 = null,
    runtime_memory_during_fill: ?music.MusicRuntimeMemoryUsageV1 = null,
    provider_retained_bytes: u64 = 0,
    provider_validation_file_reads: u64 = 0,
    provider_file_reads: u64 = 0,
    provider_read_bytes: u64 = 0,
    provider_max_read_bytes: usize = 0,
    provider_wrong_role_calls: u64 = 0,
    provider_opened: u64 = 0,
    provider_closed: u64 = 0,
    provider_live_after_shutdown: u64 = 0,
    provider_binds: u64 = 0,
    provider_unbound: u64 = 0,
    worker_calls: u64 = 0,
    trace_inputs: u64 = 0,
    trace_schedule: u64 = 0,
    trace_inputs_dropped: u64 = 0,
    trace_schedule_dropped: u64 = 0,
    stream_fault_count: u64 = 0,
    stopped_music_drain: ?music.MusicRuntimeDrainStatusV1 = null,
    final_drain: ?music.MusicRuntimeDrainStatusV1 = null,
    shutdown_sample_leases: ?u64 = null,
    shutdown_live_instances: ?u64 = null,
    runtime_destroyed: bool = false,
    provider_destroyed: bool = false,
    cleanup_rendered_frames: u64 = 0,
};

const Wav = struct {
    io: std.Io,
    file: std.Io.File,
    frames: u64 = 0,
    fn append(self: *Wav, samples: []const f32) !void {
        if (samples.len != quantum * channels or self.frames + quantum > max_frames) return error.PcmBudget;
        var bytes: [quantum * channels * 4]u8 = undefined;
        for (samples, 0..) |sample, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], @bitCast(sample), .little);
        try self.file.writeStreamingAll(self.io, &bytes);
        self.frames += quantum;
    }
    fn finish(self: *Wav) !void {
        var header: [44]u8 = undefined;
        var writer = std.Io.Writer.fixed(&header);
        const data_bytes: u32 = @intCast(self.frames * channels * 4);
        try writer.writeAll("RIFF");
        try writer.writeInt(u32, data_bytes + 36, .little);
        try writer.writeAll("WAVEfmt ");
        try writer.writeInt(u32, 16, .little);
        try writer.writeInt(u16, 3, .little);
        try writer.writeInt(u16, channels, .little);
        try writer.writeInt(u32, 48000, .little);
        try writer.writeInt(u32, 48000 * channels * 4, .little);
        try writer.writeInt(u16, channels * 4, .little);
        try writer.writeInt(u16, 32, .little);
        try writer.writeAll("data");
        try writer.writeInt(u32, data_bytes, .little);
        var offset: usize = 0;
        for (0..44) |_| {
            if (offset == header.len) break;
            const count = try self.file.writePositional(self.io, &.{header[offset..]}, offset);
            if (count == 0 or count > header.len - offset) return error.InvalidWriteProgress;
            offset += count;
        }
        if (offset != header.len) return error.HeaderWriteBudget;
        try self.file.sync(self.io);
    }
};

const Session = struct {
    allocator: std.mem.Allocator,
    control: *audio.ControlRuntime,
    renderer: *audio.RuntimeRenderer,
    owner: *music.MusicRuntime,
    backend: audio.RuntimeOfflineBackend,
    provider: *files.FileProvider,
    bank: ?music.MusicBankRefV1 = null,
    load_ticket: ?music.MusicLoadTicketV1 = null,
    report: *Report,
    wav: *Wav,
    output: [quantum * channels]f32 = undefined,
    requests: [max_requests]Request = undefined,
    request_count: usize = 0,
    request_facts: [max_requests]RequestFact = undefined,
    phases: [64]Phase = undefined,
    phase_count: usize = 0,
    stages: [3]Stage = undefined,
    stage_count: usize = 0,
    schedule: [256]music.trace.ScheduleRecord = undefined,
    schedule_count: usize = 0,
    layer_automation: [64]music.trace.LayerAutomationEvent = undefined,
    layer_automation_count: usize = 0,
    trace_inputs: [trace_slots]music.trace.Input = undefined,
    trace_schedule: [trace_slots]music.trace.ScheduleEntry = undefined,
    sfx_pcm: [8]f32 = .{ 0.08, 0.12, 0.08, 0, -0.08, -0.12, -0.08, 0 },
    sfx_owner: audio.RuntimeSampleOwner = undefined,
    sfx_instance: ?audio.runtime.InstanceHandle = null,
    destroyed: bool = false,

    fn create(allocator: std.mem.Allocator, provider: *files.FileProvider, report: *Report, wav: *Wav) !*Session {
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        const control = try audio.ControlRuntime.create(allocator);
        errdefer allocator.destroy(control);
        const renderer = try allocator.create(audio.RuntimeRenderer);
        errdefer allocator.destroy(renderer);
        renderer.* = audio.RuntimeRenderer.init(control, 48000);
        const backend = try audio.RuntimeOfflineBackend.init(renderer, quantum, channels);
        const list = try bindings(); // createV1 copies this temporary slice.
        const owner = try music.MusicRuntime.createV1(allocator, control, renderer, .{
            .kind = .offline,
            .seed = 20,
            .quantum_frames = quantum,
            .control_driver = .integrated,
            .streaming_reservation = .release_profile,
            .streamed_fill_mode = .rolling_high_watermark,
            .layer_gain = .{ .bindings = &list, .parameter_sampling = .accepted_only },
        });
        self.* = .{ .allocator = allocator, .control = control, .renderer = renderer, .owner = owner, .backend = backend, .provider = provider, .report = report, .wav = wav };
        self.sfx_owner = try audio.RuntimeSampleOwner.init(&self.sfx_pcm);
        provider.runtime = owner;
        return self;
    }
    fn load(self: *Session, bytes: []const u8) !void {
        const ticket = try self.owner.loadBankWithSourcesV2(bytes, self.provider.provider());
        self.load_ticket = ticket;
        for (0..64) |_| {
            try self.worker();
            switch (try self.owner.pollLoad(ticket)) {
                .pending => {},
                .ready => |value| {
                    self.bank = value.bank;
                    self.report.bank_content_sha256 = std.fmt.bytesToHex(value.content_hash, .lower);
                    try self.owner.acknowledgeLoad(ticket);
                    self.load_ticket = null;
                    self.report.runtime_memory_at_load = try self.memory();
                    return;
                },
                .failed => |reason| {
                    self.report.load_failure = @tagName(reason);
                    try self.owner.acknowledgeLoad(ticket);
                    self.load_ticket = null;
                    return error.BankAdmissionFailed;
                },
            }
        }
        return error.BankLoadDeadline;
    }
    fn memory(self: *Session) !music.MusicRuntimeMemoryUsageV1 {
        const usage = try self.owner.memoryUsageV1();
        if (usage.worker_allocations_unobserved) return error.IncompleteMemoryObservation;
        self.report.runtime_memory_samples += 1;
        self.report.runtime_peak_observed_retained_bytes = @max(self.report.runtime_peak_observed_retained_bytes, usage.observedRetainedBytes());
        return usage;
    }
    fn worker(self: *Session) !void {
        for (0..audio.runtime.streaming.release_profile.job_capacity + 1) |_| {
            self.report.worker_calls += 1;
            if (!try self.owner.workerOneV1()) return;
        }
        return error.WorkerDrainBudget;
    }
    fn collect(self: *Session) !void {
        for (0..max_requests * 2 + 1) |_| {
            const receipt = (try self.owner.pollReceiptV1()) orelse break;
            const row = for (self.requests[0..self.request_count]) |*entry| {
                if (std.meta.eql(entry.ticket, receipt.ticket)) break entry;
            } else return error.UnexpectedReceiptTicket;
            switch (receipt.event) {
                .accepted => |accepted| {
                    row.accepted_count += 1;
                    if (row.accepted_count != 1 or row.terminal_count != 0) return error.DuplicateOrOutOfOrderAccepted;
                    row.accepted_control_tick = accepted.control_tick;
                    row.accepted_render_frame = accepted.render_frame;
                },
                .terminal => |terminal| {
                    row.terminal_count += 1;
                    if (row.accepted_count != 1 or row.terminal_count != 1) return error.DuplicateOrOutOfOrderTerminal;
                    row.actual = terminal;
                    row.terminal = @tagName(terminal);
                    row.terminal_collected_frame = self.renderer.renderFrame();
                    switch (terminal) {
                        .executed, .cancelled_before_entry => |phase| row.phase = Phase.from(phase),
                        .rejected => |failure| row.failure = @tagName(failure),
                        .unchanged => {},
                        .control_applied => return error.UnexpectedControlReceipt,
                    }
                },
            }
        } else return error.ReceiptDrainBudget;
        for (0..65) |_| {
            const phase = (try self.owner.pollPhaseReceiptV1()) orelse break;
            if (self.phase_count == self.phases.len) return error.PhaseBudget;
            self.phases[self.phase_count] = Phase.from(phase);
            self.phase_count += 1;
        } else return error.PhaseDrainBudget;
        const batch = try self.owner.copyAndDrainTraceV1(&self.trace_inputs, &self.trace_schedule);
        if (batch.input_begin != self.report.trace_inputs or batch.schedule_begin != self.report.trace_schedule) return error.TraceOrdinalMismatch;
        self.report.trace_inputs += batch.input_count;
        self.report.trace_schedule += batch.schedule_count;
        self.report.trace_inputs_dropped = batch.inputs_dropped;
        self.report.trace_schedule_dropped = batch.schedule_dropped;
        if (batch.inputs_dropped != 0 or batch.schedule_dropped != 0 or batch.counter_exhausted) return error.TraceLoss;
        for (self.trace_schedule[0..batch.schedule_count]) |entry| {
            if (entry == .layer_automation) {
                if (self.layer_automation_count == self.layer_automation.len) return error.LayerAutomationBudget;
                self.layer_automation[self.layer_automation_count] = entry.layer_automation;
                self.layer_automation_count += 1;
                continue;
            }
            if (entry != .event) continue;
            const event = entry.event;
            switch (event.kind) {
                .planned, .published, .executed, .rejected, .group, .layer, .cancel_effective => {
                    if (self.schedule_count == self.schedule.len) return error.ScheduleBudget;
                    self.schedule[self.schedule_count] = event;
                    self.schedule_count += 1;
                },
                else => {},
            }
        }
    }
    fn tick(self: *Session) !void {
        _ = try self.control.controlTickV1(audio.runtime.max_control_drain);
        try self.collect();
    }
    fn step(self: *Session) !void {
        if (self.renderer.renderFrame() + quantum > max_frames) return error.RenderBudget;
        try self.worker();
        try self.tick();
        const reads = self.provider.file_reads;
        try self.backend.adapter.renderChecked(&self.output, quantum);
        if (reads != self.provider.file_reads) return error.FileReadInsideRender;
        try self.report.pcm.add(&self.output);
        try self.wav.append(&self.output);
        try self.tick();
        const status = try self.owner.snapshotV1();
        self.report.stream_fault_count = status.stream_fault_count;
        if (status.stream_fault_count != 0 or status.degraded) return error.UnexpectedStreamFault;
        if (status.dropped_observations != 0) return error.ObservationLoss;
    }
    fn submit(self: *Session, label: []const u8, payload: music.MusicRequestPayload) !usize {
        if (self.request_count == max_requests) return error.RequestBudget;
        const ticket = try self.owner.submitV1(self.bank.?, payload);
        const index = self.request_count;
        self.requests[index] = .{ .label = label, .ticket = ticket, .submitted_frame = self.renderer.renderFrame(), .parameter_value = if (payload == .set_parameter) payload.set_parameter.value else null };
        self.request_count += 1;
        return index;
    }
    fn executed(self: *Session, index: usize) !Phase {
        const row = self.requests[index];
        if (row.accepted_count != 1 or row.terminal_count != 1) return error.MissingRequestTerminal;
        const terminal = row.actual orelse return error.MissingRequestTerminal;
        if (terminal != .executed) return error.UnexpectedRequestTerminal;
        return Phase.from(terminal.executed);
    }
    fn waitRequest(self: *Session, index: usize, budget: usize) !Phase {
        for (0..budget) |_| {
            if (self.requests[index].actual != null) return self.executed(index);
            try self.step();
        }
        return error.RequestDeadline;
    }
    fn renderTo(self: *Session, frame: u64) !void {
        const current = self.renderer.renderFrame();
        if (frame < current or frame > max_frames or (frame - current) % quantum != 0) return error.InvalidRenderTarget;
        const budget = (frame - current) / quantum;
        for (0..budget) |_| try self.step();
        if (self.renderer.renderFrame() != frame) return error.RenderTargetMismatch;
    }
    fn stage(self: *Session, name: []const u8, segment: music.SegmentId, effective_frame: u64) !void {
        const status = try self.owner.snapshotV1();
        if (status.rendering_segment != segment or status.state != .playing) return error.UnexpectedStage;
        if (self.stage_count == self.stages.len) return error.StageBudget;
        var witnessed = false;
        for (self.phases[0..self.phase_count]) |phase| witnessed = witnessed or (phase.effective_frame == effective_frame and std.mem.eql(u8, phase.outcome, "executed"));
        if (!witnessed) return error.MissingStagePhase;
        self.stages[self.stage_count] = .{ .name = name, .segment = segment.value(), .effective_frame = effective_frame, .observed_frame = status.render_frame, .committed_state = status.committed_state.value(), .transition_pending = status.pending };
        self.stage_count += 1;
        _ = try self.memory();
    }
    fn gain(self: *Session, label: []const u8, value: f32) !Phase {
        const index = try self.submit(label, .{ .set_parameter = .{ .parameter = parameter, .value = value } });
        const phase = try self.waitRequest(index, 128);
        try self.renderTo(self.renderer.renderFrame() + ramp + quantum);
        return phase;
    }
    fn waitPublishedTarget(self: *Session) !void {
        for (0..128) |_| {
            const status = try self.owner.snapshotV1();
            const d = try self.owner.drainStatusV1();
            // An actual pending plan plus all three independently owned layer
            // controller lifetimes distinguishes publication from cold prepare.
            // No recording-only event or private MusicRuntime field is needed.
            if (status.pending and status.rendering_segment == source_segment and d.pending_plans == 1 and d.layer_controller_lifetimes == 3 and d.in_flight_requests == 1) {
                self.report.transition_prepared_drain = d;
                return;
            }
            try self.step();
        }
        return error.TransitionPublicationDeadline;
    }
    fn run(self: *Session) !void {
        const start_index = try self.submit("start-source", .{ .set_state = .{ .state = try music.MusicStateId.fromName("explore") } });
        const start = try self.waitRequest(start_index, 128);
        try self.stage("source", source_segment, start.effective_frame);
        self.report.sfx_submitted_frame = self.renderer.renderFrame();
        self.sfx_instance = try self.control.submitNewPlay(&self.sfx_owner, .{ .bus = .sfx, .loop = true, .pan = -1, .gain = 1, .lowpass_hz = 24000, .reverb_send = 0 });
        try self.renderTo(start.effective_frame + 16384);
        const transition_index = try self.submit("transition-to-dialogue", .{ .set_state = .{ .state = try music.MusicStateId.fromName("dialogue") } });
        try self.waitPublishedTarget();
        _ = try self.gain("source-gain", 0.5);
        if (self.requests[transition_index].actual != null) return error.TransitionTerminatedInSource;
        const fill_frame = start.effective_frame + span;
        try self.renderTo(fill_frame + quantum);
        try self.stage("fill", fill_segment, fill_frame);
        if (self.requests[transition_index].actual != null) return error.TransitionTerminatedAtFillEntry;
        // Preserve a real authored-unity interval after entry. Parameter values
        // persist in Director, but gains are never inherited across group clocks.
        try self.renderTo(fill_frame + 1024);
        _ = try self.gain("fill-gain", 0.25);
        if (self.requests[transition_index].actual != null) return error.TransitionTerminatedDuringFillGain;
        self.report.transition_ticket_preserved_in_source_and_fill = true;
        self.report.runtime_memory_during_fill = try self.memory();
        const target_frame = fill_frame + span;
        try self.renderTo(target_frame + quantum);
        try self.stage("target", target_segment, target_frame);
        const transition = try self.executed(transition_index);
        if (transition.effective_frame != target_frame) return error.TargetEntryFrameMismatch;
        try self.renderTo(target_frame + 1024);
        _ = try self.gain("target-gain", 0.75);
        try self.renderTo(target_frame + target_frames);
        self.report.target_observed_frames = self.renderer.renderFrame() - target_frame;
        if (self.renderer.activeVoiceCount() != 5) return error.ExpectedFourStemsAndSfx;
        const stop = try self.submit("stop-music", .{ .stop = .emergency_ramp });
        _ = try self.waitRequest(stop, 128);
        var drained = false;
        for (0..128) |_| {
            try self.step();
            const d = try self.owner.drainStatusV1();
            if (d.active_music_groups + d.retired_music_groups + d.pending_plans + d.prepared_stream_windows + d.layer_controller_lifetimes + d.queued_requests + d.in_flight_requests == 0) {
                self.report.stopped_music_drain = d;
                drained = true;
                break;
            }
        }
        if (!drained) return error.MusicStopDrainDeadline;
        self.report.sfx_active_voices_after_music_stop = self.renderer.activeVoiceCount();
        if (self.report.sfx_active_voices_after_music_stop != 1) return error.SfxDidNotSurviveMusicStop;
        self.report.sfx_only_start_frame = self.renderer.renderFrame();
        for (0..1024 / quantum) |_| {
            try self.step();
            try self.report.sfx_only.add(&self.output);
        }
        self.report.sfx_only_end_frame = self.renderer.renderFrame();
        if (self.report.sfx_only.peak < 0.001 or self.report.sfx_only.right_peak > 0.000001) return error.InvalidSfxOnlyPcm;
        for (0..self.request_count) |i| _ = try self.executed(i);
        // Music stop leaves SFX alive; only this host-owned stop ends its loop.
        self.report.sfx_stop_submitted_frame = self.renderer.renderFrame();
        try self.control.submitStop(.{ .instance = self.sfx_instance.?, .fade_frames = 64 });
        for (0..16) |_| try self.step();
        if (self.renderer.activeVoiceCount() != 0) return error.SfxStopDeadline;
    }
    fn close(self: *Session) !void {
        if (self.destroyed) return error.AlreadyDestroyed;
        try self.owner.shutdown();
        // The SampleOwner and backing PCM remain at their final heap address
        // until the mixer has released every snapshot/render reference.
        self.sfx_owner.retire();
        for (0..256) |_| {
            try self.worker();
            _ = try self.control.controlTickV1(audio.runtime.max_control_drain);
            self.collect() catch |err| {
                if (self.report.error_name == null) self.report.error_name = @errorName(err);
            };
            if (self.load_ticket) |ticket| {
                const status = try self.owner.pollLoad(ticket);
                if (status != .pending) {
                    try self.owner.acknowledgeLoad(ticket);
                    self.load_ticket = null;
                }
            }
            try self.backend.adapter.renderChecked(&self.output, quantum);
            self.report.cleanup_rendered_frames += quantum;
            _ = try self.control.controlTickV1(audio.runtime.max_control_drain);
            self.collect() catch |err| {
                if (self.report.error_name == null) self.report.error_name = @errorName(err);
            };
            self.report.final_drain = try self.owner.drainStatusV1();
            const result = self.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            self.destroyed = true;
            self.report.runtime_destroyed = true;
            self.report.shutdown_sample_leases = result.sample_leases;
            self.report.shutdown_live_instances = result.live_instances;
            self.report.sfx_sample_references_after_shutdown = self.sfx_owner.referenceCount();
            self.report.sfx_destroyable = self.sfx_owner.canDestroy();
            self.provider.runtime = null;
            self.providerFacts();
            if (result.sample_leases != 0 or result.live_instances != 0 or !self.report.sfx_destroyable) return error.NonQuiescentShutdown;
            try self.provider.destroy();
            self.report.provider_destroyed = true;
            self.allocator.destroy(self.renderer);
            self.allocator.destroy(self.control);
            return;
        }
        return error.ShutdownDrainDeadline;
    }
    fn providerFacts(self: *Session) void {
        const p = self.provider;
        const counts = p.backing.counts;
        self.report.provider_validation_file_reads = p.validation_file_reads;
        self.report.provider_file_reads = p.file_reads;
        self.report.provider_read_bytes = p.read_bytes;
        self.report.provider_max_read_bytes = p.max_read_bytes;
        self.report.provider_wrong_role_calls = p.wrong_role_calls;
        self.report.provider_opened = counts.opened;
        self.report.provider_closed = counts.closed;
        self.report.provider_live_after_shutdown = counts.live;
        self.report.provider_binds = counts.binds;
        self.report.provider_unbound = counts.unbound;
    }
    fn facts(self: *Session) void {
        for (self.requests[0..self.request_count], 0..) |row, i| self.request_facts[i] = RequestFact.from(row);
        self.report.requests = self.request_facts[0..self.request_count];
        self.report.phases = self.phases[0..self.phase_count];
        self.report.stages = self.stages[0..self.stage_count];
        self.report.schedule = self.schedule[0..self.schedule_count];
        self.report.layer_automation = self.layer_automation[0..self.layer_automation_count];
    }
};

fn digest(bytes: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}
fn hashFile(io: std.Io, file: std.Io.File, expected: u64) ![64]u8 {
    if ((try file.stat(io)).size != expected) return error.OutputLengthMismatch;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var bytes: [4096]u8 = undefined;
    var offset: u64 = 0;
    for (0..max_frames * channels * 4 / 4096 + 2) |_| {
        if (offset == expected) {
            var result: [32]u8 = undefined;
            hash.final(&result);
            return std.fmt.bytesToHex(result, .lower);
        }
        const count = try file.readPositional(io, &.{bytes[0..@min(bytes.len, expected - offset)]}, offset);
        if (count == 0) return error.TruncatedOutput;
        hash.update(bytes[0..count]);
        offset += count;
    }
    return error.OutputHashBudget;
}
fn outputDirectory(io: std.Io, path: []const u8) !std.Io.Dir {
    if (path.len == 0 or path.len > 4096) return error.InvalidOutputPath;
    var components = std.fs.path.componentIterator(path);
    var parent = try std.Io.Dir.cwd().openDir(io, components.root() orelse ".", .{ .follow_symlinks = false });
    defer parent.close(io);
    var current = components.next() orelse return error.InvalidOutputPath;
    for (0..1024) |_| {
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
    return error.OutputPathBudget;
}
fn execute(init: std.process.Init, bank_path: []const u8, output_path: []const u8) !bool {
    const io = init.io;
    const backing = try init.gpa.alloc(u8, host_bytes);
    var retain_storage = false;
    defer if (!retain_storage) init.gpa.free(backing);
    var fixed = std.heap.FixedBufferAllocator.init(backing);
    const allocator = fixed.allocator();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, bank_path, allocator, .limited(max_bank_bytes));
    const bank_file = try std.Io.Dir.cwd().openFile(io, bank_path, .{});
    // On unsuccessful drain, retain the entire ownership graph until process
    // exit. Never close a provider's backing descriptor under a live callback.
    defer if (!retain_storage) bank_file.close(io);
    const directory = try outputDirectory(io, output_path);
    defer directory.close(io);
    const pcm_file = try directory.createFile(io, "output.wav", .{ .exclusive = true, .read = true });
    defer pcm_file.close(io);
    try pcm_file.writeStreamingAll(io, &([_]u8{0} ** 44));
    var wav: Wav = .{ .io = io, .file = pcm_file };
    const report = try allocator.create(Report);
    report.* = .{ .bank_sha256 = digest(bytes), .bank_bytes = bytes.len };
    const provider = try files.FileProvider.create(allocator, io, bytes, bank_file);
    report.provider_retained_bytes = try provider.retainedBytes();
    const session = Session.create(allocator, provider, report, &wav) catch |err| {
        try provider.destroy();
        return err;
    };
    session.load(bytes) catch |err| {
        report.error_name = @errorName(err);
    };
    if (report.error_name == null) session.run() catch |err| {
        report.error_name = @errorName(err);
    };
    session.close() catch |err| {
        report.cleanup_error = @errorName(err);
        retain_storage = true;
    };
    if (!report.provider_destroyed) session.providerFacts();
    session.facts();
    report.output_frames = wav.frames;
    wav.finish() catch |err| {
        if (report.error_name == null) report.error_name = @errorName(err);
    };
    report.output_sha256 = hashFile(io, pcm_file, 44 + wav.frames * channels * 4) catch |err| blk: {
        if (report.error_name == null) report.error_name = @errorName(err);
        break :blk null;
    };
    report.host_allocator_consumed_bytes = fixed.end_index;
    const ok = report.error_name == null and report.cleanup_error == null and report.runtime_destroyed and report.provider_destroyed and report.provider_wrong_role_calls == 0 and report.provider_file_reads > 0 and report.provider_live_after_shutdown == 0 and report.provider_opened == report.provider_closed and report.provider_binds == report.provider_unbound and report.sfx_destroyable;
    report.result = if (ok) "verified_public_host" else "failed";
    const report_file = try directory.createFile(io, "report.json", .{ .exclusive = true });
    defer report_file.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = report_file.writerStreaming(io, &buffer);
    try std.json.Stringify.value(report.*, .{ .whitespace = .indent_2, .emit_null_optional_fields = true }, &writer.interface);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
    try report_file.sync(io);
    if (!ok) std.debug.print("single-fill-gain demo failed: {s}; cleanup: {s}\n", .{ report.error_name orelse "verification", report.cleanup_error orelse "complete" });
    return ok;
}

pub fn main(init: std.process.Init) void {
    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch std.process.exit(2);
    defer args.deinit();
    _ = args.skip();
    const bank_path = args.next();
    const output_path = args.next();
    if (bank_path == null or output_path == null or args.next() != null) {
        std.debug.print("Usage: sme-single-fill-gain-demo <compiled.smebank> <new-output-directory>\n", .{});
        std.process.exit(2);
    }
    const ok = execute(init, bank_path.?, output_path.?) catch |err| {
        std.debug.print("single-fill-gain demo: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    if (!ok) std.process.exit(1);
}
