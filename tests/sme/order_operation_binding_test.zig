const std = @import("std");
const music = @import("music");
const binding = music.CausalRecordingV1.OperationBinding;
const format = music.CausalRecordingFormatV1;
const order = @import("sme-capture-order");

const Pair = struct {
    begin: order.Record,
    point: order.Record,
    end: order.Record,
    begin_receipt: order.EndpointReceipt,
    end_receipt: order.EndpointReceipt,

    fn init(role: order.Role, result_code: u32) !Pair {
        var storage: order.Storage(4) = .{};
        try storage.initInPlace(role);
        const begin_receipt = storage.collector.beginReceipt(1).?;
        storage.collector.point(.ring_consumed, .before, 7, 9, null);
        const end_receipt = storage.collector.endReceipt(result_code).?;
        return .{
            .begin = storage.collector.pop().?,
            .point = storage.collector.pop().?,
            .end = storage.collector.pop().?,
            .begin_receipt = begin_receipt,
            .end_receipt = end_receipt,
        };
    }
    fn observe(self: Pair, verifier: anytype) !void {
        try verifier.observe(self.begin);
        try verifier.observe(self.point);
        try verifier.observe(self.end);
    }
    fn beginFact(self: Pair, args: format.OperationArgs) binding.BoundFact {
        return .{ .operation = .{ .receipt = self.begin_receipt, .value = .{ .begin = .{
            .key = .{ .role = switch (self.begin.role) {
                .control => .control,
                .render => .render,
                .worker => .worker,
            }, .ordinal = 1 },
            .args = args,
        } } } };
    }
    fn endFact(self: Pair, result: format.OperationResult) binding.BoundFact {
        return .{ .operation = .{ .receipt = self.end_receipt, .value = .{ .end = .{
            .key = .{ .role = switch (self.end.role) {
                .control => .control,
                .render => .render,
                .worker => .worker,
            }, .ordinal = 1 },
            .result = result,
        } } } };
    }
    fn pcmFact(self: Pair, samples: []const f32) !binding.BoundFact {
        var accumulator = format.PcmAccumulator.init();
        return .{ .pcm = .{
            .begin_receipt = self.begin_receipt,
            .end_receipt = self.end_receipt,
            .value = try accumulator.append(.{ .role = .render, .ordinal = 1 }, @intCast(samples.len / 2), 2, samples),
            .samples = samples,
        } };
    }
};
const rendered: format.OperationResult = .{ .rendered = .{
    .frame_begin = 2,
    .frame_end = 4,
    .call_sequence_begin = 6,
    .call_sequence_end = 8,
    .completed = true,
} };
const render_args: format.OperationArgs = .{ .render = .{ .frames = 2, .channels = 2 } };
fn bindRender(verifier: anytype, pair: Pair) !void {
    try pair.observe(verifier);
    try verifier.bind(pair.beginFact(render_args));
    try verifier.bind(pair.endFact(rendered));
}

fn expectPoison(comptime expected: anyerror, verifier: anytype, pair: Pair) !void {
    try std.testing.expect(verifier.incomplete());
    try std.testing.expectEqual(expected, verifier.failureValue().?);
    try std.testing.expectError(expected, verifier.observe(pair.begin));
    try std.testing.expectError(expected, verifier.bind(pair.beginFact(.poll_receipt)));
    try std.testing.expectError(expected, verifier.finish());
}

test "operation binding valid Control and Worker stable failures are exact" {
    const control = try Pair.init(.control, binding.stableResultCode(.{ .tick_failed = .{ .failure = .invalid_state, .control_tick = 3, .frontier_tick_serial = 4 } }));
    const worker = try Pair.init(.worker, binding.stableResultCode(.{ .failed = .source_io }));
    var verifier: binding.Verifier(2) = .{};
    try control.observe(&verifier);
    try worker.observe(&verifier);
    try verifier.bind(worker.beginFact(.worker_one));
    try verifier.bind(control.beginFact(.{ .tick = 1 }));
    try verifier.bind(control.endFact(.{ .tick_failed = .{ .failure = .invalid_state, .control_tick = 3, .frontier_tick_serial = 4 } }));
    try verifier.bind(worker.endFact(.{ .failed = .source_io }));
    try verifier.finish();
    try std.testing.expect(!verifier.incomplete());
    try std.testing.expectEqual(@as(u16, 1), binding.result_code_version);
    try std.testing.expectEqual(@as(u32, 1), binding.stableResultCode(.{ .failed = .invalid_bank }));
    try std.testing.expectEqual(@as(u32, 19), binding.stableResultCode(.{ .failed = .stream_underrun }));
}

test "operation binding Render exact canonical signed zero infinities and NaN samples" {
    const samples = [_]f32{ @bitCast(@as(u32, 0x80000000)), @bitCast(@as(u32, 0x7f800000)), @bitCast(@as(u32, 0x7fc01234)), @bitCast(@as(u32, 0xffc05678)) };
    const pair = try Pair.init(.render, 0);
    var verifier: binding.Verifier(2) = .{};
    try bindRender(&verifier, pair);
    try verifier.bind(try pair.pcmFact(&samples));
    try verifier.finish();
    try verifier.finish();
    try std.testing.expect(!verifier.incomplete());
}

test "operation binding missing observed endpoint is permanent and observe-first" {
    const pair = try Pair.init(.control, 0);
    var verifier: binding.Verifier(2) = .{};
    try std.testing.expectError(error.MissingEndpoint, verifier.bind(pair.beginFact(.poll_receipt)));
    try expectPoison(error.MissingEndpoint, &verifier, pair);
}

test "operation binding duplicate missing extra reordered or inverse endpoints reject" {
    const pair = try Pair.init(.control, 0);
    {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        try std.testing.expectError(error.EndpointMismatch, verifier.bind(pair.endFact(.{ .receipt = null })));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        try verifier.bind(pair.beginFact(.poll_receipt));
        try std.testing.expectError(error.EndpointMismatch, verifier.bind(pair.beginFact(.poll_receipt)));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        try verifier.bind(pair.beginFact(.poll_receipt));
        try verifier.bind(pair.endFact(.{ .receipt = null }));
        try std.testing.expectError(error.MissingEndpoint, verifier.bind(pair.endFact(.{ .receipt = null })));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        try std.testing.expectError(error.UnboundEndpoint, verifier.finish());
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try verifier.observe(pair.begin);
        try verifier.bind(pair.beginFact(.poll_receipt));
        try std.testing.expectError(error.UnsealedOrder, verifier.finish());
    }
}

test "operation binding tampered receipt fields and payload keys reject" {
    const pair = try Pair.init(.control, 0);
    inline for (.{ "sequence", "operation", "point_ordinal", "result_code" }) |field| {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        var fact = pair.beginFact(.poll_receipt);
        @field(fact.operation.receipt, field) += 1;
        try std.testing.expectError(error.EndpointMismatch, verifier.bind(fact));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        var fact = pair.beginFact(.poll_receipt);
        fact.operation.receipt.role = .worker;
        try std.testing.expectError(error.MissingEndpoint, verifier.bind(fact));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        var fact = pair.beginFact(.poll_receipt);
        fact.operation.receipt.kind = .end;
        try std.testing.expectError(error.EndpointMismatch, verifier.bind(fact));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        var fact = pair.beginFact(.poll_receipt);
        fact.operation.receipt.kind = .point;
        try std.testing.expectError(error.InvalidEndpoint, verifier.bind(fact));
    }
    inline for (.{ false, true }) |change_role| {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        var fact = pair.beginFact(.poll_receipt);
        if (change_role) fact.operation.value.begin.key.role = .worker else fact.operation.value.begin.key.ordinal = 2;
        try std.testing.expectError(error.InvalidOperation, verifier.bind(fact));
    }
}

test "operation binding actual roles sequence operation ordinal count and valueless points checked" {
    const pair = try Pair.init(.control, 0);
    inline for (.{ "sequence", "operation", "point_ordinal" }) |field| {
        var verifier: binding.Verifier(2) = .{};
        try verifier.observe(pair.begin);
        var point = pair.point;
        @field(point, field) += 1;
        try std.testing.expectError(error.InvalidOrder, verifier.observe(point));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try verifier.observe(pair.begin);
        try std.testing.expectError(error.InvalidOrder, verifier.observe(pair.end));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try verifier.observe(pair.begin);
        var point = pair.point;
        point.role = .worker;
        try std.testing.expectError(error.InvalidOrder, verifier.observe(point));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try verifier.observe(pair.begin);
        try verifier.observe(pair.point);
        var end = pair.end;
        end.point_count -= 1;
        try std.testing.expectError(error.InvalidEndpoint, verifier.observe(end));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try verifier.observe(pair.begin);
        var point = pair.point;
        point.point_ordinal = binding.max_points_per_operation + 1;
        try std.testing.expectError(error.WorkBudget, verifier.observe(point));
    }
}

test "operation binding wrong role args copied payload kind and stable result fail closed" {
    const pair = try Pair.init(.control, binding.stableResultCode(.{ .failed = .invalid_order }));
    {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        try std.testing.expectError(error.InvalidOperation, verifier.bind(pair.beginFact(.worker_one)));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        var fact = pair.beginFact(.poll_receipt);
        fact.operation.value = .{ .pcm = .{ .key = .{ .role = .render, .ordinal = 1 }, .frames = 1, .channels = 2, .digest = @splat(0) } };
        try std.testing.expectError(error.InvalidOperation, verifier.bind(fact));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        try verifier.bind(pair.beginFact(.poll_receipt));
        try std.testing.expectError(error.InvalidResult, verifier.bind(pair.endFact(.{ .failed = .invalid_state })));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        try verifier.bind(pair.beginFact(.poll_receipt));
        try std.testing.expectError(error.InvalidResult, verifier.bind(pair.endFact(.{ .worked = .{ .worked = false } })));
    }
    {
        const wrong_code = try Pair.init(.worker, 999);
        var verifier: binding.Verifier(2) = .{};
        try wrong_code.observe(&verifier);
        try verifier.bind(wrong_code.beginFact(.worker_one));
        try std.testing.expectError(error.InvalidResult, verifier.bind(wrong_code.endFact(.{ .failed = .source_io })));
    }
}

test "operation binding Render completion diagnostics do not replace true void result" {
    const pair = try Pair.init(.render, 0);
    inline for (.{ "completed", "frame_end", "call_sequence_end", "call_sequence_begin" }) |field| {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        try verifier.bind(pair.beginFact(render_args));
        var result = rendered;
        if (comptime std.mem.eql(u8, field, "completed")) result.rendered.completed = false else @field(result.rendered, field) += 1;
        try std.testing.expectEqual(@as(u32, 0), binding.stableResultCode(result));
        try std.testing.expectError(error.InvalidResult, verifier.bind(pair.endFact(result)));
    }
    var verifier: binding.Verifier(2) = .{};
    const failed = try Pair.init(.render, binding.stableResultCode(.{ .failed = .invalid_state }));
    try failed.observe(&verifier);
    try verifier.bind(failed.beginFact(render_args));
    try std.testing.expectError(error.InvalidResult, verifier.bind(failed.endFact(.{ .failed = .invalid_state })));
}

test "operation binding PCM missing duplicate orphan inverted receipts metadata digest and bits reject" {
    const pair = try Pair.init(.render, 0);
    const samples = [_]f32{ 1, 0, @bitCast(@as(u32, 0x7fc01234)), -1 };
    const pcm = try pair.pcmFact(&samples);
    {
        var verifier: binding.Verifier(2) = .{};
        try bindRender(&verifier, pair);
        try std.testing.expectError(error.MissingPcm, verifier.finish());
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try std.testing.expectError(error.InvalidPcm, verifier.bind(pcm));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try bindRender(&verifier, pair);
        try verifier.bind(pcm);
        try std.testing.expectError(error.InvalidPcm, verifier.bind(pcm));
    }
    inline for (0..7) |case| {
        var verifier: binding.Verifier(2) = .{};
        try bindRender(&verifier, pair);
        var changed = pcm;
        switch (case) {
            0 => changed.pcm.begin_receipt = pair.end_receipt,
            1 => changed.pcm.end_receipt = pair.begin_receipt,
            2 => changed.pcm.value.frames += 1,
            3 => changed.pcm.value.channels = 1,
            4 => changed.pcm.value.key.ordinal += 1,
            5 => changed.pcm.value.digest[0] ^= 1,
            6 => changed.pcm.samples = samples[0..2],
            else => unreachable,
        }
        try std.testing.expectError(error.InvalidPcm, verifier.bind(changed));
    }
    inline for (.{ @as(u32, 0x80000000), @as(u32, 0x7fc01235) }) |bits| {
        var verifier: binding.Verifier(2) = .{};
        try bindRender(&verifier, pair);
        var altered = samples;
        if (bits == 0x80000000) altered[1] = @bitCast(bits) else altered[2] = @bitCast(bits);
        var changed = pcm;
        changed.pcm.samples = &altered;
        try std.testing.expectError(error.InvalidPcm, verifier.bind(changed));
    }
}

test "operation binding FIFO capacity failure remains permanent after later consume" {
    const pair = try Pair.init(.control, 0);
    var verifier: binding.Verifier(1) = .{};
    try verifier.observe(pair.begin);
    try verifier.observe(pair.point);
    try std.testing.expectError(error.CapacityExceeded, verifier.observe(pair.end));
    try expectPoison(error.CapacityExceeded, &verifier, pair);
}

test "operation binding one-cell observe-bind cadence wraps and remains allocation-free" {
    const pair = try Pair.init(.control, 0);
    var verifier: binding.Verifier(1) = .{};
    try verifier.observe(pair.begin);
    try verifier.bind(pair.beginFact(.poll_receipt));
    try verifier.observe(pair.point);
    try verifier.observe(pair.end);
    try verifier.bind(pair.endFact(.{ .receipt = null }));
    try verifier.finish();
    try std.testing.expectError(error.AlreadyFinished, verifier.observe(pair.begin));
    // No allocator is accepted by any producer, verifier, Sink, or PCM method.
    // The test reaches all storage paths with caller-owned stack values.
}

test "operation binding Sink propagates non-RT callback rejection" {
    const Callback = struct {
        called: bool = false,
        fn accept(context: *anyopaque, _: binding.BoundFact) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.called = true;
            return error.RejectedFact;
        }
    };
    var callback: Callback = .{};
    const sink: binding.Sink = .{ .context = &callback, .on_fact = Callback.accept };
    const pair = try Pair.init(.control, 0);
    try std.testing.expectError(error.RejectedFact, sink.emit(pair.beginFact(.poll_receipt)));
    try std.testing.expect(callback.called);
}

test "operation binding malformed actual endpoints and point source shape reject" {
    const pair = try Pair.init(.control, 0);
    inline for (0..6) |case| {
        var verifier: binding.Verifier(2) = .{};
        var record = pair.begin;
        switch (case) {
            0 => record.edge = .after,
            1 => record.site = .ring_consumed,
            2 => record.index = 1,
            3 => record.generation = 1,
            4 => record.value = 0,
            5 => record.point_count = 1,
            else => unreachable,
        }
        try std.testing.expectError(error.InvalidEndpoint, verifier.observe(record));
    }
    inline for (0..3) |case| {
        var verifier: binding.Verifier(2) = .{};
        try verifier.observe(pair.begin);
        var point = pair.point;
        switch (case) {
            0 => point.site = null,
            1 => point.point_count = 2,
            2 => point.result_code = 1,
            else => unreachable,
        }
        try std.testing.expectError(error.InvalidOrder, verifier.observe(point));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        var orphan = pair.end;
        orphan.sequence = 1;
        try std.testing.expectError(error.InvalidOrder, verifier.observe(orphan));
    }
    {
        var verifier: binding.Verifier(2) = .{};
        try verifier.observe(pair.begin);
        try std.testing.expectError(error.InvalidOrder, verifier.observe(pair.begin));
    }
}

test "operation binding Render input resource bounds reject before hashing" {
    const pair = try Pair.init(.render, 0);
    inline for (.{ @as(u32, 0), @as(u32, 65), std.math.maxInt(u32) }) |frames| {
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        try std.testing.expectError(error.InvalidOperation, verifier.bind(pair.beginFact(.{ .render = .{ .frames = frames, .channels = 2 } })));
    }
    var verifier: binding.Verifier(2) = .{};
    try pair.observe(&verifier);
    try std.testing.expectError(error.InvalidOperation, verifier.bind(pair.beginFact(.{ .render = .{ .frames = 2, .channels = 1 } })));
}

test "operation binding exact bound and FIFO reuse across multiple operations" {
    var storage: order.Storage(4) = .{};
    try storage.initInPlace(.worker);
    var verifier: binding.Verifier(2) = .{};
    for (1..4) |operation| {
        const begin = storage.collector.beginReceipt(operation).?;
        const end = storage.collector.endReceipt(0).?;
        try verifier.observe(storage.collector.pop().?);
        try verifier.observe(storage.collector.pop().?);
        try verifier.bind(.{ .operation = .{ .receipt = begin, .value = .{ .begin = .{
            .key = .{ .role = .worker, .ordinal = operation },
            .args = .worker_one,
        } } } });
        try verifier.bind(.{ .operation = .{ .receipt = end, .value = .{ .end = .{
            .key = .{ .role = .worker, .ordinal = operation },
            .result = .{ .worked = .{ .worked = false } },
        } } } });
    }
    try verifier.finish();
}

test "operation binding next Render begin cannot hide missing previous PCM" {
    const pair = try Pair.init(.render, 0);
    var verifier: binding.Verifier(2) = .{};
    try bindRender(&verifier, pair);
    var next = pair.begin;
    next.sequence = 4;
    next.operation = 2;
    try verifier.observe(next);
    var fact = pair.beginFact(render_args);
    fact.operation.receipt.sequence = 4;
    fact.operation.receipt.operation = 2;
    fact.operation.value.begin.key.ordinal = 2;
    try std.testing.expectError(error.MissingPcm, verifier.bind(fact));
}

test "operation binding failure result variant scope follows the operation" {
    inline for (.{ false, true }) |tick_scope| {
        const result: format.OperationResult = .{ .tick_failed = .{ .failure = .invalid_state, .control_tick = 1, .frontier_tick_serial = 2 } };
        const pair = try Pair.init(.control, binding.stableResultCode(result));
        var verifier: binding.Verifier(2) = .{};
        try pair.observe(&verifier);
        try verifier.bind(pair.beginFact(if (tick_scope) .{ .tick = 1 } else .poll_receipt));
        if (tick_scope) {
            try std.testing.expectError(error.InvalidResult, verifier.bind(pair.endFact(.{ .failed = .invalid_state })));
        } else {
            try std.testing.expectError(error.InvalidResult, verifier.bind(pair.endFact(result)));
        }
    }
}
