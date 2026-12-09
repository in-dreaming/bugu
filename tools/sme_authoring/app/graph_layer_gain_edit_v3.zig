//! One bounded V3 static layer-gain source transaction. No policy or DSP changes.
const std = @import("std");
const constant_tempo_stinger_v1 = @import("sme-author-graph-role").constant_tempo_stinger_v1;
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const edit = @import("sme-author-source-edit");
const edge = @import("sme-author-graph-edge-edit-v3");
const graph = @import("sme-author-graph-source-v3");
const wire = @import("sme-scene-graph-artifact-v3");
const compiler = work.document.pipeline.compiler;
const schema = compiler.schema;
pub const Action = struct { state: []const u8, segment: []const u8, layer: []const u8, expected_gain_db: i8, gain_db: i8 };
pub fn validateAction(action: Action) !void {
    for ([_][]const u8{ action.state, action.segment, action.layer }) |id| {
        if (id.len == 0 or id.len > 128 or !std.unicode.utf8ValidateSlice(id)) return error.InvalidAuthorId;
        for (id) |c| if (c < 32 or c == 127) return error.InvalidAuthorId;
    }
    if (action.expected_gain_db < -60 or action.expected_gain_db > 0 or action.gain_db < -60 or action.gain_db > 0) return error.InvalidLayerGain;
    if (action.expected_gain_db == action.gain_db) return error.NoEditApplied;
}
pub fn supported(parsed: *const project.Project) bool {
    for (parsed.metadata()) |entry| {
        if ((!constant_tempo_stinger_v1 and std.mem.eql(u8, entry.id, "bugu.stinger-overlay.v1")) or std.mem.eql(u8, entry.id, "bugu.fixed-sidechain.v1")) return false;
    }
    return true;
}
pub const Request = edge.Request;
pub const Diagnostic = edge.Diagnostic;

fn preserved(before: *const compiler.SourceAST, after: *const compiler.SourceAST, layer: usize, gain: i8) !void {
    @setEvalBranchQuota(100000);
    if (!std.meta.eql(before.metadata, after.metadata) or before.authors.len != after.authors.len) return error.InvalidLayerGainEdit;
    for (before.authors, after.authors) |old, next| if (old.table != next.table or old.index != next.index or !std.mem.eql(u8, old.id, next.id)) return error.InvalidLayerGainEdit;
    inline for (std.meta.fields(schema.Tables)) |field| {
        const table: schema.Table = @field(schema.Table, field.name);
        if (comptime table != .strings and table != .string_data) {
            const old_records = @field(before.tables, field.name);
            const next_records = @field(after.tables, field.name);
            if (old_records.len != next_records.len) return error.InvalidLayerGainEdit;
            for (old_records, next_records, 0..) |old, next, i| {
                var expected = old;
                const T = schema.Record(table);
                if (comptime @typeInfo(T) == .@"struct") {
                    if (comptime @hasField(T, "key")) expected.key.name = next.key.name;
                }
                if (comptime table == .layers) if (i == layer) {
                    expected.gain_db = @floatFromInt(gain);
                };
                // Numeric literals do not introduce strings; even platform hash
                // remains exactly preserved. No automatic re-signing is allowed.
                if (!std.meta.eql(expected, next)) return error.InvalidLayerGainEdit;
            }
        }
    }
    if (before.sound_sources.len != after.sound_sources.len) return error.InvalidLayerGainEdit;
    for (before.sound_sources, after.sound_sources) |old, next| {
        if (old.sound != next.sound or !std.mem.eql(u8, old.path, next.path) or (old.import == null) != (next.import == null)) return error.InvalidLayerGainEdit;
        if (old.import) |declared| {
            var comparable = next.import.?;
            if (declared.markers.len != 0 or comparable.markers.len != 0) return error.InvalidLayerGainEdit;
            comparable.markers = declared.markers;
            if (!std.meta.eql(declared, comparable)) return error.InvalidLayerGainEdit;
        }
    }
}
pub fn candidate(a: std.mem.Allocator, original: []const u8, policy_bytes: []const u8, request: Request, action: Action, capacity: usize, diagnostic: ?*Diagnostic) ![]u8 {
    if (!std.mem.eql(u8, &request.expected_source_sha256, &wire.exactBytesHash(original))) return error.StaleGraphSource;
    if (!std.mem.eql(u8, &request.expected_policy_sha256, &wire.exactBytesHash(policy_bytes))) return error.StaleGraphPolicy;
    try validateAction(action);
    const policy = try wire.Policy.parseSupported(a, policy_bytes);
    try policy.validate(a);
    if (constant_tempo_stinger_v1 and policy.constant_bpm == null) return error.UnsupportedLayerGainProfile;
    var local: Diagnostic = .{};
    const d = diagnostic orelse &local;
    d.* = .{};
    var parsed = try project.parseDiagnosed(a, original, &d.source);
    defer parsed.deinit();
    if (!supported(&parsed)) return error.UnsupportedLayerGainProfile;
    const projection = try graph.profileSupported(parsed.sourceAST(), policy, &d.graph);
    const ast = parsed.sourceAST();
    const state = ast.lookup(.states, action.state) orelse return error.UnknownRecord;
    const segment = ast.lookup(.segments, action.segment) orelse return error.UnknownRecord;
    const layer = ast.lookup(.layers, action.layer) orelse return error.UnknownRecord;
    const mapping = projection.states[state];
    if (mapping.segment_index != segment or layer < mapping.layer_range.first or layer >= mapping.layer_range.first + mapping.layer_range.count or ast.tables.layers[layer].segment != segment) return error.UnexpectedLayerMembership;
    const result = try edit.layerGainCandidate(a, &parsed, .{ .layer = action.layer, .expected_gain_db = @floatFromInt(action.expected_gain_db), .gain_db = action.gain_db }, capacity);
    errdefer a.free(result);
    var checked = try project.parseDiagnosed(a, result, &d.source);
    defer checked.deinit();
    try preserved(ast, checked.sourceAST(), layer, action.gain_db);
    _ = try graph.profileSupported(checked.sourceAST(), policy, &d.graph);
    return result;
}
pub fn apply(a: std.mem.Allocator, doc: *work.Document, revision: u64, policy_bytes: []const u8, request: Request, action: Action, capacity: usize, diagnostic: ?*Diagnostic) !bool {
    if (doc.revision != revision) return error.StaleRevision;
    const result = try candidate(a, doc.source(), policy_bytes, request, action, @min(capacity, doc.limits.source_bytes), diagnostic);
    defer a.free(result);
    return doc.replace(revision, result);
}
