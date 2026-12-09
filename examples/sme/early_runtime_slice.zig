//! Actual public resident MusicRuntime + legacy submitPlay through one production
//! RuntimeOfflineBackend. Deterministic original WAV sources come from the same
//! normal compiler fixture used by TASK026; this demo constructs no plans.
const std = @import("std");
const audio = @import("bugu_audio");
const fixture = @import("sme-early-bank-fixture");
fn publish(owner: *audio.music.MusicRuntime, control: *audio.ControlRuntime) !void {
    try owner.update();
    _ = try control.controlTick(audio.runtime.max_control_drain);
}
fn render(backend: *audio.RuntimeOfflineBackend, samples: []f32) !void {
    var frame: usize = 0;
    while (frame < samples.len / 2) {
        const count: u32 = @intCast(@min(300, samples.len / 2 - frame));
        try backend.adapter.renderChecked(samples[frame * 2 ..][0 .. count * 2], count);
        frame += count;
    }
}
pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const bytes = try fixture.build(allocator);
    defer allocator.free(bytes);
    const control = try audio.ControlRuntime.create(allocator);
    defer allocator.destroy(control);
    const renderer = try allocator.create(audio.RuntimeRenderer);
    defer allocator.destroy(renderer);
    renderer.* = audio.RuntimeRenderer.init(control, 48000);
    const owner = try audio.music.MusicRuntime.create(allocator, control, renderer, bytes, .{ .seed = 26 });
    var backend = try audio.RuntimeOfflineBackend.init(renderer, 256, 2);
    const pcm = try allocator.alloc(f32, 8192 * 2);
    defer allocator.free(pcm);
    try owner.submit(owner.bankGeneration(), .{ .request_id = 1, .payload = .{ .set_state = .{ .state = fixture.state_calm } } });
    try publish(owner, control);
    try render(&backend, pcm[0 .. 1024 * 2]);
    try owner.submit(owner.bankGeneration(), .{ .request_id = 2, .payload = .{ .set_state = .{ .state = fixture.state_active } } });
    const sample = try owner.acquireSound(owner.bankGeneration(), fixture.sound_sfx);
    const instance = try control.reserveInstance();
    try control.submitPlay(.{ .instance = instance, .owner = sample.owner, .params = .{ .bus = .sfx, .loop = true, .gain = 0.25 } });
    sample.release();
    try publish(owner, control);
    try render(&backend, pcm[1024 * 2 .. 6144 * 2]);
    try owner.submit(owner.bankGeneration(), .{ .request_id = 3, .payload = .pause });
    try publish(owner, control);
    try render(&backend, pcm[6144 * 2 ..]);
    try owner.update();
    while (owner.pollReceipt()) |value| if (value == .phase_terminal) std.debug.print("actual phase {d}: {s}, frame {d}\n", .{ value.phase_terminal.token.plan_id.value(), @tagName(value.phase_terminal.outcome), value.phase_terminal.effective_frame });
    var sum: f64 = 0;
    var peak: f32 = 0;
    for (pcm) |sample_value| {
        sum += @as(f64, sample_value) * sample_value;
        peak = @max(peak, @abs(sample_value));
    }
    std.debug.print("one runtime: {d} frames, peak={d:.6}, RMS={d:.6}, bank SHA256={x}\n", .{ renderer.renderFrame(), peak, @sqrt(sum / @as(f64, @floatFromInt(pcm.len))), owner.bankHash() });
    try owner.beginShutdown();
    _ = try control.controlTick(audio.runtime.max_control_drain);
    try render(&backend, pcm[0 .. 512 * 2]);
    const report = try owner.destroyQuiescent();
    std.debug.print("shutdown sample leases={d}, live instances={d}\n", .{ report.sample_leases, report.live_instances });
}
