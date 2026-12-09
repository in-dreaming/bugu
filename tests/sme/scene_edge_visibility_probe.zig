//! Test-only Control delay. The actual audio callback never waits.
const std = @import("std");
const t = std.testing;
const audio = @import("bugu_audio");
const Route = @import("sme-owned-device-route").Route;
const stream = audio.runtime.streaming;
pub const Mode = enum { none, before_cue, cross_deadline };
pub const Probe = struct {
    mode: Mode,
    frames: *std.atomic.Value(u64),
    route: *Route,
    identity: Route.AttachmentIdentity,
    service: *stream.Service = undefined,
    armed: bool = false, // Control only
    first_cue: u64 = 0,
    target: std.atomic.Value(u64) = .init(0),
    captured: std.atomic.Value(bool) = .init(false),
    capture_gate: u64 = 0, // Render writes, Control reads only after captured acquire
    capture_frame: u64 = 0,
    capture_frontier: u64 = 0,
    eligible_gate: u64 = 0, // Render only until close/join
    eligible_frame: u64 = 0,
    eligible_frontier: u64 = 0,
    attempt: ?stream.stream.render_observation.Attempt = null,
    attempts: usize = 0,
    descriptor: ?stream.visibility.Descriptor = null, // Control only
    produced: u64 = 0,
    visible: u64 = 0,
    release_callback_frame: u64 = 0,
    released: bool = false,
    candidate_at_hold: ?Route.Testing.RetainedEdgeIdentity = null,
    failure: ?anyerror = null,
    pub fn install(self: *Probe) !void {
        self.service = try Route.Testing.observeSceneEdgePublication(self.route, self.identity, .{ .context = self, .call = publication }, .{ .context = self, .call = event });
    }
    // Fixed-size copies and atomics only. The original attempt has completed;
    // this proves a captured frontier, not a pause at the frontier load itself.
    fn event(raw: *anyopaque, a: *const stream.stream.render_observation.Attempt) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        const ordinal = self.target.load(.acquire);
        if (ordinal == 0) return;
        if (!self.captured.load(.monotonic)) {
            self.capture_gate = a.gate;
            self.capture_frame = a.frame;
            self.capture_frontier = a.frontier;
            self.captured.store(true, .release);
        }
        if (self.eligible_gate == 0 and a.frontier >= ordinal) {
            self.eligible_gate = a.gate;
            self.eligible_frame = a.frame;
            self.eligible_frontier = a.frontier;
        }
        if (a.descriptor) |d| if (d.publication_ordinal == ordinal) {
            if (self.attempt == null) self.attempt = a.*;
            self.attempts += 1;
        };
    }
    fn publication(raw: *anyopaque, stage: stream.stream.PublicationStage, ordinal: u64) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        // Render-side publication stages do not read any Control-owned field.
        if (stage != .before_publication_release and stage != .after_publication_release) return;
        if (stage == .after_publication_release) {
            if (ordinal == self.target.load(.acquire)) self.released = true;
            return;
        }
        if (!self.armed or self.descriptor != null) return;
        const entry = &self.service.publications[@intCast((ordinal - 1) % self.service.publications.len)];
        const d = entry.descriptor;
        // Select the actual source descriptor crossing the authored tail end.
        if (d.stream_slot != 0 or d.prefix_start >= 102000 or d.prefix_end < 102000) return;
        const active = Route.Testing.sceneEdgeIsActiveSource(self.route, self.identity, d.stream_slot, d.stream_generation) catch |err| {
            self.failure = err;
            return;
        };
        if (!active) {
            self.failure = error.NotActiveSource;
            return;
        }
        self.descriptor = d;
        self.produced = entry.ring.produced.load(.acquire);
        self.visible = entry.ring.renderProduced();
        self.candidate_at_hold = Route.Testing.retainedEdgeIdentity(self.route, self.identity, false) catch |err| {
            self.failure = err;
            return;
        };
        self.target.store(ordinal, .release);
        const begin = std.Io.Clock.awake.now(t.io);
        while (true) {
            const observed = self.captured.load(.acquire);
            // Branch B only qualifies if this real attempt preceded the cue.
            // Return releases the Control-side hook; never leave Render waiting.
            if (observed and self.mode == .cross_deadline and self.capture_frame >= self.first_cue) {
                self.failure = error.WindowAlreadyMissed;
                return;
            }
            if (observed and (self.mode != .cross_deadline or self.frames.load(.acquire) >= self.first_cue + 256)) break;
            if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 2 * std.time.ns_per_s) {
                self.failure = error.ControlBarrierTimeout;
                return;
            }
            std.Io.sleep(t.io, .fromMilliseconds(1), .awake) catch |err| {
                self.failure = err;
                return;
            };
        }
        self.release_callback_frame = self.frames.load(.acquire);
    }
    /// Only after actual close/join: no concurrent Render-owned reads.
    pub fn verify(self: *const Probe) !void {
        if (self.failure) |err| return err;
        const d = self.descriptor orelse return error.PublicationConditionNotReached;
        try t.expect(self.released and self.captured.load(.acquire));
        try t.expect(self.produced >= d.prefix_end and self.visible < 102000);
        try t.expect(self.capture_frontier < d.publication_ordinal);
        try t.expect(self.eligible_gate > self.capture_gate and self.eligible_frontier >= d.publication_ordinal);
        const a = self.attempt orelse return error.MissingRealAdmission;
        try t.expectEqual(@as(usize, 1), self.attempts);
        try t.expectEqualDeep(d, a.descriptor.?);
        try t.expectEqual(self.eligible_gate, a.gate);
        try t.expect(a.frontier >= d.publication_ordinal);
        // This experiment qualifies the unbound preparation stage only.
        try t.expect(self.candidate_at_hold == null);
        try t.expect(a.result == .admitted and a.effects.visible_advanced and a.effects.read_advanced);
        try t.expectEqual(d.prefix_start, a.visible_produced.?);
        try t.expect(a.produced.? >= d.prefix_end);
        if (self.mode == .before_cue) try t.expect(self.release_callback_frame + 512 < self.first_cue) else try t.expect(self.release_callback_frame >= self.first_cue + 256);
    }
    pub fn dump(self: *const Probe) void {
        std.debug.print("visibility experiment mode={s} failure={any} cue={d} release_callback={d} produced={d} visible={d} candidate_at_hold={any} released={}\n", .{ @tagName(self.mode), self.failure, self.first_cue, self.release_callback_frame, self.produced, self.visible, self.candidate_at_hold != null, self.released });
        if (self.descriptor) |d| std.debug.print("actual descriptor={any}\n", .{d});
        std.debug.print("first_observed_attempt gate={d} frame={d} frontier={d}; first-containing gate={d} frame={d} frontier={d}; admissions={d}\n", .{ self.capture_gate, self.capture_frame, self.capture_frontier, self.eligible_gate, self.eligible_frame, self.eligible_frontier, self.attempts });
        if (self.attempt) |a| std.debug.print("actual admission gate={d} frame={d} frontier={d} read={d} result={s} error={d} visible_before={any} produced={any} visible_advanced={} read_advanced={}\n", .{ a.gate, a.frame, a.frontier, a.read, @tagName(a.result), a.error_code, a.visible_produced, a.produced, a.effects.visible_advanced, a.effects.read_advanced });
    }
};
