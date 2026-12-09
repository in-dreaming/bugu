//! Author regressions derived from the independently reproduced pending-source
//! witness. The original frozen14a probes/evidence are retained separately.
//! Real Opus Service/handle replacement; no synthetic Render-state mutation.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const gc = @import("sme-layer-graph-clock");
const layers = @import("sme-layer-graph-targets");
const br = @import("sme-bus-runtime");
const ch = @import("sme-channels");
const streaming = @import("sme-streaming");
const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
const fixtures = @import("sme-opus-fixtures");
const scheduler = @import("sme-scheduler");
const a = std.testing.allocator;

const Memory = struct {
    bytes: []const u8,
    fn read(context: *anyopaque, offset: u64, destination: []u8) opus.Error!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (offset > self.bytes.len or destination.len > self.bytes.len - offset) return error.TruncatedContainer;
        @memcpy(destination, self.bytes[@intCast(offset)..][0..destination.len]);
    }
    fn source(self: *@This()) opus.ByteSource {
        return .{ .context = self, .length = self.bytes.len, .read_at = read };
    }
};
fn asset(source: *Memory, index: *const indexer.Index) streaming.Asset {
    return .{ .sound_index = 0, .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = source.bytes.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } }, .codec = index.info.codec(@splat(1)), .info = index.info, .chunks = index.chunks, .seeks = index.seeks, .source = source.source() };
}
fn command(plan: u64, phase: u32, frame: u64, payload: rt.ScheduledPayload) rt.ScheduledCommand {
    return .{ .identity = .{ .command_id = phase + 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(phase + 1), .asset_generation = @enumFromInt(1) }, .phase_order = phase, .execute_frame = frame, .group_id = phase + 1 }, .payload = payload };
}
const Rig = struct {
    control: *rt.ControlRuntime,
    renderer: *rt.RuntimeRenderer,
    service: *streaming.Service,
    owner: *rt.SampleOwner,
    group: rt.GroupHandle,
    graph: br.Handle,
    binding: layers.Binding,
    initial: streaming.Handle,
    replacement: ?streaming.Handle = null,
    fn init(media: *streaming.Asset) !Rig {
        const control = try rt.ControlRuntime.create(a);
        const service = try streaming.Service.create(a, .{ .max_streams = 4, .job_capacity = 4, .completion_capacity = 4, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 });
        try control.attachStreaming(service, null);
        var profile = rt.virtual_voice.releaseProfile();
        profile.audibility_window_frames = 16;
        profile.minimum_hold_frames = 32;
        profile.release_frames = 8;
        profile.realize_lead_frames = 128;
        try control.admitVoiceCapacity(rt.virtual_voice.releasePlatform(), profile);
        const initial = try service.open(media, .{ .generation = 1, .transport_epoch = 1, .group = 1, .layer = 101, .loop = .{ .start = 0, .end = media.info.audible_frames } });
        const owner = try a.create(rt.SampleOwner);
        owner.* = rt.SampleOwner.initStreamToken();
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = ch.mono, .loop = .{ .start = 0, .end = media.info.audible_frames }, .layers = &.{.{ .owner = owner, .layout = ch.mono, .generation = 1, .stream = try service.renderSource(initial), .required = false, .initial_state = .virtual, .authored = .{ .layer_id = 101 } }} }, ch.mono, 48000);
        owner.retire();
        const graph = try control.prepareBusGraph(a, .{ .buses = &.{ .{ .id = 1, .layout = ch.mono }, .{ .id = 10, .layout = ch.mono }, .{ .id = 99, .layout = ch.mono } }, .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 99 }, .{ .id = 101, .source = 10, .destination = 99 } }, .output_bus = 99 }, .{}, .{ .music_bus = 1 });
        const binding = try layers.Binding.prepare(control, .{ .layer_id = 101, .graph = graph, .group = group, .ordinal = 0, .ingress_bus = 10 });
        const renderer = try a.create(rt.RuntimeRenderer);
        renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
        var self: Rig = .{ .control = control, .renderer = renderer, .service = service, .owner = owner, .group = group, .graph = graph, .binding = binding, .initial = initial };
        const block = try self.submit(&.{ command(1, 0, 0, .{ .graph_install = .{ .graph = graph } }), command(1, 1, 0, .{ .group_start = .{ .group = group } }), command(1, 2, 0, binding.routeCommand()) });
        self.advance(64);
        try self.success(block);
        try control.releaseSchedule(block);
        return self;
    }
    fn submit(self: *Rig, commands: []const rt.ScheduledCommand) !scheduler.Handle {
        const block = try self.control.prepareSchedule(commands[0].identity.execute_frame, commands[commands.len - 1].identity.execute_frame + 1, commands);
        try self.control.submitSchedule(block);
        _ = try self.control.controlTick(rt.max_control_drain);
        return block;
    }
    fn success(self: *Rig, block: scheduler.Handle) !void {
        const result = (try self.control.scheduleResult(block)).?;
        for (result.receipts[0..result.count]) |r| try std.testing.expectEqual(scheduler.trace.Reason.none, r.reason);
    }
    fn advance(self: *Rig, end: u64) void {
        var output: [257]f32 = undefined;
        while (self.renderer.renderFrame() < end) {
            const n: u32 = @intCast(@min(output.len, end - self.renderer.renderFrame()));
            self.renderer.render(output[0..n], n, 1);
        }
    }
    fn scalar(self: *Rig) !f32 {
        // Test thread has exclusive Render ownership between callbacks.
        return self.renderer.mixer.graph.?.sourceClockValue(.{ .channel_gain = .{ .bus = 10, .channel = 0 } });
    }
    fn prepare(self: *Rig, frame: u64, duration: u64, target: f32, previous: ?gc.Handle) !rt.ScheduledPayload {
        const anchor = try self.control.graphProgramAnchor(self.group, frame, 1, 1, null);
        return (try self.binding.prepareSourceClock(self.control, a, .{ .channel_trim = &.{.{ .channel = 0, .gain = target }} }, .{ .anchor = anchor, .duration = .{ .frames = duration }, .previous = previous })).?;
    }
    fn realize(self: *Rig, media: *streaming.Asset) !rt.Realization {
        const realization = try self.control.beginMusicRealize(self.group, 0, media);
        self.replacement = realization.stream;
        for (0..4) |_| {
            _ = (try self.service.request(realization.stream)).?;
            _ = (try self.service.workerOne()).?;
            _ = try self.control.controlTick(rt.max_control_drain);
        }
        return realization;
    }
    fn close(self: *Rig) !void {
        try self.control.submitShutdown();
        _ = try self.control.controlTick(rt.max_control_drain);
        self.advance(self.renderer.renderFrame() + 128);
        _ = try self.control.controlTick(rt.max_control_drain);
        try self.service.cancel(self.initial);
        if (self.replacement) |handle| try self.service.cancel(handle);
        while (try self.service.workerOne() != null) _ = try self.control.controlTick(rt.max_control_drain);
        _ = try self.control.controlTick(rt.max_control_drain);
        try self.control.destroy();
        try self.service.close(self.initial);
        if (self.replacement) |handle| try self.service.close(handle);
        try self.service.destroy();
        try std.testing.expect(self.owner.canDestroy());
        a.destroy(self.owner);
        a.destroy(self.renderer);
        a.destroy(self.control);
    }
};
fn sameIdentity(a_: streaming.SourceIdentity, b: streaming.SourceIdentity) bool {
    return std.meta.eql(a_, b);
}

/// A full sequential decode is the independent PCM reference, rather than
/// observing the production ring and treating its values as the oracle.
fn oracleWindow(encoded: []const u8, target: u64, output: []f32) !void {
    var scan = try opus.inspect(a, encoded);
    defer scan.deinit();
    var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    var scratch: [480 * 8]f32 = undefined;
    var position: u64 = 0;
    var written: usize = 0;
    while (written < output.len) {
        const count: usize = @intCast(@min(480, scan.info.audible_frames - position));
        if (count == 0) return error.InvalidArgument;
        _ = try decoder.decode(scratch[0 .. count * scan.info.channels]);
        for (0..count) |i| {
            if (position + i >= target) {
                output[written] = scratch[i];
                written += 1;
                if (written == output.len) break;
            }
        }
        position += count;
    }
}

/// Kept separate from the virtual/replacement rig: this case starts real on a
/// Service-owned source whose worker PCM is accepted before group_start.
const PrefilledRig = struct {
    control: ?*rt.ControlRuntime = null,
    renderer: ?*rt.RuntimeRenderer = null,
    renderer_ready: bool = false,
    service: ?*streaming.Service = null,
    stream: ?streaming.Handle = null,
    owner: rt.SampleOwner = rt.SampleOwner.initStreamToken(),

    fn advance(self: *PrefilledRig, end: u64) void {
        const renderer = self.renderer.?;
        var output: [257]f32 = undefined;
        while (renderer.renderFrame() < end) {
            const n: u32 = @intCast(@min(output.len, end - renderer.renderFrame()));
            renderer.render(output[0..n], n, 1);
        }
    }

    fn submit(self: *PrefilledRig, commands: []const rt.ScheduledCommand) !scheduler.Handle {
        const control = self.control.?;
        const block = try control.prepareSchedule(commands[0].identity.execute_frame, commands[commands.len - 1].identity.execute_frame + 1, commands);
        try control.submitSchedule(block);
        _ = try control.controlTick(rt.max_control_drain);
        return block;
    }

    fn success(self: *PrefilledRig, block: scheduler.Handle) !void {
        const result = (try self.control.?.scheduleResult(block)).?;
        for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
    }

    fn check(self: *PrefilledRig, media: *streaming.Asset, comptime mix: fn (f32, f32, u64, u64) f32) !void {
        // Record each acquisition immediately so setup failures use the same
        // real teardown as assertion failures, including a queued Worker job.
        self.control = try rt.ControlRuntime.create(a);
        const control = self.control.?;
        self.renderer = try a.create(rt.RuntimeRenderer);
        const renderer = self.renderer.?;
        renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
        self.renderer_ready = true;
        self.service = try streaming.Service.create(a, .{ .max_streams = 4, .job_capacity = 4, .completion_capacity = 4, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 });
        const service = self.service.?;
        try control.attachStreaming(service, null);
        self.stream = try service.open(media, .{ .generation = 1, .transport_epoch = 1, .group = 1, .layer = 500 });
        const stream = self.stream.?;
        const ring = try service.ringFor(stream);
        for (0..6) |_| {
            try std.testing.expect((try service.request(stream)) != null);
            try std.testing.expect((try service.workerOne()) != null);
            _ = try control.controlTick(rt.max_control_drain);
        }
        try std.testing.expectEqual(@as(u64, 768), ring.produced.load(.acquire));
        try std.testing.expectEqual(@as(u64, 0), ring.consumed.load(.acquire));
        const source = try service.renderSource(stream);
        try std.testing.expectEqualDeep(stream, try service.handleForSource(source));
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = ch.mono, .layers = &.{.{ .owner = &self.owner, .layout = ch.mono, .generation = 1, .stream = source, .required = true, .initial_state = .real, .authored = .{ .layer_id = 500 } }} }, ch.mono, 48000);
        const graph = try control.prepareBusGraph(a, .{ .buses = &.{ .{ .id = 1, .layout = ch.mono }, .{ .id = 10, .layout = ch.mono }, .{ .id = 99, .layout = ch.mono } }, .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 99 }, .{ .id = 101, .source = 10, .destination = 99 } }, .output_bus = 99 }, .{}, .{ .music_bus = 1 });
        const binding = try layers.Binding.prepare(control, .{ .layer_id = 500, .graph = graph, .group = group, .ordinal = 0, .ingress_bus = 10, .sends = &.{.{ .id = 8001, .edge = 101 }} });
        const start = try self.submit(&.{ command(1, 0, 0, .{ .graph_install = .{ .graph = graph } }), command(1, 1, 0, .{ .group_start = .{ .group = group } }), command(1, 2, 0, binding.routeCommand()) });
        self.advance(64);
        try self.success(start);
        try control.releaseSchedule(start);
        const frame = try control.earliestPlanFrame();
        try std.testing.expect(frame + 18 <= ring.produced.load(.acquire));
        const anchor = try control.graphProgramAnchor(group, frame, 1, 1, null);
        const payload = (try binding.prepareSourceClock(control, a, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, .{ .anchor = anchor, .duration = .{ .frames = 17 } })).?;
        const program = payload.graph_source_program.program;
        const block = try self.submit(&.{command(2, 0, frame, payload)});
        self.advance(frame);
        try std.testing.expectEqual(frame, ring.consumed.load(.acquire));
        try std.testing.expectEqual(frame, (try control.musicVoiceObservation(group)).layers[0].sample_reads);
        var oracle: [18]f32 = undefined;
        try oracleWindow(fixtures.cases[0].encoded, frame, &oracle);
        for (oracle, 0..) |raw, k| {
            var output: [1]f32 = undefined;
            renderer.render(&output, 1, 1);
            // Independent sequential Opus PCM and the original gain oracle.
            // The mono graph's zero-initialized sum canonicalizes signed zero.
            const expected: f32 = @as(f32, 0) + raw * mix(1, 0, k, 17);
            try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(output[0])));
            try std.testing.expectEqual(frame + k + 1, ring.consumed.load(.acquire));
            const observed = try control.musicVoiceObservation(group);
            try std.testing.expectEqual(frame + k + 1, observed.layers[0].sample_reads);
            try std.testing.expectEqual(frame + k + 1, observed.cursor);
            try std.testing.expectEqual(rt.virtual_voice.State.real, observed.layers[0].state);
            if (k < 17) try std.testing.expect((try control.graphProgramResult(program)) == null);
        }
        const result = (try control.graphProgramResult(program)).?;
        try std.testing.expectEqual(gc.Reason.completed, result.reason);
        try std.testing.expectEqual(frame + 17, result.frame);
        try std.testing.expectEqual(frame + 18, result.release_frontier);
        try std.testing.expectEqual(@as(u64, 17), result.elapsed_source_frames);
        try std.testing.expectEqual(@as(u32, 0), result.value_bits[0]);
        try self.success(block);
        try control.releaseSchedule(block);
        try control.releaseGraphSourceProgram(program);
    }

    fn close(self: *PrefilledRig) !void {
        if (self.control) |control| {
            if (self.renderer_ready) {
                try control.submitShutdown();
                _ = try control.controlTick(rt.max_control_drain);
                self.advance(self.renderer.?.renderFrame() + 128);
                _ = try control.controlTick(rt.max_control_drain);
            }
            if (self.stream) |stream| {
                const service = self.service.?;
                try service.cancel(stream);
                while (try service.workerOne() != null) _ = try control.controlTick(rt.max_control_drain);
                _ = try control.controlTick(rt.max_control_drain);
            }
            // Control releases scheduler, graph, group and visibility leases
            // and detaches before Service can close its decoder/ring/asset.
            try control.destroy();
            a.destroy(control);
            self.control = null;
        }
        if (self.renderer) |renderer| {
            a.destroy(renderer);
            self.renderer = null;
            self.renderer_ready = false;
        }
        if (self.service) |service| {
            if (self.stream) |stream| {
                try service.close(stream);
                self.stream = null;
            }
            try service.destroy();
            self.service = null;
        }
        self.owner.retire();
        try std.testing.expect(self.owner.canDestroy());
    }
};

pub fn realStreamingSharedFrameCase(comptime mix: fn (f32, f32, u64, u64) f32) !void {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var memory: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&memory, &index);
    defer media.retire();
    var rig: PrefilledRig = .{};
    // Preserve the setup/assertion error if teardown also detects a problem.
    // No catch-unreachable panic can replace the test's original failure.
    errdefer rig.close() catch |err| std.debug.print("real streaming fixture cleanup: {s}\n", .{@errorName(err)});
    try rig.check(&media, mix);
    try rig.close();
    media.retire();
    try std.testing.expect(media.canDestroy());
}

pub fn pendingReplacementCase(successor: bool) !void {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var memory: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&memory, &index);
    defer media.retire();
    var rig = try Rig.init(&media);
    defer rig.close() catch unreachable;
    var prior: ?gc.Handle = null;
    if (successor) {
        const at = try rig.control.earliestPlanFrame();
        const installed = try rig.prepare(at, 4096, 0.5, null);
        prior = installed.graph_source_program.program;
        _ = try rig.submit(&.{command(2, 0, at, installed)});
        rig.advance(at + 1);
        try std.testing.expect((try rig.control.graphProgramResult(prior.?)) == null);
    }
    const before = try rig.control.musicVoiceObservation(rig.group);
    const initial_source = try rig.service.renderSource(rig.initial);
    const realization = try rig.realize(&media);
    const replacement_source = try rig.service.renderSource(realization.stream);
    try std.testing.expect(!sameIdentity(initial_source.identity, replacement_source.identity));
    try std.testing.expect(initial_source.identity.stream_generation != replacement_source.identity.stream_generation);
    // Both the descriptor and scheduler block exist before source replacement.
    const install_at = realization.ticket.realize_frame + 16;
    const pending = try rig.prepare(install_at, 4, 0, prior);
    const pending_handle = pending.graph_source_program.program;
    const pending_block = try rig.submit(&.{command(3, 0, install_at, pending)});
    const edit = try rig.control.prepareMusicRealize(realization, 1, 1);
    const replacement_block = try rig.submit(&.{command(4, 0, realization.ticket.realize_frame, .{ .group_layer = .{ .group = rig.group, .change = edit } })});
    rig.advance(realization.ticket.realize_frame + 1);
    try rig.success(replacement_block);
    const replaced = try rig.control.musicVoiceObservation(rig.group);
    const held = try rig.scalar();
    try std.testing.expectEqual(before.mutation_epoch, replaced.mutation_epoch);
    try std.testing.expectEqual(replacement_source.identity.stream_generation, replaced.layers[0].stream_generation);
    try std.testing.expectEqual(@as(u64, 1), replaced.layers[0].sample_reads);
    if (prior) |handle| try std.testing.expectEqual(gc.Reason.source_replaced, (try rig.control.graphProgramResult(handle)).?.reason);
    // New preparation on the replacement is explicitly unsupported until a
    // retained new-source handoff exists. Reject before producer allocation.
    const usage_before = (try rig.control.graphProgramUsage()).?;
    const fresh_frame = try rig.control.earliestPlanFrame();
    const fresh_anchor = try rig.control.graphProgramAnchor(rig.group, fresh_frame, 1, 1, null);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.UnsupportedGraphSourceHandoff, rig.binding.prepareSourceClock(rig.control, failing.allocator(), .{ .channel_trim = &.{.{ .channel = 0, .gain = 0.75 }} }, .{ .anchor = fresh_anchor, .duration = .{ .frames = 4 } }));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try std.testing.expectEqualDeep(usage_before, (try rig.control.graphProgramUsage()).?);
    rig.advance(install_at);
    var output: [9]f32 = undefined;
    rig.renderer.render(&output, output.len, 1);
    const after = try rig.control.musicVoiceObservation(rig.group);
    const result = (try rig.control.scheduleResult(pending_block)).?;
    const before_ack = try rig.control.graphProgramResult(pending_handle);
    const graph_value = try rig.scalar();
    var oracle: [9]f32 = undefined;
    try oracleWindow(fixtures.cases[0].encoded, realization.ticket.cursor + 16, &oracle);
    var expected: [9]f32 = undefined;
    var changed_pcm = false;
    for (oracle, output, &expected) |raw, actual, *want| {
        want.* = raw * held;
        if (@abs(actual - want.*) > 0.0002) changed_pcm = true;
    }
    const ring = try rig.service.ringFor(realization.stream);
    std.debug.print("SOURCE_CLOCK_PENDING_REPLACEMENT successor={any} old_handle={any} new_handle={any} old_identity={any} new_identity={any}\n", .{ successor, rig.initial, realization.stream, initial_source.identity, replacement_source.identity });
    std.debug.print("SOURCE_CLOCK_PENDING_REPLACEMENT replace_frame={d} install_frame={d} epoch_before={d} epoch_after={d} held={d} graph_after={d} receipt={any} terminal_reason={any} reads={d} consumed={d} cursor={d} loop_epoch={d}\n", .{ realization.ticket.realize_frame, install_at, before.mutation_epoch, after.mutation_epoch, held, graph_value, result.receipts[0], if (before_ack) |t| @as(?gc.Reason, t.reason) else null, after.layers[0].sample_reads, ring.consumed.load(.acquire), after.cursor, after.loop_epoch });
    std.debug.print("SOURCE_CLOCK_PENDING_REPLACEMENT expected_held_pcm={any} actual_pcm={any} changed_pcm={any}\n", .{ expected, output, changed_pcm });
    try std.testing.expectEqual(@as(u64, 25), ring.consumed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 25), after.layers[0].sample_reads);
    // First decisive invariant: old pending work cannot install across a new
    // stream incarnation without an explicit source-ownership transfer.
    try std.testing.expect(result.receipts[0].result != .success);
    try std.testing.expectEqual(scheduler.trace.Reason.stale_epoch, result.receipts[0].reason);
    try std.testing.expectEqual(@as(u32, @bitCast(held)), @as(u32, @bitCast(graph_value)));
    for (expected, output) |want, actual| try std.testing.expectApproxEqAbs(want, actual, @as(f32, 0.0002));
    // A rejected installation has no Render bridge. The explicit Control
    // acknowledgement reconciles its terminal result and command-only leases.
    // Keep decisive receipt/PCM assertions before releasing their backing block.
    try rig.control.releaseSchedule(pending_block);
    const terminal = try rig.control.graphProgramResult(pending_handle);
    try std.testing.expect(terminal != null);
    try std.testing.expectEqual(gc.Reason.install_rejected, terminal.?.reason);
    try std.testing.expectEqual(@as(u8, 0), terminal.?.count);
}

/// Both a Control rejection and a whole-phase Render rejection must leave the
/// original source eligible. A proposed replacement is not an executed switch.
pub fn failedReplacementCase(execute: bool) !void {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var memory: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&memory, &index);
    defer media.retire();
    var rig = try Rig.init(&media);
    defer rig.close() catch unreachable;
    const before = try rig.control.musicVoiceObservation(rig.group);
    const realization = try rig.realize(&media);
    const edit = try rig.control.prepareMusicRealize(realization, 1, 1);
    if (execute) {
        var replacement = command(2, 0, realization.ticket.realize_frame, .{ .group_layer = .{ .group = rig.group, .change = edit } });
        var gain = command(2, 0, realization.ticket.realize_frame, .{ .group_gain = .{ .group = rig.group, .gain = 0.25, .ramp_frames = 0 } });
        replacement.ordinal = 0;
        gain.ordinal = 1;
        gain.identity.command_id = 2;
        // The existing atomic phase contract forbids a second same-group
        // mutation alongside source replacement; neither operation can commit.
        const rejected = try rig.submit(&.{ replacement, gain });
        rig.advance(realization.ticket.realize_frame + 1);
        const result = (try rig.control.scheduleResult(rejected)).?;
        for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.invalid_state, receipt.reason);
        try rig.control.releaseSchedule(rejected);
    } else {
        const wrong_frame = realization.ticket.realize_frame + 1;
        try std.testing.expectError(error.InvalidState, rig.control.prepareSchedule(wrong_frame, wrong_frame + 1, &.{command(2, 0, wrong_frame, .{ .group_layer = .{ .group = rig.group, .change = edit } })}));
    }
    const unchanged = try rig.control.musicVoiceObservation(rig.group);
    try std.testing.expectEqual(before.layers[0].stream_generation, unchanged.layers[0].stream_generation);
    try std.testing.expectEqual(before.mutation_epoch, unchanged.mutation_epoch);
    try std.testing.expectEqual(rt.virtual_voice.State.virtual, unchanged.layers[0].state);
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 1))), @as(u32, @bitCast(unchanged.gain)));
    const at = try rig.control.earliestPlanFrame();
    const valid = try rig.prepare(at, 4, 0.5, null);
    const block = try rig.submit(&.{command(3, 0, at, valid)});
    rig.advance(at + 5);
    try rig.success(block);
    const terminal = (try rig.control.graphProgramResult(valid.graph_source_program.program)).?;
    try std.testing.expectEqual(gc.Reason.completed, terminal.reason);
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 0.5))), terminal.value_bits[0]);
    try std.testing.expectEqual(@as(u64, 0), (try rig.service.ringFor(realization.stream)).consumed.load(.acquire));
}

pub fn replacementAbaCase() !void {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var memory: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&memory, &index);
    defer media.retire();
    var rig = try Rig.init(&media);
    defer rig.close() catch unreachable;
    const original = try rig.control.musicVoiceObservation(rig.group);
    const realization = try rig.realize(&media);
    const edit = try rig.control.prepareMusicRealize(realization, 1, 1);
    const replacement = try rig.submit(&.{command(2, 0, realization.ticket.realize_frame, .{ .group_layer = .{ .group = rig.group, .change = edit } })});
    rig.advance(realization.ticket.realize_frame + 1);
    try rig.success(replacement);
    try rig.control.releaseSchedule(replacement); // Settle the executed layer change.
    const virtual_at = try rig.control.earliestPlanFrame();
    const virtual = try rig.control.prepareMusicLayerState(rig.group, 0, .virtual, virtual_at);
    const block = try rig.submit(&.{command(3, 0, virtual_at, .{ .group_layer = .{ .group = rig.group, .change = virtual } })});
    rig.advance(virtual_at + 9);
    try rig.success(block);
    try rig.control.releaseSchedule(block);
    const cleared = try rig.control.musicVoiceObservation(rig.group);
    try std.testing.expectEqual(rt.virtual_voice.State.virtual, cleared.layers[0].state);
    try std.testing.expectEqual(original.layers[0].stream_generation, cleared.layers[0].stream_generation);
    try std.testing.expectEqual(original.mutation_epoch, cleared.mutation_epoch);
    const at = try rig.control.earliestPlanFrame();
    try std.testing.expectError(error.UnsupportedGraphSourceHandoff, rig.prepare(at, 4, 0.5, null));
    try std.testing.expect((try rig.control.graphProgramUsage()) == null);
}

pub fn lateBindAfterReplacementCase() !void {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var memory: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&memory, &index);
    defer media.retire();
    var rig = try Rig.init(&media);
    defer rig.close() catch unreachable;
    const realization = try rig.realize(&media);
    const install_at = realization.ticket.realize_frame + 512;
    const unbound = try rig.prepare(install_at, 4, 0, null);
    const edit = try rig.control.prepareMusicRealize(realization, 1, 1);
    const block = try rig.submit(&.{command(2, 0, realization.ticket.realize_frame, .{ .group_layer = .{ .group = rig.group, .change = edit } })});
    rig.advance(realization.ticket.realize_frame + 1);
    try rig.success(block);
    const usage = (try rig.control.graphProgramUsage()).?;
    try std.testing.expectError(error.UnsupportedGraphSourceHandoff, rig.control.prepareSchedule(install_at, install_at + 1, &.{command(3, 0, install_at, unbound)}));
    try std.testing.expectEqualDeep(usage, (try rig.control.graphProgramUsage()).?);
    try rig.control.releaseGraphSourceProgram(unbound.graph_source_program.program);
}
