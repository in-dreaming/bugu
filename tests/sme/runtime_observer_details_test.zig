//! Actual Control-owned value acquisition; no transport or GUI qualification.
const std = @import("std");
const music = @import("music");
const fixture = @import("sme-runtime-v1-fixture");
const d = music.RuntimeObserverDetailsV3;
const t = std.testing;
test "debug details acquire actual runtime facts without changing canonical history" {
    const run = try fixture.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    const out = try t.allocator.create(d.Details);
    defer t.allocator.destroy(out);
    try run.owner.debugDetailsV3(out);
    try t.expectEqual(run.owner.config.context, out.context);
    try t.expect(out.transport == null);
    try t.expectEqual(@as(u16, 0), out.generations.count);
    try t.expectEqual(.unavailable, out.buses.availability);
    try t.expect(!out.fenced_snapshot);
    try run.load();
    _ = try run.start();
    const pcm = try run.render(64);
    t.allocator.free(pcm);
    const input_count = run.owner.input_count;
    const schedule_count = run.owner.observation_count;
    try run.owner.debugDetailsV3(out);
    try t.expectEqual(input_count, run.owner.input_count);
    try t.expectEqual(schedule_count, run.owner.observation_count);
    try t.expect(out.transport != null);
    try t.expect(out.generations.count > 0);
    try t.expect(out.groups.count > 0);
    const group = out.group_values[0].?;
    const acquired = try run.control.musicVoiceObservation(.{ .index = group.index, .generation = group.incarnation });
    try t.expectEqual(acquired.frame, group.frame);
    try t.expectEqual(acquired.cursor, group.cursor);
    try t.expectEqual(@as(u32, @bitCast(acquired.gain)), group.gain_bits);
    try t.expectEqual(acquired.layer_count, group.layer_count);
    for (acquired.layers[0..acquired.layer_count], 0..) |layer, i| {
        try t.expectEqual(@as(u32, @bitCast(layer.gain)), group.layers[i].?.gain_bits);
        try t.expectEqual(layer.sample_reads, group.layers[i].?.sample_reads);
    }
    const transport = out.transport.?;
    const position = try run.owner.generation.?.transport.position(transport.frame);
    try t.expectEqual(position.tick, transport.tick);
    try t.expectEqual(position.bar, transport.bar);
    try t.expectEqual(position.beat, transport.beat);
    const sequence = run.control.music_observation_sequence.load(.acquire);
    {
        run.control.music_observation_sequence.store(sequence | 1, .release);
        defer run.control.music_observation_sequence.store(sequence, .release);
        try run.owner.debugDetailsV3(out);
        try t.expectEqual(.partial, out.groups.availability);
        try t.expect(out.groups.unavailable_count > 0);
        try t.expectEqual(@as(u16, 0), out.groups.count);
    }
    const retained_context = out.context;
    run.owner.control_guard.store(true, .release);
    try t.expectError(error.ConcurrentControl, run.owner.debugDetailsV3(out));
    run.owner.control_guard.store(false, .release);
    try t.expectEqual(retained_context, out.context);
    run.control.control_active.store(true, .release);
    try t.expectError(error.ConcurrentControl, run.owner.debugDetailsV3(out));
    run.control.control_active.store(false, .release);
    try t.expectEqual(retained_context, out.context);
}

test "debug details preserve acquired bus detector and cached streaming facts" {
    const f = @import("sme-runtime-provider-drain-fixture");
    var built = try f.build(.{ .streaming = true });
    defer built.deinit();
    const host = try f.Host.create();
    var provider = try f.Provider.init(host, built.bytes);
    defer {
        host.dispose();
        provider.deinit();
    }
    const load = try host.owner.loadBankWithSources(built.bytes, provider.api());
    try host.completeLoad(load);
    const ticket = try host.owner.start(host.bank_ref.?, f.base.state_calm);
    var terminal: ?f.Terminal = null;
    for (0..80) |_| {
        for (0..4) |_| _ = try host.owner.workerOneV1();
        try host.pump();
        terminal = try host.terminal(ticket);
        if (terminal != null) break;
        try host.advance(64);
    }
    try t.expect(terminal != null and terminal.? == .executed);
    try host.advance(64);
    try host.pump();
    const out = try t.allocator.create(d.Details);
    defer t.allocator.destroy(out);
    const reads = provider.reads;
    const inputs = host.owner.input_count;
    const schedules = host.owner.observation_count;
    try host.owner.debugDetailsV3(out);
    try t.expectEqual(reads, provider.reads);
    try t.expectEqual(inputs, host.owner.input_count);
    try t.expectEqual(schedules, host.owner.observation_count);
    try t.expectEqual(.available, out.buses.availability);
    try t.expect(out.buses.count > 0);
    const graph = host.owner.policy_storage.?.graph.?.handle;
    var detectors: usize = 0;
    for (out.bus_values[0..out.buses.count]) |entry| {
        const actual = try host.control.busObservation(graph, entry.?.bus_id);
        try t.expectEqual(actual.frame, entry.?.frame);
        try t.expectEqualDeep(d.Meter.copy(actual.partial), entry.?.partial);
        try t.expectEqualDeep(d.Meter.copy(actual.completed), entry.?.completed);
        if (actual.compressor) |compressor| {
            detectors += 1;
            try t.expectEqual(@as(u32, @bitCast(compressor.detector.rms)), entry.?.detector.?.rms_bits);
            try t.expectEqualDeep(d.Meter.copy(compressor.detector.meter), entry.?.detector.?.partial);
        } else try t.expect(entry.?.detector == null);
    }
    try t.expect(detectors > 0);
    try t.expect(out.streams.count > 0);
    const ready = host.owner.generation.?.readiness.?;
    try t.expectEqual(ready.count, out.streams.count);
    for (ready.observations[0..ready.count], out.stream_values[0..out.streams.count]) |actual, entry| {
        try t.expectEqualDeep(actual.position, entry.?.position);
        try t.expectEqualDeep(actual.payload.readiness_snapshot, entry.?.observation);
    }
    try host.finish();
}

const observer = music.RuntimeObserverV1;
const bridge = music.RuntimeDebugBridgeV1;
const Sampler = struct {
    count: u64 = 0,
    fn sample(raw: *anyopaque, output: *d.Details) d.SampleState {
        const self: *Sampler = @ptrCast(@alignCast(raw));
        self.count += 1;
        @memset(std.mem.asBytes(output), 0);
        output.version = d.version;
        output.context = self.count;
        return .sampled;
    }
    fn binding(self: *Sampler) observer.Storage.DetailSampler {
        return .{ .context = self, .sample = sample };
    }
};
test "details default storage and V1 attachment never invoke sampler" {
    const storage = try observer.Storage.create(t.allocator, observer.Storage.requiredBytes());
    defer storage.destroy() catch unreachable;
    try t.expect(storage.detail_cells == null);
    try t.expectError(error.DetailsUnavailable, storage.attachWithDetails(1, 0, 0));
    const handle = try storage.attach(1, 0, 0);
    var sampler: Sampler = .{};
    const status: music.MusicRuntimeStatusV1 = .{ .context = 1, .kind = .debug, .state = .ready, .bank = null, .bank_content_hash = @splat(0), .committed_state = @enumFromInt(0), .committed_segment = @enumFromInt(0), .render_frame = 0, .transport_epoch = 0, .pending = false, .outstanding_sample_leases = 0, .observation_sequence = 0, .complete = false, .dropped_observations = 0 };
    storage.publishWithDetails(status, .subscribed, null, sampler.binding());
    try t.expectEqual(@as(u64, 0), sampler.count);
    storage.close(status, .detached);
    try storage.releaseReader(handle);
    const allocated = try observer.Storage.createWithDetails(t.allocator, observer.Storage.requiredBytesWithDetails());
    defer allocated.destroy() catch unreachable;
    const ordinary = try allocated.attach(1, 0, 0);
    allocated.publishWithDetails(status, .subscribed, null, sampler.binding());
    try t.expectEqual(@as(u64, 0), sampler.count);
    allocated.close(status, .detached);
    try allocated.releaseReader(ordinary);
}
test "sidecar follows same SPSC cell sequence with overflow and unsampled closure" {
    const storage = try observer.Storage.createWithDetails(t.allocator, observer.Storage.requiredBytesWithDetails());
    defer storage.destroy() catch unreachable;
    const handle = try storage.attachWithDetails(1, 0, 0);
    const frame = try t.allocator.create(observer.Frame);
    defer t.allocator.destroy(frame);
    const snapshot = try t.allocator.create(d.Details);
    defer t.allocator.destroy(snapshot);
    var publication: d.Publication = undefined;
    var sampler: Sampler = .{};
    const status: music.MusicRuntimeStatusV1 = .{ .context = 1, .kind = .debug, .state = .ready, .bank = null, .bank_content_hash = @splat(0), .committed_state = @enumFromInt(0), .committed_segment = @enumFromInt(0), .render_frame = 0, .transport_epoch = 0, .pending = false, .outstanding_sample_leases = 0, .observation_sequence = 0, .complete = false, .dropped_observations = 0 };
    for (0..4) |_| storage.publishWithDetails(status, .control_tick, 1, sampler.binding());
    try t.expectEqual(@as(u64, 3), sampler.count);
    try t.expect((try storage.pollWithDetails(handle, frame, &publication, snapshot)) == .frame);
    try t.expectEqual(@as(u64, 1), publication.sequence);
    try t.expectEqual(@as(u64, 1), snapshot.context);
    storage.publishWithDetails(status, .control_tick, 2, sampler.binding());
    for ([_]u64{ 2, 3, 5 }, [_]u64{ 2, 3, 4 }) |sequence, sampled| {
        try t.expect((try storage.pollWithDetails(handle, frame, &publication, snapshot)) == .frame);
        try t.expectEqual(sequence, frame.header.sequence);
        try t.expectEqual(sequence, publication.sequence);
        try t.expectEqualDeep(frame.header.subscription, publication.subscription);
        try t.expectEqual(sampled, snapshot.context);
        try t.expectEqual(.sampled, publication.sample_state);
    }
    try t.expectEqual(@as(u64, 1), frame.header.loss.dropped_publications);
    snapshot.context = 999;
    storage.close(status, .detached);
    try t.expect((try storage.pollWithDetails(handle, frame, &publication, snapshot)) == .frame);
    try t.expectEqual(.not_sampled, publication.sample_state);
    try t.expectEqual(frame.header.sequence, publication.sequence);
    try t.expectEqual(@as(u64, 999), snapshot.context);
    try t.expect((try storage.pollWithDetails(handle, frame, &publication, snapshot)) == .closed);
    try storage.releaseReader(handle);
}
test "actual V3 subscription refuses busy owner unchanged and publishes paired terminal metadata" {
    const run = try fixture.Run.create(.{ .control_driver = .integrated });
    var live = true;
    defer if (live) run.finish() catch unreachable;
    const host = try bridge.Host.createWithDetails(t.allocator, try bridge.Host.requiredBytesWithDetails());
    defer host.destroy() catch unreachable;
    host.details.?.context = 999;
    {
        run.control.control_active.store(true, .release);
        defer run.control.control_active.store(false, .release);
        try t.expectError(error.ConcurrentControl, run.owner.subscribeObserverV3(host.storage));
        try t.expect(run.owner.observer_handle == null and !host.storage.usage().publisher_attached);
        try t.expectEqual(@as(u64, 999), host.details.?.context);
    }
    const handle = try run.owner.subscribeObserverV3(host.storage);
    try host.adopt(handle);
    try t.expect((try host.pollV2()) == .frame);
    try t.expectEqual(.sampled, host.details_publication.?.sample_state);
    try t.expectEqual(run.owner.config.context, host.details.?.context);
    try run.load();
    var samples: usize = 0;
    while ((try host.pollV2()) == .frame) {
        try t.expectEqual(host.frame.header.sequence, host.details_publication.?.sequence);
        try t.expectEqual(.sampled, host.details_publication.?.sample_state);
        try t.expectEqual(run.owner.config.context, host.details.?.context);
        samples += 1;
    }
    try t.expect(samples > 0);
    _ = try run.start();
    while ((try host.pollV2()) == .frame) {}
    try run.pump();
    try t.expect((try host.pollV2()) == .frame);
    try t.expectEqual(.control_tick, host.frame.header.operation);
    try t.expectEqual(.sampled, host.details_publication.?.sample_state);
    try t.expectEqual(host.frame.header.control_tick.?, host.details.?.control_tick);
    try t.expect(host.details.?.groups.count > 0);
    // Drain and detach before destroy to observe exact terminal paired metadata.
    try run.owner.detachObserverV1(handle);
    try t.expect((try host.pollV2()) == .frame);
    try t.expectEqual(.not_sampled, host.details_publication.?.sample_state);
    try run.finish();
    live = false;
    try t.expect((try host.pollV2()) == .closed);
    try t.expectEqual(.detached, host.footer.?.reason);
}

test "V3 selector history is actual owned immutable state without canonical side effects" {
    const helper = @import("debug_selector_fixture.zig");
    const run = try fixture.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try helper.loadHistory(run);
    _ = try run.start();
    try helper.transition(run, fixture.source.state_active);
    const out = try t.allocator.create(d.Details);
    defer t.allocator.destroy(out);
    const inputs = run.owner.input_count;
    const schedules = run.owner.observation_count;
    try run.owner.debugDetailsV3(out);
    try t.expectEqual(inputs, run.owner.input_count);
    try t.expectEqual(schedules, run.owner.observation_count);
    try t.expectEqual(.available, out.selectors.availability);
    try t.expectEqual(@as(u16, 2), out.selectors.count);
    const actual = run.owner.generation.?.director.?.selectors[1];
    const saved = out.selector_values[1].?;
    try t.expect(actual.history_len > 0);
    try t.expectEqual(actual.stable_id, saved.stable_id);
    try t.expectEqual(actual.epoch, saved.epoch);
    try t.expectEqual(actual.revision, saved.revision);
    try t.expectEqual(actual.history_len, saved.history_len);
    for (actual.history[0..actual.history_len], 0..) |id, h| try t.expectEqual(id, saved.history[h].?);
    for (saved.history[saved.history_len..]) |id| try t.expect(id == null);
    try helper.transition(run, fixture.source.state_calm);
    const before_attempt = run.owner.generation.?.director.?.selectors[1];
    const frame_before = run.renderer.renderFrame();
    _ = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = fixture.source.state_active } });
    try run.pump(); // Real choice/plan, deliberately no Render commit yet.
    const attempt = try t.allocator.create(d.Details);
    defer t.allocator.destroy(attempt);
    try run.owner.debugDetailsV3(attempt);
    const attempted = attempt.selector_values[1].?;
    try t.expectEqual(frame_before, run.renderer.renderFrame());
    try t.expect(run.owner.pending != null);
    try t.expect(attempted.epoch > before_attempt.epoch);
    try t.expectEqual(before_attempt.revision, attempted.revision);
    try t.expectEqual(before_attempt.history_len, attempted.history_len);
    for (before_attempt.history[0..before_attempt.history_len], 0..) |id, h| try t.expectEqual(id, attempted.history[h].?);
    try helper.finishTransition(run, fixture.source.state_active);
    // Third committed active entry exceeds the genuine authored capacity2.
    try helper.transition(run, fixture.source.state_calm);
    try helper.transition(run, fixture.source.state_active);
    try run.owner.debugDetailsV3(attempt);
    const wrapped = attempt.selector_values[1].?;
    try t.expectEqual(@as(u16, 2), wrapped.capacity);
    try t.expectEqual(@as(u16, 2), wrapped.history_len);
    try t.expect(wrapped.revision >= 3);
    try t.expectEqualDeep(saved, out.selector_values[1].?);
    const before_reload_generation = wrapped.generation;
    try helper.reloadHistory(run);
    try run.owner.debugDetailsV3(attempt);
    const reloaded = attempt.selector_values[1].?;
    try t.expect(reloaded.generation > before_reload_generation);
    try t.expectEqual(run.bank.?.asset_generation, reloaded.generation);
    try t.expectEqual(wrapped.history_len, reloaded.history_len);
    try t.expectEqualDeep(wrapped.history, reloaded.history);
    try t.expectEqualDeep(saved, out.selector_values[1].?);
    try helper.transition(run, fixture.source.state_calm);
    try helper.transition(run, fixture.source.state_active);
    try run.owner.debugDetailsV3(attempt);
    try t.expect(attempt.selector_values[1].?.revision > reloaded.revision);
    try t.expectEqual(reloaded.generation, attempt.selector_values[1].?.generation);
    try t.expectEqualDeep(saved, out.selector_values[1].?);
}

test "actual three distinct selector entries evict oldest ID and preserve exact FIFO order" {
    const helper = @import("debug_selector_fixture.zig");
    const run = try fixture.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try helper.loadDistinctHistory(run);
    _ = try run.start();
    const out = try t.allocator.create(d.Details);
    defer t.allocator.destroy(out);
    try run.owner.debugDetailsV3(out);
    try t.expectEqual(@as(u16, 1), out.selectors.count);
    const first = out.selector_values[0].?;
    try t.expectEqual(@as(u16, 1), first.history_len);
    try t.expectEqual(fixture.source.segment_calm.value(), first.history[0].?);
    try helper.transition(run, fixture.source.state_active);
    try run.owner.debugDetailsV3(out);
    const second = out.selector_values[0].?;
    try t.expectEqual(@as(u16, 2), second.history_len);
    try t.expectEqual(fixture.source.segment_calm.value(), second.history[0].?);
    try t.expectEqual(fixture.source.segment_active.value(), second.history[1].?);
    try helper.transition(run, helper.third_state);
    const inputs = run.owner.input_count;
    const schedules = run.owner.observation_count;
    try run.owner.debugDetailsV3(out);
    try t.expectEqual(inputs, run.owner.input_count);
    try t.expectEqual(schedules, run.owner.observation_count);
    const third = out.selector_values[0].?;
    try t.expectEqual(@as(u16, 2), third.capacity);
    try t.expectEqual(@as(u16, 2), third.history_len);
    try t.expectEqual(@as(u64, 3), third.revision);
    try t.expectEqual(@as(u32, 3), third.sequence_cursor);
    try t.expectEqual(fixture.source.segment_active.value(), third.history[0].?);
    try t.expectEqual(fixture.source.segment_sfx.value(), third.history[1].?);
    for (third.history[2..]) |id| try t.expect(id == null);
    try t.expectEqual(fixture.source.segment_calm.value(), first.history[0].?);
    try t.expectEqual(fixture.source.segment_calm.value(), second.history[0].?);
}

test "current target cell bounded atomic publication refuses stale busy exhausted identities" {
    const c = @import("bugu_audio").runtime.bus_runtime.debug_targets;
    if (!c.supported_target) return error.SkipZigTest;
    var cell: c.Cell = .{};
    var out: c.Snapshot = undefined;
    out.frame = 999;
    try t.expect(cell.begin(1, 1, 1) == null);
    try t.expectEqual(@as(u64, 0), cell.sequence.load(.seq_cst));
    const first = try cell.enable();
    try t.expectEqual(@as(u64, 3), first);
    try t.expectError(error.DebugTargetInUse, cell.enable());
    try t.expectError(error.DebugTargetUnavailable, cell.read(first, 1, 1, &out));
    try t.expectEqual(first, cell.begin(42, 1, 1).?);
    cell.put(0, c.pack(0.375, 0.5));
    try t.expectError(error.DebugTargetBusy, cell.read(first, 1, 1, &out));
    try t.expectEqual(@as(u64, 999), out.frame);
    cell.end();
    try cell.read(first, 1, 1, &out);
    try t.expectEqual(@as(u64, 42), out.frame);
    try t.expectEqual(c.pack(0.375, 0.5), out.values[0]);
    try t.expectError(error.DebugTargetStale, cell.read(first, 2, 1, &out));
    // Actual interleaving model: old Render writer starts before disable,
    // completes after the new enrollment; its complete old token is rejected.
    _ = cell.begin(43, 1, 1).?;
    cell.put(0, c.pack(0.25, 0.75));
    try cell.disable(first);
    const second = try cell.enable();
    try t.expectEqual(@as(u64, 5), second);
    cell.end();
    // Even a completed old publication cannot become a new enrollment sample.
    try t.expectError(error.DebugTargetStale, cell.read(second, 1, 1, &out));
    try t.expectError(error.DebugTargetStale, cell.disable(first));
    cell.sequence.store(std.math.maxInt(u64) - 1, .seq_cst);
    try t.expect(cell.begin(43, 1, 1) == null);
    try t.expectError(error.DebugTargetCounterExhausted, cell.read(second, 1, 1, &out));
    try cell.disable(second);
    cell.request_token.store(std.math.maxInt(u64) - 1, .release);
    try t.expectError(error.DebugTargetCounterExhausted, cell.enable());
    try t.expectEqual(@as(u64, 42), out.frame);
}

test "real graph current values enroll before or after load and detach without stale reuse" {
    const f = @import("sme-runtime-provider-drain-fixture");
    const cell_api = @import("bugu_audio").runtime.bus_runtime.debug_targets;
    inline for (.{ false, true }) |before_load| {
        var built = try f.build(.{});
        defer built.deinit();
        const host = try f.Host.create();
        defer host.dispose();
        const storage = try observer.Storage.createWithDetails(t.allocator, observer.Storage.requiredBytesWithDetails());
        var cleanup_handle: ?observer.Handle = null;
        defer {
            if (cleanup_handle) |attached| {
                host.owner.detachObserverV1(attached) catch unreachable;
                storage.releaseReader(attached) catch unreachable;
            }
            storage.destroy() catch unreachable;
        }
        var handle: observer.Handle = undefined;
        if (before_load) {
            handle = try host.owner.subscribeObserverV3(storage);
            cleanup_handle = handle;
        }
        try host.load(built.bytes);
        _ = try host.start();
        const graph = host.owner.policy_storage.?.graph.?.handle;
        const slot = try host.control.bus_manager.?.get(graph);
        if (!before_load) {
            try t.expectEqual(@as(u64, 0), slot.debug_current.sequence.load(.seq_cst));
            try t.expectEqual(@as(u64, 0), slot.debug_current.request_token.load(.acquire));
            const plain = try observer.Storage.create(t.allocator, observer.Storage.requiredBytes());
            defer plain.destroy() catch unreachable;
            try t.expectError(error.DetailsUnavailable, host.owner.subscribeObserverV3(plain));
            try t.expect(host.owner.observer_handle == null);
            try t.expectEqual(@as(u64, 0), slot.debug_current.request_token.load(.acquire));
            handle = try host.owner.subscribeObserverV3(storage);
            cleanup_handle = handle;
        }
        try host.advance(64);
        try host.pump();
        const out = try t.allocator.create(d.Details);
        defer t.allocator.destroy(out);
        const inputs = host.owner.input_count;
        const schedules = host.owner.observation_count;
        try host.owner.debugDetailsV3(out);
        try t.expectEqual(inputs, host.owner.input_count);
        try t.expectEqual(schedules, host.owner.observation_count);
        try t.expectEqual(.available, out.current_targets.availability);
        try t.expectEqual(slot.catalog.debug_target_count, out.current_targets.count);
        var sends: usize = 0;
        var filters: usize = 0;
        for (out.target_values[0..out.current_targets.count], slot.catalog.debug_resolved[0..slot.catalog.debug_target_count]) |optional, row| {
            const value = optional.?;
            // Render is stopped here; the test oracle alone reads the real DSP.
            const expected = switch (row.kind) {
                .send_gain => blk: {
                    sends += 1;
                    const edge = slot.graph.edges[row.index];
                    try t.expectEqual(slot.catalog.buses[row.destination_index].id, value.destination_bus.?);
                    break :blk cell_api.pack(edge.gain.current, edge.route_gain.current);
                },
                .lowpass_hz => blk: {
                    filters += 1;
                    const effect = slot.graph.effects[row.index];
                    try t.expect(value.destination_bus == null);
                    break :blk cell_api.pack(effect.state.lowpass.cutoff.current, effect.wet.current);
                },
            };
            try t.expectEqual(@as(u32, @truncate(expected)), value.raw_current_bits);
            try t.expectEqual(@as(u32, @truncate(expected >> 32)), if (value.kind == .send_gain) value.route_gain_bits.? else value.wet_bits.?);
            try t.expectEqual(graph.generation, value.graph_incarnation);
        }
        try t.expect(sends > 0 and filters > 0);
        std.debug.print("CURRENT_FIXTURE before_load={} current={d} lanes={d} unavailable={d} prepared_lanes={d} groups={d}\n", .{ before_load, out.current_targets.count, out.layer_routes.count, out.layer_routes.unavailable_count, slot.layer_lane_count, out.groups.count });
        // This ordinary MusicRuntime fixture configures no M3 layer lanes.
        try t.expectEqual(@as(u8, 0), slot.layer_lane_count);
        try t.expectEqual(@as(u16, 0), out.layer_routes.count);
        try t.expectEqual(.unavailable, out.layer_routes.availability);
        const token = slot.debug_current.request_token.load(.acquire);
        const retained = out.target_values[0].?;
        try host.owner.detachObserverV1(handle);
        try storage.releaseReader(handle);
        cleanup_handle = null;
        try t.expectEqual(token & ~@as(u64, 1), slot.debug_current.request_token.load(.acquire));
        const sequence = slot.debug_current.sequence.load(.seq_cst);
        try host.advance(64);
        try t.expectEqual(sequence, slot.debug_current.sequence.load(.seq_cst));
        handle = try host.owner.subscribeObserverV3(storage);
        cleanup_handle = handle;
        try host.owner.debugDetailsV3(out);
        try t.expectEqual(.partial, out.current_targets.availability);
        try t.expectEqual(@as(u16, 0), out.current_targets.count);
        try host.advance(64);
        try host.owner.debugDetailsV3(out);
        try t.expectEqual(.available, out.current_targets.availability);
        try t.expect(out.target_values[0].?.request_token > retained.request_token);
        if (!before_load) {
            try host.owner.detachObserverV1(handle);
            try storage.releaseReader(handle);
            cleanup_handle = null;
        }
        try host.finish();
        // In the before-load case destruction closes the still attached observer
        // AFTER Manager teardown. Only the copied handle/storage remain alive.
        if (before_load) {
            cleanup_handle = null;
            try t.expect(!storage.publisher_attached.load(.acquire));
            try storage.releaseReader(handle);
        }
        try t.expect(host.control.bus_manager == null);
    }
}

test "real Manager graph retirement and slot reuse reject old graph enrollment" {
    const br = @import("bugu_audio").runtime.bus_runtime;
    const manager = try br.Manager.create(t.allocator);
    defer manager.deinit() catch unreachable;
    const desc: br.bg.BusGraphDesc = .{ .buses = &.{.{ .id = 1, .layout = br.ch.mono }}, .audio_edges = &.{}, .output_bus = 1 };
    const first = try manager.prepareGraph(desc, .{}, .{ .music_bus = 1 });
    const old_token = try manager.enableDebugTargets(first);
    manager.publish(first, 10);
    var sample: br.debug_targets.Snapshot = undefined;
    try manager.observeDebugTargets(first, old_token, &sample);
    try manager.releaseGraph(first);
    const next = try manager.prepareGraph(desc, .{}, .{ .music_bus = 1 });
    defer manager.releaseGraph(next) catch unreachable;
    try t.expectEqual(first.index, next.index);
    try t.expect(first.generation != next.generation);
    const token = try manager.enableDebugTargets(next);
    manager.publish(next, 20);
    try t.expectError(error.StaleGraph, manager.observeDebugTargets(first, old_token, &sample));
    try t.expectEqual(@as(u64, 10), sample.frame);
    try manager.observeDebugTargets(next, token, &sample);
    try t.expectEqual(@as(u64, 20), sample.frame);
}
