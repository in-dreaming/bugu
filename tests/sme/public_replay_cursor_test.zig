//! Grammar-only synthetic facts, never replay/runtime/PCM acceptance evidence.
//! Compare the incremental grammar with the unchanged whole-input validator.
const std = @import("std");
const public = @import("music").PublicReplayV1;
const trace = @import("sme-trace");
const s = trace.schema;
const Cursor = public.ChunkCursor;
const t = std.testing;
const bank: s.lifecycle.BankIdentity = .{ .major = 1, .minor = 0, .build_id = 7, .generation = 9, .content_hash = [_]u8{1} ** 32 };
const snapshot: s.lifecycle.SnapshotResource = .{ .schema_version = 1, .byte_size = 64, .bytes_hash = [_]u8{2} ** 32, .bank_build_id = 7, .bank_generation = 9, .capture_render_frame = 0 };

const Script = struct {
    inputs: [80]trace.Input = undefined,
    len: usize = 0,
    profile: s.RuntimeProfile,
    tick: u64 = 0,
    frame: u64 = 0,
    call: u64 = 0,
    order: u64 = 0,
    fn add(self: *Script, payload: s.InputPayload) void {
        self.inputs[self.len] = .{ .position = .{ .control_tick = self.tick, .accepted_control_frame = self.frame, .input_order = self.order }, .payload = payload };
        self.len += 1;
        self.order += 1;
    }
    fn step(self: *Script, kind: s.RuntimeStepKind) void {
        self.add(.{ .runtime_step = stepValue(self.profile, kind, self.call) });
        if (kind == .control_tick) self.tick += 1;
        if (kind == .render) {
            self.frame += 64;
            self.call += 2;
        }
    }
    fn hostCall(self: *Script, kind: s.StateHostKind, serial: u64, ticket: u64) void {
        self.add(.{ .state_host_operation = .{ .call = .{
            .operation_serial = serial,
            .kind = kind,
            .context = 1,
            .bank = bank,
            .bank_index = 0,
            .bank_incarnation = 1,
            .ticket = ticket,
            .snapshot = if (kind == .restore_submit) snapshot else null,
            .render_call_sequence = self.call,
        } } });
    }
    fn hostResult(self: *Script, status: s.StateHostStatus, serial: u64, ticket: u64) void {
        self.add(.{ .state_host_operation = .{ .result = .{
            .operation_serial = serial,
            .ticket = ticket,
            .status = status,
            .failure_code = if (status == .failed) 1 else 0,
            .snapshot = if (status == .ready) snapshot else null,
            .installed = if (status == .installed) .{
                .context = 1,
                .asset_generation = bank.generation,
                .transport_epoch = 1,
                .plan_id = 1,
                .plan_epoch = 1,
                .phase_id = 1,
                .effective_frame = self.frame,
            } else null,
        } } });
    }
    fn admission(self: *Script, gate: u64, order: u32) void {
        self.add(.{ .admission = .{ .batch_id = gate + 1, .content_hash = [_]u8{3} ** 32, .kind = .commands, .gate = gate, .frame = self.frame, .commit_horizon = self.frame + 64, .gate_order = order, .disposition = .admitted } });
    }
    fn lifecycle(self: *Script, operation: u64, payload: s.lifecycle.LifecyclePayload) void {
        self.add(.{ .lifecycle = .{ .operation_id = operation, .context = 1, .producer = 1, .producer_order = operation, .expected_transport_epoch = 1, .payload = payload } });
    }
    fn slice(self: *const Script) []const trace.Input {
        return self.inputs[0..self.len];
    }
};
fn stepValue(profile: s.RuntimeProfile, kind: s.RuntimeStepKind, call: u64) s.RuntimeStep {
    return .{ .profile = profile, .kind = kind, .context = 1, .frame_count = if (kind == .render) 64 else 0, .control_limit = if (kind == .control_tick) 32 else 0, .render_call_sequence = call, .render_gate = 0, .next_command_sequence = 1, .next_request_id = 1 };
}
fn request(payload: s.RequestPayload) s.InputPayload {
    return .{ .request = .{ .request_id = 1, .producer = 1, .producer_order = 1, .context = 1, .payload = payload } };
}
fn worker() s.InputPayload {
    return .{ .worker = .{ .job = 1, .asset = 1, .generation = 9, .transport_epoch = 1, .operation = .decode, .state = .ready, .pcm_start = 0, .pcm_end = 64, .available_frames = 64, .channel_count = 2, .content_hash = [_]u8{4} ** 32, .readiness_version = 1, .failure_code = 0, .group = 0, .layer = 0, .loop_epoch = 0, .target_cursor = 0, .realize_frame = 0, .job_descriptor_hash = [_]u8{5} ** 32 } };
}
fn readiness() s.InputPayload {
    return .{ .readiness_snapshot = .{ .facts = .{ .context = 1, .asset = 1, .generation = 9, .transport_epoch = 1, .control_epoch = 1, .snapshot_version = 1, .profile = 1, .profile_hash = [_]u8{6} ** 32, .resident_chunk_first = 0, .resident_chunk_count = 1, .pcm_start = 0, .pcm_end = 64, .available_frames = 64, .queued_bytes = 0, .queued_frames = 0, .backlog_frames = 0, .backlog_jobs = 0, .throughput_pcm_frames_per_second = null, .measurement_version = 1 }, .expected = .{ .estimated_ready_frame = null, .watermark_frames = 64, .deadline_frame = 0, .ready = true } } };
}
fn preparation() s.InputPayload {
    return .{ .generation_preparation = .{ .operation_id = 22, .context = 1, .job = 1, .control_epoch = 1, .transport_epoch = 1, .kind = .restore_state, .state = .ready, .bank = .{ .identity = bank, .byte_size = 128, .bytes_hash = [_]u8{7} ** 32 }, .migration = null, .snapshot = snapshot, .failure_code = 0 } };
}
fn ordinary(profile: s.RuntimeProfile) Script {
    var f: Script = .{ .profile = profile };
    f.step(.begin);
    f.step(.control_tick);
    f.add(request(.{ .set_state = .{ .state = 1, .priority = 0 } }));
    f.admission(1, 0);
    f.admission(1, 1);
    if (profile != .resident_serial_v1) {
        f.add(worker());
        f.add(readiness());
    }
    f.step(.render);
    f.step(.control_tick);
    f.admission(2, 0);
    f.step(.end);
    return f;
}
fn direct() Script {
    var f: Script = .{ .profile = .stream_direct_state_serial_v1 };
    f.step(.begin);
    f.hostCall(.capture_begin, 1, 0);
    f.lifecycle(11, .{ .capture_state = bank });
    f.hostResult(.submitted, 1, 11);
    f.hostCall(.capture_poll, 2, 11);
    f.admission(1, 0);
    f.hostResult(.pending, 2, 11);
    f.step(.control_tick);
    f.add(worker());
    f.add(readiness());
    f.hostCall(.capture_poll, 3, 11);
    f.hostResult(.ready, 3, 11);
    f.hostCall(.capture_ack, 4, 11);
    f.hostResult(.acknowledged, 4, 11);
    f.hostCall(.restore_submit, 5, 0);
    f.hostResult(.submitted, 5, 22);
    f.step(.control_tick);
    f.lifecycle(22, .{ .restore_state = .{ .snapshot = snapshot, .target_bank = bank, .migration = null, .reanchor_frontier = f.frame } });
    f.add(preparation());
    f.hostCall(.restore_poll, 6, 22);
    f.admission(2, 0);
    f.hostResult(.pending, 6, 22);
    f.step(.render);
    f.step(.control_tick);
    f.hostCall(.restore_poll, 7, 22);
    f.hostResult(.installed, 7, 22);
    f.hostCall(.restore_ack, 8, 22);
    f.hostResult(.acknowledged, 8, 22);
    f.step(.end);
    return f;
}
fn outcome(inputs: []const trace.Input, split: usize) ?anyerror {
    var c = Cursor.begin(@max(2, inputs.len)) catch |err| return err;
    c.feed(inputs[0..split]) catch |err| return err;
    c.feed(&.{}) catch |err| return err;
    c.feed(inputs[split..]) catch |err| return err;
    c.finish() catch |err| return err;
    return null;
}
fn expectParity(inputs: []const trace.Input) !void {
    const accepted = if (public.validate(inputs)) |_| true else |_| false;
    for (0..inputs.len + 1) |split| try t.expectEqual(accepted, outcome(inputs, split) == null);
    // Also exercise repeated feeds rather than just one boundary, with an empty
    // chunk between each pair. Every record can independently begin a chunk.
    for (1..inputs.len + 1) |width| {
        var c = try Cursor.begin(@max(2, inputs.len));
        var rejected = false;
        var offset: usize = 0;
        while (offset < inputs.len) {
            const end = @min(inputs.len, offset + width);
            c.feed(inputs[offset..end]) catch {
                rejected = true;
                break;
            };
            try c.feed(&.{});
            offset = end;
        }
        if (!rejected) c.finish() catch {
            rejected = true;
        };
        try t.expectEqual(accepted, !rejected);
        if (rejected) {
            try t.expect(c.poisoned);
            try t.expectError(error.InvalidState, c.feed(&.{}));
            try t.expectError(error.InvalidState, c.finish());
        }
    }
}
fn expectRejected(inputs: []const trace.Input) !void {
    if (public.validate(inputs)) |_| return error.LegacyAcceptedInvalidFixture else |_| {}
    try expectParity(inputs);
}
fn findCall(f: *const Script, kind: s.StateHostKind, serial: u64) usize {
    for (f.slice(), 0..) |input, i| if (input.payload == .state_host_operation and input.payload.state_host_operation == .call and input.payload.state_host_operation.call.kind == kind and input.payload.state_host_operation.call.operation_serial == serial) return i;
    unreachable;
}
fn findResult(f: *const Script, serial: u64) usize {
    for (f.slice(), 0..) |input, i| if (input.payload == .state_host_operation and input.payload.state_host_operation == .result and input.payload.state_host_operation.result.operation_serial == serial) return i;
    unreachable;
}
fn findTag(f: *const Script, tag: s.InputTag) usize {
    for (f.slice(), 0..) |input, i| if (std.meta.activeTag(input.payload) == tag) return i;
    unreachable;
}

test "public cursor accepts all profiles and empty chunks at every boundary" {
    for ([_]s.RuntimeProfile{ .resident_serial_v1, .stream_serial_v1, .stream_direct_state_serial_v1 }) |profile| {
        const f = ordinary(profile);
        try public.validate(f.slice());
        try expectParity(f.slice());
        var minimal: Script = .{ .profile = profile };
        minimal.step(.begin);
        minimal.step(.end);
        try public.validate(minimal.slice());
        try expectParity(minimal.slice());
    }
}

test "public cursor retains capture restore call facts result and terminal state across splits" {
    const f = direct();
    try public.validate(f.slice());
    try expectParity(f.slice());
    var c = try Cursor.begin(f.len);
    for (f.slice()) |input| try c.feed(&.{input});
    try c.finish();
    try t.expect(c.finished and c.ended and c.captured and c.restored);
    try t.expectEqualDeep(snapshot, c.resource.?);
    try t.expectEqual(@as(u64, 9), c.operation_serial);
}

test "public cursor accepts failed terminal polls and acknowledgements exactly as legacy" {
    var f = direct();
    for ([_]u64{ 3, 7 }) |serial| {
        const value = &f.inputs[findResult(&f, serial)].payload.state_host_operation.result;
        value.status = .failed;
        value.failure_code = 1;
        value.snapshot = null;
        value.installed = null;
    }
    try public.validate(f.slice());
    try expectParity(f.slice());
}

test "public cursor never accepts a truncated prefix or an unclosed host transaction" {
    const f = direct();
    for (0..f.len) |len| try expectRejected(f.inputs[0..len]);
    for ([_]u64{ 1, 2, 3, 5, 6, 7 }) |serial| {
        var changed = f;
        changed.len = findResult(&changed, serial) + 1;
        // Preserve the current position while appending an otherwise valid end.
        const last = changed.inputs[changed.len - 1];
        changed.tick = last.position.control_tick;
        changed.frame = last.position.accepted_control_frame;
        changed.call = if (serial >= 7) 2 else 0;
        changed.order = last.position.input_order + 1;
        changed.step(.end);
        try expectRejected(changed.slice());
    }
}

test "public cursor rejects repeated begin and any data following explicit end" {
    var f = ordinary(.stream_serial_v1);
    f.inputs[1].payload.runtime_step.kind = .begin;
    f.inputs[1].payload.runtime_step.control_limit = 0;
    try expectRejected(f.slice());
    f = ordinary(.stream_serial_v1);
    f.step(.end);
    try expectRejected(f.slice());
    var c = try Cursor.begin(f.len);
    try c.feed(f.inputs[0 .. f.len - 1]);
    try t.expectError(error.InvalidOrder, c.feed(f.inputs[f.len - 1 .. f.len]));
    try t.expectError(error.InvalidState, c.finish());
}

test "public cursor rejects changed identity versions and unsupported record tags" {
    for (0..7) |mutation| {
        var f = ordinary(.stream_serial_v1);
        switch (mutation) {
            0 => f.inputs[f.len - 1].payload.runtime_step.context = 2,
            1 => f.inputs[f.len - 1].payload.runtime_step.profile = .resident_serial_v1,
            2 => f.inputs[0].payload.runtime_step.version = 2,
            3 => f.inputs[0].payload.runtime_step.profile = @enumFromInt(4),
            4 => f.inputs[1].payload.runtime_step.kind = @enumFromInt(5),
            5 => f.inputs[2].payload = .{ .acoustic = .{ .context = 1, .parameter = 1, .value_q16 = 0, .source_version = 1 } },
            6 => f.inputs[2].payload = .{ .budget = .{ .kind = .command, .capacity = 2, .available = 2, .reservation_id = 1, .required = 1, .admitted = true } },
            else => unreachable,
        }
        try expectRejected(f.slice());
    }
}

test "public cursor preserves global positions and runtime tick frame call chronology" {
    for (0..6) |mutation| {
        var f = ordinary(.stream_serial_v1);
        switch (mutation) {
            0 => f.inputs[2].position = f.inputs[1].position,
            1 => f.inputs[2].position.control_tick = 0,
            2 => f.inputs[2].position.accepted_control_frame = 1,
            3 => f.inputs[f.len - 1].position.accepted_control_frame = 63,
            4 => f.inputs[f.len - 1].payload.runtime_step.render_call_sequence = 4,
            5 => f.inputs[f.len - 1].position.control_tick += 1,
            else => unreachable,
        }
        try expectRejected(f.slice());
    }
}

test "public cursor preserves admission ordering beyond chunks and host call boundaries" {
    for (0..6) |mutation| {
        var f = ordinary(.stream_serial_v1);
        const first = findTag(&f, .admission);
        const a = &f.inputs[first + 1].payload.admission;
        switch (mutation) {
            0 => a.gate = 0,
            1 => a.frame = 1,
            2 => a.gate_order = 0,
            3 => a.commit_horizon += 1,
            4 => a.batch_id = 0,
            5 => a.content_hash = [_]u8{0} ** 32,
            else => unreachable,
        }
        try expectRejected(f.slice());
    }
    var f = direct();
    var found = false;
    for (f.inputs[0..f.len]) |*input| if (input.payload == .admission) {
        if (found) input.payload.admission.gate = 0;
        found = true;
    };
    try expectRejected(f.slice());
    f = ordinary(.stream_serial_v1);
    // A later gate also cannot regress its frame, even across a render.
    f.inputs[f.len - 2].payload.admission.frame = 0;
    f.inputs[findTag(&f, .admission)].payload.admission.frame = 1;
    f.inputs[findTag(&f, .admission) + 1].payload.admission.frame = 1;
    try expectRejected(f.slice());
}

test "public cursor rejects unmatched nested serial ticket and host result mutations" {
    for (0..10) |mutation| {
        var f = direct();
        const call = findCall(&f, .capture_poll, 2);
        const result = findResult(&f, 2);
        switch (mutation) {
            0 => f.inputs[call].payload.state_host_operation.call.operation_serial = 1,
            1 => f.inputs[call].payload.state_host_operation.call.ticket = 12,
            2 => f.inputs[call].payload.state_host_operation.call.context = 2,
            3 => f.inputs[call].payload.state_host_operation.call.render_call_sequence = 2,
            4 => f.inputs[result].payload.state_host_operation.result.operation_serial = 1,
            5 => f.inputs[result].payload.state_host_operation.result.ticket = 12,
            6 => f.inputs[result].payload.state_host_operation.result.status = .submitted,
            7 => f.inputs[findResult(&f, 1)].payload.state_host_operation.result.status = .pending,
            8 => f.inputs[findResult(&f, 1)].payload = f.inputs[call].payload,
            9 => f.inputs[call].payload = f.inputs[result].payload,
            else => unreachable,
        }
        try expectRejected(f.slice());
    }
}

test "public cursor requires terminal poll before ack and forbids pending after terminal" {
    var f = direct();
    f.inputs[findCall(&f, .capture_poll, 2)].payload.state_host_operation.call.kind = .capture_ack;
    try expectRejected(f.slice());
    f = direct();
    const early = &f.inputs[findResult(&f, 2)].payload.state_host_operation.result;
    early.status = .ready;
    early.snapshot = snapshot;
    const late = &f.inputs[findResult(&f, 3)].payload.state_host_operation.result;
    late.status = .pending;
    late.snapshot = null;
    try expectRejected(f.slice());
    f = direct();
    f.inputs[findResult(&f, 4)].payload.state_host_operation.result.status = .pending;
    try expectRejected(f.slice());
    f = direct();
    f.inputs[findCall(&f, .restore_ack, 8)].payload.state_host_operation.call.kind = .capture_ack;
    try expectRejected(f.slice());
}

test "public cursor binds snapshot identity installed receipt and one-shot transactions" {
    for (0..6) |mutation| {
        var f = direct();
        switch (mutation) {
            0 => f.inputs[findCall(&f, .restore_submit, 5)].payload.state_host_operation.call.snapshot.?.bytes_hash[0] ^= 1,
            1 => f.inputs[findResult(&f, 7)].payload.state_host_operation.result.installed.?.context = 2,
            2 => f.inputs[findResult(&f, 7)].payload.state_host_operation.result.installed.?.asset_generation = 10,
            3 => {
                const op = &f.inputs[findCall(&f, .restore_submit, 5)].payload.state_host_operation.call;
                op.kind = .capture_begin;
                op.snapshot = null;
            },
            4 => f.inputs[findCall(&f, .capture_ack, 4)].payload.state_host_operation.call.ticket = 99,
            5 => f.inputs[findResult(&f, 8)].payload.state_host_operation.result.ticket = 99,
            else => unreachable,
        }
        try expectRejected(f.slice());
    }
    var f = direct();
    f.len -= 1;
    f.hostCall(.restore_submit, 9, 0);
    f.hostResult(.submitted, 9, 33);
    f.step(.end);
    try expectRejected(f.slice());
}

test "public cursor preserves request profile producer context and scope restrictions" {
    for (0..7) |mutation| {
        var f = ordinary(.stream_serial_v1);
        const value = &f.inputs[2].payload.request;
        switch (mutation) {
            0 => value.context = 2,
            1 => value.producer = 2,
            2 => value.producer_order = 2,
            3 => value.payload = .pause,
            4 => value.payload = .@"resume",
            5 => value.payload = .{ .set_parameter = .{ .parameter = 1, .value_q16 = 0 } },
            6 => value.request_id = 0,
            else => unreachable,
        }
        try expectRejected(f.slice());
    }
    for ([_]s.RequestPayload{ .pause, .@"resume", .stop_emergency }) |payload| {
        var f = ordinary(.resident_serial_v1);
        f.inputs[2].payload = request(payload);
        try public.validate(f.slice());
        try expectParity(f.slice());
    }
    var f = direct();
    f.inputs[findTag(&f, .worker)].payload = request(.stop_emergency);
    try expectRejected(f.slice());
}

test "public cursor preserves worker readiness and admission profile scope" {
    for ([_]s.InputPayload{ worker(), readiness() }) |payload| {
        var f = ordinary(.resident_serial_v1);
        f.inputs[2].payload = payload;
        try expectRejected(f.slice());
        f = direct();
        f.inputs[findTag(&f, .admission)].payload = payload;
        try expectRejected(f.slice());
    }
    var f = ordinary(.resident_serial_v1);
    f.inputs[findTag(&f, .admission)].payload.admission.kind = .stream_visibility;
    try expectRejected(f.slice());
    f = ordinary(.stream_serial_v1);
    f.inputs[findTag(&f, .admission)].payload.admission.kind = .stream_visibility;
    try public.validate(f.slice());
    try expectParity(f.slice());
    f.inputs[findTag(&f, .worker)].payload.worker.available_frames = 65;
    try expectRejected(f.slice());
    f = ordinary(.stream_serial_v1);
    f.inputs[findTag(&f, .readiness_snapshot)].payload.readiness_snapshot.facts.measurement_version = 0;
    try expectRejected(f.slice());
}

test "public cursor preserves lifecycle and preparation scope identities resources and readiness" {
    for (0..8) |mutation| {
        var f = direct();
        const prep = findTag(&f, .generation_preparation);
        const restore = prep - 1;
        switch (mutation) {
            0 => f.inputs[restore].payload.lifecycle.operation_id = 23,
            1 => f.inputs[restore].payload.lifecycle.context = 2,
            2 => f.inputs[restore].payload.lifecycle.payload.restore_state.snapshot.bytes_hash[0] ^= 1,
            3 => f.inputs[restore].payload.lifecycle.payload.restore_state.reanchor_frontier = 1,
            4 => f.inputs[prep].payload.generation_preparation.operation_id = 23,
            5 => f.inputs[prep].payload.generation_preparation.state = .not_ready,
            6 => f.inputs[prep].payload.generation_preparation.snapshot.?.bytes_hash[0] ^= 1,
            7 => f.inputs[findTag(&f, .lifecycle)].payload.lifecycle.payload = .shutdown,
            else => unreachable,
        }
        try expectRejected(f.slice());
    }
}

test "public cursor enforces explicit work budget and permanently poisons partial feeds" {
    try t.expectError(error.InvalidCapacity, Cursor.begin(0));
    try t.expectError(error.InvalidCapacity, Cursor.begin(1));
    const f = ordinary(.stream_serial_v1);
    var c = try Cursor.begin(f.len - 1);
    try t.expectError(error.WorkLimitExceeded, c.feed(f.slice()));
    try t.expectEqual(@as(u64, f.len - 1), c.records);
    try t.expect(c.poisoned);
    try t.expectError(error.InvalidState, c.feed(f.inputs[f.len - 1 .. f.len]));
    try t.expectError(error.InvalidState, c.finish());
    c = try Cursor.begin(f.len);
    try c.feed(f.slice());
    try c.finish();
    try t.expectError(error.InvalidState, c.feed(&.{}));
    try t.expect(c.poisoned);
    c = try Cursor.begin(2);
    try t.expectError(error.IncompleteTrace, c.finish());
    try t.expectError(error.InvalidState, c.feed(&.{f.inputs[0]}));
    c = try Cursor.begin(f.len);
    var invalid = f;
    invalid.inputs[3].payload.admission.batch_id = 0;
    try t.expectError(error.MissingAdmission, c.feed(invalid.slice()));
    try t.expectEqual(@as(u64, 3), c.records);
    try t.expectError(error.InvalidState, c.feed(f.inputs[3..f.len]));
}

test "public cursor checks tick frame render-call and operation-serial arithmetic overflow" {
    // White-box boundary seeds avoid 2^64 records. Normal clients must not edit
    // state; these exercise the same checked additions used by legacy grammar.
    const max = std.math.maxInt(u64);
    for (0..4) |counter| {
        var c = try Cursor.begin(max);
        var f: Script = .{ .profile = .stream_direct_state_serial_v1 };
        f.step(.begin);
        try c.feed(f.slice());
        var input: trace.Input = .{ .position = .{ .control_tick = 0, .accepted_control_frame = 0, .input_order = 1 }, .payload = .{ .runtime_step = stepValue(f.profile, .render, 0) } };
        switch (counter) {
            0 => {
                c.tick = max;
                input.position.control_tick = max;
                input.payload.runtime_step = stepValue(f.profile, .control_tick, 0);
            },
            1 => {
                c.frame = max;
                input.position.accepted_control_frame = max;
            },
            2 => {
                c.call = max - 1;
                input.payload.runtime_step.render_call_sequence = max - 1;
            },
            3 => {
                c.operation_serial = max;
                f.hostCall(.capture_begin, max, 0);
                try c.feed(f.inputs[1..2]);
                f.hostResult(.submitted, max, 11);
                input = f.inputs[2];
            },
            else => unreachable,
        }
        try t.expectError(error.Overflow, c.feed(&.{input}));
        try t.expect(c.poisoned);
        try t.expectError(error.InvalidState, c.finish());
    }
}

test "public cursor validates over 4096 chronological records with legacy parity" {
    const count = 5003;
    const inputs = try t.allocator.alloc(trace.Input, count);
    defer t.allocator.free(inputs);
    inputs[0] = .{ .position = .{ .control_tick = 0, .accepted_control_frame = 0, .input_order = 0 }, .payload = .{ .runtime_step = stepValue(.stream_serial_v1, .begin, 0) } };
    for (inputs[1 .. count - 1], 0..) |*input, i| input.* = .{ .position = .{ .control_tick = i, .accepted_control_frame = 0, .input_order = i + 1 }, .payload = .{ .runtime_step = stepValue(.stream_serial_v1, .control_tick, 0) } };
    inputs[count - 1] = .{ .position = .{ .control_tick = count - 2, .accepted_control_frame = 0, .input_order = count - 1 }, .payload = .{ .runtime_step = stepValue(.stream_serial_v1, .end, 0) } };
    try public.validate(inputs);
    for ([_]usize{ 1, 17, 127, 4095, 4096, 4097, count }) |width| {
        var c = try Cursor.begin(count);
        var offset: usize = 0;
        while (offset < count) {
            const end = @min(count, offset + width);
            try c.feed(inputs[offset..end]);
            offset = end;
        }
        try c.finish();
        try t.expectEqual(@as(u64, count), c.records);
    }
    inputs[4096].position = inputs[4095].position;
    try t.expectError(error.InvalidOrder, public.validate(inputs));
    var c = try Cursor.begin(count);
    try c.feed(inputs[0..4096]);
    try t.expectError(error.InvalidOrder, c.feed(inputs[4096..]));
}

test "public cursor long path has caller bound rather than legacy million-event ceiling" {
    // One reused record: storage remains constant even beyond the old envelope
    // maximum. No whole-trace allocation and no claim about new wire encoding.
    const count: u64 = @as(u64, s.max_events) + 3;
    var c = try Cursor.begin(count);
    var input: trace.Input = .{ .position = .{ .control_tick = 0, .accepted_control_frame = 0, .input_order = 0 }, .payload = .{ .runtime_step = stepValue(.stream_serial_v1, .begin, 0) } };
    try c.feed(&.{input});
    input.payload.runtime_step.kind = .control_tick;
    input.payload.runtime_step.control_limit = 32;
    var i: u64 = 0;
    while (i < count - 2) : (i += 1) {
        input.position.control_tick = i;
        input.position.input_order = i + 1;
        try c.feed(&.{input});
    }
    input.position.control_tick = i;
    input.position.input_order = i + 1;
    input.payload.runtime_step.kind = .end;
    input.payload.runtime_step.control_limit = 0;
    try c.feed(&.{input});
    try c.finish();
    try t.expectEqual(count, c.records);
    try t.expect(@sizeOf(Cursor) < 4096);
}

test "public cursor rejects missing begin unpaired result and tick inside open call" {
    var f = direct();
    try expectRejected(f.inputs[1..f.len]);
    var changed = f;
    const index = findCall(&changed, .capture_begin, 1);
    changed.inputs[index].payload = changed.inputs[findResult(&changed, 1)].payload;
    try expectRejected(changed.slice());
    changed = f;
    changed.inputs[findResult(&changed, 1)].payload = .{ .runtime_step = stepValue(changed.profile, .control_tick, 0) };
    try expectRejected(changed.slice());
    // Old grammar supports host operations only in profile 3, even when every
    // runtime step consistently names a different valid profile.
    for ([_]s.RuntimeProfile{ .resident_serial_v1, .stream_serial_v1 }) |profile| {
        changed = f;
        for (changed.inputs[0..changed.len]) |*input| if (input.payload == .runtime_step) {
            input.payload.runtime_step.profile = profile;
        };
        try expectRejected(changed.slice());
    }
    f.inputs[findTag(&f, .lifecycle)].position.accepted_control_frame = 1;
    try expectRejected(f.slice());
}

test "public cursor preserves legacy repeated terminal polling acceptance and resource checks" {
    var f: Script = .{ .profile = .stream_direct_state_serial_v1 };
    f.step(.begin);
    f.hostCall(.capture_begin, 1, 0);
    f.hostResult(.submitted, 1, 11);
    f.hostCall(.capture_poll, 2, 11);
    f.hostResult(.ready, 2, 11);
    f.hostCall(.capture_poll, 3, 11);
    f.hostResult(.ready, 3, 11);
    f.hostCall(.capture_ack, 4, 11);
    f.hostResult(.acknowledged, 4, 11);
    f.step(.end);
    try public.validate(f.slice());
    try expectParity(f.slice());
    f.inputs[findResult(&f, 3)].payload.state_host_operation.result.snapshot.?.bytes_hash[0] ^= 1;
    try expectRejected(f.slice());
}

test "public cursor keeps loss rejection and intrinsic record validation at chunk boundaries" {
    var f = ordinary(.stream_serial_v1);
    f.inputs[2].payload = .{ .acoustic_observation = .{
        .context = 1,
        .asset_generation = 9,
        .transport_epoch = 1,
        .device_epoch = 1,
        .profile = 1,
        .parameter = 1,
        .input = .openness,
        .gpu = .{ .status = .overflow, .available_frame = 0, .lost_count = 1 },
        .cpu = .{ .status = .unavailable, .available_frame = 0 },
    } };
    try t.expectError(error.IncompleteTrace, public.validate(f.slice()));
    var c = try Cursor.begin(f.len);
    try c.feed(f.inputs[0..2]);
    try t.expectError(error.IncompleteTrace, c.feed(f.inputs[2..]));
    try expectRejected(f.slice());
    // Valid non-loss observations remain unsupported in these runtime profiles.
    f.inputs[2].payload.acoustic_observation.gpu = .{ .status = .unavailable, .available_frame = 0 };
    try expectRejected(f.slice());
    f.inputs[2].payload.acoustic_observation.cpu.available_frame = 1;
    try expectRejected(f.slice());
}

test "public cursor retains legacy admission scope and closes it after a host result" {
    var f: Script = .{ .profile = .stream_direct_state_serial_v1 };
    f.step(.begin);
    f.step(.control_tick);
    f.hostCall(.capture_begin, 1, 0);
    // Legacy accepts a tick's admission during capture_begin as well as the
    // special host-poll admission scope. Do not accidentally strengthen it.
    f.admission(1, 0);
    f.hostResult(.submitted, 1, 11);
    f.hostCall(.capture_poll, 2, 11);
    f.hostResult(.failed, 2, 11);
    f.hostCall(.capture_ack, 3, 11);
    f.hostResult(.acknowledged, 3, 11);
    f.step(.end);
    try public.validate(f.slice());
    try expectParity(f.slice());
    f.len -= 1;
    f.admission(2, 0);
    f.step(.end);
    try expectRejected(f.slice());
}

const context_bank: s.context_host.BankRef = .{ .context = 1, .index = 0, .incarnation = 1, .asset_generation = 9 };
fn contextCall(script: *Script, serial: u64, args: s.context_host.Args) void {
    script.add(.{ .context_host_operation = .{ .call = .{ .operation_serial = serial, .context = 1, .render_call_sequence = script.call, .args = args } } });
}
fn contextResult(script: *Script, serial: u64, result: s.context_host.Outcome) void {
    script.add(.{ .context_host_operation = .{ .result = .{ .operation_serial = serial, .outcome = result } } });
}
fn contextTicket(id: u64) s.context_host.Ticket {
    return .{ .context = 1, .request_id = id, .bank = context_bank };
}
fn contextScript() Script {
    var script: Script = .{ .profile = .stream_context_serial_v1 };
    script.step(.begin);
    // Invalid scalar arguments are representable; only the real API decides
    // whether this error is correct. A source grammar test is not runtime proof.
    contextCall(&script, 1, .{ .submit = .{ .bank = context_bank, .payload = .{ .context_scalar = .{ .key = 0, .scalar_bits = 0x7fc00001 } } } });
    contextResult(&script, 1, .{ .failed = .invalid_state });
    contextCall(&script, 2, .{ .start = .{ .bank = context_bank, .state = 1 } });
    contextResult(&script, 2, .{ .submitted = contextTicket(1) });
    script.step(.control_tick);
    script.add(request(.{ .set_state = .{ .state = 1, .priority = 0 } }));
    script.add(worker());
    script.step(.render);
    contextCall(&script, 3, .poll_receipt);
    contextResult(&script, 3, .{ .receipt = .{ .ticket = contextTicket(1), .event = .{ .accepted = .{ .control_tick = 1, .render_frame = 0 } } } });
    contextCall(&script, 4, .poll_receipt);
    // A Busy terminal has no fabricated Control input_order.
    contextResult(&script, 4, .{ .receipt = .{ .ticket = contextTicket(1), .event = .{ .rejected = .request_in_progress } } });
    contextCall(&script, 5, .poll_receipt);
    contextResult(&script, 5, .{ .receipt = null });
    contextCall(&script, 6, .poll_phase_receipt);
    contextResult(&script, 6, .{ .phase_receipt = null });
    script.step(.end);
    return script;
}
fn contextOutcome(inputs: []const trace.Input, split: usize) ?anyerror {
    var cursor = Cursor.beginForProfile(@max(2, inputs.len), .stream_context_serial_v1) catch |err| return err;
    cursor.feed(inputs[0..split]) catch |err| return err;
    cursor.feed(inputs[split..]) catch |err| return err;
    cursor.finish() catch |err| return err;
    return null;
}

test "context cursor requires explicit profile and preserves host pairs across every split" {
    const script = contextScript();
    for (0..script.len + 1) |split| try t.expectEqual(@as(?anyerror, null), contextOutcome(script.slice(), split));
    try t.expectError(error.UnknownVersion, public.validate(script.slice()));
    var old = try Cursor.begin(script.len);
    try t.expectError(error.UnsupportedOperation, old.feed(script.slice()));
    try t.expect(public.isChunkStream(.stream_context_serial_v1));
    try t.expect(!public.isStream(.stream_context_serial_v1));
    try t.expect(!public.isStateProfile(.stream_context_serial_v1));
}

test "context cursor rejects missing duplicate reordered and clock-shifted host evidence" {
    const original = contextScript();
    for (0..9) |mutation| {
        var script = original;
        switch (mutation) {
            0 => script.inputs[2].payload.context_host_operation.result.operation_serial = 2,
            1 => script.inputs[3].payload.context_host_operation.call.operation_serial = 1,
            2 => script.inputs[3].payload.context_host_operation.call.context = 2,
            3 => script.inputs[3].payload.context_host_operation.call.render_call_sequence = 2,
            4 => script.inputs[3].position.control_tick = 1,
            5 => script.inputs[4].position.accepted_control_frame = 1,
            6 => script.inputs[2].payload = .{ .runtime_step = stepValue(.stream_context_serial_v1, .control_tick, 0) },
            7 => script.inputs[4].payload.context_host_operation.result.outcome.submitted.request_id = 2,
            8 => script.inputs[2].payload = request(.{ .set_state = .{ .state = 1, .priority = 0 } }),
            else => unreachable,
        }
        try t.expect(contextOutcome(script.slice(), script.len) != null);
    }
    var truncated = original;
    truncated.len = 2;
    try t.expect(contextOutcome(truncated.slice(), 1) != null);
    var overflow = original;
    overflow.inputs[2].payload.context_host_operation.result.outcome = .{ .failed = .command_queue_full };
    try t.expectEqual(@as(?anyerror, error.IncompleteTrace), contextOutcome(overflow.slice(), overflow.len));
}

test "context cursor admits all typed tick facts only after recorded tickets and only on profile 7" {
    const host_values = [_]s.context_host.RequestPayload{
        .{ .context_boolean = .{ .key = 1, .value = true } },
        .{ .context_integer = .{ .key = 2, .value = std.math.minInt(i64) } },
        .{ .context_scalar = .{ .key = 3, .scalar_bits = 0x80000000 } },
        .{ .context_id = .{ .key = 4, .value = std.math.maxInt(u64) } },
    };
    const facts = [_]s.RequestPayload{
        .{ .context_boolean = .{ .key = 1, .value = true } },
        .{ .context_integer = .{ .key = 2, .value = std.math.minInt(i64) } },
        .{ .context_scalar = .{ .key = 3, .value_q16 = 0 } },
        .{ .context_id = .{ .key = 4, .value = std.math.maxInt(u64) } },
    };
    for (host_values, facts) |host_value, fact| {
        var script: Script = .{ .profile = .stream_context_serial_v1 };
        script.step(.begin);
        contextCall(&script, 1, .{ .submit = .{ .bank = context_bank, .payload = host_value } });
        contextResult(&script, 1, .{ .submitted = contextTicket(1) });
        script.step(.control_tick);
        script.add(request(fact));
        script.step(.end);
        try t.expectEqual(@as(?anyerror, null), contextOutcome(script.slice(), 2));
        script.inputs[2].payload.context_host_operation.result.outcome = .{ .failed = .invalid_state };
        try t.expect(contextOutcome(script.slice(), 2) != null);
        for ([_]s.RuntimeProfile{ .resident_serial_v1, .stream_serial_v1, .stream_direct_state_serial_v1, .stream_fill_state_serial_v1 }) |profile| {
            var legacy: Script = .{ .profile = profile };
            legacy.step(.begin);
            legacy.step(.control_tick);
            legacy.add(request(fact));
            legacy.step(.end);
            var cursor = try Cursor.beginForProfile(legacy.len, profile);
            try t.expectError(error.UnsupportedOperation, cursor.feed(legacy.slice()));
        }
    }
}
