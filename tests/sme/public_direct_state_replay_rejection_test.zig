//! Adversarial Stage2 tests mutate only copies of real recorded evidence or
//! resources. The positive source of every snapshot/receipt/job is production.
const std = @import("std");
const f = @import("public_direct_state_replay_fixture.zig");
const music = f.music;
const trace = f.trace;
const a = f.a;
const t = std.testing;

fn rejected(result: anytype) !void {
    if (result) |_| return error.AcceptedUnsupportedStateOperation else |_| {}
}
fn rejectedReplay(original: *f.Files, candidate: *f.Files, inputs: []const trace.Input, table: *f.Resources) !void {
    if (f.recompute(original, candidate, inputs, table)) |result| {
        a.free(result.samples);
        return error.AcceptedCorruptStateRecording;
    } else |_| {}
    try t.expect(!candidate.run.owner.recordingHeader().complete);
}
const Mutation = enum {
    old_replay_profile,
    mixed_replay_profile,
    wrong_operation,
    duplicate_serial,
    stale_capture_ticket,
    stale_restore_ticket,
    wrong_returned_ticket,
    missing_capture_ready_poll,
    early_capture_ready,
    early_capture_ack,
    missing_capture_ack,
    duplicate_capture_ack,
    missing_restore_submit,
    missing_restore_admission,
    missing_restore_preparation,
    missing_restore_installed_poll,
    early_restore_installed,
    missing_restore_ack,
};
fn callIndex(inputs: []const trace.Input, kind: trace.schema.StateHostKind) !usize {
    for (inputs, 0..) |input, i| if (input.payload == .state_host_operation and input.payload.state_host_operation == .call and input.payload.state_host_operation.call.kind == kind) return i;
    return error.MissingHostOperation;
}
fn resultIndex(inputs: []const trace.Input, call: usize) !usize {
    for (inputs[call + 1 ..], call + 1..) |input, i| if (input.payload == .state_host_operation) {
        if (input.payload.state_host_operation != .result) return error.UnpairedHostCall;
        return i;
    };
    return error.MissingHostResult;
}
fn pollWithStatus(inputs: []const trace.Input, kind: trace.schema.StateHostKind, status: trace.schema.StateHostStatus) !usize {
    for (inputs, 0..) |input, i| if (input.payload == .state_host_operation and input.payload.state_host_operation == .call and input.payload.state_host_operation.call.kind == kind) {
        const result = try resultIndex(inputs, i);
        if (inputs[result].payload.state_host_operation.result.status == status) return i;
    };
    return error.MissingHostPollResult;
}
fn mutate(inputs: []const trace.Input, mutation: Mutation) ![]trace.Input {
    var list: std.ArrayList(trace.Input) = .empty;
    errdefer list.deinit(a);
    try list.appendSlice(a, inputs);
    var renumber = false;
    switch (mutation) {
        .old_replay_profile => {
            for (list.items) |*input| if (input.payload == .runtime_step) {
                input.payload.runtime_step.profile = .stream_serial_v1;
            };
        },
        .mixed_replay_profile => list.items[list.items.len - 1].payload.runtime_step.profile = .stream_serial_v1,
        .wrong_operation => list.items[try callIndex(inputs, .capture_poll)].payload.state_host_operation.call.kind = .restore_poll,
        .duplicate_serial => {
            const call = try callIndex(inputs, .capture_poll);
            const result = try resultIndex(inputs, call);
            list.items[call].payload.state_host_operation.call.operation_serial = 1;
            list.items[result].payload.state_host_operation.result.operation_serial = 1;
        },
        .stale_capture_ticket => list.items[try callIndex(inputs, .capture_poll)].payload.state_host_operation.call.ticket += 1,
        .stale_restore_ticket => list.items[try callIndex(inputs, .restore_poll)].payload.state_host_operation.call.ticket += 1,
        .wrong_returned_ticket => list.items[try resultIndex(inputs, try callIndex(inputs, .restore_submit))].payload.state_host_operation.result.ticket += 1,
        .early_capture_ready, .early_restore_installed => {
            const kind: trace.schema.StateHostKind = if (mutation == .early_capture_ready) .capture_poll else .restore_poll;
            const terminal: trace.schema.StateHostStatus = if (mutation == .early_capture_ready) .ready else .installed;
            const first = try resultIndex(inputs, try pollWithStatus(inputs, kind, .pending));
            const later = try resultIndex(inputs, try pollWithStatus(inputs, kind, terminal));
            const serial = list.items[first].payload.state_host_operation.result.operation_serial;
            list.items[first].payload = inputs[later].payload;
            list.items[first].payload.state_host_operation.result.operation_serial = serial;
        },
        .early_capture_ack => {
            const call = try pollWithStatus(inputs, .capture_poll, .pending);
            const result = try resultIndex(inputs, call);
            list.items[call].payload.state_host_operation.call.kind = .capture_ack;
            list.items[result].payload.state_host_operation.result.status = .acknowledged;
        },
        .missing_capture_ready_poll, .missing_capture_ack, .missing_restore_submit, .missing_restore_installed_poll, .missing_restore_ack => {
            const call = switch (mutation) {
                .missing_capture_ready_poll => try pollWithStatus(inputs, .capture_poll, .ready),
                .missing_capture_ack => try callIndex(inputs, .capture_ack),
                .missing_restore_submit => try callIndex(inputs, .restore_submit),
                .missing_restore_installed_poll => try pollWithStatus(inputs, .restore_poll, .installed),
                .missing_restore_ack => try callIndex(inputs, .restore_ack),
                else => unreachable,
            };
            const result = try resultIndex(inputs, call);
            // Removing a call does not remove independent tick admissions.
            _ = list.orderedRemove(result);
            _ = list.orderedRemove(call);
            renumber = true;
        },
        .duplicate_capture_ack => {
            const call = try callIndex(inputs, .capture_ack);
            const result = try resultIndex(inputs, call);
            try list.insertSlice(a, result + 1, inputs[call .. result + 1]);
            renumber = true;
        },
        .missing_restore_admission, .missing_restore_preparation => {
            var changed = false;
            for (list.items, 0..) |input, i| {
                if ((mutation == .missing_restore_admission and input.payload == .lifecycle and input.payload.lifecycle.payload == .restore_state) or
                    (mutation == .missing_restore_preparation and input.payload == .generation_preparation and input.payload.generation_preparation.kind == .restore_state))
                {
                    _ = list.orderedRemove(i);
                    changed = true;
                    break;
                }
            }
            try t.expect(changed);
        },
    }
    if (renumber) {
        var serial: u64 = 0;
        var tick: ?u64 = null;
        var order: u64 = 0;
        for (list.items) |*input| {
            if (tick == null or tick.? != input.position.control_tick) {
                tick = input.position.control_tick;
                order = 0;
            }
            input.position.input_order = order;
            order += 1;
            if (input.payload == .state_host_operation) switch (input.payload.state_host_operation) {
                .call => |*call| {
                    serial += 1;
                    call.operation_serial = serial;
                },
                .result => |*result| result.operation_serial = serial,
            };
        }
    }
    return list.toOwnedSlice(a);
}

test "public DIRECT state replay rejects changed operation serials tickets poll outcomes ack and independent admission chronology" {
    const bytes = try f.stream.build();
    defer a.free(bytes);
    const original = try f.Files.create(bytes, f.config);
    defer original.finish() catch unreachable;
    const table = try f.resources();
    defer a.destroy(table);
    var pcm: f.Pcm = .empty;
    defer pcm.deinit(a);
    _ = try f.sameOwner(original, bytes, &pcm, table, false);
    inline for (std.meta.fields(Mutation)) |field| {
        const changed = try mutate(original.run.owner.replayInputs(), @enumFromInt(field.value));
        defer a.free(changed);
        const candidate = try f.Files.create(bytes, f.config);
        defer candidate.finish() catch unreachable;
        const empty = try f.resources();
        defer a.destroy(empty);
        try rejectedReplay(original, candidate, changed, empty);
    }
    const wire = try f.encoded(original, original.run.owner.replayInputs());
    defer a.free(wire);
    const no_table = try f.Files.create(bytes, f.config);
    defer no_table.finish() catch unreachable;
    if (f.public.recompute(no_table.run.owner, a, trace.inputEnvelope(original.run.owner.recordingHeader(), wire), original.run.owner.scheduleRecords())) |result| {
        a.free(result.samples);
        return error.AcceptedStateReplayWithoutResourceTable;
    } else |err| try t.expectEqual(error.ResourceNotPrepared, err);
    // Supplying a captured resource to a recording that itself captures is a
    // second resource provenance. The runner must not substitute it for capture.
    const prefilled = try f.Files.create(bytes, f.config);
    defer prefilled.finish() catch unreachable;
    try rejectedReplay(original, prefilled, original.run.owner.replayInputs(), table);
}

fn captureOnly(files: *f.Files, pcm: *f.Pcm, table: *f.Resources) !void {
    try files.run.owner.beginRecordingV1(.stream_direct_state_serial_v1);
    _ = try f.start(files, pcm);
    _ = try f.capture(files, pcm, table);
    try f.stopDrain(files, pcm);
    try f.seal(files);
}

test "public DIRECT snapshot resources reject missing corrupt wrong bank and wrong profile bytes without manufacturing a capture" {
    const bytes = try f.stream.build();
    defer a.free(bytes);
    const source = try f.Files.create(bytes, f.config);
    defer source.finish() catch unreachable;
    var source_pcm: f.Pcm = .empty;
    defer source_pcm.deinit(a);
    const table = try f.resources();
    defer a.destroy(table);
    try captureOnly(source, &source_pcm, table);
    const original = try f.Files.create(bytes, f.config);
    defer original.finish() catch unreachable;
    var pcm: f.Pcm = .empty;
    defer pcm.deinit(a);
    try original.run.owner.beginRecordingV1(.stream_direct_state_serial_v1);
    _ = try f.restore(original, &pcm, table);
    try f.stopDrain(original, &pcm);
    try f.seal(original);
    const empty = try f.resources();
    defer a.destroy(empty);
    const missing = try f.Files.create(bytes, f.config);
    defer missing.finish() catch unreachable;
    const reads = missing.reads;
    try rejectedReplay(original, missing, original.run.owner.replayInputs(), empty);
    try t.expectEqual(reads, missing.reads);
    try t.expectEqual(@as(u64, 0), missing.run.renderer.renderFrame());
    const corrupt = try f.resources();
    defer a.destroy(corrupt);
    try corrupt.registerV1(a, table.resource.?, table.snapshot.slice());
    corrupt.snapshot.bytes[corrupt.snapshot.length / 2] ^= 1;
    const corrupt_owner = try f.Files.create(bytes, f.config);
    defer corrupt_owner.finish() catch unreachable;
    try rejectedReplay(original, corrupt_owner, original.run.owner.replayInputs(), corrupt);
    try rejected(empty.registerV1(a, table.resource.?, corrupt.snapshot.slice()));
    try t.expect(empty.resource == null);
    try rejected(empty.registerV1(a, table.resource.?, table.snapshot.slice()[0 .. table.snapshot.length - 1]));
    // A distinct authored gain is compiled normally. No loaded metadata, bank
    // bytes, ready flag, snapshot bank identity, or decoder outcome is edited.
    const other_bytes = try f.stream.buildWithSourceGain(-23);
    defer a.free(other_bytes);
    const other = try f.Files.create(other_bytes, f.config);
    defer other.finish() catch unreachable;
    var other_pcm: f.Pcm = .empty;
    defer other_pcm.deinit(a);
    const other_table = try f.resources();
    defer a.destroy(other_table);
    try captureOnly(other, &other_pcm, other_table);
    try t.expect(!std.mem.eql(u8, &source.bank_hash, &other.bank_hash));
    const wrong_bank = try f.Files.create(bytes, f.config);
    defer wrong_bank.finish() catch unreachable;
    try rejectedReplay(original, wrong_bank, original.run.owner.replayInputs(), other_table);
    const live_wrong_bank = try f.Files.create(bytes, f.config);
    defer live_wrong_bank.finish() catch unreachable;
    try live_wrong_bank.run.owner.beginRecordingV1(.stream_direct_state_serial_v1);
    const next_ticket = live_wrong_bank.run.owner.ingress.next_ticket.load(.acquire);
    try rejected(live_wrong_bank.run.owner.recordRestoreStateV1(live_wrong_bank.run.bank.?, other_table));
    try t.expectEqual(next_ticket, live_wrong_bank.run.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(@as(u32, 0), (try live_wrong_bank.run.owner.drainStatusV1()).resident_state_transactions);
    try rejected(table.registerV1(a, other_table.resource.?, other_table.snapshot.slice()));
    // Genuine resident-profile1 bytes remain supported by their existing codec
    // but cannot enter this new explicit semantic-profile2 resource table.
    const resident = try f.stream.authored.runtime.Run.create(.{ .kind = .offline, .control_driver = .integrated });
    defer resident.finish() catch unreachable;
    try resident.load();
    const saved = try a.create(music.MusicResidentSnapshotV1);
    defer a.destroy(saved);
    saved.* = .{};
    const capture_ticket = try resident.owner.captureStateV1(resident.bank.?);
    try resident.pump();
    a.free(try resident.render(256));
    try resident.pump();
    try t.expect((try resident.owner.pollCaptureStateV1(capture_ticket, saved)) == .ready);
    try resident.owner.acknowledgeCaptureV1(capture_ticket);
    const decoded = try a.create(f.codec.Decoded);
    defer a.destroy(decoded);
    try f.codec.decode(saved.slice(), decoded);
    try t.expectEqual(@as(u16, 1), decoded.header.profile_version);
    try t.expectError(error.UnsupportedCapability, empty.registerV1(a, f.codec.resource(decoded, saved.slice()), saved.slice()));
    try t.expect(empty.resource == null);
}
