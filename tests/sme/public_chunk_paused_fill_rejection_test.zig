//! Real paused profile-4 resources and read-only rejection before attachment.
//! Reframing and checksum-correct mutation below are negative evidence only.
const h = @import("public_chunk_fill_state_fixture.zig");
const p = @import("public_chunk_paused_fill_fixture.zig");
const std = h.std;
const t = h.t;
const a = h.a;
const public = h.public;
const replay = h.replay;
const chunks = h.chunks;
const trace = h.trace;
const save = h.save;

fn emitFrame(file: std.Io.File, frame: chunks.EncodedFrame) !void {
    try file.writeStreamingAll(t.io, frame.header);
    try file.writeStreamingAll(t.io, frame.payload);
}

/// Copy of the active-fill negative helper: retain genuine inputs/schedule,
/// replacing only the three references to one external snapshot resource.
fn rewriteExternalSnapshot(original: *h.SourceFile, original_table: *const public.SnapshotResources, changed: trace.schema.lifecycle.SnapshotResource, temporary: *t.TmpDir) !h.SourceFile {
    const buffers = try h.Buffers.create();
    defer buffers.destroy();
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    const prepared = try replay.Source.preflightWithFillStateResources(original.source(), buffers.resources().preflight, h.limits(), original_table, decoded);
    var inputs = try replay.Source.InputCursor.init(&prepared, buffers.resources().groups);
    var schedule = try replay.Source.ScheduleCursor.init(&prepared, buffers.resources().schedule);
    const preamble = try chunks.Preamble.init(prepared.framing.identity, h.profile, @splat(0xa7));
    var encoder = try chunks.Encoder.init(preamble);
    const writer = try temporary.dir.createFile(t.io, "semantic.part", .{ .exclusive = true });
    var writing = true;
    defer if (writing) writer.close(t.io);
    const scratch = buffers.export_scratch;
    try writer.writeStreamingAll(t.io, try chunks.encodePreamble(&scratch.preamble, preamble));
    const beginning = (try inputs.next()) orelse return error.NoBegin;
    try emitFrame(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{beginning.value}, &.{}));
    while (try schedule.next()) |row| try emitFrame(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{}, &.{row.value}));
    var host: usize = 0;
    var lifecycle: usize = 0;
    var preparation: usize = 0;
    while (try inputs.next()) |row| {
        var value = row.value;
        switch (value.payload) {
            .state_host_operation => |*operation| if (operation.* == .call and operation.call.kind == .restore_submit) {
                operation.call.snapshot = changed;
                host += 1;
            },
            .lifecycle => |*entry| if (entry.payload == .restore_state) {
                entry.payload.restore_state.snapshot = changed;
                lifecycle += 1;
            },
            .generation_preparation => |*entry| if (entry.kind == .restore_state) {
                entry.snapshot = changed;
                preparation += 1;
            },
            else => {},
        }
        if (value.payload == .runtime_step and value.payload.runtime_step.kind == .end) {
            const count = encoder.input_total + 1;
            const ending: chunks.Terminal = .{
                .status = .complete,
                .total_inputs = count,
                .total_schedule = encoder.schedule_total,
                .data_chunk_count = encoder.next_sequence,
                .final_control_tick = value.position.control_tick,
                .final_control_frame = value.position.accepted_control_frame,
                .final_render_call_sequence = value.payload.runtime_step.render_call_sequence,
                .attempted_input_frontier = count,
                .attempted_schedule_frontier = encoder.schedule_total,
            };
            try emitFrame(writer, try encoder.encodeTerminal(&scratch.header, &scratch.payload, ending, value));
        } else try emitFrame(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{value}, &.{}));
    }
    try t.expectEqual(@as(usize, 1), host);
    try t.expectEqual(@as(usize, 1), lifecycle);
    try t.expectEqual(@as(usize, 1), preparation);
    try inputs.requireExhausted();
    try schedule.requireExhausted();
    writer.close(t.io);
    writing = false;
    try temporary.dir.renamePreserve("semantic.part", temporary.dir, "semantic.sme", t.io);
    const file = try temporary.dir.openFile(t.io, "semantic.sme", .{});
    return .{ .file = file, .length = (try file.stat(t.io)).size };
}

fn externalPausedCapture(bytes: []const u8, resources: *public.SnapshotResources, decoded: *save.Decoded) !void {
    const recording = try h.Recording.create();
    defer recording.destroy();
    const files = try h.Files.create(bytes, h.default_config);
    defer files.finish() catch unreachable;
    try recording.begin(files);
    try h.start(recording, files);
    const route = try h.prepare(recording, files);
    // Both authored occurrences use fill-a, but four real, distinct Opus
    // streams must roll well beyond the 6144-frame high watermark.
    try h.renderTo(recording, files, route.frames[1] + 16_448, 256);
    try h.expectWrapped(files, 2);
    const paused = try p.pause(recording, files, route);
    try p.capture(recording, files, resources, decoded);
    try t.expectEqual(save.Mode.paused, decoded.header.mode);
    try t.expectEqual(@as(?u8, 1), decoded.header.fill_occurrence);
    try t.expectEqual(h.f.segments[1].value(), decoded.header.physical_segment);
    try t.expectEqual(@as(u8, 0), decoded.header.entry_count);
    try t.expect(decoded.header.cursor >= 16_448 and decoded.header.cursor > 6144);
    try t.expectEqual(paused.effective_frame - route.frames[1], decoded.header.cursor);
    try t.expect(decoded.header.physical_path_id != 0 and decoded.header.physical_fill_route != null);
    try t.expectEqual(decoded.header.physical_path_id, decoded.header.path_id);
    try t.expectEqual(decoded.header.physical_fill_route, decoded.header.fill_route);
    try t.expect(decoded.header.source_exit_cue != 0);
    try p.stop(recording, files);
    try recording.finish(files);
}

test "profile4 external paused repeated fill rejects checksum-correct route exit and logical corruption before attachment" {
    const bytes = try h.build(true);
    defer a.free(bytes);
    {
        const recording = try h.Recording.create();
        defer recording.destroy();
        const retained = try h.Files.create(bytes, h.default_config);
        defer retained.finish() catch unreachable;
        const owner = retained.run.owner;
        const reads = retained.reads;
        const next = owner.ingress.next_ticket.load(.acquire);
        try t.expectError(error.UnsupportedCapability, owner.beginRecordingV1(h.profile));
        try t.expectEqual(@as(u64, 0), owner.tick);
        try t.expectEqual(@as(u64, 0), retained.run.renderer.renderFrame());
        try t.expectEqual(@as(u64, 0), retained.run.renderer.callObservation().sequence);
        try t.expectEqual(@as(usize, 0), owner.replayInputs().len);
        try t.expectEqual(next, owner.ingress.next_ticket.load(.acquire));
        try t.expectEqual(reads, retained.reads);
        try t.expect(owner.resident_state == null);
        try p.drained(retained);
        // The Render exemption is disabled by default and bound to the exact
        // attached Control, owner sink, original source and active profile 4.
        try t.expect(!owner.recordsSourceContinuityV1(retained.run.control, &owner.group_events, 1));
        const foreign = try h.Files.create(bytes, h.default_config);
        defer foreign.finish() catch unreachable;
        try recording.begin(retained);
        try t.expect(owner.recordsSourceContinuityV1(retained.run.control, &owner.group_events, 1));
        try t.expect(!owner.recordsSourceContinuityV1(foreign.run.control, &owner.group_events, 1));
        try t.expect(!owner.recordsSourceContinuityV1(retained.run.control, &foreign.run.owner.group_events, 1));
        try t.expect(!foreign.run.owner.recordsSourceContinuityV1(retained.run.control, &owner.group_events, 1));
        for ([_]u64{ 0, 2 }) |incarnation| try t.expect(!owner.recordsSourceContinuityV1(retained.run.control, &owner.group_events, incarnation));
        try recording.finish(retained);
        try t.expect(!owner.recordsSourceContinuityV1(retained.run.control, &owner.group_events, 1));
    }
    {
        var config = h.default_config;
        config.snapshot_profile = .stream_direct_v1;
        const recording = try h.Recording.create();
        defer recording.destroy();
        const direct = try h.Files.create(bytes, config);
        defer direct.finish() catch unreachable;
        try recording.beginProfile(direct, .stream_direct_state_serial_v1);
        try t.expect(!direct.run.owner.recordsSourceContinuityV1(direct.run.control, &direct.run.owner.group_events, 1));
        try recording.finish(direct);
    }
    const snapshots = try h.stateResources();
    defer a.destroy(snapshots);
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    try externalPausedCapture(bytes, snapshots, decoded);

    // A distinct real recording has external restore provenance only. Its PCM
    // companion comes from the successful paused install and stop, never from
    // any mutated resource or a candidate replay.
    const recording = try h.Recording.create();
    defer recording.destroy();
    const original = try h.Files.create(bytes, h.default_config);
    defer original.finish() catch unreachable;
    try recording.begin(original);
    _ = try p.restorePaused(recording, original, snapshots, decoded);
    try p.stop(recording, original);
    try recording.finish(original);
    const tables = original.run.owner.generation.?.loaded.tables;
    const fill_exit = for (tables.cues) |cue| {
        if (tables.segments[cue.segment].key.id == decoded.header.physical_segment and cue.frame == h.span) break cue;
    } else return error.MissingAuthoredFillExit;
    try t.expectEqual(.fill_exit, fill_exit.kind);
    try t.expect(fill_exit.key.id != decoded.header.source_exit_cue);

    const Mutation = enum { physical_path, physical_fill, route_path, route_fill, source_exit, physical_segment, cursor, logical_bar, logical_mode, logical_bytes };
    for ([_]Mutation{ .physical_path, .physical_fill, .route_path, .route_fill, .source_exit, .physical_segment, .cursor, .logical_bar, .logical_mode, .logical_bytes }) |mutation| {
        // Re-decode the exact original for every mutation; recompute both the
        // outer checksum and whole-resource identity using production codecs.
        try save.decode(snapshots.snapshot.slice(), decoded);
        switch (mutation) {
            .physical_path => decoded.header.physical_path_id = std.math.maxInt(u64),
            .physical_fill => decoded.header.physical_fill_route = null,
            .route_path => decoded.header.path_id = std.math.maxInt(u64),
            .route_fill => decoded.header.fill_route = null,
            .source_exit => decoded.header.source_exit_cue = fill_exit.key.id,
            .physical_segment => decoded.header.physical_segment = std.math.maxInt(u64),
            .cursor => decoded.header.cursor = h.span,
            .logical_bar => decoded.header.logical_bar += 1,
            .logical_mode => decoded.header.mode = .playing,
            .logical_bytes => decoded.logical.payload[0] ^= 1,
        }
        const invalid = try h.stateResources();
        defer a.destroy(invalid);
        try save.encode(decoded, &invalid.snapshot);
        const wire = invalid.snapshot.slice();
        try t.expectEqualSlices(u8, &save.hash(wire[0 .. wire.len - 32]), wire[wire.len - 32 ..]);
        try save.decode(wire, decoded);
        try public.requireSnapshotForProfile(decoded, h.profile);
        invalid.resource = save.resource(decoded, wire);
        const table = try h.stateResources();
        defer a.destroy(table);
        try table.registerForProfileV1(a, h.profile, invalid.resource.?, wire);
        var temporary = t.tmpDir(.{});
        defer temporary.cleanup();
        var source = try rewriteExternalSnapshot(&recording.finalized.?, snapshots, table.resource.?, &temporary);
        defer source.file.close(t.io);
        const buffers = try h.Buffers.create();
        defer buffers.destroy();
        // Framing, chronology, resource identity and the outer snapshot are
        // valid. Only bank-dependent semantic admission rejects these facts.
        const prepared = try replay.Source.preflightWithFillStateResources(source.source(), buffers.resources().preflight, h.limits(), table, decoded);
        try t.expectEqual(h.profile, prepared.runtime_profile);
        const candidate = try h.Files.create(bytes, h.default_config);
        defer candidate.finish() catch unreachable;
        const reads = candidate.reads;
        const next = candidate.run.owner.ingress.next_ticket.load(.acquire);
        source.owner = candidate.run.owner;
        if (buffers.session.recomputeWithFillStateResources(candidate.run.owner, source.source(), buffers.resources(), h.options(null), table, decoded)) |_| return error.InvalidPausedCompositionAccepted else |_| {}
        try h.expectPristine(candidate, buffers, reads, next);
        try h.expectDrained(candidate);
    }

    // Legacy profile 3 still rejects this genuine paused semantic-profile-3
    // resource, including through its compatibility registration/verification.
    try save.decode(snapshots.snapshot.slice(), decoded);
    try t.expectError(error.UnsupportedCapability, public.requireSnapshotForProfile(decoded, .stream_direct_state_serial_v1));
    const legacy_table = try h.stateResources();
    defer a.destroy(legacy_table);
    try t.expectError(error.UnsupportedCapability, legacy_table.registerV1(a, snapshots.resource.?, snapshots.snapshot.slice()));
    try t.expect(legacy_table.resource == null and legacy_table.snapshot.length == 0);
    try t.expectError(error.UnsupportedCapability, snapshots.verifyV1(a));
    for ([_]bool{ false, true }) |source_only| {
        const buffers = try h.Buffers.create();
        defer buffers.destroy();
        const candidate = try h.Files.create(bytes, h.default_config);
        defer candidate.finish() catch unreachable;
        const reads = candidate.reads;
        const next = candidate.run.owner.ingress.next_ticket.load(.acquire);
        recording.finalized.?.owner = candidate.run.owner;
        if (source_only) {
            if (replay.Source.preflightWithStateResources(recording.finalized.?.source(), buffers.resources().preflight, h.limits(), snapshots, decoded)) |_| return error.LegacySourceAcceptedPausedFill else |_| {}
        } else {
            if (buffers.session.recomputeWithStateResources(candidate.run.owner, recording.finalized.?.source(), buffers.resources(), h.options(null), snapshots, decoded)) |_| return error.LegacyReplayAcceptedPausedFill else |_| {}
        }
        try h.expectPristine(candidate, buffers, reads, next);
    }

    // Also keep the opposite capability boundary: a structurally valid
    // semantic-profile-2 envelope cannot be relabeled as profile-4 input.
    // This edited envelope is negative-only, not a genuine direct capture.
    try save.decode(snapshots.snapshot.slice(), decoded);
    decoded.header.profile_version = save.stream_direct_profile_version;
    decoded.header.mode = .playing;
    decoded.header.executed_prefix = 0;
    decoded.header.fill_occurrence = null;
    decoded.header.physical_path_id = 0;
    decoded.header.physical_fill_route = null;
    decoded.header.source_exit_cue = 0;
    decoded.header.fill_route = null;
    decoded.header.path_id = 0;
    const direct = try h.stateResources();
    defer a.destroy(direct);
    try save.encode(decoded, &direct.snapshot);
    try save.decode(direct.snapshot.slice(), decoded);
    try public.requireDirectSnapshot(decoded);
    try t.expectError(error.UnsupportedCapability, public.requireSnapshotForProfile(decoded, h.profile));
    const direct_resource = save.resource(decoded, direct.snapshot.slice());
    try t.expectError(error.UnsupportedCapability, legacy_table.registerForProfileV1(a, h.profile, direct_resource, direct.snapshot.slice()));
    try t.expect(legacy_table.resource == null and legacy_table.snapshot.length == 0);

    // Successful replay uses the untouched external resource and actual
    // original PCM proof after all negatives, proving rejection did not poison
    // either artifact. The supplied resource remains exactly preserved.
    const buffers = try h.Buffers.create();
    defer buffers.destroy();
    const candidate = try h.Files.create(bytes, h.default_config);
    defer candidate.finish() catch unreachable;
    const table = try h.stateResources();
    defer a.destroy(table);
    try table.registerForProfileV1(a, h.profile, snapshots.resource.?, snapshots.snapshot.slice());
    recording.finalized.?.owner = candidate.run.owner;
    var sink: h.PcmSink = .{ .owner = candidate.run.owner };
    var config = h.options(recording.pcm_proof);
    config.sink = sink.sink();
    const result = try buffers.session.recomputeWithFillStateResources(candidate.run.owner, recording.finalized.?.source(), buffers.resources(), config, table, decoded);
    try t.expectEqual(replay.State.complete, buffers.session.state);
    try t.expectEqual(.actual_runtime_and_ordered_records_match, result.evidence);
    try result.pcm.requireOriginalMatch();
    try t.expectEqualDeep(recording.pcm_proof.?.pcm_digest, result.pcm.pcm_digest);
    try t.expect(result.pcm.render_calls > 0 and result.pcm.audio_frames > 0);
    try t.expectEqual(result.pcm.audio_frames, sink.frames);
    try t.expectEqual(result.pcm.render_calls, sink.calls);
    try t.expectEqual(@as(u64, 0), sink.audible_samples);
    try t.expect(candidate.reads > 0 and !candidate.wrong_owner);
    try t.expectEqualDeep(snapshots.resource, table.resource);
    try t.expectEqualSlices(u8, snapshots.snapshot.slice(), table.snapshot.slice());
    try t.expect(!candidate.run.owner.streamReplayActiveV1() and !candidate.run.owner.owned_streaming.?.replay_mode);
    try t.expectEqual(@as(u64, 0), (try candidate.run.owner.snapshotV1()).stream_fault_count);
    try h.expectDrained(candidate);
}

fn cursorInput(order: u64, tick: u64, payload: trace.schema.InputPayload) trace.Input {
    return .{ .position = .{ .control_tick = tick, .accepted_control_frame = 0, .input_order = order }, .payload = payload };
}

fn cursorStep(profile: public.Profile, kind: trace.schema.RuntimeStepKind) trace.schema.InputPayload {
    return .{ .runtime_step = .{ .profile = profile, .kind = kind, .context = 1, .control_limit = if (kind == .control_tick) 32 else 0, .render_call_sequence = 0, .render_gate = 0, .next_command_sequence = 1, .next_request_id = 1 } };
}

fn cursorRequest(payload: trace.schema.RequestPayload) trace.schema.InputPayload {
    return .{ .request = .{ .request_id = 1, .producer = 1, .producer_order = 1, .context = 1, .payload = payload } };
}

test "profile4 pause resume grammar does not widen profile3 or permit requests inside state transactions" {
    // These compact synthetic prefixes establish grammar boundaries only;
    // runtime, resource and PCM evidence belongs to the real recording above.
    const bank: trace.schema.lifecycle.BankIdentity = .{ .major = 1, .minor = 0, .build_id = 7, .generation = 9, .content_hash = @splat(1) };
    const resource: trace.schema.lifecycle.SnapshotResource = .{ .schema_version = 1, .byte_size = 64, .bytes_hash = @splat(2), .bank_build_id = 7, .bank_generation = 9, .capture_render_frame = 0 };
    for ([_]trace.schema.RequestPayload{ .pause, .@"resume" }) |request| {
        for ([_]public.Profile{ .stream_direct_state_serial_v1, h.profile }) |profile| {
            const retained_inputs = [_]trace.Input{
                cursorInput(0, 0, cursorStep(profile, .begin)),
                cursorInput(1, 0, cursorStep(profile, .control_tick)),
                cursorInput(2, 1, cursorRequest(request)),
                cursorInput(3, 1, cursorStep(profile, .end)),
            };
            // The explicit chunk-only opt-in must never widen whole-envelope
            // retained validation, including profile 3 pause/resume rejection.
            try t.expectError(error.UnsupportedOperation, public.validate(&retained_inputs));
            var cursor = try public.ChunkCursor.beginForProfile(16, profile);
            try cursor.feed(&.{ cursorInput(0, 0, cursorStep(profile, .begin)), cursorInput(1, 0, cursorStep(profile, .control_tick)) });
            const input = cursorInput(2, 1, cursorRequest(request));
            if (profile == .stream_direct_state_serial_v1) {
                try t.expectError(error.UnsupportedOperation, cursor.feed(&.{input}));
                try t.expect(cursor.poisoned);
            } else {
                try cursor.feed(&.{input});
                try cursor.feed(&.{cursorInput(3, 1, cursorStep(profile, .end))});
                try cursor.finish();
            }
        }
        for ([_]trace.schema.StateHostKind{ .capture_begin, .restore_submit }) |kind| {
            var cursor = try public.ChunkCursor.beginForProfile(16, h.profile);
            try cursor.feed(&.{cursorInput(0, 0, cursorStep(h.profile, .begin))});
            try cursor.feed(&.{cursorInput(1, 0, .{ .state_host_operation = .{ .call = .{ .operation_serial = 1, .kind = kind, .context = 1, .bank = bank, .bank_index = 0, .bank_incarnation = 1, .snapshot = if (kind == .restore_submit) resource else null, .render_call_sequence = 0 } } })});
            try cursor.feed(&.{cursorInput(2, 0, .{ .state_host_operation = .{ .result = .{ .operation_serial = 1, .ticket = 11, .status = .submitted } } })});
            try cursor.feed(&.{cursorInput(3, 0, cursorStep(h.profile, .control_tick))});
            try t.expectError(error.InvalidOrder, cursor.feed(&.{cursorInput(4, 1, cursorRequest(request))}));
            try t.expect(cursor.poisoned);
        }
    }
}
