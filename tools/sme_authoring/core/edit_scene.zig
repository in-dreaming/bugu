//! Non-destructive fixed-scene orchestration edits. Original project is read-only.
//! Actual Workspace validation/save runs only inside a fresh private publication.
const std = @import("std");
const audio = @import("bugu_audio");
const work = @import("sme-author-workspace");
const source_edit = @import("sme-author-source-edit");
const project = @import("sme-author-project");
pub const pipeline = @import("sme-author-pipeline");
const bundle = @import("sme-author-scene-bundle");
const shared = bundle.shared;
const publication = @import("sme-author-publication");
pub const max_plan_bytes = 16 * 1024;
pub const max_project_bytes = 64 * 1024;
pub const max_receipt_bytes = 32 * 1024;
pub const max_provenance_bytes = 64 * 1024;
pub const max_media_bytes = 16 * 1024 * 1024;
pub const max_history_bytes = 2 * 1024 * 1024;
pub const max_generations = 8;
pub const plan_schema = "bugu.sme.scene-edit/v1";
pub const variable_plan_schema = "bugu.sme.scene-edit/v2";
pub const Operation = enum { swap, gain, exchange, add_track, remove_track, undo, redo, validate, save };
pub const Action = struct { operation: Operation, document_id: u64, expected_revision: u64, swap: ?source_edit.LayerSoundSwap, gain: ?source_edit.LayerGain = null, exchange: ?source_edit.LayerExchange = null, add_track: ?source_edit.TrackAdd = null, remove_track: ?source_edit.TrackRemove = null };
pub const Plan = struct { schema: []const u8, expected_project_sha256: []const u8, actions: []const Action };
pub const Fault = enum { none, reserve, file_write, file_sync, publish };
pub const PublicationStatus = publication.PublicationStatus;
pub const Stage = enum { capture, replay, write, edit, validate, save, chain, publish };
pub const Failure = struct {
    stage: Stage = .capture,
    detail: shared.Diagnostic = .{},
    document: ?work.document.Diagnostic = null,
    original_modified: bool = false,
    draft_saved: bool = false,
    project_published: bool = false,
    before_project_sha256: ?[64]u8 = null,
    after_project_sha256: ?[64]u8 = null,
    last_revision: u64 = 1,
};
fn mark(f: *Failure, field: []const u8, code: []const u8) void {
    f.detail = .{};
    f.detail.len = @min(field.len, f.detail.field.len);
    @memcpy(f.detail.field[0..f.detail.len], field[0..f.detail.len]);
    f.detail.code = code;
}
fn reject(f: *Failure, field: []const u8, code: []const u8) error{InvalidSceneEdit} {
    mark(f, field, code);
    return error.InvalidSceneEdit;
}
fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn hash(bytes: []const u8) [64]u8 {
    return bundle.hash(bytes);
}
fn hex(value: []const u8) bool {
    if (value.len != 64) return false;
    for (value) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return false;
    return true;
}
fn trackIdentity(name: []const u8, f: *Failure, path: []const u8) !void {
    if (name.len == 0 or name.len > source_edit.schema.Limits.id_bytes or !std.unicode.utf8ValidateSlice(name)) return reject(f, path, "invalid_authored_identity");
    for (name) |c| if (c < 32 or c == 127) return reject(f, path, "invalid_authored_identity");
}
pub fn validatePlan(p: *const Plan, f: *Failure) !void {
    if (!same(p.schema, plan_schema) and !same(p.schema, variable_plan_schema)) return reject(f, "schema", "unsupported_version");
    if (!hex(p.expected_project_sha256)) return reject(f, "expected_project_sha256", "lowercase_sha256_required");
    if (p.actions.len == 0 or p.actions.len > 16) return reject(f, "actions", "one_to_sixteen_required");
    var saves: usize = 0;
    var validations: usize = 0;
    for (p.actions, 0..) |action, i| {
        var b: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&b, "actions[{d}]", .{i});
        if (action.document_id != 1) return reject(f, path, "document_id_must_be_one");
        if (action.expected_revision == 0) return reject(f, path, "positive_revision_required");
        if ((action.operation == .swap) != (action.swap != null)) return reject(f, path, "swap_payload_matches_operation_required");
        if ((action.operation == .gain) != (action.gain != null)) return reject(f, path, "gain_payload_matches_operation_required");
        if ((action.operation == .exchange) != (action.exchange != null)) return reject(f, path, "exchange_payload_matches_operation_required");
        if ((action.operation == .add_track) != (action.add_track != null) or (action.operation == .remove_track) != (action.remove_track != null)) return reject(f, path, "track_payload_matches_operation_required");
        if ((action.add_track != null or action.remove_track != null) and !same(p.schema, variable_plan_schema)) return reject(f, path, "variable_tracks_v2_required");
        if (action.add_track) |v| {
            if (v.expected_layer_count < 1 or v.expected_layer_count > 3) return reject(f, path, "add_track_count_range");
            for ([_][]const u8{ v.layer, v.segment, v.sound }) |name| try trackIdentity(name, f, path);
        }
        if (action.remove_track) |v| for ([_][]const u8{ v.layer, v.expected_segment, v.expected_sound }) |name| try trackIdentity(name, f, path);
        if (action.exchange) |e| for ([_][]const u8{ e.layer_a, e.layer_b, e.expected_segment_a, e.expected_segment_b }) |name| {
            if (name.len == 0 or name.len > source_edit.schema.Limits.id_bytes or !std.unicode.utf8ValidateSlice(name)) return reject(f, path, "invalid_authored_identity");
            for (name) |c| if (c < 32 or c == 127) return reject(f, path, "invalid_authored_identity");
        };
        if (action.gain) |g| {
            if (g.layer.len == 0 or g.layer.len > source_edit.schema.Limits.id_bytes or !std.unicode.utf8ValidateSlice(g.layer)) return reject(f, path, "invalid_authored_identity");
            for (g.layer) |c| if (c < 32 or c == 127) return reject(f, path, "invalid_authored_identity");
            if (g.gain_db < -60 or g.gain_db > 0 or !std.math.isFinite(g.expected_gain_db)) return reject(f, path, "invalid_layer_gain");
        }
        if (action.swap) |s| for ([_][]const u8{ s.layer_a, s.layer_b, s.expected_sound_a, s.expected_sound_b }) |name| {
            if (name.len == 0 or name.len > source_edit.schema.Limits.id_bytes or !std.unicode.utf8ValidateSlice(name)) return reject(f, path, "invalid_authored_identity");
            for (name) |c| if (c < 32 or c == 127) return reject(f, path, "invalid_authored_identity");
        };
        if (action.operation == .validate) validations += 1;
        if (action.operation == .save) {
            saves += 1;
            if (i + 1 != p.actions.len) return reject(f, path, "save_must_be_last");
        }
    }
    if (validations > 1) return reject(f, "actions", "at_most_one_validate");
    if (saves != 1) return reject(f, "actions", "exactly_one_final_save_required");
}
fn objectFields(v: std.json.Value, names: []const []const u8, f: *Failure, path: []const u8) !void {
    if (v != .object) return reject(f, path, "object_required");
    var it = v.object.iterator();
    while (it.next()) |entry| {
        var found = false;
        for (names) |name| if (same(name, entry.key_ptr.*)) {
            found = true;
        };
        if (!found) return reject(f, path, "unknown_field");
    }
    for (names) |name| if (!v.object.contains(name)) return reject(f, path, "missing_field");
}
fn integer(v: std.json.Value) bool {
    return v == .integer and v.integer > 0;
}
pub fn parsePlan(a: std.mem.Allocator, bytes: []const u8, f: *Failure) !std.json.Parsed(Plan) {
    if (bytes.len == 0 or bytes.len > max_plan_bytes) return reject(f, "plan", "plan_byte_limit");
    const tree = std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" }) catch |err| {
        mark(f, "plan", @errorName(err));
        return err;
    };
    defer tree.deinit();
    try objectFields(tree.value, &.{ "schema", "expected_project_sha256", "actions" }, f, "plan");
    if (tree.value.object.get("schema").? != .string or tree.value.object.get("expected_project_sha256").? != .string) return reject(f, "plan", "string_required");
    const actions = tree.value.object.get("actions").?;
    if (actions != .array) return reject(f, "actions", "array_required");
    for (actions.array.items, 0..) |action, i| {
        var b: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&b, "actions[{d}]", .{i});
        if (action != .object) return reject(f, path, "object_required");
        var allowed: [8][]const u8 = undefined;
        @memcpy(allowed[0..4], &[_][]const u8{ "operation", "document_id", "expected_revision", "swap" });
        var count: usize = 4;
        for ([_][]const u8{ "gain", "exchange", "add_track", "remove_track" }) |optional| if (action.object.contains(optional)) {
            allowed[count] = optional;
            count += 1;
        };
        try objectFields(action, allowed[0..count], f, path);
        if (action.object.get("gain")) |gain| {
            if (gain != .null) {
                try objectFields(gain, &.{ "layer", "expected_gain_db", "gain_db" }, f, path);
                if (gain.object.get("layer").? != .string or gain.object.get("gain_db").? != .integer) return reject(f, path, "exact_gain_types_required");
                const expected = gain.object.get("expected_gain_db").?;
                if (expected != .integer and expected != .float) return reject(f, path, "exact_gain_types_required");
            }
        }
        if (action.object.get("exchange")) |exchange| {
            if (exchange != .null) {
                const names: []const []const u8 = &.{ "layer_a", "layer_b", "expected_segment_a", "expected_segment_b" };
                try objectFields(exchange, names, f, path);
                for (names) |name| if (exchange.object.get(name).? != .string) return reject(f, path, "string_required");
            }
        }
        if (action.object.get("add_track")) |value| if (value != .null) {
            try objectFields(value, &.{ "layer", "segment", "sound", "expected_layer_count" }, f, path);
            for ([_][]const u8{ "layer", "segment", "sound" }) |name| if (value.object.get(name).? != .string) return reject(f, path, "string_required");
            if (!integer(value.object.get("expected_layer_count").?)) return reject(f, path, "positive_integer_required");
        };
        if (action.object.get("remove_track")) |value| if (value != .null) {
            const names: []const []const u8 = &.{ "layer", "expected_segment", "expected_sound" };
            try objectFields(value, names, f, path);
            for (names) |name| if (value.object.get(name).? != .string) return reject(f, path, "string_required");
        };
        if (action.object.get("operation").? != .string or !integer(action.object.get("document_id").?) or !integer(action.object.get("expected_revision").?)) return reject(f, path, "exact_string_and_positive_integer_types_required");
        const swap = action.object.get("swap").?;
        if (swap != .null) {
            const fields: []const []const u8 = &.{ "layer_a", "layer_b", "expected_sound_a", "expected_sound_b" };
            try objectFields(swap, fields, f, path);
            for (fields) |name| if (swap.object.get(name).? != .string) return reject(f, path, "string_required");
        }
    }
    const parsed = std.json.parseFromSlice(Plan, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .ignore_unknown_fields = false }) catch |err| {
        mark(f, "plan", @errorName(err));
        return err;
    };
    errdefer parsed.deinit();
    try validatePlan(&parsed.value, f);
    return parsed;
}
/// Tight structural admission before any edit: one unique sound per layer,
/// four disjoint four-layer segments. Full compiled scene proof follows save.
fn sceneShape(parsed: *const project.Project, variable: bool) !void {
    if (variable) {
        try source_edit.boundedTrackShape(parsed.sourceAST());
        if (parsed.sourceAST().tables.states.len != 4 or parsed.sourceAST().tables.transitions.len != 4) return error.UnsupportedSceneEditProfile;
        return;
    }
    const ast = parsed.sourceAST();
    const t = ast.tables;
    if (t.layers.len != 16 or t.sounds.len != 16 or t.segments.len != 4 or t.states.len != 4 or t.transitions.len != 4) return error.UnsupportedSceneEditProfile;
    var layers: [16]bool = @splat(false);
    var sounds: [16]bool = @splat(false);
    for (t.segments) |segment| {
        if (segment.layers.count != 4 or segment.layers.first > 12) return error.UnsupportedSceneEditProfile;
        for (segment.layers.first..segment.layers.first + 4) |index| {
            if (layers[index]) return error.UnsupportedSceneEditProfile;
            layers[index] = true;
            const sound = t.layers[index].sound;
            if (sound >= 16 or sounds[sound]) return error.UnsupportedSceneEditProfile;
            sounds[sound] = true;
        }
    }
}
fn crossScene(parsed: *const project.Project, swap: source_edit.LayerSoundSwap, variable: bool) !void {
    try sceneShape(parsed, variable);
    const ast = parsed.sourceAST();
    const a = ast.lookup(.layers, swap.layer_a) orelse return error.UnknownRecord;
    const b = ast.lookup(.layers, swap.layer_b) orelse return error.UnknownRecord;
    for (ast.tables.segments) |segment| {
        const end = segment.layers.first + segment.layers.count;
        if (a >= segment.layers.first and a < end and b >= segment.layers.first and b < end) return error.SameSceneSwap;
    }
}
pub const Replay = struct {
    allocator: std.mem.Allocator,
    after: []u8,
    revision: u64,
    action_hashes: [16][64]u8,
    action_revisions: [16]u64,
    pub fn deinit(self: *Replay) void {
        self.allocator.free(self.after);
        self.* = undefined;
    }
};
/// Source-only replay. validate/save check identity but never run a compiler or
/// write a project; only the actual Workspace path can produce those receipts.
pub fn replay(a: std.mem.Allocator, before: []const u8, p: *const Plan, f: *Failure) !Replay {
    try validatePlan(p, f);
    if (before.len > max_project_bytes) return reject(f, "project.toml", "project_byte_limit");
    if (!same(p.expected_project_sha256, &hash(before))) return reject(f, "expected_project_sha256", "initial_project_hash_mismatch");
    var initial = try project.parse(a, before);
    defer initial.deinit();
    try sceneShape(&initial, same(p.schema, variable_plan_schema));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const own = arena.allocator();
    var current: []const u8 = before;
    var revision: u64 = 1;
    var undo: [16][]const u8 = undefined;
    var undo_len: usize = 0;
    var redo: [16][]const u8 = undefined;
    var redo_len: usize = 0;
    var action_hashes: [16][64]u8 = @splat(@splat(0));
    var action_revisions: [16]u64 = @splat(0);
    for (p.actions, 0..) |action, i| {
        var b: [256]u8 = undefined;
        mark(f, try std.fmt.bufPrint(&b, "actions[{d}]", .{i}), "replay");
        if (action.expected_revision != revision) return error.StaleRevision;
        switch (action.operation) {
            .swap => {
                var parsed = try project.parse(a, current);
                defer parsed.deinit();
                try crossScene(&parsed, action.swap.?, same(p.schema, variable_plan_schema));
                const candidate = try source_edit.layerSoundSwapCandidate(own, &parsed, action.swap.?, max_project_bytes, null);
                undo[undo_len] = current;
                undo_len += 1;
                redo_len = 0;
                current = candidate;
                revision += 1;
            },
            .gain => {
                var parsed = try project.parse(a, current);
                defer parsed.deinit();
                try sceneShape(&parsed, same(p.schema, variable_plan_schema));
                const candidate = try source_edit.layerGainCandidate(own, &parsed, action.gain.?, max_project_bytes);
                undo[undo_len] = current;
                undo_len += 1;
                redo_len = 0;
                current = candidate;
                revision += 1;
            },
            .exchange => {
                var parsed = try project.parse(a, current);
                defer parsed.deinit();
                try sceneShape(&parsed, same(p.schema, variable_plan_schema));
                const candidate = try source_edit.layerExchangeCandidate(own, &parsed, action.exchange.?, max_project_bytes);
                undo[undo_len] = current;
                undo_len += 1;
                redo_len = 0;
                current = candidate;
                revision += 1;
            },
            .add_track, .remove_track => {
                var parsed = try project.parse(a, current);
                defer parsed.deinit();
                const candidate = if (action.operation == .add_track)
                    try source_edit.addTrackCandidate(own, &parsed, action.add_track.?, max_project_bytes)
                else
                    try source_edit.removeTrackCandidate(own, &parsed, action.remove_track.?, max_project_bytes);
                undo[undo_len] = current;
                undo_len += 1;
                redo_len = 0;
                current = candidate;
                revision += 1;
            },
            .undo => {
                if (undo_len == 0) return error.NothingToUndo;
                redo[redo_len] = current;
                redo_len += 1;
                undo_len -= 1;
                current = undo[undo_len];
                revision += 1;
            },
            .redo => {
                if (redo_len == 0) return error.NothingToRedo;
                undo[undo_len] = current;
                undo_len += 1;
                redo_len -= 1;
                current = redo[redo_len];
                revision += 1;
            },
            .validate, .save => {},
        }
        action_hashes[i] = hash(current);
        action_revisions[i] = revision;
    }
    return .{ .allocator = a, .after = try a.dupe(u8, current), .revision = revision, .action_hashes = action_hashes, .action_revisions = action_revisions };
}

const Source = struct { sound: []const u8, path: []const u8, original_path: []const u8, sha256: []const u8, bytes: u64 };
const HistoryEntry = struct { path: []const u8, bytes: usize, sha256: []const u8 };
const Parent = struct {
    schema: []const u8,
    author_project_sha256: []const u8,
    spec_sha256: []const u8,
    script_sha256: []const u8,
    generated_audio: bool,
    compiled_bank: bool,
    runtime_executed: bool,
    sources: [16]Source,
    edit_generation: u8 = 0,
    edit_history: []const HistoryEntry = &.{},
};
pub const File = struct { path: []const u8, bytes: []const u8 };
const history_names = [_][]const u8{ "before.toml", "plan.json", "receipt.json", "parent-provenance.json" };
const history_caps = [_]usize{ max_project_bytes, max_plan_bytes, max_receipt_bytes, max_provenance_bytes };
pub const Summary = struct {
    schema: []const u8 = "bugu.sme.edit-project-result/v1",
    scope: []const u8 = "derived_author_project_not_runtime_qualification",
    original_modified: bool = false,
    draft_saved: bool = false,
    project_published: bool = false,
    before_project_sha256: [64]u8,
    after_project_sha256: [64]u8,
    plan_sha256: [64]u8,
    receipt_sha256: ?[64]u8 = null,
    final_revision: u64,
    pipeline_builds: usize = 0,
    edit_generation: u8,
    pub fn jsonStringify(self: Summary, j: anytype) !void {
        const receipt_hash = self.receipt_sha256;
        try j.write(.{ .schema = self.schema, .scope = self.scope, .original_modified = self.original_modified, .draft_saved = self.draft_saved, .project_published = self.project_published, .before_project_sha256 = @as([]const u8, &self.before_project_sha256), .after_project_sha256 = @as([]const u8, &self.after_project_sha256), .plan_sha256 = @as([]const u8, &self.plan_sha256), .receipt_sha256 = if (receipt_hash) |*value| @as(?[]const u8, value) else null, .final_revision = self.final_revision, .pipeline_builds = self.pipeline_builds, .edit_generation = self.edit_generation });
    }
};
const ActionReceipt = struct {
    action_index: usize,
    operation: Operation,
    document_id: u64,
    revision_before: u64,
    revision_after: u64,
    changed: bool,
    validated: bool,
    draft_saved: bool,
    draft_sha256: []const u8,
};
pub const PreparedResult = struct {
    arena: std.heap.ArenaAllocator,
    allocator: std.mem.Allocator,
    original_root: std.Io.Dir, // borrowed held capability, alive until deinit
    plan: Plan,
    plan_bytes: []const u8,
    before: []const u8,
    after: []const u8,
    parent_bytes: []const u8,
    spec: []const u8,
    script: []const u8,
    media: [16]File,
    history: []File,
    parent_generation: u8,
    parent_value: std.json.Value,
    receipt: []const u8 = "",
    derived_provenance: []const u8 = "",
    summary: Summary,
    attempted: bool = false,
    pub fn deinit(self: *PreparedResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
    fn checkFile(self: *const PreparedResult, io: std.Io, root: std.Io.Dir, path: []const u8, expected: []const u8, f: *Failure) !void {
        mark(f, path, "protected_input_recheck");
        const actual = try bundle.readFile(self.allocator, io, root, path, expected.len);
        defer self.allocator.free(actual);
        if (!same(actual, expected)) return error.ProtectedInputChanged;
    }
    fn checkOriginal(self: *const PreparedResult, io: std.Io, f: *Failure) !void {
        try checkHistoryInventory(io, self.original_root, self.parent_generation);
        try self.checkFile(io, self.original_root, "project.toml", self.before, f);
        try self.checkFile(io, self.original_root, "source-provenance.json", self.parent_bytes, f);
        try self.checkFile(io, self.original_root, "scene-author-v1.json", self.spec, f);
        try self.checkFile(io, self.original_root, "scene-script.json", self.script, f);
        for (self.media) |file| try self.checkFile(io, self.original_root, file.path, file.bytes, f);
        for (self.history) |file| try self.checkFile(io, self.original_root, file.path, file.bytes, f);
    }
    fn checkDraftMedia(self: *const PreparedResult, io: std.Io, root: std.Io.Dir, f: *Failure) !void {
        try self.checkFile(io, root, "scene-author-v1.json", self.spec, f);
        try self.checkFile(io, root, "scene-script.json", self.script, f);
        for (self.media) |file| try self.checkFile(io, root, file.path, file.bytes, f);
    }
    pub fn publish(self: *PreparedResult, io: std.Io, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *PublicationStatus, f: *Failure) !void {
        if (self.attempted) return error.OperationAlreadyRun;
        try self.checkOriginal(io, f);
        try project.validateComponent(name);
        if (parent.statFile(io, name, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        self.attempted = true;
        f.stage = .publish;
        var writer: Writer = .{ .prepared = self, .fault = fault, .failure = f };
        publication.publish(io, parent, name, .{ .context = &writer, .write = Writer.write }, switch (fault) {
            .reserve => .reserve,
            .publish => .publish,
            else => .none,
        }, status) catch |err| {
            // Never erase the fact that Document saved a private draft. The
            // original remained read-only and publication may still be false.
            self.summary.project_published = status.payload_published;
            f.project_published = status.payload_published;
            return err;
        };
        self.summary.project_published = true;
        f.project_published = true;
    }
};
fn requiredString(v: std.json.Value, name: []const u8) ![]const u8 {
    if (v != .object) return error.InvalidParentProvenance;
    const item = v.object.get(name) orelse return error.InvalidParentProvenance;
    if (item != .string) return error.InvalidParentProvenance;
    return item.string;
}
/// Capture uses bounded safe component-relative reads. Rechecks below require
/// cooperating writers to be serialized; hashes are not adversarial filesystem CAS.
pub fn prepare(a: std.mem.Allocator, io: std.Io, original: std.Io.Dir, plan_bytes: []const u8, f: *Failure) !PreparedResult {
    return prepareCaptured(a, io, original, plan_bytes, f, .publish);
}
// Read-only inspection can open the last published generation. This purpose is
// private: it cannot give callers a publishable ninth-generation preparation.
const CapturePurpose = enum { publish, preview };
fn admitsGeneration(generation: u64, purpose: CapturePurpose) bool {
    return generation < max_generations or (purpose == .preview and generation == max_generations);
}
fn prepareCaptured(a: std.mem.Allocator, io: std.Io, original: std.Io.Dir, plan_bytes: []const u8, f: *Failure, purpose: CapturePurpose) !PreparedResult {
    f.* = .{};
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const own = arena.allocator();
    const plan_text = try own.dupe(u8, plan_bytes);
    const parsed_plan = try parsePlan(own, plan_text, f);
    const p = parsed_plan.value;
    mark(f, "project.toml", "capture_initial_source");
    const before = try bundle.readFile(own, io, original, "project.toml", max_project_bytes);
    f.before_project_sha256 = hash(before);
    f.stage = .replay;
    var proof = try replay(a, before, &p, f);
    defer proof.deinit();
    const after = try own.dupe(u8, proof.after);
    f.after_project_sha256 = hash(after);
    f.last_revision = 1;
    var parsed_project = try project.parse(a, before);
    defer parsed_project.deinit();
    try sceneShape(&parsed_project, same(p.schema, variable_plan_schema));
    f.stage = .capture;
    mark(f, "source-provenance.json", "parent_provenance_required");
    const parent_bytes = try bundle.readFile(own, io, original, "source-provenance.json", max_provenance_bytes);
    const parent_tree = try std.json.parseFromSlice(std.json.Value, own, parent_bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" });
    try checkJsonDepth(parent_tree.value, 0);
    const parent_parsed = try std.json.parseFromSlice(Parent, own, parent_bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .ignore_unknown_fields = true });
    const parent = parent_parsed.value;
    const source_values = try requiredValue(parent_tree.value, "sources");
    if (source_values != .array or source_values.array.items.len != 16) return error.InvalidParentProvenance;
    for (source_values.array.items) |item| _ = try jsonUint(try requiredValue(item, "bytes"));
    if (!same(parent.schema, "bugu.sme.scene-project-provenance/v1") or parent.generated_audio or parent.compiled_bank or parent.runtime_executed) return error.InvalidParentProvenance;
    if (!same(parent.author_project_sha256, &hash(before))) return reject(f, "source-provenance.json.author_project_sha256", "parent_before_hash_mismatch");
    if (!admitsGeneration(parent.edit_generation, purpose) or parent.edit_history.len != @as(usize, parent.edit_generation) * 4) return reject(f, "source-provenance.json.edit_history", "bounded_complete_history_required");
    // A declared generation is meaningful only with the matching complete list.
    if ((parent.edit_generation == 0) != (parent.edit_history.len == 0)) return error.InvalidParentProvenance;
    const spec = try bundle.readFile(own, io, original, "scene-author-v1.json", max_provenance_bytes);
    const script = try bundle.readFile(own, io, original, "scene-script.json", bundle.max_script_bytes);
    if (!same(parent.spec_sha256, &hash(spec)) or !same(parent.script_sha256, &hash(script))) return reject(f, "source-provenance.json", "protected_spec_script_hash_mismatch");
    const parsed_spec = try shared.parseSpec(a, spec, &f.detail);
    defer parsed_spec.deinit();
    if (same(p.schema, variable_plan_schema) != same(parsed_spec.value.schema, "bugu.sme.scene-author/v2")) return reject(f, "schema", "plan_project_profile_mismatch");
    if (!same(parsed_spec.value.script, "scene-script.json")) return reject(f, "scene-author-v1.json.script", "fixed_script_path_required");
    const ast = parsed_project.sourceAST();
    if (ast.sound_sources.len != 16) return error.InvalidParentProvenance;
    var media: [16]File = undefined;
    var total: usize = 0;
    var seen: [16]bool = @splat(false);
    for (parent.sources, 0..) |source, i| {
        const index = ast.lookup(.sounds, source.sound) orelse return error.InvalidParentProvenance;
        if (index >= 16 or seen[index] or !hex(source.sha256)) return error.InvalidParentProvenance;
        seen[index] = true;
        try project.validateRelativePath(source.path, .audio);
        for (parent.sources[0..i]) |prior| if (same(prior.path, source.path)) return error.InvalidParentProvenance;
        var matched = false;
        for (ast.sound_sources) |declared| if (declared.sound == index) {
            if (matched or !same(declared.path, source.path)) return error.InvalidParentProvenance;
            const imported = declared.import orelse return error.InvalidParentProvenance;
            if (!same(source.sha256, &std.fmt.bytesToHex(imported.source_hash, .lower))) return error.InvalidParentProvenance;
            matched = true;
        };
        if (!matched or source.bytes == 0 or source.bytes > max_media_bytes - total) return error.InvalidParentProvenance;
        mark(f, source.path, "captured_media_hash");
        const data = try bundle.readFile(own, io, original, source.path, @intCast(source.bytes));
        if (data.len != source.bytes or !same(source.sha256, &hash(data))) return error.ProtectedInputChanged;
        total += data.len;
        media[i] = .{ .path = source.path, .bytes = data };
    }
    const history = try own.alloc(File, parent.edit_history.len);
    var history_total: usize = 0;
    for (parent.edit_history, 0..) |entry, i| {
        const path = try std.fmt.allocPrint(own, ".sme-edit-history/{d}/{s}", .{ i / 4 + 1, history_names[i % 4] });
        if (!same(entry.path, path) or !hex(entry.sha256) or entry.bytes > history_caps[i % 4] or entry.bytes > max_history_bytes - history_total) return error.InvalidParentProvenance;
        mark(f, entry.path, "history_hash");
        const bytes = try bundle.readFile(own, io, original, entry.path, history_caps[i % 4]);
        if (bytes.len != entry.bytes or !same(entry.sha256, &hash(bytes))) return error.ProtectedInputChanged;
        history_total += bytes.len;
        history[i] = .{ .path = path, .bytes = bytes };
    }
    try checkHistoryInventory(io, original, parent.edit_generation);
    try verifyParentChainCaptured(a, before, parent_bytes, history, f, purpose);
    // Preserve all parent metadata, especially user license declarations and
    // recipe identity. This is readable-parent integrity, not signed ancestry.
    _ = try requiredString(parent_tree.value, "schema");
    const result: PreparedResult = .{ .arena = arena, .allocator = a, .original_root = original, .plan = p, .plan_bytes = plan_text, .before = before, .after = after, .parent_bytes = parent_bytes, .spec = spec, .script = script, .media = media, .history = history, .parent_generation = parent.edit_generation, .parent_value = parent_tree.value, .summary = .{ .before_project_sha256 = hash(before), .after_project_sha256 = hash(after), .plan_sha256 = hash(plan_text), .final_revision = proof.revision, .edit_generation = parent.edit_generation + 1 } };
    try result.checkOriginal(io, f);
    return result;
}

/// Independently owned typed draft. No Workspace, file capability, or publication
/// handle escapes preview. This is source editing, never compiler validation.
pub const DraftPreview = struct {
    variable_tracks: bool = false,
    snapshot: project.Project,
    base_project_sha256: [64]u8,
    draft_sha256: [64]u8,
    plan_sha256: [64]u8,
    document_revision: u64,
    dirty: bool,
    can_undo: bool,
    can_redo: bool,
    generation: u8,
    pub fn deinit(self: *DraftPreview) void {
        self.snapshot.deinit();
        self.* = undefined;
    }
};

/// Uses the same bounded capture/provenance/media/history authority as save-as,
/// then actual Document transactions on the held, read-only original project.
/// Validate and final save are revision-checked placeholders only. No request is
/// begun, no media compiler/Worker is started, and no file is written.
pub fn preview(a: std.mem.Allocator, io: std.Io, original: std.Io.Dir, plan_bytes: []const u8, f: *Failure) !DraftPreview {
    var captured = try prepareCaptured(a, io, original, plan_bytes, f, .preview);
    defer captured.deinit();
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    mark(f, "project", "workspace_open");
    const id = try workspace.open(io, original, .{ .source_bytes = max_project_bytes, .history_entries = 16, .history_bytes = max_history_bytes });
    if (id != 1) return error.UnexpectedDocumentIdentity;
    const doc = try workspace.get(id);
    if (!same(doc.source(), captured.before)) return error.ProtectedInputChanged;
    for (captured.plan.actions, 0..) |action, i| {
        var field: [256]u8 = undefined;
        f.stage = .edit;
        mark(f, try std.fmt.bufPrint(&field, "actions[{d}]", .{i}), "readonly_workspace_action");
        if (doc.id != action.document_id or doc.revision != action.expected_revision) return error.StaleRevision;
        switch (action.operation) {
            .swap => {
                var parsed = try project.parse(a, doc.source());
                defer parsed.deinit();
                try crossScene(&parsed, action.swap.?, same(captured.plan.schema, variable_plan_schema));
                if (!try source_edit.swapLayerSounds(a, doc, action.expected_revision, action.swap.?)) return error.NoEditApplied;
            },
            .add_track => if (!try source_edit.addTrack(a, doc, action.expected_revision, action.add_track.?)) return error.NoEditApplied,
            .remove_track => if (!try source_edit.removeTrack(a, doc, action.expected_revision, action.remove_track.?)) return error.NoEditApplied,
            .gain => if (!try source_edit.setLayerGain(a, doc, action.expected_revision, action.gain.?)) return error.NoEditApplied,
            .exchange => if (!try source_edit.exchangeLayers(a, doc, action.expected_revision, action.exchange.?)) return error.NoEditApplied,
            .undo => if (!try workspace.apply(.{ .undo = .{ .document_id = id, .revision = action.expected_revision } })) return error.NothingToUndo,
            .redo => if (!try workspace.apply(.{ .redo = .{ .document_id = id, .revision = action.expected_revision } })) return error.NothingToRedo,
            .validate, .save => {}, // Explicitly not run, including save-only open.
        }
        f.last_revision = doc.revision;
    }
    if (!same(doc.source(), captured.after) or doc.revision != captured.summary.final_revision or doc.pending != null or doc.validation != .unchecked) return error.ReplayMismatch;
    var diagnostic: project.ProjectDiagnostic = .{};
    var snapshot = try doc.snapshot(a, &diagnostic);
    errdefer snapshot.deinit();
    // Recheck every captured source, media and history entry after actual replay.
    try captured.checkOriginal(io, f);
    return .{
        .snapshot = snapshot,
        .variable_tracks = same(captured.plan.schema, variable_plan_schema),
        .base_project_sha256 = hash(captured.before),
        .draft_sha256 = hash(doc.source()),
        .plan_sha256 = hash(captured.plan_bytes),
        .document_revision = doc.revision,
        .dirty = doc.dirty(),
        .can_undo = doc.canUndo(),
        .can_redo = doc.canRedo(),
        .generation = captured.parent_generation,
    };
}

const Writer = struct {
    prepared: *PreparedResult,
    fault: Fault,
    failure: *Failure,
    fn file(self: *Writer, io: std.Io, root: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
        mark(self.failure, path, "private_snapshot_write");
        // All names are parsed safe audio paths or fixed generated history paths;
        // the freshly acquired payload namespace has no caller-owned entries.
        var current = root;
        var owned = false;
        defer if (owned) current.close(io);
        var parts = std.mem.splitScalar(u8, path, '/');
        var leaf = parts.next() orelse return error.InvalidSnapshotPath;
        while (parts.next()) |next| {
            try project.validateComponent(leaf);
            current.createDir(io, leaf, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
            const child = try current.openDir(io, leaf, .{ .follow_symlinks = false });
            if (owned) current.close(io);
            current = child;
            owned = true;
            leaf = next;
        }
        try project.validateComponent(leaf);
        const output = try current.createFile(io, leaf, .{ .exclusive = true });
        defer output.close(io);
        if (self.fault == .file_write) return error.InjectedSceneEditFailure;
        try output.writeStreamingAll(io, bytes);
        if (self.fault == .file_sync) return error.InjectedSceneEditFailure;
        try output.sync(io);
    }
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *Writer = @ptrCast(@alignCast(raw));
        const p = self.prepared;
        const f = self.failure;
        const a = p.allocator;
        const own = p.arena.allocator();
        try p.checkOriginal(io, f);
        f.stage = .write;
        try self.file(io, root, "project.toml", p.before);
        try self.file(io, root, "scene-author-v1.json", p.spec);
        try self.file(io, root, "scene-script.json", p.script);
        try root.createDir(io, "markers", .default_dir);
        for (p.media) |media_file| try self.file(io, root, media_file.path, media_file.bytes);
        for (p.history) |history_file| try self.file(io, root, history_file.path, history_file.bytes);
        var workspace = work.Workspace.init(a);
        defer workspace.deinit();
        const id = try workspace.open(io, root, .{ .source_bytes = max_project_bytes, .history_entries = 16, .history_bytes = 2 * 1024 * 1024 });
        if (id != 1) return error.UnexpectedDocumentIdentity;
        const doc = try workspace.get(id);
        if (!same(doc.source(), p.before)) return error.PrivateDraftMismatch;
        const authored_spec = try shared.parseSpec(a, p.spec, &f.detail);
        defer authored_spec.deinit();
        var receipts: [16]ActionReceipt = undefined;
        for (p.plan.actions, 0..) |action, i| {
            var b: [256]u8 = undefined;
            f.stage = .edit;
            mark(f, try std.fmt.bufPrint(&b, "actions[{d}]", .{i}), "workspace_action");
            if (doc.id != action.document_id or doc.revision != action.expected_revision) return error.StaleRevision;
            const old_revision = doc.revision;
            f.last_revision = doc.revision;
            var changed = false;
            var validated = false;
            var saved = false;
            switch (action.operation) {
                .swap => {
                    var parsed = try project.parse(a, doc.source());
                    defer parsed.deinit();
                    try crossScene(&parsed, action.swap.?, same(p.plan.schema, variable_plan_schema));
                    changed = try source_edit.swapLayerSounds(a, doc, action.expected_revision, action.swap.?);
                    if (!changed) return error.NoEditApplied;
                },
                .gain => {
                    changed = try source_edit.setLayerGain(a, doc, action.expected_revision, action.gain.?);
                    if (!changed) return error.NoEditApplied;
                },
                .exchange => {
                    changed = try source_edit.exchangeLayers(a, doc, action.expected_revision, action.exchange.?);
                    if (!changed) return error.NoEditApplied;
                },
                .add_track => {
                    changed = try source_edit.addTrack(a, doc, action.expected_revision, action.add_track.?);
                    if (!changed) return error.NoEditApplied;
                },
                .remove_track => {
                    changed = try source_edit.removeTrack(a, doc, action.expected_revision, action.remove_track.?);
                    if (!changed) return error.NoEditApplied;
                },
                .undo => {
                    changed = try workspace.apply(.{ .undo = .{ .document_id = id, .revision = action.expected_revision } });
                    if (!changed) return error.NothingToUndo;
                },
                .redo => {
                    changed = try workspace.apply(.{ .redo = .{ .document_id = id, .revision = action.expected_revision } });
                    if (!changed) return error.NothingToRedo;
                },
                .validate, .save => {
                    f.stage = if (action.operation == .validate) .validate else .save;
                    try p.checkOriginal(io, f);
                    try p.checkDraftMedia(io, root, f);
                    if (action.operation == .save and !same(doc.source(), p.after)) return error.ReplayMismatch;
                    var request = try workspace.begin(id, action.expected_revision, if (action.operation == .validate) .validate else .save);
                    // Any exceptional run error still has to finish/cancel the
                    // genuine pending request before Document can be released.
                    defer {
                        if (!request.finished) {
                            if (request.result == .pending) request.cancel() catch {};
                            _ = workspace.finish(&request) catch {};
                        }
                        request.deinit();
                    }
                    p.summary.pipeline_builds += 1;
                    if (p.summary.pipeline_builds > 2) return error.PipelineBuildLimit;
                    var option_storage: [16]pipeline.media.SoundOptions = undefined;
                    var option_input = try project.parse(a, doc.source());
                    defer option_input.deinit();
                    const build_options = try bundle.pipelineOptions(&authored_spec.value, &option_input, &option_storage);
                    try request.runForInspection(io, build_options);
                    if (request.result == .saved) {
                        // Set immediately, before finish/hash/metadata allocations.
                        f.draft_saved = true;
                        p.summary.draft_saved = true;
                        saved = true;
                    }
                    const completion = try workspace.finish(&request);
                    if (completion != .current) return error.StaleCompletion;
                    switch (request.result) {
                        .failed => |failure| {
                            f.document = .{ .document_id = failure.document_id, .revision = failure.revision, .operation = failure.operation, .cause = failure.cause };
                            mark(f, "project.toml", @errorName(failure.cause));
                            return failure.cause;
                        },
                        .validated => {
                            validated = true;
                        },
                        .saved => {
                            validated = true;
                        },
                        else => return error.UnexpectedDocumentResult,
                    }
                    // Same existing build, not an extra compilation: consume its
                    // retained bank through the public fixed-scene contract.
                    var product = try request.takeProduct();
                    defer product.deinit();
                    if (product.bytes == null or product.bytes.?.len > bundle.max_bank_bytes) return error.ResourceLimitExceeded;
                    var loaded = try audio.assets.loadExplicit(io, a, .{ .compiled_music = product.bytes.? });
                    defer loaded.deinit();
                    _ = try shared.resolve(a, &authored_spec.value, &loaded, p.script, &f.detail);
                    try p.checkDraftMedia(io, root, f);
                    try p.checkOriginal(io, f);
                },
            }
            f.last_revision = doc.revision;
            const digest = hash(doc.source());
            receipts[i] = .{ .action_index = i, .operation = action.operation, .document_id = id, .revision_before = old_revision, .revision_after = doc.revision, .changed = changed, .validated = validated, .draft_saved = saved, .draft_sha256 = try own.dupe(u8, &digest) };
        }
        f.stage = .chain;
        if (!p.summary.draft_saved or !same(doc.source(), p.after) or doc.revision != p.summary.final_revision or doc.dirty()) return error.ReplayMismatch;
        try p.checkFile(io, root, "project.toml", p.after, f);
        // Repeat the complete source-only proof before deriving the provenance;
        // no arbitrary after-hash substitution can produce this chain.
        var proof = try replay(a, p.before, &p.plan, f);
        defer proof.deinit();
        if (!same(proof.after, p.after) or proof.revision != doc.revision) return error.ReplayMismatch;
        const parent_hash = hash(p.parent_bytes);
        const spec_hash = hash(p.spec);
        const script_hash = hash(p.script);
        p.receipt = try std.json.Stringify.valueAlloc(own, .{
            .schema = "bugu.sme.scene-edit-receipt/v1",
            .scope = "private_draft_saved_not_publication_receipt",
            .original_modified = false,
            .draft_saved = true,
            .before_project_sha256 = @as([]const u8, &p.summary.before_project_sha256),
            .after_project_sha256 = @as([]const u8, &p.summary.after_project_sha256),
            .parent_provenance_sha256 = @as([]const u8, &parent_hash),
            .plan_sha256 = @as([]const u8, &p.summary.plan_sha256),
            .spec_sha256 = @as([]const u8, &spec_hash),
            .script_sha256 = @as([]const u8, &script_hash),
            .edit_generation = p.summary.edit_generation,
            .pipeline_builds = p.summary.pipeline_builds,
            .cooperating_writers_serialized = true,
            .adversarial_filesystem_cas = false,
            .actions = receipts[0..p.plan.actions.len],
        }, .{ .whitespace = .indent_2 });
        if (p.receipt.len > max_receipt_bytes) return error.ResourceLimitExceeded;
        p.summary.receipt_sha256 = hash(p.receipt);
        const new_history = [_][]const u8{ p.before, p.plan_bytes, p.receipt, p.parent_bytes };
        const entries = try own.alloc(HistoryEntry, p.history.len + 4);
        var history_bytes: usize = 0;
        for (p.history, 0..) |history_file, i| {
            entries[i] = .{ .path = history_file.path, .bytes = history_file.bytes.len, .sha256 = try own.dupe(u8, &hash(history_file.bytes)) };
            history_bytes += history_file.bytes.len;
        }
        for (new_history, 0..) |bytes, j| {
            if (bytes.len > history_caps[j] or bytes.len > max_history_bytes - history_bytes) return error.ResourceLimitExceeded;
            history_bytes += bytes.len;
            const path = try std.fmt.allocPrint(own, ".sme-edit-history/{d}/{s}", .{ p.summary.edit_generation, history_names[j] });
            entries[p.history.len + j] = .{ .path = path, .bytes = bytes.len, .sha256 = try own.dupe(u8, &hash(bytes)) };
            try self.file(io, root, path, bytes);
        }
        var value = p.parent_value;
        try value.object.put(own, "author_project_sha256", .{ .string = try own.dupe(u8, &p.summary.after_project_sha256) });
        try value.object.put(own, "project_sha256", .{ .string = try own.dupe(u8, &p.summary.after_project_sha256) });
        try value.object.put(own, "edit_generation", .{ .integer = p.summary.edit_generation });
        try value.object.put(own, "edit_parent_provenance_sha256", .{ .string = try own.dupe(u8, &hash(p.parent_bytes)) });
        try value.object.put(own, "edit_before_project_sha256", .{ .string = try own.dupe(u8, &p.summary.before_project_sha256) });
        try value.object.put(own, "edit_plan_sha256", .{ .string = try own.dupe(u8, &p.summary.plan_sha256) });
        try value.object.put(own, "edit_receipt_sha256", .{ .string = try own.dupe(u8, &p.summary.receipt_sha256.?) });
        try value.object.put(own, "edit_history_scope", .{ .string = "bounded_readable_parent_history_and_exact_current_delta_not_signed_ancestry" });
        const entries_json = try std.json.Stringify.valueAlloc(own, entries, .{});
        const entries_tree = try std.json.parseFromSlice(std.json.Value, own, entries_json, .{ .allocate = .alloc_always });
        try value.object.put(own, "edit_history", entries_tree.value);
        p.derived_provenance = try std.json.Stringify.valueAlloc(own, value, .{ .whitespace = .indent_2 });
        if (p.derived_provenance.len > max_provenance_bytes) return error.ResourceLimitExceeded;
        try self.file(io, root, "source-provenance.json", p.derived_provenance);
        try self.file(io, root, "README.md", "# Edited scene project\n\nThis is an explicit new branch. The original project was read-only.\nSee source-provenance.json and .sme-edit-history/ for captured parent bytes, commands and private draft receipts.\nHistory hashes establish readable-input integrity, not signatures or proof of all ancestral executions.\nMedia and user license declarations are unchanged; retain applicable upstream license documents separately.\nNo new audio, runtime execution, GUI or performance qualification is implied by this save-as.\nUse this derived directory as PROJECT for the next bounded edit.\n");
        try p.checkOriginal(io, f);
        try p.checkDraftMedia(io, root, f);
        try p.checkFile(io, root, "project.toml", p.after, f);
        f.stage = .publish;
        mark(f, "--into", "fresh_project_publication");
    }
};

fn checkHistoryInventory(io: std.Io, root: std.Io.Dir, generations: u8) !void {
    const directory = root.openDir(io, ".sme-edit-history", .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound and generations == 0) return;
        return err;
    };
    defer directory.close(io);
    // Generation zero means absent, not an unmanifested empty history namespace.
    if (generations == 0) return error.UnexpectedHistoryEntry;
    var iterator = directory.iterate();
    var seen: [max_generations]bool = @splat(false);
    var count: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) return error.UnexpectedHistoryEntry;
        var ordinal: ?usize = null;
        for (0..generations) |i| {
            var name: [3]u8 = undefined;
            if (same(entry.name, try std.fmt.bufPrint(&name, "{d}", .{i + 1}))) ordinal = i;
        }
        const index = ordinal orelse return error.UnexpectedHistoryEntry;
        if (seen[index]) return error.UnexpectedHistoryEntry;
        seen[index] = true;
        count += 1;
        const child = try directory.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
        defer child.close(io);
        var files = child.iterate();
        var file_count: usize = 0;
        var file_seen: [4]bool = @splat(false);
        while (try files.next(io)) |item| {
            if (item.kind != .file) return error.UnexpectedHistoryEntry;
            var found: ?usize = null;
            for (history_names, 0..) |name, i| if (same(item.name, name)) {
                found = i;
            };
            const i = found orelse return error.UnexpectedHistoryEntry;
            if (file_seen[i]) return error.UnexpectedHistoryEntry;
            file_seen[i] = true;
            file_count += 1;
        }
        if (file_count != 4) return error.IncompleteHistory;
    }
    if (count != generations) return error.IncompleteHistory;
}
fn jsonUint(value: std.json.Value) !u64 {
    if (value != .integer or value.integer < 0) return error.InvalidParentProvenance;
    return @intCast(value.integer);
}
fn requiredValue(value: std.json.Value, name: []const u8) !std.json.Value {
    if (value != .object) return error.InvalidParentProvenance;
    return value.object.get(name) orelse error.InvalidParentProvenance;
}
fn requireBool(value: std.json.Value, name: []const u8, expected: bool) !void {
    const field = try requiredValue(value, name);
    if (field != .bool or field.bool != expected) return error.InvalidParentProvenance;
}
fn matchString(value: std.json.Value, name: []const u8, expected: []const u8) !void {
    if (!same(try requiredString(value, name), expected)) return error.InvalidParentProvenance;
}
/// Pure, bounded immediate-parent proof used by real capture and tests. All
/// listed history files are byte/hash checked; only the immediate parent delta
/// is replayed. This does not certify every ancestor's claimed execution.
pub fn verifyParentChain(a: std.mem.Allocator, current: []const u8, provenance: []const u8, history: []const File, f: *Failure) !void {
    return verifyParentChainCaptured(a, current, provenance, history, f, .publish);
}
fn verifyParentChainCaptured(a: std.mem.Allocator, current: []const u8, provenance: []const u8, history: []const File, f: *Failure, purpose: CapturePurpose) !void {
    mark(f, "source-provenance.json", "immediate_parent_chain");
    if (current.len > max_project_bytes or provenance.len > max_provenance_bytes) return error.ResourceLimitExceeded;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, provenance, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" });
    defer parsed.deinit();
    const value = parsed.value;
    try checkJsonDepth(value, 0);
    try matchString(value, "schema", "bugu.sme.scene-project-provenance/v1");
    try matchString(value, "author_project_sha256", &hash(current));
    if (value.object.get("project_sha256")) |alias| {
        if (alias != .string or !same(alias.string, &hash(current))) return error.InvalidParentProvenance;
    }
    const generation = if (value.object.get("edit_generation")) |v| try jsonUint(v) else 0;
    if (!admitsGeneration(generation, purpose) or history.len != generation * 4) return error.InvalidParentProvenance;
    const listed = value.object.get("edit_history");
    if (generation == 0) {
        if (listed != null) return error.InvalidParentProvenance;
        return;
    }
    const list = listed orelse return error.InvalidParentProvenance;
    if (list != .array or list.array.items.len != history.len) return error.InvalidParentProvenance;
    var total: usize = 0;
    for (history, list.array.items, 0..) |file, entry, i| {
        var path: [128]u8 = undefined;
        const expected_path = try std.fmt.bufPrint(&path, ".sme-edit-history/{d}/{s}", .{ i / 4 + 1, history_names[i % 4] });
        if (!same(file.path, expected_path) or file.bytes.len > history_caps[i % 4] or file.bytes.len > max_history_bytes - total) return error.InvalidParentProvenance;
        total += file.bytes.len;
        try matchString(entry, "path", file.path);
        try matchString(entry, "sha256", &hash(file.bytes));
        if (try jsonUint(try requiredValue(entry, "bytes")) != file.bytes.len) return error.InvalidParentProvenance;
    }
    const last = history[history.len - 4 ..];
    try matchString(value, "edit_before_project_sha256", &hash(last[0].bytes));
    try matchString(value, "edit_plan_sha256", &hash(last[1].bytes));
    try matchString(value, "edit_receipt_sha256", &hash(last[2].bytes));
    try matchString(value, "edit_parent_provenance_sha256", &hash(last[3].bytes));
    const grandparent = try std.json.parseFromSlice(std.json.Value, a, last[3].bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" });
    defer grandparent.deinit();
    try checkJsonDepth(grandparent.value, 0);
    try matchString(grandparent.value, "schema", "bugu.sme.scene-project-provenance/v1");
    try matchString(grandparent.value, "author_project_sha256", &hash(last[0].bytes));
    if (grandparent.value.object.get("project_sha256")) |alias| {
        if (alias != .string or !same(alias.string, &hash(last[0].bytes))) return error.InvalidParentProvenance;
    }
    const prior_generation = if (grandparent.value.object.get("edit_generation")) |v| try jsonUint(v) else 0;
    if (prior_generation + 1 != generation) return error.InvalidParentProvenance;
    try preservedParentMetadata(grandparent.value, value);
    if (prior_generation == 0) {
        if (grandparent.value.object.contains("edit_history")) return error.InvalidParentProvenance;
    } else {
        const old_list = try requiredValue(grandparent.value, "edit_history");
        if (old_list != .array or old_list.array.items.len != history.len - 4) return error.InvalidParentProvenance;
        for (old_list.array.items, 0..) |entry, i| if (!jsonEqual(entry, list.array.items[i], 0)) return error.InvalidParentProvenance;
    }
    const parent_plan = try parsePlan(a, last[1].bytes, f);
    defer parent_plan.deinit();
    var proof = try replay(a, last[0].bytes, &parent_plan.value, f);
    defer proof.deinit();
    if (!same(proof.after, current)) return error.ReplayMismatch;
    mark(f, "source-provenance.json", "immediate_parent_receipt");
    const receipt = try std.json.parseFromSlice(std.json.Value, a, last[2].bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" });
    defer receipt.deinit();
    const r = receipt.value;
    try checkJsonDepth(r, 0);
    try matchString(r, "schema", "bugu.sme.scene-edit-receipt/v1");
    try matchString(r, "scope", "private_draft_saved_not_publication_receipt");
    try requireBool(r, "original_modified", false);
    try requireBool(r, "draft_saved", true);
    try requireBool(r, "cooperating_writers_serialized", true);
    try requireBool(r, "adversarial_filesystem_cas", false);
    try matchString(r, "before_project_sha256", &hash(last[0].bytes));
    try matchString(r, "after_project_sha256", &hash(current));
    try matchString(r, "parent_provenance_sha256", &hash(last[3].bytes));
    try matchString(r, "plan_sha256", &hash(last[1].bytes));
    try matchString(r, "spec_sha256", try requiredString(value, "spec_sha256"));
    try matchString(r, "script_sha256", try requiredString(value, "script_sha256"));
    if (try jsonUint(try requiredValue(r, "edit_generation")) != generation) return error.InvalidParentProvenance;
    var builds: usize = 0;
    for (parent_plan.value.actions) |action| if (action.operation == .validate or action.operation == .save) {
        builds += 1;
    };
    if (try jsonUint(try requiredValue(r, "pipeline_builds")) != builds) return error.InvalidParentProvenance;
    const actions = try requiredValue(r, "actions");
    if (actions != .array or actions.array.items.len != parent_plan.value.actions.len) return error.InvalidParentProvenance;
    for (actions.array.items, parent_plan.value.actions, 0..) |item, action, i| {
        if (try jsonUint(try requiredValue(item, "action_index")) != i or try jsonUint(try requiredValue(item, "document_id")) != 1 or try jsonUint(try requiredValue(item, "revision_before")) != action.expected_revision or try jsonUint(try requiredValue(item, "revision_after")) != proof.action_revisions[i]) return error.InvalidParentProvenance;
        try matchString(item, "operation", @tagName(action.operation));
        try matchString(item, "draft_sha256", &proof.action_hashes[i]);
        try requireBool(item, "changed", action.operation == .swap or action.operation == .gain or action.operation == .exchange or action.operation == .add_track or action.operation == .remove_track or action.operation == .undo or action.operation == .redo);
        try requireBool(item, "validated", action.operation == .validate or action.operation == .save);
        try requireBool(item, "draft_saved", action.operation == .save);
    }
}

fn jsonEqual(a: std.json.Value, b: std.json.Value, depth: usize) bool {
    if (depth > 64 or std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |v| v == b.bool,
        .integer => |v| v == b.integer,
        .float => |v| v == b.float,
        .number_string => |v| same(v, b.number_string),
        .string => |v| same(v, b.string),
        .array => |v| blk: {
            if (v.items.len != b.array.items.len) break :blk false;
            for (v.items, b.array.items) |x, y| if (!jsonEqual(x, y, depth + 1)) break :blk false;
            break :blk true;
        },
        .object => |v| blk: {
            if (v.count() != b.object.count()) break :blk false;
            var it = v.iterator();
            while (it.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!jsonEqual(entry.value_ptr.*, other, depth + 1)) break :blk false;
            }
            break :blk true;
        },
    };
}
fn derivedField(name: []const u8) bool {
    for ([_][]const u8{ "author_project_sha256", "project_sha256", "edit_generation", "edit_history", "edit_history_scope", "edit_parent_provenance_sha256", "edit_before_project_sha256", "edit_plan_sha256", "edit_receipt_sha256" }) |allowed| if (same(name, allowed)) return true;
    return false;
}
fn preservedParentMetadata(before: std.json.Value, after: std.json.Value) !void {
    if (before != .object or after != .object) return error.InvalidParentProvenance;
    var old = before.object.iterator();
    while (old.next()) |entry| {
        if (derivedField(entry.key_ptr.*)) continue;
        const value = after.object.get(entry.key_ptr.*) orelse return error.InvalidParentProvenance;
        if (!jsonEqual(entry.value_ptr.*, value, 0)) return error.InvalidParentProvenance;
    }
    var new = after.object.iterator();
    while (new.next()) |entry| if (!derivedField(entry.key_ptr.*) and !before.object.contains(entry.key_ptr.*)) return error.InvalidParentProvenance;
}

fn checkJsonDepth(value: std.json.Value, depth: usize) error{JsonDepthLimit}!void {
    if (depth > 64) return error.JsonDepthLimit;
    switch (value) {
        .array => |array| for (array.items) |item| {
            try checkJsonDepth(item, depth + 1);
        },
        .object => |object| {
            var entries = object.iterator();
            while (entries.next()) |entry| try checkJsonDepth(entry.value_ptr.*, depth + 1);
        },
        else => {},
    }
}
