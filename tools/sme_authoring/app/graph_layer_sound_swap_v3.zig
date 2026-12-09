//! One atomic V3 paired layer-sound source transaction. No policy or DSP changes.
const std = @import("std");
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const edit = @import("sme-author-source-edit");
const edge = @import("sme-author-graph-edge-edit-v3");
const graph = @import("sme-author-graph-source-v3");
const wire = @import("sme-scene-graph-artifact-v3");
const compiler = work.document.pipeline.compiler;
const schema = compiler.schema;
pub const Action = struct { state_a: []const u8, segment_a: []const u8, layer_a: []const u8, expected_sound_a: []const u8, state_b: []const u8, segment_b: []const u8, layer_b: []const u8, expected_sound_b: []const u8 };
pub fn validateAction(action: Action) !void {
    inline for (std.meta.fields(Action)) |field| {
        const id = @field(action, field.name);
        if (id.len == 0 or id.len > 128 or !std.unicode.utf8ValidateSlice(id)) return error.InvalidAuthorId;
        for (id) |c| if (c < 32 or c == 127) return error.InvalidAuthorId;
    }
    if (std.mem.eql(u8, action.state_a, action.state_b) or std.mem.eql(u8, action.layer_a, action.layer_b) or std.mem.eql(u8, action.expected_sound_a, action.expected_sound_b)) return error.InvalidLayerSoundSwap;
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
pub const Request = edge.Request;
pub const Diagnostic = edge.Diagnostic;

fn preserved(before: *const compiler.SourceAST, after: *const compiler.SourceAST, layer_a: usize, layer_b: usize) !void {
    @setEvalBranchQuota(100000);
    if (!std.meta.eql(before.metadata, after.metadata) or before.authors.len != after.authors.len) return error.InvalidLayerSoundSwapEdit;
    for (before.authors, after.authors) |old, next| if (old.table != next.table or old.index != next.index or !std.mem.eql(u8, old.id, next.id)) return error.InvalidLayerSoundSwapEdit;
    inline for (std.meta.fields(schema.Tables)) |field| {
        const table: schema.Table = @field(schema.Table, field.name);
        if (comptime table != .strings and table != .string_data) {
            const old_records = @field(before.tables, field.name);
            const next_records = @field(after.tables, field.name);
            if (old_records.len != next_records.len) return error.InvalidLayerSoundSwapEdit;
            for (old_records, next_records, 0..) |old, next, i| {
                var expected = old;
                const T = schema.Record(table);
                if (comptime @typeInfo(T) == .@"struct") {
                    if (comptime @hasField(T, "key")) expected.key.name = next.key.name;
                }
                if (comptime table == .layers) {
                    if (i == layer_a) expected.sound = before.tables.layers[layer_b].sound;
                    if (i == layer_b) expected.sound = before.tables.layers[layer_a].sound;
                }
                // Existing references introduce no new semantic records. The
                // platform hash is preserved; automatic re-signing is forbidden.
                if (!std.meta.eql(expected, next)) return error.InvalidLayerSoundSwapEdit;
            }
        }
    }
    if (before.sound_sources.len != after.sound_sources.len) return error.InvalidLayerSoundSwapEdit;
    for (before.sound_sources, after.sound_sources) |old, next| {
        if (old.sound != next.sound or !std.mem.eql(u8, old.path, next.path) or (old.import == null) != (next.import == null)) return error.InvalidLayerSoundSwapEdit;
        if (old.import) |declared| {
            var comparable = next.import.?;
            if (declared.markers.len != 0 or comparable.markers.len != 0) return error.InvalidLayerSoundSwapEdit;
            comparable.markers = declared.markers;
            if (!std.meta.eql(declared, comparable)) return error.InvalidLayerSoundSwapEdit;
        }
    }
}
pub fn candidate(a: std.mem.Allocator, original: []const u8, policy_bytes: []const u8, request: Request, action: Action, capacity: usize, diagnostic: ?*Diagnostic) ![]u8 {
    if (!std.mem.eql(u8, &request.expected_source_sha256, &wire.exactBytesHash(original))) return error.StaleGraphSource;
    if (!std.mem.eql(u8, &request.expected_policy_sha256, &wire.exactBytesHash(policy_bytes))) return error.StaleGraphPolicy;
    try validateAction(action);
    const policy = try wire.Policy.parseSupported(a, policy_bytes);
    try policy.validate(a);
    var local: Diagnostic = .{};
    const d = diagnostic orelse &local;
    d.* = .{};
    var parsed = try project.parseDiagnosed(a, original, &d.source);
    defer parsed.deinit();
    if (!supportedForRole(&parsed, request.constant_tempo_stinger_arrangement and policy.constant_bpm != null and !policy.cue_exit_timing)) return error.UnsupportedLayerSoundSwapProfile;
    const projection = try graph.profileSupported(parsed.sourceAST(), policy, &d.graph);
    const ast = parsed.sourceAST();
    const layer_a = ast.lookup(.layers, action.layer_a) orelse return error.UnknownRecord;
    const layer_b = ast.lookup(.layers, action.layer_b) orelse return error.UnknownRecord;
    inline for (.{ .{ action.state_a, action.segment_a, layer_a }, .{ action.state_b, action.segment_b, layer_b } }) |selection| {
        const state = ast.lookup(.states, selection[0]) orelse return error.UnknownRecord;
        const segment = ast.lookup(.segments, selection[1]) orelse return error.UnknownRecord;
        const layer = selection[2];
        const mapping = projection.states[state];
        if (mapping.segment_index != segment or layer < mapping.layer_range.first or layer >= mapping.layer_range.first + mapping.layer_range.count or ast.tables.layers[layer].segment != segment) return error.UnexpectedLayerMembership;
    }
    const result = try edit.layerSoundSwapCandidate(a, &parsed, .{ .layer_a = action.layer_a, .layer_b = action.layer_b, .expected_sound_a = action.expected_sound_a, .expected_sound_b = action.expected_sound_b }, capacity, &d.source);
    errdefer a.free(result);
    var checked = try project.parseDiagnosed(a, result, &d.source);
    defer checked.deinit();
    try edge.preserveMetadata(&parsed, &checked);
    try preserved(ast, checked.sourceAST(), layer_a, layer_b);
    _ = try graph.profileSupported(checked.sourceAST(), policy, &d.graph);
    return result;
}
pub fn apply(a: std.mem.Allocator, doc: *work.Document, revision: u64, policy_bytes: []const u8, request: Request, action: Action, capacity: usize, diagnostic: ?*Diagnostic) !bool {
    if (doc.revision != revision) return error.StaleRevision;
    const result = try candidate(a, doc.source(), policy_bytes, request, action, @min(capacity, doc.limits.source_bytes), diagnostic);
    defer a.free(result);
    return doc.replace(revision, result);
}
