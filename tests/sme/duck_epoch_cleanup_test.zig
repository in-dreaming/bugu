//! Checked cleanup consumption across an actual resident-owner pause. The base
//! bank loader does not yet admit policy banks: public prepareDuckEnd composition
//! is a separate required gate, not simulated by this internal consumer.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const f = @import("sme-runtime-v1-fixture");
const br = rt.bus_runtime;
const life = rt.duck_lifetime;
const t = std.testing;
const a = t.allocator;

fn inTick(run: *f.Run, value: anytype, comptime action: anytype) !void {
    const Hook = struct {
        run: *f.Run,
        value: @TypeOf(value),
        failure: ?anyerror = null,
        called: bool = false,
        fn call(raw: *anyopaque, stage: audio.music.MusicRuntime.TickStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .after_prepare) return;
            self.called = true;
            action(self.value, self.run.owner.tick_scope.?) catch |err| { self.failure = err; };
        }
    };
    var hook: Hook = .{ .run = run, .value = value };
    run.owner.test_tick_hook = .{ .context = &hook, .call = Hook.call };
    defer run.owner.test_tick_hook = null;
    try run.pump();
    try t.expect(hook.called);
    if (hook.failure) |err| return err;
}
const Scenario = struct {
    run: *f.Run,
    graph: br.Handle,
    lease: br.Manager.DuckLease = undefined,
    lease_prepared: bool = false,
    diagnostic_stage: []const u8 = "allocated",
    original: life.Identity = undefined,
    begin: ?rt.scheduler.Handle = null,
    end: ?rt.scheduler.Handle = null,
    install: ?rt.scheduler.Handle = null,
    end_frame: u64 = 0,
    begin_execution_frame: u64 = 0,
    authorization: ?rt.DuckCleanupAuthorization = null,
    defect: enum { none, bank_incarnation, device } = .none,

    fn create(defect: @FieldType(Scenario, "defect")) !Scenario {
        const run = try f.Run.create(.{ .control_driver = .integrated });
        errdefer run.finish() catch |cleanup_error| std.debug.print("DUCK-EPOCH-DIAGNOSTIC owner_cleanup_error={s}\n", .{@errorName(cleanup_error)});
        try run.load();
        const graph = try run.control.prepareBusGraph(a, .{ .buses = &.{.{ .id = 1, .layout = rt.channel_layout.stereo }}, .output_bus = 1 }, .{}, .{ .music_bus = 1 });
        var self: Scenario = .{ .run = run, .graph = graph, .defect = defect };
        errdefer |first_error| {
            std.debug.print("DUCK-EPOCH-DIAGNOSTIC first_error={s} stage={s} accounting={any}\n", .{ @errorName(first_error), self.diagnostic_stage, run.backend.adapter.accounting() });
            self.disposeResources() catch |cleanup_error| std.debug.print("DUCK-EPOCH-DIAGNOSTIC resource_cleanup_error={s}\n", .{@errorName(cleanup_error)});
        }
        // Real graph installation requires quiescent voices. Its actual receipt
        // precedes public start; no fabricated graph-active or clock state.
        self.diagnostic_stage = "quiescent-before-install";
        try t.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
        try inTick(run, &self, Scenario.installAt);
        try self.renderTo(self.end_frame + 1);
        const installed = (try run.control.scheduleResult(self.install.?)).?;
        self.diagnostic_stage = "installed-receipt";
        try t.expectEqual(.success, installed.receipts[0].result);
        try t.expectEqual(self.end_frame, installed.receipts[0].effective_frame);
        try t.expect((try run.control.bus_manager.?.get(graph)).active.load(.acquire));
        try run.control.releaseSchedule(self.install.?);
        self.install = null;
        _ = try run.start();
        self.diagnostic_stage = "public-start";
        try t.expectEqual(.playing, (try run.owner.snapshotV1()).state);
        try inTick(run, &self, Scenario.beginAt);
        try self.renderTo(self.end_frame + 1);
        const begun = (try run.control.scheduleResult(self.begin.?)).?;
        self.diagnostic_stage = "begun-receipt";
        try t.expectEqual(.success, begun.receipts[0].result);
        try t.expectEqual(self.end_frame, begun.receipts[0].effective_frame);
        self.begin_execution_frame = begun.receipts[0].effective_frame;
        try t.expect(self.original.accepted.accepted_control_frame <= self.begin_execution_frame);
        try t.expectEqual(life.State.active, (try run.control.bus_manager.?.ducks.get(self.lease.handle)).cell.state.load(.acquire));
        self.diagnostic_stage = "audible-complete-pulse-period";
        // The real bank has sparse eight-sample pulses. Cover at least one
        // complete authored period of both calm stems, not an arbitrary gap.
        const witness_frames = @max(f.source.pulses[f.source.sound_calm_a_index].period, f.source.pulses[f.source.sound_calm_b_index].period);
        const submitted_before = run.backend.adapter.accounting().submitted_frames;
        const pcm = try run.render(witness_frames);
        defer a.free(pcm);
        try t.expectEqual(@as(u64, witness_frames), run.backend.adapter.accounting().submitted_frames - submitted_before);
        try t.expect(f.peak(pcm) > 0.0001);
        try run.pump();
        return self;
    }
    fn command(self: *Scenario, frame: u64, payload: rt.ScheduledPayload) !rt.ScheduledCommand {
        // The base owner has no public/test plan allocator seam. This is exactly
        // its private takePlan arithmetic, under its actual owned prepare hook;
        // never a second namespace or a manually advanced scheduler frontier.
        try self.run.owner.tick_scope.?.requirePhase(.prepare);
        try t.expect(self.run.owner.control_guard.load(.acquire));
        const plan = self.run.owner.next_plan_id;
        self.run.owner.next_plan_id = try std.math.add(u64, plan, 1);
        return .{ .identity = .{ .command_id = plan, .token = .{ .context = @enumFromInt(self.run.bank.?.context), .transport_epoch = @enumFromInt(self.run.owner.generation.?.transport.transport_epoch), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(self.run.bank.?.asset_generation) }, .phase_order = 0, .execute_frame = frame, .group_id = plan }, .payload = payload };
    }
    fn renderTo(self: *Scenario, frame: u64) !void {
        // Delivery can consume already-generated pending PCM without advancing
        // Render. Observe the real frontier after every bounded delivery/pump.
        for (0..16) |_| {
            const current = self.run.renderer.renderFrame();
            if (current >= frame) break;
            const pending = self.run.backend.adapter.accounting().pending_frames;
            const needed = try std.math.add(u64, frame - current, pending);
            const delivery: u32 = @intCast(@min(needed, self.run.backend.adapter.quantum_frames));
            const pcm = try self.run.render(delivery);
            a.free(pcm);
            try self.run.pump();
        }
        try t.expect(self.run.renderer.renderFrame() >= frame);
        try self.run.pump();
    }
    fn awaitSchedule(self: *Scenario, handle: rt.scheduler.Handle, through: u64) !rt.ScheduleResult {
        for (0..16) |_| {
            if (try self.run.control.scheduleResult(handle)) |result| return result;
            try self.renderTo(@max(through, self.run.renderer.renderFrame() + 1));
        }
        return error.TestUnexpectedResult;
    }
    fn installAt(self: *Scenario, scope: rt.ControlRuntime.TickV1) !void {
        self.end_frame = try self.run.control.earliestPlanFrame();
        self.install = try scope.prepareSchedule(self.end_frame, self.end_frame + 1, &.{try self.command(self.end_frame, .{ .graph_install = .{ .graph = self.graph } })});
        try scope.submitSchedule(self.install.?);
    }
    fn beginAt(self: *Scenario, scope: rt.ControlRuntime.TickV1) !void {
        const position = try scope.position(self.run.owner.control_frame);
        const bank = self.run.bank.?;
        self.original = .{ .request_id = 800001, .accepted = .{ .accepted_control_frame = position.accepted_control_frame, .control_tick = position.control_tick, .input_order = position.input_order }, .context = bank.context, .bank_context = bank.context, .bank_index = bank.handle.index, .bank_handle_generation = bank.handle.generation + @as(u32, @intFromBool(self.defect == .bank_incarnation)), .asset_generation = bank.asset_generation, .transport_epoch = self.run.owner.generation.?.transport.transport_epoch, .device_epoch = self.run.owner.generation.?.transport.device_epoch + @as(u64, @intFromBool(self.defect == .device)), .external_id = 700001, .graph = .{ .context = self.graph.context, .index = self.graph.index, .generation = self.graph.generation }, .bus = 1, .dsp_id = 101 };
        self.lease = try scope.prepareTrackedDuck(self.graph, self.original, .{ .id = 101, .reduction_db = 6, .attack_frames = 0, .hold_frames = 480000, .release_frames = 0 });
        self.lease_prepared = true;
        const frame = try self.run.control.earliestPlanFrame();
        self.end_frame = frame;
        self.begin = try scope.prepareSchedule(frame, frame + 1, &.{try self.command(frame, .{ .graph_targets = .{ .batch = self.lease.begin_batch } })});
        try scope.submitSchedule(self.begin.?);
    }
    fn pause(self: *Scenario) !void {
        _ = try self.run.owner.submitV1(self.run.bank.?, .pause);
        try self.run.pump();
        for (0..4) |_| try self.renderTo(self.run.renderer.renderFrame() + 256);
        try t.expectEqual(.paused, (try self.run.owner.snapshotV1()).state);
        try t.expect(self.run.owner.generation.?.transport.transport_epoch > self.original.transport_epoch);
        try t.expectEqual(self.run.owner.generation.?.transport.transport_epoch, self.run.control.scheduled.transport_epoch);
        try t.expect((try self.run.control.musicVoiceObservation(self.run.owner.active_group.?)).paused);
        const pcm = try self.run.render(32);
        defer a.free(pcm);
        try t.expectEqual(@as(f32, 0), f.peak(pcm));
        try self.run.pump();
    }
    fn acceptEnd(self: *Scenario, scope: rt.ControlRuntime.TickV1) !void {
        self.authorization = .{ .handle = self.lease.handle, .transport_epoch = self.run.owner.generation.?.transport.transport_epoch, .device_epoch = self.run.owner.generation.?.transport.device_epoch, .accepted = try scope.position(self.run.owner.control_frame) };
    }
    fn prepareEnd(self: *Scenario, scope: rt.ControlRuntime.TickV1) !void {
        self.end_frame = try self.run.control.earliestPlanFrame();
        const cmd = try self.command(self.end_frame, .{ .graph_targets = .{ .batch = self.lease.end_batch, .duck_cleanup = self.authorization.? } });
        self.end = try scope.prepareSchedule(self.end_frame, self.end_frame + 1, &.{cmd});
        const block = &(try self.run.control.scheduled.get(self.end.?)).block;
        var canonical: [2048]u8 = undefined;
        const bytes = try rt.encodeScheduledBlock(block, &canonical);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        try t.expectEqualSlices(u8, &block.content_hash, &digest);
        try scope.submitSchedule(self.end.?);
    }
    fn retireAt(self: *Scenario, scope: rt.ControlRuntime.TickV1) !void {
        self.end_frame = try self.run.control.earliestPlanFrame();
        self.install = try scope.prepareSchedule(self.end_frame, self.end_frame + 1, &.{try self.command(self.end_frame, .{ .graph_retire = .{ .graph = self.graph } })});
        try scope.submitSchedule(self.install.?);
    }
    fn settleSchedule(self: *Scenario, handle: rt.scheduler.Handle) !void {
        if (try self.run.control.scheduleResult(handle) == null) {
            const intent = try self.run.control.cancelSchedule(.{ .target = handle, .requested_frame = self.run.renderer.renderFrame() });
            try self.run.pump();
            try self.renderTo(self.run.renderer.renderFrame() + 256);
            if (intent) |value| _ = (try self.run.control.cancellationResult(value)).?;
        }
    }
    fn disposeResources(self: *Scenario) !void {
        // Retire only after a genuine public stop and actual zero-voice drain.
        // This also unwinds a constructor failure before the scenario escapes.
        if (self.run.owner.active_group != null) {
            _ = try self.run.owner.submitV1(self.run.bank.?, .{ .stop = .emergency_ramp });
            try self.run.pump();
            var drained = false;
            for (0..16) |_| {
                try self.renderTo(self.run.renderer.renderFrame() + 256);
                if (self.run.renderer.activeVoiceCount() == 0 and (try self.run.owner.snapshotV1()).state == .ready) {
                    drained = true;
                    break;
                }
            }
            try t.expect(drained);
        }
        try t.expectEqual(@as(usize, 0), self.run.renderer.activeVoiceCount());
        if (self.install) |handle| {
            try self.settleSchedule(handle);
            try self.run.control.releaseSchedule(handle);
            self.install = null;
        }
        if ((try self.run.control.bus_manager.?.get(self.graph)).active.load(.acquire)) {
            try inTick(self.run, self, Scenario.retireAt);
            try self.renderTo(self.end_frame + 1);
            const retired = try self.awaitSchedule(self.install.?, self.end_frame + 1);
            try t.expectEqual(.success, retired.receipts[0].result);
            try self.run.control.releaseSchedule(self.install.?);
            self.install = null;
        }
        if (self.end) |handle| {
            try self.settleSchedule(handle);
            try self.run.control.releaseSchedule(handle);
            self.end = null;
        }
        if (self.begin) |handle| {
            try self.settleSchedule(handle);
            try self.run.control.releaseSchedule(handle);
            self.begin = null;
        }
        if (self.lease_prepared) {
            _ = try self.run.control.consumeDuckTerminal(self.lease.handle);
            try self.run.control.releaseTrackedDuck(self.lease.handle);
            self.lease_prepared = false;
        }
        try self.run.control.releaseBusGraph(self.graph);
    }
    fn finish(self: *Scenario) !void {
        try self.disposeResources();
        try self.run.finish();
    }
};
const Resources = struct {
    blocks: usize = 0,
    plans: usize = 0,
    fences: usize = 0,
    stop_credits: usize,
    duck_refs: u16,
    batch_refs: u16,
    end_pending: bool,
    next_batch: u64,
    fn read(self: *Scenario) !Resources {
        const control = self.run.control;
        const duck = try control.bus_manager.?.ducks.get(self.lease.handle);
        var result: Resources = .{ .stop_credits = control.bus_manager.?.ducks.stopCredits(), .duck_refs = duck.references, .batch_refs = (try control.bus_manager.?.batch(self.lease.end_batch)).references, .end_pending = duck.end_pending, .next_batch = control.scheduled.next_batch_id };
        for (&control.scheduled.slots) |*slot| if (slot.state.load(.acquire) != .free) { result.blocks += 1; };
        for (&control.scheduled.plans) |*plan| if (plan.active) { result.plans += 1; };
        for (&control.scheduled.fences) |*fence| if (fence.references != 0) { result.fences += 1; };
        return result;
    }
};
fn reject(self: *Scenario, scope: rt.ControlRuntime.TickV1, expected: anyerror, command: rt.ScheduledCommand) !void {
    const before = try Resources.read(self);
    const usage = self.run.control.bus_manager.?.usage();
    try t.expectError(expected, scope.prepareSchedule(command.identity.execute_frame, command.identity.execute_frame + 1, &.{command}));
    try t.expectEqualDeep(before, try Resources.read(self));
    try t.expectEqualDeep(usage, self.run.control.bus_manager.?.usage());
    try t.expectEqualDeep(self.original, (try self.run.control.bus_manager.?.ducks.get(self.lease.handle)).cell.identity);
}

test "TASK015 checked retained end executes in current epoch after actual music pause" {
    var self = try Scenario.create(.none);
    defer self.finish() catch unreachable;
    try self.pause();
    try inTick(self.run, &self, Scenario.acceptEnd);
    const accepted = self.authorization.?.accepted;
    try t.expect(accepted.control_tick > self.original.accepted.control_tick);
    try t.expect(accepted.accepted_control_frame >= self.begin_execution_frame);
    try t.expect(self.authorization.?.transport_epoch > self.original.transport_epoch);
    // A later real prepare tick consumes the retained acceptance unchanged.
    try self.renderTo(self.run.renderer.renderFrame() + 32);
    try inTick(self.run, &self, Scenario.prepareEnd);
    try t.expectEqualDeep(accepted, self.authorization.?.accepted);
    try t.expectEqual(@as(usize, 0), self.run.control.bus_manager.?.ducks.stopCredits());
    try self.renderTo(self.end_frame + 1);
    const result = (try self.run.control.scheduleResult(self.end.?)).?;
    try t.expectEqual(.success, result.receipts[0].result);
    try t.expectEqual(self.end_frame, result.receipts[0].effective_frame);
    const terminal = (try self.run.control.consumeDuckTerminal(self.lease.handle)).?;
    try t.expectEqual(life.Reason.ended, terminal.reason);
    try t.expectEqual(result.receipts[0].effective_frame, terminal.frame);
    try t.expectEqual(self.begin_execution_frame, terminal.begin.execute_frame);
    try t.expectEqualDeep(self.original, terminal.identity);
    try t.expectEqual(self.original.transport_epoch, terminal.identity.transport_epoch);
    // Delayed begin/end schedule receipts still pin this exact incarnation.
    try t.expectError(error.DuckDrainPending, self.run.control.releaseTrackedDuck(self.lease.handle));
    try t.expectError(error.DuckBusy, self.run.control.prepareTrackedDuck(self.graph, self.original, .{ .id = 101, .reduction_db = 6 }));
}

test "TASK015 raw end cannot borrow epoch authority and old token retains Render rejection" {
    var self = try Scenario.create(.none);
    defer self.finish() catch unreachable;
    try self.pause();
    const Probe = struct {
        fn check(s: *Scenario, scope: rt.ControlRuntime.TickV1) !void {
            const frame = try s.run.control.earliestPlanFrame();
            var cmd = try s.command(frame, .{ .graph_targets = .{ .batch = s.lease.end_batch } });
            try reject(s, scope, error.InvalidDuckIdentity, cmd);
            cmd.identity.token.transport_epoch = @enumFromInt(s.original.transport_epoch);
            s.end_frame = frame;
            s.end = try scope.prepareSchedule(frame, frame + 1, &.{cmd});
            try scope.submitSchedule(s.end.?);
        }
    };
    try inTick(self.run, &self, Probe.check);
    try self.renderTo(self.end_frame + 1);
    try t.expect((try self.run.control.scheduleResult(self.end.?)).?.receipts[0].result != .success);
    try t.expectEqual(life.State.active, (try self.run.control.bus_manager.?.ducks.get(self.lease.handle)).cell.state.load(.acquire));
    try self.run.control.releaseSchedule(self.end.?);
    self.end = null;
    try t.expectEqual(@as(usize, 1), self.run.control.bus_manager.?.ducks.stopCredits());
    try inTick(self.run, &self, Scenario.acceptEnd);
    try inTick(self.run, &self, Scenario.prepareEnd);
    try self.renderTo(self.end_frame + 1);
    try t.expectEqual(.success, (try self.run.control.scheduleResult(self.end.?)).?.receipts[0].result);
}

test "TASK015 malformed cleanup fields reject before any resource mutation" {
    var self = try Scenario.create(.none);
    defer self.finish() catch unreachable;
    try self.pause();
    const Probe = struct {
        fn check(s: *Scenario, scope: rt.ControlRuntime.TickV1) !void {
            try s.acceptEnd(scope);
            const frame = try s.run.control.earliestPlanFrame();
            const original = try s.command(frame, .{ .graph_targets = .{ .batch = s.lease.end_batch, .duck_cleanup = s.authorization.? } });
            for (0..14) |index| {
                var cmd = original;
                const auth = &cmd.payload.graph_targets.duck_cleanup.?;
                switch (index) {
                    0 => auth.handle.context += 1,
                    1 => auth.handle.index += 1,
                    2 => auth.handle.generation += 1,
                    3 => auth.transport_epoch += 1,
                    4 => auth.device_epoch += 1,
                    5 => auth.accepted.control_tick = 0,
                    6 => auth.accepted.control_tick = s.run.control.stream_control_tick + 1,
                    7 => auth.accepted.accepted_control_frame = s.run.owner.control_frame + 1,
                    8 => auth.accepted.input_order = s.run.control.stream_input_order,
                    9 => auth.accepted.accepted_control_frame = s.original.accepted.accepted_control_frame - 1,
                    10 => cmd.identity.token.asset_generation = @enumFromInt(s.original.asset_generation + 1),
                    11 => cmd.identity.token.transport_epoch = @enumFromInt(s.original.transport_epoch),
                    12 => auth.accepted.control_tick = s.original.accepted.control_tick - 1,
                    13 => auth.accepted.accepted_control_frame = s.run.owner.control_frame - 1,
                    else => unreachable,
                }
                try reject(s, scope, error.InvalidDuckIdentity, cmd);
            }
            var bad_batch = original;
            bad_batch.payload.graph_targets.batch.generation += 1;
            try reject(s, scope, error.StaleBatch, bad_batch);
            var begin = original;
            begin.payload.graph_targets.batch = s.lease.begin_batch;
            try reject(s, scope, error.InvalidDuckIdentity, begin);
        }
    };
    try inTick(self.run, &self, Probe.check);
}

test "TASK015 authorization rejects untracked batches and expired prepare capabilities" {
    var self = try Scenario.create(.none);
    defer self.finish() catch unreachable;
    try self.pause();
    const raw_batch = try self.run.control.prepareBusTargetBatch(self.graph, &.{.{ .target = .{ .target = .{ .bus_gain = 1 }, .value = 0.5 } }});
    defer self.run.control.releaseBusTargetBatch(raw_batch) catch unreachable;
    const Probe = struct {
        scenario: *Scenario,
        batch: br.BatchHandle,
        saved: ?rt.ControlRuntime.TickV1 = null,
        command: rt.ScheduledCommand = undefined,
        fn check(p: *@This(), scope: rt.ControlRuntime.TickV1) !void {
            const s = p.scenario;
            try s.acceptEnd(scope);
            const frame = try s.run.control.earliestPlanFrame();
            try reject(s, scope, error.InvalidDuckIdentity, try s.command(frame, .{ .graph_targets = .{ .batch = p.batch, .duck_cleanup = s.authorization.? } }));
            p.saved = scope;
            p.command = try s.command(frame, .{ .graph_targets = .{ .batch = s.lease.end_batch, .duck_cleanup = s.authorization.? } });
        }
    };
    var probe: Probe = .{ .scenario = &self, .batch = raw_batch };
    try inTick(self.run, &probe, Probe.check);
    const before = try Resources.read(&self);
    try t.expectError(error.InvalidState, self.authorization.?.validate(probe.saved.?, self.lease.end_batch, probe.command.identity));
    try t.expectError(error.InvalidState, self.run.control.prepareSchedule(probe.command.identity.execute_frame, probe.command.identity.execute_frame + 1, &.{probe.command}));
    try t.expectEqualDeep(before, try Resources.read(&self));
}

test "TASK015 full bank incarnation and original device cannot be reauthorized" {
    for ([_]@FieldType(Scenario, "defect"){ .bank_incarnation, .device }) |defect| {
        var self = try Scenario.create(defect);
        defer self.finish() catch unreachable;
        try self.pause();
        const Probe = struct {
            fn check(s: *Scenario, scope: rt.ControlRuntime.TickV1) !void {
                try s.acceptEnd(scope);
                const frame = try s.run.control.earliestPlanFrame();
                try reject(s, scope, error.InvalidDuckIdentity, try s.command(frame, .{ .graph_targets = .{ .batch = s.lease.end_batch, .duck_cleanup = s.authorization.? } }));
            }
        };
        try inTick(self.run, &self, Probe.check);
    }
}

test "TASK015 checked end scheduler failure rolls back retains and exact reserved credit" {
    var self = try Scenario.create(.none);
    defer self.finish() catch unreachable;
    try self.pause();
    const Probe = struct {
        fn check(s: *Scenario, scope: rt.ControlRuntime.TickV1) !void {
            try s.acceptEnd(scope);
            const frame = try s.run.control.earliestPlanFrame();
            const cmd = try s.command(frame, .{ .graph_targets = .{ .batch = s.lease.end_batch, .duck_cleanup = s.authorization.? } });
            const before = try Resources.read(s);
            // Valid cleanup passes identity checks and batch retains, then the
            // real scheduler rejects a zero-width block and unwinds the retains.
            try t.expectError(error.UnsafeFrameRange, scope.prepareSchedule(frame, frame, &.{cmd}));
            try t.expectEqualDeep(before, try Resources.read(s));
            const prepared = try scope.prepareSchedule(frame, frame + 1, &.{cmd});
            try t.expectEqual(@as(usize, 0), s.run.control.bus_manager.?.ducks.stopCredits());
            _ = try scope.cancelSchedule(.{ .target = prepared, .requested_frame = s.run.owner.control_frame });
            try scope.releaseSchedule(prepared);
            const after = try Resources.read(s);
            try t.expectEqual(before.stop_credits, after.stop_credits);
            try t.expectEqual(before.duck_refs, after.duck_refs);
            try t.expectEqual(before.batch_refs, after.batch_refs);
            try t.expectEqual(before.blocks, after.blocks);
            try t.expectEqual(before.plans, after.plans);
            try t.expectEqual(before.fences, after.fences);
        }
    };
    try inTick(self.run, &self, Probe.check);
    try inTick(self.run, &self, Scenario.prepareEnd);
    try self.renderTo(self.end_frame + 1);
    try t.expectEqual(.success, (try self.run.control.scheduleResult(self.end.?)).?.receipts[0].result);
}

test "TASK015 delayed receipt drain prevents ID reuse and old cleanup cannot name successor" {
    var self = try Scenario.create(.none);
    defer self.finish() catch unreachable;
    try self.pause();
    try inTick(self.run, &self, Scenario.acceptEnd);
    try inTick(self.run, &self, Scenario.prepareEnd);
    try self.renderTo(self.end_frame + 1);
    const old = self.lease;
    const old_authorization = self.authorization.?;
    const terminal = (try self.run.control.consumeDuckTerminal(old.handle)).?;
    try self.run.control.releaseSchedule(self.end.?);
    self.end = null;
    try t.expectError(error.DuckDrainPending, self.run.control.releaseTrackedDuck(old.handle));
    try t.expectError(error.DuckBusy, self.run.control.prepareTrackedDuck(self.graph, self.original, .{ .id = 101, .reduction_db = 6 }));
    try self.run.control.releaseSchedule(self.begin.?);
    self.begin = null;
    try self.run.control.releaseTrackedDuck(old.handle);
    self.lease = try self.run.control.prepareTrackedDuck(self.graph, self.original, .{ .id = 101, .reduction_db = 6 });
    try t.expect(self.lease.handle.generation != old.handle.generation);
    try t.expectEqualDeep(terminal.identity, self.original);
    const Probe = struct {
        scenario: *Scenario,
        old: br.Manager.DuckLease,
        auth: rt.DuckCleanupAuthorization,
        fn check(p: *@This(), scope: rt.ControlRuntime.TickV1) !void {
            const s = p.scenario;
            const frame = try s.run.control.earliestPlanFrame();
            try reject(s, scope, error.StaleBatch, try s.command(frame, .{ .graph_targets = .{ .batch = p.old.end_batch, .duck_cleanup = p.auth } }));
            try reject(s, scope, error.InvalidDuckIdentity, try s.command(frame, .{ .graph_targets = .{ .batch = s.lease.end_batch, .duck_cleanup = p.auth } }));
        }
    };
    var probe: Probe = .{ .scenario = &self, .old = old, .auth = old_authorization };
    try inTick(self.run, &probe, Probe.check);
}

fn canonicalCommand() rt.ScheduledCommand {
    return .{ .identity = .{ .command_id = 11, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(2), .plan_id = @enumFromInt(3), .plan_epoch = @enumFromInt(4), .phase_id = @enumFromInt(5), .asset_generation = @enumFromInt(6) }, .execute_frame = 80, .group_id = 12, .phase_order = 0 }, .sequence = 7, .ordinal = 8, .payload = .{ .graph_targets = .{ .batch = .{ .context = 1, .index = 9, .generation = 10 }, .content_hash = @splat(0xa5) } } };
}
fn canonicalBlock(commands: []const rt.ScheduledCommand) rt.Scheduler.Block {
    var result: rt.Scheduler.Block = .{ .id = 1, .content_hash = @splat(0), .start_frame = 80, .end_frame = 81, .count = @intCast(commands.len) };
    @memcpy(result.commands[0..commands.len], commands);
    return result;
}
fn digestBlock(block: *const rt.Scheduler.Block) ![32]u8 {
    var buffer: [4096]u8 = undefined;
    var result: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try rt.encodeScheduledBlock(block, &buffer), &result, .{});
    return result;
}
fn canonicalAuthorization() rt.DuckCleanupAuthorization {
    return .{ .handle = .{ .context = 1, .index = 2, .generation = 3 }, .transport_epoch = 4, .device_epoch = 5, .accepted = .{ .accepted_control_frame = 6, .control_tick = 7, .input_order = 8 } };
}

test "TASK015 absent cleanup authorization preserves fixed legacy canonical bytes and hash" {
    var block = canonicalBlock(&.{canonicalCommand()});
    var actual: [512]u8 = undefined;
    const bytes = try rt.encodeScheduledBlock(&block, &actual);
    // Independent legacy golden: start,end,count then the original fixed
    // graph_targets identity and payload sequence. No optional trailer bytes.
    const words = [_]u64{ 80, 81, 1, 11, 1, 2, 3, 4, 5, 6, 80, 12, 0, 7, 8, 14, 9, 10 };
    var expected: [176]u8 = undefined;
    for (words, 0..) |word, index| std.mem.writeInt(u64, expected[index * 8..][0..8], word, .little);
    @memset(expected[144..], 0xa5);
    try t.expectEqualSlices(u8, &expected, bytes);
    const golden = std.fmt.hexToBytes;
    var expected_hash: [32]u8 = undefined;
    _ = try golden(&expected_hash, "8476a15800880963984706b3f9b8363e901c50fc8c9ec36f635d0d833458b1a7");
    try t.expectEqualSlices(u8, &expected_hash, &(try digestBlock(&block)));
    block.commands[0].payload.graph_targets.duck_cleanup = null;
    try t.expectEqualSlices(u8, &expected, try rt.encodeScheduledBlock(&block, &actual));
}

test "TASK015 every cleanup authorization field changes the canonical command hash" {
    var command = canonicalCommand();
    command.payload.graph_targets.duck_cleanup = canonicalAuthorization();
    const original = canonicalBlock(&.{command});
    const baseline = try digestBlock(&original);
    for (0..8) |field| {
        var changed = original;
        const auth = &changed.commands[0].payload.graph_targets.duck_cleanup.?;
        switch (field) {
            0 => auth.handle.context += 1,
            1 => auth.handle.index += 1,
            2 => auth.handle.generation += 1,
            3 => auth.transport_epoch += 1,
            4 => auth.device_epoch += 1,
            5 => auth.accepted.accepted_control_frame += 1,
            6 => auth.accepted.control_tick += 1,
            7 => auth.accepted.input_order += 1,
            else => unreachable,
        }
        try t.expect(!std.mem.eql(u8, &baseline, &(try digestBlock(&changed))));
    }
    var absent = original;
    absent.commands[0].payload.graph_targets.duck_cleanup = null;
    try t.expect(!std.mem.eql(u8, &baseline, &(try digestBlock(&absent))));
}

test "TASK015 authorization trailer is counted indexed and ordered after complete legacy commands" {
    const legacy = canonicalCommand();
    var block = canonicalBlock(&.{ legacy, legacy });
    var buffer: [1024]u8 = undefined;
    var legacy_buffer: [1024]u8 = undefined;
    const legacy_bytes = try rt.encodeScheduledBlock(&block, &legacy_buffer);
    block.commands[1].payload.graph_targets.duck_cleanup = canonicalAuthorization();
    const bytes = try rt.encodeScheduledBlock(&block, &buffer);
    try t.expectEqualSlices(u8, legacy_bytes, bytes[0..legacy_bytes.len]);
    const tag = "DUCK-CLEANUP-AUTHORIZATION-V1";
    const trailer = bytes[legacy_bytes.len..];
    try t.expectEqualSlices(u8, tag, trailer[0..tag.len]);
    const fields = [_]u64{ 1, 1, 1, 2, 3, 4, 5, 6, 7, 8 }; // count, ordinal, complete authorization
    try t.expectEqual(tag.len + fields.len * 8, trailer.len);
    for (fields, 0..) |expected, index| try t.expectEqual(expected, std.mem.readInt(u64, trailer[tag.len + index * 8..][0..8], .little));
    const second_only = try digestBlock(&block);
    block.commands[0].payload.graph_targets.duck_cleanup = block.commands[1].payload.graph_targets.duck_cleanup;
    block.commands[1].payload.graph_targets.duck_cleanup = null;
    try t.expect(!std.mem.eql(u8, &second_only, &(try digestBlock(&block))));
    block.commands[1].payload.graph_targets.duck_cleanup = canonicalAuthorization();
    block.commands[1].payload.graph_targets.duck_cleanup.?.handle.generation += 1;
    const ordered = try digestBlock(&block);
    std.mem.swap(?rt.DuckCleanupAuthorization, &block.commands[0].payload.graph_targets.duck_cleanup, &block.commands[1].payload.graph_targets.duck_cleanup);
    try t.expect(!std.mem.eql(u8, &ordered, &(try digestBlock(&block))));
    const two_bytes = try rt.encodeScheduledBlock(&block, &buffer);
    try t.expectEqual(@as(u64, 2), std.mem.readInt(u64, two_bytes[legacy_bytes.len + tag.len..][0..8], .little));
    try t.expectEqual(@as(u64, 0), std.mem.readInt(u64, two_bytes[legacy_bytes.len + tag.len + 8..][0..8], .little));
    try t.expectEqual(@as(u64, 1), std.mem.readInt(u64, two_bytes[legacy_bytes.len + tag.len + 8 + 9 * 8..][0..8], .little));
}
