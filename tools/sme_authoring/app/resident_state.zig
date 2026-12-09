//! App-owned, manually stepped offline snapshot session and one explicit disk slot.
//! This uses the public capture fence/restore receipts, not full save/restore,
//! replay, document recovery, a device stream or an arbitrary file picker.
const std = @import("std");
const work = @import("sme-author-workspace");
const compiled = @import("compiled_view.zig");
pub const publish_support = @import("resident_publish.zig");
const bank_module = @import("sme-bank");
pub const runtime = @import("sme-author-preview-v1");
pub const music = runtime.music;
const audio = runtime.audio;
const Sha = std.crypto.hash.sha2.Sha256;
pub const filename = ".sme-resident-state-v1";
pub const SnapshotProfile = @FieldType(music.MusicRuntimeConfigV1, "snapshot_profile");
pub const StreamedFillMode = @FieldType(music.MusicRuntimeConfigV1, "streamed_fill_mode");
pub const PreviewSeekMode = @FieldType(music.MusicRuntimeConfigV1, "preview_seek");
pub const SourceMode = runtime.SourceMode;
/// Exact segment-local PCM frame or a cue in that same held segment. No tempo
/// conversion, floating-point scrub position, or borrowed draft value is used.
pub const SeekTarget = union(enum) { frame: u64, cue: music.CueId };
pub const Operation = enum { open, step, capture, cancel, load, restore, save, close, set_state, stop, profile, streamed_fills };
pub const Phase = union(enum) {
    closed,
    idle,
    starting: music.MusicRequestTicketV1,
    capturing: music.MusicCaptureTicketV1,
    restoring: music.MusicRequestTicketV1,
    changing: music.MusicRequestTicketV1,
    setting_context: music.MusicRequestTicketV1,
    seeking: music.MusicRequestTicketV1,
    stopping: music.MusicRequestTicketV1,
    publishing: music.MusicRequestTicketV1,
    rolling_back: music.MusicRequestTicketV1,
    closing,
};
pub const Model = struct {
    allocator: std.mem.Allocator,
    workspace: *work.Workspace,
    document_id: work.document.DocumentId,
    root: std.Io.Dir,
    source_root: std.Io.Dir,
    snapshot_profile: SnapshotProfile = .resident_v1,
    /// Session-only opt-in; never changes authored storage or snapshot semantics.
    streamed_fill_mode: StreamedFillMode = .full_span,
    source_mode: SourceMode = .legacy_v1,
    /// Closed-only host opt-in copied into the real owner's lifetime config.
    preview_seek: PreviewSeekMode = null,
    session: ?*runtime.Session = null,
    compiled_bytes: ?[]u8 = null,
    /// Original serialized copy owns this allocator until lazy catalog transfer.
    /// Once active_slot exists, its Record owns compiled_bytes and its allocator.
    compiled_allocator: ?std.mem.Allocator = null,
    identity: ?@import("offline_preview.zig").Identity = null,
    phase: Phase = .closed,
    catalogs: [publish_support.record_capacity]?*publish_support.Record = @splat(null),
    active_slot: ?usize = null,
    published_identity: ?publish_support.Identity = null,
    previous_generation: ?u64 = null,
    reload: ?struct {
        ticket: music.MusicRequestTicketV1,
        candidate_slot: usize,
        outgoing_slot: usize,
        rollback: bool,
        promoted: bool = false,
        acknowledged: bool = false,
    } = null,
    reload_accepted: ?music.MusicRuntimeReceiptV1 = null,
    reload_terminal: ?music.MusicRuntimeReceiptV1 = null,
    last_reload: ?music.MusicReloadPollV1 = null,
    /// Presentation selection is separate from retained exact reload evidence.
    reload_result_visible: bool = false,
    close_requested: bool = false,
    selected: ?*music.MusicResidentSnapshotV1 = null,
    selected_hash: ?[32]u8 = null,
    selected_bank: ?[32]u8 = null,
    selected_profile: ?SnapshotProfile = null,
    selected_origin: enum { none, captured, loaded } = .none,
    scratch: *music.MusicResidentSnapshotV1,
    overwrite: ?struct { stat: std.Io.File.Stat, hash: [32]u8 } = null,
    last_error: ?anyerror = null,
    failure_reason: ?music.MusicRuntimeFailureV1 = null,
    restore_receipt: ?music.PhaseReceipt = null,
    restore_accepted: ?music.MusicRuntimeReceiptV1 = null,
    restore_terminal: ?music.MusicRuntimeReceiptV1 = null,
    last_restored: ?music.PhaseReceipt = null,
    last_capture_frame: ?u64 = null,
    last_close: ?runtime.ShutdownReport = null,
    /// Record-held releases only; last_close.released_v2 reports an initial
    /// provider still owned by Session. These observations never overlap.
    released_v2: runtime.ProviderReleaseV2 = .{},
    start_receipt: ?music.MusicRuntimeReceiptV1 = null,
    cancelled: bool = false,
    cancelled_restore: bool = false,
    next_context: u64 = 1,
    interrupted_ticket: ?music.MusicRequestTicketV1 = null,
    interrupted_terminal: ?music.MusicRuntimeReceiptV1 = null,
    /// Context owns this ticket independently of the presentation phase so
    /// Close can retain its exact terminal before Session tears down the owner.
    context_ticket: ?music.MusicRequestTicketV1 = null,
    /// A real terminal can precede transient stream/group retirement. Keep this
    /// identity and exclusivity independently of phase, including during Close.
    seek_ticket: ?music.MusicRequestTicketV1 = null,
    request_accepted: ?music.MusicRuntimeReceiptV1 = null,
    request_terminal: ?music.MusicRuntimeReceiptV1 = null,
    request_kind: enum { state, stop, context, seek } = .state,
    last_pcm_peak: f32 = 0,
    /// Last actual offline Render quantum; bounded observation for the panel's
    /// headless continuity witness, not a second renderer or replay result.
    last_pcm: [runtime.quantum_frames * 2]f32 = @splat(0),
    last_pcm_start_frame: ?u64 = null,

    pub fn init(a: std.mem.Allocator, io: std.Io, workspace: *work.Workspace, id: work.document.DocumentId) !Model {
        const doc = try workspace.get(id);
        const root = try doc.root.openDir(io, ".", .{});
        errdefer root.close(io);
        const scratch = try a.create(music.MusicResidentSnapshotV1);
        scratch.* = .{};
        return .{ .allocator = a, .workspace = workspace, .document_id = id, .root = root, .source_root = doc.root, .scratch = scratch };
    }
    pub fn matches(self: *const Model, workspace: *work.Workspace, id: work.document.DocumentId) bool {
        return self.workspace == workspace and self.document_id == id;
    }
    /// Retained snapshot bytes are presentation data, not runtime custody.
    /// Every live Session/catalog cleanup obligation must be gone before a
    /// different audition owner can be selected.
    pub fn fullyClosed(self: *const Model) bool {
        if (self.phase != .closed or self.session != null or self.close_requested or self.reload != null or self.context_ticket != null or self.seek_ticket != null or self.interrupted_ticket != null or self.compiled_bytes != null or self.compiled_allocator != null or self.active_slot != null or self.hasProviderCustody()) return false;
        for (self.catalogs) |record| if (record != null) return false;
        return true;
    }
    pub fn deinit(self: *Model, io: std.Io) !void {
        if (self.session != null or self.reload != null or self.context_ticket != null or self.seek_ticket != null or self.hasProviderCustody()) return error.ResidentCleanupPending;
        self.clearCatalogs();
        if (self.selected) |value| self.allocator.destroy(value);
        self.allocator.destroy(self.scratch);
        self.root.close(io);
        self.* = undefined;
    }
    fn document(self: *const Model) !*work.Document {
        const doc = try self.workspace.get(self.document_id);
        if (!std.meta.eql(doc.root, self.source_root)) return error.ResidentProjectMismatch;
        return doc;
    }
    pub fn current(self: *const Model) !void {
        const doc = try self.document();
        const session = self.session orelse return error.ResidentSessionUnavailable;
        if (session.close_phase != .active or self.close_requested or self.phase == .closing) return error.ResidentCleanupPending;
        const identity = self.identity orelse return error.ResidentSessionUnavailable;
        var digest: [32]u8 = undefined;
        Sha.hash(doc.source(), &digest, .{});
        if (doc.id != identity.document_id or doc.revision != identity.revision or !std.mem.eql(u8, &digest, &identity.draft_hash)) return error.StaleResidentSession;
    }
    pub fn draftMatchesActive(self: *const Model) !bool {
        const doc = try self.document();
        const identity = self.published_identity orelse return false;
        var digest: [32]u8 = undefined;
        Sha.hash(doc.source(), &digest, .{});
        return doc.id == identity.document_id and doc.revision == identity.revision and std.mem.eql(u8, &digest, &identity.draft_hash);
    }
    fn activeRecord(self: *const Model) !*publish_support.Record {
        const slot = self.active_slot orelse return error.ResidentSessionUnavailable;
        return self.catalogs[slot] orelse return error.ResidentCatalogUnavailable;
    }
    pub fn activeCatalog(self: *const Model) !*const bank_module.MusicBank {
        try self.ensureSessionActive();
        if (self.active_slot != null) return &(try self.activeRecord()).loaded;
        return &self.session.?.provider.loaded;
    }
    /// A valid playing bank is independent of newer document revisions, but
    /// never independent of project identity or the actual public runtime bank.
    pub fn ensureSessionActive(self: *const Model) !void {
        const doc = try self.document();
        const session = self.session orelse return error.ResidentSessionUnavailable;
        if (session.close_phase != .active or self.close_requested or self.phase == .closing) return error.ResidentCleanupPending;
        const identity = self.identity orelse return error.ResidentSessionUnavailable;
        if (doc.id != identity.document_id) return error.ResidentDocumentMismatch;
        const reference = session.bank orelse return error.ResidentSessionUnavailable;
        const status = try session.owner.snapshotV1();
        const active_hash = if (self.active_slot != null) (try self.activeRecord()).loaded.content_hash else session.provider.loaded.content_hash;
        if (status.bank == null or !std.meta.eql(reference, status.bank.?) or !std.mem.eql(u8, &active_hash, &status.bank_content_hash)) return error.ResidentActiveIdentityMismatch;
        if (self.active_slot != null and (try self.activeRecord()).generation != reference.asset_generation) return error.ResidentActiveIdentityMismatch;
    }
    pub fn pending(self: *const Model) bool {
        return (self.phase != .closed and self.phase != .idle) or self.interrupted_ticket != null or self.context_ticket != null or self.seek_ticket != null or self.reload != null;
    }
    fn hasProviderCustody(self: *const Model) bool {
        for (self.catalogs) |entry| if (entry) |record| if (record.provider_v2 != null) return true;
        return false;
    }
    /// Closed-only explicit opt-in, with compatible session settings selected
    /// atomically. Neither authored storage nor ordinary preview defaults change.
    pub fn setSourceMode(self: *Model, mode: SourceMode) !void {
        _ = try self.document();
        if (self.session != null or self.phase != .closed or self.pending() or self.hasProviderCustody()) return error.SourceConfigLocked;
        if (self.preview_seek != null and mode != .stream_reload_v2) return error.UnsupportedStreamSeek;
        self.source_mode = mode;
        if (mode == .stream_reload_v2) {
            self.snapshot_profile = .stream_direct_v1;
            self.streamed_fill_mode = .full_span;
        }
        self.overwrite = null;
    }
    /// Opting into V2 streaming alone never enables seek. Selection is explicit
    /// and cannot mutate an attached Session's already-owned configuration.
    pub fn setPreviewSeek(self: *Model, mode: PreviewSeekMode) !void {
        _ = try self.document();
        if (self.session != null or self.phase != .closed or self.pending() or self.hasProviderCustody()) return error.PreviewSeekConfigLocked;
        if (mode) |enabled| {
            if (enabled != .stream_same_segment_v1) return error.UnsupportedCapability;
            if (self.source_mode != .stream_reload_v2) return error.UnsupportedStreamSeek;
        }
        self.preview_seek = mode;
        self.overwrite = null;
    }
    fn clearCatalogs(self: *Model) void {
        std.debug.assert(!self.hasProviderCustody());
        // Sessions without a lazy catalog still own their original byte copy.
        if (self.active_slot == null) if (self.compiled_bytes) |bytes| self.compiled_allocator.?.free(bytes);
        for (&self.catalogs) |*slot| {
            if (slot.*) |record| record.destroy();
            slot.* = null;
        }
        self.active_slot = null;
        self.compiled_bytes = null;
        self.compiled_allocator = null;
        self.identity = null;
        self.published_identity = null;
        self.previous_generation = null;
    }
    pub fn open(self: *Model, input: *const compiled.View, state: music.MusicStateId) !void {
        if (self.session != null) return error.ResidentSessionAlreadyOpen;
        if (self.phase != .closed or self.close_requested or self.pending() or self.hasProviderCustody() or self.compiled_bytes != null) return error.ResidentCleanupPending;
        const doc = try self.document();
        if (!input.current(doc)) return error.StaleRevision;
        const bytes = input.product.bytes orelse return error.CompiledBankUnavailable;
        var digest: [32]u8 = undefined;
        Sha.hash(bytes, &digest, .{});
        if (!std.mem.eql(u8, &digest, &input.receipt.artifact_hash) or !std.mem.eql(u8, &digest, &(input.product.artifact_hash orelse return error.CompiledBankUnavailable))) return error.CompiledIdentityMismatch;
        const source_identity: publish_support.Identity = .{ .document_id = doc.id, .revision = doc.revision, .draft_hash = input.receipt.draft_hash, .artifact_hash = digest };
        // Ordinary resident and streaming opens keep the original single byte
        // copy. Reload-only catalogs are allocated lazily before first Publish.
        const owned = try self.allocator.dupe(u8, bytes);
        errdefer if (self.session == null) self.allocator.free(owned);
        const context = self.next_context;
        self.next_context = try std.math.add(u64, context, 1);
        const session = try createSession(self.allocator, owned, context, self.snapshot_profile, self.streamed_fill_mode, self.source_mode, self.preview_seek);
        self.session = session;
        self.compiled_bytes = owned;
        self.compiled_allocator = self.allocator;
        self.identity = source_identity;
        self.published_identity = source_identity;
        self.previous_generation = null;
        self.reload_accepted = null;
        self.reload_terminal = null;
        self.last_reload = null;
        self.reload_result_visible = false;
        self.close_requested = false;
        self.last_error = null;
        self.last_close = null;
        self.released_v2 = .{};
        self.start_receipt = null;
        self.failure_reason = null;
        self.last_restored = null;
        self.context_ticket = null;
        self.seek_ticket = null;
        self.request_accepted = null;
        self.request_terminal = null;
        self.interrupted_ticket = null;
        self.interrupted_terminal = null;
        self.last_pcm_peak = 0;
        self.last_pcm = @splat(0);
        self.last_pcm_start_frame = null;
        self.cancelled = false;
        self.cancelled_restore = false;
        self.phase = .idle;
        // Any error after attachment leaves this same cleanup owner reachable.
        errdefer self.phase = .closing;
        const load_ticket = if (session.source_mode == .stream_reload_v2)
            try session.owner.loadBankWithSourcesV2(owned, session.initial_provider_v2.?.provider())
        else if (session.provider.stream_count == 0)
            try session.owner.loadBank(owned)
        else
            try session.owner.loadBankWithSources(owned, session.provider.provider());
        for (0..runtime.max_load_steps) |_| {
            _ = try session.owner.workerOneV1();
            switch (try session.owner.pollLoad(load_ticket)) {
                .pending => {},
                .failed => |reason| {
                    self.failure_reason = reason;
                    try session.owner.acknowledgeLoad(load_ticket);
                    return error.LoadFailed;
                },
                .ready => |value| {
                    if (!std.mem.eql(u8, &value.content_hash, &session.provider.loaded.content_hash)) return error.ResidentActiveIdentityMismatch;
                    session.bank = value.bank;
                    try session.owner.acknowledgeLoad(load_ticket);
                    break;
                },
            }
        }
        if (session.bank == null) return error.LoadPending;
        self.phase = .{ .starting = try session.owner.start(session.bank.?, state) };
    }
    fn createSession(a: std.mem.Allocator, bytes: []const u8, context: u64, profile: SnapshotProfile, fill_mode: StreamedFillMode, mode: SourceMode, preview_seek: PreviewSeekMode) !*runtime.Session {
        if (mode == .stream_reload_v2 and (profile != .stream_direct_v1 or fill_mode != .full_span)) return error.UnsupportedStreamPublish;
        if (preview_seek != null and mode != .stream_reload_v2) return error.UnsupportedStreamSeek;
        var resolved = try runtime.configuration.resolve(context, 1, null);
        resolved.snapshot_profile = profile;
        resolved.streamed_fill_mode = fill_mode;
        resolved.preview_seek = preview_seek;
        if (fill_mode == .rolling_high_watermark or mode == .stream_reload_v2) {
            // A streamed fill may follow a resident starting segment. Reserve
            // the existing integrated Service before runtime construction.
            resolved.control_driver = .integrated;
            resolved.streaming_reservation = .release_profile;
        }
        const config = try runtime.configuration.Owned.create(a, resolved);
        errdefer config.destroy();
        const provider = try runtime.source.Provider.create(a, bytes, .{});
        errdefer provider.destroy() catch unreachable; // Nothing attached yet.
        // Semantic profiles are explicit. A mixed bank may contain resident SFX;
        // the public capture/restore admission checks the active music segment
        // and rejects unsupported layers, emergency paths or pending work.
        switch (profile) {
            .resident_v1 => if (provider.stream_count != 0 or provider.loaded.bus_graph != null) return error.UnsupportedResidentProfile,
            .stream_direct_v1 => if (provider.stream_count == 0 or provider.loaded.bus_graph != null) return error.UnsupportedStreamProfile,
            else => return error.UnsupportedSnapshotProfile,
        }
        if (mode == .stream_reload_v2) for (provider.loaded.tables.sounds) |sound| {
            if (sound.storage != .streaming) return error.UnsupportedStreamPublish;
        };
        const provider_v2: ?*music.BankSourceProviderV2 = if (mode == .stream_reload_v2) try music.BankSourceProviderV2.create(a, bytes, .{}) else null;
        errdefer if (provider_v2) |value| value.destroy() catch unreachable; // Never admitted.
        if (provider_v2) |value| {
            const total = try std.math.add(u64, bytes.len, try std.math.add(u64, try metadataProviderBytes(provider), try value.retainedBytes()));
            if (total > publish_support.host_byte_limit) return error.ResourceLimitExceeded;
        }
        const self = try a.create(runtime.Session);
        errdefer a.destroy(self);
        const control = try audio.ControlRuntime.create(a);
        errdefer a.destroy(control);
        const renderer = try a.create(audio.RuntimeRenderer);
        errdefer a.destroy(renderer);
        renderer.* = audio.RuntimeRenderer.init(control, 48_000);
        const backend = try audio.RuntimeOfflineBackend.init(renderer, runtime.quantum_frames, 2);
        const owner = try music.MusicRuntime.createV1(a, control, renderer, config.value);
        self.* = .{ .allocator = a, .control = control, .renderer = renderer, .owner = owner, .backend = backend, .provider = provider, .source_mode = mode, .initial_provider_v2 = provider_v2, .owned_config = config };
        return self;
    }
    fn metadataProviderBytes(provider: *const runtime.source.Provider) !u64 {
        // The opted-in compatibility owner duplicates loaded tables/blob. Its
        // storage is explicitly counted, never mistaken for the V2 source owner.
        var total: u64 = @sizeOf(runtime.source.Provider);
        inline for (std.meta.fields(@TypeOf(provider.loaded.tables))) |field| {
            const values = @field(provider.loaded.tables, field.name);
            total = try std.math.add(u64, total, try std.math.mul(u64, values.len, @sizeOf(std.meta.Child(@TypeOf(values)))));
        }
        if (provider.loaded.bus_graph) |graph| total = try std.math.add(u64, total, try graph.backingAllocationBytes());
        return total;
    }
    /// Resolve against the immutable compiled bank owned by this very session.
    /// A new authored row can never be used with an earlier draft's bank.
    pub fn changeState(self: *Model, state: music.MusicStateId) !void {
        if (self.pending()) return error.OperationPending;
        try self.ensureSessionActive();
        const session = self.session.?;
        const bank_state: music.MusicStateId = for ((try self.activeCatalog()).tables.states) |row_value| {
            if (row_value.key.id == state.value()) break @enumFromInt(row_value.key.id);
        } else return error.StateOutsideResidentBank;
        const ticket = try session.owner.submitV1(session.bank.?, .{ .set_state = .{ .state = bank_state } });
        self.phase = .{ .changing = ticket };
        self.reload_result_visible = false;
        self.request_accepted = null;
        self.request_terminal = null;
        self.request_kind = .state;
        self.last_error = null;
        self.failure_reason = null;
    }
    /// A copied typed payload is checked against the held active catalog, never
    /// a newer inspector draft. This is nonmutating host preflight; submission
    /// still uses the real runtime's admission/unsupported/Busy semantics.
    pub fn validateContext(self: *const Model, key: music.MusicContextId, value: music.MusicContextValue) !music.MusicBankRefV1 {
        if (self.pending()) return error.OperationPending;
        try self.ensureSessionActive();
        const session = self.session.?;
        const reference = session.bank.?;
        const payload: music.MusicRequestPayload = .{ .set_context = .{ .key = key, .value = value } };
        // Reuse the public value and Q16 normalization contract. In particular,
        // integer and ID values never pass through a floating-point conversion.
        try (music.MusicRequest{ .request_id = 1, .payload = payload }).validate(session.owned_config.value.kind);
        if (value == .scalar) _ = try music.trace.schema.scalar(@as(f64, value.scalar));
        const declaration = for ((try self.activeCatalog()).tables.contexts) |row_value| {
            if (row_value.key.id == key.value()) break row_value;
        } else return error.ContextOutsideResidentBank;
        const kind: bank_module.schema.ContextKind = switch (value) {
            .boolean => .boolean,
            .integer => .integer,
            .scalar => .scalar,
            .id => .id,
        };
        if (declaration.kind != kind) return error.ContextTypeMismatch;
        return reference;
    }
    /// Control-only input. This does not choose a state, resume music or claim
    /// any audible execution. Evidence changes only after public admission.
    pub fn setContext(self: *Model, key: music.MusicContextId, value: music.MusicContextValue) !void {
        const reference = try self.validateContext(key, value);
        const ticket = try self.session.?.owner.submitV1(reference, .{ .set_context = .{ .key = key, .value = value } });
        self.context_ticket = ticket;
        self.phase = .{ .setting_context = ticket };
        self.request_accepted = null;
        self.request_terminal = null;
        self.request_kind = .context;
        self.reload_result_visible = false;
        self.last_error = null;
        self.failure_reason = null;
    }
    fn seekPayload(segment: music.SegmentId, target: SeekTarget) music.MusicRequestPayload {
        return .{ .seek_preview = switch (target) {
            .frame => |frame| .{ .segment = segment, .frame = frame },
            .cue => |cue| .{ .segment = segment, .cue = cue },
        } };
    }
    /// Host identity/target preflight only. Paused state, unsupported playback
    /// features and concurrent runtime work still receive the public admission
    /// result; no host approximation claims that preparation or execution won.
    pub fn validateSeek(self: *const Model, segment: music.SegmentId, target: SeekTarget) !music.MusicBankRefV1 {
        if (self.pending()) return error.OperationPending;
        try self.ensureSessionActive();
        const session = self.session.?;
        if (session.owned_config.value.preview_seek != .stream_same_segment_v1) return error.UnsupportedOperation;
        if (session.source_mode != .stream_reload_v2) return error.UnsupportedStreamSeek;
        try (music.MusicRequest{ .request_id = 1, .payload = seekPayload(segment, target) }).validate(session.owned_config.value.kind);
        const catalog = try self.activeCatalog();
        const segment_index = for (catalog.tables.segments, 0..) |row_value, i| {
            if (row_value.key.id == segment.value()) break i;
        } else return error.SegmentOutsideResidentBank;
        const status = try session.owner.snapshotV1();
        if (status.committed_segment != segment) return error.SeekOutsideActiveSegment;
        const frame = switch (target) {
            .frame => |value| value,
            .cue => |cue| blk: {
                const declaration = for (catalog.tables.cues) |row_value| {
                    if (row_value.key.id == cue.value()) break row_value;
                } else return error.CueOutsideResidentBank;
                if (declaration.segment != segment_index) return error.CueOutsideSeekSegment;
                break :blk declaration.frame;
            },
        };
        if (frame >= catalog.tables.segments[segment_index].loop_end) return error.SeekFrameOutsideSegment;
        return session.bank.?;
    }
    /// Copy an exact typed target into the real public ingress. Only a matching
    /// public executed terminal establishes the audible replacement boundary.
    pub fn seekPreview(self: *Model, segment: music.SegmentId, target: SeekTarget) !void {
        const reference = try self.validateSeek(segment, target);
        const ticket = try self.session.?.owner.submitV1(reference, seekPayload(segment, target));
        self.seek_ticket = ticket;
        self.phase = .{ .seeking = ticket };
        self.request_accepted = null;
        self.request_terminal = null;
        self.request_kind = .seek;
        self.reload_result_visible = false;
        self.last_error = null;
        self.failure_reason = null;
        self.cancelled = false;
        self.cancelled_restore = false;
    }
    fn collectSeekRetirement(self: *Model) !void {
        const ticket = self.seek_ticket orelse return;
        const terminal = self.request_terminal orelse return;
        const accepted = self.request_accepted orelse return error.SeekReceiptMismatch;
        if (!std.meta.eql(ticket, accepted.ticket) or !std.meta.eql(ticket, terminal.ticket)) return error.SeekReceiptMismatch;
        const session = self.session orelse return error.ResidentSessionUnavailable;
        const drain = try session.owner.drainStatusV1();
        // Receipt delivery is not the stream ownership frontier. In particular,
        // old windows may still be retiring after a successful hard cut.
        if (drain.preview_seek_transactions != 0 or drain.retired_music_groups != 0) return;
        self.seek_ticket = null;
        self.phase = if (self.close_requested) .closing else .idle;
    }
    fn requirePublishSession(self: *Model) !void {
        if (self.pending()) return error.OperationPending;
        try self.ensureSessionActive();
        const session = self.session.?;
        const is_v2 = session.source_mode == .stream_reload_v2;
        const expected: SnapshotProfile = if (is_v2) .stream_direct_v1 else .resident_v1;
        if (session.owned_config.value.snapshot_profile != expected or session.owned_config.value.streamed_fill_mode != .full_span) return error.UnsupportedResidentPublish;
        const catalog = try self.activeCatalog();
        for (catalog.tables.sounds) |sound| {
            if (is_v2) {
                if (sound.storage != .streaming) return error.UnsupportedStreamPublish;
            } else if (sound.storage != .resident) return error.UnsupportedResidentPublish;
        }
        if (catalog.bus_graph != null) return error.UnsupportedResidentPublish;
    }
    fn freeCatalogSlot(self: *const Model, candidate: *const publish_support.Record, initial: ?*const publish_support.Record) !usize {
        const session = self.session.?;
        var total = try candidate.storageBytesForMode(session.source_mode);
        if (initial) |record| total = try std.math.add(u64, total, try record.storageBytesForMode(session.source_mode));
        if (session.source_mode == .stream_reload_v2) {
            total = try std.math.add(u64, total, try metadataProviderBytes(session.provider));
            // First admission budgets initial custody in Session, before the
            // infallible post-ticket transfer into the initial Record.
            if (session.initial_provider_v2) |provider| total = try std.math.add(u64, total, try provider.retainedBytes());
        }
        var free: ?usize = null;
        for (self.catalogs, 0..) |entry, i| {
            if (entry) |record| {
                if (initial != null) return error.ResidentActiveIdentityMismatch;
                total = try std.math.add(u64, total, try record.storageBytesForMode(session.source_mode));
            } else if (free == null) free = i;
        }
        // This is retained/admission accounting, not a total allocation-peak
        // promise: temporary loader/map storage and runtime accounting are
        // separate. V2 providers and the compatibility V1 owner are included.
        if (total > publish_support.host_byte_limit) return error.ResourceLimitExceeded;
        return if (initial != null) 1 else free orelse error.ResidentCatalogCapacity;
    }
    pub fn publish(self: *Model, input: *const compiled.View) !void {
        try self.requirePublishSession();
        const doc = try self.document();
        if (!input.current(doc)) return error.StaleRevision;
        const bytes = input.product.bytes orelse return error.CompiledBankUnavailable;
        var digest: [32]u8 = undefined;
        Sha.hash(bytes, &digest, .{});
        if (!std.mem.eql(u8, &digest, &input.receipt.artifact_hash) or !std.mem.eql(u8, &digest, &(input.product.artifact_hash orelse return error.CompiledBankUnavailable))) return error.CompiledIdentityMismatch;
        const candidate = try publish_support.Record.create(self.allocator, bytes, .{ .document_id = doc.id, .revision = doc.revision, .draft_hash = input.receipt.draft_hash, .artifact_hash = digest });
        errdefer candidate.destroy();
        try self.beginPublish(candidate, null);
    }
    fn retainedRecord(self: *Model, generation: u64) !*publish_support.Record {
        var inventory: [music.ResidentReloadV1.retention.max_snapshot_generations]music.MusicRetainedGenerationV1 = undefined;
        const count = try self.session.?.owner.retainedGenerationsV1(&inventory);
        const retained = for (inventory[0..count]) |entry| {
            if (entry.generation == generation and !entry.active) break entry;
        } else return error.NoResidentRollback;
        for (self.catalogs) |entry| if (entry) |record| if (record.generation == generation) {
            if (retained.build_id != publish_support.buildId(record.loaded.content_hash) or !std.mem.eql(u8, &retained.content_hash, &record.loaded.content_hash)) return error.ResidentActiveIdentityMismatch;
            return record;
        };
        return error.ResidentCatalogUnavailable;
    }
    pub fn rollbackTarget(self: *Model) !u64 {
        try self.requirePublishSession();
        const generation = self.previous_generation orelse return error.NoResidentRollback;
        _ = try self.retainedRecord(generation);
        return generation;
    }
    pub fn rollback(self: *Model, generation: u64) !void {
        try self.requirePublishSession();
        const retained = try self.retainedRecord(generation);
        // Original retained identity remains intact even if both its old runtime
        // generation and the new rollback generation survive simultaneously.
        const candidate = try publish_support.Record.create(self.allocator, retained.bytes, retained.identity);
        errdefer candidate.destroy();
        try self.beginPublish(candidate, generation);
    }
    fn beginPublish(self: *Model, candidate: *publish_support.Record, retained: ?u64) !void {
        const session = self.session.?;
        try candidate.requireMode(session.source_mode);
        if (session.source_mode == .stream_reload_v2) candidate.provider_v2 = try music.BankSourceProviderV2.create(self.allocator, candidate.bytes, .{});
        // No error can follow successful public admission below. This rollback
        // is therefore only for a provider the runtime never borrowed.
        errdefer if (candidate.provider_v2) |provider| {
            provider.destroy() catch unreachable;
            candidate.provider_v2 = null;
        };
        var initial: ?*publish_support.Record = null;
        defer if (initial) |record| record.destroy();
        const source = if (self.active_slot != null) try self.activeRecord() else blk: {
            const record = try publish_support.Record.create(self.allocator, self.compiled_bytes orelse return error.ResidentCatalogUnavailable, self.identity orelse return error.ResidentSessionUnavailable);
            initial = record;
            record.generation = session.bank.?.asset_generation;
            if (!std.mem.eql(u8, &record.loaded.content_hash, &session.provider.loaded.content_hash)) return error.ResidentActiveIdentityMismatch;
            break :blk record;
        };
        if (session.source_mode == .stream_reload_v2) {
            if (initial != null) {
                if (session.initial_provider_v2 == null) return error.ResidentActiveIdentityMismatch;
            } else if (source.provider_v2 == null) return error.ResidentActiveIdentityMismatch;
        }
        const slot = try self.freeCatalogSlot(candidate, initial);
        var maps = try publish_support.Maps.initForMode(self.allocator, source, candidate, session.source_mode);
        defer maps.deinit();
        const ticket = if (session.source_mode == .stream_reload_v2) blk: {
            const provider = candidate.provider_v2.?.provider();
            break :blk if (retained) |generation|
                try session.owner.rollbackGenerationWithSourcesV2(session.bank.?, generation, provider, &maps.map, &maps.rules, .{})
            else
                try session.owner.hotReloadWithSourcesV2(session.bank.?, candidate.bytes, provider, &maps.map, &maps.rules, .{});
        } else if (retained) |generation|
            try session.owner.rollbackGenerationV1(session.bank.?, generation, &maps.map, &maps.rules, .{})
        else
            try session.owner.hotReloadV1(session.bank.?, candidate.bytes, &maps.map, &maps.rules, .{});
        // All resources were allocated and budgeted before public admission.
        // Attachment is infallible; a rejected public call leaves original
        // bytes/catalog ownership untouched and releases both prepared records.
        if (initial) |record| {
            const previous_bytes = self.compiled_bytes.?;
            record.provider_v2 = session.initial_provider_v2;
            session.initial_provider_v2 = null;
            self.catalogs[0] = record;
            self.active_slot = 0;
            self.compiled_bytes = record.bytes;
            initial = null;
            // MusicBank.load owns every decoded table, including the blob;
            // the original provider does not borrow these serialized bytes.
            self.compiled_allocator.?.free(previous_bytes);
            self.compiled_allocator = null;
        }
        self.catalogs[slot] = candidate;
        self.reload = .{ .ticket = ticket, .candidate_slot = slot, .outgoing_slot = self.active_slot.?, .rollback = retained != null };
        self.reload_accepted = null;
        self.reload_terminal = null;
        self.last_reload = null;
        self.reload_result_visible = true;
        self.last_error = null;
        self.failure_reason = null;
        self.request_accepted = null;
        self.request_terminal = null;
        self.cancelled = false;
        self.cancelled_restore = false;
        self.overwrite = null;
        self.phase = if (retained != null) .{ .rolling_back = ticket } else .{ .publishing = ticket };
    }
    fn reconcileCatalogs(self: *Model) !void {
        var inventory: [music.ResidentReloadV1.retention.max_snapshot_generations]music.MusicRetainedGenerationV1 = undefined;
        const count = try self.session.?.owner.retainedGenerationsV1(&inventory);
        if (count > publish_support.record_capacity - 1) return error.ResidentCatalogCapacity;
        var keep: [publish_support.record_capacity]bool = @splat(false);
        for (inventory[0..count]) |actual| {
            const index = for (self.catalogs, 0..) |entry, i| {
                if (entry) |record| if (record.generation == actual.generation) break i;
            } else return error.ResidentCatalogUnavailable;
            const record = self.catalogs[index].?;
            if (actual.active != (index == self.active_slot.?) or actual.build_id != publish_support.buildId(record.loaded.content_hash) or !std.mem.eql(u8, &actual.content_hash, &record.loaded.content_hash)) return error.ResidentActiveIdentityMismatch;
            keep[index] = true;
        }
        if (!keep[self.active_slot.?]) return error.ResidentActiveIdentityMismatch;
        for (self.catalogs, 0..) |entry, i| if (entry) |record| {
            if (record.generation != null and !keep[i] and record.provider_v2 != null) return error.ProviderOwnershipMismatch;
        };
        // No disposal until the entire inventory has authenticated successfully.
        for (&self.catalogs, 0..) |*entry, i| if (entry.*) |record| {
            if (record.generation != null and !keep[i]) {
                record.destroy();
                entry.* = null;
            }
        };
    }
    fn collectReload(self: *Model) !void {
        const transaction = self.reload orelse return;
        const session = self.session orelse return error.ResidentSessionUnavailable;
        if (session.close_phase != .active) return error.ResidentCleanupPending;
        // Once acknowledged, the public ticket is stale. All retries complete
        // only host release/reconciliation using the preserved real outcome.
        if (transaction.acknowledged) return self.finishReload();
        const result = try session.owner.pollReloadV1(transaction.ticket);
        // Poll may itself collect and emit the real terminal.
        try self.collectReceipts();
        if (result == .pending) return;
        self.last_reload = result;
        if (self.reload_accepted == null or self.reload_terminal == null) return;
        const terminal = self.reload_terminal.?.event.terminal;
        const candidate = self.catalogs[transaction.candidate_slot] orelse return error.ResidentCatalogUnavailable;
        switch (result) {
            .activated => |activated| {
                if (terminal != .executed or !std.meta.eql(terminal.executed, activated.phase) or activated.previous_generation != transaction.ticket.bank.asset_generation or activated.bank.context != transaction.ticket.bank.context or activated.bank.asset_generation <= activated.previous_generation or !std.mem.eql(u8, &activated.content_hash, &candidate.loaded.content_hash)) return error.ReloadReceiptMismatch;
                const status = try session.owner.snapshotV1();
                if (status.bank == null or !std.meta.eql(status.bank.?, activated.bank) or !std.mem.eql(u8, &status.bank_content_hash, &activated.content_hash)) return error.ResidentActiveIdentityMismatch;
                if (!self.reload.?.promoted) {
                    candidate.generation = activated.bank.asset_generation;
                    self.active_slot = transaction.candidate_slot;
                    session.bank = activated.bank;
                    self.compiled_bytes = candidate.bytes;
                    self.identity = candidate.identity;
                    self.published_identity = candidate.identity;
                    self.previous_generation = activated.previous_generation;
                    self.reload.?.promoted = true;
                }
            },
            .unchanged => {
                if (terminal != .unchanged) return error.ReloadReceiptMismatch;
                self.published_identity = candidate.identity;
            },
            .failed => |reason| {
                if (terminal != .rejected or terminal.rejected != reason) return error.ReloadReceiptMismatch;
                self.failure_reason = reason;
            },
            .pending => unreachable,
        }
        session.owner.acknowledgeReloadV1(transaction.ticket) catch |err| switch (err) {
            error.DrainPending => return,
            else => return err,
        };
        self.reload.?.acknowledged = true;
        return self.finishReload();
    }
    fn finishReload(self: *Model) !void {
        const transaction = self.reload orelse return error.InvalidState;
        if (!transaction.acknowledged) return error.InvalidState;
        const result = self.last_reload orelse return error.ReloadReceiptMismatch;
        const candidate = self.catalogs[transaction.candidate_slot] orelse return error.ResidentCatalogUnavailable;
        if (transaction.promoted) {
            const outgoing = self.catalogs[transaction.outgoing_slot] orelse return error.ResidentCatalogUnavailable;
            try outgoing.releaseProviderV2(&self.released_v2);
        } else try candidate.releaseProviderV2(&self.released_v2);
        // Streamed history eviction occurs inside acknowledgement. Authenticate
        // the actual post-ack inventory, not its temporary four-generation view.
        try self.reconcileCatalogs();
        if (!transaction.promoted) {
            candidate.destroy();
            self.catalogs[transaction.candidate_slot] = null;
        }
        self.reload = null;
        self.phase = if (self.close_requested) .closing else .idle;
        if (result == .failed and !(self.cancelled and result.failed == .cancelled)) {
            self.last_error = error.ReloadFailed;
            return error.ReloadFailed;
        }
        self.last_error = null;
    }
    fn stop(self: *Model) !void {
        _ = try self.document();
        const session = self.session orelse return error.ResidentSessionUnavailable;
        if (session.close_phase != .active or self.close_requested) return error.ResidentCleanupPending;
        if (self.reload != null or self.seek_ticket != null) return error.OperationPending;
        if (self.phase == .capturing or self.phase == .restoring or self.phase == .setting_context or self.phase == .closing or self.phase == .stopping or self.interrupted_ticket != null or self.context_ticket != null) return error.OperationPending;
        const earlier: ?music.MusicRequestTicketV1 = switch (self.phase) {
            .starting, .changing => |ticket| ticket,
            else => null,
        };
        const ticket = try session.owner.submitV1(session.bank.?, .{ .stop = .emergency_ramp });
        self.interrupted_ticket = earlier;
        self.interrupted_terminal = null;
        self.request_accepted = null;
        self.request_terminal = null;
        self.request_kind = .stop;
        self.phase = .{ .stopping = ticket };
        self.reload_result_visible = false;
        self.last_error = null;
        self.failure_reason = null;
    }
    fn pump(self: *Model) !void {
        const s = self.session orelse return error.ResidentSessionUnavailable;
        if (s.close_phase != .active) return error.ResidentCleanupPending;
        for (0..runtime.max_worker_steps) |_| if (!try s.owner.workerOneV1()) break;
        s.control_tick_calls += 1;
        _ = s.owner.controlTickV1(audio.runtime.max_control_drain) catch |err| {
            // A real failed Control turn can already have emitted its request
            // terminal. Return those credits and preserve the original error.
            self.collectReceipts() catch |receipt_error| {
                if (receipt_error != error.RequestRejected) return receipt_error;
            };
            return err;
        };
        var pcm: [runtime.quantum_frames * 2]f32 = undefined;
        const pcm_start = s.renderer.renderFrame();
        try s.backend.adapter.renderChecked(&pcm, runtime.quantum_frames);
        self.last_pcm = pcm;
        self.last_pcm_start_frame = pcm_start;
        self.last_pcm_peak = 0;
        for (pcm) |sample| self.last_pcm_peak = @max(self.last_pcm_peak, @abs(sample));
        s.control_tick_calls += 1;
        _ = s.owner.controlTickV1(audio.runtime.max_control_drain) catch |err| {
            // A real failed Control turn can already have emitted its request
            // terminal. Return those credits and preserve the original error.
            self.collectReceipts() catch |receipt_error| {
                if (receipt_error != error.RequestRejected) return receipt_error;
            };
            return err;
        };
        try self.collectReceipts();
    }
    fn collectReceipts(self: *Model) !void {
        const s = self.session orelse return error.ResidentSessionUnavailable;
        var rejected = false;
        while (try s.owner.pollReceiptV1()) |receipt| {
            if (s.close_phase == .shutdown) s.shutdown_receipts += 1;
            if (self.seek_ticket) |seek| if (std.meta.eql(receipt.ticket, seek)) {
                if (receipt.event == .accepted) {
                    if (self.request_accepted != null) return error.DuplicateSeekReceipt;
                    self.request_accepted = receipt;
                    continue;
                }
                if (self.request_terminal != null) return error.DuplicateSeekReceipt;
                if (self.request_accepted == null) return error.SeekReceiptMismatch;
                switch (receipt.event.terminal) {
                    .executed => {},
                    .rejected => |reason| {
                        self.failure_reason = reason;
                        if (!self.close_requested and !(self.cancelled and reason == .cancelled)) {
                            self.last_error = error.RequestRejected;
                            rejected = true;
                        }
                    },
                    // A prepared window, context application or unchanged
                    // result cannot stand in for this ticket's actual outcome.
                    else => return error.UnexpectedSeekReceipt,
                }
                self.request_terminal = receipt;
                // Keep seek_ticket/phase until the public retirement frontier.
                continue;
            };
            if (self.context_ticket) |context| if (std.meta.eql(receipt.ticket, context)) {
                if (receipt.event == .accepted) {
                    if (self.request_accepted != null) return error.DuplicateContextReceipt;
                    self.request_accepted = receipt;
                    continue;
                }
                if (self.request_terminal != null) return error.DuplicateContextReceipt;
                if (self.request_accepted == null) return error.ContextReceiptMismatch;
                switch (receipt.event.terminal) {
                    .control_applied => {},
                    .rejected => |reason| {
                        self.failure_reason = reason;
                        if (!self.close_requested) {
                            self.last_error = error.RequestRejected;
                            rejected = true;
                        }
                    },
                    // An audible phase or unchanged result cannot stand in for
                    // this ticket's real Control application.
                    else => return error.UnexpectedContextReceipt,
                }
                self.request_terminal = receipt;
                self.context_ticket = null;
                self.phase = if (self.close_requested) .closing else .idle;
                continue;
            };
            if (self.reload) |transaction| if (std.meta.eql(receipt.ticket, transaction.ticket)) {
                if (receipt.event == .accepted) {
                    if (self.reload_accepted != null) return error.DuplicateReloadReceipt;
                    self.reload_accepted = receipt;
                } else {
                    if (self.reload_terminal != null) return error.DuplicateReloadReceipt;
                    self.reload_terminal = receipt;
                }
                continue;
            };
            if (self.interrupted_ticket) |earlier| if (std.meta.eql(receipt.ticket, earlier) and receipt.event == .terminal) {
                if (receipt.event.terminal == .control_applied) return error.UnexpectedControlReceipt;
                self.interrupted_terminal = receipt;
                self.interrupted_ticket = null;
                continue;
            };
            const ticket = switch (self.phase) {
                .starting, .restoring, .changing, .stopping => |value| value,
                else => continue,
            };
            if (!std.meta.eql(receipt.ticket, ticket)) continue;
            if (receipt.event == .terminal and receipt.event.terminal == .control_applied) return error.UnexpectedControlReceipt;
            if (self.phase == .restoring) {
                if (receipt.event == .accepted) {
                    if (self.restore_accepted != null) return error.DuplicateRestoreReceipt;
                    self.restore_accepted = receipt;
                    continue;
                }
                if (receipt.event == .terminal) {
                    if (self.restore_terminal != null) return error.DuplicateRestoreReceipt;
                    self.restore_terminal = receipt;
                }
            }
            if (receipt.event != .terminal) continue;
            if (self.phase == .starting) self.start_receipt = receipt;
            if (self.phase == .changing or self.phase == .stopping) self.request_terminal = receipt;
            switch (receipt.event.terminal) {
                .rejected => |reason| {
                    self.failure_reason = reason;
                    self.last_error = if (self.phase == .restoring and self.cancelled and reason == .cancelled) null else error.RequestRejected;
                    if (self.phase == .starting or self.phase == .changing or self.phase == .stopping) {
                        self.phase = .idle;
                        rejected = true;
                    }
                },
                .executed => |executed| if (self.phase == .restoring) {
                    self.restore_receipt = executed;
                } else {
                    self.phase = .idle;
                },
                .control_applied => unreachable,
                .unchanged, .cancelled_before_entry => {
                    if (self.phase != .restoring) self.phase = .idle;
                },
            }
        }
        try self.collectSeekRetirement();
        // Even on rejection, consume the complete available receipt batch so
        // accepted/terminal credits for an interrupted request are returned.
        if (rejected) return error.RequestRejected;
    }
    /// One bounded real Render/Control turn per host frame while pending. An
    /// idle session advances only via Step, keeping the offline position visible.
    pub fn tick(self: *Model) !void {
        if (!self.pending()) return;
        if (self.phase == .closing) return self.close();
        if (self.reload) |transaction| if (transaction.acknowledged) return self.finishReload();
        try self.pump();
        if (self.reload != null) return self.collectReload();
        const s = self.session.?;
        switch (self.phase) {
            .capturing => |ticket| switch (try s.owner.pollCaptureStateV1(ticket, self.scratch)) {
                .pending => {},
                .failed => |reason| {
                    s.owner.acknowledgeCaptureV1(ticket) catch |err| switch (err) {
                        error.DrainPending => return,
                        else => return err,
                    };
                    self.phase = .idle;
                    self.failure_reason = reason;
                    if (!self.cancelled or reason != .cancelled) return error.CaptureFailed;
                },
                .ready => |ready| {
                    // Ack is a real resource frontier. Never publish incomplete bytes.
                    s.owner.acknowledgeCaptureV1(ticket) catch |err| switch (err) {
                        error.DrainPending => return,
                        else => return err,
                    };
                    self.phase = .idle;
                    if (!self.cancelled) {
                        try self.select(self.scratch.slice(), .captured);
                        self.last_capture_frame = ready.capture_frame;
                    }
                },
            },
            .restoring => |ticket| switch (try s.owner.pollRestoreStateV1(ticket)) {
                .pending => {},
                .failed => |reason| {
                    // Poll can collect a terminal after the preceding receipt
                    // drain. Keep the ticket until both real receipts arrive.
                    if (self.restore_accepted == null or self.restore_terminal == null) return;
                    s.owner.acknowledgeRestoreV1(ticket) catch |err| switch (err) {
                        error.DrainPending => return,
                        else => return err,
                    };
                    self.phase = .idle;
                    self.failure_reason = reason;
                    if (!self.cancelled or reason != .cancelled) return error.RestoreFailed;
                },
                .installed => |installed| {
                    if (self.restore_accepted == null or self.restore_terminal == null) return;
                    const receipt = self.restore_receipt orelse return error.RestoreReceiptMissing;
                    if (!std.meta.eql(receipt, installed)) return error.RestoreReceiptMismatch;
                    s.owner.acknowledgeRestoreV1(ticket) catch |err| switch (err) {
                        error.DrainPending => return,
                        else => return err,
                    };
                    self.phase = .idle;
                    self.last_restored = installed;
                },
            },
            else => {},
        }
    }
    pub fn operate(self: *Model, io: std.Io, operation: Operation) !void {
        self.operateInner(io, operation) catch |err| {
            self.last_error = err;
            return err;
        };
        self.last_error = null;
    }
    fn operateInner(self: *Model, io: std.Io, operation: Operation) !void {
        if (operation == .close) return self.close();
        if (operation == .stop) return self.stop();
        if (operation == .streamed_fills) {
            _ = try self.document();
            if (self.session != null or self.pending()) return error.StreamedFillConfigLocked;
            if (self.source_mode == .stream_reload_v2) return error.SourceConfigLocked;
            self.streamed_fill_mode = if (self.streamed_fill_mode == .full_span) .rolling_high_watermark else .full_span;
            // Selected bytes and their snapshot profile remain independent.
            self.overwrite = null;
            return;
        }
        if (operation == .profile) {
            _ = try self.document();
            if (self.session != null or self.pending()) return error.SnapshotConfigLocked;
            if (self.source_mode == .stream_reload_v2) return error.SourceConfigLocked;
            self.snapshot_profile = if (self.snapshot_profile == .resident_v1) .stream_direct_v1 else .resident_v1;
            // Keep owned snapshot bytes, but never reinterpret their profile or
            // reuse a pending overwrite confirmation after a setting change.
            self.overwrite = null;
            return;
        }
        if (operation == .cancel) {
            self.overwrite = null;
            if (self.seek_ticket) |ticket| {
                const session = self.session orelse return error.ResidentSessionUnavailable;
                if (session.close_phase != .active) return error.ResidentCleanupPending;
                // Queued-only InvalidState and execution-winning AlreadyExecuted
                // leave the original ticket/evidence/retirement owner intact.
                try session.owner.cancelSeekPreviewV1(ticket);
                self.cancelled = true;
                self.cancelled_restore = false;
                return;
            }
            if (self.reload) |transaction| {
                const session = self.session orelse return error.ResidentSessionUnavailable;
                if (session.close_phase != .active) return error.ResidentCleanupPending;
                if (transaction.acknowledged) return self.finishReload();
                try session.owner.cancelReloadV1(transaction.ticket);
                self.cancelled = true;
                return;
            }
            if (self.phase == .capturing) {
                try self.session.?.owner.cancelCaptureV1(self.phase.capturing);
                self.cancelled = true;
                self.cancelled_restore = false;
            } else if (self.phase == .restoring) {
                try self.session.?.owner.cancelRestoreV1(self.phase.restoring);
                self.cancelled = true;
                self.cancelled_restore = true;
            } else if (self.pending()) return error.OperationPending;
            return;
        }
        if (self.pending()) return error.OperationPending;
        if (operation == .load) return self.load(io);
        if (operation == .save) return self.save(io);
        try self.ensureSessionActive();
        switch (operation) {
            .step => try self.pump(),
            .capture => {
                // Admission precedes all evidence changes, including a prior
                // context terminal. A rejected call leaves that result intact.
                const ticket = try self.session.?.owner.captureStateV1(self.session.?.bank.?);
                self.request_accepted = null;
                self.request_terminal = null;
                self.cancelled = false;
                self.cancelled_restore = false;
                self.overwrite = null;
                self.failure_reason = null;
                self.phase = .{ .capturing = ticket };
                self.reload_result_visible = false;
            },
            .restore => {
                const selected = self.selected orelse return error.NoResidentSnapshot;
                try self.selectionMatchesProfile();
                const ticket = try self.session.?.owner.restoreStateV1(self.session.?.bank.?, selected.slice());
                self.request_accepted = null;
                self.request_terminal = null;
                self.restore_receipt = null;
                self.restore_accepted = null;
                self.restore_terminal = null;
                self.last_restored = null;
                self.failure_reason = null;
                self.cancelled = false;
                self.cancelled_restore = false;
                self.phase = .{ .restoring = ticket };
                self.reload_result_visible = false;
            },
            else => return error.InvalidOperation,
        }
    }
    fn select(self: *Model, bytes: []const u8, origin: @FieldType(Model, "selected_origin")) !void {
        if (bytes.len == 0 or bytes.len > music.ResidentStateCodecV1.capacity) return error.InvalidSnapshot;
        const decoded = try self.allocator.create(music.ResidentStateCodecV1.Decoded);
        defer self.allocator.destroy(decoded);
        try music.ResidentStateCodecV1.decode(bytes, decoded);
        // profile_version is the semantic enum; header.profile is a distinct
        // bank platform ID. Loading bytes never changes the UI-selected config.
        const profile: SnapshotProfile = switch (decoded.header.profile_version) {
            1 => .resident_v1,
            2 => .stream_direct_v1,
            else => return error.UnsupportedSnapshotProfile,
        };
        if (profile != self.snapshot_profile) return error.SnapshotProfileMismatch;
        const selected = try self.allocator.create(music.MusicResidentSnapshotV1);
        selected.length = @intCast(bytes.len);
        @memcpy(selected.bytes[0..bytes.len], bytes);
        if (self.selected) |old| self.allocator.destroy(old);
        self.selected = selected;
        var digest: [32]u8 = undefined;
        Sha.hash(bytes, &digest, .{});
        self.selected_hash = digest;
        self.selected_bank = decoded.header.bank_content_hash;
        self.selected_profile = profile;
        self.selected_origin = origin;
        self.request_accepted = null;
        self.request_terminal = null;
        self.last_restored = null;
        self.overwrite = null;
    }
    fn readSlot(self: *Model, io: std.Io) !struct { bytes: []u8, stat: std.Io.File.Stat, hash: [32]u8 } {
        const file = try self.root.openFile(io, filename, .{ .allow_directory = false, .follow_symlinks = false, .resolve_beneath = true });
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file) return error.UnsafeResidentSlot;
        var reader = file.reader(io, &.{});
        const bytes = try reader.interface.allocRemaining(self.allocator, .limited(music.ResidentStateCodecV1.capacity + 1));
        errdefer self.allocator.free(bytes);
        if (bytes.len > music.ResidentStateCodecV1.capacity) return error.InvalidSnapshot;
        var digest: [32]u8 = undefined;
        Sha.hash(bytes, &digest, .{});
        return .{ .bytes = bytes, .stat = stat, .hash = digest };
    }
    fn load(self: *Model, io: std.Io) !void {
        _ = try self.document();
        const slot = try self.readSlot(io);
        defer self.allocator.free(slot.bytes);
        try self.select(slot.bytes, .loaded);
    }
    fn save(self: *Model, io: std.Io) !void {
        _ = try self.document();
        const selected = self.selected orelse return error.NoResidentSnapshot;
        try self.selectionMatchesProfile();
        const existing = self.readSlot(io) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        defer if (existing) |value| self.allocator.free(value.bytes);
        if (existing) |value| {
            if (self.overwrite) |expected| {
                if (!(expected.stat.inode == value.stat.inode and expected.stat.size == value.stat.size and std.meta.eql(expected.stat.mtime, value.stat.mtime) and std.meta.eql(expected.stat.ctime, value.stat.ctime)) or !std.mem.eql(u8, &expected.hash, &value.hash)) {
                    self.overwrite = null;
                    return error.ResidentSlotChanged;
                }
            } else {
                self.overwrite = .{ .stat = value.stat, .hash = value.hash };
                return error.ConfirmResidentOverwrite;
            }
        } else if (self.overwrite != null) {
            self.overwrite = null;
            return error.ResidentSlotChanged;
        }
        var atomic = try self.root.createFileAtomic(io, filename, .{ .replace = existing != null });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, selected.slice());
        try atomic.file.sync(io);
        if (existing != null) try atomic.replace(io) else try atomic.link(io);
        self.overwrite = null;
    }
    fn selectionMatchesProfile(self: *const Model) !void {
        const profile = self.selected_profile orelse return error.NoResidentSnapshot;
        if (profile != self.snapshot_profile) return error.SnapshotProfileMismatch;
        if (self.session) |session| if (profile != session.owned_config.value.snapshot_profile) return error.SnapshotProfileMismatch;
    }
    pub fn profileLabel(self: *const Model) []const u8 {
        return if (self.snapshot_profile == .stream_direct_v1) "Stream v1" else "Resident";
    }
    pub fn streamedFillLabel(self: *const Model) []const u8 {
        return if (self.streamed_fill_mode == .rolling_high_watermark) "Rolling" else "Full span";
    }
    pub fn sourceModeLabel(self: *const Model) []const u8 {
        return if (self.source_mode == .stream_reload_v2) "Stream V2" else "Legacy V1";
    }
    /// Session.close normally discards request receipts. Preserve the real
    /// context/seek terminal first, including execution that won before Close,
    /// and keep seek's transient retirement owner through bounded shutdown.
    fn drainRequestsForClose(self: *Model) !void {
        if (self.context_ticket == null and self.seek_ticket == null) return;
        const session = self.session orelse return error.ResidentSessionUnavailable;
        if (session.close_phase != .active and session.close_phase != .shutdown) return if (self.seek_ticket != null) error.SeekReceiptMissing else error.ContextReceiptMissing;
        session.close_phase = .shutdown;
        try self.collectReceipts();
        var pcm: [runtime.quantum_frames * 2]f32 = undefined;
        for (0..runtime.max_cleanup_steps) |_| {
            if (self.context_ticket == null and self.seek_ticket == null) return;
            session.owner.shutdown() catch |err| {
                // Shutdown may have emitted the real rejection before another
                // cleanup step failed. Preserve it and keep this owner on retry.
                try self.collectReceipts();
                if (err != error.CommandQueueFull) return err;
            };
            try self.collectReceipts();
            if (self.context_ticket == null and self.seek_ticket == null) return;
            for (0..runtime.max_worker_steps) |_| if (!try session.owner.workerOneV1()) break;
            session.control_tick_calls += 1;
            _ = session.owner.controlTickV1(audio.runtime.max_control_drain) catch |err| {
                try self.collectReceipts();
                return err;
            };
            try self.collectReceipts();
            if (self.context_ticket == null and self.seek_ticket == null) return;
            try session.backend.adapter.renderChecked(&pcm, runtime.quantum_frames);
        }
        return error.DrainPending;
    }
    pub fn close(self: *Model) !void {
        self.overwrite = null;
        self.close_requested = true;
        self.phase = .closing;
        if (self.session) |session| {
            // The transaction retains its ticket while closing, but a completed
            // acknowledgement must never be cancelled, polled or acked again.
            if (session.close_phase == .active and self.reload != null) {
                if (!self.reload.?.acknowledged) {
                    try session.owner.cancelReloadV1(self.reload.?.ticket);
                    self.cancelled = true;
                }
                for (0..runtime.max_cleanup_steps) |_| {
                    if (!self.reload.?.acknowledged) try self.pump();
                    self.collectReload() catch |err| {
                        if (err != error.ReloadFailed or self.reload != null) return err;
                    };
                    if (self.reload == null) break;
                }
                if (self.reload != null) return error.DrainPending;
            }
            // No destructive teardown may discard this request's evidence.
            // A failure retains Session and exact ticket custody for next Close.
            try self.drainRequestsForClose();
            self.last_close = session.close() catch |err| {
                self.last_error = err;
                return err;
            };
            // Session is dead. Later Record releases can still fail and must
            // leave their cleanup owner reachable without this stale pointer.
            self.session = null;
        }
        if (self.reload != null or self.context_ticket != null or self.seek_ticket != null) return error.ResidentCleanupPending;
        for (self.catalogs) |entry| if (entry) |record| try record.releaseProviderV2(&self.released_v2);
        self.interrupted_ticket = null;
        self.clearCatalogs();
        self.close_requested = false;
        self.phase = .closed;
    }
    pub fn row(self: *const Model, index: usize, buffer: []u8) ![]const u8 {
        return switch (index) {
            0 => std.fmt.bufPrint(buffer, "Offline {s}; Stop = emergency ramp", .{self.profileLabel()}),
            1 => std.fmt.bufPrint(buffer, "Session: {s}; saved slot in project", .{@tagName(self.phase)}),
            2 => if (self.identity) |identity| std.fmt.bufPrint(buffer, "Bank {x} rev {d}", .{ identity.artifact_hash[0..6], identity.revision }) else "Validate, select state, Open",
            3 => if (self.last_error) |err| @errorName(err) else if (self.identity != null) blk: {
                const session = self.session orelse break :blk "No active session";
                if (session.close_phase != .active or self.close_requested) break :blk "Closing; cleanup owner retained";
                if (!(self.draftMatchesActive() catch |err| break :blk @errorName(err))) break :blk "Draft differs; active bank stays independent";
                const status = session.owner.snapshotV1() catch |err| break :blk @errorName(err);
                break :blk std.fmt.bufPrint(buffer, "Legacy={}; drops={d}; no replay", .{ status.complete, status.dropped_observations });
            } else "No device / graph / full replay",
            4 => if (self.selected) |selected| std.fmt.bufPrint(buffer, "{s}: {d} bytes {x}", .{ @tagName(self.selected_origin), selected.length, self.selected_hash.?[0..4] }) else "No selected snapshot; Load is explicit",
            5 => if (self.reload) |transaction| blk: {
                const operation = if (transaction.rollback) "Rollback" else "Publish";
                if (transaction.acknowledged) break :blk std.fmt.bufPrint(buffer, "{s} finalizing", .{operation});
                if (self.last_reload) |result| switch (result) {
                    .activated => break :blk "Activated; awaiting ack",
                    .unchanged => break :blk std.fmt.bufPrint(buffer, "{s} unchanged; awaiting ack", .{operation}),
                    .failed => break :blk std.fmt.bufPrint(buffer, "{s} failed; awaiting ack", .{operation}),
                    .pending => {},
                };
                break :blk std.fmt.bufPrint(buffer, "{s} pending", .{operation});
            } else if (self.seek_ticket) |ticket| blk: {
                if (self.request_terminal) |receipt| switch (receipt.event.terminal) {
                    .executed => |phase| break :blk std.fmt.bufPrint(buffer, "Seek executed: frame {d}; draining", .{phase.effective_frame}),
                    .rejected => |reason| break :blk std.fmt.bufPrint(buffer, "Seek rejected: {s}; draining", .{@tagName(reason)}),
                    else => {},
                };
                break :blk std.fmt.bufPrint(buffer, "Seek pending: request {d}", .{ticket.request_id});
            } else if (self.context_ticket) |ticket| std.fmt.bufPrint(buffer, "Context pending: request {d}", .{ticket.request_id}) else if (self.request_terminal) |receipt| blk: {
                break :blk switch (receipt.event.terminal) {
                    .executed => |phase| std.fmt.bufPrint(buffer, "{s} executed: frame {d}", .{ @tagName(self.request_kind), phase.effective_frame }),
                    .unchanged => std.fmt.bufPrint(buffer, "{s} unchanged (real receipt)", .{@tagName(self.request_kind)}),
                    .cancelled_before_entry => "Cancelled before entry (real receipt)",
                    .control_applied => |at| std.fmt.bufPrint(buffer, "Control applied: tick {d}, frame {d}, input {d}", .{ at.control_tick, at.render_frame, at.input_order }),
                    .rejected => |reason| std.fmt.bufPrint(buffer, "{s} rejected: {s}", .{ @tagName(self.request_kind), @tagName(reason) }),
                };
            } else if (if (self.reload_result_visible) self.last_reload else null) |result| switch (result) {
                .activated => |value| std.fmt.bufPrint(buffer, "Activated generation {d}: real frame {d}", .{ value.bank.asset_generation, value.phase.effective_frame }),
                .unchanged => "Reload unchanged (real receipt)",
                .failed => |reason| std.fmt.bufPrint(buffer, "Reload result: {s}", .{@tagName(reason)}),
                .pending => "Reload pending",
            } else if (self.last_restored) |receipt| std.fmt.bufPrint(buffer, "Restored: real frame {d}", .{receipt.effective_frame}) else if (self.cancelled and self.failure_reason == .cancelled) (if (self.cancelled_restore) "Restore cancelled; real terminal drained" else "Capture cancelled; acknowledgement drains") else if (self.failure_reason) |reason| std.fmt.bufPrint(buffer, "Runtime failure: {s}", .{@tagName(reason)}) else if (self.cancelled) "Cancel requested; real outcome pending" else "Restore waits for executed receipt",
            6 => if (self.selected_bank) |bank| std.fmt.bufPrint(buffer, "Snapshot {s} bank {x}", .{ @tagName(self.selected_profile.?), bank[0..6] }) else "Explicit bounded snapshot profile",
            7 => if (self.overwrite != null) "Save again to replace; Cancel keeps file" else "Source / fills: new session",
            else => "",
        };
    }
};
