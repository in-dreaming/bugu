//! Fresh-project ingestion. Captured source bytes are the bytes validated and
//! published. No alternate codec, source grammar, bank format or in-place save.
const std = @import("std");
const project = @import("sme-author-project");
const pipeline = @import("sme-author-pipeline");
const importer = @import("sme-import");
const publication = @import("sme-author-publication");
pub const source_analysis = @import("sme-media-analysis");
const compiler = pipeline.compiler;
const s = compiler.schema;

pub const AssetInput = struct {
    id: []const u8,
    /// Destination path in the canonical project's audio/ namespace.
    destination: []const u8,
    /// Caller-selected resolver path; never copied into author metadata/reports.
    source: []const u8,
    import: importer.Options = .{},
    marker_targets: []const pipeline.media.MarkerTarget = &.{},
    /// Preserve authored source-frame options/bindings unless a typed caller
    /// explicitly requests a reset. Conflicting second options fail closed.
    inherit_declared_options: bool = true,
};
pub const Asset = struct { path: []const u8, bytes: []const u8 };
pub const Fault = enum { none, reserve, asset_write, asset_sync, manifest, publish };
pub const PublicationStatus = publication.PublicationStatus;
pub const Prepared = struct {
    arena: std.heap.ArenaAllocator,
    document: project.Project,
    analysis: pipeline.Product,
    assets: []const Asset,
    pub fn deinit(self: *Prepared) void {
        self.analysis.deinit();
        self.document.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
    /// Caller owns trusted reservation authority until the private container
    /// handle is acquired, then excludes concurrent mutation of its internals.
    /// mkdir/open is not atomic authority acquisition. Top-name replacement
    /// after acquisition cannot redirect payload publication or cleanup.
    /// The outer container is retained, never removed through a mutable name.
    pub fn publish(self: *const Prepared, io: std.Io, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *PublicationStatus) !void {
        return publishAssets(&self.document, self.assets, io, parent, name, fault, status);
    }
};

// Both import modes and preview use the same handle-bound publisher. This
// adapter owns only the project payload, never the mutable container name.
const PayloadWriter = struct {
    document: *const project.Project,
    assets: []const Asset,
    fault: Fault,
    fn write(context: *anyopaque, io: std.Io, root: std.Io.Dir) anyerror!void {
        const self: *const PayloadWriter = @ptrCast(@alignCast(context));
        try root.createDir(io, "audio", .default_dir);
        try root.createDir(io, "markers", .default_dir);
        for (self.assets) |asset| try writeAsset(io, root, asset, self.fault);
        try writeAsset(io, root, .{ .path = ".gitignore", .bytes = "/.sme-recovery/\n" }, .none);
        if (self.fault == .manifest) return error.InjectedImportOutputFailure;
        try self.document.write(io, root, .create_new);
    }
};
fn publishAssets(document: *const project.Project, assets: []const Asset, io: std.Io, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *PublicationStatus) !void {
    var writer: PayloadWriter = .{ .document = document, .assets = assets, .fault = fault };
    publication.publish(io, parent, name, .{ .context = &writer, .write = PayloadWriter.write }, switch (fault) {
        .reserve => .reserve,
        .publish => .publish,
        else => .none,
    }, status) catch |err| switch (err) {
        error.InjectedPublicationFailure => return error.InjectedImportOutputFailure,
        else => return err,
    };
}

const Captured = struct {
    assets: []const Asset,
    fn read(context: *anyopaque, allocator: std.mem.Allocator, source: compiler.SoundSource, limit: usize) pipeline.media.Error![]u8 {
        const self: *const Captured = @ptrCast(@alignCast(context));
        for (self.assets) |asset| if (std.mem.eql(u8, asset.path, source.path)) {
            if (asset.bytes.len > limit) return error.ResourceLimitExceeded;
            return allocator.dupe(u8, asset.bytes);
        };
        return error.SourceReadFailed;
    }
};

/// Shared read-only capture and immutable source editing. The public caller
/// then chooses its explicit arranged or pre-arrangement analysis product.
/// Both retain the same original bytes for analysis and later publication.
const OwnedCapture = struct {
    arena: std.heap.ArenaAllocator,
    document: project.Project,
    assets: []const Asset,
    fn deinit(self: *OwnedCapture) void {
        self.document.deinit();
        self.arena.deinit();
    }
};
fn captureDocument(allocator: std.mem.Allocator, input: *const project.Project, original: pipeline.media.SourceResolver, incoming: pipeline.media.SourceResolver, selections: []const AssetInput, options: pipeline.Options, failure: *pipeline.Failure) !OwnedCapture {
    failure.* = .{ .stage = .source_edit };
    if (selections.len == 0) return error.MissingField;
    if (selections.len > options.limits.sounds or selections.len > 4096) return error.ResourceLimitExceeded;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var assets: std.ArrayList(Asset) = .empty;
    const edits = try a.alloc(project.SoundImportEdit, selections.len);
    var selected: std.StringHashMap(void) = .init(a);
    for (selections) |selection| {
        try project.validateRelativePath(selection.destination, .audio);
        if ((try selected.getOrPut(selection.id)).found_existing) return error.DuplicateField;
    }
    var total_source: usize = 0;
    // Retain only referenced unchanged assets; never enumerate host/recovery
    // directories or accidentally copy unrelated files into the new project.
    for (input.sourceAST().sound_sources) |source| {
        const id = try authorId(input.sourceAST(), .sounds, source.sound);
        if (selected.contains(id)) continue;
        if (findAsset(assets.items, source.path) != null) continue;
        failure.* = .{ .stage = .media, .sound_id = input.sourceAST().tables.sounds[source.sound].key.id };
        const bytes = try capture(a, original, source, options.limits.source_bytes, options.limits.source_bytes, &total_source);
        try assets.append(a, .{ .path = try a.dupe(u8, source.path), .bytes = bytes });
    }
    for (selections, edits) |selection, *edit| {
        failure.* = .{ .stage = .source_edit };
        if (findAsset(assets.items, selection.destination) != null) return error.DuplicateField;
        failure.* = .{ .stage = .media, .sound_id = if (input.sourceAST().lookup(.sounds, selection.id)) |index| input.sourceAST().tables.sounds[index].key.id else null };
        var selected_options: pipeline.media.SoundOptions = .{ .sound = 0, .import = selection.import, .marker_targets = selection.marker_targets };
        if (selection.inherit_declared_options) {
            if (input.sourceAST().lookup(.sounds, selection.id)) |index| {
                for (input.sourceAST().sound_sources) |existing| if (existing.sound == index) {
                    if (existing.import) |declaration| selected_options = try pipeline.media.sourceOptions(a, declaration, selected_options);
                    break;
                };
            }
        }
        const bytes = try capture(a, incoming, .{ .sound = 0, .path = selection.source }, options.limits.source_bytes, selected_options.import.limits.encoded_bytes, &total_source);
        // This is the official importer, solely to obtain original-frame
        // metadata and measured declarations. The chosen analysis entry below
        // owns its explicit stage gates; capture grants no build qualification.
        var audio = if (std.mem.startsWith(u8, bytes, "RIFF"))
            try importer.importWav(allocator, bytes, selected_options.import)
        else if (std.mem.startsWith(u8, bytes, "OggS"))
            try importer.importOpus(allocator, bytes, selected_options.import)
        else
            return error.UnsupportedSourceFormat;
        defer audio.deinit();
        if (selected_options.marker_targets.len > audio.markers.len) return error.InvalidReference;
        const markers = try a.alloc(compiler.SourceMarker, audio.markers.len);
        var used: usize = 0;
        for (audio.markers, markers) |marker, *out| {
            out.* = .{ .id = marker.id, .kind = if (marker.kind == .cue) .cue else .anchor, .source_frame = marker.source_frame };
            for (selected_options.marker_targets) |binding| if (binding.id == marker.id) {
                if (out.target != s.none) return error.DuplicateField;
                out.target = switch (binding.target) {
                    .cue => |value| if (marker.kind == .cue) value else return error.InvalidReference,
                    .anchor => |value| if (marker.kind == .anchor) value else return error.InvalidReference,
                };
                used += 1;
            };
        }
        if (used != selected_options.marker_targets.len) return error.InvalidReference;
        edit.* = .{
            .id = selection.id,
            .source = selection.destination,
            .import = .{
                .source_hash = audio.report.source_hash,
                .source_rate_hz = audio.report.source_rate_hz,
                .source_layout = audio.report.layout,
                .source_channel_mask = audio.report.channel_mask,
                .markers = markers,
                .loop = if (audio.report.source_loop) |loop| .{ .start = loop.start, .end = loop.end, .play_count = loop.play_count } else null,
            },
            .new_format = if (input.sourceAST().lookup(.sounds, selection.id) == null) .{ .layout = audio.layout, .channels = audio.channels, .channel_mask = audio.report.channel_mask } else null,
        };
        try assets.append(a, .{ .path = try a.dupe(u8, selection.destination), .bytes = bytes });
    }
    failure.* = .{ .stage = .source_edit };
    var document = try project.editSoundImports(allocator, input, edits);
    errdefer document.deinit();
    return .{ .arena = arena, .document = document, .assets = try assets.toOwnedSlice(a) };
}
pub fn prepare(allocator: std.mem.Allocator, input: *const project.Project, original: pipeline.media.SourceResolver, incoming: pipeline.media.SourceResolver, selections: []const AssetInput, options: pipeline.Options, failure: *pipeline.Failure) !Prepared {
    var capture_owned = try captureDocument(allocator, input, original, incoming, selections, options, failure);
    errdefer capture_owned.deinit();
    var captured: Captured = .{ .assets = capture_owned.assets };
    const analysis = try pipeline.importMedia(allocator, &capture_owned.document, .{ .context = &captured, .read = Captured.read }, options, failure);
    return .{ .arena = capture_owned.arena, .document = capture_owned.document, .analysis = analysis, .assets = capture_owned.assets };
}

pub const PreArrangementOptions = struct {
    limits: pipeline.media.Limits = .{},
    policy: source_analysis.quality.QualityPolicyV1 = .{},
};
pub const AnalyzedSource = struct { sound_id: u64, analysis: source_analysis.OwnedSourceAnalysis };
pub const PreparedPreArrangement = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    document: project.Project,
    assets: []const Asset,
    analyses: []AnalyzedSource,
    pub fn deinit(self: *PreparedPreArrangement) void {
        for (self.analyses) |*item| item.analysis.deinit();
        self.allocator.free(self.analyses);
        self.document.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn publish(self: *const PreparedPreArrangement, io: std.Io, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *PublicationStatus) !void {
        return publishAssets(&self.document, self.assets, io, parent, name, fault, status);
    }
    /// Bounded deterministic preliminary report. It does not serialize PCM,
    /// source paths, optional author metadata, storage or compiled-bank hashes.
    pub fn renderReport(self: *const PreparedPreArrangement, buffer: []u8) ![]const u8 {
        var source_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(self.document.canonicalSource(), &source_hash, .{});
        const hex = std.fmt.bytesToHex(source_hash, .lower);
        var writer = std.Io.Writer.fixed(buffer[0..@min(buffer.len, pipeline.reports.max_bytes)]);
        try std.json.Stringify.value(.{
            .schema_version = @as(u32, 1),
            .scope = "pre_arrangement",
            .canonical_source_sha256 = @as([]const u8, &hex),
            .normalized_source_quality_checked = true,
            .segment_alignment_checked = false,
            .segment_loop_quality_checked = false,
            .storage_decided = false,
            .encoded_media_checked = false,
            .domain_validated = false,
            .bank_validated = false,
            .runtime_previewed = false,
            .sources = SourceViews{ .items = self.analyses },
        }, .{ .whitespace = .indent_2 }, &writer);
        try writer.writeByte('\n');
        return writer.buffered();
    }
};

const SourceViews = struct {
    items: []const AnalyzedSource,
    pub fn jsonStringify(self: SourceViews, j: anytype) !void {
        try j.beginArray();
        for (self.items) |*item| try j.write(.{ .sound_id = item.sound_id, .analysis = item.analysis.view() });
        try j.endArray();
    }
};

/// Explicitly weaker source-stage product, never an implicit fallback from the
/// arranged Pipeline. There is no bank IR, storage decision or producer proof.
pub fn preparePreArrangement(allocator: std.mem.Allocator, input: *const project.Project, original: pipeline.media.SourceResolver, incoming: pipeline.media.SourceResolver, selections: []const AssetInput, options: PreArrangementOptions, failure: *pipeline.Failure) !PreparedPreArrangement {
    failure.* = .{ .stage = .source_edit };
    const maximum: pipeline.media.Limits = .{};
    inline for (std.meta.fields(pipeline.media.Limits)) |field| {
        const value = @field(options.limits, field.name);
        if (value == 0 or value > @field(maximum, field.name)) return error.ResourceLimitExceeded;
    }
    var capture_owned = try captureDocument(allocator, input, original, incoming, selections, .{ .limits = options.limits }, failure);
    errdefer capture_owned.deinit();
    const ast = capture_owned.document.sourceAST();
    if (ast.sound_sources.len != ast.tables.sounds.len) return error.MissingField;
    if (ast.tables.sounds.len > options.limits.sounds) return error.ResourceLimitExceeded;
    if (ast.metadata.profile >= ast.tables.platforms.len) return error.InvalidReference;
    const profile_hash = ast.tables.platforms[ast.metadata.profile].profile_hash;
    const analyses = try allocator.alloc(AnalyzedSource, ast.sound_sources.len);
    errdefer allocator.free(analyses);
    var count: usize = 0;
    errdefer for (analyses[0..count]) |*item| item.analysis.deinit();
    var total_samples: usize = 0;
    const scratch = capture_owned.arena.allocator();
    for (ast.sound_sources, analyses) |source, *result| {
        const sound_id = ast.tables.sounds[source.sound].key.id;
        failure.* = .{ .stage = .media, .sound_id = sound_id };
        const asset_index = findAsset(capture_owned.assets, source.path) orelse return error.SourceReadFailed;
        if (source.import) |declaration| {
            var original_hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(capture_owned.assets[asset_index].bytes, &original_hash, .{});
            if (!std.mem.eql(u8, &declaration.source_hash, &original_hash)) {
                failure.source_expectation = .{ .sound_id = sound_id, .field = .source_hash };
                return error.SourceExpectationMismatch;
            }
        }
        var sound_options: pipeline.media.SoundOptions = .{ .sound = source.sound, .policy = options.policy };
        if (source.import) |declaration| sound_options = try pipeline.media.sourceOptions(scratch, declaration, sound_options);
        if (total_samples == options.limits.normalized_samples) return error.ResourceLimitExceeded;
        sound_options.import.limits.normalized_samples = @min(sound_options.import.limits.normalized_samples, options.limits.normalized_samples - total_samples);
        var failed_report: ?source_analysis.quality.Report = null;
        var analysis = source_analysis.analyzeOriginal(allocator, capture_owned.assets[asset_index].bytes, .{
            .import = sound_options.import,
            .policy = sound_options.policy,
            .profile_hash = profile_hash,
        }, &failed_report) catch |err| {
            failure.quality_report = failed_report;
            return err;
        };
        errdefer analysis.deinit();
        if (source.import) |declaration| {
            const actual = analysis.audio.report;
            const mismatch: ?pipeline.media.SourceExpectationField = if (!std.mem.eql(u8, &declaration.source_hash, &actual.source_hash))
                .source_hash
            else if (declaration.source_rate_hz != actual.source_rate_hz)
                .source_rate_hz
            else if (declaration.source_layout != actual.layout)
                .source_layout
            else if (declaration.source_channel_mask != actual.channel_mask)
                .source_channel_mask
            else
                null;
            if (mismatch) |field| {
                failure.source_expectation = .{ .sound_id = sound_id, .field = field };
                return error.SourceExpectationMismatch;
            }
        }
        total_samples += analysis.audio.samples.len;
        result.* = .{ .sound_id = sound_id, .analysis = analysis };
        count += 1;
    }
    return .{ .allocator = allocator, .arena = capture_owned.arena, .document = capture_owned.document, .assets = capture_owned.assets, .analyses = analyses };
}
fn capture(a: std.mem.Allocator, resolver: pipeline.media.SourceResolver, source: compiler.SoundSource, maximum: usize, asset_maximum: usize, total: *usize) ![]u8 {
    if (maximum == 0 or maximum > (pipeline.media.Limits{}).source_bytes or total.* >= maximum) return error.ResourceLimitExceeded;
    const remaining = @min(maximum - total.*, asset_maximum);
    if (remaining == 0) return error.ResourceLimitExceeded;
    const bytes = try resolver.read(resolver.context, a, source, remaining);
    if (bytes.len == 0 or bytes.len > remaining) return error.ResourceLimitExceeded;
    total.* += bytes.len;
    return bytes;
}
fn findAsset(assets: []const Asset, path: []const u8) ?usize {
    for (assets, 0..) |asset, i| if (std.mem.eql(u8, asset.path, path)) return i;
    return null;
}
fn authorId(ast: *const compiler.SourceAST, table: s.Table, index: u32) ![]const u8 {
    for (ast.authors) |author| if (author.table == table and author.index == index) return author.id;
    return error.InvalidReference;
}
fn writeAsset(io: std.Io, root: std.Io.Dir, asset: Asset, fault: Fault) !void {
    var parts = std.mem.splitScalar(u8, asset.path, '/');
    var current = root;
    var owned = false;
    defer if (owned) current.close(io);
    var part = parts.next().?;
    while (parts.next()) |next| {
        current.createDir(io, part, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const child = try current.openDir(io, part, .{ .follow_symlinks = false });
        if (owned) current.close(io);
        current = child;
        owned = true;
        part = next;
    }
    const file = try current.createFile(io, part, .{ .exclusive = true });
    defer file.close(io);
    if (fault == .asset_write) return error.InjectedImportOutputFailure;
    try file.writeStreamingAll(io, asset.bytes);
    if (fault == .asset_sync) return error.InjectedImportOutputFailure;
    try file.sync(io);
}
