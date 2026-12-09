//! Focused native author-only checkpoint tests; no runtime claim.
pub const constant_tempo_stinger_author_v1 = true;
pub const constant_tempo_stinger_checkpoint_v1 = true;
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
fn requestFor(s: *core.State) !core.StingerCheckpointRequest {
    const journal = try core.producer.readFile(a, io, s.root, core.journal_name, core.max_file_bytes);
    defer a.free(journal);
    return .{ .schema = "bugu.sme.constant-tempo-stinger-checkpoint-request/v1", .expected_project_sha256 = core.Hash.of(s.saved), .expected_policy_sha256 = core.Hash.of(s.policy), .expected_provenance_sha256 = core.Hash.of(s.authority), .expected_journal_sha256 = core.Hash.of(journal), .expected_revision = s.saved_revision, .expected_plan_sha256 = core.Hash.of(s.plan_bytes), .expected_current_project_sha256 = core.Hash.of(s.doc.source()), .expected_current_revision = s.doc.revision, .acknowledge_history_reset = true };
}
fn check(s: *core.State, request: core.StingerCheckpointRequest) !core.StingerCheckpointReceipt {
    const bytes = try core.json(a, request);
    defer a.free(bytes);
    var failure: core.producer.Failure = .{};
    return s.stingerCheckpointCheck(io, bytes, &failure);
}
fn append(s: *core.State, action: core.Action) !void {
    const actions = try a.alloc(core.Action, s.plan.actions.len + 1);
    defer a.free(actions);
    @memcpy(actions[0..s.plan.actions.len], s.plan.actions);
    actions[actions.len - 1] = action;
    var plan = s.emptyPlan();
    plan.actions = actions;
    const bytes = try core.json(a, plan);
    defer a.free(bytes);
    try s.apply(io, bytes);
}
fn sync(s: *core.State) !void {
    var parsed = try core.project.parse(a, s.doc.source());
    defer parsed.deinit();
    const definition = for (parsed.metadata()) |m| {
        if (std.mem.eql(u8, m.id, core.stinger_edit.metadata_id)) break m.value;
    } else return error.MissingOverlayMetadata;
    const beat = std.mem.indexOf(u8, definition, "next_beat") != null;
    const changed = try std.mem.replaceOwned(u8, a, definition, if (beat) "next_beat" else "next_bar", if (beat) "next_bar" else "next_beat");
    defer a.free(changed);
    try append(s, .{ .operation = .set_stinger_overlay, .expected_revision = s.doc.revision, .expected_source_sha256 = core.Hash.of(s.doc.source()), .set_stinger_overlay = .{ .definition = changed } });
}
fn historyAction(s: *core.State, op: core.Operation) !void {
    try append(s, .{ .operation = op, .expected_revision = s.doc.revision, .expected_source_sha256 = core.Hash.of(s.doc.source()) });
}
fn publishCheckpoint(s: *core.State, parent: std.Io.Dir, name: []const u8) !core.StingerCheckpointReceipt {
    const bytes = try core.json(a, try requestFor(s));
    defer a.free(bytes);
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    return s.stingerCheckpoint(io, bytes, parent, name, .none, &status, &failure);
}
fn proveFresh(s: *core.State, parent: std.Io.Dir, name: []const u8, predicted: core.StingerCheckpointReceipt) !void {
    const receipt = try publishCheckpoint(s, parent, name);
    try std.testing.expect(receipt.lineage.history_reset and receipt.lineage.project_published and !receipt.runtime_qualified);
    try std.testing.expect(receipt.lineage.after_project_sha256.eql(predicted.lineage.after_project_sha256));
    try std.testing.expect(receipt.lineage.after_provenance_sha256.eql(predicted.lineage.after_provenance_sha256));
    try std.testing.expect(receipt.lineage.after_journal_sha256.eql(predicted.lineage.after_journal_sha256));
    const root = try parent.openDir(io, name, .{});
    defer root.close(io);
    var fresh = try core.open(a, io, root);
    defer fresh.deinit();
    try std.testing.expect(fresh.doc.revision == 1 and fresh.journal.generations.len == 0 and fresh.history_actions == 0 and !fresh.doc.canUndo() and !fresh.doc.canRedo());
    try std.testing.expectEqualStrings(s.doc.source(), fresh.saved);
    try std.testing.expectEqualStrings(fresh.saved, fresh.origin);
    try std.testing.expectEqual(s.retained.files.len, fresh.retained.files.len);
    var wav_count: usize = 0;
    for (s.retained.files) |f| {
        const actual = try core.producer.readFile(a, io, root, f.path, core.max_file_bytes);
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, f.bytes, actual);
        if (std.mem.endsWith(u8, f.path, ".wav")) wav_count += 1;
    }
    // 16 scene WAVs + Stinger + deliberately retained duplicate WAV marker.
    try std.testing.expectEqual(@as(usize, 18), wav_count);
    try s.checkOriginal(io);
    try sync(&fresh);
    try std.testing.expect(fresh.doc.canUndo() and fresh.sourceDirty());
}
fn dirtyAndUndone() !void {
    var tmp = try tmpDir();
    defer tmp.cleanup();
    const root = try fixture(tmp.dir);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    try sync(&state);
    try historyAction(&state, .undo);
    try std.testing.expect(!state.sourceDirty() and state.doc.canRedo() and state.plan.actions.len == 2);
    const undone = try check(&state, try requestFor(&state));
    try std.testing.expect(undone.lineage.plan_actions == 2 and undone.lineage.current_project_sha256.eql(core.Hash.of(state.saved)) and !undone.lineage.history_reset);
    try historyAction(&state, .redo);
    try append(&state, .{ .operation = .set_layer_gain, .expected_revision = state.doc.revision, .expected_source_sha256 = core.Hash.of(state.doc.source()), .set_layer_gain = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-0-harmony", .expected_gain_db = 0, .gain_db = -6 } });
    try std.testing.expect(state.plan.actions.len == 4 and state.sourceDirty());
    const predicted = try check(&state, try requestFor(&state));
    try std.testing.expect(!state.attempted and !predicted.runtime_qualified and !predicted.lineage.project_published);
    var ps: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    try std.testing.expectError(error.CheckpointCompositionNotSupported, state.checkpoint(io, tmp.dir, "old-checkpoint", .none, &ps, &failure));
    try std.testing.expectError(error.UnsupportedStingerMediaReplacement, state.stingerMediaCheck(io, "{}", "", &failure));
    try proveFresh(&state, tmp.dir, "fresh", predicted);
}
fn strictRequests() !void {
    var tmp = try tmpDir();
    defer tmp.cleanup();
    const root = try fixture(tmp.dir);
    defer root.close(io);
    var state = try core.open(a, io, root);
    defer state.deinit();
    try sync(&state);
    const good = try requestFor(&state);
    inline for (.{ "expected_project_sha256", "expected_policy_sha256", "expected_provenance_sha256", "expected_journal_sha256", "expected_plan_sha256", "expected_current_project_sha256" }) |field| {
        var bad = good;
        @field(bad, field) = core.Hash.of("stale");
        const expected = if (std.mem.eql(u8, field, "expected_policy_sha256")) error.StaleGraphPolicy else if (std.mem.eql(u8, field, "expected_provenance_sha256")) error.StaleGraphAuthority else if (std.mem.eql(u8, field, "expected_journal_sha256")) error.StaleProjectHistory else if (std.mem.eql(u8, field, "expected_plan_sha256")) error.StaleCheckpointPlan else error.StaleGraphSource;
        try std.testing.expectError(expected, check(&state, bad));
    }
    inline for (.{ "expected_revision", "expected_current_revision" }) |field| {
        var bad = good;
        @field(bad, field) += 1;
        try std.testing.expectError(error.StaleRevision, check(&state, bad));
    }
    var bad = good;
    bad.acknowledge_history_reset = false;
    try std.testing.expectError(error.HistoryResetAcknowledgmentRequired, check(&state, bad));
    bad = good;
    bad.schema = "wrong";
    try std.testing.expectError(error.InvalidStingerCheckpointRequest, check(&state, bad));
    const bytes = try core.json(a, good);
    defer a.free(bytes);
    const unknown = try std.fmt.allocPrint(a, "{{\"unknown\":1,{s}", .{bytes[1..]});
    defer a.free(unknown);
    const duplicate = try std.fmt.allocPrint(a, "{{\"schema\":\"x\",{s}", .{bytes[1..]});
    defer a.free(duplicate);
    const numeric_string = try std.mem.replaceOwned(u8, a, bytes, "\"expected_revision\":1", "\"expected_revision\":\"1\"");
    defer a.free(numeric_string);
    const bool_number = try std.mem.replaceOwned(u8, a, bytes, "\"acknowledge_history_reset\":true", "\"acknowledge_history_reset\":1");
    defer a.free(bool_number);
    for ([_][]const u8{ unknown, duplicate, numeric_string, bool_number }) |invalid| {
        if (core.parseStingerCheckpointRequest(a, invalid)) |parsed| {
            parsed.deinit();
            return error.ExpectedRefusal;
        } else |_| {}
    }
    const oversized = try a.alloc(u8, 8193);
    defer a.free(oversized);
    @memset(oversized, ' ');
    try std.testing.expectError(error.ResourceLimitExceeded, core.parseStingerCheckpointRequest(a, oversized));
    // Explicit route rejection; use the real plan apply path, no action removal.
    var plan = state.emptyPlan();
    plan.route = &.{ "dawn", "pursuit", "siege", "aftermath", "dawn" };
    const route = try core.json(a, plan);
    defer a.free(route);
    try state.apply(io, route);
    try std.testing.expectError(error.CheckpointRouteNotAllowed, check(&state, try requestFor(&state)));
}
fn savedHistory() !void {
    var tmp = try tmpDir();
    defer tmp.cleanup();
    const root = try fixture(tmp.dir);
    defer root.close(io);
    var current = try root.openDir(io, ".", .{});
    defer current.close(io);
    for (0..8) |g| {
        var state = try core.open(a, io, current);
        defer state.deinit();
        // Eight genuine actions in each real published generation, 64 total.
        for (0..8) |_| try sync(&state);
        const name = try std.fmt.allocPrint(a, "saved-{d}", .{g + 1});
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
    try std.testing.expect(state.journal.generations.len == 8 and state.history_actions == 64);
    try std.testing.expectError(error.ResourceLimitExceeded, sync(&state));
    try std.testing.expect(state.plan.actions.len == 0);
    const predicted = try check(&state, try requestFor(&state));
    try proveFresh(&state, tmp.dir, "after64", predicted);
    // Independent generation limit witness with room for a legal pending action.
    var other = try tmpDir();
    defer other.cleanup();
    const other_root = try fixture(other.dir);
    defer other_root.close(io);
    var cursor = try other_root.openDir(io, ".", .{});
    defer cursor.close(io);
    for (0..8) |g| {
        var s = try core.open(a, io, cursor);
        defer s.deinit();
        const name = try std.fmt.allocPrint(a, "generation-{d}", .{g + 1});
        defer a.free(name);
        var status: core.publication.PublicationStatus = .{};
        var failure: core.producer.Failure = .{};
        _ = try s.publish(io, other.dir, name, .none, &status, &failure);
        const next = try other.dir.openDir(io, name, .{});
        cursor.close(io);
        cursor = next;
    }
    var s = try core.open(a, io, cursor);
    defer s.deinit();
    try sync(&s);
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    try std.testing.expectError(error.ResourceLimitExceeded, s.publish(io, other.dir, "old-save-nine", .none, &status, &failure));
    try proveFresh(&s, other.dir, "after-eight", try check(&s, try requestFor(&s)));
}
fn faultsAndCustody() !void {
    var tmp = try tmpDir();
    defer tmp.cleanup();
    const root = try fixture(tmp.dir);
    defer root.close(io);
    for ([_]core.Fault{ .reserve, .file_write, .file_sync, .publish }, 0..) |fault, i| {
        var s = try core.open(a, io, root);
        defer s.deinit();
        try sync(&s);
        const bytes = try core.json(a, try requestFor(&s));
        defer a.free(bytes);
        const name = try std.fmt.allocPrint(a, "fault-{d}", .{i});
        defer a.free(name);
        var status: core.publication.PublicationStatus = .{};
        var failure: core.producer.Failure = .{};
        if (s.stingerCheckpoint(io, bytes, tmp.dir, name, fault, &status, &failure)) |_| return error.ExpectedRefusal else |_| {}
        try std.testing.expect(!status.payload_published);
        try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, name, .{}));
        try s.checkOriginal(io);
    }
    var s = try core.open(a, io, root);
    defer s.deinit();
    try sync(&s);
    const bytes = try core.json(a, try requestFor(&s));
    defer a.free(bytes);
    const raw = try std.fmt.allocPrint(a, " \n{s}\n ", .{bytes});
    defer a.free(raw);
    var failure: core.producer.Failure = .{};
    const prediction = try s.stingerCheckpointCheck(io, raw, &failure);
    try std.testing.expect(prediction.request_sha256.eql(core.Hash.of(raw)) and !prediction.request_sha256.eql(core.Hash.of(bytes)));
    try tmp.dir.writeFile(io, .{ .sub_path = "request.json", .data = raw });
    const guards = [_]core.PlanGuard{.{ .root = tmp.dir, .path = "request.json", .bytes = raw }};
    s.external_guards = &guards;
    try tmp.dir.writeFile(io, .{ .sub_path = "request.json", .data = bytes });
    try std.testing.expectError(error.ProtectedMediaRequestChanged, s.stingerCheckpointCheck(io, raw, &failure));
    try tmp.dir.writeFile(io, .{ .sub_path = "request.json", .data = raw });
    try tmp.dir.writeFile(io, .{ .sub_path = "plan.json", .data = s.plan_bytes });
    s.plan_guard = .{ .root = tmp.dir, .path = "plan.json", .bytes = s.plan_bytes };
    try tmp.dir.writeFile(io, .{ .sub_path = "plan.json", .data = "{}" });
    try std.testing.expectError(error.ProtectedPlanChanged, s.stingerCheckpointCheck(io, raw, &failure));
    try tmp.dir.writeFile(io, .{ .sub_path = "plan.json", .data = s.plan_bytes });
    var status: core.publication.PublicationStatus = .{};
    try std.testing.expectError(error.OutputInsideProject, s.stingerCheckpoint(io, raw, root, "inside", .none, &status, &failure));
    try tmp.dir.createDir(io, "existing", .default_dir);
    if (s.stingerCheckpoint(io, raw, tmp.dir, "existing", .none, &status, &failure)) |_| return error.ExpectedRefusal else |_| {}
    try std.testing.expect(!status.payload_published);
    try s.checkOriginal(io);
    // A separate state because publication attempts are single-use.
    var final = try core.open(a, io, root);
    defer final.deinit();
    try sync(&final);
    status = .{};
    const receipt = try final.stingerCheckpoint(io, raw, tmp.dir, "raw-request", .none, &status, &failure);
    try std.testing.expect(receipt.request_sha256.eql(core.Hash.of(raw)) and receipt.lineage.after_project_sha256.eql(prediction.lineage.after_project_sha256) and receipt.lineage.after_provenance_sha256.eql(prediction.lineage.after_provenance_sha256) and receipt.lineage.after_journal_sha256.eql(prediction.lineage.after_journal_sha256));
}
fn inventoryLimitComponent() !void {
    var tmp = try tmpDir();
    defer tmp.cleanup();
    const root = try fixture(tmp.dir);
    defer root.close(io);
    var s = try core.open(a, io, root);
    defer s.deinit();
    const request = try core.json(a, try requestFor(&s));
    defer a.free(request);
    var retained_bytes: usize = 0;
    for (s.retained.files) |f| retained_bytes += f.bytes.len;
    const padding = try a.alloc(u8, core.max_capture_bytes - retained_bytes + 1);
    defer a.free(padding);
    @memset(padding, 0);
    const old = s.retained;
    const files = try a.alloc(core.File, old.files.len + 2);
    defer a.free(files);
    @memcpy(files[0..old.files.len], old.files);
    files[old.files.len] = .{ .path = "markers/pad-a", .bytes = padding[0 .. padding.len / 2] };
    files[old.files.len + 1] = .{ .path = "markers/pad-b", .bytes = padding[padding.len / 2 ..] };
    s.retained.files = files;
    defer s.retained = old;
    var failure: core.producer.Failure = .{};
    var status: core.publication.PublicationStatus = .{};
    // Injected inventory component boundary, not authenticated large filesystem.
    try std.testing.expectError(error.ResourceLimitExceeded, s.stingerCheckpointCheck(io, request, &failure));
    try std.testing.expectError(error.ResourceLimitExceeded, s.stingerCheckpoint(io, request, tmp.dir, "too-large", .none, &status, &failure));
    try std.testing.expect(!s.attempted and !status.payload_published);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, "too-large", .{}));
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
    try dirtyAndUndone();
    try strictRequests();
    try savedHistory();
    try faultsAndCustody();
    try inventoryLimitComponent();
}
pub fn main(init: std.process.Init) void {
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    a = heap.allocator();
    run(init) catch |err| {
        const leak = heap.deinit() == .leak;
        std.debug.print("stinger-checkpoint-probe.{s}: allocator_leak={}\n", .{ @errorName(err), leak });
        std.process.exit(1);
    };
    if (heap.deinit() == .leak) std.process.exit(1);
    std.Io.File.stdout().writeStreamingAll(init.io, "PASS: checkpoint author-only dirty/undone plans, strict requests, real eight generations/64 actions, publication faults/custody, injected inventory bound. NOT COVERED: authentic ordinary/no-overlay/sidechain/fixed-meter/cue reader profiles; no runtime claim.\n") catch std.process.exit(1);
}
