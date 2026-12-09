//! Real authored source -> V3 Document edit -> exact undo/redo -> two previews.
//! Artifacts are generated and verified; no media/runtime/PCM claim is made.
const std = @import("std");
const edit = @import("sme-author-graph-edge-edit-v3");
const fields = @import("sme-author-source-edit");
const create = @import("sme-author-create-scene");
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const graph = @import("sme-author-graph-source-v3");
const preview = @import("sme-author-graph-preview-v3");
const wire = @import("sme-scene-graph-artifact-v3");
const a = std.testing.allocator;
const io = std.testing.io;
const policy = wire.canonical_policy;
const action: edit.Action = .{ .edge = "edge-2-siege", .expected_from = "siege", .expected_to = "aftermath", .new_from = "dawn", .new_to = "aftermath" };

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
    return edit.retarget(a, doc, doc.revision, policy, request(doc.source()), op, doc.limits.source_bytes, null);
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
fn expectedBranch(bytes: []const u8) ![]u8 {
    const first = try replaceRecord(bytes, .{ .table = .transitions, .id = action.edge }, "from=\"siege\"", "from=\"dawn\"");
    defer a.free(first);
    const second = try replaceRecord(first, .{ .table = .transitions, .id = action.edge }, "source_exit=\"exit-2-siege\"", "source_exit=\"exit-0-dawn\"");
    defer a.free(second);
    return replaceRecord(second, .{ .table = .transition_paths, .id = "path-2-siege" }, "source_exit=\"exit-2-siege\"", "source_exit=\"exit-0-dawn\"");
}
fn stateId(parsed: *const project.Project, name: []const u8) u64 {
    const ast = parsed.sourceAST();
    return ast.tables.states[ast.lookup(.states, name).?].key.id;
}
fn checkPreviews(bytes: []const u8) !void {
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    const left = [_]u64{ stateId(&parsed, "dawn"), stateId(&parsed, "pursuit"), stateId(&parsed, "siege") };
    const right = [_]u64{ stateId(&parsed, "dawn"), stateId(&parsed, "aftermath"), stateId(&parsed, "dawn") };
    var req: preview.Request = .{ .expected_source_sha256 = edit.digest(bytes), .expected_policy_sha256 = edit.digest(policy), .route_state_ids = &left };
    const first = try preview.prepare(a, &parsed, policy, req, null);
    try preview.verify(a, &parsed, policy, req, first.artifact.script.bytes(), first.artifact.provenance.bytes(), null);
    req.route_state_ids = &right;
    const second = try preview.prepare(a, &parsed, policy, req, null);
    try preview.verify(a, &parsed, policy, req, second.artifact.script.bytes(), second.artifact.provenance.bytes(), null);
    try std.testing.expect(!std.mem.eql(u8, first.artifact.script.bytes(), second.artifact.script.bytes()));
    try std.testing.expect(!std.mem.eql(u8, first.artifact.provenance.bytes(), second.artifact.provenance.bytes()));
    const projection = first.projection;
    var outgoing_from_root: usize = 0;
    var outgoing_from_sink: usize = 0;
    for (projection.edges[0..projection.edge_count]) |edge| {
        outgoing_from_root += @intFromBool(edge.from == stateId(&parsed, "dawn"));
        outgoing_from_sink += @intFromBool(edge.from == stateId(&parsed, "siege"));
    }
    try std.testing.expectEqual(@as(usize, 2), outgoing_from_root);
    try std.testing.expectEqual(@as(usize, 0), outgoing_from_sink);
}

test "V3 retarget is real branched source one transaction exact undo redo and two verified routes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    const expected = try expectedBranch(before);
    defer a.free(expected);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    try std.testing.expect(try apply(&doc, action));
    try std.testing.expectEqual(@as(u64, 2), doc.revision);
    try std.testing.expectEqual(@as(usize, 1), doc.undo_history.len);
    try std.testing.expectEqualStrings(expected, doc.source());
    try checkPreviews(doc.source());
    try std.testing.expect(try doc.undo(doc.revision));
    try std.testing.expectEqualStrings(before, doc.source());
    try std.testing.expect(!doc.dirty());
    try std.testing.expect(try doc.redo(doc.revision));
    try std.testing.expectEqualStrings(expected, doc.source());
    try checkPreviews(doc.source());
}

test "V3 retarget changes all target relations and resolves the sole path by authored ownership" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const change_target: edit.Action = .{ .edge = "edge-3-aftermath", .expected_from = "aftermath", .expected_to = "dawn", .new_from = "aftermath", .new_to = "pursuit" };
    try std.testing.expect(try apply(&doc, change_target));
    var parsed = try project.parse(a, doc.source());
    defer parsed.deinit();
    const projection = try graph.profileV3(parsed.sourceAST(), null);
    const ast = parsed.sourceAST();
    const t = ast.tables.transitions[ast.lookup(.transitions, change_target.edge).?];
    const target = projection.states[ast.lookup(.states, "pursuit").?];
    const path = ast.tables.transition_paths[t.paths.first];
    try std.testing.expectEqual(target.state_index, t.to);
    try std.testing.expectEqual(target.selector_index, t.selector);
    try std.testing.expectEqual(target.entry_cue_index, t.target_entry);
    try std.testing.expectEqual(target.entry_cue_index, path.target_entry);
    try std.testing.expectEqualStrings("edge-3-aftermath", change_target.edge);
    _ = try doc.undo(doc.revision);
    try std.testing.expectEqualStrings(before, doc.source());
}

test "V3 no-op preserves source formatting revision history and existing redo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    const old = try State.capture(&doc);
    defer old.deinit();
    var noop = action;
    noop.new_from = noop.expected_from;
    try std.testing.expect(!try apply(&doc, noop));
    try old.unchanged(&doc);
    _ = try doc.redo(doc.revision);
    try std.testing.expectEqualStrings(redo, doc.source());
}

test "V3 policy source hash and revision gates reject without losing redo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    const old = try State.capture(&doc);
    defer old.deinit();
    var req = request(before);
    try std.testing.expectError(error.StaleRevision, edit.retarget(a, &doc, doc.revision - 1, policy, req, action, doc.limits.source_bytes, null));
    try old.unchanged(&doc);
    req.expected_source_sha256[0] ^= 1;
    try std.testing.expectError(error.StaleGraphSource, edit.retarget(a, &doc, doc.revision, policy, req, action, doc.limits.source_bytes, null));
    try old.unchanged(&doc);
    req = request(before);
    req.expected_policy_sha256[0] ^= 1;
    try std.testing.expectError(error.StaleGraphPolicy, edit.retarget(a, &doc, doc.revision, policy, req, action, doc.limits.source_bytes, null));
    try old.unchanged(&doc);
    req = request(before);
    try std.testing.expectError(error.StaleGraphPolicy, edit.retarget(a, &doc, doc.revision, policy ++ "\n", req, action, doc.limits.source_bytes, null));
    try old.unchanged(&doc);
    for ([_][]const u8{ "scene-author/v1", "scene-author/v2" }) |version| {
        const legacy = try std.mem.replaceOwned(u8, a, policy, "scene-author/v3", version);
        defer a.free(legacy);
        req.expected_policy_sha256 = edit.digest(legacy);
        try std.testing.expectError(error.UnsupportedVersion, edit.retarget(a, &doc, doc.revision, legacy, req, action, doc.limits.source_bytes, null));
        try old.unchanged(&doc);
    }
    _ = try doc.redo(doc.revision);
    try std.testing.expectEqualStrings(redo, doc.source());
}

test "V3 unknown authored IDs and stale membership reject atomically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    inline for (.{ "edge", "expected_from", "expected_to", "new_from", "new_to" }) |name| {
        var unknown = action;
        @field(unknown, name) = "not-an-authored-id";
        try reject(&doc, unknown, error.UnknownRecord);
    }
    var changed = action;
    changed.expected_from = "pursuit";
    try reject(&doc, changed, error.UnexpectedEdgeMembership);
    changed = action;
    changed.expected_to = "dawn";
    try reject(&doc, changed, error.UnexpectedEdgeMembership);
    _ = try doc.redo(doc.revision);
    try std.testing.expectEqualStrings(redo, doc.source());
}

test "V3 self edge duplicate pair and unreachable states fail full graph validation atomically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    var bad = action;
    bad.new_from = "aftermath";
    try reject(&doc, bad, error.SelfEdge);
    bad = action;
    bad.new_to = "pursuit";
    try reject(&doc, bad, error.DuplicateEdgePair);
    bad = action;
    bad.new_to = "siege";
    try reject(&doc, bad, error.UnreachableState);
    _ = try doc.redo(doc.revision);
    try std.testing.expectEqualStrings(redo, doc.source());
}

test "V3 invalid existing platform hash and timing are never repaired by an edge edit" {
    const before = try source();
    defer a.free(before);
    var initial = try project.parse(a, before);
    defer initial.deinit();
    const hash = std.fmt.bytesToHex(initial.sourceAST().tables.platforms[0].profile_hash, .lower);
    const bad_hash = try std.mem.replaceOwned(u8, a, before, &hash, "0000000000000000000000000000000000000000000000000000000000000000");
    defer a.free(bad_hash);
    const bad_timing = try replaceRecord(before, .{ .table = .transitions, .id = action.edge }, "fade_ticks=240", "fade_ticks=241");
    defer a.free(bad_timing);
    for ([_][]const u8{ bad_hash, bad_timing }) |invalid| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var doc = try load(tmp.dir, invalid);
        defer doc.deinit();
        const redo = try readyRedo(&doc);
        defer a.free(redo);
        try reject(&doc, action, error.InvalidGraphSourceV3);
        _ = try doc.redo(doc.revision);
        try std.testing.expectEqualStrings(redo, doc.source());
    }
}

test "V3 consumer capacity document capacity history entry and byte budgets retain redo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    const expected = try expectedBranch(before);
    defer a.free(expected);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    const old = try State.capture(&doc);
    defer old.deinit();
    try std.testing.expectError(error.DocumentTooLarge, edit.retarget(a, &doc, doc.revision, policy, request(before), action, expected.len - 1, null));
    try old.unchanged(&doc);
    const limits = doc.limits;
    doc.limits.source_bytes = expected.len - 1;
    try reject(&doc, action, error.DocumentTooLarge);
    doc.limits = limits;
    doc.limits.history_bytes = before.len;
    try reject(&doc, action, error.HistoryFull);
    doc.limits = limits;
    // Retain one prior undo and one redo before exercising the entry bound.
    _ = try doc.redo(doc.revision);
    const extra = try std.mem.concat(a, u8, &.{ doc.source(), "# second\n" });
    defer a.free(extra);
    _ = try doc.replace(doc.revision, extra);
    _ = try doc.undo(doc.revision);
    doc.limits.history_entries = 1;
    try reject(&doc, action, error.HistoryFull);
    doc.limits = limits;
    _ = try doc.redo(doc.revision);
    try std.testing.expectEqualStrings(extra, doc.source());
}

test "V3 span editing preserves inline comments CRLF and unrelated identical text" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    const noted = try replaceRecord(before, .{ .table = .transitions, .id = action.edge }, "from=\"siege\"", "  from  =  \"siege\"  # from=\"siege\" remains in comment");
    defer a.free(noted);
    const crlf = try std.mem.replaceOwned(u8, a, noted, "\n", "\r\n");
    defer a.free(crlf);
    var doc = try load(tmp.dir, crlf);
    defer doc.deinit();
    try std.testing.expect(try apply(&doc, action));
    try std.testing.expect(std.mem.indexOf(u8, doc.source(), "  from  =  \"dawn\"  # from=\"siege\" remains in comment\r\n") != null);
    try std.testing.expectEqual(std.mem.count(u8, crlf, "\r\n"), std.mem.count(u8, doc.source(), "\r\n"));
    try checkPreviews(doc.source());
    _ = try doc.undo(doc.revision);
    try std.testing.expectEqualStrings(crlf, doc.source());
}

test "V3 pure candidate reparses exact source instead of accepting detached valid AST" {
    const before = try source();
    defer a.free(before);
    const branch = try expectedBranch(before);
    defer a.free(branch);
    var original = try project.parse(a, before);
    defer original.deinit();
    var other = try project.parse(a, branch);
    defer other.deinit();
    // A public Project whose AST is the branch but original bytes are the ring.
    // No ownership is transferred or freed via this temporary non-owning view.
    var detached = other;
    detached.original_source = original.originalSource();
    var alleged = action;
    alleged.expected_from = "dawn";
    alleged.new_from = "siege";
    try std.testing.expectError(error.UnexpectedEdgeMembership, edit.retargetCandidate(a, &detached, policy, request(before), alleged, project.source_byte_limit, null));
    const result = try edit.retargetCandidate(a, &detached, policy, request(before), action, project.source_byte_limit, null);
    defer a.free(result);
    try std.testing.expectEqualStrings(branch, result);
    try std.testing.expectEqualStrings(before, original.originalSource());
}

fn allocationExercise(allocator: std.mem.Allocator, doc: *work.Document) !void {
    const old = try State.capture(doc);
    defer old.deinit();
    const changed = edit.retarget(allocator, doc, doc.revision, policy, request(doc.source()), action, doc.limits.source_bytes, null) catch |err| {
        try old.unchanged(doc);
        return err;
    };
    try std.testing.expect(changed);
    // Successful probe restores its exact fixture and redo for subsequent probes.
    _ = try doc.undo(doc.revision);
    const redo = try readyRedo(doc);
    defer a.free(redo);
}

test "V3 every scratch allocation failure preserves exact document history and redo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    try std.testing.checkAllAllocationFailures(a, allocationExercise, .{&doc});
    try std.testing.expect(doc.canRedo());
    _ = try doc.redo(doc.revision);
    try std.testing.expectEqualStrings(redo, doc.source());
}

test "V3 final Document allocation failure preserves previously reserved undo and redo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const redo = try readyRedo(&doc);
    defer a.free(redo);
    const old = try State.capture(&doc);
    defer old.deinit();
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    doc.allocator = failing.allocator();
    defer doc.allocator = a;
    try std.testing.expectError(error.OutOfMemory, apply(&doc, action));
    try std.testing.expect(failing.has_induced_failure);
    try old.unchanged(&doc);
    _ = try doc.redo(doc.revision);
    try std.testing.expectEqualStrings(redo, doc.source());
}

test "V3 capacity measures the completed candidate including a shrinking edit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    const expected = try expectedBranch(before);
    defer a.free(expected);
    try std.testing.expect(expected.len < before.len);
    var parsed = try project.parse(a, before);
    defer parsed.deinit();
    const exact = try edit.retargetCandidate(a, &parsed, policy, request(before), action, expected.len, null);
    defer a.free(exact);
    try std.testing.expectEqualStrings(expected, exact);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    doc.limits.source_bytes = expected.len;
    try std.testing.expect(try edit.retarget(a, &doc, doc.revision, policy, request(before), action, expected.len, null));
    try std.testing.expectEqualStrings(expected, doc.source());
    _ = try doc.undo(doc.revision);
    try std.testing.expectEqualStrings(before, doc.source());
}

test "V3 materializes omitted parser default references with CRLF at the correct records" {
    var bytes = try source();
    defer a.free(bytes);
    const transition: fields.Record = .{ .table = .transitions, .id = "edge-3-aftermath" };
    const path: fields.Record = .{ .table = .transition_paths, .id = "path-3-aftermath" };
    const omitted = [_]struct { record: fields.Record, assignment: []const u8 }{
        .{ .record = transition, .assignment = "to=\"dawn\"\n" },
        .{ .record = transition, .assignment = "selector=\"selector-0-dawn\"\n" },
        .{ .record = transition, .assignment = "target_entry=\"entry-0-dawn\"\n" },
        .{ .record = path, .assignment = "target_entry=\"entry-0-dawn\"\n" },
    };
    for (omitted) |item| {
        const next = try replaceRecord(bytes, item.record, item.assignment, "");
        a.free(bytes);
        bytes = next;
    }
    const crlf = try std.mem.replaceOwned(u8, a, bytes, "\n", "\r\n");
    defer a.free(crlf);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, crlf);
    defer doc.deinit();
    const op: edit.Action = .{ .edge = transition.id, .expected_from = "aftermath", .expected_to = "dawn", .new_from = "aftermath", .new_to = "pursuit" };
    try std.testing.expect(try apply(&doc, op));
    var checked = try project.parse(a, doc.source());
    defer checked.deinit();
    _ = try graph.profileV3(checked.sourceAST(), null);
    for ([_]fields.Record{ transition, path }) |record| {
        const span = try fields.recordSpan(&checked, record);
        const edited = doc.source()[span.start..span.end];
        try std.testing.expect(std.mem.indexOf(u8, edited, "target_entry = \"entry-1-pursuit\"\r\n") != null);
    }
    try std.testing.expectEqual(std.mem.count(u8, doc.source(), "\r\n"), std.mem.count(u8, doc.source(), "\n"));
    _ = try doc.undo(doc.revision);
    try std.testing.expectEqualStrings(crlf, doc.source());
}

fn reverseRecords(bytes: []const u8, records: [4]fields.Record) ![]u8 {
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    var spans: [4]fields.Span = undefined;
    for (records, 0..) |record, i| spans[i] = try fields.recordSpan(&parsed, record);
    for (0..3) |i| try std.testing.expectEqual(spans[i].end, spans[i + 1].start);
    return std.mem.concat(a, u8, &.{ bytes[0..spans[0].start], bytes[spans[3].start..spans[3].end], bytes[spans[2].start..spans[2].end], bytes[spans[1].start..spans[1].end], bytes[spans[0].start..spans[0].end], bytes[spans[3].end..] });
}

test "V3 authored identity survives reordered state transition and independent path indices" {
    const before = try source();
    defer a.free(before);
    const states = try reverseRecords(before, .{ .{ .table = .states, .id = "dawn" }, .{ .table = .states, .id = "pursuit" }, .{ .table = .states, .id = "siege" }, .{ .table = .states, .id = "aftermath" } });
    defer a.free(states);
    const reordered = try reverseRecords(states, .{ .{ .table = .transitions, .id = "edge-0-dawn" }, .{ .table = .transitions, .id = "edge-1-pursuit" }, .{ .table = .transitions, .id = "edge-2-siege" }, .{ .table = .transitions, .id = "edge-3-aftermath" } });
    defer a.free(reordered);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, reordered);
    defer doc.deinit();
    try std.testing.expect(try apply(&doc, action));
    var checked = try project.parse(a, doc.source());
    defer checked.deinit();
    const ast = checked.sourceAST();
    const transition_index = ast.lookup(.transitions, action.edge).?;
    const path_index = ast.lookup(.transition_paths, "path-2-siege").?;
    try std.testing.expect(transition_index != path_index);
    try std.testing.expectEqual(@as(u32, 3), ast.lookup(.states, "dawn").?);
    try std.testing.expectEqual(ast.lookup(.states, "dawn").?, ast.tables.transitions[transition_index].from);
    try std.testing.expectEqual(transition_index, ast.tables.transition_paths[path_index].transition);
    try checkPreviews(doc.source());
    _ = try doc.undo(doc.revision);
    try std.testing.expectEqualStrings(reordered, doc.source());
}
