//! Admission for the opt-in four-source Worker/Render stable-loop recipe.
//! Both functions run on the sole host only after all prior calls returned.
//! The host excludes external Control, ingress, Worker, Render/device, lifecycle,
//! borrowed-source and snapshot callers throughout the admitted pair. Idle
//! atomic observations do NOT establish that exclusion. The host starts only
//! one workerOneV1 and one render, then joins both before checkAfter or Control.
//! This file never installs observers, invokes a service operation, waits,
//! acquires ownership or changes runtime state. Worker completion/result proof
//! belongs to the fixture; workerOneV1 returning true alone is not decode proof.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const rt = audio.runtime;
const streaming = @import("sme-streaming");
const stream = streaming.stream;

pub const SourceProof = struct {
    handle: streaming.Handle,
    identity: streaming.SourceIdentity,
    ring: *streaming.Ring,
    asset: *stream.Asset,
    options: stream.Open,
    prepared: *const rt.music_group.PreparedLayer,
    consumed: u64,
    visible: u64,
    produced: u64,
    references: u32,
    capacity_frames: u32,
    pending_job: ?u16,
    sample_reads: u64,
};
pub const JobProof = struct {
    slot: u16,
    id: u64,
    state: enum { queued, completed },
    handle: streaming.Handle,
    descriptor: music.trace.schema.readiness.JobDescriptor,
    ordinal: u64,
    count: u32,
};
pub const Proof = struct {
    frames: u32,
    render_frame: u64,
    call_sequence: u64,
    group: rt.GroupHandle,
    physical_group: rt.music_group.Handle,
    prepared: *const rt.music_group.Prepared,
    generation_address: *anyopaque,
    generation: u64,
    segment: u64,
    start_render_frame: u64,
    rendered_frames: u64,
    cursor: u64,
    loop_epoch: u64,
    loop: rt.music_group.Loop,
    transport_epoch: u64,
    device_epoch: u64,
    sources: [4]SourceProof,
    jobs: [4]JobProof = undefined,
    job_count: usize = 0,
    queued_count: usize = 0,
    publication_head: u64,
    publication_tail: u64,
    service_next_job: u64,
    service_next_generation: u64,
    control_tick: u64,
    control_next_sequence: u64,
    owner_config: @FieldType(music.MusicRuntime, "config"),
    service_profile: streaming.StreamCapacityProfile,
};

fn require(value: bool) !void {
    if (!value) return error.PairAdmissionRejected;
}
fn emptyMpsc(queue: anytype) !void {
    try require(queue.occupied.load(.acquire) == 0);
    // Include claimed-but-not-counted producer cells. Host exclusion remains
    // essential: these reads cannot prevent a caller from arriving afterward.
    for (&queue.cells) |*cell| try require(cell.state.load(.acquire) == 0);
}
fn emptySpsc(queue: anytype) !void {
    try require(queue.write_position.load(.acquire) == queue.read_position.load(.acquire));
}

fn inspect(owner: *music.MusicRuntime, renderer: *rt.RuntimeRenderer, service: *stream.Service, required_visible: u32) !Proof {
    const control = owner.control;
    try require(owner.renderer == renderer and renderer.runtime == control and control.music_runtime == owner);
    try require(owner.owned_streaming == service and owner.worker_streaming.load(.acquire) == service and control.streaming_service == service);
    try require(!owner.control_guard.load(.acquire) and !owner.worker_guard.load(.acquire) and !owner.request_guard.load(.acquire));
    try require(owner.active_producers.load(.acquire) == 0 and !owner.direct_state_busy.load(.acquire));
    try require(!control.control_active.load(.acquire) and control.tick_v1.active.load(.acquire) == 0 and !control.voice_binding_active.load(.acquire));
    try require(!service.worker_busy.load(.acquire) and renderer.device_access.load(.acquire) == 0 and !renderer.device_callbacks_active.load(.acquire));
    const call_sequence = renderer.call_sequence.load(.acquire);
    try require(call_sequence % 2 == 0 and !renderer.call_sequence_exhausted.load(.acquire));
    try require(owner.mode == .versioned and owner.state == .playing and !owner.unloading and !owner.control_torn_down);
    try require(!owner.shutdown_requested.load(.acquire) and control.accepting.load(.acquire) and !control.shutdown_submitted.load(.acquire) and !control.shutdown_applied and !control.scheduled.shutdown_requested.load(.acquire));
    try require(owner.load.state.load(.acquire) == .idle and owner.reload.state.load(.acquire) == .idle);
    try require(owner.load.candidate == null and owner.reload.candidate == null and owner.load_ticket == null);
    try require(owner.pending == null and owner.preparing == null and owner.action == null and owner.action_ticket == null and owner.in_flight == null and owner.interruption == null);
    try require(owner.confirmed_fill == null and owner.fill_continuation == null and !owner.cleanup_stop_pending and owner.resuming_request == null and owner.paused_coordinate == null);
    try require(owner.resident_state == null and owner.live_reload == null and owner.device_event == null and owner.device_recovery_state == null);
    try require(owner.tick_scope == null and owner.tick_entry == .idle and owner.queue_count == 0);
    try require(owner.active_source_incarnation == 1 and owner.source_switch_count == 0 and owner.stream_fault_count == 0 and owner.worker_failure.load(.acquire) == 0);
    for (owner.retired_groups) |entry| try require(entry == null);
    for (owner.switched_source_retirements) |entry| try require(entry == null);
    try require(owner.borrowed_sounds.outstanding == 0);
    for (&owner.borrowed_sounds.cells) |*cell| try require(cell.state.load(.acquire) & 7 == 0);
    for (&owner.snapshots) |*snapshot| try require(snapshot.readers.load(.acquire) == 0);
    for (&control.snapshots) |*snapshot| try require(snapshot.readers.load(.acquire) == 0);
    try emptyMpsc(&owner.ingress);
    try emptyMpsc(&control.normal);
    try emptyMpsc(&control.reserved);
    try emptyMpsc(&control.layer_stop_ingress);
    try emptySpsc(&control.deltas);
    try require(control.scheduled.intent_read.load(.acquire) == control.scheduled.intent_write.load(.acquire));
    for (&control.scheduled.slots) |*slot| switch (slot.state.load(.acquire)) {
        .free, .terminal => {},
        else => return error.PairPendingRenderCommand,
    };
    for (&control.scheduled.intents) |*intent| try require(intent.state.load(.acquire) == 0 or intent.state.load(.acquire) == 3);
    for (&control.scheduled.plans) |*plan| if (plan.active) {
        try require(plan.cancelled.load(.acquire) or plan.executed_count.load(.acquire) == plan.total_phases);
    };
    try require(control.resident_transaction_slot.state.load(.acquire) == .free);
    try require(control.layer_manager == null and control.graph_clock_manager == null and control.source_continuity_manager == null);
    for (&control.layer_changes) |*change| try require(!change.occupied);
    try require(renderer.bus_graph == null and renderer.mixer.graph == null and renderer.mixer.graph_binding == null);
    for (renderer.mixer.graph_programs) |program| try require(program == null);
    try require(renderer.mixer.music_gain == 1 and renderer.mixer.master_gain_current == 1 and renderer.mixer.master_gain_target == 1 and renderer.mixer.master_gain_step == 0);
    try require(!renderer.stream_visibility_error and service.runtime_attached and !service.replay_mode);

    const generation = owner.generation orelse return error.PairMissingGeneration;
    try require(owner.worker_generation.load(.acquire) == generation and generation.retirement.load(.acquire) == .active);
    try require(generation.service == service and generation.preparation_failure == null and !generation.close_failed.load(.acquire));
    try require(generation.preparation_leases == 0 and generation.pending_plan_leases == 0 and generation.layer_controller_leases == 0);
    var generations: usize = 0;
    for (owner.generations.entries) |entry| if (entry) |value| {
        generations += 1;
        try require(value.payload == generation and !value.candidate and value.borrowed_resident_pcm == 0 and value.payload.retirement.load(.acquire) == .active);
    };
    try require(generations == 1 and owner.generations.initial_reservation == null);
    const director = generation.director orelse return error.PairMissingDirector;
    try require(!director.paused and director.suspended_target_entry == null and director.pause_acceptance == null and director.resume_acceptance == null and director.desired == null);
    for (director.pending) |pending| try require(!pending.active);

    const handle = owner.active_group orelse return error.PairMissingGroup;
    const group = renderer.musicGroup(handle) orelse return error.PairMissingGroup;
    try require(group.state == .playing and !group.paused and !group.degraded and !group.fault_reported and group.underrun_frame == null and group.source_switch.pending == null);
    try require(group.layer_count == 4 and group.accounting_count == 4 and group.source_incarnation == 1 and group.mutation_epoch == 1);
    try require(group.optional_dropped == 0 and group.virtualized == 0 and group.realized == 0 and group.dropped == 0 and group.stolen == 0);
    try require(group.prepared.emergency == null and !group.prepared.policy_managed and group.prepared.layer_count == 4);
    try require(group.prepared.gain == 1 and group.prepared.ramp_frames == 0 and group.gain_current == 1 and group.gain_target == 1 and group.gain_step == 0 and group.ramp_remaining == 0);
    const loop = group.loop orelse return error.PairNotLooping;
    try require(loop.start == 0 and loop.end == group.frames and group.frames != 0 and std.meta.eql(group.loop, group.prepared.loop));
    try require(group.prepared.start_cursor == 0 and group.prepared.start_loop_epoch == 0 and group.segment == group.original_segment and owner.rendering_segment == group.segment);
    try require(group.generation == generation.runtime_generation and group.prepared.generation == group.generation);
    const frame = renderer.renderFrame();
    try require(frame >= group.start_render_frame and frame - group.start_render_frame == group.rendered_frames);
    try require(group.cursor == group.rendered_frames % group.frames and group.loop_epoch == group.rendered_frames / group.frames);
    const transport = generation.transport;
    try require(!transport.paused and transport.anchor_render == group.start_render_frame and transport.anchor_elapsed == 0);
    try require(control.scheduled.transport_epoch == transport.transport_epoch and control.scheduled.asset_generation == generation.runtime_generation);
    var physical_groups: usize = 0;
    for (&renderer.mixer.groups) |*physical| if (physical.state == .playing or physical.state == .releasing) {
        physical_groups += 1;
        try require(physical == group);
    };
    try require(physical_groups == 1);
    var prepared_groups: usize = 0;
    for (&control.prepared_groups, 0..) |*prepared, index| if (prepared.occupied) {
        prepared_groups += 1;
        try require(index == handle.index and prepared.generation == handle.generation and &prepared.prepared == group.prepared);
        try require(!prepared.generation_credit_releasing and prepared.graph_source_replaced.load(.acquire) == 0 and !prepared.terminal.published.load(.acquire));
        try require(prepared.emergency == null and prepared.source_ownership.initial_retire_frame == null);
    };
    try require(prepared_groups == 1);

    var result: Proof = .{
        .frames = required_visible,
        .render_frame = frame,
        .call_sequence = call_sequence,
        .group = handle,
        .physical_group = group.handle,
        .prepared = group.prepared,
        .generation_address = generation,
        .generation = generation.runtime_generation,
        .segment = group.segment,
        .start_render_frame = group.start_render_frame,
        .rendered_frames = group.rendered_frames,
        .cursor = group.cursor,
        .loop_epoch = group.loop_epoch,
        .loop = loop,
        .transport_epoch = transport.transport_epoch,
        .device_epoch = transport.device_epoch,
        .sources = undefined,
        .publication_head = service.publication_head.load(.acquire),
        .publication_tail = service.publication_tail.load(.acquire),
        .service_next_job = service.next_job,
        .service_next_generation = service.next_generation,
        .control_tick = owner.tick,
        .control_next_sequence = control.next_control_sequence,
        .owner_config = owner.config,
        .service_profile = service.profile,
    };
    var occupied: usize = 0;
    for (service.slots) |slot| occupied += @intFromBool(slot.occupied);
    try require(occupied == 4);
    for (group.layers[0..4], 0..) |*layer, index| {
        try require(layer.prepared == &group.prepared.layers[index] and layer.prepared.required and layer.prepared.initial_state == .real and layer.prepared.gain == 1);
        try require(layer.state == .real and layer.source_override == null and layer.continuity_source == null and layer.automation == null and layer.release_remaining == 0);
        try require(layer.gain_current == 1 and layer.gain_target == 1 and layer.gain_step == 0 and layer.ramp_remaining == 0);
        const source = layer.stream() orelse return error.PairMissingSource;
        try require(source.validate());
        const slot_index = for (service.slots, 0..) |*slot, i| {
            if (slot.occupied and &slot.pcm_ring == source.ring and slot.generation == source.identity.stream_generation) break i;
        } else return error.PairMissingStream;
        const slot = &service.slots[slot_index];
        const source_handle: streaming.Handle = .{ .index = @intCast(slot_index), .generation = slot.generation };
        try require(service.slot_guards[slot_index].load(.acquire) == 0 and !slot.cancel.load(.acquire) and slot.failed == .none and !slot.asset.retired.load(.acquire));
        try require(slot.options.generation == group.generation and slot.options.transport_epoch == transport.transport_epoch and std.meta.eql(slot.options.loop, source.identity.loop));
        try require(source.identity.asset == slot.asset.sound.key.id and source.identity.asset_generation == group.generation and source.identity.transport_epoch == transport.transport_epoch);
        try require(std.meta.eql(source.identity.encoded_hash, slot.asset.sound.audio_hash) and std.meta.eql(source.identity.profile_hash, service.profile.hash()));
        try require(source.identity.profile_id == service.profile.id and source.identity.start_cursor == 0 and source.identity.start_loop_epoch == 0 and source.identity.frame_count == group.frames);
        try require(source.identity.loop != null and source.identity.loop.?.start == 0 and source.identity.loop.?.end == loop.end);
        const ring = source.ring;
        try require(ring.gated and ring.order_render == null and ring.consume_observer == null and !ring.stopped.load(.acquire));
        const consumed = ring.consumed.load(.acquire);
        const visible = ring.visible_produced.load(.acquire);
        const produced = ring.produced.load(.acquire);
        try require(consumed == group.rendered_frames and consumed <= visible and visible <= produced);
        try require(visible - consumed >= required_visible and produced - consumed <= ring.capacity_frames);
        for (result.sources[0..index]) |old| try require(old.handle.index != source_handle.index and old.identity.asset != source.identity.asset);
        const routes = renderer.mixer.group_routes[group.handle.index][index];
        try require(routes.current == null and routes.previous == null and routes.remaining == 0);
        result.sources[index] = .{ .handle = source_handle, .identity = source.identity, .ring = ring, .asset = slot.asset, .options = slot.options, .prepared = layer.prepared, .consumed = consumed, .visible = visible, .produced = produced, .references = ring.references.load(.acquire), .capacity_frames = ring.capacity_frames, .pending_job = slot.pending_job, .sample_reads = layer.sample_reads };
    }
    for (service.jobs, 0..) |*job, index| {
        const state = job.state.load(.acquire);
        if (state == .free) continue;
        try require(state == .queued or state == .completed);
        try require(result.job_count < result.jobs.len and job.count > 0 and job.descriptor.job != 0);
        const source = for (result.sources) |value| {
            if (value.handle.index == job.handle.index and value.handle.generation == job.handle.generation) break value;
        } else return error.PairUnrelatedJob;
        try require(source.pending_job != null and source.pending_job.? == index and job.ordinal == source.produced and job.count <= source.capacity_frames and job.count <= service.profile.decode_chunk_frames);
        try require(job.descriptor.generation == source.identity.asset_generation and job.descriptor.transport_epoch == source.identity.transport_epoch and job.descriptor.asset == source.identity.asset);
        try require(job.descriptor.group == source.options.group and job.descriptor.layer == source.options.layer and job.descriptor.operation == .decode);
        const coordinate = source.ring.coordinate(job.ordinal) orelse return error.PairInvalidJob;
        try require(job.descriptor.target_cursor == coordinate.cursor and job.descriptor.loop_epoch == coordinate.loop_epoch);
        result.jobs[result.job_count] = .{ .slot = @intCast(index), .id = job.descriptor.job, .state = if (state == .queued) .queued else .completed, .handle = job.handle, .descriptor = job.descriptor, .ordinal = job.ordinal, .count = job.count };
        result.job_count += 1;
        result.queued_count += @intFromBool(state == .queued);
    }
    for (result.sources) |source| if (source.pending_job) |pending| {
        var found = false;
        for (result.jobs[0..result.job_count]) |job| found = found or job.slot == pending;
        try require(found);
    };
    return result;
}

/// Caller must uphold the host exclusion contract above. This is a direct
/// pre-pair state test, never a lifecycle lock or evidence of actual overlap.
pub fn check(owner: *music.MusicRuntime, renderer: *rt.RuntimeRenderer, service: *stream.Service, frames: u32) !Proof {
    try require(frames != 0 and frames <= owner.config.quantum_frames);
    const result = try inspect(owner, renderer, service, frames);
    if (result.queued_count == 0) return error.PairMissingQueuedDecode;
    _ = try std.math.add(u64, result.render_frame, frames);
    _ = try std.math.add(u64, result.call_sequence, 2);
    return result;
}

/// Run only after both genuine calls returned, before Control can accept PCM,
/// enqueue work or retire anything. Actual decode success is checked separately
/// from the fixture's selected/completed job/result facts.
pub fn checkAfter(owner: *music.MusicRuntime, renderer: *rt.RuntimeRenderer, service: *stream.Service, frames: u32, before: Proof) !void {
    try require(frames == before.frames and frames != 0);
    const after = try inspect(owner, renderer, service, 0);
    try require(after.render_frame == try std.math.add(u64, before.render_frame, frames));
    try require(after.call_sequence == try std.math.add(u64, before.call_sequence, 2));
    try require(after.group.eql(before.group) and after.physical_group.eql(before.physical_group) and after.prepared == before.prepared and after.generation_address == before.generation_address);
    try require(after.generation == before.generation and after.segment == before.segment and after.start_render_frame == before.start_render_frame and std.meta.eql(after.loop, before.loop));
    try require(after.transport_epoch == before.transport_epoch and after.device_epoch == before.device_epoch);
    try require(after.rendered_frames == try std.math.add(u64, before.rendered_frames, frames));
    try require(after.control_tick == before.control_tick and after.control_next_sequence == before.control_next_sequence and std.meta.eql(after.owner_config, before.owner_config));
    try require(after.service_next_job == before.service_next_job and after.service_next_generation == before.service_next_generation and std.meta.eql(after.service_profile, before.service_profile));
    try require(after.publication_head == before.publication_head and after.publication_tail == before.publication_tail);
    for (after.sources, before.sources) |now, old| {
        try require(std.meta.eql(now.handle, old.handle) and std.meta.eql(now.identity, old.identity) and std.meta.eql(now.options, old.options));
        try require(now.ring == old.ring and now.asset == old.asset and now.prepared == old.prepared and now.references == old.references and now.capacity_frames == old.capacity_frames and now.pending_job == old.pending_job);
        try require(now.consumed == try std.math.add(u64, old.consumed, frames));
        try require(now.produced == old.produced and now.visible >= old.visible);
    }
    try require(after.job_count == before.job_count);
    for (after.jobs[0..after.job_count], before.jobs[0..before.job_count]) |now, old| {
        try require(now.slot == old.slot and now.id == old.id and std.meta.eql(now.handle, old.handle) and std.meta.eql(now.descriptor, old.descriptor) and now.ordinal == old.ordinal and now.count == old.count);
        if (old.state == .completed) try require(now.state == .completed);
    }
}
