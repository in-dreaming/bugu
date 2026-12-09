const std = @import("std");
const trace = @import("sme-trace");
const s = trace.schema;
const r = trace.replay;
const a = std.testing.allocator;
fn header() trace.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .profile = 1, .seed = 7, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(3) };
}
fn request(tick: u64, order: u64) s.Input {
    return .{ .position = .{ .accepted_control_frame = 0, .control_tick = tick, .input_order = order }, .payload = .{ .request = .{ .request_id = order + 1, .producer = 1, .producer_order = order, .context = 1, .payload = .pause } } };
}
fn job() s.readiness.JobDescriptor {
    return .{ .job = 1, .asset = 2, .generation = 1, .transport_epoch = 1, .operation = .decode, .group = 0, .layer = 0, .loop_epoch = 0, .target_cursor = 0, .realize_frame = 0 };
}
fn jobHash() s.Hash {
    var buffer: [128]u8 = undefined;
    return r.hashPcm(r.encodeJobDescriptor(&buffer, job()) catch unreachable);
}
fn worker() s.Input {
    return .{ .position = .{ .accepted_control_frame = 256, .control_tick = 2, .input_order = 0 }, .payload = .{ .worker = .{ .job = 1, .asset = 2, .generation = 1, .transport_epoch = 1, .operation = .decode, .state = .ready, .pcm_start = 0, .pcm_end = 1, .available_frames = 1, .channel_count = 1, .content_hash = r.hashPcm(&.{ 0, 0, 0, 0 }), .readiness_version = 1, .failure_code = 0, .group = 0, .layer = 0, .loop_epoch = 0, .target_cursor = 0, .realize_frame = 0, .job_descriptor_hash = jobHash() } } };
}
fn admission() s.Input {
    return .{ .position = .{ .accepted_control_frame = 256, .control_tick = 2, .input_order = 1 }, .payload = .{ .admission = .{ .batch_id = 1, .content_hash = r.hashPcm("computed batch"), .kind = .commands, .gate = 2, .frame = 256, .commit_horizon = 512, .gate_order = 0, .disposition = .admitted } } };
}
// This is a fact-injection contract harness, not musical runtime evidence.
const Consumer = struct {
    job_bytes: [128]u8 = undefined,
    bad_job: bool = false,
    seen: [8]s.InputTag = undefined,
    count: usize = 0,
    bad_pcm: bool = false,
    bad_batch: bool = false,
    wrong_disposition: bool = false,
    missing_gate: bool = false,
    pub fn computedJobDescriptor(self: *@This(), _: u64) ![]const u8 {
        var j = job();
        if (self.bad_job) j.target_cursor = 9;
        return r.encodeJobDescriptor(&self.job_bytes, j);
    }
    pub fn preparePcm(self: *@This(), w: s.Worker) !r.PreparedPcm {
        return .{ .job = w.job, .asset = w.asset, .generation = w.generation, .transport_epoch = w.transport_epoch, .pcm_start = 0, .pcm_end = 1, .available_frames = 1, .channel_count = 1, .content_hash = r.hashPcm(&.{ 0, 0, 0, 0 }), .pcm_bytes = if (self.bad_pcm) &.{ 1, 0, 0, 0 } else &.{ 0, 0, 0, 0 }, .job_descriptor_bytes = try self.computedJobDescriptor(w.job) };
    }
    pub fn computedBatch(self: *@This(), _: u64, _: s.BatchKind) !r.ComputedBatch {
        return .{ .batch_id = 1, .kind = .commands, .content_hash = r.hashPcm("computed batch"), .canonical_bytes = if (self.bad_batch) "wrong batch" else "computed batch" };
    }
    pub fn releaseBatch(self: *@This(), _: r.GateRelease) !r.GateObservation {
        self.seen[self.count] = .admission;
        self.count += 1;
        return .{ .commit_horizon = 512, .disposition = if (self.wrong_disposition) .late else .admitted };
    }
    pub fn verifyReplayComplete(self: *@This()) !void {
        if (self.missing_gate) return error.MissingAdmission;
    }
    pub fn inject(self: *@This(), input: s.Input) !void {
        self.seen[self.count] = std.meta.activeTag(input.payload);
        self.count += 1;
    }
};
test "replay full facts encode decode JSON and ordered delayed readiness injection" {
    const inputs = [_]s.Input{ request(1, 0), worker(), admission() };
    var bytes: [4096]u8 = undefined;
    const encoded = try trace.encode(s.Input, &bytes, header(), &inputs);
    var decoded = try trace.decodeInputEnvelope(a, trace.inputEnvelope(header(), encoded), 10);
    defer decoded.deinit();
    const json = try trace.exportJson(s.Input, a, header(), &inputs, .{});
    defer a.free(json);
    var parsed = try trace.importJson(s.Input, a, json, 10);
    defer parsed.deinit();
    try std.testing.expectEqualDeep(inputs[1], parsed.records[1]);
    var driver = try r.Driver.init(decoded.header, header(), decoded.records);
    var consumer: Consumer = .{};
    try std.testing.expectEqual(@as(usize, 0), try driver.injectTick(0, &consumer));
    try std.testing.expectEqual(@as(usize, 1), try driver.injectTick(1, &consumer));
    try std.testing.expectEqual(@as(usize, 1), consumer.count);
    try std.testing.expectEqual(@as(usize, 2), try driver.injectTick(2, &consumer));
    try driver.finish(&consumer);
    try std.testing.expectEqualSlices(s.InputTag, &.{ .request, .worker, .admission }, consumer.seen[0..consumer.count]);
}
test "replay missing hash readiness unknown gates duplicate and backwards order fail" {
    try std.testing.expectError(error.InvalidOrder, r.validateSequence(&.{ request(1, 0), request(1, 0) }));
    try std.testing.expectError(error.InvalidOrder, r.validateSequence(&.{ request(2, 0), request(1, 1) }));
    var w = worker();
    w.payload.worker.content_hash = @splat(0);
    try std.testing.expectError(error.MissingReadiness, w.validate());
    var g = admission();
    g.payload.admission.content_hash = @splat(0);
    try std.testing.expectError(error.MissingAdmission, g.validate());
    var driver = try r.Driver.init(header(), header(), &.{worker()});
    var consumer: Consumer = .{ .bad_pcm = true };
    try std.testing.expectError(error.HashMismatch, driver.injectTick(2, &consumer));
    try std.testing.expectEqual(@as(usize, 0), consumer.count);
    try std.testing.expectError(error.IncompleteTrace, driver.finish(&consumer));
    var d2 = try r.Driver.init(header(), header(), &.{admission()});
    var c2: Consumer = .{ .bad_batch = true };
    try std.testing.expectError(error.HashMismatch, d2.injectTick(2, &c2));
}
test "replay request-only migration remains nonproduction and skipped ticks reject" {
    const inputs = [_]s.Input{request(1, 0)};
    const migrated = try r.migrateLegacyResident(&inputs, true, true);
    try std.testing.expect(!migrated.production_replay and migrated.needs_admission_recording);
    try std.testing.expectError(error.UnsupportedMigration, r.migrateLegacyResident(&inputs, false, true));
    var driver = try r.Driver.init(header(), header(), &inputs);
    var consumer: Consumer = .{};
    try std.testing.expectError(error.InvalidOrder, driver.injectTick(2, &consumer));
}
test "replay rejects recomputed admission mismatch and missing visibility gate" {
    var driver = try r.Driver.init(header(), header(), &.{admission()});
    var c: Consumer = .{ .wrong_disposition = true };
    try std.testing.expectError(error.AdmissionMismatch, driver.injectTick(2, &c));
    var missing = try r.Driver.init(header(), header(), &.{});
    var c2: Consumer = .{ .missing_gate = true };
    try std.testing.expectError(error.MissingAdmission, missing.finish(&c2));
}
test "replay complete canonical golden covers request worker and renderer visibility" {
    var bytes: [4096]u8 = undefined;
    const encoded = try trace.encode(s.Input, &bytes, header(), &.{ request(1, 0), worker(), admission() });
    try std.testing.expectEqualSlices(u8, @embedFile("replay_input_v2.golden"), encoded);
}
test "replay all normalized request variants preserve integer and enum codes" {
    const payloads = [_]s.RequestPayload{
        .{ .set_state = .{ .state = 1, .priority = 255 } },                      .{ .set_parameter = .{ .parameter = 2, .value_q16 = -65536 } },
        .{ .context_boolean = .{ .key = 3, .value = true } },                    .{ .context_integer = .{ .key = 4, .value = std.math.minInt(i64) } },
        .{ .context_scalar = .{ .key = 5, .value_q16 = std.math.maxInt(i32) } }, .{ .context_id = .{ .key = 6, .value = std.math.maxInt(u64) } },
        .{ .trigger_stinger = 7 },                                               .{ .begin_duck = .{ .request = 8, .preset = 9 } },
        .{ .end_duck = 10 },                                                     .{ .seek_cue = .{ .segment = 11, .cue = 12 } },
        .{ .seek_frame = .{ .segment = 13, .frame = 0 } },                       .pause,
        .@"resume",                                                              .stop_boundary,
        .stop_emergency,
    };
    var inputs: [payloads.len]s.Input = undefined;
    for (payloads, 0..) |payload, i| {
        inputs[i] = request(1, i);
        inputs[i].payload.request.payload = payload;
    }
    var bytes: [4096]u8 = undefined;
    const encoded = try trace.encode(s.Input, &bytes, header(), &inputs);
    var decoded = try trace.decode(s.Input, a, encoded, 32);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(inputs, decoded.records[0..inputs.len].*);
}
test "replay device worker failure acoustic budget and all admission dispositions" {
    var d: s.Input = .{ .position = .{ .accepted_control_frame = 512, .control_tick = 3, .input_order = 0 }, .payload = .{ .device = .{ .kind = .flush, .device_epoch = 1, .next_device_epoch = 2, .render_frontier = 512, .submitted_frontier = 480, .delivered = 470, .delivery_quality = .estimated, .delivery_error = 10, .flush_start = 480, .flush_end = 512, .hardware_tail_known = false, .hardware_tail_start = 0, .hardware_tail_end = 0, .recovery = .resume_phase, .result = .success } } };
    const original = d;
    try d.validate();
    d.payload.device.delivery_error = 0;
    try std.testing.expectError(error.InvalidEvent, d.validate());
    d = original;
    d.payload.device.next_device_epoch = 1;
    try std.testing.expectError(error.InvalidEvent, d.validate());
    var w = worker();
    w.payload.worker.state = .failed;
    w.payload.worker.available_frames = 0;
    w.payload.worker.failure_code = 1;
    try w.validate();
    var gate = admission();
    gate.payload.admission.kind = .invalidations;
    gate.payload.admission.disposition = .late;
    try gate.validate();
    const inputs = [_]s.Input{
        w,                                                                                                                                                                                                                              gate,                                                                                                                                                                                           original,
        .{ .position = .{ .accepted_control_frame = 512, .control_tick = 3, .input_order = 1 }, .payload = .{ .budget = .{ .kind = .voice, .capacity = 64, .available = 0, .reservation_id = 1, .required = 4, .admitted = false } } }, .{ .position = .{ .accepted_control_frame = 512, .control_tick = 3, .input_order = 2 }, .payload = .{ .acoustic = .{ .context = 1, .parameter = 2, .value_q16 = 345, .source_version = 1 } } },
    };
    var bytes: [4096]u8 = undefined;
    const encoded = try trace.encode(s.Input, &bytes, header(), &inputs);
    var decoded = try trace.decode(s.Input, a, encoded, 10);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(inputs, decoded.records[0..inputs.len].*);
}
test "worker failed cancelled and not-ready facts also bind the actual immutable job" {
    inline for ([_]s.Readiness{ .failed, .cancelled, .not_ready }) |state| {
        var input = worker();
        input.payload.worker.state = state;
        input.payload.worker.available_frames = 0;
        input.payload.worker.failure_code = if (state == .failed) 1 else 0;
        var consumer: Consumer = .{ .bad_job = true };
        var driver = try r.Driver.init(header(), header(), &.{input});
        try std.testing.expectError(error.HashMismatch, driver.injectTick(2, &consumer));
        try std.testing.expectEqual(@as(usize, 0), consumer.count);
    }
    var input = worker();
    input.payload.worker.operation = .seek;
    input.payload.worker.group = 1;
    input.payload.worker.layer = 2;
    input.payload.worker.target_cursor = 500;
    input.payload.worker.pcm_start = 500;
    input.payload.worker.pcm_end = 501;
    input.payload.worker.realize_frame = 1024;
    var consumer: Consumer = .{};
    var driver = try r.Driver.init(header(), header(), &.{input});
    try std.testing.expectError(error.ResourceNotPrepared, driver.injectTick(2, &consumer));
}

test "ready seek cannot release a matching hashed PCM range that misses its target" {
    var input = worker();
    input.payload.worker.operation = .seek;
    input.payload.worker.group = 1;
    input.payload.worker.layer = 2;
    input.payload.worker.target_cursor = 1;
    try std.testing.expectError(error.InvalidEvent, input.validate());
    input.payload.worker.target_cursor = 0;
    try input.payload.worker.validateWindow();
    input.payload.worker.pcm_start = 2;
    input.payload.worker.pcm_end = 3;
    try std.testing.expectError(error.InvalidEvent, input.payload.worker.validateWindow());
}
