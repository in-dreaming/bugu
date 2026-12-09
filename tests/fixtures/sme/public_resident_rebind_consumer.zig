//! Installed public API: one resident owner, two genuinely compiled banks.
//! Not graph/stream/optional/native or full TASK022 qualification.
//! Failure exits nonzero without freeing any potentially live custody.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const a = std.heap.page_allocator;
fn require(ok: bool) !void {
    if (!ok) return error.ConsumerContractFailed;
}
fn tick(c: *audio.ControlRuntime) !void {
    _ = try c.controlTickV1(audio.runtime.max_control_drain);
}
fn cycle(c: *audio.ControlRuntime, s: *audio.BoundOfflineSession) !f32 {
    try tick(c);
    const pcm = try s.renderFrames(a, 256);
    defer a.free(pcm);
    var peak: f32 = 0;
    for (pcm) |v| {
        try require(std.math.isFinite(v));
        peak = @max(peak, @abs(v));
    }
    try tick(c);
    return peak;
}
fn execution(o: *music.MusicRuntime, ticket: music.MusicRequestTicketV1) !void {
    var accepted: usize = 0;
    var terminal: usize = 0;
    while (try o.pollReceiptV1()) |r| {
        try require(std.meta.eql(ticket, r.ticket));
        switch (r.event) {
            .accepted => accepted += 1,
            .terminal => |v| {
                try require(v == .executed);
                try require(v.executed.outcome == .executed);
                terminal += 1;
            },
        }
    }
    try require(accepted == 1 and terminal == 1);
    while (try o.pollPhaseReceiptV1()) |p| try require(p.outcome == .executed);
}
fn start(c: *audio.ControlRuntime, s: *audio.BoundOfflineSession, o: *music.MusicRuntime, bank: music.MusicBankRefV1, state: music.MusicStateId) !void {
    const ticket = try o.start(bank, state);
    var peak: f32 = 0;
    for (0..16) |_| peak = @max(peak, try cycle(c, s));
    try execution(o, ticket);
    const snapshot = try o.snapshotV1();
    try require(snapshot.state == .playing and snapshot.committed_state == state and peak > 0.001);
}
fn decode(comptime hex: []const u8) ![]u8 {
    const bytes = try a.alloc(u8, hex.len / 2);
    _ = try std.fmt.hexToBytes(bytes, hex);
    return bytes;
}
pub fn main() !void {
    const first = try decode(@embedFile("public-runtime/bank.hex"));
    const second = try decode(@embedFile("public-runtime/rebind-bank.hex"));
    const control = try audio.ControlRuntime.create(a);
    const session = try audio.BoundOfflineSession.create(a, control, 48000, audio.runtime.channel_layout.stereo, 256);
    const owner = try music.MusicRuntime.createV1WithResidentRebind(a, control, session, .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 256 });
    const load = try owner.loadBank(first);
    try require(try owner.pollLoad(load) == .pending);
    try require(try owner.workerOneV1());
    const loaded = try owner.pollLoad(load);
    try require(loaded == .ready);
    const old_bank = loaded.ready.bank;
    try owner.acknowledgeLoad(load);
    const calm = try music.MusicStateId.fromName("early-calm");
    const next = try music.MusicStateId.fromName("next-calm");
    try start(control, session, owner, old_bank, calm);
    const stop = try owner.submitV1(old_bank, .{ .stop = .emergency_ramp });
    for (0..32) |_| _ = try cycle(control, session);
    try execution(owner, stop);
    const stopped = try owner.stopProgressV1();
    try require(stopped.active_music_groups == 0 and stopped.retired_music_groups == 0);
    const previous = try owner.residentBindingIdentityV1();
    if (owner.unloadBank(old_bank)) |_| return error.ExpectedDrainPending else |err| try require(err == error.DrainPending);
    var drained = false;
    for (0..32) |_| {
        _ = try cycle(control, session);
        const snapshot = try owner.snapshotV1();
        if (snapshot.state == .uninitialized and snapshot.bank == null) {
            drained = true;
            break;
        }
    }
    try require(drained and !(try owner.drainStatusV1()).unloading);
    try require(std.meta.eql(previous, try owner.residentBindingIdentityV1()));
    const ticket = try owner.prepareResidentRebindV1(previous, second);
    try require(try owner.pollResidentRebindV1(ticket) == .prepared);
    const boundary = try session.acquireBoundary();
    // validateBoundary authenticates the retained acquisition certificate;
    // its observation is cached, not a fresh accounting/render measurement.
    const before = try session.validateBoundary(boundary);
    const actual_frame_before = session.renderer().renderFrame();
    const actual_call_before = session.renderer().callObservation();
    const binding = try session.commitResidentRebindV1(boundary, owner, ticket);
    const result = try owner.pollResidentRebindV1(ticket);
    try require(result == .committed_stopped);
    try require(std.meta.eql(binding, result.committed_stopped));
    try require(binding.bank.context == old_bank.context and binding.bank.asset_generation > old_bank.asset_generation and binding.binding_serial > previous.binding_serial);
    try require((try owner.snapshotV1()).state == .loading_bank);
    if (owner.start(binding.bank, next)) |_| return error.UnreadyStartAccepted else |err| try require(err == error.InvalidState);
    if (owner.submitV1(binding.bank, .{ .set_state = .{ .state = next } })) |_| return error.UnreadySubmitAccepted else |err| try require(err == error.AcquisitionClosed);
    if (owner.acquireSoundV1(binding.bank, try music.hashName("next-sfx"))) |_| return error.UnreadyLeaseAccepted else |err| try require(err == error.InvalidState);
    try owner.ackResidentRebindV1(ticket);
    if (owner.pollResidentRebindV1(ticket)) |_| return error.AckedTicketAccepted else |err| try require(err == error.InvalidHandle);
    try session.makeResidentRebindReadyV1(boundary, owner, binding);
    const after = try session.validateBoundary(boundary);
    try require(before.render_frame == after.render_frame and before.render_call_sequence == after.render_call_sequence and std.meta.eql(before.accounting, after.accounting));
    // Fresh public atomic observations, while the real boundary is still held.
    try require(actual_frame_before == session.renderer().renderFrame());
    try require(std.meta.eql(actual_call_before, session.renderer().callObservation()));
    try session.releaseBoundary(boundary);
    // This consumer is single-threaded: no render/control call occurs between
    // release and this fresh adapter accounting read. Do not infer a general
    // concurrent-Host guarantee from this bounded oracle.
    try require(std.meta.eql(before.accounting, try session.accountingSnapshot()));
    if (owner.start(old_bank, calm)) |_| return error.StaleBankAccepted else |err| try require(err == error.StaleAssetGeneration);
    try start(control, session, owner, binding.bank, next);
    try owner.shutdown();
    for (0..32) |_| _ = try cycle(control, session);
    const report = try owner.destroyQuiescent();
    try require(report.sample_leases == 0 and report.live_instances == 0);
    const accounting = try session.accountingSnapshot();
    try require(accounting.pending_frames == 0 and accounting.generated_frames == try std.math.add(u64, accounting.submitted_frames, accounting.flushed_frames));
    try session.close();
    a.destroy(control);
    a.free(first);
    a.free(second);
    std.debug.print("R23_RESIDENT_REBIND_CONSUMER_OK\n", .{});
}
