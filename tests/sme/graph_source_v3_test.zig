//! Real create.generateProject -> authored TOML -> sole project parser -> V3.
//! No synthetic graph stands in for the source adapter's positive fixtures.
const std = @import("std");
const create = @import("sme-author-create-scene");
const project = @import("sme-author-project");
const source_graph = @import("sme-author-graph-source-v3");
const voice = @import("bugu_audio").runtime.virtual_voice;
const a = std.testing.allocator;
const names = [_][]const u8{ "dawn", "pursuit", "siege", "aftermath", "fifth", "sixth", "seventh", "eighth" };
const Edge = struct { from: usize, to: usize };
fn base() ![]u8 {
    const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
    var recipe: create.Recipe = .{
        .schema = "bugu.sme.scene-recipe/v2",
        .generation = 81,
        .project_name = "graph-source-test",
        .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 },
        .preview_preset = "two-cycles-v1",
        .scenes = undefined,
    };
    inline for (names[0..4], 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for (stems, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "source parser fixture; no media claim" };
    }
    return create.generateProject(a, &recipe);
}
fn append(out: *std.ArrayList(u8), comptime format: []const u8, args: anytype) !void {
    const bytes = try std.fmt.allocPrint(a, format, args);
    defer a.free(bytes);
    try out.appendSlice(a, bytes);
}
fn rebind(bytes: []const u8) ![]u8 {
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    const platform = parsed.sourceAST().tables.platforms[0];
    const old = std.fmt.bytesToHex(platform.profile_hash, .lower);
    const new = std.fmt.bytesToHex(voice.platformHash(platform), .lower);
    return std.mem.replaceOwned(u8, a, bytes, &old, &new);
}
fn pos(i: usize, count: usize, reorder: bool) usize {
    return if (reorder) count - 1 - i else i;
}
fn fixture(count: usize, initial: usize, edges: []const Edge, reorder: bool) ![]u8 {
    const original = try base();
    defer a.free(original);
    const prefix_end = std.mem.indexOf(u8, original, "[[states]]").?;
    const initial_state = try std.fmt.allocPrint(a, "initial_state=\"{s}\"", .{names[initial]});
    defer a.free(initial_state);
    const prefix = try std.mem.replaceOwned(u8, a, original[0..prefix_end], "initial_state=\"dawn\"", initial_state);
    // Keep formatter allocations local instead of borrowing temporary buffers.
    defer a.free(prefix);
    const initial_segment = try std.fmt.allocPrint(a, "initial_segment=\"segment-{d}-{s}\"", .{ initial, names[initial] });
    defer a.free(initial_segment);
    const changed = try std.mem.replaceOwned(u8, a, prefix, "initial_segment=\"segment-0-dawn\"", initial_segment);
    defer a.free(changed);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, changed);
    for (0..count) |p| {
        const i = pos(p, count, reorder);
        try append(&out, "[[states]]\nid=\"{s}\"\nselector=\"selector-{d}\"\n\n", .{ names[i], i });
    }
    for (0..count) |p| {
        const i = pos(p, count, reorder);
        try append(&out, "[[selectors]]\nid=\"selector-{d}\"\ncandidates={{first={d},count=1}}\n\n", .{ i, pos(i, count, reorder) });
    }
    for (0..count) |p| {
        const i = pos(p, count, reorder);
        try append(&out, "[[candidates]]\nid=\"candidate-{d}\"\nsegment=\"segment-{d}-{s}\"\n\n", .{ i, i, names[i] });
    }
    for (0..count) |p| {
        const i = pos(p, count, reorder);
        try append(&out, "[[segments]]\nid=\"segment-{d}-{s}\"\nstorage=\"streaming\"\nlayers={{first={d},count=1}}\ncues={{first={d},count=2}}\nloop_end=384000\n\n", .{ i, names[i], p, 2 * p });
    }
    const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
    for (0..count) |p| {
        const i = pos(p, count, reorder);
        try append(&out, "[[layers]]\nid=\"layer-{d}\"\nsegment=\"segment-{d}-{s}\"\nsound=\"sound-{d}-{s}\"\n\n", .{ i, i, names[i], i, stems[i % 4] });
    }
    for (0..count) |p| {
        const i = pos(p, count, reorder);
        try append(&out, "[[cues]]\nid=\"entry-{d}\"\nsegment=\"segment-{d}-{s}\"\nkind=\"entry\"\n\n[[cues]]\nid=\"exit-{d}\"\nsegment=\"segment-{d}-{s}\"\nkind=\"exit\"\ntick=3840\ntail_frames=6000\n\n", .{ i, i, names[i], i, i, names[i] });
    }
    try append(&out, "[[fills]]\nid=\"unused-zero-step\"\nsource_exit=\"exit-{d}\"\ntarget_entry=\"entry-{d}\"\nsteps={{first=0,count=0}}\n\n", .{ count - 1, initial });
    for (0..edges.len) |p| {
        const i = pos(p, edges.len, reorder);
        const edge = edges[i];
        // Paths deliberately retain original order when transitions reverse.
        try append(&out, "[[transitions]]\nid=\"edge-{d}\"\nfrom=\"{s}\"\nto=\"{s}\"\nselector=\"selector-{d}\"\nsource_exit=\"exit-{d}\"\ntarget_entry=\"entry-{d}\"\nsync=\"authored_exit_cue\"\ncompatibility=24\nfade_ticks=240\noverlap_frames=6000\npaths={{first={d},count=1}}\n\n", .{ i, names[edge.from], names[edge.to], edge.to, edge.from, edge.to, i });
    }
    for (edges, 0..) |edge, i| try append(&out, "[[transition_paths]]\nid=\"path-{d}\"\ntransition=\"edge-{d}\"\nsource_exit=\"exit-{d}\"\ntarget_entry=\"entry-{d}\"\n\n", .{ i, i, edge.from, edge.to });
    return rebind(out.items);
}
fn projectGraph(bytes: []const u8) !source_graph.Projection {
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    return source_graph.profileV3(parsed.sourceAST(), null);
}
fn rejectChanged(bytes: []const u8, old: []const u8, new: []const u8, expected: anyerror) !void {
    try std.testing.expect(std.mem.indexOf(u8, bytes, old) != null);
    const changed = try std.mem.replaceOwned(u8, a, bytes, old, new);
    defer a.free(changed);
    // Name/table changes legitimately alter the derived platform hash. Repair
    // that in the fixture so rejection tests exercise the intended constraint.
    const bound = try rebind(changed);
    defer a.free(bound);
    try std.testing.expectError(expected, projectGraph(bound));
}
const branch = [_]Edge{ .{ .from = 1, .to = 0 }, .{ .from = 1, .to = 2 } };

test "V3 projects real generated V2 source through explicit new entry and owns results" {
    const bytes = try base();
    defer a.free(bytes);
    const result = try projectGraph(bytes);
    try std.testing.expectEqual(@as(usize, 4), result.state_count);
    try std.testing.expectEqual(@as(usize, 4), result.edge_count);
    try std.testing.expectEqual(@as(usize, 16), result.graph.total_track_count);
    // projectGraph has already freed all parser allocation.
    try std.testing.expectEqualStrings("dawn", result.states[0].author_id.slice());
    try std.testing.expectEqual(@as(u64, 96000), result.states[0].exit_frame);
    try std.testing.expectEqual(@as(usize, 8), result.graph.defaultRoute().route.edge_count);
}
test "V3 real three-state branch has nonzero initial and legal sinks, not a four-ring" {
    const bytes = try fixture(3, 1, &branch, false);
    defer a.free(bytes);
    const result = try projectGraph(bytes);
    try std.testing.expectEqual(@as(usize, 3), result.state_count);
    try std.testing.expectEqual(@as(usize, 2), result.edge_count);
    try std.testing.expectEqualStrings("pursuit", result.states[1].author_id.slice());
    try std.testing.expectEqual(result.states[1].state_id, result.graph.initial_state_id);
    try std.testing.expectEqual(@as(usize, 1), result.graph.defaultRoute().route.edge_count);
    try std.testing.expectEqual(.sink, result.graph.defaultRoute().stop_reason);
    try std.testing.expect(!result.graph.defaultRoute().coverage.covers_all_graph_edges);
    _ = try result.graph.route(&.{ result.states[1].state_id, result.states[2].state_id }, null);
    try std.testing.expectError(error.MissingRouteEdge, result.graph.route(&.{ result.states[1].state_id, result.states[0].state_id, result.states[2].state_id }, null));
}
test "V3 real reordered source preserves stable graph and remaps all associations" {
    const edges = [_]Edge{ .{ .from = 0, .to = 2 }, .{ .from = 1, .to = 0 }, .{ .from = 1, .to = 2 } };
    const first = try fixture(3, 1, &edges, false);
    defer a.free(first);
    const second = try fixture(3, 1, &edges, true);
    defer a.free(second);
    const x = try projectGraph(first);
    const y = try projectGraph(second);
    try std.testing.expect(x.graph.semanticSnapshot().eql(&y.graph.semanticSnapshot()));
    try std.testing.expectEqualStrings("siege", y.states[0].author_id.slice());
    try std.testing.expectEqual(@as(u32, 2), y.edges[0].path_index);
    try std.testing.expectEqual(x.edges[2].id, y.edges[0].id);
    try std.testing.expect(x.graph.initial_state_id != x.edges[0].from);
}
test "V3 real two and eight state sources exercise profile bounds" {
    const two = try fixture(2, 0, &.{.{ .from = 0, .to = 1 }}, false);
    defer a.free(two);
    try std.testing.expectEqual(@as(usize, 2), (try projectGraph(two)).state_count);
    const edges = [_]Edge{ .{ .from = 7, .to = 0 }, .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 2 }, .{ .from = 2, .to = 3 }, .{ .from = 3, .to = 4 }, .{ .from = 4, .to = 5 }, .{ .from = 5, .to = 6 }, .{ .from = 6, .to = 7 } };
    const eight = try fixture(8, 7, &edges, false);
    defer a.free(eight);
    const result = try projectGraph(eight);
    try std.testing.expectEqual(@as(usize, 8), result.state_count);
    try std.testing.expectEqual(@as(usize, 8), result.graph.defaultRoute().route.edge_count);
    try std.testing.expect(result.graph.defaultRoute().coverage.covers_all_graph_edges);
}
test "V3 source rejects shape ranges unsupported semantics and unused bad media" {
    const bytes = try fixture(3, 1, &branch, false);
    defer a.free(bytes);
    const invalid = error.InvalidGraphSourceV3;
    try rejectChanged(bytes, "[[buses]]", "[[buses]]\nid=\"extra\"\n\n[[buses]]", invalid);
    try rejectChanged(bytes, "layers={first=0,count=1}", "layers={first=0,count=0}", invalid);
    try rejectChanged(bytes, "layers={first=0,count=1}", "layers={first=0,count=5}", invalid);
    try rejectChanged(bytes, "layers={first=1,count=1}", "layers={first=0,count=1}", invalid);
    try rejectChanged(bytes, "layers={first=0,count=1}", "layers={first=4294967295,count=1}", invalid);
    try rejectChanged(bytes, "cues={first=0,count=2}", "cues={first=5,count=2}", invalid);
    try rejectChanged(bytes, "candidates={first=0,count=1}", "candidates={first=1,count=1}", invalid);
    try rejectChanged(bytes, "paths={first=0,count=1}", "paths={first=1,count=1}", invalid);
    try rejectChanged(bytes, "sound=\"sound-1-bass\"", "sound=\"sound-0-harmony\"", invalid);
    try rejectChanged(bytes, "id=\"sound-15-percussion\"", "id=\"sound-15-percussion\"\nsample_rate_hz=44100", invalid);
    try rejectChanged(bytes, "id=\"selector-0\"", "id=\"selector-0\"\nkind=\"weighted_random\"", invalid);
    try rejectChanged(bytes, "id=\"edge-0\"", "id=\"edge-0\"\nfallback=\"next_boundary\"", invalid);
    try rejectChanged(bytes, "id=\"path-0\"", "id=\"path-0\"\nfill=\"unused-zero-step\"", invalid);
    try rejectChanged(bytes, "max_bank_bytes=16777216", "max_bank_bytes=33554432", invalid);
    try rejectChanged(bytes, "id=\"candidate-0\"", "id=\"candidate-0\"\nweight=2", invalid);
    try rejectChanged(bytes, "id=\"layer-0\"", "id=\"layer-0\"\nsource_start=1", invalid);
    try rejectChanged(bytes, "id=\"layer-0\"", "id=\"layer-0\"\ngain_db=-0.5", invalid);
    try rejectChanged(bytes, "id=\"path-0\"", "id=\"path-0\"\nhandoff=\"hard_cut\"", invalid);
    try rejectChanged(bytes, "fade_ticks=240", "fade_ticks=120", invalid);
    try rejectChanged(bytes, "loop_end=384000", "loop_end=100000", invalid);
    try rejectChanged(bytes, "tick=3840", "tick=4000", invalid);
    try rejectChanged(bytes, "initial_segment=\"segment-1-pursuit\"", "initial_segment=\"segment-0-dawn\"", invalid);
    try rejectChanged(bytes, "steps={first=0,count=0}", "steps={first=1,count=0}", invalid);
    try rejectChanged(bytes, "id=\"unused-zero-step\"", "id=\"arbitrary-fill\"", invalid);
    try rejectChanged(bytes, "[[fills]]", "[[parameters]]\nid=\"hidden-logic\"\n\n[[fills]]", invalid);
}

test "V3 real source rejects self parallel unreachable and out-of-profile counts" {
    const self = try fixture(2, 0, &.{ .{ .from = 0, .to = 0 }, .{ .from = 0, .to = 1 } }, false);
    defer a.free(self);
    try std.testing.expectError(error.SelfEdge, projectGraph(self));
    const parallel = try fixture(2, 0, &.{ .{ .from = 0, .to = 1 }, .{ .from = 0, .to = 1 } }, false);
    defer a.free(parallel);
    try std.testing.expectError(error.DuplicateEdgePair, projectGraph(parallel));
    const isolated = try fixture(3, 0, &.{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 0 } }, false);
    defer a.free(isolated);
    try std.testing.expectError(error.UnreachableState, projectGraph(isolated));
    const one = try fixture(1, 0, &.{.{ .from = 0, .to = 0 }}, false);
    defer a.free(one);
    try std.testing.expectError(error.InvalidGraphSourceV3, projectGraph(one));
    const empty_edges = try fixture(2, 0, &.{}, false);
    defer a.free(empty_edges);
    try std.testing.expectError(error.InvalidGraphSourceV3, projectGraph(empty_edges));
    const nine_edges = try fixture(4, 0, &.{ .{ .from = 0, .to = 1 }, .{ .from = 0, .to = 2 }, .{ .from = 0, .to = 3 }, .{ .from = 1, .to = 0 }, .{ .from = 1, .to = 2 }, .{ .from = 1, .to = 3 }, .{ .from = 2, .to = 0 }, .{ .from = 2, .to = 1 }, .{ .from = 2, .to = 3 } }, false);
    defer a.free(nine_edges);
    try std.testing.expectError(error.InvalidGraphSourceV3, projectGraph(nine_edges));
}
test "V3 cannot repair invalid original platform hash or ignore association errors" {
    const bytes = try fixture(3, 1, &branch, false);
    defer a.free(bytes);
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    const hex = std.fmt.bytesToHex(parsed.sourceAST().tables.platforms[0].profile_hash, .lower);
    const corrupt = try std.mem.replaceOwned(u8, a, bytes, &hex, "0000000000000000000000000000000000000000000000000000000000000000");
    defer a.free(corrupt);
    var invalid = try project.parse(a, corrupt);
    defer invalid.deinit();
    var diagnostic: source_graph.Diagnostic = .{};
    try std.testing.expectError(error.InvalidGraphSourceV3, source_graph.profileV3(invalid.sourceAST(), &diagnostic));
    try std.testing.expectEqualStrings("invalid_platform_hash", diagnostic.code);
    try std.testing.expectEqualStrings("profile_hash", diagnostic.field);
    // Successful projection resets a reused diagnostic.
    _ = try source_graph.profileV3(parsed.sourceAST(), &diagnostic);
    try std.testing.expectEqualStrings("", diagnostic.code);
    try rejectChanged(bytes, "source_exit=\"exit-1\"", "source_exit=\"exit-0\"", error.InvalidGraphSourceV3);
    try rejectChanged(bytes, "transition=\"edge-0\"", "transition=\"edge-1\"", error.InvalidGraphSourceV3);
    try rejectChanged(bytes, "id=\"layer-0\"\nsegment=\"segment-0-dawn\"", "id=\"layer-0\"\nsegment=\"segment-1-pursuit\"", error.InvalidGraphSourceV3);
    try rejectChanged(bytes, "id=\"entry-0\"\nsegment=\"segment-0-dawn\"", "id=\"entry-0\"\nsegment=\"segment-1-pursuit\"", error.InvalidGraphSourceV3);
    try rejectChanged(bytes, "source_exit=\"exit-2\"", "source_exit=\"entry-2\"", error.InvalidGraphSourceV3);
}
test "V3 keeps sole parser reference and grammar rejection before projection" {
    const bytes = try fixture(3, 1, &branch, false);
    defer a.free(bytes);
    const unknown = try std.mem.replaceOwned(u8, a, bytes, "to=\"dawn\"", "to=\"deleted-state\"");
    defer a.free(unknown);
    try std.testing.expectError(error.InvalidReference, project.parse(a, unknown));
    const dangling = try std.mem.replaceOwned(u8, a, bytes, "source_exit=\"exit-2\"", "source_exit=\"deleted-cue\"");
    defer a.free(dangling);
    try std.testing.expectError(error.InvalidReference, project.parse(a, dangling));
    const unknown_field = try std.mem.replaceOwned(u8, a, bytes, "id=\"dawn\"", "id=\"dawn\"\nunrecognized_reference=\"siege\"");
    defer a.free(unknown_field);
    try std.testing.expectError(error.UnknownField, project.parse(a, unknown_field));
}
test "V3 source requires the grammar-compatible inert sentinel" {
    const bytes = try fixture(3, 1, &branch, false);
    defer a.free(bytes);
    const start = std.mem.indexOf(u8, bytes, "[[fills]]").?;
    const end = start + std.mem.indexOf(u8, bytes[start..], "[[transitions]]").?;
    const no_fill = try std.mem.concat(a, u8, &.{ bytes[0..start], bytes[end..] });
    defer a.free(no_fill);
    const bound = try rebind(no_fill);
    defer a.free(bound);
    try std.testing.expectError(error.InvalidGraphSourceV3, projectGraph(bound));
}

test "V3 checks retained inactive source import declarations and rejects hidden marker semantics" {
    const bytes = try fixture(3, 1, &branch, false);
    defer a.free(bytes);
    const imported = try std.mem.replaceOwned(u8, a, bytes, "id=\"sound-15-percussion\"", "id=\"sound-15-percussion\"\nsource_import={version=1,source_hash=\"1111111111111111111111111111111111111111111111111111111111111111\",source_rate_hz=48000,source_layout=\"mono\",source_channel_mask=4,loop={start=0,end=384000}}\n");
    defer a.free(imported);
    const rebound = try rebind(imported);
    defer a.free(rebound);
    _ = try projectGraph(rebound);
    try rejectChanged(rebound, "source_rate_hz=48000", "source_rate_hz=44100", error.InvalidGraphSourceV3);
    try rejectChanged(rebound, "end=384000", "end=384001", error.InvalidGraphSourceV3);
    try rejectChanged(rebound, "source_channel_mask=4", "source_channel_mask=3", error.InvalidGraphSourceV3);
    try rejectChanged(rebound, "loop={start=0,end=384000}", "markers=[{id=42,kind=\"cue\",source_frame=1,target=\"exit-0\"}],loop={start=0,end=384000}", error.InvalidGraphSourceV3);
}
