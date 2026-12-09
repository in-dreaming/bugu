//! Real bank-backed provider consumers and the real Worker/Control transaction.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const legacy = @import("sme-provider-v1-consumer");
const music = f.music;
const a = std.testing.allocator;
const Provider = music.BankSourceProviderV2;
const V2 = music.MusicSourceProviderV2;
const Identity = music.SourceIdentityV2;
const stage = music.MusicRuntime.ReloadTesting;
const shared = music.MusicRuntime.SharedServiceTesting;
const registry = music.MusicRuntime.RegistryTesting;
const source_count = 4;
fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    if (std.mem.indexOf(u8, text.*, old) == null) return error.InvalidFixture;
    const changed = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*); text.* = changed;
}
fn compiled(generation: u64) ![]u8 {
    var text = try a.dupe(u8, f.source.source); defer a.free(text);
    try replace(&text, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
    try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
    try replace(&text, "storage=\"streaming\"\nlayers={first=4,count=1}", "storage=\"resident\"\nlayers={first=4,count=1}");
    const authored = try std.fmt.allocPrint(a, "generation={d}", .{generation}); defer a.free(authored);
    try replace(&text, "generation=26", authored);
    return f.source.buildSource(a, text);
}
fn identity(provider: *Provider, generation: u64) Identity {
    return .{ .context = 1, .runtime_generation = generation, .bank_hash = provider.loaded.content_hash, .authored_generation = provider.loaded.metadata.generation };
}
fn request(provider: *Provider) V2.Request {
    const sound = provider.loaded.tables.sounds[provider.sounds[0]];
    return .{ .sound_id = sound.key.id, .encoded_hash = sound.audio_hash, .encoded_bytes = sound.blob_length };
}
fn workers(run: *f.Run) !void {
    for (0..f.audio.runtime.streaming.release_profile.job_capacity + source_count + 4) |_| if (!try run.owner.workerOneV1()) return;
    return error.WorkerDidNotDrain;
}
fn abort(run: *f.Run, ticket: anytype) !void {
    var status = try stage.abort(run.owner, ticket);
    for (0..source_count + 5) |_| {
        if (status.terminal()) return;
        _ = try run.owner.workerOneV1();
        status = try stage.poll(run.owner, ticket);
    }
    return error.CandidateDidNotDrain;
}
const Rig = struct {
    run: *f.Run,
    bytes: []u8,
    provider: *Provider,
    fn create(fault: @FieldType(Provider, "fault")) !Rig {
        const bytes = try compiled(26); errdefer a.free(bytes);
        const run = try f.Run.create(.{ .control_driver = .integrated, .streaming_reservation = .release_profile });
        errdefer run.finish() catch unreachable;
        const provider = try Provider.create(a, bytes, fault);
        return .{ .run = run, .bytes = bytes, .provider = provider };
    }
    fn load(self: *Rig) !void {
        const ticket = try self.run.owner.loadBankWithSourcesV2(self.bytes, self.provider.provider());
        try std.testing.expect(try self.run.owner.workerOneV1());
        try std.testing.expectEqual(.pending, try self.run.owner.pollLoad(ticket));
        try std.testing.expect(try self.run.owner.workerOneV1());
        const ready = try self.run.owner.pollLoad(ticket);
        try std.testing.expect(ready == .ready);
        self.run.bank = ready.ready.bank;
        try self.run.owner.acknowledgeLoad(ticket);
    }
    fn start(self: *Rig) !void {
        _ = try self.run.owner.start(self.run.bank.?, f.source.state_calm);
        try self.run.pump(); try workers(self.run); try self.run.pump();
    }
    fn finish(self: *Rig) !void {
        try self.run.owner.shutdown();
        for (0..4) |_| {
            try self.run.pump(); try workers(self.run);
            const pcm = try self.run.render(256); a.free(pcm);
        }
        try self.run.pump();
        var destroyed = false;
        for (0..source_count + 6) |_| {
            _ = self.run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => { _ = try self.run.owner.workerOneV1(); continue; },
                else => return err,
            };
            destroyed = true; break;
        }
        try std.testing.expect(destroyed);
        try self.provider.destroy();
        a.destroy(self.run.renderer); a.destroy(self.run.control); a.destroy(self.run); a.free(self.bytes);
    }
};

test "R16-provider-v2 binds original bank bytes to fresh runtime identity and rejects stale tokens" {
    const bytes = try compiled(26); defer a.free(bytes);
    const provider = try Provider.create(a, bytes, .{}); defer provider.destroy() catch unreachable;
    const api = provider.provider();
    const first = try api.bind(api.context, identity(provider, 27));
    try std.testing.expectEqual(@as(u64, 26), provider.binding.?.identity.authored_generation);
    try std.testing.expectEqual(@as(u64, 27), first.runtime_generation);
    const opened = try api.open(api.context, first, request(provider));
    var actual: [64]u8 = undefined;
    try api.read_at(api.context, first, opened.token, 0, &actual);
    const sound = provider.loaded.tables.sounds[provider.sounds[0]];
    try std.testing.expectEqualSlices(u8, provider.loaded.tables.blob[@intCast(sound.blob_offset)..][0..actual.len], &actual);
    try std.testing.expectError(error.DrainPending, provider.destroy());
    try std.testing.expectError(error.BindingBusy, api.unbind(api.context, first));
    try api.close(api.context, first, opened.token);
    try api.unbind(api.context, first);
    try std.testing.expectError(error.InvalidBinding, api.bind(api.context, identity(provider, 27)));
    const second = try api.bind(api.context, identity(provider, 28));
    try std.testing.expect(second.incarnation > first.incarnation);
    const reopened = try api.open(api.context, second, request(provider));
    try std.testing.expectError(error.InvalidBinding, api.read_at(api.context, first, opened.token, 0, &actual));
    try std.testing.expectError(error.InvalidBinding, api.close(api.context, first, opened.token));
    try api.close(api.context, second, reopened.token);
    try api.unbind(api.context, second);
    try std.testing.expectEqual(@as(usize, 2), provider.counts.closed);
    try std.testing.expectEqual(@as(usize, 2), provider.counts.unbound);
}

test "R16-provider-v2 validates version bank authored runtime and context identities before ownership" {
    const bytes = try compiled(26); defer a.free(bytes);
    const provider = try Provider.create(a, bytes, .{}); defer provider.destroy() catch unreachable;
    const api = provider.provider(); const good = identity(provider, 27);
    for (0..5) |index| {
        var wrong = good;
        switch (index) { 0 => wrong.version = 3, 1 => wrong.bank_hash[0] ^= 1, 2 => wrong.authored_generation = 5, 3 => wrong.runtime_generation = 0, 4 => wrong.context = 0, else => unreachable }
        try std.testing.expectError(error.InvalidBinding, api.bind(api.context, wrong));
        try std.testing.expect(provider.binding == null);
        try std.testing.expectEqual(@as(u64, 0), provider.incarnation);
    }
    const token = try api.bind(api.context, good);
    var wrong = token; wrong.context += 1;
    try std.testing.expectError(error.InvalidBinding, api.open(api.context, wrong, request(provider)));
    wrong = token; wrong.runtime_generation += 1;
    try std.testing.expectError(error.InvalidBinding, api.unbind(api.context, wrong));
    var resource = request(provider); resource.encoded_hash[0] ^= 1;
    try std.testing.expectError(error.InvalidSource, api.open(api.context, token, resource));
    try std.testing.expectEqual(@as(usize, 0), provider.counts.live);
    try api.unbind(api.context, token);
}

test "R16-provider-v2 failed binding owns no token and leaves original bytes unchanged" {
    const bytes = try compiled(26); defer a.free(bytes);
    const provider = try Provider.create(a, bytes, .{ .fail_bind_call = 1 }); defer provider.destroy() catch unreachable;
    const before = try provider.retainedBytes(); const hash = provider.loaded.content_hash;
    const api = provider.provider();
    try std.testing.expectError(error.SourceUnavailable, api.bind(api.context, identity(provider, 27)));
    try std.testing.expect(provider.binding == null);
    try std.testing.expectEqual(@as(u64, 0), provider.high_water);
    const token = try api.bind(api.context, identity(provider, 28));
    try api.unbind(api.context, token);
    try std.testing.expectEqual(before, try provider.retainedBytes());
    try std.testing.expectEqual(hash, provider.loaded.content_hash);
}

test "R16-provider-v2 failed close and unbind preserve the exact readable ownership for retry" {
    const bytes = try compiled(26); defer a.free(bytes);
    const provider = try Provider.create(a, bytes, .{ .fail_close_call = 1, .fail_unbind_call = 1 }); defer provider.destroy() catch unreachable;
    const api = provider.provider(); const token = try api.bind(api.context, identity(provider, 27));
    const opened = try api.open(api.context, token, request(provider));
    try std.testing.expectError(error.SourceCloseFailed, api.close(api.context, token, opened.token));
    var byte: [1]u8 = undefined; try api.read_at(api.context, token, opened.token, 0, &byte);
    try std.testing.expectEqual(@as(usize, 1), provider.counts.live);
    try api.close(api.context, token, opened.token);
    try std.testing.expectError(error.SourceCloseFailed, api.unbind(api.context, token));
    try std.testing.expectError(error.DrainPending, provider.destroy());
    try api.unbind(api.context, token);
    try std.testing.expectEqual(@as(usize, 1), provider.counts.closed);
    try std.testing.expectEqual(@as(usize, 1), provider.counts.unbound);
}

test "R16-provider-v2 last binding incarnation is usable once and exhaustion cannot wrap" {
    const bytes = try compiled(26); defer a.free(bytes);
    const provider = try Provider.create(a, bytes, .{}); defer provider.destroy() catch unreachable;
    provider.incarnation = std.math.maxInt(u64) - 1;
    const api = provider.provider(); const token = try api.bind(api.context, identity(provider, 27));
    try std.testing.expectEqual(std.math.maxInt(u64), token.incarnation);
    try api.unbind(api.context, token);
    try std.testing.expectError(error.IdentityExhausted, api.bind(api.context, identity(provider, 28)));
    try std.testing.expectEqual(std.math.maxInt(u64), provider.incarnation);
    try std.testing.expect(provider.binding == null);
}

test "R16-provider-v2 actual provider-owned bytes and final owner allocation rollback conserve allocator" {
    const bytes = try compiled(26); defer a.free(bytes);
    var measured = std.testing.FailingAllocator.init(a, .{});
    const provider = try Provider.create(measured.allocator(), bytes, .{});
    try std.testing.expectEqual(@as(u64, measured.allocated_bytes - measured.freed_bytes), try provider.retainedBytes());
    const final_allocation = measured.alloc_index - 1;
    try provider.destroy();
    try std.testing.expectEqual(measured.allocated_bytes, measured.freed_bytes);
    // Only the new provider's last owner allocation is faulted here. This is
    // not an exhaustive loader/bank robustness test or replacement review.
    var failed = std.testing.FailingAllocator.init(a, .{ .fail_index = final_allocation });
    try std.testing.expectError(error.OutOfMemory, Provider.create(failed.allocator(), bytes, .{}));
    try std.testing.expectEqual(failed.allocated_bytes, failed.freed_bytes);
}

test "R16-provider-v2 real initial failure closes and unbinds before fresh-ID retry PCM" {
    var actual = try Rig.create(.{ .fail_open_call = 2 }); defer actual.finish() catch unreachable;
    const run = actual.run;
    const ticket = try run.owner.loadBankWithSourcesV2(actual.bytes, actual.provider.provider());
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(@as(usize, 0), actual.provider.counts.bind_attempts);
    try std.testing.expectEqual(.pending, try run.owner.pollLoad(ticket));
    try std.testing.expectEqual(@as(usize, 0), actual.provider.counts.bind_attempts);
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try run.owner.pollLoad(ticket));
    try workers(run);
    try std.testing.expectEqual(@as(usize, 1), actual.provider.counts.closed);
    try std.testing.expectEqual(@as(usize, 1), actual.provider.counts.unbound);
    try std.testing.expectEqual(@as(u32, 1), (try shared.view(run.owner)).generation_leases);
    try std.testing.expectEqual(.source_unavailable, (try run.owner.pollLoad(ticket)).failed);
    try std.testing.expectEqual(@as(u32, 0), (try shared.view(run.owner)).generation_leases);
    try run.owner.acknowledgeLoad(ticket);
    try actual.load();
    try std.testing.expectEqual(@as(u64, 27), run.bank.?.asset_generation);
    try std.testing.expectEqual(@as(u64, 27), actual.provider.binding.?.identity.runtime_generation);
    try std.testing.expectEqual(@as(u64, 26), actual.provider.binding.?.identity.authored_generation);
    try std.testing.expectEqual(actual.provider.loaded.content_hash, run.owner.bankHash());
    var reference = try Rig.create(.{}); defer reference.finish() catch unreachable;
    try reference.load(); try actual.start(); try reference.start();
    var peak: f32 = 0;
    for (0..6) |_| {
        const got = try run.render(256); defer a.free(got);
        const want = try reference.run.render(256); defer a.free(want);
        try std.testing.expectEqualSlices(f32, want, got); peak = @max(peak, f.peak(got));
        try run.pump(); try reference.run.pump(); try workers(run); try workers(reference.run); try run.pump(); try reference.run.pump();
    }
    try std.testing.expect(peak > 0.001);
}

test "R16-provider-v2 candidate failed unbind delays Worker ack and Control Service credit return" {
    var rig = try Rig.create(.{}); defer rig.finish() catch unreachable; try rig.load();
    const bytes = try compiled(5); defer a.free(bytes);
    const provider = try Provider.create(a, bytes, .{ .fail_close_call = 1, .fail_unbind_call = 1 }); defer provider.destroy() catch unreachable;
    const ticket = try stage.beginWithSourcesV2(rig.run.owner, rig.run.bank.?, bytes, provider.provider());
    defer abort(rig.run, ticket) catch unreachable;
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try stage.poll(rig.run.owner, ticket));
    try std.testing.expectEqual(@as(usize, 0), provider.counts.binds);
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expect((try stage.poll(rig.run.owner, ticket)) == .assets_prepared);
    const binding = provider.binding.?.token;
    try std.testing.expectEqual(@as(u64, 27), binding.runtime_generation);
    try std.testing.expectEqual(@as(u64, 5), provider.loaded.metadata.generation);
    try std.testing.expectEqual(.pending, try stage.abort(rig.run.owner, ticket));
    try std.testing.expectError(error.SourceCloseFailed, rig.run.owner.workerOneV1());
    for (0..source_count) |_| try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectError(error.SourceCloseFailed, rig.run.owner.workerOneV1());
    try std.testing.expect(provider.binding != null and provider.counts.live == 0);
    try std.testing.expectEqual(.pending, try stage.poll(rig.run.owner, ticket));
    try std.testing.expectEqual(@as(u32, 2), (try shared.view(rig.run.owner)).generation_leases);
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expect(provider.binding == null);
    try std.testing.expectEqual(@as(u32, 2), (try shared.view(rig.run.owner)).generation_leases);
    try std.testing.expect((try stage.poll(rig.run.owner, ticket)).terminal());
    try std.testing.expectEqual(@as(u32, 1), (try shared.view(rig.run.owner)).generation_leases);
    try std.testing.expectError(error.InvalidBinding, provider.provider().open(provider, binding, request(provider)));
    try std.testing.expectEqual(@as(usize, source_count), provider.counts.closed);
    try std.testing.expectEqual(@as(usize, 1), provider.counts.unbound);
}

test "R16-provider-v2 same-content request binds nothing and consumes no runtime identity" {
    var rig = try Rig.create(.{}); defer rig.finish() catch unreachable; try rig.load();
    const unused = try Provider.create(a, rig.bytes, .{}); defer unused.destroy() catch unreachable;
    const before = try registry.view(rig.run.owner);
    const ticket = try stage.beginWithSourcesV2(rig.run.owner, rig.run.bank.?, rig.bytes, unused.provider());
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.unchanged, try stage.poll(rig.run.owner, ticket));
    try std.testing.expectEqual(before, try registry.view(rig.run.owner));
    try std.testing.expectEqual(@as(usize, 0), unused.counts.bind_attempts);
}

test "R16-provider-v2 shutdown of queued source work never invents a binding" {
    var rig = try Rig.create(.{}); defer rig.finish() catch unreachable;
    const ticket = try rig.run.owner.loadBankWithSourcesV2(rig.bytes, rig.provider.provider());
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try rig.run.owner.pollLoad(ticket));
    try rig.run.owner.shutdown(); try workers(rig.run);
    try std.testing.expectEqual(.cancelled, (try rig.run.owner.pollLoad(ticket)).failed);
    try std.testing.expectEqual(@as(usize, 0), rig.provider.counts.bind_attempts);
    try std.testing.expectEqual(@as(u32, 0), (try shared.view(rig.run.owner)).generation_leases);
}

test "R16-provider-v2 startup pool requirement rejects before input or provider publication" {
    const run = try f.Run.create(.{ .control_driver = .integrated }); defer run.finish() catch unreachable;
    const bytes = try compiled(26); defer a.free(bytes);
    const provider = try Provider.create(a, bytes, .{}); defer provider.destroy() catch unreachable;
    const before = try run.owner.memoryUsageV1();
    try std.testing.expectError(error.UnsupportedOperation, run.owner.loadBankWithSourcesV2(bytes, provider.provider()));
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
    try std.testing.expectEqual(@as(usize, 0), provider.counts.bind_attempts);
}

test "R16-provider-v1 exact real preview consumer accepts original resource identity for fresh runtime candidate" {
    const run = try f.Run.create(.{ .control_driver = .integrated, .streaming_reservation = .release_profile }); defer run.finish() catch unreachable;
    try run.load();
    const bytes = try compiled(5); defer a.free(bytes);
    const provider = try legacy.Provider.create(a, bytes, .{}); defer provider.destroy() catch unreachable;
    const hash = provider.loaded.content_hash;
    const ticket = try stage.beginWithSources(run.owner, run.bank.?, bytes, provider.provider()); defer abort(run, ticket) catch unreachable;
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try stage.poll(run.owner, ticket));
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expect((try stage.poll(run.owner, ticket)) == .assets_prepared);
    try std.testing.expectEqual(@as(u64, 27), (try shared.view(run.owner)).candidate_generation.?);
    try std.testing.expectEqual(@as(u64, 5), provider.loaded.metadata.generation);
    try std.testing.expectEqual(hash, provider.loaded.content_hash);
    try std.testing.expectEqual(@as(usize, source_count), provider.counts.live);
    try abort(run, ticket);
    try std.testing.expectEqual(@as(usize, 0), provider.counts.live);
    try std.testing.expectEqual(@as(usize, source_count), provider.counts.closed);
}

test "R16-provider-v2 genuine bind failure consumes only runtime reservation before clean retry" {
    var rig = try Rig.create(.{ .fail_bind_call = 1 }); defer rig.finish() catch unreachable;
    const ticket = try rig.run.owner.loadBankWithSourcesV2(rig.bytes, rig.provider.provider());
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try rig.run.owner.pollLoad(ticket));
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try rig.run.owner.pollLoad(ticket));
    try workers(rig.run);
    try std.testing.expectEqual(.source_unavailable, (try rig.run.owner.pollLoad(ticket)).failed);
    try std.testing.expectEqual(@as(usize, 0), rig.provider.counts.binds);
    try std.testing.expectEqual(@as(usize, 0), rig.provider.counts.open_attempts);
    try std.testing.expectEqual(@as(usize, 0), rig.provider.counts.unbound);
    try std.testing.expectEqual(@as(u32, 0), (try shared.view(rig.run.owner)).generation_leases);
    try std.testing.expectEqual(@as(u64, 26), (try registry.view(rig.run.owner)).high_water);
    try rig.run.owner.acknowledgeLoad(ticket);
    try rig.load();
    try std.testing.expectEqual(@as(u64, 27), rig.run.bank.?.asset_generation);
    try std.testing.expectEqual(@as(u64, 27), rig.provider.binding.?.token.runtime_generation);
}

test "R16-provider-v2 mismatched actual bank owner rejects binding before any source opens" {
    var rig = try Rig.create(.{}); defer rig.finish() catch unreachable;
    const other_bytes = try compiled(5); defer a.free(other_bytes);
    const other = try Provider.create(a, other_bytes, .{}); defer other.destroy() catch unreachable;
    const hash = other.loaded.content_hash;
    const ticket = try rig.run.owner.loadBankWithSourcesV2(rig.bytes, other.provider());
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try rig.run.owner.pollLoad(ticket));
    try std.testing.expect(try rig.run.owner.workerOneV1());
    try std.testing.expectEqual(.pending, try rig.run.owner.pollLoad(ticket));
    try workers(rig.run);
    try std.testing.expectEqual(.source_io, (try rig.run.owner.pollLoad(ticket)).failed);
    try std.testing.expectEqual(@as(usize, 1), other.counts.bind_attempts);
    try std.testing.expectEqual(@as(usize, 0), other.counts.binds);
    try std.testing.expectEqual(@as(usize, 0), other.counts.open_attempts);
    try std.testing.expectEqual(hash, other.loaded.content_hash);
    try std.testing.expectEqual(@as(u64, 5), other.loaded.metadata.generation);
    try std.testing.expectEqual(@as(u32, 0), (try shared.view(rig.run.owner)).generation_leases);
}
