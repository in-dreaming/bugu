//! Stream-direct save-state consumers using the existing real Opus/compiler fixture. The source compiler produces four complete
//! streaming stems and one resident SFX asset; no mixed Segment storage, edited
//! compiled metadata, injected PCM, or invented readiness/phase is used.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const bank = @import("sme-bank");
const f = @import("sme-runtime-v1-fixture");
const a = std.testing.allocator;
const source_count = 4;

fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    const result = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = result;
}
fn buildFourStems(streamed: bool) ![]u8 {
    var text = try a.dupe(u8, f.source.source);
    defer a.free(text);
    if (streamed) try replace(&text, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
    try replace(&text, "layers={first=0,count=2}", "layers={first=0,count=4}");
    try replace(&text, "layers={first=2,count=2}", "layers={first=4,count=4}");
    try replace(&text, "layers={first=4,count=1}", "layers={first=8,count=1}");
    if (streamed) {
        try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
        try replace(&text, "storage=\"streaming\"\nlayers={first=8,count=1}", "storage=\"resident\"\nlayers={first=8,count=1}");
    }
    const first = std.mem.indexOf(u8, text, "[[layers]]").?;
    const end = std.mem.indexOf(u8, text, "[[cues]]").?;
    var layers: std.Io.Writer.Allocating = .init(a);
    defer layers.deinit();
    const sounds = [_][]const u8{ "early-calm-a", "early-calm-b", "early-active-a", "early-active-b" };
    for ([_][]const u8{ "calm", "active" }) |segment| for (sounds, 0..) |sound, i| {
        try layers.writer.print("[[layers]]\nid=\"public-{s}-{d}\"\nsegment=\"early-{s}-segment\"\nsound=\"{s}\"\nbus=\"early-mono\"\n", .{ segment, i, segment, sound });
    };
    try layers.writer.writeAll("[[layers]]\nid=\"early-sfx-layer\"\nsegment=\"early-sfx-asset\"\nsound=\"early-sfx\"\nbus=\"early-mono\"\n");
    const authored = try std.mem.concat(a, u8, &.{ text[0..first], layers.written(), text[end..] });
    defer a.free(authored);
    return f.source.buildSource(a, authored);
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
    descriptors: [source_count]Descriptor,
    files: [source_count]?std.Io.File = @splat(null),
    run: *f.Run,
    reads: usize = 0,
    opens: usize = 0,
    closes: usize = 0,
    open_attempts: usize = 0,
    close_attempts: usize = 0,
    fail_open_call: ?usize = null,
    fail_close_once: bool = false,
    wrong_owner: bool = false,
    fail_read: bool = false,
    fail_request: ?u64 = null,
    worker: ?*PersistentWorker = null,
    read_barrier: ?*ReadBarrier = null,
    failed_reads: usize = 0,
    fn create() !*Files {
        return createProfile(.stream_direct_v1);
    }
    fn createProfile(profile: music.MusicSnapshotProfileV1) !*Files {
        const bytes = try buildFourStems(true);
        errdefer a.free(bytes);
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        const self = try a.create(Files);
        errdefer a.destroy(self);
        self.* = .{ .temporary = std.testing.tmpDir(.{}), .bytes = bytes, .descriptors = undefined, .run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated, .snapshot_profile = profile }) };
        for (loaded.tables.sounds[0..source_count], 0..) |sound, i| {
            try std.testing.expectEqual(bank.schema.Storage.streaming, sound.storage);
            try std.testing.expectEqual(@as(u64, f.source.segment_frames), sound.frames);
            var path: [32]u8 = undefined;
            try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&path, "{d}.opus", .{i}), .data = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)] });
            self.descriptors[i] = .{ .id = sound.key.id, .hash = sound.audio_hash, .length = sound.blob_length };
        }
        try std.testing.expectEqual(@as(u32, 4), loaded.tables.segments[0].layers.count);
        try std.testing.expectEqual(bank.schema.Storage.resident, loaded.tables.sounds[4].storage);
        return self;
    }
    fn provider(self: *Files) music.MusicSourceProviderV1 {
        return .{ .context = self, .open = open, .read_at = read, .close = close };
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
        self.open_attempts += 1;
        if (self.fail_open_call == self.open_attempts) return error.SourceUnavailable;
        for (self.descriptors, 0..) |desc, i| if (desc.id == request.sound_id) {
            if (self.files[i] != null or request.asset_generation != f.source.generation or request.encoded_bytes != desc.length or !std.mem.eql(u8, &request.encoded_hash, &desc.hash)) return error.InvalidSource;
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
        if (token == 0 or token > source_count) return error.InvalidSource;
        const file = self.files[@intCast(token - 1)] orelse return error.InvalidSource;
        self.reads += 1;
        if (self.read_barrier) |barrier| {
            const service = self.run.owner.owned_streaming.?;
            for (service.jobs) |job| if (job.state.load(.acquire) == .running and job.descriptor.group == barrier.request_id) {
                if (!barrier.entered.swap(true, .acq_rel)) while (!barrier.release.load(.acquire)) std.atomic.spinLoopHint();
                break;
            };
        }
        const owned_failure = if (self.fail_request) |request| failure: {
            const service = self.run.owner.owned_streaming.?;
            for (service.jobs) |job| if (job.state.load(.acquire) == .running and job.descriptor.group == request) break :failure true;
            break :failure false;
        } else true;
        if (self.fail_read and owned_failure) {
            self.failed_reads += 1;
            return error.SourceReadFailed;
        }
        const count = file.readPositionalAll(std.testing.io, destination, offset) catch return error.SourceReadFailed;
        if (count != destination.len) return error.SourceReadFailed;
    }
    fn close(raw: *anyopaque, token: u64) music.MusicSourceProviderV1.Error!void {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        self.close_attempts += 1;
        if (self.fail_close_once) {
            self.fail_close_once = false;
            return error.SourceCloseFailed;
        }
        if (token == 0 or token > source_count) return error.InvalidSource;
        const slot = &self.files[@intCast(token - 1)];
        const file = slot.* orelse return error.InvalidSource;
        file.close(std.testing.io);
        slot.* = null;
        self.closes += 1;
    }
    fn threaded() !*Files {
        const self = try create();
        self.worker = try PersistentWorker.create(self.run.owner);
        return self;
    }
    fn workerOne(self: *Files) !bool {
        if (self.worker) |worker| return worker.one();
        return self.run.owner.workerOneV1();
    }
    fn load(self: *Files) !void {
        const ticket = try self.run.owner.loadBankWithSources(self.bytes, self.provider());
        try std.testing.expect(try self.workerOne());
        const loaded = try self.run.owner.pollLoad(ticket);
        try std.testing.expect(loaded == .ready);
        self.run.bank = loaded.ready.bank;
        try self.run.owner.acknowledgeLoad(ticket);
    }
    fn finish(self: *Files) !void {
        try self.run.owner.shutdown();
        for (0..4) |_| {
            try self.run.pump();
            for (0..source_count) |_| _ = try self.workerOne();
            const pcm = try self.run.render(256);
            a.free(pcm);
        }
        try self.run.pump();
        for (0..source_count + 2) |_| {
            _ = self.run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => {
                    _ = try self.workerOne();
                    continue;
                },
                else => return err,
            };
            if (self.worker) |worker| worker.destroy();
            a.destroy(self.run.renderer);
            a.destroy(self.run.control);
            a.destroy(self.run);
            try std.testing.expect(!self.wrong_owner);
            try std.testing.expectEqual(self.opens, self.closes);
            self.temporary.cleanup();
            a.free(self.bytes);
            a.destroy(self);
            return;
        }
        return error.DrainPending;
    }
};
fn renderAndPump(run: *f.Run, frames: u32) !void {
    const pcm = try run.render(frames);
    defer a.free(pcm);
    try run.pump();
}
fn sfxCursor(run: *f.Run, instance: audio.runtime.InstanceHandle) !f32 {
    for (run.renderer.voices) |voice| if (voice.active and voice.instance.eql(instance)) return run.renderer.mixer.voices[voice.handle.index].cursor;
    return error.StaleInstance;
}
fn createAdapter(run: *f.Run, capacity: u16) !*music.RuntimeEventAdapterV1 {
    var choices = [_]music.RuntimeEventChoiceV1{
        .{ .sound_id = f.source.sound_sfx, .switch_value = 0, .gain = 0.1 },
        .{ .sound_id = f.source.sound_sfx, .switch_value = 3, .gain = 0.4 },
    };
    var events = [_]music.RuntimeEventV1{.{ .id = 71, .choices = &choices, .switch_group = 9, .loop = true, .volume_rtpc = .{ .parameter = 5 } }};
    const adapter = try music.RuntimeEventAdapterV1.create(a, run.owner, run.bank.?, &events, .{ .instance_capacity = capacity });
    // Prove nested descriptors are owned instead of retaining these stack views.
    @memset(std.mem.asBytes(&choices), 0);
    @memset(std.mem.asBytes(&events), 0);
    try adapter.setSwitch(9, 3);
    try adapter.setRtpc(5, 0.5);
    return adapter;
}

fn workerDrain(files: *Files) !void {
    // A finite existing Service job queue, not an invented readiness horizon.
    for (0..audio.runtime.streaming.release_profile.job_capacity) |_| {
        if (!try files.workerOne()) break;
    }
}
fn begin(files: *Files) !void {
    try files.load();
    _ = try files.run.owner.start(files.run.bank.?, f.source.state_calm);
    try files.run.pump();
    try workerDrain(files);
    try files.run.pump();
    try renderAndPump(files.run, 512);
    try std.testing.expectEqual(.playing, (try files.run.owner.snapshotV1()).state);
    while (try files.run.owner.pollReceiptV1() != null) {}
}
fn executed(run: *f.Run, ticket: music.MusicRequestTicketV1) !music.PhaseReceipt {
    var accepted_count: usize = 0;
    var terminal_count: usize = 0;
    var phase: ?music.PhaseReceipt = null;
    while (try run.owner.pollReceiptV1()) |receipt| {
        try std.testing.expectEqual(ticket, receipt.ticket);
        switch (receipt.event) {
            .accepted => accepted_count += 1,
            .terminal => |terminal| {
                terminal_count += 1;
                try std.testing.expect(terminal == .executed);
                phase = terminal.executed;
            },
        }
    }
    try std.testing.expectEqual(@as(usize, 1), accepted_count);
    try std.testing.expectEqual(@as(usize, 1), terminal_count);
    return phase.?;
}
fn rejected(run: *f.Run, ticket: music.MusicRequestTicketV1, failure: music.MusicRuntimeFailureV1) !void {
    var accepted_count: usize = 0;
    var terminal_count: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        try std.testing.expectEqual(ticket, receipt.ticket);
        if (receipt.event == .accepted) accepted_count += 1 else {
            terminal_count += 1;
            try std.testing.expect(receipt.event.terminal == .rejected);
            try std.testing.expectEqual(failure, receipt.event.terminal.rejected);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), accepted_count);
    try std.testing.expectEqual(@as(usize, 1), terminal_count);
}
fn pauseNow(files: *Files) !audio.runtime.music_group.ContinuityCoordinate {
    const run = files.run;
    const ticket = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    try renderAndPump(run, 256);
    const phase = try executed(run, ticket);
    const coordinate = run.owner.paused_coordinate.?;
    const group = run.renderer.musicGroup(run.owner.active_group.?).?;
    try std.testing.expectEqual(phase.effective_frame, coordinate.frame);
    try std.testing.expectEqual(group.cursor, coordinate.cursor);
    try std.testing.expectEqual(group.loop_epoch, coordinate.loop_epoch);
    try std.testing.expectEqual(group.mutation_epoch, coordinate.mutation_epoch);
    try std.testing.expect(group.paused);
    try workerDrain(files);
    try run.pump();
    return coordinate;
}
fn resumeNow(files: *Files) !music.PhaseReceipt {
    const run = files.run;
    const ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try workerDrain(files);
    try run.pump();
    // Accepted Worker PCM becomes Render-visible at this real gate. Only its
    // following Control tick can prepare the all-layer resume phase.
    try renderAndPump(run, 256);
    try std.testing.expect(run.renderer.musicGroup(run.owner.active_group.?).?.paused);
    try std.testing.expect(run.owner.pending != null);
    try renderAndPump(run, 256); // Actual resume execution, then collection.
    return executed(run, ticket);
}
fn currentHandles(files: *Files) ![source_count]audio.runtime.streaming.Handle {
    var handles: [source_count]audio.runtime.streaming.Handle = undefined;
    const run = files.run;
    const group = run.renderer.musicGroup(run.owner.active_group.?).?;
    for (0..source_count) |i| handles[i] = try run.owner.owned_streaming.?.handleForSource(group.layers[i].stream().?);
    return handles;
}
fn finishAdapter(run: *f.Run, adapter: *music.RuntimeEventAdapterV1, instance: audio.runtime.InstanceHandle) void {
    adapter.stop(instance, 0) catch {};
    run.pump() catch {};
    renderAndPump(run, 256) catch {};
    while ((adapter.pollCompletion() catch null) != null) {}
    adapter.destroy() catch {};
}
fn finishFiles(files: *Files) void {
    files.finish() catch |err| std.debug.print("stream snapshot cleanup: {t}\n", .{err});
}
const codec = music.ResidentStateCodecV1;
const t = std.testing;
fn newSnapshot() !*music.MusicResidentSnapshotV1 {
    return a.create(music.MusicResidentSnapshotV1);
}
/// Return real PCM at the capture gate as an independently acquired reference.
fn capturePcm(files: *Files, saved: *music.MusicResidentSnapshotV1) ![]f32 {
    const run = files.run;
    try workerDrain(files);
    try run.pump();
    const frame = run.renderer.renderFrame();
    const ticket = try run.owner.captureStateV1(run.bank.?);
    try t.expectEqual(.pending, try run.owner.pollCaptureStateV1(ticket, saved));
    try run.pump();
    const pcm = try run.render(256);
    errdefer a.free(pcm);
    try run.pump();
    const result = try run.owner.pollCaptureStateV1(ticket, saved);
    try t.expect(result == .ready);
    try t.expectEqual(frame, result.ready.capture_frame);
    try run.owner.acknowledgeCaptureV1(ticket);
    return pcm;
}
fn snapshotValue(saved: *const music.MusicResidentSnapshotV1) !*codec.Decoded {
    const decoded = try a.create(codec.Decoded);
    errdefer a.destroy(decoded);
    try codec.decode(saved.slice(), decoded);
    return decoded;
}
fn drainRestore(files: *Files, ticket: music.MusicRequestTicketV1) !void {
    // Bounded existing Worker queue and at most one visibility/retirement gate.
    try workerDrain(files);
    for (0..3) |_| try files.run.pump();
    try files.run.owner.acknowledgeRestoreV1(ticket);
    try t.expectError(error.StaleResidentTransaction, files.run.owner.pollRestoreStateV1(ticket));
}
fn restorePcm(files: *Files, saved: *const music.MusicResidentSnapshotV1) !struct { pcm: []f32, offset: usize, ticket: music.MusicRequestTicketV1 } {
    const run = files.run;
    const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    try workerDrain(files);
    try run.pump();
    // The genuine visibility gate exposes decoded bytes; this does not install.
    try renderAndPump(run, 256);
    const before = run.renderer.renderFrame();
    const pcm = try run.render(512);
    errdefer a.free(pcm);
    try run.pump();
    const result = try run.owner.pollRestoreStateV1(ticket);
    try t.expect(result == .installed);
    try t.expect(result.installed.effective_frame >= before);
    try t.expect(result.installed.effective_frame + 256 <= before + 512);
    try t.expectEqual(result.installed, try executed(run, ticket));
    return .{ .pcm = pcm, .offset = @intCast((result.installed.effective_frame - before) * 2), .ticket = ticket };
}
fn expectPcm(reference: []const f32, actual: []const f32) !void {
    try t.expect(f.peak(reference) > 0.001);
    for (reference, actual[0..reference.len]) |expected, sample| try t.expectApproxEqAbs(expected, sample, 0.0001);
}
fn pumpPastLoop(files: *Files) !void {
    for (0..22) |_| {
        try workerDrain(files);
        try files.run.pump();
        try renderAndPump(files.run, 256);
    }
}

test "stream profile preserves default resident rejection and full capability guards" {
    try t.expect(!music.capabilities.full_runtime and !music.capabilities.save_restore and !music.capabilities.streaming_runtime);
    try t.expectError(error.InvalidMode, music.MusicRuntimeConfigV1.validate(.{ .snapshot_profile = .stream_direct_v1 }));
    const files = try Files.createProfile(.resident_v1);
    defer finishFiles(files);
    try begin(files);
    try t.expectError(error.UnsupportedCapability, files.run.owner.captureStateV1(files.run.bank.?));
}

test "stream ready silence captures semantic2 and installs without windows" {
    const files = try Files.create();
    defer finishFiles(files);
    try files.load();
    const saved = try newSnapshot();
    defer a.destroy(saved);
    const captured = try capturePcm(files, saved);
    defer a.free(captured);
    const value = try snapshotValue(saved);
    defer a.destroy(value);
    try t.expectEqual(@as(u16, 1), value.header.version);
    try t.expectEqual(@as(u16, 2), value.header.profile_version);
    try t.expectEqual(codec.Mode.ready, value.header.mode);
    try t.expectEqual(@as(f32, 0), f.peak(captured));
    const ticket = try files.run.owner.restoreStateV1(files.run.bank.?, saved.slice());
    try files.run.pump();
    try renderAndPump(files.run, 256);
    try t.expect((try files.run.owner.pollRestoreStateV1(ticket)) == .installed);
    _ = try executed(files.run, ticket);
    try t.expectEqual(@as(u32, 0), (try files.run.owner.drainStatusV1()).prepared_stream_windows);
    try drainRestore(files, ticket);
}

test "stream real loop cursor restores identical PCM into same and fresh runtimes" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    try pumpPastLoop(files);
    const saved = try newSnapshot();
    defer a.destroy(saved);
    const reference = try capturePcm(files, saved);
    defer a.free(reference);
    const value = try snapshotValue(saved);
    defer a.destroy(value);
    try t.expect(value.header.cursor != 0 and value.header.loop_epoch != 0);
    const same = try restorePcm(files, saved);
    defer a.free(same.pcm);
    try expectPcm(reference, same.pcm[same.offset..]);
    try drainRestore(files, same.ticket);
    const fresh = try Files.create();
    defer finishFiles(fresh);
    try fresh.load();
    const installed = try restorePcm(fresh, saved);
    defer a.free(installed.pcm);
    try expectPcm(reference, installed.pcm[installed.offset..]);
    try drainRestore(fresh, installed.ticket);
}

test "stream partial four stem readiness keeps old group and immediate SFX running" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const saved = try newSnapshot();
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    try workerDrain(files);
    try run.pump();
    const old = run.owner.active_group.?;
    const adapter = try createAdapter(run, 4);
    const instance = try adapter.postEvent(71);
    defer finishAdapter(run, adapter, instance);
    try run.pump();
    try renderAndPump(run, 256);
    const sfx_before = try sfxCursor(run, instance);
    const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    try t.expectEqual(@as(u32, 8), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expect(try run.owner.workerOneV1());
    try run.pump();
    const old_cursor = run.renderer.musicGroup(old).?.cursor;
    try renderAndPump(run, 256);
    try t.expectEqual(.pending, try run.owner.pollRestoreStateV1(ticket));
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expect(run.renderer.musicGroup(old).?.cursor != old_cursor);
    try t.expect((try sfxCursor(run, instance)) > sfx_before);
    try workerDrain(files);
    try run.pump();
    try renderAndPump(run, 256);
    try renderAndPump(run, 256);
    try t.expect((try run.owner.pollRestoreStateV1(ticket)) == .installed);
    _ = try executed(run, ticket);
    try t.expect(!old.eql(run.owner.active_group.?));
    try t.expect((try sfxCursor(run, instance)) > sfx_before);
    try drainRestore(files, ticket);
}

test "stream paused restore resumes through fresh real windows and recaptures" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    try pumpPastLoop(files);
    _ = try pauseNow(files);
    const saved = try newSnapshot();
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    const decoded = try snapshotValue(saved);
    defer a.destroy(decoded);
    try t.expectEqual(codec.Mode.paused, decoded.header.mode);
    const installed = try restorePcm(files, saved);
    defer a.free(installed.pcm);
    const run = files.run;
    const actual = run.renderer.musicGroup(run.owner.active_group.?).?;
    const coordinate = run.owner.paused_coordinate.?;
    try t.expect(actual.paused and coordinate.paused);
    try t.expectEqual(actual.cursor, coordinate.cursor);
    try t.expectEqual(actual.loop_epoch, coordinate.loop_epoch);
    try t.expectEqual(actual.mutation_epoch, coordinate.mutation_epoch);
    try t.expectEqual(decoded.header.cursor, coordinate.cursor);
    try t.expectEqual(decoded.header.loop_epoch, coordinate.loop_epoch);
    try drainRestore(files, installed.ticket);
    _ = try resumeNow(files);
    try t.expect(!run.renderer.musicGroup(run.owner.active_group.?).?.paused);
    a.free(try capturePcm(files, saved));
    try codec.decode(saved.slice(), decoded);
    try t.expectEqual(codec.Mode.playing, decoded.header.mode);
}

test "stream snapshot identity profile corruption and unsupported routes reject before ingress" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const saved = try newSnapshot();
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    const decoded = try snapshotValue(saved);
    defer a.destroy(decoded);
    const original = decoded.header;
    decoded.header.bank_build_id += 1;
    try codec.encode(decoded, saved);
    try t.expectError(error.StaleAssetGeneration, files.run.owner.restoreStateV1(files.run.bank.?, saved.slice()));
    decoded.header = original;
    decoded.header.profile += 1;
    try codec.encode(decoded, saved);
    try t.expectError(error.UnsupportedCapability, files.run.owner.restoreStateV1(files.run.bank.?, saved.slice()));
    decoded.header = original;
    decoded.header.profile_version = 1;
    try codec.encode(decoded, saved);
    try t.expectError(error.UnsupportedCapability, files.run.owner.restoreStateV1(files.run.bank.?, saved.slice()));
    decoded.header = original;
    decoded.header.path_id = 7;
    try codec.encode(decoded, saved);
    try t.expectError(error.UnsupportedCapability, files.run.owner.restoreStateV1(files.run.bank.?, saved.slice()));
    decoded.header = original;
    try codec.encode(decoded, saved);
    saved.bytes[10] ^= 1;
    try t.expectError(error.InvalidSnapshotChecksum, files.run.owner.restoreStateV1(files.run.bank.?, saved.slice()));
    try t.expectEqual(@as(?music.MusicRuntimeReceiptV1, null), try files.run.owner.pollReceiptV1());
    try t.expectEqual(@as(u32, 0), (try files.run.owner.drainStatusV1()).resident_state_transactions);
}

test "stream cancellation before acceptance and during prefetch retains late Worker ownership" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const saved = try newSnapshot();
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    const old = run.owner.active_group.?;
    const early = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.owner.cancelRestoreV1(early);
    try run.pump();
    try rejected(run, early, .cancelled);
    try drainRestore(files, early);
    const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    try run.owner.cancelRestoreV1(ticket);
    try rejected(run, ticket, .cancelled);
    try t.expectError(error.DrainPending, run.owner.acknowledgeRestoreV1(ticket));
    try t.expectEqual(old, run.owner.active_group.?);
    try workerDrain(files);
    try renderAndPump(run, 256);
    try drainRestore(files, ticket);
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(?music.MusicRuntimeReceiptV1, null), try run.owner.pollReceiptV1());
}

test "stream published cancellation wins actual gate before restore install" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const saved = try newSnapshot();
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    const old = run.owner.active_group.?;
    const cancelled = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    try workerDrain(files);
    try run.pump();
    try renderAndPump(run, 256); // Ready -> published, not installed.
    try run.owner.cancelRestoreV1(cancelled);
    const cancel_gate = run.owner.resident_state.?.invalidation.?;
    try t.expectEqual(@as(u8, 1), run.control.scheduled.intents[cancel_gate.index].state.load(.acquire));
    try run.pump(); // Publish the real Control invalidation before Render claims.
    try t.expectEqual(@as(u8, 2), run.control.scheduled.intents[cancel_gate.index].state.load(.acquire));
    const cancelled_pcm = try run.render(256);
    a.free(cancelled_pcm);
    try t.expectEqual(@as(u8, 3), run.control.scheduled.intents[cancel_gate.index].state.load(.acquire));
    try t.expectEqual(.cancelled, run.control.scheduled.intents[cancel_gate.index].receipt.?.result);
    try run.pump();
    try rejected(run, cancelled, .cancelled);
    try drainRestore(files, cancelled);
    try t.expectEqual(old, run.owner.active_group.?);
}

test "stream unpublished cancellation cannot veto install and later drains as too late" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const saved = try newSnapshot();
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    const old = run.owner.active_group.?;
    const winner = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    try workerDrain(files);
    try run.pump();
    try renderAndPump(run, 256);
    try run.owner.cancelRestoreV1(winner);
    const cancel_gate = run.owner.resident_state.?.invalidation.?;
    const lower = run.owner.resident_state.?.lower.?;
    try t.expectEqual(@as(u8, 1), run.control.scheduled.intents[cancel_gate.index].state.load(.acquire));
    const pcm = try run.render(256); // Control has not published its cancel yet.
    a.free(pcm);
    try t.expectEqual(.executed, (try run.control.pollResidentTransaction(lower)).?.outcome);
    try t.expectEqual(@as(u8, 1), run.control.scheduled.intents[cancel_gate.index].state.load(.acquire));
    try run.owner.cancelRestoreV1(winner); // An executed install cannot be undone.
    try run.pump(); // Collect execution, then publish the still-owned cancel.
    try t.expectEqual(@as(u8, 2), run.control.scheduled.intents[cancel_gate.index].state.load(.acquire));
    const drain_pcm = try run.render(256);
    a.free(drain_pcm);
    try t.expectEqual(@as(u8, 3), run.control.scheduled.intents[cancel_gate.index].state.load(.acquire));
    try t.expectEqual(.too_late, run.control.scheduled.intents[cancel_gate.index].receipt.?.result);
    try run.pump();
    try t.expect((try run.owner.pollRestoreStateV1(winner)) == .installed);
    _ = try executed(run, winner);
    try drainRestore(files, winner);
    try t.expect(!old.eql(run.owner.active_group.?));
}

test "stream restore decode failure retires only fresh request resources" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const saved = try newSnapshot();
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    try workerDrain(files);
    try run.pump();
    const old = run.owner.active_group.?;
    const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    files.fail_request = ticket.request_id;
    files.fail_read = true;
    try workerDrain(files);
    files.fail_read = false;
    try run.pump();
    try t.expect(files.failed_reads > 0);
    try rejected(run, ticket, .source_io);
    try renderAndPump(run, 256);
    try drainRestore(files, ticket);
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
}

test "stream restore partial Service capacity failure closes only its own new slots" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const saved = try newSnapshot();
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    const service = run.owner.owned_streaming.?;
    var held: [audio.runtime.streaming.release_profile.max_streams]audio.runtime.streaming.Handle = undefined;
    var count: usize = 0;
    defer for (held[0..count]) |handle| {
        service.cancel(handle) catch unreachable;
        service.close(handle) catch unreachable;
    };
    while (service.free_stream_count > 2) : (count += 1) {
        held[count] = try service.open(try run.owner.generation.?.streamAsset(0), .{ .generation = run.bank.?.asset_generation, .transport_epoch = 1, .group = 8000 + count, .layer = 9000 + count, .start_cursor = 0, .loop = .{ .start = 0, .end = f.source.segment_frames }, .deadline_frame = run.renderer.renderFrame() + 128, .priority = .imminent_target_fill });
    }
    const old = run.owner.active_group.?;
    const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    try rejected(run, ticket, .resource_limit);
    try drainRestore(files, ticket);
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expectEqual(@as(u16, 2), service.free_stream_count);
    for (held[0..count]) |handle| try t.expect((try service.renderSource(handle)).validate());
}

test "stream shutdown during lower-null preparation drains late workers and transaction" {
    const files = try Files.create();
    errdefer finishFiles(files);
    try begin(files);
    const saved = try newSnapshot();
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    _ = try files.run.owner.restoreStateV1(files.run.bank.?, saved.slice());
    try files.run.pump();
    try t.expectEqual(@as(u32, 8), (try files.run.owner.drainStatusV1()).prepared_stream_windows);
    try files.finish(); // Checks provider closes and zero actual shutdown owners.
}

test "stream profile rejects pending preparation before capture admission and counts bounded storage once" {
    const files = try Files.create();
    defer finishFiles(files);
    try files.load();
    const run = files.run;
    _ = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    try t.expectError(error.UnsupportedCapability, run.owner.captureStateV1(run.bank.?));
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).resident_state_transactions);
    try workerDrain(files);
    try run.pump();
    try renderAndPump(run, 512);
    while (try run.owner.pollReceiptV1() != null) {}
    const before = try run.owner.memoryUsageV1();
    const ticket = try run.owner.captureStateV1(run.bank.?);
    const retained = try run.owner.memoryUsageV1();
    try t.expect(retained.resident_state_storage_bytes > 320 * 1024);
    try t.expectEqual(before.stream_service_bytes, retained.stream_service_bytes);
    try t.expectEqual(before.owner_storage_bytes + retained.resident_state_storage_bytes, retained.owner_storage_bytes);
    const saved = try newSnapshot();
    defer a.destroy(saved);
    try run.pump();
    try renderAndPump(run, 256);
    try t.expect((try run.owner.pollCaptureStateV1(ticket, saved)) == .ready);
    try run.owner.acknowledgeCaptureV1(ticket);
    try t.expectEqual(before.owner_storage_bytes, (try run.owner.memoryUsageV1()).owner_storage_bytes);
}

test "stream delayed publication rejects late install without replacing old music" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const saved = try newSnapshot();
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    const old = run.owner.active_group.?;
    const epoch = (try run.owner.snapshotV1()).transport_epoch;
    const Delayed = struct {
        run: *f.Run,
        block: ?audio.runtime.scheduler.Handle = null,
        failure: ?anyerror = null,
        fn hook(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .after_prepare or self.block != null or self.failure != null) return;
            const state = self.run.owner.resident_state orelse return;
            const block = state.block orelse return;
            const slot = self.run.control.scheduled.get(block) catch |err| {
                self.failure = err;
                return;
            };
            if (slot.state.load(.acquire) != .queued) {
                self.failure = error.ExpectedQueuedRestore;
                return;
            }
            self.block = block;
            // Advance actual callback PCM while Control still owns publication.
            // No requested frame, readiness, receipt or outcome is rewritten.
            const pcm = self.run.render(512) catch |err| {
                self.failure = err;
                return;
            };
            a.free(pcm);
        }
    };
    var delayed: Delayed = .{ .run = run };
    run.owner.test_tick_hook = .{ .context = &delayed, .call = Delayed.hook };
    defer run.owner.test_tick_hook = null;
    const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    try workerDrain(files);
    try run.pump();
    try renderAndPump(run, 256);
    run.owner.test_tick_hook = null;
    if (delayed.failure) |err| return err;
    const block = delayed.block orelse return error.MissingRestorePublication;
    const pcm = try run.render(256);
    defer a.free(pcm);
    const result = (try run.control.scheduleResult(block)) orelse return error.MissingLateResult;
    try t.expectEqual(.late, result.admission.?.disposition);
    try t.expectEqual(@as(u16, 1), result.count);
    try t.expectEqual(.rejected, result.receipts[0].result);
    try t.expectEqual(.late, result.receipts[0].reason);
    try run.pump();
    try rejected(run, ticket, .invalid_state);
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expectEqual(epoch, (try run.owner.snapshotV1()).transport_epoch);
    try t.expect(f.peak(pcm) > 0.001);
    try drainRestore(files, ticket);
}

fn blockRestoreRead(files: *Files, barrier: *ReadBarrier) !void {
    files.read_barrier = barrier;
    const worker = files.worker.?;
    for (0..audio.runtime.streaming.release_profile.job_capacity) |_| {
        worker.begin();
        while (!barrier.entered.load(.acquire) and worker.state.load(.acquire) != .done) std.atomic.spinLoopHint();
        if (barrier.entered.load(.acquire)) return;
        _ = try worker.finish();
    }
    return error.MissingRealProviderRead;
}
fn releaseRestoreRead(files: *Files, barrier: *ReadBarrier) !void {
    barrier.release.store(true, .release);
    _ = try files.worker.?.finish();
    files.read_barrier = null;
}
fn readyRequestCompletion(files: *Files, request: u64) bool {
    for (files.run.owner.owned_streaming.?.jobs) |job| {
        if (job.state.load(.acquire) == .completed and job.descriptor.group == request and job.outcome == .ready) return true;
    }
    return false;
}

test "stream real provider read cancellation keeps running Worker owned until acknowledgment" {
    const files = try Files.threaded();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const saved = try newSnapshot();
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    const old = run.owner.active_group.?;
    const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    var barrier: ReadBarrier = .{ .request_id = ticket.request_id };
    try blockRestoreRead(files, &barrier);
    var released = false;
    defer if (!released) releaseRestoreRead(files, &barrier) catch unreachable;
    try t.expect(run.owner.worker_guard.load(.acquire));
    try run.owner.cancelRestoreV1(ticket);
    try rejected(run, ticket, .cancelled);
    try t.expectError(error.DrainPending, run.owner.acknowledgeRestoreV1(ticket));
    try t.expect(run.owner.generation.?.requestWindowCount(ticket.request_id) != 0);
    try t.expectEqual(old, run.owner.active_group.?);
    try releaseRestoreRead(files, &barrier);
    released = true;
    try workerDrain(files);
    try renderAndPump(run, 256);
    try drainRestore(files, ticket);
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(?music.MusicRuntimeReceiptV1, null), try run.owner.pollReceiptV1());
}

test "stream successful late Worker result is retired after cancellation without replacing old group" {
    const files = try Files.threaded();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const saved = try newSnapshot();
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    const old = run.owner.active_group.?;
    const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    for (0..audio.runtime.streaming.release_profile.job_capacity) |_| {
        if (readyRequestCompletion(files, ticket.request_id)) break;
        if (!try files.workerOne()) return error.MissingReadyWorkerResult;
    }
    try t.expect(readyRequestCompletion(files, ticket.request_id));
    try run.owner.cancelRestoreV1(ticket);
    try t.expectError(error.DrainPending, run.owner.acknowledgeRestoreV1(ticket));
    try rejected(run, ticket, .cancelled);
    try workerDrain(files);
    try renderAndPump(run, 256);
    try drainRestore(files, ticket);
    try t.expectEqual(old, run.owner.active_group.?);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
}

test "stream reserved pause and stop progress while restore provider remains blocked" {
    for ([_]bool{ false, true }) |stop| {
        const files = try Files.threaded();
        defer finishFiles(files);
        try begin(files);
        const run = files.run;
        const saved = try newSnapshot();
        defer a.destroy(saved);
        a.free(try capturePcm(files, saved));
        const old = run.owner.active_group.?;
        const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
        try run.pump();
        var barrier: ReadBarrier = .{ .request_id = ticket.request_id };
        try blockRestoreRead(files, &barrier);
        var released = false;
        defer if (!released) releaseRestoreRead(files, &barrier) catch unreachable;
        const ordinary = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.source.state_active } });
        const priority = try run.owner.submitV1(run.bank.?, if (stop) .{ .stop = .emergency_ramp } else .pause);
        try run.pump();
        try t.expect(run.owner.worker_guard.load(.acquire));
        try t.expectEqual(music.MusicRuntimeFailureV1.cancelled, (try run.owner.pollRestoreStateV1(ticket)).failed);
        try t.expectError(error.DrainPending, run.owner.acknowledgeRestoreV1(ticket));
        try renderAndPump(run, 512);
        try t.expect(run.owner.worker_guard.load(.acquire));
        if (stop) {
            try t.expect(run.renderer.musicGroup(old) == null or run.renderer.musicGroup(old).?.state == .finished);
        } else try t.expect(run.renderer.musicGroup(old).?.paused);
        var restore_accepted: usize = 0;
        var restore_terminal: usize = 0;
        var ordinary_accepted: usize = 0;
        var ordinary_terminal: usize = 0;
        var priority_accepted: usize = 0;
        var priority_terminal: usize = 0;
        var last_accepted: u64 = 0;
        while (try run.owner.pollReceiptV1()) |receipt| {
            if (receipt.event == .accepted) {
                try t.expect(receipt.ticket.request_id > last_accepted);
                last_accepted = receipt.ticket.request_id;
            }
            if (std.meta.eql(receipt.ticket, ticket)) {
                if (receipt.event == .accepted) restore_accepted += 1 else {
                    restore_terminal += 1;
                    try t.expectEqual(music.MusicRuntimeFailureV1.cancelled, receipt.event.terminal.rejected);
                }
            } else if (std.meta.eql(receipt.ticket, ordinary)) {
                if (receipt.event == .accepted) ordinary_accepted += 1 else {
                    ordinary_terminal += 1;
                    try t.expectEqual(music.MusicRuntimeFailureV1.request_in_progress, receipt.event.terminal.rejected);
                }
            } else if (std.meta.eql(receipt.ticket, priority)) {
                if (receipt.event == .accepted) priority_accepted += 1 else {
                    priority_terminal += 1;
                    try t.expect(receipt.event.terminal == .executed);
                }
            } else return error.UnexpectedTicket;
        }
        for ([_]usize{ restore_accepted, restore_terminal, ordinary_accepted, ordinary_terminal, priority_accepted, priority_terminal }) |count| try t.expectEqual(@as(usize, 1), count);
        try releaseRestoreRead(files, &barrier);
        released = true;
        try workerDrain(files);
        try renderAndPump(run, 256);
        try drainRestore(files, ticket);
        if (!stop) try t.expectEqual(old, run.owner.active_group.?);
    }
}

test "stream shutdown while real provider read is running keeps pending ownership until Worker exits" {
    const files = try Files.threaded();
    errdefer finishFiles(files);
    try begin(files);
    const run = files.run;
    const saved = try newSnapshot();
    defer a.destroy(saved);
    a.free(try capturePcm(files, saved));
    const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    var barrier: ReadBarrier = .{ .request_id = ticket.request_id };
    try blockRestoreRead(files, &barrier);
    var released = false;
    defer if (!released) releaseRestoreRead(files, &barrier) catch unreachable;
    try run.owner.shutdown();
    try t.expect(run.owner.worker_guard.load(.acquire));
    try t.expectError(error.DrainPending, run.owner.destroyQuiescent());
    try t.expect(run.owner.generation.?.requestWindowCount(ticket.request_id) != 0);
    try releaseRestoreRead(files, &barrier);
    released = true;
    try files.finish();
}

test "stream fresh Ready restore rejects pause without damage and stop cancels without fake execution" {
    const saved = try newSnapshot();
    defer a.destroy(saved);
    {
        const source = try Files.create();
        defer finishFiles(source);
        try begin(source);
        a.free(try capturePcm(source, saved));
    }
    for ([_]bool{ false, true }) |stop| {
        const files = try Files.threaded();
        defer finishFiles(files);
        try files.load();
        const run = files.run;
        try t.expect(run.owner.active_group == null);
        const restore = try run.owner.restoreStateV1(run.bank.?, saved.slice());
        try run.pump();
        var barrier: ReadBarrier = .{ .request_id = restore.request_id };
        try blockRestoreRead(files, &barrier);
        var released = false;
        defer if (!released) releaseRestoreRead(files, &barrier) catch unreachable;
        const action = try run.owner.submitV1(run.bank.?, if (stop) .{ .stop = .emergency_ramp } else .pause);
        try run.pump();
        try t.expect(run.owner.worker_guard.load(.acquire));
        var restore_accepted: usize = 0;
        var restore_terminal: usize = 0;
        var action_accepted: usize = 0;
        var action_terminal: usize = 0;
        while (try run.owner.pollReceiptV1()) |receipt| {
            if (std.meta.eql(receipt.ticket, restore)) {
                if (receipt.event == .accepted) restore_accepted += 1 else {
                    restore_terminal += 1;
                    try t.expect(stop);
                    try t.expectEqual(music.MusicRuntimeFailureV1.cancelled, receipt.event.terminal.rejected);
                }
            } else if (std.meta.eql(receipt.ticket, action)) {
                if (receipt.event == .accepted) action_accepted += 1 else {
                    action_terminal += 1;
                    if (stop) try t.expect(receipt.event.terminal == .unchanged) else try t.expectEqual(music.MusicRuntimeFailureV1.invalid_state, receipt.event.terminal.rejected);
                }
            } else return error.UnexpectedTicket;
        }
        try t.expectEqual(@as(usize, 1), restore_accepted);
        try t.expectEqual(@as(usize, @intFromBool(stop)), restore_terminal);
        try t.expectEqual(@as(usize, 1), action_accepted);
        try t.expectEqual(@as(usize, 1), action_terminal);
        if (stop) {
            try t.expectEqual(music.MusicRuntimeFailureV1.cancelled, (try run.owner.pollRestoreStateV1(restore)).failed);
            try t.expectError(error.DrainPending, run.owner.acknowledgeRestoreV1(restore));
        } else {
            try t.expectEqual(.pending, try run.owner.pollRestoreStateV1(restore));
            try t.expect(!run.owner.resident_state.?.cancel_requested);
        }
        try releaseRestoreRead(files, &barrier);
        released = true;
        try workerDrain(files);
        try run.pump();
        try renderAndPump(run, 256);
        try renderAndPump(run, 256);
        if (stop) {
            try t.expect(run.owner.active_group == null);
            try t.expectEqual(@as(?music.MusicRuntimeReceiptV1, null), try run.owner.pollReceiptV1());
        } else {
            try t.expect((try run.owner.pollRestoreStateV1(restore)) == .installed);
            const receipt = (try run.owner.pollReceiptV1()) orelse return error.MissingRestoreTerminal;
            try t.expectEqual(restore, receipt.ticket);
            try t.expect(receipt.event == .terminal and receipt.event.terminal == .executed);
            try t.expect(run.owner.active_group != null);
        }
        try drainRestore(files, restore);
    }
}
