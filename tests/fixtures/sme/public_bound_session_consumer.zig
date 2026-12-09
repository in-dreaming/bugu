//! Installed public API only. Startup-bound offline session, not B/rebind or native QA.
//! Failure exits nonzero: owners are intentionally not freed until genuine drain.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const a = std.heap.page_allocator;
fn require(ok: bool) !void {
    if (!ok) return error.ConsumerContractFailed;
}
fn tick(control: *audio.ControlRuntime) !void {
    _ = try control.controlTickV1(audio.runtime.max_control_drain);
}
fn peak(samples: []const f32) !f32 {
    var p: f32 = 0;
    for (samples) |v| {
        try require(std.math.isFinite(v));
        p = @max(p, @abs(v));
    }
    return p;
}
fn cycle(control: *audio.ControlRuntime, session: *audio.BoundOfflineSession) !f32 {
    try tick(control);
    const pcm = try session.renderFrames(a, 256);
    defer a.free(pcm);
    const p = try peak(pcm);
    try tick(control);
    return p;
}
fn executed(owner: *music.MusicRuntime, ticket: music.MusicRequestTicketV1) !void {
    var accepted: usize = 0;
    var terminal: usize = 0;
    while (try owner.pollReceiptV1()) |r| {
        try require(std.meta.eql(ticket, r.ticket));
        switch (r.event) {
            .accepted => accepted += 1,
            .terminal => |t| {
                try require(t == .executed);
                try require(t.executed.outcome == .executed);
                terminal += 1;
            },
        }
    }
    try require(accepted == 1 and terminal == 1);
}
pub fn main() !void {
    const hex = @embedFile("public-runtime/bank.hex");
    const bytes = try a.alloc(u8, hex.len / 2);
    // Retain source bytes on failure too; only successful actual teardown frees them.
    _ = try std.fmt.hexToBytes(bytes, hex);
    const control = try audio.ControlRuntime.create(a);
    const session = try audio.BoundOfflineSession.create(a, control, 48000, audio.runtime.channel_layout.stereo, 256);
    // Borrow only. Session owns this renderer; never free it separately or use
    // it after session.close. No mutable backend/adapter pointer is acquired.
    const renderer = session.renderer();
    const owner = try music.MusicRuntime.createV1(a, control, renderer, .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 256 });
    // A second owner cannot silently bind the same production context.
    if (music.MusicRuntime.createV1(a, control, renderer, .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 256 })) |_| {
        return error.DuplicateOwnerAccepted;
    } else |err| try require(err == error.UnsupportedCapability);
    const load = try owner.loadBank(bytes);
    try require(try owner.pollLoad(load) == .pending);
    try require(try owner.workerOneV1());
    const loaded = try owner.pollLoad(load);
    try require(loaded == .ready);
    const bank = loaded.ready.bank;
    try owner.acknowledgeLoad(load);
    const calm = try music.MusicStateId.fromName("early-calm");
    var wrong = bank;
    wrong.context += 1;
    if (owner.start(wrong, calm)) |_| return error.ForeignBankAccepted else |err| try require(err == error.WrongContext);
    try require(try owner.pollReceiptV1() == null);
    const start = try owner.start(bank, calm);
    var music_peak: f32 = 0;
    for (0..4) |_| music_peak = @max(music_peak, try cycle(control, session));
    try executed(owner, start);
    const playing = try owner.snapshotV1();
    try require(playing.state == .playing and playing.committed_state == calm and music_peak > 0.001);

    const choices = [_]music.RuntimeEventChoiceV1{.{ .sound_id = try music.hashName("early-sfx"), .gain = 0.25 }};
    const events = [_]music.RuntimeEventV1{.{ .id = 1, .choices = &choices, .loop = true }};
    const adapter = try music.RuntimeEventAdapterV1.create(a, owner, bank, &events, .{ .instance_capacity = 1 });
    const sfx = try adapter.postEvent(1);
    var mixed_peak: f32 = 0;
    for (0..4) |_| mixed_peak = @max(mixed_peak, try cycle(control, session));
    try require(mixed_peak > 0.001 and try adapter.pollCompletion() == null);
    const mixed = try owner.drainStatusV1();
    try require(mixed.active_music_groups == 1 and mixed.live_instances == 3);
    // Capacity rejection must not manufacture a second SFX handle/terminal.
    if (adapter.postEvent(1)) |_| return error.CapacityAccepted else |err| try require(err == error.CommandQueueFull);
    const stop = try owner.submitV1(bank, .{ .stop = .emergency_ramp });
    for (0..8) |_| _ = try cycle(control, session);
    try executed(owner, stop);
    const stopped = try owner.drainStatusV1();
    try require((try owner.snapshotV1()).state == .ready and stopped.active_music_groups == 0 and stopped.live_instances == 1);
    try require(try adapter.pollCompletion() == null);
    var sfx_peak: f32 = 0;
    for (0..4) |_| sfx_peak = @max(sfx_peak, try cycle(control, session));
    try require(sfx_peak > 0.001);
    // The original public adapter handle still owns that remaining instance.
    try adapter.stop(sfx, 64);
    for (0..4) |_| _ = try cycle(control, session);
    const completion = (try adapter.pollCompletion()) orelse return error.MissingSfxCompletion;
    try require(completion.instance.eql(sfx) and completion.event == 1 and completion.reason == .stopped);
    try require(try adapter.pollCompletion() == null);
    if (adapter.stop(sfx, 64)) |_| return error.StaleHandleAccepted else |err| try require(err == error.StaleInstance);
    try require((try owner.drainStatusV1()).live_instances == 0);
    try require(try cycle(control, session) == 0);
    try adapter.destroy();
    try owner.shutdown();
    for (0..10) |_| try tick(control);
    _ = try cycle(control, session);
    _ = try cycle(control, session);
    const shutdown = try owner.destroyQuiescent();
    try require(shutdown.sample_leases == 0 and shutdown.live_instances == 0);
    const accounting = try session.accountingSnapshot();
    try require(accounting.pending_frames == 0);
    try require(accounting.generated_frames == try std.math.add(u64, accounting.submitted_frames, accounting.flushed_frames));
    try session.close(); // Real remaining Control cleanup, then owned renderer free.
    a.destroy(control);
    a.free(bytes);
    std.debug.print("R23_BOUND_SESSION_CONSUMER_OK\n", .{});
}
