//! Bounded streaming acceptance observations of real public rolling playback.
//! The public owner, Worker, finite rings and Render gates make every decision.
//! Separately labelled Service tests isolate guards unreachable in valid normal
//! rolling flow. This is metadata evidence, never complete concurrent replay.
const std = @import("std");
const f = @import("sme-runtime-resident-fills-fixture");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const opus = @import("sme-opus");
const trace = @import("sme-trace");
const indexer = @import("sme-stream-index");
const music = f.music;
const rt = f.audio.runtime;
const streaming = rt.streaming;
const witness = rt.stream_acceptance_witness;
const observation = streaming.stream.observation;
const t = std.testing;
const a = t.allocator;
const quantum: u32 = 32;
const long_span: u64 = 28_800;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");

fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    if (std.mem.indexOf(u8, text.*, old) == null) return error.MissingAuthoredText;
    const changed = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = changed;
}
const Sources = struct {
    fn read(_: *anyopaque, allocator: std.mem.Allocator, source: compiler.SoundSource, limit: usize) media.Error![]u8 {
        if (!std.mem.eql(u8, source.path, "mono.wav")) return error.SourceReadFailed;
        const input = @import("sme-planner-compiler-fixture").meter_wav;
        if (input.len > limit) return error.ResourceLimitExceeded;
        return allocator.dupe(u8, input);
    }
};
fn build() ![]u8 {
    var text = try f.sourceText(a, .{ .fills = 1 });
    defer a.free(text);
    try replace(&text, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
    try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
    try replace(&text, "storage=\"streaming\"\nlayers={first=16,count=1}", "storage=\"resident\"\nlayers={first=16,count=1}");
    try replace(&text, "tick=480", "tick=5760");
    try replace(&text, "\nend_tick=5760\n", "\nend_tick=38400\n");
    try replace(&text, "layers={first=", "loop_end=28800\nlayers={first=");
    var sources: Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&registry);
    try @import("sme-selection-compiler").install(&registry);
    try @import("sme-transition-compiler").install(&registry);
    try @import("sme-bus-compiler").install(&registry);
    var result = try registry.buildSource(a, text);
    errdefer result.deinit();
    var loaded = try bank.MusicBank.load(a, result.bytes);
    defer loaded.deinit();
    try t.expectEqual(bank.schema.Storage.streaming, loaded.tables.sounds[0].storage);
    try t.expectEqual(bank.schema.CodecKind.ogg_opus, loaded.tables.codecs[loaded.tables.sounds[0].codec].kind);
    try t.expectEqual(@as(u64, 192000), loaded.tables.sounds[0].frames);
    for (loaded.tables.segments[0..4]) |segment| try t.expectEqual(@as(u32, 4), segment.layers.count);
    a.free(result.report.storage_decisions);
    return result.bytes;
}

const PersistentWorker = struct {
    const State = enum(u8) { idle, requested, running, done, stopping };
    owner: *music.MusicRuntime,
    thread: std.Thread = undefined,
    state: std.atomic.Value(State) = .init(.idle),
    result: bool = false,
    failure: ?anyerror = null,
    fn create(owner: *music.MusicRuntime) !*PersistentWorker {
        const self = try a.create(PersistentWorker);
        errdefer a.destroy(self);
        self.* = .{ .owner = owner };
        // Platform-default Worker stack; this does not claim 128 KiB qualification.
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    fn run(self: *PersistentWorker) void {
        while (true) switch (self.state.load(.acquire)) {
            .stopping => return,
            .requested => {
                self.state.store(.running, .release);
                self.result = self.owner.workerOneV1() catch |err| failure: {
                    self.failure = err;
                    break :failure false;
                };
                self.state.store(.done, .release);
            },
            else => std.atomic.spinLoopHint(),
        };
    }
    fn begin(self: *PersistentWorker) void {
        std.debug.assert(self.state.load(.acquire) == .idle);
        self.failure = null;
        self.state.store(.requested, .release);
    }
    fn finish(self: *PersistentWorker) !bool {
        while (self.state.load(.acquire) != .done) std.atomic.spinLoopHint();
        const result = self.result;
        const failure = self.failure;
        self.state.store(.idle, .release);
        if (failure) |err| return err;
        return result;
    }
    fn one(self: *PersistentWorker) !bool {
        self.begin();
        return self.finish();
    }
    fn destroy(self: *PersistentWorker) void {
        std.debug.assert(self.state.load(.acquire) == .idle);
        self.state.store(.stopping, .release);
        self.thread.join();
        a.destroy(self);
    }
};

const Plan = struct { id: u64, hash: [32]u8, start: u64, commands: u16 };
const Cleanup = struct { sample_leases: u64, live_instances: u64, voices: usize, opens: usize, closes: usize };
const Result = struct {
    pcm_hash: [32]u8 = @splat(0),
    pcm_frames: u64 = 0,
    plans: std.ArrayList(Plan) = .empty,
    receipts: std.ArrayList(music.MusicRuntimeReceiptV1) = .empty,
    phases: std.ArrayList(music.PhaseReceipt) = .empty,
    accepted: u64 = 0,
    stale: u64 = 0,
    control_failures: usize = 0,
    cleanup: Cleanup = undefined,
    fn deinit(self: *Result) void {
        self.plans.deinit(a);
        self.receipts.deinit(a);
        self.phases.deinit(a);
    }
};
const Files = struct {
    run: *f.Run,
    worker: *PersistentWorker,
    temporary: std.testing.TmpDir,
    bytes: []const u8,
    bank_hash: [32]u8,
    sound_id: u64,
    hash: [32]u8,
    length: u64,
    file: ?std.Io.File = null,
    opens: usize = 0,
    reads: usize = 0,
    closes: usize = 0,
    wrong_owner: bool = false,
    result: Result = .{},
    pcm: std.crypto.hash.sha2.Sha256 = .init(.{}),
    bridge: ?*witness.Bridge = null,
    session: ?witness.Session = null,
    evidence: Evidence = .{},
    lag: bool = false,

    fn create(bytes: []const u8) !*Files {
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        const sound = loaded.tables.sounds[0];
        const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated, .quantum_frames = quantum, .streamed_fill_mode = .rolling_high_watermark });
        errdefer run.finish() catch unreachable;
        const worker = try PersistentWorker.create(run.owner);
        errdefer worker.destroy();
        const self = try a.create(Files);
        self.* = .{ .run = run, .worker = worker, .temporary = std.testing.tmpDir(.{}), .bytes = bytes, .bank_hash = loaded.content_hash, .sound_id = sound.key.id, .hash = sound.audio_hash, .length = sound.blob_length };
        errdefer {
            self.temporary.cleanup();
            a.destroy(self);
        }
        try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = "music.opus", .data = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)] });
        const ticket = try run.owner.loadBankWithSources(bytes, .{ .context = self, .open = open, .read_at = read, .close = close });
        try t.expect(try worker.one());
        const status = try run.owner.pollLoad(ticket);
        try t.expect(status == .ready);
        run.bank = status.ready.bank;
        try run.owner.acknowledgeLoad(ticket);
        return self;
    }
    fn workerOnly(self: *Files) music.MusicSourceProviderV1.Error!void {
        // Worker is allowed to run concurrently with the serialized Control
        // producer. It is never called by Render, which has no Worker guard.
        if (!self.run.owner.worker_guard.load(.acquire)) {
            self.wrong_owner = true;
            return error.SourceReadFailed;
        }
    }
    fn open(raw: *anyopaque, request: music.MusicSourceProviderV1.Request) music.MusicSourceProviderV1.Error!music.MusicSourceProviderV1.Opened {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (self.file != null or request.sound_id != self.sound_id or request.asset_generation != 1402 or request.encoded_bytes != self.length or !std.mem.eql(u8, &request.bank_hash, &self.bank_hash) or !std.mem.eql(u8, &request.encoded_hash, &self.hash)) return error.InvalidSource;
        self.file = self.temporary.dir.openFile(std.testing.io, "music.opus", .{}) catch return error.SourceUnavailable;
        self.opens += 1;
        return .{ .token = 1, .encoded_bytes = self.length };
    }
    fn read(raw: *anyopaque, token: u64, offset: u64, output: []u8) music.MusicSourceProviderV1.Error!void {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token != 1 or offset > self.length or output.len > self.length - offset) return error.InvalidSource;
        const file = self.file orelse return error.InvalidSource;
        self.reads += 1;
        const count = file.readPositionalAll(std.testing.io, output, offset) catch return error.SourceReadFailed;
        if (count != output.len) return error.SourceReadFailed;
    }
    fn close(raw: *anyopaque, token: u64) music.MusicSourceProviderV1.Error!void {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token != 1) return error.InvalidSource;
        const file = self.file orelse return error.InvalidSource;
        file.close(std.testing.io);
        self.file = null;
        self.closes += 1;
    }
    fn attach(self: *Files, bridge: *witness.Bridge) !void {
        self.session = try self.run.control.attachStreamAcceptanceWitness(bridge, 2601);
        self.bridge = bridge;
    }
    fn drain(self: *Files) !void {
        if (self.bridge) |bridge| while (try bridge.pop(self.session.?)) |event| try self.evidence.inspect(event);
    }
    fn detach(self: *Files) !witness.Terminal {
        const bridge = self.bridge.?;
        const session = self.session.?;
        try self.run.control.closeStreamAcceptanceWitness(session);
        try self.drain();
        const terminal_value = (try bridge.terminal(session)).?;
        try self.run.control.detachStreamAcceptanceWitness(session);
        self.bridge = null;
        self.session = null;
        return terminal_value;
    }
    fn collect(self: *Files) !void {
        const run = self.run;
        if (run.owner.pending) |pending| {
            const block = &run.control.scheduled.slots[pending.block.index].block;
            if (self.result.plans.items.len == 0 or self.result.plans.items[self.result.plans.items.len - 1].id != block.id)
                try self.result.plans.append(a, .{ .id = block.id, .hash = block.content_hash, .start = block.start_frame, .commands = block.count });
        }
        while (try run.owner.pollReceiptV1()) |receipt| try self.result.receipts.append(a, receipt);
        while (try run.owner.pollPhaseReceiptV1()) |phase| try self.result.phases.append(a, phase);
    }
    fn pump(self: *Files) !void {
        try self.run.pump();
        try self.collect();
        if (!self.lag) try self.drain();
    }
    fn workerDrain(self: *Files) !void {
        for (0..streaming.release_profile.job_capacity + 1) |_| if (!try self.worker.one()) return;
        return error.WorkerQueueDidNotDrain;
    }
    fn rememberPcm(self: *Files, pcm: []const f32) void {
        self.pcm.update(std.mem.sliceAsBytes(pcm));
        self.result.pcm_frames += pcm.len / 2;
    }
    fn render(self: *Files, frames: u32) !void {
        const reads = self.reads;
        const pcm = try self.run.render(frames);
        defer a.free(pcm);
        self.rememberPcm(pcm);
        try t.expectEqual(reads, self.reads);
    }
    fn step(self: *Files, frames: u32) !void {
        try self.workerDrain();
        try self.pump();
        try self.render(frames);
        try self.pump();
    }
    fn renderTo(self: *Files, end: u64) !void {
        if (end < self.run.renderer.renderFrame() or (end - self.run.renderer.renderFrame()) % quantum != 0) return error.InvalidFixtureFrame;
        while (self.run.renderer.renderFrame() < end) try self.step(@intCast(@min(@as(u64, 256), end - self.run.renderer.renderFrame())));
    }
    fn terminal(self: *Files, ticket: Ticket) !Terminal {
        var accepted: usize = 0;
        var result: ?Terminal = null;
        for (self.result.receipts.items) |receipt| {
            if (!std.meta.eql(ticket, receipt.ticket)) continue;
            if (receipt.event == .accepted) accepted += 1 else {
                try t.expect(result == null);
                result = receipt.event.terminal;
            }
        }
        try t.expectEqual(@as(usize, 1), accepted);
        return result orelse error.MissingPublicTerminal;
    }
    fn finish(self: *Files) !Result {
        const run = self.run;
        if (run.owner.owned_streaming) |service| service.test_acceptance_hook = null;
        self.result.accepted = if (run.owner.owned_streaming) |service| service.accepted_count else 0;
        self.result.stale = if (run.owner.owned_streaming) |service| service.stale_completions else 0;
        try run.owner.shutdown();
        for (0..streaming.release_profile.max_streams + 8) |_| {
            try self.pump();
            try self.workerDrain();
            try self.render(256);
            try self.pump();
            const voices = run.renderer.activeVoiceCount();
            const report = run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            self.worker.destroy();
            self.result.cleanup = .{ .sample_leases = report.sample_leases, .live_instances = report.live_instances, .voices = voices, .opens = self.opens, .closes = self.closes };
            try t.expectEqual(@as(u64, 0), report.sample_leases);
            try t.expectEqual(@as(u64, 0), report.live_instances);
            try t.expectEqual(@as(usize, 0), voices);
            try t.expectEqual(self.opens, self.closes);
            try t.expect(self.file == null and !self.wrong_owner);
            if (self.bridge != null) _ = try self.detach();
            self.pcm.final(&self.result.pcm_hash);
            const result = self.result;
            a.destroy(run.renderer);
            a.destroy(run.control);
            a.destroy(run);
            self.temporary.cleanup();
            a.destroy(self);
            return result;
        }
        return error.DrainPending;
    }
};

const Evidence = struct {
    events: u64 = 0,
    last_sequence: u64 = 0,
    last_tick: u64 = 0,
    ordinal: u64 = 0,
    empty: usize = 0,
    visible: usize = 0,
    no_completion: usize = 0,
    accepted: usize = 0,
    cancelled: usize = 0,
    availability_unavailable: usize = 0,
    last_unavailable: ?observation.Availability = null,
    failed_ticks: usize = 0,
    target_slot: ?usize = null,
    target_job: u64 = 0,
    target_missed: usize = 0,
    target_accepted: usize = 0,
    gaps: usize = 0,
    fn inspect(self: *Evidence, event: witness.Event) !void {
        self.events += 1;
        try t.expect(event.sequence > self.last_sequence);
        if (event.sequence != self.last_sequence + 1) self.gaps += 1;
        self.last_sequence = event.sequence;
        if (event.kind == .tick_open) {
            try t.expect(event.tick_serial > self.last_tick);
            self.last_tick = event.tick_serial;
            self.ordinal = 0;
        }
        if (event.kind == .tick_close and event.outcome == .failed) {
            self.failed_ticks += 1;
            try t.expectEqual(@as(u32, @intFromError(error.InvalidState)), event.error_code);
            try t.expectEqual(.publish, event.exit_phase);
        }
        if (event.kind == .visibility_poll or event.kind == .acceptance) {
            try t.expectEqual(self.last_tick, event.tick_serial);
            try t.expect(event.attempt_ordinal > self.ordinal);
            self.ordinal = event.attempt_ordinal;
        }
        if (event.visibility) |value| {
            if (value.admission) |admission| {
                self.visible += 1;
                try t.expect(value.read > value.tail and value.acknowledged);
                try t.expectEqual(value.descriptor.?.batch_id, admission.batch_id);
                try t.expectEqual(.stream_visibility, admission.kind);
            } else {
                self.empty += 1;
                try t.expectEqual(value.read, value.tail);
                try t.expect(!value.acknowledged and value.descriptor == null);
            }
        }
        if (event.acceptance) |value| {
            try t.expect(value.representation_complete);
            try t.expectEqual(@as(usize, streaming.release_profile.job_capacity), value.job_slots);
            try t.expectEqual(value.job_slots, value.scanned);
            var lowest: ?u64 = null;
            for (value.states[0..value.scanned], 0..) |state, i| {
                if (state != .completed) continue;
                const identity = value.completed[i];
                try t.expect(identity.job != 0 and identity.generation != 0 and identity.handle.generation != 0);
                lowest = if (lowest) |old| @min(old, identity.job) else identity.job;
            }
            if (value.selected) |selected| {
                try t.expectEqual(lowest.?, selected.descriptor.job);
                try t.expectEqual(.completed, value.states[selected.slot]);
                try t.expectEqual(selected.descriptor.job, value.completed[selected.slot].job);
                try t.expectEqual(selected.handle, value.completed[selected.slot].handle);
            } else try t.expect(lowest == null);
            switch (value.outcome) {
                .no_completion => {
                    self.no_completion += 1;
                    try t.expect(value.selected == null and value.accepted == null);
                    if (self.target_slot) |slot| if (value.states[slot] == .running) {
                        self.target_missed += 1;
                    };
                },
                .availability_unavailable => {
                    self.availability_unavailable += 1;
                    self.last_unavailable = value.availability;
                    try t.expect(value.selected != null and value.accepted == null);
                    try t.expect(value.availability.error_code != 0);
                    try t.expect(!value.effects.job_released and !value.effects.pcm_published);
                },
                .accepted => {
                    self.accepted += 1;
                    const actual = value.accepted.?;
                    try t.expectEqual(value.position, actual.input.position);
                    try t.expectEqual(value.selected.?.descriptor.job, actual.input.payload.worker.job);
                    try t.expectEqualDeep(value.actual_worker.?, actual.input.payload.worker);
                    try t.expect(value.effects.job_released);
                    if (actual.input.payload.worker.job == self.target_job) self.target_accepted += 1;
                    if (actual.input.payload.worker.state == .ready) {
                        try t.expect(!actual.stale and value.effects.pcm_published and value.effects.publication_published);
                        try t.expectEqual(value.batch_id, value.publication.?.batch_id);
                        try t.expectEqualSlices(u8, &actual.input.payload.worker.content_hash, &value.publication.?.pcm_hash);
                    } else if (actual.input.payload.worker.state == .cancelled) {
                        self.cancelled += 1;
                        try t.expect(actual.stale and value.effects.stale_completion_counted);
                        try t.expect(!value.effects.pcm_published and !value.effects.publication_published);
                    }
                },
                else => {},
            }
        }
    }
};

const WorkerGate = struct {
    job: u64,
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    fn hook(raw: *anyopaque, job: u64) void {
        const self: *WorkerGate = @ptrCast(@alignCast(raw));
        if (self.job != job) return;
        self.entered.store(true, .release);
        while (!self.release.load(.acquire)) std.atomic.spinLoopHint();
    }
    fn begin(self: *WorkerGate, files: *Files) !void {
        files.run.owner.owned_streaming.?.test_worker_hook = .{ .context = self, .call = hook };
        files.worker.begin();
        while (!self.entered.load(.acquire) and files.worker.state.load(.acquire) != .done) std.atomic.spinLoopHint();
        if (!self.entered.load(.acquire)) {
            _ = try files.worker.finish();
            return error.WorkerDidNotReachGate;
        }
    }
    fn finish(self: *WorkerGate, files: *Files) !void {
        self.release.store(true, .release);
        try t.expect(try files.worker.finish());
        files.run.owner.owned_streaming.?.test_worker_hook = null;
    }
};
const ScanGate = struct {
    files: *Files,
    worker: *WorkerGate,
    slot: usize,
    ran: bool = false,
    failure: ?anyerror = null,
    fn hook(raw: *anyopaque, stage: streaming.stream.AcceptanceStage, index: usize) void {
        const self: *ScanGate = @ptrCast(@alignCast(raw));
        if (stage != .after_job_state or index != self.slot or self.ran) return;
        self.ran = true;
        self.worker.finish(self.files) catch |err| {
            self.failure = err;
        };
    }
};
const RenderStep = struct {
    files: *Files,
    pcm: ?[]f32 = null,
    failure: ?anyerror = null,
    thread: std.Thread.Id = 0,
    fn run(self: *RenderStep) void {
        self.thread = std.Thread.getCurrentId();
        self.pcm = self.files.run.render(quantum) catch |err| {
            self.failure = err;
            return;
        };
    }
};
const RenderGate = struct {
    files: *Files,
    oracle: []const f32,
    origin: u64,
    ran: bool = false,
    before: u64 = 0,
    after: u64 = 0,
    failure: ?anyerror = null,
    fn advance(self: *RenderGate) !void {
        self.before = self.files.run.renderer.renderFrame();
        const reads = self.files.reads;
        var step: RenderStep = .{ .files = self.files };
        const thread = try std.Thread.spawn(.{}, RenderStep.run, .{&step});
        thread.join(); // Only Control waits. The Render producer never waits.
        if (step.failure) |err| return err;
        const pcm = step.pcm.?;
        defer a.free(pcm);
        try t.expect(step.thread != std.Thread.getCurrentId());
        try t.expectEqual(reads, self.files.reads);
        try expectOpusPcm(self.oracle, self.before - self.origin, 1, pcm);
        self.files.rememberPcm(pcm);
        self.after = self.files.run.renderer.renderFrame();
        try t.expectEqual(self.before + quantum, self.after);
    }
    fn hook(raw: *anyopaque, stage: streaming.stream.AcceptanceStage, _: usize) void {
        const self: *RenderGate = @ptrCast(@alignCast(raw));
        if (stage != .after_accept_job or self.ran) return;
        self.ran = true;
        self.advance() catch |err| {
            self.failure = err;
        };
    }
};
const Queued = struct { slot: usize, job: u64 };
fn queued(files: *Files, group: ?u64) !Queued {
    var found: ?Queued = null;
    for (files.run.owner.owned_streaming.?.jobs, 0..) |job, i| {
        if (job.state.load(.acquire) != .queued) continue;
        if (group) |id| if (job.descriptor.group != id) continue;
        if (found == null or job.descriptor.job < found.?.job) found = .{ .slot = i, .job = job.descriptor.job };
    }
    return found orelse error.MissingQueuedRealJob;
}
fn begin(files: *Files) !u64 {
    const run = files.run;
    const ticket = try run.owner.start(run.bank.?, f.state_source);
    try files.pump();
    const target = try queued(files, null);
    files.evidence.target_slot = target.slot;
    files.evidence.target_job = target.job;
    var worker: WorkerGate = .{ .job = target.job };
    try worker.begin(files);
    defer if (files.worker.state.load(.acquire) != .idle) worker.finish(files) catch unreachable;
    var scan: ScanGate = .{ .files = files, .worker = &worker, .slot = target.slot };
    run.owner.owned_streaming.?.test_acceptance_hook = .{ .context = &scan, .call = ScanGate.hook };
    defer run.owner.owned_streaming.?.test_acceptance_hook = null;
    try files.pump();
    if (scan.failure) |err| return err;
    try t.expect(scan.ran);
    const service = run.owner.owned_streaming.?;
    try t.expectEqual(.completed, service.jobs[target.slot].state.load(.acquire));
    try t.expectEqual(@as(u64, 0), service.accepted_count);
    if (files.bridge != null) try t.expectEqual(@as(usize, 1), files.evidence.target_missed);
    run.owner.owned_streaming.?.test_acceptance_hook = null;
    try files.pump();
    try t.expectEqual(@as(u64, 1), service.accepted_count);
    if (files.bridge != null) try t.expectEqual(@as(usize, 1), files.evidence.target_accepted);
    try files.workerDrain();
    try files.pump();
    try files.render(512);
    try files.pump();
    const terminal = try files.terminal(ticket);
    try t.expect(terminal == .executed);
    try t.expectEqual(@as(usize, 4), run.renderer.activeVoiceCount());
    for (0..8) |_| {
        try files.workerDrain();
        try files.pump();
    }
    return terminal.executed.effective_frame;
}
fn prepare(files: *Files) !Ticket {
    const ticket = try files.run.owner.submitV1(files.run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try files.pump();
    for (0..16) |_| {
        if (files.run.owner.pending != null) return ticket;
        try files.workerDrain();
        try files.pump();
        if (files.run.owner.pending != null) return ticket;
        try files.render(quantum);
        try files.pump();
    }
    return error.NoPreparedLongFill;
}

fn opusOracle(files: *Files) ![]f32 {
    var loaded = try bank.MusicBank.load(a, files.bytes);
    defer loaded.deinit();
    const sound = loaded.tables.sounds[0];
    const encoded = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
    var scan = try opus.inspect(a, encoded);
    defer scan.deinit();
    try t.expectEqual(@as(u8, 1), scan.info.channels);
    try t.expectEqual(sound.frames, scan.info.audible_frames);
    var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    const pcm = try a.alloc(f32, @intCast(scan.info.audible_frames));
    errdefer a.free(pcm);
    const decoded = try decoder.decode(pcm);
    try t.expect(decoded.eos);
    try decoder.validatePayloadToEnd();
    return pcm;
}
fn expectOpusPcm(oracle: []const f32, cursor: u64, segment: usize, pcm: []const f32) !void {
    try t.expect(pcm.len % 2 == 0);
    const matrix = try rt.channel_layout.Matrix.compile(rt.channel_layout.mono, rt.channel_layout.stereo);
    const gain = std.math.pow(f32, 10, f.gains_db[segment] / 20);
    for (0..pcm.len / 2) |frame| {
        var expected = [_]f32{ 0, 0 };
        const sample = oracle[@as(usize, @intCast(cursor)) + frame];
        for (0..4) |_| matrix.addFrame(&.{sample}, &expected, gain);
        try t.expectApproxEqAbs(expected[0], pcm[frame * 2], 0.00002);
        try t.expectApproxEqAbs(expected[1], pcm[frame * 2 + 1], 0.00002);
    }
}

fn renderOracleTo(files: *Files, end: u64, origin: u64, segment: usize, oracle: []const f32) !void {
    while (files.run.renderer.renderFrame() < end) {
        try files.workerDrain();
        try files.pump();
        const before = files.run.renderer.renderFrame();
        const count: u32 = @intCast(@min(@as(u64, 256), end - before));
        const reads = files.reads;
        const pcm = try files.run.render(count);
        defer a.free(pcm);
        try t.expectEqual(reads, files.reads);
        try expectOpusPcm(oracle, before - origin, segment, pcm);
        files.rememberPcm(pcm);
        try files.pump();
        const service = files.run.owner.owned_streaming.?;
        for (service.slots) |*slot| if (slot.occupied) {
            const ring = &slot.pcm_ring;
            const consumed = ring.consumed.load(.acquire);
            const produced = ring.produced.load(.acquire);
            try t.expect(consumed <= ring.renderProduced() and ring.renderProduced() <= produced);
            try t.expect(produced - consumed <= ring.capacity_frames);
        };
        try t.expectEqual(@as(u64, 0), (try files.run.owner.snapshotV1()).stream_fault_count);
    }
}
fn equalResults(plain: Result, observed: Result) !void {
    try t.expectEqualSlices(u8, &plain.pcm_hash, &observed.pcm_hash);
    try t.expectEqual(plain.pcm_frames, observed.pcm_frames);
    try t.expectEqualDeep(plain.plans.items, observed.plans.items);
    try t.expectEqualDeep(plain.receipts.items, observed.receipts.items);
    try t.expectEqualDeep(plain.phases.items, observed.phases.items);
    try t.expectEqual(plain.accepted, observed.accepted);
    try t.expectEqual(plain.stale, observed.stale);
    try t.expectEqual(plain.control_failures, observed.control_failures);
    try t.expectEqualDeep(plain.cleanup, observed.cleanup);
}
const Mode = enum { complete, cancel_with_consumer_lag };
fn nextQueued(files: *Files, request: u64, origin: u64, oracle: []const f32) !Queued {
    for (0..streaming.release_profile.ring_frames / quantum) |_| {
        if (queued(files, request)) |target| return target else |err| if (err != error.MissingQueuedRealJob) return err;
        try renderOracleTo(files, files.run.renderer.renderFrame() + quantum, origin, 1, oracle);
    }
    return error.MissingRollingRefill;
}
fn scenario(bytes: []const u8, observed: bool, mode: Mode) !Result {
    const bridge = try a.create(witness.Bridge);
    bridge.* = .{};
    defer a.destroy(bridge);
    const files = try Files.create(bytes);
    var finished = false;
    defer if (!finished) {
        var result = files.finish() catch unreachable;
        result.deinit();
    };
    if (observed) try files.attach(bridge);
    const oracle = try opusOracle(files);
    defer a.free(oracle);
    const initial = try begin(files);
    const ticket = try prepare(files);
    const run = files.run;
    const phases = run.owner.pending.?.transition.?.cursor.phases;
    try t.expectEqual(@as(u16, 2), phases.count);
    const entry = phases.items[0].execute_frame;
    const target = phases.items[1].execute_frame;
    try t.expectEqual(initial + long_span, entry);
    try t.expectEqual(entry + long_span, target);
    var handles: [4]streaming.Handle = undefined;
    var count: usize = 0;
    for (run.owner.generation.?.windows) |window_optional| if (window_optional) |window| {
        if (window.retiring or window.request_id != ticket.request_id or window.binding.segment != f.segments[1].value()) continue;
        try t.expect(count < handles.len);
        handles[count] = window.binding.handle;
        count += 1;
        const ring = (try run.owner.owned_streaming.?.renderSource(window.binding.handle)).ring;
        try t.expectEqual(@as(u64, 0), ring.consumed.load(.acquire));
        try t.expectEqual(@as(u64, 6144), ring.renderProduced());
    };
    try t.expectEqual(handles.len, count);
    try renderOracleTo(files, entry, initial, 0, oracle);
    try renderOracleTo(files, entry + 8256, entry, 1, oracle);

    _ = try nextQueued(files, ticket.request_id, entry, oracle);
    try files.workerDrain();
    var render_gate: RenderGate = .{ .files = files, .oracle = oracle, .origin = entry };
    const accepted_before = run.owner.owned_streaming.?.accepted_count;
    const pending_before = run.owner.pending.?.block;
    run.owner.owned_streaming.?.test_acceptance_hook = .{ .context = &render_gate, .call = RenderGate.hook };
    // This admitted tick keeps F for its later prefetch. The real Render step
    // publishes F+Q, so acceptance stops on unavailable and that prefetch must
    // preserve its existing InvalidState error. Publication/guard cleanup still
    // run; the next genuine tick owns F+Q. Never rewrite either frontier.
    try t.expectError(error.InvalidState, run.pump());
    files.result.control_failures += 1;
    run.owner.owned_streaming.?.test_acceptance_hook = null;
    if (render_gate.failure) |err| return err;
    try t.expect(render_gate.ran);
    try t.expectEqual(accepted_before + 1, run.owner.owned_streaming.?.accepted_count);
    try t.expectEqual(pending_before, run.owner.pending.?.block);
    try t.expectEqual(@as(usize, 4), run.renderer.activeVoiceCount());
    try files.collect();
    try files.drain();
    try files.pump(); // New frontier can accept the remaining actual completions.
    if (observed) {
        try t.expect(files.evidence.availability_unavailable > 0);
        try t.expectEqual(@as(usize, 1), files.evidence.failed_ticks);
        const unavailable = files.evidence.last_unavailable.?;
        try t.expectEqual(render_gate.before, unavailable.requested_frame.?);
        try t.expectEqual(render_gate.after, unavailable.frame.?);
        try t.expect(unavailable.sequence_before != null);
        try t.expect(unavailable.consumed == null and unavailable.produced == null);
        try t.expect(unavailable.sequence_after == null and unavailable.available == null);
        try t.expect(files.evidence.empty > 0 and files.evidence.visible > 0);
        try t.expect(files.evidence.no_completion > 0 and files.evidence.accepted > 4);
    }

    if (mode == .cancel_with_consumer_lag) {
        // The host alone lags. Real Control, Worker and Render keep progressing
        // under the identical calls in the observer-disabled comparison.
        files.lag = true;
        for (0..witness.slot_capacity / 4 + 4) |_| try files.step(quantum);
        if (observed) {
            const full = try bridge.status(files.session.?);
            try t.expectEqual(.queue_full, full.failure);
            try t.expect(full.dropped_events > 0);
            try t.expectEqual(full.events_attempted, full.events_published + full.dropped_events);
        }
        files.lag = false;
        try files.drain();
        try files.pump();
        const job = try nextQueued(files, ticket.request_id, entry, oracle);
        var worker: WorkerGate = .{ .job = job.job };
        try worker.begin(files);
        var released = false;
        defer if (!released) worker.finish(files) catch unreachable;
        const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
        try files.pump();
        try files.render(512);
        try files.pump();
        for (0..12) |_| {
            if ((try run.owner.snapshotV1()).state == .ready and run.owner.pending == null) break;
            try files.render(quantum);
            try files.pump();
        }
        const cancelled = try files.terminal(ticket);
        try t.expect(cancelled == .rejected and cancelled.rejected == .cancelled);
        try t.expect((try files.terminal(stop)) == .executed);
        try t.expect(run.owner.worker_guard.load(.acquire));
        try t.expect(run.owner.generation.?.requestWindowCount(ticket.request_id) > 0);
        try worker.finish(files);
        released = true;
        for (0..16) |_| try files.step(quantum);
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
        try t.expect(run.owner.owned_streaming.?.stale_completions > 0);
        if (observed) {
            try t.expect(files.evidence.cancelled > 0 and files.evidence.gaps > 0);
            const terminal = try files.detach();
            try t.expectEqual(@as(u64, 1), terminal.ticks_failed);
            try t.expect(terminal.incomplete and terminal.failure == .queue_full);
            try t.expectEqual(terminal.events_attempted, terminal.events_published + terminal.dropped_events);
        }
    } else {
        try renderOracleTo(files, target, entry, 1, oracle);
        for (handles) |handle| {
            const ring = (try run.owner.owned_streaming.?.renderSource(handle)).ring;
            try t.expectEqual(long_span, ring.consumed.load(.acquire));
            try t.expect(ring.consumed.load(.acquire) / ring.capacity_frames >= 3);
        }
        try renderOracleTo(files, target + 64, target, 3, oracle);
        try t.expect((try files.terminal(ticket)) == .executed);
        try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
        try t.expectEqual(@as(usize, 4), run.renderer.activeVoiceCount());
        if (observed) {
            const terminal = try files.detach();
            try t.expectEqual(@as(u64, 1), terminal.ticks_failed);
            try t.expect(!terminal.incomplete);
            try t.expectEqual(@as(u64, 0), terminal.dropped_events);
            try t.expectEqual(terminal.events_attempted, terminal.events_published);
            try t.expectEqual(@as(usize, 0), files.evidence.gaps);
        }
    }
    const result = try files.finish();
    finished = true;
    return result;
}

test "real long four-stem public rolling acceptance observes exact eligibility and interleaved visibility without changing PCM plans receipts or cleanup" {
    const bytes = try build();
    defer a.free(bytes);
    var plain = try scenario(bytes, false, .complete);
    defer plain.deinit();
    var observed = try scenario(bytes, true, .complete);
    defer observed.deinit();
    try equalResults(plain, observed);
}

test "real rolling cancellation and late Worker keep ownership with saturated lagging observer and identical public output" {
    const bytes = try build();
    defer a.free(bytes);
    var plain = try scenario(bytes, false, .cancel_with_consumer_lag);
    defer plain.deinit();
    var observed = try scenario(bytes, true, .cancel_with_consumer_lag);
    defer observed.deinit();
    try equalResults(plain, observed);
}

const Memory = struct {
    bytes: []const u8,
    reads: usize = 0,
    fn read(raw: *anyopaque, offset: u64, output: []u8) opus.Error!void {
        const self: *Memory = @ptrCast(@alignCast(raw));
        if (offset > self.bytes.len or output.len > self.bytes.len - offset) return error.TruncatedContainer;
        self.reads += 1;
        @memcpy(output, self.bytes[@intCast(offset)..][0..output.len]);
    }
    fn source(self: *Memory) opus.ByteSource {
        return .{ .context = self, .length = self.bytes.len, .read_at = read };
    }
};
fn asset(memory: *Memory, index: *const indexer.Index) streaming.Asset {
    return .{ .sound_index = 0, .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = memory.bytes.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } }, .codec = index.info.codec(@splat(1)), .info = index.info, .chunks = index.chunks, .seeks = index.seeks, .source = memory.source() };
}
fn serviceProfile() streaming.StreamCapacityProfile {
    return .{ .max_streams = 4, .max_channels = 1, .job_capacity = 4, .completion_capacity = 4, .visibility_capacity = 1, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 };
}
fn position(order: u64) trace.schema.Position {
    return .{ .accepted_control_frame = 0, .control_tick = order, .input_order = 0 };
}
fn encodedFromBank(bytes: []const u8) ![]u8 {
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    const sound = loaded.tables.sounds[0];
    return a.dupe(u8, loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)]);
}
fn noEffects(value: observation.Acceptance) !void {
    try t.expectEqualDeep(observation.Effects{}, value.effects);
    try t.expect(value.accepted == null and value.actual_worker == null);
}

test "isolated Service actual long Opus completions expose defensive capacity fault publication backpressure errors and owned visibility copies" {
    const bytes = try build();
    defer a.free(bytes);
    const encoded = try encodedFromBank(bytes);
    defer a.free(encoded);
    var index = try indexer.build(a, encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 1200, .max_chunk_bytes = 65536 });
    defer index.deinit();
    var memory: Memory = .{ .bytes = encoded };
    var media_asset = asset(&memory, &index);
    const service = try streaming.Service.create(a, serviceProfile());
    defer service.destroy() catch unreachable;
    try service.attachRuntime();
    const first = try service.open(&media_asset, .{ .generation = 1402, .transport_epoch = 1, .group = 21, .layer = 31, .deadline_frame = 2400, .priority = .optional });
    const second = try service.open(&media_asset, .{ .generation = 1402, .transport_epoch = 1, .group = 21, .layer = 32, .deadline_frame = 2400, .priority = .imminent_target_fill });
    const first_job = (try service.request(first)).?;
    const second_job = (try service.request(second)).?;
    // Worker priority deliberately completes job 2 first. Both real results
    // are then eligible and Control must select the lower job ID, not slot or
    // Worker completion order.
    try t.expectEqual(second_job, (try service.workerOne()).?);
    try t.expectEqual(first_job, (try service.workerOne()).?);
    try t.expect(memory.reads > 0);
    const ring = try service.ringFor(first);
    const pending = service.slots[first.index].pending_job;
    const free_jobs = service.free_job_count;
    const capacity = ring.capacity_frames;
    // Isolated defensive-guard fault injection, NOT a reachable capacity
    // failure of valid normal public rolling playback. Request's single-job
    // high watermark otherwise guarantees room. No PCM or Worker result is
    // fabricated. Restore the original capacity before acceptance or cleanup.
    ring.capacity_frames = service.profile.decode_chunk_frames - 1;
    var refused: observation.Acceptance = .{};
    const refusal = service.acceptCompletedWithBatchObserved(position(1), 10, &refused);
    ring.capacity_frames = capacity;
    try t.expect((try refusal) == null);
    try t.expectEqual(.ring_capacity, refused.outcome);
    try t.expectEqual(service.profile.decode_chunk_frames - 1, refused.ring_capacity.?);
    try t.expectEqual(@as(u64, 0), refused.availability.available.?);
    try t.expectEqual(first_job, refused.selected.?.descriptor.job);
    try t.expectEqual(@as(usize, 4), refused.scanned);
    try t.expectEqual(first_job, refused.completed[refused.selected.?.slot].job);
    try noEffects(refused);
    try t.expectEqual(@as(u64, 0), ring.produced.load(.acquire));
    try t.expectEqual(@as(u64, 0), service.publication_head.load(.acquire));
    try t.expectEqual(@as(u64, 0), service.accepted_count);
    try t.expectEqual(free_jobs, service.free_job_count);
    try t.expectEqual(pending, service.slots[first.index].pending_job);

    var accepted: observation.Acceptance = .{};
    const first_result = (try service.acceptCompletedWithBatchObserved(position(2), 10, &accepted)).?;
    try t.expectEqual(first_job, first_result.input.payload.worker.job);
    try t.expectEqualDeep(first_result, accepted.accepted.?);
    try t.expectEqual(.ready, first_result.input.payload.worker.state);
    try t.expectEqual(@as(u64, 128), ring.produced.load(.acquire));
    const copy = accepted; // Owned job identity/hash survives staging-slot reuse.
    const reused_job = (try service.request(first)).?;
    try t.expectEqual(pending, service.slots[first.index].pending_job);
    try t.expectEqual(reused_job, (try service.workerOne()).?);
    try t.expect(reused_job != first_job);
    try t.expectEqual(reused_job, service.jobs[pending.?].descriptor.job);
    try t.expectEqual(first_job, copy.selected.?.descriptor.job);
    var empty: observation.Visibility = .{};
    try t.expect(service.pollVisibilityObserved(&empty) == null);
    try t.expectEqual(@as(u64, 0), empty.tail);
    try t.expectEqual(@as(u64, 0), empty.read);
    try t.expectEqual(@as(u64, 1), service.publication_head.load(.acquire));

    var blocked: observation.Acceptance = .{};
    const before_backpressure = service.visibility_backpressure;
    try t.expect((try service.acceptCompletedWithBatchObserved(position(3), 11, &blocked)) == null);
    try t.expectEqual(.publication_capacity, blocked.outcome);
    try t.expectEqual(second_job, blocked.selected.?.descriptor.job);
    try t.expectEqual(@as(u64, 1), blocked.publication_preflight.?.head);
    try t.expectEqual(@as(u64, 0), blocked.publication_preflight.?.tail);
    try t.expectEqual(@as(usize, 1), blocked.publication_preflight.?.capacity);
    try t.expectEqual(before_backpressure + 1, service.visibility_backpressure);
    try noEffects(blocked);
    try t.expectEqual(@as(u64, 0), (try service.ringFor(second)).produced.load(.acquire));

    service.beginRenderGate(1, 0);
    const admission = (try service.admitPublication(service.publicationFrontier(), 1, 0, 0)).?;
    var visibility: observation.Visibility = .{};
    try t.expectEqualDeep(admission, service.pollVisibilityObserved(&visibility).?);
    try t.expectEqual(@as(u64, 0), visibility.tail);
    try t.expectEqual(@as(u64, 1), visibility.read);
    try t.expect(visibility.acknowledged);
    const copied_visibility = visibility;
    const second_pending = service.slots[second.index].pending_job;
    var failed: observation.Acceptance = .{};
    // An invalid/reused batch is a real error, never a retry-shaped null. The
    // selected completion remains owned and no PCM/slot release has happened.
    try t.expectError(error.JobCapacity, service.acceptCompletedWithBatchObserved(position(4), 10, &failed));
    try t.expectEqual(.failed, failed.outcome);
    try t.expectEqual(@as(u32, @intFromError(error.JobCapacity)), failed.error_code);
    try t.expect(!failed.effects.job_released and !failed.effects.pcm_published);
    try t.expectEqual(second_pending, service.slots[second.index].pending_job);
    try t.expectEqual(@as(u64, 1), service.accepted_count);
    var next: observation.Acceptance = .{};
    const second_result = (try service.acceptCompletedWithBatchObserved(position(5), 11, &next)).?;
    try t.expectEqual(second_job, second_result.input.payload.worker.job);
    try t.expectEqualDeep(copy.accepted.?, first_result);
    try t.expectEqual(@as(u64, 10), copied_visibility.admission.?.batch_id);
    try t.expectEqual(@as(u64, 10), copied_visibility.descriptor.?.batch_id);
    try t.expectEqual(@as(u64, 11), service.publications[0].descriptor.batch_id);

    service.beginRenderGate(2, 0);
    _ = (try service.admitPublication(service.publicationFrontier(), 2, 0, 0)).?;
    _ = service.pollVisibilityObserved(&visibility).?;
    var reused: observation.Acceptance = .{};
    const reused_result = (try service.acceptCompletedWithBatchObserved(position(6), 12, &reused)).?;
    try t.expectEqual(reused_job, reused_result.input.payload.worker.job);
    try t.expectEqualDeep(copy.accepted.?, first_result);
    service.beginRenderGate(3, 0);
    _ = (try service.admitPublication(service.publicationFrontier(), 3, 0, 0)).?;
    _ = service.pollVisibilityObserved(&visibility).?;
    var none: observation.Acceptance = .{};
    try t.expect((try service.acceptCompletedWithBatchObserved(position(7), 13, &none)) == null);
    try t.expectEqual(.no_completion, none.outcome);
    try t.expectEqual(@as(usize, 4), none.scanned);
    try service.close(first);
    try service.close(second);
    try service.detachRuntimeQuiescent();
    try t.expectEqual(@as(u32, 1), media_asset.references.load(.acquire));
}

test "bounded observation covers every maximum-profile acquired job slot and preserves unobserved Service APIs" {
    try t.expectEqual(@as(u16, 48), streaming.release_profile.job_capacity);
    try t.expectEqual(@as(usize, 256), observation.job_capacity);
    var profile = serviceProfile();
    profile.job_capacity = 256;
    profile.completion_capacity = 256;
    profile.visibility_capacity = 4096;
    try profile.validate();
    const service = try streaming.Service.create(a, profile);
    defer service.destroy() catch unreachable;
    var value: observation.Acceptance = .{};
    try t.expect((try service.acceptCompletedWithBatchObserved(position(1), 0, &value)) == null);
    try t.expectEqual(@as(usize, 256), value.job_slots);
    try t.expectEqual(@as(usize, 256), value.scanned);
    try t.expect(value.representation_complete);
    for (value.states) |state| try t.expectEqual(.free, state);
    try t.expectEqual(.no_completion, value.outcome);
    try t.expect((try service.acceptCompleted(position(2))) == null);
    try t.expect(service.pollVisibility() == null);
    profile.job_capacity = 257;
    profile.completion_capacity = 257;
    try t.expectError(error.InvalidStreamProfile, profile.validate());
    profile.job_capacity = 256;
    profile.completion_capacity = 255;
    try t.expectError(error.InvalidStreamProfile, profile.validate());
    profile.completion_capacity = 256;
    profile.visibility_capacity = 4097;
    try t.expectError(error.InvalidStreamProfile, profile.validate());
}
// This test isolates the new Bridge's lifetime contract using genuine empty
// integrated ticks. It is not additional streamed PCM/Worker evidence.
const WitnessStopInTick = struct {
    run: *f.Run,
    bridge: *witness.Bridge,
    session: witness.Session,
    cancel: bool,
    called: bool = false,
    failure: ?anyerror = null,
    fn check(self: *WitnessStopInTick) !void {
        try t.expect(!self.called);
        self.called = true;
        if (self.cancel) try self.bridge.requestCancel(self.session) else try self.bridge.requestStop(self.session);
        try t.expect(try self.bridge.terminal(self.session) == null);
        try t.expectError(error.ConcurrentControl, self.run.control.closeStreamAcceptanceWitness(self.session));
        try t.expectError(error.ConcurrentControl, self.run.control.detachStreamAcceptanceWitness(self.session));
    }
    fn hook(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
        if (stage != .after_prepare) return;
        const self: *WitnessStopInTick = @ptrCast(@alignCast(raw));
        self.check() catch |err| {
            self.failure = err;
        };
    }
};
fn closeLifecycle(run: *f.Run, bridge: *witness.Bridge, session: witness.Session) void {
    run.owner.test_tick_hook = null;
    run.control.closeStreamAcceptanceWitness(session) catch unreachable;
    while ((bridge.pop(session) catch unreachable) != null) {}
    run.control.detachStreamAcceptanceWitness(session) catch unreachable;
}

const UnpublishedEventProbe = struct {
    session: witness.Session,
    seen: u64 = 0,
    popped: u64 = 0,
    failure: ?anyerror = null,
    fn check(self: *UnpublishedEventProbe, bridge: *witness.Bridge, pending: witness.Event) !void {
        self.seen += 1;
        try t.expectEqual(self.seen, pending.sequence);
        while (try bridge.pop(self.session)) |event| {
            try t.expect(event.sequence < pending.sequence);
            self.popped += 1;
        }
        try t.expect(try bridge.pop(self.session) == null);
    }
    fn hook(raw: *anyopaque, bridge: *witness.Bridge, pending: witness.Event) void {
        const self: *UnpublishedEventProbe = @ptrCast(@alignCast(raw));
        self.check(bridge, pending) catch |err| {
            self.failure = err;
        };
    }
};

test "stream acceptance Bridge stop cancel undrained destruction and stale reuse obey actual integrated lifetime boundaries" {
    for ([_]bool{ false, true }) |cancel| {
        const bridge = try a.create(witness.Bridge);
        bridge.* = .{};
        defer a.destroy(bridge);
        const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated, .quantum_frames = quantum });
        defer run.finish() catch unreachable;
        const first = try run.control.attachStreamAcceptanceWitness(bridge, 2610);
        var active = first;
        var attached = true;
        defer if (attached) closeLifecycle(run, bridge, active);
        try t.expectError(error.DrainPending, run.control.destroy());
        try t.expectError(error.InvalidState, run.control.detachStreamAcceptanceWitness(first));
        var probe: WitnessStopInTick = .{ .run = run, .bridge = bridge, .session = first, .cancel = cancel };
        run.owner.test_tick_hook = .{ .context = &probe, .call = WitnessStopInTick.hook };
        try run.pump();
        run.owner.test_tick_hook = null;
        if (probe.failure) |err| return err;
        try t.expect(probe.called);
        const closed = (try bridge.terminal(first)) orelse return error.MissingAcknowledgedBoundary;
        try t.expectEqual(cancel, closed.incomplete);
        try t.expectEqual(if (cancel) witness.Failure.cancelled else witness.Failure.none, closed.failure);
        try t.expectEqual(if (cancel) witness.CloseReason.cancelled else witness.CloseReason.producer_boundary, closed.reason);
        try t.expectEqual(@as(u64, 1), closed.ticks_opened);
        try t.expectEqual(closed.ticks_opened, closed.ticks_closed);
        try t.expectEqual(@as(u64, 0), closed.ticks_failed);
        try t.expectEqual(closed.events_attempted, closed.events_published);
        try t.expectError(error.Undrained, run.control.detachStreamAcceptanceWitness(first));
        try t.expectError(error.DrainPending, run.control.destroy());
        var last: ?witness.Event = null;
        var count: u64 = 0;
        while (try bridge.pop(first)) |event| {
            last = event;
            count += 1;
        }
        try t.expectEqual(closed.events_published, count);
        try t.expectEqual(witness.Kind.tick_close, last.?.kind);
        try t.expectEqual(witness.Outcome.success, last.?.outcome);
        try t.expectError(error.DrainPending, run.control.destroy()); // Drained is still attached.
        try run.pump();
        try t.expectEqualDeep(closed, (try bridge.terminal(first)).?);
        try t.expect(try bridge.pop(first) == null);
        try run.control.detachStreamAcceptanceWitness(first);
        attached = false;

        const second = try run.control.attachStreamAcceptanceWitness(bridge, 2611);
        active = second;
        attached = true;
        try t.expectEqual(first.incarnation, second.incarnation);
        try t.expectEqual(first.generation + 1, second.generation);
        try t.expectEqual(first.owner_identity, second.owner_identity);
        try t.expectError(error.StaleSession, bridge.pop(first));
        try t.expectError(error.StaleSession, bridge.status(first));
        try t.expectError(error.StaleSession, bridge.terminal(first));
        try t.expectError(error.StaleSession, bridge.requestStop(first));
        try t.expectError(error.StaleSession, bridge.requestCancel(first));
        try t.expectError(error.StaleSession, run.control.closeStreamAcceptanceWitness(first));
        try t.expectError(error.StaleSession, run.control.detachStreamAcceptanceWitness(first));
        try bridge.requestStop(second);
        try t.expect(try bridge.terminal(second) == null);
        // Host boundary acknowledges idle stop without another producer tick.
        try run.control.closeStreamAcceptanceWitness(second);
        const idle = (try bridge.terminal(second)).?;
        try t.expectEqual(witness.CloseReason.owner_boundary, idle.reason);
        try t.expect(!idle.incomplete);
        try t.expectEqual(@as(u64, 0), idle.events_attempted);
        try t.expectError(error.InvalidState, bridge.requestCancel(second));
        try run.control.detachStreamAcceptanceWitness(second);
        attached = false;

        bridge.* = .{}; // Reconstruct at the same address only after detachment.
        const third = try run.control.attachStreamAcceptanceWitness(bridge, 2612);
        active = third;
        attached = true;
        try t.expect(third.incarnation != second.incarnation);
        try t.expectEqual(second.owner_identity, third.owner_identity);
        try t.expectError(error.StaleSession, bridge.terminal(second));
        try t.expectEqual(@as(u64, 0), (try bridge.status(third)).events_attempted);
        var unpublished: UnpublishedEventProbe = .{ .session = third };
        bridge.test_before_publish_hook = .{ .context = &unpublished, .call = UnpublishedEventProbe.hook };
        try run.pump();
        bridge.test_before_publish_hook = null;
        if (unpublished.failure) |err| return err;
        try t.expectEqual(@as(u64, 2), unpublished.seen); // Empty tick open/close.
        try t.expectEqual(@as(u64, 1), unpublished.popped);
        const published_last = (try bridge.pop(third)).?;
        try t.expectEqual(unpublished.seen, published_last.sequence);
        try t.expectEqual(witness.Kind.tick_close, published_last.kind);
        try t.expect(try bridge.pop(third) == null);
        closeLifecycle(run, bridge, third);
        attached = false;
    }
}
