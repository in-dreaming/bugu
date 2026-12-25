//! Explicit editable V3 authority: exact source, immutable policy, complete
//! bounded replay history, and retained media/metadata. No legacy route changes.
//! Hashes bind readable content, not signed ancestry or filesystem CAS.
const std = @import("std");
// Only the separately versioned author executable opts in at compile time.
// Ordinary V3 roots, including their API tests, retain the fixed-only boundary.
const root_module = @import("root");
pub const constant_tempo_stinger_v1 = @import("sme-author-graph-role").constant_tempo_stinger_v1;
const author_role = @import("sme-author-graph-role");
pub const authored_scene_author_v1 = if (@hasDecl(author_role, "authored_scene_author_v1")) author_role.authored_scene_author_v1 else false;
const authored_validation = @import("sme-author-authored-scene-validation-v1");
const authored_wire = @import("sme-authored-scene-bundle-v1");
pub const timing_edit = @import("sme-author-authored-timing-edit-v1");
pub const constant_tempo_stinger_sidechain_v1 = if (@hasDecl(author_role, "constant_tempo_stinger_sidechain_v1")) author_role.constant_tempo_stinger_sidechain_v1 else false;
pub const project = @import("sme-author-project");
pub const work = @import("sme-author-workspace");
pub const edge_edit = @import("sme-author-graph-edge-edit-v3");
pub const structure_edit = @import("sme-author-graph-structure-edit-v3");
pub const stinger_edit = @import("sme-author-graph-stinger-edit-v3");
pub const sidechain_edit = @import("sme-author-graph-sidechain-edit-v3");
pub const layer_sound_swap = @import("sme-author-graph-layer-sound-swap-v3");
pub const layer_gain_edit = @import("sme-author-graph-layer-gain-edit-v3");
pub const initial_state_edit = @import("sme-author-graph-initial-state-edit-v3");
pub const cue_edit = @import("sme-author-graph-cue-edit-v3");
pub const layout_edit = @import("sme-author-graph-layout-edit-v3");
pub const producer = @import("sme-author-graph-bundle-v3");
pub const source = @import("sme-author-graph-source-v3");
pub const preview = @import("sme-author-graph-preview-v3");
pub const wire = @import("sme-scene-graph-artifact-v3");
pub const publication = @import("sme-author-publication");
pub const windows_writer = @import("sme-author-windows-private-writer");
pub const Hash = producer.shared.Hash;
pub const policy_name = "author-spec.json";
pub const authority_name = "source-provenance-v3.json";
pub const history_directory = ".sme-v3-history";
pub const origin_name = history_directory ++ "/origin.toml";
pub const journal_name = history_directory ++ "/journal.json";
pub const plan_schema = "bugu.sme.scene-edit/v3";
pub const journal_schema = "bugu.sme.graph-project-history/v3";
pub const authority_schema = "bugu.sme.graph-project/v3";
pub const max_source_bytes = 64 * 1024;
pub const max_plan_bytes = 64 * 1024;
pub const max_journal_bytes = 1024 * 1024;
pub const max_authority_bytes = 256 * 1024;
pub const max_capture_bytes = 32 * 1024 * 1024;
pub const max_file_bytes = 16 * 1024 * 1024;
pub const max_files = 256;
pub const max_directories = 64;
pub const max_generations = 8;
pub const max_plan_actions = 32;
pub const max_history_actions = 64;
pub const allocator_budget = 512 * 1024 * 1024;
pub const max_output_bytes = 128 * 1024;
pub const Fault = producer.Fault;
pub const Operation = enum { add_layer, remove_layer, retarget, split_state, merge_state, add_edge, remove_edge, set_node_position, set_initial_state, set_exit_cue, set_layer_gain, swap_layer_sounds, set_stinger_overlay, set_fixed_sidechain, set_authored_timing, undo, redo };
pub const Action = struct {
    operation: Operation,
    expected_revision: u64,
    expected_source_sha256: Hash,
    add_layer: ?structure_edit.AddLayer = null,
    remove_layer: ?structure_edit.RemoveLayer = null,
    retarget: ?edge_edit.Action = null,
    split_state: ?structure_edit.SplitState = null,
    merge_state: ?structure_edit.MergeState = null,
    add_edge: ?structure_edit.AddEdge = null,
    remove_edge: ?structure_edit.RemoveEdge = null,
    set_node_position: ?layout_edit.Action = null,
    set_initial_state: ?initial_state_edit.Action = null,
    set_exit_cue: ?cue_edit.Action = null,
    swap_layer_sounds: ?layer_sound_swap.Action = null,
    set_layer_gain: ?layer_gain_edit.Action = null,
    set_stinger_overlay: ?stinger_edit.Action = null,
    set_fixed_sidechain: ?sidechain_edit.Action = null,
    set_authored_timing: ?timing_edit.Action = null,
};
pub const Plan = struct {
    schema: []const u8 = plan_schema,
    expected_project_sha256: Hash,
    expected_policy_sha256: Hash,
    expected_provenance_sha256: Hash,
    expected_revision: u64,
    actions: []const Action,
    route: ?[]const []const u8 = null,
};
pub const Generation = struct { plan: []const u8, after_project_sha256: Hash, after_revision: u64 };
pub const Journal = struct {
    schema: []const u8 = journal_schema,
    origin_source_sha256: Hash,
    policy_sha256: Hash,
    generations: []const Generation,
};
pub const File = struct { path: []const u8, bytes: []const u8 };
pub const PlanGuard = struct { root: std.Io.Dir, path: []const u8, bytes: []const u8 };
pub const Entry = struct { path: []const u8, bytes: usize, sha256: Hash };
pub const Media = struct { sound: []const u8, path: []const u8, bytes: usize, sha256: Hash };
const Inventory = struct { files: []const File, directories: []const []const u8 };
const Authority = struct {
    schema: []const u8 = authority_schema,
    scope: []const u8 = "content_binding_and_complete_replay_not_signed_ancestry",
    project_sha256: Hash,
    origin_source_sha256: Hash,
    policy_sha256: Hash,
    journal_sha256: Hash,
    saved_revision: u64,
    generation: usize,
    sources: [16]Media,
    retained_files: []const Entry,
    retained_directories: []const []const u8,
};
pub const Receipt = struct {
    schema: []const u8 = "bugu.sme.edit-project-result/v3",
    original_modified: bool = false,
    draft_saved: bool = true,
    // Absent from ordinary V3 wire receipts; only explicit composition Save
    // uses the distinct schema and nullable extension fields below.
    compile_validation: ?enum { fixed_sidechain_inner, constant_tempo_stinger_inner, constant_tempo_stinger_sidechain_inner, authored_scene_inner } = null,
    runtime_qualified: ?bool = null,
    project_published: bool,
    before_project_sha256: Hash,
    after_project_sha256: Hash,
    policy_sha256: Hash,
    plan_sha256: Hash,
    final_revision: u64,
    generation: usize,
};
/// Explicit continuation receipt, not ancestry embedded in the new project.
pub const CheckpointReceipt = struct {
    schema: []const u8 = "bugu.sme.graph-checkpoint-result/v1",
    original_modified: bool = false,
    history_reset: bool = true,
    old_history_migrated: bool = false,
    project_published: bool,
    before_project_sha256: Hash,
    before_policy_sha256: Hash,
    before_provenance_sha256: Hash,
    before_journal_sha256: Hash,
    plan_sha256: Hash,
    current_project_sha256: Hash,
    after_project_sha256: Hash,
    after_policy_sha256: Hash,
    after_provenance_sha256: Hash,
    after_journal_sha256: Hash,
    saved_revision: u64,
    current_revision: u64,
    source_generation: usize,
    source_history_actions: usize,
    plan_actions: usize,
    final_revision: u64 = 1,
    generation: usize = 0,
    history_actions: usize = 0,
    can_undo: bool = false,
    can_redo: bool = false,
};
/// This capability is independent of both the ordinary author and its existing
/// versioned metadata editor. It cannot be selected by a request or plan.
pub const stinger_media_replace_v1 = if (@hasDecl(root_module, "constant_tempo_stinger_media_replace_v1")) root_module.constant_tempo_stinger_media_replace_v1 else false;
/// Independent capability: ordinary checkpoint and media replacement keep their guards.
pub const stinger_checkpoint_v1 = if (@hasDecl(root_module, "constant_tempo_stinger_checkpoint_v1")) root_module.constant_tempo_stinger_checkpoint_v1 else false;
pub const StingerCheckpointRequest = struct {
    schema: []const u8,
    expected_project_sha256: Hash,
    expected_policy_sha256: Hash,
    expected_provenance_sha256: Hash,
    expected_journal_sha256: Hash,
    expected_revision: u64,
    expected_plan_sha256: Hash,
    expected_current_project_sha256: Hash,
    expected_current_revision: u64,
    acknowledge_history_reset: bool,
};
pub const StingerCheckpointReceipt = struct {
    schema: []const u8,
    compile_validation: enum { constant_tempo_stinger_inner } = .constant_tempo_stinger_inner,
    runtime_qualified: bool = false,
    lineage: CheckpointReceipt,
    request_sha256: Hash,
};
pub fn parseStingerCheckpointRequest(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(StingerCheckpointRequest) {
    if (bytes.len == 0 or bytes.len > 8192) return error.ResourceLimitExceeded;
    const tree = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .parse_numbers = false });
    defer tree.deinit();
    try fields(tree.value, &.{ "schema", "expected_project_sha256", "expected_policy_sha256", "expected_provenance_sha256", "expected_journal_sha256", "expected_revision", "expected_plan_sha256", "expected_current_project_sha256", "expected_current_revision", "acknowledge_history_reset" }, &.{});
    for ([_][]const u8{ "schema", "expected_project_sha256", "expected_policy_sha256", "expected_provenance_sha256", "expected_journal_sha256", "expected_plan_sha256", "expected_current_project_sha256" }) |name| if (tree.value.object.get(name).? != .string) return error.StringRequired;
    for ([_][]const u8{ "expected_revision", "expected_current_revision" }) |name| _ = try integer(tree.value.object.get(name).?);
    if (tree.value.object.get("acknowledge_history_reset").? != .bool) return error.BooleanRequired;
    return std.json.parseFromSlice(StingerCheckpointRequest, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .ignore_unknown_fields = false });
}
pub const StingerMediaRequest = struct {
    schema: []const u8,
    expected_project_sha256: Hash,
    expected_policy_sha256: Hash,
    expected_provenance_sha256: Hash,
    expected_overlay_sha256: Hash,
    expected_audio_sha256: Hash,
    expected_revision: u64,
    input_bytes: usize,
    input_sha256: Hash,
    frames: u32,
    acknowledge_history_reset: bool,
};
pub const StingerMediaReceipt = struct {
    schema: []const u8,
    compile_validation: enum { constant_tempo_stinger_inner } = .constant_tempo_stinger_inner,
    runtime_qualified: bool = false,
    lineage: CheckpointReceipt,
    request_sha256: Hash,
    media_path: []const u8,
    before_overlay_sha256: Hash,
    after_overlay_sha256: Hash,
    before_audio_sha256: Hash,
    after_audio_sha256: Hash,
    before_frames: u32,
    frames: u32,
    input_bytes: usize,
};
/// Two nominally distinct immutable author roles meet only at this opt-in seam.
/// No caller can supply a forged new origin, history, authority or role flag.
pub const stinger_attach_v1 = if (@hasDecl(root_module, "constant_tempo_stinger_attach_v1")) root_module.constant_tempo_stinger_attach_v1 else false;

/// Explicit additive author capability; no legacy reader gains composition access.
pub const sidechain_attach_v1 = if (@hasDecl(root_module, "constant_tempo_stinger_sidechain_attach_v1")) root_module.constant_tempo_stinger_sidechain_attach_v1 else false;
const SidechainAttachmentSourceState = if (sidechain_attach_v1 and constant_tempo_stinger_sidechain_v1) @import("sme-author-attach-versioned-graph-project-v3").State else State;
fn fileAtCross(files: anytype, path: []const u8) ![]const u8 {
    for (files) |file| if (same(file.path, path)) return file.bytes;
    return error.MissingProjectFile;
}
pub const SidechainAttachRequest = struct {
    schema: []const u8,
    sidechain_definition: []const u8,
    expected_project_sha256: Hash,
    expected_policy_sha256: Hash,
    expected_provenance_sha256: Hash,
    expected_journal_sha256: Hash,
    expected_revision: u64,
    expected_plan_sha256: Hash,
    expected_current_project_sha256: Hash,
    expected_current_revision: u64,
    acknowledge_history_reset: bool,
};
pub fn parseSidechainAttachRequest(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(SidechainAttachRequest) {
    if (bytes.len == 0 or bytes.len > 8192) return error.ResourceLimitExceeded;
    const tree = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .parse_numbers = false });
    defer tree.deinit();
    try fields(tree.value, &.{ "schema", "expected_project_sha256", "expected_policy_sha256", "expected_provenance_sha256", "expected_journal_sha256", "expected_revision", "expected_plan_sha256", "expected_current_project_sha256", "expected_current_revision", "acknowledge_history_reset", "sidechain_definition" }, &.{});
    for ([_][]const u8{ "schema", "expected_project_sha256", "expected_policy_sha256", "expected_provenance_sha256", "expected_journal_sha256", "expected_plan_sha256", "expected_current_project_sha256", "sidechain_definition" }) |name| if (tree.value.object.get(name).? != .string) return error.StringRequired;
    for ([_][]const u8{ "expected_revision", "expected_current_revision" }) |name| _ = try integer(tree.value.object.get(name).?);
    if (tree.value.object.get("acknowledge_history_reset").? != .bool) return error.BooleanRequired;
    return std.json.parseFromSlice(SidechainAttachRequest, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .ignore_unknown_fields = false });
}
pub const SidechainAttachReceipt = struct {
    schema: []const u8,
    compile_validation: enum { constant_tempo_stinger_sidechain_inner } = .constant_tempo_stinger_sidechain_inner,
    runtime_qualified: bool = false,
    lineage: CheckpointReceipt,
    request_sha256: Hash,
    sidechain_sha256: Hash,
    sidechain_definition: []const u8,
};
pub fn sidechainAttachCheck(original: *SidechainAttachmentSourceState, io: std.Io, request_bytes: []const u8, failure: *producer.Failure) !SidechainAttachReceipt {
    var status: publication.PublicationStatus = .{};
    return sidechainAttachImpl(original, io, request_bytes, null, .none, &status, failure);
}
pub fn sidechainAttach(original: *SidechainAttachmentSourceState, io: std.Io, request_bytes: []const u8, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *publication.PublicationStatus, failure: *producer.Failure) !SidechainAttachReceipt {
    return sidechainAttachImpl(original, io, request_bytes, .{ .parent = parent, .name = name }, fault, status, failure);
}
fn sidechainAttachImpl(original: *SidechainAttachmentSourceState, io: std.Io, request_bytes: []const u8, destination: ?State.MediaDestination, fault: Fault, status: *publication.PublicationStatus, failure: *producer.Failure) !SidechainAttachReceipt {
    if (!sidechain_attach_v1 or !constant_tempo_stinger_sidechain_v1) return error.UnsupportedSidechainAttachment;
    if (original.initializing or original.attempted) return error.InvalidOperation;
    if (original.dirty() or original.plan.actions.len != 0) return error.SidechainAttachRequiresCleanSavedProject;
    if (original.plan.route != null) return error.CheckpointRouteNotAllowed;
    if (request_bytes.len > 8192) return error.ResourceLimitExceeded;
    const a = original.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const own = arena.allocator();
    const request = (try parseSidechainAttachRequest(own, request_bytes)).value;
    if (!same(request.schema, "bugu.sme.constant-tempo-stinger-sidechain-attach-request/v1")) return error.InvalidSidechainAttachRequest;
    if (!request.acknowledge_history_reset) return error.HistoryResetAcknowledgmentRequired;
    if (request.expected_revision != original.saved_revision) return error.StaleRevision;
    if (!request.expected_project_sha256.eql(Hash.of(original.saved))) return error.StaleGraphSource;
    if (!request.expected_policy_sha256.eql(Hash.of(original.policy))) return error.StaleGraphPolicy;
    if (!request.expected_provenance_sha256.eql(Hash.of(original.authority))) return error.StaleGraphAuthority;
    if (request.expected_current_revision != original.doc.revision) return error.StaleRevision;
    if (!request.expected_current_project_sha256.eql(Hash.of(original.doc.source()))) return error.StaleGraphSource;
    if (!request.expected_journal_sha256.eql(Hash.of(try fileAtCross(original.captured.files, journal_name)))) return error.StaleProjectHistory;
    if (!request.expected_plan_sha256.eql(Hash.of(original.plan_bytes))) return error.StaleCheckpointPlan;
    const policy = try wire.Policy.parseSupported(a, original.policy);
    if (policy.constant_bpm == null or policy.cue_exit_timing) return error.UnsupportedOverlayProfile;
    var parsed = try project.parse(a, original.saved);
    defer parsed.deinit();
    if (try stinger_edit.parse(a, &parsed) == null) return error.MissingOverlayMetadata;
    if (try sidechain_edit.parse(a, &parsed) != null) return error.ExistingCompositionNotSupported;
    _ = try sidechain_edit.sidechain.parse(a, request.sidechain_definition);
    if (destination) |dest| {
        try outside(io, original.root, dest.parent);
        try project.validateComponent(dest.name);
        if (dest.parent.statFile(io, dest.name, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
    }
    try original.checkOriginal(io);
    // The source remains the immutable old constant-Stinger role; its full
    // saved history is replayed by that reader, never cast into the new role.
    var before_compiled = try original.compile(failure);
    before_compiled.deinit();
    const updated = try sidechain_edit.candidateConstantTempoStinger(own, &parsed, original.policy, .{ .expected_source_sha256 = Hash.of(original.saved).bytes, .expected_policy_sha256 = Hash.of(original.policy).bytes }, .{ .definition = request.sidechain_definition }, max_source_bytes, null);
    // Concrete copies preserve every retained path and byte, including all17 WAVs.
    const files = try own.alloc(File, original.retained.files.len);
    for (original.retained.files, files) |old, *next| next.* = .{ .path = old.path, .bytes = old.bytes };
    const inventory: Inventory = .{ .files = files, .directories = original.retained.directories };
    const journal: Journal = .{ .origin_source_sha256 = Hash.of(updated), .policy_sha256 = Hash.of(original.policy), .generations = &.{} };
    const journal_bytes = try json(own, journal);
    const authority_bytes = try encodeAuthority(own, updated, original.policy, journal_bytes, updated, 1, 0, inventory);
    var total_bytes = updated.len * 2 + original.policy.len + journal_bytes.len + authority_bytes.len;
    for (files) |file| total_bytes += file.bytes.len;
    if (total_bytes > max_capture_bytes or files.len > max_files - 5 or inventory.directories.len > max_directories - 1) return error.ResourceLimitExceeded;
    const captured_files = try own.alloc(File, original.captured.files.len);
    for (original.captured.files, captured_files) |old, *next| next.* = .{ .path = old.path, .bytes = old.bytes };
    const guards = try own.alloc(PlanGuard, original.external_guards.len);
    for (original.external_guards, guards) |old, *next| next.* = .{ .root = old.root, .path = old.path, .bytes = old.bytes };
    var doc = try work.Document.fromSource(a, original.root, 1, .{ .source_bytes = max_source_bytes, .history_entries = max_history_actions, .history_bytes = 8 * 1024 * 1024 }, updated);
    defer doc.deinit();
    var candidate: State = .{ .arena = arena, .allocator = a, .root = original.root, .captured = .{ .files = captured_files, .directories = original.captured.directories }, .retained = inventory, .origin = updated, .policy = original.policy, .saved = updated, .authority = authority_bytes, .journal = journal, .doc = doc, .saved_revision = 1, .history_actions = 0, .plan = undefined, .plan_bytes = undefined, .initializing = true, .external_guards = guards };
    candidate.plan = candidate.emptyPlan();
    candidate.plan_bytes = try json(own, candidate.plan);
    // External empty-plan custody uses the old request bytes, not a generated
    // new-baseline plan. The original guard is checked on each writer boundary.
    var compiled = try candidate.compile(failure);
    defer compiled.deinit();
    if (compiled.publication_scope != .constant_tempo_stinger_sidechain_inner) return error.UnsupportedOverlayProfile;
    var receipt: SidechainAttachReceipt = .{
        .schema = if (destination != null) "bugu.sme.constant-tempo-stinger-sidechain-attach-result/v1" else "bugu.sme.constant-tempo-stinger-sidechain-attach-check-result/v1",
        .lineage = .{
            .history_reset = destination != null,
            .project_published = false,
            .before_project_sha256 = Hash.of(original.saved),
            .before_policy_sha256 = Hash.of(original.policy),
            .before_provenance_sha256 = Hash.of(original.authority),
            .before_journal_sha256 = Hash.of(try fileAt(captured_files, journal_name)),
            .plan_sha256 = Hash.of(original.plan_bytes),
            .current_project_sha256 = Hash.of(original.saved),
            .after_project_sha256 = Hash.of(updated),
            .after_policy_sha256 = Hash.of(original.policy),
            .after_provenance_sha256 = Hash.of(authority_bytes),
            .after_journal_sha256 = Hash.of(journal_bytes),
            .saved_revision = original.saved_revision,
            .current_revision = original.doc.revision,
            .source_generation = original.journal.generations.len,
            .source_history_actions = original.history_actions,
            .plan_actions = 0,
        },
        .request_sha256 = Hash.of(request_bytes),
        .sidechain_sha256 = Hash.of(request.sidechain_definition),
        .sidechain_definition = try original.arena.allocator().dupe(u8, request.sidechain_definition),
    };
    try original.checkOriginal(io);
    if (destination) |dest| {
        original.attempted = true;
        var writer: SidechainAttachmentWriter = .{ .original = original, .checkpoint = .{ .state = &candidate, .parent = dest.parent, .journal = journal_bytes, .authority = authority_bytes, .fault = fault } };
        try publication.publish(io, dest.parent, dest.name, .{ .context = &writer, .write = SidechainAttachmentWriter.write }, switch (fault) {
            .reserve => .reserve,
            .publish => .publish,
            else => .none,
        }, status);
        // No fallible receipt allocation or validation after publication.
        receipt.lineage.project_published = status.payload_published;
    }
    return receipt;
}
const SidechainAttachmentWriter = struct {
    original: *SidechainAttachmentSourceState,
    checkpoint: CheckpointWriter,
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *SidechainAttachmentWriter = @ptrCast(@alignCast(raw));
        try self.original.checkOriginal(io);
        try CheckpointWriter.write(&self.checkpoint, io, root);
        try self.original.checkOriginal(io);
    }
};

pub const attachment_media_path = "audio/stinger-attached-v1.wav";
const AttachmentSourceState = if (stinger_attach_v1 and constant_tempo_stinger_v1) @import("sme-author-ordinary-graph-project-v3").State else State;
pub const StingerAttachRequest = struct {
    schema: []const u8,
    expected_project_sha256: Hash,
    expected_policy_sha256: Hash,
    expected_provenance_sha256: Hash,
    expected_revision: u64,
    input_bytes: usize,
    input_sha256: Hash,
    frames: u32,
    stinger_id: []const u8,
    sync: stinger_edit.overlay.Sync,
    acknowledge_history_reset: bool,
};
/// Validate JSON token types before typed parsing (which permits numeric strings).
pub fn parseStingerAttachRequest(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(StingerAttachRequest) {
    if (bytes.len == 0 or bytes.len > 8192) return error.ResourceLimitExceeded;
    const tree = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .parse_numbers = false });
    defer tree.deinit();
    const v = tree.value;
    try fields(v, &.{ "schema", "expected_project_sha256", "expected_policy_sha256", "expected_provenance_sha256", "expected_revision", "input_bytes", "input_sha256", "frames", "stinger_id", "sync", "acknowledge_history_reset" }, &.{});
    for ([_][]const u8{ "schema", "expected_project_sha256", "expected_policy_sha256", "expected_provenance_sha256", "input_sha256", "stinger_id", "sync" }) |name| if (v.object.get(name).? != .string) return error.StringRequired;
    for ([_][]const u8{ "expected_revision", "input_bytes", "frames" }) |name| _ = try integer(v.object.get(name).?);
    if (v.object.get("acknowledge_history_reset").? != .bool) return error.BooleanRequired;
    return std.json.parseFromSlice(StingerAttachRequest, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .ignore_unknown_fields = false });
}
pub const StingerAttachReceipt = struct {
    schema: []const u8,
    source_author_role: enum { ordinary_constant_tempo } = .ordinary_constant_tempo,
    output_author_role: enum { constant_tempo_stinger_v1 } = .constant_tempo_stinger_v1,
    compile_validation: enum { constant_tempo_stinger_inner } = .constant_tempo_stinger_inner,
    runtime_qualified: bool = false,
    lineage: CheckpointReceipt,
    request_sha256: Hash,
    media_path: []const u8 = attachment_media_path,
    overlay_sha256: Hash,
    audio_sha256: Hash,
    frames: u32,
    input_bytes: usize,
    stinger_id: producer.shared.Id,
    sync: stinger_edit.overlay.Sync,
};
pub fn stingerAttachCheck(original: *AttachmentSourceState, io: std.Io, request_bytes: []const u8, input: []const u8, failure: *producer.Failure) !StingerAttachReceipt {
    var status: publication.PublicationStatus = .{};
    return stingerAttachImpl(original, io, request_bytes, input, null, .none, &status, failure);
}
pub fn stingerAttach(original: *AttachmentSourceState, io: std.Io, request_bytes: []const u8, input: []const u8, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *publication.PublicationStatus, failure: *producer.Failure) !StingerAttachReceipt {
    return stingerAttachImpl(original, io, request_bytes, input, .{ .parent = parent, .name = name }, fault, status, failure);
}
fn stingerAttachImpl(original: *AttachmentSourceState, io: std.Io, request_bytes: []const u8, input: []const u8, destination: ?State.MediaDestination, fault: Fault, status: *publication.PublicationStatus, failure: *producer.Failure) !StingerAttachReceipt {
    if (!stinger_attach_v1 or !constant_tempo_stinger_v1) return error.UnsupportedStingerAttachment;
    if (original.initializing or original.attempted) return error.InvalidOperation;
    if (original.dirty() or original.plan.actions.len != 0) return error.StingerAttachRequiresCleanSavedProject;
    if (original.plan.route != null) return error.CheckpointRouteNotAllowed;
    if (request_bytes.len > 8192 or input.len > 96044) return error.ResourceLimitExceeded;
    const a = original.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const own = arena.allocator();
    const request = (try parseStingerAttachRequest(own, request_bytes)).value;
    if (!same(request.schema, "bugu.sme.constant-tempo-stinger-attach-request/v1")) return error.InvalidStingerAttachRequest;
    if (!request.acknowledge_history_reset) return error.HistoryResetAcknowledgmentRequired;
    if (request.expected_revision != original.saved_revision) return error.StaleRevision;
    if (!request.expected_project_sha256.eql(Hash.of(original.saved))) return error.StaleGraphSource;
    if (!request.expected_policy_sha256.eql(Hash.of(original.policy))) return error.StaleGraphPolicy;
    if (!request.expected_provenance_sha256.eql(Hash.of(original.authority))) return error.StaleGraphAuthority;
    if (request.input_bytes != input.len or !request.input_sha256.eql(Hash.of(input))) return error.AttachmentMediaMismatch;
    const policy = try wire.Policy.parseSupported(a, original.policy);
    if (policy.constant_bpm == null or policy.cue_exit_timing) return error.UnsupportedOverlayProfile;
    var parsed = try project.parse(a, original.saved);
    defer parsed.deinit();
    for (parsed.metadata()) |entry| if (same(entry.id, stinger_edit.metadata_id) or same(entry.id, sidechain_edit.metadata_id)) return error.ExistingCompositionNotSupported;
    // This tool owns one new fixed resident path. Existing files, directories,
    // authority entries and scene paths can never authorize overwriting it.
    for (original.captured.files) |file| if (same(file.path, attachment_media_path) or same(file.path, "audio")) return error.AttachmentPathAlreadyExists;
    for (original.captured.directories) |dir| if (same(dir, attachment_media_path) or std.mem.startsWith(u8, dir, attachment_media_path ++ "/")) return error.AttachmentPathAlreadyExists;
    for (parsed.sourceAST().sound_sources) |snd| if (same(snd.path, attachment_media_path)) return error.AliasedOverlayMedia;
    if (original.captured.files.len >= max_files) return error.ResourceLimitExceeded;
    if (input.len < 46 or (input.len - 44) % 2 != 0) return error.InvalidOverlayWave;
    const frames: u32 = @intCast((input.len - 44) / 2);
    if (request.frames != frames) return error.AttachmentFramesMismatch;
    const definition_bytes = try json(own, .{ .schema = stinger_edit.overlay.schema, .stinger_id = request.stinger_id, .source_path = attachment_media_path, .audio_sha256 = request.input_sha256, .frames = frames, .sync = request.sync });
    const definition = try stinger_edit.overlay.parse(a, definition_bytes);
    const pcm = try stinger_edit.overlay.decode(a, &definition, input);
    a.free(pcm);
    if (destination) |dest| {
        try outside(io, original.root, dest.parent);
        try project.validateComponent(dest.name);
        if (dest.parent.statFile(io, dest.name, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
    }
    try original.checkOriginal(io);
    // The source is still an ordinary State, with all saved generations and
    // undo/redo replay validated by its ordinary reader and compiler.
    var before_compiled = try original.compile(failure);
    before_compiled.deinit();
    const updated = try stinger_edit.attachmentCandidate(own, &parsed, definition_bytes, max_source_bytes);
    // Concrete field copies, never cross-role casts or mutable role switching.
    const files = try own.alloc(File, original.retained.files.len + 1);
    for (original.retained.files, files[0..original.retained.files.len]) |old, *next| next.* = .{ .path = old.path, .bytes = old.bytes };
    files[files.len - 1] = .{ .path = attachment_media_path, .bytes = try own.dupe(u8, input) };
    std.mem.sort(File, files, {}, fileLess);
    var directories: std.ArrayList([]const u8) = .empty;
    try directories.appendSlice(own, original.retained.directories);
    if (!hasDirectory(original.retained.directories, "audio")) try directories.append(own, "audio");
    std.mem.sort([]const u8, directories.items, {}, pathLess);
    const inventory: Inventory = .{ .files = files, .directories = directories.items };
    const ledger = try validateLedger(own, try mediaEntries(own, updated, original.policy, files), files);
    // A user declaration is valid only when the source carries its exact
    // import binding, matching the existing ordinary media-update contract.
    for (ledger.sources) |entry| if (entry.declaration == .user_declared) {
        const index = parsed.sourceAST().lookup(.sounds, entry.sound) orelse return error.InvalidMediaLedger;
        const declared = for (parsed.sourceAST().sound_sources) |snd| {
            if (snd.sound == index) break snd.import != null;
        } else false;
        if (!declared) return error.InvalidMediaLedger;
    };
    const journal: Journal = .{ .origin_source_sha256 = Hash.of(updated), .policy_sha256 = Hash.of(original.policy), .generations = &.{} };
    const journal_bytes = try json(own, journal);
    const authority_bytes = try encodeAuthority(own, updated, original.policy, journal_bytes, updated, 1, 0, inventory);
    var total_bytes = updated.len * 2 + original.policy.len + journal_bytes.len + authority_bytes.len;
    for (files) |file| total_bytes += file.bytes.len;
    if (total_bytes > max_capture_bytes or files.len > max_files - 5 or inventory.directories.len > max_directories - 1) return error.ResourceLimitExceeded;
    const captured_files = try own.alloc(File, original.captured.files.len);
    for (original.captured.files, captured_files) |old, *next| next.* = .{ .path = old.path, .bytes = old.bytes };
    const guards = try own.alloc(PlanGuard, original.external_guards.len);
    for (original.external_guards, guards) |old, *next| next.* = .{ .root = old.root, .path = old.path, .bytes = old.bytes };
    var doc = try work.Document.fromSource(a, original.root, 1, .{ .source_bytes = max_source_bytes, .history_entries = max_history_actions, .history_bytes = 8 * 1024 * 1024 }, updated);
    defer doc.deinit();
    var candidate: State = .{ .arena = arena, .allocator = a, .root = original.root, .captured = .{ .files = captured_files, .directories = original.captured.directories }, .retained = inventory, .origin = updated, .policy = original.policy, .saved = updated, .authority = authority_bytes, .journal = journal, .doc = doc, .saved_revision = 1, .history_actions = 0, .plan = undefined, .plan_bytes = undefined, .initializing = true, .external_guards = guards };
    candidate.plan = candidate.emptyPlan();
    candidate.plan_bytes = try json(own, candidate.plan);
    // External empty-plan custody uses the old request bytes, not a generated
    // new-baseline plan. The original guard is checked on each writer boundary.
    var compiled = try candidate.compile(failure);
    defer compiled.deinit();
    if (compiled.publication_scope != .constant_tempo_stinger_inner) return error.UnsupportedOverlayProfile;
    var receipt: StingerAttachReceipt = .{
        .schema = if (destination != null) "bugu.sme.constant-tempo-stinger-attach-result/v1" else "bugu.sme.constant-tempo-stinger-attach-check-result/v1",
        .lineage = .{
            .history_reset = destination != null,
            .project_published = false,
            .before_project_sha256 = Hash.of(original.saved),
            .before_policy_sha256 = Hash.of(original.policy),
            .before_provenance_sha256 = Hash.of(original.authority),
            .before_journal_sha256 = Hash.of(try fileAt(captured_files, journal_name)),
            .plan_sha256 = Hash.of(original.plan_bytes),
            .current_project_sha256 = Hash.of(original.saved),
            .after_project_sha256 = Hash.of(updated),
            .after_policy_sha256 = Hash.of(original.policy),
            .after_provenance_sha256 = Hash.of(authority_bytes),
            .after_journal_sha256 = Hash.of(journal_bytes),
            .saved_revision = original.saved_revision,
            .current_revision = original.doc.revision,
            .source_generation = original.journal.generations.len,
            .source_history_actions = original.history_actions,
            .plan_actions = 0,
        },
        .request_sha256 = Hash.of(request_bytes),
        .overlay_sha256 = Hash.of(definition_bytes),
        .audio_sha256 = request.input_sha256,
        .frames = frames,
        .input_bytes = input.len,
        .stinger_id = .{ .value = definition.stinger_id },
        .sync = definition.sync,
    };
    try original.checkOriginal(io);
    if (destination) |dest| {
        original.attempted = true;
        var writer: AttachmentWriter = .{ .original = original, .checkpoint = .{ .state = &candidate, .parent = dest.parent, .journal = journal_bytes, .authority = authority_bytes, .fault = fault } };
        try publication.publish(io, dest.parent, dest.name, .{ .context = &writer, .write = AttachmentWriter.write }, switch (fault) {
            .reserve => .reserve,
            .publish => .publish,
            else => .none,
        }, status);
        // No fallible receipt allocation or validation after publication.
        receipt.lineage.project_published = status.payload_published;
    }
    return receipt;
}
const AttachmentWriter = struct {
    original: *AttachmentSourceState,
    checkpoint: CheckpointWriter,
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *AttachmentWriter = @ptrCast(@alignCast(raw));
        try self.original.checkOriginal(io);
        try CheckpointWriter.write(&self.checkpoint, io, root);
        try self.original.checkOriginal(io);
    }
};

pub const ledger_name = "media-source-ledger.json";
pub const MediaRequest = struct {
    schema: []const u8,
    sound: []const u8,
    expected_source_sha256: Hash,
    expected_media_sha256: Hash,
    input_bytes: usize,
    input_sha256: Hash,
    original_filename: []const u8,
    license: []const u8,
};
pub const LedgerEntry = struct {
    sound: []const u8,
    path: []const u8,
    bytes: usize,
    sha256: Hash,
    declaration: enum { existing_baseline, user_declared },
    original_filename: ?[]const u8 = null,
    license: ?[]const u8 = null,
};
pub const Ledger = struct {
    schema: []const u8,
    license_scope: []const u8,
    sources: [16]LedgerEntry,
};
pub const MediaReceipt = struct {
    schema: []const u8 = "bugu.sme.media-update-result/v1",
    original_modified: bool = false,
    history_reset: bool = true,
    old_history_migrated: bool = false,
    project_published: bool,
    before_project_sha256: Hash,
    before_policy_sha256: Hash,
    before_provenance_sha256: Hash,
    before_journal_sha256: Hash,
    plan_sha256: Hash,
    current_project_sha256: Hash,
    after_project_sha256: Hash,
    after_policy_sha256: Hash,
    after_provenance_sha256: Hash,
    after_journal_sha256: Hash,
    saved_revision: u64,
    current_revision: u64,
    source_generation: usize,
    source_history_actions: usize,
    plan_actions: usize,
    final_revision: u64 = 1,
    generation: usize = 0,
    history_actions: usize = 0,
    can_undo: bool = false,
    can_redo: bool = false,

    request_sha256: Hash,
    sound: []const u8,
    media_path: []const u8,
    before_media_sha256: Hash,
    after_media_sha256: Hash,
    media_bytes: usize,
    ledger_sha256: Hash,
};
fn declarationText(text: []const u8, max: usize) bool {
    if (text.len == 0 or text.len > max or !std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |c| if (c < 32 or c == 127) return false;
    return true;
}
fn filenameValid(text: []const u8) bool {
    return declarationText(text, 255) and !same(text, ".") and !same(text, "..") and std.mem.indexOfAny(u8, text, "/\\") == null;
}
fn validateLedger(a: std.mem.Allocator, media: [16]Media, files: []const File) !Ledger {
    var result: Ledger = .{ .schema = "bugu.sme.media-source-ledger/v1", .license_scope = "user_declarations_not_independently_verified", .sources = undefined };
    for (media, 0..) |m, i| result.sources[i] = .{ .sound = m.sound, .path = m.path, .bytes = m.bytes, .sha256 = m.sha256, .declaration = .existing_baseline };
    for (files) |file| if (same(file.path, ledger_name)) {
        if (file.bytes.len > 32 * 1024) return error.ResourceLimitExceeded;
        const raw = try std.json.parseFromSlice(std.json.Value, a, file.bytes, .{});
        defer raw.deinit();
        try fields(raw.value, &.{ "schema", "license_scope", "sources" }, &.{});
        const rows = raw.value.object.get("sources").?;
        if (rows != .array or rows.array.items.len != 16) return error.InvalidMediaLedger;
        for (rows.array.items) |row| {
            try fields(row, &.{ "sound", "path", "bytes", "sha256", "declaration" }, &.{ "original_filename", "license" });
            const kind = row.object.get("declaration").?;
            if (kind != .string) return error.InvalidMediaLedger;
            if (same(kind.string, "existing_baseline") and (row.object.contains("original_filename") or row.object.contains("license"))) return error.InvalidMediaLedger;
        }
        const parsed = try std.json.parseFromSlice(Ledger, a, file.bytes, .{ .allocate = .alloc_always });
        // Caller owns an arena; retain copied strings until publication finishes.
        const value = parsed.value;
        if (!same(value.schema, result.schema) or !same(value.license_scope, result.license_scope)) return error.InvalidMediaLedger;
        var seen: [16]bool = @splat(false);
        for (value.sources) |entry| {
            var found = false;
            for (media, 0..) |m, i| if (same(entry.sound, m.sound)) {
                if (seen[i] or !same(entry.path, m.path) or entry.bytes != m.bytes or !entry.sha256.eql(m.sha256)) return error.InvalidMediaLedger;
                seen[i] = true;
                found = true;
                switch (entry.declaration) {
                    .existing_baseline => if (entry.original_filename != null or entry.license != null) return error.InvalidMediaLedger,
                    .user_declared => if (!filenameValid(entry.original_filename orelse return error.InvalidMediaLedger) or !declarationText(entry.license orelse return error.InvalidMediaLedger, 1024)) return error.InvalidMediaLedger,
                }
                result.sources[i] = entry;
            };
            if (!found) return error.InvalidMediaLedger;
        }
    };
    return result;
}
fn canonicalWav(bytes: []const u8, frames: u64) !void {
    // Both legacy and explicit constant profiles use the exact canonical container.
    wire.constant_tempo.validateWav(bytes, frames) catch return error.InvalidReplacementWav;
}

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
pub fn json(a: std.mem.Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}
fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128 or !std.unicode.utf8ValidateSlice(id)) return false;
    for (id) |c| if (c < 32 or c == 127) return false;
    return true;
}
fn fields(v: std.json.Value, required: []const []const u8, optional: []const []const u8) !void {
    if (v != .object) return error.ObjectRequired;
    var it = v.object.iterator();
    while (it.next()) |item| {
        var found = false;
        for (required) |name| if (same(name, item.key_ptr.*)) {
            found = true;
        };
        for (optional) |name| if (same(name, item.key_ptr.*)) {
            found = true;
        };
        if (!found) return error.UnknownField;
    }
    for (required) |name| if (!v.object.contains(name)) return error.MissingField;
}
fn integer(v: std.json.Value) !u64 {
    if (v != .number_string or v.number_string.len == 0) return error.UnsignedIntegerRequired;
    for (v.number_string) |c| if (c < '0' or c > '9') return error.UnsignedIntegerRequired;
    const n = std.fmt.parseInt(u64, v.number_string, 10) catch return error.UnsignedIntegerRequired;
    if (n > 9007199254740991) return error.IntegerOutOfRange;
    return n;
}
fn gainInteger(v: std.json.Value) !i8 {
    if (v != .number_string or v.number_string.len == 0) return error.InvalidLayerGain;
    const digits = if (v.number_string[0] == '-') v.number_string[1..] else v.number_string;
    if (digits.len == 0) return error.InvalidLayerGain;
    for (digits) |c| if (c < '0' or c > '9') return error.InvalidLayerGain;
    const gain = std.fmt.parseInt(i8, v.number_string, 10) catch return error.InvalidLayerGain;
    if (gain < -60 or gain > 0) return error.InvalidLayerGain;
    return gain;
}
const payload_names = [_][]const u8{ "add_layer", "remove_layer", "retarget", "split_state", "merge_state", "add_edge", "remove_edge", "set_node_position", "set_initial_state", "set_exit_cue", "set_layer_gain", "swap_layer_sounds", "set_stinger_overlay", "set_fixed_sidechain", "set_authored_timing" };
fn payloadFields(operation: Operation) []const []const u8 {
    return switch (operation) {
        .add_layer => &.{ "state", "segment", "layer", "sound", "expected_layer_count" },
        .remove_layer => &.{ "state", "segment", "layer", "expected_sound", "expected_gain_db", "expected_layer_count" },
        .retarget => &.{ "edge", "expected_from", "expected_to", "new_from", "new_to" },
        .split_state => &.{ "state", "layer", "new_state", "new_edge" },
        .merge_state => &.{ "state", "expected_predecessor", "expected_edge" },
        .add_edge => &.{ "edge", "from", "to" },
        .remove_edge => &.{ "edge", "expected_from", "expected_to" },
        .set_node_position => &.{ "state", "x", "y" },
        .swap_layer_sounds => &.{ "state_a", "segment_a", "layer_a", "expected_sound_a", "state_b", "segment_b", "layer_b", "expected_sound_b" },
        .set_layer_gain => &.{ "state", "segment", "layer", "expected_gain_db", "gain_db" },
        .set_initial_state => &.{ "expected_initial_state", "initial_state" },
        .set_exit_cue => &.{ "state", "segment", "cue", "expected_tick", "tick" },
        .set_stinger_overlay, .set_fixed_sidechain => &.{"definition"},
        .set_authored_timing => &.{ "tempo_id", "loop_end_tick", "regions", "exit_cues", "transitions" },
        .undo, .redo => &.{},
    };
}
/// Also guard typed callers: exactly the selected operation may carry payload.
/// Keeping these checks at applyAction means journal replay cannot bypass them.
fn checkActionPayload(action: Action) !void {
    inline for (payload_names) |name| {
        if (@field(action, name)) |payload| {
            if (!same(name, @tagName(action.operation))) return if (comptime same(name, "retarget")) error.UnexpectedRetarget else error.UnexpectedActionPayload;
            if (comptime same(name, "add_layer") or same(name, "remove_layer")) {
                try structure_edit.validateMembership(payload);
            } else if (comptime same(name, "set_authored_timing")) {
                if (!authored_scene_author_v1) return error.UnsupportedAuthoredTimingOperation;
                if (payload.regions.len == 0 or payload.regions.len > 8 or payload.exit_cues.len > 8 or payload.transitions.len > 8) return error.ResourceLimitExceeded;
            } else if (comptime same(name, "set_node_position")) {
                try layout_edit.validateAction(payload);
            } else if (comptime same(name, "set_stinger_overlay")) {
                try stinger_edit.validateAction(payload);
            } else if (comptime same(name, "set_fixed_sidechain")) {
                try sidechain_edit.validateAction(payload);
            } else if (comptime same(name, "swap_layer_sounds")) {
                try layer_sound_swap.validateAction(payload);
            } else if (comptime same(name, "set_layer_gain")) {
                try layer_gain_edit.validateAction(payload);
            } else if (comptime same(name, "set_initial_state")) {
                try initial_state_edit.validateAction(payload);
            } else if (comptime same(name, "set_exit_cue")) {
                if (!validId(payload.state) or !validId(payload.segment) or !validId(payload.cue)) return error.InvalidAuthorId;
                _ = try wire.cue_timing.exitFrame(payload.expected_tick);
                _ = try wire.cue_timing.exitFrame(payload.tick);
            } else {
                inline for (std.meta.fields(@TypeOf(payload))) |field| if (!validId(@field(payload, field.name))) return error.InvalidAuthorId;
            }
        } else if (same(name, @tagName(action.operation))) return if (comptime same(name, "retarget")) error.MissingRetarget else error.MissingActionPayload;
    }
}
pub fn parsePlan(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Plan) {
    if (bytes.len == 0 or bytes.len > max_plan_bytes) return error.ResourceLimitExceeded;
    var tree = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .parse_numbers = false });
    defer tree.deinit();
    const v = tree.value;
    try fields(v, &.{ "schema", "expected_project_sha256", "expected_policy_sha256", "expected_provenance_sha256", "expected_revision", "actions" }, &.{"route"});
    _ = try integer(v.object.get("expected_revision").?);
    const actions = v.object.get("actions").?;
    if (actions != .array or actions.array.items.len > max_plan_actions) return error.ResourceLimitExceeded;
    for (actions.array.items) |action| {
        try fields(action, &.{ "operation", "expected_revision", "expected_source_sha256" }, &payload_names);
        _ = try integer(action.object.get("expected_revision").?);
        const operation = action.object.get("operation").?;
        if (operation != .string) return error.StringRequired;
        const kind = std.meta.stringToEnum(Operation, operation.string) orelse return error.UnsupportedOperation;
        if (kind == .set_authored_timing and !authored_scene_author_v1) return error.UnsupportedAuthoredTimingOperation;
        for (payload_names) |name| if (action.object.contains(name) and !same(name, operation.string)) return if (same(name, "retarget")) error.UnexpectedRetarget else error.UnexpectedActionPayload;
        if (kind != .undo and kind != .redo) {
            const target = action.object.get(operation.string) orelse return error.MissingField;
            try fields(target, payloadFields(kind), &.{});
            if (kind == .set_authored_timing) {
                try parseTimingPayload(target);
            } else if (kind == .add_layer or kind == .remove_layer) {
                const count = try integer(target.object.get("expected_layer_count").?);
                if (count < 1 or count > 4) return error.InvalidLayerCount;
                var it = target.object.iterator();
                while (it.next()) |entry| {
                    if (same(entry.key_ptr.*, "expected_layer_count")) continue;
                    if (same(entry.key_ptr.*, "expected_gain_db")) {
                        _ = try gainInteger(entry.value_ptr.*);
                    } else if (entry.value_ptr.* != .string or !validId(entry.value_ptr.string)) return error.InvalidAuthorId;
                }
            } else if (kind == .set_node_position) {
                const state = target.object.get("state").?;
                if (state != .string or !validId(state.string)) return error.InvalidAuthorId;
                const x = try integer(target.object.get("x").?);
                const y = try integer(target.object.get("y").?);
                if (x > layout_edit.max_coordinate or y > layout_edit.max_coordinate) return error.InvalidCanvasCoordinate;
                try layout_edit.validateAction(.{ .state = state.string, .x = @intCast(x), .y = @intCast(y) });
            } else if (kind == .set_stinger_overlay) {
                const definition = target.object.get("definition").?;
                if (definition != .string) return error.StringRequired;
                _ = try stinger_edit.overlay.parse(a, definition.string);
            } else if (kind == .set_fixed_sidechain) {
                const definition = target.object.get("definition").?;
                if (definition != .string) return error.StringRequired;
                _ = try sidechain_edit.sidechain.parse(a, definition.string);
            } else if (kind == .set_layer_gain) {
                for ([_][]const u8{ "state", "segment", "layer" }) |name| {
                    const id = target.object.get(name).?;
                    if (id != .string or !validId(id.string)) return error.InvalidAuthorId;
                }
                const old = try gainInteger(target.object.get("expected_gain_db").?);
                const next = try gainInteger(target.object.get("gain_db").?);
                if (old == next) return error.NoEditApplied;
            } else if (kind == .set_exit_cue) {
                for ([_][]const u8{ "state", "segment", "cue" }) |name| {
                    const id = target.object.get(name).?;
                    if (id != .string or !validId(id.string)) return error.InvalidAuthorId;
                }
                _ = try wire.cue_timing.exitFrame(try integer(target.object.get("expected_tick").?));
                _ = try wire.cue_timing.exitFrame(try integer(target.object.get("tick").?));
            } else {
                var it = target.object.iterator();
                while (it.next()) |entry| if (entry.value_ptr.* != .string or !validId(entry.value_ptr.string)) return error.InvalidAuthorId;
            }
        }
    }
    if (v.object.get("route")) |route| {
        if (route != .array or route.array.items.len == 0 or route.array.items.len > 9) return error.InvalidRouteStateCount;
        for (route.array.items) |id| if (id != .string or !validId(id.string)) return error.InvalidAuthorId;
    }
    var parsed = try std.json.parseFromSlice(Plan, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .ignore_unknown_fields = false });
    errdefer parsed.deinit();
    if (!same(parsed.value.schema, plan_schema)) return error.UnsupportedVersion;
    for (parsed.value.actions) |action| switch (action.operation) {
        .set_initial_state => try initial_state_edit.validateAction(action.set_initial_state.?),
        .swap_layer_sounds => try layer_sound_swap.validateAction(action.swap_layer_sounds.?),
        .add_layer => try structure_edit.validateMembership(action.add_layer.?),
        .remove_layer => try structure_edit.validateMembership(action.remove_layer.?),
        else => {},
    };
    return parsed;
}
fn fileAt(files: []const File, path: []const u8) ![]const u8 {
    for (files) |file| if (same(file.path, path)) return file.bytes;
    return error.MissingProjectAuthority;
}
fn hasFile(files: []const File, path: []const u8) bool {
    for (files) |file| if (same(file.path, path)) return true;
    return false;
}
fn hasDirectory(directories: []const []const u8, path: []const u8) bool {
    for (directories) |dir| if (same(dir, path)) return true;
    return false;
}
fn fileLess(_: void, lhs: File, rhs: File) bool {
    return std.mem.lessThan(u8, lhs.path, rhs.path);
}
fn pathLess(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}
const Capture = struct {
    a: std.mem.Allocator,
    io: std.Io,
    root: std.Io.Dir,
    files: std.ArrayList(File) = .empty,
    directories: std.ArrayList([]const u8) = .empty,
    bytes: usize = 0,
    fn walk(self: *Capture, dir: std.Io.Dir, prefix: []const u8, depth: usize) anyerror!void {
        if (depth > 8) return error.ResourceLimitExceeded;
        var iterable = try dir.openDir(self.io, ".", .{ .iterate = true, .follow_symlinks = false });
        defer iterable.close(self.io);
        if ((try iterable.stat(self.io)).kind != .directory) return error.UnsafeProjectEntry;
        var it = iterable.iterate();
        while (try it.next(self.io)) |entry| {
            try project.validateComponent(entry.name);
            const path = if (prefix.len == 0) try self.a.dupe(u8, entry.name) else try std.fmt.allocPrint(self.a, "{s}/{s}", .{ prefix, entry.name });
            if (!producer.shared.validatePath(path)) return error.InvalidProjectPath;
            switch (entry.kind) {
                .file => {
                    if (self.files.items.len == max_files) return error.ResourceLimitExceeded;
                    const cap: usize = if (same(path, project.manifest_name) or same(path, origin_name)) max_source_bytes else if (same(path, policy_name)) wire.max_policy_bytes else if (same(path, journal_name)) max_journal_bytes else if (same(path, authority_name)) max_authority_bytes else max_file_bytes;
                    const bytes = try producer.readFile(self.a, self.io, self.root, path, @min(cap, max_capture_bytes - self.bytes));
                    self.bytes += bytes.len;
                    try self.files.append(self.a, .{ .path = path, .bytes = bytes });
                },
                .directory => {
                    // No implicit repository/cache/recovery import. Every admitted
                    // directory is retained, including empty marker directories.
                    if (depth == 0 and !same(path, "audio") and !same(path, "markers") and !same(path, "profiles") and !same(path, ".sme-edit-history") and !same(path, history_directory)) return error.UnsupportedProjectDirectory;
                    if (self.directories.items.len == max_directories) return error.ResourceLimitExceeded;
                    try self.directories.append(self.a, path);
                    const child = try dir.openDir(self.io, entry.name, .{ .follow_symlinks = false });
                    defer child.close(self.io);
                    // Check the acquired no-follow capability before descent.
                    if ((try child.stat(self.io)).kind != .directory) return error.UnsafeProjectEntry;
                    try self.walk(child, path, depth + 1);
                },
                else => return error.UnsafeProjectEntry,
            }
        }
    }
};
fn capture(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir) !Inventory {
    if ((try root.stat(io)).kind != .directory) return error.UnsafeProjectEntry;
    var c: Capture = .{ .a = a, .io = io, .root = root };
    try c.walk(root, "", 0);
    // Generic authored raw projects need not contain an empty metadata directory.
    // Preserve actual directory inventory, including absence, for reopen/custody.
    // Every pre-existing role retains its original required-markers contract.
    if (!hasDirectory(c.directories.items, "audio") or (!authored_scene_author_v1 and !hasDirectory(c.directories.items, "markers"))) return error.MissingProjectDirectory;
    std.mem.sort(File, c.files.items, {}, fileLess);
    std.mem.sort([]const u8, c.directories.items, {}, pathLess);
    return .{ .files = try c.files.toOwnedSlice(a), .directories = try c.directories.toOwnedSlice(a) };
}
fn isAuthority(path: []const u8) bool {
    return same(path, project.manifest_name) or same(path, policy_name) or same(path, authority_name) or same(path, origin_name) or same(path, journal_name);
}
fn retained(a: std.mem.Allocator, input: Inventory) !Inventory {
    var files: std.ArrayList(File) = .empty;
    var directories: std.ArrayList([]const u8) = .empty;
    for (input.files) |file| {
        if (isAuthority(file.path)) continue;
        if (std.mem.startsWith(u8, file.path, history_directory ++ "/")) return error.UnexpectedAuthorityEntry;
        try files.append(a, file);
    }
    for (input.directories) |dir| {
        if (same(dir, history_directory)) continue;
        if (std.mem.startsWith(u8, dir, history_directory ++ "/")) return error.UnexpectedAuthorityEntry;
        try directories.append(a, dir);
    }
    return .{ .files = try files.toOwnedSlice(a), .directories = try directories.toOwnedSlice(a) };
}
fn author(ast: *const producer.pipeline.compiler.SourceAST, table: producer.pipeline.compiler.schema.Table, index: usize) ![]const u8 {
    for (ast.authors) |entry| if (entry.table == table and entry.index == index) return entry.id;
    return error.MissingAuthoredIdentity;
}
fn mediaEntries(a: std.mem.Allocator, text: []const u8, policy_bytes: []const u8, files: []const File) ![16]Media {
    if (authored_scene_author_v1) return authoredMediaEntries(a, text, policy_bytes, files);
    var parsed = try project.parse(a, text);
    defer parsed.deinit();
    const selected_policy = try wire.Policy.parseSupported(a, policy_bytes);
    if (constant_tempo_stinger_sidechain_v1 and try sidechain_edit.parse(a, &parsed) == null) return error.MissingSidechainMetadata;
    if (constant_tempo_stinger_v1) {
        if (selected_policy.constant_bpm == null or selected_policy.cue_exit_timing) return error.UnsupportedOverlayProfile;
        if (try stinger_edit.parse(a, &parsed) == null) return error.MissingOverlayMetadata;
    }
    if (selected_policy.constant_bpm != null or selected_policy.fixed_meter_6_8) {
        for (parsed.metadata()) |entry| if ((!constant_tempo_stinger_v1 and same(entry.id, stinger_edit.metadata_id)) or (!constant_tempo_stinger_sidechain_v1 and same(entry.id, sidechain_edit.metadata_id))) return error.UnsupportedConstantTempoOperation;
        if (constant_tempo_stinger_v1) if (try stinger_edit.parse(a, &parsed)) |definition| {
            const samples = try stinger_edit.overlay.decode(a, &definition, try fileAt(files, definition.path()));
            a.free(samples);
        };
    }
    if (try sidechain_edit.parse(a, &parsed) != null and (selected_policy.cue_exit_timing or (selected_policy.constant_bpm != null and !constant_tempo_stinger_sidechain_v1) or selected_policy.fixed_meter_6_8)) return error.UnsupportedFixedSidechainProfile;
    _ = try source.profileSupported(parsed.sourceAST(), selected_policy, null);
    const ast = parsed.sourceAST();
    var result: [16]Media = undefined;
    var total: usize = 0;
    for (ast.sound_sources, 0..) |snd, i| {
        const bytes = try fileAt(files, snd.path);
        if (selected_policy.fixed_meter_6_8) try wire.constant_tempo.validateFixedMeterWav(bytes, 288000);
        if (selected_policy.constant_bpm) |bpm| try wire.constant_tempo.validateWav(bytes, (try wire.constant_tempo.facts(bpm)).loop_frames);
        if (bytes.len == 0 or bytes.len > max_file_bytes - total) return error.ResourceLimitExceeded;
        total += bytes.len;
        result[i] = .{ .sound = try a.dupe(u8, try author(ast, .sounds, snd.sound)), .path = try a.dupe(u8, snd.path), .bytes = bytes.len, .sha256 = Hash.of(bytes) };
        if (snd.import) |declared| if (!std.mem.eql(u8, &declared.source_hash, &result[i].sha256.bytes)) return error.ProtectedMediaChanged;
    }
    return result;
}
fn encodeAuthority(a: std.mem.Allocator, origin: []const u8, policy: []const u8, journal: []const u8, current: []const u8, revision: u64, generation: usize, inventory: Inventory) ![]u8 {
    const entries = try a.alloc(Entry, inventory.files.len);
    defer a.free(entries);
    for (inventory.files, 0..) |file, i| entries[i] = .{ .path = file.path, .bytes = file.bytes.len, .sha256 = Hash.of(file.bytes) };
    // Use a separate arena for temporary parsed author IDs and path copies.
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const media = try mediaEntries(scratch.allocator(), current, policy, inventory.files);
    const result = try json(a, Authority{ .project_sha256 = Hash.of(current), .origin_source_sha256 = Hash.of(origin), .policy_sha256 = Hash.of(policy), .journal_sha256 = Hash.of(journal), .saved_revision = revision, .generation = generation, .sources = media, .retained_files = entries, .retained_directories = inventory.directories });
    errdefer a.free(result);
    if (result.len > max_authority_bytes) return error.ResourceLimitExceeded;
    return result;
}
fn checkPlan(plan: Plan, saved: []const u8, policy: []const u8, authority: []const u8, revision: u64) !void {
    if (plan.expected_revision != revision) return error.StaleRevision;
    if (!plan.expected_project_sha256.eql(Hash.of(saved))) return error.StaleGraphSource;
    if (!plan.expected_policy_sha256.eql(Hash.of(policy))) return error.StaleGraphPolicy;
    if (!plan.expected_provenance_sha256.eql(Hash.of(authority))) return error.StaleGraphAuthority;
}
pub fn applyAction(a: std.mem.Allocator, doc: *work.Document, policy: []const u8, action: Action) !bool {
    if (authored_scene_author_v1) return applyAuthoredAction(a, doc, policy, action);
    if (action.operation == .set_authored_timing) return error.UnsupportedAuthoredTimingOperation;
    const selected = try wire.Policy.parseSupported(a, policy);
    if (constant_tempo_stinger_sidechain_v1) switch (action.operation) {
        .set_node_position, .set_fixed_sidechain, .undo, .redo => {},
        else => return error.UnsupportedConstantTempoSidechainOperation,
    };
    if (constant_tempo_stinger_v1 and !constant_tempo_stinger_sidechain_v1) switch (action.operation) {
        .set_layer_gain, .set_stinger_overlay, .set_node_position, .retarget, .add_edge, .remove_edge, .split_state, .merge_state, .set_initial_state, .swap_layer_sounds, .add_layer, .remove_layer, .undo, .redo => {},
        else => return error.UnsupportedConstantTempoStingerOperation,
    };
    if (selected.constant_bpm != null or selected.fixed_meter_6_8) switch (action.operation) {
        .set_exit_cue => return error.UnsupportedConstantTempoOperation,
        .set_fixed_sidechain => if (!constant_tempo_stinger_sidechain_v1) return error.UnsupportedConstantTempoOperation,
        .set_stinger_overlay => if (!constant_tempo_stinger_v1) return error.UnsupportedConstantTempoOperation,
        else => {},
    };
    if (action.expected_revision != doc.revision) return error.StaleRevision;
    if (!action.expected_source_sha256.eql(Hash.of(doc.source()))) return error.StaleGraphSource;
    try checkActionPayload(action);
    const request: edge_edit.Request = .{ .expected_source_sha256 = action.expected_source_sha256.bytes, .expected_policy_sha256 = wire.exactBytesHash(policy), .constant_tempo_stinger_arrangement = constant_tempo_stinger_v1 and selected.constant_bpm != null };
    return switch (action.operation) {
        .add_layer => structure_edit.apply(a, doc, action.expected_revision, policy, request, .{ .add_layer = action.add_layer.? }, max_source_bytes, null),
        .remove_layer => structure_edit.apply(a, doc, action.expected_revision, policy, request, .{ .remove_layer = action.remove_layer.? }, max_source_bytes, null),
        .retarget => edge_edit.retarget(a, doc, action.expected_revision, policy, request, action.retarget.?, max_source_bytes, null),
        .split_state => structure_edit.splitState(a, doc, action.expected_revision, policy, request, action.split_state.?, max_source_bytes, null),
        .merge_state => structure_edit.mergeState(a, doc, action.expected_revision, policy, request, action.merge_state.?, max_source_bytes, null),
        .add_edge => structure_edit.addEdge(a, doc, action.expected_revision, policy, request, action.add_edge.?, max_source_bytes, null),
        .remove_edge => structure_edit.removeEdge(a, doc, action.expected_revision, policy, request, action.remove_edge.?, max_source_bytes, null),
        .set_node_position => layout_edit.apply(a, doc, action.expected_revision, policy, request, action.set_node_position.?, max_source_bytes, null),
        .set_stinger_overlay => stinger_edit.apply(a, doc, action.expected_revision, policy, request, action.set_stinger_overlay.?, max_source_bytes, null),
        .set_fixed_sidechain => if (constant_tempo_stinger_sidechain_v1) sidechain_edit.applyConstantTempoStinger(a, doc, action.expected_revision, policy, request, action.set_fixed_sidechain.?, max_source_bytes) else sidechain_edit.apply(a, doc, action.expected_revision, policy, request, action.set_fixed_sidechain.?, max_source_bytes, null),
        .swap_layer_sounds => layer_sound_swap.apply(a, doc, action.expected_revision, policy, request, action.swap_layer_sounds.?, max_source_bytes, null),
        .set_layer_gain => layer_gain_edit.apply(a, doc, action.expected_revision, policy, request, action.set_layer_gain.?, max_source_bytes, null),
        .set_initial_state => initial_state_edit.apply(a, doc, action.expected_revision, policy, request, action.set_initial_state.?, max_source_bytes, null),
        .set_exit_cue => cue_edit.apply(a, doc, action.expected_revision, policy, request, action.set_exit_cue.?, max_source_bytes, null),
        .set_authored_timing => error.UnsupportedAuthoredTimingOperation,
        .undo => doc.undo(action.expected_revision),
        .redo => doc.redo(action.expected_revision),
    };
}
fn selectedRoute(a: std.mem.Allocator, text: []const u8, policy_bytes: []const u8, route: ?[]const []const u8) !source.graph_core.Route {
    if (authored_scene_author_v1) {
        if (route != null) return error.CheckpointRouteNotAllowed;
        var parsed = try project.parse(a, text);
        defer parsed.deinit();
        var layout = try layout_edit.parse(a, &parsed);
        defer layout.deinit();
        const projected = try authored_validation.source.projectTiming(a, parsed.sourceAST(), try authored_validation.Policy.parse(a, policy_bytes), null);
        const script = try authored_wire.program(&projected.graph);
        return projected.graph.route(&.{ script.storage[0].state_id.?, script.storage[1].state_id.?, script.storage[2].state_id.? }, null);
    }
    if (constant_tempo_stinger_sidechain_v1 and route != null) return error.CheckpointRouteNotAllowed;
    var parsed = try project.parse(a, text);
    defer parsed.deinit();
    var layout = try layout_edit.parse(a, &parsed);
    defer layout.deinit();
    const selected_policy = try wire.Policy.parseSupported(a, policy_bytes);
    if (try sidechain_edit.parse(a, &parsed) != null and (selected_policy.cue_exit_timing or (selected_policy.constant_bpm != null and !constant_tempo_stinger_sidechain_v1) or selected_policy.fixed_meter_6_8)) return error.UnsupportedFixedSidechainProfile;
    const projection = try source.profileSupported(parsed.sourceAST(), selected_policy, null);
    if (route) |names| {
        const bytes = try json(a, names);
        defer a.free(bytes);
        return producer.parseRoute(a, bytes, &projection);
    }
    return projection.graph.defaultRoute().route;
}
const Replay = struct { doc: work.Document, authority: []u8, actions: usize };
fn replaySaved(a: std.mem.Allocator, root: std.Io.Dir, origin: []const u8, policy: []const u8, journal: Journal, inventory: Inventory) !Replay {
    if (!same(journal.schema, journal_schema) or journal.generations.len > max_generations or !journal.origin_source_sha256.eql(Hash.of(origin)) or !journal.policy_sha256.eql(Hash.of(policy))) return error.InvalidProjectHistory;
    var doc = try work.Document.fromSource(a, root, 1, .{ .source_bytes = max_source_bytes, .history_entries = max_history_actions, .history_bytes = 8 * 1024 * 1024 }, origin);
    errdefer doc.deinit();
    _ = try selectedRoute(a, origin, policy, null);
    var prefix = journal;
    prefix.generations = &.{};
    const initial_journal = try json(a, prefix);
    defer a.free(initial_journal);
    var authority = try encodeAuthority(a, origin, policy, initial_journal, origin, 1, 0, inventory);
    errdefer a.free(authority);
    var count: usize = 0;
    for (journal.generations, 0..) |generation, i| {
        var parsed = try parsePlan(a, generation.plan);
        defer parsed.deinit();
        const plan = parsed.value;
        try checkPlan(plan, doc.source(), policy, authority, doc.revision);
        if (plan.actions.len > max_history_actions - count) return error.ResourceLimitExceeded;
        count += plan.actions.len;
        for (plan.actions) |action| _ = try applyAction(a, &doc, policy, action);
        _ = try selectedRoute(a, doc.source(), policy, plan.route);
        if (generation.after_revision != doc.revision or !generation.after_project_sha256.eql(Hash.of(doc.source()))) return error.HistoryReplayMismatch;
        prefix.generations = journal.generations[0 .. i + 1];
        const encoded = try json(a, prefix);
        defer a.free(encoded);
        const next = try encodeAuthority(a, origin, policy, encoded, doc.source(), doc.revision, i + 1, inventory);
        a.free(authority);
        authority = next;
    }
    return .{ .doc = doc, .authority = authority, .actions = count };
}

pub const State = struct {
    arena: std.heap.ArenaAllocator,
    allocator: std.mem.Allocator,
    root: std.Io.Dir, // borrowed, held throughout every operation
    captured: Inventory,
    retained: Inventory,
    origin: []const u8,
    policy: []const u8,
    saved: []const u8,
    authority: []const u8,
    journal: Journal,
    doc: work.Document,
    saved_revision: u64,
    history_actions: usize,
    plan: Plan,
    plan_bytes: []const u8,
    plan_storage: ?std.json.Parsed(Plan) = null,
    initializing: bool = false,
    attempted: bool = false,
    plan_guard: ?PlanGuard = null,
    external_guards: []const PlanGuard = &.{},
    pub fn deinit(self: *State) void {
        self.doc.deinit();
        if (self.plan_storage) |parsed| parsed.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn sourceDirty(self: *const State) bool {
        return !same(self.doc.source(), self.saved);
    }
    pub fn historyDirty(self: *const State) bool {
        return self.plan.actions.len != 0;
    }
    pub fn dirty(self: *const State) bool {
        return self.sourceDirty() or self.historyDirty();
    }
    pub fn emptyPlan(self: *const State) Plan {
        return .{ .expected_project_sha256 = Hash.of(self.saved), .expected_policy_sha256 = Hash.of(self.policy), .expected_provenance_sha256 = Hash.of(self.authority), .expected_revision = self.saved_revision, .actions = &.{} };
    }
    pub fn checkOriginal(self: *const State, io: std.Io) !void {
        for (self.external_guards) |guard| {
            const bytes = try producer.readFile(self.allocator, io, guard.root, guard.path, max_file_bytes);
            defer self.allocator.free(bytes);
            if (!same(bytes, guard.bytes)) return error.ProtectedMediaRequestChanged;
        }
        if (self.plan_guard) |guard| {
            const bytes = try producer.readFile(self.allocator, io, guard.root, guard.path, max_plan_bytes);
            defer self.allocator.free(bytes);
            if (!same(bytes, guard.bytes) or !same(bytes, self.plan_bytes)) return error.ProtectedPlanChanged;
        }
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const actual = try capture(scratch.allocator(), io, self.root);
        if (actual.files.len != self.captured.files.len or actual.directories.len != self.captured.directories.len) return error.ProtectedInputChanged;
        for (actual.directories, self.captured.directories) |now, old| if (!same(now, old)) return error.ProtectedInputChanged;
        for (actual.files, self.captured.files) |now, old| if (!same(now.path, old.path) or !same(now.bytes, old.bytes)) return error.ProtectedInputChanged;
    }
    /// Entire-plan failure atomicity. Recreate a candidate via genuine history
    /// replay; no visible draft/history/plan changes until every check succeeds.
    pub fn apply(self: *State, io: std.Io, bytes: []const u8) !void {
        if (self.initializing or self.attempted) return error.InvalidOperation;
        const parsed = try parsePlan(self.allocator, bytes);
        var committed = false;
        defer if (!committed) parsed.deinit();
        const owned_bytes = try parsed.arena.allocator().dupe(u8, bytes);
        const plan = parsed.value;
        try checkPlan(plan, self.saved, self.policy, self.authority, self.saved_revision);
        if (plan.actions.len > max_history_actions - self.history_actions) return error.ResourceLimitExceeded;
        var candidate = try replaySaved(self.allocator, self.root, self.origin, self.policy, self.journal, self.retained);
        var transferred = false;
        defer if (!transferred) candidate.doc.deinit();
        defer self.allocator.free(candidate.authority);
        for (plan.actions) |action| _ = try applyAction(self.allocator, &candidate.doc, self.policy, action);
        _ = try selectedRoute(self.allocator, candidate.doc.source(), self.policy, plan.route);
        try self.checkOriginal(io);
        self.doc.deinit();
        if (self.plan_storage) |old| old.deinit();
        self.doc = candidate.doc;
        transferred = true;
        self.plan_storage = parsed;
        committed = true;
        self.plan = plan;
        self.plan_bytes = owned_bytes;
        self.plan_guard = null;
    }
    pub fn artifact(self: *const State) !preview.Preview {
        if (authored_scene_author_v1) return error.AuthoredSceneRequiresExplicitBundle;
        var parsed = try project.parse(self.allocator, self.doc.source());
        defer parsed.deinit();
        // This remains a source-only scene projection, never an overlay playback receipt.
        _ = try stinger_edit.parse(self.allocator, &parsed);
        const route = try selectedRoute(self.allocator, self.doc.source(), self.policy, self.plan.route);
        return preview.prepare(self.allocator, &parsed, self.policy, .{ .expected_source_sha256 = wire.exactBytesHash(self.doc.source()), .expected_policy_sha256 = wire.exactBytesHash(self.policy), .route_state_ids = route.states() }, null);
    }
    /// Genuine V3 compile/import/quality gates over captured bytes for all16
    /// sources, including currently unarranged sources. Not a mock validator.
    pub fn compile(self: *const State, failure: *producer.Failure) !producer.Bundle {
        if (authored_scene_author_v1) return error.AuthoredSceneRequiresExplicitBundle;
        var parsed = try project.parse(self.allocator, self.doc.source());
        defer parsed.deinit();
        var layout = try layout_edit.parse(self.allocator, &parsed);
        defer layout.deinit();
        const route = if (self.plan.route) |names| try json(self.allocator, names) else null;
        defer if (route) |bytes| self.allocator.free(bytes);
        var resolver: MemoryResolver = .{ .files = self.retained.files };
        if (try sidechain_edit.parse(self.allocator, &parsed) != null) {
            const input = try compositionInputs(self.allocator, &parsed, self.policy, self.retained.files);
            if (constant_tempo_stinger_sidechain_v1) return producer.prepareConstantTempoStingerSidechainWithResolver(self.allocator, .{ .project_source = input.project_source, .policy = input.policy, .sidechain_definition = input.sidechain_definition, .overlay_definition = input.overlay_definition, .overlay_wav = input.overlay_wav }, route, .{ .context = &resolver, .read = MemoryResolver.read }, failure);
            // Any failure is terminal. Never retry via ordinary compilation.
            return producer.prepareFixedSidechainWithResolver(self.allocator, input, route, .{ .context = &resolver, .read = MemoryResolver.read }, failure);
        }
        if (try stinger_edit.parse(self.allocator, &parsed)) |definition| {
            const selected = try wire.Policy.parseSupported(self.allocator, self.policy);
            if (selected.fixed_meter_6_8 or selected.cue_exit_timing or (selected.constant_bpm != null and !constant_tempo_stinger_v1)) return error.UnsupportedOverlayProfile;
            if (constant_tempo_stinger_v1 and selected.constant_bpm != null) {
                const definition_bytes = for (parsed.metadata()) |entry| {
                    if (same(entry.id, stinger_edit.metadata_id)) break entry.value;
                } else return error.MissingOverlayMetadata;
                return producer.prepareConstantTempoStingerWithResolver(self.allocator, .{ .source = self.doc.source(), .policy = self.policy, .overlay = definition_bytes, .audio = try fileAt(self.retained.files, definition.path()) }, route, .{ .context = &resolver, .read = MemoryResolver.read }, failure);
            }
            const wav = try fileAt(self.retained.files, definition.path());
            const samples = try stinger_edit.overlay.decode(self.allocator, &definition, wav);
            self.allocator.free(samples);
        }
        return producer.prepareWithResolver(self.allocator, &parsed, self.policy, route, .{ .context = &resolver, .read = MemoryResolver.read }, failure);
    }
    const PreparedPublication = struct { journal: []const u8, authority: []const u8, ordinary: bool, receipt: Receipt };
    fn preparePublication(self: *State, failure: *producer.Failure) !PreparedPublication {
        if (self.attempted) return error.OperationAlreadyRun;
        if (!self.initializing and self.journal.generations.len == max_generations) return error.ResourceLimitExceeded;
        // Compile before preparing any public payload. A source-only preview is
        // never reused as a media or quality receipt.
        var compiled = if (authored_scene_author_v1) try compileAuthored(self, failure) else try self.compile(failure);
        defer compiled.deinit();
        const own = self.arena.allocator();
        var next_journal = self.journal;
        if (!self.initializing) {
            const generations = try own.alloc(Generation, self.journal.generations.len + 1);
            @memcpy(generations[0..self.journal.generations.len], self.journal.generations);
            generations[self.journal.generations.len] = .{ .plan = self.plan_bytes, .after_project_sha256 = Hash.of(self.doc.source()), .after_revision = self.doc.revision };
            next_journal.generations = generations;
        }
        const journal_bytes = try json(own, next_journal);
        if (journal_bytes.len > max_journal_bytes) return error.ResourceLimitExceeded;
        const next_authority = try encodeAuthority(own, self.origin, self.policy, journal_bytes, self.doc.source(), self.doc.revision, next_journal.generations.len, self.retained);
        self.attempted = true;
        return .{ .journal = journal_bytes, .authority = next_authority, .ordinary = compiled.publication_scope == .ordinary and !authored_scene_author_v1, .receipt = .{ .schema = if (authored_scene_author_v1) "bugu.sme.authored-scene-edit-project-result/v1" else if (compiled.publication_scope == .constant_tempo_stinger_sidechain_inner) "bugu.sme.constant-tempo-stinger-sidechain-edit-project-result/v1" else if (compiled.publication_scope == .constant_tempo_stinger_inner) "bugu.sme.constant-tempo-stinger-edit-project-result/v1" else if (compiled.publication_scope == .fixed_sidechain_inner) "bugu.sme.fixed-sidechain-edit-project-result/v1" else "bugu.sme.edit-project-result/v3", .compile_validation = if (authored_scene_author_v1) .authored_scene_inner else if (compiled.publication_scope == .constant_tempo_stinger_sidechain_inner) .constant_tempo_stinger_sidechain_inner else if (compiled.publication_scope == .constant_tempo_stinger_inner) .constant_tempo_stinger_inner else if (compiled.publication_scope == .fixed_sidechain_inner) .fixed_sidechain_inner else null, .runtime_qualified = if (authored_scene_author_v1) false else if (compiled.publication_scope != .ordinary) false else null, .project_published = false, .before_project_sha256 = Hash.of(self.saved), .after_project_sha256 = Hash.of(self.doc.source()), .policy_sha256 = Hash.of(self.policy), .plan_sha256 = Hash.of(self.plan_bytes), .final_revision = self.doc.revision, .generation = next_journal.generations.len } };
    }
    pub fn publish(self: *State, io: std.Io, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *publication.PublicationStatus, failure: *producer.Failure) !Receipt {
        if (self.attempted) return error.OperationAlreadyRun;
        if (!self.initializing and self.journal.generations.len == max_generations) return error.ResourceLimitExceeded;
        try outside(io, self.root, parent);
        try self.checkOriginal(io);
        var prepared = try self.preparePublication(failure);
        var writer: ProjectWriter = .{ .state = self, .parent = parent, .journal = prepared.journal, .authority = prepared.authority, .fault = fault };
        try publication.publish(io, parent, name, .{ .context = &writer, .write = ProjectWriter.write }, switch (fault) {
            .reserve => .reserve,
            .publish => .publish,
            else => .none,
        }, status);
        prepared.receipt.project_published = status.payload_published;
        return prepared.receipt;
    }
    /// Opt-in ordinary Windows Save/Init only. Other authored roles and
    /// publication through an unheld parent remain unsupported.
    pub fn publishWindows(self: *State, io: std.Io, source_chain: *const windows_writer.Chain, destination_chain: *const windows_writer.Chain, name: []const u8, fault: windows_writer.Fault, outcome: *windows_writer.Outcome, failure: *producer.Failure) !Receipt {
        if (comptime @import("builtin").os.tag != .windows or authored_scene_author_v1 or constant_tempo_stinger_v1 or constant_tempo_stinger_sidechain_v1) return error.UnsupportedWindowsPublication;
        outcome.* = .{};
        try windows_writer.Chain.requireDisjoint(source_chain, destination_chain, self.root);
        try project.validateComponent(name);
        const native = windows_writer.c;
        const policy = native.bugu_writer_policy_new() orelse return error.PrivatePolicyInitFailed;
        defer native.bugu_writer_policy_free(policy);
        var parent_id: native.BuguPrivateIdentity = undefined;
        if (native.bugu_private_inspect(policy, destination_chain.handle(), 1, &parent_id) == 0) return error.UnsupportedWindowsPublication;
        var guard = try WindowsInputGuard.acquire(self, io, source_chain, destination_chain);
        defer guard.deinit();
        var prepared = try self.preparePublication(failure);
        if (!prepared.ordinary) return error.UnsupportedWindowsPublication;
        var project_writer: ProjectWriter = .{ .state = self, .parent = destination_chain.dir(), .journal = prepared.journal, .authority = prepared.authority, .fault = .none };
        const own = self.arena.allocator();
        const dirs = try own.alloc([]const u8, self.retained.directories.len + 1);
        @memcpy(dirs[0..self.retained.directories.len], self.retained.directories);
        dirs[dirs.len - 1] = history_directory;
        const files = try own.alloc(windows_writer.File, self.retained.files.len + ProjectWriter.paths.len);
        for (self.retained.files, files[0..self.retained.files.len]) |file, *slot| slot.* = .{ .path = file.path, .bytes = file.bytes };
        for (ProjectWriter.paths, project_writer.values(), files[self.retained.files.len..]) |path, bytes, *slot| slot.* = .{ .path = path, .bytes = bytes };
        var check: WindowsProjectValidator = .{ .writer = &project_writer, .guard = &guard };
        outcome.* = windows_writer.publishValidated(self.allocator, io, policy, destination_chain.handle(), name, .{ .directories = dirs, .files = files }, fault, .{ .context = &check, .check = WindowsProjectValidator.check });
        switch (outcome.state) {
            .rejected => return error.WindowsPublicationRejected,
            .unknown => return error.WindowsPublicationUnknown,
            .published => {},
        }
        prepared.receipt.project_published = true;
        return prepared.receipt;
    }
    pub fn stingerCheckpointCheck(self: *State, io: std.Io, request: []const u8, failure: *producer.Failure) !StingerCheckpointReceipt {
        var status: publication.PublicationStatus = .{};
        return self.stingerCheckpointImpl(io, request, null, .none, &status, failure);
    }
    pub fn stingerCheckpoint(self: *State, io: std.Io, request: []const u8, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *publication.PublicationStatus, failure: *producer.Failure) !StingerCheckpointReceipt {
        return self.stingerCheckpointImpl(io, request, .{ .parent = parent, .name = name }, fault, status, failure);
    }
    fn stingerCheckpointImpl(self: *State, io: std.Io, request_bytes: []const u8, destination: ?MediaDestination, fault: Fault, status: *publication.PublicationStatus, failure: *producer.Failure) !StingerCheckpointReceipt {
        if (!stinger_checkpoint_v1 or !constant_tempo_stinger_v1) return error.UnsupportedStingerCheckpoint;
        if (self.initializing or self.attempted) return error.InvalidOperation;
        if (self.plan.route != null) return error.CheckpointRouteNotAllowed;
        const selected = try wire.Policy.parseSupported(self.allocator, self.policy);
        if (selected.constant_bpm == null or selected.fixed_meter_6_8 or selected.cue_exit_timing) return error.UnsupportedOverlayProfile;
        // Both saved and fully replayed draft must be the existing Stinger role.
        for ([_][]const u8{ self.saved, self.doc.source() }) |text| {
            var parsed = try project.parse(self.allocator, text);
            defer parsed.deinit();
            if (try sidechain_edit.parse(self.allocator, &parsed) != null) return error.UnsupportedOverlayProfile;
            if (try stinger_edit.parse(self.allocator, &parsed) == null) return error.MissingOverlayMetadata;
        }
        const parsed_request = try parseStingerCheckpointRequest(self.allocator, request_bytes);
        defer parsed_request.deinit();
        const request = parsed_request.value;
        if (!same(request.schema, "bugu.sme.constant-tempo-stinger-checkpoint-request/v1")) return error.InvalidStingerCheckpointRequest;
        if (!request.acknowledge_history_reset) return error.HistoryResetAcknowledgmentRequired;
        if (request.expected_revision != self.saved_revision or request.expected_current_revision != self.doc.revision) return error.StaleRevision;
        if (!request.expected_project_sha256.eql(Hash.of(self.saved)) or !request.expected_current_project_sha256.eql(Hash.of(self.doc.source()))) return error.StaleGraphSource;
        if (!request.expected_policy_sha256.eql(Hash.of(self.policy))) return error.StaleGraphPolicy;
        if (!request.expected_provenance_sha256.eql(Hash.of(self.authority))) return error.StaleGraphAuthority;
        const before_journal = Hash.of(try fileAt(self.captured.files, journal_name));
        if (!request.expected_journal_sha256.eql(before_journal)) return error.StaleProjectHistory;
        if (!request.expected_plan_sha256.eql(Hash.of(self.plan_bytes))) return error.StaleCheckpointPlan;
        if (destination) |dest| try outside(io, self.root, dest.parent);
        try self.checkOriginal(io);
        var compiled = try self.compile(failure);
        defer compiled.deinit();
        if (compiled.publication_scope != .constant_tempo_stinger_inner) return error.UnsupportedOverlayProfile;
        const own = self.arena.allocator();
        const journal_bytes = try json(own, Journal{ .origin_source_sha256 = Hash.of(self.doc.source()), .policy_sha256 = Hash.of(self.policy), .generations = &.{} });
        const authority_bytes = try encodeAuthority(own, self.doc.source(), self.policy, journal_bytes, self.doc.source(), 1, 0, self.retained);
        var total_bytes = self.doc.source().len * 2 + self.policy.len + journal_bytes.len + authority_bytes.len;
        for (self.retained.files) |file| total_bytes += file.bytes.len;
        if (total_bytes > max_capture_bytes) return error.ResourceLimitExceeded;
        // All fallible preparation precedes publication. No media inventory is rewritten.
        var receipt: StingerCheckpointReceipt = .{
            .schema = if (destination != null) "bugu.sme.constant-tempo-stinger-checkpoint-result/v1" else "bugu.sme.constant-tempo-stinger-checkpoint-check-result/v1",
            .request_sha256 = Hash.of(request_bytes),
            .lineage = .{
                .history_reset = destination != null,
                .project_published = false,
                .before_project_sha256 = Hash.of(self.saved),
                .before_policy_sha256 = Hash.of(self.policy),
                .before_provenance_sha256 = Hash.of(self.authority),
                .before_journal_sha256 = before_journal,
                .plan_sha256 = Hash.of(self.plan_bytes),
                .current_project_sha256 = Hash.of(self.doc.source()),
                .after_project_sha256 = Hash.of(self.doc.source()),
                .after_policy_sha256 = Hash.of(self.policy),
                .after_provenance_sha256 = Hash.of(authority_bytes),
                .after_journal_sha256 = Hash.of(journal_bytes),
                .saved_revision = self.saved_revision,
                .current_revision = self.doc.revision,
                .source_generation = self.journal.generations.len,
                .source_history_actions = self.history_actions,
                .plan_actions = self.plan.actions.len,
            },
        };
        if (destination) |dest| {
            self.attempted = true;
            var writer: CheckpointWriter = .{ .state = self, .parent = dest.parent, .journal = journal_bytes, .authority = authority_bytes, .fault = fault };
            try publication.publish(io, dest.parent, dest.name, .{ .context = &writer, .write = CheckpointWriter.write }, switch (fault) {
                .reserve => .reserve,
                .publish => .publish,
                else => .none,
            }, status);
            receipt.lineage.project_published = status.payload_published;
        } else try self.checkOriginal(io);
        return receipt;
    }
    /// Deliberate new editing baseline. Never called by init, save or read.
    pub fn checkpoint(self: *State, io: std.Io, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *publication.PublicationStatus, failure: *producer.Failure) !CheckpointReceipt {
        if ((try wire.Policy.parseSupported(self.allocator, self.policy)).fixed_meter_6_8) return error.UnsupportedFixedMeterOperation;
        if (self.initializing or self.attempted) return error.InvalidOperation;
        if (self.plan.route != null) return error.CheckpointRouteNotAllowed;
        // Reject composition on both original and draft, even a plan that removes it.
        for ([_][]const u8{ self.saved, self.doc.source() }) |text| {
            var parsed = try project.parse(self.allocator, text);
            defer parsed.deinit();
            if (try sidechain_edit.parse(self.allocator, &parsed) != null) return error.CheckpointCompositionNotSupported;
            if (try stinger_edit.parse(self.allocator, &parsed) != null) return error.CheckpointCompositionNotSupported;
        }
        for (self.plan.actions) |action| switch (action.operation) {
            .set_stinger_overlay, .set_fixed_sidechain => return error.CheckpointCompositionNotSupported,
            else => {},
        };
        try outside(io, self.root, parent);
        try self.checkOriginal(io);
        var compiled = try self.compile(failure);
        defer compiled.deinit();
        const own = self.arena.allocator();
        const next_journal: Journal = .{ .origin_source_sha256 = Hash.of(self.doc.source()), .policy_sha256 = Hash.of(self.policy), .generations = &.{} };
        const journal_bytes = try json(own, next_journal);
        const next_authority = try encodeAuthority(own, self.doc.source(), self.policy, journal_bytes, self.doc.source(), 1, 0, self.retained);
        self.attempted = true;
        var writer: CheckpointWriter = .{ .state = self, .parent = parent, .journal = journal_bytes, .authority = next_authority, .fault = fault };
        try publication.publish(io, parent, name, .{ .context = &writer, .write = CheckpointWriter.write }, switch (fault) {
            .reserve => .reserve,
            .publish => .publish,
            else => .none,
        }, status);
        return .{
            .project_published = status.payload_published,
            .before_project_sha256 = Hash.of(self.saved),
            .before_policy_sha256 = Hash.of(self.policy),
            .before_provenance_sha256 = Hash.of(self.authority),
            .before_journal_sha256 = Hash.of(try fileAt(self.captured.files, journal_name)),
            .plan_sha256 = Hash.of(self.plan_bytes),
            .current_project_sha256 = Hash.of(self.doc.source()),
            .after_project_sha256 = Hash.of(self.doc.source()),
            .after_policy_sha256 = Hash.of(self.policy),
            .after_provenance_sha256 = Hash.of(next_authority),
            .after_journal_sha256 = Hash.of(journal_bytes),
            .saved_revision = self.saved_revision,
            .current_revision = self.doc.revision,
            .source_generation = self.journal.generations.len,
            .source_history_actions = self.history_actions,
            .plan_actions = self.plan.actions.len,
        };
    }
    pub fn mediaUpdate(self: *State, io: std.Io, request_bytes: []const u8, input: []const u8, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *publication.PublicationStatus, failure: *producer.Failure) !MediaReceipt {
        return self.mediaUpdateImpl(io, request_bytes, input, .{ .parent = parent, .name = name }, fault, status, failure);
    }
    /// No destination capability and no call to the publisher. The same replay,
    /// media capture, typed candidate and compiler gates serve both modes.
    pub fn mediaCheck(self: *State, io: std.Io, request_bytes: []const u8, input: []const u8, failure: *producer.Failure) !MediaReceipt {
        var status: publication.PublicationStatus = .{};
        return self.mediaUpdateImpl(io, request_bytes, input, null, .none, &status, failure);
    }
    const MediaDestination = struct { parent: std.Io.Dir, name: []const u8 };
    fn mediaUpdateImpl(self: *State, io: std.Io, request_bytes: []const u8, input: []const u8, destination: ?MediaDestination, fault: Fault, status: *publication.PublicationStatus, failure: *producer.Failure) !MediaReceipt {
        const selected_policy = try wire.Policy.parseSupported(self.allocator, self.policy);
        if (selected_policy.fixed_meter_6_8) return error.UnsupportedFixedMeterOperation;
        const loop_frames: u64 = if (selected_policy.fixed_meter_6_8) 288000 else if (selected_policy.constant_bpm) |bpm| (try wire.constant_tempo.facts(bpm)).loop_frames else 384000;
        if (self.initializing or self.attempted) return error.InvalidOperation;
        if (request_bytes.len > 8192) return error.ResourceLimitExceeded;
        const own = self.arena.allocator();
        const request = (try std.json.parseFromSlice(MediaRequest, own, request_bytes, .{ .allocate = .alloc_always })).value;
        if (!same(request.schema, "bugu.sme.media-update-request/v1") or !validId(request.sound) or !filenameValid(request.original_filename) or !declarationText(request.license, 1024)) return error.InvalidMediaRequest;
        if (!request.expected_source_sha256.eql(Hash.of(self.doc.source()))) return error.StaleGraphSource;
        if (request.input_bytes != input.len or !request.input_sha256.eql(Hash.of(input))) return error.ReplacementMediaMismatch;
        try canonicalWav(input, loop_frames);
        // Reject composition even if hidden by a saved or pending undo/redo tail.
        for ([_][]const u8{ self.origin, self.saved, self.doc.source() }) |text| {
            var parsed = try project.parse(self.allocator, text);
            defer parsed.deinit();
            if (try sidechain_edit.parse(self.allocator, &parsed) != null or try stinger_edit.parse(self.allocator, &parsed) != null) return error.CheckpointCompositionNotSupported;
        }
        for (self.journal.generations) |generation| {
            const parsed = try parsePlan(self.allocator, generation.plan);
            defer parsed.deinit();
            for (parsed.value.actions) |action| switch (action.operation) {
                .set_stinger_overlay, .set_fixed_sidechain => return error.CheckpointCompositionNotSupported,
                else => {},
            };
        }
        if (self.plan.route != null) return error.CheckpointRouteNotAllowed;
        for (self.plan.actions) |action| switch (action.operation) {
            .set_stinger_overlay, .set_fixed_sidechain => return error.CheckpointCompositionNotSupported,
            else => {},
        };
        const before_source = Hash.of(self.doc.source());
        const before_revision = self.doc.revision;
        const media = try mediaEntries(own, self.doc.source(), self.policy, self.retained.files);
        var ledger = try validateLedger(own, media, self.retained.files);
        var selected: ?usize = null;
        for (media, 0..) |m, i| if (same(m.sound, request.sound)) {
            selected = i;
        };
        const index = selected orelse return error.UnknownMediaSound;
        const target = media[index];
        if (!target.sha256.eql(request.expected_media_sha256)) return error.StaleMediaSource;
        var parsed = try project.parse(self.allocator, self.doc.source());
        defer parsed.deinit();
        for (ledger.sources) |entry| if (entry.declaration == .user_declared) {
            const idx = parsed.sourceAST().lookup(.sounds, entry.sound) orelse return error.InvalidMediaLedger;
            var declared = false;
            for (parsed.sourceAST().sound_sources) |snd| if (snd.sound == idx) {
                declared = snd.import != null;
            };
            if (!declared) return error.InvalidMediaLedger;
        };
        // Validate the true old media too, before replacing any captured source.
        var original_compiled = try self.compile(failure);
        original_compiled.deinit();
        const sound_index = parsed.sourceAST().lookup(.sounds, target.sound) orelse return error.UnknownMediaSound;
        var declaration: producer.pipeline.compiler.SourceImportV1 = .{ .source_hash = request.input_sha256.bytes, .source_rate_hz = 48000, .source_layout = .mono, .source_channel_mask = 4, .loop = .{ .start = 0, .end = loop_frames } };
        for (parsed.sourceAST().sound_sources) |snd| if (snd.sound == sound_index) {
            if (snd.import) |old| {
                declaration = old;
                declaration.source_hash = request.input_sha256.bytes;
            }
        };
        var updated = try project.editSoundImports(self.allocator, &parsed, &.{.{ .id = target.sound, .source = target.path, .import = declaration }});
        defer updated.deinit();
        ledger.sources[index] = .{ .sound = target.sound, .path = target.path, .bytes = input.len, .sha256 = request.input_sha256, .declaration = .user_declared, .original_filename = request.original_filename, .license = request.license };
        const ledger_bytes = try json(own, ledger);
        var files: std.ArrayList(File) = .empty;
        for (self.retained.files) |file| {
            if (same(file.path, ledger_name)) continue;
            try files.append(own, .{ .path = file.path, .bytes = if (same(file.path, target.path)) input else file.bytes });
        }
        try files.append(own, .{ .path = ledger_name, .bytes = ledger_bytes });
        std.mem.sort(File, files.items, {}, fileLess);
        const old_retained = self.retained;
        const old_doc = self.doc;
        self.doc = try work.Document.fromSource(self.allocator, self.root, 1, .{ .source_bytes = max_source_bytes, .history_entries = max_history_actions, .history_bytes = 8 * 1024 * 1024 }, updated.canonicalSource());
        defer {
            self.doc.deinit();
            self.doc = old_doc;
            self.retained = old_retained;
        }
        self.retained = .{ .files = files.items, .directories = old_retained.directories };
        _ = try validateLedger(own, try mediaEntries(own, self.doc.source(), self.policy, self.retained.files), self.retained.files);
        // Single native publication from the replacement capture. No intermediate
        // checkpoint is ever published and no public WAV is overwritten.
        var receipt: CheckpointReceipt = undefined;
        if (destination) |dest| {
            receipt = try self.checkpoint(io, dest.parent, dest.name, fault, status, failure);
        } else {
            try self.checkOriginal(io);
            var candidate_compiled = try self.compile(failure);
            defer candidate_compiled.deinit();
            const journal_bytes = try json(own, Journal{ .origin_source_sha256 = Hash.of(self.doc.source()), .policy_sha256 = Hash.of(self.policy), .generations = &.{} });
            const authority_bytes = try encodeAuthority(own, self.doc.source(), self.policy, journal_bytes, self.doc.source(), 1, 0, self.retained);
            receipt = .{
                .history_reset = false,
                .project_published = false,
                .before_project_sha256 = Hash.of(self.saved),
                .before_policy_sha256 = Hash.of(self.policy),
                .before_provenance_sha256 = Hash.of(self.authority),
                .before_journal_sha256 = Hash.of(try fileAt(self.captured.files, journal_name)),
                .plan_sha256 = Hash.of(self.plan_bytes),
                .current_project_sha256 = before_source,
                .after_project_sha256 = Hash.of(self.doc.source()),
                .after_policy_sha256 = Hash.of(self.policy),
                .after_provenance_sha256 = Hash.of(authority_bytes),
                .after_journal_sha256 = Hash.of(journal_bytes),
                .saved_revision = self.saved_revision,
                .current_revision = before_revision,
                .source_generation = self.journal.generations.len,
                .source_history_actions = self.history_actions,
                .plan_actions = self.plan.actions.len,
            };
            try self.checkOriginal(io);
        }
        receipt.current_project_sha256 = before_source;
        receipt.current_revision = before_revision;
        var result: MediaReceipt = undefined;
        inline for (std.meta.fields(CheckpointReceipt)) |field| @field(result, field.name) = @field(receipt, field.name);
        result.schema = if (destination != null) "bugu.sme.media-update-result/v1" else "bugu.sme.media-update-check-result/v1";
        result.request_sha256 = Hash.of(request_bytes);
        result.sound = target.sound;
        result.media_path = target.path;
        result.before_media_sha256 = target.sha256;
        result.after_media_sha256 = request.input_sha256;
        result.media_bytes = input.len;
        result.ledger_sha256 = Hash.of(ledger_bytes);
        return result;
    }
    /// Replace only the existing resident WAV in an independent saved baseline.
    /// No ordinary media/checkpoint/edit admission is changed by this operation.
    pub fn stingerMediaReplace(self: *State, io: std.Io, request: []const u8, input: []const u8, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *publication.PublicationStatus, failure: *producer.Failure) !StingerMediaReceipt {
        return self.stingerMediaReplaceImpl(io, request, input, .{ .parent = parent, .name = name }, fault, status, failure);
    }
    pub fn stingerMediaCheck(self: *State, io: std.Io, request: []const u8, input: []const u8, failure: *producer.Failure) !StingerMediaReceipt {
        var status: publication.PublicationStatus = .{};
        return self.stingerMediaReplaceImpl(io, request, input, null, .none, &status, failure);
    }
    fn stingerMediaReplaceImpl(self: *State, io: std.Io, request_bytes: []const u8, input: []const u8, destination: ?MediaDestination, fault: Fault, status: *publication.PublicationStatus, failure: *producer.Failure) !StingerMediaReceipt {
        if (!stinger_media_replace_v1 or !constant_tempo_stinger_v1) return error.UnsupportedStingerMediaReplacement;
        if (self.initializing or self.attempted) return error.InvalidOperation;
        if (self.dirty() or self.plan.actions.len != 0) return error.StingerMediaRequiresCleanSavedProject;
        if (self.plan.route != null) return error.CheckpointRouteNotAllowed;
        if (request_bytes.len > 8192 or input.len > 96044) return error.ResourceLimitExceeded;
        const own = self.arena.allocator();
        const request = (try std.json.parseFromSlice(StingerMediaRequest, own, request_bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .ignore_unknown_fields = false })).value;
        if (!same(request.schema, "bugu.sme.constant-tempo-stinger-media-replace-request/v1")) return error.InvalidStingerMediaRequest;
        if (!request.acknowledge_history_reset) return error.HistoryResetAcknowledgmentRequired;
        if (request.expected_revision != self.saved_revision) return error.StaleRevision;
        if (!request.expected_project_sha256.eql(Hash.of(self.saved))) return error.StaleGraphSource;
        if (!request.expected_policy_sha256.eql(Hash.of(self.policy))) return error.StaleGraphPolicy;
        if (!request.expected_provenance_sha256.eql(Hash.of(self.authority))) return error.StaleGraphAuthority;
        if (request.input_bytes != input.len or !request.input_sha256.eql(Hash.of(input))) return error.ReplacementMediaMismatch;
        const policy = try wire.Policy.parseSupported(self.allocator, self.policy);
        if (policy.constant_bpm == null or policy.cue_exit_timing) return error.UnsupportedOverlayProfile;
        var parsed = try project.parse(self.allocator, self.saved);
        defer parsed.deinit();
        if (try sidechain_edit.parse(self.allocator, &parsed) != null) return error.UnsupportedOverlayProfile;
        const old = (try stinger_edit.parse(self.allocator, &parsed)) orelse return error.MissingOverlayMetadata;
        const old_definition = for (parsed.metadata()) |entry| {
            if (same(entry.id, stinger_edit.metadata_id)) break entry.value;
        } else return error.MissingOverlayMetadata;
        if (!request.expected_overlay_sha256.eql(Hash.of(old_definition))) return error.StaleOverlayDefinition;
        const old_audio = try fileAt(self.retained.files, old.path());
        if (!request.expected_audio_sha256.eql(Hash.of(old_audio))) return error.StaleMediaSource;
        if (same(old_audio, input)) return error.UnchangedOverlayAudio;
        // Derive frames from exact bounded bytes, then cross-check the declaration.
        if (input.len < 46 or (input.len - 44) % 2 != 0) return error.InvalidOverlayWave;
        const frames: u32 = @intCast((input.len - 44) / 2);
        if (frames != request.frames) return error.ReplacementFramesMismatch;
        var replacement = old;
        replacement.audio_sha256 = request.input_sha256.bytes;
        replacement.frames = frames;
        const pcm = try stinger_edit.overlay.decode(self.allocator, &replacement, input);
        self.allocator.free(pcm);
        // The resident WAV must own a unique retained path and filesystem inode.
        // A second scene reference or hardlink may never be silently retargeted.
        const media = try mediaEntries(own, self.saved, self.policy, self.retained.files);
        _ = try validateLedger(own, media, self.retained.files);
        for (media) |entry| if (same(entry.path, old.path())) return error.AliasedOverlayMedia;
        const target_stat = try self.root.statFile(io, old.path(), .{ .follow_symlinks = false });
        for (self.captured.files) |file| {
            if (same(file.path, old.path())) continue;
            if ((try self.root.statFile(io, file.path, .{ .follow_symlinks = false })).inode == target_stat.inode) return error.AliasedOverlayMedia;
        }
        if (destination) |dest| {
            try outside(io, self.root, dest.parent);
            if (dest.parent.statFile(io, dest.name, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
        }
        try self.checkOriginal(io);
        var old_compiled = try self.compile(failure);
        old_compiled.deinit();
        const updated = try stinger_edit.replacementCandidate(self.allocator, &parsed, request.input_sha256.bytes, frames, max_source_bytes);
        defer self.allocator.free(updated);
        var candidate_parsed = try project.parse(self.allocator, updated);
        defer candidate_parsed.deinit();
        const next_definition = for (candidate_parsed.metadata()) |entry| {
            if (same(entry.id, stinger_edit.metadata_id)) break entry.value;
        } else return error.MissingOverlayMetadata;
        const input_owned = try own.dupe(u8, input);
        const files = try own.dupe(File, self.retained.files);
        for (files) |*file| if (same(file.path, old.path())) {
            file.bytes = input_owned;
        };
        const before_revision = self.doc.revision;
        const old_retained = self.retained;
        const old_doc = self.doc;
        self.doc = try work.Document.fromSource(self.allocator, self.root, 1, .{ .source_bytes = max_source_bytes, .history_entries = max_history_actions, .history_bytes = 8 * 1024 * 1024 }, updated);
        defer {
            self.doc.deinit();
            self.doc = old_doc;
            self.retained = old_retained;
        }
        self.retained = .{ .files = files, .directories = old_retained.directories };
        try self.checkOriginal(io);
        var compiled = try self.compile(failure);
        defer compiled.deinit();
        if (compiled.publication_scope != .constant_tempo_stinger_inner) return error.UnsupportedOverlayProfile;
        _ = try validateLedger(own, try mediaEntries(own, updated, self.policy, files), files);
        const journal_bytes = try json(own, Journal{ .origin_source_sha256 = Hash.of(updated), .policy_sha256 = Hash.of(self.policy), .generations = &.{} });
        const authority_bytes = try encodeAuthority(own, updated, self.policy, journal_bytes, updated, 1, 0, self.retained);
        // Match the complete private-output reopen bound in check-only too.
        var total_bytes = updated.len * 2 + self.policy.len + journal_bytes.len + authority_bytes.len;
        for (files) |file| total_bytes += file.bytes.len;
        if (total_bytes > max_capture_bytes) return error.ResourceLimitExceeded;
        const before_journal = Hash.of(try fileAt(self.captured.files, journal_name));
        const media_path = try own.dupe(u8, old.path());
        if (destination) |dest| {
            self.attempted = true;
            var writer: CheckpointWriter = .{ .state = self, .parent = dest.parent, .journal = journal_bytes, .authority = authority_bytes, .fault = fault };
            try publication.publish(io, dest.parent, dest.name, .{ .context = &writer, .write = CheckpointWriter.write }, switch (fault) {
                .reserve => .reserve,
                .publish => .publish,
                else => .none,
            }, status);
        } else try self.checkOriginal(io);
        return .{
            .schema = if (destination != null) "bugu.sme.constant-tempo-stinger-media-replace-result/v1" else "bugu.sme.constant-tempo-stinger-media-replace-check-result/v1",
            .lineage = .{
                .history_reset = destination != null,
                .project_published = status.payload_published,
                .before_project_sha256 = Hash.of(self.saved),
                .before_policy_sha256 = Hash.of(self.policy),
                .before_provenance_sha256 = Hash.of(self.authority),
                .before_journal_sha256 = before_journal,
                .plan_sha256 = Hash.of(self.plan_bytes),
                .current_project_sha256 = Hash.of(self.saved),
                .after_project_sha256 = Hash.of(updated),
                .after_policy_sha256 = Hash.of(self.policy),
                .after_provenance_sha256 = Hash.of(authority_bytes),
                .after_journal_sha256 = Hash.of(journal_bytes),
                .saved_revision = self.saved_revision,
                .current_revision = before_revision,
                .source_generation = self.journal.generations.len,
                .source_history_actions = self.history_actions,
                .plan_actions = 0,
            },
            .request_sha256 = Hash.of(request_bytes),
            .media_path = media_path,
            .before_overlay_sha256 = Hash.of(old_definition),
            .after_overlay_sha256 = Hash.of(next_definition),
            .before_audio_sha256 = Hash.of(old_audio),
            .after_audio_sha256 = request.input_sha256,
            .before_frames = old.frames,
            .frames = frames,
            .input_bytes = input.len,
        };
    }
    fn checkBundleOperation(self: *State) !void {
        var parsed = try project.parse(self.allocator, self.doc.source());
        defer parsed.deinit();
        // Source-only preservation never authorizes dropping a declared mixer
        // composition while publishing an ordinary fixed-V3 render bundle.
        for (parsed.metadata()) |entry| if (same(entry.id, "bugu.fixed-sidechain.v1")) return error.SidechainRequiresExplicitBundle;
        if (try stinger_edit.parse(self.allocator, &parsed) != null) return error.OverlayRequiresExplicitBundle;
        if (self.initializing or self.attempted) return error.InvalidOperation;
    }
    pub fn publishBundle(self: *State, io: std.Io, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *publication.PublicationStatus, failure: *producer.Failure) !producer.Summary {
        try self.checkBundleOperation();
        try outside(io, self.root, parent);
        try self.checkOriginal(io);
        var bundle = try self.compile(failure);
        defer bundle.deinit();
        self.attempted = true;
        var writer: BundleWriter = .{ .state = self, .parent = parent, .bundle = &bundle, .fault = fault };
        try publication.publish(io, parent, name, .{ .context = &writer, .write = BundleWriter.write }, switch (fault) {
            .reserve => .reserve,
            .publish => .publish,
            else => .none,
        }, status);
        return bundle.summary();
    }
    /// Ordinary Windows Build uses exactly the same compiler and source
    /// constraints as POSIX, but publishes via the private held-tree writer.
    /// A compiled snapshot does not authorize publication if its inputs changed.
    pub fn publishBundleWindows(self: *State, io: std.Io, source_chain: *const windows_writer.Chain, destination_chain: *const windows_writer.Chain, name: []const u8, fault: windows_writer.Fault, outcome: *windows_writer.Outcome, failure: *producer.Failure) !producer.Summary {
        if (comptime @import("builtin").os.tag != .windows or authored_scene_author_v1 or constant_tempo_stinger_v1 or constant_tempo_stinger_sidechain_v1) return error.UnsupportedWindowsPublication;
        outcome.* = .{};
        try self.checkBundleOperation();
        try windows_writer.Chain.requireDisjoint(source_chain, destination_chain, self.root);
        try project.validateComponent(name);
        const native = windows_writer.c;
        const policy = native.bugu_writer_policy_new() orelse return error.PrivatePolicyInitFailed;
        defer native.bugu_writer_policy_free(policy);
        var parent_id: native.BuguPrivateIdentity = undefined;
        if (native.bugu_private_inspect(policy, destination_chain.handle(), 1, &parent_id) == 0) return error.UnsupportedWindowsPublication;
        var guard = try WindowsInputGuard.acquire(self, io, source_chain, destination_chain);
        defer guard.deinit();
        var bundle = try self.compile(failure);
        defer bundle.deinit();
        if (bundle.publication_scope != .ordinary) return error.UnsupportedWindowsPublication;
        try guard.before(io);
        self.attempted = true;
        const inputs = bundle.inputs();
        const values = [_][]const u8{ inputs.bank, inputs.policy, inputs.script, inputs.provenance, inputs.manifest };
        var files: [producer.shared.filenames.len]windows_writer.File = undefined;
        for (producer.shared.filenames, values, &files) |path, bytes, *slot| slot.* = .{ .path = path, .bytes = bytes };
        var check: WindowsBundleValidator = .{ .guard = &guard, .files = &files };
        outcome.* = windows_writer.publishValidated(self.allocator, io, policy, destination_chain.handle(), name, .{ .directories = &.{}, .files = &files }, fault, .{ .context = &check, .check = WindowsBundleValidator.check });
        switch (outcome.state) {
            .rejected => return error.WindowsPublicationRejected,
            .unknown => return error.WindowsPublicationUnknown,
            .published => {},
        }
        return bundle.summary();
    }
};
const MemoryResolver = struct {
    files: []const File,
    fn read(raw: *anyopaque, a: std.mem.Allocator, snd: producer.pipeline.compiler.SoundSource, cap: usize) producer.pipeline.media.Error![]u8 {
        const self: *MemoryResolver = @ptrCast(@alignCast(raw));
        for (self.files) |file| if (same(file.path, snd.path)) {
            if (file.bytes.len > cap) return error.ResourceLimitExceeded;
            return a.dupe(u8, file.bytes);
        };
        return error.SourceReadFailed;
    }
};
fn compositionInputs(a: std.mem.Allocator, parsed: *const project.Project, policy: []const u8, files: []const File) !producer.pipeline.fixed_sidechain.Inputs {
    const validator = producer.pipeline.fixed_sidechain;
    const overlay_bytes = try validator.declaration(parsed, validator.overlay_metadata_id);
    const resident = try validator.overlay.parse(a, overlay_bytes);
    return .{
        .project_source = parsed.originalSource(),
        .policy = policy,
        .sidechain_definition = try validator.declaration(parsed, validator.sidechain.metadata_id),
        .overlay_definition = overlay_bytes,
        .overlay_wav = try fileAt(files, resident.path()),
    };
}
fn validateRetainedComposition(a: std.mem.Allocator, bytes: []const u8, policy: []const u8, files: []const File) !void {
    if (authored_scene_author_v1) {
        const input = try authoredInputs(a, bytes, policy, files);
        defer freeAuthoredInputs(a, input);
        var checked = try authored_validation.validate(a, input);
        defer checked.deinit();
        return;
    }
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    if (try sidechain_edit.parse(a, &parsed) == null) {
        if (constant_tempo_stinger_sidechain_v1) return error.MissingSidechainMetadata;
        return;
    }
    if (constant_tempo_stinger_sidechain_v1) {
        const input = try compositionInputs(a, &parsed, policy, files);
        var checked = try producer.pipeline.constant_tempo_sidechain.validate(a, .{ .project_source = input.project_source, .policy = input.policy, .sidechain_definition = input.sidechain_definition, .overlay_definition = input.overlay_definition, .overlay_wav = input.overlay_wav });
        checked.deinit();
        return;
    }
    var checked = try producer.pipeline.fixed_sidechain.validate(a, try compositionInputs(a, &parsed, policy, files));
    checked.deinit();
}
pub fn open(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir) !State {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const own = arena.allocator();
    const input = try capture(own, io, root);
    const policy = try fileAt(input.files, policy_name);
    if (constant_tempo_stinger_v1 and (try wire.Policy.parseSupported(a, policy)).constant_bpm == null) return error.UnsupportedOverlayProfile;
    if (authored_scene_author_v1) {
        _ = try authored_validation.Policy.parse(a, policy);
    } else _ = try wire.Policy.parseSupported(a, policy);
    const saved = try fileAt(input.files, project.manifest_name);
    const origin = try fileAt(input.files, origin_name);
    const journal_bytes = try fileAt(input.files, journal_name);
    const authority = try fileAt(input.files, authority_name);
    const inventory = try retained(own, input);
    if (!hasDirectory(input.directories, history_directory) or input.files.len != inventory.files.len + 5 or input.directories.len != inventory.directories.len + 1) return error.InvalidProjectInventory;
    const parsed = try std.json.parseFromSlice(Journal, own, journal_bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .ignore_unknown_fields = false });
    const journal = parsed.value;
    const canonical_journal = try json(own, journal);
    if (!same(canonical_journal, journal_bytes)) return error.NonCanonicalProjectHistory;
    var replay = try replaySaved(a, root, origin, policy, journal, inventory);
    errdefer replay.doc.deinit();
    defer a.free(replay.authority);
    if (!same(replay.doc.source(), saved)) return error.HistorySourceMismatch;
    if (!same(replay.authority, authority)) return error.ProjectAuthorityMismatch;
    // Reopen validates retained composition inputs after exact journal replay;
    // it does not restore a runtime artifact or claim audible qualification.
    try validateRetainedComposition(a, saved, policy, inventory.files);
    var result: State = .{ .arena = arena, .allocator = a, .root = root, .captured = input, .retained = inventory, .origin = origin, .policy = policy, .saved = saved, .authority = authority, .journal = journal, .doc = replay.doc, .saved_revision = replay.doc.revision, .history_actions = replay.actions, .plan = undefined, .plan_bytes = undefined };
    result.plan = result.emptyPlan();
    result.plan_bytes = try json(own, result.plan);
    try result.checkOriginal(io);
    result.arena = arena;
    return result;
}
/// Explicit import-to-fresh initialization. Existing V3 authority cannot be
/// reset, and a missing/legacy marker is never inferred to be V3 permission.
pub fn initialize(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, policy_path: []const u8) !State {
    if (constant_tempo_stinger_sidechain_v1) return error.UnsupportedConstantTempoSidechainOperation;
    if (!producer.shared.validatePath(policy_path)) return error.InvalidProjectPath;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const own = arena.allocator();
    const input = try capture(own, io, root);
    if (hasFile(input.files, policy_name) or hasFile(input.files, authority_name) or hasDirectory(input.directories, history_directory)) return error.ProjectAlreadyInitialized;
    const original = try fileAt(input.files, project.manifest_name);
    const policy = try fileAt(input.files, policy_path);
    if (constant_tempo_stinger_v1 and (try wire.Policy.parseSupported(a, policy)).constant_bpm == null) return error.UnsupportedOverlayProfile;
    if (authored_scene_author_v1) {
        _ = try authored_validation.Policy.parse(a, policy);
    } else _ = try wire.Policy.parseSupported(a, policy);
    const inventory = try retained(own, input);
    if (inventory.files.len > max_files - 5 or inventory.directories.len > max_directories - 1) return error.ResourceLimitExceeded;
    const journal: Journal = .{ .origin_source_sha256 = Hash.of(original), .policy_sha256 = Hash.of(policy), .generations = &.{} };
    const journal_bytes = try json(own, journal);
    const authority = try encodeAuthority(own, original, policy, journal_bytes, original, 1, 0, inventory);
    var doc = try work.Document.fromSource(a, root, 1, .{ .source_bytes = max_source_bytes, .history_entries = max_history_actions, .history_bytes = 8 * 1024 * 1024 }, original);
    errdefer doc.deinit();
    var result: State = .{ .arena = arena, .allocator = a, .root = root, .captured = input, .retained = inventory, .origin = original, .policy = policy, .saved = original, .authority = authority, .journal = journal, .doc = doc, .saved_revision = 1, .history_actions = 0, .plan = undefined, .plan_bytes = undefined, .initializing = true };
    result.plan = result.emptyPlan();
    result.plan_bytes = try json(own, result.plan);
    try result.checkOriginal(io);
    result.arena = arena;
    return result;
}
fn makeDirectory(io: std.Io, root: std.Io.Dir, path: []const u8) !void {
    if (!producer.shared.validatePath(path)) return error.InvalidProjectPath;
    var current = root;
    var owned = false;
    defer if (owned) current.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        current.createDir(io, part, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
        const child = try current.openDir(io, part, .{ .follow_symlinks = false });
        if (owned) current.close(io);
        current = child;
        owned = true;
    }
}
fn writeFile(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, path: []const u8, bytes: []const u8, fault: Fault) !void {
    if (!producer.shared.validatePath(path)) return error.InvalidProjectPath;
    var current = root;
    var owned = false;
    defer if (owned) current.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    var leaf = parts.next().?;
    while (parts.next()) |next| {
        current.createDir(io, leaf, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
        const child = try current.openDir(io, leaf, .{ .follow_symlinks = false });
        if (owned) current.close(io);
        current = child;
        owned = true;
        leaf = next;
    }
    const file = try current.createFile(io, leaf, .{ .exclusive = true });
    defer file.close(io);
    if (fault == .file_write) return error.InjectedGraphProjectFailure;
    try file.writeStreamingAll(io, bytes);
    if (fault == .file_sync) return error.InjectedGraphProjectFailure;
    try file.sync(io);
    const reread = try producer.readFile(a, io, root, path, bytes.len);
    defer a.free(reread);
    if (!same(reread, bytes)) return error.OutputReadbackMismatch;
}
const ProjectWriter = struct {
    state: *State,
    parent: std.Io.Dir,
    journal: []const u8,
    authority: []const u8,
    fault: Fault,
    const paths = [_][]const u8{ project.manifest_name, policy_name, origin_name, journal_name, authority_name };
    fn values(self: *const ProjectWriter) [paths.len][]const u8 {
        const s = self.state;
        return .{ s.doc.source(), s.policy, s.origin, self.journal, self.authority };
    }
    fn validateReplay(self: *ProjectWriter, io: std.Io, root: std.Io.Dir) !void {
        const s = self.state;
        var reread = try open(s.allocator, io, root);
        defer reread.deinit();
        if (!same(reread.doc.source(), s.doc.source()) or reread.doc.revision != s.doc.revision or reread.doc.canUndo() != s.doc.canUndo() or reread.doc.canRedo() != s.doc.canRedo() or reread.dirty()) return error.OutputReplayMismatch;
    }
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *ProjectWriter = @ptrCast(@alignCast(raw));
        const s = self.state;
        try outside(io, s.root, self.parent);
        try s.checkOriginal(io);
        for (s.retained.directories) |dir| try makeDirectory(io, root, dir);
        try makeDirectory(io, root, history_directory);
        for (s.retained.files) |file| try writeFile(s.allocator, io, root, file.path, file.bytes, self.fault);
        for (paths, self.values()) |path, bytes| try writeFile(s.allocator, io, root, path, bytes, self.fault);
        // Independent reread/reparse/replay of the actual private payload.
        try self.validateReplay(io, root);
        try outside(io, s.root, self.parent);
        try s.checkOriginal(io);
    }
};
// Shared by the actual project and bundle publication validation callbacks.
const WindowsInputGuard = struct {
    state: *State,
    source_chain: *const windows_writer.Chain,
    destination_chain: *const windows_writer.Chain,
    source_ids: []windows_writer.c.BuguPrivateIdentity,
    plan_id: ?windows_writer.c.BuguPrivateIdentity,
    fn acquire(state: *State, io: std.Io, source_chain: *const windows_writer.Chain, destination_chain: *const windows_writer.Chain) !WindowsInputGuard {
        try state.checkOriginal(io);
        const ids = try state.allocator.alloc(windows_writer.c.BuguPrivateIdentity, state.captured.directories.len + state.captured.files.len);
        errdefer state.allocator.free(ids);
        for (state.captured.directories, ids[0..state.captured.directories.len]) |path, *id| id.* = try windows_writer.ordinaryEntryId(state.root, path, true);
        for (state.captured.files, ids[state.captured.directories.len..]) |file, *id| id.* = try windows_writer.ordinaryEntryId(state.root, file.path, false);
        const plan_id = if (state.plan_guard) |plan| try windows_writer.ordinaryEntryId(plan.root, plan.path, false) else null;
        return .{ .state = state, .source_chain = source_chain, .destination_chain = destination_chain, .source_ids = ids, .plan_id = plan_id };
    }
    fn deinit(self: *WindowsInputGuard) void {
        self.state.allocator.free(self.source_ids);
    }
    fn checkIdentities(self: *const WindowsInputGuard) !void {
        const s = self.state;
        const native = windows_writer.c;
        for (s.captured.directories, self.source_ids[0..s.captured.directories.len]) |path, *expected| {
            const actual = try windows_writer.ordinaryEntryId(s.root, path, true);
            if (native.bugu_private_same_id(&actual, expected) == 0) return error.ProtectedInputChanged;
        }
        for (s.captured.files, self.source_ids[s.captured.directories.len..]) |file, *expected| {
            const actual = try windows_writer.ordinaryEntryId(s.root, file.path, false);
            if (native.bugu_private_same_id(&actual, expected) == 0) return error.ProtectedInputChanged;
        }
        if (self.plan_id) |expected| {
            const guard = s.plan_guard orelse return error.ProtectedPlanChanged;
            const actual = try windows_writer.ordinaryEntryId(guard.root, guard.path, false);
            if (native.bugu_private_same_id(&actual, &expected) == 0) return error.ProtectedPlanChanged;
        }
    }
    fn before(self: *const WindowsInputGuard, io: std.Io) !void {
        try windows_writer.Chain.requireDisjoint(self.source_chain, self.destination_chain, self.state.root);
        try self.checkIdentities();
        try self.state.checkOriginal(io);
    }
    fn after(self: *const WindowsInputGuard, io: std.Io) !void {
        try self.state.checkOriginal(io);
        try self.checkIdentities();
        try windows_writer.Chain.requireDisjoint(self.source_chain, self.destination_chain, self.state.root);
    }
};
const WindowsProjectValidator = struct {
    writer: *ProjectWriter,
    guard: *const WindowsInputGuard,
    fn check(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *WindowsProjectValidator = @ptrCast(@alignCast(raw));
        try self.guard.before(io);
        try self.writer.validateReplay(io, root);
        try self.guard.after(io);
    }
};
const WindowsBundleValidator = struct {
    guard: *const WindowsInputGuard,
    files: []const windows_writer.File,
    fn check(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *WindowsBundleValidator = @ptrCast(@alignCast(raw));
        const a = self.guard.state.allocator;
        try self.guard.before(io);
        try producer.validateInventory(io, root);
        // Reparse the independently reread actual payload, not the prepared
        // bytes or a success reported by the compiler. Each read is bounded
        // by the verified prepared payload length, the writer also verifies
        // acquired identities, owner/DACL and exact bytes before/after rename.
        var actual: [producer.shared.filenames.len][]u8 = undefined;
        var count: usize = 0;
        defer for (actual[0..count]) |bytes| a.free(bytes);
        for (self.files, &actual) |file, *slot| {
            slot.* = try producer.readFile(a, io, root, file.path, file.bytes.len);
            count += 1;
            if (!same(slot.*, file.bytes)) return error.OutputBundleMismatch;
        }
        _ = try producer.shared.inspectVerified(a, .{ .bank = actual[0], .policy = actual[1], .script = actual[2], .provenance = actual[3], .manifest = actual[4] }, null);
        try self.guard.after(io);
    }
};
const CheckpointWriter = struct {
    state: *State,
    parent: std.Io.Dir,
    journal: []const u8,
    authority: []const u8,
    fault: Fault,
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *CheckpointWriter = @ptrCast(@alignCast(raw));
        const s = self.state;
        try outside(io, s.root, self.parent);
        try s.checkOriginal(io);
        for (s.retained.directories) |dir| try makeDirectory(io, root, dir);
        try makeDirectory(io, root, history_directory);
        for (s.retained.files) |file| try writeFile(s.allocator, io, root, file.path, file.bytes, self.fault);
        const paths = [_][]const u8{ project.manifest_name, policy_name, origin_name, journal_name, authority_name };
        const values = [_][]const u8{ s.doc.source(), s.policy, s.doc.source(), self.journal, self.authority };
        for (paths, values) |path, bytes| try writeFile(s.allocator, io, root, path, bytes, self.fault);
        // Genuine full reopen of the private output, with exact reset semantics.
        var reread = try open(s.allocator, io, root);
        defer reread.deinit();
        if (!same(reread.doc.source(), s.doc.source()) or !same(reread.origin, s.doc.source()) or reread.doc.revision != 1 or reread.doc.canUndo() or reread.doc.canRedo() or reread.dirty() or reread.journal.generations.len != 0 or reread.history_actions != 0) return error.OutputReplayMismatch;
        try outside(io, s.root, self.parent);
        try s.checkOriginal(io);
    }
};
const BundleWriter = struct {
    state: *State,
    parent: std.Io.Dir,
    bundle: *const producer.Bundle,
    fault: Fault,
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *BundleWriter = @ptrCast(@alignCast(raw));
        try outside(io, self.state.root, self.parent);
        try self.state.checkOriginal(io);
        const inputs = self.bundle.inputs();
        const values = [_][]const u8{ inputs.bank, inputs.policy, inputs.script, inputs.provenance, inputs.manifest };
        for (producer.shared.filenames, values) |name, bytes| try writeFile(self.state.allocator, io, root, name, bytes, self.fault);
        try producer.validateInventory(io, root);
        try outside(io, self.state.root, self.parent);
        try self.state.checkOriginal(io);
    }
};
/// Fresh outputs must be outside the source capability, including aliases.
pub fn outside(io: std.Io, input: std.Io.Dir, parent: std.Io.Dir) !void {
    var sb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const sp = sb[0..try input.realPath(io, &sb)];
    const pp = pb[0..try parent.realPath(io, &pb)];
    if (same(sp, pp) or (pp.len > sp.len and std.mem.startsWith(u8, pp, sp) and pp[sp.len] == '/')) return error.OutputInsideProject;
    const stat = try input.stat(io);
    var current = try parent.openDir(io, ".", .{ .follow_symlinks = false });
    defer current.close(io);
    for (0..256) |_| {
        if ((try current.stat(io)).inode == stat.inode) return error.OutputInsideProject;
        var buf: [4096]u8 = undefined;
        if (same(buf[0..try current.realPath(io, &buf)], "/")) return;
        const next = try current.openDir(io, "..", .{ .follow_symlinks = false });
        current.close(io);
        current = next;
    }
    return error.OutputParentDepthExceeded;
}
pub fn openAbsoluteDirectory(io: std.Io, path: []const u8) !std.Io.Dir {
    if (path.len == 0 or path.len > 4096 or path[0] != '/') return error.AbsolutePathRequired;
    var current = try std.Io.Dir.cwd().openDir(io, "/", .{ .follow_symlinks = false });
    errdefer current.close(io);
    if (same(path, "/")) return current;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        try project.validateComponent(part);
        const child = try current.openDir(io, part, .{ .follow_symlinks = false });
        current.close(io);
        current = child;
    }
    return current;
}
const SidechainView = struct { definition: []const u8, source_only: bool = true, runtime_qualified: bool = false, requires_explicit_sidechain_bundle: bool = true };
const OverlayView = struct { definition: []const u8, runtime_qualified: bool = false, requires_explicit_overlay_bundle: bool = true };
const LayerSoundSwapView = struct { schema: []const u8 = "bugu.sme.layer-sound-swap/v1", different_states: bool = true };
const InitialStateEditView = struct { schema: []const u8 = initial_state_edit.schema_version };
const LayerGainEditView = struct { schema: []const u8 = "bugu.sme.layer-gain-edit/v1", min_db: i8 = -60, max_db: i8 = 0, step_db: u8 = 1 };
const LayerMembershipEditView = struct { schema: []const u8 = "bugu.sme.layer-membership-edit/v1", min_tracks: u8 = 1, max_tracks: u8 = 4, max_total_tracks: u8 = 16, available_sound_ids: []const []const u8 };
const Layer = struct { id: []const u8, name: []const u8, sound_id: []const u8, sound_name: []const u8, path: []const u8, gain_db: f32 };
const CueView = struct { state: []const u8, segment: []const u8, cue: []const u8, tick: u64, frame: u64 };
const ConstantTempoCheckpointView = struct { schema: []const u8 = "bugu.sme.constant-tempo-checkpoint/v1" };
const ConstantTempoMediaUpdateView = struct { schema: []const u8 = "bugu.sme.constant-tempo-media-update/v1" };
const ConstantTempoStingerArrangementView = struct { schema: []const u8 = "bugu.sme.constant-tempo-stinger-arrangement/v1" };
const ConstantTempoStingerEditView = struct { schema: []const u8 = "bugu.sme.constant-tempo-stinger-edit/v1" };
const ConstantTempoEditView = struct { schema: []const u8 = "bugu.sme.constant-tempo-edit/v1" };
const CueTimingView = struct { schema: []const u8 = "bugu.sme.exit-cue-timing/v1", sample_rate: u32 = 48000, ppq: u32 = 960, bpm: u32 = 120, frames_per_tick: u32 = 25, min_tick: u64 = 2880, max_tick: u64 = 4608, states: []const CueView };
const Node = struct { id: []const u8, name: []const u8, segment_id: []const u8, layers: []const Layer };
const Edge = struct { id: []const u8, from: []const u8, to: []const u8 };
pub fn writeSnapshot(s: *const State, output: *std.Io.Writer) !void {
    if (authored_scene_author_v1) return @import("sme-author-authored-timing-snapshot-v1").write(s, output);
    var parsed = try project.parse(s.allocator, s.doc.source());
    defer parsed.deinit();
    var layout = try layout_edit.parse(s.allocator, &parsed);
    defer layout.deinit();
    var layout_storage: [8]layout_edit.Position = undefined;
    const author_layout: layout_edit.Layout = .{ .schema = layout_edit.schema, .positions = try layout_edit.current(&parsed, layout.value, &layout_storage) };
    const overlay_definition = for (parsed.metadata()) |entry| {
        if (same(entry.id, stinger_edit.metadata_id)) break @as(?OverlayView, .{ .definition = entry.value });
    } else null;
    const sidechain_definition = for (parsed.metadata()) |entry| {
        if (same(entry.id, sidechain_edit.metadata_id)) break @as(?SidechainView, .{ .definition = entry.value });
    } else null;
    const ast = parsed.sourceAST();
    const artifact = try s.artifact();
    const projection = artifact.projection;
    const route = try selectedRoute(s.allocator, s.doc.source(), s.policy, s.plan.route);
    const selected_policy = try wire.Policy.parseSupported(s.allocator, s.policy);
    var cues: [8]CueView = undefined;
    var states: [8]Node = undefined;
    var layer_storage: [8][4]Layer = undefined;
    var edges: [8]Edge = undefined;
    var route_states: [9][]const u8 = undefined;
    var route_edges: [8][]const u8 = undefined;
    for (projection.states[0..projection.state_count], 0..) |state, i| {
        const id = try author(ast, .states, state.state_index);
        cues[i] = .{ .state = id, .segment = try author(ast, .segments, state.segment_index), .cue = try author(ast, .cues, state.exit_cue_index), .tick = ast.tables.cues[state.exit_cue_index].tick, .frame = state.exit_frame };
        states[i] = .{ .id = id, .name = id, .segment_id = try author(ast, .segments, state.segment_index), .layers = layer_storage[i][0..state.layer_range.count] };
        for (state.layer_range.first..state.layer_range.first + state.layer_range.count, 0..) |index, j| {
            const layer = ast.tables.layers[index];
            const lid = try author(ast, .layers, index);
            const sound_id = try author(ast, .sounds, layer.sound);
            const path = for (ast.sound_sources) |snd| {
                if (snd.sound == layer.sound) break snd.path;
            } else return error.MissingSoundSource;
            layer_storage[i][j] = .{ .id = lid, .name = lid, .sound_id = sound_id, .sound_name = sound_id, .path = path, .gain_db = layer.gain_db };
        }
    }
    for (projection.edges[0..projection.edge_count], 0..) |edge, i| {
        const rule = ast.tables.transitions[edge.transition_index];
        edges[i] = .{ .id = try author(ast, .transitions, edge.transition_index), .from = try author(ast, .states, rule.from), .to = try author(ast, .states, rule.to) };
    }
    for (route.states(), 0..) |id, i| {
        route_states[i] = for (projection.states[0..projection.state_count]) |state| {
            if (state.state_id == id) break try author(ast, .states, state.state_index);
        } else return error.UnknownRouteStateId;
    }
    for (route.edges(), 0..) |id, i| {
        route_edges[i] = for (projection.edges[0..projection.edge_count]) |edge| {
            if (edge.id == id) break try author(ast, .transitions, edge.transition_index);
        } else return error.UnknownRouteEdgeId;
    }
    var available_sounds: [16][]const u8 = undefined;
    var available_count: usize = 0;
    for (ast.tables.sounds, 0..) |_, i| {
        const used = for (ast.tables.layers) |layer| {
            if (layer.sound == i) break true;
        } else false;
        if (!used) {
            available_sounds[available_count] = try author(ast, .sounds, i);
            available_count += 1;
        }
    }
    try std.json.Stringify.value(.{
        .schema = "bugu.sme.web-draft/v3",
        .base_project_sha256 = Hash.of(s.saved),
        .draft_sha256 = Hash.of(s.doc.source()),
        .policy_sha256 = Hash.of(s.policy),
        .authority_sha256 = Hash.of(s.authority),
        .plan_sha256 = Hash.of(s.plan_bytes),
        .document_revision = s.doc.revision,
        .saved_revision = s.saved_revision,
        .dirty = s.dirty(),
        .source_dirty = s.sourceDirty(),
        .history_dirty = s.historyDirty(),
        .can_undo = s.doc.canUndo(),
        .can_redo = s.doc.canRedo(),
        .published = false,
        .validation_status = "not_run",
        .generation = s.journal.generations.len,
        .states = states[0..projection.state_count],
        .author_layout = author_layout,
        .constant_tempo_stinger_sidechain_edit = @as(?struct { schema: []const u8 = "bugu.sme.constant-tempo-stinger-sidechain-edit/v1" }, if (constant_tempo_stinger_sidechain_v1) .{} else null),
        .constant_tempo_stinger_arrangement = @as(?ConstantTempoStingerArrangementView, if (constant_tempo_stinger_v1 and !constant_tempo_stinger_sidechain_v1 and selected_policy.constant_bpm != null) .{} else null),
        .constant_tempo_stinger_edit = @as(?ConstantTempoStingerEditView, if (constant_tempo_stinger_v1 and !constant_tempo_stinger_sidechain_v1 and selected_policy.constant_bpm != null) .{} else null),
        .constant_tempo_media_update = @as(?ConstantTempoMediaUpdateView, if (!constant_tempo_stinger_v1 and selected_policy.constant_bpm != null) .{} else null),
        .constant_tempo_checkpoint = @as(?ConstantTempoCheckpointView, if (!constant_tempo_stinger_v1 and selected_policy.constant_bpm != null) .{} else null),
        .constant_tempo_edit = @as(?ConstantTempoEditView, if (!constant_tempo_stinger_v1 and selected_policy.constant_bpm != null) .{} else null),
        .fixed_meter = @as(?wire.constant_tempo.FixedMeterFacts, if (selected_policy.fixed_meter_6_8) wire.constant_tempo.fixedMeterFacts() else null),
        .fixed_meter_edit = @as(?struct { schema: []const u8 = "bugu.sme.fixed-meter-edit/v1" }, if (selected_policy.fixed_meter_6_8) .{} else null),
        .constant_tempo = if (selected_policy.constant_bpm) |bpm| @as(?wire.constant_tempo.Facts, try wire.constant_tempo.facts(bpm)) else null,
        .layer_membership_edit = @as(?LayerMembershipEditView, if (structure_edit.membershipSupportedForRole(&parsed, constant_tempo_stinger_v1 and selected_policy.constant_bpm != null)) .{ .available_sound_ids = available_sounds[0..available_count] } else null),
        .layer_sound_swap = @as(?LayerSoundSwapView, if (layer_sound_swap.supportedForRole(&parsed, constant_tempo_stinger_v1 and selected_policy.constant_bpm != null)) .{} else null),
        .initial_state_edit = @as(?InitialStateEditView, if (initial_state_edit.supportedForRole(&parsed, constant_tempo_stinger_v1 and selected_policy.constant_bpm != null)) .{} else null),
        .layer_gain_edit = @as(?LayerGainEditView, if (!constant_tempo_stinger_sidechain_v1 and layer_gain_edit.supported(&parsed)) .{} else null),
        .stinger_overlay = overlay_definition,
        .fixed_sidechain = sidechain_definition,
        .cue_timing = if (selected_policy.cue_exit_timing) @as(?CueTimingView, .{ .states = cues[0..projection.state_count] }) else null,
        .edges = edges[0..projection.edge_count],
        .initial_state = try author(ast, .states, ast.metadata.initial_state),
        .route = .{ .state_ids = route_states[0..route.state_count], .edge_ids = route_edges[0..route.edge_count] },
        .script_sha256 = Hash.of(artifact.artifact.script.bytes()),
        .provenance_sha256 = Hash.of(artifact.artifact.provenance.bytes()),
        .route_binding_sha256 = Hash{ .bytes = try wire.routeBindingHash(wire.exactBytesHash(s.doc.source()), wire.exactBytesHash(s.policy), &route) },
    }, .{ .emit_null_optional_fields = false }, output);
    try output.writeByte('\n');
}

// Explicit authored role helpers. None of these selects a role from a marker.
fn timingId(value: std.json.Value) !void {
    if (value != .string or value.string.len == 0 or value.string.len > 255 or !std.ascii.isAlphabetic(value.string[0])) return error.InvalidAuthorId;
    for (value.string) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidAuthorId;
}
fn parseTimingPayload(value: std.json.Value) !void {
    try timingId(value.object.get("tempo_id").?);
    _ = try integer(value.object.get("loop_end_tick").?);
    inline for (.{ "regions", "exit_cues", "transitions" }) |name| {
        const rows = value.object.get(name).?;
        if (rows != .array or rows.array.items.len == 0 or rows.array.items.len > 8) return error.ResourceLimitExceeded;
        for (rows.array.items) |row| {
            if (comptime same(name, "regions")) {
                try fields(row, &.{ "id", "start_tick", "end_tick", "milli_bpm" }, &.{});
                _ = try integer(row.object.get("start_tick").?);
                _ = try integer(row.object.get("end_tick").?);
                const bpm = try integer(row.object.get("milli_bpm").?);
                if (bpm < 1000 or bpm > 1000000) return error.InvalidAuthoredTimingEdit;
            } else if (comptime same(name, "exit_cues")) {
                try fields(row, &.{ "id", "tick" }, &.{});
                _ = try integer(row.object.get("tick").?);
            } else {
                try fields(row, &.{ "id", "fade_ticks" }, &.{});
                _ = try integer(row.object.get("fade_ticks").?);
            }
            try timingId(row.object.get("id").?);
        }
    }
}
fn applyAuthoredAction(a: std.mem.Allocator, doc: *work.Document, policy: []const u8, action: Action) !bool {
    _ = try authored_validation.Policy.parse(a, policy);
    switch (action.operation) {
        .set_authored_timing, .set_node_position, .undo, .redo => {},
        else => return error.UnsupportedAuthoredTimingOperation,
    }
    if (action.expected_revision != doc.revision) return error.StaleRevision;
    if (!action.expected_source_sha256.eql(Hash.of(doc.source()))) return error.StaleGraphSource;
    try checkActionPayload(action);
    const request: timing_edit.Request = .{ .expected_source_sha256 = action.expected_source_sha256.bytes, .expected_policy_sha256 = wire.exactBytesHash(policy) };
    return switch (action.operation) {
        .set_authored_timing => timing_edit.apply(a, doc, action.expected_revision, policy, request, action.set_authored_timing.?, max_source_bytes),
        .set_node_position => blk: {
            var parsed = try project.parse(a, doc.source());
            defer parsed.deinit();
            const text = try layout_edit.candidateAuthored(a, &parsed, policy, request, action.set_node_position.?, max_source_bytes);
            defer a.free(text);
            break :blk try doc.replace(action.expected_revision, text);
        },
        .undo => doc.undo(action.expected_revision),
        .redo => doc.redo(action.expected_revision),
        else => unreachable,
    };
}
fn authoredInputs(a: std.mem.Allocator, text: []const u8, policy: []const u8, files: []const File) !authored_validation.Inputs {
    var parsed = try project.parse(a, text);
    defer parsed.deinit();
    try timing_edit.validateEditorSource(&parsed);
    var result: authored_validation.Inputs = .{ .project_source = text, .policy = policy };
    errdefer freeAuthoredInputs(a, result);
    for (parsed.metadata()) |entry| {
        if (same(entry.id, stinger_edit.metadata_id)) {
            result.overlay_definition = try a.dupe(u8, entry.value);
            const definition = try stinger_edit.overlay.parse(a, entry.value);
            result.overlay_wav = try fileAt(files, definition.path());
        } else if (same(entry.id, sidechain_edit.metadata_id)) result.sidechain_definition = try a.dupe(u8, entry.value);
    }
    return result;
}
fn freeAuthoredInputs(a: std.mem.Allocator, input: authored_validation.Inputs) void {
    if (input.overlay_definition) |bytes| a.free(bytes);
    if (input.sidechain_definition) |bytes| a.free(bytes);
}
fn compileAuthored(state: *const State, failure: *producer.Failure) !producer.pipeline.Product {
    // Match the existing producer wrapper: reset stale outer diagnostics once,
    // then let the real compiler own its nested stage and identity evidence.
    failure.* = .{ .stage = .route };
    if (state.plan.route != null) return error.CheckpointRouteNotAllowed;
    failure.stage = .source;
    const input = try authoredInputs(state.allocator, state.doc.source(), state.policy, state.retained.files);
    defer freeAuthoredInputs(state.allocator, input);
    var resolver: MemoryResolver = .{ .files = state.retained.files };
    failure.stage = .compile;
    return producer.pipeline.buildAuthoredScene(state.allocator, input, .{ .context = &resolver, .read = MemoryResolver.read }, &failure.compiler);
}
fn authoredWav(bytes: []const u8, frames: u64) !void {
    if (frames == 0 or frames > 384000 or bytes.len != frames * 2 + 44) return error.InvalidAuthoredTimingWav;
    if (!same(bytes[0..4], "RIFF") or !same(bytes[8..16], "WAVEfmt ") or !same(bytes[36..40], "data")) return error.InvalidAuthoredTimingWav;
    if (std.mem.readInt(u32, bytes[4..8], .little) != frames * 2 + 36 or std.mem.readInt(u32, bytes[16..20], .little) != 16 or std.mem.readInt(u16, bytes[20..22], .little) != 1 or std.mem.readInt(u16, bytes[22..24], .little) != 1 or std.mem.readInt(u32, bytes[24..28], .little) != 48000 or std.mem.readInt(u32, bytes[28..32], .little) != 96000 or std.mem.readInt(u16, bytes[32..34], .little) != 2 or std.mem.readInt(u16, bytes[34..36], .little) != 16 or std.mem.readInt(u32, bytes[40..44], .little) != frames * 2) return error.InvalidAuthoredTimingWav;
}
fn authoredMediaEntries(a: std.mem.Allocator, text: []const u8, policy: []const u8, files: []const File) ![16]Media {
    const input = try authoredInputs(a, text, policy, files);
    defer freeAuthoredInputs(a, input);
    var parsed = try authored_validation.validate(a, input);
    defer parsed.deinit();
    const ast = parsed.sourceAST();
    const projected = try authored_validation.source.projectTiming(a, ast, try authored_validation.Policy.parse(a, policy), null);
    var result: [16]Media = undefined;
    var total: usize = 0;
    for (ast.sound_sources, 0..) |snd, i| {
        const bytes = try fileAt(files, snd.path);
        try authoredWav(bytes, projected.loop_frames);
        if (bytes.len > max_file_bytes - total) return error.ResourceLimitExceeded;
        total += bytes.len;
        result[i] = .{ .sound = try a.dupe(u8, try author(ast, .sounds, snd.sound)), .path = try a.dupe(u8, snd.path), .bytes = bytes.len, .sha256 = Hash.of(bytes) };
        if (snd.import) |declared| {
            if (declared.loop == null) return error.InvalidAuthoredTimingWav;
            if (!std.mem.eql(u8, &declared.source_hash, &result[i].sha256.bytes)) return error.ProtectedMediaChanged;
        }
    }
    return result;
}
