//! Narrow public DIRECT crossfade plus accepted-only owned layer gain.
//! All media comes from authored WAV through the normal compiler and file-backed
//! Worker. Expected PCM uses independent full decodes and scalar envelopes.
const std = @import("std");
const f = @import("runtime_stream_crossfade_fixture.zig");
const gain_fixture = @import("sme-runtime-layer-gain-fixture");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const music = f.music;
const rt = f.rt;
const a = std.testing.allocator;
const t = std.testing;
const parameter = music.MusicParameterId.fromName("gain-driver") catch unreachable;
const unbound_parameter = music.MusicParameterId.fromName("unbound-driver") catch unreachable;
const ramp_frames: u64 = 512;
const source_db = [_]f32{ -3, -6, -9, -12 };
const target_db = [_]f32{ -12, -9, -6, -3 };
const curve_max = [_]f64{ 0.25, 0.5, 0.75, 1 };
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
const CrossfadeBinding = std.meta.Child(@FieldType(@FieldType(music.MusicRuntimeConfigV1, "crossfade"), "bindings"));
const linear = [_]CrossfadeBinding{.{ .transition_id = f.transition_id, .curve = .linear }};
const equal_power = [_]CrossfadeBinding{.{ .transition_id = f.transition_id, .curve = .equal_power }};

fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    if (std.mem.indexOf(u8, text.*, old) == null) return error.MissingAuthoredText;
    const changed = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = changed;
}
// The same original CC0 pulse definitions as the existing fixture. This is
// source WAV generation, not PCM injected into Render or a compiled-bank patch.
const Sources = struct {
    reads: usize = 0,
    fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
        std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
    }
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, source: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        const paths = [_][]const u8{ "calm-a.wav", "calm-b.wav", "active-a.wav", "active-b.wav", "sfx.wav" };
        const pulse = for (paths, f.source.pulses) |path, value| {
            if (std.mem.eql(u8, path, source.path)) break value;
        } else return error.SourceReadFailed;
        const size = 44 + f.source.segment_frames * 2;
        if (size > limit) return error.ResourceLimitExceeded;
        const bytes = try allocator.alloc(u8, size);
        @memset(bytes, 0);
        @memcpy(bytes[0..4], "RIFF");
        put(u32, bytes, 4, size - 8);
        @memcpy(bytes[8..12], "WAVE");
        @memcpy(bytes[12..16], "fmt ");
        put(u32, bytes, 16, 16);
        put(u16, bytes, 20, 1);
        put(u16, bytes, 22, 1);
        put(u32, bytes, 24, 48000);
        put(u32, bytes, 28, 96000);
        put(u16, bytes, 32, 2);
        put(u16, bytes, 34, 16);
        @memcpy(bytes[36..40], "data");
        put(u32, bytes, 40, size - 44);
        for (0..f.source.segment_frames) |frame| {
            const phase = frame % pulse.period;
            const value: i16 = if (phase < pulse.onset or phase >= pulse.onset + 8) 0 else if (phase < pulse.onset + 4) pulse.amplitude else -pulse.amplitude;
            put(i16, bytes, 44 + frame * 2, value);
        }
        self.reads += 1;
        return bytes;
    }
};
fn build() ![]u8 {
    var text = try f.sourceText(.{});
    defer a.free(text);
    try replace(&text, "\"bus\",\"streaming\"", "\"bus\",\"streaming\",\"curves\",\"logic\"");
    for ([_][]const u8{ "calm", "active" }, 0..) |name, segment| for (0..4) |ordinal| {
        const old = try std.fmt.allocPrint(a, "id=\"public-{s}-{d}\"\nsegment=\"early-{s}-segment\"", .{ name, ordinal, name });
        defer a.free(old);
        const new = try std.fmt.allocPrint(a, "{s}\ngain_db={d}\ngain_curve=\"gain-{d}\"", .{ old, if (segment == 0) source_db[ordinal] else target_db[ordinal], ordinal });
        defer a.free(new);
        try replace(&text, old, new);
    };
    var authored: std.Io.Writer.Allocating = .init(a);
    defer authored.deinit();
    try authored.writer.writeAll(text);
    try authored.writer.writeAll("\n[[parameters]]\nid=\"gain-driver\"\nminimum=0\nmaximum=1\ninitial=1\nattack_frames=0\nrelease_frames=0\n\n[[parameters]]\nid=\"unbound-driver\"\nminimum=0\nmaximum=1\ninitial=1\nattack_frames=0\nrelease_frames=0\n");
    for (curve_max, 0..) |maximum, ordinal| try authored.writer.print("\n[[curves]]\nid=\"gain-{d}\"\npoints={{first={d},count=2}}\n[[curve_points]]\nid=\"gain-{d}-zero\"\nposition=0\nvalue=0\n[[curve_points]]\nid=\"gain-{d}-maximum\"\nposition=1\nvalue={d}\n", .{ ordinal, ordinal * 2, ordinal, ordinal, maximum });
    try authored.writer.writeAll(gain_fixture.logic_source);
    var sources: Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&registry);
    try @import("sme-selection-compiler").install(&registry);
    try @import("sme-transition-compiler").install(&registry);
    try @import("sme-bus-compiler").install(&registry);
    try @import("sme-curve-compiler").install(&registry);
    try @import("sme-logic-compiler").install(&registry);
    var result = try registry.buildSource(a, authored.written());
    errdefer result.deinit();
    try t.expectEqual(@as(usize, 5), sources.reads);
    a.free(result.report.storage_decisions);
    return result.bytes;
}
fn bindings() [8]music.MusicLayerGainBindingV1 {
    var list: [8]music.MusicLayerGainBindingV1 = undefined;
    for (f.source_layer_ids ++ f.target_layer_ids, &list) |id, *binding| binding.* = .{ .layer = @enumFromInt(id), .parameter = parameter, .ramps = .{ .attack = .{ .frames = ramp_frames }, .release = .{ .frames = ramp_frames } } };
    return list;
}
fn config(curve: f.Curve, list: []const music.MusicLayerGainBindingV1) music.MusicRuntimeConfigV1 {
    var value = f.default_config;
    value.streaming_reservation = .release_profile;
    value.crossfade.bindings = if (curve == .linear) &linear else &equal_power;
    value.layer_gain = .{ .bindings = list, .parameter_sampling = .accepted_only };
    return value;
}
const Receipts = struct {
    const Entry = struct { ticket: Ticket, accepted: usize = 0, terminal: ?Terminal = null };
    entries: [16]Entry = undefined,
    count: usize = 0,
    fn add(self: *Receipts, ticket: Ticket) !usize {
        if (self.count == self.entries.len) return error.ReceiptCapacity;
        const index = self.count;
        self.entries[index] = .{ .ticket = ticket };
        self.count += 1;
        return index;
    }
    fn collect(self: *Receipts, run: *f.Run) !void {
        while (try run.owner.pollReceiptV1()) |receipt| {
            const entry = for (self.entries[0..self.count]) |*candidate| {
                if (std.meta.eql(candidate.ticket, receipt.ticket)) break candidate;
            } else return error.UnexpectedReceipt;
            switch (receipt.event) {
                .accepted => {
                    entry.accepted += 1;
                    try t.expectEqual(@as(usize, 1), entry.accepted);
                },
                .terminal => |terminal| {
                    try t.expect(entry.terminal == null);
                    entry.terminal = terminal;
                },
            }
        }
    }
    fn executed(self: *const Receipts, index: usize) !music.PhaseReceipt {
        const entry = self.entries[index];
        try t.expectEqual(@as(usize, 1), entry.accepted);
        const terminal = entry.terminal orelse return error.MissingTerminal;
        try t.expect(terminal == .executed);
        return terminal.executed;
    }
    fn rejected(self: *const Receipts, index: usize, reason: music.MusicRuntimeFailureV1) !void {
        const entry = self.entries[index];
        try t.expectEqual(@as(usize, 1), entry.accepted);
        const terminal = entry.terminal orelse return error.MissingTerminal;
        try t.expect(terminal == .rejected);
        try t.expectEqual(reason, terminal.rejected);
    }
    fn complete(self: *const Receipts) !void {
        for (self.entries[0..self.count]) |entry| {
            try t.expectEqual(@as(usize, 1), entry.accepted);
            try t.expect(entry.terminal != null);
        }
    }
};
const Envelope = struct {
    install: u64,
    value: f64,
    fn gain(self: Envelope, initial: f64, ordinal: usize, frame: u64) f64 {
        const progress = @as(f64, @floatFromInt(@min(frame -| self.install, ramp_frames))) / @as(f64, @floatFromInt(ramp_frames));
        return initial + (self.value * curve_max[ordinal] - initial) * progress;
    }
};
const Oracle = struct {
    decoded: f.Oracle,
    curve: f.Curve,
    source_start: ?u64 = null,
    onset: ?u64 = null,
    source_gain: ?Envelope = null,
    target_gain: ?Envelope = null,
    ramp_samples: usize = 0,
    overlap_samples: usize = 0,
    authored_target_samples: usize = 0,
    target_ramp_samples: usize = 0,
    audible_samples: usize = 0,
    fn initial(target: bool, ordinal: usize) f64 {
        return std.math.pow(f64, 10, @as(f64, (if (target) target_db else source_db)[ordinal]) / 20);
    }
    fn sum(self: *const Oracle, target: bool, cursor: u64, frame: u64) f64 {
        var total: f64 = 0;
        for (self.decoded.samples, 0..) |samples, ordinal| {
            var gain = initial(target, ordinal);
            if (if (target) self.target_gain else self.source_gain) |envelope| {
                // group_stop at B freezes the actual source-layer cursor before
                // capturing sample B; only the group release advances afterward.
                const local_frame = if (!target and self.onset != null) @min(frame, self.onset.?) else frame;
                gain = envelope.gain(gain, ordinal, local_frame);
            }
            total += @as(f64, samples[@intCast(cursor % f.loop_frames)]) * gain;
        }
        return total;
    }
    fn check(self: *Oracle, before: u64, pcm: []const f32) !void {
        for (0..pcm.len / 2) |offset| {
            const frame = before + offset;
            var expected: f64 = 0;
            if (self.source_start) |start| if (frame >= start) {
                if (self.onset) |onset| {
                    if (frame >= onset) {
                        const elapsed = frame - onset;
                        const progress = @as(f64, @floatFromInt(@min(elapsed, f.fade_frames))) / @as(f64, @floatFromInt(f.fade_frames));
                        const source_weight = if (self.curve == .linear) 1 - progress else @cos(std.math.pi * progress / 2);
                        const target_weight = if (self.curve == .linear) progress else @sin(std.math.pi * progress / 2);
                        expected = source_weight * self.sum(false, frame - start, frame) + target_weight * self.sum(true, elapsed, frame);
                        self.overlap_samples += @intFromBool(elapsed < f.fade_frames);
                        self.authored_target_samples += @intFromBool(self.target_gain == null or frame < self.target_gain.?.install);
                        if (self.target_gain) |gain| self.target_ramp_samples += @intFromBool(frame >= gain.install and frame < gain.install + ramp_frames and elapsed < f.fade_frames);
                    } else expected = self.sum(false, frame - start, frame);
                } else expected = self.sum(false, frame - start, frame);
                if (self.source_gain) |gain| self.ramp_samples += @intFromBool(frame >= gain.install and frame < gain.install + ramp_frames and (self.onset == null or frame < self.onset.?));
            };
            const sample: f32 = @floatCast(expected * @sqrt(@as(f64, 0.5)));
            try t.expectApproxEqAbs(sample, pcm[offset * 2], 0.00002);
            try t.expectApproxEqAbs(sample, pcm[offset * 2 + 1], 0.00002);
            self.audible_samples += @intFromBool(@abs(sample) > 0.00001);
        }
    }
};
fn tick(files: *f.Files, receipts: *Receipts) !void {
    try files.run.pump();
    try receipts.collect(files.run);
}
fn render(files: *f.Files, oracle: *Oracle, frames: u32) !void {
    const before = files.run.renderer.renderFrame();
    const pcm = try files.render(frames);
    defer a.free(pcm);
    try oracle.check(before, pcm);
}
fn renderTo(files: *f.Files, receipts: *Receipts, oracle: *Oracle, end: u64) !void {
    if (end < files.run.renderer.renderFrame() or (end - files.run.renderer.renderFrame()) % 32 != 0) return error.InvalidFixtureFrame;
    while (files.run.renderer.renderFrame() < end) {
        try files.workerDrain();
        try tick(files, receipts);
        try render(files, oracle, @intCast(@min(@as(u64, 256), end - files.run.renderer.renderFrame())));
        try tick(files, receipts);
    }
}
fn prepare(files: *f.Files, receipts: *Receipts, oracle: *Oracle) !void {
    for (0..32) |_| {
        try files.workerDrain();
        try tick(files, receipts);
        if (files.run.owner.pending != null) return;
        try render(files, oracle, 32);
        try tick(files, receipts);
    }
    return error.NoPublishedTransition;
}
fn begin(files: *f.Files, receipts: *Receipts, oracle: *Oracle) !music.PhaseReceipt {
    try files.load();
    const index = try receipts.add(try files.run.owner.start(files.run.bank.?, f.state_source));
    try tick(files, receipts);
    try prepare(files, receipts, oracle);
    oracle.source_start = files.run.owner.pending.?.transition.?.cursor.phases.items[0].execute_frame;
    try renderTo(files, receipts, oracle, oracle.source_start.? + 64);
    const result = try receipts.executed(index);
    try t.expectEqual(oracle.source_start.?, result.effective_frame);
    return result;
}
fn transition(files: *f.Files, receipts: *Receipts, oracle: *Oracle) !usize {
    const index = try receipts.add(try files.run.owner.submitV1(files.run.bank.?, .{ .set_state = .{ .state = f.state_target } }));
    try tick(files, receipts);
    try prepare(files, receipts, oracle);
    const pending = files.run.owner.pending.?;
    try t.expectEqual(@as(u16, 1), pending.transition.?.cursor.phases.count);
    try t.expect(pending.transition.?.crossfade != null);
    oracle.onset = pending.transition.?.cursor.phases.items[0].execute_frame;
    try t.expectEqual(oracle.source_start.? + f.exit_frame, oracle.onset.?);
    return index;
}
fn stopAndDrain(files: *f.Files, receipts: *Receipts) !void {
    const index = try receipts.add(try files.run.owner.submitV1(files.run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, receipts);
    for (0..32) |_| {
        try files.step(256);
        try receipts.collect(files.run);
        const status = try files.run.owner.drainStatusV1();
        if (status.active_music_groups + status.retired_music_groups + status.pending_plans + status.prepared_stream_windows + status.in_flight_requests + status.queued_requests + status.live_instances + status.layer_controller_lifetimes == 0) {
            _ = try receipts.executed(index);
            try receipts.complete();
            try t.expectEqual(@as(u32, 16384), files.run.owner.ingress.credits.load(.acquire));
            try t.expectEqual(@as(usize, 0), (try files.run.control.layerProgramUsage()).programs);
            try t.expectEqual(@as(usize, 0), files.run.renderer.activeVoiceCount());
            return;
        }
    }
    return error.MusicDidNotDrain;
}
fn composition(curve: f.Curve) !void {
    const bytes = try build();
    defer a.free(bytes);
    const list = bindings();
    const files = try f.Files.createFromBytesWithOwnerAllocator(.{ .curve = curve }, bytes, config(curve, &list), a);
    defer files.finish() catch unreachable;
    var oracle: Oracle = .{ .decoded = try f.Oracle.decode(bytes), .curve = curve };
    defer oracle.decoded.deinit();
    var receipts: Receipts = .{};
    _ = try begin(files, &receipts, &oracle);
    const run = files.run;
    const source_group = run.owner.active_group.?;
    const primary = try transition(files, &receipts, &oracle);
    const pending = run.owner.pending.?;
    const primary_position = run.owner.latest_request_position;
    const original = run.owner.generation.?.scratch_plan.?.*;
    const target_group = pending.target_group.?;
    const owner = run.owner.generation.?.layer_owner.?;
    const source_controller = (try owner.get(source_group)).?;
    const target_controller = (try owner.get(target_group)).?;
    try t.expect(source_controller != target_controller);
    try t.expectEqual(@as(u32, 2), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    const target_states = target_controller.controller.states;
    try renderTo(files, &receipts, &oracle, oracle.onset.? - 384);
    const install = try run.control.earliestPlanFrame();
    try t.expectEqual(oracle.onset.? - 256, install);
    const gain = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
    try tick(files, &receipts);
    const program = source_controller.pending_request.?.program;
    oracle.source_gain = .{ .install = install, .value = 0.5 };
    try t.expectEqual(receipts.entries[primary].ticket, run.owner.in_flight.?);
    try t.expectEqual(receipts.entries[gain].ticket, run.owner.layer_in_flight.?);
    try t.expectEqualDeep(primary_position, run.owner.latest_request_position);
    const retained_plan = run.owner.generation.?.scratch_plan.?;
    try t.expectEqual(original.plan_id, retained_plan.plan_id);
    try t.expectEqual(original.request_id, retained_plan.request_id);
    try t.expectEqual(original.rule_id, retained_plan.rule_id);
    try t.expectEqualDeep(original.request_position, retained_plan.request_position);
    try t.expectEqualDeep(original.planning_position, retained_plan.planning_position);
    try t.expectEqual(original.planning_frontier, retained_plan.planning_frontier);
    try t.expectEqualDeep(original.phases.slice(), retained_plan.phases.slice());
    try t.expectEqual(original.readiness_count, retained_plan.readiness_count);
    try t.expectEqualDeep(original.readiness[0..original.readiness_count], retained_plan.readiness[0..retained_plan.readiness_count]);
    try t.expectEqual(pending.block, run.owner.pending.?.block);
    try t.expectEqual(pending.plan, run.owner.pending.?.plan);
    try t.expectEqualDeep(pending.token, run.owner.pending.?.token);
    try t.expect(target_controller.pending_request == null and target_controller.controller.preparedProgram() == null);
    try t.expectEqualDeep(target_states[0..4], target_controller.controller.states[0..4]);
    try renderTo(files, &receipts, &oracle, oracle.onset.?);
    try t.expectEqual(install, (try receipts.executed(gain)).effective_frame);
    try t.expect(receipts.entries[primary].terminal == null);
    try t.expect(source_controller.last_terminal == null);
    // Real Render crosses B before Control. Source M2 is stopped but its audio,
    // streams and shell are still retained for the full group release tail.
    try render(files, &oracle, 32);
    const terminal = (try run.control.layerProgramResult(program)) orelse return error.MissingSourceProgramTerminal;
    try t.expectEqual(@as(u16, 4), terminal.track_count);
    for (terminal.tracks[0..terminal.track_count]) |track| {
        try t.expectEqual(.group_stopped, track.reason);
        try t.expectEqual(oracle.onset.?, track.frame);
        try t.expectEqual(@as(u64, 256), track.elapsed_source_frames);
    }
    try t.expect((try run.control.musicGroupTerminal(source_group)) == null);
    try t.expectEqual(@as(usize, 8), run.renderer.activeVoiceCount());
    try t.expectEqual(source_group, run.owner.active_group.?);
    try tick(files, &receipts);
    try t.expectEqual(oracle.onset.?, (try receipts.executed(primary)).effective_frame);
    try t.expectEqual(target_group, run.owner.active_group.?);
    try t.expectEqual(.group_stopped, source_controller.last_terminal.?.tracks[0].reason);
    try t.expectEqualDeep(target_states[0..4], target_controller.controller.states[0..4]);
    const target_install = try run.control.earliestPlanFrame();
    const incoming = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
    try tick(files, &receipts);
    try t.expect(target_controller.pending_request != null);
    try t.expectEqual(receipts.entries[incoming].ticket, target_controller.pending_request.?.ticket);
    oracle.target_gain = .{ .install = target_install, .value = 0.5 };
    try renderTo(files, &receipts, &oracle, oracle.onset.? + f.fade_frames - 32);
    try t.expect((try run.control.musicGroupTerminal(source_group)) == null);
    try t.expect((try owner.get(source_group)) != null);
    try t.expectEqual(@as(usize, 8), run.renderer.activeVoiceCount());
    try renderTo(files, &receipts, &oracle, target_install + ramp_frames + 64);
    try t.expectEqual(target_install, (try receipts.executed(incoming)).effective_frame);
    try t.expect((try owner.get(source_group)) == null);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expectEqual(@as(usize, 4), run.renderer.activeVoiceCount());
    try t.expectEqual(@as(usize, 256), oracle.ramp_samples);
    try t.expectEqual(@as(usize, f.fade_frames), oracle.overlap_samples);
    try t.expect(oracle.authored_target_samples >= 128 and oracle.target_ramp_samples >= 256 and oracle.audible_samples > 64);
    try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
    try stopAndDrain(files, &receipts);
}
test "public linear crossfade freezes outgoing owned gain and reevaluates same value on authored target" {
    try composition(.linear);
}
test "public equal power crossfade freezes outgoing owned gain and reevaluates same value on authored target" {
    try composition(.equal_power);
}
const CollectOnset = struct {
    files: *f.Files,
    oracle: *Oracle,
    source_group: rt.GroupHandle,
    entered: bool = false,
    failure: ?anyerror = null,
    fn hook(raw: *anyopaque, stage: music.MusicRuntime.CollectStage) void {
        const self: *CollectOnset = @ptrCast(@alignCast(raw));
        if (stage != .after_schedule_result or self.entered) return;
        self.entered = true;
        self.advance() catch |err| {
            self.failure = err;
        };
    }
    fn advance(self: *CollectOnset) !void {
        const run = self.files.run;
        try t.expectEqual(self.oracle.onset.?, run.renderer.renderFrame());
        try t.expectEqual(self.source_group, run.owner.active_group.?);
        // The schedule terminal was just acquired as null. Advance genuine
        // Render before phase receipt collection, leaving its old Pending shell.
        try render(self.files, self.oracle, 32);
        try t.expectEqual(self.source_group, run.owner.active_group.?);
    }
};
test "collected crossfade target accepts its own gain while the effective primary shell awaits terminal collection" {
    const bytes = try build();
    defer a.free(bytes);
    const list = bindings();
    const files = try f.Files.createFromBytesWithOwnerAllocator(.{}, bytes, config(.linear, &list), a);
    defer files.finish() catch unreachable;
    var oracle: Oracle = .{ .decoded = try f.Oracle.decode(bytes), .curve = .linear };
    defer oracle.decoded.deinit();
    var receipts: Receipts = .{};
    _ = try begin(files, &receipts, &oracle);
    const run = files.run;
    const source_group = run.owner.active_group.?;
    const primary = try transition(files, &receipts, &oracle);
    const pending = run.owner.pending.?;
    const target_group = pending.target_group.?;
    try renderTo(files, &receipts, &oracle, oracle.onset.? - 384);
    const source_install = try run.control.earliestPlanFrame();
    const source_gain = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
    try tick(files, &receipts);
    oracle.source_gain = .{ .install = source_install, .value = 0.5 };
    try renderTo(files, &receipts, &oracle, oracle.onset.?);
    try t.expectEqual(source_install, (try receipts.executed(source_gain)).effective_frame);
    try files.workerDrain();
    const incoming = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
    var probe: CollectOnset = .{ .files = files, .oracle = &oracle, .source_group = source_group };
    run.owner.test_collect_hook = .{ .context = &probe, .call = CollectOnset.hook };
    defer run.owner.test_collect_hook = null;
    try tick(files, &receipts);
    run.owner.test_collect_hook = null;
    if (probe.failure) |err| return err;
    try t.expect(probe.entered);
    try t.expectEqual(oracle.onset.?, (try receipts.executed(primary)).effective_frame);
    try t.expectEqual(target_group, run.owner.active_group.?);
    try t.expect(run.owner.pending != null and run.owner.pending.?.effective);
    try t.expectEqual(pending.block, run.owner.pending.?.block);
    try t.expectEqual(receipts.entries[primary].ticket, run.owner.pending.?.request_ticket.?);
    try t.expect(run.owner.in_flight == null);
    try t.expectEqual(receipts.entries[incoming].ticket, run.owner.layer_in_flight.?);
    const target = (try run.owner.generation.?.layer_owner.?.get(target_group)).?;
    try t.expectEqual(receipts.entries[incoming].ticket, target.pending_request.?.ticket);
    const install = try run.control.earliestPlanFrame();
    try t.expectEqual(oracle.onset.? + 160, install);
    oracle.target_gain = .{ .install = install, .value = 0.5 };
    try renderTo(files, &receipts, &oracle, install + ramp_frames + 64);
    try t.expectEqual(install, (try receipts.executed(incoming)).effective_frame);
    try t.expect(run.owner.pending == null);
    try t.expect(oracle.target_ramp_samples > 256);
    try stopAndDrain(files, &receipts);
}
fn sourceGain(files: *f.Files, receipts: *Receipts, oracle: *Oracle) !void {
    const install = try files.run.control.earliestPlanFrame();
    const index = try receipts.add(try files.run.owner.submitV1(files.run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
    try tick(files, receipts);
    oracle.source_gain = .{ .install = install, .value = 0.5 };
    try renderTo(files, receipts, oracle, install + ramp_frames + 64);
    try t.expectEqual(install, (try receipts.executed(index)).effective_frame);
}
const RenderOnset = struct {
    files: *f.Files,
    oracle: *Oracle,
    entered: bool = false,
    failure: ?anyerror = null,
    fn hook(raw: *anyopaque, stage: rt.ControlFrontierStage) void {
        const self: *RenderOnset = @ptrCast(@alignCast(raw));
        if (stage != .after_collect or self.entered) return;
        self.entered = true;
        render(self.files, self.oracle, 64) catch |err| {
            self.failure = err;
        };
    }
};
fn boundaryRejection(ahead: bool, value: f32) !void {
    const bytes = try build();
    defer a.free(bytes);
    const list = bindings();
    const files = try f.Files.createFromBytesWithOwnerAllocator(.{}, bytes, config(.linear, &list), a);
    defer files.finish() catch unreachable;
    var oracle: Oracle = .{ .decoded = try f.Oracle.decode(bytes), .curve = .linear };
    defer oracle.decoded.deinit();
    var receipts: Receipts = .{};
    _ = try begin(files, &receipts, &oracle);
    const run = files.run;
    try sourceGain(files, &receipts, &oracle);
    const primary = try transition(files, &receipts, &oracle);
    const pending = run.owner.pending.?;
    const source_group = run.owner.active_group.?;
    const controller = (try run.owner.generation.?.layer_owner.?.get(source_group)).?;
    try renderTo(files, &receipts, &oracle, oracle.onset.? - @as(u64, if (ahead) 32 else 128));
    try files.workerDrain();
    if (!ahead) try t.expectEqual(oracle.onset.?, try run.control.earliestPlanFrame());
    const director = run.owner.generation.?.director.?;
    const parameters = director.parameters;
    const values = director.values;
    const last_position = director.last_position;
    const primary_position = run.owner.latest_request_position;
    const targets = controller.controller.states;
    const rejected = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = value } }));
    var probe: RenderOnset = .{ .files = files, .oracle = &oracle };
    if (ahead) run.control.test_control_frontier_hook = .{ .context = &probe, .call = RenderOnset.hook };
    defer run.control.test_control_frontier_hook = null;
    const result = run.pump();
    run.control.test_control_frontier_hook = null;
    if (probe.failure) |err| return err;
    try t.expectError(error.InvalidState, result);
    try receipts.collect(run);
    try receipts.rejected(rejected, .invalid_state);
    try t.expectEqual(ahead, probe.entered);
    try t.expectEqualDeep(parameters, director.parameters);
    try t.expectEqualDeep(values, director.values);
    try t.expectEqualDeep(last_position, director.last_position);
    try t.expectEqualDeep(primary_position, run.owner.latest_request_position);
    try t.expectEqualDeep(targets[0..4], controller.controller.states[0..4]);
    try t.expect(controller.pending_request == null and run.owner.layer_in_flight == null);
    try t.expectEqual(receipts.entries[primary].ticket, run.owner.in_flight.?);
    try t.expectEqual(pending.block, run.owner.pending.?.block);
    try t.expect((try run.control.musicGroupTerminal(source_group)) == null);
    const observation = try run.control.musicVoiceObservation(source_group);
    try t.expectEqual(@as(@TypeOf(observation.state), if (ahead) .releasing else .playing), observation.state);
    try renderTo(files, &receipts, &oracle, oracle.onset.? + f.fade_frames + 64);
    try t.expectEqual(oracle.onset.?, (try receipts.executed(primary)).effective_frame);
    try stopAndDrain(files, &receipts);
}
test "crossfade near onset rejects changed and unchanged source values before Director commit" {
    try boundaryRejection(false, 0.25);
    try boundaryRejection(false, 0.5);
}
test "crossfade Render ahead releasing source rejects changed and unchanged values without a terminal" {
    try boundaryRejection(true, 0.25);
    try boundaryRejection(true, 0.5);
}

fn drain(files: *f.Files, receipts: *Receipts) !void {
    for (0..32) |_| {
        try files.step(256);
        try receipts.collect(files.run);
        const status = try files.run.owner.drainStatusV1();
        if (status.active_music_groups + status.retired_music_groups + status.pending_plans + status.prepared_stream_windows + status.in_flight_requests + status.queued_requests + status.live_instances + status.layer_controller_lifetimes == 0) {
            try receipts.complete();
            try t.expectEqual(@as(u32, 16384), files.run.owner.ingress.credits.load(.acquire));
            try t.expectEqual(@as(usize, 0), (try files.run.control.layerProgramUsage()).programs);
            try t.expectEqual(@as(usize, 0), files.run.renderer.activeVoiceCount());
            return;
        }
    }
    return error.MusicDidNotDrain;
}
test "crossfade cold preparation and occupied subordinate reject without stealing the three real stop tickets" {
    const bytes = try build();
    defer a.free(bytes);
    const list = bindings();
    const files = try f.Files.createFromBytesWithOwnerAllocator(.{}, bytes, config(.linear, &list), a);
    defer files.finish() catch unreachable;
    var oracle: Oracle = .{ .decoded = try f.Oracle.decode(bytes), .curve = .linear };
    defer oracle.decoded.deinit();
    var receipts: Receipts = .{};
    _ = try begin(files, &receipts, &oracle);
    const run = files.run;
    const primary = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } }));
    try tick(files, &receipts);
    try t.expect(run.owner.preparing != null and run.owner.pending == null);
    const cold_position = run.owner.latest_request_position;
    const cold = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.25 } }));
    try tick(files, &receipts);
    try receipts.rejected(cold, .request_in_progress);
    try t.expectEqualDeep(cold_position, run.owner.latest_request_position);
    try t.expectEqual(receipts.entries[primary].ticket, run.owner.in_flight.?);
    try t.expect(run.owner.layer_in_flight == null);
    try prepare(files, &receipts, &oracle);
    oracle.onset = run.owner.pending.?.transition.?.cursor.phases.items[0].execute_frame;
    const install = try run.control.earliestPlanFrame();
    const gain = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
    try tick(files, &receipts);
    const busy = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.25 } }));
    const stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, &receipts);
    try receipts.rejected(busy, .request_in_progress);
    try t.expectEqual(receipts.entries[primary].ticket, run.owner.in_flight.?);
    try t.expectEqual(receipts.entries[gain].ticket, run.owner.layer_in_flight.?);
    try t.expectEqual(receipts.entries[stop].ticket, run.owner.interruption.?.ticket);
    try t.expectEqual(@as(i32, 32768), run.owner.generation.?.director.?.values[0]);
    try drain(files, &receipts);
    try t.expectEqual(install, (try receipts.executed(gain)).effective_frame);
    _ = try receipts.executed(stop);
    try receipts.rejected(primary, .cancelled);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
}
const AllocationCut = struct {
    failing: *t.FailingAllocator,
    offset: usize,
    frontier: ?usize = null,
    fn hook(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
        const self: *AllocationCut = @ptrCast(@alignCast(raw));
        if (stage != .before_schedule_prepare or self.frontier != null) return;
        self.frontier = self.failing.alloc_index;
        self.failing.fail_index = self.failing.alloc_index + self.offset;
    }
};
fn preparationFailure(oom_offset: ?usize) !void {
    const bytes = try build();
    defer a.free(bytes);
    const list = bindings();
    var failing = t.FailingAllocator.init(a, .{});
    const files = try f.Files.createFromBytesWithOwnerAllocator(.{}, bytes, config(.linear, &list), failing.allocator());
    var live = true;
    defer if (live) {
        files.run.owner.test_tick_hook = null;
        failing.fail_index = std.math.maxInt(usize);
        files.finish() catch unreachable;
    };
    var oracle: Oracle = .{ .decoded = try f.Oracle.decode(bytes), .curve = .linear };
    defer oracle.decoded.deinit();
    var receipts: Receipts = .{};
    _ = try begin(files, &receipts, &oracle);
    const run = files.run;
    try sourceGain(files, &receipts, &oracle);
    const source_group = run.owner.active_group.?;
    const source_controller = (try run.owner.generation.?.layer_owner.?.get(source_group)).?;
    const states = source_controller.controller.states;
    const source_snapshot = try run.owner.snapshotV1();
    const lease = try run.owner.acquireSoundV1(run.bank.?, f.source.sound_sfx);
    var lease_live = true;
    defer if (lease_live) lease.release();
    var held: [58]rt.GroupHandle = undefined;
    var held_count: usize = 0;
    defer for (held[0..held_count]) |group| run.control.releaseMusicGroup(group) catch unreachable;
    if (oom_offset == null) for (&held) |*group| {
        // 4 real source voices + 58 reserved leaves two, below the genuine
        // four-voice target requirement. This is separate from allocator OOM.
        group.* = try run.control.prepareMusicGroup(.{ .segment = f.source.segment_sfx.value(), .generation = run.bank.?.asset_generation, .layout = rt.channel_layout.mono, .segment_frames = f.loop_frames, .layers = &.{.{ .owner = lease.owner, .layout = rt.channel_layout.mono, .generation = run.bank.?.asset_generation }} }, run.renderer.mixer.output_layout, 48000);
        held_count += 1;
    };
    var cut: AllocationCut = .{ .failing = &failing, .offset = oom_offset orelse 0 };
    const rejected = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } }));
    if (oom_offset != null) run.owner.test_tick_hook = .{ .context = &cut, .call = AllocationCut.hook };
    var observed_failure = false;
    for (0..32) |_| {
        try files.workerDrain();
        const result = run.pump();
        try receipts.collect(run);
        if (result) |_| {} else |err| {
            try t.expectEqual(if (oom_offset != null) error.OutOfMemory else error.VoiceBudgetExceeded, err);
            observed_failure = true;
            break;
        }
        try render(files, &oracle, 32);
    }
    try t.expect(observed_failure);
    if (oom_offset) |offset| {
        try t.expect(failing.has_induced_failure);
        try t.expectEqual((cut.frontier orelse return error.MissingAllocationCut) + offset, failing.alloc_index);
    } else try t.expect(!failing.has_induced_failure);
    run.owner.test_tick_hook = null;
    failing.fail_index = std.math.maxInt(usize);
    try receipts.rejected(rejected, if (oom_offset != null) .out_of_memory else .voice_budget_exceeded);
    try t.expect(run.owner.pending == null and run.owner.in_flight == null);
    try t.expectEqual(source_group, run.owner.active_group.?);
    try t.expectEqual(source_snapshot.committed_state, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqualDeep(states[0..4], source_controller.controller.states[0..4]);
    try t.expect((try run.control.musicGroupTerminal(source_group)) == null);
    for (0..16) |_| {
        try renderTo(files, &receipts, &oracle, run.renderer.renderFrame() + 32);
        if (run.owner.generation.?.requestWindowCount(receipts.entries[rejected].ticket.request_id) == 0) break;
    }
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.requestWindowCount(receipts.entries[rejected].ticket.request_id));
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    for (held[0..held_count]) |group| try run.control.releaseMusicGroup(group);
    held_count = 0;
    lease.release();
    lease_live = false;
    const retry = try transition(files, &receipts, &oracle);
    try t.expect(receipts.entries[retry].ticket.request_id != receipts.entries[rejected].ticket.request_id);
    try renderTo(files, &receipts, &oracle, oracle.onset.? + f.fade_frames + 64);
    try t.expectEqual(oracle.onset.?, (try receipts.executed(retry)).effective_frame);
    try stopAndDrain(files, &receipts);
    try files.finish();
    live = false;
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}
test "real target controller allocator failures roll back source gains and permit a fresh crossfade ticket" {
    // At the readiness-complete seam: allocation0 is TransitionExecution,
    // allocation1 is target Instance, allocation2 its curve descriptors,
    // allocation3 its curve points. Both cuts are actual target-controller OOM.
    try preparationFailure(1);
    try preparationFailure(3);
}
test "real crossfade target voice pressure rolls back without touching source PCM or its owned gain" {
    try preparationFailure(null);
}

test "crossfade unknown and unbound parameter rejection preserve the original primary and Director" {
    const bytes = try build();
    defer a.free(bytes);
    const list = bindings();
    const files = try f.Files.createFromBytesWithOwnerAllocator(.{}, bytes, config(.linear, &list), a);
    defer files.finish() catch unreachable;
    var oracle: Oracle = .{ .decoded = try f.Oracle.decode(bytes), .curve = .linear };
    defer oracle.decoded.deinit();
    var receipts: Receipts = .{};
    _ = try begin(files, &receipts, &oracle);
    const run = files.run;
    const primary = try transition(files, &receipts, &oracle);
    const position = run.owner.latest_request_position;
    const director = run.owner.generation.?.director.?;
    const values = director.values;
    const last_position = director.last_position;
    const unknown = try music.MusicParameterId.fromName("missing-gain-driver");
    for ([_]music.MusicParameterId{ unknown, unbound_parameter }, 0..) |id, index| {
        const rejected = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = id, .value = 0.5 } }));
        const result = run.pump();
        try t.expectError(if (index == 0) error.InvalidMusicGraph else error.UnsupportedOperation, result);
        try receipts.collect(run);
        try receipts.rejected(rejected, if (index == 0) .invalid_bank else .unsupported_capability);
        try t.expectEqualDeep(values, director.values);
        try t.expectEqualDeep(last_position, director.last_position);
        try t.expectEqualDeep(position, run.owner.latest_request_position);
        try t.expectEqual(receipts.entries[primary].ticket, run.owner.in_flight.?);
        try t.expect(run.owner.layer_in_flight == null);
    }
    try renderTo(files, &receipts, &oracle, oracle.onset.? + f.fade_frames + 64);
    _ = try receipts.executed(primary);
    try stopAndDrain(files, &receipts);
}

fn stopUncollectedGain(overlap: bool, shutdown: bool) !void {
    const bytes = try build();
    defer a.free(bytes);
    const list = bindings();
    const files = try f.Files.createFromBytesWithOwnerAllocator(.{}, bytes, config(.linear, &list), a);
    defer files.finish() catch unreachable;
    var oracle: Oracle = .{ .decoded = try f.Oracle.decode(bytes), .curve = .linear };
    defer oracle.decoded.deinit();
    var receipts: Receipts = .{};
    _ = try begin(files, &receipts, &oracle);
    const run = files.run;
    const source_group = run.owner.active_group.?;
    const primary = try transition(files, &receipts, &oracle);
    const target_group = run.owner.pending.?.target_group.?;
    if (overlap) try renderTo(files, &receipts, &oracle, oracle.onset.? + 32);
    const group = run.owner.active_group.?;
    const controller = (try run.owner.generation.?.layer_owner.?.get(group)).?;
    const install = try run.control.earliestPlanFrame();
    const gain = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
    try tick(files, &receipts);
    if (overlap) oracle.target_gain = .{ .install = install, .value = 0.5 } else oracle.source_gain = .{ .install = install, .value = 0.5 };
    const program = controller.pending_request.?.program;
    // Execute real M2 installation but leave its host receipt uncollected.
    try files.workerDrain();
    try render(files, &oracle, 160);
    try t.expect(receipts.entries[gain].terminal == null);
    try t.expectEqual(receipts.entries[gain].ticket, controller.pending_request.?.ticket);
    try t.expect((try run.control.layerProgramResult(program)) == null);
    var stop: ?usize = null;
    if (shutdown) try run.owner.shutdown() else {
        stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
        try tick(files, &receipts);
        if (overlap) {
            const pending = run.owner.pending.?;
            try t.expectEqual(target_group, pending.operation_groups[0].?);
            try t.expectEqual(source_group, pending.operation_groups[1].?);
        }
    }
    try receipts.collect(run);
    try drain(files, &receipts);
    try t.expectEqual(install, (try receipts.executed(gain)).effective_frame);
    if (stop) |index| _ = try receipts.executed(index);
    if (overlap) _ = try receipts.executed(primary) else try receipts.rejected(primary, .cancelled);
}
test "crossfade overlap stop collects an executed incoming gain and drains both exact groups" {
    try stopUncollectedGain(true, false);
}
test "crossfade shutdown preserves executed uncollected source and overlap gain receipts" {
    try stopUncollectedGain(false, true);
    try stopUncollectedGain(true, true);
}
