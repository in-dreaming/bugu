//! Public dependency semantics, independent from the old private action tape.
const std = @import("std");
test "partition model suite registration" {
    _ = @import("public_causal_partition_test.zig");
}
const v = @import("music").CausalRecordingV1.Validation;
const t = std.testing;
const Log = struct {
    values: [64]v.Dependency = undefined,
    count: usize = 0,
    limit: usize = 64,
    fn emit(raw: *anyopaque, value: v.Dependency) error{DependencyCapacity}!void {
        const self: *Log = @ptrCast(@alignCast(raw));
        if (self.count == self.limit) return error.DependencyCapacity;
        self.values[self.count] = value;
        self.count += 1;
    }
    fn sink(self: *Log) v.DependencySink {
        return .{ .context = self, .emit = emit };
    }
};
fn p(role: v.format.Role, operation: u64, site: v.Site, edge: v.Edge) v.Point {
    return .{ .role = role, .operation = operation, .site = site, .edge = edge, .occurrence = 1 };
}
fn id(generation: u64) v.Identity {
    return .{ .domain = .job_selected, .index = 0, .generation = generation };
}

fn streamStopPoint(role: v.format.Role, operation: u64, site: v.Site, edge: v.Edge, index: u16, generation: u64) v.Point {
    var at = p(role, operation, site, edge);
    at.index = index;
    at.generation = generation;
    return at;
}

test "stream stopped cuts bind exact initial return and both read values in either lane order" {
    const handle: @import("bugu_audio").runtime.streaming.stream.Handle = .{ .index = @as(u16, 3), .generation = @as(u64, 19) };
    const stopped = streamStopPoint(.control, 7, .stream_stop_publish, .after, 0, 19);
    const closed = streamStopPoint(.control, 9, .stream_close_stopped, .after, 3, 19);
    const before = streamStopPoint(.render, 20, .visibility_stopped, .before, 3, 19);
    const after = streamStopPoint(.render, 21, .visibility_stopped, .before, 3, 19);
    for (0..2) |late_render_lane| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(8, 100_000, log.sink());
        var cuts: v.StreamStopCuts = undefined;
        try cuts.initInto(8);
        try cuts.open(&deps, handle);
        if (late_render_lane == 0) {
            try cuts.acquire(&deps, handle, false, before);
            try cuts.acquire(&deps, handle, true, after);
        }
        try cuts.publish(&deps, handle, stopped);
        try cuts.close(&deps, handle, closed);
        if (late_render_lane != 0) {
            // Control closure does not erase the identity before late Render
            // facts reach the assembler. Neither role's ordinals order roles.
            try cuts.acquire(&deps, handle, false, before);
            try cuts.acquire(&deps, handle, true, after);
        }
        try cuts.finish(&deps);
        try deps.finish();
        try t.expectEqual(@as(usize, 2), log.count);
        var read_after = before;
        read_after.edge = .after;
        var store_before = stopped;
        store_before.edge = .before;
        try t.expectEqualDeep(@as(v.Dependency, .{ .before = read_after, .after = store_before }), log.values[0]);
        try t.expectEqualDeep(@as(v.Dependency, .{ .before = stopped, .after = after }), log.values[1]);
    }
}

test "stream stopped false cut for cold unretained source ends at actual acknowledged close" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 100_000, log.sink());
    var cuts: v.StreamStopCuts = undefined;
    try cuts.initInto(8);
    const handle: @import("bugu_audio").runtime.streaming.stream.Handle = .{ .index = @as(u16, 2), .generation = @as(u64, 8) };
    const read = streamStopPoint(.render, 1, .visibility_stopped, .before, 2, 8);
    const closed = streamStopPoint(.control, 4, .stream_close_stopped, .after, 2, 8);
    // Render may arrive even before its Control open record in file order.
    try cuts.acquire(&deps, handle, false, read);
    try cuts.open(&deps, handle);
    try cuts.close(&deps, handle, closed);
    try cuts.finish(&deps);
    try deps.finish();
    try t.expectEqual(@as(usize, 1), log.count);
    var after = read;
    after.edge = .after;
    var before = closed;
    before.edge = .before;
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = after, .after = before }), log.values[0]);
}

test "stream stopped true read cannot use missing initial return or final close as its cause" {
    const handle: @import("bugu_audio").runtime.streaming.stream.Handle = .{ .index = @as(u16, 0), .generation = @as(u64, 1) };
    const read = streamStopPoint(.render, 2, .visibility_stopped, .before, 0, 1);
    const closed = streamStopPoint(.control, 3, .stream_close_stopped, .after, 0, 1);
    for (0..2) |close_first| {
        var deps = try v.Dependencies.init(8, 100_000, null);
        var cuts: v.StreamStopCuts = undefined;
        try cuts.initInto(8);
        try cuts.open(&deps, handle);
        if (close_first == 0) {
            try cuts.acquire(&deps, handle, true, read);
            try t.expectError(error.MissingPublication, cuts.finish(&deps));
            try t.expectError(error.MissingPublication, cuts.close(&deps, handle, closed));
        } else {
            try cuts.close(&deps, handle, closed);
            try t.expectError(error.MissingPublication, cuts.acquire(&deps, handle, true, read));
        }
    }
}

test "stream stopped lineage rejects duplicate return wrong generation and a future return after close" {
    const handle: @import("bugu_audio").runtime.streaming.stream.Handle = .{ .index = @as(u16, 3), .generation = @as(u64, 19) };
    const stopped = streamStopPoint(.control, 7, .stream_stop_publish, .after, 0, 19);
    const closed = streamStopPoint(.control, 9, .stream_close_stopped, .after, 3, 19);
    for (0..5) |mutation| {
        var deps = try v.Dependencies.init(8, 100_000, null);
        var cuts: v.StreamStopCuts = undefined;
        try cuts.initInto(8);
        try cuts.open(&deps, handle);
        switch (mutation) {
            0 => {
                try cuts.publish(&deps, handle, stopped);
                try t.expectError(error.DuplicatePublication, cuts.publish(&deps, handle, stopped));
            },
            1 => {
                var wrong = stopped;
                wrong.generation += 1;
                try t.expectError(error.InvalidEvidence, cuts.publish(&deps, handle, wrong));
            },
            2 => {
                try cuts.close(&deps, handle, closed);
                var future = stopped;
                future.operation = 10;
                try t.expectError(error.StaleReference, cuts.publish(&deps, handle, future));
            },
            3 => try t.expectError(error.StaleIdentity, cuts.open(&deps, .{ .index = 4, .generation = 19 })),
            4 => {
                const read = streamStopPoint(.render, 2, .visibility_stopped, .before, 3, 20);
                try t.expectError(error.InvalidEvidence, cuts.acquire(&deps, handle, false, read));
            },
            else => unreachable,
        }
    }
}

test "stream stopped reads preserve same generation monotonicity and exact read identity" {
    const handle: @import("bugu_audio").runtime.streaming.stream.Handle = .{ .index = @as(u16, 0), .generation = @as(u64, 1) };
    for (0..2) |duplicate| {
        var deps = try v.Dependencies.init(8, 100_000, null);
        var cuts: v.StreamStopCuts = undefined;
        try cuts.initInto(8);
        try cuts.open(&deps, handle);
        const read = streamStopPoint(.render, 2, .visibility_stopped, .before, 0, 1);
        try cuts.acquire(&deps, handle, true, read);
        if (duplicate != 0) {
            try t.expectError(error.DuplicateAcquisition, cuts.acquire(&deps, handle, true, read));
        } else {
            var later = read;
            later.operation += 1;
            try t.expectError(error.InvalidEvidence, cuts.acquire(&deps, handle, false, later));
        }
    }
}

test "stream stopped identities and unresolved cuts share the unchanged aggregate cap" {
    var deps = try v.Dependencies.init(2, 100_000, null);
    var cuts: v.StreamStopCuts = undefined;
    try cuts.initInto(2);
    const handle: @import("bugu_audio").runtime.streaming.stream.Handle = .{ .index = @as(u16, 0), .generation = @as(u64, 1) };
    try cuts.open(&deps, handle);
    var read = streamStopPoint(.render, 1, .visibility_stopped, .before, 0, 1);
    for (0..16) |_| {
        try cuts.acquire(&deps, handle, false, read);
        read.operation += 1;
    }
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectError(error.DependencyCapacity, cuts.open(&deps, .{ .index = 1, .generation = 2 }));
    deps = try v.Dependencies.init(256, 100_000, null);
    try cuts.initInto(256);
    for (1..49) |generation| {
        const next: @import("bugu_audio").runtime.streaming.stream.Handle = .{ .index = 0, .generation = generation };
        try cuts.open(&deps, next);
        try cuts.close(&deps, next, streamStopPoint(.control, generation, .stream_close_stopped, .after, 0, generation));
    }
    try t.expectEqual(@as(usize, 48), deps.pending_total);
    try t.expectError(error.DependencyCapacity, cuts.open(&deps, .{ .index = 0, .generation = 49 }));
}

test "stream visibility stopped comparison rejects absent and contradictory outcomes" {
    for (0..8) |variant| {
        const stopped = variant & 1 != 0;
        const rejected = variant & 2 != 0;
        const result_rejected = variant & 4 != 0;
        const attempt = v.StreamStopCuts.observedValue(.{
            .stopped = stopped,
            .disposition = if (rejected) .rejected else .admitted,
            .result = if (result_rejected) .rejected else .admitted,
        });
        if (stopped == rejected and stopped == result_rejected) try t.expectEqual(stopped, try attempt) else try t.expectError(error.InvalidEvidence, attempt);
    }
    try t.expectError(error.InvalidEvidence, v.StreamStopCuts.observedValue(.{ .disposition = .rejected, .result = .rejected }));
    try t.expectError(error.InvalidEvidence, v.StreamStopCuts.observedValue(.{ .stopped = true, .result = .rejected }));
}

test "causal dependency joins actual identities in either file arrival order" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 4096, log.sink());
    const released = p(.control, 7, .job_queued, .after);
    const acquired = p(.worker, 2, .worker_running, .before);
    try deps.consume(id(29), acquired);
    try deps.publish(id(29), released);
    try deps.finish();
    try t.expectEqual(@as(u64, 1), deps.matched);
    try t.expectEqual(@as(usize, 1), log.count);
    try t.expect(std.meta.eql(released, log.values[0].before));
    try t.expect(std.meta.eql(acquired, log.values[0].after));
}

test "causal ownership cannot finish with missing release or acquisition" {
    var deps = try v.Dependencies.init(8, 4096, null);
    try deps.consume(id(1), p(.worker, 1, .worker_running, .before));
    try t.expectError(error.MissingPublication, deps.finish());
    deps = try v.Dependencies.init(8, 4096, null);
    try deps.publish(id(1), p(.control, 1, .job_queued, .after));
    try t.expectError(error.MissingAcquisition, deps.finish());
}

test "causal ownership rejects duplicated releases and consumed generations" {
    var deps = try v.Dependencies.init(8, 4096, null);
    const release = p(.control, 1, .job_queued, .after);
    try deps.publish(id(1), release);
    try t.expectError(error.DuplicatePublication, deps.publish(id(1), release));
    try t.expectError(error.Incomplete, deps.finish());
    deps = try v.Dependencies.init(8, 4096, null);
    const acquire = p(.worker, 1, .worker_running, .before);
    try deps.consume(id(1), acquire);
    try t.expectError(error.DuplicateAcquisition, deps.consume(id(1), acquire));
    deps = try v.Dependencies.init(8, 4096, null);
    try deps.publish(id(1), release);
    try deps.consume(id(1), acquire);
    try t.expectError(error.StaleReference, deps.consume(id(1), acquire));
}

test "causal same-role future source is rejected instead of obeying file order" {
    var deps = try v.Dependencies.init(8, 4096, null);
    try deps.consume(id(1), p(.control, 2, .acceptance_scan, .before));
    try t.expectError(error.FutureReference, deps.publish(id(1), p(.control, 3, .job_queued, .after)));
}

test "causal physical slots reuse without retaining a file-sized ledger" {
    var deps = try v.Dependencies.init(2, 100_000, null);
    for (1..1001) |generation| {
        try deps.publish(id(generation), p(.control, generation, .job_queued, .after));
        try deps.consume(id(generation), p(.worker, generation, .worker_running, .before));
    }
    try deps.finish();
    try t.expectEqual(@as(u64, 1000), deps.matched);
    try t.expectEqual(@as(usize, 1), deps.high_water);
}

test "causal budgets include unresolved reader storage and fail sticky" {
    var deps = try v.Dependencies.init(2, 4096, null);
    try deps.read(id(1), p(.worker, 1, .worker_scan, .before));
    try t.expectError(error.DependencyCapacity, deps.consume(id(2), p(.worker, 2, .worker_running, .before)));
    try t.expectError(error.Incomplete, deps.finish());
    deps = try v.Dependencies.init(1, 1, null);
    try t.expectError(error.WorkBudget, deps.publish(id(1), p(.control, 1, .job_queued, .after)));
}

test "causal sink overflow propagates and cannot certify a partial graph" {
    var log: Log = .{ .limit = 0 };
    var deps = try v.Dependencies.init(8, 4096, log.sink());
    try deps.publish(id(1), p(.control, 1, .job_queued, .after));
    try t.expectError(error.DependencyCapacity, deps.consume(id(1), p(.worker, 1, .worker_running, .before)));
    try t.expectError(error.Incomplete, deps.finish());
}

test "causal empty prefix read precedes the next real release" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 4096, log.sink());
    var prefix = try v.Prefix.init(0, 8);
    const read = p(.control, 1, .collection_frame, .before);
    const release = p(.render, 1, .render_frame, .after);
    try prefix.acquire(&deps, 0, read);
    try prefix.publish(&deps, 73, release);
    try prefix.close(&deps, 73);
    try prefix.finish();
    try t.expectEqual(@as(usize, 1), log.count);
    try t.expectEqual(v.Edge.after, log.values[0].before.edge);
    try t.expectEqual(v.Edge.before, log.values[0].after.edge);
    try t.expectEqual(v.Site.collection_frame, log.values[0].before.site);
    try t.expectEqual(v.Site.render_frame, log.values[0].after.site);
}

test "causal noninitial prefix read binds both publication sides" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 4096, log.sink());
    var prefix = try v.Prefix.init(0, 8);
    try prefix.acquire(&deps, 73, p(.control, 1, .collection_frame, .before));
    try prefix.publish(&deps, 73, p(.render, 1, .render_frame, .after));
    try prefix.publish(&deps, 146, p(.render, 2, .render_frame, .after));
    try prefix.close(&deps, 146);
    try prefix.finish();
    try t.expectEqual(@as(usize, 2), log.count);
    try t.expectEqual(v.format.Role.render, log.values[0].before.role);
    try t.expectEqual(v.format.Role.control, log.values[1].before.role);
}

test "causal prefix rejects an invented or removed publication" {
    var deps = try v.Dependencies.init(8, 4096, null);
    var prefix = try v.Prefix.init(0, 8);
    try prefix.acquire(&deps, 73, p(.control, 1, .collection_frame, .before));
    try t.expectError(error.MissingPublication, prefix.publish(&deps, 146, p(.render, 1, .render_frame, .after)));
    try t.expectError(error.Incomplete, prefix.finish());
}

test "causal Prefix coalesces only the upper wait and emits every new lower edge" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(1, 4096, log.sink());
    var prefix = try v.Prefix.init(0, 1);
    const lower = p(.render, 1, .render_frame, .after);
    const upper = p(.render, 2, .render_frame, .after);
    var repeated = p(.control, 2, .collection_frame, .before);
    repeated.occurrence = 2;
    const reads = [_]v.Point{ p(.control, 1, .collection_frame, .before), p(.control, 2, .collection_frame, .before), repeated };
    try prefix.publish(&deps, 32, lower);
    for (reads, 0..) |read, index| {
        try prefix.acquire(&deps, 32, read);
        try t.expectEqual(@as(usize, 1), deps.pending_total);
        try t.expectEqual(index + 1, log.count);
        try t.expect(std.meta.eql(lower, log.values[index].before));
        try t.expect(std.meta.eql(read, log.values[index].after));
    }
    try prefix.publish(&deps, 64, upper);
    try t.expectEqual(@as(usize, 4), log.count);
    var after_last = repeated;
    after_last.edge = .after;
    var before_upper = upper;
    before_upper.edge = .before;
    try t.expect(std.meta.eql(v.Dependency{ .before = after_last, .after = before_upper }, log.values[3]));
    try prefix.close(&deps, 64);
    try prefix.finish();
    try deps.finish();
    try t.expectEqual(@as(usize, 1), deps.high_water);
}

test "causal Prefix never coalesces different identity value or unordered reads" {
    var first = p(.control, 2, .collection_frame, .before);
    first.index = 3;
    first.generation = 7;
    first.occurrence = 2;
    const Case = struct { read: v.Point, value: u64 = 0 };
    var cases: [7]Case = @splat(.{ .read = first });
    for (&cases) |*case| case.read.operation = 3;
    cases[0].read.role = .worker;
    cases[1].read.site = .readiness_frame;
    cases[2].read.index = 4;
    cases[3].read.generation = 8;
    cases[4].read.operation = 1;
    cases[5].read.operation = 2;
    cases[5].read.occurrence = 1;
    cases[6].value = 1;
    for (cases) |case| {
        var deps = try v.Dependencies.init(1, 4096, null);
        var prefix = try v.Prefix.init(0, 1);
        try prefix.acquire(&deps, 0, first);
        try t.expectError(error.DependencyCapacity, prefix.acquire(&deps, case.value, case.read));
        try t.expectEqual(@as(usize, 1), deps.pending_total);
        try t.expectError(error.Incomplete, prefix.finish());
    }
}

test "causal Prefix retains unmatched predecessor for same-role future publication check" {
    var deps = try v.Dependencies.init(2, 4096, null);
    var prefix = try v.Prefix.init(0, 2);
    try prefix.acquire(&deps, 32, p(.control, 1, .collection_frame, .before));
    try prefix.acquire(&deps, 32, p(.control, 3, .collection_frame, .before));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectError(error.FutureReference, prefix.publish(&deps, 32, p(.control, 2, .render_frame, .after)));
    try t.expectError(error.Incomplete, prefix.finish());
}

test "causal Worker state loads require every actual lifecycle publication" {
    var deps = try v.Dependencies.init(8, 4096, null);
    var cuts = try v.JobCuts.init(8);
    try cuts.publish(&deps, 2, 11, .queued, p(.control, 1, .job_queued, .after));
    try cuts.publish(&deps, 2, 11, .free, p(.control, 2, .job_free, .after));
    try cuts.publish(&deps, 2, 11, .completed, p(.worker, 1, .worker_completed, .after));
    try t.expectError(error.MissingPublication, cuts.finish(&deps));
}

test "causal completion queue bounds empty pops producer space and both prefixes" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 100_000, log.sink());
    var cuts = try v.CompletionCuts.init(8);
    try cuts.pop(&deps, 0, 0, 0, false, p(.control, 1, .completion_pop, .before), null);
    for (1..3) |ordinal| {
        try cuts.enqueue(&deps, ordinal - 1, ordinal - 1, ordinal, p(.render, ordinal, .completion_space, .before), p(.render, ordinal, .completion_enqueue, .after));
        try cuts.pop(&deps, ordinal - 1, ordinal, ordinal, true, p(.control, ordinal + 1, .completion_pop, .before), p(.control, ordinal + 1, .completion_return, .after));
    }
    try cuts.finish(&deps);
    try deps.finish();
    try t.expectEqual(@as(usize, 7), log.count);
    try t.expect(std.meta.eql(p(.control, 1, .completion_pop, .after), log.values[0].before));
    try t.expect(std.meta.eql(p(.render, 1, .completion_enqueue, .before), log.values[0].after));
}

test "causal completion queue accepts acquisition lane before publications" {
    var deps = try v.Dependencies.init(8, 100_000, null);
    var cuts = try v.CompletionCuts.init(8);
    try cuts.pop(&deps, 0, 1, 1, true, p(.control, 1, .completion_pop, .before), p(.control, 1, .completion_return, .after));
    try cuts.enqueue(&deps, 0, 0, 1, p(.render, 1, .completion_space, .before), p(.render, 1, .completion_enqueue, .after));
    try cuts.finish(&deps);
    try deps.finish();
}

test "causal completion queue rejects invented empty result and missing return" {
    var deps = try v.Dependencies.init(8, 100_000, null);
    var cuts = try v.CompletionCuts.init(8);
    try t.expectError(error.InvalidEvidence, cuts.pop(&deps, 0, 1, 0, false, p(.control, 1, .completion_pop, .before), null));
    try t.expectError(error.Incomplete, cuts.finish(&deps));
    deps = try v.Dependencies.init(8, 100_000, null);
    cuts = try v.CompletionCuts.init(8);
    try cuts.enqueue(&deps, 0, 0, 1, p(.render, 1, .completion_space, .before), p(.render, 1, .completion_enqueue, .after));
    try t.expectError(error.MissingAcquisition, cuts.finish(&deps));
}

test "causal completion queue rejects overfull observations and nonzero starting cursors" {
    const capacity = @import("bugu_audio").runtime.max_instances;
    var deps = try v.Dependencies.init(8, 100_000, null);
    var cuts = try v.CompletionCuts.init(8);
    try t.expectError(error.InvalidEvidence, cuts.pop(&deps, 0, capacity + 1, 1, true, p(.control, 1, .completion_pop, .before), p(.control, 1, .completion_return, .after)));
    cuts = try v.CompletionCuts.init(8);
    try t.expectError(error.InvalidEvidence, cuts.enqueue(&deps, 1, 1, 2, p(.render, 1, .completion_space, .before), p(.render, 1, .completion_enqueue, .after)));
    cuts = try v.CompletionCuts.init(8);
    cuts.enqueued = capacity;
    try t.expectError(error.InvalidEvidence, cuts.enqueue(&deps, 0, capacity, capacity + 1, p(.render, 1, .completion_space, .before), p(.render, 1, .completion_enqueue, .after)));
}

fn pinPoint(role: v.format.Role, operation: u64, site: v.Site, edge: v.Edge) v.Point {
    var result = p(role, operation, site, edge);
    result.index = 2;
    result.generation = 7;
    return result;
}

test "causal pin cuts distinguish initial zero from returned zero across lane order" {
    for ([_]bool{ false, true }) |reads_first| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(8, 100_000, log.sink());
        var cuts = try v.PinCuts.init(2, 7, 8);
        const reads = [_]u16{ 0, 3, 1, 0 };
        if (reads_first) for (reads, 0..) |mask, i| {
            try cuts.acquire(&deps, mask, if (i == 0) .initial else .returned, pinPoint(.control, i + 1, .group_pin_read, .before));
        };
        try cuts.publish(&deps, 3, pinPoint(.render, 1, .group_pin_publish, .after));
        try cuts.release(&deps, 3, 1, pinPoint(.render, 2, .group_pin_return, .after));
        try cuts.release(&deps, 1, 0, pinPoint(.render, 3, .group_pin_return, .after));
        if (!reads_first) for (reads, 0..) |mask, i| {
            try cuts.acquire(&deps, mask, if (i == 0) .initial else .returned, pinPoint(.control, i + 1, .group_pin_read, .before));
        };
        try cuts.close(&deps);
        try cuts.finish();
        try deps.finish();
        try t.expectEqual(@as(usize, 6), log.count);
        var initial_upper = false;
        var returned_lower = false;
        for (log.values[0..log.count]) |edge| {
            initial_upper = initial_upper or std.meta.eql(edge, v.Dependency{ .before = pinPoint(.control, 1, .group_pin_read, .after), .after = pinPoint(.render, 1, .group_pin_publish, .before) });
            returned_lower = returned_lower or std.meta.eql(edge, v.Dependency{ .before = pinPoint(.render, 3, .group_pin_return, .after), .after = pinPoint(.control, 4, .group_pin_read, .before) });
        }
        try t.expect(initial_upper and returned_lower);
    }
}

test "causal pin cuts reject skipped returns wrong generation and invented masks" {
    var deps = try v.Dependencies.init(8, 100_000, null);
    var cuts = try v.PinCuts.init(2, 7, 8);
    try cuts.publish(&deps, 3, pinPoint(.render, 1, .group_pin_publish, .after));
    try t.expectError(error.InvalidEvidence, cuts.release(&deps, 3, 0, pinPoint(.render, 2, .group_pin_return, .after)));
    try t.expectError(error.Incomplete, cuts.finish());
    cuts = try v.PinCuts.init(2, 7, 8);
    var stale = pinPoint(.control, 1, .group_pin_read, .before);
    stale.generation = 6;
    try t.expectError(error.InvalidEvidence, cuts.acquire(&deps, 0, .initial, stale));
    cuts = try v.PinCuts.init(2, 7, 8);
    try cuts.acquire(&deps, 2, .returned, pinPoint(.control, 1, .group_pin_read, .before));
    try cuts.publish(&deps, 1, pinPoint(.render, 1, .group_pin_publish, .after));
    try cuts.release(&deps, 1, 0, pinPoint(.render, 2, .group_pin_return, .after));
    try t.expectError(error.MissingPublication, cuts.close(&deps));
}

fn preparePinGroup(groups: *v.GroupPins, deps: *v.Dependencies) !void {
    for (0..2) |ordinal| try groups.instance(deps, .{
        .kind = .instance_prepare,
        .handle = .{ .index = 2, .generation = 7 },
        .instance = .{ .index = @intCast(10 + ordinal), .generation = 1 },
        .reservation = 100 + ordinal,
        .ordinal = @intCast(ordinal),
        .returned = true,
    });
    try groups.prepare(deps, .{ .kind = .group_prepare, .handle = .{ .index = 2, .generation = 7 }, .bank_generation = 1, .voice_count = 2, .returned = true });
}

fn pinResource(kind: v.format.render.ResourceKind) v.format.render.ResourceEvent {
    return .{ .kind = kind, .group_index = 2, .group_generation = 7, .bank_generation = 1, .context = 1, .start_order = 11 };
}

test "causal group pins join exact prepared instances and both nonzero cut bounds" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    for ([_]bool{ false, true }) |render_first| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(8, 100_000, log.sink());
        try groups.initInto(8);
        if (!render_first) try preparePinGroup(groups, &deps);
        var publication = pinResource(.group_pin_publish);
        publication.mask_after = 3;
        try groups.resource(&deps, publication, pinPoint(.render, 1, .group_pin_publish, .after));
        if (!render_first) try groups.acquireNonzero(&deps, 1, 3, pinPoint(.control, 1, .group_pin_read, .before));
        for (0..2) |i| {
            const play = 1 - i;
            var completion = pinResource(.completion_enqueue);
            completion.play_index = @intCast(play);
            completion.instance_index = @intCast(10 + play);
            completion.instance_generation = 1;
            completion.reservation = 100 + play;
            completion.queue_write = i;
            completion.queue_after = i + 1;
            try groups.resource(&deps, completion, null);
            completion.kind = .group_pin_return;
            completion.mask_before = if (i == 0) 3 else 1;
            completion.mask_after = if (i == 0) 1 else 0;
            try groups.resource(&deps, completion, pinPoint(.render, i + 2, .group_pin_return, .after));
            if (!render_first and i == 0) try groups.acquireNonzero(&deps, 1, 1, pinPoint(.control, 2, .group_pin_read, .before));
        }
        if (render_first) {
            try preparePinGroup(groups, &deps);
            try groups.acquireNonzero(&deps, 1, 3, pinPoint(.control, 1, .group_pin_read, .before));
            try groups.acquireNonzero(&deps, 1, 1, pinPoint(.control, 2, .group_pin_read, .before));
        }
        try t.expectEqual(@as(usize, 4), log.count);
        // All read bounds are proved; final group ownership is still open.
        try t.expectEqual(@as(usize, 1), deps.pending_total);
        try t.expectError(error.MissingAcquisition, groups.finish());
    }
}

test "causal group pins reject missing roster stale completion and ambiguous zero" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(8, 100_000, null);
    try groups.initInto(8);
    try t.expectError(error.InvalidEvidence, groups.prepare(&deps, .{ .kind = .group_prepare, .handle = .{ .index = 2, .generation = 7 }, .bank_generation = 1, .voice_count = 2, .returned = true }));
    try t.expectError(error.Incomplete, groups.finish());
    deps = try v.Dependencies.init(8, 100_000, null);
    try groups.initInto(8);
    try preparePinGroup(groups, &deps);
    var publication = pinResource(.group_pin_publish);
    publication.mask_after = 3;
    try groups.resource(&deps, publication, pinPoint(.render, 1, .group_pin_publish, .after));
    var completion = pinResource(.completion_enqueue);
    completion.instance_index = 10;
    completion.instance_generation = 1;
    completion.reservation = 999;
    try t.expectError(error.StaleIdentity, groups.resource(&deps, completion, null));
    deps = try v.Dependencies.init(8, 100_000, null);
    try groups.initInto(8);
    try preparePinGroup(groups, &deps);
    try t.expectError(error.InvalidEvidence, groups.acquireNonzero(&deps, 1, 0, pinPoint(.control, 1, .group_pin_read, .before)));
}

test "causal group pin obligations share the aggregate pending cap" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(2, 100_000, null);
    try groups.initInto(2);
    try preparePinGroup(groups, &deps);
    try groups.acquireNonzero(&deps, 1, 3, pinPoint(.control, 1, .group_pin_read, .before));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectError(error.DependencyCapacity, groups.acquireNonzero(&deps, 1, 1, pinPoint(.control, 2, .group_pin_read, .before)));
    try t.expectError(error.Incomplete, groups.finish());
}

fn groupCollectProof(frame: u64) v.CollectFrameProof {
    return .{ .frame = frame, .at = p(.control, 3, .control_collect_frame, .before), .control_tick = 9, .tick_serial = 4, .sequence = 12 };
}
const group_collect_prefix: v.CollectFrameRead = .{ .control_tick = 9, .tick_serial = 4, .plan_sequence = 12 };
fn beginGroupZero(groups: *v.GroupPins, deps: *v.Dependencies) !void {
    try groups.beginRelease(deps, .{ .kind = .group_release, .handle = .{ .index = 2, .generation = 7 }, .bank_generation = 1, .pin_mask = 0 }, 3, 11);
}
fn publishPinGroup(groups: *v.GroupPins, deps: *v.Dependencies, frame: u64) !void {
    var record = pinResource(.group_pin_publish);
    record.substage = .in_gate;
    record.mask_after = 3;
    try groups.publicationInGate(deps, record, pinPoint(.render, 1, .group_pin_publish, .after), frame, frame);
}
fn returnPinGroup(groups: *v.GroupPins, deps: *v.Dependencies, count: usize) !void {
    for (0..count) |ordinal| {
        var record = pinResource(.completion_enqueue);
        record.substage = .after_gate;
        record.play_index = @intCast(ordinal);
        record.instance_index = @intCast(10 + ordinal);
        record.instance_generation = 1;
        record.reservation = 100 + ordinal;
        record.queue_write = ordinal;
        record.queue_after = ordinal + 1;
        try groups.resource(deps, record, null);
        record.kind = .group_pin_return;
        record.mask_before = if (ordinal == 0) 3 else 2;
        record.mask_after = if (ordinal == 0) 2 else 0;
        try groups.resource(deps, record, pinPoint(.render, ordinal + 2, .group_pin_return, .after));
    }
}

test "causal frozen collect proof binds publication and final return across lane orders" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    for ([_]bool{ false, true }) |render_first| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(8, 100_000, log.sink());
        try groups.initInto(8);
        try preparePinGroup(groups, &deps);
        if (render_first) {
            try publishPinGroup(groups, &deps, 64);
            try returnPinGroup(groups, &deps, 2);
        }
        try beginGroupZero(groups, &deps);
        try t.expect(try groups.acquireReturnedZeroWithCollect(&deps, .{ .index = 2, .generation = 7 }, pinPoint(.control, 3, .group_pin_read, .before), groupCollectProof(128), group_collect_prefix));
        try groups.releaseRefs(&deps, .{ .kind = .group_release, .handle = .{ .index = 2, .generation = 7 }, .parent_attempt = 11, .references = 0 }, 3);
        // Cleanup can precede all Render records. The frozen proof must live
        // in the independently charged pin-read row, not release_attempt.
        try groups.desiredPending(&deps, desiredPendingRecord(), 3);
        try t.expectEqual(@as(usize, if (render_first) 1 else 2), deps.pending_total);
        if (!render_first) {
            try publishPinGroup(groups, &deps, 64);
            try returnPinGroup(groups, &deps, 2);
        }
        try t.expectEqual(@as(usize, 1), deps.pending_total);
        try t.expectEqual(@as(usize, 2), log.count);
        try t.expectEqualDeep(v.Dependency{ .before = pinPoint(.render, 1, .group_pin_publish, .after), .after = groupCollectProof(128).at }, log.values[0]);
        try t.expectEqualDeep(v.Dependency{ .before = pinPoint(.render, 3, .group_pin_return, .after), .after = pinPoint(.control, 3, .group_pin_read, .before) }, log.values[1]);
        // No completion consumption or prior nonzero Control observation.
        for (groups.groups) |entry| if (entry) |group| {
            try t.expectEqual(@as(u16, 0), group.consumed_mask);
            try t.expect(!group.nonzero_control_prefix);
        };
    }
}

test "causal frozen pin read retains retired group until final return then permits reuse" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    cases: for ([_]bool{ false, true }) |reuse_early| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(6, 100_000, log.sink());
        try groups.initInto(6);
        // An unrelated live credit detects an extra release during retirement.
        try deps.publish(id(1), p(.control, 1, .job_queued, .after));
        for ([_]u64{ 7, 8 }) |generation| {
            const handle: @FieldType(v.format.readiness.Reconciliation, "handle") = .{ .index = 2, .generation = generation };
            const instance: @FieldType(v.format.readiness.Reconciliation, "instance") = .{ .index = 10, .generation = generation - 6 };
            const operation = generation - 4;
            const reservation = generation + 93;
            const start_order = generation + 4;
            const frame = 128 + (generation - 7) * 64;
            try groups.lease(&deps, .{ .kind = .initial_stream_retain, .handle = handle, .stream = .{ .index = 0, .generation = instance.generation }, .returned = true });
            try groups.instance(&deps, .{ .kind = .instance_prepare, .handle = handle, .instance = instance, .reservation = reservation, .returned = true });
            try groups.prepare(&deps, .{ .kind = .group_prepare, .handle = handle, .bank_generation = 1, .voice_count = 1, .returned = true });
            try t.expectEqual(@as(usize, 3), deps.pending_total);
            try groups.beginRelease(&deps, .{ .kind = .group_release, .handle = handle, .bank_generation = 1, .pin_mask = 0 }, operation, 11);
            var proof = groupCollectProof(frame);
            proof.at.operation = operation;
            proof.control_tick += generation - 7;
            proof.tick_serial += generation - 7;
            proof.sequence += generation - 7;
            var read = pinPoint(.control, operation, .group_pin_read, .before);
            read.generation = generation;
            try t.expect(try groups.acquireReturnedZeroWithCollect(&deps, handle, read, proof, .{ .control_tick = proof.control_tick, .tick_serial = proof.tick_serial, .plan_sequence = proof.sequence }));
            try t.expectEqual(@as(usize, 5), deps.pending_total);
            try groups.releaseRefs(&deps, .{ .kind = .group_release, .handle = handle, .parent_attempt = 11, .references = 0 }, operation);
            // This later completion cannot replace the already-frozen collect
            // proof, and its Render counterpart has not arrived yet.
            try groups.consumeCompletion(&deps, .{
                .kind = .completion_pop,
                .instance = instance,
                .reservation = reservation,
                .start_order = start_order,
                .desired_start_order = start_order,
                .instance_state = (@as(u32, 1) << 31) | @as(u32, @intCast(instance.generation)),
                .instance_current = true,
                .desired_active = true,
                .instance_matches = true,
                .release_attempted = true,
                .present = true,
                .returned = true,
            });
            try t.expectEqual(@as(usize, 6), deps.pending_total);
            try groups.desiredInactive(&deps, .{ .kind = .group_desired, .handle = handle, .parent_attempt = 11, .instance = instance, .reservation = reservation, .start_scheduled = true, .desired_active = false }, operation);
            try groups.lease(&deps, .{ .kind = .initial_stream_return, .handle = handle, .stream = .{ .index = 0, .generation = instance.generation }, .bank_generation = 1, .returned = true });
            try groups.returnGroup(&deps, handle, operation);
            // Retired ownership keeps the group, release, pin read and late
            // completion credits in addition to the unrelated sentinel.
            try t.expectEqual(@as(usize, 5), deps.pending_total);
            try t.expect(groups.groups[0].?.retired);
            try t.expectEqual(generation, groups.groups[0].?.generation);
            try t.expectEqual(@as(u64, if (generation == 7) 0 else 7), groups.retired[handle.index]);
            try t.expectEqualDeep(proof, groups.reads[0].?.collect.?);
            try t.expect(!groups.reads[0].?.publication_bound);
            if (reuse_early) {
                try t.expectError(error.UnrepresentedCut, groups.instance(&deps, .{ .kind = .instance_prepare, .handle = .{ .index = handle.index, .generation = generation + 1 }, .instance = .{ .index = instance.index, .generation = instance.generation + 1 }, .reservation = reservation + 1, .returned = true }));
                try t.expectEqual(@as(usize, 5), deps.pending_total);
                try t.expectError(error.Incomplete, groups.finish());
                continue :cases;
            }
            const edge_count = log.count;
            var publication = pinResource(.group_pin_publish);
            publication.group_generation = generation;
            publication.start_order = start_order;
            publication.substage = .in_gate;
            publication.mask_after = 1;
            var published = pinPoint(.render, generation - 6, .group_pin_publish, .after);
            published.generation = generation;
            try groups.publicationInGate(&deps, publication, published, frame - 64, frame - 64);
            try t.expectEqual(@as(usize, 5), deps.pending_total);
            try t.expect(groups.reads[0].?.publication_bound);
            try t.expectEqualDeep(proof, groups.reads[0].?.collect.?);
            try t.expectEqual(edge_count + 1, log.count);
            try t.expectEqualDeep(v.Dependency{ .before = published, .after = proof.at }, log.values[edge_count]);
            var completion = pinResource(.completion_enqueue);
            completion.group_generation = generation;
            completion.start_order = start_order;
            completion.substage = .after_gate;
            completion.instance_index = instance.index;
            completion.instance_generation = @intCast(instance.generation);
            completion.reservation = reservation;
            completion.queue_after = 1;
            try groups.resource(&deps, completion, null);
            try t.expectEqual(@as(usize, 4), deps.pending_total);
            try t.expect(groups.groups[0].?.retired);
            try t.expect(groups.reads[0] != null);
            try t.expectEqual(edge_count + 1, log.count);
            completion.kind = .group_pin_return;
            completion.mask_before = 1;
            var returned = pinPoint(.render, generation - 6, .group_pin_return, .after);
            returned.generation = generation;
            try groups.resource(&deps, completion, returned);
            try t.expectEqual(@as(usize, 1), deps.pending_total);
            try t.expectEqual(generation, groups.retired[handle.index]);
            for (groups.groups) |entry| try t.expect(entry == null);
            for (groups.reads) |entry| try t.expect(entry == null);
            try t.expectEqual(edge_count + 2, log.count);
            try t.expectEqualDeep(v.Dependency{ .before = returned, .after = read }, log.values[edge_count + 1]);
            try groups.finish();
        }
        try t.expectEqual(@as(usize, 6), deps.high_water);
        try deps.consume(id(1), p(.worker, 1, .worker_running, .before));
        try t.expectEqual(@as(usize, 0), deps.pending_total);
        try deps.finish();
    }
}

test "causal collect proof rejects equal earlier and unvalidated publication frames" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    for ([_]bool{ false, true }) |render_first| for ([_]u64{ 32, 64 }) |frame| {
        var deps = try v.Dependencies.init(8, 100_000, null);
        try groups.initInto(8);
        try preparePinGroup(groups, &deps);
        if (render_first) {
            try publishPinGroup(groups, &deps, 64);
            try returnPinGroup(groups, &deps, 2);
        }
        try beginGroupZero(groups, &deps);
        const result = groups.acquireReturnedZeroWithCollect(&deps, .{ .index = 2, .generation = 7 }, pinPoint(.control, 3, .group_pin_read, .before), groupCollectProof(frame), group_collect_prefix);
        if (render_first) {
            try t.expectError(error.UnrepresentedCut, result);
        } else {
            try t.expect(try result);
            try t.expectError(error.UnrepresentedCut, publishPinGroup(groups, &deps, 64));
        }
        try t.expectError(error.Incomplete, groups.finish());
    };
    var deps = try v.Dependencies.init(8, 100_000, null);
    try groups.initInto(8);
    try preparePinGroup(groups, &deps);
    var publication = pinResource(.group_pin_publish);
    publication.mask_after = 3;
    // Old low-level facts have no validated in-gate frame provenance.
    try groups.resource(&deps, publication, pinPoint(.render, 1, .group_pin_publish, .after));
    try returnPinGroup(groups, &deps, 2);
    try beginGroupZero(groups, &deps);
    try t.expectError(error.UnrepresentedCut, groups.acquireReturnedZeroWithCollect(&deps, .{ .index = 2, .generation = 7 }, pinPoint(.control, 3, .group_pin_read, .before), groupCollectProof(128), group_collect_prefix));
}

test "causal collect proof requires exact Control operation tick and readiness anchor" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    const Mutation = enum { operation, tick, serial, anchor, role, site, occurrence, generation, edge };
    for (std.meta.tags(Mutation)) |mutation| {
        var deps = try v.Dependencies.init(8, 100_000, null);
        try groups.initInto(8);
        try preparePinGroup(groups, &deps);
        try beginGroupZero(groups, &deps);
        var proof = groupCollectProof(128);
        switch (mutation) {
            .operation => proof.at.operation += 1,
            .tick => proof.control_tick += 1,
            .serial => proof.tick_serial += 1,
            .anchor => proof.sequence += 1,
            .role => proof.at.role = .render,
            .site => proof.at.site = .control_accept_frame,
            .occurrence => proof.at.occurrence += 1,
            .generation => proof.at.generation = 1,
            .edge => proof.at.edge = .after,
        }
        try t.expectError(error.InvalidEvidence, groups.acquireReturnedZeroWithCollect(&deps, .{ .index = 2, .generation = 7 }, pinPoint(.control, 3, .group_pin_read, .before), proof, group_collect_prefix));
    }
}

test "causal frozen collect proof cannot be repaired by a later Control frame" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(8, 100_000, null);
    try groups.initInto(8);
    try preparePinGroup(groups, &deps);
    try beginGroupZero(groups, &deps);
    var proof = groupCollectProof(32);
    try t.expect(try groups.acquireReturnedZeroWithCollect(&deps, .{ .index = 2, .generation = 7 }, pinPoint(.control, 3, .group_pin_read, .before), proof, group_collect_prefix));
    proof.frame = 128;
    // Changing the source copy does not replace the saved proof.
    try groups.releaseRefs(&deps, .{ .kind = .group_release, .handle = .{ .index = 2, .generation = 7 }, .parent_attempt = 11, .references = 0 }, 3);
    try groups.desiredPending(&deps, desiredPendingRecord(), 3);
    try groups.beginRelease(&deps, .{ .kind = .group_release, .handle = .{ .index = 2, .generation = 7 }, .bank_generation = 1, .pin_mask = 0 }, 4, 12);
    proof.at.operation = 4;
    proof.control_tick += 1;
    proof.tick_serial += 1;
    proof.sequence += 1;
    var prefix = group_collect_prefix;
    prefix.control_tick += 1;
    prefix.tick_serial += 1;
    prefix.plan_sequence += 1;
    try t.expect(try groups.acquireReturnedZeroWithCollect(&deps, .{ .index = 2, .generation = 7 }, pinPoint(.control, 4, .group_pin_read, .before), proof, prefix));
    try t.expectError(error.UnrepresentedCut, publishPinGroup(groups, &deps, 64));
}

test "causal collect publication rejects wrong substage frame and group generation" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    for (0..3) |mutation| {
        var deps = try v.Dependencies.init(8, 100_000, null);
        try groups.initInto(8);
        try preparePinGroup(groups, &deps);
        var record = pinResource(.group_pin_publish);
        record.mask_after = 3;
        record.substage = if (mutation == 0) .after_gate else .in_gate;
        if (mutation == 2) record.group_generation += 1;
        const result = groups.publicationInGate(&deps, record, pinPoint(.render, 1, .group_pin_publish, .after), if (mutation == 1) 32 else 64, 64);
        try t.expectError(if (mutation == 2) error.UnrepresentedCut else error.InvalidEvidence, result);
    }
}

test "causal collect proof still needs final return and shares the aggregate cap" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(8, 100_000, null);
    try groups.initInto(8);
    try preparePinGroup(groups, &deps);
    try publishPinGroup(groups, &deps, 64);
    try returnPinGroup(groups, &deps, 1);
    try beginGroupZero(groups, &deps);
    try t.expect(try groups.acquireReturnedZeroWithCollect(&deps, .{ .index = 2, .generation = 7 }, pinPoint(.control, 3, .group_pin_read, .before), groupCollectProof(128), group_collect_prefix));
    try t.expectEqual(@as(usize, 3), deps.pending_total);
    try t.expectError(error.MissingAcquisition, groups.finish());
    deps = try v.Dependencies.init(2, 100_000, null);
    try groups.initInto(2);
    try preparePinGroup(groups, &deps);
    try beginGroupZero(groups, &deps);
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectError(error.DependencyCapacity, groups.acquireReturnedZeroWithCollect(&deps, .{ .index = 2, .generation = 7 }, pinPoint(.control, 3, .group_pin_read, .before), groupCollectProof(128), group_collect_prefix));
}

fn desiredPendingRecord() v.format.readiness.Reconciliation {
    return .{
        .kind = .group_desired,
        .handle = .{ .index = 2, .generation = 7 },
        .parent_attempt = 11,
        .instance = .{ .index = 10, .generation = 1 },
        .reservation = 100,
        .start_scheduled = true,
        .desired_active = true,
        .reservation_matches = true,
        .error_code = v.format.observed_drain_pending,
    };
}

test "causal desired early return requires exact prepared release chain" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    const Mutation = enum { none, no_prepare, no_release, no_refs, parent, operation, instance, generation, reservation, ordinal };
    for (std.meta.tags(Mutation)) |mutation| {
        var deps = try v.Dependencies.init(8, 100_000, null);
        try groups.initInto(8);
        if (mutation != .no_prepare) try preparePinGroup(groups, &deps);
        if (mutation != .no_prepare and mutation != .no_release) {
            try groups.beginRelease(&deps, .{ .kind = .group_release, .handle = .{ .index = 2, .generation = 7 }, .bank_generation = 1, .pin_mask = 0 }, 3, 11);
            try t.expectEqual(@as(usize, 2), deps.pending_total);
            if (mutation != .no_refs) try groups.releaseRefs(&deps, .{ .kind = .group_release, .handle = .{ .index = 2, .generation = 7 }, .parent_attempt = 11, .references = 0 }, 3);
        }
        var record = desiredPendingRecord();
        var operation: u64 = 3;
        switch (mutation) {
            .parent => record.parent_attempt = 12,
            .operation => operation = 4,
            .instance => record.instance.index = 11,
            .generation => record.instance.generation = 2,
            .reservation => record.reservation = 101,
            .ordinal => record.ordinal = 1,
            else => {},
        }
        switch (mutation) {
            .none => {
                try groups.desiredPending(&deps, record, operation);
                try t.expectEqual(@as(usize, 1), deps.pending_total);
                // Resolving a failed attempt does not retire its group.
                try t.expectError(error.MissingPublication, groups.finish());
            },
            .no_prepare, .ordinal => try t.expectError(error.UnrepresentedCut, groups.desiredPending(&deps, record, operation)),
            .no_release => try t.expectError(error.MissingAcquisition, groups.desiredPending(&deps, record, operation)),
            .no_refs, .parent, .operation => try t.expectError(error.InvalidEvidence, groups.desiredPending(&deps, record, operation)),
            .instance, .generation, .reservation => try t.expectError(error.StaleIdentity, groups.desiredPending(&deps, record, operation)),
        }
    }
}

test "causal desired release attempt shares the aggregate pending cap" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(1, 100_000, null);
    try groups.initInto(1);
    try preparePinGroup(groups, &deps);
    try t.expectError(error.DependencyCapacity, groups.beginRelease(&deps, .{ .kind = .group_release, .handle = .{ .index = 2, .generation = 7 }, .bank_generation = 1, .pin_mask = 0 }, 3, 11));
    try t.expectError(error.Incomplete, groups.finish());
}

test "causal validator binds desired booleans but retains the unsupported zero pin cut" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    const DesiredChecks = struct {
        values: [3]v.Check = undefined,
        count: usize = 0,
        fn emit(raw: *anyopaque, check: v.Check) error{DependencyCapacity}!void {
            switch (check.point.site) {
                .group_desired_active, .group_desired_start, .group_desired_reservation => {},
                else => return,
            }
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.count == self.values.len) return error.DependencyCapacity;
            self.values[self.count] = check;
            self.count += 1;
        }
    };
    var checks: DesiredChecks = .{};
    try validator.setCheckSink(.{ .context = &checks, .emit = DesiredChecks.emit });
    var fixture: FailedTickFixture = .{ .validator = validator, .header = header };
    try fixture.start(true);
    try fixture.readiness(.{ .reconciliation = .{ .kind = .instance_prepare, .handle = .{ .index = 0, .generation = 1 }, .instance = .{ .index = 3, .generation = 2 }, .reservation = 17, .returned = true } });
    try fixture.readiness(.{ .reconciliation = .{ .kind = .group_prepare, .handle = .{ .index = 0, .generation = 1 }, .bank_generation = header.identity.generation, .voice_count = 1, .returned = true } });
    try fixture.readiness(.{ .reconciliation = .{ .kind = .group_release, .handle = .{ .index = 0, .generation = 1 }, .bank_generation = header.identity.generation, .pin_mask = 0 } });
    const release_attempt = fixture.attempt;
    try fixture.readiness(.{ .reconciliation = .{ .kind = .group_release, .handle = .{ .index = 0, .generation = 1 }, .parent_attempt = release_attempt, .references = 0 } });
    var record = desiredPendingRecord();
    record.handle = .{ .index = 0, .generation = 1 };
    record.instance = .{ .index = 3, .generation = 2 };
    record.reservation = 17;
    record.parent_attempt = release_attempt;
    try fixture.readiness(.{ .reconciliation = record });
    try t.expectEqual(@as(usize, 3), checks.count);
    const sites = [_]v.Site{ .group_desired_active, .group_desired_start, .group_desired_reservation };
    for (checks.values, sites) |check, site| {
        var expected = p(.control, 1, site, .after);
        expected.index = if (site == .group_desired_start) 0 else 3;
        expected.generation = if (site == .group_desired_start) 1 else 2;
        try t.expect(std.meta.eql(v.Check{ .point = expected, .value = 1 }, check));
    }
    try t.expectEqual(@as(u64, 1), validator.unsupported_cuts);
    try t.expectError(error.MissingPublication, validator.group_pins.finish());
}

test "causal pending stream close proves its queued owner and real Service scope" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    const CloseChecks = struct {
        values: [3]v.Check = undefined,
        count: usize = 0,
        fn emit(raw: *anyopaque, check: v.Check) error{DependencyCapacity}!void {
            switch (check.point.site) {
                .stream_close_claim, .stream_close_pending, .stream_close_idle => {},
                else => return,
            }
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.count == self.values.len) return error.DependencyCapacity;
            self.values[self.count] = check;
            self.count += 1;
        }
    };
    for ([_]u16{ 0, 1 }) |slot_index| {
        try validator.initInto(header, header.limits);
        var checks: CloseChecks = .{};
        try validator.setCheckSink(.{ .context = &checks, .emit = CloseChecks.emit });
        var fixture: FailedTickFixture = .{ .validator = validator, .header = header, .close_scope_parent = 3 };
        try fixture.start(true);
        try fixture.readiness(.{ .supply = .{
            .kind = .request,
            .reached = v.format.readiness.observation.bit(.request_cancel) | v.format.readiness.observation.bit(.request_stopped) | v.format.readiness.observation.bit(.request_failed) | v.format.readiness.observation.bit(.request_pending) | v.format.readiness.observation.bit(.request_ordinal),
            .job_slot = slot_index,
            .descriptor = .{ .job = 1, .asset = 1, .generation = header.identity.generation, .transport_epoch = header.bindings.readiness_manifest.transport_epoch, .operation = .decode, .group = 1, .layer = 1, .loop_epoch = 0, .target_cursor = 0, .realize_frame = 0 },
            .count = 16,
            .result_job = 1,
        } });
        // collectWindows publishes its real parent before cancel and close.
        try fixture.readiness(.{ .stream_lifecycle = .{ .window = .{
            .handle = .{ .index = 0, .generation = 1 },
            .runtime_generation = header.identity.generation,
            .request_id = 1,
            .window_index = 0,
            .retiring = true,
            .invokes_cancel = true,
        } } });
        const parent_attempt = fixture.attempt;
        try t.expectEqual(@as(u64, 3), parent_attempt);
        try fixture.readiness(.{ .stream_lifecycle = .{ .cancel = .{
            .parent_attempt = parent_attempt,
            .handle = .{ .index = 0, .generation = 1 },
            .validation = .{ .index_in_bounds = true, .occupied = true, .generation = 1 },
            .cancel_published = true,
            .replay_readiness_cleared = true,
        } } });
        try fixture.readiness(.{ .stream_lifecycle = .{ .close = .{
            .parent_attempt = parent_attempt,
            .handle = .{ .index = 0, .generation = 1 },
            .worker_busy = false,
            .validation = .{ .index_in_bounds = true, .occupied = true, .generation = 1 },
            .pending_job_reached = true,
            .pending_job = slot_index,
            .worker_idle_published = true,
            .error_code = v.format.observed_drain_pending,
        } } });
        try t.expectEqual(@as(usize, 3), checks.count);
        const sites = [_]v.Site{ .stream_close_claim, .stream_close_pending, .stream_close_idle };
        for (checks.values, sites) |check, site| {
            var expected = p(.control, 1, site, .after);
            expected.generation = 1;
            try t.expect(std.meta.eql(v.Check{ .point = expected, .value = if (site == .stream_close_pending) @as(u64, slot_index) + 1 else 0 }, check));
        }
        try t.expectEqual(@as(u64, 0), validator.unsupported_cuts);
    }
}

test "causal desired checkpoints preserve actual short circuit occurrences" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    const DesiredChecks = struct {
        values: [3]v.Check = undefined,
        count: usize = 0,
        fn emit(raw: *anyopaque, check: v.Check) error{DependencyCapacity}!void {
            switch (check.point.site) {
                .group_desired_active, .group_desired_start, .group_desired_reservation => {},
                else => return,
            }
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.count == self.values.len) return error.DependencyCapacity;
            self.values[self.count] = check;
            self.count += 1;
        }
    };
    // Each rejected lifecycle poisons its Validator. Independent fixtures keep
    // every actual short-circuit comparator visible without feeding a failure.
    for (0..3) |branch| {
        try validator.initInto(header, header.limits);
        var checks: DesiredChecks = .{};
        try validator.setCheckSink(.{ .context = &checks, .emit = DesiredChecks.emit });
        var fixture: FailedTickFixture = .{ .validator = validator, .header = header };
        try fixture.start(true);
        var record = desiredPendingRecord();
        record.error_code = 0;
        record.start_scheduled = branch != 0;
        record.desired_active = if (branch == 0) null else branch == 2;
        record.reservation_matches = if (branch == 2) false else null;
        const expected_error = if (branch == 1) error.MissingAcquisition else error.UnrepresentedCut;
        try t.expectError(expected_error, fixture.readiness(.{ .reconciliation = record }));
        try t.expect(validator.failed);
        try t.expectEqual(branch + 1, checks.count);
        const sites = [_]v.Site{ .group_desired_active, .group_desired_start, .group_desired_reservation };
        const values = [_]u64{ @intFromBool(branch == 2), @intFromBool(branch != 0), 0 };
        const first: usize = if (branch == 0) 1 else 0;
        const end: usize = if (branch == 2) 3 else 2;
        for (checks.values[0..checks.count], sites[first..end], values[first..end]) |check, site, value| {
            var expected = p(.control, 1, site, .after);
            expected.index = if (site == .group_desired_start) 2 else 10;
            expected.generation = if (site == .group_desired_start) 7 else 1;
            try t.expect(std.meta.eql(v.Check{ .point = expected, .value = value }, check));
        }
        // Comparator coverage does not admit an unproved lifecycle outcome.
        try t.expectEqual(@as(u64, 0), validator.unsupported_cuts);
    }
    // Inconsistent short-circuit fields also need a fresh, unfailed fixture.
    try validator.initInto(header, header.limits);
    var fixture: FailedTickFixture = .{ .validator = validator, .header = header };
    try fixture.start(true);
    var record = desiredPendingRecord();
    record.error_code = 0;
    record.start_scheduled = false;
    try t.expectError(error.InvalidEvidence, fixture.readiness(.{ .reconciliation = record }));
}

test "causal validator binds nonzero pin DrainPending to the actual group read" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    var edges: Log = .{};
    try validator.setDependencySink(edges.sink());
    const PinCheck = struct {
        value: ?v.Check = null,
        fn emit(raw: *anyopaque, check: v.Check) error{DependencyCapacity}!void {
            if (check.point.site != .group_pin_read) return;
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.value != null) return error.DependencyCapacity;
            self.value = check;
        }
    };
    var check: PinCheck = .{};
    try validator.setCheckSink(.{ .context = &check, .emit = PinCheck.emit });
    var fixture: FailedTickFixture = .{ .validator = validator, .header = header };
    try fixture.start(true);
    for (0..2) |ordinal| try fixture.readiness(.{ .reconciliation = .{
        .kind = .instance_prepare,
        .handle = .{ .index = 0, .generation = 1 },
        .instance = .{ .index = @intCast(ordinal), .generation = 1 },
        .reservation = ordinal + 1,
        .ordinal = @intCast(ordinal),
        .returned = true,
    } });
    try fixture.readiness(.{ .reconciliation = .{ .kind = .group_prepare, .handle = .{ .index = 0, .generation = 1 }, .bank_generation = header.identity.generation, .voice_count = 2, .returned = true } });
    try fixture.readiness(.{ .reconciliation = .{ .kind = .group_release, .handle = .{ .index = 0, .generation = 1 }, .bank_generation = header.identity.generation, .pin_mask = 3, .error_code = v.format.observed_drain_pending } });
    var expected = p(.control, 1, .group_pin_read, .after);
    expected.generation = 1;
    try t.expect(std.meta.eql(v.Check{ .point = expected, .value = 3 }, check.value.?));
    try t.expectEqual(@as(u64, 0), validator.unsupported_cuts);

    // The Render lane can arrive after its dependent Control observation.
    const key: v.format.OperationKey = .{ .role = .render, .ordinal = 1 };
    try validator.feed(.{ .begin = .{ .key = key, .args = .{ .render = .{ .frames = 32, .channels = 2 } } } });
    try validator.feed(.{ .end = .{ .key = key, .result = .{ .rendered = .{ .frame_begin = 0, .frame_end = 32, .call_sequence_begin = 0, .call_sequence_end = 2, .completed = true } } } });
    try validator.feed(.{ .pcm = .{ .key = key, .frames = 32, .channels = 2, .digest = @splat(1) } });
    try fixture.renderEvent(.{ .call_begin = .{ .requested_frames = 32, .channels = 2, .valid = true } }, 0);
    try fixture.renderEvent(.{ .gate_begin = .live }, 0);
    try fixture.renderEvent(.{ .resource = .{ .kind = .group_pin_publish, .substage = .in_gate, .group_index = 0, .group_generation = 1, .bank_generation = header.identity.generation, .context = header.identity.context, .start_order = 1, .mask_after = 3 } }, 0);
    var publication = p(.render, 1, .group_pin_publish, .after);
    publication.generation = 1;
    expected.edge = .before;
    var found = false;
    for (edges.values[0..edges.count]) |edge| found = found or std.meta.eql(edge, v.Dependency{ .before = publication, .after = expected });
    try t.expect(found);
    try t.expectEqual(@as(u64, 0), validator.unsupported_cuts);
    // A proved blocked release is not a final group ownership return.
    try t.expectError(error.MissingAcquisition, validator.group_pins.finish());
}

fn renderZeroPinGroup(fixture: *FailedTickFixture) !void {
    const key: v.format.OperationKey = .{ .role = .render, .ordinal = 1 };
    try fixture.validator.feed(.{ .begin = .{ .key = key, .args = .{ .render = .{ .frames = 32, .channels = 2 } } } });
    try fixture.validator.feed(.{ .end = .{ .key = key, .result = .{ .rendered = .{ .frame_begin = 0, .frame_end = 32, .call_sequence_begin = 0, .call_sequence_end = 2, .completed = true } } } });
    try fixture.validator.feed(.{ .pcm = .{ .key = key, .frames = 32, .channels = 2, .digest = @splat(1) } });
    try fixture.renderEvent(.{ .call_begin = .{ .requested_frames = 32, .channels = 2, .valid = true } }, 0);
    try fixture.renderEvent(.{ .gate_begin = .live }, 0);
    const publication: v.format.render.ResourceEvent = .{ .kind = .group_pin_publish, .substage = .in_gate, .group_index = 0, .group_generation = 1, .bank_generation = fixture.header.identity.generation, .context = fixture.header.identity.context, .start_order = 1, .mask_after = 1 };
    try fixture.renderEvent(.{ .resource = publication }, 0);
    try fixture.renderEvent(.{ .frontier = .{ .value = 0 } }, 0);
    const capacity = @import("bugu_audio").runtime.scheduler.block_capacity;
    for (0..capacity / 4) |chunk_index| {
        var chunk: @FieldType(v.format.render.Payload, "scan_chunk") = .{};
        for (&chunk.reads, 0..) |*read, offset| read.slot_index = @intCast(chunk_index * 4 + offset);
        try fixture.renderEvent(.{ .scan_chunk = chunk }, 0);
    }
    try fixture.renderEvent(.{ .gate_end = 32 }, 0);
    var completion: v.format.render.ResourceEvent = .{ .kind = .completion_enqueue, .substage = .after_gate, .group_index = 0, .group_generation = 1, .bank_generation = fixture.header.identity.generation, .context = fixture.header.identity.context, .start_order = 1, .instance_index = 3, .instance_generation = 2, .reservation = 17, .queue_after = 1 };
    try fixture.renderEvent(.{ .resource = completion }, 32);
    completion.kind = .group_pin_return;
    completion.mask_before = 1;
    try fixture.renderEvent(.{ .resource = completion }, 32);
    try fixture.renderEvent(.{ .call_end = .{ .frame_end = 32, .completed = true, .error_code = 0 } }, 32);
    try fixture.validator.feed(.{ .stream_consumed_call_end = .{ .key = key, .ranges = 0, .publications = 0 } });
}
fn prepareZeroPinGroup(fixture: *FailedTickFixture) !void {
    try fixture.readiness(.{ .reconciliation = .{ .kind = .instance_prepare, .handle = .{ .index = 0, .generation = 1 }, .instance = .{ .index = 3, .generation = 2 }, .reservation = 17, .returned = true } });
    try fixture.readiness(.{ .reconciliation = .{ .kind = .group_prepare, .handle = .{ .index = 0, .generation = 1 }, .bank_generation = fixture.header.identity.generation, .voice_count = 1, .returned = true } });
}
fn releaseZeroPinGroup(fixture: *FailedTickFixture) !void {
    try fixture.readiness(.{ .reconciliation = .{ .kind = .group_release, .handle = .{ .index = 0, .generation = 1 }, .bank_generation = fixture.header.identity.generation, .pin_mask = 0 } });
    const attempt = fixture.attempt;
    try fixture.readiness(.{ .reconciliation = .{ .kind = .group_release, .handle = .{ .index = 0, .generation = 1 }, .parent_attempt = attempt, .references = 0 } });
    var desired = desiredPendingRecord();
    desired.handle = .{ .index = 0, .generation = 1 };
    desired.instance = .{ .index = 3, .generation = 2 };
    desired.reservation = 17;
    desired.parent_attempt = attempt;
    try fixture.readiness(.{ .reconciliation = desired });
}

test "causal validator uses actual collect frame while accepted metadata cannot prove zero" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    for ([_]bool{ false, true }) |render_first| for ([_]bool{ false, true }) |has_collect| {
        try validator.initInto(header, header.limits);
        var edges: Log = .{};
        try validator.setDependencySink(edges.sink());
        var fixture: FailedTickFixture = .{ .validator = validator, .header = header, .collect_frame = if (has_collect) 32 else null, .accepted_frame = 32 };
        if (render_first) try renderZeroPinGroup(&fixture);
        try fixture.start(true);
        try prepareZeroPinGroup(&fixture);
        try releaseZeroPinGroup(&fixture);
        if (!render_first) try renderZeroPinGroup(&fixture);
        try t.expectEqual(@as(u64, if (has_collect) 0 else 1), validator.unsupported_cuts);
        var publication_to_collect: usize = 0;
        var final_return_to_read: usize = 0;
        var frame_to_collect: usize = 0;
        for (edges.values[0..edges.count]) |edge| {
            if (edge.before.site == .group_pin_publish and edge.after.site == .control_collect_frame) publication_to_collect += 1;
            if (edge.before.site == .group_pin_return and edge.after.site == .group_pin_read) final_return_to_read += 1;
            if (edge.before.site == .render_frame and edge.after.site == .control_collect_frame) frame_to_collect += 1;
        }
        const expected: usize = if (has_collect) 1 else 0;
        try t.expectEqual(expected, publication_to_collect);
        try t.expectEqual(expected, final_return_to_read);
        try t.expectEqual(expected, frame_to_collect);
        try validator.render_frames.close(&validator.dependencies, 32);
        try validator.render_frames.finish();
    };
}

test "causal validator queues group zero until its actual frontier anchor arrives" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    for ([_]bool{ false, true }) |render_first| {
        try validator.initInto(header, header.limits);
        var edges: Log = .{};
        try validator.setDependencySink(edges.sink());
        var fixture: FailedTickFixture = .{ .validator = validator, .header = header, .collect_frame = 32, .accepted_frame = 32 };
        if (render_first) try renderZeroPinGroup(&fixture);
        const key: v.format.OperationKey = .{ .role = .control, .ordinal = 1 };
        try validator.feed(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
        try validator.feed(.{ .end = .{ .key = key, .result = .{ .tick_failed = .{ .failure = .invalid_state, .control_tick = 1, .frontier_tick_serial = 1 } } } });
        try fixture.frontier(.tick_open);
        try fixture.acceptance(false);
        try fixture.readiness(.{ .tick_open = {} });
        const checks_before_queue = validator.checks;
        // Save the real producer prefix, then deliver that readiness FIFO
        // before either the collect load or its later accept-frame anchor.
        fixture.plan_anchor = 3;
        try fixture.readiness(.{ .stream_lifecycle = .{ .open = .{
            .asset_generation = header.identity.generation,
            .transport_epoch = header.bindings.readiness_manifest.transport_epoch,
            .group = 1,
            .layer = 1,
            .start_cursor = 0,
            .loop_epoch = 0,
            .selected_index = 0,
            .result = .{ .index = 0, .generation = 1 },
        } } });
        try prepareZeroPinGroup(&fixture);
        try releaseZeroPinGroup(&fixture);
        try t.expectEqual(@as(usize, 6), validator.pending_count);
        try t.expectEqual(@as(u64, 1), validator.semantic_sequences[2]);
        try t.expectEqual(checks_before_queue, validator.checks);
        try fixture.frontier(.collect_frame);
        try t.expectEqual(@as(usize, 6), validator.pending_count);
        try t.expectEqual(@as(u64, 1), validator.semantic_sequences[2]);
        try t.expectEqual(checks_before_queue + 1, validator.checks);
        try fixture.frontier(.accept_frame);
        try t.expectEqual(@as(usize, 0), validator.pending_count);
        try t.expectEqual(fixture.ready_sequence, validator.semantic_sequences[2]);
        try t.expectEqual(@as(u64, 0), validator.unsupported_cuts);
        if (!render_first) {
            const pending = validator.group_pins.reads[0].?;
            try t.expectEqualDeep(v.CollectFrameProof{ .frame = 32, .at = p(.control, 1, .control_collect_frame, .before), .control_tick = 1, .tick_serial = 1, .sequence = 2 }, pending.collect.?);
            try t.expect(!pending.publication_bound);
            try renderZeroPinGroup(&fixture);
        }
        var publication = p(.render, 1, .group_pin_publish, .after);
        publication.generation = 1;
        var returned = p(.render, 1, .group_pin_return, .after);
        returned.generation = 1;
        var read = p(.control, 1, .group_pin_read, .before);
        read.generation = 1;
        const collect = p(.control, 1, .control_collect_frame, .before);
        const expected = [_]v.Dependency{
            .{ .before = publication, .after = collect },
            .{ .before = returned, .after = read },
            .{ .before = p(.render, 1, .render_frame, .after), .after = collect },
        };
        var counts: [expected.len]usize = @splat(0);
        for (edges.values[0..edges.count]) |edge| for (expected, 0..) |dependency, i| {
            if (std.meta.eql(edge, dependency)) counts[i] += 1;
        };
        for (counts) |count| try t.expectEqual(@as(usize, 1), count);
        for (validator.group_pins.reads) |entry| try t.expect(entry == null);
        // The actual frame Prefix remains an independent obligation; terminal
        // closure proves its upper bound without substituting accepted metadata.
        try validator.render_frames.close(&validator.dependencies, 32);
        try validator.render_frames.finish();
    }
}

test "causal validator collect proof rejects old anchors duplicate loads and unproduced values" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    var fixture: FailedTickFixture = .{ .validator = validator, .header = header, .collect_frame = 32, .accepted_frame = 32 };
    try fixture.start(true);
    try prepareZeroPinGroup(&fixture);
    // The frontier collect has been processed, but was not in this saved
    // readiness prefix. Processing order cannot turn it into prior evidence.
    fixture.plan_anchor = 1;
    try t.expectError(error.InvalidEvidence, releaseZeroPinGroup(&fixture));
    try validator.initInto(header, header.limits);
    fixture = .{ .validator = validator, .header = header, .collect_frame = 32 };
    try fixture.start(true);
    try t.expectError(error.InvalidEvidence, fixture.frontier(.collect_frame));
    try validator.initInto(header, header.limits);
    fixture = .{ .validator = validator, .header = header, .collect_frame = 64, .accepted_frame = 32 };
    try fixture.start(true);
    try prepareZeroPinGroup(&fixture);
    try releaseZeroPinGroup(&fixture);
    try renderZeroPinGroup(&fixture);
    // Numeric inequality alone is insufficient: this actual value never had
    // a frame publication, so the independently retained Prefix must reject.
    try t.expectError(error.MissingPublication, validator.render_frames.close(&validator.dependencies, 32));
}

test "causal Worker running cut has true lower and upper edges" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 4096, log.sink());
    var cuts = try v.JobCuts.init(8);
    try cuts.acquire(&deps, 2, 11, .running, p(.control, 2, .acceptance_scan, .before));
    try cuts.publish(&deps, 2, 11, .queued, p(.control, 1, .job_queued, .after));
    try cuts.publish(&deps, 2, 11, .running, p(.worker, 1, .worker_running, .after));
    try cuts.publish(&deps, 2, 11, .completed, p(.worker, 1, .worker_completed, .after));
    try cuts.publish(&deps, 2, 11, .free, p(.control, 3, .job_free, .after));
    try cuts.finish(&deps);
    try t.expectEqual(@as(usize, 2), log.count);
    try t.expectEqual(v.Site.worker_running, log.values[0].before.site);
    try t.expectEqual(v.Site.worker_completed, log.values[1].after.site);
}

test "causal initial free Worker load is bounded by the first queued release" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 4096, log.sink());
    var cuts = try v.JobCuts.init(8);
    try cuts.acquire(&deps, 2, 0, .free, p(.worker, 1, .worker_scan, .before));
    try cuts.publish(&deps, 2, 11, .queued, p(.control, 1, .job_queued, .after));
    try cuts.publish(&deps, 2, 11, .running, p(.worker, 2, .worker_running, .after));
    try cuts.publish(&deps, 2, 11, .completed, p(.worker, 2, .worker_completed, .after));
    try cuts.publish(&deps, 2, 11, .free, p(.control, 2, .job_free, .after));
    try cuts.finish(&deps);
    try t.expectEqual(@as(usize, 1), log.count);
    try t.expectEqual(v.Site.worker_scan, log.values[0].before.site);
    try t.expectEqual(v.Site.job_queued, log.values[0].after.site);
}

test "causal JobCuts coalesces only proved lower reads and retains every lower edge" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(2, 100_000, log.sink());
    var cuts = try v.JobCuts.init(2);
    const lower = p(.control, 1, .job_queued, .after);
    const upper = p(.worker, 3, .worker_running, .after);
    var repeated = p(.worker, 2, .worker_scan, .before);
    repeated.occurrence = 2;
    const reads = [_]v.Point{ p(.worker, 1, .worker_scan, .before), p(.worker, 2, .worker_scan, .before), repeated };
    try cuts.publish(&deps, 0, 1, .queued, lower);
    for (reads, 0..) |read, index| {
        try cuts.acquire(&deps, 0, 1, .queued, read);
        try t.expectEqual(@as(usize, 2), deps.pending_total);
        try t.expectEqual(index + 1, log.count);
        try t.expect(std.meta.eql(lower, log.values[index].before));
        try t.expect(std.meta.eql(read, log.values[index].after));
    }
    try cuts.publish(&deps, 0, 1, .running, upper);
    var after_last = repeated;
    after_last.edge = .after;
    var before_upper = upper;
    before_upper.edge = .before;
    try t.expectEqual(@as(usize, 4), log.count);
    try t.expect(std.meta.eql(v.Dependency{ .before = after_last, .after = before_upper }, log.values[3]));
    try cuts.publish(&deps, 0, 1, .completed, p(.worker, 3, .worker_completed, .after));
    try cuts.publish(&deps, 0, 1, .free, p(.control, 2, .job_free, .after));
    try cuts.finish(&deps);
    try deps.finish();
    try t.expectEqual(@as(usize, 2), deps.high_water);
}

test "causal JobCuts retains unmatched predecessor for same-role future publication check" {
    var deps = try v.Dependencies.init(3, 100_000, null);
    var cuts = try v.JobCuts.init(3);
    try cuts.acquire(&deps, 0, 1, .queued, p(.control, 1, .acceptance_scan, .before));
    try cuts.acquire(&deps, 0, 1, .queued, p(.control, 3, .acceptance_scan, .before));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectError(error.FutureReference, cuts.publish(&deps, 0, 1, .queued, p(.control, 2, .job_queued, .after)));
}

test "causal JobCuts acquisition resolves only the new read until actual publication" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(3, 100_000, log.sink());
    var cuts = try v.JobCuts.init(3);
    const waiting = p(.control, 2, .acceptance_scan, .before);
    try cuts.acquire(&deps, 0, 1, .running, waiting);
    const predecessor = cuts.reads[0].?;
    const work_before = deps.work;
    var other = p(.worker, 1, .worker_scan, .before);
    other.index = 1;
    try cuts.acquire(&deps, 1, 0, .free, other);
    // One real resolution is charged; no unchanged predecessor is rescanned.
    try t.expectEqual(work_before + 1, deps.work);
    try t.expect(std.meta.eql(predecessor, cuts.reads[0].?));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectEqual(@as(usize, 0), log.count);
    try cuts.publish(&deps, 0, 1, .queued, p(.control, 1, .job_queued, .after));
    try t.expect(std.meta.eql(predecessor, cuts.reads[0].?));
    const running = p(.worker, 1, .worker_running, .after);
    try cuts.publish(&deps, 0, 1, .running, running);
    try t.expect(cuts.reads[0].?.lower and !cuts.reads[0].?.upper);
    try t.expectEqual(@as(usize, 1), log.count);
    try t.expect(std.meta.eql(v.Dependency{ .before = running, .after = waiting }, log.values[0]));
    const completed = p(.worker, 2, .worker_completed, .after);
    try cuts.publish(&deps, 0, 1, .completed, completed);
    try t.expect(cuts.reads[0] == null);
    try t.expect(cuts.reads[1] != null);
    var after_waiting = waiting;
    after_waiting.edge = .after;
    var before_completed = completed;
    before_completed.edge = .before;
    try t.expectEqual(@as(usize, 2), log.count);
    try t.expect(std.meta.eql(v.Dependency{ .before = after_waiting, .after = before_completed }, log.values[1]));
    try cuts.publish(&deps, 0, 1, .free, p(.control, 3, .job_free, .after));
    try cuts.finish(&deps);
    try deps.finish();
}

fn ownerPoint(role: v.format.Role, operation: u64, site: v.Site, index: u16, generation: u64) v.Point {
    var at = p(role, operation, site, .after);
    at.index = index;
    at.generation = generation;
    return at;
}
fn ownerRead(operation: u64) v.Point {
    var at = ownerPoint(.control, operation, .stream_close_pending, 1, 4);
    at.edge = .before;
    return at;
}
fn queuedOwner(cuts: *v.JobCuts, deps: *v.Dependencies) !void {
    try cuts.publishQueued(deps, 2, 11, .{ .index = 1, .generation = 4 }, .{ .operation = 1, .attempt = 4, .acceptance_sequence = 1 }, ownerPoint(.control, 1, .job_queued, 2, 11));
}
fn workedOwner(cuts: *v.JobCuts, deps: *v.Dependencies) !void {
    try cuts.publish(deps, 2, 11, .running, ownerPoint(.worker, 1, .worker_running, 2, 11));
    try cuts.publish(deps, 2, 11, .completed, ownerPoint(.worker, 1, .worker_completed, 2, 11));
}

test "causal pending owner cut tolerates an acceptance lane arriving first" {
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    const Arrival = enum { close_first, free_first, request_last };
    for (std.meta.tags(Arrival)) |arrival| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(8, 100_000, log.sink());
        try cuts.initInto(8);
        if (arrival != .request_last) try queuedOwner(cuts, &deps);
        try workedOwner(cuts, &deps);
        if (arrival != .close_first) try cuts.publishFree(&deps, 2, 11, .{ .index = 1, .generation = 4 }, .{ .operation = 2, .acceptance_sequence = 11 }, ownerPoint(.control, 2, .job_free, 2, 11));
        if (arrival == .request_last) try queuedOwner(cuts, &deps);
        try cuts.acquirePendingOwner(&deps, 2, .{ .index = 1, .generation = 4 }, .{ .operation = 2, .attempt = 7, .acceptance_sequence = 10 }, ownerRead(2));
        if (arrival == .close_first) try cuts.publishFree(&deps, 2, 11, .{ .index = 1, .generation = 4 }, .{ .operation = 2, .acceptance_sequence = 11 }, ownerPoint(.control, 2, .job_free, 2, 11));
        try t.expectEqual(@as(usize, 2), log.count);
        try t.expect(std.meta.eql(v.Dependency{ .before = ownerPoint(.control, 1, .job_queued, 2, 11), .after = ownerRead(2) }, log.values[0]));
        var after = ownerRead(2);
        after.edge = .after;
        var before = ownerPoint(.control, 2, .job_free, 2, 11);
        before.edge = .before;
        try t.expect(std.meta.eql(v.Dependency{ .before = after, .after = before }, log.values[1]));
        // All four state transitions are present, but a late readiness lane
        // can still reference this owner until its actual binding closes.
        try t.expectEqual(@as(usize, 1), deps.pending_total);
        try cuts.closeOwnerBinding(&deps, 1);
        try t.expectEqual(@as(usize, 1), deps.pending_total);
        try t.expectError(error.MissingAcquisition, cuts.finish(&deps));
        try cuts.closeOwnerBinding(&deps, 2);
        try cuts.finish(&deps);
        try deps.finish();
    }
}

test "causal pending owner rejects future requests stale streams and freed intervals" {
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    const Mutation = enum { wrong_slot, wrong_stream, generation, future_operation, future_attempt, after_free };
    for (std.meta.tags(Mutation)) |mutation| {
        var deps = try v.Dependencies.init(8, 100_000, null);
        try cuts.initInto(8);
        if (mutation == .future_operation) {
            try cuts.publishQueued(&deps, 2, 11, .{ .index = 1, .generation = 4 }, .{ .operation = 3, .attempt = 4, .acceptance_sequence = 1 }, ownerPoint(.control, 3, .job_queued, 2, 11));
        } else try queuedOwner(cuts, &deps);
        var handle: v.format.readiness.observation.Handle = .{ .index = 1, .generation = 4 };
        var index: u16 = 2;
        var observed: v.JobOwnerPosition = .{ .operation = 2, .attempt = 7, .acceptance_sequence = 10 };
        switch (mutation) {
            .wrong_slot => index = 3,
            .wrong_stream => handle.index = 2,
            .generation => handle.generation = 5,
            .future_operation => {},
            .future_attempt => {
                observed.operation = 1;
                observed.attempt = 4;
            },
            .after_free => try cuts.publishFree(&deps, 2, 11, handle, .{ .operation = 2, .acceptance_sequence = 10 }, ownerPoint(.control, 2, .job_free, 2, 11)),
        }
        var at = ownerRead(observed.operation);
        at.index = handle.index;
        at.generation = handle.generation;
        try t.expectError(error.MissingPublication, cuts.acquirePendingOwner(&deps, index, handle, observed, at));
    }
    var deps = try v.Dependencies.init(8, 100_000, null);
    try cuts.initInto(8);
    try queuedOwner(cuts, &deps);
    try t.expectError(error.StaleIdentity, cuts.publishFree(&deps, 2, 11, .{ .index = 1, .generation = 5 }, .{ .operation = 2, .acceptance_sequence = 10 }, ownerPoint(.control, 2, .job_free, 2, 11)));
}

test "causal pending owner keeps its upper obligation until actual free" {
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    for ([_]u64{ 2, 3 }) |free_operation| {
        var deps = try v.Dependencies.init(8, 100_000, null);
        try cuts.initInto(8);
        try queuedOwner(cuts, &deps);
        try cuts.acquirePendingOwner(&deps, 2, .{ .index = 1, .generation = 4 }, .{ .operation = 3, .attempt = 7, .acceptance_sequence = 10 }, ownerRead(3));
        try t.expectError(error.MissingPublication, cuts.finish(&deps));
        try t.expectError(error.StaleReference, cuts.publishFree(&deps, 2, 11, .{ .index = 1, .generation = 4 }, .{ .operation = free_operation, .acceptance_sequence = 10 }, ownerPoint(.control, free_operation, .job_free, 2, 11)));
    }
}

test "causal held old owner coexists with a reused job slot and stream generation" {
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 100_000, log.sink());
    try cuts.initInto(8);
    try queuedOwner(cuts, &deps);
    try workedOwner(cuts, &deps);
    try cuts.publishFree(&deps, 2, 11, .{ .index = 1, .generation = 4 }, .{ .operation = 2, .acceptance_sequence = 11 }, ownerPoint(.control, 2, .job_free, 2, 11));
    try cuts.publishQueued(&deps, 2, 12, .{ .index = 1, .generation = 5 }, .{ .operation = 3, .attempt = 1, .acceptance_sequence = 12 }, ownerPoint(.control, 3, .job_queued, 2, 12));
    try cuts.publish(&deps, 2, 12, .running, ownerPoint(.worker, 2, .worker_running, 2, 12));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try cuts.acquirePendingOwner(&deps, 2, .{ .index = 1, .generation = 4 }, .{ .operation = 2, .attempt = 7, .acceptance_sequence = 10 }, ownerRead(2));
    try t.expectEqual(@as(usize, 3), deps.high_water);
    try cuts.closeOwnerBinding(&deps, 2);
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try t.expectEqual(@as(u64, 11), cuts.retired[2]);
    try cuts.publish(&deps, 2, 12, .completed, ownerPoint(.worker, 2, .worker_completed, 2, 12));
    try cuts.publishFree(&deps, 2, 12, .{ .index = 1, .generation = 5 }, .{ .operation = 4, .acceptance_sequence = 20 }, ownerPoint(.control, 4, .job_free, 2, 12));
    try cuts.closeOwnerBinding(&deps, 4);
    try cuts.finish(&deps);
    try deps.finish();
}

test "causal ownership holds and repeated close reads share the aggregate cap" {
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    var log: Log = .{};
    var deps = try v.Dependencies.init(2, 100_000, log.sink());
    try cuts.initInto(2);
    try queuedOwner(cuts, &deps);
    try workedOwner(cuts, &deps);
    for (2..4) |operation| try cuts.acquirePendingOwner(&deps, 2, .{ .index = 1, .generation = 4 }, .{ .operation = operation, .attempt = 7, .acceptance_sequence = 10 }, ownerRead(operation));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectEqual(@as(usize, 2), log.count);
    try cuts.publishFree(&deps, 2, 11, .{ .index = 1, .generation = 4 }, .{ .operation = 4, .acceptance_sequence = 11 }, ownerPoint(.control, 4, .job_free, 2, 11));
    try t.expectEqual(@as(usize, 3), log.count);
    try t.expectEqual(@as(u64, 3), log.values[2].before.operation);
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try cuts.closeOwnerBinding(&deps, 4);
    try cuts.finish(&deps);
    try deps.finish();
    deps = try v.Dependencies.init(2, 100_000, null);
    try cuts.initInto(2);
    try queuedOwner(cuts, &deps);
    try cuts.acquirePendingOwner(&deps, 2, .{ .index = 1, .generation = 4 }, .{ .operation = 2, .attempt = 7, .acceptance_sequence = 10 }, ownerRead(2));
    try t.expectError(error.DependencyCapacity, cuts.publishQueued(&deps, 3, 12, .{ .index = 2, .generation = 1 }, .{ .operation = 3, .attempt = 8, .acceptance_sequence = 10 }, ownerPoint(.control, 3, .job_queued, 3, 12)));
    try t.expectError(error.Incomplete, deps.finish());
}

test "causal job owner attachment tolerates future Worker rows arriving first" {
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    var deps = try v.Dependencies.init(8, 100_000, null);
    try cuts.initInto(8);
    try workedOwner(cuts, &deps);
    try cuts.publish(&deps, 2, 12, .running, ownerPoint(.worker, 2, .worker_running, 2, 12));
    try cuts.publish(&deps, 2, 12, .completed, ownerPoint(.worker, 2, .worker_completed, 2, 12));
    try queuedOwner(cuts, &deps);
    try cuts.publishFree(&deps, 2, 11, .{ .index = 1, .generation = 4 }, .{ .operation = 2, .acceptance_sequence = 11 }, ownerPoint(.control, 2, .job_free, 2, 11));
    try cuts.publishQueued(&deps, 2, 12, .{ .index = 1, .generation = 4 }, .{ .operation = 3, .attempt = 1, .acceptance_sequence = 12 }, ownerPoint(.control, 3, .job_queued, 2, 12));
    try cuts.acquirePendingOwner(&deps, 2, .{ .index = 1, .generation = 4 }, .{ .operation = 2, .attempt = 7, .acceptance_sequence = 10 }, ownerRead(2));
    try cuts.closeOwnerBinding(&deps, 2);
    try cuts.publishFree(&deps, 2, 12, .{ .index = 1, .generation = 4 }, .{ .operation = 4, .acceptance_sequence = 20 }, ownerPoint(.control, 4, .job_free, 2, 12));
    try cuts.closeOwnerBinding(&deps, 4);
    try cuts.finish(&deps);
    try deps.finish();
}

test "causal queued reuse requires the prior stream and job slot owner to be freed" {
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    for ([_]bool{ false, true }) |same_stream| {
        var deps = try v.Dependencies.init(8, 100_000, null);
        try cuts.initInto(8);
        try queuedOwner(cuts, &deps);
        const index: u16 = if (same_stream) 3 else 2;
        const handle: v.format.readiness.observation.Handle = .{ .index = if (same_stream) 1 else 2, .generation = 4 };
        try t.expectError(error.MissingAcquisition, cuts.publishQueued(&deps, index, 12, handle, .{ .operation = 2, .attempt = 1, .acceptance_sequence = 2 }, ownerPoint(.control, 2, .job_queued, index, 12)));
    }
}

test "causal semantic validator refuses a structural-only manifest" {
    var header = @import("causal_recording_format_test.zig").header();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try t.expectError(error.IncompleteCoverage, validator.initInto(header, header.limits));
    header.bindings.readiness_manifest.capture_acquisitions = true;
    header.bindings.readiness_manifest.capture_reconciliation = true;
    header.bindings.render_manifest.capture_reconciliation = true;
    try validator.initInto(header, header.limits);
    try t.expectError(error.MissingTerminal, validator.finish());
}

test "causal already-resolved probe still rejects duplicate acquisition identity" {
    var deps = try v.Dependencies.init(8, 4096, null);
    try deps.publish(id(1), p(.control, 1, .job_queued, .after));
    const acquired = p(.worker, 1, .worker_scan, .before);
    try deps.read(id(1), acquired);
    try t.expectError(error.DuplicateAcquisition, deps.read(id(1), acquired));
    try t.expectError(error.Incomplete, deps.finish());
}

test "causal heap validator initializes on a bounded stack without whole-value temporary" {
    var header = @import("causal_recording_format_test.zig").header();
    header.bindings.readiness_manifest.capture_acquisitions = true;
    header.bindings.readiness_manifest.capture_reconciliation = true;
    header.bindings.render_manifest.capture_reconciliation = true;
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    @memset(std.mem.asBytes(validator), 0xa5);
    const Runner = struct {
        fn run(destination: *v.Validator, h: v.format.Header, failure: *?anyerror) void {
            destination.initInto(h, h.limits) catch |err| {
                failure.* = err;
            };
        }
    };
    var failure: ?anyerror = null;
    const stack_bytes = 512 * 1024;
    try t.expect(v.fixed_validator_bytes > stack_bytes);
    const thread = try std.Thread.spawn(.{ .stack_size = stack_bytes }, Runner.run, .{ validator, header, &failure });
    thread.join();
    if (failure) |err| return err;
    try t.expectEqual(@as(usize, 0), validator.pending_count);
    try t.expectEqual(@as(u64, 0), validator.checks);
    try t.expectEqual(header.bindings.render_manifest.initial_frame, validator.render_frame);
    try t.expect(!validator.failed and !validator.finished);
    try t.expectEqual(@as(usize, header.limits.pending_dependencies), validator.job_cuts.capacity);
    for (&validator.job_cuts.rows) |*entry| try t.expect(entry.* == null);
    for (&validator.job_cuts.reads) |*entry| try t.expect(entry.* == null);
    for (validator.job_cuts.worker_selected) |entry| try t.expectEqual(@as(u64, 0), entry);
    for (validator.job_cuts.retired) |entry| try t.expectEqual(@as(u64, 0), entry);
    try t.expectEqual(@as(u64, 0), validator.completion_cuts.enqueued);
    try t.expectEqual(@as(u64, 0), validator.completion_cuts.consumed);
    try t.expect(!validator.completion_cuts.failed);
    try t.expectEqual(@as(usize, header.limits.pending_dependencies), validator.group_pins.capacity);
    try t.expect(!validator.group_pins.failed);
    for (&validator.group_pins.groups) |*entry| try t.expect(entry.* == null);
    for (&validator.group_pins.reads) |*entry| try t.expect(entry.* == null);
    inline for (.{ "writes", "returns" }) |field| {
        const prefix = &@field(validator.completion_cuts, field);
        try t.expectEqual(@as(u64, 0), prefix.initial);
        try t.expectEqual(@as(u64, 0), prefix.latest);
        try t.expectEqual(@as(usize, header.limits.pending_dependencies), prefix.capacity);
        try t.expectEqual(@as(u64, 0), prefix.publication_count);
        try t.expect(!prefix.closed and !prefix.failed);
        for (&prefix.publications) |*entry| try t.expect(entry.* == null);
        for (&prefix.reads) |*entry| try t.expect(entry.* == null);
    }
    for (validator.bindings) |entry| try t.expect(entry == null);
    for (validator.progress_tracks) |entry| try t.expect(entry == null);
    for (validator.progress_facts) |entry| try t.expect(entry == null);
    for (validator.keyed_occurrences) |entry| try t.expectEqual(@as(usize, 0), entry.count);
    validator.checks = 7;
    var invalid = header;
    invalid.bindings.readiness_manifest.capture_acquisitions = false;
    try t.expectError(error.IncompleteCoverage, validator.initInto(invalid, invalid.limits));
    try t.expectEqual(@as(u64, 7), validator.checks);
    try validator.initInto(header, header.limits);
    try t.expectEqual(@as(u64, 0), validator.checks);
    std.debug.print("causal fixed bytes: Validator={d}, progress={d}, bindings={d}; local constructors: Dependencies={d}, Prefix={d}, JobCuts={d}; ordered_watermarks={d}; regression stack={d}\n", .{ v.fixed_validator_bytes, v.fixed_progress_table_bytes, v.fixed_binding_table_bytes, @sizeOf(v.Dependencies), @sizeOf(v.Prefix), @sizeOf(v.JobCuts), @sizeOf(@FieldType(v.Dependencies, "ordered_watermarks")), stack_bytes });
}

fn semanticHeader() v.format.Header {
    var header = @import("causal_recording_format_test.zig").header();
    header.bindings.readiness_manifest.capture_acquisitions = true;
    header.bindings.readiness_manifest.capture_reconciliation = true;
    header.bindings.render_manifest.capture_reconciliation = true;
    return header;
}
fn idleWorker(validator: *v.Validator, ordinal: u64, result: v.format.WorkerResult) !void {
    const key: v.format.OperationKey = .{ .role = .worker, .ordinal = ordinal };
    try validator.feed(.{ .begin = .{ .key = key, .args = .{ .worker_one = {} } } });
    try validator.feed(.{ .worker = .{ .key = key, .value = .{ .scan = .{ .index = 0, .state = .free } } } });
    try validator.feed(.{ .worker = .{ .key = key, .value = .{ .idle = .{ .job = 0 } } } });
    // These fixtures contain only sequential Worker Service claims.
    try validator.feed(.{ .service_exclusion = .{ .key = key, .value = .{ .ticket = ordinal, .owner = .{ .worker = .{ .job = 0 } } } } });
    try validator.feed(.{ .end = .{ .key = key, .result = .{ .worked = result } } });
}
fn requestRetirement(validator: *v.Validator) !void {
    const key: v.format.OperationKey = .{ .role = .control, .ordinal = 1 };
    try validator.feed(.{ .begin = .{ .key = key, .args = .{ .retire_sources = {} } } });
    try validator.feed(.{ .end = .{ .key = key, .result = .{ .retirement_requested = {} } } });
}
test "causal Worker result includes actual source close after idle Service scan" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    // The Worker lane may arrive before the real Control retirement request.
    try idleWorker(validator, 1, .{ .worked = true, .closed_source = 41 });
    try idleWorker(validator, 2, .{ .worked = true, .closed_source = 42, .retirement_acknowledged = true });
    try idleWorker(validator, 3, .{ .worked = false, .retirement_acknowledged = true });
    try t.expect(validator.retirement_pending and validator.saw_retirement_ack);
    try t.expectEqual(@as(usize, 3), validator.dependencies.pending_total);
    try requestRetirement(validator);
    try t.expect(validator.retirement_linked);
    try t.expect(!validator.retirement_pending);
    try t.expectEqual(@as(usize, 2), validator.dependencies.pending_total);
    try t.expectEqual(@as(usize, 2), validator.closed_source_count);
}
test "causal retirement credit waits for final Worker acknowledgement in either arrival order" {
    var header = semanticHeader();
    header.limits.pending_dependencies = 5;
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    for ([_]bool{ false, true }) |worker_first| {
        try validator.initInto(header, header.limits);
        if (!worker_first) try requestRetirement(validator);
        try idleWorker(validator, 1, .{ .worked = true, .closed_source = 41 });
        if (worker_first) try requestRetirement(validator);
        try t.expect(validator.retirement_linked and validator.retirement_pending);
        try t.expect(!validator.saw_retirement_ack);
        // Initial-free scan, incomplete retirement, and the last Service release.
        try t.expectEqual(@as(usize, 3), validator.dependencies.pending_total);
        try t.expectEqual(@as(u64, 1), validator.dependencies.emitted);
        try idleWorker(validator, 2, .{ .worked = true, .closed_source = 42, .retirement_acknowledged = true });
        try t.expect(validator.saw_retirement_ack and !validator.retirement_pending);
        try t.expectEqual(@as(usize, 2), validator.dependencies.pending_total);
        // Repeated retirement acknowledgement returns no extra retirement credit;
        // the next real Service scope still adds its adjacent exclusion edge.
        try idleWorker(validator, 3, .{ .worked = false, .retirement_acknowledged = true });
        try t.expectEqual(@as(usize, 2), validator.dependencies.pending_total);
        try t.expectEqual(@as(u64, 3), validator.dependencies.emitted);
        try validator.exclusion_tickets.finish(&validator.dependencies);
        try validator.job_cuts.finish(&validator.dependencies);
        try validator.dependencies.finish();
        try t.expectEqual(@as(usize, 0), validator.dependencies.pending_total);
        try t.expectEqual(@as(usize, 5), validator.dependencies.high_water);
    }
}
test "causal aggregate pending cap includes retirement awaiting its final acknowledgement" {
    var header = semanticHeader();
    header.limits.pending_dependencies = 4;
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    try requestRetirement(validator);
    try idleWorker(validator, 1, .{ .worked = true, .closed_source = 41 });
    try validator.feed(.{ .begin = .{ .key = .{ .role = .control, .ordinal = 2 }, .args = .{ .tick = 1 } } });
    try t.expectError(error.DependencyCapacity, validator.feed(.{ .begin = .{ .key = .{ .role = .worker, .ordinal = 2 }, .args = .{ .worker_one = {} } } }));
    try t.expectEqual(@as(usize, 4), validator.dependencies.high_water);
    try t.expectError(error.Incomplete, validator.finish());
}
test "causal Worker still rejects missing scans invented work and duplicate close" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    try t.expectError(error.MissingAcquisition, idleWorker(validator, 1, .{ .worked = true }));
    try validator.initInto(header, header.limits);
    const key: v.format.OperationKey = .{ .role = .worker, .ordinal = 1 };
    try validator.feed(.{ .begin = .{ .key = key, .args = .{ .worker_one = {} } } });
    try t.expectError(error.MissingAcquisition, validator.feed(.{ .end = .{ .key = key, .result = .{ .worked = .{ .worked = true, .closed_source = 41 } } } }));
    try validator.initInto(header, header.limits);
    try idleWorker(validator, 1, .{ .worked = true, .closed_source = 41 });
    try t.expectError(error.DuplicateAcquisition, idleWorker(validator, 2, .{ .worked = true, .closed_source = 41 }));
    // A genuine idle/comparator does not substitute for its missing release fact.
    try validator.initInto(header, header.limits);
    try validator.feed(.{ .begin = .{ .key = key, .args = .{ .worker_one = {} } } });
    try validator.feed(.{ .worker = .{ .key = key, .value = .{ .scan = .{ .index = 0, .state = .free } } } });
    try validator.feed(.{ .worker = .{ .key = key, .value = .{ .idle = .{ .job = 0 } } } });
    try t.expectError(error.MissingPublication, validator.feed(.{ .end = .{ .key = key, .result = .{ .worked = .{ .worked = false } } } }));
}
const CheckLog = struct {
    values: [16]v.Check = undefined,
    count: usize = 0,
    fn emit(raw: *anyopaque, value: v.Check) error{DependencyCapacity}!void {
        const self: *CheckLog = @ptrCast(@alignCast(raw));
        if (self.count == self.values.len) return error.DependencyCapacity;
        self.values[self.count] = value;
        self.count += 1;
    }
};
test "causal coalesced Worker reads retain every actual comparator" {
    var header = semanticHeader();
    header.limits.pending_dependencies = 4;
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    var log: CheckLog = .{};
    try validator.setCheckSink(.{ .context = &log, .emit = CheckLog.emit });
    for (1..4) |ordinal| {
        try idleWorker(validator, ordinal, .{ .worked = false });
        try t.expectEqual(@as(usize, 2), validator.dependencies.pending_total);
    }
    try t.expectEqual(@as(usize, 9), log.count);
    for (1..4) |ordinal| {
        const scan = v.Check{ .point = p(.worker, ordinal, .worker_scan, .after), .value = 0 };
        const claim = v.Check{ .point = p(.worker, ordinal, .worker_claim, .after), .value = 0 };
        const idle = v.Check{ .point = p(.worker, ordinal, .worker_idle, .after), .value = 0 };
        try t.expect(std.meta.eql(scan, log.values[3 * (ordinal - 1)]));
        try t.expect(std.meta.eql(claim, log.values[3 * (ordinal - 1) + 1]));
        try t.expect(std.meta.eql(idle, log.values[3 * (ordinal - 1) + 2]));
    }
    try validator.exclusion_tickets.finish(&validator.dependencies);
    try validator.job_cuts.finish(&validator.dependencies);
    try validator.dependencies.finish();
}
fn progress(ordinal: u64, value: u64) v.format.Record {
    return .{ .scheduler_progress = .{ .key = .{ .role = .render, .ordinal = ordinal }, .value = .{ .site = .scheduler_receipt, .index = 0, .generation = 1, .value = value, .frame = 32, .command_id = value } } };
}
test "causal Render fact lane retains occurrence after a later host begin" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    var log: CheckLog = .{};
    try validator.setCheckSink(.{ .context = &log, .emit = CheckLog.emit });
    const key: v.format.OperationKey = .{ .role = .render, .ordinal = 1 };
    const frames = @min(header.identity.quantum_frames, 32);
    try validator.feed(.{ .begin = .{ .key = key, .args = .{ .render = .{ .frames = frames, .channels = 2 } } } });
    try validator.feed(progress(1, 1));
    const start = header.bindings.render_manifest.initial_frame;
    const sequence = header.bindings.render_manifest.initial_call_sequence;
    try validator.feed(.{ .end = .{ .key = key, .result = .{ .rendered = .{ .frame_begin = start, .frame_end = start + frames, .call_sequence_begin = sequence, .call_sequence_end = sequence + 2, .completed = true } } } });
    try validator.feed(.{ .pcm = .{ .key = key, .frames = frames, .channels = 2, .digest = @splat(1) } });
    try validator.feed(.{ .begin = .{ .key = .{ .role = .render, .ordinal = 2 }, .args = .{ .render = .{ .frames = frames, .channels = 2 } } } });
    try validator.feed(progress(1, 2));
    try t.expectEqual(@as(usize, 2), log.count);
    try t.expectEqual(@as(u64, 1), log.values[1].point.operation);
    try t.expectEqual(@as(u32, 2), log.values[1].point.occurrence);
}
test "causal Render fact ahead keys are bounded and require ended host at EOF" {
    var header = semanticHeader();
    header.limits.pending_dependencies = 2;
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    try t.expectError(error.DependencyCapacity, validator.feed(progress(3, 1)));
    try validator.initInto(header, header.limits);
    try validator.feed(progress(1, 1));
    // No queue traffic occurred; its real empty terminal must not mask the
    // independent missing ended Render host obligation under test.
    try validator.feed(.{ .group_event_queue_terminal = .{ .epoch = 1, .head = 0, .tail = 0 } });
    try t.expectError(error.UnboundOperation, validator.finish());
    try validator.initInto(header, header.limits);
    try validator.feed(progress(2, 1));
    try t.expectError(error.InvalidRecord, validator.feed(progress(1, 2)));
}

const FailedTickFixture = struct {
    validator: *v.Validator,
    header: v.format.Header,
    front_sequence: u64 = 0,
    accept_sequence: u64 = 0,
    ready_sequence: u64 = 0,
    render_sequence: u64 = 0,
    attempt: u64 = 0,
    close_scope_parent: ?u64 = null,
    collect_frame: ?u64 = null,
    accepted_frame: u64 = 0,
    plan_anchor: ?u64 = null,
    return_path: v.format.frontier.ReturnPath = .prepare_failure_after_control_publication,

    fn frontier(self: *FailedTickFixture, kind: v.format.frontier.Kind) !void {
        self.front_sequence += 1;
        const closed = kind == .tick_close;
        try self.validator.feed(.{ .frontier = .{
            .incarnation = self.header.bindings.frontier.incarnation,
            .generation = self.header.bindings.frontier.generation,
            .owner_identity = self.header.bindings.frontier.owner_identity,
            .interval_id = self.header.session.interval_id,
            .sequence = self.front_sequence,
            .kind = kind,
            .phase = if (closed) .publish else if (kind == .accept_frame) .accept else .collect,
            .tick_serial = 1,
            .control_tick = 1,
            .frame = if (kind == .collect_frame) self.collect_frame.? else if (kind == .accept_frame) self.accepted_frame else 0,
            .outcome = if (closed) .failed else .none,
            .error_code = if (closed) v.format.observed_invalid_state else 0,
            .exit_phase = if (closed) .publish else .idle,
            .return_path = if (closed) self.return_path else .ordinary,
        } });
    }
    fn acceptance(self: *FailedTickFixture, closed: bool) !void {
        self.accept_sequence += 1;
        try self.validator.feed(.{ .acceptance = .{
            .incarnation = self.header.bindings.acceptance.incarnation,
            .generation = self.header.bindings.acceptance.generation,
            .owner_identity = self.header.bindings.acceptance.owner_identity,
            .interval_id = self.header.session.interval_id,
            .sequence = self.accept_sequence,
            .kind = if (closed) .tick_close else .tick_open,
            .phase = if (closed) .publish else .collect,
            .tick_serial = 1,
            .control_tick = 1,
            .outcome = if (closed) .failed else .none,
            .error_code = if (closed) v.format.observed_invalid_state else 0,
            .exit_phase = if (closed) .publish else .idle,
        } });
    }
    fn readiness(self: *FailedTickFixture, payload: v.format.readiness.Payload) !void {
        self.ready_sequence += 1;
        if (payload != .tick_open and payload != .tick_close and payload != .query_output) self.attempt += 1;
        try self.validator.feed(.{ .readiness = .{
            .incarnation = self.header.bindings.readiness.incarnation,
            .generation = self.header.bindings.readiness.generation,
            .sequence = self.ready_sequence,
            .key = .{
                .interval_id = self.header.session.interval_id,
                .tick_serial = 1,
                .attempt_ordinal = if (payload == .tick_open or payload == .tick_close) 0 else self.attempt,
                .handle = .{ .index = 0, .generation = 1 },
                .phase = @intCast(@intFromEnum(if (payload == .tick_close) v.format.frontier.Phase.publish else if (payload == .tick_open) v.format.frontier.Phase.collect else v.format.frontier.Phase.prepare)),
                .context = self.header.identity.context,
                .transport_epoch = self.header.bindings.readiness_manifest.transport_epoch,
                .position = .{ .control_tick = 1, .accepted_control_frame = self.accepted_frame, .input_order = 0 },
            },
            .anchors = .{ .plan_sequence = self.plan_anchor orelse self.front_sequence, .acceptance_sequence = self.accept_sequence },
            .payload = payload,
        } });
    }
    fn start(self: *FailedTickFixture, failed: bool) !void {
        const key: v.format.OperationKey = .{ .role = .control, .ordinal = 1 };
        try self.validator.feed(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
        // Host facts are in-operation; readiness uses its separate producer FIFO.
        if (self.close_scope_parent) |parent| try self.validator.feed(.{ .service_exclusion = .{ .key = key, .value = .{
            .ticket = 1,
            .owner = .{ .stream_close = .{ .handle = .{ .index = 0, .generation = 1 }, .parent_attempt = parent } },
        } } });
        try self.validator.feed(.{ .end = .{ .key = key, .result = if (failed) .{ .tick_failed = .{ .failure = .invalid_state, .control_tick = 1, .frontier_tick_serial = 1 } } else .{ .ticked = .{ .processed = 0, .control_tick = 1, .frontier_tick_serial = 1 } } } });
        try self.frontier(.tick_open);
        try self.acceptance(false);
        try self.readiness(.{ .tick_open = {} });
        if (self.collect_frame != null) try self.frontier(.collect_frame);
        try self.frontier(.accept_frame);
        try self.readiness(.{ .stream_lifecycle = .{ .open = .{
            .asset_generation = self.header.identity.generation,
            .transport_epoch = self.header.bindings.readiness_manifest.transport_epoch,
            .group = 1,
            .layer = 1,
            .start_cursor = 0,
            .loop_epoch = 0,
            .selected_index = 0,
            .result = .{ .index = 0, .generation = 1 },
        } } });
    }
    fn mismatch() v.format.readiness.observation.SupplyRead {
        const o = v.format.readiness.observation;
        return .{
            .kind = .prefetch,
            .reached = o.bit(.availability_sequence) | o.bit(.availability_frame),
            .availability = .{ .attached = true, .requested_frame = 0, .sequence_before = 0, .frame = 32, .error_code = v.format.observed_invalid_state },
            .error_code = v.format.observed_invalid_state,
        };
    }
    fn closeStream(self: *FailedTickFixture) !void {
        try self.readiness(.{ .stream_lifecycle = .{ .close = .{
            .handle = .{ .index = 0, .generation = 1 },
            .worker_busy = false,
            .validation = .{ .index_in_bounds = true, .occupied = true, .generation = 1 },
            .pending_job_reached = true,
            .visibility_refs = 0,
            .ring_references = 0,
            .guard = 0,
            .worker_idle_published = true,
            .stopped_published = true,
            .returned = true,
            .free_before = 0,
            .free_after = 1,
        } } });
    }
    fn close(self: *FailedTickFixture) !void {
        try self.readiness(.{ .tick_close = v.format.observed_invalid_state });
        try self.frontier(.tick_close);
        try self.acceptance(true);
    }
    fn renderEvent(self: *FailedTickFixture, payload: v.format.render.Payload, frame: u64) !void {
        self.render_sequence += 1;
        try self.validator.feed(.{ .render = .{
            .incarnation = self.header.bindings.render.incarnation,
            .generation = self.header.bindings.render.generation,
            .sequence = self.render_sequence,
            .render_call_sequence = 1,
            .gate = 1,
            .frame = frame,
            .gate_order = 0,
            .payload = payload,
        } });
    }
    fn render(self: *FailedTickFixture) !void {
        const key: v.format.OperationKey = .{ .role = .render, .ordinal = 1 };
        try self.validator.feed(.{ .begin = .{ .key = key, .args = .{ .render = .{ .frames = 32, .channels = 2 } } } });
        try self.validator.feed(.{ .end = .{ .key = key, .result = .{ .rendered = .{ .frame_begin = 0, .frame_end = 32, .call_sequence_begin = 0, .call_sequence_end = 2, .completed = true } } } });
        try self.validator.feed(.{ .pcm = .{ .key = key, .frames = 32, .channels = 2, .digest = @splat(1) } });
        try self.renderEvent(.{ .call_begin = .{ .requested_frames = 32, .channels = 2, .valid = true } }, 0);
        try self.renderEvent(.{ .gate_begin = .live }, 0);
        try self.renderEvent(.{ .frontier = .{ .value = 0 } }, 0);
        const capacity = @import("bugu_audio").runtime.scheduler.block_capacity;
        for (0..capacity / 4) |chunk_index| {
            var chunk: @FieldType(v.format.render.Payload, "scan_chunk") = .{};
            for (&chunk.reads, 0..) |*read, offset| read.slot_index = @intCast(chunk_index * 4 + offset);
            try self.renderEvent(.{ .scan_chunk = chunk }, 0);
        }
        try self.renderEvent(.{ .gate_end = 32 }, 0);
        try self.renderEvent(.{ .call_end = .{ .frame_end = 32, .completed = true, .error_code = 0 } }, 32);
        try self.validator.feed(.{ .stream_consumed_call_end = .{ .key = key, .ranges = 0, .publications = 0 } });
    }
    fn terminals(self: *FailedTickFixture) !void {
        var frontier_terminal = std.mem.zeroes(v.format.frontier.Terminal);
        frontier_terminal.incarnation = self.header.bindings.frontier.incarnation;
        frontier_terminal.generation = self.header.bindings.frontier.generation;
        frontier_terminal.owner_identity = self.header.bindings.frontier.owner_identity;
        frontier_terminal.interval_id = self.header.session.interval_id;
        frontier_terminal.reason = .owner_boundary;
        frontier_terminal.events_attempted = self.front_sequence;
        frontier_terminal.events_published = self.front_sequence;
        frontier_terminal.ticks_opened = 1;
        frontier_terminal.ticks_closed = 1;
        frontier_terminal.ticks_failed = 1;
        frontier_terminal.last_outcome = .failed;
        frontier_terminal.last_error_code = v.format.observed_invalid_state;
        try self.validator.feed(.{ .frontier_terminal = frontier_terminal });
        var acceptance_terminal = std.mem.zeroes(v.format.acceptance.Terminal);
        acceptance_terminal.incarnation = self.header.bindings.acceptance.incarnation;
        acceptance_terminal.generation = self.header.bindings.acceptance.generation;
        acceptance_terminal.owner_identity = self.header.bindings.acceptance.owner_identity;
        acceptance_terminal.interval_id = self.header.session.interval_id;
        acceptance_terminal.reason = .owner_boundary;
        acceptance_terminal.events_attempted = self.accept_sequence;
        acceptance_terminal.events_published = self.accept_sequence;
        acceptance_terminal.ticks_opened = 1;
        acceptance_terminal.ticks_closed = 1;
        acceptance_terminal.ticks_failed = 1;
        acceptance_terminal.last_outcome = .failed;
        acceptance_terminal.last_error_code = v.format.observed_invalid_state;
        try self.validator.feed(.{ .acceptance_terminal = acceptance_terminal });
        var ready = std.mem.zeroes(v.format.readiness.Terminal);
        ready.incarnation = self.header.bindings.readiness.incarnation;
        ready.generation = self.header.bindings.readiness.generation;
        ready.manifest = self.header.bindings.readiness_manifest;
        ready.events_attempted = self.ready_sequence;
        ready.events_published = self.ready_sequence;
        ready.ticks_opened = 1;
        ready.ticks_closed = 1;
        ready.final_frame = if (self.render_sequence == 0) 0 else 32;
        ready.final_call_sequence = if (self.render_sequence == 0) 0 else 2;
        ready.final_gate = @intFromBool(self.render_sequence != 0);
        ready.final_observation_sequence = if (self.render_sequence == 0) 0 else 2;
        try self.validator.feed(.{ .readiness_terminal = ready });
        var rendered = std.mem.zeroes(v.format.render.Terminal);
        rendered.incarnation = self.header.bindings.render.incarnation;
        rendered.generation = self.header.bindings.render.generation;
        rendered.manifest = self.header.bindings.render_manifest;
        rendered.reason = .host_quiescent;
        rendered.events_attempted = self.render_sequence;
        rendered.events_published = self.render_sequence;
        rendered.calls_opened = @intFromBool(self.render_sequence != 0);
        rendered.calls_closed = rendered.calls_opened;
        rendered.final_frame = ready.final_frame;
        rendered.final_call_sequence = ready.final_call_sequence;
        rendered.final_gate = ready.final_gate;
        try self.validator.feed(.{ .render_terminal = rendered });
        try self.validator.feed(.{ .group_event_queue_terminal = .{ .epoch = 1, .head = 0, .tail = 0 } });
    }
};

test "causal failed tick requires one same-tick availability cause and all three failed closes" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    var fixture: FailedTickFixture = .{ .validator = validator, .header = header };
    try fixture.start(true);
    try t.expectError(error.IncompleteCoverage, fixture.close());
    try t.expectError(error.Incomplete, validator.finish());

    try validator.initInto(header, header.limits);
    fixture = .{ .validator = validator, .header = header };
    try fixture.start(false);
    try t.expectError(error.InvalidEvidence, fixture.readiness(.{ .supply = FailedTickFixture.mismatch() }));
    try t.expectError(error.Incomplete, validator.finish());
}

test "causal failed accepted-frame cut joins actual Render publication in either lane order" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    var sequence_read = p(.control, 1, .availability_readiness_sequence_before, .after);
    sequence_read.generation = 1;
    var frame_read = p(.control, 1, .availability_readiness_frame, .before);
    frame_read.generation = 1;
    const expected = [_]v.Dependency{
        // The accepted frame and sequence both read their initial values, so
        // each needs only the upper edge to its first actual Render store.
        .{ .before = p(.control, 1, .control_accept_frame, .after), .after = p(.render, 1, .render_frame, .before) },
        .{ .before = sequence_read, .after = p(.render, 1, .render_sequence_odd, .before) },
        // The changed frame reads the final actual publication. The terminal
        // proves there is no later frame store requiring another upper edge.
        .{ .before = p(.render, 1, .stream_observation_frame, .after), .after = frame_read },
    };
    for ([_]bool{ false, true }) |render_first| {
        try validator.initInto(header, header.limits);
        var log: Log = .{};
        try validator.setDependencySink(log.sink());
        var fixture: FailedTickFixture = .{ .validator = validator, .header = header, .close_scope_parent = 0 };
        if (render_first) try fixture.render();
        try fixture.start(true);
        try fixture.readiness(.{ .supply = FailedTickFixture.mismatch() });
        try fixture.closeStream();
        try fixture.close();
        if (!render_first) try fixture.render();
        try fixture.terminals();
        const summary = try validator.finish();
        try t.expectEqual(@as(u64, 1), validator.proved_failed_ticks);
        try t.expectEqual(@as(u64, expected.len), summary.dependencies);
        try t.expectEqual(expected.len, log.count);
        for (expected) |edge| {
            var matches: usize = 0;
            for (log.values[0..log.count]) |actual| if (std.meta.eql(edge, actual)) {
                matches += 1;
            };
            try t.expectEqual(@as(usize, 1), matches);
        }
        try t.expect(!summary.replay_qualified);
    }
}

test "causal coalesced initial and noninitial Prefix reads retain every actual comparator" {
    const QueryChecks = struct {
        values: [9]v.Check = undefined,
        count: usize = 0,
        fn emit(raw: *anyopaque, value: v.Check) error{DependencyCapacity}!void {
            switch (value.point.site) {
                .readiness_sequence, .readiness_frame, .readiness_final_sequence => {},
                else => return,
            }
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.count == self.values.len) return error.DependencyCapacity;
            self.values[self.count] = value;
            self.count += 1;
        }
    };
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    for ([_]bool{ false, true }) |noninitial| {
        try validator.initInto(header, header.limits);
        var checks: QueryChecks = .{};
        try validator.setCheckSink(.{ .context = &checks, .emit = QueryChecks.emit });
        var fixture: FailedTickFixture = .{ .validator = validator, .header = header, .close_scope_parent = 0 };
        if (noninitial) try fixture.render();
        try fixture.start(true);
        const sequence: u64 = if (noninitial) 2 else 0;
        const frame: u64 = if (noninitial) 32 else 0;
        const o = v.format.readiness.observation;
        for (0..3) |_| {
            try fixture.readiness(.{ .query_reads = .{
                .reached = o.bit(.sequence_before) | o.bit(.observation_frame) | o.bit(.sequence_after),
                .attached = true,
                .sequence_before = sequence,
                .frame = frame,
                .sequence_after = sequence,
            } });
            try fixture.readiness(.{ .query_output = std.mem.zeroes(v.format.readiness.Output) });
        }
        var sequence_pending: usize = 0;
        var frame_pending: usize = 0;
        for (validator.observation_sequences.reads) |read| if (read != null) {
            sequence_pending += 1;
        };
        for (validator.observation_frames.reads) |read| if (read != null) {
            frame_pending += 1;
        };
        try t.expectEqual(@as(usize, 2), sequence_pending);
        try t.expectEqual(@as(usize, 1), frame_pending);
        try t.expectEqual(@as(usize, 9), checks.count);
        const sites = [_]v.Site{ .readiness_sequence, .readiness_frame, .readiness_final_sequence };
        for (checks.values, 0..) |actual, index| {
            var expected = v.Check{ .point = p(.control, 1, sites[index % 3], .after), .value = if (index % 3 == 1) frame else sequence };
            expected.point.occurrence = @intCast(index / 3 + 1);
            try t.expect(std.meta.eql(expected, actual));
        }
        var mismatch = FailedTickFixture.mismatch();
        mismatch.availability.sequence_before = sequence;
        try fixture.readiness(.{ .supply = mismatch });
        try fixture.closeStream();
        try fixture.close();
        if (!noninitial) try fixture.render();
        try fixture.terminals();
        const summary = try validator.finish();
        try t.expect(!summary.replay_qualified);
    }
}

test "causal failed tick never invents missing Render publication or stream return" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    var fixture: FailedTickFixture = .{ .validator = validator, .header = header, .close_scope_parent = 0 };
    try fixture.start(true);
    try fixture.readiness(.{ .supply = FailedTickFixture.mismatch() });
    try fixture.closeStream();
    try fixture.close();
    try fixture.terminals();
    try t.expectError(error.MissingPublication, validator.finish());
    try t.expectError(error.Incomplete, validator.finish());

    try validator.initInto(header, header.limits);
    fixture = .{ .validator = validator, .header = header };
    try fixture.start(true);
    try fixture.readiness(.{ .supply = FailedTickFixture.mismatch() });
    try fixture.close();
    try fixture.render();
    try fixture.terminals();
    try t.expectError(error.MissingAcquisition, validator.finish());
}

test "causal failed tick rejects duplicate supply and foreign accepted frame" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    var fixture: FailedTickFixture = .{ .validator = validator, .header = header };
    try fixture.start(true);
    try fixture.readiness(.{ .supply = FailedTickFixture.mismatch() });
    try t.expectError(error.InvalidEvidence, fixture.readiness(.{ .supply = FailedTickFixture.mismatch() }));

    try validator.initInto(header, header.limits);
    fixture = .{ .validator = validator, .header = header };
    try fixture.start(true);
    var foreign = FailedTickFixture.mismatch();
    foreign.availability.requested_frame = 1;
    try t.expectError(error.InvalidEvidence, fixture.readiness(.{ .supply = foreign }));
}

test "causal longer changed-sequence failure remains explicitly unrepresented" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    var fixture: FailedTickFixture = .{ .validator = validator, .header = header, .close_scope_parent = 0 };
    try fixture.start(true);
    var changed = FailedTickFixture.mismatch();
    const o = v.format.readiness.observation;
    changed.reached |= o.bit(.availability_consumed) | o.bit(.availability_produced) | o.bit(.availability_after);
    changed.availability.frame = 0;
    changed.availability.consumed = 0;
    changed.availability.produced = 0;
    changed.availability.sequence_after = 2;
    try fixture.readiness(.{ .supply = changed });
    try fixture.closeStream();
    try fixture.close();
    try fixture.render();
    try fixture.terminals();
    try t.expectError(error.UnrepresentedCut, validator.finish());
    try t.expectError(error.Incomplete, validator.finish());
}

test "causal supply error does not excuse an independent mandatory publication failure" {
    const header = semanticHeader();
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    var fixture: FailedTickFixture = .{ .validator = validator, .header = header, .return_path = .ordinary };
    try fixture.start(true);
    try fixture.readiness(.{ .supply = FailedTickFixture.mismatch() });
    // Identical supply cause and InvalidState tick result, but no proof that
    // the actual mandatory publication returned successfully before the error.
    try t.expectError(error.IncompleteCoverage, fixture.close());
    try t.expectError(error.Incomplete, validator.finish());
}

test "causal pending limit is aggregate across Prefix JobCuts and ownership tables" {
    var deps = try v.Dependencies.init(3, 100_000, null);
    var first = try v.Prefix.init(0, 3);
    var second = try v.Prefix.init(0, 3);
    var jobs = try v.JobCuts.init(3);
    try first.acquire(&deps, 0, p(.control, 1, .collection_frame, .before));
    try second.acquire(&deps, 0, p(.control, 1, .readiness_sequence, .before));
    try jobs.acquire(&deps, 0, 0, .free, p(.worker, 1, .worker_scan, .before));
    try t.expectEqual(@as(usize, 3), deps.pending_total);
    try t.expectEqual(@as(usize, 3), deps.high_water);
    try t.expectError(error.DependencyCapacity, deps.publish(id(1), p(.control, 2, .job_queued, .after)));
    try t.expectError(error.Incomplete, deps.finish());
}

test "causal aggregate pending credits return only after the actual cut resolves" {
    var deps = try v.Dependencies.init(2, 100_000, null);
    var first = try v.Prefix.init(0, 2);
    var second = try v.Prefix.init(0, 2);
    try first.acquire(&deps, 0, p(.control, 1, .collection_frame, .before));
    try second.acquire(&deps, 0, p(.control, 1, .readiness_sequence, .before));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try first.publish(&deps, 32, p(.render, 1, .render_frame, .after));
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try deps.publish(id(1), p(.control, 2, .job_queued, .after));
    try deps.consume(id(1), p(.worker, 1, .worker_running, .before));
    try first.close(&deps, 32);
    try second.close(&deps, 0);
    try first.finish();
    try second.finish();
    try deps.finish();
    try t.expectEqual(@as(usize, 0), deps.pending_total);
    try t.expectEqual(@as(usize, 2), deps.high_water);
}

test "causal aggregate pending cap includes independent live host roles" {
    var header = semanticHeader();
    header.limits.pending_dependencies = 1;
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try validator.initInto(header, header.limits);
    try validator.feed(.{ .begin = .{ .key = .{ .role = .control, .ordinal = 1 }, .args = .{ .tick = 1 } } });
    try t.expectError(error.DependencyCapacity, validator.feed(.{ .begin = .{ .key = .{ .role = .worker, .ordinal = 1 }, .args = .{ .worker_one = {} } } }));
    try t.expectEqual(@as(usize, 1), validator.dependencies.high_water);
    try t.expectError(error.Incomplete, validator.finish());
}

test {
    _ = @import("public_causal_lifetimes_test.zig");
}

test {
    _ = @import("public_causal_lifetime_integration_test.zig");
}

test {
    _ = @import("service_exclusion_validation_test.zig");
}

test "publication release checkpoint uses actual location occurrence and ordinal value" {
    try v.testPublicationReleaseIdentity();
}

test "readiness loads allocate occurrences per reached site and index" {
    try v.testReadinessLoadOccurrences();
}

test "terminal scan preserves exact actual values occurrences and two sided state intervals" {
    try v.testTerminalScanIntervals();
}

test "group event queue proves empty and present cuts with bounded payload pairing" {
    try v.testGroupEventQueueCuts();
}

test "first Control collection and later readiness acquire keep independent frame intervals" {
    try v.testIndependentCollectionFrames();
}

test "visibility poll empty and nonempty reads bind exact Render release prefix" {
    try v.testVisibilityReadPrefixes();
}

test "commit horizon uses the pre DSP release and validates repeated gate stores" {
    try v.testCommitHorizonCuts();
}

test "JobCuts actual completed acceptance anchor transfers free upper in either arrival order" {
    for ([_]bool{ false, true }) |reverse| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(8, 100_000, log.sink());
        var cuts = try v.JobCuts.init(8);
        const accepted = p(.control, 2, .acceptance_scan, .before);
        const ready = p(.control, 2, .readiness_job, .before);
        if (reverse) {
            try cuts.acquireOrdered(&deps, 0, 0, .free, ready, .{ .readiness = 10 });
            try cuts.acquireOrdered(&deps, 0, 0, .free, accepted, .{ .acceptance = 10 });
        } else {
            try cuts.acquireOrdered(&deps, 0, 0, .free, accepted, .{ .acceptance = 10 });
            try cuts.acquireOrdered(&deps, 0, 0, .free, ready, .{ .readiness = 10 });
        }
        try t.expectEqual(@as(usize, 1), deps.pending_total);
        try t.expectError(error.DuplicateAcquisition, cuts.acquireOrdered(&deps, 0, 0, .free, ready, .{ .readiness = 10 }));
        const queued = p(.control, 3, .job_queued, .after);
        try cuts.publish(&deps, 0, 1, .queued, queued);
        var after = ready;
        after.edge = .after;
        var before = queued;
        before.edge = .before;
        try t.expectEqual(@as(usize, 1), log.count);
        try t.expectEqualDeep(@as(v.Dependency, .{ .before = after, .after = before }), log.values[0]);
        try t.expectEqual(@as(usize, 1), deps.pending_total); // genuine queued owner
    }
}

test "JobCuts anchor reverse inequality and absent anchor preserve same operation ambiguity" {
    var deps = try v.Dependencies.init(8, 100_000, null);
    var cuts = try v.JobCuts.init(8);
    const accepted = p(.control, 2, .acceptance_scan, .before);
    const ready = p(.control, 2, .readiness_job, .before);
    try cuts.acquireOrdered(&deps, 0, 0, .free, ready, .{ .readiness = 9 });
    // Event 10 might contain an earlier scan and a nested readiness query.
    try cuts.acquireOrdered(&deps, 0, 0, .free, accepted, .{ .acceptance = 10 });
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    // A strictly later actual operation dominates BOTH ambiguous endpoints.
    const later = p(.control, 3, .acceptance_scan, .before);
    try cuts.acquire(&deps, 0, 0, .free, later);
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    // A distinct older readiness point cannot overwrite the protected newer
    // readiness marker. Preserve its separate row until a real later read.
    try cuts.acquire(&deps, 0, 0, .free, p(.control, 1, .readiness_job, .before));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    var next_ready = ready;
    next_ready.operation = 3;
    try cuts.acquire(&deps, 0, 0, .free, next_ready);
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try cuts.acquire(&deps, 0, 0, .free, p(.worker, 4, .worker_scan, .before));
    try t.expectEqual(@as(usize, 3), deps.pending_total);
}

test "JobCuts anchored coalescing preserves each lower and distinct generation state" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(12, 100_000, log.sink());
    var cuts = try v.JobCuts.init(12);
    const lower = p(.worker, 1, .worker_running, .after);
    try cuts.publish(&deps, 0, 1, .running, lower);
    const accepted = p(.control, 2, .acceptance_scan, .before);
    const ready = p(.control, 2, .readiness_job, .before);
    try cuts.acquireOrdered(&deps, 0, 1, .running, ready, .{ .readiness = 10 });
    try cuts.acquireOrdered(&deps, 0, 1, .running, accepted, .{ .acceptance = 10 });
    try t.expectEqual(@as(usize, 2), log.count);
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = lower, .after = ready }), log.values[0]);
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = lower, .after = accepted }), log.values[1]);
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try cuts.acquire(&deps, 0, 2, .running, p(.control, 3, .acceptance_scan, .before));
    try cuts.acquire(&deps, 0, 1, .completed, p(.control, 3, .readiness_job, .before));
    try t.expectEqual(@as(usize, 4), deps.pending_total);
    // Missing lower cannot be discarded even when a later same-value read exists.
    try cuts.acquire(&deps, 0, 2, .running, p(.control, 4, .acceptance_scan, .before));
    try t.expectEqual(@as(usize, 5), deps.pending_total);
}

test "JobCuts upper compression preserves every actual readiness comparator" {
    try v.testJobReadComparators();
}

test "JobCuts cross site compression rejects the exact discarded acceptance point" {
    var deps = try v.Dependencies.init(8, 100_000, null);
    var cuts = try v.JobCuts.init(8);
    const accepted = p(.control, 2, .acceptance_scan, .before);
    const ready = p(.control, 2, .readiness_job, .before);
    try cuts.acquireOrdered(&deps, 0, 0, .free, accepted, .{ .acceptance = 10 });
    try cuts.acquireOrdered(&deps, 0, 0, .free, ready, .{ .readiness = 10 });
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try t.expectError(error.DuplicateAcquisition, cuts.acquireOrdered(&deps, 0, 0, .free, accepted, .{ .acceptance = 10 }));
}

test "JobCuts compressed identity survives reverse arrival and retains conflicting older point" {
    var deps = try v.Dependencies.init(8, 100_000, null);
    var cuts = try v.JobCuts.init(8);
    const accepted = p(.control, 2, .acceptance_scan, .before);
    const ready = p(.control, 2, .readiness_job, .before);
    try cuts.acquireOrdered(&deps, 0, 0, .free, ready, .{ .readiness = 10 });
    try cuts.acquireOrdered(&deps, 0, 0, .free, accepted, .{ .acceptance = 10 });
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try t.expectError(error.DuplicateAcquisition, cuts.acquireOrdered(&deps, 0, 0, .free, accepted, .{ .acceptance = 10 }));
    const older = p(.control, 1, .acceptance_scan, .before);
    // First arrival of this older point is legal, but both exact acceptance
    // identities must survive. Two same-site markers do not fit in one row.
    try cuts.acquireOrdered(&deps, 0, 0, .free, older, .{ .acceptance = 9 });
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectError(error.DuplicateAcquisition, cuts.acquireOrdered(&deps, 0, 0, .free, accepted, .{ .acceptance = 10 }));
    try t.expectError(error.DuplicateAcquisition, cuts.acquireOrdered(&deps, 0, 0, .free, older, .{ .acceptance = 9 }));
    const latest = p(.control, 3, .acceptance_scan, .before);
    // This genuine later same-site arrival may advance both acceptance markers,
    // matching the base same-site compression boundary (not infinite history).
    try cuts.acquireOrdered(&deps, 0, 0, .free, latest, .{ .acceptance = 11 });
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try t.expectError(error.DuplicateAcquisition, cuts.acquireOrdered(&deps, 0, 0, .free, latest, .{ .acceptance = 11 }));
    try t.expectError(error.DuplicateAcquisition, cuts.acquireOrdered(&deps, 0, 0, .free, ready, .{ .readiness = 10 }));
}

test "consumed ranges bind both real intermediate reads to exact affine releases" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(16, 100_000, log.sink());
    const cuts = try t.allocator.create(v.ConsumedCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(16);
    try cuts.open(&deps, 0, 1);
    var first = p(.control, 2, .stream_ring_consumed, .before);
    first.generation = 1;
    var second = first;
    second.occurrence = 2;
    // Control facts may precede the completed Render-call range in file order.
    try cuts.acquire(&deps, 0, 1, 17, first);
    try cuts.acquire(&deps, 0, 1, 18, second);
    try cuts.publish(&deps, .{ .key = .{ .role = .render, .ordinal = 1 }, .index = 0, .generation = 1, .first = 1, .last = 64, .count = 64 });
    try t.expectEqual(@as(usize, 4), log.count);
    for ([_]v.Point{ first, second }, 0..) |read, index| {
        const observed: u32 = @intCast(17 + index);
        const lower: v.Point = .{ .role = .render, .operation = 1, .site = .stream_consumed_release, .index = 0, .generation = 1, .occurrence = observed, .edge = .after };
        var after = read;
        after.edge = .after;
        var upper = lower;
        upper.edge = .before;
        upper.occurrence += 1;
        try t.expectEqualDeep(@as(v.Dependency, .{ .before = lower, .after = read }), log.values[index * 2]);
        try t.expectEqualDeep(@as(v.Dependency, .{ .before = after, .after = upper }), log.values[index * 2 + 1]);
    }
    try cuts.retire(&deps, 0, 1);
    try cuts.finish(&deps);
    try t.expectEqual(@as(usize, 0), deps.pending_total);
}

test "consumed ranges require contiguous actual publications exact generation and retirement" {
    var deps = try v.Dependencies.init(16, 100_000, null);
    const cuts = try t.allocator.create(v.ConsumedCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(16);
    const range: v.ConsumedCuts.Range = .{ .key = .{ .role = .render, .ordinal = 1 }, .index = 0, .generation = 1, .first = 1, .last = 64, .count = 64 };
    var at = p(.control, 2, .stream_ring_consumed, .before);
    at.generation = 1;
    try t.expectError(error.StaleReference, cuts.acquire(&deps, 0, 1, 0, at));
    try cuts.open(&deps, 0, 1);
    try cuts.acquire(&deps, 0, 1, 0, at);
    try cuts.publish(&deps, range);
    try t.expectError(error.InvalidOrder, cuts.publish(&deps, range));
    var gap = range;
    gap.first = 66;
    gap.last = 129;
    try t.expectError(error.InvalidOrder, cuts.publish(&deps, gap));
    var invalid = range;
    invalid.last = 63;
    try t.expectError(error.InvalidEvidence, cuts.publish(&deps, invalid));
    at.occurrence += 1;
    try t.expectError(error.StaleReference, cuts.acquire(&deps, 0, 2, 17, at));
    try t.expectError(error.MissingAcquisition, cuts.finish(&deps));
}

test "consumed terminal cannot invent a missing intermediate publication" {
    var deps = try v.Dependencies.init(8, 100_000, null);
    const cuts = try t.allocator.create(v.ConsumedCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(8);
    try cuts.open(&deps, 0, 1);
    var at = p(.control, 2, .stream_ring_consumed, .before);
    at.generation = 1;
    try cuts.acquire(&deps, 0, 1, 1, at);
    try cuts.retire(&deps, 0, 1);
    try t.expectError(error.MissingPublication, cuts.finish(&deps));
}

test "consumed call rendezvous charges shared budget and requires zero touch closure" {
    var deps = try v.Dependencies.init(8, 100_000, null);
    const cuts = try t.allocator.create(v.ConsumedCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(8);
    try cuts.callBegin(&deps, 1, 32);
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try t.expectError(error.MissingTerminal, cuts.finish(&deps));
    try cuts.callEnd(&deps, 1, 0, 0);
    try t.expectEqual(@as(usize, 0), deps.pending_total);
    try cuts.finish(&deps);
}

test "consumed range ahead of host cannot claim more releases than actual call frames" {
    var deps = try v.Dependencies.init(8, 100_000, null);
    const cuts = try t.allocator.create(v.ConsumedCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(8);
    try cuts.callRange(&deps, .{ .key = .{ .role = .render, .ordinal = 1 }, .index = 0, .generation = 1, .first = 1, .last = 64, .count = 64 });
    try cuts.callEnd(&deps, 1, 1, 64);
    try t.expectEqual(@as(usize, 2), deps.pending_total); // call rendezvous + exact identity
    try t.expectError(error.InvalidEvidence, cuts.callBegin(&deps, 1, 32));
}

fn consumedTestRange(index: u16, generation: u64, operation: u64, first: u64, count: u32) v.ConsumedCuts.Range {
    return .{ .key = .{ .role = .render, .ordinal = operation }, .index = index, .generation = generation, .first = first, .last = first + count - 1, .count = count };
}
fn consumedTestRead(index: u16, generation: u64, operation: u64) v.Point {
    var at = p(.control, operation, .stream_ring_consumed, .before);
    at.index = index;
    at.generation = generation;
    return at;
}
fn consumedTestRelease(range: v.ConsumedCuts.Range, value: u64, edge: v.Edge) v.Point {
    return .{ .role = .render, .operation = range.key.ordinal, .site = .stream_consumed_release, .index = range.index, .generation = range.generation, .occurrence = @intCast(value - range.first + 1), .edge = edge };
}

test "consumed future endpoints skip full unrelated history with exact work and later edges" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 1_000_000, log.sink());
    const cuts = try t.allocator.create(v.ConsumedCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(256);
    try cuts.open(&deps, 0, 1);
    try cuts.open(&deps, 1, 1);
    for (0..256) |i| try cuts.publish(&deps, consumedTestRange(1, 1, @intCast(i + 1), @intCast(i + 1), 1));
    try t.expectEqual(@as(u64, 256), cuts.ranges_count);
    for (cuts.ranges) |range| try t.expect(range != null and range.?.index == 1);
    const at = consumedTestRead(0, 1, 2);
    const before = deps.work;
    try cuts.acquire(&deps, 0, 1, 1, at);
    const actual_work = deps.work - before;
    try t.expectEqual(@as(u64, 2), actual_work); // acquire + resolve identity probes
    // Derived reference for the prior algorithm, not an executed historical
    // measurement: both absent endpoints scanned all 256 occupied ranges.
    const prior_derived_work: u64 = 2 + 2 * 256;
    try t.expectEqual(@as(u64, 512), prior_derived_work - actual_work);
    try t.expectEqual(@as(usize, 0), log.count);
    try t.expectEqual(@as(usize, 3), deps.pending_total);
    try t.expect(!cuts.reads[0].?.lower and !cuts.reads[0].?.upper);
    const matching = consumedTestRange(0, 1, 257, 1, 2);
    try cuts.publish(&deps, matching);
    var after = at;
    after.edge = .after;
    try t.expectEqual(@as(usize, 2), log.count);
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = consumedTestRelease(matching, 1, .after), .after = at }), log.values[0]);
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = after, .after = consumedTestRelease(matching, 2, .before) }), log.values[1]);
    try t.expect(cuts.reads[0] == null);
    try cuts.retire(&deps, 0, 1);
    try cuts.retire(&deps, 1, 1);
    try cuts.finish(&deps);
    try deps.finish();
}

test "consumed lower at range end waits for exact next range upper" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 100_000, log.sink());
    const cuts = try t.allocator.create(v.ConsumedCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(8);
    try cuts.open(&deps, 0, 1);
    const at = consumedTestRead(0, 1, 2);
    try cuts.acquire(&deps, 0, 1, 64, at);
    const first = consumedTestRange(0, 1, 1, 1, 64);
    try cuts.publish(&deps, first);
    try t.expectEqual(@as(usize, 1), log.count);
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = consumedTestRelease(first, 64, .after), .after = at }), log.values[0]);
    try t.expect(cuts.reads[0].?.lower and !cuts.reads[0].?.upper);
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    const second = consumedTestRange(0, 1, 2, 65, 64);
    try cuts.publish(&deps, second);
    var after = at;
    after.edge = .after;
    try t.expectEqual(@as(usize, 2), log.count);
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = after, .after = consumedTestRelease(second, 65, .before) }), log.values[1]);
    try t.expect(cuts.reads[0] == null);
    const next = consumedTestRead(0, 1, 3);
    try cuts.acquire(&deps, 0, 1, 65, next);
    after = next;
    after.edge = .after;
    try t.expectEqual(@as(usize, 4), log.count);
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = consumedTestRelease(second, 65, .after), .after = next }), log.values[2]);
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = after, .after = consumedTestRelease(second, 66, .before) }), log.values[3]);
    try cuts.retire(&deps, 0, 1);
    try cuts.finish(&deps);
    try deps.finish();
}

test "consumed open and publication wake only exact slot generation" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 100_000, log.sink());
    const cuts = try t.allocator.create(v.ConsumedCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(8);
    try cuts.open(&deps, 0, 1);
    const at = consumedTestRead(0, 1, 2);
    try cuts.acquire(&deps, 0, 1, 1, at);
    var before = deps.work;
    try cuts.open(&deps, 1, 1);
    try t.expectEqual(@as(u64, 1), deps.work - before);
    before = deps.work;
    try cuts.publish(&deps, consumedTestRange(1, 1, 1, 1, 2));
    try t.expectEqual(@as(u64, 2), deps.work - before);
    try cuts.retire(&deps, 0, 1);
    // A physical slot may be reused while the old generation's Render facts
    // are still delayed. The new generation cannot wake or satisfy that read.
    before = deps.work;
    try cuts.open(&deps, 0, 2);
    try t.expectEqual(@as(u64, 2), deps.work - before);
    before = deps.work;
    try cuts.publish(&deps, consumedTestRange(0, 2, 2, 1, 2));
    try t.expectEqual(@as(u64, 3), deps.work - before);
    try t.expectEqual(@as(usize, 0), log.count);
    try t.expectEqual(@as(usize, 4), deps.pending_total);
    try t.expectEqualDeep(at, cuts.reads[0].?.at);
    try t.expect(!cuts.reads[0].?.lower and !cuts.reads[0].?.upper);
    const matching = consumedTestRange(0, 1, 3, 1, 2);
    try cuts.publish(&deps, matching);
    var after = at;
    after.edge = .after;
    try t.expectEqual(@as(usize, 2), log.count);
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = consumedTestRelease(matching, 1, .after), .after = at }), log.values[0]);
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = after, .after = consumedTestRelease(matching, 2, .before) }), log.values[1]);
    try cuts.retire(&deps, 1, 1);
    try cuts.retire(&deps, 0, 2);
    try cuts.finish(&deps);
    try deps.finish();
}

test "consumed known past endpoint rejects overwritten history instead of waiting" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 100_000, log.sink());
    const cuts = try t.allocator.create(v.ConsumedCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(2);
    try cuts.open(&deps, 0, 1);
    for (0..3) |i| try cuts.publish(&deps, consumedTestRange(0, 1, @intCast(i + 1), @intCast(i * 64 + 1), 64));
    try t.expectError(error.MissingPublication, cuts.acquire(&deps, 0, 1, 17, consumedTestRead(0, 1, 2)));
    try t.expectEqual(@as(usize, 0), log.count);
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expect(!cuts.reads[0].?.lower and !cuts.reads[0].?.upper);
}

test "consumed overwrite cannot discard history whose lower emission failed" {
    var log: Log = .{ .limit = 0 };
    var deps = try v.Dependencies.init(8, 100_000, log.sink());
    const cuts = try t.allocator.create(v.ConsumedCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(2);
    try cuts.open(&deps, 0, 1);
    try cuts.open(&deps, 1, 1);
    const needed = consumedTestRange(0, 1, 1, 1, 64);
    try cuts.publish(&deps, needed);
    try cuts.publish(&deps, consumedTestRange(1, 1, 2, 1, 64));
    try t.expectError(error.DependencyCapacity, cuts.acquire(&deps, 0, 1, 17, consumedTestRead(0, 1, 2)));
    // This direct model probes the overwrite guard after a sink failure;
    // a production Validator has already failed permanently at that boundary.
    try t.expectError(error.DependencyCapacity, cuts.publish(&deps, consumedTestRange(1, 1, 3, 65, 64)));
    try t.expectEqualDeep(needed, cuts.ranges[0].?);
    try t.expectEqual(@as(u64, 2), cuts.ranges_count);
    try t.expectEqual(@as(u64, 64), cuts.lives[1].?.latest);
    try t.expectEqual(@as(usize, 0), log.count);
    try t.expectEqual(@as(usize, 3), deps.pending_total);
    try t.expect(!cuts.reads[0].?.lower);
}

test "consumed future max u64 still rejects upper endpoint overflow" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 100_000, log.sink());
    const cuts = try t.allocator.create(v.ConsumedCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(8);
    try cuts.open(&deps, 0, 1);
    try t.expectError(error.InvalidEvidence, cuts.acquire(&deps, 0, 1, std.math.maxInt(u64), consumedTestRead(0, 1, 2)));
    try t.expectEqual(@as(usize, 0), log.count);
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expect(!cuts.reads[0].?.lower and !cuts.reads[0].?.upper);
}

test "consumed final global resolution seals retired latest but rejects another missing identity" {
    for ([_]bool{ false, true }) |missing_second| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(8, 100_000, log.sink());
        const cuts = try t.allocator.create(v.ConsumedCuts);
        defer t.allocator.destroy(cuts);
        try cuts.initInto(8);
        try cuts.open(&deps, 0, 1);
        try cuts.open(&deps, 1, 1);
        try cuts.acquire(&deps, 0, 1, 0, consumedTestRead(0, 1, 2));
        const second = consumedTestRange(1, 1, 1, 1, 1);
        if (!missing_second) try cuts.publish(&deps, second);
        const at = consumedTestRead(1, 1, 2);
        try cuts.acquire(&deps, 1, 1, 1, at);
        try cuts.retire(&deps, 0, 1);
        try cuts.retire(&deps, 1, 1);
        try t.expectEqual(@as(usize, 4), deps.pending_total);
        if (missing_second) {
            try t.expectError(error.MissingPublication, cuts.finish(&deps));
            try t.expect(cuts.reads[0] == null and cuts.reads[1] != null);
            try t.expectEqual(@as(usize, 3), deps.pending_total);
            try t.expectEqual(@as(usize, 0), log.count);
        } else {
            try cuts.finish(&deps);
            try deps.finish();
            try t.expectEqual(@as(usize, 1), log.count);
            try t.expectEqualDeep(@as(v.Dependency, .{ .before = consumedTestRelease(second, 1, .after), .after = at }), log.values[0]);
        }
    }
}

fn visibilityOwnerDescriptor(ordinal: u64) v.VisibilityOwners.Descriptor {
    var descriptor = std.mem.zeroes(v.VisibilityOwners.Descriptor);
    descriptor.version = 1;
    descriptor.publication_ordinal = ordinal;
    descriptor.stream_slot = 2;
    descriptor.stream_generation = 6;
    descriptor.worker_job = ordinal + 10;
    descriptor.channels = 2;
    descriptor.prefix_end = ordinal * 64;
    return descriptor;
}
fn visibilityOwnerRead(operation: u64) v.Point {
    var at = p(.control, operation, .stream_close_visibility, .before);
    at.index = 2;
    at.generation = 6;
    return at;
}

test "visibility owner count uses actual Control position in both admission merge orders" {
    for ([_]bool{ false, true }) |admission_first| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(8, 100_000, log.sink());
        var owners: v.VisibilityOwners = undefined;
        try owners.initInto(8);
        const descriptor = visibilityOwnerDescriptor(1);
        const publication = p(.control, 1, .publication_release, .after);
        const admission = p(.render, 1, .visibility_release, .after);
        if (admission_first) try owners.admit(&deps, descriptor, admission);
        try owners.publish(&deps, descriptor, .{ .operation = 1, .acceptance_sequence = 10 }, publication);
        if (!admission_first) try owners.admit(&deps, descriptor, admission);
        const at = visibilityOwnerRead(1);
        try owners.acquire(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 1, .acceptance_sequence = 11 }, 1, at);
        try t.expectEqual(@as(usize, 1), deps.pending_total);
        try owners.acknowledge(&deps, descriptor, .{ .operation = 2, .acceptance_sequence = 20 }, p(.control, 2, .visibility_ack, .after));
        try owners.closeOperation(&deps, 1);
        try t.expectEqual(@as(usize, 1), deps.pending_total);
        try owners.closeOperation(&deps, 2);
        try owners.finish(&deps);
        try t.expectEqual(@as(usize, 0), deps.pending_total);
        try t.expectEqual(@as(usize, 2), log.count);
        try t.expect(std.meta.eql(publication, log.values[0].before));
        try t.expect(std.meta.eql(at, log.values[0].after));
        try t.expectEqual(v.Site.visibility_ack, log.values[1].after.site);
    }
}

test "visibility owner late readiness cannot borrow a future acknowledgement" {
    for ([_]bool{ false, true }) |wrong_zero| {
        var deps = try v.Dependencies.init(8, 100_000, null);
        var owners: v.VisibilityOwners = undefined;
        try owners.initInto(8);
        const descriptor = visibilityOwnerDescriptor(1);
        try owners.publish(&deps, descriptor, .{ .operation = 1, .acceptance_sequence = 10 }, p(.control, 1, .publication_release, .after));
        try owners.admit(&deps, descriptor, p(.render, 1, .visibility_release, .after));
        // This later actual ack arrived earlier in the assembler, not in Control.
        try owners.acknowledge(&deps, descriptor, .{ .operation = 2, .acceptance_sequence = 20 }, p(.control, 2, .visibility_ack, .after));
        if (wrong_zero) {
            try t.expectError(error.InvalidEvidence, owners.acquire(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 1, .acceptance_sequence = 11 }, 0, visibilityOwnerRead(1)));
            try t.expectError(error.Incomplete, owners.finish(&deps));
        } else {
            try owners.acquire(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 1, .acceptance_sequence = 11 }, 1, visibilityOwnerRead(1));
            try owners.acquire(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 2, .acceptance_sequence = 21 }, 0, visibilityOwnerRead(2));
            try owners.closeOperation(&deps, 2);
            try owners.finish(&deps);
        }
    }
}

test "visibility owner count distinguishes multiple descriptors on one stream" {
    var deps = try v.Dependencies.init(8, 100_000, null);
    var owners: v.VisibilityOwners = undefined;
    try owners.initInto(8);
    for (1..3) |ordinal| {
        var release = p(.control, 1, .publication_release, .after);
        release.occurrence = @intCast(ordinal);
        try owners.publish(&deps, visibilityOwnerDescriptor(ordinal), .{ .operation = 1, .acceptance_sequence = ordinal + 10 }, release);
    }
    try owners.acquire(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 2, .acceptance_sequence = 15 }, 2, visibilityOwnerRead(2));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectError(error.InvalidEvidence, owners.acquire(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 3, .acceptance_sequence = 16 }, 1, visibilityOwnerRead(3)));
}

test "visibility owner rejects changed descriptor generation and missing publication" {
    for (0..3) |mutation| {
        var deps = try v.Dependencies.init(8, 100_000, null);
        var owners: v.VisibilityOwners = undefined;
        try owners.initInto(8);
        const descriptor = visibilityOwnerDescriptor(1);
        if (mutation != 2) try owners.publish(&deps, descriptor, .{ .operation = 1, .acceptance_sequence = 10 }, p(.control, 1, .publication_release, .after));
        if (mutation == 0) {
            var changed = descriptor;
            changed.pcm_hash[0] = 1;
            try t.expectError(error.StaleIdentity, owners.admit(&deps, changed, p(.render, 1, .visibility_release, .after)));
        } else {
            var at = visibilityOwnerRead(2);
            if (mutation == 1) at.generation = 7;
            try t.expectError(error.MissingPublication, owners.acquire(&deps, .{ .index = 2, .generation = at.generation }, .{ .operation = 2, .acceptance_sequence = 11 }, 1, at));
        }
    }
}

test "visibility owner retains history until admission ack and Control close" {
    var deps = try v.Dependencies.init(8, 100_000, null);
    var owners: v.VisibilityOwners = undefined;
    try owners.initInto(8);
    const descriptor = visibilityOwnerDescriptor(1);
    try owners.publish(&deps, descriptor, .{ .operation = 1, .acceptance_sequence = 10 }, p(.control, 1, .publication_release, .after));
    try owners.acknowledge(&deps, descriptor, .{ .operation = 2, .acceptance_sequence = 20 }, p(.control, 2, .visibility_ack, .after));
    try owners.closeOperation(&deps, 2);
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try t.expectError(error.MissingAcquisition, owners.finish(&deps));
    try owners.admit(&deps, descriptor, p(.render, 1, .visibility_release, .after));
    try owners.finish(&deps);
    try t.expectEqual(@as(usize, 0), deps.pending_total);
}

test "visibility owner rows share aggregate pending capacity" {
    var deps = try v.Dependencies.init(1, 100_000, null);
    var owners: v.VisibilityOwners = undefined;
    try owners.initInto(8);
    try owners.publish(&deps, visibilityOwnerDescriptor(1), .{ .operation = 1, .acceptance_sequence = 10 }, p(.control, 1, .publication_release, .after));
    try t.expectError(error.DependencyCapacity, owners.publish(&deps, visibilityOwnerDescriptor(2), .{ .operation = 2, .acceptance_sequence = 11 }, p(.control, 2, .publication_release, .after)));
    try t.expectEqual(@as(usize, 1), deps.pending_total);
}

test "empty pending job requires real free before the observed Control position" {
    var deps = try v.Dependencies.init(8, 100_000, null);
    var jobs = try v.JobCuts.init(8);
    var queued = p(.control, 1, .job_queued, .after);
    queued.generation = 19;
    try jobs.publishQueued(&deps, 0, 19, .{ .index = 2, .generation = 6 }, .{ .operation = 1, .attempt = 1, .acceptance_sequence = 10 }, queued);
    try t.expectError(error.InvalidEvidence, jobs.requireEmptyOwner(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 2, .attempt = 1, .acceptance_sequence = 11 }));
    var freed = p(.control, 3, .job_free, .after);
    freed.generation = 19;
    try jobs.publishFree(&deps, 0, 19, .{ .index = 2, .generation = 6 }, .{ .operation = 3, .acceptance_sequence = 20 }, freed);
    try t.expectError(error.InvalidEvidence, jobs.requireEmptyOwner(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 2, .attempt = 2, .acceptance_sequence = 11 }));
    try jobs.requireEmptyOwner(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 3, .attempt = 3, .acceptance_sequence = 21 });
}

test "visibility same operation future acknowledgement stays after earlier close read" {
    for ([_]bool{ false, true }) |wrong_zero| {
        var deps = try v.Dependencies.init(8, 100_000, null);
        var owners: v.VisibilityOwners = undefined;
        try owners.initInto(8);
        const descriptor = visibilityOwnerDescriptor(1);
        try owners.publish(&deps, descriptor, .{ .operation = 1, .acceptance_sequence = 10 }, p(.control, 1, .publication_release, .after));
        try owners.admit(&deps, descriptor, p(.render, 1, .visibility_release, .after));
        try owners.acknowledge(&deps, descriptor, .{ .operation = 1, .acceptance_sequence = 20 }, p(.control, 1, .visibility_ack, .after));
        if (wrong_zero) {
            try t.expectError(error.InvalidEvidence, owners.acquire(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 1, .acceptance_sequence = 11 }, 0, visibilityOwnerRead(1)));
        } else {
            try owners.acquire(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 1, .acceptance_sequence = 11 }, 1, visibilityOwnerRead(1));
            var later = visibilityOwnerRead(1);
            later.occurrence = 2;
            try owners.acquire(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 1, .acceptance_sequence = 21 }, 0, later);
            try owners.closeOperation(&deps, 1);
            try owners.finish(&deps);
        }
    }
}

test "empty job query does not borrow same operation later acceptance free" {
    var deps = try v.Dependencies.init(8, 100_000, null);
    var jobs = try v.JobCuts.init(8);
    var queued = p(.control, 1, .job_queued, .after);
    queued.generation = 19;
    try jobs.publishQueued(&deps, 0, 19, .{ .index = 2, .generation = 6 }, .{ .operation = 1, .attempt = 1, .acceptance_sequence = 10 }, queued);
    var freed = p(.control, 1, .job_free, .after);
    freed.generation = 19;
    try jobs.publishFree(&deps, 0, 19, .{ .index = 2, .generation = 6 }, .{ .operation = 1, .acceptance_sequence = 20 }, freed);
    try t.expectError(error.InvalidEvidence, jobs.requireEmptyOwner(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 1, .attempt = 2, .acceptance_sequence = 11 }));
    try jobs.requireEmptyOwner(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 1, .attempt = 3, .acceptance_sequence = 21 });
}

test "visibility repeated reads retain lower edges and reuse only fully retired row" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(1, 100_000, log.sink());
    var owners: v.VisibilityOwners = undefined;
    try owners.initInto(1);
    const descriptor = visibilityOwnerDescriptor(1);
    try owners.publish(&deps, descriptor, .{ .operation = 1, .acceptance_sequence = 10 }, p(.control, 1, .publication_release, .after));
    try owners.admit(&deps, descriptor, p(.render, 1, .visibility_release, .after));
    const first = visibilityOwnerRead(1);
    var second = first;
    second.occurrence = 2;
    try owners.acquire(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 1, .acceptance_sequence = 11 }, 1, first);
    try owners.acquire(&deps, .{ .index = 2, .generation = 6 }, .{ .operation = 1, .acceptance_sequence = 11 }, 1, second);
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try owners.acknowledge(&deps, descriptor, .{ .operation = 2, .acceptance_sequence = 20 }, p(.control, 2, .visibility_ack, .after));
    try t.expectEqual(@as(usize, 3), log.count);
    try t.expectEqual(@as(u32, 2), log.values[2].before.occurrence);
    try owners.closeOperation(&deps, 2);
    try t.expectEqual(@as(usize, 0), deps.pending_total);
    var next = visibilityOwnerDescriptor(2);
    next.stream_generation = 7;
    try owners.publish(&deps, next, .{ .operation = 3, .acceptance_sequence = 30 }, p(.control, 3, .publication_release, .after));
    try owners.admit(&deps, next, p(.render, 2, .visibility_release, .after));
    try owners.acknowledge(&deps, next, .{ .operation = 4, .acceptance_sequence = 40 }, p(.control, 4, .visibility_ack, .after));
    try owners.closeOperation(&deps, 4);
    try owners.finish(&deps);
    try t.expectEqual(@as(usize, 0), deps.pending_total);
}

test "causal global Prefix merges all proved older-operation upper waits with exact credits and new lower" {
    for ([_]bool{ false, true }) |fail_new_lower| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(3, 4096, log.sink());
        var prefix = try v.Prefix.init(0, 3);
        const lower = p(.render, 1, .render_sequence_even, .after);
        const upper = p(.render, 2, .render_sequence_odd, .after);
        try prefix.publish(&deps, 2, lower);
        var old = [_]v.Point{
            p(.control, 1, .availability_acceptance_sequence_before, .before),
            p(.control, 1, .availability_readiness_sequence_after, .before),
            p(.control, 1, .readiness_sequence, .before),
        };
        for (&old, 0..) |*at, i| {
            at.index = i;
            at.generation = i + 1;
            try prefix.acquireGlobal(&deps, 2, at.*);
        }
        try t.expectEqual(@as(usize, 3), deps.pending_total);
        var next = p(.control, 2, .readiness_final_sequence, .before);
        next.index = 9;
        next.generation = 17;
        if (fail_new_lower) {
            log.limit = 3;
            try t.expectError(error.DependencyCapacity, prefix.acquireGlobal(&deps, 2, next));
            try t.expect(prefix.failed);
            try t.expectEqual(@as(usize, 1), deps.pending_total);
            try t.expectError(error.Incomplete, prefix.finish());
            continue;
        }
        try prefix.acquireGlobal(&deps, 2, next);
        try t.expectEqual(@as(usize, 1), deps.pending_total);
        try t.expectEqual(@as(usize, 3), deps.high_water);
        try t.expectEqual(@as(usize, 4), log.count);
        for (old, 0..) |at, i| try t.expectEqualDeep(v.Dependency{ .before = lower, .after = at }, log.values[i]);
        try t.expectEqualDeep(v.Dependency{ .before = lower, .after = next }, log.values[3]);
        try prefix.publish(&deps, 3, upper);
        var after_next = next;
        after_next.edge = .after;
        var before_upper = upper;
        before_upper.edge = .before;
        try t.expectEqualDeep(v.Dependency{ .before = after_next, .after = before_upper }, log.values[4]);
        try t.expectEqual(@as(usize, 0), deps.pending_total);
        try prefix.close(&deps, 3);
        try prefix.finish();
        try deps.finish();
    }
}

test "causal global Prefix preserves same-operation identity ordering and duplicate detection" {
    var deps = try v.Dependencies.init(1, 4096, null);
    var prefix = try v.Prefix.init(0, 1);
    const first = p(.control, 2, .readiness_sequence, .before);
    var next = first;
    next.occurrence += 1;
    try prefix.acquireGlobal(&deps, 0, first);
    try prefix.acquireGlobal(&deps, 0, next);
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try t.expectError(error.DuplicateAcquisition, prefix.acquireGlobal(&deps, 0, next));
}

test "causal global Prefix never transfers cross-role different-value same-call-cross-identity or reverse waits" {
    var first = p(.control, 2, .availability_readiness_sequence_before, .before);
    first.index = 3;
    first.generation = 7;
    first.occurrence = 2;
    const Case = struct { read: v.Point, value: u64 = 0 };
    var cases: [7]Case = @splat(.{ .read = first });
    cases[0].read.role = .worker;
    cases[0].read.operation = 3;
    cases[1].read.site = .readiness_sequence;
    cases[2].read.index += 1;
    cases[3].read.generation += 1;
    cases[4].read.operation = 1;
    cases[4].read.site = .readiness_final_sequence;
    cases[5].read.occurrence = 1;
    cases[6].read.operation = 3;
    cases[6].value = 1;
    for (cases) |case| {
        var deps = try v.Dependencies.init(1, 4096, null);
        var prefix = try v.Prefix.init(0, 1);
        try prefix.acquireGlobal(&deps, 0, first);
        try t.expectError(error.DependencyCapacity, prefix.acquireGlobal(&deps, case.value, case.read));
        try t.expectEqual(@as(usize, 1), deps.pending_total);
    }
}

test "causal global Prefix keeps missing lower waits and rejects a future store for the earlier load" {
    var deps = try v.Dependencies.init(2, 4096, null);
    var prefix = try v.Prefix.init(0, 2);
    try prefix.acquireGlobal(&deps, 32, p(.control, 1, .availability_acceptance_frame, .before));
    try prefix.acquireGlobal(&deps, 32, p(.control, 3, .readiness_frame, .before));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectError(error.FutureReference, prefix.publish(&deps, 32, p(.control, 2, .stream_observation_frame, .after)));
    try t.expectError(error.Incomplete, prefix.finish());
}

test "causal global Prefix keeps the old upper edge when a later load observes a different value" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(2, 4096, log.sink());
    var prefix = try v.Prefix.init(0, 2);
    const first = p(.control, 1, .availability_acceptance_frame, .before);
    const next = p(.control, 2, .readiness_frame, .before);
    const store = p(.render, 1, .stream_observation_frame, .after);
    try prefix.acquireGlobal(&deps, 0, first);
    try prefix.acquireGlobal(&deps, 32, next);
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try prefix.publish(&deps, 32, store);
    var after_first = first;
    after_first.edge = .after;
    var before_store = store;
    before_store.edge = .before;
    try t.expectEqualDeep(v.Dependency{ .before = after_first, .after = before_store }, log.values[0]);
    try t.expectEqualDeep(v.Dependency{ .before = store, .after = next }, log.values[1]);
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try prefix.close(&deps, 32);
    try prefix.finish();
    try deps.finish();
}

test "causal global Prefix transfer cannot consume another Prefix or session obligation" {
    var deps = try v.Dependencies.init(2, 4096, null);
    var first = try v.Prefix.init(0, 2);
    var second = try v.Prefix.init(0, 2);
    try first.acquireGlobal(&deps, 0, p(.control, 1, .readiness_frame, .before));
    try second.acquireGlobal(&deps, 0, p(.control, 1, .readiness_frame, .before));
    try first.acquireGlobal(&deps, 0, p(.control, 2, .availability_acceptance_frame, .before));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try first.close(&deps, 0);
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try second.close(&deps, 0);
    try deps.finish();
}

test "causal global observation extraction preserves every comparator across handles sites and operations" {
    try v.testGlobalObservationComparators();
}

fn orderedScan(domain: v.Domain, operation: u64, occurrence: u32, index: u16) v.Point {
    return .{ .role = if (domain == .job_selected) .worker else .control, .operation = operation, .site = if (domain == .job_selected) .worker_scan else .acceptance_scan, .index = index, .occurrence = occurrence, .edge = .before };
}
fn orderedRelease(domain: v.Domain, generation: u64, index: u16) v.Point {
    return .{ .role = if (domain == .job_selected) .control else .worker, .operation = generation, .site = if (domain == .job_selected) .job_queued else .worker_completed, .index = index, .generation = generation, .occurrence = 1, .edge = .after };
}
fn orderedConsume(domain: v.Domain, operation: u64, generation: u64, index: u16) v.Point {
    return .{ .role = if (domain == .job_selected) .worker else .control, .operation = operation, .site = if (domain == .job_selected) .worker_running else .job_free, .index = index, .generation = generation, .occurrence = 1, .edge = .before };
}

test "ordered ownership reads preserve every lower and count at two shared credits" {
    for ([_]v.Domain{ .job_selected, .job_completed }) |domain| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(2, 100_000, log.sink());
        const identity: v.Identity = .{ .domain = domain, .index = 3, .generation = 1 };
        const released = orderedRelease(domain, 1, 3);
        try deps.publish(identity, released);
        for (1..33) |operation| {
            const at = orderedScan(domain, operation, 1, 3);
            try deps.orderedRead(identity, at);
            try t.expectEqual(@as(usize, 2), deps.pending_total);
            try t.expectEqual(@as(usize, 1), deps.pending_reads);
            try t.expectEqual(@as(u32, @intCast(operation)), deps.relations[0].?.reads);
            try t.expectEqual(operation, log.count);
            try t.expectEqualDeep(@as(v.Dependency, .{ .before = released, .after = at }), log.values[operation - 1]);
        }
        try t.expectEqual(@as(usize, 2), deps.high_water);
        try deps.consume(identity, orderedConsume(domain, 33, 1, 3));
        try deps.finish();
        try t.expectEqual(@as(usize, 0), deps.pending_total);
        try t.expectEqual(@as(usize, 33), log.count);
    }
}

test "ordered ownership missing lowers remain charged until every late lower is emitted" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(4, 100_000, log.sink());
    const identity: v.Identity = .{ .domain = .job_completed, .index = 3, .generation = 1 };
    for (1..4) |occurrence| try deps.orderedRead(identity, orderedScan(.job_completed, 1, @intCast(occurrence), 3));
    try t.expectEqual(@as(usize, 4), deps.pending_total);
    try t.expectEqual(@as(usize, 3), deps.pending_reads);
    try t.expectEqual(@as(usize, 0), log.count);
    const released = orderedRelease(.job_completed, 1, 3);
    try deps.publish(identity, released);
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectEqual(@as(usize, 1), deps.pending_reads);
    try t.expectEqual(@as(u32, 3), deps.relations[0].?.reads);
    try t.expectEqual(@as(usize, 3), log.count);
    for (0..3) |i| try t.expectEqualDeep(orderedScan(.job_completed, 1, @intCast(i + 1), 3), log.values[i].after);
    try deps.orderedRead(identity, orderedScan(.job_completed, 2, 1, 3));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectEqual(@as(u32, 4), deps.relations[0].?.reads);
    try deps.consume(identity, orderedConsume(.job_completed, 3, 1, 3));
    try deps.finish();
}

test "ordered ownership missing lower capacity future lower and sink failure are sticky" {
    const identity: v.Identity = .{ .domain = .job_completed, .index = 0, .generation = 1 };
    const first = orderedScan(.job_completed, 1, 1, 0);
    const second = orderedScan(.job_completed, 3, 1, 0);
    for (0..3) |scenario| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(3, 100_000, log.sink());
        if (scenario == 2) try deps.publish(identity, orderedRelease(.job_completed, 1, 0));
        try deps.orderedRead(identity, first);
        if (scenario == 2) {
            log.limit = 1;
            try t.expectError(error.DependencyCapacity, deps.orderedRead(identity, second));
            try t.expectEqualDeep(first, deps.pending[0].?.point);
            try t.expectEqual(@as(u32, 1), deps.relations[0].?.reads);
        } else {
            try deps.orderedRead(identity, second);
            if (scenario == 0) {
                try t.expectError(error.DependencyCapacity, deps.orderedRead(identity, orderedScan(.job_completed, 4, 1, 0)));
            } else {
                var future = orderedRelease(.job_completed, 1, 0);
                future.role = .control;
                future.operation = 2;
                try t.expectError(error.FutureReference, deps.publish(identity, future));
            }
            try t.expectEqual(@as(usize, 2), deps.pending_reads);
        }
        try t.expect(deps.failed);
        try t.expectError(error.Incomplete, deps.finish());
    }
}

test "ordered ownership watermark rejects discarded points across identities and retirement" {
    for (0..4) |scenario| {
        var deps = try v.Dependencies.init(4, 100_000, null);
        const identity: v.Identity = .{ .domain = .job_selected, .index = 2, .generation = 1 };
        const first = orderedScan(.job_selected, 5, 1, 2);
        const last = orderedScan(.job_selected, 6, 1, 2);
        try deps.publish(identity, orderedRelease(.job_selected, 1, 2));
        try deps.orderedRead(identity, first);
        try deps.orderedRead(identity, last);
        var next = identity;
        if (scenario != 0) next.generation = 2;
        if (scenario >= 2) try deps.consume(identity, orderedConsume(.job_selected, 7, 1, 2));
        if (scenario == 3) {
            try t.expectError(error.DuplicateAcquisition, deps.orderedRead(next, last));
        } else try t.expectError(error.InvalidOrder, deps.orderedRead(next, first));
        try t.expectEqual(@as(usize, if (scenario >= 2) 0 else 1), deps.live);
        try t.expectError(error.Incomplete, deps.finish());
    }
    var deps = try v.Dependencies.init(2, 100_000, null);
    for (1..4) |generation| {
        const identity: v.Identity = .{ .domain = .job_selected, .index = 2, .generation = generation };
        try deps.publish(identity, orderedRelease(.job_selected, generation, 2));
        try deps.orderedRead(identity, orderedScan(.job_selected, generation * 2, 1, 2));
        try deps.consume(identity, orderedConsume(.job_selected, generation * 2 + 1, generation, 2));
    }
    try deps.finish();
}

test "ordered ownership streams remain independent and forbid unsupported point shapes" {
    var deps = try v.Dependencies.init(6, 100_000, null);
    const identities = [_]v.Identity{
        .{ .domain = .job_selected, .index = 0, .generation = 1 },
        .{ .domain = .job_completed, .index = 0, .generation = 1 },
        .{ .domain = .job_selected, .index = 1, .generation = 1 },
    };
    for (identities, 0..) |identity, i| {
        try deps.publish(identity, orderedRelease(identity.domain, 1, identity.index));
        try deps.orderedRead(identity, orderedScan(identity.domain, if (i == 0) 10 else 1, 1, identity.index));
    }
    try t.expectEqual(@as(usize, 6), deps.pending_total);
    for (identities) |identity| try deps.consume(identity, orderedConsume(identity.domain, 11, 1, identity.index));
    try deps.finish();
    for (0..8) |mutation| {
        deps = try v.Dependencies.init(4, 100_000, null);
        var identity: v.Identity = .{ .domain = .job_selected, .index = 0, .generation = 1 };
        var at = orderedScan(.job_selected, 1, 1, 0);
        switch (mutation) {
            0 => at.role = .control,
            1 => at.site = .acceptance_scan,
            2 => at.index = 1,
            3 => at.generation = 1,
            4 => at.occurrence = 0,
            5 => at.operation = 0,
            6 => at.edge = .after,
            7 => identity.domain = .scheduler_acquired,
            else => unreachable,
        }
        try t.expectError(error.InvalidEvidence, deps.orderedRead(identity, at));
        try t.expectEqual(@as(usize, 0), deps.pending_total);
        try t.expectError(error.Incomplete, deps.finish());
    }
}

test "ownership read modes cannot mix in either direction even after consumed identity" {
    for ([_]bool{ false, true }) |ordered_first| for ([_]bool{ false, true }) |consume_first| {
        var deps = try v.Dependencies.init(4, 100_000, null);
        var identity: v.Identity = .{ .domain = .job_selected, .index = 0, .generation = 1 };
        const at = orderedScan(.job_selected, 1, 1, 0);
        try deps.publish(identity, orderedRelease(.job_selected, 1, 0));
        if (ordered_first) try deps.orderedRead(identity, at) else try deps.read(identity, at);
        if (consume_first) try deps.consume(identity, orderedConsume(.job_selected, 2, 1, 0));
        identity.generation = 2;
        const later = orderedScan(.job_selected, 3, 1, 0);
        if (ordered_first) {
            try t.expectError(error.InvalidOrder, deps.read(identity, later));
        } else try t.expectError(error.InvalidOrder, deps.orderedRead(identity, later));
        try t.expectError(error.Incomplete, deps.finish());
    };
}

test "ordered ownership compaction cannot discharge the separate JobCuts upper bound" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(8, 100_000, log.sink());
    var cuts = try v.JobCuts.init(8);
    const identity: v.Identity = .{ .domain = .job_completed, .index = 0, .generation = 1 };
    const queued = orderedRelease(.job_selected, 1, 0);
    var running = orderedConsume(.job_selected, 1, 1, 0);
    running.edge = .after;
    var completed = orderedRelease(.job_completed, 1, 0);
    completed.operation = 2;
    try cuts.publish(&deps, 0, 1, .queued, queued);
    try cuts.publish(&deps, 0, 1, .running, running);
    try cuts.publish(&deps, 0, 1, .completed, completed);
    try deps.publish(identity, completed);
    const latest = orderedScan(.job_completed, 2, 2, 0);
    for (1..3) |occurrence| {
        const at = orderedScan(.job_completed, 2, @intCast(occurrence), 0);
        try deps.orderedRead(identity, at);
        try cuts.acquire(&deps, 0, 1, .completed, at);
    }
    try t.expectEqual(@as(usize, 1), deps.pending_reads);
    try t.expect(cuts.reads[0].?.lower and !cuts.reads[0].?.upper);
    try t.expectEqualDeep(latest, cuts.reads[0].?.at);
    try deps.consume(identity, orderedConsume(.job_completed, 3, 1, 0));
    try t.expectEqual(@as(usize, 0), deps.pending_reads);
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectError(error.MissingPublication, cuts.finish(&deps));
    var freed = orderedConsume(.job_completed, 3, 1, 0);
    freed.edge = .after;
    try cuts.publish(&deps, 0, 1, .free, freed);
    var after_read = latest;
    after_read.edge = .after;
    var before_free = freed;
    before_free.edge = .before;
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = after_read, .after = before_free }), log.values[log.count - 1]);
    try cuts.finish(&deps);
    try deps.finish();
}

test "ordered ownership read count cannot wrap under a large caller work allowance" {
    var deps = try v.Dependencies.init(2, std.math.maxInt(u64), null);
    const identity: v.Identity = .{ .domain = .job_selected, .index = 0, .generation = 1 };
    const first = orderedScan(.job_selected, 1, 1, 0);
    try deps.publish(identity, orderedRelease(.job_selected, 1, 0));
    try deps.orderedRead(identity, first);
    deps.relations[0].?.reads = std.math.maxInt(u32);
    try t.expectError(error.WorkBudget, deps.orderedRead(identity, orderedScan(.job_selected, 2, 1, 0)));
    try t.expectEqualDeep(first, deps.pending[0].?.point);
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectError(error.Incomplete, deps.finish());
}

test "ordered ownership delayed second lower sink failure retains every pending credit" {
    var log: Log = .{ .limit = 1 };
    var deps = try v.Dependencies.init(4, 100_000, log.sink());
    const identity: v.Identity = .{ .domain = .job_completed, .index = 3, .generation = 1 };
    for (1..4) |occurrence| try deps.orderedRead(identity, orderedScan(.job_completed, 5, @intCast(occurrence), 3));
    try t.expectEqual(@as(usize, 4), deps.pending_total);
    try t.expectEqual(@as(usize, 3), deps.pending_reads);
    try t.expectEqual(@as(usize, 0), log.count);

    // The first lower succeeds, then the second sink call fails. Publication
    // must not enter compaction or return any of the three read credits.
    const released = orderedRelease(.job_completed, 1, 3);
    try t.expectError(error.DependencyCapacity, deps.publish(identity, released));
    try t.expectEqual(@as(usize, 1), log.count);
    try t.expectEqual(@as(u64, 1), deps.emitted);
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = released, .after = orderedScan(.job_completed, 5, 1, 3) }), log.values[0]);
    try t.expectEqual(@as(usize, 1), deps.live);
    try t.expectEqual(@as(usize, 4), deps.pending_total);
    try t.expectEqual(@as(usize, 4), deps.high_water);
    try t.expectEqual(@as(usize, 3), deps.pending_reads);
    try t.expectEqual(@as(u32, 3), deps.relations[0].?.reads);
    for (0..3) |index| {
        const sample = deps.pending[index].?;
        try t.expectEqualDeep(identity, sample.identity);
        try t.expectEqualDeep(orderedScan(.job_completed, 5, @intCast(index + 1), 3), sample.point);
        try t.expectEqual(index == 0, sample.emitted);
    }
    try t.expect(deps.pending[3] == null);
    try t.expect(deps.failed);
    try t.expectError(error.Incomplete, deps.orderedRead(identity, orderedScan(.job_completed, 6, 1, 3)));
    try t.expectEqual(@as(usize, 4), deps.pending_total);
    try t.expectError(error.Incomplete, deps.finish());
}

test "ordered ownership delayed compaction keeps latest point in a recycled lower array slot" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(5, 100_000, log.sink());
    const other: v.Identity = .{ .domain = .job_selected, .index = 0, .generation = 1 };
    const identity: v.Identity = .{ .domain = .job_completed, .index = 3, .generation = 1 };
    try deps.publish(other, orderedRelease(.job_selected, 1, 0));
    try deps.orderedRead(other, orderedScan(.job_selected, 1, 1, 0));
    const first = orderedScan(.job_completed, 10, 1, 3);
    const second = orderedScan(.job_completed, 10, 2, 3);
    const latest = orderedScan(.job_completed, 11, 1, 3);
    try deps.orderedRead(identity, first);
    try deps.orderedRead(identity, second);
    try t.expectEqual(@as(usize, 5), deps.pending_total);
    try t.expectEqualDeep(first, deps.pending[1].?.point);
    try t.expectEqualDeep(second, deps.pending[2].?.point);

    // Retiring only the unrelated identity creates slot zero without moving
    // either target read. The next actual target read reuses that earlier hole.
    try deps.consume(other, orderedConsume(.job_selected, 2, 1, 0));
    try t.expect(deps.pending[0] == null);
    try t.expectEqual(@as(usize, 3), deps.pending_total);
    try deps.orderedRead(identity, latest);
    try t.expectEqualDeep(latest, deps.pending[0].?.point);
    try t.expectEqualDeep(first, deps.pending[1].?.point);
    try t.expectEqualDeep(second, deps.pending[2].?.point);
    try t.expectEqual(@as(usize, 4), deps.pending_total);
    try t.expectEqual(@as(usize, 3), deps.pending_reads);

    var released = orderedRelease(.job_completed, 1, 3);
    released.operation = 3;
    const lower_start = log.count;
    try deps.publish(identity, released);
    // Lower emission visits physical slots, but representative selection must
    // use actual operation/occurrence order rather than retaining the last slot.
    const physical_points = [_]v.Point{ latest, first, second };
    try t.expectEqual(lower_start + physical_points.len, log.count);
    for (physical_points, 0..) |at, index| try t.expectEqualDeep(@as(v.Dependency, .{ .before = released, .after = at }), log.values[lower_start + index]);
    try t.expectEqual(@as(usize, 1), deps.live);
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectEqual(@as(usize, 1), deps.pending_reads);
    try t.expectEqual(@as(usize, 5), deps.high_water);
    try t.expectEqual(@as(u32, 3), deps.relations[1].?.reads);
    try t.expectEqualDeep(identity, deps.pending[0].?.identity);
    try t.expectEqualDeep(latest, deps.pending[0].?.point);
    try t.expect(deps.pending[0].?.emitted);
    try t.expect(deps.pending[1] == null and deps.pending[2] == null);
    try deps.consume(identity, orderedConsume(.job_completed, 12, 1, 3));
    try t.expectEqual(@as(usize, 0), deps.pending_total);
    try t.expectEqual(@as(usize, 0), deps.pending_reads);
    try deps.finish();
}
