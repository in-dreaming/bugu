//! TASK019 schema/ownership tests only. Numeric fixtures are protocol test data,
//! never a fake runtime producer, replay recomputation or debugger qualification.
const std = @import("std");
const model = @import("sme-debug-model");
const protocol = model.protocol;
const trace = protocol.trace;
const s = trace.schema;
const music = @import("music");
const a = std.testing.allocator;

fn header() trace.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(0x11), .profile = 1, .seed = 7, .initial_state_hash = @splat(0x22), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(0x33) };
}
fn limits() protocol.Limits {
    // Test profile only, not a release/debug endpoint capacity choice.
    return .{ .max_encoded_bytes = 16 * 1024, .max_retained_bytes = 16 * 1024, .max_inputs = 8, .max_schedule_entries = 8 };
}
fn request() trace.Input {
    return .{ .position = .{ .accepted_control_frame = 128, .control_tick = 2, .input_order = 5 }, .payload = .{ .request = .{ .request_id = 1, .producer = 1, .producer_order = 0, .context = 1, .payload = .{ .set_state = .{ .state = 10, .priority = 1 } } } } };
}
fn output() trace.ScheduleEntry {
    return .{ .event = .{ .kind = .executed, .command_id = 1, .context = 1, .plan_id = 1, .phase_id = 1, .plan_epoch = 1, .transport_epoch = 1, .asset_generation = 1, .planned_frame = 512, .executed_frame = 512, .accepted_control_frame = 128, .sequence = 42 } };
}
fn status() music.MusicRuntimeStatusV1 {
    return .{ .context = 1, .kind = .offline, .state = .ready, .bank = null, .bank_content_hash = @splat(0), .committed_state = @enumFromInt(0), .committed_segment = @enumFromInt(0), .render_frame = 0, .transport_epoch = 0, .pending = false, .outstanding_sample_leases = 0, .observation_sequence = 0, .complete = true, .dropped_observations = 0 };
}
/// Deliberately omit semantic validation to construct invalid on-disk fixtures.
/// Bytes still use the existing TASK004 canonical codec, never native structs.
fn unchecked(comptime T: type, bytes: []u8, h: trace.Header, rows: []const T) ![]const u8 {
    var encoder: trace.codec.Encoder = .{ .bytes = bytes };
    try encoder.put(if (T == trace.Input) trace.replay_magic else trace.schedule_magic);
    try encoder.put(h);
    try encoder.put(@as(u32, @intCast(rows.len)));
    for (rows) |row| {
        var scratch: [s.max_record_bytes]u8 = undefined;
        var record: trace.codec.Encoder = .{ .bytes = &scratch };
        try record.put(row);
        try encoder.put(@as(u16, @intCast(record.offset)));
        for (scratch[0..record.offset]) |byte| try encoder.put(byte);
    }
    return bytes[0..encoder.offset];
}

test "T019 owned recording rows retain exact accepted planned and executed facts" {
    var input_storage: [4096]u8 = undefined;
    var output_storage: [4096]u8 = undefined;
    const input_bytes = try trace.encode(trace.Input, &input_storage, header(), &.{request()});
    const schedule_bytes = try trace.encode(trace.ScheduleEntry, &output_storage, header(), &.{output()});
    var view: model.RecordingModel = .{};
    defer view.deinit();
    try view.open(a, input_bytes, schedule_bytes, limits());
    @memset(&input_storage, 0);
    @memset(&output_storage, 0);
    try std.testing.expectEqual(model.RecordingState.inspected, view.state);
    try std.testing.expectEqual(model.RecomputeState.not_run, view.recomputeState());
    try std.testing.expectEqual(@as(usize, 1), view.inputCount());
    try std.testing.expectEqualDeep(request(), view.inputAt(0).?.fact);
    try std.testing.expectEqual(s.InputTag.request, view.inputAt(0).?.tag());
    try std.testing.expectEqualDeep(output(), view.scheduleAt(0).?.fact);
    try std.testing.expectEqual(s.ScheduleEntryTag.event, view.scheduleAt(0).?.tag());
    try std.testing.expectEqual(@as(u64, 128), view.inputAt(0).?.fact.position.accepted_control_frame);
    try std.testing.expectEqual(@as(u64, 512), view.scheduleAt(0).?.fact.event.planned_frame);
    try std.testing.expectEqual(@as(u64, 512), view.scheduleAt(0).?.fact.event.executed_frame);
    // Browse EOF is not a replay-success result.
    try std.testing.expect(view.inputAt(1) == null and view.scheduleAt(1) == null);
    try std.testing.expectEqual(model.RecomputeState.not_run, view.recomputeState());
}

test "T019 empty valid files remain inspection only and ordinal is not command sequence" {
    var input_storage: [4096]u8 = undefined;
    var output_storage: [4096]u8 = undefined;
    const inputs = try trace.encode(trace.Input, &input_storage, header(), &.{});
    var second = output();
    second.event.kind = .published;
    // Equal command sequence at different lifecycle observations is legal.
    const schedule = try trace.encode(trace.ScheduleEntry, &output_storage, header(), &.{ second, output() });
    var view: model.RecordingModel = .{};
    defer view.deinit();
    try view.open(a, inputs, schedule, limits());
    try std.testing.expectEqual(@as(usize, 0), view.inputCount());
    try std.testing.expectEqual(@as(usize, 1), view.scheduleAt(1).?.ordinal);
    try std.testing.expectEqual(@as(u64, 42), view.scheduleAt(1).?.fact.event.sequence);
    try std.testing.expectEqual(model.RecomputeState.not_run, view.recomputeState());
}

test "T019 worker readiness admission and device inputs preserve their own typed facts" {
    var input_storage: [4096]u8 = undefined;
    var output_storage: [4096]u8 = undefined;
    const worker: trace.Input = .{ .position = .{ .accepted_control_frame = 129, .control_tick = 2, .input_order = 6 }, .payload = .{ .worker = .{ .job = 1, .asset = 2, .generation = 1, .transport_epoch = 1, .operation = .prefetch, .state = .not_ready, .pcm_start = 0, .pcm_end = 100, .available_frames = 0, .channel_count = 2, .content_hash = @splat(0), .readiness_version = 1, .failure_code = 0, .group = 0, .layer = 0, .loop_epoch = 0, .target_cursor = 0, .realize_frame = 512, .job_descriptor_hash = @splat(0x44) } } };
    const readiness: trace.Input = .{ .position = .{ .accepted_control_frame = 130, .control_tick = 2, .input_order = 7 }, .payload = .{ .readiness_snapshot = .{ .facts = .{ .context = 1, .asset = 2, .generation = 1, .transport_epoch = 1, .control_epoch = 1, .snapshot_version = 1, .profile = 1, .profile_hash = @splat(0x55), .resident_chunk_first = 0, .resident_chunk_count = 0, .pcm_start = 0, .pcm_end = 100, .available_frames = 0, .queued_bytes = 400, .queued_frames = 100, .backlog_frames = 100, .backlog_jobs = 1, .throughput_pcm_frames_per_second = null, .measurement_version = 1 }, .expected = .{ .estimated_ready_frame = null, .watermark_frames = 64, .deadline_frame = 512, .ready = false } } } };
    const device: trace.Input = .{ .position = .{ .accepted_control_frame = 131, .control_tick = 2, .input_order = 8 }, .payload = .{ .device = .{ .kind = .observation, .device_epoch = 1, .next_device_epoch = 0, .render_frontier = 256, .submitted_frontier = 128, .delivered = 0, .delivery_quality = .unavailable, .delivery_error = 0, .flush_start = 0, .flush_end = 0, .hardware_tail_known = false, .hardware_tail_start = 0, .hardware_tail_end = 0, .recovery = .restart_at_bar, .result = .observed } } };
    const admission: trace.Input = .{ .position = .{ .accepted_control_frame = 132, .control_tick = 2, .input_order = 9 }, .payload = .{ .admission = .{ .batch_id = 1, .content_hash = @splat(0x66), .kind = .commands, .gate = 4, .frame = 256, .commit_horizon = 256, .gate_order = 1, .disposition = .admitted } } };
    const facts = [_]trace.Input{ request(), worker, readiness, device, admission };
    const inputs = try trace.encode(trace.Input, &input_storage, header(), &facts);
    const schedule = try trace.encode(trace.ScheduleEntry, &output_storage, header(), &.{});
    var view: model.RecordingModel = .{};
    defer view.deinit();
    try view.open(a, inputs, schedule, limits());
    for (facts, 0..) |fact, index| try std.testing.expectEqualDeep(fact, view.inputAt(index).?.fact);
    try std.testing.expectEqual(s.InputTag.worker, view.inputAt(1).?.tag());
    try std.testing.expectEqual(s.InputTag.readiness_snapshot, view.inputAt(2).?.tag());
    try std.testing.expectEqual(s.InputTag.device, view.inputAt(3).?.tag());
    try std.testing.expectEqual(s.InputTag.admission, view.inputAt(4).?.tag());
    try std.testing.expectEqual(model.RecomputeState.not_run, view.recomputeState());
}

test "T019 encoded retained count and header mismatch limits fail before allocation" {
    var input_storage: [4096]u8 = undefined;
    var output_storage: [4096]u8 = undefined;
    const inputs = try trace.encode(trace.Input, &input_storage, header(), &.{request()});
    const schedule = try trace.encode(trace.ScheduleEntry, &output_storage, header(), &.{output()});
    var no_memory: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&no_memory);
    var cap = limits();
    cap.max_encoded_bytes = inputs.len + schedule.len - 1;
    try std.testing.expectError(error.MessageTooLarge, protocol.Recording.open(fixed.allocator(), inputs, schedule, cap));
    cap = limits();
    cap.max_retained_bytes = @sizeOf(trace.Input) + @sizeOf(trace.ScheduleEntry) - 1;
    try std.testing.expectError(error.RetainedLimitExceeded, protocol.Recording.open(fixed.allocator(), inputs, schedule, cap));
    cap = limits();
    cap.max_inputs = 0;
    try std.testing.expectError(error.RecordLimitExceeded, protocol.Recording.open(fixed.allocator(), inputs, schedule, cap));
    var other = header();
    other.seed += 1;
    const mismatch = try trace.encode(trace.ScheduleEntry, &output_storage, other, &.{output()});
    try std.testing.expectError(error.InvalidHeader, protocol.Recording.open(fixed.allocator(), inputs, mismatch, limits()));
    try std.testing.expectEqual(@as(usize, 0), fixed.end_index);
}

test "T019 incomplete header and truncated prefix reject with no stale prior rows" {
    var input_storage: [4096]u8 = undefined;
    var output_storage: [4096]u8 = undefined;
    const inputs = try trace.encode(trace.Input, &input_storage, header(), &.{request()});
    const schedule = try trace.encode(trace.ScheduleEntry, &output_storage, header(), &.{output()});
    var view: model.RecordingModel = .{};
    defer view.deinit();
    try view.open(a, inputs, schedule, limits());
    var h = header();
    h.complete = false;
    const incomplete = try unchecked(trace.Input, &input_storage, h, &.{request()});
    try std.testing.expectError(error.IncompleteTrace, view.open(a, incomplete, schedule, limits()));
    try std.testing.expectEqual(model.RecordingState.rejected, view.state);
    try std.testing.expectEqual(model.Issue.incomplete, view.issue.?);
    try std.testing.expectEqual(model.RecomputeState.incomplete, view.recomputeState());
    try std.testing.expect(view.inputAt(0) == null and view.scheduleAt(0) == null);
    try std.testing.expectError(error.Truncated, view.open(a, incomplete[0..7], schedule, limits()));
    try std.testing.expectEqual(model.RecomputeState.incomplete, view.recomputeState());
}

test "T019 unknown schema malformed row invalid order trailing data and record EOF fail closed" {
    var input_storage: [4096]u8 = undefined;
    var output_storage: [4096]u8 = undefined;
    const schedule = try trace.encode(trace.ScheduleEntry, &output_storage, header(), &.{output()});
    var h = header();
    h.schema_version += 1;
    var view: model.RecordingModel = .{};
    defer view.deinit();
    const version = try unchecked(trace.Input, &input_storage, h, &.{request()});
    try std.testing.expectError(error.UnknownVersion, view.open(a, version, schedule, limits()));
    const duplicate = try unchecked(trace.Input, &input_storage, header(), &.{ request(), request() });
    try std.testing.expectError(error.InvalidOrder, view.open(a, duplicate, schedule, limits()));
    const inputs = try trace.encode(trace.Input, &input_storage, header(), &.{request()});
    input_storage[inputs.len] = 0;
    try std.testing.expectError(error.TrailingBytes, view.open(a, input_storage[0 .. inputs.len + 1], schedule, limits()));
    try std.testing.expectError(error.InvalidLength, view.open(a, inputs, schedule[0 .. schedule.len - 1], limits()));
    try std.testing.expectEqual(model.Issue.truncated_or_invalid_length, view.issue.?);
    try std.testing.expectEqual(model.RecomputeState.incomplete, view.recomputeState());
    // Zero-length row fails the existing codec instead of publishing a default.
    const row_offset = 8 + trace.codec.maxSize(trace.Header) + 4;
    input_storage[row_offset] = 0;
    input_storage[row_offset + 1] = 0;
    try std.testing.expectError(error.Truncated, view.open(a, inputs, schedule, limits()));
    try std.testing.expectEqual(model.RecordingState.rejected, view.state);
    try std.testing.expect(view.inputAt(0) == null and view.scheduleAt(0) == null);
}

test "T019 recorded acoustic overflow remains incomplete even with complete header" {
    var input_storage: [4096]u8 = undefined;
    var output_storage: [4096]u8 = undefined;
    const lost: trace.Input = .{ .position = request().position, .payload = .{ .acoustic_observation = .{ .context = 1, .asset_generation = 1, .transport_epoch = 1, .device_epoch = 1, .profile = 1, .parameter = 1, .input = .openness, .gpu = .{ .status = .overflow, .available_frame = 128, .lost_count = 2 }, .cpu = .{ .status = .unavailable, .available_frame = 128 } } } };
    const inputs = try unchecked(trace.Input, &input_storage, header(), &.{lost});
    const schedule = try trace.encode(trace.ScheduleEntry, &output_storage, header(), &.{});
    var view: model.RecordingModel = .{};
    defer view.deinit();
    try std.testing.expectError(error.IncompleteTrace, view.open(a, inputs, schedule, limits()));
    try std.testing.expectEqual(model.RecomputeState.incomplete, view.recomputeState());
}

fn allocationExercise(allocator: std.mem.Allocator) !void {
    var input_storage: [4096]u8 = undefined;
    var output_storage: [4096]u8 = undefined;
    const inputs = try trace.encode(trace.Input, &input_storage, header(), &.{request()});
    const schedule = try trace.encode(trace.ScheduleEntry, &output_storage, header(), &.{output()});
    var view: model.RecordingModel = .{};
    defer view.deinit();
    try view.open(allocator, inputs, schedule, limits());
}
test "T019 both decoder allocation failure paths release their owned arrays" {
    try std.testing.checkAllAllocationFailures(a, allocationExercise, .{});
}

test "T019 status is copied and duplicate latest publication is not a trace gap" {
    var view: model.StatusModel = .{};
    var value = status();
    try std.testing.expectEqual(model.StatusUpdate.initial, try view.accept(value));
    try std.testing.expectEqual(model.StatusUpdate.unchanged, try view.accept(value));
    value.observation_sequence = 4;
    value.render_frame = 256;
    try std.testing.expectEqual(model.StatusUpdate.advanced, try view.accept(value));
    value.render_frame = 999;
    try std.testing.expectEqual(@as(u64, 256), view.latest.?.render_frame);
    try std.testing.expectEqual(@as(u64, 3), view.skipped_publications);
    try std.testing.expect(!view.saw_incomplete and !view.saw_dropped_observations);
}

test "T019 status loss stays visible and rejected values do not overwrite last fact" {
    var view: model.StatusModel = .{};
    var value = status();
    value.observation_sequence = 1;
    value.complete = false;
    value.dropped_observations = 2;
    _ = try view.accept(value);
    const preserved = view;
    value.context = 2;
    try std.testing.expectError(error.WrongContext, view.accept(value));
    value.context = 1;
    value.observation_sequence = 0;
    try std.testing.expectError(error.InvalidOrder, view.accept(value));
    value.observation_sequence = 1;
    value.pending = true;
    try std.testing.expectError(error.ConflictingObservation, view.accept(value));
    try std.testing.expectEqualDeep(preserved, view);
    value.observation_sequence = 2;
    value.complete = true;
    _ = try view.accept(value);
    try std.testing.expect(view.saw_incomplete and view.saw_dropped_observations);
    value.observation_sequence = 3;
    value.dropped_observations = 0;
    try std.testing.expectError(error.InvalidOrder, view.accept(value));
}

test "T019 status version context and bank identity fail closed" {
    var view: model.StatusModel = .{};
    var value = status();
    value.version = 2;
    try std.testing.expectError(error.SnapshotVersionMismatch, view.accept(value));
    value = status();
    value.context = 0;
    try std.testing.expectError(error.InvalidStatus, view.accept(value));
    value = status();
    value.bank = .{ .context = 2, .handle = .{ .index = 0, .generation = 1 }, .asset_generation = 1 };
    try std.testing.expectError(error.InvalidStatus, view.accept(value));
    value.bank.?.context = 1;
    _ = try view.accept(value);
    value.observation_sequence = 1;
    value.kind = .shipping_game;
    try std.testing.expectError(error.WrongContext, view.accept(value));
}
