//! Protocol/verification harness only. No successful runtime migration, restore,
//! decoder or generation activation is claimed by these schema tests.
const std = @import("std");
const t = @import("sme-trace");
const s = t.schema;
const l = s.lifecycle;
const r = t.replay;
const a = std.testing.allocator;
fn header() s.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .profile = 1, .seed = 7, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(3) };
}
const bank_bytes = "bank resource hash fixture, not a compiled MusicBank";
const map_bytes = "migration resource hash fixture, not a runtime MigrationMap";
const snapshot_bytes = "snapshot resource hash fixture, not a runtime capture";
fn identity() l.BankIdentity {
    return .{ .major = 1, .minor = 0, .build_id = 1, .generation = 1, .content_hash = @splat(7) };
}
fn bank() l.BankResource {
    return .{ .identity = identity(), .byte_size = bank_bytes.len, .bytes_hash = r.hashPcm(bank_bytes) };
}
fn snapshot() l.SnapshotResource {
    return .{ .schema_version = 1, .byte_size = snapshot_bytes.len, .bytes_hash = r.hashPcm(snapshot_bytes), .bank_build_id = 1, .bank_generation = 1, .capture_render_frame = 128 };
}
fn migration() l.MigrationResource {
    return .{ .identity = .{ .schema_version = 1, .content_hash = @splat(8), .from_build_id = 1, .to_build_id = 1, .history_policy_id = 99 }, .byte_size = map_bytes.len, .bytes_hash = r.hashPcm(map_bytes), .required_capabilities = 0 };
}
fn restore() l.Restore {
    return .{ .snapshot = snapshot(), .target_bank = identity(), .migration = migration(), .reanchor_frontier = 256 };
}
fn lifecycle(payload: l.LifecyclePayload, order: u64) s.Input {
    return .{ .position = .{ .accepted_control_frame = 256, .control_tick = 1, .input_order = order }, .payload = .{ .lifecycle = .{ .operation_id = order + 1, .context = 1, .producer = 1, .producer_order = order, .expected_transport_epoch = 1, .payload = payload } } };
}
fn intent(operation: l.GenerationOperation) l.GenerationIntent {
    return .{ .transaction_id = 1, .context = 1, .producer = 1, .producer_order = 0, .expected_plan_epoch = 1, .expected_transport_epoch = 1, .operation = operation, .active_bank = identity(), .candidate_bank = bank(), .migration = migration(), .policy = .{ .mode = .next_bar, .cue = null, .requested_not_before_frame = 512 } };
}
fn preparation() l.GenerationPreparation {
    return .{ .operation_id = 1, .context = 1, .job = 9, .control_epoch = 1, .transport_epoch = 1, .kind = .restore_state, .state = .ready, .bank = bank(), .migration = migration(), .snapshot = snapshot(), .failure_code = 0 };
}
fn resources() r.PreparedGeneration {
    return .{ .bank = .{ .reference = bank(), .bytes = bank_bytes }, .migration = .{ .reference = migration(), .bytes = map_bytes }, .snapshot = .{ .reference = snapshot(), .bytes = snapshot_bytes } };
}
fn transaction() s.TransactionRecord {
    return .{ .operation = .hot_reload, .stage = .no_op, .context = 1, .transaction_id = 1, .sequence = 2, .accepted_control_frame = 256, .effective_frame = 256, .old_bank = identity(), .new_bank = identity(), .old_plan_epoch = 1, .new_plan_epoch = 1, .old_transport_epoch = 1, .new_transport_epoch = 1, .migration = null, .policy = .{ .mode = .next_bar, .cue = null, .requested_not_before_frame = null }, .snapshot_hash = null, .snapshot_capture_frame = 0, .plan_id = 0, .phase_id = 0, .phase_order = 0, .executed_prefix_count = 0, .cancelled_suffix_start = 0, .cancelled_suffix_count = 0, .source_segment = 0, .fill_segment = 0, .target_segment = 0, .cursor = 0, .result = .success, .reason = .none };
}
fn event() s.ScheduleRecord {
    return .{ .kind = .executed, .context = 1, .command_id = 1, .plan_id = 1, .phase_id = 1, .plan_epoch = 1, .transport_epoch = 1, .asset_generation = 1, .result = .success };
}

test "replay lifecycle and generation intents round-trip without injecting results" {
    const inputs = [_]s.Input{
        lifecycle(.{ .initialize = .{ .mode = .offline, .seed = 7, .profile = 1, .profile_hash = @splat(3) } }, 0),
        lifecycle(.{ .load_bank = bank() }, 1),
        lifecycle(.{ .start = .{ .bank = identity(), .initial_state = 1 } }, 2),
        lifecycle(.{ .capture_state = identity() }, 3),
        lifecycle(.{ .restore_state = restore() }, 4),
        lifecycle(.{ .unload_bank = identity() }, 5),
        lifecycle(.shutdown, 6),
        .{ .position = .{ .accepted_control_frame = 256, .control_tick = 2, .input_order = 0 }, .payload = .{ .generation_intent = intent(.hot_reload) } },
        .{ .position = .{ .accepted_control_frame = 256, .control_tick = 2, .input_order = 1 }, .payload = .{ .generation_intent = intent(.rollback) } },
        .{ .position = .{ .accepted_control_frame = 256, .control_tick = 3, .input_order = 0 }, .payload = .{ .generation_preparation = preparation() } },
    };
    var bytes: [8192]u8 = undefined;
    const encoded = try t.encode(s.Input, &bytes, header(), &inputs);
    var decoded = try t.decode(s.Input, a, encoded, 20);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(inputs, decoded.records[0..inputs.len].*);
    const json = try t.exportJson(s.Input, a, header(), &inputs, .{});
    defer a.free(json);
    var parsed = try t.importJson(s.Input, a, json, 20);
    defer parsed.deinit();
    try std.testing.expectEqualDeep(inputs, parsed.records[0..inputs.len].*);
}
test "replay actual resource bytes mismatch even with unchanged claimed metadata" {
    try r.verifyGeneration(preparation(), resources());
    var bad = resources();
    bad.bank.bytes = "corrupt";
    try std.testing.expectError(error.ResourceNotPrepared, r.verifyGeneration(preparation(), bad));
    var copy: [bank_bytes.len]u8 = bank_bytes.*;
    copy[0] ^= 1;
    bad = resources();
    bad.bank.bytes = &copy;
    try std.testing.expectError(error.HashMismatch, r.verifyGeneration(preparation(), bad));
    var map_copy: [map_bytes.len]u8 = map_bytes.*;
    map_copy[0] ^= 1;
    bad = resources();
    bad.migration.?.bytes = &map_copy;
    try std.testing.expectError(error.HashMismatch, r.verifyGeneration(preparation(), bad));
    var snap_copy: [snapshot_bytes.len]u8 = snapshot_bytes.*;
    snap_copy[0] ^= 1;
    bad = resources();
    bad.snapshot.?.bytes = &snap_copy;
    try std.testing.expectError(error.HashMismatch, r.verifyGeneration(preparation(), bad));
    var reference = snapshot();
    reference.schema_version = 2;
    try std.testing.expectError(error.UnknownVersion, reference.validate());
    var request = intent(.rollback);
    request.migration.?.identity.from_build_id = 2;
    try std.testing.expectError(error.InvalidEvent, request.validate());
    request = intent(.hot_reload);
    request.policy.mode = .authored_cue;
    try std.testing.expectError(error.InvalidEvent, request.validate());
    request.policy.cue = 3;
    try request.validate();
    request.policy.mode = .metadata_only;
    try std.testing.expectError(error.InvalidEvent, request.validate());
}
test "one tagged schedule wire mixed JSON CSV envelope and homogeneous projections" {
    const entries = [_]s.ScheduleEntry{ .{ .event = event() }, .{ .transaction = transaction() } };
    var bytes: [4096]u8 = undefined;
    const encoded = try t.encode(s.ScheduleEntry, &bytes, header(), &entries);
    var decoded = try t.decodeScheduleEntriesEnvelope(a, t.scheduleEnvelope(header(), encoded), 2);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(entries, decoded.records[0..2].*);
    try std.testing.expectError(error.UnexpectedRecordKind, t.decode(s.ScheduleRecord, a, encoded, 2));
    var mismatch = t.scheduleEnvelope(header(), encoded);
    mismatch.header.seed += 1;
    try std.testing.expectError(error.InvalidHeader, t.decodeScheduleEntriesEnvelope(a, mismatch, 2));
    const json = try t.exportJson(s.ScheduleEntry, a, header(), &entries, .{});
    defer a.free(json);
    var parsed = try t.importJson(s.ScheduleEntry, a, json, 2);
    defer parsed.deinit();
    try std.testing.expectEqualDeep(entries, parsed.records[0..2].*);
    const csv = try t.exportCsv(s.ScheduleEntry, a, header(), &entries, .{});
    defer a.free(csv);
    try std.testing.expect(std.mem.indexOf(u8, csv, "ScheduleTraceV2,record,1,0200") != null);
    var flat: [4096]u8 = undefined;
    var tagged: [4096]u8 = undefined;
    try std.testing.expectEqualSlices(u8, try t.encode(s.ScheduleRecord, &flat, header(), &.{event()}), try t.encode(s.ScheduleEntry, &tagged, header(), &.{.{ .event = event() }}));
    const flat_json = try t.exportJson(s.ScheduleRecord, a, header(), &.{event()}, .{});
    defer a.free(flat_json);
    const tagged_json = try t.exportJson(s.ScheduleEntry, a, header(), &.{.{ .event = event() }}, .{});
    defer a.free(tagged_json);
    try std.testing.expectEqualStrings(flat_json, tagged_json);
    var bad = transaction();
    bad.new_plan_epoch = 2;
    try std.testing.expectError(error.InvalidEvent, bad.validate());
    bad = transaction();
    bad.stage = .recovery;
    bad.plan_id = 11;
    bad.executed_prefix_count = 2;
    bad.cancelled_suffix_start = 2;
    bad.cancelled_suffix_count = 3;
    bad.fill_segment = 17;
    bad.cursor = 99;
    try bad.validate();
    try std.testing.expect(@sizeOf(s.ScheduleEntry) <= 512 and t.codec.maxSize(s.ScheduleEntry) <= 512 and @sizeOf(s.Input) <= 512 and t.codec.maxSize(s.Input) <= 512);
}
// This consumer deliberately refuses semantic operations not yet implemented by
// TASK014/016. The driver must not turn verified opaque bytes into success.
const RefusingConsumer = struct {
    injections: usize = 0,
    pub fn computedGenerationTicket(_: *@This(), _: u64) !r.PreparationTicket {
        return r.preparationTicket(preparation());
    }
    pub fn prepareGeneration(_: *@This(), _: l.GenerationPreparation) !r.PreparedGeneration {
        return resources();
    }
    pub fn validateGeneration(_: *@This(), _: l.GenerationPreparation, _: r.PreparedGeneration) !void {
        return error.UnsupportedOperation;
    }
    pub fn prepareRestore(_: *@This(), _: l.Restore) !r.PreparedRestore {
        return .{ .snapshot = resources().snapshot.?, .migration = resources().migration };
    }
    pub fn validateRestore(_: *@This(), _: l.Restore, _: r.PreparedRestore) !void {
        return error.UnsupportedOperation;
    }
    pub fn preparePcm(_: *@This(), _: s.Worker) !r.PreparedPcm {
        return error.UnsupportedOperation;
    }
    pub fn computedBatch(_: *@This(), _: u64, _: s.BatchKind) !r.ComputedBatch {
        return error.UnsupportedOperation;
    }
    pub fn releaseBatch(_: *@This(), _: r.GateRelease) !r.GateObservation {
        return error.UnsupportedOperation;
    }
    pub fn inject(self: *@This(), _: s.Input) !void {
        self.injections += 1;
    }
    pub fn verifyReplayComplete(_: *@This()) !void {}
};
test "verified bytes do not manufacture restore or generation semantic success" {
    const input: s.Input = .{ .position = .{ .accepted_control_frame = 256, .control_tick = 1, .input_order = 0 }, .payload = .{ .generation_preparation = preparation() } };
    var driver = try r.Driver.init(header(), header(), &.{input});
    var consumer: RefusingConsumer = .{};
    try std.testing.expectError(error.UnsupportedOperation, driver.injectTick(1, &consumer));
    try std.testing.expectEqual(@as(usize, 0), consumer.injections);
    try std.testing.expect(driver.poisoned);
    var restore_driver = try r.Driver.init(header(), header(), &.{lifecycle(.{ .restore_state = restore() }, 0)});
    try std.testing.expectError(error.UnsupportedOperation, restore_driver.injectTick(1, &consumer));
    var failed = input;
    failed.payload.generation_preparation.state = .failed;
    failed.payload.generation_preparation.failure_code = 1;
    failed.payload.generation_preparation.transport_epoch = 99;
    var stale = try r.Driver.init(header(), header(), &.{failed});
    try std.testing.expectError(error.ResourceNotPrepared, stale.injectTick(1, &consumer));
}
fn readiness() s.readiness.Observation {
    return .{ .facts = .{ .context = 1, .asset = 2, .generation = 1, .transport_epoch = 1, .control_epoch = 1, .snapshot_version = 1, .profile = 1, .profile_hash = @splat(3), .resident_chunk_first = 0, .resident_chunk_count = 0, .pcm_start = 0, .pcm_end = 0, .available_frames = 0, .queued_bytes = 4096, .queued_frames = 240, .backlog_frames = 240, .backlog_jobs = 1, .throughput_pcm_frames_per_second = 48000, .measurement_version = 1 }, .expected = .{ .estimated_ready_frame = 736, .watermark_frames = 128, .deadline_frame = 4096, .ready = false } };
}
const ReadinessConsumer = struct {
    const FixtureProfile = struct {
        const sample_rate: u64 = 48000;
        const watermark: u64 = 128;
        const deadline: u64 = 4096;
    };
    facts_seen: usize = 0,
    pub fn recomputeReadiness(self: *@This(), position: s.Position, facts: s.readiness.Facts) !s.readiness.Projection {
        if (facts.profile != 1 or !std.mem.allEqual(u8, &facts.profile_hash, 3) or facts.available_frames != 0) return error.ResourceNotPrepared;
        self.facts_seen += 1;
        const estimated: ?u64 = if (facts.throughput_pcm_frames_per_second) |rate| position.accepted_control_frame + @as(u64, @intCast((@as(u128, facts.queued_frames) + facts.backlog_frames) * FixtureProfile.sample_rate + rate - 1)) / rate else null;
        return .{ .estimated_ready_frame = estimated, .watermark_frames = FixtureProfile.watermark, .deadline_frame = FixtureProfile.deadline, .ready = false };
    }
    pub fn preparePcm(_: *@This(), _: s.Worker) !r.PreparedPcm {
        return error.UnsupportedOperation;
    }
    pub fn computedBatch(_: *@This(), _: u64, _: s.BatchKind) !r.ComputedBatch {
        return error.UnsupportedOperation;
    }
    pub fn releaseBatch(_: *@This(), _: r.GateRelease) !r.GateObservation {
        return error.UnsupportedOperation;
    }
    pub fn inject(_: *@This(), _: s.Input) !void {
        return error.UnexpectedInjection;
    }
    pub fn verifyReplayComplete(_: *@This()) !void {}
};
test "readiness receives raw facts only and recomputes estimates under fixture profile" {
    var input: s.Input = .{ .position = .{ .accepted_control_frame = 256, .control_tick = 1, .input_order = 0 }, .payload = .{ .readiness_snapshot = readiness() } };
    var consumer: ReadinessConsumer = .{};
    var driver = try r.Driver.init(header(), header(), &.{input});
    try std.testing.expectEqual(@as(usize, 1), try driver.injectTick(1, &consumer));
    try driver.finish(&consumer);
    input.payload.readiness_snapshot.expected.estimated_ready_frame = 735;
    var wrong = try r.Driver.init(header(), header(), &.{input});
    try std.testing.expectError(error.ReadinessMismatch, wrong.injectTick(1, &consumer));
    try std.testing.expect(wrong.poisoned);
    input.payload.readiness_snapshot = readiness();
    input.payload.readiness_snapshot.facts.throughput_pcm_frames_per_second = null;
    input.payload.readiness_snapshot.expected.estimated_ready_frame = null;
    var unknown = try r.Driver.init(header(), header(), &.{input});
    _ = try unknown.injectTick(1, &consumer);
    input.payload.readiness_snapshot.expected.estimated_ready_frame = 1;
    try std.testing.expectError(error.InvalidEvent, input.validate());
}
test "early generation abort carries no invented target generation or future epoch" {
    var record = transaction();
    record.stage = .abort;
    record.result = .rejected;
    record.reason = .target_not_resident;
    record.new_bank = null;
    record.new_plan_epoch = 0;
    record.new_transport_epoch = 0;
    var bytes: [2048]u8 = undefined;
    const encoded = try t.encode(s.TransactionRecord, &bytes, header(), &.{record});
    var decoded = try t.decode(s.TransactionRecord, a, encoded, 1);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(record, decoded.records[0]);
    record.stage = .publish_candidate;
    try std.testing.expectError(error.InvalidEvent, record.validate());
}
const IncompleteConsumer = struct {
    pending: bool = false,
    pub fn preparePcm(_: *@This(), _: s.Worker) !r.PreparedPcm {
        return error.UnsupportedOperation;
    }
    pub fn computedBatch(_: *@This(), _: u64, _: s.BatchKind) !r.ComputedBatch {
        return error.UnsupportedOperation;
    }
    pub fn releaseBatch(_: *@This(), _: r.GateRelease) !r.GateObservation {
        return error.UnsupportedOperation;
    }
    pub fn inject(self: *@This(), input: s.Input) !void {
        switch (input.payload) {
            .lifecycle, .generation_intent => self.pending = true,
            else => return error.UnsupportedOperation,
        }
    }
    pub fn verifyReplayComplete(self: *@This()) !void {
        if (self.pending) return error.MissingPreparation;
    }
};
test "consumer completeness rejects lifecycle and generation intents lacking preparations" {
    const inputs = [_]s.Input{ lifecycle(.{ .load_bank = bank() }, 0), .{ .position = .{ .accepted_control_frame = 256, .control_tick = 1, .input_order = 0 }, .payload = .{ .generation_intent = intent(.hot_reload) } } };
    for (inputs) |input| {
        var consumer: IncompleteConsumer = .{};
        var driver = try r.Driver.init(header(), header(), &.{input});
        _ = try driver.injectTick(1, &consumer);
        try std.testing.expectError(error.MissingPreparation, driver.finish(&consumer));
    }
}
test "independent golden pins lifecycle generation readiness and mixed transaction wire" {
    const inputs = [_]s.Input{
        lifecycle(.{ .initialize = .{ .mode = .offline, .seed = 7, .profile = 1, .profile_hash = @splat(3) } }, 0),
        lifecycle(.{ .load_bank = bank() }, 1),
        lifecycle(.{ .start = .{ .bank = identity(), .initial_state = 1 } }, 2),
        lifecycle(.{ .capture_state = identity() }, 3),
        lifecycle(.{ .restore_state = restore() }, 4),
        lifecycle(.{ .unload_bank = identity() }, 5),
        lifecycle(.shutdown, 6),
        .{ .position = .{ .accepted_control_frame = 256, .control_tick = 2, .input_order = 0 }, .payload = .{ .generation_intent = intent(.hot_reload) } },
        .{ .position = .{ .accepted_control_frame = 256, .control_tick = 2, .input_order = 1 }, .payload = .{ .generation_intent = intent(.rollback) } },
        .{ .position = .{ .accepted_control_frame = 256, .control_tick = 3, .input_order = 0 }, .payload = .{ .generation_preparation = preparation() } },
        .{ .position = .{ .accepted_control_frame = 256, .control_tick = 3, .input_order = 1 }, .payload = .{ .readiness_snapshot = readiness() } },
    };
    var bytes: [8192]u8 = undefined;
    try std.testing.expectEqualSlices(u8, @embedFile("replay_lifecycle_v2.golden"), try t.encode(s.Input, &bytes, header(), &inputs));
    const entries = [_]s.ScheduleEntry{ .{ .event = event() }, .{ .transaction = transaction() } };
    try std.testing.expectEqualSlices(u8, @embedFile("trace_mixed_v2.golden"), try t.encode(s.ScheduleEntry, &bytes, header(), &entries));
    var decoder = try t.decode(s.ScheduleEntry, a, @embedFile("trace_mixed_v2.golden"), 2);
    defer decoder.deinit();
    try std.testing.expectEqualDeep(entries, decoder.records[0..2].*);
    var encoder: t.codec.Encoder = .{ .bytes = &bytes };
    inline for (.{ l.TransactionStage.prepare, l.TransactionStage.publish_candidate, l.TransactionStage.activate, l.TransactionStage.commit, l.TransactionStage.abort, l.TransactionStage.recovery, l.TransactionStage.no_op, l.PublishMode.next_bar, l.PublishMode.authored_cue, l.PublishMode.metadata_only }) |value| try encoder.put(value);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 1, 2, 3 }, bytes[0..encoder.offset]);
}

test "transaction migration source and no-op retained history remain truthful" {
    var record = transaction();
    record.migration = migration().identity;
    record.migration.?.from_build_id = 99;
    try std.testing.expectError(error.InvalidEvent, record.validate());
    record = transaction();
    record.plan_id = 11;
    record.executed_prefix_count = 2;
    record.fill_segment = 17;
    record.cursor = 99;
    try record.validate();
    record.new_bank.?.generation += 1;
    try std.testing.expectError(error.InvalidEvent, record.validate());
}
