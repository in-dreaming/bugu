//! First source-only consumers of explicit public duck support. Actual graph
//! bootstrap and scheduler/DSP terminals are observed through the one owner.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const music = audio.music;
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const producer = @import("sme-music-policy-compiler");
const pf = @import("sme-music-policy-fixture");
const base = @import("sme-bus-bank-fixture");
const f = @import("sme-runtime-v1-fixture");
const t = std.testing;
const a = t.allocator;
const preset = music.DuckPresetId.fromName("early-mono") catch unreachable;
fn buildDuck() !compiler.BuildResult {
    return buildDuckHold(64);
}
fn buildDuckHold(hold: u32) !compiler.BuildResult {
    return buildDuckProfile(hold, 16, false);
}
fn buildDuckProfile(hold: u32, release: u32, audible_sfx: bool) !compiler.BuildResult {
    const session = try pf.Session.create(a, false);
    defer session.deinit();
    const source = try base.stereoSource(a, rt.channel_layout.mono);
    defer a.free(source);
    const text = if (audible_sfx) try std.mem.concat(a, u8, &.{ source, "\n[[graph_edges]]\nid=\"public-stop-sfx-output\"\nsource=\"dialogue\"\ndestination=\"output\"\n" }) else try a.dupe(u8, source);
    defer a.free(text);
    const ast = try compiler.parse(a, text);
    session.ast.deinit();
    session.ast = ast;
    session.ast.metadata.required_capabilities |= bank.schema.bit(.music_policy_v1);
    const ducks = [_]producer.source.Duck{.{ .key = session.ast.tables.buses[0].key, .bus = 0, .reduction_db = 6, .priority = 0, .authored_order = 0, .attack_frames = 0, .hold_frames = hold, .release_frames = release }};
    try producer.attach(&session.ast, .{ .sample_rate = 48000, .ducks = &ducks });
    return session.build();
}
fn loadGraph(run: *f.Run, bytes: []const u8) !void {
    const ticket = try run.owner.loadBank(bytes);
    try t.expectEqual(.queued, (try run.owner.loadProgressV1(ticket)).stage);
    try t.expect(!(try run.owner.loadProgressV1(ticket)).render_permitted);
    try t.expect(try run.owner.workerOneV1());
    // A conforming host never guesses that Worker completion permits Render.
    try t.expectEqual(.control_admission, (try run.owner.loadProgressV1(ticket)).stage);
    for (0..4) |_| {
        const progress = try run.owner.loadProgressV1(ticket);
        if (progress.render_permitted) break;
        try t.expectEqual(@as(u64, 0), run.renderer.renderFrame());
        try t.expectEqual(@as(u64, 0), run.renderer.callObservation().sequence);
        try run.pump();
    }
    const progress = try run.owner.loadProgressV1(ticket);
    try t.expectEqual(.bootstrap, progress.stage);
    try t.expect(progress.render_permitted);
    try t.expectEqual(.pending, try run.owner.pollLoad(ticket));
    const pending_bank = (try run.owner.snapshotV1()).bank.?;
    try t.expectError(error.InvalidState, run.owner.acquireSoundV1(pending_bank, base.sound_sfx));
    try t.expectError(error.InvalidState, run.owner.acquireSound(@enumFromInt(0), base.sound_sfx));
    const pcm = try run.render(256);
    defer a.free(pcm);
    try run.pump();
    const status = try run.owner.pollLoad(ticket);
    try t.expect(status == .ready);
    run.bank = status.ready.bank;
    try t.expectEqual(.ready, (try run.owner.loadProgressV1(ticket)).stage);
    try run.owner.acknowledgeLoad(ticket);
    try t.expectError(error.InvalidHandle, run.owner.loadProgressV1(ticket));
}
test "public policy profile validation is explicit and unknown values reject" {
    try t.expectError(error.UnsupportedCapability, (music.MusicRuntimeConfigV1{ .policy_support = @enumFromInt(255) }).validate());
    try t.expectError(error.UnsupportedCapability, (music.MusicRuntimeConfigV1{ .policy_support = .duck_v1 }).validate());
    try (music.MusicRuntimeConfigV1{ .policy_support = .duck_v1, .control_driver = .integrated }).validate();
    try t.expect(!music.capabilities.full_runtime);
}
test "public policy heap storage allocation failure rolls back the same constructor" {
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    defer control.destroy() catch unreachable;
    const renderer = try a.create(audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = audio.RuntimeRenderer.init(control, 48000);
    // MusicRuntime and the optional pool are the two allocations; no whole-pool
    // temporary is made. These failures must leave the Control attachment empty.
    for (0..2) |index| {
        var failing = t.FailingAllocator.init(a, .{ .fail_index = index });
        try t.expectError(error.OutOfMemory, music.MusicRuntime.createV1(failing.allocator(), control, renderer, .{ .policy_support = .duck_v1, .control_driver = .integrated }));
        try t.expect(control.music_runtime == null);
        try t.expect(renderer.music_trace == null);
        try t.expectEqual(@as(usize, 0), failing.allocated_bytes - failing.freed_bytes);
    }
}
test "default public load rejects real policy bank and opted-in host observes bootstrap permission" {
    var built = try buildDuck();
    defer built.deinit();
    const default = try f.Run.create(.{ .control_driver = .integrated });
    const ticket = try default.owner.loadBank(built.bytes);
    try t.expect(try default.owner.workerOneV1());
    const rejected = try default.owner.pollLoad(ticket);
    try t.expect(rejected == .failed);
    try t.expectEqual(music.MusicRuntimeFailureV1.unsupported_capability, rejected.failed);
    try default.owner.acknowledgeLoad(ticket);
    try default.finish();
    const enabled = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    try loadGraph(enabled, built.bytes);
    try enabled.finish();
}
test "public duck begin has actual phase then independent release frontier and acknowledgement" {
    var built = try buildDuck();
    defer built.deinit();
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    try loadGraph(run, built.bytes);
    const request = try run.owner.submitV1(run.bank.?, .{ .begin_duck = .{ .id = @enumFromInt(1), .preset = preset } });
    try run.pump(); // true accepted Position, no private schedule construction
    try run.pump(); // prepare and publish through the same live TickV1
    const samples = try run.render(512);
    a.free(samples);
    for (0..3) |_| try run.pump();
    var accepted: u32 = 0;
    var executed: u32 = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        if (!std.meta.eql(receipt.ticket, request)) continue;
        switch (receipt.event) {
            .accepted => accepted += 1,
            .terminal => |value| {
                try t.expect(value == .executed);
                executed += 1;
            },
        }
    }
    try t.expectEqual(@as(u32, 1), accepted);
    try t.expectEqual(@as(u32, 1), executed);
    const lifetime = try run.owner.duckLifetimeV1(request);
    try t.expect(lifetime.begin_phase != null and lifetime.terminal != null and lifetime.physical_drained);
    try t.expectEqual(.expired, lifetime.terminal.?.reason);
    try t.expect(lifetime.terminal.?.frame > lifetime.begin_phase.?.effective_frame);
    try t.expect(lifetime.terminal.?.release_frontier <= run.renderer.renderFrame());
    try t.expectError(error.StaleDuck, run.owner.acknowledgeDuckV1(request, lifetime.incarnation + 1));
    try run.owner.acknowledgeDuckV1(request, lifetime.incarnation);
    try t.expectError(error.StaleDuck, run.owner.duckLifetimeV1(request));
    try run.finish();
}

test "public duck owner construction and empty shutdown run on targeted512KiB stack" {
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = audio.RuntimeRenderer.init(control, 48000);
    const Worker = struct {
        control: *audio.ControlRuntime,
        renderer: *audio.RuntimeRenderer,
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.work() catch |err| {
                self.failure = err;
            };
        }
        fn work(self: *@This()) !void {
            const owner = try music.MusicRuntime.createV1(a, self.control, self.renderer, .{ .control_driver = .integrated, .policy_support = .duck_v1 });
            const memory = try owner.memoryUsageV1();
            try t.expect(memory.policy_owner_storage_bytes != 0);
            try t.expect(memory.owner_storage_bytes >= memory.policy_owner_storage_bytes);
            try owner.shutdown();
            _ = try owner.controlTickV1(rt.max_control_drain);
            var pcm: [512]f32 = undefined;
            self.renderer.render(&pcm, 256, 2);
            _ = try owner.controlTickV1(rt.max_control_drain);
            _ = try owner.destroyQuiescent();
        }
    };
    var worker: Worker = .{ .control = control, .renderer = renderer };
    const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, Worker.run, .{&worker});
    thread.join();
    if (worker.failure) |err| return err;
}

test "public duck result slots block reuse until physical drain and exact host acknowledgement" {
    var built = try buildDuck();
    defer built.deinit();
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    try loadGraph(run, built.bytes);
    const first = try run.owner.submitV1(run.bank.?, .{ .begin_duck = .{ .id = @enumFromInt(7), .preset = preset } });
    try run.pump();
    const initial = try run.owner.duckLifetimeV1(first);
    try t.expectError(error.DrainPending, run.owner.acknowledgeDuckV1(first, initial.incarnation));
    const duplicate = try run.owner.submitV1(run.bank.?, .{ .begin_duck = .{ .id = @enumFromInt(7), .preset = preset } });
    try run.pump();
    const output = try run.render(512);
    a.free(output);
    for (0..3) |_| try run.pump();
    var duplicates: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, duplicate) and receipt.event == .terminal) {
        try t.expectEqual(music.MusicRuntimeFailureV1.request_in_progress, receipt.event.terminal.rejected);
        duplicates += 1;
    };
    try t.expectEqual(@as(usize, 1), duplicates);
    const done = try run.owner.duckLifetimeV1(first);
    try t.expect(done.physical_drained);
    try run.owner.acknowledgeDuckV1(first, done.incarnation);
    const reused = try run.owner.submitV1(run.bank.?, .{ .begin_duck = .{ .id = @enumFromInt(7), .preset = preset } });
    try run.pump();
    const fresh = try run.owner.duckLifetimeV1(reused);
    try t.expect(fresh.incarnation != done.incarnation);
    try t.expectError(error.StaleDuck, run.owner.duckLifetimeV1(first));
    try run.finish();
}

test "public graph bootstrap retains actual early callback evidence and rolls back" {
    var built = try buildDuck();
    defer built.deinit();
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    const ticket = try run.owner.loadBank(built.bytes);
    try t.expect(!(try run.owner.loadProgressV1(ticket)).render_permitted);
    const output = try run.render(256); // intentional contract violation
    a.free(output);
    const sequence = run.renderer.callObservation().sequence;
    try t.expect(sequence != 0);
    try t.expect(try run.owner.workerOneV1());
    try run.pump(); // real graph reservation
    try run.pump(); // adoption rejects actual earlier callback; rolls graph back
    const status = try run.owner.pollLoad(ticket);
    try t.expect(status == .failed);
    try t.expectEqual(music.MusicRuntimeFailureV1.invalid_state, status.failed);
    try t.expectEqual(sequence, run.renderer.callObservation().sequence);
    try t.expectEqual(@as(usize, 0), (try run.control.busResourceUsage()).graphs);
    try run.owner.acknowledgeLoad(ticket);
    try run.finish();
}

fn expectSfxLive(run: *f.Run, instance: rt.InstanceHandle) !void {
    const lease = run.control.acquireSnapshot();
    defer lease.release();
    for (lease.snapshot.voices[0..lease.snapshot.voice_count]) |voice| if (voice.instance.eql(instance)) return;
    return error.MissingSfx;
}
fn beginLong(run: *f.Run, id: u64) !music.MusicRequestTicketV1 {
    const ticket = try run.owner.submitV1(run.bank.?, .{ .begin_duck = .{ .id = @enumFromInt(id), .preset = preset } });
    try run.pump();
    try run.pump();
    const pcm = try run.render(256);
    a.free(pcm);
    try run.pump();
    try t.expect((try run.owner.duckLifetimeV1(ticket)).begin_phase != null);
    return ticket;
}
fn takeTerminal(run: *f.Run, ticket: music.MusicRequestTicketV1) !@FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal") {
    var found: ?@FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal") = null;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket) and receipt.event == .terminal) {
        try t.expect(found == null);
        found = receipt.event.terminal;
    };
    return found orelse error.MissingTerminal;
}
test "public duck end after actual music pause retains begin epoch and ordinary SFX" {
    // A detector-only dialogue lane is not an audible SFX output route.
    var built = try buildDuckProfile(480000, 16, true);
    defer built.deinit();
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    try loadGraph(run, built.bytes);
    _ = try run.start();
    const sound = try run.owner.acquireSoundV1(run.bank.?, base.sound_sfx);
    const instance = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = instance, .owner = sound.owner, .params = .{} });
    sound.release();
    const begin = try beginLong(run, 10);
    const original = try run.owner.duckLifetimeV1(begin);
    const pause = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    const pause_pcm = try run.render(256);
    a.free(pause_pcm);
    try run.pump();
    try t.expect((try takeTerminal(run, pause)) == .executed);
    const paused = try run.owner.snapshotV1();
    try t.expectEqual(music.MusicRuntimeState.paused, paused.state);
    try t.expect(paused.transport_epoch > original.begin_phase.?.token.transport_epoch.value());
    const ending = try run.owner.submitV1(run.bank.?, .{ .end_duck = @enumFromInt(10) });
    try run.pump();
    try run.pump();
    const output = try run.render(512);
    try t.expect(f.peak(output) > 0);
    a.free(output);
    for (0..3) |_| try run.pump();
    const end_receipt = try takeTerminal(run, ending);
    try t.expect(end_receipt == .executed);
    try t.expectEqual(paused.transport_epoch, end_receipt.executed.token.transport_epoch.value());
    const result = try run.owner.duckLifetimeV1(begin);
    try t.expectEqualDeep(original.begin_phase, result.begin_phase);
    try t.expectEqual(.ended, result.terminal.?.reason);
    try t.expect(result.physical_drained);
    try t.expectEqual(music.MusicRuntimeState.paused, (try run.owner.snapshotV1()).state);
    try expectSfxLive(run, instance);
    try run.finish();
}
test "public music-only stop owns real duck cleanup without an active music group" {
    var built = try buildDuckHold(480000);
    defer built.deinit();
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    try loadGraph(run, built.bytes);
    const begin = try beginLong(run, 11);
    const stopped = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).in_flight_requests);
    try run.pump();
    const output = try run.render(512);
    a.free(output);
    for (0..3) |_| try run.pump();
    const receipt = try takeTerminal(run, stopped);
    try t.expect(receipt == .executed);
    const result = try run.owner.duckLifetimeV1(begin);
    try t.expectEqual(.ended, result.terminal.?.reason);
    try t.expect(result.physical_drained);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).in_flight_requests);
    try run.finish();
}
test "public end plan exhaustion terminates only that action and permits a genuine retry" {
    var built = try buildDuckHold(480000);
    defer built.deinit();
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    try loadGraph(run, built.bytes);
    const begin = try beginLong(run, 12);
    _ = try takeTerminal(run, begin);
    const ending = try run.owner.submitV1(run.bank.?, .{ .end_duck = @enumFromInt(12) });
    try run.pump();
    const next = run.owner.next_plan_id;
    run.owner.next_plan_id = std.math.maxInt(u64);
    try run.pump();
    run.owner.next_plan_id = next; // failed checked-add published no plan ID
    const failed = try takeTerminal(run, ending);
    try t.expect(failed == .rejected);
    try t.expectEqual(music.MusicRuntimeFailureV1.resource_limit, failed.rejected);
    try t.expect((try run.owner.duckLifetimeV1(begin)).terminal == null);
    const retry = try run.owner.submitV1(run.bank.?, .{ .end_duck = @enumFromInt(12) });
    try run.pump();
    try run.pump();
    const output = try run.render(512);
    a.free(output);
    for (0..3) |_| try run.pump();
    try t.expect((try takeTerminal(run, retry)) == .executed);
    try t.expect((try run.owner.duckLifetimeV1(begin)).physical_drained);
    try run.finish();
}
test "public unload drains owned duck and closes new leases while retaining foreign SFX graph" {
    // A detector-only dialogue lane is not an audible SFX output route.
    var built = try buildDuckProfile(480000, 16, true);
    defer built.deinit();
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    try loadGraph(run, built.bytes);
    const sound = try run.owner.acquireSoundV1(run.bank.?, base.sound_sfx);
    const instance = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = instance, .owner = sound.owner, .params = .{} });
    sound.release();
    const begin = try beginLong(run, 13);
    try t.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    try t.expectError(error.InvalidState, run.owner.acquireSoundV1(run.bank.?, base.sound_sfx));
    try run.pump();
    const output = try run.render(512);
    a.free(output);
    for (0..3) |_| try run.pump();
    try t.expect((try run.owner.duckLifetimeV1(begin)).physical_drained);
    try expectSfxLive(run, instance);
    try t.expect((try run.owner.drainStatusV1()).policy_graph_retained);
    try run.control.submitStop(.{ .instance = instance, .fade_frames = 0 });
    for (0..4) |_| {
        const tail = try run.render(256);
        a.free(tail);
        try run.pump();
    }
    try run.pump(); // post-publication zero-lease collection
    try t.expectEqual(music.MusicRuntimeState.uninitialized, (try run.owner.snapshotV1()).state);
    try t.expect((try run.owner.drainStatusV1()).policy_graph_retained);
    try run.finish();
}
test "public bootstrap reservation allocation failure retires the loaded candidate and pool" {
    var built = try buildDuck();
    defer built.deinit();
    for ([_]bool{ false, true }) |after_reservation| {
        const control = try audio.ControlRuntime.create(a);
        defer a.destroy(control);
        const renderer = try a.create(audio.RuntimeRenderer);
        defer a.destroy(renderer);
        renderer.* = audio.RuntimeRenderer.init(control, 48000);
        var failing = t.FailingAllocator.init(a, .{});
        const owner = try music.MusicRuntime.createV1(failing.allocator(), control, renderer, .{ .control_driver = .integrated, .policy_support = .duck_v1 });
        const ticket = try owner.loadBank(built.bytes);
        try t.expect(try owner.workerOneV1());
        if (after_reservation) {
            _ = try owner.controlTickV1(rt.max_control_drain);
            try t.expectEqual(@as(usize, 1), (try control.busResourceUsage()).graphs);
        }
        // First graph reservation allocation or first activation allocation after
        // successful reservation. Both occur after the optional owner pool exists.
        failing.fail_index = failing.alloc_index;
        _ = try owner.controlTickV1(rt.max_control_drain);
        const status = try owner.pollLoad(ticket);
        try t.expect(status == .failed);
        try t.expectEqual(music.MusicRuntimeFailureV1.out_of_memory, status.failed);
        failing.fail_index = std.math.maxInt(usize);
        try owner.acknowledgeLoad(ticket);
        try owner.shutdown();
        _ = try owner.controlTickV1(rt.max_control_drain);
        var output: [512]f32 = undefined;
        renderer.render(&output, 256, 2);
        _ = try owner.controlTickV1(rt.max_control_drain);
        _ = try owner.destroyQuiescent();
        try t.expectEqual(@as(usize, 0), failing.allocated_bytes - failing.freed_bytes);
    }
}

test "duck-only admission rejects genuine stinger and acoustic records before adoption" {
    const session = try pf.Session.create(a, true);
    defer session.deinit();
    try session.attach();
    var built = try session.build();
    defer built.deinit();
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    const ticket = try run.owner.loadBank(built.bytes);
    try t.expect(try run.owner.workerOneV1());
    const status = try run.owner.pollLoad(ticket);
    try t.expect(status == .failed);
    try t.expectEqual(music.MusicRuntimeFailureV1.unsupported_capability, status.failed);
    try t.expectEqual(@as(u64, 0), run.control.scheduled.context_id);
    try t.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
    try run.owner.acknowledgeLoad(ticket);
    try run.finish();
}
test "slow public duck result consumer is bounded while real physical leases retire" {
    var built = try buildDuck();
    defer built.deinit();
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    try loadGraph(run, built.bytes);
    const before = try run.owner.memoryUsageV1();
    var first: music.MusicRequestTicketV1 = undefined;
    for (0..64) |i| {
        const request = try run.owner.submitV1(run.bank.?, .{ .begin_duck = .{ .id = @enumFromInt(i + 1), .preset = preset } });
        if (i == 0) first = request;
        try run.pump();
        try run.pump();
        const output = try run.render(512);
        a.free(output);
        for (0..3) |_| try run.pump();
        // Neither receipt queue nor logical lifetime result is consumed here.
        try t.expect((try run.owner.duckLifetimeV1(request)).physical_drained);
    }
    const full = try run.owner.drainStatusV1();
    try t.expectEqual(@as(u32, 64), full.policy_occupied_slots);
    try t.expectEqual(@as(u32, 64), full.policy_retained_results);
    try t.expectEqual(@as(u32, 0), full.policy_physical_lifetimes);
    try t.expectEqual(@as(usize, 0), (try run.control.busResourceUsage()).batches);
    try t.expectEqual(before.owner_storage_bytes, (try run.owner.memoryUsageV1()).owner_storage_bytes);
    const overflow = try run.owner.submitV1(run.bank.?, .{ .begin_duck = .{ .id = @enumFromInt(65), .preset = preset } });
    try run.pump();
    const rejected = try takeTerminal(run, overflow);
    try t.expect(rejected == .rejected);
    try t.expectEqual(music.MusicRuntimeFailureV1.resource_limit, rejected.rejected);
    const old = try run.owner.duckLifetimeV1(first);
    try run.owner.acknowledgeDuckV1(first, old.incarnation);
    const fresh = try run.owner.submitV1(run.bank.?, .{ .begin_duck = .{ .id = @enumFromInt(65), .preset = preset } });
    try run.pump();
    try t.expect((try run.owner.duckLifetimeV1(fresh)).incarnation > old.incarnation);
    try run.finish();
}
test "shutdown retires an accepted unprepared duck without inventing a phase" {
    var built = try buildDuckHold(480000);
    defer built.deinit();
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    try loadGraph(run, built.bytes);
    const request = try run.owner.submitV1(run.bank.?, .{ .begin_duck = .{ .id = @enumFromInt(20), .preset = preset } });
    try run.pump();
    try run.owner.shutdown();
    const receipt = try takeTerminal(run, request);
    try t.expect(receipt == .rejected);
    try t.expectEqual(music.MusicRuntimeFailureV1.runtime_stopped, receipt.rejected);
    const result = try run.owner.duckLifetimeV1(request);
    try t.expect(result.begin_phase == null and result.terminal == null and result.physical_drained);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).in_flight_requests);
    try run.finish();
}

test "public bootstrap plan counter exhaustion reports failed load and retires at unchanged frame" {
    var built = try buildDuck();
    defer built.deinit();
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    var live = true;
    defer if (live) run.finish() catch |err| {
        // Preserve the first assertion/error instead of panicking in cleanup.
        std.debug.print("bootstrap counter cleanup: {s}\n", .{@errorName(err)});
    };
    const ticket = try run.owner.loadBank(built.bytes);
    try t.expect(try run.owner.workerOneV1());
    try run.pump(); // Real graph reservation; no generation adoption or Render.
    try t.expectEqual(@as(usize, 1), (try run.control.busResourceUsage()).graphs);
    try t.expectEqual(.control_admission, (try run.owner.loadProgressV1(ticket)).stage);
    run.owner.next_plan_id = std.math.maxInt(u64);
    const first_error: ?anyerror = first: {
        run.pump() catch |err| break :first err;
        break :first null;
    };
    const status = try run.owner.pollLoad(ticket);
    const progress = try run.owner.loadProgressV1(ticket);
    const retry_error: ?anyerror = retry: {
        run.pump() catch |err| break :retry err;
        break :retry null;
    };
    const resources = try run.control.busResourceUsage();
    const drain = try run.owner.drainStatusV1();
    const snapshot = try run.owner.snapshotV1();
    const frame = run.renderer.renderFrame();
    const calls = run.renderer.callObservation().sequence;
    std.debug.print("bootstrap counter: first={s} status={s} retry={s} graphs={d} plans={d} live={d} frame={d} calls={d}\n", .{
        if (first_error) |err| @errorName(err) else "none", @tagName(status),
        if (retry_error) |err| @errorName(err) else "none", resources.graphs,
        drain.pending_plans,                                drain.live_instances,
        frame,                                              calls,
    });
    // Complete actual shutdown before checking the red/green observations. A
    // failed load assertion must not hide its result behind fixture leaks.
    try run.finish();
    live = false;
    try t.expectEqual(@as(?anyerror, error.Overflow), first_error);
    try t.expect(status == .failed);
    try t.expectEqual(music.MusicRuntimeFailureV1.resource_limit, status.failed);
    try t.expectEqual(.failed, progress.stage);
    try t.expect(!progress.render_permitted);
    try t.expectEqual(@as(?anyerror, null), retry_error);
    try t.expectEqual(@as(usize, 0), resources.graphs);
    try t.expectEqual(@as(u32, 0), drain.pending_plans);
    try t.expectEqual(@as(u32, 0), drain.live_instances);
    try t.expect(!drain.policy_graph_retained);
    try t.expectEqual(music.MusicRuntimeState.uninitialized, snapshot.state);
    try t.expect(snapshot.bank == null);
    try t.expectEqual(@as(u64, 0), frame);
    try t.expectEqual(@as(u64, 0), calls);
}

test "public active and interrupt stop retain original phase through long duck drain and foreign SFX" {
    // The public graph explicitly routes the real SFX asset to output; the base
    // fixture's dialogue detector lane alone is not an audible SFX route.
    var built = try buildDuckProfile(480000, 2048, true);
    defer built.deinit();
    for ([_]bool{ false, true }) |interrupting| {
        const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1, .quantum_frames = 64 });
        var live = true;
        defer if (live) run.finish() catch |err| {
            std.debug.print("active stop cleanup: {s}\n", .{@errorName(err)});
        };
        try loadGraph(run, built.bytes);
        const sound = try run.owner.acquireSoundV1(run.bank.?, base.sound_sfx);
        const foreign = try run.control.reserveInstance();
        try run.control.submitPlay(.{ .instance = foreign, .owner = sound.owner, .params = .{ .loop = true } });
        sound.release();
        try run.pump();
        const before = try run.render(600);
        const before_peak = f.peak(before);
        a.free(before);
        try t.expect(before_peak > 0);
        try run.pump();
        const start = try run.start();
        try t.expect((try takeTerminal(run, start)) == .executed);
        const begin = try beginLong(run, 801);
        const original = try run.owner.duckLifetimeV1(begin);
        _ = try takeTerminal(run, begin);
        if (interrupting) {
            _ = try run.owner.submitV1(run.bank.?, .pause);
            try run.pump(); // Publish a real pending action for stop to interrupt.
            try t.expect(run.owner.pending != null);
        }
        const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
        try run.pump();
        if (interrupting) try t.expect(run.owner.interruption != null);
        var actual_main: ?music.PhaseReceipt = null;
        var returned_main: ?music.PhaseReceipt = null;
        var stop_count: u32 = 0;
        var early_terminal = false;
        var early_ready = false;
        var observed_retained_stop = false;
        var terminal_observed: ?u64 = null;
        var drain_observed: ?u64 = null;
        var life = original;
        for (0..128) |_| {
            // Acquire the actual main phase while its real pending plan still
            // retains it, before the owner consumes/releases that plan.
            if (actual_main == null) if (run.owner.pending) |pending| if (pending.operation == .stop) {
                var cursor: u16 = 0;
                actual_main = try run.control.pollPlanPhase(pending.plan, &cursor);
            };
            try run.pump();
            life = try run.owner.duckLifetimeV1(begin);
            const state = try run.owner.snapshotV1();
            const drain = try run.owner.drainStatusV1();
            if (actual_main != null and !life.physical_drained) {
                observed_retained_stop = observed_retained_stop or drain.in_flight_requests == 1;
                early_ready = early_ready or state.state == .ready;
            }
            while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, stop) and receipt.event == .terminal) {
                stop_count += 1;
                if (receipt.event.terminal == .executed) returned_main = receipt.event.terminal.executed;
                early_terminal = early_terminal or !life.physical_drained;
                terminal_observed = run.renderer.renderFrame();
            };
            if (life.physical_drained) {
                drain_observed = run.renderer.renderFrame();
                break;
            }
            const output = try run.render(64);
            a.free(output);
        }
        try expectSfxLive(run, foreign);
        const output = try run.render(600);
        const after_peak = f.peak(output);
        a.free(output);
        const final_state = try run.owner.snapshotV1();
        const final_drain = try run.owner.drainStatusV1();
        std.debug.print("active stop: interrupt={} actual_phase={any} returned_phase={any} terminal_observed={any} drained={any} early_terminal={} early_ready={} sfx_peak={d}\n", .{ interrupting, actual_main, returned_main, terminal_observed, drain_observed, early_terminal, early_ready, after_peak });
        // Preserve all observed facts before actual cleanup, then discriminate.
        try run.finish();
        live = false;
        try t.expect(actual_main != null and returned_main != null);
        try t.expectEqualDeep(actual_main, returned_main);
        try t.expect(observed_retained_stop and !early_terminal and !early_ready);
        try t.expectEqual(@as(u32, 1), stop_count);
        try t.expect(terminal_observed != null and drain_observed != null);
        try t.expect(terminal_observed.? >= drain_observed.?);
        try t.expect(life.physical_drained and life.terminal != null);
        try t.expectEqual(.ended, life.terminal.?.reason);
        try t.expect(life.terminal.?.release_frontier <= drain_observed.?);
        try t.expectEqualDeep(original.begin_phase, life.begin_phase);
        try t.expect(after_peak > 0);
        try t.expectEqual(music.MusicRuntimeState.ready, final_state.state);
        try t.expectEqual(@as(u32, 0), final_drain.in_flight_requests);
        try t.expectEqual(@as(u32, 0), final_drain.policy_physical_lifetimes);
    }
}
