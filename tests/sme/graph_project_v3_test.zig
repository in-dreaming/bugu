//! Explicit fresh V3 editable projects: real source/Document replay, immutable
//! policy, all16 retained media, complete history and private publication.
const std = @import("std");
const core = @import("sme-author-graph-project-v3");
const create = @import("sme-author-create-scene");
const voice = @import("bugu_audio").runtime.virtual_voice;
const a = std.testing.allocator;
const io = std.testing.io;
const names = [_][]const u8{ "dawn", "pursuit", "siege", "aftermath" };
const change: core.edge_edit.Action = .{ .edge = "edge-1", .expected_from = "pursuit", .expected_to = "siege", .new_from = "dawn", .new_to = "siege" };
fn append(out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const bytes = try std.fmt.allocPrint(a, fmt, args);
    defer a.free(bytes);
    try out.appendSlice(a, bytes);
}
fn sourceBytes() ![]u8 {
    return sourceBytesWithDonor(false);
}
fn sourceBytesWithDonor(extra_layer: bool) ![]u8 {
    const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
    var recipe: create.Recipe = .{ .schema = "bugu.sme.scene-recipe/v2", .generation = 81, .project_name = "editable-v3", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
    inline for (names, 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for (stems, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "native test fixture; no grant inferred" };
    }
    const base = try create.generateProject(a, &recipe);
    defer a.free(base);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, base[0..std.mem.indexOf(u8, base, "[[states]]").?]);
    for (names[0..3], 0..) |name, i| try append(&out, "[[states]]\nid=\"{s}\"\nselector=\"selector-{d}\"\n\n", .{ name, i });
    for (0..3) |i| try append(&out, "[[selectors]]\nid=\"selector-{d}\"\ncandidates={{first={d},count=1}}\n\n", .{ i, i });
    for (names[0..3], 0..) |name, i| try append(&out, "[[candidates]]\nid=\"candidate-{d}\"\nsegment=\"segment-{d}-{s}\"\n\n", .{ i, i, name });
    for (names[0..3], 0..) |name, i| try append(&out, "[[segments]]\nid=\"segment-{d}-{s}\"\nstorage=\"streaming\"\nlayers={{first={d},count={d}}}\ncues={{first={d},count=2}}\nloop_end=384000\n\n", .{ i, name, i + @intFromBool(extra_layer and i != 0), @as(usize, if (extra_layer and i == 0) 2 else 1), 2 * i });
    for (names[0..3], 0..) |name, i| {
        try append(&out, "[[layers]]\nid=\"layer-{d}\"\nsegment=\"segment-{d}-{s}\"\nsound=\"sound-{d}-{s}\"\n\n", .{ i, i, name, i, stems[i] });
        if (extra_layer and i == 0) try append(&out, "[[layers]]\nid=\"layer-extra\"\nsegment=\"segment-0-dawn\"\nsound=\"sound-3-percussion\"\n\n", .{});
    }
    for (names[0..3], 0..) |name, i| try append(&out, "[[cues]]\nid=\"entry-{d}\"\nsegment=\"segment-{d}-{s}\"\nkind=\"entry\"\n\n[[cues]]\nid=\"exit-{d}\"\nsegment=\"segment-{d}-{s}\"\nkind=\"exit\"\ntick=3840\ntail_frames=6000\n\n", .{ i, i, name, i, i, name });
    try append(&out, "[[fills]]\nid=\"unused-zero-step\"\nsource_exit=\"exit-2\"\ntarget_entry=\"entry-0\"\nsteps={{first=0,count=0}}\n\n", .{});
    for (0..3) |i| try append(&out, "[[transitions]]\nid=\"edge-{d}\"\nfrom=\"{s}\"\nto=\"{s}\"\nselector=\"selector-{d}\"\nsource_exit=\"exit-{d}\"\ntarget_entry=\"entry-{d}\"\nsync=\"authored_exit_cue\"\ncompatibility=24\nfade_ticks=240\noverlap_frames=6000\npaths={{first={d},count=1}}\n\n", .{ i, names[i], names[(i + 1) % 3], (i + 1) % 3, i, (i + 1) % 3, i });
    for (0..3) |i| try append(&out, "[[transition_paths]]\nid=\"path-{d}\"\ntransition=\"edge-{d}\"\nsource_exit=\"exit-{d}\"\ntarget_entry=\"entry-{d}\"\n\n", .{ i, i, i, (i + 1) % 3 });
    var parsed = try core.project.parse(a, out.items);
    defer parsed.deinit();
    const profile = parsed.sourceAST().tables.platforms[0];
    const old = std.fmt.bytesToHex(profile.profile_hash, .lower);
    const new = std.fmt.bytesToHex(voice.platformHash(profile), .lower);
    return std.mem.replaceOwned(u8, a, out.items, &old, &new);
}
fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}
fn wav() ![]u8 {
    const bytes = try a.alloc(u8, 44 + 384000 * 2);
    @memset(bytes, 0);
    @memcpy(bytes[0..4], "RIFF");
    put(u32, bytes, 4, @intCast(bytes.len - 8));
    @memcpy(bytes[8..16], "WAVEfmt ");
    put(u32, bytes, 16, 16);
    put(u16, bytes, 20, 1);
    put(u16, bytes, 22, 1);
    put(u32, bytes, 24, 48000);
    put(u32, bytes, 28, 96000);
    put(u16, bytes, 32, 2);
    put(u16, bytes, 34, 16);
    @memcpy(bytes[36..40], "data");
    put(u32, bytes, 40, @intCast(bytes.len - 44));
    for (0..384000) |i| put(i16, bytes, 44 + i * 2, @intFromFloat(@sin(2 * std.math.pi * 120 * @as(f64, @floatFromInt(i)) / 48000) * 900));
    return bytes;
}
fn fixture(parent: std.Io.Dir) !std.Io.Dir {
    return fixtureWithDonor(parent, false);
}
fn fixtureWithDonor(parent: std.Io.Dir, extra_layer: bool) !std.Io.Dir {
    try parent.createDir(io, "input", .default_dir);
    const root = try parent.openDir(io, "input", .{ .follow_symlinks = false });
    errdefer root.close(io);
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    try root.createDir(io, "profiles", .default_dir);
    try root.createDir(io, ".sme-edit-history", .default_dir);
    try root.createDirPath(io, "markers/retained-empty");
    try root.createDirPath(io, ".sme-edit-history/1");
    const text = try sourceBytesWithDonor(extra_layer);
    defer a.free(text);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = text });
    try root.writeFile(io, .{ .sub_path = "explicit-policy.json", .data = core.wire.canonical_policy });
    try root.writeFile(io, .{ .sub_path = "scene-author-v1.json", .data = "{\"schema\":\"bugu.sme.scene-author/v2\",\"opaque_origin\":true}" });
    try root.writeFile(io, .{ .sub_path = "source-provenance.json", .data = "{\"license\":\"retained user declaration\",\"not_v3_authority\":true}" });
    try root.writeFile(io, .{ .sub_path = "scene-script.json", .data = "opaque old script; never editable graph truth" });
    try root.writeFile(io, .{ .sub_path = ".sme-edit-history/1/before.toml", .data = "opaque legacy history bytes" });
    try root.writeFile(io, .{ .sub_path = "markers/notes.txt", .data = "retained marker file" });
    var parsed = try core.project.parse(a, text);
    defer parsed.deinit();
    const media = try wav();
    defer a.free(media);
    for (parsed.sourceAST().sound_sources) |snd| try root.writeFile(io, .{ .sub_path = snd.path, .data = media });
    return root;
}
fn publish(state: *core.State, parent: std.Io.Dir, name: []const u8) !core.Receipt {
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    const receipt = try state.publish(io, parent, name, .none, &status, &failure);
    try std.testing.expect(status.payload_published);
    try std.testing.expectEqual(@as(?u16, 0o700), status.container_mode_at_acquisition);
    return receipt;
}
fn initProject(parent: std.Io.Dir, original: std.Io.Dir) !std.Io.Dir {
    var input = try core.initialize(a, io, original, "explicit-policy.json");
    defer input.deinit();
    const receipt = try publish(&input, parent, "v3");
    try std.testing.expectEqual(@as(usize, 0), receipt.generation);
    return parent.openDir(io, "v3", .{ .follow_symlinks = false });
}
fn planBytes(state: *const core.State, actions: []const core.Action) ![]u8 {
    var plan = state.emptyPlan();
    plan.actions = actions;
    return core.json(a, plan);
}
fn action(state: *const core.State, operation: core.Operation) core.Action {
    return .{ .operation = operation, .expected_revision = state.doc.revision, .expected_source_sha256 = core.Hash.of(state.doc.source()), .retarget = if (operation == .retarget) change else null };
}
fn apply(state: *core.State, operation: core.Operation) !void {
    const bytes = try planBytes(state, &.{action(state, operation)});
    defer a.free(bytes);
    try state.apply(io, bytes);
}
fn expectOpenFailure(root: std.Io.Dir) !void {
    if (core.open(a, io, root)) |value| {
        var bad = value;
        bad.deinit();
        return error.ExpectedOpenFailure;
    } else |_| {}
}
fn read(root: std.Io.Dir, path: []const u8, cap: usize) ![]u8 {
    return core.producer.readFile(a, io, root, path, cap);
}
fn verifySameFile(left: std.Io.Dir, right: std.Io.Dir, path: []const u8, cap: usize) !void {
    const before = try read(left, path, cap);
    defer a.free(before);
    const after = try read(right, path, cap);
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "Document fromSource is unsaved pure bounded parser with revision1 empty history and no IO" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try sourceBytes();
    defer a.free(text);
    var doc = try core.work.Document.fromSource(a, tmp.dir, 7, .{}, text);
    defer doc.deinit();
    try std.testing.expectEqual(@as(u64, 1), doc.revision);
    try std.testing.expect(doc.dirty() and !doc.canUndo() and !doc.canRedo());
    try std.testing.expect(doc.saved_disk == null and doc.saved_draft == null);
    try std.testing.expectEqualStrings(text, doc.source());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "project.toml", .{ .follow_symlinks = false }));
    try std.testing.expectError(error.InvalidWorkspaceLimits, core.work.Document.fromSource(a, tmp.dir, 1, .{ .source_bytes = 0 }, "invalid"));
    try std.testing.expectError(error.DocumentTooLarge, core.work.Document.fromSource(a, tmp.dir, 1, .{ .source_bytes = 1 }, text));
    try std.testing.expectError(error.HistoryFull, core.work.Document.fromSource(a, tmp.dir, 1, .{ .history_bytes = 1 }, text));
    try std.testing.expectError(error.InvalidDocumentId, core.work.Document.fromSource(a, tmp.dir, 0, .{}, text));
}

test "explicit fresh V3 init retarget save reopen undo save redo save preserve source all16 media legacy origin and actual history" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    try expectOpenFailure(original); // V1/V2 source shape and old metadata grant no V3 authority.
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    try std.testing.expect(!state.dirty() and !state.doc.canUndo() and !state.doc.canRedo());
    try std.testing.expectError(error.ProjectAlreadyInitialized, core.initialize(a, io, root, "explicit-policy.json"));
    try apply(&state, .retarget);
    try std.testing.expect(state.dirty() and state.sourceDirty() and state.historyDirty() and state.doc.canUndo());
    try std.testing.expectEqual(@as(u64, 2), state.doc.revision);
    const branch = try a.dupe(u8, state.doc.source());
    defer a.free(branch);
    const artifact = try state.artifact();
    try std.testing.expectEqual(@as(usize, 3), artifact.projection.state_count);
    const saved = try publish(&state, tmp.dir, "branch");
    try std.testing.expectEqual(@as(usize, 1), saved.generation);
    const branch_root = try tmp.dir.openDir(io, "branch", .{ .follow_symlinks = false });
    defer branch_root.close(io);
    const journal_original = try read(branch_root, core.journal_name, core.max_journal_bytes);
    defer a.free(journal_original);
    var journal_tree = try std.json.parseFromSlice(core.Journal, a, journal_original, .{ .allocate = .alloc_always });
    defer journal_tree.deinit();
    const changed_plan = try std.mem.replaceOwned(u8, a, journal_tree.value.generations[0].plan, "edge-1", "missing-edge");
    defer a.free(changed_plan);
    @constCast(journal_tree.value.generations)[0].plan = changed_plan;
    const changed_journal = try core.json(a, journal_tree.value);
    defer a.free(changed_journal);
    try branch_root.writeFile(io, .{ .sub_path = core.journal_name, .data = changed_journal });
    try std.testing.expectError(error.UnknownRecord, core.open(a, io, branch_root));
    try branch_root.writeFile(io, .{ .sub_path = core.journal_name, .data = journal_original });
    var reopened = try core.open(a, io, branch_root);
    defer reopened.deinit();
    try std.testing.expect(!reopened.dirty() and reopened.doc.canUndo() and !reopened.doc.canRedo());
    try std.testing.expectEqual(@as(u64, 2), reopened.saved_revision);
    try std.testing.expectEqualStrings(branch, reopened.doc.source());
    try apply(&reopened, .undo);
    try std.testing.expectEqual(@as(u64, 3), reopened.doc.revision);
    try std.testing.expect(reopened.doc.canRedo());
    _ = try publish(&reopened, tmp.dir, "undone");
    const undo_root = try tmp.dir.openDir(io, "undone", .{ .follow_symlinks = false });
    defer undo_root.close(io);
    var undo = try core.open(a, io, undo_root);
    defer undo.deinit();
    try std.testing.expect(!undo.dirty() and undo.doc.canRedo() and !undo.doc.canUndo());
    try std.testing.expectEqualStrings(undo.origin, undo.doc.source());
    try apply(&undo, .redo);
    try std.testing.expectEqual(@as(u64, 4), undo.doc.revision);
    try std.testing.expectEqualStrings(branch, undo.doc.source());
    _ = try publish(&undo, tmp.dir, "redone");
    const redo_root = try tmp.dir.openDir(io, "redone", .{ .follow_symlinks = false });
    defer redo_root.close(io);
    var redo = try core.open(a, io, redo_root);
    defer redo.deinit();
    try std.testing.expect(!redo.dirty() and redo.doc.canUndo());
    try std.testing.expectEqual(@as(usize, 3), redo.journal.generations.len);
    try std.testing.expectEqual(@as(usize, 3), redo.history_actions);
    var snapshot_buffer: [core.max_output_bytes]u8 = undefined;
    var snapshot_writer = std.Io.Writer.fixed(&snapshot_buffer);
    try core.writeSnapshot(&redo, &snapshot_writer);
    var snapshot = try std.json.parseFromSlice(std.json.Value, a, snapshot_writer.buffered(), .{});
    defer snapshot.deinit();
    try std.testing.expectEqualStrings("bugu.sme.web-draft/v3", snapshot.value.object.get("schema").?.string);
    try std.testing.expect(!snapshot.value.object.contains("cue_timing"));
    try std.testing.expectEqual(@as(usize, 3), snapshot.value.object.get("states").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 3), snapshot.value.object.get("edges").?.array.items.len);
    try std.testing.expect(!snapshot.value.object.get("source_dirty").?.bool and !snapshot.value.object.get("history_dirty").?.bool);
    var bundle_status: core.publication.PublicationStatus = .{};
    var bundle_failure: core.producer.Failure = .{};
    const built = try redo.publishBundle(io, tmp.dir, "compiled", .none, &bundle_status, &bundle_failure);
    try std.testing.expect(bundle_status.payload_published);
    const regenerated = try redo.artifact();
    try std.testing.expect(built.script_sha256.eql(core.Hash.of(regenerated.artifact.script.bytes())));
    try std.testing.expect(built.preview_provenance_sha256.eql(core.Hash.of(regenerated.artifact.provenance.bytes())));
    const compiled_root = try tmp.dir.openDir(io, "compiled", .{ .follow_symlinks = false });
    defer compiled_root.close(io);
    try core.producer.validateInventory(io, compiled_root);
    try expectOpenFailure(compiled_root); // Five-file bundle is never an editable source project.
    for ([_][]const u8{ "source-provenance.json", "scene-author-v1.json", "scene-script.json", ".sme-edit-history/1/before.toml", "markers/notes.txt" }) |path| try verifySameFile(original, redo_root, path, 65536);
    _ = try redo_root.statFile(io, "markers/retained-empty", .{ .follow_symlinks = false });
    var parsed = try core.project.parse(a, redo.doc.source());
    defer parsed.deinit();
    for (parsed.sourceAST().sound_sources) |snd| try verifySameFile(original, redo_root, snd.path, core.max_file_bytes);
    try verifySameFile(original, root, "project.toml", core.max_source_bytes);
    try std.testing.expectError(error.FileNotFound, original.statFile(io, core.policy_name, .{ .follow_symlinks = false }));
}

test "strict V3 plans bind source policy authority revisions and fail atomically including redo and history-only dirty" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    const before = try a.dupe(u8, state.doc.source());
    defer a.free(before);
    const old_plan = try a.dupe(u8, state.plan_bytes);
    defer a.free(old_plan);
    const first = action(&state, .retarget);
    var candidate = try core.work.Document.fromSource(a, root, 1, .{}, before);
    defer candidate.deinit();
    _ = try core.applyAction(a, &candidate, state.policy, first);
    const second: core.Action = .{ .operation = .undo, .expected_revision = 2, .expected_source_sha256 = core.Hash.of(candidate.source()) };
    const bytes = try planBytes(&state, &.{ first, second });
    defer a.free(bytes);
    try state.apply(io, bytes);
    try std.testing.expectEqualStrings(before, state.doc.source());
    try std.testing.expect(!state.sourceDirty() and state.historyDirty() and state.dirty() and state.doc.canRedo());
    const revision = state.doc.revision;
    var invalid = second;
    invalid.expected_revision = 99;
    const rejected = try planBytes(&state, &.{ first, invalid });
    defer a.free(rejected);
    try std.testing.expectError(error.StaleRevision, state.apply(io, rejected));
    try std.testing.expectEqualStrings(before, state.doc.source());
    try std.testing.expectEqualStrings(bytes, state.plan_bytes);
    try std.testing.expectEqual(revision, state.doc.revision);
    try std.testing.expect(state.doc.canRedo());
    var stale = state.emptyPlan();
    stale.expected_provenance_sha256.bytes[0] ^= 1;
    const stale_bytes = try core.json(a, stale);
    defer a.free(stale_bytes);
    try std.testing.expectError(error.StaleGraphAuthority, state.apply(io, stale_bytes));
    stale = state.emptyPlan();
    stale.expected_policy_sha256.bytes[0] ^= 1;
    const policy_bytes = try core.json(a, stale);
    defer a.free(policy_bytes);
    try std.testing.expectError(error.StaleGraphPolicy, state.apply(io, policy_bytes));
    stale = state.emptyPlan();
    stale.expected_project_sha256.bytes[0] ^= 1;
    const source_bytes = try core.json(a, stale);
    defer a.free(source_bytes);
    try std.testing.expectError(error.StaleGraphSource, state.apply(io, source_bytes));
    const legacy = try std.mem.replaceOwned(u8, a, old_plan, core.plan_schema, "bugu.sme.scene-edit/v2");
    defer a.free(legacy);
    try std.testing.expectError(error.UnsupportedVersion, state.apply(io, legacy));
    const quoted = try std.mem.replaceOwned(u8, a, old_plan, "\"expected_revision\":1", "\"expected_revision\":\"1\"");
    defer a.free(quoted);
    try std.testing.expectError(error.UnsignedIntegerRequired, state.apply(io, quoted));
    const unknown = try std.mem.concat(a, u8, &.{ old_plan[0 .. old_plan.len - 1], ",\"gain\":0}" });
    defer a.free(unknown);
    try std.testing.expectError(error.UnknownField, state.apply(io, unknown));
    const raw = try core.json(a, state.emptyPlan());
    defer a.free(raw);
    try state.apply(io, raw);
    try std.testing.expect(!state.dirty() and !state.doc.canUndo() and !state.doc.canRedo());
}

test "V3 authority rejects raw source history policy retained metadata and unused media tamper or missing marker" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    const source = try read(root, "project.toml", core.max_source_bytes);
    defer a.free(source);
    const changed = try std.mem.concat(a, u8, &.{ source, "\n# unjournaled edit\n" });
    defer a.free(changed);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = changed });
    try std.testing.expectError(error.HistorySourceMismatch, core.open(a, io, root));
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
    const policy = try read(root, core.policy_name, core.wire.max_policy_bytes);
    defer a.free(policy);
    const drift = try std.mem.concat(a, u8, &.{ policy, " " });
    defer a.free(drift);
    try root.writeFile(io, .{ .sub_path = core.policy_name, .data = drift });
    try expectOpenFailure(root);
    try root.writeFile(io, .{ .sub_path = core.policy_name, .data = policy });
    const journal = try read(root, core.journal_name, core.max_journal_bytes);
    defer a.free(journal);
    const corrupt = try a.dupe(u8, journal);
    defer a.free(corrupt);
    const offset = std.mem.indexOf(u8, corrupt, "origin_source_sha256\":\"").? + "origin_source_sha256\":\"".len;
    corrupt[offset] = if (corrupt[offset] == '0') '1' else '0';
    try root.writeFile(io, .{ .sub_path = core.journal_name, .data = corrupt });
    try expectOpenFailure(root);
    try root.writeFile(io, .{ .sub_path = core.journal_name, .data = journal });
    var parsed = try core.project.parse(a, source);
    defer parsed.deinit();
    const unused_path = parsed.sourceAST().sound_sources[15].path;
    const media = try read(root, unused_path, core.max_file_bytes);
    defer a.free(media);
    const changed_media = try a.dupe(u8, media);
    defer a.free(changed_media);
    changed_media[100] ^= 1;
    try root.writeFile(io, .{ .sub_path = unused_path, .data = changed_media });
    try std.testing.expectError(error.ProjectAuthorityMismatch, core.open(a, io, root));
    try root.writeFile(io, .{ .sub_path = unused_path, .data = media });
    const legacy = try read(root, "source-provenance.json", 65536);
    defer a.free(legacy);
    try root.writeFile(io, .{ .sub_path = "source-provenance.json", .data = "lost license origin" });
    try std.testing.expectError(error.ProjectAuthorityMismatch, core.open(a, io, root));
    try root.writeFile(io, .{ .sub_path = "source-provenance.json", .data = legacy });
    try root.deleteFile(io, core.policy_name);
    try expectOpenFailure(root);
    try root.writeFile(io, .{ .sub_path = core.policy_name, .data = "{\"schema\":\"bugu.sme.scene-author/v2\"}" });
    try expectOpenFailure(root);
    try root.writeFile(io, .{ .sub_path = core.policy_name, .data = policy });
    try root.writeFile(io, .{ .sub_path = core.history_directory ++ "/unexpected.json", .data = "{}" });
    try std.testing.expectError(error.UnexpectedAuthorityEntry, core.open(a, io, root));
}

test "V3 protects captured inputs and guarded plan and rejects every fresh publication fault atomically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    for ([_]core.Fault{ .reserve, .file_write, .file_sync, .publish }, 0..) |fault, i| {
        var state = try core.initialize(a, io, original, "explicit-policy.json");
        defer state.deinit();
        var status: core.publication.PublicationStatus = .{};
        var failure: core.producer.Failure = .{};
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "fault-{d}", .{i});
        if (state.publish(io, tmp.dir, name, fault, &status, &failure)) |_| return error.ExpectedPublicationFailure else |_| {}
        try std.testing.expect(!status.payload_published);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, name, .{ .follow_symlinks = false }));
        try std.testing.expect(!state.dirty() and !state.doc.canUndo());
        try state.checkOriginal(io);
    }
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    const bytes = try planBytes(&state, &.{action(&state, .retarget)});
    defer a.free(bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "plan.json", .data = bytes });
    try state.apply(io, bytes);
    state.plan_guard = .{ .root = tmp.dir, .path = "plan.json", .bytes = bytes };
    try state.checkOriginal(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "plan.json", .data = "{}" });
    try std.testing.expectError(error.ProtectedPlanChanged, state.checkOriginal(io));
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    try std.testing.expectError(error.ProtectedPlanChanged, state.publish(io, tmp.dir, "blocked", .none, &status, &failure));
    try std.testing.expect(!status.payload_published);
}

test "V3 init compiles all sixteen sources and rejects broken unarranged WAV before reserving output" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const text = try read(original, "project.toml", core.max_source_bytes);
    defer a.free(text);
    var parsed = try core.project.parse(a, text);
    defer parsed.deinit();
    try original.writeFile(io, .{ .sub_path = parsed.sourceAST().sound_sources[15].path, .data = "not a WAV" });
    var state = try core.initialize(a, io, original, "explicit-policy.json");
    defer state.deinit();
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    if (state.publish(io, tmp.dir, "invalid", .none, &status, &failure)) |_| return error.ExpectedQualityFailure else |_| {}
    try std.testing.expect(!status.payload_published and !status.container_retained);
    try std.testing.expectEqual(@as(@FieldType(core.producer.Failure, "stage"), .compile), failure.stage);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "invalid", .{ .follow_symlinks = false }));
}

test "V3 rejects symlink input and unsafe paths without publication and enforces bounded plan action counts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    try std.testing.expectError(error.InvalidProjectPath, core.initialize(a, io, original, "../policy.json"));
    try std.testing.expectError(error.OutputInsideProject, core.outside(io, original, original));
    try original.symLink(io, "../audio", "markers/link", .{ .is_directory = true });
    try std.testing.expectError(error.UnsafeProjectEntry, core.initialize(a, io, original, "explicit-policy.json"));
    try original.deleteFile(io, "markers/link");
    var state = try core.initialize(a, io, original, "explicit-policy.json");
    defer state.deinit();
    var commands: [core.max_plan_actions + 1]core.Action = undefined;
    for (&commands) |*command| command.* = action(&state, .undo);
    const too_many = try planBytes(&state, &commands);
    defer a.free(too_many);
    try std.testing.expectError(error.ResourceLimitExceeded, core.parsePlan(a, too_many));
    const too_large = try a.alloc(u8, core.max_plan_bytes + 1);
    defer a.free(too_large);
    @memset(too_large, ' ');
    try std.testing.expectError(error.ResourceLimitExceeded, core.parsePlan(a, too_large));
    const no_op = action(&state, .undo);
    try std.testing.expect(!try core.applyAction(a, &state.doc, state.policy, no_op));
    try std.testing.expectEqual(@as(u64, 1), state.doc.revision);
}

test "V3 whole-plan allocation failures preserve a nonempty redo tail and selected plan" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    const first = action(&state, .retarget);
    var candidate = try core.work.Document.fromSource(a, root, 1, .{}, state.saved);
    defer candidate.deinit();
    _ = try core.applyAction(a, &candidate, state.policy, first);
    const undo: core.Action = .{ .operation = .undo, .expected_revision = 2, .expected_source_sha256 = core.Hash.of(candidate.source()) };
    const original_plan = try planBytes(&state, &.{ first, undo });
    defer a.free(original_plan);
    try state.apply(io, original_plan);
    try std.testing.expect(state.doc.canRedo());
    const redo: core.Action = .{ .operation = .redo, .expected_revision = 3, .expected_source_sha256 = core.Hash.of(state.doc.source()) };
    const bytes = try planBytes(&state, &.{ first, undo, redo });
    defer a.free(bytes);
    for ([_]usize{ 0, 1, 4, 16, 64 }) |position| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = position });
        state.allocator = failing.allocator();
        const outcome = state.apply(io, bytes);
        state.allocator = a;
        try std.testing.expectError(error.OutOfMemory, outcome);
        try std.testing.expectEqualStrings(state.saved, state.doc.source());
        try std.testing.expectEqualStrings(original_plan, state.plan_bytes);
        try std.testing.expectEqual(@as(u64, 3), state.doc.revision);
        try std.testing.expect(!state.doc.canUndo() and state.doc.canRedo() and state.dirty() and !state.sourceDirty());
    }
}

test "V3 admits complete64 command8 generation history and rejects65th command ninth save" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    var root = try initProject(tmp.dir, original);
    defer root.close(io);
    for (0..core.max_generations) |generation| {
        var next: std.Io.Dir = undefined;
        {
            var state = try core.open(a, io, root);
            defer state.deinit();
            var actions: [8]core.Action = undefined;
            for (&actions) |*command| command.* = action(&state, .undo);
            const bytes = try planBytes(&state, &actions);
            defer a.free(bytes);
            try state.apply(io, bytes);
            try std.testing.expect(state.dirty() and !state.sourceDirty());
            var name_buffer: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buffer, "generation-{d}", .{generation + 1});
            const receipt = try publish(&state, tmp.dir, name);
            try std.testing.expectEqual(generation + 1, receipt.generation);
            next = try tmp.dir.openDir(io, name, .{ .follow_symlinks = false });
        }
        root.close(io);
        root = next;
    }
    var final = try core.open(a, io, root);
    defer final.deinit();
    try std.testing.expectEqual(@as(usize, 64), final.history_actions);
    try std.testing.expectEqual(@as(u64, 1), final.doc.revision);
    try std.testing.expect(!final.dirty());
    const too_many = try planBytes(&final, &.{action(&final, .undo)});
    defer a.free(too_many);
    try std.testing.expectError(error.ResourceLimitExceeded, final.apply(io, too_many));
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    try std.testing.expectError(error.ResourceLimitExceeded, final.publish(io, tmp.dir, "ninth", .none, &status, &failure));
    try std.testing.expect(!status.payload_published and !status.container_retained);
}

test "V3 rejects overbounded retained file inventory and nested directory depth" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    try original.createDirPath(io, "markers/a/b/c/d/e/f/g/h");
    try std.testing.expectError(error.ResourceLimitExceeded, core.initialize(a, io, original, "explicit-policy.json"));
    try original.deleteTree(io, "markers/a");
    for (0..core.max_files) |i| {
        var buffer: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "retained-{d}.txt", .{i});
        try original.writeFile(io, .{ .sub_path = path, .data = "" });
    }
    try std.testing.expectError(error.ResourceLimitExceeded, core.initialize(a, io, original, "explicit-policy.json"));
}

const split_change: core.structure_edit.SplitState = .{ .state = "dawn", .layer = "layer-extra", .new_state = "quiet", .new_edge = "dawn-quiet" };
const merge_change: core.structure_edit.MergeState = .{ .state = "quiet", .expected_predecessor = "dawn", .expected_edge = "dawn-quiet" };
const add_change: core.structure_edit.AddEdge = .{ .edge = "pursuit-quiet", .from = "pursuit", .to = "quiet" };
const remove_change: core.structure_edit.RemoveEdge = .{ .edge = "pursuit-quiet", .expected_from = "pursuit", .expected_to = "quiet" };
fn structuralAction(doc: *const core.work.Document, operation: core.Operation) core.Action {
    return .{
        .operation = operation,
        .expected_revision = doc.revision,
        .expected_source_sha256 = core.Hash.of(doc.source()),
        .split_state = if (operation == .split_state) split_change else null,
        .merge_state = if (operation == .merge_state) merge_change else null,
        .add_edge = if (operation == .add_edge) add_change else null,
        .remove_edge = if (operation == .remove_edge) remove_change else null,
    };
}
fn envelope(action_json: []const u8) ![]u8 {
    const hash = "0" ** 64;
    return std.mem.concat(a, u8, &.{ "{\"schema\":\"bugu.sme.scene-edit/v3\",\"expected_project_sha256\":\"" ++ hash ++ "\",\"expected_policy_sha256\":\"" ++ hash ++ "\",\"expected_provenance_sha256\":\"" ++ hash ++ "\",\"expected_revision\":1,\"actions\":[", action_json, "]}" });
}
fn planRejected(action_json: []const u8) !void {
    const bytes = try envelope(action_json);
    defer a.free(bytes);
    if (core.parsePlan(a, bytes)) |value| {
        var accepted = value;
        accepted.deinit();
        return error.ExpectedPlanFailure;
    } else |_| {}
}

test "V3 structural plans require exact operation named payloads and valid authored string IDs" {
    const common = "\"expected_revision\":1,\"expected_source_sha256\":\"" ++ "0" ** 64 ++ "\"";
    const cases = [_]struct { operation: []const u8, payload: []const u8 }{
        .{ .operation = "set_node_position", .payload = "{\"state\":\"dawn\",\"x\":120,\"y\":280}" },
        .{ .operation = "split_state", .payload = "{\"state\":\"dawn\",\"layer\":\"layer-extra\",\"new_state\":\"quiet\",\"new_edge\":\"dawn-quiet\"}" },
        .{ .operation = "merge_state", .payload = "{\"state\":\"quiet\",\"expected_predecessor\":\"dawn\",\"expected_edge\":\"dawn-quiet\"}" },
        .{ .operation = "add_edge", .payload = "{\"edge\":\"shortcut\",\"from\":\"dawn\",\"to\":\"siege\"}" },
        .{ .operation = "remove_edge", .payload = "{\"edge\":\"shortcut\",\"expected_from\":\"dawn\",\"expected_to\":\"siege\"}" },
    };
    for (cases) |case| {
        const command = try std.fmt.allocPrint(a, "{{\"operation\":\"{s}\"," ++ common ++ ",\"{s}\":{s}}}", .{ case.operation, case.operation, case.payload });
        defer a.free(command);
        const bytes = try envelope(command);
        defer a.free(bytes);
        var parsed = try core.parsePlan(a, bytes);
        defer parsed.deinit();
        try std.testing.expectEqualStrings(case.operation, @tagName(parsed.value.actions[0].operation));
        const encoded = try core.json(a, parsed.value);
        defer a.free(encoded);
        try std.testing.expectEqualStrings(bytes, encoded);
        const missing = try std.fmt.allocPrint(a, "{{\"operation\":\"{s}\"," ++ common ++ "}}", .{case.operation});
        defer a.free(missing);
        try planRejected(missing);
        const null_payload = try std.fmt.allocPrint(a, "{{\"operation\":\"{s}\"," ++ common ++ ",\"{s}\":null}}", .{ case.operation, case.operation });
        defer a.free(null_payload);
        try planRejected(null_payload);
        const extra = try std.fmt.allocPrint(a, "{{\"operation\":\"{s}\"," ++ common ++ ",\"{s}\":{s},\"retarget\":null}}", .{ case.operation, case.operation, case.payload });
        defer a.free(extra);
        try planRejected(extra);
        const wrong = try std.fmt.allocPrint(a, "{{\"operation\":\"undo\"," ++ common ++ ",\"{s}\":{s}}}", .{ case.operation, case.payload });
        defer a.free(wrong);
        try planRejected(wrong);
        const unknown_field = try std.fmt.allocPrint(a, "{{\"operation\":\"{s}\"," ++ common ++ ",\"{s}\":{s},\"extra\":\"no\"}}}}", .{ case.operation, case.operation, case.payload[0 .. case.payload.len - 1] });
        defer a.free(unknown_field);
        try planRejected(unknown_field);
    }
    try planRejected("{\"operation\":\"split_state\"," ++ common ++ ",\"merge_state\":{\"state\":\"quiet\",\"expected_predecessor\":\"dawn\",\"expected_edge\":\"dawn-quiet\"}}");
    try planRejected("{\"operation\":\"add_edge\"," ++ common ++ ",\"add_edge\":{\"edge\":\"\",\"from\":\"dawn\",\"to\":\"siege\"}}");
    try planRejected("{\"operation\":\"add_edge\"," ++ common ++ ",\"add_edge\":{\"edge\":42,\"from\":\"dawn\",\"to\":\"siege\"}}");
    try planRejected("{\"operation\":\"add_edge\"," ++ common ++ ",\"add_edge\":{\"edge\":\"bad\\u0000id\",\"from\":\"dawn\",\"to\":\"siege\"}}");
    try planRejected("{\"operation\":\"remove_edge\"," ++ common ++ ",\"remove_edge\":{\"edge\":\"shortcut\",\"expected_from\":\"dawn\"}}");
    try planRejected("{\"operation\":\"remove_edge\"," ++ common ++ ",\"remove_edge\":{\"edge\":\"shortcut\",\"edge\":\"other\",\"expected_from\":\"dawn\",\"expected_to\":\"siege\"}}");
    try planRejected("{\"operation\":\"delete_state\"," ++ common ++ "}");
}

test "V3 node position plans reject malformed numeric coordinates mixed variants and duplicate fields" {
    const common = "\"operation\":\"set_node_position\",\"expected_revision\":1,\"expected_source_sha256\":\"" ++ "0" ** 64 ++ "\",\"set_node_position\":";
    for ([_][]const u8{
        "{\"state\":\"dawn\",\"x\":-1,\"y\":0}",
        "{\"state\":\"dawn\",\"x\":1.0,\"y\":0}",
        "{\"state\":\"dawn\",\"x\":1e2,\"y\":0}",
        "{\"state\":\"dawn\",\"x\":\"1\",\"y\":0}",
        "{\"state\":\"dawn\",\"x\":true,\"y\":0}",
        "{\"state\":\"dawn\",\"x\":4097,\"y\":0}",
        "{\"state\":\"dawn\",\"x\":0}",
        "{\"state\":\"dawn\",\"x\":0,\"x\":1,\"y\":0}",
        "{\"state\":\"bad\\u0000state\",\"x\":0,\"y\":0}",
    }) |payload| {
        const bytes = try std.mem.concat(a, u8, &.{ "{", common, payload, "}" });
        defer a.free(bytes);
        try planRejected(bytes);
    }
}

test "V3 canvas native publication reopens positions with exact undo redo history and unchanged bank script" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    const before = try a.dupe(u8, state.doc.source());
    defer a.free(before);
    const old_artifact = try state.artifact();
    var failure: core.producer.Failure = .{};
    var old_bundle = try state.compile(&failure);
    defer old_bundle.deinit();
    const position: core.Action = .{ .operation = .set_node_position, .expected_revision = state.doc.revision, .expected_source_sha256 = core.Hash.of(state.doc.source()), .set_node_position = .{ .state = "dawn", .x = 152, .y = 288 } };
    const plan = try planBytes(&state, &.{position});
    defer a.free(plan);
    try state.apply(io, plan);
    const after = try a.dupe(u8, state.doc.source());
    defer a.free(after);
    const new_artifact = try state.artifact();
    try std.testing.expectEqualDeep(old_artifact.projection, new_artifact.projection);
    try std.testing.expectEqualStrings(old_artifact.artifact.script.bytes(), new_artifact.artifact.script.bytes());
    var new_bundle = try state.compile(&failure);
    defer new_bundle.deinit();
    try std.testing.expectEqualStrings(old_bundle.inputs().bank, new_bundle.inputs().bank);
    try std.testing.expect(state.sourceDirty() and state.historyDirty() and state.doc.canUndo());
    _ = try publish(&state, tmp.dir, "positioned");
    const saved_root = try tmp.dir.openDir(io, "positioned", .{ .follow_symlinks = false });
    defer saved_root.close(io);
    var saved = try core.open(a, io, saved_root);
    defer saved.deinit();
    try std.testing.expectEqualStrings(after, saved.doc.source());
    try std.testing.expectEqualStrings(plan, saved.journal.generations[0].plan);
    try std.testing.expect(!saved.dirty() and saved.doc.canUndo() and !saved.doc.canRedo());
    var output: [core.max_output_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&output);
    try core.writeSnapshot(&saved, &writer);
    var snapshot = try std.json.parseFromSlice(std.json.Value, a, writer.buffered(), .{});
    defer snapshot.deinit();
    const author_layout = snapshot.value.object.get("author_layout").?;
    try std.testing.expectEqualStrings(core.layout_edit.schema, author_layout.object.get("schema").?.string);
    const positions = author_layout.object.get("positions").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), positions.len);
    try std.testing.expectEqualStrings("dawn", positions[0].object.get("state").?.string);
    try std.testing.expectEqual(@as(i64, 152), positions[0].object.get("x").?.integer);
    try apply(&saved, .undo);
    try std.testing.expectEqualStrings(before, saved.doc.source());
    _ = try publish(&saved, tmp.dir, "position-undone");
    const undone_root = try tmp.dir.openDir(io, "position-undone", .{ .follow_symlinks = false });
    defer undone_root.close(io);
    var undone = try core.open(a, io, undone_root);
    defer undone.deinit();
    try std.testing.expect(undone.doc.canRedo() and !undone.dirty());
    try apply(&undone, .redo);
    try std.testing.expectEqualStrings(after, undone.doc.source());
    _ = try publish(&undone, tmp.dir, "position-redone");
    const redone_root = try tmp.dir.openDir(io, "position-redone", .{ .follow_symlinks = false });
    defer redone_root.close(io);
    var redone = try core.open(a, io, redone_root);
    defer redone.deinit();
    try std.testing.expectEqualStrings(after, redone.doc.source());
    try std.testing.expect(redone.doc.canUndo() and !redone.dirty());
    try verifySameFile(original, root, "project.toml", core.max_source_bytes);
    try verifySameFile(root, redone_root, core.origin_name, core.max_source_bytes);
    try verifySameFile(root, redone_root, core.policy_name, core.wire.max_policy_bytes);
    var original_source = try core.project.parse(a, before);
    defer original_source.deinit();
    for (original_source.sourceAST().sound_sources) |sound| try verifySameFile(root, redone_root, sound.path, core.max_file_bytes);
}

fn recordAction(doc: *core.work.Document, policy: []const u8, actions: *std.ArrayList(core.Action), operation: core.Operation) !void {
    const command = structuralAction(doc, operation);
    try std.testing.expect(try core.applyAction(a, doc, policy, command));
    try actions.append(a, command);
}
fn expectStructure(text: []const u8, states: usize, edges: usize, donor_layers: usize) !void {
    var parsed = try core.project.parse(a, text);
    defer parsed.deinit();
    const ast = parsed.sourceAST();
    const graph = try core.source.profileV3(ast, null);
    try std.testing.expectEqual(states, graph.state_count);
    try std.testing.expectEqual(edges, graph.edge_count);
    const donor = ast.lookup(.states, "dawn").?;
    try std.testing.expectEqual(donor_layers, graph.states[donor].layer_range.count);
    try std.testing.expectEqual(@as(usize, 16), ast.sound_sources.len);
}

test "V3 structural save reopens complete split merge add remove history and durable redo with unchanged original16 media" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixtureWithDonor(tmp.dir, true);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    var doc = try core.work.Document.fromSource(a, root, 1, .{}, state.doc.source());
    defer doc.deinit();
    var actions: std.ArrayList(core.Action) = .empty;
    defer actions.deinit(a);
    for ([_]core.Operation{ .split_state, .add_edge, .remove_edge, .merge_state }, 0..) |operation, i| {
        const before = try a.dupe(u8, doc.source());
        defer a.free(before);
        try recordAction(&doc, state.policy, &actions, operation);
        try expectStructure(doc.source(), if (i == 3) 3 else 4, if (i == 1) 5 else if (i == 3) 3 else 4, if (i == 3) 2 else 1);
        const changed = try a.dupe(u8, doc.source());
        defer a.free(changed);
        try recordAction(&doc, state.policy, &actions, .undo);
        try std.testing.expectEqualStrings(before, doc.source());
        try recordAction(&doc, state.policy, &actions, .redo);
        try std.testing.expectEqualStrings(changed, doc.source());
    }
    const merged = try a.dupe(u8, doc.source());
    defer a.free(merged);
    try recordAction(&doc, state.policy, &actions, .undo);
    try expectStructure(doc.source(), 4, 4, 1);
    const split = try a.dupe(u8, doc.source());
    defer a.free(split);
    const bytes = try planBytes(&state, actions.items);
    defer a.free(bytes);
    try state.apply(io, bytes);
    try std.testing.expectEqualStrings(split, state.doc.source());
    try std.testing.expect(state.doc.canRedo());
    const receipt = try publish(&state, tmp.dir, "structural");
    try std.testing.expectEqual(@as(u64, 14), receipt.final_revision);
    const saved_root = try tmp.dir.openDir(io, "structural", .{ .follow_symlinks = false });
    defer saved_root.close(io);
    var saved = try core.open(a, io, saved_root);
    defer saved.deinit();
    try std.testing.expectEqualStrings(split, saved.doc.source());
    try std.testing.expect(saved.doc.canUndo() and saved.doc.canRedo() and !saved.dirty());
    try std.testing.expectEqual(@as(usize, 13), saved.history_actions);
    try std.testing.expectEqualStrings(bytes, saved.journal.generations[0].plan);
    var saved_plan = try core.parsePlan(a, saved.journal.generations[0].plan);
    defer saved_plan.deinit();
    try std.testing.expectEqual(@as(usize, 13), saved_plan.value.actions.len);
    try apply(&saved, .redo);
    try std.testing.expectEqualStrings(merged, saved.doc.source());
    try expectStructure(saved.doc.source(), 3, 3, 2);
    _ = try publish(&saved, tmp.dir, "structural-redone");
    const redo_root = try tmp.dir.openDir(io, "structural-redone", .{ .follow_symlinks = false });
    defer redo_root.close(io);
    var reopened = try core.open(a, io, redo_root);
    defer reopened.deinit();
    try std.testing.expectEqualStrings(merged, reopened.doc.source());
    try std.testing.expect(!reopened.doc.canRedo() and reopened.doc.canUndo() and !reopened.dirty());
    try std.testing.expectEqual(@as(usize, 14), reopened.history_actions);
    try std.testing.expectEqual(@as(usize, 2), reopened.journal.generations.len);
    try std.testing.expectEqual(@as(u64, 15), reopened.doc.revision);
    try verifySameFile(original, root, "project.toml", core.max_source_bytes);
    try verifySameFile(root, redo_root, core.origin_name, core.max_source_bytes);
    try verifySameFile(root, redo_root, core.policy_name, core.wire.max_policy_bytes);
    for ([_][]const u8{ "source-provenance.json", "scene-author-v1.json", "scene-script.json", ".sme-edit-history/1/before.toml", "markers/notes.txt" }) |path| try verifySameFile(original, redo_root, path, 65536);
    var media = try core.project.parse(a, reopened.origin);
    defer media.deinit();
    try std.testing.expectEqual(@as(usize, 16), media.sourceAST().sound_sources.len);
    for (media.sourceAST().sound_sources) |snd| {
        try verifySameFile(original, saved_root, snd.path, core.max_file_bytes);
        try verifySameFile(original, redo_root, snd.path, core.max_file_bytes);
    }
    // Correctly-shaped JSON carrying a changed authored identity is replayed,
    // not trusted as a saved snapshot or repaired against the current source.
    const journal_bytes = try read(saved_root, core.journal_name, core.max_journal_bytes);
    defer a.free(journal_bytes);
    const corrupted = try std.mem.replaceOwned(u8, a, journal_bytes, "layer-extra", "layer-absent");
    defer a.free(corrupted);
    try saved_root.writeFile(io, .{ .sub_path = core.journal_name, .data = corrupted });
    try expectOpenFailure(saved_root);
    try saved_root.writeFile(io, .{ .sub_path = core.journal_name, .data = journal_bytes });
}

test "V3 failed structural plans and typed wrong payload preserve exact draft plan redo and source authority" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixtureWithDonor(tmp.dir, true);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    var doc = try core.work.Document.fromSource(a, root, 1, .{}, state.doc.source());
    defer doc.deinit();
    const split = structuralAction(&doc, .split_state);
    _ = try core.applyAction(a, &doc, state.policy, split);
    const undo = structuralAction(&doc, .undo);
    _ = try core.applyAction(a, &doc, state.policy, undo);
    const current = try planBytes(&state, &.{ split, undo });
    defer a.free(current);
    try state.apply(io, current);
    try std.testing.expect(state.doc.canRedo() and state.historyDirty() and !state.sourceDirty());
    const before = try a.dupe(u8, state.doc.source());
    defer a.free(before);
    const revision = state.doc.revision;
    const redo_entries = state.doc.redo_history.len;
    const redo_bytes = state.doc.redo_history.bytes;
    const redo = structuralAction(&doc, .redo);
    _ = try core.applyAction(a, &doc, state.policy, redo);
    var invalid = structuralAction(&doc, .add_edge);
    invalid.add_edge = .{ .edge = "self", .from = "quiet", .to = "quiet" };
    const rejected = try planBytes(&state, &.{ split, undo, redo, invalid });
    defer a.free(rejected);
    if (state.apply(io, rejected)) |_| return error.ExpectedApplyFailure else |_| {}
    const retry = try planBytes(&state, &.{ split, undo, redo });
    defer a.free(retry);
    for ([_]usize{ 0, 1, 4, 16, 64 }) |position| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = position });
        state.allocator = failing.allocator();
        const outcome = state.apply(io, retry);
        state.allocator = a;
        try std.testing.expectError(error.OutOfMemory, outcome);
        try std.testing.expectEqualStrings(before, state.doc.source());
        try std.testing.expectEqualStrings(current, state.plan_bytes);
        try std.testing.expectEqual(revision, state.doc.revision);
        try std.testing.expectEqual(redo_entries, state.doc.redo_history.len);
        try std.testing.expectEqual(redo_bytes, state.doc.redo_history.bytes);
        try std.testing.expect(state.doc.canRedo() and state.historyDirty() and !state.sourceDirty());
    }
    for ([_]core.Operation{ .split_state, .merge_state, .add_edge, .remove_edge, .undo, .redo }) |operation| {
        var wrong = structuralAction(&state.doc, operation);
        wrong.retarget = change;
        try std.testing.expectError(error.UnexpectedRetarget, core.applyAction(a, &state.doc, state.policy, wrong));
    }
    for ([_]core.Operation{ .split_state, .merge_state, .add_edge, .remove_edge }) |operation| {
        const missing: core.Action = .{ .operation = operation, .expected_revision = revision, .expected_source_sha256 = core.Hash.of(state.doc.source()) };
        try std.testing.expectError(error.MissingActionPayload, core.applyAction(a, &state.doc, state.policy, missing));
    }
    var wrong_undo = structuralAction(&state.doc, .undo);
    wrong_undo.add_edge = add_change;
    try std.testing.expectError(error.UnexpectedActionPayload, core.applyAction(a, &state.doc, state.policy, wrong_undo));
    try std.testing.expectEqualStrings(before, state.doc.source());
    try std.testing.expectEqualStrings(current, state.plan_bytes);
    try std.testing.expectEqual(revision, state.doc.revision);
    try std.testing.expectEqual(redo_entries, state.doc.redo_history.len);
    try state.checkOriginal(io);
    try verifySameFile(original, root, "project.toml", core.max_source_bytes);
}

test "explicit Cue policy saves source and complete history then reopens undo and redo without upgrading legacy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    try original.writeFile(io, .{ .sub_path = "explicit-policy.json", .data = core.wire.canonical_cue_policy });
    var fresh = try core.initialize(a, io, original, "explicit-policy.json");
    defer fresh.deinit();
    _ = try publish(&fresh, tmp.dir, "timed");
    const timed = try tmp.dir.openDir(io, "timed", .{});
    defer timed.close(io);
    var state = try core.open(a, io, timed);
    defer state.deinit();
    const before = try a.dupe(u8, state.doc.source());
    defer a.free(before);
    var change_cue = action(&state, .set_exit_cue);
    change_cue.set_exit_cue = .{ .state = "dawn", .segment = "segment-0-dawn", .cue = "exit-0", .expected_tick = 3840, .tick = 3001 };
    const bytes = try planBytes(&state, &.{change_cue});
    defer a.free(bytes);
    try state.apply(io, bytes);
    const changed = try a.dupe(u8, state.doc.source());
    defer a.free(changed);
    try std.testing.expect(!std.mem.eql(u8, before, changed));
    _ = try publish(&state, tmp.dir, "edited-cue");
    const edited = try tmp.dir.openDir(io, "edited-cue", .{});
    defer edited.close(io);
    var reopened = try core.open(a, io, edited);
    defer reopened.deinit();
    try std.testing.expectEqualStrings(changed, reopened.doc.source());
    try std.testing.expectEqualStrings(core.wire.canonical_cue_policy, reopened.policy);
    var snapshot_buffer: [128 * 1024]u8 = undefined;
    var snapshot = std.Io.Writer.fixed(&snapshot_buffer);
    try core.writeSnapshot(&reopened, &snapshot);
    var view = try std.json.parseFromSlice(std.json.Value, a, snapshot.buffered(), .{});
    defer view.deinit();
    const timing = view.value.object.get("cue_timing").?.object;
    try std.testing.expectEqualStrings("bugu.sme.exit-cue-timing/v1", timing.get("schema").?.string);
    try std.testing.expectEqual(@as(i64, 3001), timing.get("states").?.array.items[0].object.get("tick").?.integer);
    try std.testing.expectEqual(@as(i64, 75025), timing.get("states").?.array.items[0].object.get("frame").?.integer);

    try apply(&reopened, .undo);
    try std.testing.expectEqualStrings(before, reopened.doc.source());
    _ = try publish(&reopened, tmp.dir, "undo-cue");
    const undo_dir = try tmp.dir.openDir(io, "undo-cue", .{});
    defer undo_dir.close(io);
    var undo = try core.open(a, io, undo_dir);
    defer undo.deinit();
    try std.testing.expect(undo.doc.canRedo());
    try apply(&undo, .redo);
    try std.testing.expectEqualStrings(changed, undo.doc.source());
    try verifySameFile(original, edited, "scene-author-v1.json", 1024);
    try verifySameFile(original, edited, "source-provenance.json", 1024);
}

// Source-only addition: these cases require the real existing 16-source/native
// fixture if executed. No Save, reopen, media or DSP pass is claimed here.
const fixed_sidechain_definition = "{\"schema\":\"bugu.sme.fixed-sidechain-author/v1\",\"profile\":\"v3_stinger_fixed_bus_sidechain_v1\",\"music_gain_db\":-12,\"sidechain_enabled\":true}";
fn smallOverlayWave() [46]u8 {
    var bytes: [46]u8 = @splat(0);
    @memcpy(bytes[0..4], "RIFF");
    put(u32, &bytes, 4, 38);
    @memcpy(bytes[8..16], "WAVEfmt ");
    put(u32, &bytes, 16, 16);
    put(u16, &bytes, 20, 1);
    put(u16, &bytes, 22, 1);
    put(u32, &bytes, 24, 48000);
    put(u32, &bytes, 28, 96000);
    put(u16, &bytes, 32, 2);
    put(u16, &bytes, 34, 16);
    @memcpy(bytes[36..40], "data");
    put(u32, &bytes, 40, 2);
    put(i16, &bytes, 44, 4096);
    return bytes;
}
fn applySidechainPlan(state: *core.State, expected_wav: []const u8) !void {
    const hash = std.fmt.bytesToHex(core.stinger_edit.overlay.hash(expected_wav), .lower);
    const overlay = try core.json(a, .{ .schema = core.stinger_edit.overlay.schema, .stinger_id = "0000000000000101", .source_path = "audio/stinger.wav", .audio_sha256 = @as([]const u8, &hash), .frames = @as(u32, 1), .sync = "next_beat" });
    defer a.free(overlay);
    var draft = try core.work.Document.fromSource(a, state.root, 1, .{}, state.doc.source());
    defer draft.deinit();
    var actions: [4]core.Action = undefined;
    actions[0] = .{ .operation = .set_stinger_overlay, .expected_revision = draft.revision, .expected_source_sha256 = core.Hash.of(draft.source()), .set_stinger_overlay = .{ .definition = overlay } };
    _ = try core.applyAction(a, &draft, state.policy, actions[0]);
    try std.testing.expectError(error.UnsupportedLayerSoundSwapProfile, core.applyAction(a, &draft, state.policy, swapAction(&draft)));
    try std.testing.expectError(error.UnsupportedLayerMembershipProfile, core.applyAction(a, &draft, state.policy, addLayerAction(&draft)));
    actions[1] = .{ .operation = .set_fixed_sidechain, .expected_revision = draft.revision, .expected_source_sha256 = core.Hash.of(draft.source()), .set_fixed_sidechain = .{ .definition = fixed_sidechain_definition } };
    _ = try core.applyAction(a, &draft, state.policy, actions[1]);
    try std.testing.expectError(error.UnsupportedLayerMembershipProfile, core.applyAction(a, &draft, state.policy, addLayerAction(&draft)));
    actions[2] = .{ .operation = .undo, .expected_revision = draft.revision, .expected_source_sha256 = core.Hash.of(draft.source()) };
    _ = try core.applyAction(a, &draft, state.policy, actions[2]);
    actions[3] = .{ .operation = .redo, .expected_revision = draft.revision, .expected_source_sha256 = core.Hash.of(draft.source()) };
    _ = try core.applyAction(a, &draft, state.policy, actions[3]);
    const bytes = try planBytes(state, &actions);
    defer a.free(bytes);
    try state.apply(io, bytes);
    try std.testing.expectEqualStrings(draft.source(), state.doc.source());
    try std.testing.expectEqual(draft.revision, state.doc.revision);
}

test "fixed sidechain real author Save and fresh open retain exact source WAV replay and inner-only receipt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const overlay = smallOverlayWave();
    try original.writeFile(io, .{ .sub_path = "audio/stinger.wav", .data = &overlay });
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    try applySidechainPlan(&state, &overlay);
    const exact_source = try a.dupe(u8, state.doc.source());
    defer a.free(exact_source);
    const exact_plan = try a.dupe(u8, state.plan_bytes);
    defer a.free(exact_plan);
    const receipt = try publish(&state, tmp.dir, "sidechain-saved");
    try std.testing.expectEqualStrings("bugu.sme.fixed-sidechain-edit-project-result/v1", receipt.schema);
    try std.testing.expect(receipt.compile_validation.? == .fixed_sidechain_inner);
    try std.testing.expect(!receipt.runtime_qualified.?);
    try std.testing.expectEqual(@as(u64, 5), receipt.final_revision);
    const saved_root = try tmp.dir.openDir(io, "sidechain-saved", .{ .follow_symlinks = false });
    defer saved_root.close(io);
    var reopened = try core.open(a, io, saved_root);
    defer reopened.deinit();
    try std.testing.expectEqualStrings(exact_source, reopened.doc.source());
    try std.testing.expectEqualStrings(exact_source, reopened.saved);
    try std.testing.expectEqual(@as(u64, 5), reopened.saved_revision);
    try std.testing.expectEqual(@as(usize, 4), reopened.history_actions);
    try std.testing.expectEqualStrings(exact_plan, reopened.journal.generations[0].plan);
    try std.testing.expect(!reopened.dirty() and reopened.doc.canUndo() and !reopened.doc.canRedo());
    try verifySameFile(original, saved_root, "audio/stinger.wav", 46);
    try verifySameFile(root, saved_root, core.origin_name, core.max_source_bytes);
    try verifySameFile(root, saved_root, core.policy_name, core.wire.max_policy_bytes);
    var parsed = try core.project.parse(a, reopened.doc.source());
    defer parsed.deinit();
    const controls = (try core.sidechain_edit.parse(a, &parsed)).?;
    try std.testing.expectEqual(@as(i8, -12), controls.music_gain_db);
    try std.testing.expect(controls.sidechain_enabled);
    try std.testing.expectEqualStrings(fixed_sidechain_definition, try core.producer.pipeline.fixed_sidechain.declaration(&parsed, core.sidechain_edit.metadata_id));
    var snapshot_buffer: [core.max_output_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&snapshot_buffer);
    try core.writeSnapshot(&reopened, &writer);
    var snapshot = try std.json.parseFromSlice(std.json.Value, a, writer.buffered(), .{});
    defer snapshot.deinit();
    try std.testing.expect(!snapshot.value.object.contains("layer_sound_swap"));
    try std.testing.expectError(error.UnsupportedLayerSoundSwapProfile, core.applyAction(a, &reopened.doc, reopened.policy, swapAction(&reopened.doc)));
    try std.testing.expect(!snapshot.value.object.contains("layer_membership_edit"));
    try std.testing.expectError(error.UnsupportedLayerMembershipProfile, core.applyAction(a, &reopened.doc, reopened.policy, addLayerAction(&reopened.doc)));
    try std.testing.expect(!snapshot.value.object.contains("layer_gain_edit"));
    try std.testing.expectError(error.UnsupportedLayerGainProfile, core.applyAction(a, &reopened.doc, reopened.policy, gainAction(&reopened.doc)));
    try std.testing.expectEqualStrings(exact_source, reopened.doc.source());
    const view = snapshot.value.object.get("fixed_sidechain").?.object;
    try std.testing.expect(view.get("source_only").?.bool and !view.get("runtime_qualified").?.bool);
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    try std.testing.expectError(error.SidechainRequiresExplicitBundle, reopened.publishBundle(io, tmp.dir, "forbidden-inner", .none, &status, &failure));
    try std.testing.expect(!status.payload_published);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "forbidden-inner", .{ .follow_symlinks = false }));
    var corrupted = overlay;
    corrupted[44] ^= 1;
    try saved_root.writeFile(io, .{ .sub_path = "audio/stinger.wav", .data = &corrupted });
    // Exact retained inventory/authority binding rejects post-Save WAV changes.
    try expectOpenFailure(saved_root);
}

test "fixed sidechain bad retained WAV fails genuine author Save without fallback or publication" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const expected = smallOverlayWave();
    var corrupted = expected;
    corrupted[44] ^= 1;
    try original.writeFile(io, .{ .sub_path = "audio/stinger.wav", .data = &corrupted });
    // Before composition is declared, this extra file is retained verbatim.
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    try applySidechainPlan(&state, &expected);
    const hash = core.Hash.of(state.doc.source());
    const revision = state.doc.revision;
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    try std.testing.expectError(error.OverlayAudioHashMismatch, state.publish(io, tmp.dir, "must-not-save", .none, &status, &failure));
    try std.testing.expect(!status.payload_published and !state.attempted);
    try std.testing.expect(hash.eql(core.Hash.of(state.doc.source())));
    try std.testing.expectEqual(revision, state.doc.revision);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "must-not-save", .{ .follow_symlinks = false }));
    try verifySameFile(original, root, "project.toml", core.max_source_bytes);
}

test "ordinary V3 receipt preserves exact wire shape while sidechain Save uses a distinct schema" {
    const hash = core.Hash.of("receipt fixture");
    const receipt: core.Receipt = .{ .project_published = true, .before_project_sha256 = hash, .after_project_sha256 = hash, .policy_sha256 = hash, .plan_sha256 = hash, .final_revision = 5, .generation = 1 };
    // Use the exact CLI serializer option. The expected value enumerates every
    // preexisting field in its original order, with no nullable extensions.
    const actual = try std.json.Stringify.valueAlloc(a, receipt, .{ .emit_null_optional_fields = false });
    defer a.free(actual);
    const expected = try core.json(a, .{ .schema = "bugu.sme.edit-project-result/v3", .original_modified = false, .draft_saved = true, .project_published = true, .before_project_sha256 = hash, .after_project_sha256 = hash, .policy_sha256 = hash, .plan_sha256 = hash, .final_revision = @as(u64, 5), .generation = @as(usize, 1) });
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, actual);
    var special = receipt;
    special.schema = "bugu.sme.fixed-sidechain-edit-project-result/v1";
    special.compile_validation = .fixed_sidechain_inner;
    special.runtime_qualified = false;
    const encoded = try std.json.Stringify.valueAlloc(a, special, .{ .emit_null_optional_fields = false });
    defer a.free(encoded);
    var tree = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
    defer tree.deinit();
    try std.testing.expectEqualStrings("bugu.sme.fixed-sidechain-edit-project-result/v1", tree.value.object.get("schema").?.string);
    try std.testing.expectEqualStrings("fixed_sidechain_inner", tree.value.object.get("compile_validation").?.string);
    try std.testing.expect(!tree.value.object.get("runtime_qualified").?.bool);
}

const gain_change: core.layer_gain_edit.Action = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-0", .expected_gain_db = 0, .gain_db = -12 };
fn gainAction(doc: *const core.work.Document) core.Action {
    return .{ .operation = .set_layer_gain, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()), .set_layer_gain = gain_change };
}

test "V3 layer gain exact source undo redo save reopen and media retention" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    const before = try a.dupe(u8, state.doc.source());
    defer a.free(before);
    const bytes = try planBytes(&state, &.{gainAction(&state.doc)});
    defer a.free(bytes);
    try state.apply(io, bytes);
    const changed = try a.dupe(u8, state.doc.source());
    defer a.free(changed);
    var parsed = try core.project.parse(a, changed);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(f32, -12), parsed.sourceAST().tables.layers[0].gain_db);
    try std.testing.expectEqual(@as(f32, 0), parsed.sourceAST().tables.layers[1].gain_db);
    _ = try publish(&state, tmp.dir, "gain-saved");
    const saved = try tmp.dir.openDir(io, "gain-saved", .{});
    defer saved.close(io);
    var reopened = try core.open(a, io, saved);
    defer reopened.deinit();
    try std.testing.expectEqualStrings(changed, reopened.doc.source());
    try apply(&reopened, .undo);
    try std.testing.expectEqualStrings(before, reopened.doc.source());
    _ = try publish(&reopened, tmp.dir, "gain-undone");
    const undone = try tmp.dir.openDir(io, "gain-undone", .{});
    defer undone.close(io);
    var replayed = try core.open(a, io, undone);
    defer replayed.deinit();
    try apply(&replayed, .redo);
    try std.testing.expectEqualStrings(changed, replayed.doc.source());
    for (parsed.sourceAST().sound_sources) |snd| try verifySameFile(original, saved, snd.path, core.max_file_bytes);
    for ([_][]const u8{ "scene-author-v1.json", "source-provenance.json", "markers/notes.txt", ".sme-edit-history/1/before.toml" }) |path| try verifySameFile(original, saved, path, 1024);
    try verifySameFile(original, root, "project.toml", core.max_source_bytes);
    var buf: [128 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try core.writeSnapshot(&replayed, &writer);
    var snapshot = try std.json.parseFromSlice(std.json.Value, a, writer.buffered(), .{});
    defer snapshot.deinit();
    const capability = snapshot.value.object.get("layer_gain_edit").?.object;
    try std.testing.expectEqualStrings("bugu.sme.layer-gain-edit/v1", capability.get("schema").?.string);
    try std.testing.expectEqual(@as(i64, -60), capability.get("min_db").?.integer);
}

test "V3 layer gain typed guards identities bounds policy and allocation failures are atomic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try sourceBytes();
    defer a.free(text);
    var doc = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
    defer doc.deinit();
    const request: core.layer_gain_edit.Request = .{ .expected_source_sha256 = core.wire.exactBytesHash(text), .expected_policy_sha256 = core.wire.exactBytesHash(core.wire.canonical_policy) };
    var stale_policy = request;
    stale_policy.expected_policy_sha256[0] ^= 1;
    try std.testing.expectError(error.StaleGraphPolicy, core.layer_gain_edit.apply(a, &doc, doc.revision, core.wire.canonical_policy, stale_policy, gain_change, core.max_source_bytes, null));
    var stale = gainAction(&doc);
    stale.expected_revision += 1;
    try std.testing.expectError(error.StaleRevision, core.applyAction(a, &doc, core.wire.canonical_policy, stale));
    stale = gainAction(&doc);
    stale.expected_source_sha256.bytes[0] ^= 1;
    try std.testing.expectError(error.StaleGraphSource, core.applyAction(a, &doc, core.wire.canonical_policy, stale));
    for ([_]core.layer_gain_edit.Action{
        .{ .state = "pursuit", .segment = "segment-0-dawn", .layer = "layer-0", .expected_gain_db = 0, .gain_db = -12 },
        .{ .state = "dawn", .segment = "segment-1-pursuit", .layer = "layer-0", .expected_gain_db = 0, .gain_db = -12 },
        .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-1", .expected_gain_db = 0, .gain_db = -12 },
    }) |payload| {
        var wrong = gainAction(&doc);
        wrong.set_layer_gain = payload;
        try std.testing.expectError(error.UnexpectedLayerMembership, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    }
    for ([_]i8{ -61, 1, 127, -128 }) |gain| {
        var wrong = gainAction(&doc);
        wrong.set_layer_gain.?.gain_db = gain;
        try std.testing.expectError(error.InvalidLayerGain, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    }
    var wrong = gainAction(&doc);
    wrong.set_layer_gain.?.expected_gain_db = -1;
    try std.testing.expectError(error.UnexpectedLayerGain, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    wrong = gainAction(&doc);
    wrong.set_layer_gain.?.gain_db = 0;
    try std.testing.expectError(error.NoEditApplied, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    wrong = gainAction(&doc);
    wrong.set_layer_gain.?.layer = "missing";
    try std.testing.expectError(error.UnknownRecord, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    wrong = gainAction(&doc);
    wrong.set_layer_gain = null;
    try std.testing.expectError(error.MissingActionPayload, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    wrong = gainAction(&doc);
    wrong.operation = .undo;
    try std.testing.expectError(error.UnexpectedActionPayload, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    // Measure rather than guessing allocation positions. A fail_index beyond
    // the successful allocation count does not inject OOM at all.
    var probe = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
    defer probe.deinit();
    var candidate_counter = std.testing.FailingAllocator.init(a, .{});
    _ = try core.applyAction(candidate_counter.allocator(), &probe, core.wire.canonical_policy, gainAction(&probe));
    std.debug.print("layer gain candidate allocation count={d}; old sampled fail_index=64\n", .{candidate_counter.alloc_index});
    var measured = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
    defer measured.deinit();
    var counter = std.testing.FailingAllocator.init(a, .{});
    measured.allocator = counter.allocator();
    const measured_result = core.applyAction(counter.allocator(), &measured, core.wire.canonical_policy, gainAction(&measured));
    measured.allocator = a;
    try std.testing.expect(try measured_result);
    try std.testing.expect(!counter.has_induced_failure);
    try std.testing.expect(counter.alloc_index > candidate_counter.alloc_index);
    std.debug.print("layer gain candidate plus Document allocation count={d}; sweeping every failure point\n", .{counter.alloc_index});
    for (0..counter.alloc_index) |position| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = position });
        // Document owns the source/history allocations, independently of the
        // candidate allocator passed to applyAction. Exercise both boundaries.
        doc.allocator = failing.allocator();
        const outcome = core.applyAction(failing.allocator(), &doc, core.wire.canonical_policy, gainAction(&doc));
        doc.allocator = a;
        try std.testing.expectError(error.OutOfMemory, outcome);
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqualStrings(text, doc.source());
        try std.testing.expectEqual(@as(u64, 1), doc.revision);
        try std.testing.expect(!doc.canUndo() and !doc.canRedo());
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
    // Explicit Cue policy admits the same integer gain bounds without changing cues.
    var boundary = gainAction(&doc);
    boundary.set_layer_gain.?.gain_db = -60;
    _ = try core.applyAction(a, &doc, core.wire.canonical_cue_policy, boundary);
    boundary = gainAction(&doc);
    boundary.set_layer_gain.?.expected_gain_db = -60;
    boundary.set_layer_gain.?.gain_db = 0;
    _ = try core.applyAction(a, &doc, core.wire.canonical_cue_policy, boundary);
}

test "V3 layer gain JSON is strict numeric integer and rejects wrong payloads" {
    const plan: core.Plan = .{ .expected_project_sha256 = core.Hash.of("a"), .expected_policy_sha256 = core.Hash.of("b"), .expected_provenance_sha256 = core.Hash.of("c"), .expected_revision = 1, .actions = &.{.{ .operation = .set_layer_gain, .expected_revision = 1, .expected_source_sha256 = core.Hash.of("a"), .set_layer_gain = gain_change }} };
    const bytes = try core.json(a, plan);
    defer a.free(bytes);
    var valid = try core.parsePlan(a, bytes);
    defer valid.deinit();
    for ([_][]const u8{ "\"-12\"", "-12.0", "-1.2e1", "null", "true", "-61", "1" }) |literal| {
        const replacement = try std.fmt.allocPrint(a, "\"gain_db\":{s}", .{literal});
        defer a.free(replacement);
        const malformed = try std.mem.replaceOwned(u8, a, bytes, "\"gain_db\":-12", replacement);
        defer a.free(malformed);
        try std.testing.expectError(error.InvalidLayerGain, core.parsePlan(a, malformed));
    }
    const legacy = try std.mem.replaceOwned(u8, a, bytes, "set_layer_gain", "gain");
    defer a.free(legacy);
    if (core.parsePlan(a, legacy)) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.ExpectedParseFailure;
    } else |_| {}
}

test "V3 layer gain rejected whole plans preserve source plan revision and redo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    var doc = try core.work.Document.fromSource(a, root, 1, .{}, state.doc.source());
    defer doc.deinit();
    const first = gainAction(&doc);
    _ = try core.applyAction(a, &doc, state.policy, first);
    const undo: core.Action = .{ .operation = .undo, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()) };
    _ = try core.applyAction(a, &doc, state.policy, undo);
    const current = try planBytes(&state, &.{ first, undo });
    defer a.free(current);
    try state.apply(io, current);
    const next = gainAction(&doc);
    const valid = try planBytes(&state, &.{ first, undo, next });
    defer a.free(valid);
    for ([_]usize{ 0, 1, 4, 16, 64 }) |position| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = position });
        state.allocator = failing.allocator();
        const outcome = state.apply(io, valid);
        state.allocator = a;
        try std.testing.expectError(error.OutOfMemory, outcome);
        try std.testing.expectEqualStrings(state.saved, state.doc.source());
        try std.testing.expectEqualStrings(current, state.plan_bytes);
        try std.testing.expectEqual(@as(u64, 3), state.doc.revision);
        try std.testing.expect(state.doc.canRedo() and !state.doc.canUndo());
    }
    const malformed = try std.mem.replaceOwned(u8, a, valid, "\"gain_db\":-12", "\"gain_db\":-12.0");
    defer a.free(malformed);
    try std.testing.expectError(error.InvalidLayerGain, state.apply(io, malformed));
    var bad = next;
    bad.set_layer_gain.?.layer = "layer-1";
    const rejected = try planBytes(&state, &.{ first, undo, bad });
    defer a.free(rejected);
    try std.testing.expectError(error.UnexpectedLayerMembership, state.apply(io, rejected));
    try std.testing.expectEqualStrings(state.saved, state.doc.source());
    try std.testing.expectEqualStrings(current, state.plan_bytes);
    try std.testing.expectEqual(@as(u64, 3), state.doc.revision);
    try std.testing.expect(state.doc.canRedo() and !state.doc.canUndo());
}

const swap_change: core.layer_sound_swap.Action = .{ .state_a = "dawn", .segment_a = "segment-0-dawn", .layer_a = "layer-0", .expected_sound_a = "sound-0-harmony", .state_b = "pursuit", .segment_b = "segment-1-pursuit", .layer_b = "layer-1", .expected_sound_b = "sound-1-bass" };
fn swapAction(doc: *const core.work.Document) core.Action {
    return .{ .operation = .swap_layer_sounds, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()), .swap_layer_sounds = swap_change };
}
test "V3 paired sound swap exact source undo redo save reopen and media retention" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    const before = try a.dupe(u8, state.doc.source());
    defer a.free(before);
    const bytes = try planBytes(&state, &.{swapAction(&state.doc)});
    defer a.free(bytes);
    try state.apply(io, bytes);
    const changed = try a.dupe(u8, state.doc.source());
    defer a.free(changed);
    var parsed = try core.project.parse(a, changed);
    defer parsed.deinit();
    try std.testing.expectEqual(parsed.sourceAST().lookup(.sounds, "sound-1-bass").?, parsed.sourceAST().tables.layers[0].sound);
    try std.testing.expectEqual(parsed.sourceAST().lookup(.sounds, "sound-0-harmony").?, parsed.sourceAST().tables.layers[1].sound);
    try std.testing.expectEqual(@as(f32, 0), parsed.sourceAST().tables.layers[1].gain_db);
    _ = try publish(&state, tmp.dir, "swap-saved");
    const saved = try tmp.dir.openDir(io, "swap-saved", .{});
    defer saved.close(io);
    var reopened = try core.open(a, io, saved);
    defer reopened.deinit();
    try std.testing.expectEqualStrings(changed, reopened.doc.source());
    try apply(&reopened, .undo);
    try std.testing.expectEqualStrings(before, reopened.doc.source());
    _ = try publish(&reopened, tmp.dir, "swap-undone");
    const undone = try tmp.dir.openDir(io, "swap-undone", .{});
    defer undone.close(io);
    var replayed = try core.open(a, io, undone);
    defer replayed.deinit();
    try apply(&replayed, .redo);
    try std.testing.expectEqualStrings(changed, replayed.doc.source());
    for (parsed.sourceAST().sound_sources) |snd| try verifySameFile(original, saved, snd.path, core.max_file_bytes);
    for ([_][]const u8{ "scene-author-v1.json", "source-provenance.json", "markers/notes.txt", ".sme-edit-history/1/before.toml" }) |path| try verifySameFile(original, saved, path, 1024);
    try verifySameFile(original, root, "project.toml", core.max_source_bytes);
    var buf: [128 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try core.writeSnapshot(&replayed, &writer);
    var snapshot = try std.json.parseFromSlice(std.json.Value, a, writer.buffered(), .{});
    defer snapshot.deinit();
    const capability = snapshot.value.object.get("layer_sound_swap").?.object;
    try std.testing.expectEqualStrings("bugu.sme.layer-sound-swap/v1", capability.get("schema").?.string);
    try std.testing.expect(capability.get("different_states").?.bool);
}

test "V3 sound swap exact identities memberships bounds history and measured allocation atomicity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try sourceBytes();
    defer a.free(text);
    var doc = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
    defer doc.deinit();
    const request: core.layer_sound_swap.Request = .{ .expected_source_sha256 = core.wire.exactBytesHash(text), .expected_policy_sha256 = core.wire.exactBytesHash(core.wire.canonical_policy) };
    var stale_policy = request;
    stale_policy.expected_policy_sha256[0] ^= 1;
    try std.testing.expectError(error.StaleGraphPolicy, core.layer_sound_swap.apply(a, &doc, doc.revision, core.wire.canonical_policy, stale_policy, swap_change, core.max_source_bytes, null));
    try std.testing.expectError(error.DocumentTooLarge, core.layer_sound_swap.apply(a, &doc, doc.revision, core.wire.canonical_policy, request, swap_change, text.len - 1, null));
    var stale = swapAction(&doc);
    stale.expected_revision += 1;
    try std.testing.expectError(error.StaleRevision, core.applyAction(a, &doc, core.wire.canonical_policy, stale));
    stale = swapAction(&doc);
    stale.expected_source_sha256.bytes[0] ^= 1;
    try std.testing.expectError(error.StaleGraphSource, core.applyAction(a, &doc, core.wire.canonical_policy, stale));
    inline for (.{ "state_a", "segment_a", "layer_a", "state_b", "segment_b", "layer_b", "expected_sound_a", "expected_sound_b" }) |field| {
        var wrong = swapAction(&doc);
        @field(wrong.swap_layer_sounds.?, field) = "missing";
        try std.testing.expectError(error.UnknownRecord, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    }
    inline for (.{ "state_a", "segment_a", "layer_a", "state_b", "segment_b", "layer_b" }, .{ "siege", "segment-2-siege", "layer-2", "siege", "segment-2-siege", "layer-2" }) |field, value| {
        var wrong = swapAction(&doc);
        @field(wrong.swap_layer_sounds.?, field) = value;
        try std.testing.expectError(error.UnexpectedLayerMembership, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    }
    inline for (.{ "state_b", "layer_b", "expected_sound_b" }, .{ "dawn", "layer-0", "sound-0-harmony" }) |field, value| {
        var wrong = swapAction(&doc);
        @field(wrong.swap_layer_sounds.?, field) = value;
        try std.testing.expectError(error.InvalidLayerSoundSwap, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    }
    inline for (.{ "expected_sound_a", "expected_sound_b" }) |field| {
        var wrong = swapAction(&doc);
        @field(wrong.swap_layer_sounds.?, field) = "sound-2-motif";
        try std.testing.expectError(error.UnexpectedLayerSound, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    }
    var wrong = swapAction(&doc);
    wrong.swap_layer_sounds = null;
    try std.testing.expectError(error.MissingActionPayload, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    wrong = swapAction(&doc);
    wrong.set_layer_gain = gain_change;
    try std.testing.expectError(error.UnexpectedActionPayload, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    wrong = swapAction(&doc);
    wrong.operation = .undo;
    try std.testing.expectError(error.UnexpectedActionPayload, core.applyAction(a, &doc, core.wire.canonical_policy, wrong));
    doc.limits.history_bytes = text.len;
    try std.testing.expectError(error.HistoryFull, core.applyAction(a, &doc, core.wire.canonical_policy, swapAction(&doc)));
    doc.limits.history_bytes = 16 * 1024 * 1024;
    doc.revision = std.math.maxInt(u64);
    try std.testing.expectError(error.RevisionExhausted, core.applyAction(a, &doc, core.wire.canonical_policy, swapAction(&doc)));
    doc.revision = 1;
    // Measure rather than guessing allocation positions. A fail_index beyond
    // the successful allocation count does not inject OOM at all.
    var probe = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
    defer probe.deinit();
    var candidate_counter = std.testing.FailingAllocator.init(a, .{});
    _ = try core.applyAction(candidate_counter.allocator(), &probe, core.wire.canonical_policy, swapAction(&probe));
    std.debug.print("layer sound swap candidate allocation count={d}; old sampled fail_index=64\n", .{candidate_counter.alloc_index});
    var measured = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
    defer measured.deinit();
    var counter = std.testing.FailingAllocator.init(a, .{});
    measured.allocator = counter.allocator();
    const measured_result = core.applyAction(counter.allocator(), &measured, core.wire.canonical_policy, swapAction(&measured));
    measured.allocator = a;
    try std.testing.expect(try measured_result);
    try std.testing.expect(!counter.has_induced_failure);
    try std.testing.expect(counter.alloc_index > candidate_counter.alloc_index);
    std.debug.print("layer sound swap candidate plus Document allocation count={d}; sweeping every failure point\n", .{counter.alloc_index});
    for (0..counter.alloc_index) |position| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = position });
        // Document owns the source/history allocations, independently of the
        // candidate allocator passed to applyAction. Exercise both boundaries.
        doc.allocator = failing.allocator();
        const outcome = core.applyAction(failing.allocator(), &doc, core.wire.canonical_policy, swapAction(&doc));
        doc.allocator = a;
        try std.testing.expectError(error.OutOfMemory, outcome);
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqualStrings(text, doc.source());
        try std.testing.expectEqual(@as(u64, 1), doc.revision);
        try std.testing.expect(!doc.canUndo() and !doc.canRedo());
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }

    // Explicit Cue V3 permits the same paired operation, with all cue records preserved.
    _ = try core.applyAction(a, &doc, core.wire.canonical_cue_policy, swapAction(&doc));
    var reverse = swapAction(&doc);
    reverse.swap_layer_sounds.?.expected_sound_a = "sound-1-bass";
    reverse.swap_layer_sounds.?.expected_sound_b = "sound-0-harmony";
    _ = try core.applyAction(a, &doc, core.wire.canonical_cue_policy, reverse);
    try std.testing.expectEqualStrings(text, doc.source());
}
test "V3 paired sound swap rejected whole plans preserve source plan revision and redo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    var doc = try core.work.Document.fromSource(a, root, 1, .{}, state.doc.source());
    defer doc.deinit();
    const first = swapAction(&doc);
    _ = try core.applyAction(a, &doc, state.policy, first);
    const undo: core.Action = .{ .operation = .undo, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()) };
    _ = try core.applyAction(a, &doc, state.policy, undo);
    const current = try planBytes(&state, &.{ first, undo });
    defer a.free(current);
    try state.apply(io, current);
    const next = swapAction(&doc);
    const valid = try planBytes(&state, &.{ first, undo, next });
    defer a.free(valid);
    for ([_]usize{ 0, 1, 4, 16, 64 }) |position| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = position });
        state.allocator = failing.allocator();
        const outcome = state.apply(io, valid);
        state.allocator = a;
        try std.testing.expectError(error.OutOfMemory, outcome);
        try std.testing.expectEqualStrings(state.saved, state.doc.source());
        try std.testing.expectEqualStrings(current, state.plan_bytes);
        try std.testing.expectEqual(@as(u64, 3), state.doc.revision);
        try std.testing.expect(state.doc.canRedo() and !state.doc.canUndo());
    }
    var bad = next;
    bad.swap_layer_sounds.?.layer_b = "layer-2";
    const rejected = try planBytes(&state, &.{ first, undo, bad });
    defer a.free(rejected);
    try std.testing.expectError(error.UnexpectedLayerMembership, state.apply(io, rejected));
    try std.testing.expectEqualStrings(state.saved, state.doc.source());
    try std.testing.expectEqualStrings(current, state.plan_bytes);
    try std.testing.expectEqual(@as(u64, 3), state.doc.revision);
    try std.testing.expect(state.doc.canRedo() and !state.doc.canUndo());
}

test "V3 sound swap strict JSON missing mixed extra and shared sound rejection" {
    const plan: core.Plan = .{ .expected_project_sha256 = core.Hash.of("a"), .expected_policy_sha256 = core.Hash.of("b"), .expected_provenance_sha256 = core.Hash.of("c"), .expected_revision = 1, .actions = &.{.{ .operation = .swap_layer_sounds, .expected_revision = 1, .expected_source_sha256 = core.Hash.of("a"), .swap_layer_sounds = swap_change }} };
    const bytes = try core.json(a, plan);
    defer a.free(bytes);
    var valid = try core.parsePlan(a, bytes);
    defer valid.deinit();
    const cases = .{
        .{ "\"state_a\":\"dawn\",", "", error.MissingField },
        .{ "\"state_a\":\"dawn\"", "\"state_a\":42", error.InvalidAuthorId },
        .{ "\"state_a\":\"dawn\"", "\"state_a\":\"dawn\",\"extra\":true", error.UnknownField },
        .{ "\"state_b\":\"pursuit\"", "\"state_b\":\"dawn\"", error.InvalidLayerSoundSwap },
        .{ "\"operation\":\"swap_layer_sounds\"", "\"operation\":\"undo\"", error.UnexpectedActionPayload },
        .{ "\"swap_layer_sounds\":{", "\"set_layer_gain\":{},\"swap_layer_sounds\":{", error.UnexpectedActionPayload },
    };
    inline for (cases) |case| {
        const malformed = try std.mem.replaceOwned(u8, a, bytes, case[0], case[1]);
        defer a.free(malformed);
        try std.testing.expectError(case[2], core.parsePlan(a, malformed));
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try sourceBytesWithDonor(true);
    defer a.free(original);
    const shared = try std.mem.replaceOwned(u8, a, original, "sound=\"sound-3-percussion\"", "sound=\"sound-0-harmony\"");
    defer a.free(shared);
    var doc = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, shared);
    defer doc.deinit();
    // Shared active sound references already violate V3 profile ownership.
    try std.testing.expectError(error.InvalidGraphSourceV3, core.applyAction(a, &doc, core.wire.canonical_policy, swapAction(&doc)));
    try std.testing.expectEqualStrings(shared, doc.source());
    try std.testing.expectEqual(@as(u64, 1), doc.revision);
    try std.testing.expect(!doc.canUndo() and !doc.canRedo());
}

fn addLayerAction(doc: *const core.work.Document) core.Action {
    return .{ .operation = .add_layer, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()), .add_layer = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-new", .sound = "sound-3-percussion", .expected_layer_count = 1 } };
}
fn removeLayerAction(doc: *const core.work.Document) core.Action {
    return .{ .operation = .remove_layer, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()), .remove_layer = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-new", .expected_sound = "sound-3-percussion", .expected_gain_db = 0, .expected_layer_count = 2 } };
}
fn expectMembershipFailure(doc: *core.work.Document, command: core.Action, expected: anyerror) !void {
    const before = try a.dupe(u8, doc.source());
    defer a.free(before);
    const revision = doc.revision;
    const undo = doc.canUndo();
    const redo = doc.canRedo();
    try std.testing.expectError(expected, core.applyAction(a, doc, core.wire.canonical_policy, command));
    try std.testing.expectEqualStrings(before, doc.source());
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expectEqual(undo, doc.canUndo());
    try std.testing.expectEqual(redo, doc.canRedo());
}

test "V3 layer membership save reopen replay exact undo redo and retained assets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    const before = try a.dupe(u8, state.doc.source());
    defer a.free(before);
    const command = addLayerAction(&state.doc);
    const bytes = try planBytes(&state, &.{command});
    defer a.free(bytes);
    try state.apply(io, bytes);
    const added = try a.dupe(u8, state.doc.source());
    defer a.free(added);
    var parsed = try core.project.parse(a, added);
    defer parsed.deinit();
    const ast = parsed.sourceAST();
    const layer = ast.tables.layers[ast.lookup(.layers, "layer-new").?];
    try std.testing.expectEqual(@as(u8, 1), layer.required);
    try std.testing.expectEqual(@as(f32, 0), layer.gain_db);
    try std.testing.expectEqual(ast.lookup(.sounds, "sound-3-percussion").?, layer.sound);
    try std.testing.expectEqual(ast.tables.layers[ast.lookup(.layers, "layer-0").?].bus, layer.bus);
    try std.testing.expectEqual(@as(usize, 16), ast.sound_sources.len);
    _ = try publish(&state, tmp.dir, "membership-added");
    const saved = try tmp.dir.openDir(io, "membership-added", .{});
    defer saved.close(io);
    var reopened = try core.open(a, io, saved);
    defer reopened.deinit();
    try std.testing.expectEqualStrings(added, reopened.doc.source());
    try apply(&reopened, .undo);
    try std.testing.expectEqualStrings(before, reopened.doc.source());
    _ = try publish(&reopened, tmp.dir, "membership-undone");
    const undone = try tmp.dir.openDir(io, "membership-undone", .{});
    defer undone.close(io);
    var replayed = try core.open(a, io, undone);
    defer replayed.deinit();
    try apply(&replayed, .redo);
    try std.testing.expectEqualStrings(added, replayed.doc.source());
    // Removal is checked through the Document and durable plan independently.
    var draft = try core.work.Document.fromSource(a, root, 1, .{}, added);
    defer draft.deinit();
    _ = try core.applyAction(a, &draft, state.policy, removeLayerAction(&draft));
    var removed = try core.project.parse(a, draft.source());
    defer removed.deinit();
    try std.testing.expect(removed.sourceAST().lookup(.layers, "layer-new") == null);
    try std.testing.expectEqual(@as(usize, 16), removed.sourceAST().sound_sources.len);
    _ = try draft.undo(draft.revision);
    try std.testing.expectEqualStrings(added, draft.source());
    for (ast.sound_sources) |snd| try verifySameFile(original, saved, snd.path, core.max_file_bytes);
    for ([_][]const u8{ "scene-author-v1.json", "source-provenance.json", "markers/notes.txt", ".sme-edit-history/1/before.toml" }) |path| try verifySameFile(original, saved, path, 1024);
    try verifySameFile(original, root, "project.toml", core.max_source_bytes);
    var buf: [128 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try core.writeSnapshot(&replayed, &writer);
    var snapshot = try std.json.parseFromSlice(std.json.Value, a, writer.buffered(), .{});
    defer snapshot.deinit();
    const capability = snapshot.value.object.get("layer_membership_edit").?.object;
    try std.testing.expectEqualStrings("bugu.sme.layer-membership-edit/v1", capability.get("schema").?.string);
    try std.testing.expectEqual(@as(i64, 1), capability.get("min_tracks").?.integer);
    try std.testing.expectEqual(@as(i64, 4), capability.get("max_tracks").?.integer);
    try std.testing.expectEqual(@as(i64, 16), capability.get("max_total_tracks").?.integer);
    const available = capability.get("available_sound_ids").?.array.items;
    try std.testing.expectEqual(@as(usize, 12), available.len);
    for (available, 0..) |sound, i| {
        try std.testing.expect(ast.lookup(.sounds, sound.string) != null);
        for (ast.tables.layers) |active| try std.testing.expect(active.sound != ast.lookup(.sounds, sound.string).?);
        for (available[0..i]) |previous| try std.testing.expect(!std.mem.eql(u8, previous.string, sound.string));
    }
    var remove_state = try core.open(a, io, saved);
    defer remove_state.deinit();
    const removal_plan = try planBytes(&remove_state, &.{removeLayerAction(&remove_state.doc)});
    defer a.free(removal_plan);
    try remove_state.apply(io, removal_plan);
    const removed_bytes = try a.dupe(u8, remove_state.doc.source());
    defer a.free(removed_bytes);
    _ = try publish(&remove_state, tmp.dir, "membership-removed");
    const removed_root = try tmp.dir.openDir(io, "membership-removed", .{});
    defer removed_root.close(io);
    var removed_state = try core.open(a, io, removed_root);
    defer removed_state.deinit();
    try std.testing.expectEqualStrings(removed_bytes, removed_state.doc.source());
    try apply(&removed_state, .undo);
    try std.testing.expectEqualStrings(added, removed_state.doc.source());
    const undo_command = removed_state.plan.actions[0];
    const redo_command = action(&removed_state, .redo);
    const redo_plan = try planBytes(&removed_state, &.{ undo_command, redo_command });
    defer a.free(redo_plan);
    try removed_state.apply(io, redo_plan);
    try std.testing.expectEqualStrings(removed_bytes, removed_state.doc.source());
}

test "V3 layer membership guards stale identities counts capacity and mixed payload atomically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try sourceBytes();
    defer a.free(text);
    var doc = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
    defer doc.deinit();
    var stale_policy: core.structure_edit.Request = .{ .expected_source_sha256 = core.wire.exactBytesHash(text), .expected_policy_sha256 = core.wire.exactBytesHash(core.wire.canonical_policy) };
    stale_policy.expected_policy_sha256[0] ^= 1;
    try std.testing.expectError(error.StaleGraphPolicy, core.structure_edit.apply(a, &doc, doc.revision, core.wire.canonical_policy, stale_policy, .{ .add_layer = addLayerAction(&doc).add_layer.? }, core.max_source_bytes, null));
    var wrong = addLayerAction(&doc);
    wrong.expected_revision += 1;
    try expectMembershipFailure(&doc, wrong, error.StaleRevision);
    wrong = addLayerAction(&doc);
    wrong.expected_source_sha256.bytes[0] ^= 1;
    try expectMembershipFailure(&doc, wrong, error.StaleGraphSource);
    inline for (.{ "state", "segment", "sound" }) |field| {
        wrong = addLayerAction(&doc);
        @field(wrong.add_layer.?, field) = "missing";
        try expectMembershipFailure(&doc, wrong, error.UnknownRecord);
    }
    wrong = addLayerAction(&doc);
    wrong.add_layer.?.state = "pursuit";
    try expectMembershipFailure(&doc, wrong, error.UnexpectedLayerMembership);
    wrong = addLayerAction(&doc);
    wrong.add_layer.?.sound = "sound-1-bass";
    try expectMembershipFailure(&doc, wrong, error.SoundAlreadyAssigned);
    for ([_][]const u8{ "layer-0", "dawn", "sound-3-percussion", "exit-0" }) |id| {
        wrong = addLayerAction(&doc);
        wrong.add_layer.?.layer = id;
        try expectMembershipFailure(&doc, wrong, error.DuplicateRecord);
    }
    for ([_][]const u8{ "", "bad\x7fid", "bad\xc2\x80id", "bad\xc2\x9fid" }) |id| {
        wrong = addLayerAction(&doc);
        wrong.add_layer.?.layer = id;
        try expectMembershipFailure(&doc, wrong, error.InvalidAuthorId);
    }
    wrong = addLayerAction(&doc);
    wrong.add_layer.?.expected_layer_count = 2;
    try expectMembershipFailure(&doc, wrong, error.UnexpectedLayerCount);
    wrong = removeLayerAction(&doc);
    wrong.remove_layer.?.layer = "layer-0";
    wrong.remove_layer.?.expected_sound = "sound-0-harmony";
    wrong.remove_layer.?.expected_layer_count = 1;
    try expectMembershipFailure(&doc, wrong, error.LastSceneTrack);
    wrong = addLayerAction(&doc);
    wrong.add_layer = null;
    try expectMembershipFailure(&doc, wrong, error.MissingActionPayload);
    wrong = addLayerAction(&doc);
    wrong.remove_layer = removeLayerAction(&doc).remove_layer;
    try expectMembershipFailure(&doc, wrong, error.UnexpectedActionPayload);
    doc.limits.source_bytes = text.len;
    try expectMembershipFailure(&doc, addLayerAction(&doc), error.DocumentTooLarge);
    doc.limits.source_bytes = core.max_source_bytes;
    doc.limits.history_bytes = text.len;
    try expectMembershipFailure(&doc, addLayerAction(&doc), error.HistoryFull);
    doc.limits.history_bytes = 16 * 1024 * 1024;
    _ = try core.applyAction(a, &doc, core.wire.canonical_policy, addLayerAction(&doc));
    wrong = removeLayerAction(&doc);
    wrong.remove_layer.?.expected_sound = "sound-0-harmony";
    try expectMembershipFailure(&doc, wrong, error.UnexpectedLayerSound);
    wrong = removeLayerAction(&doc);
    wrong.remove_layer.?.expected_gain_db = -1;
    try expectMembershipFailure(&doc, wrong, error.UnexpectedLayerGain);
    wrong = removeLayerAction(&doc);
    wrong.remove_layer.?.expected_layer_count = 1;
    try expectMembershipFailure(&doc, wrong, error.UnexpectedLayerCount);
    wrong = removeLayerAction(&doc);
    wrong.remove_layer.?.layer = "layer-1";
    try expectMembershipFailure(&doc, wrong, error.UnexpectedLayerMembership);
    for ([_][]const u8{ "sound-4-harmony", "sound-5-bass" }, 0..) |sound, i| {
        var next = addLayerAction(&doc);
        next.add_layer.?.layer = if (i == 0) "layer-new-2" else "layer-new-3";
        next.add_layer.?.sound = sound;
        next.add_layer.?.expected_layer_count = @intCast(i + 2);
        _ = try core.applyAction(a, &doc, core.wire.canonical_policy, next);
    }
    wrong = addLayerAction(&doc);
    wrong.add_layer.?.layer = "fifth-layer";
    wrong.add_layer.?.sound = "sound-6-motif";
    wrong.add_layer.?.expected_layer_count = 4;
    try expectMembershipFailure(&doc, wrong, error.SceneTrackLimit);
}

test "V3 layer membership strict JSON integer tokens extra fields and mixed payloads" {
    const actions = [_]core.Action{
        .{ .operation = .add_layer, .expected_revision = 1, .expected_source_sha256 = core.Hash.of("a"), .add_layer = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-new", .sound = "sound-3-percussion", .expected_layer_count = 1 } },
        .{ .operation = .remove_layer, .expected_revision = 1, .expected_source_sha256 = core.Hash.of("a"), .remove_layer = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-new", .expected_sound = "sound-3-percussion", .expected_gain_db = 0, .expected_layer_count = 2 } },
    };
    for (actions) |command| {
        const plan: core.Plan = .{ .expected_project_sha256 = core.Hash.of("a"), .expected_policy_sha256 = core.Hash.of("b"), .expected_provenance_sha256 = core.Hash.of("c"), .expected_revision = 1, .actions = &.{command} };
        const bytes = try core.json(a, plan);
        defer a.free(bytes);
        var valid = try core.parsePlan(a, bytes);
        defer valid.deinit();
        const needle = if (command.operation == .add_layer) "\"expected_layer_count\":1" else "\"expected_layer_count\":2";
        for ([_][]const u8{ "0", "5", "1.0", "1e0", "\"1\"", "null", "true", "-1" }) |literal| {
            const replacement = try std.fmt.allocPrint(a, "\"expected_layer_count\":{s}", .{literal});
            defer a.free(replacement);
            const malformed = try std.mem.replaceOwned(u8, a, bytes, needle, replacement);
            defer a.free(malformed);
            if (core.parsePlan(a, malformed)) |value| {
                var unexpected = value;
                unexpected.deinit();
                return error.ExpectedParseFailure;
            } else |_| {}
        }
        for ([_][]const u8{ "\"state\":\"dawn\",\"extra\":true", "\"state\":42" }) |replacement| {
            const malformed = try std.mem.replaceOwned(u8, a, bytes, "\"state\":\"dawn\"", replacement);
            defer a.free(malformed);
            if (core.parsePlan(a, malformed)) |value| {
                var unexpected = value;
                unexpected.deinit();
                return error.ExpectedParseFailure;
            } else |_| {}
        }
        if (command.operation == .add_layer) {
            const malformed = try std.mem.replaceOwned(u8, a, bytes, "\"layer\":\"layer-new\"", "\"layer\":\"bad\\u0080id\"");
            defer a.free(malformed);
            try std.testing.expectError(error.InvalidAuthorId, core.parsePlan(a, malformed));
        }
        if (command.operation == .remove_layer) for ([_][]const u8{ "0.0", "0e0", "-61", "1", "\"0\"" }) |literal| {
            const replacement = try std.fmt.allocPrint(a, "\"expected_gain_db\":{s}", .{literal});
            defer a.free(replacement);
            const malformed = try std.mem.replaceOwned(u8, a, bytes, "\"expected_gain_db\":0", replacement);
            defer a.free(malformed);
            try std.testing.expectError(error.InvalidLayerGain, core.parsePlan(a, malformed));
        };
    }
}

fn membershipSource(state_count: usize) ![]u8 {
    const base = try sourceBytes();
    defer a.free(base);
    const prefix = try std.mem.replaceOwned(u8, a, base[0..std.mem.indexOf(u8, base, "[[states]]").?], "\"dawn\"", "\"node-0\"");
    defer a.free(prefix);
    const initial_segment = try std.fmt.allocPrint(a, "segment-{d}", .{state_count - 1});
    defer a.free(initial_segment);
    const rebound_prefix = try std.mem.replaceOwned(u8, a, prefix, "segment-0-dawn", initial_segment);
    defer a.free(rebound_prefix);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, rebound_prefix);
    // State order intentionally differs from segment and contiguous layer order.
    for (0..state_count) |i| try append(&out, "[[states]]\nid=\"node-{d}\"\nselector=\"selector-{d}\"\n\n", .{ i, i });
    for (0..state_count) |i| try append(&out, "[[selectors]]\nid=\"selector-{d}\"\ncandidates={{first={d},count=1}}\n\n", .{ i, i });
    for (0..state_count) |i| try append(&out, "[[candidates]]\nid=\"candidate-{d}\"\nsegment=\"segment-{d}\"\n\n", .{ i, state_count - 1 - i });
    for (0..state_count) |i| try append(&out, "[[segments]]\nid=\"segment-{d}\"\nstorage=\"streaming\"\nlayers={{first={d},count=1}}\ncues={{first={d},count=2}}\nloop_end=384000\n\n", .{ i, i, 2 * i });
    var parsed_base = try core.project.parse(a, base);
    defer parsed_base.deinit();
    for (0..state_count) |i| {
        const sound = try core.edge_edit.authorId(parsed_base.sourceAST(), .sounds, @intCast(i));
        try append(&out, "[[layers]]\nid=\"track-{d}\"\nsegment=\"segment-{d}\"\nsound=\"{s}\"\ngain_db=-7\n\n", .{ i, i, sound });
    }
    for (0..state_count) |i| try append(&out, "[[cues]]\nid=\"entry-{d}\"\nsegment=\"segment-{d}\"\nkind=\"entry\"\n\n[[cues]]\nid=\"exit-{d}\"\nsegment=\"segment-{d}\"\nkind=\"exit\"\ntick=3840\ntail_frames=6000\n\n", .{ i, i, i, i });
    try append(&out, "[[fills]]\nid=\"unused-zero-step\"\nsource_exit=\"exit-0\"\ntarget_entry=\"entry-{d}\"\nsteps={{first=0,count=0}}\n\n", .{state_count - 1});
    for (0..state_count) |i| try append(&out, "[[transitions]]\nid=\"edge-{d}\"\nfrom=\"node-{d}\"\nto=\"node-{d}\"\nselector=\"selector-{d}\"\nsource_exit=\"exit-{d}\"\ntarget_entry=\"entry-{d}\"\nsync=\"authored_exit_cue\"\ncompatibility=24\nfade_ticks=240\noverlap_frames=6000\npaths={{first={d},count=1}}\n\n", .{ i, i, (i + 1) % state_count, (i + 1) % state_count, state_count - 1 - i, state_count - 1 - ((i + 1) % state_count), i });
    for (0..state_count) |i| try append(&out, "[[transition_paths]]\nid=\"path-{d}\"\ntransition=\"edge-{d}\"\nsource_exit=\"exit-{d}\"\ntarget_entry=\"entry-{d}\"\n\n", .{ i, i, state_count - 1 - i, state_count - 1 - ((i + 1) % state_count) });
    var parsed = try core.project.parse(a, out.items);
    defer parsed.deinit();
    const profile = parsed.sourceAST().tables.platforms[0];
    const old = std.fmt.bytesToHex(profile.profile_hash, .lower);
    const new = std.fmt.bytesToHex(voice.platformHash(profile), .lower);
    return std.mem.replaceOwned(u8, a, out.items, &old, &new);
}

test "V3 membership 2 5 8 states reversed mappings preserve Cue records and other track gains" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]usize{ 2, 5, 8 }) |count| {
        const text = try membershipSource(count);
        defer a.free(text);
        var doc = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
        defer doc.deinit();
        var before = try core.project.parse(a, text);
        defer before.deinit();
        const projection = try core.source.profileV3(before.sourceAST(), null);
        try std.testing.expectEqual(count, projection.state_count);
        const state_id = try std.fmt.allocPrint(a, "node-{d}", .{count - 2});
        defer a.free(state_id);
        var next = addLayerAction(&doc);
        next.add_layer.?.state = state_id;
        next.add_layer.?.segment = "segment-1";
        next.add_layer.?.sound = "sound-15-percussion";
        _ = try core.applyAction(a, &doc, core.wire.canonical_cue_policy, next);
        var after = try core.project.parse(a, doc.source());
        defer after.deinit();
        const x = before.sourceAST();
        const y = after.sourceAST();
        try std.testing.expectEqual(count + 1, y.tables.layers.len);
        for (x.tables.cues, y.tables.cues) |old_cue, new_cue| {
            var expected_cue = old_cue;
            expected_cue.key.name = new_cue.key.name;
            try std.testing.expectEqualDeep(expected_cue, new_cue);
        }
        for (x.authors) |author| if (author.table == .layers) {
            var expected = x.tables.layers[author.index];
            const actual = y.tables.layers[y.lookup(.layers, author.id).?];
            expected.key.name = actual.key.name;
            try std.testing.expectEqualDeep(expected, actual);
        };
        const added = y.tables.layers[y.lookup(.layers, "layer-new").?];
        try std.testing.expectEqual(@as(f32, 0), added.gain_db);
        try std.testing.expectEqual(@as(u8, 1), added.required);
        var removal = removeLayerAction(&doc);
        removal.remove_layer.?.state = state_id;
        removal.remove_layer.?.segment = "segment-1";
        removal.remove_layer.?.expected_sound = "sound-15-percussion";
        _ = try core.applyAction(a, &doc, core.wire.canonical_cue_policy, removal);
        var restored = try core.project.parse(a, doc.source());
        defer restored.deinit();
        try std.testing.expectEqual(count, restored.sourceAST().tables.layers.len);
        _ = try core.source.profileV3(restored.sourceAST(), null);
    }
}

test "V3 membership measured every allocation failure keeps source revision and redo atomic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try sourceBytes();
    defer a.free(text);
    for ([_]bool{ false, true }) |removing| {
        var doc = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
        defer doc.deinit();
        if (removing) _ = try core.applyAction(a, &doc, core.wire.canonical_policy, addLayerAction(&doc));
        const redo_bytes = try std.mem.concat(a, u8, &.{ doc.source(), "\n# redo retained after rejected membership\n" });
        defer a.free(redo_bytes);
        _ = try doc.replace(doc.revision, redo_bytes);
        _ = try doc.undo(doc.revision);
        const before = try a.dupe(u8, doc.source());
        defer a.free(before);
        const revision = doc.revision;
        const undo = doc.canUndo();
        var measured = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, before);
        defer measured.deinit();
        _ = try measured.replace(measured.revision, redo_bytes);
        _ = try measured.undo(measured.revision);
        var counter = std.testing.FailingAllocator.init(a, .{});
        measured.allocator = counter.allocator();
        const outcome = core.applyAction(counter.allocator(), &measured, core.wire.canonical_policy, if (removing) removeLayerAction(&measured) else addLayerAction(&measured));
        measured.allocator = a;
        try std.testing.expect(try outcome);
        std.debug.print("layer membership remove={any} candidate plus Document allocations={d}; sweeping every failure point\n", .{ removing, counter.alloc_index });
        for (0..counter.alloc_index) |position| {
            var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = position });
            doc.allocator = failing.allocator();
            const failed = core.applyAction(failing.allocator(), &doc, core.wire.canonical_policy, if (removing) removeLayerAction(&doc) else addLayerAction(&doc));
            doc.allocator = a;
            try std.testing.expectError(error.OutOfMemory, failed);
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqualStrings(before, doc.source());
            try std.testing.expectEqual(revision, doc.revision);
            try std.testing.expectEqual(undo, doc.canUndo());
            try std.testing.expect(doc.canRedo());
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}

test "V3 membership whole-plan rejection preserves source revision plan and redo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    var draft = try core.work.Document.fromSource(a, root, 1, .{}, state.doc.source());
    defer draft.deinit();
    const first = addLayerAction(&draft);
    _ = try core.applyAction(a, &draft, state.policy, first);
    const undo: core.Action = .{ .operation = .undo, .expected_revision = draft.revision, .expected_source_sha256 = core.Hash.of(draft.source()) };
    _ = try core.applyAction(a, &draft, state.policy, undo);
    const current = try planBytes(&state, &.{ first, undo });
    defer a.free(current);
    try state.apply(io, current);
    var bad = addLayerAction(&draft);
    bad.add_layer.?.sound = "sound-0-harmony";
    const rejected = try planBytes(&state, &.{ first, undo, bad });
    defer a.free(rejected);
    try std.testing.expectError(error.SoundAlreadyAssigned, state.apply(io, rejected));
    try std.testing.expectEqualStrings(state.saved, state.doc.source());
    try std.testing.expectEqualStrings(current, state.plan_bytes);
    try std.testing.expectEqual(@as(u64, 3), state.doc.revision);
    try std.testing.expect(state.doc.canRedo() and !state.doc.canUndo());
    const next = addLayerAction(&draft);
    const valid = try planBytes(&state, &.{ first, undo, next });
    defer a.free(valid);
    for ([_]usize{ 0, 1, 4, 16, 64 }) |position| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = position });
        state.allocator = failing.allocator();
        const outcome = state.apply(io, valid);
        state.allocator = a;
        try std.testing.expectError(error.OutOfMemory, outcome);
        try std.testing.expectEqualStrings(state.saved, state.doc.source());
        try std.testing.expectEqualStrings(current, state.plan_bytes);
        try std.testing.expectEqual(@as(u64, 3), state.doc.revision);
        try std.testing.expect(state.doc.canRedo() and !state.doc.canUndo());
    }
}

test "V3 membership global16 cap independent of per-state four-track cap" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try membershipSource(8);
    defer a.free(text);
    var doc = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
    defer doc.deinit();
    var parsed = try core.project.parse(a, text);
    defer parsed.deinit();
    for (0..8) |i| {
        const state_id = try std.fmt.allocPrint(a, "node-{d}", .{7 - i});
        defer a.free(state_id);
        const segment = try std.fmt.allocPrint(a, "segment-{d}", .{i});
        defer a.free(segment);
        const layer = try std.fmt.allocPrint(a, "extra-{d}", .{i});
        defer a.free(layer);
        const sound = try core.edge_edit.authorId(parsed.sourceAST(), .sounds, @intCast(8 + i));
        var next = addLayerAction(&doc);
        next.add_layer = .{ .state = state_id, .segment = segment, .layer = layer, .sound = sound, .expected_layer_count = 1 };
        _ = try core.applyAction(a, &doc, core.wire.canonical_policy, next);
    }
    var after = try core.project.parse(a, doc.source());
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 16), after.sourceAST().tables.layers.len);
    var rejected = addLayerAction(&doc);
    rejected.add_layer = .{ .state = "node-7", .segment = "segment-0", .layer = "seventeenth", .sound = "sound-0-harmony", .expected_layer_count = 2 };
    try expectMembershipFailure(&doc, rejected, error.GraphTrackLimit);
}

test "V3 membership retains CRLF comments authored strings layout and derived platform hash" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try sourceBytes();
    defer a.free(base);
    const note = "[[strings]]\nid=\"retained-note\"\nvalue=\"Unused annotation 保留\" # exact authored note\n";
    const extended = try std.mem.concat(a, u8, &.{ base, "\n", note });
    defer a.free(extended);
    const text = try std.mem.replaceOwned(u8, a, extended, "\n", "\r\n");
    defer a.free(text);
    // Adding authored strings changes the interned platform key-name index.
    // Rebind the fixture before exercising any editor operation.
    var fixture_parsed = try core.project.parse(a, text);
    defer fixture_parsed.deinit();
    const fixture_profile = fixture_parsed.sourceAST().tables.platforms[0];
    const old_hash = std.fmt.bytesToHex(fixture_profile.profile_hash, .lower);
    const new_hash = std.fmt.bytesToHex(voice.platformHash(fixture_profile), .lower);
    const rebound = try std.mem.replaceOwned(u8, a, text, &old_hash, &new_hash);
    defer a.free(rebound);
    var doc = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, rebound);
    defer doc.deinit();
    const position: core.Action = .{ .operation = .set_node_position, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()), .set_node_position = .{ .state = "dawn", .x = 152, .y = 288 } };
    _ = try core.applyAction(a, &doc, core.wire.canonical_policy, position);
    const positioned = try a.dupe(u8, doc.source());
    defer a.free(positioned);
    _ = try core.applyAction(a, &doc, core.wire.canonical_policy, addLayerAction(&doc));
    const added = try a.dupe(u8, doc.source());
    defer a.free(added);
    try std.testing.expect(std.mem.indexOf(u8, added, "value=\"Unused annotation 保留\" # exact authored note\r\n") != null);
    var before = try core.project.parse(a, positioned);
    defer before.deinit();
    var after = try core.project.parse(a, added);
    defer after.deinit();
    try std.testing.expectEqualDeep(voice.platformHash(after.sourceAST().tables.platforms[0]), after.sourceAST().tables.platforms[0].profile_hash);
    try std.testing.expectEqual(before.metadata().len, after.metadata().len);
    for (before.metadata(), after.metadata()) |old, next| {
        try std.testing.expectEqualStrings(old.id, next.id);
        try std.testing.expectEqualStrings(old.value, next.value);
    }
    _ = try doc.undo(doc.revision);
    try std.testing.expectEqualStrings(positioned, doc.source());
    _ = try doc.redo(doc.revision);
    try std.testing.expectEqualStrings(added, doc.source());
}

test "initial-state exact payload and cumulative rejection survive saved generation replay" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    var initial = action(&state, .set_initial_state);
    initial.set_initial_state = .{ .expected_initial_state = "dawn", .initial_state = "siege" };
    const bytes = try planBytes(&state, &.{initial});
    defer a.free(bytes);
    var parsed = try core.parsePlan(a, bytes);
    defer parsed.deinit();
    const no_payload = try std.mem.replaceOwned(u8, a, bytes, "\"set_initial_state\":{\"expected_initial_state\":\"dawn\",\"initial_state\":\"siege\"}", "\"set_initial_state\":{}");
    defer a.free(no_payload);
    try std.testing.expectError(error.MissingField, core.parsePlan(a, no_payload));
    const extra = try std.mem.replaceOwned(u8, a, bytes, "\"initial_state\":\"siege\"", "\"initial_state\":\"siege\",\"extra\":\"bad\"");
    defer a.free(extra);
    try std.testing.expectError(error.UnknownField, core.parsePlan(a, extra));
    try state.apply(io, bytes);
    const edited = try a.dupe(u8, state.doc.source());
    defer a.free(edited);
    const rev = state.doc.revision;
    var invalid = initial;
    invalid.expected_revision = rev;
    invalid.expected_source_sha256 = core.Hash.of(edited);
    invalid.set_initial_state = .{ .expected_initial_state = "dawn", .initial_state = "pursuit" };
    const bad_plan = try planBytes(&state, &.{ initial, invalid });
    defer a.free(bad_plan);
    try std.testing.expectError(error.UnexpectedInitialState, state.apply(io, bad_plan));
    try std.testing.expectEqualStrings(edited, state.doc.source());
    try std.testing.expectEqual(rev, state.doc.revision);
    _ = try publish(&state, tmp.dir, "initial-saved");
    const saved_root = try tmp.dir.openDir(io, "initial-saved", .{});
    defer saved_root.close(io);
    var reopened = try core.open(a, io, saved_root);
    defer reopened.deinit();
    try std.testing.expectEqualStrings(edited, reopened.doc.source());
    try apply(&reopened, .undo);
    var checked = try core.project.parse(a, reopened.doc.source());
    defer checked.deinit();
    try std.testing.expectEqual(checked.sourceAST().lookup(.states, "dawn").?, checked.sourceAST().metadata.initial_state);
    const redo = action(&reopened, .redo);
    const cumulative = reopened.plan.actions;
    var actions: std.ArrayList(core.Action) = .empty;
    defer actions.deinit(a);
    try actions.appendSlice(a, cumulative);
    try actions.append(a, redo);
    const redo_plan = try planBytes(&reopened, actions.items);
    defer a.free(redo_plan);
    try reopened.apply(io, redo_plan);
    try std.testing.expectEqualStrings(edited, reopened.doc.source());
}

fn constantFixture(parent: std.Io.Dir, bpm: u32) !std.Io.Dir {
    const root = try fixture(parent);
    errdefer root.close(io);
    const timing = try core.wire.constant_tempo.facts(bpm);
    var recipe: create.Recipe = .{ .schema = create.constant_recipe_schema, .profile = core.wire.constant_tempo.profile, .bpm = bpm, .generation = 1, .project_name = "tempo-checkpoint", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = timing.loop_frames, .entry_frame = 0, .exit_frame = timing.bar_frames, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
    inline for (names, 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for ([_][]const u8{ "harmony", "bass", "motif", "percussion" }, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "native fixture" };
    }
    const text = try create.generateProject(a, &recipe);
    defer a.free(text);
    const policy = try create.generateSpec(a, &recipe);
    defer a.free(policy);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = text });
    try root.writeFile(io, .{ .sub_path = "explicit-policy.json", .data = policy });
    const full = try wav();
    defer a.free(full);
    const media = full[0 .. 44 + @as(usize, @intCast(timing.loop_frames)) * 2];
    put(u32, media, 4, @intCast(media.len - 8));
    put(u32, media, 40, @intCast(media.len - 44));
    var parsed = try core.project.parse(a, text);
    defer parsed.deinit();
    for (parsed.sourceAST().sound_sources) |snd| try root.writeFile(io, .{ .sub_path = snd.path, .data = media });
    return root;
}

fn expectTempoCheckpointMarker(state: *const core.State, enabled: bool) !void {
    var buffer: [core.max_output_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try core.writeSnapshot(state, &writer);
    var snapshot = try std.json.parseFromSlice(std.json.Value, a, writer.buffered(), .{});
    defer snapshot.deinit();
    const marker = snapshot.value.object.get("constant_tempo_checkpoint");
    if (enabled) {
        try std.testing.expectEqualStrings("bugu.sme.constant-tempo-checkpoint/v1", marker.?.object.get("schema").?.string);
        try std.testing.expectEqual(@as(usize, 1), marker.?.object.count());
        try std.testing.expect(snapshot.value.object.get("constant_tempo_edit") != null);
        try std.testing.expectEqualStrings("bugu.sme.constant-tempo-media-update/v1", snapshot.value.object.get("constant_tempo_media_update").?.object.get("schema").?.string);
    } else {
        try std.testing.expect(marker == null);
        try std.testing.expect(snapshot.value.object.get("constant_tempo_media_update") == null);
    }
}

test "constant tempo 128 and 150 checkpoint at generation8 cumulative64 and63 plus1 preserves exact draft media policy and resumes edit save" {
    for ([_]u32{ 128, 150 }) |bpm| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const original = try constantFixture(tmp.dir, bpm);
        defer original.close(io);
        var root = try initProject(tmp.dir, original);
        defer root.close(io);
        for (0..8) |generation| {
            var state = try core.open(a, io, root);
            defer state.deinit();
            var actions: [8]core.Action = undefined;
            const count: usize = if (bpm == 150 and generation == 7) 7 else 8;
            for (actions[0..count], 0..) |*next, i| {
                next.* = action(&state, .set_node_position);
                next.set_node_position = .{ .state = "dawn", .x = @intCast(generation * 8 + i + 1), .y = 1 };
                _ = try core.applyAction(a, &state.doc, state.policy, next.*);
            }
            const bytes = try planBytes(&state, actions[0..count]);
            defer a.free(bytes);
            try state.apply(io, bytes);
            const name = try std.fmt.allocPrint(a, "generation-{d}", .{generation + 1});
            defer a.free(name);
            _ = try publish(&state, tmp.dir, name);
            const next_root = try tmp.dir.openDir(io, name, .{});
            root.close(io);
            root = next_root;
        }
        var capped = try core.open(a, io, root);
        defer capped.deinit();
        try expectTempoCheckpointMarker(&capped, true);
        var gain = action(&capped, .set_layer_gain);
        gain.set_layer_gain = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-0-harmony", .expected_gain_db = 0, .gain_db = -6 };
        const bytes = try planBytes(&capped, &.{gain});
        defer a.free(bytes);
        if (bpm == 150) try capped.apply(io, bytes) else try std.testing.expectError(error.ResourceLimitExceeded, capped.apply(io, bytes));
        try std.testing.expectEqual(@as(usize, if (bpm == 128) 64 else 63), capped.history_actions);
        var status: core.publication.PublicationStatus = .{};
        var failure: core.producer.Failure = .{};
        try std.testing.expectError(error.ResourceLimitExceeded, capped.publish(io, tmp.dir, "capped-denied", .none, &status, &failure));
        const receipt = try capped.checkpoint(io, tmp.dir, "continued", .none, &status, &failure);
        try std.testing.expect(status.payload_published);
        try std.testing.expectEqual(@as(usize, 8), receipt.source_generation);
        try std.testing.expectEqual(@as(usize, if (bpm == 128) 0 else 1), receipt.plan_actions);
        try capped.checkOriginal(io);
        const continued = try tmp.dir.openDir(io, "continued", .{});
        defer continued.close(io);
        var fresh = try core.open(a, io, continued);
        defer fresh.deinit();
        try std.testing.expectEqualStrings(capped.doc.source(), fresh.doc.source());
        try std.testing.expectEqualStrings(capped.policy, fresh.policy);
        try std.testing.expectEqualStrings(fresh.doc.source(), fresh.origin);
        try std.testing.expectEqual(@as(u64, 1), fresh.doc.revision);
        try std.testing.expectEqual(@as(usize, 0), fresh.journal.generations.len);
        try std.testing.expectEqual(@as(usize, 0), fresh.history_actions);
        try std.testing.expect(!fresh.dirty() and !fresh.doc.canUndo() and !fresh.doc.canRedo());
        try std.testing.expectEqual(@as(?u32, bpm), (try core.wire.Policy.parseSupported(a, fresh.policy)).constant_bpm);
        try expectTempoCheckpointMarker(&fresh, true);
        var parsed = try core.project.parse(a, fresh.doc.source());
        defer parsed.deinit();
        for (parsed.sourceAST().sound_sources) |snd| try verifySameFile(root, continued, snd.path, 2 * 1024 * 1024);
        try verifySameFile(root, continued, "markers/notes.txt", 1024);
        _ = try continued.statFile(io, "markers/retained-empty", .{ .follow_symlinks = false });
        var next = action(&fresh, .set_initial_state);
        next.set_initial_state = .{ .expected_initial_state = "dawn", .initial_state = "pursuit" };
        const next_bytes = try planBytes(&fresh, &.{next});
        defer a.free(next_bytes);
        try fresh.apply(io, next_bytes);
        _ = try publish(&fresh, tmp.dir, "continued-saved");
        const saved = try tmp.dir.openDir(io, "continued-saved", .{});
        defer saved.close(io);
        var reopened = try core.open(a, io, saved);
        defer reopened.deinit();
        try std.testing.expectEqualStrings(fresh.doc.source(), reopened.doc.source());
        try std.testing.expectEqual(@as(usize, 1), reopened.journal.generations.len);
        try apply(&reopened, .undo);
        try std.testing.expectEqualStrings(capped.doc.source(), reopened.doc.source());
    }
}

test "constant checkpoint rejects changed saved source and retained media" {
    for ([_]bool{ false, true }) |mutate_media| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const original = try constantFixture(tmp.dir, 128);
        defer original.close(io);
        const root = try initProject(tmp.dir, original);
        defer root.close(io);
        var state = try core.open(a, io, root);
        defer state.deinit();
        var status: core.publication.PublicationStatus = .{};
        var failure: core.producer.Failure = .{};
        try std.testing.expectError(error.MissingField, state.mediaUpdate(io, "{}", "", tmp.dir, "media-denied", .none, &status, &failure));
        try std.testing.expectError(error.MissingField, state.mediaCheck(io, "{}", "", &failure));
        var parsed = try core.project.parse(a, state.doc.source());
        defer parsed.deinit();
        const path = if (mutate_media) parsed.sourceAST().sound_sources[15].path else "project.toml";
        try root.writeFile(io, .{ .sub_path = path, .data = "changed after open" });
        try std.testing.expectError(error.ProtectedInputChanged, state.checkpoint(io, tmp.dir, "denied", .none, &status, &failure));
        try std.testing.expect(!status.payload_published);
        try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, "denied", .{}));
        try std.testing.expectEqual(@as(u64, 1), state.doc.revision);
        try std.testing.expect(!state.attempted);
        try expectOpenFailure(root);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var ordinary = try core.open(a, io, root);
    defer ordinary.deinit();
    try expectTempoCheckpointMarker(&ordinary, false);
}

fn tempoMediaRequest(state: *core.State, input: []const u8, old: []const u8) ![]u8 {
    return core.json(a, core.MediaRequest{ .schema = "bugu.sme.media-update-request/v1", .sound = "sound-0-harmony", .expected_source_sha256 = core.Hash.of(state.doc.source()), .expected_media_sha256 = core.Hash.of(old), .input_bytes = input.len, .input_sha256 = core.Hash.of(input), .original_filename = "tempo.wav", .license = "User declares ownership" });
}
test "constant media all five tempos exact candidate identities retained history and repeat replacement" {
    for ([_]u32{ 120, 125, 128, 144, 150 }) |bpm| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const original = try constantFixture(tmp.dir, bpm);
        defer original.close(io);
        const root = try initProject(tmp.dir, original);
        defer root.close(io);
        var state = try core.open(a, io, root);
        defer state.deinit();
        var position = action(&state, .set_node_position);
        position.set_node_position = .{ .state = "dawn", .x = 721, .y = 259 };
        const plan = try planBytes(&state, &.{position});
        defer a.free(plan);
        try state.apply(io, plan);
        _ = try publish(&state, tmp.dir, "saved");
        const saved = try tmp.dir.openDir(io, "saved", .{});
        defer saved.close(io);
        var pending = try core.open(a, io, saved);
        defer pending.deinit();
        var gain = action(&pending, .set_layer_gain);
        gain.set_layer_gain = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-0-harmony", .expected_gain_db = 0, .gain_db = -6 };
        const gain_plan = try planBytes(&pending, &.{gain});
        defer a.free(gain_plan);
        try pending.apply(io, gain_plan);
        const old = try read(saved, "audio/stem-0-harmony.wav", core.max_file_bytes);
        defer a.free(old);
        const input = try a.dupe(u8, old);
        defer a.free(input);
        input[44] ^= 1;
        const request = try tempoMediaRequest(&pending, input, old);
        defer a.free(request);
        var failure: core.producer.Failure = .{};
        var status: core.publication.PublicationStatus = .{};
        const full = try wav();
        defer a.free(full);
        for ([_]u32{ 120, 125, 128, 144, 150 }) |other_bpm| {
            if (other_bpm == bpm) continue;
            const other_frames = (try core.wire.constant_tempo.facts(other_bpm)).loop_frames;
            const wrong = full[0 .. 44 + @as(usize, @intCast(other_frames)) * 2];
            put(u32, wrong, 4, @intCast(wrong.len - 8));
            put(u32, wrong, 40, @intCast(wrong.len - 44));
            const wrong_request = try tempoMediaRequest(&pending, wrong, old);
            defer a.free(wrong_request);
            try std.testing.expectError(error.InvalidReplacementWav, pending.mediaCheck(io, wrong_request, wrong, &failure));
        }
        const check = try pending.mediaCheck(io, request, input, &failure);
        try std.testing.expect(!check.project_published and !pending.attempted);
        const receipt = try pending.mediaUpdate(io, request, input, tmp.dir, "updated", .none, &status, &failure);
        inline for (.{ "after_project_sha256", "after_policy_sha256", "after_provenance_sha256", "after_journal_sha256", "ledger_sha256" }) |field| try std.testing.expect(@field(check, field).eql(@field(receipt, field)));
        try std.testing.expectEqual(@as(usize, 1), receipt.source_generation);
        try std.testing.expectEqual(@as(usize, 1), receipt.source_history_actions);
        try std.testing.expectEqual(@as(usize, 1), receipt.plan_actions);
        try pending.checkOriginal(io);
        const updated = try tmp.dir.openDir(io, "updated", .{});
        defer updated.close(io);
        var fresh = try core.open(a, io, updated);
        defer fresh.deinit();
        try expectTempoCheckpointMarker(&fresh, true);
        try std.testing.expectEqual(@as(u64, 1), fresh.doc.revision);
        try std.testing.expectEqual(@as(usize, 0), fresh.journal.generations.len);
        try std.testing.expect(!fresh.doc.canUndo() and !fresh.doc.canRedo() and !fresh.dirty());
        try std.testing.expectEqualStrings(pending.policy, fresh.policy);
        var before = try core.project.parse(a, pending.doc.source());
        defer before.deinit();
        var after = try core.project.parse(a, fresh.doc.source());
        defer after.deinit();
        try std.testing.expectEqual(@as(f32, -6), after.sourceAST().tables.layers[0].gain_db);
        for (before.metadata(), after.metadata()) |left, right| {
            try std.testing.expectEqualStrings(left.id, right.id);
            try std.testing.expectEqualStrings(left.value, right.value);
        }
        for (after.sourceAST().sound_sources, 0..) |snd, i| {
            if (i == 0) {
                try std.testing.expectEqual((try core.wire.constant_tempo.facts(bpm)).loop_frames, snd.import.?.loop.?.end);
                try std.testing.expectEqualSlices(u8, &core.Hash.of(input).bytes, &snd.import.?.source_hash);
            } else try verifySameFile(saved, updated, snd.path, core.max_file_bytes);
        }
        const second_request = try tempoMediaRequest(&fresh, old, input);
        defer a.free(second_request);
        _ = try fresh.mediaUpdate(io, second_request, old, tmp.dir, "second", .none, &status, &failure);
        try fresh.checkOriginal(io);
    }
}
test "constant media malformed lengths stale hashes route and publication faults fail safely" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try constantFixture(tmp.dir, 128);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    const old = try read(root, "audio/stem-0-harmony.wav", core.max_file_bytes);
    defer a.free(old);
    var state = try core.open(a, io, root);
    defer state.deinit();
    var failure: core.producer.Failure = .{};
    const long = try wav();
    defer a.free(long);
    for ([_][]const u8{ old[0 .. old.len - 2], long }) |bad| {
        const request = try tempoMediaRequest(&state, bad, old);
        defer a.free(request);
        try std.testing.expectError(error.InvalidReplacementWav, state.mediaCheck(io, request, bad, &failure));
        try std.testing.expect(!state.attempted);
    }
    const malformed = try a.dupe(u8, old);
    defer a.free(malformed);
    malformed[20] = 3;
    const malformed_request = try tempoMediaRequest(&state, malformed, old);
    defer a.free(malformed_request);
    try std.testing.expectError(error.InvalidReplacementWav, state.mediaCheck(io, malformed_request, malformed, &failure));
    const valid = try tempoMediaRequest(&state, old, old);
    defer a.free(valid);
    state.plan.route = &.{ "dawn", "pursuit", "siege" };
    try std.testing.expectError(error.CheckpointRouteNotAllowed, state.mediaCheck(io, valid, old, &failure));
    state.plan.route = null;
    const parsed = try std.json.parseFromSlice(core.MediaRequest, a, valid, .{});
    defer parsed.deinit();
    var bad = parsed.value;
    bad.expected_source_sha256 = core.Hash.of("stale");
    const stale_source = try core.json(a, bad);
    defer a.free(stale_source);
    try std.testing.expectError(error.StaleGraphSource, state.mediaCheck(io, stale_source, old, &failure));
    bad = parsed.value;
    bad.expected_media_sha256 = core.Hash.of("stale");
    const stale_media = try core.json(a, bad);
    defer a.free(stale_media);
    try std.testing.expectError(error.StaleMediaSource, state.mediaCheck(io, stale_media, old, &failure));
    for ([_]core.Fault{ .reserve, .file_write, .file_sync, .publish }, 0..) |fault, i| {
        var fresh = try core.open(a, io, root);
        defer fresh.deinit();
        var status: core.publication.PublicationStatus = .{};
        const name = try std.fmt.allocPrint(a, "failed-{d}", .{i});
        defer a.free(name);
        if (fresh.mediaUpdate(io, valid, old, tmp.dir, name, fault, &status, &failure)) |_| return error.ExpectedFailure else |_| {}
        try std.testing.expect(!status.payload_published);
        try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, name, .{}));
        try fresh.checkOriginal(io);
    }
}
