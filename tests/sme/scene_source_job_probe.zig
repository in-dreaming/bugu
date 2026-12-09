//! Passive source-replenishment diagnosis. No engine decisions or injected waits.
//! Each lane has exactly one writer; readers require actual owner joins.
const std = @import("std");
const audio = @import("bugu_audio");
const Route = @import("sme-owned-device-route").Route;
const streaming = audio.runtime.streaming;
const S = streaming.Service;
const Music = audio.music.MusicRuntime;
const Config = struct { handle: streaming.Handle, layer: u64, sound: u64, segment: u64 };
const Kind = enum { supply, supply_defer, selected, completed, accept_begin, accept_end, publication_before, publication_released, admission, admission_gate, schedule, freeze };
const Row = struct { sequence: u64 = 0, frame: u64, kind: Kind, data: [10]u64 = @splat(0) };
const Lane = struct {
    rows: [512]Row = undefined,
    total: u64 = 0,
    overflow: bool = false,
    fn add(self: *Lane, row: Row) void {
        if (self.total == std.math.maxInt(u64)) {
            self.overflow = true;
            return;
        }
        var actual = row;
        actual.sequence = self.total;
        self.rows[@intCast(self.total % 512)] = actual;
        self.total += 1;
    }
    fn dump(self: *const Lane, owner: []const u8, fault_frame: u64) void {
        const first = self.total -| 512;
        const oldest = if (self.total != 0) self.rows[@intCast(first % 512)].frame else 0;
        const newest = if (self.total != 0) self.rows[@intCast((self.total - 1) % 512)].frame else 0;
        std.debug.print("source-job lane={s} total={d} retained={d} overwritten={d} overflow={} oldest_frame={d} newest_frame={d} fault_frame={d} frame_kind={s}\n", .{ owner, self.total, self.total - first, first, self.overflow, oldest, newest, fault_frame, if (std.mem.eql(u8, owner, "render")) "actual_attempt" else "callback_completed_snapshot" });
        for (first..self.total) |n| {
            const r = self.rows[@intCast(n % 512)];
            std.debug.print("source-job owner={s} seq={d} frame={d} kind={s} data=[{d},{d},{d},{d},{d},{d},{d},{d},{d},{d}]\n", .{ owner, r.sequence, r.frame, @tagName(r.kind), r.data[0], r.data[1], r.data[2], r.data[3], r.data[4], r.data[5], r.data[6], r.data[7], r.data[8], r.data[9] });
        }
    }
};
const Summary = struct {
    count: u64 = 0,
    first_frame: u64 = 0,
    last_frame: u64 = 0,
    overflow: bool = false,
    fn add(self: *Summary, frame: u64) void {
        if (self.count == 0) self.first_frame = frame;
        self.last_frame = frame;
        if (self.count == std.math.maxInt(u64)) self.overflow = true else self.count += 1;
    }
};
fn Summaries(comptime E: type) type {
    return struct {
        values: [@typeInfo(E).@"enum".fields.len]Summary = @splat(.{}),
        fn add(self: *@This(), reason: E, frame: u64) void {
            self.values[@intFromEnum(reason)].add(frame);
        }
        fn overflowed(self: *const @This()) bool {
            for (self.values) |v| if (v.overflow) return true;
            return false;
        }
        fn dump(self: *const @This(), owner: []const u8, category: []const u8) void {
            inline for (@typeInfo(E).@"enum".fields, 0..) |f, i| {
                const v = self.values[i];
                std.debug.print("source-job summary owner={s} category={s} reason={s} count={d} first_callback_frame={d} last_callback_frame={d} overflow={} raw_sequence=false\n", .{ owner, category, f.name, v.count, v.first_frame, v.last_frame, v.overflow });
            }
        }
    };
}
const SupplyReason = @FieldType(streaming.stream.TestSupplyReturn, "reason");
const DeferReason = @FieldType(streaming.stream.LiveObservationDeferV1, "reason");

// Pure offline checker. Missing/overwritten/duplicate stages are not complete.
// Owner-local sequences are never compared across owners. Multiple admissions
// conservatively reject this proof; false does not establish a business failure.
fn unique(lane: *const Lane, kind: Kind, handle: streaming.Handle, job: u64) ?Row {
    var found: ?Row = null;
    for (lane.total -| 512..lane.total) |n| {
        const r = lane.rows[@intCast(n % 512)];
        if (r.kind != kind or r.data[0] != handle.index or r.data[1] != handle.generation or r.data[2] != job) continue;
        if (found != null) return null;
        found = r;
    }
    return found;
}
fn completeChain(c: *const Lane, w: *const Lane, r: *const Lane, handle: streaming.Handle, job: u64) bool {
    if (c.overflow or w.overflow or r.overflow) return false;
    const q = unique(c, .supply, handle, job) orelse return false;
    const selected_row = unique(w, .selected, handle, job) orelse return false;
    const completed = unique(w, .completed, handle, job) orelse return false;
    const begin = unique(c, .accept_begin, handle, job) orelse return false;
    const end = unique(c, .accept_end, handle, job) orelse return false;
    const before = unique(c, .publication_before, handle, job) orelse return false;
    const released = unique(c, .publication_released, handle, job) orelse return false;
    const admission = unique(r, .admission, handle, job) orelse return false;
    const gate = unique(r, .admission_gate, handle, job) orelse return false;
    if (q.data[6] != @intFromEnum(SupplyReason.queued) or q.data[8] & 3 != 3 or q.data[9] != 0) return false;
    if (!(q.sequence < begin.sequence and begin.sequence < before.sequence and before.sequence < released.sequence and released.sequence < end.sequence)) return false;
    if (selected_row.sequence >= completed.sequence or admission.sequence +| 1 != gate.sequence) return false;
    if (!std.mem.eql(u64, selected_row.data[0..6], completed.data[0..6]) or !std.mem.eql(u64, selected_row.data[0..6], begin.data[0..6])) return false;
    if (!std.mem.eql(u64, begin.data[0..9], end.data[0..9]) or end.data[9] <= begin.data[8]) return false;
    if (q.data[3] != begin.data[3] or begin.data[5] == 0 or begin.data[4] > std.math.maxInt(u64) - begin.data[5]) return false;
    if (!std.mem.eql(u64, before.data[0..7], released.data[0..7]) or !std.mem.eql(u64, before.data[0..7], admission.data[0..7])) return false;
    if (before.data[5] != begin.data[4] or before.data[6] != begin.data[4] + begin.data[5] or before.data[9] & 1 == 0 or before.data[7] < before.data[6]) return false;
    const flags = admission.data[9];
    if (flags & 255 != @intFromEnum(streaming.stream.render_observation.Result.admitted) or (flags >> 8) & 0xffffffff != 0 or (flags >> 48) & 15 != 15) return false;
    if (admission.data[7] != before.data[5] or admission.data[8] < before.data[6]) return false;
    if (gate.data[3] != before.data[4] or gate.data[8] != 1 or gate.data[5] < before.data[4] or gate.data[7] < gate.data[5] or gate.data[6] +| 1 != before.data[4]) return false;
    return true;
}
pub const Probe = struct {
    frames: *std.atomic.Value(u64),
    route: *Route = undefined,
    identity: Route.AttachmentIdentity = undefined,
    service: *S = undefined,
    previous_tick: ?Music.TickHook = null,
    previous_supply: @FieldType(S, "test_supply_return_hook") = null,
    previous_selected: @FieldType(S, "test_worker_hook") = null,
    previous_stage: @FieldType(S, "test_worker_stage_hook") = null,
    previous_accept: @FieldType(S, "test_acceptance_hook") = null,
    previous_publication: @FieldType(S, "test_publication_hook") = null,
    previous_attempt: @FieldType(S, "test_visibility_attempt") = null,
    config: Config = undefined,
    ready: std.atomic.Value(bool) = .init(false),
    frozen: std.atomic.Value(bool) = .init(false),
    control: Lane = .{},
    worker: Lane = .{},
    render: Lane = .{},
    control_schedule: Summaries(Route.Testing.TraceSchedulePoint) = .{},
    worker_schedule: Summaries(Route.Testing.TraceSchedulePoint) = .{},
    supply_summary: Summaries(SupplyReason) = .{},
    defer_summary: Summaries(DeferReason) = .{},
    worker_cache: ?[10]u64 = null, // Only Worker writes/reads.
    accept_cache: ?[10]u64 = null, // Only Control writes/reads.
    publication_cache: ?[10]u64 = null,
    failure: ?anyerror = null, // Control only, examined after joins.
    freeze_reason: u64 = 0,
    fault_frame: u64 = 0,
    freeze_observed_frame: u64 = 0,
    pub fn install(self: *Probe, route: *Route, identity: Route.AttachmentIdentity) !void {
        self.route = route;
        self.identity = identity;
        const installed = try Route.Testing.observeSceneSourceJobs(route, identity, .{ .context = self, .call = tick });
        self.service = installed.service;
        self.previous_tick = installed.previous_tick;
        self.previous_supply = self.service.test_supply_return_hook;
        self.previous_selected = self.service.test_worker_hook;
        self.previous_stage = self.service.test_worker_stage_hook;
        self.previous_accept = self.service.test_acceptance_hook;
        self.previous_publication = self.service.test_publication_hook;
        self.previous_attempt = self.service.test_visibility_attempt;
        self.service.test_supply_return_hook = .{ .context = self, .call = supply };
        self.service.test_worker_hook = .{ .context = self, .call = selected };
        self.service.test_worker_stage_hook = .{ .context = self, .call = stage };
        self.service.test_acceptance_hook = .{ .context = self, .call = accept };
        self.service.test_publication_hook = .{ .context = self, .call = publication };
        self.service.test_visibility_attempt = .{ .context = self, .call = attempt };
        try Route.Testing.resumeSceneSourceJobs(route, identity);
    }
    fn active(self: *const Probe) bool {
        return self.ready.load(.acquire) and !self.frozen.load(.acquire);
    }
    fn frame(self: *const Probe) u64 {
        return self.frames.load(.acquire);
    }
    fn matches(self: *const Probe, handle: streaming.Handle) bool {
        return handle.index == self.config.handle.index and handle.generation == self.config.handle.generation;
    }
    pub fn tick(raw: *anyopaque, point: Music.TickStage) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.previous_tick) |old| old.call(old.context, point);
        if (point != .before_stream_supply or self.ready.load(.acquire) or self.frozen.load(.acquire)) return;
        const binding = Route.Testing.sceneEdgeSourceBinding(self.route, self.identity, 3) catch |err| {
            self.failure = err;
            return;
        };
        if (binding) |b| {
            self.config = .{ .handle = b.handle, .layer = b.layer, .sound = b.sound, .segment = b.segment };
            self.ready.store(true, .release);
        }
    }
    fn supply(raw: *anyopaque, value: streaming.stream.TestSupplyReturn) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.previous_supply) |old| old.call(old.context, value);
        if (!self.active() or !self.matches(value.handle)) return;
        const mask: u64 = @as(u64, @intFromBool(value.job != null)) | (@as(u64, @intFromBool(value.job_slot != null)) << 1) | (@as(u64, @intFromBool(value.pending_job != null)) << 2) | (@as(u64, @intFromBool(value.available != null)) << 3) | (@as(u64, @intFromBool(value.pending_observed)) << 4) | (@as(u64, @intFromBool(value.nested_prefetch)) << 5);
        if (value.reason == .queued) self.control.add(.{ .frame = self.frame(), .kind = .supply, .data = .{ value.handle.index, value.handle.generation, value.job orelse 0, value.job_slot orelse 0, value.pending_job orelse 0, value.available orelse 0, @intFromEnum(value.reason), @intFromEnum(value.operation), mask, if (value.returned_error) |err| @intFromError(err) else 0 } });
        if (value.reason != .queued) self.supply_summary.add(value.reason, self.frame());
        if (value.deferred) |d| self.defer_summary.add(d.reason, self.frame());
    }
    fn selected(raw: *anyopaque, id: u64) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.previous_selected) |old| old.call(old.context, id);
        if (!self.active()) return;
        self.worker_cache = null;
        for (self.service.jobs, 0..) |*job, index| {
            if (job.state.load(.acquire) != .running) continue;
            if (job.descriptor.job != id or !self.matches(job.handle)) continue;
            const data: [10]u64 = .{ job.handle.index, job.handle.generation, id, index, job.ordinal, job.count, job.descriptor.target_cursor, job.descriptor.loop_epoch, @intFromEnum(job.priority), job.descriptor.realize_frame };
            self.worker_cache = data;
            self.worker.add(.{ .frame = self.frame(), .kind = .selected, .data = data });
            break;
        }
    }
    fn stage(raw: *anyopaque, point: streaming.stream.WorkerStage, id: u64) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.previous_stage) |old| old.call(old.context, point, id);
        if (!self.active() or point != .after_completed) return;
        // The completion release permits reuse: only the pre-release cache and
        // the API's copied ID survive. No completed job/slot reads here.
        if (self.worker_cache) |data| if (data[2] == id) self.worker.add(.{ .frame = self.frame(), .kind = .completed, .data = data });
    }
    fn accept(raw: *anyopaque, point: streaming.stream.AcceptanceStage, index: usize) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.previous_accept) |old| old.call(old.context, point, index);
        if (!self.active()) return;
        if (point == .before_accept_job) {
            self.accept_cache = null;
            const job = &self.service.jobs[index];
            if (!self.matches(job.handle)) return;
            const data: [10]u64 = .{ job.handle.index, job.handle.generation, job.descriptor.job, index, job.ordinal, job.count, @intFromEnum(job.outcome), @intFromEnum(job.failure), self.service.accepted_count, 0 };
            self.accept_cache = data;
            self.control.add(.{ .frame = self.frame(), .kind = .accept_begin, .data = data });
        } else if (point == .after_accept_job) {
            if (self.accept_cache) |cached| {
                var data = cached;
                data[9] = self.service.accepted_count;
                self.control.add(.{ .frame = self.frame(), .kind = .accept_end, .data = data });
                self.accept_cache = null;
            }
        }
    }
    fn publication(raw: *anyopaque, point: streaming.stream.PublicationStage, ordinal: u64) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.previous_publication) |old| old.call(old.context, point, ordinal);
        // Render-side frontier notifications never access Control's caches.
        if (point != .before_publication_release and point != .after_publication_release) return;
        if (!self.active()) return;
        if (point == .before_publication_release) {
            self.publication_cache = null;
            const entry = &self.service.publications[@intCast((ordinal - 1) % self.service.publications.len)];
            const d = entry.descriptor;
            if (d.stream_slot != self.config.handle.index or d.stream_generation != self.config.handle.generation) return;
            const data: [10]u64 = .{ d.stream_slot, d.stream_generation, d.worker_job, d.batch_id, d.publication_ordinal, d.prefix_start, d.prefix_end, entry.ring.produced.load(.acquire), entry.ring.renderProduced(), 3 };
            self.publication_cache = data;
            self.control.add(.{ .frame = self.frame(), .kind = .publication_before, .data = data });
        } else if (self.publication_cache) |cached| {
            if (cached[4] != ordinal) return;
            var data = cached;
            data[7] = 0;
            data[8] = 0;
            data[9] = 0;
            self.control.add(.{ .frame = self.frame(), .kind = .publication_released, .data = data });
            self.publication_cache = null;
        }
    }
    fn attempt(raw: *anyopaque, a: *const streaming.stream.render_observation.Attempt) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.previous_attempt) |old| old.call(old.context, a);
        if (!self.active()) return;
        const d = a.descriptor orelse return;
        if (d.stream_slot != self.config.handle.index or d.stream_generation != self.config.handle.generation) return;
        const flags: u64 = @as(u64, @intFromEnum(a.result)) | (@as(u64, a.error_code) << 8) | (@as(u64, @intFromBool(a.effects.visible_advanced)) << 48) | (@as(u64, @intFromBool(a.effects.read_advanced)) << 49) | (@as(u64, @intFromBool(a.visible_produced != null)) << 50) | (@as(u64, @intFromBool(a.produced != null)) << 51);
        self.render.add(.{ .frame = a.frame, .kind = .admission, .data = .{ d.stream_slot, d.stream_generation, d.worker_job, d.batch_id, d.publication_ordinal, d.prefix_start, d.prefix_end, a.visible_produced orelse 0, a.produced orelse 0, flags } });
        self.render.add(.{ .frame = a.frame, .kind = .admission_gate, .data = .{ d.stream_slot, d.stream_generation, d.worker_job, d.publication_ordinal, a.gate, a.frontier, a.read, a.head orelse 0, @intFromBool(a.head != null), a.order } });
    }
    pub fn schedule(raw: *anyopaque, point: Route.Testing.TraceSchedulePoint) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (!self.active()) return;
        const frame_now = self.frame();
        switch (point) {
            .worker_enter, .worker_returned, .worker_deferred, .park_ack_before, .park_ack_after => self.worker_schedule.add(point, frame_now),
            .control_enter, .control_leave, .owner_destroyed, .worker_joined, .provider_destroy_before => self.control_schedule.add(point, frame_now),
        }
    }
    pub fn freeze(self: *Probe, reason: u64, fault_frame: u64) void {
        if (self.frozen.load(.acquire)) return;
        self.freeze_reason = reason;
        self.fault_frame = fault_frame;
        self.freeze_observed_frame = self.frame();
        self.control.add(.{ .frame = self.freeze_observed_frame, .kind = .freeze, .data = .{ reason, fault_frame, 0, 0, 0, 0, 0, 0, 0, 0 } });
        self.frozen.store(true, .release);
    }
    pub fn verifyAfterJoin(self: *const Probe) !void {
        if (self.failure) |err| return err;
        if (!self.ready.load(.acquire)) return error.SourceBindingNotObserved;
        if (self.control.overflow or self.worker.overflow or self.render.overflow) return error.DiagnosticSequenceOverflow;
        if (self.control_schedule.overflowed() or self.worker_schedule.overflowed() or self.supply_summary.overflowed() or self.defer_summary.overflowed()) return error.DiagnosticSummaryOverflow;
    }
    /// Offline retained-job proof only, not a whole-Play or fault-cause verdict.
    /// Caller must establish both owner joins first.
    pub fn completeJobAfterJoin(self: *const Probe, handle: streaming.Handle, job: u64) bool {
        return self.ready.load(.acquire) and self.matches(handle) and completeChain(&self.control, &self.worker, &self.render, handle, job);
    }
    /// Caller must prove actual Worker and Render joins before calling.
    pub fn dump(self: *const Probe) void {
        const configured = self.ready.load(.acquire);
        std.debug.print("source-job header ready={} frozen={} failure={any} freeze_reason={d} fault_frame={d} freeze_observed_callback_frame={d} capacity_each=512 retention=nearby-critical-window whole_play_guaranteed=false cross_owner_total_order=false\n", .{ configured, self.frozen.load(.acquire), self.failure, self.freeze_reason, self.fault_frame, self.freeze_observed_frame });
        if (configured) std.debug.print("source-job binding source_layer_index=3 handle_slot={d} generation={d} layer={d} sound={d} segment={d}\n", .{ self.config.handle.index, self.config.handle.generation, self.config.layer, self.config.sound, self.config.segment });
        self.control.dump("control", self.fault_frame);
        self.worker.dump("worker", self.fault_frame);
        self.render.dump("render", self.fault_frame);
        self.control_schedule.dump("control", "schedule");
        self.worker_schedule.dump("worker", "schedule");
        self.supply_summary.dump("control", "nonqueued_supply");
        self.defer_summary.dump("control", "supply_defer");
        std.debug.print("source-job retention=nearby-critical-window summaries_are_not_raw_sequences=true whole_play_chain_guaranteed=false\n", .{});
        std.debug.print("source-job limits: pending_job is a slot not an ID; completed rows use pre-release identity, not decoded outcome; accepted_count delta proves commit only when changed; missing before_accept does not mean no attempt (typed availability/capacity defer unobserved); worker_returned does not prove worked; overwritten history and callback-frame snapshots cannot prove a complete fault-time chain.\n", .{});
    }
};

test "source job recorder retains precise last 512 local sequences" {
    var lane: Lane = .{};
    for (0..700) |n| lane.add(.{ .frame = n * 64, .kind = .selected });
    try std.testing.expectEqual(@as(u64, 700), lane.total);
    try std.testing.expect(!lane.overflow);
    const first = lane.total -| 512;
    try std.testing.expectEqual(@as(u64, 188), first);
    for (first..lane.total) |n| {
        const row = lane.rows[@intCast(n % 512)];
        try std.testing.expectEqual(n, row.sequence);
        try std.testing.expectEqual(n * 64, row.frame);
    }
}

test "source job recorder freeze stops next owner entry" {
    var frames: std.atomic.Value(u64) = .init(4096);
    var probe: Probe = .{ .frames = &frames };
    // Schedule before install must not dereference undefined engine state.
    Probe.schedule(&probe, .worker_enter);
    try std.testing.expectEqual(@as(u64, 0), probe.worker.total);
    probe.config = .{ .handle = .{ .index = 0, .generation = 1 }, .layer = 7, .sound = 8, .segment = 9 };
    probe.ready.store(true, .release);
    Probe.schedule(&probe, .worker_enter);
    Probe.schedule(&probe, .control_enter);
    const a: streaming.stream.render_observation.Attempt = .{};
    probe.freeze(1, 4000);
    const c = probe.control.total;
    const w = probe.worker.total;
    const r = probe.render.total;
    Probe.schedule(&probe, .worker_returned);
    Probe.schedule(&probe, .control_leave);
    Probe.attempt(&probe, &a);
    probe.freeze(2, 9000);
    try std.testing.expectEqual(c, probe.control.total);
    try std.testing.expectEqual(w, probe.worker.total);
    try std.testing.expectEqual(r, probe.render.total);
    try std.testing.expectEqual(@as(u64, 4000), probe.fault_frame);
    try std.testing.expectEqual(@as(u64, 4096), probe.freeze_observed_frame);
}

test "source job recorder opportunity summaries do not evict critical rows" {
    var frames: std.atomic.Value(u64) = .init(0);
    var probe: Probe = .{ .frames = &frames };
    const handle: streaming.Handle = .{ .index = 2, .generation = 7 };
    probe.config = .{ .handle = handle, .layer = 7, .sound = 8, .segment = 9 };
    probe.ready.store(true, .release);
    probe.worker.add(.{ .frame = 0, .kind = .selected });
    probe.render.add(.{ .frame = 0, .kind = .admission });
    Probe.supply(&probe, .{ .operation = .request, .handle = handle, .reason = .queued, .job = 11, .job_slot = 3 });
    for (0..6000) |n| {
        frames.store(n, .release);
        Probe.schedule(&probe, .worker_enter);
        Probe.schedule(&probe, .control_enter);
        Probe.supply(&probe, .{ .operation = .request, .handle = handle, .reason = .pending });
    }
    try std.testing.expectEqual(@as(u64, 1), probe.control.total);
    try std.testing.expectEqual(@as(u64, 1), probe.worker.total);
    try std.testing.expectEqual(@as(u64, 1), probe.render.total);
    const wi = @intFromEnum(Route.Testing.TraceSchedulePoint.worker_enter);
    const ci = @intFromEnum(Route.Testing.TraceSchedulePoint.control_enter);
    const si = @intFromEnum(SupplyReason.pending);
    try std.testing.expectEqual(@as(u64, 6000), probe.worker_schedule.values[wi].count);
    try std.testing.expectEqual(@as(u64, 0), probe.control_schedule.values[wi].count);
    try std.testing.expectEqual(@as(u64, 6000), probe.control_schedule.values[ci].count);
    try std.testing.expectEqual(@as(u64, 0), probe.worker_schedule.values[ci].count);
    try std.testing.expectEqual(@as(u64, 6000), probe.supply_summary.values[si].count);
    try std.testing.expectEqual(@as(u64, 0), probe.supply_summary.values[si].first_frame);
    try std.testing.expectEqual(@as(u64, 5999), probe.supply_summary.values[si].last_frame);
    probe.freeze(2, 0);
    Probe.schedule(&probe, .worker_enter);
    Probe.schedule(&probe, .control_enter);
    Probe.supply(&probe, .{ .operation = .request, .handle = handle, .reason = .pending });
    try std.testing.expectEqual(@as(u64, 6000), probe.worker_schedule.values[wi].count);
    try std.testing.expectEqual(@as(u64, 6000), probe.control_schedule.values[ci].count);
    try std.testing.expectEqual(@as(u64, 6000), probe.supply_summary.values[si].count);
    var summary: Summary = .{ .count = std.math.maxInt(u64), .first_frame = 1, .last_frame = 2 };
    summary.add(3);
    try std.testing.expect(summary.overflow);
    try std.testing.expectEqual(std.math.maxInt(u64), summary.count);
    try std.testing.expectEqual(@as(u64, 1), summary.first_frame);
    try std.testing.expectEqual(@as(u64, 3), summary.last_frame);
}

test "source job recorder synthetic chain rejects missing or mismatched stages" {
    // These rows exercise the checker, not real audio/engine behavior.
    const h: streaming.Handle = .{ .index = 2, .generation = 7 };
    var c: Lane = .{};
    var w: Lane = .{};
    var r: Lane = .{};
    c.add(.{ .frame = 10, .kind = .supply, .data = .{ 2, 7, 11, 3, 0, 0, @intFromEnum(SupplyReason.queued), 0, 3, 0 } });
    w.add(.{ .frame = 10, .kind = .selected, .data = .{ 2, 7, 11, 3, 100, 20, 0, 0, 0, 0 } });
    w.add(.{ .frame = 10, .kind = .completed, .data = .{ 2, 7, 11, 3, 100, 20, 0, 0, 0, 0 } });
    c.add(.{ .frame = 10, .kind = .accept_begin, .data = .{ 2, 7, 11, 3, 100, 20, 0, 0, 40, 0 } });
    c.add(.{ .frame = 10, .kind = .publication_before, .data = .{ 2, 7, 11, 55, 66, 100, 120, 120, 100, 3 } });
    c.add(.{ .frame = 10, .kind = .publication_released, .data = .{ 2, 7, 11, 55, 66, 100, 120, 0, 0, 0 } });
    c.add(.{ .frame = 10, .kind = .accept_end, .data = .{ 2, 7, 11, 3, 100, 20, 0, 0, 40, 41 } });
    r.add(.{ .frame = 20, .kind = .admission, .data = .{ 2, 7, 11, 55, 66, 100, 120, 100, 120, @as(u64, @intFromEnum(streaming.stream.render_observation.Result.admitted)) | (@as(u64, 15) << 48) } });
    r.add(.{ .frame = 20, .kind = .admission_gate, .data = .{ 2, 7, 11, 66, 10, 66, 65, 66, 1, 0 } });
    try std.testing.expect(completeChain(&c, &w, &r, h, 11));
    const lanes = [_]*Lane{ &c, &w, &r };
    for (lanes) |lane| for (0..lane.total) |i| {
        const saved = lane.rows[i];
        lane.rows[i].kind = .freeze;
        try std.testing.expect(!completeChain(&c, &w, &r, h, 11));
        lane.rows[i] = saved;
        for (0..3) |field| {
            lane.rows[i].data[field] += 1;
            try std.testing.expect(!completeChain(&c, &w, &r, h, 11));
            lane.rows[i] = saved;
        }
    };
    for ([_]usize{ 3, 4, 5, 6 }) |field| {
        r.rows[0].data[field] += 1;
        try std.testing.expect(!completeChain(&c, &w, &r, h, 11));
        r.rows[0].data[field] -= 1;
    }
    c.rows[4].data[9] = 40;
    try std.testing.expect(!completeChain(&c, &w, &r, h, 11));
    c.rows[4].data[9] = 41;
    r.rows[0].data[9] &= ~(@as(u64, 1) << 48);
    try std.testing.expect(!completeChain(&c, &w, &r, h, 11));
}
