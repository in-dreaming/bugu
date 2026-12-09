//! Configuration-only sentinel: no audio fixture or owner lifetime is started.
const std = @import("std");
const music = @import("music");
const recording = music.CausalRecordingV1;
const replay = music.CausalReplayV1;
const f = recording.format;
pub const expected_causal_resource_profile = .baseline256;

test "causal resource module configuration sentinel" {
    // This literal is independent of the options injected into music.
    const expected: f.ResourceProfile = .baseline256;
    const expected_total: u32 = if (expected == .baseline256) 256 else 544;
    const expected_wire: u16 = if (expected == .baseline256) 5 else 6;
    const actual_wire: u16 = if (f.compiled_resource_profile == .baseline256) 5 else 6;
    std.debug.print("causal resource sentinel expected={s}, actual={s}, wire={d}, total={d}, default={d}, local={d}; Validator={d}, RecordingStorage={d}, ReplayStorage={d}\n", .{
        @tagName(expected),
        @tagName(f.compiled_resource_profile),
        actual_wire,
        f.supported_pending_dependencies,
        f.default_pending_dependencies,
        f.max_dependencies,
        @sizeOf(recording.Validation.Validator),
        @sizeOf(recording.Storage),
        @sizeOf(replay.Storage),
    });
    try std.testing.expectEqual(expected, f.compiled_resource_profile);
    try std.testing.expectEqual(expected_total, f.supported_pending_dependencies);
    try std.testing.expectEqual(@as(u32, 256), f.max_dependencies);
    try std.testing.expectEqual(@as(u32, 256), (f.Limits{}).pending_dependencies);
    try std.testing.expectEqual(expected_wire, try f.recordingProfileForLimits(try f.Limits.forResourceProfile(expected)));
    try std.testing.expect(music == @import("bugu_audio").music);
    try std.testing.expect(f.Header == replay.format.Header);
    try std.testing.expectEqual(expected == .partitioned544, recording.Validation.partition_compiled);
    var header = sentinelHeader();
    try header.validate();
    if (expected == .partitioned544) {
        header.limits = try f.Limits.forResourceProfile(.partitioned544);
        header.recording_profile = 6;
        try header.validate();
        header.recording_profile = 5;
        try std.testing.expectError(error.InvalidLimits, header.validate());
        header.recording_profile = 6;
        header.limits = .{};
        try std.testing.expectError(error.InvalidLimits, header.validate());
    } else {
        try std.testing.expectError(error.InvalidLimits, f.Limits.forResourceProfile(.partitioned544));
        header.recording_profile = 6;
        header.limits.pending_dependencies = 544;
        try std.testing.expectError(error.UnknownVersion, header.validate());
    }
    if (@import("builtin").cpu.arch == .x86_64 and expected == .baseline256) {
        try std.testing.expectEqual(@as(usize, 14_719_176), @sizeOf(recording.Validation.Validator));
        try std.testing.expectEqual(@as(usize, 69_736), @sizeOf(recording.Validation.Dependencies));
        try std.testing.expectEqual(@as(usize, 120_840), @sizeOf(recording.Validation.JobCuts));
        try std.testing.expectEqual(@as(usize, 32_546_144), @sizeOf(recording.Storage));
        try std.testing.expectEqual(@as(usize, 71_148_272), @sizeOf(replay.Storage));
    }
}

fn sentinelHeader() f.Header {
    var h = std.mem.zeroes(f.Header);
    h.magic = "SMECAU01".*;
    h.version = 1;
    h.recording_profile = 5;
    h.session = .{ .incarnation = 1, .interval_id = 1 };
    h.limits = .{};
    h.identity = .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .bank_profile = 1, .seed = 1, .initial_state_hash = @splat(1), .sample_rate = 48000, .quantum_frames = 1, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(1), .source_set_hash = @splat(1), .service_profile_hash = @splat(1), .context = 1, .rules_version = 2 };
    const producer: f.ProducerIdentity = .{ .incarnation = 1, .generation = 1, .owner_identity = 1, .interval_id = 1 };
    inline for (.{ "frontier", "acceptance", "readiness", "render" }) |field| @field(h.bindings, field) = producer;
    const r = &h.bindings.render_manifest;
    r.interval_id = 1;
    r.renderer_identity = 1;
    r.control_frontier = producer;
    r.stream_acceptance = producer;
    r.music_handle_incarnation = 1;
    r.music_context = 1;
    r.sample_rate = 48000;
    r.channels = 2;
    r.asset_generation = 1;
    const q = &h.bindings.readiness_manifest;
    q.interval_id = 1;
    q.renderer_identity = 1;
    q.control_frontier = producer;
    q.stream_acceptance = producer;
    q.render_incarnation = 1;
    q.render_generation = 1;
    q.music_handle_incarnation = 1;
    q.music_context = 1;
    q.asset_generation = 1;
    q.bank_hash = @splat(1);
    q.profile_hash = @splat(1);
    return h;
}
