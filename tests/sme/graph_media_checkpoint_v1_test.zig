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

fn mediaRequest(state: *core.State, input: []const u8, sound: []const u8) ![]u8 {
    const old = try read(state.root, "audio/stem-0-harmony.wav", core.max_file_bytes);
    defer a.free(old);
    return core.json(a, core.MediaRequest{ .schema = "bugu.sme.media-update-request/v1", .sound = sound, .expected_source_sha256 = core.Hash.of(state.doc.source()), .expected_media_sha256 = core.Hash.of(old), .input_bytes = input.len, .input_sha256 = core.Hash.of(input), .original_filename = "recording.wav", .license = "User declares ownership" });
}
test "media update atomic publication failures retain original and no usable destination" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    const input = try wav();
    defer a.free(input);
    for ([_]core.Fault{ .reserve, .file_write, .file_sync, .publish }, 0..) |fault, i| {
        var state = try core.open(a, io, root);
        defer state.deinit();
        const request = try mediaRequest(&state, input, "sound-0-harmony");
        defer a.free(request);
        var status: core.publication.PublicationStatus = .{};
        var failure: core.producer.Failure = .{};
        const name = try std.fmt.allocPrint(a, "failed-media-{d}", .{i});
        defer a.free(name);
        if (state.mediaUpdate(io, request, input, tmp.dir, name, fault, &status, &failure)) |_| return error.ExpectedFailure else |_| {}
        try std.testing.expect(!status.payload_published and state.attempted);
        try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, name, .{}));
        try state.checkOriginal(io);
    }
}

test "media update unused retained sound same PCM declaration and saved pending undo tail" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var saved = try core.open(a, io, root);
    defer saved.deinit();
    try apply(&saved, .retarget);
    _ = try publish(&saved, tmp.dir, "saved");
    const saved_root = try tmp.dir.openDir(io, "saved", .{});
    defer saved_root.close(io);
    var state = try core.open(a, io, saved_root);
    defer state.deinit();
    try apply(&state, .undo);
    const input = try wav();
    defer a.free(input);
    const request = try mediaRequest(&state, input, "sound-15-percussion");
    defer a.free(request);
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    const receipt = try state.mediaUpdate(io, request, input, tmp.dir, "updated", .none, &status, &failure);
    try std.testing.expect(receipt.before_media_sha256.eql(receipt.after_media_sha256));
    try std.testing.expectEqual(@as(usize, 1), receipt.source_generation);
    try std.testing.expectEqual(@as(usize, 1), receipt.source_history_actions);
    try std.testing.expectEqual(@as(usize, 1), receipt.plan_actions);
    const fresh_root = try tmp.dir.openDir(io, "updated", .{});
    defer fresh_root.close(io);
    var fresh = try core.open(a, io, fresh_root);
    defer fresh.deinit();
    try std.testing.expect(!fresh.doc.canUndo() and !fresh.doc.canRedo() and !fresh.dirty());
    try std.testing.expectEqual(@as(u64, 1), fresh.doc.revision);
    try state.checkOriginal(io);
    try apply(&fresh, .retarget);
    _ = try publish(&fresh, tmp.dir, "edited-after-update");
}
fn rejectMedia(state: *core.State, parent: std.Io.Dir, status: *core.publication.PublicationStatus, failure: *core.producer.Failure) !void {
    const input = try wav();
    defer a.free(input);
    const request = try mediaRequest(state, input, "sound-0-harmony");
    defer a.free(request);
    try std.testing.expectError(error.CheckpointCompositionNotSupported, state.mediaUpdate(io, request, input, parent, "forbidden", .none, status, failure));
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

test "media update rejects saved pending and hidden Stinger sidechain and undone saved history" {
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
        try rejectMedia(&state, tmp.dir, &status, &failure);
        try std.testing.expect(!status.payload_published and !state.attempted);
        {
            const name = try std.fmt.allocPrint(a, "composition-{d}", .{mode});
            defer a.free(name);
            _ = try publish(&state, tmp.dir, name);
            const saved = try tmp.dir.openDir(io, name, .{ .follow_symlinks = false });
            defer saved.close(io);
            var reopened = try core.open(a, io, saved);
            defer reopened.deinit();
            try rejectMedia(&reopened, tmp.dir, &status, &failure);
            try reopened.checkOriginal(io);
        }
    }
}

test "media check owns no publication capability and matches actual candidate after rejection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = try fixture(tmp.dir);
    defer original.close(io);
    const root = try initProject(tmp.dir, original);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    const input = try wav();
    defer a.free(input);
    const bad_request = try mediaRequest(&state, input[0 .. input.len - 2], "sound-0-harmony");
    defer a.free(bad_request);
    var failure: core.producer.Failure = .{};
    try std.testing.expectError(error.InvalidReplacementWav, state.mediaCheck(io, bad_request, input[0 .. input.len - 2], &failure));
    try std.testing.expect(!state.attempted);
    const request = try mediaRequest(&state, input, "sound-0-harmony");
    defer a.free(request);
    const check = try state.mediaCheck(io, request, input, &failure);
    try std.testing.expectEqualStrings("bugu.sme.media-update-check-result/v1", check.schema);
    try std.testing.expect(!check.project_published and !check.history_reset and !state.attempted);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "updated", .{}));
    try state.checkOriginal(io);
    var status: core.publication.PublicationStatus = .{};
    const published = try state.mediaUpdate(io, request, input, tmp.dir, "updated", .none, &status, &failure);
    inline for (.{ "request_sha256", "plan_sha256", "current_project_sha256", "before_media_sha256", "after_media_sha256", "after_project_sha256", "after_policy_sha256", "after_provenance_sha256", "after_journal_sha256", "ledger_sha256" }) |field| try std.testing.expect(@field(check, field).eql(@field(published, field)));
    try std.testing.expect(published.project_published and published.history_reset);
    try state.checkOriginal(io);
}
