//! Actual public policy owner plus the versioned bank-backed source consumer.
//! No fabricated provider identity, generation, receipt or render result.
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
const Provider = music.BankSourceProviderV2;
const shared = music.MusicRuntime.SharedServiceTesting;
const stage = music.MusicRuntime.ReloadTesting;
const registry = music.MusicRuntime.RegistryTesting;
const preset = music.DuckPresetId.fromName("early-mono") catch unreachable;
const config: music.MusicRuntimeConfigV1 = .{ .control_driver = .integrated, .policy_support = .duck_v1, .streaming_reservation = .release_profile };
fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    if (std.mem.indexOf(u8, text.*, old) == null) return error.InvalidFixture;
    const next = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*); text.* = next;
}
fn build(streaming: bool, hold: u32) !compiler.BuildResult {
    const session = try pf.Session.create(a, false);
    defer session.deinit();
    var text = try base.stereoSource(a, rt.channel_layout.mono);
    defer a.free(text);
    if (streaming) {
        try replace(&text, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
        try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
        try replace(&text, "storage=\"streaming\"\nlayers={first=4,count=1}", "storage=\"resident\"\nlayers={first=4,count=1}");
    }
    const ast = try compiler.parse(a, text);
    session.ast.deinit(); session.ast = ast;
    session.ast.metadata.required_capabilities |= bank.schema.bit(.music_policy_v1);
    const ducks = [_]producer.source.Duck{.{ .key = session.ast.tables.buses[0].key, .bus = 0, .reduction_db = 6, .priority = 0, .authored_order = 0, .attack_frames = 0, .hold_frames = hold, .release_frames = 16 }};
    try producer.attach(&session.ast, .{ .sample_rate = 48000, .ducks = &ducks });
    return session.build();
}
fn workers(run: *f.Run) !void {
    for (0..rt.streaming.release_profile.job_capacity + 12) |_| if (!try run.owner.workerOneV1()) return;
    return error.WorkerDidNotDrain;
}
const Rig = struct {
    run: *f.Run,
    provider: *Provider,
    fn create(bytes: []const u8, fault: @FieldType(Provider, "fault")) !Rig {
        const provider = try Provider.create(a, bytes, fault);
        errdefer provider.destroy() catch unreachable;
        return .{ .run = try f.Run.create(config), .provider = provider };
    }
    fn sources(self: *Rig, bytes: []const u8) !music.MusicLoadTicketV1 {
        const ticket = try self.run.owner.loadBankWithSourcesV2(bytes, self.provider.provider());
        try t.expectEqual(.queued, (try self.run.owner.loadProgressV1(ticket)).stage);
        try t.expect(try self.run.owner.workerOneV1());
        try t.expectEqual(.control_admission, (try self.run.owner.loadProgressV1(ticket)).stage);
        try t.expectEqual(.pending, try self.run.owner.pollLoad(ticket));
        try t.expectEqual(.queued, (try self.run.owner.loadProgressV1(ticket)).stage);
        try t.expect(try self.run.owner.workerOneV1());
        return ticket;
    }
    fn bootstrap(self: *Rig, ticket: music.MusicLoadTicketV1) !void {
        try t.expectEqual(.control_admission, (try self.run.owner.loadProgressV1(ticket)).stage);
        for (0..6) |_| {
            if ((try self.run.owner.loadProgressV1(ticket)).render_permitted) break;
            try self.run.pump();
        }
        const progress = try self.run.owner.loadProgressV1(ticket);
        try t.expect(progress.render_permitted and progress.stage == .bootstrap);
        try t.expectEqual(.pending, try self.run.owner.pollLoad(ticket));
        try t.expectEqual(@as(u64, 0), self.run.renderer.callObservation().sequence);
        const output = try self.run.render(256); a.free(output);
        try self.run.pump();
        const status = try self.run.owner.pollLoad(ticket);
        try t.expect(status == .ready);
        self.run.bank = status.ready.bank;
        try self.run.owner.acknowledgeLoad(ticket);
    }
    fn load(self: *Rig, bytes: []const u8) !void { try self.bootstrap(try self.sources(bytes)); }
    fn finish(self: *Rig) !void {
        try self.run.owner.shutdown();
        for (0..8) |_| {
            try self.run.pump(); try workers(self.run);
            const output = try self.run.render(256); a.free(output);
        }
        try self.run.pump();
        var destroyed = false;
        for (0..12) |_| {
            _ = self.run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => { _ = try self.run.owner.workerOneV1(); continue; },
                else => return err,
            };
            destroyed = true; break;
        }
        try t.expect(destroyed);
        try t.expect(self.provider.binding == null and self.provider.counts.live == 0);
        try self.provider.destroy();
        a.destroy(self.run.renderer); a.destroy(self.run.control); a.destroy(self.run);
    }
};
fn terminal(run: *f.Run, ticket: music.MusicRequestTicketV1) !@FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal") {
    var found: ?@FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal") = null;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket) and receipt.event == .terminal) {
        try t.expect(found == null); found = receipt.event.terminal;
    };
    return found orelse error.MissingTerminal;
}
fn beginLong(run: *f.Run, id: u64) !music.MusicRequestTicketV1 {
    const ticket = try run.owner.submitV1(run.bank.?, .{ .begin_duck = .{ .id = @enumFromInt(id), .preset = preset } });
    try run.pump(); try run.pump();
    const pcm = try run.render(256); a.free(pcm); try run.pump();
    try t.expect((try terminal(run, ticket)) == .executed);
    return ticket;
}

test "R16 policy merge combined constructor failures conserve owner anchor policy and Service storage" {
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control); defer control.destroy() catch unreachable;
    const renderer = try a.create(audio.RuntimeRenderer); defer a.destroy(renderer);
    renderer.* = audio.RuntimeRenderer.init(control, 48000);
    // These four new-owner boundaries are exact allocations, not a loader sweep:
    // MusicRuntime, borrow anchor, policy Storage and the reserved Service owner.
    for (0..4) |index| {
        var failing = t.FailingAllocator.init(a, .{ .fail_index = index });
        try t.expectError(error.OutOfMemory, music.MusicRuntime.createV1(failing.allocator(), control, renderer, config));
        try t.expect(control.music_runtime == null and renderer.music_trace == null);
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "R16 policy merge real V2 graph resource owner reports actual allocated bytes" {
    var built = try build(true, 64); defer built.deinit();
    var counted = t.FailingAllocator.init(a, .{});
    const provider = try Provider.create(counted.allocator(), built.bytes, .{});
    var alive = true;
    defer if (alive) provider.destroy() catch unreachable;
    try t.expect(provider.loaded.bus_graph != null);
    try t.expectEqual(@as(u64, counted.allocated_bytes - counted.freed_bytes), try provider.retainedBytes());
    const api = provider.provider();
    const token = try api.bind(api.context, .{ .context = 1, .runtime_generation = 27, .authored_generation = 26, .bank_hash = provider.loaded.content_hash });
    var bound = true;
    defer if (bound) api.unbind(api.context, token) catch unreachable;
    const sound = provider.loaded.tables.sounds[provider.sounds[0]];
    const opened = try api.open(api.context, token, .{ .sound_id = sound.key.id, .encoded_hash = sound.audio_hash, .encoded_bytes = sound.blob_length });
    var source_open = true;
    defer if (source_open) api.close(api.context, token, opened.token) catch unreachable;
    var bytes: [64]u8 = undefined; try api.read_at(api.context, token, opened.token, 0, &bytes);
    try t.expectEqualSlices(u8, provider.loaded.tables.blob[@intCast(sound.blob_offset)..][0..bytes.len], &bytes);
    try t.expectError(error.DrainPending, provider.destroy());
    try api.close(api.context, token, opened.token); source_open = false;
    try api.unbind(api.context, token); bound = false;
    try provider.destroy(); alive = false;
    try t.expectEqual(counted.allocated_bytes, counted.freed_bytes);
}

test "R16 policy merge default profile rejects before real V2 binding" {
    var built = try build(true, 64); defer built.deinit();
    const provider = try Provider.create(a, built.bytes, .{}); defer provider.destroy() catch unreachable;
    const run = try f.Run.create(.{ .control_driver = .integrated, .streaming_reservation = .release_profile });
    const ticket = try run.owner.loadBankWithSourcesV2(built.bytes, provider.provider());
    try t.expect(try run.owner.workerOneV1());
    const status = try run.owner.pollLoad(ticket);
    try t.expect(status == .failed and status.failed == .unsupported_capability);
    try t.expectEqual(@as(usize, 0), provider.counts.bind_attempts);
    try t.expect(!music.capabilities.full_runtime);
    try run.owner.acknowledgeLoad(ticket); try run.finish();
}

test "R16 policy merge failed real source attempt retries with runtime27 and authored policy26" {
    var built = try build(true, 480000); defer built.deinit();
    var rig = try Rig.create(built.bytes, .{ .fail_open_call = 1 });
    const failed = try rig.sources(built.bytes);
    try t.expectEqual(.pending, try rig.run.owner.pollLoad(failed));
    try t.expectEqual(.retiring, (try rig.run.owner.loadProgressV1(failed)).stage);
    try workers(rig.run);
    const failed_status = try rig.run.owner.pollLoad(failed);
    try t.expect(failed_status == .failed and failed_status.failed == .source_unavailable);
    try t.expectEqual(@as(u32, 0), (try shared.view(rig.run.owner)).generation_leases);
    try rig.run.owner.acknowledgeLoad(failed);
    const hash = rig.provider.loaded.content_hash;
    try rig.load(built.bytes);
    try t.expectEqual(@as(u64, 27), rig.run.bank.?.asset_generation);
    try t.expectEqual(@as(u64, 26), rig.run.owner.generation.?.policies.?.generation);
    try t.expectEqual(@as(u64, 26), rig.run.owner.generation.?.loaded.metadata.generation);
    try t.expectEqual(hash, rig.run.owner.generation.?.loaded.content_hash);
    try t.expectEqual(@as(u64, 27), rig.provider.binding.?.token.runtime_generation);
    const graph = rig.run.owner.policy_storage.?.graph.?;
    try t.expectEqual(@as(u64, 27), graph.generation);
    try t.expectEqual(@as(u64, 26), graph.authored_generation);
    const before = try beginLong(rig.run, 701);
    const lifetime = try rig.run.owner.duckLifetimeV1(before);
    try t.expectEqual(@as(u64, 27), lifetime.begin_phase.?.token.asset_generation.value());
    const end = try rig.run.owner.submitV1(rig.run.bank.?, .{ .end_duck = @enumFromInt(701) });
    try rig.run.pump(); try rig.run.pump();
    const output = try rig.run.render(512); a.free(output);
    for (0..3) |_| try rig.run.pump();
    try t.expect((try terminal(rig.run, end)) == .executed);
    const done = try rig.run.owner.duckLifetimeV1(before);
    try t.expect(done.physical_drained and done.terminal.?.reason == .ended);
    try t.expectEqualDeep(lifetime.begin_phase, done.begin_phase);
    try rig.finish();
}

test "R16 policy merge graph waiting reserves resident initial identity exactly once" {
    var built = try build(false, 64); defer built.deinit();
    const run = try f.Run.create(config);
    const ticket = try run.owner.loadBank(built.bytes);
    try t.expect(try run.owner.workerOneV1());
    for (0..4) |_| try t.expectEqual(.pending, try run.owner.pollLoad(ticket));
    try t.expectEqual(@as(u64, 26), (try registry.view(run.owner)).high_water);
    for (0..4) |_| try run.pump();
    try t.expect((try run.owner.loadProgressV1(ticket)).render_permitted);
    const pcm = try run.render(256); a.free(pcm); try run.pump();
    const ready = try run.owner.pollLoad(ticket); try t.expect(ready == .ready);
    try t.expectEqual(@as(u64, 26), ready.ready.bank.asset_generation);
    try t.expectEqual(@as(u64, 26), (try registry.view(run.owner)).high_water);
    run.bank = ready.ready.bank; try run.owner.acknowledgeLoad(ticket);
    const usage = try run.owner.memoryUsageV1();
    try t.expectEqual(@as(u64, try run.owner.generation.?.loaded.bus_graph.?.backingAllocationBytes()), usage.loaded_graph_storage_bytes);
    try run.finish();
}

test "R16 policy merge same validated graph content is a no-op before another binding or ID" {
    var built = try build(true, 64); defer built.deinit();
    var rig = try Rig.create(built.bytes, .{}); try rig.load(built.bytes);
    const before = try registry.view(rig.run.owner);
    const ticket = try stage.beginWithSourcesV2(rig.run.owner, rig.run.bank.?, built.bytes, rig.provider.provider());
    try t.expect(try rig.run.owner.workerOneV1());
    try t.expectEqual(.unchanged, try stage.poll(rig.run.owner, ticket));
    try t.expectEqual(@as(usize, 1), rig.provider.counts.binds);
    try t.expectEqual(before.high_water, (try registry.view(rig.run.owner)).high_water);
    try stage.acknowledge(rig.run.owner, ticket); try rig.finish();
}

fn providerCleanupProbe(bytes: []const u8, allocator: std.mem.Allocator, failure_point: u8) !void {
    const provider = try Provider.create(allocator, bytes, .{});
    defer provider.destroy() catch unreachable;
    if (failure_point == 0) return error.ExpectedFixtureFailure;
    const api = provider.provider();
    const token = try api.bind(api.context, .{ .context = 1, .runtime_generation = 27, .authored_generation = 26, .bank_hash = provider.loaded.content_hash });
    defer api.unbind(api.context, token) catch unreachable;
    if (failure_point == 1) return error.ExpectedFixtureFailure;
    const sound = provider.loaded.tables.sounds[provider.sounds[0]];
    const opened = try api.open(api.context, token, .{ .sound_id = sound.key.id, .encoded_hash = sound.audio_hash, .encoded_bytes = sound.blob_length });
    defer api.close(api.context, token, opened.token) catch unreachable;
    return error.ExpectedFixtureFailure;
}
test "R16 policy graph provider fixture failure paths close actual source binding and owned allocations" {
    var built = try build(true, 64); defer built.deinit();
    for (0..3) |point| {
        var counted = t.FailingAllocator.init(a, .{});
        try t.expectError(error.ExpectedFixtureFailure, providerCleanupProbe(built.bytes, counted.allocator(), @intCast(point)));
        try t.expectEqual(counted.allocated_bytes, counted.freed_bytes);
    }
}

test "R16 exact graph bytes include every actual odd mono delay and compressor buffer without budget padding" {
    const bg = bank.bus_graph_adapter.bg;
    var counted = t.FailingAllocator.init(a, .{});
    {
        const graph = try bg.Graph.init(counted.allocator(), .{ .buses = &.{
            .{ .id = 1, .layout = rt.channel_layout.mono, .effects = &.{.{ .id = 11, .kind = .{ .delay_frames = 1 } }} },
            .{ .id = 2, .layout = rt.channel_layout.mono },
            .{ .id = 3, .layout = rt.channel_layout.mono, .effects = &.{.{ .id = 33, .kind = .{ .compressor = .{ .detector_bus = 2, .preset = .{ .rms_window_frames = 3, .peak_window_frames = 5, .lookahead_frames = 3 } } } }} },
        }, .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 3 }, .{ .id = 2, .source = 2, .destination = 3 } }, .output_bus = 3 }, .{});
        defer graph.deinit(counted.allocator());
        const actual = try graph.allocationBytes();
        try t.expectEqual(counted.allocated_bytes - counted.freed_bytes, actual);
        try t.expect(graph.snapshot().state_bytes > actual);
    }
    try t.expectEqual(counted.allocated_bytes, counted.freed_bytes);
}

test "R16 resident policy Generation retained bytes equal its actual allocator ownership" {
    var built = try build(false, 64); defer built.deinit();
    var counted = t.FailingAllocator.init(a, .{});
    const OwnedGeneration = std.meta.Child(std.meta.Child(@FieldType(music.MusicRuntime, "generation")));
    {
        const generation = try OwnedGeneration.prepareProfile(counted.allocator(), built.bytes, null, .duck_v1);
        defer generation.destroy();
        try t.expect(generation.loaded.bus_graph != null and generation.policies != null);
        try t.expectEqual(@as(u64, counted.allocated_bytes - counted.freed_bytes), try generation.retainedBytes());
    }
    try t.expectEqual(counted.allocated_bytes, counted.freed_bytes);
}
