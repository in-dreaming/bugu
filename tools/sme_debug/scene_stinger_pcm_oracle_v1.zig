//! Independent overlay math and receipt wire. No runtime, scheduler, clock or
//! production channel-matrix implementation is imported by this oracle.
const std = @import("std");
pub const Payload = struct { file: []const u8, bytes: u64, sha256: []const u8 };
pub const Manifest = struct { schema: []const u8, profile: []const u8, project: Payload, overlay: Payload, audio: Payload, scene_manifest: Payload, trigger_at_frame: u64, max_real_voices: u16, max_groups: u16, max_stingers: u16 };
pub const Definition = struct { schema: []const u8, stinger_id: []const u8, source_path: []const u8, audio_sha256: []const u8, frames: u32, sync: []const u8 };
pub const Receipt = struct {
    envelope_sha256: []const u8,
    definition_sha256: []const u8,
    audio_sha256: []const u8,
    event_id: []const u8,
    sync: []const u8,
    requested_frame: u64,
    submitted_frame: u64,
    ticket_serial: u64,
    binding_serial: u64,
    asset_generation: []const u8,
    transport_epoch: []const u8,
    device_epoch: u64,
    accepted_frame: u64,
    accepted_control_tick: u64,
    accepted_input_order: u64,
    phase_context: []const u8,
    phase_transport_epoch: []const u8,
    phase_asset_generation: []const u8,
    effective_frame: u64,
    phase_plan_id: []const u8,
    phase_id: []const u8,
    phase_plan_epoch: []const u8,
    terminal_reason: []const u8,
    boundary_frame: u64,
    last_sample_frame: u64,
    preparation_failure: ?[]const u8,
    drained_observed_frame: u64,
    acknowledged: bool,
    real_voice_budget: u16,
    group_budget: u16,
    stinger_budget: u16,
};
pub const Evidence = struct {
    schema: []const u8 = "bugu.sme.scene-stinger-oracle/v1",
    independently_derived_onset: ?u64 = null,
    independently_decoded_frames: u64 = 0,
    compared_overlay_frames: u64 = 0,
    compared_overlay_samples: u64 = 0,
    onset_preceding_sample_compared: bool = false,
    terminal_following_sample_compared: bool = false,
    expected_clipped_samples: u64 = 0,
    natural_terminal_verified: bool = false,
    generation_identity_verified: bool = false,
    actual_drain_and_ack_verified: bool = false,
    source_metadata_and_audio_binding_verified: bool = false,
    exact_outer_inventory_verified: bool = false,
    exact_mixed_artifact_inventory_verified: bool = false,
    onset_model: []const u8 = "serial offline submission/acceptance frame + 64 scheduler lead + 64 race budget; fixed 120 BPM 4/4 grid anchored at actual initial scene start",
    mix_model: []const u8 = "independent mono PCM16 /32768, unity gain, f32 equal-power center-to-stereo, scene sum, clamp[-1,1], truncate PCM16 *32767; no waveform fitting",
    scope: []const u8 = "natural complete overlay wholly inside independently compared scene regions; startup and stop/shutdown envelopes remain excluded; unsupported placements fail closed",
};
/// The serial offline owner has no in-flight Render while accepting/preparing.
/// The frozen scheduler contract is 64 lead + 64 late-race frames. This value is
/// intentionally independently pinned, not imported from runtime implementation.
pub fn onset(initial_scene_start: u64, accepted: u64, sync: []const u8) !u64 {
    if (accepted < initial_scene_start) return error.OverlayBeforeSceneStart;
    const minimum = try std.math.add(u64, accepted, 128);
    if (std.mem.eql(u8, sync, "immediate")) return minimum;
    const period: u64 = if (std.mem.eql(u8, sync, "next_beat")) 24_000 else if (std.mem.eql(u8, sync, "next_bar")) 96_000 else return error.UnsupportedOverlaySync;
    const elapsed = minimum - initial_scene_start;
    const boundaries = try std.math.divCeil(u64, elapsed, period);
    return std.math.add(u64, initial_scene_start, try std.math.mul(u64, boundaries, period));
}
pub fn quantize(value: f64) f64 {
    return @as(f64, @floatFromInt(@as(i16, @intFromFloat(std.math.clamp(value, -1.0, 1.0) * 32767.0)))) / 32767.0;
}
pub const Model = struct {
    payload: []const u8,
    start: u64,
    frames: u64,
    evidence: *Evidence,
    pub fn sample(self: *Model, frame: u64) f64 {
        if (frame + 1 == self.start) self.evidence.onset_preceding_sample_compared = true;
        if (frame == self.start + self.frames) self.evidence.terminal_following_sample_compared = true;
        if (frame < self.start or frame >= self.start + self.frames) return 0;
        const index: usize = @intCast(frame - self.start);
        const raw = std.mem.readInt(i16, self.payload[index * 2 ..][0..2], .little);
        const pcm: f32 = @as(f32, @floatFromInt(raw)) / 32768.0;
        const center: f32 = 0.70710678118654752440;
        self.evidence.compared_overlay_frames += 1;
        self.evidence.compared_overlay_samples += 2;
        return @as(f64, pcm * center);
    }
};
test "independent onset rounds from real origin and respects the 128 frame frontier" {
    const t = std.testing;
    try t.expectEqual(@as(u64, 1152), try onset(128, 1024, "immediate"));
    try t.expectEqual(@as(u64, 24128), try onset(128, 1024, "next_beat"));
    try t.expectEqual(@as(u64, 48128), try onset(128, 24064, "next_beat"));
    try t.expectEqual(@as(u64, 96128), try onset(128, 1024, "next_bar"));
    try t.expectError(error.UnsupportedOverlaySync, onset(128, 1024, "next_cue"));
}
test "independent PCM16 model clips and truncates both signs" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 1), quantize(1.5));
    try t.expectEqual(@as(f64, -1), quantize(-1.5));
    try t.expectEqual(@as(f64, 16383) / 32767, quantize(0.5));
    try t.expectEqual(@as(f64, -16383) / 32767, quantize(-0.5));
}
test "independent overlay samples use equal power stereo and exact natural span" {
    var detail: Evidence = .{};
    var pcm: [4]u8 = undefined;
    std.mem.writeInt(i16, pcm[0..2], -32768, .little);
    std.mem.writeInt(i16, pcm[2..4], 16384, .little);
    var model: Model = .{ .payload = &pcm, .start = 100, .frames = 2, .evidence = &detail };
    try std.testing.expectEqual(@as(f64, 0), model.sample(99));
    try std.testing.expectApproxEqAbs(-@sqrt(@as(f64, 0.5)), model.sample(100), 0.0000001);
    try std.testing.expectApproxEqAbs(0.5 * @sqrt(@as(f64, 0.5)), model.sample(101), 0.0000001);
    try std.testing.expectEqual(@as(f64, 0), model.sample(102));
    try std.testing.expectEqual(@as(u64, 2), detail.compared_overlay_frames);
    try std.testing.expect(detail.onset_preceding_sample_compared and detail.terminal_following_sample_compared);
}
