const std = @import("std");
const a = std.testing.allocator;
const planner = @import("sme-planner");
const director = @import("sme-director");
const selectors = @import("sme-selector");
const streaming = @import("sme-streaming");
const trace = @import("sme-trace");
const clock = @import("sme-clock");
const media_fixture = @import("sme-planner-media-fixture");
const fixture = @import("sme-planner-replay-fixture");

fn position(tick: u64) trace.schema.Position {
    return .{ .accepted_control_frame = tick, .control_tick = tick, .input_order = 0 };
}
fn request() trace.Input {
    return .{ .position = position(1), .payload = .{ .request = .{ .request_id = 1, .producer = 1, .producer_order = 1, .context = 1, .payload = .{ .set_state = .{ .state = 11, .priority = 1 } } } } };
}
fn header(media: *media_fixture.LongMedia) trace.Header {
    return .{ .compiler_version = 1, .algorithm_version = planner.algorithm_version, .bank_content_hash = media.sound().audio_hash, .profile = media_fixture.profile().id, .seed = 17, .initial_state_hash = trace.replay.hashPcm("TASK009 standalone source100 state10"), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = media_fixture.profile().hash() };
}
const Consumer = struct {
    service: *streaming.Service,
    director: *director.Director,
    intent: ?director.TransitionIntent = null,
    pub fn computedJobDescriptor(self: *@This(), job: u64) ![]const u8 {
        return self.service.computedJobDescriptor(job);
    }
    pub fn preparePcm(self: *@This(), worker: trace.schema.Worker) !trace.replay.PreparedPcm {
        return self.service.preparePcm(worker);
    }
    pub fn computedBatch(_: *@This(), _: u64, _: trace.schema.BatchKind) !trace.replay.ComputedBatch {
        return error.UnexpectedStandaloneGate;
    }
    pub fn releaseBatch(_: *@This(), _: trace.replay.GateRelease) !trace.replay.GateObservation {
        return error.UnexpectedStandaloneGate;
    }
    pub fn recomputeReadiness(self: *@This(), at: trace.schema.Position, facts: trace.schema.readiness.Facts) !trace.schema.readiness.Projection {
        return self.service.recomputeReadiness(at, facts);
    }
    pub fn inject(self: *@This(), input: trace.Input) !void {
        switch (input.payload) {
            .request => {
                var decisions = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
                try self.director.accept(&.{input}, 0, &decisions);
                self.intent = (try self.director.resolve(input.position.accepted_control_frame, 0, &decisions)) orelse return error.MissingIntent;
            },
            .worker => try self.service.inject(input),
            else => return error.UnexpectedStandaloneInput,
        }
    }
    pub fn verifyReplayComplete(self: *@This()) !void {
        if (self.intent == null) return error.IncompleteTrace;
        try self.service.verifyReplayComplete();
    }
};
const Context = struct {
    service: *streaming.Service,
    director: *director.Director,
    // Open B then A for stable stream generation, snapshot and job identities.
    handles: [2]streaming.Handle,
    pub fn create(media: *media_fixture.LongMedia, graph: *fixture.Graph, replay: bool) !Context {
        const service = try streaming.Service.create(a, media_fixture.profile());
        errdefer service.destroy() catch unreachable;
        service.replay_mode = replay;
        const d = try a.create(director.Director);
        errdefer a.destroy(d);
        try d.init(a, .{ .tables = graph.tables(), .bank_build_id = 1, .seed = 17, .initial_state = 10, .initial_segment = 100, .context = 1 });
        const b = try media.open(service, .{ .generation = 1, .transport_epoch = 1, .group = 1002, .layer = 112, .priority = .optional, .deadline_frame = 325 });
        errdefer service.close(b) catch unreachable;
        const fill = try media.open(service, .{ .generation = 1, .transport_epoch = 1, .group = 1001, .layer = 111, .priority = .imminent_target_fill, .deadline_frame = 200 });
        return .{ .service = service, .director = d, .handles = .{ b, fill } };
    }
    pub fn destroy(self: *Context) void {
        self.service.replay_mode = false;
        var positions: media_fixture.Positions = .{ .frame = 10, .tick = 10 };
        media_fixture.closeUnattached(self.service, &self.handles, &positions) catch unreachable;
        self.service.destroy() catch unreachable;
        a.destroy(self.director);
    }
    fn bindings(self: *const Context, media: *media_fixture.LongMedia) [2]planner.StreamBinding {
        return .{
            .{ .sound = media.sound().key.id, .layer = 111, .segment = 101, .cue = 201, .source_cursor = 0, .handle = self.handles[1] },
            .{ .sound = media.sound().key.id, .layer = 112, .segment = 102, .cue = 203, .source_cursor = 0, .handle = self.handles[0] },
        };
    }
};
fn solve(graph: *fixture.Graph, intent: director.TransitionIntent, readiness: *const planner.ReadinessSnapshot, output: *planner.TransitionPlan, rows: []trace.ScheduleEntry) !usize {
    const solver = try a.create(planner.Planner);
    defer a.destroy(solver);
    try solver.init(a, graph.tables(), .{ .planner_minimum_window_frames = 512 }, 1, 1);
    defer solver.deinit();
    const query: planner.Query = .{ .intent = intent, .source_segment = 100, .source_clock = clock.Clock.init(try graph.tempo.map(), 0), .request_position = request().position, .position = position(4), .frontier = .{ .earliest_submit_frame = 5 }, .context = 1, .asset_generation = 1, .transport_epoch = 1, .plan_id = 1, .plan_epoch = 1, .readiness = readiness };
    var log: planner.PlannerTrace = .{ .records = rows };
    try solver.plan(query, output, &log);
    try solver.verifyPcm(query, output);
    try log.requireComplete();
    return log.count;
}
// Encode the complete active plan, never native padding or undefined capacity.
fn canonicalPlan(buffer: []u8, plan: *const planner.TransitionPlan) ![]const u8 {
    // This legacy ReplayInputV2 fixture has no live-ring loop proof input.
    // Preserve its exact canonical bytes and reject the new unsupported mode.
    if (plan.source_tail_pcm_mode != .contiguous or plan.source_tail_obligation != null) return error.UnsupportedCapability;
    var encoder: trace.codec.Encoder = .{ .bytes = buffer };
    inline for (std.meta.fields(planner.TransitionPlan)) |field| {
        if (comptime std.mem.eql(u8, field.name, "source_tail_pcm_mode") or std.mem.eql(u8, field.name, "source_tail_obligation")) continue;
        if (comptime std.mem.eql(u8, field.name, "phases")) {
            try encoder.put(plan.phases.count);
            for (plan.phases.slice()) |value| try encoder.put(value);
        } else if (comptime std.mem.eql(u8, field.name, "required_chunks")) {
            try encoder.put(plan.required_chunks.count);
            for (plan.required_chunks.slice()) |value| try encoder.put(value);
        } else if (comptime std.mem.eql(u8, field.name, "readiness")) {
            for (plan.readiness[0..plan.readiness_count]) |value| try encoder.put(value);
        } else try encoder.put(@field(plan, field.name));
    }
    return buffer[0..encoder.offset];
}
const Variant = enum { same_inputs, changed_pcm, changed_descriptor, changed_readiness, changed_readiness_frame, missing_worker_b, missing_worker_a, missing_readiness_a, missing_readiness_b };

test "actual reversed workers ReplayInputV2 reproduce complete planner and canonical additive schedule" {
    std.debug.print("TASK009 worker replay: producing original 700800-frame six-channel LongMedia once\n", .{});
    const preparation = try streaming.Service.create(a, media_fixture.profile());
    defer preparation.destroy() catch unreachable;
    const media = try media_fixture.LongMedia.create(a, preparation);
    defer media.destroy() catch unreachable;
    const graph = try fixture.Graph.create(a, media.tables());
    defer graph.destroy();
    std.debug.print("TASK009 worker replay: media ready, decoded bytes={d}, chunks={d}, seeks={d}\n", .{ media_fixture.decoded_bytes, media.sound().chunks.count, media.sound().seeks.count });
    const baseline = try a.create(planner.TransitionPlan);
    defer a.destroy(baseline);
    const observed = try a.create(planner.ReadinessSnapshot);
    defer a.destroy(observed);
    var events: [5]trace.Input = undefined;
    events[0] = request();
    var live = try Context.create(media, graph, false);
    defer live.destroy();
    var live_consumer: Consumer = .{ .service = live.service, .director = live.director };
    try live_consumer.inject(events[0]);
    const job_b = (try live.service.request(live.handles[0])).?;
    try std.testing.expectEqual(job_b, (try live.service.workerOne()).?);
    const accepted_b = (try live.service.acceptCompleted(position(2))).?;
    try std.testing.expect(!accepted_b.stale);
    events[1] = accepted_b.input;
    const job_a = (try live.service.request(live.handles[1])).?;
    try std.testing.expectEqual(job_a, (try live.service.workerOne()).?);
    const accepted_a = (try live.service.acceptCompleted(position(3))).?;
    try std.testing.expect(!accepted_a.stale);
    events[2] = accepted_a.input;
    try std.testing.expectEqual(@as(u64, 1), job_b);
    try std.testing.expectEqual(@as(u64, 2), job_a);
    try std.testing.expectEqual(trace.schema.Readiness.ready, events[1].payload.worker.state);
    try std.testing.expectEqual(trace.schema.Readiness.ready, events[2].payload.worker.state);
    const bindings = live.bindings(media);
    try observed.collect(live.service, &bindings, position(4), 1, live_consumer.intent.?.request_epoch);
    @memcpy(events[3..5], observed.observations[0..2]);
    var expected_rows: [4]trace.ScheduleEntry = undefined;
    const expected_count = try solve(graph, live_consumer.intent.?, observed, baseline, &expected_rows);
    try std.testing.expectEqual(@as(usize, 2), expected_count);
    try std.testing.expectEqualDeep(planner.Score{ .sync_penalty = 0, .readiness_penalty = 0, .authored_rank = 7, .audible_frame = 200, .source_cue_id = 200, .fill_route_id = 400, .target_cue_id = 203, .target_segment_id = 102 }, baseline.score);
    try std.testing.expectEqual(trace.schema.Reason.score_lost, expected_rows[1].planner_candidate.reason);
    try std.testing.expectEqual(@as(u8, 3), expected_rows[1].planner_candidate.score_loser_column);
    try std.testing.expectEqual(@as(u64, 512), events[1].payload.worker.available_frames);
    try std.testing.expectEqual(@as(u64, 512), events[2].payload.worker.available_frames);
    try std.testing.expectEqual(@as(u64, 200), baseline.execute_frame);
    try std.testing.expectEqual(@as(u64, 325), baseline.target_start_frame);
    try std.testing.expectEqual(@as(u16, 2), baseline.phases.count);
    try std.testing.expectEqual(@as(u16, 2), baseline.readiness_count);
    try std.testing.expect(baseline.required_chunks.count > 0);
    try std.testing.expect(!baseline.requires_pcm_recheck);
    try std.testing.expectEqual(@as(u64, 0), live.director.selectors[0].revision);
    var input_buffer: [8192]u8 = undefined;
    const encoded = try trace.encode(trace.Input, &input_buffer, header(media), &events);
    var decoded = try trace.decode(trace.Input, a, encoded, events.len);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(&events, decoded.records);
    var expected_plan_buffer: [32768]u8 = undefined;
    const expected_plan = try canonicalPlan(&expected_plan_buffer, baseline);
    var expected_schedule_buffer: [4096]u8 = undefined;
    const expected_schedule = try trace.encode(trace.ScheduleEntry, &expected_schedule_buffer, header(media), expected_rows[0..expected_count]);
    for (events) |input| try std.testing.expect(input.payload != .admission);
    std.debug.print("TASK009 standalone live worker order B={d}, A={d}; accepted frames=2,3; readiness frame=4 tick=4 orders=0,1\n", .{ job_b, job_a });
    std.debug.print("TASK009 ReplayInputV2 bytes={d} hex={x}\n", .{ encoded.len, encoded });
    std.debug.print("TASK009 canonical plan bytes={d} hex={x}\n", .{ expected_plan.len, expected_plan });
    std.debug.print("TASK009 additive ScheduleEntry bytes={d} hex={x}\n", .{ expected_schedule.len, expected_schedule });
    for (0..std.meta.fields(Variant).len) |variant_index| {
        const variant: Variant = @enumFromInt(variant_index);
        var replay = try Context.create(media, graph, true);
        defer replay.destroy();
        try std.testing.expectEqual(job_b, (try replay.service.request(replay.handles[0])).?);
        try std.testing.expectEqual(job_a, (try replay.service.request(replay.handles[1])).?);
        // Both genuine jobs exist. Priority actually completes A before B.
        try std.testing.expectEqual(job_a, (try replay.service.workerOne()).?);
        try std.testing.expectEqual(job_b, (try replay.service.workerOne()).?);
        try std.testing.expectEqual(@as(u64, 0), (try replay.service.ringFor(replay.handles[0])).available());
        try std.testing.expectEqual(@as(u64, 0), (try replay.service.ringFor(replay.handles[1])).available());
        var changed: [5]trace.Input = undefined;
        @memcpy(&changed, decoded.records);
        switch (variant) {
            .changed_pcm => changed[1].payload.worker.content_hash[0] ^= 1,
            .changed_descriptor => changed[1].payload.worker.job_descriptor_hash[0] ^= 1,
            .changed_readiness => {
                changed[3].payload.readiness_snapshot.facts.pcm_end -= 1;
                changed[3].payload.readiness_snapshot.facts.available_frames -= 1;
                changed[3].payload.readiness_snapshot.expected.watermark_frames -= 1;
            },
            .changed_readiness_frame => {
                changed[3].position.accepted_control_frame += 1;
                changed[4].position.accepted_control_frame += 1;
            },
            else => {},
        }
        var filtered: [5]trace.Input = undefined;
        var count: usize = 0;
        for (changed, 0..) |input, i| {
            if ((variant == .missing_worker_b and i == 1) or (variant == .missing_worker_a and i == 2) or (variant == .missing_readiness_a and i == 3) or (variant == .missing_readiness_b and i == 4)) continue;
            filtered[count] = input;
            count += 1;
        }
        var consumer: Consumer = .{ .service = replay.service, .director = replay.director };
        var driver = try trace.replay.Driver.init(decoded.header, header(media), filtered[0..count]);
        _ = try driver.injectTick(1, &consumer);
        if (variant == .changed_pcm or variant == .changed_descriptor) {
            try std.testing.expectError(error.HashMismatch, driver.injectTick(2, &consumer));
            try std.testing.expectError(error.IncompleteTrace, driver.finish(&consumer));
        } else {
            _ = try driver.injectTick(2, &consumer);
            _ = try driver.injectTick(3, &consumer);
            const next = try a.create(planner.ReadinessSnapshot);
            defer a.destroy(next);
            const next_bindings = replay.bindings(media);
            // Already decoded/accepted PCM never substitutes for missing facts.
            try std.testing.expectError(error.IncompleteTrace, next.collect(replay.service, &next_bindings, position(4), 1, consumer.intent.?.request_epoch));
            if (variant == .changed_readiness) {
                try std.testing.expectError(error.ReplayMismatch, driver.injectTick(4, &consumer));
            } else if (variant == .changed_readiness_frame) {
                try std.testing.expectError(error.ReadinessMismatch, driver.injectTick(4, &consumer));
            } else if (variant == .missing_worker_a or variant == .missing_worker_b) {
                try std.testing.expectError(error.ResourceNotPrepared, driver.injectTick(4, &consumer));
                try std.testing.expectError(error.IncompleteTrace, driver.finish(&consumer));
            } else {
                _ = try driver.injectTick(4, &consumer);
                if (variant == .missing_readiness_a or variant == .missing_readiness_b) {
                    try std.testing.expectError(error.IncompleteTrace, next.collect(replay.service, &next_bindings, position(4), 1, consumer.intent.?.request_epoch));
                    try std.testing.expect(!next.complete);
                    const rejected = try a.create(planner.TransitionPlan);
                    defer a.destroy(rejected);
                    var rejected_rows: [4]trace.ScheduleEntry = undefined;
                    try std.testing.expectError(error.IncompleteTrace, solve(graph, consumer.intent.?, next, rejected, &rejected_rows));
                } else {
                    try next.collect(replay.service, &next_bindings, position(4), 1, consumer.intent.?.request_epoch);
                    try std.testing.expectEqualDeep(observed.observations[0..observed.count], next.observations[0..next.count]);
                    try driver.finish(&consumer);
                    const actual = try a.create(planner.TransitionPlan);
                    defer a.destroy(actual);
                    var rows: [4]trace.ScheduleEntry = undefined;
                    const row_count = try solve(graph, consumer.intent.?, next, actual, &rows);
                    inline for (planner.score_fields) |field| try std.testing.expectEqual(@field(baseline.score, field), @field(actual.score, field));
                    try std.testing.expectEqualDeep(baseline.phases.slice(), actual.phases.slice());
                    try std.testing.expectEqualDeep(baseline.required_chunks.slice(), actual.required_chunks.slice());
                    try std.testing.expectEqualDeep(baseline.readiness[0..baseline.readiness_count], actual.readiness[0..actual.readiness_count]);
                    var actual_buffer: [32768]u8 = undefined;
                    try std.testing.expectEqualSlices(u8, expected_plan, try canonicalPlan(&actual_buffer, actual));
                    var schedule_buffer: [4096]u8 = undefined;
                    try std.testing.expectEqualSlices(u8, expected_schedule, try trace.encode(trace.ScheduleEntry, &schedule_buffer, header(media), rows[0..row_count]));
                    try std.testing.expectEqual(@as(u64, 0), replay.director.selectors[0].revision);
                }
            }
        }
        std.debug.print("TASK009 replay variant {s}: checked; actual worker order A={d}, B={d}\n", .{ @tagName(variant), job_a, job_b });
    }
}
