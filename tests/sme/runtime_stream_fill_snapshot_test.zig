//! Explicit stream-fill snapshot integration through authored TOML, the real
//! compiler/Opus provider and RuntimeOfflineBackend. No PCM, scheduler receipt,
//! readiness fact, group cursor or compiled bank table is injected.
const std = @import("std");
const f = @import("sme-runtime-resident-fills-fixture");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const music = f.music;
const rt = f.audio.runtime;
const t = std.testing;
const a = t.allocator;
const codec = music.ResidentStateCodecV1;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
const stems = 4;
const span: u64 = 28_800;
const Options = struct { repeated: bool = true, profile: music.MusicSnapshotProfileV1 = .stream_fill_v1 };

fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    if (std.mem.indexOf(u8, text.*, old) == null) return error.MissingAuthoredText;
    const changed = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = changed;
}
const Sources = struct {
    reads: usize = 0,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, source: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        const wav = @import("sme-planner-compiler-fixture").meter_wav;
        if (wav.len > limit) return error.ResourceLimitExceeded;
        self.reads += 1;
        if (std.mem.eql(u8, source.path, "mono.wav")) return allocator.dupe(u8, wav);
        const index: usize = for ([_][]const u8{ "stem-0.wav", "stem-1.wav", "stem-2.wav", "stem-3.wav" }, 0..) |path, i| {
            if (std.mem.eql(u8, source.path, path)) break i;
        } else return error.SourceReadFailed;
        const result = try allocator.dupe(u8, wav);
        errdefer allocator.free(result);
        // Four ordinary PCM16 WAV inputs derived before compilation. Distinct
        // time offsets and gains give four independently encoded sound assets;
        // the real Media pipeline, rather than the test, supplies Runtime PCM.
        var offset: usize = 12;
        while (offset + 8 <= wav.len) {
            const size: usize = std.mem.readInt(u32, wav[offset + 4 ..][0..4], .little);
            const data_start = offset + 8;
            if (size > wav.len - data_start) return error.SourceReadFailed;
            if (std.mem.eql(u8, wav[offset..][0..4], "data")) {
                if (size != 192_000 * 2) return error.SourceReadFailed;
                for (0..size / 2) |frame| {
                    const origin = ((frame + index * 997) % (size / 2)) * 2;
                    const sample = std.mem.readInt(i16, wav[data_start + origin ..][0..2], .little);
                    const scaled: i16 = @intCast(@divTrunc(@as(i32, sample), @as(i32, @intCast(index + 1))));
                    std.mem.writeInt(i16, result[data_start + frame * 2 ..][0..2], scaled, .little);
                }
                return result;
            }
            offset = data_start + size + (size % 2);
        }
        return error.SourceReadFailed;
    }
};
fn build(repeated: bool) ![]u8 {
    var text = try f.sourceText(a, .{});
    defer a.free(text);
    try replace(&text, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
    try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
    try replace(&text, "storage=\"streaming\"\nlayers={first=16,count=1}", "storage=\"resident\"\nlayers={first=16,count=1}");
    try replace(&text, "tick=480", "tick=5760");
    try replace(&text, "\nend_tick=5760\n", "\nend_tick=38400\n");
    try replace(&text, "layers={first=", "loop_end=28800\nlayers={first=");
    var sounds: std.Io.Writer.Allocating = .init(a);
    defer sounds.deinit();
    for (0..stems) |i| try sounds.writer.print("[[sounds]]\nid=\"music-stem-{d}\"\nsource=\"stem-{d}.wav\"\n", .{ i, i });
    try replace(&text, "[[sounds]]\nid=\"music-stem\"\nsource=\"mono.wav\"\n", sounds.written());
    for ([_][]const u8{ "source", "fill-a", "fill-b", "target" }) |segment| for (0..stems) |i| {
        const old = try std.fmt.allocPrint(a, "id=\"{s}-layer-{d}\"\nsegment=\"{s}\"\nsound=\"music-stem\"", .{ segment, i, segment });
        defer a.free(old);
        const new = try std.fmt.allocPrint(a, "id=\"{s}-layer-{d}\"\nsegment=\"{s}\"\nsound=\"music-stem-{d}\"", .{ segment, i, segment, i });
        defer a.free(new);
        try replace(&text, old, new);
    };
    if (repeated) try replace(&text, "id=\"b-step\"\nsegment=\"fill-b\"\nentry=\"fill-b-entry\"\nexit=\"fill-b-exit\"", "id=\"b-step\"\nsegment=\"fill-a\"\nentry=\"fill-a-entry\"\nexit=\"fill-a-exit\"");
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
    try t.expectEqual(@as(usize, 5), sources.reads);
    for (loaded.tables.sounds[0..stems], 0..) |sound, i| {
        try t.expectEqual(bank.schema.Storage.streaming, sound.storage);
        try t.expectEqual(@as(u64, 192_000), sound.frames);
        try t.expectEqual(bank.schema.CodecKind.ogg_opus, loaded.tables.codecs[sound.codec].kind);
        for (loaded.tables.sounds[0..i]) |prior| try t.expect(!std.mem.eql(u8, &prior.audio_hash, &sound.audio_hash));
    }
    try t.expectEqual(bank.schema.Storage.resident, loaded.tables.sounds[stems].storage);
    for (loaded.tables.segments[0..4]) |segment| {
        try t.expectEqual(@as(u32, stems), segment.layers.count);
        try t.expectEqual(span, segment.loop_end);
    }
    a.free(result.report.storage_decisions);
    return result.bytes;
}
const ReadBarrier = struct {
    request_id: u64,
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
    const Descriptor = struct { id: u64, hash: [32]u8, length: u64 };
    temporary: std.testing.TmpDir,
    bytes: []u8,
    bank_hash: [32]u8,
    descriptors: [stems]Descriptor,
    files: [stems]?std.Io.File = @splat(null),
    run: *f.Run,
    reads: usize = 0,
    opens: usize = 0,
    closes: usize = 0,
    wrong_owner: bool = false,
    fail_request: ?u64 = null,
    failed_reads: usize = 0,
    worker: ?*PersistentWorker = null,
    read_barrier: ?*ReadBarrier = null,
    fn create(options: Options) !*Files {
        return owned(try build(options.repeated), options.profile);
    }
    fn fresh(self: *Files, profile: music.MusicSnapshotProfileV1) !*Files {
        return owned(try a.dupe(u8, self.bytes), profile);
    }
    fn owned(bytes: []u8, profile: music.MusicSnapshotProfileV1) !*Files {
        errdefer a.free(bytes);
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 32, .snapshot_profile = profile, .streamed_fill_mode = .rolling_high_watermark });
        errdefer run.finish() catch unreachable;
        const self = try a.create(Files);
        errdefer a.destroy(self);
        self.* = .{ .temporary = std.testing.tmpDir(.{}), .bytes = bytes, .bank_hash = loaded.content_hash, .descriptors = undefined, .run = run };
        errdefer self.temporary.cleanup();
        for (loaded.tables.sounds[0..stems], 0..) |sound, i| {
            var path: [32]u8 = undefined;
            try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&path, "{d}.opus", .{i}), .data = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)] });
            self.descriptors[i] = .{ .id = sound.key.id, .hash = sound.audio_hash, .length = sound.blob_length };
        }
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
        for (self.descriptors, 0..) |desc, i| if (desc.id == request.sound_id) {
            if (self.files[i] != null or request.asset_generation != 1402 or request.encoded_bytes != desc.length or !std.mem.eql(u8, &request.bank_hash, &self.bank_hash) or !std.mem.eql(u8, &request.encoded_hash, &desc.hash)) return error.InvalidSource;
            var path: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&path, "{d}.opus", .{i}) catch return error.InvalidSource;
            self.files[i] = self.temporary.dir.openFile(std.testing.io, name, .{}) catch return error.SourceUnavailable;
            self.opens += 1;
            return .{ .token = i + 1, .encoded_bytes = desc.length };
        };
        return error.SourceUnavailable;
    }
    fn read(raw: *anyopaque, token: u64, offset: u64, destination: []u8) music.MusicSourceProviderV1.Error!void {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token == 0 or token > stems) return error.InvalidSource;
        const file = self.files[@intCast(token - 1)] orelse return error.InvalidSource;
        self.reads += 1;
        if (self.run.owner.owned_streaming) |service| for (service.jobs) |job| {
            if (job.state.load(.acquire) != .running) continue;
            if (self.read_barrier) |barrier| if (job.descriptor.group == barrier.request_id) {
                if (!barrier.entered.swap(true, .acq_rel)) while (!barrier.release.load(.acquire)) std.atomic.spinLoopHint();
            };
            if (self.fail_request == job.descriptor.group) {
                self.failed_reads += 1;
                return error.SourceReadFailed;
            }
        };
        const count = file.readPositionalAll(std.testing.io, destination, offset) catch return error.SourceReadFailed;
        if (count != destination.len) return error.SourceReadFailed;
    }
    fn close(raw: *anyopaque, token: u64) music.MusicSourceProviderV1.Error!void {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token == 0 or token > stems) return error.InvalidSource;
        const slot = &self.files[@intCast(token - 1)];
        const file = slot.* orelse return error.InvalidSource;
        file.close(std.testing.io);
        slot.* = null;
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
        try t.expectEqual(@as(usize, stems), self.opens);
    }
    fn finish(self: *Files) !void {
        try self.run.owner.shutdown();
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
            try t.expect(!self.wrong_owner);
            for (self.files) |file| try t.expect(file == null);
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
fn terminalFor(run: *f.Run, ticket: Ticket) !Terminal {
    var accepted: usize = 0;
    var terminal: ?Terminal = null;
    while (try run.owner.pollReceiptV1()) |receipt| {
        if (!std.meta.eql(ticket, receipt.ticket)) continue;
        if (receipt.event == .accepted) accepted += 1 else {
            try t.expect(terminal == null);
            terminal = receipt.event.terminal;
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    return terminal orelse error.MissingTerminal;
}
fn begin(files: *Files) !void {
    try files.load();
    const run = files.run;
    const ticket = try run.owner.start(run.bank.?, f.state_source);
    try run.pump();
    try workerDrain(files);
    try run.pump();
    a.free(try run.render(512));
    try run.pump();
    try t.expect((try terminalFor(run, ticket)) == .executed);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try f.clearReceipts(run);
}
const Route = struct { ticket: Ticket, frames: [3]u64 };
fn prepare(files: *Files) !Route {
    const run = files.run;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    for (0..32) |_| {
        if (run.owner.pending != null) break;
        try workerDrain(files);
        try run.pump();
        if (run.owner.pending != null) break;
        a.free(try run.render(32));
        try run.pump();
    }
    const execution = (run.owner.pending orelse return error.NoPreparedTransition).transition.?;
    try t.expectEqual(@as(u16, 3), execution.cursor.phases.count);
    var result: Route = .{ .ticket = ticket, .frames = undefined };
    for (execution.cursor.phases.slice(), 0..) |phase, i| result.frames[i] = phase.execute_frame;
    try t.expectEqual(span, result.frames[1] - result.frames[0]);
    try t.expectEqual(span, result.frames[2] - result.frames[1]);
    return result;
}
fn decoded(saved: *const music.MusicResidentSnapshotV1) !*codec.Decoded {
    const value = try a.create(codec.Decoded);
    errdefer a.destroy(value);
    try codec.decode(saved.slice(), value);
    return value;
}
fn capturePcm(files: *Files, saved: *music.MusicResidentSnapshotV1) ![]f32 {
    const run = files.run;
    try workerDrain(files);
    try run.pump();
    const frame = run.renderer.renderFrame();
    const ticket = try run.owner.captureStateV1(run.bank.?);
    try t.expectEqual(.pending, try run.owner.pollCaptureStateV1(ticket, saved));
    try run.pump();
    const pcm = try run.render(32);
    errdefer a.free(pcm);
    try run.pump();
    const result = try run.owner.pollCaptureStateV1(ticket, saved);
    try t.expect(result == .ready);
    try t.expectEqual(frame, result.ready.capture_frame);
    try run.owner.acknowledgeCaptureV1(ticket);
    try t.expectError(error.StaleResidentTransaction, run.owner.pollCaptureStateV1(ticket, saved));
    return pcm;
}
fn bounded(run: *f.Run) !void {
    const service = run.owner.owned_streaming.?;
    try t.expectEqual(@as(u32, 8192), service.profile.ring_frames);
    try t.expectEqual(@as(u32, 6144), service.profile.high_frames);
    for (service.slots) |*slot| if (slot.occupied) {
        const ring = &slot.pcm_ring;
        const consumed = ring.consumed.load(.acquire);
        const produced = ring.produced.load(.acquire);
        try t.expect(consumed <= ring.renderProduced() and ring.renderProduced() <= produced);
        try t.expect(produced - consumed <= ring.capacity_frames);
    };
    try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
}
fn handles(run: *f.Run) ![stems]rt.streaming.Handle {
    const group = run.renderer.musicGroup(run.owner.active_group.?).?;
    var result: [stems]rt.streaming.Handle = undefined;
    for (0..stems) |i| result[i] = try run.owner.owned_streaming.?.handleForSource(group.layers[i].stream().?);
    return result;
}
fn expectWrapped(run: *f.Run, wraps: u64) !void {
    for (try handles(run)) |handle| {
        const source = try run.owner.owned_streaming.?.renderSource(handle);
        try t.expect(source.ring.consumed.load(.acquire) >= wraps * source.ring.capacity_frames);
    }
    try bounded(run);
}
fn distanceToTarget(value: *const codec.Decoded) u64 {
    var total: u64 = 0;
    for (value.entries[0..value.header.entry_count]) |entry| total += entry.distance;
    return total;
}
fn expectPcm(expected: []const f32, actual: []const f32) !void {
    try t.expectEqual(expected.len, actual.len);
    for (expected, actual) |x, y| try t.expectApproxEqAbs(x, y, 0.0001);
}
fn recordRemainder(files: *Files, value: *const codec.Decoded, prefix: []const f32) ![]f32 {
    const frames = distanceToTarget(value) + 256;
    const pcm = try a.alloc(f32, @intCast(frames * 2));
    errdefer a.free(pcm);
    @memcpy(pcm[0..prefix.len], prefix);
    var offset = prefix.len;
    while (offset < pcm.len) {
        try workerDrain(files);
        try files.run.pump();
        const count: u32 = @intCast(@min(@as(usize, 256), (pcm.len - offset) / 2));
        const reads = files.reads;
        const next = try files.run.render(count);
        defer a.free(next);
        try t.expectEqual(reads, files.reads);
        @memcpy(pcm[offset..][0..next.len], next);
        offset += next.len;
        try files.run.pump();
        try bounded(files.run);
    }
    try t.expectEqual(f.state_target, (try files.run.owner.snapshotV1()).committed_state);
    try t.expect(f.peak(pcm) > 0.001);
    return pcm;
}
fn reportRestoreFailure(files: *Files, ticket: Ticket, failure: music.MusicRuntimeFailureV1) void {
    const owner = files.run.owner;
    const stage = if (owner.resident_state) |state| @tagName(state.restore_stage) else "none";
    const windows = if (owner.generation) |generation| generation.requestWindowCount(ticket.request_id) else 0;
    std.debug.print("stream fill restore request={d} failed={t} stage={s} request_windows={d}\n", .{ ticket.request_id, failure, stage, windows });
}
const Installed = struct { ticket: Ticket, phase: music.PhaseReceipt, pcm: []f32 };
fn install(files: *Files, saved: *const music.MusicResidentSnapshotV1) !Installed {
    const run = files.run;
    const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try t.expectEqual(.pending, try run.owner.pollRestoreStateV1(ticket));
    try run.pump();
    for (0..64) |_| {
        try workerDrain(files);
        try run.pump();
        const before = run.renderer.renderFrame();
        const pcm = try run.render(32);
        var transferred = false;
        defer if (!transferred) a.free(pcm);
        try run.pump();
        const result = try run.owner.pollRestoreStateV1(ticket);
        if (result == .failed) reportRestoreFailure(files, ticket, result.failed);
        if (result == .installed) {
            try t.expectEqual(before, result.installed.effective_frame);
            const terminal = try terminalFor(run, ticket);
            try t.expect(terminal == .executed);
            try t.expectEqual(result.installed, terminal.executed);
            transferred = true;
            return .{ .ticket = ticket, .phase = result.installed, .pcm = pcm };
        }
        try t.expectEqual(.pending, result);
    }
    return error.RestoreDidNotInstall;
}
fn acknowledgeRestore(files: *Files, ticket: Ticket) !void {
    for (0..32) |_| {
        files.run.owner.acknowledgeRestoreV1(ticket) catch |err| switch (err) {
            error.DrainPending => {
                try step(files, 32);
                continue;
            },
            else => return err,
        };
        try t.expectError(error.StaleResidentTransaction, files.run.owner.pollRestoreStateV1(ticket));
        return;
    }
    return error.RestoreDidNotDrain;
}
fn compareRemainder(files: *Files, value: *const codec.Decoded, installed: Installed, reference: []const f32) !void {
    try expectPcm(reference[0..installed.pcm.len], installed.pcm);
    var offset = installed.pcm.len;
    const target_frame = installed.phase.effective_frame + distanceToTarget(value);
    var entry_frame = installed.phase.effective_frame;
    for (value.entries[0..value.header.entry_count]) |entry| {
        entry_frame += entry.distance;
        // Stop exactly at every retained phase before allowing Render to cross
        // it. Logical commitment must remain the original state until target.
        while (files.run.renderer.renderFrame() < entry_frame + 32) {
            try workerDrain(files);
            try files.run.pump();
            const before = files.run.renderer.renderFrame();
            const end = if (before < entry_frame) entry_frame else entry_frame + 32;
            const count: u32 = @intCast(@min(@as(u64, 256), end - before));
            const next = try files.run.render(count);
            defer a.free(next);
            try expectPcm(reference[offset..][0..next.len], next);
            offset += next.len;
            try t.expectEqual(f.state_source, (try files.run.owner.snapshotV1()).committed_state);
            try files.run.pump();
            try bounded(files.run);
        }
        var phases: usize = 0;
        while (try files.run.owner.pollPhaseReceiptV1()) |phase| {
            if (std.meta.eql(phase.token, installed.phase.token)) continue;
            try t.expectEqual(.executed, phase.outcome);
            try t.expectEqual(entry_frame, phase.effective_frame);
            phases += 1;
        }
        try t.expectEqual(@as(usize, 1), phases);
        const status = try files.run.owner.snapshotV1();
        try t.expectEqual(entry.segment, status.rendering_segment.value());
        try t.expectEqual(if (entry.target) f.state_target else f.state_source, status.committed_state);
        if (!entry.target) try t.expectEqual(@as(u8, entry.occurrence), files.run.owner.confirmed_fill.?.occurrence);
    }
    try t.expectEqual(target_frame + 32, files.run.renderer.renderFrame());
    while (offset < reference.len) {
        try workerDrain(files);
        try files.run.pump();
        const count: u32 = @intCast(@min(@as(usize, 256), (reference.len - offset) / 2));
        const next = try files.run.render(count);
        defer a.free(next);
        try expectPcm(reference[offset..][0..next.len], next);
        offset += next.len;
        try files.run.pump();
    }
    try t.expectEqual(f.state_target, (try files.run.owner.snapshotV1()).committed_state);
    try t.expect(files.run.owner.pending == null);
    try acknowledgeRestore(files, installed.ticket);
    try bounded(files.run);
}

test "stream fill profile restores both repeated long-fill occurrences and their exact remaining PCM" {
    for ([_]usize{ 0, 1 }) |occurrence| {
        const files = try Files.create(.{});
        defer files.finish() catch unreachable;
        try begin(files);
        const route = try prepare(files);
        const cursor: u64 = if (occurrence == 0) 24_704 else 16_448;
        try renderTo(files, route.frames[occurrence] + cursor);
        try expectWrapped(files.run, if (occurrence == 0) 3 else 2);
        const old_handles = try handles(files.run);
        const saved = try a.create(music.MusicResidentSnapshotV1);
        defer a.destroy(saved);
        const prefix = try capturePcm(files, saved);
        defer a.free(prefix);
        const value = try decoded(saved);
        defer a.destroy(value);
        try t.expectEqual(@as(u16, 1), value.header.version);
        try t.expectEqual(@as(u16, 3), value.header.profile_version);
        try t.expectEqual(@as(?u8, @intCast(occurrence)), value.header.fill_occurrence);
        try t.expectEqual(f.segments[1].value(), value.header.physical_segment);
        try t.expectEqual(cursor, value.header.cursor);
        try t.expectEqual(@as(u8, @intCast(2 - occurrence)), value.header.entry_count);
        try t.expectEqual(span - cursor, value.entries[0].distance);
        if (occurrence == 0) {
            try t.expectEqual(f.segments[1].value(), value.entries[0].segment);
            try t.expectEqual(@as(u8, 1), value.entries[0].occurrence);
            try t.expectEqual(span, value.entries[1].distance);
            try t.expect(!value.entries[0].target);
        }
        try t.expect(value.entries[value.header.entry_count - 1].target);
        const reference = try recordRemainder(files, value, prefix);
        defer a.free(reference);
        try t.expect((try terminalFor(files.run, route.ticket)) == .executed);
        try f.clearReceipts(files.run);
        const restored = try install(files, saved);
        defer a.free(restored.pcm);
        try t.expectEqual(f.state_source, (try files.run.owner.snapshotV1()).committed_state);
        const fresh_handles = try handles(files.run);
        for (old_handles) |old| for (fresh_handles) |new| try t.expect(!std.meta.eql(old, new));
        var count: usize = 0;
        var physical_count: usize = 0;
        var later_fill_count: usize = 0;
        for (files.run.owner.generation.?.windows) |entry| if (entry) |window| {
            if (window.retiring or window.request_id != restored.ticket.request_id) continue;
            count += 1;
            if (window.binding.segment != f.segments[1].value()) continue;
            if (window.binding.cue == 0) {
                physical_count += 1;
                try t.expectEqual(cursor, window.binding.source_cursor);
                try t.expectEqual(files.run.owner.active_group.?, window.group.?);
            } else {
                later_fill_count += 1;
                try t.expectEqual(@as(u64, 0), window.binding.source_cursor);
                // The absolute saved occurrence remains one, but a fresh
                // suffix's independent entry-window repetition starts at zero.
                try t.expectEqual(@as(u16, 0), window.binding.occurrence);
                try t.expect(!window.group.?.eql(files.run.owner.active_group.?));
                for (fresh_handles) |physical| try t.expect(!std.meta.eql(physical, window.binding.handle));
            }
        };
        try t.expectEqual((@as(usize, value.header.entry_count) + 1) * stems, count);
        try t.expectEqual(@as(usize, stems), physical_count);
        try t.expectEqual(@as(usize, if (occurrence == 0) stems else 0), later_fill_count);
        try compareRemainder(files, value, restored, reference);
        const fresh = try files.fresh(.stream_fill_v1);
        defer fresh.finish() catch unreachable;
        try fresh.load();
        const fresh_install = try install(fresh, saved);
        defer a.free(fresh_install.pcm);
        try compareRemainder(fresh, value, fresh_install, reference);
    }
}

test "stream fill capture keeps the Render fence prefix when late Control crosses a repeated boundary" {
    const files = try Files.create(.{});
    defer files.finish() catch unreachable;
    try begin(files);
    const route = try prepare(files);
    try renderTo(files, route.frames[1] - 32);
    try workerDrain(files);
    try files.run.pump();
    const saved = try a.create(music.MusicResidentSnapshotV1);
    defer a.destroy(saved);
    const ticket = try files.run.owner.captureStateV1(files.run.bank.?);
    try files.run.pump();
    // The capture gate is still in occurrence zero. Real Render then enters
    // occurrence one before either capture polling or Control collection.
    const prefix = try files.run.render(96);
    defer a.free(prefix);
    const result = try files.run.owner.pollCaptureStateV1(ticket, saved);
    try t.expect(result == .ready);
    try t.expectEqual(route.frames[1] - 32, result.ready.capture_frame);
    try files.run.pump();
    try files.run.owner.acknowledgeCaptureV1(ticket);
    const value = try decoded(saved);
    defer a.destroy(value);
    try t.expectEqual(@as(?u8, 0), value.header.fill_occurrence);
    try t.expectEqual(@as(u8, 1), value.header.executed_prefix);
    try t.expectEqual(span - 32, value.header.cursor);
    try t.expectEqual(@as(u64, 32), value.entries[0].distance);
    try t.expectEqual(@as(u8, 1), value.entries[0].occurrence);
    try t.expectEqual(@as(u8, 1), files.run.owner.confirmed_fill.?.occurrence);
    const reference = try recordRemainder(files, value, prefix);
    defer a.free(reference);
    const fresh = try files.fresh(.stream_fill_v1);
    defer fresh.finish() catch unreachable;
    try fresh.load();
    const restored = try install(fresh, saved);
    defer a.free(restored.pcm);
    try compareRemainder(fresh, value, restored, reference);
}

fn settlePause(files: *Files) !void {
    for (0..32) |_| {
        if ((try files.run.owner.snapshotV1()).state == .paused and files.run.owner.pending == null) return;
        try step(files, 32);
    }
    return error.PauseDidNotExecute;
}
fn resumeFill(files: *Files) !music.PhaseReceipt {
    const ticket = try files.run.owner.submitV1(files.run.bank.?, .@"resume");
    try files.run.pump();
    for (0..64) |_| {
        if ((try files.run.owner.snapshotV1()).state == .playing) break;
        try step(files, 32);
    }
    const terminal = try terminalFor(files.run, ticket);
    try t.expect(terminal == .executed);
    return terminal.executed;
}
test "stream fill settled pause restores its frozen cursor and resumes the selected suffix" {
    const files = try Files.create(.{ .repeated = false });
    defer files.finish() catch unreachable;
    try begin(files);
    const route = try prepare(files);
    try renderTo(files, route.frames[0] + 16_448);
    _ = try files.run.owner.submitV1(files.run.bank.?, .pause);
    try files.run.pump();
    try settlePause(files);
    const frozen = try files.run.control.musicVoiceObservation(files.run.owner.active_group.?);
    try t.expect(frozen.paused and frozen.cursor >= 16_448);
    try f.clearReceipts(files.run);
    const saved = try a.create(music.MusicResidentSnapshotV1);
    defer a.destroy(saved);
    const silence = try capturePcm(files, saved);
    defer a.free(silence);
    try t.expectEqual(@as(f32, 0), f.peak(silence));
    const value = try decoded(saved);
    defer a.destroy(value);
    try t.expectEqual(codec.Mode.paused, value.header.mode);
    try t.expectEqual(frozen.cursor, value.header.cursor);
    try t.expectEqual(@as(?u8, 0), value.header.fill_occurrence);
    const fresh = try files.fresh(.stream_fill_v1);
    defer fresh.finish() catch unreachable;
    try fresh.load();
    const restored = try install(fresh, saved);
    defer a.free(restored.pcm);
    try t.expectEqual(@as(f32, 0), f.peak(restored.pcm));
    try acknowledgeRestore(fresh, restored.ticket);
    const observed = try fresh.run.control.musicVoiceObservation(fresh.run.owner.active_group.?);
    try t.expect(observed.paused);
    try t.expectEqual(frozen.cursor, observed.cursor);
    try t.expectEqual(frozen.loop_epoch, observed.loop_epoch);
    try step(fresh, 256);
    const still = try fresh.run.control.musicVoiceObservation(fresh.run.owner.active_group.?);
    try t.expectEqual(observed.cursor, still.cursor);
    for (observed.layers[0..observed.layer_count], still.layers[0..still.layer_count]) |x, y| try t.expectEqual(x.sample_reads, y.sample_reads);
    try f.clearReceipts(fresh.run);
    const resumed = try resumeFill(fresh);
    for (0..32) |_| {
        if (fresh.run.owner.pending != null) break;
        try step(fresh, 32);
    }
    const suffix = (fresh.run.owner.pending orelse return error.NoPreparedTransition).transition.?;
    try t.expectEqual(@as(u16, 2), suffix.cursor.phases.count);
    try t.expectEqual(f.segments[2].value(), suffix.cursor.phases.items[0].segment);
    try t.expectEqual(resumed.effective_frame + span - frozen.cursor, suffix.cursor.phases.items[0].execute_frame);
    const target_frame = suffix.cursor.phases.items[1].execute_frame;
    try renderTo(fresh, target_frame);
    try t.expectEqual(f.state_source, (try fresh.run.owner.snapshotV1()).committed_state);
    try step(fresh, 32);
    try t.expectEqual(f.state_target, (try fresh.run.owner.snapshotV1()).committed_state);
    try bounded(fresh.run);
}

fn blockRead(files: *Files, barrier: *ReadBarrier) !void {
    files.read_barrier = barrier;
    errdefer files.read_barrier = null;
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
fn expectOldMusic(files: *Files, old: rt.GroupHandle, cursor: u64) !void {
    try t.expectEqual(old, files.run.owner.active_group.?);
    const observed = try files.run.control.musicVoiceObservation(old);
    try t.expect(observed.cursor > cursor);
    try t.expectEqual(f.state_source, (try files.run.owner.snapshotV1()).committed_state);
    try bounded(files.run);
}
test "stream fill restore blocked read cancellation and read failure keep the original route alive" {
    const files = try Files.create(.{});
    defer files.finish() catch unreachable;
    files.worker = try PersistentWorker.create(files.run.owner);
    try begin(files);
    const route = try prepare(files);
    try renderTo(files, route.frames[0] + 16_448);
    const saved = try a.create(music.MusicResidentSnapshotV1);
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    const old = files.run.owner.active_group.?;
    const before = try files.run.control.musicVoiceObservation(old);
    const old_windows = (try files.run.owner.drainStatusV1()).prepared_stream_windows;
    // Prime the actual old rings before holding one new restore decode.
    for (0..4) |_| {
        try workerDrain(files);
        try files.run.pump();
    }
    const cancelled = try files.run.owner.restoreStateV1(files.run.bank.?, saved.slice());
    try files.run.pump();
    const preparation = try files.run.owner.pollRestoreStateV1(cancelled);
    if (preparation == .failed) reportRestoreFailure(files, cancelled, preparation.failed);
    var barrier: ReadBarrier = .{ .request_id = cancelled.request_id };
    try blockRead(files, &barrier);
    var held = true;
    defer if (held) releaseRead(files, &barrier) catch unreachable;
    const pcm = try files.run.render(256);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0.001);
    try files.run.pump();
    try t.expectEqual(.pending, try files.run.owner.pollRestoreStateV1(cancelled));
    try expectOldMusic(files, old, before.cursor);
    try files.run.owner.cancelRestoreV1(cancelled);
    try files.run.pump();
    const cancelled_result = try files.run.owner.pollRestoreStateV1(cancelled);
    try t.expect(cancelled_result == .failed);
    try t.expectEqual(music.MusicRuntimeFailureV1.cancelled, cancelled_result.failed);
    try t.expectError(error.DrainPending, files.run.owner.acknowledgeRestoreV1(cancelled));
    try releaseRead(files, &barrier);
    held = false;
    const cancelled_terminal = try terminalFor(files.run, cancelled);
    try t.expect(cancelled_terminal == .rejected);
    try t.expectEqual(music.MusicRuntimeFailureV1.cancelled, cancelled_terminal.rejected);
    try acknowledgeRestore(files, cancelled);
    try t.expectEqual(old_windows, (try files.run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(u32, 0), files.run.owner.generation.?.requestWindowCount(cancelled.request_id));
    const failed = try files.run.owner.restoreStateV1(files.run.bank.?, saved.slice());
    try files.run.pump();
    files.fail_request = failed.request_id;
    try workerDrain(files);
    files.fail_request = null;
    try files.run.pump();
    try t.expect(files.failed_reads > 0);
    const failed_result = try files.run.owner.pollRestoreStateV1(failed);
    try t.expect(failed_result == .failed);
    try t.expectEqual(music.MusicRuntimeFailureV1.source_io, failed_result.failed);
    const failed_terminal = try terminalFor(files.run, failed);
    try t.expect(failed_terminal == .rejected);
    try t.expectEqual(music.MusicRuntimeFailureV1.source_io, failed_terminal.rejected);
    try acknowledgeRestore(files, failed);
    try t.expectEqual(old_windows, (try files.run.owner.drainStatusV1()).prepared_stream_windows);
    try expectOldMusic(files, old, before.cursor);
    // Cancellation or decoder failure of fresh windows must not poison the
    // already selected old suffix or manufacture an early target commitment.
    try renderTo(files, route.frames[2]);
    try t.expectEqual(f.state_source, (try files.run.owner.snapshotV1()).committed_state);
    try step(files, 32);
    try t.expectEqual(f.state_target, (try files.run.owner.snapshotV1()).committed_state);
}

test "stream fill opt-in leaves resident and direct-stream profile rejection unchanged" {
    try t.expect(!music.capabilities.full_runtime and !music.capabilities.save_restore and !music.capabilities.streaming_runtime);
    try t.expectError(error.InvalidMode, music.MusicRuntimeConfigV1.validate(.{ .snapshot_profile = .stream_fill_v1 }));
    const source = try Files.create(.{});
    defer source.finish() catch unreachable;
    for ([_]music.MusicSnapshotProfileV1{ .resident_v1, .stream_direct_v1 }) |profile| {
        const files = try source.fresh(profile);
        defer files.finish() catch unreachable;
        try begin(files);
        const route = try prepare(files);
        try renderTo(files, route.frames[0] + 64);
        const windows = (try files.run.owner.drainStatusV1()).prepared_stream_windows;
        try t.expectError(error.UnsupportedCapability, files.run.owner.captureStateV1(files.run.bank.?));
        try t.expectEqual(@as(u32, 0), (try files.run.owner.drainStatusV1()).resident_state_transactions);
        try t.expectEqual(windows, (try files.run.owner.drainStatusV1()).prepared_stream_windows);
    }
}

test "stream fill restore cancels every phase of the still-live old suffix exactly once" {
    const files = try Files.create(.{});
    defer files.finish() catch unreachable;
    try begin(files);
    const run = files.run;
    const route = try prepare(files);
    try renderTo(files, route.frames[0] + 16_448);
    const old_block = run.owner.pending.?.block;
    const old_phases = run.owner.pending.?.transition.?.cursor.phases;
    try t.expectEqual(@as(usize, 1), run.owner.pending.?.transition.?.cursor.executedCount());
    const saved = try a.create(music.MusicResidentSnapshotV1);
    defer a.destroy(saved);
    const captured = try capturePcm(files, saved);
    defer a.free(captured);
    const value = try decoded(saved);
    defer a.destroy(value);
    try t.expectEqual(@as(u8, 2), value.header.entry_count);
    // Retain the original request's accepted event, but remove the already
    // acquired fill-entry phase before observing the replacement's effects.
    while (try run.owner.pollPhaseReceiptV1() != null) {}
    const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    var installed: ?Installed = null;
    defer if (installed) |result| a.free(result.pcm);
    var cancellation_frame: ?u64 = null;
    for (0..64) |_| {
        try workerDrain(files);
        try run.pump();
        const before = run.renderer.renderFrame();
        const pcm = try run.render(32);
        var transferred = false;
        defer if (!transferred) a.free(pcm);
        // Read the real old-plan terminal after Render replaces the epoch and
        // before owner collection releases its block. No receipt is invented.
        if (run.owner.resident_state.?.lower) |lower| {
            if (try run.control.pollResidentTransaction(lower)) |result| {
                if (result.outcome == .executed) {
                    const old_result = (try run.control.scheduleResult(old_block)) orelse return error.OldPlanNotTerminal;
                    try t.expectEqual(.superseded_after_partial, old_result.disposition);
                    const cancellation = old_result.cancellation orelse return error.MissingOldCancellation;
                    try t.expectEqual(@as(u32, 1), cancellation.executed_prefix_count);
                    try t.expectEqual(@as(u32, 1), cancellation.cancelled_suffix_start);
                    try t.expectEqual(@as(u32, 2), cancellation.cancelled_suffix_count);
                    cancellation_frame = cancellation.effective_frame;
                }
            }
        }
        try run.pump();
        const result = try run.owner.pollRestoreStateV1(ticket);
        if (result == .failed) reportRestoreFailure(files, ticket, result.failed);
        if (result == .installed) {
            try t.expectEqual(before, result.installed.effective_frame);
            installed = .{ .ticket = ticket, .phase = result.installed, .pcm = pcm };
            transferred = true;
            break;
        }
        try t.expectEqual(.pending, result);
    }
    const restored = installed orelse return error.RestoreDidNotInstall;
    try t.expectEqual(@as(?u64, restored.phase.effective_frame), cancellation_frame);
    try t.expect(restored.phase.effective_frame < route.frames[1]);
    try expectPcm(captured, restored.pcm);
    var cancelled_phases = [_]usize{ 0, 0 };
    var install_phases: usize = 0;
    while (try run.owner.pollPhaseReceiptV1()) |phase| {
        if (std.meta.eql(phase.token, restored.phase.token)) {
            try t.expectEqual(restored.phase, phase);
            install_phases += 1;
            continue;
        }
        const index: usize = if (std.meta.eql(phase.token, old_phases.items[1].token)) 0 else 1;
        try t.expectEqual(old_phases.items[index + 1].token, phase.token);
        try t.expectEqual(.cancelled, phase.outcome);
        try t.expectEqual(restored.phase.effective_frame, phase.effective_frame);
        cancelled_phases[index] += 1;
    }
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &cancelled_phases);
    try t.expectEqual(@as(usize, 1), install_phases);
    var accepted = [_]usize{ 0, 0 };
    var terminal = [_]usize{ 0, 0 };
    while (try run.owner.pollReceiptV1()) |receipt| {
        const index: usize = if (std.meta.eql(receipt.ticket, route.ticket)) 0 else 1;
        if (index == 1) try t.expectEqual(ticket, receipt.ticket);
        if (receipt.event == .accepted) accepted[index] += 1 else {
            terminal[index] += 1;
            if (index == 0) {
                try t.expect(receipt.event.terminal == .rejected);
                try t.expectEqual(music.MusicRuntimeFailureV1.cancelled, receipt.event.terminal.rejected);
            } else {
                try t.expect(receipt.event.terminal == .executed);
                try t.expectEqual(restored.phase, receipt.event.terminal.executed);
            }
        }
    }
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &accepted);
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &terminal);
    try acknowledgeRestore(files, ticket);
    const restored_target = restored.phase.effective_frame + distanceToTarget(value);
    try t.expect(restored_target > route.frames[2] + 32);
    try renderTo(files, route.frames[2] + 32);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(f.segments[1], (try run.owner.snapshotV1()).rendering_segment);
    try renderTo(files, restored_target);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try step(files, 32);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    var restored_phases: usize = 0;
    while (try run.owner.pollPhaseReceiptV1()) |phase| {
        try t.expectEqual(restored.phase.token.plan_id, phase.token.plan_id);
        try t.expectEqual(.executed, phase.outcome);
        try t.expect(!std.meta.eql(old_phases.items[0].token.plan_id, phase.token.plan_id));
        restored_phases += 1;
    }
    try t.expectEqual(@as(usize, 2), restored_phases);
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try bounded(run);
}

test "stream fill capture rejects an observed plan cancelled before its ordered Render fence" {
    const files = try Files.create(.{});
    defer files.finish() catch unreachable;
    try begin(files);
    const run = files.run;
    const route = try prepare(files);
    try renderTo(files, route.frames[0] + 16_448);
    const old_block = run.owner.pending.?.block;
    const saved = try a.create(music.MusicResidentSnapshotV1);
    defer a.destroy(saved);
    saved.length = 0;
    const capture = try run.owner.captureStateV1(run.bank.?);
    const lower = run.owner.resident_state.?.lower.?;
    try t.expectEqual(.pending, try run.owner.pollCaptureStateV1(capture, saved));
    // This is a real lower invalidation of the observed old plan, not a public
    // capture cancellation and not a forged cancelled flag or ledger prefix.
    const cancellation = (try run.control.cancelSchedule(.{ .target = old_block, .requested_frame = run.renderer.renderFrame() })) orelse return error.ExpectedRenderCancellation;
    try run.pump();
    a.free(try run.render(32));
    const cancelled = (try run.control.cancellationResult(cancellation)) orelse return error.CancellationDidNotExecute;
    try t.expectEqual(.cancelled, cancelled.receipt.result);
    try t.expectEqual(@as(u32, 1), cancelled.receipt.executed_prefix_count);
    try t.expectEqual(@as(u32, 1), cancelled.receipt.cancelled_suffix_start);
    try t.expectEqual(@as(u32, 2), cancelled.receipt.cancelled_suffix_count);
    // Acquire the genuine fence terminal before owner reconciliation; the
    // public outcome below must reject exporting the no-longer-live suffix.
    try t.expect((try run.control.pollResidentTransaction(lower)) != null);
    try run.pump();
    const result = try run.owner.pollCaptureStateV1(capture, saved);
    try t.expect(result == .failed);
    try t.expectEqual(@as(u32, 0), saved.length);
    var acknowledged = false;
    for (0..32) |_| {
        run.owner.acknowledgeCaptureV1(capture) catch |err| switch (err) {
            error.DrainPending => {
                try step(files, 32);
                continue;
            },
            else => return err,
        };
        acknowledged = true;
        break;
    }
    try t.expect(acknowledged);
    try t.expectError(error.StaleResidentTransaction, run.owner.pollCaptureStateV1(capture, saved));
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).resident_state_transactions);
    const rejected = try terminalFor(run, route.ticket);
    try t.expect(rejected == .rejected);
    try t.expectEqual(music.MusicRuntimeFailureV1.cancelled, rejected.rejected);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
}

test "stream fill checksum-valid semantic mutations reject before windows and isolate the original route" {
    const files = try Files.create(.{});
    defer files.finish() catch unreachable;
    try begin(files);
    const run = files.run;
    const route = try prepare(files);
    try renderTo(files, route.frames[0] + 16_448);
    const saved = try a.create(music.MusicResidentSnapshotV1);
    defer a.destroy(saved);
    const captured = try capturePcm(files, saved);
    defer a.free(captured);
    const value = try decoded(saved);
    defer a.destroy(value);
    try t.expectEqual(@as(u8, 2), value.header.entry_count);
    try t.expectEqual(@as(u8, 1), value.entries[0].occurrence);
    const tables = run.owner.generation.?.loaded.tables;
    const exit_cue = for (tables.cues) |cue| {
        if (tables.segments[cue.segment].key.id == value.header.physical_segment and cue.frame == span) break cue;
    } else return error.MissingAuthoredExitCue;
    try t.expectEqual(.fill_exit, exit_cue.kind);
    try t.expect(exit_cue.key.id != value.entries[0].cue);
    const old = run.owner.active_group.?;
    const epoch = (try run.owner.snapshotV1()).transport_epoch;
    const old_windows = (try run.owner.drainStatusV1()).prepared_stream_windows;
    try f.clearReceipts(run);
    const mutated = try a.create(music.MusicResidentSnapshotV1);
    defer a.destroy(mutated);
    const Mutation = enum { occurrence, exit_as_entry, cursor, first_distance, later_distance, target_flag, unknown_profile };
    for ([_]Mutation{ .occurrence, .exit_as_entry, .cursor, .first_distance, .later_distance, .target_flag, .unknown_profile }) |mutation| {
        // Re-decode the original real capture each time: exactly one public
        // envelope field changes, and normal encoding computes a valid hash.
        try codec.decode(saved.slice(), value);
        switch (mutation) {
            .occurrence => value.entries[0].occurrence = 0,
            .exit_as_entry => value.entries[0].cue = exit_cue.key.id,
            .cursor => value.entries[0].cursor = 32,
            .first_distance => value.entries[0].distance += 32,
            .later_distance => value.entries[1].distance += 32,
            .target_flag => value.entries[0].target = true,
            .unknown_profile => value.header.profile_version = std.math.maxInt(u16),
        }
        try codec.encode(value, mutated);
        const bytes = mutated.slice();
        const hash = codec.hash(bytes[0 .. bytes.len - 32]);
        try t.expectEqualSlices(u8, &hash, bytes[bytes.len - 32 ..]);
        const credits = run.owner.ingress.credits.load(.acquire);
        const reads = files.reads;
        switch (mutation) {
            .unknown_profile => try t.expectError(error.UnsupportedVersion, run.owner.restoreStateV1(run.bank.?, bytes)),
            .target_flag => try t.expectError(error.InvalidSnapshot, run.owner.restoreStateV1(run.bank.?, bytes)),
            else => {
                // These fields are individually legal in the wire envelope.
                // Selected-route validation rejects their composition during
                // Control admission, before any fresh Service slot is opened.
                const ticket = try run.owner.restoreStateV1(run.bank.?, bytes);
                try t.expectEqual(.pending, try run.owner.pollRestoreStateV1(ticket));
                try run.pump();
                const result = try run.owner.pollRestoreStateV1(ticket);
                try t.expect(result == .failed);
                // validateResidentComposition returns InvalidSnapshot, whose
                // current public failureV1 mapping is invalid_bank.
                try t.expectEqual(music.MusicRuntimeFailureV1.invalid_bank, result.failed);
                // Zero epoch proves resource preparation was never entered;
                // an empty post-cleanup window count alone would not prove it.
                try t.expectEqual(@as(u64, 0), run.owner.resident_state.?.restore_epoch);
                try t.expectEqual(@as(u32, 0), run.owner.generation.?.requestWindowCount(ticket.request_id));
                try t.expectEqual(old_windows, (try run.owner.drainStatusV1()).prepared_stream_windows);
                try t.expectEqual(reads, files.reads);
                const terminal = try terminalFor(run, ticket);
                try t.expect(terminal == .rejected);
                try t.expectEqual(music.MusicRuntimeFailureV1.invalid_bank, terminal.rejected);
                try acknowledgeRestore(files, ticket);
                try t.expectEqual(@as(u32, 0), run.owner.generation.?.requestWindowCount(ticket.request_id));
            },
        }
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).resident_state_transactions);
        try t.expectEqual(old_windows, (try run.owner.drainStatusV1()).prepared_stream_windows);
        try t.expectEqual(credits, run.owner.ingress.credits.load(.acquire));
        try t.expectEqual(old, run.owner.active_group.?);
        const status = try run.owner.snapshotV1();
        try t.expectEqual(epoch, status.transport_epoch);
        try t.expectEqual(f.state_source, status.committed_state);
        try t.expectEqual(f.segments[1], status.rendering_segment);
        try t.expect(run.owner.pending != null);
        try t.expect((try run.owner.pollReceiptV1()) == null);
    }
    // A rejected envelope cannot poison the next legitimate restore. Re-use
    // the untouched bytes in this same still-playing owner and finish its exact
    // retained route through real Worker, Render and acknowledgement gates.
    try codec.decode(saved.slice(), value);
    const restored = try install(files, saved);
    defer a.free(restored.pcm);
    try expectPcm(captured, restored.pcm);
    try acknowledgeRestore(files, restored.ticket);
    const target_frame = restored.phase.effective_frame + distanceToTarget(value);
    try renderTo(files, target_frame);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try step(files, 32);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    try t.expect(run.owner.pending == null);
    try bounded(run);
}
