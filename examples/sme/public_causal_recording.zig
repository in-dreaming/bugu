//! Public profile-5 host-driven recording with a real file-backed Opus source.
//! All source identities and operations come from caller paths and arguments.
//! Render and Worker use owned persistent threads; Control never waits inside
//! an engine operation. This is an offline host, not device callback support.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const bank = @import("sme-bank");
const capture = music.CausalRecordingV1;
const replay = music.CausalReplayV1;
const exporter = @import("sme-author-causal-recording-export");
const V2 = music.MusicSourceProviderV2;
const Binding = @typeInfo(@FieldType(V2, "open")).pointer.child;
const Token = @typeInfo(Binding).@"fn".params[1].type.?;
const BindFunction = @typeInfo(@FieldType(V2, "bind")).pointer.child;
const Identity = @typeInfo(BindFunction).@"fn".params[1].type.?;
const read_scratch_bytes = 4096;
const max_source_bytes: u64 = 64 * 1024 * 1024;
const quantum: u32 = 256;
// Session permits a positive partial quantum. One 64-frame physical call fits
// the existing per-call witness bound; a full 256-frame call does not. Keep the
// owner's quantum/identity and CLI duration unchanged, and service between
// calls without changing the RenderBridge budgets or serializing active roles.
const render_frames: u32 = capture.max_recordable_render_frames;
const render_calls_per_quantum: usize = quantum / render_frames;
comptime {
    std.debug.assert(quantum % render_frames == 0);
}
// A declared host work/frame ceiling, independent of expected runtime state.
const max_host_frames: u64 = 2_880_000;
const max_host_steps: usize = (max_host_frames + render_frames - 1) / render_frames;
// A rejected preparation may be followed by a distinct caller request. Never
// keep issuing replacement requests indefinitely under a hostile schedule.
const max_state_submissions: usize = 8;
const max_stop_submissions: usize = 8;
// Offline caller pacing only. A replacement gets bounded Worker/Control
// preparation time before Render resumes; no engine or format limit changes.
pub const max_active_preparation_steps: usize = 64;

// This provider reuses real BankSourceProviderV2 authentication and token
// custody, but supplies encoded bytes by bounded positional reads of the
// caller's source-bank file. Only its Worker accesses mutable provider state;
// concurrent Control/Render activity is explicitly allowed.
pub const FileProvider = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    backing: *music.BankSourceProviderV2,
    bank_file: std.Io.File,
    bank_file_bytes: u64,
    blob_file_offset: u64,
    runtime: ?*music.MusicRuntime = null,
    source_disk_bytes: u64 = 0,
    validation_file_reads: u64 = 0,
    file_reads: u64 = 0,
    read_bytes: u64 = 0,
    max_read_bytes: usize = 0,
    wrong_role_calls: u64 = 0,

    /// bank_file is the actual compiled-bank file, borrowed until destruction.
    /// The caller owns its lifecycle and excludes edits throughout playback.
    /// Validate the descriptor against the loader's exact input before runtime
    /// callbacks begin; all encoded resources stay in their actual bank region.
    pub fn create(allocator: std.mem.Allocator, io: std.Io, compiled: []const u8, bank_file: std.Io.File) !*FileProvider {
        if (compiled.len > max_source_bytes) return error.SourceTooLarge;
        const backing = try music.BankSourceProviderV2.create(allocator, compiled, .{});
        errdefer backing.destroy() catch unreachable;
        // load() has already validated directory order, bounds, table identity,
        // stride, content hash and every original encoded resource hash.
        const directory = bank.schema.header_bytes + @intFromEnum(bank.schema.Table.blob) * bank.schema.directory_entry_bytes;
        const blob_file_offset = try bank.decode(u64, compiled[directory + 8 ..]);
        const blob_file_length = try bank.decode(u64, compiled[directory + 16 ..]);
        if (blob_file_length != backing.loaded.tables.blob.len or blob_file_offset > compiled.len or blob_file_length > compiled.len - blob_file_offset) return error.InvalidBankLayout;
        const self = try allocator.create(FileProvider);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .backing = backing, .bank_file = bank_file, .bank_file_bytes = compiled.len, .blob_file_offset = blob_file_offset };
        const before = try bank_file.stat(io);
        if (before.kind != .file or before.size != compiled.len) return error.SourceLengthMismatch;
        var buffer: [read_scratch_bytes]u8 = undefined;
        var offset: usize = 0;
        while (offset < compiled.len) {
            const count = @min(compiled.len - offset, buffer.len);
            self.validation_file_reads += 1;
            const actual = try bank_file.readPositional(io, &.{buffer[0..count]}, offset);
            if (actual != count or !std.mem.eql(u8, buffer[0..count], compiled[offset..][0..count])) return error.BankFileMismatch;
            offset += count;
        }
        const after = try bank_file.stat(io);
        if (after.kind != .file or after.size != before.size or after.inode != before.inode or
            !std.meta.eql(after.mtime, before.mtime) or !std.meta.eql(after.ctime, before.ctime)) return error.SourceChanged;
        for (backing.sounds[0..backing.stream_count]) |sound_index| {
            const sound = backing.loaded.tables.sounds[sound_index];
            if (sound.blob_offset > backing.loaded.tables.blob.len or sound.blob_length > backing.loaded.tables.blob.len - sound.blob_offset) return error.InvalidSource;
            self.source_disk_bytes = try std.math.add(u64, self.source_disk_bytes, sound.blob_length);
            if (self.source_disk_bytes > max_source_bytes) return error.SourceTooLarge;
        }
        return self;
    }

    pub fn provider(self: *FileProvider) V2 {
        return .{ .context = self, .bind = bind, .open = open, .read_at = read, .close = close, .unbind = unbind };
    }

    pub fn retainedBytes(self: *const FileProvider) !u64 {
        return std.math.add(u64, @sizeOf(FileProvider), try self.backing.retainedBytes());
    }

    /// Call only after runtime source-retirement acknowledgment and callback
    /// quiescence. A failed retirement never drops provider custody or files.
    pub fn destroy(self: *FileProvider) !void {
        try self.backing.destroy();
        self.allocator.destroy(self);
    }

    fn workerOnly(self: *FileProvider) V2.Error!void {
        const owner = self.runtime orelse {
            self.wrong_role_calls +|= 1;
            return error.SourceReadFailed;
        };
        const worker_thread = owner.worker_thread;
        if (!owner.worker_guard.load(.acquire) or worker_thread == null or worker_thread.? != std.Thread.getCurrentId()) {
            self.wrong_role_calls +|= 1;
            return error.SourceReadFailed;
        }
    }

    fn bind(raw: *anyopaque, identity: Identity) V2.Error!Token {
        const self: *FileProvider = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        const inner = self.backing.provider();
        return inner.bind(inner.context, identity);
    }

    fn open(raw: *anyopaque, binding: Token, request: V2.Request) V2.Error!V2.Opened {
        const self: *FileProvider = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        const inner = self.backing.provider();
        return inner.open(inner.context, binding, request);
    }

    fn read(raw: *anyopaque, binding: Token, token: u64, offset: u64, destination: []u8) V2.Error!void {
        const self: *FileProvider = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        const inner = self.backing.provider();
        // Ask the real provider to validate binding incarnation, live token and
        // offset. The empty span moves no encoded bytes out of its memory; all
        // bytes supplied to the codec below come from positional file reads.
        try inner.read_at(inner.context, binding, token, offset, destination[0..0]);
        const index: usize = @intCast(token - 1); // Authenticated above.
        const sound = self.backing.loaded.tables.sounds[self.backing.sounds[index]];
        if (destination.len > sound.blob_length - offset) return error.InvalidSource;
        const region = std.math.add(u64, self.blob_file_offset, sound.blob_offset) catch return error.InvalidSource;
        const file_offset = std.math.add(u64, region, offset) catch return error.InvalidSource;
        if (file_offset > self.bank_file_bytes or destination.len > self.bank_file_bytes - file_offset) return error.InvalidSource;
        var cursor: usize = 0;
        while (cursor < destination.len) {
            const count = @min(destination.len - cursor, read_scratch_bytes);
            self.file_reads +|= 1;
            self.max_read_bytes = @max(self.max_read_bytes, count);
            const read_count = self.bank_file.readPositional(self.io, &.{destination[cursor..][0..count]}, file_offset + cursor) catch return error.SourceReadFailed;
            self.read_bytes +|= read_count;
            if (read_count == 0 or read_count > count) return error.SourceReadFailed;
            cursor += read_count;
        }
    }

    fn close(raw: *anyopaque, binding: Token, token: u64) V2.Error!void {
        const self: *FileProvider = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        const inner = self.backing.provider();
        return inner.close(inner.context, binding, token);
    }

    fn unbind(raw: *anyopaque, binding: Token) V2.Error!void {
        const self: *FileProvider = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        const inner = self.backing.provider();
        return inner.unbind(inner.context, binding);
    }
};

const DriverClock = struct {
    requested: std.atomic.Value(u64) = .init(0),
    completed: std.atomic.Value(u64) = .init(0),
    engine_failed: std.atomic.Value(bool) = .init(false),
    recording_failed: std.atomic.Value(bool) = .init(false),
    fn accept(self: *DriverClock, comptime T: type, invocation: capture.Invocation(T)) void {
        switch (invocation) {
            .not_started => self.engine_failed.store(true, .release),
            .started => |actual| {
                if (actual.recording_failure != .none) self.recording_failed.store(true, .release);
                _ = actual.engine_result catch {
                    self.engine_failed.store(true, .release);
                    return;
                };
            },
        }
    }
    fn render(driver: *capture.RenderDriver, raw: *anyopaque) void {
        const self: *DriverClock = @ptrCast(@alignCast(raw));
        var output: [render_frames * 2]f32 = undefined;
        var done: u64 = 0;
        while (driver.keepRunning()) {
            if (done == self.requested.load(.acquire)) {
                std.Thread.yield() catch {};
                continue;
            }
            self.accept(void, driver.render(&output, render_frames));
            done += 1;
            self.completed.store(done, .release);
        }
    }
    fn worker(driver: *capture.WorkerDriver, raw: *anyopaque) void {
        const self: *DriverClock = @ptrCast(@alignCast(raw));
        var done: u64 = 0;
        while (driver.keepRunning()) {
            if (done == self.requested.load(.acquire)) {
                std.Thread.yield() catch {};
                continue;
            }
            self.accept(bool, driver.workerOne());
            done += 1;
            self.completed.store(done, .release);
        }
    }
    fn request(self: *DriverClock) u64 {
        return self.requested.fetchAdd(1, .acq_rel) + 1;
    }
    fn wait(self: *DriverClock, count: u64) void {
        while (self.completed.load(.acquire) < count) std.Thread.yield() catch {};
    }
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    control: *audio.ControlRuntime,
    renderer: *audio.RuntimeRenderer,
    owner: *music.MusicRuntime,
    provider: *FileProvider,
    bank_ref: ?music.MusicBankRefV1 = null,
    pending_load: ?music.MusicLoadTicketV1 = null,
    owner_destroyed: bool = false,
    provider_destroyed: bool = false,
    hosts_destroyed: bool = false,
    pub fn create(allocator: std.mem.Allocator, io: std.Io, compiled: []const u8, source: std.Io.File, seed: u64) !Runtime {
        const provider = try FileProvider.create(allocator, io, compiled, source);
        errdefer provider.destroy() catch {};
        const control = try audio.ControlRuntime.create(allocator);
        errdefer allocator.destroy(control);
        const renderer = try allocator.create(audio.RuntimeRenderer);
        errdefer allocator.destroy(renderer);
        renderer.* = audio.RuntimeRenderer.init(control, 48000);
        const owner = try music.MusicRuntime.createV1(allocator, control, renderer, .{ .kind = .offline, .seed = seed, .quantum_frames = quantum, .control_driver = .integrated, .snapshot_profile = .stream_direct_v1, .streaming_reservation = .release_profile });
        provider.runtime = owner;
        return .{ .allocator = allocator, .control = control, .renderer = renderer, .owner = owner, .provider = provider };
    }
    pub fn beginLoad(self: *Runtime, compiled: []const u8) !music.MusicLoadTicketV1 {
        const ticket = try self.owner.loadBankWithSourcesV2(compiled, self.provider.provider());
        self.pending_load = ticket;
        return ticket;
    }
    pub fn pollLoad(self: *Runtime, ticket: music.MusicLoadTicketV1) !bool {
        switch (try self.owner.pollLoad(ticket)) {
            .pending => return false,
            .ready => |value| {
                self.bank_ref = value.bank;
                try self.owner.acknowledgeLoad(ticket);
                self.pending_load = null;
                return true;
            },
            .failed => {
                try self.owner.acknowledgeLoad(ticket);
                self.pending_load = null;
                return error.BankLoadFailed;
            },
        }
    }
    /// Only after real stop/drain, source retirement, producer/writer joins and
    /// witness detach. No Worker identity reset or replacement is performed.
    pub fn destroy(self: *Runtime) !void {
        if (!self.owner_destroyed) {
            try self.owner.shutdown();
            var output: [quantum * 2]f32 = undefined;
            for (0..64) |_| {
                _ = try self.owner.controlTickV1(audio.runtime.max_control_drain);
                while (try self.owner.pollReceiptV1() != null) {}
                while (try self.owner.pollPhaseReceiptV1() != null) {}
                self.renderer.render(&output, quantum, 2);
                const result = self.owner.destroyQuiescent() catch |err| switch (err) {
                    error.DrainPending => continue,
                    else => return err,
                };
                self.owner_destroyed = true;
                if (result.sample_leases != 0 or result.live_instances != 0) return error.NonQuiescentDestruction;
                break;
            }
            if (!self.owner_destroyed) return error.CleanupDrainLimit;
        }
        if (!self.provider_destroyed) {
            self.provider.runtime = null;
            try self.provider.destroy();
            self.provider_destroyed = true;
        }
        if (!self.hosts_destroyed) {
            self.allocator.destroy(self.renderer);
            self.allocator.destroy(self.control);
            self.hosts_destroyed = true;
        }
    }
};

// Capture-only deterministic test rendezvous. All shared state is atomic;
// replay never installs this hook, and ordinary builds have no hook storage.
const ConsumeInterleave = struct {
    active: std.atomic.Value(bool) = .init(false),
    stage: std.atomic.Value(u8) = .init(0),
    index: std.atomic.Value(u64) = .init(0),
    generation: std.atomic.Value(u64) = .init(0),
    call: std.atomic.Value(u64) = .init(0),
    first: std.atomic.Value(u64) = .init(0),
    second: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    render_call: u64 = 0,
    counts: [48]u32 = @splat(0),
    offered: bool = false,
};

// One capture-only stop-gate rendezvous. The host and owned Render role only
// coordinate real operations; no descriptor, receipt, or stream state is set.
const VisibilityDrainInterleave = struct {
    job_slot: usize = 0,
    job_id: u64 = 0,
    target_frame: u64 = 0,
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    frontier: std.atomic.Value(u64) = .init(0),
};

const Run = struct {
    session: *capture.Session,
    render_clock: *DriverClock,
    worker_clock: *DriverClock,
    steps: usize = 0,
    recording_failed: bool = false,
    assembler_failure: ?anyerror = null,
    recording_failure_reported: bool = false,
    visibility_drain_reported: bool = false,
    last_terminal: ?music.MusicRuntimeReceiptV1 = null,
    failed_ticks: u64 = 0,
    last_tick_failure: ?anyerror = null,
    stop_started: bool = false,
    stop_ticket: ?music.MusicRequestTicketV1 = null,
    stop_submissions: usize = 0,
    ticket_wait_steps: usize = max_host_steps,
    state_request_running: bool = false,
    active_state_request: bool = false,
    testing: ?*Testing = null,
    consume_interleave: if (@import("builtin").is_test) ConsumeInterleave else void = if (@import("builtin").is_test) .{} else {},
    visibility_interleave: if (@import("builtin").is_test) VisibilityDrainInterleave else void = if (@import("builtin").is_test) .{} else {},
    fn prepareVisibilityStop(self: *Run) !void {
        if (!@import("builtin").is_test) return;
        const testing = self.testing orelse return;
        if (!testing.force_visibility_drain) return;
        const stream_service = self.session.owner.control.streaming_service.?;
        // Find a real queued refill while existing visible PCM covers the
        // ordinary stop lookahead and ramp. Do not request or fabricate a job.
        const needed = audio.runtime.scheduler.default_profile.min_plan_lead_frames + audio.runtime.scheduler.default_profile.late_race_budget_frames + render_frames;
        for (0..128) |_| {
            self.render_clock.wait(self.render_clock.requested.load(.acquire));
            self.worker_clock.wait(self.worker_clock.requested.load(.acquire));
            var buffered = true;
            var active: usize = 0;
            for (stream_service.slots) |*slot| if (slot.occupied and slot.pcm_ring.references.load(.acquire) != 0) {
                active += 1;
                const ring = &slot.pcm_ring;
                if (ring.stopped.load(.acquire) or ring.renderProduced() - ring.consumed.load(.acquire) < needed) buffered = false;
            };
            if (buffered and active != 0) for (stream_service.jobs, 0..) |*job, index| {
                if (job.state.load(.acquire) != .queued) continue;
                const slot = &stream_service.slots[job.handle.index];
                if (!slot.occupied or slot.generation != job.handle.generation or slot.cancel.load(.acquire) or
                    slot.pcm_ring.stopped.load(.acquire) or slot.pcm_ring.references.load(.acquire) == 0) continue;
                self.visibility_interleave.job_slot = index;
                self.visibility_interleave.job_id = job.descriptor.job;
                return;
            };
            try self.step();
        }
        return error.VisibilityRefillNotReached;
    }
    fn testVisibilityPublication(raw: *anyopaque, stage: audio.runtime.streaming.stream.PublicationStage, frontier: u64) void {
        if (!@import("builtin").is_test) return;
        if (stage != .after_frontier) return;
        const self: *Run = @ptrCast(@alignCast(raw));
        const cut = &self.visibility_interleave;
        const stream_service = self.session.owner.control.streaming_service.?;
        if (stream_service.last_render_frame.load(.acquire) != cut.target_frame or cut.entered.load(.acquire)) return;
        cut.frontier.store(frontier, .release);
        cut.entered.store(true, .release);
        for (0..1_000_000) |_| {
            if (cut.release.load(.acquire)) return;
            std.Thread.yield() catch {};
        }
        cut.failed.store(true, .release);
    }
    fn forceVisibilityStop(self: *Run, ticket: music.MusicRequestTicketV1) !void {
        if (!@import("builtin").is_test) return;
        const testing = self.testing orelse return;
        if (!testing.force_visibility_drain) return;
        const stream_service = self.session.owner.control.streaming_service.?;
        const cut = &self.visibility_interleave;
        const pending = self.session.owner.pending orelse return error.VisibilityStopNotScheduled;
        if (pending.operation != .stop or pending.request_ticket == null or !std.meta.eql(pending.request_ticket.?, ticket)) return error.VisibilityStopNotScheduled;
        const block = try self.session.owner.control.scheduled.get(pending.block);
        if (block.block.count != 1 or block.block.commands[0].payload != .group_stop) return error.VisibilityStopNotScheduled;
        cut.target_frame = block.block.commands[0].identity.execute_frame;
        const job = &stream_service.jobs[cut.job_slot];
        if (job.state.load(.acquire) != .queued or job.descriptor.job != cut.job_id) return error.VisibilityRefillChanged;
        // The same persistent Worker completes the already queued real job.
        // No Control acceptance occurs until Render has captured its frontier.
        for (0..stream_service.jobs.len) |_| {
            self.worker_clock.wait(self.worker_clock.request());
            self.service();
            if (job.state.load(.acquire) == .completed) break;
        } else return error.VisibilityWorkerDeadline;
        if (job.descriptor.job != cut.job_id or job.outcome != .ready) return error.VisibilityRefillFailed;
        for (0..self.ticket_wait_steps) |_| {
            const frame = self.session.owner.renderer.renderFrame();
            if (frame == cut.target_frame) break;
            if (frame > cut.target_frame or cut.target_frame - frame < render_frames) return error.VisibilityStopFrame;
            if (self.steps == max_host_steps) return error.HostWorkLimit;
            self.steps += 1;
            self.render_clock.wait(self.render_clock.request());
            self.service();
            try self.checkDrivers();
        } else return error.VisibilityStopFrame;
        if (self.steps == max_host_steps) return error.HostWorkLimit;
        self.steps += 1;
        stream_service.test_publication_hook = .{ .context = self, .call = testVisibilityPublication };
        const render_count = self.render_clock.request();
        defer {
            cut.release.store(true, .release);
            self.render_clock.wait(render_count);
            stream_service.test_publication_hook = null;
        }
        for (0..1_000_000) |_| {
            if (cut.entered.load(.acquire)) break;
            std.Thread.yield() catch {};
        } else return error.VisibilityFrontierDeadline;
        try self.tick("forced stop-gate frontier acceptance");
        self.service();
        const captured = cut.frontier.load(.acquire);
        const published = stream_service.publication_head.load(.acquire);
        if (published <= captured) return error.VisibilityPublicationNotReached;
        // Only a genuine ready, nonstale acceptance publishes a descriptor.
        // Authenticate the selected job in that actual new immutable range;
        // another completion or a cancelled selected job cannot satisfy it.
        var selected_published = false;
        for (captured..published) |ordinal| {
            const publication = &stream_service.publications[@intCast(ordinal % stream_service.publications.len)];
            selected_published = selected_published or publication.descriptor.worker_job == cut.job_id;
        }
        if (!selected_published) return error.VisibilitySelectedJobNotPublished;
        // The gate keeps its real captured frontier. The new publication is
        // left unread while this gate executes the genuine stop and ramp.
        cut.release.store(true, .release);
        self.render_clock.wait(render_count);
        stream_service.test_publication_hook = null;
        if (cut.failed.load(.acquire)) return error.VisibilityFrontierDeadline;
        try self.tick("after forced stop gate");
        try self.collectReceipts();
        try self.checkDrivers();
        const receipt = self.last_terminal orelse return error.StopNotExecuted;
        if (!std.meta.eql(receipt.ticket, ticket) or receipt.event != .terminal or receipt.event.terminal != .executed) return error.StopNotExecuted;
        try self.session.owner.control.drainStatus();
        if (!stream_service.hasPendingRenderVisibility()) return error.VisibilityDrainNotReached;
        if ((try self.session.drainStatus()).engine_drained) return error.VisibilityDrainUnexpectedlyComplete;
        testing.visibility_forced += 1;
        testing.visibility_captured_frontier = captured;
        testing.visibility_published_head = published;
        testing.visibility_post_stop_read = stream_service.publication_read.load(.acquire);
    }
    fn consumeWait(self: *Run, while_stage: u8) void {
        if (!@import("builtin").is_test) return;
        for (0..1_000_000) |_| {
            if (self.consume_interleave.stage.load(.acquire) != while_stage or !self.consume_interleave.active.load(.acquire)) return;
            std.Thread.yield() catch {};
        }
        self.consume_interleave.failed.store(true, .release);
        self.consume_interleave.stage.store(5, .release);
    }
    fn testConsume(raw: *anyopaque, point: audio.runtime.streaming.stream.OfflineCheckpoint) void {
        if (!@import("builtin").is_test) return;
        const self: *Run = @ptrCast(@alignCast(raw));
        const testing = self.testing orelse return;
        if (!testing.force_consumed_interleave) return;
        const cut = &self.consume_interleave;
        if (point.site == .stream_consumed_release) {
            if (point.edge != .after or point.index >= 48) return;
            const call = self.render_clock.requested.load(.acquire);
            if (cut.render_call != call) {
                cut.render_call = call;
                @memset(&cut.counts, 0);
                cut.offered = false;
            }
            cut.counts[@intCast(point.index)] += 1;
            // Offer the first actual sample of this call while the existing
            // Control tick executes. If no capacity read is reached, tick exit
            // releases this offer and no forced-interleave success is claimed.
            if (!cut.offered and cut.active.load(.acquire)) {
                cut.offered = true;
                self.consumeWait(0);
            }
            const stage = cut.stage.load(.acquire);
            if ((stage != 1 and stage != 3) or point.index != cut.index.load(.acquire) or point.generation != cut.generation.load(.acquire)) return;
            if (stage == 1) {
                if (cut.counts[@intCast(point.index)] < 2 or cut.counts[@intCast(point.index)] >= render_frames - 1) return;
                cut.call.store(call, .release);
                cut.first.store(point.value, .release);
                cut.stage.store(2, .release);
                self.consumeWait(2);
            } else {
                if (point.value != cut.first.load(.acquire) + 1 or call != cut.call.load(.acquire) or cut.counts[@intCast(point.index)] >= render_frames) cut.failed.store(true, .release);
                cut.second.store(point.value, .release);
                cut.stage.store(4, .release);
                self.consumeWait(4);
            }
            return;
        }
        if (point.site != .stream_ring_consumed or testing.consumed_forced != 0 or !cut.active.load(.acquire)) return;
        var stage = cut.stage.load(.acquire);
        if (point.edge == .before and stage == 0) {
            cut.index.store(point.index, .release);
            cut.generation.store(point.generation, .release);
            cut.stage.store(1, .release);
            stage = 1;
        }
        if (point.edge == .before and (stage == 1 or stage == 3)) {
            const wanted: u8 = if (stage == 1) 2 else 4;
            for (0..1_000_000) |_| {
                stage = cut.stage.load(.acquire);
                if (stage == wanted or stage == 5) break;
                if (self.render_clock.completed.load(.acquire) == self.render_clock.requested.load(.acquire)) {
                    cut.stage.store(5, .release);
                    return;
                }
                std.Thread.yield() catch {};
            } else {
                cut.failed.store(true, .release);
                cut.stage.store(5, .release);
                return;
            }
        }
        if (point.index != cut.index.load(.acquire) or point.generation != cut.generation.load(.acquire)) return;
        stage = cut.stage.load(.acquire);
        if (point.edge == .after and stage == 2) {
            if (point.value != cut.first.load(.acquire)) cut.failed.store(true, .release);
            cut.stage.store(3, .release);
        } else if (point.edge == .after and stage == 4) {
            if (point.value != cut.second.load(.acquire)) cut.failed.store(true, .release);
            testing.consumed_forced += 1;
            testing.consumed_first = cut.first.load(.acquire);
            testing.consumed_second = cut.second.load(.acquire);
            testing.consumed_call = cut.call.load(.acquire);
            testing.consumed_index = point.index;
            testing.consumed_generation = point.generation;
            cut.stage.store(5, .release);
        }
    }
    fn accept(self: *Run, comptime T: type, invocation: capture.Invocation(T)) !T {
        return switch (invocation) {
            .not_started => |err| err,
            .started => |actual| blk: {
                if (actual.recording_failure != .none) {
                    self.recording_failed = true;
                    self.reportRecordingFailure();
                }
                break :blk try actual.engine_result;
            },
        };
    }
    fn step(self: *Run) !void {
        if (self.steps == max_host_steps) return error.HostWorkLimit;
        self.steps += 1;
        if (@import("builtin").is_test) if (self.testing) |testing| {
            if (testing.force_consumed_interleave and testing.consumed_forced == 0) {
                if (self.render_clock.completed.load(.acquire) != self.render_clock.requested.load(.acquire)) return error.ConsumedInterleaveBusy;
                self.consume_interleave.stage.store(0, .release);
                self.consume_interleave.active.store(true, .release);
            }
        };
        const render_count = self.render_clock.request();
        const worker_count = self.worker_clock.request();
        // Real operations may overlap; no fixture target visibility or expected
        // runtime result is installed. Host pacing merely bounds work.
        try self.tick("before producer completion");
        self.service();
        self.render_clock.wait(render_count);
        self.worker_clock.wait(worker_count);
        try self.tick("after producer completion");
        try self.collectReceipts();
        try self.checkDrivers();
    }
    fn playQuanta(self: *Run, quanta: usize) !void {
        const before = if (@import("builtin").is_test) self.session.owner.renderer.renderFrame() else 0;
        for (0..quanta) |_| {
            for (0..render_calls_per_quantum) |_| try self.step();
        }
        if (@import("builtin").is_test) if (self.testing) |testing| {
            testing.playback_frames += self.session.owner.renderer.renderFrame() - before;
        };
    }
    fn drainStep(self: *Run) !void {
        const stopped = self.stop_ticket orelse return error.StopNotExecuted;
        const receipt = self.last_terminal orelse return error.StopNotExecuted;
        if (!std.meta.eql(receipt.ticket, stopped) or receipt.event != .terminal or receipt.event.terminal != .executed) return error.StopNotExecuted;
        if (self.steps == max_host_steps) return error.HostWorkLimit;
        self.steps += 1;
        // Only finalization uses this stable-frame phase. Complete every
        // already requested Render before deciding whether another is needed.
        // Worker stays on its original thread and all operations are recorded.
        self.render_clock.wait(self.render_clock.requested.load(.acquire));
        self.worker_clock.wait(self.worker_clock.requested.load(.acquire));
        self.worker_clock.wait(self.worker_clock.request());
        try self.tick("post-stop stable-frame drain");
        try self.collectReceipts();
        const control_needs_render = if (self.session.owner.control.drainStatus()) |_| false else |err| switch (err) {
            error.DrainPending => true,
            else => return err,
        };
        // A stopped group can leave a previously published PCM prefix unread.
        // Its visibility lease requires a real gate even after ordinary
        // Control obligations are clear. Both role clocks are parked here;
        // already admitted publications need only the normal Control poll.
        const stream_service = self.session.owner.control.streaming_service;
        const visibility_needs_render = if (stream_service) |value| value.hasPendingRenderVisibility() else false;
        const needs_render = control_needs_render or visibility_needs_render;
        if (!control_needs_render and visibility_needs_render) {
            if (self.testing) |testing| testing.drain_visibility_only += 1;
            if (@import("builtin").is_test and !self.visibility_drain_reported) {
                self.visibility_drain_reported = true;
                std.debug.print("public causal visibility-only drain: step={d} frame={d} head={d} read={d} tail={d} windows={d}\n", .{
                    self.steps,
                    self.session.owner.renderer.renderFrame(),
                    stream_service.?.publication_head.load(.acquire),
                    stream_service.?.publication_read.load(.acquire),
                    stream_service.?.publication_tail.load(.acquire),
                    self.session.owner.generation.?.windowCount(),
                });
            }
        }
        if (self.testing) |testing| {
            testing.drain_steps += 1;
            if (!needs_render) testing.drain_without_render += 1;
        }
        if (needs_render) {
            // A real remaining engine obligation (including fade/pins,
            // scheduled work or unread visibility) gets bounded advancement.
            self.render_clock.wait(self.render_clock.request());
            try self.tick("post-stop completed Render drain");
            try self.collectReceipts();
            if (!control_needs_render and visibility_needs_render) if (self.testing) |testing| {
                if (stream_service.?.publication_read.load(.acquire) == stream_service.?.publication_head.load(.acquire) and
                    stream_service.?.publication_tail.load(.acquire) == stream_service.?.publication_head.load(.acquire)) testing.drain_visibility_acknowledged += 1;
            };
        }
        try self.checkDrivers();
    }
    fn collectReceipts(self: *Run) !void {
        while (try self.accept(?music.MusicRuntimeReceiptV1, self.session.pollReceipt())) |receipt| {
            switch (receipt.event) {
                .terminal => |terminal| {
                    self.last_terminal = receipt;
                    std.debug.print("public causal request terminal: request={d} outcome={s}", .{ receipt.ticket.request_id, @tagName(terminal) });
                    if (terminal == .rejected) std.debug.print(" failure={s}", .{@tagName(terminal.rejected)});
                    std.debug.print("\n", .{});
                    if (terminal == .rejected) if (self.stop_ticket) |stopped| if (std.meta.eql(stopped, receipt.ticket)) {
                        // A consumed rejection closes this exact stop ticket.
                        // Cleanup may now issue a bounded, distinct stop; it
                        // never retries the failed tick or claims it executed.
                        self.stop_ticket = null;
                        self.stop_started = false;
                        std.debug.print("public causal stop rejected: request={d}; a new cleanup stop is permitted\n", .{receipt.ticket.request_id});
                    };
                    if (self.testing) |testing| switch (terminal) {
                        .rejected => testing.rejected_tickets += 1,
                        .executed => testing.executed_tickets += 1,
                        else => {},
                    };
                },
                else => {},
            }
            self.service();
        }
        while (try self.accept(?music.PhaseReceipt, self.session.pollPhaseReceipt()) != null) self.service();
        self.service();
    }
    fn checkDrivers(self: *Run) !void {
        if (@import("builtin").is_test) if (self.consume_interleave.failed.load(.acquire)) return error.ConsumedInterleaveDeadline;
        if (self.render_clock.engine_failed.load(.acquire) or self.worker_clock.engine_failed.load(.acquire)) return error.EngineDriverFailed;
        self.recording_failed = self.recording_failed or self.render_clock.recording_failed.load(.acquire) or self.worker_clock.recording_failed.load(.acquire);
        if (self.recording_failed) self.reportRecordingFailure();
    }
    fn reportRecordingFailure(self: *Run) void {
        if (!@import("builtin").is_test or self.recording_failure_reported) return;
        const storage = self.session.storage;
        if (storage.recordingFailure() == .none) return;
        self.recording_failure_reported = true;
        // Control-only diagnostics. Every sampled field is atomic; no live
        // writer Result or mutable producer payload is read here. The shared
        // pin retains the first cause even if writer failure follows it.
        std.debug.print("public causal first recording failure: local={s} pin={s} frontier={s} acceptance={s} readiness={s} render={s}\n", .{
            @tagName(storage.failure.load(.acquire)),
            @tagName(storage.pin.failure_value.load(.acquire)),
            @tagName(storage.frontier.failure.load(.acquire)),
            @tagName(storage.acceptance.failure.load(.acquire)),
            @tagName(storage.readiness.failure.load(.acquire)),
            @tagName(storage.render_bridge.failure.load(.acquire)),
        });
    }
    fn tick(self: *Run, location: []const u8) !void {
        defer if (@import("builtin").is_test) {
            self.consume_interleave.active.store(false, .release);
            self.consume_interleave.stage.store(5, .release);
            if (self.testing) |testing| testing.consumed_barrier_failed = self.consume_interleave.failed.load(.acquire);
        };
        const invocation = self.session.controlTick(audio.runtime.max_control_drain);
        _ = self.accept(usize, invocation) catch |err| {
            // Non-RT host diagnostics retain the exact executed error. A
            // started InvalidState is only an unverified recorded candidate;
            // only the assembler can prove its cause and permit final sealing.
            std.debug.print("public causal controlTick failed: error={s} invocation={s} location={s} step={d} recording_failure={s} render_completed={d}/{d} worker_completed={d}/{d}\n", .{
                @errorName(err),                                   @tagName(invocation),                       location,                                   self.steps,
                @tagName(self.session.storage.recordingFailure()), self.render_clock.completed.load(.acquire), self.render_clock.requested.load(.acquire), self.worker_clock.completed.load(.acquire),
                self.worker_clock.requested.load(.acquire),
            });
            if (invocation == .started and err == error.InvalidState) {
                self.failed_ticks += 1;
                self.last_tick_failure = err;
                if (self.testing) |testing| testing.failed_ticks += 1;
                // Continue with NEW host operations. The failing tick is never
                // retried or presented as successful, and its partial effects
                // remain in the runtime and recording. A rejected request must
                // still be consumed below before a distinct request is made.
                return;
            }
            return err;
        };
    }
    fn testTick(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
        if (!@import("builtin").is_test) return;
        const self: *Run = @ptrCast(@alignCast(raw));
        const testing = self.testing orelse return;
        if (testing.forced != 0) return;
        const selected = switch (testing.cut) {
            .none => false,
            .cold_supply => stage == .before_stream_supply,
            .active_supply => stage == .before_background_supply and self.session.owner.has_executed,
            .active_request_supply => stage == .before_stream_supply and self.active_state_request,
        };
        if (!selected) return;
        testing.forced += 1;
        // Qualification-only scheduling of an ACTUAL render after this tick's
        // accepted-frame read. No error, observation, or engine state is set.
        // Production Control never waits, and normal host overlap is unchanged.
        self.render_clock.wait(self.render_clock.requested.load(.acquire));
        self.render_clock.wait(self.render_clock.request());
    }
    fn detachTesting(self: *Run) void {
        if (@import("builtin").is_test) {
            self.session.owner.test_tick_hook = null;
            self.visibility_interleave.release.store(true, .release);
            if (self.session.owner.control.streaming_service) |stream_service| stream_service.test_publication_hook = null;
        }
    }
    fn service(self: *Run) void {
        _ = self.session.serviceAssembler(512) catch |err| {
            if (self.assembler_failure == null) {
                self.assembler_failure = err;
                std.debug.print("public causal assembler failed: error={s} lane={d} step={d} recording_failure={s}\n", .{ @errorName(err), (self.session.storage.next_lane + 7) % 8, self.steps, @tagName(self.session.storage.recordingFailure()) });
                self.session.diagnoseAssemblyFailure();
            }
            self.recording_failed = true;
            self.reportRecordingFailure();
        };
    }
    fn stop(self: *Run, reference: music.MusicBankRefV1) !music.MusicRequestTicketV1 {
        if (self.stop_submissions == max_stop_submissions) return error.StopRequestLimit;
        try self.prepareVisibilityStop();
        for (0..self.ticket_wait_steps) |_| {
            const invocation = self.session.submit(reference, .{ .stop = .emergency_ramp });
            switch (invocation) {
                .not_started => |err| {
                    if (err != error.DrainRequired) return err;
                    try self.step();
                },
                .started => {
                    self.stop_started = true;
                    self.stop_submissions += 1;
                    const ticket = try self.accept(music.MusicRequestTicketV1, invocation);
                    self.stop_ticket = ticket;
                    std.debug.print("public causal stop request: request={d} submission={d}\n", .{ ticket.request_id, self.stop_submissions });
                    // Explicit shutdown boundary: process the new stop before
                    // asking Render for another quantum. Playback operations
                    // above retain their ordinary concurrent host pacing.
                    try self.tick("after explicit stop submission");
                    try self.collectReceipts();
                    try self.forceVisibilityStop(ticket);
                    return ticket;
                },
            }
        }
        return error.StopAdmissionDeadline;
    }
    fn awaitTicket(self: *Run, ticket: music.MusicRequestTicketV1) !music.MusicRuntimeReceiptV1 {
        if (self.last_terminal) |last| if (std.meta.eql(last.ticket, ticket)) return last;
        for (0..self.ticket_wait_steps) |_| {
            try self.step();
            if (self.last_terminal) |last| if (std.meta.eql(last.ticket, ticket)) return last;
        }
        return error.TicketDeadline;
    }
    fn awaitExecuted(self: *Run, ticket: music.MusicRequestTicketV1) !void {
        const receipt = try self.awaitTicket(ticket);
        if (receipt.event.terminal != .executed) return error.RequestDidNotExecute;
    }
    fn prepareColdReplacement(self: *Run, ticket: music.MusicRequestTicketV1) !void {
        // The rejected original remains rejected. This explicit offline host
        // boundary gives the NEW cold request preparation time before another
        // Render quantum. Worker and Control still run on their original roles;
        // no engine operation waits or changes its strict accepted-frame check.
        if ((try self.session.owner.snapshotV1()).state != .ready) return;
        self.render_clock.wait(self.render_clock.requested.load(.acquire));
        std.debug.print("public causal cold replacement preparation: request={d}\n", .{ticket.request_id});
        for (0..self.ticket_wait_steps) |_| {
            if (self.steps == max_host_steps) return error.HostWorkLimit;
            self.steps += 1;
            if (self.testing) |testing| testing.cold_preparation_steps += 1;
            const worker_count = self.worker_clock.request();
            try self.tick("cold replacement before Worker completion");
            self.service();
            self.worker_clock.wait(worker_count);
            try self.tick("cold replacement after Worker completion");
            try self.collectReceipts();
            try self.checkDrivers();
            if (self.last_terminal) |last| if (std.meta.eql(last.ticket, ticket)) return;
            // Public .starting is published only after a genuine prepared
            // schedule. It is permission to resume host rendering, never a
            // substitute for this ticket's eventual executed terminal receipt.
            if ((try self.session.owner.snapshotV1()).state == .starting) {
                std.debug.print("public causal cold replacement scheduled: request={d}; resuming Render overlap\n", .{ticket.request_id});
                return;
            }
        }
        return error.ColdPreparationDeadline;
    }
    fn activeReplacementBaseline(self: *Run, reference: music.MusicBankRefV1, rejected: music.MusicRequestTicketV1) !?music.MusicRuntimeStatusV1 {
        // setState is the only state-request producer and permits one request
        // at a time. Check the consumed original terminal before a NEW submit.
        const terminal = self.last_terminal orelse return error.ActivePreparationBusy;
        if (!std.meta.eql(terminal.ticket, rejected) or terminal.event != .terminal or
            terminal.event.terminal != .rejected or terminal.event.terminal.rejected != .invalid_state)
            return error.ActivePreparationBusy;
        self.render_clock.wait(self.render_clock.requested.load(.acquire));
        const status = (try self.session.status()).engine;
        if (status.state != .playing) return null;
        // Session.status validates this live session and copied V1 identity.
        // snapshot() is also a public copied read: unlike snapshotV1().pending,
        // its pending bit describes a plan/fill/cleanup, not an in-flight ticket.
        // Neither read enters a hidden Control operation or changes the owner.
        const plan = try self.session.owner.snapshot();
        if (self.stop_started or status.kind != .offline or status.pending or status.resident_transaction_pending or
            status.degraded or status.rendering_segment != status.committed_segment or
            status.bank == null or !std.meta.eql(status.bank.?, reference) or plan.pending or
            plan.state != .playing or plan.render_frame != status.render_frame or
            plan.asset_generation != reference.asset_generation or plan.transport_epoch != status.transport_epoch or
            plan.committed_state != status.committed_state or plan.committed_segment != status.committed_segment)
            return error.ActivePreparationBusy;
        return status;
    }
    fn prepareActiveReplacement(self: *Run, ticket: music.MusicRequestTicketV1, baseline: music.MusicRuntimeStatusV1) !void {
        // This boundary belongs only to the new singleton replacement after
        // its predecessor's real rejection. The initial request and ordinary
        // playback retain Run.step's actual three-role overlap.
        self.render_clock.wait(self.render_clock.requested.load(.acquire));
        const render_requests = self.render_clock.requested.load(.acquire);
        var limit = @min(self.ticket_wait_steps, max_active_preparation_steps);
        if (@import("builtin").is_test) if (self.testing) |testing| {
            limit = @min(limit, testing.active_preparation_step_limit);
        };
        if (self.testing) |testing| {
            testing.active_preparation_attempts += 1;
            testing.active_replacement_ticket = ticket.request_id;
            testing.active_preparation_frame = baseline.render_frame;
        }
        std.debug.print("public causal active replacement preparation: request={d} frame={d} step_limit={d}; bounded offline Render pacing\n", .{ ticket.request_id, baseline.render_frame, limit });
        for (0..limit) |index| {
            if (self.steps == max_host_steps) return error.HostWorkLimit;
            self.steps += 1;
            if (self.testing) |testing| testing.active_preparation_steps += 1;
            const worker_count = self.worker_clock.request();
            try self.tick("active replacement before Worker completion");
            self.service();
            self.worker_clock.wait(worker_count);
            try self.tick("active replacement after Worker completion");
            try self.collectReceipts();
            try self.checkDrivers();
            const status = (try self.session.status()).engine;
            const plan = try self.session.owner.snapshot();
            if (self.render_clock.requested.load(.acquire) != render_requests or
                status.render_frame != baseline.render_frame or plan.render_frame != baseline.render_frame)
                return error.ActivePreparationRenderAdvanced;
            // A real terminal always wins. Never turn a rejection into a plan
            // or wait for execution with Render intentionally not requested.
            if (self.last_terminal) |last| if (std.meta.eql(last.ticket, ticket)) return;
            if (status.state != .playing or plan.state != .playing or status.bank == null or
                !std.meta.eql(status.bank, baseline.bank) or status.transport_epoch != baseline.transport_epoch or
                plan.asset_generation != baseline.bank.?.asset_generation or plan.transport_epoch != baseline.transport_epoch or
                status.committed_state != baseline.committed_state or status.committed_segment != baseline.committed_segment or
                plan.committed_state != baseline.committed_state or plan.committed_segment != baseline.committed_segment)
                return error.ActivePreparationStateChanged;
            // Baseline excluded every existing plan and this host submitted
            // exactly one request. The new public plan bit therefore belongs
            // to that request; V1.pending alone would be a false readiness test.
            if (plan.pending) {
                if (self.testing) |testing| {
                    testing.active_preparation_scheduled += 1;
                    testing.active_preparation_resume_frame = status.render_frame;
                }
                std.debug.print("public causal active replacement scheduled: request={d} steps={d} frame={d} render_calls_during_preparation=0; resuming Render overlap, execution still pending\n", .{ ticket.request_id, index + 1, status.render_frame });
                return;
            }
            if (status.pending) {
                if (self.testing) |testing| testing.active_preparation_inflight_only_steps += 1;
            }
        }
        std.debug.print("public causal active replacement preparation deadline: request={d} steps={d} frame={d}; no execution claimed\n", .{ ticket.request_id, limit, baseline.render_frame });
        return error.ActivePreparationDeadline;
    }
    fn setState(self: *Run, reference: music.MusicBankRefV1, state: music.MusicStateId) !void {
        if (self.state_request_running or self.stop_started) return error.StateRequestInProgress;
        self.state_request_running = true;
        defer {
            self.state_request_running = false;
            self.active_state_request = false;
        }
        const initial = (try self.session.status()).engine;
        if (initial.pending) return error.StateRequestInProgress;
        self.active_state_request = initial.state == .playing;
        var rejected: ?music.MusicRequestTicketV1 = null;
        for (0..max_state_submissions) |attempt| {
            const failures_before = self.failed_ticks;
            const active_baseline = if (rejected) |previous| try self.activeReplacementBaseline(reference, previous) else null;
            // Each iteration issues a NEW request only after consuming the
            // preceding request's real rejection. It cannot resurrect a ticket
            // whose preparation and desired state were cleared by the runtime.
            const ticket = try self.accept(music.MusicRequestTicketV1, self.session.submit(reference, .{ .set_state = .{ .state = state } }));
            if (rejected) |previous| if (ticket.request_id <= previous.request_id) return error.NewTicketRequired;
            if (self.testing) |testing| testing.state_submissions += 1;
            std.debug.print("public causal state request: request={d} submission={d} replaces_rejected={d}\n", .{ ticket.request_id, attempt + 1, if (rejected) |previous| previous.request_id else 0 });
            if (active_baseline) |baseline| {
                try self.prepareActiveReplacement(ticket, baseline);
            } else if (rejected != null) try self.prepareColdReplacement(ticket);
            const receipt = try self.awaitTicket(ticket);
            switch (receipt.event.terminal) {
                .executed => {
                    if (self.active_state_request) {
                        if (self.testing) |testing| testing.active_executed_ticket = ticket.request_id;
                    }
                    return;
                },
                .rejected => |failure| {
                    if (failure != .invalid_state or self.failed_ticks == failures_before) return error.RequestDidNotExecute;
                    if (self.active_state_request) {
                        if (self.testing) |testing| testing.active_rejected_ticket = ticket.request_id;
                    }
                    rejected = ticket;
                },
                else => return error.RequestDidNotExecute,
            }
        }
        return error.StateRequestLimit;
    }
};

/// Qualification seam: schedule one genuine Render operation at a real engine
/// stage. Available only to tests; it never supplies a result or changes state.
pub const Testing = struct {
    force_consumed_interleave: bool = false,
    force_visibility_drain: bool = false,
    consumed_forced: u32 = 0,
    consumed_first: u64 = 0,
    consumed_second: u64 = 0,
    consumed_call: u64 = 0,
    consumed_index: u64 = 0,
    consumed_generation: u64 = 0,
    consumed_barrier_failed: bool = false,
    cut: enum { none, cold_supply, active_supply, active_request_supply } = .none,
    forced: u32 = 0,
    failed_ticks: u32 = 0,
    rejected_tickets: u32 = 0,
    executed_tickets: u32 = 0,
    state_submissions: u32 = 0,
    cold_preparation_steps: u32 = 0,
    active_preparation_step_limit: usize = max_active_preparation_steps,
    active_preparation_attempts: u32 = 0,
    active_preparation_steps: u32 = 0,
    active_preparation_scheduled: u32 = 0,
    active_preparation_inflight_only_steps: u32 = 0,
    active_rejected_ticket: u64 = 0,
    active_replacement_ticket: u64 = 0,
    active_executed_ticket: u64 = 0,
    active_preparation_frame: u64 = 0,
    active_preparation_resume_frame: u64 = 0,
    playback_frames: u64 = 0,
    drain_steps: u32 = 0,
    drain_without_render: u32 = 0,
    drain_visibility_only: u32 = 0,
    drain_visibility_acknowledged: u32 = 0,
    visibility_forced: u32 = 0,
    visibility_captured_frontier: u64 = 0,
    visibility_published_head: u64 = 0,
    visibility_post_stop_read: u64 = 0,
    sources_retired: bool = false,
    render_joined: bool = false,
    worker_joined: bool = false,
};

pub const Arguments = struct {
    resource_profile: capture.Format.ResourceProfile = .baseline256,
    bank_path: []const u8,
    source_path: []const u8,
    parent_path: []const u8,
    destination: []const u8,
    initial_state: []const u8,
    next_state: ?[]const u8 = null,
    quanta: usize = 8,
    seed: u64 = 1,
    testing: ?*Testing = null,
};
pub fn record(allocator: std.mem.Allocator, io: std.Io, compiled: []const u8, source: std.Io.File, parent: std.Io.Dir, arguments: Arguments) anyerror!void {
    if (!@import("builtin").is_test and arguments.testing != null) return error.TestingUnsupported;
    const limits = try capture.Format.Limits.forResourceProfile(arguments.resource_profile);
    var runtime = try Runtime.create(allocator, io, compiled, source, arguments.seed);
    const storage = try allocator.create(capture.Storage);
    storage.* = .{};
    var session = capture.Session.init(runtime.owner, storage) catch |err| {
        runtime.destroy() catch |cleanup_error| fatalCleanup(io, cleanup_error);
        allocator.destroy(storage);
        return @as(anyerror!void, err);
    };
    var worker_clock: DriverClock = .{};
    var render_clock: DriverClock = .{};
    var writer: exporter.Session = .{};
    var run: Run = .{ .session = &session, .worker_clock = &worker_clock, .render_clock = &render_clock, .testing = arguments.testing };
    var released = false;
    errdefer |original_error| if (!released) {
        // Failure-only diagnostics preserve the original cause before cleanup.
        std.debug.print("causal example record original error={s}\n", .{@errorName(original_error)});
        cleanupRecording(&runtime, storage, &run, &writer) catch |cleanup_error| fatalCleanup(io, cleanup_error);
    };
    try session.startWorker(&worker_clock, DriverClock.worker);
    const load = try runtime.beginLoad(compiled);
    var loaded = false;
    for (0..1024) |_| {
        worker_clock.wait(worker_clock.request());
        if (try runtime.pollLoad(load)) {
            loaded = true;
            break;
        }
    }
    if (!loaded) return error.LoadDeadline;
    // Derive a bounded wait allowance from actual authored segment lengths,
    // plus two seconds of preparation/service headroom, then cap the whole run.
    // This does not move an exit cue or declare that a pending request executed.
    var longest_segment: u64 = 0;
    for (runtime.provider.backing.loaded.tables.segments) |segment| longest_segment = @max(longest_segment, segment.frames);
    const wait_frames = @min(max_host_frames, std.math.add(u64, longest_segment, 2 * 48_000) catch max_host_frames);
    run.ticket_wait_steps = @intCast((wait_frames + render_frames - 1) / render_frames);
    var begun = false;
    for (0..100_000) |_| {
        switch (session.begin(limits, 1)) {
            .not_started => |err| {
                if (err != error.DrainRequired) return @as(anyerror!void, err);
                std.Thread.yield() catch {};
            },
            .started => |actual| {
                try actual.engine_result;
                run.recording_failed = actual.recording_failure != .none;
                begun = true;
                break;
            },
        }
    }
    if (!begun) return error.BeginDeadline;
    try writer.start(io, parent, storage, .{});
    writer.waitReady() catch |err| {
        std.debug.print("public causal writer startup failed: {s}; exact writer result retained until join\n", .{@errorName(err)});
        run.recording_failed = true;
    };
    try session.startRender(&render_clock, DriverClock.render);
    if (@import("builtin").is_test) if (arguments.testing != null) {
        runtime.owner.test_tick_hook = .{ .context = &run, .call = Run.testTick };
        if (arguments.testing.?.force_consumed_interleave) runtime.control.streaming_service.?.test_consumed_hook = .{ .context = &run, .call = Run.testConsume };
    };
    try run.setState(runtime.bank_ref.?, try music.MusicStateId.fromName(arguments.initial_state));
    // Demonstrate the public negative boundary without stopping healthy audio.
    switch (session.trySealQuiescent()) {
        .not_started => |err| if (err != error.DrainRequired) return @as(anyerror!void, err),
        .started => return error.ActivePlaybackUnexpectedlySealed,
    }
    try run.playQuanta(arguments.quanta);
    if (arguments.next_state) |state| {
        try run.setState(runtime.bank_ref.?, try music.MusicStateId.fromName(state));
        try run.playQuanta(arguments.quanta);
    }
    // This is the ordinary explicit engine request, never an exporter side effect.
    const stopped = try run.stop(runtime.bank_ref.?);
    try run.awaitExecuted(stopped);
    var drained = false;
    for (0..1024 * render_calls_per_quantum) |_| {
        try run.drainStep();
        const status = try session.drainStatus();
        if (status.engine_drained and status.receipts_drained) {
            drained = true;
            break;
        }
    }
    if (!drained) return error.PlaybackDrainDeadline;
    try run.accept(void, session.retireDrainedSources());
    var retired = false;
    for (0..1024 * render_calls_per_quantum) |_| {
        try run.drainStep();
        if ((try session.drainStatus()).sources_retired) {
            retired = true;
            break;
        }
    }
    if (!retired) return error.SourceRetirementDeadline;
    if (arguments.testing) |testing| testing.sources_retired = (try session.drainStatus()).sources_retired;
    run.detachTesting();
    try session.requestProducerStop();
    try session.joinProducers();
    if (arguments.testing) |testing| {
        testing.render_joined = session.render_driver.joined;
        testing.worker_joined = session.worker_driver.joined;
    }
    // Final collection after actual joins remains a recorded Control operation.
    _ = try run.accept(usize, session.controlTick(audio.runtime.max_control_drain));
    while (try run.accept(?music.MusicRuntimeReceiptV1, session.pollReceipt()) != null) {}
    while (try run.accept(?music.PhaseReceipt, session.pollPhaseReceipt()) != null) {}
    run.service();
    run.accept(void, session.trySealQuiescent()) catch {
        run.recording_failed = true;
    };
    const result = try writer.finishAndPublish(arguments.destination);
    reportWriterResult(result);
    try session.releaseOwner();
    try storage.pool.retire();
    try runtime.destroy();
    allocator.destroy(storage);
    released = true;
    if (run.recording_failed or result.failure != null or !result.published or result.cleanup_error != null) return error.RecordingIncomplete;
}

// Failure keeps every borrowed object pinned while real cleanup runs. Only a
// not_started stop admission can be retried; an executed request never is.
fn cleanupRecording(runtime: *Runtime, storage: *capture.Storage, run: *Run, writer: *exporter.Session) !void {
    const session = run.session;
    run.detachTesting();
    if (writer.address != 0) _ = try writer.cancel();
    if (session.phase == .initialized) {
        var shut = false;
        for (0..max_host_steps) |_| {
            if (runtime.pending_load) |ticket| _ = runtime.pollLoad(ticket) catch false;
            if (try session.shutdownUnstarted()) {
                shut = true;
                break;
            }
            run.worker_clock.wait(run.worker_clock.request());
        }
        if (!shut) return error.UnstartedCleanupDeadline;
        try session.joinProducers();
        try session.releaseUnstartedOwner();
    } else if (session.phase == .active) {
        try session.cancel();
        if (!session.render_driver.started) try session.startRender(run.render_clock, DriverClock.render);
        var drained = false;
        for (0..max_host_steps) |_| {
            const status = try session.drainStatus();
            if (status.engine_drained and status.receipts_drained) {
                drained = true;
                break;
            }
            if (!session.sources_retiring and !run.stop_started) {
                if (run.stop_submissions == max_stop_submissions) return error.CleanupStopRequestLimit;
                switch (session.submit(runtime.bank_ref.?, .{ .stop = .emergency_ramp })) {
                    .not_started => {},
                    .started => |actual| {
                        run.stop_started = true;
                        run.stop_submissions += 1;
                        if (actual.engine_result) |ticket| {
                            run.stop_ticket = ticket;
                            std.debug.print("public causal cleanup stop request: request={d} submission={d}\n", .{ ticket.request_id, run.stop_submissions });
                        } else |err| {
                            std.debug.print("public causal cleanup stop submission failed: {s}\n", .{@errorName(err)});
                        }
                        // A distinct cleanup operation after a distinct submit,
                        // not re-execution of the tick that caused cleanup.
                        run.tick("after explicit cleanup stop submission") catch {};
                        run.collectReceipts() catch {};
                    },
                }
            }
            // These are NEW cleanup operations, never a retry of a call that
            // ran. Engine errors remain errors but do not abandon borrowed data.
            run.steps = 0;
            run.step() catch {};
        }
        if (!drained) return error.CleanupDrainDeadline;
        if (!session.sources_retiring) try run.accept(void, session.retireDrainedSources());
        var retired = false;
        for (0..max_host_steps) |_| {
            if ((try session.drainStatus()).sources_retired) {
                retired = true;
                break;
            }
            run.steps = 0;
            run.step() catch {};
        }
        if (!retired) return error.CleanupRetirementDeadline;
        try session.joinProducers();
        _ = try run.accept(usize, session.controlTick(audio.runtime.max_control_drain));
        while (try run.accept(?music.MusicRuntimeReceiptV1, session.pollReceipt()) != null) {}
        while (try run.accept(?music.PhaseReceipt, session.pollPhaseReceipt()) != null) {}
        run.service();
        run.accept(void, session.trySealQuiescent()) catch |err| {
            if (err != error.IncompleteTrace) return @as(anyerror!void, err);
        };
    }
    if (session.phase == .sealed) {
        if (writer.address != 0 and !writer.joined.load(.acquire)) reportWriterResult(try writer.finishAndPublish("never-publish-failed-capture"));
        // If exporter start itself was rejected, the joined host is the only
        // possible consumer. Drain failed diagnostic bytes with no IO claim.
        if (!storage.export_claimed.load(.acquire)) {
            while (try storage.pool.tryLease()) |lease| try storage.pool.release(lease);
            try storage.pool.markWriterJoined();
        }
        try session.releaseOwner();
        try storage.pool.retire();
    }
    try runtime.destroy();
    runtime.allocator.destroy(storage);
}
fn reportWriterResult(result: exporter.Result) void {
    // The exporter returns this immutable copy only after its real thread join.
    if (result.failure != null or result.write_error != null or result.cleanup_error != null) {
        std.debug.print("public causal joined writer: failure={s} write_error={s} cleanup_error={s} confirmed_bytes={d} published={}\n", .{
            if (result.failure) |err| @errorName(err) else "none",
            if (result.write_error) |err| @errorName(err) else "none",
            if (result.cleanup_error) |err| @errorName(err) else "none",
            result.confirmed_file_bytes,
            result.published,
        });
    }
}
fn fatalCleanup(io: std.Io, failure: anyerror) noreturn {
    var stderr = std.Io.File.stderr().writerStreaming(io, &.{});
    stderr.interface.print("Cleanup could not establish safe disposal: {s}. No successful completion is claimed.\n", .{@errorName(failure)}) catch {};
    stderr.interface.flush() catch {};
    // An exceptional failed drain must not unwind live borrowed stack contexts.
    // Terminating this standalone process is safer than freeing pinned storage.
    std.process.exit(1);
}

const ImmutableFile = struct {
    io: std.Io,
    file: std.Io.File,
    length: u64,
    fn create(io: std.Io, parent: std.Io.Dir, original: std.Io.File) !ImmutableFile {
        const before = try original.stat(io);
        if (before.kind != .file or before.size == 0 or before.size > capture.Format.max_file_bytes) return error.InvalidBundleSize;
        var entropy: [16]u8 = undefined;
        io.random(&entropy);
        var name_buffer: [80]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, ".causal-replay-{s}", .{std.fmt.bytesToHex(entropy, .lower)});
        try parent.createDir(io, name, .fromMode(0o700));
        // As with fresh_directory, no parent-relative mutable name is treated
        // as an ownership/deletion token. The empty private container remains.
        const directory = try parent.openDir(io, name, .{ .follow_symlinks = false });
        defer directory.close(io);
        if ((try directory.stat(io)).permissions.toMode() & 0o777 != 0o700) return error.AccessDenied;
        const writer = try directory.createFile(io, "copy", .{ .exclusive = true, .permissions = .fromMode(0o600) });
        var writer_open = true;
        defer if (writer_open) writer.close(io);
        var linked = true;
        defer if (linked) directory.deleteFile(io, "copy") catch {};
        var buffer: [4096]u8 = undefined;
        var offset: u64 = 0;
        var work: u64 = 0;
        const work_limit = before.size / buffer.len * 2 + 2048;
        while (offset < before.size) {
            if (work == work_limit) return error.CopyWorkLimit;
            work += 1;
            const count: usize = @intCast(@min(before.size - offset, buffer.len));
            const actual = try original.readPositional(io, &.{buffer[0..count]}, offset);
            if (actual == 0 or actual > count) return error.UnexpectedEof;
            var cursor: usize = 0;
            while (cursor < actual) {
                if (work == work_limit) return error.CopyWorkLimit;
                work += 1;
                const written = try writer.writePositional(io, &.{buffer[cursor..actual]}, offset + cursor);
                if (written == 0 or written > actual - cursor) return error.UnconfirmedWrite;
                cursor += written;
            }
            offset += actual;
        }
        const after = try original.stat(io);
        if (after.size != before.size or after.inode != before.inode or !std.meta.eql(after.mtime, before.mtime) or !std.meta.eql(after.ctime, before.ctime)) return error.BundleChanged;
        try writer.setPermissions(io, .fromMode(0o400));
        const reader = try directory.openFile(io, "copy", .{ .mode = .read_only, .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false });
        errdefer reader.close(io);
        const writable_info = try writer.stat(io);
        const readonly_info = try reader.stat(io);
        if (readonly_info.inode != writable_info.inode or readonly_info.size != before.size or readonly_info.nlink != 1) return error.PrivateFileChanged;
        try directory.deleteFile(io, "copy");
        linked = false;
        if ((try reader.stat(io)).nlink != 0) return error.PrivateFileChanged;
        writer.close(io);
        writer_open = false;
        return .{ .io = io, .file = reader, .length = before.size };
    }
    fn read(raw: *anyopaque, offset: u64, bytes: []u8) anyerror!void {
        const self: *ImmutableFile = @ptrCast(@alignCast(raw));
        if (offset > self.length or bytes.len > self.length - offset or bytes.len > 64 * 1024) return error.SourceOutOfBounds;
        var cursor: usize = 0;
        var calls: usize = 0;
        while (cursor < bytes.len) {
            if (calls == 1024) return error.ReadWorkLimit;
            calls += 1;
            const actual = try self.file.readPositional(self.io, &.{bytes[cursor..]}, offset + cursor);
            if (actual == 0 or actual > bytes.len - cursor) return error.UnexpectedEof;
            cursor += actual;
        }
    }
};

pub fn recompute(allocator: std.mem.Allocator, io: std.Io, compiled: []const u8, source: std.Io.File, parent: std.Io.Dir, arguments: Arguments) anyerror!void {
    const limits = try capture.Format.Limits.forResourceProfile(arguments.resource_profile);
    if (@import("builtin").is_test) std.debug.print("causal replay example stage=enter\n", .{});
    const directory = try parent.openDir(io, arguments.destination, .{ .follow_symlinks = false });
    defer directory.close(io);
    const recording_file = try directory.openFile(io, exporter.file_name, .{ .mode = .read_only, .follow_symlinks = false });
    defer recording_file.close(io);
    var immutable = try ImmutableFile.create(io, parent, recording_file);
    if (@import("builtin").is_test) std.debug.print("causal replay example stage=immutable_ready bytes={d}\n", .{immutable.length});
    defer immutable.file.close(io);
    const proof_file = try directory.openFile(io, exporter.pcm_file_name, .{ .mode = .read_only, .follow_symlinks = false });
    defer proof_file.close(io);
    var proof_bytes: [capture.Format.pcm_proof_bytes]u8 = undefined;
    if ((try proof_file.stat(io)).size != proof_bytes.len) return error.InvalidProofSize;
    if (try proof_file.readPositionalAll(io, &proof_bytes, 0) != proof_bytes.len) return error.UnexpectedEof;
    const proof = try capture.Format.decodePcmProof(&proof_bytes);
    var runtime = try Runtime.create(allocator, io, compiled, source, arguments.seed);
    const storage = try allocator.create(replay.Storage);
    storage.* = .{};
    var session: replay.Session = .{};
    var released = false;
    errdefer |original_error| if (!released) {
        // Failure-only diagnostics preserve the original cause before cleanup.
        std.debug.print("causal example recompute original error={s}\n", .{@errorName(original_error)});
        cleanupReplay(&runtime, storage, &session) catch |cleanup_error| fatalCleanup(io, cleanup_error);
    };
    try session.init(runtime.owner, storage);
    const load = try runtime.beginLoad(compiled);
    var loaded = false;
    for (0..1024) |_| {
        _ = try session.workerOneForLoad();
        if (try runtime.pollLoad(load)) {
            loaded = true;
            break;
        }
    }
    if (!loaded) return error.LoadDeadline;
    if (@import("builtin").is_test) std.debug.print("causal replay example stage=loaded\n", .{});
    const result = try session.recompute(.{ .context = &immutable, .length = immutable.length, .read_at = ImmutableFile.read }, proof, .{ .limits = limits });
    if (!result.joined or !result.fresh_owner) return error.ReplayNotFinalized;
    try runtime.destroy();
    allocator.destroy(storage);
    released = true;
}

fn cleanupReplay(runtime: *Runtime, storage: *replay.Storage, session: *replay.Session) !void {
    if (session.state != .unused) {
        // Poll/ack an outstanding ordinary load before replay's pre-begin
        // shutdown can complete. Its original Worker remains the sole provider.
        if (runtime.pending_load) |ticket| _ = runtime.pollLoad(ticket) catch false;
        var cleaned = false;
        for (0..1024) |_| {
            session.abortAndJoin() catch |err| {
                if (runtime.pending_load) |ticket| _ = runtime.pollLoad(ticket) catch false;
                if (err == error.DrainPending) {
                    // No retry may replenish the Session's consumed allowance.
                    // Existing fatal cleanup retains the no-free-on-live rule.
                    if (session.cleanupBudgetExhausted()) return error.DrainPending;
                    std.Thread.yield() catch {};
                    continue;
                }
                return err;
            };
            cleaned = true;
            break;
        }
        if (!cleaned) return error.ReplayCleanupDeadline;
    }
    try runtime.destroy();
    runtime.allocator.destroy(storage);
}

const usage = "Usage: sme-public-causal-recording --offline --profile stream_causal_quiescent_v1 --bank <compiled.smebank> --source-bank <identical-file-backed.smebank> --output-parent <existing-directory> --name <fresh-bundle-name> --initial-state <state> [--next-state <state>] [--quanta 1..64] [--seed <u64>] [--replay-existing] [--resource-profile baseline256|partitioned544]\nThe partitioned544 resource profile requires the separately built opt-in executable; baseline256 remains the default.\nReplay-existing reads the named published bundle and proof without recording or replacing any file.\nEach playback quantum is 256 frames, issued as four 64-frame Render calls. Sources are real streamed encoded regions in source-bank, authenticated against bank. The original and fresh replay owners use independent provider instances.\nThe host explicitly stops playback, drains and retires sources, joins Render/Worker and writer, then publishes without replacement and recomputes on a fresh owner. Native callbacks, pause/fill/snapshot and record-off during playback are unsupported.\n";
fn runMain(init: std.process.Init) !void {
    var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer iterator.deinit();
    _ = iterator.skip();
    var bank_path: ?[]const u8 = null;
    var source_path: ?[]const u8 = null;
    var parent_path: ?[]const u8 = null;
    var destination: ?[]const u8 = null;
    var initial_state: ?[]const u8 = null;
    var next_state: ?[]const u8 = null;
    var quanta: usize = 8;
    var seed: u64 = 1;
    var offline = false;
    var profile = false;
    var replay_existing = false;
    var resource_profile: capture.Format.ResourceProfile = .baseline256;
    var resource_selected = false;
    while (iterator.next()) |argument| {
        if (std.mem.eql(u8, argument, "--help")) {
            var stderr = std.Io.File.stderr().writerStreaming(init.io, &.{});
            try stderr.interface.writeAll(usage);
            try stderr.interface.flush();
            return;
        } else if (std.mem.eql(u8, argument, "--replay-existing") and !replay_existing) {
            replay_existing = true;
        } else if (std.mem.eql(u8, argument, "--offline") and !offline) {
            offline = true;
        } else if (std.mem.eql(u8, argument, "--profile") and !profile) {
            const value = iterator.next() orelse return error.InvalidArguments;
            if (!std.mem.eql(u8, value, "stream_causal_quiescent_v1")) return error.UnsupportedProfile;
            profile = true;
        } else if (std.mem.eql(u8, argument, "--resource-profile") and !resource_selected) {
            const value = iterator.next() orelse return error.InvalidArguments;
            resource_profile = if (std.mem.eql(u8, value, "partitioned544")) .partitioned544 else if (std.mem.eql(u8, value, "baseline256")) .baseline256 else return error.UnsupportedProfile;
            _ = try capture.Format.Limits.forResourceProfile(resource_profile);
            resource_selected = true;
        } else if (std.mem.eql(u8, argument, "--bank") and bank_path == null) {
            bank_path = iterator.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, argument, "--source-bank") and source_path == null) {
            source_path = iterator.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, argument, "--output-parent") and parent_path == null) {
            parent_path = iterator.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, argument, "--name") and destination == null) {
            destination = iterator.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, argument, "--initial-state") and initial_state == null) {
            initial_state = iterator.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, argument, "--next-state") and next_state == null) {
            next_state = iterator.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, argument, "--quanta")) {
            quanta = try std.fmt.parseInt(usize, iterator.next() orelse return error.InvalidArguments, 10);
            if (quanta == 0 or quanta > 64) return error.InvalidArguments;
        } else if (std.mem.eql(u8, argument, "--seed")) {
            seed = try std.fmt.parseInt(u64, iterator.next() orelse return error.InvalidArguments, 10);
        } else return error.InvalidArguments;
    }
    if (!offline or !profile) return error.ExplicitProfileRequired;
    const arguments: Arguments = .{ .resource_profile = resource_profile, .bank_path = bank_path orelse return error.InvalidArguments, .source_path = source_path orelse return error.InvalidArguments, .parent_path = parent_path orelse return error.InvalidArguments, .destination = destination orelse return error.InvalidArguments, .initial_state = initial_state orelse return error.InvalidArguments, .next_state = next_state, .quanta = quanta, .seed = seed };
    const compiled = try std.Io.Dir.cwd().readFileAlloc(init.io, arguments.bank_path, init.gpa, .limited(32 * 1024 * 1024));
    defer init.gpa.free(compiled);
    const source = try std.Io.Dir.cwd().openFile(init.io, arguments.source_path, .{ .mode = .read_only, .follow_symlinks = false });
    defer source.close(init.io);
    const parent = try std.Io.Dir.cwd().openDir(init.io, arguments.parent_path, .{ .follow_symlinks = false });
    defer parent.close(init.io);
    if (!replay_existing) try record(init.gpa, init.io, compiled, source, parent, arguments);
    try recompute(init.gpa, init.io, compiled, source, parent, arguments);
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &.{});
    if (replay_existing) {
        try stdout.interface.writeAll("Replayed the existing published bundle on an independent owner with exact PCM match.\n");
    } else try stdout.interface.writeAll("Recorded, explicitly stopped and drained, joined all producers and writer, published fresh bundle, and replayed on an independent owner with exact PCM match.\n");
    try stdout.interface.flush();
}
pub fn main(init: std.process.Init) void {
    runMain(init) catch |err| {
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &.{});
        stderr.interface.print("Causal recording/replay failed: {s}\n", .{@errorName(err)}) catch {};
        stderr.interface.flush() catch {};
        std.process.exit(1);
    };
}
