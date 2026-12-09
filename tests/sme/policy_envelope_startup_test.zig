//! Startup-only reservation: two separate initial bindings, not a live rebind.
//! Candidate only until the named gate compiles and runs these public fixtures.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const f = @import("sme-runtime-v1-fixture");
const fills = @import("sme-runtime-resident-fills-fixture");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const producer = @import("sme-music-policy-compiler");
const pf = @import("sme-music-policy-fixture");
const base = @import("sme-bus-bank-fixture");
const codec = @import("sme-live-codec");
const t = std.testing;
const a = t.allocator;
const Config = music.MusicRuntimeConfigV1;
const config: Config = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 32 };
const stinger = music.StingerId.fromName("early-sfx-entry") catch unreachable;

// Allocate every outer object in its final storage before constructing/attaching
// the owner. No fallible allocation or backend initialization follows attachment.
fn create(allocator: std.mem.Allocator) !*f.Run {
    const run = try a.create(f.Run);
    errdefer a.destroy(run);
    const control = try audio.ControlRuntime.create(a);
    errdefer a.destroy(control);
    errdefer control.destroy() catch @panic("unattached control cleanup failed");
    const renderer = try a.create(audio.RuntimeRenderer);
    errdefer a.destroy(renderer);
    renderer.initInPlace(control, 48000);
    try run.backend.initInPlace(renderer, config.quantum_frames, 2);
    run.control = control;
    run.renderer = renderer;
    run.bank = null;
    run.owner = music.MusicRuntime.createV1WithPolicyEnvelope(allocator, control, renderer, config, .resident_stinger_startup_v1) catch |err| {
        try t.expect(control.music_runtime == null and renderer.music_trace == null);
        try t.expectEqual(@as(u64, 0), control.scheduled.context_id);
        return err;
    };
    return run;
}
fn finish(run: *f.Run) void {
    run.finish() catch @panic("envelope fixture did not actually drain");
}
fn advance(run: *f.Run, count: u32) !void {
    const pcm = try run.render(count);
    a.free(pcm);
}
fn awaitLoad(run: *f.Run, ticket: music.MusicLoadTicketV1) !void {
    for (0..32) |_| {
        try run.pump();
        const state = try run.owner.pollLoad(ticket);
        switch (state) {
            .ready => |ready| {
                run.bank = ready.bank;
                try run.owner.acknowledgeLoad(ticket);
                return;
            },
            .failed => return error.UnexpectedLoadFailure,
            .pending => {},
        }
        // An adopted bootstrap candidate may expose diagnostic identity, but
        // never grants producer admission before the executed graph install.
        if ((try run.owner.snapshotV1()).bank) |pending_bank| {
            try t.expectError(error.StaleAssetGeneration, run.owner.submitV1(pending_bank, .{ .trigger_stinger = stinger }));
        }
        if ((try run.owner.loadProgressV1(ticket)).render_permitted) try advance(run, 32);
    }
    return error.LoadNeverReady;
}
fn ordinaryLoad(run: *f.Run, bytes: []const u8) !void {
    const ticket = try run.owner.loadBank(bytes);
    try t.expect(try run.owner.workerOneV1());
    try awaitLoad(run, ticket);
}
fn buildStinger() !compiler.BuildResult {
    return buildStingerWithFill(false);
}
fn buildStingerWithFill(with_fill: bool) !compiler.BuildResult {
    const session = try pf.Session.create(a, false);
    defer session.deinit();
    const source = try base.stereoSource(a, audio.runtime.channel_layout.mono);
    defer a.free(source);
    const text = try std.mem.concat(a, u8, &.{ source, "\n[[graph_edges]]\nid=\"stinger-foreign-sfx\"\nsource=\"dialogue\"\ndestination=\"output\"\n" });
    defer a.free(text);
    const augmented = if (with_fill) blk: {
        const needle = "steps={first=0,count=0}";
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, text, needle));
        const changed = try std.mem.replaceOwned(u8, a, text, needle, "steps={first=0,count=1}");
        defer a.free(changed);
        break :blk try std.mem.concat(a, u8, &.{ changed, "\n[[fill_steps]]\nid=\"envelope-forbidden-fill\"\nsegment=\"early-calm-segment\"\nentry=\"early-calm-entry\"\nexit=\"early-calm-exit\"\n" });
    } else try a.dupe(u8, text);
    defer a.free(augmented);
    const ast = try compiler.parse(a, augmented);
    session.ast.deinit();
    session.ast = ast;
    session.ast.metadata.required_capabilities |= bank.schema.bit(.music_policy_v1);
    const cues = try session.ast.arena.allocator().dupe(bank.schema.Cue, session.ast.tables.cues);
    cues[4].kind = .stinger;
    session.ast.tables.cues = cues;
    const rows = [_]producer.source.Stinger{.{ .key = cues[4].key, .segment = 2, .cue = 4 }};
    try producer.attach(&session.ast, .{ .sample_rate = 48000, .max_stingers = 4, .platform = .{ .stinger = .{ .sync = .immediate, .conflict = .@"defer", .max_polyphony = 1, .repeat_frames = 0, .deadline_frames = 20000, .duck_preset = @as(?u64, null) } }, .stingers = &rows });
    return session.build();
}
fn graphLoad(run: *f.Run, bytes: []const u8) !void {
    const ticket = try run.owner.loadBankWithPolicyProfileV1(bytes, .resident_stinger_v1);
    try t.expectEqual(.disabled, run.owner.activePolicySupportV1());
    try t.expect(try run.owner.workerOneV1());
    // Worker completion is intent, not producer authorization.
    try t.expectEqual(.disabled, run.owner.activePolicySupportV1());
    try awaitLoad(run, ticket);
    try t.expectEqual(.resident_stinger_v1, run.owner.activePolicySupportV1());
    var installs: usize = 0;
    for (run.owner.scheduleRecords()) |entry| if (entry == .bus and entry.bus.operation == .install and entry.bus.result == .success) {
        installs += 1;
        try t.expect(entry.bus.executed_frame < run.renderer.renderFrame());
    };
    try t.expectEqual(@as(usize, 1), installs);
}
fn waitPhase(run: *f.Run, ticket: music.MusicRequestTicketV1) !music.PhaseReceipt {
    var accepted: usize = 0;
    for (0..400) |_| {
        try run.pump();
        while (try run.owner.pollReceiptV1()) |receipt| {
            try t.expectEqual(ticket, receipt.ticket);
            if (receipt.event == .accepted) {
                accepted += 1;
            } else {
                try t.expectEqual(@as(usize, 1), accepted);
                try t.expect(receipt.event.terminal == .executed);
                try t.expectEqual(.executed, receipt.event.terminal.executed.outcome);
                return receipt.event.terminal.executed;
            }
        }
        try advance(run, 32);
    }
    return error.NoActualExecution;
}

test "startup reservation preserves Config shape hash and is charged while inactive" {
    const fields = @typeInfo(Config).@"struct".fields;
    const names = [_][]const u8{ "version", "context", "kind", "seed", "quantum_frames", "capacity", "policy_support", "snapshot_profile", "layer_gain", "crossfade", "sfx_generation_custody", "control_driver", "streaming_reservation", "streamed_fill_mode", "boundary_stop", "preview_seek" };
    try t.expectEqual(names.len, fields.len);
    inline for (fields, 0..) |field, i| try t.expectEqualStrings(names[i], field.name);
    const plain = try f.Run.create(config);
    defer finish(plain);
    const reserved = try create(a);
    defer finish(reserved);
    try t.expectEqualDeep(try codec.configHash(config), try codec.configHash(plain.owner.config_v1));
    try t.expectEqualDeep(try codec.configHash(config), try codec.configHash(reserved.owner.config_v1));
    try t.expectEqual(.disabled, reserved.owner.activePolicySupportV1());
    const old = try plain.owner.memoryUsageV1();
    const now = try reserved.owner.memoryUsageV1();
    try t.expectEqual(@as(u64, 0), old.policy_owner_storage_bytes);
    try t.expect(now.policy_owner_storage_bytes > 0);
    try t.expectEqual(old.owner_storage_bytes + now.policy_owner_storage_bytes, now.owner_storage_bytes);
}

test "envelope constructor rejects incompatible selectors before allocating or attaching" {
    var cases = [_]Config{ config, config, config, config, config, config };
    cases[0].kind = .shipping_game;
    cases[1].control_driver = .resident_split;
    cases[2].policy_support = .resident_stinger_v1;
    cases[3].streaming_reservation = .release_profile;
    cases[4].streamed_fill_mode = .rolling_high_watermark;
    cases[5].snapshot_profile = .stream_direct_v1;
    for (cases) |value| {
        const control = try audio.ControlRuntime.create(a);
        defer a.destroy(control);
        defer control.destroy() catch unreachable;
        const renderer = try a.create(audio.RuntimeRenderer);
        defer a.destroy(renderer);
        renderer.initInPlace(control, 48000);
        var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
        try t.expectError(error.UnsupportedCapability, music.MusicRuntime.createV1WithPolicyEnvelope(failing.allocator(), control, renderer, value, .resident_stinger_startup_v1));
        try t.expect(!failing.has_induced_failure);
        try t.expect(control.music_runtime == null and renderer.music_trace == null);
        try t.expectError(error.UnsupportedCapability, music.MusicRuntime.createV1WithPolicyEnvelope(failing.allocator(), control, renderer, config, @enumFromInt(255)));
    }
}

test "constructor each allocation failure leaves no attachment and frees reservation once" {
    var completed = false;
    for (0..16) |index| {
        var failing = t.FailingAllocator.init(a, .{ .fail_index = index });
        const run = create(failing.allocator()) catch |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expect(failing.has_induced_failure);
            try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            continue;
        };
        failing.fail_index = std.math.maxInt(usize);
        try run.finish();
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        completed = true;
        break;
    }
    try t.expect(completed);
}

test "same startup config ordinary load executes two real resident fills with exact PCM and commitment" {
    const bytes = try fills.build(a, .{ .fills = 2 });
    defer a.free(bytes);
    const run = try create(a);
    defer finish(run);
    const reserved = (try run.owner.memoryUsageV1()).policy_owner_storage_bytes;
    try ordinaryLoad(run, bytes);
    try t.expectEqual(.disabled, run.owner.activePolicySupportV1());
    try t.expectEqual(reserved, (try run.owner.memoryUsageV1()).policy_owner_storage_bytes);
    try t.expectError(error.UnsupportedOperation, run.owner.submitV1(run.bank.?, .{ .trigger_stinger = stinger }));
    const initial = try fills.start(run);
    defer a.free(initial);
    try t.expectEqual(@as(f32, 0), f.peak(initial[0 .. fills.start_frame * 2]));
    const reference = initial[fills.start_frame * 2 ..][0 .. 64 * 2];
    try t.expect(f.peak(reference) > 0.005);
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = fills.state_target } });
    try run.pump();
    var previous: ?music.PhaseReceipt = null;
    for (0..3) |index| {
        const frame = fills.start_frame + fills.bar_frames * (index + 1);
        try fills.renderTo(run, frame);
        try run.pump();
        try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
        try t.expectEqual(fills.state_source, (try run.owner.snapshotV1()).committed_state);
        const pcm = try run.render(64);
        defer a.free(pcm);
        const ratio = std.math.pow(f32, 10, (fills.gains_db[index + 1] - fills.gains_db[0]) / 20);
        for (reference, pcm) |before, after| try t.expectApproxEqAbs(before * ratio, after, 0.00001);
        try t.expectEqual(fills.state_source, (try run.owner.snapshotV1()).committed_state);
        try run.pump();
        const phase = (try run.owner.pollPhaseReceiptV1()) orelse return error.MissingFillPhase;
        try t.expectEqual(.executed, phase.outcome);
        try t.expectEqual(frame, phase.effective_frame);
        if (previous) |prior| {
            try t.expectEqual(prior.token.plan_id, phase.token.plan_id);
            try t.expect(phase.token.phase_id.value() > prior.token.phase_id.value());
        }
        previous = phase;
        try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
        const status = try run.owner.snapshotV1();
        try t.expectEqual(fills.segments[index + 1], status.rendering_segment);
        try t.expectEqual(if (index < 2) fills.state_source else fills.state_target, status.committed_state);
    }
    var accepted: usize = 0;
    var executed: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqual(ticket, receipt.ticket);
        if (receipt.event == .accepted) accepted += 1 else {
            try t.expect(receipt.event.terminal == .executed);
            try t.expectEqualDeep(previous.?, receipt.event.terminal.executed);
            executed += 1;
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    try t.expectEqual(@as(usize, 1), executed);
}

const Capture = struct { pcm: []f32, phase: ?music.PhaseReceipt, first_frame: u64 };
fn captureGraph(bytes: []const u8, trigger: bool) !Capture {
    const run = try create(a);
    defer finish(run);
    const reserved = (try run.owner.memoryUsageV1()).policy_owner_storage_bytes;
    try graphLoad(run, bytes);
    try t.expectEqual(reserved, (try run.owner.memoryUsageV1()).policy_owner_storage_bytes);
    _ = try waitPhase(run, try run.owner.start(run.bank.?, base.state_calm));
    try t.expectEqual(base.state_calm, (try run.owner.snapshotV1()).committed_state);
    while (try run.owner.pollPhaseReceiptV1()) |_| {}
    const first = run.renderer.renderFrame();
    const ticket = if (trigger) try run.owner.submitV1(run.bank.?, .{ .trigger_stinger = stinger }) else null;
    const frames = base.segment_frames + 1024;
    const pcm = try a.alloc(f32, frames * 2);
    errdefer a.free(pcm);
    var phase: ?music.PhaseReceipt = null;
    var accepted: usize = 0;
    for (0..frames / 32) |index| {
        try run.pump();
        const block = try run.render(32);
        @memcpy(pcm[index * 64 ..][0..64], block);
        a.free(block);
        try run.pump();
        while (try run.owner.pollReceiptV1()) |receipt| {
            try t.expect(ticket != null);
            try t.expectEqual(ticket.?, receipt.ticket);
            if (receipt.event == .accepted) accepted += 1 else {
                try t.expect(phase == null);
                try t.expect(receipt.event.terminal == .executed);
                try t.expectEqual(.executed, receipt.event.terminal.executed.outcome);
                phase = receipt.event.terminal.executed;
            }
        }
    }
    for (pcm) |sample| try t.expect(std.math.isFinite(sample));
    try t.expect(f.peak(pcm) > 0);
    if (ticket) |actual| {
        try t.expectEqual(@as(usize, 1), accepted);
        try t.expect(phase != null);
        const lifetime = try run.owner.stingerLifetimeV1(actual);
        try t.expect(lifetime.physical_drained);
        try t.expectEqualDeep(phase.?, lifetime.start_phase.?);
        try t.expectEqual(.natural, lifetime.terminal.?.reason);
        try t.expectEqual(phase.?.effective_frame + base.segment_frames, lifetime.terminal.?.boundary_frame);
        try t.expectEqual(@as(?u64, lifetime.terminal.?.boundary_frame - 1), lifetime.terminal.?.last_sample_frame);
        try t.expectError(error.InvalidHandle, run.owner.acknowledgeStingerV1(actual, lifetime.incarnation + 1));
        try run.owner.acknowledgeStingerV1(actual, lifetime.incarnation);
        try t.expectError(error.InvalidHandle, run.owner.stingerLifetimeV1(actual));
    } else try t.expectEqual(@as(usize, 0), accepted);
    try t.expectError(error.UnsupportedCapability, run.owner.captureStateV1(run.bank.?));
    try t.expectError(error.UnsupportedCapability, run.owner.beginRecordingV1(.resident_serial_v1));
    return .{ .pcm = pcm, .phase = phase, .first_frame = first };
}

test "same startup config explicitly binds graph and stinger with real bootstrap lifetime and PCM contrast" {
    var built = try buildStinger();
    defer built.deinit();
    const baseline = try captureGraph(built.bytes, false);
    defer a.free(baseline.pcm);
    const triggered = try captureGraph(built.bytes, true);
    defer a.free(triggered.pcm);
    try t.expectEqual(baseline.first_frame, triggered.first_frame);
    const offset = triggered.phase.?.effective_frame - triggered.first_frame;
    try t.expect(offset < triggered.pcm.len / 2);
    try t.expectEqualSlices(f32, baseline.pcm[0 .. offset * 2], triggered.pcm[0 .. offset * 2]);
    const last = @min(triggered.pcm.len / 2, offset + base.segment_frames);
    var changed = false;
    for (baseline.pcm[offset * 2 .. last * 2], triggered.pcm[offset * 2 .. last * 2]) |before, after| changed = changed or @as(u32, @bitCast(before)) != @as(u32, @bitCast(after));
    try t.expect(changed);
}

fn rejectedLoad(run: *f.Run, bytes: []const u8, request: ?music.MusicPolicySupportV1) !void {
    const reservation = (try run.owner.memoryUsageV1()).policy_owner_storage_bytes;
    const ticket = if (request) |profile| try run.owner.loadBankWithPolicyProfileV1(bytes, profile) else try run.owner.loadBank(bytes);
    try t.expectEqual(.disabled, run.owner.activePolicySupportV1());
    try t.expect(try run.owner.workerOneV1());
    for (0..32) |_| {
        try run.pump();
        const status = try run.owner.pollLoad(ticket);
        if (status == .pending) continue;
        try t.expect(status == .failed);
        try t.expectEqual(.unsupported_capability, status.failed);
        try t.expectEqual(.disabled, run.owner.activePolicySupportV1());
        try t.expectEqual(@as(u64, 0), run.renderer.renderFrame());
        try t.expectEqual(@as(usize, 0), (try run.control.busResourceUsage()).graphs);
        try t.expectEqual(reservation, (try run.owner.memoryUsageV1()).policy_owner_storage_bytes);
        try run.owner.acknowledgeLoad(ticket);
        return;
    }
    return error.FailureNotPublished;
}

test "ordinary load does not infer graph profile and failed validation permits only original startup retry" {
    var graph = try buildStinger();
    defer graph.deinit();
    const run = try create(a);
    defer finish(run);
    try rejectedLoad(run, graph.bytes, null);
    // A genuine failed unadopted transaction was acknowledged; no renderer call
    // or lifetime reset is used to make this original startup retry possible.
    try graphLoad(run, graph.bytes);
    _ = try waitPhase(run, try run.owner.start(run.bank.?, base.state_calm));
}

test "explicit mismatched profile and unrelated stream fail without an active binding" {
    const resident = try fills.build(a, .{ .fills = 2 });
    defer a.free(resident);
    const streamed = try fills.build(a, .{ .fills = 2, .unrelated_stream = true });
    defer a.free(streamed);
    const run = try create(a);
    defer finish(run);
    try rejectedLoad(run, resident, .resident_stinger_v1);
    try rejectedLoad(run, streamed, null);
    try ordinaryLoad(run, resident);
    try t.expectEqual(.disabled, run.owner.activePolicySupportV1());
}

test "explicit profile API never promotes an ordinary owner or unsupported requested profile" {
    var built = try buildStinger();
    defer built.deinit();
    const ordinary = try f.Run.create(config);
    defer finish(ordinary);
    try t.expectError(error.UnsupportedCapability, ordinary.owner.loadBankWithPolicyProfileV1(built.bytes, .resident_stinger_v1));
    const run = try create(a);
    defer finish(run);
    try t.expectError(error.UnsupportedCapability, run.owner.loadBankWithPolicyProfileV1(built.bytes, .duck_v1));
    try t.expectError(error.UnsupportedCapability, run.owner.loadBankWithPolicyProfileV1(built.bytes, @enumFromInt(255)));
    try t.expectEqual(.disabled, run.owner.activePolicySupportV1());
    try t.expectEqual(@as(u64, 0), run.renderer.renderFrame());
}

test "authored graph plus real nonempty fill remains rejected by original composition admission" {
    var built = try buildStingerWithFill(true);
    defer built.deinit();
    const run = try create(a);
    defer finish(run);
    try rejectedLoad(run, built.bytes, .resident_stinger_v1);
}

test "provider contract is not silently widened by resident startup capacity" {
    const bytes = try fills.build(a, .{ .unrelated_stream = true });
    defer a.free(bytes);
    const provider = try music.BankSourceProviderV2.create(a, bytes, .{});
    defer provider.destroy() catch unreachable;
    const run = try create(a);
    defer finish(run);
    const before = try run.owner.memoryUsageV1();
    try t.expectError(error.UnsupportedCapability, run.owner.loadBankWithSourcesV2(bytes, provider.provider()));
    try t.expectEqual(@as(usize, 0), provider.counts.bind_attempts);
    try t.expectEqual(@as(usize, 0), provider.counts.open_attempts);
    try t.expectEqualDeep(before, try run.owner.memoryUsageV1());
    try t.expectEqual(.disabled, run.owner.activePolicySupportV1());
}

test "real graph reservation and activation OOM retire unadopted selection before original startup retry" {
    var built = try buildStinger();
    defer built.deinit();
    for ([_]bool{ false, true }) |after_reservation| {
        var failing = t.FailingAllocator.init(a, .{});
        const run = try create(failing.allocator());
        var live = true;
        defer if (live) {
            failing.fail_index = std.math.maxInt(usize);
            finish(run);
        };
        const reserved = (try run.owner.memoryUsageV1()).policy_owner_storage_bytes;
        const ticket = try run.owner.loadBankWithPolicyProfileV1(built.bytes, .resident_stinger_v1);
        try t.expect(try run.owner.workerOneV1());
        if (after_reservation) {
            try run.pump();
            try t.expectEqual(.resident_stinger_v1, run.owner.activePolicySupportV1());
            try t.expectEqual(@as(usize, 1), (try run.control.busResourceUsage()).graphs);
        }
        // Modify the allocator's own documented failure policy, not runtime
        // generation/graph state. The next real Control allocation must fail.
        failing.fail_index = failing.alloc_index;
        try run.pump();
        const status = try run.owner.pollLoad(ticket);
        try t.expect(status == .failed);
        try t.expectEqual(.out_of_memory, status.failed);
        try t.expect(failing.has_induced_failure);
        failing.fail_index = std.math.maxInt(usize);
        try t.expectEqual(.disabled, run.owner.activePolicySupportV1());
        try t.expectEqual(@as(usize, 0), (try run.control.busResourceUsage()).graphs);
        try t.expectEqual(@as(u64, 0), run.renderer.renderFrame());
        try t.expectEqual(reserved, (try run.owner.memoryUsageV1()).policy_owner_storage_bytes);
        try run.owner.acknowledgeLoad(ticket);
        try graphLoad(run, built.bytes);
        _ = try waitPhase(run, try run.owner.start(run.bank.?, base.state_calm));
        try run.finish();
        live = false;
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "queued and Worker-completed cancellation use real shutdown without inventing cancellable-load retry" {
    var built = try buildStinger();
    defer built.deinit();
    for ([_]bool{ false, true }) |worker_completed| {
        var counted = t.FailingAllocator.init(a, .{});
        const run = try create(counted.allocator());
        var live = true;
        defer if (live) finish(run);
        const ticket = try run.owner.loadBankWithPolicyProfileV1(built.bytes, .resident_stinger_v1);
        if (worker_completed) try t.expect(try run.owner.workerOneV1());
        try run.owner.shutdown();
        try run.pump();
        const status = try run.owner.pollLoad(ticket);
        try t.expect(status == .failed);
        try t.expectEqual(.cancelled, status.failed);
        try t.expectEqual(.disabled, run.owner.activePolicySupportV1());
        try t.expectEqual(@as(usize, 0), (try run.control.busResourceUsage()).graphs);
        try run.owner.acknowledgeLoad(ticket);
        try t.expectError(error.RuntimeStopped, run.owner.loadBankWithPolicyProfileV1(built.bytes, .resident_stinger_v1));
        try run.finish();
        live = false;
        try t.expectEqual(counted.allocated_bytes, counted.freed_bytes);
    }
}

test "real render and unload do not enable reuse or reinterpret selected capability as current admission" {
    var built = try buildStinger();
    defer built.deinit();
    const run = try create(a);
    defer finish(run);
    try graphLoad(run, built.bytes);
    _ = try waitPhase(run, try run.owner.start(run.bank.?, base.state_calm));
    const old = run.bank.?;
    try t.expectError(error.DrainPending, run.owner.unloadBank(old));
    try t.expectError(error.StaleAssetGeneration, run.owner.submitV1(old, .{ .trigger_stinger = stinger }));
    for (0..16) |_| {
        try run.pump();
        try advance(run, 256);
    }
    try run.pump();
    const snapshot = try run.owner.snapshotV1();
    try t.expectEqual(.uninitialized, snapshot.state);
    try t.expect(snapshot.bank == null);
    // The accessor is selected initial-binding capability, not current readiness.
    try t.expectEqual(.resident_stinger_v1, run.owner.activePolicySupportV1());
    try t.expectError(error.UnsupportedOperation, run.owner.loadBank(built.bytes));
    try t.expectError(error.UnsupportedOperation, run.owner.loadBankWithPolicyProfileV1(built.bytes, .resident_stinger_v1));
}

test "real Worker preparation OOM leaves reservation inactive and permits original acknowledged startup retry" {
    var built = try buildStinger();
    defer built.deinit();
    var failing = t.FailingAllocator.init(a, .{});
    const run = try create(failing.allocator());
    var live = true;
    defer if (live) {
        failing.fail_index = std.math.maxInt(usize);
        finish(run);
    };
    const ticket = try run.owner.loadBankWithPolicyProfileV1(built.bytes, .resident_stinger_v1);
    failing.fail_index = failing.alloc_index;
    try t.expect(try run.owner.workerOneV1());
    try t.expect(failing.has_induced_failure);
    failing.fail_index = std.math.maxInt(usize);
    try run.pump();
    const result = try run.owner.pollLoad(ticket);
    try t.expect(result == .failed);
    try t.expectEqual(.out_of_memory, result.failed);
    try t.expectEqual(.disabled, run.owner.activePolicySupportV1());
    try t.expectEqual(@as(usize, 0), (try run.control.busResourceUsage()).graphs);
    try run.owner.acknowledgeLoad(ticket);
    try graphLoad(run, built.bytes);
    try run.finish();
    live = false;
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}
