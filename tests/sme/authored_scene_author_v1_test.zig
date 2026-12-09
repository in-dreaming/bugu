//! Full V3 authored role transaction over fresh synthetic source and media.
pub const authored_scene_author_v1 = true;

const std = @import("std");
const audio = @import("bugu_audio");
const core = @import("sme-author-graph-project-v3");
const creator = @import("sme-author-create-scene");
const project = core.project;
const testing = std.testing;
const io = testing.io;
const policy = "{\"schema\":\"bugu.sme.authored-scene-policy/v1\",\"max_regions\":8,\"max_source_frames\":384000}";
const sidechain = "{\"schema\":\"bugu.sme.fixed-sidechain-author/v1\",\"profile\":\"v3_stinger_fixed_bus_sidechain_v1\",\"music_gain_db\":-3,\"sidechain_enabled\":true}";
const frames = 268800;

fn fixture(a: std.mem.Allocator, root: std.Io.Dir, phase: *[]const u8) ![]const u8 {
    var recipe: creator.Recipe = .{ .schema = creator.constant_recipe_schema, .profile = "bounded-directed-constant-tempo/v1", .bpm = 120, .generation = 1, .project_name = "authored-custody", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
    inline for ([_][]const u8{ "dawn", "pursuit", "siege", "aftermath" }, 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for ([_][]const u8{ "harmony", "bass", "motif", "percussion" }, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("audio/{d}-{d}.wav", .{ i, j }), .license = "synthetic test" };
    }
    phase.* = "fixture.01.creator.generateProject";
    var text = try creator.generateProject(a, &recipe);
    phase.* = "fixture.02.std.mem.replaceOwned";
    text = try std.mem.replaceOwned(u8, a, text, "loop_end=384000", "loop_end=268800");
    phase.* = "fixture.03.std.mem.replaceOwned";
    text = try std.mem.replaceOwned(u8, a, text, "loop_end_tick=15360", "loop_end_tick=11520");
    phase.* = "fixture.04.std.mem.replaceOwned";
    text = try std.mem.replaceOwned(u8, a, text, "spans={first=0,count=1}", "spans={first=0,count=3}");
    phase.* = "fixture.05.std.mem.replaceOwned";
    text = try std.mem.replaceOwned(u8, a, text, "tick=3840\n", "tick=9600\n");
    const first = std.mem.indexOf(u8, text, "[[tempo_spans]]").?;
    const after = std.mem.indexOf(u8, text[first..], "[[sounds]]").? + first;
    phase.* = "fixture.06.std.fmt.allocPrint";
    text = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ text[0..first], "[[tempo_spans]]\nid=\"authored-a\"\nstart_tick=0\nend_tick=3840\nstart_milli_bpm=120000\nend_milli_bpm=120000\n[[tempo_spans]]\nid=\"authored-b\"\nstart_tick=3840\nend_tick=7680\nstart_milli_bpm=150000\nend_milli_bpm=150000\n[[tempo_spans]]\nid=\"authored-c\"\nstart_tick=7680\nend_tick=11520\nstart_milli_bpm=120000\nend_milli_bpm=120000\n\n", text[after..] });
    const rule_start = std.mem.indexOf(u8, text, "[[transitions]]\nid=\"edge-1-pursuit\"").?;
    const rule_end = std.mem.indexOf(u8, text[rule_start + 1 ..], "[[transitions]]").? + rule_start + 1;
    phase.* = "fixture.07.std.mem.replaceOwned";
    var rule = try std.mem.replaceOwned(u8, a, text[rule_start..rule_end], "to=\"siege\"", "to=\"dawn\"");
    phase.* = "fixture.08.std.mem.replaceOwned";
    rule = try std.mem.replaceOwned(u8, a, rule, "selector-2-siege", "selector-0-dawn");
    phase.* = "fixture.09.std.mem.replaceOwned";
    rule = try std.mem.replaceOwned(u8, a, rule, "entry-2-siege", "entry-0-dawn");
    phase.* = "fixture.10.std.fmt.allocPrint";
    text = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ text[0..rule_start], rule, text[rule_end..] });
    const path_start = std.mem.indexOf(u8, text, "[[transition_paths]]\nid=\"path-1-pursuit\"").?;
    const path_end = std.mem.indexOf(u8, text[path_start + 1 ..], "[[transition_paths]]").? + path_start + 1;
    phase.* = "fixture.11.std.mem.replaceOwned";
    const path = try std.mem.replaceOwned(u8, a, text[path_start..path_end], "entry-2-siege", "entry-0-dawn");
    phase.* = "fixture.12.std.fmt.allocPrint";
    text = try std.fmt.allocPrint(a, "{s}{s}{s}\n{s}", .{ text[0..path_start], path, text[path_end..], "[[transitions]]\nid=\"edge-extra\"\nauthored_order=4\nfrom=\"dawn\"\nto=\"siege\"\nselector=\"selector-2-siege\"\nsource_exit=\"exit-0-dawn\"\ntarget_entry=\"entry-2-siege\"\nsync=\"authored_exit_cue\"\ncompatibility=24\nfade_ticks=240\noverlap_frames=6000\npaths={first=4,count=1}\n[[transition_paths]]\nid=\"path-extra\"\ntransition=\"edge-extra\"\nsource_exit=\"exit-0-dawn\"\ntarget_entry=\"entry-2-siege\"\nhandoff=\"continuous\"\n" });
    phase.* = "fixture.13.project.parse";
    var stale = try project.parse(a, text);
    defer stale.deinit();
    const platform = stale.sourceAST().tables.platforms[0];
    const old_hex = std.fmt.bytesToHex(platform.profile_hash, .lower);
    const new_hex = std.fmt.bytesToHex(audio.runtime.virtual_voice.platformHash(platform), .lower);
    phase.* = "fixture.14.testing.expectEqual";
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, &old_hex));
    phase.* = "fixture.15.std.mem.replaceOwned";
    text = try std.mem.replaceOwned(u8, a, text, &old_hex, &new_hex);
    phase.* = "fixture.16.wav";
    const scene = try wav(a, frames, 900);
    phase.* = "fixture.17.wav";
    const overlay = try wav(a, 48000, 9000);
    phase.* = "fixture.18.core.json";
    const overlay_def = try core.json(a, .{ .schema = "bugu.sme.stinger-overlay-author/v1", .stinger_id = "0000000000000101", .source_path = "audio/stinger.wav", .audio_sha256 = core.Hash.of(overlay), .frames = 48000, .sync = "next_beat" });
    phase.* = "fixture.19.std.fmt.allocPrint";
    text = try std.fmt.allocPrint(a, "{s}\n[[author_metadata]]\nid=\"bugu.stinger-overlay.v1\"\noptional=true\nvalue={s}\n[[author_metadata]]\nid=\"bugu.fixed-sidechain.v1\"\noptional=true\nvalue={s}\n", .{ text, try core.edge_edit.quoted(a, overlay_def), try core.edge_edit.quoted(a, sidechain) });
    phase.* = "fixture.20.project.parse";
    var parsed = try project.parse(a, text);
    defer parsed.deinit();
    const ast = parsed.sourceAST();
    var edits: [16]project.SoundImportEdit = undefined;
    phase.* = "fixture.22.root.createDir";
    try root.createDir(io, "audio", .default_dir);
    phase.* = "fixture.23.root.writeFile";
    try root.writeFile(io, .{ .sub_path = "audio/stinger.wav", .data = overlay });
    phase.* = "fixture.24.root.writeFile";
    try root.writeFile(io, .{ .sub_path = "policy.json", .data = policy });
    phase.* = "fixture.media.write-all-scenes";
    for (ast.sound_sources, &edits) |snd, *edit| {
        const key = ast.tables.sounds[snd.sound].key;
        const range = ast.tables.strings[key.name].bytes;
        edit.* = .{ .id = ast.tables.string_data[range.first..][0..range.count], .source = snd.path, .import = .{ .source_hash = core.Hash.of(scene).bytes, .source_rate_hz = 48000, .source_layout = .mono, .source_channel_mask = 4, .loop = .{ .start = 0, .end = frames } } };
        try root.writeFile(io, .{ .sub_path = snd.path, .data = scene });
    }
    // Exercise a real declaration with its loop absent, not absence of a declaration.
    edits[0].import.loop = null;
    phase.* = "fixture.25.project.editSoundImports";
    var invalid = try project.editSoundImports(a, &parsed, &edits);
    defer invalid.deinit();
    phase.* = "fixture.26.root.writeFile";
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = invalid.originalSource() });
    phase.* = "fixture.27.testing.expectError";
    try testing.expectError(error.InvalidAuthoredTimingWav, core.initialize(a, io, root, "policy.json"));
    edits[0].import.loop = .{ .start = 0, .end = frames };
    phase.* = "fixture.28.project.editSoundImports";
    var bound = try project.editSoundImports(a, &parsed, &edits);
    defer bound.deinit();
    phase.* = "fixture.29.a.dupe";
    const exact = try a.dupe(u8, bound.originalSource());
    phase.* = "fixture.30.std.mem.replaceOwned";
    // editSoundImports uses the canonical compiler text, whose '=' spacing is
    // formatter-owned. Mutate exactly one quoted identity, not raw spacing.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, exact, "\"authored-a\""));
    const invalid_id = try std.mem.replaceOwned(u8, a, exact, "\"authored-a\"", "\"_authored-a\"");
    phase.* = "fixture.31.testing.expect";
    try testing.expect(!std.mem.eql(u8, exact, invalid_id));
    phase.* = "fixture.32.project.parse";
    var legacy_parsed = try project.parse(a, invalid_id);
    defer legacy_parsed.deinit();
    phase.* = "fixture.33.testing.expect";
    try testing.expect(legacy_parsed.sourceAST().lookup(.tempo_spans, "_authored-a") != null);
    phase.* = "fixture.34.root.writeFile";
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = invalid_id });
    phase.* = "fixture.35.testing.expectError";
    try testing.expectError(error.InvalidAuthorId, core.initialize(a, io, root, "policy.json"));
    phase.* = "fixture.36.root.writeFile";
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = exact });
    phase.* = "fixture.complete";
    return exact;
}
fn wav(a: std.mem.Allocator, frame_count: u32, amplitude: f64) ![]u8 {
    const bytes = try a.alloc(u8, 44 + @as(usize, frame_count) * 2);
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
    std.mem.writeInt(u32, bytes[40..44], frame_count * 2, .little);
    for (0..frame_count) |i| std.mem.writeInt(i16, bytes[44 + i * 2 ..][0..2], @intFromFloat(@sin(2 * std.math.pi * 120 * @as(f64, @floatFromInt(i)) / 48000) * amplitude), .little);
    return bytes;
}
fn action(doc: *const core.work.Document, op: core.Operation) core.Action {
    return .{ .operation = op, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()) };
}

fn apply(a: std.mem.Allocator, state: *core.State, actions: []const core.Action) !void {
    var plan = state.emptyPlan();
    plan.actions = actions;
    try state.apply(io, try core.json(a, plan));
}

fn read(a: std.mem.Allocator, dir: std.Io.Dir, path: []const u8) ![]const u8 {
    return core.producer.readFile(a, io, dir, path, core.max_file_bytes);
}

test "authored author initializes edits atomically and reopens saved history with retained composition" {
    var phase: []const u8 = "transaction.begin";
    var failure: core.producer.Failure = .{};
    transaction(&phase, &failure) catch |err| {
        std.debug.print("authored-author diagnostic phase={s} error={s} failure={any}\n", .{ phase, @errorName(err), failure });
        return err;
    };
}

// Diagnostic-only wrapper: original assertions and operation order are unchanged.
// No fixed output directory, additional publication, or error-log counter changes.
fn transaction(phase: *[]const u8, failure: *core.producer.Failure) !void {
    phase.* = "transaction.01.testing.expect";
    try testing.expect(core.authored_scene_author_v1);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    phase.* = "transaction.02.tmp.dir.createDir";
    try tmp.dir.createDir(io, "raw", .default_dir);
    phase.* = "transaction.03.tmp.dir.openDir";
    const raw = try tmp.dir.openDir(io, "raw", .{});
    defer raw.close(io);
    phase.* = "transaction.04.fixture";
    const source = try fixture(a, raw, phase);
    phase.* = "transaction.05.core.initialize";
    var initial = try core.initialize(a, io, raw, "policy.json");
    defer initial.deinit();
    var publication: core.publication.PublicationStatus = .{};
    phase.* = "transaction.06.initial.publish";
    const created = try initial.publish(io, tmp.dir, "author-base", .none, &publication, failure);
    phase.* = "transaction.07.testing.expect";
    try testing.expect(created.project_published and !created.original_modified);
    phase.* = "transaction.08.testing.expectEqualStrings";
    try testing.expectEqualStrings("bugu.sme.authored-scene-edit-project-result/v1", created.schema);
    phase.* = "transaction.09.testing.expectEqualStrings";
    try testing.expectEqualStrings("authored_scene_inner", @tagName(created.compile_validation.?));
    phase.* = "transaction.10.testing.expectEqual";
    try testing.expectEqual(false, created.runtime_qualified.?);
    phase.* = "transaction.11.testing.expectEqual";
    try testing.expectEqual(@as(u64, 1), created.final_revision);
    phase.* = "transaction.12.testing.expectEqual";
    try testing.expectEqual(@as(usize, 0), created.generation);
    phase.* = "transaction.13.testing.expect";
    try testing.expect(created.before_project_sha256.eql(core.Hash.of(source)));
    phase.* = "transaction.14.testing.expect";
    try testing.expect(created.after_project_sha256.eql(core.Hash.of(source)));
    phase.* = "transaction.15.testing.expect";
    try testing.expect(created.plan_sha256.eql(core.Hash.of(initial.plan_bytes)));
    phase.* = "transaction.16.tmp.dir.openDir";
    const base = try tmp.dir.openDir(io, "author-base", .{});
    defer base.close(io);
    phase.* = "transaction.17.core.open";
    var state = try core.open(a, io, base);
    defer state.deinit();
    phase.* = "transaction.18.testing.expect";
    try testing.expect(!state.dirty() and !state.doc.canUndo() and !state.doc.canRedo());
    phase.* = "transaction.19.testing.expect";
    try testing.expect(created.plan_sha256.eql(core.Hash.of(state.plan_bytes)));

    phase.* = "transaction.20.project.parse";
    var parsed = try project.parse(a, source);
    defer parsed.deinit();
    const ast = parsed.sourceAST();
    var timing = action(&state.doc, .set_authored_timing);
    const Timing = @typeInfo(@FieldType(core.Action, "set_authored_timing")).optional.child;
    const Cue = @typeInfo(@FieldType(Timing, "exit_cues")).pointer.child;
    const Transition = @typeInfo(@FieldType(Timing, "transitions")).pointer.child;
    var exits: [4]Cue = undefined;
    var edges: [5]Transition = undefined;
    var exit_count: usize = 0;
    var edge_count: usize = 0;
    var tempo_id: ?[]const u8 = null;
    for (ast.authors) |record| switch (record.table) {
        .tempos => tempo_id = record.id,
        .cues => if (ast.tables.cues[record.index].kind == .exit) {
            exits[exit_count] = .{ .id = record.id, .tick = 13440 };
            exit_count += 1;
        },
        .transitions => {
            edges[edge_count] = .{ .id = record.id, .fade_ticks = 240 };
            edge_count += 1;
        },
        else => {},
    };
    phase.* = "transaction.21.testing.expectEqual";
    try testing.expectEqual(exits.len, exit_count);
    phase.* = "transaction.22.testing.expectEqual";
    try testing.expectEqual(edges.len, edge_count);
    timing.set_authored_timing = .{ .tempo_id = tempo_id.?, .loop_end_tick = 15360, .regions = &.{
        .{ .id = "first", .start_tick = 0, .end_tick = 3840, .milli_bpm = 120000 },
        .{ .id = "middle", .start_tick = 3840, .end_tick = 11520, .milli_bpm = 300000 },
        .{ .id = "last", .start_tick = 11520, .end_tick = 15360, .milli_bpm = 120000 },
    }, .exit_cues = &exits, .transitions = &edges };

    phase.* = "transaction.23.apply";
    try apply(a, &state, &.{timing});
    phase.* = "transaction.24.testing.expectEqual";
    try testing.expectEqual(@as(u64, 2), state.doc.revision);
    phase.* = "transaction.25.a.dupe";
    const after_timing = try a.dupe(u8, state.doc.source());
    var layout = action(&state.doc, .set_node_position);
    layout.set_node_position = .{ .state = "dawn", .x = 37, .y = 83 };
    phase.* = "transaction.26.apply";
    try apply(a, &state, &.{ timing, layout });
    phase.* = "transaction.27.a.dupe";
    const after_layout = try a.dupe(u8, state.doc.source());
    const undo = action(&state.doc, .undo);
    phase.* = "transaction.28.apply";
    try apply(a, &state, &.{ timing, layout, undo });
    phase.* = "transaction.29.testing.expect";
    try testing.expect(state.doc.canUndo() and state.doc.canRedo());
    phase.* = "transaction.30.testing.expectEqualStrings";
    try testing.expectEqualStrings(after_timing, state.doc.source());
    const redo = action(&state.doc, .redo);
    phase.* = "transaction.31.a.dupe";
    const prior_plan = try a.dupe(u8, state.plan_bytes);
    const prior_revision = state.doc.revision;
    // The first four actions replay successfully (including redo); the fifth
    // is validly shaped but lacks an existing graph's full exit identity set.
    var invalid = timing;
    invalid.expected_revision = prior_revision + 1;
    invalid.expected_source_sha256 = core.Hash.of(after_layout);
    invalid.set_authored_timing.?.exit_cues = exits[0..3];
    phase.* = "transaction.32.testing.expectError";
    try testing.expectError(error.InvalidAuthoredTimingEdit, apply(a, &state, &.{ timing, layout, undo, redo, invalid }));
    phase.* = "transaction.33.testing.expectEqual";
    try testing.expectEqual(prior_revision, state.doc.revision);
    phase.* = "transaction.34.testing.expectEqualStrings";
    try testing.expectEqualStrings(prior_plan, state.plan_bytes);
    phase.* = "transaction.35.testing.expectEqual";
    try testing.expectEqual(@as(usize, 3), state.plan.actions.len);
    phase.* = "transaction.36.testing.expectEqualStrings";
    try testing.expectEqualStrings(after_timing, state.doc.source());
    phase.* = "transaction.37.testing.expect";
    try testing.expect(state.doc.canUndo() and state.doc.canRedo());
    phase.* = "transaction.38.testing.expectError";
    try testing.expectError(error.UnsupportedAuthoredTimingOperation, core.applyAction(a, &state.doc, state.policy, action(&state.doc, .set_fixed_sidechain)));
    phase.* = "transaction.39.testing.expectEqual";
    try testing.expectEqual(prior_revision, state.doc.revision);
    phase.* = "transaction.40.apply";
    try apply(a, &state, &.{ timing, layout, undo, redo });
    phase.* = "transaction.41.testing.expectEqualStrings";
    try testing.expectEqualStrings(after_layout, state.doc.source());
    phase.* = "transaction.42.testing.expect";
    try testing.expect(state.doc.canUndo() and !state.doc.canRedo());

    var snapshot = std.Io.Writer.Allocating.init(a);
    defer snapshot.deinit();
    phase.* = "transaction.43.core.writeSnapshot";
    try core.writeSnapshot(&state, &snapshot.writer);
    phase.* = "transaction.44.std.json.parseFromSlice";
    var view = try std.json.parseFromSlice(std.json.Value, a, snapshot.written(), .{});
    defer view.deinit();
    const root = view.value.object;
    phase.* = "transaction.45.testing.expect";
    try testing.expect(!root.contains("constant_tempo") and !root.contains("layer_gain_edit"));
    phase.* = "transaction.46.testing.expect";
    try testing.expect(root.contains("stinger_overlay") and root.contains("fixed_sidechain"));
    const map = root.get("authored_timing").?.object;
    phase.* = "transaction.47.testing.expectEqual";
    try testing.expectEqual(@as(i64, frames), map.get("loop_frames").?.integer);
    phase.* = "transaction.48.testing.expectEqual";
    try testing.expectEqual(@as(i64, 15360), map.get("loop_end_tick").?.integer);
    const regions = map.get("regions").?.array.items;
    phase.* = "transaction.49.testing.expectEqual";
    try testing.expectEqual(@as(i64, 172800), regions[1].object.get("end_frame").?.integer);
    phase.* = "transaction.50.testing.expectEqual";
    for (map.get("exit_cues").?.array.items) |row| try testing.expectEqual(@as(i64, 220800), row.object.get("frame").?.integer);
    phase.* = "transaction.51.testing.expectEqual";
    for (map.get("transitions").?.array.items) |row| try testing.expectEqual(@as(i64, 6000), row.object.get("fade_frames").?.integer);

    publication = .{};
    phase.* = "transaction.52.state.publish";
    const saved = try state.publish(io, tmp.dir, "author-save-as", .none, &publication, failure);
    phase.* = "transaction.53.testing.expect";
    try testing.expect(saved.project_published and !saved.original_modified);
    phase.* = "transaction.54.testing.expectEqual";
    try testing.expectEqual(@as(usize, 1), saved.generation);
    phase.* = "transaction.55.testing.expectEqual";
    try testing.expectEqual(state.doc.revision, saved.final_revision);
    phase.* = "transaction.56.testing.expect";
    try testing.expect(saved.before_project_sha256.eql(core.Hash.of(source)));
    phase.* = "transaction.57.testing.expect";
    try testing.expect(saved.after_project_sha256.eql(core.Hash.of(after_layout)));
    phase.* = "transaction.58.testing.expect";
    try testing.expect(saved.plan_sha256.eql(core.Hash.of(state.plan_bytes)));
    phase.* = "transaction.59.tmp.dir.openDir";
    const copy = try tmp.dir.openDir(io, "author-save-as", .{});
    defer copy.close(io);
    phase.* = "transaction.60.core.open";
    var reopened = try core.open(a, io, copy);
    defer reopened.deinit();
    phase.* = "transaction.61.testing.expect";
    try testing.expect(!reopened.dirty() and reopened.doc.canUndo() and !reopened.doc.canRedo());
    try testing.expect(!containsDirectory(state.retained.directories, "markers"));
    try testing.expect(!containsDirectory(reopened.retained.directories, "markers"));
    phase.* = "transaction.62.testing.expectEqual";
    try testing.expectEqual(@as(usize, 1), reopened.journal.generations.len);
    phase.* = "transaction.63.testing.expectEqualStrings";
    try testing.expectEqualStrings(state.plan_bytes, reopened.journal.generations[0].plan);
    phase.* = "transaction.64.testing.expectEqualStrings";
    try testing.expectEqualStrings(after_layout, reopened.doc.source());
    phase.* = "transaction.65.testing.expectEqualStrings";
    try testing.expectEqualStrings(source, try read(a, raw, "project.toml"));
    phase.* = "transaction.66.testing.expectEqualStrings";
    try testing.expectEqualStrings(source, try read(a, base, "project.toml"));
    phase.* = "transaction.67.initial.checkOriginal";
    try initial.checkOriginal(io);
    phase.* = "transaction.68.state.checkOriginal";
    try state.checkOriginal(io);
    phase.* = "transaction.retained-media.compare";
    for (ast.sound_sources) |snd| {
        const expected = try read(a, raw, snd.path);
        for ([_]std.Io.Dir{ base, copy }) |dir| try testing.expectEqualSlices(u8, expected, try read(a, dir, snd.path));
    }
    phase.* = "transaction.69.read";
    const expected_overlay = try read(a, raw, "audio/stinger.wav");
    phase.* = "transaction.70.testing.expectEqualSlices";
    for ([_]std.Io.Dir{ base, copy }) |dir| try testing.expectEqualSlices(u8, expected_overlay, try read(a, dir, "audio/stinger.wav"));
    phase.* = "transaction.71.project.parse";
    var checked = try project.parse(a, reopened.doc.source());
    defer checked.deinit();
    var retained_composition: usize = 0;
    phase.* = "transaction.retained-composition.compare";
    for (parsed.metadata()) |before| {
        if (!std.mem.eql(u8, before.id, "bugu.stinger-overlay.v1") and !std.mem.eql(u8, before.id, "bugu.fixed-sidechain.v1")) continue;
        for (checked.metadata()) |item| {
            if (std.mem.eql(u8, item.id, before.id)) {
                try testing.expectEqualStrings(before.value, item.value);
                retained_composition += 1;
                break;
            }
        }
    }
    phase.* = "transaction.72.testing.expectEqual";
    try testing.expectEqual(@as(usize, 2), retained_composition);
    phase.* = "transaction.retained-imports.compare";
    for (ast.sound_sources, checked.sourceAST().sound_sources) |before, after| {
        try testing.expectEqualStrings(before.path, after.path);
        try testing.expectEqualSlices(u8, &before.import.?.source_hash, &after.import.?.source_hash);
        try testing.expectEqual(before.import.?.loop.?, after.import.?.loop.?);
    }
    phase.* = "transaction.complete";
}

const hash_zero = "\"" ++ "0" ** 64 ++ "\"";
const plan_prefix = "{\"schema\":\"bugu.sme.scene-edit/v3\",\"expected_project_sha256\":" ++ hash_zero ++ ",\"expected_policy_sha256\":" ++ hash_zero ++ ",\"expected_provenance_sha256\":" ++ hash_zero ++ ",\"expected_revision\":1,\"actions\":[{\"operation\":\"set_authored_timing\",\"expected_revision\":1,\"expected_source_sha256\":" ++ hash_zero ++ ",\"set_authored_timing\":";
const plan_suffix = "}]}";
const timing_prefix = "{\"tempo_id\":\"tempo\",\"loop_end_tick\":3840,\"regions\":[{\"id\":\"region\",\"start_tick\":0,\"end_tick\":3840,";
const timing_suffix = "}],\"exit_cues\":[{\"id\":\"exit\",\"tick\":1920}],\"transitions\":[{\"id\":\"edge\",\"fade_ticks\":240}]}";

test "authored plan syntax rejects frame authority numeric strings and duplicate timing fields" {
    const a = testing.allocator;
    var valid = try core.parsePlan(a, plan_prefix ++ timing_prefix ++ "\"milli_bpm\":120000" ++ timing_suffix ++ plan_suffix);
    defer valid.deinit();
    try testing.expectEqual(@as(u32, 120000), valid.value.actions[0].set_authored_timing.?.regions[0].milli_bpm);
    try testing.expectError(error.UnknownField, core.parsePlan(a, plan_prefix ++ timing_prefix ++ "\"milli_bpm\":120000,\"start_frame\":0" ++ timing_suffix ++ plan_suffix));
    try testing.expectError(error.UnsignedIntegerRequired, core.parsePlan(a, plan_prefix ++ timing_prefix ++ "\"milli_bpm\":\"120000\"" ++ timing_suffix ++ plan_suffix));
    try testing.expectError(error.DuplicateField, core.parsePlan(a, plan_prefix ++ timing_prefix ++ "\"milli_bpm\":120000,\"milli_bpm\":120000" ++ timing_suffix ++ plan_suffix));
}

fn containsDirectory(directories: []const []const u8, name: []const u8) bool {
    for (directories) |directory| if (std.mem.eql(u8, directory, name)) return true;
    return false;
}

test "authored audio-only raw initialization preserves absent markers and directory custody" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.MissingProjectDirectory, core.initialize(a, io, tmp.dir, "policy.json"));
    var phase: []const u8 = "fixture";
    const source = try fixture(a, tmp.dir, &phase);
    var state = try core.initialize(a, io, tmp.dir, "policy.json");
    defer state.deinit();
    try testing.expect(!containsDirectory(state.captured.directories, "markers"));
    try testing.expect(!containsDirectory(state.retained.directories, "markers"));
    try testing.expectEqualStrings(source, try read(a, tmp.dir, "project.toml"));
    try state.checkOriginal(io);
    try tmp.dir.createDir(io, "markers", .default_dir);
    try testing.expectError(error.ProtectedInputChanged, state.checkOriginal(io));
}

test "authored existing markers remain retained and illegal directories remain rejected" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDir(io, "markers", .default_dir);
    var phase: []const u8 = "fixture";
    _ = try fixture(a, tmp.dir, &phase);
    var empty_markers = try core.initialize(a, io, tmp.dir, "policy.json");
    defer empty_markers.deinit();
    try testing.expect(containsDirectory(empty_markers.retained.directories, "markers"));
    try empty_markers.checkOriginal(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "markers/retained.txt", .data = "retained marker" });
    try testing.expectError(error.ProtectedInputChanged, empty_markers.checkOriginal(io));
    var state = try core.initialize(a, io, tmp.dir, "policy.json");
    defer state.deinit();
    try testing.expect(containsDirectory(state.retained.directories, "markers"));
    var found = false;
    for (state.retained.files) |file| if (std.mem.eql(u8, file.path, "markers/retained.txt")) {
        try testing.expectEqualStrings("retained marker", file.bytes);
        found = true;
    };
    try testing.expect(found);
    try state.checkOriginal(io);
    try tmp.dir.createDir(io, "unadmitted", .default_dir);
    try testing.expectError(error.UnsupportedProjectDirectory, core.initialize(a, io, tmp.dir, "policy.json"));
    try testing.expectError(error.UnsupportedProjectDirectory, state.checkOriginal(io));
}
