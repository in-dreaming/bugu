//! Shared, synchronous authoring orchestration. Uses the existing media producer,
//! registered source-bound domain passes and normal bank builder/loader only.
//! No source grammar, media algorithm, domain validator or runtime lives here.
const std = @import("std");
const project = @import("sme-author-project");
pub const authored_scene = @import("sme-author-authored-scene-validation-v1");
pub const constant_tempo_sidechain = @import("sme-author-constant-tempo-stinger-sidechain-validation-v1");
pub const fixed_sidechain = @import("sme-author-fixed-sidechain-validation-v1");
pub const compiler = @import("sme-compiler");
pub const bank = compiler.bank;
pub const media = @import("sme-media-pipeline");
pub const quality = @import("sme-audio-quality");
pub const reports = @import("reports.zig");
const s = bank.schema;

pub const Stage = enum { registry, source_edit, media, domain, serialize, inspect, publish };
/// First failing stage and real public identity, never a guessed field/location.
/// A failed quality gate retains the actual owned-by-value scanner result.
pub const Failure = struct {
    stage: Stage = .registry,
    sound_id: ?u64 = null,
    quality_report: ?quality.Report = null,
    storage_conflict: ?media.ConflictDiagnostic = null,
    source_expectation: ?media.SourceExpectationDiagnostic = null,
};
pub const Options = struct {
    sound_options: []const media.SoundOptions = &.{},
    limits: media.Limits = .{},
    seek_interval_frames: u32 = 48_000,
    target_chunk_bytes: u32 = 256 * 1024,
    quality_observer: ?media.QualityObserver = null,
};
pub const Product = struct {
    owned: compiler.OwnedIR,
    bytes: ?[]u8 = null,
    source_hash: s.Hash,
    /// Only available after actual bank serialization. This differs from both
    /// the canonical source hash and the bank's embedded content hash.
    artifact_hash: ?s.Hash = null,
    pub fn deinit(self: *Product) void {
        if (self.bytes) |bytes| self.owned.arena.child_allocator.free(bytes);
        self.owned.deinit();
        self.* = undefined;
    }
    pub fn report(self: *const Product) reports.View {
        return .{
            .scope = if (self.bytes != null) .compiled else .media,
            .metadata = self.owned.ir.metadata,
            .tables = self.owned.ir.tables,
            .source_hash = self.source_hash,
            .artifact_hash = self.artifact_hash,
            .content_hash = if (self.bytes) |bytes| bytes[s.hash_offset..][0..32].* else null,
            .bank_bytes = if (self.bytes) |bytes| bytes.len else null,
            .storage_decisions = self.owned.storage_decisions,
        };
    }
};
fn hash(bytes: []const u8) s.Hash {
    var value: s.Hash = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &value, .{});
    return value;
}

/// Install only actual required producers, preserving Registry's own required-
/// pass gate. In particular, no legacy sidechain/acoustic producer exists here.
/// The separate bus_graph extension uses its genuine TASK013 producer.
pub fn registry(metadata: s.Metadata) compiler.CompileError!compiler.Registry {
    var result: compiler.Registry = .{};
    const bits = metadata.required_capabilities;
    if (bits & s.bit(.tempo) != 0) try @import("sme-tempo").install(&result);
    if (bits & s.bit(.logic) != 0) try @import("sme-logic-compiler").install(&result);
    if (bits & s.bit(.selection) != 0) try @import("sme-selection-compiler").install(&result);
    if (bits & s.bit(.transitions) != 0) try @import("sme-transition-compiler").install(&result);
    if (bits & s.bit(.curves) != 0) try @import("sme-curve-compiler").install(&result);
    if (bits & s.bit(.bus_graph) != 0) {
        try @import("sme-bus-graph-compiler").install(&result);
    } else if (bits & s.bit(.bus) != 0) try @import("sme-bus-compiler").install(&result);
    return result;
}

const Session = struct {
    ast: *const compiler.SourceAST,
    resolver: media.SourceResolver,
    observer: ?media.QualityObserver,
    failure: *Failure,
    conflict: media.ConflictDiagnostic = .{ .sound_id = 0, .first_segment_id = 0, .second_segment_id = 0 },
    pipeline: media.Pipeline,
    source_expectation: ?media.SourceExpectationDiagnostic = null,
    fn read(context: *anyopaque, allocator: std.mem.Allocator, source: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Session = @ptrCast(@alignCast(context));
        // Identity is retained only if this exact read fails. Successful reads
        // must not attach a stale sound to a later layout/domain failure.
        return self.resolver.read(self.resolver.context, allocator, source, limit) catch |err| {
            self.failure.sound_id = self.ast.tables.sounds[source.sound].key.id;
            return err;
        };
    }
    fn observe(context: *anyopaque, id: u64, report: quality.Report) void {
        const self: *Session = @ptrCast(@alignCast(context));
        if (report.requirePassed()) |_| {} else |_| {
            self.failure.sound_id = id;
            self.failure.quality_report = report;
        }
        if (self.observer) |observer| observer.report(observer.context, id, report);
    }
    fn produce(context: *anyopaque, allocator: std.mem.Allocator, ast: *const compiler.SourceAST) compiler.CompileError!compiler.OwnedIR {
        const self: *Session = @ptrCast(@alignCast(context));
        self.failure.* = .{ .stage = .media };
        const owned = self.pipeline.compile(allocator, ast) catch |err| {
            if (self.source_expectation) |expectation| {
                self.failure.sound_id = expectation.sound_id;
                self.failure.source_expectation = expectation;
            }
            if (err == error.InvalidStorageDecision and self.conflict.sound_id != 0) self.failure.storage_conflict = self.conflict;
            return err;
        };
        self.failure.* = .{ .stage = .domain };
        return owned;
    }
    fn bind(self: *Session) void {
        self.pipeline.resolver = .{ .context = self, .read = read };
        self.pipeline.quality_observer = .{ .context = self, .report = observe };
        self.pipeline.storage_conflict = &self.conflict;
        self.pipeline.source_expectation = &self.source_expectation;
    }
};

/// Read-only media import/quality/storage analysis. Success is explicitly not a
/// domain-validated/compiled bank. No project source or media files are changed.
fn rejectCallerAuthoredFrames(options: Options) compiler.CompileError!void {
    // Only buildAuthoredScene computes this option from validated literal tempo.
    for (options.sound_options) |option| if (option.authored_timing_library_frames != null) return error.InvalidStorageDecision;
}
pub fn importMedia(allocator: std.mem.Allocator, input: *const project.Project, resolver: media.SourceResolver, options: Options, failure: *Failure) compiler.CompileError!Product {
    failure.* = .{ .stage = .media };
    try rejectCallerAuthoredFrames(options);
    if (input.sourceAST().sound_sources.len == 0) return error.MissingRequiredTable;
    var session = makeSession(input, resolver, options, failure);
    session.bind();
    const owned = try Session.produce(&session, allocator, input.sourceAST());
    return .{ .owned = owned, .source_hash = hash(input.canonicalSource()) };
}
/// The shared validation and build gate: the real producer, all declared real
/// passes, source-bound validators, bank validation and deterministic serializer.
/// validate calls this same function and discards bytes; it does not publish.
pub const BuildError = compiler.CompileError || error{SidechainRequiresExplicitBundle};
pub fn build(allocator: std.mem.Allocator, input: *const project.Project, resolver: media.SourceResolver, options: Options, failure: *Failure) BuildError!Product {
    failure.* = .{};
    try rejectCallerAuthoredFrames(options);
    // Optional author metadata may be preserved by source-only editing, but
    // ordinary bank/preview publication must not silently omit declared DSP.
    for (input.metadata()) |entry| if (std.mem.eql(u8, entry.id, "bugu.fixed-sidechain.v1")) return error.SidechainRequiresExplicitBundle;
    return compileChecked(allocator, input, resolver, options, failure);
}
/// Explicit source-publication compilation only. Revalidate original project,
/// both exact declarations, fixed flat V3 profile and the retained WAV before
/// invoking the same real media/domain/serializer path. No bool/token bypass.
pub fn buildFixedSidechain(allocator: std.mem.Allocator, input: fixed_sidechain.Inputs, resolver: media.SourceResolver, options: Options, failure: *Failure) !Product {
    failure.* = .{};
    try rejectCallerAuthoredFrames(options);
    var checked = try fixed_sidechain.validate(allocator, input);
    defer checked.deinit();
    return compileChecked(allocator, &checked, resolver, options, failure);
}
/// Separate validated constant-tempo composition, never a generic bypass.
pub fn buildConstantTempoStingerSidechain(allocator: std.mem.Allocator, input: constant_tempo_sidechain.Inputs, resolver: media.SourceResolver, options: Options, failure: *Failure) !Product {
    failure.* = .{};
    try rejectCallerAuthoredFrames(options);
    var checked = try constant_tempo_sidechain.validate(allocator, input);
    defer checked.deinit();
    return compileChecked(allocator, &checked, resolver, options, failure);
}
/// Unified raw-source boundary. Recompute timing before supplying media options;
/// caller-provided frame descriptors never grant compilation authority.
pub fn buildAuthoredScene(allocator: std.mem.Allocator, input: authored_scene.Inputs, resolver: media.SourceResolver, failure: *Failure) !Product {
    failure.* = .{};
    var checked = try authored_scene.validate(allocator, input);
    defer checked.deinit();
    const config = try authored_scene.Policy.parse(allocator, input.policy);
    const projected = try authored_scene.source.projectTiming(allocator, checked.sourceAST(), config, null);
    var options: [16]media.SoundOptions = undefined;
    for (&options, 0..) |*option, i| option.* = .{ .sound = @intCast(i), .authored_timing_library_frames = projected.loop_frames };
    for (checked.sourceAST().sound_sources) |snd| {
        // Pipeline.withSourceOptions owns the one source-declaration lowering.
        // Pre-lowering here would feed an already populated loop back into its
        // intentional caller/source conflict gate. Only declaration-free media
        // receives the validated source-derived default loop at this boundary.
        if (snd.import == null) options[snd.sound].import.loop = .{ .start = 0, .end = projected.loop_frames };
    }
    return compileChecked(allocator, &checked, resolver, .{ .sound_options = &options }, failure);
}
fn compileChecked(allocator: std.mem.Allocator, input: *const project.Project, resolver: media.SourceResolver, options: Options, failure: *Failure) compiler.CompileError!Product {
    var registered = try registry(input.sourceAST().metadata);
    var session = makeSession(input, resolver, options, failure);
    session.bind();
    try registered.registerMediaProviderContext(.{ .context = &session, .compile = Session.produce });
    var owned = try registered.compileAST(allocator, input.sourceAST());
    errdefer owned.deinit();
    failure.* = .{ .stage = .serialize };
    const bytes = try bank.build(allocator, owned.ir);
    return .{ .owned = owned, .bytes = bytes, .source_hash = hash(input.canonicalSource()), .artifact_hash = hash(bytes) };
}
fn makeSession(input: *const project.Project, resolver: media.SourceResolver, options: Options, failure: *Failure) Session {
    return .{
        .ast = input.sourceAST(),
        .resolver = resolver,
        .observer = options.quality_observer,
        .failure = failure,
        .pipeline = .{ .resolver = resolver, .sound_options = options.sound_options, .limits = options.limits, .seek_interval_frames = options.seek_interval_frames, .target_chunk_bytes = options.target_chunk_bytes },
    };
}
/// Ordinary consumer load, not an alternative parser or robustness audit.
pub fn inspect(allocator: std.mem.Allocator, bytes: []const u8) !bank.MusicBank {
    return bank.MusicBank.load(allocator, bytes);
}
pub fn inspectReport(loaded: *const bank.MusicBank, bytes: []const u8) reports.View {
    return .{ .scope = .inspected, .metadata = loaded.metadata, .tables = loaded.tables, .artifact_hash = hash(bytes), .content_hash = loaded.content_hash, .bank_bytes = bytes.len };
}
