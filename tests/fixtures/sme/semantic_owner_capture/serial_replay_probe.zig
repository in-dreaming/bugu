//! Explicit bounded capture -> destroy -> fresh replay. Default recipes are
//! SERIAL-exclusive-owner; macro3/4 opt into admitted stable Worker/Render pairs.
//! Diagnostic files only: this is not
//! a complete semantic tape, an external index, or publication profile.
//! The sole host serializes Control/Render; a persistent genuine Worker owns
//! codec/provider calls. Fixed queues are drained only after operations return.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const rt = audio.runtime;
const streaming = @import("sme-streaming");
const stream = streaming.stream;
const order = @import("sme-capture-order");
const fixture = @import("sme-readiness-causal-fixture");
const trace = music.trace;
const serial = @import("semantic_serial_adapter.zig");
const private_inputs = @import("serial_private_inputs.zig");
const pair_admission = @import("semantic_pair_admission.zig");
const t = std.testing;
const a = t.allocator;
const quantum: u32 = serial.recipe_quantum;
const target_frames: u64 = serial.recipe_target_frames;
const loop_frames: u64 = 384_000;
// These are explicit admission caps, not claims that every owner operation fits.
// Each operation reports measured occupancy and permanently fails on overflow.
const control_capacity = 8192;
const render_capacity = 2048;
const worker_capacity = 512;
const worker_fact_capacity = streaming.release_profile.job_capacity + 64;
const trace_capacity = 4096; // Existing retained owner-channel bound.
const sha = std.crypto.hash.sha2.Sha256;

const File = struct {
    file: ?std.Io.File = null,
    scratch: [32 * 1024]u8 = undefined,
    used: usize = 0,
    bytes: u64 = 0,
    rows: u64 = 0,
    hash: sha = sha.init(.{}),
    failed: bool = false,
    comparator: ?*serial.ByteComparator = null,
    fn create(dir: std.Io.Dir, name: []const u8) !File {
        return .{ .file = try dir.createFile(t.io, name, .{ .exclusive = true }) };
    }
    fn write(self: *File, bytes: []const u8) void {
        if (self.file == null and self.comparator == null) return;
        if (self.comparator) |comparator| comparator.consume(bytes) catch {};
        if (self.failed) return;
        if (bytes.len > self.scratch.len) {
            self.failed = true;
            return;
        }
        if (bytes.len > self.scratch.len - self.used) self.flush();
        if (self.failed) return;
        @memcpy(self.scratch[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
        self.bytes += bytes.len;
        self.hash.update(bytes);
    }
    fn sinkWrite(raw: *anyopaque, bytes: []const u8) !usize {
        const self: *File = @ptrCast(@alignCast(raw));
        self.write(bytes);
        if (self.failed) return error.DiagnosticWriteFailed;
        return bytes.len;
    }
    fn flush(self: *File) void {
        if (!self.failed and self.used != 0) self.file.?.writeStreamingAll(t.io, self.scratch[0..self.used]) catch {
            self.failed = true;
        };
        self.used = 0;
    }
    fn binary(self: *File, value: anytype) void {
        if (self.file == null and self.comparator == null) return;
        var bytes: [trace.schema.max_record_bytes]u8 = undefined;
        var encoder: trace.codec.Encoder = .{ .bytes = &bytes };
        encoder.put(value) catch {
            self.failed = true;
            return;
        };
        var length: [2]u8 = undefined;
        std.mem.writeInt(u16, &length, @intCast(encoder.offset), .little);
        self.write(&length);
        self.write(bytes[0..encoder.offset]);
        self.rows += 1;
    }
    fn json(self: *File, value: anytype) void {
        if (self.file == null and self.comparator == null) return;
        var bytes: [4096]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        std.json.Stringify.value(value, .{ .emit_null_optional_fields = true }, &writer) catch {
            self.failed = true;
            return;
        };
        self.write(writer.buffered());
        self.write("\n");
        self.rows += 1;
    }
    fn digest(self: *const File) [32]u8 {
        var copy = self.hash;
        var result: [32]u8 = undefined;
        copy.final(&result);
        return result;
    }
    fn close(self: *File) void {
        self.flush();
        if (self.file) |file| file.close(t.io);
    }
};

const SiteStats = struct { records: u64 = 0, bytes: u64 = 0, before: u64 = 0, after: u64 = 0, null_values: u64 = 0, zero_values: u64 = 0 };
const scan_sites = [_]order.Site{ .service_worker_scan, .service_acceptance_scan, .scheduler_scan, .scheduler_control_scan };
const ScanStats = struct {
    observations: u64 = 0,
    free_negatives: u64 = 0,
    same_as_previous: u64 = 0,
    changed_from_previous: u64 = 0,
    first: [16]u64 = @splat(0),
    values: [16]u64 = @splat(0),
    transitions: [16][16]u64 = @splat(@splat(0)),
    previous: [rt.scheduler.block_capacity]?u8 = @splat(null),
};
const file_fields = .{ "orders", "workers", "operations", "inputs", "schedules", "pcm", "receipts", "journal", "clocks", "maintenance" };
const file_names = .{ "order-records-v0.bin", "actual-worker-facts-v0.jsonl", "actual-operation-results-v0.jsonl", "actual-input-rows-v2.bin", "expected-canonical-schedule-rows-v2.bin", "expected-pcm-f32le-v1.bin", "actual-receipts-and-boundaries-v0.jsonl", "serial-operation-journal-v0.bin", "raw-worker-clock-input-v0.bin", "canonical-maintenance-results-v1.jsonl" };
const LaneStats = struct { records: u64 = 0, bytes: u64 = 0, operations: u64 = 0, peak_occupancy: u64 = 0 };
// Version 1 macro outputs include every actual destructive poll, including the
// terminating null. The declared struct/union order defines canonical JSONL for
// this same-build profile; diagnostic before_stop_source metadata is separate.
const MaintenanceResult = struct {
    operation: u64,
    result: union(enum(u8)) {
        trace_drain: music.MusicRetainedTraceBatchV1,
        request_poll: ?music.MusicRuntimeReceiptV1,
        phase_poll: ?music.PhaseReceipt,
        source: SourceObservation,
        source_boundary: GroupProof,
        target_boundary: GroupProof,
        transition: TransitionProof,
        paired: struct { pair: u64, frame_before: u64, frame_after: u64, selected_job: u64, completed_job: u64 },
        paired_transition: PairedTransitionProof,
    },
};
const ConsumptionProof = struct { per_source: [4]u64, cursor: u64, loop_epoch: u64 };
// Pointer-free observations. Control handles can outlive a physical Mixer slot;
// stream indices can be reused only with a different full generation identity.
const GroupProof = struct {
    group: rt.GroupHandle,
    segment: u64,
    start_frame: u64,
    rendered_frames: u64,
    cursor: u64,
    loop_epoch: u64,
    streams: [4]streaming.Handle,
    assets: [4]u64,
    per_source: [4]u64,
    transport_epoch: u64,
    device_epoch: u64,
};
const TransitionProof = struct {
    source: GroupProof,
    target: GroupProof,
    rejected_request: u64,
    transition_request: u64,
    phase: music.PhaseReceipt,
    old_streams_closed: bool,
    clock_anchor_render: u64,
    clock_elapsed: u64,
};
const SourceObservation = struct {
    stage: enum { source_exit, target_entry },
    ordinal: u8,
    group: rt.GroupHandle,
    stream: streaming.Handle,
    identity: streaming.SourceIdentity,
    consumed: u64,
};
const TrackedRequest = struct {
    ticket: music.MusicRequestTicketV1,
    accepted: u8 = 0,
    terminal: ?music.MusicRuntimeReceiptV1 = null,
};
// Counts come from the real group at each admitted pair in both capture and
// fresh replay. Pending transition work may remain entirely SERIAL.
const PairedTransitionProof = struct {
    source_pairs_before_transition_request: u64 = 0,
    target_stable_pairs: u64 = 0,
};
const RunProof = struct { consumption: ?ConsumptionProof = null, transition: ?TransitionProof = null, paired_operations: u64 = 0, actual_overlaps: u64 = 0, paired_transition: ?PairedTransitionProof = null };

const Capture = struct {
    serial_guard: serial.SerialGuard = .{},
    pair_guard: serial.PairGuard = .{},
    pair_mode: bool = false, // Host changes only before launch/after actual return.
    paired_count: u64 = 0,
    actual_overlap_count: u64 = 0,
    expected_threads: [3]std.Thread.Id = undefined,
    journal_writer: serial.JournalWriter = undefined,
    control: order.Storage(control_capacity) = .{},
    render: order.Storage(render_capacity) = .{},
    worker: order.Storage(worker_capacity) = .{},
    stats: [3]LaneStats = @splat(.{}),
    site_stats: [3][256]SiteStats = @splat(@splat(.{})),
    scan_stats: [3][scan_sites.len]ScanStats = @splat(@splat(.{})),
    histogram_invalid: bool = false,
    accepted_worker_outcomes: [5]u64 = @splat(0), // Actual Readiness codes 1..4.
    next_operation: [3]u64 = @splat(0),
    facts: [worker_fact_capacity]stream.WorkerFact = undefined,
    fact_count: usize = 0,
    fact_overflow: bool = false,
    clock_facts: u64 = 0,
    completed_jobs: u64 = 0,
    job_slot_reuses: u64 = 0,
    prior_jobs: [streaming.release_profile.job_capacity]u64 = @splat(0),
    consumed_points: u64 = 0,
    span_points: u64 = 0,
    failed: bool = false,
    orders: File,
    workers: File,
    operations: File,
    inputs: File,
    schedules: File,
    pcm: File,
    receipts: File,
    journal: File,
    clocks: File,
    maintenance: File,
    trace_inputs: [trace_capacity]trace.Input = undefined,
    trace_schedule: [trace_capacity]trace.ScheduleEntry = undefined,
    input_ordinal: u64 = 0,
    schedule_ordinal: u64 = 0,
    executed_commands: u64 = 0,
    mismatched_command_frames: u64 = 0,
    start_terminal: ?music.PhaseReceipt = null,
    stop_terminal: ?music.PhaseReceipt = null,
    verified_consumption: ?ConsumptionProof = null,
    verified_transition: ?TransitionProof = null,
    paired_transition_counts: PairedTransitionProof = .{},
    verified_paired_transition: ?PairedTransitionProof = null,
    source_exit: ?GroupProof = null,
    target_entry_seen: bool = false,
    requests: [8]TrackedRequest = undefined,
    request_count: usize = 0,
    phases: [16]music.PhaseReceipt = undefined,
    phase_count: usize = 0,
    executed: [8]trace.schema.ScheduleRecord = undefined,
    executed_count: usize = 0,
    fn create(dir: std.Io.Dir) !*Capture {
        return createOptions(dir, true, target_frames);
    }
    fn createOptions(dir: std.Io.Dir, diagnostics: bool, requested_frames: u64) !*Capture {
        return createContract(dir, diagnostics, try serial.contractForTarget(requested_frames));
    }
    fn createContract(dir: std.Io.Dir, diagnostics: bool, contract: serial.MacroContract) !*Capture {
        const self = try a.create(Capture);
        errdefer a.destroy(self);
        var orders: File = if (diagnostics) try File.create(dir, "order-records-v0.bin") else .{};
        errdefer orders.close();
        var workers: File = if (diagnostics) try File.create(dir, "actual-worker-facts-v0.jsonl") else .{};
        errdefer workers.close();
        var operations = try File.create(dir, "actual-operation-results-v0.jsonl");
        errdefer operations.close();
        var inputs = try File.create(dir, "actual-input-rows-v2.bin");
        errdefer inputs.close();
        var schedules = try File.create(dir, "expected-canonical-schedule-rows-v2.bin");
        errdefer schedules.close();
        var pcm = try File.create(dir, "expected-pcm-f32le-v1.bin");
        errdefer pcm.close();
        var receipts = try File.create(dir, "actual-receipts-and-boundaries-v0.jsonl");
        errdefer receipts.close();
        var journal = try File.create(dir, "serial-operation-journal-v0.bin");
        errdefer journal.close();
        var clocks = try File.create(dir, "raw-worker-clock-input-v0.bin");
        errdefer clocks.close();
        var maintenance = try File.create(dir, "canonical-maintenance-results-v1.jsonl");
        errdefer maintenance.close();
        self.* = .{ .orders = orders, .workers = workers, .operations = operations, .inputs = inputs, .schedules = schedules, .pcm = pcm, .receipts = receipts, .journal = journal, .clocks = clocks, .maintenance = maintenance };
        self.journal_writer = .{ .contract = contract, .sink = .{ .context = &self.journal, .write = File.sinkWrite } };
        try self.control.initInPlace(.control);
        try self.render.initInPlace(.render);
        try self.worker.initInPlace(.worker);
        return self;
    }
    fn tracked(self: *Capture, request_id: u64) ?*TrackedRequest {
        for (self.requests[0..self.request_count]) |*value| if (value.ticket.request_id == request_id) return value;
        return null;
    }
    fn trackTicket(self: *Capture, ticket: music.MusicRequestTicketV1) !void {
        if (!serial.isTransitionContract(self.journal_writer.contract)) return;
        if (self.request_count == self.requests.len or self.tracked(ticket.request_id) != null) return error.InvalidRequestTicket;
        if (self.request_count != 0 and ticket.request_id <= self.requests[self.request_count - 1].ticket.request_id) return error.InvalidRequestTicket;
        self.requests[self.request_count] = .{ .ticket = ticket };
        self.request_count += 1;
    }
    fn trackReceipt(self: *Capture, receipt: music.MusicRuntimeReceiptV1) !void {
        if (!serial.isTransitionContract(self.journal_writer.contract)) return;
        const value = self.tracked(receipt.ticket.request_id) orelse return error.UnownedRequestReceipt;
        if (!std.meta.eql(value.ticket, receipt.ticket) or value.terminal != null) return error.InvalidRequestReceipt;
        switch (receipt.event) {
            .accepted => {
                if (value.accepted != 0) return error.DuplicateAcceptance;
                value.accepted = 1;
            },
            .terminal => {
                if (value.accepted != 1) return error.UnacceptedTerminal;
                value.terminal = receipt;
            },
        }
    }
    fn executedFor(self: *Capture, request_id: u64) !music.PhaseReceipt {
        const value = self.tracked(request_id) orelse return error.MissingExecutedTicket;
        const terminal = value.terminal orelse return error.MissingExecutedTerminal;
        if (terminal.event != .terminal or terminal.event.terminal != .executed) return error.UnexpectedRequestTerminal;
        return terminal.event.terminal.executed;
    }
    fn allTicketsConsumed(self: *Capture) !void {
        if (self.request_count != 4) return error.RequestCountMismatch;
        for (self.requests[0..self.request_count]) |value| if (value.accepted != 1 or value.terminal == null) return error.MissingRequestTerminal;
    }
    fn roles(self: *Capture) order.Roles {
        return .{ .control = &self.control.collector, .render = &self.render.collector, .worker = &self.worker.collector };
    }
    fn begin(self: *Capture, role: order.Role) u64 {
        const index = @intFromEnum(role);
        if (self.pair_mode) self.pair_guard.begin(role) else self.serial_guard.begin(role);
        if (std.Thread.getCurrentId() != self.expected_threads[index]) self.serial_guard.failed.store(true, .release);
        self.next_operation[index] += 1;
        self.roles().get(role).begin(self.next_operation[index]);
        return self.next_operation[index];
    }
    fn end(self: *Capture, role: order.Role, failure: ?anyerror) void {
        self.roles().get(role).end(if (failure) |err| @intFromError(err) else 0);
    }
    fn finishMacro(self: *Capture, role: order.Role) void {
        if (self.pair_mode) self.pair_guard.end(role) else self.serial_guard.end(role);
    }
    fn workerFact(raw: *anyopaque, fact: stream.WorkerFact) void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        if (self.fact_overflow) return;
        if (self.fact_count == self.facts.len) {
            self.fact_overflow = true;
            return;
        }
        self.facts[self.fact_count] = fact;
        self.fact_count += 1;
    }
    // Sole non-RT consumer. Worker.done is acquired before draining its lane.
    fn drain(self: *Capture, role: order.Role) void {
        const lane = self.roles().get(role);
        const stats = &self.stats[@intFromEnum(role)];
        stats.peak_occupancy = @max(stats.peak_occupancy, lane.head.load(.acquire) - lane.tail.load(.acquire));
        while (lane.pop()) |point| {
            const before = self.orders.bytes;
            self.orders.binary(point);
            stats.records += 1;
            const encoded_bytes = self.orders.bytes - before;
            stats.bytes += encoded_bytes;
            if (point.site) |site| {
                const site_stats = &self.site_stats[@intFromEnum(role)][@intFromEnum(site)];
                site_stats.records += 1;
                site_stats.bytes += encoded_bytes;
                if (point.edge == .before) site_stats.before += 1 else site_stats.after += 1;
                if (point.value == null) site_stats.null_values += 1 else if (point.value.? == 0) site_stats.zero_values += 1;
                for (scan_sites, 0..) |scan_site, scan_index| {
                    if (site != scan_site or point.edge != .after) continue;
                    const scan = &self.scan_stats[@intFromEnum(role)][scan_index];
                    const value = point.value orelse {
                        self.histogram_invalid = true;
                        continue;
                    };
                    if (point.index >= scan.previous.len or value >= scan.values.len) {
                        self.histogram_invalid = true;
                        continue;
                    }
                    scan.observations += 1;
                    scan.values[value] += 1;
                    if (value == 0) scan.free_negatives += 1; // Both source state enums define free=0.
                    if (scan.previous[point.index]) |previous| {
                        scan.transitions[previous][value] += 1;
                        if (previous == value) scan.same_as_previous += 1 else scan.changed_from_previous += 1;
                    } else scan.first[value] += 1;
                    scan.previous[point.index] = @intCast(value);
                }
            }
            if (point.kind == .end) stats.operations += 1;
            if (point.site == .consumed_release) self.consumed_points += 1;
            if (point.site == .service_render_consumed) self.span_points += 1;
        }
        self.failed = self.failed or lane.incomplete() or self.serial_guard.failed.load(.acquire) or self.pair_guard.failed.load(.acquire);
        if (role == .worker) {
            for (self.facts[0..self.fact_count]) |fact| {
                self.workers.json(.{ .operation = self.next_operation[@intFromEnum(role)], .fact = fact });
                switch (fact) {
                    .clock => |sample| {
                        self.clock_facts += 1;
                        self.clocks.binary(serial.ClockEntry{ .sample = .{ .worker_operation = self.next_operation[@intFromEnum(role)], .stage = sample.stage, .job = sample.job, .value = sample.value, .available = sample.available, .error_code = sample.error_code } });
                    },
                    .completed => self.completed_jobs += 1,
                    .selected => |selected| {
                        if (self.prior_jobs[selected.slot] != 0 and self.prior_jobs[selected.slot] != selected.job) self.job_slot_reuses += 1;
                        self.prior_jobs[selected.slot] = selected.job;
                    },
                    else => {},
                }
            }
            self.fact_count = 0;
            self.failed = self.failed or self.fact_overflow;
        }
    }
    fn result(self: *Capture, role: order.Role, arguments: serial.Arguments, before: u64, after: u64, returned: ?u64, failure: ?anyerror) void {
        const code = serial.failureCode(failure) catch {
            self.failed = true;
            return;
        };
        const actual: serial.Operation = .{ .sequence = self.journal_writer.state.operations + 1, .role_operation = self.next_operation[@intFromEnum(role)], .arguments = arguments, .frame_before = before, .frame_after = after, .returned = if (failure == null) returned else null, .error_code = code };
        if (arguments.role() != role) self.failed = true;
        self.operations.json(.{ .role = @tagName(role), .operation = actual, .error_name = if (failure) |err| @errorName(err) else null });
        self.journal_writer.append(actual) catch {
            self.failed = true;
        };
    }
    fn finishSerial(self: *Capture) !void {
        if (self.serial_guard.failed.load(.acquire) or self.serial_guard.active.load(.acquire) != 0 or self.pair_mode or self.pair_guard.active() != 0 or self.pair_guard.failed.load(.acquire)) return error.NonSerialCapture;
        try self.journal_writer.finish();
        self.clocks.binary(serial.ClockEntry{ .terminal = self.clock_facts });
    }
    fn traceDrain(self: *Capture, owner: *music.MusicRuntime) void {
        // Attach/final drains are fixed macro boundaries too. Tick keeps the
        // serial guard held through its own drain and receipt maintenance.
        const own_guard = self.serial_guard.active.load(.acquire) == 0;
        if (own_guard) self.serial_guard.begin(.control);
        defer if (own_guard) self.serial_guard.end(.control);
        if (self.serial_guard.active.load(.acquire) != @intFromEnum(order.Role.control) + 1 or std.Thread.getCurrentId() != self.expected_threads[@intFromEnum(order.Role.control)]) self.failed = true;
        const batch = owner.copyAndDrainTraceV1(&self.trace_inputs, &self.trace_schedule) catch {
            self.failed = true;
            return;
        };
        self.maintenance.json(MaintenanceResult{ .operation = self.journal_writer.state.operations, .result = .{ .trace_drain = batch } });
        if (batch.input_begin != self.input_ordinal or batch.schedule_begin != self.schedule_ordinal or batch.inputs_dropped != 0 or batch.schedule_dropped != 0 or batch.counter_exhausted) self.failed = true;
        self.input_ordinal += batch.input_count;
        self.schedule_ordinal += batch.schedule_count;
        for (self.trace_inputs[0..batch.input_count]) |value| {
            self.inputs.binary(value);
            if (value.payload == .worker) self.accepted_worker_outcomes[@intFromEnum(value.payload.worker.state)] += 1;
        }
        for (self.trace_schedule[0..batch.schedule_count]) |value| {
            self.schedules.binary(value);
            if (value == .event and value.event.kind == .executed) {
                self.executed_commands += 1;
                if (serial.isTransitionContract(self.journal_writer.contract)) {
                    if (self.executed_count == self.executed.len) {
                        self.failed = true;
                    } else {
                        self.executed[self.executed_count] = value.event;
                        self.executed_count += 1;
                    }
                }
                if (value.event.planned_frame != value.event.executed_frame) self.mismatched_command_frames += 1;
            }
        }
    }
    fn samples(self: *Capture, values: []const f32) void {
        var bytes: [quantum * 2 * 4]u8 = undefined;
        for (values, 0..) |sample, i| {
            if (!std.math.isFinite(sample)) self.failed = true;
            std.mem.writeInt(u32, bytes[i * 4 ..][0..4], @bitCast(sample), .little);
        }
        self.pcm.write(bytes[0 .. values.len * 4]);
        self.pcm.rows += 1;
    }
    fn recordConsumeTarget(self: *Capture, actual: [4]u64, rendered_frames: u64, cursor: u64, epoch: u64, expected_frames: u64) !void {
        try verifyConsumeTargetValues(actual, rendered_frames, cursor, epoch, expected_frames);
        self.verified_consumption = .{ .per_source = actual, .cursor = cursor, .loop_epoch = epoch };
    }
    fn filesFailed(self: *Capture) bool {
        inline for (file_fields) |name| {
            @field(self, name).flush();
            if (@field(self, name).failed) return true;
        }
        return false;
    }
    fn persistedHash(dir: std.Io.Dir, name: []const u8) !struct { bytes: u64, sha256: [32]u8 } {
        const file = try dir.openFile(t.io, name, .{});
        defer file.close(t.io);
        var buffer: [32 * 1024]u8 = undefined;
        var offset: u64 = 0;
        var hash = sha.init(.{});
        while (true) {
            const count = try file.readPositionalAll(t.io, &buffer, offset);
            hash.update(buffer[0..count]);
            offset += count;
            if (count < buffer.len) break;
        }
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        return .{ .bytes = offset, .sha256 = digest };
    }
    fn manifest(self: *Capture, dir: std.Io.Dir, failure: ?anyerror) !void {
        const files_failed = self.filesFailed();
        // Exclusive creation and independently re-read file hashes. This is a
        // diagnostic terminal inventory, never a semantic publication marker.
        var output = try File.create(dir, "capture-manifest-v0.jsonl");
        defer output.close();
        var source_hash: [32]u8 = undefined;
        sha.hash(@embedFile("serial_replay_probe.zig"), &source_hash, .{});
        output.json(.{ .schema = "sme-semantic-owner-diagnostic-manifest-v0", .status = if (failure != null or self.failed or files_failed or self.histogram_invalid) "failed" else "serial_probe_passed", .public_complete = false, .replay_completed = false, .requested_target_frames = self.journal_writer.contract.target_frames, .verified_consumption = self.verified_consumption, .error_name = if (failure) |err| @errorName(err) else null, .capture_incomplete = self.failed, .file_write_failed = files_failed, .histogram_invalid = self.histogram_invalid, .source_sha256 = std.fmt.bytesToHex(source_hash, .lower), .frozen_predecessor_sha256 = "efa5889605f090b3393411052f26ec16983839c9004e219eb33ffd3dd0029249", .completed_state_publications = self.completed_jobs, .raw_clock_facts = self.clock_facts, .accepted_worker_outcomes_by_readiness_code = self.accepted_worker_outcomes, .worker_job_slot_reuses = self.job_slot_reuses });
        if (serial.isPairedContract(self.journal_writer.contract)) output.json(.{ .kind = "paired_qualification", .paired_operations = self.paired_count, .wrapper_interval_overlaps = self.actual_overlap_count, .owner_quantum_max = quantum, .paired_quantum_max = serial.paired_quantum, .test_only_forced_first_pair = self.actual_overlap_count != 0, .capture_bytes = @sizeOf(Capture), .admission_proof_bytes = @sizeOf(pair_admission.Proof), .canonical_pairs_do_not_claim_wall_clock_order = true });
        if (self.journal_writer.contract.macro_version == 4) output.json(.{ .kind = "paired_original_cue_transition_qualification", .source_frames = serial.recipe_transition_source_frames, .target_frames = serial.recipe_transition_target_frames, .actual_pair_counts = self.paired_transition_counts, .verified_pair_counts = self.verified_paired_transition, .waiting_transition_may_be_all_serial = true, .target_pairs_only_when_admitted = true, .whole_source_cue_interval_paired = false, .test_only_first_pair_hook_is_not_rt_timing_evidence = true });
        var inventory_failed = false;
        inline for (file_fields, file_names) |field, name| {
            const logical = &@field(self, field);
            if (logical.file == null) {
                output.json(.{ .kind = "file", .path = name, .diagnostic_disabled = true });
            } else if (persistedHash(dir, name)) |actual| {
                if (actual.bytes != logical.bytes or !std.mem.eql(u8, &actual.sha256, &logical.digest())) inventory_failed = true;
                output.json(.{ .kind = "file", .path = name, .bytes = actual.bytes, .sha256 = std.fmt.bytesToHex(actual.sha256, .lower), .logical_bytes = logical.bytes, .logical_sha256 = std.fmt.bytesToHex(logical.digest(), .lower), .matches_logical_bytes = actual.bytes == logical.bytes and std.mem.eql(u8, &actual.sha256, &logical.digest()), .rows = logical.rows, .write_failed = logical.failed });
            } else |err| {
                inventory_failed = true;
                output.json(.{ .kind = "file", .path = name, .hash_error = @errorName(err), .logical_bytes = logical.bytes });
            }
        }
        inline for (.{ order.Role.control, order.Role.render, order.Role.worker }) |role| {
            output.json(.{ .kind = "role", .role = @tagName(role), .stats = self.stats[@intFromEnum(role)] });
            inline for (std.meta.fields(order.Site)) |field| {
                const site: order.Site = @enumFromInt(field.value);
                const stats = self.site_stats[@intFromEnum(role)][field.value];
                if (stats.records != 0) output.json(.{ .kind = "site", .role = @tagName(role), .site = @tagName(site), .site_code = field.value, .stats = stats });
            }
            for (scan_sites, 0..) |site, index| {
                const stats = &self.scan_stats[@intFromEnum(role)][index];
                if (stats.observations == 0) continue;
                output.json(.{ .kind = "scan_histogram", .role = @tagName(role), .site = @tagName(site), .observations = stats.observations, .free_negatives = stats.free_negatives, .same_as_previous = stats.same_as_previous, .changed_from_previous = stats.changed_from_previous, .first = stats.first, .values = stats.values, .transitions = stats.transitions });
            }
        }
        output.json(.{ .kind = "diagnostic_inventory_terminal", .status = if (failure != null or self.failed or files_failed or self.histogram_invalid or inventory_failed) "failed" else "serial_probe_passed", .public_complete = false, .persisted_hashes_verified = !inventory_failed });
        output.flush();
        if (output.failed) return error.DiagnosticManifestWriteFailed;
        if (inventory_failed) return error.DiagnosticInventoryMismatch;
        if (self.histogram_invalid) return error.DiagnosticHistogramBounds;
    }
    fn destroy(self: *Capture) void {
        inline for (file_fields) |name| @field(self, name).close();
        a.destroy(self);
    }
};

const PairGate = struct {
    worker: *Worker,
    arrived: std.atomic.Value(bool) = .init(false),
    permit_decode: std.atomic.Value(bool) = .init(false),
    visited_peek: std.atomic.Value(bool) = .init(false),
    fn wait(self: *PairGate, flag: *std.atomic.Value(bool)) void {
        const began = std.Io.Clock.awake.now(t.io);
        while (!flag.load(.acquire)) {
            if (self.worker.state.load(.acquire) == .done) return;
            if (began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 30 * std.time.ns_per_s)
                @panic("isolated paired test hook timed out; live Worker retained until process abort");
            std.atomic.spinLoopHint();
        }
    }
    fn claimed(raw: *anyopaque, _: u64) void {
        const self: *PairGate = @ptrCast(@alignCast(raw));
        self.arrived.store(true, .release);
        self.wait(&self.permit_decode);
    }
    fn peek(raw: *anyopaque, _: u64) void {
        const self: *PairGate = @ptrCast(@alignCast(raw));
        if (self.visited_peek.swap(true, .acq_rel)) return;
        self.permit_decode.store(true, .release);
        // Test-only: actual decode is nested inside Render, during its first
        // Ring.peek hook before that peek reads PCM. Capture installs no per-sample evidence observer.
        const began = std.Io.Clock.awake.now(t.io);
        while (self.worker.state.load(.acquire) != .done) {
            if (began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 30 * std.time.ns_per_s)
                @panic("isolated paired test did not finish Worker");
            std.atomic.spinLoopHint();
        }
    }
};

const Worker = struct {
    const State = enum(u8) { idle, requested, done, stopping };
    owner: *music.MusicRuntime,
    capture: ?*Capture = null, // Mutated by host only while the Worker is idle.
    thread: ?std.Thread = null,
    session_started: @TypeOf(std.Io.Clock.awake.now(t.io)) = undefined,
    state: std.atomic.Value(State) = .init(.idle),
    returned: bool = false,
    failure: ?anyerror = null,
    fn run(self: *Worker) void {
        while (true) switch (self.state.load(.acquire)) {
            .stopping => return,
            .requested => {
                if (self.capture) |capture| _ = capture.begin(.worker);
                self.failure = null;
                self.returned = self.owner.workerOneV1() catch |err| blk: {
                    self.failure = err;
                    break :blk false;
                };
                if (self.capture) |capture| {
                    capture.end(.worker, self.failure);
                    capture.finishMacro(.worker);
                }
                self.state.store(.done, .release);
            },
            else => std.atomic.spinLoopHint(),
        };
    }
    fn one(self: *Worker) !bool {
        std.debug.assert(self.state.load(.acquire) == .idle);
        // Only thread-creation rollback can use this branch; no Worker has
        // entered yet. Once spawned, its identity owns every provider call.
        if (self.thread == null) return self.owner.workerOneV1();
        self.startOne();
        return self.finishOne(true);
    }
    fn startOne(self: *Worker) void {
        std.debug.assert(self.thread != null and self.state.load(.acquire) == .idle);
        self.state.store(.requested, .release);
    }
    fn finishOne(self: *Worker, record: bool) !bool {
        const began = std.Io.Clock.awake.now(t.io);
        while (self.state.load(.acquire) != .done) {
            const now = std.Io.Clock.awake.now(t.io);
            if (began.durationTo(now).nanoseconds > 30 * std.time.ns_per_s or
                self.session_started.durationTo(now).nanoseconds > 180 * std.time.ns_per_s)
                @panic("isolated semantic capture Worker timed out; aborting process without freeing a live Worker");
            std.atomic.spinLoopHint();
        }
        const returned = self.returned;
        const failure = self.failure;
        if (record) if (self.capture) |capture| {
            capture.drain(.worker);
            const frame = self.owner.renderer.renderFrame();
            capture.result(.worker, .worker, frame, frame, @intFromBool(returned), failure);
        };
        self.state.store(.idle, .release);
        if (failure) |err| return err;
        return returned;
    }
    fn join(self: *Worker) void {
        std.debug.assert(self.state.load(.acquire) == .idle);
        self.state.store(.stopping, .release);
        if (self.thread) |thread| thread.join();
    }
};

const Run = struct {
    control: *rt.ControlRuntime,
    renderer: *rt.RuntimeRenderer,
    owner: *music.MusicRuntime,
    provider: *music.BankSourceProviderV2,
    service: *streaming.Service,
    bank: music.MusicBankRefV1 = undefined,
    worker: Worker,
    capture: ?*Capture = null,
    attached: bool = false,
    start_request: u64 = 0,
    stop_request: u64 = 0,
    rejected_request: u64 = 0,
    transition_request: u64 = 0,
    fn create(bytes: []const u8) !*Run {
        var cleanup_transferred = false;
        const self = try a.create(Run);
        errdefer if (!cleanup_transferred) a.destroy(self);
        const provider = try music.BankSourceProviderV2.create(a, bytes, .{});
        errdefer if (!cleanup_transferred) provider.destroy() catch unreachable;
        const control = try rt.ControlRuntime.create(a);
        errdefer if (!cleanup_transferred) a.destroy(control);
        const renderer = try a.create(rt.RuntimeRenderer);
        errdefer if (!cleanup_transferred) a.destroy(renderer);
        renderer.initInPlace(control, 48_000);
        const owner = try music.MusicRuntime.createV1(a, control, renderer, .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = quantum, .snapshot_profile = .stream_direct_v1, .streaming_reservation = .release_profile, .seed = 26261021 });
        self.* = .{ .control = control, .renderer = renderer, .owner = owner, .provider = provider, .service = owner.owned_streaming.?, .worker = .{ .owner = owner } };
        cleanup_transferred = true;
        errdefer self.destroy() catch unreachable;
        self.worker.session_started = std.Io.Clock.awake.now(t.io);
        self.worker.thread = try std.Thread.spawn(.{}, Worker.run, .{&self.worker});
        const ticket = try owner.loadBankWithSourcesV2(bytes, provider.provider());
        for (0..64) |_| {
            _ = try self.worker.one();
            switch (try owner.pollLoad(ticket)) {
                .pending => {},
                .failed => return error.RealBankLoadFailed,
                .ready => |ready| {
                    self.bank = ready.bank;
                    try owner.acknowledgeLoad(ticket);
                    return self;
                },
            }
        }
        return error.RealBankLoadDeadline;
    }
    fn attach(self: *Run, capture: *Capture) !void {
        try t.expect(self.worker.state.load(.acquire) == .idle);
        try t.expectEqual(@as(u64, 1), self.service.next_generation);
        try t.expectEqual(@as(u64, 0), self.renderer.renderFrame());
        const token = try self.renderer.acquireDeviceQuiescence();
        defer self.renderer.releaseDeviceQuiescence(token) catch unreachable;
        const roles = capture.roles();
        try self.service.attachOrderSemanticSpanQuiescent(roles);
        self.control.prerequisite_order = roles.control;
        self.control.prerequisite_terminal_order = roles.render;
        self.renderer.prerequisite_order = roles.render;
        self.control.scheduled.prerequisite_order = roles;
        const epoch = self.owner.group_events.reset_epoch.load(.acquire);
        self.owner.group_events.order_control = .{ .collector = roles.control, .index = 0, .generation = epoch };
        self.owner.group_events.order_render = .{ .collector = roles.render, .index = 0, .generation = epoch };
        self.service.public_causal_worker_sink = .{ .context = capture, .emit = Capture.workerFact };
        capture.expected_threads = .{ self.owner.control_thread, self.owner.control_thread, self.owner.worker_thread.? };
        self.capture = capture;
        self.worker.capture = capture;
        self.attached = true;
        if (self.transitionEnabled()) try self.verifyAuthoredTransition();
        capture.receipts.json(.{ .kind = "capture_identity", .profile = if (capture.journal_writer.contract.macro_version == 4) "paired-original-cue-transition-v1" else if (capture.journal_writer.contract.macro_version == 3) "paired-stable-loop-v1" else "serial-exclusive-owner-v1", .macro_version = capture.journal_writer.contract.macro_version, .lifecycle = if (capture.journal_writer.contract.macro_version == 4) "original 384000-frame explore exit then 16384-frame tension; admitted stable Worker/Render pairs before request and where eligible after target entry; pending transition and lifecycle remain explicit SERIAL; canonical joint order is not wall-clock order" else if (capture.journal_writer.contract.macro_version == 3) "stable-loop paired Worker/Render; Control only at returned boundaries; canonical joint order is not wall-clock order" else if (self.transitionEnabled()) "fresh original four-stem first authored exit; separate target group; serial start-set_state-stop" else "fresh initial streams; start-stop only; no overlapping operations or external borrows", .raw_order_is_diagnostic_only = true, .bank_content_hash = self.provider.loaded.content_hash, .service_profile_hash = self.service.profile.hash(), .seed = self.owner.config.seed, .sample_rate = @as(u32, 48000), .quantum_frames = quantum, .loop_frames = loop_frames, .pcm_version = "f32le-v1", .public_complete = false, .native_target = @tagName(@import("builtin").cpu.arch), .compiler_version = @import("builtin").zig_version_string });
        // Clear only already-produced pre-capture diagnostic history by copying
        // it out. Source preparation is explicitly outside this capture window.
        capture.traceDrain(self.owner);
    }
    fn detach(self: *Run) !void {
        if (!self.attached) return;
        try t.expect(self.worker.state.load(.acquire) == .idle);
        const token = try self.renderer.acquireDeviceQuiescence();
        defer self.renderer.releaseDeviceQuiescence(token) catch unreachable;
        try self.service.detachOrderSemanticSpanQuiescent(self.capture.?.roles());
        self.service.public_causal_worker_sink = null;
        self.control.prerequisite_order = null;
        self.control.prerequisite_terminal_order = null;
        self.renderer.prerequisite_order = null;
        self.control.scheduled.prerequisite_order = null;
        self.owner.group_events.order_control = null;
        self.owner.group_events.order_render = null;
        for (&self.control.prepared_groups) |*group| group.terminal.prerequisite_order = null;
        self.worker.capture = null;
        self.capture = null;
        self.attached = false;
    }
    fn tick(self: *Run) !void {
        return self.tickWithLimit(rt.max_control_drain);
    }
    fn tickWithLimit(self: *Run, limit: u32) !void {
        const before = self.renderer.renderFrame();
        if (self.capture) |capture| _ = capture.begin(.control);
        defer if (self.capture) |capture| capture.finishMacro(.control);
        var failure: ?anyerror = null;
        const count = self.control.controlTickV1(limit) catch |err| blk: {
            failure = err;
            break :blk 0;
        };
        if (self.capture) |capture| {
            capture.end(.control, failure);
            capture.drain(.control);
            capture.result(.control, .{ .tick = .{ .limit = limit } }, before, self.renderer.renderFrame(), count, failure);
            capture.traceDrain(self.owner);
        }
        // A partial tick is recorded as the actual failed operation. No retry
        // or rollback can make it unexecuted. Cleanup remains separately owed.
        if (failure) |err| return err;
        try self.collectReceipts();
        try self.observeTargetEntry();
    }
    fn collectReceipts(self: *Run) !void {
        // Macro v1: one bounded drain through the actual null for each queue.
        // No expected outcome decides whether another poll is performed.
        var request_drained = false;
        for (0..(music.MusicRuntimeCapacityV1{}).receipt_slots + 1) |_| {
            const value = try self.owner.pollReceiptV1();
            if (self.capture) |capture| capture.maintenance.json(MaintenanceResult{ .operation = capture.journal_writer.state.operations, .result = .{ .request_poll = value } });
            const receipt = value orelse {
                request_drained = true;
                break;
            };
            if (self.capture) |capture| {
                try capture.trackReceipt(receipt);
                capture.receipts.json(.{ .kind = "request_receipt", .value = receipt });
                if (receipt.event == .terminal and receipt.event.terminal == .executed) {
                    if (receipt.ticket.request_id == self.start_request) capture.start_terminal = receipt.event.terminal.executed;
                    if (receipt.ticket.request_id == self.stop_request) capture.stop_terminal = receipt.event.terminal.executed;
                }
            }
        }
        if (!request_drained) return error.RequestReceiptDrainLimit;
        var phase_drained = false;
        for (0..music.resident_fill_hard_cut_v1.phase_receipt_slots + 1) |_| {
            const value = try self.owner.pollPhaseReceiptV1();
            if (self.capture) |capture| capture.maintenance.json(MaintenanceResult{ .operation = capture.journal_writer.state.operations, .result = .{ .phase_poll = value } });
            const receipt = value orelse {
                phase_drained = true;
                break;
            };
            if (self.capture) |capture| {
                capture.receipts.json(.{ .kind = "phase_receipt", .value = receipt });
                if (self.transitionEnabled()) {
                    if (capture.phase_count == capture.phases.len) return error.PhaseProofCapacity;
                    capture.phases[capture.phase_count] = receipt;
                    capture.phase_count += 1;
                }
            }
        }
        if (!phase_drained) return error.PhaseReceiptDrainLimit;
    }
    fn workerDrain(self: *Run) !void {
        for (0..streaming.release_profile.job_capacity + 1) |_| if (!try self.worker.one()) return;
        return error.WorkerQueueDidNotDrain;
    }
    fn pump(self: *Run) !void {
        try self.tick();
        try self.workerDrain();
        try self.tick();
    }
    fn render(self: *Run, frames: u32) !void {
        try t.expect(frames <= quantum);
        var output: [quantum * 2]f32 = undefined;
        const before = self.renderer.renderFrame();
        if (self.capture) |capture| _ = capture.begin(.render);
        defer if (self.capture) |capture| capture.finishMacro(.render);
        self.renderer.render(output[0 .. frames * 2], frames, 2);
        if (self.capture) |capture| {
            capture.end(.render, null);
            capture.drain(.render);
            capture.result(.render, .{ .render = .{ .frames = frames, .channels = 2 } }, before, self.renderer.renderFrame(), null, null);
            capture.samples(output[0 .. frames * 2]);
        }
        try t.expectEqual(before + frames, self.renderer.renderFrame());
        try self.observeSourceExit();
    }
    fn pairEligible(self: *Run, frames: u32) bool {
        _ = pair_admission.check(self.owner, self.renderer, self.service, frames) catch return false;
        return true;
    }
    fn renderWorkerPair(self: *Run, frames: u32, concurrent: bool) !void {
        const before = try pair_admission.check(self.owner, self.renderer, self.service, frames);
        try t.expectError(error.PairAdmissionRejected, pair_admission.check(self.owner, self.renderer, self.service, 0));
        try t.expectEqual(before.render_frame, self.renderer.renderFrame());
        const capture = self.capture.?;
        if (!serial.isPairedContract(capture.journal_writer.contract) or capture.pair_mode or capture.serial_guard.active.load(.acquire) != 0) return error.UnsupportedPairedRecipe;
        const frame = self.renderer.renderFrame();
        const worker_operation = capture.next_operation[@intFromEnum(order.Role.worker)] + 1;
        try capture.pair_guard.beginPair();
        capture.pair_mode = true;
        var output: [quantum * 2]f32 = undefined;
        var returned = false;
        var failure: ?anyerror = null;
        var gate: PairGate = .{ .worker = &self.worker };
        // First captured pair has a deterministic test-only interleaving.
        const force = concurrent and capture.paired_count == 0;
        const first_ring = before.sources[0].ring;
        if (force) {
            self.service.test_worker_hook = .{ .context = &gate, .call = PairGate.claimed };
            first_ring.test_peek_hook = .{ .context = &gate, .call = PairGate.peek };
        }
        if (concurrent) {
            self.worker.startOne();
            if (force) gate.wait(&gate.arrived);
        }
        _ = capture.begin(.render);
        self.renderer.render(output[0 .. frames * 2], frames, 2);
        capture.end(.render, null);
        capture.finishMacro(.render);
        if (force) {
            // Also release a Worker if Render legitimately never called peek.
            gate.permit_decode.store(true, .release);
        }
        if (!concurrent) self.worker.startOne();
        returned = self.worker.finishOne(false) catch |err| blk: {
            failure = err;
            break :blk false;
        };
        if (force) {
            self.service.test_worker_hook = null;
            first_ring.test_peek_hook = null;
        }
        const overlap = capture.pair_guard.finishPair() catch |err| {
            capture.pair_mode = false;
            return err;
        };
        capture.pair_mode = false;
        var selected: u64 = 0;
        var completed: u64 = 0;
        for (capture.facts[0..capture.fact_count]) |fact| switch (fact) {
            .selected => |value| {
                if (selected != 0) return error.MultiplePairJobs;
                selected = value.job;
            },
            .completed => |value| {
                if (completed != 0) return error.MultiplePairCompletions;
                completed = value.job;
            },
            else => {},
        };
        // Both real calls have returned. Only now one host consumes either
        // lane or writes shared files. The joint tag defines canonical effects.
        capture.drain(.render);
        capture.drain(.worker);
        capture.result(.render, .{ .worker_render = .{ .frames = frames, .channels = 2, .worker_operation = worker_operation } }, frame, self.renderer.renderFrame(), @intFromBool(returned), failure);
        capture.samples(output[0 .. frames * 2]);
        if (failure) |err| return err;
        try t.expect(returned and selected != 0 and selected == completed);
        const decoded = for (self.service.jobs) |*job| {
            if (job.state.load(.acquire) == .completed and job.descriptor.job == selected) break job;
        } else return error.MissingPairDecode;
        try t.expect(decoded.outcome == .ready and decoded.failure == .none);
        try pair_admission.checkAfter(self.owner, self.renderer, self.service, frames, before);
        capture.paired_count += 1;
        capture.actual_overlap_count += @intFromBool(overlap);
        if (capture.journal_writer.contract.macro_version == 4) {
            if (before.segment == try music.hashName("explore-loop")) {
                // Waiting for an authored exit is outside stable-pair admission.
                try t.expectEqual(@as(u64, 0), self.transition_request);
                capture.paired_transition_counts.source_pairs_before_transition_request += 1;
            } else {
                try t.expectEqual(try music.hashName("tension-loop"), before.segment);
                try t.expect(capture.target_entry_seen and self.transition_request != 0);
                capture.paired_transition_counts.target_stable_pairs += 1;
            }
        }
        if (force) try t.expect(overlap and gate.arrived.load(.acquire) and gate.visited_peek.load(.acquire));
        capture.maintenance.json(MaintenanceResult{ .operation = capture.journal_writer.state.operations, .result = .{ .paired = .{ .pair = capture.paired_count, .frame_before = frame, .frame_after = self.renderer.renderFrame(), .selected_job = selected, .completed_job = completed } } });
        try self.observeSourceExit();
    }
    fn playbackStep(self: *Run, frames: u32) !void {
        if (serial.isPairedContract(self.capture.?.journal_writer.contract)) {
            try self.tick();
            if (self.pairEligible(frames)) {
                try self.renderWorkerPair(frames, true);
                try self.workerDrain();
                try self.tick();
            } else {
                // Admission is unchanged. Pending transitions, lifecycle work,
                // or absent queued decode produce explicit ordinary SERIAL rows.
                try self.workerDrain();
                try self.tick();
                try self.render(frames);
                try self.tick();
            }
        } else {
            try self.pump();
            try self.render(frames);
            try self.tick();
        }
    }
    fn request(self: *Run, arguments: serial.Arguments) !void {
        try arguments.validate();
        if (arguments != .start and arguments != .stop and arguments != .set_state) return error.UnsupportedRequest;
        const capture = self.capture.?;
        const before = self.renderer.renderFrame();
        _ = capture.begin(.control);
        defer capture.finishMacro(.control);
        var failure: ?anyerror = null;
        const ticket: ?music.MusicRequestTicketV1 = (switch (arguments) {
            .start => |value| self.owner.start(self.bank, @enumFromInt(value.state)),
            .stop => self.owner.submitV1(self.bank, .{ .stop = .emergency_ramp }),
            .set_state => |value| self.owner.submitV1(self.bank, .{ .set_state = .{ .state = @enumFromInt(value.state), .priority = value.priority } }),
            else => unreachable,
        }) catch |err| blk: {
            failure = err;
            break :blk null;
        };
        capture.end(.control, failure);
        capture.drain(.control);
        capture.result(.control, arguments, before, self.renderer.renderFrame(), if (ticket) |value| value.request_id else null, failure);
        if (failure) |err| return err;
        try capture.trackTicket(ticket.?);
        switch (arguments) {
            .start => self.start_request = ticket.?.request_id,
            .stop => self.stop_request = ticket.?.request_id,
            .set_state => |value| if (value.state == std.math.maxInt(u64)) {
                self.rejected_request = ticket.?.request_id;
            } else {
                self.transition_request = ticket.?.request_id;
            },
            else => unreachable,
        }
    }
    fn verifyAuthoredTransition(self: *Run) !void {
        const tables = self.provider.loaded.tables;
        const rule = for (tables.transitions) |value| {
            if (value.key.id == try music.hashName("explore-to-tension")) break value;
        } else return error.MissingAuthoredTransition;
        try t.expect(rule.sync == .authored_exit_cue and rule.fallback == .reject and rule.fill == std.math.maxInt(u32) and rule.fade_ticks == 0 and rule.overlap_frames == 0 and rule.paths.count == 1);
        const path = tables.transition_paths[rule.paths.first];
        try t.expect(path.handoff == .hard_cut and path.fill == std.math.maxInt(u32) and path.source_exit == rule.source_exit and path.target_entry == rule.target_entry);
        const source = tables.cues[path.source_exit];
        const target = tables.cues[path.target_entry];
        try t.expect(source.key.id == try music.hashName("explore-exit") and source.kind == .exit and source.frame == loop_frames and source.tick == 15360);
        try t.expect(target.key.id == try music.hashName("tension-entry") and target.kind == .entry and target.frame == 0);
        try t.expect(tables.segments[source.segment].key.id == try music.hashName("explore-loop") and tables.segments[target.segment].key.id == try music.hashName("tension-loop"));
    }
    fn transitionEnabled(self: *Run) bool {
        return self.capture != null and serial.isTransitionContract(self.capture.?.journal_writer.contract);
    }
    fn groupProof(self: *Run, stage: ?@FieldType(SourceObservation, "stage"), expected_segment: u64) !GroupProof {
        const handle = self.owner.active_group orelse return error.MissingActiveGroup;
        const group = self.renderer.musicGroup(handle) orelse return error.MissingRenderedGroup;
        try t.expectEqual(expected_segment, group.segment);
        try t.expect(group.layer_count == 4 and group.prepared.emergency == null and !group.paused and !group.degraded and !group.fault_reported);
        try t.expect(group.prepared.gain == 1 and group.prepared.ramp_frames == 0 and group.gain_current == 1);
        try t.expect(group.source_incarnation == 1 and group.mutation_epoch == 1 and group.prepared.start_cursor == 0 and group.prepared.start_loop_epoch == 0);
        try t.expectEqual(self.renderer.renderFrame() - group.start_render_frame, group.rendered_frames);
        try t.expectEqual(group.rendered_frames % loop_frames, group.cursor);
        try t.expectEqual(group.rendered_frames / loop_frames, group.loop_epoch);
        const tables = self.provider.loaded.tables;
        const segment = for (tables.segments) |value| {
            if (value.key.id == expected_segment) break value;
        } else return error.MissingAuthoredSegment;
        try t.expectEqual(@as(u32, 4), segment.layers.count);
        const clock = self.owner.generation.?.transport;
        try t.expect(clock.anchor_render == group.start_render_frame and clock.anchor_elapsed == 0 and !clock.paused);
        try t.expectEqual(group.rendered_frames, try clock.elapsedAt(self.renderer.renderFrame()));
        var result: GroupProof = .{ .group = handle, .segment = group.segment, .start_frame = group.start_render_frame, .rendered_frames = group.rendered_frames, .cursor = group.cursor, .loop_epoch = group.loop_epoch, .streams = undefined, .assets = undefined, .per_source = undefined, .transport_epoch = clock.transport_epoch, .device_epoch = clock.device_epoch };
        for (group.layers[0..4], 0..) |layer, ordinal| {
            try t.expect(group.prepared.layers[ordinal].required);
            const source = layer.stream() orelse return error.NotRealStream;
            const stream_handle = try self.service.handleForSource(source);
            const authored = tables.layers[segment.layers.first + ordinal];
            const sound = tables.sounds[authored.sound];
            try t.expect(authored.required == 1 and source.identity.asset == sound.key.id);
            try t.expectEqualSlices(u8, &sound.audio_hash, &source.identity.encoded_hash);
            try t.expect(source.identity.stream_generation == stream_handle.generation and source.identity.start_cursor == 0 and source.identity.start_loop_epoch == 0);
            try t.expectEqual(self.bank.asset_generation, source.identity.asset_generation);
            try t.expectEqual(clock.transport_epoch, source.identity.transport_epoch);
            try t.expect(source.ring.gated and source.ring.order_render == null and source.ring.consume_observer == null and source.ring.order_control != null and !source.ring.stopped.load(.acquire));
            try t.expectEqual(loop_frames, source.identity.frame_count);
            try t.expect(source.identity.loop != null and source.identity.loop.?.start == 0 and source.identity.loop.?.end == loop_frames);
            const consumed = source.ring.consumed.load(.acquire);
            const visible = source.ring.visible_produced.load(.acquire);
            const produced = source.ring.produced.load(.acquire);
            try t.expectEqual(group.rendered_frames, consumed);
            try t.expect(consumed <= visible and visible <= produced and produced - consumed <= source.ring.capacity_frames);
            for (result.streams[0..ordinal], result.assets[0..ordinal]) |previous, asset| try t.expect(previous.index != stream_handle.index and asset != source.identity.asset);
            result.streams[ordinal] = stream_handle;
            result.assets[ordinal] = source.identity.asset;
            result.per_source[ordinal] = consumed;
            if (stage) |value| self.capture.?.maintenance.json(MaintenanceResult{ .operation = self.capture.?.journal_writer.state.operations, .result = .{ .source = .{ .stage = value, .ordinal = @intCast(ordinal), .group = handle, .stream = stream_handle, .identity = source.identity, .consumed = consumed } } });
        }
        return result;
    }
    fn observeSourceExit(self: *Run) !void {
        if (!self.transitionEnabled() or self.capture.?.source_exit != null) return;
        const handle = self.owner.active_group orelse return;
        const group = self.renderer.musicGroup(handle) orelse return;
        if (group.segment != try music.hashName("explore-loop")) return;
        if (group.rendered_frames > loop_frames) return error.MissedFirstAuthoredExit;
        if (group.rendered_frames != loop_frames) return;
        const actual = try self.groupProof(.source_exit, try music.hashName("explore-loop"));
        try t.expectEqual(actual.start_frame + loop_frames, self.renderer.renderFrame());
        self.capture.?.source_exit = actual;
        self.capture.?.maintenance.json(MaintenanceResult{ .operation = self.capture.?.journal_writer.state.operations, .result = .{ .source_boundary = actual } });
    }
    fn oldStreamsClosed(self: *Run, source: GroupProof) bool {
        for (source.streams) |handle| {
            const slot = &self.service.slots[handle.index];
            if (slot.occupied and slot.generation == handle.generation) return false;
        }
        for (self.owner.retired_groups) |entry| if (entry) |handle| if (handle.eql(source.group)) return false;
        return self.renderer.musicGroup(source.group) == null;
    }
    fn verifyTransition(self: *Run) !TransitionProof {
        const capture = self.capture.?;
        const source = capture.source_exit orelse return error.MissingFirstExitProof;
        const target = try self.groupProof(null, try music.hashName("tension-loop"));
        try t.expect(!source.group.eql(target.group));
        try verifyConsumeTargetValues(source.per_source, source.rendered_frames, source.cursor, source.loop_epoch, loop_frames);
        try verifyConsumeTargetValues(target.per_source, target.rendered_frames, target.cursor, target.loop_epoch, serial.recipe_transition_target_frames);
        const phase = try capture.executedFor(self.transition_request);
        try t.expectEqual(source.start_frame + loop_frames, phase.effective_frame);
        try t.expectEqual(phase.effective_frame, target.start_frame);
        try t.expect(phase.outcome == .executed and phase.token.transport_epoch.value() == source.transport_epoch);
        var matching_phases: usize = 0;
        for (capture.phases[0..capture.phase_count]) |actual| if (std.meta.eql(actual, phase)) {
            matching_phases += 1;
        };
        try t.expectEqual(@as(usize, 1), matching_phases);
        var executed: [2]bool = @splat(false);
        for (capture.executed[0..capture.executed_count]) |event| {
            if (event.plan_id != phase.token.plan_id.value()) continue;
            try t.expect(event.command_id >= 1 and event.command_id <= 2);
            const index: usize = @intCast(event.command_id - 1);
            try t.expect(!executed[index]);
            try t.expect(event.plan_epoch == phase.token.plan_epoch.value() and event.phase_id == phase.token.phase_id.value());
            try t.expect(event.planned_frame == phase.effective_frame and event.executed_frame == phase.effective_frame and event.result == .success);
            executed[index] = true;
        }
        try t.expect(executed[0] and executed[1]);
        const rejected = capture.tracked(self.rejected_request) orelse return error.MissingRejectedTicket;
        try t.expect(rejected.accepted == 1 and rejected.terminal != null and rejected.terminal.?.event == .terminal and rejected.terminal.?.event.terminal == .rejected and rejected.terminal.?.event.terminal.rejected == .invalid_state);
        try t.expect(self.rejected_request != 0 and self.rejected_request < self.transition_request);
        const status = try self.owner.snapshotV1();
        try t.expectEqual(try music.hashName("tension"), status.committed_state.value());
        try t.expectEqual(target.segment, status.committed_segment.value());
        try t.expectEqual(target.segment, self.owner.rendering_segment);
        try t.expectEqual(@as(u64, 0), status.stream_fault_count);
        try t.expect(self.owner.state == .playing and self.owner.active_source_incarnation == 1 and self.owner.confirmed_fill == null);
        const clock = self.owner.generation.?.transport;
        try t.expect(clock.anchor_render == phase.effective_frame and clock.anchor_elapsed == 0 and !clock.paused);
        try t.expect(clock.transport_epoch == source.transport_epoch and clock.device_epoch == source.device_epoch);
        try t.expectEqual(target.rendered_frames, try clock.elapsedAt(self.renderer.renderFrame()));
        for (source.streams, source.assets) |old, asset| for (target.streams, target.assets) |new, next_asset| try t.expect(!std.meta.eql(old, new) and old.generation != new.generation and asset != next_asset);
        try t.expect(self.oldStreamsClosed(source));
        return .{ .source = source, .target = target, .rejected_request = self.rejected_request, .transition_request = self.transition_request, .phase = phase, .old_streams_closed = true, .clock_anchor_render = clock.anchor_render, .clock_elapsed = try clock.elapsedAt(self.renderer.renderFrame()) };
    }
    fn verifyPairedTransition(self: *Run) !void {
        const capture = self.capture.?;
        if (capture.journal_writer.contract.macro_version != 4) return;
        const counts = capture.paired_transition_counts;
        try t.expect(counts.source_pairs_before_transition_request > 0);
        // The unchanged admission may reject every target interval. Count only
        // admitted real pairs, never claim a paired wait or whole-cue overlap.
        try t.expectEqual(capture.paired_count, counts.source_pairs_before_transition_request + counts.target_stable_pairs);
        const proof = capture.verified_transition orelse return error.MissingTransitionVerification;
        try t.expectEqual(serial.recipe_transition_source_frames, proof.source.rendered_frames);
        try t.expectEqual(proof.source.start_frame + serial.recipe_transition_source_frames, proof.phase.effective_frame);
        capture.verified_paired_transition = counts;
        capture.maintenance.json(MaintenanceResult{ .operation = capture.journal_writer.state.operations, .result = .{ .paired_transition = counts } });
    }
    fn observeTargetEntry(self: *Run) !void {
        if (!self.transitionEnabled() or self.capture.?.target_entry_seen) return;
        const handle = self.owner.active_group orelse return;
        const group = self.renderer.musicGroup(handle) orelse return;
        if (group.segment != try music.hashName("tension-loop")) return;
        const source = self.capture.?.source_exit orelse return error.MissingFirstExitProof;
        const target = try self.groupProof(.target_entry, try music.hashName("tension-loop"));
        const phase = try self.capture.?.executedFor(self.transition_request);
        try t.expectEqual(source.start_frame + loop_frames, target.start_frame);
        try t.expectEqual(target.start_frame, phase.effective_frame);
        try t.expect(target.rendered_frames > 0 and target.rendered_frames <= quantum);
        self.capture.?.target_entry_seen = true;
        self.capture.?.maintenance.json(MaintenanceResult{ .operation = self.capture.?.journal_writer.state.operations, .result = .{ .target_boundary = target } });
    }
    fn semanticShape(self: *Run) !void {
        try t.expect(!self.service.replay_mode and self.service.prerequisite_order_mode == .semantic_span);
        try t.expect(self.service.public_causal_consumed_sink == null);
        for (self.service.slots) |*slot| if (slot.occupied) {
            try t.expect(slot.pcm_ring.order_render == null and slot.pcm_ring.consume_observer == null);
        };
    }
    fn inspectPlaying(self: *Run) !u64 {
        return self.inspectPlayingMode(false);
    }
    fn inspectPlayingMode(self: *Run, clock_replay: bool) !u64 {
        const handle = self.owner.active_group orelse return error.MissingActiveGroup;
        const group = self.renderer.musicGroup(handle) orelse return error.MissingRenderedGroup;
        try t.expectEqual(@as(u16, 4), group.layer_count);
        try t.expect(group.prepared.emergency == null and !group.paused and group.source_incarnation == 1);
        for (group.prepared.layers[0..4]) |layer| try t.expect(layer.required);
        try t.expect(!self.service.replay_mode and (self.service.offline_causal_replay != null) == clock_replay);
        try t.expect(self.service.public_causal_consumed_sink == null);
        var identities: [4]streaming.Handle = undefined;
        for (group.layers[0..4], 0..) |layer, ordinal| {
            const source = layer.stream() orelse return error.NotRealStream;
            const stream_handle = try self.service.handleForSource(source);
            identities[ordinal] = stream_handle;
            for (identities[0..ordinal]) |previous| try t.expect(previous.index != stream_handle.index);
            const ring = source.ring;
            try t.expect(ring.gated and ring.order_render == null and ring.consume_observer == null);
            try t.expect(ring.order_control != null and !ring.stopped.load(.acquire));
            try t.expectEqual(@as(u8, 1), ring.channels);
            try t.expectEqual(loop_frames, source.identity.frame_count);
            try t.expectEqual(@as(u64, 0), source.identity.loop.?.start);
            try t.expectEqual(loop_frames, source.identity.loop.?.end);
            const consumed = ring.consumed.load(.acquire);
            const produced = ring.produced.load(.acquire);
            try t.expectEqual(group.rendered_frames, consumed);
            try t.expect(consumed <= ring.visible_produced.load(.acquire) and ring.visible_produced.load(.acquire) <= produced);
            try t.expect(produced - consumed <= ring.capacity_frames);
        }
        try t.expectEqual(group.rendered_frames % loop_frames, group.cursor);
        try t.expectEqual(group.rendered_frames / loop_frames, group.loop_epoch);
        try t.expectEqual(@as(u64, 0), (try self.owner.snapshotV1()).stream_fault_count);
        return group.rendered_frames;
    }
    fn verifyConsumeTarget(self: *Run, expected_frames: u64) !void {
        const rendered_frames = try self.inspectPlayingMode(true);
        const handle = self.owner.active_group orelse return error.MissingActiveGroup;
        const group = self.renderer.musicGroup(handle) orelse return error.MissingRenderedGroup;
        var actual: [4]u64 = undefined;
        for (group.layers[0..4], 0..) |layer, i| {
            const source = layer.stream() orelse return error.NotRealStream;
            actual[i] = source.ring.consumed.load(.acquire);
        }
        try self.capture.?.recordConsumeTarget(actual, rendered_frames, group.cursor, group.loop_epoch, expected_frames);
    }
    fn destroy(self: *Run) !void {
        // Error paths can reach this before the normal stop settles. Detach
        // under genuine exclusion, then complete real ordinary shutdown anyway.
        try self.detach();
        try self.owner.shutdown();
        for (0..128) |_| {
            try self.pump();
            try self.render(quantum);
            try self.pump();
            const report = self.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            // No operation can enter the now-retired owner. This real join is
            // required even though the final worker_busy value was false.
            self.worker.join();
            try t.expectEqual(@as(u64, 0), report.sample_leases);
            try t.expectEqual(@as(u64, 0), report.live_instances);
            try t.expectEqual(self.provider.counts.opened, self.provider.counts.closed);
            try t.expectEqual(@as(usize, 0), self.provider.counts.live);
            try self.provider.destroy();
            a.destroy(self.renderer);
            a.destroy(self.control);
            a.destroy(self);
            return;
        }
        return error.OwnerDidNotDrain;
    }
};

fn exerciseRun(capture: *Capture, bytes: []const u8, target_consumes: u64, poison: bool, start_rejections: bool) !void {
    if (!order.supported_target) return error.SkipZigTest;
    const run = try Run.create(bytes);
    var destroyed = false;
    defer if (!destroyed) run.destroy() catch unreachable;
    try run.attach(capture);
    if (capture.journal_writer.contract.macro_version == 3) {
        try t.expectError(error.PairAdmissionRejected, pair_admission.check(run.owner, run.renderer, run.service, 32));
        try t.expectEqual(@as(u64, 0), run.renderer.renderFrame());
    }
    const start: serial.Arguments = .{ .start = .{ .state = (try music.MusicStateId.fromName("explore")).value() } };
    if (start_rejections) {
        // Real API rejection before ingress allocation: find() returns
        // InvalidMusicGraph for this absent nonzero state identity.
        try t.expectError(error.InvalidMusicGraph, run.request(.{ .start = .{ .state = std.math.maxInt(u64) } }));
    }
    try run.request(start);
    if (capture.journal_writer.contract.macro_version == 3) try t.expectError(error.PairAdmissionRejected, pair_admission.check(run.owner, run.renderer, run.service, 32));
    // The first accepted start remains queued. A second start is rejected by
    // the real owner admission check; no state mutation/injected error is used.
    if (start_rejections) try t.expectError(error.InvalidState, run.request(start));
    var started = false;
    for (0..serial.recipe_startup_cycles) |_| {
        try run.pump();
        try run.render(quantum);
        try run.tick();
        if (capture.start_terminal != null and run.owner.active_group != null) {
            started = true;
            break;
        }
    }
    try t.expect(started);
    var successful = try run.inspectPlaying();
    if (poison) {
        // Recording fails permanently; original audio and operation results
        // still run to the same requested consume count and genuine stop.
        capture.control.collector.invalidateSource();
    }
    var playback_steps: u64 = 0;
    while (successful < target_consumes) {
        if (playback_steps >= target_consumes / (if (capture.journal_writer.contract.macro_version == 3) serial.paired_quantum else quantum) + 2) return error.PlaybackStepBudget;
        playback_steps += 1;
        const paired = capture.journal_writer.contract.macro_version == 3;
        const step_quantum: u32 = if (paired) serial.paired_quantum else quantum;
        const frames: u32 = @intCast(@min(step_quantum, target_consumes - successful));
        try run.playbackStep(frames);
        const after = try run.inspectPlaying();
        try t.expectEqual(successful + frames, after); // No stalled or dropped frame.
        successful = after;
    }
    if (capture.journal_writer.contract.macro_version == 3) try t.expect(capture.paired_count > 0 and capture.actual_overlap_count > 0);
    try t.expectEqual(target_consumes, successful);
    const playback_memory = run.service.memory();
    const handle = run.owner.active_group.?;
    const group = run.renderer.musicGroup(handle).?;
    var actual_consumes: [4]u64 = undefined;
    for (group.layers[0..4], 0..) |layer, ordinal| {
        const source = layer.stream().?;
        const stream_handle = try run.service.handleForSource(source);
        const consumed = source.ring.consumed.load(.acquire);
        actual_consumes[ordinal] = consumed;
        capture.receipts.json(.{ .kind = "before_stop_source", .prepared_layer_ordinal = ordinal, .stream = stream_handle, .identity = source.identity, .successful_consumes = consumed, .storage_wraps = consumed / source.ring.capacity_frames, .cursor = group.cursor, .loop_epoch = group.loop_epoch });
        if (target_consumes >= 480_000) try t.expect(consumed / source.ring.capacity_frames >= 58);
    }
    try capture.recordConsumeTarget(actual_consumes, group.rendered_frames, group.cursor, group.loop_epoch, target_consumes);
    try run.request(.{ .stop = .emergency_ramp });
    if (capture.journal_writer.contract.macro_version == 3) try t.expectError(error.PairAdmissionRejected, pair_admission.check(run.owner, run.renderer, run.service, 32));
    var stopped = false;
    for (0..serial.recipe_stop_cycles) |_| {
        try run.pump();
        try run.render(quantum);
        try run.tick();
        var occupied: usize = 0;
        for (run.service.slots) |slot| occupied += @intFromBool(slot.occupied);
        if (capture.stop_terminal != null and run.renderer.activeVoiceCount() == 0 and occupied == 0 and run.service.publication_head.load(.acquire) == run.service.publication_tail.load(.acquire)) {
            stopped = true;
            break;
        }
    }
    try t.expect(stopped);
    capture.traceDrain(run.owner);
    try t.expectEqual(@as(u64, 0), capture.consumed_points);
    try t.expect(capture.span_points > 0 and capture.clock_facts > 0 and capture.completed_jobs > 0);
    try t.expect(capture.executed_commands >= 2);
    try t.expectEqual(@as(u64, 0), capture.mismatched_command_frames);
    try t.expectEqual(poison, capture.failed);
    try t.expect(!capture.filesFailed());
    const observed_frames = run.renderer.renderFrame();
    const actual_order_bytes = capture.orders.bytes;
    const projected_order_bytes_10s = (actual_order_bytes * 480_000 + successful - 1) / successful;
    std.debug.print("semantic owner capture: consumes/source={d} render_frames={d} jobs={d} job_slot_reuses={d} clock_facts={d} pcm_bytes={d} pcm_f32le_v1_sha256={s} schedule_rows={d} order_bytes={d} projected_order_bytes_for_10s={d} queue_bytes={d} service_pcm_capacity={d} incomplete={any}\n", .{ successful, observed_frames, capture.completed_jobs, capture.job_slot_reuses, capture.clock_facts, capture.pcm.bytes, std.fmt.bytesToHex(capture.pcm.digest(), .lower), capture.schedules.rows, actual_order_bytes, projected_order_bytes_10s, @sizeOf(@TypeOf(capture.control)) + @sizeOf(@TypeOf(capture.render)) + @sizeOf(@TypeOf(capture.worker)), playback_memory.pcm_capacity_bytes, capture.failed });
    inline for (.{ order.Role.control, order.Role.render, order.Role.worker }) |role| {
        const stats = capture.stats[@intFromEnum(role)];
        std.debug.print("  {s}: operations={d} records={d} bytes={d} peak_queue={d}\n", .{ @tagName(role), stats.operations, stats.records, stats.bytes, stats.peak_occupancy });
    }
    try capture.finishSerial();
    try run.destroy();
    destroyed = true;
}

fn exerciseTransition(capture: *Capture, bytes: []const u8) !void {
    if (!order.supported_target) return error.SkipZigTest;
    if (!serial.isTransitionContract(capture.journal_writer.contract)) return error.UnsupportedTransitionRecipe;
    const paired = serial.isPairedContract(capture.journal_writer.contract);
    const step_quantum: u32 = if (paired) serial.paired_quantum else quantum;
    const run = try Run.create(bytes);
    var destroyed = false;
    defer if (!destroyed) run.destroy() catch unreachable;
    try run.attach(capture);
    if (paired) try t.expect(!run.pairEligible(serial.paired_quantum));
    const explore: serial.Arguments = .{ .start = .{ .state = try music.hashName("explore") } };
    try run.request(explore);
    if (paired) try t.expect(!run.pairEligible(serial.paired_quantum));
    for (0..serial.recipe_startup_cycles) |_| {
        try run.pump();
        try run.render(quantum);
        try run.tick();
        if (capture.start_terminal != null and run.owner.active_group != null) break;
    }
    _ = try capture.executedFor(run.start_request);
    var successful = try run.inspectPlaying();
    var stable_steps: u64 = 0;
    while (successful < serial.recipe_target_frames) {
        if (stable_steps >= serial.recipe_target_frames / step_quantum + 2) return error.PlaybackStepBudget;
        stable_steps += 1;
        const frames: u32 = @intCast(@min(step_quantum, serial.recipe_target_frames - successful));
        const before = run.renderer.renderFrame();
        try run.playbackStep(frames);
        const actual_frames = run.renderer.renderFrame() - before;
        try t.expectEqual(@as(u64, frames), actual_frames);
        const actual = try run.inspectPlaying();
        try t.expectEqual(successful + actual_frames, actual);
        successful = actual;
    }
    if (paired) {
        // Positive qualification belongs to this initial stable interval. The
        // original cue remains 384000; no pending-transition pair is promised.
        try t.expect(capture.paired_transition_counts.source_pairs_before_transition_request > 0);
        try t.expectEqual(capture.paired_count, capture.paired_transition_counts.source_pairs_before_transition_request);
        try t.expect(capture.actual_overlap_count > 0);
    }
    // Synchronous start rejection allocates no ticket. Unknown nonzero state
    // through submitV1 DOES allocate a ticket, then Control rejects it. Consume
    // that real accepted+terminal pair before submitting a distinct valid ticket.
    try t.expectError(error.InvalidState, run.request(explore));
    try run.request(.{ .set_state = .{ .state = std.math.maxInt(u64), .priority = 0 } });
    try run.tick();
    const rejected = capture.tracked(run.rejected_request) orelse return error.MissingRejectedTicket;
    try t.expect(rejected.accepted == 1 and rejected.terminal != null);
    try t.expect(rejected.terminal.?.event.terminal == .rejected and rejected.terminal.?.event.terminal.rejected == .invalid_state);
    try run.request(.{ .set_state = .{ .state = try music.hashName("tension"), .priority = 0 } });
    if (paired) try t.expect(!run.pairEligible(serial.paired_quantum));
    var steps: u64 = 0;
    var target_consumed: u64 = 0;
    while (target_consumed < serial.recipe_transition_target_frames) {
        if (steps >= serial.recipe_transition_total_frames / step_quantum + 2) return error.PlaybackStepBudget;
        steps += 1;
        // Do not cross either required consumption boundary. At the exact
        // source exit, the next render executes the real target entry.
        const remaining = if (successful < loop_frames) loop_frames - successful else serial.recipe_transition_target_frames - target_consumed;
        const frames: u32 = @intCast(@min(step_quantum, remaining));
        const before = run.renderer.renderFrame();
        // Unchanged admission may reject the entire pending transition and
        // every target interval. Each rejection records explicit SERIAL calls.
        try run.playbackStep(frames);
        const actual_frames = run.renderer.renderFrame() - before;
        try t.expectEqual(@as(u64, frames), actual_frames);
        const group = run.renderer.musicGroup(run.owner.active_group orelse return error.MissingActiveGroup) orelse return error.MissingRenderedGroup;
        if (group.segment == try music.hashName("explore-loop")) {
            const actual = try run.inspectPlaying();
            try t.expectEqual(successful + actual_frames, actual);
            try t.expect(actual <= loop_frames);
            successful = actual;
        } else {
            try t.expectEqual(try music.hashName("tension-loop"), group.segment);
            const actual = try run.inspectPlaying();
            try t.expectEqual(target_consumed + actual_frames, actual);
            target_consumed = actual;
        }
    }
    capture.verified_transition = try run.verifyTransition();
    capture.maintenance.json(MaintenanceResult{ .operation = capture.journal_writer.state.operations, .result = .{ .transition = capture.verified_transition.? } });
    try run.verifyPairedTransition();
    try run.request(.{ .stop = .emergency_ramp });
    if (paired) try t.expect(!run.pairEligible(serial.paired_quantum));
    var stopped = false;
    for (0..serial.recipe_stop_cycles) |_| {
        try run.pump();
        try run.render(quantum);
        try run.tick();
        var occupied: usize = 0;
        for (run.service.slots) |slot| occupied += @intFromBool(slot.occupied);
        if (capture.stop_terminal != null and run.renderer.activeVoiceCount() == 0 and occupied == 0 and run.service.publication_head.load(.acquire) == run.service.publication_tail.load(.acquire)) {
            stopped = true;
            break;
        }
    }
    try t.expect(stopped and capture.target_entry_seen);
    try capture.allTicketsConsumed();
    _ = try capture.executedFor(run.stop_request);
    capture.traceDrain(run.owner);
    try t.expect(capture.consumed_points == 0 and capture.span_points > 0 and capture.clock_facts > 0 and capture.completed_jobs > 0);
    try t.expect(capture.executed_commands >= 4 and capture.mismatched_command_frames == 0 and !capture.failed and !capture.filesFailed());
    try capture.finishSerial();
    const proof = capture.verified_transition.?;
    std.debug.print("original cue transition: source={d} target={d} source_entry={d} exact_exit={d} request={d} rejected_request={d} old_closed={any} operations={d} clocks={d} pcm_bytes={d}\n", .{ proof.source.rendered_frames, proof.target.rendered_frames, proof.source.start_frame, proof.phase.effective_frame, proof.transition_request, proof.rejected_request, proof.old_streams_closed, capture.journal_writer.state.operations, capture.clock_facts, capture.pcm.bytes });
    if (paired) std.debug.print("paired original cue scope: source_before_request_pairs={d} target_stable_pairs={d} wrapper_overlaps={d}; pending transition may be entirely SERIAL; original source exit is unchanged; test-only forced first pair is not RT timing evidence\n", .{ capture.paired_transition_counts.source_pairs_before_transition_request, capture.paired_transition_counts.target_stable_pairs, capture.actual_overlap_count });
    try run.destroy();
    destroyed = true;
}

const ReadFile = struct {
    file: std.Io.File,
    offset: u64 = 0,
    fn open(dir: std.Io.Dir, name: []const u8) !ReadFile {
        return .{ .file = try dir.openFile(t.io, name, .{}) };
    }
    fn read(raw: *anyopaque, bytes: []u8) !usize {
        const self: *ReadFile = @ptrCast(@alignCast(raw));
        const count = try self.file.readPositionalAll(t.io, bytes, self.offset);
        self.offset += count;
        return count;
    }
    fn source(self: *ReadFile) serial.Source {
        return .{ .context = self, .read = read };
    }
    fn close(self: *ReadFile) void {
        self.file.close(t.io);
    }
};
const compared_fields = .{ "orders", "workers", "operations", "inputs", "schedules", "pcm", "journal", "clocks", "maintenance" };
const compared_names = .{ "order-records-v0.bin", "actual-worker-facts-v0.jsonl", "actual-operation-results-v0.jsonl", "actual-input-rows-v2.bin", "expected-canonical-schedule-rows-v2.bin", "expected-pcm-f32le-v1.bin", "serial-operation-journal-v0.bin", "raw-worker-clock-input-v0.bin", "canonical-maintenance-results-v1.jsonl" };
const Comparisons = struct {
    files: [compared_fields.len]ReadFile = undefined,
    comparisons: [compared_fields.len]serial.ByteComparator = undefined,
    opened: usize = 0,
    fn initInPlace(self: *Comparisons, original: std.Io.Dir, capture: *Capture, diagnostics: bool) !void {
        errdefer self.close();
        inline for (compared_fields, compared_names, 0..) |field, name, channel| {
            if (diagnostics or channel >= 2) {
                const i = self.opened;
                self.files[i] = try ReadFile.open(original, name);
                self.opened += 1;
                const size = (try self.files[i].file.stat(t.io)).size;
                self.comparisons[i] = .{ .source = self.files[i].source(), .expected_bytes = size };
                @field(capture, field).comparator = &self.comparisons[i];
            }
        }
    }
    fn check(self: *Comparisons) !void {
        for (self.comparisons[0..self.opened], 0..) |comparison, i| if (comparison.failure) |err| {
            std.debug.print("serial fresh comparison failed at channel {d} after {d} bytes: {s}\n", .{ i, comparison.compared, @errorName(err) });
            return err;
        };
    }
    fn finish(self: *Comparisons) !void {
        for (self.comparisons[0..self.opened]) |*comparison| try comparison.finish();
    }
    fn close(self: *Comparisons) void {
        for (self.files[0..self.opened]) |*file| file.close();
        self.opened = 0;
    }
};
fn replayFresh(original: std.Io.Dir, fresh: std.Io.Dir, bytes: []const u8) !void {
    _ = try replayFreshOptions(original, fresh, bytes, true, target_frames);
}
fn replayFreshOptions(original: std.Io.Dir, fresh: std.Io.Dir, bytes: []const u8, diagnostics: bool, requested_frames: u64) !ConsumptionProof {
    const proof = try replayFreshContract(original, fresh, bytes, diagnostics, try serial.contractForTarget(requested_frames));
    return proof.consumption orelse error.MissingConsumeTargetVerification;
}
fn replayFreshContract(original: std.Io.Dir, fresh: std.Io.Dir, bytes: []const u8, diagnostics: bool, contract: serial.MacroContract) !RunProof {
    const capture = try Capture.createContract(fresh, diagnostics, contract);
    defer capture.destroy();
    const comparisons = try a.create(Comparisons);
    defer a.destroy(comparisons);
    comparisons.* = .{};
    try comparisons.initInPlace(original, capture, diagnostics);
    defer comparisons.close();
    var operations_file = try ReadFile.open(original, "serial-operation-journal-v0.bin");
    defer operations_file.close();
    var operations: serial.JournalReader = .{ .source = operations_file.source(), .contract = contract };
    var clocks_file = try ReadFile.open(original, "raw-worker-clock-input-v0.bin");
    defer clocks_file.close();
    var clocks: serial.ClockReader = .{ .source = clocks_file.source() };
    const run = try Run.create(bytes);
    var destroyed = false;
    defer if (!destroyed) {
        run.service.offline_causal_replay = null;
        run.destroy() catch unreachable;
    };
    try run.attach(capture);
    // Canonical sequential, clock-only offline hook; semantic_span keeps all
    // Ring consume/order callbacks absent. Genuine decode/backlog/readiness remain.
    run.service.offline_causal_replay = clocks.hooks();
    try run.semanticShape();
    var consume_target_checks: u32 = 0;
    while (try operations.next()) |expected| {
        try t.expectEqual(expected.frame_before, run.renderer.renderFrame());
        if (expected.arguments == .stop) {
            // Bind the claim to the fresh engine's four real successful-consume
            // counters and loop state before stop can retire their storage.
            if (serial.isTransitionContract(contract)) {
                capture.verified_transition = try run.verifyTransition();
                capture.maintenance.json(MaintenanceResult{ .operation = capture.journal_writer.state.operations, .result = .{ .transition = capture.verified_transition.? } });
                try run.verifyPairedTransition();
            } else try run.verifyConsumeTarget(contract.target_frames);
            consume_target_checks += 1;
        }
        // Invoke solely from recorded arguments. An actual supported failure
        // is an outcome to compare, not a reason to skip the call or stop replay.
        var actual_failure: ?anyerror = null;
        switch (expected.arguments) {
            .worker_render => |value| {
                clocks.worker_operation = value.worker_operation;
                run.renderWorkerPair(value.frames, false) catch |err| {
                    actual_failure = err;
                };
            },
            .worker => {
                clocks.worker_operation = expected.role_operation;
                _ = run.worker.one() catch |err| blk: {
                    actual_failure = err;
                    break :blk false;
                };
            },
            .tick => |value| run.tickWithLimit(value.limit) catch |err| {
                actual_failure = err;
            },
            .render => |value| run.render(value.frames) catch |err| {
                actual_failure = err;
            },
            .start, .stop, .set_state => run.request(expected.arguments) catch |err| {
                actual_failure = err;
            },
        }
        const actual_code = try serial.failureCode(actual_failure);
        try t.expectEqual(expected.error_code, actual_code);
        if (capture.failed) return error.IncompleteSerialReplay;
        // Expected outcomes never choose an engine action. Actual results and
        // all canonical/output bytes are independently compared after the call.
        if (clocks.failure) |err| return err;
        try run.semanticShape();
        try comparisons.check();
    }
    try t.expect(operations.ended);
    try t.expectEqual(@as(u32, 1), consume_target_checks);
    if (serial.isTransitionContract(contract)) {
        try capture.allTicketsConsumed();
        _ = try capture.executedFor(run.stop_request);
    }
    try clocks.finish();
    try t.expect(capture.stop_terminal != null and run.renderer.activeVoiceCount() == 0);
    for (run.service.slots) |slot| try t.expect(!slot.occupied);
    try t.expectEqual(run.service.publication_head.load(.acquire), run.service.publication_tail.load(.acquire));
    capture.traceDrain(run.owner);
    try capture.finishSerial();
    try t.expect(!capture.failed and !capture.filesFailed());
    try comparisons.finish();
    try t.expectEqual(@as(u64, 0), capture.consumed_points);
    run.service.offline_causal_replay = null;
    try run.destroy();
    destroyed = true;
    try capture.manifest(fresh, null);
    std.debug.print("serial fresh owner verified: operations={d}, clocks={d}, canonical_schedule_bytes={d}, pcm_bytes={d}, raw_order_sidecar_bytes={d}; strict sequential comparisons, replay_mode=false\n", .{ operations.state.operations, clocks.consumed, capture.schedules.bytes, capture.pcm.bytes, capture.orders.bytes });
    return .{ .consumption = capture.verified_consumption, .transition = capture.verified_transition, .paired_operations = capture.paired_count, .actual_overlaps = capture.actual_overlap_count, .paired_transition = capture.verified_paired_transition };
}
fn serialClosure(start_rejections: bool) !void {
    const base_path = std.process.Environ.getPosix(t.environ, "SME_SEMANTIC_SERIAL_DIR") orelse return error.MissingExplicitOutputDirectory;
    const path = if (start_rejections) try std.fmt.allocPrint(a, "{s}-start-rejections", .{base_path}) else try a.dupe(u8, base_path);
    defer a.free(path);
    if (!std.fs.path.isAbsolute(path)) return error.OutputDirectoryMustBeAbsolute;
    try std.Io.Dir.createDirAbsolute(t.io, path, .default_dir);
    var dir = try std.Io.Dir.openDirAbsolute(t.io, path, .{});
    defer dir.close(t.io);
    try dir.createDir(t.io, "original", .default_dir);
    try dir.createDir(t.io, "fresh", .default_dir);
    var original = try dir.openDir(t.io, "original", .{});
    defer original.close(t.io);
    var fresh = try dir.openDir(t.io, "fresh", .{});
    defer fresh.close(t.io);
    // This allocation is owned by the closure and never mutated after authoring.
    // Both owners receive only a const view; digest checks bracket their lives.
    const bytes: []const u8 = try fixture.buildFourStemDirect();
    defer a.free(bytes);
    var bank_hash: [32]u8 = undefined;
    sha.hash(bytes, &bank_hash, .{});
    var header = try File.create(dir, "serial-profile-v1.jsonl");
    defer header.close();
    header.json(.{ .profile = "serial-exclusive-owner-v1", .macro_version = serial.macro_contract.macro_version, .bank_bytes_sha256 = std.fmt.bytesToHex(bank_hash, .lower), .operation_limit = serial.max_operations, .case = if (start_rejections) "real-start-rejections" else "original-success", .tick_macro = "controlTickV1 then trace drain on success/error; only actual success drains request then phase receipts through null; all calls serial", .scope = "fresh DIRECT four initial required streams; start and scheduled stop; no overlaps or external borrows", .causal_inputs = "typed actual owner call arguments; raw Worker clock observations; immutable original bank/source bytes", .expectations_only = "operation outcomes; canonical schedule; strict f32LE PCM; raw finite order and Worker sidecars", .target_consumes_per_source = target_frames, .quantum_max = quantum, .public_complete = false, .concurrent_replay_qualified = false });
    header.flush();
    if (header.failed) return error.SerialHeaderWriteFailed;
    {
        const capture = try Capture.create(original);
        defer capture.destroy();
        exerciseRun(capture, bytes, target_frames, false, start_rejections) catch |err| {
            capture.manifest(original, err) catch {};
            return err;
        };
        try capture.manifest(original, null);
    } // Original owner is destroyed and its persistent Worker joined above.
    var actual_hash: [32]u8 = undefined;
    sha.hash(bytes, &actual_hash, .{});
    try t.expectEqualSlices(u8, &bank_hash, &actual_hash);
    try replayFresh(original, fresh, bytes);
    sha.hash(bytes, &actual_hash, .{});
    try t.expectEqualSlices(u8, &bank_hash, &actual_hash);
}
test "semantic serial short original owner is destroyed before strict fresh engine replay" {
    try serialClosure(false);
}
test "semantic serial short real start rejections replay as actual outcomes" {
    try serialClosure(true);
}

// Explicit opt-in entry. The runner launches this one compiled test artifact
// twice and retains its executable SHA256; replay never authors a fixture.
// The source-contract digest below is not a full engine/dependency/flag identity;
// same-ELF qualification is established separately by that actual runner.
fn processBuildIdentity() [32]u8 {
    var hash = sha.init(.{});
    hash.update("serial-independent-process-recipe-v2");
    hash.update(@embedFile("serial_replay_probe.zig"));
    hash.update(@embedFile("semantic_serial_adapter.zig"));
    hash.update(@embedFile("serial_private_inputs.zig"));
    hash.update(@embedFile("semantic_pair_admission.zig"));
    hash.update(@import("builtin").zig_version_string);
    hash.update(@tagName(@import("builtin").cpu.arch));
    hash.update(@tagName(@import("builtin").os.tag));
    var result: [32]u8 = undefined;
    hash.final(&result);
    return result;
}
fn independentProcessEntry() !void {
    const mode = std.process.Environ.getPosix(t.environ, "SME_SEMANTIC_SERIAL_MODE") orelse return error.SkipZigTest;
    const requested_frames = if (std.process.Environ.getPosix(t.environ, "SME_SEMANTIC_SERIAL_FRAMES")) |value| try std.fmt.parseInt(u64, value, 10) else target_frames;
    const recipe = std.process.Environ.getPosix(t.environ, "SME_SEMANTIC_SERIAL_RECIPE");
    const paired_transition = if (recipe) |name| std.mem.eql(u8, name, serial.paired_transition_recipe_name) else false;
    const transition = paired_transition or (if (recipe) |name| std.mem.eql(u8, name, serial.transition_recipe_name) else false);
    const paired = if (recipe) |name| std.mem.eql(u8, name, serial.paired_recipe_name) else false;
    if (recipe != null and !transition and !paired) return error.UnsupportedSerialRecipe;
    const contract = if (paired_transition) serial.pairedTransitionContract() else if (transition) serial.transitionContract() else if (paired) serial.pairedContract() else try serial.contractForTarget(requested_frames);
    if (contract.target_frames != requested_frames) return error.UnsupportedMacroContract;
    const recording = std.mem.eql(u8, mode, "capture");
    if (!recording and !std.mem.eql(u8, mode, "replay")) return error.InvalidSerialProcessMode;
    const path = std.process.Environ.getPosix(t.environ, "SME_SEMANTIC_SERIAL_DIR") orelse return error.MissingExplicitOutputDirectory;
    if (!std.fs.path.isAbsolute(path)) return error.OutputDirectoryMustBeAbsolute;
    try std.Io.Dir.createDirAbsolute(t.io, path, .default_dir);
    var output = try std.Io.Dir.openDirAbsolute(t.io, path, .{});
    defer output.close(t.io);
    const identity = processBuildIdentity();
    var verified: RunProof = .{};
    if (recording) {
        const bytes: []const u8 = try fixture.buildFourStemDirect();
        defer a.free(bytes);
        var bank_hash: [32]u8 = undefined;
        sha.hash(bytes, &bank_hash, .{});
        {
            var bank = try File.create(output, "compiled-bank-v1.bin");
            defer bank.close();
            var offset: usize = 0;
            while (offset < bytes.len) {
                const count = @min(bank.scratch.len, bytes.len - offset);
                bank.write(bytes[offset..][0..count]);
                offset += count;
            }
            bank.flush();
            if (bank.failed) return error.CompiledBankWriteFailed;
        }
        {
            const capture = try Capture.createContract(output, false, contract);
            defer capture.destroy();
            (if (transition) exerciseTransition(capture, bytes) else exerciseRun(capture, bytes, requested_frames, false, false)) catch |err| {
                capture.manifest(output, err) catch {};
                return err;
            };
            try capture.manifest(output, null);
            verified = .{ .consumption = capture.verified_consumption, .transition = capture.verified_transition, .paired_operations = capture.paired_count, .actual_overlaps = capture.actual_overlap_count, .paired_transition = capture.verified_paired_transition };
        } // Actual owner destroyed, Worker joined, and all file writers closed.
        var after_hash: [32]u8 = undefined;
        sha.hash(bytes, &after_hash, .{});
        try t.expectEqualSlices(u8, &bank_hash, &after_hash);
        try private_inputs.seal(output, identity, contract);
    } else {
        const original_path = std.process.Environ.getPosix(t.environ, "SME_SEMANTIC_SERIAL_INPUT") orelse return error.MissingSerialInputDirectory;
        if (!std.fs.path.isAbsolute(original_path)) return error.InputDirectoryMustBeAbsolute;
        var original = try std.Io.Dir.openDirAbsolute(t.io, original_path, .{});
        defer original.close(t.io);
        try output.createDir(t.io, "owned-inputs", .default_dir);
        var owned = try output.openDir(t.io, "owned-inputs", .{});
        defer owned.close(t.io);
        // No engine exists yet. A fixed buffer copies every required input;
        // hash/length/format validation closes all writers before owner creation.
        try private_inputs.own(original, owned, identity, contract);
        const bytes = try private_inputs.readBank(owned);
        defer a.free(bytes);
        try output.createDir(t.io, "fresh", .default_dir);
        var fresh = try output.openDir(t.io, "fresh", .{});
        defer fresh.close(t.io);
        verified = try replayFreshContract(owned, fresh, bytes, false, contract);
    }
    var result = try File.create(output, "independent-process-result-v1.jsonl");
    defer result.close();
    if (paired_transition) {
        const proof = verified.transition orelse return error.MissingTransitionVerification;
        const counts = verified.paired_transition orelse return error.MissingPairedTransitionVerification;
        result.json(.{ .profile = "paired-original-cue-transition-v1", .recipe = serial.paired_transition_recipe_name, .macro_version = contract.macro_version, .operation_limit = contract.operation_limit, .mode = mode, .source_contract_sha256 = std.fmt.bytesToHex(identity, .lower), .public_complete = false, .diagnostic_raw_order_and_worker_files = false, .replay_completed = !recording, .requested_target_frames = requested_frames, .paired_operations = verified.paired_operations, .wrapper_interval_overlaps = verified.actual_overlaps, .canonical_sequential_replay = !recording, .paired_quantum_max = serial.paired_quantum, .waiting_transition_may_be_all_serial = true, .target_pairs_only_when_admitted = true, .whole_source_cue_interval_paired = false, .test_only_first_pair_hook_is_not_rt_timing_evidence = true, .verified_pair_counts = counts, .verified_transition = proof });
    } else if (transition) {
        const proof = verified.transition orelse return error.MissingTransitionVerification;
        result.json(.{ .profile = "serial-original-cue-transition-v1", .recipe = serial.transition_recipe_name, .macro_version = contract.macro_version, .operation_limit = contract.operation_limit, .mode = mode, .source_contract_sha256 = std.fmt.bytesToHex(identity, .lower), .public_complete = false, .diagnostic_raw_order_and_worker_files = false, .replay_completed = !recording, .requested_target_frames = requested_frames, .verified_transition = proof });
    } else if (paired) result.json(.{ .profile = "paired-stable-loop-v1", .recipe = serial.paired_recipe_name, .paired_operations = verified.paired_operations, .wrapper_interval_overlaps = verified.actual_overlaps, .canonical_sequential_replay = !recording, .macro_version = contract.macro_version, .operation_limit = contract.operation_limit, .mode = mode, .source_contract_sha256 = std.fmt.bytesToHex(identity, .lower), .public_complete = false, .diagnostic_raw_order_and_worker_files = false, .replay_completed = !recording, .requested_target_frames = requested_frames, .verified_consumption = verified.consumption orelse return error.MissingConsumeTargetVerification }) else result.json(.{ .profile = "serial-independent-process-v2", .operation_limit = contract.operation_limit, .mode = mode, .source_contract_sha256 = std.fmt.bytesToHex(identity, .lower), .public_complete = false, .diagnostic_raw_order_and_worker_files = false, .replay_completed = !recording, .requested_target_frames = requested_frames, .verified_consumption = verified.consumption orelse return error.MissingConsumeTargetVerification });
    result.flush();
    if (result.failed) return error.ProcessResultWriteFailed;
}
test "semantic serial independent process bounded recipe entry" {
    try independentProcessEntry();
}

fn verifyConsumeTargetValues(actual: [4]u64, rendered_frames: u64, cursor: u64, epoch: u64, expected_frames: u64) !void {
    if (rendered_frames != expected_frames) return error.SuccessfulConsumeTargetMismatch;
    for (actual) |value| if (value != expected_frames) return error.SuccessfulConsumeTargetMismatch;
    if (cursor != expected_frames % loop_frames or epoch != expected_frames / loop_frames) return error.SuccessfulConsumeLoopMismatch;
}
test "serial fresh target verifier rejects coherent shorter playback and wrong source or loop" {
    const target: u64 = serial.recipe_long_target_frames;
    try verifyConsumeTargetValues(@splat(target), target, target % loop_frames, target / loop_frames, target);
    // All four sources, group, and loop position agree, but the actual run is
    // shorter than the admitted target. Matching result bytes cannot bless it.
    const shorter = target - quantum;
    try t.expectError(error.SuccessfulConsumeTargetMismatch, verifyConsumeTargetValues(@splat(shorter), shorter, shorter % loop_frames, shorter / loop_frames, target));
    try t.expectError(error.SuccessfulConsumeTargetMismatch, verifyConsumeTargetValues(.{ target, target, target, shorter }, target, target % loop_frames, target / loop_frames, target));
    try t.expectError(error.SuccessfulConsumeLoopMismatch, verifyConsumeTargetValues(@splat(target), target, 0, target / loop_frames, target));
    try t.expectError(error.SuccessfulConsumeLoopMismatch, verifyConsumeTargetValues(@splat(target), target, target % loop_frames, 0, target));
}
