//! One exact-source exit-Cue tick transaction under the explicit timing profile.
//! No derived frame edits, entry changes, implicit upgrades or policy mutation.
const std = @import("std");
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const edit = @import("sme-author-source-edit");
const edge = @import("sme-author-graph-edge-edit-v3");
const graph = @import("sme-author-graph-source-v3");
const wire = @import("sme-scene-graph-artifact-v3");
const compiler = work.document.pipeline.compiler;
const schema = compiler.schema;
pub const Action = struct { state: []const u8, segment: []const u8, cue: []const u8, expected_tick: u64, tick: u64 };
pub const Request = edge.Request;
pub const Diagnostic = edge.Diagnostic;

fn preserved(before: *const compiler.SourceAST, after: *const compiler.SourceAST, cue: usize, tick: u64) !void {
    @setEvalBranchQuota(100000);
    if (!std.meta.eql(before.metadata, after.metadata) or before.authors.len != after.authors.len) return error.InvalidCueEdit;
    for (before.authors, after.authors) |old, next| if (old.table != next.table or old.index != next.index or !std.mem.eql(u8, old.id, next.id)) return error.InvalidCueEdit;
    inline for (std.meta.fields(schema.Tables)) |field| {
        const table: schema.Table = @field(schema.Table, field.name);
        if (comptime table != .strings and table != .string_data) {
            const old_records = @field(before.tables, field.name);
            const next_records = @field(after.tables, field.name);
            if (old_records.len != next_records.len) return error.InvalidCueEdit;
            for (old_records, next_records, 0..) |old, next, i| {
                var expected = old;
                const T = schema.Record(table);
                if (comptime @typeInfo(T) == .@"struct") {
                    if (comptime @hasField(T, "key")) expected.key.name = next.key.name;
                }
                if (comptime table == .cues) if (i == cue) {
                    expected.tick = tick;
                };
                // Numeric literals do not introduce strings; even platform hash
                // remains exactly preserved. No automatic re-signing is allowed.
                if (!std.meta.eql(expected, next)) return error.InvalidCueEdit;
            }
        }
    }
    if (before.sound_sources.len != after.sound_sources.len) return error.InvalidCueEdit;
    for (before.sound_sources, after.sound_sources) |old, next| {
        if (old.sound != next.sound or !std.mem.eql(u8, old.path, next.path) or (old.import == null) != (next.import == null)) return error.InvalidCueEdit;
        if (old.import) |declared| {
            var comparable = next.import.?;
            if (declared.markers.len != 0 or comparable.markers.len != 0) return error.InvalidCueEdit;
            comparable.markers = declared.markers;
            if (!std.meta.eql(declared, comparable)) return error.InvalidCueEdit;
        }
    }
}
pub fn candidate(a: std.mem.Allocator, original: []const u8, policy_bytes: []const u8, request: Request, action: Action, capacity: usize, diagnostic: ?*Diagnostic) ![]u8 {
    if (!std.mem.eql(u8, &request.expected_source_sha256, &wire.exactBytesHash(original))) return error.StaleGraphSource;
    if (!std.mem.eql(u8, &request.expected_policy_sha256, &wire.exactBytesHash(policy_bytes))) return error.StaleGraphPolicy;
    const policy = try wire.Policy.parseSupported(a, policy_bytes);
    if (policy.fixed_meter_6_8) return error.UnsupportedFixedMeterOperation;
    if (policy.constant_bpm != null) return error.UnsupportedConstantTempoOperation;
    if (!policy.cue_exit_timing) return error.ExplicitCueTimingRequired;
    try policy.validate(a);
    _ = try wire.cue_timing.exitFrame(action.tick);
    var local: Diagnostic = .{};
    const d = diagnostic orelse &local;
    d.* = .{};
    var parsed = try project.parseDiagnosed(a, original, &d.source);
    defer parsed.deinit();
    const projection = try graph.profileWithCueTiming(parsed.sourceAST(), true, &d.graph);
    const ast = parsed.sourceAST();
    const state = ast.lookup(.states, action.state) orelse return error.UnknownRecord;
    const segment = ast.lookup(.segments, action.segment) orelse return error.UnknownRecord;
    const cue = ast.lookup(.cues, action.cue) orelse return error.UnknownRecord;
    const mapping = projection.states[state];
    if (mapping.segment_index != segment or mapping.exit_cue_index != cue or ast.tables.cues[cue].kind != .exit or ast.tables.cues[cue].tick != action.expected_tick) return error.UnexpectedCueMembership;
    if (original.len > capacity) return error.DocumentTooLarge;
    if (action.tick == action.expected_tick) return a.dupe(u8, original);
    var fields_buffer: [128]edit.Field = undefined;
    const fields = try edit.fields(&parsed, .{ .table = .cues, .id = action.cue }, &fields_buffer);
    const span = for (fields) |field| {
        if (std.mem.eql(u8, field.name, "tick")) break field.value;
    } else return error.MissingExitCueTick;
    var literal_buffer: [20]u8 = undefined;
    const literal = try std.fmt.bufPrint(&literal_buffer, "{d}", .{action.tick});
    var splices = [_]edge.Splice{.{ .span = span, .text = literal }};
    const result = try edge.spliceSource(a, original, &splices, capacity);
    errdefer a.free(result);
    var checked = try project.parseDiagnosed(a, result, &d.source);
    defer checked.deinit();
    try preserved(ast, checked.sourceAST(), cue, action.tick);
    _ = try graph.profileWithCueTiming(checked.sourceAST(), true, &d.graph);
    return result;
}
pub fn apply(a: std.mem.Allocator, doc: *work.Document, revision: u64, policy_bytes: []const u8, request: Request, action: Action, capacity: usize, diagnostic: ?*Diagnostic) !bool {
    if (doc.revision != revision) return error.StaleRevision;
    const result = try candidate(a, doc.source(), policy_bytes, request, action, @min(capacity, doc.limits.source_bytes), diagnostic);
    defer a.free(result);
    return doc.replace(revision, result);
}
