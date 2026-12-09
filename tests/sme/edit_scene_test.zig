//! Source-only edit transactions and strict plans. No media compilation or MusicWorker.
const std = @import("std");
const create = @import("sme-author-create-scene");
const core = @import("sme-author-edit-scene");
const work = @import("sme-author-workspace");
const edit = @import("sme-author-source-edit");
const voice_profile = @import("bugu_audio").runtime.virtual_voice;
const a = std.testing.allocator;
const io = std.testing.io;

fn source() ![]u8 {
    const scenes = [_][]const u8{ "dawn", "pursuit", "siege", "aftermath" };
    const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
    var r: create.Recipe = .{
        .schema = "bugu.sme.scene-recipe/v1",
        .generation = 81,
        .project_name = "edited-cycle",
        .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 },
        .preview_preset = "two-cycles-v1",
        .scenes = undefined,
    };
    inline for (scenes, 0..) |name, i| {
        r.scenes[i] = .{ .name = name, .stems = undefined };
        inline for (stems, 0..) |stem, j| r.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "test declaration only; no media read" };
    }
    return create.generateProject(a, &r);
}
const swap: edit.LayerSoundSwap = .{ .layer_a = "layer-0-harmony", .layer_b = "layer-10-motif", .expected_sound_a = "sound-0-harmony", .expected_sound_b = "sound-10-motif" };
fn load(root: std.Io.Dir, bytes: []const u8) !work.Document {
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = bytes });
    return work.Document.load(a, io, root, 1, .{});
}
const State = struct {
    bytes: []u8,
    revision: u64,
    undo: usize,
    redo: usize,
    dirty: bool,
    fn capture(d: *const work.Document) !State {
        return .{ .bytes = try a.dupe(u8, d.source()), .revision = d.revision, .undo = d.undo_history.len, .redo = d.redo_history.len, .dirty = d.dirty() };
    }
    fn deinit(s: State) void {
        a.free(s.bytes);
    }
    fn unchanged(s: State, d: *const work.Document) !void {
        try std.testing.expectEqualStrings(s.bytes, d.source());
        try std.testing.expectEqual(s.revision, d.revision);
        try std.testing.expectEqual(s.undo, d.undo_history.len);
        try std.testing.expectEqual(s.redo, d.redo_history.len);
        try std.testing.expectEqual(s.dirty, d.dirty());
    }
};
fn expectedAfter(before: []const u8) ![]u8 {
    // Independent exact byte expectation; production splice/parser is not reused.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, before, "sound=\"sound-0-harmony\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, before, "sound=\"sound-10-motif\""));
    const first = try std.mem.replaceOwned(u8, a, before, "sound=\"sound-0-harmony\"", "sound=\"__test_swap_placeholder__\"");
    defer a.free(first);
    const second = try std.mem.replaceOwned(u8, a, first, "sound=\"sound-10-motif\"", "sound=\"sound-0-harmony\"");
    defer a.free(second);
    const result = try std.mem.replaceOwned(u8, a, second, "sound=\"__test_swap_placeholder__\"", "sound=\"sound-10-motif\"");
    errdefer a.free(result);
    try std.testing.expect(!std.mem.eql(u8, before, result));
    return result;
}

test "edit scene cross scene pair is one transaction and undo redo exact bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    const after = try expectedAfter(before);
    defer a.free(after);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    try std.testing.expect(try edit.swapLayerSounds(a, &doc, 1, swap));
    try std.testing.expectEqual(@as(u64, 2), doc.revision);
    try std.testing.expectEqual(@as(usize, 1), doc.undo_history.len);
    try std.testing.expectEqualStrings(after, doc.source());
    try std.testing.expect(doc.dirty());
    try std.testing.expect(try doc.undo(2));
    try std.testing.expectEqualStrings(before, doc.source());
    try std.testing.expect(!doc.dirty());
    try std.testing.expect(try doc.redo(3));
    try std.testing.expectEqualStrings(after, doc.source());
    try std.testing.expectEqual(@as(u64, 4), doc.revision);
    try std.testing.expectEqual(@as(usize, 1), doc.undo_history.len);
}
test "edit scene reverse argument source order preserves every unrelated byte" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    const after = try expectedAfter(before);
    defer a.free(after);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    try std.testing.expect(try edit.swapLayerSounds(a, &doc, 1, .{ .layer_a = swap.layer_b, .layer_b = swap.layer_a, .expected_sound_a = swap.expected_sound_b, .expected_sound_b = swap.expected_sound_a }));
    try std.testing.expectEqualStrings(after, doc.source());
    // The real TOML parser supports Unicode escapes. Edit only this reference
    // spelling; replacement must still resolve the authored identity correctly.
    const escaped = try std.mem.replaceOwned(u8, a, before, "sound=\"sound-0-harmony\"", "sound=\"sound-0-h\\u0061rmony\"");
    defer a.free(escaped);
    try std.testing.expect(try doc.replace(doc.revision, escaped));
    try std.testing.expect(try edit.swapLayerSounds(a, &doc, doc.revision, swap));
    try std.testing.expectEqualStrings(after, doc.source());
}
test "edit scene invalid identities and stale references preserve redo and full state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    _ = try edit.swapLayerSounds(a, &doc, 1, swap);
    _ = try doc.undo(2);
    const saved = try State.capture(&doc);
    defer saved.deinit();
    for ([_]struct { value: edit.LayerSoundSwap, cause: anyerror }{
        .{ .value = .{ .layer_a = swap.layer_a, .layer_b = swap.layer_a, .expected_sound_a = swap.expected_sound_a, .expected_sound_b = swap.expected_sound_b }, .cause = error.InvalidLayerSoundSwap },
        .{ .value = .{ .layer_a = swap.layer_a, .layer_b = swap.layer_b, .expected_sound_a = swap.expected_sound_a, .expected_sound_b = swap.expected_sound_a }, .cause = error.InvalidLayerSoundSwap },
        .{ .value = .{ .layer_a = "missing", .layer_b = swap.layer_b, .expected_sound_a = swap.expected_sound_a, .expected_sound_b = swap.expected_sound_b }, .cause = error.UnknownRecord },
        .{ .value = .{ .layer_a = swap.layer_a, .layer_b = swap.layer_b, .expected_sound_a = "missing", .expected_sound_b = swap.expected_sound_b }, .cause = error.UnknownRecord },
        .{ .value = .{ .layer_a = swap.layer_a, .layer_b = swap.layer_b, .expected_sound_a = swap.expected_sound_b, .expected_sound_b = swap.expected_sound_a }, .cause = error.UnexpectedLayerSound },
        .{ .value = .{ .layer_a = "", .layer_b = swap.layer_b, .expected_sound_a = swap.expected_sound_a, .expected_sound_b = swap.expected_sound_b }, .cause = error.InvalidLayerSoundSwap },
    }) |bad| {
        try std.testing.expectError(bad.cause, edit.swapLayerSounds(a, &doc, doc.revision, bad.value));
        try saved.unchanged(&doc);
    }
    try std.testing.expectError(error.StaleRevision, edit.swapLayerSounds(a, &doc, 1, swap));
    try saved.unchanged(&doc);
}
test "edit scene shared sound cannot be traded and state is unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    const before = try std.mem.replaceOwned(u8, a, original, "sound=\"sound-1-bass\"", "sound=\"sound-0-harmony\"");
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const saved = try State.capture(&doc);
    defer saved.deinit();
    try std.testing.expectError(error.SharedLayerSound, edit.swapLayerSounds(a, &doc, 1, swap));
    try saved.unchanged(&doc);
}
test "edit scene capacity and allocation failure preserve existing redo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = try source();
    defer a.free(before);
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    _ = try edit.swapLayerSounds(a, &doc, 1, swap);
    _ = try doc.undo(2);
    const saved = try State.capture(&doc);
    defer saved.deinit();
    try std.testing.expectError(error.DocumentTooLarge, edit.swapLayerSoundsDiagnosed(a, &doc, doc.revision, swap, 1, null));
    try saved.unchanged(&doc);
    var zero: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&zero);
    try std.testing.expectError(error.OutOfMemory, edit.swapLayerSounds(fixed.allocator(), &doc, doc.revision, swap));
    try saved.unchanged(&doc);
    doc.limits.history_bytes = before.len;
    try std.testing.expectError(error.HistoryFull, edit.swapLayerSounds(a, &doc, doc.revision, swap));
    try saved.unchanged(&doc);
}

fn planBytes(before: []const u8, actions: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(before, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(a, "{{\"schema\":\"bugu.sme.scene-edit/v1\",\"expected_project_sha256\":\"{s}\",\"actions\":[{s}]}}", .{ hex, actions });
}
const swap_action = "{\"operation\":\"swap\",\"document_id\":1,\"expected_revision\":1,\"swap\":{\"layer_a\":\"layer-0-harmony\",\"layer_b\":\"layer-10-motif\",\"expected_sound_a\":\"sound-0-harmony\",\"expected_sound_b\":\"sound-10-motif\"}}";
fn rejectPlan(bytes: []const u8) !void {
    var failure: core.Failure = .{};
    if (core.parsePlan(a, bytes, &failure)) |parsed| {
        parsed.deinit();
        return error.UnexpectedPlanAccepted;
    } else |_| {}
}
fn alteredReject(bytes: []const u8, from: []const u8, to: []const u8) !void {
    const changed = try std.mem.replaceOwned(u8, a, bytes, from, to);
    defer a.free(changed);
    try std.testing.expect(!std.mem.eql(u8, bytes, changed));
    try rejectPlan(changed);
}
test "edit scene plan owns strict versioned input" {
    const before = try source();
    defer a.free(before);
    const bytes = try planBytes(before, swap_action ++ "," ++ save_after_swap);
    defer a.free(bytes);
    var failure: core.Failure = .{};
    const parsed = try core.parsePlan(a, bytes, &failure);
    defer parsed.deinit();
    @memset(bytes, 0);
    try std.testing.expectEqualStrings("bugu.sme.scene-edit/v1", parsed.value.schema);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.actions.len);
    try std.testing.expectEqualStrings(swap.layer_a, parsed.value.actions[0].swap.?.layer_a);
}
test "edit scene plan rejects unknown duplicate and absent fields at each level" {
    const before = try source();
    defer a.free(before);
    const bytes = try planBytes(before, swap_action ++ "," ++ save_after_swap);
    defer a.free(bytes);
    for ([_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "\"schema\":", .to = "\"unknown\":1,\"schema\":" },
        .{ .from = "\"schema\":", .to = "\"schema\":\"bugu.sme.scene-edit/v1\",\"schema\":" },
        .{ .from = "scene-edit/v1", .to = "scene-edit/v3" },
        .{ .from = "\"operation\":", .to = "\"unknown\":true,\"operation\":" },
        .{ .from = "\"document_id\":1,", .to = "" },
        .{ .from = "\"expected_revision\":1,", .to = "" },
        .{ .from = ",\"swap\":null", .to = "" },
        .{ .from = "\"document_id\":1,", .to = "\"document_id\":1,\"document_id\":1," },
        .{ .from = "\"layer_a\":", .to = "\"other\":0,\"layer_a\":" },
        .{ .from = "\"layer_a\":", .to = "\"layer_a\":\"layer-0-harmony\",\"layer_a\":" },
    }) |change| try alteredReject(bytes, change.from, change.to);
    for ([_][]const u8{ "{}", "[]", "null", "{" }) |bad| try rejectPlan(bad);
}
test "edit scene plan numeric identity cannot be coerced or overflow" {
    const before = try source();
    defer a.free(before);
    const bytes = try planBytes(before, swap_action ++ "," ++ save_after_swap);
    defer a.free(bytes);
    for ([_][]const u8{ "\"1\"", "true", "1.0", "-1", "18446744073709551616", "0" }) |number| {
        const revision = try std.fmt.allocPrint(a, "\"expected_revision\":{s}", .{number});
        defer a.free(revision);
        try alteredReject(bytes, "\"expected_revision\":1", revision);
        const id = try std.fmt.allocPrint(a, "\"document_id\":{s}", .{number});
        defer a.free(id);
        try alteredReject(bytes, "\"document_id\":1", id);
    }
    try alteredReject(bytes, "\"document_id\":1", "\"document_id\":2");
}
test "edit scene plan action shapes and initial hash are exact" {
    const before = try source();
    defer a.free(before);
    const bytes = try planBytes(before, swap_action ++ "," ++ save_after_swap);
    defer a.free(bytes);
    for ([_][]const u8{ "undo", "redo", "validate", "save", "shell" }) |operation| {
        const op = try std.fmt.allocPrint(a, "\"operation\":\"{s}\"", .{operation});
        defer a.free(op);
        try alteredReject(bytes, "\"operation\":\"swap\"", op);
    }
    var value = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always });
    defer value.deinit();
    value.value.object.getPtr("actions").?.array.items[0].object.getPtr("swap").?.* = .null;
    const no_swap = try std.json.Stringify.valueAlloc(a, value.value, .{});
    defer a.free(no_swap);
    try rejectPlan(no_swap);
    for ([_][]const u8{ "", "1234", "GGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGG" }) |hash| {
        var hash_value = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always });
        defer hash_value.deinit();
        hash_value.value.object.getPtr("expected_project_sha256").?.* = .{ .string = hash };
        const bad = try std.json.Stringify.valueAlloc(a, hash_value.value, .{});
        defer a.free(bad);
        try rejectPlan(bad);
    }
}

const validate_action = "{\"operation\":\"validate\",\"document_id\":1,\"expected_revision\":1,\"swap\":null}";
const save_after_swap = "{\"operation\":\"save\",\"document_id\":1,\"expected_revision\":2,\"swap\":null}";
const save_action = "{\"operation\":\"save\",\"document_id\":1,\"expected_revision\":1,\"swap\":null}";
const undo_action = "{\"operation\":\"undo\",\"document_id\":1,\"expected_revision\":1,\"swap\":null}";
test "edit scene plan bounded actions single validation and save last" {
    const before = try source();
    defer a.free(before);
    for ([_][]const u8{ "", swap_action, validate_action ++ "," ++ validate_action ++ "," ++ save_action, save_action ++ "," ++ undo_action, save_action ++ "," ++ save_action }) |actions| {
        const bytes = try planBytes(before, actions);
        defer a.free(bytes);
        try rejectPlan(bytes);
    }
    var actions: std.ArrayList(u8) = .empty;
    defer actions.deinit(a);
    for (0..15) |i| {
        if (i != 0) try actions.append(a, ',');
        try actions.appendSlice(a, undo_action);
    }
    const sixteen_actions = try std.mem.concat(a, u8, &.{ actions.items, ",", save_action });
    defer a.free(sixteen_actions);
    const sixteen = try planBytes(before, sixteen_actions);
    defer a.free(sixteen);
    var failure: core.Failure = .{};
    const accepted = try core.parsePlan(a, sixteen, &failure);
    defer accepted.deinit();
    try std.testing.expectEqual(@as(usize, 16), accepted.value.actions.len);
    try actions.append(a, ',');
    try actions.appendSlice(a, undo_action);
    const seventeen_actions = try std.mem.concat(a, u8, &.{ actions.items, ",", save_action });
    defer a.free(seventeen_actions);
    const seventeen = try planBytes(before, seventeen_actions);
    defer a.free(seventeen);
    try rejectPlan(seventeen);
    const oversized = try a.alloc(u8, 16385);
    defer a.free(oversized);
    @memset(oversized, ' ');
    @memcpy(oversized[0..sixteen.len], sixteen);
    try rejectPlan(oversized);
    const valid = try planBytes(before, validate_action ++ "," ++ save_action);
    defer a.free(valid);
    const parsed = try core.parsePlan(a, valid, &failure);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.actions.len);
}
test "edit scene replay agrees with transaction revisions through undo redo" {
    const before = try source();
    defer a.free(before);
    const expected = try expectedAfter(before);
    defer a.free(expected);
    const bytes = try planBytes(before, swap_action ++
        ",{\"operation\":\"undo\",\"document_id\":1,\"expected_revision\":2,\"swap\":null}" ++
        ",{\"operation\":\"redo\",\"document_id\":1,\"expected_revision\":3,\"swap\":null}" ++
        ",{\"operation\":\"validate\",\"document_id\":1,\"expected_revision\":4,\"swap\":null}" ++
        ",{\"operation\":\"save\",\"document_id\":1,\"expected_revision\":4,\"swap\":null}");
    defer a.free(bytes);
    var failure: core.Failure = .{};
    const parsed = try core.parsePlan(a, bytes, &failure);
    defer parsed.deinit();
    var result = try core.replay(a, before, &parsed.value, &failure);
    defer result.deinit();
    try std.testing.expectEqualStrings(expected, result.after);
    try std.testing.expectEqual(@as(u64, 4), result.revision);
    // Pure replay proves source identity only, not media validation/save/publication.
}
fn rejectReplay(before: []const u8, bytes: []const u8, cause: anyerror, detail: ?[]const u8) !void {
    var failure: core.Failure = .{};
    const parsed = try core.parsePlan(a, bytes, &failure);
    defer parsed.deinit();
    if (core.replay(a, before, &parsed.value, &failure)) |value| {
        var result = value;
        result.deinit();
        return error.UnexpectedReplayAccepted;
    } else |err| {
        try std.testing.expectEqual(cause, err);
        if (detail) |code| try std.testing.expectEqualStrings(code, failure.detail.code);
    }
}
test "edit scene replay distinguishes initial hash from per action stale revision" {
    const before = try source();
    defer a.free(before);
    const bytes = try planBytes(before, swap_action ++ "," ++ save_after_swap);
    defer a.free(bytes);
    const changed_before = try std.mem.concat(a, u8, &.{ before, "\n# different exact document\n" });
    defer a.free(changed_before);
    try rejectReplay(changed_before, bytes, error.InvalidSceneEdit, "initial_project_hash_mismatch");
    const stale = try std.mem.replaceOwned(u8, a, bytes, "\"expected_revision\":1", "\"expected_revision\":2");
    defer a.free(stale);
    try rejectReplay(before, stale, error.StaleRevision, null);
    const repeated = try planBytes(before, swap_action ++ "," ++ swap_action ++ "," ++ save_after_swap);
    defer a.free(repeated);
    try rejectReplay(before, repeated, error.StaleRevision, null);
    const wrong_ref = try std.mem.replaceOwned(u8, a, bytes, "\"expected_sound_a\":\"sound-0-harmony\"", "\"expected_sound_a\":\"sound-1-bass\"");
    defer a.free(wrong_ref);
    try rejectReplay(before, wrong_ref, error.UnexpectedLayerSound, null);
}

test "layer gain materializes omitted default and preserves explicit comments as one undoable edit" {
    const base = try source();
    defer a.free(base);
    for ([_]bool{ false, true }) |omitted| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const original = try std.mem.replaceOwned(u8, a, base, "gain_db=0", if (omitted) "# omitted gain uses shared default" else "gain_db=0 # preserve exact comment");
        defer a.free(original);
        var doc = try load(tmp.dir, original);
        defer doc.deinit();
        try std.testing.expect(try edit.setLayerGain(a, &doc, 1, .{ .layer = "layer-0-harmony", .expected_gain_db = 0, .gain_db = -60 }));
        var diagnostic: work.document.project.ProjectDiagnostic = .{};
        var parsed = try doc.snapshot(a, &diagnostic);
        defer parsed.deinit();
        try std.testing.expectEqual(@as(f32, -60), parsed.sourceAST().tables.layers[0].gain_db);
        for (parsed.sourceAST().tables.layers[1..]) |layer| try std.testing.expectEqual(@as(f32, 0), layer.gain_db);
        if (!omitted) try std.testing.expect(std.mem.indexOf(u8, doc.source(), "gain_db=-60 # preserve exact comment") != null);
        const state = try State.capture(&doc);
        defer state.deinit();
        try std.testing.expectError(error.StaleRevision, edit.setLayerGain(a, &doc, 1, .{ .layer = "layer-0-harmony", .expected_gain_db = -60, .gain_db = 0 }));
        try state.unchanged(&doc);
        try std.testing.expect(try doc.undo(2));
        try std.testing.expectEqualStrings(original, doc.source());
        try std.testing.expect(try doc.redo(3));
        try std.testing.expectEqualStrings(state.bytes, doc.source());
    }
}

const exchange: edit.LayerExchange = .{ .layer_a = "layer-0-harmony", .layer_b = "layer-10-motif", .expected_segment_a = "segment-0-dawn", .expected_segment_b = "segment-2-siege" };
fn independentlyExchanged(before: []const u8) ![]u8 {
    // Independent known fixture blocks, not production recordSpan/fields/candidate.
    const first_start = std.mem.indexOf(u8, before, "[[layers]]\nid=\"layer-0-harmony\"").?;
    const first_end = first_start + std.mem.indexOf(u8, before[first_start + 1 ..], "[[layers]]").? + 1;
    const second_start = std.mem.indexOf(u8, before, "[[layers]]\nid=\"layer-10-motif\"").?;
    const second_end = second_start + std.mem.indexOf(u8, before[second_start + 1 ..], "[[layers]]").? + 1;
    const first = try std.mem.replaceOwned(u8, a, before[first_start..first_end], "segment-0-dawn", "segment-2-siege");
    defer a.free(first);
    const second = try std.mem.replaceOwned(u8, a, before[second_start..second_end], "segment-2-siege", "segment-0-dawn");
    defer a.free(second);
    return std.mem.concat(a, u8, &.{ before[0..first_start], second, before[first_end..second_start], first, before[second_end..] });
}
test "whole track exchange moves identity sound gain and exact record bytes atomically" {
    const original = try source();
    defer a.free(original);
    // A distinct gain and comment belong to the track, not the destination slot.
    const original_gain = std.mem.indexOf(u8, original, "gain_db=0").?;
    const before = try std.mem.concat(a, u8, &.{ original[0..original_gain], "gain_db=-12 # travels with harmony", original[original_gain + "gain_db=0".len ..] });
    defer a.free(before);
    const after = try independentlyExchanged(before);
    defer a.free(after);
    for ([_]bool{ false, true }) |reverse| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var doc = try load(tmp.dir, before);
        defer doc.deinit();
        const request: edit.LayerExchange = if (reverse) .{ .layer_a = exchange.layer_b, .layer_b = exchange.layer_a, .expected_segment_a = exchange.expected_segment_b, .expected_segment_b = exchange.expected_segment_a } else exchange;
        try std.testing.expect(try edit.exchangeLayers(a, &doc, 1, request));
        try std.testing.expectEqualStrings(after, doc.source());
        try std.testing.expectEqual(@as(u64, 2), doc.revision);
        try std.testing.expectEqual(@as(usize, 1), doc.undo_history.len);
        var parsed = try work.document.project.parse(a, doc.source());
        defer parsed.deinit();
        const ast = parsed.sourceAST();
        const moved = ast.tables.layers[ast.lookup(.layers, exchange.layer_a).?];
        try std.testing.expectEqual(@as(u32, 10), ast.lookup(.layers, exchange.layer_a).?);
        try std.testing.expectEqual(@as(u32, 2), moved.segment);
        try std.testing.expectEqual(@as(u32, 0), moved.sound);
        try std.testing.expectEqual(@as(f32, -12), moved.gain_db);
        try std.testing.expectEqual(@as(u32, 0), ast.tables.layers[0].segment);
        try std.testing.expectEqual(@as(u32, 10), ast.tables.layers[0].sound);
        try std.testing.expectEqual(@as(f32, 0), ast.tables.layers[0].gain_db);
        const state = try State.capture(&doc);
        defer state.deinit();
        try std.testing.expectError(error.StaleRevision, edit.exchangeLayers(a, &doc, 1, request));
        try std.testing.expectError(error.UnexpectedLayerSegment, edit.exchangeLayers(a, &doc, 2, request));
        try state.unchanged(&doc);
        try std.testing.expect(try doc.undo(2));
        try std.testing.expectEqualStrings(before, doc.source());
        try std.testing.expect(try doc.redo(3));
        try std.testing.expectEqualStrings(after, doc.source());
    }
}
const exchange_action = "{\"operation\":\"exchange\",\"document_id\":1,\"expected_revision\":1,\"swap\":null,\"exchange\":{\"layer_a\":\"layer-0-harmony\",\"layer_b\":\"layer-10-motif\",\"expected_segment_a\":\"segment-0-dawn\",\"expected_segment_b\":\"segment-2-siege\"}}";
test "whole track exchange strict plan and source replay agree through undo redo" {
    const before = try source();
    defer a.free(before);
    const expected = try independentlyExchanged(before);
    defer a.free(expected);
    const bytes = try planBytes(before, exchange_action ++
        ",{\"operation\":\"undo\",\"document_id\":1,\"expected_revision\":2,\"swap\":null}" ++
        ",{\"operation\":\"redo\",\"document_id\":1,\"expected_revision\":3,\"swap\":null}" ++
        ",{\"operation\":\"save\",\"document_id\":1,\"expected_revision\":4,\"swap\":null}");
    defer a.free(bytes);
    var failure: core.Failure = .{};
    const parsed = try core.parsePlan(a, bytes, &failure);
    defer parsed.deinit();
    var result = try core.replay(a, before, &parsed.value, &failure);
    defer result.deinit();
    try std.testing.expectEqualStrings(expected, result.after);
    try std.testing.expectEqual(@as(u64, 4), result.revision);
    for ([_][]const u8{ "\"exchange\"", "\"extra\"" }) |replacement| {
        const invalid = try std.mem.replaceOwned(u8, a, bytes, "\"swap\"", replacement);
        defer a.free(invalid);
        try rejectPlan(invalid);
    }
    const wrong_operation = try std.mem.replaceOwned(u8, a, bytes, "\"operation\":\"exchange\"", "\"operation\":\"undo\"");
    defer a.free(wrong_operation);
    try rejectPlan(wrong_operation);
    const missing = try std.mem.replaceOwned(u8, a, bytes, "\"expected_segment_a\"", "\"wrong\"");
    defer a.free(missing);
    try rejectPlan(missing);
}
test "whole track exchange rejects invalid membership and capacity without mutation" {
    const before = try source();
    defer a.free(before);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const state = try State.capture(&doc);
    defer state.deinit();
    var bad = exchange;
    bad.layer_b = bad.layer_a;
    try std.testing.expectError(error.InvalidLayerExchange, edit.exchangeLayers(a, &doc, 1, bad));
    bad = exchange;
    bad.expected_segment_b = bad.expected_segment_a;
    try std.testing.expectError(error.InvalidLayerExchange, edit.exchangeLayers(a, &doc, 1, bad));
    bad = exchange;
    bad.expected_segment_a = "segment-1-pursuit";
    try std.testing.expectError(error.UnexpectedLayerSegment, edit.exchangeLayers(a, &doc, 1, bad));
    var parsed = try work.document.project.parse(a, before);
    defer parsed.deinit();
    try std.testing.expectError(error.DocumentTooLarge, edit.layerExchangeCandidate(a, &parsed, exchange, 1));
    try state.unchanged(&doc);
}

test "whole track exchange preserves every nondefault layer property and stable identity" {
    const original = try source();
    defer a.free(original);
    const start = std.mem.indexOf(u8, original, "bus=\"music\"\ngain_db=0\nrequired=true").?;
    const length = "bus=\"music\"\ngain_db=0\nrequired=true".len;
    const before = try std.mem.concat(a, u8, &.{ original[0..start], "bus=\"other-bus\"\ngain_db=-18\nrequired=false\ndrop_rank=77\nsource_start=512\ngain_curve=\"track-curve\"", original[start + length ..], "\n[[buses]]\nid=\"other-bus\"\nlayout=\"mono\"\nchannel_mask=4\n[[curves]]\nid=\"track-curve\"\npoints={first=0,count=0}\n" });
    defer a.free(before);
    var parsed = try work.document.project.parse(a, before);
    defer parsed.deinit();
    const after = try edit.layerExchangeCandidate(a, &parsed, exchange, 64 * 1024);
    defer a.free(after);
    const expected = try independentlyExchanged(before);
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, after);
    var checked = try work.document.project.parse(a, after);
    defer checked.deinit();
    const prior = parsed.sourceAST().tables;
    const next = checked.sourceAST().tables;
    for ([_]struct { from: usize, to: usize, segment: u32 }{ .{ .from = 0, .to = 10, .segment = 2 }, .{ .from = 10, .to = 0, .segment = 0 } }) |item| {
        var want = prior.layers[item.from];
        want.segment = item.segment;
        want.key.name = next.layers[item.to].key.name;
        try std.testing.expect(std.meta.eql(want, next.layers[item.to]));
    }
    for (prior.segments, next.segments) |old, new| try std.testing.expect(std.meta.eql(old.layers, new.layers));
    // This source-level preservation case deliberately uses runtime-unadmitted
    // properties. It does not expand the fixed scene runtime profile.
}

const remove_action = "{\"operation\":\"remove_track\",\"document_id\":1,\"expected_revision\":1,\"swap\":null,\"remove_track\":{\"layer\":\"layer-0-harmony\",\"expected_segment\":\"segment-0-dawn\",\"expected_sound\":\"sound-0-harmony\"}}";
const add_action = "{\"operation\":\"add_track\",\"document_id\":1,\"expected_revision\":2,\"swap\":null,\"add_track\":{\"layer\":\"new-track\",\"segment\":\"segment-0-dawn\",\"sound\":\"sound-0-harmony\",\"expected_layer_count\":3}}";
test "V2 remove and add are atomic bounded source transactions with exact undo" {
    const before = try source();
    defer a.free(before);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const removal: edit.TrackRemove = .{ .layer = "layer-0-harmony", .expected_segment = "segment-0-dawn", .expected_sound = "sound-0-harmony" };
    try std.testing.expect(try edit.removeTrack(a, &doc, 1, removal));
    const removed = try a.dupe(u8, doc.source());
    defer a.free(removed);
    var parsed = try work.document.project.parse(a, removed);
    defer parsed.deinit();
    const t = parsed.sourceAST().tables;
    var original = try work.document.project.parse(a, before); defer original.deinit();
    const old_platform = original.sourceAST().tables.platforms[0];
    const new_platform = t.platforms[0];
    try std.testing.expectEqual(old_platform.key.name - 1, new_platform.key.name);
    try std.testing.expectEqual(voice_profile.platformHash(new_platform), new_platform.profile_hash);
    var comparable = new_platform;
    comparable.key.name = old_platform.key.name;
    comparable.profile_hash = old_platform.profile_hash;
    try std.testing.expect(std.meta.eql(old_platform, comparable));
    try std.testing.expectEqual(@as(usize, 15), t.layers.len);
    try std.testing.expectEqual(@as(usize, 16), t.sounds.len);
    try std.testing.expectEqual(@as(u32, 3), t.segments[0].layers.count);
    try std.testing.expectEqual(@as(u32, 3), t.segments[1].layers.first);
    try std.testing.expectEqual(@as(u32, 7), t.segments[2].layers.first);
    try std.testing.expectEqual(@as(u32, 11), t.segments[3].layers.first);
    try std.testing.expect(parsed.sourceAST().lookup(.layers, "layer-0-harmony") == null);
    try std.testing.expect(try doc.undo(2));
    try std.testing.expectEqualStrings(before, doc.source());
    try std.testing.expect(try doc.redo(3));
    try std.testing.expectEqualStrings(removed, doc.source());
    const addition: edit.TrackAdd = .{ .layer = "new-track", .segment = "segment-0-dawn", .sound = "sound-0-harmony", .expected_layer_count = 3 };
    try std.testing.expect(try edit.addTrack(a, &doc, 4, addition));
    var after = try work.document.project.parse(a, doc.source());
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 16), after.sourceAST().tables.layers.len);
    const added_platform = after.sourceAST().tables.platforms[0];
    try std.testing.expectEqual(voice_profile.platformHash(added_platform), added_platform.profile_hash);
    try std.testing.expectEqual(old_platform, added_platform);
    const layer = after.sourceAST().tables.layers[after.sourceAST().lookup(.layers, "new-track").?];
    try std.testing.expectEqual(@as(u32, 0), layer.sound);
    try std.testing.expectEqual(@as(u32, 0), layer.segment);
    try std.testing.expectEqual(@as(f32, 0), layer.gain_db);
    try std.testing.expect(try doc.undo(5));
    try std.testing.expectEqualStrings(removed, doc.source());
}
test "V2 track operations require explicit schema and source replay matches real transactions" {
    const before = try source();
    defer a.free(before);
    const legacy = try planBytes(before, remove_action ++ "," ++ add_action ++ ",{\"operation\":\"save\",\"document_id\":1,\"expected_revision\":3,\"swap\":null}");
    defer a.free(legacy);
    try rejectPlan(legacy);
    const bytes = try std.mem.replaceOwned(u8, a, legacy, "scene-edit/v1", "scene-edit/v2");
    defer a.free(bytes);
    var failure: core.Failure = .{};
    const p = try core.parsePlan(a, bytes, &failure);
    defer p.deinit();
    var result = try core.replay(a, before, &p.value, &failure);
    defer result.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    try std.testing.expect(try edit.removeTrack(a, &doc, 1, p.value.actions[0].remove_track.?));
    try std.testing.expect(try edit.addTrack(a, &doc, 2, p.value.actions[1].add_track.?));
    try std.testing.expectEqualStrings(doc.source(), result.after);
    try std.testing.expectEqual(doc.revision, result.revision);
    const unknown = try std.mem.replaceOwned(u8, a, bytes, "\"expected_layer_count\"", "\"unexpected\"");
    defer a.free(unknown);
    try rejectPlan(unknown);
}
test "V2 track count and stale guards never mutate document or discard redo" {
    const before = try source();
    defer a.free(before);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try load(tmp.dir, before);
    defer doc.deinit();
    const removals = [_]edit.TrackRemove{
        .{ .layer = "layer-0-harmony", .expected_segment = "segment-0-dawn", .expected_sound = "sound-0-harmony" },
        .{ .layer = "layer-1-bass", .expected_segment = "segment-0-dawn", .expected_sound = "sound-1-bass" },
        .{ .layer = "layer-2-motif", .expected_segment = "segment-0-dawn", .expected_sound = "sound-2-motif" },
    };
    for (removals) |op| try std.testing.expect(try edit.removeTrack(a, &doc, doc.revision, op));
    var state = try State.capture(&doc);
    defer state.deinit();
    try std.testing.expectError(error.LastSceneTrack, edit.removeTrack(a, &doc, doc.revision, .{ .layer = "layer-3-percussion", .expected_segment = "segment-0-dawn", .expected_sound = "sound-3-percussion" }));
    try std.testing.expectError(error.UnexpectedTrackMembership, edit.removeTrack(a, &doc, doc.revision, .{ .layer = "layer-3-percussion", .expected_segment = "segment-2-siege", .expected_sound = "sound-3-percussion" }));
    try std.testing.expectError(error.SoundAlreadyAssigned, edit.addTrack(a, &doc, doc.revision, .{ .layer = "new", .segment = "segment-0-dawn", .sound = "sound-3-percussion", .expected_layer_count = 1 }));
    try state.unchanged(&doc);
    try std.testing.expect(try doc.undo(doc.revision));
    const with_redo = try State.capture(&doc);
    defer with_redo.deinit();
    try std.testing.expectError(error.UnexpectedTrackCount, edit.addTrack(a, &doc, doc.revision, .{ .layer = "new", .segment = "segment-0-dawn", .sound = "sound-0-harmony", .expected_layer_count = 1 }));
    try std.testing.expectError(error.StaleRevision, edit.removeTrack(a, &doc, 1, removals[2]));
    try with_redo.unchanged(&doc);
}


test "V2 structural edit rejects tampered platform hash or budget without touching history" {
    const before = try source(); defer a.free(before);
    var parsed = try work.document.project.parse(a, before); defer parsed.deinit();
    const old = parsed.sourceAST().tables.platforms[0];
    const hex = std.fmt.bytesToHex(old.profile_hash, .lower);
    const corrupted = try std.mem.replaceOwned(u8, a, before, &hex, "0000000000000000000000000000000000000000000000000000000000000000"); defer a.free(corrupted);
    const changed_budget = try std.mem.replaceOwned(u8, a, before, "resident_limit_bytes=16777216", "resident_limit_bytes=8388608"); defer a.free(changed_budget);
    for ([_][]const u8{ corrupted, changed_budget }) |invalid| {
        try std.testing.expect(!std.mem.eql(u8, before, invalid));
        var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
        var doc = try load(tmp.dir, invalid); defer doc.deinit();
        // Keep a real redo entry, so a failed candidate cannot silently drop it.
        const commented = try std.mem.concat(a, u8, &.{ invalid, "\n# retained redo\n" }); defer a.free(commented);
        try std.testing.expect(try doc.replace(doc.revision, commented));
        try std.testing.expect(try doc.undo(doc.revision));
        const state = try State.capture(&doc); defer state.deinit();
        try std.testing.expectError(error.InvalidPlatformProfile, edit.removeTrack(a, &doc, doc.revision, .{ .layer = "layer-0-harmony", .expected_segment = "segment-0-dawn", .expected_sound = "sound-0-harmony" }));
        try state.unchanged(&doc);
        try std.testing.expect(try doc.redo(doc.revision));
        try std.testing.expectEqualStrings(commented, doc.source());
        try std.testing.expect(try doc.undo(doc.revision));
        try std.testing.expectEqualStrings(invalid, doc.source());
    }
}
