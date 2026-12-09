//! Real initial-attachment validation, distinct ordinary and versioned roles.
pub const constant_tempo_stinger_attach_v1 = true;
const std = @import("std");
const core = @import("sme-author-graph-project-v3");
const versioned = @import("sme-author-attach-versioned-graph-project-v3");
const create = @import("sme-author-create-scene");
var a: std.mem.Allocator = undefined;
var io: std.Io = undefined;
var probe_root: std.Io.Dir = undefined;
var fixture_number: usize = 0;
fn wav(frames: u32, amplitude: f64) ![]u8 {
    const bytes = try a.alloc(u8, 44 + @as(usize, frames) * 2);
    @memset(bytes, 0);
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], @intCast(bytes.len - 8), .little);
    @memcpy(bytes[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 1, .little);
    std.mem.writeInt(u16, bytes[22..24], 1, .little);
    std.mem.writeInt(u32, bytes[24..28], 48000, .little);
    std.mem.writeInt(u32, bytes[28..32], 96000, .little);
    std.mem.writeInt(u16, bytes[32..34], 2, .little);
    std.mem.writeInt(u16, bytes[34..36], 16, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], frames * 2, .little);
    for (0..frames) |i| std.mem.writeInt(i16, bytes[44 + i * 2 ..][0..2], @intFromFloat(@sin(2 * std.math.pi * 120 * @as(f64, @floatFromInt(i)) / 48000) * amplitude), .little);
    return bytes;
}
fn fixture(parent: std.Io.Dir, bpm: u32) !std.Io.Dir {
    try parent.createDir(io, "source", .default_dir);
    const root = try parent.openDir(io, "source", .{});
    defer root.close(io);
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    const t = try core.wire.constant_tempo.facts(bpm);
    var r: create.Recipe = .{ .schema = create.constant_recipe_schema, .profile = core.wire.constant_tempo.profile, .bpm = bpm, .generation = 1, .project_name = "media-replacement", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = t.loop_frames, .entry_frame = 0, .exit_frame = t.bar_frames, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
    inline for ([_][]const u8{ "dawn", "pursuit", "siege", "aftermath" }, 0..) |name, i| {
        r.scenes[i] = .{ .name = name, .stems = undefined };
        inline for ([_][]const u8{ "harmony", "bass", "motif", "percussion" }, 0..) |stem, j| r.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "fixture" };
    }
    const base = try create.generateProject(a, &r);
    defer a.free(base);
    const policy = try create.generateSpec(a, &r);
    defer a.free(policy);
    const text = base;
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = text });
    try root.writeFile(io, .{ .sub_path = "policy.json", .data = policy });
    try root.writeFile(io, .{ .sub_path = "markers/keep.txt", .data = "preserved marker" });
    var parsed = try core.project.parse(a, text);
    defer parsed.deinit();
    const scene = try wav(@intCast(t.loop_frames), 700);
    defer a.free(scene);
    for (parsed.sourceAST().sound_sources) |snd| try root.writeFile(io, .{ .sub_path = snd.path, .data = scene });
    var ledger: core.Ledger = .{ .schema = "bugu.sme.media-source-ledger/v1", .license_scope = "user_declarations_not_independently_verified", .sources = undefined };
    for (parsed.sourceAST().sound_sources, 0..) |snd, i| {
        const id = for (parsed.sourceAST().authors) |entry| {
            if (entry.table == .sounds and entry.index == snd.sound) break entry.id;
        } else unreachable;
        ledger.sources[i] = .{ .sound = id, .path = snd.path, .bytes = scene.len, .sha256 = core.Hash.of(scene), .declaration = .existing_baseline };
    }
    const ledger_bytes = try core.json(a, ledger);
    defer a.free(ledger_bytes);
    try root.writeFile(io, .{ .sub_path = core.ledger_name, .data = ledger_bytes });
    var initialized = try core.initialize(a, io, root, "policy.json");
    defer initialized.deinit();
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    _ = try initialized.publish(io, parent, "saved", .none, &status, &failure);
    return parent.openDir(io, "saved", .{});
}
const Tmp = struct {
    dir: std.Io.Dir,
    fn cleanup(self: *Tmp) void {
        self.dir.close(io);
    }
};
fn tmpDir() !Tmp {
    const name = try std.fmt.allocPrint(a, "fixture-{d}", .{fixture_number});
    defer a.free(name);
    fixture_number += 1;
    try probe_root.createDir(io, name, .default_dir);
    return .{ .dir = try probe_root.openDir(io, name, .{}) };
}
fn requestFor(state: *core.State, input: []const u8) versioned.StingerAttachRequest {
    return .{ .schema = "bugu.sme.constant-tempo-stinger-attach-request/v1", .expected_project_sha256 = core.Hash.of(state.saved), .expected_policy_sha256 = core.Hash.of(state.policy), .expected_provenance_sha256 = core.Hash.of(state.authority), .expected_revision = state.saved_revision, .input_bytes = input.len, .input_sha256 = core.Hash.of(input), .frames = @intCast((input.len - 44) / 2), .stinger_id = "ffffffffffffffff", .sync = .next_bar, .acknowledge_history_reset = true };
}
fn check(state: *core.State, request: versioned.StingerAttachRequest, input: []const u8) !versioned.StingerAttachReceipt {
    const bytes = try core.json(a, request);
    defer a.free(bytes);
    var failure: versioned.producer.Failure = .{};
    return versioned.stingerAttachCheck(state, io, bytes, input, &failure);
}
fn verifyOutput(state: *core.State, parent: std.Io.Dir, name: []const u8, input: []const u8) !void {
    const out = try parent.openDir(io, name, .{});
    defer out.close(io);
    var fresh = try versioned.open(a, io, out);
    defer fresh.deinit();
    try std.testing.expect(fresh.saved_revision == 1 and fresh.journal.generations.len == 0 and fresh.history_actions == 0 and !fresh.doc.canUndo() and !fresh.doc.canRedo());
    try std.testing.expect(std.mem.startsWith(u8, fresh.saved, state.saved));
    try std.testing.expectEqualStrings(fresh.saved, fresh.origin);
    for (state.retained.files) |file| {
        const actual = try core.producer.readFile(a, io, out, file.path, core.max_file_bytes);
        defer a.free(actual);
        try std.testing.expectEqualStrings(file.bytes, actual);
    }
    const actual = try core.producer.readFile(a, io, out, versioned.attachment_media_path, 96044);
    defer a.free(actual);
    try std.testing.expectEqualStrings(input, actual);
    try std.testing.expectError(error.UnsupportedConstantTempoOperation, core.open(a, io, out));
    try state.checkOriginal(io);
}
fn arrangementStep(state: *versioned.State, actions: *std.ArrayList(versioned.Action), template: versioned.Action) !void {
    var action = template;
    action.expected_revision = state.doc.revision;
    action.expected_source_sha256 = versioned.Hash.of(state.doc.source());
    try actions.append(a, action);
    var plan = state.emptyPlan();
    plan.actions = actions.items;
    const bytes = try versioned.json(a, plan);
    defer a.free(bytes);
    try state.apply(io, bytes);
}
fn verifyArrangement(parent: std.Io.Dir, input: []const u8) !void {
    const root = try parent.openDir(io, "attached", .{});
    defer root.close(io);
    var state = try versioned.open(a, io, root);
    defer state.deinit();
    var actions: std.ArrayList(versioned.Action) = .empty;
    defer actions.deinit(a);
    var before = try versioned.project.parse(a, state.doc.source());
    defer before.deinit();
    try std.testing.expect(!versioned.initial_state_edit.supported(&before));
    try std.testing.expect(!versioned.layer_sound_swap.supported(&before));
    try std.testing.expect(!versioned.structure_edit.membershipSupported(&before));
    var snapshot = std.Io.Writer.Allocating.init(a);
    defer snapshot.deinit();
    try versioned.writeSnapshot(&state, &snapshot.writer);
    try std.testing.expect(std.mem.indexOf(u8, snapshot.written(), "bugu.sme.constant-tempo-stinger-arrangement/v1") != null);
    const revision: u64 = 0;
    const hash: versioned.Hash = undefined;
    try arrangementStep(&state, &actions, .{ .operation = .set_node_position, .expected_revision = revision, .expected_source_sha256 = hash, .set_node_position = .{ .state = "dawn", .x = 111, .y = 222 } });
    try arrangementStep(&state, &actions, .{ .operation = .add_edge, .expected_revision = revision, .expected_source_sha256 = hash, .add_edge = .{ .edge = "extra", .from = "dawn", .to = "siege" } });
    try arrangementStep(&state, &actions, .{ .operation = .retarget, .expected_revision = revision, .expected_source_sha256 = hash, .retarget = .{ .edge = "extra", .expected_from = "dawn", .expected_to = "siege", .new_from = "dawn", .new_to = "aftermath" } });
    try arrangementStep(&state, &actions, .{ .operation = .remove_edge, .expected_revision = revision, .expected_source_sha256 = hash, .remove_edge = .{ .edge = "extra", .expected_from = "dawn", .expected_to = "aftermath" } });
    try arrangementStep(&state, &actions, .{ .operation = .set_initial_state, .expected_revision = revision, .expected_source_sha256 = hash, .set_initial_state = .{ .expected_initial_state = "dawn", .initial_state = "pursuit" } });
    try arrangementStep(&state, &actions, .{ .operation = .swap_layer_sounds, .expected_revision = revision, .expected_source_sha256 = hash, .swap_layer_sounds = .{ .state_a = "dawn", .segment_a = "segment-0-dawn", .layer_a = "layer-0-harmony", .expected_sound_a = "sound-0-harmony", .state_b = "pursuit", .segment_b = "segment-1-pursuit", .layer_b = "layer-4-harmony", .expected_sound_b = "sound-4-harmony" } });
    try arrangementStep(&state, &actions, .{ .operation = .remove_layer, .expected_revision = revision, .expected_source_sha256 = hash, .remove_layer = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-1-bass", .expected_sound = "sound-1-bass", .expected_gain_db = 0, .expected_layer_count = 4 } });
    try arrangementStep(&state, &actions, .{ .operation = .add_layer, .expected_revision = revision, .expected_source_sha256 = hash, .add_layer = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "new-bass", .sound = "sound-1-bass", .expected_layer_count = 3 } });
    try arrangementStep(&state, &actions, .{ .operation = .split_state, .expected_revision = revision, .expected_source_sha256 = hash, .split_state = .{ .state = "dawn", .layer = "new-bass", .new_state = "split", .new_edge = "split-edge" } });
    try arrangementStep(&state, &actions, .{ .operation = .merge_state, .expected_revision = revision, .expected_source_sha256 = hash, .merge_state = .{ .state = "split", .expected_predecessor = "dawn", .expected_edge = "split-edge" } });
    try arrangementStep(&state, &actions, .{ .operation = .set_layer_gain, .expected_revision = revision, .expected_source_sha256 = hash, .set_layer_gain = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "new-bass", .expected_gain_db = 0, .gain_db = -3 } });
    // Every arrangement operation retained the exact overlay metadata.
    var after = try versioned.project.parse(a, state.doc.source());
    defer after.deinit();
    const original_overlay = for (before.metadata()) |entry| {
        if (std.mem.eql(u8, entry.id, "bugu.stinger-overlay.v1")) break entry.value;
    } else return error.MissingOverlay;
    const arranged_overlay = for (after.metadata()) |entry| {
        if (std.mem.eql(u8, entry.id, "bugu.stinger-overlay.v1")) break entry.value;
    } else return error.MissingOverlay;
    try std.testing.expectEqualStrings(original_overlay, arranged_overlay);
    const changed_overlay = try std.mem.replaceOwned(u8, a, original_overlay, "next_bar", "immediate");
    defer a.free(changed_overlay);
    try arrangementStep(&state, &actions, .{ .operation = .set_stinger_overlay, .expected_revision = revision, .expected_source_sha256 = hash, .set_stinger_overlay = .{ .definition = changed_overlay } });
    try arrangementStep(&state, &actions, .{ .operation = .undo, .expected_revision = revision, .expected_source_sha256 = hash });
    try arrangementStep(&state, &actions, .{ .operation = .redo, .expected_revision = revision, .expected_source_sha256 = hash });
    var status: versioned.publication.PublicationStatus = .{};
    var failure: versioned.producer.Failure = .{};
    _ = try state.publish(io, parent, "arranged", .none, &status, &failure);
    const saved = try parent.openDir(io, "arranged", .{});
    defer saved.close(io);
    var fresh = try versioned.open(a, io, saved);
    defer fresh.deinit();
    try std.testing.expectEqualStrings(state.doc.source(), fresh.doc.source());
    try std.testing.expectEqual(actions.items.len, fresh.history_actions);
    try std.testing.expect(fresh.doc.canUndo());
    const actual = try core.producer.readFile(a, io, saved, "audio/stinger-attached-v1.wav", core.max_file_bytes);
    defer a.free(actual);
    try std.testing.expectEqualStrings(input, actual);
    try state.checkOriginal(io);
}
fn fiveProfiles() !void {
    try std.testing.expect(!core.constant_tempo_stinger_v1 and versioned.constant_tempo_stinger_v1);
    for ([_]u32{ 120, 125, 128, 144, 150 }) |bpm| {
        var tmp = try tmpDir();
        defer tmp.cleanup();
        const root = try fixture(tmp.dir, bpm);
        defer root.close(io);
        var state = try core.open(a, io, root);
        defer state.deinit();
        const input = try wav(16384, 1200);
        defer a.free(input);
        const request = requestFor(&state, input);
        const checked = try check(&state, request, input);
        try std.testing.expect(!checked.runtime_qualified and !checked.lineage.project_published and !checked.lineage.history_reset and !state.attempted);
        try std.testing.expectEqual(std.math.maxInt(u64), checked.stinger_id.value);
        const bytes = try core.json(a, request);
        defer a.free(bytes);
        var status: versioned.publication.PublicationStatus = .{};
        var failure: versioned.producer.Failure = .{};
        const receipt = try versioned.stingerAttach(&state, io, bytes, input, tmp.dir, "attached", .none, &status, &failure);
        try std.testing.expect(status.payload_published and receipt.lineage.project_published and receipt.lineage.history_reset);
        try std.testing.expect(receipt.lineage.after_project_sha256.eql(checked.lineage.after_project_sha256));
        try verifyOutput(&state, tmp.dir, "attached", input);
        try verifyArrangement(tmp.dir, input);
    }
}
fn strictRequests() !void {
    var tmp = try tmpDir();
    defer tmp.cleanup();
    const root = try fixture(tmp.dir, 128);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    const input = try wav(48000, 1200);
    defer a.free(input);
    const good = requestFor(&state, input);
    inline for (.{ "expected_project_sha256", "expected_policy_sha256", "expected_provenance_sha256", "input_sha256" }) |field| {
        var bad = good;
        @field(bad, field) = core.Hash.of("stale");
        if (check(&state, bad, input)) |_| return error.ExpectedFailure else |_| {}
    }
    var bad = good;
    bad.acknowledge_history_reset = false;
    try std.testing.expectError(error.HistoryResetAcknowledgmentRequired, check(&state, bad, input));
    bad = good;
    bad.expected_revision += 1;
    try std.testing.expectError(error.StaleRevision, check(&state, bad, input));
    bad = good;
    bad.frames -= 1;
    try std.testing.expectError(error.AttachmentFramesMismatch, check(&state, bad, input));
    bad = good;
    bad.input_bytes -= 1;
    try std.testing.expectError(error.AttachmentMediaMismatch, check(&state, bad, input));
    for ([_][]const u8{ "0000000000000000", "FFFFFFFFFFFFFFFF", "1", "10000000000000000" }) |id| {
        bad = good;
        bad.stinger_id = id;
        try std.testing.expectError(error.InvalidOverlayId, check(&state, bad, input));
    }
    for ([_]usize{ 0, 8, 36 }) |offset| {
        input[offset] |= 0x80;
        bad = requestFor(&state, input);
        try std.testing.expectError(error.UnsupportedOverlayWave, check(&state, bad, input));
        input[offset] &= 0x7f;
    }
    const tiny = try wav(1, 0);
    defer a.free(tiny);
    _ = try check(&state, requestFor(&state, tiny), tiny);
    for ([_]u32{ 0, 48001 }) |frames| {
        const invalid = try wav(frames, 0);
        defer a.free(invalid);
        if (check(&state, requestFor(&state, invalid), invalid)) |_| return error.ExpectedFailure else |_| {}
    }
    try state.checkOriginal(io);
}
fn publicationFaults() !void {
    var tmp = try tmpDir();
    defer tmp.cleanup();
    const root = try fixture(tmp.dir, 150);
    defer root.close(io);
    const input = try wav(12288, 1200);
    defer a.free(input);
    for ([_]core.Fault{ .reserve, .file_write, .file_sync, .publish }, 0..) |fault, i| {
        var state = try core.open(a, io, root);
        defer state.deinit();
        const request = try core.json(a, requestFor(&state, input));
        defer a.free(request);
        const name = try std.fmt.allocPrint(a, "fault-{d}", .{i});
        defer a.free(name);
        var status: versioned.publication.PublicationStatus = .{};
        var failure: versioned.producer.Failure = .{};
        if (versioned.stingerAttach(&state, io, request, input, tmp.dir, name, fault, &status, &failure)) |_| return error.ExpectedFailure else |_| {}
        try std.testing.expect(state.attempted and !status.payload_published);
        try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, name, .{}));
        try state.checkOriginal(io);
    }
    var state = try core.open(a, io, root);
    defer state.deinit();
    const request = try core.json(a, requestFor(&state, input));
    defer a.free(request);
    try tmp.dir.writeFile(io, .{ .sub_path = "request.json", .data = request });
    state.external_guards = &.{.{ .root = tmp.dir, .path = "request.json", .bytes = request }};
    try tmp.dir.writeFile(io, .{ .sub_path = "request.json", .data = "changed" });
    var status: versioned.publication.PublicationStatus = .{};
    var failure: versioned.producer.Failure = .{};
    try std.testing.expectError(error.ProtectedMediaRequestChanged, versioned.stingerAttach(&state, io, request, input, tmp.dir, "changed", .none, &status, &failure));
    try std.testing.expect(!status.payload_published);
}
fn historyAndCustody() !void {
    var tmp = try tmpDir();
    defer tmp.cleanup();
    var current = try fixture(tmp.dir, 128);
    defer current.close(io);
    const input = try wav(12288, 1200);
    defer a.free(input);
    for (0..8) |generation| {
        var state = try core.open(a, io, current);
        defer state.deinit();
        var actions: [8]core.Action = undefined;
        for (0..8) |i| {
            actions[i] = if (i == 7) .{ .operation = .undo, .expected_revision = state.doc.revision, .expected_source_sha256 = core.Hash.of(state.doc.source()) } else .{ .operation = .set_node_position, .expected_revision = state.doc.revision, .expected_source_sha256 = core.Hash.of(state.doc.source()), .set_node_position = .{ .state = "dawn", .x = 100 + @as(u16, @intCast(generation * 10 + i)), .y = 200 } };
            var plan = state.emptyPlan();
            plan.actions = actions[0 .. i + 1];
            const bytes = try core.json(a, plan);
            defer a.free(bytes);
            try state.apply(io, bytes);
        }
        try std.testing.expectError(error.StingerAttachRequiresCleanSavedProject, check(&state, requestFor(&state, input), input));
        const name = try std.fmt.allocPrint(a, "generation-{d}", .{generation});
        defer a.free(name);
        var status: core.publication.PublicationStatus = .{};
        var failure: core.producer.Failure = .{};
        _ = try state.publish(io, tmp.dir, name, .none, &status, &failure);
        const next = try tmp.dir.openDir(io, name, .{});
        current.close(io);
        current = next;
    }
    var state = try core.open(a, io, current);
    defer state.deinit();
    try std.testing.expect(state.journal.generations.len == 8 and state.history_actions == 64 and state.doc.canRedo());
    const request = try core.json(a, requestFor(&state, input));
    defer a.free(request);
    var status: versioned.publication.PublicationStatus = .{};
    var failure: versioned.producer.Failure = .{};
    const receipt = try versioned.stingerAttach(&state, io, request, input, tmp.dir, "after-eight", .none, &status, &failure);
    try std.testing.expect(receipt.lineage.source_generation == 8 and receipt.lineage.source_history_actions == 64);
    try verifyOutput(&state, tmp.dir, "after-eight", input);
}
fn run(init: std.process.Init) !void {
    io = init.io;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer args.deinit();
    _ = args.skip();
    const path = args.next() orelse return error.MissingOutputPath;
    if (args.next() != null or path.len < 2 or path[0] != '/') return error.InvalidArgument;
    const split = std.mem.lastIndexOfScalar(u8, path, '/').?;
    const parent = try core.openAbsoluteDirectory(io, if (split == 0) "/" else path[0..split]);
    defer parent.close(io);
    const name = path[split + 1 ..];
    try core.project.validateComponent(name);
    try parent.createDir(io, name, .default_dir);
    probe_root = try parent.openDir(io, name, .{});
    defer probe_root.close(io);
    try strictRequests();
    try publicationFaults();
    try historyAndCustody();
    try fiveProfiles();
}
pub fn main(init: std.process.Init) void {
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    a = heap.allocator();
    run(init) catch |err| {
        const leak = heap.deinit() == .leak;
        std.debug.print("initial-attach-probe.{s}: allocator_leak={}\n", .{ @errorName(err), leak });
        std.process.exit(1);
    };
    if (heap.deinit() == .leak) std.process.exit(1);
    std.Io.File.stdout().writeStreamingAll(init.io, "PASS: five BPM profiles, strict requests and WAVs, four publication faults, input custody, 64 actions/eight generations with redo, output reopen, full Stinger arrangement and mixed history/save/reopen\n") catch std.process.exit(1);
}
