//! Real source metadata transactions. No browser or sidecar substitutes for
//! Document history, strict native parsing or runtime-source preservation.
const std = @import("std");
const layout = @import("sme-author-graph-layout-edit-v3");
const edge = @import("sme-author-graph-edge-edit-v3");
const structure = @import("sme-author-graph-structure-edit-v3");
const create = @import("sme-author-create-scene");
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const preview = @import("sme-author-graph-preview-v3");
const wire = @import("sme-scene-graph-artifact-v3");
const a = std.testing.allocator;
const policy = wire.canonical_policy;
const change: layout.Action = .{ .state = "dawn", .x = 120, .y = 280 };
fn source() ![]u8 {
    const names = [_][]const u8{ "dawn", "pursuit", "siege", "aftermath" };
    const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
    var recipe: create.Recipe = .{ .schema = "bugu.sme.scene-recipe/v2", .generation = 81, .project_name = "v3-canvas-edit", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
    inline for (names, 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for (stems, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "fixture only; no media read" };
    }
    return create.generateProject(a, &recipe);
}
fn request(bytes: []const u8) layout.Request {
    return .{ .expected_source_sha256 = edge.digest(bytes), .expected_policy_sha256 = edge.digest(policy) };
}
fn apply(doc: *work.Document, op: layout.Action) !bool {
    return layout.apply(a, doc, doc.revision, policy, request(doc.source()), op, doc.limits.source_bytes, null);
}
fn withLayout(bytes: []const u8, value: []const u8) ![]u8 {
    const quoted = try edge.quoted(a, value);
    defer a.free(quoted);
    return std.fmt.allocPrint(a, "{s}\n[[author_metadata]]\nid = \"{s}\"\noptional = true\nvalue = {s}\n", .{ bytes, layout.metadata_id, quoted });
}
fn expectRuntimeSame(before: []const u8, after: []const u8) !void {
    var left = try project.parse(a, before);
    defer left.deinit();
    var right = try project.parse(a, after);
    defer right.deinit();
    try std.testing.expectEqualStrings(left.compilerSource(), right.compilerSource());
    const old = try preview.prepare(a, &left, policy, .{ .expected_source_sha256 = edge.digest(before), .expected_policy_sha256 = edge.digest(policy) }, null);
    const new = try preview.prepare(a, &right, policy, .{ .expected_source_sha256 = edge.digest(after), .expected_policy_sha256 = edge.digest(policy) }, null);
    try std.testing.expectEqualDeep(old.projection, new.projection);
    try std.testing.expectEqualStrings(old.artifact.script.bytes(), new.artifact.script.bytes());
    // Provenance MUST change: it intentionally binds the complete author source.
    try std.testing.expect(!std.mem.eql(u8, old.artifact.provenance.bytes(), new.artifact.provenance.bytes()));
}
fn expectPosition(bytes: []const u8, state: []const u8, x: u16, y: u16) !void {
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    var value = try layout.parse(a, &parsed);
    defer value.deinit();
    for (value.value.positions) |position| if (std.mem.eql(u8, state, position.state)) {
        try std.testing.expectEqual(x, position.x);
        try std.testing.expectEqual(y, position.y);
        return;
    };
    return error.MissingCanvasPosition;
}

test "V3 layout appends real metadata once preserving runtime source script vendor bytes and exact undo redo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try source();
    defer a.free(base);
    const vendor = "\n# untouched vendor comment\n[[author_metadata]] # opaque\noptional=true\nid='vendor.custom'\nvalue='keep # = [] λ' # keep this too\n";
    const before = try std.mem.concat(a, u8, &.{ base, vendor });
    defer a.free(before);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, before);
    defer doc.deinit();
    try std.testing.expect(try apply(&doc, change));
    try std.testing.expectEqual(@as(u64, 2), doc.revision);
    try std.testing.expectEqual(@as(usize, 1), doc.undo_history.len);
    try std.testing.expect(std.mem.startsWith(u8, doc.source(), before));
    try expectPosition(doc.source(), "dawn", 120, 280);
    try expectRuntimeSame(before, doc.source());
    const after = try a.dupe(u8, doc.source());
    defer a.free(after);
    try std.testing.expect(try doc.undo(doc.revision));
    try std.testing.expectEqualStrings(before, doc.source());
    try std.testing.expect(try doc.redo(doc.revision));
    try std.testing.expectEqualStrings(after, doc.source());
    try std.testing.expect(try apply(&doc, .{ .state = "dawn", .x = 4096, .y = 0 }));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, doc.source(), layout.metadata_id));
    try std.testing.expect(std.mem.indexOf(u8, doc.source(), vendor) != null);
    try expectPosition(doc.source(), "dawn", 4096, 0);
    try expectRuntimeSame(after, doc.source());
}

test "V3 layout replaces only value literal with escaped ID CRLF comments and following vendor records" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try source();
    defer a.free(base);
    const prefix = "\r\n  [[ author_metadata ]] # layout header\r\n optional = true\r\n id = \"bugu.canvas-\\u006cayout.v1\" # identity\r\n value = ";
    const literal = "'{\"schema\":\"bugu.sme.canvas-layout/v1\",\"positions\":[{\"state\":\"dawn\",\"x\":4,\"y\":5}]}'";
    const suffix = " # same comment\r\n\r\n[[author_metadata]]\r\nid='vendor.after'\r\nvalue='unchanged'\r\noptional=true\r\n";
    const before = try std.mem.concat(a, u8, &.{ base, prefix, literal, suffix });
    defer a.free(before);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, before);
    defer doc.deinit();
    try std.testing.expect(try apply(&doc, change));
    try std.testing.expect(std.mem.startsWith(u8, doc.source(), before[0 .. base.len + prefix.len]));
    try std.testing.expect(std.mem.endsWith(u8, doc.source(), suffix));
    try expectPosition(doc.source(), "dawn", 120, 280);
    try expectRuntimeSame(before, doc.source());
}

test "V3 layout stale policy source revision unknown node bounds noop and size failure preserve history" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try source();
    defer a.free(base);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, base);
    defer doc.deinit();
    try std.testing.expect(try apply(&doc, change));
    const saved = try a.dupe(u8, doc.source());
    defer a.free(saved);
    const revision = doc.revision;
    try std.testing.expectError(error.UnchangedCanvasPosition, apply(&doc, change));
    try std.testing.expectError(error.UnknownRecord, apply(&doc, .{ .state = "unknown", .x = 0, .y = 0 }));
    try std.testing.expectError(error.InvalidAuthorId, apply(&doc, .{ .state = "bad\x00dawn", .x = 0, .y = 0 }));
    try std.testing.expectError(error.InvalidCanvasCoordinate, apply(&doc, .{ .state = "dawn", .x = 4097, .y = 0 }));
    try std.testing.expectError(error.StaleRevision, layout.apply(a, &doc, 1, policy, request(doc.source()), change, doc.limits.source_bytes, null));
    try std.testing.expectError(error.StaleGraphSource, layout.apply(a, &doc, revision, policy, request(base), change, doc.limits.source_bytes, null));
    var wrong_policy = request(doc.source());
    wrong_policy.expected_policy_sha256[0] ^= 1;
    try std.testing.expectError(error.StaleGraphPolicy, layout.apply(a, &doc, revision, policy, wrong_policy, change, doc.limits.source_bytes, null));
    try std.testing.expectError(error.DocumentTooLarge, layout.apply(a, &doc, revision, policy, request(doc.source()), .{ .state = "dawn", .x = 1, .y = 2 }, 1, null));
    try std.testing.expectEqualStrings(saved, doc.source());
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expectEqual(@as(usize, 1), doc.undo_history.len);
    try std.testing.expect(!doc.canRedo());
}

test "V3 known canvas metadata is strict and absent metadata preserves old project compatibility" {
    const base = try source();
    defer a.free(base);
    var old = try project.parse(a, base);
    defer old.deinit();
    var empty = try layout.parse(a, &old);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.value.positions.len);
    const malformed = [_][]const u8{
        "{}",                                                                                                        "{\"schema\":\"wrong\",\"positions\":[]}",
        "{\"schema\":\"bugu.sme.canvas-layout/v1\",\"positions\":[],\"extra\":true}",                                "{\"schema\":\"bugu.sme.canvas-layout/v1\",\"positions\":[],\"positions\":[]}",
        "{\"schema\":\"bugu.sme.canvas-layout/v1\",\"positions\":[{\"state\":\"dawn\",\"x\":-1,\"y\":0}]}",          "{\"schema\":\"bugu.sme.canvas-layout/v1\",\"positions\":[{\"state\":\"dawn\",\"x\":1.0,\"y\":0}]}",
        "{\"schema\":\"bugu.sme.canvas-layout/v1\",\"positions\":[{\"state\":\"dawn\",\"x\":1e1,\"y\":0}]}",         "{\"schema\":\"bugu.sme.canvas-layout/v1\",\"positions\":[{\"state\":\"dawn\",\"x\":\"1\",\"y\":0}]}",
        "{\"schema\":\"bugu.sme.canvas-layout/v1\",\"positions\":[{\"state\":\"dawn\",\"x\":4097,\"y\":0}]}",        "{\"schema\":\"bugu.sme.canvas-layout/v1\",\"positions\":[{\"state\":\"dawn\",\"x\":0}]}",
        "{\"schema\":\"bugu.sme.canvas-layout/v1\",\"positions\":[{\"state\":\"bad\\u0000dawn\",\"x\":0,\"y\":0}]}", "{\"schema\":\"bugu.sme.canvas-layout/v1\",\"positions\":[{\"state\":\"dawn\",\"x\":0,\"y\":0},{\"state\":\"dawn\",\"x\":1,\"y\":1}]}",
    };
    for (malformed) |value| {
        const bytes = try withLayout(base, value);
        defer a.free(bytes);
        var parsed = try project.parse(a, bytes);
        defer parsed.deinit();
        if (layout.parse(a, &parsed)) |accepted| {
            var invalid = accepted;
            invalid.deinit();
            return error.ExpectedCanvasRejection;
        } else |_| {}
    }
}

test "V3 canvas metadata retains historical positions through split merge undo and unrelated move" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try source();
    defer a.free(base);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, base);
    defer doc.deinit();
    try std.testing.expect(try structure.splitState(a, &doc, doc.revision, policy, request(doc.source()), .{ .state = "dawn", .layer = "layer-1-bass", .new_state = "quiet", .new_edge = "dawn-quiet" }, doc.limits.source_bytes, null));
    try std.testing.expect(try apply(&doc, .{ .state = "quiet", .x = 88, .y = 99 }));
    const positioned = try a.dupe(u8, doc.source());
    defer a.free(positioned);
    try std.testing.expect(try structure.mergeState(a, &doc, doc.revision, policy, request(doc.source()), .{ .state = "quiet", .expected_predecessor = "dawn", .expected_edge = "dawn-quiet" }, doc.limits.source_bytes, null));
    try expectPosition(doc.source(), "quiet", 88, 99);
    {
        var parsed = try project.parse(a, doc.source());
        defer parsed.deinit();
        var value = try layout.parse(a, &parsed);
        defer value.deinit();
        var storage: [8]layout.Position = undefined;
        try std.testing.expectEqual(@as(usize, 0), (try layout.current(&parsed, value.value, &storage)).len);
    }
    try std.testing.expect(try doc.undo(doc.revision));
    try std.testing.expectEqualStrings(positioned, doc.source());
    try std.testing.expect(try doc.redo(doc.revision));
    try std.testing.expect(try apply(&doc, change));
    try expectPosition(doc.source(), "quiet", 88, 99);
    try expectPosition(doc.source(), "dawn", 120, 280);
}

test "V3 canvas caps historical positions without discarding them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try source();
    defer a.free(base);
    var ids: [65][16]u8 = undefined;
    var positions: [65]layout.Position = undefined;
    for (&positions, 0..) |*position, i| position.* = .{ .state = try std.fmt.bufPrint(&ids[i], "history-{d}", .{i}), .x = 0, .y = 0 };
    const encoded = try std.json.Stringify.valueAlloc(a, layout.Layout{ .schema = layout.schema, .positions = positions[0..64] }, .{});
    defer a.free(encoded);
    const bytes = try withLayout(base, encoded);
    defer a.free(bytes);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, bytes);
    defer doc.deinit();
    try std.testing.expectError(error.ResourceLimitExceeded, apply(&doc, change));
    try std.testing.expectEqualStrings(bytes, doc.source());
    const oversized = try std.json.Stringify.valueAlloc(a, layout.Layout{ .schema = layout.schema, .positions = &positions }, .{});
    defer a.free(oversized);
    const too_many = try withLayout(base, oversized);
    defer a.free(too_many);
    var parsed = try project.parse(a, too_many);
    defer parsed.deinit();
    try std.testing.expectError(error.ResourceLimitExceeded, layout.parse(a, &parsed));
}

fn allocationExercise(allocator: std.mem.Allocator, doc: *work.Document) !void {
    const before = try a.dupe(u8, doc.source());
    defer a.free(before);
    const revision = doc.revision;
    const undo = doc.undo_history.len;
    const redo = doc.redo_history.len;
    _ = layout.apply(allocator, doc, revision, policy, request(doc.source()), change, doc.limits.source_bytes, null) catch |err| {
        try std.testing.expectEqualStrings(before, doc.source());
        try std.testing.expectEqual(revision, doc.revision);
        try std.testing.expectEqual(undo, doc.undo_history.len);
        try std.testing.expectEqual(redo, doc.redo_history.len);
        return err;
    };
    try std.testing.expect(try doc.undo(doc.revision));
    try std.testing.expectEqualStrings(before, doc.source());
}
test "V3 canvas every scratch allocation failure is transaction atomic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try source();
    defer a.free(base);
    const existing = try withLayout(base, "{\"schema\":\"bugu.sme.canvas-layout/v1\",\"positions\":[{\"state\":\"dawn\",\"x\":1,\"y\":2}]}");
    defer a.free(existing);
    for ([_][]const u8{ base, existing }) |bytes| {
        var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, bytes);
        defer doc.deinit();
        try std.testing.checkAllAllocationFailures(a, allocationExercise, .{&doc});
    }
}

test "V3 canvas author identity accepts existing UTF8 punctuation and128 bytes but rejects controls invalidUTF8" {
    try layout.validateAction(.{ .state = "中文作者状态", .x = 0, .y = 4096 });
    try layout.validateAction(.{ .state = "state: punctuation / not a path #", .x = 0, .y = 0 });
    try layout.validateAction(.{ .state = "x" ** 128, .x = 0, .y = 0 });
    try std.testing.expectError(error.InvalidAuthorId, layout.validateAction(.{ .state = "", .x = 0, .y = 0 }));
    try std.testing.expectError(error.InvalidAuthorId, layout.validateAction(.{ .state = "x" ** 129, .x = 0, .y = 0 }));
    try std.testing.expectError(error.InvalidAuthorId, layout.validateAction(.{ .state = "bad\xff", .x = 0, .y = 0 }));
    try std.testing.expectError(error.InvalidAuthorId, layout.validateAction(.{ .state = "bad\n", .x = 0, .y = 0 }));
    try std.testing.expectError(error.InvalidAuthorId, layout.validateAction(.{ .state = "bad\x7f", .x = 0, .y = 0 }));
}
