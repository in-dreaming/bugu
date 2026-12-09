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

fn checkpoint(state: *core.State, parent: std.Io.Dir, name: []const u8) !core.CheckpointReceipt {
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    return state.checkpoint(io, parent, name, .none, &status, &failure);
}
fn resetCheck(parent: std.Io.Dir, name: []const u8, expected: []const u8) !void {
    const root = try parent.openDir(io, name, .{ .follow_symlinks = false });
    defer root.close(io);
    var fresh = try core.open(a, io, root);
    defer fresh.deinit();
    try std.testing.expectEqualStrings(expected, fresh.doc.source());
    try std.testing.expectEqualStrings(expected, fresh.origin);
    try std.testing.expectEqual(@as(u64, 1), fresh.doc.revision);
    try std.testing.expectEqual(@as(usize, 0), fresh.journal.generations.len);
    try std.testing.expectEqual(@as(usize, 0), fresh.history_actions);
    try std.testing.expect(!fresh.doc.canUndo() and !fresh.doc.canRedo() and !fresh.dirty());
}
test "checkpoint binds dirty draft and resets redo and history-only plans without changing original" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    for (0..3) |mode| {
        var state = try core.open(a, io, root);
        defer state.deinit();
        var actions: [3]core.Action = undefined;
        actions[0] = action(&state, .retarget);
        _ = try core.applyAction(a, &state.doc, state.policy, actions[0]);
        var count: usize = 1;
        if (mode > 0) {
            actions[1] = action(&state, .undo);
            _ = try core.applyAction(a, &state.doc, state.policy, actions[1]);
            count = 2;
        }
        if (mode > 1) {
            actions[2] = action(&state, .redo);
            _ = try core.applyAction(a, &state.doc, state.policy, actions[2]);
            count = 3;
        }
        const bytes = try planBytes(&state, actions[0..count]);
        defer a.free(bytes);
        try state.apply(io, bytes);
        const name = try std.fmt.allocPrint(a, "checkpoint-{d}", .{mode});
        defer a.free(name);
        const receipt = try checkpoint(&state, tmp.dir, name);
        try std.testing.expect(receipt.history_reset and !receipt.original_modified and !receipt.old_history_migrated and receipt.project_published);
        try std.testing.expect(receipt.plan_sha256.eql(core.Hash.of(bytes)));
        try std.testing.expect(receipt.current_project_sha256.eql(core.Hash.of(state.doc.source())));
        try std.testing.expectEqual(count, receipt.plan_actions);
        try resetCheck(tmp.dir, name, state.doc.source());
        try state.checkOriginal(io);
    }
}
test "checkpoint exact generation8 and cumulative64 then repeated checkpoint has no metadata growth" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    var root = try initProject(tmp.dir, original);
    defer root.close(io);
    for (0..8) |generation| {
        var state = try core.open(a, io, root);
        defer state.deinit();
        var actions: [8]core.Action = undefined;
        for (&actions, 0..) |*next, i| {
            next.* = .{ .operation = .set_node_position, .expected_revision = state.doc.revision, .expected_source_sha256 = core.Hash.of(state.doc.source()), .set_node_position = .{ .state = "dawn", .x = @intCast(generation * 8 + i + 1), .y = 1 } };
            _ = try core.applyAction(a, &state.doc, state.policy, next.*);
        }
        const bytes = try planBytes(&state, &actions);
        defer a.free(bytes);
        try state.apply(io, bytes);
        const name = try std.fmt.allocPrint(a, "generation-{d}", .{generation + 1});
        defer a.free(name);
        _ = try publish(&state, tmp.dir, name);
        const next_root = try tmp.dir.openDir(io, name, .{ .follow_symlinks = false });
        root.close(io);
        root = next_root;
    }
    var capped = try core.open(a, io, root);
    defer capped.deinit();
    try std.testing.expectEqual(@as(usize, 8), capped.journal.generations.len);
    try std.testing.expectEqual(@as(usize, 64), capped.history_actions);
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    try std.testing.expectError(error.ResourceLimitExceeded, capped.publish(io, tmp.dir, "old-save-denied", .none, &status, &failure));
    const receipt = try checkpoint(&capped, tmp.dir, "continued");
    try std.testing.expectEqual(@as(usize, 64), receipt.source_history_actions);
    try std.testing.expectEqual(@as(usize, 8), receipt.source_generation);
    try resetCheck(tmp.dir, "continued", capped.doc.source());
    const continued = try tmp.dir.openDir(io, "continued", .{ .follow_symlinks = false });
    defer continued.close(io);
    var fresh = try core.open(a, io, continued);
    defer fresh.deinit();
    const second = try checkpoint(&fresh, tmp.dir, "continued-again");
    try std.testing.expect(receipt.after_provenance_sha256.eql(second.after_provenance_sha256));
    try std.testing.expect(receipt.after_journal_sha256.eql(second.after_journal_sha256));
    var editable = try core.open(a, io, continued);
    defer editable.deinit();
    try apply(&editable, .retarget);
    _ = try publish(&editable, tmp.dir, "saved-after-continuation");
    try capped.checkOriginal(io);
}
test "checkpoint Cue gain membership layout preserve exact source policy retained files and directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    try original.writeFile(io, .{ .sub_path = "explicit-policy.json", .data = core.wire.canonical_cue_policy });
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    var actions: [4]core.Action = undefined;
    const kinds = [_]core.Operation{ .set_exit_cue, .set_layer_gain, .add_layer, .set_node_position };
    for (kinds, 0..) |kind, i| {
        actions[i] = .{ .operation = kind, .expected_revision = state.doc.revision, .expected_source_sha256 = core.Hash.of(state.doc.source()) };
        switch (kind) {
            .set_exit_cue => actions[i].set_exit_cue = .{ .state = "dawn", .segment = "segment-0-dawn", .cue = "exit-0", .expected_tick = 3840, .tick = 3001 },
            .set_layer_gain => actions[i].set_layer_gain = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-0", .expected_gain_db = 0, .gain_db = -12 },
            .add_layer => actions[i].add_layer = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "added-track", .sound = "sound-3-percussion", .expected_layer_count = 1 },
            .set_node_position => actions[i].set_node_position = .{ .state = "dawn", .x = 123, .y = 456 },
            else => unreachable,
        }
        _ = try core.applyAction(a, &state.doc, state.policy, actions[i]);
    }
    const bytes = try planBytes(&state, &actions);
    defer a.free(bytes);
    try state.apply(io, bytes);
    _ = try checkpoint(&state, tmp.dir, "cue");
    try resetCheck(tmp.dir, "cue", state.doc.source());
    const fresh = try tmp.dir.openDir(io, "cue", .{ .follow_symlinks = false });
    defer fresh.close(io);
    try verifySameFile(root, fresh, core.policy_name, core.max_file_bytes);
    for (state.retained.files) |file| try verifySameFile(root, fresh, file.path, core.max_file_bytes);
    for (state.retained.directories) |path| {
        const dir = try fresh.openDir(io, path, .{ .follow_symlinks = false });
        dir.close(io);
    }
    try state.checkOriginal(io);
}
test "checkpoint rejects routes changed plan changed input existing and inside destinations and publication faults" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    for ([_]core.Fault{ .reserve, .file_write, .file_sync, .publish }, 0..) |fault, i| {
        var state = try core.open(a, io, root);
        defer state.deinit();
        var status: core.publication.PublicationStatus = .{};
        var failure: core.producer.Failure = .{};
        const name = try std.fmt.allocPrint(a, "failed-{d}", .{i});
        defer a.free(name);
        if (state.checkpoint(io, tmp.dir, name, fault, &status, &failure)) |_| return error.ExpectedPublicationFailure else |_| {}
        try std.testing.expect(!status.payload_published);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, name, .{ .follow_symlinks = false }));
        try state.checkOriginal(io);
    }
    var state = try core.open(a, io, root);
    defer state.deinit();
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    state.plan.route = &.{ "dawn", "pursuit", "siege" };
    try std.testing.expectError(error.CheckpointRouteNotAllowed, state.checkpoint(io, tmp.dir, "route", .none, &status, &failure));
    state.plan.route = null;
    if (state.checkpoint(io, root, "inside", .none, &status, &failure)) |_| return error.ExpectedPathFailure else |_| {}
    try tmp.dir.writeFile(io, .{ .sub_path = "guard.json", .data = "changed" });
    state.plan_guard = .{ .root = tmp.dir, .path = "guard.json", .bytes = state.plan_bytes };
    try std.testing.expectError(error.ProtectedPlanChanged, state.checkpoint(io, tmp.dir, "guard", .none, &status, &failure));
    state.plan_guard = null;
    try root.writeFile(io, .{ .sub_path = "new-file", .data = "changed" });
    try std.testing.expectError(error.ProtectedInputChanged, state.checkpoint(io, tmp.dir, "changed", .none, &status, &failure));
}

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

test "checkpoint rejects saved and pending Stinger composition and undo cannot hide unsupported plan" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const wave = smallOverlayWave();
    try original.writeFile(io, .{ .sub_path = "audio/stinger.wav", .data = &wave });
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    const hash = std.fmt.bytesToHex(core.stinger_edit.overlay.hash(&wave), .lower);
    const overlay = try core.json(a, .{ .schema = core.stinger_edit.overlay.schema, .stinger_id = "0000000000000101", .source_path = "audio/stinger.wav", .audio_sha256 = @as([]const u8, &hash), .frames = @as(u32, 1), .sync = "next_beat" });
    defer a.free(overlay);
    for (0..3) |mode| {
        var state = try core.open(a, io, root);
        defer state.deinit();
        var actions: [2]core.Action = undefined;
        actions[0] = .{ .operation = .set_stinger_overlay, .expected_revision = state.doc.revision, .expected_source_sha256 = core.Hash.of(state.doc.source()), .set_stinger_overlay = .{ .definition = overlay } };
        _ = try core.applyAction(a, &state.doc, state.policy, actions[0]);
        var count: usize = 1;
        if (mode == 1) {
            actions[1] = action(&state, .undo);
            _ = try core.applyAction(a, &state.doc, state.policy, actions[1]);
            count = 2;
        } else if (mode == 2) {
            actions[1] = .{ .operation = .set_fixed_sidechain, .expected_revision = state.doc.revision, .expected_source_sha256 = core.Hash.of(state.doc.source()), .set_fixed_sidechain = .{ .definition = fixed_sidechain_definition } };
            _ = try core.applyAction(a, &state.doc, state.policy, actions[1]);
            count = 2;
        }
        const bytes = try planBytes(&state, actions[0..count]);
        defer a.free(bytes);
        try state.apply(io, bytes);
        var status: core.publication.PublicationStatus = .{};
        var failure: core.producer.Failure = .{};
        try std.testing.expectError(error.CheckpointCompositionNotSupported, state.checkpoint(io, tmp.dir, "forbidden", .none, &status, &failure));
        try std.testing.expect(!status.payload_published and !state.attempted);
        if (mode != 1) {
            const name = try std.fmt.allocPrint(a, "composition-{d}", .{mode});
            defer a.free(name);
            _ = try publish(&state, tmp.dir, name);
            const saved = try tmp.dir.openDir(io, name, .{ .follow_symlinks = false });
            defer saved.close(io);
            var reopened = try core.open(a, io, saved);
            defer reopened.deinit();
            try std.testing.expectError(error.CheckpointCompositionNotSupported, reopened.checkpoint(io, tmp.dir, "forbidden", .none, &status, &failure));
            try reopened.checkOriginal(io);
        }
    }
}
