//! Author repair regressions. First case preserves the independently executed
//! failing witness byte-for-byte; remaining cases exercise this repair boundary.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const rt = f.audio.runtime;
const t = std.testing;
const a = t.allocator;

fn create(context: u64, tracked: bool) !*f.Run {
    const run = try f.Run.create(.{ .context = context, .control_driver = .integrated, .sfx_generation_custody = if (tracked) .bounded_v1 else .untracked });
    errdefer run.finish() catch unreachable;
    try run.load();
    return run;
}
fn sample(run: *f.Run) *rt.SampleOwner {
    return &run.owner.generation.?.owners[f.source.sound_sfx_index];
}
fn bit(role: rt.play_custody.Role) u8 {
    return @as(u8, 1) << @intFromEnum(role);
}
fn cells(anchor: *rt.PlayCustodyAnchor) u32 {
    var n: u32 = 0;
    for (&anchor.cells) |*cell| n += @intFromBool(cell.state.load(.acquire) & 7 != 0);
    return n;
}
fn clearSnapshots(run: *f.Run) !void {
    for (0..rt.snapshot_count + 1) |_| try run.pump();
}
fn callback(run: *f.Run) !void {
    const frame = run.renderer.renderFrame();
    const remaining = run.backend.adapter.accounting().pending_frames;
    const output = try run.render(@intCast(remaining + 1));
    defer a.free(output);
    try t.expectEqual(frame + run.backend.adapter.quantum_frames, run.renderer.renderFrame());
    try t.expectEqual(@as(u64, run.backend.adapter.quantum_frames - 1), run.backend.adapter.accounting().pending_frames);
}
fn stop(run: *f.Run, instance: rt.InstanceHandle) !void {
    try run.control.submitStop(.{ .instance = instance, .fade_frames = 8 });
    try run.pump();
    try callback(run);
    try clearSnapshots(run);
}
fn scheduled(run: *f.Run, instance: rt.InstanceHandle, owner: *rt.SampleOwner, frame: u64, plan: u64) rt.ScheduledCommand {
    return .{ .identity = .{ .command_id = plan, .group_id = plan, .phase_order = 0, .execute_frame = frame, .token = .{
        .context = @enumFromInt(run.bank.?.context), .asset_generation = @enumFromInt(run.bank.?.asset_generation), .transport_epoch = @enumFromInt(run.owner.generation.?.transport.transport_epoch), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1),
    } }, .payload = .{ .play = .{ .instance = instance, .owner = owner, .params = .{ .loop = true } } } };
}

test "SFX public review exhausted Render role must terminally reject rather than block later stop forever" {
    const run = try create(511, true);
    defer run.finish() catch unreachable;
    const instance = try run.control.submitNewPlay(sample(run), .{ .loop = true });
    try run.pump();
    const token = run.control.desired[instance.index].custody.?;
    const role = &token.anchor.cells[token.cell].roles[@intFromEnum(rt.play_custody.Role.render)];
    const initial = role.load(.acquire);
    try t.expectEqual(@as(u64, 0), initial);
    const exhausted = (rt.play_custody.max_incarnation << 3) | 4;
    role.store(exhausted, .release);
    var restored = false;
    defer if (!restored) {
        // Cleanup restores only the injected, never-acquired counter; real
        // Renderer callbacks then acquire and return all real PCM references.
        role.store(initial, .release);
        stop(run, instance) catch unreachable;
    };
    try callback(run);
    try t.expectEqual(exhausted, role.load(.acquire));
    try t.expectEqual(@as(u64, 0), run.control.telemetry().render_pins);
    try run.control.submitStop(.{ .instance = instance, .fade_frames = 8 });
    try run.pump();
    try callback(run);
    try clearSnapshots(run);
    const completed = run.control.pollCompletion();
    const retained_instances = run.control.telemetry().live_instances;
    const retained_roles = token.anchor.cells[token.cell].live_role_mask.load(.acquire);
    try t.expectEqual(exhausted, role.load(.acquire));
    // Preserve the pre-cleanup liveness oracle. This is finite boundary
    // placement, not a claim to have executed 2^61 role acquisitions.
    role.store(initial, .release);
    restored = true;
    try callback(run);
    try clearSnapshots(run);
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
    try t.expectEqual(@as(u32, 0), cells(token.anchor));
    if (completed == null or retained_instances != 0 or retained_roles != 0) return error.PermanentRenderRoleFailureBlocksStop;
}

test "R16 permanent Render rejection waits for real completion capacity before exactly once journal release" {
    const run = try create(521, true); defer run.finish() catch unreachable;
    const instance = try run.control.submitNewPlay(sample(run), .{ .loop = true }); try run.pump();
    const token = run.control.desired[instance.index].custody.?;
    const cell = &token.anchor.cells[token.cell];
    const role = &cell.roles[@intFromEnum(rt.play_custody.Role.render)];
    const initial = role.load(.acquire); try t.expectEqual(@as(u64, 0), initial);
    role.store((rt.play_custody.max_incarnation << 3) | 4, .release);
    defer role.store(initial, .release); // Source stays loaded for the entire test.
    const queue = &run.control.render_completions;
    const read = queue.read_position.load(.acquire); const write = queue.write_position.load(.acquire);
    try t.expectEqual(read, write);
    const references = sample(run).referenceCount(); const roles = cell.live_role_mask.load(.acquire);
    // Capacity boundary injection only. No invented completion payload is ever
    // consumed; restore the empty queue before any Control pump.
    queue.write_position.store(read +% rt.max_instances, .release);
    var restored = false;
    defer if (!restored) { queue.read_position.store(read, .release); queue.write_position.store(write, .release); };
    try callback(run); try callback(run);
    try t.expectEqual(references, sample(run).referenceCount());
    try t.expectEqual(roles, cell.live_role_mask.load(.acquire));
    try t.expect(cell.live_role_mask.load(.acquire) & bit(.journal) != 0);
    try t.expectEqual(@as(u64, 0), run.control.telemetry().render_pins);
    try t.expect(run.control.telemetry().completion_overflow > 0);
    try t.expect(!run.renderer.terminal[instance.index].valid);
    queue.read_position.store(read, .release); queue.write_position.store(write, .release); restored = true;
    try callback(run);
    try t.expectEqual(references - 1, sample(run).referenceCount());
    try t.expect(cell.live_role_mask.load(.acquire) & bit(.journal) == 0);
    try t.expectEqual(@as(usize, 1), (queue.write_position.load(.acquire) -% queue.read_position.load(.acquire)));
    try t.expect(run.renderer.terminal[instance.index].valid);
    const after = sample(run).referenceCount();
    try callback(run); try callback(run);
    try t.expectEqual(after, sample(run).referenceCount());
    try t.expectEqual(@as(usize, 1), (queue.write_position.load(.acquire) -% queue.read_position.load(.acquire)));
    try clearSnapshots(run);
    const completion = run.control.pollCompletion() orelse return error.MissingCompletion;
    try t.expect(completion.instance.eql(instance) and completion.reason == .rejected);
    try t.expect(run.control.pollCompletion() == null);
    try t.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
    try t.expectEqual(@as(u32, 0), cells(token.anchor));
}

test "R16 actual physical pin failure remains retryable and its reserved Render role rolls back" {
    const run = try create(522, true); defer run.finish() catch unreachable;
    const instance = try run.control.submitNewPlay(sample(run), .{ .loop = true }); try run.pump();
    const owner = sample(run); const token = run.control.desired[instance.index].custody.?;
    const initial_references = owner.referenceCount();
    // Quiescent finite physical-counter boundary, restored before Control can
    // consume anything. This exercises real owner.pin InvalidState, the same
    // error category also used by bounded CAS contention, without claiming that
    // an actual CAS-contention interleaving has been reproduced.
    owner.references.store(std.math.maxInt(u32), .release);
    var restored = false;
    defer if (!restored) owner.references.store(initial_references, .release);
    try callback(run);
    try t.expectEqual(std.math.maxInt(u32), owner.referenceCount());
    try t.expectEqual(@as(usize, 0), (run.control.render_completions.write_position.load(.acquire) -% run.control.render_completions.read_position.load(.acquire)));
    try t.expect(!run.renderer.terminal[instance.index].valid);
    try t.expect(token.anchor.cells[token.cell].live_role_mask.load(.acquire) & bit(.journal) != 0);
    try t.expect(token.anchor.cells[token.cell].live_role_mask.load(.acquire) & bit(.render) == 0);
    const counter = token.anchor.cells[token.cell].roles[@intFromEnum(rt.play_custody.Role.render)].load(.acquire);
    try t.expect(counter >> 3 > 0 and counter & 7 == 4);
    owner.references.store(initial_references, .release); restored = true;
    const before_frame = run.renderer.renderFrame();
    const remaining = run.backend.adapter.accounting().pending_frames;
    const pcm = try run.render(@intCast(remaining + run.backend.adapter.quantum_frames)); defer a.free(pcm);
    try t.expectEqual(before_frame + run.backend.adapter.quantum_frames, run.renderer.renderFrame());
    try t.expect(f.peak(pcm) > 0.001);
    try t.expectEqual(@as(u64, 1), run.control.telemetry().render_pins);
    try t.expectEqual(@as(usize, 0), (run.control.render_completions.write_position.load(.acquire) -% run.control.render_completions.read_position.load(.acquire)));
    try stop(run, instance);
    const completion = run.control.pollCompletion() orelse return error.MissingCompletion;
    try t.expect(completion.instance.eql(instance) and completion.reason == .stopped);
    try t.expect(run.control.pollCompletion() == null);
    try t.expectEqual(@as(u32, 1), owner.referenceCount());
    try t.expectEqual(@as(u32, 0), cells(token.anchor));
}

test "R16 permanently exhausted foreign Render custody releases source unload only after actual destination return" {
    const source = try create(523, true); defer source.finish() catch unreachable;
    const destination = try create(524, false); defer destination.finish() catch unreachable;
    const borrowed = try source.owner.acquireSoundV1(source.bank.?, f.source.sound_sfx);
    var returned = false; defer if (!returned) borrowed.release();
    const instance = try destination.control.submitNewPlay(borrowed.owner, .{ .loop = true }); try destination.pump();
    const token = destination.control.desired[instance.index].custody.?;
    const role = &token.anchor.cells[token.cell].roles[@intFromEnum(rt.play_custody.Role.render)];
    const initial = role.load(.acquire); try t.expectEqual(@as(u64, 0), initial);
    role.store((rt.play_custody.max_incarnation << 3) | 4, .release);
    var restored = false; defer if (!restored) role.store(initial, .release);
    try t.expectError(error.DrainPending, source.owner.unloadBank(source.bank.?));
    try callback(destination); try clearSnapshots(destination);
    const completion = destination.control.pollCompletion() orelse return error.MissingCompletion;
    try t.expect(completion.instance.eql(instance) and completion.reason == .rejected);
    try t.expect(destination.control.pollCompletion() == null);
    try t.expectEqual(@as(u32, 0), destination.control.telemetry().live_instances);
    try t.expectEqual(@as(u64, 0), destination.control.telemetry().render_pins);
    try t.expectEqual(@as(u8, 0), token.anchor.cells[token.cell].live_role_mask.load(.acquire));
    // The genuine borrowed lease keeps this source/anchor alive for the probe.
    try source.pump(); try t.expect(source.owner.generation != null);
    role.store(initial, .release); restored = true;
    borrowed.release(); returned = true;
    try source.pump();
    try t.expect(source.owner.generation == null);
}

test "R16 exhausted play followed by already journalled stop emits only its genuine rejection" {
    const run = try create(525, true); defer run.finish() catch unreachable;
    const instance = try run.control.submitNewPlay(sample(run), .{ .loop = true }); try run.pump();
    const token = run.control.desired[instance.index].custody.?;
    const role = &token.anchor.cells[token.cell].roles[@intFromEnum(rt.play_custody.Role.render)];
    const initial = role.load(.acquire); try t.expectEqual(@as(u64, 0), initial);
    role.store((rt.play_custody.max_incarnation << 3) | 4, .release); defer role.store(initial, .release);
    try run.control.submitStop(.{ .instance = instance, .fade_frames = 8 }); try run.pump();
    try callback(run);
    try t.expectEqual(@as(usize, 1), (run.control.render_completions.write_position.load(.acquire) -% run.control.render_completions.read_position.load(.acquire)));
    try clearSnapshots(run);
    const completion = run.control.pollCompletion() orelse return error.MissingCompletion;
    try t.expect(completion.instance.eql(instance) and completion.reason == .rejected);
    try callback(run); try clearSnapshots(run);
    try t.expect(run.control.pollCompletion() == null);
    try t.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
    try t.expectEqual(@as(u32, 1), sample(run).referenceCount());
    try t.expectEqual(@as(u32, 0), cells(token.anchor));
}

test "R16 source closure retains actual foreign funding while permanent rejection completion is backpressured" {
    const source = try create(526, true); defer source.finish() catch unreachable;
    const destination = try create(527, false); defer destination.finish() catch unreachable;
    const borrowed = try source.owner.acquireSoundV1(source.bank.?, f.source.sound_sfx);
    var borrowed_returned = false; defer if (!borrowed_returned) borrowed.release();
    const owner = borrowed.owner;
    const instance = try destination.control.submitNewPlay(owner, .{ .loop = true }); try destination.pump();
    const token = destination.control.desired[instance.index].custody.?;
    const cell = &token.anchor.cells[token.cell];
    const role = &cell.roles[@intFromEnum(rt.play_custody.Role.render)];
    const initial = role.load(.acquire); try t.expectEqual(@as(u64, 0), initial);
    const exhausted = (rt.play_custody.max_incarnation << 3) | 4;
    role.store(exhausted, .release);
    var role_restored = false; defer if (!role_restored) role.store(initial, .release);
    borrowed.release(); borrowed_returned = true; try source.pump();
    const queue = &destination.control.render_completions;
    const read = queue.read_position.load(.acquire); const write = queue.write_position.load(.acquire);
    try t.expectEqual(read, write);
    const references = owner.referenceCount(); const roles = cell.live_role_mask.load(.acquire);
    queue.write_position.store(read +% rt.max_instances, .release);
    var queue_restored = false;
    defer if (!queue_restored) { queue.read_position.store(read, .release); queue.write_position.store(write, .release); };
    // Only source Control runs while the independent destination queue's full
    // positions are injected. Neither Control nor a fake completion reads it.
    try t.expectError(error.DrainPending, source.owner.unloadBank(source.bank.?));
    try callback(destination); try source.pump();
    try t.expect(source.owner.generation != null);
    try t.expectEqual(@as(u64, rt.play_custody.capacity), (try source.owner.drainStatusV1()).play_envelope_reservations);
    try t.expectEqual(references, owner.referenceCount());
    try t.expectEqual(roles, cell.live_role_mask.load(.acquire));
    try t.expectEqual(exhausted, role.load(.acquire));
    try t.expectEqual(@as(u64, 0), destination.control.telemetry().render_pins);
    try t.expect(!destination.renderer.terminal[instance.index].valid);
    queue.read_position.store(read, .release); queue.write_position.store(write, .release); queue_restored = true;
    try callback(destination);
    try t.expectEqual(@as(usize, 1), (queue.write_position.load(.acquire) -% queue.read_position.load(.acquire)));
    try t.expectEqual(references - 1, owner.referenceCount());
    try t.expectEqual(roles & ~bit(.journal), cell.live_role_mask.load(.acquire));
    try source.pump(); try t.expect(source.owner.generation != null);
    // No future Render attempt owns this exhausted counter: the actual journal
    // entry was terminally consumed. Restore while real destination roles still
    // retain the source anchor, before their Control return can permit disposal.
    role.store(initial, .release); role_restored = true;
    const after = owner.referenceCount(); try callback(destination);
    try t.expectEqual(after, owner.referenceCount()); try t.expectEqual(@as(usize, 1), (queue.write_position.load(.acquire) -% queue.read_position.load(.acquire)));
    try clearSnapshots(destination);
    const result = destination.control.pollCompletion() orelse return error.MissingCompletion;
    try t.expect(result.instance.eql(instance) and result.reason == .rejected);
    try t.expect(destination.control.pollCompletion() == null);
    try source.pump();
    try t.expect(source.owner.generation == null);
    try t.expectEqual(@as(u32, 0), destination.control.telemetry().live_instances);
}
