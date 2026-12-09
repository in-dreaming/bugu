//! New composition consumers. Fixture helpers copied from qualified81d; The source compiler produces four complete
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
fn authoredFourStems(streamed: bool) ![]u8 {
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
    return authored;
}
fn buildFourStems(streamed: bool, entry_lead: u32) ![]u8 {
    var authored = try authoredFourStems(streamed);
    defer a.free(authored);
    if (entry_lead != 0) {
        const cue = try std.fmt.allocPrint(a, "kind=\"entry\"\ntick=0\nmin_lead_frames={d}", .{entry_lead});
        defer a.free(cue);
        try replace(&authored, "kind=\"entry\"\ntick=0", cue);
    }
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
        return createWithEntryLead(0);
    }
    fn createWithEntryLead(entry_lead: u32) !*Files {
        const bytes = try buildFourStems(true, entry_lead);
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

fn assertAdvanced(run: *f.Run, paused: audio.runtime.music_group.ContinuityCoordinate, phase: music.PhaseReceipt) !void {
    const group = run.renderer.musicGroup(run.owner.active_group.?).?;
    const advanced = try audio.runtime.virtual_voice.predict(paused.cursor, paused.loop_epoch, group.frames, if (group.loop) |loop| .{ .start = loop.start, .end = loop.end } else null, run.renderer.renderFrame() - phase.effective_frame);
    try std.testing.expectEqual(advanced.cursor, group.cursor);
    try std.testing.expectEqual(advanced.loop_epoch, group.loop_epoch);
}

const rt = audio.runtime;
const br = rt.bus_runtime;
const life = rt.duck_lifetime;
const gc = rt.graph_clock;
const ch = rt.channel_layout;
const layer_targets = @import("sme-layer-graph-targets");
const gain_compile = @import("sme-layer-span-compile");

// These are explicit internal Control producers, not public MusicRuntime duck
// requests. They borrow the owner's monotonic plan allocator and actual acquired
// identity/frontier. No helper publishes a MusicRuntime receipt or epoch.
const Composition = struct {
    files: *Files,
    graph: br.Handle,
    binding: layer_targets.Binding,
    graph_live: bool = true,
    blocks: [64]?rt.scheduler.Handle = @splat(null),
    graph_program: ?gc.Handle = null,
    gain_program: ?rt.layer_spans.ProgramHandle = null,
    ducks: [4]?br.Manager.DuckLease = @splat(null),
    fn create() !*Composition {
        const self = try a.create(Composition);
        var owned = false;
        errdefer if (!owned) a.destroy(self);
        // A real authored cue keeps the initial public entry pending while the
        // graph's quiescent install executes. No prepared plan is rewritten.
        const files = try Files.createWithEntryLead(512);
        errdefer if (!owned) finishFiles(files);
        try files.load();
        const run = files.run;
        const graph = try run.control.prepareBusGraph(a, .{
            .buses = &.{ .{ .id = 1, .layout = ch.stereo }, .{ .id = 10, .layout = ch.mono }, .{ .id = 20, .layout = ch.stereo }, .{ .id = 99, .layout = ch.stereo } },
            .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 99 }, .{ .id = 10, .source = 10, .destination = 99, .matrix = try ch.Matrix.compile(ch.mono, ch.stereo) }, .{ .id = 20, .source = 20, .destination = 99 } },
            .output_bus = 99,
        }, .{}, .{ .music_bus = 1, .sfx_bus = 20 });
        self.* = .{ .files = files, .graph = graph, .binding = undefined, .graph_live = false };
        owned = true;
        errdefer closeComposition(self);
        const start_ticket = try run.owner.start(run.bank.?, f.source.state_calm);
        try run.pump();
        try workerDrain(files);
        try run.pump();
        const pending = run.owner.pending orelse return error.MissingInitialPlan;
        const group = pending.target_group.?;
        const block = try run.control.scheduled.get(pending.block);
        const entry_frame = block.block.commands[0].identity.execute_frame;
        const at = try run.control.earliestPlanFrame();
        try std.testing.expect(at < entry_frame);
        try std.testing.expectEqual(@as(u64, 512), entry_frame);
        const stable = run.owner.generation.?.loaded.tables.layers[0].key.id;
        self.binding = try layer_targets.Binding.prepare(run.control, .{ .layer_id = stable, .graph = graph, .group = group, .ordinal = 0, .ingress_bus = 10 });
        const install = try self.schedule(at, &.{.{ .graph_install = .{ .graph = graph } }});
        try renderAndPump(run, 256);
        try self.success(install);
        self.graph_live = true;
        try self.releaseBlock(install);
        try std.testing.expect(run.owner.active_group == null);
        try std.testing.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
        try workerDrain(files);
        try run.pump();
        try renderAndPump(run, 512);
        const phase = try executed(run, start_ticket);
        try std.testing.expectEqual(entry_frame, phase.effective_frame);
        try std.testing.expectEqual(group, run.owner.active_group.?);
        const route = try self.schedule(try run.control.earliestPlanFrame(), &.{self.binding.routeCommand()});
        try workerDrain(files);
        try run.pump();
        try renderAndPump(run, 256);
        try self.success(route);
        try self.releaseBlock(route);
        return self;
    }
    fn plan(self: *Composition) u64 {
        const owner = self.files.run.owner;
        const value = owner.next_plan_id;
        owner.next_plan_id += 1;
        return value;
    }
    fn prepare(self: *Composition, at: u64, payloads: []const rt.ScheduledPayload) !rt.scheduler.Handle {
        const run = self.files.run;
        const plan_id = self.plan();
        const snapshot = try run.owner.snapshotV1();
        var commands: [rt.scheduler.commands_per_block]rt.ScheduledCommand = undefined;
        for (payloads, 0..) |payload, i| commands[i] = .{ .identity = .{
            .command_id = i + 1,
            .token = .{ .context = @enumFromInt(run.owner.config.context), .asset_generation = @enumFromInt(run.bank.?.asset_generation), .transport_epoch = @enumFromInt(snapshot.transport_epoch), .plan_id = @enumFromInt(plan_id), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1) },
            .phase_order = 0,
            .execute_frame = at,
            .group_id = plan_id,
        }, .payload = payload };
        const block = try run.control.prepareSchedule(at, at + 1, commands[0..payloads.len]);
        for (&self.blocks) |*slot| if (slot.* == null) {
            slot.* = block;
            return block;
        };
        return error.FixtureBlockCapacity;
    }
    fn schedule(self: *Composition, at: u64, payloads: []const rt.ScheduledPayload) !rt.scheduler.Handle {
        const block = try self.prepare(at, payloads);
        try self.files.run.control.submitSchedule(block);
        try self.files.run.pump();
        return block;
    }
    fn success(self: *Composition, block: rt.scheduler.Handle) !void {
        const result = (try self.files.run.control.scheduleResult(block)) orelse return error.MissingPhase;
        for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(rt.scheduler.trace.Reason.none, receipt.reason);
    }
    fn releaseBlock(self: *Composition, block: rt.scheduler.Handle) !void {
        try self.files.run.control.releaseSchedule(block);
        for (&self.blocks) |*slot| if (slot.*) |value| if (std.meta.eql(value, block)) {
            slot.* = null;
            return;
        };
        return error.UnknownFixtureBlock;
    }
    fn identity(self: *Composition, id: u32, bus: u32) !life.Identity {
        const run = self.files.run;
        const bank_ref = run.bank.?;
        return .{ .request_id = id, .accepted = .{ .accepted_control_frame = run.owner.control_frame, .control_tick = run.control.stream_control_tick, .input_order = run.control.stream_input_order }, .context = run.owner.config.context, .bank_context = bank_ref.context, .bank_index = bank_ref.handle.index, .bank_handle_generation = bank_ref.handle.generation, .asset_generation = bank_ref.asset_generation, .transport_epoch = (try run.owner.snapshotV1()).transport_epoch, .device_epoch = run.owner.generation.?.transport.device_epoch, .external_id = id, .graph = .{ .context = self.graph.context, .index = self.graph.index, .generation = self.graph.generation }, .bus = bus, .dsp_id = id };
    }
    fn duck(self: *Composition, id: u32, hold: u32, release: u32) !br.Manager.DuckLease {
        const lease = try self.files.run.control.prepareTrackedDuck(self.graph, try self.identity(id, 20), .{ .id = id, .reduction_db = 6, .attack_frames = 0, .hold_frames = hold, .release_frames = release });
        for (&self.ducks) |*slot| if (slot.* == null) {
            slot.* = lease;
            return lease;
        };
        return error.FixtureDuckCapacity;
    }
    fn releaseDuck(self: *Composition, lease: br.Manager.DuckLease) !void {
        try self.files.run.control.releaseTrackedDuck(lease.handle);
        for (&self.ducks) |*slot| if (slot.*) |value| if (value.handle.eql(lease.handle)) {
            slot.* = null;
            return;
        };
    }
    fn installPrograms(self: *Composition, gain: bool) !void {
        const run = self.files.run;
        const at = try run.control.earliestPlanFrame();
        const group = run.owner.active_group.?;
        const anchor = try run.control.graphProgramAnchor(group, at, run.owner.config.context, 1, null);
        const payload = (try self.binding.prepareSourceClock(run.control, a, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0.25 }} }, .{ .anchor = anchor, .duration = .{ .frames = 48000 } })).?;
        self.graph_program = payload.graph_source_program.program;
        _ = try self.schedule(at, &.{payload});
        if (gain) {
            const gain_anchor = try run.control.layerProgramAnchor(group, at, run.owner.config.context, 1, null);
            var built = try gain_compile.compile(a, gain_anchor, &.{.{ .ordinal = 1, .stable_layer_id = run.owner.generation.?.loaded.tables.layers[1].key.id, .from = 1, .to = 0.5, .duration = .{ .frames = 48000 } }}, null, .{});
            defer built.deinit();
            self.gain_program = try run.control.prepareLayerProgram(a, built.desc);
            _ = try self.schedule(at, &.{.{ .group_layer_automation = .{ .group = group, .program = self.gain_program.? } }});
        }
        try workerDrain(self.files);
        try run.pump();
        try renderAndPump(run, 256);
    }
    fn stopMusic(self: *Composition) !void {
        const run = self.files.run;
        if (run.owner.active_group != null or run.owner.pending != null or run.owner.preparing != null or run.owner.resuming_request != null) {
            _ = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
            try run.pump();
            // A pending resume may need its cancellation gate before the stop.
            for (0..2) |_| {
                const pcm = try run.render(256);
                a.free(pcm);
                run.pump() catch |err| {
                    if (err != error.InvalidState) return err;
                    var terminal_owned = false;
                    if (self.gain_program) |program| terminal_owned = terminal_owned or (try run.control.layerProgramResult(program)) != null;
                    if (self.graph_program) |program| terminal_owned = terminal_owned or (try run.control.graphProgramResult(program)) != null;
                    try std.testing.expect(terminal_owned);
                };
            }
        }
        try std.testing.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
    }
    fn releasePrograms(self: *Composition) !void {
        const run = self.files.run;
        for (self.blocks) |maybe| if (maybe) |block| {
            self.releaseBlock(block) catch |err| {
                // A genuine active duck begin keeps its block/fence until the
                // later graph retirement; no source-program lease is released early.
                if (err != error.DuckDrainPending) return err;
            };
        };
        if (self.graph_program) |program| {
            try run.control.releaseGraphSourceProgram(program);
            self.graph_program = null;
        }
        if (self.gain_program) |program| {
            try run.control.releaseLayerProgram(program);
            self.gain_program = null;
        }
        try run.pump();
    }
    fn close(self: *Composition) !void {
        const run = self.files.run;
        try self.stopMusic();
        try self.releasePrograms();
        // Graph lifetime changes are quiescent. Retire only after actual music
        // stop and source-program acknowledgement, while duck ownership remains.
        if ((try run.control.bus_manager.?.get(self.graph)).active.load(.acquire)) {
            const retired = try self.schedule(try run.control.earliestPlanFrame(), &.{.{ .graph_retire = .{ .graph = self.graph } }});
            try renderAndPump(run, 256);
            try self.success(retired);
            self.graph_live = false;
        }
        for (self.ducks) |maybe| if (maybe) |lease| {
            _ = (try run.control.consumeDuckTerminal(lease.handle)) orelse return error.MissingDuckTerminal;
        };
        for (self.blocks) |maybe| if (maybe) |block| try self.releaseBlock(block);
        for (self.ducks) |maybe| if (maybe) |lease| try self.releaseDuck(lease);
        try run.control.releaseBusGraph(self.graph);
        try run.pump();
        try workerDrain(self.files);
        try run.pump();
        try collectOwnerlessWindows(self.files);
        try self.files.finish();
        a.destroy(self);
    }
};
fn closeComposition(value: *Composition) void {
    value.close() catch |err| std.debug.print("composition cleanup: {t}\n", .{err});
}
test "composition capability13 rejects through Generation before provider acquisition then ordinary streaming load succeeds" {
    const compiler = @import("sme-compiler");
    const producer = @import("sme-music-policy-compiler");
    const policy_fixture = @import("sme-music-policy-fixture");
    const files = try Files.create();
    defer finishFiles(files);
    const authored = try authoredFourStems(true);
    defer a.free(authored);
    const session = try policy_fixture.Session.create(a, false);
    defer session.deinit();
    session.ast.deinit();
    session.ast = try compiler.parse(a, authored);
    session.ast.metadata.required_capabilities |= bank.schema.bit(.music_policy_v1);
    // Empty typed policy still emits the mandatory real policy configuration;
    // it does not add an unrelated authored graph/stinger rejection condition.
    try producer.attach(&session.ast, .{ .sample_rate = 48000 });
    var built = try session.build();
    defer built.deinit();
    var loaded = try bank.MusicBank.load(a, built.bytes);
    defer loaded.deinit();
    try std.testing.expect(bank.schema.policyEnabled(loaded.metadata));
    try std.testing.expect(loaded.bus_graph == null);
    try std.testing.expectEqual(@as(usize, 1), loaded.tables.policy_configs.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.tables.stinger_policies.len);
    const run = files.run;
    const ticket = try run.owner.loadBankWithSources(built.bytes, files.provider());
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(music.MusicRuntimeFailureV1.unsupported_capability, (try run.owner.pollLoad(ticket)).failed);
    try std.testing.expectEqual(@as(usize, 0), files.open_attempts);
    try std.testing.expect(run.owner.generation == null and run.owner.owned_streaming == null);
    try std.testing.expectEqual(@as(u64, 0), (try run.owner.drainStatusV1()).sample_leases);
    try run.owner.acknowledgeLoad(ticket);
    try begin(files); // Same bounded authored structure without policy is real.
    try std.testing.expectEqual(@as(usize, source_count), files.opens);
}

test "composition real graph-time duck expires during streamed pause while source progress and production SFX remain isolated" {
    const rig = try Composition.create();
    defer closeComposition(rig);
    const run = rig.files.run;
    try rig.installPrograms(false);
    const adapter = try createAdapter(run, 1);
    const sfx = try adapter.postEvent(71);
    defer finishAdapter(run, adapter, sfx);
    const lease = try rig.duck(11, 256, 64);
    const start = try run.control.earliestPlanFrame();
    const begin_block = try rig.schedule(start, &.{.{ .graph_targets = .{ .batch = lease.begin_batch } }});
    const paused = try pauseNow(rig.files);
    const progress = &(try run.control.graph_clock_manager.?.get(rig.graph_program.?)).progress;
    const held = progress.elapsed;
    const sfx_before = try sfxCursor(run, sfx);
    try renderAndPump(run, 256);
    try std.testing.expectEqual(held, progress.elapsed);
    try std.testing.expectEqual(sfx_before + 256, try sfxCursor(run, sfx));
    const terminal = (try run.control.consumeDuckTerminal(lease.handle)).?;
    try std.testing.expectEqual(life.Reason.expired, terminal.reason);
    try std.testing.expect(terminal.frame >= start and terminal.release_frontier <= run.renderer.renderFrame());
    try rig.releaseBlock(begin_block);
    try rig.releaseDuck(lease);
    try std.testing.expectError(error.LayerLaneConflict, run.control.prepareTrackedDuck(rig.graph, try rig.identity(12, 10), .{ .id = 12, .reduction_db = 6 }));
    const resumed = try resumeNow(rig.files);
    try assertAdvanced(run, paused, resumed);
    try std.testing.expectEqual(held + run.renderer.renderFrame() - resumed.effective_frame, progress.elapsed);
    try std.testing.expectEqual(@as(?u64, 3), run.renderer.mixer.graphProgramTransportEpoch(rig.graph_program.?));
    try std.testing.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
}

test "composition actual gain graph and duck reservations share one saturated cleanup budget while fresh resume windows stay owned" {
    const rig = try Composition.create();
    defer closeComposition(rig);
    const run = rig.files.run;
    try rig.installPrograms(true);
    const paused = try pauseNow(rig.files);
    const old = try currentHandles(rig.files);
    const lease = try rig.duck(21, 480000, 0);
    const begin_block = try rig.schedule(try run.control.earliestPlanFrame(), &.{.{ .graph_targets = .{ .batch = lease.begin_batch } }});
    try renderAndPump(run, 256);
    try rig.success(begin_block);
    _ = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try std.testing.expect(try run.owner.workerOneV1());
    try run.pump();
    try std.testing.expect(run.owner.pending == null and run.owner.resuming_request != null);
    try std.testing.expectEqual(@as(u32, 8), (try run.owner.drainStatusV1()).prepared_stream_windows);
    const at = try run.control.earliestPlanFrame();
    var ordinary: [64]?rt.scheduler.Handle = @splat(null);
    var count: usize = 0;
    for (&ordinary) |*slot| {
        slot.* = rig.prepare(at + 4096, &.{.{ .bus = .{ .bus = .master, .gain = 1, .ramp_frames = 0 } }}) catch |err| {
            try std.testing.expectEqual(@as(anyerror, error.LayerProgramBudgetExceeded), err);
            break;
        };
        count += 1;
    }
    try std.testing.expect(count > 0 and count < ordinary.len);
    try std.testing.expectEqual(@as(usize, 1), run.control.layer_manager.?.stopCredits());
    try std.testing.expectEqual(@as(usize, 1), run.control.graph_clock_manager.?.stopCredits());
    try std.testing.expectEqual(@as(usize, 1), run.control.bus_manager.?.ducks.stopCredits());
    const gain_stop = try rig.prepare(at, &.{.{ .group_layer_automation_stop = .{ .group = run.owner.active_group.?, .program = rig.gain_program.? } }});
    const graph_stop = try rig.prepare(at, &.{.{ .graph_source_program_stop = .{ .group = run.owner.active_group.?, .program = rig.graph_program.? } }});
    const duck_end = try rig.prepare(at, &.{.{ .graph_targets = .{ .batch = lease.end_batch } }});
    for (0..rt.normal_command_capacity) |_| try run.control.submitBus(.{ .bus = .master, .gain = 1, .ramp_frames = 0 });
    try std.testing.expectError(error.CommandQueueFull, run.control.submitBus(.{ .bus = .master, .gain = 1, .ramp_frames = 0 }));
    try run.control.submitSchedule(gain_stop);
    try run.control.submitSchedule(graph_stop);
    try run.control.submitSchedule(duck_end);
    try std.testing.expectEqual(@as(usize, 3), run.control.layer_stop_ingress.occupied.load(.acquire));
    const frame = run.renderer.renderFrame();
    for (0..(rt.normal_command_capacity + rt.max_control_drain - 1) / rt.max_control_drain + 1) |_| try run.pump();
    try std.testing.expectEqual(frame, run.renderer.renderFrame());
    try std.testing.expectEqual(old, try currentHandles(rig.files));
    try std.testing.expectEqual(paused.cursor, run.renderer.musicGroup(run.owner.active_group.?).?.cursor);
    try std.testing.expectEqual(@as(u32, 8), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try renderAndPump(run, 256);
    try rig.success(gain_stop);
    try rig.success(graph_stop);
    try rig.success(duck_end);
    try std.testing.expectEqual(life.Reason.ended, (try run.control.consumeDuckTerminal(lease.handle)).?.reason);
    try std.testing.expect((try run.control.layerProgramResult(rig.gain_program.?)) != null);
    try std.testing.expect((try run.control.graphProgramResult(rig.graph_program.?)) != null);
    for (ordinary) |maybe| if (maybe) |block| {
        _ = try run.control.cancelSchedule(.{ .target = block, .requested_frame = run.renderer.renderFrame() });
        try rig.releaseBlock(block);
    };
    try std.testing.expectEqual(@as(usize, 0), run.control.layer_stop_ingress.occupied.load(.acquire));
    // The shared fixture cleanup acquires real resource terminals before freeing
    // the still-retained install blocks, then stops the preparing public resume.
}

test "composition quiescent graph retirement follows real source stop and publishes actual duck terminal before reclamation" {
    const rig = try Composition.create();
    defer closeComposition(rig);
    const run = rig.files.run;
    try rig.installPrograms(false);
    const lease = try rig.duck(31, 480000, 64);
    _ = try rig.schedule(try run.control.earliestPlanFrame(), &.{.{ .graph_targets = .{ .batch = lease.begin_batch } }});
    try renderAndPump(run, 256);
    try std.testing.expectError(error.GraphBusy, run.control.releaseBusGraph(rig.graph));
    const group = run.owner.active_group.?;
    const old = try currentHandles(rig.files);
    const premature = try rig.schedule(try run.control.earliestPlanFrame(), &.{.{ .graph_retire = .{ .graph = rig.graph } }});
    try renderAndPump(run, 256);
    const rejected_phase = (try run.control.scheduleResult(premature)).?;
    try std.testing.expectEqual(@as(u16, 1), rejected_phase.count);
    try std.testing.expectEqual(rt.scheduler.trace.Reason.invalid_state, rejected_phase.receipts[0].reason);
    try std.testing.expectEqual(group, run.owner.active_group.?);
    try std.testing.expectEqual(old, try currentHandles(rig.files));
    try std.testing.expect((try run.control.graphProgramResult(rig.graph_program.?)) == null);
    try std.testing.expect((try run.control.consumeDuckTerminal(lease.handle)) == null);
    try std.testing.expect((try run.control.bus_manager.?.get(rig.graph)).active.load(.acquire));
    try rig.releaseBlock(premature);
    try rig.stopMusic();
    try std.testing.expectEqual(gc.Reason.group_stopped, (try run.control.graphProgramResult(rig.graph_program.?)).?.reason);
    try std.testing.expect((try run.control.consumeDuckTerminal(lease.handle)) == null);
    try rig.releasePrograms();
    const at = try run.control.earliestPlanFrame();
    const retired = try rig.schedule(at, &.{.{ .graph_retire = .{ .graph = rig.graph } }});
    try renderAndPump(run, 256);
    try rig.success(retired);
    rig.graph_live = false;
    const terminal = (try run.control.consumeDuckTerminal(lease.handle)).?;
    try std.testing.expectEqual(life.Reason.graph_retired, terminal.reason);
    try std.testing.expectEqual(at, terminal.frame);
    try std.testing.expectEqual(at, terminal.release_frontier);
    try std.testing.expectError(error.GraphBusy, run.control.releaseBusGraph(rig.graph));
    try std.testing.expectError(error.DuckDrainPending, run.control.releaseTrackedDuck(lease.handle));
}

test "composition actual pause invalidates a later continuity plus duck phase without partial source or DSP mutation" {
    const rig = try Composition.create();
    defer closeComposition(rig);
    const run = rig.files.run;
    try rig.installPrograms(false);
    const old = try currentHandles(rig.files);
    const continuation = try run.control.prepareMusicContinuity(a, .{ .group = run.owner.active_group.?, .paused = true, .next_transport_epoch = 2 });
    const lease = try rig.duck(41, 480000, 0);
    const later = (try run.control.earliestPlanFrame()) + 512;
    const mixed = try rig.schedule(later, &.{ .{ .group_pause = .{ .group = run.owner.active_group.?, .paused = true, .next_transport_epoch = 2, .continuity = continuation } }, .{ .graph_targets = .{ .batch = lease.begin_batch } } });
    const paused = try pauseNow(rig.files); // Earlier genuine phase changes epoch.
    const held = (try run.control.graph_clock_manager.?.get(rig.graph_program.?)).progress.elapsed;
    try std.testing.expect((try run.control.consumeDuckTerminal(lease.handle)) == null);
    try renderAndPump(run, 512);
    const result = (try run.control.scheduleResult(mixed)).?;
    try std.testing.expectEqual(@as(u16, 2), result.count);
    for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(rt.scheduler.trace.Reason.stale_epoch, receipt.reason);
    const terminal = (try run.control.consumeDuckTerminal(lease.handle)).?;
    try std.testing.expectEqual(life.Reason.begin_rejected, terminal.reason);
    try std.testing.expectEqual(@as(usize, 0), (try run.control.bus_manager.?.get(rig.graph)).graph.buses[2].automation.count());
    try std.testing.expectEqual(old, try currentHandles(rig.files));
    try std.testing.expectEqual(paused, run.owner.paused_coordinate.?);
    try std.testing.expectEqual(held, (try run.control.graph_clock_manager.?.get(rig.graph_program.?)).progress.elapsed);
    try rig.releaseBlock(mixed);
    try rig.releaseDuck(lease);
    try std.testing.expectError(error.StaleContinuity, run.control.musicContinuityResult(continuation));
}
