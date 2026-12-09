//! Focused native author-only media replacement tests; no runtime claim.
pub const constant_tempo_stinger_author_v1 = true;
pub const constant_tempo_stinger_media_replace_v1 = true;
const std = @import("std");
const core = @import("sme-author-graph-project-v3");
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
fn fixture(parent: std.Io.Dir) !std.Io.Dir {
    try parent.createDir(io, "source", .default_dir);
    const root = try parent.openDir(io, "source", .{});
    defer root.close(io);
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    const t = try core.wire.constant_tempo.facts(120);
    var r: create.Recipe = .{ .schema = create.constant_recipe_schema, .profile = core.wire.constant_tempo.profile, .bpm = 120, .generation = 1, .project_name = "media-replacement", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = t.loop_frames, .entry_frame = 0, .exit_frame = t.bar_frames, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
    inline for ([_][]const u8{ "dawn", "pursuit", "siege", "aftermath" }, 0..) |name, i| {
        r.scenes[i] = .{ .name = name, .stems = undefined };
        inline for ([_][]const u8{ "harmony", "bass", "motif", "percussion" }, 0..) |stem, j| r.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "fixture" };
    }
    const base = try create.generateProject(a, &r);
    defer a.free(base);
    const policy = try create.generateSpec(a, &r);
    defer a.free(policy);
    const overlay = try wav(24000, 900);
    defer a.free(overlay);
    const definition = try core.json(a, .{ .schema = "bugu.sme.stinger-overlay-author/v1", .stinger_id = "0000000000000101", .source_path = "audio/stinger.wav", .audio_sha256 = core.Hash.of(overlay), .frames = 24000, .sync = "next_beat" });
    defer a.free(definition);
    const literal = try core.edge_edit.quoted(a, definition);
    defer a.free(literal);
    const text = try std.fmt.allocPrint(a, "{s}\n[[author_metadata]]\nid=\"bugu.stinger-overlay.v1\"\noptional=true\nvalue={s}\n", .{ base, literal });
    defer a.free(text);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = text });
    try root.writeFile(io, .{ .sub_path = "policy.json", .data = policy });
    try root.writeFile(io, .{ .sub_path = "audio/stinger.wav", .data = overlay });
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
    try root.writeFile(io, .{ .sub_path = "markers/overlay-copy.wav", .data = overlay });
    var initialized = try core.initialize(a, io, root, "policy.json");
    defer initialized.deinit();
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    _ = try initialized.publish(io, parent, "saved", .none, &status, &failure);
    return parent.openDir(io, "saved", .{});
}
fn requestFor(state: *core.State, input: []const u8) !core.StingerMediaRequest {
    var parsed = try core.project.parse(a, state.saved);
    defer parsed.deinit();
    const definition = for (parsed.metadata()) |entry| {
        if (std.mem.eql(u8, entry.id, core.stinger_edit.metadata_id)) break entry.value;
    } else unreachable;
    const old = (try core.stinger_edit.parse(a, &parsed)).?;
    return .{ .schema = "bugu.sme.constant-tempo-stinger-media-replace-request/v1", .expected_project_sha256 = core.Hash.of(state.saved), .expected_policy_sha256 = core.Hash.of(state.policy), .expected_provenance_sha256 = core.Hash.of(state.authority), .expected_overlay_sha256 = core.Hash.of(definition), .expected_audio_sha256 = .{ .bytes = old.audio_sha256 }, .expected_revision = state.saved_revision, .input_bytes = input.len, .input_sha256 = core.Hash.of(input), .frames = @intCast((input.len - 44) / 2), .acknowledge_history_reset = true };
}
fn check(state: *core.State, request: core.StingerMediaRequest, input: []const u8) !core.StingerMediaReceipt {
    const bytes = try core.json(a, request);
    defer a.free(bytes);
    var failure: core.producer.Failure = .{};
    return state.stingerMediaCheck(io, bytes, input, &failure);
}

fn strictRequests() !void {
    try std.testing.expect(core.stinger_media_replace_v1 and core.constant_tempo_stinger_v1);
    var tmp = try tmpDir();
    defer tmp.cleanup();
    const root = try fixture(tmp.dir);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    const input = try wav(48000, 400);
    defer a.free(input);
    const good = try requestFor(&state, input);
    inline for (.{ "expected_project_sha256", "expected_policy_sha256", "expected_provenance_sha256", "expected_overlay_sha256", "expected_audio_sha256", "input_sha256" }) |field| {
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
    try std.testing.expectError(error.ReplacementFramesMismatch, check(&state, bad, input));
    bad = good;
    bad.input_bytes -= 1;
    try std.testing.expectError(error.ReplacementMediaMismatch, check(&state, bad, input));
    bad = good;
    bad.schema = "ordinary";
    try std.testing.expectError(error.InvalidStingerMediaRequest, check(&state, bad, input));
    input[20] = 3;
    bad = try requestFor(&state, input);
    try std.testing.expectError(error.UnsupportedOverlayWave, check(&state, bad, input));
    input[20] = 1;
    const encoded = try core.json(a, good);
    defer a.free(encoded);
    const unknown = try std.fmt.allocPrint(a, "{s},\"extra\":true}}", .{encoded[0 .. encoded.len - 1]});
    defer a.free(unknown);
    var failure: core.producer.Failure = .{};
    if (state.stingerMediaCheck(io, unknown, input, &failure)) |_| return error.ExpectedFailure else |_| {}
    if (state.stingerMediaCheck(io, "{}", input, &failure)) |_| return error.ExpectedFailure else |_| {}
    var route_plan = state.emptyPlan();
    route_plan.route = &.{"dawn"};
    const route_bytes = try core.json(a, route_plan);
    defer a.free(route_bytes);
    try state.apply(io, route_bytes);
    try std.testing.expectError(error.CheckpointRouteNotAllowed, check(&state, good, input));
    const empty = try core.json(a, state.emptyPlan());
    defer a.free(empty);
    try state.apply(io, empty);
    const checked = try check(&state, good, input);
    try std.testing.expect(!checked.lineage.history_reset and !checked.lineage.project_published and !checked.runtime_qualified and !state.attempted);
    try std.testing.expectEqual(@as(u32, 48000), checked.frames);
    try state.checkOriginal(io);
    var parsed = try core.project.parse(a, state.saved);
    defer parsed.deinit();
    const updated = try core.stinger_edit.replacementCandidate(a, &parsed, good.input_sha256.bytes, good.frames, core.max_source_bytes);
    defer a.free(updated);
    var after = try core.project.parse(a, updated);
    defer after.deinit();
    try std.testing.expectEqualStrings(parsed.compilerSource(), after.compilerSource());
    var protected = (try core.stinger_edit.parse(a, &parsed)).?;
    protected.audio_sha256 = good.input_sha256.bytes;
    protected.frames = good.frames;
    try std.testing.expect(std.meta.eql(protected, (try core.stinger_edit.parse(a, &after)).?));
    const tiny = try wav(1, 0);
    defer a.free(tiny);
    _ = try check(&state, try requestFor(&state, tiny), tiny);
    for ([_]u32{ 0, 48001 }) |frames| {
        const invalid = try wav(frames, 0);
        defer a.free(invalid);
        if (check(&state, try requestFor(&state, invalid), invalid)) |_| return error.ExpectedFailure else |_| {}
    }
    const old = try core.producer.readFile(a, io, root, "audio/stinger.wav", 96044);
    defer a.free(old);
    try std.testing.expectError(error.UnchangedOverlayAudio, check(&state, try requestFor(&state, old), old));
}

fn publicationFaults() !void {
    var tmp = try tmpDir();
    defer tmp.cleanup();
    const root = try fixture(tmp.dir);
    defer root.close(io);
    const input = try wav(12288, 400);
    defer a.free(input);
    for ([_]core.Fault{ .reserve, .file_write, .file_sync, .publish }, 0..) |fault, index| {
        var state = try core.open(a, io, root);
        defer state.deinit();
        const request = try core.json(a, try requestFor(&state, input));
        defer a.free(request);
        var status: core.publication.PublicationStatus = .{};
        var failure: core.producer.Failure = .{};
        const name = try std.fmt.allocPrint(a, "fault-{d}", .{index});
        defer a.free(name);
        if (state.stingerMediaReplace(io, request, input, tmp.dir, name, fault, &status, &failure)) |_| return error.ExpectedFailure else |_| {}
        try std.testing.expect(state.attempted and !status.payload_published);
        try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, name, .{}));
        try std.testing.expectEqualStrings(state.saved, state.doc.source());
        try state.checkOriginal(io);
    }
    var state = try core.open(a, io, root);
    defer state.deinit();
    const request = try core.json(a, try requestFor(&state, input));
    defer a.free(request);
    try tmp.dir.writeFile(io, .{ .sub_path = "request.json", .data = request });
    state.external_guards = &.{.{ .root = tmp.dir, .path = "request.json", .bytes = request }};
    try tmp.dir.writeFile(io, .{ .sub_path = "request.json", .data = "changed" });
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    try std.testing.expectError(error.ProtectedMediaRequestChanged, state.stingerMediaCheck(io, request, input, &failure));
    try std.testing.expect(!state.attempted);
    try tmp.dir.writeFile(io, .{ .sub_path = "request.json", .data = request });
    try tmp.dir.writeFile(io, .{ .sub_path = "replacement.wav", .data = input });
    state.external_guards = &.{ .{ .root = tmp.dir, .path = "request.json", .bytes = request }, .{ .root = tmp.dir, .path = "replacement.wav", .bytes = input } };
    try tmp.dir.writeFile(io, .{ .sub_path = "replacement.wav", .data = "changed" });
    try std.testing.expectError(error.ProtectedMediaRequestChanged, state.stingerMediaCheck(io, request, input, &failure));
    try std.testing.expect(!state.attempted);
    try tmp.dir.writeFile(io, .{ .sub_path = "replacement.wav", .data = input });
    const receipt = try state.stingerMediaReplace(io, request, input, tmp.dir, "replaced", .none, &status, &failure);
    try std.testing.expect(receipt.lineage.history_reset and status.payload_published and !receipt.runtime_qualified);
    const fresh_root = try tmp.dir.openDir(io, "replaced", .{});
    defer fresh_root.close(io);
    var fresh = try core.open(a, io, fresh_root);
    defer fresh.deinit();
    try std.testing.expect(fresh.doc.revision == 1 and fresh.journal.generations.len == 0 and !fresh.doc.canUndo() and !fresh.doc.canRedo());
    try std.testing.expectEqualStrings(fresh.origin, fresh.saved);
    for (state.retained.files) |file| {
        const actual = try core.producer.readFile(a, io, fresh_root, file.path, core.max_file_bytes);
        defer a.free(actual);
        try std.testing.expectEqualStrings(if (std.mem.eql(u8, file.path, "audio/stinger.wav")) input else file.bytes, actual);
    }
    try state.checkOriginal(io);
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
fn historyAndCustody() !void {
    var tmp = try tmpDir();
    defer tmp.cleanup();
    const root = try fixture(tmp.dir);
    defer root.close(io);
    const input = try wav(16384, 400);
    defer a.free(input);
    // Hardlink identity is rejected even though every captured byte still agrees.
    try root.deleteFile(io, "markers/overlay-copy.wav");
    try root.hardLink("audio/stinger.wav", root, "markers/overlay-copy.wav", io, .{});
    {
        var aliased = try core.open(a, io, root);
        defer aliased.deinit();
        try std.testing.expectError(error.AliasedOverlayMedia, check(&aliased, try requestFor(&aliased, input), input));
    }
    const original = try core.producer.readFile(a, io, root, "audio/stinger.wav", 96044);
    defer a.free(original);
    try root.deleteFile(io, "markers/overlay-copy.wav");
    try root.writeFile(io, .{ .sub_path = "markers/overlay-copy.wav", .data = original });
    var current = try root.openDir(io, ".", .{});
    defer current.close(io);
    for (0..8) |generation| {
        var state = try core.open(a, io, current);
        defer state.deinit();
        if (generation == 0) {
            // Save a genuine undo/redo tail, not a synthetic journal.
            var parsed = try core.project.parse(a, state.saved);
            defer parsed.deinit();
            var definition: []const u8 = undefined;
            for (parsed.metadata()) |entry| if (std.mem.eql(u8, entry.id, core.stinger_edit.metadata_id)) {
                definition = entry.value;
            };
            const changed = try std.mem.replaceOwned(u8, a, definition, "next_beat", "next_bar");
            defer a.free(changed);
            const change: core.Action = .{ .operation = .set_stinger_overlay, .expected_revision = state.saved_revision, .expected_source_sha256 = core.Hash.of(state.saved), .set_stinger_overlay = .{ .definition = changed } };
            var plan = state.emptyPlan();
            plan.actions = &.{change};
            const plan_bytes = try core.json(a, plan);
            defer a.free(plan_bytes);
            try state.apply(io, plan_bytes);
            try std.testing.expectError(error.StingerMediaRequiresCleanSavedProject, check(&state, try requestFor(&state, input), input));
            const undo: core.Action = .{ .operation = .undo, .expected_revision = state.doc.revision, .expected_source_sha256 = core.Hash.of(state.doc.source()) };
            plan.actions = &.{ change, undo };
            const undo_bytes = try core.json(a, plan);
            defer a.free(undo_bytes);
            try state.apply(io, undo_bytes);
            try std.testing.expect(state.doc.canRedo() and !state.sourceDirty() and state.historyDirty());
            try std.testing.expectError(error.StingerMediaRequiresCleanSavedProject, check(&state, try requestFor(&state, input), input));
        }
        const name = try std.fmt.allocPrint(a, "generation-{d}", .{generation + 1});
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
    try std.testing.expect(!state.dirty() and state.doc.canRedo() and state.journal.generations.len == 8);
    const request = try core.json(a, try requestFor(&state, input));
    defer a.free(request);
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    const receipt = try state.stingerMediaReplace(io, request, input, tmp.dir, "after-generation-eight", .none, &status, &failure);
    try std.testing.expect(receipt.lineage.source_generation == 8 and receipt.lineage.source_history_actions == 2 and receipt.lineage.final_revision == 1);
    try state.checkOriginal(io);
}

fn outputSizeBound() !void {
    var tmp = try tmpDir();
    defer tmp.cleanup();
    const root = try fixture(tmp.dir);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    const input = try wav(48000, 400);
    defer a.free(input);
    const request = try requestFor(&state, input);
    // Exercise the candidate-inventory boundary directly: candidate retained
    // bytes alone exceed the 32MiB reopened-capture bound by exactly one byte.
    var retained_bytes: usize = 0;
    for (state.retained.files) |file| retained_bytes += file.bytes.len;
    const old_audio = try core.producer.readFile(a, io, root, "audio/stinger.wav", 96044);
    defer a.free(old_audio);
    const padding_bytes = core.max_capture_bytes - retained_bytes - (input.len - old_audio.len) + 1;
    const padding = try a.alloc(u8, padding_bytes);
    defer a.free(padding);
    @memset(padding, 0);
    const original = state.retained;
    const files = try a.alloc(core.File, original.files.len + 2);
    defer a.free(files);
    @memcpy(files[0..original.files.len], original.files);
    files[original.files.len] = .{ .path = "markers/pad-a", .bytes = padding[0 .. padding.len / 2] };
    files[original.files.len + 1] = .{ .path = "markers/pad-b", .bytes = padding[padding.len / 2 ..] };
    state.retained.files = files;
    defer state.retained = original;
    try std.testing.expectError(error.ResourceLimitExceeded, check(&state, request, input));
    try std.testing.expect(!state.attempted and std.mem.eql(u8, state.doc.source(), state.saved));
    try state.checkOriginal(io);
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
    try outputSizeBound();
}
pub fn main(init: std.process.Init) void {
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    a = heap.allocator();
    run(init) catch |err| {
        const leak = heap.deinit() == .leak;
        std.debug.print("media-replace-probe.{s}: allocator_leak={}\n", .{ @errorName(err), leak });
        std.process.exit(1);
    };
    if (heap.deinit() == .leak) std.process.exit(1);
    std.Io.File.stdout().writeStreamingAll(init.io, "PASS: strict requests, WAV boundaries, compile-only, four publication faults, custody, hardlinks, valid ledger, generation8 and redo history\n") catch std.process.exit(1);
}
