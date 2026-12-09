//! Public source-aware reload: real four-stem Opus Worker supply, one shared
//! Service, exact Render gate receipts, and independent decoded stereo PCM.
const std = @import("std");
const f = @import("sme-stream-reload-fixture");
const music = f.music;
const t = std.testing;
const a = t.allocator;

fn expectedBoundary(start: u64, control_frame: u64) u64 {
    // Independent arithmetic using only initial executed start and the public
    // scheduler constants; never Clock.strictNext/barAt/planningFrontier.
    const p = f.rt.scheduler.default_profile;
    const earliest = control_frame + p.min_plan_lead_frames + p.late_race_budget_frames;
    var target = start + ((control_frame - start) / f.bar_frames + 1) * f.bar_frames;
    while (target < earliest) target += f.bar_frames;
    return target;
}
fn expectPending(rig: *f.Rig, ticket: music.MusicRequestTicketV1, old: music.MusicBankRefV1) !void {
    try t.expectEqual(.pending, try rig.run.owner.pollReloadV1(ticket));
    try t.expectEqual(old, (try rig.run.owner.snapshotV1()).bank.?);
}
fn expectCandidate(rig: *f.Rig, ticket: music.MusicRequestTicketV1, cursor: u64, loop_epoch: u64, epoch: u64, ready: bool) !void {
    const candidate = rig.run.owner.reload.candidate.?;
    const bindings = candidate.requestBindings(ticket.request_id);
    try t.expectEqual(@as(usize, f.stem_count), bindings.len);
    const old = rig.run.owner.generation.?;
    for (bindings) |binding| {
        try t.expectEqual(f.segment_id, binding.segment);
        try t.expectEqual(cursor, binding.source_cursor);
        const source = try candidate.sourceFor(ticket.request_id, binding.layer);
        try t.expectEqual(candidate.runtime_generation, source.identity.asset_generation);
        try t.expectEqual(epoch, source.identity.transport_epoch);
        try t.expectEqual(cursor, source.identity.start_cursor);
        try t.expectEqual(loop_epoch, source.identity.start_loop_epoch);
        try t.expectEqual(binding.sound, source.identity.asset);
        try t.expectEqual(ready, source.ready(cursor, loop_epoch));
        try t.expectEqual(@as(u64, 0), source.ring.consumed.load(.acquire));
        for (old.windows) |entry| if (entry) |window| {
            const previous = try old.service.?.renderSource(window.binding.handle);
            try t.expect(source.ring != previous.ring);
            try t.expect(source.identity.stream_generation != previous.identity.stream_generation);
        };
    }
}
fn prepare(rig: *f.Rig, ticket: music.MusicRequestTicketV1, provider: *f.ObservedProvider, fixed_frame: u64, cursor: u64, loop_epoch: u64, oracle: *const f.Oracle) !void {
    const old = rig.run.bank.?;
    const epoch = (try rig.run.owner.snapshotV1()).transport_epoch + 1;
    // Serialized acceptance freezes the coordinate before any candidate I/O.
    try rig.run.pump();
    try t.expectEqual(fixed_frame, expectedBoundary(rig.start_frame, rig.run.owner.control_frame));
    try t.expectEqual(fixed_frame, rig.run.owner.live_reload.?.frozen_frame);
    try t.expectEqual(@as(usize, 0), provider.actual.counts.binds);
    try expectPending(rig, ticket, old);
    // First Worker validates actual bank bytes; Control alone then authorizes
    // the fresh runtime identity and provider custody.
    try t.expect(try rig.workerOne());
    try rig.run.pump();
    try t.expectEqual(@as(usize, 0), provider.actual.counts.binds);
    try t.expect(try rig.workerOne());
    try rig.run.pump();
    try t.expectEqual(@as(usize, 1), provider.actual.counts.binds);
    try t.expectEqual(@as(usize, f.resource_count), provider.actual.counts.live);
    try expectCandidate(rig, ticket, cursor, loop_epoch, epoch, false);
    try expectPending(rig, ticket, old);
    // Real decodes complete, but no Control publication has been accepted.
    try rig.workers();
    try expectCandidate(rig, ticket, cursor, loop_epoch, epoch, false);
    try t.expect(rig.run.owner.live_reload.?.lower == null);
    // Control accepts the four real completions. Render has not yet applied
    // their visibility gate, so Worker completion still cannot install B.
    try rig.run.pump();
    try expectCandidate(rig, ticket, cursor, loop_epoch, epoch, false);
    try t.expect(rig.run.owner.live_reload.?.lower == null);
    try expectPending(rig, ticket, old);
    for (0..64) |_| {
        try rig.render(32, oracle);
        try rig.settle();
        if (rig.run.owner.live_reload.?.lower != null) {
            try expectCandidate(rig, ticket, cursor, loop_epoch, epoch, true);
            try t.expectEqual(fixed_frame, rig.run.owner.live_reload.?.frozen_frame);
            try expectPending(rig, ticket, old);
            return;
        }
        const result = try rig.run.owner.pollReloadV1(ticket);
        if (result != .pending) {
            std.debug.print("stream reload preparation ended {any}\n", .{result});
            return error.ReloadPreparationFailed;
        }
        try rig.workers();
    }
    return error.ReloadDidNotPublish;
}
fn assertReceipts(rig: *f.Rig, ticket: music.MusicRequestTicketV1, activated: music.MusicReloadPollV1) !void {
    var accepted: usize = 0;
    var terminal: usize = 0;
    while (try rig.run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket)) {
        switch (receipt.event) {
            .accepted => |value| {
                accepted += 1;
                try t.expectEqual(rig.run.owner.live_reload.?.position.control_tick, value.control_tick);
                try t.expectEqual(rig.run.owner.live_reload.?.position.accepted_control_frame, value.render_frame);
            },
            .terminal => |value| {
                terminal += 1;
                try t.expect(value == .executed);
                try t.expectEqual(activated.activated.phase, value.executed);
            },
        }
    };
    try t.expectEqual(@as(usize, 1), accepted);
    try t.expectEqual(@as(usize, 1), terminal);
}
fn cross(rig: *f.Rig, ticket: music.MusicRequestTicketV1, gate: u64, cursor: u64, loop_epoch: u64, outgoing: *const f.Oracle, incoming: *const f.Oracle) !music.MusicReloadPollV1 {
    const old = rig.run.bank.?;
    const old_group = rig.run.owner.active_group.?;
    const old_epoch = (try rig.run.owner.snapshotV1()).transport_epoch;
    try rig.advance(gate - 32, outgoing);
    // Includes the exact last outgoing sample gate-1.
    try rig.render(32, outgoing);
    try rig.run.pump();
    try expectPending(rig, ticket, old);
    try t.expectEqual(gate, rig.run.renderer.renderFrame());
    // Includes the exact first incoming sample gate and its following quantum.
    // Do not run a collecting Control tick until the old commitment is checked.
    try rig.render(32, incoming);
    try t.expectEqual(old.asset_generation, rig.run.owner.bankGeneration().value());
    try t.expectEqual(old, (try rig.run.owner.snapshotV1()).bank.?);
    const physical = try rig.run.control.musicVoiceObservation(rig.run.owner.live_reload.?.replacement.?);
    try t.expectEqual(cursor + 32, physical.cursor);
    try t.expectEqual(loop_epoch, physical.loop_epoch);
    try t.expectEqual(old_epoch + 1, physical.transport_epoch);
    try t.expectEqual(@as(u16, f.stem_count), physical.layer_count);
    try rig.run.pump();
    const activated = try rig.run.owner.pollReloadV1(ticket);
    if (activated != .activated) std.debug.print("stream reload gate result {any}\n", .{activated});
    try t.expect(activated == .activated);
    try t.expectEqual(gate, activated.activated.phase.effective_frame);
    try t.expectEqual(old.asset_generation, activated.activated.previous_generation);
    try t.expectEqual(activated.activated.bank.asset_generation, activated.activated.phase.token.asset_generation.value());
    try t.expect(activated.activated.bank.asset_generation > old.asset_generation);
    try t.expect(!rig.run.owner.active_group.?.eql(old_group));
    try t.expectEqual(old_epoch + 1, (try rig.run.owner.snapshotV1()).transport_epoch);
    try t.expectEqual(f.segment_id, (try rig.run.owner.snapshotV1()).committed_segment.value());
    try t.expectError(error.StaleAssetGeneration, rig.run.owner.submitV1(old, .pause));
    try assertReceipts(rig, ticket, activated);
    rig.run.bank = activated.activated.bank;
    return activated;
}

test "public stream reload four real stems switches A B fresh A at exact next-bar cursor" {
    const bytes_a = try f.build(.a);
    defer a.free(bytes_a);
    const bytes_b = try f.build(.b);
    defer a.free(bytes_b);
    var forward = try f.Maps.init(bytes_a, bytes_b);
    defer forward.deinit();
    var reverse = try f.Maps.init(bytes_b, bytes_a);
    defer reverse.deinit();
    var oracle_a = try f.Oracle.decode(bytes_a);
    defer oracle_a.deinit();
    var oracle_b = try f.Oracle.decode(bytes_b);
    defer oracle_b.deinit();
    for (oracle_a.hashes, oracle_b.hashes) |old, fresh| try t.expect(!std.mem.eql(u8, &old, &fresh));
    try oracle_b.distinguish(&oracle_a, 0);
    try oracle_a.distinguish(&oracle_b, f.bar_frames);
    const rig = try f.Rig.create();
    defer rig.finish() catch unreachable;
    const provider_a = try rig.addProvider(0, bytes_a);
    const provider_b = try rig.addProvider(1, bytes_b);
    const provider_fresh_a = try rig.addProvider(2, bytes_a);
    try rig.load(bytes_a, provider_a);
    try rig.start();
    const initial = rig.run.bank.?;
    const initial_generation = rig.run.owner.generation.?;
    const shared_service = rig.run.owner.owned_streaming.?;
    const initial_binding = provider_a.actual.binding.?.token;
    const initial_hash = provider_a.actual.loaded.content_hash;
    try t.expectEqual(@as(u32, f.stem_count), initial_generation.windowCount());
    try rig.advance(rig.start_frame + f.loop_frames - 8192, &oracle_a);
    const gate_b = rig.start_frame + f.loop_frames;
    const ticket_b = try rig.run.owner.hotReloadWithSourcesV2(initial, bytes_b, provider_b.provider(), &forward.map, &forward.rules, .{});
    try prepare(rig, ticket_b, provider_b, gate_b, 0, 1, &oracle_a);
    const result_b = try cross(rig, ticket_b, gate_b, 0, 1, &oracle_a, &oracle_b);
    try t.expectEqual(shared_service, rig.run.owner.owned_streaming.?);
    // Activated is truthful before the outgoing provider's Worker-only teardown.
    try t.expect(provider_a.actual.binding != null);
    try t.expectEqual(initial_binding, provider_a.actual.binding.?.token);
    try t.expectError(error.DrainPending, rig.run.owner.acknowledgeReloadV1(ticket_b));
    try t.expectEqual(result_b, try rig.run.owner.pollReloadV1(ticket_b));
    try rig.acknowledge(ticket_b, &oracle_b);
    try provider_a.expectReleased();
    try t.expect(provider_b.actual.binding != null);
    try rig.advance(rig.start_frame + f.loop_frames + f.bar_frames - 8192, &oracle_b);
    const generation_b = rig.run.bank.?.asset_generation;
    const binding_b = provider_b.actual.binding.?.token;
    const gate_a = rig.start_frame + f.loop_frames + f.bar_frames;
    const ticket_a = try rig.run.owner.rollbackGenerationWithSourcesV2(rig.run.bank.?, initial.asset_generation, provider_fresh_a.provider(), &reverse.map, &reverse.rules, .{});
    try prepare(rig, ticket_a, provider_fresh_a, gate_a, f.bar_frames, 1, &oracle_b);
    const result_a = try cross(rig, ticket_a, gate_a, f.bar_frames, 1, &oracle_b, &oracle_a);
    try t.expectEqual(initial_hash, result_a.activated.content_hash);
    try t.expect(result_a.activated.bank.asset_generation > generation_b);
    try t.expect(rig.run.owner.generation.? != initial_generation);
    try t.expectEqual(shared_service, rig.run.owner.owned_streaming.?);
    try t.expectEqual(result_a.activated.bank.asset_generation, provider_fresh_a.actual.binding.?.identity.runtime_generation);
    try t.expect(!std.meta.eql(initial_binding, provider_fresh_a.actual.binding.?.token));
    try t.expect(!std.meta.eql(binding_b, provider_fresh_a.actual.binding.?.token));
    try rig.acknowledge(ticket_a, &oracle_a);
    try provider_b.expectReleased();
    var retained: [8]music.MusicRetainedGenerationV1 = undefined;
    const retained_count = try rig.run.owner.retainedGenerationsV1(&retained);
    var found_original = false;
    for (retained[0..retained_count]) |entry| if (entry.generation == initial.asset_generation) {
        found_original = true;
        try t.expect(!entry.active);
        try t.expectEqual(initial_hash, entry.content_hash);
    };
    try t.expect(found_original);
    try rig.advance(gate_a + 2048, &oracle_a);
    try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
    try t.expect(rig.evidence.nonzero > 10000);
    std.debug.print("four-stem reload PCM: {d} frames, max absolute error {e}, tolerance {e}\n", .{ rig.evidence.frames, rig.evidence.max_error, f.Oracle.tolerance });
}

fn sourcePrepared(rig: *f.Rig, ticket: music.MusicRequestTicketV1, provider: *f.ObservedProvider) !void {
    try rig.run.pump();
    try t.expect(try rig.workerOne());
    try rig.run.pump();
    try t.expectEqual(@as(usize, 0), provider.actual.counts.binds);
    try t.expect(try rig.workerOne());
    try t.expectEqual(@as(usize, 1), provider.actual.counts.binds);
    try t.expectEqual(@as(usize, f.resource_count), provider.actual.counts.live);
    try t.expectEqual(@as(u32, 0), rig.run.owner.reload.candidate.?.windowCount());
    try t.expectEqual(ticket.request_id, rig.run.owner.live_reload.?.ticket.request_id);
}
fn failedAndDrained(rig: *f.Rig, ticket: music.MusicRequestTicketV1, old: music.MusicBankRefV1, oracle: *const f.Oracle) !music.MusicReloadPollV1 {
    for (0..128) |_| {
        try rig.settle();
        const result = try rig.run.owner.pollReloadV1(ticket);
        try t.expectEqual(old, (try rig.run.owner.snapshotV1()).bank.?);
        if (result != .pending) {
            try t.expect(result == .failed);
            var accepted: usize = 0;
            var terminal: usize = 0;
            while (try rig.run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket)) {
                switch (receipt.event) {
                    .accepted => accepted += 1,
                    .terminal => |value| {
                        terminal += 1;
                        try t.expect(value == .rejected);
                        try t.expectEqual(result.failed, value.rejected);
                    },
                }
            };
            try t.expectEqual(@as(usize, 1), accepted);
            try t.expectEqual(@as(usize, 1), terminal);
            try t.expectEqual(result, try rig.run.owner.pollReloadV1(ticket));
            try rig.acknowledge(ticket, oracle);
            return result;
        }
        try rig.render(32, oracle);
    }
    return error.FailedCandidateDidNotDrain;
}

test "public stream reload same content binds nothing and source-bound cancellation releases exact candidate tokens" {
    const bytes_a = try f.build(.a);
    defer a.free(bytes_a);
    const bytes_b = try f.build(.b);
    defer a.free(bytes_b);
    var maps = try f.Maps.init(bytes_a, bytes_b);
    defer maps.deinit();
    var oracle = try f.Oracle.decode(bytes_a);
    defer oracle.deinit();
    const rig = try f.Rig.create();
    defer rig.finish() catch unreachable;
    const provider_a = try rig.addProvider(0, bytes_a);
    const provider_b = try rig.addProvider(1, bytes_b);
    try rig.load(bytes_a, provider_a);
    try rig.start();
    try rig.advance(rig.start_frame + f.bar_frames - 4096, &oracle);
    const old = rig.run.bank.?;
    const old_epoch = (try rig.run.owner.snapshotV1()).transport_epoch;
    const old_group = rig.run.owner.active_group.?;
    // Same-content public entry must consume neither a runtime identity nor
    // any provider binding/open/read. Its never-bound spare is independent A.
    const spare = try rig.addProvider(2, bytes_a);
    var unchanged_maps = try f.Maps.init(bytes_a, bytes_a);
    defer unchanged_maps.deinit();
    const registry_before = try music.MusicRuntime.RegistryTesting.view(rig.run.owner);
    const unchanged = try rig.run.owner.hotReloadWithSourcesV2(old, bytes_a, spare.provider(), &unchanged_maps.map, &unchanged_maps.rules, .{});
    try rig.run.pump();
    try t.expect(try rig.workerOne());
    try rig.run.pump();
    try t.expectEqual(.unchanged, try rig.run.owner.pollReloadV1(unchanged));
    try rig.run.owner.acknowledgeReloadV1(unchanged);
    const registry_after = try music.MusicRuntime.RegistryTesting.view(rig.run.owner);
    try t.expectEqual(registry_before.high_water, registry_after.high_water);
    try t.expectEqual(registry_before.count, registry_after.count);
    try t.expectEqual(registry_before.active, registry_after.active);
    try t.expectEqual(@as(usize, 0), spare.event_count);
    try t.expect(spare.actual.binding == null);
    try t.expectEqual(old, (try rig.run.owner.snapshotV1()).bank.?);
    try t.expectEqual(old_epoch, (try rig.run.owner.snapshotV1()).transport_epoch);
    try t.expect(rig.run.owner.active_group.?.eql(old_group));
    var unchanged_accepted: usize = 0;
    var unchanged_terminal: usize = 0;
    while (try rig.run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(unchanged, receipt.ticket)) {
        switch (receipt.event) {
            .accepted => unchanged_accepted += 1,
            .terminal => |value| {
                unchanged_terminal += 1;
                try t.expect(value == .unchanged);
            },
        }
    };
    try t.expectEqual(@as(usize, 1), unchanged_accepted);
    try t.expectEqual(@as(usize, 1), unchanged_terminal);
    try rig.render(32, &oracle);
    try rig.settle();
    const ticket = try rig.run.owner.hotReloadWithSourcesV2(old, bytes_b, provider_b.provider(), &maps.map, &maps.rules, .{});
    try sourcePrepared(rig, ticket, provider_b);
    const binding = provider_b.actual.binding.?.token;
    try rig.run.owner.cancelReloadV1(ticket);
    try t.expectEqual(binding, provider_b.actual.binding.?.token);
    try t.expectError(error.DrainPending, rig.run.owner.acknowledgeReloadV1(ticket));
    const result = try failedAndDrained(rig, ticket, old, &oracle);
    try t.expectEqual(.cancelled, result.failed);
    try provider_b.expectReleased();
    try t.expectEqual(@as(usize, f.resource_count), provider_b.actual.counts.closed);
    try t.expectEqual(@as(usize, 1), provider_b.actual.counts.unbound);
    try t.expectEqual(old_epoch, (try rig.run.owner.snapshotV1()).transport_epoch);
    try t.expect(rig.run.owner.active_group.?.eql(old_group));
    try t.expect(provider_a.actual.binding != null);
    try rig.advance(rig.start_frame + f.bar_frames + 1024, &oracle);
    while (try rig.run.owner.pollReceiptV1()) |receipt| try t.expect(!std.meta.eql(ticket, receipt.ticket));
    try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
}

test "public stream reload held fourth real decode expires its fixed gate without three-stem install or later retarget" {
    const bytes_a = try f.build(.a);
    defer a.free(bytes_a);
    const bytes_b = try f.build(.b);
    defer a.free(bytes_b);
    var maps = try f.Maps.init(bytes_a, bytes_b);
    defer maps.deinit();
    var oracle = try f.Oracle.decode(bytes_a);
    defer oracle.deinit();
    const rig = try f.Rig.create();
    defer rig.finish() catch unreachable;
    try rig.enableWorkerThread();
    const provider_a = try rig.addProvider(0, bytes_a);
    const provider_b = try rig.addProvider(1, bytes_b);
    try rig.load(bytes_a, provider_a);
    try rig.start();
    const gate = rig.start_frame + f.bar_frames;
    try rig.advance(gate - 2048, &oracle);
    // Prime old rings by genuine ordinary supply/visibility before holding the
    // sole Worker. Never infer usable reserve from the configured high-water.
    for (0..16) |_| {
        if (try rig.minimumReserve() > gate + 64 - rig.run.renderer.renderFrame()) break;
        try rig.settle();
        try rig.render(32, &oracle);
    }
    const reserve = try rig.minimumReserve();
    const old = rig.run.bank.?;
    const old_group = rig.run.owner.active_group.?;
    const old_epoch = (try rig.run.owner.snapshotV1()).transport_epoch;
    const ticket = try rig.run.owner.hotReloadWithSourcesV2(old, bytes_b, provider_b.provider(), &maps.map, &maps.rules, .{});
    try sourcePrepared(rig, ticket, provider_b);
    try rig.run.pump();
    try t.expectEqual(gate, rig.run.owner.live_reload.?.frozen_frame);
    try expectCandidate(rig, ticket, f.bar_frames, 0, old_epoch + 1, false);
    const service = rig.run.owner.owned_streaming.?;
    var jobs: [f.stem_count]u64 = undefined;
    var count: usize = 0;
    for (service.jobs) |job| {
        if (job.state.load(.acquire) != .queued or job.descriptor.group != ticket.request_id or job.descriptor.generation == old.asset_generation) continue;
        try t.expect(count < jobs.len);
        jobs[count] = job.descriptor.job;
        count += 1;
    }
    try t.expectEqual(@as(usize, f.stem_count), count);
    std.mem.sort(u64, &jobs, {}, std.sort.asc(u64));
    const held_layer = for (service.jobs) |job| {
        if (job.state.load(.acquire) == .queued and job.descriptor.job == jobs[3]) break job.descriptor.layer;
    } else return error.MissingRealWorkerJob;
    var barrier: f.JobBarrier = .{ .job_id = jobs[3] };
    try rig.blockJob(&barrier);
    defer if (rig.held_job != null) rig.releaseJob(&barrier) catch unreachable;
    var completed: usize = 0;
    for (service.jobs) |job| if (job.state.load(.acquire) == .completed and job.descriptor.group == ticket.request_id) {
        completed += 1;
    };
    try t.expectEqual(@as(usize, 3), completed);
    const held_start = rig.run.renderer.renderFrame();
    try t.expect(reserve > gate + 64 - held_start);
    try t.expect(try rig.minimumReserve() > gate + 64 - held_start);
    // The running fourth job owns real decoder/source custody while the other
    // three completions pass Control and Render. No second Worker is invoked.
    var observed_three_ready = false;
    while (rig.run.renderer.renderFrame() < gate + 64) {
        try rig.run.pump();
        try rig.render(32, &oracle);
        if (!observed_three_ready and rig.run.renderer.renderFrame() <= gate - 1024) {
            const candidate = rig.run.owner.reload.candidate.?;
            var ready_count: usize = 0;
            var held_seen = false;
            for (candidate.requestBindings(ticket.request_id)) |binding_value| {
                const stream = try candidate.sourceFor(ticket.request_id, binding_value.layer);
                try t.expectEqual(candidate.runtime_generation, stream.identity.asset_generation);
                try t.expectEqual(old_epoch + 1, stream.identity.transport_epoch);
                const ready = stream.ready(f.bar_frames, 0);
                ready_count += @intFromBool(ready);
                if (binding_value.layer == held_layer) {
                    held_seen = true;
                    try t.expect(!ready);
                }
            }
            try t.expect(held_seen and ready_count <= 3);
            observed_three_ready = ready_count == 3;
        }
        try t.expectEqual(old, (try rig.run.owner.snapshotV1()).bank.?);
        try t.expect(rig.run.owner.active_group.?.eql(old_group));
        try t.expectEqual(gate, rig.run.owner.live_reload.?.frozen_frame);
        try t.expect(rig.run.owner.live_reload.?.lower == null);
    }
    try rig.run.pump();
    try t.expect(observed_three_ready);
    try t.expect(barrier.entered.load(.acquire));
    try t.expectEqual(.pending, try rig.run.owner.pollReloadV1(ticket));
    try t.expectError(error.DrainPending, rig.run.owner.acknowledgeReloadV1(ticket));
    // Release the same Worker, then inspect its real completed-cancelled job
    // before any Control collector can recycle it.
    try rig.releaseJob(&barrier);
    var cancelled = false;
    for (service.jobs) |job| if (job.state.load(.acquire) == .completed and job.descriptor.job == barrier.job_id) {
        try t.expectEqual(.cancelled, job.outcome);
        cancelled = true;
    };
    try t.expect(cancelled);
    _ = try failedAndDrained(rig, ticket, old, &oracle);
    try provider_b.expectReleased();
    try t.expectEqual(old_epoch, (try rig.run.owner.snapshotV1()).transport_epoch);
    // A full later bar still belongs to A. The expired request cannot silently
    // obtain new coordinates, publish B late, or emit another terminal.
    try rig.advance(gate + f.bar_frames + 32, &oracle);
    try t.expectEqual(old, (try rig.run.owner.snapshotV1()).bank.?);
    while (try rig.run.owner.pollReceiptV1()) |receipt| try t.expect(!std.meta.eql(ticket, receipt.ticket));
    try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
    std.debug.print("held fourth reload job: old reserve {d}, held render span {d}, no retarget\n", .{ reserve, gate + 64 - held_start });
}

test "public stream reload activated remains truthful while outgoing close and unbind retry exact custody" {
    const bytes_a = try f.build(.a);
    defer a.free(bytes_a);
    const bytes_b = try f.build(.b);
    defer a.free(bytes_b);
    var maps = try f.Maps.init(bytes_a, bytes_b);
    defer maps.deinit();
    var oracle_a = try f.Oracle.decode(bytes_a);
    defer oracle_a.deinit();
    var oracle_b = try f.Oracle.decode(bytes_b);
    defer oracle_b.deinit();
    const rig = try f.Rig.create();
    defer rig.finish() catch unreachable;
    const provider_a = try rig.addProvider(0, bytes_a);
    const provider_b = try rig.addProvider(1, bytes_b);
    try rig.load(bytes_a, provider_a);
    try rig.start();
    const gate = rig.start_frame + f.bar_frames;
    try rig.advance(gate - 8192, &oracle_a);
    const binding = provider_a.actual.binding.?.token;
    provider_a.actual.fault = .{ .fail_close_call = 1, .fail_unbind_call = 1 };
    const ticket = try rig.run.owner.hotReloadWithSourcesV2(rig.run.bank.?, bytes_b, provider_b.provider(), &maps.map, &maps.rules, .{});
    try prepare(rig, ticket, provider_b, gate, f.bar_frames, 0, &oracle_a);
    const activated = try cross(rig, ticket, gate, f.bar_frames, 0, &oracle_a, &oracle_b);
    var failed_close: ?u64 = null;
    var failed_unbind = false;
    var acknowledged = false;
    for (0..128) |_| {
        try rig.run.pump();
        _ = rig.workerOne() catch |err| failure: {
            try t.expectEqual(error.SourceCloseFailed, err);
            try t.expectEqual(binding, provider_a.actual.binding.?.token);
            const event = provider_a.events[provider_a.event_count - 1];
            try t.expectEqual(binding, event.binding);
            try t.expectEqual(error.SourceCloseFailed, event.failure.?);
            switch (event.operation) {
                .close => {
                    try t.expect(failed_close == null);
                    failed_close = event.source;
                    try t.expectEqual(@as(usize, f.resource_count), provider_a.actual.counts.live);
                },
                .unbind => {
                    try t.expect(!failed_unbind);
                    failed_unbind = true;
                    try t.expectEqual(@as(usize, 0), provider_a.actual.counts.live);
                    try t.expectEqual(@as(usize, f.resource_count), provider_a.actual.counts.closed);
                },
                else => return error.UnexpectedProviderFailure,
            }
            try t.expectEqual(activated, try rig.run.owner.pollReloadV1(ticket));
            try t.expectError(error.DrainPending, rig.run.owner.acknowledgeReloadV1(ticket));
            break :failure false;
        };
        try rig.run.pump();
        try t.expectEqual(activated, try rig.run.owner.pollReloadV1(ticket));
        try rig.render(32, &oracle_b);
        rig.run.owner.acknowledgeReloadV1(ticket) catch |err| switch (err) {
            error.DrainPending => continue,
            else => return err,
        };
        acknowledged = true;
        break;
    }
    try t.expect(acknowledged and failed_close != null and failed_unbind);
    try provider_a.expectReleased();
    var same_source_retry = false;
    var same_unbind_retry = false;
    for (provider_a.events[0..provider_a.event_count]) |event| {
        if (!std.meta.eql(event.binding, binding) or event.failure != null) continue;
        if (event.operation == .close and event.source == failed_close.?) same_source_retry = true;
        if (event.operation == .unbind) same_unbind_retry = true;
    }
    try t.expect(same_source_retry and same_unbind_retry);
    try t.expect(provider_b.actual.binding != null);
    try rig.advance(gate + 4096, &oracle_b);
    try t.expectEqual(activated.activated.bank, (try rig.run.owner.snapshotV1()).bank.?);
    while (try rig.run.owner.pollReceiptV1()) |receipt| try t.expect(!std.meta.eql(ticket, receipt.ticket));
    try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
}

test "public stream reload shutdown drains activated unacknowledged outgoing and active providers before shared Service destruction" {
    const bytes_a = try f.build(.a);
    defer a.free(bytes_a);
    const bytes_b = try f.build(.b);
    defer a.free(bytes_b);
    var maps = try f.Maps.init(bytes_a, bytes_b);
    defer maps.deinit();
    var oracle_a = try f.Oracle.decode(bytes_a);
    defer oracle_a.deinit();
    var oracle_b = try f.Oracle.decode(bytes_b);
    defer oracle_b.deinit();
    const rig = try f.Rig.create();
    // This is intentionally the ordinary streaming shutdown path, without a
    // successful reload acknowledgement. It checks zero final instances/leases
    // and validates every provider close/unbind before destroying providers.
    defer rig.finish() catch unreachable;
    const provider_a = try rig.addProvider(0, bytes_a);
    const provider_b = try rig.addProvider(1, bytes_b);
    try rig.load(bytes_a, provider_a);
    try rig.start();
    const gate = rig.start_frame + f.bar_frames;
    try rig.advance(gate - 8192, &oracle_a);
    const ticket = try rig.run.owner.hotReloadWithSourcesV2(rig.run.bank.?, bytes_b, provider_b.provider(), &maps.map, &maps.rules, .{});
    try prepare(rig, ticket, provider_b, gate, f.bar_frames, 0, &oracle_a);
    const activated = try cross(rig, ticket, gate, f.bar_frames, 0, &oracle_a, &oracle_b);
    try t.expect(provider_a.actual.binding != null and provider_b.actual.binding != null);
    try t.expectEqual(@as(usize, f.resource_count), provider_a.actual.counts.live);
    try t.expectEqual(@as(usize, f.resource_count), provider_b.actual.counts.live);
    try t.expectError(error.DrainPending, rig.run.owner.acknowledgeReloadV1(ticket));
    try t.expectEqual(activated, try rig.run.owner.pollReloadV1(ticket));
}
