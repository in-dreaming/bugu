//! Source-only tests: not executed. Reopen below means source reparse, not Save.
const std = @import("std");
const sidechain = @import("sme-author-graph-sidechain-edit-v3");
const stinger = @import("sme-author-graph-stinger-edit-v3");
const core = @import("sme-author-graph-project-v3");
const create = @import("sme-author-create-scene");
const work = @import("sme-author-workspace");
const project = @import("sme-author-project");
const wire = @import("sme-scene-graph-artifact-v3");
const a = std.testing.allocator;
const t = std.testing;
const definition = "{\"schema\":\"bugu.sme.fixed-sidechain-author/v1\",\"profile\":\"v3_stinger_fixed_bus_sidechain_v1\",\"music_gain_db\":-12,\"sidechain_enabled\":true}";
const overlay_definition = "{\"schema\":\"bugu.sme.stinger-overlay-author/v1\",\"stinger_id\":\"0000000000000101\",\"source_path\":\"input/stinger.wav\",\"audio_sha256\":\"" ++ "0" ** 64 ++ "\",\"frames\":24000,\"sync\":\"next_beat\"}";
fn plainSource() ![]u8 {
    const names = [_][]const u8{ "dawn", "pursuit", "siege", "aftermath" };
    const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
    var recipe: create.Recipe = .{ .schema = "bugu.sme.scene-recipe/v2", .generation = 81, .project_name = "v3-canvas-edit", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
    inline for (names, 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for (stems, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "fixture only; no media read" };
    }
    return create.generateProject(a, &recipe);
}
fn request(bytes: []const u8, policy: []const u8) sidechain.Request {
    return .{ .expected_source_sha256 = wire.exactBytesHash(bytes), .expected_policy_sha256 = wire.exactBytesHash(policy) };
}
fn source() ![]u8 {
    const plain = try plainSource();
    defer a.free(plain);
    // A foreign record, comments and CRLF bytes must survive edits untouched.
    const seed = try std.mem.concat(a, u8, &.{ plain, "\n# untouched foreign record\r\n[[author_metadata]]\r\nid='foreign.fixture'\r\noptional=true\r\nvalue='keep # exact bytes'\r\n" });
    defer a.free(seed);
    var parsed = try project.parse(a, seed);
    defer parsed.deinit();
    return stinger.candidate(a, &parsed, wire.canonical_policy, request(seed, wire.canonical_policy), .{ .definition = overlay_definition }, core.max_source_bytes, null);
}
fn action(doc: *const work.Document, value: []const u8) core.Action {
    return .{ .operation = .set_fixed_sidechain, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()), .set_fixed_sidechain = .{ .definition = value } };
}
fn apply(doc: *work.Document, policy: []const u8, value: []const u8) !bool {
    return core.applyAction(a, doc, policy, action(doc, value));
}
fn plan(command: core.Action) core.Plan {
    const zero = core.Hash.of("");
    return .{ .expected_project_sha256 = zero, .expected_policy_sha256 = zero, .expected_provenance_sha256 = zero, .expected_revision = command.expected_revision, .actions = &.{} };
}
fn rejectPlan(bytes: []const u8) !void {
    if (core.parsePlan(a, bytes)) |value| {
        var accepted = value;
        accepted.deinit();
        return error.ExpectedPlanFailure;
    } else |_| {}
}

test "fixed sidechain exact source edit undo redo reparse and serialized action replay" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer doc.deinit();
    const first_action = action(&doc, definition);
    try t.expect(try core.applyAction(a, &doc, wire.canonical_policy, first_action));
    const edited = try a.dupe(u8, doc.source());
    defer a.free(edited);
    // Insertion appends one record; the entire original source is untouched.
    try t.expect(std.mem.startsWith(u8, edited, original));
    var before = try project.parse(a, original);
    defer before.deinit();
    var after = try project.parse(a, edited);
    defer after.deinit();
    try t.expectEqualStrings(before.compilerSource(), after.compilerSource());
    try t.expectEqualDeep((try stinger.parse(a, &before)).?, (try stinger.parse(a, &after)).?);
    const parsed = (try sidechain.parse(a, &after)).?;
    try t.expectEqual(@as(i8, -12), parsed.music_gain_db);
    try t.expect(parsed.sidechain_enabled);
    const undo: core.Action = .{ .operation = .undo, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()) };
    try t.expect(try core.applyAction(a, &doc, wire.canonical_policy, undo));
    try t.expectEqualStrings(original, doc.source());
    const redo: core.Action = .{ .operation = .redo, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()) };
    try t.expect(try core.applyAction(a, &doc, wire.canonical_policy, redo));
    try t.expectEqualStrings(edited, doc.source());
    var reopened = try work.Document.fromSource(a, tmp.dir, 1, .{}, edited);
    defer reopened.deinit();
    var snapshot = try project.parse(a, reopened.source());
    defer snapshot.deinit();
    try t.expectEqualDeep(parsed, (try sidechain.parse(a, &snapshot)).?);
    try t.expectError(error.UnchangedFixedSidechainDefinition, apply(&doc, wire.canonical_policy, definition));
    var journal_plan = plan(first_action);
    journal_plan.actions = &.{ first_action, undo, redo };
    const bytes = try core.json(a, journal_plan);
    defer a.free(bytes);
    var decoded = try core.parsePlan(a, bytes);
    defer decoded.deinit();
    var replay = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer replay.deinit();
    for (decoded.value.actions) |step| _ = try core.applyAction(a, &replay, wire.canonical_policy, step);
    try t.expectEqualStrings(doc.source(), replay.source());
    try t.expectEqual(doc.revision, replay.revision);
    // A second definition replaces only this value, retaining prior history.
    const disabled = try std.mem.replaceOwned(u8, a, definition, "true", "false");
    defer a.free(disabled);
    try t.expect(try apply(&doc, wire.canonical_policy, disabled));
    try t.expect(std.mem.startsWith(u8, doc.source(), original));
    var updated = try project.parse(a, doc.source());
    defer updated.deinit();
    try t.expect(!(try sidechain.parse(a, &updated)).?.sidechain_enabled);
    try t.expect(try doc.undo(doc.revision));
    try t.expectEqualStrings(edited, doc.source());
}

test "fixed sidechain invalid definition stale guards Cue profile and payload mismatch preserve redo" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer doc.deinit();
    try t.expect(try apply(&doc, wire.canonical_policy, definition));
    try t.expect(try doc.undo(doc.revision));
    const revision = doc.revision;
    try t.expectError(error.InvalidFixedSidechainField, apply(&doc, wire.canonical_policy, "{}"));
    try t.expectError(error.UnsupportedFixedSidechainProfile, apply(&doc, wire.canonical_cue_policy, definition));
    var stale = action(&doc, definition);
    stale.expected_revision = 0;
    try t.expectError(error.StaleRevision, core.applyAction(a, &doc, wire.canonical_policy, stale));
    stale = action(&doc, definition);
    stale.expected_source_sha256.bytes[0] ^= 1;
    try t.expectError(error.StaleGraphSource, core.applyAction(a, &doc, wire.canonical_policy, stale));
    var stale_request = request(original, wire.canonical_policy);
    stale_request.expected_policy_sha256[0] ^= 1;
    try t.expectError(error.StaleGraphPolicy, sidechain.apply(a, &doc, revision, wire.canonical_policy, stale_request, .{ .definition = definition }, core.max_source_bytes, null));
    var wrong = action(&doc, definition);
    wrong.operation = .undo;
    try t.expectError(error.UnexpectedActionPayload, core.applyAction(a, &doc, wire.canonical_policy, wrong));
    wrong = action(&doc, definition);
    wrong.set_fixed_sidechain = null;
    try t.expectError(error.MissingActionPayload, core.applyAction(a, &doc, wire.canonical_policy, wrong));
    try t.expectEqualStrings(original, doc.source());
    try t.expectEqual(revision, doc.revision);
    try t.expect(doc.canRedo());
}

test "fixed sidechain requires preexisting valid Stinger even when disabled" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const plain = try plainSource();
    defer a.free(plain);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, plain);
    defer doc.deinit();
    try t.expectError(error.FixedSidechainRequiresStinger, apply(&doc, wire.canonical_policy, definition));
    const disabled = try std.mem.replaceOwned(u8, a, definition, "true", "false");
    defer a.free(disabled);
    try t.expectError(error.FixedSidechainRequiresStinger, apply(&doc, wire.canonical_policy, disabled));
    const original = try source();
    defer a.free(original);
    const bad = try std.mem.replaceOwned(u8, a, original, "next_beat", "next_cue");
    defer a.free(bad);
    var invalid = try work.Document.fromSource(a, tmp.dir, 1, .{}, bad);
    defer invalid.deinit();
    try t.expectError(error.UnsupportedOverlaySync, apply(&invalid, wire.canonical_policy, definition));
    try t.expectEqualStrings(plain, doc.source());
    try t.expectEqualStrings(bad, invalid.source());
}

test "fixed sidechain plans reject invalid nested definitions unknown missing duplicate and wrong payloads" {
    const command: core.Action = .{ .operation = .set_fixed_sidechain, .expected_revision = 1, .expected_source_sha256 = core.Hash.of(""), .set_fixed_sidechain = .{ .definition = definition } };
    var valid = plan(command);
    valid.actions = &.{command};
    const bytes = try core.json(a, valid);
    defer a.free(bytes);
    var decoded = try core.parsePlan(a, bytes);
    defer decoded.deinit();
    try t.expectEqualStrings(definition, decoded.value.actions[0].set_fixed_sidechain.?.definition);
    for ([_][]const u8{ "-61", "1", "-12.0", "-1e1", "-9007199254740993" }) |value| {
        const bad = try std.mem.replaceOwned(u8, a, bytes, "-12", value);
        defer a.free(bad);
        try rejectPlan(bad);
    }
    const encoded_payload = try core.json(a, command.set_fixed_sidechain.?);
    defer a.free(encoded_payload);
    for ([_][]const u8{ "null", "{}", "{\"definition\":null}", "{\"definition\":false}", "{\"definition\":\"{}\"}", "{\"definition\":\"{}\",\"extra\":1}", "{\"definition\":\"{}\",\"definition\":\"{}\"}" }) |payload| {
        const bad = try std.mem.replaceOwned(u8, a, bytes, encoded_payload, payload);
        defer a.free(bad);
        try rejectPlan(bad);
    }
    const wrong = try std.mem.replaceOwned(u8, a, bytes, "\"operation\":\"set_fixed_sidechain\"", "\"operation\":\"undo\"");
    defer a.free(wrong);
    try rejectPlan(wrong);
}

const NeverRead = struct {
    calls: usize = 0,
    fn read(context: *anyopaque, _: std.mem.Allocator, _: core.producer.pipeline.compiler.SoundSource, _: usize) core.producer.pipeline.media.Error![]u8 {
        const self: *NeverRead = @ptrCast(@alignCast(context));
        self.calls += 1;
        return error.SourceReadFailed;
    }
};
test "fixed sidechain ordinary producer and pipeline remain closed before media IO" {
    const original = try source();
    defer a.free(original);
    var before = try project.parse(a, original);
    defer before.deinit();
    const bytes = try sidechain.candidate(a, &before, wire.canonical_policy, request(original, wire.canonical_policy), .{ .definition = definition }, core.max_source_bytes, null);
    defer a.free(bytes);
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    var never: NeverRead = .{};
    const resolver: core.producer.pipeline.media.SourceResolver = .{ .context = &never, .read = NeverRead.read };
    var failure: core.producer.Failure = .{};
    try t.expectError(error.SidechainRequiresExplicitBundle, core.producer.prepareWithResolver(a, &parsed, wire.canonical_policy, null, resolver, &failure));
    try t.expectError(error.SidechainRequiresExplicitBundle, core.producer.pipeline.build(a, &parsed, resolver, .{}, &failure.compiler));
    try t.expectEqual(@as(usize, 0), never.calls);
}

const validation = core.producer.pipeline.fixed_sidechain;
const CompositionFixture = struct {
    project_source: []u8,
    overlay_definition: []u8,
    wav: [46]u8,
    fn init() !CompositionFixture {
        var wav: [46]u8 = @splat(0);
        @memcpy(wav[0..4], "RIFF");
        std.mem.writeInt(u32, wav[4..8], 38, .little);
        @memcpy(wav[8..16], "WAVEfmt ");
        std.mem.writeInt(u32, wav[16..20], 16, .little);
        std.mem.writeInt(u16, wav[20..22], 1, .little);
        std.mem.writeInt(u16, wav[22..24], 1, .little);
        std.mem.writeInt(u32, wav[24..28], 48000, .little);
        std.mem.writeInt(u32, wav[28..32], 96000, .little);
        std.mem.writeInt(u16, wav[32..34], 2, .little);
        std.mem.writeInt(u16, wav[34..36], 16, .little);
        @memcpy(wav[36..40], "data");
        std.mem.writeInt(u32, wav[40..44], 2, .little);
        std.mem.writeInt(i16, wav[44..46], 4096, .little);
        const hash = std.fmt.bytesToHex(validation.overlay.hash(&wav), .lower);
        const authored = try core.json(a, .{ .schema = validation.overlay.schema, .stinger_id = "0000000000000101", .source_path = "input/stinger.wav", .audio_sha256 = @as([]const u8, &hash), .frames = @as(u32, 1), .sync = "next_beat" });
        errdefer a.free(authored);
        const original = try source();
        defer a.free(original);
        var before = try project.parse(a, original);
        defer before.deinit();
        const overlay_source = try stinger.candidate(a, &before, wire.canonical_policy, request(original, wire.canonical_policy), .{ .definition = authored }, core.max_source_bytes, null);
        defer a.free(overlay_source);
        var resident = try project.parse(a, overlay_source);
        defer resident.deinit();
        const composed = try sidechain.candidate(a, &resident, wire.canonical_policy, request(overlay_source, wire.canonical_policy), .{ .definition = definition }, core.max_source_bytes, null);
        return .{ .project_source = composed, .overlay_definition = authored, .wav = wav };
    }
    fn deinit(self: *CompositionFixture) void {
        a.free(self.project_source);
        a.free(self.overlay_definition);
    }
    fn inputs(self: *const CompositionFixture) validation.Inputs {
        return .{ .project_source = self.project_source, .policy = wire.canonical_policy, .sidechain_definition = definition, .overlay_definition = self.overlay_definition, .overlay_wav = &self.wav };
    }
};
fn rejectedComposition(expected: anyerror, input: validation.Inputs) !void {
    var never: NeverRead = .{};
    const resolver: core.producer.pipeline.media.SourceResolver = .{ .context = &never, .read = NeverRead.read };
    var failure: core.producer.Failure = .{};
    try t.expectError(expected, core.producer.pipeline.buildFixedSidechain(a, input, resolver, .{}, &failure.compiler));
    try t.expectError(expected, core.producer.prepareFixedSidechainWithResolver(a, input, null, resolver, &failure));
    try t.expectEqual(@as(usize, 0), never.calls);
}

test "fixed sidechain dedicated validation preserves exact full source and metadata binding" {
    var fixture = try CompositionFixture.init();
    defer fixture.deinit();
    var checked = try validation.validate(a, fixture.inputs());
    defer checked.deinit();
    try t.expectEqualStrings(fixture.project_source, checked.originalSource());
    try t.expectEqualStrings(definition, try validation.declaration(&checked, validation.sidechain.metadata_id));
    try t.expectEqualStrings(fixture.overlay_definition, try validation.declaration(&checked, validation.overlay_metadata_id));
    try t.expect(!core.Hash.of(checked.compilerSource()).eql(core.Hash.of(checked.originalSource())));
    // Equal semantic JSON with different literal bytes is not the bound input.
    const reencoded = try std.mem.concat(a, u8, &.{ " ", definition });
    defer a.free(reencoded);
    var input = fixture.inputs();
    input.sidechain_definition = reencoded;
    try rejectedComposition(error.CompositionDefinitionMismatch, input);
    input = fixture.inputs();
    input.overlay_definition = overlay_definition;
    try rejectedComposition(error.CompositionDefinitionMismatch, input);
    input = fixture.inputs();
    input.policy = wire.canonical_cue_policy;
    try rejectedComposition(error.UnsupportedFixedSidechainProfile, input);
    input = fixture.inputs();
    var damaged = fixture.wav;
    damaged[44] ^= 1;
    input.overlay_wav = &damaged;
    try rejectedComposition(error.OverlayAudioHashMismatch, input);
    input = fixture.inputs();
    input.overlay_wav = fixture.wav[0..45];
    try rejectedComposition(error.InvalidOverlayWave, input);
}

test "fixed sidechain dedicated production rejects missing declarations and malformed bound controls before IO" {
    var fixture = try CompositionFixture.init();
    defer fixture.deinit();
    const original = try source();
    defer a.free(original);
    var input = fixture.inputs();
    input.project_source = original;
    try rejectedComposition(error.MissingCompositionDeclaration, input);
    const no_overlay = try std.mem.replaceOwned(u8, a, fixture.project_source, validation.overlay_metadata_id, "foreign.overlay");
    defer a.free(no_overlay);
    input = fixture.inputs();
    input.project_source = no_overlay;
    try rejectedComposition(error.MissingCompositionDeclaration, input);
    const bad_definition = try std.mem.replaceOwned(u8, a, definition, "-12", "-61");
    defer a.free(bad_definition);
    const bad_source = try std.mem.replaceOwned(u8, a, fixture.project_source, "-12", "-61");
    defer a.free(bad_source);
    input = fixture.inputs();
    input.project_source = bad_source;
    input.sidechain_definition = bad_definition;
    try rejectedComposition(error.InvalidFixedSidechainGain, input);
    const invalid_source = try std.mem.replaceOwned(u8, a, fixture.project_source, "foreign.fixture", validation.sidechain.metadata_id);
    defer a.free(invalid_source);
    // The sole Project parser rejects duplicate metadata before compile. Avoid
    // coupling this source test to its current diagnostic error spelling.
    if (validation.validate(a, .{ .project_source = invalid_source, .policy = input.policy, .sidechain_definition = definition, .overlay_definition = fixture.overlay_definition, .overlay_wav = &fixture.wav })) |value| {
        var accepted = value;
        accepted.deinit();
        return error.ExpectedDuplicateMetadataFailure;
    } else |_| {}
}

test "fixed sidechain inner publication guard refuses before filesystem use" {
    // This synthetic value tests only the first-line publication scope guard,
    // not successful compilation, DSP qualification or a published package.
    var inner: core.producer.Bundle = undefined;
    inner.publication_scope = .fixed_sidechain_inner;
    var status: core.publication.PublicationStatus = .{};
    try t.expectError(error.SidechainRequiresExplicitBundle, inner.publish(std.testing.io, std.Io.Dir.cwd(), "must-not-exist", .none, &status));
    try t.expect(!status.payload_published);
}
