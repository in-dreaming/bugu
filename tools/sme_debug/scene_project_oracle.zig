//! Independent author-project / scene-bundle eight-edge PCM oracle. Source-only candidate.
//! Source-only candidate; all 6000 overlap frames are independently checked.
//! No runtime/provider/Worker imports; reads real compiled PCM and executed frontiers.
const std = @import("std");
const builtin = @import("builtin");
const bank = @import("sme-bank");
const opus = @import("sme-opus");
const max_source_frames: usize = 1048576;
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
fn child(root: []const u8, leaf: []const u8, limit: usize) ![]u8 {
    try require(std.fs.path.isAbsolute(root));
    try relative(leaf);
    var current = try std.Io.Dir.cwd().openDir(io, "/", .{ .follow_symlinks = false });
    defer current.close(io);
    var root_parts = std.mem.splitScalar(u8, root, '/');
    while (root_parts.next()) |part| {
        if (part.len == 0) continue;
        try require(!same(part, ".") and !same(part, ".."));
        const next = try current.openDir(io, part, .{ .follow_symlinks = false });
        current.close(io);
        current = next;
    }
    var parts = std.mem.splitScalar(u8, leaf, '/');
    var component = parts.next().?;
    while (parts.next()) |next_component| {
        const next = try current.openDir(io, component, .{ .follow_symlinks = false });
        current.close(io);
        current = next;
        component = next_component;
    }
    if (builtin.os.tag != .linux) return error.UnsupportedOraclePlatform;
    const flags: std.posix.O = .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true, .NOCTTY = true };
    const fd = try std.posix.openat(current.handle, component, flags, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const info = try file.stat(io);
    try require(info.kind == .file and info.size <= limit);
    const bytes = try a.alloc(u8, @intCast(info.size));
    errdefer a.free(bytes);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    try reader.interface.readSliceAll(bytes);
    if (reader.interface.takeByte()) |_| return error.OracleSourceGrew else |err| {
        if (err != error.EndOfStream) return err;
    }
    const after = try file.stat(io);
    try require(after.kind == .file and after.inode == info.inode and after.nlink == info.nlink and after.size == info.size and std.meta.eql(after.mtime, info.mtime) and std.meta.eql(after.ctime, info.ctime));
    return bytes;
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
const Payload = struct { file: []const u8, bytes: u64, sha256: []const u8 };
const Manifest = struct {
    schema: []const u8,
    profile: []const u8,
    quantum_frames: u32,
    fade_frames: u32,
    bank: Payload,
    script: Payload,
    scenes: [4]struct { label: []const u8, state: []const u8, id: u64 },
    transitions: [4]struct { name: []const u8, id: u64 },
    project_sha256: []const u8,
    sources: [16]struct { sound_id: u64, path: []const u8, bytes: u64, sha256: []const u8 },
};
const Spec = struct { schema: []const u8, scenes: [4]struct { label: []const u8, state: []const u8 }, transitions: [4][]const u8, script: []const u8 };
const Provenance = struct {
    schema: []const u8,
    author_project_sha256: []const u8,
    script_sha256: []const u8,
    spec_sha256: []const u8,
    generated_audio: bool,
    compiled_bank: bool,
    runtime_executed: bool,
    sources: [16]struct { sound: []const u8, path: []const u8, original_path: []const u8, sha256: []const u8, bytes: u64 },
};
fn validateNumericTokens(value: std.json.Value) !void {
    switch (value) {
        .object => |object| {
            var entries = object.iterator();
            while (entries.next()) |entry| {
                const key = entry.key_ptr.*;
                if (same(key, "id") or same(key, "sound_id") or same(key, "bytes") or same(key, "quantum_frames") or same(key, "fade_frames")) {
                    switch (entry.value_ptr.*) {
                        .integer => |n| try require(n >= 0),
                        .number_string => |n| {
                            try require(n.len > 0);
                            for (n) |c| try require(c >= '0' and c <= '9');
                        },
                        else => return error.InvalidOracleNumericToken,
                    }
                }
                try validateNumericTokens(entry.value_ptr.*);
            }
        },
        .array => |items| for (items.items) |item| try validateNumericTokens(item),
        else => {},
    }
}
fn numericTokens(bytes: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .duplicate_field_behavior = .@"error" });
    defer parsed.deinit();
    try validateNumericTokens(parsed.value);
}
const Graph = struct {
    states: [4]usize,
    segments: [4]usize,
    sounds: [4][4]usize,
    track_counts: [4]usize,
    layer_gains: [4][4]f64,
    entry_frames: [4]u64,
    exit_frames: [4]u64,
    frames: [4]u64,
    loop_start: [4]u64,
    loop_end: [4]u64,
    labels: [4][]const u8,
};
fn findName(t: bank.schema.Tables, records: anytype, name: []const u8) !usize {
    var found: ?usize = null;
    for (records, 0..) |record, i| if (same(try bank.string(t, record.key.name), name)) {
        try require(found == null);
        found = i;
    };
    return found orelse error.UnknownOracleEntity;
}
fn relative(path: []const u8) !void {
    try require(path.len > 0 and path.len <= 1024 and path[0] != '/');
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        try require(part.len > 0 and part.len <= 255 and !same(part, ".") and !same(part, ".."));
        for (part) |c| try require(c >= 32 and c != 127 and c != '\\' and c != ':');
    }
}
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
    bundle_manifest_sha256: []const u8,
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
fn expectBank(loaded: *const bank.MusicBank, manifest: Manifest, spec: Spec) !Graph {
    const t = loaded.tables;
    const variable_tracks = same(spec.schema, "bugu.sme.scene-author/v2");
    try require(t.states.len == 4 and t.segments.len == 4 and t.sounds.len == 16 and (if (variable_tracks) t.layers.len >= 4 and t.layers.len <= 16 else t.layers.len == 16) and t.buses.len == 1 and loaded.bus_graph == null);
    try require(t.buses[0].layout == .mono and t.buses[0].gain_db == 0);
    try require(t.contexts.len == 0 and t.logic.len == 0 and t.instructions.len == 0 and t.parameters.len == 0 and t.curves.len == 0 and t.stinger_policies.len == 0 and t.fill_steps.len == 0);
    try require(t.selectors.len == 4 and t.candidates.len == 4 and t.transitions.len == 4 and t.transition_paths.len == 4);
    try require(loaded.metadata.profile < t.platforms.len);
    const platform = t.platforms[loaded.metadata.profile];
    try require(std.meta.eql(platform.profile_hash, platformHash(platform)));
    try require(if (variable_tracks) same(manifest.schema, "bugu.sme.scene-bundle/v2") else same(manifest.schema, "bugu.sme.scene-bundle/v1") and same(spec.schema, "bugu.sme.scene-author/v1"));
    try require(same(manifest.profile, if (variable_tracks) "owned_scene_cycle_v2" else "owned_scene_cycle_v1") and manifest.quantum_frames == 256 and manifest.fade_frames == 6000);
    var graph: Graph = undefined;
    var seen: [16]bool = @splat(false);
    var active_layers: usize = 0;
    for (spec.scenes, 0..) |scene, i| {
        try require(same(scene.label, manifest.scenes[i].label) and same(scene.state, manifest.scenes[i].state));
        for (spec.scenes[0..i]) |prior| try require(!same(prior.label, scene.label) and !same(prior.state, scene.state));
        const state = try findName(t, t.states, scene.state);
        graph.states[i] = state;
        graph.labels[i] = scene.label;
        try require(manifest.scenes[i].id == t.states[state].key.id);
        if (i == 0) try require(state == loaded.metadata.initial_state);
        const selector = t.selectors[t.states[state].selector];
        try require(selector.kind == .fixed and selector.candidates.count == 1);
        const candidate = t.candidates[selector.candidates.first];
        try require(candidate.condition == bank.schema.none);
        graph.segments[i] = candidate.segment;
        for (graph.segments[0..i]) |prior| try require(prior != candidate.segment);
        const segment = t.segments[candidate.segment];
        try require(segment.storage == .streaming and (if (variable_tracks) segment.layers.count >= 1 and segment.layers.count <= 4 else segment.layers.count == 4) and segment.loop_start <= segment.loop_end and segment.loop_end <= segment.frames);
        try require(segment.frames > 0 and segment.frames <= max_source_frames);
        try require(segment.layers.first <= t.layers.len and segment.layers.count <= t.layers.len - segment.layers.first);
        graph.track_counts[i] = segment.layers.count;
        active_layers += segment.layers.count;
        graph.frames[i] = segment.frames;
        graph.loop_start[i] = segment.loop_start;
        graph.loop_end[i] = segment.loop_end;
        for (t.layers[segment.layers.first..][0..segment.layers.count], 0..) |layer, j| {
            try require(layer.segment == candidate.segment and layer.sound < 16 and !seen[layer.sound] and layer.bus == 0 and layer.source_start == 0 and std.math.isFinite(layer.gain_db) and layer.gain_db >= -60 and layer.gain_db <= 0 and @floor(layer.gain_db) == layer.gain_db and layer.required == 1 and layer.gain_curve == bank.schema.none);
            seen[layer.sound] = true;
            graph.sounds[i][j] = layer.sound;
            // Independent f64 static-dB model, not the production f32 helper.
            graph.layer_gains[i][j] = std.math.pow(f64, 10, @as(f64, layer.gain_db) / 20);
            try require(t.sounds[layer.sound].frames >= segment.frames);
        }
    }
    try require(active_layers == t.layers.len);
    for (spec.transitions, 0..) |name, i| {
        const target = (i + 1) % 4;
        const index = try findName(t, t.transitions, name);
        try require(index == i and same(name, manifest.transitions[i].name));
        const edge = t.transitions[index];
        try require(edge.key.id == manifest.transitions[i].id and edge.from == graph.states[i] and edge.to == graph.states[target]);
        try require(edge.selector == t.states[graph.states[target]].selector and edge.condition == bank.schema.none and edge.fill == bank.schema.none and edge.overlap_frames == 6000 and edge.sync == .authored_exit_cue and edge.fallback == .reject and edge.paths.count == 1);
        const path = t.transition_paths[edge.paths.first];
        try require(path.transition == index and path.fill == bank.schema.none and path.handoff == .continuous);
        const exit = t.cues[path.source_exit];
        const entry = t.cues[path.target_entry];
        try require(exit.segment == graph.segments[i] and entry.segment == graph.segments[target] and exit.kind == .exit and entry.kind == .entry and exit.tail_frames >= 6000);
        graph.exit_frames[i] = exit.frame;
        graph.entry_frames[target] = entry.frame;
        try require(exit.frame + 6000 <= graph.frames[i]);
        if (graph.loop_end[i] > graph.loop_start[i]) try require(exit.frame + 6000 <= graph.loop_end[i]);
    }
    for (0..4) |i| try require(graph.entry_frames[i] < graph.frames[i] and graph.exit_frames[i] < graph.frames[i]);
    for (t.fills) |fill| try require(fill.steps.count == 0);
    var total_frames: u64 = 0;
    for (t.sounds) |sound| {
        try require(sound.storage == .streaming and sound.layout == .mono and sound.channels == 1 and sound.channel_mask == 4 and sound.sample_rate_hz == 48000 and sound.frames > 0 and sound.frames <= max_source_frames);
        total_frames = try std.math.add(u64, total_frames, sound.frames);
        try require(total_frames <= 16 * 1048576);
        try require(t.codecs[sound.codec].kind == .ogg_opus and sound.chunks.count > 0 and sound.seeks.count > 0);
        const bytes = t.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
        try require(same(&std.fmt.bytesToHex(sound.audio_hash, .lower), &hashHex(bytes)));
    }
    return graph;
}
// Derive from authored loop boundaries, never waveform-align or fit a cursor.
fn sourceCursor(graph: *const Graph, scene: usize, start: u64, elapsed: u64) !usize {
    const raw = try std.math.add(u64, start, elapsed);
    const begin = graph.loop_start[scene];
    const end = graph.loop_end[scene];
    const cursor = if (end > begin and raw >= end) begin + (raw - end) % (end - begin) else raw;
    try require(cursor < graph.frames[scene]);
    return @intCast(cursor);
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
            try require(scan.info.channels == 1 and scan.info.audible_frames == sound.frames);
            var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
            defer decoder.deinit();
            result.stems[i] = try a.alloc(f32, @intCast(sound.frames));
            completed += 1;
            var cursor: usize = 0;
            while (cursor < sound.frames) {
                const n = @min(@as(usize, 137), @as(usize, @intCast(sound.frames)) - cursor);
                const decoded = try decoder.decode(result.stems[i][cursor..][0..n]);
                cursor += n;
                try require(decoded.frames == n and decoded.eos == (cursor == sound.frames));
            }
            try decoder.validatePayloadToEnd();
            for (result.stems[i]) |sample| {
                try require(std.math.isFinite(sample));
            }
        }
        return result;
    }
    fn deinit(self: *Decoded) void {
        for (self.stems) |samples| a.free(samples);
    }
    fn stereo(self: *const Decoded, graph: *const Graph, target: usize, frame: usize) !f64 {
        var sum: f64 = 0;
        for (graph.sounds[target][0..graph.track_counts[target]], graph.layer_gains[target][0..graph.track_counts[target]]) |index, layer_gain| {
            const samples = self.stems[index];
            try require(frame < samples.len);
            sum += @as(f64, samples[frame]) * layer_gain;
        }
        return sum * @sqrt(@as(f64, 0.5));
    }
};
const Metrics = struct {
    compared_samples: u64 = 0,
    stable_regions_compared: u64 = 0,
    empty_stable_regions: u64 = 0,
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
fn verifyPcm(loaded: *const bank.MusicBank, graph: *const Graph, decoded: *const Decoded, r: Report, script: Script, wav: Pcm16) !Metrics {
    try require(same(r.schema, "bugu.sme.scene-project-report/v1") and same(r.result, "passed") and r.error_name == null and r.cleanup_error == null);
    try require(r.sample_rate == 48000 and r.channels == 2 and r.rendered_frames == wav.frames and wav.frames <= max_frames);
    try require(r.same_bank and r.same_session and r.worker_started and r.worker_joined and r.session_closed and r.shutdown_resources_observed and r.shutdown_sample_leases == 0 and r.shutdown_live_instances == 0);
    try require(r.provider_binds == 1 and r.provider_unbound == 1 and r.provider_opened == 16 and r.provider_closed == 16 and r.provider_read_attempts > 0 and r.provider_live == 0 and r.provider_destroyed);
    var expected_completions: usize = 0;
    var minimum_peak: usize = 0;
    for (0..9) |i| expected_completions += graph.track_counts[i % 4];
    for (graph.track_counts) |count| minimum_peak = @max(minimum_peak, count);
    try require(r.sfx_absence_observed and r.host_completion_count == r.host_completions.len and r.host_completion_count == expected_completions and r.host_completion_dropped == 0 and r.host_completion_observation_complete and !r.host_completion_capacity_reached and !r.host_completion_loss_exhausted);
    for (r.host_completions, 0..) |completion, index| {
        try require(completion.instance.generation != 0);
        for (r.host_completions[0..index]) |prior| try require(prior.instance.index != completion.instance.index or prior.instance.generation != completion.instance.generation);
    }
    try require(r.requests.len == 10 and r.request_accepted == 10 and r.request_terminal == 10 and r.script_actions_completed == 10 and r.stages.len == 9 and r.transitions.len == 8 and r.peak_music_instances >= minimum_peak and r.peak_music_instances <= 8 and r.peak_stream_windows >= minimum_peak and r.peak_stream_windows <= 8 and r.overlap_frames == 6000);
    try require(same(script.schema, "bugu.sme.scene-cycle-script/v1") and script.actions.len == 10);
    for (r.requests, script.actions, 0..) |request, action, i| {
        const operation = if (i == 0) "start" else if (i == 9) "stop" else "state";
        try require(same(action.operation, operation) and same(action.expected, "executed") and action.action_id > 0);
        try require(action.at_frame % 256 == 0 and action.deadline_frame % 256 == 0 and action.at_frame < action.deadline_frame and action.deadline_frame <= max_frames);
        if (i == 9) try require(action.scene == null) else try require(action.scene != null and same(action.scene.?, graph.labels[i % 4]));
        if (i == 0) try require(action.at_frame == 0);
        if (i > 0) try require(action.action_id > script.actions[i - 1].action_id and action.at_frame >= script.actions[i - 1].at_frame);
        try require(request.action_id == action.action_id and request.request_id > 0 and same(request.operation, operation) and request.accepted_count == 1 and request.accepted_control_tick != null and request.accepted_render_frame != null and request.terminal != null and request.terminal_observed_frame != null and request.effective_frame != null and request.settled_frame != null);
        try require(request.bank_context > 0 and request.asset_generation == loaded.metadata.generation and request.bank_context == r.requests[0].bank_context);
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
        try require(stage.entry_frame == r.requests[index].effective_frame.? and stage.segment_id == loaded.tables.segments[graph.segments[index % 4]].key.id and stage.asset_generation == loaded.metadata.generation and stage.transport_epoch > 0 and stage.transport_epoch == r.stages[0].transport_epoch);
        try require(stage.compare_start_frame == stage.entry_frame + (if (index == 0) @as(u64, 1024) else 6000));
        const end = if (index + 1 < r.stages.len) r.stages[index + 1].entry_frame else r.requests[9].submitted_frame;
        try require(stage.compare_end_frame == end and stage.entry_frame <= end and end <= wav.frames);
        const compare_start = @min(stage.compare_start_frame, end);
        if (compare_start < end) metrics.stable_regions_compared += 1 else metrics.empty_stable_regions += 1;
        // Every visit starts at its own real entry. Reusing an old source cursor
        // or decoder window would disagree with these independent original PCM.
        for (@intCast(compare_start)..@intCast(end)) |frame| {
            try compare(&metrics, try decoded.stereo(graph, index % 4, try sourceCursor(graph, index % 4, if (index == 0) 0 else graph.entry_frames[index % 4], @as(u64, frame) - stage.entry_frame)), wav, frame);
            if (index == 0) metrics.source_frames_compared += 1 else metrics.target_frames_compared += 1;
        }
    }
    for (r.transitions, 0..) |transition, index| {
        const source = r.stages[index];
        const target = r.stages[index + 1];
        const overlap_end = try std.math.add(u64, transition.onset_frame, 6000);
        try require(target.entry_frame >= source.entry_frame and try sourceCursor(graph, index % 4, if (index == 0) 0 else graph.entry_frames[index % 4], target.entry_frame - source.entry_frame) == graph.exit_frames[index % 4] and transition.onset_frame == target.entry_frame and transition.overlap_frames == 6000);
        try require(transition.request_id == r.requests[index + 1].request_id and transition.from_state == loaded.tables.states[graph.states[index % 4]].key.id and transition.to_state == loaded.tables.states[graph.states[(index + 1) % 4]].key.id);
        try require(transition.source_segment == source.segment_id and transition.target_segment == target.segment_id);
        try require(transition.retired_groups_at_onset > 0 and transition.settled_window_count == graph.track_counts[(index + 1) % 4] and transition.settled_frame == r.requests[index + 1].settled_frame.? and transition.settled_frame >= overlap_end and transition.settled_frame <= overlap_end + 8192 + 255 and transition.settled_frame <= script.actions[index + 1].deadline_frame);
        try require(r.requests[index + 2].submitted_frame >= transition.settled_frame and overlap_end <= wav.frames);
        // Capture-before-update f32 arithmetic independently reset at EACH edge.
        // No production mixer helper, fitted gain or waveform-aligned offset.
        const step: f32 = @as(f32, 1) / @as(f32, 6000);
        var outgoing: f32 = 1;
        var incoming: f32 = 0;
        for (0..6000) |elapsed| {
            const frame: usize = @intCast(transition.onset_frame + elapsed);
            const expected = (try decoded.stereo(graph, index % 4, try sourceCursor(graph, index % 4, if (index == 0) 0 else graph.entry_frames[index % 4], @as(u64, frame) - source.entry_frame))) * outgoing + (try decoded.stereo(graph, (index + 1) % 4, try sourceCursor(graph, (index + 1) % 4, graph.entry_frames[(index + 1) % 4], elapsed))) * incoming;
            try compare(&metrics, expected, wav, frame);
            metrics.overlap_frames_compared += 1;
            metrics.overlap_samples_compared += 2;
            outgoing += -step;
            incoming += step;
        }
    }
    metrics.excluded_boundary_frames = wav.frames - metrics.source_frames_compared - metrics.overlap_frames_compared - metrics.target_frames_compared;
    try require(metrics.stable_regions_compared + metrics.empty_stable_regions == 9 and metrics.overlap_frames_compared == 48000 and metrics.overlap_samples_compared == 96000);
    return metrics;
}
const Arguments = struct { bundle_dir: []const u8, project_dir: []const u8, output_dir: []const u8, oracle_report: []const u8, expected_layer: ?[]const u8 = null, expected_gain_db: ?i8 = null, expected_segment: ?[]const u8 = null, expected_sound: ?[]const u8 = null, expected_scene_track_counts: ?[4]usize = null };
fn arguments(init: std.process.Init) !Arguments {
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer it.deinit();
    _ = it.next();
    var values: [9]?[]const u8 = @splat(null);
    const flags = [_][]const u8{ "--bundle", "--project", "--output-dir", "--report", "--expected-layer", "--expected-gain-db", "--expected-segment", "--expected-sound", "--expected-scene-track-counts" };
    while (it.next()) |flag| {
        const index = for (flags, 0..) |name, i| {
            if (same(flag, name)) break i;
        } else return error.UnexpectedArgument;
        if (values[index] != null) return error.DuplicateArgument;
        const value = it.next() orelse return error.MissingArgumentValue;
        if (value.len == 0) return error.EmptyArgument;
        values[index] = try a.dupe(u8, value);
    }
    for (values[0..4]) |v| if (v == null) return error.MissingArgument;
    if ((values[4] == null) != (values[5] == null)) return error.MissingExpectedGainPair;
    if ((values[6] == null) != (values[7] == null) or (values[6] != null and values[4] == null)) return error.MissingExpectedMembershipPair;
    const expected_gain: ?i8 = if (values[5]) |v| try std.fmt.parseInt(i8, v, 10) else null;
    if (expected_gain) |gain| if (gain < -60 or gain > 0) return error.InvalidExpectedGain;
    const expected_counts = if (values[8]) |v| try parseTrackCounts(v) else null;
    return .{ .bundle_dir = values[0].?, .project_dir = values[1].?, .output_dir = values[2].?, .oracle_report = values[3].?, .expected_layer = values[4], .expected_gain_db = expected_gain, .expected_segment = values[6], .expected_sound = values[7], .expected_scene_track_counts = expected_counts };
}
fn parseTrackCounts(value: []const u8) ![4]usize {
    var counts: [4]usize = undefined;
    var parts = std.mem.splitScalar(u8, value, ',');
    for (&counts) |*count| {
        const part = parts.next() orelse return error.InvalidExpectedTrackCounts;
        if (part.len != 1 or part[0] < '1' or part[0] > '4') return error.InvalidExpectedTrackCounts;
        count.* = part[0] - '0';
    }
    if (parts.next() != null) return error.InvalidExpectedTrackCounts;
    return counts;
}
const Evidence = struct {
    schema: []const u8 = "bugu.sme.scene-project-oracle/v1",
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
    source_hashes_verified_against_author_project_provenance: bool = false,
    manifest_sha256: ?[64]u8 = null,
    project_sha256: ?[64]u8 = null,
    spec_sha256: ?[64]u8 = null,
    full_overlap_pcm_compared: bool = false,
    linear_ramp_model: []const u8 = "independent capture-before-update f32 accumulation; no production helper",
    native_codec_malloc_and_stack_included: bool = false,
    predicted_from_runtime_mixer: bool = false,
    waveform_fitted_alignment_or_gain: bool = false,
    expected_scene_track_counts: ?[4]usize = null,
    actual_scene_track_counts: ?[4]usize = null,
    expected_scene_track_counts_verified: bool = false,
    expected_layer: ?[]const u8 = null,
    expected_layer_gain_db: ?i8 = null,
    expected_layer_gain_verified: bool = false,
    expected_segment: ?[]const u8 = null,
    expected_sound: ?[]const u8 = null,
    expected_layer_membership_verified: bool = false,
    static_layer_gain_model: []const u8 = "independent f64 pow(10, authored_bank_db/20); bounded integer -60..0 dB",
    full_boundary_pcm_compared: bool = false,
};
fn verify(args: Arguments, evidence: *Evidence) !void {
    const manifest_bytes = try child(args.bundle_dir, "manifest.json", 64 * 1024);
    evidence.manifest_sha256 = hashHex(manifest_bytes);
    try numericTokens(manifest_bytes);
    const manifest_parsed = try std.json.parseFromSlice(Manifest, a, manifest_bytes, .{ .ignore_unknown_fields = false, .duplicate_field_behavior = .@"error" });
    defer manifest_parsed.deinit();
    const manifest = manifest_parsed.value;
    try require(same(manifest.bank.file, "bank.smebank") and same(manifest.script.file, "scene-script.json"));
    const bytes = try child(args.bundle_dir, "bank.smebank", max_bank_bytes);
    evidence.bank_sha256 = hashHex(bytes);
    try require(manifest.bank.bytes == bytes.len and same(manifest.bank.sha256, &evidence.bank_sha256.?));
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    if (args.expected_layer) |name| {
        evidence.expected_layer = name;
        evidence.expected_layer_gain_db = args.expected_gain_db;
        const layer = try findName(loaded.tables, loaded.tables.layers, name);
        try require(loaded.tables.layers[layer].gain_db == @as(f32, @floatFromInt(args.expected_gain_db.?)));
        evidence.expected_layer_gain_verified = true;
        if (args.expected_segment) |segment| {
            evidence.expected_segment = segment;
            evidence.expected_sound = args.expected_sound;
            const target = try findName(loaded.tables, loaded.tables.segments, segment);
            const sound = try findName(loaded.tables, loaded.tables.sounds, args.expected_sound.?);
            try require(loaded.tables.layers[layer].segment == target and loaded.tables.layers[layer].sound == sound);
            const range = loaded.tables.segments[target].layers;
            try require(layer >= range.first and layer - range.first < range.count);
            evidence.expected_layer_membership_verified = true;
        }
    }
    const project_bytes = try child(args.project_dir, "project.toml", 128 * 1024);
    evidence.project_sha256 = hashHex(project_bytes);
    try require(same(manifest.project_sha256, &evidence.project_sha256.?));
    const spec_bytes = try child(args.project_dir, "scene-author-v1.json", 64 * 1024);
    evidence.spec_sha256 = hashHex(spec_bytes);
    const spec_parsed = try std.json.parseFromSlice(Spec, a, spec_bytes, .{ .ignore_unknown_fields = false, .duplicate_field_behavior = .@"error" });
    defer spec_parsed.deinit();
    const spec = spec_parsed.value;
    try relative(spec.script);
    const graph = try expectBank(&loaded, manifest, spec);
    evidence.actual_scene_track_counts = graph.track_counts;
    if (args.expected_scene_track_counts) |counts| {
        evidence.expected_scene_track_counts = counts;
        try require(std.mem.eql(usize, &counts, &graph.track_counts));
        evidence.expected_scene_track_counts_verified = true;
    }
    const provenance_bytes = try child(args.project_dir, "source-provenance.json", 64 * 1024);
    try numericTokens(provenance_bytes);
    const provenance_parsed = try std.json.parseFromSlice(Provenance, a, provenance_bytes, .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .@"error" });
    defer provenance_parsed.deinit();
    const provenance = provenance_parsed.value;
    try require(same(provenance.schema, "bugu.sme.scene-project-provenance/v1") and !provenance.generated_audio and !provenance.compiled_bank and !provenance.runtime_executed);
    try require(same(provenance.author_project_sha256, &evidence.project_sha256.?) and same(provenance.spec_sha256, &evidence.spec_sha256.?));
    for (manifest.sources, 0..) |source, i| {
        for (manifest.sources[0..i]) |prior| {
            try require(source.sound_id != prior.sound_id);
            if (same(source.path, prior.path)) try require(source.bytes == prior.bytes and same(source.sha256, prior.sha256));
        }
    }
    var seen: [16]bool = @splat(false);
    for (provenance.sources) |source| {
        try relative(source.path);
        try require(std.mem.startsWith(u8, source.path, "audio/"));
        const index = try findName(loaded.tables, loaded.tables.sounds, source.sound);
        try require(index < 16 and !seen[index]);
        seen[index] = true;
        var matched: usize = 0;
        for (manifest.sources) |declared| if (declared.sound_id == loaded.tables.sounds[index].key.id) {
            try require(same(declared.path, source.path) and declared.bytes == source.bytes and same(declared.sha256, source.sha256));
            matched += 1;
        };
        try require(matched == 1);
        const sound = loaded.tables.sounds[index];
        const imported = loaded.tables.import_reports[sound.import_report];
        try require(same(source.sha256, &std.fmt.bytesToHex(imported.source_hash, .lower)));
        const original = try child(args.project_dir, source.path, 4 * 1024 * 1024);
        defer a.free(original);
        try require(original.len == source.bytes and same(source.sha256, &hashHex(original)));
        const pcm = try Pcm16.parse(original, 1);
        try require(pcm.frames == imported.source_frames and imported.source_frames == sound.frames and imported.bypass == 1 and imported.source_format == .wav_integer and imported.source_sample_rate == 48000 and imported.target_sample_rate == 48000);
    }
    evidence.source_hashes_verified_against_author_project_provenance = true;
    const report_bytes = try child(args.output_dir, "report.json", max_report_bytes);
    evidence.report_sha256 = hashHex(report_bytes);
    const parsed = try std.json.parseFromSlice(Report, a, report_bytes, .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .@"error" });
    defer parsed.deinit();
    const r = parsed.value;
    try require(same(r.bundle_manifest_sha256, &evidence.manifest_sha256.?));
    const copied_manifest = try child(args.output_dir, "bundle-manifest.json", 64 * 1024);
    try require(same(copied_manifest, manifest_bytes));
    try require(same(r.bank_sha256, &evidence.bank_sha256.?) and same(r.content_sha256, &std.fmt.bytesToHex(loaded.content_hash, .lower)));
    try require(same(r.platform_profile_sha256, &std.fmt.bytesToHex(loaded.tables.platforms[loaded.metadata.profile].profile_hash, .lower)));
    const script_bytes = try child(args.bundle_dir, "scene-script.json", 16 * 1024);
    evidence.script_sha256 = hashHex(script_bytes);
    try require(manifest.script.bytes == script_bytes.len and same(manifest.script.sha256, &evidence.script_sha256.?));
    try require(same(r.script_sha256, &evidence.script_sha256.?) and same(provenance.script_sha256, &evidence.script_sha256.?));
    const authored_script = try child(args.project_dir, spec.script, 16 * 1024);
    try require(same(authored_script, script_bytes));
    const copied_script = try child(args.output_dir, "script.json", 16 * 1024);
    try require(same(copied_script, script_bytes));
    const script = try std.json.parseFromSlice(Script, a, script_bytes, .{ .ignore_unknown_fields = false, .duplicate_field_behavior = .@"error" });
    defer script.deinit();
    const wav_bytes = try child(args.output_dir, "output.wav", max_wav_bytes);
    evidence.wav_sha256 = hashHex(wav_bytes);
    try require(same(r.output_sha256, &evidence.wav_sha256.?));
    const wav = try Pcm16.parse(wav_bytes, 2);
    var decoded = try Decoded.init(&loaded);
    defer decoded.deinit();
    evidence.metrics = try verifyPcm(&loaded, &graph, &decoded, r, script.value, wav);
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
    try std.Io.File.stdout().writeStreamingAll(io, "sme-scene-project-oracle: PASS\n");
}
