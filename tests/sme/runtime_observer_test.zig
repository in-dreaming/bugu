//! New RuntimeObserverV1 implementation consumers, not a review of a stopped gate.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const f = @import("sme-runtime-v1-fixture");
const o = music.RuntimeObserverV1;
const bridge = music.RuntimeDebugBridgeV1;
const t = std.testing;
const a = t.allocator;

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

fn hostCreate() !*bridge.Host {
    return bridge.Host.create(a, try bridge.Host.requiredBytes());
}
fn drainCopies(host: *bridge.Host, run: ?*f.Run) !?o.Footer {
    while (true) switch (try host.poll()) {
        .empty => return null,
        .closed => |footer| return footer,
        .frame => {
            const frame = &host.frame;
            try t.expect(!frame.header.sections.complete_recording and !frame.header.sections.fenced_snapshot);
            try t.expect(!frame.header.sections.groups and !frame.header.sections.buses);
            if (frame.header.operation == .control_tick) try t.expect(frame.header.control_tick != null) else try t.expect(frame.header.control_tick == null);
            for (0..frame.header.record_count) |i| {
                const row = frame.recordAt(i).?;
                if (run) |runtime| switch (row.fact) {
                    .input => |fact| try t.expectEqualDeep(runtime.owner.replayInputs()[@intCast(row.source_ordinal)], fact),
                    .schedule => |fact| try t.expectEqualDeep(runtime.owner.scheduleRecords()[@intCast(row.source_ordinal)], fact),
                };
            }
            try t.expect(frame.recordAt(frame.header.record_count) == null);
        },
    };
}

test "observer heap budgets and host byte ledger reject undersized allocations" {
    try t.expectError(error.ObserverBudgetExceeded, o.Storage.create(a, o.Storage.requiredBytes() - 1));
    try t.expectError(error.ObserverBudgetExceeded, bridge.Host.create(a, (try bridge.Host.requiredBytes()) - 1));
    const run = try f.Run.create(.{ .control_driver = .integrated });
    // Register host cleanup first: real owner destruction must close the
    // publisher before the caller frees its host, including assertion failures.
    var owned_host: ?*bridge.Host = null;
    defer if (owned_host) |value| value.destroy() catch unreachable;
    defer run.finish() catch unreachable;
    const host = try hostCreate();
    owned_host = host;
    const before = try run.owner.memoryUsageV1();
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    const after = try run.owner.memoryUsageV1();
    try t.expectEqual(before.observedRetainedBytes(), after.observedRetainedBytes());
    try t.expectEqual(@as(u64, o.Storage.requiredBytes()), after.observer_host_storage_bytes);
    // This fixed owner subset includes the opt-in current-target request and
    // graph/token binding, even while disabled. Name the expected public field
    // types independently; this is not a separate allocation or a packed span.
    const CurrentGraphBinding = struct { graph: audio.runtime.bus_runtime.Handle, token: u64 };
    const attachment_bytes: u64 = @sizeOf(?*o.Storage) + @sizeOf(?o.Handle) + @sizeOf(bool) + @sizeOf(?CurrentGraphBinding);
    try t.expectEqual(@as(u64, 0), before.observer_host_storage_bytes);
    try t.expectEqual(attachment_bytes, before.observer_attachment_bytes);
    try t.expectEqual(attachment_bytes, after.observer_attachment_bytes);
    try t.expectError(error.ObserverInUse, host.destroy());
    try run.owner.detachObserverV1(handle);
    try t.expect((try drainCopies(host, run)).?.reason == .detached);
    try t.expectError(error.ObserverInUse, host.storage.destroy());
}

test "observer bridge negotiates the exact implemented owned-copy profile" {
    const handshake = try bridge.negotiate(.{});
    try t.expectEqual(o.publication_capacity, handshake.publication_capacity);
    try t.expectEqual(@sizeOf(o.Frame), handshake.max_owned_frame_bytes);
    try t.expectEqual(.in_process_owned_copy, handshake.transport);
    try t.expectError(error.ProtocolVersionMismatch, bridge.negotiate(.{ .protocol_major = 2 }));
    try t.expectError(error.SnapshotVersionMismatch, bridge.negotiate(.{ .observer_version = 2 }));
    try t.expectError(error.MessageTooLarge, bridge.negotiate(.{ .max_owned_frame_bytes = @sizeOf(o.Frame) - 1 }));
    try t.expectError(error.UnsupportedCapability, bridge.negotiate(.{ .sections = .{ .groups = true } }));
    try t.expectError(error.UnsupportedCapability, bridge.negotiate(.{ .sections = .{ .complete_recording = true } }));
}

test "observer reconnect stale handle different storage and exhausted incarnation fail closed" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const host = try hostCreate();
    defer host.destroy() catch unreachable;
    const other = try hostCreate();
    defer other.destroy() catch unreachable;
    const first = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(first);
    try t.expectError(error.ObserverAlreadyAttached, run.owner.subscribeObserverV1(other.storage));
    var wrong = first;
    wrong.context += 1;
    try t.expectError(error.StaleObserver, run.owner.detachObserverV1(wrong));
    try run.owner.detachObserverV1(first);
    try host.disconnect();
    const second = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(second);
    try t.expect(second.incarnation > first.incarnation);
    try t.expectError(error.StaleObserver, host.storage.poll(first, &host.frame));
    try t.expectError(error.StaleObserver, run.owner.detachObserverV1(first));
    try run.owner.detachObserverV1(second);
    try host.disconnect();
    const third = try run.owner.subscribeObserverV1(other.storage);
    try other.adopt(third);
    try t.expect(third.storage_id != first.storage_id);
    try t.expectError(error.StaleObserver, run.owner.detachObserverV1(first));
    try run.owner.detachObserverV1(third);
    host.storage.last_incarnation = std.math.maxInt(u64);
    try t.expectError(error.ObserverIdentityExhausted, run.owner.subscribeObserverV1(host.storage));
    try t.expect(!host.storage.usage().publisher_attached and !host.storage.usage().reader_attached);
}

test "observer subscription operations reject the actual foreign Control thread" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const host = try hostCreate();
    defer host.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    const Foreign = struct {
        run: *f.Run,
        host: *bridge.Host,
        handle: o.Handle,
        failure: ?anyerror = null,
        fn call(self: *@This()) void {
            self.check() catch |err| {
                self.failure = err;
            };
        }
        fn check(self: *@This()) !void {
            try t.expectError(error.WrongThread, self.run.owner.subscribeObserverV1(self.host.storage));
            try t.expectError(error.WrongThread, self.run.owner.detachObserverV1(self.handle));
        }
    };
    var foreign: Foreign = .{ .run = run, .host = host, .handle = handle };
    const thread = try std.Thread.spawn(.{}, Foreign.call, .{&foreign});
    thread.join();
    try t.expect(foreign.failure == null);
    try run.owner.detachObserverV1(handle);
}

const Result = struct {
    pcm: []f32,
    inputs: []music.trace.Input,
    schedule: []music.trace.ScheduleEntry,
    receipts: []music.MusicRuntimeReceiptV1,
    fn deinit(self: *Result) void {
        a.free(self.pcm);
        a.free(self.inputs);
        a.free(self.schedule);
        a.free(self.receipts);
    }
};
const ObserverMode = enum { disabled, draining, stalled };
fn scenario(mode: ObserverMode) !Result {
    const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated });
    var live = true;
    defer if (live) run.finish() catch unreachable;
    const host = if (mode != .disabled) try hostCreate() else null;
    defer if (host) |value| value.destroy() catch unreachable;
    if (host) |value| {
        try value.adopt(try run.owner.subscribeObserverV1(value.storage));
        if (mode == .draining) _ = try drainCopies(value, run);
    }
    const bytes = try buildFourStems(false);
    defer a.free(bytes);
    const load = try run.owner.loadBank(bytes);
    _ = try run.owner.workerOneV1();
    run.bank = (try run.owner.pollLoad(load)).ready.bank;
    try run.owner.acknowledgeLoad(load);
    if (mode == .draining) _ = try drainCopies(host.?, run);
    const adapter = try createAdapter(run, 1);
    var adapter_live = true;
    defer if (adapter_live) adapter.destroy() catch {};
    const sfx = try adapter.postEvent(71);
    _ = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    if (mode == .draining) _ = try drainCopies(host.?, run);
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(a);
    var receipts: std.ArrayList(music.MusicRuntimeReceiptV1) = .empty;
    defer receipts.deinit(a);
    for (0..8) |step| {
        switch (step) {
            1 => {
                _ = try run.owner.submitV1(run.bank.?, .pause);
            },
            3 => {
                _ = try run.owner.submitV1(run.bank.?, .@"resume");
            },
            5 => {
                _ = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
            },
            6 => try adapter.stop(sfx, 0),
            else => {},
        }
        try run.pump();
        if (mode == .draining) _ = try drainCopies(host.?, run);
        const samples = try run.render(256);
        defer a.free(samples);
        try pcm.appendSlice(a, samples);
        try run.pump();
        if (step == 0) {
            try t.expectEqual(@as(u32, 5), run.control.telemetry().live_instances);
            try t.expectEqual(@as(u16, 4), run.renderer.musicGroup(run.owner.active_group.?).?.layer_count);
        }
        while (try run.owner.pollReceiptV1()) |receipt| try receipts.append(a, receipt);
        if (mode == .draining) _ = try drainCopies(host.?, run);
    }
    const completion = (try adapter.pollCompletion()).?;
    try t.expect(completion.instance.eql(sfx));
    try t.expectEqual(audio.runtime.CompletionReason.stopped, completion.reason);
    try adapter.destroy();
    adapter_live = false;
    try t.expect(f.peak(pcm.items) > 0.01);
    const inputs = try a.dupe(music.trace.Input, run.owner.replayInputs());
    errdefer a.free(inputs);
    const schedule = try a.dupe(music.trace.ScheduleEntry, run.owner.scheduleRecords());
    errdefer a.free(schedule);
    try run.finish();
    live = false;
    if (host) |value| {
        const footer = (try drainCopies(value, null)).?;
        try t.expectEqual(.runtime_destroyed, footer.reason);
        try t.expect(!value.storage.usage().publisher_attached);
        if (mode == .stalled) {
            try t.expect(footer.loss.dropped_publications > 0 and footer.loss.dropped_records > 0);
            try t.expect(value.saw_debug_loss);
        }
    }
    return .{ .pcm = try pcm.toOwnedSlice(a), .inputs = inputs, .schedule = schedule, .receipts = try receipts.toOwnedSlice(a) };
}

test "observer disabled drained and full queues preserve real four-stem SFX PCM schedule and receipts" {
    var baseline = try scenario(.disabled);
    defer baseline.deinit();
    for ([_]ObserverMode{ .draining, .stalled }) |mode| {
        var observed = try scenario(mode);
        defer observed.deinit();
        try t.expectEqualSlices(f32, baseline.pcm, observed.pcm);
        try t.expectEqualDeep(baseline.inputs, observed.inputs);
        try t.expectEqualDeep(baseline.schedule, observed.schedule);
        try t.expectEqualDeep(baseline.receipts, observed.receipts);
    }
}

// Error-path cleanup must never replace the first failed oracle with
// ObserverInUse. A runtime that fails teardown retains its host allocation;
// std.testing's allocator still reports that leak and the original error stays.
fn cleanupObservedRun(run: *f.Run, live: bool, host: ?*bridge.Host) void {
    if (live) run.finish() catch |err| {
        std.debug.print("observer secondary runtime cleanup: {s}\n", .{@errorName(err)});
    };
    if (host) |value| {
        if (value.storage.usage().publisher_attached) {
            std.debug.print("observer cleanup retained host: publisher still attached\n", .{});
        } else value.destroy() catch |err| {
            std.debug.print("observer secondary host cleanup retained allocation: {s}\n", .{@errorName(err)});
        };
    }
}

test "observer public two hundred submissions advance one ordinary request per tick" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    var live = true;
    var host_owner: ?*bridge.Host = null;
    defer cleanupObservedRun(run, live, host_owner);
    var stage: []const u8 = "load";
    errdefer |err| std.debug.print("observer public progress at {s}: {s}\n", .{ stage, @errorName(err) });
    try run.load();
    const host = try hostCreate();
    host_owner = host;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    _ = try drainCopies(host, run);
    const input_begin = run.owner.replayInputs().len;
    const schedule_begin = run.owner.scheduleRecords().len;
    var tickets: [200]music.MusicRequestTicketV1 = undefined;
    stage = "submit two hundred without pumping";
    for (&tickets) |*ticket| ticket.* = try run.owner.submitV1(run.bank.?, .@"resume");
    try t.expectEqual(@as(u32, 200), (try run.owner.drainStatusV1()).queued_requests);
    try t.expectEqual(input_begin, run.owner.replayInputs().len);
    try t.expect((try host.poll()) == .empty);
    stage = "one actual public tick";
    try run.pump();
    try t.expectEqual(@as(u32, 199), (try run.owner.drainStatusV1()).queued_requests);
    try t.expectEqual(input_begin + 1, run.owner.replayInputs().len);
    try t.expectEqual(schedule_begin, run.owner.scheduleRecords().len);
    try t.expect((try host.poll()) == .frame);
    try t.expectEqual(@as(u32, 1), host.frame.header.record_count);
    try t.expectEqual(@as(u64, 1), host.frame.header.offered_records);
    try t.expectEqual(@as(u64, 0), host.frame.header.loss.dropped_records);
    try t.expectEqual(@as(u64, 0), host.frame.header.loss.dropped_publications);
    try t.expectEqual(.control_tick, host.frame.header.operation);
    const row = host.frame.recordAt(0).?;
    try t.expect(row.fact == .input);
    try t.expectEqual(@as(u64, @intCast(input_begin)), row.source_ordinal);
    try t.expectEqualDeep(run.owner.replayInputs()[input_begin], row.fact.input);
    try t.expectEqual(row.fact.input.position.control_tick, host.frame.header.control_tick.?);
    try t.expectEqual(tickets[0].request_id, row.fact.input.payload.request.request_id);
    try t.expect(host.frame.recordAt(1) == null);
    try t.expect((try host.poll()) == .empty);
    stage = "detach and actual runtime cleanup";
    try run.owner.detachObserverV1(handle);
    try t.expectEqual(.detached, (try drainCopies(host, run)).?.reason);
    try run.finish();
    live = false;
    try host.destroy();
    host_owner = null;
}

test "observer Storage truncates real collected canonical copies at sixty four with exact loss" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    var live = true;
    var host_owner: ?*bridge.Host = null;
    defer cleanupObservedRun(run, live, host_owner);
    var stage: []const u8 = "collect genuine public request records";
    errdefer |err| std.debug.print("observer Storage staging at {s}: {s}\n", .{ stage, @errorName(err) });
    try run.load();
    const input_begin = run.owner.replayInputs().len;
    // Each canonical Position originates in a distinct real public Control tick.
    // This is not a claim that the public producer batches these in one tick.
    for (0..o.record_capacity + 1) |i| {
        const ticket = try run.owner.submitV1(run.bank.?, .@"resume");
        try run.pump();
        const inputs = run.owner.replayInputs();
        try t.expectEqual(input_begin + i + 1, inputs.len);
        try t.expectEqual(ticket.request_id, inputs[input_begin + i].payload.request.request_id);
        try inputs[input_begin + i].validate();
        if (i != 0) try t.expect(inputs[input_begin + i].position.control_tick > inputs[input_begin + i - 1].position.control_tick);
        while (try run.owner.pollReceiptV1()) |_| {}
    }
    const copied = try a.dupe(music.trace.Input, run.owner.replayInputs()[input_begin..]);
    defer a.free(copied);
    const status = try run.owner.snapshotV1();
    const schedule_begin = run.owner.scheduleRecords().len;
    try t.expectEqual(@as(usize, o.record_capacity + 1), copied.len);
    try run.finish();
    live = false;

    stage = "Storage layer publication from retained canonical copies";
    const host = try hostCreate();
    host_owner = host;
    const handle = try host.storage.attach(status.context, input_begin, schedule_begin);
    // This standalone Storage publisher must close before host destruction on
    // failure too; it owns no runtime or resource receipt.
    defer if (host_owner) |value| {
        if (value.storage.usage().publisher_attached) value.storage.close(status, .detached);
    };
    try host.adopt(handle);
    for (copied, 0..) |record, i| host.storage.recordInput(input_begin + i, record);
    host.storage.publish(status, .control_operation, null);
    try t.expect((try host.poll()) == .frame);
    try t.expectEqual(@as(u32, o.record_capacity), host.frame.header.record_count);
    try t.expectEqual(@as(u64, o.record_capacity + 1), host.frame.header.offered_records);
    try t.expectEqual(@as(u64, 1), host.frame.header.loss.dropped_records);
    try t.expectEqual(@as(u64, 0), host.frame.header.loss.dropped_publications);
    try t.expect(host.saw_debug_loss);
    try t.expectEqual(.control_operation, host.frame.header.operation);
    try t.expect(host.frame.header.control_tick == null);
    for (0..host.frame.header.record_count) |i| {
        const row = host.frame.recordAt(i).?;
        try t.expect(row.fact == .input);
        try t.expectEqual(@as(u64, @intCast(input_begin + i)), row.source_ordinal);
        try t.expectEqual(@as(u64, @intCast(i + 1)), row.sequence);
        try t.expectEqualDeep(copied[i], row.fact.input);
    }
    try t.expect(host.frame.recordAt(o.record_capacity) == null);
    try t.expect((try host.poll()) == .empty);
    stage = "Storage loss footer and normal host cleanup";
    host.storage.close(status, .detached);
    const footer = (try drainCopies(host, null)).?;
    try t.expectEqual(.detached, footer.reason);
    try t.expectEqual(@as(u64, 1), footer.loss.dropped_records);
    try t.expectEqual(@as(u64, o.record_capacity + 1), footer.offered_records);
    try host.destroy();
    host_owner = null;
}

const Barrier = struct {
    entered: std.atomic.Value(bool) = .init(false),
    resume_poll: std.atomic.Value(bool) = .init(false),
    fn hold(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.entered.store(true, .release);
        while (!self.resume_poll.load(.acquire)) std.atomic.spinLoopHint();
    }
};
const Reader = struct {
    host: *bridge.Host,
    failure: ?anyerror = null,
    fn call(self: *@This()) void {
        _ = self.host.poll() catch |err| {
            self.failure = err;
        };
    }
};

test "observer stalled active reader cannot be overwritten or block actual runtime destruction" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    var live = true;
    defer if (live) run.finish() catch unreachable;
    const host = try hostCreate();
    defer host.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    var barrier: Barrier = .{};
    host.storage.test_poll_hook = .{ .context = &barrier, .call = Barrier.hold };
    var reader: Reader = .{ .host = host };
    const thread = try std.Thread.spawn(.{}, Reader.call, .{&reader});
    var joined = false;
    defer if (!joined) {
        barrier.resume_poll.store(true, .release);
        thread.join();
    };
    while (!barrier.entered.load(.acquire)) std.atomic.spinLoopHint();
    const output = try a.create(o.Frame);
    defer a.destroy(output);
    try t.expectError(error.ObserverBusy, host.storage.poll(handle, output));
    try t.expectError(error.ObserverBusy, host.storage.releaseReader(handle));
    try t.expectError(error.ObserverInUse, host.storage.destroy());
    // Full queue cannot overwrite the cell currently owned by Reader. No reader
    // cursor participates in resource destruction, even with zero audio loaded.
    try run.finish();
    live = false;
    try t.expect(!host.storage.usage().publisher_attached);
    barrier.resume_poll.store(true, .release);
    thread.join();
    joined = true;
    host.storage.test_poll_hook = null;
    try t.expect(reader.failure == null);
    try t.expectEqual(@as(u64, 1), host.frame.header.sequence);
    try t.expectEqual(.subscribed, host.frame.header.operation);
    const saved = host.frame.header;
    const footer = (try drainCopies(host, null)).?;
    try t.expectEqual(.runtime_destroyed, footer.reason);
    try t.expect(footer.loss.dropped_publications > 0);
    try t.expectEqual(@as(u64, 1), saved.sequence);
    const closed_again = try host.poll();
    try t.expectEqualDeep(footer, closed_again.closed);
}

test "observer detached reader cannot retain the runtime or reattach an active publisher" {
    const run = try f.Run.create(.{});
    const host = try hostCreate();
    defer host.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    try host.disconnect();
    try t.expectError(error.StaleObserver, host.storage.poll(handle, &host.frame));
    try t.expectError(error.ObserverInUse, host.destroy());
    try run.finish();
    try t.expect(!host.storage.usage().publisher_attached and !host.storage.usage().reader_attached);
}

test "observer exhausted publication sequence never wraps and closes with permanent incompleteness" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    const host = try hostCreate();
    defer host.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    _ = try drainCopies(host, run);
    host.storage.sequence = std.math.maxInt(u64);
    try run.pump();
    try run.owner.detachObserverV1(handle);
    const footer = (try drainCopies(host, run)).?;
    try t.expectEqual(std.math.maxInt(u64), footer.attempted_publications);
    try t.expect(footer.loss.counters_exhausted and footer.loss.dropped_publications >= 2);
}

test "observer allocator failures unwind both host allocations without retained owners" {
    for (0..2) |index| {
        var failing = t.FailingAllocator.init(a, .{ .fail_index = index });
        try t.expectError(error.OutOfMemory, bridge.Host.create(failing.allocator(), try bridge.Host.requiredBytes()));
    }
}

test "observer Control publication poll and closure allocate nothing after host construction" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    var live = true;
    defer if (live) run.finish() catch unreachable;
    var failing = t.FailingAllocator.init(a, .{});
    const host = try bridge.Host.create(failing.allocator(), try bridge.Host.requiredBytes());
    const allocations = failing.alloc_index;
    failing.fail_index = allocations;
    try host.adopt(try run.owner.subscribeObserverV1(host.storage));
    try run.load();
    _ = try run.start();
    _ = try drainCopies(host, run);
    try run.finish();
    live = false;
    try t.expect((try drainCopies(host, null)) != null);
    try t.expectEqual(allocations, failing.alloc_index);
    try host.destroy();
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}
