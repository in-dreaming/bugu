//! Settled DIRECT Stage2 only: real capture/restore host chronology, unchanged
//! snapshot semantic profile 2, one owned byte resource, fresh actual replay.
//! No active fill/suffix/paused continuity or broad workflow qualification.
const std = @import("std");
const f = @import("public_direct_state_replay_fixture.zig");
const music = f.music;
const trace = f.trace;
const public = f.public;
const a = f.a;
const t = std.testing;

fn chronology(inputs: []const trace.Input, expects_capture: bool) !void {
    var serial: u64 = 1;
    var pending: ?trace.schema.StateHostOperation = null;
    var captured: usize = 0;
    var restored: usize = 0;
    var capture_pending: usize = 0;
    var capture_ready: usize = 0;
    var restore_pending: usize = 0;
    var restore_installed: usize = 0;
    var capture_acks: usize = 0;
    var restore_acks: usize = 0;
    var submit_tick: ?u64 = null;
    var admission_tick: ?u64 = null;
    var install_tick: ?u64 = null;
    var preparation: usize = 0;
    for (inputs) |input| switch (input.payload) {
        .state_host_operation => |host| switch (host) {
            .call => |call| {
                try t.expect(pending == null);
                try t.expectEqual(serial, call.operation_serial);
                pending = call;
                switch (call.kind) {
                    .capture_begin => captured += 1,
                    .restore_submit => {
                        restored += 1;
                        submit_tick = input.position.control_tick;
                        try t.expect(call.snapshot != null);
                    },
                    .capture_ack => capture_acks += 1,
                    .restore_ack => restore_acks += 1,
                    else => {},
                }
            },
            .result => |result| {
                const call = pending orelse return error.ResultWithoutHostCall;
                try t.expectEqual(call.operation_serial, result.operation_serial);
                switch (call.kind) {
                    .capture_poll => switch (result.status) {
                        .pending => capture_pending += 1,
                        .ready => capture_ready += 1,
                        else => return error.UnexpectedCaptureResult,
                    },
                    .restore_poll => switch (result.status) {
                        .pending => restore_pending += 1,
                        .installed => {
                            restore_installed += 1;
                            install_tick = input.position.control_tick;
                        },
                        else => return error.UnexpectedRestoreResult,
                    },
                    else => {},
                }
                serial += 1;
                pending = null;
            },
        },
        .lifecycle => |value| if (value.payload == .restore_state) {
            try t.expect(pending == null);
            try t.expect(admission_tick == null);
            admission_tick = input.position.control_tick;
        },
        .generation_preparation => |value| if (value.kind == .restore_state) {
            try t.expect(pending == null);
            preparation += 1;
        },
        else => {},
    };
    try t.expect(pending == null);
    try t.expectEqual(@as(usize, @intFromBool(expects_capture)), captured);
    try t.expectEqual(@as(usize, @intFromBool(expects_capture)), capture_acks);
    try t.expectEqual(@as(usize, @intFromBool(expects_capture)), capture_ready);
    if (expects_capture) try t.expect(capture_pending > 0);
    try t.expectEqual(@as(usize, 1), restored);
    try t.expectEqual(@as(usize, 1), restore_acks);
    try t.expectEqual(@as(usize, 1), restore_installed);
    try t.expectEqual(@as(usize, 1), preparation);
    try t.expect(restore_pending >= 2);
    try t.expect(submit_tick.? < admission_tick.? and admission_tick.? < install_tick.?);
}

test "public DIRECT state replay captures after three real ring traversals restores after full drain and compares all inputs schedule PCM" {
    const bank_bytes = try f.stream.build();
    defer a.free(bank_bytes);
    const unchanged = try f.stream.buildWithSourceGain(-24);
    defer a.free(unchanged);
    try t.expectEqualSlices(u8, bank_bytes, unchanged);
    const original = try f.Files.create(bank_bytes, f.config);
    defer original.finish() catch unreachable;
    const table = try f.resources();
    defer a.destroy(table);
    var pcm: f.Pcm = .empty;
    defer pcm.deinit(a);
    _ = try f.sameOwner(original, bank_bytes, &pcm, table, true);
    try chronology(original.run.owner.replayInputs(), true);
    try t.expect(@sizeOf(f.Resources) <= f.codec.capacity + 256);
    const wire = try f.encoded(original, original.run.owner.replayInputs());
    defer a.free(wire);
    var decoded = try trace.decodeInputEnvelope(a, trace.inputEnvelope(original.run.owner.recordingHeader(), wire), f.stream.record_capacity);
    defer decoded.deinit();
    try t.expectEqualDeep(original.run.owner.replayInputs(), decoded.records);
    for ([_]i64{ 0, 250_000 }) |delay| {
        const replay = try f.Files.create(bank_bytes, f.config);
        defer replay.finish() catch unreachable;
        replay.read_delay_ns = delay;
        const replay_table = try f.resources();
        defer a.destroy(replay_table);
        var custody: f.RestoreCustodyWitness = .{ .owner = replay.run.owner, .request_id = try f.RestoreCustodyWitness.restoreRequest(original.run.owner.replayInputs()) };
        replay.run.owner.owned_streaming.?.test_worker_hook = .{ .context = &custody, .call = f.RestoreCustodyWitness.hook };
        defer replay.run.owner.owned_streaming.?.test_worker_hook = null;
        try f.expectReplay(original, replay, pcm.items, replay_table);
        try custody.verify();
        try t.expectEqualDeep(table.resource, replay_table.resource);
        try t.expectEqualSlices(u8, table.snapshot.slice(), replay_table.snapshot.slice());
    }
    try t.expect(!music.capabilities.full_runtime and !music.capabilities.save_restore);
}

test "public DIRECT initial restore uses an external genuine resource and compares continuation only relative to real install" {
    const bank_bytes = try f.stream.build();
    defer a.free(bank_bytes);
    const source = try f.Files.create(bank_bytes, f.config);
    defer source.finish() catch unreachable;
    const source_table = try f.resources();
    defer a.destroy(source_table);
    var source_pcm: f.Pcm = .empty;
    defer source_pcm.deinit(a);
    try source.run.owner.beginRecordingV1(.stream_direct_state_serial_v1);
    const start = try f.start(source, &source_pcm);
    try f.playPastThreeRings(source, &source_pcm, start.effective_frame, bank_bytes);
    const captured = try f.capture(source, &source_pcm, source_table);
    try f.stopDrain(source, &source_pcm);
    try f.seal(source);
    const original = try f.Files.create(bank_bytes, f.config);
    defer original.finish() catch unreachable;
    const table = try f.resources();
    defer a.destroy(table);
    // Registration copies the externally supplied genuine bytes. It never
    // manufactures an earlier capture call in this new owner's recording.
    const caller_bytes = try a.dupe(u8, source_table.snapshot.slice());
    try table.registerV1(a, source_table.resource.?, caller_bytes);
    @memset(caller_bytes, 0xa5);
    a.free(caller_bytes);
    try t.expectEqualSlices(u8, source_table.snapshot.slice(), table.snapshot.slice());
    var pcm: f.Pcm = .empty;
    defer pcm.deinit(a);
    try original.run.owner.beginRecordingV1(.stream_direct_state_serial_v1);
    const restored = try f.restore(original, &pcm, table);
    try t.expect(restored.phase.effective_frame < captured.frame);
    try f.expectContinuation(source_pcm.items[captured.pcm_first..][0..captured.pcm_count], pcm.items[restored.pcm_first..][0..captured.pcm_count]);
    try f.stopDrain(original, &pcm);
    try f.seal(original);
    try chronology(original.run.owner.replayInputs(), false);
    const replay = try f.Files.create(bank_bytes, f.config);
    defer replay.finish() catch unreachable;
    replay.read_delay_ns = 250_000;
    const replay_table = try f.resources();
    defer a.destroy(replay_table);
    try replay_table.registerV1(a, table.resource.?, table.snapshot.slice());
    try f.expectReplay(original, replay, pcm.items, replay_table);
}
