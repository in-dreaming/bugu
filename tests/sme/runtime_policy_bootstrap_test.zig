//! Narrow registered red/green witness for the public bootstrap error boundary.
//! The same case also remains in the full owner root; neither is executed yet.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const music = audio.music;
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const producer = @import("sme-music-policy-compiler");
const pf = @import("sme-music-policy-fixture");
const base = @import("sme-bus-bank-fixture");
const f = @import("sme-runtime-v1-fixture");
const t = std.testing;
const a = t.allocator;
const preset = music.DuckPresetId.fromName("early-mono") catch unreachable;
fn buildDuck() !compiler.BuildResult {
    return buildDuckHold(64);
}
fn buildDuckHold(hold: u32) !compiler.BuildResult {
    const session = try pf.Session.create(a, false);
    defer session.deinit();
    const text = try base.stereoSource(a, rt.channel_layout.mono);
    defer a.free(text);
    const ast = try compiler.parse(a, text);
    session.ast.deinit();
    session.ast = ast;
    session.ast.metadata.required_capabilities |= bank.schema.bit(.music_policy_v1);
    const ducks = [_]producer.source.Duck{.{ .key = session.ast.tables.buses[0].key, .bus = 0, .reduction_db = 6, .priority = 0, .authored_order = 0, .attack_frames = 0, .hold_frames = hold, .release_frames = 16 }};
    try producer.attach(&session.ast, .{ .sample_rate = 48000, .ducks = &ducks });
    return session.build();
}
test "public bootstrap plan counter exhaustion reports failed load and retires at unchanged frame" {
    var built = try buildDuck();
    defer built.deinit();
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    var live = true;
    defer if (live) run.finish() catch |err| {
        // Preserve the first assertion/error instead of panicking in cleanup.
        std.debug.print("bootstrap counter cleanup: {s}\n", .{@errorName(err)});
    };
    const ticket = try run.owner.loadBank(built.bytes);
    try t.expect(try run.owner.workerOneV1());
    try run.pump(); // Real graph reservation; no generation adoption or Render.
    try t.expectEqual(@as(usize, 1), (try run.control.busResourceUsage()).graphs);
    try t.expectEqual(.control_admission, (try run.owner.loadProgressV1(ticket)).stage);
    run.owner.next_plan_id = std.math.maxInt(u64);
    const first_error: ?anyerror = first: {
        run.pump() catch |err| break :first err;
        break :first null;
    };
    const status = try run.owner.pollLoad(ticket);
    const progress = try run.owner.loadProgressV1(ticket);
    const retry_error: ?anyerror = retry: {
        run.pump() catch |err| break :retry err;
        break :retry null;
    };
    const resources = try run.control.busResourceUsage();
    const drain = try run.owner.drainStatusV1();
    const snapshot = try run.owner.snapshotV1();
    const frame = run.renderer.renderFrame();
    const calls = run.renderer.callObservation().sequence;
    std.debug.print("bootstrap counter: first={s} status={s} retry={s} graphs={d} plans={d} live={d} frame={d} calls={d}\n", .{
        if (first_error) |err| @errorName(err) else "none", @tagName(status),
        if (retry_error) |err| @errorName(err) else "none", resources.graphs,
        drain.pending_plans,                                drain.live_instances,
        frame,                                              calls,
    });
    // Complete actual shutdown before checking the red/green observations. A
    // failed load assertion must not hide its result behind fixture leaks.
    try run.finish();
    live = false;
    try t.expectEqual(@as(?anyerror, error.Overflow), first_error);
    try t.expect(status == .failed);
    try t.expectEqual(music.MusicRuntimeFailureV1.resource_limit, status.failed);
    try t.expectEqual(.failed, progress.stage);
    try t.expect(!progress.render_permitted);
    try t.expectEqual(@as(?anyerror, null), retry_error);
    try t.expectEqual(@as(usize, 0), resources.graphs);
    try t.expectEqual(@as(u32, 0), drain.pending_plans);
    try t.expectEqual(@as(u32, 0), drain.live_instances);
    try t.expect(!drain.policy_graph_retained);
    try t.expectEqual(music.MusicRuntimeState.uninitialized, snapshot.state);
    try t.expect(snapshot.bank == null);
    try t.expectEqual(@as(u64, 0), frame);
    try t.expectEqual(@as(u64, 0), calls);
}
