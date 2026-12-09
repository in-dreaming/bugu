//! Persistent short-only derivative of the frozen first owner probe. Diagnostic files only: this is not
//! a complete semantic tape, an external index, replay, or publication profile.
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
const t = std.testing;
const a = t.allocator;
const quantum: u32 = 64;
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
    file: std.Io.File,
    scratch: [32 * 1024]u8 = undefined,
    used: usize = 0,
    bytes: u64 = 0,
    rows: u64 = 0,
    hash: sha = sha.init(.{}),
    failed: bool = false,
    fn create(dir: std.Io.Dir, name: []const u8) !File {
        return .{ .file = try dir.createFile(t.io, name, .{ .exclusive = true }) };
    }
    fn write(self: *File, bytes: []const u8) void {
        if (self.failed) return;
        if (bytes.len > self.scratch.len) { self.failed = true; return; }
        if (bytes.len > self.scratch.len - self.used) self.flush();
        if (self.failed) return;
        @memcpy(self.scratch[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
        self.bytes += bytes.len;
        self.hash.update(bytes);
    }
    fn flush(self: *File) void {
        if (!self.failed and self.used != 0) self.file.writeStreamingAll(t.io, self.scratch[0..self.used]) catch { self.failed = true; };
        self.used = 0;
    }
    fn binary(self: *File, value: anytype) void {
        var bytes: [trace.schema.max_record_bytes]u8 = undefined;
        var encoder: trace.codec.Encoder = .{ .bytes = &bytes };
        encoder.put(value) catch { self.failed = true; return; };
        var length: [2]u8 = undefined;
        std.mem.writeInt(u16, &length, @intCast(encoder.offset), .little);
        self.write(&length);
        self.write(bytes[0..encoder.offset]);
        self.rows += 1;
    }
    fn json(self: *File, value: anytype) void {
        var bytes: [4096]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        std.json.Stringify.value(value, .{ .emit_null_optional_fields = true }, &writer) catch { self.failed = true; return; };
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
    fn close(self: *File) void { self.flush(); self.file.close(t.io); }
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
const file_fields = .{ "orders", "workers", "operations", "inputs", "schedules", "pcm", "receipts" };
const file_names = .{ "order-records-v0.bin", "actual-worker-facts-v0.jsonl", "actual-operation-results-v0.jsonl", "actual-input-rows-v2.bin", "expected-canonical-schedule-rows-v2.bin", "expected-pcm-f32le-v1.bin", "actual-receipts-and-boundaries-v0.jsonl" };
const LaneStats = struct { records: u64 = 0, bytes: u64 = 0, operations: u64 = 0, peak_occupancy: u64 = 0 };
const Capture = struct {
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
    trace_inputs: [trace_capacity]trace.Input = undefined,
    trace_schedule: [trace_capacity]trace.ScheduleEntry = undefined,
    input_ordinal: u64 = 0,
    schedule_ordinal: u64 = 0,
    executed_commands: u64 = 0,
    mismatched_command_frames: u64 = 0,
    start_terminal: ?music.PhaseReceipt = null,
    stop_terminal: ?music.PhaseReceipt = null,
    fn create(dir: std.Io.Dir) !*Capture {
        const self = try a.create(Capture);
        errdefer a.destroy(self);
        var orders = try File.create(dir, "order-records-v0.bin");
        errdefer orders.close();
        var workers = try File.create(dir, "actual-worker-facts-v0.jsonl");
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
        self.* = .{ .orders = orders, .workers = workers, .operations = operations, .inputs = inputs, .schedules = schedules, .pcm = pcm, .receipts = receipts };
        try self.control.initInPlace(.control);
        try self.render.initInPlace(.render);
        try self.worker.initInPlace(.worker);
        return self;
    }
    fn roles(self: *Capture) order.Roles { return .{ .control = &self.control.collector, .render = &self.render.collector, .worker = &self.worker.collector }; }
    fn begin(self: *Capture, role: order.Role) u64 {
        const index = @intFromEnum(role);
        self.next_operation[index] += 1;
        self.roles().get(role).begin(self.next_operation[index]);
        return self.next_operation[index];
    }
    fn end(self: *Capture, role: order.Role, failure: ?anyerror) void {
        self.roles().get(role).end(if (failure) |err| @intFromError(err) else 0);
    }
    fn workerFact(raw: *anyopaque, fact: stream.WorkerFact) void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        if (self.fact_overflow) return;
        if (self.fact_count == self.facts.len) { self.fact_overflow = true; return; }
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
                    const value = point.value orelse { self.histogram_invalid = true; continue; };
                    if (point.index >= scan.previous.len or value >= scan.values.len) { self.histogram_invalid = true; continue; }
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
        self.failed = self.failed or lane.incomplete();
        if (role == .worker) {
            for (self.facts[0..self.fact_count]) |fact| {
                self.workers.json(.{ .operation = self.next_operation[@intFromEnum(role)], .fact = fact });
                switch (fact) {
                    .clock => self.clock_facts += 1,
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
    fn result(self: *Capture, role: order.Role, kind: []const u8, before: u64, after: u64, returned: ?u64, failure: ?anyerror) void {
        self.operations.json(.{ .role = @tagName(role), .operation = self.next_operation[@intFromEnum(role)], .kind = kind, .frame_before = before, .frame_after = after, .returned = if (failure == null) returned else null, .error_name = if (failure) |err| @errorName(err) else null });
    }
    fn traceDrain(self: *Capture, owner: *music.MusicRuntime) void {
        const batch = owner.copyAndDrainTraceV1(&self.trace_inputs, &self.trace_schedule) catch { self.failed = true; return; };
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
    fn filesFailed(self: *Capture) bool {
        inline for (.{ "orders", "workers", "operations", "inputs", "schedules", "pcm", "receipts" }) |name| {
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
        sha.hash(@embedFile("semantic_owner_capture_persistent_test.zig"), &source_hash, .{});
        output.json(.{ .schema = "sme-semantic-owner-diagnostic-manifest-v0", .status = if (failure != null or self.failed or files_failed or self.histogram_invalid) "failed" else "short_probe_passed", .public_complete = false, .replay_completed = false, .error_name = if (failure) |err| @errorName(err) else null, .capture_incomplete = self.failed, .file_write_failed = files_failed, .histogram_invalid = self.histogram_invalid, .source_sha256 = std.fmt.bytesToHex(source_hash, .lower), .frozen_predecessor_sha256 = "efa5889605f090b3393411052f26ec16983839c9004e219eb33ffd3dd0029249", .completed_state_publications = self.completed_jobs, .raw_clock_facts = self.clock_facts, .accepted_worker_outcomes_by_readiness_code = self.accepted_worker_outcomes, .worker_job_slot_reuses = self.job_slot_reuses });
        var inventory_failed = false;
        inline for (file_fields, file_names) |field, name| {
            const logical = &@field(self, field);
            if (persistedHash(dir, name)) |actual| {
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
        output.json(.{ .kind = "diagnostic_inventory_terminal", .status = if (failure != null or self.failed or files_failed or self.histogram_invalid or inventory_failed) "failed" else "short_probe_passed", .public_complete = false, .persisted_hashes_verified = !inventory_failed });
        output.flush();
        if (output.failed) return error.DiagnosticManifestWriteFailed;
        if (inventory_failed) return error.DiagnosticInventoryMismatch;
        if (self.histogram_invalid) return error.DiagnosticHistogramBounds;
    }
    fn destroy(self: *Capture) void {
        inline for (.{ "orders", "workers", "operations", "inputs", "schedules", "pcm", "receipts" }) |name| @field(self, name).close();
        a.destroy(self);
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
                self.returned = self.owner.workerOneV1() catch |err| blk: { self.failure = err; break :blk false; };
                if (self.capture) |capture| capture.end(.worker, self.failure);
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
        const began = std.Io.Clock.awake.now(t.io);
        self.state.store(.requested, .release);
        while (self.state.load(.acquire) != .done) {
            const now = std.Io.Clock.awake.now(t.io);
            if (began.durationTo(now).nanoseconds > 30 * std.time.ns_per_s or
                self.session_started.durationTo(now).nanoseconds > 180 * std.time.ns_per_s)
                @panic("isolated semantic capture Worker timed out; aborting process without freeing a live Worker");
            std.atomic.spinLoopHint();
        }
        const returned = self.returned;
        const failure = self.failure;
        if (self.capture) |capture| {
            capture.drain(.worker);
            const frame = self.owner.renderer.renderFrame();
            capture.result(.worker, "workerOneV1", frame, frame, @intFromBool(returned), failure);
        }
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
        self.capture = capture;
        self.worker.capture = capture;
        self.attached = true;
        capture.receipts.json(.{ .kind = "capture_identity", .bank_content_hash = self.provider.loaded.content_hash, .service_profile_hash = self.service.profile.hash(), .seed = self.owner.config.seed, .sample_rate = @as(u32, 48000), .quantum_frames = quantum, .loop_frames = loop_frames, .pcm_version = "f32le-v1", .public_complete = false, .native_target = @tagName(@import("builtin").cpu.arch), .compiler_version = @import("builtin").zig_version_string });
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
        const before = self.renderer.renderFrame();
        if (self.capture) |capture| _ = capture.begin(.control);
        var failure: ?anyerror = null;
        const count = self.control.controlTickV1(rt.max_control_drain) catch |err| blk: { failure = err; break :blk 0; };
        if (self.capture) |capture| {
            capture.end(.control, failure);
            capture.drain(.control);
            capture.result(.control, "controlTickV1", before, self.renderer.renderFrame(), count, failure);
            capture.traceDrain(self.owner);
        }
        // A partial tick is recorded as the actual failed operation. No retry
        // or rollback can make it unexecuted. Cleanup remains separately owed.
        if (failure) |err| return err;
        try self.collectReceipts();
    }
    fn collectReceipts(self: *Run) !void {
        while (try self.owner.pollReceiptV1()) |receipt| if (self.capture) |capture| {
            capture.receipts.json(.{ .kind = "request_receipt", .value = receipt });
            if (receipt.event == .terminal and receipt.event.terminal == .executed) {
                if (receipt.ticket.request_id == self.start_request) capture.start_terminal = receipt.event.terminal.executed;
                if (receipt.ticket.request_id == self.stop_request) capture.stop_terminal = receipt.event.terminal.executed;
            }
        };
        while (try self.owner.pollPhaseReceiptV1()) |receipt| if (self.capture) |capture| capture.receipts.json(.{ .kind = "phase_receipt", .value = receipt });
    }
    fn workerDrain(self: *Run) !void {
        for (0..streaming.release_profile.job_capacity + 1) |_| if (!try self.worker.one()) return;
        return error.WorkerQueueDidNotDrain;
    }
    fn pump(self: *Run) !void { try self.tick(); try self.workerDrain(); try self.tick(); }
    fn render(self: *Run, frames: u32) !void {
        try t.expect(frames <= quantum);
        var output: [quantum * 2]f32 = undefined;
        const before = self.renderer.renderFrame();
        if (self.capture) |capture| _ = capture.begin(.render);
        self.renderer.render(output[0 .. frames * 2], frames, 2);
        if (self.capture) |capture| {
            capture.end(.render, null);
            capture.drain(.render);
            capture.result(.render, "RuntimeRenderer.render", before, self.renderer.renderFrame(), frames, null);
            capture.samples(output[0 .. frames * 2]);
        }
        try t.expectEqual(before + frames, self.renderer.renderFrame());
    }
    fn request(self: *Run, stop: bool) !void {
        const capture = self.capture.?;
        const before = self.renderer.renderFrame();
        _ = capture.begin(.control);
        var failure: ?anyerror = null;
        const ticket: ?music.MusicRequestTicketV1 = (if (stop) self.owner.submitV1(self.bank, .{ .stop = .emergency_ramp }) else self.owner.start(self.bank, try music.MusicStateId.fromName("explore"))) catch |err| blk: { failure = err; break :blk null; };
        capture.end(.control, failure);
        capture.drain(.control);
        capture.result(.control, if (stop) "submitV1.stop.emergency_ramp" else "start.explore", before, self.renderer.renderFrame(), if (ticket) |value| value.request_id else 0, failure);
        if (failure) |err| return err;
        if (stop) self.stop_request = ticket.?.request_id else self.start_request = ticket.?.request_id;
    }
    fn inspectPlaying(self: *Run) !u64 {
        const handle = self.owner.active_group orelse return error.MissingActiveGroup;
        const group = self.renderer.musicGroup(handle) orelse return error.MissingRenderedGroup;
        try t.expectEqual(@as(u16, 4), group.layer_count);
        try t.expect(group.prepared.emergency == null and !group.paused and group.source_incarnation == 1);
        for (group.prepared.layers[0..4]) |layer| try t.expect(layer.required);
        try t.expect(!self.service.replay_mode and self.service.offline_causal_replay == null);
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
    fn destroy(self: *Run) !void {
        // Error paths can reach this before the normal stop settles. Detach
        // under genuine exclusion, then complete real ordinary shutdown anyway.
        try self.detach();
        try self.owner.shutdown();
        for (0..128) |_| {
            try self.pump();
            try self.render(quantum);
            try self.pump();
            const report = self.owner.destroyQuiescent() catch |err| switch (err) { error.DrainPending => continue, else => return err };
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

fn exerciseRun(capture: *Capture, target_consumes: u64, poison: bool) !void {
    if (!order.supported_target) return error.SkipZigTest;
    const bytes = try fixture.buildFourStemDirect();
    defer a.free(bytes);
    const run = try Run.create(bytes);
    var destroyed = false;
    defer if (!destroyed) run.destroy() catch unreachable;
    try run.attach(capture);
    try run.request(false);
    var started = false;
    for (0..128) |_| {
        try run.pump();
        try run.render(quantum);
        try run.tick();
        if (capture.start_terminal != null and run.owner.active_group != null) { started = true; break; }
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
        if (playback_steps >= target_consumes / quantum + 2) return error.PlaybackStepBudget;
        playback_steps += 1;
        const frames: u32 = @intCast(@min(quantum, target_consumes - successful));
        try run.pump();
        try run.render(frames);
        try run.tick();
        const after = try run.inspectPlaying();
        try t.expectEqual(successful + frames, after); // No stalled or dropped frame.
        successful = after;
    }
    try t.expectEqual(target_consumes, successful);
    const playback_memory = run.service.memory();
    const handle = run.owner.active_group.?;
    const group = run.renderer.musicGroup(handle).?;
    for (group.layers[0..4], 0..) |layer, ordinal| {
        const source = layer.stream().?;
        const stream_handle = try run.service.handleForSource(source);
        const consumed = source.ring.consumed.load(.acquire);
        capture.receipts.json(.{ .kind = "before_stop_source", .prepared_layer_ordinal = ordinal, .stream = stream_handle, .identity = source.identity, .successful_consumes = consumed, .storage_wraps = consumed / source.ring.capacity_frames, .cursor = group.cursor, .loop_epoch = group.loop_epoch });
        if (target_consumes >= 480_000) try t.expect(consumed / source.ring.capacity_frames >= 58);
    }
    try run.request(true);
    var stopped = false;
    for (0..128) |_| {
        try run.pump();
        try run.render(quantum);
        try run.tick();
        var occupied: usize = 0;
        for (run.service.slots) |slot| occupied += @intFromBool(slot.occupied);
        if (capture.stop_terminal != null and run.renderer.activeVoiceCount() == 0 and occupied == 0 and run.service.publication_head.load(.acquire) == run.service.publication_tail.load(.acquire)) { stopped = true; break; }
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
    try run.destroy();
    destroyed = true;
}

fn exercisePersistent() !void {
    const path = std.process.Environ.getPosix(t.environ, "SME_SEMANTIC_CAPTURE_DIR") orelse return error.MissingExplicitOutputDirectory;
    if (!std.fs.path.isAbsolute(path)) return error.OutputDirectoryMustBeAbsolute;
    // No recursive creation, existing-directory adoption, replacement or cleanup.
    try std.Io.Dir.createDirAbsolute(t.io, path, .default_dir);
    var dir = try std.Io.Dir.openDirAbsolute(t.io, path, .{});
    defer dir.close(t.io);
    {
        var started = try File.create(dir, "capture-start-v0.jsonl");
        defer started.close();
        started.json(.{ .schema = "sme-semantic-owner-diagnostic-start-v0", .status = "in_progress", .public_complete = false, .target_consumes_per_source = @as(u64, 16384), .note = "Only a subsequent manifest inventories a returned success or failure. Process abort leaves this prefix explicitly unfinished." });
        started.flush();
        if (started.failed) return error.DiagnosticStartWriteFailed;
    }
    const capture = Capture.create(dir) catch |creation_error| {
        var failed = try File.create(dir, "capture-manifest-v0.jsonl");
        defer failed.close();
        failed.json(.{ .schema = "sme-semantic-owner-diagnostic-manifest-v0", .status = "failed", .public_complete = false, .error_name = @errorName(creation_error) });
        inline for (file_names) |name| {
            if (Capture.persistedHash(dir, name)) |actual| {
                failed.json(.{ .kind = "file", .path = name, .bytes = actual.bytes, .sha256 = std.fmt.bytesToHex(actual.sha256, .lower) });
            } else |err| failed.json(.{ .kind = "file", .path = name, .hash_error = @errorName(err) });
        }
        failed.flush();
        if (failed.failed) std.debug.print("creation failure manifest incomplete at {s}\n", .{path});
        return creation_error;
    };
    defer capture.destroy();
    exerciseRun(capture, 16_384, false) catch |err| {
        capture.manifest(dir, err) catch |manifest_error| {
            std.debug.print("persistent semantic capture failed: {s}; manifest failed: {s}; unfinished files retained at {s}\n", .{ @errorName(err), @errorName(manifest_error), path });
        };
        return err;
    };
    try capture.manifest(dir, null);
    std.debug.print("persistent semantic diagnostic files retained at {s}; no complete publication or replay claim\n", .{path});
}

test "semantic owner persistent short capture retains raw bytes and nonRT finite scan statistics" {
    try exercisePersistent();
}
