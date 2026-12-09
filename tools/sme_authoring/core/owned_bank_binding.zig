//! Private fixed-Worker custody. Explicit load/retire, initial and selected-edge profiles.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const bank = @import("sme-bank");
const Gate = @import("sme-author-live-mailbox").WorkerGate;
const Provider = music.BankSourceProviderV2;
const Binding = std.meta.Elem(@FieldType(@FieldType(music.MusicRuntimeConfigV1, "crossfade"), "bindings"));

// Test observation never supplies readiness, gate prefixes, runtime results, or
// custody acknowledgements. Caller retains observer storage through real join.
pub const SchedulePoint = enum { worker_enter, worker_returned, worker_deferred, park_ack_before, park_ack_after, control_enter, control_leave, owner_destroyed, worker_joined, provider_destroy_before };
pub const ScheduleObserver = struct { context: *anyopaque, call: *const fn (*anyopaque, SchedulePoint) void };
const TestObserver = if (@import("builtin").is_test) ?ScheduleObserver else void;
fn observe(hook: TestObserver, point: SchedulePoint) void {
    if (@import("builtin").is_test) if (hook) |value| value.call(value.context, point);
}

pub const Options = struct { test_schedule: TestObserver = if (@import("builtin").is_test) null else {}, io: std.Io, context: u64 = 1, seed: u64 = 1, transition_ids: [4]u64, test_fault: if (@import("builtin").is_test) @FieldType(Provider, "fault") else void = if (@import("builtin").is_test) .{} else {} };
pub const EdgeOptions = struct {
    test_schedule: TestObserver = if (@import("builtin").is_test) null else {},
    io: std.Io,
    context: u64 = 1,
    seed: u64 = 1,
    transition_ids: []const u64,
    selected_transition: u64,
    test_fault: if (@import("builtin").is_test) @FieldType(Provider, "fault") else void = if (@import("builtin").is_test) .{} else {},
};
const Mode = enum { retirement, initial, edge };
const EdgePhaseReceipt = @FieldType(std.meta.Child(@FieldType(music.MusicRuntime, "scene_edge_origin")), "receipt");
const EdgePhaseToken = @FieldType(EdgePhaseReceipt, "token");
const ScheduleRecord = audio.runtime.scheduler.trace.ScheduleRecord;
pub const Status = struct {
    phase: enum { loading, loaded_for_retirement, load_failed, closing, finalizing, joining, closed },
    source_hash: [32]u8,
    content_hash: [32]u8,
    playable: bool = false, // Full scene transition playback is still unavailable.
    initial_playback_available: bool,
    initial_start_frame: ?u64,
    initial_stop_frame: ?u64,
    initial_terminal_failure: ?music.MusicRuntimeFailureV1,
    initial_start_receipt: ?music.MusicRuntimeReceiptV1,
    initial_stop_receipt: ?music.MusicRuntimeReceiptV1,
    edge_playback_available: bool,
    edge_receipt: ?music.MusicRuntimeReceiptV1,
    edge_frame: ?u64,
    edge_settled: bool,
    edge_late_deferrals: u64,
    stream_faults: u64,
    worker_calls: u64,
    worker_deferrals: u64,
    worker_joined: bool,
    worker_error: ?anyerror,
    control_error: ?anyerror,
    load_failure: ?music.MusicRuntimeFailureV1,
    load_submitted: bool,
    provider_counts: @FieldType(Provider, "counts"),
};

const Stream = audio.runtime.streaming.stream;
const SupplyPoint = enum { supply, worker_selected, worker_enter, worker_returned, control_enter, control_resume, park_ack };
const SupplyTrace = struct {
    point: SupplyPoint = .supply,
    frame: u64 = 0,
    job: u64 = 0,
    returned: ?Stream.TestSupplyReturn = null,
};
const WindowTrace = struct {
    sound: u64 = 0,
    layer: u64 = 0,
    handle: ?Stream.Handle = null,
    consumed: u64 = 0,
    control_consumed: u64 = 0,
    visible: u64 = 0,
};
pub const Custody = struct {
    schedule: TestObserver,
    allocator: std.mem.Allocator,
    control: *audio.ControlRuntime,
    renderer: *audio.RuntimeRenderer,
    provider: ?*Provider,
    compiled: []u8,
    control_error: ?anyerror = null,
    worker: *Worker,
    owner: ?*music.MusicRuntime,
    ticket: ?music.MusicLoadTicketV1 = null,
    submitted: bool = false,
    reference: ?music.MusicBankRefV1 = null,
    unload_requested: bool = false,
    shutdown_started: bool = false,
    park: ?u64 = null,
    phase: @FieldType(Status, "phase") = .loading,
    source_hash: [32]u8,
    content_hash: [32]u8,
    load_failure: ?music.MusicRuntimeFailureV1 = null,
    counts: @FieldType(Provider, "counts") = .{},
    accounting: ?audio.device.RuntimeAccounting = null,
    initial_mode: bool = false,
    edge_mode: bool = false,
    edge_ticket: ?music.MusicRequestTicketV1 = null,
    edge_receipt: ?music.MusicRuntimeReceiptV1 = null,
    edge_frame: ?u64 = null,
    edge_settled: bool = false,
    edge_late_deferrals: u64 = 0,
    test_edge_token: if (@import("builtin").is_test) ?EdgePhaseToken else void = if (@import("builtin").is_test) null else {},
    test_initial_token: if (@import("builtin").is_test) ?EdgePhaseToken else void = if (@import("builtin").is_test) null else {},
    test_initial_observation_cursor: if (@import("builtin").is_test) usize else void = if (@import("builtin").is_test) 0 else {},
    test_initial_cancel_receipt: if (@import("builtin").is_test) ?ScheduleRecord else void = if (@import("builtin").is_test) null else {},
    test_edge_cancelled: if (@import("builtin").is_test) ?EdgePhaseReceipt else void = if (@import("builtin").is_test) null else {},
    test_edge_executed: if (@import("builtin").is_test) bool else void = if (@import("builtin").is_test) false else {},
    test_edge_outcome: if (@import("builtin").is_test) ?music.MusicRuntime.SceneEdgeTickOutcomeV1 else void = if (@import("builtin").is_test) null else {},
    test_edge_facts: if (@import("builtin").is_test) ?EdgeFacts else void = if (@import("builtin").is_test) null else {},
    test_supply: if (@import("builtin").is_test) [128]SupplyTrace else void = if (@import("builtin").is_test) @splat(.{}) else {},
    test_supply_count: if (@import("builtin").is_test) u64 else void = if (@import("builtin").is_test) 0 else {},
    test_windows: if (@import("builtin").is_test) [16]WindowTrace else void = if (@import("builtin").is_test) @splat(.{}) else {},
    test_window_frame: if (@import("builtin").is_test) u64 else void = if (@import("builtin").is_test) 0 else {},
    test_freeze_frame: if (@import("builtin").is_test) u64 else void = if (@import("builtin").is_test) 0 else {},
    test_freeze_reason: if (@import("builtin").is_test) u8 else void = if (@import("builtin").is_test) 0 else {},
    test_supply_frozen: if (@import("builtin").is_test) bool else void = if (@import("builtin").is_test) false else {},
    initial_armed: bool = false,
    initial_primed: bool = false,
    loss_accepted: bool = false,
    initial_state: music.MusicStateId,
    start_ticket: ?music.MusicRequestTicketV1 = null,
    stop_ticket: ?music.MusicRequestTicketV1 = null,
    start_frame: ?u64 = null,
    stop_frame: ?u64 = null,
    terminal_failure: ?music.MusicRuntimeFailureV1 = null,
    start_receipt: ?music.MusicRuntimeReceiptV1 = null,
    stop_receipt: ?music.MusicRuntimeReceiptV1 = null,
    stream_faults: u64 = 0,

    pub fn create(a: std.mem.Allocator, control: *audio.ControlRuntime, renderer: *audio.RuntimeRenderer, epoch: u64, compiled: []const u8, options: Options) !*Custody {
        return createMode(a, control, renderer, epoch, compiled, options, &options.transition_ids, .retirement, false);
    }
    pub fn createInitial(a: std.mem.Allocator, control: *audio.ControlRuntime, renderer: *audio.RuntimeRenderer, epoch: u64, compiled: []const u8, options: Options) !*Custody {
        return createMode(a, control, renderer, epoch, compiled, options, &options.transition_ids, .initial, false);
    }
    pub fn createEdge(a: std.mem.Allocator, control: *audio.ControlRuntime, renderer: *audio.RuntimeRenderer, epoch: u64, compiled: []const u8, options: EdgeOptions) !*Custody {
        return createMode(a, control, renderer, epoch, compiled, options, options.transition_ids, .edge, false);
    }
    pub fn createEdgeTracks(a: std.mem.Allocator, control: *audio.ControlRuntime, renderer: *audio.RuntimeRenderer, epoch: u64, compiled: []const u8, options: EdgeOptions) !*Custody {
        return createMode(a, control, renderer, epoch, compiled, options, options.transition_ids, .edge, true);
    }
    fn createMode(a: std.mem.Allocator, control: *audio.ControlRuntime, renderer: *audio.RuntimeRenderer, epoch: u64, compiled: []const u8, options: anytype, ids: []const u64, comptime mode: Mode, comptime variable_tracks: bool) !*Custody {
        if (compiled.len == 0 or compiled.len > 16 * 1024 * 1024) return error.ResourceLimitExceeded;
        // Validate original bytes before provider allocation; never rewrite fades
        // or infer a different graph to fit an older live admission contract.
        var loaded = try bank.MusicBank.load(a, compiled);
        var loaded_live = true;
        defer if (loaded_live) loaded.deinit();
        const tables = loaded.tables;
        if (tables.sounds.len != 16 or loaded.bus_graph != null or ids.len == 0 or ids.len > 8 or ids.len != tables.transitions.len) return error.UnsupportedSceneBank;
        if (mode == .edge) {
            if (tables.states.len < 2 or tables.states.len > 8) return error.UnsupportedSceneBank;
        } else if (tables.states.len != 4 or tables.transitions.len != 4) return error.UnsupportedSceneBank;
        for (tables.sounds) |sound| if (sound.storage != .streaming) return error.UnsupportedSceneBank;
        var bindings: [8]Binding = undefined;
        for (ids, 0..) |id, i| {
            if (id == 0) return error.UnsupportedSceneBank;
            for (ids[0..i]) |prior| if (prior == id) return error.UnsupportedSceneBank;
            var found = false;
            for (tables.transitions) |transition| if (transition.key.id == id) {
                if (transition.overlap_frames != 6000 or transition.fade_ticks == 0) return error.UnsupportedSceneBank;
                found = true;
            };
            if (!found) return error.UnsupportedSceneBank;
            bindings[i] = .{ .transition_id = id, .curve = .linear };
        }
        for (tables.transition_paths) |path| if (path.handoff != .continuous) return error.UnsupportedSceneBank;
        const copied = try a.dupe(u8, compiled);
        errdefer a.free(copied);
        const provider = try Provider.create(a, copied, if (@import("builtin").is_test) options.test_fault else .{});
        errdefer provider.destroy() catch @panic("unpublished provider retained custody");
        const self = try a.create(Custody);
        errdefer a.destroy(self);
        const worker = try Worker.create(a, options.io, epoch, options.test_schedule);
        errdefer worker.abortAndDestroy();
        const config: music.MusicRuntimeConfigV1 = .{
            .context = options.context,
            .seed = options.seed,
            .kind = .authoring,
            .control_driver = .integrated,
            .quantum_frames = 256,
            .streaming_reservation = .release_profile,
            .crossfade = .{ .bindings = bindings[0..ids.len] },
        };
        const owner = switch (mode) {
            .edge => if (variable_tracks) try music.MusicRuntime.createSceneEdgeTracksV1(a, control, renderer, config, options.selected_transition) else try music.MusicRuntime.createSceneEdgeV1(a, control, renderer, config, options.selected_transition),
            .initial => try music.MusicRuntime.createSceneInitialV1(a, control, renderer, config),
            .retirement => try music.MusicRuntime.createV1(a, control, renderer, config),
        };
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(compiled, &hash, .{});
        self.* = .{ .schedule = options.test_schedule, .allocator = a, .control = control, .renderer = renderer, .provider = provider, .compiled = copied, .worker = worker, .owner = owner, .source_hash = hash, .content_hash = loaded.content_hash, .initial_mode = mode != .retirement, .edge_mode = mode == .edge, .initial_state = @enumFromInt(tables.states[loaded.metadata.initial_state].key.id) };
        loaded.deinit();
        loaded_live = false;
        worker.publish(owner); // no allocator or fallible work follows publication
        return self;
    }
    pub fn beginLoadParked(self: *Custody, compiled: []const u8) !void {
        if (!self.worker.gate.parked(self.worker.epoch, self.park orelse return error.InvalidState)) return error.InvalidState;
        self.ticket = try self.owner.?.loadBankWithSourcesV2(compiled, self.provider.?.provider());
        self.submitted = true;
    }
    fn ensurePark(self: *Custody) !bool {
        if (self.park == null) self.park = self.worker.gate.requestPark(self.worker.epoch) catch |err| switch (err) {
            error.ProgressPending => return false,
            else => return err,
        };
        return self.worker.gate.parked(self.worker.epoch, self.park.?);
    }
    fn resumeWorker(self: *Custody) !void {
        self.recordPoint(.control_resume);
        try self.worker.gate.resumeAfterPending(self.worker.epoch, self.park orelse return error.InvalidState);
        self.park = null;
        if (@import("builtin").is_test) _ = self.worker.test_resumes.fetchAdd(1, .release);
    }
    fn collectLoad(self: *Custody) !void {
        if (self.ticket) |ticket| switch (try self.owner.?.pollLoad(ticket)) {
            .pending => {},
            .ready => |ready| {
                if (!std.mem.eql(u8, &ready.content_hash, &self.content_hash)) return error.InvalidBoundary;
                self.reference = ready.bank;
                try self.owner.?.acknowledgeLoad(ticket);
                self.ticket = null;
                if (self.phase == .loading) self.phase = .loaded_for_retirement;
            },
            .failed => |failure| {
                self.load_failure = failure;
                try self.owner.?.acknowledgeLoad(ticket);
                self.ticket = null;
                if (self.phase == .loading) self.phase = .load_failed;
            },
        };
        self.counts = self.provider.?.counts; // exact park excludes provider writes
    }
    pub fn prepare(self: *Custody) !bool {
        if (self.phase != .loading) return self.phase == .loaded_for_retirement or self.phase == .load_failed;
        if (!try self.ensurePark()) return false;
        defer self.resumeWorker() catch |err| {
            self.control_error = err;
        };
        observe(self.schedule, .control_enter);
        defer observe(self.schedule, .control_leave);
        if (self.ticket == null) try self.beginLoadParked(self.compiled);
        _ = try self.owner.?.controlTickV1(audio.runtime.max_control_drain);
        try self.collectLoad();
        return self.phase != .loading;
    }
    fn recordPoint(self: *Custody, point: SupplyPoint) void {
        if (!@import("builtin").is_test) return;
        if (!self.edge_mode or self.test_supply_frozen) return;
        self.test_supply[self.test_supply_count % 128] = .{ .frame = self.renderer.renderFrame(), .point = point };
        self.test_supply_count += 1;
    }
    fn recordSupply(raw: *anyopaque, value: Stream.TestSupplyReturn) void {
        if (!@import("builtin").is_test) return;
        const self: *Custody = @ptrCast(@alignCast(raw));
        if (self.test_supply_frozen) return;
        self.test_supply[self.test_supply_count % 128] = .{ .frame = self.renderer.renderFrame(), .returned = value };
        self.test_supply_count += 1;
    }
    fn recordWorkerJob(raw: *anyopaque, job: u64) void {
        if (!@import("builtin").is_test) return;
        const self: *Custody = @ptrCast(@alignCast(raw));
        if (self.test_supply_frozen) return;
        self.test_supply[self.test_supply_count % 128] = .{ .frame = self.renderer.renderFrame(), .job = job, .point = .worker_selected };
        self.test_supply_count += 1;
    }
    fn recordWindows(self: *Custody) void {
        if (!@import("builtin").is_test) return;
        if (self.test_supply_frozen or !self.edge_mode) return;
        const generation = self.owner.?.generation orelse return;
        const service = generation.service orelse return;
        self.test_windows = @splat(.{});
        self.test_window_frame = self.renderer.renderFrame();
        var i: usize = 0;
        for (generation.windows) |slot| if (slot) |window| {
            if (i == self.test_windows.len) break;
            const source = service.renderSource(window.binding.handle) catch continue;
            self.test_windows[i] = .{ .sound = window.binding.sound, .layer = window.binding.layer, .handle = window.binding.handle, .consumed = source.ring.consumed.load(.acquire), .control_consumed = source.ring.control_consumed.load(.acquire), .visible = source.ring.renderProduced() };
            i += 1;
        };
    }
    fn tick(self: *Custody) !void {
        self.recordWindows();
        if (self.initial_armed and self.edge_mode) {
            const outcome = try self.owner.?.controlTickSceneEdgeV1(audio.runtime.max_control_drain);
            if (@import("builtin").is_test) self.test_edge_outcome = outcome;
            if (outcome.deferred != null) self.edge_late_deferrals += 1;
        } else if (self.initial_armed) _ = try self.owner.?.controlTickSceneInitialV1(audio.runtime.max_control_drain) else _ = try self.owner.?.controlTickV1(audio.runtime.max_control_drain);
    }
    pub fn armInitial(self: *Custody) !bool {
        if (self.edge_mode) return error.InvalidMode;
        return self.arm();
    }
    pub fn armEdge(self: *Custody) !bool {
        if (!self.edge_mode) return error.InvalidMode;
        return self.arm();
    }
    fn arm(self: *Custody) !bool {
        if (!self.initial_mode or self.phase != .loaded_for_retirement) return error.InvalidState;
        if (self.initial_primed) return true;
        if (!try self.ensurePark()) return false;
        defer self.resumeWorker() catch |err| {
            self.control_error = err;
        };
        if (!self.initial_armed) {
            const token = try self.renderer.acquireDeviceQuiescence();
            defer self.renderer.releaseDeviceQuiescence(token) catch unreachable;
            if (self.edge_mode) try self.owner.?.admitSceneEdgeV1(token) else try self.owner.?.admitSceneInitialV1(token);
            if (@import("builtin").is_test) if (self.edge_mode) {
                self.worker.test_custody = self;
                const service = self.owner.?.generation.?.service.?;
                service.test_supply_return_hook = .{ .context = self, .call = recordSupply };
                service.test_worker_hook = .{ .context = self, .call = recordWorkerJob };
            };
            self.initial_armed = true;
        }
        try self.tick();
        self.initial_primed = true;
        return true;
    }
    pub fn initialTurn(self: *Custody, command: enum { pump, start, stop }) !bool {
        if (self.edge_mode) return error.InvalidMode;
        return self.turn(@enumFromInt(@intFromEnum(command)));
    }
    pub fn edgeTurn(self: *Custody, command: enum { pump, start, stop, transition }) !bool {
        if (!self.edge_mode) return error.InvalidMode;
        return self.turn(@enumFromInt(@intFromEnum(command)));
    }
    fn configureVisibilityDiagnostic(self: *Custody) void {
        const diag = audio.runtime.streaming.LiveVisibilityDiagnostic;
        if (!diag.enabled) return;
        const owner = self.owner orelse return;
        const generation = owner.generation orelse return;
        const group = owner.active_group orelse return;
        const start = self.start_frame orelse return;
        const tables = generation.loaded.tables;
        const segment = for (tables.segments) |segment| {
            if (segment.key.id == owner.rendering_segment) break segment;
        } else return;
        const layer = for (tables.layers[segment.layers.first..][0..segment.layers.count]) |layer| {
            if (layer.required == 1) break layer;
        } else return;
        const rule = for (tables.transitions) |rule| {
            if (rule.key.id == owner.scene_edge_id) break rule;
        } else return;
        if (rule.paths.count != 1) return;
        const cue = tables.cues[tables.transition_paths[rule.paths.first].source_exit];
        for (generation.windows) |optional| if (optional) |window| {
            const owned = window.group orelse continue;
            if (!owned.eql(group) or window.binding.layer != layer.key.id) continue;
            if (cue.frame < window.binding.source_cursor) return;
            const first_cue = start + cue.frame - window.binding.source_cursor;
            _ = diag.configure(.{ .slot = window.binding.handle.index, .generation = window.binding.handle.generation, .layer = layer.key.id, .first_cue = first_cue, .required_end = cue.frame + cue.tail_frames - window.binding.source_cursor, .window_start = first_cue -| 4096, .window_end = first_cue + 512 });
            return;
        };
    }
    fn turn(self: *Custody, command: enum { pump, start, stop, transition }) !bool {
        if (!self.initial_primed or self.phase != .loaded_for_retirement) return error.InvalidState;
        if (!try self.ensurePark()) return false;
        defer self.resumeWorker() catch |err| {
            self.control_error = err;
        };
        const owner = self.owner.?;
        self.recordPoint(.control_enter);
        switch (command) {
            .transition => {
                if (!self.edge_mode or self.edge_ticket != null or self.start_frame == null or self.stop_ticket != null) return error.InvalidState;
                if (music.GraphLiveDiagnostic.enabled) music.GraphLiveDiagnostic.recordCritical(.{ .kind = "submit_before", .render = self.renderer.renderFrame(), .control = owner.control_frame, .tick = owner.tick });
                self.edge_ticket = owner.transitionSceneEdgeV1(self.reference.?) catch |err| {
                    if (music.GraphLiveDiagnostic.enabled) music.GraphLiveDiagnostic.recordCritical(.{ .kind = "submit_rejected", .render = self.renderer.renderFrame(), .control = owner.control_frame, .tick = owner.tick, .reason = @errorName(err) });
                    return err;
                };
            },
            .pump => {},
            .start => {
                if (self.start_ticket != null) return error.UnsupportedCapability;
                self.start_ticket = try owner.start(self.reference.?, self.initial_state);
            },
            .stop => {
                if (self.stop_ticket != null or self.start_ticket == null) return error.InvalidState;
                self.stop_ticket = try owner.submitV1(self.reference.?, .{ .stop = .emergency_ramp });
            },
        }
        try self.tick();
        while (try owner.pollReceiptV1()) |receipt| {
            if (receipt.event != .terminal) continue;
            const is_start = if (self.start_ticket) |ticket| std.meta.eql(ticket, receipt.ticket) else false;
            const is_stop = if (self.stop_ticket) |ticket| std.meta.eql(ticket, receipt.ticket) else false;
            const is_edge = if (self.edge_ticket) |ticket| std.meta.eql(ticket, receipt.ticket) else false;
            if (!is_start and !is_stop and !is_edge) return error.InvalidBoundary;
            if (is_start) {
                if (self.start_receipt != null) return error.InvalidBoundary;
                self.start_receipt = receipt;
            } else if (is_edge) {
                if (self.edge_receipt != null) return error.InvalidBoundary;
                self.edge_receipt = receipt;
            } else {
                if (self.stop_receipt != null) return error.InvalidBoundary;
                self.stop_receipt = receipt;
            }
            if (music.GraphLiveDiagnostic.enabled) music.GraphLiveDiagnostic.recordCritical(.{ .kind = if (is_start) "start_terminal" else if (is_edge) "edge_terminal" else "stop_terminal", .render = self.renderer.renderFrame(), .control = owner.control_frame, .tick = owner.tick, .data = .{ receipt.ticket.request_id, 0, 0, 0, 0, 0, 0, 0 }, .reason = @tagName(receipt.event.terminal) });
            switch (receipt.event.terminal) {
                .executed => |value| {
                    if (is_start) self.start_frame = value.effective_frame else if (is_edge) self.edge_frame = value.effective_frame else self.stop_frame = value.effective_frame;
                    if (music.GraphLiveDiagnostic.enabled and is_start) music.GraphLiveDiagnostic.setFirstCue(value.effective_frame + 96000);
                    if (is_start) self.configureVisibilityDiagnostic();
                },
                .rejected => |reason| self.terminal_failure = reason,
                // Preserve actual terminal evidence. Cancellation or unchanged
                // never invents an audible start/stop frame.
                .unchanged, .cancelled_before_entry => {},
                .control_applied => return error.InvalidBoundary,
            }
        }
        if (self.edge_mode and self.edge_ticket != null and self.stop_ticket == null) self.edge_settled = try owner.sceneEdgeSettledV1();
        self.stream_faults = (try owner.snapshotV1()).stream_fault_count;
        self.counts = self.provider.?.counts;
        if (@import("builtin").is_test) if (self.edge_mode and !self.test_supply_frozen) {
            const frame = self.renderer.renderFrame();
            const cue_passed_uncollected = self.edge_ticket != null and self.edge_frame == null and self.start_frame != null and frame > self.start_frame.? + 96000 + 256;
            if (self.stream_faults != 0 or cue_passed_uncollected) {
                self.test_supply_frozen = true;
                self.test_freeze_frame = frame;
                self.test_freeze_reason = if (self.stream_faults != 0) 1 else 2;
            }
        };
        if (@import("builtin").is_test and self.edge_mode) self.test_edge_facts = try self.snapshotEdgeFacts();
        return true;
    }
    pub const EdgeFacts = struct {
        preparing: bool,
        published: bool,
        initial_pending: bool,
        initial_cancel_pending: bool,
        initial_cancel_receipt: ?ScheduleRecord,
        observation_lost: u64,
        outgoing: bool,
        retired_groups: usize,
        group_windows: usize,
        observed_render_frame: u64,
        pending_onset: ?u64,
        outgoing_end: ?u64,
        accepted_frame: u64,
        plan_id: ?u64,

        ready_complete: bool,
        unbound_windows: usize,
        retiring_windows: usize,
        has_active: bool,
        last_error: ?music.MusicRuntimeFailureV1,
        last_tick: ?music.MusicRuntime.SceneEdgeTickOutcomeV1,
        tail_proof: @FieldType(@typeInfo(@typeInfo(@FieldType(music.MusicRuntime, "generation")).optional.child).pointer.child, "test_tail_proof"),
        projection: @FieldType(music.MusicRuntime, "test_scene_edge_projection"),
        worker_max_consecutive_completed: u32,
        worker_worked: u64,
        worker_idle: u64,
        worker_parks: u64,
        worker_preempted_bursts: u64,
        worker_resumes: u64,
        stream_fault_detail: @FieldType(music.MusicRuntime, "stream_fault_detail"),
        supply_trace: [128]SupplyTrace,
        supply_count: u64,
        window_trace: [16]WindowTrace,
        window_frame: u64,
        freeze_frame: u64,
        freeze_reason: u8,
        schedule_tail: [16]?ScheduleRecord,
        published_token: ?EdgePhaseToken,
        cancelled_phase: ?EdgePhaseReceipt,
        executed_phase_seen: bool,
    };
    // Snapshot only while the normal turn already owns the exact parked gate.
    // A diagnostic query must not consume another Worker/Control handshake.
    fn snapshotEdgeFacts(self: *Custody) !EdgeFacts {
        if (!@import("builtin").is_test or !self.edge_mode or !self.initial_primed) return error.InvalidMode;
        if (!self.worker.gate.parked(self.worker.epoch, self.park orelse return error.InvalidState)) return error.InvalidState;
        const owner = self.owner.?;
        if (owner.pending) |pending| if (self.edge_ticket) |ticket| if (pending.request_ticket) |pending_ticket| {
            if (pending.operation == .transition and std.meta.eql(ticket, pending_ticket)) self.test_edge_token = pending.token;
        };
        if (owner.pending) |pending| if (self.start_ticket) |ticket| if (pending.request_ticket) |pending_ticket| {
            if (std.meta.eql(ticket, pending_ticket)) self.test_initial_token = pending.token;
        };
        // Copy only normally collected scheduler receipts. This does not poll
        // cancellation itself, mutate its references, or fabricate a result.
        if (owner.observation_count < self.test_initial_observation_cursor) return error.InvalidBoundary;
        for (owner.observations[self.test_initial_observation_cursor..owner.observation_count]) |entry| {
            if (entry != .event) continue;
            const record = entry.event;
            const token = self.test_initial_token orelse continue;
            if (record.kind == .cancel_too_late and record.context == token.context.value() and
                record.plan_id == token.plan_id.value() and record.phase_id == token.phase_id.value() and
                record.plan_epoch == token.plan_epoch.value() and record.transport_epoch == token.transport_epoch.value() and
                record.asset_generation == token.asset_generation.value())
            {
                if (self.test_initial_cancel_receipt != null) return error.InvalidBoundary;
                self.test_initial_cancel_receipt = record;
            }
        }
        self.test_initial_observation_cursor = owner.observation_count;
        // Observe the existing bounded diagnostic phase feed, never create a
        // receipt from a request or a sampled frame. This is test-only custody.
        while (owner.pollReceipt()) |receipt| switch (receipt) {
            .phase_terminal => |phase| if (self.test_edge_token) |token| {
                if (std.meta.eql(token, phase.token)) switch (phase.outcome) {
                    .executed => self.test_edge_executed = true,
                    .cancelled => {
                        if (self.test_edge_cancelled != null) return error.InvalidBoundary;
                        self.test_edge_cancelled = phase;
                    },
                };
            },
            else => {},
        };
        var schedule_tail: [16]?ScheduleRecord = @splat(null);
        var schedule_count: usize = 0;
        for (owner.observations[owner.observation_count -| 16..owner.observation_count]) |entry| {
            if (entry == .event) {
                schedule_tail[schedule_count % schedule_tail.len] = entry.event;
                schedule_count += 1;
            }
        }
        var retired: usize = 0;
        for (owner.retired_groups) |group| if (group != null) {
            retired += 1;
        };
        var windows: usize = 0;
        var unbound: usize = 0;
        var retiring: usize = 0;
        for (owner.generation.?.windows) |slot| if (slot) |window| {
            if (window.group != null) windows += 1 else unbound += 1;
            if (window.retiring) retiring += 1;
        };
        return .{
            .preparing = owner.preparing != null,
            .published = owner.pending != null and owner.pending.?.operation == .transition,
            .initial_pending = if (owner.pending) |pending| if (pending.request_ticket) |ticket| if (self.start_ticket) |start| std.meta.eql(ticket, start) else false else false else false,
            .initial_cancel_pending = if (owner.pending) |pending| pending.invalidation != null else false,
            .initial_cancel_receipt = self.test_initial_cancel_receipt,
            .observation_lost = owner.observation_lost,
            .outgoing = owner.crossfade_outgoing != null,
            .retired_groups = retired,
            .group_windows = windows,
            .observed_render_frame = self.renderer.renderFrame(),
            .pending_onset = if (owner.pending != null and owner.pending.?.transition != null) owner.pending.?.transition.?.cursor.phases.items[0].execute_frame else null,
            .outgoing_end = if (self.edge_frame) |frame| frame + 6000 else null,
            .accepted_frame = owner.control_frame,
            .plan_id = if (owner.preparing) |value| value.plan_id else null,

            .ready_complete = owner.generation.?.readiness.?.complete,
            .unbound_windows = unbound,
            .retiring_windows = retiring,
            .has_active = owner.active_group != null,
            .last_error = owner.last_error,
            .last_tick = self.test_edge_outcome,
            .tail_proof = owner.generation.?.test_tail_proof,
            .projection = owner.test_scene_edge_projection,
            .worker_max_consecutive_completed = self.worker.test_max_consecutive.load(.acquire),
            .worker_worked = self.worker.test_worked.load(.acquire),
            .worker_idle = self.worker.test_idle.load(.acquire),
            .worker_parks = self.worker.test_parks.load(.acquire),
            .worker_preempted_bursts = self.worker.test_preempted.load(.acquire),
            .worker_resumes = self.worker.test_resumes.load(.acquire),
            .stream_fault_detail = owner.stream_fault_detail,
            .supply_trace = self.test_supply,
            .supply_count = self.test_supply_count,
            .window_trace = self.test_windows,
            .window_frame = self.test_window_frame,
            .freeze_frame = self.test_freeze_frame,
            .freeze_reason = self.test_freeze_reason,
            .schedule_tail = schedule_tail,
            .published_token = self.test_edge_token,
            .cancelled_phase = self.test_edge_cancelled,
            .executed_phase_seen = self.test_edge_executed,
        };
    }
    pub fn edgeFacts(self: *Custody) !?EdgeFacts {
        if (!@import("builtin").is_test or !self.edge_mode or !self.initial_primed) return error.InvalidMode;
        return self.test_edge_facts;
    }
    pub fn checkInitialRestrictions(self: *Custody) !bool {
        if (!@import("builtin").is_test) return error.UnsupportedCapability;
        if (self.edge_mode) return error.InvalidMode;
        if (!self.initial_primed) return error.InvalidState;
        if (!try self.ensurePark()) return false;
        defer self.resumeWorker() catch @panic("initial restriction test retains Worker custody");
        const owner = self.owner.?;
        const reference = self.reference.?;
        const tables = owner.generation.?.loaded.tables;
        const other: music.MusicStateId = @enumFromInt(tables.states[(owner.generation.?.loaded.metadata.initial_state + 1) % 4].key.id);
        if (owner.submitV1(reference, .{ .set_state = .{ .state = other } })) |_| return error.InvalidBoundary else |err| if (err != error.UnsupportedCapability) return err;
        if (self.start_ticket == null) {
            if (owner.start(reference, other)) |_| return error.InvalidBoundary else |err| if (err != error.UnsupportedCapability) return err;
        }
        const before_tick = owner.control.stream_control_tick;
        if (owner.controlTickV1(audio.runtime.max_control_drain)) |_| return error.InvalidBoundary else |err| if (err != error.InvalidMode) return err;
        if (owner.controlTickLiveChronologyV1(audio.runtime.max_control_drain, null)) |_| return error.InvalidBoundary else |err| if (err != error.InvalidMode) return err;
        if (owner.control.stream_control_tick != before_tick) return error.InvalidBoundary;
        return true;
    }
    /// Stop/uninit/join precedes any new Q or destruction. Every failed return
    /// retains owner, Worker, provider, adapter and callback observer custody.
    pub fn closeInitial(self: *Custody, backend: *audio.RuntimeMiniaudioBackend) !bool {
        if (!self.initial_armed or self.phase == .joining or self.phase == .closed or self.phase == .finalizing)
            return self.close(&backend.adapter);
        if (!try self.ensurePark()) return false;
        var delegated = false;
        defer if (!delegated) self.resumeWorker() catch |err| {
            self.control_error = err;
        };
        try self.owner.?.shutdown();
        self.shutdown_started = true;
        backend.stop();
        if (backend.loss_signal.pending.load(.acquire)) {
            try backend.serviceDeviceLoss(.restart_at_bar);
            try self.owner.?.shutdown();
        }
        if ((backend.state != .closed and backend.state != .stopped and backend.state != .lost) or
            backend.context_initialized or backend.callback_registered or self.renderer.device_callbacks_active.load(.acquire))
            return error.CleanupPending;
        // Consume any real loss-owned Q before requesting a fresh exclusion.
        try self.tick();
        if (backend.loss_signal.pending.load(.acquire)) {
            self.loss_accepted = backend.loss_queued and self.owner.?.deviceEpochAcceptedV1(backend.adapter.device_epoch);
            if (!self.loss_accepted or (try self.owner.?.deviceRecoveryStatusV1()).stage != .stopped) return false;
        }
        delegated = true;
        return self.close(&backend.adapter);
    }
    pub fn close(self: *Custody, adapter: *audio.device.RuntimeFixedQuantumAdapter) !bool {
        if (self.phase == .closed) return true;
        if (self.phase == .joining) return self.finishJoin();
        if (!try self.ensurePark()) return false;
        var retain_park = false;
        defer if (!retain_park) self.resumeWorker() catch |err| {
            self.control_error = err;
        };
        observe(self.schedule, .control_enter);
        defer observe(self.schedule, .control_leave);
        const owner = self.owner.?;
        if (self.phase != .finalizing) {
            self.phase = .closing;
            try self.collectLoad();
            if (self.reference) |reference| if (!self.shutdown_started) {
                if (!self.unload_requested) {
                    owner.unloadBank(reference) catch |err| if (err != error.DrainPending) return err;
                    if (!(try owner.drainStatusV1()).unloading) return error.InvalidBoundary;
                    self.unload_requested = true;
                }
                try self.tick();
                if ((try owner.snapshotV1()).bank != null) return false;
                self.reference = null;
            };
            // A pending initial load is cancelled and kept alive until its real
            // rollback/source-return path completes on this same Worker.
            try owner.shutdown();
            self.shutdown_started = true;
            try self.tick();
            try self.collectLoad();
            const token = try self.renderer.acquireDeviceQuiescence();
            defer self.renderer.releaseDeviceQuiescence(token) catch unreachable;
            try adapter.drainShutdownQuiescent(token);
            try self.tick();
            try self.collectLoad();
            const drain = try owner.drainStatusV1();
            if (self.ticket != null or !drained(drain)) return false;
            self.phase = .finalizing;
        }
        const token = try self.renderer.acquireDeviceQuiescence();
        defer self.renderer.releaseDeviceQuiescence(token) catch unreachable;
        const accounting = adapter.accounting();
        if (accounting.pending_frames != 0 or accounting.generated_frames != try std.math.add(u64, accounting.submitted_frames, accounting.flushed_frames)) return error.InvalidBoundary;
        _ = owner.destroyQuiescent() catch |err| {
            if (err == error.DrainPending) return false;
            return err;
        };
        self.owner = null;
        observe(self.schedule, .owner_destroyed);
        self.accounting = accounting;
        self.phase = .joining;
        retain_park = true; // never resume a pointer whose owner was destroyed
        return self.finishJoin();
    }
    fn finishJoin(self: *Custody) !bool {
        if (!self.worker.joined) {
            try self.worker.gate.stopAfterDestroyed(self.worker.epoch, self.park orelse return error.InvalidState);
            self.worker.thread.?.join();
            self.worker.thread = null;
            self.worker.joined = true;
            observe(self.schedule, .worker_joined);
        }
        if (self.provider) |provider| {
            self.counts = provider.counts;
            if (self.counts.live != 0 or self.counts.binds != self.counts.unbound or self.counts.opened != self.counts.closed) return error.ProviderOwnershipMismatch;
            observe(self.schedule, .provider_destroy_before);
            try provider.destroy();
            self.provider = null;
        }
        self.phase = .closed;
        return true;
    }
    pub fn status(self: *const Custody) Status {
        const code = self.worker.error_code.load(.acquire);
        return .{ .phase = self.phase, .source_hash = self.source_hash, .content_hash = self.content_hash, .worker_calls = self.worker.calls.load(.acquire), .worker_deferrals = self.worker.deferrals.load(.acquire), .control_error = self.control_error, .worker_joined = self.worker.joined, .worker_error = if (code == 0) null else @errorFromInt(@as(u16, @intCast(code))), .load_failure = self.load_failure, .load_submitted = self.submitted, .provider_counts = self.counts, .initial_playback_available = self.initial_primed and self.phase == .loaded_for_retirement and self.start_ticket == null, .initial_start_frame = self.start_frame, .initial_stop_frame = self.stop_frame, .initial_terminal_failure = self.terminal_failure, .initial_start_receipt = self.start_receipt, .initial_stop_receipt = self.stop_receipt, .stream_faults = self.stream_faults, .edge_playback_available = self.edge_mode and self.initial_primed and self.phase == .loaded_for_retirement and self.start_frame != null and self.stop_ticket == null and self.edge_ticket == null, .edge_receipt = self.edge_receipt, .edge_frame = self.edge_frame, .edge_settled = self.edge_settled, .edge_late_deferrals = self.edge_late_deferrals };
    }
    pub fn destroy(self: *Custody) !void {
        if (self.phase != .closed or self.owner != null or self.provider != null or !self.worker.joined) return error.DrainPending;
        self.worker.allocator.destroy(self.worker);
        self.allocator.free(self.compiled);
        self.allocator.destroy(self);
    }
    pub const ClaimTests = if (@import("builtin").is_test) struct {
        pub fn wrongThread(self: *Custody) !bool {
            if (self.phase != .loaded_for_retirement) return error.InvalidState;
            if (!try self.ensurePark()) return false;
            defer self.resumeWorker() catch @panic("wrong-thread probe retains owner on resume failure");
            const owner = self.owner.?;
            if (owner.worker_thread == null or owner.worker_failure.load(.acquire) != 0) return error.InvalidBoundary;
            if (owner.workerOneSceneV1()) |_| return error.InvalidBoundary else |err| if (err != error.WrongThread) return err;
            if (owner.worker_failure.load(.acquire) == 0) return error.InvalidBoundary;
            return true;
        }
        pub fn run(self: *Custody) !?ClaimEvidence {
            if (self.phase != .loaded_for_retirement) return error.InvalidState;
            if (!try self.ensurePark()) return null;
            const owner = self.owner.?;
            // The narrower legacy live entry still rejects release_profile
            // before Worker identity/guard or Service work is entered.
            if (owner.workerOneLiveV1()) |_| return error.InvalidBoundary else |err| if (err != error.InvalidMode) return err;
            const service = owner.owned_streaming.?;
            if (service.offline_causal_replay != null or self.worker.test_claim != null) return error.InvalidState;
            // Loading opens real source assets but intentionally creates no
            // musical windows. This test owns one real Service stream explicitly;
            // it is never inserted into a Director/Planner or rendered as music.
            const generation = owner.generation.?;
            const layer = generation.loaded.tables.layers[0];
            const handle = try service.open(try generation.streamAsset(layer.sound), .{
                .generation = generation.runtime_generation,
                .transport_epoch = 1,
                .group = 1,
                .layer = layer.key.id,
            });
            // Actual public lease prevents the contested close from retiring it.
            const ring = service.ringFor(handle) catch @panic("test stream retained on lookup failure");
            ring.retain() catch @panic("test stream retained on lease failure");
            var probe: ClaimProbe = .{ .custody = self };
            self.worker.test_claim = &probe;
            service.offline_causal_replay = .{ .context = &probe, .checkpoint = ClaimProbe.checkpoint, .clock = ClaimProbe.clock };
            const before = self.worker.calls.load(.acquire);
            const closed = service.close(handle);
            // Worker remains in its test observation after a real deferred return.
            // No provider/allocator work is concurrent with this close.
            const no_progress = if (self.worker.gate.requestPark(self.worker.epoch)) |_| @panic("deferred call falsely published progress; retaining custody") else |err| if (err == error.ProgressPending) true else @panic("claim probe park rejected unexpectedly; retaining custody");
            const scans = probe.scans.load(.acquire);
            const failure = owner.worker_failure.load(.acquire);
            probe.release.store(true, .release);
            const began = std.Io.Clock.awake.now(self.worker.io);
            while (!(self.ensurePark() catch @panic("claim probe retains owner on park error"))) {
                if (began.durationTo(std.Io.Clock.awake.now(self.worker.io)).nanoseconds > 10 * std.time.ns_per_s) @panic("claim probe retains owner on missing real progress/ACK");
                std.Io.sleep(self.worker.io, .fromMilliseconds(1), .awake) catch {};
            }
            // Exact new ACK proves observer and provider/Service reads are quiet.
            service.offline_causal_replay = null;
            self.worker.test_claim = null;
            ring.release();
            service.close(handle) catch @panic("test stream retained on final close failure");
            const progressed = self.worker.calls.load(.acquire) > before;
            try self.resumeWorker();
            if (closed) |_| return error.InvalidBoundary else |err| if (err != error.DrainPending) return err;
            return .{ .actual_claim = probe.fired, .deferred = probe.deferred.load(.acquire), .attempt = probe.attempt, .scans_during_claim = scans, .failure_latch = failure, .progress_pending = no_progress, .real_progress_after_release = progressed };
        }
    } else struct {};
};

pub const ClaimEvidence = struct {
    actual_claim: bool,
    deferred: bool,
    attempt: audio.runtime.streaming.stream.ServiceClaimAttempt,
    scans_during_claim: u64,
    failure_latch: u8,
    progress_pending: bool,
    real_progress_after_release: bool,
};
const ClaimProbe = if (@import("builtin").is_test) struct {
    custody: *Custody,
    fired: bool = false,
    deferred: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    scans: std.atomic.Value(u64) = .init(0),
    attempt: audio.runtime.streaming.stream.ServiceClaimAttempt = undefined,
    fn checkpoint(raw: *anyopaque, point: audio.runtime.streaming.stream.OfflineCheckpoint) void {
        const self: *ClaimProbe = @ptrCast(@alignCast(raw));
        if (point.site == .worker_scan) _ = self.scans.fetchAdd(1, .monotonic);
        if (point.site != .stream_close_claim or point.edge != .after or point.value != 0 or self.fired) return;
        self.fired = true;
        self.custody.resumeWorker() catch @panic("claim probe resume failed; retaining custody");
        const began = std.Io.Clock.awake.now(self.custody.worker.io);
        while (!self.deferred.load(.acquire)) {
            if (began.durationTo(std.Io.Clock.awake.now(self.custody.worker.io)).nanoseconds > 10 * std.time.ns_per_s) @panic("actual scene claim did not defer; retaining custody");
            std.atomic.spinLoopHint();
        }
    }
    fn clock(_: *anyopaque, _: audio.runtime.streaming.stream.WorkerClockStage, _: u64) audio.runtime.streaming.stream.OfflineClockSample {
        return .{ .value = 0, .available = false };
    }
} else struct {};

fn drained(d: music.MusicRuntimeDrainStatusV1) bool {
    inline for (std.meta.fields(music.MusicRuntimeDrainStatusV1)) |field| {
        const value = @field(d, field.name);
        if (comptime std.mem.eql(u8, field.name, "version")) {
            if (value != 1) return false;
        } else if (comptime std.mem.eql(u8, field.name, "shutting_down") or std.mem.eql(u8, field.name, "control_drained")) {
            if (!value) return false;
        } else if (comptime std.mem.eql(u8, field.name, "last_error")) {
            // A failed/cancelled load remains diagnostic after real rollback.
        } else switch (@typeInfo(field.type)) {
            .bool => if (value) return false,
            .int => if (value != 0) return false,
            else => @compileError("Review new bank drain obligation"),
        }
    }
    return true;
}

const Worker = struct {
    schedule: TestObserver,
    test_custody: if (@import("builtin").is_test) ?*Custody else void = if (@import("builtin").is_test) null else {},
    test_claim: if (@import("builtin").is_test) ?*ClaimProbe else void = if (@import("builtin").is_test) null else {},
    allocator: std.mem.Allocator,
    io: std.Io,
    epoch: u64,
    gate: Gate,
    thread: ?std.Thread = null,
    owner: ?*music.MusicRuntime = null,
    ready: std.atomic.Value(bool) = .init(false),
    abort: std.atomic.Value(bool) = .init(false),
    calls: std.atomic.Value(u64) = .init(0),
    deferrals: std.atomic.Value(u64) = .init(0),
    test_max_consecutive: if (@import("builtin").is_test) std.atomic.Value(u32) else void = if (@import("builtin").is_test) .init(0) else {},
    test_worked: if (@import("builtin").is_test) std.atomic.Value(u64) else void = if (@import("builtin").is_test) .init(0) else {},
    test_idle: if (@import("builtin").is_test) std.atomic.Value(u64) else void = if (@import("builtin").is_test) .init(0) else {},
    test_parks: if (@import("builtin").is_test) std.atomic.Value(u64) else void = if (@import("builtin").is_test) .init(0) else {},
    test_preempted: if (@import("builtin").is_test) std.atomic.Value(u64) else void = if (@import("builtin").is_test) .init(0) else {},
    test_resumes: if (@import("builtin").is_test) std.atomic.Value(u64) else void = if (@import("builtin").is_test) .init(0) else {},
    error_code: std.atomic.Value(u32) = .init(0),
    joined: bool = false,
    fn create(a: std.mem.Allocator, io: std.Io, epoch: u64, schedule: TestObserver) !*Worker {
        const self = try a.create(Worker);
        errdefer a.destroy(self);
        self.* = .{ .schedule = schedule, .allocator = a, .io = io, .epoch = epoch, .gate = try Gate.init(epoch) };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    fn publish(self: *Worker, owner: *music.MusicRuntime) void {
        self.owner = owner;
        self.ready.store(true, .release);
    }
    fn abortAndDestroy(self: *Worker) void {
        std.debug.assert(!self.ready.load(.acquire));
        self.abort.store(true, .release);
        self.thread.?.join();
        self.allocator.destroy(self);
    }
    fn pause(self: *Worker) void {
        std.Io.sleep(self.io, .fromMilliseconds(1), .awake) catch {};
    }
    fn fail(self: *Worker, err: anyerror) void {
        _ = self.error_code.cmpxchgStrong(0, @intFromError(err), .release, .monotonic);
    }
    fn run(self: *Worker) void {
        while (!self.ready.load(.acquire)) {
            if (self.abort.load(.acquire)) return;
            self.pause();
        }
        const owner = self.owner.?;
        var acknowledged: u64 = 0;
        const edge_burst = owner.scene_edge_id != 0; // Immutable before Worker publication.
        var consecutive: u32 = 0;
        while (true) {
            const action = self.gate.workerAction(self.epoch) catch |err| {
                self.fail(err);
                consecutive = 0;
                self.pause();
                continue;
            };
            switch (action) {
                .stop => return,
                .park => |seq| if (seq != acknowledged) {
                    if (@import("builtin").is_test) if (self.test_custody) |custody| custody.recordPoint(.park_ack);
                    observe(self.schedule, .park_ack_before);
                    self.gate.acknowledgePark(self.epoch, seq) catch |err| {
                        self.fail(err);
                        self.pause();
                        continue;
                    };
                    acknowledged = seq;
                    if (@import("builtin").is_test) {
                        _ = self.test_parks.fetchAdd(1, .release);
                        if (consecutive > 0) _ = self.test_preempted.fetchAdd(1, .release);
                    }
                    observe(self.schedule, .park_ack_after);
                    // From ACK until matching resume: no owner access at all.
                },
                .work => {
                    if (@import("builtin").is_test) if (self.test_custody) |custody| custody.recordPoint(.worker_enter);
                    observe(self.schedule, .worker_enter);
                    const result = (if (owner.scene_edge_id != 0) owner.workerOneSceneEdgeV1() else owner.workerOneSceneV1()) catch |err| blk: {
                        self.fail(err);
                        break :blk music.MusicRuntime.LiveWorkerOutcomeV1{ .worked = false };
                    };
                    if (@import("builtin").is_test) if (self.test_custody) |custody| custody.recordPoint(.worker_returned);
                    observe(self.schedule, .worker_returned);
                    if (@import("builtin").is_test) {
                        if (result.worked) _ = self.test_worked.fetchAdd(1, .release) else _ = self.test_idle.fetchAdd(1, .release);
                    }
                    if (result.deferred != null) {
                        _ = self.deferrals.fetchAdd(1, .release);
                        self.gate.workerDeferred(self.epoch) catch |err| self.fail(err);
                        if (@import("builtin").is_test) if (self.test_claim) |probe| {
                            probe.attempt = result.deferred.?;
                            probe.deferred.store(true, .release);
                            const began = std.Io.Clock.awake.now(self.io);
                            while (!probe.release.load(.acquire)) {
                                if (began.durationTo(std.Io.Clock.awake.now(self.io)).nanoseconds > 10 * std.time.ns_per_s) @panic("retaining scene Worker on timed out claim probe");
                                std.atomic.spinLoopHint();
                            }
                        };
                        observe(self.schedule, .worker_deferred);
                    } else {
                        _ = self.calls.fetchAdd(1, .release);
                        const completed = completed: {
                            self.gate.workerCompleted(self.epoch) catch |err| {
                                self.fail(err);
                                break :completed false;
                            };
                            break :completed true;
                        };
                        if (edge_burst and completed and result.worked) {
                            consecutive += 1;
                            if (@import("builtin").is_test) {
                                const prior = self.test_max_consecutive.load(.monotonic);
                                if (consecutive > prior) self.test_max_consecutive.store(consecutive, .release);
                            }
                            // New grant on every step. A Control park request wins
                            // at workerAction; no owner access spans a park ACK.
                            // Completing queued sources without an intervening
                            // Control refill gives later-deadline targets a chance.
                            if (consecutive < 8) continue;
                        }
                    }
                },
            }
            consecutive = 0;
            self.pause();
        }
    }
};
