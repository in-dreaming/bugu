//! Real authored two-stem Opus preview; independently decoded PCM and explicit
//! source-clock envelopes, never emitted PCM/receipts/plans as the oracle.
const std = @import("std");
const preview = @import("sme-author-preview-v1");
const author = @import("sme-author-pipeline");
const project = @import("sme-author-project");
const fixture = @import("sme-author-preview-parameter-fixture");
const opus = @import("sme-opus");
const a = std.testing.allocator;
const io = std.testing.io;
const music = preview.music;
const Binding = music.MusicLayerGainBindingV1;
const Config = music.MusicRuntimeConfigV1;
const first: preview.Request = .{ .frame = 0, .request = .{ .request_id = 40, .payload = .{ .set_state = .{ .state = music.MusicStateId.fromName("idle") catch unreachable } } } };
fn clear(failure: *preview.Failure) void {
    if (failure.retained_session != null) _ = failure.retryCleanup() catch @panic("Binding envelope cleanup failed");
}
fn profile(bindings: []const Binding) Config {
    return .{ .context = 1, .seed = 1, .kind = .offline, .control_driver = .integrated, .quantum_frames = 256, .layer_gain = .{ .bindings = bindings } };
}
fn binding(case: fixture.Case, attack: u64, release: u64) !Binding {
    return .{ .layer = try music.LayerId.fromName(case.layer), .parameter = try music.MusicParameterId.fromName(case.parameter), .ramps = .{ .attack = .{ .frames = attack }, .release = .{ .frames = release } } };
}
fn change(frame: u32, id: u64, parameter: music.MusicParameterId, value: f32) preview.Request {
    return .{ .frame = frame, .request = .{ .request_id = id, .payload = .{ .set_parameter = .{ .parameter = parameter, .value = value } } } };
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

// First Control cannot expose the cold decode until the completed256 tick;
// lead64 + race64 puts start at384. Later requests need no media preparation,
// so their installations are frontier+128. All captures end before source2400.
const start_frame: u64 = 384;
const Envelope = struct { frame: u64, duration: u64, from: f32, to: f32 };
fn gainAt(frame: u64, envelopes: []const Envelope) f32 {
    var gain: f32 = 1;
    for (envelopes) |envelope| {
        if (frame < envelope.frame) break;
        const elapsed = frame - envelope.frame;
        if (elapsed >= envelope.duration) {
            gain = envelope.to;
        } else if (elapsed == 0) {
            gain = envelope.from;
        } else {
            const ratio = @as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(envelope.duration));
            const delta: f32 = envelope.to - envelope.from;
            const scaled: f32 = delta * ratio;
            gain = envelope.from + scaled;
        }
    }
    return gain;
}
fn mapped(q16: i32, middle: f32) f32 {
    const input = @as(f64, @floatFromInt(q16)) / 65536;
    const midpoint: f64 = middle;
    return @floatCast(if (input <= 0.5) input * 2 * midpoint else midpoint + (input - 0.5) * 2 * (1 - midpoint));
}
fn expectPcm(actual: []const f32, driven: []const f32, alignment: []const f32, envelopes: []const Envelope) !void {
    const center: f32 = 0.70710678118654752440;
    var changed: usize = 0;
    var alignment_sensitive: usize = 0;
    try std.testing.expectEqual(@as(usize, 0), actual.len % 2);
    const frames = actual.len / 2;
    try std.testing.expect(frames - start_frame < driven.len);
    try std.testing.expect(frames - start_frame < alignment.len);
    for (0..frames) |frame| {
        var expected: f32 = 0;
        if (frame >= start_frame) {
            const cursor = frame - start_frame;
            const gain = gainAt(frame, envelopes);
            const left: f32 = driven[cursor] * center;
            const right: f32 = alignment[cursor] * center;
            expected += left * gain;
            expected += right;
            if (@abs(left * (1 - gain)) > 0.001) changed += 1;
            if (@abs(right - alignment[cursor + 1] * center) > 0.001) alignment_sensitive += 1;
        }
        for (0..2) |channel| {
            const observed = actual[frame * 2 + channel];
            if (expected != observed) std.debug.print("binding envelope mismatch frame={d} channel={d} expected={d} actual={d}\n", .{ frame, channel, expected, observed });
            try std.testing.expectEqual(expected, observed);
        }
    }
    try std.testing.expect(changed > 50);
    try std.testing.expect(alignment_sensitive > 100);
}
fn expectReceipts(result: *const preview.Product, requests: []const preview.Request) !void {
    try std.testing.expectEqual(requests.len, result.capture.submissions.len);
    try std.testing.expectEqual(requests.len * 2, result.capture.receipts.len);
    for (result.capture.submissions, requests, 0..) |submitted, request, index| {
        try std.testing.expectEqual(request.request.request_id, submitted.input_request_id);
        try std.testing.expectEqual(request.frame, submitted.frame);
        try std.testing.expectEqual(@as(u64, index + 1), submitted.ticket.request_id);
        var accepted: usize = 0;
        var terminal_count: usize = 0;
        for (result.capture.receipts) |receipt| {
            if (!std.meta.eql(submitted.ticket, receipt.ticket)) continue;
            switch (receipt.event) {
                .accepted => |value| {
                    accepted += 1;
                    try std.testing.expectEqual(@as(u64, request.frame), value.render_frame);
                    try std.testing.expect(value.control_tick > 0);
                },
                .terminal => |terminal| {
                    terminal_count += 1;
                    try std.testing.expect(terminal == .executed);
                    // Installation, not a later envelope endpoint, owns the
                    // one host terminal, even for an interrupted/midrun ramp.
                    const effective: u64 = if (index == 0) start_frame else @as(u64, request.frame) + 128;
                    try std.testing.expectEqual(effective, terminal.executed.effective_frame);
                    try std.testing.expectEqual(.executed, terminal.executed.outcome);
                    try std.testing.expectEqual(result.capture.asset_generation, terminal.executed.token.asset_generation.value());
                },
            }
        }
        try std.testing.expectEqual(@as(usize, 1), accepted);
        try std.testing.expectEqual(@as(usize, 1), terminal_count);
    }
}
fn expectShutdown(result: *const preview.Product, frames: u32) !void {
    try std.testing.expect(!result.complete_recording and !result.replay_verified);
    try std.testing.expectEqual(@as(u64, frames), result.capture.final_snapshot.render_frame);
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
fn check(compiled: []const u8, config: Config, frames: u32, requests: []const preview.Request, envelopes: []const Envelope) !void {
    var loaded = try author.inspect(a, compiled);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), loaded.tables.sounds.len);
    try std.testing.expectEqual(@as(usize, 2), loaded.tables.layers.len);
    const driven = try decoded(&loaded, 0);
    defer a.free(driven);
    const alignment = try decoded(&loaded, 1);
    defer a.free(alignment);
    try std.testing.expect(!std.mem.eql(f32, driven, alignment));
    var failure: preview.Failure = .{};
    defer clear(&failure);
    var result = try preview.render(a, compiled, .{ .frame_count = frames, .runtime_config = config }, requests, &failure);
    defer result.deinit();
    try expectPcm(result.capture.pcm, driven, alignment, envelopes);
    try expectReceipts(&result, requests);
    try expectShutdown(&result, frames);
    try std.testing.expect(failure.retained_session == null);
    try std.testing.expect(failure.cleanup_error == null);
    try std.testing.expect(result.capture.owned_config.value.layer_gain.bindings.ptr != config.layer_gain.bindings.ptr);
    try std.testing.expectEqualDeep(config, result.capture.options.runtime_config.?);
}

test "streamed asymmetric binding frames and explicit zero both match independent envelopes" {
    for (fixture.cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var compiled = try fixture.build(a, io, tmp.dir, case);
        defer compiled.deinit();
        for ([_]bool{ false, true }) |instant| {
            const attack: u64 = if (instant) 0 else 64;
            const release: u64 = if (instant) 0 else 32;
            const bindings = [_]Binding{try binding(case, attack, release)};
            const down = mapped(16384, case.middle);
            const up = mapped(49152, case.middle);
            const envelopes = [_]Envelope{
                .{ .frame = 896, .duration = release, .from = 1, .to = down },
                .{ .frame = 1664, .duration = attack, .from = down, .to = up },
            };
            try check(compiled.bytes.?, profile(&bindings), 2304, &.{ first, change(768, 90, bindings[0].parameter, 0.25), change(1536, 130, bindings[0].parameter, 0.75) }, &envelopes);
            if (instant) {
                // Omitted binding durations retain the existing zero default.
                // Both configurations must equal the same independent PCM at
                // every sample, rather than treating one capture as an oracle.
                const defaults = [_]Binding{.{ .layer = bindings[0].layer, .parameter = bindings[0].parameter }};
                try std.testing.expectEqualDeep(defaults[0], bindings[0]);
                try check(compiled.bytes.?, profile(&defaults), 2304, &.{ first, change(768, 90, defaults[0].parameter, 0.25), change(1536, 130, defaults[0].parameter, 0.75) }, &envelopes);
            }
        }
    }
}

test "streamed retarget starts continuously before the old release endpoint" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var compiled = try fixture.build(a, io, tmp.dir, fixture.cases[0]);
    defer compiled.deinit();
    const bindings = [_]Binding{try binding(fixture.cases[0], 512, 1024)};
    // At1152 the old ramp has advanced256/1024: 1+(0.25-1)/4=0.8125.
    // New target0.875 is above that instantaneous value, selecting attack512.
    const envelopes = [_]Envelope{
        .{ .frame = 896, .duration = 1024, .from = 1, .to = 0.25 },
        .{ .frame = 1152, .duration = 512, .from = 0.8125, .to = 0.875 },
    };
    try std.testing.expectEqual(gainAt(1152, envelopes[0..1]), envelopes[1].from);
    try std.testing.expect(1152 < 896 + 1024);
    try check(compiled.bytes.?, profile(&bindings), 2304, &.{ first, change(768, 90, bindings[0].parameter, 0.25), change(1024, 130, bindings[0].parameter, 0.875) }, &envelopes);
}

test "finite streamed preview closes exactly with an installed envelope still in progress" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var compiled = try fixture.build(a, io, tmp.dir, fixture.cases[0]);
    defer compiled.deinit();
    const bindings = [_]Binding{try binding(fixture.cases[0], 64, 1024)};
    const envelopes = [_]Envelope{.{ .frame = 896, .duration = 1024, .from = 1, .to = 0.25 }};
    try std.testing.expect(gainAt(1279, &envelopes) > 0.25);
    try check(compiled.bytes.?, profile(&bindings), 1280, &.{ first, change(768, 90, bindings[0].parameter, 0.25) }, &envelopes);
}

test "observed authored smoothing feeds independent binding attack and release envelopes" {
    for (fixture.cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var compiled = try build(tmp.dir, case);
        defer compiled.deinit();
        const bindings = [_]Binding{try binding(case, 64, 32)};
        var config = profile(&bindings);
        config.layer_gain.parameter_sampling = .observed_control_v1;
        // Authored512 smoothing is sampled at256 ticks; Q16 nearest-even
        // midpoint values40960/32770 are derived before gain-curve mapping.
        const half_down = mapped(40960, case.middle);
        const down = mapped(16385, case.middle);
        const half_up = mapped(32770, case.middle);
        const up = mapped(49154, case.middle);
        const envelopes = [_]Envelope{
            .{ .frame = 1152, .duration = 32, .from = 1, .to = half_down },
            .{ .frame = 1408, .duration = 32, .from = half_down, .to = down },
            .{ .frame = 1920, .duration = 64, .from = down, .to = half_up },
            .{ .frame = 2176, .duration = 64, .from = half_up, .to = up },
        };
        try check(compiled.bytes.?, config, 2304, &.{ first, change(768, 90, bindings[0].parameter, @as(f32, 16385) / 65536), change(1536, 130, bindings[0].parameter, @as(f32, 49154) / 65536) }, &envelopes);
    }
}

test "max u64 binding duration is refused at real endpoint compilation without clamping" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var compiled = try fixture.build(a, io, tmp.dir, fixture.cases[0]);
    defer compiled.deinit();
    // Initial gain1 needs no nonzero attack. The first release reaches the
    // genuine compiler with install896, where endpoint+install+1 overflows.
    const bindings = [_]Binding{try binding(fixture.cases[0], 0, std.math.maxInt(u64))};
    var failure: preview.Failure = .{};
    defer clear(&failure);
    try std.testing.expectError(error.UnsafeFrameRange, preview.render(a, compiled.bytes.?, .{ .frame_count = 1280, .runtime_config = profile(&bindings) }, &.{ first, change(768, 90, bindings[0].parameter, 0.25) }, &failure));
    try std.testing.expectEqual(preview.Stage.capture, failure.stage);
    try std.testing.expectEqual(error.UnsafeFrameRange, failure.first_error.?);
    try std.testing.expectEqual(@as(u64, 90), failure.rejected_request_id.?);
    try std.testing.expectEqual(@as(u64, 2), failure.rejected_ticket_id.?);
    try std.testing.expectEqual(music.MusicRuntimeFailureV1.resource_limit, failure.rejected_reason.?);
    try std.testing.expect(failure.load_failure == null);
    try std.testing.expect(failure.retained_session == null);
    try std.testing.expect(failure.cleanup_error == null);
    try std.testing.expect(failure.cleanup_phase == null);
}
