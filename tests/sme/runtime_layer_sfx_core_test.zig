//! Six real consumers of the new layer/stinger/registry/repaired-SFX union.
//! Test-only observations expose actual ownership; no fabricated phase receipts.
const std = @import("std");
const gain = @import("sme-runtime-layer-gain-fixture");
const sf = @import("sme-layer-sfx-core-fixture");
const provider_fixture = @import("sme-runtime-provider-drain-fixture");
const f = gain.runtime;
const rt = f.audio.runtime;
const music = f.music;
const t = std.testing;
const a = t.allocator;
const registry = music.MusicRuntime.RegistryTesting;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");

fn createGain(bytes: []const u8, bindings: []const music.MusicLayerGainBindingV1, context: u64) !*f.Run {
    const run = try f.Run.create(.{ .context = context, .control_driver = .integrated, .quantum_frames = 64, .sfx_generation_custody = .bounded_v1, .layer_gain = .{ .bindings = bindings, .parameter_sampling = .observed_control_v1 } });
    errdefer gain.finish(run);
    try gain.load(run, bytes);
    return run;
}
fn take(run: *f.Run, ticket: Ticket) !?Terminal {
    var result: ?Terminal = null;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket) and receipt.event == .terminal) {
        if (result != null) return error.DuplicateTerminal;
        result = receipt.event.terminal;
    };
    return result;
}
fn operation(run: *f.Run, payload: music.MusicRequestPayload) !music.PhaseReceipt {
    const frame = try run.control.earliestPlanFrame();
    const ticket = try run.owner.submitV1(run.bank.?, payload);
    try run.pump();
    try gain.advance(run, 256);
    try run.pump();
    const result = (try take(run, ticket)) orelse return error.MissingTerminal;
    try t.expect(result == .executed);
    try t.expectEqual(frame, result.executed.effective_frame);
    return result.executed;
}
fn liveCells(anchor: *rt.PlayCustodyAnchor) u32 {
    var count: u32 = 0;
    for (&anchor.cells) |*cell| count += @intFromBool(cell.state.load(.acquire) & 7 != 0);
    return count;
}
fn bit(role: rt.play_custody.Role) u8 {
    return @as(u8, 1) << @intFromEnum(role);
}
fn conservation(run: *f.Run) !void {
    const g = run.owner.generation.?;
    const entry = try registry.entry(run.owner, g.registry_handle.?);
    try t.expectEqual(@as(u64, g.preparation_leases) + g.pending_plan_leases + g.policy_leases + g.layer_controller_leases, entry.control_plan_leases);
    try t.expectEqual(@as(u64, if (g.play_custody_funded) rt.play_custody.capacity else 0), entry.play_envelopes);
    const memory = try run.owner.memoryUsageV1();
    const view = try registry.view(run.owner);
    try t.expectEqual(entry.retained_bytes + view.shared_storage_bytes, memory.observedRetainedBytes());
}
fn stopSfx(run: *f.Run, instance: rt.InstanceHandle) !void {
    try run.control.submitStop(.{ .instance = instance, .fade_frames = 8 });
    try run.pump();
    const before = run.renderer.renderFrame();
    const pending = run.backend.adapter.accounting().pending_frames;
    try gain.advance(run, @intCast(pending + 64));
    try t.expectEqual(before + run.backend.adapter.quantum_frames, run.renderer.renderFrame());
    for (0..rt.snapshot_count + 1) |_| try run.pump();
}
fn cleanupReserved(run: *f.Run, instance: rt.InstanceHandle) void {
    stopSfx(run, instance) catch |err| switch (err) {
        error.StaleInstance => {}, // A real cancelled block already returned it.
        else => std.debug.panic("reserved instance cleanup: {s}", .{@errorName(err)}),
    };
}
fn startSfx(run: *f.Run, owner: *rt.SampleOwner) !rt.InstanceHandle {
    const instance = try run.control.submitNewPlay(owner, .{ .loop = true });
    try run.pump();
    return instance;
}

// One SampleOwner is deliberately shared by main stems and this SFX instance;
// controller/group credits and the independently funded play envelope differ.
test "core union public gain continuity and smoothing preserve real SFX custody and PCM" {
    const bytes = try gain.build(512);
    defer a.free(bytes);
    const bindings = gain.bindings(0);
    const run = try createGain(bytes, &bindings, 4101);
    defer gain.finish(run);
    try gain.start(run);
    const g = run.owner.generation.?;
    const sound = &g.owners[0];
    const sfx = try startSfx(run, sound);
    const token = run.control.desired[sfx.index].custody.?;
    try t.expectEqual(g.runtime_generation, token.anchor.source.runtime_generation);
    const first = try operation(run, .{ .set_parameter = .{ .parameter = gain.parameter, .value = 0 } });
    const group = run.owner.active_group.?;
    const current = (try g.layer_owner.?.get(group)).?;
    const accepted = current.driver.accepted.?;
    try t.expectEqual(@as(u64, 1), first.token.transport_epoch.value());
    _ = try operation(run, .pause);
    const paused = try run.control.musicVoiceObservation(group);
    const pcm = try run.render(256);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0.001);
    try run.pump();
    try t.expectEqual(paused.cursor, (try run.control.musicVoiceObservation(group)).cursor);
    try t.expectEqual(@as(i32, 0), g.director.?.values[0]);
    try sf.expectSfx(run, sfx);
    const resumed = try operation(run, .@"resume");
    // Receipt retains the submitted old epoch; execution commits the next one.
    try t.expectEqual(@as(u64, 2), resumed.token.transport_epoch.value());
    try t.expectEqual(@as(u64, 3), g.transport.transport_epoch);
    try t.expectEqual(@as(u64, 3), run.control.scheduled.transport_epoch);
    try t.expectEqual(@as(u64, 3), (try run.control.musicVoiceObservation(group)).transport_epoch);
    try gain.advance(run, 256);
    try run.pump();
    try t.expectEqualDeep(accepted, current.driver.accepted.?);
    try t.expect(current.driver.failure == null);
    const ended = current.last_terminal orelse return error.MissingLayerTerminal;
    for (ended.tracks[0..4]) |track| try t.expectEqual(@as(f32, 0), @as(f32, @bitCast(track.gain_bits)));
    try t.expect(token.anchor.cells[token.cell].live_role_mask.load(.acquire) & bit(.render) != 0);
    try conservation(run);
    _ = try operation(run, .{ .stop = .emergency_ramp });
    try run.pump();
    try t.expectEqual(@as(u32, 0), g.layer_controller_leases);
    try t.expectEqual(@as(usize, 0), (try run.control.layerProgramUsage()).programs);
    try sf.expectSfx(run, sfx);
    try stopSfx(run, sfx);
    try t.expectEqual(@as(u32, 0), liveCells(g.play_custody.?));
    try conservation(run);
}

const HeldGroupReturn = struct {
    renderer: *rt.RuntimeRenderer,
    group: rt.GroupHandle,
    pcm: [6144 * 2]f32 = undefined,
    entered: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    observed: ?rt.RuntimeRenderer.GroupReleaseObservation = null,
    fn hook(raw: *anyopaque, observed: rt.RuntimeRenderer.GroupReleaseObservation) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (!self.group.eql(observed.group)) return;
        self.observed = observed;
        self.entered.store(true, .release);
        while (!self.proceed.load(.acquire)) std.atomic.spinLoopHint();
    }
    fn render(self: *@This()) void {
        self.renderer.render(&self.pcm, 6144, 2);
        self.finished.store(true, .release);
    }
};

test "core union stinger logical terminal and SFX roles cannot return a held physical group credit" {
    var built = try sf.build(.{});
    defer built.deinit();
    const run = try sf.create(built.bytes);
    defer sf.finish(run);
    const sfx = try sf.sfx(run);
    const token = run.control.desired[sfx.index].custody.?;
    const ticket = try sf.trigger(run);
    const phase = try sf.waitPhase(run, ticket);
    const slot = run.owner.policy_storage.?.slotForTicket(ticket).?;
    const lease = slot.generation_lease.?;
    const group = slot.data.stinger.group.?;
    var held: HeldGroupReturn = .{ .renderer = run.renderer, .group = group };
    run.renderer.test_group_release_hook = .{ .context = &held, .call = HeldGroupReturn.hook };
    defer run.renderer.test_group_release_hook = null;
    const thread = try std.Thread.spawn(.{}, HeldGroupReturn.render, .{&held});
    var joined = false;
    defer if (!joined) {
        held.proceed.store(true, .release);
        thread.join();
    };
    while (!held.entered.load(.acquire) and !held.finished.load(.acquire)) std.atomic.spinLoopHint();
    try t.expect(held.entered.load(.acquire));
    try run.pump();
    const logical = try run.owner.stingerLifetimeV1(ticket);
    try t.expectEqual(phase.effective_frame + sf.base.segment_frames, logical.terminal.?.boundary_frame);
    try t.expectEqual(@as(?u64, logical.terminal.?.boundary_frame - 1), logical.terminal.?.last_sample_frame);
    try t.expect(!logical.physical_drained);
    try t.expectEqual(lease.registry, held.observed.?.generation_credit.?.registry);
    try t.expectEqual(@as(u16, 1), run.control.prepared_groups[group.index].render_pin_mask.load(.acquire));
    try t.expectError(error.DrainPending, run.control.releaseMusicGroup(group));
    try t.expectError(error.OwnershipPending, run.owner.generations.withdraw(lease.registry));
    try t.expect(token.anchor.cells[token.cell].live_role_mask.load(.acquire) & bit(.render) != 0);
    try t.expectEqual(@as(u32, 1), lease.payload.policy_leases);
    held.proceed.store(true, .release);
    thread.join();
    joined = true;
    run.renderer.test_group_release_hook = null;
    try t.expect(f.peak(&held.pcm) > 0.001);
    try run.pump();
    const physical = try run.owner.stingerLifetimeV1(ticket);
    try t.expect(physical.physical_drained and slot.generation_lease == null);
    try t.expectEqualDeep(logical.terminal, physical.terminal);
    try t.expectEqual(@as(u32, 0), lease.payload.policy_leases);
    try t.expectEqual(@as(u64, 0), (try registry.entry(run.owner, lease.registry)).prepared_music_groups);
    try sf.expectSfx(run, sfx);
    try conservation(run);
    try run.owner.acknowledgeStingerV1(ticket, slot.incarnation);
    try stopSfx(run, sfx);
    try t.expectEqual(@as(u32, 0), liveCells(lease.payload.play_custody.?));
}

test "core union foreign snapshot retains the source after real layer and music retirement" {
    const bytes = try gain.build(0);
    defer a.free(bytes);
    const bindings = gain.bindings(1000);
    const source = try createGain(bytes, &bindings, 4103);
    defer gain.finish(source);
    const destination = try f.Run.create(.{ .context = 4104, .control_driver = .integrated, .quantum_frames = 64 });
    defer gain.finish(destination);
    try destination.load();
    try gain.start(source);
    _ = try operation(source, .{ .set_parameter = .{ .parameter = gain.parameter, .value = 0.5 } });
    const g = source.owner.generation.?;
    const lease = try source.owner.acquireSoundV1(source.bank.?, g.loaded.tables.sounds[0].key.id);
    var returned = false;
    defer if (!returned) lease.release();
    const instance = try startSfx(destination, lease.owner);
    const snapshot = destination.control.acquireSnapshot();
    var reader_returned = false;
    defer if (!reader_returned) snapshot.release();
    const token = snapshot.snapshot.voices[0].custody.?;
    try gain.advance(destination, 256);
    try t.expectError(error.DrainPending, source.owner.unloadBank(source.bank.?));
    lease.release();
    returned = true;
    for (0..8) |_| {
        try source.pump();
        try gain.advance(source, 64);
    }
    try source.pump();
    try t.expectEqual(@as(u32, 0), g.layer_controller_leases);
    try t.expectEqual(@as(usize, 0), (try source.control.layerProgramUsage()).programs);
    try t.expectEqual(@as(u64, 0), (try registry.entry(source.owner, g.registry_handle.?)).prepared_music_groups);
    try stopSfx(destination, instance);
    try source.pump();
    try t.expect(source.owner.generation == g);
    try t.expectEqual(bit(try rt.play_custody.snapshotRole(snapshot.slot_index)), token.anchor.cells[token.cell].live_role_mask.load(.acquire));
    try t.expectEqual(@as(u64, rt.play_custody.capacity), (try source.owner.drainStatusV1()).play_envelope_reservations);
    snapshot.release();
    reader_returned = true;
    try source.pump();
    try t.expect(source.owner.generation == g); // Reader release is not snapshot-owner release.
    for (0..rt.snapshot_count + 1) |_| try destination.pump();
    try source.pump();
    try t.expect(source.owner.generation == null);
}

// The public observation defines only the live prefix. Every header/scalar
// remains compared, including the actual completed frame and full identities.
fn expectLayerObservationEqual(before: rt.ControlRuntime.LayerProgramObservation, after: rt.ControlRuntime.LayerProgramObservation) !void {
    inline for (std.meta.fields(rt.ControlRuntime.LayerProgramObservation)) |field| {
        if (comptime !std.mem.eql(u8, field.name, "group")) try t.expectEqualDeep(@field(before, field.name), @field(after, field.name));
    }
    inline for (std.meta.fields(rt.MusicGroupObservation)) |field| {
        if (comptime !std.mem.eql(u8, field.name, "layers")) try t.expectEqualDeep(@field(before.group, field.name), @field(after.group, field.name));
    }
    try t.expectEqual(@as(u16, 4), before.group.layer_count);
    try t.expectEqualDeep(before.group.layers[0..before.group.layer_count], after.group.layers[0..after.group.layer_count]);
}

fn scheduledPlay(run: *f.Run, owner: *rt.SampleOwner, instance: rt.InstanceHandle, frame: u64, plan: u64, command: u64) rt.ScheduledCommand {
    return .{ .identity = .{ .command_id = command, .group_id = plan, .phase_order = 0, .execute_frame = frame, .token = .{
        .context = @enumFromInt(run.bank.?.context),
        .asset_generation = @enumFromInt(run.bank.?.asset_generation),
        .transport_epoch = @enumFromInt(run.owner.generation.?.transport.transport_epoch),
        .plan_id = @enumFromInt(plan),
        .plan_epoch = @enumFromInt(1),
        .phase_id = @enumFromInt(1),
    } }, .payload = .{ .play = .{ .instance = instance, .owner = owner, .params = .{ .loop = true } } } };
}
test "core union real scheduled SFX rollback and cancellation leave live M2 ownership unchanged" {
    const bytes = try gain.build(0);
    defer a.free(bytes);
    const bindings = gain.bindings(10000);
    const run = try createGain(bytes, &bindings, 4105);
    defer gain.finish(run);
    try gain.start(run);
    _ = try operation(run, .{ .set_parameter = .{ .parameter = gain.parameter, .value = 0.5 } });
    const g = run.owner.generation.?;
    const current = (try g.layer_owner.?.get(run.owner.active_group.?)).?;
    const program = current.controller.preparedProgram().?;
    const before = try run.control.layerProgramObservation(program);
    const refs = g.owners[0].referenceCount();
    const first = try run.control.reserveInstance();
    defer cleanupReserved(run, first);
    const second = try run.control.reserveInstance();
    defer cleanupReserved(run, second);
    var retired = try rt.SampleOwner.init(&.{1});
    retired.retire();
    const frame = try run.control.earliestPlanFrame();
    const plan = run.owner.next_plan_id;
    run.owner.next_plan_id = try std.math.add(u64, plan, 1);
    const commands = [_]rt.ScheduledCommand{ scheduledPlay(run, &g.owners[0], first, frame, plan, 1), scheduledPlay(run, &retired, second, frame, plan, 2) };
    try t.expectError(error.InvalidState, run.control.prepareSchedule(frame, frame + 1, &commands));
    try t.expectEqual(refs, g.owners[0].referenceCount());
    try run.pump();
    try t.expectEqual(@as(u32, 0), liveCells(g.play_custody.?));
    try expectLayerObservationEqual(before, try run.control.layerProgramObservation(program));
    const block = try run.control.prepareSchedule(frame, frame + 1, commands[0..1]);
    const token = run.control.desired[first.index].custody.?;
    try t.expectEqual(bit(.desired) | bit(.prepared_block), token.anchor.cells[token.cell].live_role_mask.load(.acquire));
    try t.expect((try run.control.cancelSchedule(.{ .target = block, .requested_frame = run.renderer.renderFrame() })) == null);
    try run.control.releaseSchedule(block);
    try run.pump();
    try t.expectEqual(@as(u32, 0), liveCells(g.play_custody.?));
    try expectLayerObservationEqual(before, try run.control.layerProgramObservation(program));
    try conservation(run);
}

test "core union rejected initial gain is atomic while live SFX and later source closure retain exact roles" {
    const bytes = try gain.build(512);
    defer a.free(bytes);
    const bindings = gain.bindings(0);
    const run = try createGain(bytes, &bindings, 4106);
    defer gain.finish(run);
    try gain.start(run);
    const g = run.owner.generation.?;
    const instance = try startSfx(run, &g.owners[0]);
    const token = run.control.desired[instance.index].custody.?;
    const current = (try g.layer_owner.?.get(run.owner.active_group.?)).?;
    const parameters = g.director.?.parameters;
    const position = g.director.?.last_position;
    const mask = token.anchor.cells[token.cell].live_role_mask.load(.acquire);
    const plan = run.owner.next_plan_id;
    run.owner.next_plan_id = std.math.maxInt(u64);
    const request = try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = gain.parameter, .value = 0 } });
    const failure = run.pump();
    run.owner.next_plan_id = plan;
    try t.expectError(error.Overflow, failure);
    const result = (try take(run, request)).?;
    try t.expect(result == .rejected and result.rejected == .resource_limit);
    try t.expectEqualDeep(parameters, g.director.?.parameters);
    try t.expectEqualDeep(position, g.director.?.last_position);
    try t.expect(!current.driver.enabled and current.driver.pending == null and current.pending_request == null);
    try t.expectEqual(@as(usize, 0), (try run.control.layerProgramUsage()).programs);
    // Control publication may rotate snapshots, but it cannot return desired or journal roles.
    const after = token.anchor.cells[token.cell].live_role_mask.load(.acquire);
    try t.expectEqual(mask & (bit(.desired) | bit(.journal)), after & (bit(.desired) | bit(.journal)));
    try t.expectEqual(@as(u32, 1), liveCells(g.play_custody.?));
    try t.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    const refs = g.owners[0].referenceCount();
    const instances = run.control.telemetry().live_instances;
    try t.expectError(error.RuntimeStopped, run.control.submitNewPlay(&g.owners[0], .{}));
    try t.expectEqual(refs, g.owners[0].referenceCount());
    try t.expectEqual(instances, run.control.telemetry().live_instances);
    try run.pump(); // Publish the real music-only unload stop before rendering.
    try gain.advance(run, 256);
    try run.pump();
    try sf.expectSfx(run, instance);
    try stopSfx(run, instance);
    for (0..rt.snapshot_count + 1) |_| try run.pump();
    try t.expect(run.owner.generation == null);
}

fn providerHost() !*provider_fixture.Host {
    const control = try rt.ControlRuntime.create(a);
    errdefer a.destroy(control);
    const renderer = try a.create(rt.RuntimeRenderer);
    errdefer a.destroy(renderer);
    renderer.* = rt.RuntimeRenderer.init(control, 48000);
    const host = try a.create(provider_fixture.Host);
    errdefer a.destroy(host);
    const adapter = try f.audio.device.RuntimeFixedQuantumAdapter.init(renderer, 64, 2);
    const owner = try music.MusicRuntime.createV1(a, control, renderer, .{ .context = 4107, .control_driver = .integrated, .policy_support = .duck_v1, .sfx_generation_custody = .bounded_v1, .quantum_frames = 64 });
    host.* = .{ .control = control, .renderer = renderer, .owner = owner, .adapter = adapter };
    return host;
}
test "core union policy streaming teardown drains bounded SFX before late Worker acceptance without new Render" {
    var built = try provider_fixture.build(.{ .streaming = true });
    defer built.deinit();
    const host = try providerHost();
    var provider = try provider_fixture.Provider.init(host, built.bytes);
    defer {
        host.dispose();
        provider.deinit();
    }
    const load = try host.owner.loadBankWithSources(built.bytes, provider.api());
    try host.completeLoad(load);
    const ticket = try host.owner.start(host.bank_ref.?, provider_fixture.base.state_calm);
    var phase: ?provider_fixture.Terminal = null;
    for (0..80) |_| {
        for (0..4) |_| _ = try host.owner.workerOneV1();
        try host.pump();
        phase = try host.terminal(ticket);
        if (phase != null) break;
        try host.advance(64);
    }
    try t.expect(phase != null and phase.? == .executed);
    const duck = try host.begin(901);
    const instance = try host.sfx();
    for (0..4) |_| _ = try host.owner.workerOneV1();
    try host.pump();
    const pcm = try host.render(600);
    defer a.free(pcm);
    try t.expect(provider_fixture.peak(pcm) > 0.001 and provider.reads > 0);
    try host.expectSfx(instance);
    try t.expect((try host.owner.duckLifetimeV1(duck)).begin_phase != null);
    try t.expect(host.control.desired[instance.index].custody != null);
    try host.owner.shutdown();
    try host.pump();
    _ = try host.owner.workerOneV1();
    try host.advance(64);
    try host.pump();
    try t.expectError(error.DrainPending, host.owner.destroyQuiescent());
    try t.expect(host.owner.control_torn_down);
    const g = host.owner.generation.?;
    const service = g.service.?;
    try t.expect(!service.runtime_attached);
    try t.expectEqual(@as(u32, 0), liveCells(g.play_custody.?));
    try t.expect(g.play_custody.?.isClosed() and !g.play_custody_funded);
    try t.expectEqual(@as(u32, 0), g.policy_leases);
    try t.expectEqual(@as(u64, 0), (try registry.entry(host.owner, g.registry_handle.?)).prepared_music_groups);
    const frame = host.renderer.renderFrame();
    const calls = host.renderer.callObservation().sequence;
    var pending: usize = 0;
    for (service.slots) |*slot| if (slot.occupied and slot.pending_job != null) {
        try t.expect(slot.cancel.load(.acquire));
        try t.expectEqual(@as(u32, 0), slot.pcm_ring.references.load(.acquire));
        try t.expectEqual(@as(u32, 0), slot.visibility_refs);
        pending += 1;
    };
    try t.expect(pending > 0);
    for (0..pending) |_| try t.expect(try host.owner.workerOneV1());
    const accepted = service.accepted_count;
    const input_count = host.owner.replayInputs().len;
    try t.expectError(error.DrainPending, host.owner.destroyQuiescent());
    try t.expectEqual(@as(u64, pending), service.accepted_count - accepted);
    try t.expectEqual(input_count, host.owner.replayInputs().len);
    try t.expect(host.owner.incomplete);
    try t.expectEqual(@as(u32, 0), g.windowCount());
    provider.fail_close_once = true;
    try t.expectError(error.SourceCloseFailed, host.owner.workerOneV1());
    try t.expectError(error.DrainPending, host.owner.destroyQuiescent());
    for (0..4) |_| try t.expect(try host.owner.workerOneV1());
    try t.expectEqual(@as(u32, 4), provider.closes);
    try t.expectEqual(@as(u32, 5), provider.close_attempts);
    try t.expectEqual(frame, host.renderer.renderFrame());
    try t.expectEqual(calls, host.renderer.callObservation().sequence);
    const report = try host.owner.destroyQuiescent();
    host.live = false;
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
}
