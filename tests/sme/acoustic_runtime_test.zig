const std = @import("std");
const bank = @import("sme-bank");
const fixture = @import("sme-music-policy-fixture");
const ar = @import("sme-acoustic-runtime");
const recording = @import("sme-trace");
const trace = recording.schema;
const raw = trace.acoustic_observation;
const t = std.testing;
fn runtime() !ar.Runtime {
    const session = try fixture.Session.create(t.allocator, true);
    defer session.deinit();
    try session.attach();
    var built = try session.build();
    defer built.deinit();
    var loaded = try bank.MusicBank.load(t.allocator, built.bytes);
    defer loaded.deinit();
    var owned = try bank.music_policy_adapter.Owned.init(t.allocator, loaded.metadata, loaded.tables, 48000);
    defer owned.deinit();
    return ar.Runtime.init(&owned, .{ .context = 1, .asset_generation = loaded.metadata.generation, .transport_epoch = 2, .device_epoch = 3, .profile = owned.acoustics[0].profile_id }, 0);
}
fn position(frame: u64, order: u64) trace.Position {
    return .{ .accepted_control_frame = frame, .control_tick = order, .input_order = 0 };
}
fn absent(frame: u64) raw.Lane {
    return .{ .status = .unavailable, .available_frame = frame };
}
fn observation(r: ar.Runtime, frame: u64, version: u64) raw.Observation {
    return .{ .context = r.identity.context, .asset_generation = r.identity.asset_generation, .transport_epoch = r.identity.transport_epoch, .device_epoch = r.identity.device_epoch, .profile = r.identity.profile, .parameter = r.entries[0].parameter, .input = r.entries[0].input, .gpu = raw.Lane.fromScalar(1, frame, frame, version), .cpu = absent(frame) };
}
fn encode(value: raw.Observation, bytes: []u8) ![]const u8 {
    var encoder: recording.codec.Encoder = .{ .bytes = bytes };
    try encoder.put(value);
    return bytes[0..encoder.offset];
}
test "TASK015 raw lane conversion records nonfinite overflow and ties even facts" {
    try t.expectEqual(raw.Status.nonfinite, raw.Lane.fromScalar(std.math.nan(f64), 7, 9, 2).status);
    try t.expectEqual(raw.Status.nonfinite, raw.Lane.fromScalar(std.math.inf(f64), 7, 9, 2).status);
    try t.expectEqual(raw.Status.out_of_range, raw.Lane.fromScalar(32768, 7, 9, 2).status);
    const scalar = raw.Lane.fromScalar(2.5 / 65536, 7, 9, 2);
    try t.expectEqual(@as(?i32, 2), scalar.value_q16);
    try t.expectEqual(@as(?u64, 7), scalar.captured_frame);
    try t.expectEqual(@as(u64, 9), scalar.available_frame);
    try t.expectEqual(@as(?u64, 2), scalar.source_version);
}
test "TASK015 owned actual bank policies outlive adapter and reject wrong identity atomically" {
    var r = try runtime();
    const before = r;
    var event = observation(r, 0, 1);
    event.asset_generation += 1;
    try t.expectError(error.StaleIdentity, r.observeAcoustic(position(0, 1), event));
    try t.expectEqualDeep(before.entries[0], r.entries[0]);
    try t.expectEqual(before.frontier, r.frontier);
    try t.expectEqual(@as(?trace.Position, null), r.previous_observation);
    event = observation(r, 0, 1);
    const result = try r.observeAcoustic(position(0, 1), event);
    try t.expectEqual(@as(u64, 1), result.mapped.acoustic.?.source_version);
}
test "TASK015 actual raw replay recomputes same mapping with different callback partitions" {
    var live = try runtime();
    var replayed = live;
    const event = observation(live, 0, 1);
    const initial = try live.observeAcoustic(position(0, 1), event);
    var bytes: [256]u8 = undefined;
    const replay_initial = try replayed.replayEncoded(position(0, 1), try encode(event, &bytes));
    try t.expectEqualDeep(initial, replay_initial);
    const whole = try live.advance(12000);
    for (1..12001) |frame| _ = try replayed.advance(@intCast(frame));
    const divided = try replayed.advance(12000);
    try t.expectEqualDeep(whole.values[0..whole.count], divided.values[0..divided.count]);
    try t.expectEqualDeep(live.entries[0], replayed.entries[0]);
    try t.expectEqualDeep(live.previous_observation, replayed.previous_observation);
    try replayed.verifyReplayComplete();
}
test "TASK015 raw CPU fallback retains future capture and conversion failure evidence" {
    var r = try runtime();
    var event = observation(r, 0, 1);
    event.gpu.captured_frame = 1;
    event.cpu = raw.Lane.fromScalar(0.5, 0, 0, 2);
    const future = try r.observeAcoustic(position(0, 1), event);
    try t.expectEqual(@import("sme-acoustic-mapping").Rejection.future_capture, future.mapped.gpu);
    try t.expectEqual(@import("sme-acoustic-mapping").Source.cpu, future.mapped.source);
    event = observation(r, 10, 3);
    event.gpu = raw.Lane.fromScalar(std.math.nan(f64), 10, 10, 3);
    event.cpu = raw.Lane.fromScalar(0.25, 10, 10, 4);
    const failed = try r.observeAcoustic(position(10, 2), event);
    try t.expectEqual(raw.Status.nonfinite, failed.gpu_status);
    try t.expectEqual(@as(u64, 4), failed.mapped.state.sample.?.source_version);
}
test "TASK015 explicit raw missing freezes evaluated value and never accepts missing version" {
    var r = try runtime();
    _ = try r.observeAcoustic(position(0, 1), observation(r, 0, 1));
    var event = observation(r, 1200, 2);
    event.gpu = .{ .status = .missing, .available_frame = 1200, .captured_frame = 1199, .source_version = 2 };
    const missing = try r.observeAcoustic(position(1200, 2), event);
    try t.expect(missing.mapped.value_q16 > 16384);
    try t.expectEqual(@as(?trace.Acoustic, null), missing.mapped.acoustic);
    try t.expectEqual(@as(u64, 1), missing.mapped.state.sample.?.source_version);
    const later = try r.advance(2400);
    try t.expectEqual(missing.mapped.value_q16, later.values[0].value_q16);
}
test "TASK015 raw first missing and no-observation callbacks do not invent source history" {
    var r = try runtime();
    var event = observation(r, 10, 1);
    event.gpu = absent(10);
    const missing = try r.observeAcoustic(position(10, 1), event);
    try t.expectEqual(@as(?trace.Acoustic, null), missing.mapped.acoustic);
    const advanced = try r.advance(99);
    try t.expectEqual(@as(?u64, null), advanced.values[0].retained_source_version);
    try t.expectEqual(@as(i32, 16384), advanced.values[0].value_q16);
    try t.expectEqualDeep(position(10, 1), r.previous_observation.?);
}
test "TASK015 raw loss is recorded explicitly and cannot qualify complete replay" {
    var r = try runtime();
    var replayed = r;
    var event = observation(r, 0, 1);
    event.gpu = .{ .status = .overflow, .available_frame = 0, .lost_count = 7 };
    const result = try r.observeAcoustic(position(0, 1), event);
    try t.expect(!result.recording_complete);
    try t.expectEqual(@as(?trace.Acoustic, null), result.mapped.acoustic);
    try t.expectError(error.IncompleteTrace, r.verifyReplayComplete());
    var bytes: [256]u8 = undefined;
    try t.expectError(error.IncompleteTrace, replayed.replayEncoded(position(0, 1), try encode(event, &bytes)));
    try t.expectEqual(@as(?trace.Position, null), replayed.previous_observation);
    const inputs = [_]trace.Input{.{ .position = position(0, 1), .payload = .{ .acoustic_observation = event } }};
    try t.expectError(error.IncompleteTrace, recording.replay.validateSequence(&inputs));
}
test "TASK015 raw versions invalid availability enum trailing bytes and order reject" {
    var r = try runtime();
    var event = observation(r, 0, 1);
    event.schema_version = 2;
    try t.expectError(error.UnknownVersion, r.observeAcoustic(position(0, 1), event));
    event = observation(r, 0, 1);
    event.gpu.available_frame = 1;
    try t.expectError(error.FutureAvailability, r.observeAcoustic(position(0, 1), event));
    event = observation(r, 0, 1);
    var bytes: [256]u8 = undefined;
    const encoded = try encode(event, &bytes);
    bytes[encoded.len] = 0;
    try t.expectError(error.TrailingBytes, r.replayEncoded(position(0, 1), bytes[0 .. encoded.len + 1]));
    // Version(2) + six identity fields(48): input is the next byte.
    bytes[50] = 255;
    try t.expectError(error.InvalidEnum, r.replayEncoded(position(0, 1), encoded));
    _ = try r.observeAcoustic(position(0, 1), event);
    _ = try r.advance(100);
    try t.expectError(error.InvalidOrder, r.observeAcoustic(position(99, 2), observation(r, 99, 2)));
    try t.expectError(error.InvalidOrder, r.observeAcoustic(position(100, 1), observation(r, 100, 2)));
}
const AcousticReplayConsumer = struct {
    runtime: ar.Runtime,
    pub fn observeAcoustic(self: *@This(), p: trace.Position, event: raw.Observation) !ar.Outcome {
        return self.runtime.observeAcoustic(p, event);
    }
    pub fn preparePcm(_: *@This(), _: trace.Worker) !recording.replay.PreparedPcm {
        return error.UnsupportedOperation;
    }
    pub fn computedBatch(_: *@This(), _: u64, _: trace.BatchKind) !recording.replay.ComputedBatch {
        return error.UnsupportedOperation;
    }
    pub fn releaseBatch(_: *@This(), _: recording.replay.GateRelease) !recording.replay.GateObservation {
        return error.UnsupportedOperation;
    }
    pub fn inject(_: *@This(), _: trace.Input) !void {
        return error.UnsupportedOperation;
    }
    pub fn verifyReplayComplete(self: *@This()) !void {
        try self.runtime.verifyReplayComplete();
    }
};
test "TASK015 actual replay Driver dispatches raw tag11 into owned mapper only once" {
    const r = try runtime();
    const inputs = [_]trace.Input{.{ .position = position(0, 1), .payload = .{ .acoustic_observation = observation(r, 0, 1) } }};
    try recording.replay.validateSequence(&inputs);
    // This exercises input dispatch, not a claim of whole-runtime recording.
    var driver: recording.replay.Driver = .{ .inputs = &inputs };
    var consumer: AcousticReplayConsumer = .{ .runtime = r };
    try t.expectEqual(@as(usize, 1), try driver.injectTick(1, &consumer));
    try t.expectEqual(@as(u64, 1), consumer.runtime.entries[0].state.sample.?.source_version);
    try driver.finish(&consumer);
    try t.expectEqual(@as(u16, 6), @intFromEnum(trace.InputTag.acoustic));
    try t.expectEqual(@as(u16, 10), @intFromEnum(trace.InputTag.readiness_snapshot));
    try t.expectEqual(@as(u16, 11), @intFromEnum(trace.InputTag.acoustic_observation));
}
