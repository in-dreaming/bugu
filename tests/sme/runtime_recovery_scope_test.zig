//! Narrow production-Generation ownership tests over real compiled four-stem
//! banks, file-backed Opus assets, Service slots/jobs and prepared group leases.
//! These do not claim device-loss, schedule-execution or audible recovery proof.
const std = @import("std");
const f = @import("runtime_stream_crossfade_fixture.zig");
const planner = @import("sme-planner");
const rt = f.rt;
const music = f.music;
const t = std.testing;
const Generation = std.meta.Child(std.meta.Child(@FieldType(music.MusicRuntime, "generation")));
const Window = std.meta.Child(std.meta.Child(@FieldType(Generation, "windows")));
const Scope = @FieldType(Window, "scope");
const CrossfadeBinding = std.meta.Child(@FieldType(@FieldType(music.MusicRuntimeConfigV1, "crossfade"), "bindings"));
const crossfade_bindings = [_]CrossfadeBinding{.{ .transition_id = f.transition_id, .curve = .linear }};

fn create() !*f.Files {
    var config = f.default_config;
    config.streaming_reservation = .release_profile;
    config.crossfade = .{ .bindings = &crossfade_bindings };
    const files = try f.Files.create(.{}, config);
    errdefer files.finish() catch unreachable;
    try files.load();
    try t.expectEqual(@as(u32, 0), files.run.owner.generation.?.windowCount());
    return files;
}

fn finish(files: *f.Files) !void {
    // This fixture owns every candidate it opened. Close admission using the
    // production scoped retirement APIs before ordinary shutdown progresses
    // actual Worker, visibility, group and provider acknowledgement.
    const generation = files.run.owner.generation.?;
    for (generation.windows) |value| if (value) |window| {
        generation.retireRequestWindowsScoped(window.scope, window.request_id);
    };
    try generation.collectWindows();
    try files.finish();
}

fn segmentIndex(generation: *Generation) !u32 {
    for (generation.loaded.tables.segments, 0..) |segment, index| {
        if (segment.key.id == f.segment_source.value()) return @intCast(index);
    }
    return error.MissingFixtureSegment;
}

fn bindings(generation: *Generation, scope: Scope, id: u64) ![f.source_count]planner.StreamBinding {
    const selected = generation.requestBindingsScoped(scope, id);
    try t.expectEqual(f.source_count, selected.len);
    var result: [f.source_count]planner.StreamBinding = undefined;
    @memcpy(&result, selected);
    return result;
}

fn prepareGroup(files: *f.Files, scope: Scope, id: u64, index: u32, cursor: u64) !rt.GroupHandle {
    const generation = files.run.owner.generation.?;
    const segment = generation.loaded.tables.segments[index];
    var layers: [f.source_count]rt.MusicGroupLayer = undefined;
    var layout: rt.channel_layout.ChannelLayout = undefined;
    for (generation.loaded.tables.layers[segment.layers.first..][0..segment.layers.count], 0..) |layer, i| {
        const sound = generation.loaded.tables.sounds[layer.sound];
        layout = try rt.channel_layout.ChannelLayout.init(sound.layout, sound.channels, sound.channel_mask);
        layers[i] = .{
            .owner = &generation.owners[layer.sound],
            .layout = layout,
            .generation = generation.runtime_generation,
            .asset_frame_origin = layer.source_start,
            .stream = try generation.sourceForScoped(scope, id, layer.key.id),
        };
    }
    return files.run.control.prepareMusicGroup(.{
        .segment = segment.key.id,
        .generation = generation.runtime_generation,
        .layout = layout,
        .layers = &layers,
        .segment_frames = segment.frames,
        .start_cursor = cursor,
        .loop = .{ .start = segment.loop_start, .end = segment.loop_end },
    }, files.run.renderer.mixer.output_layout, 48000);
}

test "recovery scope same numeric ID isolates actual windows sources bindings groups and retirement" {
    const files = try create();
    defer finish(files) catch unreachable;
    const generation = files.run.owner.generation.?;
    const index = try segmentIndex(generation);
    const id: u64 = 7;
    try generation.prepareRestoreWindows(id, index, 0, 0, 1, 0);
    try generation.prepareRestoreWindowsScoped(.device_recovery, id, index, 128, 0, 2, 0);
    try t.expectEqual(@as(u32, 4), generation.requestWindowCount(id));
    try t.expectEqual(@as(u32, 4), generation.requestWindowCountScoped(.request, id));
    try t.expectEqual(@as(u32, 4), generation.requestWindowCountScoped(.device_recovery, id));
    try t.expectEqual(@as(u32, 8), generation.windowCount());
    const requested = try bindings(generation, .request, id);
    try t.expectEqualSlices(planner.StreamBinding, &requested, generation.requestBindings(id));
    const recovered = try bindings(generation, .device_recovery, id);
    for (requested, recovered) |old, fresh| {
        try t.expectEqual(old.layer, fresh.layer);
        try t.expect(!std.meta.eql(old.handle, fresh.handle));
        const source = try generation.sourceFor(id, old.layer);
        const recovery = try generation.sourceForScoped(.device_recovery, id, fresh.layer);
        try t.expect(source.validate() and recovery.validate());
        try t.expectEqual(@as(u64, 1), source.identity.transport_epoch);
        try t.expectEqual(@as(u64, 2), recovery.identity.transport_epoch);
        try t.expectEqual(old.source_cursor, source.identity.start_cursor);
        try t.expectEqual(old.source_cursor + 128, recovery.identity.start_cursor);
        try t.expect(source.ring != recovery.ring);
    }

    var request_group: ?rt.GroupHandle = try prepareGroup(files, .request, id, index, 0);
    defer if (request_group) |group| files.run.control.releaseMusicGroup(group) catch unreachable;
    var recovery_group: ?rt.GroupHandle = try prepareGroup(files, .device_recovery, id, index, 128);
    defer if (recovery_group) |group| files.run.control.releaseMusicGroup(group) catch unreachable;
    generation.bindRequestWindows(id, request_group.?);
    generation.bindRequestWindowsScoped(.device_recovery, id, recovery_group.?);
    try t.expectEqual(@as(u32, 4), generation.groupWindowCount(request_group.?));
    try t.expectEqual(@as(u32, 4), generation.groupWindowCount(recovery_group.?));
    try t.expectError(error.InvalidState, generation.bindPhysicalWindows(id, recovery_group.?));
    try t.expectError(error.InvalidState, generation.bindPhysicalWindowsScoped(.device_recovery, id, request_group.?));

    generation.retireRequestWindows(id);
    generation.bindExecutedRequestWindows(id, request_group.?);
    try generation.collectWindows();
    // The prepared group retains the four genuinely retiring request slots.
    try t.expectEqual(@as(u32, 8), generation.windowCount());
    try t.expectEqual(@as(usize, 0), generation.requestBindings(id).len);
    _ = try bindings(generation, .device_recovery, id);
    try files.run.control.releaseMusicGroup(request_group.?);
    request_group = null;
    try generation.collectWindows();
    try t.expectEqual(@as(u32, 0), generation.requestWindowCount(id));
    try t.expectEqual(@as(u32, 4), generation.requestWindowCountScoped(.device_recovery, id));
    try t.expectEqual(@as(u32, 4), generation.windowCount());

    // A later ordinary request is allowed to reuse this numeric value while
    // the recovered physical group still owns its distinct scope and handles.
    try generation.prepareRestoreWindows(id, index, 256, 0, 1, 0);
    const later = try bindings(generation, .request, id);
    for (later, recovered) |fresh, retained| try t.expect(!std.meta.eql(fresh.handle, retained.handle));
    try t.expectEqual(@as(u32, 8), generation.windowCount());
    generation.retireRequestWindows(id);
    try generation.collectWindows();
    try t.expectEqual(@as(u32, 4), generation.windowCount());
    generation.retireGroupWindows(recovery_group.?);
    try generation.collectWindows();
    try t.expectEqual(@as(u32, 4), generation.groupWindowCount(recovery_group.?));
    try t.expectEqual(@as(usize, 0), generation.requestBindingsScoped(.device_recovery, id).len);
    try files.run.control.releaseMusicGroup(recovery_group.?);
    recovery_group = null;
    try generation.collectWindows();
    try t.expectEqual(@as(u32, 0), generation.windowCount());
}

test "recovery scope global supply includes both scopes and excludes only the exact candidate" {
    const files = try create();
    defer finish(files) catch unreachable;
    const generation = files.run.owner.generation.?;
    const service = generation.service.?;
    const index = try segmentIndex(generation);
    const id: u64 = 19;
    try generation.prepareRestoreWindows(id, index, 0, 0, 1, 0);
    try generation.prepareRestoreWindowsScoped(.device_recovery, id, index, 128, 0, 2, 0);
    const requested = try bindings(generation, .request, id);
    const recovered = try bindings(generation, .device_recovery, id);
    const free_before = service.free_job_count;
    try generation.prefetchWindowsExcluding(.{ .scope = .device_recovery, .request_id = id }, 0);
    try t.expectEqual(free_before - 4, service.free_job_count);
    for (requested) |binding| try t.expect(service.slots[binding.handle.index].pending_job != null);
    for (recovered) |binding| try t.expect(service.slots[binding.handle.index].pending_job == null);
    try generation.prefetchRequestWindows(id, 0);
    try t.expectEqual(free_before - 4, service.free_job_count);
    for (recovered) |binding| try t.expect(service.slots[binding.handle.index].pending_job == null);
    try generation.prefetchWindows(0);
    try t.expectEqual(free_before - 8, service.free_job_count);
    for (recovered) |binding| try t.expect(service.slots[binding.handle.index].pending_job != null);
    try t.expectEqual(@as(u32, 8), generation.windowCount());
    generation.retireRequestWindows(id);
    generation.retireRequestWindowsScoped(.device_recovery, id);
    try generation.collectWindows();
    // Cancellation cannot erase genuine queued Worker obligations.
    try t.expectEqual(@as(u32, 8), generation.windowCount());
    try files.workerDrain();
    try files.run.pump();
    try generation.collectWindows();
    try t.expectEqual(@as(u32, 0), generation.windowCount());
    try t.expectEqual(free_before, service.free_job_count);
}

test "recovery scope partial Service open retires only its own acquired windows" {
    const files = try create();
    defer finish(files) catch unreachable;
    const generation = files.run.owner.generation.?;
    const service = generation.service.?;
    const index = try segmentIndex(generation);
    const segment = generation.loaded.tables.segments[index];
    const layer = generation.loaded.tables.layers[segment.layers.first];
    const id: u64 = 29;
    try generation.prepareRestoreWindows(id, index, 0, 0, 1, 0);
    const requested = try bindings(generation, .request, id);
    var blockers: [rt.streaming.release_profile.max_streams]rt.streaming.Handle = undefined;
    var count: usize = 0;
    defer for (blockers[0..count]) |handle| service.close(handle) catch unreachable;
    // Occupy actual existing Service slots. The recovery call can acquire two
    // windows before real capacity rejection; no capacity counter is edited.
    const blocker_count = service.free_stream_count - 2;
    for (0..blocker_count) |_| {
        blockers[count] = try service.open(try generation.streamAsset(layer.sound), .{
            .generation = generation.runtime_generation,
            .transport_epoch = 1,
            .group = 900,
            .layer = layer.key.id,
            .start_cursor = layer.source_start,
        });
        count += 1;
    }
    try t.expectEqual(@as(usize, 2), service.free_stream_count);
    try t.expectError(error.StreamCapacity, generation.prepareRestoreWindowsScoped(.device_recovery, id, index, 128, 0, 2, 0));
    try t.expectEqual(@as(u32, 4), generation.requestWindowCount(id));
    try t.expectEqual(@as(u32, 2), generation.requestWindowCountScoped(.device_recovery, id));
    try t.expectEqual(@as(u32, 6), generation.windowCount());
    try t.expectEqual(@as(usize, 0), generation.requestBindingsScoped(.device_recovery, id).len);
    try t.expectEqualSlices(planner.StreamBinding, &requested, generation.requestBindings(id));
    for (requested) |binding| try t.expect((try generation.sourceFor(id, binding.layer)).validate());
    try generation.collectWindows();
    try t.expectEqual(@as(u32, 0), generation.requestWindowCountScoped(.device_recovery, id));
    try t.expectEqual(@as(u32, 4), generation.requestWindowCount(id));
    try t.expectEqual(@as(u32, 4), generation.windowCount());
    try t.expectEqual(@as(usize, 2), service.free_stream_count);
}
