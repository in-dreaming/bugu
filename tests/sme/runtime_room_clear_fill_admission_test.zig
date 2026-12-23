//! Boundary witness, not an implementation of general Fill composition:
//! the same bounded two-scene bank is valid with a reachable positive-duration
//! fill, yet the current combined sidechain profile must fail closed at load.
const std = @import("std");
const c = @import("sme-owned-scene-cycle-connected");
const bank = @import("sme-bank");
const f = c.f;
const Host = c.Host;
const t = std.testing;

test "valid continuous return Fill cannot silently pass as zero-step scene sidechain" {
    try f.beginBudget();
    defer f.endBudget();
    const edges = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 0 } };
    const shape: f.GraphSpec = .{ .counts = &.{ 4, 4 }, .edges = &edges, .constant_bpm = 120 };
    const bytes = try f.buildGraph(shape);
    defer f.a.free(bytes);
    var loaded = try bank.MusicBank.load(f.a, bytes);
    defer loaded.deinit();
    var ir: bank.schema.ValidatedIR = .{ .metadata = loaded.metadata, .tables = loaded.tables };
    // Make the previously unused route executable, using the actual combat
    // segment once more as a finite bridge. Every hop has the same authored
    // continuous overlap and both existing cue identities; no fabricated row
    // or invalid index is used to manufacture UnsupportedCapability.
    try t.expectEqual(@as(usize, 1), ir.tables.fills.len);
    try t.expectEqual(@as(u32, 3), ir.tables.fills[0].source_exit);
    try t.expectEqual(@as(u32, 0), ir.tables.fills[0].target_entry);
    const step = [_]bank.schema.FillStep{.{ .segment = 1, .entry = 2, .exit = 3, .overlap_frames = 6000 }};
    ir.tables.fill_steps = &step;
    @constCast(ir.tables.fills)[0].steps = .{ .first = 0, .count = 1 };
    const transition = &@constCast(ir.tables.transitions)[1];
    try t.expectEqual(@as(u32, 1), transition.from);
    try t.expectEqual(@as(u32, 0), transition.to);
    transition.fill = 0;
    const path = &@constCast(ir.tables.transition_paths)[transition.paths.first];
    path.fill = 0;
    try bank.transition_validation.validate(f.a, ir.tables, ir.tables.platforms[0], true);
    const composed = try bank.build(f.a, ir);
    defer f.a.free(composed);
    var checked = try bank.MusicBank.load(f.a, composed);
    defer checked.deinit();
    try t.expectEqual(@as(usize, 1), checked.tables.fill_steps.len);
    try t.expectEqual(@as(u32, 1), checked.tables.fills[0].steps.count);
    try t.expectEqual(@as(u32, 0), checked.tables.transitions[1].fill);
    try t.expectEqual(@as(u32, 0), checked.tables.transition_paths[transition.paths.first].fill);

    const accent = [_]f32{0.4};
    const host = try Host.createGraphConstantSidechainBytes(try f.a.dupe(u8, composed), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{});
    var finished = false;
    defer if (!finished) host.cleanup();
    const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
    host.load_ticket = ticket;
    for (0..64) |_| {
        _ = try host.worker.one();
        const result = try host.session.pollLoad(ticket);
        if (result == .pending) continue;
        try t.expect(result == .failed);
        try t.expectEqual(f.music.MusicRuntimeFailureV1.unsupported_capability, result.failed);
        try host.session.acknowledgeLoad(ticket);
        host.load_ticket = null;
        try t.expectEqual(@as(usize, 0), host.actual.counts.bind_attempts);
        try t.expectEqual(@as(usize, 0), host.actual.counts.open_attempts);
        try t.expect(host.bank == null);
        std.debug.print("room-clear-fill: independently valid bank with one reachable step rejected at load, unsupported_capability, provider binds=0 opens=0\n", .{});
        try host.finish();
        finished = true;
        return;
    }
    return error.FillAdmissionDidNotTerminate;
}
