//! Real source-compiler/Opus/provider and public runtime consumers. The candidate
//! entry is access-only; production owns all identity, custody and abort work.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const bank = @import("sme-bank");
const music = f.music;
const a = std.testing.allocator;
const stage = music.MusicRuntime.ReloadTesting;
const registry = music.MusicRuntime.RegistryTesting;
const shared = music.MusicRuntime.SharedServiceTesting;
const borrowed = music.MusicRuntime.BorrowedSoundTesting;
const Lease = @typeInfo(@typeInfo(@TypeOf(music.MusicRuntime.acquireSoundV1)).@"fn".return_type.?).error_union.payload;
fn releaseElsewhere(lease: Lease) void { lease.release(); }
const source_count = 4;
fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    if (std.mem.indexOf(u8, text.*, old) == null) return error.InvalidFixture;
    const changed = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = changed;
}
fn compiled(generation: u64) ![]u8 {
    var text = try a.dupe(u8, f.source.source);
    defer a.free(text);
    try replace(&text, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
    try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
    try replace(&text, "storage=\"streaming\"\nlayers={first=4,count=1}", "storage=\"resident\"\nlayers={first=4,count=1}");
    const authored = try std.fmt.allocPrint(a, "generation={d}", .{generation});
    defer a.free(authored);
    try replace(&text, "generation=26", authored);
    return f.source.buildSource(a, text);
}
const Provider = struct {
    run: *f.Run,
    loaded: bank.MusicBank,
    expected_authored_generation: u64,
    opened: [source_count]bool = @splat(false),
    opens: usize = 0,
    open_attempts: usize = 0,
    fail_open_at: ?usize = null,
    reads: usize = 0,
    closes: usize = 0,
    close_attempts: usize = 0,
    fail_close_once: bool = false,
    fn init(run: *f.Run, bytes: []const u8) !Provider {
        const loaded = try bank.MusicBank.load(a, bytes);
        return .{ .run = run, .loaded = loaded, .expected_authored_generation = loaded.metadata.generation };
    }
    fn deinit(self: *Provider) void {
        for (self.opened) |opened| std.debug.assert(!opened);
        self.loaded.deinit();
    }
    fn source(self: *Provider) music.MusicSourceProviderV1 {
        return .{ .context = self, .open = open, .read_at = read, .close = close };
    }
    fn worker(self: *Provider) music.MusicSourceProviderV1.Error!void {
        if (!self.run.owner.worker_guard.load(.acquire) or self.run.owner.control_guard.load(.acquire)) return error.InvalidSource;
    }
    fn open(raw: *anyopaque, request: music.MusicSourceProviderV1.Request) music.MusicSourceProviderV1.Error!music.MusicSourceProviderV1.Opened {
        const self: *Provider = @ptrCast(@alignCast(raw));
        try self.worker();
        self.open_attempts += 1;
        if (self.fail_open_at == self.open_attempts) return error.SourceUnavailable;
        if (request.asset_generation != self.expected_authored_generation or !std.mem.eql(u8, &request.bank_hash, &self.loaded.content_hash)) return error.InvalidSource;
        for (self.loaded.tables.sounds[0..source_count], 0..) |sound, i| if (sound.key.id == request.sound_id) {
            if (self.opened[i] or sound.storage != .streaming or sound.blob_length != request.encoded_bytes or !std.mem.eql(u8, &sound.audio_hash, &request.encoded_hash)) return error.InvalidSource;
            self.opened[i] = true;
            self.opens += 1;
            return .{ .token = i + 1, .encoded_bytes = sound.blob_length };
        };
        return error.SourceUnavailable;
    }
    fn read(raw: *anyopaque, token: u64, offset: u64, destination: []u8) music.MusicSourceProviderV1.Error!void {
        const self: *Provider = @ptrCast(@alignCast(raw));
        try self.worker();
        if (token == 0 or token > source_count or !self.opened[@intCast(token - 1)]) return error.InvalidSource;
        const sound = self.loaded.tables.sounds[@intCast(token - 1)];
        if (offset > sound.blob_length or destination.len > sound.blob_length - offset) return error.SourceReadFailed;
        const start = std.math.add(u64, sound.blob_offset, offset) catch return error.SourceReadFailed;
        @memcpy(destination, self.loaded.tables.blob[@intCast(start)..][0..destination.len]);
        self.reads += 1;
    }
    fn close(raw: *anyopaque, token: u64) music.MusicSourceProviderV1.Error!void {
        const self: *Provider = @ptrCast(@alignCast(raw));
        try self.worker();
        self.close_attempts += 1;
        if (self.fail_close_once) {
            self.fail_close_once = false;
            return error.SourceCloseFailed;
        }
        if (token == 0 or token > source_count or !self.opened[@intCast(token - 1)]) return error.InvalidSource;
        self.opened[@intCast(token - 1)] = false;
        self.closes += 1;
    }
};
const Rig = struct {
    run: *f.Run,
    bytes: []u8,
    provider: Provider,
    fn create() !*Rig { return createConfigured(false); }
    fn createConfigured(reserved: bool) !*Rig {
        const bytes = try compiled(26);
        errdefer a.free(bytes);
        const run = try f.Run.create(.{ .control_driver = .integrated, .streaming_reservation = if (reserved) .release_profile else .initial_bank_only });
        errdefer run.finish() catch unreachable;
        const self = try a.create(Rig);
        errdefer a.destroy(self);
        self.* = .{ .run = run, .bytes = bytes, .provider = try Provider.init(run, bytes) };
        const ticket = try run.owner.loadBankWithSources(bytes, self.provider.source());
        try std.testing.expect(try run.owner.workerOneV1());
        var ready = try run.owner.pollLoad(ticket);
        if (reserved) {
            try std.testing.expectEqual(.pending, ready);
            try std.testing.expectEqual(@as(usize, 0), self.provider.open_attempts);
            try std.testing.expectEqual(@as(u32, 1), (try shared.view(run.owner)).generation_leases);
            try std.testing.expect(try run.owner.workerOneV1());
            ready = try run.owner.pollLoad(ticket);
        }
        try std.testing.expect(ready == .ready);
        run.bank = ready.ready.bank;
        try run.owner.acknowledgeLoad(ticket);
        return self;
    }
    fn workers(self: *Rig) !void {
        for (0..f.audio.runtime.streaming.release_profile.job_capacity + source_count + 2) |_| {
            if (!try self.run.owner.workerOneV1()) return;
        }
        return error.WorkerDidNotDrain;
    }
    fn start(self: *Rig) !void {
        _ = try self.run.owner.start(self.run.bank.?, f.source.state_calm);
        try self.run.pump();
        try self.workers();
        try self.run.pump();
        const pcm = try self.run.render(512);
        a.free(pcm);
        try self.run.pump();
        try std.testing.expectEqual(.playing, (try self.run.owner.snapshotV1()).state);
    }
    fn finish(self: *Rig) !void {
        try self.run.owner.shutdown();
        // Run the real shutdown/visibility frontiers before Control teardown.
        for (0..4) |_| {
            try self.run.pump();
            try self.workers();
            const pcm = try self.run.render(256);
            a.free(pcm);
        }
        try self.run.pump();
        var destroyed = false;
        for (0..source_count + 4) |_| {
            _ = self.run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => {
                    _ = try self.run.owner.workerOneV1();
                    continue;
                },
                else => return err,
            };
            destroyed = true;
            break;
        }
        try std.testing.expect(destroyed);
        self.provider.deinit();
        a.destroy(self.run.renderer);
        a.destroy(self.run.control);
        a.destroy(self.run);
        a.free(self.bytes);
        a.destroy(self);
    }
};
fn abortCandidate(rig: *Rig, ticket: anytype) !void { return abortCandidateRun(rig.run, ticket); }
fn abortCandidateRun(run: *f.Run, ticket: anytype) !void {
    var result = try stage.abort(run.owner, ticket);
    for (0..source_count + 4) |_| {
        if (result.terminal()) return;
        _ = try run.owner.workerOneV1();
        result = try stage.poll(run.owner, ticket);
    }
    return error.CandidateDidNotDrain;
}

test "R16-shared validated same content opens no provider and consumes no generation" {
    const rig = try Rig.create();
    defer rig.finish() catch unreachable;
    const before = try registry.view(rig.run.owner);
    const memory = try rig.run.owner.memoryUsageV1();
    const opens = rig.provider.opens;
    const ticket = try stage.beginWithSources(rig.run.owner, rig.run.bank.?, rig.bytes, rig.provider.source());
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.unchanged, try stage.poll(rig.run.owner, ticket));
    try std.testing.expectEqual(opens, rig.provider.opens);
    try std.testing.expectEqual(before, try registry.view(rig.run.owner));
    try std.testing.expectEqual(memory, try rig.run.owner.memoryUsageV1());
    try std.testing.expectEqual(@as(u32, 1), (try shared.view(rig.run.owner)).generation_leases);
}

test "R16-shared fresh identity precedes provider open and abort waits for exact close acknowledgement" {
    const rig = try Rig.create();
    defer rig.finish() catch unreachable;
    const bytes = try compiled(5);
    defer a.free(bytes);
    var provider = try Provider.init(rig.run, bytes);
    defer provider.deinit();
    const before = rig.run.bank.?;
    const service = rig.run.owner.owned_streaming.?;
    const ticket = try stage.beginWithSources(rig.run.owner, before, bytes, provider.source());
    defer abortCandidate(rig, ticket) catch unreachable;
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try stage.poll(rig.run.owner, ticket));
    const bound = try shared.view(rig.run.owner);
    try std.testing.expectEqual(@as(u64, 27), bound.candidate_generation.?);
    try std.testing.expectEqual(@as(u64, 5), bound.candidate_authored_generation.?);
    try std.testing.expectEqual(@as(u32, 2), bound.generation_leases);
    try std.testing.expectEqual(@as(usize, 0), provider.opens);
    try std.testing.expect((try rig.run.owner.memoryUsageV1()).worker_allocations_unobserved);
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expect((try stage.poll(rig.run.owner, ticket)) == .assets_prepared);
    try std.testing.expectEqual(@as(usize, source_count), provider.opens);
    try std.testing.expect(provider.reads > 0);
    try std.testing.expectEqual(before, (try rig.run.owner.snapshotV1()).bank.?);
    try std.testing.expect(rig.run.owner.owned_streaming.? == service);
    provider.fail_close_once = true;
    try std.testing.expectEqual(.pending, try stage.abort(rig.run.owner, ticket));
    try std.testing.expectError(error.SourceCloseFailed, rig.run.owner.workerOneV1());
    try std.testing.expectEqual(@as(u32, 2), (try shared.view(rig.run.owner)).generation_leases);
    try std.testing.expectEqual(@as(usize, 0), provider.closes);
    try std.testing.expectEqual(@as(u32, 1), (try stage.diagnostics(rig.run.owner)).source_preparation_leases);
    try abortCandidate(rig, ticket);
    try std.testing.expectEqual(@as(usize, source_count), provider.closes);
    try std.testing.expectEqual(@as(u32, 1), (try shared.view(rig.run.owner)).generation_leases);
    try std.testing.expectEqual(@as(u64, 27), (try registry.view(rig.run.owner)).high_water);
    try std.testing.expectEqual(@as(u32, 0), (try stage.diagnostics(rig.run.owner)).source_preparation_leases);
}

test "R16-shared queued source abort opens nothing and a later candidate never reuses its runtime ID" {
    const rig = try Rig.create();
    defer rig.finish() catch unreachable;
    const bytes = try compiled(5);
    defer a.free(bytes);
    var provider = try Provider.init(rig.run, bytes);
    defer provider.deinit();
    const first = try stage.beginWithSources(rig.run.owner, rig.run.bank.?, bytes, provider.source());
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try stage.poll(rig.run.owner, first));
    try abortCandidate(rig, first);
    try std.testing.expectEqual(@as(usize, 0), provider.opens);
    try std.testing.expectEqual(@as(usize, 0), provider.close_attempts);
    try stage.acknowledge(rig.run.owner, first);
    const second = try stage.beginWithSources(rig.run.owner, rig.run.bank.?, bytes, provider.source());
    defer abortCandidate(rig, second) catch unreachable;
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try stage.poll(rig.run.owner, second));
    try std.testing.expectEqual(@as(u64, 28), (try shared.view(rig.run.owner)).candidate_generation.?);
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expect((try stage.poll(rig.run.owner, second)) == .assets_prepared);
    try abortCandidate(rig, second);
    try std.testing.expectEqual(@as(usize, source_count), provider.closes);
}

test "R16-shared candidate provider close failure does not stall active Service jobs or alter PCM" {
    const actual = try Rig.create();
    defer actual.finish() catch unreachable;
    const reference = try Rig.create();
    defer reference.finish() catch unreachable;
    try actual.start();
    try reference.start();
    const bytes = try compiled(5);
    defer a.free(bytes);
    var provider = try Provider.init(actual.run, bytes);
    defer provider.deinit();
    const ticket = try stage.beginWithSources(actual.run.owner, actual.run.bank.?, bytes, provider.source());
    defer abortCandidate(actual, ticket) catch unreachable;
    try std.testing.expect(try actual.run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try stage.poll(actual.run.owner, ticket));
    try std.testing.expect(try actual.run.owner.workerOneV1());
    try std.testing.expect((try stage.poll(actual.run.owner, ticket)) == .assets_prepared);
    provider.fail_close_once = true;
    try std.testing.expectEqual(.pending, try stage.abort(actual.run.owner, ticket));
    try std.testing.expectError(error.SourceCloseFailed, actual.run.owner.workerOneV1());
    var peak: f32 = 0;
    for (0..6) |_| {
        try actual.run.pump(); try reference.run.pump();
        try actual.workers(); try reference.workers();
        try actual.run.pump(); try reference.run.pump();
        const got = try actual.run.render(256); defer a.free(got);
        const want = try reference.run.render(256); defer a.free(want);
        try std.testing.expectEqualSlices(f32, want, got);
        peak = @max(peak, f.peak(got));
    }
    try std.testing.expect(peak > 0.001);
    try actual.run.pump();
    try std.testing.expect((try stage.poll(actual.run.owner, ticket)).terminal());
    try std.testing.expectEqual(@as(usize, source_count), provider.closes);
    try std.testing.expectEqual(@as(u32, 1), (try shared.view(actual.run.owner)).generation_leases);
}

test "R16-shared exhausted runtime identity rejects fresh content but same-content remains a no-op" {
    const rig = try Rig.create();
    defer rig.finish() catch unreachable;
    // Boundary injection affects the real monotonic counter, never a fabricated
    // generation, provider result, window, PCM buffer or activation receipt.
    rig.run.owner.generations.high_water = std.math.maxInt(u64);
    const unchanged = try stage.beginWithSources(rig.run.owner, rig.run.bank.?, rig.bytes, rig.provider.source());
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.unchanged, try stage.poll(rig.run.owner, unchanged));
    try stage.acknowledge(rig.run.owner, unchanged);
    const bytes = try compiled(5); defer a.free(bytes);
    var provider = try Provider.init(rig.run, bytes); defer provider.deinit();
    const before = try rig.run.owner.memoryUsageV1();
    const fresh = try stage.beginWithSources(rig.run.owner, rig.run.bank.?, bytes, provider.source());
    try std.testing.expect(try rig.run.owner.workerOneV1());
    const failed = try stage.poll(rig.run.owner, fresh);
    try std.testing.expectEqual(.resource_limit, failed.failed);
    try std.testing.expectEqual(std.math.maxInt(u64), (try registry.view(rig.run.owner)).high_water);
    try std.testing.expectEqual(@as(usize, 0), provider.opens);
    try std.testing.expectEqual(@as(usize, 1), (try registry.view(rig.run.owner)).count);
    try std.testing.expectEqual(before, try rig.run.owner.memoryUsageV1());
}

test "R16-shared missing startup Service rejects before provider open without active mutation" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try compiled(5); defer a.free(bytes);
    var provider = try Provider.init(run, bytes); defer provider.deinit();
    const before = try run.owner.memoryUsageV1();
    const reference = run.bank.?;
    const ticket = try stage.beginWithSources(run.owner, reference, bytes, provider.source());
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(.unsupported_capability, (try stage.poll(run.owner, ticket)).failed);
    try std.testing.expectEqual(@as(usize, 0), provider.open_attempts);
    try std.testing.expectEqual(@as(u64, 27), (try registry.view(run.owner)).high_water);
    try std.testing.expectEqual(reference, (try run.owner.snapshotV1()).bank.?);
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
    try std.testing.expect(run.owner.owned_streaming == null);
}

test "R16-shared partial provider preparation failure closes only actual tokens before terminal failure" {
    const rig = try Rig.create(); defer rig.finish() catch unreachable;
    const bytes = try compiled(5); defer a.free(bytes);
    var provider = try Provider.init(rig.run, bytes); defer provider.deinit();
    provider.fail_open_at = 2;
    const ticket = try stage.beginWithSources(rig.run.owner, rig.run.bank.?, bytes, provider.source());
    defer abortCandidate(rig, ticket) catch unreachable;
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try stage.poll(rig.run.owner, ticket));
    try std.testing.expect(try rig.run.owner.workerOneV1());
    var result = try stage.poll(rig.run.owner, ticket);
    try std.testing.expectEqual(.pending, result);
    try std.testing.expectEqual(@as(usize, 1), provider.opens);
    try std.testing.expectEqual(@as(u32, 2), (try shared.view(rig.run.owner)).generation_leases);
    for (0..source_count + 2) |_| {
        if (result.terminal()) break;
        _ = try rig.run.owner.workerOneV1();
        result = try stage.poll(rig.run.owner, ticket);
    }
    try std.testing.expectEqual(.source_unavailable, result.failed);
    try std.testing.expectEqual(@as(usize, 1), provider.closes);
    try std.testing.expectEqual(@as(usize, 1), provider.close_attempts);
    try std.testing.expectEqual(@as(u32, 1), (try shared.view(rig.run.owner)).generation_leases);
    try std.testing.expectEqual(@as(u32, 0), (try stage.diagnostics(rig.run.owner)).source_preparation_leases);
}

test "R16-shared shutdown cancels queued sources before open and returns actual custody on Worker ack" {
    const rig = try Rig.create(); defer rig.finish() catch unreachable;
    const bytes = try compiled(5); defer a.free(bytes);
    var provider = try Provider.init(rig.run, bytes); defer provider.deinit();
    const ticket = try stage.beginWithSources(rig.run.owner, rig.run.bank.?, bytes, provider.source());
    defer abortCandidate(rig, ticket) catch unreachable;
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try stage.poll(rig.run.owner, ticket));
    try rig.run.owner.shutdown();
    try std.testing.expectEqual(@as(u32, 2), (try shared.view(rig.run.owner)).generation_leases);
    try std.testing.expectEqual(@as(usize, 0), provider.open_attempts);
    try std.testing.expect(try rig.run.owner.workerOneV1());
    const terminal = try stage.poll(rig.run.owner, ticket);
    try std.testing.expectEqual(.shutdown, terminal.aborted);
    try std.testing.expectEqual(@as(u32, 1), (try shared.view(rig.run.owner)).generation_leases);
    try std.testing.expectEqual(@as(usize, 0), provider.close_attempts);
}

test "R16-shared explicit startup reservation permits first streaming preparation after resident Render" {
    const run = try f.Run.create(.{ .control_driver = .integrated, .streaming_reservation = .release_profile });
    defer run.finish() catch unreachable;
    const reserved = try run.owner.memoryUsageV1();
    try std.testing.expect(reserved.stream_service_bytes > 0);
    try std.testing.expectEqual(@as(u32, 0), (try shared.view(run.owner)).generation_leases);
    const service = run.owner.owned_streaming.?;
    try run.load();
    _ = try run.start();
    const before = try run.owner.memoryUsageV1();
    const bytes = try compiled(5); defer a.free(bytes);
    var provider = try Provider.init(run, bytes); defer provider.deinit();
    const ticket = try stage.beginWithSources(run.owner, run.bank.?, bytes, provider.source());
    defer abortCandidateRun(run, ticket) catch unreachable;
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try stage.poll(run.owner, ticket));
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expect((try stage.poll(run.owner, ticket)) == .assets_prepared);
    try std.testing.expect(run.owner.owned_streaming.? == service and run.control.streaming_service.? == service);
    try std.testing.expectEqual(@as(u32, 1), (try shared.view(run.owner)).generation_leases);
    try std.testing.expectEqual(@as(usize, source_count), provider.opens);
    try abortCandidateRun(run, ticket);
    try std.testing.expectEqual(@as(u32, 0), (try shared.view(run.owner)).generation_leases);
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
    try std.testing.expectEqual(@as(u64, 26), run.owner.bankGeneration().value());
}

test "R16-shared reserved initial streaming load hands source custody through Control exactly once" {
    const rig = try Rig.createConfigured(true);
    defer rig.finish() catch unreachable;
    try std.testing.expectEqual(@as(usize, source_count), rig.provider.opens);
    const view = try shared.view(rig.run.owner);
    const usage = try rig.run.owner.memoryUsageV1();
    try std.testing.expectEqual(@as(u32, 1), view.generation_leases);
    try std.testing.expectEqual(view.service_bytes, usage.stream_service_bytes + usage.stream_native_bytes);
    try std.testing.expect(usage.source_storage_bytes > 0);
    try std.testing.expect(!usage.worker_allocations_unobserved);
    try rig.start();
    try std.testing.expectEqual(@as(u64, 26), rig.run.owner.bankGeneration().value());
}

test "R16-shared startup Service allocation failures roll back all owner pool bytes and attachment" {
    // MusicRuntime + anchor + Service and its eight fixed buffers are the eleven
    // actual allocations before the constructor's final fallible attachment.
    for (0..11) |failure_index| {
        const control = try f.audio.ControlRuntime.create(a);
        defer a.destroy(control);
        const renderer = try a.create(f.audio.RuntimeRenderer);
        defer a.destroy(renderer);
        renderer.* = f.audio.RuntimeRenderer.init(control, 48000);
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = failure_index });
        try std.testing.expectError(error.OutOfMemory, music.MusicRuntime.createV1(failing.allocator(), control, renderer, .{ .control_driver = .integrated, .streaming_reservation = .release_profile }));
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expect(control.music_runtime == null and control.streaming_service == null and renderer.music_trace == null);
        try control.destroy();
    }
}

test "R16-shared initial provider rollback returns reserved Service credit only after Control acquires ack" {
    const run = try f.Run.create(.{ .control_driver = .integrated, .streaming_reservation = .release_profile });
    defer run.finish() catch unreachable;
    const before = try run.owner.memoryUsageV1();
    const bytes = try compiled(26); defer a.free(bytes);
    var provider = try Provider.init(run, bytes); defer provider.deinit();
    provider.fail_open_at = 2;
    const ticket = try run.owner.loadBankWithSources(bytes, provider.source());
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try run.owner.pollLoad(ticket));
    try std.testing.expectEqual(@as(usize, 0), provider.open_attempts);
    try std.testing.expectEqual(@as(u32, 1), (try shared.view(run.owner)).generation_leases);
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try run.owner.pollLoad(ticket));
    for (0..source_count + 2) |_| {
        if (!try run.owner.workerOneV1()) break;
    }
    try std.testing.expectEqual(@as(usize, 1), provider.closes);
    // Worker has acknowledged every real token but cannot return Control custody.
    try std.testing.expectEqual(@as(u32, 1), (try shared.view(run.owner)).generation_leases);
    try std.testing.expectEqual(.source_unavailable, (try run.owner.pollLoad(ticket)).failed);
    try std.testing.expectEqual(@as(u32, 0), (try shared.view(run.owner)).generation_leases);
    try std.testing.expectEqual(@as(usize, 0), (try registry.view(run.owner)).count);
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
    try run.owner.acknowledgeLoad(ticket);
}

test "R16-shared startup attachment failure frees only the newly allocated Service owner" {
    const control = try f.audio.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(f.audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = f.audio.RuntimeRenderer.init(control, 48000);
    const existing = try f.audio.runtime.streaming.Service.create(a, f.audio.runtime.streaming.release_profile);
    defer existing.destroy() catch unreachable;
    try control.attachStreaming(existing, null);
    var failing = std.testing.FailingAllocator.init(a, .{});
    try std.testing.expectError(error.InvalidState, music.MusicRuntime.createV1(failing.allocator(), control, renderer, .{ .control_driver = .integrated, .streaming_reservation = .release_profile }));
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try std.testing.expect(control.streaming_service.? == existing);
    try std.testing.expect(control.music_runtime == null and renderer.music_trace == null);
    try control.destroy();
}

test "R16-shared genuine initial retry keeps resource identity and V1 event borrows use fresh runtime identity" {
    const bytes = try compiled(26);
    const run = try f.Run.create(.{ .control_driver = .integrated, .streaming_reservation = .release_profile });
    const rig = try a.create(Rig);
    rig.* = .{ .run = run, .bytes = bytes, .provider = try Provider.init(run, bytes) };
    defer rig.finish() catch unreachable;
    const hash = rig.provider.loaded.content_hash;
    rig.provider.fail_open_at = 2;
    const failed = try run.owner.loadBankWithSources(bytes, rig.provider.source());
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try run.owner.pollLoad(failed));
    const reserved = run.owner.generations.initial_reservation.?;
    try std.testing.expectEqual(@as(u64, 26), reserved.generation.value());
    try std.testing.expectEqual(@as(usize, 0), (try registry.view(run.owner)).count);
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try run.owner.pollLoad(failed));
    try rig.workers();
    try std.testing.expect(run.owner.generations.initial_reservation != null);
    try std.testing.expectEqual(@as(u32, 1), (try shared.view(run.owner)).generation_leases);
    try std.testing.expectEqual(.source_unavailable, (try run.owner.pollLoad(failed)).failed);
    try std.testing.expect(run.owner.generations.initial_reservation == null);
    try std.testing.expectEqual(@as(u64, 26), (try registry.view(run.owner)).high_water);
    try std.testing.expectEqual(@as(u32, 0), (try shared.view(run.owner)).generation_leases);
    try run.owner.acknowledgeLoad(failed);

    rig.provider.fail_open_at = null;
    const retry = try run.owner.loadBankWithSources(bytes, rig.provider.source());
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try run.owner.pollLoad(retry));
    try std.testing.expectError(error.InvalidState, run.owner.generations.cancelInitialIdentity(reserved));
    try std.testing.expectEqual(@as(u64, 27), run.owner.generations.initial_reservation.?.generation.value());
    try std.testing.expect(try run.owner.workerOneV1());
    const ready = try run.owner.pollLoad(retry);
    try std.testing.expect(ready == .ready);
    run.bank = ready.ready.bank;
    try run.owner.acknowledgeLoad(retry);
    try std.testing.expectEqual(@as(u64, 27), run.bank.?.asset_generation);
    try std.testing.expectEqual(@as(u64, 27), run.owner.bankGeneration().value());
    try std.testing.expectEqual(@as(u64, 26), rig.provider.loaded.metadata.generation);
    try std.testing.expectEqual(hash, run.owner.bankHash());
    try std.testing.expectEqual(@as(usize, source_count + 1), rig.provider.opens);
    try std.testing.expectEqual(@as(usize, 1), rig.provider.closes);
    try std.testing.expectEqual(@as(u32, 1), (try shared.view(run.owner)).generation_leases);

    // Both borrow entries authenticate runtime 27, never authored metadata 26.
    const active = (try registry.view(run.owner)).active.?;
    var stale = run.bank.?;
    stale.asset_generation = 26;
    try std.testing.expectError(error.StaleAssetGeneration, run.owner.acquireSoundV1(stale, f.source.sound_sfx));
    try std.testing.expectError(error.StaleAssetGeneration, run.owner.acquireSound(@enumFromInt(26), f.source.sound_sfx));
    const lease = try run.owner.acquireSoundV1(run.bank.?, f.source.sound_sfx);
    try std.testing.expectEqual(@as(u64, 1), (try registry.entry(run.owner, active)).borrowed_resident_pcm);
    const thread = try std.Thread.spawn(.{}, releaseElsewhere, .{lease});
    thread.join();
    try std.testing.expectEqual(@as(u64, 1), (try registry.entry(run.owner, active)).borrowed_resident_pcm);
    try borrowed.collect(run.owner);
    try std.testing.expectEqual(@as(u64, 0), (try registry.entry(run.owner, active)).borrowed_resident_pcm);

    // Real event submission uses that same BankRef bridge; exact audible PCM
    // must remain equal to the same original resource in an authored-26 bank.
    const reference = try f.Run.create(.{ .control_driver = .integrated });
    defer reference.finish() catch unreachable;
    try reference.load();
    const held = try reference.owner.acquireSound(reference.owner.bankGeneration(), f.source.sound_sfx);
    defer held.release();
    const reference_instance = try reference.control.submitNewPlay(held.owner, .{ .loop = true, .bus = .sfx });
    const choices = [_]f.audio.events.runtime_adapter.Choice{.{ .sound_id = f.source.sound_sfx }};
    const events = [_]f.audio.events.runtime_adapter.Event{.{ .id = 73, .choices = &choices, .loop = true }};
    const adapter = try f.audio.events.RuntimeAdapterV1.create(a, run.owner, run.bank.?, &events, .{});
    const instance = try adapter.postEvent(73);
    try std.testing.expectEqual(@as(u64, 1), (try registry.entry(run.owner, active)).borrowed_resident_pcm);
    try run.pump();
    try reference.pump();
    try std.testing.expectEqual(@as(u64, 0), (try registry.entry(run.owner, active)).borrowed_resident_pcm);
    const pcm = try run.render(768); defer a.free(pcm);
    const expected = try reference.render(768); defer a.free(expected);
    try std.testing.expectEqualSlices(f32, expected, pcm);
    try std.testing.expect(f.peak(pcm) > 0.001);
    try run.pump();
    try adapter.stop(instance, 0);
    try reference.control.submitStop(.{ .instance = reference_instance, .fade_frames = 0 });
    try run.pump();
    try reference.pump();
    const tail = try run.render(256); defer a.free(tail);
    const reference_tail = try reference.render(256); defer a.free(reference_tail);
    try run.pump();
    try reference.pump();
    try std.testing.expect((try adapter.pollCompletion()).?.instance.eql(instance));
    try std.testing.expectEqual(@as(usize, 0), adapter.active);
    try adapter.destroy();
    try rig.start();
}

test "R16-shared exhausted initial identity reserves no provider custody and cannot wrap" {
    const run = try f.Run.create(.{ .control_driver = .integrated, .streaming_reservation = .release_profile });
    defer run.finish() catch unreachable;
    const bytes = try compiled(26); defer a.free(bytes);
    var provider = try Provider.init(run, bytes); defer provider.deinit();
    run.owner.generations.high_water = std.math.maxInt(u64);
    const before = try run.owner.memoryUsageV1();
    const ticket = try run.owner.loadBankWithSources(bytes, provider.source());
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try run.owner.pollLoad(ticket));
    for (0..source_count + 2) |_| {
        if (!try run.owner.workerOneV1()) break;
    }
    try std.testing.expectEqual(.resource_limit, (try run.owner.pollLoad(ticket)).failed);
    try std.testing.expect(run.owner.generations.initial_reservation == null);
    try std.testing.expectEqual(std.math.maxInt(u64), (try registry.view(run.owner)).high_water);
    try std.testing.expectEqual(@as(usize, 0), (try registry.view(run.owner)).count);
    try std.testing.expectEqual(@as(usize, 0), provider.open_attempts);
    try std.testing.expectEqual(@as(u32, 0), (try shared.view(run.owner)).generation_leases);
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
    try run.owner.acknowledgeLoad(ticket);
}
