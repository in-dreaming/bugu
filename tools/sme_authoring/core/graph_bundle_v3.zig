//! Explicit V3 compiler entry. Exact source bytes and policy are checked before
//! ordinary media import/quality/domain passes. No legacy pipeline is relaxed.
const std = @import("std");
const audio = @import("bugu_audio");
const stinger_source = @import("sme-stinger-overlay-source-v1");
const project = @import("sme-author-project");
pub const pipeline = @import("sme-author-pipeline");
pub const shared = @import("sme-scene-graph-bundle-v3");
pub const source = @import("sme-author-graph-source-v3");
pub const preview = @import("sme-author-graph-preview-v3");
pub const publication = @import("sme-author-publication");
pub const Fault = enum { none, reserve, file_write, file_sync, publish };
pub const Failure = struct { stage: enum { input, source, route, compile, contract, publish } = .input, detail: shared.Diagnostic = .{}, source: source.Diagnostic = .{}, compiler: pipeline.Failure = .{} };
pub fn readFile(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, path: []const u8, cap: usize) ![]u8 {
    if (!shared.validatePath(path)) return error.InvalidProjectPath;
    var directory: pipeline.media.DirectoryResolver = .{ .io = io, .dir = root };
    const resolver = directory.resolver();
    return resolver.read(resolver.context, a, .{ .sound = 0, .path = path }, cap);
}
const Capture = struct {
    canonical_frames: ?u64 = null,
    underlying: pipeline.media.SourceResolver,
    input: *const project.Project,
    entries: [16]shared.SourceProvenance = undefined,
    count: usize = 0,
    total: usize = 0,
    fn read(raw: *anyopaque, a: std.mem.Allocator, snd: pipeline.compiler.SoundSource, cap: usize) pipeline.media.Error![]u8 {
        const self: *Capture = @ptrCast(@alignCast(raw));
        // A dedicated pipeline reparses its own Project and destroys it before
        // manifest assembly. Never retain snd.path from that temporary AST.
        // Bind by sound index and equal path to the outer checked Project,
        // which remains alive through encodeManifest and final verification.
        const stable_path = stable: {
            var found: ?[]const u8 = null;
            for (self.input.sourceAST().sound_sources) |source_entry| if (source_entry.sound == snd.sound) {
                if (found != null or !std.mem.eql(u8, source_entry.path, snd.path)) return error.InvalidReference;
                found = source_entry.path;
            };
            break :stable found orelse return error.InvalidReference;
        };
        const bytes = try self.underlying.read(self.underlying.context, a, snd, cap);
        errdefer a.free(bytes);
        if (self.canonical_frames) |frames| {
            if (frames == 288000) shared.wire.constant_tempo.validateFixedMeterWav(bytes, frames) catch return error.InvalidSource else shared.wire.constant_tempo.validateWav(bytes, frames) catch return error.InvalidSource;
        }
        const hash = shared.Hash.of(bytes);
        const sounds = self.input.sourceAST().tables.sounds;
        if (snd.sound >= sounds.len) return error.InvalidReference;
        const id = sounds[snd.sound].key.id;
        for (self.entries[0..self.count]) |entry| {
            const same = std.mem.eql(u8, entry.path, snd.path);
            if (same and (entry.bytes != bytes.len or !entry.sha256.eql(hash))) return error.SourceReadFailed;
            if (entry.sound_id.value == id) {
                if (!same) return error.SourceReadFailed;
                return bytes;
            }
        }
        if (self.count == 16 or bytes.len > shared.max_bank_bytes - self.total) return error.ResourceLimitExceeded;
        self.entries[self.count] = .{ .sound_id = .{ .value = id }, .path = stable_path, .bytes = bytes.len, .sha256 = hash };
        self.count += 1;
        self.total += bytes.len;
        return bytes;
    }
};
/// Route input is deliberately author names, not arbitrary numeric IDs. It is
/// bounded before resolving against this same exact-byte source projection.
pub fn parseRoute(a: std.mem.Allocator, bytes: []const u8, projection: *const source.Projection) !shared.core.Route {
    if (bytes.len == 0 or bytes.len > 4096) return error.ByteBudgetExceeded;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .duplicate_field_behavior = .@"error", .allocate = .alloc_always });
    defer parsed.deinit();
    if (parsed.value != .array or parsed.value.array.items.len == 0 or parsed.value.array.items.len > shared.core.max_route_states) return error.InvalidRouteStateCount;
    var ids: [9]u64 = undefined;
    for (parsed.value.array.items, 0..) |item, i| {
        if (item != .string) return error.AuthorIdStringRequired;
        var found = false;
        for (projection.states[0..projection.state_count]) |state| if (std.mem.eql(u8, state.author_id.slice(), item.string)) {
            ids[i] = state.state_id;
            found = true;
            break;
        };
        if (!found) return error.UnknownRouteStateId;
    }
    return projection.graph.route(ids[0..parsed.value.array.items.len], null);
}
pub const Summary = struct {
    schema: []const u8 = "bugu.sme.scene-author-result/v3",
    scope: []const u8 = "compiled_bundle_integrity_not_runtime_admission",
    bank_sha256: shared.Hash,
    policy_sha256: shared.Hash,
    script_sha256: shared.Hash,
    preview_provenance_sha256: shared.Hash,
    manifest_sha256: shared.Hash,
    state_count: usize,
    edge_count: usize,
    route_state_count: usize,
    route_edge_count: usize,
    bank_bytes: usize,
};
pub const Bundle = struct {
    /// Inner composition bytes are not independently publishable/render-qualified.
    /// This mutable API marker prevents accidental publication; it is not an
    /// unforgeable capability. Authority comes from entry-point validation and
    /// the future independent outer package verifier, never this field.
    publication_scope: enum { ordinary, fixed_sidechain_inner, constant_tempo_stinger_inner, constant_tempo_stinger_sidechain_inner } = .ordinary,
    allocator: std.mem.Allocator,
    product: pipeline.Product,
    policy: []u8,
    script: []u8,
    provenance: []u8,
    manifest: []u8,
    resolved: shared.Resolved,
    pub fn deinit(self: *Bundle) void {
        self.product.deinit();
        self.allocator.free(self.policy);
        self.allocator.free(self.script);
        self.allocator.free(self.provenance);
        self.allocator.free(self.manifest);
        self.* = undefined;
    }
    pub fn inputs(self: *const Bundle) shared.Inputs {
        return .{ .bank = self.product.bytes.?, .policy = self.policy, .script = self.script, .provenance = self.provenance, .manifest = self.manifest };
    }
    pub fn summary(self: *const Bundle) Summary {
        return .{ .bank_sha256 = shared.Hash.of(self.product.bytes.?), .policy_sha256 = shared.Hash.of(self.policy), .script_sha256 = shared.Hash.of(self.script), .preview_provenance_sha256 = shared.Hash.of(self.provenance), .manifest_sha256 = shared.Hash.of(self.manifest), .state_count = self.resolved.graph.state_count, .edge_count = self.resolved.graph.edge_count, .route_state_count = self.resolved.route.state_count, .route_edge_count = self.resolved.route.edge_count, .bank_bytes = self.product.bytes.?.len };
    }
    pub fn publish(self: *const Bundle, io: std.Io, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *publication.PublicationStatus) !void {
        if (self.publication_scope == .constant_tempo_stinger_inner) return error.ConstantTempoStingerRequiresExplicitBundle;
        if (self.publication_scope != .ordinary) return error.SidechainRequiresExplicitBundle;
        var writer: Writer = .{ .bundle = self, .fault = fault };
        try publication.publish(io, parent, name, .{ .context = &writer, .write = Writer.write }, switch (fault) {
            .reserve => .reserve,
            .publish => .publish,
            else => .none,
        }, status);
    }
};
const Writer = struct {
    bundle: *const Bundle,
    fault: Fault,
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *Writer = @ptrCast(@alignCast(raw));
        const b = self.bundle;
        const values = [_][]const u8{ b.product.bytes.?, b.policy, b.script, b.provenance, b.manifest };
        for (shared.filenames, values) |name, bytes| {
            const file = try root.createFile(io, name, .{ .exclusive = true });
            defer file.close(io);
            if (self.fault == .file_write) return error.InjectedGraphOutputFailure;
            try file.writeStreamingAll(io, bytes);
            if (self.fault == .file_sync) return error.InjectedGraphOutputFailure;
            try file.sync(io);
            // Read the held private payload back before publication, using the
            // same bounded no-follow reader as the independent consumer path.
            const reread = try readFile(b.allocator, io, root, name, bytes.len);
            defer b.allocator.free(reread);
            if (!shared.Hash.of(bytes).eql(shared.Hash.of(reread))) return error.OutputHashMismatch;
        }
        try validateInventory(io, root);
    }
};
/// Explicit V3 only: legacy retained media stays at 384000 frames; the new
/// constant-tempo policy supplies its validated exact duration. All remain real
/// 48 kHz sources, with unchanged scanning, encoding and quality gates.
fn pipelineOptions(input: *const project.Project, constant_bpm: ?u32, fixed_meter: bool, loop_frames: u64, storage: *[16]pipeline.media.SoundOptions) !pipeline.Options {
    if (input.sourceAST().tables.sounds.len != 16) return error.InvalidGraphSourceV3;
    for (storage, 0..) |*option, i| option.* = .{ .sound = @intCast(i), .unarranged_streaming_library = constant_bpm == null and !fixed_meter, .fixed_meter_library = fixed_meter, .constant_tempo_library = if (constant_bpm) |bpm| .{ .bpm = try pipeline.media.ConstantTempoBpm.fromBpm(bpm), .loop_frames = loop_frames } else null };
    for (input.sourceAST().sound_sources) |snd| {
        // A declarative source_import retains its own strict source hash and
        // loop. For undeclared media the explicit V3 profile supplies the loop.
        if (snd.import == null) storage[snd.sound].import.loop = .{ .start = 0, .end = loop_frames };
    }
    return .{ .sound_options = storage };
}
pub fn prepareWithResolver(a: std.mem.Allocator, input: *const project.Project, policy_bytes: []const u8, route_bytes: ?[]const u8, resolver: pipeline.media.SourceResolver, failure: *Failure) !Bundle {
    failure.* = .{ .stage = .source };
    // Never compile an AST that became detached from the project digest.
    var checked = try project.parse(a, input.originalSource());
    defer checked.deinit();
    // Ordinary producer API callers receive the same fail-closed boundary as
    // CLI callers. A future composition producer needs its own validated path.
    for (checked.metadata()) |entry| if (std.mem.eql(u8, entry.id, "bugu.fixed-sidechain.v1")) return error.SidechainRequiresExplicitBundle;
    return prepareChecked(a, &checked, policy_bytes, route_bytes, resolver, failure, null, false, null);
}
/// This produces only the inner compilation used by author Save and a future
/// independent composition package. Bundle.publish rejects this result.
/// No public caller-supplied proof or flag authorizes the private compile path.
pub fn prepareFixedSidechainWithResolver(a: std.mem.Allocator, input: pipeline.fixed_sidechain.Inputs, route_bytes: ?[]const u8, resolver: pipeline.media.SourceResolver, failure: *Failure) !Bundle {
    failure.* = .{ .stage = .source };
    var checked = try pipeline.fixed_sidechain.validate(a, input);
    defer checked.deinit();
    return prepareChecked(a, &checked, input.policy, route_bytes, resolver, failure, input, false, null);
}
pub const ConstantTempoStingerInputs = struct { source: []const u8, policy: []const u8, overlay: []const u8, audio: []const u8 };
/// Validated inner compilation only. Generic publication and all old preparation
/// entries remain closed. The original source bytes are never stripped/rebound.
pub fn prepareConstantTempoStingerWithResolver(a: std.mem.Allocator, input: ConstantTempoStingerInputs, route_bytes: ?[]const u8, resolver: pipeline.media.SourceResolver, failure: *Failure) !Bundle {
    failure.* = .{ .stage = .source };
    var checked = try project.parse(a, input.source);
    defer checked.deinit();
    const policy = try shared.wire.Policy.parseSupported(a, input.policy);
    if (policy.constant_bpm == null or policy.cue_exit_timing) return error.UnsupportedOverlayProfile;
    var found = false;
    for (checked.metadata()) |entry| {
        if (std.mem.eql(u8, entry.id, "bugu.fixed-sidechain.v1")) return error.SidechainRequiresExplicitBundle;
        if (std.mem.eql(u8, entry.id, "bugu.stinger-overlay.v1")) {
            if (found or !std.mem.eql(u8, entry.value, input.overlay)) return error.OverlayMetadataMismatch;
            found = true;
        }
    }
    if (!found) return error.MissingOverlayMetadata;
    const definition = try stinger_source.parse(a, input.overlay);
    const pcm = try stinger_source.decode(a, &definition, input.audio);
    a.free(pcm);
    return prepareChecked(a, &checked, input.policy, route_bytes, resolver, failure, null, true, null);
}
pub fn prepareConstantTempoStingerSidechainWithResolver(a: std.mem.Allocator, input: pipeline.constant_tempo_sidechain.Inputs, route_bytes: ?[]const u8, resolver: pipeline.media.SourceResolver, failure: *Failure) !Bundle {
    failure.* = .{ .stage = .source };
    var checked = try pipeline.constant_tempo_sidechain.validate(a, input);
    defer checked.deinit();
    return prepareChecked(a, &checked, input.policy, route_bytes, resolver, failure, null, false, input);
}
fn prepareChecked(a: std.mem.Allocator, checked: *const project.Project, policy_bytes: []const u8, route_bytes: ?[]const u8, resolver: pipeline.media.SourceResolver, failure: *Failure, composition: ?pipeline.fixed_sidechain.Inputs, constant_stinger: bool, tempo_sidechain: ?pipeline.constant_tempo_sidechain.Inputs) !Bundle {
    const policy = try shared.wire.Policy.parseSupported(a, policy_bytes);
    if ((policy.constant_bpm != null or policy.fixed_meter_6_8) and !constant_stinger and tempo_sidechain == null) for (checked.metadata()) |entry| {
        if (std.mem.eql(u8, entry.id, "bugu.stinger-overlay.v1") or std.mem.eql(u8, entry.id, "bugu.fixed-sidechain.v1")) return error.UnsupportedConstantTempoOperation;
    };
    const projection = try source.profileSupported(checked.sourceAST(), policy, &failure.source);
    failure.stage = .route;
    const route = if (route_bytes) |bytes| try parseRoute(a, bytes, &projection) else projection.graph.defaultRoute().route;
    const prepared = try preview.prepare(a, checked, policy.bytes(), .{ .expected_source_sha256 = preview.digest(checked.originalSource()), .expected_policy_sha256 = policy.hash(), .route_state_ids = route.states() }, &failure.source);
    var capture: Capture = .{ .underlying = resolver, .input = checked, .canonical_frames = if (policy.constant_bpm != null or policy.fixed_meter_6_8) projection.states[0].loop_end else null };
    var options: [16]pipeline.media.SoundOptions = undefined;
    failure.stage = .compile;
    // The dedicated pipeline independently repeats validation from raw bytes.
    var product = if (tempo_sidechain) |input|
        try pipeline.buildConstantTempoStingerSidechain(a, input, .{ .context = &capture, .read = Capture.read }, try pipelineOptions(checked, policy.constant_bpm, policy.fixed_meter_6_8, projection.states[0].loop_end, &options), &failure.compiler)
    else if (composition) |input|
        try pipeline.buildFixedSidechain(a, input, .{ .context = &capture, .read = Capture.read }, try pipelineOptions(checked, policy.constant_bpm, policy.fixed_meter_6_8, projection.states[0].loop_end, &options), &failure.compiler)
    else
        try pipeline.build(a, checked, .{ .context = &capture, .read = Capture.read }, try pipelineOptions(checked, policy.constant_bpm, policy.fixed_meter_6_8, projection.states[0].loop_end, &options), &failure.compiler);
    errdefer product.deinit();
    if (product.bytes.?.len > shared.max_bank_bytes or capture.count != 16) return error.ResourceLimitExceeded;
    failure.stage = .contract;
    const Bank = @FieldType(audio.assets.LoadedBank, "compiled_music");
    var loaded: audio.assets.LoadedBank = .{ .compiled_music = try Bank.load(a, product.bytes.?) };
    defer loaded.deinit();
    const resolved = try shared.resolveBankSupported(&loaded, &policy, &failure.detail);
    // Compare semantic graph, not ordering or raw struct padding.
    if (!projection.graph.semanticSnapshot().eql(&resolved.graph.semanticSnapshot())) return error.CompiledGraphMismatch;
    for (projection.states[0..projection.state_count]) |state| {
        const compiled_exit = if (policy.fixed_meter_6_8) @as(u64, 72000) else if (policy.constant_bpm) |bpm| (try shared.wire.constant_tempo.facts(bpm)).bar_frames else try shared.wire.cue_timing.stateExit(resolved.cue_timings[0..resolved.graph.state_count], state.state_id);
        if (compiled_exit != state.exit_frame) return error.CompiledCueTimingMismatch;
    }
    const policy_copy = try a.dupe(u8, policy.bytes());
    errdefer a.free(policy_copy);
    const script_copy = try a.dupe(u8, prepared.artifact.script.bytes());
    errdefer a.free(script_copy);
    const provenance_copy = try a.dupe(u8, prepared.artifact.provenance.bytes());
    errdefer a.free(provenance_copy);
    const bytes: shared.Inputs = .{ .bank = product.bytes.?, .policy = policy_copy, .script = script_copy, .provenance = provenance_copy, .manifest = "" };
    const manifest = try shared.encodeManifest(a, &resolved, bytes, prepared.source_sha256, capture.entries);
    errdefer a.free(manifest);
    const verified = try shared.inspectVerified(a, .{ .bank = bytes.bank, .policy = bytes.policy, .script = bytes.script, .provenance = bytes.provenance, .manifest = manifest }, &failure.detail);
    return .{ .publication_scope = if (tempo_sidechain != null) .constant_tempo_stinger_sidechain_inner else if (constant_stinger) .constant_tempo_stinger_inner else if (composition != null) .fixed_sidechain_inner else .ordinary, .allocator = a, .product = product, .policy = policy_copy, .script = script_copy, .provenance = provenance_copy, .manifest = manifest, .resolved = verified };
}
pub fn prepare(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, input: *const project.Project, policy_path: []const u8, route_path: ?[]const u8, failure: *Failure) !Bundle {
    const policy = try readFile(a, io, root, policy_path, shared.wire.max_policy_bytes);
    defer a.free(policy);
    const route = if (route_path) |path| try readFile(a, io, root, path, 4096) else null;
    defer if (route) |r| a.free(r);
    var directory: pipeline.media.DirectoryResolver = .{ .io = io, .dir = root };
    return prepareWithResolver(a, input, policy, route, directory.resolver(), failure);
}
pub fn validateInventory(io: std.Io, root: std.Io.Dir) !void {
    var dir = try root.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    var it = dir.iterate();
    var seen: u8 = 0;
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) return error.UnexpectedBundleEntry;
        var found = false;
        for (shared.filenames, 0..) |name, i| if (std.mem.eql(u8, name, entry.name)) {
            const bit = @as(u8, 1) << @as(u3, @intCast(i));
            if (seen & bit != 0) return error.UnexpectedBundleEntry;
            seen |= bit;
            found = true;
            break;
        };
        if (!found) return error.UnexpectedBundleEntry;
    }
    if (seen != 31) return error.IncompleteBundle;
}
/// Recheck every protected input through held no-follow handles immediately
/// before publication. A compiled snapshot is not permission to publish after
/// the original source, policy, route or any retained media changed meanwhile.
pub fn verifyProjectInputs(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, prepared: *const Bundle, policy_path: []const u8, route_path: ?[]const u8) !void {
    var manifest = try shared.parseManifestSupported(a, prepared.manifest);
    defer manifest.deinit();
    const source_bytes = try readFile(a, io, root, project.manifest_name, project.source_byte_limit);
    defer a.free(source_bytes);
    if (!manifest.value.project_sha256.eql(shared.Hash.of(source_bytes))) return error.ProtectedSourceChanged;
    const policy_bytes = try readFile(a, io, root, policy_path, shared.wire.max_policy_bytes);
    defer a.free(policy_bytes);
    if (!std.mem.eql(u8, policy_bytes, prepared.policy)) return error.ProtectedPolicyChanged;
    if (route_path) |path| {
        const route_bytes = try readFile(a, io, root, path, 4096);
        defer a.free(route_bytes);
        var parsed = try project.parse(a, source_bytes);
        defer parsed.deinit();
        const policy = try shared.wire.Policy.parseSupported(a, policy_bytes);
        const projection = try source.profileSupported(parsed.sourceAST(), policy, null);
        const route = try parseRoute(a, route_bytes, &projection);
        if (!std.mem.eql(u64, route.states(), prepared.resolved.route.states()) or !std.mem.eql(u64, route.edges(), prepared.resolved.route.edges())) return error.ProtectedRouteChanged;
    }
    for (manifest.value.sources) |media| {
        const bytes = try readFile(a, io, root, media.path, @intCast(media.bytes));
        defer a.free(bytes);
        if (bytes.len != media.bytes or !media.sha256.eql(shared.Hash.of(bytes))) return error.ProtectedMediaChanged;
    }
}

test "composition capture retains outer project path beyond temporary parser lifetime" {
    const a = std.testing.allocator;
    const Read = struct {
        fn bytes(_: *anyopaque, allocator: std.mem.Allocator, _: pipeline.compiler.SoundSource, _: usize) pipeline.media.Error![]u8 {
            return allocator.dupe(u8, "fixture encoded bytes");
        }
    };
    // Focused lifetime test only: Capture reads just these initialized fields.
    // This synthetic Project is not used as compiler validation evidence.
    const outer_path = try a.dupe(u8, "audio/stem.wav");
    defer a.free(outer_path);
    const temporary_path = try a.dupe(u8, outer_path);
    defer a.free(temporary_path);
    var outer: project.Project = undefined;
    const sources = [_]pipeline.compiler.SoundSource{.{ .sound = 0, .path = outer_path }};
    var sounds: [1]pipeline.compiler.schema.Sound = undefined;
    sounds[0].key.id = 7;
    outer.ast.sound_sources = &sources;
    outer.ast.tables.sounds = &sounds;
    var context: u8 = 0;
    var capture: Capture = .{ .input = &outer, .underlying = .{ .context = &context, .read = Read.bytes } };
    const bytes = try Capture.read(&capture, a, .{ .sound = 0, .path = temporary_path }, 64);
    defer a.free(bytes);
    try std.testing.expect(capture.entries[0].path.ptr == outer_path.ptr);
    // Destroy the temporary spelling, as parser teardown would invalidate it.
    @memset(temporary_path, 'x');
    try std.testing.expectEqualStrings("audio/stem.wav", capture.entries[0].path);
    try std.testing.expectError(error.InvalidReference, Capture.read(&capture, a, .{ .sound = 0, .path = "audio/foreign.wav" }, 64));
}
