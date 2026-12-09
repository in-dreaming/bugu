//! Actual UI event -> transactional text buffer -> revision-bound document path.
//! The document and shared compiler remain the only source/validation authority.
const std = @import("std");
const ui = @import("sme-ui");
const work = @import("sme-author-workspace");
const layout_mod = @import("layout.zig");
const Widget = layout_mod.Widget;
const inspector_mod = @import("inspector.zig");
const preview_mod = @import("preview.zig");
const profile_mod = @import("profile.zig");
const field_mod = @import("field_edit.zig");
const resident_mod = @import("resident_state.zig");
const live_mod = @import("live_session.zig");
const live_owner = @import("sme-author-live-owner");
pub const SessionMode = enum { offline, live };
const recovery_mod = @import("recovery_coordinator.zig");
pub const text_capacity = ui.profile.document_bytes;
pub const Buffer = ui.text.Buffer(text_capacity);
pub const Action = enum { validate, save, undo, redo, close, cancel_close, discard_close, inspect_previous, inspect_next, inspect_page, preview_render, preview_retry_cleanup, preview_clear, profile_layer, profile_parameter, profile_bind, profile_sampling, profile_sfx, profile_reset, recovery_restore, recovery_keep, recovery_discard, field_gain, field_required, field_drop_rank, field_apply, field_cancel, field_previous, field_next, resident_open, resident_step, resident_capture, resident_cancel, resident_load, resident_restore, resident_save, resident_close, resident_set_state, resident_stop, resident_profile, resident_streamed_fills, resident_publish, resident_rollback, field_clear, state_new, state_delete, resident_source_mode, resident_set_context, resident_seek_preview, resident_session_mode, live_open, live_play, live_stop, live_close };
pub const Status = union(enum) { ready, changed, validated: work.document.Receipt, saved: work.document.Receipt, failed: anyerror, cancelled, closed };
pub const Controller = struct {
    workspace: *work.Workspace,
    document_id: work.document.DocumentId,
    revision: work.document.Revision,
    buffer: Buffer = .{},
    dispatcher: ui.dispatch.Dispatcher,
    layout: layout_mod.Layout,
    registry: layout_mod.Registry = .{},
    inspector: ?*inspector_mod.Model = null,
    preview: ?*preview_mod.Model = null,
    recovery: ?*recovery_mod.Model = null,
    resident: ?*resident_mod.Model = null,
    /// BankRef contexts are Model-local; each attachment also needs an identity
    /// that cannot be reused by another Model, even at the same address.
    resident_attachment_epoch: u64 = 0,
    preview_attachment_epoch: u64 = 0,
    live: ?*live_mod.Model = null,
    live_attachment_epoch: u64 = 0,
    session_mode: SessionMode = .offline,
    mode_epoch: u64 = 1,
    audio_press: ?struct { action: Action, binding: AuditionBinding } = null,
    pending_exit: ?enum { clean, discard } = null,
    resident_render_suspended: bool = false,
    field_editor: field_mod.Model = .{},
    field_render_suspended: bool = false,
    /// Source/history already committed; only inspector selection is pending.
    inspection_pending: ?anyerror = null,
    profile_selection: profile_mod.Selection = .{},
    scroll: ui.widgets.Scroll = .{},
    pressed: ?u64 = null,
    modal_close: bool = false,
    quit_requested: bool = false,
    requested: ?struct { action: Action, revision: work.document.Revision, preview_state: ?preview_mod.StateId = null, preview_config_revision: u64 = 0, preview_frames: u32 = 0, publish_artifact: ?[32]u8 = null, rollback_generation: ?u64 = null, reload_source: ?resident_mod.music.MusicBankRefV1 = null, source_mode: ?resident_mod.SourceMode = null, expected_source_mode: ?resident_mod.SourceMode = null, context: ?ContextRequest = null, seek: ?SeekRequest = null, audition: ?AuditionBinding = null, live_open: ?live_mod.OpenIdentity = null } = null,
    status: Status = .ready,
    last_outcome: ui.dispatch.Outcome = .ignored,

    /// Model pointers in a queued/pressed binding are identity values only.
    /// validateAudition compares the current attachment before dereferencing it.
    pub const AuditionBinding = struct {
        mode: SessionMode,
        mode_epoch: u64,
        resident: ?*resident_mod.Model,
        resident_epoch: u64,
        resident_session: ?*resident_mod.runtime.Session,
        resident_generation: u64,
        preview: ?*preview_mod.Model,
        preview_epoch: u64,
        preview_generation: u64,
        live: ?*live_mod.Model,
        live_epoch: u64,
        live_closed_epoch: u64,
        live_identity: ?live_owner.Identity,
    };

    const ContextRequest = struct {
        key: resident_mod.music.MusicContextId,
        value: resident_mod.music.MusicContextValue,
        bank: resident_mod.music.MusicBankRefV1,
        /// An identity comparison only; dispatch never dereferences this copy.
        model: *resident_mod.Model,
        attachment_epoch: u64,
    };
    const SeekRequest = struct {
        segment: resident_mod.music.SegmentId,
        target: resident_mod.SeekTarget,
        bank: resident_mod.music.MusicBankRefV1,
        /// Identity only; a detached Model is never dereferenced at dispatch.
        model: *resident_mod.Model,
        attachment_epoch: u64,
    };

    pub fn init(workspace: *work.Workspace, id: work.document.DocumentId, window: u32, width: f32, height: f32) !Controller {
        const doc = try workspace.get(id);
        var self: Controller = .{ .workspace = workspace, .document_id = id, .revision = doc.revision, .dispatcher = try ui.dispatch.Dispatcher.init(window), .layout = try layout_mod.Layout.init(width, height) };
        try self.buffer.set(doc.source());
        try self.refreshRegistry();
        return self;
    }
    /// The host retains and disposes this owner before destroying Workspace.
    pub fn attachInspector(self: *Controller, inspector: *inspector_mod.Model) !void {
        self.inspector = inspector;
        self.layout = self.layout.withInspector(true);
        inspector.refresh(try self.document());
        try self.refreshRegistry();
    }
    /// Separately owned from Workspace/Inspector so a retained runtime cleanup
    /// never borrows a model destroyed during native-window teardown.
    pub fn attachPreview(self: *Controller, preview: *preview_mod.Model) !void {
        if (self.inspector == null) return error.InspectorUnavailable;
        const epoch = try std.math.add(u64, self.preview_attachment_epoch, 1);
        self.retireAudioInput();
        self.preview = preview;
        self.preview_attachment_epoch = epoch;
        self.layout = self.layout.withPreview(true);
        try self.refreshRegistry();
    }
    pub fn attachResident(self: *Controller, model: *resident_mod.Model) !void {
        if (self.inspector == null) return error.InspectorUnavailable;
        if (!model.matches(self.workspace, self.document_id)) return error.ResidentDocumentMismatch;
        const epoch = try std.math.add(u64, self.resident_attachment_epoch, 1);
        self.retireAudioInput();
        self.resident = model;
        self.resident_attachment_epoch = epoch;
        try self.refreshRegistry();
    }
    /// A live owner is independent of editor lifetime, but may only enter or
    /// leave a Controller while it has no retained Host cleanup obligation.
    pub fn attachLive(self: *Controller, model: ?*live_mod.Model) !void {
        if (self.live) |old| if (!old.fullyClosed()) return error.LiveCleanupPending;
        if (model) |next| if (!next.fullyClosed()) return error.LiveCleanupPending;
        const epoch = try std.math.add(u64, self.live_attachment_epoch, 1);
        self.retireAudioInput();
        self.live = model;
        self.live_attachment_epoch = epoch;
        try self.refreshRegistry();
    }
    pub fn offlineAudioAllowed(self: *const Controller) bool {
        return self.session_mode == .offline and (if (self.live) |model| model.fullyClosed() else true);
    }
    fn requireOfflineAudio(self: *const Controller) !void {
        if (!self.offlineAudioAllowed()) return error.OfflineAudioUnavailable;
    }
    pub fn canSwitchSessionMode(self: *const Controller) bool {
        if (self.pending_exit != null or self.modalActive()) return false;
        if (self.requested) |request| if (isAudioAction(request.action)) return false;
        if (self.live) |model| if (!model.fullyClosed()) return false;
        if (self.resident) |model| if (!model.fullyClosed()) return false;
        if (self.preview) |model| if (model.cleanupPending()) return false;
        return true;
    }
    pub fn setSessionMode(self: *Controller, mode: SessionMode) !void {
        if (mode == self.session_mode) return;
        if (!self.canSwitchSessionMode()) return error.SessionModeLocked;
        if (mode == .live and self.live == null) return error.LiveUnavailable;
        const epoch = try std.math.add(u64, self.mode_epoch, 1);
        self.retireAudioInput();
        self.session_mode = mode;
        self.mode_epoch = epoch;
        try self.refreshRegistry();
    }
    fn captureAudition(self: *const Controller) AuditionBinding {
        return .{
            .mode = self.session_mode,
            .mode_epoch = self.mode_epoch,
            .resident = self.resident,
            .resident_epoch = self.resident_attachment_epoch,
            .resident_session = if (self.resident) |model| model.session else null,
            .resident_generation = if (self.resident) |model| model.next_context else 0,
            .preview = self.preview,
            .preview_epoch = self.preview_attachment_epoch,
            .preview_generation = if (self.preview) |model| model.next_request_id else 0,
            .live = self.live,
            .live_epoch = self.live_attachment_epoch,
            .live_closed_epoch = if (self.live) |model| model.closed_epoch else 0,
            .live_identity = if (self.live) |model| (if (!model.fullyClosed()) model.identity else null) else null,
        };
    }
    fn validateAudition(self: *const Controller, action_value: Action, binding: AuditionBinding) !void {
        if (binding.mode != self.session_mode or binding.mode_epoch != self.mode_epoch) return error.StaleSessionMode;
        if (isLiveAction(action_value) or action_value == .resident_session_mode) {
            if (self.live != binding.live or self.live_attachment_epoch != binding.live_epoch) return error.StaleLiveAttachment;
            if (self.live) |model| {
                if (model.closed_epoch != binding.live_closed_epoch) return error.StaleLiveOpen;
                const identity = if (!model.fullyClosed()) model.identity else null;
                if (!std.meta.eql(identity, binding.live_identity)) return error.StaleLiveIdentity;
            }
        }
        if (isResidentAction(action_value)) {
            try self.requireOfflineAudio();
            if (self.resident != binding.resident or self.resident_attachment_epoch != binding.resident_epoch) return error.StaleResidentAttachment;
            if (self.resident) |model| if (model.session != binding.resident_session or model.next_context != binding.resident_generation) return error.StaleResidentGeneration;
        } else if (isOfflineAudioAction(action_value)) {
            try self.requireOfflineAudio();
            if (self.preview != binding.preview or self.preview_attachment_epoch != binding.preview_epoch) return error.StalePreviewAttachment;
            if (self.preview) |model| if (model.next_request_id != binding.preview_generation) return error.StalePreviewGeneration;
        }
    }
    fn retireAudioInput(self: *Controller) void {
        self.audio_press = null;
        if (self.pressed) |id| if (self.actionFor(id)) |value| if (isAudioAction(value) or value == .resident_session_mode) {
            self.pressed = null;
        };
        if (self.dispatcher.focused) |id| if (self.actionFor(id)) |value| if (isAudioAction(value) or value == .resident_session_mode) {
            _ = self.dispatcher.focus(null);
        };
    }
    fn stampAudioPress(self: *Controller, id: ?u64) void {
        self.audio_press = null;
        if (id) |widget| if (self.actionFor(widget)) |value| if (isAudioAction(value) or value == .resident_session_mode) {
            self.audio_press = .{ .action = value, .binding = self.captureAudition() };
        };
    }
    /// The same mask drives both drawing and hit registration. Offline retains
    /// its historical controls; live exposes only its narrow launch lifecycle.
    pub fn residentEnabledMask(self: *const Controller) [layout_mod.resident_widgets.len]bool {
        var enabled: [layout_mod.resident_widgets.len]bool = @splat(false);
        for (layout_mod.resident_widgets, 0..) |widget, index| {
            if (widget == .resident_session_mode) {
                enabled[index] = !self.dispatcher.faulted and self.canSwitchSessionMode() and self.live != null;
            } else if (self.session_mode == .live) {
                const model = self.live orelse continue;
                enabled[index] = switch (widget) {
                    .resident_open => !self.dispatcher.faulted and self.requested == null and model.fullyClosed() and self.pending_exit == null and self.liveOpenAvailable(),
                    .resident_set_state => !self.dispatcher.faulted and self.requested == null and model.canPlay(),
                    .resident_stop => !self.dispatcher.faulted and self.requested == null and model.canStop(),
                    .resident_close => !model.fullyClosed() or self.hasQueuedLiveOpen(),
                    else => false,
                };
            } else enabled[index] = self.offlineAudioAllowed() and !self.dispatcher.faulted;
        }
        return enabled;
    }
    fn hasQueuedLiveOpen(self: *const Controller) bool {
        return if (self.requested) |request| request.action == .live_open else false;
    }
    fn liveOpenAvailable(self: *const Controller) bool {
        const model = self.live orelse return false;
        if (!model.fullyClosed() or model.epoch_exhausted or model.closed_epoch == 0) return false;
        const inspector = self.inspector orelse return false;
        const doc = self.document() catch return false;
        const product = if (inspector.product) |*value| value else return false;
        // This advisory display check must not rehash the potentially large
        // compiled bank every frame. Open capture and dispatch authenticate it.
        if (!product.current(doc) or product.product.bytes == null or product.product.artifact_hash == null) return false;
        const state = preview_mod.Model.selectedState(inspector, doc) catch return false;
        return state.isValid();
    }
    pub fn residentControlLabel(self: *const Controller, widget: Widget, buffer: []u8) ![]const u8 {
        const resident = self.resident;
        return switch (widget) {
            .resident_open => "Open",
            .resident_step => "Step",
            .resident_capture => "Capture",
            .resident_cancel => "Cancel",
            .resident_load => "Load",
            .resident_restore => "Restore",
            .resident_save => if (resident != null and resident.?.overwrite != null) "Replace?" else "Save",
            .resident_close => "Close",
            .resident_set_state => if (self.session_mode == .live) "Play" else "Set state",
            .resident_stop => "Stop ramp",
            .resident_profile => if (resident) |model| model.profileLabel() else "Profile",
            .resident_streamed_fills => if (resident) |model| model.streamedFillLabel() else "Fills",
            .resident_source_mode => if (resident) |model| std.fmt.bufPrint(buffer, "Source: {s}", .{model.sourceModeLabel()}) else "Source",
            .resident_publish => "Publish",
            .resident_rollback => "Rollback",
            .resident_session_mode => if (self.session_mode == .live) "Session: Live" else "Session: Offline",
            else => error.InvalidOperation,
        };
    }
    pub fn residentRow(self: *const Controller, index: usize, buffer: []u8) ![]const u8 {
        if (index == 5) if (self.residentRequestLabel()) |label| return label;
        if (self.session_mode == .live) return if (self.live) |model| model.row(index, buffer) else "Live owner unavailable";
        return if (self.resident) |model| model.row(index, buffer) else "Offline owner unavailable";
    }
    pub fn tickLive(self: *Controller) !void {
        if (self.live) |model| {
            const was_retained = !model.fullyClosed();
            model.tick() catch |err| {
                self.status = .{ .failed = err };
                return err;
            };
            if (was_retained and model.fullyClosed()) self.retireAudioInput();
        }
        if (self.pending_exit) |intent| try self.finishClose(intent == .discard);
    }
    /// Host-only typed input. The active catalog, not a newer inspector draft,
    /// declares this key and value. No input text or draft initial is borrowed.
    pub fn requestResidentContext(self: *Controller, key: resident_mod.music.MusicContextId, value: resident_mod.music.MusicContextValue) !void {
        try self.requireOfflineAudio();
        if (self.requested != null) return error.OperationPending;
        if (self.modalActive()) return error.ModalCapture;
        if (!self.dispatcher.shortcutsAllowed()) return error.CompositionActive;
        const model = self.resident orelse return error.ResidentUnavailable;
        const bank = try model.validateContext(key, value);
        self.requested = .{
            .audition = self.captureAudition(),
            .action = .resident_set_context,
            .revision = self.revision,
            .context = .{ .key = key, .value = value, .bank = bank, .model = model, .attachment_epoch = self.resident_attachment_epoch },
        };
    }
    /// Explicit host-only exact-frame/cue audition. Capture the active runtime
    /// bank and attachment identity; no draft or panel value implies a target.
    pub fn requestResidentSeek(self: *Controller, segment: resident_mod.music.SegmentId, target: resident_mod.SeekTarget) !void {
        try self.requireOfflineAudio();
        if (self.requested != null) return error.OperationPending;
        if (self.modalActive()) return error.ModalCapture;
        if (!self.dispatcher.shortcutsAllowed()) return error.CompositionActive;
        const model = self.resident orelse return error.ResidentUnavailable;
        const bank = try model.validateSeek(segment, target);
        self.requested = .{
            .audition = self.captureAudition(),
            .action = .resident_seek_preview,
            .revision = self.revision,
            .seek = .{ .segment = segment, .target = target, .bank = bank, .model = model, .attachment_epoch = self.resident_attachment_epoch },
        };
    }
    pub fn residentPage(self: *const Controller) bool {
        return (self.resident != null or self.live != null) and self.inspector != null and self.inspector.?.page == .resident;
    }
    /// Text shown by the real resident frame, using the selected authored row.
    /// Admission separately resolves this identity in the held compiled bank.
    pub fn residentStateLabel(self: *const Controller, buffer: []u8) ![]const u8 {
        if (self.session_mode == .live) if (self.live) |live| if (live.identity) |identity| {
            return std.fmt.bufPrint(buffer, "Frozen state: {x}", .{@intFromEnum(identity.state)});
        };
        const model = self.inspector orelse return "Select State after Validate";
        const parsed = if (model.parsed) |*value| value else return "Select State after Validate";
        const authors = parsed.sourceAST().authors;
        if (model.selected >= authors.len or authors[model.selected].table != .states) return "Select State with Previous / Next";
        return std.fmt.bufPrint(buffer, "State: {s}", .{authors[model.selected].id});
    }
    pub fn residentRequestLabel(self: *const Controller) ?[]const u8 {
        const requested = self.requested orelse return null;
        return switch (requested.action) {
            .live_open => "Open queued",
            .live_play => "Play awaiting submission",
            .live_stop => "Stop awaiting submission",
            .resident_set_context => "Context change queued",
            .resident_seek_preview => "Seek queued",
            .resident_source_mode => "Source change queued",
            .resident_publish => "Publish queued",
            .resident_rollback => "Rollback queued",
            else => null,
        };
    }
    pub fn tickResident(self: *Controller) !void {
        if (!self.offlineAudioAllowed()) return;
        if (self.resident) |model| model.tick() catch |err| {
            model.last_error = err;
            self.status = .{ .failed = err };
            return err;
        };
    }
    pub fn attachRecovery(self: *Controller, recovery: *recovery_mod.Model) !void {
        if (!recovery.matches(self.workspace, self.document_id)) return error.RecoveryDocumentMismatch;
        if (self.requested != null) return error.OperationPending;
        self.recovery = recovery;
        if (self.recoveryPending()) {
            _ = self.dispatcher.stopSession();
            _ = self.dispatcher.focus(@intFromEnum(Widget.recovery_keep));
        }
        try self.refreshRegistry();
    }
    pub fn recoveryPending(self: *const Controller) bool {
        return if (self.recovery) |model| model.pendingChoice() else false;
    }
    pub fn modalActive(self: *const Controller) bool {
        return self.modal_close or self.recoveryPending();
    }
    fn refreshRegistry(self: *Controller) !void {
        if (self.recoveryPending() and !self.modal_close) try self.layout.recoveryRegistry(&self.registry) else try (if (self.residentPage() or !self.offlineAudioAllowed()) self.layout.withPreview(false) else self.layout).registry(self.modal_close, &self.registry);
        if (!self.modalActive() and self.residentPage() and !self.resident_render_suspended) try self.layout.addResidentEnabled(&self.registry, self.residentEnabledMask());
        if (!self.modalActive() and !self.field_render_suspended) if (self.inspector) |model| if (field_mod.Model.available(model, try self.document())) {
            const state_draft = self.field_editor.active and self.field_editor.mode != .field;
            try self.layout.addFields(&self.registry, self.field_editor.active, if (state_draft) @splat(false) else field_mod.visibleMask(model), field_mod.pageCount(model) > 1, self.field_editor.canClear(), self.field_editor.mode != .delete_state);
            if (field_mod.Model.stateAvailable(model, try self.document())) try self.layout.addStates(&self.registry);
        };
        if (self.pressed) |pressed| if (pressed == @intFromEnum(Widget.state_new) or pressed == @intFromEnum(Widget.state_delete)) {
            const visible = for (self.registry.nodes[0..self.registry.len]) |node| {
                if (node.id == pressed) break true;
            } else false;
            if (!visible) self.pressed = null;
        };
        // A removed Resident control cannot retain a press/focus across a
        // hidden page, resize, modal, or incomplete frame and activate later.
        for (layout_mod.resident_widgets) |widget| {
            const id = @intFromEnum(widget);
            if (self.pressed != id and self.dispatcher.focused != id) continue;
            const visible = for (self.registry.nodes[0..self.registry.len]) |node| {
                if (node.id == id) break true;
            } else false;
            if (!visible) {
                if (self.pressed == id) self.pressed = null;
                if (self.dispatcher.focused == id) _ = self.dispatcher.focus(null);
            }
        }
    }
    /// Reconcile outside edits/navigation before accepting events or rendering.
    pub fn syncInspectorControls(self: *Controller) !void {
        const doc = try self.document();
        if (self.inspector) |model| {
            model.refresh(doc);
            if (!model.inspectionPending()) self.inspection_pending = null;
            model.field_page = @min(model.field_page, field_mod.pageCount(model) -| 1);
            if (self.field_editor.active and (!self.field_editor.current(model, doc) or !self.layout.fieldsFit() or self.modalActive() or self.field_render_suspended or (self.field_editor.mode != .field and !self.layout.statesFit()))) self.cancelField();
        } else self.cancelField();
        try self.refreshRegistry();
    }
    fn retireFieldPress(self: *Controller) void {
        const pressed = self.pressed orelse return;
        if (pressed == @intFromEnum(Widget.field_clear) or pressed == @intFromEnum(Widget.field_apply) or pressed == @intFromEnum(Widget.state_new) or pressed == @intFromEnum(Widget.state_delete)) self.pressed = null;
    }
    fn cancelField(self: *Controller) void {
        self.retireFieldPress();
        self.field_editor.cancel();
        if (self.dispatcher.focused == @intFromEnum(Widget.field_value) or self.dispatcher.focused == @intFromEnum(Widget.field_apply) or self.dispatcher.focused == @intFromEnum(Widget.field_cancel) or self.dispatcher.focused == @intFromEnum(Widget.field_clear)) _ = self.dispatcher.focus(null);
    }
    /// The native adapter may start a verified session for either owned editor.
    pub fn textWidget(self: *const Controller) ?u64 {
        if (self.modalActive() or self.dispatcher.faulted) return null;
        const focused = self.dispatcher.focused orelse return null;
        if (focused == @intFromEnum(Widget.source)) return focused;
        if (focused == @intFromEnum(Widget.field_value) and self.field_editor.active and self.field_editor.mode != .delete_state and self.layout.fieldsFit() and !self.field_render_suspended) return focused;
        return null;
    }
    pub fn textSelection(self: *const Controller) ui.text.Selection {
        return if (self.dispatcher.focused == @intFromEnum(Widget.field_value)) self.field_editor.editor.buffer.selection else self.buffer.selection;
    }
    pub fn setTextSelection(self: *Controller, selection: ui.text.Selection) !void {
        if (self.textWidget() == null) return error.InvalidFocus;
        if (self.dispatcher.focused == @intFromEnum(Widget.field_value)) try self.field_editor.editor.buffer.setSelection(selection) else try self.buffer.setSelection(selection);
    }
    pub fn copyText(self: *const Controller, scratch: []u8) ![]const u8 {
        if (self.textWidget() == null) return error.InvalidFocus;
        return if (self.dispatcher.focused == @intFromEnum(Widget.field_value)) self.field_editor.editor.buffer.copy(scratch) else self.buffer.copy(scratch);
    }
    pub fn document(self: *const Controller) !*work.Document {
        return self.workspace.get(self.document_id);
    }
    pub fn focusSource(self: *Controller) void {
        if (!self.modalActive() and !self.dispatcher.faulted) _ = self.dispatcher.focus(@intFromEnum(Widget.source));
    }
    fn checkRevision(self: *Controller) !void {
        if ((try self.document()).revision != self.revision) return error.StaleRevision;
    }
    fn commitBuffer(self: *Controller, candidate: *const Buffer) !void {
        const doc = try self.document();
        if (try doc.replace(self.revision, candidate.bytes())) self.status = .changed;
        self.revision = doc.revision;
        self.buffer = candidate.*;
        self.cancelField();
    }
    const Sink = struct {
        owner: *Controller,
        pub fn insert(self: *Sink, value: []const u8) !void {
            if (self.owner.textWidget() == null) return error.InvalidFocus;
            if (self.owner.dispatcher.focused == @intFromEnum(Widget.field_value)) {
                // Native commit is allowed while preedit exists; TextBox.command
                // deliberately guards shortcuts, so use the same buffer after
                // enforcing this editor's single-line boundary here.
                if (std.mem.indexOfAny(u8, value, "\r\n") != null) return error.SingleLine;
                try self.owner.field_editor.editor.buffer.insert(value);
                self.owner.field_editor.failure = null;
                return;
            }
            var candidate = self.owner.buffer;
            try candidate.insert(value);
            try self.owner.commitBuffer(&candidate);
        }
    };
    /// Native identity checks are mandatory in the V3 host BEFORE this dispatcher.
    /// Pure unit tests inject events explicitly and do not certify native input.
    pub fn handle(self: *Controller, event: *const ui.input.Event) !void {
        try self.syncInspectorControls();
        if (self.dispatcher.faulted) return self.handleFaultControl(event);
        var sink: Sink = .{ .owner = self };
        const was_focused = self.dispatcher.window_focused;
        self.last_outcome = .ignored;
        const outcome = try self.dispatcher.dispatch(event, &sink);
        self.last_outcome = outcome;
        if (outcome == .ignored) return;
        if (outcome == .shortcut_suppressed) {
            if (event.payload == .key and event.payload.key.down and event.payload.key.scan == 41) _ = self.dispatcher.cancelComposition();
            return;
        }
        switch (event.payload) {
            .focus => |focused| if (!focused) {
                self.pressed = null;
            },
            .close => {
                // Keep the window alive while the application asks about dirty work.
                self.dispatcher.alive = true;
                self.dispatcher.window_focused = was_focused;
                try self.action(.close);
            },
            .resize => |size| {
                self.layout = (layout_mod.Layout.init(size.x, size.y) catch return).withInspector(self.inspector != null).withPreview(self.preview != null);
                try self.syncInspectorControls();
            },
            .pointer_down => |mouse| {
                if (mouse.button != 1 or !self.dispatcher.window_focused) return;
                const hit = self.registry.hit(mouse.point);
                self.pressed = hit;
                self.stampAudioPress(hit);
                _ = self.dispatcher.focus(hit);
            },
            .pointer_up => |mouse| {
                const pressed = self.pressed;
                const stamp = self.audio_press;
                self.pressed = null;
                self.audio_press = null;
                if (mouse.button != 1 or pressed == null or self.registry.hit(mouse.point) != pressed) return;
                if (pressed.? != @intFromEnum(Widget.source)) {
                    const value = self.actionFor(pressed.?) orelse return;
                    if (isAudioAction(value) or value == .resident_session_mode) {
                        const held = stamp orelse return;
                        if (held.action != value) return error.StaleSessionMode;
                        try self.validateAudition(value, held.binding);
                    }
                    try self.action(value);
                }
            },
            .wheel => |wheel| {
                if (!self.modalActive() and self.layout.source.contains(wheel.mouse)) {
                    var lines: usize = 1;
                    for (self.buffer.bytes()) |byte| if (byte == '\n') {
                        lines += 1;
                    };
                    try self.scroll.wheel(.{ .x = wheel.delta.x * 32, .y = wheel.delta.y * 32 }, .{ .x = 32768, .y = @as(f32, @floatFromInt(lines)) * 26 }, .{ .x = self.layout.source.w, .y = self.layout.source.h });
                }
            },
            .key => |key| {
                if (!key.down or !self.dispatcher.window_focused) return;
                if (key.scan == 43) {
                    _ = self.dispatcher.focus(self.registry.nextFocus(self.dispatcher.focused, key.modifiers.shift));
                    return;
                }
                if (self.recoveryPending() and !self.modal_close) {
                    if (key.scan == 41) try self.action(.recovery_keep) else if (key.scan == 40 and !key.repeat) try self.action(self.actionFor(self.dispatcher.focused orelse return) orelse return);
                    return;
                }
                if (self.modal_close) {
                    if (key.scan == 41) try self.action(.cancel_close) else if (key.scan == 40 and !key.repeat) try self.action(self.actionFor(self.dispatcher.focused orelse return) orelse return);
                    return;
                }
                if (key.modifiers.ctrl or key.modifiers.gui) {
                    if (key.repeat) return;
                    switch (key.scan) {
                        22 => try self.action(.save), // physical S
                        21 => try self.action(.validate), // physical R
                        29 => try self.action(if (key.modifiers.shift) .redo else .undo),
                        28 => try self.action(.redo),
                        4 => if (self.textWidget() != null) {
                            if (self.dispatcher.focused == @intFromEnum(Widget.field_value)) self.field_editor.editor.buffer.selectAll() else self.buffer.selectAll();
                        },
                        else => {}, // Clipboard is handled by the platform host.
                    }
                    return;
                }
                if (key.scan == 41 and !key.repeat and self.field_editor.active and self.field_editor.mode != .field) {
                    const opener: Widget = if (self.field_editor.mode == .new_state) .state_new else .state_delete;
                    try self.action(.field_cancel);
                    // A subsequent Enter can reopen the action, never edit the
                    // source buffer or confirm the retired state transaction.
                    _ = self.dispatcher.focus(@intFromEnum(opener));
                    return;
                }
                if (self.dispatcher.focused == @intFromEnum(Widget.field_value) and self.field_editor.active) {
                    if (self.field_editor.mode == .delete_state) {
                        if (!key.repeat and key.scan == 40) try self.action(.field_apply);
                        return;
                    }
                    if (key.scan == 40 and !key.repeat) {
                        try self.action(.field_apply);
                        return;
                    }
                    if (key.scan == 41 and !key.repeat) {
                        try self.action(.field_cancel);
                        return;
                    }
                    const direction: ?ui.text.Direction = switch (key.scan) {
                        80 => .left,
                        79 => .right,
                        74 => .home,
                        77 => .end,
                        else => null,
                    };
                    if (direction) |move| try self.field_editor.editor.command(&self.dispatcher, .{ .move = .{ .direction = move, .extend = key.modifiers.shift } }) else if (key.scan == 42 or key.scan == 76) try self.field_editor.editor.command(&self.dispatcher, if (key.scan == 42) .backspace else .delete_forward);
                    return;
                }
                if (self.dispatcher.focused != @intFromEnum(Widget.source)) {
                    if (key.scan == 40 and !key.repeat) try self.action(self.actionFor(self.dispatcher.focused orelse return) orelse return);
                    return;
                }
                const direction: ?ui.text.Direction = switch (key.scan) {
                    80 => .left,
                    79 => .right,
                    82 => .up,
                    81 => .down,
                    74 => .home,
                    77 => .end,
                    else => null,
                };
                if (direction) |move| {
                    self.buffer.move(move, key.modifiers.shift);
                    return;
                }
                if (key.scan == 42 or key.scan == 76 or key.scan == 40) {
                    var candidate = self.buffer;
                    if (key.scan == 40) try candidate.insert("\n") else try candidate.erase(key.scan == 42);
                    try self.commitBuffer(&candidate);
                }
            },
            else => {},
        }
    }
    /// A latched input fault keeps every source mutation/shortcut disabled. Only
    /// explicit window-close confirmation controls remain usable; this never
    /// resets the dispatcher or supplies evidence of native text-session closure.
    fn handleFaultControl(self: *Controller, event: *const ui.input.Event) !void {
        self.last_outcome = .ignored;
        try event.validate();
        const dispatch = &self.dispatcher;
        if (!dispatch.alive or event.window_id != dispatch.window_id or event.sequence <= dispatch.last_sequence) return;
        dispatch.last_sequence = event.sequence;
        switch (event.payload) {
            .close => {
                self.pressed = null;
                if (!self.modal_close) try self.action(.close);
            },
            .focus => |focused| {
                dispatch.window_focused = focused;
                self.pressed = null;
            },
            .resize => |size| {
                self.layout = (layout_mod.Layout.init(size.x, size.y) catch return).withInspector(self.inspector != null).withPreview(self.preview != null);
                try self.refreshRegistry();
            },
            .pointer_down => |mouse| {
                self.pressed = null;
                if (mouse.button != 1 or !dispatch.window_focused) return;
                const target = self.registry.hit(mouse.point) orelse return;
                const value = self.actionFor(target) orelse return;
                if (!self.isFaultControl(value)) return;
                self.pressed = target;
                self.stampAudioPress(target);
                _ = dispatch.focus(target);
            },
            .pointer_up => |mouse| {
                const pressed = self.pressed;
                const stamp = self.audio_press;
                self.pressed = null;
                self.audio_press = null;
                if (mouse.button != 1 or !dispatch.window_focused or pressed == null or self.registry.hit(mouse.point) != pressed) return;
                const value = self.actionFor(pressed.?) orelse return;
                if (isAudioAction(value)) {
                    const held = stamp orelse return;
                    if (held.action != value) return error.StaleSessionMode;
                    try self.validateAudition(value, held.binding);
                }
                if (self.isFaultControl(value)) try self.action(value);
            },
            .key => |key| {
                if (!dispatch.window_focused or !key.down or key.repeat or key.modifiers.ctrl or key.modifiers.gui or key.modifiers.alt) return;
                if (self.recoveryPending() and !self.modal_close) {
                    if (key.scan == 41) try self.action(.recovery_keep) else if (key.scan == 43) {
                        _ = dispatch.focus(self.registry.nextFocus(dispatch.focused, key.modifiers.shift));
                    } else if (key.scan == 40) {
                        const value = self.actionFor(dispatch.focused orelse return) orelse return;
                        if (self.isFaultControl(value)) try self.action(value);
                    }
                    return;
                }
                if (!self.modal_close) {
                    if (key.scan == 40) {
                        const value = self.actionFor(dispatch.focused orelse return) orelse return;
                        if (self.isFaultControl(value)) {
                            try self.action(value);
                            self.last_outcome = .handled;
                        }
                    }
                    return;
                }
                if (key.scan == 41) {
                    try self.action(.cancel_close);
                } else if (key.scan == 43) {
                    _ = dispatch.focus(self.registry.nextFocus(dispatch.focused, key.modifiers.shift));
                } else if (key.scan == 40) {
                    const value = self.actionFor(dispatch.focused orelse return) orelse return;
                    if (self.isFaultControl(value)) try self.action(value);
                } else return;
            },
            else => return,
        }
        self.last_outcome = .handled;
    }
    fn isFaultControl(self: *const Controller, value: Action) bool {
        if (value == .live_close and self.live != null) return true;
        if (self.recoveryPending() and !self.modal_close and (value == .recovery_keep or value == .recovery_discard or value == .close)) return true;
        if (!self.modal_close and value == .preview_retry_cleanup and self.preview != null) return true;
        return if (self.modal_close) value == .cancel_close or value == .discard_close else value == .close;
    }
    pub fn actionFor(self: *const Controller, id: u64) ?Action {
        return switch (id) {
            @intFromEnum(Widget.validate) => .validate,
            @intFromEnum(Widget.save) => .save,
            @intFromEnum(Widget.undo) => .undo,
            @intFromEnum(Widget.redo) => .redo,
            @intFromEnum(Widget.close) => .close,
            @intFromEnum(Widget.cancel_close) => .cancel_close,
            @intFromEnum(Widget.discard_close) => .discard_close,
            @intFromEnum(Widget.inspect_previous) => .inspect_previous,
            @intFromEnum(Widget.inspect_next) => .inspect_next,
            @intFromEnum(Widget.inspect_page) => .inspect_page,
            @intFromEnum(Widget.preview_render) => .preview_render,
            @intFromEnum(Widget.preview_retry_cleanup) => .preview_retry_cleanup,
            @intFromEnum(Widget.preview_clear) => .preview_clear,
            @intFromEnum(Widget.profile_layer) => .profile_layer,
            @intFromEnum(Widget.profile_parameter) => .profile_parameter,
            @intFromEnum(Widget.profile_bind) => .profile_bind,
            @intFromEnum(Widget.profile_sampling) => .profile_sampling,
            @intFromEnum(Widget.profile_sfx) => .profile_sfx,
            @intFromEnum(Widget.profile_reset) => .profile_reset,
            @intFromEnum(Widget.recovery_restore) => .recovery_restore,
            @intFromEnum(Widget.recovery_keep) => .recovery_keep,
            @intFromEnum(Widget.recovery_discard) => .recovery_discard,
            @intFromEnum(Widget.resident_open) => if (self.session_mode == .live) .live_open else .resident_open,
            @intFromEnum(Widget.resident_step) => .resident_step,
            @intFromEnum(Widget.resident_capture) => .resident_capture,
            @intFromEnum(Widget.resident_cancel) => .resident_cancel,
            @intFromEnum(Widget.resident_load) => .resident_load,
            @intFromEnum(Widget.resident_restore) => .resident_restore,
            @intFromEnum(Widget.resident_save) => .resident_save,
            @intFromEnum(Widget.resident_close) => if (self.session_mode == .live) .live_close else .resident_close,
            @intFromEnum(Widget.resident_set_state) => if (self.session_mode == .live) .live_play else .resident_set_state,
            @intFromEnum(Widget.resident_stop) => if (self.session_mode == .live) .live_stop else .resident_stop,
            @intFromEnum(Widget.resident_session_mode) => .resident_session_mode,
            @intFromEnum(Widget.resident_profile) => .resident_profile,
            @intFromEnum(Widget.resident_streamed_fills) => .resident_streamed_fills,
            @intFromEnum(Widget.resident_source_mode) => .resident_source_mode,
            @intFromEnum(Widget.resident_publish) => .resident_publish,
            @intFromEnum(Widget.resident_rollback) => .resident_rollback,
            @intFromEnum(Widget.field_gain) => .field_gain,
            @intFromEnum(Widget.field_required) => .field_required,
            @intFromEnum(Widget.field_drop_rank) => .field_drop_rank,
            @intFromEnum(Widget.field_previous) => .field_previous,
            @intFromEnum(Widget.field_next) => .field_next,
            @intFromEnum(Widget.field_apply) => .field_apply,
            @intFromEnum(Widget.field_cancel) => .field_cancel,
            @intFromEnum(Widget.field_clear) => .field_clear,
            @intFromEnum(Widget.state_new) => .state_new,
            @intFromEnum(Widget.state_delete) => .state_delete,
            else => null,
        };
    }
    pub fn action(self: *Controller, value: Action) !void {
        // Emergency live Close bypasses ordinary UI work, composition, panel
        // visibility and input fault. It cancels only unsubmitted UI intent.
        if (value == .live_close) {
            if (self.session_mode != .live and (if (self.live) |model| model.fullyClosed() else true)) return error.LiveModeRequired;
            try self.closeLivePriority();
            return;
        }
        if (isOfflineAudioAction(value)) try self.requireOfflineAudio();
        if (isLiveAction(value) and self.session_mode != .live) return error.LiveModeRequired;
        const closing = value == .close or value == .cancel_close or value == .discard_close;
        if (!(self.dispatcher.faulted and (closing or value == .preview_retry_cleanup or self.isFaultControl(value))) and !self.dispatcher.shortcutsAllowed()) return error.CompositionActive;
        if (!self.modal_close and (value == .cancel_close or value == .discard_close)) return error.InvalidCloseState;
        if (self.modal_close and value != .cancel_close and value != .discard_close) return error.ModalCapture;
        const recovery_choice = value == .recovery_restore or value == .recovery_keep or value == .recovery_discard;
        if (self.recoveryPending() and !self.modal_close and !recovery_choice and value != .close) return error.ModalCapture;
        switch (value) {
            .live_close => unreachable,
            .resident_session_mode => {
                if (!self.residentPage() or !self.layout.residentFits() or self.resident_render_suspended) return error.ResidentPanelHidden;
                try self.setSessionMode(if (self.session_mode == .offline) .live else .offline);
            },
            .live_open, .live_play, .live_stop => {
                if (!self.residentPage() or !self.layout.residentFits() or self.resident_render_suspended) return error.ResidentPanelHidden;
                if (self.requested != null) return error.OperationPending;
                if (self.pending_exit != null) return error.LiveCleanupPending;
                const model = self.live orelse return error.LiveUnavailable;
                if (value == .live_open) {
                    if (!model.fullyClosed()) return error.LiveCleanupPending;
                    if (self.resident) |resident| if (!resident.fullyClosed()) return error.SessionModeLocked;
                    if (self.preview) |preview| if (preview.cleanupPending()) return error.SessionModeLocked;
                    try self.checkRevision();
                    const doc = try self.document();
                    const inspector = self.inspector orelse return error.InspectorUnavailable;
                    const product = if (inspector.product) |*product| product else return error.ProductUnavailable;
                    const state = try preview_mod.Model.selectedState(inspector, doc);
                    const identity = try model.captureOpenIdentity(doc, product, state);
                    self.retireAudioInput();
                    self.requested = .{ .action = value, .revision = self.revision, .preview_state = state, .audition = self.captureAudition(), .live_open = identity };
                } else {
                    if (model.fullyClosed() or model.identity == null) return error.LiveSessionUnavailable;
                    if (value == .live_play and !model.canPlay()) return error.LivePlayUnavailable;
                    if (value == .live_stop and !model.canStop()) return error.LiveStopUnavailable;
                    self.requested = .{ .action = value, .revision = self.revision, .audition = self.captureAudition() };
                }
                try self.refreshRegistry();
            },
            // Context has no pointer-facing control or inferred value source.
            .resident_set_context => return error.TypedContextRequired,
            .resident_seek_preview => return error.TypedSeekRequired,
            .resident_open, .resident_step, .resident_capture, .resident_cancel, .resident_load, .resident_restore, .resident_save, .resident_close, .resident_set_state, .resident_stop, .resident_profile, .resident_streamed_fills, .resident_publish, .resident_rollback, .resident_source_mode => {
                if (!self.residentPage() or !self.layout.residentFits() or self.resident_render_suspended) return error.ResidentPanelHidden;
                if (self.requested != null) return error.OperationPending;
                const model = self.resident orelse return error.ResidentUnavailable;
                if (model.pending() and value != .resident_close and value != .resident_cancel and value != .resident_stop) return error.OperationPending;
                if (value != .resident_close and value != .resident_stop and value != .resident_cancel) try self.checkRevision();
                const state = if (value == .resident_open or value == .resident_set_state) try preview_mod.Model.selectedState(self.inspector.?, try self.document()) else null;
                var artifact: ?[32]u8 = null;
                var generation: ?u64 = null;
                var source: ?resident_mod.music.MusicBankRefV1 = null;
                if (value == .resident_publish) {
                    const inspector = self.inspector orelse return error.InspectorUnavailable;
                    const product = if (inspector.product) |*product| product else return error.ProductUnavailable;
                    if (!product.current(try self.document())) return error.StaleRevision;
                    artifact = product.receipt.artifact_hash;
                }
                if (value == .resident_rollback) generation = try model.rollbackTarget();
                if (value == .resident_publish or value == .resident_rollback) {
                    const session = model.session orelse return error.ResidentSessionUnavailable;
                    source = session.bank orelse return error.ResidentSessionUnavailable;
                }
                self.requested = .{ .action = value, .audition = self.captureAudition(), .revision = self.revision, .preview_state = state, .publish_artifact = artifact, .rollback_generation = generation, .reload_source = source, .source_mode = if (value == .resident_source_mode) (if (model.source_mode == .legacy_v1) .stream_reload_v2 else .legacy_v1) else null, .expected_source_mode = if (value == .resident_source_mode) model.source_mode else null };
            },
            .state_new, .state_delete => {
                try self.checkRevision();
                if (!self.layout.statesFit() or self.field_render_suspended) return error.FieldEditorHidden;
                const model = self.inspector orelse return error.InspectorUnavailable;
                try self.field_editor.beginState(model, try self.document(), if (value == .state_new) .new_state else .delete_state);
                self.retireFieldPress();
                _ = self.dispatcher.stopSession();
                _ = self.dispatcher.focus(@intFromEnum(if (value == .state_new) Widget.field_value else Widget.field_apply));
                try self.refreshRegistry();
            },
            .field_gain, .field_required, .field_drop_rank => {
                try self.checkRevision();
                if (!self.layout.fieldsFit() or self.field_render_suspended) return error.FieldEditorHidden;
                const model = self.inspector orelse return error.InspectorUnavailable;
                model.refresh(try self.document());
                try self.field_editor.begin(model, try self.document(), switch (value) {
                    .field_gain => 0,
                    .field_required => 1,
                    .field_drop_rank => 2,
                    else => unreachable,
                });
                // Rebinding a row also retires any Clear press from the old
                // editor, including another field on the same record/page.
                self.retireFieldPress();
                // Starting another field retires an old text session even if
                // keyboard activation happened with the same editor focused.
                _ = self.dispatcher.stopSession();
                _ = self.dispatcher.focus(@intFromEnum(Widget.field_value));
                try self.refreshRegistry();
            },
            .field_previous, .field_next => {
                try self.checkRevision();
                if (!self.layout.fieldsFit() or self.field_render_suspended) return error.FieldEditorHidden;
                const model = self.inspector orelse return error.InspectorUnavailable;
                model.refresh(try self.document());
                if (!field_mod.Model.available(model, try self.document())) return error.SelectRecordForField;
                const pages = field_mod.pageCount(model);
                if (pages < 2) return error.NoFieldPage;
                self.cancelField();
                _ = self.dispatcher.stopSession();
                model.field_page = if (value == .field_next) (model.field_page + 1) % pages else (model.field_page + pages - 1) % pages;
                try self.refreshRegistry();
            },
            .field_apply, .field_clear => {
                try self.checkRevision();
                if ((value == .field_clear or self.field_editor.mode != .field) and (!self.layout.fieldsFit() or self.field_render_suspended)) return error.FieldEditorHidden;
                const doc = try self.document();
                const model = self.inspector orelse return error.InspectorUnavailable;
                const mode = self.field_editor.mode;
                var created_id: [4095]u8 = undefined;
                const id_len = if (mode == .new_state) self.field_editor.editor.buffer.bytes().len else 0;
                if (id_len != 0) @memcpy(created_id[0..id_len], self.field_editor.editor.buffer.bytes());
                const changed = if (value == .field_clear) try self.field_editor.clear(model, doc, text_capacity) else try self.field_editor.apply(model, doc, text_capacity);
                if (changed and mode == .new_state) _ = model.selectRecord(doc, .{ .table = .states, .id = created_id[0..id_len] });
                if (changed and mode == .delete_state) model.selectFirstState(doc);
                // The consumer bound was admitted before Document.replace.
                try self.buffer.set(doc.source());
                self.revision = doc.revision;
                self.cancelField();
                self.focusSource();
                self.status = if (changed) .changed else .ready;
                if (changed and mode != .field and model.inspectionPending()) {
                    self.inspection_pending = model.parse_error orelse error.InspectorSelectionPending;
                    try self.refreshRegistry();
                } else try self.syncInspectorControls();
            },
            .field_cancel => {
                self.cancelField();
                self.focusSource();
                try self.refreshRegistry();
            },
            .recovery_restore, .recovery_keep, .recovery_discard => {
                const model = self.recovery orelse return error.RecoveryUnavailable;
                if (!model.pendingChoice()) return error.NoRecoveryChoice;
                if (value == .recovery_restore) {
                    if (self.dispatcher.faulted) return error.CompositionActive;
                    const held = if (model.selected) |*candidate| candidate else return error.RecoveryUnavailable;
                    var buffer = self.buffer;
                    try buffer.set(held.snapshot.source);
                    _ = try model.restore(self.revision);
                    self.buffer = buffer;
                    self.revision = (try self.document()).revision;
                    self.status = .changed;
                    if (self.inspector) |inspector| inspector.refresh(try self.document());
                } else if (value == .recovery_keep) try model.keep() else try model.discardSelected();
                self.pressed = null;
                try self.refreshRegistry();
                if (self.recoveryPending()) _ = self.dispatcher.focus(@intFromEnum(Widget.recovery_keep)) else self.focusSource();
            },
            .inspect_previous, .inspect_next, .inspect_page => {
                self.cancelField();
                const model = self.inspector orelse return error.InspectorUnavailable;
                if (value == .inspect_page) model.page = switch (model.page) {
                    .fields => .quality,
                    .quality => if (self.preview != null) .preview else if (self.resident != null) .resident else .fields,
                    .preview => if (self.resident != null) .resident else .fields,
                    .resident => .fields,
                } else model.navigate(try self.document(), value == .inspect_next);
                try self.refreshRegistry();
            },
            .profile_layer, .profile_parameter, .profile_bind, .profile_sampling, .profile_sfx, .profile_reset => {
                try self.checkRevision();
                const model = self.preview orelse return error.PreviewUnavailable;
                if (model.cleanupPending()) return error.PreviewCleanupPending;
                switch (value) {
                    .profile_layer, .profile_parameter => try self.profile_selection.pick(try self.document(), self.inspector orelse return error.InspectorUnavailable, value == .profile_layer),
                    .profile_bind => try self.profile_selection.bind(try self.document(), model),
                    .profile_sampling => try profile_mod.toggleSampling(model),
                    .profile_sfx => try profile_mod.toggleSfx(model),
                    .profile_reset => {
                        try model.setRuntimeConfig(null);
                        self.profile_selection = .{};
                    },
                    else => unreachable,
                }
            },
            .preview_render => {
                try self.checkRevision();
                if (self.requested != null) return error.OperationPending;
                const model = self.preview orelse return error.PreviewUnavailable;
                if (model.cleanupPending()) return error.PreviewCleanupPending;
                const inspector = self.inspector orelse return error.InspectorUnavailable;
                const state = try preview_mod.Model.selectedState(inspector, try self.document());
                self.requested = .{ .action = value, .audition = self.captureAudition(), .revision = self.revision, .preview_state = state, .preview_config_revision = model.config_revision, .preview_frames = model.frame_count };
                self.cancelField();
                inspector.page = .preview;
                try self.refreshRegistry();
            },
            .preview_retry_cleanup => {
                try (self.preview orelse return error.PreviewUnavailable).retryCleanup();
            },
            .preview_clear => {
                try (self.preview orelse return error.PreviewUnavailable).discard();
            },
            .validate, .save => {
                try self.checkRevision();
                if (self.requested != null) return error.OperationPending;
                self.requested = .{ .action = value, .revision = self.revision };
            },
            .undo, .redo => {
                self.cancelField();
                const doc = try self.document();
                _ = if (value == .undo) try doc.undo(self.revision) else try doc.redo(self.revision);
                try self.buffer.set(doc.source());
                self.revision = doc.revision;
                self.status = .changed;
                try self.syncInspectorControls();
            },
            .close => {
                try self.closeLivePriority();
                self.cancelField();
                _ = self.dispatcher.stopSession();
                if ((try self.document()).dirty()) {
                    self.modal_close = true;
                    try self.layout.registry(true, &self.registry);
                    _ = self.dispatcher.focus(@intFromEnum(Widget.cancel_close));
                } else try self.finishClose(false);
            },
            .cancel_close => {
                self.pending_exit = null;
                self.modal_close = false;
                self.pressed = null;
                try self.refreshRegistry();
                _ = self.dispatcher.focus(null);
                if (self.recoveryPending()) _ = self.dispatcher.focus(@intFromEnum(Widget.recovery_keep)) else self.focusSource();
                self.status = if (self.dispatcher.faulted) .{ .failed = error.InputFaulted } else .cancelled;
            },
            .discard_close => {
                try self.finishClose(true);
            },
        }
    }
    fn closeLivePriority(self: *Controller) !void {
        const pending = self.requested;
        self.requested = null;
        self.retireAudioInput();
        if (pending != null) self.status = .cancelled;
        if (self.live) |model| {
            // Request Host close before any fallible local-epoch retirement.
            // Submitted Play/Stop evidence belongs to Model and is untouched.
            if (!model.fullyClosed()) {
                try model.requestClose(model.identity orelse return error.LiveSessionUnavailable);
                if (pending) |request| {
                    if (isLiveAction(request.action)) model.local_error = error.LocalOperationCancelled;
                }
            } else if (pending) |request| if (request.action == .live_open) {
                const binding = request.audition orelse return error.StaleLiveOpen;
                if (self.live == binding.live and self.live_attachment_epoch == binding.live_epoch and model.closed_epoch == binding.live_closed_epoch) try model.invalidatePendingOpen(binding.live_closed_epoch);
            };
        }
        try self.refreshRegistry();
    }
    fn finishClose(self: *Controller, discard: bool) !void {
        self.pending_exit = if (discard) .discard else .clean;
        try self.closeLivePriority();
        if (self.live) |model| if (!model.fullyClosed()) {
            // Keep Cancel available even for a clean document while the Host
            // completes real acknowledgments/joins. It cancels only exit.
            self.modal_close = true;
            try self.refreshRegistry();
            if (self.dispatcher.focused == null) _ = self.dispatcher.focus(@intFromEnum(Widget.cancel_close));
            return;
        };
        // Existing offline cleanup and recovery obligations remain necessary.
        if (self.preview) |model| if (model.cleanupPending()) try model.retryCleanup();
        if (self.resident) |model| try model.close();
        if (self.recovery) |model| {
            const result = if (discard) model.discardCurrent() else model.cleanClose();
            result catch |err| {
                model.failure = err;
                return err;
            };
        }
        self.pending_exit = null;
        self.quit_requested = true;
        self.status = .closed;
    }
    fn isLiveAction(value: Action) bool {
        return switch (value) {
            .live_open, .live_play, .live_stop, .live_close => true,
            else => false,
        };
    }
    fn isOfflineAudioAction(value: Action) bool {
        return isResidentAction(value) or switch (value) {
            .preview_render, .preview_retry_cleanup, .preview_clear, .profile_layer, .profile_parameter, .profile_bind, .profile_sampling, .profile_sfx, .profile_reset => true,
            else => false,
        };
    }
    fn isAudioAction(value: Action) bool {
        return isLiveAction(value) or isOfflineAudioAction(value);
    }
    fn isResidentAction(action_value: Action) bool {
        return switch (action_value) {
            .resident_open, .resident_step, .resident_capture, .resident_cancel, .resident_load, .resident_restore, .resident_save, .resident_close, .resident_set_state, .resident_stop, .resident_profile, .resident_streamed_fills, .resident_publish, .resident_rollback, .resident_source_mode, .resident_set_context, .resident_seek_preview => true,
            else => false,
        };
    }
    /// Tool-thread operation through the exact existing compiler/save pipeline.
    /// Explicit resident Publish/Rollback use the same held public runtime owner.
    pub fn runRequested(self: *Controller, io: std.Io, options: work.document.pipeline.Options) !void {
        const requested = self.requested orelse return;
        self.requested = null;
        if (isAudioAction(requested.action)) {
            try self.validateAudition(requested.action, requested.audition orelse return error.MissingAuditionBinding);
            if (isOfflineAudioAction(requested.action)) try self.requireOfflineAudio();
            if (self.dispatcher.faulted and !self.isFaultControl(requested.action)) return error.InputFaulted;
        }
        if (isLiveAction(requested.action)) {
            if (self.session_mode != .live) return error.LiveModeRequired;
            const model = self.live orelse return error.LiveUnavailable;
            const binding = requested.audition orelse return error.MissingAuditionBinding;
            if (requested.action == .live_open) {
                if (self.pending_exit != null) return error.LiveCleanupPending;
                if (!model.fullyClosed()) return error.LiveCleanupPending;
                if (self.resident) |resident| if (!resident.fullyClosed()) return error.SessionModeLocked;
                if (self.preview) |preview| if (preview.cleanupPending()) return error.SessionModeLocked;
                const doc = try self.document();
                if (doc.revision != requested.revision or self.revision != requested.revision) return error.StaleRevision;
                const inspector = self.inspector orelse return error.InspectorUnavailable;
                const product = if (inspector.product) |*product| product else return error.ProductUnavailable;
                const state = try preview_mod.Model.selectedState(inspector, doc);
                if (state != requested.preview_state) return error.StaleLiveState;
                try model.open(io, doc, product, state, requested.live_open orelse return error.StaleLiveOpen);
            } else {
                const identity = binding.live_identity orelse return error.LiveSessionUnavailable;
                switch (requested.action) {
                    .live_play => try model.play(identity),
                    .live_stop => try model.stop(identity),
                    .live_close => try model.requestClose(identity),
                    else => unreachable,
                }
            }
            self.status = .ready;
            try self.refreshRegistry();
            return;
        }
        if (isResidentAction(requested.action)) {
            const model = self.resident orelse return error.ResidentUnavailable;
            if (requested.action == .resident_seek_preview) {
                const seek = requested.seek orelse return error.TypedSeekRequired;
                if (model != seek.model or self.resident_attachment_epoch != seek.attachment_epoch) return error.StaleResidentAttachment;
                const session = model.session orelse return error.ResidentSessionUnavailable;
                if (!std.meta.eql(session.bank, @as(?resident_mod.music.MusicBankRefV1, seek.bank))) return error.StaleResidentGeneration;
                // Revalidate the active segment/catalog at actual dispatch.
                // Rejection before submission preserves prior request evidence.
                try model.seekPreview(seek.segment, seek.target);
            } else if (requested.action == .resident_set_context) {
                const context = requested.context orelse return error.TypedContextRequired;
                if (model != context.model or self.resident_attachment_epoch != context.attachment_epoch) return error.StaleResidentAttachment;
                const session = model.session orelse return error.ResidentSessionUnavailable;
                if (!std.meta.eql(session.bank, @as(?resident_mod.music.MusicBankRefV1, context.bank))) return error.StaleResidentGeneration;
                // setContext revalidates readiness and the held active catalog.
                // A pre-submission failure must not replace existing evidence.
                try model.setContext(context.key, context.value);
            } else if (requested.action == .resident_source_mode) {
                if ((try self.document()).revision != requested.revision or self.revision != requested.revision) return error.StaleRevision;
                if (model.source_mode != requested.expected_source_mode) return error.StaleSourceMode;
                model.setSourceMode(requested.source_mode orelse return error.InvalidOperation) catch |err| {
                    model.last_error = err;
                    return err;
                };
                model.last_error = null;
            } else if (requested.action == .resident_publish or requested.action == .resident_rollback) {
                const session = model.session orelse return error.ResidentSessionUnavailable;
                if (!std.meta.eql(session.bank, requested.reload_source)) return error.StaleResidentGeneration;
                if (requested.action == .resident_publish) {
                    const doc = try self.document();
                    if (doc.revision != requested.revision or self.revision != requested.revision) return error.StaleRevision;
                    const inspector = self.inspector orelse return error.InspectorUnavailable;
                    const product = if (inspector.product) |*product| product else return error.ProductUnavailable;
                    if (!std.meta.eql(requested.publish_artifact, @as(?[32]u8, product.receipt.artifact_hash))) return error.CompiledIdentityMismatch;
                    model.publish(product) catch |err| {
                        model.last_error = err;
                        return err;
                    };
                } else model.rollback(requested.rollback_generation orelse return error.RetainedGenerationUnavailable) catch |err| {
                    model.last_error = err;
                    return err;
                };
            } else if (requested.action == .resident_set_state) {
                if ((try self.document()).revision != requested.revision) return error.StaleRevision;
                model.changeState(requested.preview_state orelse return error.SelectStateForPreview) catch |err| {
                    model.last_error = err;
                    return err;
                };
            } else if (requested.action == .resident_open) {
                if ((try self.document()).revision != requested.revision) return error.StaleRevision;
                const inspector = self.inspector orelse return error.InspectorUnavailable;
                const product = if (inspector.product) |*value| value else return error.ProductUnavailable;
                model.open(product, requested.preview_state orelse return error.SelectStateForPreview) catch |err| {
                    model.last_error = err;
                    return err;
                };
            } else {
                const operation: resident_mod.Operation = switch (requested.action) {
                    .resident_step => .step,
                    .resident_capture => .capture,
                    .resident_cancel => .cancel,
                    .resident_load => .load,
                    .resident_restore => .restore,
                    .resident_save => .save,
                    .resident_close => .close,
                    .resident_stop => .stop,
                    .resident_profile => .profile,
                    .resident_streamed_fills => .streamed_fills,
                    else => unreachable,
                };
                if (operation == .streamed_fills and ((try self.document()).revision != requested.revision or self.revision != requested.revision)) return error.StaleRevision;
                try model.operate(io, operation);
            }
            self.status = .ready;
            return;
        }
        if (requested.action == .preview_render) {
            const doc = try self.document();
            if (doc.revision != requested.revision or self.revision != requested.revision) return error.StaleRevision;
            const model = self.preview orelse return error.PreviewUnavailable;
            const inspector = self.inspector orelse return error.InspectorUnavailable;
            const product = if (inspector.product) |*value| value else return error.ProductUnavailable;
            if (model.config_revision != requested.preview_config_revision) return error.StalePreviewConfig;
            var preview_options = model.renderOptions();
            preview_options.frame_count = requested.preview_frames;
            try model.render(doc, product, requested.preview_state orelse return error.SelectStateForPreview, preview_options);
            self.status = .ready;
            return;
        }
        var request = self.workspace.begin(self.document_id, requested.revision, if (requested.action == .save) .save else .validate) catch |err| {
            self.status = .{ .failed = err };
            return err;
        };
        defer request.deinit();
        const run_result = if (self.inspector != null) request.runForInspection(io, options) else request.run(io, options);
        run_result catch |err| {
            if (request.result == .pending) try request.cancel();
            _ = try self.workspace.finish(&request);
            self.status = .{ .failed = err };
            return err;
        };
        _ = try self.workspace.finish(&request);
        if (request.result == .saved) if (self.recovery) |model| model.saved(request.result.saved) catch |err| {
            model.failure = err;
        };
        if (self.inspector) |model| {
            if (request.result == .validated or request.result == .saved) try model.adopt(&request, try self.document());
            model.refresh(try self.document());
        }
        self.status = switch (request.result) {
            .failed => |failure| .{ .failed = failure.cause },
            .validated => |receipt| .{ .validated = receipt },
            .saved => |receipt| .{ .saved = receipt },
            .cancelled => .cancelled,
            .pending => unreachable,
        };
    }
    pub fn paste(self: *Controller, text: []const u8) !void {
        if (self.textWidget() == null or !self.dispatcher.window_focused) return error.InvalidFocus;
        if (!self.dispatcher.shortcutsAllowed()) return error.CompositionActive;
        if (self.dispatcher.focused == @intFromEnum(Widget.field_value)) return self.field_editor.editor.command(&self.dispatcher, .{ .insert = text });
        var candidate = self.buffer;
        try candidate.insert(text);
        try self.commitBuffer(&candidate);
    }
    pub fn finishCut(self: *Controller, selection: ui.text.Selection, copied: []const u8) !void {
        if (self.textWidget() == null or !self.dispatcher.window_focused) return error.InvalidFocus;
        if (!self.dispatcher.shortcutsAllowed()) return error.CompositionActive;
        if (self.dispatcher.focused == @intFromEnum(Widget.field_value)) return self.field_editor.editor.buffer.finishCut(selection, copied);
        var candidate = self.buffer;
        try candidate.finishCut(selection, copied);
        try self.commitBuffer(&candidate);
    }
};
