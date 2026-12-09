//! Focused native author-only checkpoint tests; no runtime claim.
pub const constant_tempo_stinger_author_v1 = true;
pub const constant_tempo_stinger_sidechain_author_v1 = true;
pub const constant_tempo_stinger_sidechain_attach_v1 = true;
const std = @import("std");
const core = @import("sme-author-graph-project-v3");
const source_core = @import("sme-author-attach-versioned-graph-project-v3");
const create = @import("sme-author-create-scene");
var a: std.mem.Allocator = undefined;
var io: std.Io = undefined;
var probe_root: std.Io.Dir = undefined;
var fixture_number: usize = 0;
fn expectAt(location: std.builtin.SourceLocation, condition: bool) !void {
    std.debug.print("author-probe-assert {s}:{d} result={}\n", .{ location.file, location.line, condition });
    try std.testing.expect(condition);
}

fn expectErrorAt(location: std.builtin.SourceLocation, expected: anyerror, actual: anytype) !void {
    std.debug.print("author-probe-assert {s}:{d} expect_error={s}\n", .{ location.file, location.line, @errorName(expected) });
    try std.testing.expectError(expected, actual);
}
fn expectEqualAt(location: std.builtin.SourceLocation, expected: anytype, actual: anytype) !void {
    std.debug.print("author-probe-assert {s}:{d} expect_equal\n", .{ location.file, location.line });
    try std.testing.expectEqual(expected, actual);
}
fn expectEqualStringsAt(location: std.builtin.SourceLocation, expected: []const u8, actual: []const u8) !void {
    std.debug.print("author-probe-assert {s}:{d} expect_equal_strings\n", .{ location.file, location.line });
    try std.testing.expectEqualStrings(expected, actual);
}
fn expectEqualSlicesAt(location: std.builtin.SourceLocation, comptime T: type, expected: []const T, actual: []const T) !void {
    std.debug.print("author-probe-assert {s}:{d} expect_equal_slices\n", .{ location.file, location.line });
    try std.testing.expectEqualSlices(T, expected, actual);
}
var api_serial: usize = 0;
var completed_api_compile_paths: usize = 0;
fn beginCompileApi(label: []const u8, expected_paths: usize) usize {
    api_serial += 1;
    std.debug.print("author-probe-stage begin id={d} api={s} expected_compile_paths={d} completed_compile_paths={d} planned_total=24\n", .{ api_serial, label, expected_paths, completed_api_compile_paths });
    return api_serial;
}
fn endCompileApi(id: usize, label: []const u8, paths: usize) void {
    completed_api_compile_paths += paths;
    std.debug.print("author-probe-stage complete id={d} api={s} completed_compile_paths={d} planned_total=24\n", .{ id, label, completed_api_compile_paths });
}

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
    const overlay = try wav(24000, 900);
    defer a.free(overlay);
    const overlay_definition = try core.json(a, .{ .schema = "bugu.sme.stinger-overlay-author/v1", .stinger_id = "0000000000000101", .source_path = "audio/stinger.wav", .audio_sha256 = core.Hash.of(overlay), .frames = 24000, .sync = "next_beat" });
    defer a.free(overlay_definition);
    const literal = try core.edge_edit.quoted(a, overlay_definition);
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
    var initialized = try source_core.initialize(a, io, root, "policy.json");
    defer initialized.deinit();
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    const old_role_initialize_publish_stage = beginCompileApi("old_role_initialize_publish", 1);
    _ = try initialized.publish(io, parent, "saved", .none, &status, &failure);
    endCompileApi(old_role_initialize_publish_stage, "old_role_initialize_publish", 1);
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

const definition = "{\"schema\":\"bugu.sme.fixed-sidechain-author/v1\",\"profile\":\"v3_stinger_fixed_bus_sidechain_v1\",\"music_gain_db\":0,\"sidechain_enabled\":true}";
fn requestFor(s: *source_core.State) !core.SidechainAttachRequest {
    const journal = try core.producer.readFile(a, io, s.root, core.journal_name, core.max_file_bytes);
    defer a.free(journal);
    return .{ .schema = "bugu.sme.constant-tempo-stinger-sidechain-attach-request/v1", .sidechain_definition = definition, .expected_project_sha256 = core.Hash.of(s.saved), .expected_policy_sha256 = core.Hash.of(s.policy), .expected_provenance_sha256 = core.Hash.of(s.authority), .expected_journal_sha256 = core.Hash.of(journal), .expected_revision = s.saved_revision, .expected_plan_sha256 = core.Hash.of(s.plan_bytes), .expected_current_project_sha256 = core.Hash.of(s.doc.source()), .expected_current_revision = s.doc.revision, .acknowledge_history_reset = true };
}
fn check(s: *source_core.State, request: core.SidechainAttachRequest) !core.SidechainAttachReceipt {
    const bytes = try core.json(a, request);
    defer a.free(bytes);
    var failure: core.producer.Failure = .{};
    return core.sidechainAttachCheck(s, io, bytes, &failure);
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
fn oldAppend(s: *source_core.State, action: source_core.Action) !void {
    const actions = try a.alloc(source_core.Action, s.plan.actions.len + 1);
    defer a.free(actions);
    @memcpy(actions[0..s.plan.actions.len], s.plan.actions);
    actions[actions.len - 1] = action;
    var plan = s.emptyPlan();
    plan.actions = actions;
    const bytes = try core.json(a, plan);
    defer a.free(bytes);
    try s.apply(io, bytes);
}
fn preserved(original: *source_core.State, fresh: *core.State) !void {
    try expectEqualAt(@src(), original.retained.files.len, fresh.retained.files.len);
    var wav_count: usize = 0;
    for (original.retained.files, fresh.retained.files) |old_file, new_file| {
        try expectEqualStringsAt(@src(), old_file.path, new_file.path);
        try expectEqualSlicesAt(@src(), u8, old_file.bytes, new_file.bytes);
        if (std.mem.endsWith(u8, old_file.path, ".wav")) wav_count += 1;
    }
    try expectEqualAt(@src(), @as(usize, 17), wav_count);
    try original.checkOriginal(io);
}
fn positive(bpm: u32, generations: usize) !void {
    var tmp = try tmpDir();
    defer tmp.cleanup();
    const saved = try fixture(tmp.dir, bpm);
    defer saved.close(io);
    var original = try source_core.open(a, io, saved);
    defer original.deinit();
    const req = try requestFor(&original);
    const newcopy_check_stage = beginCompileApi("newcopy_check", 2);
    const expected = try check(&original, req);
    endCompileApi(newcopy_check_stage, "newcopy_check", 2);
    try expectAt(@src(), !expected.lineage.project_published and !expected.lineage.history_reset and !original.attempted);
    const request = try core.json(a, req);
    defer a.free(request);
    var status: core.publication.PublicationStatus = .{};
    var failure: core.producer.Failure = .{};
    const newcopy_publish_stage = beginCompileApi("newcopy_publish", 2);
    const receipt = try core.sidechainAttach(&original, io, request, tmp.dir, "fresh", .none, &status, &failure);
    endCompileApi(newcopy_publish_stage, "newcopy_publish", 2);
    try expectAt(@src(), receipt.lineage.project_published and receipt.lineage.history_reset and !receipt.runtime_qualified);
    try expectAt(@src(), expected.lineage.after_project_sha256.eql(receipt.lineage.after_project_sha256));
    try expectEqualStringsAt(@src(), definition, receipt.sidechain_definition);
    try expectAt(@src(), receipt.sidechain_sha256.eql(core.Hash.of(definition)) and receipt.request_sha256.eql(core.Hash.of(request)));
    var root = try tmp.dir.openDir(io, "fresh", .{});
    defer root.close(io);
    try expectErrorAt(@src(), error.UnsupportedConstantTempoSidechainOperation, core.initialize(a, io, root, "policy.json"));
    var current = try core.open(a, io, root);
    defer current.deinit();
    try expectAt(@src(), current.doc.revision == 1 and current.journal.generations.len == 0 and !current.doc.canUndo() and !current.doc.canRedo());
    try expectAt(@src(), std.mem.startsWith(u8, current.saved, original.saved));
    try preserved(&original, &current);
    if (source_core.open(a, io, root)) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.OldRoleAcceptedComposition;
    } else |_| {}
    var snap: [core.max_output_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&snap);
    try core.writeSnapshot(&current, &out);
    try tmp.dir.writeFile(io, .{ .sub_path = "snapshot-before-edit.json", .data = out.buffered() });
    std.debug.print("author-probe-snapshot fixture={d} file=snapshot-before-edit.json bytes={d}\n", .{ fixture_number - 1, out.buffered().len });
    try expectAt(@src(), std.mem.indexOf(u8, out.buffered(), "constant_tempo_stinger_sidechain_edit") != null);
    for ([_][]const u8{ "\"constant_tempo_stinger_edit\"", "\"constant_tempo_stinger_arrangement\"", "\"layer_gain_edit\"", "\"layer_membership_edit\"", "\"initial_state_edit\"", "\"layer_sound_swap\"", "\"constant_tempo_checkpoint\"", "\"constant_tempo_media_update\"" }) |forbidden| {
        std.debug.print("author-probe-capability key={s} must_be_absent=true\n", .{forbidden});
        try expectAt(@src(), std.mem.indexOf(u8, out.buffered(), forbidden) == null);
    }
    const before = core.Hash.of(current.doc.source());
    try expectErrorAt(@src(), error.UnsupportedConstantTempoSidechainOperation, append(&current, .{ .operation = .set_layer_gain, .expected_revision = current.doc.revision, .expected_source_sha256 = before, .set_layer_gain = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-0-harmony", .expected_gain_db = 0, .gain_db = -6 } }));
    try expectAt(@src(), before.eql(core.Hash.of(current.doc.source())) and current.plan.actions.len == 0);
    const changed = try std.mem.replaceOwned(u8, a, definition, "\"music_gain_db\":0,\"sidechain_enabled\":true", "\"music_gain_db\":-6,\"sidechain_enabled\":false");
    defer a.free(changed);
    for (0..generations) |generation| {
        if (generation == 0) {
            try append(&current, .{ .operation = .set_node_position, .expected_revision = current.doc.revision, .expected_source_sha256 = core.Hash.of(current.doc.source()), .set_node_position = .{ .state = "dawn", .x = 100, .y = 200 } });
            try append(&current, .{ .operation = .set_fixed_sidechain, .expected_revision = current.doc.revision, .expected_source_sha256 = core.Hash.of(current.doc.source()), .set_fixed_sidechain = .{ .definition = changed } });
            for ([_]core.Operation{ .undo, .redo }) |op| try append(&current, .{ .operation = op, .expected_revision = current.doc.revision, .expected_source_sha256 = core.Hash.of(current.doc.source()) });
        } else try append(&current, .{ .operation = .set_fixed_sidechain, .expected_revision = current.doc.revision, .expected_source_sha256 = core.Hash.of(current.doc.source()), .set_fixed_sidechain = .{ .definition = if (generation % 2 == 0) changed else definition } });
        const name = try std.fmt.allocPrint(a, "save-{d}", .{generation});
        defer a.free(name);
        status = .{};
        const new_role_save_stage = beginCompileApi("new_role_save", 1);
        const saved_receipt = try current.publish(io, tmp.dir, name, .none, &status, &failure);
        endCompileApi(new_role_save_stage, "new_role_save", 1);
        try expectAt(@src(), saved_receipt.compile_validation.? == .constant_tempo_stinger_sidechain_inner and saved_receipt.generation == generation + 1);
        const next_root = try tmp.dir.openDir(io, name, .{});
        const next = core.open(a, io, next_root) catch |err| {
            next_root.close(io);
            return err;
        };
        current.deinit();
        root.close(io);
        root = next_root;
        current = next;
        try preserved(&original, &current);
    }
    try expectErrorAt(@src(), error.CheckpointCompositionNotSupported, current.checkpoint(io, tmp.dir, "forbidden-checkpoint", .none, &status, &failure));
    try expectErrorAt(@src(), error.SidechainRequiresExplicitBundle, current.publishBundle(io, tmp.dir, "forbidden-bundle", .none, &status, &failure));
    try expectErrorAt(@src(), error.UnsupportedStingerMediaReplacement, current.stingerMediaCheck(io, "{}", "", &failure));
    if (generations == 8) try expectErrorAt(@src(), error.ResourceLimitExceeded, current.publish(io, tmp.dir, "ninth", .none, &status, &failure));
}
fn negative() !void {
    var tmp = try tmpDir();
    defer tmp.cleanup();
    const saved = try fixture(tmp.dir, 128);
    defer saved.close(io);
    var original = try source_core.open(a, io, saved);
    defer original.deinit();
    const good = try requestFor(&original);
    inline for (.{ "expected_project_sha256", "expected_policy_sha256", "expected_provenance_sha256", "expected_journal_sha256", "expected_plan_sha256", "expected_current_project_sha256" }) |field| {
        var bad = good;
        @field(bad, field) = core.Hash.of("stale");
        if (check(&original, bad)) |_| return error.AcceptedStaleRequest else |_| {}
    }
    var bad = good;
    bad.acknowledge_history_reset = false;
    try expectErrorAt(@src(), error.HistoryResetAcknowledgmentRequired, check(&original, bad));
    const request = try core.json(a, good);
    defer a.free(request);
    const unknown = try std.fmt.allocPrint(a, "{{\"unknown\":1,{s}", .{request[1..]});
    defer a.free(unknown);
    if (core.parseSidechainAttachRequest(a, unknown)) |v| {
        v.deinit();
        return error.AcceptedUnknownField;
    } else |_| {}
    var failure: core.producer.Failure = .{};
    var status: core.publication.PublicationStatus = .{};
    var plan = original.emptyPlan();
    plan.route = &.{ "dawn", "pursuit", "siege", "aftermath", "dawn" };
    const route = try core.json(a, plan);
    defer a.free(route);
    try original.apply(io, route);
    try expectErrorAt(@src(), error.CheckpointRouteNotAllowed, core.sidechainAttachCheck(&original, io, request, &failure));
    const empty = try core.json(a, original.emptyPlan());
    defer a.free(empty);
    try original.apply(io, empty);
    try oldAppend(&original, .{ .operation = .set_node_position, .expected_revision = original.doc.revision, .expected_source_sha256 = source_core.Hash.of(original.doc.source()), .set_node_position = .{ .state = "dawn", .x = 10, .y = 20 } });
    try oldAppend(&original, .{ .operation = .undo, .expected_revision = original.doc.revision, .expected_source_sha256 = source_core.Hash.of(original.doc.source()) });
    try expectAt(@src(), !original.sourceDirty() and original.plan.actions.len == 2);
    try expectErrorAt(@src(), error.SidechainAttachRequiresCleanSavedProject, core.sidechainAttachCheck(&original, io, request, &failure));
    try original.apply(io, empty);
    // Each fresh read is independent; faulting attempts are not retried as successes.
    for ([_]core.Fault{ .reserve, .publish }, 0..) |fault, i| {
        var state = try source_core.open(a, io, saved);
        defer state.deinit();
        const name = try std.fmt.allocPrint(a, "fault-{d}", .{i});
        defer a.free(name);
        status = .{};
        const fault_stage = beginCompileApi(@tagName(fault), 2);
        try expectErrorAt(@src(), error.InjectedPublicationFailure, core.sidechainAttach(&state, io, request, tmp.dir, name, fault, &status, &failure));
        endCompileApi(fault_stage, @tagName(fault), 2);
        try expectAt(@src(), !status.payload_published);
        try expectErrorAt(@src(), error.FileNotFound, tmp.dir.openDir(io, name, .{}));
        try state.checkOriginal(io);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "request.json", .data = request });
    var guards = [_]source_core.PlanGuard{.{ .root = tmp.dir, .path = "request.json", .bytes = request }};
    original.external_guards = &guards;
    try tmp.dir.writeFile(io, .{ .sub_path = "request.json", .data = "changed" });
    try expectErrorAt(@src(), error.ProtectedMediaRequestChanged, core.sidechainAttachCheck(&original, io, request, &failure));
    original.external_guards = &.{};
    try original.checkOriginal(io);
    try saved.writeFile(io, .{ .sub_path = "markers/keep.txt", .data = "tampered original" });
    status = .{};
    try expectErrorAt(@src(), error.ProtectedInputChanged, core.sidechainAttach(&original, io, request, tmp.dir, "tampered-output", .none, &status, &failure));
    try expectAt(@src(), !status.payload_published);
    try expectErrorAt(@src(), error.FileNotFound, tmp.dir.openDir(io, "tampered-output", .{}));
    try saved.writeFile(io, .{ .sub_path = "markers/keep.txt", .data = "preserved marker" });
    try original.checkOriginal(io);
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
    try positive(128, 8);
    try positive(150, 1);
    try negative();
    try expectEqualAt(@src(), @as(usize, 24), completed_api_compile_paths);
}
pub fn main(init: std.process.Init) void {
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    a = heap.allocator();
    run(init) catch |err| {
        std.debug.print("author-probe-stage stopped completed_compile_paths={d} planned_total=24; unfinished API is not counted\n", .{completed_api_compile_paths});
        const leak = heap.deinit() == .leak;
        std.debug.print("stinger-sidechain-author-probe.{s}: allocator_leak={}\n", .{ @errorName(err), leak });
        std.process.exit(1);
    };
    if (heap.deinit() == .leak) std.process.exit(1);
    std.Io.File.stdout().writeStreamingAll(init.io, "PASS: bounded sidechain author attach/edit/save/reopen, retained media, stale/undone/route/fault/custody, real eight-generation limit. No runtime execution.\n") catch std.process.exit(1);
}
