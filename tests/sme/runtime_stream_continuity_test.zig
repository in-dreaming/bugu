//! New public same-owner consumers. The source compiler produces four complete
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
    failed_reads: usize = 0,
    fn create() !*Files {
        const bytes = try buildFourStems(true);
        errdefer a.free(bytes);
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        const self = try a.create(Files);
        errdefer a.destroy(self);
        self.* = .{ .temporary = std.testing.tmpDir(.{}), .bytes = bytes, .descriptors = undefined, .run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated }) };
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
        if (self.fail_read) {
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
    fn load(self: *Files) !void {
        const ticket = try self.run.owner.loadBankWithSources(self.bytes, self.provider());
        try std.testing.expect(try self.run.owner.workerOneV1());
        const loaded = try self.run.owner.pollLoad(ticket);
        try std.testing.expect(loaded == .ready);
        self.run.bank = loaded.ready.bank;
        try self.run.owner.acknowledgeLoad(ticket);
    }
    fn finish(self: *Files) !void {
        try self.run.owner.shutdown();
        for (0..4) |_| {
            try self.run.pump();
            for (0..source_count) |_| _ = try self.run.owner.workerOneV1();
            const pcm = try self.run.render(256);
            a.free(pcm);
        }
        try self.run.pump();
        for (0..source_count + 2) |_| {
            _ = self.run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => {
                    _ = try self.run.owner.workerOneV1();
                    continue;
                },
                else => return err,
            };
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
        if (!try files.run.owner.workerOneV1()) break;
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
    files.finish() catch |err| std.debug.print("continuity cleanup: {t}\n", .{err});
}
/// Service cancellation completion is accepted after window retirement runs in
/// the same tick. A subsequent Control-only collection can close these now
/// ownerless windows; neither a guessed Render delay nor early lease release
/// is necessary. Assert every owner before taking that one collection step.
fn collectOwnerlessWindows(files: *Files) !void {
    const run = files.run;
    const before = try run.owner.drainStatusV1();
    if (before.prepared_stream_windows == 0) return;
    var count: u32 = 0;
    for (run.owner.generation.?.windows) |maybe| if (maybe) |window| {
        count += 1;
        const handle = window.binding.handle;
        const slot = &run.owner.owned_streaming.?.slots[handle.index];
        try std.testing.expect(slot.occupied);
        try std.testing.expectEqual(handle.generation, slot.generation);
        try std.testing.expect(window.retiring);
        try std.testing.expectEqual(@as(u32, 0), slot.pcm_ring.references.load(.acquire));
        try std.testing.expectEqual(@as(u32, 0), slot.visibility_refs);
        try std.testing.expect(slot.pending_job == null);
    };
    try std.testing.expectEqual(before.prepared_stream_windows, count);
    const frame = run.renderer.renderFrame();
    try run.pump();
    try std.testing.expectEqual(frame, run.renderer.renderFrame());
    try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
}

// Counter failure rejects the request before its already-queued prefetch job
// acknowledges cancellation. Keep the original paused set leased throughout
// actual Worker completion and the subsequent same-frame Control collection.
fn retireFailedFreshSet(files: *Files, request: u64, old: [source_count]audio.runtime.streaming.Handle, paused: audio.runtime.music_group.ContinuityCoordinate) !void {
    const run = files.run;
    try std.testing.expectEqual(@as(u32, 8), (try run.owner.drainStatusV1()).prepared_stream_windows);
    var fresh: usize = 0;
    for (run.owner.generation.?.windows) |maybe| if (maybe) |window| {
        if (window.request_id != request) continue;
        fresh += 1;
        const slot = &run.owner.owned_streaming.?.slots[window.binding.handle.index];
        try std.testing.expect(window.retiring and window.group == null);
        try std.testing.expectEqual(@as(u32, 0), slot.pcm_ring.references.load(.acquire));
    };
    try std.testing.expectEqual(@as(usize, 4), fresh);
    try workerDrain(files); // Real cancelled jobs release their own pins.
    try run.pump(); // Actual Worker completion acceptance.
    for (run.owner.generation.?.windows) |maybe| if (maybe) |window| {
        if (window.request_id != request) continue;
        const slot = &run.owner.owned_streaming.?.slots[window.binding.handle.index];
        try std.testing.expect(window.retiring and window.group == null);
        try std.testing.expectEqual(@as(u32, 0), slot.pcm_ring.references.load(.acquire));
        try std.testing.expectEqual(@as(u32, 0), slot.visibility_refs);
        try std.testing.expect(slot.pending_job == null);
    };
    const frame = run.renderer.renderFrame();
    try run.pump(); // One same-frame collection, only after zero-owner proof.
    try std.testing.expectEqual(frame, run.renderer.renderFrame());
    try std.testing.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try std.testing.expectEqual(paused, run.owner.paused_coordinate.?);
    try std.testing.expectEqual(old, try currentHandles(files));
    const group = run.renderer.musicGroup(run.owner.active_group.?).?;
    try std.testing.expect(group.paused);
    try std.testing.expectEqual(paused.cursor, group.cursor);
    try std.testing.expectEqual(paused.loop_epoch, group.loop_epoch);
    for (old) |handle| _ = try run.owner.owned_streaming.?.openOptions(handle);
    for (run.owner.generation.?.windows) |maybe| if (maybe) |window| try std.testing.expect(window.request_id != request);
}

fn retireGainBinding(files: *Files, block: audio.runtime.scheduler.Handle, program: audio.runtime.layer_spans.ProgramHandle) !void {
    const run = files.run;
    _ = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    // With a pending resume there are two distinct phases: cancellation first,
    // then stop. A playing group needs only the stop gate. External immutable
    // descriptors remain retained until the actual gain terminal is observable.
    for (0..2) |_| {
        const pcm = try run.render(256);
        a.free(pcm);
        run.pump() catch |err| {
            if (err != error.InvalidState) return err;
            // The owner cannot retire the group while this fixture still owns
            // its gain install block/program. Require actual Render retirement
            // evidence before treating that specific collection error as such.
            try std.testing.expect((try run.control.layerProgramResult(program)) != null);
        };
        if ((try run.control.layerProgramResult(program)) != null) break;
    }
    const terminal = (try run.control.layerProgramResult(program)) orelse return error.MissingGainTerminal;
    try std.testing.expectEqual(@as(u16, 1), terminal.track_count);
    try std.testing.expectEqual(.group_stopped, terminal.tracks[0].reason);
    try std.testing.expect(terminal.release_frontier <= run.renderer.renderFrame());
    try run.control.releaseSchedule(block);
    try run.control.releaseLayerProgram(program);
    try run.pump();
    try workerDrain(files);
    try run.pump();
    try collectOwnerlessWindows(files);
    const drained = try run.owner.drainStatusV1();
    try std.testing.expectEqual(@as(u32, 0), drained.prepared_stream_windows);
    try std.testing.expectEqual(@as(u32, 0), drained.source_continuity_descriptors);
    try std.testing.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
}

fn assertAdvanced(run: *f.Run, paused: audio.runtime.music_group.ContinuityCoordinate, phase: music.PhaseReceipt) !void {
    const group = run.renderer.musicGroup(run.owner.active_group.?).?;
    const advanced = try audio.runtime.virtual_voice.predict(paused.cursor, paused.loop_epoch, group.frames, if (group.loop) |loop| .{ .start = loop.start, .end = loop.end } else null, run.renderer.renderFrame() - phase.effective_frame);
    try std.testing.expectEqual(advanced.cursor, group.cursor);
    try std.testing.expectEqual(advanced.loop_epoch, group.loop_epoch);
}

test "R14 real four-stem partial readiness preserves pause coordinate and production SFX until atomic resume" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const adapter = try createAdapter(run, 1);
    const sfx = try adapter.postEvent(71);
    defer finishAdapter(run, adapter, sfx);
    try run.pump();
    try renderAndPump(run, 256);
    const old = try currentHandles(files);
    const paused = try pauseNow(files);
    const before_sfx = try sfxCursor(run, sfx);
    const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    for (0..source_count - 1) |_| try std.testing.expect(try run.owner.workerOneV1());
    try run.pump();
    try std.testing.expect(run.owner.pending == null);
    try renderAndPump(run, 256);
    const group = run.renderer.musicGroup(run.owner.active_group.?).?;
    try std.testing.expect(group.paused);
    try std.testing.expectEqual(paused.cursor, group.cursor);
    try std.testing.expectEqual(paused.loop_epoch, group.loop_epoch);
    try std.testing.expectEqual(old, try currentHandles(files));
    try std.testing.expectEqual(before_sfx + 256, try sfxCursor(run, sfx));
    try workerDrain(files);
    try run.pump();
    const reads = files.reads;
    try renderAndPump(run, 256); // Last fresh stem becomes Render-visible.
    try std.testing.expect(group.paused and run.owner.pending != null);
    try renderAndPump(run, 256); // The all-layer resume now executes.
    try std.testing.expectEqual(reads, files.reads);
    const phase = try executed(run, resume_ticket);
    try assertAdvanced(run, paused, phase);
    try std.testing.expectEqual(paused.transport_epoch + 1, (try run.owner.snapshotV1()).transport_epoch);
    for (old) |handle| try std.testing.expectError(error.StaleStream, run.owner.owned_streaming.?.openOptions(handle));
    try std.testing.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try std.testing.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).source_continuity_descriptors);
    const usage = try run.owner.memoryUsageV1();
    try std.testing.expectEqual(@as(u64, @sizeOf(audio.runtime.source_continuity.Manager)), usage.source_continuity_bytes);
    try std.testing.expect(usage.source_binding_storage_bytes != 0);
    try std.testing.expectEqual(@as(u64, audio.runtime.music_group.max_groups * audio.runtime.music_group.max_layers * @sizeOf(?*const audio.runtime.streaming.Source)), usage.source_binding_render_bytes);
    try std.testing.expect(!(try run.owner.snapshotV1()).complete);
}

test "R14 repeated streamed pause resume crosses a loop with bounded current source and descriptor ownership" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const group = run.renderer.musicGroup(run.owner.active_group.?).?;
    for (0..8) |_| {
        try workerDrain(files);
        try run.pump();
        try renderAndPump(run, 512);
        const old = try currentHandles(files);
        const paused = try pauseNow(files);
        const phase = try resumeNow(files);
        try assertAdvanced(run, paused, phase);
        for (old) |handle| try std.testing.expectError(error.StaleStream, run.owner.owned_streaming.?.openOptions(handle));
        try std.testing.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
        try std.testing.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).source_continuity_descriptors);
        try std.testing.expectEqual(@as(u16, 0), run.control.prepared_groups[run.owner.active_group.?.index].source_ownership.initial_stream_leases);
    }
    try std.testing.expect(group.loop_epoch > 0);
}

test "R14 failed Worker resume preparation preserves original paused sources and permits genuine retry" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const paused = try pauseNow(files);
    const old = try currentHandles(files);
    const ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    files.fail_read = true;
    try workerDrain(files);
    files.fail_read = false;
    try std.testing.expectError(error.SourceReadFailed, run.pump());
    try rejected(run, ticket, .source_io);
    try std.testing.expect(files.failed_reads > 0);
    try std.testing.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    try std.testing.expectEqual(paused, run.owner.paused_coordinate.?);
    try std.testing.expectEqual(old, try currentHandles(files));
    try std.testing.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    _ = try resumeNow(files);
}

test "R14 continuity generation exhaustion releases only fresh candidates before any Render mutation" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const paused = try pauseNow(files);
    const old = try currentHandles(files);
    const manager = run.control.source_continuity_manager.?;
    manager.next_generation = std.math.maxInt(u64);
    const ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try workerDrain(files);
    try run.pump(); // Accept the Worker result without inventing visibility.
    const pcm = try run.render(256);
    a.free(pcm); // Fresh PCM is visible before descriptor allocation is tried.
    try std.testing.expectError(error.ContinuityCapacity, run.pump());
    try rejected(run, ticket, .resource_limit);
    try std.testing.expectEqual(paused, run.owner.paused_coordinate.?);
    try std.testing.expectEqual(old, try currentHandles(files));
    try std.testing.expectEqual(@as(usize, 0), manager.retained());
    try retireFailedFreshSet(files, ticket.request_id, old, paused);
    try std.testing.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
}

test "R14 stop interrupts preparing and published resume and preserves already executed resume truth" {
    const Stage = enum { preparing, published, executed };
    for ([_]Stage{ .preparing, .published, .executed }) |stage| {
        const files = try Files.create();
        defer finishFiles(files);
        try begin(files);
        const run = files.run;
        _ = try pauseNow(files);
        const resume_ticket = try run.owner.submitV1(run.bank.?, .@"resume");
        try run.pump();
        if (stage != .preparing) {
            try workerDrain(files);
            try run.pump();
            try renderAndPump(run, 256); // Visibility, then phase publication.
            try std.testing.expect(run.owner.pending != null);
            try std.testing.expect(run.renderer.musicGroup(run.owner.active_group.?).?.paused);
            if (stage == .executed) {
                const pcm = try run.render(256);
                a.free(pcm); // Actual resume before Control phase collection.
            }
        }
        const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
        try run.pump();
        // Published cancellation owns a separate receipt before stop preparation.
        if (stage == .published) try renderAndPump(run, 256);
        try renderAndPump(run, 256);
        try workerDrain(files);
        try run.pump();
        var resume_terminals: usize = 0;
        var stop_terminals: usize = 0;
        while (try run.owner.pollReceiptV1()) |receipt| if (receipt.event == .terminal) {
            if (receipt.ticket.request_id == resume_ticket.request_id) {
                resume_terminals += 1;
                if (stage == .executed) try std.testing.expect(receipt.event.terminal == .executed) else {
                    try std.testing.expect(receipt.event.terminal == .rejected);
                    try std.testing.expectEqual(music.MusicRuntimeFailureV1.cancelled, receipt.event.terminal.rejected);
                }
            } else if (receipt.ticket.request_id == stop.request_id) {
                stop_terminals += 1;
                try std.testing.expect(receipt.event.terminal == .executed);
            } else return error.UnexpectedReceipt;
        };
        try std.testing.expectEqual(@as(usize, 1), resume_terminals);
        try std.testing.expectEqual(@as(usize, 1), stop_terminals);
        try collectOwnerlessWindows(files);
        const drained = try run.owner.drainStatusV1();
        try std.testing.expectEqual(@as(u32, 0), drained.in_flight_requests);
        try std.testing.expectEqual(@as(u32, 0), drained.prepared_stream_windows);
        try std.testing.expectEqual(@as(u32, 0), drained.source_continuity_descriptors);
        try std.testing.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
    }
}

test "R14 partial fresh Service open capacity failure rolls back while original paused sources stay owned" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const paused = try pauseNow(files);
    const old = try currentHandles(files);
    const service = run.owner.owned_streaming.?;
    const segment = run.owner.generation.?.loaded.tables.segments[0];
    const layer = run.owner.generation.?.loaded.tables.layers[segment.layers.first];
    const asset = try run.owner.generation.?.streamAsset(layer.sound);
    var extra: [42]?audio.runtime.streaming.Handle = @splat(null);
    defer for (&extra) |*value| if (value.*) |handle| {
        service.close(handle) catch {};
    };
    for (&extra, 0..) |*value, i| value.* = try service.open(asset, .{ .generation = f.source.generation, .transport_epoch = paused.transport_epoch, .group = 10000 + i, .layer = layer.key.id, .loop = .{ .start = segment.loop_start, .end = segment.loop_end } });
    try std.testing.expectEqual(@as(usize, 2), service.free_stream_count);
    const ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try std.testing.expectError(error.StreamCapacity, run.pump());
    try rejected(run, ticket, .resource_limit);
    try std.testing.expectEqual(@as(usize, 2), service.free_stream_count);
    try std.testing.expectEqual(paused, run.owner.paused_coordinate.?);
    try std.testing.expectEqual(old, try currentHandles(files));
    try std.testing.expect(run.owner.pending == null and run.owner.resuming_request == null);
    for (&extra) |*value| if (value.*) |handle| {
        try service.close(handle);
        value.* = null;
    };
    _ = try resumeNow(files);
}

test "R14 plan exhaustion after fresh set retention leaves the original paused binding and typed terminal" {
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const paused = try pauseNow(files);
    const old = try currentHandles(files);
    const ticket = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try workerDrain(files);
    try run.pump();
    const pcm = try run.render(256);
    a.free(pcm); // Real visibility precedes the actual plan allocation attempt.
    run.owner.next_plan_id = std.math.maxInt(u64);
    try std.testing.expectError(error.Overflow, run.pump());
    try rejected(run, ticket, .resource_limit);
    try std.testing.expectEqual(paused, run.owner.paused_coordinate.?);
    try std.testing.expectEqual(old, try currentHandles(files));
    try std.testing.expectEqual(@as(usize, 0), run.control.source_continuity_manager.?.retained());
    try retireFailedFreshSet(files, ticket.request_id, old, paused);
    try std.testing.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
}

test "R14 streamed continuity preserves actual prepared gain cursor current gain and remaining ramp" {
    const compiler = @import("sme-layer-span-compile");
    const files = try Files.create();
    defer finishFiles(files);
    try begin(files);
    const run = files.run;
    const group = run.owner.active_group.?;
    const at = try run.control.earliestPlanFrame();
    const anchor = try run.control.layerProgramAnchor(group, at, run.owner.config.context, 1, null);
    const stable_layer = run.owner.generation.?.loaded.tables.layers[run.owner.generation.?.loaded.tables.segments[0].layers.first].key.id;
    var compiled = try compiler.compile(a, anchor, &.{.{ .ordinal = 0, .stable_layer_id = stable_layer, .from = 1, .to = 0.25, .duration = .{ .frames = 4096 } }}, null, .{});
    defer compiled.deinit();
    const program = try run.control.prepareLayerProgram(a, compiled.desc);
    // Reserve an ID from the same monotonic owner for this actual Control
    // producer. Render/scheduler still produce every execution observation.
    const plan_id = run.owner.next_plan_id;
    run.owner.next_plan_id += 1;
    const token: music.PhaseToken = .{ .context = @enumFromInt(run.owner.config.context), .transport_epoch = @enumFromInt((try run.owner.snapshotV1()).transport_epoch), .asset_generation = @enumFromInt(f.source.generation), .plan_id = @enumFromInt(plan_id), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1) };
    const block = try run.control.prepareSchedule(at, at + 1, &.{.{ .identity = .{ .command_id = 1, .token = token, .phase_order = 0, .execute_frame = at, .group_id = plan_id }, .payload = .{ .group_layer_automation = .{ .group = group, .program = program } } }});
    var binding_retired = false;
    defer if (!binding_retired) {
        // Preserve an earlier failed assertion while still honoring the same
        // actual cancellation/stop/descriptor retirement sequence.
        retireGainBinding(files, block, program) catch |err| std.debug.print("gain fixture cleanup: {t}\n", .{err});
    };
    try run.control.submitSchedule(block);
    try run.pump();
    try renderAndPump(run, 256);
    try std.testing.expectEqual(program.generation, (try run.control.musicVoiceObservation(group)).layers[0].automation_generation);
    _ = try pauseNow(files);
    const held = (try run.control.musicVoiceObservation(group)).layers[0];
    try renderAndPump(run, 256);
    const still = (try run.control.musicVoiceObservation(group)).layers[0];
    try std.testing.expectEqual(held.automation_elapsed, still.automation_elapsed);
    try std.testing.expectEqual(@as(u32, @bitCast(held.gain)), @as(u32, @bitCast(still.gain)));
    const phase = try resumeNow(files);
    const resumed = (try run.control.musicVoiceObservation(group)).layers[0];
    try std.testing.expectEqual(program.generation, resumed.automation_generation);
    try std.testing.expectEqual(held.automation_elapsed + run.renderer.renderFrame() - phase.effective_frame, resumed.automation_elapsed);
    try std.testing.expect(resumed.gain < held.gain and resumed.gain > 0.25);
    try std.testing.expect((try run.control.layerProgramResult(program)) == null);
    try retireGainBinding(files, block, program);
    binding_retired = true;
}

test "R14 partial resume unload and shutdown retire private windows with truthful terminals and SFX scope" {
    for ([_]bool{ false, true }) |shutdown| {
        const files = try Files.create();
        defer finishFiles(files);
        try begin(files);
        const run = files.run;
        const adapter = try createAdapter(run, 1);
        const sfx = try adapter.postEvent(71);
        defer finishAdapter(run, adapter, sfx);
        try run.pump();
        try renderAndPump(run, 256);
        _ = try pauseNow(files);
        const ticket = try run.owner.submitV1(run.bank.?, .@"resume");
        try run.pump();
        for (0..2) |_| try std.testing.expect(try run.owner.workerOneV1());
        try run.pump();
        try std.testing.expect(run.owner.pending == null and run.owner.resuming_request != null);
        const before_sfx = try sfxCursor(run, sfx);
        if (shutdown) try run.owner.shutdown() else try std.testing.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
        try run.pump();
        try renderAndPump(run, 256); // Actual shutdown or music-only stop gate.
        try workerDrain(files); // Cancelled remaining jobs acknowledge their pins.
        try run.pump();
        try rejected(run, ticket, if (shutdown) .runtime_stopped else .stale_bank);
        try collectOwnerlessWindows(files);
        const drained = try run.owner.drainStatusV1();
        try std.testing.expectEqual(@as(u32, 0), drained.queued_requests);
        try std.testing.expectEqual(@as(u32, 0), drained.in_flight_requests);
        try std.testing.expectEqual(@as(u32, 0), drained.prepared_stream_windows);
        try std.testing.expectEqual(@as(u32, 0), drained.source_continuity_descriptors);
        if (shutdown) {
            try std.testing.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
        } else {
            try std.testing.expectEqual(@as(u32, 1), run.control.telemetry().live_instances);
            try std.testing.expectEqual(before_sfx + 256, try sfxCursor(run, sfx));
            try std.testing.expectEqual(@as(usize, 0), files.closes); // Live SFX retains bank.
        }
    }
}
