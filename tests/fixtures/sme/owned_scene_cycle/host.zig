//! Actual opaque Host; all heap state is charged to fixture's static512MiB counter.
pub const f = @import("fixture.zig");
const std = @import("std");
const a = f.a;
const t = f.t;
const h = f.h;
const music = f.music;
const V2 = music.MusicSourceProviderV2;
const Token = music.SourceBindingTokenV2;
pub const Provider = struct {
    inner: h.Provider,
    target_last: ?u64 = null,
    fail_target_once: bool = false,
    fail_sound_once: ?u64 = null,
    failures: usize = 0,
    opened: usize = 0,
    source_tokens: [16]u64 = @splat(0),
    source_ids: [16]u64 = @splat(0),
    reads_by_source: [16]usize = @splat(0),
    pub fn api(self: *Provider) V2 {
        return .{ .context = self, .bind = bind, .open = open, .read_at = read, .close = close, .unbind = unbind };
    }
    fn bind(raw: *anyopaque, id: music.SourceIdentityV2) V2.Error!Token {
        const self: *Provider = @ptrCast(@alignCast(raw));
        return h.Provider.bind(&self.inner, id);
    }
    fn open(raw: *anyopaque, binding: Token, request: V2.Request) V2.Error!V2.Opened {
        const self: *Provider = @ptrCast(@alignCast(raw));
        const opened = try h.Provider.open(&self.inner, binding, request);
        std.debug.assert(self.opened < self.source_tokens.len);
        self.source_tokens[self.opened] = opened.token;
        self.source_ids[self.opened] = request.sound_id;
        self.opened += 1;
        if (request.sound_id == f.last_target_sound) self.target_last = opened.token;
        return opened;
    }
    fn read(raw: *anyopaque, binding: Token, source: u64, offset: u64, bytes: []u8) V2.Error!void {
        const self: *Provider = @ptrCast(@alignCast(raw));
        var fail_sound = false;
        for (self.source_tokens[0..self.opened], 0..) |token, index| {
            if (token != source) continue;
            self.reads_by_source[index] += 1;
            if (self.fail_sound_once == self.source_ids[index]) fail_sound = true;
        }
        if (fail_sound or (self.fail_target_once and self.target_last == source)) {
            if (fail_sound) self.fail_sound_once = null else self.fail_target_once = false;
            self.failures += 1;
            self.inner.event(.read, binding, source, error.SourceReadFailed);
            return error.SourceReadFailed;
        }
        try h.Provider.read(&self.inner, binding, source, offset, bytes);
    }
    fn close(raw: *anyopaque, binding: Token, source: u64) V2.Error!void {
        const self: *Provider = @ptrCast(@alignCast(raw));
        return h.Provider.close(&self.inner, binding, source);
    }
    fn unbind(raw: *anyopaque, binding: Token) V2.Error!void {
        const self: *Provider = @ptrCast(@alignCast(raw));
        return h.Provider.unbind(&self.inner, binding);
    }
};
pub const Host = struct {
    bytes: []u8,
    pcm: []f32,
    layer_counts: [8]u32 = .{ 4, 4, 4, 4, 0, 0, 0, 0 },
    scene_count: usize = 4,
    scene_states: [8]music.MusicStateId = f.states ++ [_]music.MusicStateId{f.state_source} ** 4,
    initial_state: music.MusicStateId = f.state_source,
    frames: usize = 0,
    ticks: usize = 0,
    quanta: usize = 0,
    peak_instances: u32 = 0,
    peak_windows: u32 = 0,
    session: *f.Session,
    worker: h.Worker,
    provider: Provider,
    actual: *music.BankSourceProviderV2,
    load_ticket: ?music.MusicLoadTicketV1 = null,
    overlay_ticket: ?f.Session.OverlayTicket = null,
    bank: ?music.MusicBankRefV1 = null,
    receipts: [64]f.Receipt = undefined,
    receipt_count: usize = 0,
    mixed_fill: bool = false,
    phase_receipts: [64]music.PhaseReceipt = undefined,
    phase_count: usize = 0,
    pub fn create(opt_in: bool) !*Host {
        return createVariant(opt_in, .valid);
    }
    pub fn createVariant(opt_in: bool, variant: f.Variant) !*Host {
        return createProfile(opt_in, false, variant);
    }
    pub fn createBounded(variant: f.Variant) !*Host {
        return createProfile(true, true, variant);
    }
    fn createProfile(opt_in: bool, bounded: bool, variant: f.Variant) !*Host {
        var retain = false;
        const self = try a.create(Host);
        errdefer if (!retain) a.destroy(self);
        const bytes = try f.buildVariant(variant);
        errdefer if (!retain) a.free(bytes);
        const pcm = try a.alloc(f32, f.max_frames * 2);
        errdefer if (!retain) a.free(pcm);
        const admission = try f.base.admissionFromBank(a, bytes);
        const actual = try music.BankSourceProviderV2.create(a, bytes, .{});
        errdefer if (!retain) actual.destroy() catch @panic("unused bank provider retained custody");
        const silence = [_]f32{0};
        const sfx: f.Session.SfxInput = .{ .event_id = h.event_id, .mono_48k_samples = &silence };
        const session = if (bounded) try f.Session.createSceneStreamCrossfadeV2(a, f.config, admission, sfx, f.transition_ids) else if (opt_in) try f.Session.createSceneStreamCrossfadeV1(a, f.config, admission, sfx, f.transition_ids) else try f.Session.create(a, f.config, admission, sfx);
        retain = true;
        self.* = .{ .bytes = bytes, .pcm = pcm, .session = session, .worker = .{ .session = session, .call_budget = .scene_cycle }, .actual = actual, .provider = undefined };
        self.layer_counts = switch (variant) {
            .bounded_mixed, .bounded_duplicate => .{ 1, 2, 3, 4, 0, 0, 0, 0 },
            .bounded_minimum => .{ 1, 1, 1, 1, 0, 0, 0, 0 },
            else => .{ 4, 4, 4, 4, 0, 0, 0, 0 },
        };
        self.provider = .{ .inner = .{ .actual = actual, .worker = &self.worker, .session = session } };
        self.worker.start() catch |original| {
            self.finish() catch |cleanup_error| std.debug.print("crossfade spawn failed {s}; cleanup retained {s}\n", .{ @errorName(original), @errorName(cleanup_error) });
            return original;
        };
        return self;
    }
    pub const GraphProfile = enum { v1, v2, v3, constant_v3, fixed_meter_v1, cue_v3, stinger_v3, constant_stinger_v3, sidechain_v1, constant_sidechain_v1, layer_sidechain_v1, rolling_fill_sidechain_v1, continuous_fill_sidechain_v1, authored_v1, authored_sidechain_v1 };
    pub fn createGraphV3(spec: f.GraphSpec) !*Host {
        return createGraph(spec, .v3, null);
    }
    pub fn createGraph(spec: f.GraphSpec, profile: GraphProfile, explicit_bindings: ?[]const u64) !*Host {
        const bytes = try f.buildGraph(spec);
        return createGraphBytes(bytes, spec, profile, explicit_bindings);
    }
    // Takes byte custody even on failure. Rebuilt typed-IR negative fixtures
    // can use this without rerunning media producers for every malformed edge.
    pub fn createGraphBytes(bytes: []u8, spec: f.GraphSpec, profile: GraphProfile, explicit_bindings: ?[]const u64) !*Host {
        return createGraphBytesWithOverlay(bytes, spec, profile, explicit_bindings, null, .{});
    }
    pub fn createGraphOverlay(spec: f.GraphSpec, overlay: f.Session.OverlayInput) !*Host {
        return createGraphBytesWithOverlay(try f.buildGraph(spec), spec, .stinger_v3, null, overlay, .{});
    }
    pub fn createGraphSidechain(spec: f.GraphSpec, overlay: f.Session.OverlayInput, config: f.Session.FixedSidechainConfig) !*Host {
        return createGraphBytesWithOverlay(try f.buildGraph(spec), spec, .sidechain_v1, null, overlay, config);
    }
    pub fn createGraphConstantSidechain(spec: f.GraphSpec, overlay: f.Session.OverlayInput, config: f.Session.FixedSidechainConfig) !*Host {
        return createGraphBytesWithOverlay(try f.buildGraph(spec), spec, .constant_sidechain_v1, null, overlay, config);
    }
    /// The caller transfers exact compiled bank bytes, allowing controlled
    /// gameplay-event comparisons without rebuilding or changing media.
    pub fn createGraphConstantSidechainBytes(bytes: []u8, spec: f.GraphSpec, overlay: f.Session.OverlayInput, config: f.Session.FixedSidechainConfig) !*Host {
        return createGraphBytesWithOverlay(bytes, spec, .constant_sidechain_v1, null, overlay, config);
    }
    pub fn createGraphLayerSidechainBytes(bytes: []u8, spec: f.GraphSpec, overlay: f.Session.OverlayInput, config: f.Session.FixedSidechainConfig) !*Host {
        return createGraphBytesWithOverlay(bytes, spec, .layer_sidechain_v1, null, overlay, config);
    }
    pub fn createGraphRollingFillSidechainBytes(bytes: []u8, spec: f.GraphSpec, overlay: f.Session.OverlayInput, config: f.Session.FixedSidechainConfig) !*Host {
        return createGraphBytesWithOverlay(bytes, spec, if (spec.continuous_fill_ticks != null) .continuous_fill_sidechain_v1 else .rolling_fill_sidechain_v1, null, overlay, config);
    }
    pub fn createGraphAuthored(spec: f.GraphSpec, overlay: ?f.Session.OverlayInput, sidechain: ?f.Session.FixedSidechainConfig) !*Host {
        return createGraphBytesWithOverlay(try f.buildGraph(spec), spec, if (sidechain != null) .authored_sidechain_v1 else .authored_v1, null, overlay, sidechain orelse .{});
    }
    pub fn createGraphConstantOverlay(spec: f.GraphSpec, overlay: f.Session.OverlayInput) !*Host {
        return createGraphBytesWithOverlay(try f.buildGraph(spec), spec, .constant_stinger_v3, null, overlay, .{});
    }
    pub fn createGraphConstantOverlayBytes(bytes: []u8, spec: f.GraphSpec, overlay: f.Session.OverlayInput, explicit_bindings: ?[]const u64) !*Host {
        return createGraphBytesWithOverlay(bytes, spec, .constant_stinger_v3, explicit_bindings, overlay, .{});
    }
    fn createGraphBytesWithOverlay(bytes: []u8, spec: f.GraphSpec, profile: GraphProfile, explicit_bindings: ?[]const u64, overlay: ?f.Session.OverlayInput, sidechain: f.Session.FixedSidechainConfig) !*Host {
        var retain = false;
        errdefer if (!retain) a.free(bytes);
        const self = try a.create(Host);
        errdefer if (!retain) a.destroy(self);
        const pcm = try a.alloc(f32, f.max_frames * 2);
        errdefer if (!retain) a.free(pcm);
        var admission = try f.base.admissionFromBank(a, bytes);
        if (profile == .stinger_v3 or profile == .constant_stinger_v3 or profile == .sidechain_v1 or profile == .constant_sidechain_v1 or profile == .layer_sidechain_v1 or (profile == .rolling_fill_sidechain_v1 or profile == .continuous_fill_sidechain_v1) or (profile == .authored_v1 and overlay != null) or profile == .authored_sidechain_v1) {
            var voice = admission.voice;
            voice.max_real_voices = if ((profile == .rolling_fill_sidechain_v1 or profile == .continuous_fill_sidechain_v1)) 13 else 9;
            voice.max_stingers = 1;
            admission = try f.rt.virtual_voice.admitWithPlatform(admission.platform, voice);
        }
        const actual = try music.BankSourceProviderV2.create(a, bytes, .{});
        errdefer if (!retain) actual.destroy() catch @panic("unused graph provider retained custody");
        const silence = [_]f32{0};
        const sfx: f.Session.SfxInput = .{ .event_id = h.event_id, .mono_48k_samples = &silence };
        var ids: [16]u64 = undefined;
        if (spec.edges.len > ids.len) return error.InvalidFixtureGraph;
        for (0..spec.edges.len) |i| ids[i] = f.graphTransition(i);
        const bindings = explicit_bindings orelse ids[0..spec.edges.len];
        const session = switch (profile) {
            .authored_v1, .authored_sidechain_v1 => try f.Session.createSceneAuthoredTimingV1(a, f.config, admission, bindings, .{ .overlay = overlay, .fixed_sidechain = if (profile == .authored_sidechain_v1) sidechain else null }),
            .v1 => try f.Session.createSceneStreamCrossfadeV1(a, f.config, admission, sfx, bindings[0..4].*),
            .v2 => try f.Session.createSceneStreamCrossfadeV2(a, f.config, admission, sfx, bindings[0..4].*),
            .v3 => try f.Session.createSceneStreamCrossfadeV3(a, f.config, admission, sfx, bindings),
            .fixed_meter_v1 => try f.Session.createSceneFixedMeterStreamCrossfadeV1(a, f.config, admission, sfx, bindings),
            .constant_v3 => try f.Session.createSceneConstantTempoStreamCrossfadeV3(a, f.config, admission, sfx, bindings, spec.constant_bpm orelse return error.InvalidFixtureGraph),
            .cue_v3 => try f.Session.createSceneCueTimedStreamCrossfadeV3(a, f.config, admission, sfx, bindings),
            .stinger_v3 => try f.Session.createSceneStingerStreamCrossfadeV3(a, f.config, admission, overlay orelse return error.InvalidFixtureGraph, bindings),
            .constant_stinger_v3 => try f.Session.createSceneConstantTempoStingerStreamCrossfadeV3(a, f.config, admission, overlay orelse return error.InvalidFixtureGraph, bindings, spec.constant_bpm orelse return error.InvalidFixtureGraph),
            .constant_sidechain_v1 => try f.Session.createSceneConstantTempoStingerSidechainV1(a, f.config, admission, overlay orelse return error.InvalidFixtureGraph, bindings, spec.constant_bpm orelse return error.InvalidFixtureGraph, sidechain),
            .layer_sidechain_v1 => blk: {
                const gains = f.graphGainBindings();
                var total: usize = 0;
                for (spec.counts) |count| total += count;
                if (total > gains.len) return error.InvalidFixtureGraph;
                var config = f.config;
                config.layer_gain = .{ .bindings = gains[0..total] };
                break :blk try f.Session.createSceneLayerStingerSidechainV1(a, config, admission, overlay orelse return error.InvalidFixtureGraph, bindings, sidechain);
            },
            .rolling_fill_sidechain_v1 => try f.Session.createSceneRollingFillStingerSidechainV1(a, f.config, admission, overlay orelse return error.InvalidFixtureGraph, bindings[0 .. bindings.len - 1], bindings[bindings.len - 1], sidechain),
            .continuous_fill_sidechain_v1 => try f.Session.createSceneContinuousFillStingerSidechainV1(a, f.config, admission, overlay orelse return error.InvalidFixtureGraph, bindings[0 .. bindings.len - 1], bindings[bindings.len - 1], sidechain),
            .sidechain_v1 => try f.Session.createSceneStingerSidechainV1(a, f.config, admission, overlay orelse return error.InvalidFixtureGraph, bindings, sidechain),
        };
        retain = true;
        self.* = .{ .bytes = bytes, .pcm = pcm, .session = session, .worker = .{ .session = session, .call_budget = .scene_cycle }, .actual = actual, .provider = undefined, .scene_count = @min(spec.counts.len - @intFromBool(spec.independent_bridge), 8), .initial_state = f.graphState(spec.initial), .mixed_fill = (profile == .rolling_fill_sidechain_v1 or profile == .continuous_fill_sidechain_v1) };
        for (spec.counts[0..self.scene_count], 0..) |count, i| {
            self.layer_counts[i] = count;
            self.scene_states[i] = f.graphState(i);
        }
        self.provider = .{ .inner = .{ .actual = actual, .worker = &self.worker, .session = session } };
        self.worker.start() catch |original| {
            self.finish() catch |cleanup_error| std.debug.print("graph spawn failed {s}; cleanup retained {s}\n", .{ @errorName(original), @errorName(cleanup_error) });
            return original;
        };
        return self;
    }
    pub fn load(self: *Host) !void {
        const ticket = try self.session.loadDirectStreamCrossfade(self.bytes, self.provider.api());
        self.load_ticket = ticket;
        for (0..64) |_| {
            _ = try self.worker.one();
            const result = try self.session.pollLoad(ticket);
            switch (result) {
                .pending => {
                    // The explicit graph profile requires real Control/Render
                    // installation before load.ready. Other profiles retain
                    // their original Worker-only load path.
                    const graph = self.session.fixedSidechainStatus() catch |err| switch (err) {
                        error.UnsupportedCapability => continue,
                        else => return err,
                    };
                    try self.tick();
                    if (graph.install_submitted or graph.installed) try self.step();
                },
                .ready => |ready| {
                    self.bank = ready.bank;
                    try self.session.acknowledgeLoad(ticket);
                    self.load_ticket = null;
                    return;
                },
                .failed => return error.ActualDirectStreamLoadFailed,
            }
        }
        return error.FixedLoadBudgetExceeded;
    }
    pub fn collect(self: *Host) !void {
        while (try self.session.pollReceipt()) |receipt| {
            if (self.receipt_count == self.receipts.len) return error.FixedReceiptBudgetExceeded;
            self.receipts[self.receipt_count] = receipt;
            self.receipt_count += 1;
        }
        if (self.mixed_fill) while (try self.session.pollMixedFillPhaseReceipt()) |phase| {
            if (self.phase_count == self.phase_receipts.len) return error.FixedPhaseReceiptBudgetExceeded;
            self.phase_receipts[self.phase_count] = phase;
            self.phase_count += 1;
        };
        while (try self.session.pollCompletion()) |_| {}
    }
    pub fn tick(self: *Host) !void {
        if (self.ticks >= 16384) return error.FixedControlBudgetExceeded;
        self.ticks += 1;
        _ = try self.session.controlTick(h.rt.max_control_drain);
        try self.collect();
    }
    pub fn step(self: *Host) !void {
        // Each active stem can queue its own short high-water top-up. Allow
        // four active jobs plus four target jobs on the same real Worker,
        // without raising the total-call budget; stop early when it is idle.
        if (self.worker.thread != null) for (0..8) |_| {
            if (!try self.worker.one()) break;
        };
        try self.tick();
        if (self.quanta >= 4096 or self.frames + 256 > f.max_frames) return error.FixedFrameBudgetExceeded;
        try self.session.renderInto(self.pcm[self.frames * 2 ..][0..512], 256);
        self.frames += 256;
        self.quanta += 1;
        try self.tick();
        const observed = try self.session.shutdownStatus();
        self.peak_instances = @max(self.peak_instances, observed.live_instances);
        self.peak_windows = @max(self.peak_windows, observed.prepared_stream_windows);
    }
    pub fn pair(self: *Host, ticket: f.Ticket) !?f.Terminal {
        var accepted: usize = 0;
        var terminal: ?f.Terminal = null;
        for (self.receipts[0..self.receipt_count]) |receipt| if (std.meta.eql(receipt.ticket, ticket)) {
            switch (receipt.event) {
                .accepted => accepted += 1,
                .terminal => |result| {
                    try t.expect(terminal == null);
                    terminal = result;
                },
            }
        };
        if (terminal != null) try t.expectEqual(@as(usize, 1), accepted);
        return terminal;
    }
    pub fn wait(self: *Host, ticket: f.Ticket) !f.Terminal {
        for (0..480) |_| {
            if (try self.pair(ticket)) |terminal| return terminal;
            try self.step();
        }
        try self.diagnose();
        return error.FixedTerminalBudgetExceeded;
    }
    pub fn diagnose(self: *Host) !void {
        // Bounded public observations only, after each actual Worker handshake.
        std.debug.print("crossfade diagnostic frames={d} ticks={d} worker_calls={d} receipts={d} provider_failures={d} source_ids={any} reads_by_source={any} counts={any} snapshot={any} status={any} shutdown={any}\n", .{ self.frames, self.ticks, self.worker.calls, self.receipt_count, self.provider.failures, self.provider.source_ids, self.provider.reads_by_source, self.actual.counts, try self.session.snapshot(), try self.session.status(), try self.session.shutdownStatus() });
    }
    pub fn start(self: *Host) !music.PhaseReceipt {
        const result = try self.wait(try self.session.start(self.bank.?, self.initial_state));
        try t.expect(result == .executed);
        return result.executed;
    }
    pub fn settled(self: *Host) !f.Session.SceneProgress {
        for (0..64) |_| {
            const progress = try self.session.sceneProgress(self.bank.?);
            if (progress.settled) {
                const scene = for (self.scene_states[0..self.scene_count], 0..) |state, index| {
                    if (state == progress.state) break index;
                } else return error.UnknownSceneState;
                try t.expectEqual(self.layer_counts[scene], progress.window_count);
                return progress;
            }
            try self.step();
        }
        return error.FixedSceneRetirementBudgetExceeded;
    }
    pub fn renderTo(self: *Host, minimum: u64) !void {
        while (self.frames < minimum) try self.step();
    }
    pub fn pending(self: *Host) !void {
        for (0..32) |_| {
            if ((try self.session.snapshot()).pending) return;
            try self.step();
        }
        return error.NoActualPendingTransition;
    }
    pub fn stopped(self: *Host) !void {
        for (0..64) |_| {
            if (self.overlay_ticket) |ticket| {
                if ((try self.session.overlayLifetime(ticket)).physical_drained) {
                    try self.session.acknowledgeOverlay(ticket);
                    self.overlay_ticket = null;
                }
            }
            const d = try self.session.shutdownStatus();
            if (d.active_music_groups + d.retired_music_groups + d.pending_plans + d.prepared_stream_windows + d.in_flight_requests + d.queued_requests + d.live_instances == 0) return;
            try self.step();
        }
        return error.FixedStopDrainBudgetExceeded;
    }
    pub fn finish(self: *Host) !void {
        // A failed operation can leave an outstanding handshake. Acquire it
        // before cleanup observes plain Worker-owned provider fields.
        if (self.worker.thread != null and self.worker.request.load(.acquire) != self.worker.completed.load(.acquire)) _ = try self.worker.finishOne(self.worker.request.load(.acquire));
        self.provider.fail_target_once = false;
        self.provider.fail_sound_once = null;
        self.session.beginShutdown() catch |err| switch (err) {
            error.DrainPending, error.CommandQueueFull => {},
            else => return err,
        };
        for (0..96) |_| {
            if (self.load_ticket) |ticket| {
                const actual = try self.session.pollLoad(ticket);
                if (actual != .pending) {
                    try self.session.acknowledgeLoad(ticket);
                    self.load_ticket = null;
                }
            }
            try self.collect();
            if (self.overlay_ticket) |ticket| {
                if ((try self.session.overlayLifetime(ticket)).physical_drained) {
                    try self.session.acknowledgeOverlay(ticket);
                    self.overlay_ticket = null;
                }
            }
            const d = try self.session.shutdownStatus();
            const status = try self.session.status();
            if (self.overlay_ticket == null and !status.overlay_occupied and self.load_ticket == null and status.binding != null and status.binding.?.current == null and d.control_drained and d.load_transactions == 0 and d.active_music_groups == 0 and d.retired_music_groups == 0 and d.sample_leases == 0 and d.provider_sources == 0 and !d.source_close_pending) break;
            try self.step();
        } else return error.FixedShutdownDrainBudgetExceeded;
        try self.worker.join();
        const closed = try self.session.close();
        if (closed.shutdown.sample_leases != 0 or closed.shutdown.live_instances != 0) @panic("closed crossfade facade retained resources");
        self.provider.inner.expectReturned() catch @panic("provider tokens not actually returned");
        self.actual.destroy() catch @panic("closed crossfade provider remained bound");
        a.free(self.pcm);
        a.free(self.bytes);
        a.destroy(self);
    }
    pub fn cleanup(self: *Host) void {
        self.finish() catch |err| {
            self.worker.join() catch {};
            std.debug.print("crossfade unresolved Worker/facade backing retained: {s}\n", .{@errorName(err)});
        };
    }
};
