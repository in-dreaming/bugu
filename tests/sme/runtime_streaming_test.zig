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

test "R14 public four streaming stems wait for actual worker PCM before real initial-entry execution" {
    const files = try Files.create();
    defer files.finish() catch |err| {
        std.debug.print("public stream cleanup: {t}\n", .{err});
    };
    try files.load();
    const run = files.run;
    const ticket = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    const accepted = (try run.owner.pollReceiptV1()).?;
    try std.testing.expectEqual(ticket, accepted.ticket);
    try std.testing.expect(accepted.event == .accepted);
    try std.testing.expectEqual(@as(?music.MusicRuntimeReceiptV1, null), try run.owner.pollReceiptV1());
    try std.testing.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    const reads = files.reads;
    const silence = try run.render(256);
    defer a.free(silence);
    try std.testing.expectEqual(@as(f32, 0), f.peak(silence));
    try std.testing.expectEqual(reads, files.reads);
    for (0..source_count) |_| try std.testing.expect(try run.owner.workerOneV1());
    try run.pump();
    try std.testing.expectEqual(@as(?music.MusicRuntimeReceiptV1, null), try run.owner.pollReceiptV1());
    const before = files.reads;
    const pcm = try run.render(512);
    defer a.free(pcm);
    try run.pump();
    const terminal = (try run.owner.pollReceiptV1()).?;
    try std.testing.expectEqual(ticket, terminal.ticket);
    try std.testing.expect(terminal.event == .terminal and terminal.event.terminal == .executed);
    try std.testing.expectEqual(@as(u64, 384), terminal.event.terminal.executed.effective_frame);
    try std.testing.expect(f.peak(pcm) > 0.001);
    try std.testing.expectEqual(before, files.reads);
    try std.testing.expectEqual(.playing, (try run.owner.snapshotV1()).state);
    try std.testing.expectEqual(@as(u32, 4), run.control.telemetry().live_instances);
    const usage = try run.owner.memoryUsageV1();
    try std.testing.expect(usage.source_storage_bytes > 0 and usage.stream_service_bytes > 0 and usage.stream_native_bytes > 0);
}

test "R14 public cold start cancellation keeps source windows until worker and visibility drain" {
    const files = try Files.create();
    defer files.finish() catch |err| {
        std.debug.print("public stream cleanup: {t}\n", .{err});
    };
    try files.load();
    const run = files.run;
    const original = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    var original_cancelled = false;
    var stop_unchanged = false;
    while (try run.owner.pollReceiptV1()) |receipt| if (receipt.event == .terminal) {
        if (receipt.ticket.request_id == original.request_id) original_cancelled = receipt.event.terminal == .rejected and receipt.event.terminal.rejected == .cancelled;
        if (receipt.ticket.request_id == stop.request_id) stop_unchanged = receipt.event.terminal == .unchanged;
    };
    try std.testing.expect(original_cancelled and stop_unchanged);
    const reads = files.reads;
    for (0..source_count) |_| _ = try run.owner.workerOneV1();
    try run.pump();
    const pcm = try run.render(256);
    defer a.free(pcm);
    try run.pump();
    try std.testing.expectEqual(@as(f32, 0), f.peak(pcm));
    try std.testing.expectEqual(reads, files.reads);
    try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try std.testing.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
}

test "R14 public partial provider open failure retains failed close token for worker retry" {
    const files = try Files.create();
    defer files.finish() catch |err| {
        std.debug.print("public stream cleanup: {t}\n", .{err});
    };
    files.fail_open_call = 3;
    files.fail_close_once = true;
    const owner = files.run.owner;
    const ticket = try owner.loadBankWithSources(files.bytes, files.provider());
    try std.testing.expect(try owner.workerOneV1());
    try std.testing.expectEqual(.pending, try owner.pollLoad(ticket));
    try std.testing.expectError(error.SourceCloseFailed, owner.workerOneV1());
    try std.testing.expectEqual(@as(usize, 2), files.opens);
    try std.testing.expectEqual(@as(usize, 0), files.closes);
    try std.testing.expectEqual(.pending, try owner.pollLoad(ticket));
    try std.testing.expect(try owner.workerOneV1());
    try std.testing.expect(try owner.workerOneV1());
    try std.testing.expect(try owner.workerOneV1()); // Skip never-opened records, then acknowledge all closes.
    const failed = try owner.pollLoad(ticket);
    try std.testing.expectEqual(.source_unavailable, failed.failed);
    try std.testing.expectEqual(@as(usize, 2), files.closes);
    try std.testing.expectEqual(@as(usize, 3), files.close_attempts);
    try std.testing.expectEqual(.uninitialized, (try owner.snapshotV1()).state);
    try owner.acknowledgeLoad(ticket);
}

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

test "R14 public four streamed stems and production adapter SFX share stop and music-only unload" {
    const files = try Files.create();
    defer files.finish() catch |err| {
        std.debug.print("public stream cleanup: {t}\n", .{err});
    };
    try files.load();
    const run = files.run;
    const adapter = try createAdapter(run, 2);
    var adapter_live = true;
    defer if (adapter_live) adapter.destroy() catch {};
    const sfx = try adapter.postEvent(71);
    _ = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    for (0..source_count) |_| _ = try run.owner.workerOneV1();
    try run.pump();
    const reads = files.reads;
    const both = try run.render(512);
    defer a.free(both);
    try run.pump();
    try std.testing.expect(f.peak(both) > 0.01);
    try std.testing.expectEqual(reads, files.reads);
    try std.testing.expectEqual(@as(u32, 5), run.control.telemetry().live_instances);
    const group = run.owner.active_group.?;
    try std.testing.expectEqual(@as(u16, 4), run.renderer.musicGroup(group).?.layer_count);
    const before = (try run.owner.snapshotV1()).transport_epoch;
    while (try run.owner.pollReceiptV1() != null) {}
    const pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    try renderAndPump(run, 256);
    var pause_executed = false;
    while (try run.owner.pollReceiptV1()) |receipt| if (receipt.ticket.request_id == pause.request_id and receipt.event == .terminal) {
        pause_executed = receipt.event.terminal == .executed;
    };
    try std.testing.expect(pause_executed);
    try std.testing.expectEqual(before + 1, (try run.owner.snapshotV1()).transport_epoch);
    try std.testing.expect(run.renderer.musicGroup(group).?.paused);
    const sfx_before = try sfxCursor(run, sfx);
    _ = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    const stopped = try run.render(512);
    defer a.free(stopped);
    try run.pump();
    try std.testing.expect(f.peak(stopped[512..]) > 0.01); // SFX after music retirement.
    try std.testing.expectEqual(sfx_before + 512, try sfxCursor(run, sfx));
    try std.testing.expectEqual(@as(u32, 1), run.control.telemetry().live_instances);
    try std.testing.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    for (0..source_count) |_| _ = try run.owner.workerOneV1();
    try run.pump();
    try std.testing.expectEqual(@as(usize, 0), files.closes); // SFX still pins generation.
    const last_sfx = try run.render(256);
    defer a.free(last_sfx);
    try std.testing.expect(f.peak(last_sfx) > 0.01);
    try adapter.stop(sfx, 0);
    try run.pump();
    try renderAndPump(run, 256);
    try std.testing.expect((try adapter.pollCompletion()).?.instance.eql(sfx));
    try adapter.destroy();
    adapter_live = false;
    // Three immutable Control snapshots must release their real owner pins.
    for (0..audio.runtime.snapshot_count + 1) |_| try run.pump();
    files.fail_close_once = true;
    try std.testing.expectError(error.SourceCloseFailed, run.owner.workerOneV1());
    try std.testing.expect((try run.owner.drainStatusV1()).source_close_pending);
    try std.testing.expectEqual(@as(usize, 0), files.closes);
    for (0..source_count) |_| _ = try run.owner.workerOneV1();
    try run.pump();
    try std.testing.expectEqual(.uninitialized, (try run.owner.snapshotV1()).state);
    try std.testing.expectEqual(@as(usize, source_count), files.closes);
    try std.testing.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
}

test "R14 public resident four-stem pause resume preserves production adapter SFX cursor and credits" {
    const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated });
    defer run.finish() catch |err| {
        std.debug.print("resident adapter cleanup: {t}\n", .{err});
    };
    const bytes = try buildFourStems(false);
    defer a.free(bytes);
    const load = try run.owner.loadBank(bytes);
    _ = try run.owner.workerOneV1();
    run.bank = (try run.owner.pollLoad(load)).ready.bank;
    try run.owner.acknowledgeLoad(load);
    const adapter = try createAdapter(run, 1);
    var adapter_live = true;
    defer if (adapter_live) adapter.destroy() catch {};
    const sfx = try adapter.postEvent(71);
    _ = try run.start();
    try std.testing.expectEqual(@as(u32, 5), run.control.telemetry().live_instances);
    const group = run.owner.active_group.?;
    _ = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    try renderAndPump(run, 256);
    const cursor = run.renderer.musicGroup(group).?.cursor;
    const before_sfx = try sfxCursor(run, sfx);
    const paused = try run.render(256);
    defer a.free(paused);
    try run.pump();
    try std.testing.expect(f.peak(paused) > 0.01);
    try std.testing.expectEqual(cursor, run.renderer.musicGroup(group).?.cursor);
    try std.testing.expectEqual(before_sfx + 256, try sfxCursor(run, sfx));
    _ = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try renderAndPump(run, 256);
    try std.testing.expect(!run.renderer.musicGroup(group).?.paused);
    try std.testing.expect(run.renderer.musicGroup(group).?.cursor > cursor);
    try adapter.update(sfx, .{ .instance = sfx, .params = .{ .gain = 0.15 }, .ramp_frames = 8 });
    try adapter.stop(sfx, 0);
    try run.pump();
    try renderAndPump(run, 256);
    // Draining the compatibility host queue cannot consume the adapter terminal.
    while (run.control.pollCompletion() != null) {}
    const leases = (try run.owner.snapshotV1()).outstanding_sample_leases;
    const live = run.control.telemetry().live_instances;
    try std.testing.expectError(error.CommandQueueFull, adapter.postEvent(71));
    try std.testing.expectEqual(live, run.control.telemetry().live_instances);
    try std.testing.expectEqual(leases, (try run.owner.snapshotV1()).outstanding_sample_leases);
    const completed = (try adapter.pollCompletion()).?;
    try std.testing.expect(completed.instance.eql(sfx));
    try std.testing.expectEqual(@as(u64, 71), completed.event);
    try std.testing.expectEqual(audio.runtime.CompletionReason.stopped, completed.reason);
    const next = try adapter.postEvent(71);
    try adapter.stop(next, 0);
    try run.pump();
    try renderAndPump(run, 256);
    _ = try adapter.pollCompletion();
    try adapter.destroy();
    adapter_live = false;
}

test "R14 production adapter full normal ingress rolls back unpublished instance and sample lease" {
    const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated });
    defer run.finish() catch |err| {
        std.debug.print("adapter queue cleanup: {t}\n", .{err});
    };
    try run.load();
    const adapter = try createAdapter(run, 1);
    defer adapter.destroy() catch {};
    for (0..audio.runtime.normal_command_capacity) |_| try run.control.submitBus(.{ .bus = .sfx, .gain = 1, .ramp_frames = 0 });
    const owner = run.owner.generation.?.owners[f.source.sound_sfx_index].referenceCount();
    const live = run.control.telemetry().live_instances;
    try std.testing.expectError(error.CommandQueueFull, adapter.postEvent(71));
    try std.testing.expectEqual(live, run.control.telemetry().live_instances);
    try std.testing.expectEqual(owner, run.owner.generation.?.owners[f.source.sound_sfx_index].referenceCount());
    try std.testing.expectEqual(@as(usize, 0), adapter.active);
    try std.testing.expectEqual(@as(usize, 0), adapter.completion_count);
}

test "R14 cold source failure keeps its typed terminal and cannot starve an adjacent stop" {
    for ([_]bool{ false, true }) |stop_before_failure_collection| {
        const files = try Files.create();
        defer files.finish() catch |err| {
            std.debug.print("failed source cleanup: {t}\n", .{err});
        };
        try files.load();
        const run = files.run;
        const start = try run.owner.start(run.bank.?, f.source.state_calm);
        try run.pump();
        files.fail_read = true;
        for (0..source_count) |_| try std.testing.expect(try run.owner.workerOneV1());
        try std.testing.expectEqual(@as(usize, source_count), files.failed_reads);
        if (!stop_before_failure_collection) {
            try std.testing.expectError(error.SourceReadFailed, run.pump());
            try std.testing.expectEqual(.source_io, (try run.owner.drainStatusV1()).last_error.?);
            try std.testing.expect(run.owner.preparing == null);
            try std.testing.expect(run.owner.generation.?.director.?.desired == null);
        }
        const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
        try run.pump();
        try run.pump(); // Collection retires cancelled, unleased windows.
        var accepted = [_]usize{ 0, 0 };
        var terminal = [_]usize{ 0, 0 };
        while (try run.owner.pollReceiptV1()) |receipt| {
            const index: usize = if (receipt.ticket.request_id == start.request_id) 0 else if (receipt.ticket.request_id == stop.request_id) 1 else return error.UnexpectedTicket;
            if (receipt.event == .accepted) {
                accepted[index] += 1;
            } else {
                terminal[index] += 1;
                if (index == 0) {
                    try std.testing.expect(receipt.event.terminal == .rejected);
                    if (stop_before_failure_collection) {
                        try std.testing.expectEqual(.cancelled, receipt.event.terminal.rejected);
                    } else try std.testing.expectEqual(.source_io, receipt.event.terminal.rejected);
                } else if (stop_before_failure_collection) {
                    try std.testing.expect(receipt.event.terminal == .unchanged);
                } else {
                    try std.testing.expect(receipt.event.terminal == .rejected);
                    try std.testing.expectEqual(.invalid_state, receipt.event.terminal.rejected);
                }
            }
        }
        try std.testing.expectEqualSlices(usize, &.{ 1, 1 }, &accepted);
        try std.testing.expectEqualSlices(usize, &.{ 1, 1 }, &terminal);
        var failed_inputs: usize = 0;
        for (run.owner.inputs[0..run.owner.input_count]) |input| if (input.payload == .worker and input.payload.worker.state == .failed) {
            try std.testing.expectEqual(@as(u16, @intFromEnum(audio.runtime.streaming.stream.Failure.io)), input.payload.worker.failure_code);
            failed_inputs += 1;
        };
        try std.testing.expectEqual(@as(usize, source_count), failed_inputs);
        const drain = try run.owner.drainStatusV1();
        try std.testing.expectEqual(@as(u32, 0), drain.queued_requests);
        try std.testing.expectEqual(@as(u32, 0), drain.in_flight_requests);
        try std.testing.expectEqual(@as(u32, 0), drain.prepared_stream_windows);
        try std.testing.expectEqual(@as(u32, 0), drain.pending_plans);
        try std.testing.expectEqual(@as(usize, source_count), files.opens);
        try std.testing.expectEqual(@as(usize, 0), files.closes); // Bank providers remain generation-owned.
        const reads = files.reads;
        const silence = try run.render(256);
        defer a.free(silence);
        try std.testing.expectEqual(@as(f32, 0), f.peak(silence));
        try std.testing.expectEqual(reads, files.reads);
        try run.pump();
        try std.testing.expectEqual(@as(?music.MusicRuntimeReceiptV1, null), try run.owner.pollReceiptV1());
    }
}

test "R14 unload rejects new sample and event owners while old event retirement remains usable" {
    const files = try Files.create();
    defer files.finish() catch |err| {
        std.debug.print("unload admission cleanup: {t}\n", .{err});
    };
    try files.load();
    const run = files.run;
    const adapter = try createAdapter(run, 2);
    var adapter_live = true;
    defer if (adapter_live) adapter.destroy() catch {};
    const existing = try adapter.postEvent(71);
    const held = try run.owner.acquireSoundV1(run.bank.?, f.source.sound_sfx);
    var held_live = true;
    defer if (held_live) held.release();
    try run.pump();
    try renderAndPump(run, 256);
    try std.testing.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    const references = held.owner.referenceCount();
    const instances = run.control.telemetry().live_instances;
    const seed = adapter.seed;
    try std.testing.expectError(error.InvalidState, run.owner.acquireSoundV1(run.bank.?, f.source.sound_sfx));
    try std.testing.expectError(error.InvalidState, adapter.postEvent(71));
    try std.testing.expectEqual(references, held.owner.referenceCount());
    try std.testing.expectEqual(instances, run.control.telemetry().live_instances);
    try std.testing.expectEqual(seed, adapter.seed);
    try std.testing.expectEqual(@as(usize, 1), adapter.active);
    try std.testing.expectEqual(@as(usize, 0), adapter.completion_count);
    // Closing new admission does not revoke a legitimate instance or its
    // completion credit, and is not a blanket checkBank/adapter.check failure.
    try adapter.update(existing, .{ .instance = existing, .params = .{ .gain = 0.25 }, .ramp_frames = 0 });
    try run.pump();
    const cursor = try sfxCursor(run, existing);
    try renderAndPump(run, 256);
    try std.testing.expect(try sfxCursor(run, existing) > cursor);
    try adapter.stop(existing, 0);
    try run.pump();
    try renderAndPump(run, 256);
    const completion = (try adapter.pollCompletion()).?;
    try std.testing.expect(completion.instance.eql(existing));
    try std.testing.expectEqual(audio.runtime.CompletionReason.stopped, completion.reason);
    try std.testing.expect((try adapter.pollCompletion()) == null);
    try adapter.destroy();
    adapter_live = false;
    try std.testing.expectError(error.InvalidState, createAdapter(run, 1));
    held.release();
    held_live = false;
    for (0..audio.runtime.snapshot_count + 1) |_| try run.pump();
    try std.testing.expect((try run.owner.drainStatusV1()).source_close_pending);
    for (0..source_count) |_| try std.testing.expect(try run.owner.workerOneV1());
    try run.pump();
    const drained = try run.owner.drainStatusV1();
    try std.testing.expectEqual(.uninitialized, (try run.owner.snapshotV1()).state);
    try std.testing.expectEqual(@as(u32, 0), drained.live_instances);
    try std.testing.expectEqual(@as(u32, 0), drained.event_instances);
    try std.testing.expectEqual(@as(u32, 0), drained.prepared_stream_windows);
    try std.testing.expectEqual(@as(usize, source_count), files.closes);
}
