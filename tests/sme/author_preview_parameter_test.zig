//! Authored source -> normal compiler -> public streaming parameter preview.
//! Oracles decode actual media independently; no synthetic runtime facts.
const std = @import("std");
const preview = @import("sme-author-preview-v1");
const author = @import("sme-author-pipeline");
const fixture = @import("sme-author-preview-parameter-fixture");
const opus = @import("sme-opus");
const a = std.testing.allocator;
const io = std.testing.io;
const music = preview.music;
const Config = music.MusicRuntimeConfigV1;
const Binding = music.MusicLayerGainBindingV1;
const first: preview.Request = .{ .frame = 0, .request = .{ .request_id = 40, .payload = .{ .set_state = .{ .state = music.MusicStateId.fromName("idle") catch unreachable } } } };
const Case = fixture.Case;
const cases = fixture.cases;
fn clear(failure: *preview.Failure) void {
    if (failure.retained_session != null) _ = failure.retryCleanup() catch @panic("Preview parameter cleanup failed");
}
fn profile(bindings: []const Binding) Config {
    return .{ .context = 1, .seed = 1, .kind = .offline, .control_driver = .integrated, .quantum_frames = 256, .layer_gain = .{ .bindings = bindings } };
}
fn binding(case: Case) !Binding {
    return .{ .layer = try music.LayerId.fromName(case.layer), .parameter = try music.MusicParameterId.fromName(case.parameter), .ramps = .{ .attack = .{ .frames = 64 }, .release = .{ .frames = 32 } } };
}
fn change(frame: u32, id: u64, parameter: music.MusicParameterId, value: f32) preview.Request {
    return .{ .frame = frame, .request = .{ .request_id = id, .payload = .{ .set_parameter = .{ .parameter = parameter, .value = value } } } };
}

// Finite capture drains Worker before it submits frame-zero start. The initial
// Control tick creates/prefetches streaming windows, so no decode can become
// visible until Worker and Control run again after the first 256-frame render.
// That completed frontier256 plus the scheduling contract lead64 + race64
// installs cold streaming start at384. Subsequent gain requests need no media
// work: their supplied768/1536 frontiers plus128 install at896/1664. These
// expectations are fixed from this driving cadence, not read from receipts or
// fitted to PCM sample changes. Both sources begin at cursor0 at that start.
const start_frame: u64 = 256 + 64 + 64;
const down_frame: u64 = 896;
const up_frame: u64 = 1664;
const frame_count: u32 = 2304;
const Oracle = struct { down: f32, up: f32 };
const expected_curves = [_]Oracle{
    .{ .down = 0.25, .up = 0.75 },
    .{ .down = 0.0625, .up = 0.5625 },
};
fn expectedGain(frame: u64, curve: Oracle) f32 {
    if (frame < down_frame) return 1;
    if (frame < down_frame + 32) return 1 + (curve.down - 1) * (@as(f32, @floatFromInt(frame - down_frame)) / 32);
    if (frame < up_frame) return curve.down;
    if (frame < up_frame + 64) return curve.down + (curve.up - curve.down) * (@as(f32, @floatFromInt(frame - up_frame)) / 64);
    return curve.up;
}
fn decoded(loaded: *const author.bank.MusicBank, sound_index: usize) ![]f32 {
    const sound = loaded.tables.sounds[sound_index];
    try std.testing.expectEqual(.streaming, sound.storage);
    try std.testing.expectEqual(.ogg_opus, loaded.tables.codecs[sound.codec].kind);
    try std.testing.expectEqual(@as(u16, 1), sound.channels);
    try std.testing.expectEqual(@as(u64, 2400), sound.frames);
    const encoded = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
    var scan = try opus.inspect(a, encoded);
    defer scan.deinit();
    try std.testing.expectEqual(sound.frames, scan.info.audible_frames);
    var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    const pcm = try a.alloc(f32, @intCast(sound.frames));
    errdefer a.free(pcm);
    const result = try decoder.decode(pcm);
    try std.testing.expect(result.eos);
    try decoder.validatePayloadToEnd();
    return pcm;
}
fn expectPcm(actual: []const f32, driven: []const f32, alignment: []const f32, curve: Oracle) !void {
    // The independent reference includes the documented mono speaker matrix,
    // f32 operation order and ascending layer sum. No preview output or layer
    // controller/DSP implementation is used to calculate the expected samples.
    const center: f32 = 0.70710678118654752440;
    var changed_samples: usize = 0;
    var alignment_sensitive_samples: usize = 0;
    for (0..frame_count) |frame| {
        var expected: f32 = 0;
        if (frame >= start_frame) {
            const cursor = frame - start_frame;
            const gain = expectedGain(frame, curve);
            const first_sample: f32 = driven[cursor] * center;
            const second_sample: f32 = alignment[cursor] * center;
            expected += first_sample * gain;
            expected += second_sample;
            if (frame > down_frame + 32 and @abs(first_sample * (1 - gain)) > 0.01) changed_samples += 1;
            // Prove this oracle would detect the independent stem advancing
            // one sample early, rather than merely checking total energy.
            if (cursor + 1 < alignment.len and @abs(second_sample - alignment[cursor + 1] * center) > 0.001) alignment_sensitive_samples += 1;
        }
        for (0..2) |channel| {
            const observed = actual[frame * 2 + channel];
            if (expected != observed) std.debug.print("parameter PCM mismatch frame={d} channel={d} expected={d} actual={d}\n", .{ frame, channel, expected, observed });
            try std.testing.expectEqual(expected, observed);
        }
    }
    try std.testing.expect(changed_samples > 100);
    try std.testing.expect(alignment_sensitive_samples > 100);
}
fn expectReceipts(result: *const preview.Product) !void {
    const frames = [_]u32{ 0, 768, 1536 };
    const effective = [_]u64{ start_frame, down_frame, up_frame };
    const ids = [_]u64{ 40, 90, 130 };
    try std.testing.expectEqual(@as(usize, 3), result.capture.submissions.len);
    try std.testing.expectEqual(@as(usize, 6), result.capture.receipts.len);
    for (result.capture.submissions, 0..) |submitted, index| {
        try std.testing.expectEqual(ids[index], submitted.input_request_id);
        try std.testing.expectEqual(frames[index], submitted.frame);
        try std.testing.expectEqual(@as(u64, index + 1), submitted.ticket.request_id);
        var accepted_count: usize = 0;
        var executed_count: usize = 0;
        for (result.capture.receipts) |receipt| {
            if (!std.meta.eql(submitted.ticket, receipt.ticket)) continue;
            switch (receipt.event) {
                .accepted => |accepted| {
                    accepted_count += 1;
                    try std.testing.expectEqual(@as(u64, frames[index]), accepted.render_frame);
                    try std.testing.expect(accepted.control_tick > 0);
                },
                .terminal => |terminal| {
                    try std.testing.expect(terminal == .executed);
                    executed_count += 1;
                    try std.testing.expectEqual(effective[index], terminal.executed.effective_frame);
                    try std.testing.expectEqual(.executed, terminal.executed.outcome);
                    try std.testing.expectEqual(result.capture.asset_generation, terminal.executed.token.asset_generation.value());
                },
            }
        }
        try std.testing.expectEqual(@as(usize, 1), accepted_count);
        try std.testing.expectEqual(@as(usize, 1), executed_count);
    }
}
fn expectShutdown(result: *const preview.Product) !void {
    try std.testing.expect(!result.complete_recording and !result.replay_verified);
    try std.testing.expectEqual(@as(u64, frame_count), result.capture.final_snapshot.render_frame);
    try std.testing.expect(!result.capture.final_snapshot.pending);
    try std.testing.expect(result.capture.final_snapshot.stream_fault == null);
    try std.testing.expectEqual(@as(u64, 0), result.capture.final_snapshot.stream_fault_count);
    try std.testing.expect(result.shutdown.provider.opened >= 2);
    try std.testing.expect(result.shutdown.provider.read_attempts > 0);
    try std.testing.expectEqual(result.shutdown.provider.opened, result.shutdown.provider.closed);
    try std.testing.expectEqual(@as(usize, 0), result.shutdown.provider.live);
    try std.testing.expectEqual(@as(u64, 0), result.shutdown.live_instances);
    try std.testing.expectEqual(@as(u64, 0), result.shutdown.sample_leases);
}

test "two authored streaming gain curves match independent PCM and preserve the other stem cursor" {
    var previous_pcm: ?[32]u8 = null;
    for (cases, expected_curves) |case, curve| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var compiled = try fixture.build(a, io, tmp.dir, case);
        defer compiled.deinit();
        var loaded = try author.inspect(a, compiled.bytes.?);
        defer loaded.deinit();
        try std.testing.expectEqual(@as(usize, 2), loaded.tables.sounds.len);
        try std.testing.expectEqual(@as(usize, 2), loaded.tables.layers.len);
        const driven = try decoded(&loaded, 0);
        defer a.free(driven);
        const alignment = try decoded(&loaded, 1);
        defer a.free(alignment);
        try std.testing.expect(!std.mem.eql(f32, driven, alignment));
        const bindings = [_]Binding{try binding(case)};
        try std.testing.expectEqual(bindings[0].layer.value(), loaded.tables.layers[0].key.id);
        try std.testing.expectEqual(bindings[0].parameter.value(), loaded.tables.parameters[0].key.id);
        var failure: preview.Failure = .{};
        defer clear(&failure);
        var result = try preview.render(a, compiled.bytes.?, .{ .frame_count = frame_count, .runtime_config = profile(&bindings) }, &.{ first, change(768, 90, bindings[0].parameter, 0.25), change(1536, 130, bindings[0].parameter, 0.75) }, &failure);
        defer result.deinit();
        try expectReceipts(&result);
        try expectPcm(result.capture.pcm, driven, alignment, curve);
        try expectShutdown(&result);
        try std.testing.expect(failure.retained_session == null);
        try std.testing.expect(result.capture.owned_config.value.layer_gain.bindings.ptr != bindings[0..].ptr);
        try std.testing.expectEqualDeep(profile(&bindings), result.capture.options.runtime_config.?);
        const current = result.capture.pcmHash();
        if (previous_pcm) |previous| try std.testing.expect(!std.mem.eql(u8, &previous, &current));
        previous_pcm = current;
    }
}

fn expectInputFailure(expected: anyerror, config: ?Config, request: preview.Request) !void {
    var failure: preview.Failure = .{};
    defer clear(&failure);
    // Empty bytes ensure no hidden load/provider is needed to reject input.
    try std.testing.expectError(expected, preview.render(a, &.{}, .{ .frame_count = 2048, .runtime_config = config }, &.{ first, request }, &failure));
    try std.testing.expectEqual(preview.Stage.input, failure.stage);
    try std.testing.expectEqual(expected, failure.first_error.?);
    try std.testing.expect(failure.retained_session == null);
    try std.testing.expect(failure.load_failure == null);
}

test "parameter preview requires an explicitly configured matching audible writer" {
    const bindings = [_]Binding{try binding(cases[0])};
    const request = change(768, 90, bindings[0].parameter, 0.25);
    try expectInputFailure(error.UnboundPreviewParameter, null, request);
    try expectInputFailure(error.UnboundPreviewParameter, profile(&.{}), request);
    try expectInputFailure(error.UnboundPreviewParameter, profile(&bindings), change(768, 90, try music.MusicParameterId.fromName("declared-unbound"), 0.25));
    try expectInputFailure(error.UnboundPreviewParameter, profile(&bindings), change(768, 90, try music.MusicParameterId.fromName("absent-parameter"), 0.25));
}

test "parameter preview preserves public nonfinite validation and duplicate writer rejection" {
    const bindings = [_]Binding{try binding(cases[0])};
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |value|
        try expectInputFailure(error.InvalidState, profile(&bindings), change(768, 90, bindings[0].parameter, value));
    var duplicates = [_]Binding{ bindings[0], bindings[0] };
    duplicates[1].parameter = try music.MusicParameterId.fromName("declared-unbound");
    try expectInputFailure(error.ConflictingWriters, profile(&duplicates), change(768, 90, bindings[0].parameter, 0.25));
}

test "parameter preview rejects incompatible configuration without creating an owner" {
    const bindings = [_]Binding{try binding(cases[0])};
    const request = change(768, 90, bindings[0].parameter, 0.25);
    var config = profile(&bindings);
    config.context = 9;
    try expectInputFailure(error.PreviewConfigIdentityMismatch, config, request);
    config = profile(&bindings);
    config.quantum_frames = 64;
    try expectInputFailure(error.UnsupportedPreviewConfig, config, request);
    config = profile(&bindings);
    config.control_driver = .resident_split;
    try expectInputFailure(error.UnsupportedPreviewConfig, config, request);
    config = profile(&bindings);
    config.version = 2;
    try expectInputFailure(error.UnsupportedVersion, config, request);
    config = profile(&bindings);
    config.capacity.request_slots -= 1;
    try expectInputFailure(error.UnsupportedCapacity, config, request);
}

test "unknown configured parameter and layer reject through actual public load admission" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var compiled = try fixture.build(a, io, tmp.dir, cases[0]);
    defer compiled.deinit();
    for ([_]bool{ false, true }) |unknown_layer| {
        var bindings = [_]Binding{try binding(cases[0])};
        if (unknown_layer) bindings[0].layer = try music.LayerId.fromName("absent-layer") else bindings[0].parameter = try music.MusicParameterId.fromName("absent-parameter");
        var failure: preview.Failure = .{};
        defer clear(&failure);
        try std.testing.expectError(error.LoadFailed, preview.render(a, compiled.bytes.?, .{ .frame_count = 2048, .runtime_config = profile(&bindings) }, &.{ first, change(768, 90, bindings[0].parameter, 0.25) }, &failure));
        try std.testing.expectEqual(preview.Stage.load, failure.stage);
        // Preserve the runtime's existing InvalidBinding -> source_io mapping.
        try std.testing.expectEqual(music.MusicRuntimeFailureV1.source_io, failure.load_failure.?);
        try std.testing.expectEqual(error.LoadFailed, failure.first_error.?);
        try std.testing.expect(failure.retained_session == null);
    }
}
