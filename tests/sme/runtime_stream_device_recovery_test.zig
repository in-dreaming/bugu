//! Real public streamed device recovery. Every readiness, loss, cancellation,
//! visibility and executed phase below comes from the actual runtime path.
const std = @import("std");
const f = @import("sme-stream-reload-fixture");
const media_fixture = @import("sme-planner-media-fixture");
const music = f.music;
const rt = f.rt;
const t = std.testing;
const a = t.allocator;

const frame_budget: u64 = f.bar_frames * 4;
const preparation_steps = 128;

fn build() ![]u8 {
    // The unchanged media fixture originally allows 256 KiB encoded chunks.
    // Compile a source-only 64 KiB chunk derivative for the unchanged 64 KiB
    // Service cache. Audio, source origins, timing, routes and gains are intact.
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, f.authored_source, "max_chunk_bytes=262144"));
    const source = try std.mem.replaceOwned(u8, a, f.authored_source, "max_chunk_bytes=262144", "max_chunk_bytes=65536");
    defer a.free(source);
    const bytes = try f.buildSource(.a, source, null);
    errdefer a.free(bytes);
    var bank = try f.bank.MusicBank.load(a, bytes);
    defer bank.deinit();
    for (bank.tables.chunks) |chunk| try t.expect(chunk.byte_length <= media_fixture.profile().max_encoded_chunk_bytes);
    return bytes;
}
fn loadRig(rig: *f.Rig, bytes: []const u8, provider: *f.ObservedProvider) !void {
    const ticket = try rig.run.owner.loadBankWithSourcesV2(bytes, provider.provider());
    var first_failure: ?anyerror = null;
    for (0..8) |_| {
        _ = try rig.workerOne();
        if (rig.run.owner.load.candidate) |candidate| if (candidate.preparation_failure) |failure| {
            if (first_failure == null) first_failure = failure;
        };
        switch (try rig.run.owner.pollLoad(ticket)) {
            .pending => {},
            .ready => |ready| {
                rig.run.bank = ready.bank;
                try rig.run.owner.acknowledgeLoad(ticket);
                return;
            },
            .failed => |failure| {
                std.debug.print("eight-slot load failed: public={s}, preparation={s}, provider opens={d}, reads={d}\n", .{ @tagName(failure), if (first_failure) |err| @errorName(err) else "none", provider.actual.counts.opened, provider.reads });
                return error.LoadFailed;
            },
        }
    }
    return error.LoadDidNotFinish;
}
fn createRig() !*f.Rig {
    return createRigWithOwnerAllocator(a);
}
fn createRigWithOwnerAllocator(owner_allocator: std.mem.Allocator) !*f.Rig {
    // Select the unchanged eight-slot fixture profile before any owner exists.
    // No live Service, pool, allocator or capacity field is patched.
    const config: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 32, .streaming_reservation = .release_profile };
    const rig = try a.create(f.Rig);
    errdefer a.destroy(rig);
    const run = try a.create(f.runtime.Run);
    errdefer a.destroy(run);
    const control = try f.runtime.audio.ControlRuntime.create(a);
    errdefer a.destroy(control);
    const renderer = try a.create(f.runtime.audio.RuntimeRenderer);
    errdefer a.destroy(renderer);
    renderer.* = f.runtime.audio.RuntimeRenderer.init(control, 48_000);
    const backend = try f.runtime.audio.RuntimeOfflineBackend.init(renderer, config.quantum_frames, 2);
    const owner = try music.MusicRuntime.createV1WithStreamingProfile(owner_allocator, control, renderer, config, media_fixture.profile());
    run.* = .{ .control = control, .renderer = renderer, .owner = owner, .backend = backend };
    rig.* = .{ .run = run };
    return rig;
}
fn accounting(rig: *f.Rig) !void {
    const value = rig.run.backend.adapter.accounting();
    try t.expectEqual(value.generated_frames, value.submitted_frames + value.pending_frames + value.flushed_frames);
}
const Inventory = struct {
    peak_streams: usize = 0,
    peak_windows: u32 = 0,
    peak_jobs: usize = 0,
    peak_visibility: u64 = 0,
    fn check(self: *Inventory, rig: *f.Rig) !void {
        const service = rig.run.owner.owned_streaming.?;
        var streams: usize = 0;
        var jobs: usize = 0;
        var refs: u64 = 0;
        for (service.slots) |slot| if (slot.occupied) {
            streams += 1;
            refs += slot.visibility_refs;
        };
        for (service.jobs) |job| if (job.state.load(.acquire) != .free) {
            jobs += 1;
        };
        try t.expectEqual(service.slots.len, streams + service.free_stream_count);
        try t.expectEqual(service.jobs.len, jobs + service.free_job_count);
        try t.expectEqual(refs, service.publication_head.load(.acquire) - service.publication_tail.load(.acquire));
        const windows = rig.run.owner.generation.?.windowCount();
        try t.expect(windows <= 8 and streams <= 8 and jobs <= 8);
        try t.expect(windows <= streams);
        self.peak_streams = @max(self.peak_streams, streams);
        self.peak_windows = @max(self.peak_windows, windows);
        self.peak_jobs = @max(self.peak_jobs, jobs);
        self.peak_visibility = @max(self.peak_visibility, refs);
        try accounting(rig);
    }
};
fn expectedBoundary(start: u64, control_frame: u64) u64 {
    // Independent source-clock arithmetic. No runtime strictNext/barAt helper.
    const p = rt.scheduler.default_profile;
    const earliest = control_frame + p.min_plan_lead_frames + p.late_race_budget_frames;
    const after_now = (control_frame - start) / f.bar_frames + 1;
    const after_frontier = (earliest - start + f.bar_frames - 1) / f.bar_frames;
    return start + @max(after_now, after_frontier) * f.bar_frames;
}
fn renderChecked(rig: *f.Rig, frames: u32, oracle: ?*const f.Oracle, start: u64, sfx: bool) !void {
    const first = rig.run.renderer.renderFrame();
    try t.expectEqual(@as(u64, 0), rig.run.backend.adapter.accounting().pending_frames);
    const pcm = try rig.run.render(frames);
    defer a.free(pcm);
    for (0..frames) |i| {
        const at = first + i;
        const music_sample = if (oracle != null and at >= start) oracle.?.sampleAt((at - start) % f.loop_frames) else @as(f32, 0);
        try t.expectApproxEqAbs(music_sample + @as(f32, if (sfx) 0.125 else 0), pcm[i * 2], f.Oracle.tolerance);
        try t.expectApproxEqAbs(music_sample, pcm[i * 2 + 1], f.Oracle.tolerance);
    }
    try accounting(rig);
}
fn advanceChecked(rig: *f.Rig, end: u64, oracle: ?*const f.Oracle, start: u64, sfx: bool, workers: bool, inventory: *Inventory) !void {
    const first = rig.run.renderer.renderFrame();
    try t.expect(end >= first and end - first <= frame_budget);
    // Explicit Render deadline and derived finite step budget. A Control pump
    // alone never substitutes for the music clock or visibility progression.
    const steps = (end - first + 255) / 256;
    for (0..steps) |_| {
        if (workers) try rig.settle() else try rig.run.pump();
        const amount: u32 = @intCast(@min(256, end - rig.run.renderer.renderFrame()));
        try t.expect(amount != 0 and amount % 32 == 0);
        try renderChecked(rig, amount, oracle, start, sfx);
        try inventory.check(rig);
    }
    try t.expectEqual(end, rig.run.renderer.renderFrame());
    if (workers) try rig.settle() else try rig.run.pump();
}
fn lose(rig: *f.Rig, policy: music.DeviceRecoveryPolicy) !music.DeviceRecoveryV1.Status {
    try t.expect(rig.run.backend.signalLost());
    try t.expect(!rig.run.backend.signalLost());
    try rig.run.backend.serviceDeviceLoss(policy);
    const epoch = rig.run.backend.adapter.device_epoch;
    const token = rig.run.owner.device_event.?.token;
    try t.expectError(error.CommandQueueFull, rig.run.owner.enqueueDeviceLossV1(rig.run.backend.loss.?, token));
    try t.expectError(error.DrainPending, rig.run.backend.reopen(epoch));
    try rig.run.pump();
    const status = try rig.run.owner.deviceRecoveryStatusV1();
    try t.expectEqual(epoch, status.device_epoch);
    try t.expect(rig.run.owner.deviceEpochAcceptedV1(epoch));
    try t.expect(rig.run.owner.device_event == null);
    try rig.run.backend.reopen(epoch);
    try t.expect(!rig.run.backend.lost);
    try accounting(rig);
    return status;
}
fn opening(rig: *f.Rig, sfx: bool, inventory: *Inventory) !u64 {
    for (0..preparation_steps) |_| {
        const status = try rig.run.owner.deviceRecoveryStatusV1();
        try t.expect(status.restart_frame == null and status.phase == null);
        try t.expect(status.stage != .policy_required and status.stage != .recovered);
        if (rig.run.owner.device_stream_candidate) |candidate| {
            try t.expectEqual(.opening, candidate.stage);
            try t.expect(candidate.block == null and candidate.group == null);
            try t.expect(candidate.preparation_lease and !candidate.pending_lease);
            try t.expectEqual(@as(u32, 1), candidate.generation.preparation_leases);
            try t.expectEqual(@as(u32, f.stem_count), candidate.generation.requestWindowCountScoped(.device_recovery, candidate.window_id));
            try inventory.check(rig);
            return candidate.window_id;
        }
        try renderChecked(rig, 32, null, 0, sfx);
        try rig.run.pump();
        try inventory.check(rig);
    }
    return error.RecoveryWindowsDidNotOpen;
}
fn expectFresh(rig: *f.Rig, id: u64, old: [f.stem_count]rt.streaming.Handle, ready: bool) !void {
    const generation = rig.run.owner.generation.?;
    const bindings = generation.requestBindingsScoped(.device_recovery, id);
    try t.expectEqual(@as(usize, f.stem_count), bindings.len);
    for (bindings) |binding| {
        try t.expectEqual(f.segment_id, binding.segment);
        try t.expectEqual(@as(u64, 0), binding.source_cursor);
        const source = try generation.sourceForScoped(.device_recovery, id, binding.layer);
        try t.expectEqual(generation.runtime_generation, source.identity.asset_generation);
        try t.expectEqual(generation.transport.transport_epoch, source.identity.transport_epoch);
        try t.expectEqual(binding.sound, source.identity.asset);
        try t.expectEqual(@as(u64, 0), source.identity.start_cursor);
        try t.expectEqual(@as(u64, 0), source.identity.start_loop_epoch);
        try t.expectEqual(ready, source.ready(0, 0));
        try t.expectEqual(@as(u64, 0), source.ring.consumed.load(.acquire));
        for (old) |handle| try t.expect(!std.meta.eql(handle, binding.handle));
    }
}
fn sourceHandles(rig: *f.Rig) ![f.stem_count]rt.streaming.Handle {
    const group = rig.run.renderer.musicGroup(rig.run.owner.active_group.?) orelse return error.MissingMusicGroup;
    try t.expectEqual(@as(u16, f.stem_count), group.layer_count);
    var result: [f.stem_count]rt.streaming.Handle = undefined;
    for (0..f.stem_count) |i| result[i] = try rig.run.owner.owned_streaming.?.handleForSource(group.layers[i].stream().?);
    return result;
}
fn prepare(rig: *f.Rig, source_start: u64, sfx: bool, inventory: *Inventory) !music.DeviceRecoveryV1.Status {
    for (0..preparation_steps) |_| {
        try rig.settle();
        const status = try rig.run.owner.deviceRecoveryStatusV1();
        try inventory.check(rig);
        try t.expect(status.phase == null and status.stage != .recovered and status.stage != .policy_required);
        if (status.stage == .scheduled) {
            try t.expectEqual(expectedBoundary(source_start, rig.run.owner.control_frame), status.restart_frame.?);
            try t.expect(status.restart_frame.? > rig.run.renderer.renderFrame());
            try t.expect(rig.run.owner.active_group == null);
            return status;
        }
        try renderChecked(rig, 32, null, 0, sfx);
    }
    return error.RecoveryDidNotSchedule;
}
fn queueSourceRefills(rig: *f.Rig, handles: [f.stem_count]rt.streaming.Handle, oracle: *const f.Oracle, start: u64, sfx: bool) !void {
    const service = rig.run.owner.owned_streaming.?;
    for (0..service.profile.ring_frames / 32 + 2) |_| {
        try rig.run.pump();
        var queued: usize = 0;
        for (handles) |handle| {
            const slot = &service.slots[handle.index];
            try t.expect(slot.occupied and slot.generation == handle.generation);
            if (slot.pending_job) |job| queued += @intFromBool(service.jobs[job].state.load(.acquire) == .queued);
        }
        if (queued == f.stem_count) return;
        try renderChecked(rig, 32, oracle, start, sfx);
    }
    return error.FourActualRefillsNotQueued;
}
const CandidateReadFault = struct {
    service: *rt.streaming.Service,
    provider: *f.ObservedProvider,
    handles: [f.stem_count]rt.streaming.Handle,
    armed_job: ?u64 = null,
    armed_handle: ?rt.streaming.Handle = null,
    armed_read: usize = 0,
    fn enter(raw: *anyopaque, id: u64) void {
        const self: *CandidateReadFault = @ptrCast(@alignCast(raw));
        // Old and new windows share provider source tokens. Arm the external
        // byte provider only at a genuine selected candidate job's entry.
        // This hook never changes a Service job, ring, receipt or lifecycle.
        for (self.service.jobs) |job| {
            if (job.state.load(.acquire) != .running or job.descriptor.job != id) continue;
            for (self.handles) |handle| if (std.meta.eql(handle, job.handle)) {
                self.armed_job = id;
                self.armed_handle = handle;
                self.armed_read = self.provider.reads + 1;
                self.provider.fail_read_call = self.armed_read;
                return;
            };
        }
    }
};
fn failCandidateRead(rig: *f.Rig, handles: [f.stem_count]rt.streaming.Handle) !rt.streaming.Handle {
    const service = rig.run.owner.owned_streaming.?;
    const provider = rig.providers[0].?;
    try t.expect(service.test_worker_hook == null and provider.fail_read_call == null);
    defer service.test_worker_hook = null;
    defer provider.fail_read_call = null;
    for (0..@as(usize, service.profile.job_capacity) + 1) |_| {
        var fault: CandidateReadFault = .{ .service = service, .provider = provider, .handles = handles };
        service.test_worker_hook = .{ .context = &fault, .call = CandidateReadFault.enter };
        const worked = try rig.workerOne();
        service.test_worker_hook = null;
        // A cache hit may perform no read. Never let an armed failure escape
        // its exact Worker call and accidentally fail an older source later.
        provider.fail_read_call = null;
        if (fault.armed_job) |id| {
            for (service.jobs) |job| {
                if (job.state.load(.acquire) != .completed or job.descriptor.job != id) continue;
                if (provider.reads < fault.armed_read) {
                    try t.expect(job.outcome != .failed);
                    break;
                }
                try t.expectEqual(.failed, job.outcome);
                try t.expectEqual(rt.streaming.stream.Failure.io, job.failure);
                try t.expectEqual(fault.armed_handle.?, job.handle);
                std.debug.print("recovery exact read fault: candidate job {d}, read {d}, handle {d}:{d}\n", .{ id, fault.armed_read, job.handle.index, job.handle.generation });
                // Complete all other real jobs before Control acceptance, with
                // no failure armed. Their immutable outcomes remain inspectable.
                try rig.workers();
                return fault.armed_handle.?;
            }
        }
        if (!worked) break;
    }
    return error.CandidateReadDidNotFail;
}
fn snapshotPins(rig: *f.Rig, sample: *rt.SampleOwner) u32 {
    var count: u32 = 0;
    for (&rig.run.control.snapshots) |*slot| {
        std.debug.assert(slot.readers.load(.acquire) == 0);
        for (slot.snapshot.voices[0..slot.snapshot.voice_count]) |voice| if (voice.owner == sample) {
            count += 1;
        };
    }
    return count;
}

test "public streamed loss waits for all four real visible stems and restarts at the current strict next bar" {
    const bytes = try build();
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createRig();
    defer rig.finish() catch unreachable;
    const provider = try rig.addProvider(0, bytes);
    try loadRig(rig, bytes, provider);
    try rig.start();
    const source_start = rig.start_frame;
    var inventory: Inventory = .{};
    try advanceChecked(rig, source_start + @as(u64, rig.run.owner.owned_streaming.?.profile.ring_frames) * 4, &oracle, source_start, false, true, &inventory);
    const generation = rig.run.owner.generation.?;
    const service = rig.run.owner.owned_streaming.?;
    const binding = provider.actual.binding.?.token;
    const initial_bank = rig.run.bank.?;
    const initial_group = rig.run.owner.active_group.?;
    const old = try sourceHandles(rig);
    for (old) |handle| {
        const source = try service.renderSource(handle);
        try t.expect(source.ring.consumed.load(.acquire) > service.profile.ring_frames * 3);
    }
    const samples = [_]f32{0.125} ** 1024;
    var sample = try rt.SampleOwner.init(&samples);
    const sfx = try rig.run.control.reserveInstance();
    try rig.run.control.submitPlay(.{ .instance = sfx, .owner = &sample, .params = .{ .loop = true, .bus = .sfx, .gain = 1, .lowpass_hz = 24000, .pan = -1 } });
    try rig.settle();
    // Complete the real SFX startup ramp before the constant-amplitude oracle.
    a.free(try rig.run.render(128));
    try rig.settle();
    try queueSourceRefills(rig, old, &oracle, source_start, true);
    // Force genuine adapter pending PCM, then prove the accepted epoch flushes
    // it. The new callback must begin at the old generated Render frontier.
    a.free(try rig.run.render(1));
    try rig.workers();
    try rig.run.pump();
    // Fresh accepted refill descriptors have not reached a Render gate. They
    // retain all four old slots after the loss fence releases their group.
    for (old) |handle| try t.expect(service.slots[handle.index].visibility_refs != 0);
    try t.expect(service.publication_head.load(.acquire) > service.publication_read.load(.acquire));
    const before = rig.run.backend.adapter.accounting();
    try t.expectEqual(@as(u64, 31), before.pending_frames);
    const frontier = rig.run.renderer.renderFrame();
    const sfx_before = for (rig.run.renderer.voices) |voice| {
        if (voice.active and std.meta.eql(voice.instance, sfx)) break voice;
    } else return error.MissingSfx;
    const sfx_cursor = rig.run.renderer.mixer.voices[sfx_before.handle.index].cursor;
    const first = try lose(rig, .restart_at_bar);
    try t.expectEqual(frontier, rig.run.renderer.renderFrame());
    try t.expectEqual(before.pending_frames, first.discarded_frames);
    try t.expectEqual(@as(u64, 0), rig.run.backend.adapter.accounting().pending_frames);
    try t.expectEqual(sfx_cursor, rig.run.renderer.mixer.voices[sfx_before.handle.index].cursor);
    try t.expect(rig.run.control.desired[sfx.index].active);
    try t.expectEqual(binding, provider.actual.binding.?.token);
    try t.expectEqual(@as(usize, 0), provider.actual.counts.closed);
    const id = try opening(rig, true, &inventory);
    try expectFresh(rig, id, old, false);
    try t.expectEqual(@as(u32, 8), generation.windowCount());
    try t.expectEqual(@as(usize, 8), inventory.peak_streams);
    // Delay the actual Worker until the old candidate bar is already behind
    // Render. No wall time, fake readiness or fabricated receipt is involved.
    const missed = expectedBoundary(source_start, frontier);
    try advanceChecked(rig, missed + 64, null, 0, true, false, &inventory);
    try t.expect((try rig.run.owner.deviceRecoveryStatusV1()).restart_frame == null);
    try rig.workers();
    try expectFresh(rig, id, old, false);
    try rig.run.pump();
    try expectFresh(rig, id, old, false);
    try t.expect((try rig.run.owner.deviceRecoveryStatusV1()).restart_frame == null);
    const scheduled = try prepare(rig, source_start, true, &inventory);
    try t.expect(scheduled.restart_frame.? > missed);
    try expectFresh(rig, id, old, true);
    const fresh_group = rig.run.owner.device_stream_candidate.?.group.?;
    try t.expect(!fresh_group.eql(initial_group));
    try advanceChecked(rig, scheduled.restart_frame.?, null, 0, true, true, &inventory);
    try t.expectEqual(.scheduled, (try rig.run.owner.deviceRecoveryStatusV1()).stage);
    try renderChecked(rig, 32, &oracle, scheduled.restart_frame.?, true);
    // A real Render execution alone is still uncollected at this point.
    try t.expectEqual(.scheduled, (try rig.run.owner.deviceRecoveryStatusV1()).stage);
    try rig.settle();
    const recovered = try rig.run.owner.deviceRecoveryStatusV1();
    try t.expectEqual(.recovered, recovered.stage);
    try t.expectEqual(scheduled.restart_frame.?, recovered.phase.?.effective_frame);
    try t.expect(rig.run.owner.active_group.?.eql(fresh_group));
    try t.expectEqual(initial_bank, (try rig.run.owner.snapshotV1()).bank.?);
    try t.expectEqual(generation, rig.run.owner.generation.?);
    try t.expectEqual(service, rig.run.owner.owned_streaming.?);
    try t.expectEqual(binding, provider.actual.binding.?.token);
    try t.expectEqual(@as(usize, 1), provider.actual.counts.binds);
    try t.expectEqual(@as(usize, 0), provider.actual.counts.closed);
    try advanceChecked(rig, scheduled.restart_frame.? + @as(u64, service.profile.ring_frames) * 4, &oracle, scheduled.restart_frame.?, true, true, &inventory);
    for (old) |handle| try t.expectError(error.StaleStream, service.openOptions(handle));
    try t.expectEqual(@as(u32, f.stem_count), generation.windowCount());
    try t.expectEqual(@as(u32, 0), generation.preparation_leases);
    try t.expectEqual(@as(u32, 0), generation.pending_plan_leases);
    try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
    try rig.run.control.submitStop(.{ .instance = sfx, .fade_frames = 1 });
    try rig.settle();
    a.free(try rig.run.render(32));
    for (rig.run.control.snapshots) |_| try rig.run.pump();
    try t.expectEqual(@as(u32, 0), snapshotPins(rig, &sample));
    try t.expectEqual(@as(u32, 1), sample.referenceCount());
    sample.retire();
    try t.expect(sample.canDestroy());
    const memory = service.memory();
    std.debug.print("stream recovery: configured slots {d}, peak streams {d}, windows {d}, jobs {d}, visibility refs {d}; PCM+encoded {d}, Service.capacityBytes {d}, actual requested {d}, native peak {d}; sizeof owner {d}, recovery basis {d}, candidate {d}, Generation {d}, Window {d}\n", .{ service.profile.max_streams, inventory.peak_streams, inventory.peak_windows, inventory.peak_jobs, inventory.peak_visibility, (try service.profile.pcmBytes()) + service.profile.max_encoded_chunk_bytes, try rt.streaming.Service.capacityBytes(service.profile), memory.total_requested_bytes, memory.peak_native_decoder_bytes, @sizeOf(music.MusicRuntime), @sizeOf(@TypeOf(rig.run.owner.device_recovery_state.?)), @sizeOf(@TypeOf(rig.run.owner.device_stream_candidate.?)), @sizeOf(@TypeOf(generation.*)), @sizeOf(@TypeOf(generation.windows[0].?)) });
}

test "public streamed resume is fenced and accepted but unsupported at loss and explicit policy selection" {
    const bytes = try build();
    defer a.free(bytes);
    const rig = try createRig();
    defer rig.finish() catch unreachable;
    const provider = try rig.addProvider(0, bytes);
    try loadRig(rig, bytes, provider);
    try rig.start();
    const epoch_before = rig.run.backend.adapter.device_epoch;
    _ = try lose(rig, .resume_phase);
    var inventory: Inventory = .{};
    var done = false;
    for (0..preparation_steps) |_| {
        try rig.settle();
        const status = try rig.run.owner.deviceRecoveryStatusV1();
        try t.expectEqual(epoch_before + 1, status.device_epoch);
        try t.expect(status.phase == null and status.restart_frame == null);
        try t.expect(rig.run.owner.device_stream_candidate == null);
        try inventory.check(rig);
        if (status.stage == .policy_required) {
            try t.expectEqual(.unsupported_profile, status.failure.?);
            try t.expect(status.preparation_failure == null);
            try t.expectError(error.UnsupportedCapability, rig.run.owner.chooseDeviceRecoveryV1(status.device_epoch, .resume_phase));
            try t.expectError(error.StaleAssetGeneration, rig.run.owner.submitV1(rig.run.bank.?, .{ .stop = .emergency_ramp }));
            try t.expectError(error.DrainPending, rig.run.owner.unloadBank(rig.run.bank.?));
            done = true;
            break;
        }
        try renderChecked(rig, 32, null, 0, false);
    }
    try t.expect(done);
    try t.expectEqual(@as(usize, 0), rig.run.renderer.activeVoiceCount());
    try t.expect(provider.actual.binding != null);
    try t.expectEqual(@as(usize, 0), provider.actual.counts.closed);
    for (0..8) |_| {
        try rig.settle();
        try renderChecked(rig, 32, null, 0, false);
        try t.expectEqual(.policy_required, (try rig.run.owner.deviceRecoveryStatusV1()).stage);
    }
}

const OpenAudit = struct {
    calls: usize = 0,
    successful: usize = 0,
    failed: usize = 0,
    sequence: u64 = 0,
    fn emit(raw: *anyopaque, event: rt.streaming.stream.readiness_observation.LifecycleRead) u64 {
        const self: *OpenAudit = @ptrCast(@alignCast(raw));
        self.sequence += 1;
        if (event == .open) {
            self.calls += 1;
            if (event.open.result != null) self.successful += 1 else self.failed += 1;
        }
        return self.sequence;
    }
};
fn candidateHandles(rig: *f.Rig, id: u64) ![f.stem_count]rt.streaming.Handle {
    const bindings = rig.run.owner.generation.?.requestBindingsScoped(.device_recovery, id);
    try t.expectEqual(@as(usize, f.stem_count), bindings.len);
    var result: [f.stem_count]rt.streaming.Handle = undefined;
    for (bindings, 0..) |binding, i| result[i] = binding.handle;
    return result;
}
fn finishRecovery(rig: *f.Rig, scheduled: music.DeviceRecoveryV1.Status, oracle: *const f.Oracle, inventory: *Inventory) !void {
    try advanceChecked(rig, scheduled.restart_frame.?, null, 0, false, true, inventory);
    try renderChecked(rig, 32, oracle, scheduled.restart_frame.?, false);
    try rig.settle();
    const done = try rig.run.owner.deviceRecoveryStatusV1();
    try t.expectEqual(.recovered, done.stage);
    try t.expectEqual(scheduled.device_epoch, done.device_epoch);
    try t.expectEqual(scheduled.restart_frame.?, done.phase.?.effective_frame);
    try advanceChecked(rig, scheduled.restart_frame.? + 4096, oracle, scheduled.restart_frame.?, false, true, inventory);
}

test "second streamed loss accepts and reopens before first-epoch visible-descriptor retirement" {
    const bytes = try build();
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createRig();
    defer rig.finish() catch unreachable;
    const provider = try rig.addProvider(0, bytes);
    try loadRig(rig, bytes, provider);
    try rig.start();
    const original_group = rig.run.owner.active_group.?;
    const original_generation = rig.run.owner.generation.?;
    const service = rig.run.owner.owned_streaming.?;
    const binding = provider.actual.binding.?.token;
    var inventory: Inventory = .{};
    var opens: OpenAudit = .{};
    service.readiness_lifecycle_sink = .{ .context = &opens, .emit = OpenAudit.emit };
    defer service.readiness_lifecycle_sink = null;
    _ = try lose(rig, .restart_at_bar);
    const first_id = try opening(rig, false, &inventory);
    const first_handles = try candidateHandles(rig, first_id);
    try t.expectEqual(@as(usize, f.stem_count), opens.calls);
    try rig.workers();
    try rig.run.pump();
    try t.expect((try rig.run.owner.deviceRecoveryStatusV1()).restart_frame == null);
    // These are genuine accepted publications still invisible to Render. A
    // second loss must keep their exact handles and preparation lease alive.
    var descriptor_refs: u64 = 0;
    for (first_handles) |handle| descriptor_refs += service.slots[handle.index].visibility_refs;
    try t.expect(descriptor_refs >= f.stem_count);
    const second = try lose(rig, .restart_at_bar);
    try t.expectEqual(@as(u64, 3), second.device_epoch);
    try t.expectEqual(.draining, second.stage);
    try t.expect(second.restart_frame == null and second.phase == null);
    try t.expectEqual(first_id, rig.run.owner.device_stream_candidate.?.window_id);
    try t.expectEqual(.retiring, rig.run.owner.device_stream_candidate.?.stage);
    try t.expectEqual(@as(u32, 1), original_generation.preparation_leases);
    for (0..8) |_| {
        try rig.run.pump();
        try t.expectEqual(first_id, rig.run.owner.device_stream_candidate.?.window_id);
        try t.expectEqual(@as(u32, f.stem_count), original_generation.requestWindowCountScoped(.device_recovery, first_id));
        try t.expectEqual(@as(usize, f.stem_count), opens.calls);
        try t.expectEqual(first_id + 1, rig.run.owner.next_device_window_id);
        try t.expectEqual(binding, provider.actual.binding.?.token);
        try t.expectEqual(@as(usize, 0), provider.actual.counts.closed);
        try inventory.check(rig);
    }
    // Reopened music-silent Render executes the old descriptors' real gates;
    // only actual Control acknowledgements may release their windows.
    var replacement: ?u64 = null;
    for (0..preparation_steps) |_| {
        try renderChecked(rig, 32, null, 0, false);
        try rig.settle();
        try inventory.check(rig);
        if (rig.run.owner.device_stream_candidate) |candidate| if (candidate.window_id != first_id) {
            try t.expectEqual(@as(u32, 0), original_generation.requestWindowCountScoped(.device_recovery, first_id));
            try t.expectEqual(second.device_epoch, candidate.device_epoch);
            replacement = candidate.window_id;
            break;
        };
    }
    try t.expect(replacement != null);
    try t.expectEqual(first_id + 1, replacement.?);
    try t.expectEqual(@as(usize, 8), opens.calls);
    try t.expectEqual(@as(usize, 0), opens.failed);
    for (first_handles) |handle| try t.expectError(error.StaleStream, service.openOptions(handle));
    const scheduled = try prepare(rig, rig.start_frame, false, &inventory);
    try t.expect(!rig.run.owner.device_stream_candidate.?.group.?.eql(original_group));
    try finishRecovery(rig, scheduled, &oracle, &inventory);
    try t.expectEqual(original_generation, rig.run.owner.generation.?);
    try t.expectEqual(binding, provider.actual.binding.?.token);
    try t.expectEqual(@as(u32, 0), original_generation.preparation_leases);
    try t.expectEqual(@as(u32, 0), original_generation.pending_plan_leases);
    try t.expectEqual(@as(u32, f.stem_count), original_generation.windowCount());
    try t.expectEqual(@as(usize, 4), service.free_stream_count);
}

test "streamed preparation read failure preserves its first cause until real cleanup and explicit fresh-id retry" {
    const bytes = try build();
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createRig();
    defer rig.finish() catch unreachable;
    const provider = try rig.addProvider(0, bytes);
    try loadRig(rig, bytes, provider);
    try rig.start();
    var inventory: Inventory = .{};
    const generation = rig.run.owner.generation.?;
    const service = rig.run.owner.owned_streaming.?;
    const binding = provider.actual.binding.?.token;
    _ = try lose(rig, .restart_at_bar);
    const failed_id = try opening(rig, false, &inventory);
    const handles = try candidateHandles(rig, failed_id);
    const failed_handle = try failCandidateRead(rig, handles);
    var failed_candidate_jobs: usize = 0;
    var failed_other_jobs: usize = 0;
    for (service.jobs) |job| {
        if (job.state.load(.acquire) != .completed or job.outcome != .failed) continue;
        var own = false;
        for (handles) |handle| own = own or std.meta.eql(handle, job.handle);
        if (own) {
            failed_candidate_jobs += 1;
            try t.expectEqual(failed_handle, job.handle);
        } else failed_other_jobs += 1;
    }
    try t.expectEqual(@as(usize, 1), failed_candidate_jobs);
    try t.expectEqual(@as(usize, 0), failed_other_jobs);
    // The failed, unpublished stream has no group consumer. Retain its
    // actual descriptor so acceptance can be inspected before close returns
    // this exact handle; no playing ring gets an additional consumer lease.
    const failed_source = try service.renderSource(failed_handle);
    try t.expectEqual(@as(u32, 0), failed_source.ring.references.load(.acquire));
    try failed_source.retain();
    var held_failure = true;
    defer if (held_failure) failed_source.release();
    var accepted_failure = false;
    var cleaned = false;
    for (0..preparation_steps) |_| {
        try rig.run.pump();
        const status = try rig.run.owner.deviceRecoveryStatusV1();
        try t.expect(status.restart_frame == null and status.phase == null);
        const actual_failure = service.failure(failed_handle) catch |err| failure: {
            try t.expect(accepted_failure and err == error.StaleStream);
            break :failure rt.streaming.stream.Failure.none;
        };
        const failed_sources: usize = @intFromBool(actual_failure != .none);
        if (!accepted_failure and failed_sources == 0) {
            // The real completed failure still owns its Control acceptance.
            // A status is not required to precede that causal boundary.
            var waiting_failure = false;
            for (service.jobs) |job| if (job.state.load(.acquire) == .completed and job.outcome == .failed) {
                for (handles) |handle| if (std.meta.eql(handle, job.handle)) {
                    waiting_failure = true;
                };
            };
            try t.expect(waiting_failure);
            try t.expect(status.failure == null and status.preparation_failure == null);
            try renderChecked(rig, 32, null, 0, false);
            continue;
        }
        accepted_failure = true;
        try t.expect(status.failure != null and status.preparation_failure != null);
        if (held_failure) {
            try t.expectEqual(rt.streaming.stream.Failure.io, actual_failure);
            failed_source.release();
            held_failure = false;
        }
        try t.expectEqual(.invalid_state, status.failure.?);
        try t.expectEqual(.source_read, status.preparation_failure.?);
        try t.expectEqual(failed_id + 1, rig.run.owner.next_device_window_id);
        try t.expectEqual(binding, provider.actual.binding.?.token);
        try t.expectEqual(@as(usize, 0), provider.actual.counts.closed);
        try inventory.check(rig);
        if (status.stage == .policy_required) {
            try t.expect(rig.run.owner.device_stream_candidate == null);
            try t.expectEqual(@as(u32, 0), generation.requestWindowCountScoped(.device_recovery, failed_id));
            try t.expectEqual(@as(u32, 0), generation.preparation_leases);
            try t.expectEqual(@as(u32, 0), generation.pending_plan_leases);
            cleaned = true;
            break;
        }
        try t.expectEqual(.draining, status.stage);
        try t.expectError(error.InvalidState, rig.run.owner.chooseDeviceRecoveryV1(status.device_epoch, .restart_at_bar));
        try renderChecked(rig, 32, null, 0, false);
        try rig.workers();
    }
    try t.expect(cleaned);
    for (handles) |handle| try t.expectError(error.StaleStream, service.openOptions(handle));
    for (0..8) |_| {
        try rig.settle();
        try renderChecked(rig, 32, null, 0, false);
        try t.expectEqual(failed_id + 1, rig.run.owner.next_device_window_id);
        try t.expectEqual(.policy_required, (try rig.run.owner.deviceRecoveryStatusV1()).stage);
    }
    const failure = try rig.run.owner.deviceRecoveryStatusV1();
    try t.expectError(error.UnsupportedCapability, rig.run.owner.chooseDeviceRecoveryV1(failure.device_epoch, .resume_phase));
    try rig.run.owner.chooseDeviceRecoveryV1(failure.device_epoch, .restart_at_bar);
    const fresh_id = try opening(rig, false, &inventory);
    try t.expectEqual(failed_id + 1, fresh_id);
    try t.expect((try rig.run.owner.deviceRecoveryStatusV1()).preparation_failure == null);
    const scheduled = try prepare(rig, rig.start_frame, false, &inventory);
    try finishRecovery(rig, scheduled, &oracle, &inventory);
    try t.expectEqual(@as(usize, 1), provider.actual.counts.binds);
    try t.expectEqual(binding, provider.actual.binding.?.token);
}

test "partial streamed opening holds one real preparation lease through second loss and exact rollback" {
    const bytes = try build();
    defer a.free(bytes);
    var measured = t.FailingAllocator.init(a, .{});
    const rig = try createRigWithOwnerAllocator(measured.allocator());
    defer rig.finish() catch unreachable;
    defer measured.fail_index = std.math.maxInt(usize);
    try rig.enableWorkerThread();
    const provider = try rig.addProvider(0, bytes);
    try loadRig(rig, bytes, provider);
    try rig.start();
    const generation = rig.run.owner.generation.?;
    const service = rig.run.owner.owned_streaming.?;
    const binding = provider.actual.binding.?.token;
    const old = try sourceHandles(rig);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    try queueSourceRefills(rig, old, &oracle, rig.start_frame, false);
    var first_job: ?u64 = null;
    for (old) |handle| {
        const job = service.jobs[service.slots[handle.index].pending_job.?];
        try t.expectEqual(.queued, job.state.load(.acquire));
        first_job = if (first_job) |previous| @min(previous, job.descriptor.job) else job.descriptor.job;
    }
    var barrier: f.JobBarrier = .{ .job_id = first_job.? };
    try rig.blockJob(&barrier);
    defer if (rig.held_job != null) rig.releaseJob(&barrier) catch unreachable;
    // A real running Worker owns the Service exclusion. Partial-open cleanup
    // must retain its windows and exactly one preparation lease until that
    // Worker acknowledges cancellation. Playing rings gain no extra consumer.
    var opens: OpenAudit = .{};
    service.readiness_lifecycle_sink = .{ .context = &opens, .emit = OpenAudit.emit };
    defer service.readiness_lifecycle_sink = null;
    // Each actual open allocates one bounded packet page. Fail the third page
    // while the real Worker is paused before decode, so no concurrent allocator
    // activity can change this precisely selected allocation boundary.
    measured.fail_index = measured.alloc_index + 2;
    const first = try lose(rig, .restart_at_bar);
    measured.fail_index = std.math.maxInt(usize);
    try t.expect(measured.has_induced_failure);
    try t.expectEqual(.draining, first.stage);
    try t.expectEqual(.invalid_state, first.failure.?);
    try t.expectEqual(.capacity, first.preparation_failure.?);
    try t.expectEqual(@as(usize, 3), opens.calls);
    try t.expectEqual(@as(usize, 2), opens.successful);
    try t.expectEqual(@as(usize, 1), opens.failed);
    const failed_id = rig.run.owner.device_stream_candidate.?.window_id;
    try t.expectEqual(.retiring, rig.run.owner.device_stream_candidate.?.stage);
    try t.expectEqual(@as(u32, 2), generation.requestWindowCountScoped(.device_recovery, failed_id));
    try t.expectEqual(@as(u32, 1), generation.preparation_leases);
    try t.expectEqual(@as(u32, 0), generation.pending_plan_leases);
    var partial_handles: [2]rt.streaming.Handle = undefined;
    var partial_count: usize = 0;
    for (generation.windows) |entry| if (entry) |window| {
        if (window.scope != .device_recovery or window.request_id != failed_id) continue;
        try t.expect(window.retiring and window.group == null);
        try t.expect(partial_count < partial_handles.len);
        partial_handles[partial_count] = window.binding.handle;
        partial_count += 1;
    };
    try t.expectEqual(@as(usize, 2), partial_count);
    const second = try lose(rig, .restart_at_bar);
    try t.expectEqual(first.device_epoch + 1, second.device_epoch);
    try t.expectEqual(.capacity, second.preparation_failure.?);
    var inventory: Inventory = .{};
    for (0..8) |_| {
        try rig.run.pump();
        try renderChecked(rig, 32, null, 0, false);
        try t.expectEqual(failed_id, rig.run.owner.device_stream_candidate.?.window_id);
        try t.expectEqual(@as(u32, 1), generation.preparation_leases);
        try t.expectEqual(@as(u32, 2), generation.requestWindowCountScoped(.device_recovery, failed_id));
        try t.expectEqual(@as(usize, 3), opens.calls);
        try t.expectEqual(failed_id + 1, rig.run.owner.next_device_window_id);
        try t.expectEqual(binding, provider.actual.binding.?.token);
        try t.expectEqual(@as(usize, 0), provider.actual.counts.closed);
        try t.expect(barrier.entered.load(.acquire) and !barrier.released.load(.acquire));
        try inventory.check(rig);
    }
    try rig.releaseJob(&barrier);
    var cancelled = false;
    for (service.jobs) |job| if (job.state.load(.acquire) == .completed and job.descriptor.job == barrier.job_id) {
        try t.expectEqual(.cancelled, job.outcome);
        cancelled = true;
    };
    try t.expect(cancelled);
    var cleaned = false;
    for (0..preparation_steps) |_| {
        try rig.settle();
        try renderChecked(rig, 32, null, 0, false);
        const status = try rig.run.owner.deviceRecoveryStatusV1();
        try t.expectEqual(.capacity, status.preparation_failure.?);
        if (status.stage == .policy_required) {
            cleaned = true;
            break;
        }
    }
    try t.expect(cleaned);
    try t.expect(rig.run.owner.device_stream_candidate == null);
    try t.expectEqual(@as(u32, 0), generation.requestWindowCountScoped(.device_recovery, failed_id));
    try t.expectEqual(@as(u32, 0), generation.preparation_leases);
    try t.expectEqual(@as(u32, 0), generation.pending_plan_leases);
    for (partial_handles) |handle| try t.expectError(error.StaleStream, service.openOptions(handle));
    for (0..8) |_| {
        try rig.settle();
        try renderChecked(rig, 32, null, 0, false);
    }
    for (old) |handle| try t.expectError(error.StaleStream, service.openOptions(handle));
    try t.expectEqual(@as(u32, 0), generation.windowCount());
    try t.expectEqual(@as(usize, 8), service.free_stream_count);
    try t.expectEqual(@as(usize, 3), opens.calls);
    try t.expectEqual(binding, provider.actual.binding.?.token);
}

test "second streamed loss accepts while cancelled queued schedule retains its real Control queue reference" {
    const bytes = try build();
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createRig();
    defer rig.finish() catch unreachable;
    const provider = try rig.addProvider(0, bytes);
    try loadRig(rig, bytes, provider);
    try rig.start();
    var inventory: Inventory = .{};
    _ = try lose(rig, .restart_at_bar);
    const first_id = try opening(rig, false, &inventory);
    var queued: ?rt.scheduler.Handle = null;
    for (0..preparation_steps) |_| {
        try rig.workers();
        // A genuine ordinary SFX bus command consumes this tick's sole drain
        // credit before preparation can append its music schedule command.
        try rig.run.control.submitBus(.{ .bus = .sfx, .gain = 1, .ramp_frames = 0 });
        try t.expectEqual(@as(usize, 1), try rig.run.control.controlTickV1(1));
        const status = try rig.run.owner.deviceRecoveryStatusV1();
        if (status.stage == .scheduled) {
            queued = rig.run.owner.device_stream_candidate.?.block;
            const slot = &rig.run.control.scheduled.slots[queued.?.index];
            try t.expectEqual(queued.?.generation, slot.generation);
            try t.expectEqual(.queued, slot.state.load(.acquire));
            try t.expectEqual(@as(u32, 1), slot.queue_refs);
            break;
        }
        try renderChecked(rig, 32, null, 0, false);
    }
    try t.expect(queued != null);
    const first_restart = (try rig.run.owner.deviceRecoveryStatusV1()).restart_frame.?;
    try t.expect(rig.run.backend.signalLost());
    try rig.run.backend.serviceDeviceLoss(.restart_at_bar);
    const second_epoch = rig.run.backend.adapter.device_epoch;
    try t.expectError(error.DrainPending, rig.run.backend.reopen(second_epoch));
    // Deliberately zero only for this exact queue-retention witness. Production
    // shutdown progression below always uses a positive drain budget.
    _ = try rig.run.control.controlTickV1(0);
    try t.expect(rig.run.owner.deviceEpochAcceptedV1(second_epoch));
    try rig.run.backend.reopen(second_epoch);
    for (0..4) |_| {
        _ = try rig.run.control.controlTickV1(0);
        const candidate = rig.run.owner.device_stream_candidate.?;
        try t.expectEqual(first_id, candidate.window_id);
        try t.expectEqual(queued.?, candidate.block.?);
        try t.expectEqual(.retiring, candidate.stage);
        try t.expectEqual(@as(u32, 1), rig.run.control.scheduled.slots[queued.?.index].queue_refs);
        try t.expectEqual(first_id + 1, rig.run.owner.next_device_window_id);
        try t.expect((try rig.run.owner.deviceRecoveryStatusV1()).phase == null);
        try inventory.check(rig);
    }
    try t.expectEqual(@as(usize, 1), try rig.run.control.controlTickV1(1));
    try t.expectEqual(@as(u32, 0), rig.run.control.scheduled.slots[queued.?.index].queue_refs);
    var replacement: ?u64 = null;
    for (0..preparation_steps) |_| {
        try renderChecked(rig, 32, null, 0, false);
        try rig.settle();
        try inventory.check(rig);
        if (rig.run.owner.device_stream_candidate) |candidate| if (candidate.window_id != first_id) {
            try t.expectEqual(@as(u32, 0), rig.run.owner.generation.?.requestWindowCountScoped(.device_recovery, first_id));
            replacement = candidate.window_id;
            break;
        };
    }
    try t.expect(replacement != null);
    const scheduled = try prepare(rig, rig.start_frame, false, &inventory);
    try t.expectEqual(second_epoch, scheduled.device_epoch);
    try t.expect(scheduled.restart_frame.? >= first_restart);
    try finishRecovery(rig, scheduled, &oracle, &inventory);
}

test "second loss drains the exact queued cleanup stop after real recovery execution wins a supply-failure race" {
    const bytes = try build();
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createRig();
    defer rig.finish() catch unreachable;
    const provider = try rig.addProvider(0, bytes);
    try loadRig(rig, bytes, provider);
    try rig.start();
    const generation = rig.run.owner.generation.?;
    const service = rig.run.owner.owned_streaming.?;
    var inventory: Inventory = .{};
    _ = try lose(rig, .restart_at_bar);
    const id = try opening(rig, false, &inventory);
    const scheduled = try prepare(rig, rig.start_frame, false, &inventory);
    const recovery_group = rig.run.owner.device_stream_candidate.?.group.?;
    const recovery_block = rig.run.owner.device_stream_candidate.?.block.?;
    const handles = try candidateHandles(rig, id);
    const start_slot = &rig.run.control.scheduled.slots[recovery_block.index];
    // prepare() used ordinary positive Control drain. The start has really
    // left ingress; a later cancellation must traverse its own real queue.
    try t.expectEqual(recovery_block.generation, start_slot.generation);
    try t.expectEqual(@as(u32, 0), start_slot.queue_refs);
    try t.expect(!(try rig.run.control.scheduled.localCancellationAllowed(recovery_block)));
    try t.expect(start_slot.state.load(.acquire) != .queued);
    const failed_handle = failed: {
        // A 512-frame refill can fit entirely in an already-decoded 960-frame
        // Opus packet. Accept that genuine cache-only batch and let the same
        // scheduled prefetch path request its successor, without advancing to
        // the start or consuming a future cancellation command. The bound is
        // the complete high-water fill, not an unbounded pump-until-success.
        const batches = (service.profile.high_frames + service.profile.decode_chunk_frames - 1) / service.profile.decode_chunk_frames + 1;
        for (0..batches) |batch| {
            const handle = failCandidateRead(rig, handles) catch |err| switch (err) {
                error.CandidateReadDidNotFail => {
                    try t.expectEqual(@as(usize, 0), try rig.run.control.controlTickV1(0));
                    const status = try rig.run.owner.deviceRecoveryStatusV1();
                    try t.expectEqual(.scheduled, status.stage);
                    try t.expect(status.failure == null and status.phase == null);
                    try t.expect(rig.run.renderer.renderFrame() < scheduled.restart_frame.?);
                    std.debug.print("recovery refill batch {d}: real cached PCM accepted before next read attempt\n", .{batch});
                    continue;
                },
                else => return err,
            };
            break :failed handle;
        }
        return error.ScheduledCandidateReadDidNotFail;
    };
    var accepted_failure = false;
    for (0..preparation_steps) |_| {
        // Zero applies only to real command ingress. Actual completion
        // acceptance and both integrated preparation passes still execute.
        try t.expectEqual(@as(usize, 0), try rig.run.control.controlTickV1(0));
        const status = try rig.run.owner.deviceRecoveryStatusV1();
        if (status.preparation_failure != null) {
            try t.expectEqual(.source_read, status.preparation_failure.?);
            try t.expectEqual(rt.streaming.stream.Failure.io, try service.failure(failed_handle));
            accepted_failure = true;
            break;
        }
        try t.expect(status.failure == null and status.stage == .scheduled);
        try t.expect(rig.run.renderer.renderFrame() + 32 < scheduled.restart_frame.?);
        try renderChecked(rig, 32, null, 0, false);
    }
    try t.expect(accepted_failure);
    try t.expectEqual(.retiring, rig.run.owner.device_stream_candidate.?.stage);
    try t.expectEqual(recovery_block, rig.run.owner.device_stream_candidate.?.block.?);
    const cancellation = rig.run.owner.device_stream_candidate.?.invalidation orelse return error.MissingQueuedCancellation;
    const cancel_intent = &rig.run.control.scheduled.intents[cancellation.index];
    try t.expectEqual(cancellation.generation, cancel_intent.generation);
    try t.expectEqual(@as(u8, 1), cancel_intent.state.load(.acquire)); // Prepared, not published.
    try t.expectEqual(recovery_block, cancel_intent.value.target);
    try t.expectEqual(@as(u32, 1), start_slot.invalidation_refs);
    try t.expectEqual(rig.run.control.scheduled.intent_read.load(.acquire), rig.run.control.scheduled.intent_write.load(.acquire));
    // Cancellation was submitted by the second preparation pass, but the
    // genuine zero ingress budget has not published it. Cancellation does not
    // revoke already-visible PCM: each retained group source still validates
    // and independently reports enough visible reserve for the first span.
    for (handles) |handle| {
        const source = try service.renderSource(handle);
        try t.expect(source.validate() and source.ready(0, 0));
        try t.expectEqual(@as(u64, 0), source.ring.consumed.load(.acquire));
        try t.expect(source.ring.renderProduced() >= 32);
    }
    // No intervening Control tick: actual Render reaches the published start
    // before consuming the still-queued cancellation. Check that span's PCM
    // against the independent full decode rather than a synthetic receipt.
    const first = rig.run.renderer.renderFrame();
    try t.expect(scheduled.restart_frame.? >= first and scheduled.restart_frame.? - first <= frame_budget);
    const steps = (scheduled.restart_frame.? - first + 255) / 256;
    for (0..steps) |_| try renderChecked(rig, @intCast(@min(256, scheduled.restart_frame.? - rig.run.renderer.renderFrame())), null, 0, false);
    try renderChecked(rig, 32, &oracle, scheduled.restart_frame.?, false);
    try t.expect(rig.run.renderer.musicGroup(recovery_group) != null);
    try t.expect(!rig.run.owner.device_stream_candidate.?.committed);
    // Genuine ordinary commands stand ahead of the automatic cleanup stop.
    // A positive one-command budget makes its retained queue reference real.
    for (0..8) |_| try rig.run.control.submitBus(.{ .bus = .sfx, .gain = 1, .ramp_frames = 0 });
    try t.expectEqual(@as(usize, 1), try rig.run.control.controlTickV1(1));
    const candidate = rig.run.owner.device_stream_candidate.?;
    try t.expect(candidate.committed);
    try t.expectEqual(scheduled.restart_frame.?, (try rig.run.owner.deviceRecoveryStatusV1()).phase.?.effective_frame);
    const stop = candidate.cleanup_stop orelse return error.MissingExactCleanupStop;
    try t.expectEqual(stop, rig.run.owner.pending.?.block);
    try t.expectEqual(.stop, rig.run.owner.pending.?.operation);
    try t.expect(rig.run.owner.pending.?.request_ticket == null);
    try t.expectEqual(generation, rig.run.owner.pending.?.generation);
    try t.expectEqual(.queued, rig.run.control.scheduled.slots[stop.index].state.load(.acquire));
    try t.expectEqual(@as(u32, 1), rig.run.control.scheduled.slots[stop.index].queue_refs);
    try t.expect(rig.run.backend.signalLost());
    try rig.run.backend.serviceDeviceLoss(.restart_at_bar);
    const epoch = rig.run.backend.adapter.device_epoch;
    try t.expectError(error.DrainPending, rig.run.backend.reopen(epoch));
    _ = try rig.run.control.controlTickV1(1);
    try t.expect(rig.run.owner.deviceEpochAcceptedV1(epoch));
    try rig.run.backend.reopen(epoch);
    try t.expectEqual(id, rig.run.owner.device_stream_candidate.?.window_id);
    try t.expectEqual(stop, rig.run.owner.device_stream_candidate.?.cleanup_stop.?);
    try t.expectEqual(@as(u32, 1), rig.run.control.scheduled.slots[stop.index].queue_refs);
    var drained = false;
    for (0..preparation_steps) |_| {
        _ = try rig.run.control.controlTickV1(1);
        try rig.workers();
        try renderChecked(rig, 32, null, 0, false);
        try inventory.check(rig);
        try t.expectEqual(id + 1, rig.run.owner.next_device_window_id);
        if (rig.run.owner.device_stream_candidate == null and rig.run.owner.pending == null) {
            drained = true;
            break;
        }
    }
    try t.expect(drained);
    try t.expectEqual(.free, rig.run.control.scheduled.slots[stop.index].state.load(.acquire));
    try t.expectEqual(@as(u32, 0), rig.run.control.scheduled.slots[stop.index].queue_refs);
    try t.expectEqual(@as(u32, 0), generation.preparation_leases);
    try t.expectEqual(@as(u32, 0), generation.pending_plan_leases);
    try t.expectEqual(@as(u32, 0), generation.windowCount());
    try t.expectEqual(@as(usize, 8), service.free_stream_count);
    try t.expect(provider.actual.binding != null);
    for (0..8) |_| {
        try rig.settle();
        try renderChecked(rig, 32, null, 0, false);
        try t.expect((try rig.run.owner.deviceRecoveryStatusV1()).restart_frame == null);
        try t.expectEqual(@as(usize, 0), rig.run.renderer.activeVoiceCount());
    }
}
fn finishLostRig(rig: *f.Rig) !void {
    // Every byte-provider callback uses the same registered Worker thread,
    // including retirement after Control teardown. No device reopen is needed.
    try t.expect(rig.worker == null and rig.held_job == null);
    if (!rig.run.backend.lost) return rig.finish();
    rig.run.owner.shutdown() catch |err| {
        if (err != error.CommandQueueFull and err != error.DrainPending) return err;
    };
    for (0..64) |_| {
        try rig.workers();
        try rig.run.pump();
        if (rig.run.control.scheduled.shutdown_requested.load(.acquire)) try rig.run.backend.drainShutdown();
        try accounting(rig);
        if (rig.run.owner.device_stream_candidate == null and rig.run.owner.device_event == null and rig.run.owner.pending == null) break;
    }
    var destroyed = false;
    for (0..f.resource_count * 3 + 32) |_| {
        const report = rig.run.owner.destroyQuiescent() catch |err| switch (err) {
            error.DrainPending => {
                try rig.workers();
                if (!rig.run.owner.control_torn_down) {
                    try rig.run.pump();
                    try rig.run.backend.drainShutdown();
                    try accounting(rig);
                }
                continue;
            },
            else => return err,
        };
        try t.expectEqual(@as(u64, 0), report.sample_leases);
        try t.expectEqual(@as(u64, 0), report.live_instances);
        destroyed = true;
        break;
    }
    try t.expect(destroyed);
    // destroy() checks real source/token close balance, unbind ordering and
    // Worker ownership before freeing the actual bank-backed provider.
    for (rig.providers) |provider| if (provider) |value| try value.destroy();
    a.destroy(rig.run.renderer);
    a.destroy(rig.run.control);
    a.destroy(rig.run);
    a.destroy(rig);
}

fn expectShutdownRenderRejected(rig: *f.Rig) !void {
    const before = rig.run.backend.adapter.accounting();
    const frame = rig.run.renderer.renderFrame();
    try t.expectError(error.InvalidState, rig.run.backend.drainShutdown());
    try t.expectEqual(frame, rig.run.renderer.renderFrame());
    try t.expectEqualDeep(before, rig.run.backend.adapter.accounting());
}

test "closed-device streamed shutdown consumes its actual reserved command before quiescent Render and exact cleanup" {
    const bytes = try build();
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    var sample = try rt.SampleOwner.init(&.{ 0, 0 });
    errdefer sample.retire();
    const rig = try createRig();
    var finished = false;
    defer if (!finished) finishLostRig(rig) catch unreachable;
    const provider = try rig.addProvider(0, bytes);
    try loadRig(rig, bytes, provider);
    try rig.start();
    const sfx = try rig.run.control.reserveInstance();
    try rig.run.control.submitPlay(.{ .instance = sfx, .owner = &sample, .params = .{ .loop = true, .bus = .sfx } });
    try rig.settle();
    try renderChecked(rig, 128, &oracle, rig.start_frame, false);
    try rig.settle();
    try t.expect(rig.run.control.desired[sfx.index].active);
    var inventory: Inventory = .{};
    _ = try lose(rig, .restart_at_bar);
    const id = try opening(rig, false, &inventory);
    try rig.workers();
    try rig.run.pump();
    const generation = rig.run.owner.generation.?;
    const service = rig.run.owner.owned_streaming.?;
    const binding = provider.actual.binding.?.token;
    const handles = try candidateHandles(rig, id);
    var refs: u64 = 0;
    for (handles) |handle| refs += service.slots[handle.index].visibility_refs;
    try t.expect(refs >= f.stem_count);
    try t.expect(service.publication_head.load(.acquire) > service.publication_read.load(.acquire));
    const held = try service.renderSource(handles[0]);
    try t.expectEqual(@as(u32, 0), held.ring.references.load(.acquire));
    try held.retain();
    var retained = true;
    defer if (retained) held.release();
    // All repeated commands carry a current real SFX instance. No positions,
    // queue counts, scheduler cells or readiness values are assigned by tests.
    for (0..rt.reserved_command_capacity) |_| try rig.run.control.submitStop(.{ .instance = sfx, .fade_frames = 0 });
    try t.expectError(error.CommandQueueFull, rig.run.control.submitStop(.{ .instance = sfx, .fade_frames = 0 }));
    try t.expect(rig.run.backend.signalLost());
    try rig.run.backend.serviceDeviceLoss(.restart_at_bar);
    const epoch = rig.run.backend.adapter.device_epoch;
    try t.expect(rig.run.owner.device_event != null and rig.run.backend.lost);
    try t.expectError(error.CommandQueueFull, rig.run.owner.shutdown());
    try t.expect(rig.run.owner.shutdown_requested.load(.acquire));
    try t.expect(rig.run.owner.deviceEpochAcceptedV1(epoch));
    try t.expect(rig.run.owner.device_event == null);
    try t.expectEqual(id, rig.run.owner.device_stream_candidate.?.window_id);
    try t.expectEqual(.retiring, rig.run.owner.device_stream_candidate.?.stage);
    try t.expect(!rig.run.control.shutdown_submitted.load(.acquire));
    try t.expect(!rig.run.control.scheduled.shutdown_requested.load(.acquire));
    try expectShutdownRenderRejected(rig);
    try t.expectEqual(@as(usize, 0), try rig.run.control.controlTickV1(0));
    try t.expect(!rig.run.control.shutdown_submitted.load(.acquire));
    try t.expect(!rig.run.control.scheduled.shutdown_requested.load(.acquire));
    try t.expectEqual(@as(u32, 1), generation.preparation_leases);
    // First drain only the genuinely queued stops. The collect-phase shutdown
    // attempt was still full and may not impersonate an accepted shutdown.
    try t.expectEqual(@as(usize, rt.reserved_command_capacity), try rig.run.control.controlTickV1(rt.max_control_drain));
    try t.expect(!rig.run.control.shutdown_submitted.load(.acquire));
    try t.expect(!rig.run.control.scheduled.shutdown_requested.load(.acquire));
    // With actual space available, the next zero-budget tick queues shutdown
    // without consuming it. That second state still cannot authorize Render.
    try t.expectEqual(@as(usize, 0), try rig.run.control.controlTickV1(0));
    try t.expect(rig.run.control.shutdown_submitted.load(.acquire));
    try t.expect(!rig.run.control.scheduled.shutdown_requested.load(.acquire));
    try expectShutdownRenderRejected(rig);
    try t.expectEqual(@as(usize, 1), try rig.run.control.controlTickV1(1));
    try t.expect(rig.run.control.shutdown_applied);
    try t.expect(rig.run.control.scheduled.shutdown_requested.load(.acquire));
    const before = rig.run.backend.adapter.accounting();
    const frontier = rig.run.renderer.renderFrame();
    try rig.run.backend.drainShutdown();
    const after = rig.run.backend.adapter.accounting();
    try t.expectEqual(frontier + 32, rig.run.renderer.renderFrame());
    try t.expectEqual(before.generated_frames + 32, after.generated_frames);
    try t.expectEqual(before.flushed_frames + 32, after.flushed_frames);
    try t.expectEqual(before.submitted_frames, after.submitted_frames);
    try t.expect(rig.run.backend.lost);
    try accounting(rig);
    for (0..8) |_| {
        try rig.workers();
        try rig.run.backend.drainShutdown();
        try rig.run.pump();
        try t.expectEqual(id, rig.run.owner.device_stream_candidate.?.window_id);
        try t.expect(generation.requestWindowCountScoped(.device_recovery, id) != 0);
        try t.expectEqual(@as(u32, 1), generation.preparation_leases);
        try t.expectEqual(binding, provider.actual.binding.?.token);
        try t.expectEqual(@as(usize, 0), provider.actual.counts.closed);
        try inventory.check(rig);
    }
    held.release();
    retained = false;
    for (0..preparation_steps) |_| {
        try rig.workers();
        try rig.run.backend.drainShutdown();
        try rig.run.pump();
        try accounting(rig);
        if (rig.run.owner.device_stream_candidate == null) break;
    }
    try t.expect(rig.run.owner.device_stream_candidate == null);
    try t.expectEqual(.stopped, (try rig.run.owner.deviceRecoveryStatusV1()).stage);
    try t.expectEqual(@as(u32, 0), generation.windowCount());
    try t.expectEqual(@as(u32, 0), generation.preparation_leases);
    try t.expectEqual(@as(u32, 0), generation.pending_plan_leases);
    try t.expectEqual(@as(usize, 8), service.free_stream_count);
    try t.expectEqual(@as(usize, 8), service.free_job_count);
    try t.expectEqual(service.publication_head.load(.acquire), service.publication_tail.load(.acquire));
    try t.expectEqual(std.Thread.getCurrentId(), rig.run.owner.worker_thread.?);
    try finishLostRig(rig);
    finished = true;
    try t.expectEqual(@as(u32, 1), sample.referenceCount());
    sample.retire();
    try t.expect(sample.canDestroy());
}

const DirectRouteSource = struct {
    const compiler = @import("sme-compiler");
    const media = @import("sme-media-pipeline");
    reads: usize = 0,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *DirectRouteSource = @ptrCast(@alignCast(raw));
        const path = std.mem.concat(allocator, u8, &.{ "tests/fixtures/sme/readiness_causal/four_stem/", input.path }) catch return error.OutOfMemory;
        defer allocator.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(t.io, path, allocator, .limited(limit)) catch return error.SourceReadFailed;
        self.reads += 1;
        return bytes;
    }
    fn build() ![]u8 {
        const chunked = try std.mem.replaceOwned(u8, a, f.authored_source, "max_chunk_bytes=262144", "max_chunk_bytes=65536");
        defer a.free(chunked);
        const capable = try std.mem.replaceOwned(u8, a, chunked, "\"selection\",\"bus\"", "\"selection\",\"transitions\",\"bus\"");
        defer a.free(capable);
        const text = try std.mem.concat(a, u8, &.{ capable,
            \\
            \\[[transitions]]
            \\id="explore-to-tension"
            \\from="explore"
            \\to="tension"
            \\selector="tension-fixed"
            \\source_exit="explore-exit"
            \\target_entry="tension-entry"
            \\sync="authored_exit_cue"
            \\fallback="reject"
            \\paths={first=0,count=1}
            \\[[transition_paths]]
            \\id="explore-to-tension-direct"
            \\transition="explore-to-tension"
            \\source_exit="explore-exit"
            \\target_entry="tension-entry"
            \\handoff="hard_cut"
            \\[[fills]]
            \\id="explore-to-tension-zero-steps"
            \\source_exit="explore-exit"
            \\target_entry="tension-entry"
            \\steps={first=0,count=0}
            \\
        });
        defer a.free(text);
        var input: DirectRouteSource = .{};
        var pipeline: media.Pipeline = .{ .resolver = .{ .context = &input, .read = read } };
        var registry: compiler.Registry = .{};
        try registry.registerMediaProviderContext(pipeline.provider());
        try @import("sme-tempo").install(&registry);
        try @import("sme-selection-compiler").install(&registry);
        try @import("sme-transition-compiler").install(&registry);
        try @import("sme-bus-compiler").install(&registry);
        var result = try registry.buildSource(a, text);
        errdefer result.deinit();
        var loaded = try f.bank.MusicBank.load(a, result.bytes);
        defer loaded.deinit();
        try t.expectEqual(@as(usize, f.resource_count), input.reads);
        try t.expectEqual(@as(usize, 1), loaded.tables.transitions.len);
        try t.expectEqual(@as(usize, 1), loaded.tables.transition_paths.len);
        try t.expectEqual(@as(usize, 1), loaded.tables.fills.len);
        try t.expectEqual(f.bank.schema.none, loaded.tables.transitions[0].fill);
        try t.expectEqual(f.bank.schema.none, loaded.tables.transition_paths[0].fill);
        try t.expectEqual(@as(u32, 0), loaded.tables.fills[0].steps.count);
        for (loaded.tables.chunks) |chunk| try t.expect(chunk.byte_length <= media_fixture.profile().max_encoded_chunk_bytes);
        for (loaded.tables.segments) |segment| {
            try t.expectEqual(@as(u32, f.stem_count), segment.layers.count);
            try t.expectEqual(@as(u64, 0), segment.loop_start);
            try t.expectEqual(f.loop_frames, segment.loop_end);
        }
        a.free(result.report.storage_decisions);
        return result.bytes;
    }
};

test "completed ordinary streamed DIRECT is rejected even with transport epoch and source incarnation one" {
    const bytes = try DirectRouteSource.build();
    defer a.free(bytes);
    var source_oracle = try f.Oracle.decode(bytes);
    defer source_oracle.deinit();
    const target_segment = try f.bank.schema.music.hashName("tension-loop");
    var target_oracle = try f.Oracle.decodeSegment(bytes, target_segment);
    defer target_oracle.deinit();
    const rig = try createRig();
    defer rig.finish() catch unreachable;
    const provider = try rig.addProvider(0, bytes);
    try loadRig(rig, bytes, provider);
    try rig.start();
    const initial_group = rig.run.owner.active_group.?;
    const generation = rig.run.owner.generation.?;
    const service = rig.run.owner.owned_streaming.?;
    const binding = provider.actual.binding.?.token;
    const target_state: music.MusicStateId = @enumFromInt(try f.bank.schema.music.hashName("tension"));
    const ticket = try rig.run.owner.submitV1(rig.run.bank.?, .{ .set_state = .{ .state = target_state } });
    var inventory: Inventory = .{};
    // The authentic authored exit is exactly one eight-second source loop.
    // Both sides of the real hard cut have independent full-decode oracles.
    const entry = rig.start_frame + f.loop_frames;
    try advanceChecked(rig, entry, &source_oracle, rig.start_frame, false, true, &inventory);
    try renderChecked(rig, 32, &target_oracle, entry, false);
    try rig.settle();
    var accepted: usize = 0;
    var terminal: usize = 0;
    for (0..16) |_| {
        const receipt = (try rig.run.owner.pollReceiptV1()) orelse break;
        try t.expectEqual(ticket, receipt.ticket);
        switch (receipt.event) {
            .accepted => accepted += 1,
            .terminal => |outcome| {
                terminal += 1;
                try t.expect(outcome == .executed);
                try t.expectEqual(entry, outcome.executed.effective_frame);
            },
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    try t.expectEqual(@as(usize, 1), terminal);
    try t.expect((try rig.run.owner.pollReceiptV1()) == null);
    try advanceChecked(rig, entry + service.profile.ring_frames, &target_oracle, entry, false, true, &inventory);
    const group = rig.run.renderer.musicGroup(rig.run.owner.active_group.?) orelse return error.MissingTargetGroup;
    try t.expect(!group.handle.eql(initial_group));
    try t.expectEqual(target_segment, group.segment);
    try t.expectEqual(@as(u64, 1), group.source_incarnation);
    try t.expectEqual(@as(u64, 1), generation.transport.transport_epoch);
    try t.expectEqual(.playing, group.state);
    try t.expectEqual(@as(u16, f.stem_count), group.layer_count);
    try t.expect(rig.run.owner.pending == null and rig.run.owner.fill_continuation == null);
    try t.expect(rig.run.owner.device_stream_entry_seen);
    try t.expect(rig.run.owner.device_stream_origin == null);
    var opens: OpenAudit = .{};
    service.readiness_lifecycle_sink = .{ .context = &opens, .emit = OpenAudit.emit };
    defer service.readiness_lifecycle_sink = null;
    _ = try lose(rig, .restart_at_bar);
    var rejected = false;
    for (0..preparation_steps) |_| {
        try rig.settle();
        const status = try rig.run.owner.deviceRecoveryStatusV1();
        try t.expect(status.restart_frame == null and status.phase == null);
        try t.expect(rig.run.owner.device_stream_candidate == null);
        if (status.stage == .policy_required) {
            try t.expectEqual(.unsupported_profile, status.failure.?);
            try t.expect(status.preparation_failure == null);
            rejected = true;
            break;
        }
        try renderChecked(rig, 32, null, 0, false);
    }
    try t.expect(rejected);
    try t.expectEqual(@as(usize, 0), opens.calls);
    try t.expectEqual(@as(u64, 1), rig.run.owner.next_device_window_id);
    try t.expectEqual(binding, provider.actual.binding.?.token);
    try t.expectEqual(@as(usize, 0), provider.actual.counts.closed);
}

test "two completed streamed device restarts preserve initial DIRECT provenance through new exact groups" {
    const bytes = try build();
    defer a.free(bytes);
    var oracle = try f.Oracle.decode(bytes);
    defer oracle.deinit();
    const rig = try createRig();
    defer rig.finish() catch unreachable;
    const provider = try rig.addProvider(0, bytes);
    try loadRig(rig, bytes, provider);
    try rig.start();
    const generation = rig.run.owner.generation.?;
    const service = rig.run.owner.owned_streaming.?;
    const binding = provider.actual.binding.?.token;
    const initial_group = rig.run.owner.active_group.?;
    const initial_handles = try sourceHandles(rig);
    try t.expect(rig.run.owner.device_stream_origin.?.group.eql(initial_group));
    try t.expectEqual(generation.runtime_generation, rig.run.owner.device_stream_origin.?.generation);
    var inventory: Inventory = .{};
    _ = try lose(rig, .restart_at_bar);
    const first_id = try opening(rig, false, &inventory);
    const first = try prepare(rig, rig.start_frame, false, &inventory);
    try finishRecovery(rig, first, &oracle, &inventory);
    const recovered_group = rig.run.owner.active_group.?;
    const recovered_handles = try sourceHandles(rig);
    try t.expect(!recovered_group.eql(initial_group));
    try t.expect(rig.run.owner.device_stream_origin.?.group.eql(recovered_group));
    try t.expectEqual(generation.runtime_generation, rig.run.owner.device_stream_origin.?.generation);
    try t.expect(rig.run.owner.device_stream_candidate == null);
    const second_loss = try lose(rig, .restart_at_bar);
    try t.expectEqual(first.device_epoch + 1, second_loss.device_epoch);
    try t.expect(rig.run.owner.device_recovery_state.?.physical.?.group.eql(recovered_group));
    const second_id = try opening(rig, false, &inventory);
    try t.expectEqual(first_id + 1, second_id);
    try expectFresh(rig, second_id, recovered_handles, false);
    const second = try prepare(rig, first.restart_frame.?, false, &inventory);
    try finishRecovery(rig, second, &oracle, &inventory);
    const final_group = rig.run.owner.active_group.?;
    try t.expect(!final_group.eql(recovered_group) and !final_group.eql(initial_group));
    try t.expect(rig.run.owner.device_stream_origin.?.group.eql(final_group));
    try t.expectEqual(generation.runtime_generation, rig.run.owner.device_stream_origin.?.generation);
    try t.expectEqual(generation, rig.run.owner.generation.?);
    try t.expectEqual(service, rig.run.owner.owned_streaming.?);
    try t.expectEqual(@as(u64, 1), generation.transport.transport_epoch);
    try t.expectEqual(@as(u64, 1), rig.run.owner.active_source_incarnation);
    try t.expectEqual(binding, provider.actual.binding.?.token);
    try t.expectEqual(@as(usize, 1), provider.actual.counts.binds);
    try t.expectEqual(@as(usize, 0), provider.actual.counts.closed);
    for (initial_handles) |handle| try t.expectError(error.StaleStream, service.openOptions(handle));
    for (recovered_handles) |handle| try t.expectError(error.StaleStream, service.openOptions(handle));
    try t.expectEqual(@as(u32, f.stem_count), generation.windowCount());
    try t.expectEqual(@as(u32, 0), generation.preparation_leases);
    try t.expectEqual(@as(u32, 0), generation.pending_plan_leases);
    try t.expectEqual(@as(usize, 4), service.free_stream_count);
    try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
}
