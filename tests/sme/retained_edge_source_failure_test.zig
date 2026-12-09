//! Component guard only: actual V2 read failure, Service Worker completion and
//! Control acceptance against a genuinely prepared/bound, UNPLAYED target group.
//! Not a late-candidate E2E, readiness, PCM, callback or timing qualification.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const music = audio.music;
const channels = @import("sme-channels");
const f = @import("sme-owned-scene-cycle-connected").f;
const t = std.testing;
const a = t.allocator;
const Generation = std.meta.Child(std.meta.Child(@FieldType(music.MusicRuntime, "generation")));
const Provider = music.BankSourceProviderV2;
const V2 = music.MusicSourceProviderV2;
const Token = music.SourceBindingTokenV2;
const Identity = music.SourceIdentityV2;

const FailingReader = struct {
    underlying: V2,
    armed: bool = false,
    failures: usize = 0,
    worker_id: ?std.Thread.Id = null,
    fn check(self: *@This()) V2.Error!void {
        if (self.worker_id == null or self.worker_id.? != std.Thread.getCurrentId()) return error.InvalidSource;
    }
    fn provider(self: *@This()) V2 { return .{ .context = self, .bind = bind, .open = open, .read_at = read, .close = close, .unbind = unbind }; }
    fn bind(raw: *anyopaque, identity: Identity) V2.Error!Token {
        const self: *@This() = @ptrCast(@alignCast(raw)); try self.check();
        return self.underlying.bind(self.underlying.context, identity);
    }
    fn open(raw: *anyopaque, binding: Token, request: V2.Request) V2.Error!V2.Opened {
        const self: *@This() = @ptrCast(@alignCast(raw)); try self.check();
        return self.underlying.open(self.underlying.context, binding, request);
    }
    fn read(raw: *anyopaque, binding: Token, token: u64, offset: u64, out: []u8) V2.Error!void {
        const self: *@This() = @ptrCast(@alignCast(raw)); try self.check();
        if (self.armed) { self.failures += 1; return error.SourceReadFailed; }
        return self.underlying.read_at(self.underlying.context, binding, token, offset, out);
    }
    fn close(raw: *anyopaque, binding: Token, token: u64) V2.Error!void {
        const self: *@This() = @ptrCast(@alignCast(raw)); try self.check();
        return self.underlying.close(self.underlying.context, binding, token);
    }
    fn unbind(raw: *anyopaque, binding: Token) V2.Error!void {
        const self: *@This() = @ptrCast(@alignCast(raw)); try self.check();
        return self.underlying.unbind(self.underlying.context, binding);
    }
};
// A persistent real Worker executes every provider callback and decode. Control
// never overlaps it; release/acquire handoff publishes actual completion/errors.
const Worker = struct {
    const Command = enum(u8) { idle, prepare, decode, retire, quit };
    generation: *Generation,
    reader: *FailingReader,
    command: std.atomic.Value(Command) = .init(.idle),
    failure: ?anyerror = null,
    job: ?u64 = null,
    fn run(self: *@This()) void {
        self.reader.worker_id = std.Thread.getCurrentId();
        while (true) {
            const command = self.command.load(.acquire);
            if (command == .idle) { std.atomic.spinLoopHint(); continue; }
            if (command == .quit) return;
            self.failure = null;
            switch (command) {
                .prepare => self.generation.prepareSources(.{ .v2 = self.reader.provider() }),
                .decode => self.job = self.generation.service.?.workerOne() catch |err| blk: { self.failure = err; break :blk null; },
                .retire => { _ = self.generation.workerRetireOne() catch |err| blk: { self.failure = err; break :blk false; }; },
                else => unreachable,
            }
            self.command.store(.idle, .release);
        }
    }
    fn call(self: *@This(), command: Command) !void {
        std.debug.assert(self.command.load(.acquire) == .idle);
        self.command.store(command, .release);
        while (self.command.load(.acquire) != .idle) std.atomic.spinLoopHint();
        if (self.failure) |err| return err;
    }
};

test "retained target validator rejects actual V2 Worker read failure after Control acceptance" {
    try f.beginBudget(); defer f.endBudget();
    const bytes = try f.buildGraph(.{ .counts = &.{ 1, 1 }, .edges = &.{.{ .from = 0, .to = 1 }} });
    defer f.a.free(bytes);
    const provider = try Provider.create(a, bytes, .{});
    defer provider.destroy() catch @panic("retaining V2 provider custody");
    const generation = try Generation.prepareContentCrossfade(a, bytes, true, .disabled, .{}, .full_span, true, .{ .bindings = &.{.{ .transition_id = f.graphTransition(0), .curve = .linear }} });
    defer generation.destroy();
    try generation.assignRuntimeIdentity(501);
    try generation.authorizeSourceIdentity(1);
    generation.service = try rt.streaming.Service.create(a, rt.streaming.release_profile);
    var reader: FailingReader = .{ .underlying = provider.provider() };
    var worker: Worker = .{ .generation = generation, .reader = &reader };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    defer { worker.command.store(.quit, .release); thread.join(); }
    try worker.call(.prepare);
    try t.expect(generation.preparation_failure == null);
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    try control.attachStreaming(generation.service.?, null);
    const segment_index: u32 = for (generation.loaded.tables.segments, 0..) |segment, i| {
        if (segment.key.id == @intFromEnum(f.graphSegment(1))) break @intCast(i);
    } else return error.InvalidFixture;
    const segment = generation.loaded.tables.segments[segment_index];
    const cue = generation.loaded.tables.cues[segment.cues.first];
    const request: u64 = 91;
    const Entries = @typeInfo(@TypeOf(Generation.prepareRestoreEntryWindows)).@"fn".params[2].type.?;
    const Entry = std.meta.Child(Entries);
    try generation.prepareRestoreEntryWindows(request, &[_]Entry{.{ .segment = segment.key.id, .cue = cue.key.id, .distance = 0, .duration = 384000, .cursor = 0, .tempo_span = 0, .occurrence = 0, .target = true }}, 1, 96000);
    const bindings = try generation.entryBindings(request);
    try t.expectEqual(@as(usize, 1), bindings.len);
    const binding = bindings[0];
    const EntryWindow = @typeInfo(@TypeOf(Generation.bindEntryWindows)).@"fn".params[2].type.?;
    const entry: EntryWindow = .{ .segment = binding.segment, .cue = binding.cue, .occurrence = binding.occurrence };
    const layer = generation.loaded.tables.layers[segment.layers.first];
    const source = try generation.service.?.renderSource(binding.handle);
    const group = try control.prepareMusicGroup(.{ .segment = segment.key.id, .generation = generation.runtime_generation, .layout = channels.mono, .layers = &.{.{ .owner = &generation.owners[layer.sound], .layout = channels.mono, .generation = generation.runtime_generation, .asset_frame_origin = layer.source_start, .stream = source }}, .segment_frames = segment.frames, .loop = .{ .start = segment.loop_start, .end = segment.loop_end } }, channels.stereo, 48000);
    try generation.bindEntryWindows(request, entry, group);
    try generation.validateRetainedSceneEdgeBindingsCounted(request, entry, group, &.{binding});
    const consumed = source.ring.consumed.load(.acquire);
    const visible = source.ring.renderProduced();
    try t.expectEqual(@as(u64, 0), consumed);
    try t.expectEqual(@as(u64, 0), visible);
    reader.armed = true; // Worker is idle; next release handoff orders this write.
    const job = (try generation.service.?.request(binding.handle)) orelse return error.MissingJob;
    try worker.call(.decode);
    try t.expectEqual(job, worker.job.?);
    try t.expect(reader.failures > 0); // Proves actual read_at, not cache bypass.
    // A failed completion is not a Service failure until Control accepts it.
    try t.expectEqual(.none, try generation.service.?.failure(binding.handle));
    _ = try control.controlTick(rt.max_control_drain);
    try t.expect((try generation.service.?.failure(binding.handle)) != .none);
    try t.expectError(error.SourceReadFailed, generation.validateRetainedSceneEdgeBindingsCounted(request, entry, group, &.{binding}));
    try t.expectEqual(consumed, source.ring.consumed.load(.acquire));
    try t.expectEqual(visible, source.ring.renderProduced());
    try t.expectEqual(@as(u32, 1), generation.groupWindowCount(group));
    try control.releaseMusicGroup(group);
    generation.retireGroupWindows(group);
    try generation.collectWindows();
    try t.expectEqual(@as(u32, 0), generation.windowCount());
    try control.destroy();
    try generation.requestRetirement();
    for (0..32) |_| { if (generation.retirementAcknowledged()) break; try worker.call(.retire); }
    try t.expect(generation.retirementAcknowledged());
    try t.expectEqual(@as(usize, 16), provider.counts.opened);
    try t.expectEqual(provider.counts.opened, provider.counts.closed);
    try t.expectEqual(provider.counts.binds, provider.counts.unbound);
    try t.expectEqual(@as(usize, 0), provider.counts.live);
}
