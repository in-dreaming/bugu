const std = @import("std");
const trace = @import("sme-trace");
const m = trace.metrics;
test "metrics unconnected zeros never qualify and observed reset monotonic epoch" {
    var c: m.Counter = .{};
    try std.testing.expectError(error.UnsupportedProducer, c.read().requireValid());
    c.connectQuiescent(true);
    try std.testing.expectError(error.InvalidMeasurement, c.read().requireValid());
    c.observe(2);
    c.observe(3);
    try c.read().requireValid();
    try std.testing.expectEqual(@as(u64, 5), c.read().value);
    try std.testing.expectEqual(@as(u64, 2), c.read().sample_count);
    try c.resetQuiescent(2);
    try std.testing.expectError(error.InvalidMeasurement, c.read().requireValid());
    try std.testing.expectEqual(@as(u64, 0), c.read().value);
    try std.testing.expectError(error.InvalidEvent, c.resetQuiescent(2));
    c.observe(std.math.maxInt(u64));
    c.observe(1);
    try std.testing.expect(c.read().overflowed);
    try std.testing.expectError(error.InvalidMeasurement, c.read().requireValid());
}
test "metrics actual monotonic timing positive deadline fault and percentile units" {
    var counters: m.Counters = .{};
    counters.get(.callback_duration).connectQuiescent(true);
    counters.get(.callback_deadline_miss).connectQuiescent(true);
    counters.get(.trace_overflow).connectQuiescent(true);
    var ring: m.TimingRing = .{};
    var timer: m.Timer = .{ .clock = try m.Clock.init(), .scope = .callback, .duration = counters.get(.callback_duration), .misses = counters.get(.callback_deadline_miss), .samples = &ring, .trace_overflow = counters.get(.trace_overflow) };
    const start = try timer.begin();
    // Deliberately exceed a one-frame/48kHz callback budget using real elapsed
    // time. This qualifies the helper's branch, not a production device callback.
    while (try timer.clock.now() - start < 100_000) std.atomic.spinLoopHint();
    try timer.end(start, 1, 48000);
    try counters.read(.callback_duration).requireValid();
    try std.testing.expect(counters.read(.callback_duration).value >= 100_000);
    try std.testing.expectEqual(@as(u64, 1), counters.read(.callback_deadline_miss).value);
    try std.testing.expect(ring.pop().?.deadline_missed);
    try std.testing.expectError(error.ObservedFault, counters.requireNominal(&.{ .callback_duration, .callback_deadline_miss }));
    try std.testing.expectError(error.UnsupportedProducer, counters.requireNominal(&.{.stream_starvation}));
    try std.testing.expectError(error.UnsupportedProducer, counters.read(.physical_glitch).requireValid());
    var samples = [_]u64{ 100, 10, 20, 30, 40 };
    const p = try m.aggregate(&samples);
    try std.testing.expectEqual(@as(u64, 30), p.p50);
    try std.testing.expectEqual(@as(u64, 100), p.p999);
}
const Concurrent = struct {
    counter: m.Counter = .{},
    done: std.atomic.Value(bool) = .init(false),
    fn run(self: *@This()) void {
        for (0..10000) |_| self.counter.observe(1);
        self.done.store(true, .release);
    }
};
test "metrics single writer concurrent atomic reader" {
    var ctx: Concurrent = .{};
    ctx.counter.connectQuiescent(true);
    const thread = try std.Thread.spawn(.{}, Concurrent.run, .{&ctx});
    defer thread.join();
    var previous: u64 = 0;
    while (!ctx.done.load(.acquire)) {
        const read = ctx.counter.read();
        try std.testing.expect(read.value >= previous);
        previous = read.value;
    }
    try std.testing.expectEqual(@as(u64, 10000), ctx.counter.read().value);
}
test "metrics timing sample loss invalidates evidence and failures stay invalid" {
    var counters: m.Counters = .{};
    counters.get(.render_duration).connectQuiescent(true);
    counters.get(.trace_overflow).connectQuiescent(true);
    var ring: m.TimingRing = .{};
    for (0..1024) |_| try std.testing.expect(ring.push(.{ .scope = .render, .epoch = 1, .nanos = 1, .budget_nanos = 10, .deadline_missed = false }));
    var timer: m.Timer = .{ .clock = try m.Clock.init(), .scope = .render, .duration = counters.get(.render_duration), .misses = null, .samples = &ring, .trace_overflow = counters.get(.trace_overflow) };
    const start = try timer.begin();
    while (try timer.clock.now() == start) std.atomic.spinLoopHint();
    try timer.end(start, 256, 48000);
    try std.testing.expectEqual(@as(u64, 1), counters.read(.trace_overflow).value);
    try std.testing.expectError(error.IncompleteTrace, ring.requireComplete());
    counters.get(.render_duration).invalidate();
    counters.get(.render_duration).observe(10);
    try std.testing.expectError(error.InvalidMeasurement, counters.read(.render_duration).requireValid());
    inline for (std.meta.tags(m.Metric)) |metric| {
        const d = m.descriptor(metric);
        try std.testing.expect(d.owner_task > 0);
    }
}
test "metrics healthy timer records zero overflow and qualifies nominal measurement" {
    var counters: m.Counters = .{};
    counters.get(.render_duration).connectQuiescent(true);
    counters.get(.trace_overflow).connectQuiescent(true);
    var ring: m.TimingRing = .{};
    var timer: m.Timer = .{ .clock = try m.Clock.init(), .scope = .render, .duration = counters.get(.render_duration), .misses = null, .samples = &ring, .trace_overflow = counters.get(.trace_overflow) };
    const start = try timer.begin();
    while (try timer.clock.now() == start) std.atomic.spinLoopHint();
    try timer.end(start, 256, 48000);
    try std.testing.expectEqual(@as(u64, 1), counters.read(.trace_overflow).sample_count);
    try std.testing.expectEqual(@as(u64, 0), counters.read(.trace_overflow).value);
    try counters.requireNominal(&.{ .render_duration, .trace_overflow });
}

test "metrics command overflow belongs to actual Control prepare producer" {
    try std.testing.expectEqual(m.Scope.control, m.descriptor(.command_overflow).producer);
    try std.testing.expectEqual(@as(u16, 2), m.descriptor(.command_overflow).owner_task);
}
