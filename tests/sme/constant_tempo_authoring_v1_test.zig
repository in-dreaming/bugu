const std = @import("std");
const wire = @import("sme-scene-graph-artifact-v3");
const timing = wire.constant_tempo;
const create = @import("sme-author-create-scene");
const project = @import("sme-author-project");
const source = @import("sme-author-graph-source-v3");
const gain = @import("sme-author-graph-layer-gain-edit-v3");
const tempo = @import("sme-tempo");
const a = std.testing.allocator;
fn recipe(bpm: u32) !create.Recipe {
    const t = try timing.facts(bpm);
    var result: create.Recipe = .{ .schema = create.constant_recipe_schema, .profile = timing.profile, .bpm = bpm, .generation = 1, .project_name = "tempo-test", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = t.loop_frames, .entry_frame = 0, .exit_frame = t.bar_frames, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
    inline for ([_][]const u8{ "dawn", "pursuit", "siege", "aftermath" }, 0..) |name, i| {
        result.scenes[i] = .{ .name = name, .stems = undefined };
        inline for ([_][]const u8{ "harmony", "bass", "motif", "percussion" }, 0..) |stem, j| result.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "test declaration" };
    }
    return result;
}
test "all five explicit tempos match every actual compiled Clock coordinate" {
    for ([_]u32{ 120, 125, 128, 144, 150 }) |bpm| {
        var compiled = try tempo.compile(a, .{ .header = .{ .ppq = 960, .loop_present = 1, .loop_end_tick = 15360 }, .regions = &.{.{ .end_tick = 15360, .start_milli_bpm = bpm * 1000, .end_milli_bpm = bpm * 1000 }} }, .{});
        defer compiled.deinit();
        const map = try compiled.map();
        for (0..15361) |tick| try std.testing.expectEqual(try map.frameAtTick(tick), try timing.frameAtTick(bpm, tick));
        const facts = try timing.facts(bpm);
        try std.testing.expectEqual(@as(u64, 6000), try map.frameAtTick(facts.fade_ticks));
    }
    try std.testing.expectEqual(@as(u64, 188), try timing.frameAtTick(128, 8));
    try std.testing.expectEqual(@as(u64, 562), try timing.frameAtTick(128, 24));
}
test "new policy grammar is explicit and legacy parsers remain strict" {
    const r = try recipe(128);
    const bytes = try create.generateSpec(a, &r);
    defer a.free(bytes);
    const p = try wire.Policy.parseSupported(a, bytes);
    try std.testing.expectEqual(@as(?u32, 128), p.constant_bpm);
    try p.validate(a);
    try std.testing.expectError(error.UnknownField, wire.Policy.parse(a, bytes));
    var forged = p;
    forged.constant_bpm = 150;
    try std.testing.expectError(error.PolicyModeMismatch, forged.validate(a));
    for ([_]u32{ 0, 119, 121, 126, 151, 1000 }) |bpm| try std.testing.expectError(error.UnsupportedConstantTempo, timing.facts(bpm));
}
test "source admission and gain preserve immutable exact timing for every profile" {
    for ([_]u32{ 120, 125, 128, 144, 150 }) |bpm| {
        const r = try recipe(bpm);
        const text = try create.generateProject(a, &r);
        defer a.free(text);
        const policy_bytes = try create.generateSpec(a, &r);
        defer a.free(policy_bytes);
        const p = try wire.Policy.parseSupported(a, policy_bytes);
        var parsed = try project.parse(a, text);
        defer parsed.deinit();
        const projection = try source.profileSupported(parsed.sourceAST(), p, null);
        try std.testing.expectEqual((try timing.facts(bpm)).bar_frames, projection.states[0].exit_frame);
        try std.testing.expectEqual((try timing.facts(bpm)).loop_frames, projection.states[0].loop_end);
        if (bpm != 120) try std.testing.expectError(error.InvalidGraphSourceV3, source.profileV3(parsed.sourceAST(), null));
        const changed = try gain.candidate(a, text, policy_bytes, .{ .expected_source_sha256 = wire.exactBytesHash(text), .expected_policy_sha256 = p.hash() }, .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-0-harmony", .expected_gain_db = 0, .gain_db = -6 }, 65536, null);
        defer a.free(changed);
        var edited = try project.parse(a, changed);
        defer edited.deinit();
        _ = try source.profileSupported(edited.sourceAST(), p, null);
        try std.testing.expectEqual(@as(f32, -6), edited.sourceAST().tables.layers[0].gain_db);
    }
}
test "new recipe refuses unsupported or missing profile and mismatched media timing" {
    var r = try recipe(128);
    var failure: create.Failure = .{};
    r.bpm = null;
    try std.testing.expectError(error.InvalidSceneRecipe, create.validateRecipe(&r, &failure));
    r = try recipe(128);
    r.timing.loop_end = 384000;
    try std.testing.expectError(error.InvalidSceneRecipe, create.validateRecipe(&r, &failure));
    r = try recipe(128);
    r.schema = create.variable_recipe_schema;
    try std.testing.expectError(error.InvalidSceneRecipe, create.validateRecipe(&r, &failure));
    r = try recipe(128);
    const bytes = try std.json.Stringify.valueAlloc(a, r, .{});
    defer a.free(bytes);
    const parsed = try create.parseRecipe(a, bytes, &failure);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?u32, 128), parsed.value.bpm);
}
test "new profile artifact uses bounded maximum route and its own provenance generator" {
    const r = try recipe(150);
    const text = try create.generateProject(a, &r);
    defer a.free(text);
    const policy_bytes = try create.generateSpec(a, &r);
    defer a.free(policy_bytes);
    const p = try wire.Policy.parseSupported(a, policy_bytes);
    var parsed = try project.parse(a, text);
    defer parsed.deinit();
    const projection = try source.profileSupported(parsed.sourceAST(), p, null);
    const route = projection.graph.defaultRoute().route;
    var states: [8]wire.cue_timing.State = undefined;
    const state_slice = source.cueTimings(&projection, &states);
    const artifact = try wire.generateSupportedArtifact(a, &projection.graph, &route, &p, wire.exactBytesHash(text), state_slice);
    try wire.verifySupportedArtifact(a, &projection.graph, &route, &p, .{ .source_sha256 = wire.exactBytesHash(text), .policy_sha256 = p.hash() }, artifact.script.bytes(), artifact.provenance.bytes(), state_slice);
    try std.testing.expect(std.mem.indexOf(u8, artifact.provenance.bytes(), timing.generator) != null);
    const script = try wire.constantProgram(&route, 150);
    try std.testing.expect(script.storage[script.count - 1].deadline_frame <= wire.max_frames);
}
test "mismatched source tempo meter loop fade and source frames fail closed" {
    const r = try recipe(128);
    const original = try create.generateProject(a, &r);
    defer a.free(original);
    const policy_bytes = try create.generateSpec(a, &r);
    defer a.free(policy_bytes);
    const p = try wire.Policy.parseSupported(a, policy_bytes);
    const Case = struct { old: []const u8, new: []const u8 };
    for ([_]Case{
        .{ .old = "ppq=960", .new = "ppq=480" },
        .{ .old = "end_milli_bpm=128000", .new = "end_milli_bpm=125000" },
        .{ .old = "start_milli_bpm=128000", .new = "start_milli_bpm=125000" },
        .{ .old = "numerator=4", .new = "numerator=3" },
        .{ .old = "denominator=4", .new = "denominator=8" },
        .{ .old = "loop_end_tick=15360", .new = "loop_end_tick=15359" },
        .{ .old = "loop_end=360000", .new = "loop_end=384000" },
        .{ .old = "fade_ticks=256", .new = "fade_ticks=240" },
        .{ .old = "tail_frames=6000", .new = "tail_frames=5999" },
        .{ .old = "tick=3840", .new = "tick=3841" },
        .{ .old = "ppq=960", .new = "ppq=960\npickup_ticks=1" },
    }) |case| {
        const text = try std.mem.replaceOwned(u8, a, original, case.old, case.new);
        defer a.free(text);
        var parsed = try project.parse(a, text);
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidGraphSourceV3, source.profileSupported(parsed.sourceAST(), p, null));
    }
}
test "explicit120 rejects excluded operations and gain history remains intact" {
    const r = try recipe(120);
    const text = try create.generateProject(a, &r);
    defer a.free(text);
    const policy_bytes = try create.generateSpec(a, &r);
    defer a.free(policy_bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
    defer doc.deinit();
    for ([_]core.Operation{ .set_exit_cue, .set_stinger_overlay, .set_fixed_sidechain }) |operation| {
        try std.testing.expectError(error.UnsupportedConstantTempoOperation, core.applyAction(a, &doc, policy_bytes, .{ .operation = operation, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()) }));
        try std.testing.expectEqual(@as(u64, 1), doc.revision);
        try std.testing.expectEqualStrings(text, doc.source());
    }
    const action: core.Action = .{ .operation = .set_layer_gain, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()), .set_layer_gain = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-0-harmony", .expected_gain_db = 0, .gain_db = -6 } };
    try std.testing.expect(try core.applyAction(a, &doc, policy_bytes, action));
    try std.testing.expect(try core.applyAction(a, &doc, policy_bytes, .{ .operation = .undo, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()) }));
    try std.testing.expectEqualStrings(text, doc.source());
    try std.testing.expect(try core.applyAction(a, &doc, policy_bytes, .{ .operation = .redo, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()) }));
}

const core = @import("sme-author-graph-project-v3");
fn actionFor(doc: *const core.work.Document, operation: core.Operation) core.Action {
    return .{ .operation = operation, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()) };
}
// Every transaction must survive exact undo/redo, and every retained source must
// keep its authored identity and bytes even when layer indices are reordered.
fn editCycle(doc: *core.work.Document, policy: []const u8, action: core.Action) !void {
    const before = try a.dupe(u8, doc.source());
    defer a.free(before);
    try std.testing.expect(try core.applyAction(a, doc, policy, action));
    const after = try a.dupe(u8, doc.source());
    defer a.free(after);
    var old = try project.parse(a, before);
    defer old.deinit();
    var next = try project.parse(a, after);
    defer next.deinit();
    const p = try wire.Policy.parseSupported(a, policy);
    const projection = try source.profileSupported(next.sourceAST(), p, null);
    const facts = if (p.fixed_meter_6_8) timing.fixedMeterTiming() else try timing.facts(p.constant_bpm.?);
    for (projection.states[0..projection.state_count]) |state| {
        try std.testing.expectEqual(facts.loop_frames, state.loop_end);
        try std.testing.expectEqual(facts.bar_frames, state.exit_frame);
    }
    const route = projection.graph.defaultRoute().route;
    var cue_storage: [8]wire.cue_timing.State = undefined;
    const cues = source.cueTimings(&projection, &cue_storage);
    const artifact = try wire.generateSupportedArtifact(a, &projection.graph, &route, &p, wire.exactBytesHash(after), cues);
    try wire.verifySupportedArtifact(a, &projection.graph, &route, &p, .{ .source_sha256 = wire.exactBytesHash(after), .policy_sha256 = p.hash() }, artifact.script.bytes(), artifact.provenance.bytes(), cues);
    if (p.constant_bpm == 128) {
        // 23.4375 frames per tick: use absolute bar coordinates, never 23/24
        // rounded frames-per-tick or a legacy 96000-frame bar accumulation.
        const script = try wire.constantProgram(&route, 128);
        for (1..route.state_count) |i| {
            const expected: u64 = (@as(u64, @intCast(i - 1)) * 90000 / 256) * 256 + 49152;
            try std.testing.expectEqual(expected, script.storage[i].at_frame);
        }
    }
    try std.testing.expectEqual(@as(usize, 16), next.sourceAST().sound_sources.len);
    for (old.sourceAST().sound_sources, next.sourceAST().sound_sources) |x, y| {
        try std.testing.expectEqual(x.sound, y.sound);
        try std.testing.expectEqualStrings(x.path, y.path);
        const id = try core.edge_edit.authorId(old.sourceAST(), .sounds, x.sound);
        try std.testing.expectEqualStrings(id, try core.edge_edit.authorId(next.sourceAST(), .sounds, y.sound));
        const fields = @import("sme-author-source-edit");
        const x_span = try fields.recordSpan(&old, .{ .table = .sounds, .id = id });
        const y_span = try fields.recordSpan(&next, .{ .table = .sounds, .id = id });
        try std.testing.expectEqualStrings(before[x_span.start..x_span.end], after[y_span.start..y_span.end]);
    }
    try std.testing.expect(try core.applyAction(a, doc, policy, actionFor(doc, .undo)));
    try std.testing.expectEqualStrings(before, doc.source());
    try std.testing.expect(try core.applyAction(a, doc, policy, actionFor(doc, .redo)));
    try std.testing.expectEqualStrings(after, doc.source());
}

test "all constant and fixed meter profiles support structural membership initial layout and swap transactions" {
    for ([_]u32{ 120, 125, 128, 144, 150, 0 }) |bpm| {
        const r = if (bpm == 0) try meterRecipe() else try recipe(bpm);
        const text = try create.generateProject(a, &r);
        defer a.free(text);
        const policy = try create.generateSpec(a, &r);
        defer a.free(policy);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var doc = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
        defer doc.deinit();
        var action = actionFor(&doc, .split_state);
        action.split_state = .{ .state = "dawn", .layer = "layer-1-bass", .new_state = "quiet", .new_edge = "dawn-quiet" };
        try editCycle(&doc, policy, action);
        action = actionFor(&doc, .merge_state);
        action.merge_state = .{ .state = "quiet", .expected_predecessor = "dawn", .expected_edge = "dawn-quiet" };
        try editCycle(&doc, policy, action);
        action = actionFor(&doc, .add_edge);
        action.add_edge = .{ .edge = "shortcut", .from = "dawn", .to = "siege" };
        try editCycle(&doc, policy, action);
        action = actionFor(&doc, .retarget);
        action.retarget = .{ .edge = "shortcut", .expected_from = "dawn", .expected_to = "siege", .new_from = "dawn", .new_to = "aftermath" };
        try editCycle(&doc, policy, action);
        action = actionFor(&doc, .remove_edge);
        action.remove_edge = .{ .edge = "shortcut", .expected_from = "dawn", .expected_to = "aftermath" };
        try editCycle(&doc, policy, action);
        action = actionFor(&doc, .remove_layer);
        action.remove_layer = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "layer-1-bass", .expected_sound = "sound-1-bass", .expected_gain_db = 0, .expected_layer_count = 4 };
        try editCycle(&doc, policy, action);
        action = actionFor(&doc, .add_layer);
        action.add_layer = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "new-bass", .sound = "sound-1-bass", .expected_layer_count = 3 };
        try editCycle(&doc, policy, action);
        action = actionFor(&doc, .swap_layer_sounds);
        action.swap_layer_sounds = .{ .state_a = "dawn", .segment_a = "segment-0-dawn", .layer_a = "layer-0-harmony", .expected_sound_a = "sound-0-harmony", .state_b = "pursuit", .segment_b = "segment-1-pursuit", .layer_b = "layer-4-harmony", .expected_sound_b = "sound-4-harmony" };
        try editCycle(&doc, policy, action);
        action = actionFor(&doc, .set_initial_state);
        action.set_initial_state = .{ .expected_initial_state = "dawn", .initial_state = "pursuit" };
        try editCycle(&doc, policy, action);
        action = actionFor(&doc, .set_node_position);
        action.set_node_position = .{ .state = "pursuit", .x = 321, .y = 456 };
        try editCycle(&doc, policy, action);
        // Editing runtime source after layout must retain the metadata too.
        action = actionFor(&doc, .set_layer_gain);
        action.set_layer_gain = .{ .state = "dawn", .segment = "segment-0-dawn", .layer = "new-bass", .expected_gain_db = 0, .gain_db = -6 };
        try editCycle(&doc, policy, action);
    }
}

test "constant structural edits reject stale policy source revision and altered tempo without mutation" {
    const r = try recipe(128);
    const text = try create.generateProject(a, &r);
    defer a.free(text);
    const policy = try create.generateSpec(a, &r);
    defer a.free(policy);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
    defer doc.deinit();
    var action = actionFor(&doc, .add_edge);
    action.add_edge = .{ .edge = "shortcut", .from = "dawn", .to = "siege" };
    action.expected_revision = 2;
    try std.testing.expectError(error.StaleRevision, core.applyAction(a, &doc, policy, action));
    action.expected_revision = 1;
    action.expected_source_sha256 = core.Hash.of("tampered");
    try std.testing.expectError(error.StaleGraphSource, core.applyAction(a, &doc, policy, action));
    action.expected_source_sha256 = core.Hash.of(text);
    const wrong = try recipe(125);
    const wrong_policy = try create.generateSpec(a, &wrong);
    defer a.free(wrong_policy);
    try std.testing.expectError(error.InvalidGraphSourceV3, core.applyAction(a, &doc, wrong_policy, action));
    var parsed = try project.parse(a, text);
    defer parsed.deinit();
    const structure = @import("sme-author-graph-structure-edit-v3");
    try std.testing.expectError(error.StaleGraphPolicy, structure.addEdgeCandidate(a, &parsed, policy, .{ .expected_source_sha256 = wire.exactBytesHash(text), .expected_policy_sha256 = wire.exactBytesHash(wrong_policy) }, action.add_edge.?, 65536, null));
    try std.testing.expectEqualStrings(text, doc.source());
    try std.testing.expectEqual(@as(u64, 1), doc.revision);
    try std.testing.expect(!doc.canUndo());
    const tampered = try std.mem.replaceOwned(u8, a, text, "end_milli_bpm=128000", "end_milli_bpm=125000");
    defer a.free(tampered);
    var bad = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, tampered);
    defer bad.deinit();
    action.expected_source_sha256 = core.Hash.of(tampered);
    try std.testing.expectError(error.InvalidGraphSourceV3, core.applyAction(a, &bad, policy, action));
    try std.testing.expectEqualStrings(tampered, bad.source());
    try std.testing.expect(!bad.canUndo());
}

fn meterRecipe() !create.Recipe {
    var r = try recipe(120);
    r.schema = create.fixed_meter_recipe_schema;
    r.profile = timing.fixed_meter_profile;
    r.bpm_unit = "quarter";
    r.meter_numerator = 6;
    r.meter_denominator = 8;
    r.beat_groups = .{ 3, 3 };
    r.timing.loop_end = 288000;
    r.timing.exit_frame = 72000;
    return r;
}
test "fixed 6/8 profile is separate and compiles real grouped meter" {
    var r = try meterRecipe();
    var failure: create.Failure = .{};
    try create.validateRecipe(&r, &failure);
    const bytes = try create.generateSpec(a, &r);
    defer a.free(bytes);
    const policy = try wire.Policy.parseSupported(a, bytes);
    try policy.validate(a);
    try std.testing.expect(policy.fixed_meter_6_8 and policy.constant_bpm == null and !policy.cue_exit_timing);
    try std.testing.expectError(error.UnknownField, wire.Policy.parse(a, bytes));
    const text = try create.generateProject(a, &r);
    defer a.free(text);
    var parsed = try project.parse(a, text);
    defer parsed.deinit();
    const projection = try source.profileSupported(parsed.sourceAST(), policy, null);
    try std.testing.expect(projection.fixed_meter_6_8);
    try std.testing.expectEqual(@as(u64, 72000), projection.states[0].exit_frame);
    try std.testing.expectError(error.InvalidGraphSourceV3, source.profileV3(parsed.sourceAST(), null));
    try std.testing.expectEqualSlices(u8, &.{ 3, 3 }, parsed.sourceAST().tables.beat_groups);
    var compiled = try tempo.compile(a, .{ .header = .{ .ppq = 960, .loop_present = 1, .loop_end_tick = 11520 }, .regions = &.{.{ .end_tick = 11520, .start_milli_bpm = 120000, .end_milli_bpm = 120000 }}, .meters = &.{.{ .numerator = 6, .denominator = 8, .beat_groups = &.{ 3, 3 } }} }, .{});
    defer compiled.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 3, 3 }, compiled.tables.beat_groups);
    const map = try compiled.map();
    try std.testing.expectEqual(@as(u64, 72000), try map.frameAtTick(2880));
    try std.testing.expectEqual(@as(u64, 36000), try map.frameAtTick(1440));
    try std.testing.expectEqual(@as(u64, 288000), try map.frameAtTick(11520));
    r.schema = create.constant_recipe_schema;
    try std.testing.expectError(error.InvalidSceneRecipe, create.validateRecipe(&r, &failure));
}
test "fixed meter facts and recipe fail closed on meter grouping and BPM unit" {
    var r = try meterRecipe();
    var failure: create.Failure = .{};
    r.beat_groups = .{ 2, 4 };
    try std.testing.expectError(error.InvalidSceneRecipe, create.validateRecipe(&r, &failure));
    r = try meterRecipe();
    r.bpm_unit = "dotted-quarter";
    try std.testing.expectError(error.InvalidSceneRecipe, create.validateRecipe(&r, &failure));
    r = try meterRecipe();
    r.bpm = 125;
    try std.testing.expectError(error.InvalidSceneRecipe, create.validateRecipe(&r, &failure));
    var facts = timing.fixedMeterFacts();
    try timing.validateFixedMeterFacts(facts);
    facts.bar_frames = 96000;
    try std.testing.expectError(error.InvalidFixedMeterFacts, timing.validateFixedMeterFacts(facts));
    try std.testing.expectError(error.InvalidConstantTempoFacts, timing.validateFacts(timing.fixedMeterTiming()));
}
