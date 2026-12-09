//! Explicit V3 retarget transaction over real source. This module never upgrades
//! a legacy policy, inserts/removes graph records, imports media, or admits a bank.
//! All field spans belong to one parsed source; the only Document write is last.
const std = @import("std");
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const edit = @import("sme-author-source-edit");
const source_graph = @import("sme-author-graph-source-v3");
const wire = @import("sme-scene-graph-artifact-v3");
const voice = @import("bugu_audio").runtime.virtual_voice;
const compiler = work.document.pipeline.compiler;
const schema = compiler.schema;

/// Every identity is an exact authored ID, never a table index or display label.
pub const Action = struct {
    edge: []const u8,
    expected_from: []const u8,
    expected_to: []const u8,
    new_from: []const u8,
    new_to: []const u8,
};
pub const Request = struct {
    expected_source_sha256: wire.Digest,
    expected_policy_sha256: wire.Digest,
    // Internal role opt-in, never inferred from source metadata alone.
    constant_tempo_stinger_arrangement: bool = false,
};
pub const Diagnostic = struct {
    source: project.ProjectDiagnostic = .{},
    graph: source_graph.Diagnostic = .{},
};
pub const digest = wire.exactBytesHash;

/// Arrangement edits cannot rewrite resident overlay or other vendor metadata.
pub fn preserveMetadata(before: *const project.Project, after: *const project.Project) !void {
    if (before.metadata().len != after.metadata().len) return error.InvalidArrangementMetadataChange;
    for (before.metadata()) |entry| {
        const value = for (after.metadata()) |other| {
            if (std.mem.eql(u8, entry.id, other.id)) break other.value;
        } else return error.InvalidArrangementMetadataChange;
        if (!std.mem.eql(u8, entry.value, value)) return error.InvalidArrangementMetadataChange;
    }
}

pub fn authorId(ast: *const compiler.SourceAST, table: schema.Table, index: u32) ![]const u8 {
    for (ast.authors) |author| if (author.table == table and author.index == index) return author.id;
    return error.UnknownRecord;
}
pub fn quoted(a: std.mem.Allocator, value: []const u8) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(a);
    try text.append(a, '"');
    const hex = "0123456789abcdef";
    for (value) |byte| switch (byte) {
        '"', '\\' => try text.appendSlice(a, &.{ '\\', byte }),
        0...31, 127 => try text.appendSlice(a, &.{ '\\', 'u', '0', '0', hex[byte >> 4], hex[byte & 15] }),
        else => try text.append(a, byte),
    };
    try text.append(a, '"');
    return text.toOwnedSlice(a);
}
pub const Splice = struct { span: edit.Span, text: []const u8 };
const Assignment = struct { field: []const u8, id: []const u8 };
/// Present literals are changed in-place. An omitted parser default is safely
/// materialized at this record's end, using that record's existing line ending.
fn recordSplices(a: std.mem.Allocator, parsed: *const project.Project, record: edit.Record, assignments: []const Assignment, list: *std.ArrayList(Splice)) !void {
    const range = try edit.recordSpan(parsed, record);
    var storage: [128]edit.Field = undefined;
    const fields = try edit.fields(parsed, record, &storage);
    const original = parsed.originalSource();
    const newline = if (std.mem.indexOf(u8, original[range.start..range.end], "\r\n") != null) "\r\n" else "\n";
    var missing: std.ArrayList(u8) = .empty;
    for (assignments) |assignment| {
        const literal = try quoted(a, assignment.id);
        const found = for (fields) |field| {
            if (std.mem.eql(u8, field.name, assignment.field)) break field.value;
        } else null;
        if (found) |span| {
            if (span.start < range.start or span.end > range.end or span.start >= span.end) return error.InvalidGraphEdgeEdit;
            // Preserve existing quoting and formatting for values already right.
            const target = try compiler.referenceTarget(record.table, assignment.field, null);
            const index = parsed.sourceAST().lookup(target.?.table, assignment.id) orelse return error.UnknownRecord;
            const current = switch (record.table) {
                .transitions => blk: {
                    const value = parsed.sourceAST().tables.transitions[parsed.sourceAST().lookup(record.table, record.id).?];
                    inline for (.{ "from", "to", "selector", "source_exit", "target_entry" }) |name| {
                        if (std.mem.eql(u8, assignment.field, name)) break :blk @field(value, name);
                    }
                    return error.InvalidGraphEdgeEdit;
                },
                .transition_paths => blk: {
                    const value = parsed.sourceAST().tables.transition_paths[parsed.sourceAST().lookup(record.table, record.id).?];
                    if (std.mem.eql(u8, assignment.field, "source_exit")) break :blk value.source_exit;
                    if (std.mem.eql(u8, assignment.field, "target_entry")) break :blk value.target_entry;
                    return error.InvalidGraphEdgeEdit;
                },
                else => return error.InvalidGraphEdgeEdit,
            };
            if (current != index) try list.append(a, .{ .span = span, .text = literal });
        } else {
            if (missing.items.len == 0 and range.end > 0 and original[range.end - 1] != '\n') try missing.appendSlice(a, newline);
            try missing.appendSlice(a, assignment.field);
            try missing.appendSlice(a, " = ");
            try missing.appendSlice(a, literal);
            try missing.appendSlice(a, newline);
        }
    }
    if (missing.items.len != 0) try list.append(a, .{ .span = .{ .start = range.end, .end = range.end }, .text = missing.items });
}
pub fn spliceSource(a: std.mem.Allocator, original: []const u8, splices: []Splice, capacity: usize) ![]u8 {
    std.mem.sort(Splice, splices, {}, struct {
        fn less(_: void, lhs: Splice, rhs: Splice) bool {
            return lhs.span.start < rhs.span.start;
        }
    }.less);
    var length = original.len;
    var cursor: usize = 0;
    for (splices) |splice| {
        if (splice.span.start < cursor or splice.span.end < splice.span.start or splice.span.end > original.len) return error.InvalidGraphEdgeEdit;
        length = std.math.add(usize, length - (splice.span.end - splice.span.start), splice.text.len) catch return error.DocumentTooLarge;
        cursor = splice.span.end;
    }
    if (length > capacity) return error.DocumentTooLarge;
    const out = try a.alloc(u8, length);
    errdefer a.free(out);
    cursor = 0;
    var written: usize = 0;
    for (splices) |splice| {
        const prefix = original[cursor..splice.span.start];
        @memcpy(out[written..][0..prefix.len], prefix);
        written += prefix.len;
        @memcpy(out[written..][0..splice.text.len], splice.text);
        written += splice.text.len;
        cursor = splice.span.end;
    }
    @memcpy(out[written..], original[cursor..]);
    return out;
}
/// The name-pool index is derived; all other Platform fields, its authored ID,
/// and the original stored hash must remain valid. No budget repair is allowed.
pub fn rebindPlatform(a: std.mem.Allocator, before: *const project.Project, candidate: *const project.Project, capacity: usize) ![]u8 {
    const old = before.sourceAST().tables.platforms;
    const next = candidate.sourceAST().tables.platforms;
    if (old.len != 1 or next.len != 1) return error.InvalidPlatformProfile;
    if (!std.mem.eql(u8, &old[0].profile_hash, &voice.platformHash(old[0]))) return error.InvalidPlatformProfile;
    var comparable = next[0];
    comparable.key.name = old[0].key.name;
    if (!std.meta.eql(old[0], comparable)) return error.InvalidPlatformProfile;
    const hash = voice.platformHash(next[0]);
    if (std.mem.eql(u8, &hash, &next[0].profile_hash)) return a.dupe(u8, candidate.originalSource());
    const id = try authorId(candidate.sourceAST(), .platforms, 0);
    if (!std.mem.eql(u8, id, try authorId(before.sourceAST(), .platforms, 0))) return error.InvalidPlatformProfile;
    var storage: [128]edit.Field = undefined;
    const fields = try edit.fields(candidate, .{ .table = .platforms, .id = id }, &storage);
    const span = for (fields) |field| {
        if (std.mem.eql(u8, field.name, "profile_hash")) break field.value;
    } else return error.InvalidPlatformProfile;
    const hex = std.fmt.bytesToHex(hash, .lower);
    var literal: [66]u8 = undefined;
    literal[0] = '"';
    @memcpy(literal[1..65], &hex);
    literal[65] = '"';
    var changes = [_]Splice{.{ .span = span, .text = &literal }};
    return spliceSource(a, candidate.originalSource(), &changes, capacity);
}
/// Compare every source table except the derived string pool. This separately
/// proves the splice did not change authored identities, tracks, sound choices,
/// gain, timing, ordering, budgets, or any unrelated record field.
fn verifyPreserved(before: *const compiler.SourceAST, after: *const compiler.SourceAST, edge: u32, path: u32, from: source_graph.StateMapping, to: source_graph.StateMapping) !void {
    @setEvalBranchQuota(100_000);
    if (!std.meta.eql(before.metadata, after.metadata) or before.authors.len != after.authors.len) return error.InvalidGraphEdgeEdit;
    for (before.authors, after.authors) |old, next| {
        if (old.table != next.table or old.index != next.index or !std.mem.eql(u8, old.id, next.id)) return error.InvalidGraphEdgeEdit;
    }
    inline for (std.meta.fields(schema.Tables)) |field| {
        const table: schema.Table = @field(schema.Table, field.name);
        if (comptime table != .strings and table != .string_data) {
            const old_records = @field(before.tables, field.name);
            const new_records = @field(after.tables, field.name);
            if (old_records.len != new_records.len) return error.InvalidGraphEdgeEdit;
            for (old_records, new_records, 0..) |old, next, i| {
                var expected = old;
                const T = schema.Record(table);
                if (comptime @typeInfo(T) == .@"struct") {
                    if (comptime @hasField(T, "key")) expected.key.name = next.key.name;
                }
                if (comptime table == .transitions) if (i == edge) {
                    expected.from = from.state_index;
                    expected.to = to.state_index;
                    expected.selector = to.selector_index;
                    expected.source_exit = from.exit_cue_index;
                    expected.target_entry = to.entry_cue_index;
                };
                if (comptime table == .transition_paths) if (i == path) {
                    expected.source_exit = from.exit_cue_index;
                    expected.target_entry = to.entry_cue_index;
                };
                if (comptime table == .platforms) expected.profile_hash = voice.platformHash(expected);
                if (!std.meta.eql(expected, next)) return error.InvalidGraphEdgeEdit;
            }
        }
    }
    if (before.sound_sources.len != after.sound_sources.len) return error.InvalidGraphEdgeEdit;
    for (before.sound_sources, after.sound_sources) |old, next| {
        if (old.sound != next.sound or !std.mem.eql(u8, old.path, next.path)) return error.InvalidGraphEdgeEdit;
        if ((old.import == null) != (next.import == null)) return error.InvalidGraphEdgeEdit;
        if (old.import) |old_import| {
            var comparable = next.import.?;
            // V3 requires no source markers; the owned empty slices may differ.
            if (old_import.markers.len != 0 or comparable.markers.len != 0) return error.InvalidGraphEdgeEdit;
            comparable.markers = old_import.markers;
            if (!std.meta.eql(old_import, comparable)) return error.InvalidGraphEdgeEdit;
        }
    }
}

/// Pure candidate, owned by caller. Every failure leaves Document/history alone.
/// Validation is explicit V3 policy + exact input hashes + old and new V3 source.
pub fn retargetCandidate(a: std.mem.Allocator, supplied: *const project.Project, policy_bytes: []const u8, request: Request, action: Action, capacity: usize, diagnostic_out: ?*Diagnostic) ![]u8 {
    var local: Diagnostic = .{};
    const diagnostic = diagnostic_out orelse &local;
    diagnostic.* = .{};
    if (!std.mem.eql(u8, &request.expected_source_sha256, &digest(supplied.originalSource()))) return error.StaleGraphSource;
    if (!std.mem.eql(u8, &request.expected_policy_sha256, &digest(policy_bytes))) return error.StaleGraphPolicy;
    const policy = try wire.Policy.parseSupported(a, policy_bytes);
    try policy.validate(a);
    // Project storage is public: bind authority to the exact source bytes, not
    // an AST a caller could have exchanged independently of original_source.
    var authoritative = try project.parseDiagnosed(a, supplied.originalSource(), &diagnostic.source);
    defer authoritative.deinit();
    const parsed = &authoritative;
    const old_projection = try source_graph.profileSupported(parsed.sourceAST(), policy, &diagnostic.graph);
    const ast = parsed.sourceAST();
    const edge = ast.lookup(.transitions, action.edge) orelse return error.UnknownRecord;
    const old_from = ast.lookup(.states, action.expected_from) orelse return error.UnknownRecord;
    const old_to = ast.lookup(.states, action.expected_to) orelse return error.UnknownRecord;
    const new_from = ast.lookup(.states, action.new_from) orelse return error.UnknownRecord;
    const new_to = ast.lookup(.states, action.new_to) orelse return error.UnknownRecord;
    const transition = ast.tables.transitions[edge];
    if (transition.from != old_from or transition.to != old_to) return error.UnexpectedEdgeMembership;
    if (old_from == new_from and old_to == new_to) {
        if (parsed.originalSource().len > capacity) return error.DocumentTooLarge;
        return a.dupe(u8, parsed.originalSource());
    }
    const from = old_projection.states[new_from];
    const to = old_projection.states[new_to];
    const path = transition.paths.first; // Old V3 projection proved unique ownership.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const own = arena.allocator();
    var splices: std.ArrayList(Splice) = .empty;
    const source_exit = try authorId(ast, .cues, from.exit_cue_index);
    const target_entry = try authorId(ast, .cues, to.entry_cue_index);
    try recordSplices(own, parsed, .{ .table = .transitions, .id = action.edge }, &.{
        .{ .field = "from", .id = action.new_from },
        .{ .field = "to", .id = action.new_to },
        .{ .field = "selector", .id = try authorId(ast, .selectors, to.selector_index) },
        .{ .field = "source_exit", .id = source_exit },
        .{ .field = "target_entry", .id = target_entry },
    }, &splices);
    try recordSplices(own, parsed, .{ .table = .transition_paths, .id = try authorId(ast, .transition_paths, path) }, &.{
        .{ .field = "source_exit", .id = source_exit },
        .{ .field = "target_entry", .id = target_entry },
    }, &splices);
    const text = try spliceSource(a, parsed.originalSource(), splices.items, capacity);
    defer a.free(text);
    var candidate = try project.parseDiagnosed(a, text, &diagnostic.source);
    defer candidate.deinit();
    const rebound = try rebindPlatform(a, parsed, &candidate, capacity);
    errdefer a.free(rebound);
    var checked = try project.parseDiagnosed(a, rebound, &diagnostic.source);
    defer checked.deinit();
    try verifyPreserved(ast, checked.sourceAST(), edge, path, from, to);
    try preserveMetadata(parsed, &checked);
    _ = try source_graph.profileSupported(checked.sourceAST(), policy, &diagnostic.graph);
    return rebound;
}

/// Revision and both source limits are checked before the sole Document.replace.
/// Document retains its existing history reservation, OOM atomicity, and redo.
pub fn retarget(a: std.mem.Allocator, doc: *work.Document, expected_revision: u64, policy_bytes: []const u8, request: Request, action: Action, source_capacity: usize, diagnostic_out: ?*Diagnostic) !bool {
    var local: Diagnostic = .{};
    const diagnostic = diagnostic_out orelse &local;
    diagnostic.* = .{};
    if (doc.revision != expected_revision) return error.StaleRevision;
    var parsed = try doc.snapshot(a, &diagnostic.source);
    defer parsed.deinit();
    const candidate = try retargetCandidate(a, &parsed, policy_bytes, request, action, @min(source_capacity, doc.limits.source_bytes), diagnostic);
    defer a.free(candidate);
    return doc.replace(expected_revision, candidate);
}
