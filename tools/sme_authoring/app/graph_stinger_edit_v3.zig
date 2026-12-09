//! Source-only V3 overlay author metadata transaction. Uses the existing
//! Project parser and Document history; compiler source is kept byte-identical.
const std = @import("std");
const root_module = @import("root");
const constant_tempo_stinger_v1 = @import("sme-author-graph-role").constant_tempo_stinger_v1;
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const edit = @import("sme-author-source-edit");
const edge = @import("sme-author-graph-edge-edit-v3");
const graph = @import("sme-author-graph-source-v3");
const wire = @import("sme-scene-graph-artifact-v3");
pub const overlay = @import("sme-stinger-overlay-source-v1");
pub const metadata_id = "bugu.stinger-overlay.v1";
pub const Request = edge.Request;
pub const Diagnostic = edge.Diagnostic;
pub const Action = struct { definition: []const u8 };
fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
pub fn validateAction(action: Action) !void {
    if (action.definition.len == 0 or action.definition.len > overlay.max_document_bytes) return error.InvalidOverlayDocument;
}
pub fn parse(a: std.mem.Allocator, parsed: *const project.Project) !?overlay.Definition {
    for (parsed.metadata()) |entry| if (same(entry.id, metadata_id)) return try overlay.parse(a, entry.value);
    return null;
}
fn trim(bytes: []const u8) []const u8 {
    return std.mem.trim(u8, bytes, " \t\r");
}
fn visible(line: []const u8) []const u8 {
    var quote: u8 = 0;
    var escaped = false;
    for (line, 0..) |byte, index| {
        if (quote != 0) {
            if (escaped) escaped = false else if (byte == '\\' and quote == '"') escaped = true else if (byte == quote) quote = 0;
        } else if (byte == '"' or byte == '\'') quote = byte else if (byte == '#') return line[0..index];
    }
    return line;
}
fn isMetadataHeader(line: []const u8) bool {
    const value = trim(visible(line));
    return value.len >= 4 and std.mem.startsWith(u8, value, "[[") and std.mem.endsWith(u8, value, "]]") and same(trim(value[2 .. value.len - 2]), "author_metadata");
}
fn metadataMatches(a: std.mem.Allocator, seed: []const u8, record: []const u8) !bool {
    // Let the sole project parser decode arbitrary supported ID quoting and
    // escapes. The span scanner never implements a second TOML value parser.
    const bytes = try std.mem.concat(a, u8, &.{ seed, record });
    defer a.free(bytes);
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    if (parsed.metadata().len != 1) return error.InvalidAuthorMetadata;
    return same(parsed.metadata()[0].id, metadata_id);
}
fn metadataSpan(a: std.mem.Allocator, parsed: *const project.Project) !?edit.Span {
    var exists = false;
    for (parsed.metadata()) |entry| if (same(entry.id, metadata_id)) {
        exists = true;
    };
    if (!exists) return null;
    var seed = try project.new(a, .{});
    defer seed.deinit();
    const bytes = parsed.originalSource();
    var start: ?usize = null;
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const clean = trim(visible(line));
        if (clean.len != 0 and clean[0] == '[') {
            if (start) |begin| if (try metadataMatches(a, seed.compilerSource(), bytes[begin..offset])) return .{ .start = begin, .end = offset };
            start = if (isMetadataHeader(line)) offset else null;
        }
        offset += line.len + @intFromBool(offset + line.len < bytes.len);
    }
    if (start) |begin| if (try metadataMatches(a, seed.compilerSource(), bytes[begin..])) return .{ .start = begin, .end = bytes.len };
    return error.InvalidAuthorMetadata;
}
fn valueSpan(bytes: []const u8, span: edit.Span) !edit.Span {
    var offset = span.start;
    var lines = std.mem.splitScalar(u8, bytes[span.start..span.end], '\n');
    while (lines.next()) |line| {
        const clean = trim(visible(line));
        if (std.mem.indexOfScalar(u8, clean, '=')) |equals| if (same(trim(clean[0..equals]), "value")) {
            const literal = trim(clean[equals + 1 ..]);
            const start = offset + (@intFromPtr(literal.ptr) - @intFromPtr(line.ptr));
            return .{ .start = start, .end = start + literal.len };
        };
        offset += line.len + @intFromBool(offset + line.len < span.end);
    }
    return error.InvalidAuthorMetadata;
}
pub fn candidate(a: std.mem.Allocator, supplied: *const project.Project, policy: []const u8, request: Request, action: Action, capacity: usize, diagnostic_out: ?*Diagnostic) ![]u8 {
    var local: Diagnostic = .{};
    const diagnostic = diagnostic_out orelse &local;
    diagnostic.* = .{};
    if (!same(&request.expected_source_sha256, &edge.digest(supplied.originalSource()))) return error.StaleGraphSource;
    if (!same(&request.expected_policy_sha256, &edge.digest(policy))) return error.StaleGraphPolicy;
    const selected = try wire.Policy.parseSupported(a, policy);
    if (selected.fixed_meter_6_8) return error.UnsupportedFixedMeterOperation;
    if (selected.constant_bpm != null and !constant_tempo_stinger_v1) return error.UnsupportedConstantTempoOperation;
    if (selected.cue_exit_timing) return error.UnsupportedOverlayProfile;
    try validateAction(action);
    const definition = try overlay.parse(a, action.definition);
    var before = try project.parseDiagnosed(a, supplied.originalSource(), &diagnostic.source);
    defer before.deinit();
    _ = try graph.profileSupported(before.sourceAST(), selected, &diagnostic.graph);
    const previous = try parse(a, &before);
    if (constant_tempo_stinger_v1) {
        if (selected.constant_bpm == null) return error.UnsupportedOverlayProfile;
        var protected = previous orelse return error.MissingOverlayMetadata;
        for (before.metadata()) |entry| if (same(entry.id, "bugu.fixed-sidechain.v1")) return error.UnsupportedOverlayProfile;
        protected.stinger_id = definition.stinger_id;
        protected.sync = definition.sync;
        if (!std.meta.eql(protected, definition)) return error.ProtectedOverlayMediaChanged;
    }
    for (before.metadata()) |entry| if (same(entry.id, metadata_id) and same(entry.value, action.definition)) return error.UnchangedOverlayDefinition;
    const literal = try edge.quoted(a, action.definition);
    defer a.free(literal);
    const original = before.originalSource();
    const span = try metadataSpan(a, &before);
    const newline = if (std.mem.indexOf(u8, original, "\r\n") != null) "\r\n" else "\n";
    const added = if (span == null) try std.fmt.allocPrint(a, "{s}[[author_metadata]]{s}id = \"{s}\"{s}optional = true{s}value = {s}{s}", .{ if (original.len != 0 and original[original.len - 1] != '\n') newline else "", newline, metadata_id, newline, newline, literal, newline }) else null;
    defer if (added) |text| a.free(text);
    var changes = [_]edge.Splice{.{ .span = if (span) |present| try valueSpan(original, present) else .{ .start = original.len, .end = original.len }, .text = added orelse literal }};
    const text = try edge.spliceSource(a, original, &changes, capacity);
    errdefer a.free(text);
    var after = try project.parseDiagnosed(a, text, &diagnostic.source);
    defer after.deinit();
    if (!same(before.compilerSource(), after.compilerSource())) return error.InvalidOverlaySourceChange;
    for (before.metadata()) |entry| {
        if (same(entry.id, metadata_id)) continue;
        const preserved = for (after.metadata()) |other| {
            if (same(entry.id, other.id)) break other.value;
        } else return error.InvalidOverlaySourceChange;
        if (!same(entry.value, preserved)) return error.InvalidOverlaySourceChange;
    }
    if (after.metadata().len != before.metadata().len + @intFromBool(span == null)) return error.InvalidOverlaySourceChange;
    const actual = (try parse(a, &after)) orelse return error.InvalidOverlaySourceChange;
    if (!std.meta.eql(actual, definition)) return error.InvalidOverlaySourceChange;
    return text;
}
pub fn apply(a: std.mem.Allocator, doc: *work.Document, revision: u64, policy: []const u8, request: Request, action: Action, capacity: usize, diagnostic_out: ?*Diagnostic) !bool {
    if (doc.revision != revision) return error.StaleRevision;
    var local: Diagnostic = .{};
    const diagnostic = diagnostic_out orelse &local;
    var parsed = try doc.snapshot(a, &diagnostic.source);
    defer parsed.deinit();
    const text = try candidate(a, &parsed, policy, request, action, @min(capacity, doc.limits.source_bytes), diagnostic);
    defer a.free(text);
    return doc.replace(revision, text);
}

/// Separate native media operation. Never used by set_stinger_overlay. The
/// caller owns captured-media validation and the fresh-history publication.
pub fn replacementCandidate(a: std.mem.Allocator, before: *const project.Project, audio_sha256: overlay.Digest, frames: u32, capacity: usize) ![]u8 {
    if (!(if (@hasDecl(root_module, "constant_tempo_stinger_media_replace_v1")) root_module.constant_tempo_stinger_media_replace_v1 else false)) return error.UnsupportedStingerMediaReplacement;
    const previous = (try parse(a, before)) orelse return error.MissingOverlayMetadata;
    if (frames == 0 or frames > overlay.max_frames) return error.InvalidOverlayFrames;
    const old_bytes = for (before.metadata()) |entry| {
        if (same(entry.id, metadata_id)) break entry.value;
    } else return error.MissingOverlayMetadata;
    var value = try std.json.parseFromSlice(std.json.Value, a, old_bytes, .{});
    defer value.deinit();
    const hex = std.fmt.bytesToHex(audio_sha256, .lower);
    value.value.object.getPtr("audio_sha256").?.* = .{ .string = &hex };
    value.value.object.getPtr("frames").?.* = .{ .integer = frames };
    const encoded = try std.json.Stringify.valueAlloc(a, value.value, .{});
    defer a.free(encoded);
    const literal = try edge.quoted(a, encoded);
    defer a.free(literal);
    const span = (try metadataSpan(a, before)) orelse return error.MissingOverlayMetadata;
    var changes = [_]edge.Splice{.{ .span = try valueSpan(before.originalSource(), span), .text = literal }};
    const text = try edge.spliceSource(a, before.originalSource(), &changes, capacity);
    errdefer a.free(text);
    var after = try project.parse(a, text);
    defer after.deinit();
    if (!same(before.compilerSource(), after.compilerSource()) or before.metadata().len != after.metadata().len) return error.InvalidOverlaySourceChange;
    for (before.metadata()) |entry| {
        if (same(entry.id, metadata_id)) continue;
        const preserved = for (after.metadata()) |other| {
            if (same(entry.id, other.id)) break other.value;
        } else return error.InvalidOverlaySourceChange;
        if (!same(entry.value, preserved)) return error.InvalidOverlaySourceChange;
    }
    var expected = previous;
    expected.audio_sha256 = audio_sha256;
    expected.frames = frames;
    if (!std.meta.eql(expected, (try parse(a, &after)) orelse return error.InvalidOverlaySourceChange)) return error.InvalidOverlaySourceChange;
    return text;
}

/// Independent initial-attachment candidate. Not a metadata-edit action and
/// never enables a new transition in either existing author role.
pub fn attachmentCandidate(a: std.mem.Allocator, before: *const project.Project, definition_bytes: []const u8, capacity: usize) ![]u8 {
    if (!(if (@hasDecl(root_module, "constant_tempo_stinger_attach_v1")) root_module.constant_tempo_stinger_attach_v1 else false) or !constant_tempo_stinger_v1) return error.UnsupportedStingerAttachment;
    for (before.metadata()) |entry| if (same(entry.id, metadata_id) or same(entry.id, "bugu.fixed-sidechain.v1")) return error.ExistingCompositionNotSupported;
    const definition = try overlay.parse(a, definition_bytes);
    const literal = try edge.quoted(a, definition_bytes);
    defer a.free(literal);
    const original = before.originalSource();
    const newline = if (std.mem.indexOf(u8, original, "\r\n") != null) "\r\n" else "\n";
    const suffix = try std.fmt.allocPrint(a, "{s}[[author_metadata]]{s}id = \"{s}\"{s}optional = true{s}value = {s}{s}", .{ if (original.len != 0 and original[original.len - 1] != '\n') newline else "", newline, metadata_id, newline, newline, literal, newline });
    defer a.free(suffix);
    if (original.len > capacity or suffix.len > capacity - original.len) return error.ResourceLimitExceeded;
    const text = try std.mem.concat(a, u8, &.{ original, suffix });
    errdefer a.free(text);
    var after = try project.parse(a, text);
    defer after.deinit();
    if (!same(before.compilerSource(), after.compilerSource()) or after.metadata().len != before.metadata().len + 1) return error.InvalidOverlaySourceChange;
    for (before.metadata(), after.metadata()[0..before.metadata().len]) |old, next| {
        if (!same(old.id, next.id) or !same(old.value, next.value)) return error.InvalidOverlaySourceChange;
    }
    if (!std.meta.eql(definition, (try parse(a, &after)) orelse return error.InvalidOverlaySourceChange)) return error.InvalidOverlaySourceChange;
    return text;
}
