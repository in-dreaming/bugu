//! Independent sixteen-stem, eight-edge continuous scene PCM oracle. Unexecuted candidate.
//! Source-only candidate; all 6000 overlap frames are independently checked.
//! No runtime/provider/Worker imports; reads real compiled PCM and executed frontiers.
const std = @import("std");
const bank = @import("sme-bank");
const opus = @import("sme-opus");
const source_frames: usize = 384000;
const max_frames: usize = 1048576;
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
const names = [_][]const u8{ "explore-harmony", "explore-bass", "explore-motif", "explore-percussion", "tension-harmony", "tension-bass", "tension-motif", "tension-percussion", "combat-harmony", "combat-bass", "combat-motif", "combat-percussion", "dialogue-harmony", "dialogue-bass", "dialogue-motif", "dialogue-percussion" };
const source_hashes = [_][]const u8{
    "ede2f4f9a85951f7d8515d3a034b18204425479756712b253c177995d3252272",
    "3c88f75469ef251dba8d3c28440f208fc3724c66a2dfe32e00974c04c08c32af",
    "d3214c12e595629a583a1e42d48997a7c4b6fbc61dc40f71a83125b95d4b0545",
    "a1b477aff2fbf80769df5f4ee5c678e4a1de52724bcce77767715b0c39af91ec",
    "cba19e54f4fa8dac970c4491b16b7a3217f8fce333081ff09acba1f53db989e0",
    "67308dc315b44c56abf558eb20ed452e319ae19a6ddc3de19035e8cd6f3ec65f",
    "17aeed15e6cfeb2c9dc9f6310a7db5f34ff5050764b1fc285d660ddc95ca81d1",
    "90bcf85cdbd5ce37764d94d162b0addc1c8085f54456aef41376314cd18d7737",
    "638c779b91c4af4f3f937a1a0ef26f0ec64fb2ec9e1a97ab4c6ebf57bd01a7b8",
    "7164a98b3c707ce0861284ab1b911dcec653a6732932be1948076260acbc857b",
    "70abf722d68b75321be9fea5a83ad2263591b402904148b0cf0ea3c14f8f2b16",
    "0a10675d160adf04fcc94d3ac8b8be90c5c391a53ea0c99599147d46c45f81e2",
    "a2547eec72cec9cec77b4126548d5f61c4f4fbe179438621f40158642a259d4e",
    "4426c434f52e298bbf812749b572c50d4d00843737783f24cb51bdd8051c88e2",
    "1d9a0e0ea3ae641d8b14106df2fe7bb630f0ff462e1bb3076039dd86f96bb102",
    "c2fbe465fcca634334e9cc4b3af76d2269e354b42b1690899ae2c6337724142a",
};
const state_names = [_][]const u8{ "explore", "tension", "combat", "dialogue" };
const segment_names = [_][]const u8{ "explore-loop", "tension-loop", "combat-loop", "dialogue-loop" };
const transition_names = [_][]const u8{ "explore-to-tension", "tension-to-combat", "combat-to-dialogue", "dialogue-to-explore" };
const Stage = struct { entry_frame: u64, compare_start_frame: u64, compare_end_frame: u64, segment_id: u64, asset_generation: u64, transport_epoch: u64 };
const Request = struct {
    action_id: u32,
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
    settled_frame: ?u64,
};
const HostCompletion = struct {
    instance: struct { index: u16, generation: u16 },
    reason: enum { finished, stopped, stolen, rejected },
};
const Transition = struct {
    request_id: u64,
    from_state: u64,
    to_state: u64,
    source_segment: u64,
    target_segment: u64,
    onset_frame: u64,
    settled_frame: u64,
    overlap_frames: u32,
    retired_groups_at_onset: u32,
    settled_window_count: u32,
};
const ScriptAction = struct {
    action_id: u32,
    at_frame: u64,
    deadline_frame: u64,
    operation: []const u8,
    scene: ?[]const u8,
    expected: []const u8,
};
const Script = struct { schema: []const u8, actions: []const ScriptAction };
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
    script_sha256: []const u8,
    script_actions_completed: usize,
    same_bank: bool,
    same_session: bool,
    stages: []const Stage,
    transitions: []const Transition,
    requests: []const Request,
    peak_music_instances: u32,
    peak_stream_windows: u32,
    overlap_frames: u32,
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
    try require(loaded.metadata.generation == 207 and tables.platforms.len == 1 and loaded.metadata.profile == 0 and loaded.metadata.initial_state == 0);
    const platform = tables.platforms[0];
    try require(std.meta.eql(platform.profile_hash, platformHash(platform)));
    try expectName(tables, platform.key, "lantern-owned-stage-v1");
    try require(platform.key.id == 14721460969189961702 and platform.key.name == 60);
    try require(same(&std.fmt.bytesToHex(platform.profile_hash, .lower), "561c61a84b6db69479bf679cad9cdba7e3b11d29f05095219c5be233ec02b321"));
    try require(platform.resident_limit_bytes == 16 * 1024 * 1024 and platform.max_bank_bytes == max_bank_bytes and platform.max_blob_bytes == 8 * 1024 * 1024);
    try require(tables.states.len == 4 and tables.segments.len == 4 and tables.sounds.len == 16 and tables.layers.len == 16 and tables.buses.len == 1 and loaded.bus_graph == null);
    try require(tables.buses[0].layout == .mono and tables.buses[0].gain_db == 0);
    try require(tables.contexts.len == 0 and tables.logic.len == 0 and tables.instructions.len == 0 and tables.parameters.len == 0 and tables.curves.len == 0 and tables.stinger_policies.len == 0 and tables.fill_steps.len == 0);
    try require(tables.selectors.len == 4 and tables.candidates.len == 4);
    for (tables.states, tables.selectors, tables.candidates, 0..) |state, selector, candidate, i| {
        try expectName(tables, state.key, state_names[i]);
        try require(state.selector == i and selector.kind == .fixed and selector.candidates.first == i and selector.candidates.count == 1);
        try require(candidate.segment == i and candidate.condition == bank.schema.none);
    }
    try require(tables.transitions.len == 4 and tables.transition_paths.len == 4 and tables.cues.len == 8 and tables.fills.len == 1);
    for (tables.transitions, tables.transition_paths, 0..) |transition, path, i| {
        const target = (i + 1) % 4;
        try expectName(tables, transition.key, transition_names[i]);
        try require(transition.from == i and transition.to == target and transition.selector == target and transition.condition == bank.schema.none);
        try require(transition.fill == bank.schema.none and transition.fade_ticks == 240 and transition.overlap_frames == 6000 and transition.sync == .authored_exit_cue and transition.fallback == .reject and transition.compatibility == 24 and transition.paths.first == i and transition.paths.count == 1);
        try require(path.transition == i and path.source_exit == i * 2 + 1 and path.target_entry == target * 2 and path.fill == bank.schema.none and path.handoff == .continuous);
        const exit = tables.cues[path.source_exit];
        const entry = tables.cues[path.target_entry];
        try require(exit.segment == i and exit.kind == .exit and exit.tick == 3840 and exit.frame == 96000 and exit.tail_frames == 6000);
        try require(entry.segment == target and entry.kind == .entry and entry.tick == 0 and entry.frame == 0);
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
    stems: [16][]f32,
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
fn verifyPcm(loaded: *const bank.MusicBank, decoded: *const Decoded, r: Report, script: Script, wav: Pcm16) !Metrics {
    try require(same(r.schema, "bugu.sme.owned-scene-cycle-report/v1") and same(r.result, "passed") and r.error_name == null and r.cleanup_error == null);
    try require(r.sample_rate == 48000 and r.channels == 2 and r.rendered_frames == wav.frames and wav.frames <= max_frames);
    try require(r.same_bank and r.same_session and r.worker_started and r.worker_joined and r.session_closed and r.shutdown_resources_observed and r.shutdown_sample_leases == 0 and r.shutdown_live_instances == 0);
    try require(r.provider_binds == 1 and r.provider_unbound == 1 and r.provider_opened == 16 and r.provider_closed == 16 and r.provider_read_attempts > 0 and r.provider_live == 0 and r.provider_destroyed);
    try require(r.sfx_absence_observed and r.host_completion_count == r.host_completions.len and r.host_completion_count == 36 and r.host_completion_dropped == 0 and r.host_completion_observation_complete and !r.host_completion_capacity_reached and !r.host_completion_loss_exhausted);
    for (r.host_completions, 0..) |completion, index| {
        try require(completion.instance.generation != 0);
        for (r.host_completions[0..index]) |prior| try require(prior.instance.index != completion.instance.index or prior.instance.generation != completion.instance.generation);
    }
    try require(r.requests.len == 10 and r.request_accepted == 10 and r.request_terminal == 10 and r.script_actions_completed == 10 and r.stages.len == 9 and r.transitions.len == 8 and r.peak_music_instances == 8 and r.peak_stream_windows == 8 and r.overlap_frames == 6000);
    try require(same(script.schema, "bugu.sme.scene-cycle-script/v1") and script.actions.len == 10);
    for (r.requests, script.actions, 0..) |request, action, i| {
        const operation = if (i == 0) "start" else if (i == 9) "stop" else "state";
        try require(same(action.operation, operation) and same(action.expected, "executed") and action.action_id > 0);
        try require(action.at_frame % 256 == 0 and action.deadline_frame % 256 == 0 and action.at_frame < action.deadline_frame and action.deadline_frame <= max_frames);
        if (i == 9) try require(action.scene == null) else try require(action.scene != null and same(action.scene.?, state_names[i % 4]));
        if (i == 0) try require(action.at_frame == 0);
        if (i > 0) try require(action.action_id > script.actions[i - 1].action_id and action.at_frame >= script.actions[i - 1].at_frame);
        try require(request.action_id == action.action_id and request.request_id > 0 and same(request.operation, operation) and request.accepted_count == 1 and request.accepted_control_tick != null and request.accepted_render_frame != null and request.terminal != null and request.terminal_observed_frame != null and request.effective_frame != null and request.settled_frame != null);
        try require(request.bank_context > 0 and request.asset_generation == 207 and request.bank_context == r.requests[0].bank_context);
        try require(same(request.terminal.?, "executed") and request.input_order == null);
        try require(action.at_frame <= request.submitted_frame and request.submitted_frame <= request.accepted_render_frame.? and request.accepted_render_frame.? <= request.effective_frame.? and request.effective_frame.? <= request.terminal_observed_frame.? and request.terminal_observed_frame.? <= request.settled_frame.? and request.settled_frame.? <= action.deadline_frame and request.terminal_observed_frame.? <= wav.frames);
        if (i > 0) try require(request.request_id > r.requests[i - 1].request_id and request.submitted_frame >= r.requests[i - 1].settled_frame.?);
    }
    var metrics: Metrics = .{};
    for (0..wav.frames) |frame| for (0..2) |channel| {
        const sample = wav.raw(frame, channel);
        try require(sample != std.math.minInt(i16) and sample != std.math.maxInt(i16));
    };
    for (r.stages, 0..) |stage, index| {
        try require(stage.entry_frame == r.requests[index].effective_frame.? and stage.segment_id == loaded.tables.segments[index % 4].key.id and stage.asset_generation == 207 and stage.transport_epoch > 0);
        try require(stage.compare_start_frame == stage.entry_frame + (if (index == 0) @as(u64, 1024) else 6000));
        const end = if (index + 1 < r.stages.len) r.stages[index + 1].entry_frame else r.requests[9].submitted_frame;
        try require(stage.compare_end_frame == end and stage.compare_start_frame < end and end <= wav.frames);
        if (index == 8) try require(end - stage.entry_frame >= 32768);
        // Every visit starts at its own real entry. Reusing an old source cursor
        // or decoder window would disagree with these independent original PCM.
        for (@intCast(stage.compare_start_frame)..@intCast(end)) |frame| {
            try compare(&metrics, try decoded.stereo(index % 4, @intCast(@as(u64, frame) - stage.entry_frame)), wav, frame);
            if (index == 0) metrics.source_frames_compared += 1 else metrics.target_frames_compared += 1;
        }
    }
    for (r.transitions, 0..) |transition, index| {
        const source = r.stages[index];
        const target = r.stages[index + 1];
        const overlap_end = try std.math.add(u64, transition.onset_frame, 6000);
        try require(target.entry_frame == source.entry_frame + 96000 and transition.onset_frame == target.entry_frame and transition.overlap_frames == 6000);
        try require(transition.request_id == r.requests[index + 1].request_id and transition.from_state == loaded.tables.states[index % 4].key.id and transition.to_state == loaded.tables.states[(index + 1) % 4].key.id);
        try require(transition.source_segment == source.segment_id and transition.target_segment == target.segment_id);
        try require(transition.retired_groups_at_onset > 0 and transition.settled_window_count == 4 and transition.settled_frame == r.requests[index + 1].settled_frame.? and transition.settled_frame >= overlap_end and transition.settled_frame <= overlap_end + 8192 + 255 and transition.settled_frame <= script.actions[index + 1].deadline_frame);
        try require(r.requests[index + 2].submitted_frame >= transition.settled_frame and overlap_end <= wav.frames);
        // Capture-before-update f32 arithmetic independently reset at EACH edge.
        // No production mixer helper, fitted gain or waveform-aligned offset.
        const step: f32 = @as(f32, 1) / @as(f32, 6000);
        var outgoing: f32 = 1;
        var incoming: f32 = 0;
        for (0..6000) |elapsed| {
            const frame: usize = @intCast(transition.onset_frame + elapsed);
            const expected = (try decoded.stereo(index % 4, @intCast(@as(u64, frame) - source.entry_frame))) * outgoing + (try decoded.stereo((index + 1) % 4, elapsed)) * incoming;
            try compare(&metrics, expected, wav, frame);
            metrics.overlap_frames_compared += 1;
            metrics.overlap_samples_compared += 2;
            outgoing += -step;
            incoming += step;
        }
    }
    metrics.excluded_boundary_frames = wav.frames - metrics.source_frames_compared - metrics.overlap_frames_compared - metrics.target_frames_compared;
    try require(metrics.source_frames_compared > 90000 and metrics.target_frames_compared > 600000 and metrics.overlap_frames_compared == 48000 and metrics.overlap_samples_compared == 96000);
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
    schema: []const u8 = "bugu.sme.owned-scene-cycle-oracle/v1",
    result: []const u8 = "failed",
    error_name: ?[]const u8 = null,
    bank_sha256: ?[64]u8 = null,
    report_sha256: ?[64]u8 = null,
    script_sha256: ?[64]u8 = null,
    wav_sha256: ?[64]u8 = null,
    metrics: ?Metrics = null,
    pcm_abs_tolerance: f64 = pcm_tolerance,
    requested_allocator_capacity_bytes: usize = allocator_bytes,
    requested_allocator_consumed_bytes: usize = 0,
    source_is_original_lantern_sixteen_stream_stems: bool = true,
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
    const script_bytes = try child(args.output_dir, "script.json", 16 * 1024);
    evidence.script_sha256 = hashHex(script_bytes);
    try require(same(r.script_sha256, &evidence.script_sha256.?));
    const script = try std.json.parseFromSlice(Script, a, script_bytes, .{ .ignore_unknown_fields = false, .duplicate_field_behavior = .@"error" });
    defer script.deinit();
    const wav_bytes = try child(args.output_dir, "output.wav", max_wav_bytes);
    evidence.wav_sha256 = hashHex(wav_bytes);
    try require(same(r.output_sha256, &evidence.wav_sha256.?));
    const wav = try Pcm16.parse(wav_bytes, 2);
    var decoded = try Decoded.init(&loaded);
    defer decoded.deinit();
    evidence.metrics = try verifyPcm(&loaded, &decoded, r, script.value, wav);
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
    if (evidence.error_name != null) return error.SceneCycleOracleFailed;
    try std.Io.File.stdout().writeStreamingAll(io, "sme-owned-scene-cycle-oracle: PASS\n");
}
