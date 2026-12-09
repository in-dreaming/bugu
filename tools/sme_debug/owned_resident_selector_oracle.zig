//! Independent resident selector PCM oracle. Source-only, not executed.
//! No runtime/provider/Worker imports; reads real compiled PCM and executed frontiers.
const std = @import("std");
const bank = @import("sme-bank");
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
fn require(ok: bool) !void { if (!ok) return error.ResidentSelectorOracleMismatch; }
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
const names = [_][]const u8{ "explore-harmony", "explore-percussion", "combat-harmony", "combat-percussion" };
const source_hashes = [_][]const u8{
    "ede2f4f9a85951f7d8515d3a034b18204425479756712b253c177995d3252272",
    "a1b477aff2fbf80769df5f4ee5c678e4a1de52724bcce77767715b0c39af91ec",
    "638c779b91c4af4f3f937a1a0ef26f0ec64fb2ec9e1a97ab4c6ebf57bd01a7b8",
    "0a10675d160adf04fcc94d3ac8b8be90c5c391a53ea0c99599147d46c45f81e2",
};
const segment_names = [_][]const u8{ "explore-loop", "combat-harmony-loop", "combat-percussion-loop" };
const Stage = struct { entry_frame: u64, compare_start_frame: u64, compare_end_frame: u64, segment_id: u64, asset_generation: u64, transport_epoch: u64 };
const ContextObservation = struct { frame: u64, transport_epoch: u64, committed_state: u64, committed_segment: u64 };
const Request = struct {
    request_id: u64, operation: []const u8, submitted_frame: u64, bank_context: u64, asset_generation: u64,
    accepted_count: usize, accepted_control_tick: ?u64, accepted_render_frame: ?u64,
    terminal: ?[]const u8, terminal_observed_frame: ?u64, effective_frame: ?u64, input_order: ?u64,
};
const Report = struct {
    schema: []const u8, result: []const u8, error_name: ?[]const u8, cleanup_error: ?[]const u8,
    selected_context: bool, bank_sha256: []const u8, content_sha256: []const u8, platform_profile_sha256: []const u8,
    rendered_frames: u64, sample_rate: u32, channels: u32, output_sha256: []const u8,
    same_bank: bool, same_session: bool, source_stage: Stage, target_stage: Stage, requests: []const Request,
    context_before: ContextObservation, context_after: ContextObservation,
    worker_joined: bool, session_closed: bool, shutdown_sample_leases: u64, shutdown_live_instances: u64,
};
fn expectBank(loaded: *const bank.MusicBank) !void {
    const t = loaded.tables;
    try require(loaded.metadata.generation == 204 and t.platforms.len == 1 and loaded.metadata.profile == 0);
    const p = t.platforms[0];
    try require(std.meta.eql(p.profile_hash, platformHash(p)));
    try require(p.key.id == 14721460969189961702 and p.key.name == 28);
    try require(same(&std.fmt.bytesToHex(p.profile_hash, .lower), "e820f315313b59a75f60620aa8d78237d60a01e44d6444f14b5fe71ca278b4d1"));
    try require(p.resident_limit_bytes == 16 * 1024 * 1024 and p.max_bank_bytes == max_bank_bytes and p.max_blob_bytes == 8 * 1024 * 1024);
    try require(t.states.len == 2 and t.segments.len == 3 and t.sounds.len == 4 and t.layers.len == 4 and t.buses.len == 1 and loaded.bus_graph == null);
    try require(t.buses[0].layout == .mono and t.buses[0].gain_db == 0);
    try require(t.contexts.len == 1 and t.logic.len == 2 and t.selectors.len == 2 and t.candidates.len == 3);
    try require(t.fill_steps.len == 0 and t.stinger_policies.len == 0 and t.parameters.len == 1 and t.curves.len == 0);
    try expectName(t, t.states[0].key, "explore");
    try expectName(t, t.states[1].key, "combat");
    try require(t.states[0].selector == 0 and t.states[1].selector == 1);
    try expectName(t, t.contexts[0].key, "combat-melodic");
    try require(t.contexts[0].kind == .boolean and t.contexts[0].initial_integer == 0);
    try require(t.selectors[0].kind == .fixed and t.selectors[1].kind == .condition);
    try require(t.selectors[0].candidates.first == 0 and t.selectors[0].candidates.count == 1 and t.selectors[1].candidates.first == 1 and t.selectors[1].candidates.count == 2);
    try require(t.candidates[0].segment == 0 and t.candidates[1].segment == 1 and t.candidates[2].segment == 2 and t.candidates[1].condition == 0 and t.candidates[2].condition == 1);
    try require(t.transitions.len == 1 and t.transition_paths.len == 2 and t.cues.len == 4 and t.fills.len == 1);
    const tr = t.transitions[0];
    try require(tr.from == 0 and tr.to == 1 and tr.selector == 1 and tr.fill == bank.schema.none and tr.fade_ticks == 0 and tr.overlap_frames == 0 and tr.sync == .next_bar);
    for (t.transition_paths, 0..) |path, i| try require(path.transition == 0 and path.source_exit == 1 and path.target_entry == i + 2 and path.fill == bank.schema.none and path.handoff == .hard_cut);
    try require(t.fills[0].steps.count == 0);
    try require(t.instructions.len == 5 and t.logic[0].instructions.first == 0 and t.logic[0].instructions.count == 2 and t.logic[1].instructions.first == 2 and t.logic[1].instructions.count == 3);
    const ops = [_]bank.schema.LogicOp{ .load_context, .return_bool, .load_context, .not_op, .return_bool };
    for (t.instructions, ops, 0..) |instruction, op, i| {
        try require(instruction.op == op);
        try require(instruction.reference == (if (i == 0 or i == 2) @as(u32, 0) else bank.schema.none));
    }
    for (t.cues, 0..) |cue, i| {
        try require(cue.segment == (if (i < 2) @as(u32, 0) else @as(u32, @intCast(i - 1))));
        try require(cue.tick == (if (i == 1) @as(u64, 3840) else 0) and cue.frame == (if (i == 1) @as(u64, 96000) else 0));
        try require(cue.kind == (if (i == 1) bank.schema.CueKind.exit else .entry));
    }
    try require(t.tempos.len == 1 and t.tempo_spans.len == 1);
    const tempo = t.tempos[0];
    try require(tempo.ppq == 960 and tempo.total_ticks == 15360 and tempo.total_frames == source_frames and tempo.spans.first == 0 and tempo.spans.count == 1);
    const span = t.tempo_spans[0];
    try require(span.start_tick == 0 and span.end_tick == 15360 and span.start_frame == 0 and span.end_frame == source_frames and span.start_milli_bpm == 120000 and span.end_milli_bpm == 120000 and span.curve == .constant and span.numerator == 4 and span.denominator == 4);


    for (t.segments, 0..) |s, i| {
        try expectName(t, s.key, segment_names[i]);
        try require(s.storage == .resident and s.frames == source_frames and s.loop_start == 0 and s.loop_end == source_frames);
        try require(s.layers.first == (if (i == 0) @as(u32, 0) else @as(u32, @intCast(i + 1))) and s.layers.count == (if (i == 0) @as(u32, 2) else 1));
    }
    for (t.sounds, 0..) |s, i| {
        try expectName(t, s.key, names[i]);
        try require(s.storage == .resident and s.layout == .mono and s.channels == 1 and s.channel_mask == 4 and s.sample_rate_hz == 48000 and s.frames == source_frames);
        try require(t.codecs[s.codec].kind == .pcm_f32le and s.blob_length == source_frames * 4);
        const bytes = t.blob[@intCast(s.blob_offset)..][0..@intCast(s.blob_length)];
        try require(same(&std.fmt.bytesToHex(s.audio_hash, .lower), &hashHex(bytes)));
        const imported = t.import_reports[s.import_report];
        try require(same(&std.fmt.bytesToHex(imported.source_hash, .lower), source_hashes[i]));
        try require(imported.bypass == 1 and imported.source_format == .wav_integer and imported.source_frames == source_frames and imported.target_frames == source_frames);
        try require(imported.source_sample_rate == 48000 and imported.target_sample_rate == 48000);
        for (0..i) |j| try require(!std.meta.eql(s.audio_hash, t.sounds[j].audio_hash));
    }
    for (t.layers, 0..) |l, i| try require(l.sound == i and l.segment == (if (i < 2) @as(u32, 0) else @as(u32, @intCast(i - 1))) and l.bus == 0 and l.source_start == 0 and l.gain_db == 0 and l.required == 1 and l.gain_curve == bank.schema.none);
}
fn sourceSample(loaded: *const bank.MusicBank, sound: usize, frame: usize) !f64 {
    const s = loaded.tables.sounds[sound];
    const bytes = loaded.tables.blob[@intCast(s.blob_offset)..][0..@intCast(s.blob_length)];
    const v: f32 = @bitCast(std.mem.readInt(u32, bytes[(frame % source_frames) * 4 ..][0..4], .little));
    try require(std.math.isFinite(v));
    return @as(f64, v);
}
const Metrics = struct { compared_samples: u64 = 0, mismatched_samples: u64 = 0, max_abs_error: f64 = 0, sum_squared_error: f64 = 0, excluded_boundary_frames: u64 = 0, source_frames_compared: u64 = 0, target_frames_compared: u64 = 0 };
fn verifyPcm(loaded: *const bank.MusicBank, r: Report, wav: Pcm16) !Metrics {
    try require(same(r.schema, "bugu.sme.owned-resident-selector-report/v1") and same(r.result, "passed") and r.error_name == null and r.cleanup_error == null);
    try require(r.sample_rate == 48000 and r.channels == 2 and r.rendered_frames == wav.frames and wav.frames <= max_frames);
    try require(r.same_bank and r.same_session and r.worker_joined and r.session_closed and r.shutdown_sample_leases == 0 and r.shutdown_live_instances == 0);
    try require(std.meta.eql(r.context_before, r.context_after));
    try require(r.requests.len == 4);
    const operations = [_][]const u8{ "start", "context", "state", "stop" };
    for (r.requests, 0..) |q, i| {
        try require(q.request_id > 0 and same(q.operation, operations[i]) and q.accepted_count == 1 and q.accepted_control_tick != null and q.accepted_render_frame != null and q.terminal != null and q.terminal_observed_frame != null);
        try require(q.bank_context > 0 and q.asset_generation > 0 and q.bank_context == r.requests[0].bank_context and q.asset_generation == r.requests[0].asset_generation);
        try require(q.submitted_frame <= q.accepted_render_frame.? and q.accepted_render_frame.? <= q.terminal_observed_frame.? and q.terminal_observed_frame.? <= wav.frames);
        if (i > 0) try require(q.request_id > r.requests[i - 1].request_id and q.submitted_frame >= r.requests[i - 1].terminal_observed_frame.?);
        if (i == 1) {
            try require(same(q.terminal.?, "control_applied") and q.effective_frame == null and q.input_order != null);
            try require(q.submitted_frame == r.context_before.frame and q.accepted_render_frame.? == q.submitted_frame and q.terminal_observed_frame.? == q.submitted_frame);
        } else try require(same(q.terminal.?, "executed") and q.effective_frame != null and q.accepted_render_frame.? <= q.effective_frame.? and q.terminal_observed_frame.? >= q.effective_frame.?);
    }
    const source = r.source_stage;
    const target = r.target_stage;
    try require(source.entry_frame == r.requests[0].effective_frame.? and target.entry_frame == r.requests[2].effective_frame.?);
    try require(source.segment_id == loaded.tables.segments[0].key.id and target.segment_id == loaded.tables.segments[if (r.selected_context) @as(usize, 1) else 2].key.id);
    try require(source.asset_generation == target.asset_generation and source.asset_generation == r.requests[0].asset_generation);
    try require(source.transport_epoch > 0 and target.transport_epoch > 0 and source.transport_epoch == r.context_before.transport_epoch and r.context_before.committed_segment == source.segment_id and r.context_before.committed_state == loaded.tables.states[0].key.id);
    try require(r.requests[1].submitted_frame - source.entry_frame >= 32768 and r.requests[1].submitted_frame - source.entry_frame <= 33023);
    try require(r.requests[2].submitted_frame - source.entry_frame >= 49152 and r.requests[2].submitted_frame - source.entry_frame <= 49407);
    // Authored first-bar exit, not a waveform-fitted entry.
    try require(target.entry_frame - source.entry_frame == 96000);
    try require(source.compare_end_frame == target.entry_frame - 256 and target.compare_end_frame == r.requests[3].submitted_frame);
    try require(target.compare_end_frame - target.entry_frame >= 72000 and target.compare_end_frame - target.entry_frame <= 72255);
    var m: Metrics = .{};
    for ([_]Stage{ source, target }, 0..) |s, stage| {
        try require(s.compare_start_frame == s.entry_frame + 1024 and s.compare_end_frame > s.compare_start_frame and s.compare_end_frame <= wav.frames);
        for (@intCast(s.compare_start_frame)..@intCast(s.compare_end_frame)) |frame| {
            const cursor: usize = @intCast(@as(u64, frame) - s.entry_frame);
            const expected = (if (stage == 0) (try sourceSample(loaded, 0, cursor)) + (try sourceSample(loaded, 1, cursor)) else try sourceSample(loaded, if (r.selected_context) 2 else 3, cursor)) * @sqrt(@as(f64, 0.5));
            for (0..2) |channel| {
                const delta = @abs(expected - wav.output(frame, channel));
                try require(std.math.isFinite(delta));
                m.max_abs_error = @max(m.max_abs_error, delta);
                m.sum_squared_error += delta * delta;
                m.compared_samples += 1;
                if (delta > pcm_tolerance) m.mismatched_samples += 1;
            }
            if (stage == 0) m.source_frames_compared += 1 else m.target_frames_compared += 1;
        }
    }
    m.excluded_boundary_frames = wav.frames - m.source_frames_compared - m.target_frames_compared;
    try require(m.source_frames_compared > 90000 and m.target_frames_compared > 70000 and m.mismatched_samples == 0);
    return m;
}
const Arguments = struct { bank_path: []const u8, output_dir: []const u8, oracle_report: []const u8, selected_context: bool };
fn arguments(init: std.process.Init) !Arguments {
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer it.deinit();
    _ = it.next();
    var values: [4]?[]const u8 = @splat(null);
    const flags = [_][]const u8{ "--bank", "--context", "--output-dir", "--oracle-report" };
    while (it.next()) |flag| {
        const index = for (flags, 0..) |name, i| { if (same(flag, name)) break i; } else return error.UnexpectedArgument;
        if (values[index] != null) return error.DuplicateArgument;
        const value = it.next() orelse return error.MissingArgumentValue;
        if (value.len == 0) return error.EmptyArgument;
        values[index] = try a.dupe(u8, value);
    }
    for (values) |v| if (v == null) return error.MissingArgument;
    const selected = if (same(values[1].?, "true")) true else if (same(values[1].?, "false")) false else return error.InvalidContextArgument;
    return .{ .bank_path = values[0].?, .selected_context = selected, .output_dir = values[2].?, .oracle_report = values[3].? };
}
const Evidence = struct {
    schema: []const u8 = "bugu.sme.owned-resident-selector-oracle/v1", result: []const u8 = "failed", error_name: ?[]const u8 = null,
    selected_context: bool = false, bank_sha256: ?[64]u8 = null, report_sha256: ?[64]u8 = null, wav_sha256: ?[64]u8 = null,
    metrics: ?Metrics = null, pcm_abs_tolerance: f64 = pcm_tolerance,
    requested_allocator_capacity_bytes: usize = allocator_bytes, requested_allocator_consumed_bytes: usize = 0,
    source_is_original_lantern_selected_instrumentation: bool = true,
    predicted_from_runtime_mixer: bool = false, waveform_fitted_alignment_or_gain: bool = false, full_boundary_pcm_compared: bool = false,
};
fn verify(args: Arguments, evidence: *Evidence) !void {
    evidence.selected_context = args.selected_context;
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
    try require(r.selected_context == args.selected_context);
    try require(same(r.bank_sha256, &evidence.bank_sha256.?) and same(r.content_sha256, &std.fmt.bytesToHex(loaded.content_hash, .lower)));
    try require(same(r.platform_profile_sha256, &std.fmt.bytesToHex(loaded.tables.platforms[0].profile_hash, .lower)));
    const wav_bytes = try child(args.output_dir, "output.wav", max_wav_bytes);
    evidence.wav_sha256 = hashHex(wav_bytes);
    try require(same(r.output_sha256, &evidence.wav_sha256.?));
    const wav = try Pcm16.parse(wav_bytes, 2);
    evidence.metrics = try verifyPcm(&loaded, r, wav);
}
pub fn main(init: std.process.Init) !void {
    io = init.io;
    const backing = try init.gpa.alloc(u8, allocator_bytes);
    defer init.gpa.free(backing);
    var fixed = std.heap.FixedBufferAllocator.init(backing);
    a = fixed.allocator();
    const args = try arguments(init);
    var evidence: Evidence = .{};
    verify(args, &evidence) catch |err| { evidence.error_name = @errorName(err); };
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
    if (evidence.error_name != null) return error.ResidentSelectorOracleFailed;
    try std.Io.File.stdout().writeStreamingAll(io, "sme-owned-resident-selector-oracle: PASS\n");
}
