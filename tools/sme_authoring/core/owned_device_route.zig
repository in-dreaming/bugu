//! Startup-owned device route with a startup-only, bankless Music lifetime.
//! No runtime pointers escape. No Worker, bank/load, reopen or direct render.
//! Generic open/start reject Music. Explicit bankless Music device entry points
//! admit only null backend callbacks; no system audio or scene playback.
//! All public calls belong to the creating Control thread; device callbacks use
//! the existing backend unchanged. Successful close precedes separate destruction.
const std = @import("std");
const audio = @import("bugu_audio");
const Backend = audio.RuntimeMiniaudioBackend;
const music = audio.music;
const bank_binding = @import("owned_bank_binding.zig");
var next_epoch = std.atomic.Value(u64).init(1);
fn reserveEpoch() !u64 {
    var value = next_epoch.load(.monotonic);
    while (true) {
        if (value == std.math.maxInt(u64)) return error.IdentityExhausted;
        if (next_epoch.cmpxchgWeak(value, value + 1, .monotonic, .monotonic)) |actual| value = actual else return value;
    }
}

pub const Route = opaque {
    pub const GraphLiveDiagnostic = music.GraphLiveDiagnostic;
    pub const LiveVisibilityDiagnostic = audio.runtime.streaming.LiveVisibilityDiagnostic;
    pub const Phase = enum { created, open, running, closing, bank_bound, bank_closing, music_attached, music_open, music_running, music_closing, music_finalizing, scene_open, scene_running, closed };
    pub const InitialPcmTap = @import("initial_pcm_tap.zig").Tap;
    pub const SceneBankOptions = bank_binding.Options;
    pub const SceneEdgeOptions = bank_binding.EdgeOptions;
    pub const BankStatus = bank_binding.Status;
    pub const MusicOptions = struct { context: u64 = 1, seed: u64 = 1 };
    pub const AttachmentIdentity = struct { route_epoch: u64, context: u64 };
    pub const Status = struct {
        route_epoch: u64,
        attachment: ?AttachmentIdentity,
        phase: Phase,
        first_error: ?anyerror,
        render_frame: u64,
        callbacks: u64,
        callback_registered: bool,
        /// Null driver owns an explicit context; system driver owns it internally.
        explicit_context_live: bool,
        device_open: bool,
        loss_observed: bool,
        loss_accepted: bool,
        /// Only true after native close/join, renderer exclusion and Control.destroy.
        cleanup_complete: bool,
        accounting: ?audio.device.RuntimeAccounting,
    };
    fn storage(self: *Route) *Storage {
        return @ptrCast(@alignCast(self));
    }
    pub fn create(allocator: std.mem.Allocator, config: audio.device.DeviceConfig) !*Route {
        // Fixed foundation profile; do not silently normalize unsupported settings.
        if (config.sample_rate != 48000 or config.channels != 2 or config.period_frames != 256 or config.output_layout_request != null)
            return error.UnsupportedDeviceConfiguration;
        const self = try allocator.create(Storage);
        errdefer allocator.destroy(self);
        const control = try audio.ControlRuntime.create(allocator);
        errdefer allocator.destroy(control);
        errdefer control.destroy() catch @panic("unpublished empty Control cleanup failed");
        self.epoch = try reserveEpoch();
        self.owner = null;
        self.bank = null;
        self.attachment = null;
        self.loss_accepted = false;
        self.allocator = allocator;
        self.thread = std.Thread.getCurrentId();
        self.config = config;
        self.control = control;
        self.phase = .created;
        self.first_error = null;
        self.final_status = null;
        try self.renderer.initWithLayoutInPlace(control, 48000, audio.runtime.channel_layout.stereo);
        self.backend = try Backend.init(&self.renderer, 256, 2);
        return @ptrCast(self);
    }
    /// Fixed, slice-free configuration. This is lifetime qualification only:
    /// no bank, stream Service, Worker, document revision or audible route.
    pub fn attachMusicStartup(self: *Route, expected_route_epoch: u64, options: MusicOptions) !AttachmentIdentity {
        const owned = self.storage();
        try owned.checkThread();
        if (expected_route_epoch != owned.epoch) return error.StaleRoute;
        if (owned.phase != .created or owned.owner != null) return error.InvalidState;
        const config: music.MusicRuntimeConfigV1 = .{
            .context = options.context,
            .seed = options.seed,
            .kind = .authoring,
            .control_driver = .integrated,
            .quantum_frames = 256,
            .streaming_reservation = .initial_bank_only,
            .policy_support = .disabled,
            .snapshot_profile = .resident_v1,
            .layer_gain = .{},
            .crossfade = .{},
            .sfx_generation_custody = .untracked,
            .streamed_fill_mode = .full_span,
            .boundary_stop = null,
            .preview_seek = null,
        };
        // Constructor failure does not publish ownership; original empty close
        // stays valid. Success is followed only by infallible publication.
        owned.owner = try music.MusicRuntime.createV1(owned.allocator, owned.control, &owned.renderer, config);
        owned.attachment = .{ .route_epoch = owned.epoch, .context = options.context };
        owned.phase = .music_attached;
        return owned.attachment.?;
    }
    /// Exact scene bytes, load/retire only. No device, Play or Worker pointer escape.
    pub fn attachSceneBankStartup(self: *Route, expected_route_epoch: u64, compiled: []const u8, options: SceneBankOptions) !AttachmentIdentity {
        const owned = self.storage();
        try owned.checkThread();
        if (expected_route_epoch != owned.epoch) return error.StaleRoute;
        if (owned.phase != .created) return error.InvalidState;
        owned.bank = try bank_binding.Custody.create(owned.allocator, owned.control, &owned.renderer, owned.epoch, compiled, options);
        owned.attachment = .{ .route_epoch = owned.epoch, .context = options.context };
        owned.phase = .bank_bound;
        return owned.attachment.?;
    }
    /// Explicit initial-state-only profile. Full scene transitions remain disabled.
    pub fn attachInitialSceneStartup(self: *Route, expected_route_epoch: u64, compiled: []const u8, options: SceneBankOptions) !AttachmentIdentity {
        const owned = self.storage();
        try owned.checkThread();
        if (expected_route_epoch != owned.epoch) return error.StaleRoute;
        if (owned.phase != .created) return error.InvalidState;
        owned.bank = try bank_binding.Custody.createInitial(owned.allocator, owned.control, &owned.renderer, owned.epoch, compiled, options);
        owned.attachment = .{ .route_epoch = owned.epoch, .context = options.context };
        owned.phase = .bank_bound;
        return owned.attachment.?;
    }
    /// A single explicitly selected original 4-to-4 edge, never a rewritten graph.
    pub fn attachSceneEdgeStartup(self: *Route, expected_route_epoch: u64, compiled: []const u8, options: SceneEdgeOptions) !AttachmentIdentity {
        const owned = self.storage();
        try owned.checkThread();
        if (expected_route_epoch != owned.epoch) return error.StaleRoute;
        if (owned.phase != .created) return error.InvalidState;
        owned.bank = try bank_binding.Custody.createEdge(owned.allocator, owned.control, &owned.renderer, owned.epoch, compiled, options);
        owned.attachment = .{ .route_epoch = owned.epoch, .context = options.context };
        owned.phase = .bank_bound;
        return owned.attachment.?;
    }
    /// Explicit original 1..4-track endpoints; no padding, rescaling or extra resources.
    pub fn attachSceneEdgeTracksStartup(self: *Route, expected_route_epoch: u64, compiled: []const u8, options: SceneEdgeOptions) !AttachmentIdentity {
        const owned = self.storage();
        try owned.checkThread();
        if (expected_route_epoch != owned.epoch) return error.StaleRoute;
        if (owned.phase != .created) return error.InvalidState;
        owned.bank = try bank_binding.Custody.createEdgeTracks(owned.allocator, owned.control, &owned.renderer, owned.epoch, compiled, options);
        owned.attachment = .{ .route_epoch = owned.epoch, .context = options.context };
        owned.phase = .bank_bound;
        return owned.attachment.?;
    }
    pub fn armSceneEdge(self: *Route, identity: AttachmentIdentity) !bool {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if (owned.phase != .bank_bound) return error.InvalidState;
        return owned.bank.?.armEdge();
    }
    pub fn openSceneEdgeNullDevice(self: *Route, identity: AttachmentIdentity) !void {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if (!(owned.bank orelse return error.InvalidState).edge_mode) return error.InvalidMode;
        try self.openSceneNullDevice(identity);
    }
    pub fn startSceneEdgeNullDevice(self: *Route, identity: AttachmentIdentity) !void {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if (!(owned.bank orelse return error.InvalidState).edge_mode) return error.InvalidMode;
        try self.startSceneNullDevice(identity);
    }
    pub fn sceneEdgeTurn(self: *Route, identity: AttachmentIdentity, command: enum { pump, start, stop, transition }) !?BankStatus {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if (owned.phase != .scene_running) return error.InvalidState;
        if (!try owned.bank.?.edgeTurn(@enumFromInt(@intFromEnum(command)))) return null;
        return owned.bank.?.status();
    }
    pub fn armInitialScene(self: *Route, identity: AttachmentIdentity) !bool {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if (owned.phase != .bank_bound) return error.InvalidState;
        return owned.bank.?.armInitial();
    }
    /// Pinned preallocated output-only tap; retain through successful close.
    /// No detach while running. One producer and one Control consumer only.
    pub fn attachInitialScenePcmTap(self: *Route, identity: AttachmentIdentity, tap: *InitialPcmTap) !void {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if ((owned.bank orelse return error.InvalidState).edge_mode) return error.InvalidMode;
        if (owned.phase != .bank_bound or !owned.bank.?.initial_primed or owned.config.backend != .null_backend) return error.InvalidState;
        const token = try owned.renderer.acquireDeviceQuiescence();
        defer owned.renderer.releaseDeviceQuiescence(token) catch unreachable;
        try owned.backend.attachSemanticAudioQuiescent(tap.sink(), token);
    }
    /// Independent selected-edge output tap. The initial-only entry remains strict.
    /// No callback mutation or detach; storage stays pinned through successful close.
    pub fn attachSceneEdgePcmTap(self: *Route, identity: AttachmentIdentity, tap: *InitialPcmTap) !void {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if (!(owned.bank orelse return error.InvalidState).edge_mode) return error.InvalidMode;
        if (owned.phase != .bank_bound or !owned.bank.?.initial_primed or owned.config.backend != .null_backend) return error.InvalidState;
        const token = try owned.renderer.acquireDeviceQuiescence();
        defer owned.renderer.releaseDeviceQuiescence(token) catch unreachable;
        try owned.backend.attachSemanticAudioQuiescent(tap.sink(), token);
    }
    pub fn openInitialSceneNullDevice(self: *Route, identity: AttachmentIdentity) !void {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if ((owned.bank orelse return error.InvalidState).edge_mode) return error.InvalidMode;
        try self.openSceneNullDevice(identity);
    }
    fn openSceneNullDevice(self: *Route, identity: AttachmentIdentity) !void {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if (owned.phase != .bank_bound or !owned.bank.?.initial_primed) return error.InvalidState;
        if (owned.config.backend != .null_backend) return error.UnsupportedDeviceConfiguration;
        owned.backend.open(owned.config) catch |err| {
            owned.remember(err);
            owned.phase = .bank_closing;
            return err;
        };
        owned.phase = .scene_open;
    }
    pub fn startInitialSceneNullDevice(self: *Route, identity: AttachmentIdentity) !void {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if ((owned.bank orelse return error.InvalidState).edge_mode) return error.InvalidMode;
        try self.startSceneNullDevice(identity);
    }
    fn startSceneNullDevice(self: *Route, identity: AttachmentIdentity) !void {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if (owned.phase != .scene_open) return error.InvalidState;
        owned.backend.start() catch |err| {
            owned.remember(err);
            owned.phase = .bank_closing;
            return err;
        };
        owned.phase = .scene_running;
    }
    pub fn initialSceneTurn(self: *Route, identity: AttachmentIdentity, command: enum { pump, start, stop }) !?BankStatus {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if (owned.phase != .scene_running) return error.InvalidState;
        if (!try owned.bank.?.initialTurn(@enumFromInt(@intFromEnum(command)))) return null;
        return owned.bank.?.status();
    }
    pub fn prepareSceneBankTurn(self: *Route, identity: AttachmentIdentity) !BankStatus {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if (owned.phase != .bank_bound) return error.InvalidState;
        _ = owned.bank.?.prepare() catch |err| {
            owned.remember(err);
            return err;
        };
        return owned.bank.?.status();
    }
    pub const SceneWorkerTests = if (@import("builtin").is_test) struct {
        pub fn wrongThread(self: *Route, identity: AttachmentIdentity) !bool {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            if (owned.phase != .bank_bound) return error.InvalidState;
            return bank_binding.Custody.ClaimTests.wrongThread(owned.bank.?);
        }
        pub fn banklessAttempt(self: *Route, identity: AttachmentIdentity) !void {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            if (owned.phase != .music_attached) return error.InvalidState;
            _ = try owned.owner.?.workerOneSceneV1();
        }
        pub fn claim(self: *Route, identity: AttachmentIdentity) !?bank_binding.ClaimEvidence {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            if (owned.phase != .bank_bound) return error.InvalidState;
            return bank_binding.Custody.ClaimTests.run(owned.bank.?);
        }
    } else struct {};
    pub fn sceneBankStatus(self: *Route, identity: AttachmentIdentity) !BankStatus {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        return (owned.bank orelse return error.InvalidState).status();
    }
    /// Explicit null-only callback qualification. Still no bank or Worker.
    pub fn openMusicNullDevice(self: *Route, identity: AttachmentIdentity) !void {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if (owned.phase != .music_attached) return error.InvalidState;
        if (owned.config.backend != .null_backend) return error.UnsupportedDeviceConfiguration;
        owned.backend.open(owned.config) catch |err| {
            owned.remember(err);
            owned.phase = .music_closing;
            return err;
        };
        owned.phase = .music_open;
    }
    pub fn startMusicNullDevice(self: *Route, identity: AttachmentIdentity) !void {
        const owned = self.storage();
        try owned.checkThread();
        try owned.checkAttachment(identity);
        if (owned.phase != .music_open) return error.InvalidState;
        owned.backend.start() catch |err| {
            owned.remember(err);
            owned.phase = .music_closing;
            return err;
        };
        owned.phase = .music_running;
    }
    pub fn open(self: *Route) !void {
        const owned = self.storage();
        try owned.checkThread();
        if (owned.phase != .created) return error.InvalidState;
        owned.backend.open(owned.config) catch |err| {
            owned.remember(err);
            owned.phase = .closing;
            return err;
        };
        owned.phase = .open;
    }
    pub fn start(self: *Route) !void {
        const owned = self.storage();
        try owned.checkThread();
        if (owned.phase != .open) return error.InvalidState;
        owned.backend.start() catch |err| {
            owned.remember(err);
            owned.phase = .closing;
            return err;
        };
        owned.phase = .running;
    }
    pub fn status(self: *Route) !Status {
        const owned = self.storage();
        try owned.checkThread();
        return owned.final_status orelse owned.observe(null);
    }
    /// Idempotent after success. Any failure retains every allocation for retry.
    /// There is deliberately no restart or implicit destroy on an error path.
    pub fn close(self: *Route) !Status {
        const owned = self.storage();
        try owned.checkThread();
        if (owned.final_status) |result| return result;
        if (owned.bank) |custody| {
            owned.phase = .bank_closing;
            const closed = if (custody.initial_armed)
                custody.closeInitial(&owned.backend) catch |err| {
                    owned.remember(err);
                    return err;
                }
            else blk: {
                // The original load/retire profile has no device entry.
                if (owned.backend.state != .closed or owned.backend.callback_registered or owned.renderer.device_callbacks_active.load(.acquire)) return error.InvalidState;
                break :blk custody.close(&owned.backend.adapter) catch |err| {
                    owned.remember(err);
                    return err;
                };
            };
            if (custody.initial_armed and owned.backend.loss_signal.pending.load(.acquire)) {
                owned.remember(error.DeviceLossObserved);
                owned.loss_accepted = custody.loss_accepted;
            }
            if (!closed) return error.DrainPending; // bounded progress, not a failure
            owned.phase = .closed;
            owned.final_status = owned.observe(custody.accounting);
            return owned.final_status.?;
        }
        if (owned.owner != null) return owned.closeMusic();
        owned.phase = .closing;
        errdefer |err| owned.remember(err);
        // Native stop/uninit joins the actual driver even on stop failure.
        // A reported lost state alone is never accepted as quiescence.
        owned.backend.stop();
        if (owned.backend.loss_signal.pending.load(.acquire)) {
            owned.remember(error.DeviceLossObserved);
            try owned.backend.serviceDeviceLoss(.restart_at_bar);
        }
        if ((owned.backend.state != .closed and owned.backend.state != .stopped and owned.backend.state != .lost) or
            owned.backend.context_initialized or owned.backend.callback_registered or
            owned.renderer.device_callbacks_active.load(.acquire)) return error.CleanupPending;
        const token = try owned.renderer.acquireDeviceQuiescence();
        defer owned.renderer.releaseDeviceQuiescence(token) catch @panic("empty route quiescence release failed");
        const accounting = owned.backend.adapter.accounting();
        if (accounting.pending_frames != 0) return error.PendingPcm;
        if (accounting.generated_frames != try std.math.add(u64, accounting.submitted_frames, accounting.flushed_frames)) return error.InvalidBoundary;
        // This branch owns an unattached empty route. Attached Music uses its
        // distinct shutdown and never reaches generic Control destruction.
        if (owned.control.music_runtime != null) return error.InvalidState;
        try owned.control.destroy();
        owned.phase = .closed;
        owned.final_status = owned.observe(accounting);
        return owned.final_status.?;
    }
    pub fn destroy(self: *Route) !void {
        const owned = self.storage();
        try owned.checkThread();
        if (owned.phase != .closed or owned.final_status == null) return error.CleanupPending;
        const allocator = owned.allocator;
        if (owned.bank) |custody| try custody.destroy();
        allocator.destroy(owned.control);
        allocator.destroy(owned);
    }
    /// Compile-time test-only fault installation; no callback replacement in production.
    pub const Testing = if (@import("builtin").is_test) struct {
        /// Caller retains this independent atomic through actual close/destroy.
        pub fn observeCallbacks(self: *Route, counter: *std.atomic.Value(u64)) !void {
            const owned = self.storage();
            try owned.checkThread();
            if (owned.phase != .created and owned.phase != .music_attached and owned.phase != .bank_bound) return error.InvalidState;
            owned.backend.test_callback_facts = .{ .context = counter, .call = countCallback };
        }
        pub fn observeSceneEdgeTick(self: *Route, identity: AttachmentIdentity, hook: audio.music.MusicRuntime.TickHook) !void {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            if (owned.phase != .bank_bound or !(owned.bank orelse return error.InvalidState).edge_mode or
                owned.bank.?.owner.?.test_tick_hook != null) return error.InvalidState;
            owned.bank.?.owner.?.test_tick_hook = hook;
        }
        pub const TraceSchedulePoint = bank_binding.SchedulePoint;
        pub const TraceSourceBinding = struct { handle: audio.runtime.streaming.Handle, layer: u64, sound: u64, segment: u64 };
        /// Test fixture chains the existing Control tick observer; Service hooks
        /// are installed before callbacks and retained through genuine close.
        pub fn observeSceneSourceJobs(self: *Route, identity: AttachmentIdentity, hook: audio.music.MusicRuntime.TickHook) !struct { service: *audio.runtime.streaming.Service, previous_tick: ?audio.music.MusicRuntime.TickHook } {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            const custody = owned.bank orelse return error.InvalidState;
            if (owned.phase != .bank_bound or !custody.edge_mode or owned.backend.callback_registered or owned.renderer.device_callbacks_active.load(.acquire)) return error.InvalidState;
            const service = custody.owner.?.generation.?.service orelse return error.InvalidState;
            // Hook pointer mutation requires actual Worker quiescence, not
            // merely an unopened device. Retain the real park token on retry.
            if (custody.park == null) custody.park = custody.worker.gate.requestPark(custody.worker.epoch) catch |err| switch (err) {
                error.ProgressPending => return error.DrainPending,
                else => return err,
            };
            if (!custody.worker.gate.parked(custody.worker.epoch, custody.park.?)) return error.DrainPending;
            const previous = custody.owner.?.test_tick_hook;
            custody.owner.?.test_tick_hook = hook;
            return .{ .service = service, .previous_tick = previous };
        }
        pub fn resumeSceneSourceJobs(self: *Route, identity: AttachmentIdentity) !void {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            const custody = owned.bank orelse return error.InvalidState;
            if (owned.phase != .bank_bound or !custody.edge_mode or owned.backend.callback_registered or owned.renderer.device_callbacks_active.load(.acquire)) return error.InvalidState;
            const token = custody.park orelse return error.InvalidState;
            if (!custody.worker.gate.parked(custody.worker.epoch, token)) return error.InvalidState;
            try custody.worker.gate.resumeAfterPending(custody.worker.epoch, token);
            custody.park = null;
        }
        /// Resolve authored layer ordinal to an actual bound active-source
        /// handle only at an existing Control-owned, Worker-parked boundary.
        pub fn sceneEdgeSourceBinding(self: *Route, identity: AttachmentIdentity, layer_index: usize) !?TraceSourceBinding {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            const custody = owned.bank orelse return error.InvalidState;
            if (owned.phase != .scene_running or !custody.edge_mode or !custody.worker.gate.parked(custody.worker.epoch, custody.park orelse return error.InvalidState)) return error.InvalidState;
            const owner = custody.owner orelse return error.InvalidState;
            const group = owner.active_group orelse return null;
            const generation = owner.generation orelse return error.InvalidState;
            const tables = generation.loaded.tables;
            const segment = for (tables.segments) |segment| {
                if (segment.key.id == owner.rendering_segment) break segment;
            } else return error.InvalidState;
            if (layer_index >= segment.layers.count) return error.InvalidArgument;
            const layer = tables.layers[segment.layers.first + layer_index];
            if (layer.required != 1) return error.InvalidMode;
            for (generation.windows) |optional| if (optional) |window| {
                if (window.group) |bound| if (bound.eql(group) and window.binding.layer == layer.key.id)
                    return .{ .handle = window.binding.handle, .layer = window.binding.layer, .sound = window.binding.sound, .segment = window.binding.segment };
            };
            return error.InvalidState;
        }
        /// Install immutable test-only observers before callbacks exist.
        /// The Render observer must remain nonblocking and allocation/I/O free.
        pub fn observeSceneEdgePublication(self: *Route, identity: AttachmentIdentity, publication: audio.runtime.streaming.stream.PublicationHook, render: audio.runtime.streaming.stream.VisibilityAttemptHook) !*audio.runtime.streaming.Service {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            const custody = owned.bank orelse return error.InvalidState;
            if (owned.phase != .bank_bound or !custody.edge_mode or owned.backend.callback_registered or owned.renderer.device_callbacks_active.load(.acquire)) return error.InvalidState;
            const service = custody.owner.?.generation.?.service orelse return error.InvalidState;
            if (service.test_publication_hook != null or service.test_visibility_attempt != null) return error.InvalidState;
            service.test_publication_hook = publication;
            service.test_visibility_attempt = render;
            return service;
        }
        /// Only called by the Control publication hook while Worker is parked.
        pub fn sceneEdgeIsActiveSource(self: *Route, identity: AttachmentIdentity, slot: u16, generation: u64) !bool {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            const custody = owned.bank orelse return error.InvalidState;
            if (owned.phase != .scene_running or !custody.edge_mode or !custody.worker.gate.parked(custody.worker.epoch, custody.park orelse return error.InvalidState)) return error.InvalidState;
            const owner = custody.owner orelse return error.InvalidState;
            const group = owner.active_group orelse return false;
            for (owner.generation.?.windows) |optional| if (optional) |window| {
                if (window.group) |bound| if (bound.eql(group) and window.binding.handle.index == slot and window.binding.handle.generation == generation) return true;
            };
            return false;
        }
        /// Observe the existing Control collection gap; never alter Render facts.
        pub fn observeSceneEdgeCollect(self: *Route, identity: AttachmentIdentity, hook: audio.music.MusicRuntime.CollectHook) !void {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            if (owned.phase != .bank_bound or !(owned.bank orelse return error.InvalidState).edge_mode or
                owned.bank.?.owner.?.test_collect_hook != null) return error.InvalidState;
            owned.bank.?.owner.?.test_collect_hook = hook;
        }
        /// Test hook reads authored onset only while Control owns the parked Worker.
        pub fn initialPendingOnset(self: *Route, identity: AttachmentIdentity) !u64 {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            const custody = owned.bank orelse return error.InvalidState;
            if (owned.phase != .scene_running or !custody.edge_mode or
                !custody.worker.gate.parked(custody.worker.epoch, custody.park orelse return error.InvalidState)) return error.InvalidState;
            const pending = custody.owner.?.pending orelse return error.InvalidState;
            if (!std.meta.eql(pending.request_ticket orelse return error.InvalidState, custody.start_ticket orelse return error.InvalidState)) return error.InvalidState;
            const transition = pending.transition orelse return error.InvalidState;
            if (transition.cursor.phases.count != 1 or transition.cursor.phases.items[0].kind != .target_entry) return error.InvalidState;
            return transition.cursor.phases.items[0].execute_frame;
        }
        pub const RetainedEdgeIdentity = struct {
            generation: u64,
            transport_epoch: u64,
            request_id: u64,
            source: audio.runtime.GroupHandle,
            target: audio.runtime.GroupHandle,
            segment: u64,
            cue: u64,
            occurrence: u16,
            bindings: [4]?struct { sound: u64, layer: u64, segment: u64, cue: u64, occurrence: u16, source_cursor: u64, handle: audio.runtime.streaming.Handle } = @splat(null),
        };
        pub fn retainedEdgeIdentity(self: *Route, identity: AttachmentIdentity, check_wrong_group: bool) !?RetainedEdgeIdentity {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            const custody = owned.bank orelse return error.InvalidState;
            if (owned.phase != .scene_running or !custody.edge_mode or
                !custody.worker.gate.parked(custody.worker.epoch, custody.park orelse return error.InvalidState)) return error.InvalidState;
            const preparing = custody.owner.?.preparing orelse return null;
            const edge = preparing.edge_candidate orelse return null;
            const target = edge.target;
            const bindings = target.bindings[0..target.binding_count];
            if (check_wrong_group) {
                try target.generation.validateRetainedSceneEdgeBindingsCounted(target.request_id, target.entry, target.group, bindings);
                var wrong = target.group;
                wrong.generation +%= 1;
                if (wrong.generation == 0) wrong.generation = 1;
                var rejected = false;
                target.generation.validateRetainedSceneEdgeBindingsCounted(target.request_id, target.entry, wrong, bindings) catch |err| {
                    if (err != error.InvalidState) return err;
                    rejected = true;
                };
                if (!rejected) return error.InvalidBoundary;
            }
            var result: RetainedEdgeIdentity = .{ .generation = target.runtime_generation, .transport_epoch = target.transport_epoch, .request_id = target.request_id, .source = edge.source_group, .target = target.group, .segment = target.entry.segment, .cue = target.entry.cue, .occurrence = target.entry.occurrence };
            for (bindings, 0..) |binding, i| result.bindings[i] = .{ .sound = binding.sound, .layer = binding.layer, .segment = binding.segment, .cue = binding.cue, .occurrence = binding.occurrence, .source_cursor = binding.source_cursor, .handle = binding.handle };
            return result;
        }
        /// Passive read at the real before_schedule_prepare test checkpoint.
        pub fn sceneEdgePlanningOnset(self: *Route, identity: AttachmentIdentity) !u64 {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            const custody = owned.bank orelse return error.InvalidState;
            if (owned.phase != .scene_running or !custody.edge_mode or custody.edge_ticket == null or
                !custody.worker.gate.parked(custody.worker.epoch, custody.park orelse return error.InvalidState)) return error.InvalidState;
            const owner = custody.owner.?;
            if (owner.pending != null or owner.preparing == null) return error.InvalidState;
            const plan = owner.generation.?.scratch_plan.?;
            if (plan.rule_id != owner.scene_edge_id or plan.fade_frames != 6000) return error.InvalidState;
            return plan.execute_frame;
        }
        pub fn sceneEdgeFacts(self: *Route, identity: AttachmentIdentity) !?bank_binding.Custody.EdgeFacts {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            if (owned.phase != .scene_running) return error.InvalidState;
            return owned.bank.?.edgeFacts();
        }
        pub fn checkInitialRestrictions(self: *Route, identity: AttachmentIdentity) !bool {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            return owned.bank.?.checkInitialRestrictions();
        }
        pub fn observeInitialScenePcm(self: *Route, identity: AttachmentIdentity, hook: Backend.TestPcm) !void {
            const owned = self.storage();
            try owned.checkThread();
            try owned.checkAttachment(identity);
            if ((owned.phase != .bank_bound and owned.phase != .scene_open) or owned.backend.test_pcm != null) return error.InvalidState;
            const token = try owned.renderer.acquireDeviceQuiescence();
            defer owned.renderer.releaseDeviceQuiescence(token) catch unreachable;
            if (owned.backend.callback_registered) return error.InvalidState;
            owned.backend.test_pcm = hook;
        }
        fn countCallback(raw: *anyopaque, event: Backend.TestCallbackEvent) void {
            const counter: *std.atomic.Value(u64) = @ptrCast(@alignCast(raw));
            if (event == .enter) _ = counter.fetchAdd(1, .monotonic);
        }
        pub fn holdQuiescence(self: *Route) !audio.RuntimeRenderer.DeviceQuiescence {
            const owned = self.storage();
            try owned.checkThread();
            if (owned.phase != .created and owned.phase != .music_attached and owned.phase != .music_closing) return error.InvalidState;
            return owned.renderer.acquireDeviceQuiescence();
        }
        pub fn releaseQuiescence(self: *Route, token: audio.RuntimeRenderer.DeviceQuiescence) !void {
            const owned = self.storage();
            try owned.checkThread();
            try owned.renderer.releaseDeviceQuiescence(token);
        }
        pub fn failStartAfterCallback(self: *Route) !void {
            const owned = self.storage();
            try owned.checkThread();
            if (owned.phase != .open and owned.phase != .music_open and owned.phase != .scene_open) return error.InvalidState;
            owned.backend.test_start_driver = Backend.DriverTest.renderThenFailStart;
        }
        /// Real native stop emits the existing notification, not a fake signal.
        pub fn notifyMusicDeviceStopped(self: *Route) !void {
            const owned = self.storage();
            try owned.checkThread();
            if (owned.phase != .music_running) return error.InvalidState;
            try Backend.DriverTest.stopDriver(&owned.backend);
        }
        /// Stop/uninit/join a real started null driver, then hold a genuine Q
        /// to prove close retains Music when final host exclusion is contested.
        pub fn stopMusicAndHoldQuiescence(self: *Route) !audio.RuntimeRenderer.DeviceQuiescence {
            const owned = self.storage();
            try owned.checkThread();
            if (owned.phase != .music_running) return error.InvalidState;
            owned.backend.stop();
            owned.phase = .music_closing;
            return owned.renderer.acquireDeviceQuiescence();
        }
        pub fn stopInitialSceneAndHoldQuiescence(self: *Route) !audio.RuntimeRenderer.DeviceQuiescence {
            const owned = self.storage();
            try owned.checkThread();
            if (owned.phase != .scene_running) return error.InvalidState;
            owned.backend.stop();
            owned.phase = .bank_closing;
            return owned.renderer.acquireDeviceQuiescence();
        }
        pub fn failStopOnce(self: *Route) !void {
            const owned = self.storage();
            try owned.checkThread();
            if (owned.phase != .running and owned.phase != .music_running and owned.phase != .scene_running) return error.InvalidState;
            owned.backend.test_fail_stop_once = true;
        }
    } else struct {};
};

const Storage = struct {
    epoch: u64,
    owner: ?*music.MusicRuntime,
    bank: ?*bank_binding.Custody,
    attachment: ?Route.AttachmentIdentity,
    loss_accepted: bool,
    allocator: std.mem.Allocator,
    thread: std.Thread.Id,
    config: audio.device.DeviceConfig,
    control: *audio.ControlRuntime,
    renderer: audio.RuntimeRenderer,
    backend: Backend,
    phase: Route.Phase,
    first_error: ?anyerror,
    final_status: ?Route.Status,
    fn closeMusic(self: *Storage) !Route.Status {
        errdefer |err| self.remember(err);
        const owner = self.owner orelse return error.InvalidState;
        // Finalization may already have destroyed Control internals before a
        // later error. Never re-enter shutdown/tick/drainStatus on that retry.
        if (self.phase != .music_finalizing) {
            self.phase = .music_closing;
            try owner.shutdown();
            self.backend.stop(); // actual native stop/uninit/join, including errors
            if (self.backend.loss_signal.pending.load(.acquire)) {
                self.remember(error.DeviceLossObserved);
                try self.backend.serviceDeviceLoss(.restart_at_bar);
                // The backend may now own a Q transferred into Music's event.
                // No new tick/preparation may precede renewed shutdown intent.
                try owner.shutdown();
            }
        }
        if ((self.backend.state != .closed and self.backend.state != .stopped and self.backend.state != .lost) or
            self.backend.context_initialized or self.backend.callback_registered or
            self.renderer.device_callbacks_active.load(.acquire)) return error.CleanupPending;
        if (self.phase != .music_finalizing) {
            // Accept a transferred loss token BEFORE acquiring a fresh Q. This
            // tick is permitted only after real callback joins, never running.
            _ = try owner.controlTickV1(audio.runtime.max_control_drain);
            if (self.backend.loss_signal.pending.load(.acquire)) {
                self.loss_accepted = self.backend.loss_queued and owner.deviceEpochAcceptedV1(self.backend.adapter.device_epoch);
                if (!self.loss_accepted or (try owner.deviceRecoveryStatusV1()).stage != .stopped) return error.DrainPending;
            }
        }
        const token = try self.renderer.acquireDeviceQuiescence();
        defer self.renderer.releaseDeviceQuiescence(token) catch @panic("music route quiescence release failed");
        if (self.phase != .music_finalizing) {
            try self.backend.adapter.drainShutdownQuiescent(token);
            _ = try owner.controlTickV1(audio.runtime.max_control_drain);
            if (!emptyMusicDrained(try owner.drainStatusV1())) return error.DrainPending;
        }
        const accounting = self.backend.adapter.accounting();
        if (accounting.pending_frames != 0 or accounting.generated_frames != try std.math.add(u64, accounting.submitted_frames, accounting.flushed_frames)) return error.InvalidBoundary;
        self.phase = .music_finalizing;
        _ = try owner.destroyQuiescent();
        self.owner = null;
        // Music performed Control.destroy. Route.destroy frees its allocation
        // only. No subsequent fallible operation may revisit the dead owner.
        self.phase = .closed;
        self.final_status = self.observe(accounting);
        return self.final_status.?;
    }
    fn checkAttachment(self: *const Storage, identity: Route.AttachmentIdentity) !void {
        const actual = self.attachment orelse return error.InvalidState;
        if (!std.meta.eql(actual, identity)) return error.StaleRoute;
    }
    fn checkThread(self: *const Storage) !void {
        if (std.Thread.getCurrentId() != self.thread) return error.WrongThread;
    }
    fn remember(self: *Storage, err: anyerror) void {
        if (self.first_error == null) self.first_error = err;
    }
    fn observe(self: *const Storage, accounting: ?audio.device.RuntimeAccounting) Route.Status {
        // Independent observations while running, not a coherent audio snapshot.
        return .{ .route_epoch = self.epoch, .attachment = self.attachment, .phase = self.phase, .first_error = self.first_error, .render_frame = self.renderer.renderFrame(), .callbacks = self.renderer.telemetry.callback_count.load(.acquire), .callback_registered = self.backend.callback_registered, .explicit_context_live = self.backend.context_initialized, .device_open = self.backend.state == .open or self.backend.state == .running or self.backend.state == .reopening, .loss_observed = self.backend.loss_signal.pending.load(.acquire), .loss_accepted = self.loss_accepted, .cleanup_complete = self.phase == .closed, .accounting = accounting };
    }
};

// Fail closed for every currently public drain obligation. New nonnumeric
// fields require an explicit decision rather than being silently ignored.
fn emptyMusicDrained(drain: music.MusicRuntimeDrainStatusV1) bool {
    inline for (std.meta.fields(music.MusicRuntimeDrainStatusV1)) |field| {
        const value = @field(drain, field.name);
        if (comptime std.mem.eql(u8, field.name, "version")) {
            if (value != 1) return false;
        } else if (comptime std.mem.eql(u8, field.name, "shutting_down") or std.mem.eql(u8, field.name, "control_drained")) {
            if (!value) return false;
        } else if (comptime std.mem.eql(u8, field.name, "last_error")) {
            if (value != null) return false;
        } else switch (@typeInfo(field.type)) {
            .bool => if (value) return false,
            .int => if (value != 0) return false,
            else => @compileError("Review new Music drain obligation"),
        }
    }
    return true;
}
