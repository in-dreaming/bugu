//! Cross-feature fixture: genuine compiler policy/media and public bootstrap.
//! Separate from all preserved qualification consumers.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const music = audio.music;
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const producer = @import("sme-music-policy-compiler");
const pf = @import("sme-music-policy-fixture");
pub const base = @import("sme-bus-bank-fixture");
pub const f = @import("sme-runtime-v1-fixture");
const t = std.testing;
const a = t.allocator;
pub const stinger = music.StingerId.fromName("early-sfx-entry") catch unreachable;
const Overrides = producer.source.defaults.StingerOverride;
pub fn build(overrides: Overrides) !compiler.BuildResult {
    const session = try pf.Session.create(a, false);
    defer session.deinit();
    const source = try base.stereoSource(a, rt.channel_layout.mono);
    defer a.free(source);
    const text = try std.mem.concat(a, u8, &.{ source, "\n[[graph_edges]]\nid=\"stinger-foreign-sfx\"\nsource=\"dialogue\"\ndestination=\"output\"\n" });
    defer a.free(text);
    const ast = try compiler.parse(a, text);
    session.ast.deinit();
    session.ast = ast;
    session.ast.metadata.required_capabilities |= bank.schema.bit(.music_policy_v1);
    // Typed authored cue before normal media/tempo/compiler passes, never an
    // edit to a compiled bank or a substitute for real prepared source PCM.
    const cues = try session.ast.arena.allocator().dupe(bank.schema.Cue, session.ast.tables.cues);
    cues[4].kind = .stinger;
    session.ast.tables.cues = cues;
    const rows = [_]producer.source.Stinger{.{ .key = cues[4].key, .segment = 2, .cue = 4, .overrides = overrides }};
    try producer.attach(&session.ast, .{ .sample_rate = 48000, .max_stingers = 4, .platform = .{ .stinger = .{ .sync = .immediate, .conflict = .@"defer", .max_polyphony = 1, .repeat_frames = 0, .deadline_frames = 20000, .duck_preset = @as(?u64, null) } }, .stingers = &rows });
    return session.build();
}
pub fn load(run: *f.Run, bytes: []const u8) !void {
    const ticket = try run.owner.loadBank(bytes);
    try t.expect(try run.owner.workerOneV1());
    for (0..16) |_| {
        try run.pump();
        const status = try run.owner.pollLoad(ticket);
        if (status == .failed) return error.LoadFailed;
        if (status == .ready) {
            run.bank = status.ready.bank;
            try run.owner.acknowledgeLoad(ticket);
            return;
        }
        if ((try run.owner.loadProgressV1(ticket)).render_permitted) try advance(run, 64);
    }
    return error.LoadDidNotComplete;
}
pub fn create(bytes: []const u8) !*f.Run {
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .resident_stinger_v1, .sfx_generation_custody = .bounded_v1, .quantum_frames = 64 });
    errdefer finish(run);
    try load(run, bytes);
    return run;
}
pub fn finish(run: *f.Run) void {
    run.finish() catch |err| std.debug.print("stinger cleanup: {s}\n", .{@errorName(err)});
}
pub fn advance(run: *f.Run, frames: u32) !void {
    const pcm = try run.render(frames);
    a.free(pcm);
}
pub fn waitPhase(run: *f.Run, ticket: music.MusicRequestTicketV1) !music.PhaseReceipt {
    for (0..400) |_| {
        try run.pump();
        while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket) and receipt.event == .terminal) {
            try t.expect(receipt.event.terminal == .executed);
            return receipt.event.terminal.executed;
        };
        try advance(run, 64);
    }
    return error.MissingExecution;
}
pub fn trigger(run: *f.Run) !music.MusicRequestTicketV1 {
    return run.owner.submitV1(run.bank.?, .{ .trigger_stinger = stinger });
}
pub fn waitDrained(run: *f.Run, ticket: music.MusicRequestTicketV1) !music.MusicStingerLifetimeV1 {
    for (0..400) |_| {
        try run.pump();
        const value = try run.owner.stingerLifetimeV1(ticket);
        if (value.physical_drained) return value;
        try advance(run, 64);
    }
    return error.StingerDidNotDrain;
}
pub fn sfx(run: *f.Run) !rt.InstanceHandle {
    const sound = try run.owner.acquireSoundV1(run.bank.?, base.sound_sfx);
    defer sound.release();
    const instance = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = instance, .owner = sound.owner, .params = .{ .loop = true } });
    try run.pump();
    return instance;
}
pub fn expectSfx(run: *f.Run, instance: rt.InstanceHandle) !void {
    const snapshot = run.control.acquireSnapshot();
    defer snapshot.release();
    for (snapshot.snapshot.voices[0..snapshot.snapshot.voice_count]) |voice| if (voice.instance.eql(instance)) return;
    return error.ForeignSfxStopped;
}

const registry = music.MusicRuntime.RegistryTesting;
const stage = music.MusicRuntime.ReloadTesting;
pub fn expectCredits(run: *f.Run, policy_count: u32, control_count: u64, group_count: u64) !void {
    const generation = run.owner.generation.?;
    const entry = try registry.entry(run.owner, generation.registry_handle.?);
    try t.expectEqual(policy_count, generation.policy_leases);
    try t.expectEqual(control_count, entry.control_plan_leases);
    try t.expectEqual(group_count, entry.prepared_music_groups);
    try t.expectEqual(control_count, @as(u64, generation.preparation_leases) + generation.pending_plan_leases + generation.policy_leases + generation.layer_controller_leases);
}
