//! Atomic, explicit V3 graph structure edits over authenticated authored source.
//! Existing records are spliced/reordered, never canonically rewritten. Every
//! surviving semantic field is checked by authored identity before one replace.
//! Membership edits retain all sixteen sound/source assets, append a fresh
//! required unity-gain track within its segment, or remove only the chosen row.
const std = @import("std");
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const edit = @import("sme-author-source-edit");
const edge_edit = @import("sme-author-graph-edge-edit-v3");
const graph = @import("sme-author-graph-source-v3");
const wire = @import("sme-scene-graph-artifact-v3");
const voice = @import("bugu_audio").runtime.virtual_voice;
const compiler = work.document.pipeline.compiler;
const s = compiler.schema;
pub const Request = edge_edit.Request;
pub const Diagnostic = edge_edit.Diagnostic;
pub const digest = edge_edit.digest;
pub const SplitState = struct { state: []const u8, layer: []const u8, new_state: []const u8, new_edge: []const u8 };
pub const MergeState = struct { state: []const u8, expected_predecessor: []const u8, expected_edge: []const u8 };
pub const AddEdge = struct { edge: []const u8, from: []const u8, to: []const u8 };
pub const RemoveEdge = struct { edge: []const u8, expected_from: []const u8, expected_to: []const u8 };
pub const AddLayer = struct { state: []const u8, segment: []const u8, layer: []const u8, sound: []const u8, expected_layer_count: u8 };
pub const RemoveLayer = struct { state: []const u8, segment: []const u8, layer: []const u8, expected_sound: []const u8, expected_gain_db: i8, expected_layer_count: u8 };
pub fn membershipSupported(parsed: *const project.Project) bool {
    return membershipSupportedForRole(parsed, false);
}
pub fn membershipSupportedForRole(parsed: *const project.Project, stinger_arrangement: bool) bool {
    for (parsed.metadata()) |entry| {
        if (std.mem.eql(u8, entry.id, "bugu.fixed-sidechain.v1")) return false;
        if (std.mem.eql(u8, entry.id, "bugu.stinger-overlay.v1") and !stinger_arrangement) return false;
    }
    return true;
}
pub fn validateMembership(op: anytype) !void {
    for ([_][]const u8{ op.state, op.segment, op.layer }) |id| if (!validId(id)) return error.InvalidAuthorId;
    if (op.expected_layer_count < 1 or op.expected_layer_count > 4) return error.InvalidLayerCount;
    if (comptime @TypeOf(op) == AddLayer) {
        // A newly authored ID follows the UI's printable-ID contract. Existing
        // references remain exact identities, including historically authored IDs.
        for (op.layer, 0..) |byte, i| if (byte == 0xc2 and i + 1 < op.layer.len and op.layer[i + 1] >= 0x80 and op.layer[i + 1] <= 0x9f) return error.InvalidAuthorId;
        if (!validId(op.sound)) return error.InvalidAuthorId;
    } else {
        if (!validId(op.expected_sound)) return error.InvalidAuthorId;
        if (op.expected_gain_db < -60 or op.expected_gain_db > 0) return error.InvalidLayerGain;
    }
}
pub const Action = union(enum) { add_layer: AddLayer, remove_layer: RemoveLayer, split_state: SplitState, merge_state: MergeState, add_edge: AddEdge, remove_edge: RemoveEdge };
const tables = [_]s.Table{ .sounds, .states, .themes, .segments, .selectors, .layers, .transitions, .tempos, .tempo_spans, .cues, .fills, .buses, .platforms, .candidates, .transition_paths };
const Row = struct { id: []const u8, origin: u32, added: bool = false };
const Split = struct { donor: graph.StateMapping, layer: u32, state: []const u8, segment: []const u8, selector: []const u8, candidate: []const u8, entry: []const u8, exit: []const u8 };
const Merge = struct { removed: graph.StateMapping, into: graph.StateMapping };
const NewEdge = struct { id: []const u8, path: []const u8, from: []const u8, to: []const u8, order: u32 };
fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128 or !std.unicode.utf8ValidateSlice(id)) return false;
    for (id) |c| if (c < 32 or c == 127) return false;
    return true;
}
fn stateId(id: []const u8) bool {
    if (id.len == 0 or id.len > 32 or !std.ascii.isAlphabetic(id[0])) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}
const Model = struct {
    a: std.mem.Allocator,
    parsed: *const project.Project,
    stinger_arrangement: bool = false,
    rows: [s.table_count]std.ArrayList(Row) = @splat(.empty),
    added_layer: ?AddLayer = null,
    split: ?Split = null,
    merge: ?Merge = null,
    new_edge: ?NewEdge = null,
    fn init(a: std.mem.Allocator, parsed: *const project.Project) !Model {
        var self: Model = .{ .a = a, .parsed = parsed };
        inline for (tables) |table| for (@field(parsed.sourceAST().tables, @tagName(table)), 0..) |_, i| {
            try self.rows[@intFromEnum(table)].append(a, .{ .id = try edge_edit.authorId(parsed.sourceAST(), table, @intCast(i)), .origin = @intCast(i) });
        };
        return self;
    }
    fn at(self: *const Model, table: s.Table) []const Row {
        return self.rows[@intFromEnum(table)].items;
    }
    fn lookup(self: *const Model, table: s.Table, id: []const u8) !u32 {
        for (self.at(table), 0..) |row, i| if (same(id, row.id)) return @intCast(i);
        return error.UnknownRecord;
    }
    fn remap(self: *const Model, table: s.Table, index: u32) !u32 {
        if (index == s.none) return index;
        for (self.at(table), 0..) |row, i| if (!row.added and row.origin == index) return @intCast(i);
        return error.DanglingGraphReference;
    }
    fn fresh(self: *const Model, id: []const u8) !void {
        if (!validId(id)) return error.InvalidAuthorId;
        for (self.parsed.sourceAST().authors) |author| if (same(author.id, id)) return error.DuplicateRecord;
        for (self.rows) |rows| for (rows.items) |row| if (same(row.id, id)) return error.DuplicateRecord;
    }
    fn clone(self: *Model, table: s.Table, id: []const u8, origin: u32) !void {
        try self.fresh(id);
        try self.rows[@intFromEnum(table)].append(self.a, .{ .id = id, .origin = origin, .added = true });
    }
    fn remove(self: *Model, table: s.Table, index: u32) !void {
        const current = try self.remap(table, index);
        _ = self.rows[@intFromEnum(table)].orderedRemove(current);
    }
    fn suffix(self: *Model, id: []const u8, tail: []const u8) ![]const u8 {
        return std.mem.concat(self.a, u8, &.{ id, tail });
    }
    fn membershipMapping(self: *const Model, projection: graph.Projection, op: anytype) !graph.StateMapping {
        try validateMembership(op);
        if (!membershipSupportedForRole(self.parsed, self.stinger_arrangement)) return error.UnsupportedLayerMembershipProfile;
        const ast = self.parsed.sourceAST();
        const state = ast.lookup(.states, op.state) orelse return error.UnknownRecord;
        const segment = ast.lookup(.segments, op.segment) orelse return error.UnknownRecord;
        const mapping = projection.states[state];
        if (mapping.segment_index != segment) return error.UnexpectedLayerMembership;
        if (mapping.layer_range.count != op.expected_layer_count) return error.UnexpectedLayerCount;
        return mapping;
    }
    fn addLayer(self: *Model, projection: graph.Projection, op: AddLayer) !void {
        const mapping = try self.membershipMapping(projection, op);
        if (mapping.layer_range.count >= 4) return error.SceneTrackLimit;
        if (self.at(.layers).len >= 16) return error.GraphTrackLimit;
        const ast = self.parsed.sourceAST();
        const sound = ast.lookup(.sounds, op.sound) orelse return error.UnknownRecord;
        for (ast.tables.layers) |layer| if (layer.sound == sound) return error.SoundAlreadyAssigned;
        try self.clone(.layers, op.layer, mapping.layer_range.first);
        self.added_layer = op;
        try self.groupLayers();
    }
    fn removeLayer(self: *Model, projection: graph.Projection, op: RemoveLayer) !void {
        const mapping = try self.membershipMapping(projection, op);
        const ast = self.parsed.sourceAST();
        const index = ast.lookup(.layers, op.layer) orelse return error.UnknownRecord;
        const layer = ast.tables.layers[index];
        if (layer.segment != mapping.segment_index or index < mapping.layer_range.first or index >= mapping.layer_range.first + mapping.layer_range.count) return error.UnexpectedLayerMembership;
        const sound = ast.lookup(.sounds, op.expected_sound) orelse return error.UnknownRecord;
        if (layer.sound != sound) return error.UnexpectedLayerSound;
        if (layer.gain_db != @as(f32, @floatFromInt(op.expected_gain_db))) return error.UnexpectedLayerGain;
        if (mapping.layer_range.count <= 1) return error.LastSceneTrack;
        try self.remove(.layers, index);
        try self.groupLayers();
    }
    fn addEdge(self: *Model, op: AddEdge) !void {
        if (self.at(.transitions).len >= 8) return error.GraphEdgeLimit;
        if (!validId(op.edge) or op.edge.len > 123) return error.InvalidAuthorId;
        _ = try self.lookup(.states, op.from);
        _ = try self.lookup(.states, op.to);
        var order: u32 = 0;
        for (self.parsed.sourceAST().tables.transitions) |old| order = @max(order, old.authored_order);
        order = std.math.add(u32, order, 1) catch return error.AuthoredOrderOverflow;
        const path = try self.suffix(op.edge, "-path");
        try self.clone(.transitions, op.edge, 0);
        try self.clone(.transition_paths, path, 0);
        self.new_edge = .{ .id = op.edge, .path = path, .from = op.from, .to = op.to, .order = order };
    }
    fn removeEdge(self: *Model, op: RemoveEdge) !void {
        const ast = self.parsed.sourceAST();
        const index = ast.lookup(.transitions, op.edge) orelse return error.UnknownRecord;
        const from = ast.lookup(.states, op.expected_from) orelse return error.UnknownRecord;
        const to = ast.lookup(.states, op.expected_to) orelse return error.UnknownRecord;
        const value = ast.tables.transitions[index];
        if (value.from != from or value.to != to) return error.UnexpectedEdgeMembership;
        try self.remove(.transition_paths, value.paths.first);
        try self.remove(.transitions, index);
    }
    fn splitState(self: *Model, projection: graph.Projection, op: SplitState) !void {
        const ast = self.parsed.sourceAST();
        if (self.at(.states).len >= 8) return error.GraphStateLimit;
        if (!stateId(op.new_state)) return error.InvalidAuthorId;
        const state = ast.lookup(.states, op.state) orelse return error.UnknownRecord;
        const layer = ast.lookup(.layers, op.layer) orelse return error.UnknownRecord;
        const donor = projection.states[state];
        if (ast.tables.layers[layer].segment != donor.segment_index) return error.UnexpectedLayerSegment;
        if (donor.layer_range.count < 2) return error.LastSceneTrack;
        const split: Split = .{ .donor = donor, .layer = layer, .state = op.new_state, .segment = try self.suffix(op.new_state, "-segment"), .selector = try self.suffix(op.new_state, "-selector"), .candidate = try self.suffix(op.new_state, "-candidate"), .entry = try self.suffix(op.new_state, "-entry"), .exit = try self.suffix(op.new_state, "-exit") };
        try self.clone(.states, split.state, state);
        try self.clone(.segments, split.segment, donor.segment_index);
        try self.clone(.selectors, split.selector, donor.selector_index);
        try self.clone(.candidates, split.candidate, donor.candidate_index);
        try self.clone(.cues, split.entry, donor.entry_cue_index);
        try self.clone(.cues, split.exit, donor.exit_cue_index);
        self.split = split;
        try self.addEdge(.{ .edge = op.new_edge, .from = op.state, .to = op.new_state });
        try self.groupLayers();
    }
    fn mergeState(self: *Model, projection: graph.Projection, op: MergeState) !void {
        const ast = self.parsed.sourceAST();
        const state = ast.lookup(.states, op.state) orelse return error.UnknownRecord;
        const predecessor = ast.lookup(.states, op.expected_predecessor) orelse return error.UnknownRecord;
        const edge = ast.lookup(.transitions, op.expected_edge) orelse return error.UnknownRecord;
        if (state == ast.metadata.initial_state) return error.InitialStateCannotMerge;
        if (ast.tables.states.len <= 2) return error.GraphStateMinimum;
        var incoming: usize = 0;
        for (ast.tables.transitions, 0..) |transition, i| {
            if (transition.from == state) return error.MergeRequiresLeaf;
            if (transition.to == state) {
                incoming += 1;
                if (i != edge or transition.from != predecessor) return error.UnexpectedEdgeMembership;
            }
        }
        if (incoming != 1) return error.MergeRequiresSingleIncoming;
        const removed = projection.states[state];
        const into = projection.states[predecessor];
        if (removed.layer_range.count + into.layer_range.count > 4) return error.SceneTrackLimit;
        self.merge = .{ .removed = removed, .into = into };
        try self.removeEdge(.{ .edge = op.expected_edge, .expected_from = op.expected_predecessor, .expected_to = op.state });
        try self.remove(.states, state);
        try self.remove(.segments, removed.segment_index);
        try self.remove(.selectors, removed.selector_index);
        try self.remove(.candidates, removed.candidate_index);
        try self.remove(.cues, removed.entry_cue_index);
        try self.remove(.cues, removed.exit_cue_index);
        try self.groupLayers();
    }
    fn layerSegment(self: *const Model, row: Row) !u32 {
        const old = self.parsed.sourceAST().tables.layers[row.origin].segment;
        if (self.split) |split| if (row.origin == split.layer) return self.lookup(.segments, split.segment);
        if (self.merge) |merge| if (old == merge.removed.segment_index) return self.remap(.segments, merge.into.segment_index);
        return self.remap(.segments, old);
    }
    fn groupLayers(self: *Model) !void {
        var rows: std.ArrayList(Row) = .empty;
        for (self.at(.segments), 0..) |_, segment| for (self.at(.layers)) |row| {
            if (try self.layerSegment(row) == segment) try rows.append(self.a, row);
        };
        if (rows.items.len != self.at(.layers).len) return error.InvalidGraphStructureEdit;
        self.rows[@intFromEnum(s.Table.layers)] = rows;
    }
    fn range(self: *const Model, table: s.Table, old: s.Range) !s.Range {
        if (old.count == 0) return old;
        const first = try self.remap(table, old.first);
        for (0..old.count) |offset| if (try self.remap(table, old.first + @as(u32, @intCast(offset))) != first + offset) return error.InvalidGraphStructureEdit;
        return .{ .first = first, .count = old.count };
    }
    fn ref(self: *const Model, comptime table: s.Table, comptime field: []const u8, row: Row, old: u32, target: s.Table) !u32 {
        if (comptime table == .layers and same(field, "segment")) return self.layerSegment(row);
        if (row.added) {
            if (self.split) |split| {
                if (comptime table == .states and same(field, "selector")) return self.lookup(.selectors, split.selector);
                if (comptime (table == .candidates or table == .cues) and same(field, "segment")) return self.lookup(.segments, split.segment);
            }
            if (self.new_edge) |edge| {
                if (comptime table == .transitions and same(field, "from")) return self.lookup(.states, edge.from);
                if (comptime table == .transitions and same(field, "to")) return self.lookup(.states, edge.to);
                if (comptime table == .transition_paths and same(field, "transition")) return self.lookup(.transitions, edge.id);
                if (comptime table == .transitions and same(field, "selector")) {
                    const state_row = self.at(.states)[try self.lookup(.states, edge.to)];
                    if (state_row.added) return self.lookup(.selectors, self.split.?.selector);
                    return self.remap(.selectors, self.parsed.sourceAST().tables.states[state_row.origin].selector);
                }
                if (comptime (table == .transitions or table == .transition_paths) and (same(field, "source_exit") or same(field, "target_entry"))) {
                    const state_name = if (comptime same(field, "source_exit")) edge.from else edge.to;
                    const state_row = self.at(.states)[try self.lookup(.states, state_name)];
                    if (state_row.added) return self.lookup(.cues, if (comptime same(field, "source_exit")) self.split.?.exit else self.split.?.entry);
                    const ast = self.parsed.sourceAST();
                    const selector = ast.tables.states[state_row.origin].selector;
                    const segment = ast.tables.candidates[ast.tables.selectors[selector].candidates.first].segment;
                    for (self.at(.cues), 0..) |cue_row, i| {
                        const cue = ast.tables.cues[cue_row.origin];
                        const kind: s.CueKind = if (comptime same(field, "source_exit")) .exit else .entry;
                        if (!cue_row.added and cue.segment == segment and cue.kind == kind) return @intCast(i);
                    }
                    return error.InvalidGraphStructureEdit;
                }
            }
        }
        // This is only the validated inert zero-step sentinel, never an active fill.
        if (comptime table == .fills and same(field, "source_exit")) {
            if (self.merge) |merge| if (old == merge.removed.exit_cue_index) return self.remap(.cues, merge.into.exit_cue_index);
        }
        if (old == s.none or self.at(target).len == 0) return old;
        return self.remap(target, old);
    }
    fn expected(self: *const Model, comptime table: s.Table, row: Row) !s.Record(table) {
        @setEvalBranchQuota(100_000);
        var value = @field(self.parsed.sourceAST().tables, @tagName(table))[row.origin];
        const T = s.Record(table);
        if (comptime @hasField(T, "key")) {
            if (row.added) value.key.id = try s.music.hashName(row.id);
        }
        inline for (std.meta.fields(T)) |field| {
            if (comptime field.type == u32) {
                if (try compiler.referenceTarget(table, field.name, null)) |target| @field(value, field.name) = try self.ref(table, field.name, row, @field(value, field.name), target.table);
            }
        }
        if (comptime table == .segments) {
            var layers: s.Range = .{};
            const index = try self.lookup(.segments, row.id);
            for (self.at(.layers), 0..) |layer, i| if (try self.layerSegment(layer) == index) {
                if (layers.count == 0) layers.first = @intCast(i) else if (i != layers.first + layers.count) return error.InvalidGraphStructureEdit;
                layers.count += 1;
            };
            value.layers = layers;
            value.cues = if (row.added) .{ .first = try self.lookup(.cues, self.split.?.entry), .count = 2 } else try self.range(.cues, value.cues);
        }
        if (comptime table == .selectors) value.candidates = if (row.added) .{ .first = try self.lookup(.candidates, self.split.?.candidate), .count = 1 } else try self.range(.candidates, value.candidates);
        if (comptime table == .transitions) {
            value.paths = if (row.added) .{ .first = try self.lookup(.transition_paths, self.new_edge.?.path), .count = 1 } else try self.range(.transition_paths, value.paths);
            if (row.added) value.authored_order = self.new_edge.?.order;
        }
        if (comptime table == .layers) if (row.added) {
            const op = self.added_layer orelse return error.InvalidGraphStructureEdit;
            value.sound = try self.lookup(.sounds, op.sound);
            value.gain_db = 0;
            value.required = 1;
        };
        return value;
    }
    fn verify(self: *const Model, after: *const compiler.SourceAST) !void {
        @setEvalBranchQuota(100_000);
        const before = self.parsed.sourceAST();
        var metadata = before.metadata;
        metadata.initial_state = try self.remap(.states, metadata.initial_state);
        metadata.profile = try self.remap(.platforms, metadata.profile);
        if (!std.meta.eql(metadata, after.metadata) or after.music_policy != null) return error.InvalidGraphStructureEdit;
        var author_count: usize = before.authors.len;
        inline for (std.meta.fields(s.Tables)) |field| {
            const table: s.Table = @field(s.Table, field.name);
            if (comptime table == .beat_groups) {
                if (!std.mem.eql(u8, before.tables.beat_groups, after.tables.beat_groups)) return error.InvalidGraphStructureEdit;
            } else if (comptime table != .strings and table != .string_data) {
                if (@field(after.tables, field.name).len != self.at(table).len) return error.InvalidGraphStructureEdit;
            }
        }
        inline for (tables) |table| {
            author_count = author_count - @field(before.tables, @tagName(table)).len + self.at(table).len;
            for (self.at(table), 0..) |row, i| {
                const actual_index = after.lookup(table, row.id) orelse return error.InvalidGraphStructureEdit;
                if (actual_index != @as(u32, @intCast(i))) return error.InvalidGraphStructureEdit;
                var expected_value = try self.expected(table, row);
                const actual = @field(after.tables, @tagName(table))[i];
                if (comptime @hasField(s.Record(table), "key")) expected_value.key.name = actual.key.name;
                if (comptime table == .platforms) expected_value.profile_hash = voice.platformHash(expected_value);
                if (!std.meta.eql(expected_value, actual)) return error.InvalidGraphStructureEdit;
            }
        }
        // Explicit authored string records are not graph members. Their original
        // source spans remain untouched, including text that is not interned by
        // a graph key; only automatically derived string-pool indices may vary.
        for (before.authors) |author| if (author.table == .strings) {
            const actual_index = after.lookup(.strings, author.id) orelse return error.InvalidGraphStructureEdit;
            const old_string = before.tables.strings[author.index].bytes;
            const new_string = after.tables.strings[actual_index].bytes;
            if (!same(before.tables.string_data[old_string.first..][0..old_string.count], after.tables.string_data[new_string.first..][0..new_string.count])) return error.InvalidGraphStructureEdit;
        };
        for (before.authors) |author| if (author.table == .beat_groups) {
            if ((after.lookup(.beat_groups, author.id) orelse return error.InvalidGraphStructureEdit) != author.index) return error.InvalidGraphStructureEdit;
        };
        if (after.authors.len != author_count or before.sound_sources.len != after.sound_sources.len) return error.InvalidGraphStructureEdit;
        for (before.sound_sources) |old| {
            const id = try edge_edit.authorId(before, .sounds, old.sound);
            const sound = after.lookup(.sounds, id) orelse return error.InvalidGraphStructureEdit;
            const actual = for (after.sound_sources) |item| {
                if (item.sound == sound) break item;
            } else return error.InvalidGraphStructureEdit;
            if (!same(old.path, actual.path) or (old.import == null) != (actual.import == null)) return error.InvalidGraphStructureEdit;
            if (old.import) |old_import| {
                var compare = actual.import.?;
                if (compare.markers.len != 0 or old_import.markers.len != 0) return error.InvalidGraphStructureEdit;
                compare.markers = old_import.markers;
                if (!std.meta.eql(old_import, compare)) return error.InvalidGraphStructureEdit;
            }
        }
    }
};

const Assignment = struct { name: []const u8, literal: []const u8 };
fn present(fields: []const edit.Field, name: []const u8) ?edit.Span {
    for (fields) |field| if (same(field.name, name)) return field.value;
    return null;
}
fn renderedRecord(model: *const Model, comptime table: s.Table, row: Row, terminate: bool) ![]const u8 {
    const a = model.a;
    const ast = model.parsed.sourceAST();
    const origin_id = try edge_edit.authorId(ast, table, row.origin);
    const record: edit.Record = .{ .table = table, .id = origin_id };
    const span = try edit.recordSpan(model.parsed, record);
    var storage: [128]edit.Field = undefined;
    const fields = try edit.fields(model.parsed, record, &storage);
    const old = @field(ast.tables, @tagName(table))[row.origin];
    const expected = try model.expected(table, row);
    var assignments: std.ArrayList(Assignment) = .empty;
    if (row.added) try assignments.append(a, .{ .name = "id", .literal = try edge_edit.quoted(a, row.id) });
    inline for (std.meta.fields(s.Record(table))) |field| {
        if (comptime !same(field.name, "key")) {
            const before = @field(old, field.name);
            const after = @field(expected, field.name);
            if (comptime field.type == u32) {
                if (try compiler.referenceTarget(table, field.name, null)) |target| {
                    if (after != s.none and model.at(target.table).len != 0) {
                        const desired_id = model.at(target.table)[after].id;
                        const old_id = try edge_edit.authorId(ast, target.table, before);
                        if (!same(desired_id, old_id) or (present(fields, field.name) == null and before != after)) try assignments.append(a, .{ .name = field.name, .literal = try edge_edit.quoted(a, desired_id) });
                    } else if (before != after) return error.InvalidGraphStructureEdit;
                } else if (before != after) try assignments.append(a, .{ .name = field.name, .literal = try std.fmt.allocPrint(a, "{d}", .{after}) });
            } else if (comptime field.type == f32) {
                if (before != after) try assignments.append(a, .{ .name = field.name, .literal = try std.fmt.allocPrint(a, "{d}", .{after}) });
            } else if (comptime field.type == s.Range) {
                if (!std.meta.eql(before, after)) try assignments.append(a, .{ .name = field.name, .literal = try std.fmt.allocPrint(a, "{{first={d},count={d}}}", .{ after.first, after.count }) });
            } else if (!std.meta.eql(before, after)) return error.InvalidGraphStructureEdit;
        }
    }
    const original = model.parsed.originalSource()[span.start..span.end];
    const newline = if (std.mem.indexOf(u8, original, "\r\n") != null) "\r\n" else "\n";
    var splices: std.ArrayList(edge_edit.Splice) = .empty;
    var missing: std.ArrayList(u8) = .empty;
    for (assignments.items) |assignment| {
        if (present(fields, assignment.name)) |found| {
            try splices.append(a, .{ .span = .{ .start = found.start - span.start, .end = found.end - span.start }, .text = assignment.literal });
        } else {
            if (missing.items.len == 0 and original.len != 0 and original[original.len - 1] != '\n') try missing.appendSlice(a, newline);
            try missing.appendSlice(a, assignment.name);
            try missing.appendSlice(a, " = ");
            try missing.appendSlice(a, assignment.literal);
            try missing.appendSlice(a, newline);
        }
    }
    if (missing.items.len != 0) try splices.append(a, .{ .span = .{ .start = original.len, .end = original.len }, .text = missing.items });
    const changed = try edge_edit.spliceSource(a, original, splices.items, std.math.maxInt(usize));
    // A moved last record needs a terminator before the following record.
    if (terminate and changed.len != 0 and changed[changed.len - 1] != '\n') return std.mem.concat(a, u8, &.{ changed, newline });
    return changed;
}
fn render(model: *const Model, capacity: usize) ![]u8 {
    const a = model.a;
    var splices: std.ArrayList(edge_edit.Splice) = .empty;
    var appended: std.ArrayList(u8) = .empty;
    inline for (tables) |table| {
        const old_count = @field(model.parsed.sourceAST().tables, @tagName(table)).len;
        const rows = model.at(table);
        for (0..old_count) |i| {
            const id = try edge_edit.authorId(model.parsed.sourceAST(), table, @intCast(i));
            const span = try edit.recordSpan(model.parsed, .{ .table = table, .id = id });
            const text = if (i < rows.len) try renderedRecord(model, table, rows[i], span.end < model.parsed.originalSource().len) else "";
            if (!same(model.parsed.originalSource()[span.start..span.end], text)) try splices.append(a, .{ .span = span, .text = text });
        }
        if (rows.len > old_count) for (rows[old_count..]) |row| {
            try appended.appendSlice(a, try renderedRecord(model, table, row, true));
        };
    }
    // Keep appended records in the final replacement when the original last
    // record was changed: disjoint spans also make all splice sorting unambiguous.
    const source = model.parsed.originalSource();
    if (appended.items.len != 0) {
        const prefix = if (source.len != 0 and source[source.len - 1] != '\n') (if (std.mem.indexOf(u8, source, "\r\n") != null) "\r\n" else "\n") else "";
        try splices.append(a, .{ .span = .{ .start = source.len, .end = source.len }, .text = try std.mem.concat(a, u8, &.{ prefix, appended.items }) });
    }
    return edge_edit.spliceSource(a, source, splices.items, capacity);
}

/// New IDs use state-{segment,selector,candidate,entry,exit} suffixes and
/// edge-path, and must be fresh across every authored table. Split moves one
/// existing layer. Merge only absorbs a noninitial leaf's complete layer set
/// into its unique predecessor. The inert zero-step fill's removed exit alone
/// is rebound to the predecessor exit. Layer membership changes reuse only
/// unassigned retained sounds and authenticate current count/sound/gain. No
/// sound/source is added or removed; platform string-pool hashes are rebound.
pub fn candidate(a: std.mem.Allocator, supplied: *const project.Project, policy_bytes: []const u8, request: Request, action: Action, capacity: usize, diagnostic_out: ?*Diagnostic) ![]u8 {
    var local: Diagnostic = .{};
    const diagnostic = diagnostic_out orelse &local;
    diagnostic.* = .{};
    if (!same(&request.expected_source_sha256, &digest(supplied.originalSource()))) return error.StaleGraphSource;
    if (!same(&request.expected_policy_sha256, &digest(policy_bytes))) return error.StaleGraphPolicy;
    const policy = try wire.Policy.parseSupported(a, policy_bytes);
    try policy.validate(a);
    var authoritative = try project.parseDiagnosed(a, supplied.originalSource(), &diagnostic.source);
    defer authoritative.deinit();
    const projection = try graph.profileSupported(authoritative.sourceAST(), policy, &diagnostic.graph);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var model = try Model.init(arena.allocator(), &authoritative);
    model.stinger_arrangement = request.constant_tempo_stinger_arrangement and policy.constant_bpm != null and !policy.cue_exit_timing;
    switch (action) {
        .add_layer => |op| try model.addLayer(projection, op),
        .remove_layer => |op| try model.removeLayer(projection, op),
        .split_state => |op| try model.splitState(projection, op),
        .merge_state => |op| try model.mergeState(projection, op),
        .add_edge => |op| try model.addEdge(op),
        .remove_edge => |op| try model.removeEdge(op),
    }
    const text = try render(&model, capacity);
    var parsed = try project.parseDiagnosed(a, text, &diagnostic.source);
    defer parsed.deinit();
    const rebound = try edge_edit.rebindPlatform(a, &authoritative, &parsed, capacity);
    errdefer a.free(rebound);
    var checked = try project.parseDiagnosed(a, rebound, &diagnostic.source);
    defer checked.deinit();
    try model.verify(checked.sourceAST());
    try edge_edit.preserveMetadata(&authoritative, &checked);
    _ = try graph.profileSupported(checked.sourceAST(), policy, &diagnostic.graph);
    return rebound;
}
pub fn apply(a: std.mem.Allocator, doc: *work.Document, revision: u64, policy: []const u8, request: Request, action: Action, capacity: usize, diagnostic_out: ?*Diagnostic) !bool {
    var local: Diagnostic = .{};
    const diagnostic = diagnostic_out orelse &local;
    diagnostic.* = .{};
    if (doc.revision != revision) return error.StaleRevision;
    var parsed = try doc.snapshot(a, &diagnostic.source);
    defer parsed.deinit();
    const text = try candidate(a, &parsed, policy, request, action, @min(capacity, doc.limits.source_bytes), diagnostic);
    defer a.free(text);
    return doc.replace(revision, text);
}
pub fn splitStateCandidate(a: std.mem.Allocator, p: *const project.Project, policy: []const u8, req: Request, op: SplitState, cap: usize, d: ?*Diagnostic) ![]u8 {
    return candidate(a, p, policy, req, .{ .split_state = op }, cap, d);
}
pub fn mergeStateCandidate(a: std.mem.Allocator, p: *const project.Project, policy: []const u8, req: Request, op: MergeState, cap: usize, d: ?*Diagnostic) ![]u8 {
    return candidate(a, p, policy, req, .{ .merge_state = op }, cap, d);
}
pub fn addEdgeCandidate(a: std.mem.Allocator, p: *const project.Project, policy: []const u8, req: Request, op: AddEdge, cap: usize, d: ?*Diagnostic) ![]u8 {
    return candidate(a, p, policy, req, .{ .add_edge = op }, cap, d);
}
pub fn removeEdgeCandidate(a: std.mem.Allocator, p: *const project.Project, policy: []const u8, req: Request, op: RemoveEdge, cap: usize, d: ?*Diagnostic) ![]u8 {
    return candidate(a, p, policy, req, .{ .remove_edge = op }, cap, d);
}
pub fn splitState(a: std.mem.Allocator, doc: *work.Document, rev: u64, policy: []const u8, req: Request, op: SplitState, cap: usize, d: ?*Diagnostic) !bool {
    return apply(a, doc, rev, policy, req, .{ .split_state = op }, cap, d);
}
pub fn mergeState(a: std.mem.Allocator, doc: *work.Document, rev: u64, policy: []const u8, req: Request, op: MergeState, cap: usize, d: ?*Diagnostic) !bool {
    return apply(a, doc, rev, policy, req, .{ .merge_state = op }, cap, d);
}
pub fn addEdge(a: std.mem.Allocator, doc: *work.Document, rev: u64, policy: []const u8, req: Request, op: AddEdge, cap: usize, d: ?*Diagnostic) !bool {
    return apply(a, doc, rev, policy, req, .{ .add_edge = op }, cap, d);
}
pub fn removeEdge(a: std.mem.Allocator, doc: *work.Document, rev: u64, policy: []const u8, req: Request, op: RemoveEdge, cap: usize, d: ?*Diagnostic) !bool {
    return apply(a, doc, rev, policy, req, .{ .remove_edge = op }, cap, d);
}
