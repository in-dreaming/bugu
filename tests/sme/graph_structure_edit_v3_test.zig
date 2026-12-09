//! Authenticated V3 source structure transactions: identities, preservation,
//! graph guards, ordinary Document history and allocation failure atomicity.
const std = @import("std");
const edit = @import("sme-author-graph-structure-edit-v3");
const edge = @import("sme-author-graph-edge-edit-v3");
const fields = @import("sme-author-source-edit");
const create = @import("sme-author-create-scene");
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const graph = @import("sme-author-graph-source-v3");
const wire = @import("sme-scene-graph-artifact-v3");
const a = std.testing.allocator;
const io = std.testing.io;
const policy = wire.canonical_policy;
const split: edit.Action = .{ .split_state = .{ .state = "dawn", .layer = "layer-1-bass", .new_state = "quiet", .new_edge = "dawn-quiet" } };
const merge: edit.Action = .{ .merge_state = .{ .state = "quiet", .expected_predecessor = "dawn", .expected_edge = "dawn-quiet" } };
const add: edit.Action = .{ .add_edge = .{ .edge = "dawn-siege", .from = "dawn", .to = "siege" } };
fn source() ![]u8 {
    const names = [_][]const u8{ "dawn", "pursuit", "siege", "aftermath" };
    const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
    var recipe: create.Recipe = .{
        .schema = "bugu.sme.scene-recipe/v2",
        .generation = 81,
        .project_name = "v3-edge-edit",
        .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 },
        .preview_preset = "two-cycles-v1",
        .scenes = undefined,
    };
    inline for (names, 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for (stems, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "fixture only; no media read" };
    }
    return create.generateProject(a, &recipe);
}
fn request(bytes: []const u8) edit.Request {
    return .{ .expected_source_sha256 = edit.digest(bytes), .expected_policy_sha256 = edit.digest(policy) };
}
fn load(root: std.Io.Dir, bytes: []const u8) !work.Document {
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = bytes });
    return work.Document.load(a, io, root, 1, .{});
}
fn apply(doc: *work.Document, op: edit.Action) !bool {
    return edit.apply(a, doc, doc.revision, policy, request(doc.source()), op, doc.limits.source_bytes, null);
}
const State = struct {
    bytes: []u8,
    revision: u64,
    undo: usize,
    redo: usize,
    undo_bytes: usize,
    redo_bytes: usize,
    dirty: bool,
    fn capture(doc: *const work.Document) !State {
        return .{ .bytes = try a.dupe(u8, doc.source()), .revision = doc.revision, .undo = doc.undo_history.len, .redo = doc.redo_history.len, .undo_bytes = doc.undo_history.bytes, .redo_bytes = doc.redo_history.bytes, .dirty = doc.dirty() };
    }
    fn deinit(self: State) void {
        a.free(self.bytes);
    }
    fn unchanged(self: State, doc: *const work.Document) !void {
        try std.testing.expectEqualStrings(self.bytes, doc.source());
        try std.testing.expectEqual(self.revision, doc.revision);
        try std.testing.expectEqual(self.undo, doc.undo_history.len);
        try std.testing.expectEqual(self.redo, doc.redo_history.len);
        try std.testing.expectEqual(self.undo_bytes, doc.undo_history.bytes);
        try std.testing.expectEqual(self.redo_bytes, doc.redo_history.bytes);
        try std.testing.expectEqual(self.dirty, doc.dirty());
    }
};
fn readyRedo(doc: *work.Document) ![]u8 {
    const redo = try std.mem.concat(a, u8, &.{ doc.source(), "\n# retained redo bytes\n" });
    errdefer a.free(redo);
    _ = try doc.replace(doc.revision, redo);
    _ = try doc.undo(doc.revision);
    try std.testing.expect(doc.canRedo());
    return redo;
}
fn reject(doc: *work.Document, op: edit.Action, expected: anyerror) !void {
    const old = try State.capture(doc);
    defer old.deinit();
    try std.testing.expectError(expected, apply(doc, op));
    try old.unchanged(doc);
}
fn replaceRecord(bytes: []const u8, record: fields.Record, old: []const u8, new: []const u8) ![]u8 {
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    const span = try fields.recordSpan(&parsed, record);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes[span.start..span.end], old));
    const changed = try std.mem.replaceOwned(u8, a, bytes[span.start..span.end], old, new);
    defer a.free(changed);
    return std.mem.concat(a, u8, &.{ bytes[0..span.start], changed, bytes[span.end..] });
}
fn projection(doc: *work.Document) !graph.Projection {
    var p = try project.parse(a, doc.source());
    defer p.deinit();
    return graph.profileV3(p.sourceAST(), null);
}
fn preserveMediaAndLayers(before: []const u8, after: []const u8) !void {
    var old = try project.parse(a, before);
    defer old.deinit();
    var next = try project.parse(a, after);
    defer next.deinit();
    const x = old.sourceAST();
    const y = next.sourceAST();
    try std.testing.expectEqual(x.tables.layers.len, y.tables.layers.len);
    try std.testing.expectEqual(@as(usize, 16), y.tables.sounds.len);
    for (x.authors) |author| {
        if (author.table == .layers) {
            const li = y.lookup(.layers, author.id).?;
            var expected = x.tables.layers[author.index];
            const actual = y.tables.layers[li];
            expected.key.name = actual.key.name;
            expected.segment = actual.segment;
            try std.testing.expectEqualDeep(expected, actual);
            try std.testing.expectEqualStrings(try edge.authorId(x, .sounds, expected.sound), try edge.authorId(y, .sounds, actual.sound));
        }
        if (author.table == .sounds) {
            const old_span = try fields.recordSpan(&old, .{ .table = .sounds, .id = author.id });
            const new_span = try fields.recordSpan(&next, .{ .table = .sounds, .id = author.id });
            try std.testing.expectEqualStrings(before[old_span.start..old_span.end], after[new_span.start..new_span.end]);
        }
    }
    var platform = x.tables.platforms[0];
    platform.key.name = y.tables.platforms[0].key.name;
    platform.profile_hash = y.tables.platforms[0].profile_hash;
    try std.testing.expectEqualDeep(platform, y.tables.platforms[0]);
}
fn cycle(doc: *work.Document, op: edit.Action) !void {
    const before = try a.dupe(u8, doc.source());
    defer a.free(before);
    const revision = doc.revision;
    const undo_count = doc.undo_history.len;
    try std.testing.expect(try apply(doc, op));
    try std.testing.expectEqual(revision + 1, doc.revision);
    try std.testing.expectEqual(undo_count + 1, doc.undo_history.len);
    const after = try a.dupe(u8, doc.source());
    defer a.free(after);
    _ = try projection(doc);
    try std.testing.expect(try doc.undo(doc.revision));
    try std.testing.expectEqualStrings(before, doc.source());
    try std.testing.expect(try doc.redo(doc.revision));
    try std.testing.expectEqualStrings(after, doc.source());
}

test "V3 split and merge move actual gain-bearing tracks and preserve all retained media with exact history" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const generated = try source();
    defer a.free(generated);
    const gain = try replaceRecord(generated, .{ .table = .layers, .id = "layer-1-bass" }, "gain_db=0", "gain_db=-17 # keep -17");
    defer a.free(gain);
    const before = try replaceRecord(gain, .{ .table = .candidates, .id = "candidate-0-dawn" }, "segment=", "authored_order=73\nsegment=");
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    try cycle(&doc, split);
    const result = try projection(&doc);
    try std.testing.expectEqual(@as(usize, 5), result.state_count);
    try std.testing.expectEqual(@as(usize, 5), result.edge_count);
    var parsed = try project.parse(a, doc.source());
    defer parsed.deinit();
    const ast = parsed.sourceAST();
    const li = ast.lookup(.layers, "layer-1-bass").?;
    try std.testing.expectEqual(ast.lookup(.segments, "quiet-segment").?, ast.tables.layers[li].segment);
    try std.testing.expectEqual(@as(f32, -17), ast.tables.layers[li].gain_db);
    try std.testing.expectEqual(@as(u32, 73), ast.tables.candidates[ast.lookup(.candidates, "quiet-candidate").?].authored_order);
    try preserveMediaAndLayers(before, doc.source());
    try cycle(&doc, merge);
    try preserveMediaAndLayers(before, doc.source());
    try std.testing.expectEqual(@as(usize, 4), (try projection(&doc)).state_count);
    try std.testing.expect(std.mem.indexOf(u8, doc.source(), "id=\"quiet\"") == null);
}

test "V3 edge add remove preserve authored records and full graph connectivity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    try cycle(&doc, add);
    try preserveMediaAndLayers(before, doc.source());
    try cycle(&doc, .{ .remove_edge = .{ .edge = "dawn-siege", .expected_from = "dawn", .expected_to = "siege" } });
    try std.testing.expectEqual(@as(usize, 4), (try projection(&doc)).edge_count);
    try cycle(&doc, .{ .remove_edge = .{ .edge = "edge-3-aftermath", .expected_from = "aftermath", .expected_to = "dawn" } });
    try std.testing.expectEqual(@as(usize, 3), (try projection(&doc)).edge_count);
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    try reject(&doc, .{ .remove_edge = .{ .edge = "edge-0-dawn", .expected_from = "dawn", .expected_to = "pursuit" } }, error.UnreachableState);
}

test "V3 edge self duplicate endpoint membership and unknown identities are atomic negatives" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    try reject(&doc, .{ .add_edge = .{ .edge = "self", .from = "dawn", .to = "dawn" } }, error.SelfEdge);
    try reject(&doc, .{ .add_edge = .{ .edge = "duplicate", .from = "dawn", .to = "pursuit" } }, error.DuplicateEdgePair);
    try reject(&doc, .{ .add_edge = .{ .edge = "unknown", .from = "absent", .to = "pursuit" } }, error.UnknownRecord);
    try reject(&doc, .{ .remove_edge = .{ .edge = "edge-0-dawn", .expected_from = "siege", .expected_to = "pursuit" } }, error.UnexpectedEdgeMembership);
    try reject(&doc, .{ .remove_edge = .{ .edge = "absent", .expected_from = "dawn", .expected_to = "pursuit" } }, error.UnknownRecord);
    _ = try doc.redo(doc.revision);
    try std.testing.expectEqualStrings(redo, doc.source());
}

test "V3 split bounds source membership and global generated identity collisions reject atomically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    var op = split.split_state;
    op.layer = "layer-4-harmony";
    try reject(&doc, .{ .split_state = op }, error.UnexpectedLayerSegment);
    op = split.split_state;
    op.new_state = "9bad";
    try reject(&doc, .{ .split_state = op }, error.InvalidAuthorId);
    op = split.split_state;
    op.new_state = "this-name-has-more-than-thirty-two-letters";
    try reject(&doc, .{ .split_state = op }, error.InvalidAuthorId);
    op = split.split_state;
    op.new_state = "music";
    try reject(&doc, .{ .split_state = op }, error.DuplicateRecord);
    op = split.split_state;
    op.new_edge = "quiet-entry";
    try reject(&doc, .{ .split_state = op }, error.DuplicateRecord);
    op = split.split_state;
    op.new_edge = "layer-0-harmony";
    try reject(&doc, .{ .split_state = op }, error.DuplicateRecord);
    op = split.split_state;
    op.layer = "absent";
    try reject(&doc, .{ .split_state = op }, error.UnknownRecord);
    try cycle(&doc, split);
    try reject(&doc, .{ .split_state = .{ .state = "quiet", .layer = "layer-1-bass", .new_state = "empty", .new_edge = "quiet-empty" } }, error.LastSceneTrack);
}

test "V3 merge requires noninitial leaf unique incoming exact predecessor and bounded tracks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    try reject(&doc, .{ .merge_state = .{ .state = "dawn", .expected_predecessor = "aftermath", .expected_edge = "edge-3-aftermath" } }, error.InitialStateCannotMerge);
    try reject(&doc, .{ .merge_state = .{ .state = "pursuit", .expected_predecessor = "dawn", .expected_edge = "edge-0-dawn" } }, error.MergeRequiresLeaf);
    try cycle(&doc, split);
    var op = merge.merge_state;
    op.expected_predecessor = "pursuit";
    try reject(&doc, .{ .merge_state = op }, error.UnexpectedEdgeMembership);
    try cycle(&doc, .{ .add_edge = .{ .edge = "pursuit-quiet", .from = "pursuit", .to = "quiet" } });
    try reject(&doc, merge, error.UnexpectedEdgeMembership);
    try cycle(&doc, .{ .remove_edge = .{ .edge = "pursuit-quiet", .expected_from = "pursuit", .expected_to = "quiet" } });
    try cycle(&doc, .{ .remove_edge = .{ .edge = "edge-3-aftermath", .expected_from = "aftermath", .expected_to = "dawn" } });
    try reject(&doc, .{ .merge_state = .{ .state = "aftermath", .expected_predecessor = "siege", .expected_edge = "edge-2-siege" } }, error.SceneTrackLimit);
}

fn stripTrack(bytes: []const u8, layer: []const u8, segment: []const u8, sound: []const u8) ![]u8 {
    var p = try project.parse(a, bytes);
    defer p.deinit();
    return fields.removeTrackCandidate(a, &p, .{ .layer = layer, .expected_segment = segment, .expected_sound = sound }, project.source_byte_limit);
}
fn fewerTracks() ![]u8 {
    var bytes = try source();
    errdefer a.free(bytes);
    const removals = .{
        .{ "layer-2-motif", "segment-0-dawn", "sound-2-motif" },        .{ "layer-3-percussion", "segment-0-dawn", "sound-3-percussion" },
        .{ "layer-6-motif", "segment-1-pursuit", "sound-6-motif" },     .{ "layer-7-percussion", "segment-1-pursuit", "sound-7-percussion" },
        .{ "layer-10-motif", "segment-2-siege", "sound-10-motif" },     .{ "layer-11-percussion", "segment-2-siege", "sound-11-percussion" },
        .{ "layer-14-motif", "segment-3-aftermath", "sound-14-motif" }, .{ "layer-15-percussion", "segment-3-aftermath", "sound-15-percussion" },
    };
    inline for (removals) |item| {
        const next = try stripTrack(bytes, item[0], item[1], item[2]);
        a.free(bytes);
        bytes = next;
    }
    return bytes;
}
fn swapRecords(bytes: []const u8, first: fields.Record, second: fields.Record) ![]u8 {
    var p = try project.parse(a, bytes);
    defer p.deinit();
    const x = try fields.recordSpan(&p, first);
    const y = try fields.recordSpan(&p, second);
    try std.testing.expect(x.end <= y.start);
    return std.mem.concat(a, u8, &.{ bytes[0..x.start], bytes[y.start..y.end], bytes[x.end..y.start], bytes[x.start..x.end], bytes[y.end..] });
}

test "V3 merge existing earlier table state remaps metadata initial theme nonindex order and original layer identities" {
    var bytes = try fewerTracks();
    defer a.free(bytes);
    const swaps = .{
        .{ fields.Record{ .table = .states, .id = "dawn" }, fields.Record{ .table = .states, .id = "pursuit" } },
        .{ fields.Record{ .table = .segments, .id = "segment-0-dawn" }, fields.Record{ .table = .segments, .id = "segment-1-pursuit" } },
        .{ fields.Record{ .table = .transitions, .id = "edge-0-dawn" }, fields.Record{ .table = .transitions, .id = "edge-3-aftermath" } },
    };
    inline for (swaps) |items| {
        const next = try swapRecords(bytes, items[0], items[1]);
        a.free(bytes);
        bytes = next;
    }
    const custom = try replaceRecord(bytes, .{ .table = .transitions, .id = "edge-2-siege" }, "authored_order=2", "authored_order=87");
    defer a.free(custom);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, custom);
    defer doc.deinit();
    try cycle(&doc, add);
    try cycle(&doc, .{ .remove_edge = .{ .edge = "edge-1-pursuit", .expected_from = "pursuit", .expected_to = "siege" } });
    const before = try a.dupe(u8, doc.source());
    defer a.free(before);
    try cycle(&doc, .{ .merge_state = .{ .state = "pursuit", .expected_predecessor = "dawn", .expected_edge = "edge-0-dawn" } });
    try preserveMediaAndLayers(before, doc.source());
    var p = try project.parse(a, doc.source());
    defer p.deinit();
    const ast = p.sourceAST();
    try std.testing.expectEqualStrings("dawn", try edge.authorId(ast, .states, ast.metadata.initial_state));
    try std.testing.expectEqualStrings("segment-0-dawn", try edge.authorId(ast, .segments, ast.tables.themes[0].initial_segment));
    try std.testing.expectEqual(@as(u32, 87), ast.tables.transitions[ast.lookup(.transitions, "edge-2-siege").?].authored_order);
    try std.testing.expectEqual(@as(usize, 3), (try projection(&doc)).state_count);
}

test "V3 merge only rebinds deleted exit of inert fill and refuses active fill semantics" {
    const bytes = try fewerTracks();
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, bytes);
    defer doc.deinit();
    try cycle(&doc, .{ .remove_edge = .{ .edge = "edge-3-aftermath", .expected_from = "aftermath", .expected_to = "dawn" } });
    try cycle(&doc, .{ .merge_state = .{ .state = "aftermath", .expected_predecessor = "siege", .expected_edge = "edge-2-siege" } });
    var p = try project.parse(a, doc.source());
    defer p.deinit();
    try std.testing.expectEqualStrings("exit-2-siege", try edge.authorId(p.sourceAST(), .cues, p.sourceAST().tables.fills[0].source_exit));
    const bad = try replaceRecord(bytes, .{ .table = .fills, .id = "unused-zero-step" }, "steps={first=0,count=0}", "steps={first=0,count=1}");
    defer a.free(bad);
    _ = try doc.replace(doc.revision, bad);
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    try reject(&doc, split, error.InvalidGraphSourceV3);
}

test "V3 structural limits remain eight states eight edges and retained sixteen sounds" {
    const bytes = try source();
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, bytes);
    defer doc.deinit();
    const operations = .{
        edit.SplitState{ .state = "dawn", .layer = "layer-0-harmony", .new_state = "a", .new_edge = "to-a" },
        edit.SplitState{ .state = "dawn", .layer = "layer-1-bass", .new_state = "b", .new_edge = "to-b" },
        edit.SplitState{ .state = "dawn", .layer = "layer-2-motif", .new_state = "c", .new_edge = "to-c" },
        edit.SplitState{ .state = "pursuit", .layer = "layer-4-harmony", .new_state = "d", .new_edge = "to-d" },
    };
    inline for (operations) |op| try cycle(&doc, .{ .split_state = op });
    const result = try projection(&doc);
    try std.testing.expectEqual(@as(usize, 8), result.state_count);
    try std.testing.expectEqual(@as(usize, 8), result.edge_count);
    try reject(&doc, .{ .split_state = .{ .state = "pursuit", .layer = "layer-5-bass", .new_state = "e", .new_edge = "to-e" } }, error.GraphStateLimit);
    try reject(&doc, add, error.GraphEdgeLimit);
    try preserveMediaAndLayers(bytes, doc.source());
}

test "V3 structure rejects stale source policy revision legacy policy without consuming redo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try source();
    defer a.free(bytes);
    var doc = try load(tmp.dir, bytes);
    defer doc.deinit();
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    const old = try State.capture(&doc);
    defer old.deinit();
    var req = request(bytes);
    req.expected_source_sha256[0] ^= 1;
    try std.testing.expectError(error.StaleGraphSource, edit.apply(a, &doc, doc.revision, policy, req, split, doc.limits.source_bytes, null));
    try old.unchanged(&doc);
    req = request(bytes);
    req.expected_policy_sha256[0] ^= 1;
    try std.testing.expectError(error.StaleGraphPolicy, edit.apply(a, &doc, doc.revision, policy, req, split, doc.limits.source_bytes, null));
    try old.unchanged(&doc);
    try std.testing.expectError(error.StaleRevision, edit.apply(a, &doc, doc.revision - 1, policy, request(bytes), split, doc.limits.source_bytes, null));
    try old.unchanged(&doc);
    for ([_][]const u8{ "scene-author/v1", "scene-author/v2" }) |legacy| {
        const invalid = try std.mem.replaceOwned(u8, a, policy, "scene-author/v3", legacy);
        defer a.free(invalid);
        req = request(bytes);
        req.expected_policy_sha256 = edit.digest(invalid);
        try std.testing.expectError(error.UnsupportedVersion, edit.apply(a, &doc, doc.revision, invalid, req, split, doc.limits.source_bytes, null));
        try old.unchanged(&doc);
    }
}

test "V3 invalid original hash budgets and gain are rejected rather than normalized" {
    const bytes = try source();
    defer a.free(bytes);
    var p = try project.parse(a, bytes);
    defer p.deinit();
    const hash = std.fmt.bytesToHex(p.sourceAST().tables.platforms[0].profile_hash, .lower);
    const bad_hash = try std.mem.replaceOwned(u8, a, bytes, &hash, "0000000000000000000000000000000000000000000000000000000000000000");
    defer a.free(bad_hash);
    const bad_budget = try std.mem.replaceOwned(u8, a, bytes, "max_bank_bytes=16777216", "max_bank_bytes=16777217");
    defer a.free(bad_budget);
    const bad_gain = try replaceRecord(bytes, .{ .table = .layers, .id = "layer-1-bass" }, "gain_db=0", "gain_db=-17.5");
    defer a.free(bad_gain);
    for ([_][]const u8{ bad_hash, bad_budget, bad_gain }) |invalid| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var doc = try load(tmp.dir, invalid);
        defer doc.deinit();
        try reject(&doc, split, error.InvalidGraphSourceV3);
    }
}

test "V3 structure source capacity history bounds and final Document OOM preserve exact redo" {
    const bytes = try source();
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, bytes);
    defer doc.deinit();
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    const old = try State.capture(&doc);
    defer old.deinit();
    try std.testing.expectError(error.DocumentTooLarge, edit.apply(a, &doc, doc.revision, policy, request(bytes), split, bytes.len, null));
    try old.unchanged(&doc);
    const limits = doc.limits;
    doc.limits.source_bytes = bytes.len;
    try reject(&doc, split, error.DocumentTooLarge);
    doc.limits = limits;
    doc.limits.history_bytes = bytes.len;
    try reject(&doc, split, error.HistoryFull);
    doc.limits = limits;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    doc.allocator = failing.allocator();
    defer doc.allocator = a;
    try reject(&doc, split, error.OutOfMemory);
    try std.testing.expect(failing.has_induced_failure);
}

fn allocationExercise(allocator: std.mem.Allocator, doc: *work.Document) !void {
    const old = try State.capture(doc);
    defer old.deinit();
    _ = edit.apply(allocator, doc, doc.revision, policy, request(doc.source()), split, doc.limits.source_bytes, null) catch |err| {
        try old.unchanged(doc);
        return err;
    };
    _ = try doc.undo(doc.revision);
    const redo = try readyRedo(doc);
    defer a.free(redo);
}
test "V3 every structural scratch allocation failure preserves document history and redo" {
    const bytes = try source();
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, bytes);
    defer doc.deinit();
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    try std.testing.checkAllAllocationFailures(a, allocationExercise, .{&doc});
    _ = try doc.redo(doc.revision);
    try std.testing.expectEqualStrings(redo, doc.source());
}

test "V3 structure reparses original bytes not a caller exchanged AST" {
    const bytes = try source();
    defer a.free(bytes);
    var p = try project.parse(a, bytes);
    defer p.deinit();
    const after = try edit.splitStateCandidate(a, &p, policy, request(bytes), split.split_state, project.source_byte_limit, null);
    defer a.free(after);
    var other = try project.parse(a, after);
    defer other.deinit();
    var detached = other;
    detached.original_source = p.originalSource();
    try std.testing.expectError(error.UnknownRecord, edit.mergeStateCandidate(a, &detached, policy, request(bytes), merge.merge_state, project.source_byte_limit, null));
    const same_after = try edit.splitStateCandidate(a, &detached, policy, request(bytes), split.split_state, project.source_byte_limit, null);
    defer a.free(same_after);
    try std.testing.expectEqualStrings(after, same_after);
}

test "V3 structural splices preserve CRLF comments omitted references and retarget no-op" {
    const bytes = try source();
    defer a.free(bytes);
    const omitted = try replaceRecord(bytes, .{ .table = .layers, .id = "layer-1-bass" }, "segment=\"segment-0-dawn\"\n", "");
    defer a.free(omitted);
    const comment = try replaceRecord(omitted, .{ .table = .layers, .id = "layer-1-bass" }, "gain_db=0", "  gain_db = -11 # gain comment");
    defer a.free(comment);
    const crlf = try std.mem.replaceOwned(u8, a, comment, "\n", "\r\n");
    defer a.free(crlf);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, crlf);
    defer doc.deinit();
    try cycle(&doc, split);
    try std.testing.expect(std.mem.indexOf(u8, doc.source(), "  gain_db = -11 # gain comment\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc.source(), "segment = \"quiet-segment\"\r\n") != null);
    try std.testing.expectEqual(std.mem.count(u8, doc.source(), "\n"), std.mem.count(u8, doc.source(), "\r\n"));
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    const old = try State.capture(&doc);
    defer old.deinit();
    try std.testing.expect(!try edge.retarget(a, &doc, doc.revision, policy, request(doc.source()), .{ .edge = "dawn-quiet", .expected_from = "dawn", .expected_to = "quiet", .new_from = "dawn", .new_to = "quiet" }, doc.limits.source_bytes, null));
    try old.unchanged(&doc);
}

test "V3 generated dependent IDs collide globally and derived IDs obey length bounds" {
    const bytes = try source();
    defer a.free(bytes);
    const collision = try std.mem.replaceOwned(u8, a, bytes, "entry-0-dawn", "quiet-entry");
    defer a.free(collision);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, collision);
    defer doc.deinit();
    try reject(&doc, split, error.DuplicateRecord);
    const exact = [_]u8{'e'} ** 123;
    try cycle(&doc, .{ .add_edge = .{ .edge = &exact, .from = "dawn", .to = "siege" } });
    const long = [_]u8{'e'} ** 124;
    try reject(&doc, .{ .add_edge = .{ .edge = &long, .from = "dawn", .to = "siege" } }, error.InvalidAuthorId);
    try reject(&doc, .{ .add_edge = .{ .edge = "bad\nedge", .from = "dawn", .to = "siege" } }, error.InvalidAuthorId);
    try reject(&doc, .{ .add_edge = .{ .edge = "\xff", .from = "dawn", .to = "siege" } }, error.InvalidAuthorId);
}

fn explicitString(doc: *work.Document) !void {
    var p = try project.parse(a, doc.source());
    defer p.deinit();
    const ast = p.sourceAST();
    const entries = .{
        .{ "retained-note", "Unused original annotation: 保留" },
        .{ "retained-copy", "Unused original annotation: 保留" },
        .{ "future-state-name", "quiet" },
    };
    inline for (entries) |entry| {
        const index = ast.lookup(.strings, entry[0]).?;
        const range = ast.tables.strings[index].bytes;
        try std.testing.expectEqualStrings(entry[1], ast.tables.string_data[range.first..][0..range.count]);
    }
    const span = try fields.recordSpan(&p, .{ .table = .strings, .id = "retained-note" });
    try std.testing.expect(std.mem.indexOf(u8, doc.source()[span.start..span.end], "# authored string comment") != null);
}
test "V3 all four structural actions retain explicit unused authored strings by ID" {
    const bytes = try source();
    defer a.free(bytes);
    var original = try project.parse(a, bytes);
    defer original.deinit();
    const extended = try std.mem.concat(a, u8, &.{ bytes, "\n[[strings]]\nid=\"retained-note\"\nvalue=\"Unused original annotation: 保留\" # authored string comment\n" ++
        "\n[[strings]]\nid=\"retained-copy\"\nvalue=\"Unused original annotation: 保留\"\n" ++
        "\n[[strings]]\nid=\"future-state-name\"\nvalue=\"quiet\"\n" });
    defer a.free(extended);
    var candidate = try project.parse(a, extended);
    defer candidate.deinit();
    // Authoritative input has a genuine authenticated platform hash after the
    // source-only string shifts interned names, not a repaired edit candidate.
    const before = try edge.rebindPlatform(a, &original, &candidate, project.source_byte_limit);
    defer a.free(before);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    _ = try projection(&doc);
    try reject(&doc, .{ .add_edge = .{ .edge = "retained-note", .from = "dawn", .to = "siege" } }, error.DuplicateRecord);
    try cycle(&doc, split);
    try explicitString(&doc);
    try cycle(&doc, add);
    try explicitString(&doc);
    try cycle(&doc, .{ .remove_edge = .{ .edge = "dawn-siege", .expected_from = "dawn", .expected_to = "siege" } });
    try explicitString(&doc);
    try cycle(&doc, merge);
    try explicitString(&doc);
}

test "V3 every generated dependency suffix is checked against existing hidden authored records" {
    const bytes = try source();
    defer a.free(bytes);
    const cases = .{
        .{ "segment-0-dawn", "quiet-segment" },
        .{ "selector-0-dawn", "quiet-selector" },
        .{ "candidate-0-dawn", "quiet-candidate" },
        .{ "entry-0-dawn", "quiet-entry" },
        .{ "exit-0-dawn", "quiet-exit" },
        .{ "path-0-dawn", "dawn-quiet-path" },
    };
    inline for (cases) |item| {
        const collision = try std.mem.replaceOwned(u8, a, bytes, item[0], item[1]);
        defer a.free(collision);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var doc = try load(tmp.dir, collision);
        defer doc.deinit();
        _ = try projection(&doc);
        const redo = try readyRedo(&doc);
        defer a.free(redo);
        try reject(&doc, split, error.DuplicateRecord);
        _ = try doc.redo(doc.revision);
        try std.testing.expectEqualStrings(redo, doc.source());
    }
}

test "V3 source ending without newline remains parseable on append and last record relocation with exact undo" {
    const bytes = try source();
    defer a.free(bytes);
    const crlf = try std.mem.replaceOwned(u8, a, bytes, "\n", "\r\n");
    defer a.free(crlf);
    const no_end = std.mem.trimEnd(u8, crlf, "\r\n");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, no_end);
    defer doc.deinit();
    try cycle(&doc, split);
    try std.testing.expectEqual(std.mem.count(u8, doc.source(), "\n"), std.mem.count(u8, doc.source(), "\r\n"));
    try cycle(&doc, merge);
    try cycle(&doc, add);
    const trimmed = try a.dupe(u8, std.mem.trimEnd(u8, doc.source(), "\r\n"));
    defer a.free(trimmed);
    _ = try doc.replace(doc.revision, trimmed);
    try cycle(&doc, .{ .remove_edge = .{ .edge = "edge-1-pursuit", .expected_from = "pursuit", .expected_to = "siege" } });
    try std.testing.expectEqual(std.mem.count(u8, doc.source(), "\n"), std.mem.count(u8, doc.source(), "\r\n"));
}

test "V3 merge cannot cross the explicit two state minimum" {
    const bytes = try fewerTracks();
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, bytes);
    defer doc.deinit();
    try cycle(&doc, .{ .remove_edge = .{ .edge = "edge-3-aftermath", .expected_from = "aftermath", .expected_to = "dawn" } });
    try cycle(&doc, .{ .merge_state = .{ .state = "aftermath", .expected_predecessor = "siege", .expected_edge = "edge-2-siege" } });
    try cycle(&doc, add);
    try cycle(&doc, .{ .remove_edge = .{ .edge = "edge-1-pursuit", .expected_from = "pursuit", .expected_to = "siege" } });
    try cycle(&doc, .{ .merge_state = .{ .state = "pursuit", .expected_predecessor = "dawn", .expected_edge = "edge-0-dawn" } });
    try std.testing.expectEqual(@as(usize, 2), (try projection(&doc)).state_count);
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    try reject(&doc, .{ .merge_state = .{ .state = "siege", .expected_predecessor = "dawn", .expected_edge = "dawn-siege" } }, error.GraphStateMinimum);
    _ = try doc.redo(doc.revision);
    try std.testing.expectEqualStrings(redo, doc.source());
}
