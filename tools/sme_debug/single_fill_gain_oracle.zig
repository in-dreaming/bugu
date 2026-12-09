//! Offline artifact oracle for the public single-fill/gain game-host demo.
//! Reads its real compiled bank, report and float WAV. The only audio primitive
//! reused is the Opus codec adapter, run continuously from the original Ogg
//! header; no Worker windows, Runtime, Matrix, Mixer or layer-program helper is
//! used to predict samples. This reference never supplies PCM to the demo.
const std = @import("std");
const bank = @import("sme-bank");
const opus = @import("sme-opus");
const t = std.testing;
var a: std.mem.Allocator = undefined;
var io: std.Io = undefined;
const bank_path = "zig-out/sme-single-fill-gain-v1.smebank";
const artifact_root = "zig-out/sme-single-fill-gain-v1-run-typed/";
const source_frames: usize = 384_000;
const ramp_frames: usize = 256;
const half_power: f32 = 0.70710678118654752440;
// Continuous decoding and independently restarted/prerolled streaming windows
// can differ slightly in broader codec tests. Retain that diagnostic threshold,
// but this frozen slice additionally requires equal f32 bits for every sample.
// Its streams start at zero, advance continuously and use dyadic gain ramps.
// No NaN is admitted and signed zero is never normalized by the oracle.
const pcm_tolerance: f32 = 0.00002;
const stem_names = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
const segment_names = [_][]const u8{ "explore-loop", "rolling-tension-fill", "dialogue-loop" };
const layer_prefixes = [_][]const u8{ "explore", "rolling-tension-fill", "dialogue" };
const sound_prefixes = [_][]const u8{ "explore", "tension", "dialogue" };
// Frozen hashes of the original foundation WAV files, independently pinned
// here rather than copied from this run's report or bank.
const original_source_hashes = [3][4][]const u8{
    .{
        "ede2f4f9a85951f7d8515d3a034b18204425479756712b253c177995d3252272",
        "3c88f75469ef251dba8d3c28440f208fc3724c66a2dfe32e00974c04c08c32af",
        "d3214c12e595629a583a1e42d48997a7c4b6fbc61dc40f71a83125b95d4b0545",
        "a1b477aff2fbf80769df5f4ee5c678e4a1de52724bcce77767715b0c39af91ec",
    },
    .{
        "cba19e54f4fa8dac970c4491b16b7a3217f8fce333081ff09acba1f53db989e0",
        "67308dc315b44c56abf558eb20ed452e319ae19a6ddc3de19035e8cd6f3ec65f",
        "17aeed15e6cfeb2c9dc9f6310a7db5f34ff5050764b1fc285d660ddc95ca81d1",
        "90bcf85cdbd5ce37764d94d162b0addc1c8085f54456aef41376314cd18d7737",
    },
    .{
        "a2547eec72cec9cec77b4126548d5f61c4f4fbe179438621f40158642a259d4e",
        "4426c434f52e298bbf812749b572c50d4d00843737783f24cb51bdd8051c88e2",
        "1d9a0e0ea3ae641d8b14106df2fe7bb630f0ff462e1bb3076039dd86f96bb102",
        "c2fbe465fcca634334e9cc4b3af76d2269e354b42b1690899ae2c6337724142a",
    },
};

fn readArtifact(comptime name: []const u8, limit: usize) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, artifact_root ++ name, a, .limited(limit));
}

fn hashHex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn expectName(tables: bank.schema.Tables, key: bank.schema.Named, expected: []const u8) !void {
    try t.expectEqualStrings(expected, try bank.string(tables, key.name));
}

fn expectSourceBank(loaded: *const bank.MusicBank) !void {
    const tables = loaded.tables;
    try t.expectEqual(@as(u64, 20), loaded.metadata.generation);
    try t.expectEqual(@as(usize, 3), tables.segments.len);
    try t.expectEqual(@as(usize, 12), tables.layers.len);
    try t.expectEqual(@as(usize, 6), tables.cues.len);
    try t.expectEqual(@as(usize, 1), tables.fills.len);
    try t.expectEqual(@as(usize, 1), tables.fill_steps.len);
    try t.expectEqual(@as(usize, 1), tables.transitions.len);
    try t.expectEqual(@as(usize, 2), tables.transition_paths.len);
    try t.expectEqual(@as(usize, 1), tables.parameters.len);
    try t.expectEqual(@as(usize, 1), tables.curves.len);
    try t.expectEqual(@as(usize, 2), tables.curve_points.len);
    try t.expectEqual(@as(usize, 1), tables.buses.len);
    try t.expect(loaded.bus_graph == null);
    try t.expectEqual(bank.schema.Layout.mono, tables.buses[0].layout);
    try t.expectEqual(@as(f32, 0), tables.buses[0].gain_db);
    try expectName(tables, tables.parameters[0].key, "scene-gain");
    try t.expectEqual(@as(f32, 0), tables.parameters[0].minimum);
    try t.expectEqual(@as(f32, 1), tables.parameters[0].maximum);
    try t.expectEqual(@as(f32, 1), tables.parameters[0].initial);
    try t.expectEqual(@as(u32, 0), tables.parameters[0].attack_frames);
    try t.expectEqual(@as(u32, 0), tables.parameters[0].release_frames);
    try expectName(tables, tables.curves[0].key, "scene-gain-linear");
    try t.expectEqualDeep(bank.schema.Range{ .first = 0, .count = 2 }, tables.curves[0].points);
    try t.expectEqualDeep(bank.schema.CurvePoint{ .position = 0, .value = 0 }, tables.curve_points[0]);
    try t.expectEqualDeep(bank.schema.CurvePoint{ .position = 1, .value = 1 }, tables.curve_points[1]);
    for (tables.segments, 0..) |segment, scene| {
        try expectName(tables, segment.key, segment_names[scene]);
        try t.expectEqual(bank.schema.Storage.streaming, segment.storage);
        try t.expectEqual(@as(u64, source_frames), segment.frames);
        try t.expectEqual(@as(u64, 0), segment.loop_start);
        try t.expectEqual(@as(u64, source_frames), segment.loop_end);
        try t.expectEqual(@as(u32, @intCast(scene * 4)), segment.layers.first);
        try t.expectEqual(@as(u32, 4), segment.layers.count);
        try t.expectEqual(@as(u32, @intCast(scene * 2)), segment.cues.first);
        try t.expectEqual(@as(u32, 2), segment.cues.count);
        for (0..4) |stem| {
            const layer = tables.layers[segment.layers.first + stem];
            const sound = tables.sounds[layer.sound];
            var name_buffer: [96]u8 = undefined;
            try expectName(tables, layer.key, try std.fmt.bufPrint(&name_buffer, "{s}-{s}-layer", .{ layer_prefixes[scene], stem_names[stem] }));
            try expectName(tables, sound.key, try std.fmt.bufPrint(&name_buffer, "{s}-{s}", .{ sound_prefixes[scene], stem_names[stem] }));
            try t.expectEqual(@as(u32, @intCast(scene)), layer.segment);
            try t.expectEqual(@as(u32, 0), layer.bus);
            try t.expectEqual(@as(f32, 0), layer.gain_db);
            try t.expectEqual(@as(u32, 0), layer.gain_curve);
            try t.expectEqual(@as(u64, 0), layer.source_start);
            try t.expectEqual(@as(u8, 1), layer.required);
            try t.expectEqual(bank.schema.Storage.streaming, sound.storage);
            try t.expectEqual(bank.schema.CodecKind.ogg_opus, tables.codecs[sound.codec].kind);
            try t.expectEqual(bank.schema.Layout.mono, sound.layout);
            try t.expectEqual(@as(u16, 1), sound.channels);
            try t.expectEqual(@as(u32, 4), sound.channel_mask);
            try t.expectEqual(@as(u32, 48_000), sound.sample_rate_hz);
            try t.expectEqual(@as(u64, source_frames), sound.frames);
            const imported = tables.import_reports[sound.import_report];
            try t.expectEqualStrings(original_source_hashes[scene][stem], &std.fmt.bytesToHex(imported.source_hash, .lower));
            try t.expectEqual(@as(u64, source_frames), imported.source_frames);
            try t.expectEqual(@as(u64, source_frames), imported.target_frames);
            try t.expectEqual(@as(u32, 48_000), imported.source_sample_rate);
            try t.expectEqual(@as(u32, 48_000), imported.target_sample_rate);
            try t.expectEqual(@as(u8, 1), imported.loop_present);
            try t.expectEqual(@as(u64, 0), imported.source_loop_start);
            try t.expectEqual(@as(u64, source_frames), imported.source_loop_end);
            for (0..stem) |previous| {
                const other = tables.sounds[tables.layers[segment.layers.first + previous].sound];
                try t.expect(other.key.id != sound.key.id);
                try t.expect(!std.mem.eql(u8, &other.audio_hash, &sound.audio_hash));
            }
        }
        const entry = tables.cues[segment.cues.first];
        const exit = tables.cues[segment.cues.first + 1];
        try t.expectEqual(@as(u32, @intCast(scene)), entry.segment);
        try t.expectEqual(@as(u32, @intCast(scene)), exit.segment);
        try t.expectEqual(@as(u64, 0), entry.tick);
        try t.expectEqual(@as(u64, 0), entry.frame);
        try t.expectEqual(@as(u64, 15_360), exit.tick);
        try t.expectEqual(@as(u64, source_frames), exit.frame);
        try t.expectEqual(if (scene == 1) bank.schema.CueKind.fill_entry else .entry, entry.kind);
        try t.expectEqual(if (scene == 1) bank.schema.CueKind.fill_exit else .exit, exit.kind);
    }
    try t.expectEqualDeep(bank.schema.Range{ .first = 0, .count = 1 }, tables.fills[0].steps);
    try t.expectEqual(@as(u32, 1), tables.fill_steps[0].segment);
    try t.expectEqual(@as(u32, 2), tables.fill_steps[0].entry);
    try t.expectEqual(@as(u32, 3), tables.fill_steps[0].exit);
    try t.expectEqual(@as(u32, 0), tables.fill_steps[0].overlap_frames);
    try t.expectEqual(bank.schema.Sync.authored_exit_cue, tables.transitions[0].sync);
    try t.expectEqual(@as(u32, 0), tables.transitions[0].fill);
    for (tables.transition_paths) |path| try t.expectEqual(bank.schema.Handoff.hard_cut, path.handoff);
}

fn decodeOriginal(loaded: *const bank.MusicBank, scene: usize, stem: usize) ![]f32 {
    const tables = loaded.tables;
    const sound = tables.sounds[tables.layers[tables.segments[scene].layers.first + stem].sound];
    const encoded = tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
    try t.expectEqualStrings(&std.fmt.bytesToHex(sound.audio_hash, .lower), &hashHex(encoded));
    var scan = try opus.inspect(a, encoded);
    defer scan.deinit();
    try t.expectEqual(@as(u8, 1), scan.info.channels);
    try t.expectEqual(@as(u64, source_frames), scan.info.audible_frames);
    var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    const result = try a.alloc(f32, source_frames);
    errdefer a.free(result);
    // Deliberately not the host's 256-frame quantum or the Worker's windows.
    var offset: usize = 0;
    while (offset < result.len) {
        const count = @min(@as(usize, 137), result.len - offset);
        const decoded = try decoder.decode(result[offset..][0..count]);
        try t.expectEqual(count, decoded.frames);
        offset += count;
        try t.expectEqual(offset == result.len, decoded.eos);
    }
    try decoder.validatePayloadToEnd();
    var energy: f64 = 0;
    for (result) |sample| {
        try t.expect(std.math.isFinite(sample));
        energy += @as(f64, sample) * sample;
    }
    try t.expect(energy > 0.01);
    return result;
}

const FloatWav = struct {
    payload: []const u8,
    frames: usize,
    fn parse(bytes: []const u8) !FloatWav {
        if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.InvalidFloatWav;
        try t.expectEqual(bytes.len - 8, std.mem.readInt(u32, bytes[4..8], .little));
        var format_seen = false;
        var payload: ?[]const u8 = null;
        var cursor: usize = 12;
        while (cursor < bytes.len) {
            if (bytes.len - cursor < 8) return error.InvalidFloatWav;
            const length: usize = std.mem.readInt(u32, bytes[cursor + 4 ..][0..4], .little);
            const begin = cursor + 8;
            if (length > bytes.len - begin) return error.InvalidFloatWav;
            const chunk = bytes[begin..][0..length];
            if (std.mem.eql(u8, bytes[cursor..][0..4], "fmt ")) {
                if (format_seen or chunk.len < 16) return error.InvalidFloatWav;
                format_seen = true;
                try t.expectEqual(@as(u16, 3), std.mem.readInt(u16, chunk[0..2], .little));
                try t.expectEqual(@as(u16, 2), std.mem.readInt(u16, chunk[2..4], .little));
                try t.expectEqual(@as(u32, 48_000), std.mem.readInt(u32, chunk[4..8], .little));
                try t.expectEqual(@as(u32, 384_000), std.mem.readInt(u32, chunk[8..12], .little));
                try t.expectEqual(@as(u16, 8), std.mem.readInt(u16, chunk[12..14], .little));
                try t.expectEqual(@as(u16, 32), std.mem.readInt(u16, chunk[14..16], .little));
            } else if (std.mem.eql(u8, bytes[cursor..][0..4], "data")) {
                if (payload != null or length % 8 != 0) return error.InvalidFloatWav;
                payload = chunk;
            }
            cursor = begin + length + (length & 1);
        }
        if (!format_seen or payload == null or cursor != bytes.len) return error.InvalidFloatWav;
        return .{ .payload = payload.?, .frames = payload.?.len / 8 };
    }
    fn sample(self: FloatWav, frame: usize, channel: usize) f32 {
        return @bitCast(std.mem.readInt(u32, self.payload[(frame * 2 + channel) * 4 ..][0..4], .little));
    }
};

// Deliberately restated report wire structures. Importing the host would make
// a changed host expectation silently change its own reference validator.
const Ticket = struct {
    context: u64,
    request_id: u64,
    bank: struct { context: u64, handle: struct { index: u32, generation: u32 }, asset_generation: u64 },
};
const Phase = struct {
    context: u64,
    asset_generation: u64,
    transport_epoch: u64,
    plan_id: u64,
    plan_epoch: u64,
    phase_id: u64,
    outcome: []const u8,
    effective_frame: u64,
};
const Request = struct {
    label: []const u8,
    ticket: Ticket,
    submitted_frame: u64,
    parameter_value: ?f32,
    accepted_count: u32,
    terminal_count: u32,
    accepted_control_tick: ?u64,
    accepted_render_frame: ?u64,
    terminal: ?[]const u8,
    failure: ?[]const u8,
    phase: ?Phase,
    terminal_collected_frame: ?u64,
};
const Stage = struct { name: []const u8, segment: u64, effective_frame: u64, observed_frame: u64, committed_state: u64, transition_pending: bool };
const Schedule = struct {
    kind: []const u8,
    context: u64,
    request_id: u64,
    command_id: u64,
    plan_id: u64,
    phase_id: u64,
    plan_epoch: u64,
    transport_epoch: u64,
    asset_generation: u64,
    planned_frame: u64,
    executed_frame: u64,
    effective_frame: u64,
    target_segment: u64,
    result: []const u8,
    reason: []const u8,
};
const Drain = struct {
    active_music_groups: u32,
    retired_music_groups: u32,
    pending_plans: u32,
    prepared_stream_windows: u32,
    layer_controller_lifetimes: u32,
    queued_requests: u32,
    in_flight_requests: u32,
};
const LayerAutomation = struct {
    version: u16,
    operation: []const u8,
    context: u64,
    group: u64,
    stable_layer_id: u64,
    ordinal: u16,
    program_generation: u64,
    content_hash: [32]u8,
    profile_hash: [32]u8,
    command_id: u64,
    plan_id: u64,
    plan_epoch: u64,
    phase_id: u64,
    transport_epoch: u64,
    asset_generation: u64,
    binding_revision: u64,
    planned_frame: u64,
    actual_frame: u64,
    source_start_cursor: u64,
    source_start_loop_epoch: u64,
    elapsed_source_frames: u64,
    source_endpoint: u64,
    duration_domain: u8,
    duration_numerator: u64,
    duration_denominator: u64,
    endpoint_rounding: u8,
    gain_bits: u32,
    final_gain_bits: u32,
    terminal_reason: u8,
    release_frontier: u64,
    audible: bool,
};
const Report = struct {
    schema: []const u8,
    result: []const u8,
    error_name: ?[]const u8,
    cleanup_error: ?[]const u8,
    load_failure: ?[]const u8,
    bank_sha256: []const u8,
    bank_bytes: usize,
    bank_content_sha256: ?[]const u8,
    sample_rate: u32,
    quantum_frames: u32,
    channels: u16,
    seed: u64,
    fill_mode: []const u8,
    streaming_reservation: []const u8,
    gain_sampling: []const u8,
    gain_bindings: u32,
    gain_ramp_frames: u32,
    original_source_cue_frames: u64,
    fill_frames: u64,
    target_observed_frames: u64,
    ring_capacity_frames: u32,
    ring_high_watermark_frames: u32,
    requests: []const Request,
    phases: []const Phase,
    stages: []const Stage,
    schedule: []const Schedule,
    layer_automation: []const LayerAutomation,
    transition_ticket_preserved_in_source_and_fill: bool,
    output: []const u8,
    output_format: []const u8,
    output_frames: u64,
    output_sha256: ?[]const u8,
    sfx_submitted_frame: ?u64,
    sfx_stop_submitted_frame: ?u64,
    sfx_stop_fade_frames: u32,
    sfx_samples: [8]f32,
    sfx_gain: f32,
    sfx_pan: f32,
    sfx_lowpass_hz: f32,
    sfx_only_start_frame: ?u64,
    sfx_only_end_frame: ?u64,
    sfx_active_voices_after_music_stop: usize,
    sfx_sample_references_after_shutdown: u32,
    sfx_destroyable: bool,
    duration_sized_pcm_memory: bool,
    host_pcm_buffer_bytes: usize,
    provider_file_reads: u64,
    provider_wrong_role_calls: u64,
    provider_opened: u64,
    provider_closed: u64,
    provider_live_after_shutdown: u64,
    provider_binds: u64,
    provider_unbound: u64,
    trace_inputs_dropped: u64,
    trace_schedule_dropped: u64,
    stream_fault_count: u64,
    stopped_music_drain: ?Drain,
    final_drain: ?Drain,
    shutdown_sample_leases: ?u64,
    shutdown_live_instances: ?u64,
    runtime_destroyed: bool,
    provider_destroyed: bool,
};
const sfx_samples = [8]f32{ 0.08, 0.12, 0.08, 0, -0.08, -0.12, -0.08, 0 };
const Timeline = struct {
    source: u64,
    fill: u64,
    target: u64,
    gains: [3]u64,
    stop: u64,
    sfx_start: u64,
    sfx_stop: u64,
    sfx_only_start: u64,
    sfx_only_end: u64,
};

fn samePhase(left: Phase, right: Phase) bool {
    return left.context == right.context and left.asset_generation == right.asset_generation and
        left.transport_epoch == right.transport_epoch and left.plan_id == right.plan_id and
        left.plan_epoch == right.plan_epoch and left.phase_id == right.phase_id;
}
fn schedulePhase(event: Schedule, phase: Phase) bool {
    return event.context == phase.context and event.asset_generation == phase.asset_generation and
        event.transport_epoch == phase.transport_epoch and event.plan_id == phase.plan_id and
        event.plan_epoch == phase.plan_epoch and event.phase_id == phase.phase_id;
}
fn expectDrained(drain: Drain) !void {
    inline for (std.meta.fields(Drain)) |field| try t.expectEqual(@as(u32, 0), @field(drain, field.name));
}

fn expectLayerAutomation(report: Report, loaded: *const bank.MusicBank, source: u64) !void {
    // Four tracks each have one genuine Render install and one completion.
    // M2's request terminal proves installation, not completed automation.
    try t.expectEqual(@as(usize, 24), report.layer_automation.len);
    var observed: [3][4][2]?LayerAutomation = @splat(@splat(@splat(null)));
    for (report.layer_automation) |event| {
        const operation: usize = if (std.mem.eql(u8, event.operation, "install")) 0 else if (std.mem.eql(u8, event.operation, "terminal")) 1 else return error.UnexpectedLayerAutomationOperation;
        const scene = for (report.requests[2..5], 0..) |request, index| {
            const phase = request.phase.?;
            if (event.context == phase.context and event.asset_generation == phase.asset_generation and event.transport_epoch == phase.transport_epoch and event.plan_id == phase.plan_id and event.plan_epoch == phase.plan_epoch and event.phase_id == phase.phase_id) break index;
        } else return error.UnexpectedLayerAutomationIdentity;
        const phase = report.requests[scene + 2].phase.?;
        if (event.ordinal >= 4) return error.UnexpectedLayerOrdinal;
        const ordinal: usize = event.ordinal;
        if (observed[scene][ordinal][operation] != null) return error.DuplicateLayerAutomation;
        observed[scene][ordinal][operation] = event;
        try t.expectEqual(@as(u16, 1), event.version);
        try t.expect(event.group > 0 and event.program_generation > 0 and event.command_id > 0 and event.binding_revision > 0);
        try t.expect(!std.mem.allEqual(u8, &event.content_hash, 0) and !std.mem.allEqual(u8, &event.profile_hash, 0));
        try t.expectEqual(loaded.tables.layers[scene * 4 + ordinal].key.id, event.stable_layer_id);
        try t.expectEqual(phase.effective_frame, event.planned_frame);
        try t.expectEqual(phase.effective_frame + operation * ramp_frames, event.actual_frame);
        try t.expectEqual(phase.effective_frame - (source + scene * source_frames), event.source_start_cursor);
        try t.expectEqual(@as(u64, 0), event.source_start_loop_epoch);
        try t.expectEqual(@as(u64, operation * ramp_frames), event.elapsed_source_frames);
        try t.expectEqual(@as(u64, ramp_frames), event.source_endpoint);
        try t.expectEqual(@as(u8, 0), event.duration_domain);
        try t.expectEqual(@as(u64, ramp_frames), event.duration_numerator);
        try t.expectEqual(@as(u64, 1), event.duration_denominator);
        try t.expectEqual(@as(u8, 0), event.endpoint_rounding);
        const target: f32 = ([_]f32{ 0.5, 0.25, 0.75 })[scene];
        try t.expectEqual(@as(u32, @bitCast(target)), event.final_gain_bits);
        try t.expectEqual(@as(u32, @bitCast(if (operation == 0) @as(f32, 1) else target)), event.gain_bits);
        try t.expectEqual(@as(u8, 0), event.terminal_reason);
        try t.expectEqual(event.actual_frame + operation, event.release_frontier);
        try t.expectEqual(operation == 1, event.audible);
    }
    for (0..3) |scene| for (0..4) |stem| {
        const install = observed[scene][stem][0] orelse return error.MissingLayerInstall;
        const terminal = observed[scene][stem][1] orelse return error.MissingLayerCompletion;
        try t.expectEqual(install.program_generation, terminal.program_generation);
        try t.expectEqual(install.group, terminal.group);
        try t.expectEqual(install.command_id, terminal.command_id);
        try t.expectEqualSlices(u8, &install.content_hash, &terminal.content_hash);
        try t.expectEqualSlices(u8, &install.profile_hash, &terminal.profile_hash);
        if (stem > 0) {
            const first = observed[scene][0][0].?;
            try t.expectEqual(first.group, install.group);
            try t.expectEqual(first.program_generation, install.program_generation);
            try t.expectEqualSlices(u8, &first.content_hash, &install.content_hash);
        }
    };
}

fn expectReport(report: Report, loaded: *const bank.MusicBank, bank_bytes: []const u8, wav_bytes: []const u8, wav: FloatWav) !Timeline {
    try t.expectEqualStrings("bugu.sme.single-fill-gain-demo/v1", report.schema);
    try t.expectEqualStrings("verified_public_host", report.result);
    try t.expect(report.error_name == null and report.cleanup_error == null and report.load_failure == null);
    try t.expectEqual(bank_bytes.len, report.bank_bytes);
    try t.expectEqualStrings(&hashHex(bank_bytes), report.bank_sha256);
    try t.expectEqualStrings(&std.fmt.bytesToHex(loaded.content_hash, .lower), report.bank_content_sha256 orelse return error.MissingContentHash);
    try t.expectEqualStrings(&hashHex(wav_bytes), report.output_sha256 orelse return error.MissingOutputHash);
    try t.expectEqualStrings("output.wav", report.output);
    try t.expectEqualStrings("ieee_float32_le_stereo_wav", report.output_format);
    try t.expectEqual(@as(u64, wav.frames), report.output_frames);
    try t.expectEqual(@as(u32, 48_000), report.sample_rate);
    try t.expectEqual(@as(u32, 64), report.quantum_frames);
    try t.expectEqual(@as(u16, 2), report.channels);
    try t.expectEqual(@as(u64, 20), report.seed);
    try t.expectEqualStrings("rolling_high_watermark", report.fill_mode);
    try t.expectEqualStrings("release_profile", report.streaming_reservation);
    try t.expectEqualStrings("accepted_only", report.gain_sampling);
    try t.expectEqual(@as(u32, 12), report.gain_bindings);
    try t.expectEqual(@as(u32, ramp_frames), report.gain_ramp_frames);
    try t.expectEqual(@as(u64, source_frames), report.original_source_cue_frames);
    try t.expectEqual(@as(u64, source_frames), report.fill_frames);
    try t.expectEqual(@as(u64, 16_384), report.target_observed_frames);
    try t.expectEqual(@as(u32, 8192), report.ring_capacity_frames);
    try t.expectEqual(@as(u32, 6144), report.ring_high_watermark_frames);
    try t.expect(source_frames > report.ring_capacity_frames * 40);
    try t.expect(report.transition_ticket_preserved_in_source_and_fill);
    try t.expect(!report.duration_sized_pcm_memory);
    try t.expectEqual(@as(usize, 64 * 2 * 4), report.host_pcm_buffer_bytes);
    try t.expect(report.provider_file_reads > 0 and report.provider_opened > 0);
    try t.expectEqual(@as(u64, 0), report.provider_wrong_role_calls);
    try t.expectEqual(@as(u64, 0), report.provider_live_after_shutdown);
    try t.expectEqual(report.provider_opened, report.provider_closed);
    try t.expectEqual(report.provider_binds, report.provider_unbound);
    try t.expectEqual(@as(u64, 0), report.trace_inputs_dropped);
    try t.expectEqual(@as(u64, 0), report.trace_schedule_dropped);
    try t.expectEqual(@as(u64, 0), report.stream_fault_count);
    try expectDrained(report.stopped_music_drain orelse return error.MissingMusicDrain);
    try expectDrained(report.final_drain orelse return error.MissingFinalDrain);
    try t.expectEqual(@as(u64, 0), report.shutdown_sample_leases orelse return error.MissingShutdown);
    try t.expectEqual(@as(u64, 0), report.shutdown_live_instances orelse return error.MissingShutdown);
    try t.expect(report.runtime_destroyed and report.provider_destroyed and report.sfx_destroyable);
    try t.expectEqual(@as(u32, 0), report.sfx_sample_references_after_shutdown);
    try t.expectEqual(@as(usize, 1), report.sfx_active_voices_after_music_stop);
    try t.expectEqual(@as(u32, 64), report.sfx_stop_fade_frames);
    try t.expectEqualSlices(f32, &sfx_samples, &report.sfx_samples);
    try t.expectEqual(@as(f32, 1), report.sfx_gain);
    try t.expectEqual(@as(f32, -1), report.sfx_pan);
    try t.expectEqual(@as(f32, 24_000), report.sfx_lowpass_hz);

    const labels = [_][]const u8{ "start-source", "transition-to-dialogue", "source-gain", "fill-gain", "target-gain", "stop-music" };
    try t.expectEqual(labels.len, report.requests.len);
    for (report.requests, labels, 0..) |request, label, index| {
        try t.expectEqualStrings(label, request.label);
        try t.expectEqual(@as(u64, index + 1), request.ticket.request_id);
        try t.expect(request.ticket.context != 0 and request.ticket.bank.handle.generation != 0);
        try t.expectEqual(request.ticket.context, request.ticket.bank.context);
        try t.expectEqualDeep(report.requests[0].ticket.bank, request.ticket.bank);
        try t.expectEqual(@as(u64, 20), request.ticket.bank.asset_generation);
        try t.expectEqual(@as(u32, 1), request.accepted_count);
        try t.expectEqual(@as(u32, 1), request.terminal_count);
        try t.expect(request.accepted_control_tick != null and request.accepted_control_tick.? > 0);
        try t.expectEqual(request.submitted_frame, request.accepted_render_frame orelse return error.MissingAcceptance);
        try t.expectEqualStrings("executed", request.terminal orelse return error.MissingTerminal);
        try t.expect(request.failure == null);
        const phase = request.phase orelse return error.MissingPhase;
        try t.expectEqual(request.ticket.context, phase.context);
        try t.expectEqual(@as(u64, 20), phase.asset_generation);
        try t.expect(phase.transport_epoch > 0 and phase.plan_id > 0 and phase.plan_epoch > 0 and phase.phase_id > 0);
        try t.expectEqualStrings("executed", phase.outcome);
        const collected = request.terminal_collected_frame orelse return error.MissingCollection;
        try t.expect(collected > phase.effective_frame and collected <= phase.effective_frame + 64);
        var phase_matches: usize = 0;
        for (report.phases) |observed| if (samePhase(observed, phase)) {
            phase_matches += 1;
            try t.expectEqual(phase.effective_frame, observed.effective_frame);
        };
        // M2 installation phases are delivered in their request terminal;
        // pollPhaseReceiptV1 contains only the four ordinary route phases.
        try t.expectEqual(if (index >= 2 and index <= 4) @as(usize, 0) else 1, phase_matches);
        if (index >= 2 and index <= 4) {
            try t.expectEqual(([_]f32{ 0.5, 0.25, 0.75 })[index - 2], request.parameter_value orelse return error.MissingParameterValue);
            // Current scheduler's fixed 64-frame lead plus 64-frame race budget.
            // The oracle does not use the receipt to pick an arbitrary ramp time.
            try t.expectEqual(request.submitted_frame + 128, phase.effective_frame);
        } else try t.expect(request.parameter_value == null);
    }
    const source = report.requests[0].phase.?.effective_frame;
    const fill = source + source_frames;
    const target = fill + source_frames;
    const stop = report.requests[5].phase.?.effective_frame;
    try t.expectEqual(@as(u64, 0), report.requests[0].submitted_frame);
    try t.expect(source > 0 and source <= 8192 and source % 64 == 0);
    try t.expectEqual(source + 16_384, report.requests[1].submitted_frame);
    try t.expectEqual(target, report.requests[1].phase.?.effective_frame);
    try t.expect(report.requests[2].submitted_frame >= source + 16_384 and report.requests[2].submitted_frame < source + 24_576);
    try t.expectEqual(fill + 1024, report.requests[3].submitted_frame);
    try t.expectEqual(target + 1024, report.requests[4].submitted_frame);
    try t.expectEqual(target + 16_384, report.requests[5].submitted_frame);
    try t.expectEqual(report.requests[5].submitted_frame + 128, stop);
    try expectLayerAutomation(report, loaded, source);
    try t.expectEqual(@as(usize, 3), report.stages.len);
    for (report.stages, 0..) |stage, scene| {
        try t.expectEqualStrings(([_][]const u8{ "source", "fill", "target" })[scene], stage.name);
        try t.expectEqual(loaded.tables.segments[scene].key.id, stage.segment);
        try t.expectEqual(source + scene * source_frames, stage.effective_frame);
        try t.expectEqual(stage.effective_frame + 64, stage.observed_frame);
        try t.expectEqual(scene == 1, stage.transition_pending);
        try t.expectEqual(loaded.tables.states[if (scene == 2) @as(usize, 1) else 0].key.id, stage.committed_state);
    }
    // The transition keeps its single public ticket through a genuine fill
    // phase, then terminates at target entry. No extra transition is fabricated.
    const expected_phase_frames = [_]u64{ source, fill, target, stop };
    try t.expectEqual(expected_phase_frames.len, report.phases.len);
    for (report.phases, expected_phase_frames, 0..) |phase, expected_frame, index| {
        try t.expectEqual(expected_frame, phase.effective_frame);
        try t.expectEqualStrings("executed", phase.outcome);
        for (report.phases[0..index]) |previous| try t.expect(!samePhase(previous, phase));
        var executions: usize = 0;
        for (report.schedule) |event| if (std.mem.eql(u8, event.kind, "executed") and schedulePhase(event, phase)) {
            executions += 1;
            try t.expectEqual(expected_frame, event.planned_frame);
            try t.expectEqual(expected_frame, event.executed_frame);
            try t.expectEqualStrings("success", event.result);
        };
        try t.expect(executions > 0);
    }
    const filling = report.phases[1];
    const transitioned = report.requests[1].phase.?;
    try t.expectEqual(transitioned.plan_id, filling.plan_id);
    try t.expectEqual(transitioned.plan_epoch, filling.plan_epoch);
    try t.expect(filling.phase_id != transitioned.phase_id);
    // Seven real phase identities, collected through their actual API channels.
    // This local union does not fabricate an extra public diagnostic receipt.
    const all_phases = [_]Phase{ report.phases[0], report.requests[2].phase.?, filling, report.requests[3].phase.?, transitioned, report.requests[4].phase.?, report.phases[3] };
    for (all_phases, 0..) |phase, index| for (all_phases[0..index]) |previous| try t.expect(!samePhase(previous, phase));
    for (report.schedule, 0..) |event, index| {
        try t.expect(!std.mem.eql(u8, event.kind, "rejected") and !std.mem.eql(u8, event.kind, "cancel_effective"));
        if (!std.mem.eql(u8, event.kind, "executed") and !std.mem.eql(u8, event.kind, "planned")) continue;
        // Recording-disabled hosts do not emit a separate planned event.
        // The actual executed receipt still carries its immutable planned
        // coordinate. Require every execution to match a real route phase,
        // and reject duplicated command identities rather than invent a pair.
        if (std.mem.eql(u8, event.kind, "executed")) {
            var matches: usize = 0;
            for (report.phases) |phase| if (schedulePhase(event, phase)) {
                matches += 1;
                try t.expectEqual(phase.effective_frame, event.planned_frame);
                try t.expectEqual(phase.effective_frame, event.executed_frame);
            };
            try t.expectEqual(@as(usize, 1), matches);
            for (report.schedule[0..index]) |previous| {
                if (std.mem.eql(u8, previous.kind, "executed") and previous.context == event.context and previous.plan_id == event.plan_id and previous.plan_epoch == event.plan_epoch and previous.phase_id == event.phase_id and previous.command_id == event.command_id and previous.asset_generation == event.asset_generation and previous.transport_epoch == event.transport_epoch) return error.DuplicateExecutionIdentity;
            }
            continue;
        }
        var pairs: usize = 0;
        for (report.schedule) |other| if (std.mem.eql(u8, other.kind, "executed") and other.context == event.context and other.plan_id == event.plan_id and other.plan_epoch == event.plan_epoch and other.phase_id == event.phase_id and other.command_id == event.command_id and other.asset_generation == event.asset_generation and other.transport_epoch == event.transport_epoch) {
            pairs += 1;
            try t.expectEqual(event.planned_frame, other.planned_frame);
        };
        try t.expectEqual(@as(usize, 1), pairs);
    }
    const sfx_start = report.sfx_submitted_frame orelse return error.MissingSfxStart;
    const sfx_stop = report.sfx_stop_submitted_frame orelse return error.MissingSfxStop;
    const sfx_only_start = report.sfx_only_start_frame orelse return error.MissingSfxOnlyInterval;
    const sfx_only_end = report.sfx_only_end_frame orelse return error.MissingSfxOnlyInterval;
    try t.expectEqual(source + 64, sfx_start);
    try t.expect(sfx_only_start >= stop + 32 and sfx_only_start <= stop + 8192);
    try t.expectEqual(sfx_only_start + 1024, sfx_only_end);
    try t.expectEqual(sfx_only_end, sfx_stop);
    try t.expectEqual(sfx_stop + 1024, report.output_frames);
    return .{ .source = source, .fill = fill, .target = target, .gains = .{ report.requests[2].phase.?.effective_frame, report.requests[3].phase.?.effective_frame, report.requests[4].phase.?.effective_frame }, .stop = stop, .sfx_start = sfx_start, .sfx_stop = sfx_stop, .sfx_only_start = sfx_only_start, .sfx_only_end = sfx_only_end };
}

// All chosen values and ramp lengths are dyadic, so this closed-form f32
// reference equals the documented repeated-add ramp without calling it.
// At elapsed=0 the old gain is emitted; at elapsed=duration target is emitted.
fn linearGain(initial: f32, target: f32, elapsed: u64, duration: u64) f32 {
    @setFloatMode(.strict);
    if (elapsed >= duration) return target;
    const step: f32 = (target - initial) / @as(f32, @floatFromInt(duration));
    return initial + step * @as(f32, @floatFromInt(elapsed));
}

fn expectPcm(loaded: *const bank.MusicBank, wav: FloatWav, timeline: Timeline) !void {
    @setFloatMode(.strict);
    var stems: [3][4][]f32 = undefined;
    var ready: usize = 0;
    defer for (0..ready) |index| a.free(stems[index / 4][index % 4]);
    for (0..3) |scene| for (0..4) |stem| {
        stems[scene][stem] = try decodeOriginal(loaded, scene, stem);
        ready += 1;
    };
    // Sensitivity witnesses: omitting any original stem, or moving that stem
    // one frame, exceeds this oracle's tolerance somewhere in the used span.
    // This prevents a near-silent or duplicate fixture from hiding alignment.
    for (0..3) |scene| for (0..4) |stem| {
        var omission_peak: f32 = 0;
        var shift_peak: f32 = 0;
        const count: usize = if (scene == 2) 16_384 else source_frames - 1;
        const minimum_gain: f32 = ([_]f32{ 0.5, 0.25, 0.75 })[scene];
        for (0..count) |index| {
            const contribution = stems[scene][stem][index] * half_power * minimum_gain;
            const shifted = stems[scene][stem][index + 1] * half_power * minimum_gain;
            omission_peak = @max(omission_peak, @abs(contribution));
            shift_peak = @max(shift_peak, @abs(contribution - shifted));
        }
        try t.expect(omission_peak > pcm_tolerance * 8 and shift_peak > pcm_tolerance * 8);
    };
    var max_error: f32 = 0;
    var error_energy: f64 = 0;
    var bit_mismatch_samples: usize = 0;
    var first_bit_mismatch: ?struct { frame: usize, channel: usize, expected: u32, actual: u32 } = null;
    var stage_error: [3]f32 = @splat(0);
    var tail_peak: f32 = 0;
    for (0..wav.frames) |frame_index| {
        const frame: u64 = @intCast(frame_index);
        var music_sample: f32 = 0;
        if (frame >= timeline.source and frame < timeline.stop + 32) {
            const scene: usize = if (frame < timeline.fill) 0 else if (frame < timeline.target) 1 else 2;
            const origin: u64 = ([_]u64{ timeline.source, timeline.fill, timeline.target })[scene];
            const cursor: usize = @intCast(frame - origin);
            const layer_gain = if (frame < timeline.gains[scene]) @as(f32, 1) else linearGain(1, ([_]f32{ 0.5, 0.25, 0.75 })[scene], frame - timeline.gains[scene], ramp_frames);
            const group_gain = if (frame < timeline.stop) @as(f32, 1) else linearGain(1, 0, frame - timeline.stop, 32);
            // Destination-major mono FC -> stereo uses sqrt(1/2) on both
            // channels. Preserve (sample * coefficient) * (group * layer),
            // followed by four ordered f32 additions. Never sum stems first.
            const gain: f32 = group_gain * layer_gain;
            for (0..4) |stem| {
                const routed: f32 = stems[scene][stem][cursor] * half_power;
                music_sample += routed * gain;
            }
            stage_error[scene] = @max(stage_error[scene], @abs(music_sample - wav.sample(frame_index, 1)));
        }
        var sfx: f32 = 0;
        if (frame >= timeline.sfx_start and frame < timeline.sfx_stop + 64) {
            const gain = if (frame < timeline.sfx_stop) linearGain(0, 1, frame - timeline.sfx_start, 128) else linearGain(1, 0, frame - timeline.sfx_stop, 64);
            sfx = sfx_samples[@intCast((frame - timeline.sfx_start) % sfx_samples.len)] * gain;
        }
        const expected = [2]f32{ music_sample + sfx, music_sample };
        for (expected, 0..) |sample, channel| {
            const actual = wav.sample(frame_index, channel);
            try t.expect(std.math.isFinite(sample) and std.math.isFinite(actual));
            try t.expect(@abs(sample) < 1 and @abs(actual) < 1);
            const expected_bits: u32 = @bitCast(sample);
            const actual_bits: u32 = @bitCast(actual);
            if (expected_bits != actual_bits) {
                bit_mismatch_samples += 1;
                if (first_bit_mismatch == null) first_bit_mismatch = .{ .frame = frame_index, .channel = channel, .expected = expected_bits, .actual = actual_bits };
            }
            const difference = @abs(actual - sample);
            max_error = @max(max_error, difference);
            error_energy += @as(f64, difference) * difference;
            if (difference > pcm_tolerance) {
                std.debug.print("single-fill oracle mismatch: frame={d} channel={d} expected={d} actual={d} error={d}\n", .{ frame, channel, sample, actual, difference });
                return error.PcmReferenceMismatch;
            }
        }
        if (frame >= timeline.sfx_only_start and frame < timeline.sfx_only_end) {
            // With music fully released the right channel must be exact zero;
            // the continuing hard-left loop retains its original phase/gain.
            try t.expectEqual(@as(f32, 0), wav.sample(frame_index, 1));
            try t.expectEqual(sfx, wav.sample(frame_index, 0));
            tail_peak = @max(tail_peak, @abs(sfx));
        }
        if (frame >= timeline.sfx_stop + 64) {
            try t.expectEqual(@as(f32, 0), wav.sample(frame_index, 0));
            try t.expectEqual(@as(f32, 0), wav.sample(frame_index, 1));
        }
    }
    try t.expectEqual(@as(f32, 0.12), tail_peak);
    if (first_bit_mismatch) |first| {
        std.debug.print("single-fill oracle bit mismatch: frame={d} channel={d} expected=0x{x:0>8} actual=0x{x:0>8}; mismatched_samples={d}\n", .{ first.frame, first.channel, first.expected, first.actual, bit_mismatch_samples });
    }
    // The diagnostic float tolerance cannot make a bit mismatch pass.
    try t.expectEqual(@as(usize, 0), bit_mismatch_samples);
    const rms_error = @sqrt(error_energy / @as(f64, @floatFromInt(wav.frames * 2)));
    std.debug.print("single-fill oracle verified {d} stereo frames; bit_mismatch_samples={d}, max_abs_error={d}, rms_error={d}, stage_max={any}, diagnostic_tolerance={d}; 12 distinct original stems, exact 384000-frame cue intervals, 7 actual phase identities, and 1024 SFX-only frames\n", .{ wav.frames, bit_mismatch_samples, max_error, rms_error, stage_error, pcm_tolerance });
}

pub fn main(init: std.process.Init) !void {
    a = init.gpa;
    io = init.io;
    // Dedicated opt-in gate: missing artifacts are a hard error, never a skip.
    const bank_bytes = try std.Io.Dir.cwd().readFileAlloc(io, bank_path, a, .limited(32 * 1024 * 1024));
    defer a.free(bank_bytes);
    const report_bytes = try readArtifact("report.json", 1024 * 1024);
    defer a.free(report_bytes);
    const wav_bytes = try readArtifact("output.wav", 8 * 1024 * 1024);
    defer a.free(wav_bytes);
    var loaded = try bank.MusicBank.load(a, bank_bytes);
    defer loaded.deinit();
    try expectSourceBank(&loaded);
    const parsed = try std.json.parseFromSlice(Report, a, report_bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const wav = try FloatWav.parse(wav_bytes);
    const timeline = try expectReport(parsed.value, &loaded, bank_bytes, wav_bytes, wav);
    try expectPcm(&loaded, wav, timeline);
}
