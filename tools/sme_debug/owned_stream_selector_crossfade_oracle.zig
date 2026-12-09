//! Independent twelve-stem streaming DIRECT linear crossfade PCM oracle.
//! Source-only candidate; all 6000 overlap frames are independently checked.
//! No runtime/provider/Worker imports; reads real compiled PCM and executed frontiers.
const std = @import("std");
const bank = @import("sme-bank");
const opus = @import("sme-opus");
const source_frames: usize = 384000;
const max_frames: usize = 393216;
const max_bank_bytes: usize = 16 * 1024 * 1024;
const max_wav_bytes: usize = 44 + max_frames * 4;
const allocator_bytes: usize = 128 * 1024 * 1024;
const max_report_bytes: usize = 1024 * 1024;
const max_output_bytes: usize = 64 * 1024;
const pcm_tolerance: f64 = 0.00006;
var a: std.mem.Allocator = undefined;
var io: std.Io = undefined;
fn require(ok: bool) !void {
    if (!ok) return error.StreamCrossfadeOracleMismatch;
}
fn same(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}
fn hashHex(bytes: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}
fn read(path: []const u8, limit: usize) ![]u8 {
    // The reader rejects reaching its limit before testing EOF. Permit one
    // probe byte, but never accept a payload larger than the caller's cap.
    const probe_limit = try std.math.add(usize, limit, 1);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(probe_limit));
    errdefer a.free(bytes);
    if (bytes.len > limit) return error.StreamTooLong;
    return bytes;
}
fn child(root: []const u8, leaf: []const u8, limit: usize) ![]u8 {
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, leaf });
    defer a.free(path);
    return read(path, limit);
}
fn expectName(tables: bank.schema.Tables, key: bank.schema.Named, name: []const u8) !void {
    try require(same(try bank.string(tables, key.name), name));
}
// Platform binding is metadata validation, not a mixer/runtime implementation.
fn hashInt(hash: *std.crypto.hash.sha2.Sha256, value: u64) void {
    // Canonical voice binding encodes every integer zero-extended to u64 LE,
    // not the field's native width. This matches the documented wire hash.
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    hash.update(&bytes);
}
fn platformHash(value: bank.schema.Platform) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("BUGU-VOICE-PLATFORM-BINDING-V1");
    hashInt(&hash, value.key.id);
    hashInt(&hash, value.key.name);
    inline for (@typeInfo(bank.schema.Platform).@"struct".fields) |field| {
        if (comptime !same(field.name, "key") and !same(field.name, "profile_hash")) hashInt(&hash, @field(value, field.name));
    }
    return hash.finalResult();
}
const Pcm16 = struct {
    payload: []const u8,
    channels: usize,
    frames: usize,
    fn parse(bytes: []const u8, channels: u16) !Pcm16 {
        try require(bytes.len >= 44 and same(bytes[0..4], "RIFF") and same(bytes[8..12], "WAVE"));
        try require(std.mem.readInt(u32, bytes[4..8], .little) == bytes.len - 8);
        // Our frozen source and output writers use canonical PCM16 RIFF. A
        // different format is rejected, never guessed or resampled here.
        try require(same(bytes[12..16], "fmt ") and std.mem.readInt(u32, bytes[16..20], .little) == 16);
        try require(std.mem.readInt(u16, bytes[20..22], .little) == 1 and std.mem.readInt(u16, bytes[22..24], .little) == channels);
        try require(std.mem.readInt(u32, bytes[24..28], .little) == 48000);
        try require(std.mem.readInt(u32, bytes[28..32], .little) == 48000 * @as(u32, channels) * 2);
        try require(std.mem.readInt(u16, bytes[32..34], .little) == channels * 2 and std.mem.readInt(u16, bytes[34..36], .little) == 16);
        try require(same(bytes[36..40], "data") and std.mem.readInt(u32, bytes[40..44], .little) == bytes.len - 44);
        try require((bytes.len - 44) % (@as(usize, channels) * 2) == 0);
        return .{ .payload = bytes[44..], .channels = channels, .frames = (bytes.len - 44) / (@as(usize, channels) * 2) };
    }
    fn raw(self: Pcm16, frame: usize, channel: usize) i16 {
        return std.mem.readInt(i16, self.payload[(frame * self.channels + channel) * 2 ..][0..2], .little);
    }
    fn output(self: Pcm16, frame: usize, channel: usize) f64 {
        return @as(f64, @floatFromInt(self.raw(frame, channel))) / 32767.0;
    }
    fn source(self: Pcm16, frame: usize) f64 {
        return @as(f64, @floatFromInt(self.raw(frame, 0))) / 32768.0;
    }
};
const names = [_][]const u8{ "explore-harmony", "explore-bass", "explore-motif", "explore-percussion", "combat-harmony", "combat-bass", "combat-motif", "combat-percussion", "tension-harmony", "tension-bass", "tension-motif", "tension-percussion" };
const source_hashes = [_][]const u8{
    "ede2f4f9a85951f7d8515d3a034b18204425479756712b253c177995d3252272",
    "3c88f75469ef251dba8d3c28440f208fc3724c66a2dfe32e00974c04c08c32af",
    "d3214c12e595629a583a1e42d48997a7c4b6fbc61dc40f71a83125b95d4b0545",
    "a1b477aff2fbf80769df5f4ee5c678e4a1de52724bcce77767715b0c39af91ec",
    "638c779b91c4af4f3f937a1a0ef26f0ec64fb2ec9e1a97ab4c6ebf57bd01a7b8",
    "7164a98b3c707ce0861284ab1b911dcec653a6732932be1948076260acbc857b",
    "70abf722d68b75321be9fea5a83ad2263591b402904148b0cf0ea3c14f8f2b16",
    "0a10675d160adf04fcc94d3ac8b8be90c5c391a53ea0c99599147d46c45f81e2",
    "cba19e54f4fa8dac970c4491b16b7a3217f8fce333081ff09acba1f53db989e0",
    "67308dc315b44c56abf558eb20ed452e319ae19a6ddc3de19035e8cd6f3ec65f",
    "17aeed15e6cfeb2c9dc9f6310a7db5f34ff5050764b1fc285d660ddc95ca81d1",
    "90bcf85cdbd5ce37764d94d162b0addc1c8085f54456aef41376314cd18d7737",
};
const segment_names = [_][]const u8{ "explore-loop", "combat-loop", "tension-loop" };
const Stage = struct { entry_frame: u64, compare_start_frame: u64, compare_end_frame: u64, segment_id: u64, asset_generation: u64, transport_epoch: u64 };
const Request = struct {
    request_id: u64,
    operation: []const u8,
    submitted_frame: u64,
    bank_context: u64,
    asset_generation: u64,
    accepted_count: usize,
    accepted_control_tick: ?u64,
    accepted_render_frame: ?u64,
    terminal: ?[]const u8,
    terminal_observed_frame: ?u64,
    effective_frame: ?u64,
    input_order: ?u64,
};
const HostCompletion = struct {
    instance: struct { index: u16, generation: u16 },
    reason: enum { finished, stopped, stolen, rejected },
};
const Report = struct {
    schema: []const u8,
    result: []const u8,
    error_name: ?[]const u8,
    cleanup_error: ?[]const u8,
    bank_sha256: []const u8,
    content_sha256: []const u8,
    platform_profile_sha256: []const u8,
    rendered_frames: u64,
    sample_rate: u32,
    channels: u32,
    output_sha256: []const u8,
    context_value: bool,
    context_applied: bool,
    same_bank: bool,
    same_session: bool,
    source_stage: Stage,
    target_stage: Stage,
    requests: []const Request,
    peak_music_instances: u32,
    peak_stream_windows: u32,
    overlap_start_frame: u64,
    overlap_frames: u32,
    outgoing_retired_observed_frame: u64,
    retired_groups_at_onset: u32,
    provider_binds: usize,
    provider_unbound: usize,
    provider_opened: usize,
    provider_closed: usize,
    provider_read_attempts: usize,
    provider_live: usize,
    provider_destroyed: bool,
    request_accepted: usize,
    request_terminal: usize,
    worker_started: bool,
    shutdown_resources_observed: bool,
    host_completion_dropped: u64,
    sfx_absence_observed: bool,
    host_completion_count: usize,
    host_completions: []const HostCompletion,
    host_completion_observation_complete: bool,
    host_completion_capacity_reached: bool,
    host_completion_loss_exhausted: bool,
    worker_joined: bool,
    session_closed: bool,
    shutdown_sample_leases: u64,
    shutdown_live_instances: u64,
};
fn expectBank(loaded: *const bank.MusicBank) !void {
    const tables = loaded.tables;
    try require(loaded.metadata.generation == 206 and tables.platforms.len == 1 and loaded.metadata.profile == 0);
    const platform = tables.platforms[0];
    try require(std.meta.eql(platform.profile_hash, platformHash(platform)));
    try expectName(tables, platform.key, "lantern-owned-stage-v1");
    try require(platform.key.id == 14721460969189961702 and platform.key.name == 47);
    try require(same(&std.fmt.bytesToHex(platform.profile_hash, .lower), "9c89a784ff28874096e135b79ee166b576802b6b58957cf6e389459f4b627fab"));
    try require(platform.resident_limit_bytes == 16 * 1024 * 1024 and platform.max_bank_bytes == max_bank_bytes and platform.max_blob_bytes == 8 * 1024 * 1024);
    try require(tables.states.len == 2 and tables.segments.len == 3 and tables.sounds.len == 12 and tables.layers.len == 12 and tables.buses.len == 1 and loaded.bus_graph == null);
    try require(tables.buses[0].layout == .mono and tables.buses[0].gain_db == 0);
    try require(tables.contexts.len == 1 and tables.logic.len == 2 and tables.instructions.len == 5 and tables.parameters.len == 1 and tables.curves.len == 0 and tables.stinger_policies.len == 0 and tables.fill_steps.len == 0);
    try expectName(tables, tables.contexts[0].key, "stream-choice");
    try require(tables.contexts[0].kind == .boolean and tables.contexts[0].initial_integer == 0);
    try require(tables.logic[0].instructions.first == 0 and tables.logic[0].instructions.count == 3 and tables.logic[1].instructions.first == 3 and tables.logic[1].instructions.count == 2);
    try require(tables.instructions[0].op == .load_context and tables.instructions[0].reference == 0 and tables.instructions[1].op == .not_op and tables.instructions[2].op == .return_bool and tables.instructions[3].op == .load_context and tables.instructions[3].reference == 0 and tables.instructions[4].op == .return_bool);
    try require(tables.selectors.len == 2 and tables.candidates.len == 3);
    try require(tables.selectors[0].kind == .fixed and tables.selectors[0].candidates.first == 0 and tables.selectors[0].candidates.count == 1);
    try require(tables.selectors[1].kind == .condition and tables.selectors[1].candidates.first == 1 and tables.selectors[1].candidates.count == 2);
    for (tables.states, 0..) |state, i| {
        try expectName(tables, state.key, if (i == 0) "explore" else "combat");
        try require(state.selector == i);
    }
    for (tables.candidates, 0..) |candidate, i| try require(candidate.segment == i and candidate.condition == (if (i == 0) bank.schema.none else i - 1));
    try require(tables.transitions.len == 2 and tables.transition_paths.len == 2 and tables.cues.len == 6 and tables.fills.len == 1);
    for (tables.transitions, tables.transition_paths, 0..) |transition, path, i| {
        try expectName(tables, transition.key, if (i == 0) "explore-to-combat" else "explore-to-tension");
        try require(transition.from == 0 and transition.to == 1 and transition.selector == 1 and transition.condition == i);
        try require(transition.fill == bank.schema.none and transition.fade_ticks == 240 and transition.overlap_frames == 6000 and transition.sync == .authored_exit_cue and transition.fallback == .reject and transition.compatibility == 24 and transition.paths.first == i and transition.paths.count == 1);
        try expectName(tables, path.key, if (i == 0) "explore-to-combat-direct" else "explore-to-tension-direct");
        try require(path.transition == i and path.source_exit == 1 and path.target_entry == (i + 1) * 2 and path.fill == bank.schema.none and path.handoff == .continuous);
        const exit = tables.cues[path.source_exit];
        const entry = tables.cues[path.target_entry];
        try require(exit.segment == 0 and exit.kind == .exit and exit.tick == 3840 and exit.frame == 96000 and exit.tail_frames == 6000);
        try require(entry.segment == i + 1 and entry.kind == .entry and entry.tick == 0 and entry.frame == 0);
    }
    for (tables.fills) |fill| try require(fill.steps.count == 0);
    try require(tables.tempos.len == 1 and tables.tempo_spans.len == 1);
    const tempo = tables.tempos[0];
    const span = tables.tempo_spans[0];
    try require(tempo.ppq == 960 and tempo.total_ticks == 15360 and tempo.total_frames == source_frames and tempo.spans.first == 0 and tempo.spans.count == 1);
    try require(span.start_tick == 0 and span.end_tick == 15360 and span.start_frame == 0 and span.end_frame == source_frames and span.start_milli_bpm == 120000 and span.end_milli_bpm == 120000 and span.curve == .constant and span.numerator == 4 and span.denominator == 4);
    for (tables.segments, 0..) |segment, i| {
        try expectName(tables, segment.key, segment_names[i]);
        try require(segment.storage == .streaming and segment.frames == source_frames and segment.loop_start == 0 and segment.loop_end == source_frames and segment.layers.first == i * 4 and segment.layers.count == 4);
    }
    for (tables.sounds, 0..) |sound, i| {
        try expectName(tables, sound.key, names[i]);
        try require(sound.storage == .streaming and sound.layout == .mono and sound.channels == 1 and sound.channel_mask == 4 and sound.sample_rate_hz == 48000 and sound.frames == source_frames);
        try require(tables.codecs[sound.codec].kind == .ogg_opus and sound.chunks.count > 0 and sound.seeks.count > 0);
        const bytes = tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
        try require(same(&std.fmt.bytesToHex(sound.audio_hash, .lower), &hashHex(bytes)));
        const imported = tables.import_reports[sound.import_report];
        try require(same(&std.fmt.bytesToHex(imported.source_hash, .lower), source_hashes[i]));
        try require(imported.bypass == 1 and imported.source_format == .wav_integer and imported.source_frames == source_frames and imported.target_frames == source_frames and imported.source_sample_rate == 48000 and imported.target_sample_rate == 48000);
        try require(imported.loop_present == 1 and imported.source_loop_start == 0 and imported.source_loop_end == source_frames);
        for (0..i) |j| try require(!std.meta.eql(sound.audio_hash, tables.sounds[j].audio_hash));
    }
    for (tables.layers, 0..) |layer, i| try require(layer.sound == i and layer.segment == i / 4 and layer.bus == 0 and layer.source_start == 0 and layer.gain_db == 0 and layer.required == 1 and layer.gain_curve == bank.schema.none);
}
const Decoded = struct {
    stems: [12][]f32,
    fn init(loaded: *const bank.MusicBank) !Decoded {
        var result: Decoded = .{ .stems = undefined };
        var completed: usize = 0;
        errdefer for (result.stems[0..completed]) |samples| a.free(samples);
        for (loaded.tables.sounds, 0..) |sound, i| {
            const bytes = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
            var scan = try opus.inspect(a, bytes);
            defer scan.deinit();
            try require(scan.info.channels == 1 and scan.info.audible_frames == source_frames);
            var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
            defer decoder.deinit();
            result.stems[i] = try a.alloc(f32, source_frames);
            completed += 1;
            var cursor: usize = 0;
            var energy: f64 = 0;
            while (cursor < source_frames) {
                const n = @min(@as(usize, 137), source_frames - cursor);
                const decoded = try decoder.decode(result.stems[i][cursor..][0..n]);
                cursor += n;
                try require(decoded.frames == n and decoded.eos == (cursor == source_frames));
            }
            try decoder.validatePayloadToEnd();
            for (result.stems[i]) |sample| {
                try require(std.math.isFinite(sample));
                energy += @as(f64, sample) * sample;
            }
            try require(energy > 0.01);
        }
        return result;
    }
    fn deinit(self: *Decoded) void {
        for (self.stems) |samples| a.free(samples);
    }
    fn stereo(self: *const Decoded, target: usize, frame: usize) !f64 {
        try require(frame < source_frames);
        const begin: usize = target * 4;
        var sum: f64 = 0;
        for (self.stems[begin..][0..4]) |samples| sum += @as(f64, samples[frame]);
        return sum * @sqrt(@as(f64, 0.5));
    }
};
const Metrics = struct {
    compared_samples: u64 = 0,
    mismatched_samples: u64 = 0,
    max_abs_error: f64 = 0,
    sum_squared_error: f64 = 0,
    excluded_boundary_frames: u64 = 0,
    source_frames_compared: u64 = 0,
    target_frames_compared: u64 = 0,
    overlap_frames_compared: u64 = 0,
    overlap_samples_compared: u64 = 0,
};
fn compare(metrics: *Metrics, expected: f64, wav: Pcm16, frame: usize) !void {
    for (0..2) |channel| {
        const delta = @abs(expected - wav.output(frame, channel));
        try require(std.math.isFinite(delta));
        metrics.max_abs_error = @max(metrics.max_abs_error, delta);
        metrics.sum_squared_error += delta * delta;
        metrics.compared_samples += 1;
        if (delta > pcm_tolerance) metrics.mismatched_samples += 1;
    }
}
fn verifyPcm(loaded: *const bank.MusicBank, decoded: *const Decoded, r: Report, wav: Pcm16) !Metrics {
    try require(same(r.schema, "bugu.sme.owned-stream-selector-crossfade-report/v1") and same(r.result, "passed") and r.error_name == null and r.cleanup_error == null);
    try require(r.sample_rate == 48000 and r.channels == 2 and r.rendered_frames == wav.frames and wav.frames <= max_frames);
    try require(r.same_bank and r.same_session and r.worker_started and r.worker_joined and r.session_closed and r.shutdown_resources_observed and r.shutdown_sample_leases == 0 and r.shutdown_live_instances == 0);
    try require(r.provider_binds == 1 and r.provider_unbound == 1 and r.provider_opened == 12 and r.provider_closed == 12 and r.provider_read_attempts > 0 and r.provider_live == 0 and r.provider_destroyed);
    try require(r.sfx_absence_observed and r.host_completion_count == r.host_completions.len and r.host_completion_count < 128 and r.host_completion_dropped == 0 and r.host_completion_observation_complete and !r.host_completion_capacity_reached and !r.host_completion_loss_exhausted);
    for (r.host_completions, 0..) |completion, index| {
        try require(completion.instance.generation != 0);
        for (r.host_completions[0..index]) |prior| try require(prior.instance.index != completion.instance.index or prior.instance.generation != completion.instance.generation);
    }
    try require(r.requests.len == 4 and r.request_accepted == 4 and r.request_terminal == 4 and r.context_applied and r.peak_music_instances == 8 and r.peak_stream_windows == 8);
    const operations = [_][]const u8{ "start", "context", "state", "stop" };
    for (r.requests, 0..) |request, i| {
        try require(request.request_id > 0 and same(request.operation, operations[i]) and request.accepted_count == 1 and request.accepted_control_tick != null and request.accepted_render_frame != null and request.terminal != null and request.terminal_observed_frame != null and request.effective_frame != null);
        try require(request.bank_context > 0 and request.asset_generation > 0 and request.bank_context == r.requests[0].bank_context and request.asset_generation == r.requests[0].asset_generation);
        if (i == 1) {
            try require(same(request.terminal.?, "control_applied") and request.input_order != null);
            try require(request.effective_frame.? == request.accepted_render_frame.?);
        } else try require(same(request.terminal.?, "executed") and request.input_order == null);
        try require(request.submitted_frame <= request.accepted_render_frame.? and request.accepted_render_frame.? <= request.effective_frame.? and request.effective_frame.? <= request.terminal_observed_frame.? and request.terminal_observed_frame.? <= wav.frames);
        if (i > 0) try require(request.request_id > r.requests[i - 1].request_id and request.submitted_frame >= r.requests[i - 1].terminal_observed_frame.?);
    }
    const target_index: usize = if (r.context_value) 2 else 1;
    const source = r.source_stage;
    const target = r.target_stage;
    try require(source.entry_frame == r.requests[0].effective_frame.? and target.entry_frame == r.requests[2].effective_frame.?);
    try require(source.segment_id == loaded.tables.segments[0].key.id and target.segment_id == loaded.tables.segments[target_index].key.id);
    try require(source.asset_generation == target.asset_generation and source.asset_generation == r.requests[0].asset_generation);
    try require(source.transport_epoch > 0 and target.transport_epoch > 0);
    try require(r.requests[1].submitted_frame >= source.entry_frame and r.requests[1].submitted_frame - source.entry_frame >= 49152 and r.requests[1].submitted_frame - source.entry_frame <= 49407);
    try require(target.entry_frame >= source.entry_frame and target.entry_frame - source.entry_frame == 96000);
    try require(r.overlap_start_frame == target.entry_frame and r.overlap_frames == 6000);
    const overlap_end = try std.math.add(u64, r.overlap_start_frame, r.overlap_frames);
    try require(overlap_end <= wav.frames and r.outgoing_retired_observed_frame >= overlap_end and r.outgoing_retired_observed_frame <= wav.frames and r.outgoing_retired_observed_frame <= overlap_end + 8192 + 255 and r.retired_groups_at_onset > 0);
    try require(source.compare_start_frame == source.entry_frame + 1024 and source.compare_end_frame == target.entry_frame);
    try require(target.compare_start_frame == overlap_end and target.compare_end_frame == r.requests[3].submitted_frame);
    try require(target.compare_end_frame >= target.entry_frame and target.compare_end_frame - target.entry_frame >= 72000 and target.compare_end_frame - target.entry_frame <= 72255);
    try require(source.compare_start_frame < source.compare_end_frame and target.compare_start_frame < target.compare_end_frame and target.compare_end_frame <= wav.frames);
    var metrics: Metrics = .{};
    for (0..wav.frames) |frame| for (0..2) |channel| {
        const sample = wav.raw(frame, channel);
        try require(sample != std.math.minInt(i16) and sample != std.math.maxInt(i16));
    };
    for (@intCast(source.compare_start_frame)..@intCast(source.compare_end_frame)) |frame| {
        try compare(&metrics, try decoded.stereo(0, @intCast(@as(u64, frame) - source.entry_frame)), wav, frame);
        metrics.source_frames_compared += 1;
    }
    // Capture-before-update f32 arithmetic, independently implemented here.
    // No production ramp helper, observed gain, fitted coefficient or alignment.
    const step: f32 = @as(f32, 1) / @as(f32, 6000);
    var outgoing: f32 = 1;
    var incoming: f32 = 0;
    for (0..6000) |elapsed| {
        const frame: usize = @intCast(r.overlap_start_frame + elapsed);
        const expected = (try decoded.stereo(0, @intCast(@as(u64, frame) - source.entry_frame))) * outgoing + (try decoded.stereo(target_index, elapsed)) * incoming;
        try compare(&metrics, expected, wav, frame);
        metrics.overlap_frames_compared += 1;
        metrics.overlap_samples_compared += 2;
        outgoing += -step;
        incoming += step;
    }
    for (@intCast(target.compare_start_frame)..@intCast(target.compare_end_frame)) |frame| {
        try compare(&metrics, try decoded.stereo(target_index, @intCast(@as(u64, frame) - target.entry_frame)), wav, frame);
        metrics.target_frames_compared += 1;
    }
    metrics.excluded_boundary_frames = wav.frames - metrics.source_frames_compared - metrics.overlap_frames_compared - metrics.target_frames_compared;
    try require(metrics.source_frames_compared > 90000 and metrics.target_frames_compared >= 66000 and metrics.overlap_frames_compared == 6000 and metrics.overlap_samples_compared == 12000);
    return metrics;
}
const Arguments = struct { bank_path: []const u8, output_dir: []const u8, oracle_report: []const u8 };
fn arguments(init: std.process.Init) !Arguments {
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer it.deinit();
    _ = it.next();
    var values: [3]?[]const u8 = @splat(null);
    const flags = [_][]const u8{ "--bank", "--output-dir", "--report" };
    while (it.next()) |flag| {
        const index = for (flags, 0..) |name, i| {
            if (same(flag, name)) break i;
        } else return error.UnexpectedArgument;
        if (values[index] != null) return error.DuplicateArgument;
        const value = it.next() orelse return error.MissingArgumentValue;
        if (value.len == 0) return error.EmptyArgument;
        values[index] = try a.dupe(u8, value);
    }
    for (values) |v| if (v == null) return error.MissingArgument;
    return .{ .bank_path = values[0].?, .output_dir = values[1].?, .oracle_report = values[2].? };
}
const Evidence = struct {
    schema: []const u8 = "bugu.sme.owned-stream-selector-crossfade-oracle/v1",
    result: []const u8 = "failed",
    error_name: ?[]const u8 = null,
    bank_sha256: ?[64]u8 = null,
    report_sha256: ?[64]u8 = null,
    wav_sha256: ?[64]u8 = null,
    metrics: ?Metrics = null,
    pcm_abs_tolerance: f64 = pcm_tolerance,
    requested_allocator_capacity_bytes: usize = allocator_bytes,
    requested_allocator_consumed_bytes: usize = 0,
    source_is_original_lantern_twelve_stream_stems: bool = true,
    full_overlap_pcm_compared: bool = false,
    linear_ramp_model: []const u8 = "independent capture-before-update f32 accumulation; no production helper",
    native_codec_malloc_and_stack_included: bool = false,
    predicted_from_runtime_mixer: bool = false,
    waveform_fitted_alignment_or_gain: bool = false,
    full_boundary_pcm_compared: bool = false,
};
fn verify(args: Arguments, evidence: *Evidence) !void {
    const bytes = try read(args.bank_path, max_bank_bytes);
    evidence.bank_sha256 = hashHex(bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    try expectBank(&loaded);
    const report_bytes = try child(args.output_dir, "report.json", max_report_bytes);
    evidence.report_sha256 = hashHex(report_bytes);
    const parsed = try std.json.parseFromSlice(Report, a, report_bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const r = parsed.value;
    try require(same(r.bank_sha256, &evidence.bank_sha256.?) and same(r.content_sha256, &std.fmt.bytesToHex(loaded.content_hash, .lower)));
    try require(same(r.platform_profile_sha256, &std.fmt.bytesToHex(loaded.tables.platforms[0].profile_hash, .lower)));
    const wav_bytes = try child(args.output_dir, "output.wav", max_wav_bytes);
    evidence.wav_sha256 = hashHex(wav_bytes);
    try require(same(r.output_sha256, &evidence.wav_sha256.?));
    const wav = try Pcm16.parse(wav_bytes, 2);
    var decoded = try Decoded.init(&loaded);
    defer decoded.deinit();
    evidence.metrics = try verifyPcm(&loaded, &decoded, r, wav);
    if (evidence.metrics.?.mismatched_samples != 0) return error.PcmReferenceMismatch;
    evidence.full_overlap_pcm_compared = true;
}
pub fn main(init: std.process.Init) !void {
    io = init.io;
    const backing = try init.gpa.alloc(u8, allocator_bytes);
    defer init.gpa.free(backing);
    var fixed = std.heap.FixedBufferAllocator.init(backing);
    a = fixed.allocator();
    const args = try arguments(init);
    var evidence: Evidence = .{};
    verify(args, &evidence) catch |err| {
        evidence.error_name = @errorName(err);
    };
    evidence.result = if (evidence.error_name == null) "passed" else "failed";
    evidence.requested_allocator_consumed_bytes = fixed.end_index;
    var buffer: [max_output_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(evidence, .{ .whitespace = .indent_2 }, &writer);
    try writer.writeByte('\n');
    const file = try std.Io.Dir.cwd().createFile(io, args.oracle_report, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, writer.buffered());
    try file.sync(io);
    if (evidence.error_name != null) return error.StreamCrossfadeOracleFailed;
    try std.Io.File.stdout().writeStreamingAll(io, "sme-owned-stream-selector-crossfade-oracle: PASS\n");
}
