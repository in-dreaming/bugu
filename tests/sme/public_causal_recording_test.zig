//! Real direct-host Session tests. The harness uses arbitrary compiled banks and
//! all streamed source descriptors; no fixture action is a public operation.
const std = @import("std");
const music = @import("music");
const rt = @import("bugu_audio").runtime;
const bank = @import("sme-bank");
const authored = @import("sme-readiness-causal-fixture");
const runtime_fixture = @import("sme-runtime-v1-fixture");
const c = music.CausalRecordingV1;
const t = std.testing;
const a = t.allocator;
fn invoked(comptime T: type, value: c.Invocation(T)) !T {
    return switch (value) {
        .not_started => |err| err,
        .started => |result| result.engine_result,
    };
}

pub const Harness = struct {
    const Source = struct { id: u64, hash: [32]u8, length: u64, file: ?std.Io.File = null };
    run: *runtime_fixture.Run,
    storage: *c.Storage,
    session: c.Session,
    temporary: std.testing.TmpDir,
    sources: [48]Source = undefined,
    source_count: usize = 0,
    bank_hash: [32]u8,
    worker_command: std.atomic.Value(u8) = .init(0),
    render_command: std.atomic.Value(u8) = .init(0),
    worker_result: anyerror!bool = false,
    // Test command payload; published by worker_command release/acquire.
    worker_saturate_claims: bool = false,
    render_result: anyerror!void = {},
    render_invocation: c.Invocation(void) = .{ .not_started = error.NotCalled },
    render_frames: u32 = 32,
    output: [c.max_pcm_frames * 2]f32 = undefined,
    opens: usize = 0,
    closes: usize = 0,
    reads: usize = 0,
    writer: ?std.Thread = null,
    writer_result: anyerror!void = {},
    writer_bytes: u64 = 0,
    stop_requested: bool = false,
    executed_receipts: usize = 0,
    accepted_receipts: usize = 0,
    assembler_error: ?anyerror = null,

    pub fn create(bytes: []const u8) !*Harness {
        return createWithQuantum(bytes, 32);
    }
    pub fn createWithQuantum(bytes: []const u8, quantum_frames: u32) !*Harness {
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        const run = try runtime_fixture.Run.create(.{ .kind = .offline, .control_driver = .integrated, .quantum_frames = quantum_frames, .snapshot_profile = .stream_direct_v1, .streaming_reservation = .release_profile });
        const storage = try a.create(c.Storage);
        storage.* = .{};
        const self = try a.create(Harness);
        self.* = .{ .run = run, .storage = storage, .session = try c.Session.init(run.owner, storage), .temporary = t.tmpDir(.{}), .bank_hash = loaded.content_hash };
        for (loaded.tables.sounds) |sound| if (sound.storage == .streaming) {
            const index = self.source_count;
            if (index == self.sources.len) return error.SourceCapacity;
            self.sources[index] = .{ .id = sound.key.id, .hash = sound.audio_hash, .length = sound.blob_length };
            var name: [32]u8 = undefined;
            try self.temporary.dir.writeFile(t.io, .{ .sub_path = try std.fmt.bufPrint(&name, "{d}.opus", .{index}), .data = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)] });
            self.source_count += 1;
        };
        try self.session.startWorker(self, workerMain);
        const ticket = try run.owner.loadBankWithSources(bytes, .{ .context = self, .open = open, .read_at = read, .close = close });
        for (0..16) |_| {
            _ = try self.workerOne();
            const result = try run.owner.pollLoad(ticket);
            switch (result) {
                .pending => {},
                .ready => |ready| {
                    run.bank = ready.bank;
                    try run.owner.acknowledgeLoad(ticket);
                    return self;
                },
                .failed => return error.RealLoadFailed,
            }
        }
        return error.LoadDidNotComplete;
    }
    fn checkWorker(self: *Harness) music.MusicSourceProviderV1.Error!void {
        if (!self.run.owner.worker_guard.load(.acquire) or std.Thread.getCurrentId() != self.session.worker_driver.identity.load(.acquire)) return error.SourceReadFailed;
    }
    fn open(raw: *anyopaque, request: music.MusicSourceProviderV1.Request) music.MusicSourceProviderV1.Error!music.MusicSourceProviderV1.Opened {
        const self: *Harness = @ptrCast(@alignCast(raw));
        try self.checkWorker();
        if (!std.mem.eql(u8, &request.bank_hash, &self.bank_hash)) return error.InvalidSource;
        for (self.sources[0..self.source_count], 0..) |*source, index| if (source.id == request.sound_id) {
            if (source.file != null or source.length != request.encoded_bytes or !std.mem.eql(u8, &source.hash, &request.encoded_hash)) return error.InvalidSource;
            var name: [32]u8 = undefined;
            const path = std.fmt.bufPrint(&name, "{d}.opus", .{index}) catch return error.InvalidSource;
            source.file = self.temporary.dir.openFile(t.io, path, .{}) catch return error.SourceUnavailable;
            self.opens += 1;
            return .{ .token = index + 1, .encoded_bytes = source.length };
        };
        return error.InvalidSource;
    }
    fn read(raw: *anyopaque, token: u64, offset: u64, output: []u8) music.MusicSourceProviderV1.Error!void {
        const self: *Harness = @ptrCast(@alignCast(raw));
        try self.checkWorker();
        if (token == 0 or token > self.source_count) return error.InvalidSource;
        const file = self.sources[token - 1].file orelse return error.InvalidSource;
        const count = file.readPositionalAll(t.io, output, offset) catch return error.SourceReadFailed;
        if (count != output.len) return error.SourceReadFailed;
        self.reads += 1;
    }
    fn close(raw: *anyopaque, token: u64) music.MusicSourceProviderV1.Error!void {
        const self: *Harness = @ptrCast(@alignCast(raw));
        try self.checkWorker();
        if (token == 0 or token > self.source_count) return error.InvalidSource;
        const source = &self.sources[token - 1];
        const file = source.file orelse return error.InvalidSource;
        file.close(t.io);
        source.file = null;
        self.closes += 1;
    }
    fn workerMain(driver: *c.WorkerDriver, raw: *anyopaque) void {
        const self: *Harness = @ptrCast(@alignCast(raw));
        while (driver.keepRunning()) {
            if (self.worker_command.load(.acquire) == 1) {
                if (self.worker_saturate_claims) {
                    self.worker_saturate_claims = false;
                    self.session.worker_claim_ordinal = std.math.maxInt(u64) >> 2;
                }
                self.worker_result = invoked(bool, driver.workerOne());
                self.worker_command.store(2, .release);
            } else std.Thread.yield() catch {};
        }
    }
    fn renderMain(driver: *c.RenderDriver, raw: *anyopaque) void {
        const self: *Harness = @ptrCast(@alignCast(raw));
        while (driver.keepRunning()) {
            if (self.render_command.load(.acquire) == 1) {
                self.render_invocation = driver.render(self.output[0 .. @as(usize, self.render_frames) * 2], self.render_frames);
                self.render_result = invoked(void, self.render_invocation);
                self.render_command.store(2, .release);
            } else std.Thread.yield() catch {};
        }
    }
    fn wait(command: *std.atomic.Value(u8)) !void {
        for (0..2_000_000) |_| {
            if (command.load(.acquire) == 2) return;
            std.Thread.yield() catch {};
        }
        return error.DriverDidNotReturn;
    }
    pub fn workerOne(self: *Harness) !bool {
        self.worker_command.store(1, .release);
        try wait(&self.worker_command);
        defer self.worker_command.store(0, .release);
        return self.worker_result;
    }
    pub fn renderOne(self: *Harness) !void {
        return invoked(void, try self.renderFrames(32));
    }
    pub fn renderFrames(self: *Harness, frames: u32) !c.Invocation(void) {
        if (frames > c.max_pcm_frames) return error.InvalidArgument;
        self.render_frames = frames;
        self.render_command.store(1, .release);
        try wait(&self.render_command);
        defer self.render_command.store(0, .release);
        return self.render_invocation;
    }
    pub fn begin(self: *Harness, limits: c.Limits) !void {
        for (0..100_000) |_| switch (self.session.begin(limits, 1)) {
            .not_started => |err| if (err == error.DrainRequired) {
                std.Thread.yield() catch {};
            } else {
                self.reportBeginFailure(err);
                self.finishUnstarted() catch |cleanup_err| {
                    std.debug.print("public causal begin cleanup failed: {s}\n", .{@errorName(cleanup_err)});
                    return cleanup_err;
                };
                return err;
            },
            .started => |value| {
                try value.engine_result;
                break;
            },
        } else return error.BeginDidNotPark;
        if (self.storage.export_claimed.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return error.WriterAlreadyClaimed;
        self.writer = try std.Thread.spawn(.{}, writerMain, .{self});
        try self.session.startRender(self, renderMain);
    }
    fn reportBeginFailure(self: *Harness, err: anyerror) void {
        const owner = self.run.owner;
        const generation = owner.generation.?;
        std.debug.print("public causal begin rejected: {s}; state={s} tick={d} frame={d} call={d} worker_guard={} inputs={d} observations={d}\n", .{
            @errorName(err),                   @tagName(owner.state), owner.tick,              owner.renderer.renderFrame(), owner.renderer.callObservation().sequence,
            owner.worker_guard.load(.acquire), owner.input_count,     owner.observation_count,
        });
        for (generation.loaded.tables.candidates) |candidate| {
            const segment = generation.loaded.tables.segments[candidate.segment];
            std.debug.print("candidate segment={d} storage={s} emergency={d} fallback={d}\n", .{ candidate.segment, @tagName(segment.storage), segment.emergency, segment.fallback_segment });
        }
        for (generation.loaded.tables.selectors) |selector| std.debug.print("selector fallback={d}\n", .{selector.fallback_segment});
        for (generation.loaded.tables.transitions) |transition| std.debug.print("transition fill={d} fade={d} overlap={d} fallback={s}\n", .{ transition.fill, transition.fade_ticks, transition.overlap_frames, @tagName(transition.fallback) });
        for (generation.loaded.tables.transition_paths) |path| std.debug.print("path fill={d} handoff={s}\n", .{ path.fill, @tagName(path.handoff) });
    }
    pub fn finishUnstarted(self: *Harness) !void {
        for (0..self.source_count + 8) |_| {
            if (try self.session.shutdownUnstarted()) break;
            _ = try self.workerOne();
        } else return error.UnstartedSourcesDidNotRetire;
        try self.session.joinProducers();
        try self.session.releaseUnstartedOwner();
        try self.run.finish();
        try t.expectEqual(self.opens, self.closes);
        self.temporary.cleanup();
        a.destroy(self.storage);
        a.destroy(self);
    }
    fn writerMain(self: *Harness) void {
        self.writer_result = self.consume();
    }
    fn consume(self: *Harness) !void {
        var terminal = false;
        while (true) {
            if (try self.storage.pool.tryLease()) |lease| {
                switch (lease.kind) {
                    .data => self.writer_bytes += (try self.storage.pool.bytes(lease)).len,
                    .terminal => {
                        _ = try self.storage.pool.terminalValue(lease);
                        terminal = true;
                    },
                }
                try self.storage.pool.release(lease);
            } else if (terminal and self.storage.pool.producerClosed()) return else std.Thread.yield() catch {};
        }
    }
    fn serviceAssembler(self: *Harness) void {
        _ = self.session.serviceAssembler(4096) catch |err| {
            if (self.assembler_error == null) {
                self.assembler_error = err;
                std.debug.print("first public causal assembler error: {s}; lane={d} control_tick={d} render_frame={d} pending={d} semantic_sequences={any}\n", .{
                    @errorName(err),                 (self.storage.next_lane + 7) % 8,     self.run.owner.tick,
                    self.run.renderer.renderFrame(), self.storage.validator.pending_count, self.storage.validator.semantic_sequences,
                });
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            }
        };
    }
    pub fn collect(self: *Harness) !void {
        while (try invoked(?music.MusicRuntimeReceiptV1, self.session.pollReceipt())) |receipt| switch (receipt.event) {
            .accepted => self.accepted_receipts += 1,
            .terminal => |terminal| if (terminal == .executed) {
                self.executed_receipts += 1;
            },
        };
        while (try invoked(?music.PhaseReceipt, self.session.pollPhaseReceipt()) != null) {}
        self.serviceAssembler();
    }
    pub fn cycle(self: *Harness) !void {
        for (0..rt.streaming.release_profile.job_capacity + 1) |_| {
            const worked = try self.workerOne();
            self.serviceAssembler();
            if (!worked) break;
        }
        _ = try invoked(usize, self.session.controlTick(rt.max_control_drain));
        try self.renderOne();
        _ = try invoked(usize, self.session.controlTick(rt.max_control_drain));
        try self.collect();
    }
    pub fn finish(self: *Harness) !void {
        if (!self.stop_requested) _ = try invoked(music.MusicRequestTicketV1, self.session.submit(self.run.bank.?, .{ .stop = .emergency_ramp }));
        for (0..4096) |_| {
            try self.cycle();
            if ((try self.session.drainStatus()).engine_drained) break;
        } else return error.StopDidNotDrain;
        try invoked(void, self.session.retireDrainedSources());
        for (0..self.source_count + 2) |_| {
            _ = try self.workerOne();
            try self.collect();
            if ((try self.session.drainStatus()).sources_retired) break;
        } else return error.SourcesDidNotRetire;
        try self.session.joinProducers();
        _ = try invoked(usize, self.session.controlTick(rt.max_control_drain));
        try self.collect();
        const sealing = self.session.trySealQuiescent();
        const expected_failure = self.storage.recordingFailure() != .none;
        if (expected_failure) {
            try t.expect(sealing == .started);
            try t.expectError(error.IncompleteTrace, sealing.started.engine_result);
        } else try invoked(void, sealing);
        self.writer.?.join();
        self.writer = null;
        self.storage.export_joined.store(true, .release);
        try self.writer_result;
        try self.storage.pool.markWriterJoined();
        try self.session.releaseOwner();
        try self.run.finish();
        try t.expectEqual(self.opens, self.closes);
        self.temporary.cleanup();
        a.destroy(self.storage);
        a.destroy(self);
    }
};

test "public causal rejects unsupported requests before mutation and premature seal stays live" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    const h = try Harness.create(bytes);
    try h.begin(.{});
    const next = h.run.owner.ingress.next_ticket.load(.acquire);
    const unsupported = h.session.submit(h.run.bank.?, .pause);
    try t.expect(unsupported == .not_started);
    try t.expectEqual(error.UnsupportedOperation, unsupported.not_started);
    try t.expectEqual(next, h.run.owner.ingress.next_ticket.load(.acquire));
    _ = try invoked(music.MusicRequestTicketV1, h.session.submit(h.run.bank.?, .{ .set_state = .{ .state = authored.source_state } }));
    for (0..128) |_| {
        try h.cycle();
        if (h.executed_receipts != 0 and h.run.owner.pending == null) break;
    }
    try t.expect(h.executed_receipts != 0);
    const before = h.run.renderer.renderFrame();
    const refusal = h.session.trySealQuiescent();
    try t.expect(refusal == .not_started);
    try t.expectEqual(error.DrainRequired, refusal.not_started);
    try t.expectEqual(before, h.run.renderer.renderFrame());
    try t.expect(h.storage.sealed_terminal == null);
    try t.expectEqual(c.Failure.none, h.storage.recordingFailure());
    try h.finish();
}

const PinBarrier = struct {
    entered: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    fn pause(raw: *anyopaque, _: rt.RuntimeRenderer.GroupReleaseObservation) void {
        const self: *PinBarrier = @ptrCast(@alignCast(raw));
        if (self.entered.swap(true, .acq_rel)) return;
        while (!self.released.load(.acquire)) std.Thread.yield() catch {};
    }
};
test "public causal direct Render overlaps Control at actual final pin and refuses premature retirement" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    const h = try Harness.create(bytes);
    try h.begin(.{});
    _ = try invoked(music.MusicRequestTicketV1, h.session.submit(h.run.bank.?, .{ .set_state = .{ .state = authored.source_state } }));
    for (0..128) |_| {
        try h.cycle();
        if (h.executed_receipts != 0 and h.run.owner.pending == null) break;
    }
    try t.expect(h.executed_receipts != 0);
    _ = try invoked(music.MusicRequestTicketV1, h.session.submit(h.run.bank.?, .{ .stop = .emergency_ramp }));
    h.stop_requested = true;
    _ = try invoked(usize, h.session.controlTick(rt.max_control_drain));
    var barrier: PinBarrier = .{};
    h.run.renderer.test_group_release_hook = .{ .context = &barrier, .call = PinBarrier.pause };
    errdefer barrier.released.store(true, .release);
    var overlapped = false;
    for (0..1024) |_| {
        h.render_command.store(1, .release);
        for (0..2_000_000) |_| {
            if (barrier.entered.load(.acquire) or h.render_command.load(.acquire) == 2) break;
            std.Thread.yield() catch {};
        }
        if (barrier.entered.load(.acquire)) {
            try t.expect(h.run.renderer.callObservation().sequence & 1 != 0);
            _ = try invoked(usize, h.session.controlTick(rt.max_control_drain));
            try h.collect();
            try t.expect(!(try h.session.drainStatus()).engine_drained);
            const retirement = h.session.retireDrainedSources();
            try t.expect(retirement == .not_started);
            try t.expectEqual(error.DrainRequired, retirement.not_started);
            try t.expect(!h.session.sources_retiring);
            barrier.released.store(true, .release);
            overlapped = true;
        }
        try Harness.wait(&h.render_command);
        try h.render_result;
        h.render_command.store(0, .release);
        _ = try invoked(usize, h.session.controlTick(rt.max_control_drain));
        try h.collect();
        if (overlapped) break;
    }
    h.run.renderer.test_group_release_hook = null;
    const recording_failure = h.storage.recordingFailure();
    const legacy_incomplete = h.run.owner.incomplete;
    try h.finish();
    try t.expect(overlapped);
    try t.expect(legacy_incomplete);
    try t.expectEqual(c.Failure.none, recording_failure);
}

test "public causal exhausted operation budget reports executed once and permits real receipt cleanup" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    const h = try Harness.create(bytes);
    try h.begin(.{ .operations_per_role = 1 });
    const first = h.session.submit(h.run.bank.?, .{ .set_state = .{ .state = authored.source_state } });
    _ = try invoked(music.MusicRequestTicketV1, first);
    const tick_before = h.run.owner.tick;
    const tick = h.session.controlTick(rt.max_control_drain);
    try t.expect(tick == .started);
    _ = try tick.started.engine_result;
    try t.expectEqual(tick_before + 1, h.run.owner.tick);
    try t.expect(tick.started.recording_failure != .none);
    for (0..128) |_| {
        try h.cycle();
        if (h.executed_receipts != 0 and h.run.owner.pending == null) break;
    }
    try t.expect(h.executed_receipts != 0);
    try h.finish();
}

test "public causal bounded Render evidence fails permanently while real audio calls continue" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    const h = try Harness.create(bytes);
    try h.begin(.{});
    const before = h.run.renderer.renderFrame();
    for (0..c.render_lane_cells + 1) |_| try h.renderOne();
    // The real Render witness fills first: its detailed queue_full is
    // intentionally mapped by the existing bridge to producer_failure.
    const recording_failure = h.storage.recordingFailure();
    const bridge_failure = h.storage.render_bridge.failure.load(.acquire);
    try h.renderOne();
    const after = h.run.renderer.renderFrame();
    _ = try invoked(usize, h.session.controlTick(rt.max_control_drain));
    try h.collect();
    try h.finish();
    try t.expectEqual(c.Failure.producer_failure, recording_failure);
    try t.expectEqual(.queue_full, bridge_failure);
    try t.expectEqual(before + (c.render_lane_cells + 2) * 32, after);
}

test "public causal oversized engine-legal Render executes once and preserves baseline audio" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    const h = try Harness.createWithQuantum(bytes, 256);
    const baseline = try Harness.createWithQuantum(bytes, 256);
    try h.begin(.{});
    try baseline.begin(.{});
    const result = oversizedRenderPreservesAudio(h, baseline);
    // Exercise the actual stop, source retirement, producer joins, failed seal,
    // exporter join and owner release even when an assertion fails.
    try h.finish();
    try baseline.finish();
    try result;
}

fn oversizedRenderPreservesAudio(h: *Harness, baseline: *Harness) !void {
    try t.expectEqual(@as(u32, 64), c.max_recordable_render_frames);
    try t.expectEqual(@as(u32, 256), h.storage.header.?.identity.quantum_frames);
    for ([_]*Harness{ h, baseline }) |run|
        _ = try invoked(music.MusicRequestTicketV1, run.session.submit(run.run.bank.?, .{ .set_state = .{ .state = authored.source_state } }));
    for (0..128) |_| {
        try h.cycle();
        try baseline.cycle();
        if (h.executed_receipts != 0 and baseline.executed_receipts != 0 and h.run.owner.pending == null and baseline.run.owner.pending == null) break;
    }
    try t.expect(h.executed_receipts != 0 and baseline.executed_receipts != 0);
    try t.expectEqual(c.Failure.none, h.storage.recordingFailure());
    try t.expectEqual(c.Failure.none, baseline.storage.recordingFailure());
    const before_frame = h.run.renderer.renderFrame();
    const before_call = h.run.renderer.callObservation().sequence;
    const before_ordinal = h.session.render_driver.ordinal;
    try t.expectEqual(before_frame, baseline.run.renderer.renderFrame());

    // Build the same PCM span on an independent, healthy owner using only
    // supported calls, without interleaving any Control or Worker operation.
    const frames = c.max_recordable_render_frames + 1;
    var expected: [frames * 2]f32 = undefined;
    var offset: usize = 0;
    for ([_]u32{ 32, 32, 1 }) |count| {
        const call = try baseline.renderFrames(count);
        try invoked(void, call);
        try t.expectEqual(c.Failure.none, call.started.recording_failure);
        const samples = @as(usize, count) * 2;
        @memcpy(expected[offset..][0..samples], baseline.output[0..samples]);
        offset += samples;
        baseline.serviceAssembler();
    }
    const oversized = try h.renderFrames(frames);
    try t.expect(oversized == .started);
    try oversized.started.engine_result;
    try t.expectEqual(c.Failure.producer_failure, oversized.started.recording_failure);
    try t.expectEqual(before_ordinal + 1, h.session.render_driver.ordinal);
    try t.expectEqual(before_call + 2, h.run.renderer.callObservation().sequence);
    try t.expectEqual(before_frame + frames, h.run.renderer.renderFrame());
    try t.expectEqual(baseline.run.renderer.renderFrame(), h.run.renderer.renderFrame());
    try t.expect(runtime_fixture.peak(&expected) > 0);
    for (expected, h.output[0..expected.len]) |wanted, actual|
        try t.expectEqual(@as(u32, @bitCast(wanted)), @as(u32, @bitCast(actual)));

    const later = try h.renderFrames(32);
    try invoked(void, later);
    try invoked(void, try baseline.renderFrames(32));
    try t.expectEqual(c.Failure.producer_failure, later.started.recording_failure);
    try t.expectEqual(before_frame + frames + 32, h.run.renderer.renderFrame());
    for (baseline.output[0..64], h.output[0..64]) |wanted, actual|
        try t.expectEqual(@as(u32, @bitCast(wanted)), @as(u32, @bitCast(actual)));
    h.storage.failExport();
    try t.expectEqual(c.Failure.producer_failure, h.storage.recordingFailure());
    try t.expect(!(try h.session.status()).complete);
    try t.expectEqual(c.Failure.none, baseline.storage.recordingFailure());
}

test "public causal shared producer failure survives later writer failure" {
    const storage = try a.create(c.Storage);
    defer a.destroy(storage);
    storage.* = .{};
    const capture = try storage.pin.initExclusive(1);
    storage.capture = capture;
    try rt.capture_handoff_control.fail(capture, .producer_failure);
    storage.failExport();
    try t.expectEqual(c.Failure.producer_failure, try rt.capture_handoff_control.failure(capture));
    try t.expectEqual(c.Failure.producer_failure, storage.recordingFailure());
}

test "public causal shared writer failure survives later producer failure" {
    const storage = try a.create(c.Storage);
    defer a.destroy(storage);
    storage.* = .{};
    const capture = try storage.pin.initExclusive(1);
    storage.capture = capture;
    storage.failExport();
    try rt.capture_handoff_control.fail(capture, .producer_failure);
    try t.expectEqual(c.Failure.writer_failure, try rt.capture_handoff_control.failure(capture));
    try t.expectEqual(c.Failure.writer_failure, storage.recordingFailure());
}

test "public causal rejects invalid bounded limits and cleans up never-started capture on its real Worker" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    const h = try Harness.create(bytes);
    const rejected = h.session.begin(.{ .file_bytes = 0 }, 1);
    try t.expect(rejected == .not_started);
    try t.expectEqual(error.InvalidLimits, rejected.not_started);
    try t.expect(h.storage.capture == null and h.run.owner.causal_sink == null);
    try h.finishUnstarted();
}

test "public causal source and role identity rejects wrong bank before consuming ticket" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    const h = try Harness.create(bytes);
    try h.begin(.{});
    var wrong = h.run.bank.?;
    wrong.context += 1;
    const before = h.run.owner.ingress.next_ticket.load(.acquire);
    const rejected = h.session.submit(wrong, .{ .set_state = .{ .state = authored.source_state } });
    try t.expect(rejected == .not_started);
    try t.expectEqual(error.WrongContext, rejected.not_started);
    try t.expectEqual(before, h.run.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(c.Failure.none, h.storage.recordingFailure());
    try h.finish();
}

test "public causal rejects authored next-boundary fallback before attachment and cleans up" {
    const bytes = try authored.build();
    defer a.free(bytes);
    const h = try Harness.create(bytes);
    for (0..100_000) |_| switch (h.session.begin(.{}, 1)) {
        .not_started => |err| {
            if (err == error.DrainRequired) {
                std.Thread.yield() catch {};
                continue;
            }
            try t.expectEqual(error.UnsupportedCapability, err);
            try t.expect(h.storage.capture == null and h.run.owner.causal_sink == null);
            try t.expectEqual(@as(u64, 0), h.run.renderer.renderFrame());
            try h.finishUnstarted();
            return;
        },
        .started => return error.UnsupportedBankWasAdmitted,
    };
    return error.BeginDidNotPark;
}

/// Coordinates a real Render call on its existing owner thread after Control
/// captured its frame. No error, loaded value, or engine effect is injected.
const SupplyRenderCut = struct {
    harness: *Harness,
    stage: music.MusicRuntime.TickStage,
    calls: usize = 0,
    result: anyerror!void = {},
    fn hook(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
        const self: *SupplyRenderCut = @ptrCast(@alignCast(raw));
        if (stage != self.stage or self.calls != 0) return;
        self.calls += 1;
        self.result = self.harness.renderOne();
    }
};

fn expectFailedTick(h: *Harness, outcome: c.Invocation(usize), prior_tick: u64, prior_serial: u64) !void {
    try t.expect(outcome == .started);
    try t.expectError(error.InvalidState, outcome.started.engine_result);
    try t.expectEqual(c.Failure.none, outcome.started.recording_failure);
    try t.expectEqual(prior_tick + 1, h.run.owner.tick);
    try t.expectEqual(prior_serial + 1, h.storage.frontier.tick_serial);
    // Observe the copied producer record before the sole assembler drains it.
    const head = h.storage.control_lane.head.load(.acquire);
    const record = h.storage.control_lane.items[(head - 1) % c.control_lane_cells];
    try t.expect(record == .end and record.end.result == .tick_failed);
    try t.expectEqual(.invalid_state, record.end.result.tick_failed.failure);
    try t.expectEqual(h.run.owner.tick, record.end.result.tick_failed.control_tick);
    try t.expectEqual(h.storage.frontier.tick_serial, record.end.result.tick_failed.frontier_tick_serial);
}

test "public causal cold supply failure exposes original rejection and needs a new ticket" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    const h = try Harness.create(bytes);
    try h.begin(.{});
    const result = coldSupplyFailure(h);
    // A failed assertion still drains and joins the actual producers/exporter.
    try h.finish();
    try result;
}

fn coldSupplyFailure(h: *Harness) !void {
    const ticket = try invoked(music.MusicRequestTicketV1, h.session.submit(h.run.bank.?, .{ .set_state = .{ .state = authored.source_state } }));
    const next_ticket = h.run.owner.ingress.next_ticket.load(.acquire);
    const prior_tick = h.run.owner.tick;
    const prior_serial = h.storage.frontier.tick_serial;
    var cut: SupplyRenderCut = .{ .harness = h, .stage = .before_stream_supply };
    h.run.owner.test_tick_hook = .{ .context = &cut, .call = SupplyRenderCut.hook };
    const outcome = h.session.controlTick(rt.max_control_drain);
    h.run.owner.test_tick_hook = null;
    try cut.result;
    try t.expectEqual(@as(usize, 1), cut.calls);
    try expectFailedTick(h, outcome, prior_tick, prior_serial);
    try t.expectEqual(next_ticket, h.run.owner.ingress.next_ticket.load(.acquire));
    var accepted: usize = 0;
    var rejected: usize = 0;
    while (try invoked(?music.MusicRuntimeReceiptV1, h.session.pollReceipt())) |receipt| {
        try t.expect(std.meta.eql(ticket, receipt.ticket));
        switch (receipt.event) {
            .accepted => accepted += 1,
            .terminal => |terminal| {
                try t.expect(terminal == .rejected);
                try t.expectEqual(.invalid_state, terminal.rejected);
                rejected += 1;
            },
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    try t.expectEqual(@as(usize, 1), rejected);
    // An ordinary later tick does not revive or resubmit the rejected request.
    _ = try invoked(usize, h.session.controlTick(rt.max_control_drain));
    try t.expectEqual(next_ticket, h.run.owner.ingress.next_ticket.load(.acquire));
    try t.expect((try invoked(?music.MusicRuntimeReceiptV1, h.session.pollReceipt())) == null);
    try t.expect(h.run.owner.active_group == null and h.run.owner.pending == null);
    try t.expectEqual(.invalid_state, h.run.owner.last_error.?);
    try h.collect();
    const replacement = try invoked(music.MusicRequestTicketV1, h.session.submit(h.run.bank.?, .{ .set_state = .{ .state = authored.source_state } }));
    try t.expect(replacement.request_id != ticket.request_id);
    for (0..128) |_| {
        try h.cycle();
        if (h.executed_receipts != 0 and h.run.owner.pending == null) break;
    }
    try t.expectEqual(@as(usize, 1), h.executed_receipts);
    try t.expectEqual(c.Failure.none, h.storage.recordingFailure());
}

test "public causal failed active tick preserves accepted PCM without replaying effects" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    const h = try Harness.create(bytes);
    try h.begin(.{});
    const result = activeSupplyFailure(h);
    try h.finish();
    try result;
}

fn activeSupplyFailure(h: *Harness) !void {
    _ = try invoked(music.MusicRequestTicketV1, h.session.submit(h.run.bank.?, .{ .set_state = .{ .state = authored.source_state } }));
    for (0..128) |_| {
        try h.cycle();
        if (h.executed_receipts != 0 and h.run.owner.pending == null) break;
    }
    try t.expectEqual(@as(usize, 1), h.executed_receipts);
    const service = h.run.control.streaming_service.?;
    // Stop asking Worker for new work until actual consumption queues supply.
    for (0..1024) |_| {
        var queued = false;
        for (service.jobs) |*job| queued = queued or job.state.load(.acquire) == .queued;
        if (queued) break;
        try h.renderOne();
        _ = try invoked(usize, h.session.controlTick(rt.max_control_drain));
        try h.collect();
    } else return error.NoQueuedActiveSupply;
    try t.expect(try h.workerOne());
    const completed = for (service.jobs, 0..) |*job, index| {
        if (job.state.load(.acquire) == .completed) break index;
    } else return error.NoCompletedActiveSupply;
    const job = service.jobs[completed];
    const ring = &service.slots[job.handle.index].pcm_ring;
    const produced = ring.produced.load(.acquire);
    const next_ticket = h.run.owner.ingress.next_ticket.load(.acquire);
    const prior_tick = h.run.owner.tick;
    const prior_serial = h.storage.frontier.tick_serial;
    const group = h.run.owner.active_group.?;
    var cut: SupplyRenderCut = .{ .harness = h, .stage = .before_background_supply };
    h.run.owner.test_tick_hook = .{ .context = &cut, .call = SupplyRenderCut.hook };
    const outcome = h.session.controlTick(rt.max_control_drain);
    h.run.owner.test_tick_hook = null;
    try cut.result;
    try t.expectEqual(@as(usize, 1), cut.calls);
    try expectFailedTick(h, outcome, prior_tick, prior_serial);
    try t.expectEqual(produced + job.count, ring.produced.load(.acquire));
    try t.expect(service.jobs[completed].state.load(.acquire) != .completed);
    try t.expect(group.eql(h.run.owner.active_group.?));
    // This is a fresh tick. It cannot accept the already freed job twice.
    _ = try invoked(usize, h.session.controlTick(rt.max_control_drain));
    try t.expectEqual(prior_tick + 2, h.run.owner.tick);
    try t.expectEqual(produced + job.count, ring.produced.load(.acquire));
    try t.expectEqual(next_ticket, h.run.owner.ingress.next_ticket.load(.acquire));
    try h.collect();
    try t.expectEqual(c.Failure.none, h.storage.recordingFailure());
}

const QueueAdmissionProbe = struct {
    emissions: usize = 0,
    invalidations: usize = 0,
    fn emit(raw: *anyopaque, epoch: u64, value: c.format.QueueObservation) void {
        _ = epoch;
        _ = value;
        const self: *QueueAdmissionProbe = @ptrCast(@alignCast(raw));
        self.emissions += 1;
    }
    fn invalidate(raw: *anyopaque) void {
        const self: *QueueAdmissionProbe = @ptrCast(@alignCast(raw));
        self.invalidations += 1;
    }
};

test "public causal queue admission refuses nonfresh state without reset attachment or engine effects" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    const h = try Harness.create(bytes);
    defer h.finishUnstarted() catch @panic("queue admission fixture cleanup failed");
    const owner = h.run.owner;
    const queue = &owner.group_events;
    const fresh = .{
        .head = queue.head.load(.acquire),
        .tail = queue.tail.load(.acquire),
        .lost = queue.lost.load(.acquire),
        .high_water = queue.high_water.load(.acquire),
        .reset_epoch = queue.reset_epoch.load(.acquire),
        .enabled = queue.enabled.load(.acquire),
        .incomplete = queue.incomplete.load(.acquire),
    };
    try t.expectEqual(@as(u64, 0), fresh.head);
    try t.expectEqual(@as(u64, 0), fresh.tail);
    try t.expectEqual(@as(u64, 1), fresh.reset_epoch);
    try owner.requireCausalGroupQueueInitialV1();
    _ = try owner.requireCausalBeginV1();
    var probe: QueueAdmissionProbe = .{};
    const Case = enum { nonzero_empty, nonempty, reset_epoch, disabled, incomplete, lost, already_attached };
    for (std.meta.tags(Case)) |case| {
        // No Render producer has started; the real Worker has no queue access.
        // These explicit fixture states exercise refusal, not replay seeding.
        switch (case) {
            .nonzero_empty => {
                queue.head.store(7, .monotonic);
                queue.tail.store(7, .monotonic);
            },
            .nonempty => queue.head.store(1, .monotonic),
            .reset_epoch => queue.reset_epoch.store(2, .monotonic),
            .disabled => queue.enabled.store(false, .monotonic),
            .incomplete => queue.incomplete.store(true, .monotonic),
            .lost => queue.lost.store(1, .monotonic),
            .already_attached => queue.public_causal_sink = .{ .context = &probe, .epoch = 1, .emit = QueueAdmissionProbe.emit, .invalidate = QueueAdmissionProbe.invalidate },
        }
        // Restore only fixture mutations, after every refusal assertion. Never
        // invoke the engine reset API to make an invalid admission acceptable.
        defer {
            inline for (.{ "head", "tail", "lost", "high_water", "reset_epoch", "enabled", "incomplete" }) |field|
                @field(queue, field).store(@field(fresh, field), .monotonic);
            queue.public_causal_sink = null;
        }
        const before = .{
            .head = queue.head.load(.acquire),
            .tail = queue.tail.load(.acquire),
            .lost = queue.lost.load(.acquire),
            .high_water = queue.high_water.load(.acquire),
            .reset_epoch = queue.reset_epoch.load(.acquire),
            .enabled = queue.enabled.load(.acquire),
            .incomplete = queue.incomplete.load(.acquire),
        };
        const sink_before = queue.public_causal_sink;
        const next_ticket = owner.ingress.next_ticket.load(.acquire);
        const next_command = owner.control.next_sequence.load(.acquire);
        const input_count = owner.input_count;
        const observation_count = owner.observation_count;
        try t.expectError(error.InvalidState, owner.requireCausalGroupQueueInitialV1());
        try t.expectError(error.InvalidState, owner.requireCausalBeginV1());
        for (0..100_000) |_| switch (h.session.begin(.{}, 1)) {
            .not_started => |err| {
                if (err == error.DrainRequired) {
                    std.Thread.yield() catch {};
                    continue;
                }
                try t.expectEqual(error.InvalidState, err);
                break;
            },
            .started => return error.NonfreshQueueWasAdmitted,
        } else return error.BeginDidNotPark;
        inline for (.{ "head", "tail", "lost", "high_water", "reset_epoch", "enabled", "incomplete" }) |field|
            try t.expectEqual(@field(before, field), @field(queue, field).load(.acquire));
        try t.expect(std.meta.eql(sink_before, queue.public_causal_sink));
        try t.expect(h.storage.capture == null and h.storage.header == null);
        try t.expect(owner.causal_sink == null and owner.control.readiness_binding == null and owner.control.control_frontier_binding == null and owner.control.stream_acceptance_binding == null and owner.renderer.render_causal_binding == null);
        try t.expectEqual(c.Phase.initialized, h.session.phase);
        try t.expectEqual(c.Failure.none, h.storage.recordingFailure());
        try t.expectEqual(@as(u64, 0), h.session.control_ordinal);
        try t.expectEqual(@as(u64, 0), owner.tick);
        try t.expectEqual(@as(u64, 0), owner.renderer.renderFrame());
        try t.expectEqual(next_ticket, owner.ingress.next_ticket.load(.acquire));
        try t.expectEqual(next_command, owner.control.next_sequence.load(.acquire));
        try t.expectEqual(input_count, owner.input_count);
        try t.expectEqual(observation_count, owner.observation_count);
        try t.expectEqual(@as(usize, 0), probe.emissions);
        try t.expectEqual(@as(usize, 0), probe.invalidations);
    }
    try owner.requireCausalGroupQueueInitialV1();
    _ = try owner.requireCausalBeginV1();
}

test "public causal claim callbacks keep role ordinals and observed holders" {
    try c.testClaimRoleOrdinalsAndHolders();
}

test "public causal claim callbacks reject foreign thread before private state" {
    try c.testClaimForeignThread();
}

test "public causal claim callbacks fail unsupported operation and saturate" {
    try c.testClaimUnsupportedAndSaturated();
}

const ClaimFailureCase = enum { saturated, foreign_thread };

test "public causal saturated claim token preserves actual PCM and joined cleanup" {
    try claimFailureRun(.saturated);
}

test "public causal foreign claim thread preserves actual PCM and joined cleanup" {
    try claimFailureRun(.foreign_thread);
}

fn claimFailureRun(mode: ClaimFailureCase) !void {
    if (!rt.streaming.stream.supports_causal_claim_tokens) return error.SkipZigTest;
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    const h = try Harness.create(bytes);
    const baseline = try Harness.create(bytes);
    try h.begin(.{});
    try baseline.begin(.{});
    const result = claimFailurePreservesAudio(h, baseline, mode);
    // Assertions never skip the original stop/source retirement/role joins,
    // failed sealing/exporter join and owner release. finish checks closes.
    try h.finish();
    try baseline.finish();
    try result;
}

fn claimFailurePreservesAudio(h: *Harness, baseline: *Harness, mode: ClaimFailureCase) !void {
    for ([_]*Harness{ h, baseline }) |run|
        _ = try invoked(music.MusicRequestTicketV1, run.session.submit(run.run.bank.?, .{ .set_state = .{ .state = authored.source_state } }));
    for (0..128) |_| {
        try h.cycle();
        try baseline.cycle();
        if (h.executed_receipts != 0 and baseline.executed_receipts != 0 and h.run.owner.pending == null and baseline.run.owner.pending == null) break;
    }
    try t.expect(h.executed_receipts != 0 and baseline.executed_receipts != 0);
    try t.expectEqual(@as(u16, 2), h.storage.header.?.identity.rules_version);
    try t.expect(h.session.exclusion_witness.sink.claim_token != null and h.session.exclusion_witness.sink.claim_attempt != null);
    // No Control or Render intervenes before the foreign probe, so its real
    // service pump sees no queued work and cannot call the source provider.
    for ([_]*Harness{ h, baseline }) |run| {
        for (0..rt.streaming.release_profile.job_capacity + 1) |_| {
            const worked = try run.workerOne();
            run.serviceAssembler();
            if (!worked) break;
        } else return error.WorkerDidNotDrainQueuedJobs;
    }
    try t.expectEqual(c.Failure.none, h.storage.recordingFailure());
    try t.expectEqual(c.Failure.none, baseline.storage.recordingFailure());
    const service = h.run.owner.generation.?.service.?;
    for (service.jobs) |*job| try t.expect(job.state.load(.acquire) != .queued);
    const worker_identity = h.session.worker_driver.identity.load(.acquire);
    const control_claims = h.session.control_claim_ordinal;
    const worker_claims = h.session.worker_claim_ordinal;
    const provider_reads = h.reads;
    switch (mode) {
        .saturated => {
            // This flag is consumed by the actual owned Worker after its
            // command acquire. Control never writes the role-private counter.
            h.worker_saturate_claims = true;
            try t.expect(!try h.workerOne());
            try t.expectEqual(std.math.maxInt(u64) >> 2, h.session.worker_claim_ordinal);
        },
        .foreign_thread => {
            const Probe = struct {
                service: *rt.streaming.stream.Service,
                result: anyerror!?u64 = null,
                thread_id: std.Thread.Id = 0,
                fn run(self: *@This()) void {
                    self.thread_id = std.Thread.getCurrentId();
                    self.result = self.service.workerOne();
                }
            };
            var probe: Probe = .{ .service = service };
            const foreign = try std.Thread.spawn(.{}, Probe.run, .{&probe});
            foreign.join();
            try t.expect((try probe.result) == null);
            try t.expect(probe.thread_id != h.session.control_thread and probe.thread_id != worker_identity and
                probe.thread_id != h.session.render_driver.identity.load(.acquire));
            try t.expectEqual(worker_claims, h.session.worker_claim_ordinal);
        },
    }
    const expected_failure: c.Failure = if (mode == .saturated) .event_budget else .invalid_state;
    try t.expectEqual(expected_failure, h.storage.recordingFailure());
    try t.expectEqual(control_claims, h.session.control_claim_ordinal);
    try t.expectEqual(provider_reads, h.reads);
    try t.expect(!service.worker_busy.load(.acquire));
    try t.expectEqual(worker_identity, h.run.owner.worker_thread.?);
    try t.expectEqual(worker_identity, h.session.worker_driver.identity.load(.acquire));
    // The original Worker can still enter and return after either failure.
    try t.expect(!try h.workerOne());
    try t.expectEqual(expected_failure, h.storage.recordingFailure());
    if (mode == .saturated) try t.expectEqual(std.math.maxInt(u64) >> 2, h.session.worker_claim_ordinal);
    var peak: f32 = 0;
    for (0..2) |_| {
        const frame = h.run.renderer.renderFrame();
        const call = h.run.renderer.callObservation().sequence;
        const ordinal = h.session.render_driver.ordinal;
        try t.expectEqual(frame, baseline.run.renderer.renderFrame());
        const rendered = try h.renderFrames(32);
        try t.expect(rendered == .started);
        try rendered.started.engine_result;
        try invoked(void, try baseline.renderFrames(32));
        try t.expectEqual(expected_failure, rendered.started.recording_failure);
        try t.expectEqual(frame + 32, h.run.renderer.renderFrame());
        try t.expectEqual(call + 2, h.run.renderer.callObservation().sequence);
        try t.expectEqual(ordinal + 1, h.session.render_driver.ordinal);
        for (baseline.output[0..64], h.output[0..64]) |wanted, actual|
            try t.expectEqual(@as(u32, @bitCast(wanted)), @as(u32, @bitCast(actual)));
        peak = @max(peak, runtime_fixture.peak(h.output[0..64]));
        h.serviceAssembler();
        baseline.serviceAssembler();
    }
    try t.expect(peak > 0);
    h.storage.failExport();
    try t.expectEqual(expected_failure, h.storage.recordingFailure());
    try t.expect(!(try h.session.status()).complete);
    try t.expectEqual(c.Failure.none, baseline.storage.recordingFailure());
}

test "causal Control-end preference requires an active tick and exact unbound witness" {
    try c.testControlEndPreference(@import("causal_recording_format_test.zig").header(), .predicate);
}
test "causal Control-end preference falls back on empty insufficient or mismatched published prefix" {
    try c.testControlEndPreference(@import("causal_recording_format_test.zig").header(), .no_data);
}
test "causal Control-end preference honors per-call budget and cross-call round-robin fairness" {
    try c.testControlEndPreference(@import("causal_recording_format_test.zig").header(), .fairness_budget);
}
test "causal matching Control-end lookahead cannot manufacture a valid binding" {
    try c.testControlEndPreference(@import("causal_recording_format_test.zig").header(), .invalid_end);
}
test "causal Control-end preference preserves capacity failure before the matching end" {
    try c.testControlEndPreference(@import("causal_recording_format_test.zig").header(), .capacity);
}

test "causal Control-end lookahead crosses the real FIFO wrap without skipping its head" {
    try c.testControlEndPreference(@import("causal_recording_format_test.zig").header(), .ring_wrap);
}
test "causal repeated one-record selections preserve all eight normal lane turns" {
    try c.testControlEndPreference(@import("causal_recording_format_test.zig").header(), .sustained_fairness);
}

test "public partitioned544 operation budget failure preserves real Render and receipt cleanup" {
    if (comptime !c.Validation.partition_compiled) return error.SkipZigTest;
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    const h = try Harness.create(bytes);
    // A genuine public operation limit is the deterministic trigger. No
    // producer facts or ledger counters are manufactured, and this test makes
    // no claim to exhaust the separate partitioned pending quotas in-engine.
    try h.begin(.{ .pending_dependencies = 544, .operations_per_role = 1 });
    try t.expectEqual(@as(u16, 6), h.storage.header.?.recording_profile);
    try t.expectEqual(@as(u32, 544), h.storage.header.?.limits.pending_dependencies);
    try t.expect(h.storage.validator.dependencies.partitioned());
    _ = try invoked(music.MusicRequestTicketV1, h.session.submit(h.run.bank.?, .{ .set_state = .{ .state = authored.source_state } }));
    const tick_before = h.run.owner.tick;
    const tick = h.session.controlTick(rt.max_control_drain);
    try t.expect(tick == .started);
    _ = try tick.started.engine_result;
    try t.expectEqual(tick_before + 1, h.run.owner.tick);
    try t.expect(tick.started.recording_failure != .none);
    const frame_before = h.run.renderer.renderFrame();
    try h.renderOne();
    try t.expectEqual(frame_before + 32, h.run.renderer.renderFrame());
    try t.expect(h.render_invocation == .started);
    try t.expect(h.render_invocation.started.recording_failure != .none);
    for (0..128) |_| {
        try h.cycle();
        if (h.executed_receipts != 0 and h.run.owner.pending == null) break;
    }
    try t.expect(h.executed_receipts != 0);
    try t.expect(h.storage.recordingFailure() != .none);
    try h.finish();
}
