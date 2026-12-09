//! Real authored non-cycle source + sixteen WAV imports -> compiler -> V3 bundle.
//! Contract and publication tests; runtime and independent PCM are separate.
const std = @import("std");
const create = @import("sme-author-create-scene");
const project = @import("sme-author-project");
const producer = @import("sme-author-graph-bundle-v3");
const bundle = @import("sme-scene-graph-bundle-v3");
const voice = @import("bugu_audio").runtime.virtual_voice;
const a = std.testing.allocator;
const names = [_][]const u8{ "dawn", "pursuit", "siege", "aftermath", "fifth", "sixth", "seventh", "eighth" };
const Edge = struct { from: usize, to: usize };
fn base() ![]u8 {
    const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
    var recipe: create.Recipe = .{
        .schema = "bugu.sme.scene-recipe/v2",
        .generation = 81,
        .project_name = "graph-source-test",
        .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 },
        .preview_preset = "two-cycles-v1",
        .scenes = undefined,
    };
    inline for (names[0..4], 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for (stems, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "source parser fixture; no media claim" };
    }
    return create.generateProject(a, &recipe);
}
fn append(out: *std.ArrayList(u8), comptime format: []const u8, args: anytype) !void {
    const bytes = try std.fmt.allocPrint(a, format, args);
    defer a.free(bytes);
    try out.appendSlice(a, bytes);
}
fn rebind(bytes: []const u8) ![]u8 {
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    const platform = parsed.sourceAST().tables.platforms[0];
    const old = std.fmt.bytesToHex(platform.profile_hash, .lower);
    const new = std.fmt.bytesToHex(voice.platformHash(platform), .lower);
    return std.mem.replaceOwned(u8, a, bytes, &old, &new);
}
fn pos(i: usize, count: usize, reorder: bool) usize {
    return if (reorder) count - 1 - i else i;
}
fn fixture(count: usize, initial: usize, edges: []const Edge, reorder: bool) ![]u8 {
    const original = try base();
    defer a.free(original);
    const prefix_end = std.mem.indexOf(u8, original, "[[states]]").?;
    const initial_state = try std.fmt.allocPrint(a, "initial_state=\"{s}\"", .{names[initial]});
    defer a.free(initial_state);
    const prefix = try std.mem.replaceOwned(u8, a, original[0..prefix_end], "initial_state=\"dawn\"", initial_state);
    // Keep formatter allocations local instead of borrowing temporary buffers.
    defer a.free(prefix);
    const initial_segment = try std.fmt.allocPrint(a, "initial_segment=\"segment-{d}-{s}\"", .{ initial, names[initial] });
    defer a.free(initial_segment);
    const changed = try std.mem.replaceOwned(u8, a, prefix, "initial_segment=\"segment-0-dawn\"", initial_segment);
    defer a.free(changed);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, changed);
    for (0..count) |p| {
        const i = pos(p, count, reorder);
        try append(&out, "[[states]]\nid=\"{s}\"\nselector=\"selector-{d}\"\n\n", .{ names[i], i });
    }
    for (0..count) |p| {
        const i = pos(p, count, reorder);
        try append(&out, "[[selectors]]\nid=\"selector-{d}\"\ncandidates={{first={d},count=1}}\n\n", .{ i, pos(i, count, reorder) });
    }
    for (0..count) |p| {
        const i = pos(p, count, reorder);
        try append(&out, "[[candidates]]\nid=\"candidate-{d}\"\nsegment=\"segment-{d}-{s}\"\n\n", .{ i, i, names[i] });
    }
    for (0..count) |p| {
        const i = pos(p, count, reorder);
        try append(&out, "[[segments]]\nid=\"segment-{d}-{s}\"\nstorage=\"streaming\"\nlayers={{first={d},count=1}}\ncues={{first={d},count=2}}\nloop_end=384000\n\n", .{ i, names[i], p, 2 * p });
    }
    const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
    for (0..count) |p| {
        const i = pos(p, count, reorder);
        try append(&out, "[[layers]]\nid=\"layer-{d}\"\nsegment=\"segment-{d}-{s}\"\nsound=\"sound-{d}-{s}\"\n\n", .{ i, i, names[i], i, stems[i % 4] });
    }
    for (0..count) |p| {
        const i = pos(p, count, reorder);
        try append(&out, "[[cues]]\nid=\"entry-{d}\"\nsegment=\"segment-{d}-{s}\"\nkind=\"entry\"\n\n[[cues]]\nid=\"exit-{d}\"\nsegment=\"segment-{d}-{s}\"\nkind=\"exit\"\ntick=3840\ntail_frames=6000\n\n", .{ i, i, names[i], i, i, names[i] });
    }
    try append(&out, "[[fills]]\nid=\"unused-zero-step\"\nsource_exit=\"exit-{d}\"\ntarget_entry=\"entry-{d}\"\nsteps={{first=0,count=0}}\n\n", .{ count - 1, initial });
    for (0..edges.len) |p| {
        const i = pos(p, edges.len, reorder);
        const edge = edges[i];
        // Paths deliberately retain original order when transitions reverse.
        try append(&out, "[[transitions]]\nid=\"edge-{d}\"\nfrom=\"{s}\"\nto=\"{s}\"\nselector=\"selector-{d}\"\nsource_exit=\"exit-{d}\"\ntarget_entry=\"entry-{d}\"\nsync=\"authored_exit_cue\"\ncompatibility=24\nfade_ticks=240\noverlap_frames=6000\npaths={{first={d},count=1}}\n\n", .{ i, names[edge.from], names[edge.to], edge.to, edge.from, edge.to, i });
    }
    for (edges, 0..) |edge, i| try append(&out, "[[transition_paths]]\nid=\"path-{d}\"\ntransition=\"edge-{d}\"\nsource_exit=\"exit-{d}\"\ntarget_entry=\"entry-{d}\"\n\n", .{ i, i, edge.from, edge.to });
    return rebind(out.items);
}
const policy = bundle.wire.canonical_policy;
const io = std.testing.io;
fn put(comptime T: type, bytes: []u8, index: usize, value: T) void {
    std.mem.writeInt(T, bytes[index..][0..@sizeOf(T)], value, .little);
}
const Sources = struct {
    reads: usize = 0,
    frames: usize = 384000,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, sound: producer.pipeline.compiler.SoundSource, cap: usize) producer.pipeline.media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        if (sound.sound >= 16) return error.InvalidReference;
        const size = 44 + self.frames * 2;
        if (size > cap) return error.ResourceLimitExceeded;
        const bytes = try allocator.alloc(u8, size);
        @memset(bytes, 0);
        @memcpy(bytes[0..4], "RIFF");
        put(u32, bytes, 4, @intCast(size - 8));
        @memcpy(bytes[8..16], "WAVEfmt ");
        put(u32, bytes, 16, 16);
        put(u16, bytes, 20, 1);
        put(u16, bytes, 22, 1);
        put(u32, bytes, 24, 48000);
        put(u32, bytes, 28, 96000);
        put(u16, bytes, 32, 2);
        put(u16, bytes, 34, 16);
        @memcpy(bytes[36..40], "data");
        put(u32, bytes, 40, @intCast(size - 44));
        const frequency: f64 = @floatFromInt(120 + sound.sound * 30);
        for (0..self.frames) |frame| {
            const sample: i16 = @intFromFloat(@sin(2 * std.math.pi * frequency * @as(f64, @floatFromInt(frame)) / 48000.0) * 900);
            put(i16, bytes, 44 + frame * 2, sample);
        }
        self.reads += 1;
        return bytes;
    }
    fn resolver(self: *Sources) producer.pipeline.media.SourceResolver {
        return .{ .context = self, .read = read };
    }
};
const branch = [_]Edge{ .{ .from = 0, .to = 2 }, .{ .from = 1, .to = 0 }, .{ .from = 1, .to = 2 } };

test "ordinary V3 producer rejects fixed sidechain metadata before media reads" {
    const original = try fixture(3, 1, &branch, false);
    defer a.free(original);
    const declared = try std.mem.concat(a, u8, &.{ original, "\n[[author_metadata]]\nid=\"bugu.fixed-sidechain.v1\"\noptional=true\nvalue=\"{}\"\n" });
    defer a.free(declared);
    var parsed = try project.parse(a, declared);
    defer parsed.deinit();
    var sources: Sources = .{};
    var failure: producer.Failure = .{};
    try std.testing.expectError(error.SidechainRequiresExplicitBundle, producer.prepareWithResolver(a, &parsed, policy, null, sources.resolver(), &failure));
    try std.testing.expectEqual(@as(usize, 0), sources.reads);
}
fn changedManifest(input: bundle.Inputs, manifest: *const bundle.Manifest) ![]u8 {
    _ = input;
    return std.json.Stringify.valueAlloc(a, manifest.*, .{});
}
fn rejectManifest(input: bundle.Inputs, manifest: *const bundle.Manifest, expected: anyerror) !void {
    const bytes = try changedManifest(input, manifest);
    defer a.free(bytes);
    var bad = input;
    bad.manifest = bytes;
    try std.testing.expectError(expected, bundle.inspectVerified(a, bad, null));
}
fn write(root: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    const file = try root.createFile(io, name, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

test "V3 explicitly compiles non-cycle three-state branch and retained sixteen-source catalog" {
    const bytes = try fixture(3, 1, &branch, false);
    defer a.free(bytes);
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    var sources: Sources = .{};
    var failure: producer.Failure = .{};
    var prepared = try producer.prepareWithResolver(a, &parsed, policy, "[\"pursuit\",\"dawn\",\"siege\"]", sources.resolver(), &failure);
    defer prepared.deinit();
    try std.testing.expectEqual(@as(usize, 16), sources.reads);
    try std.testing.expectEqualStrings(bytes, parsed.originalSource());
    const actual = try bundle.inspectVerified(a, prepared.inputs(), null);
    try std.testing.expectEqual(@as(usize, 3), actual.graph.state_count);
    try std.testing.expectEqual(@as(usize, 3), actual.graph.edge_count);
    try std.testing.expectEqual(@as(usize, 3), actual.graph.total_track_count);
    try std.testing.expectEqual(@as(usize, 3), actual.route.state_count);
    try std.testing.expectEqual(@as(usize, 2), actual.route.edge_count);
    try std.testing.expectEqual(@as(usize, 4), actual.script.count);
    try std.testing.expectEqual(@as(usize, 16), actual.source_count);
    try std.testing.expectEqual(parsed.sourceAST().tables.states[1].key.id, actual.graph.initial_state_id);
    try std.testing.expect(actual.graph.initial_state_id != actual.graph.edges()[0].from);
    for (actual.sources) |sound| {
        try std.testing.expectEqual(@as(u64, 384000), sound.frames);
        try std.testing.expectEqual(@as(u16, 1), sound.channels);
    }
    // Every payload and bank-derived graph/source identity is independent of the
    // manifest's claims, even if an attacker rewrites a coherent JSON manifest.
    const input = prepared.inputs();
    const tampered = try a.dupe(u8, input.bank);
    defer a.free(tampered);
    tampered[tampered.len - 1] ^= 1;
    var bad = input;
    bad.bank = tampered;
    try std.testing.expectError(error.PayloadMismatch, bundle.inspectVerified(a, bad, null));
    bad = input;
    bad.provenance = "";
    try std.testing.expectError(error.PayloadMismatch, bundle.inspectVerified(a, bad, null));
    var manifest = try bundle.parseManifest(a, input.manifest);
    defer manifest.deinit();
    manifest.value.sources[0].sha256.bytes[0] ^= 1;
    try rejectManifest(input, &manifest.value, error.SourceProvenanceMismatch);
    manifest.value.sources[0].sha256.bytes[0] ^= 1;
    manifest.value.project_sha256.bytes[0] ^= 1;
    try rejectManifest(input, &manifest.value, error.SourceHashMismatch);
    manifest.value.project_sha256.bytes[0] ^= 1;
    @constCast(manifest.value.states)[0].track_count += 1;
    try rejectManifest(input, &manifest.value, error.BankGraphMismatch);
    @constCast(manifest.value.states)[0].track_count -= 1;
    manifest.value.initial_state_id = manifest.value.states[0].id;
    try rejectManifest(input, &manifest.value, error.BankGraphMismatch);
    manifest.value.initial_state_id.value = actual.graph.initial_state_id;
    manifest.value.content_sha256.bytes[0] ^= 1;
    try rejectManifest(input, &manifest.value, error.BankIdentityMismatch);
    manifest.value.content_sha256.bytes[0] ^= 1;
    for ([_][]const u8{ "bugu.sme.scene-bundle/v1", "bugu.sme.scene-bundle/v2", "bugu.sme.scene-bundle/v4" }) |schema| {
        manifest.value.schema = schema;
        try rejectManifest(input, &manifest.value, error.UnsupportedVersion);
    }
    // Ordinary compiler-valid semantics outside V3 must fail even with a
    // freshly serialized bank, rather than waiting for a runtime rejection.
    const state_rows = @constCast(prepared.product.owned.ir.tables.states);
    const saved_hold = state_rows[0].minimum_hold_bars;
    state_rows[0].minimum_hold_bars = 1;
    const expanded_bank = try producer.pipeline.bank.build(a, prepared.product.owned.ir);
    defer a.free(expanded_bank);
    state_rows[0].minimum_hold_bars = saved_hold;
    const Audio = @import("bugu_audio");
    const Bank = @FieldType(Audio.assets.LoadedBank, "compiled_music");
    var expanded: Audio.assets.LoadedBank = .{ .compiled_music = try Bank.load(a, expanded_bank) };
    defer expanded.deinit();
    try std.testing.expectError(error.InvalidSelector, bundle.resolveBank(&expanded, null));
    // Real private fresh-directory publication performs hash readback before
    // rename, and refuses existing outputs rather than replacing prior data.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var status: producer.publication.PublicationStatus = .{};
    try prepared.publish(io, tmp.dir, "bundle", .none, &status);
    try std.testing.expect(status.payload_published);
    try std.testing.expectEqual(@as(?u16, 0o700), status.container_mode_at_acquisition);
    const root = try tmp.dir.openDir(io, "bundle", .{ .follow_symlinks = false });
    defer root.close(io);
    try producer.validateInventory(io, root);
    for (bundle.filenames, [_][]const u8{ input.bank, input.policy, input.script, input.provenance, input.manifest }) |name, expected| {
        const saved = try producer.readFile(a, io, root, name, expected.len);
        defer a.free(saved);
        try std.testing.expectEqualStrings(expected, saved);
    }
    try std.testing.expectError(error.PathAlreadyExists, prepared.publish(io, tmp.dir, "bundle", .none, &status));
}

test "V3 rejects legacy and unknown policies before media and rejects nonexistent route edges" {
    const bytes = try fixture(3, 1, &branch, false);
    defer a.free(bytes);
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    var sources: Sources = .{};
    var failure: producer.Failure = .{};
    for ([_][]const u8{ "scene-author/v1", "scene-author/v2", "scene-author/v4" }) |version| {
        const old = try std.mem.replaceOwned(u8, a, policy, "scene-author/v3", version);
        defer a.free(old);
        try std.testing.expectError(error.UnsupportedVersion, producer.prepareWithResolver(a, &parsed, old, null, sources.resolver(), &failure));
    }
    try std.testing.expectError(error.MissingRouteEdge, producer.prepareWithResolver(a, &parsed, policy, "[\"pursuit\",\"siege\",\"dawn\"]", sources.resolver(), &failure));
    try std.testing.expectError(error.RouteMustStartAtInitial, producer.prepareWithResolver(a, &parsed, policy, "[\"dawn\"]", sources.resolver(), &failure));
    try std.testing.expectEqual(@as(usize, 0), sources.reads);
}

test "V3 exact inventory rejects missing extra directory and linked payloads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.IncompleteBundle, producer.validateInventory(io, tmp.dir));
    for (bundle.filenames[0..4]) |name| try write(tmp.dir, name, "x");
    try std.testing.expectError(error.IncompleteBundle, producer.validateInventory(io, tmp.dir));
    try write(tmp.dir, bundle.manifest_filename, "x");
    try producer.validateInventory(io, tmp.dir);
    try write(tmp.dir, "extra", "x");
    try std.testing.expectError(error.UnexpectedBundleEntry, producer.validateInventory(io, tmp.dir));
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    try directory.dir.createDir(io, bundle.bank_filename, .default_dir);
    try std.testing.expectError(error.UnexpectedBundleEntry, producer.validateInventory(io, directory.dir));
    if (@import("builtin").os.tag != .windows) {
        var linked = std.testing.tmpDir(.{});
        defer linked.cleanup();
        try write(linked.dir, "real", "x");
        try linked.dir.symLink(io, "real", bundle.bank_filename, .{});
        try std.testing.expectError(error.UnexpectedBundleEntry, producer.validateInventory(io, linked.dir));
    }
}

test "V3 reader rejects linked source and exact byte cap violations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(tmp.dir, "real", "1234");
    try std.testing.expectError(error.ResourceLimitExceeded, producer.readFile(a, io, tmp.dir, "real", 3));
    try std.testing.expectError(error.InvalidProjectPath, producer.readFile(a, io, tmp.dir, "../real", 8));
    if (@import("builtin").os.tag != .windows) {
        try tmp.dir.symLink(io, "real", "alias", .{});
        try std.testing.expectError(error.SourceReadFailed, producer.readFile(a, io, tmp.dir, "alias", 8));
    }
}

test "V3 manifest rejects deeply nested arrays within the byte budget" {
    const depth: usize = 14000;
    const bytes = try a.alloc(u8, depth * 2 + 1);
    defer a.free(bytes);
    @memset(bytes[0..depth], '[');
    bytes[depth] = '0';
    @memset(bytes[depth + 1 ..], ']');
    try std.testing.expect(bytes.len < bundle.max_manifest_bytes);
    try std.testing.expectError(error.ManifestDepthExceeded, bundle.parseManifest(a, bytes));
}

test "V3 manifest rejects deeply nested objects within the byte budget" {
    const depth: usize = 10000;
    const prefix = "{\"x\":";
    const bytes = try a.alloc(u8, depth * (prefix.len + 1) + 1);
    defer a.free(bytes);
    for (0..depth) |index| @memcpy(bytes[index * prefix.len ..][0..prefix.len], prefix);
    bytes[depth * prefix.len] = '0';
    @memset(bytes[depth * prefix.len + 1 ..], '}');
    try std.testing.expect(bytes.len < bundle.max_manifest_bytes);
    try std.testing.expectError(error.ManifestDepthExceeded, bundle.parseManifest(a, bytes));
}

test "V3 output directory verification rejects an acquired nonprivate mode" {
    if (comptime !@hasDecl(std.Io.File.Permissions, "fromMode") or !@hasDecl(std.Io.File.Permissions, "toMode")) return error.SkipZigTest;
    const runner = @import("sme-scene-graph-bundle-runner-v3");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // tmpDir may hold an O_PATH handle on Linux, which cannot be used with fchmod.
    const directory = try tmp.dir.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer directory.close(io);
    try directory.setPermissions(io, std.Io.File.Permissions.fromMode(0o755));
    defer directory.setPermissions(io, std.Io.File.Permissions.fromMode(0o700)) catch {};
    try std.testing.expectError(error.AccessDenied, runner.verifyPrivateOutputDirectory(io, directory));
    try directory.setPermissions(io, std.Io.File.Permissions.fromMode(0o700));
    try runner.verifyPrivateOutputDirectory(io, directory);
}

test "explicit Cue bundle derives source ticks compiled frames and script while fixed manifest entry rejects it" {
    const original = try fixture(3, 1, &branch, false);
    defer a.free(original);
    const bytes = try std.mem.replaceOwned(u8, a, original, "tick=3840", "tick=3001");
    defer a.free(bytes);
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    var sources: Sources = .{};
    var failure: producer.Failure = .{};
    if (producer.prepareWithResolver(a, &parsed, policy, null, sources.resolver(), &failure)) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.ExpectedFixedProfileRejection;
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 0), sources.reads);
    var prepared = try producer.prepareWithResolver(a, &parsed, bundle.wire.canonical_cue_policy, "[\"pursuit\",\"dawn\",\"siege\"]", sources.resolver(), &failure);
    defer prepared.deinit();
    try std.testing.expectEqual(@as(usize, 16), sources.reads);
    const actual = try bundle.inspectVerified(a, prepared.inputs(), null);
    try std.testing.expect(actual.cue_exit_timing);
    for (actual.cue_timings[0..actual.graph.state_count]) |timing| try std.testing.expectEqual(@as(u64, 3001), timing.exit_tick);
    try std.testing.expectEqual(@as(u64, 124160), actual.script.actions()[2].at_frame);
    try std.testing.expectError(error.UnsupportedVersion, bundle.parseManifest(a, prepared.manifest));
    var manifest = try bundle.parseManifestSupported(a, prepared.manifest);
    defer manifest.deinit();
    manifest.value.profile = bundle.profile;
    try rejectManifest(prepared.inputs(), &manifest.value, error.PolicyModeMismatch);
}

test "constant tempo bundle after real layout edit authenticates rational compiled timing and rejects legacy readers and mismatches" {
    const original = try fixture(3, 1, &branch, false);
    defer a.free(original);
    const bpm_source = try std.mem.replaceOwned(u8, a, original, "120000", "128000");
    defer a.free(bpm_source);
    const length_source = try std.mem.replaceOwned(u8, a, bpm_source, "384000", "360000");
    defer a.free(length_source);
    const source = try std.mem.replaceOwned(u8, a, length_source, "fade_ticks=240", "fade_ticks=256");
    defer a.free(source);
    const tempo_policy = "{\"schema\":\"bugu.sme.scene-author/v3\",\"profile\":\"bounded-directed-constant-tempo/v1\",\"generator\":\"bugu.sme.graph-constant-tempo-preview/v1\",\"default_route\":\"lowest-edge-id/v1\",\"bpm\":128}";
    var unpositioned = try project.parse(a, source);
    defer unpositioned.deinit();
    const layout = @import("sme-author-graph-layout-edit-v3");
    const positioned = try layout.candidate(a, &unpositioned, tempo_policy, .{
        .expected_source_sha256 = bundle.wire.exactBytesHash(source),
        .expected_policy_sha256 = bundle.wire.exactBytesHash(tempo_policy),
    }, .{ .state = "pursuit", .x = 321, .y = 456 }, project.source_byte_limit, null);
    defer a.free(positioned);
    var parsed = try project.parse(a, positioned);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(unpositioned.compilerSource(), parsed.compilerSource());
    var positions = try layout.parse(a, &parsed);
    defer positions.deinit();
    try std.testing.expectEqual(@as(usize, 1), positions.value.positions.len);
    try std.testing.expectEqual(@as(u16, 321), positions.value.positions[0].x);
    var sources: Sources = .{ .frames = 360000 };
    var failure: producer.Failure = .{};
    var prepared = try producer.prepareWithResolver(a, &parsed, tempo_policy, "[\"pursuit\",\"dawn\",\"siege\"]", sources.resolver(), &failure);
    defer prepared.deinit();
    try std.testing.expectEqual(@as(usize, 16), sources.reads);
    const actual = try bundle.inspectVerified(a, prepared.inputs(), null);
    try std.testing.expectEqual(@as(u32, 128), actual.constant_tempo.?.bpm);
    try std.testing.expectEqual(@as(u64, 90000), actual.constant_tempo.?.bar_frames);
    for (actual.sources) |sound| try std.testing.expectEqual(@as(u64, 360000), sound.frames);
    try std.testing.expectError(error.UnsupportedVersion, bundle.parseManifest(a, prepared.manifest));
    const audio = @import("bugu_audio");
    const Bank = @FieldType(audio.assets.LoadedBank, "compiled_music");
    var loaded: audio.assets.LoadedBank = .{ .compiled_music = try Bank.load(a, prepared.inputs().bank) };
    defer loaded.deinit();
    try std.testing.expectError(error.UnsupportedCapability, bundle.resolveBank(&loaded, null));
    try std.testing.expectError(error.UnsupportedCapability, bundle.resolveBankWithCueTiming(&loaded, true, null));
    try std.testing.expectError(error.UnsupportedCapability, bundle.resolveBankConstantTempo(&loaded, 150, null));
    var manifest = try bundle.parseManifestSupported(a, prepared.manifest);
    defer manifest.deinit();
    manifest.value.constant_tempo.?.bar_frames += 1;
    try rejectManifest(prepared.inputs(), &manifest.value, error.InvalidConstantTempoFacts);
    manifest.value.constant_tempo = try bundle.wire.constant_tempo.facts(150);
    try rejectManifest(prepared.inputs(), &manifest.value, error.PolicyModeMismatch);
    manifest.value.constant_tempo = null;
    try rejectManifest(prepared.inputs(), &manifest.value, error.MissingConstantTempoFacts);
    // Same non-120 source cannot acquire legacy authority, even before I/O.
    sources.reads = 0;
    if (producer.prepareWithResolver(a, &parsed, policy, null, sources.resolver(), &failure)) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.ExpectedFixedProfileRejection;
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 0), sources.reads);
}

test "fixed 6/8 bundle validates real meter grid and rejects legacy admission" {
    const original = try fixture(3, 1, &branch, false);
    defer a.free(original);
    const shorter = try std.mem.replaceOwned(u8, a, original, "384000", "288000");
    defer a.free(shorter);
    const loop = try std.mem.replaceOwned(u8, a, shorter, "15360", "11520");
    defer a.free(loop);
    const exits = try std.mem.replaceOwned(u8, a, loop, "tick=3840", "tick=2880");
    defer a.free(exits);
    const grouped = try std.mem.replaceOwned(u8, a, exits, "numerator=4\ndenominator=4", "numerator=6\ndenominator=8\ngroups={first=0,count=2}\n\n[[beat_groups]]\nid=\"fixed-meter-group-a\"\nvalue=3\n\n[[beat_groups]]\nid=\"fixed-meter-group-b\"\nvalue=3");
    defer a.free(grouped);
    const selected = "{\"schema\":\"bugu.sme.scene-author/v3\",\"profile\":\"bounded-directed-fixed-meter/v1\",\"generator\":\"bugu.sme.graph-fixed-meter-preview/v1\",\"default_route\":\"lowest-edge-id/v1\",\"bpm\":120,\"bpm_unit\":\"quarter\",\"meter_numerator\":6,\"meter_denominator\":8,\"beat_groups\":[3,3]}";
    var parsed = try project.parse(a, grouped);
    defer parsed.deinit();
    var sources: Sources = .{ .frames = 288000 };
    var failure: producer.Failure = .{};
    var prepared = try producer.prepareWithResolver(a, &parsed, selected, "[\"pursuit\",\"dawn\",\"siege\"]", sources.resolver(), &failure);
    defer prepared.deinit();
    const actual = try bundle.inspectVerified(a, prepared.inputs(), null);
    try std.testing.expect(actual.constant_tempo == null and actual.fixed_meter != null);
    try std.testing.expectEqual(@as(u64, 72000), actual.fixed_meter.?.bar_frames);
    try std.testing.expectError(error.UnsupportedVersion, bundle.parseManifest(a, prepared.manifest));
    const audio = @import("bugu_audio");
    const Bank = @FieldType(audio.assets.LoadedBank, "compiled_music");
    var loaded: audio.assets.LoadedBank = .{ .compiled_music = try Bank.load(a, prepared.inputs().bank) };
    defer loaded.deinit();
    try std.testing.expectError(error.UnsupportedCapability, bundle.resolveBank(&loaded, null));
    try std.testing.expectError(error.UnsupportedCapability, bundle.resolveBankWithCueTiming(&loaded, true, null));
    try std.testing.expectError(error.UnsupportedCapability, bundle.resolveBankConstantTempo(&loaded, 120, null));
    var manifest = try bundle.parseManifestSupported(a, prepared.manifest);
    defer manifest.deinit();
    manifest.value.fixed_meter.?.beat_groups = .{ 2, 4 };
    try rejectManifest(prepared.inputs(), &manifest.value, error.InvalidFixedMeterFacts);
    manifest.value.fixed_meter = null;
    try rejectManifest(prepared.inputs(), &manifest.value, error.MissingFixedMeterFacts);
}
