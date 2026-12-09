//! Uncompiled public fault-reconciliation candidate. Real encoded media only.
//! New public same-owner consumers. The source compiler produces four complete
//! streaming stems and one resident SFX asset; no mixed Segment storage, edited
//! compiled metadata, injected PCM, or invented readiness/phase is used.
// Keep the authored public fallback consumers in this same ordinary test root.
// Both use the identical SME module graph, target, optimization and runner.
comptime {
    _ = @import("runtime_authored_emergency_test.zig");
}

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
        return createBank(try buildFourStems(true), .{ .kind = .offline, .control_driver = .integrated }, 4);
    }
    fn createBank(bytes: []u8, config: music.MusicRuntimeConfigV1, layers: u32) !*Files {
        errdefer a.free(bytes);
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        const self = try a.create(Files);
        errdefer a.destroy(self);
        self.* = .{ .temporary = std.testing.tmpDir(.{}), .bytes = bytes, .descriptors = undefined, .run = try f.Run.create(config) };
        for (loaded.tables.sounds[0..source_count], 0..) |sound, i| {
            try std.testing.expectEqual(bank.schema.Storage.streaming, sound.storage);
            try std.testing.expectEqual(@as(u64, f.source.segment_frames), sound.frames);
            var path: [32]u8 = undefined;
            try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&path, "{d}.opus", .{i}), .data = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)] });
            self.descriptors[i] = .{ .id = sound.key.id, .hash = sound.audio_hash, .length = sound.blob_length };
        }
        try std.testing.expectEqual(layers, loaded.tables.segments[0].layers.count);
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

fn beginPlaying(files: *Files) !music.MusicRequestTicketV1 {
    try files.load();
    const run = files.run;
    const ticket = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    for (0..source_count) |_| try std.testing.expect(try run.owner.workerOneV1());
    try run.pump();
    try renderAndPump(run, 512);
    var terminals: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket) and receipt.event == .terminal) {
        try std.testing.expect(receipt.event.terminal == .executed);
        terminals += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), terminals);
    try std.testing.expectEqual(.playing, (try run.owner.snapshotV1()).state);
    return ticket;
}
fn drainRetirement(files: *Files) !void {
    // Existing fixed queue capacities bound all cancelled jobs/visibility leases.
    for (0..source_count + 3) |_| {
        _ = try files.run.owner.workerOneV1();
        try renderAndPump(files.run, 256);
    }
    try files.run.pump();
}

test "R14 actual four-stem underrun preserves executed receipt and SFX while terminal retires ownership" {
    const files = try Files.create();
    defer files.finish() catch @panic("stream fault cleanup failed");
    const original = try beginPlaying(files);
    const run = files.run;
    const old_group = run.owner.active_group.?;
    const healthy = run.renderer.stream_starvation.read();
    try healthy.requireValid();
    try std.testing.expectEqual(@as(u64, 0), healthy.value);
    try std.testing.expectEqual(.events, music.trace.metrics.descriptor(.stream_starvation).unit);
    const adapter = try createAdapter(run, 1);
    var adapter_live = true;
    defer if (adapter_live) adapter.destroy() catch {};
    const sfx = try adapter.postEvent(71);
    try run.pump();
    const reads = files.reads;
    const pcm = try run.render(2048); // No Worker: genuinely exhaust all required rings.
    defer a.free(pcm);
    try std.testing.expectEqual(reads, files.reads);
    const terminal = (try run.control.musicGroupTerminal(old_group)).?;
    try std.testing.expectEqual(.underrun, terminal.reason);
    const measured_fault = run.renderer.stream_starvation.read();
    try measured_fault.requireValid();
    try std.testing.expectEqual(healthy.value + 1, measured_fault.value);
    try std.testing.expect(measured_fault.sample_count > healthy.sample_count);
    try std.testing.expect(f.peak(pcm[pcm.len - 256 ..]) > 0.001); // SFX survives.
    const sfx_before = try sfxCursor(run, sfx);
    try run.pump();
    const status = try run.owner.snapshotV1();
    const fault = status.stream_fault.?;
    try std.testing.expectEqual(terminal.boundary_frame, fault.boundary_frame);
    try std.testing.expectEqual(terminal.last_sample_frame, fault.last_sample_frame);
    try std.testing.expectEqual(old_group.generation, fault.group_incarnation);
    try std.testing.expect(fault.cursor != null and fault.loop_epoch != null and fault.layer != null);
    try std.testing.expectEqual(@as(u64, 1), status.stream_fault_count);
    try std.testing.expect(!status.complete);
    try std.testing.expectEqual(@as(?audio.runtime.GroupHandle, null), run.owner.active_group);
    while (try run.owner.pollReceiptV1()) |receipt| try std.testing.expect(!std.meta.eql(receipt.ticket, original));
    try renderAndPump(run, 256);
    try std.testing.expectEqual(sfx_before + 256, try sfxCursor(run, sfx));
    try drainRetirement(files);
    try std.testing.expectEqual(@as(u64, 1), (try run.owner.snapshotV1()).stream_fault_count);
    try std.testing.expect(!(try run.owner.snapshotV1()).stream_fault_group_retirement_pending);
    try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try adapter.stop(sfx, 0);
    try run.pump();
    try renderAndPump(run, 256);
    try std.testing.expect((try adapter.pollCompletion()).?.instance.eql(sfx));
    try adapter.destroy();
    adapter_live = false;
}

test "R14 missing actual fault queue detail cannot block durable underrun retirement" {
    const files = try Files.create();
    defer files.finish() catch @panic("missing-detail cleanup failed");
    _ = try beginPlaying(files);
    const run = files.run;
    const group = run.owner.active_group.?;
    const pcm = try run.render(2048);
    defer a.free(pcm);
    const terminal = (try run.control.musicGroupTerminal(group)).?;
    try std.testing.expectEqual(.underrun, terminal.reason);
    // Deliberately remove a REAL diagnostic through the pre-existing host poll.
    // This tests unavailable detail, not a fabricated fault or queue overflow.
    const removed = run.control.pollStreamFault().?;
    try std.testing.expect(removed.group.eql(group));
    try std.testing.expectEqual(@as(?audio.runtime.StreamFault, null), run.control.pollStreamFault());
    try run.pump();
    const status = try run.owner.snapshotV1();
    try std.testing.expectEqual(terminal.boundary_frame, status.stream_fault.?.boundary_frame);
    try std.testing.expectEqual(@as(?u64, null), status.stream_fault.?.cursor);
    try std.testing.expectEqual(@as(?u64, null), status.stream_fault.?.loop_epoch);
    try std.testing.expectEqual(@as(?u16, null), status.stream_fault.?.layer);
    try std.testing.expectEqual(@as(u64, 0), status.stream_fault_details_dropped);
    try drainRetirement(files);
    try std.testing.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    try std.testing.expect(!(try run.owner.snapshotV1()).stream_fault_group_retirement_pending);
}

fn prepareRealTransition(files: *Files) !music.MusicRequestTicketV1 {
    const run = files.run;
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.source.state_active } });
    try run.pump();
    // The active set has one refill per stem; target set has one initial job.
    for (0..source_count * 2) |_| _ = try run.owner.workerOneV1();
    try run.pump();
    try std.testing.expect(run.owner.pending != null);
    return ticket;
}

test "R14 source underrun cancels pending suffix without rewriting prior start terminal" {
    const files = try Files.create();
    defer files.finish() catch @panic("transition fault cleanup failed");
    const original = try beginPlaying(files);
    const run = files.run;
    const target = try prepareRealTransition(files);
    const pcm = try run.render(3072); // Source exhausts before the next bar.
    defer a.free(pcm);
    try run.pump();
    try std.testing.expect((try run.owner.snapshotV1()).stream_fault != null);
    try renderAndPump(run, 256); // Execute the real cancellation gate.
    try drainRetirement(files);
    var target_terminal: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        try std.testing.expect(!std.meta.eql(receipt.ticket, original));
        if (std.meta.eql(receipt.ticket, target) and receipt.event == .terminal) {
            try std.testing.expect(receipt.event.terminal == .rejected);
            target_terminal += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), target_terminal);
    try std.testing.expectEqual(@as(?audio.runtime.GroupHandle, null), run.owner.active_group);
    try std.testing.expectEqual(f.source.state_calm, (try run.owner.snapshotV1()).committed_state);
}

test "R14 ended-source transition is atomically rejected then drained before a new start incarnation" {
    const files = try Files.create();
    defer files.finish() catch @panic("rejected-transition restart cleanup failed");
    _ = try beginPlaying(files);
    const run = files.run;
    const old = run.owner.active_group.?;
    const target = try prepareRealTransition(files);
    const block = run.owner.pending.?.block;
    const pcm = try run.render(@intCast(f.source.bar_frames));
    defer a.free(pcm);
    try std.testing.expectEqual(.underrun, (try run.control.musicGroupTerminal(old)).?.reason);
    // The transition contains an atomic source stop + target start. The source
    // already ended, so Render rejects BOTH; no replacement entry is assumed.
    const result = (try run.control.scheduleResult(block)).?;
    try std.testing.expectEqual(@as(u16, 2), result.count);
    for (result.receipts[0..result.count]) |record| {
        try std.testing.expectEqual(.rejected, record.result);
        try std.testing.expectEqual(.invalid_state, record.reason);
    }
    try run.pump();
    try std.testing.expectEqual(@as(?audio.runtime.GroupHandle, null), run.owner.active_group);
    const failed = try run.owner.snapshotV1();
    try std.testing.expectEqual(f.source.state_calm, failed.committed_state);
    try std.testing.expectEqual(@as(u64, 1), failed.stream_fault_count);
    try std.testing.expectEqual(old.generation, failed.stream_fault.?.group_incarnation);
    var rejected: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, target) and receipt.event == .terminal) {
        try std.testing.expect(receipt.event.terminal == .rejected);
        try std.testing.expectEqual(.cancelled, receipt.event.terminal.rejected);
        rejected += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), rejected);
    try drainRetirement(files);
    // Both former active and target sets may still own cancelled Worker jobs.
    // Drain the actual bounded queue rather than assuming four fresh jobs next.
    for (0..audio.runtime.streaming.release_profile.job_capacity) |_| {
        if (!try run.owner.workerOneV1()) break;
    }
    try renderAndPump(run, 256);
    try run.pump();
    try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try std.testing.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    const restarted = try run.owner.start(run.bank.?, f.source.state_active);
    try run.pump();
    for (0..source_count) |_| try std.testing.expect(try run.owner.workerOneV1());
    try run.pump();
    try renderAndPump(run, 512);
    try expectExecuted(run, restarted);
    try std.testing.expect(run.owner.active_group != null);
    const current = run.owner.active_group.?;
    try std.testing.expect(!old.eql(current));
    const status = try run.owner.snapshotV1();
    try std.testing.expectEqual(.playing, status.state);
    try std.testing.expectEqual(f.source.state_active, status.committed_state);
    try std.testing.expectEqual(@as(u64, 1), status.stream_fault_count);
    try std.testing.expectEqual(old.generation, status.stream_fault.?.group_incarnation);
    try run.pump();
    try std.testing.expect(run.owner.active_group.?.eql(current));
}

test "R14 underrun followed by unload or shutdown retains actual terminal and drains provider" {
    for (0..2) |mode| {
        const files = try Files.create();
        defer files.finish() catch @panic("lifecycle fault cleanup failed");
        _ = try beginPlaying(files);
        const run = files.run;
        const pcm = try run.render(2048);
        defer a.free(pcm);
        // Collect the actual underrun before lifecycle ownership changes.
        try run.pump();
        if (mode == 0) {
            run.owner.unloadBank(run.bank.?) catch |err| if (err != error.DrainPending) return err;
        } else try run.owner.shutdown();
        try drainRetirement(files);
        const status = try run.owner.snapshotV1();
        try std.testing.expectEqual(@as(u64, 1), status.stream_fault_count);
        try std.testing.expect(!status.stream_fault_group_retirement_pending);
        try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    }
}

test "R14 reserved stop after an actual underrun has one truthful terminal and no forged execution" {
    const files = try Files.create();
    defer files.finish() catch @panic("reserved-stop cleanup failed");
    const original = try beginPlaying(files);
    const run = files.run;
    const pcm = try run.render(2048);
    defer a.free(pcm);
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try drainRetirement(files);
    var count: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        try std.testing.expect(!std.meta.eql(receipt.ticket, original));
        if (std.meta.eql(receipt.ticket, stop) and receipt.event == .terminal) {
            // The group ended before this stop was admitted by Control.
            try std.testing.expect(receipt.event.terminal == .rejected);
            try std.testing.expectEqual(.invalid_state, receipt.event.terminal.rejected);
            // A real post-underrun stop is terminally rejected, never a pending
            // execution that a live-panel observer should wait to time out.
            try std.testing.expectError(error.LivePanelTerminalRejected, @import("author_live_panel_observation.zig").requireExecuted(receipt.event.terminal));
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(u64, 1), (try run.owner.snapshotV1()).stream_fault_count);
}

test "R14 direct shutdown after real underrun captures evidence before any integrated collection tick" {
    const files = try Files.create();
    defer files.finish() catch @panic("direct shutdown fault cleanup failed");
    const original = try beginPlaying(files);
    const run = files.run;
    const group = run.owner.active_group.?;
    const pcm = try run.render(2048);
    defer a.free(pcm);
    const terminal = (try run.control.musicGroupTerminal(group)).?;
    try std.testing.expectEqual(.underrun, terminal.reason);
    const ticks = run.control.stream_control_tick;
    const calls = run.renderer.callObservation().sequence;
    try run.owner.shutdown(); // Deliberately NO pump between Render and shutdown.
    const status = try run.owner.snapshotV1();
    try std.testing.expectEqual(ticks, run.control.stream_control_tick);
    try std.testing.expectEqual(calls, run.renderer.callObservation().sequence);
    try std.testing.expectEqual(.shutting_down, status.state);
    try std.testing.expectEqual(@as(u64, 1), status.stream_fault_count);
    try std.testing.expectEqual(group.generation, status.stream_fault.?.group_incarnation);
    try std.testing.expectEqual(terminal.boundary_frame, status.stream_fault.?.boundary_frame);
    try std.testing.expectEqual(terminal.last_sample_frame, status.stream_fault.?.last_sample_frame);
    while (try run.owner.pollReceiptV1()) |receipt| try std.testing.expect(!std.meta.eql(receipt.ticket, original));
    try drainRetirement(files);
    try std.testing.expectEqual(@as(u64, 1), (try run.owner.snapshotV1()).stream_fault_count);
    try std.testing.expect(!(try run.owner.snapshotV1()).stream_fault_group_retirement_pending);
    try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
}

fn loadPolicyBank(files: *Files) !void {
    const run = files.run;
    const load = try run.owner.loadBankWithSources(files.bytes, files.provider());
    try std.testing.expect(try run.owner.workerOneV1());
    for (0..16) |_| {
        try run.pump();
        const status = try run.owner.pollLoad(load);
        if (status == .failed) return error.PolicyLoadFailed;
        if (status == .ready) {
            run.bank = status.ready.bank;
            try run.owner.acknowledgeLoad(load);
            return;
        }
        if ((try run.owner.loadProgressV1(load)).render_permitted) {
            const pcm = try run.render(256);
            a.free(pcm);
        }
    }
    return error.PolicyBootstrapDidNotComplete;
}
fn expectExecuted(run: *f.Run, ticket: music.MusicRequestTicketV1) !void {
    var terminals: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket) and receipt.event == .terminal) {
        try std.testing.expect(receipt.event.terminal == .executed);
        terminals += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), terminals);
}

test "R14 actual streamed main fault ends long duck through real policy cleanup and permits restart" {
    const producer = @import("sme-runtime-provider-drain-fixture");
    const hold: u32 = 480000;
    var built = try producer.build(.{ .streaming = true, .hold = hold, .release = 256 });
    defer built.deinit();
    const files = try Files.createBank(try a.dupe(u8, built.bytes), .{ .kind = .offline, .control_driver = .integrated, .policy_support = .duck_v1 }, 2);
    defer files.finish() catch @panic("fault policy cleanup failed");
    try loadPolicyBank(files);
    const run = files.run;
    const duck = try run.owner.submitV1(run.bank.?, .{ .begin_duck = .{ .id = @enumFromInt(997), .preset = producer.preset } });
    try run.pump(); // Accept the request after this tick's policy preparation.
    try std.testing.expect((try run.owner.duckLifetimeV1(duck)).begin_phase == null);
    try run.pump(); // Real next tick prepares and publishes the accepted duck.
    try renderAndPump(run, 256);
    try expectExecuted(run, duck);
    const began = try run.owner.duckLifetimeV1(duck);
    try std.testing.expect(began.begin_phase != null and !began.physical_drained);
    const start = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    for (0..source_count) |_| _ = try run.owner.workerOneV1();
    try run.pump();
    try renderAndPump(run, 512);
    try expectExecuted(run, start);
    const group = run.owner.active_group.?;
    const sound = try run.owner.acquireSoundV1(run.bank.?, f.source.sound_sfx);
    const sfx = try run.control.reserveInstance();
    run.control.submitPlay(.{ .instance = sfx, .owner = sound.owner, .params = .{ .loop = true } }) catch |err| {
        sound.release();
        return err;
    };
    sound.release();
    try run.pump();
    const pcm = try run.render(2048); // Worker withheld, while duck hold is still live.
    defer a.free(pcm);
    try std.testing.expectEqual(.underrun, (try run.control.musicGroupTerminal(group)).?.reason);
    try std.testing.expect(!(try run.owner.duckLifetimeV1(duck)).physical_drained);
    const before_cleanup = run.renderer.renderFrame();
    try run.pump();
    try std.testing.expect(run.owner.policy_storage.?.lifecycle_stop);
    for (0..16) |_| {
        for (0..source_count) |_| _ = try run.owner.workerOneV1();
        try renderAndPump(run, 256);
        if ((try run.owner.duckLifetimeV1(duck)).physical_drained and (try run.owner.snapshotV1()).state == .ready) break;
    }
    const ended = try run.owner.duckLifetimeV1(duck);
    try std.testing.expect(ended.physical_drained and ended.terminal != null);
    try std.testing.expectEqual(.ended, ended.terminal.?.reason);
    try std.testing.expect(run.renderer.renderFrame() - before_cleanup < hold);
    try std.testing.expect(run.renderer.renderFrame() - began.begin_phase.?.effective_frame < hold);
    try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).policy_physical_lifetimes);
    try std.testing.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    _ = try sfxCursor(run, sfx); // Main/policy failure did not stop ordinary SFX.
    while (try run.owner.pollReceiptV1()) |receipt| {
        try std.testing.expect(!std.meta.eql(receipt.ticket, duck));
        try std.testing.expect(!std.meta.eql(receipt.ticket, start));
    }
    try run.owner.acknowledgeDuckV1(duck, ended.incarnation);
    const restarted = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    for (0..source_count) |_| _ = try run.owner.workerOneV1();
    try run.pump();
    try renderAndPump(run, 512);
    try expectExecuted(run, restarted);
    try std.testing.expectEqual(.playing, (try run.owner.snapshotV1()).state);
    try std.testing.expectEqual(@as(u64, 1), (try run.owner.snapshotV1()).stream_fault_count);
    try std.testing.expect(!run.owner.active_group.?.eql(group));
}
