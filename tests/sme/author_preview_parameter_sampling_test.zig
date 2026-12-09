//! Authored parameter Q16 smoothing sampled by genuine 256-frame Control ticks.
//! Binding ramps are zero: this tests observed targets, not continuous audio.
const std = @import("std");
const preview = @import("sme-author-preview-v1");
const author = @import("sme-author-pipeline");
const project = @import("sme-author-project");
const fixture = @import("sme-author-preview-parameter-fixture");
const opus = @import("sme-opus");
const a = std.testing.allocator;
const io = std.testing.io;
const music = preview.music;
const Config = music.MusicRuntimeConfigV1;
const Binding = music.MusicLayerGainBindingV1;
const start_frame: u64 = 384;
const frame_count: u32 = 2304;
const down_q16: i32 = 16385;
const up_q16: i32 = 49154;
const first: preview.Request = .{ .frame = 0, .request = .{ .request_id = 40, .payload = .{ .set_state = .{ .state = music.MusicStateId.fromName("idle") catch unreachable } } } };

fn clear(failure: *preview.Failure) void {
    if (failure.retained_session != null) _ = failure.retryCleanup() catch @panic("Observed parameter preview cleanup failed");
}
fn profile(bindings: []const Binding) Config {
    return .{ .context = 1, .seed = 1, .kind = .offline, .control_driver = .integrated, .quantum_frames = 256, .layer_gain = .{ .bindings = bindings } };
}
fn binding(case: fixture.Case) !Binding {
    return .{ .layer = try music.LayerId.fromName(case.layer), .parameter = try music.MusicParameterId.fromName(case.parameter), .ramps = .{ .attack = .{ .frames = 0 }, .release = .{ .frames = 0 } } };
}
fn change(frame: u32, id: u64, parameter: music.MusicParameterId, q16: i32) preview.Request {
    return .{ .frame = frame, .request = .{ .request_id = id, .payload = .{ .set_parameter = .{ .parameter = parameter, .value = @as(f32, @floatFromInt(q16)) / 65536 } } } };
}
fn build(dir: std.Io.Dir, case: fixture.Case) !author.Product {
    try fixture.setup(a, io, dir, case);
    const original = try fixture.source(a, case);
    defer a.free(original);
    // Edit owned authored source, then use the ordinary project/media compiler.
    // Neither a compiled table nor a runtime/Worker fact is injected.
    const source = try std.mem.replaceOwned(u8, a, original, "initial=1\n", "initial=1\nattack_frames=512\nrelease_frames=512\n");
    defer a.free(source);
    try std.testing.expect(!std.mem.eql(u8, original, source));
    try dir.writeFile(io, .{ .sub_path = "project.toml", .data = source });
    var input = try project.read(a, io, dir);
    defer input.deinit();
    var resolver: author.media.DirectoryResolver = .{ .io = io, .dir = dir };
    var failure: author.Failure = .{};
    return author.build(a, &input, resolver.resolver(), .{}, &failure);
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

// Cold streaming starts after the first completed256 plus lead64 + race64.
// An accepted input at768 installs its initial value at896. Control observes
// the half-way and completed512-frame trajectory at1024/1280 and submits at
// those completed frontiers plus128. The1536 input likewise installs at1664,
// with later observations at1792/2048. This schedule is derived from the real
// preview driving cadence, not fitted to PCM or taken from emitted receipts.
// Q16 midpoint rounding is nearest-even: (65536+16385)/2 ->40960 and
// (16385+49154)/2 ->32770. Binding ramp duration remains independently zero.
fn expectedQ16(frame: u64) i32 {
    if (frame < 1152) return 65536;
    if (frame < 1408) return 40960;
    if (frame < 1920) return down_q16;
    if (frame < 2176) return 32770;
    return up_q16;
}
fn expectedGain(frame: u64, middle: f32) f32 {
    const input = @as(f64, @floatFromInt(expectedQ16(frame))) / 65536;
    const midpoint: f64 = middle;
    return @floatCast(if (input <= 0.5) input * 2 * midpoint else midpoint + (input - 0.5) * 2 * (1 - midpoint));
}
fn expectPcm(actual: []const f32, driven: []const f32, alignment: []const f32, middle: f32) !void {
    const center: f32 = 0.70710678118654752440;
    var changed: usize = 0;
    var alignment_sensitive: usize = 0;
    for (0..frame_count) |frame| {
        var expected: f32 = 0;
        if (frame >= start_frame) {
            const cursor = frame - start_frame;
            const gain = expectedGain(frame, middle);
            const left: f32 = driven[cursor] * center;
            const right: f32 = alignment[cursor] * center;
            expected += left * gain;
            expected += right;
            if (@abs(left * (1 - gain)) > 0.01) changed += 1;
            if (@abs(right - alignment[cursor + 1] * center) > 0.001) alignment_sensitive += 1;
        }
        for (0..2) |channel| {
            const observed = actual[frame * 2 + channel];
            if (expected != observed) std.debug.print("observed parameter PCM mismatch frame={d} channel={d} expected={d} actual={d}\n", .{ frame, channel, expected, observed });
            try std.testing.expectEqual(expected, observed);
        }
    }
    try std.testing.expect(changed > 100);
    try std.testing.expect(alignment_sensitive > 100);
}
fn expectReceipts(result: *const preview.Product) !void {
    const frames = [_]u32{ 0, 768, 1536 };
    // Parameter terminals describe each first real binding installation, not
    // the later completion of a Director smoothing trajectory.
    const effective = [_]u64{ start_frame, 896, 1664 };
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

test "authored Q16 attack and release match independent streamed PCM at observed Control cadence" {
    for (fixture.cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var compiled = try build(tmp.dir, case);
        defer compiled.deinit();
        var loaded = try author.inspect(a, compiled.bytes.?);
        defer loaded.deinit();
        try std.testing.expectEqual(@as(usize, 2), loaded.tables.sounds.len);
        try std.testing.expectEqual(@as(usize, 2), loaded.tables.layers.len);
        try std.testing.expectEqual(@as(u32, 512), loaded.tables.parameters[0].attack_frames);
        try std.testing.expectEqual(@as(u32, 512), loaded.tables.parameters[0].release_frames);
        const driven = try decoded(&loaded, 0);
        defer a.free(driven);
        const alignment = try decoded(&loaded, 1);
        defer a.free(alignment);
        try std.testing.expect(!std.mem.eql(f32, driven, alignment));
        var bindings = [_]Binding{try binding(case)};
        var config = profile(&bindings);
        config.layer_gain.parameter_sampling = .observed_control_v1;
        var failure: preview.Failure = .{};
        defer clear(&failure);
        var result = try preview.render(a, compiled.bytes.?, .{ .frame_count = frame_count, .runtime_config = config }, &.{ first, change(768, 90, bindings[0].parameter, down_q16), change(1536, 130, bindings[0].parameter, up_q16) }, &failure);
        defer result.deinit();
        try expectReceipts(&result);
        try expectPcm(result.capture.pcm, driven, alignment, case.middle);
        try expectShutdown(&result);
        try std.testing.expect(failure.retained_session == null);
        try std.testing.expect(result.capture.owned_config.value.layer_gain.bindings.ptr != bindings[0..].ptr);
        try std.testing.expectEqualDeep(config, result.capture.options.runtime_config.?);
        // The captured profile survives reuse of both caller-owned fields.
        config.layer_gain.parameter_sampling = .accepted_only;
        bindings[0].ramps.attack = .{ .frames = 123 };
        try std.testing.expectEqual(.observed_control_v1, result.capture.owned_config.value.layer_gain.parameter_sampling);
        try std.testing.expectEqual(.observed_control_v1, result.capture.options.runtime_config.?.layer_gain.parameter_sampling);
        try std.testing.expectEqualDeep(try binding(case), result.capture.owned_config.value.layer_gain.bindings[0]);
    }
}

test "default and explicit accepted-only profiles reject authored smoothing at real load admission" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var compiled = try build(tmp.dir, fixture.cases[0]);
    defer compiled.deinit();
    const bindings = [_]Binding{try binding(fixture.cases[0])};
    for ([_]bool{ false, true }) |explicit| {
        var config = profile(&bindings);
        if (explicit) config.layer_gain.parameter_sampling = .accepted_only;
        var failure: preview.Failure = .{};
        defer clear(&failure);
        try std.testing.expectError(error.LoadFailed, preview.render(a, compiled.bytes.?, .{ .frame_count = frame_count, .runtime_config = config }, &.{ first, change(768, 90, bindings[0].parameter, down_q16) }, &failure));
        try std.testing.expectEqual(preview.Stage.load, failure.stage);
        try std.testing.expectEqual(error.LoadFailed, failure.first_error.?);
        try std.testing.expectEqual(music.MusicRuntimeFailureV1.unsupported_capability, failure.load_failure.?);
        try std.testing.expect(failure.retained_session == null);
    }
}
