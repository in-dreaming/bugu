//! Source-only V3 sidechain author metadata transaction. Uses the existing
//! Project parser and Document history; compiler source is kept byte-identical.
//! Requires an existing valid authored Stinger and fixed non-Cue V3 scene.
//! Metadata validation does not decode media, qualify runtime, or enable Save.
const std = @import("std");
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const edit = @import("sme-author-source-edit");
const edge = @import("sme-author-graph-edge-edit-v3");
const graph = @import("sme-author-graph-source-v3");
const wire = @import("sme-scene-graph-artifact-v3");
const stinger = @import("sme-author-graph-stinger-edit-v3");
pub const sidechain = @import("sme-fixed-sidechain-source-v1");
pub const metadata_id = sidechain.metadata_id;
pub const Request = edge.Request;
pub const Diagnostic = edge.Diagnostic;
pub const Action = struct { definition: []const u8 };
fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
pub fn validateAction(action: Action) !void {
    if (action.definition.len == 0 or action.definition.len > sidechain.max_document_bytes) return error.InvalidFixedSidechainDocument;
}
pub fn parse(a: std.mem.Allocator, parsed: *const project.Project) !?sidechain.Definition {
    for (parsed.metadata()) |entry| if (same(entry.id, metadata_id)) {
        const definition = try sidechain.parse(a, entry.value);
        _ = (try stinger.parse(a, parsed)) orelse return error.FixedSidechainRequiresStinger;
        return definition;
    };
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
    return candidateForRole(a, supplied, policy, request, action, capacity, diagnostic_out, false);
}
pub fn candidateConstantTempoStinger(a: std.mem.Allocator, supplied: *const project.Project, policy: []const u8, request: Request, action: Action, capacity: usize, diagnostic_out: ?*Diagnostic) ![]u8 {
    return candidateForRole(a, supplied, policy, request, action, capacity, diagnostic_out, true);
}
fn candidateForRole(a: std.mem.Allocator, supplied: *const project.Project, policy: []const u8, request: Request, action: Action, capacity: usize, diagnostic_out: ?*Diagnostic, constant_stinger: bool) ![]u8 {
    var local: Diagnostic = .{};
    const diagnostic = diagnostic_out orelse &local;
    diagnostic.* = .{};
    if (!same(&request.expected_source_sha256, &edge.digest(supplied.originalSource()))) return error.StaleGraphSource;
    if (!same(&request.expected_policy_sha256, &edge.digest(policy))) return error.StaleGraphPolicy;
    const selected = try wire.Policy.parseSupported(a, policy);
    if (selected.fixed_meter_6_8) return error.UnsupportedFixedMeterOperation;
    if (constant_stinger) {
        if (selected.constant_bpm == null) return error.UnsupportedConstantTempoOperation;
    } else if (selected.constant_bpm != null) return error.UnsupportedConstantTempoOperation;
    if (selected.cue_exit_timing) return error.UnsupportedFixedSidechainProfile;
    try validateAction(action);
    const definition = try sidechain.parse(a, action.definition);
    var before = try project.parseDiagnosed(a, supplied.originalSource(), &diagnostic.source);
    defer before.deinit();
    if (constant_stinger) {
        _ = try graph.profileSupported(before.sourceAST(), selected, &diagnostic.graph);
    } else _ = try graph.profileWithCueTiming(before.sourceAST(), false, &diagnostic.graph);
    _ = (try stinger.parse(a, &before)) orelse return error.FixedSidechainRequiresStinger;
    _ = try parse(a, &before);
    for (before.metadata()) |entry| if (same(entry.id, metadata_id) and same(entry.value, action.definition)) return error.UnchangedFixedSidechainDefinition;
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
    if (!same(before.compilerSource(), after.compilerSource())) return error.InvalidFixedSidechainSourceChange;
    for (before.metadata()) |entry| {
        if (same(entry.id, metadata_id)) continue;
        const preserved = for (after.metadata()) |other| {
            if (same(entry.id, other.id)) break other.value;
        } else return error.InvalidFixedSidechainSourceChange;
        if (!same(entry.value, preserved)) return error.InvalidFixedSidechainSourceChange;
    }
    if (after.metadata().len != before.metadata().len + @intFromBool(span == null)) return error.InvalidFixedSidechainSourceChange;
    const actual = (try parse(a, &after)) orelse return error.InvalidFixedSidechainSourceChange;
    if (!std.meta.eql(actual, definition)) return error.InvalidFixedSidechainSourceChange;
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

/// Narrow opt-in; original apply and candidate retain their fixed-only guards.
pub fn applyConstantTempoStinger(a: std.mem.Allocator, doc: *work.Document, revision: u64, policy: []const u8, request: Request, action: Action, capacity: usize) !bool {
    if (doc.revision != revision) return error.StaleRevision;
    var diagnostic: Diagnostic = .{};
    var parsed = try doc.snapshot(a, &diagnostic.source);
    defer parsed.deinit();
    const text = try candidateConstantTempoStinger(a, &parsed, policy, request, action, @min(capacity, doc.limits.source_bytes), null);
    defer a.free(text);
    return doc.replace(revision, text);
}
