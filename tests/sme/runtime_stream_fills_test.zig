//! Bounded streaming hard-cut fills through ordinary authored TOML, compiler,
//! real file-backed Opus, the public V1 owner and RuntimeOfflineBackend.
//! No compiled metadata, PCM, readiness facts or receipts are fabricated.
const std = @import("std");
const f = @import("sme-runtime-resident-fills-fixture");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const planner = @import("sme-planner");
const opus = @import("sme-opus");
const music = f.music;
const rt = f.audio.runtime;
const t = std.testing;
const a = t.allocator;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
const Options = struct {
    fills: u2 = 2,
    repeated: bool = false,
    long_fill: bool = false,
    long_frames: u64 = 7200,
    rolling: bool = false,
    emergency_fallback: bool = false,
    alternatives: bool = false,
    offbeat_alternative: bool = false,
    sync: f.Sync = .next_bar,
    profile: music.MusicSnapshotProfileV1 = .resident_v1,
};
fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    if (std.mem.indexOf(u8, text.*, old) == null) return error.MissingAuthoredText;
    const changed = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = changed;
}
const Sources = struct {
    reads: usize = 0,
    long: bool = false,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, source: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        if (!std.mem.eql(u8, source.path, "mono.wav")) return error.SourceReadFailed;
        const input = if (self.long) @import("sme-planner-compiler-fixture").meter_wav else f.wav;
        if (input.len > limit) return error.ResourceLimitExceeded;
        self.reads += 1;
        return allocator.dupe(u8, input);
    }
};
fn build(options: Options) ![]u8 {
    if (options.offbeat_alternative and !options.alternatives) return error.InvalidFixtureOptions;
    var text = try f.sourceText(a, .{ .fills = options.fills, .sync = options.sync });
    defer a.free(text);
    try replace(&text, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
    try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
    try replace(&text, "storage=\"streaming\"\nlayers={first=16,count=1}", "storage=\"resident\"\nlayers={first=16,count=1}");
    // Keep the genuine 192000-frame source unchanged. Only authored musical
    // loop/exit coordinates vary; the tempo map still covers the whole asset.
    if (options.long_fill) {
        if (options.long_frames < 7200 or options.long_frames > 192000 or options.long_frames % f.bar_frames != 0) return error.InvalidFixtureOptions;
        const tick = try std.fmt.allocPrint(a, "tick={d}", .{options.long_frames / 5});
        defer a.free(tick);
        try replace(&text, "tick=480", tick);
        const end_tick = try std.fmt.allocPrint(a, "\nend_tick={d}\n", .{options.long_frames / 5});
        defer a.free(end_tick);
        try replace(&text, end_tick, "\nend_tick=38400\n");
        const loop = try std.fmt.allocPrint(a, "loop_end={d}\nlayers={{first=", .{options.long_frames});
        defer a.free(loop);
        try replace(&text, "layers={first=", loop);
    }
    if (options.emergency_fallback) {
        // A real resident leaf already exists for SFX. Author its emergency
        // role and the fill edge before compilation; never edit loaded tables.
        try replace(&text, "id=\"fill-a\"\ntheme=", "id=\"fill-a\"\nfallback_segment=\"sfx-asset\"\ntheme=");
        try replace(&text, "id=\"sfx-asset\"\ntheme=", "id=\"sfx-asset\"\nemergency=true\ntheme=");
    }
    if (options.repeated) try replace(&text, "id=\"b-step\"\nsegment=\"fill-b\"\nentry=\"fill-b-entry\"\nexit=\"fill-b-exit\"", "id=\"b-step\"\nsegment=\"fill-a\"\nentry=\"fill-a-entry\"\nexit=\"fill-a-exit\"");
    if (options.alternatives) {
        try replace(&text, "paths={first=0,count=3}", "paths={first=0,count=5}");
        // Two extra matching candidates. The alias shares every exact window;
        // the losing fill-b candidate owns four additional windows, not a target
        // duplicate. Continuation paths from other sources must stay excluded.
        const paths =
            \\[[transition_paths]]
            \\id="same-fill-alias"
            \\transition="to-target"
            \\source_exit="source-exit"
            \\target_entry="target-entry"
            \\fill="one-fill"
            \\authored_rank=1
            \\handoff="hard_cut"
            \\[[transition_paths]]
            \\id="losing-fill-b"
            \\transition="to-target"
            \\source_exit="source-exit"
            \\target_entry="target-entry"
            \\fill="alternate-b"
            \\authored_rank=2
            \\handoff="hard_cut"
            \\[[fills]]
            \\id="alternate-b"
            \\source_exit="source-exit"
            \\target_entry="target-entry"
            \\steps={first=1,count=1}
            \\[[fills]]
            \\id="zero-fills"
        ;
        try replace(&text, "[[fills]]\nid=\"zero-fills\"", paths);
    }
    if (options.offbeat_alternative) {
        // Ordinary authoring adds a real mid-bar exit only to the fill-b
        // alternative. The next-bar rule can never choose that cue on this
        // looping source; its media remain healthy and independently decoded.
        try replace(&text, "cues={first=0,count=2}", "cues={first=0,count=3}");
        try replace(&text, "cues={first=2,count=2}", "cues={first=3,count=2}");
        try replace(&text, "cues={first=4,count=2}", "cues={first=5,count=2}");
        try replace(&text, "cues={first=6,count=2}", "cues={first=7,count=2}");
        try replace(&text, "cues={first=8,count=1}", "cues={first=9,count=1}");
        try replace(&text, "[[segments]]\nid=\"fill-a\"", "[[cues]]\nid=\"source-mid-exit\"\nsegment=\"source\"\nkind=\"exit\"\ntick=240\n[[segments]]\nid=\"fill-a\"");
        try replace(&text, "id=\"losing-fill-b\"\ntransition=\"to-target\"\nsource_exit=\"source-exit\"", "id=\"losing-fill-b\"\ntransition=\"to-target\"\nsource_exit=\"source-mid-exit\"");
        try replace(&text, "id=\"alternate-b\"\nsource_exit=\"source-exit\"", "id=\"alternate-b\"\nsource_exit=\"source-mid-exit\"");
    }
    var sources: Sources = .{ .long = options.long_fill };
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
    try t.expectEqual(@as(usize, 2), sources.reads);
    try t.expectEqual(bank.schema.Storage.streaming, loaded.tables.sounds[0].storage);
    try t.expectEqual(bank.schema.CodecKind.ogg_opus, loaded.tables.codecs[loaded.tables.sounds[0].codec].kind);
    try t.expectEqual(bank.schema.Storage.resident, loaded.tables.sounds[1].storage);
    for (loaded.tables.segments[0..4]) |segment| {
        try t.expectEqual(bank.schema.Storage.streaming, segment.storage);
        try t.expectEqual(if (options.long_fill) @as(u64, 192000) else f.bar_frames, segment.frames);
        try t.expectEqual(@as(u32, 4), segment.layers.count);
    }
    a.free(result.report.storage_decisions);
    return result.bytes;
}
const ReadBarrier = struct {
    request_id: u64,
    layer_id: ?u64 = null,
    min_ordinal: u64 = 0,
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
};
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

const Files = struct {
    run: *f.Run,
    temporary: std.testing.TmpDir,
    bytes: []u8,
    bank_hash: [32]u8,
    sound_id: u64,
    hash: [32]u8,
    length: u64,
    file: ?std.Io.File = null,
    opens: usize = 0,
    reads: usize = 0,
    closes: usize = 0,
    wrong_owner: bool = false,
    worker: ?*PersistentWorker = null,
    read_barrier: ?*ReadBarrier = null,
    read_failure: ?struct { request_id: u64, layer_id: u64, min_ordinal: u64 = 0 } = null,
    failed_reads: usize = 0,
    fn create(options: Options) !*Files {
        const bytes = try build(options);
        errdefer a.free(bytes);
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        const sound = loaded.tables.sounds[0];
        const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 32, .snapshot_profile = options.profile, .streamed_fill_mode = if (options.rolling) .rolling_high_watermark else .full_span });
        errdefer run.finish() catch unreachable;
        const self = try a.create(Files);
        self.* = .{ .run = run, .temporary = std.testing.tmpDir(.{}), .bytes = bytes, .bank_hash = loaded.content_hash, .sound_id = sound.key.id, .hash = sound.audio_hash, .length = sound.blob_length };
        errdefer {
            self.temporary.cleanup();
            a.destroy(self);
        }
        try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = "music.opus", .data = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)] });
        return self;
    }
    fn threaded(options: Options) !*Files {
        const self = try create(options);
        errdefer self.finish() catch unreachable;
        self.worker = try PersistentWorker.create(self.run.owner);
        return self;
    }
    fn workerOnly(self: *Files) music.MusicSourceProviderV1.Error!void {
        if (!self.run.owner.worker_guard.load(.acquire) or self.run.owner.control_guard.load(.acquire)) {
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
        if (self.read_barrier) |barrier| {
            for (self.run.owner.owned_streaming.?.jobs) |job| {
                if (job.state.load(.acquire) != .running or job.descriptor.group != barrier.request_id or job.ordinal < barrier.min_ordinal) continue;
                if (barrier.layer_id) |layer| if (job.descriptor.layer != layer) continue;
                if (!barrier.entered.swap(true, .acq_rel)) while (!barrier.release.load(.acquire)) std.atomic.spinLoopHint();
                break;
            }
        }
        // Fail only the genuine running decode job selected by this test.
        // Other candidate/source windows can share this same file and asset.
        if (self.read_failure) |failure| {
            for (self.run.owner.owned_streaming.?.jobs) |job| {
                if (job.state.load(.acquire) != .running or job.descriptor.group != failure.request_id or job.descriptor.layer != failure.layer_id or job.ordinal < failure.min_ordinal) continue;
                self.failed_reads += 1;
                return error.SourceReadFailed;
            }
        }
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
    fn workerOne(self: *Files) !bool {
        if (self.worker) |worker| return worker.one();
        return self.run.owner.workerOneV1();
    }
    fn load(self: *Files) !void {
        const ticket = try self.run.owner.loadBankWithSources(self.bytes, .{ .context = self, .open = open, .read_at = read, .close = close });
        try t.expect(try self.workerOne());
        const loaded = try self.run.owner.pollLoad(ticket);
        try t.expect(loaded == .ready);
        self.run.bank = loaded.ready.bank;
        try self.run.owner.acknowledgeLoad(ticket);
        try t.expectEqual(@as(usize, 1), self.opens);
    }
    fn finish(self: *Files) !void {
        try self.run.owner.shutdown();
        // Bound by finite Service and scheduler capacities; retain provider
        // context through real Worker cancellation, close and quiescence.
        for (0..rt.streaming.release_profile.max_streams + 8) |_| {
            try self.run.pump();
            try workerDrain(self);
            a.free(try self.run.render(256));
            try self.run.pump();
            const report = self.run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            if (self.worker) |worker| worker.destroy();
            try t.expectEqual(@as(u64, 0), report.sample_leases);
            try t.expectEqual(@as(u64, 0), report.live_instances);
            try t.expectEqual(self.opens, self.closes);
            try t.expect(self.file == null and !self.wrong_owner);
            a.destroy(self.run.renderer);
            a.destroy(self.run.control);
            a.destroy(self.run);
            self.temporary.cleanup();
            a.free(self.bytes);
            a.destroy(self);
            return;
        }
        return error.DrainPending;
    }
};
fn workerDrain(files: *Files) !void {
    for (0..rt.streaming.release_profile.job_capacity + 1) |_| if (!try files.workerOne()) return;
    return error.WorkerQueueDidNotDrain;
}
fn step(files: *Files, frames: u32) !void {
    try workerDrain(files);
    try files.run.pump();
    a.free(try files.run.render(frames));
    try files.run.pump();
}
fn renderTo(files: *Files, end: u64) !void {
    const run = files.run;
    if (end < run.renderer.renderFrame() or (end - run.renderer.renderFrame()) % 32 != 0) return error.InvalidFixtureFrame;
    while (run.renderer.renderFrame() < end) try step(files, @intCast(@min(@as(u64, 256), end - run.renderer.renderFrame())));
}
fn oneTerminal(run: *f.Run, ticket: Ticket) !Terminal {
    var accepted: usize = 0;
    var terminal: ?Terminal = null;
    while (try run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqual(ticket, receipt.ticket);
        if (receipt.event == .accepted) accepted += 1 else {
            try t.expect(terminal == null);
            terminal = receipt.event.terminal;
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    return terminal orelse error.MissingTerminal;
}
fn expectPair(run: *f.Run, original: Ticket, interruption: Ticket, original_executed: bool) !void {
    var accepted = [_]usize{ 0, 0 };
    var terminal = [_]usize{ 0, 0 };
    while (try run.owner.pollReceiptV1()) |receipt| {
        const index: usize = if (std.meta.eql(receipt.ticket, original)) 0 else 1;
        if (index == 1) try t.expectEqual(interruption, receipt.ticket);
        if (receipt.event == .accepted) accepted[index] += 1 else {
            terminal[index] += 1;
            if (index == 0 and !original_executed) {
                try t.expect(receipt.event.terminal == .rejected);
                try t.expectEqual(.cancelled, receipt.event.terminal.rejected);
            } else try t.expect(receipt.event.terminal == .executed);
        }
    }
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &accepted);
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &terminal);
}
fn preparedGroups(run: *f.Run) usize {
    var count: usize = 0;
    for (run.control.prepared_groups) |group| count += @intFromBool(group.occupied);
    return count;
}
fn activeWindows(run: *f.Run, request_id: u64) usize {
    var count: usize = 0;
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        count += @intFromBool(window.request_id == request_id and !window.retiring);
    };
    return count;
}
const Start = struct { frame: u64, reference: [128]f32 };
fn begin(files: *Files) !Start {
    try files.load();
    const run = files.run;
    const ticket = try run.owner.start(run.bank.?, f.state_source);
    try run.pump();
    try workerDrain(files);
    try run.pump();
    const before = run.renderer.renderFrame();
    const pcm = try run.render(512);
    defer a.free(pcm);
    try run.pump();
    const result = try oneTerminal(run, ticket);
    try t.expect(result == .executed);
    const start = result.executed.effective_frame;
    try t.expect(start >= before and start + 64 <= before + 512);
    var answer: Start = .{ .frame = start, .reference = undefined };
    @memcpy(&answer.reference, pcm[@intCast((start - before) * 2)..][0..128]);
    try t.expect(f.peak(&answer.reference) > 0.001);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try f.clearReceipts(run);
    // Fill real source rings before tests intentionally hold their Worker.
    for (0..8) |_| {
        try workerDrain(files);
        try run.pump();
    }
    return answer;
}
fn waitPrepared(files: *Files) !void {
    const run = files.run;
    for (0..16) |_| {
        if (run.owner.pending != null) return;
        try workerDrain(files);
        try run.pump();
        // Publication is a Control fact. Return before the next Render gate
        // can acquire that block, including when Worker PCM sufficed directly.
        if (run.owner.pending != null) return;
        a.free(try run.render(32));
        try run.pump();
        if (run.owner.pending != null) return;
    }
    return error.NoPreparedTransition;
}
fn prepare(files: *Files) !Ticket {
    const ticket = try files.run.owner.submitV1(files.run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try files.run.pump();
    try waitPrepared(files);
    return ticket;
}
fn blockRead(files: *Files, barrier: *ReadBarrier) !void {
    files.read_barrier = barrier;
    const worker = files.worker.?;
    for (0..rt.streaming.release_profile.job_capacity + 1) |_| {
        worker.begin();
        while (!barrier.entered.load(.acquire) and worker.state.load(.acquire) != .done) std.atomic.spinLoopHint();
        if (barrier.entered.load(.acquire)) return;
        _ = try worker.finish();
    }
    return error.MissingRealProviderRead;
}
fn releaseRead(files: *Files, barrier: *ReadBarrier) !void {
    barrier.release.store(true, .release);
    _ = try files.worker.?.finish();
    files.read_barrier = null;
}
fn sfxCursor(run: *f.Run, instance: rt.InstanceHandle) !f32 {
    for (run.renderer.voices) |voice| if (voice.active and voice.instance.eql(instance)) return run.renderer.mixer.voices[voice.handle.index].cursor;
    return error.StaleInstance;
}
fn expectWindowsBound(run: *f.Run, request_id: u64, expected: usize) !void {
    var count: usize = 0;
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.request_id != request_id or window.retiring) continue;
        const group = window.group orelse return error.UnboundSelectedWindow;
        try t.expect(run.control.prepared_groups[group.index].occupied);
        try t.expectEqual(group.generation, run.control.prepared_groups[group.index].generation);
        const source = try run.owner.owned_streaming.?.renderSource(window.binding.handle);
        if (window.binding.segment == f.segments[1].value() or window.binding.segment == f.segments[2].value()) {
            // Publication requires the entire real fill span to have crossed
            // Render's visibility gate before any of its samples are consumed.
            try t.expectEqual(@as(u64, 0), source.ring.consumed.load(.acquire));
            try t.expect(source.ring.renderProduced() >= f.bar_frames);
        } else try t.expect(source.ready(window.binding.source_cursor, 0));
        count += 1;
    };
    try t.expectEqual(expected, count);
}

fn expectPhaseLayers(run: *f.Run, phase: music.PhaseReceipt, segment: music.SegmentId) !void {
    return expectPhaseGroupLayers(run, phase, segment, null);
}
fn expectPhaseGroupLayers(run: *f.Run, phase: music.PhaseReceipt, segment: music.SegmentId, group: ?rt.GroupHandle) !void {
    var count: usize = 0;
    for (run.owner.scheduleRecords()) |entry| {
        if (entry != .event) continue;
        const event = entry.event;
        if (event.kind != .layer or event.plan_id != phase.token.plan_id.value() or event.phase_id != phase.token.phase_id.value() or event.source_segment != segment.value()) continue;
        if (group) |owned| if (event.group != owned.generation) continue;
        try t.expectEqual(phase.effective_frame, event.executed_frame);
        try t.expectEqual(phase.effective_frame, event.planned_frame);
        try t.expectEqual(@as(u64, 0), event.cursor);
        try t.expectEqual(.success, event.result);
        count += 1;
    }
    try t.expectEqual(@as(usize, 4), count);
}
fn expectDrainedRequest(files: *Files, request_id: u64) !void {
    for (0..16) |_| {
        if (files.run.owner.generation.?.requestWindowCount(request_id) == 0) return;
        try step(files, 32);
    }
    return error.RequestWindowsStillOwned;
}

test "authored Opus one and two streamed fills execute exact PCM and target-only commitment" {
    for ([_]u2{ 1, 2 }) |fills| for ([_]f.Sync{ .next_bar, .authored_exit_cue }) |sync| {
        const files = try Files.create(.{ .fills = fills, .sync = sync });
        defer files.finish() catch unreachable;
        const initial = try begin(files);
        const run = files.run;
        const ticket = try prepare(files);
        try t.expectEqual(@as(usize, fills) + 2, preparedGroups(run));
        try expectWindowsBound(run, ticket.request_id, (@as(usize, fills) + 1) * 4);
        const execution = run.owner.pending.?.transition.?;
        try t.expectEqual(@as(u16, fills) + 1, execution.cursor.phases.count);
        var frames: [3]u64 = undefined;
        for (execution.cursor.phases.slice(), 0..) |phase, i| {
            frames[i] = phase.execute_frame;
            try t.expectEqual(initial.frame + f.bar_frames * (i + 1), phase.execute_frame);
        }
        // A different segment at route index one is occurrence zero. Only
        // repetition of the same segment/cue increments the window occurrence.
        for (run.owner.generation.?.windows) |entry| if (entry) |window| {
            if (window.request_id == ticket.request_id) try t.expectEqual(@as(u16, 0), window.binding.occurrence);
        };
        var last: ?music.PhaseReceipt = null;
        for (0..@as(usize, fills) + 1) |i| {
            try renderTo(files, frames[i]);
            try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
            try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
            const reads = files.reads;
            const pcm = try run.render(64);
            defer a.free(pcm);
            try t.expectEqual(reads, files.reads);
            const segment: usize = if (i < fills) i + 1 else 3;
            const ratio = std.math.pow(f32, 10, (f.gains_db[segment] - f.gains_db[0]) / 20);
            for (initial.reference, pcm) |before, after| try t.expectApproxEqAbs(before * ratio, after, 0.0001);
            // Actual target samples alone do not commit Control state.
            try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
            try run.pump();
            const phase = (try run.owner.pollPhaseReceiptV1()).?;
            try t.expectEqual(.executed, phase.outcome);
            try t.expectEqual(frames[i], phase.effective_frame);
            try expectPhaseLayers(run, phase, f.segments[segment]);
            try t.expectEqual(f.segments[segment], (try run.owner.snapshotV1()).rendering_segment);
            try t.expectEqual(if (i < fills) f.state_source else f.state_target, (try run.owner.snapshotV1()).committed_state);
            try t.expectEqual(if (i < fills) f.segments[0] else f.segments[3], (try run.owner.snapshotV1()).committed_segment);
            if (last) |prior| {
                try t.expectEqual(prior.token.plan_id, phase.token.plan_id);
                try t.expect(phase.token.phase_id.value() > prior.token.phase_id.value());
            }
            last = phase;
            try t.expectEqual(@as(usize, 4), run.renderer.activeVoiceCount());
        }
        const terminal = try oneTerminal(run, ticket);
        try t.expect(terminal == .executed);
        try t.expectEqual(last.?, terminal.executed);
        for (0..8) |_| try step(files, 32);
        try t.expectEqual(@as(usize, 1), preparedGroups(run));
        try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
        try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
    };
}

test "authored repeated streamed fill owns separate decoders windows groups and decoded PCM" {
    const files = try Files.create(.{ .repeated = true });
    defer files.finish() catch unreachable;
    const initial = try begin(files);
    const run = files.run;
    const ticket = try prepare(files);
    const execution = run.owner.pending.?.transition.?;
    try t.expectEqual(@as(u32, 16), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try expectWindowsBound(run, ticket.request_id, 12);
    var first: [4]rt.streaming.Handle = undefined;
    var second: [4]rt.streaming.Handle = undefined;
    var first_count: usize = 0;
    var second_count: usize = 0;
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.request_id != ticket.request_id or window.binding.segment != f.segments[1].value()) continue;
        try t.expectEqual(@as(u64, 0), window.binding.source_cursor);
        try t.expectEqual(try bank.schema.music.hashName("fill-a-entry"), window.binding.cue);
        if (window.binding.occurrence == 0) {
            try t.expect(window.group.?.eql(execution.groups[0].?));
            first[first_count] = window.binding.handle;
            first_count += 1;
        } else {
            try t.expectEqual(@as(u16, 1), window.binding.occurrence);
            try t.expect(window.group.?.eql(execution.groups[1].?));
            second[second_count] = window.binding.handle;
            second_count += 1;
        }
    };
    try t.expectEqual(@as(usize, 4), first_count);
    try t.expectEqual(@as(usize, 4), second_count);
    for (first) |x| for (second) |y| try t.expect(!std.meta.eql(x, y));
    const frames = [_]u64{ execution.cursor.phases.items[0].execute_frame, execution.cursor.phases.items[1].execute_frame, execution.cursor.phases.items[2].execute_frame };
    var first_pcm: [128]f32 = undefined;
    for (frames, 0..) |frame, i| {
        try renderTo(files, frame);
        const pcm = try run.render(64);
        defer a.free(pcm);
        const segment: usize = if (i < 2) 1 else 3;
        const ratio = std.math.pow(f32, 10, (f.gains_db[segment] - f.gains_db[0]) / 20);
        for (initial.reference, pcm) |before, after| try t.expectApproxEqAbs(before * ratio, after, 0.0001);
        if (i == 0) @memcpy(&first_pcm, pcm) else if (i == 1) for (first_pcm, pcm) |before, after| try t.expectApproxEqAbs(before, after, 0.00001);
        try run.pump();
        if (i < 2) try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    }
    try t.expect((try oneTerminal(run, ticket)) == .executed);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    for (0..8) |_| try step(files, 32);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
}

test "matching streamed alternative routes deduplicate exact windows and retire every unused candidate" {
    const files = try Files.create(.{ .fills = 1, .alternatives = true });
    defer files.finish() catch unreachable;
    _ = try begin(files);
    const run = files.run;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    // Four each for fill-a, fill-b and target. Neither the alias nor unrelated
    // continuation source paths may open duplicate request windows.
    try t.expectEqual(@as(usize, 12), activeWindows(run, ticket.request_id));
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    try waitPrepared(files);
    try expectWindowsBound(run, ticket.request_id, 8);
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.request_id == ticket.request_id and window.binding.segment == f.segments[2].value()) try t.expect(window.retiring);
    };
    const execution = run.owner.pending.?.transition.?;
    try t.expectEqual(f.segments[1].value(), execution.cursor.phases.items[0].segment);
    const target = execution.cursor.phases.items[1].execute_frame;
    try renderTo(files, target + 64);
    try t.expect((try oneTerminal(run, ticket)) == .executed);
    for (0..8) |_| try step(files, 32);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(u16, rt.streaming.release_profile.max_streams - 4), run.owner.owned_streaming.?.free_stream_count);
}

// Control accepts genuine Worker outcomes under the same global batch-ID
// allocator as music schedules. Prove exactly which newly appended facts spent
// those IDs; a stationary global counter would reject legitimate stream supply.
const BatchWitness = struct {
    first_batch: u64,
    input_base: u64,
    input_count: usize,
    observation_base: u64,
    observation_count: usize,
    fn complete(run: *f.Run) !void {
        try t.expect(!run.owner.incomplete and !run.owner.trace_counter_exhausted);
        try t.expectEqual(@as(u64, 0), run.owner.input_lost);
        try t.expectEqual(@as(u64, 0), run.owner.observation_lost);
        try t.expectEqual(@as(u64, 0), run.control.stream_input_overflow);
    }
    fn capture(run: *f.Run) !BatchWitness {
        try complete(run);
        return .{
            .first_batch = run.control.scheduled.next_batch_id,
            .input_base = run.owner.input_base,
            .input_count = run.owner.replayInputs().len,
            .observation_base = run.owner.observation_base,
            .observation_count = run.owner.scheduleRecords().len,
        };
    }
    fn expectOnlyWorkerBatches(self: BatchWitness, run: *f.Run, request: u64) !void {
        try complete(run);
        // No consumption, truncation or frame-based filtering can omit a fact
        // from these exact newly appended ordinal ranges.
        try t.expectEqual(self.input_base, run.owner.input_base);
        try t.expectEqual(self.observation_base, run.owner.observation_base);
        const inputs = run.owner.replayInputs();
        const records = run.owner.scheduleRecords();
        try t.expect(inputs.len >= self.input_count and records.len >= self.observation_count);
        var workers: u64 = 0;
        for (inputs[self.input_count..], self.input_count..) |input, index| {
            try input.validate();
            switch (input.payload) {
                .worker => |worker| {
                    // One real acceptance spends one batch ID, including a
                    // failed/cancelled outcome with no PCM visibility payload.
                    for (inputs[0..index]) |prior| if (prior.payload == .worker) {
                        try t.expect(prior.payload.worker.job != worker.job or prior.payload.worker.generation != worker.generation);
                    };
                    workers += 1;
                },
                .admission => |admission| {
                    try t.expectEqual(.stream_visibility, admission.kind);
                    try t.expect(admission.batch_id < run.control.scheduled.next_batch_id);
                },
                else => {},
            }
        }
        try t.expectEqual(self.first_batch + workers, run.control.scheduled.next_batch_id);
        // These scheduler slots retain the last actual immutable block even
        // after release. Stream visibility uses separate Service publications.
        for (run.control.scheduled.slots) |slot| if (slot.generation != 0) {
            try t.expect(slot.block.id < self.first_batch);
        };
        for (run.control.scheduled.intents) |intent| if (intent.generation != 0) {
            try t.expect(intent.batch_id < self.first_batch);
        };
        for (records[self.observation_count..]) |record| {
            try record.validate();
            if (record != .event or record.event.request_id != request) continue;
            switch (record.event.kind) {
                .published, .acquired, .executed, .partially_executed => return error.UnexpectedMusicPublication,
                else => {},
            }
        }
    }
};

test "real required fill stem read barrier preserves source and SFX without partial group publication" {
    const files = try Files.threaded(.{});
    defer files.finish() catch unreachable;
    _ = try begin(files);
    const run = files.run;
    const instance = try f.startSfx(run);
    try step(files, 32);
    const source = run.owner.active_group.?;
    const source_cursor = (try run.control.musicVoiceObservation(source)).cursor;
    const sfx_before = try sfxCursor(run, instance);
    const groups_before = run.control.next_group_generation;
    const batches_before = try BatchWitness.capture(run);
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    var barrier: ReadBarrier = .{ .request_id = ticket.request_id, .layer_id = try bank.schema.music.hashName("fill-a-layer-3") };
    try blockRead(files, &barrier);
    var released = false;
    defer if (!released) releaseRead(files, &barrier) catch unreachable;
    try t.expect(run.owner.worker_guard.load(.acquire));
    // Acquire the earlier real completed stems while the required fourth stem
    // stays blocked in its actual provider read on the persistent Worker.
    try run.pump();
    const pcm = try run.render(256);
    defer a.free(pcm);
    try run.pump();
    try t.expect(f.peak(pcm) > 0.001);
    try t.expectEqual(source, run.owner.active_group.?);
    try t.expect((try run.control.musicVoiceObservation(source)).cursor > source_cursor);
    try t.expect((try sfxCursor(run, instance)) > sfx_before);
    try t.expectEqual(groups_before, run.control.next_group_generation);
    try batches_before.expectOnlyWorkerBatches(run, ticket.request_id);
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    try t.expect(run.owner.pending == null);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try releaseRead(files, &barrier);
    released = true;
    try waitPrepared(files);
    try expectWindowsBound(run, ticket.request_id, 12);
    const target = run.owner.pending.?.transition.?.cursor.phases.items[2].execute_frame;
    try renderTo(files, target + 64);
    try t.expect((try oneTerminal(run, ticket)) == .executed);
    try t.expect(run.control.desired[instance.index].active);
    try t.expectEqual(@as(usize, 5), run.renderer.activeVoiceCount());
}

const CancelPoint = enum { before_acquire, after_acquire, first_fill, second_fill, target_before_collection };
test "streamed route stop respects unacquired acquired fill and executed target facts exactly once" {
    for (std.enums.values(CancelPoint)) |point| {
        const files = try Files.create(.{});
        defer files.finish() catch unreachable;
        _ = try begin(files);
        const run = files.run;
        const instance = try f.startSfx(run);
        try step(files, 32);
        const ticket = try prepare(files);
        const pending = run.owner.pending.?;
        const frames = [_]u64{ pending.transition.?.cursor.phases.items[0].execute_frame, pending.transition.?.cursor.phases.items[1].execute_frame, pending.transition.?.cursor.phases.items[2].execute_frame };
        switch (point) {
            .before_acquire => try t.expect((try run.control.scheduleAdmission(pending.block)) == null),
            .after_acquire => {
                try step(files, 32);
                try t.expect((try run.control.scheduleAdmission(pending.block)) != null);
            },
            .first_fill => try renderTo(files, frames[0] + 64),
            .second_fill => try renderTo(files, frames[1] + 64),
            .target_before_collection => {
                try renderTo(files, frames[2]);
                a.free(try run.render(64));
                try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
            },
        }
        const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
        try run.pump();
        for (0..12) |_| try step(files, 32);
        try expectPair(run, ticket, stop, point == .target_before_collection);
        try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
        try renderTo(files, @max(run.renderer.renderFrame(), frames[2] + 512));
        try t.expect(run.owner.active_group == null);
        try t.expectEqual(if (point == .target_before_collection) f.state_target else f.state_source, (try run.owner.snapshotV1()).committed_state);
        try t.expectEqual(@as(usize, 0), preparedGroups(run));
        try expectDrainedRequest(files, ticket.request_id);
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
        try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
        try t.expect(run.control.desired[instance.index].active);
        try t.expect((try run.owner.pollReceiptV1()) == null);
        try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
    }
}

fn preparationFails(files: *Files, expected: anyerror) !void {
    for (0..16) |_| {
        try workerDrain(files);
        files.run.pump() catch |err| {
            try t.expectEqual(expected, err);
            return;
        };
        a.free(try files.run.render(32));
    }
    return error.MissingPreparationFailure;
}

test "partial real Service capacity failure retires only the new fill request and preserves source" {
    const files = try Files.create(.{});
    defer files.finish() catch unreachable;
    _ = try begin(files);
    const run = files.run;
    const old = run.owner.active_group.?;
    const service = run.owner.owned_streaming.?;
    var held: [rt.streaming.release_profile.max_streams]rt.streaming.Handle = undefined;
    var count: usize = 0;
    defer for (held[0..count]) |handle| {
        service.cancel(handle) catch unreachable;
        service.close(handle) catch unreachable;
    };
    while (service.free_stream_count > 2) : (count += 1) {
        held[count] = try service.open(try run.owner.generation.?.streamAsset(0), .{ .generation = run.bank.?.asset_generation, .transport_epoch = (try run.owner.snapshotV1()).transport_epoch, .group = 8000 + count, .layer = 9000 + count, .start_cursor = 0, .loop = .{ .start = 0, .end = f.bar_frames }, .deadline_frame = run.renderer.renderFrame() + 128, .priority = .imminent_target_fill });
    }
    const batches = run.control.scheduled.next_batch_id;
    const groups = run.control.next_group_generation;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try preparationFails(files, error.StreamCapacity);
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .rejected);
    try t.expectEqual(.resource_limit, terminal.rejected);
    try expectDrainedRequest(files, ticket.request_id);
    try t.expectEqual(@as(u16, 2), service.free_stream_count);
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expectEqual(batches, run.control.scheduled.next_batch_id);
    try t.expectEqual(groups, run.control.next_group_generation);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    for (held[0..count]) |handle| try t.expect((try service.renderSource(handle)).validate());
    try step(files, 256);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(usize, 4), run.renderer.activeVoiceCount());
}

test "real partial destination group voice reservation failure publishes no fill and returns its windows" {
    const files = try Files.create(.{});
    defer files.finish() catch unreachable;
    _ = try begin(files);
    const run = files.run;
    const old = run.owner.active_group.?;
    const lease = try run.owner.acquireSound(@enumFromInt(run.bank.?.asset_generation), f.sound_sfx);
    defer lease.release();
    var held: [54]rt.GroupHandle = undefined;
    var count: usize = 0;
    defer for (held[0..count]) |handle| run.control.releaseMusicGroup(handle) catch unreachable;
    // The genuine source reserves four of 64 real voices. Reserve another 54
    // using real resident SFX owners: one four-stem fill can prepare, the next
    // cannot. These unsubmitted groups never fake scheduler execution.
    for (&held, 0..) |*handle, i| {
        handle.* = try run.control.prepareMusicGroup(.{ .segment = 20_000 + i, .generation = run.bank.?.asset_generation, .layout = rt.channel_layout.mono, .segment_frames = f.bar_frames, .layers = &.{.{ .owner = lease.owner, .layout = rt.channel_layout.mono, .generation = run.bank.?.asset_generation }} }, run.renderer.mixer.output_layout, 48000);
        count += 1;
    }
    const groups = run.control.next_group_generation;
    const batches = try BatchWitness.capture(run);
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try preparationFails(files, error.VoiceBudgetExceeded);
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .rejected);
    try t.expectEqual(.voice_budget_exceeded, terminal.rejected);
    try t.expectEqual(groups + 1, run.control.next_group_generation);
    try batches.expectOnlyWorkerBatches(run, ticket.request_id);
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try expectDrainedRequest(files, ticket.request_id);
    for (0..8) |_| try step(files, 32);
    try t.expectEqual(count + 1, preparedGroups(run));
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
}

const SchedulerPressure = struct {
    blocks: [rt.scheduler.block_capacity]rt.scheduler.Handle = undefined,
    count: usize = 0,
    fn acquire(self: *SchedulerPressure, run: *f.Run) !void {
        const status = try run.owner.snapshotV1();
        for (&self.blocks, 0..) |*block, i| {
            const frame: u64 = 100_000 + i;
            const command: rt.ScheduledCommand = .{
                .identity = .{ .command_id = i + 1, .token = .{ .context = @enumFromInt(status.context), .transport_epoch = @enumFromInt(status.transport_epoch), .asset_generation = @enumFromInt(run.bank.?.asset_generation), .plan_id = @enumFromInt(run.owner.next_plan_id - 1), .plan_epoch = @enumFromInt(2), .phase_id = @enumFromInt(i + 1) }, .phase_order = @intCast(i), .execute_frame = frame, .group_id = i + 1 },
                .payload = .{ .bus = .{ .bus = .sfx, .gain = 1, .ramp_frames = 0 } },
            };
            block.* = try run.control.prepareSchedulePart(frame, frame + 1, &.{command}, rt.scheduler.block_capacity);
            self.count += 1;
        }
    }
    fn release(self: *SchedulerPressure, run: *f.Run) !void {
        if (self.count == 0) return;
        _ = try run.control.cancelSchedule(.{ .target = self.blocks[0], .requested_frame = run.renderer.renderFrame() });
        for (self.blocks[0..self.count]) |block| try run.control.releaseSchedule(block);
        self.count = 0;
    }
};
test "real scheduler exhaustion after streamed destination preparation rolls every new group and window back" {
    const files = try Files.create(.{});
    defer files.finish() catch unreachable;
    _ = try begin(files);
    const run = files.run;
    const source = run.owner.active_group.?;
    var pressure: SchedulerPressure = .{};
    defer pressure.release(run) catch unreachable;
    try pressure.acquire(run);
    const groups = run.control.next_group_generation;
    const batches = try BatchWitness.capture(run);
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try preparationFails(files, error.CommandQueueFull);
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .rejected);
    try t.expectEqual(.command_queue_full, terminal.rejected);
    try t.expectEqual(groups + 3, run.control.next_group_generation);
    try batches.expectOnlyWorkerBatches(run, ticket.request_id);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try pressure.release(run);
    try expectDrainedRequest(files, ticket.request_id);
    for (0..8) |_| try step(files, 32);
    try t.expectEqual(source, run.owner.active_group.?);
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
}

fn settlePause(files: *Files) !void {
    for (0..24) |_| {
        if ((try files.run.owner.snapshotV1()).state == .paused and files.run.owner.pending == null) return;
        try step(files, 32);
    }
    return error.PauseDidNotExecute;
}
fn resumeFill(files: *Files) !music.PhaseReceipt {
    const run = files.run;
    const ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    for (0..24) |_| {
        if ((try run.owner.snapshotV1()).state == .playing) break;
        try step(files, 32);
    }
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .executed);
    try t.expectEqual(.playing, (try run.owner.snapshotV1()).state);
    return terminal.executed;
}

test "pause inside each streamed fill freezes actual cursor and resumes into fresh target continuation" {
    for ([_]usize{ 0, 1 }) |fill| {
        const files = try Files.create(.{ .profile = .stream_direct_v1 });
        defer files.finish() catch unreachable;
        _ = try begin(files);
        const run = files.run;
        const ticket = try prepare(files);
        const enter = run.owner.pending.?.transition.?.cursor.phases.items[fill].execute_frame;
        try renderTo(files, enter + 64);
        const old_epoch = (try run.owner.snapshotV1()).transport_epoch;
        const pause = try run.owner.submitV1(run.bank.?, .pause);
        try run.pump();
        try settlePause(files);
        try expectPair(run, ticket, pause, false);
        const group = run.owner.active_group.?;
        const frozen = try run.control.musicVoiceObservation(group);
        try t.expect(frozen.paused);
        try t.expectEqual(f.segments[fill + 1], (try run.owner.snapshotV1()).rendering_segment);
        try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
        try t.expectError(error.UnsupportedCapability, run.owner.captureStateV1(run.bank.?));
        try step(files, 256);
        const still = try run.control.musicVoiceObservation(group);
        try t.expectEqual(frozen.cursor, still.cursor);
        try t.expectEqual(frozen.loop_epoch, still.loop_epoch);
        for (frozen.layers[0..frozen.layer_count], still.layers[0..still.layer_count]) |x, y| try t.expectEqual(x.sample_reads, y.sample_reads);
        try f.clearReceipts(run);
        const resumed = try resumeFill(files);
        try t.expect((try run.owner.snapshotV1()).transport_epoch > old_epoch);
        try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
        // Internal suffix reuses the resume request identity. Its entry windows
        // must coexist with the active cue-zero resumed source windows.
        try waitPrepared(files);
        const suffix = run.owner.pending.?.transition.?;
        try t.expectEqual(@as(u16, @intCast(2 - fill)), suffix.cursor.phases.count);
        try t.expectEqual(resumed.effective_frame + f.bar_frames - frozen.cursor, suffix.cursor.phases.items[0].execute_frame);
        const target_frame = suffix.cursor.phases.items[suffix.cursor.phases.count - 1].execute_frame;
        try renderTo(files, target_frame + 64);
        try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
        try t.expectEqual(f.segments[3], (try run.owner.snapshotV1()).rendering_segment);
        try t.expect((try run.owner.pollReceiptV1()) == null);
        for (0..8) |_| try step(files, 32);
        try t.expectEqual(@as(usize, 1), preparedGroups(run));
        try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    }
}

test "second pause cancels resumed streamed suffix without retiring its same-request active source windows" {
    const files = try Files.create(.{});
    defer files.finish() catch unreachable;
    _ = try begin(files);
    const run = files.run;
    const original = try prepare(files);
    const enter = run.owner.pending.?.transition.?.cursor.phases.items[0].execute_frame;
    try renderTo(files, enter + 64);
    const pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    try settlePause(files);
    try expectPair(run, original, pause, false);
    try f.clearReceipts(run);
    _ = try resumeFill(files);
    try waitPrepared(files);
    const group = run.owner.active_group.?;
    const request = run.owner.pending.?.intent.?.request_id;
    var source_handles: [4]rt.streaming.Handle = undefined;
    var count: usize = 0;
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.request_id == request and window.binding.cue == 0 and window.group != null and window.group.?.eql(group)) {
            try t.expect(!window.retiring);
            source_handles[count] = window.binding.handle;
            count += 1;
        }
    };
    try t.expectEqual(@as(usize, 4), count);
    const next_pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    // Cancellation intent alone cannot withdraw an audible source, even when
    // the cancelled suffix and that source carry the same request identity.
    for (source_handles) |handle| {
        try t.expect((try run.owner.owned_streaming.?.renderSource(handle)).validate());
        for (run.owner.generation.?.windows) |entry| if (entry) |window| {
            if (std.meta.eql(handle, window.binding.handle)) try t.expect(!window.retiring);
        };
    }
    try settlePause(files);
    try t.expect((try oneTerminal(run, next_pause)) == .executed);
    try t.expectEqual(group, run.owner.active_group.?);
    try t.expectEqual(f.segments[1], (try run.owner.snapshotV1()).rendering_segment);
    try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
    try f.clearReceipts(run);
    _ = try resumeFill(files);
    try waitPrepared(files);
    const suffix = run.owner.pending.?.transition.?;
    const target_frame = suffix.cursor.phases.items[suffix.cursor.phases.count - 1].execute_frame;
    try renderTo(files, target_frame + 64);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    try t.expect((try run.owner.pollReceiptV1()) == null);
}

test "cancelled streamed fill retains running Worker custody until actual late acknowledgment and drains" {
    const files = try Files.threaded(.{});
    defer files.finish() catch unreachable;
    _ = try begin(files);
    const run = files.run;
    const original = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    var barrier: ReadBarrier = .{ .request_id = original.request_id };
    try blockRead(files, &barrier);
    var released = false;
    defer if (!released) releaseRead(files, &barrier) catch unreachable;
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    a.free(try run.render(512));
    try run.pump();
    try expectPair(run, original, stop, false);
    try t.expect(run.owner.worker_guard.load(.acquire));
    try t.expect(run.owner.generation.?.requestWindowCount(original.request_id) != 0);
    try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try releaseRead(files, &barrier);
    released = true;
    try expectDrainedRequest(files, original.request_id);
    for (0..8) |_| try step(files, 32);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(usize, 0), preparedGroups(run));
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
}

test "shutdown with actual streamed fill Worker read in flight cannot report quiescent destruction" {
    const files = try Files.threaded(.{});
    defer files.finish() catch unreachable;
    _ = try begin(files);
    const run = files.run;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    var barrier: ReadBarrier = .{ .request_id = ticket.request_id };
    try blockRead(files, &barrier);
    var released = false;
    defer if (!released) releaseRead(files, &barrier) catch unreachable;
    try run.owner.shutdown();
    try t.expect(run.owner.worker_guard.load(.acquire));
    try t.expectError(error.DrainPending, run.owner.destroyQuiescent());
    try t.expect(run.owner.generation.?.requestWindowCount(ticket.request_id) != 0);
    try t.expectEqual(@as(usize, 0), files.closes);
    try releaseRead(files, &barrier);
    released = true;
    // The deferred real drain verifies provider close, sample and instance
    // conservation. It never forges Worker completion or clears a lease.
}

test "streamed fill preparation retains resident and direct-stream snapshot profile rejection" {
    for ([_]music.MusicSnapshotProfileV1{ .resident_v1, .stream_direct_v1 }) |profile| {
        const files = try Files.create(.{ .profile = profile });
        defer files.finish() catch unreachable;
        _ = try begin(files);
        const run = files.run;
        if (profile == .resident_v1) try t.expectError(error.UnsupportedCapability, run.owner.captureStateV1(run.bank.?));
        const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
        try run.pump();
        try t.expectError(error.UnsupportedCapability, run.owner.captureStateV1(run.bank.?));
        try waitPrepared(files);
        try t.expectError(error.UnsupportedCapability, run.owner.captureStateV1(run.bank.?));
        const target = run.owner.pending.?.transition.?.cursor.phases.items[2].execute_frame;
        try renderTo(files, target + 64);
        try t.expect((try oneTerminal(run, ticket)) == .executed);
        try t.expect(!music.capabilities.full_runtime and !music.capabilities.save_restore and !music.capabilities.streaming_runtime);
    }
}

test "authored streamed fill beyond release high watermark rejects before any source opens" {
    const files = try Files.create(.{ .long_fill = true });
    defer files.finish() catch unreachable;
    const run = files.run;
    const ticket = try run.owner.loadBankWithSources(files.bytes, .{ .context = files, .open = Files.open, .read_at = Files.read, .close = Files.close });
    try t.expect(try files.workerOne());
    const loaded = try run.owner.pollLoad(ticket);
    try t.expect(loaded == .failed);
    try t.expectEqual(.unsupported_capability, loaded.failed);
    try t.expectEqual(@as(usize, 0), files.opens);
    try t.expectEqual(@as(usize, 0), files.reads);
    try t.expectEqual(@as(usize, 0), files.closes);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try run.owner.acknowledgeLoad(ticket);
}

fn completedFailure(files: *Files, request: u64, layer: u64) !rt.streaming.Handle {
    for (files.run.owner.owned_streaming.?.jobs) |job| {
        if (job.state.load(.acquire) != .completed or job.descriptor.group != request or job.descriptor.layer != layer) continue;
        try t.expectEqual(.failed, job.outcome);
        try t.expect(job.failure != .none);
        return job.handle;
    }
    return error.MissingActualWorkerFailure;
}

fn expectAcceptedReadFailure(run: *f.Run, request: u64, layer: u64) !void {
    var count: usize = 0;
    for (run.owner.replayInputs()) |input| {
        if (input.payload != .worker) continue;
        const worker = input.payload.worker;
        if (worker.state != .failed or worker.group != request or worker.layer != layer) continue;
        try t.expectEqual(@as(u16, @intFromEnum(rt.streaming.stream.Failure.io)), worker.failure_code);
        count += 1;
    }
    try t.expectEqual(@as(usize, 1), count);
}

test "failed losing streamed candidate does not prevent healthy authored winner PCM and terminal" {
    const files = try Files.create(.{ .fills = 1, .alternatives = true });
    defer files.finish() catch unreachable;
    const initial = try begin(files);
    const run = files.run;
    const old = run.owner.active_group.?;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    files.read_failure = .{ .request_id = ticket.request_id, .layer_id = try bank.schema.music.hashName("fill-b-layer-3") };
    try run.pump();
    var selected: [2][4]rt.streaming.Handle = undefined;
    var selected_count = [_]usize{ 0, 0 };
    var losing: [4]rt.streaming.Handle = undefined;
    var losing_count: usize = 0;
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.request_id != ticket.request_id) continue;
        if (window.binding.segment == f.segments[2].value()) {
            losing[losing_count] = window.binding.handle;
            losing_count += 1;
        } else {
            const phase: usize = if (window.binding.segment == f.segments[1].value()) 0 else 1;
            if (phase == 1) try t.expectEqual(f.segments[3].value(), window.binding.segment);
            selected[phase][selected_count[phase]] = window.binding.handle;
            selected_count[phase] += 1;
        }
    };
    try t.expectEqual(@as(usize, 4), losing_count);
    try t.expectEqualSlices(usize, &.{ 4, 4 }, &selected_count);
    try workerDrain(files);
    const failed_handle = try completedFailure(files, ticket.request_id, files.read_failure.?.layer_id);
    try run.pump();
    // The first real decode cannot supply the entire 2400-frame winning fill.
    // Its failed alternative must remain the same owned handle while Control
    // acquires that failure and Planner waits for the healthy full-span PCM.
    const free_streams = run.owner.owned_streaming.?.free_stream_count;
    for (0..2) |attempt| {
        if (attempt != 0) try run.pump(); // No Worker progress or fresh decode.
        try t.expect(run.owner.pending == null);
        try t.expectEqual(rt.streaming.stream.Failure.io, try run.owner.owned_streaming.?.failure(failed_handle));
        try t.expectEqual(free_streams, run.owner.owned_streaming.?.free_stream_count);
        var retained_failure = false;
        for (run.owner.generation.?.windows) |entry| if (entry) |window| {
            if (window.request_id == ticket.request_id and window.binding.layer == files.read_failure.?.layer_id) {
                try t.expectEqual(failed_handle, window.binding.handle);
                try t.expect(!window.retiring and window.group == null);
                retained_failure = true;
            }
        };
        try t.expect(retained_failure);
    }
    try expectAcceptedReadFailure(run, ticket.request_id, files.read_failure.?.layer_id);
    try waitPrepared(files);
    try t.expect(files.failed_reads > 0);
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
    try expectWindowsBound(run, ticket.request_id, 8);
    const execution = run.owner.pending.?.transition.?;
    try t.expectEqual(try bank.schema.music.hashName("source-to-target"), execution.path_id);
    try t.expectEqual(@as(u16, 2), execution.cursor.phases.count);
    try t.expectEqual(f.segments[1].value(), execution.cursor.phases.items[0].segment);
    const frames = [_]u64{ execution.cursor.phases.items[0].execute_frame, execution.cursor.phases.items[1].execute_frame };
    var last: ?music.PhaseReceipt = null;
    for (frames, 0..) |frame, i| {
        try renderTo(files, frame);
        const pcm = try run.render(64);
        defer a.free(pcm);
        const segment: usize = if (i == 0) 1 else 3;
        const ratio = std.math.pow(f32, 10, (f.gains_db[segment] - f.gains_db[0]) / 20);
        for (initial.reference, pcm) |before, after| try t.expectApproxEqAbs(before * ratio, after, 0.0001);
        try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
        try run.pump();
        const phase = (try run.owner.pollPhaseReceiptV1()).?;
        try t.expectEqual(.executed, phase.outcome);
        try t.expectEqual(frame, phase.effective_frame);
        try expectPhaseLayers(run, phase, f.segments[segment]);
        const group = run.renderer.musicGroup(run.owner.active_group.?).?;
        for (selected[i], 0..) |handle, layer| try t.expectEqual(handle, try run.owner.owned_streaming.?.handleForSource(group.layers[layer].stream().?));
        last = phase;
    }
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .executed);
    try t.expectEqual(last.?, terminal.executed);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    for (0..8) |_| try step(files, 32);
    for (losing) |handle| try t.expectError(error.StaleStream, run.owner.owned_streaming.?.openOptions(handle));
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(u16, rt.streaming.release_profile.max_streams - 4), run.owner.owned_streaming.?.free_stream_count);
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
}

test "failure shared by all matching streamed candidates rejects once and preserves healthy source" {
    const files = try Files.create(.{ .fills = 1, .alternatives = true });
    defer files.finish() catch unreachable;
    _ = try begin(files);
    const run = files.run;
    const old = run.owner.active_group.?;
    const groups = run.control.next_group_generation;
    const batches = try BatchWitness.capture(run);
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    // Every matching path requires this exact target stem, while the playing
    // source uses independent handles/jobs for the same authenticated asset.
    files.read_failure = .{ .request_id = ticket.request_id, .layer_id = try bank.schema.music.hashName("target-layer-3") };
    try run.pump();
    var handles: [12]rt.streaming.Handle = undefined;
    var count: usize = 0;
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.request_id != ticket.request_id) continue;
        handles[count] = window.binding.handle;
        count += 1;
    };
    try t.expectEqual(handles.len, count);
    try workerDrain(files);
    const failed_handle = try completedFailure(files, ticket.request_id, files.read_failure.?.layer_id);
    var owned_failed_handle = false;
    for (handles) |handle| owned_failed_handle = owned_failed_handle or std.meta.eql(handle, failed_handle);
    try t.expect(owned_failed_handle);
    try preparationFails(files, error.SourceReadFailed);
    try t.expect(files.failed_reads > 0);
    try expectAcceptedReadFailure(run, ticket.request_id, files.read_failure.?.layer_id);
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .rejected);
    try t.expectEqual(.source_io, terminal.rejected);
    try t.expectEqual(groups, run.control.next_group_generation);
    try batches.expectOnlyWorkerBatches(run, ticket.request_id);
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expect(run.owner.pending == null);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try expectDrainedRequest(files, ticket.request_id);
    for (0..8) |_| try step(files, 32);
    for (handles) |handle| try t.expectError(error.StaleStream, run.owner.owned_streaming.?.openOptions(handle));
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(u16, rt.streaming.release_profile.max_streams - 4), run.owner.owned_streaming.?.free_stream_count);
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
    const pcm = try run.render(64);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0.001);
    try run.pump();
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
}

test "failed bar routes reject once when the only healthy streamed alternative is cue-ineligible" {
    const files = try Files.create(.{ .fills = 1, .alternatives = true, .offbeat_alternative = true });
    defer files.finish() catch unreachable;
    _ = try begin(files);
    const run = files.run;
    const old = run.owner.active_group.?;
    const groups = run.control.next_group_generation;
    const batches = try BatchWitness.capture(run);
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    files.read_failure = .{ .request_id = ticket.request_id, .layer_id = try bank.schema.music.hashName("fill-a-layer-3") };
    try run.pump();
    var handles: [12]rt.streaming.Handle = undefined;
    var count: usize = 0;
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.request_id != ticket.request_id) continue;
        handles[count] = window.binding.handle;
        count += 1;
    };
    try t.expectEqual(handles.len, count);
    try workerDrain(files);
    _ = try completedFailure(files, ticket.request_id, files.read_failure.?.layer_id);
    var healthy_alternative_decoded = false;
    const healthy_layer = try bank.schema.music.hashName("fill-b-layer-3");
    for (run.owner.owned_streaming.?.jobs) |job| {
        if (job.state.load(.acquire) != .completed or job.descriptor.group != ticket.request_id or job.descriptor.layer != healthy_layer) continue;
        try t.expectEqual(.ready, job.outcome);
        try t.expectEqual(rt.streaming.stream.Failure.none, job.failure);
        healthy_alternative_decoded = true;
    }
    try t.expect(healthy_alternative_decoded);
    // The healthy offbeat path is not a candidate whose PCM can unblock this
    // next-bar query. Its presence must not turn durable failures in both real
    // bar candidates into an indefinitely pending StreamNotReady request.
    try preparationFails(files, error.SourceReadFailed);
    try t.expect(files.failed_reads > 0);
    try expectAcceptedReadFailure(run, ticket.request_id, files.read_failure.?.layer_id);
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .rejected);
    try t.expectEqual(.source_io, terminal.rejected);
    var rejected_offbeat = false;
    const offbeat_path = try bank.schema.music.hashName("losing-fill-b");
    for (run.owner.scheduleRecords()) |record| {
        if (record != .planner_candidate) continue;
        const candidate = record.planner_candidate;
        if (candidate.request_id == ticket.request_id and candidate.path_id == offbeat_path and candidate.reason == .cue_mismatch) rejected_offbeat = true;
    }
    try t.expect(rejected_offbeat);
    try t.expectEqual(groups, run.control.next_group_generation);
    try batches.expectOnlyWorkerBatches(run, ticket.request_id);
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expect(run.owner.pending == null and run.owner.preparing == null);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
    try expectDrainedRequest(files, ticket.request_id);
    for (0..8) |_| try step(files, 32);
    for (handles) |handle| try t.expectError(error.StaleStream, run.owner.owned_streaming.?.openOptions(handle));
    try t.expectEqual(@as(usize, 1), preparedGroups(run));
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
    const pcm = try run.render(64);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0.001);
    try run.pump();
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
}

fn pathIndex(run: *f.Run, name: []const u8) !u32 {
    const id = try bank.schema.music.hashName(name);
    for (run.owner.generation.?.loaded.tables.transition_paths, 0..) |path, i| if (path.key.id == id) return @intCast(i);
    return error.MissingAuthoredPath;
}
fn currentColdQuery(run: *f.Run) !planner.Query {
    const generation = run.owner.generation.?;
    const prepared = run.owner.preparing orelse return error.NoColdPreparation;
    // These are the actual request, accepted readiness and physical transport
    // owned by the latest Control tick. No readiness observation is modified.
    return .{
        .intent = prepared.intent,
        .source_segment = run.owner.rendering_segment,
        .source_group = run.owner.active_group.?.generation,
        .source_clock = generation.transport,
        .request_position = run.owner.latest_request_position,
        .position = .{ .accepted_control_frame = run.owner.control_frame, .control_tick = run.owner.tick, .input_order = run.owner.input_order },
        .frontier = .{ .earliest_submit_frame = try run.control.earliestPlanFrame() },
        .context = run.owner.config.context,
        .asset_generation = generation.runtime_generation,
        .transport_epoch = generation.transport.transport_epoch,
        .plan_id = prepared.plan_id,
        .plan_epoch = 1,
        .plan_id_floor = (try generation.director.?.nextPlanIdFloor()).value(),
        .readiness = generation.readiness.?,
    };
}
fn expectColdCandidateQuery(run: *f.Run) !void {
    const solver = run.owner.generation.?.solver.?;
    try t.expect(run.owner.pending == null and run.owner.preparing != null);
    try t.expect(try solver.candidateAwaitingPcm(try pathIndex(run, "source-to-target")));
    try t.expect(try solver.candidateAwaitingPcm(try pathIndex(run, "same-fill-alias")));
    try t.expect(!try solver.candidateAwaitingPcm(try pathIndex(run, "losing-fill-b")));
    try t.expect(!try solver.candidateAwaitingPcm(try pathIndex(run, "continue-after-a")));
    try t.expect(!try solver.candidateAwaitingPcm(try pathIndex(run, "continue-after-b")));
    const paths = run.owner.generation.?.loaded.tables.transitions[0].paths;
    try t.expectError(error.InvalidState, solver.candidateAwaitingPcm(paths.first + paths.count));
}

test "candidate PCM query is fresh only after complete real cold search and every planning entry invalidates it" {
    const files = try Files.create(.{ .fills = 1, .alternatives = true, .offbeat_alternative = true });
    defer files.finish() catch unreachable;
    try files.load();
    const run = files.run;
    const generation = run.owner.generation.?;
    const solver = generation.solver.?;
    const source_path = try pathIndex(run, "source-to-target");
    try t.expectError(error.InvalidState, solver.candidateAwaitingPcm(source_path));
    const start = try run.owner.start(run.bank.?, f.state_source);
    try run.pump();
    try workerDrain(files);
    try run.pump();
    a.free(try run.render(512));
    try run.pump();
    const started = try oneTerminal(run, start);
    try t.expect(started == .executed);
    try t.expectError(error.InvalidState, solver.candidateAwaitingPcm(source_path));
    try f.clearReceipts(run);
    for (0..8) |_| {
        try workerDrain(files);
        try run.pump();
    }
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    try expectColdCandidateQuery(run);
    const Entry = enum { plan, plan_start, continuation, verify_pcm };
    for (std.enums.values(Entry)) |entry| {
        const query = try currentColdQuery(run);
        var log = planner.PlannerTrace.disabled();
        switch (entry) {
            // Real lower API invalid-argument paths deliberately stop before
            // touching output. They must still invalidate the previous result.
            .plan => try t.expectError(error.InvalidState, solver.plan(query, solver.scratch, &log)),
            .plan_start => {
                try t.expect(query.intent.rule_id != 0);
                try t.expectError(error.InvalidState, solver.planStart(query, generation.scratch_plan.?));
            },
            .continuation => {
                // The source is genuinely playing from this actual start
                // receipt. Reusing its epoch is not a legal continuation call.
                const proof: planner.Continuation = .{
                    .source_segment = run.owner.rendering_segment,
                    .source_group = run.owner.active_group.?.generation,
                    .observed_frame = run.renderer.renderFrame(),
                    .source_clock = generation.transport,
                    .previous_plan_id = started.executed.token.plan_id.value(),
                    .previous_plan_epoch = started.executed.token.plan_epoch.value(),
                };
                try t.expectEqual(proof.previous_plan_epoch, query.plan_epoch);
                try t.expectError(error.InvalidState, solver.planContinuation(query, proof, generation.scratch_plan.?, &log));
            },
            .verify_pcm => try t.expectError(error.InvalidState, solver.verifyPcm(query, solver.scratch)),
        }
        try t.expectError(error.InvalidState, solver.candidateAwaitingPcm(source_path));
        // No Worker or Render progress: a real new Control search restores only
        // its own fresh TargetNotResident result, including offbeat exclusion.
        try run.pump();
        try expectColdCandidateQuery(run);
    }
    try waitPrepared(files);
    try t.expectError(error.InvalidState, solver.candidateAwaitingPcm(source_path));
    try expectWindowsBound(run, ticket.request_id, 8);
    const target = run.owner.pending.?.transition.?.cursor.phases.items[1].execute_frame;
    try renderTo(files, target + 64);
    try t.expect((try oneTerminal(run, ticket)) == .executed);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
}

// Long-fill regressions opt in through the public owner configuration. Every
// byte of expected PCM comes from decoding the compiler's actual Opus payload,
// independently of Service, its finite rings and Runtime's consuming groups.
const long_span: u64 = 28_800;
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
fn expectBoundedService(run: *f.Run) !void {
    const service = run.owner.owned_streaming.?;
    try t.expectEqual(@as(u32, 8192), service.profile.ring_frames);
    try t.expectEqual(@as(u32, 6144), service.profile.high_frames);
    for (service.slots) |*slot| if (slot.occupied) {
        const ring = &slot.pcm_ring;
        const consumed = ring.consumed.load(.acquire);
        const produced = ring.produced.load(.acquire);
        const visible = ring.renderProduced();
        try t.expectEqual(service.profile.ring_frames, ring.capacity_frames);
        try t.expect(consumed <= visible and visible <= produced);
        try t.expect(produced - consumed <= ring.capacity_frames);
    };
}
fn longEntryHandles(run: *f.Run, request: u64, segment: music.SegmentId, occurrence: u16) ![4]rt.streaming.Handle {
    var answer: [4]rt.streaming.Handle = undefined;
    var count: usize = 0;
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.retiring or window.request_id != request or window.binding.segment != segment.value() or window.binding.occurrence != occurrence) continue;
        try t.expect(count < answer.len);
        try t.expect(window.group != null);
        const source = try run.owner.owned_streaming.?.renderSource(window.binding.handle);
        try t.expectEqual(@as(u64, 0), source.ring.consumed.load(.acquire));
        // All four real stems have crossed the Render gate. This is explicitly
        // only a bounded entry proof: most of the long fill is still undecoded.
        try t.expectEqual(@as(u64, 6144), source.ring.renderProduced());
        try t.expectEqual(@as(u64, 6144), source.ring.produced.load(.acquire));
        answer[count] = window.binding.handle;
        count += 1;
    };
    try t.expectEqual(answer.len, count);
    return answer;
}
fn renderOracleTo(files: *Files, end: u64, origin: u64, segment: usize, oracle: []const f32) !void {
    const run = files.run;
    if (end < run.renderer.renderFrame() or (end - run.renderer.renderFrame()) % 32 != 0) return error.InvalidFixtureFrame;
    while (run.renderer.renderFrame() < end) {
        try workerDrain(files);
        try run.pump();
        const before = run.renderer.renderFrame();
        const count: u32 = @intCast(@min(@as(u64, 256), end - before));
        const reads = files.reads;
        const pcm = try run.render(count);
        defer a.free(pcm);
        try t.expectEqual(reads, files.reads);
        try expectOpusPcm(oracle, before - origin, segment, pcm);
        try run.pump();
        try expectBoundedService(run);
        try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
    }
}
fn expectLongConsumed(run: *f.Run, handles: [4]rt.streaming.Handle, span: u64) !void {
    for (handles) |handle| {
        const source = try run.owner.owned_streaming.?.renderSource(handle);
        try t.expectEqual(span, source.ring.consumed.load(.acquire));
        try t.expect(source.ring.renderProduced() >= span);
        if (span == long_span) try t.expect(source.ring.consumed.load(.acquire) / source.ring.capacity_frames >= 3);
    }
}
fn expectOneRejected(run: *f.Run, ticket: Ticket) !void {
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .rejected);
    try t.expectEqual(.cancelled, terminal.rejected);
}

test "opted-in long streamed fills wrap bounded rings with continuous Opus PCM and occurrence ownership" {
    const Case = struct { span: u64, fills: u2, repeated: bool, sync: f.Sync };
    for ([_]Case{
        .{ .span = 7200, .fills = 1, .repeated = false, .sync = .next_bar },
        .{ .span = long_span, .fills = 2, .repeated = false, .sync = .authored_exit_cue },
        .{ .span = long_span, .fills = 2, .repeated = true, .sync = .next_bar },
    }) |case| {
        const files = try Files.create(.{ .long_fill = true, .long_frames = case.span, .rolling = true, .fills = case.fills, .repeated = case.repeated, .sync = case.sync });
        defer files.finish() catch unreachable;
        const oracle = try opusOracle(files);
        defer a.free(oracle);
        const initial = try begin(files);
        const run = files.run;
        const ticket = try prepare(files);
        const execution = run.owner.pending.?.transition.?;
        const phases = execution.cursor.phases;
        const phase_groups = execution.groups;
        try t.expectEqual(@as(usize, case.fills) + 2, preparedGroups(run));
        try t.expectEqual((@as(u32, case.fills) + 2) * 4, (try run.owner.drainStatusV1()).prepared_stream_windows);
        var handles: [2][4]rt.streaming.Handle = undefined;
        for (0..case.fills) |i| {
            const segment: usize = if (case.repeated) 1 else i + 1;
            handles[i] = try longEntryHandles(run, ticket.request_id, f.segments[segment], if (case.repeated) @intCast(i) else 0);
        }
        if (case.fills == 2) for (handles[0]) |first| for (handles[1]) |second| try t.expect(!std.meta.eql(first, second));
        for (phases.slice(), 0..) |phase, i| try t.expectEqual(initial.frame + case.span * (i + 1), phase.execute_frame);
        // The same public Runtime's source keeps receiving real Service supply
        // for a whole long interval before any fill starts.
        const first_frame = phases.items[0].execute_frame;
        try renderOracleTo(files, first_frame, initial.frame, 0, oracle);
        var last: ?music.PhaseReceipt = null;
        for (phases.slice(), 0..) |phase, i| {
            try t.expectEqual(phase.execute_frame, run.renderer.renderFrame());
            try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
            const segment: usize = if (i == case.fills) 3 else if (case.repeated) 1 else i + 1;
            const phase_group = phase_groups[i].?;
            const reads = files.reads;
            const pcm = try run.render(64);
            defer a.free(pcm);
            try t.expectEqual(reads, files.reads);
            try expectOpusPcm(oracle, 0, segment, pcm);
            try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
            try run.pump();
            const actual = (try run.owner.pollPhaseReceiptV1()).?;
            try t.expectEqual(.executed, actual.outcome);
            try t.expectEqual(phase.execute_frame, actual.effective_frame);
            // At a repeated-segment boundary, the predecessor's four stop
            // events share this segment/phase. Select the genuine new group.
            try expectPhaseGroupLayers(run, actual, f.segments[segment], phase_group);
            if (case.repeated and i == 1) try expectPhaseGroupLayers(run, actual, f.segments[segment], phase_groups[0].?);
            try t.expectEqual(if (i == case.fills) f.state_target else f.state_source, (try run.owner.snapshotV1()).committed_state);
            last = actual;
            if (i < case.fills) {
                try renderOracleTo(files, phase.execute_frame + case.span, phase.execute_frame, segment, oracle);
                try expectLongConsumed(run, handles[i], case.span);
            }
        }
        const terminal = try oneTerminal(run, ticket);
        try t.expect(terminal == .executed);
        try t.expectEqual(last.?, terminal.executed);
        try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
        for (0..8) |_| try step(files, 32);
        try t.expectEqual(@as(usize, 1), preparedGroups(run));
        try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
        try t.expectEqual(@as(u16, rt.streaming.release_profile.max_streams - 4), run.owner.owned_streaming.?.free_stream_count);
        try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
        try BatchWitness.complete(run);
    }
}

test "long streamed fourth-stem preparation and real visibility lag leave source and SFX running" {
    const files = try Files.threaded(.{ .long_fill = true, .long_frames = long_span, .rolling = true, .fills = 1 });
    defer files.finish() catch unreachable;
    _ = try begin(files);
    const run = files.run;
    const instance = try f.startSfx(run);
    try step(files, 32);
    const source = run.owner.active_group.?;
    const cursor = (try run.control.musicVoiceObservation(source)).cursor;
    const sfx = try sfxCursor(run, instance);
    const groups = run.control.next_group_generation;
    const batches = try BatchWitness.capture(run);
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    var barrier: ReadBarrier = .{ .request_id = ticket.request_id, .layer_id = try bank.schema.music.hashName("fill-a-layer-3") };
    try blockRead(files, &barrier);
    var released = false;
    defer if (!released) releaseRead(files, &barrier) catch unreachable;
    try run.pump();
    a.free(try run.render(256));
    try run.pump();
    try t.expectEqual(source, run.owner.active_group.?);
    try t.expect((try run.control.musicVoiceObservation(source)).cursor > cursor);
    try t.expect((try sfxCursor(run, instance)) > sfx);
    try t.expectEqual(groups, run.control.next_group_generation);
    try batches.expectOnlyWorkerBatches(run, ticket.request_id);
    try t.expect(run.owner.pending == null);
    try releaseRead(files, &barrier);
    released = true;
    // Complete genuine PCM/Control acceptance without another Render gate.
    // Even 6144 accepted frames cannot manufacture Render-visible readiness.
    for (0..8) |_| {
        try workerDrain(files);
        try run.pump();
    }
    try t.expect(run.owner.pending == null);
    try t.expectEqual(groups, run.control.next_group_generation);
    var cold: usize = 0;
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.request_id != ticket.request_id or window.binding.segment != f.segments[1].value()) continue;
        const ring = (try run.owner.owned_streaming.?.renderSource(window.binding.handle)).ring;
        try t.expectEqual(@as(u64, 6144), ring.produced.load(.acquire));
        try t.expect(ring.renderProduced() < 6144);
        cold += 1;
    };
    try t.expectEqual(@as(usize, 4), cold);
    try waitPrepared(files);
    _ = try longEntryHandles(run, ticket.request_id, f.segments[1], 0);
    const target = run.owner.pending.?.transition.?.cursor.phases.items[1].execute_frame;
    try renderTo(files, target + 64);
    try t.expect((try oneTerminal(run, ticket)) == .executed);
    try t.expect(run.control.desired[instance.index].active);
    try t.expectEqual(@as(usize, 5), run.renderer.activeVoiceCount());
}

const LongCancelPoint = enum { before_acquire, before_roll, after_rolls, target_before_collection };
test "long streamed stop before during and after rolling preserves exact receipts and releases windows" {
    for (std.enums.values(LongCancelPoint)) |point| {
        const files = try Files.create(.{ .long_fill = true, .long_frames = long_span, .rolling = true, .fills = 1 });
        defer files.finish() catch unreachable;
        _ = try begin(files);
        const run = files.run;
        const sfx = try f.startSfx(run);
        try step(files, 32);
        const ticket = try prepare(files);
        const pending = run.owner.pending.?;
        const entry = pending.transition.?.cursor.phases.items[0].execute_frame;
        const target = pending.transition.?.cursor.phases.items[1].execute_frame;
        switch (point) {
            .before_acquire => try t.expect((try run.control.scheduleAdmission(pending.block)) == null),
            .before_roll => try renderTo(files, entry + 6112),
            .after_rolls => try renderTo(files, entry + 16_448),
            .target_before_collection => {
                try renderTo(files, target);
                a.free(try run.render(64));
                try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
            },
        }
        const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
        try run.pump();
        for (0..12) |_| try step(files, 32);
        try expectPair(run, ticket, stop, point == .target_before_collection);
        try renderTo(files, @max(run.renderer.renderFrame(), target + 512));
        try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
        try t.expectEqual(if (point == .target_before_collection) f.state_target else f.state_source, (try run.owner.snapshotV1()).committed_state);
        try expectDrainedRequest(files, ticket.request_id);
        try t.expectEqual(@as(usize, 0), preparedGroups(run));
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
        try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
        try t.expect(run.control.desired[sfx.index].active);
        try t.expect((try run.owner.pollReceiptV1()) == null);
        try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
    }
}

test "long streamed pause after a ring wrap resumes each actual fill cursor into target continuation" {
    for ([_]usize{ 0, 1 }) |fill| {
        const files = try Files.create(.{ .long_fill = true, .long_frames = long_span, .rolling = true, .profile = .stream_direct_v1 });
        defer files.finish() catch unreachable;
        _ = try begin(files);
        const run = files.run;
        const ticket = try prepare(files);
        const entry = run.owner.pending.?.transition.?.cursor.phases.items[fill].execute_frame;
        try renderTo(files, entry + 8256);
        const epoch = (try run.owner.snapshotV1()).transport_epoch;
        const pause = try run.owner.submitV1(run.bank.?, .pause);
        try run.pump();
        try settlePause(files);
        try expectPair(run, ticket, pause, false);
        const group = run.owner.active_group.?;
        const frozen = try run.control.musicVoiceObservation(group);
        try t.expect(frozen.paused and frozen.cursor > rt.streaming.release_profile.ring_frames);
        try t.expectEqual(f.segments[fill + 1], (try run.owner.snapshotV1()).rendering_segment);
        try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
        try t.expectError(error.UnsupportedCapability, run.owner.captureStateV1(run.bank.?));
        try step(files, 256);
        const still = try run.control.musicVoiceObservation(group);
        try t.expectEqual(frozen.cursor, still.cursor);
        try t.expectEqual(frozen.loop_epoch, still.loop_epoch);
        for (frozen.layers[0..frozen.layer_count], still.layers[0..still.layer_count]) |x, y| try t.expectEqual(x.sample_reads, y.sample_reads);
        try f.clearReceipts(run);
        const resumed = try resumeFill(files);
        try t.expect((try run.owner.snapshotV1()).transport_epoch > epoch);
        try waitPrepared(files);
        const suffix = run.owner.pending.?.transition.?;
        try t.expectEqual(@as(u16, @intCast(2 - fill)), suffix.cursor.phases.count);
        try t.expectEqual(resumed.effective_frame + long_span - frozen.cursor, suffix.cursor.phases.items[0].execute_frame);
        const target = suffix.cursor.phases.items[suffix.cursor.phases.count - 1].execute_frame;
        try renderTo(files, target + 64);
        try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
        try t.expectEqual(f.segments[3], (try run.owner.snapshotV1()).rendering_segment);
        try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
        try t.expect((try run.owner.pollReceiptV1()) == null);
        for (0..8) |_| try step(files, 32);
        try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    }
}

// A refill can use the decoder's already-decoded packet samples and need no
// provider callback. Advance real Control/Render in bounded 32-frame steps until
// a later refill genuinely reads, rather than assuming every job performs I/O.
fn blockRollingRead(files: *Files, barrier: *ReadBarrier) !void {
    files.read_barrier = barrier;
    errdefer files.read_barrier = null;
    const worker = files.worker.?;
    for (0..rt.streaming.release_profile.ring_frames / 32) |_| {
        worker.begin();
        while (!barrier.entered.load(.acquire) and worker.state.load(.acquire) != .done) std.atomic.spinLoopHint();
        if (barrier.entered.load(.acquire)) return;
        _ = try worker.finish();
        try files.run.pump();
        a.free(try files.run.render(32));
        try files.run.pump();
    }
    return error.MissingRealProviderRead;
}
fn failRollingRead(files: *Files) !rt.streaming.Handle {
    const failure = files.read_failure orelse return error.MissingReadFailure;
    for (0..rt.streaming.release_profile.ring_frames / 32) |_| {
        try workerDrain(files);
        for (files.run.owner.owned_streaming.?.jobs) |job| {
            if (job.state.load(.acquire) != .completed or job.outcome != .failed or job.descriptor.group != failure.request_id or job.descriptor.layer != failure.layer_id or job.ordinal < failure.min_ordinal) continue;
            try t.expectEqual(rt.streaming.stream.Failure.io, job.failure);
            return job.handle;
        }
        try files.run.pump();
        a.free(try files.run.render(32));
        try files.run.pump();
    }
    return error.MissingActualWorkerFailure;
}

test "long streamed running refill keeps Worker custody across stop and shutdown after a real ring wrap" {
    for ([_]bool{ false, true }) |shutdown| {
        const files = try Files.threaded(.{ .long_fill = true, .long_frames = long_span, .rolling = true, .fills = 1 });
        defer files.finish() catch unreachable;
        _ = try begin(files);
        const run = files.run;
        const ticket = try prepare(files);
        const entry = run.owner.pending.?.transition.?.cursor.phases.items[0].execute_frame;
        const target = run.owner.pending.?.transition.?.cursor.phases.items[1].execute_frame;
        try renderTo(files, entry + 8256);
        var barrier: ReadBarrier = .{ .request_id = ticket.request_id, .layer_id = try bank.schema.music.hashName("fill-a-layer-3"), .min_ordinal = rt.streaming.release_profile.ring_frames };
        try blockRollingRead(files, &barrier);
        var released = false;
        defer if (!released) releaseRead(files, &barrier) catch unreachable;
        try t.expect(run.renderer.renderFrame() < target);
        const observed = try run.control.musicVoiceObservation(run.owner.active_group.?);
        try t.expectEqual(.playing, observed.state);
        try t.expect(observed.cursor > rt.streaming.release_profile.ring_frames);
        if (shutdown) {
            try run.owner.shutdown();
            try t.expectError(error.DrainPending, run.owner.destroyQuiescent());
            try t.expectEqual(@as(usize, 0), files.closes);
        } else {
            const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
            try run.pump();
            a.free(try run.render(512));
            try run.pump();
            // The acquired route must first return its cancelled suffix. That
            // collection can only then publish the separate active-fill stop.
            // Keep the real refill blocked through its next Render/Control
            // gates; a cancellation receipt is not the stop's execution.
            for (0..12) |_| {
                if ((try run.owner.snapshotV1()).state == .ready and run.owner.pending == null) break;
                a.free(try run.render(32));
                try run.pump();
            }
            try expectPair(run, ticket, stop, false);
            try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
        }
        try t.expect(run.owner.worker_guard.load(.acquire));
        try t.expect(run.owner.generation.?.requestWindowCount(ticket.request_id) > 0);
        try releaseRead(files, &barrier);
        released = true;
        if (!shutdown) {
            try expectDrainedRequest(files, ticket.request_id);
            for (0..8) |_| try step(files, 32);
            try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
            try t.expect((try run.owner.pollReceiptV1()) == null);
            try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
        }
        // Files.finish retains the provider until genuine cancellation, close,
        // visibility/group release and quiescent sample/instance conservation.
    }
}

const LateSupply = enum { withheld, failed_read };
test "long streamed late supply failure after rolling cannot execute a target from a terminal predecessor" {
    for (std.enums.values(LateSupply)) |failure| {
        const files = try Files.create(.{ .long_fill = true, .long_frames = long_span, .rolling = true, .fills = 1 });
        defer files.finish() catch unreachable;
        _ = try begin(files);
        const run = files.run;
        const sfx = try f.startSfx(run);
        try step(files, 32);
        const ticket = try prepare(files);
        const pending = run.owner.pending.?;
        const entry = pending.transition.?.cursor.phases.items[0].execute_frame;
        const target = pending.transition.?.cursor.phases.items[1].execute_frame;
        const fill_group = pending.transition.?.groups[0].?;
        try renderTo(files, entry + 8256);
        const entered = (try run.owner.pollPhaseReceiptV1()).?;
        try t.expectEqual(entry, entered.effective_frame);
        if (failure == .failed_read) {
            files.read_failure = .{ .request_id = ticket.request_id, .layer_id = try bank.schema.music.hashName("fill-a-layer-3"), .min_ordinal = rt.streaming.release_profile.ring_frames };
            _ = try failRollingRead(files);
            try t.expectError(error.SourceReadFailed, run.pump());
            try expectAcceptedReadFailure(run, ticket.request_id, files.read_failure.?.layer_id);
            try t.expect(files.failed_reads > 0);
        }
        const reads = files.reads;
        // No Worker and no Control collection before the target's actual gate.
        // Render must inspect the terminal predecessor, not assume a live fill
        // just because the complete route was admitted earlier.
        const pcm = try run.render(@intCast(target + 64 - run.renderer.renderFrame()));
        defer a.free(pcm);
        try t.expectEqual(reads, files.reads);
        try t.expect(f.peak(pcm[pcm.len - 128 ..]) > 0.001); // Resident SFX survives.
        const terminal = (try run.control.musicGroupTerminal(fill_group)).?;
        try t.expectEqual(.underrun, terminal.reason);
        try t.expect(terminal.boundary_frame > entry + 8192 and terminal.boundary_frame < target);
        const result = (try run.control.scheduleResult(pending.block)).?;
        var target_rejected: usize = 0;
        for (result.receipts[0..result.count]) |record| if (record.planned_frame == target) {
            try t.expectEqual(.rejected, record.result);
            target_rejected += 1;
        };
        try t.expectEqual(@as(usize, 2), target_rejected);
        try run.pump();
        try expectOneRejected(run, ticket);
        const status = try run.owner.snapshotV1();
        try t.expectEqual(f.state_source, status.committed_state);
        try t.expectEqual(@as(u64, 1), status.stream_fault_count);
        try t.expectEqual(terminal.boundary_frame, status.stream_fault.?.boundary_frame);
        try t.expectEqual(fill_group.generation, status.stream_fault.?.group_incarnation);
        try t.expect(run.control.desired[sfx.index].active);
        try expectDrainedRequest(files, ticket.request_id);
        for (0..8) |_| try step(files, 32);
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
        try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
        try t.expect((try run.owner.pollReceiptV1()) == null);
        try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
    }
}

fn minimumVisible(run: *f.Run, group: rt.GroupHandle) !u64 {
    var minimum: u64 = std.math.maxInt(u64);
    var count: usize = 0;
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.group == null or !window.group.?.eql(group) or window.retiring) continue;
        const ring = (try run.owner.owned_streaming.?.renderSource(window.binding.handle)).ring;
        minimum = @min(minimum, ring.renderProduced() - ring.consumed.load(.acquire));
        count += 1;
    };
    try t.expectEqual(@as(usize, 4), count);
    try t.expect(minimum > 0 and minimum <= rt.streaming.release_profile.high_frames);
    return minimum;
}

test "long streamed resident emergency fallback distinguishes timely cancellation from target already executed" {
    for ([_]bool{ false, true }) |late_collection| {
        const files = try Files.create(.{ .long_fill = true, .long_frames = long_span, .rolling = true, .fills = 1, .emergency_fallback = true });
        defer files.finish() catch unreachable;
        const oracle = try opusOracle(files);
        defer a.free(oracle);
        _ = try begin(files);
        const run = files.run;
        const ticket = try prepare(files);
        const pending = run.owner.pending.?;
        const entry = pending.transition.?.cursor.phases.items[0].execute_frame;
        const target = pending.transition.?.cursor.phases.items[1].execute_frame;
        const fill_group = pending.transition.?.groups[0].?;
        const target_group = pending.transition.?.groups[1].?;
        try renderTo(files, entry + 8256);
        const resident = try run.owner.acquireSoundV1(run.bank.?, f.sound_sfx);
        defer resident.release();
        const before = run.renderer.renderFrame();
        const available = try minimumVisible(run, fill_group);
        const end = if (late_collection) target + 64 else before + available + 64;
        const reads = files.reads;
        const pcm = try run.render(@intCast(end - before));
        defer a.free(pcm);
        try t.expectEqual(reads, files.reads);
        const switched = (try run.control.musicGroupSourceSwitch(fill_group)).?;
        try t.expectEqual(before + available, switched.frame);
        try t.expectEqual(f.segments[1].value(), switched.original_segment);
        try t.expectEqual(try bank.schema.music.hashName("sfx-asset"), switched.emergency_segment);
        // Actual resident fallback samples start at the source-switch boundary.
        const first: usize = @intCast(switched.frame - before);
        const fallback_end: usize = @intCast(@min(end, target) - before);
        for (first..fallback_end) |frame| {
            const sample = resident.owner.samples[(frame - first) % @as(usize, @intCast(long_span))];
            const expected = sample * rt.channel_layout.half_power;
            try t.expectApproxEqAbs(expected, pcm[frame * 2], 0.00002);
            try t.expectApproxEqAbs(expected, pcm[frame * 2 + 1], 0.00002);
        }
        if (late_collection) {
            const finished = (try run.control.musicGroupTerminal(fill_group)).?;
            try t.expectEqual(target, finished.boundary_frame);
            const result = (try run.control.scheduleResult(pending.block)).?;
            for (result.receipts[0..result.count]) |record| try t.expectEqual(.success, record.result);
            try expectOpusPcm(oracle, 0, 3, pcm[pcm.len - 128 ..]);
        } else {
            try t.expect((try run.control.musicGroupTerminal(fill_group)) == null);
        }
        try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
        try run.pump();
        for (0..12) |_| try step(files, 32);
        const receipt = try oneTerminal(run, ticket);
        if (late_collection) {
            try t.expect(receipt == .executed);
            try t.expectEqual(target, receipt.executed.effective_frame);
            try t.expect(run.owner.active_group.?.eql(target_group));
            try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
        } else {
            try t.expect(receipt == .rejected);
            try t.expectEqual(.cancelled, receipt.rejected);
            try renderTo(files, target + 64);
            try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
            try t.expect(run.owner.active_group.?.eql(fill_group));
        }
        const status = try run.owner.snapshotV1();
        try t.expectEqual(@as(u64, 1), status.source_switch_count);
        try t.expectEqual(switched.frame, status.source_switch.?.frame);
        try t.expect(!status.source_switch_retirement_pending);
        try t.expectEqual(if (late_collection) @as(u32, 4) else @as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
        try t.expect((try run.owner.pollReceiptV1()) == null);
        try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
    }
}

test "unused rolling opt-in keeps short streamed full-span proof and real PCM playback unchanged" {
    const files = try Files.create(.{ .rolling = true, .fills = 1 });
    defer files.finish() catch unreachable;
    const oracle = try opusOracle(files);
    defer a.free(oracle);
    try t.expectEqual(f.bar_frames, oracle.len);
    const initial = try begin(files);
    const run = files.run;
    const generation = run.owner.generation.?;
    try t.expectEqual(planner.FillPcmMode.full_span, generation.fill_pcm_mode);
    try t.expectEqual(planner.FillPcmMode.full_span, generation.scratch_plan.?.fill_pcm_mode);
    const ticket = try prepare(files);
    const plan = generation.scratch_plan.?;
    try t.expectEqual(planner.FillPcmMode.full_span, plan.fill_pcm_mode);
    var fill_proofs: usize = 0;
    for (plan.readiness[0..plan.readiness_count]) |reference| {
        if (reference.segment != f.segments[1].value()) continue;
        try t.expectEqual(f.bar_frames, reference.required_pcm_frames);
        fill_proofs += 1;
    }
    try t.expectEqual(@as(usize, 4), fill_proofs);
    try expectWindowsBound(run, ticket.request_id, 8);
    const phases = run.owner.pending.?.transition.?.cursor.phases;
    try t.expectEqual(@as(u16, 2), phases.count);
    try renderOracleTo(files, phases.items[0].execute_frame, initial.frame, 0, oracle);
    try renderOracleTo(files, phases.items[1].execute_frame, phases.items[0].execute_frame, 1, oracle);
    const fill = (try run.owner.pollPhaseReceiptV1()).?;
    try t.expectEqual(.executed, fill.outcome);
    try t.expectEqual(phases.items[0].execute_frame, fill.effective_frame);
    try expectPhaseLayers(run, fill, f.segments[1]);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    const pcm = try run.render(64);
    defer a.free(pcm);
    try expectOpusPcm(oracle, 0, 3, pcm);
    try run.pump();
    const target = (try run.owner.pollPhaseReceiptV1()).?;
    try t.expectEqual(.executed, target.outcome);
    try t.expectEqual(phases.items[1].execute_frame, target.effective_frame);
    try expectPhaseLayers(run, target, f.segments[3]);
    const terminal = try oneTerminal(run, ticket);
    try t.expect(terminal == .executed);
    try t.expectEqual(target, terminal.executed);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    for (0..8) |_| try step(files, 32);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
}
