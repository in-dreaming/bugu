//! Explicit offline profile-4 recording of the real authored rolling-fill bank.
//! Serialized Control/Render, one background publisher, fixed quantum PCM, and
//! fresh-owner replay through a private disk-backed immutable source capability.
//! Offline disk pacing is deliberate. This is not device callback qualification.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const trace = music.trace;
const public = music.PublicReplayV1;
const replay = music.PublicChunkReplayV1;
const recording = trace.chunk_recording;
const proof = trace.chunk_pcm_proof;
const save = music.ResidentStateCodecV1;
const publisher = @import("sme-author-chunk-recording-async-export");
const files = @import("sme-rolling-record-files");
const quantum = 256;
const channels = 2;
const max_bank_bytes = 32 * 1024 * 1024;
const max_script_bytes = 64 * 1024;
const host_allocator_bytes = 256 * 1024 * 1024;
const runtime_memory_limit = 128 * 1024 * 1024;
const max_records = 100_000;
const max_container_bytes = 64 * 1024 * 1024;
const max_audio_frames = 2_880_000;
const selected_profile: public.Profile = .stream_fill_state_serial_v1;
const Mode = @FieldType(music.MusicRuntimeConfigV1, "streamed_fill_mode");
const Case = enum { normal, slow, @"pause-restore", undersupply, @"write-failure", @"proof-failure" };
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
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
const Receipt = struct { request_id: u64, event: []const u8, terminal: ?[]const u8 = null, failure: ?[]const u8 = null, effective_frame: ?u64 = null };
const Phase = struct { plan_id: u64, phase_id: u64, outcome: []const u8, effective_frame: u64 };
const PublicationReport = struct {
    published: bool = false,
    accepted: bool = false,
    accepted_matches_published: bool = false,
    container: []const u8 = "recording/recording.smechn",
    scope: []const u8 = "fresh_directory_no_replace",
    bytes: u64 = 0,
    total_inputs: u64 = 0,
    total_schedule: u64 = 0,
    total_frames: u64 = 0,
    sha256: ?[64]u8 = null,
    recording_id: ?[64]u8 = null,
    terminal_hash: ?[64]u8 = null,
    file_sync_completed: bool = false,
    failure: ?[]const u8 = null,
    write_error: ?[]const u8 = null,
    cleanup_error: ?[]const u8 = null,
    confirmed_file_bytes: u64 = 0,
    steps_used: u64 = 0,
    payload_cleanup: []const u8 = "not_needed",
    container_retained: bool = false,
};
const ProofReport = struct {
    persisted: bool = false,
    reopened: bool = false,
    path: []const u8 = "recording/original.pcmproof",
    error_name: ?[]const u8 = null,
    proof_sha256: ?[64]u8 = null,
    audio_frames: u64 = 0,
    render_calls: u64 = 0,
    pcm_digest: ?[64]u8 = null,
};
const ReplayReport = struct {
    attempted: bool = false,
    completed: bool = false,
    error_name: ?[]const u8 = null,
    evidence: ?[]const u8 = null,
    inputs: u64 = 0,
    schedule: u64 = 0,
    operations: u64 = 0,
    audio_frames: u64 = 0,
    render_calls: u64 = 0,
    original_pcm_match: bool = false,
    source_read_calls: u64 = 0,
    source_read_bytes: u64 = 0,
    elapsed_ns: i96 = 0,
    source_model: []const u8 = "private_unlinked_disk_snapshot_readonly_capability",
    source_limits: replay.Source.Limits = sourceLimits(),
};
const PauseReport = struct {
    requested: bool = false,
    settled: bool = false,
    held_silent: bool = false,
    captured: bool = false,
    stopped_drained: bool = false,
    restored_paused: bool = false,
    resumed: bool = false,
    capture_frame: u64 = 0,
    capture_cursor: u64 = 0,
    capture_occurrence: ?u8 = null,
    snapshot_bytes: usize = 0,
    snapshot_sha256: ?[64]u8 = null,
};
const Report = struct {
    schema: []const u8 = "bugu.sme.rolling-record-report/v1",
    result: []const u8 = "failed",
    scenario_verified: bool = false,
    profile: []const u8 = @tagName(selected_profile),
    case: []const u8,
    selected_fill_mode: []const u8,
    supply_model: []const u8 = "deterministic_offline_worker_cadence_not_disk_latency",
    offline_writer_pacing: bool = true,
    device_verified: bool = false,
    callback_concurrency_claimed: bool = false,
    expected: Script,
    bank_sha256: [64]u8,
    script_sha256: [64]u8,
    error_name: ?[]const u8 = null,
    cleanup_error: ?[]const u8 = null,
    load_failure: ?[]const u8 = null,
    rendered_frames: u64 = 0,
    script_rendered_frames: u64 = 0,
    audible_samples: u64 = 0,
    finite_pcm: bool = true,
    peak: f32 = 0,
    stream_fault_count: u64 = 0,
    fault_boundary_frame: ?u64 = null,
    fault_segment: ?u64 = null,
    undersupply_begin_frame: ?u64 = null,
    final_committed_state: u64 = 0,
    target_entry_frame: ?u64 = null,
    fill_entries: []const u64 = &.{},
    receipts: []const Receipt = &.{},
    phases: []const Phase = &.{},
    pause: PauseReport = .{},
    publication: PublicationReport = .{},
    original_pcm: ProofReport = .{},
    replay: ReplayReport = .{},
    recorder_failed: bool = false,
    writer_fault_injected: bool = false,
    proof_fault_injected: bool = false,
    replay_only: bool = false,
    source_publication_trust: []const u8 = "joined_current_process_publisher",
    source_report_claims_checked: bool = false,
    source_artifact_hashes_matched: bool = false,
    source_report_sha256: ?[64]u8 = null,
    writer_fault_confirmed_physical_bytes: u64 = 0,
    producer_handed_off: bool = false,
    writer_joined: bool = false,
    producer_drained: bool = false,
    original_destroyed: bool = false,
    replay_destroyed: bool = false,
    provider_destroyed: bool = false,
    provider_file_reads: u64 = 0,
    replay_provider_file_reads: u64 = 0,
    provider_wrong_role_calls: u64 = 0,
    provider_live_after_destroy: usize = 0,
    provider_opened: usize = 0,
    provider_closed: usize = 0,
    provider_binds: usize = 0,
    provider_unbound: usize = 0,
    runtime_peak_observed_retained_bytes: u64 = 0,
    runtime_memory_limit_bytes: usize = runtime_memory_limit,
    runtime_memory_observations: u64 = 0,
    runtime_worker_allocations_unobserved: bool = false,
    host_allocator_capacity_bytes: usize = host_allocator_bytes,
    host_allocator_consumed_bytes: usize = 0,
    caller_pcm_capacity_bytes: usize = quantum * channels * @sizeOf(f32),
    recording_storage_bytes: usize = @sizeOf(recording.Storage),
    recording_scratch_bytes: usize = @sizeOf(recording.Scratch),
    snapshot_capacity_bytes: usize = @sizeOf(public.SnapshotResources),
    replay_resources_bytes: usize = @sizeOf(ReplayBuffers),
    file_copy_scratch_bytes: usize = 4096,
    duration_sized_pcm_or_container_memory: bool = false,
    memory_scope: []const u8 = "fixed_application_allocations_excludes_os_page_cache_thread_stack_and_allocator_metadata",
};
fn sourceLimits() replay.Source.Limits {
    // Independent passes can rescan. These finite caps allow at most 8 complete
    // 64 MiB source scans per pass plus bounded short reads and parser calls.
    return .{ .container = .{ .max_total_inputs = max_records, .max_total_schedule = max_records, .max_frames = max_records, .max_total_bytes = max_container_bytes }, .max_read_calls = 8 * max_container_bytes / 4096, .max_parser_calls = 16 * max_records, .max_record_visits = 8 * max_records, .max_operation_records = replay.maximum_operation_burst, .max_operations = max_records, .max_rendered_frames = max_audio_frames };
}
const ReplayBuffers = struct {
    session: replay.Session = .{},
    storage: recording.Storage = .{},
    export_scratch: recording.Scratch = undefined,
    io: [4][4096]u8 = undefined,
    payload: [5][trace.chunks.max_payload_bytes]u8 = undefined,
    operation: [replay.maximum_operation_burst]trace.Input = undefined,
    pcm: [quantum * channels]f32 = undefined,
    snapshots: public.SnapshotResources = .{},
    decoded: save.Decoded = undefined,
    fn resources(self: *ReplayBuffers) replay.Resources {
        return .{ .preflight = .{ .io = &self.io[0], .payload = &self.payload[0] }, .groups = .{ .io = &self.io[1], .payload = &self.payload[1] }, .schedule = .{ .io = &self.io[2], .payload = &self.payload[2] }, .visibility = .{ .io = &self.io[3], .payload = &self.payload[3] }, .operation = &self.operation, .pcm = &self.pcm, .storage = &self.storage, .export_scratch = &self.export_scratch, .actual_payload = &self.payload[4] };
    }
};
const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    control: *audio.ControlRuntime,
    renderer: *audio.RuntimeRenderer,
    owner: *music.MusicRuntime,
    provider: *files.FileProvider,
    bank: ?music.MusicBankRefV1 = null,
    recording_active: bool = false,
    owner_destroyed: bool = false,
    writer: ?*publisher.Session = null,
    identity: ?publisher.Identity = null,
    storage: ?*recording.Storage = null,
    capture: ?*proof.Capture = null,
    report: *Report,
    output: [quantum * channels]f32 = undefined,
    receipts: [64]Receipt = undefined,
    receipt_count: usize = 0,
    phases: [64]Phase = undefined,
    phase_count: usize = 0,
    fills: [8]u64 = undefined,
    fill_count: usize = 0,
    previous_fill_cursor: ?u64 = null,
    previous_fill_segment: ?u64 = null,
    capture_ticket: ?save.TicketV1 = null,
    restore_ticket: ?Ticket = null,
    snapshots: *public.SnapshotResources,
    decoded: *save.Decoded,

    fn create(allocator: std.mem.Allocator, io: std.Io, provider: *files.FileProvider, mode: Mode, report: *Report) !*Runtime {
        const self = try allocator.create(Runtime);
        const snapshots = try allocator.create(public.SnapshotResources);
        snapshots.* = .{};
        const decoded = try allocator.create(save.Decoded);
        const control = try audio.ControlRuntime.create(allocator);
        errdefer allocator.destroy(control);
        const renderer = try allocator.create(audio.RuntimeRenderer);
        errdefer allocator.destroy(renderer);
        renderer.* = audio.RuntimeRenderer.init(control, 48000);
        const owner = try music.MusicRuntime.createV1(allocator, control, renderer, .{ .kind = .offline, .seed = report.expected.seed, .quantum_frames = quantum, .control_driver = .integrated, .snapshot_profile = .stream_fill_v1, .streaming_reservation = .release_profile, .streamed_fill_mode = mode });
        self.* = .{ .allocator = allocator, .io = io, .control = control, .renderer = renderer, .owner = owner, .provider = provider, .report = report, .snapshots = snapshots, .decoded = decoded };
        provider.runtime = owner;
        return self;
    }
    fn load(self: *Runtime, bank: []const u8) !void {
        const ticket = try self.owner.loadBankWithSourcesV2(bank, self.provider.provider());
        for (0..64) |_| {
            _ = try self.owner.workerOneV1();
            switch (try self.owner.pollLoad(ticket)) {
                .pending => {},
                .ready => |value| {
                    self.bank = value.bank;
                    try self.owner.acknowledgeLoad(ticket);
                    try self.memory();
                    return;
                },
                .failed => |reason| {
                    self.report.load_failure = @tagName(reason);
                    try self.owner.acknowledgeLoad(ticket);
                    return error.BankAdmissionFailed;
                },
            }
        }
        return error.BankLoadDeadline;
    }
    fn memory(self: *Runtime) !void {
        const memory_usage = try self.owner.memoryUsageV1();
        self.report.runtime_memory_observations += 1;
        self.report.runtime_worker_allocations_unobserved = self.report.runtime_worker_allocations_unobserved or memory_usage.worker_allocations_unobserved;
        self.report.runtime_peak_observed_retained_bytes = @max(self.report.runtime_peak_observed_retained_bytes, memory_usage.observedRetainedBytes());
        if (memory_usage.worker_allocations_unobserved or memory_usage.observedRetainedBytes() > runtime_memory_limit) return error.RuntimeMemoryBound;
    }
    fn accept(self: *Runtime, comptime T: type, invocation: public.Invocation(T)) !T {
        return switch (invocation) {
            .not_started => |err| err,
            .started => |actual| blk: {
                // Never discard an already-executed result or repeat an engine
                // operation merely because its recording evidence failed.
                if (actual.recording_status.reason != .none or actual.recording_status.export_failed) self.report.recorder_failed = true;
                break :blk try actual.engine_result;
            },
        };
    }
    fn pace(self: *Runtime) !void {
        const writer = self.writer orelse return;
        const identity = self.identity orelse return;
        const status = try writer.producerService(identity);
        if (status.reason != .none) {
            self.report.recorder_failed = true;
            return;
        }
        if (status.state == .active) _ = self.storage.?.flush();
        // Only the offline host waits, between engine operations. The writer
        // alone owns exporter, scratch and file; no producer frees writer cells.
        for (0..20_000) |_| {
            const current = try writer.producerService(identity);
            if (current.reason != .none) {
                self.report.recorder_failed = true;
                return;
            }
            var pending = false;
            for (&self.storage.?.cells) |*cell| pending = pending or cell.state.load(.acquire) != .free;
            if (!pending) return;
            try std.Io.sleep(self.io, .fromMicroseconds(50), .awake);
        }
        return error.OfflineWriterPacingLimit;
    }
    fn collect(self: *Runtime) !void {
        while (try self.owner.pollReceiptV1()) |value| {
            if (self.receipt_count == self.receipts.len) return error.ReceiptBudget;
            var row: Receipt = .{ .request_id = value.ticket.request_id, .event = @tagName(value.event) };
            if (value.event == .terminal) {
                row.terminal = @tagName(value.event.terminal);
                switch (value.event.terminal) {
                    .executed, .cancelled_before_entry => |phase| row.effective_frame = phase.effective_frame,
                    .rejected => |failure| row.failure = @tagName(failure),
                    .unchanged => {},
                    .control_applied => return error.UnexpectedControlReceipt,
                }
            }
            self.receipts[self.receipt_count] = row;
            self.receipt_count += 1;
        }
        while (try self.owner.pollPhaseReceiptV1()) |phase| {
            if (self.phase_count == self.phases.len) return error.PhaseBudget;
            self.phases[self.phase_count] = .{ .plan_id = phase.token.plan_id.value(), .phase_id = phase.token.phase_id.value(), .outcome = @tagName(phase.outcome), .effective_frame = phase.effective_frame };
            self.phase_count += 1;
        }
    }
    fn terminal(self: *Runtime, ticket: Ticket, expected: []const u8) !void {
        return self.terminalId(ticket.request_id, expected);
    }
    fn terminalId(self: *Runtime, request_id: u64, expected: []const u8) !void {
        var accepted: usize = 0;
        var terminals: usize = 0;
        for (self.receipts[0..self.receipt_count]) |row| if (row.request_id == request_id) {
            if (std.mem.eql(u8, row.event, "accepted")) accepted += 1 else {
                terminals += 1;
                if (row.terminal == null or !std.mem.eql(u8, row.terminal.?, expected)) return error.UnexpectedRequestTerminal;
            }
        };
        if (accepted != 1 or terminals != 1) return error.MissingRequestTerminal;
    }
    fn worker(self: *Runtime) !void {
        for (0..audio.runtime.streaming.release_profile.job_capacity + 1) |_| if (!try self.owner.workerOneV1()) return;
        return error.WorkerDrainLimit;
    }
    fn tick(self: *Runtime) !void {
        if (self.recording_active) _ = try self.accept(usize, self.owner.recordChunkControlTickV1(audio.runtime.max_control_drain)) else _ = try self.control.controlTickV1(audio.runtime.max_control_drain);
        try self.collect();
        if (self.recording_active) try self.pace();
    }
    fn render(self: *Runtime) !void {
        const before_reads = self.provider.file_reads;
        if (self.recording_active) {
            const observation = try self.accept(public.RenderObservation, self.owner.recordChunkRenderV1(&self.output, quantum));
            if (!observation.completed) return error.IncompleteRender;
            if (!self.report.recorder_failed) if (self.capture) |capture| try capture.appendSuccessfulRender(observation, &self.output);
        } else self.renderer.render(&self.output, quantum, channels);
        if (before_reads != self.provider.file_reads) return error.FileReadInsideRender;
        self.report.rendered_frames = self.renderer.renderFrame();
        for (self.output) |sample| {
            if (!std.math.isFinite(sample)) self.report.finite_pcm = false;
            self.report.peak = @max(self.report.peak, @abs(sample));
            if (@abs(sample) > 0.001) self.report.audible_samples += 1;
        }
        if (self.recording_active) try self.pace();
    }
    fn step(self: *Runtime, service: bool) !void {
        if (service) try self.worker();
        try self.tick();
        try self.render();
        try self.tick();
    }
    fn drained(self: *Runtime) !bool {
        const d = try self.owner.drainStatusV1();
        return d.prepared_stream_windows + d.live_instances + d.active_music_groups + d.retired_music_groups + d.pending_plans + d.resident_state_transactions + d.queued_requests + d.in_flight_requests + d.source_continuity_descriptors == 0;
    }
    fn stop(self: *Runtime) !void {
        if ((try self.owner.snapshotV1()).stream_fault_count != 0) {
            // A real underrun already owns stop/cancellation and retirement.
            // Ingress correctly rejects another stop while state is stopping.
            // Drive that existing obligation, preserving its real receipts.
            for (0..128) |_| {
                try self.step(true);
                const status = try self.owner.snapshotV1();
                if (status.state == .ready and !status.stream_fault_group_retirement_pending and try self.drained()) {
                    try self.terminalId(self.report.expected.request_ids.start, "executed");
                    try self.terminalId(self.report.expected.request_ids.transition, "rejected");
                    for (self.receipts[0..self.receipt_count]) |row| if (row.request_id == self.report.expected.request_ids.transition and row.terminal != null) {
                        if (row.failure == null or !std.mem.eql(u8, row.failure.?, "cancelled")) return error.UnexpectedFaultCancellation;
                    };
                    try self.memory();
                    return;
                }
            }
            return error.FaultOwnedDrainLimit;
        }
        const ticket = try self.owner.submitV1(self.bank.?, .{ .stop = .emergency_ramp });
        try self.tick();
        for (0..128) |_| {
            try self.step(true);
            if (try self.drained()) {
                try self.terminal(ticket, "executed");
                try self.memory();
                return;
            }
        }
        return error.StopDrainLimit;
    }
    fn settleStateTickets(self: *Runtime) !void {
        if (self.capture_ticket == null and self.restore_ticket == null) return;
        // Failure cleanup first makes the evidence permanently failed. Real
        // terminal outcomes remain authoritative, including a completed install.
        self.owner.failRecordingV1();
        self.report.recorder_failed = true;
        if (self.capture_ticket) |ticket| try self.owner.cancelCaptureV1(ticket);
        if (self.restore_ticket) |ticket| try self.owner.cancelRestoreV1(ticket);
        for (0..128) |_| {
            try self.step(true);
            if (self.capture_ticket) |ticket| {
                const result = try self.owner.pollCaptureStateV1(ticket, &self.snapshots.snapshot);
                if (result != .pending) {
                    self.owner.acknowledgeCaptureV1(ticket) catch |err| switch (err) {
                        error.DrainPending => continue,
                        else => return err,
                    };
                    self.capture_ticket = null;
                }
            }
            if (self.restore_ticket) |ticket| {
                const result = try self.owner.pollRestoreStateV1(ticket);
                if (result != .pending) {
                    self.owner.acknowledgeRestoreV1(ticket) catch |err| switch (err) {
                        error.DrainPending => continue,
                        else => return err,
                    };
                    self.restore_ticket = null;
                }
            }
            if (self.capture_ticket == null and self.restore_ticket == null) return;
        }
        return error.StateTicketDrainLimit;
    }
    fn close(self: *Runtime, replay_owner: bool) !void {
        if (self.owner_destroyed) return error.OwnerAlreadyDestroyed;
        try self.owner.shutdown();
        var output: [quantum * channels]f32 = undefined;
        for (0..256) |_| {
            try self.worker();
            _ = try self.control.controlTickV1(audio.runtime.max_control_drain);
            while (try self.owner.pollReceiptV1() != null) {}
            while (try self.owner.pollPhaseReceiptV1() != null) {}
            self.renderer.render(&output, quantum, channels);
            _ = try self.control.controlTickV1(audio.runtime.max_control_drain);
            const result = self.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            // destroyQuiescent consumed the owner even if a later independent
            // provider cleanup/check fails. No unwind may dereference it again.
            self.owner_destroyed = true;
            if (replay_owner) self.report.replay_destroyed = true else self.report.original_destroyed = true;
            if (result.sample_leases != 0 or result.live_instances != 0) return error.NonQuiescentDestruction;
            const counts = self.provider.backing.counts;
            if (replay_owner) {
                self.report.replay_provider_file_reads = self.provider.file_reads;
                self.report.replay_destroyed = true;
            } else {
                self.report.provider_file_reads = self.provider.file_reads;
                self.report.original_destroyed = true;
                self.report.provider_live_after_destroy = counts.live;
                self.report.provider_opened = counts.opened;
                self.report.provider_closed = counts.closed;
                self.report.provider_binds = counts.binds;
                self.report.provider_unbound = counts.unbound;
            }
            self.report.provider_wrong_role_calls += self.provider.wrong_role_calls;
            self.provider.runtime = null;
            try self.provider.destroy();
            if (!replay_owner) self.report.provider_destroyed = true;
            self.allocator.destroy(self.renderer);
            self.allocator.destroy(self.control);
            return;
        }
        return error.RuntimeDestroyLimit;
    }
};
fn observeRoute(runtime: *Runtime) !void {
    const status = try runtime.owner.snapshotV1();
    runtime.report.stream_fault_count = status.stream_fault_count;
    if (status.stream_fault) |fault| {
        runtime.report.fault_boundary_frame = fault.boundary_frame;
        runtime.report.fault_segment = fault.segment.value();
    }
    runtime.report.final_committed_state = status.committed_state.value();
    if (runtime.owner.active_group) |group| {
        const physical = try runtime.control.musicVoiceObservation(group);
        if (status.rendering_segment.value() == try music.hashName("rolling-tension-fill") or status.rendering_segment.value() == try music.hashName("rolling-combat-fill")) {
            if (runtime.previous_fill_segment != status.rendering_segment.value() or runtime.previous_fill_cursor == null or physical.cursor < runtime.previous_fill_cursor.?) {
                if (runtime.fill_count == runtime.fills.len) return error.FillObservationBudget;
                runtime.fills[runtime.fill_count] = physical.frame - physical.cursor;
                runtime.fill_count += 1;
            }
            runtime.previous_fill_cursor = physical.cursor;
            runtime.previous_fill_segment = status.rendering_segment.value();
        } else {
            runtime.previous_fill_cursor = null;
            runtime.previous_fill_segment = null;
            if (status.committed_state.value() == try music.hashName(runtime.report.expected.target_state) and runtime.report.target_entry_frame == null) runtime.report.target_entry_frame = physical.frame - physical.cursor;
        }
    }
}
fn pauseRestore(runtime: *Runtime) !void {
    const report = runtime.report;
    report.pause.requested = true;
    const pause_ticket = try runtime.owner.submitV1(runtime.bank.?, .pause);
    try runtime.tick();
    var settled = false;
    for (0..128) |_| {
        try runtime.step(true);
        const d = try runtime.owner.drainStatusV1();
        if ((try runtime.owner.snapshotV1()).state == .paused and d.queued_requests == 0 and d.in_flight_requests == 0) {
            settled = true;
            break;
        }
    }
    if (!settled) return error.PauseDidNotSettle;
    try runtime.terminal(pause_ticket, "executed");
    report.pause.settled = true;
    const frozen = try runtime.control.musicVoiceObservation(runtime.owner.active_group.?);
    for (0..report.expected.pause_frames / quantum) |_| {
        try runtime.step(true);
        for (runtime.output) |sample| if (sample != 0) return error.PausedOutputNotSilent;
        const still = try runtime.control.musicVoiceObservation(runtime.owner.active_group.?);
        if (still.cursor != frozen.cursor or still.loop_epoch != frozen.loop_epoch or !still.paused) return error.PauseCoordinateChanged;
    }
    report.pause.held_silent = true;
    runtime.capture_ticket = try runtime.accept(save.TicketV1, runtime.owner.recordChunkCaptureStateV1(runtime.bank.?));
    try runtime.pace();
    var captured = false;
    for (0..128) |_| {
        const outcome = try runtime.accept(save.PollV1, runtime.owner.recordChunkPollCaptureStateV1(runtime.capture_ticket.?, runtime.snapshots));
        try runtime.pace();
        switch (outcome) {
            .pending => try runtime.step(true),
            .failed => return error.StateCaptureFailed,
            .ready => |ready| {
                report.pause.capture_frame = ready.capture_frame;
                captured = true;
                break;
            },
        }
    }
    if (!captured) return error.CapturePollLimit;
    try save.decode(runtime.snapshots.snapshot.slice(), runtime.decoded);
    try public.requireSnapshotForProfile(runtime.decoded, selected_profile);
    if (runtime.decoded.header.mode != .paused or runtime.decoded.header.cursor != frozen.cursor or runtime.decoded.header.fill_occurrence != 1) return error.CapturedPauseMismatch;
    report.pause.capture_cursor = runtime.decoded.header.cursor;
    report.pause.capture_occurrence = runtime.decoded.header.fill_occurrence;
    report.pause.snapshot_bytes = runtime.snapshots.snapshot.length;
    report.pause.snapshot_sha256 = digest(runtime.snapshots.snapshot.slice());
    try runtime.accept(void, runtime.owner.recordChunkAcknowledgeCaptureV1(runtime.capture_ticket.?));
    runtime.capture_ticket = null;
    try runtime.pace();
    report.pause.captured = true;
    try runtime.stop();
    report.pause.stopped_drained = true;
    runtime.restore_ticket = try runtime.accept(Ticket, runtime.owner.recordChunkRestoreStateV1(runtime.bank.?, runtime.snapshots));
    try runtime.pace();
    var installed = false;
    for (0..128) |_| {
        const outcome = try runtime.accept(save.RestorePollV1, runtime.owner.recordChunkPollRestoreStateV1(runtime.restore_ticket.?));
        try runtime.pace();
        switch (outcome) {
            .pending => try runtime.step(true),
            .failed => return error.StateRestoreFailed,
            .installed => {
                installed = true;
                break;
            },
        }
    }
    if (!installed) return error.RestorePollLimit;
    try runtime.tick();
    try runtime.terminal(runtime.restore_ticket.?, "executed");
    const restored = try runtime.control.musicVoiceObservation(runtime.owner.active_group.?);
    if (!restored.paused or restored.cursor != frozen.cursor or restored.loop_epoch != frozen.loop_epoch or (try runtime.owner.snapshotV1()).state != .paused) return error.RestoredPauseMismatch;
    try runtime.accept(void, runtime.owner.recordChunkAcknowledgeRestoreV1(runtime.restore_ticket.?));
    runtime.restore_ticket = null;
    try runtime.pace();
    report.pause.restored_paused = true;
    const resume_ticket = try runtime.owner.submitV1(runtime.bank.?, .@"resume");
    try runtime.tick();
    for (0..128) |_| {
        try runtime.step(true);
        if ((try runtime.owner.snapshotV1()).state == .playing) {
            try runtime.terminal(resume_ticket, "executed");
            report.pause.resumed = true;
            try runtime.memory();
            return;
        }
    }
    return error.ResumeDidNotExecute;
}
fn runScript(runtime: *Runtime, case: Case) !void {
    const script = runtime.report.expected;
    const start = try runtime.owner.start(runtime.bank.?, try music.MusicStateId.fromName(script.start_state));
    if (start.request_id != script.request_ids.start) return error.UnexpectedStartId;
    try runtime.tick();
    var transition: ?Ticket = null;
    var pause_done = false;
    while (runtime.renderer.renderFrame() < script.total_frames) {
        const frame = runtime.renderer.renderFrame();
        if (frame == script.start_deadline_frame) {
            try runtime.terminal(start, "executed");
            if ((try runtime.owner.snapshotV1()).state != .playing) return error.StartDeadline;
        }
        if (frame == script.transition_at_frame) {
            transition = try runtime.owner.submitV1(runtime.bank.?, .{ .set_state = .{ .state = try music.MusicStateId.fromName(script.target_state) } });
            if (transition.?.request_id != script.request_ids.transition) return error.UnexpectedTransitionId;
            try runtime.tick();
        }
        if (runtime.fill_count > 0 and case == .undersupply and runtime.report.undersupply_begin_frame == null and frame >= runtime.fills[0] + script.intervention_after_fill_frames) runtime.report.undersupply_begin_frame = frame;
        // Capture occurrence one, beyond the legacy 4096-input retention window.
        // The authored music/route is unchanged; this is a separate host workflow.
        if (runtime.fill_count >= 2 and case == .@"pause-restore" and !pause_done and frame >= runtime.fills[1] + script.intervention_after_fill_frames) {
            try pauseRestore(runtime);
            pause_done = true;
        }
        var service = case != .slow or (frame / quantum + 1) % script.slow_worker_interval_quanta == 0;
        if (runtime.report.undersupply_begin_frame != null and runtime.report.stream_fault_count == 0) service = false;
        try runtime.step(service);
        try observeRoute(runtime);
        if (case == .undersupply and runtime.report.stream_fault_count != 0) {
            runtime.report.script_rendered_frames = runtime.renderer.renderFrame();
            if (runtime.report.stream_fault_count != 1 or runtime.report.fault_segment != try music.hashName("rolling-tension-fill")) return error.UnexpectedStreamFault;
            return error.UndersupplyObserved;
        }
        if (runtime.report.recorder_failed) return error.BackgroundRecordingFailed;
        if ((runtime.renderer.renderFrame() / quantum) % 64 == 0) try runtime.memory();
        if (case != .undersupply and runtime.report.stream_fault_count != 0) return error.UnexpectedStreamFault;
        if (runtime.report.undersupply_begin_frame) |begin| if (runtime.report.stream_fault_count == 0 and runtime.renderer.renderFrame() >= begin + script.fault_deadline_frames) return error.MissingUndersupplyFault;
    }
    runtime.report.script_rendered_frames = runtime.renderer.renderFrame();
    try runtime.terminal(start, "executed");
    const target = transition orelse return error.TransitionNotSubmitted;
    if (case == .undersupply) {
        try runtime.terminal(target, "rejected");
        if (runtime.report.stream_fault_count != 1 or runtime.report.fault_segment != try music.hashName("rolling-tension-fill") or runtime.report.final_committed_state != try music.hashName(script.start_state)) return error.UndersupplyOutcomeMismatch;
        for (runtime.output) |sample| if (sample != 0) return error.FaultTailNotSilent;
    } else {
        try runtime.terminal(target, if (case == .@"pause-restore") "rejected" else "executed");
        if (runtime.report.final_committed_state != try music.hashName(script.target_state) or runtime.report.target_entry_frame == null or runtime.fill_count < 2 or runtime.fills[1] - runtime.fills[0] != script.fill_frames) return error.AuthoredRouteMismatch;
        if (case == .@"pause-restore" and !pause_done) return error.MissingPausedCapture;
    }
    if (!runtime.report.finite_pcm or runtime.report.audible_samples == 0 or runtime.report.peak > 1) return error.PcmQualityFailed;
    try runtime.memory();
}
const WriterFault = struct {
    io: std.Io,
    calls: u64 = 0,
    injected: bool = false,
    physical_bytes: u64 = 0,
    fail_call: u64 = 3,
    fn write(userdata: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
        const self = active_fault.?;
        self.calls += 1;
        const n = try self.io.vtable.fileWritePositional(userdata, file, header, data, splat, offset);
        self.physical_bytes += n;
        if (self.calls == self.fail_call) {
            // Real bytes reached disk; the returned I/O error makes this write
            // uncertain. Never replace it with a receipt based on stat or EOF.
            self.injected = true;
            return error.InputOutput;
        }
        return n;
    }
};
var active_fault: ?*WriterFault = null;
fn digest(bytes: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}
fn fileDigest(io: std.Io, file: std.Io.File, length: u64) ![64]u8 {
    if (length > max_container_bytes) return error.FileByteLimit;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var scratch: [4096]u8 = undefined;
    var offset: u64 = 0;
    while (offset < length) {
        const n: usize = @intCast(@min(scratch.len, length - offset));
        if (try file.readPositionalAll(io, scratch[0..n], offset) != n) return error.UnexpectedEof;
        hash.update(scratch[0..n]);
        offset += n;
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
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
            if (comptime !@hasDecl(std.Io.File.Permissions, "fromMode")) return error.PrivatePermissionsUnavailable;
            try parent.createDir(io, current.name, .fromMode(0o700));
            const output = try parent.openDir(io, current.name, .{ .follow_symlinks = false });
            errdefer output.close(io);
            if ((try output.stat(io)).permissions.toMode() & 0o777 != 0o700) return error.PrivatePermissionsUnavailable;
            return output;
        }
    }
}
fn writeFresh(io: std.Io, directory: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    const file = try directory.createFile(io, name, .{ .exclusive = true });
    defer file.close(io);
    try file.writePositionalAll(io, bytes, 0);
    try file.sync(io);
}
fn saveProof(io: std.Io, directory: std.Io.Dir, value: proof.Proof, report: *ProofReport) !proof.Proof {
    var encoded: [proof.proof_bytes]u8 = undefined;
    const wire = try proof.encode(&encoded, value);
    try writeFresh(io, directory, report.path, wire);
    report.persisted = true;
    report.proof_sha256 = digest(wire);
    const file = try directory.openFile(io, report.path, .{});
    defer file.close(io);
    if ((try file.stat(io)).size != proof.proof_bytes) return error.ProofSizeMismatch;
    var reopened: [proof.proof_bytes]u8 = undefined;
    if (try file.readPositionalAll(io, &reopened, 0) != proof.proof_bytes) return error.UnexpectedEof;
    const persisted = try proof.decode(&reopened);
    if (!std.meta.eql(persisted, value)) return error.PersistedProofMismatch;
    report.reopened = true;
    report.audio_frames = persisted.audio_frames;
    report.render_calls = persisted.render_calls;
    report.pcm_digest = std.fmt.bytesToHex(persisted.pcm_digest, .lower);
    return persisted;
}
fn takePublication(result: publisher.Result, report: *Report) void {
    const out = &report.publication;
    out.accepted = result.accepted != null;
    out.published = result.published != null;
    out.failure = if (result.failure) |err| @errorName(err) else null;
    out.write_error = if (result.write_error) |err| @errorName(err) else null;
    out.cleanup_error = if (result.cleanup_error) |err| @errorName(err) else null;
    out.file_sync_completed = result.file_sync_completed;
    out.confirmed_file_bytes = result.confirmed_file_bytes;
    out.steps_used = result.steps_used;
    out.payload_cleanup = @tagName(result.publication.payload_cleanup);
    out.container_retained = result.publication.container_retained;
    if (result.published) |published| {
        const c = published.completion;
        out.accepted_matches_published = if (result.accepted) |accepted| std.meta.eql(accepted, c) else false;
        out.bytes = c.total_bytes;
        out.total_inputs = c.total_inputs;
        out.total_schedule = c.total_schedule;
        out.total_frames = c.total_frames;
        out.recording_id = std.fmt.bytesToHex(c.recording_id, .lower);
        out.terminal_hash = std.fmt.bytesToHex(c.terminal_hash, .lower);
    }
}
fn replaySaved(allocator: std.mem.Allocator, io: std.Io, directory: std.Io.Dir, source_directory: std.Io.Dir, bank: []const u8, bank_file: std.Io.File, mode: Mode, original: proof.Proof, report: *Report, source_report: ?*const Report, retain: *bool) !void {
    report.replay.attempted = true;
    const begin = std.Io.Clock.awake.now(io);
    defer report.replay.elapsed_ns = begin.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
    const file = try source_directory.openFile(io, report.publication.container, .{});
    defer file.close(io);
    const length = (try file.stat(io)).size;
    if (report.replay_only) report.publication.bytes = length else if (length != report.publication.bytes) return error.PublishedFileSizeMismatch;
    var snapshot = try files.Snapshot.create(io, directory, file, length, max_container_bytes);
    defer snapshot.deinit();
    // Bind the exact immutable inode replay will read, not a public pathname
    // that could change between a digest pass and the private snapshot copy.
    report.publication.sha256 = try fileDigest(io, snapshot.file, length);
    if (source_report) |historical| {
        if (length != historical.publication.bytes or !std.meta.eql(report.publication.sha256, historical.publication.sha256)) return error.SourceContainerHashMismatch;
        report.source_artifact_hashes_matched = true;
    }
    const buffers = try allocator.create(ReplayBuffers);
    buffers.* = .{};
    const provider = try files.FileProvider.create(allocator, io, bank, bank_file);
    const runtime = try Runtime.create(allocator, io, provider, mode, report);
    var owner_closed = false;
    defer {
        if (!owner_closed and !runtime.owner_destroyed) {
            runtime.owner.failRecordingV1();
            runtime.close(true) catch |err| {
                report.cleanup_error = @errorName(err);
                retain.* = true;
            };
        }
        if (runtime.owner_destroyed and buffers.storage.status().state != .uninitialized) buffers.storage.deinit() catch |err| {
            report.cleanup_error = @errorName(err);
            retain.* = true;
        };
    }
    try runtime.load(bank);
    snapshot.runtime = runtime.owner;
    const result = buffers.session.recomputeWithFillStateResources(runtime.owner, snapshot.source(), buffers.resources(), .{ .source_limits = sourceLimits(), .recording_nonce = @splat(0x52), .storage_id = 702, .incarnation = 1, .original_pcm = original }, &buffers.snapshots, &buffers.decoded) catch |err| {
        report.replay.source_read_calls = snapshot.file_reads;
        report.replay.source_read_bytes = snapshot.read_bytes;
        return err;
    };
    report.replay.completed = true;
    report.replay.evidence = @tagName(result.evidence);
    report.replay.inputs = result.inputs;
    report.replay.schedule = result.schedule;
    report.replay.operations = result.operations;
    report.replay.audio_frames = result.pcm.audio_frames;
    report.replay.render_calls = result.pcm.render_calls;
    report.replay.source_read_calls = snapshot.file_reads;
    report.replay.source_read_bytes = snapshot.read_bytes;
    try result.pcm.requireOriginalMatch();
    report.replay.original_pcm_match = true;
    try runtime.memory();
    runtime.close(true) catch |err| {
        report.cleanup_error = @errorName(err);
        retain.* = true;
        return err;
    };
    owner_closed = true;
    snapshot.runtime = null;
}
fn cleanupStorage(storage: *recording.Storage, scratch: *recording.Scratch) !void {
    if (storage.status().state == .uninitialized) return;
    if (!storage.exporter_ever_attached) {
        var exporter = try recording.Exporter.init(storage, scratch);
        try exporter.abandonArtifact();
        storage.serviceFailure();
        try exporter.discardRemaining();
        try exporter.deinit();
    }
    try storage.deinit();
}
fn recordBody(runtime: *Runtime, writer_io: std.Io, directory: std.Io.Dir, case: Case, scratch: *recording.Scratch, capture: *proof.Capture) !void {
    const begin = runtime.owner.beginChunkRecordingV1(runtime.storage.?, .{ .profile = selected_profile, .recording_nonce = @splat(0x51), .storage_id = 701, .incarnation = 1, .max_inputs = max_records });
    if (begin == .started) runtime.recording_active = true;
    try runtime.accept(void, begin);
    capture.* = try proof.Capture.initForProfile(runtime.storage.?, selected_profile);
    runtime.capture = capture;
    runtime.identity = try runtime.writer.?.start(writer_io, directory, "recording", runtime.storage.?, scratch, .{ .limits = .{ .max_steps = 2_000_000, .bytes_per_step = 8192 }, .idle_sleep_ns = 50_000 });
    try runtime.writer.?.waitReady(runtime.identity.?);
    try runScript(runtime, case);
}
fn recordOriginal(allocator: std.mem.Allocator, runtime: *Runtime, writer_io: std.Io, directory: std.Io.Dir, case: Case, retain: *bool) !?proof.Proof {
    const report = runtime.report;
    const storage = try allocator.create(recording.Storage);
    storage.* = .{};
    const scratch = try allocator.create(recording.Scratch);
    const capture = try allocator.create(proof.Capture);
    const writer = try allocator.create(publisher.Session);
    writer.* = .{};
    runtime.storage = storage;
    runtime.writer = writer;
    recordBody(runtime, writer_io, directory, case, scratch, capture) catch |err| {
        report.error_name = @errorName(err);
        if (runtime.identity) |identity| {
            _ = writer.cancel(identity) catch {};
            _ = writer.producerService(identity) catch {};
        }
        if (runtime.recording_active) {
            runtime.owner.failRecordingV1();
            report.recorder_failed = true;
        }
    };
    runtime.settleStateTickets() catch |err| {
        report.cleanup_error = @errorName(err);
    };
    runtime.stop() catch |err| {
        report.cleanup_error = @errorName(err);
        if (runtime.recording_active) runtime.owner.failRecordingV1();
    };
    report.producer_drained = runtime.drained() catch false;
    if (runtime.recording_active) runtime.accept(void, runtime.owner.endChunkRecordingV1()) catch |err| {
        report.cleanup_error = @errorName(err);
    };
    var original: ?proof.Proof = null;
    if (runtime.identity) |identity| {
        // Even failed startup/writes require closed producer custody and join.
        // On a handoff error keep the whole fixed backing/handles alive; never
        // destroy storage underneath a possibly active writer.
        writer.handoffProducerClosed(identity, runtime.capture) catch |err| {
            retain.* = true;
            report.cleanup_error = @errorName(err);
            return null;
        };
        report.producer_handed_off = true;
        const result = writer.waitJoin(identity) catch |err| {
            retain.* = true;
            report.cleanup_error = @errorName(err);
            return null;
        };
        report.writer_joined = true;
        takePublication(result, report);
        original = result.original_pcm;
    }
    runtime.recording_active = false;
    // No recording-owner accesses between handoff and join. Destruction follows
    // actual worker return; storage remains alive through owner destruction.
    report.receipts = runtime.receipts[0..runtime.receipt_count];
    report.phases = runtime.phases[0..runtime.phase_count];
    report.fill_entries = runtime.fills[0..runtime.fill_count];
    runtime.close(false) catch |err| {
        report.cleanup_error = @errorName(err);
        retain.* = true;
        return original;
    };
    cleanupStorage(storage, scratch) catch |err| {
        report.cleanup_error = @errorName(err);
        retain.* = true;
    };
    return original;
}
fn execute(init: std.process.Init, bank_path: []const u8, script_path: []const u8, output_path: []const u8, mode: Mode, case: Case, replay_path: ?[]const u8) !bool {
    const io = init.io;
    const backing = try init.gpa.alloc(u8, host_allocator_bytes);
    var retain = false;
    defer if (!retain) init.gpa.free(backing);
    var fixed = std.heap.FixedBufferAllocator.init(backing);
    const allocator = fixed.allocator();
    const bank = try std.Io.Dir.cwd().readFileAlloc(io, bank_path, allocator, .limited(max_bank_bytes));
    const script_bytes = try std.Io.Dir.cwd().readFileAlloc(io, script_path, allocator, .limited(max_script_bytes));
    const parsed = try std.json.parseFromSlice(Script, allocator, script_bytes, .{ .allocate = .alloc_always, .max_value_len = max_script_bytes });
    try parsed.value.validate();
    const output = try createOutputDir(io, output_path);
    defer if (!retain) output.close(io);
    const bank_file = try std.Io.Dir.cwd().openFile(io, bank_path, .{});
    defer if (!retain) bank_file.close(io);
    try writeFresh(io, output, "input-script.json", script_bytes);
    const report = try allocator.create(Report);
    report.* = .{ .case = @tagName(case), .selected_fill_mode = @tagName(mode), .expected = parsed.value, .bank_sha256 = digest(bank), .script_sha256 = digest(script_bytes) };
    if (replay_path) |path| {
        report.replay_only = true;
        report.source_publication_trust = "bounded_historical_host_receipt_claims_not_authenticated_or_recertified";
        const source_directory = try std.Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
        defer source_directory.close(io);
        const source_bytes = try source_directory.readFileAlloc(io, "report.json", allocator, .limited(64 * 1024));
        const source_report = std.json.parseFromSlice(Report, allocator, source_bytes, .{ .allocate = .alloc_always, .max_value_len = 64 * 1024 }) catch |err| {
            report.error_name = @errorName(err);
            try writeReport(io, output, report);
            return false;
        };
        validateHistoricalReport(&source_report.value, report) catch |err| {
            report.error_name = @errorName(err);
            try writeReport(io, output, report);
            return false;
        };
        report.source_report_claims_checked = true;
        report.source_report_sha256 = digest(source_bytes);
        const persisted: ?proof.Proof = readProof(io, source_directory, &report.original_pcm) catch |err| blk: {
            report.original_pcm.error_name = @errorName(err);
            break :blk null;
        };
        if (persisted) |saved| {
            bindHistoricalProof(&source_report.value, &report.original_pcm, saved) catch |err| {
                report.original_pcm.error_name = @errorName(err);
                try writeReport(io, output, report);
                return false;
            };
            replaySaved(allocator, io, output, source_directory, bank, bank_file, mode, saved, report, &source_report.value, &retain) catch |err| {
                report.replay.error_name = @errorName(err);
            };
        }
        report.host_allocator_consumed_bytes = fixed.end_index;
        report.scenario_verified = report.source_report_claims_checked and report.source_artifact_hashes_matched and report.replay.completed and report.replay.original_pcm_match and report.replay.error_name == null and report.cleanup_error == null and report.replay_destroyed and !retain;
        report.result = if (report.scenario_verified) "verified_replay" else "failed";
        try writeReport(io, output, report);
        return report.scenario_verified;
    }
    const provider = try files.FileProvider.create(allocator, io, bank, bank_file);
    if (provider.backing.stream_count != 16) {
        try provider.destroy();
        return error.ExpectedSixteenAuthenticStreams;
    }
    const runtime = try Runtime.create(allocator, io, provider, mode, report);
    var loaded = true;
    runtime.load(bank) catch |err| {
        loaded = false;
        report.error_name = @errorName(err);
        runtime.close(false) catch |cleanup| {
            report.cleanup_error = @errorName(cleanup);
            retain = true;
        };
    };
    if (loaded) {
        const fault = try allocator.create(WriterFault);
        fault.* = .{ .io = io };
        const vtable = try allocator.create(std.Io.VTable);
        vtable.* = io.vtable.*;
        if (case == .@"write-failure") {
            vtable.fileWritePositional = WriterFault.write;
            active_fault = fault;
        }
        const writer_io: std.Io = .{ .userdata = io.userdata, .vtable = vtable };
        const original = recordOriginal(allocator, runtime, writer_io, output, case, &retain) catch |err| blk: {
            report.error_name = @errorName(err);
            runtime.close(false) catch |cleanup| {
                report.cleanup_error = @errorName(cleanup);
                retain = true;
            };
            break :blk null;
        };
        // Only inspect writer-owned fault observations after its real join.
        if (report.writer_joined) {
            report.writer_fault_injected = fault.injected;
            report.writer_fault_confirmed_physical_bytes = fault.physical_bytes;
            active_fault = null;
        }
        if (report.publication.published) {
            const saved_file = try output.openFile(io, report.publication.container, .{});
            defer saved_file.close(io);
            report.publication.sha256 = fileDigest(io, saved_file, report.publication.bytes) catch |err| blk: {
                if (report.error_name == null) report.error_name = @errorName(err);
                break :blk null;
            };
        }
        if (original) |candidate| {
            var proof_io = io;
            if (case == .@"proof-failure") {
                fault.* = .{ .io = io, .fail_call = 1 };
                active_fault = fault;
                vtable.fileWritePositional = WriterFault.write;
                proof_io = .{ .userdata = io.userdata, .vtable = vtable };
            }
            const persisted: ?proof.Proof = saveProof(proof_io, output, candidate, &report.original_pcm) catch |err| blk: {
                report.original_pcm.error_name = @errorName(err);
                break :blk null;
            };
            if (case == .@"proof-failure") {
                report.proof_fault_injected = fault.injected;
                active_fault = null;
            }
            if (persisted) |saved| if (!retain) replaySaved(allocator, io, output, output, bank, bank_file, mode, saved, report, null, &retain) catch |err| {
                report.replay.error_name = @errorName(err);
            };
        }
    }
    report.host_allocator_consumed_bytes = fixed.end_index;
    const clean = report.cleanup_error == null and !retain and report.original_destroyed and report.provider_destroyed and report.provider_live_after_destroy == 0 and report.provider_opened == report.provider_closed and report.provider_binds == report.provider_unbound and report.provider_wrong_role_calls == 0;
    const incomplete = report.recorder_failed and report.writer_joined and report.producer_handed_off and report.producer_drained and !report.publication.published and !report.original_pcm.persisted and !report.replay.attempted and report.publication.cleanup_error == null;
    if (!loaded and mode == .full_span and report.load_failure != null and std.mem.eql(u8, report.load_failure.?, "unsupported_capability") and clean) {
        report.result = "strict_refusal";
    } else if (case == .@"write-failure" and clean and incomplete and report.writer_fault_injected and report.writer_fault_confirmed_physical_bytes > 0 and report.publication.write_error != null) {
        report.result = "verified_failure";
        report.scenario_verified = true;
    } else if (case == .@"proof-failure" and clean and report.proof_fault_injected and report.publication.published and report.publication.failure == null and report.publication.cleanup_error == null and report.original_pcm.error_name != null and !report.original_pcm.persisted and !report.original_pcm.reopened and !report.replay.attempted) {
        report.result = "verified_failure";
        report.scenario_verified = true;
    } else if (case == .undersupply and clean and incomplete and report.stream_fault_count == 1 and report.fault_segment == try music.hashName("rolling-tension-fill")) {
        report.result = "verified_failure";
        report.scenario_verified = true;
    } else if (case != .@"write-failure" and case != .@"proof-failure" and case != .undersupply and clean and report.error_name == null and report.producer_drained and report.writer_joined and report.publication.published and report.publication.accepted_matches_published and report.publication.failure == null and report.publication.cleanup_error == null and report.publication.total_inputs > 4096 and report.original_pcm.persisted and report.original_pcm.reopened and report.replay.completed and report.replay.original_pcm_match and report.replay.error_name == null and report.replay_destroyed and report.provider_file_reads > 0 and report.replay_provider_file_reads > 0) {
        report.result = "verified";
        report.scenario_verified = true;
    }
    try writeReport(io, output, report);
    return report.scenario_verified;
}
fn writeReport(io: std.Io, output: std.Io.Dir, report: *const Report) !void {
    var report_buffer: [64 * 1024]u8 = undefined;
    var report_writer = std.Io.Writer.fixed(&report_buffer);
    try std.json.Stringify.value(report.*, .{ .whitespace = .indent_2, .emit_null_optional_fields = true }, &report_writer);
    try writeFresh(io, output, "report.json", report_writer.buffered());
}
/// These are bounded saved host receipt CLAIMS, never an authenticated I/O
/// attestation. They prevent this command from healing a known failed bundle
/// or relabelling its scenario. Native replay independently checks real bytes,
/// matching bank, ordered runtime behavior and the persisted original proof.
fn validateHistoricalReport(source: *const Report, requested: *const Report) !void {
    if (!std.mem.eql(u8, source.schema, requested.schema) or !std.mem.eql(u8, source.profile, requested.profile)) return error.UnsupportedSourceReport;
    if (!std.mem.eql(u8, source.case, requested.case) or !std.mem.eql(u8, source.selected_fill_mode, requested.selected_fill_mode)) return error.SourceScenarioMismatch;
    const case = std.meta.stringToEnum(Case, source.case) orelse return error.UnsupportedSourceReport;
    if (case != .normal and case != .slow and case != .@"pause-restore") return error.SourceScenarioNotReplayable;
    if (!std.mem.eql(u8, source.result, "verified") or !source.scenario_verified or source.replay_only or source.error_name != null or source.cleanup_error != null or source.recorder_failed) return error.IncompleteSourceReport;
    if (!std.meta.eql(source.bank_sha256, requested.bank_sha256) or !std.meta.eql(source.script_sha256, requested.script_sha256)) return error.SourceInputHashMismatch;
    if (!source.writer_joined or !source.producer_handed_off or !source.producer_drained or !source.original_destroyed or !source.provider_destroyed or source.provider_wrong_role_calls != 0 or source.provider_live_after_destroy != 0 or source.provider_opened != source.provider_closed or source.provider_binds != source.provider_unbound) return error.IncompleteSourceCleanup;
    const publication = source.publication;
    if (!publication.published or !publication.accepted or !publication.accepted_matches_published or !publication.file_sync_completed or publication.failure != null or publication.write_error != null or publication.cleanup_error != null or publication.bytes == 0 or publication.bytes > max_container_bytes or publication.confirmed_file_bytes != publication.bytes or publication.sha256 == null or publication.recording_id == null or publication.terminal_hash == null or !std.mem.eql(u8, publication.scope, "fresh_directory_no_replace") or !std.mem.eql(u8, publication.container, requested.publication.container)) return error.MissingSourcePublicationReceipt;
    const original = source.original_pcm;
    if (!original.persisted or !original.reopened or original.error_name != null or original.proof_sha256 == null or original.pcm_digest == null or !std.mem.eql(u8, original.path, requested.original_pcm.path)) return error.MissingSourceProofReceipt;
    if (!source.replay.completed or !source.replay.original_pcm_match or source.replay.error_name != null or source.replay.evidence == null or !std.mem.eql(u8, source.replay.evidence.?, "actual_runtime_and_ordered_records_match")) return error.IncompleteSourceReplayClaim;
    if (source.script_rendered_frames != requested.expected.total_frames or source.publication.total_inputs <= 4096 or source.stream_fault_count != 0 or source.fill_entries.len < 2 or source.fill_entries[1] < source.fill_entries[0] or source.fill_entries[1] - source.fill_entries[0] != requested.expected.fill_frames or source.target_entry_frame == null or source.target_entry_frame.? < source.fill_entries[1]) return error.SourceScenarioClaimMismatch;
    if (case == .@"pause-restore") {
        const pause = source.pause;
        if (!pause.requested or !pause.settled or !pause.held_silent or !pause.captured or !pause.stopped_drained or !pause.restored_paused or !pause.resumed or pause.capture_occurrence != 1) return error.SourceScenarioClaimMismatch;
    } else if (source.fill_entries.len != 2 or source.target_entry_frame.? - source.fill_entries[1] != requested.expected.fill_frames) return error.SourceScenarioClaimMismatch;
}
fn bindHistoricalProof(source: *const Report, reopened: *const ProofReport, value: proof.Proof) !void {
    if (!std.meta.eql(reopened.proof_sha256, source.original_pcm.proof_sha256) or !std.meta.eql(reopened.pcm_digest, source.original_pcm.pcm_digest) or reopened.audio_frames != source.original_pcm.audio_frames or reopened.render_calls != source.original_pcm.render_calls) return error.SourceProofHashMismatch;
    if (!std.meta.eql(source.publication.recording_id.?, std.fmt.bytesToHex(value.recording_id, .lower)) or !std.meta.eql(source.publication.terminal_hash.?, std.fmt.bytesToHex(value.source_terminal_hash, .lower)) or value.source_bytes != source.publication.bytes or value.source_inputs != source.publication.total_inputs or value.source_schedule != source.publication.total_schedule or value.source_container_frames != source.publication.total_frames or value.audio_frames != source.rendered_frames) return error.SourceProofBindingMismatch;
}
fn readProof(io: std.Io, directory: std.Io.Dir, report: *ProofReport) !proof.Proof {
    const file = try directory.openFile(io, report.path, .{});
    defer file.close(io);
    if ((try file.stat(io)).size != proof.proof_bytes) return error.ProofSizeMismatch;
    var bytes: [proof.proof_bytes]u8 = undefined;
    if (try file.readPositionalAll(io, &bytes, 0) != proof.proof_bytes) return error.UnexpectedEof;
    const value = try proof.decode(&bytes);
    report.reopened = true;
    report.proof_sha256 = digest(&bytes);
    report.audio_frames = value.audio_frames;
    report.render_calls = value.render_calls;
    report.pcm_digest = std.fmt.bytesToHex(value.pcm_digest, .lower);
    return value;
}

const usage = "Usage: sme-rolling-record-demo --offline --bank <compiled.smebank> --script <rolling-fill-v1.json> --output-dir <new-directory> --profile stream_fill_state_serial_v1 --case normal|slow|pause-restore|undersupply|write-failure|proof-failure [--fill-mode full_span|rolling_high_watermark] [--replay-dir <previously-published-bundle>]\nDefault full_span stays strict; profile 4 and rolling fill each require explicit selection.\nSlow means deterministic Worker cadence. Write-failure injects an I/O error after a real private-file write.\nExit 0: verified selected scenario (including expected negative cases), or --help. Exit 1: refused/unverified/failed. Exit 2: usage.\n";
pub fn main(init: std.process.Init) void {
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &.{});
    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch std.process.exit(2);
    defer args.deinit();
    _ = args.skip();
    var bank: ?[]const u8 = null;
    var script: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var replay_path: ?[]const u8 = null;
    var case: ?Case = null;
    var mode: Mode = .full_span;
    var mode_seen = false;
    var profile_seen = false;
    var offline = false;
    var invalid = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help")) {
            stderr.interface.writeAll(usage) catch {};
            stderr.interface.flush() catch {};
            return;
        } else if (std.mem.eql(u8, arg, "--offline") and !offline) {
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
        } else if (std.mem.eql(u8, arg, "--replay-dir") and replay_path == null) {
            replay_path = args.next() orelse {
                invalid = true;
                break;
            };
        } else if (std.mem.eql(u8, arg, "--profile") and !profile_seen) {
            profile_seen = true;
            if (!std.mem.eql(u8, args.next() orelse "", @tagName(selected_profile))) {
                invalid = true;
                break;
            }
        } else if (std.mem.eql(u8, arg, "--case") and case == null) {
            case = std.meta.stringToEnum(Case, args.next() orelse "") orelse {
                invalid = true;
                break;
            };
        } else if (std.mem.eql(u8, arg, "--fill-mode") and !mode_seen) {
            mode_seen = true;
            const value = args.next() orelse "";
            if (std.mem.eql(u8, value, "rolling_high_watermark")) mode = .rolling_high_watermark else if (!std.mem.eql(u8, value, "full_span")) {
                invalid = true;
                break;
            }
        } else {
            invalid = true;
            break;
        }
    }
    if (invalid or !offline or !profile_seen or bank == null or script == null or output == null or case == null) {
        stderr.interface.writeAll(usage) catch {};
        stderr.interface.flush() catch {};
        std.process.exit(2);
    }
    const passed = execute(init, bank.?, script.?, output.?, mode, case.?, replay_path) catch |err| {
        stderr.interface.print("rolling-record: {s}; no verified scenario claimed.\n", .{@errorName(err)}) catch {};
        stderr.interface.flush() catch {};
        std.process.exit(1);
    };
    stderr.interface.print("rolling-record: {s}; inspect separate publication, original-PCM, replay and cleanup outcomes in report.json.\n", .{if (passed) "selected scenario verified" else "failed or refused"}) catch {};
    stderr.interface.flush() catch {};
    std.process.exit(if (passed) 0 else 1);
}
