//! Independent bounded artifact oracle for the Lantern owned-stage demo.
//! Source candidate only: not executed. Never creates a Runtime, Service,
//! Provider or Worker. Only bank loader + continuous Opus codec decode predict
//! source PCM; reported executed frontiers locate windows, never WAV fitting.
const std = @import("std");
const bank = @import("sme-bank");
const opus = @import("sme-opus");
const source_frames: usize = 384_000;
const max_frames: usize = 393_216;
const max_bank_bytes: usize = 16 * 1024 * 1024;
const max_wav_bytes: usize = 44 + max_frames * 4;
const allocator_bytes: usize = 128 * 1024 * 1024;
const max_report_bytes: usize = 1024 * 1024;
const max_output_bytes: usize = 64 * 1024;
// Independent f32 mix tolerance plus the production PCM16 truncation bound.
// No gain/phase/offset is optimized against the WAV.
const pcm_tolerance: f64 = 0.00006;
const stem_names = [_][]const u8{ "explore-harmony", "explore-bass", "explore-motif", "explore-percussion" };
const source_hashes = [_][]const u8{
    "ede2f4f9a85951f7d8515d3a034b18204425479756712b253c177995d3252272",
    "3c88f75469ef251dba8d3c28440f208fc3724c66a2dfe32e00974c04c08c32af",
    "d3214c12e595629a583a1e42d48997a7c4b6fbc61dc40f71a83125b95d4b0545",
    "a1b477aff2fbf80769df5f4ee5c678e4a1de52724bcce77767715b0c39af91ec",
};
const combat_stem_names = [_][]const u8{ "combat-harmony", "combat-bass", "combat-motif", "combat-percussion" };
// Original Lantern LICENSES/assets.toml, not output-bank or demo-derived pins.
const combat_source_hashes = [_][]const u8{
    "638c779b91c4af4f3f937a1a0ef26f0ec64fb2ec9e1a97ab4c6ebf57bd01a7b8",
    "7164a98b3c707ce0861284ab1b911dcec653a6732932be1948076260acbc857b",
    "70abf722d68b75321be9fea5a83ad2263591b402904148b0cf0ea3c14f8f2b16",
    "0a10675d160adf04fcc94d3ac8b8be90c5c391a53ea0c99599147d46c45f81e2",
};
const sfx_source_sha = "046dbbfaa7b07e93fdbf79df7930be985b75ecf3535977121324e730062438a4";
const platform_sha = "910d13ebf82ac075479f619e006b4a4c9497892db283e3bb2c04130bfc369caf";
var a: std.mem.Allocator = undefined;
var io: std.Io = undefined;
fn require(ok: bool) !void { if (!ok) return error.OwnedStageOracleMismatch; }
fn same(left: []const u8, right: []const u8) bool { return std.mem.eql(u8, left, right); }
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
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{root, leaf});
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
fn expectBank(loaded: *const bank.MusicBank, stream: bool, combat: bool) !void {
    const tables = loaded.tables;
    try require(loaded.metadata.generation == (if (combat) @as(u64, 202) else if (stream) @as(u64, 201) else 200));
    try require(tables.platforms.len == 1 and loaded.metadata.profile == 0);
    const platform = tables.platforms[0];
    try expectName(tables, platform.key, "lantern-owned-stage-v1");
    try require(platform.key.name == 16 and platform.key.id == 14721460969189961702);
    try require(same(&std.fmt.bytesToHex(platform.profile_hash, .lower), platform_sha));
    try require(std.meta.eql(platform.profile_hash, platformHash(platform)));
    try require(platform.resident_limit_bytes == 16 * 1024 * 1024 and platform.max_bank_bytes == max_bank_bytes);
    try require(platform.max_blob_bytes == 8 * 1024 * 1024 and platform.max_chunk_bytes == 262144 and platform.max_table_records == 4096);
    try require(tables.themes.len == 1 and tables.states.len == 1 and tables.segments.len == 1 and tables.layers.len == 4 and tables.sounds.len == 4);
    try require(tables.transitions.len == 0 and tables.transition_paths.len == 0 and tables.fills.len == 0 and tables.fill_steps.len == 0 and tables.stinger_policies.len == 0);
    try require(tables.parameters.len == 0 and tables.curves.len == 0 and tables.buses.len == 1 and loaded.bus_graph == null);
    try expectName(tables, tables.themes[0].key, "lantern");
    try expectName(tables, tables.states[0].key, if (combat) "combat" else "explore");
    try expectName(tables, tables.buses[0].key, "music");
    try require(tables.buses[0].layout == .mono and tables.buses[0].gain_db == 0);
    const segment = tables.segments[0];
    try expectName(tables, segment.key, if (combat) "combat-loop" else "explore-loop");
    try require(segment.storage == (if (stream) bank.schema.Storage.streaming else .resident));
    try require(segment.frames == source_frames and segment.loop_start == 0 and segment.loop_end == source_frames);
    try require(segment.layers.first == 0 and segment.layers.count == 4 and segment.fallback_segment == bank.schema.none and segment.pickup_ticks == 0 and segment.emergency == 0);
    for (tables.layers, 0..) |layer, i| {
        try require(layer.segment == 0 and layer.sound == i and layer.bus == 0 and layer.source_start == 0 and layer.gain_db == 0 and layer.gain_curve == bank.schema.none and layer.required == 1);
        const sound = tables.sounds[layer.sound];
        try expectName(tables, sound.key, if (combat) combat_stem_names[i] else stem_names[i]);
        try require(sound.storage == (if (stream) bank.schema.Storage.streaming else .resident));
        try require(sound.layout == .mono and sound.channels == 1 and sound.channel_mask == 4 and sound.sample_rate_hz == 48000 and sound.frames == source_frames);
        try require(tables.codecs[sound.codec].kind == (if (stream) bank.schema.CodecKind.ogg_opus else .pcm_f32le));
        const imported = tables.import_reports[sound.import_report];
        try require(same(&std.fmt.bytesToHex(imported.source_hash, .lower), if (combat) combat_source_hashes[i] else source_hashes[i]));
        try require(imported.source_format == .wav_integer and imported.bypass == 1);
        if (stream) try require(sound.chunks.count > 0 and sound.seeks.count > 0);
        try require(imported.source_frames == source_frames and imported.target_frames == source_frames and imported.source_sample_rate == 48000 and imported.target_sample_rate == 48000);
        try require(imported.loop_present == 1 and imported.source_loop_start == 0 and imported.source_loop_end == source_frames);
        for (0..i) |j| try require(sound.key.id != tables.sounds[j].key.id and !std.meta.eql(sound.audio_hash, tables.sounds[j].audio_hash));
    }
}
const Decoded = struct {
    stems: [4][]f32,
    fn init(loaded: *const bank.MusicBank, stream: bool) !Decoded {
        var result: Decoded = .{ .stems = undefined };
        var count: usize = 0;
        errdefer for (result.stems[0..count]) |samples| a.free(samples);
        for (loaded.tables.layers, 0..) |layer, i| {
            const sound = loaded.tables.sounds[layer.sound];
            const bytes = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
            try require(same(&std.fmt.bytesToHex(sound.audio_hash, .lower), &hashHex(bytes)));
            result.stems[i] = try a.alloc(f32, source_frames);
            count += 1;
            if (!stream) {
                try require(bytes.len == source_frames * 4);
                for (result.stems[i], 0..) |*sample, frame| sample.* = @bitCast(std.mem.readInt(u32, bytes[frame * 4 ..][0..4], .little));
            } else {
                var scan = try opus.inspect(a, bytes);
                defer scan.deinit();
                try require(scan.info.channels == 1 and scan.info.audible_frames == source_frames);
                var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
                defer decoder.deinit();
                var cursor: usize = 0;
                // Deliberately not the runtime's 256-frame windows.
                while (cursor < source_frames) {
                    const n = @min(@as(usize, 137), source_frames - cursor);
                    const decoded = try decoder.decode(result.stems[i][cursor..][0..n]);
                    cursor += n;
                    try require(decoded.frames == n and decoded.eos == (cursor == source_frames));
                }
                try decoder.validatePayloadToEnd();
            }
            var energy: f64 = 0;
            for (result.stems[i]) |sample| {
                try require(std.math.isFinite(sample));
                energy += @as(f64, sample) * sample;
            }
            try require(energy > 0.01);
        }
        return result;
    }
    fn deinit(self: *Decoded) void { for (self.stems) |samples| a.free(samples); }
    fn stereo(self: *const Decoded, cursor: usize) f64 {
        var mixed: f64 = 0;
        for (self.stems) |samples| mixed += @as(f64, samples[cursor]) * @sqrt(@as(f64, 0.5));
        return mixed;
    }
};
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
    fn output(self: Pcm16, frame: usize, channel: usize) f64 { return @as(f64, @floatFromInt(self.raw(frame, channel))) / 32767.0; }
    fn source(self: Pcm16, frame: usize) f64 { return @as(f64, @floatFromInt(self.raw(frame, 0))) / 32768.0; }
};
// Independent wire views: never import the demo's report or algorithm.
const Kind = enum { plain_initial, stream, explore_stream, combat_stream, plain_return };
const Stage = struct {
    kind: Kind, entry_frame: u64, compare_start_frame: u64, compare_end_frame: u64,
    source_start_frame: u64, requested_music_frames: u32, binding_serial: u64,
    transport_epoch: u64, asset_generation: u64, bank_content_sha256: []const u8,
};
const Request = struct {
    request_id: u64, submitted_frame: u64, bank_context: u64, asset_generation: u64,
    accepted_count: usize, accepted_control_tick: ?u64, accepted_render_frame: ?u64,
    terminal: ?[]const u8, terminal_observed_frame: ?u64, effective_frame: ?u64,
};
const Instance = struct { index: u16, generation: u16 };
const Handoff = struct {
    explore_closed: usize, explore_unbound: usize, explore_live: usize,
    explore_binding_idle: bool, combat_binds_before: usize, combat_opened_before: usize,
    at_frame: u64, old_bank_rejected: bool,
};
const Report = struct {
    scene: ?[]const u8 = null,
    combat_bank_sha256: ?[]const u8 = null, combat_content_sha256: ?[]const u8 = null,
    provider_handoff: ?Handoff = null,
    combat_provider_binds: usize = 0, combat_provider_unbound: usize = 0,
    combat_provider_opened: usize = 0, combat_provider_closed: usize = 0,
    combat_provider_read_attempts: usize = 0, combat_provider_live: usize = 0,
    combat_provider_destroyed: bool = false,
    schema: []const u8, result: []const u8, error_name: ?[]const u8, cleanup_error: ?[]const u8,
    sample_rate: u32, channels: u32, rendered_frames: u64,
    plain_bank_sha256: []const u8, stream_bank_sha256: []const u8,
    plain_content_sha256: []const u8, stream_content_sha256: []const u8,
    sfx_wav_sha256: []const u8, script_sha256: []const u8, output_sha256: ?[]const u8,
    stages: []const Stage, requests: []const Request, sfx_instance: ?Instance, sfx_start_frame: ?u64, sfx_stop_frame: ?u64,
    sfx_completion_count: usize, sfx_stop_excluded_frames: u32,
    provider_binds: usize, provider_unbound: usize, provider_opened: usize,
    provider_closed: usize, provider_read_attempts: usize, provider_live: usize,
    worker_joined: bool, session_closed: bool, provider_destroyed: bool,
    shutdown_sample_leases: u64, shutdown_live_instances: u64,
    request_accepted: usize, request_terminal: usize, stage_acknowledgements: usize,
    same_session: bool, host_completion_dropped: u64, sfx_looping: bool,
    complete_recording: bool, fresh_owner_replay_verified: bool, diagnostics_complete: bool,
};
const Script = struct {
    scene: ?[]const u8 = null,
    schema: []const u8, sample_rate: u32, quantum_frames: u32, music_frames_per_stage: u32,
    sfx_start_source_frame: u32, sfx_stop_source_frame: u32, actions: []const []const u8,
};
const Artifact = struct { name: []const u8, bytes: usize, sha256: []const u8 };
const Artifacts = struct { schema: []const u8, files: []const Artifact, listed_bytes: usize, output_budget_bytes: usize, self_hash_excluded: bool };
const Metrics = struct {
    stage_right_samples: []u64,
    stage_left_samples: []u64,
    excluded_left_stop_ramp_samples: u64 = 0,
    excluded_boundary_frames: u64 = 0,
    max_abs_error: f64 = 0,
    sum_squared_error: f64 = 0,
    compared_samples: u64 = 0,
    mismatched_samples: u64 = 0,
};
fn compare(metrics: *Metrics, expected: f64, actual: f64) !void {
    try require(std.math.isFinite(expected) and std.math.isFinite(actual));
    const error_value = @abs(expected - actual);
    metrics.max_abs_error = @max(metrics.max_abs_error, error_value);
    metrics.sum_squared_error += error_value * error_value;
    metrics.compared_samples += 1;
    if (error_value > pcm_tolerance) metrics.mismatched_samples += 1;
}
fn validateScript(script: Script, scene_switch: bool) !void {
    try require(same(script.schema, if (scene_switch) "bugu.sme.owned-stream-stage-script/v2" else "bugu.sme.owned-stream-stage-script/v1"));
    if (scene_switch) try require(script.scene != null and same(script.scene.?, "explore-combat-stopped")) else try require(script.scene == null);
    try require(script.sample_rate == 48000 and script.quantum_frames == 256 and script.music_frames_per_stage == (if (scene_switch) @as(u32, 72000) else 96000));
    try require(script.sfx_start_source_frame == 24576 and script.sfx_stop_source_frame == 57344);
    const old_actions = [_][]const u8{ "plain_initial", "stream_with_sfx", "plain_return", "shutdown" };
    const new_actions = [_][]const u8{ "plain_initial", "explore_stream", "combat_stream_with_sfx", "plain_return", "shutdown" };
    const actions: []const []const u8 = if (scene_switch) &new_actions else &old_actions;
    try require(script.actions.len == actions.len);
    for (script.actions, actions) |actual, expected| try require(same(actual, expected));
}
fn checkReport(report: Report, plain: *const bank.MusicBank, stream: *const bank.MusicBank, plain_bytes: []const u8, stream_bytes: []const u8, sfx_bytes: []const u8, script_bytes: []const u8, wav_bytes: []const u8, wav: Pcm16, combat: ?*const bank.MusicBank, combat_bytes: ?[]const u8) !void {
    const scene_switch = combat != null;
    const stage_count: usize = if (scene_switch) 4 else 3;
    const music_frames: u64 = if (scene_switch) 72000 else 96000;
    const sfx_stage: usize = if (scene_switch) 2 else 1;
    try require(same(report.schema, if (scene_switch) "bugu.sme.owned-stream-stage-report/v2" else "bugu.sme.owned-stream-stage-report/v1") and same(report.result, "passed"));
    try require(report.error_name == null and report.cleanup_error == null and report.output_sha256 != null);
    try require(report.sample_rate == 48000 and report.channels == 2 and report.rendered_frames == wav.frames and wav.frames <= max_frames);
    try require(same(report.plain_bank_sha256, &hashHex(plain_bytes)) and same(report.stream_bank_sha256, &hashHex(stream_bytes)));
    try require(same(report.plain_content_sha256, &std.fmt.bytesToHex(plain.content_hash, .lower)) and same(report.stream_content_sha256, &std.fmt.bytesToHex(stream.content_hash, .lower)));
    try require(!std.meta.eql(plain.content_hash, stream.content_hash));
    try require(same(report.sfx_wav_sha256, &hashHex(sfx_bytes)) and same(report.script_sha256, &hashHex(script_bytes)) and same(report.output_sha256.?, &hashHex(wav_bytes)));
    try require(report.stages.len == stage_count and report.requests.len == stage_count * 2);
    if (combat) |loaded| {
        try require(report.scene != null and same(report.scene.?, "explore-combat-stopped"));
        try require(report.combat_bank_sha256 != null and report.combat_content_sha256 != null and combat_bytes != null);
        try require(same(report.combat_bank_sha256.?, &hashHex(combat_bytes.?)));
        try require(same(report.combat_content_sha256.?, &std.fmt.bytesToHex(loaded.content_hash, .lower)));
        try require(!std.meta.eql(loaded.content_hash, stream.content_hash) and !std.meta.eql(loaded.content_hash, plain.content_hash));
        try require(report.provider_handoff != null);
        const handoff = report.provider_handoff.?;
        try require(handoff.explore_closed == 4 and handoff.explore_unbound == 1 and handoff.explore_live == 0 and handoff.explore_binding_idle);
        try require(handoff.combat_binds_before == 0 and handoff.combat_opened_before == 0 and handoff.old_bank_rejected);
        try require(report.requests[3].terminal_observed_frame != null);
        try require(handoff.at_frame >= report.requests[3].terminal_observed_frame.? and handoff.at_frame <= report.requests[4].submitted_frame);
        try require(report.combat_provider_binds == 1 and report.combat_provider_unbound == 1 and report.combat_provider_opened == 4 and report.combat_provider_closed == 4 and report.combat_provider_read_attempts > 0 and report.combat_provider_live == 0 and report.combat_provider_destroyed);
    }

    // These are the actual public start/stop receipts, not scripted times.
    // A reported stage entry must be the corresponding executed start frontier.
    for (report.requests, 0..) |request, index| {
        try require(request.request_id > 0 and request.bank_context > 0);
        try require(request.bank_context == report.requests[0].bank_context);
        for (report.requests[0..index]) |prior| try require(prior.request_id != request.request_id);
        try require(request.accepted_count == 1 and request.accepted_control_tick != null and request.accepted_render_frame != null);
        try require(request.terminal != null and request.terminal_observed_frame != null and request.effective_frame != null);
        try require(same(request.terminal.?, "executed"));
        try require(request.submitted_frame <= request.accepted_render_frame.? and request.accepted_render_frame.? <= request.effective_frame.?);
        try require(request.effective_frame.? <= request.terminal_observed_frame.? and request.terminal_observed_frame.? <= wav.frames);
        const stage = report.stages[index / 2];
        try require(request.asset_generation == stage.asset_generation);
        if (index % 2 == 0) {
            try require(request.effective_frame.? == stage.entry_frame);
            try require(request.terminal_observed_frame.? <= stage.compare_start_frame);
        } else {
            try require(request.submitted_frame == stage.compare_end_frame);
        }
        if (index > 0) {
            const prior = report.requests[index - 1];
            try require(prior.terminal_observed_frame.? <= request.submitted_frame);
            try require(prior.accepted_control_tick.? <= request.accepted_control_tick.?);
        }
    }
    try require(report.sfx_instance != null and report.sfx_instance.?.generation != 0);
    const old_kinds = [_]Kind{ .plain_initial, .stream, .plain_return };
    const new_kinds = [_]Kind{ .plain_initial, .explore_stream, .combat_stream, .plain_return };
    const kinds: []const Kind = if (scene_switch) &new_kinds else &old_kinds;
    for (report.stages, 0..) |stage, index| {
        try require(stage.kind == kinds[index] and stage.source_start_frame == 0 and stage.requested_music_frames == music_frames);
        try require(stage.entry_frame <= stage.compare_start_frame and stage.compare_start_frame <= stage.compare_end_frame and stage.compare_end_frame <= wav.frames);
        try require(stage.compare_start_frame - stage.entry_frame >= 512 and stage.compare_start_frame - stage.entry_frame <= 2048);
        try require(stage.compare_end_frame - stage.entry_frame >= music_frames and stage.compare_end_frame - stage.entry_frame <= music_frames + 255);
        try require(stage.compare_end_frame - stage.compare_start_frame >= music_frames - 3000);
        try require(stage.binding_serial > 0 and stage.transport_epoch > 0 and stage.asset_generation > 0);
        try require(same(stage.bank_content_sha256, if (index == 1) report.stream_content_sha256 else if (scene_switch and index == 2) report.combat_content_sha256.? else report.plain_content_sha256));
        if (index > 0) {
            const previous = report.stages[index - 1];
            try require(stage.entry_frame > previous.compare_end_frame and stage.binding_serial > previous.binding_serial and stage.transport_epoch > previous.transport_epoch and stage.asset_generation > previous.asset_generation);
        }
    }
    try require(report.sfx_start_frame != null and report.sfx_stop_frame != null);
    const source_entry = report.stages[sfx_stage].entry_frame;
    const start = report.sfx_start_frame.?;
    const stop = report.sfx_stop_frame.?;
    try require(start >= source_entry + 24576 and start <= source_entry + 24831);
    try require(stop >= source_entry + 57344 and stop <= source_entry + 57599 and stop > start and stop - start < 48000);
    try require(report.sfx_stop_excluded_frames == 256 and stop + 256 < report.stages[sfx_stage].compare_end_frame and report.sfx_completion_count == 1);
    try require(report.provider_binds == 1 and report.provider_unbound == 1 and report.provider_opened == 4 and report.provider_closed == 4 and report.provider_read_attempts > 0 and report.provider_live == 0);
    try require(report.worker_joined and report.session_closed and report.provider_destroyed and report.shutdown_sample_leases == 0 and report.shutdown_live_instances == 0);
    try require(report.request_accepted == stage_count * 2 and report.request_accepted == report.request_terminal and report.stage_acknowledgements == stage_count - 1);
    try require(report.same_session and report.host_completion_dropped == 0 and report.sfx_looping);
    try require(!report.complete_recording and !report.fresh_owner_replay_verified and !report.diagnostics_complete);
}
fn checkArtifacts(output_dir: []const u8, manifest_bytes: []const u8, report_bytes: []const u8, wav_bytes: []const u8, script_bytes: []const u8) !void {
    const parsed = try std.json.parseFromSlice(Artifacts, a, manifest_bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always, .max_value_len = 64 * 1024 });
    defer parsed.deinit();
    const manifest = parsed.value;
    try require(same(manifest.schema, "bugu.sme.owned-stream-stage-artifacts/v1") and manifest.self_hash_excluded and manifest.files.len == 3);
    const names = [_][]const u8{ "input-script.json", "output.wav", "report.json" };
    const contents = [_][]const u8{ script_bytes, wav_bytes, report_bytes };
    var seen: [3]bool = @splat(false);
    var total: usize = 0;
    for (manifest.files) |file| {
        const index = for (names, 0..) |name, i| { if (same(file.name, name)) break i; } else return error.UnexpectedArtifactName;
        try require(!seen[index]);
        seen[index] = true;
        try require(file.bytes == contents[index].len and same(file.sha256, &hashHex(contents[index])));
        total = try std.math.add(usize, total, file.bytes);
    }
    try require(total == manifest.listed_bytes and total + manifest_bytes.len <= manifest.output_budget_bytes and manifest.output_budget_bytes <= 4 * 1024 * 1024);
    const copied_script = try child(output_dir, "input-script.json", 16 * 1024);
    defer a.free(copied_script);
    try require(same(copied_script, script_bytes));
}
fn checkPcm(report: Report, plain: *const Decoded, stream: *const Decoded, combat: ?*const Decoded, wav: Pcm16, sfx: Pcm16) !Metrics {
    const sfx_stage: usize = if (combat != null) 2 else 1;
    const right = try a.alloc(u64, report.stages.len);
    errdefer a.free(right);
    const left = try a.alloc(u64, report.stages.len);
    errdefer a.free(left);
    @memset(right, 0);
    @memset(left, 0);
    var metrics: Metrics = .{ .stage_right_samples = right, .stage_left_samples = left };
    // Check every real output sample for clipping, including un-compared
    // startup/stop/drain boundaries. PCM16 is finite by construction.
    for (0..wav.frames) |frame| for (0..2) |channel| {
        const value = wav.raw(frame, channel);
        try require(value != std.math.maxInt(i16) and value != std.math.minInt(i16));
    };
    var covered_frames: u64 = 0;
    for (report.stages, 0..) |stage, scene| {
        const decoded = if (scene == 1) stream else if (combat != null and scene == 2) combat.? else plain;
        const begin: usize = @intCast(stage.compare_start_frame);
        const end: usize = @intCast(stage.compare_end_frame);
        covered_frames += end - begin;
        for (begin..end) |frame| {
            const cursor: usize = @intCast(@as(u64, frame) - stage.entry_frame);
            try require(cursor < source_frames);
            const expected_music = decoded.stereo(cursor);
            try compare(&metrics, expected_music, wav.output(frame, 1));
            metrics.stage_right_samples[scene] += 1;
            const start = report.sfx_start_frame.?;
            const stop = report.sfx_stop_frame.?;
            if (scene == sfx_stage and frame >= stop and frame < stop + 256) {
                metrics.excluded_left_stop_ramp_samples += 1;
                continue;
            }
            var effect: f64 = 0;
            if (scene == sfx_stage and frame >= start and frame < stop) {
                const elapsed = @as(u64, frame) - start;
                const gain = @min(@as(f64, 1), @as(f64, @floatFromInt(elapsed)) / 128.0);
                effect = sfx.source(@intCast(elapsed % 48000)) * 0.25 * gain;
            }
            try compare(&metrics, expected_music + effect, wav.output(frame, 0));
            metrics.stage_left_samples[scene] += 1;
        }
    }
    metrics.excluded_boundary_frames = wav.frames - covered_frames;
    try require(metrics.compared_samples > 550000 and metrics.excluded_left_stop_ramp_samples == 256);
    return metrics;
}
const Arguments = struct {
    plain: []const u8, stream: []const u8, sfx: []const u8, script: []const u8,
    output_dir: []const u8, oracle_report: []const u8, combat: ?[]const u8,
};
fn arguments(init: std.process.Init) !Arguments {
    var iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer iter.deinit();
    _ = iter.next();
    var values: [7]?[]const u8 = @splat(null);
    const flags = [_][]const u8{ "--plain-bank", "--stream-bank", "--sfx-wav", "--script", "--output-dir", "--oracle-report", "--combat-bank" };
    while (iter.next()) |flag| {
        const index = for (flags, 0..) |name, i| { if (same(flag, name)) break i; } else return error.UnexpectedArgument;
        if (values[index] != null) return error.DuplicateArgument;
        const value = iter.next() orelse return error.MissingArgumentValue;
        if (value.len == 0) return error.EmptyArgument;
        values[index] = try a.dupe(u8, value);
    }
    for (values[0..6]) |value| if (value == null) return error.MissingArgument;
    return .{ .plain = values[0].?, .stream = values[1].?, .sfx = values[2].?, .script = values[3].?, .output_dir = values[4].?, .oracle_report = values[5].?, .combat = values[6] };
}
const Evidence = struct {
    scene: ?[]const u8 = null, combat_bank_sha256: ?[64]u8 = null,
    schema: []const u8 = "bugu.sme.owned-stream-stage-oracle/v1",
    result: []const u8 = "failed",
    error_name: ?[]const u8 = null,
    plain_bank_sha256: ?[64]u8 = null, stream_bank_sha256: ?[64]u8 = null,
    report_sha256: ?[64]u8 = null, wav_sha256: ?[64]u8 = null,
    sfx_sha256: ?[64]u8 = null, script_sha256: ?[64]u8 = null,
    metrics: ?Metrics = null,
    pcm_abs_tolerance: f64 = pcm_tolerance,
    total_render_frame_cap: usize = max_frames,
    requested_allocator_capacity_bytes: usize = allocator_bytes,
    requested_allocator_consumed_bytes: usize = 0,
    native_codec_malloc_and_stack_included: bool = false,
    predicted_from_runtime_mixer: bool = false,
    waveform_fitted_alignment_or_gain: bool = false,
    full_boundary_pcm_compared: bool = false,
    sfx_stop_left_excluded_frames: u32 = 256,
    output_budget_bytes: usize = max_output_bytes,
};
fn verify(args: Arguments, evidence: *Evidence) !void {
    const scene_switch = args.combat != null;
    if (scene_switch) {
        evidence.schema = "bugu.sme.owned-stream-stage-oracle/v2";
        evidence.scene = "explore-combat-stopped";
    }
    const combat_bytes: ?[]u8 = if (args.combat) |path| try read(path, max_bank_bytes) else null;
    defer if (combat_bytes) |bytes| a.free(bytes);
    var combat: ?bank.MusicBank = if (combat_bytes) |bytes| try bank.MusicBank.load(a, bytes) else null;
    defer if (combat) |*loaded| loaded.deinit();
    if (combat_bytes) |bytes| evidence.combat_bank_sha256 = hashHex(bytes);
    const plain_bytes = try read(args.plain, max_bank_bytes);
    defer a.free(plain_bytes);
    const stream_bytes = try read(args.stream, max_bank_bytes);
    defer a.free(stream_bytes);
    const sfx_bytes = try read(args.sfx, 96044);
    defer a.free(sfx_bytes);
    const script_bytes = try read(args.script, 16 * 1024);
    defer a.free(script_bytes);
    const report_bytes = try child(args.output_dir, "report.json", max_report_bytes);
    defer a.free(report_bytes);
    const wav_bytes = try child(args.output_dir, "output.wav", max_wav_bytes);
    defer a.free(wav_bytes);
    const artifacts_bytes = try child(args.output_dir, "artifacts.json", 64 * 1024);
    defer a.free(artifacts_bytes);
    evidence.plain_bank_sha256 = hashHex(plain_bytes);
    evidence.stream_bank_sha256 = hashHex(stream_bytes);
    evidence.report_sha256 = hashHex(report_bytes);
    evidence.wav_sha256 = hashHex(wav_bytes);
    evidence.sfx_sha256 = hashHex(sfx_bytes);
    evidence.script_sha256 = hashHex(script_bytes);
    try require(sfx_bytes.len == 96044 and same(&hashHex(sfx_bytes), sfx_source_sha));
    const sfx = try Pcm16.parse(sfx_bytes, 1);
    try require(sfx.frames == 48000);
    const wav = try Pcm16.parse(wav_bytes, 2);
    const script = try std.json.parseFromSlice(Script, a, script_bytes, .{ .ignore_unknown_fields = false, .allocate = .alloc_always, .max_value_len = 16 * 1024 });
    defer script.deinit();
    try validateScript(script.value, scene_switch);
    const report = try std.json.parseFromSlice(Report, a, report_bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always, .max_value_len = max_report_bytes });
    defer report.deinit();
    var plain = try bank.MusicBank.load(a, plain_bytes);
    defer plain.deinit();
    var stream = try bank.MusicBank.load(a, stream_bytes);
    defer stream.deinit();
    try expectBank(&plain, false, false);
    try expectBank(&stream, true, false);
    if (combat) |*loaded| {
        try expectBank(loaded, true, true);
        try require(std.meta.eql(plain.tables.platforms[0], loaded.tables.platforms[0]));
    }
    try require(std.meta.eql(plain.tables.platforms[0], stream.tables.platforms[0]));
    try checkReport(report.value, &plain, &stream, plain_bytes, stream_bytes, sfx_bytes, script_bytes, wav_bytes, wav, if (combat) |*loaded| loaded else null, combat_bytes);
    try checkArtifacts(args.output_dir, artifacts_bytes, report_bytes, wav_bytes, script_bytes);
    var plain_decoded = try Decoded.init(&plain, false);
    defer plain_decoded.deinit();
    var stream_decoded = try Decoded.init(&stream, true);
    defer stream_decoded.deinit();
    var combat_decoded: ?Decoded = if (combat) |*loaded| try Decoded.init(loaded, true) else null;
    defer if (combat_decoded) |*decoded| decoded.deinit();
    evidence.metrics = try checkPcm(report.value, &plain_decoded, &stream_decoded, if (combat_decoded) |*decoded| decoded else null, wav, sfx);
    if (evidence.metrics.?.mismatched_samples != 0) return error.PcmReferenceMismatch;
}
fn createOutputDir(path: []const u8) !std.Io.Dir {
    if (path.len == 0 or path.len > 4096) return error.InvalidOutputPath;
    var components = std.fs.path.componentIterator(path);
    var parent = try std.Io.Dir.cwd().openDir(io, components.root() orelse ".", .{ .follow_symlinks = false });
    defer parent.close(io);
    var current = components.next() orelse return error.InvalidOutputPath;
    while (true) {
        if (std.mem.eql(u8, current.name, ".") or std.mem.eql(u8, current.name, "..")) return error.InvalidOutputPath;
        if (components.next()) |next| {
            const child_dir = try parent.openDir(io, current.name, .{ .follow_symlinks = false });
            parent.close(io); parent = child_dir; current = next;
        } else {
            try parent.createDir(io, current.name, .default_dir);
            return parent.openDir(io, current.name, .{ .follow_symlinks = false });
        }
    }
}
const BoundaryCase = struct {
    name: []const u8, file: []const u8, file_bytes: usize, read_bytes: ?usize = null,
    expected_error: ?[]const u8 = null, actual_error: ?[]const u8 = null,
    result: []const u8 = "passed",
};
fn boundaryCases(path: []const u8) ![4]BoundaryCase {
    const dir = try createOutputDir(path);
    defer dir.close(io);
    const names = [_][]const u8{ "cap_minus_one", "cap", "cap_plus_one", "truncated_header" };
    const files = [_][]const u8{ "cap-minus-one.bin", "cap.bin", "cap-plus-one.bin", "truncated.wav" };
    const payloads = [_][]const u8{ "1234567", "12345678", "123456789", "RIFF" };
    var cases: [4]BoundaryCase = undefined;
    for (names, payloads, 0..) |name, payload, index| {
        // Only four fixed exclusive files in the freshly created no-link dir.
        {
            const file = try dir.createFile(io, files[index], .{ .exclusive = true });
            defer file.close(io);
            try file.writeStreamingAll(io, payload);
            try file.sync(io);
        }
        var path_buffer: [8192]u8 = undefined;
        const input_path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ path, files[index] });
        cases[index] = .{ .name = name, .file = files[index], .file_bytes = payload.len };
        if (index == 2) {
            cases[index].expected_error = "StreamTooLong";
            if (read(input_path, 8)) |bytes| {
                a.free(bytes);
                return error.ExpectedInputBoundaryFailure;
            } else |err| {
                if (err != error.StreamTooLong) return err;
                cases[index].actual_error = @errorName(err);
            }
        } else {
            const bytes = try read(input_path, 8);
            defer a.free(bytes);
            try require(same(bytes, payload));
            cases[index].read_bytes = bytes.len;
            if (index == 3) {
                cases[index].expected_error = "OwnedStageOracleMismatch";
                // Exercise the real parser's initial length guard only.
                if (Pcm16.parse(bytes, 1)) |_| {
                    return error.ExpectedInputBoundaryFailure;
                } else |err| {
                    if (err != error.OwnedStageOracleMismatch) return err;
                    cases[index].actual_error = @errorName(err);
                }
            }
        }
    }
    return cases;
}
fn checkInputBoundaries(path: []const u8) !void {
    var debug: std.heap.DebugAllocator(.{ .safety = true }) = .init;
    var deinitialized = false;
    defer if (!deinitialized) { _ = debug.deinit(); };
    a = debug.allocator();
    const cases = try boundaryCases(path);
    const allocation_check = debug.deinit();
    deinitialized = true;
    if (allocation_check != .ok) return error.InputBoundaryAllocatorLeak;
    // All file/dir handles and case allocations have been released before PASS.
    var buffer: [64 * 1024]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(.{
        .schema = "bugu.sme.input-boundaries/v1",
        .tool = "owned_stream_stage_oracle", .result = "passed",
        .limit_bytes = @as(usize, 8), .payload_bytes = @as(usize, 28),
        .allocator_live_bytes = @as(usize, 0),
        .allocator_scope = "selfcheck requested-byte allocator only; excludes process RSS",
        .cases = cases,
    }, .{}, &output);
    try output.writeByte('\n');
    try std.Io.File.stdout().writeStreamingAll(io, output.buffered());
}
fn maybeCheckInputBoundaries(init: std.process.Init) !bool {
    var iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer iter.deinit();
    _ = iter.next();
    const first = iter.next() orelse return false;
    if (!same(first, "--check-input-boundaries")) return false;
    const path = iter.next() orelse return error.MissingArgumentValue;
    if (iter.next() != null) return error.UnexpectedArgument;
    try checkInputBoundaries(path);
    return true;
}
pub fn main(init: std.process.Init) !void {
    io = init.io;
    if (try maybeCheckInputBoundaries(init)) return;
    const backing = try init.gpa.alloc(u8, allocator_bytes);
    defer init.gpa.free(backing);
    var fixed = std.heap.FixedBufferAllocator.init(backing);
    a = fixed.allocator();
    const args = try arguments(init);
    var evidence: Evidence = .{};
    verify(args, &evidence) catch |err| { evidence.error_name = @errorName(err); };
    evidence.result = if (evidence.error_name == null) "passed" else "failed";
    evidence.requested_allocator_consumed_bytes = fixed.end_index;
    var output_buffer: [max_output_bytes]u8 = undefined;
    var serialized = std.Io.Writer.fixed(&output_buffer);
    // A bounded normal-stack buffer still preserves failure JSON if the
    // separate requested-byte arena was exhausted during reference decoding.
    try std.json.Stringify.value(evidence, .{ .whitespace = .indent_2 }, &serialized);
    try serialized.writeByte('\n');
    // Exclusive output preserves a truthful failure result without replacing
    // previous evidence. The demo artifact directory is never changed here.
    const file = try std.Io.Dir.cwd().createFile(io, args.oracle_report, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, serialized.buffered());
    try file.sync(io);
    if (evidence.error_name != null) return error.OwnedStageOracleFailed;
    try std.Io.File.stdout().writeStreamingAll(io, "sme-owned-stream-stage-oracle: PASS\n");
}
