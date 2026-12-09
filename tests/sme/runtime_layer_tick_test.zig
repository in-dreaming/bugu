//! Adapter consumers only. Public parameter ownership is a separate pending gate.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const layers = @import("sme-layers");
const spans = @import("sme-layer-spans");
const fixture = @import("sme-runtime-v1-fixture");
const t = std.testing;
const a = t.allocator;

fn expectPreparedTerminalEqual(expected: *const layers.PreparedTerminal, actual: *const layers.PreparedTerminal) !void {
    try t.expect(expected.track_count <= expected.tracks.len);
    try t.expect(actual.track_count <= actual.tracks.len);
    try t.expectEqualDeep(expected.program, actual.program);
    try t.expectEqual(expected.track_count, actual.track_count);
    try t.expectEqual(expected.release_frontier, actual.release_frontier);
    // Only the published prefix is initialized; the unused tail is not a result.
    for (expected.tracks[0..expected.track_count], actual.tracks[0..actual.track_count]) |left, right| {
        try t.expectEqualDeep(left, right);
    }
}

test "prepared terminal comparison ignores unused tracks" {
    const track: spans.Terminal = .{ .reason = .completed, .frame = 64, .release_frontier = 65, .elapsed_source_frames = 8, .gain_bits = @bitCast(@as(f32, 0.375)), .audible = true };
    const unused: spans.Terminal = .{ .reason = .stopped, .frame = 128, .release_frontier = 129, .elapsed_source_frames = 16, .gain_bits = @bitCast(@as(f32, 0.5)), .audible = false };
    var expected: layers.PreparedTerminal = .{ .program = .{ .context = 1, .index = 2, .generation = 3 }, .tracks = @splat(track), .track_count = 1, .release_frontier = 65 };
    var actual: layers.PreparedTerminal = .{ .program = expected.program, .tracks = @splat(unused), .track_count = 1, .release_frontier = expected.release_frontier };
    actual.tracks[0] = track;
    try expectPreparedTerminalEqual(&expected, &actual);

    expected.track_count = 0;
    actual.track_count = 0;
    actual.tracks[0] = unused;
    try expectPreparedTerminalEqual(&expected, &actual);
}

const Consumer = struct {
    run: *fixture.Run,
    controller: layers.LayerController,
    use_tick: bool,
    submitted: ?layers.PreparedSubmission = null,
    terminal: ?layers.PreparedTerminal = null,
    installation: ?layers.PreparedInstallation = null,
    saved_tick: ?rt.ControlRuntime.TickV1 = null,
    error_seen: ?anyerror = null,
    reject_publish: bool = false,
    checked_publish: bool = false,

    fn create(use_tick: bool) !*Consumer {
        const run = try fixture.Run.create(.{ .control_driver = .integrated, .quantum_frames = 64 });
        errdefer run.finish() catch {};
        try run.load();
        _ = try run.start();
        const generation = run.owner.generation.?;
        const segment = generation.loaded.tables.segments[generation.director.?.committed_segment];
        const binding: layers.Binding = .{ .layer = generation.loaded.tables.layers[segment.layers.first], .ordinal = 0, .ramps = .{ .release = .{ .frames = 8 } } };
        var controller = try layers.LayerController.initPrepared(a, .{ .group = run.owner.active_group.?, .context = run.owner.config.context, .bank_generation = generation.runtime_generation }, &.{binding}, generation.loaded.tables.curves, generation.loaded.tables.curve_points, generation.loaded.tables.platforms[generation.loaded.metadata.profile], .{}, .{});
        errdefer controller.deinit() catch {};
        const self = try a.create(Consumer);
        self.* = .{ .run = run, .controller = controller, .use_tick = use_tick };
        if (use_tick) run.owner.test_tick_hook = .{ .context = self, .call = hook };
        return self;
    }
    fn hook(raw: *anyopaque, stage: audio.music.MusicRuntime.TickStage) void {
        const self: *Consumer = @ptrCast(@alignCast(raw));
        const scope = self.run.owner.tick_scope.?;
        if (stage == .before_music_publish and self.reject_publish) {
            _ = scope.layerProgramAnchor(self.controller.instance.group, self.run.renderer.renderFrame(), self.run.owner.config.context, 1, null) catch |err| {
                if (err != error.InvalidState) self.error_seen = err;
                self.checked_publish = err == error.InvalidState;
                return;
            };
            self.error_seen = error.WrongPhaseAccepted;
        }
        if (stage != .after_prepare or self.error_seen != null) return;
        self.saved_tick = scope;
        self.work(scope) catch |err| {
            self.error_seen = err;
        };
    }
    fn work(self: *Consumer, control: anytype) !void {
        const polled = try self.controller.pollPrepared(control);
        if (polled.terminal) |terminal| self.terminal = terminal;
        for (polled.installations[0..polled.installation_count]) |installation| {
            if (self.installation != null) return error.DuplicateInstallation;
            self.installation = installation;
        }
        if (self.submitted != null or self.run.owner.shutdown_requested.load(.acquire)) return;
        const observed = try control.musicVoiceObservation(self.controller.instance.group);
        const plan = self.run.owner.next_plan_id;
        self.run.owner.next_plan_id = try std.math.add(u64, plan, 1);
        self.submitted = try self.controller.submitPreparedTargets(control, &.{.{ .layer_id = self.controller.bindings[0].layer.key.id, .target = .{ .gain = 0.375 } }}, .{
            .execute_frame = try control.earliestPlanFrame(),
            .plan_id = plan,
            .plan_epoch = 1,
            .input_order = plan,
            .bank_generation = observed.generation,
            .transport_epoch = observed.transport_epoch,
            .mutation_epoch = observed.mutation_epoch,
        });
    }
    fn pump(self: *Consumer) !void {
        if (!self.use_tick) try self.work(self.run.control);
        try self.run.pump();
        if (self.error_seen) |err| return err;
    }
    fn destroy(self: *Consumer) !void {
        // Always remove test callbacks before any assertion can unwind a fixture.
        self.run.owner.test_tick_hook = null;
        try self.run.owner.shutdown();
        for (0..8) |_| {
            try self.run.pump();
            const samples = try self.run.render(64);
            a.free(samples);
            _ = try self.controller.pollPrepared(self.run.control);
        }
        try self.controller.deinit();
        try self.run.finish();
        a.destroy(self);
    }
};

test "prepared gain TickV1 and standalone adapters retain identical actual PCM and terminals" {
    const standalone = try Consumer.create(false);
    defer standalone.destroy() catch |err| std.debug.print("standalone layer cleanup: {s}\n", .{@errorName(err)});
    const owned = try Consumer.create(true);
    defer owned.destroy() catch |err| std.debug.print("owned layer cleanup: {s}\n", .{@errorName(err)});
    for (0..8) |_| {
        try standalone.pump();
        try owned.pump();
        const left = try standalone.run.render(64);
        defer a.free(left);
        const right = try owned.run.render(64);
        defer a.free(right);
        try t.expectEqualSlices(f32, left, right);
    }
    try standalone.pump();
    try owned.pump();
    try t.expect(owned.submitted.? == .scheduled);
    try expectPreparedTerminalEqual(&standalone.terminal.?, &owned.terminal.?);
    try t.expectEqualDeep(standalone.installation.?, owned.installation.?);
    try t.expect(owned.installation.?.phase != null and owned.installation.?.rejection == null);
    try t.expectEqual(owned.controller.last_plan_id, owned.installation.?.phase.?.token.plan_id.value());
    try t.expectEqual(owned.submitted.?.scheduled.program, owned.installation.?.program);
    try t.expectEqual(owned.installation.?.program, owned.terminal.?.program);
    try t.expectEqual(@as(u16, 1), owned.terminal.?.track_count);
    try t.expectEqual(spans.TerminalReason.completed, owned.terminal.?.tracks[0].reason);
    try t.expectEqual(@as(f32, 0.375), @as(f32, @bitCast(owned.terminal.?.tracks[0].gain_bits)));
    try t.expectEqual(@as(usize, 0), owned.controller.preparedUsage().owned_programs);
}

test "owned gain wrappers reject expired and publication phase tokens before mutation" {
    const owned = try Consumer.create(true);
    defer owned.destroy() catch |err| std.debug.print("owned layer cleanup: {s}\n", .{@errorName(err)});
    owned.reject_publish = true;
    try owned.pump();
    try t.expect(owned.checked_publish);
    const scope = owned.saved_tick.?;
    try t.expectError(error.InvalidState, scope.musicVoiceObservation(owned.controller.instance.group));
    try t.expectError(error.InvalidState, scope.earliestPlanFrame());
    try t.expectError(error.InvalidState, scope.layerProgramAnchor(owned.controller.instance.group, 0, 1, 1, null));
    const program = owned.submitted.?.scheduled.program;
    try t.expectError(error.InvalidState, scope.layerProgramObservation(program));
    try t.expectError(error.InvalidState, scope.layerProgramResult(program));
    try t.expectError(error.InvalidState, scope.releaseLayerProgram(program));
    try t.expectEqual(@as(usize, 1), (try owned.run.control.layerProgramUsage()).programs);
}
