const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

comptime {
    if (music.MusicStateId != @import("music").MusicStateId or music.MusicStateId != @import("sme-contract-identity").MusicStateId)
        @compileError("facade and registered-module identity must match");
    if (music.MusicStateId == music.SegmentId) @compileError("stable IDs must have distinct domains");
    if (music.MusicRuntimeHandle == music.MusicInstanceHandle) @compileError("handles must be distinct");
    if (music.PlanEpoch == music.TransportEpoch or music.TransportEpoch == music.DeviceEpoch or music.DeviceEpoch == music.AssetGeneration)
        @compileError("epochs must not alias unrelated invalidation domains");
    if (@hasDecl(music, "MusicRuntime") != music.capabilities.runtime)
        @compileError("runtime export must match the implemented API capability");
    if (@hasDecl(music, "VoiceHandle") or @hasDecl(music, "Mixer"))
        @compileError("internal mixer leaked into public music facade");
    if (music.ProductionOwnership.mixer_owner != .render or music.ProductionOwnership.render_frame_owner != .render or
        music.ProductionOwnership.scheduler_owner != .render or music.ProductionOwnership.music_runtime_owner != .control or
        music.ProductionOwnership.contexts_per_renderer != 1 or music.ProductionOwnership.mixers_per_renderer != 1)
        @compileError("production ownership contract drift");
    if (!music.ProductionOwnership.legacy_engine_is_separate or !music.ProductionOwnership.host_quiescence_before_destroy)
        @compileError("compatibility ownership contract drift");
    if (music.requiredThread(.submit) != .game or music.requiredThread(.load_bank) != .control or
        music.requiredThread(.prepare_assets) != .worker or music.requiredThread(.execute_commands) != .render or
        music.requiredThread(.seek_preview) != .tool) @compileError("thread requirement drift");
    if (@sizeOf(music.MusicRuntimeHandle) != 8) @compileError("handle must contain index and generation");
    if (music.ReplayInputV2 == music.ScheduleTraceV2) @compileError("recording envelopes must be distinct");
}

test "FNV-1a is byte-stable and IDs reject empty names" {
    try expectEqual(@as(u64, 0xaf63dc4c8601ec8c), try music.hashName("a"));
    try expectEqual(@as(u64, 0xa430d84680aabd0b), try music.hashName("hello"));
    try expectError(error.InvalidState, music.hashName(""));
    try expectError(error.InvalidState, music.MusicStateId.fromName(""));
    const state = try music.MusicStateId.fromName("combat");
    const segment = try music.SegmentId.fromName("combat");
    try expect(state.isValid());
    try expectEqual(state.value(), segment.value());
    try expect(!music.MusicStateId.invalid.isValid());
    try expect((try music.MusicStateId.fromName("Combat")).value() != state.value());
}

test "zero handles invalid and generation prevents stale slot match" {
    const zero: music.MusicRuntimeHandle = .{};
    try expectError(error.InvalidHandle, zero.validate());
    const first: music.MusicRuntimeHandle = .{ .index = 0, .generation = 1 };
    const reused: music.MusicRuntimeHandle = .{ .index = 0, .generation = 2 };
    try first.validate();
    try expect(first.matches(first));
    try expect(!first.matches(reused));
    try expect(!zero.matches(zero));
    try expect(!first.matches(.{ .index = 1, .generation = 1 }));
}

test "requests are owned values with monotonic nonzero identity" {
    const request: music.MusicRequest = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = try music.MusicStateId.fromName("combat") } } };
    try request.validateAfter(0, .shipping_game);
    try expectError(error.InvalidState, request.validateAfter(1, .shipping_game));
    try expectError(error.InvalidState, request.validateAfter(std.math.maxInt(u64), .shipping_game));
    try expectError(error.InvalidState, (music.MusicRequest{ .request_id = 0, .payload = .pause }).validate(.shipping_game));
    try expectError(error.InvalidState, (music.MusicRequest{ .request_id = 2, .payload = .{ .set_state = .{ .state = .invalid } } }).validate(.shipping_game));
    const accepted: music.ControlAcceptedInput = .{ .context = @enumFromInt(1), .accepted_control_frame = 127, .control_tick = 3, .input_order = 0, .request = request };
    try expectEqual(@as(u64, 127), accepted.accepted_control_frame);
    try expectEqual(@as(u64, 1), accepted.request.request_id);
}

test "request validators reject nonfinite values and invalid intent IDs" {
    const parameter = try music.MusicParameterId.fromName("intensity");
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |value| {
        const request: music.MusicRequest = .{ .request_id = 1, .payload = .{ .set_parameter = .{ .parameter = parameter, .value = value } } };
        try expectError(error.InvalidState, request.validate(.shipping_game));
    }
    const key = try music.MusicContextId.fromName("region");
    try expectError(error.InvalidState, (music.MusicRequest{ .request_id = 1, .payload = .{ .set_context = .{ .key = key, .value = .{ .id = .invalid } } } }).validate(.shipping_game));
    try expectError(error.InvalidState, (music.MusicRequest{ .request_id = 1, .payload = .{ .trigger_stinger = .invalid } }).validate(.shipping_game));
    try expectError(error.InvalidState, (music.MusicRequest{ .request_id = 1, .payload = .{ .end_duck = .invalid } }).validate(.shipping_game));
    try expectError(error.InvalidState, (music.MusicRequest{ .request_id = 1, .payload = .{ .begin_duck = .{ .id = .invalid, .preset = .invalid } } }).validate(.shipping_game));
    try (music.MusicRequest{ .request_id = 1, .payload = .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } } }).validate(.shipping_game);
    try (music.MusicRequest{ .request_id = 1, .payload = .@"resume" }).validate(.shipping_game);
    try (music.MusicRequest{ .request_id = 1, .payload = .{ .stop = .emergency_ramp } }).validate(.shipping_game);
}

test "preview seek is explicitly tool-only and selects one position" {
    const segment = try music.SegmentId.fromName("intro");
    var request: music.MusicRequest = .{ .request_id = 1, .payload = .{ .seek_preview = .{ .segment = segment, .frame = 0 } } };
    try expectError(error.UnsupportedOperation, request.validate(.shipping_game));
    for ([_]music.MusicContextKind{ .authoring, .offline, .debug }) |context| try request.validate(context);
    request.payload.seek_preview.frame = null;
    try expectError(error.InvalidState, request.validate(.authoring));
    request.payload.seek_preview.cue = try music.CueId.fromName("entry");
    try request.validate(.authoring);
    request.payload.seek_preview.frame = 0;
    try expectError(error.InvalidState, request.validate(.authoring));
}

fn token() music.PhaseToken {
    return .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) };
}

test "acquisition is cancellable and partial execution is irreversible" {
    for ([_]music.PlanExecutionState{ .prepared, .published, .acquired }) |state| {
        try expect(!state.isTerminal());
        try expectEqual(music.CancellationScope.all_unexecuted, state.cancellationScope());
        try (music.CancellationReceipt{ .token = token(), .state_before = state, .disposition = .{ .effective = .{ .effective_frame = 513, .remaining_only = false } } }).validate();
        try expectError(error.InvalidState, (music.CancellationReceipt{ .token = token(), .state_before = state, .disposition = .{ .effective = .{ .effective_frame = 513, .remaining_only = true } } }).validate());
    }
    try expectEqual(music.CancellationScope.remaining_only, music.PlanExecutionState.partially_executed.cancellationScope());
    try (music.CancellationReceipt{ .token = token(), .state_before = .partially_executed, .disposition = .{ .effective = .{ .effective_frame = 513, .remaining_only = true } } }).validate();
    try (music.CancellationReceipt{ .token = token(), .state_before = .complete, .disposition = .{ .too_late = .{ .executed_frame = 512 } } }).validate();
    try expectError(error.InvalidState, (music.CancellationReceipt{ .token = token(), .state_before = .complete, .disposition = .{ .effective = .{ .effective_frame = 513, .remaining_only = false } } }).validate());
    for ([_]music.PlanExecutionState{ .complete, .cancelled, .superseded_after_partial }) |state| try expect(state.isTerminal());
}

test "phase token separates every invalidation domain" {
    var phase = token();
    try phase.validate();
    phase.asset_generation = .invalid;
    try expectError(error.StaleAssetGeneration, phase.validate());
    phase = token();
    phase.plan_epoch = .invalid;
    try expectError(error.InvalidState, phase.validate());
    const executed: music.MusicReceipt = .{ .phase_terminal = .{ .token = token(), .outcome = .executed, .effective_frame = 300 } };
    const requested: music.MusicReceipt = .{ .cancel_requested = token() };
    try expect(std.meta.activeTag(executed) != std.meta.activeTag(requested));
}

test "delivery never substitutes submitted proxy for unavailable position" {
    var observation: music.DeliveryObservation = .{ .device_epoch = @enumFromInt(1), .render_frame = 512, .submitted_frames = 300 };
    try observation.validate();
    try expectEqual(std.meta.Tag(music.DeliveredFrames).unavailable, std.meta.activeTag(observation.delivered_frames));
    observation.delivered_frames = .{ .exact = 127 };
    try observation.validate();
    observation.delivered_frames = .{ .exact = 301 };
    try expectError(error.InvalidState, observation.validate());
    observation.delivered_frames = .{ .estimated = .{ .frames = 305, .max_error_frames = 5 } };
    try observation.validate();
    observation.delivered_frames.estimated.max_error_frames = 4;
    try expectError(error.InvalidState, observation.validate());
    observation.delivered_frames = .{ .estimated = .{ .frames = 127, .max_error_frames = 0 } };
    try expectError(error.InvalidState, observation.validate());
    try expectEqual(@as(u64, 212), try (music.FrameRange{ .start = 300, .end = 512 }).length());
    try expectError(error.InvalidState, (music.FrameRange{ .start = 513, .end = 512 }).length());
}

test "reviewed production prerequisite audit and envelope scope stay explicit" {
    // Explicit prerequisite harness: the runtime acquire loop uses this public
    // constant. Remaining facts below are reviewed declarations, not RT proofs.
    try expectEqual(audio.runtime.snapshot_count, music.ProductionBaseline.snapshot_acquire_attempts);
    try expectEqual(@as(comptime_int, 8), music.ProductionBaseline.owner_pin_attempts);
    try expect(music.ProductionBaseline.sequence_zero_is_valid);
    try expect(music.ProductionBaseline.render_completion_is_lossless_retry);
    try expect(music.ProductionBaseline.host_observation_can_overflow);
    try expectEqual(@as(u16, 2), music.ReplayInputV2.schema_version);
    try std.testing.expectEqualStrings("ReplayInputV2", music.ReplayInputV2.schema_name);
    try std.testing.expectEqualStrings("ScheduleTraceV2", music.ScheduleTraceV2.schema_name);
    try expect(!@hasDecl(music.ReplayInputV2, "replay"));
    try expectEqual(@as(comptime_int, 4), music.ReplayInputV2.codec_implementation_task);
    const errors = @typeInfo(music.MusicError).error_set.?;
    try expect(errors.len >= 14);
}

test "receipt stage tags cannot contradict their execution state" {
    const good: music.MusicReceipt = .{ .plan_acquired = .{ .token = token(), .state = .acquired, .observed_render_frame = 512 } };
    try good.validate(.shipping_game);
    const bad: music.MusicReceipt = .{ .plan_acquired = .{ .token = token(), .state = .complete, .observed_render_frame = 512 } };
    try expectError(error.InvalidState, bad.validate(.shipping_game));
    const late: music.MusicReceipt = .{ .cancellation_result = .{ .token = token(), .state_before = .complete, .disposition = .{ .too_late = .{ .executed_frame = 512 } } } };
    try late.validate(.shipping_game);
    try (music.MusicReceipt{ .rejected = .{ .request_id = 0, .reason = error.InvalidState } }).validate(.shipping_game);
}

test "pending PCM and device flush retain distinct epochs and frame ranges" {
    const pending: music.PendingPcmRange = .{ .device_epoch = @enumFromInt(1), .transport_epoch = @enumFromInt(2), .render_frames = .{ .start = 300, .end = 512 } };
    try pending.validate();
    var flush: music.DeviceFlushRecord = .{ .old_device_epoch = @enumFromInt(1), .new_device_epoch = @enumFromInt(2), .discarded = pending.render_frames, .hardware_uncertainty = null };
    try flush.validate();
    flush.new_device_epoch = flush.old_device_epoch;
    try expectError(error.InvalidState, flush.validate());
    var invalid = pending;
    invalid.transport_epoch = .invalid;
    try expectError(error.InvalidState, invalid.validate());
}
