//! One source-authored timing-table transaction. Source Map is authoritative;
//! no frames or media bytes are accepted from the editing caller.
const std = @import("std");
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const edit = @import("sme-author-source-edit");
const edge = @import("sme-author-graph-edge-edit-v3");
const validation = @import("sme-author-authored-scene-validation-v1");
const s = work.document.pipeline.compiler.schema;

pub const Region = struct { id: []const u8, start_tick: u64, end_tick: u64, milli_bpm: u32 };
pub const ExitCue = struct { id: []const u8, tick: u64 };
pub const Transition = struct { id: []const u8, fade_ticks: u64 };
pub const Action = struct { tempo_id: []const u8, loop_end_tick: u64, regions: []const Region, exit_cues: []const ExitCue, transitions: []const Transition };
pub const Request = edge.Request;
fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn identifier(id: []const u8) !void {
    if (id.len == 0 or id.len > s.Limits.id_bytes or !std.ascii.isAlphabetic(id[0])) return error.InvalidAuthorId;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidAuthorId;
}
pub fn validateEditorSource(parsed: *const project.Project) !void {
    for (parsed.sourceAST().authors) |record| switch (record.table) {
        .tempos, .tempo_spans, .cues, .transitions => try identifier(record.id),
        else => {},
    };
}
fn author(ast: anytype, table: s.Table, index: usize) ![]const u8 {
    for (ast.authors) |record| if (record.table == table and record.index == index) return record.id;
    return error.UnknownRecord;
}
fn field(parsed: *const project.Project, table: s.Table, id: []const u8, key: []const u8) !edit.Span {
    var storage: [128]edit.Field = undefined;
    for (try edit.fields(parsed, .{ .table = table, .id = id }, &storage)) |f| if (same(f.name, key)) return f.value;
    return error.MissingTimingField;
}
fn preserved(before: *const project.Project, after: *const project.Project, action: Action) !void {
    @setEvalBranchQuota(100000);
    const left = before.sourceAST();
    const right = after.sourceAST();
    if (!std.meta.eql(left.metadata, right.metadata)) return error.InvalidAuthoredTimingEdit;
    // Tempo-span labels may change; all other source identities remain exact.
    for (left.authors) |old| {
        if (old.table == .tempo_spans) continue;
        if (!same(old.id, try author(right, old.table, old.index))) return error.InvalidAuthoredTimingEdit;
    }
    inline for (std.meta.fields(s.Tables)) |f| {
        const table: s.Table = @field(s.Table, f.name);
        if (comptime table != .strings and table != .string_data and table != .tempo_spans) {
            const olds = @field(left.tables, f.name);
            const news = @field(right.tables, f.name);
            if (olds.len != news.len) return error.InvalidAuthoredTimingEdit;
            for (olds, news, 0..) |old, next, i| {
                var expected = old;
                const T = s.Record(table);
                if (comptime @typeInfo(T) == .@"struct") {
                    if (comptime @hasField(T, "key")) expected.key.name = next.key.name;
                }
                if (comptime table == .tempos) {
                    expected.spans = .{ .first = 0, .count = @intCast(action.regions.len) };
                    expected.loop_end_tick = action.loop_end_tick;
                }
                if (comptime table == .cues) {
                    if (old.kind == .exit) {
                        const id = try author(left, .cues, i);
                        for (action.exit_cues) |q| if (same(q.id, id)) {
                            expected.tick = q.tick;
                            break;
                        };
                    }
                }
                if (comptime table == .transitions) {
                    const id = try author(left, .transitions, i);
                    for (action.transitions) |t| if (same(t.id, id)) {
                        expected.fade_ticks = t.fade_ticks;
                        break;
                    };
                }
                if (!std.meta.eql(expected, next)) return error.InvalidAuthoredTimingEdit;
            }
        }
    }
    if (right.tables.tempo_spans.len != action.regions.len) return error.InvalidAuthoredTimingEdit;
    for (right.tables.tempo_spans, action.regions, 0..) |span, region, i| {
        if (!same(region.id, try author(right, .tempo_spans, i)) or !std.meta.eql(span, s.TempoSpan{ .start_tick = region.start_tick, .end_tick = region.end_tick, .start_milli_bpm = region.milli_bpm, .end_milli_bpm = region.milli_bpm })) return error.InvalidAuthoredTimingEdit;
    }
    if (left.sound_sources.len != right.sound_sources.len or before.metadata().len != after.metadata().len) return error.InvalidAuthoredTimingEdit;
    for (left.sound_sources, right.sound_sources) |old, next| {
        if (old.sound != next.sound or !same(old.path, next.path) or (old.import == null) != (next.import == null)) return error.InvalidAuthoredTimingEdit;
        if (old.import) |decl| {
            var comparable = next.import.?;
            if (decl.markers.len != 0 or comparable.markers.len != 0) return error.InvalidAuthoredTimingEdit;
            comparable.markers = decl.markers;
            if (!std.meta.eql(decl, comparable)) return error.InvalidAuthoredTimingEdit;
        }
    }
    for (before.metadata(), after.metadata()) |old, next| if (!same(old.id, next.id) or !same(old.value, next.value)) return error.InvalidAuthoredTimingEdit;
}

pub fn candidate(a: std.mem.Allocator, original: []const u8, policy: []const u8, request: Request, action: Action, capacity: usize) ![]u8 {
    if (!std.mem.eql(u8, &request.expected_source_sha256, &edge.digest(original))) return error.StaleGraphSource;
    if (!std.mem.eql(u8, &request.expected_policy_sha256, &edge.digest(policy))) return error.StaleGraphPolicy;
    const config = try validation.Policy.parse(a, policy);
    var before = try project.parse(a, original);
    defer before.deinit();
    try validateEditorSource(&before);
    const ast = before.sourceAST();
    const previous = try validation.source.projectTiming(a, ast, config, null);
    if (action.regions.len == 0 or action.regions.len > config.max_regions or action.regions.len > 8 or action.exit_cues.len != previous.state_count or action.transitions.len != previous.edge_count) return error.InvalidAuthoredTimingEdit;
    if (!same(action.tempo_id, try author(ast, .tempos, 0))) return error.UnknownRecord;
    var cursor: u64 = 0;
    for (action.regions, 0..) |region, i| {
        try identifier(region.id);
        if (region.start_tick != cursor or region.end_tick <= cursor or region.start_tick % 3840 != 0 or region.end_tick % 3840 != 0 or region.milli_bpm < 1000 or region.milli_bpm > 1000000) return error.InvalidAuthoredTimingEdit;
        for (action.regions[0..i]) |prior| if (same(prior.id, region.id)) return error.DuplicateField;
        cursor = region.end_tick;
    }
    if (cursor != action.loop_end_tick or action.regions[0].milli_bpm != action.regions[action.regions.len - 1].milli_bpm) return error.InvalidAuthoredTimingEdit;
    var cue_seen: [16]bool = @splat(false);
    for (action.exit_cues) |cue| {
        const index = ast.lookup(.cues, cue.id) orelse return error.UnknownRecord;
        if (index >= cue_seen.len or cue_seen[index] or ast.tables.cues[index].kind != .exit) return error.InvalidAuthoredTimingEdit;
        cue_seen[index] = true;
    }
    var edge_seen: [8]bool = @splat(false);
    for (action.transitions) |transition| {
        const index = ast.lookup(.transitions, transition.id) orelse return error.UnknownRecord;
        if (index >= edge_seen.len or edge_seen[index]) return error.InvalidAuthoredTimingEdit;
        edge_seen[index] = true;
    }
    // Separate scratch owns only splice literals, never the returned source.
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var regions: std.ArrayList(u8) = .empty;
    for (action.regions) |region| try regions.appendSlice(tmp, try std.fmt.allocPrint(tmp, "[[tempo_spans]]\nid=\"{s}\"\nstart_tick={d}\nend_tick={d}\nstart_milli_bpm={d}\nend_milli_bpm={d}\nnumerator=4\ndenominator=4\n\n", .{ region.id, region.start_tick, region.end_tick, region.milli_bpm, region.milli_bpm }));
    var changes: std.ArrayList(edge.Splice) = .empty;
    for (ast.tables.tempo_spans, 0..) |_, i| try changes.append(tmp, .{ .span = try edit.recordSpan(&before, .{ .table = .tempo_spans, .id = try author(ast, .tempo_spans, i) }), .text = if (i == 0) regions.items else "" });
    try changes.append(tmp, .{ .span = try field(&before, .tempos, action.tempo_id, "spans"), .text = try std.fmt.allocPrint(tmp, "{{first=0,count={d}}}", .{action.regions.len}) });
    try changes.append(tmp, .{ .span = try field(&before, .tempos, action.tempo_id, "loop_end_tick"), .text = try std.fmt.allocPrint(tmp, "{d}", .{action.loop_end_tick}) });
    for (action.exit_cues) |cue| try changes.append(tmp, .{ .span = try field(&before, .cues, cue.id, "tick"), .text = try std.fmt.allocPrint(tmp, "{d}", .{cue.tick}) });
    for (action.transitions) |transition| try changes.append(tmp, .{ .span = try field(&before, .transitions, transition.id, "fade_ticks"), .text = try std.fmt.allocPrint(tmp, "{d}", .{transition.fade_ticks}) });
    const result = try edge.spliceSource(a, original, changes.items, capacity);
    errdefer a.free(result);
    var after = try project.parse(a, result);
    defer after.deinit();
    try preserved(&before, &after, action);
    const next = try validation.source.projectTiming(a, after.sourceAST(), config, null);
    if (next.loop_frames != previous.loop_frames) return error.AuthoredMediaDurationChanged;
    return result;
}
pub fn apply(a: std.mem.Allocator, doc: *work.Document, revision: u64, policy: []const u8, request: Request, action: Action, capacity: usize) !bool {
    if (doc.revision != revision) return error.StaleRevision;
    const next = try candidate(a, doc.source(), policy, request, action, @min(capacity, doc.limits.source_bytes));
    defer a.free(next);
    return doc.replace(revision, next);
}
