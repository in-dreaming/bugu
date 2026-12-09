//! Actual MusicVoiceGroup/Ring seam qualification, not a complete replay.
//! The existing per-consume callback is installed ONLY by this offline test.
//! Production semantic capture must keep consume_observer/order_render null.
const std = @import("std");
const audio = @import("bugu_audio");
const groups = audio.mixer.music_group;
const streaming = @import("sme-streaming");
const stream = streaming.stream;
const channels = @import("sme-channels");
const t = std.testing;
const PublishObservation = @FieldType(stream.observation.Acceptance, "ring_publish");
const ReadCut = @typeInfo(@FieldType(stream.observation.Acceptance, "ring_writable")).optional.child;

// Deliberately different from slot sorting: preparation owns the layer order.
const slots = [_]u16{ 9, 2, 17, 4 };
const generations = [_]u64{ 101, 205, 309, 413 };
const group_handle: groups.Handle = .{ .index = 1, .generation = 5 };

const OfflineTrace = struct {
    values: [256]stream.Consumed = undefined,
    count: usize = 0,
    points: usize = 0,
    failed: bool = false,
    park_after_first: bool = false,
    parked: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    render_done: std.atomic.Value(bool) = .init(false),

    fn accept(self: *OfflineTrace, value: stream.Consumed) error{InvalidEvidence}!void {
        if (self.count == self.values.len) return error.InvalidEvidence;
        const layer = self.count % 4;
        const successful_frame = self.count / 4 + 1;
        if (value.index != slots[layer] or value.generation != generations[layer] or
            value.value != successful_frame) return error.InvalidEvidence;
        self.values[self.count] = value;
        self.count += 1;
    }

    fn emit(raw: *anyopaque, value: stream.Consumed) void {
        const self: *OfflineTrace = @ptrCast(@alignCast(raw));
        self.accept(value) catch { self.failed = true; };
    }

    fn checkpoint(raw: *anyopaque, point: stream.ConsumedCheckpoint) void {
        const self: *OfflineTrace = @ptrCast(@alignCast(raw));
        const layer = (self.points / 2) % 4;
        const successful_frame = self.points / 8 + 1;
        const Edge = @FieldType(stream.ConsumedCheckpoint, "edge");
        if (point.site != .stream_consumed_release or point.index != slots[layer] or
            point.generation != generations[layer] or point.value != successful_frame or
            point.edge != (if (self.points % 2 == 0) Edge.before else Edge.after))
            self.failed = true;
        self.points += 1;
        if (self.park_after_first and point.edge == .after and
            point.index == slots[0] and point.value == 1)
        {
            self.parked.store(true, .release);
            // Offline-only rendezvous. It cannot be enabled by live capture.
            while (!self.proceed.load(.acquire)) std.atomic.spinLoopHint();
        }
    }
};

fn marker(layer: usize) f32 {
    return @as(f32, @floatFromInt(layer + 1)) / 64;
}

const Rig = struct {
    pcm: [4][64]f32 = undefined,
    rings: [4]streaming.Ring = undefined,
    prepared: groups.Prepared = undefined,
    group: groups.MusicVoiceGroup = undefined,
    terminal: groups.TerminalCell = .{ .group = group_handle },
    trace: OfflineTrace = .{},

    fn initInPlace(self: *Rig, capacity: u32, published: usize, gain: f32) !void {
        if (capacity > 64 or capacity < 2 or published > capacity) return error.InvalidFixture;
        var layers: [4]groups.Layer = undefined;
        for (&self.rings, 0..) |*ring, layer| {
            ring.* = .{
                .generation = generations[layer],
                .pcm = self.pcm[layer][0..capacity],
                .channels = 1,
                .capacity_frames = capacity,
                .start_cursor = 4,
                .start_loop_epoch = 7,
                .frames = 8,
                .loop = .{ .start = 2, .end = 6 },
                .gated = true,
            };
            const accepted: [64]f32 = @splat(marker(layer));
            if (published != 0) try ring.publish(accepted[0..published]);
            // Test admission before the first DSP span. No midspan visibility
            // update is made by the forced Control publisher below.
            ring.visible_produced.store(published, .release);
            const source: streaming.Source = .{
                .ring = ring,
                .identity = .{
                    .asset = layer + 1,
                    .asset_generation = 1,
                    .transport_epoch = 1,
                    .stream_generation = generations[layer],
                    .profile_id = 1,
                    .profile_hash = @splat(2),
                    .encoded_hash = @splat(@intCast(layer + 3)),
                    .start_cursor = 4,
                    .start_loop_epoch = 7,
                    .frame_count = 8,
                    .channels = 1,
                    .minimum_playable_frames = 1,
                    .loop = .{ .start = 2, .end = 6 },
                },
            };
            try t.expect(source.validate());
            layers[layer] = .{ .samples = &.{}, .stream = source, .required = true,
                .layout = channels.mono, .generation = 1 };
        }
        self.prepared = try groups.Prepared.prepare(.{
            .segment = 1,
            .generation = 1,
            .layout = channels.mono,
            .layers = &layers,
            .loop = .{ .start = 2, .end = 6 },
            .start_cursor = 4,
            .start_loop_epoch = 7,
            .gain = gain,
        }, channels.mono, 48_000);
        self.group = groups.MusicVoiceGroup.start(group_handle, &self.prepared, 100);
        self.group.terminal.cell = &self.terminal;
        for (&self.rings, 0..) |*ring, layer| {
            try t.expect(ring.order_render == null and ring.consume_observer == null);
            ring.consume_observer = .{ .context = &self.trace, .index = slots[layer],
                .generation = generations[layer], .emit = OfflineTrace.emit,
                .checkpoint = OfflineTrace.checkpoint };
        }
    }

    fn deinit(self: *Rig) void {
        for (&self.rings) |*ring| ring.consume_observer = null;
    }

    fn capture(self: *Rig, frame: u64) groups.CapturedGroupFrame {
        var captured: groups.CapturedGroupFrame = .{};
        self.group.captureFrameProtectedAt(&captured, 0, frame);
        return captured;
    }

    fn span(self: *Rig, frame: u64, frames: u32) void {
        for (0..frames) |i| _ = self.capture(frame + i);
    }

    fn expectConsumed(self: *Rig, expected: u64) !void {
        for (&self.rings) |*ring| try t.expectEqual(expected, ring.consumed.load(.acquire));
        try t.expectEqual(expected * 4, self.trace.count);
        try t.expectEqual(expected * 8, self.trace.points);
        try t.expect(!self.trace.failed);
    }
};

const FirstFrame = struct {
    rig: *Rig,
    captured: groups.CapturedGroupFrame = .{},
    fn run(self: *FirstFrame) void {
        self.captured = self.rig.capture(100);
        self.rig.trace.render_done.store(true, .release);
    }
};

test "semantic consumed mapping parks after layer zero and Control reads real mixed frontier" {
    var rig: Rig = .{};
    try rig.initInPlace(8, 4, 1);
    defer rig.deinit();
    rig.trace.park_after_first = true;
    var first: FirstFrame = .{ .rig = &rig };
    {
        const render = try std.Thread.spawn(.{}, FirstFrame.run, .{&first});
        defer {
            rig.trace.proceed.store(true, .release);
            render.join();
        }
        while (!rig.trace.parked.load(.acquire) and !rig.trace.render_done.load(.acquire))
            std.atomic.spinLoopHint();
        try t.expect(rig.trace.parked.load(.acquire));
        // The parked Render has completed ALL preflights, but only layer 0's
        // consumed store. These are real Control acquire loads, not inputs
        // injected into the mixer or substituted with a span-end vector.
        for (rig.group.layers[0..4]) |layer| try t.expectEqual(@as(u64, 1), layer.sample_reads);
        const expected = [_]u64{ 1, 0, 0, 0 };
        for (&rig.rings, expected, 0..) |*ring, consumed, layer| {
            var cut: ReadCut = .{};
            const writable = ring.writableObserved(&cut);
            try t.expectEqual(@as(u64, 4) + consumed, writable);
            try t.expectEqual(consumed, cut.consumed);
            try t.expectEqual(@as(u64, 4), cut.produced);
            // publishObserved has another independent actual consumed read.
            var observed: PublishObservation = .{};
            try ring.publishObserved(&.{marker(layer)}, &observed);
            try t.expectEqual(consumed, observed.availability.?.consumed);
            try t.expectEqual(@as(u64, 4), observed.availability.?.produced);
            try t.expectEqual(@as(?u64, 4), observed.write);
            try t.expectEqual(@as(?u64, 5), observed.end);
            try t.expectEqual(@as(u64, 4), ring.visible_produced.load(.acquire));
            try t.expectEqual(@as(u64, 5), ring.produced.load(.acquire));
        }
    }
    try rig.expectConsumed(1);
    try t.expectEqual(@as(u16, 15), first.captured.valid_layers);
    try t.expectEqual(@as(u64, 4), first.captured.cursor);
    try t.expectEqual(@as(u64, 5), rig.group.cursor);
    try t.expectEqual(@as(u64, 1), rig.group.rendered_frames);
    for (0..4) |layer| try t.expectEqual(marker(layer), first.captured.samples[layer][0]);
}

test "semantic required final layer shortread prevents every consume and later finished span access" {
    var rig: Rig = .{};
    try rig.initInPlace(8, 4, 1);
    defer rig.deinit();
    rig.rings[3].visible_produced.store(0, .release);
    rig.span(100, 0);
    try rig.expectConsumed(0);
    const captured = rig.capture(100);
    try t.expectEqual(@as(u16, 0), captured.valid_layers);
    try t.expectEqual(@as(u16, 0), captured.layer_count);
    for (rig.group.layers[0..4]) |layer| try t.expectEqual(@as(u64, 1), layer.sample_reads);
    try t.expectEqual(groups.State.finished, rig.group.state);
    try t.expectEqual(@as(u16, 3), rig.group.failed_layer);
    try t.expectEqual(@as(u64, 4), rig.group.cursor);
    try t.expectEqual(@as(u64, 7), rig.group.loop_epoch);
    try rig.expectConsumed(0);
    rig.span(101, 8);
    try rig.expectConsumed(0);
    for (rig.group.layers[0..4]) |layer| try t.expectEqual(@as(u64, 1), layer.sample_reads);
    const terminal = rig.terminal.read().?;
    try t.expectEqual(groups.TerminalReason.underrun, terminal.reason);
    try t.expectEqual(@as(u64, 100), terminal.boundary_frame);
    try t.expect(terminal.last_sample_frame == null);
}

test "semantic loop and storage seams wrap coordinates without resetting consumed counters" {
    var rig: Rig = .{};
    try rig.initInPlace(8, 8, 1);
    defer rig.deinit();
    const cursors = [_]u64{ 4, 5, 2, 3, 4 };
    const epochs = [_]u64{ 7, 7, 8, 8, 8 };
    for (cursors, epochs, 0..) |cursor, epoch, i| {
        const captured = rig.capture(100 + i);
        try t.expectEqual(cursor, captured.cursor);
        try t.expectEqual(epoch, captured.loop_epoch);
        try rig.expectConsumed(i + 1);
    }
    // A second genuine publish crosses storage offset 0; admission is at a
    // later test span boundary, never part of the preceding DSP span.
    for (&rig.rings, 0..) |*ring, layer| {
        const pcm: [5]f32 = @splat(marker(layer));
        try ring.publish(&pcm);
        ring.visible_produced.store(13, .release);
    }
    for (5..13) |i| {
        const coordinate = rig.rings[0].coordinate(i).?;
        const captured = rig.capture(100 + i);
        try t.expectEqual(coordinate.cursor, captured.cursor);
        try t.expectEqual(coordinate.loop_epoch, captured.loop_epoch);
        for (0..4) |layer| try t.expectEqual(marker(layer), captured.samples[layer][0]);
    }
    try rig.expectConsumed(13);
    try t.expectEqual(@as(u64, 5), rig.group.cursor);
    try t.expectEqual(@as(u64, 10), rig.group.loop_epoch);
    for (&rig.rings) |*ring| {
        try t.expectEqual(@as(u64, 13), ring.produced.load(.acquire));
        try t.expectEqual(@as(u64, 5), ring.consumed.load(.acquire) % ring.capacity_frames);
    }
}

test "semantic stop retains exactly 32 final successful frames and then no source access" {
    var rig: Rig = .{};
    try rig.initInPlace(64, 64, 1);
    defer rig.deinit();
    rig.span(100, 3);
    rig.group.stopAt(32, 103, .stopped);
    try t.expectEqual(groups.State.releasing, rig.group.state);
    for (0..32) |i| {
        const captured = rig.capture(103 + i);
        try t.expectEqual(@as(u16, 15), captured.valid_layers);
        try t.expectEqual(@as(f32, @floatFromInt(32 - i)) / 32, captured.group_gain);
    }
    try rig.expectConsumed(35);
    try t.expectEqual(groups.State.finished, rig.group.state);
    const terminal = rig.terminal.read().?;
    try t.expectEqual(groups.TerminalReason.stopped, terminal.reason);
    try t.expectEqual(@as(u64, 135), terminal.boundary_frame);
    try t.expectEqual(@as(?u64, 134), terminal.last_sample_frame);
    try t.expectEqual(@as(u64, 3), rig.group.cursor);
    try t.expectEqual(@as(u64, 16), rig.group.loop_epoch);
    rig.span(135, 0);
    rig.span(135, 64);
    try rig.expectConsumed(35);
    for (rig.group.layers[0..4]) |layer| try t.expectEqual(@as(u64, 35), layer.sample_reads);
    try t.expectEqualDeep(terminal, rig.terminal.read().?);
}

test "semantic stop at zero gain or zero release has no subsequent consumption" {
    for ([_]bool{ true, false }) |zero_gain| {
        var rig: Rig = .{};
        try rig.initInPlace(8, 4, if (zero_gain) 0 else 1);
        defer rig.deinit();
        rig.group.stopAt(if (zero_gain) 32 else 0, 100, .stopped);
        rig.span(100, 64);
        try rig.expectConsumed(0);
        for (rig.group.layers[0..4]) |layer| try t.expectEqual(@as(u64, 0), layer.sample_reads);
        const terminal = rig.terminal.read().?;
        try t.expectEqual(@as(u64, 100), terminal.boundary_frame);
        try t.expect(terminal.last_sample_frame == null);
    }
}

test "semantic derived release cursor rejects missing identity wrong generation order and value" {
    const cases = [_]stream.Consumed{
        .{ .index = 47, .generation = generations[0], .value = 1 },
        .{ .index = slots[0], .generation = 0, .value = 1 },
        .{ .index = slots[0], .generation = generations[0] + 1, .value = 1 },
        .{ .index = slots[1], .generation = generations[1], .value = 1 },
        .{ .index = slots[0], .generation = generations[0], .value = 2 },
        .{ .index = slots[0], .generation = generations[0], .value = std.math.maxInt(u64) },
    };
    for (cases) |value| {
        var trace: OfflineTrace = .{};
        try t.expectError(error.InvalidEvidence, trace.accept(value));
        try t.expectEqual(@as(usize, 0), trace.count);
    }
    var trace: OfflineTrace = .{};
    for (slots, generations) |index, generation|
        try trace.accept(.{ .index = index, .generation = generation, .value = 1 });
    // All four releases are present once; duplicate release 1 is not frame 2.
    try t.expectError(error.InvalidEvidence, trace.accept(.{ .index = slots[0], .generation = generations[0], .value = 1 }));
    try t.expectEqual(@as(usize, 4), trace.count);
}
