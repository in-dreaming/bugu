//! Bounded actual compatibility-owner preview. No Engine or synthetic trace.
const std = @import("std");
pub const audio = @import("bugu_audio");
pub const music = audio.music;
pub const trace = music.trace;
pub const quantum_frames: u32 = 256;
pub const max_frames: u32 = quantum_frames * 2048;
pub const max_requests: usize = 32;
pub const max_phase_receipts: usize = 4096;
pub const max_recording_bytes: usize = 8 * 1024 * 1024;
pub const Request = struct { frame: u32, request: music.MusicRequest };
pub const Options = struct { frame_count: u32, context: u64 = 1, seed: u64 = 1 };
pub const Stage = enum { input, create, render, record, replay, cleanup, package };
pub const ShutdownReport = struct { sample_leases: u64, live_instances: u64 };
pub const Failure = struct {
    stage: Stage = .input,
    /// Never serialize this pointer. The caller retains ownership until retry
    /// succeeds; failure never authorizes freeing an active production owner.
    retained_session: ?*Session = null,
    cleanup_failed: bool = false,
    rejected_request: ?struct { id: u64, reason: music.MusicError } = null,
    pub fn retryCleanup(self: *Failure) !ShutdownReport {
        const session = self.retained_session orelse return error.InvalidState;
        const report = try session.close();
        self.retained_session = null;
        self.cleanup_failed = false;
        return report;
    }
};
pub const Capture = struct {
    allocator: std.mem.Allocator,
    options: Options,
    pcm: []f32,
    header: trace.Header,
    replay_bytes: []u8,
    schedule_bytes: []u8,
    phases: []music.PhaseReceipt,
    final_snapshot: music.MusicRuntimeSnapshot,
    accepted_requests: usize,
    rejected_requests: usize,
    pub fn pcmHash(self: *const Capture) [32]u8 {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        for (self.pcm) |sample| {
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, @bitCast(sample), .little);
            hash.update(&bytes);
        }
        return hash.finalResult();
    }
    pub fn encodeWav(self: *const Capture, allocator: std.mem.Allocator) ![]u8 {
        const buffer = try allocator.alloc(u8, @as(usize, self.options.frame_count) * 4 + 128);
        defer allocator.free(buffer);
        var writer = std.Io.Writer.fixed(buffer);
        try audio.device.writeWavHeader(&writer, self.options.frame_count, 48_000, audio.device.channel_layout.stereo);
        try audio.device.writeWavSamples(&writer, self.pcm);
        return allocator.dupe(u8, writer.buffered());
    }
    pub fn deinit(self: *Capture) void {
        self.allocator.free(self.pcm);
        self.allocator.free(self.replay_bytes);
        self.allocator.free(self.schedule_bytes);
        self.allocator.free(self.phases);
        self.* = undefined;
    }
};
pub const Product = struct {
    capture: Capture,
    compiled_artifact_sha256: [32]u8,
    original_shutdown: ShutdownReport,
    replay_shutdown: ShutdownReport,
    /// This value exists only after actual fresh-owner comparison succeeded.
    replay_verified: bool = true,
    pub fn deinit(self: *Product) void {
        self.capture.deinit();
        self.* = undefined;
    }
};

/// Heap-pinned public owners. Only this synchronous driver accesses them; no
/// external producers, leases or callbacks are admitted through this entry.
pub const Session = struct {
    allocator: std.mem.Allocator,
    control: *audio.ControlRuntime,
    renderer: *audio.RuntimeRenderer,
    owner: *music.MusicRuntime,
    backend: audio.RuntimeOfflineBackend,
    closing: bool = false,
    fn create(allocator: std.mem.Allocator, compiled: []const u8, options: Options) !*Session {
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        const control = try audio.ControlRuntime.create(allocator);
        errdefer allocator.destroy(control);
        const renderer = try allocator.create(audio.RuntimeRenderer);
        errdefer allocator.destroy(renderer);
        renderer.* = audio.RuntimeRenderer.init(control, 48_000);
        // Validate the backend before attaching an owner, so no later create
        // failure can strand an attached public runtime.
        const backend = try audio.RuntimeOfflineBackend.init(renderer, quantum_frames, 2);
        const owner = try music.MusicRuntime.create(allocator, control, renderer, compiled, .{ .context = options.context, .seed = options.seed, .quantum_frames = quantum_frames });
        self.* = .{ .allocator = allocator, .control = control, .renderer = renderer, .owner = owner, .backend = backend };
        return self;
    }
    pub fn close(self: *Session) !ShutdownReport {
        if (!self.closing) {
            try self.owner.beginShutdown();
            self.closing = true;
        }
        // The loop is a bounded real drain, not an assumed quiescence marker.
        // On exhaustion storage remains attached and retryable by the caller.
        var scratch: [quantum_frames * 2]f32 = undefined;
        for (0..8) |_| {
            _ = try self.control.controlTick(audio.runtime.max_control_drain);
            try self.backend.adapter.renderChecked(&scratch, quantum_frames);
            const report = self.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            const allocator = self.allocator;
            allocator.destroy(self.renderer);
            allocator.destroy(self.control);
            allocator.destroy(self);
            return .{ .sample_leases = report.sample_leases, .live_instances = report.live_instances };
        }
        return error.DrainPending;
    }
    fn capture(self: *Session, options: Options, requests: []const Request, replay: ?[]const trace.Input, failure: *Failure) !Capture {
        const allocator = self.allocator;
        const pcm = try allocator.alloc(f32, @as(usize, options.frame_count) * 2);
        errdefer allocator.free(pcm);
        var phases: std.ArrayList(music.PhaseReceipt) = .empty;
        defer phases.deinit(allocator);
        var accepted: usize = 0;
        var rejected: usize = 0;
        var request_at: usize = 0;
        var replay_at: usize = 0;
        var tick: u64 = 0;
        var frame: u32 = 0;
        while (true) {
            tick += 1;
            if (replay) |inputs| {
                const first = replay_at;
                while (replay_at < inputs.len and inputs[replay_at].position.control_tick == tick) replay_at += 1;
                try self.owner.replayUpdate(inputs[first..replay_at]);
            } else {
                while (request_at < requests.len and requests[request_at].frame == frame) : (request_at += 1) try self.owner.submit(self.owner.bankGeneration(), requests[request_at].request);
                try self.owner.update();
            }
            while (self.owner.pollReceipt()) |receipt| switch (receipt) {
                .request_accepted => accepted += 1,
                .rejected => |value| {
                    rejected += 1;
                    failure.rejected_request = .{ .id = value.request_id, .reason = value.reason };
                    return value.reason;
                },
                .phase_terminal => |phase| {
                    if (phases.items.len == max_phase_receipts) return error.ResourceLimitExceeded;
                    try phases.append(allocator, phase);
                },
                else => {},
            };
            if (frame == options.frame_count) break;
            _ = try self.control.controlTick(audio.runtime.max_control_drain);
            try self.backend.adapter.renderChecked(pcm[@as(usize, frame) * 2 ..][0 .. quantum_frames * 2], quantum_frames);
            frame += quantum_frames;
        }
        if (request_at != requests.len or (replay != null and replay_at != replay.?.len)) return error.InvalidOrder;
        failure.stage = .record;
        const header = self.owner.recordingHeader();
        try header.validate();
        const replay_bytes = try encode(allocator, trace.Input, header, self.owner.replayInputs());
        errdefer allocator.free(replay_bytes);
        const schedule_bytes = try encode(allocator, trace.ScheduleEntry, header, self.owner.scheduleRecords());
        errdefer allocator.free(schedule_bytes);
        const snapshot = try self.owner.snapshot();
        return .{ .allocator = allocator, .options = options, .pcm = pcm, .header = header, .replay_bytes = replay_bytes, .schedule_bytes = schedule_bytes, .phases = try phases.toOwnedSlice(allocator), .final_snapshot = snapshot, .accepted_requests = accepted, .rejected_requests = rejected };
    }
};
fn encode(allocator: std.mem.Allocator, comptime T: type, header: trace.Header, records: []const T) ![]u8 {
    const scratch = try allocator.alloc(u8, max_recording_bytes);
    defer allocator.free(scratch);
    const bytes = try trace.encode(T, scratch, header, records);
    return allocator.dupe(u8, bytes);
}
fn validate(options: Options, requests: []const Request) !void {
    if (options.context == 0 or options.frame_count == 0 or options.frame_count > max_frames or options.frame_count % quantum_frames != 0 or requests.len == 0 or requests.len > max_requests) return error.InvalidArgument;
    var previous_frame: u32 = 0;
    var previous_id: u64 = 0;
    for (requests) |request| {
        if (request.frame >= options.frame_count or request.frame % quantum_frames != 0 or request.frame < previous_frame) return error.InvalidArgument;
        try request.request.validateAfter(previous_id, .offline);
        switch (request.request.payload) {
            .set_state, .pause, .@"resume" => {},
            .stop => |mode| if (mode != .emergency_ramp) return error.UnsupportedOperation,
            else => return error.UnsupportedOperation,
        }
        previous_frame = request.frame;
        previous_id = request.request.request_id;
    }
}
fn cleanup(session: *?*Session, failure: *Failure) void {
    if (session.*) |value| {
        if (value.close()) |_| {} else |_| {
            failure.retained_session = value;
            failure.cleanup_failed = true;
        }
        session.* = null;
    }
}
fn closeOwned(session: *?*Session, failure: *Failure) !ShutdownReport {
    const value = session.* orelse return error.InvalidState;
    session.* = null;
    return value.close() catch |err| {
        failure.retained_session = value;
        failure.cleanup_failed = true;
        return err;
    };
}

/// Uses actual public owner twice. Original recording is decoded by the existing
/// trace codec before replay; no schedules, PCM or admission outcomes are injected.
/// Failure must initially be empty; callers must clean retained ownership before
/// reusing it. Artifact publication belongs after this function succeeds.
pub fn render(allocator: std.mem.Allocator, compiled: []const u8, options: Options, requests: []const Request, failure: *Failure) !Product {
    if (failure.retained_session != null) return error.DrainPending;
    failure.* = .{};
    try validate(options, requests);
    failure.stage = .create;
    var current: ?*Session = try Session.create(allocator, compiled, options);
    errdefer cleanup(&current, failure);
    failure.stage = .render;
    var original = try current.?.capture(options, requests, null, failure);
    errdefer original.deinit();
    failure.stage = .cleanup;
    const original_shutdown = try closeOwned(&current, failure);
    failure.stage = .replay;
    var decoded = try trace.decodeInputEnvelope(allocator, trace.inputEnvelope(original.header, original.replay_bytes), 4096);
    defer decoded.deinit();
    current = try Session.create(allocator, compiled, options);
    try current.?.owner.validateReplayHeader(decoded.header);
    var repeated = try current.?.capture(options, &.{}, decoded.records, failure);
    defer repeated.deinit();
    failure.stage = .replay;
    if (!std.mem.eql(u8, original.schedule_bytes, repeated.schedule_bytes) or !std.mem.eql(u8, original.replay_bytes, repeated.replay_bytes) or !std.mem.eql(u8, std.mem.sliceAsBytes(original.pcm), std.mem.sliceAsBytes(repeated.pcm))) return error.ReplayMismatch;
    failure.stage = .cleanup;
    const replay_shutdown = try closeOwned(&current, failure);
    return .{ .capture = original, .compiled_artifact_sha256 = trace.replay.hashPcm(compiled), .original_shutdown = original_shutdown, .replay_shutdown = replay_shutdown };
}

/// Standalone comparison of existing compatibility-preview inputs and schedule.
/// It does not possess an original PCM reference and cannot certify PCM/live IO.
pub const RecomputeVerified = struct {
    header: trace.Header,
    input_count: usize,
    schedule_count: usize,
    shutdown: ShutdownReport,
    compiled_artifact_sha256: [32]u8,
    pcm_comparison: enum { not_performed } = .not_performed,
};
pub const RecomputeOutcome = union(enum) {
    verified_inputs_and_schedule: RecomputeVerified,
    /// A complete empty inspection is valid, but has no original preview request
    /// context to establish. Never invent context=1 or a successful comparison.
    unavailable: enum { no_requests },
};
/// Additive entry: render's original capture/replay/PCM contract is unchanged.
/// Caller supplies explicit tail frame; it cannot be inferred from sparse inputs.
/// Failure retains exactly the same retryable cleanup ownership as render().
pub fn recompute(allocator: std.mem.Allocator, compiled: []const u8, frame_count: u32, input_bytes: []const u8, schedule_bytes: []const u8, failure: *Failure) !RecomputeOutcome {
    if (failure.retained_session != null) return error.DrainPending;
    failure.* = .{};
    if (frame_count == 0 or frame_count > max_frames or frame_count % quantum_frames != 0) return error.InvalidArgument;
    if (input_bytes.len > max_recording_bytes or schedule_bytes.len > max_recording_bytes) return error.ResourceLimitExceeded;
    var decoded = try trace.decode(trace.Input, allocator, input_bytes, 4096);
    defer decoded.deinit();
    var schedule = try trace.decode(trace.ScheduleEntry, allocator, schedule_bytes, 4096);
    defer schedule.deinit();
    try decoded.header.requireCompatible(schedule.header);
    if (decoded.header.sample_rate != 48_000 or decoded.header.quantum_frames != quantum_frames) return error.UnsupportedReplayScope;
    var context: ?u64 = null;
    var requests: usize = 0;
    var previous_request: u64 = 0;
    for (decoded.records) |input| switch (input.payload) {
        .request => |request| {
            if (request.context == 0 or request.producer != 1 or request.request_id <= previous_request or requests == max_requests or
                input.position.accepted_control_frame >= frame_count or input.position.accepted_control_frame % quantum_frames != 0) return error.UnsupportedReplayScope;
            if (context) |value| {
                if (request.context != value) return error.UnsupportedReplayScope;
            } else context = request.context;
            switch (request.payload) {
                .set_state, .pause, .@"resume", .stop_emergency => {},
                else => return error.UnsupportedReplayScope,
            }
            requests += 1;
            previous_request = request.request_id;
        },
        .admission => {},
        else => return error.UnsupportedReplayScope,
    };
    const runtime_context = context orelse return .{ .unavailable = .no_requests };
    const options: Options = .{ .frame_count = frame_count, .context = runtime_context, .seed = decoded.header.seed };
    failure.stage = .create;
    var current: ?*Session = try Session.create(allocator, compiled, options);
    errdefer cleanup(&current, failure);
    failure.stage = .replay;
    try current.?.owner.validateReplayHeader(decoded.header);
    var repeated = try current.?.capture(options, &.{}, decoded.records, failure);
    defer repeated.deinit();
    failure.stage = .replay;
    if (!std.mem.eql(u8, input_bytes, repeated.replay_bytes) or !std.mem.eql(u8, schedule_bytes, repeated.schedule_bytes)) return error.ReplayMismatch;
    failure.stage = .cleanup;
    const shutdown = try closeOwned(&current, failure);
    return .{ .verified_inputs_and_schedule = .{ .header = repeated.header, .input_count = decoded.records.len, .schedule_count = schedule.records.len, .shutdown = shutdown, .compiled_artifact_sha256 = trace.replay.hashPcm(compiled) } };
}
