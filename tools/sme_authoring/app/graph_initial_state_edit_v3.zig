//! Atomic exact-source initial state selection. Graph ordering, edges, media,
//! Cue timing, and all unrelated source fields remain unchanged.
const std = @import("std");
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const edit = @import("sme-author-source-edit");
const edge = @import("sme-author-graph-edge-edit-v3");
const graph = @import("sme-author-graph-source-v3");
const wire = @import("sme-scene-graph-artifact-v3");
const compiler = work.document.pipeline.compiler;
const schema = compiler.schema;
pub const schema_version = "bugu.sme.initial-state-edit/v1";
pub const Action = struct { expected_initial_state: []const u8, initial_state: []const u8 };
pub const Request = edge.Request;
pub const Diagnostic = edge.Diagnostic;
pub fn validateAction(action: Action) !void {
    for ([_][]const u8{ action.expected_initial_state, action.initial_state }) |id| {
        if (id.len == 0 or id.len > 128 or !std.unicode.utf8ValidateSlice(id)) return error.InvalidAuthorId;
        for (id) |c| if (c < 32 or c == 127) return error.InvalidAuthorId;
    }
    if (std.mem.eql(u8, action.expected_initial_state, action.initial_state)) return error.NoEditApplied;
}
pub fn supported(parsed: *const project.Project) bool {
    return supportedForRole(parsed, false);
}
pub fn supportedForRole(parsed: *const project.Project, stinger_arrangement: bool) bool {
    for (parsed.metadata()) |entry| {
        if (std.mem.eql(u8, entry.id, "bugu.fixed-sidechain.v1")) return false;
        if (std.mem.eql(u8, entry.id, "bugu.stinger-overlay.v1") and !stinger_arrangement) return false;
    }
    return true;
}
fn preserved(before: *const compiler.SourceAST, after: *const compiler.SourceAST, selected: graph.StateMapping) !void {
    @setEvalBranchQuota(100000);
    var metadata = before.metadata;
    metadata.initial_state = selected.state_index;
    if (!std.meta.eql(metadata, after.metadata) or before.authors.len != after.authors.len) return error.InvalidInitialStateEdit;
    for (before.authors, after.authors) |old, next| if (old.table != next.table or old.index != next.index or !std.mem.eql(u8, old.id, next.id)) return error.InvalidInitialStateEdit;
    inline for (std.meta.fields(schema.Tables)) |field| {
        const table: schema.Table = @field(schema.Table, field.name);
        if (comptime table != .strings and table != .string_data) {
            const old_records = @field(before.tables, field.name);
            const next_records = @field(after.tables, field.name);
            if (old_records.len != next_records.len) return error.InvalidInitialStateEdit;
            for (old_records, next_records) |old, next| {
                var expected = old;
                const T = schema.Record(table);
                if (comptime @typeInfo(T) == .@"struct") {
                    if (comptime @hasField(T, "key")) expected.key.name = next.key.name;
                }
                if (comptime table == .themes) expected.initial_segment = selected.segment_index;
                if (comptime table == .fills) expected.target_entry = selected.entry_cue_index;
                // References may rebuild the string pool; platform hash and all
                // runtime records remain exact. No automatic re-signing.
                if (!std.meta.eql(expected, next)) return error.InvalidInitialStateEdit;
            }
        }
    }
    if (before.sound_sources.len != after.sound_sources.len) return error.InvalidInitialStateEdit;
    for (before.sound_sources, after.sound_sources) |old, next| {
        if (old.sound != next.sound or !std.mem.eql(u8, old.path, next.path) or (old.import == null) != (next.import == null)) return error.InvalidInitialStateEdit;
        if (old.import) |declared| {
            var comparable = next.import.?;
            if (declared.markers.len != 0 or comparable.markers.len != 0) return error.InvalidInitialStateEdit;
            comparable.markers = declared.markers;
            if (!std.meta.eql(declared, comparable)) return error.InvalidInitialStateEdit;
        }
    }
}

fn reference(a: std.mem.Allocator, parsed: *const project.Project, table: schema.Table, index: u32, field_name: []const u8, id: []const u8) !edge.Splice {
    const record: edit.Record = .{ .table = table, .id = try edge.authorId(parsed.sourceAST(), table, index) };
    var buffer: [128]edit.Field = undefined;
    const fields = try edit.fields(parsed, record, &buffer);
    const literal = try edge.quoted(a, id);
    for (fields) |field| if (std.mem.eql(u8, field.name, field_name)) return .{ .span = field.value, .text = literal };
    const span = try edit.recordSpan(parsed, record);
    const newline = if (std.mem.indexOf(u8, parsed.originalSource()[span.start..span.end], "\r\n") != null) "\r\n" else "\n";
    const prefix = if (span.end > 0 and parsed.originalSource()[span.end - 1] != '\n') newline else "";
    return .{ .span = .{ .start = span.end, .end = span.end }, .text = try std.mem.concat(a, u8, &.{ prefix, field_name, " = ", literal, newline }) };
}
pub fn candidate(a: std.mem.Allocator, original: []const u8, policy_bytes: []const u8, request: Request, action: Action, capacity: usize, diagnostic: ?*Diagnostic) ![]u8 {
    try validateAction(action);
    if (!std.mem.eql(u8, &request.expected_source_sha256, &wire.exactBytesHash(original))) return error.StaleGraphSource;
    if (!std.mem.eql(u8, &request.expected_policy_sha256, &wire.exactBytesHash(policy_bytes))) return error.StaleGraphPolicy;
    const policy = try wire.Policy.parseSupported(a, policy_bytes);
    try policy.validate(a);
    var local: Diagnostic = .{};
    const d = diagnostic orelse &local;
    d.* = .{};
    var parsed = try project.parseDiagnosed(a, original, &d.source);
    defer parsed.deinit();
    if (!supportedForRole(&parsed, request.constant_tempo_stinger_arrangement and policy.constant_bpm != null and !policy.cue_exit_timing)) return error.UnsupportedInitialStateProfile;
    const projection = try graph.profileSupported(parsed.sourceAST(), policy, &d.graph);
    const ast = parsed.sourceAST();
    const expected = ast.lookup(.states, action.expected_initial_state) orelse return error.UnknownRecord;
    if (expected != ast.metadata.initial_state) return error.UnexpectedInitialState;
    const target = ast.lookup(.states, action.initial_state) orelse return error.UnknownRecord;
    const mapping = projection.states[target];
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var splices: [3]edge.Splice = undefined;
    splices[0] = .{ .span = try edit.metadataFieldSpan(&parsed, "initial_state"), .text = try edge.quoted(scratch, action.initial_state) };
    splices[1] = try reference(scratch, &parsed, .themes, 0, "initial_segment", try edge.authorId(ast, .segments, mapping.segment_index));
    var count: usize = 2;
    if (ast.tables.fills.len == 1) {
        splices[2] = try reference(scratch, &parsed, .fills, 0, "target_entry", try edge.authorId(ast, .cues, mapping.entry_cue_index));
        count += 1;
    }
    const result = try edge.spliceSource(a, original, splices[0..count], capacity);
    errdefer a.free(result);
    var checked = try project.parseDiagnosed(a, result, &d.source);
    defer checked.deinit();
    try edge.preserveMetadata(&parsed, &checked);
    try preserved(ast, checked.sourceAST(), mapping);
    // Shared graph admission enforces reachability from the newly selected start.
    _ = try graph.profileSupported(checked.sourceAST(), policy, &d.graph);
    return result;
}
pub fn apply(a: std.mem.Allocator, doc: *work.Document, revision: u64, policy_bytes: []const u8, request: Request, action: Action, capacity: usize, diagnostic: ?*Diagnostic) !bool {
    if (doc.revision != revision) return error.StaleRevision;
    const result = try candidate(a, doc.source(), policy_bytes, request, action, @min(capacity, doc.limits.source_bytes), diagnostic);
    defer a.free(result);
    return doc.replace(revision, result);
}
