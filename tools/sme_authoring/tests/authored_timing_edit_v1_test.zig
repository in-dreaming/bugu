//! Native source transaction tests: real tempo Map, no media decode/runtime.
const std = @import("std");
const creator = @import("sme-author-create-scene");
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const timing = @import("sme-author-authored-timing-edit-v1");
const edge = @import("sme-author-graph-edge-edit-v3");
const source = @import("sme-author-authored-scene-source-v1");
const policy = "{\"schema\":\"bugu.sme.authored-scene-policy/v1\",\"max_regions\":8,\"max_source_frames\":384000}";
const Fixture = struct { bytes: []const u8, action: timing.Action, frames: u64 };
fn fixture(a: std.mem.Allocator, second: bool) !Fixture {
    var recipe: creator.Recipe = .{ .schema = creator.constant_recipe_schema, .profile = "bounded-directed-constant-tempo/v1", .bpm = 120, .generation = 1, .project_name = "authored-edit", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
    inline for ([_][]const u8{ "dawn", "pursuit", "siege", "aftermath" }, 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for ([_][]const u8{ "harmony", "bass", "motif", "percussion" }, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "synthetic" };
    }
    var text = try creator.generateProject(a, &recipe);
    const bpms: []const u32 = if (second) &.{ 120000, 125000, 150000, 120000 } else &.{ 120000, 150000, 120000 };
    const frames: u64 = if (second) 360960 else 268800;
    text = try std.mem.replaceOwned(u8, a, text, "loop_end=384000", try std.fmt.allocPrint(a, "loop_end={d}", .{frames}));
    text = try std.mem.replaceOwned(u8, a, text, "loop_end_tick=15360", try std.fmt.allocPrint(a, "loop_end_tick={d}", .{bpms.len * 3840}));
    text = try std.mem.replaceOwned(u8, a, text, "spans={first=0,count=1}", try std.fmt.allocPrint(a, "spans={{first=0,count={d}}}", .{bpms.len}));
    text = try std.mem.replaceOwned(u8, a, text, "tick=3840\n", if (second) "tick=13440\n" else "tick=9600\n");
    var spans: std.ArrayList(u8) = .empty;
    for (bpms, 0..) |bpm, i| try spans.appendSlice(a, try std.fmt.allocPrint(a, "[[tempo_spans]]\nid=\"region-{d}\"\nstart_tick={d}\nend_tick={d}\nstart_milli_bpm={d}\nend_milli_bpm={d}\n", .{ i, i * 3840, (i + 1) * 3840, bpm, bpm }));
    const start = std.mem.indexOf(u8, text, "[[tempo_spans]]").?;
    const end = start + std.mem.indexOf(u8, text[start..], "[[sounds]]").?;
    text = try std.fmt.allocPrint(a, "{s}{s}\n{s}", .{ text[0..start], spans.items, text[end..] });
    var parsed = try project.parse(a, text);
    defer parsed.deinit();
    const ast = parsed.sourceAST();
    const baseline = try source.projectTiming(a, ast, .{}, null);
    try std.testing.expectEqual(frames, baseline.loop_frames);
    const exits = try a.alloc(timing.ExitCue, 4);
    const transitions = try a.alloc(timing.Transition, 4);
    var exit_count: usize = 0;
    var transition_count: usize = 0;
    var tempo_id: []const u8 = "";
    for (ast.authors) |record| switch (record.table) {
        .tempos => tempo_id = record.id,
        .cues => if (ast.tables.cues[record.index].kind == .exit) {
            exits[exit_count] = .{ .id = try a.dupe(u8, record.id), .tick = 13440 };
            exit_count += 1;
        },
        .transitions => {
            transitions[transition_count] = .{ .id = try a.dupe(u8, record.id), .fade_ticks = 240 };
            transition_count += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 4), exit_count);
    try std.testing.expectEqual(@as(usize, 4), transition_count);
    return .{ .bytes = text, .frames = frames, .action = .{ .tempo_id = try a.dupe(u8, tempo_id), .loop_end_tick = 15360, .regions = if (second) &.{
        .{ .id = "r-first", .start_tick = 0, .end_tick = 3840, .milli_bpm = 120000 }, .{ .id = "r-middle-a", .start_tick = 3840, .end_tick = 7680, .milli_bpm = 150000 }, .{ .id = "r-middle-b", .start_tick = 7680, .end_tick = 11520, .milli_bpm = 125000 }, .{ .id = "r-last", .start_tick = 11520, .end_tick = 15360, .milli_bpm = 120000 },
    } else &.{ .{ .id = "r-first", .start_tick = 0, .end_tick = 3840, .milli_bpm = 120000 }, .{ .id = "r-middle", .start_tick = 3840, .end_tick = 11520, .milli_bpm = 300000 }, .{ .id = "r-last", .start_tick = 11520, .end_tick = 15360, .milli_bpm = 120000 } }, .exit_cues = exits, .transitions = transitions } };
}
fn request(bytes: []const u8) timing.Request {
    return .{ .expected_source_sha256 = edge.digest(bytes), .expected_policy_sha256 = edge.digest(policy) };
}
test "authored timing two different curves retain media frames and commit one undo unit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |second| {
        const f = try fixture(a, second);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, f.bytes);
        defer doc.deinit();
        const initial = doc.revision;
        try std.testing.expect(try timing.apply(a, &doc, initial, policy, request(doc.source()), f.action, 64 * 1024));
        try std.testing.expectEqual(initial + 1, doc.revision);
        var parsed = try project.parse(a, doc.source());
        defer parsed.deinit();
        const actual = try source.projectTiming(a, parsed.sourceAST(), .{}, null);
        try std.testing.expectEqual(f.frames, actual.loop_frames);
        try std.testing.expectEqual(@as(u64, 15360), actual.loop_ticks);
        const changed = try a.dupe(u8, doc.source());
        try std.testing.expect(try doc.undo(doc.revision));
        try std.testing.expectEqualStrings(f.bytes, doc.source());
        try std.testing.expect(!doc.canUndo());
        try std.testing.expect(doc.canRedo());
        try std.testing.expect(try doc.redo(doc.revision));
        try std.testing.expectEqualStrings(changed, doc.source());
    }
}
test "authored timing invalid duration leaves revision source undo and redo unchanged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try fixture(a, false);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, f.bytes);
    defer doc.deinit();
    try std.testing.expect(try timing.apply(a, &doc, doc.revision, policy, request(doc.source()), f.action, 64 * 1024));
    try std.testing.expect(try doc.undo(doc.revision));
    const revision = doc.revision;
    const undo = doc.canUndo();
    const redo = doc.canRedo();
    var invalid = f.action;
    const regions = try a.dupe(timing.Region, invalid.regions);
    regions[1].milli_bpm = 150000;
    invalid.regions = regions;
    // The real source validator rejects source-loop/media disagreement first.
    try std.testing.expectError(error.InvalidGraphSourceV3, timing.apply(a, &doc, revision, policy, request(doc.source()), invalid, 64 * 1024));
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expectEqualStrings(f.bytes, doc.source());
    try std.testing.expectEqual(undo, doc.canUndo());
    try std.testing.expectEqual(redo, doc.canRedo());
}
test "authored timing exact identity coverage and stale bindings fail before document commit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try fixture(a, false);
    var invalid = f.action;
    invalid.exit_cues = invalid.exit_cues[0..3];
    try std.testing.expectError(error.InvalidAuthoredTimingEdit, timing.candidate(a, f.bytes, policy, request(f.bytes), invalid, 64 * 1024));
    invalid = f.action;
    const exits = try a.dupe(timing.ExitCue, invalid.exit_cues);
    exits[1] = exits[0];
    invalid.exit_cues = exits;
    try std.testing.expectError(error.InvalidAuthoredTimingEdit, timing.candidate(a, f.bytes, policy, request(f.bytes), invalid, 64 * 1024));
    var stale = request(f.bytes);
    stale.expected_source_sha256[0] ^= 1;
    try std.testing.expectError(error.StaleGraphSource, timing.candidate(a, f.bytes, policy, stale, f.action, 64 * 1024));
}
