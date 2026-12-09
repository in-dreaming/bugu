//! Public bounded rolling-fill/accepted-only gain composition witnesses.
//! Authored TOML, the normal compiler, file-backed Opus and the real Worker,
//! Control and Renderer own every PCM/readiness/receipt fact in these tests.
const std = @import("std");
const stream = @import("public_stream_replay_fixture.zig");
const f = @import("sme-runtime-resident-fills-fixture");
const gains = @import("sme-runtime-layer-gain-fixture");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const bank = @import("sme-bank");
const music = f.music;
const rt = f.audio.runtime;
const t = std.testing;
const a = t.allocator;
const span: u64 = 7200; // Longer than the real 6144-frame high watermark.
const ramp: u64 = 32;
const parameter = music.MusicParameterId.fromName("gain-driver") catch unreachable;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
const group_names = [_][]const u8{ "source", "fill-a", "target" };
const two_fill_group_names = [_][]const u8{ "source", "fill-a", "fill-b", "target" };

fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    if (std.mem.indexOf(u8, text.*, old) == null) return error.MissingAuthoredText;
    const changed = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = changed;
}
const Sources = struct {
    reads: usize = 0,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, source: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        const wav = @import("sme-planner-compiler-fixture").meter_wav;
        if (!std.mem.eql(u8, source.path, "mono.wav")) return error.SourceReadFailed;
        if (wav.len > limit) return error.ResourceLimitExceeded;
        self.reads += 1;
        return allocator.dupe(u8, wav);
    }
};
const BuildOptions = struct { two_fills: bool = false, bind_fill_b: bool = false, three_fills: bool = false, streamed: bool = true, short_fill: bool = false, long_fill: bool = false, direct_after_a: bool = false };
fn build(two_fills: bool) ![]u8 {
    return buildVariant(.{ .two_fills = two_fills });
}
fn buildVariant(options: BuildOptions) ![]u8 {
    const two_fills = options.two_fills;
    if ((options.short_fill and options.long_fill) or (options.three_fills and !two_fills)) return error.InvalidFixtureOptions;
    const selected_span: u64 = if (options.short_fill) f.bar_frames else if (options.long_fill) 28800 else span;
    var text = try f.sourceText(a, .{ .fills = if (two_fills) 2 else 1, .sync = .authored_exit_cue });
    defer a.free(text);
    // The shared fixture otherwise resumes A through an authored B fill even
    // when its original source route selected only A. This explicit variant
    // authors a direct A-to-target continuation without changing other tests.
    if (options.direct_after_a) try replace(
        &text,
        "id=\"continue-after-a\"\ntransition=\"to-target\"\nsource_exit=\"fill-a-exit\"\ntarget_entry=\"target-entry\"\nfill=\"remaining-b\"\n",
        "id=\"continue-after-a\"\ntransition=\"to-target\"\nsource_exit=\"fill-a-exit\"\ntarget_entry=\"target-entry\"\n",
    );
    if (options.three_fills) {
        try replace(&text, "steps={first=0,count=2}", "steps={first=0,count=3}");
        const third = "\n[[fill_steps]]\nid=\"third-a-step\"\nsegment=\"fill-a\"\nentry=\"fill-a-entry\"\nexit=\"fill-a-exit\"\n";
        const extended = try std.mem.concat(a, u8, &.{ text, third });
        a.free(text);
        text = extended;
    }
    // Admission examines the whole authored bank, including dormant fills.
    if (!two_fills) try replace(&text, "steps={first=0,count=2}", "steps={first=0,count=1}");
    try replace(&text, "\"transitions\",\"bus\"", if (options.streamed) "\"transitions\",\"bus\",\"streaming\",\"curves\",\"logic\"" else "\"transitions\",\"bus\",\"curves\",\"logic\"");
    if (options.streamed) {
        try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
        try replace(&text, "storage=\"streaming\"\nlayers={first=16,count=1}", "storage=\"resident\"\nlayers={first=16,count=1}");
    } else try replace(&text, "resident_limit_bytes=1048576", "resident_limit_bytes=8388608");
    // Musical coordinates only. Neither the original WAV nor compiled bytes
    // are shortened or patched; the source remains a real 192000-frame asset.
    if (options.short_fill) {
        try replace(&text, "\nend_tick=480\n", "\nend_tick=38400\n");
        try replace(&text, "layers={first=", "loop_end=2400\nlayers={first=");
    } else if (options.long_fill) {
        try replace(&text, "tick=480", "tick=5760");
        try replace(&text, "\nend_tick=5760\n", "\nend_tick=38400\n");
        try replace(&text, "layers={first=", "loop_end=28800\nlayers={first=");
    } else {
        try replace(&text, "tick=480", "tick=1440");
        try replace(&text, "\nend_tick=1440\n", "\nend_tick=38400\n");
        try replace(&text, "layers={first=", "loop_end=7200\nlayers={first=");
    }
    const bound_groups: []const []const u8 = if (options.bind_fill_b) &two_fill_group_names else &group_names;
    for (bound_groups) |segment| for (0..4) |ordinal| {
        const old = try std.fmt.allocPrint(a, "id=\"{s}-layer-{d}\"\nsegment=\"{s}\"", .{ segment, ordinal, segment });
        defer a.free(old);
        const new = try std.fmt.allocPrint(a, "{s}\ngain_curve=\"gain-linear\"", .{old});
        defer a.free(new);
        try replace(&text, old, new);
    };
    const curve =
        \\
        \\[[parameters]]
        \\id="gain-driver"
        \\minimum=0
        \\maximum=1
        \\initial=1
        \\attack_frames=0
        \\release_frames=0
        \\[[curves]]
        \\id="gain-linear"
        \\points={first=0,count=2}
        \\[[curve_points]]
        \\id="gain-zero"
        \\position=0
        \\value=0
        \\[[curve_points]]
        \\id="gain-quarter"
        \\position=1
        \\value=0.25
        \\
    ;
    const authored = try std.mem.concat(a, u8, &.{ text, curve, gains.logic_source });
    defer a.free(authored);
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
    var result = try registry.buildSource(a, authored);
    errdefer result.deinit();
    var loaded = try bank.MusicBank.load(a, result.bytes);
    defer loaded.deinit();
    try t.expectEqual(@as(usize, 2), sources.reads);
    try t.expectEqual(if (options.streamed) bank.schema.Storage.streaming else bank.schema.Storage.resident, loaded.tables.sounds[0].storage);
    try t.expectEqual(if (options.streamed) bank.schema.CodecKind.ogg_opus else bank.schema.CodecKind.pcm_f32le, loaded.tables.codecs[loaded.tables.sounds[0].codec].kind);
    try t.expectEqual(bank.schema.Storage.resident, loaded.tables.sounds[1].storage);
    if (options.direct_after_a) {
        const id = try bank.schema.music.hashName("continue-after-a");
        const path = for (loaded.tables.transition_paths) |candidate| {
            if (candidate.key.id == id) break candidate;
        } else return error.MissingAuthoredPath;
        try t.expectEqual(bank.schema.none, path.fill);
        try t.expectEqual(try bank.schema.music.hashName("fill-a-exit"), loaded.tables.cues[path.source_exit].key.id);
        try t.expectEqual(try bank.schema.music.hashName("target-entry"), loaded.tables.cues[path.target_entry].key.id);
    }
    for (loaded.tables.segments[0..4]) |segment| {
        try t.expectEqual(@as(u64, 192000), segment.frames);
        try t.expectEqual(selected_span, segment.loop_end);
        try t.expectEqual(@as(u32, 4), segment.layers.count);
    }
    a.free(result.report.storage_decisions);
    return result.bytes;
}
fn bindings() ![12]music.MusicLayerGainBindingV1 {
    var result: [12]music.MusicLayerGainBindingV1 = undefined;
    for (group_names, 0..) |segment, index| for (0..4) |ordinal| {
        var name: [48]u8 = undefined;
        const layer = try music.LayerId.fromName(try std.fmt.bufPrint(&name, "{s}-layer-{d}", .{ segment, ordinal }));
        result[index * 4 + ordinal] = .{ .layer = layer, .parameter = parameter, .ramps = .{ .attack = .{ .frames = ramp }, .release = .{ .frames = ramp } } };
    };
    return result;
}
fn twoFillBindings() ![16]music.MusicLayerGainBindingV1 {
    var result: [16]music.MusicLayerGainBindingV1 = undefined;
    for (two_fill_group_names, 0..) |segment, index| for (0..4) |ordinal| {
        var name: [48]u8 = undefined;
        const layer = try music.LayerId.fromName(try std.fmt.bufPrint(&name, "{s}-layer-{d}", .{ segment, ordinal }));
        result[index * 4 + ordinal] = .{ .layer = layer, .parameter = parameter, .ramps = .{ .attack = .{ .frames = ramp }, .release = .{ .frames = ramp } } };
    };
    return result;
}
fn config(list: []const music.MusicLayerGainBindingV1) music.MusicRuntimeConfigV1 {
    return .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 32, .streaming_reservation = .release_profile, .streamed_fill_mode = .rolling_high_watermark, .layer_gain = .{ .bindings = list, .parameter_sampling = .accepted_only } };
}

const Receipts = struct {
    const Entry = struct { ticket: Ticket, accepted: usize = 0, terminal: ?Terminal = null };
    entries: [8]Entry = undefined,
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
            const matched = for (self.entries[0..self.count]) |*entry| {
                if (std.meta.eql(entry.ticket, receipt.ticket)) break entry;
            } else return error.UnexpectedReceipt;
            switch (receipt.event) {
                .accepted => {
                    matched.accepted += 1;
                    try t.expectEqual(@as(usize, 1), matched.accepted);
                },
                .terminal => |terminal| {
                    try t.expect(matched.terminal == null);
                    matched.terminal = terminal;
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
    fn complete(self: *const Receipts) !void {
        for (0..self.count) |index| _ = try self.executed(index);
    }
};
fn tick(files: anytype, receipts: *Receipts) !void {
    try files.run.pump();
    try receipts.collect(files.run);
}
fn step(files: anytype, receipts: *Receipts, frames: u32) !void {
    try files.workerDrain();
    try tick(files, receipts);
    const reads = files.reads;
    a.free(try files.run.render(frames));
    try t.expectEqual(reads, files.reads);
    try tick(files, receipts);
}
fn renderTo(files: anytype, receipts: *Receipts, end: u64) !void {
    const run = files.run;
    if (end < run.renderer.renderFrame() or (end - run.renderer.renderFrame()) % 32 != 0) return error.InvalidFixtureFrame;
    while (run.renderer.renderFrame() < end) try step(files, receipts, @intCast(@min(@as(u64, 256), end - run.renderer.renderFrame())));
}
fn prepare(files: anytype, receipts: *Receipts) !void {
    for (0..32) |_| {
        try files.workerDrain();
        try tick(files, receipts);
        if (files.run.owner.pending != null) return;
        try step(files, receipts, 32);
    }
    return error.NoPublishedTransition;
}
fn expectRightPcm(oracle: []const f32, cursor: u64, gain: f32, pcm: []const f32) !void {
    // Independent published mono-center fold: four stems at 1/sqrt(2) per side.
    const center_to_stereo = @sqrt(@as(f64, 0.5));
    var audible: usize = 0;
    for (0..pcm.len / 2) |frame| {
        const sample = oracle[@as(usize, @intCast(cursor)) + frame];
        const expected: f32 = @floatCast(4 * @as(f64, sample) * gain * center_to_stereo);
        try t.expectApproxEqAbs(expected, pcm[frame * 2 + 1], 0.00002);
        audible += @intFromBool(@abs(expected) > 0.00001);
    }
    try t.expect(audible > 8);
}
fn checkPcm(files: anytype, receipts: *Receipts, oracle: []const f32, origin: u64, gain: f32) !void {
    try files.workerDrain();
    try tick(files, receipts);
    const frame = files.run.renderer.renderFrame();
    const reads = files.reads;
    const pcm = try files.run.render(64);
    defer a.free(pcm);
    try t.expectEqual(reads, files.reads);
    try expectRightPcm(oracle, frame - origin, gain, pcm);
    try tick(files, receipts);
}
fn gainRequest(files: anytype, receipts: *Receipts, value: f32) !usize {
    const run = files.run;
    const expected = try run.control.earliestPlanFrame();
    const group = run.owner.active_group.?;
    const current = (try run.owner.generation.?.layer_owner.?.get(group)).?;
    const source_incarnation = current.source_incarnation;
    const index = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = value } }));
    try tick(files, receipts);
    try t.expect(receipts.entries[index].terminal == null);
    try t.expectEqual(receipts.entries[index].ticket, current.pending_request.?.ticket);
    try t.expectEqual(group, current.group);
    try t.expectEqual(source_incarnation, current.source_incarnation);
    try renderTo(files, receipts, expected + ramp + 32);
    const terminal = try receipts.executed(index);
    try t.expectEqual(expected, terminal.effective_frame);
    try t.expectEqual(run.bank.?.asset_generation, terminal.token.asset_generation.value());
    const observed = try run.control.musicVoiceObservation(group);
    try t.expectEqual(@as(u16, 4), observed.layer_count);
    for (observed.layers[0..4]) |layer| try t.expectApproxEqAbs(value * 0.25, layer.gain, 0.00001);
    return index;
}
fn sfxCursor(run: *f.Run, instance: rt.InstanceHandle) !f32 {
    for (run.renderer.voices) |voice| if (voice.active and voice.instance.eql(instance)) return run.renderer.mixer.voices[voice.handle.index].cursor;
    return error.MissingSfx;
}

test "single long rolling fill admits explicit accepted-only frame bindings before source ownership" {
    const bytes = try build(false);
    defer a.free(bytes);
    const list = try bindings();
    const files = try stream.Files.create(bytes, config(&list));
    defer files.finish() catch unreachable;
    try t.expectEqual(@as(usize, 1), files.opens);
    try t.expect(files.reads > 0);
    try t.expectEqual(@as(u32, 0), (try files.run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expectEqual(@as(u32, 8192), files.run.owner.owned_streaming.?.profile.ring_frames);
    try t.expectEqual(@as(u32, 6144), files.run.owner.owned_streaming.?.profile.high_frames);
}

test "bound fills reject more than two steps observed sampling musical ramps and nonselected profiles before provider opens" {
    const bytes = try build(false);
    defer a.free(bytes);
    const three = try buildVariant(.{ .two_fills = true, .bind_fill_b = true, .three_fills = true });
    defer a.free(three);
    const all_layers = try twoFillBindings();
    try stream.Files.expectLoadRejected(three, config(&all_layers), .unsupported_capability);
    const list = try bindings();
    var selected = config(&list);
    selected.layer_gain.parameter_sampling = .observed_control_v1;
    try stream.Files.expectLoadRejected(bytes, selected, .unsupported_capability);
    var musical = list;
    musical[0].ramps.attack = .{ .quarter_beats = .{ .numerator = 1, .denominator = 1 } };
    try stream.Files.expectLoadRejected(bytes, config(&musical), .unsupported_capability);
    selected = config(&list);
    selected.streamed_fill_mode = .full_span;
    try stream.Files.expectLoadRejected(bytes, selected, .unsupported_capability);
    selected = config(&list);
    selected.streaming_reservation = .initial_bank_only;
    try stream.Files.expectLoadRejected(bytes, selected, .unsupported_capability);
}

test "published single fill keeps its transition ticket across real source fill and target gains plus independent SFX" {
    const bytes = try build(false);
    defer a.free(bytes);
    const oracle = try stream.opusOracle(bytes);
    defer a.free(oracle);
    const list = try bindings();
    const files = try stream.Files.create(bytes, config(&list));
    defer files.finish() catch unreachable;
    const run = files.run;
    var receipts: Receipts = .{};
    const start_index = try receipts.add(try run.owner.start(run.bank.?, f.state_source));
    try tick(files, &receipts);
    try prepare(files, &receipts);
    try step(files, &receipts, 512);
    const start = try receipts.executed(start_index);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    const source_group = run.owner.active_group.?;
    const sfx = try f.startSfx(run); // Explicit hard-left SFX leaves music's right oracle independent.
    const transition_index = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } }));
    const transition_ticket = receipts.entries[transition_index].ticket;
    try tick(files, &receipts);
    try prepare(files, &receipts);
    const pending = run.owner.pending.?.transition.?;
    try t.expectEqual(@as(u16, 2), pending.cursor.phases.count);
    const fill_frame = start.effective_frame + span;
    const target_frame = fill_frame + span;
    try t.expectEqual(fill_frame, pending.cursor.phases.items[0].execute_frame);
    try t.expectEqual(target_frame, pending.cursor.phases.items[1].execute_frame);
    const fill_group = pending.groups[0].?;
    const target_group = pending.groups[1].?;
    try t.expect(!source_group.eql(fill_group) and !source_group.eql(target_group) and !fill_group.eql(target_group));
    const layer_owner = run.owner.generation.?.layer_owner.?;
    const source_controller = (try layer_owner.get(source_group)).?;
    const fill_controller = (try layer_owner.get(fill_group)).?;
    const target_controller = (try layer_owner.get(target_group)).?;
    try t.expect(source_controller != fill_controller and source_controller != target_controller and fill_controller != target_controller);
    try t.expectEqual(@as(u32, 3), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    var fill_windows: usize = 0;
    for (run.owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.retiring or window.request_id != transition_ticket.request_id or window.binding.segment != f.segments[1].value()) continue;
        const ring = (try run.owner.owned_streaming.?.renderSource(window.binding.handle)).ring;
        try t.expectEqual(@as(u64, 0), ring.consumed.load(.acquire));
        try t.expectEqual(@as(u64, 6144), ring.renderProduced());
        try t.expect(ring.renderProduced() < span);
        fill_windows += 1;
    };
    try t.expectEqual(@as(usize, 4), fill_windows);
    const primary_position = run.owner.latest_request_position;
    _ = try gainRequest(files, &receipts, 0.5);
    try t.expectEqual(transition_ticket, run.owner.in_flight.?);
    try t.expectEqualDeep(primary_position, run.owner.latest_request_position);
    try t.expect(receipts.entries[transition_index].terminal == null);
    try checkPcm(files, &receipts, oracle, start.effective_frame, 0.125);
    const sfx_before = try sfxCursor(run, sfx);
    try renderTo(files, &receipts, fill_frame);
    try checkPcm(files, &receipts, oracle, fill_frame, std.math.pow(f32, 10, f.gains_db[1] / 20));
    try t.expectEqual(fill_group, run.owner.active_group.?);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expect(receipts.entries[transition_index].terminal == null);
    // The fresh group really starts authored, despite the Director's 0.5 value.
    _ = try gainRequest(files, &receipts, 0.25);
    try t.expectEqual(transition_ticket, run.owner.in_flight.?);
    try t.expectEqualDeep(primary_position, run.owner.latest_request_position);
    try t.expect(receipts.entries[transition_index].terminal == null);
    try checkPcm(files, &receipts, oracle, fill_frame, 0.0625);
    try t.expect((try sfxCursor(run, sfx)) > sfx_before);
    try renderTo(files, &receipts, target_frame);
    try checkPcm(files, &receipts, oracle, target_frame, std.math.pow(f32, 10, f.gains_db[3] / 20));
    try t.expectEqual(target_group, run.owner.active_group.?);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    const transitioned = try receipts.executed(transition_index);
    try t.expectEqual(target_frame, transitioned.effective_frame);
    _ = try gainRequest(files, &receipts, 0.75);
    try checkPcm(files, &receipts, oracle, target_frame, 0.1875);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expectEqual(@as(usize, 5), run.renderer.activeVoiceCount());
    const stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, &receipts);
    for (0..8) |_| try step(files, &receipts, 256);
    _ = try receipts.executed(stop);
    try receipts.complete();
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
    try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
    _ = try sfxCursor(run, sfx);
    const sfx_pcm = try run.render(64);
    defer a.free(sfx_pcm);
    try t.expect(f.peak(sfx_pcm) > 0.00001);
    try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
}

fn startReady(files: anytype, receipts: *Receipts) !music.PhaseReceipt {
    const index = try receipts.add(try files.run.owner.start(files.run.bank.?, f.state_source));
    try tick(files, receipts);
    try prepare(files, receipts);
    try step(files, receipts, 512);
    return receipts.executed(index);
}
fn startTransition(files: anytype, receipts: *Receipts) !usize {
    const index = try receipts.add(try files.run.owner.submitV1(files.run.bank.?, .{ .set_state = .{ .state = f.state_target } }));
    try tick(files, receipts);
    try prepare(files, receipts);
    return index;
}
fn expectRejected(receipts: *const Receipts, index: usize, reason: music.MusicRuntimeFailureV1) !void {
    const entry = receipts.entries[index];
    try t.expectEqual(@as(usize, 1), entry.accepted);
    const terminal = entry.terminal orelse return error.MissingTerminal;
    try t.expect(terminal == .rejected);
    try t.expectEqual(reason, terminal.rejected);
}
fn expectAllTerminated(receipts: *const Receipts) !void {
    for (receipts.entries[0..receipts.count]) |entry| {
        try t.expectEqual(@as(usize, 1), entry.accepted);
        try t.expect(entry.terminal != null);
    }
}
fn expectMusicDrained(files: anytype, receipts: *Receipts) !void {
    for (0..32) |_| {
        try step(files, receipts, 256);
        const status = try files.run.owner.drainStatusV1();
        if (status.layer_controller_lifetimes == 0 and status.prepared_stream_windows == 0 and status.in_flight_requests == 0) {
            try expectAllTerminated(receipts);
            try t.expectEqual(@as(u32, 16384), files.run.owner.ingress.credits.load(.acquire));
            return;
        }
    }
    return error.MusicDidNotDrain;
}

test "bound rolling profile rejects resident and short fill authoring before provider open" {
    const list = try bindings();
    for ([_]BuildOptions{ .{ .streamed = false }, .{ .short_fill = true } }) |options| {
        const bytes = try buildVariant(options);
        defer a.free(bytes);
        try stream.Files.expectLoadRejected(bytes, config(&list), .unsupported_capability);
    }
}

test "cold transition preparation rejects a parameter without consuming its primary position" {
    const bytes = try build(false);
    defer a.free(bytes);
    const list = try bindings();
    const files = try stream.Files.create(bytes, config(&list));
    defer files.finish() catch unreachable;
    const run = files.run;
    var receipts: Receipts = .{};
    const start = try startReady(files, &receipts);
    const transition = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } }));
    try tick(files, &receipts);
    // No Worker progress after requesting the eight real destination windows.
    try t.expect(run.owner.preparing != null and run.owner.pending == null);
    const position = run.owner.latest_request_position;
    const parameters = run.owner.generation.?.director.?.parameters;
    const source_group = run.owner.active_group.?;
    const current = (try run.owner.generation.?.layer_owner.?.get(source_group)).?;
    const targets = current.controller.states;
    const denied = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
    try tick(files, &receipts);
    try expectRejected(&receipts, denied, .request_in_progress);
    try t.expectEqual(receipts.entries[transition].ticket, run.owner.in_flight.?);
    try t.expect(run.owner.layer_in_flight == null);
    try t.expect(run.owner.preparing != null and run.owner.pending == null);
    try t.expectEqualDeep(position, run.owner.latest_request_position);
    try t.expectEqualDeep(parameters, run.owner.generation.?.director.?.parameters);
    try t.expectEqualDeep(targets[0..4], current.controller.states[0..4]);
    try prepare(files, &receipts);
    try renderTo(files, &receipts, start.effective_frame + span * 2 + 64);
    try t.expectEqual(start.effective_frame + span * 2, (try receipts.executed(transition)).effective_frame);
    try expectAllTerminated(&receipts);
}

test "occupied subordinate rejects the next parameter while reserved stop retains every real ticket" {
    const bytes = try build(false);
    defer a.free(bytes);
    const list = try bindings();
    const files = try stream.Files.create(bytes, config(&list));
    defer files.finish() catch unreachable;
    const run = files.run;
    var receipts: Receipts = .{};
    _ = try startReady(files, &receipts);
    const sfx = try f.startSfx(run);
    const transition = try startTransition(files, &receipts);
    const position = run.owner.latest_request_position;
    const expected = try run.control.earliestPlanFrame();
    const gain = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
    try tick(files, &receipts);
    try t.expectEqual(receipts.entries[gain].ticket, run.owner.layer_in_flight.?);
    const duplicate = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.25 } }));
    // The next ordinary request cannot be skipped to reach this reserved stop.
    const stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, &receipts);
    try expectRejected(&receipts, duplicate, .request_in_progress);
    try t.expectEqual(receipts.entries[gain].ticket, run.owner.layer_in_flight.?);
    try t.expectEqual(receipts.entries[transition].ticket, run.owner.in_flight.?);
    try t.expectEqual(receipts.entries[stop].ticket, run.owner.interruption.?.ticket);
    // Only the explicit stop changes primary position; the Busy parameter did
    // not reach Director. Its accepted scalar stays at the preceding real gain.
    try t.expect(run.owner.latest_request_position.input_order != position.input_order or run.owner.latest_request_position.control_tick != position.control_tick);
    try t.expectEqual(@as(i32, 32768), run.owner.generation.?.director.?.values[0]);
    try expectMusicDrained(files, &receipts);
    try t.expectEqual(expected, (try receipts.executed(gain)).effective_frame);
    _ = try receipts.executed(stop);
    try expectRejected(&receipts, transition, .cancelled);
    try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
    _ = try sfxCursor(run, sfx);
    const pcm = try run.render(64);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0.00001);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
}

test "late old-fill gain installation rejects after target entry and cannot change the target" {
    const bytes = try build(false);
    defer a.free(bytes);
    const oracle = try stream.opusOracle(bytes);
    defer a.free(oracle);
    const list = try bindings();
    const files = try stream.Files.create(bytes, config(&list));
    defer files.finish() catch unreachable;
    const run = files.run;
    var receipts: Receipts = .{};
    const start = try startReady(files, &receipts);
    const transition = try startTransition(files, &receipts);
    const target_frame = start.effective_frame + span * 2;
    const target_group = run.owner.pending.?.transition.?.groups[1].?;
    try renderTo(files, &receipts, target_frame - 64);
    try t.expectEqual(f.segments[1], (try run.owner.snapshotV1()).rendering_segment);
    const old_group = run.owner.active_group.?;
    const old_controller = (try run.owner.generation.?.layer_owner.?.get(old_group)).?;
    const expected = try run.control.earliestPlanFrame();
    try t.expectEqual(target_frame + 64, expected);
    const gain = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
    try tick(files, &receipts);
    try t.expectEqual(receipts.entries[gain].ticket, old_controller.pending_request.?.ticket);
    try renderTo(files, &receipts, target_frame + 32);
    try t.expectEqual(target_group, run.owner.active_group.?);
    try t.expectEqual(receipts.entries[gain].ticket, run.owner.layer_in_flight.?);
    try t.expect(receipts.entries[gain].terminal == null);
    // Terminal collection for the primary must leave the old group's program
    // and subordinate ticket alive until that program's own later Render gate.
    try t.expectEqual(target_frame, (try receipts.executed(transition)).effective_frame);
    try t.expectEqual(@as(u32, 2), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try renderTo(files, &receipts, expected + 64);
    try expectRejected(&receipts, gain, .stale_bank);
    try t.expect(run.owner.layer_in_flight == null);
    try checkPcm(files, &receipts, oracle, target_frame, std.math.pow(f32, 10, f.gains_db[3] / 20));
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try expectAllTerminated(&receipts);
}

test "unload and shutdown preserve a real gain installation executed before Control collection" {
    const bytes = try build(false);
    defer a.free(bytes);
    const list = try bindings();
    for ([_]bool{ false, true }) |shutdown| {
        const files = try stream.Files.create(bytes, config(&list));
        defer files.finish() catch unreachable;
        const run = files.run;
        var receipts: Receipts = .{};
        _ = try startReady(files, &receipts);
        const transition = try startTransition(files, &receipts);
        const expected = try run.control.earliestPlanFrame();
        const group = run.owner.active_group.?;
        const current = (try run.owner.generation.?.layer_owner.?.get(group)).?;
        const gain = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
        try tick(files, &receipts);
        const reads = files.reads;
        a.free(try run.render(256)); // Actual installation/ramp; deliberately no Control collection.
        try t.expectEqual(reads, files.reads);
        try t.expect(receipts.entries[gain].terminal == null);
        try t.expectEqual(receipts.entries[gain].ticket, current.pending_request.?.ticket);
        const observed = try run.control.musicVoiceObservation(group);
        for (observed.layers[0..4]) |layer| try t.expectApproxEqAbs(@as(f32, 0.125), layer.gain, 0.00001);
        if (shutdown) try run.owner.shutdown() else try t.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
        try receipts.collect(run);
        try expectMusicDrained(files, &receipts);
        try t.expectEqual(expected, (try receipts.executed(gain)).effective_frame);
        try expectRejected(&receipts, transition, .cancelled);
        try t.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
        try t.expect(run.owner.layer_in_flight == null);
    }
}

const IndependentRamp = struct {
    install: u64,
    frames: u64,
    from: f64,
    to: f64,
    fn gain(self: IndependentRamp, frame: u64) f64 {
        if (frame <= self.install) return self.from;
        if (frame >= self.install + self.frames) return self.to;
        return self.from + (self.to - self.from) * @as(f64, @floatFromInt(frame - self.install)) / @as(f64, @floatFromInt(self.frames));
    }
};
const RampEvidence = struct { first_samples: usize = 0, retarget_samples: usize = 0, terminal_samples: usize = 0 };
fn renderRampOracleTo(files: anytype, receipts: *Receipts, decoded: []const f32, source_origin: u64, end: u64, first: IndependentRamp, retarget: ?IndependentRamp, evidence: *RampEvidence) !void {
    const run = files.run;
    const center_to_stereo = @sqrt(@as(f64, 0.5));
    while (run.renderer.renderFrame() < end) {
        try files.workerDrain();
        try tick(files, receipts);
        const before = run.renderer.renderFrame();
        const frames: u32 = @intCast(@min(@as(u64, 32), end - before));
        const reads = files.reads;
        const pcm = try run.render(frames);
        defer a.free(pcm);
        try t.expectEqual(reads, files.reads);
        for (0..frames) |offset| {
            const frame = before + offset;
            const selected = if (retarget) |second| (if (frame >= second.install) second else first) else first;
            const gain = selected.gain(frame);
            const sample = decoded[@intCast(frame - source_origin)];
            // This oracle reads neither Runtime's matrix, controller targets,
            // immutable program spans nor per-layer observed gains. It uses
            // requested amplitudes, specified frame durations and known timing.
            const expected: f32 = @floatCast(4 * @as(f64, sample) * gain * center_to_stereo);
            try t.expectApproxEqAbs(expected, pcm[offset * 2], 0.00002);
            try t.expectApproxEqAbs(expected, pcm[offset * 2 + 1], 0.00002);
            if (retarget) |second| {
                if (frame >= second.install and frame < second.install + second.frames) {
                    evidence.retarget_samples += 1;
                } else if (frame >= second.install + second.frames) {
                    evidence.terminal_samples += 1;
                } else if (frame >= first.install and frame < first.install + first.frames) {
                    evidence.first_samples += 1;
                }
            } else if (frame >= first.install and frame < first.install + first.frames) {
                evidence.first_samples += 1;
            }
        }
        try tick(files, receipts);
    }
}

test "independent per-sample source ramp oracle covers installation and live retarget during a published fill transition" {
    const bytes = try build(false);
    defer a.free(bytes);
    const decoded = try stream.opusOracle(bytes);
    defer a.free(decoded);
    var list = try bindings();
    for (&list) |*binding| binding.ramps = .{ .attack = .{ .frames = 512 }, .release = .{ .frames = 512 } };
    const files = try stream.Files.create(bytes, config(&list));
    defer files.finish() catch unreachable;
    const run = files.run;
    var receipts: Receipts = .{};
    const source = try startReady(files, &receipts);
    const transition = try startTransition(files, &receipts);
    const primary_position = run.owner.latest_request_position;
    const before = run.renderer.renderFrame();
    const first: IndependentRamp = .{ .install = before + 128, .frames = 512, .from = std.math.pow(f64, 10, -24.0 / 20.0), .to = 0.125 };
    try t.expectEqual(first.install, try run.control.earliestPlanFrame());
    const first_ticket = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
    try tick(files, &receipts);
    var evidence: RampEvidence = .{};
    try renderRampOracleTo(files, &receipts, decoded, source.effective_frame, first.install + 32, first, null, &evidence);
    try t.expectEqual(first.install, (try receipts.executed(first_ticket)).effective_frame);
    // The next public input arrives 32 samples into the first ramp; its 128
    // frame scheduling lead installs at first+160, before first+512 completes.
    const second_frame = first.install + 160;
    const second: IndependentRamp = .{ .install = second_frame, .frames = 512, .from = first.gain(second_frame), .to = 0.0625 };
    try t.expectEqual(second.install, try run.control.earliestPlanFrame());
    const second_ticket = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.25 } }));
    try tick(files, &receipts);
    try t.expectEqual(receipts.entries[transition].ticket, run.owner.in_flight.?);
    try t.expectEqualDeep(primary_position, run.owner.latest_request_position);
    try renderRampOracleTo(files, &receipts, decoded, source.effective_frame, second.install + second.frames + 64, first, second, &evidence);
    try t.expectEqual(second.install, (try receipts.executed(second_ticket)).effective_frame);
    try t.expectEqual(@as(usize, 160), evidence.first_samples);
    try t.expectEqual(@as(usize, 512), evidence.retarget_samples);
    try t.expectEqual(@as(usize, 64), evidence.terminal_samples);
    try t.expect(receipts.entries[transition].terminal == null);
    const stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, &receipts);
    try expectMusicDrained(files, &receipts);
    _ = try receipts.executed(stop);
    try expectRejected(&receipts, transition, .cancelled);
}

const FillRingWitness = struct {
    const Entry = struct {
        handle: rt.streaming.Handle,
        identity: rt.streaming.SourceIdentity,
        consumed: u64 = 0,
        published: u64 = 0,
        produced: u64 = 0,
        consumed_wraps: u64 = 0,
        published_wraps: u64 = 0,
        produced_wraps: u64 = 0,
        maximum_available: u64 = 0,
        maximum_buffered: u64 = 0,
        observations: usize = 0,
    };
    entries: [4]Entry = undefined,
    request: u64,
    group: rt.GroupHandle,
    fn init(files: anytype, request: u64, group: rt.GroupHandle) !FillRingWitness {
        return initSegment(files, request, group, f.segments[1]);
    }
    fn initSegment(files: anytype, request: u64, group: rt.GroupHandle, segment: music.SegmentId) !FillRingWitness {
        var result: FillRingWitness = .{ .request = request, .group = group };
        var count: usize = 0;
        for (files.run.owner.generation.?.windows) |entry| if (entry) |window| {
            if (window.retiring or window.request_id != request or window.binding.segment != segment.value()) continue;
            try t.expect(count < result.entries.len);
            try t.expectEqual(group, window.group.?);
            const source = try files.run.owner.owned_streaming.?.renderSource(window.binding.handle);
            try t.expectEqual(@as(u64, 0), source.ring.consumed.load(.acquire));
            try t.expectEqual(@as(u64, 6144), source.ring.renderProduced());
            for (result.entries[0..count]) |previous| try t.expect(!std.meta.eql(previous.handle, window.binding.handle));
            result.entries[count] = .{ .handle = window.binding.handle, .identity = source.identity };
            count += 1;
        };
        try t.expectEqual(result.entries.len, count);
        try result.observe(files);
        return result;
    }
    fn observe(self: *FillRingWitness, files: anytype) !void {
        for (&self.entries) |*tracked| {
            var found: usize = 0;
            for (files.run.owner.generation.?.windows) |entry| if (entry) |window| {
                if (!std.meta.eql(window.binding.handle, tracked.handle)) continue;
                try t.expect(!window.retiring);
                try t.expectEqual(self.request, window.request_id);
                try t.expectEqual(self.group, window.group.?);
                found += 1;
            };
            try t.expectEqual(@as(usize, 1), found);
            const source = try files.run.owner.owned_streaming.?.renderSource(tracked.handle);
            try t.expectEqualDeep(tracked.identity, source.identity);
            try t.expectEqual(tracked.handle.generation, source.ring.generation);
            const capacity: u64 = source.ring.capacity_frames;
            try t.expectEqual(@as(u64, 8192), capacity);
            const consumed = source.ring.consumed.load(.acquire);
            const published = source.ring.renderProduced();
            const produced = source.ring.produced.load(.acquire);
            try t.expect(tracked.consumed <= consumed and tracked.published <= published and tracked.produced <= produced);
            try t.expect(consumed <= published and published <= produced);
            try t.expect(published - consumed <= capacity and produced - consumed <= capacity);
            // Count observed physical ring quotient changes, never a claimed
            // wrap count inferred from authored duration or host render frames.
            tracked.consumed_wraps += consumed / capacity - tracked.consumed / capacity;
            tracked.published_wraps += published / capacity - tracked.published / capacity;
            tracked.produced_wraps += produced / capacity - tracked.produced / capacity;
            tracked.maximum_available = @max(tracked.maximum_available, published - consumed);
            tracked.maximum_buffered = @max(tracked.maximum_buffered, produced - consumed);
            tracked.consumed = consumed;
            tracked.published = published;
            tracked.produced = produced;
            tracked.observations += 1;
        }
    }
    fn complete(self: *const FillRingWitness) !void {
        for (self.entries) |entry| {
            try t.expectEqual(@as(u64, 28800), entry.consumed);
            try t.expect(entry.consumed_wraps >= 2 and entry.published_wraps >= 2 and entry.produced_wraps >= 2);
            try t.expect(entry.maximum_available >= 6144 and entry.maximum_available <= 8192);
            try t.expect(entry.maximum_buffered >= 6144 and entry.maximum_buffered <= 8192);
            try t.expect(entry.observations > 100);
        }
    }
};

test "long single fill gain preserves each real ring generation through observed consumption and publication wraps" {
    const long_span: u64 = 28800;
    const bytes = try buildVariant(.{ .long_fill = true });
    defer a.free(bytes);
    const decoded = try stream.opusOracle(bytes);
    defer a.free(decoded);
    const list = try bindings();
    const files = try stream.Files.create(bytes, config(&list));
    defer files.finish() catch unreachable;
    const run = files.run;
    var receipts: Receipts = .{};
    const source = try startReady(files, &receipts);
    const transition = try startTransition(files, &receipts);
    const ticket = receipts.entries[transition].ticket;
    const fill_frame = source.effective_frame + long_span;
    const target_frame = fill_frame + long_span;
    const plan = run.owner.pending.?.transition.?;
    try t.expectEqual(fill_frame, plan.cursor.phases.items[0].execute_frame);
    try t.expectEqual(target_frame, plan.cursor.phases.items[1].execute_frame);
    var rings = try FillRingWitness.init(files, ticket.request_id, plan.groups[0].?);
    try renderTo(files, &receipts, fill_frame);
    try rings.observe(files);
    try checkPcm(files, &receipts, decoded, fill_frame, std.math.pow(f32, 10, f.gains_db[1] / 20));
    try rings.observe(files);
    const install = run.renderer.renderFrame() + 128;
    try t.expectEqual(install, try run.control.earliestPlanFrame());
    const envelope: IndependentRamp = .{ .install = install, .frames = ramp, .from = std.math.pow(f64, 10, -18.0 / 20.0), .to = 0.0625 };
    const gain = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.25 } }));
    try tick(files, &receipts);
    var evidence: RampEvidence = .{};
    while (run.renderer.renderFrame() < target_frame) {
        // Every 32-frame backend quantum is captured and independently checked;
        // inspect the actual four retained ring counters at each boundary.
        const end = @min(target_frame, run.renderer.renderFrame() + 32);
        try renderRampOracleTo(files, &receipts, decoded, fill_frame, end, envelope, null, &evidence);
        try rings.observe(files);
    }
    try rings.complete();
    try t.expectEqual(@as(usize, 32), evidence.first_samples);
    try t.expectEqual(install, (try receipts.executed(gain)).effective_frame);
    try t.expect(receipts.entries[transition].terminal == null);
    try checkPcm(files, &receipts, decoded, target_frame, std.math.pow(f32, 10, f.gains_db[3] / 20));
    try t.expectEqual(target_frame, (try receipts.executed(transition)).effective_frame);
    try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
    const stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, &receipts);
    try expectMusicDrained(files, &receipts);
    _ = try receipts.executed(stop);
    try receipts.complete();
}

// This host fixture adapts the established real-file/barrier mechanism from
// runtime_stream_fills_test. All Worker calls use one persistent real thread;
// no thread ownership, readiness, job completion or program state is rewritten.
const FaultDeadline = struct {
    began: std.Io.Timestamp,
    nanoseconds: i96,
    fn after(seconds: u32) FaultDeadline {
        return .{ .began = std.Io.Clock.awake.now(t.io), .nanoseconds = @as(i96, seconds) * std.time.ns_per_s };
    }
    fn expired(self: FaultDeadline) bool {
        return self.began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds >= self.nanoseconds;
    }
};
fn faultTimeoutExit(stage: []const u8, state: anytype, gate: ?*ReadGate) noreturn {
    std.debug.print("isolated single-fill-gain test INCOMPLETE/FAILED: timeout at {s}; Worker={s}; live ownership retained, exit124\n", .{ stage, @tagName(state) });
    if (gate) |value| std.debug.print("provider gate request={d} layer={d} minimum_ordinal={d} entered={} released={} timed_out={}\n", .{ value.target.request, value.target.layer, value.target.minimum_ordinal, value.entered.load(.acquire), value.release.load(.acquire), value.timed_out.load(.acquire) });
    // Only this isolated test process exits. Never free a live provider/Worker,
    // claim cleanup passed, join a wedged callback, or kill another process.
    std.process.exit(124);
}
const FaultWorker = struct {
    const State = enum(u8) { idle, requested, running, done, stopping, quiescent };
    owner: *music.MusicRuntime,
    thread: std.Thread = undefined,
    state: std.atomic.Value(State) = .init(.idle),
    worked: bool = false,
    failure: ?anyerror = null,
    lifetime: FaultDeadline,
    cleanup: ?FaultDeadline = null, // Host-only; never reset by nested waits.
    known_gate: ?*ReadGate = null, // Host-only; provider uses its own stable gate.
    fn create(owner: *music.MusicRuntime) !*FaultWorker {
        const self = try a.create(FaultWorker);
        errdefer a.destroy(self);
        self.* = .{ .owner = owner, .lifetime = FaultDeadline.after(60) };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    fn run(self: *FaultWorker) void {
        while (true) {
            if (self.lifetime.expired()) faultTimeoutExit("shared60s fixture lifetime", self.state.load(.acquire), null);
            switch (self.state.load(.acquire)) {
                .stopping => {
                    // Last callback action: no owner or fixture access follows.
                    self.state.store(.quiescent, .release);
                    return;
                },
                .requested => {
                    self.state.store(.running, .release);
                    self.worked = self.owner.workerOneV1() catch |err| failed: {
                        self.failure = err;
                        break :failed false;
                    };
                    self.state.store(.done, .release);
                },
                else => std.atomic.spinLoopHint(),
            }
        }
    }
    fn sharedExpired(self: *const FaultWorker) bool {
        return self.lifetime.expired() or (if (self.cleanup) |deadline| deadline.expired() else false);
    }
    fn checkShared(self: *const FaultWorker, stage: []const u8) void {
        if (self.sharedExpired()) {
            if (self.known_gate) |gate| {
                gate.timed_out.store(true, .release);
                gate.release.store(true, .release);
            }
            // The shared deadline is exhausted; releasing a known barrier
            // cannot renew the budget or authorize freeing live ownership.
            faultTimeoutExit(stage, self.state.load(.acquire), self.known_gate);
        }
    }
    fn begin(self: *FaultWorker) void {
        std.debug.assert(self.state.load(.acquire) == .idle);
        self.checkShared("begin Worker pump");
        self.failure = null;
        self.state.store(.requested, .release);
    }
    fn finish(self: *FaultWorker) !bool {
        const wait = FaultDeadline.after(5);
        var wait_failed = false;
        while (self.state.load(.acquire) != .done) {
            self.checkShared("Worker completion shared budget");
            if (wait.expired()) {
                wait_failed = true;
                if (self.known_gate) |gate| {
                    gate.timed_out.store(true, .release);
                    gate.release.store(true, .release);
                }
                // One grace for a released known barrier, clipped by the same
                // lifetime/cleanup deadline. A truly wedged job never unwinds.
                const grace = FaultDeadline.after(2);
                while (self.state.load(.acquire) != .done) {
                    if (grace.expired() or self.sharedExpired()) faultTimeoutExit("Worker did not return after release", self.state.load(.acquire), self.known_gate);
                    std.atomic.spinLoopHint();
                }
                break;
            }
            std.atomic.spinLoopHint();
        }
        const worked = self.worked;
        const failure = self.failure;
        self.state.store(.idle, .release);
        if (wait_failed) return error.FixtureWorkerTimeout;
        if (self.known_gate) |gate| if (gate.timed_out.load(.acquire)) return error.FixtureProviderTimeout;
        if (failure) |err| return err;
        return worked;
    }
    fn one(self: *FaultWorker) !bool {
        self.begin();
        return self.finish();
    }
    fn destroy(self: *FaultWorker) void {
        std.debug.assert(self.state.load(.acquire) == .idle);
        self.state.store(.stopping, .release);
        const wait = FaultDeadline.after(5);
        while (self.state.load(.acquire) != .quiescent) {
            if (wait.expired() or self.sharedExpired()) faultTimeoutExit("Worker stop acknowledgement", self.state.load(.acquire), self.known_gate);
            std.atomic.spinLoopHint();
        }
        // The callback acknowledged quiescence as its last action. This join
        // only reaps that exited callback; no provider or Runtime work remains.
        self.thread.join();
        a.destroy(self);
    }
};
const ReadTarget = struct { request: u64, layer: u64, minimum_ordinal: u64 = 8192 };
const ReadSelection = struct { handle: rt.streaming.Handle, identity: rt.streaming.SourceIdentity, job: u64, ordinal: u64 };
const ReadGate = struct {
    target: ReadTarget,
    selection: ?ReadSelection = null, // Published by entered's release store.
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    timed_out: std.atomic.Value(bool) = .init(false),
};
const FaultFiles = struct {
    run: *f.Run,
    worker: *FaultWorker,
    temporary: std.testing.TmpDir,
    bank_hash: [32]u8,
    sound_id: u64,
    encoded_hash: [32]u8,
    length: u64,
    file: ?std.Io.File = null,
    opens: usize = 0,
    reads: usize = 0,
    closes: usize = 0,
    wrong_owner: bool = false,
    gate: ?*ReadGate = null,
    fail: ?ReadTarget = null,
    failed_reads: usize = 0,
    fn create(bytes: []const u8, list: []const music.MusicLayerGainBindingV1) !*FaultFiles {
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        const sound = loaded.tables.sounds[0];
        const self = resources: {
            const run = try f.Run.create(config(list));
            errdefer run.finish() catch unreachable;
            const worker = try FaultWorker.create(run.owner);
            errdefer worker.destroy();
            const owned = try a.create(FaultFiles);
            owned.* = .{ .run = run, .worker = worker, .temporary = std.testing.tmpDir(.{}), .bank_hash = loaded.content_hash, .sound_id = sound.key.id, .encoded_hash = sound.audio_hash, .length = sound.blob_length };
            break :resources owned;
        };
        // From here the complete wrapper retains its provider and worker until
        // actual shutdown/close, including a failed load or source write.
        errdefer self.finish() catch unreachable;
        const run = self.run;
        const worker = self.worker;
        try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = "music.opus", .data = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)] });
        const ticket = try run.owner.loadBankWithSources(bytes, .{ .context = self, .open = open, .read_at = read, .close = close });
        try t.expect(try worker.one());
        try t.expect((try run.owner.pollLoad(ticket)) == .pending);
        try t.expectEqual(@as(usize, 0), self.opens);
        try t.expect(try worker.one());
        const ready = try run.owner.pollLoad(ticket);
        try t.expect(ready == .ready);
        run.bank = ready.ready.bank;
        try run.owner.acknowledgeLoad(ticket);
        try t.expectEqual(@as(usize, 1), self.opens);
        return self;
    }
    fn workerOnly(self: *FaultFiles) music.MusicSourceProviderV1.Error!void {
        if (!self.run.owner.worker_guard.load(.acquire) or self.run.owner.control_guard.load(.acquire)) {
            self.wrong_owner = true;
            return error.SourceReadFailed;
        }
    }
    fn open(raw: *anyopaque, request: music.MusicSourceProviderV1.Request) music.MusicSourceProviderV1.Error!music.MusicSourceProviderV1.Opened {
        const self: *FaultFiles = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (self.file != null or request.sound_id != self.sound_id or request.asset_generation != 1402 or request.encoded_bytes != self.length or !std.mem.eql(u8, &request.bank_hash, &self.bank_hash) or !std.mem.eql(u8, &request.encoded_hash, &self.encoded_hash)) return error.InvalidSource;
        self.file = self.temporary.dir.openFile(std.testing.io, "music.opus", .{}) catch return error.SourceUnavailable;
        self.opens += 1;
        return .{ .token = 1, .encoded_bytes = self.length };
    }
    fn selected(self: *FaultFiles, target: ReadTarget) ?ReadSelection {
        for (self.run.owner.owned_streaming.?.jobs) |job| {
            if (job.state.load(.acquire) != .running or job.descriptor.group != target.request or job.descriptor.layer != target.layer or job.ordinal < target.minimum_ordinal) continue;
            const source = self.run.owner.owned_streaming.?.renderSource(job.handle) catch return null;
            return .{ .handle = job.handle, .identity = source.identity, .job = job.descriptor.job, .ordinal = job.ordinal };
        }
        return null;
    }
    fn read(raw: *anyopaque, token: u64, offset: u64, output: []u8) music.MusicSourceProviderV1.Error!void {
        const self: *FaultFiles = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token != 1 or offset > self.length or output.len > self.length - offset) return error.InvalidSource;
        const file = self.file orelse return error.InvalidSource;
        self.reads += 1;
        if (self.gate) |gate| if (self.selected(gate.target)) |selection| {
            if (!gate.entered.load(.acquire)) {
                gate.selection = selection;
                gate.entered.store(true, .release);
                const wait = FaultDeadline.after(5);
                while (!gate.release.load(.acquire)) {
                    if (wait.expired() or self.worker.lifetime.expired()) {
                        gate.timed_out.store(true, .release);
                        gate.release.store(true, .release);
                        return error.SourceReadFailed;
                    }
                    std.atomic.spinLoopHint();
                }
                if (gate.timed_out.load(.acquire)) return error.SourceReadFailed;
            }
        };
        if (self.fail) |target| if (self.selected(target) != null) {
            self.failed_reads += 1;
            return error.SourceReadFailed;
        };
        const count = file.readPositionalAll(std.testing.io, output, offset) catch return error.SourceReadFailed;
        if (count != output.len) return error.SourceReadFailed;
    }
    fn close(raw: *anyopaque, token: u64) music.MusicSourceProviderV1.Error!void {
        const self: *FaultFiles = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token != 1) return error.InvalidSource;
        const file = self.file orelse return error.InvalidSource;
        file.close(std.testing.io);
        self.file = null;
        self.closes += 1;
    }
    fn workerDrain(self: *FaultFiles) !void {
        for (0..rt.streaming.release_profile.job_capacity + 1) |_| if (!try self.worker.one()) return;
        return error.WorkerQueueDidNotDrain;
    }
    fn blockRead(self: *FaultFiles, gate: *ReadGate, receipts: *Receipts) !void {
        self.gate = gate;
        self.worker.known_gate = gate;
        errdefer {
            self.gate = null;
            self.worker.known_gate = null;
        }
        const wait = FaultDeadline.after(5);
        // Some real refills use an already-decoded packet. Advance only until
        // the chosen fourth stem actually enters its next provider read.
        for (0..rt.streaming.release_profile.ring_frames / 32) |_| {
            self.worker.begin();
            while (!gate.entered.load(.acquire) and self.worker.state.load(.acquire) != .done) {
                self.worker.checkShared("provider entry shared budget");
                if (wait.expired()) {
                    gate.timed_out.store(true, .release);
                    gate.release.store(true, .release);
                    _ = try self.worker.finish();
                    return error.FixtureProviderTimeout;
                }
                std.atomic.spinLoopHint();
            }
            if (gate.entered.load(.acquire)) return;
            _ = try self.worker.finish();
            try tick(self, receipts);
            a.free(try self.run.render(32));
            try tick(self, receipts);
        }
        return error.MissingRealProviderRead;
    }
    fn releaseRead(self: *FaultFiles, gate: *ReadGate) !void {
        gate.release.store(true, .release);
        defer {
            self.gate = null;
            self.worker.known_gate = null;
        }
        _ = try self.worker.finish();
        if (gate.timed_out.load(.acquire)) return error.FixtureProviderTimeout;
    }
    fn expectExactBlockedRead(self: *FaultFiles, gate: *ReadGate) !ReadSelection {
        try t.expect(gate.entered.load(.acquire) and !gate.release.load(.acquire) and !gate.timed_out.load(.acquire));
        const selected_read = gate.selection orelse return error.MissingReadSelection;
        const source = try self.run.owner.owned_streaming.?.renderSource(selected_read.handle);
        try t.expectEqualDeep(selected_read.identity, source.identity);
        try t.expectEqual(selected_read.handle.generation, source.ring.generation);
        var windows: usize = 0;
        for (self.run.owner.generation.?.windows) |entry| if (entry) |window| {
            if (!std.meta.eql(window.binding.handle, selected_read.handle)) continue;
            try t.expectEqual(gate.target.request, window.request_id);
            try t.expectEqual(gate.target.layer, window.binding.layer);
            windows += 1;
        };
        try t.expectEqual(@as(usize, 1), windows);
        var jobs: usize = 0;
        for (self.run.owner.owned_streaming.?.jobs) |job| {
            if (job.state.load(.acquire) != .running or job.descriptor.job != selected_read.job) continue;
            try t.expectEqual(selected_read.handle, job.handle);
            try t.expectEqual(selected_read.ordinal, job.ordinal);
            try t.expectEqual(gate.target.request, job.descriptor.group);
            try t.expectEqual(gate.target.layer, job.descriptor.layer);
            jobs += 1;
        }
        try t.expectEqual(@as(usize, 1), jobs);
        return selected_read;
    }
    fn completeFailure(self: *FaultFiles, receipts: *Receipts) !rt.streaming.Handle {
        const target = self.fail orelse return error.MissingReadFailure;
        for (0..rt.streaming.release_profile.ring_frames / 32) |_| {
            try self.workerDrain();
            for (self.run.owner.owned_streaming.?.jobs) |job| {
                if (job.state.load(.acquire) != .completed or job.outcome != .failed or job.descriptor.group != target.request or job.descriptor.layer != target.layer or job.ordinal < target.minimum_ordinal) continue;
                try t.expectEqual(rt.streaming.stream.Failure.io, job.failure);
                return job.handle;
            }
            try tick(self, receipts);
            a.free(try self.run.render(32));
            try tick(self, receipts);
        }
        return error.MissingActualWorkerFailure;
    }
    fn finish(self: *FaultFiles) !void {
        std.debug.assert(self.worker.state.load(.acquire) == .idle and self.gate == null);
        if (self.worker.cleanup == null) self.worker.cleanup = FaultDeadline.after(10);
        self.worker.checkShared("begin cleanup");
        self.fail = null;
        try self.run.owner.shutdown();
        for (0..rt.streaming.release_profile.max_streams + 8) |_| {
            self.worker.checkShared("cleanup drain");
            try self.run.pump();
            try self.workerDrain();
            a.free(try self.run.render(256));
            try self.run.pump();
            const report = self.run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            self.worker.destroy();
            try t.expectEqual(@as(u64, 0), report.sample_leases);
            try t.expectEqual(@as(u64, 0), report.live_instances);
            try t.expectEqual(self.opens, self.closes);
            try t.expect(self.file == null and !self.wrong_owner);
            a.destroy(self.run.renderer);
            a.destroy(self.run.control);
            a.destroy(self.run);
            self.temporary.cleanup();
            a.destroy(self);
            return;
        }
        return error.DrainPending;
    }
};

fn activeRefillTarget(request: u64) !ReadTarget {
    return fillRefillTarget(request, false);
}
fn fillRefillTarget(request: u64, second: bool) !ReadTarget {
    return .{ .request = request, .layer = try bank.schema.music.hashName(if (second) "fill-b-layer-3" else "fill-a-layer-3") };
}

test "active fill gain and reserved stop or shutdown retain a blocked real refill until late Worker completion" {
    try activeFillBlockedRefill(false);
}

test "second fill gain and stop or shutdown retain a blocked real refill until late Worker completion" {
    try activeFillBlockedRefill(true);
}

fn activeFillBlockedRefill(two_fills: bool) !void {
    const bytes = try buildVariant(.{ .two_fills = two_fills, .bind_fill_b = two_fills, .long_fill = true });
    defer a.free(bytes);
    const single_list = try bindings();
    const all_list = try twoFillBindings();
    const list: []const music.MusicLayerGainBindingV1 = if (two_fills) &all_list else &single_list;
    for ([_]bool{ false, true }) |shutdown| {
        const files = try FaultFiles.create(bytes, list);
        defer files.finish() catch unreachable;
        const run = files.run;
        var receipts: Receipts = .{};
        _ = try startReady(files, &receipts);
        const sfx = try f.startSfx(run);
        const transition = try startTransition(files, &receipts);
        const ticket = receipts.entries[transition].ticket;
        const fill_index: usize = if (two_fills) 1 else 0;
        const entry = run.owner.pending.?.transition.?.cursor.phases.items[fill_index].execute_frame;
        const target = run.owner.pending.?.transition.?.cursor.phases.items[fill_index + 1].execute_frame;
        try renderTo(files, &receipts, entry + 8256);
        var gate: ReadGate = .{ .target = try fillRefillTarget(ticket.request_id, two_fills) };
        try files.blockRead(&gate, &receipts);
        var released = false;
        defer if (!released) files.releaseRead(&gate) catch unreachable;
        const blocked = try files.expectExactBlockedRead(&gate);
        try t.expect(run.owner.worker_guard.load(.acquire));
        try t.expectEqual(f.segments[fill_index + 1], (try run.owner.snapshotV1()).rendering_segment);
        const expected = try run.control.earliestPlanFrame();
        const gain = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
        try tick(files, &receipts);
        try t.expectEqual(receipts.entries[gain].ticket, run.owner.layer_in_flight.?);
        var stop: ?usize = null;
        if (shutdown) {
            // Real gain execution while refill is blocked, deliberately before
            // collection. Shutdown must acquire that installation, not erase it.
            a.free(try run.render(192));
            try run.owner.shutdown();
            try receipts.collect(run);
            try t.expectError(error.DrainPending, run.owner.destroyQuiescent());
            try t.expectEqual(@as(usize, 0), files.closes);
        } else {
            stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
            try tick(files, &receipts);
        }
        // Keep the actual provider read blocked across cancellation, gain
        // installation collection and the separate physical stop gates.
        for (0..16) |_| {
            a.free(try run.render(32));
            try tick(files, &receipts);
            if (receipts.entries[transition].terminal != null and receipts.entries[gain].terminal != null and (if (stop) |index| receipts.entries[index].terminal != null else true)) break;
        }
        try t.expectEqual(expected, (try receipts.executed(gain)).effective_frame);
        try expectRejected(&receipts, transition, .cancelled);
        if (stop) |index| _ = try receipts.executed(index);
        try t.expect(run.owner.worker_guard.load(.acquire));
        try t.expectEqualDeep(blocked, try files.expectExactBlockedRead(&gate));
        try t.expect(run.renderer.renderFrame() < target);
        if (!shutdown) {
            try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
            _ = try sfxCursor(run, sfx);
        }
        // releaseRead always relinquishes the gate and either observes Worker
        // completion or exits the isolated process. Never finish it twice if
        // it reports a real provider/Worker timeout after becoming idle.
        released = true;
        try files.releaseRead(&gate);
        try expectMusicDrained(files, &receipts);
        // A pre-target observation cannot establish no resurrection. Cross the
        // original target gate using real Render before final owner destruction.
        try renderTo(files, &receipts, target + 256);
        try expectAllTerminated(&receipts);
        try t.expect(run.owner.active_group == null and run.owner.layer_in_flight == null);
        try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
        try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).prepared_stream_windows);
        try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
        try t.expectEqual(@as(usize, if (shutdown) 0 else 1), run.renderer.activeVoiceCount());
        if (!shutdown) {
            _ = try sfxCursor(run, sfx);
            const tail = try run.render(64);
            defer a.free(tail);
            try t.expect(f.peak(tail) > 0.00001);
        }
    }
}

test "real required fill refill I/O failure after gain execution cannot resurrect target or lose gain custody" {
    try activeFillRefillFailure(false);
}

test "second fill real required refill I/O failure after gain cannot resurrect target or lose custody" {
    try activeFillRefillFailure(true);
}

fn activeFillRefillFailure(two_fills: bool) !void {
    const bytes = try buildVariant(.{ .two_fills = two_fills, .bind_fill_b = two_fills, .long_fill = true });
    defer a.free(bytes);
    const single_list = try bindings();
    const all_list = try twoFillBindings();
    const list: []const music.MusicLayerGainBindingV1 = if (two_fills) &all_list else &single_list;
    const files = try FaultFiles.create(bytes, list);
    defer files.finish() catch unreachable;
    const run = files.run;
    var receipts: Receipts = .{};
    _ = try startReady(files, &receipts);
    const sfx = try f.startSfx(run);
    const transition = try startTransition(files, &receipts);
    const ticket = receipts.entries[transition].ticket;
    const pending = run.owner.pending.?;
    const fill_index: usize = if (two_fills) 1 else 0;
    const entry = pending.transition.?.cursor.phases.items[fill_index].execute_frame;
    const target = pending.transition.?.cursor.phases.items[fill_index + 1].execute_frame;
    const fill_group = pending.transition.?.groups[fill_index].?;
    try renderTo(files, &receipts, entry + 8256);
    try t.expectEqual(f.segments[fill_index + 1], (try run.owner.snapshotV1()).rendering_segment);
    const gain = try gainRequest(files, &receipts, 0.5);
    try t.expect(receipts.entries[transition].terminal == null);
    files.fail = try fillRefillTarget(ticket.request_id, two_fills);
    _ = try files.completeFailure(&receipts);
    try t.expect(files.failed_reads > 0);
    try t.expectError(error.SourceReadFailed, run.pump());
    try receipts.collect(run);
    // Preserve the genuine running-source failure and the admitted suffix until
    // Render reaches the terminal predecessor; no replacement readiness exists.
    const reads = files.reads;
    const pcm = try run.render(@intCast(target + 64 - run.renderer.renderFrame()));
    defer a.free(pcm);
    try t.expectEqual(reads, files.reads);
    const ended = (try run.control.musicGroupTerminal(fill_group)).?;
    try t.expectEqual(.underrun, ended.reason);
    try t.expect(ended.boundary_frame > entry + 8192 and ended.boundary_frame < target);
    try t.expect(f.peak(pcm[pcm.len - 128 ..]) > 0.00001);
    try tick(files, &receipts);
    _ = try receipts.executed(gain);
    try expectRejected(&receipts, transition, .cancelled);
    try t.expectEqual(@as(u64, 1), (try run.owner.snapshotV1()).stream_fault_count);
    try t.expectEqual(ended.boundary_frame, (try run.owner.snapshotV1()).stream_fault.?.boundary_frame);
    files.fail = null;
    try expectMusicDrained(files, &receipts);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
    _ = try sfxCursor(run, sfx);
}

test "partial real destination voice preparation rolls back new controllers and permits gain-bound retry" {
    try destinationVoiceRollback(false);
}

test "third destination voice preparation rolls back both bound fills and retries without disturbing source or SFX" {
    try destinationVoiceRollback(true);
}

fn destinationVoiceRollback(two_fills: bool) !void {
    const bytes = try buildVariant(.{ .two_fills = two_fills, .bind_fill_b = two_fills });
    defer a.free(bytes);
    const single_list = try bindings();
    const all_list = try twoFillBindings();
    const list: []const music.MusicLayerGainBindingV1 = if (two_fills) &all_list else &single_list;
    const decoded = try stream.opusOracle(bytes);
    defer a.free(decoded);
    const files = try stream.Files.create(bytes, config(list));
    defer files.finish() catch unreachable;
    const run = files.run;
    var receipts: Receipts = .{};
    const source = try startReady(files, &receipts);
    _ = try gainRequest(files, &receipts, 0.5);
    const source_group = run.owner.active_group.?;
    const source_controller = (try run.owner.generation.?.layer_owner.?.get(source_group)).?;
    const targets = source_controller.controller.states;
    const sfx: ?rt.InstanceHandle = if (two_fills) try f.startSfx(run) else null;
    const position = run.owner.generation.?.director.?.last_position;
    const lease = try run.owner.acquireSoundV1(run.bank.?, f.sound_sfx);
    defer lease.release();
    var held: [54]rt.GroupHandle = undefined;
    var held_count: usize = 0;
    defer for (held[0..held_count]) |handle| run.control.releaseMusicGroup(handle) catch unreachable;
    const resident_segment = try bank.schema.music.hashName("sfx-asset");
    // 4 source + 1 SFX + 49 held + A(4) + B(4) leaves only two voices
    // for the target. Both destination controllers must unwind transactionally.
    const held_limit: usize = if (two_fills) 49 else 54;
    for (held[0..held_limit]) |*handle| {
        handle.* = try run.control.prepareMusicGroup(.{ .segment = resident_segment, .generation = run.bank.?.asset_generation, .layout = rt.channel_layout.mono, .segment_frames = span, .layers = &.{.{ .owner = lease.owner, .layout = rt.channel_layout.mono, .generation = run.bank.?.asset_generation }} }, run.renderer.mixer.output_layout, 48000);
        held_count += 1;
    }
    const groups = run.control.next_group_generation;
    const failed = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } }));
    var actual_failure = false;
    for (0..32) |_| {
        try files.workerDrain();
        const result = run.pump();
        try receipts.collect(run);
        if (result) |_| {} else |err| {
            try t.expectEqual(error.VoiceBudgetExceeded, err);
            actual_failure = true;
            break;
        }
        a.free(try run.render(32));
    }
    try t.expect(actual_failure);
    try expectRejected(&receipts, failed, .voice_budget_exceeded);
    try t.expectEqual(groups + @as(u64, if (two_fills) 2 else 1), run.control.next_group_generation); // Every fill constructed; target failed.
    try t.expect(run.owner.pending == null and run.owner.in_flight == null);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    // State acceptance may advance Director's position, but failed preparation
    // must not replace the still audible group's completed gain state.
    try t.expect(position != null);
    for (0..16) |_| {
        try step(files, &receipts, 32);
        if (run.owner.generation.?.requestWindowCount(receipts.entries[failed].ticket.request_id) == 0) break;
    }
    try t.expectEqual(@as(usize, 0), run.owner.generation.?.requestWindowCount(receipts.entries[failed].ticket.request_id));
    try t.expectEqual(source_group, run.owner.active_group.?);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expectEqualDeep(targets[0..4], source_controller.controller.states[0..4]);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try checkPcm(files, &receipts, decoded, source.effective_frame, 0.125);
    if (sfx) |instance| {
        const before_sfx = try sfxCursor(run, instance);
        try step(files, &receipts, 64);
        try t.expectEqual(before_sfx + 64, try sfxCursor(run, instance));
    }
    for (held[0..held_count]) |handle| try run.control.releaseMusicGroup(handle);
    held_count = 0;
    const retry = try startTransition(files, &receipts);
    try t.expect(receipts.entries[failed].ticket.request_id != receipts.entries[retry].ticket.request_id);
    const target_index: usize = if (two_fills) 2 else 1;
    const target = run.owner.pending.?.transition.?.cursor.phases.items[target_index].execute_frame;
    try t.expectEqual(@as(u32, if (two_fills) 4 else 3), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try renderTo(files, &receipts, target + 64);
    try t.expectEqual(target, (try receipts.executed(retry)).effective_frame);
    _ = try gainRequest(files, &receipts, 0.25);
    const stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, &receipts);
    try expectMusicDrained(files, &receipts);
    _ = try receipts.executed(stop);
    if (sfx) |instance| {
        try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
        _ = try sfxCursor(run, instance);
    }
}

const AllocationCut = struct {
    failing: *std.testing.FailingAllocator,
    offset: usize,
    frontier: ?usize = null,
    fn observe(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
        const self: *AllocationCut = @ptrCast(@alignCast(raw));
        if (stage != .before_schedule_prepare or self.frontier != null) return;
        self.frontier = self.failing.alloc_index;
        self.failing.fail_index = self.failing.alloc_index + self.offset;
    }
};
test "constructor allocator OOM before fill publication preserves old music SFX and permits a fresh ticket" {
    // Execution allocation, partial first controller, and second controller:
    // actual readiness is complete before the existing test-only barrier arms.
    for ([_]usize{ 0, 3, 6 }) |offset| try allocationFailure(offset);
}
fn allocationFailure(offset: usize) !void {
    const bytes = try build(false);
    defer a.free(bytes);
    const oracle = try stream.opusOracle(bytes);
    defer a.free(oracle);
    const list = try bindings();
    var failing = std.testing.FailingAllocator.init(a, .{});
    const files = try stream.Files.createWithOwnerAllocator(bytes, config(&list), failing.allocator());
    var finished = false;
    defer if (!finished) {
        files.run.owner.test_tick_hook = null;
        failing.fail_index = std.math.maxInt(usize);
        files.finish() catch unreachable;
    };
    const run = files.run;
    var receipts: Receipts = .{};
    const start = try startReady(files, &receipts);
    _ = try gainRequest(files, &receipts, 0.5);
    const sfx = try f.startSfx(run);
    const source_group = run.owner.active_group.?;
    const source_controller = (try run.owner.generation.?.layer_owner.?.get(source_group)).?;
    const targets = source_controller.controller.states;
    const before = try run.owner.snapshotV1();
    const failed = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } }));
    var cut: AllocationCut = .{ .failing = &failing, .offset = offset };
    run.owner.test_tick_hook = .{ .context = &cut, .call = AllocationCut.observe };
    var saw_oom = false;
    for (0..32) |_| {
        try files.workerDrain();
        const result = run.pump();
        try receipts.collect(run);
        if (result) |_| {} else |err| {
            try t.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
            break;
        }
        a.free(try run.render(32));
    }
    try t.expect(saw_oom and failing.has_induced_failure);
    try t.expectEqual((cut.frontier orelse return error.MissingAllocationCut) + offset, failing.alloc_index);
    run.owner.test_tick_hook = null;
    failing.fail_index = std.math.maxInt(usize);
    try expectRejected(&receipts, failed, .out_of_memory);
    try t.expect(run.owner.pending == null);
    try t.expectEqual(source_group, run.owner.active_group.?);
    try t.expectEqual(before.committed_state, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqualDeep(targets[0..4], source_controller.controller.states[0..4]);
    for (0..16) |_| {
        try step(files, &receipts, 32);
        if (run.owner.generation.?.requestWindowCount(receipts.entries[failed].ticket.request_id) == 0) break;
    }
    try t.expectEqual(@as(usize, 0), run.owner.generation.?.requestWindowCount(receipts.entries[failed].ticket.request_id));
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    const sfx_before = try sfxCursor(run, sfx);
    try checkPcm(files, &receipts, oracle, start.effective_frame, 0.125);
    try t.expect((try sfxCursor(run, sfx)) > sfx_before);
    const retry = try startTransition(files, &receipts);
    try t.expect(receipts.entries[retry].ticket.request_id != receipts.entries[failed].ticket.request_id);
    const target = run.owner.pending.?.transition.?.cursor.phases.items[1].execute_frame;
    try renderTo(files, &receipts, target + 64);
    try t.expectEqual(target, (try receipts.executed(retry)).effective_frame);
    _ = try gainRequest(files, &receipts, 0.25);
    const stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, &receipts);
    try expectMusicDrained(files, &receipts);
    _ = try receipts.executed(stop);
    _ = try sfxCursor(run, sfx);
    try files.finish();
    finished = true;
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "constructor allocator OOM in subordinate gain preserves the published primary fill ticket" {
    const bytes = try build(false);
    defer a.free(bytes);
    const oracle = try stream.opusOracle(bytes);
    defer a.free(oracle);
    const list = try bindings();
    var failing = std.testing.FailingAllocator.init(a, .{});
    const files = try stream.Files.createWithOwnerAllocator(bytes, config(&list), failing.allocator());
    var finished = false;
    defer if (!finished) {
        failing.fail_index = std.math.maxInt(usize);
        files.finish() catch unreachable;
    };
    const run = files.run;
    var receipts: Receipts = .{};
    const start = try startReady(files, &receipts);
    _ = try gainRequest(files, &receipts, 0.5);
    const sfx = try f.startSfx(run);
    const primary = try startTransition(files, &receipts);
    const primary_ticket = receipts.entries[primary].ticket;
    const primary_position = run.owner.latest_request_position;
    const pending = run.owner.pending.?;
    const target = pending.transition.?.cursor.phases.items[1].execute_frame;
    const group = run.owner.active_group.?;
    const controller = (try run.owner.generation.?.layer_owner.?.get(group)).?;
    const targets = controller.controller.states;
    const parameter_index = controller.parameters[0];
    const value = run.owner.generation.?.director.?.values[parameter_index];
    // All open/initial decoder work is completed before the Control-only gain.
    try files.workerDrain();
    const failed = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.25 } }));
    const frontier = failing.alloc_index;
    failing.fail_index = frontier;
    const result = run.pump();
    failing.fail_index = std.math.maxInt(usize);
    try t.expectError(error.OutOfMemory, result);
    try t.expect(failing.has_induced_failure);
    try t.expectEqual(frontier, failing.alloc_index);
    try receipts.collect(run);
    try expectRejected(&receipts, failed, .out_of_memory);
    try t.expectEqual(primary_ticket, run.owner.in_flight.?);
    try t.expectEqualDeep(primary_position, run.owner.latest_request_position);
    try t.expectEqual(pending.transition.?, run.owner.pending.?.transition.?);
    try t.expect(receipts.entries[primary].terminal == null);
    try t.expect(run.owner.layer_in_flight == null and controller.pending_request == null);
    try t.expectEqual(value, run.owner.generation.?.director.?.values[parameter_index]);
    try t.expectEqualDeep(targets[0..4], controller.controller.states[0..4]);
    const sfx_before = try sfxCursor(run, sfx);
    try checkPcm(files, &receipts, oracle, start.effective_frame, 0.125);
    try t.expect((try sfxCursor(run, sfx)) > sfx_before);
    const retry = try gainRequest(files, &receipts, 0.25);
    try t.expect(receipts.entries[retry].ticket.request_id != receipts.entries[failed].ticket.request_id);
    try t.expectEqual(primary_ticket, run.owner.in_flight.?);
    try t.expectEqualDeep(primary_position, run.owner.latest_request_position);
    try checkPcm(files, &receipts, oracle, start.effective_frame, 0.0625);
    try renderTo(files, &receipts, target + 64);
    try t.expectEqual(target, (try receipts.executed(primary)).effective_frame);
    const stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, &receipts);
    try expectMusicDrained(files, &receipts);
    _ = try receipts.executed(stop);
    _ = try sfxCursor(run, sfx);
    try files.finish();
    finished = true;
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

// Stable-source continuity composes public parameter ownership with four real
// streamed stems. The expected PCM uses only the decoded asset, authored loop,
// requested ramp and actual public phase times, never observed layer gains.
const PausedGainOracle = struct {
    source: u64,
    loop_span: u64 = span,
    envelope: IndependentRamp,
    pause: ?u64 = null,
    resume_frame: ?u64 = null,
    ramp_samples: usize = 0,
    paused_samples: usize = 0,
    terminal_samples: usize = 0,
    loop_samples: usize = 0,
    audible_samples: usize = 0,

    fn check(self: *PausedGainOracle, decoded: []const f32, before: u64, pcm: []const f32) !void {
        const center_to_stereo = @sqrt(@as(f64, 0.5));
        for (0..pcm.len / 2) |offset| {
            const frame = before + offset;
            var held: u64 = 0;
            if (self.pause) |paused| if (frame >= paused) {
                if (self.resume_frame == null or frame < self.resume_frame.?) {
                    try t.expectEqual(@as(f32, 0), pcm[offset * 2 + 1]);
                    self.paused_samples += 1;
                    continue;
                }
                held = self.resume_frame.? - paused;
            };
            const music_frame = frame - held;
            const source_frame = music_frame - self.source;
            const sample = decoded[@intCast(source_frame % self.loop_span)];
            const gain = self.envelope.gain(music_frame);
            const expected: f32 = @floatCast(4 * @as(f64, sample) * gain * center_to_stereo);
            // The resident SFX is explicitly hard-left, so this right channel
            // remains an independent music-only oracle throughout continuity.
            try t.expectApproxEqAbs(expected, pcm[offset * 2 + 1], 0.00002);
            self.audible_samples += @intFromBool(@abs(expected) > 0.00001);
            self.loop_samples += @intFromBool(source_frame >= self.loop_span);
            if (music_frame >= self.envelope.install and music_frame < self.envelope.install + self.envelope.frames) self.ramp_samples += 1;
            if (music_frame >= self.envelope.install + self.envelope.frames) self.terminal_samples += 1;
        }
    }
};
fn renderPausedGain(files: *stream.Files, receipts: *Receipts, decoded: []const f32, oracle: *PausedGainOracle, frames: u32, pause_index: ?usize, resume_index: ?usize) !void {
    const before = files.run.renderer.renderFrame();
    const reads = files.reads;
    const pcm = try files.run.render(frames);
    defer a.free(pcm);
    try t.expectEqual(reads, files.reads);
    try tick(files, receipts);
    if (pause_index) |index| oracle.pause = (try receipts.executed(index)).effective_frame;
    if (resume_index) |index| oracle.resume_frame = (try receipts.executed(index)).effective_frame;
    try oracle.check(decoded, before, pcm);
    if (oracle.pause) |paused| if (before >= paused and (oracle.resume_frame == null or before + frames <= oracle.resume_frame.?)) {
        var audible_sfx: usize = 0;
        for (0..pcm.len / 2) |offset| audible_sfx += @intFromBool(@abs(pcm[offset * 2]) > 0.00001);
        try t.expect(audible_sfx > 8);
    };
}
fn stableStreamHandles(run: *f.Run, group: rt.GroupHandle) ![4]rt.streaming.Handle {
    var handles: [4]rt.streaming.Handle = undefined;
    const live = run.renderer.musicGroup(group).?;
    for (&handles, 0..) |*handle, index| handle.* = try run.owner.owned_streaming.?.handleForSource(live.layers[index].stream().?);
    return handles;
}
fn expectFrozenGain(before: rt.MusicGroupObservation, after: rt.MusicGroupObservation) !void {
    try t.expect(before.paused and after.paused);
    try t.expectEqual(before.group, after.group);
    try t.expectEqual(before.source_incarnation, after.source_incarnation);
    try t.expectEqual(before.cursor, after.cursor);
    try t.expectEqual(before.loop_epoch, after.loop_epoch);
    try t.expectEqual(before.mutation_epoch, after.mutation_epoch);
    try t.expectEqual(before.transport_epoch, after.transport_epoch);
    try t.expectEqual(@as(u16, 4), after.layer_count);
    for (before.layers[0..4], after.layers[0..4]) |old, held| {
        try t.expectEqual(old.automation_generation, held.automation_generation);
        try t.expectEqual(old.automation_revision, held.automation_revision);
        try t.expectEqual(old.automation_elapsed, held.automation_elapsed);
        try t.expectEqual(old.automation_suspended, held.automation_suspended);
        try t.expectEqual(old.sample_reads, held.sample_reads);
        try t.expectEqual(@as(u32, @bitCast(old.gain)), @as(u32, @bitCast(held.gain)));
    }
}
fn expectThreeReadyResumeStems(run: *f.Run, request: u64, coordinate: rt.music_group.ContinuityCoordinate) !void {
    try t.expectEqual(request, run.owner.resuming_request.?);
    const generation = run.owner.generation.?;
    const readiness = generation.readiness.?;
    try t.expect(readiness.complete);
    try t.expectEqual(@as(u16, 4), readiness.count);
    var accepted_ready: usize = 0;
    var render_ready: usize = 0;
    for (readiness.bindings[0..4], readiness.observations[0..4], readiness.failures[0..4], readiness.identities[0..4]) |binding, observation, failure, identity| {
        var matching_windows: usize = 0;
        for (generation.windows) |entry| if (entry) |window| {
            if (window.retiring or window.request_id != request or !std.meta.eql(window.binding.handle, binding.handle)) continue;
            try t.expectEqual(binding.layer, window.binding.layer);
            try t.expectEqual(@as(u64, 0), window.binding.cue);
            matching_windows += 1;
        };
        try t.expectEqual(@as(usize, 1), matching_windows);
        try t.expectEqual(.none, failure);
        try t.expectEqual(binding.handle.generation, identity.stream_generation);
        try t.expectEqual(coordinate.transport_epoch + 1, identity.transport_epoch);
        try t.expectEqual(coordinate.cursor, identity.start_cursor);
        try t.expectEqual(coordinate.loop_epoch, identity.start_loop_epoch);
        const fresh = try generation.sourceFor(request, binding.layer);
        try t.expectEqualDeep(identity, fresh.identity);
        const accepted = observation.payload.readiness_snapshot.expected.ready;
        const visible = fresh.ready(binding.source_cursor, coordinate.loop_epoch);
        try t.expectEqual(accepted, visible);
        accepted_ready += @intFromBool(accepted);
        render_ready += @intFromBool(visible);
    }
    try t.expectEqual(@as(usize, 3), accepted_ready);
    try t.expectEqual(@as(usize, 3), render_ready);
}
fn publicStreamPauseGainWitness(fail_first_resume: bool) !void {
    const bytes = try build(false);
    defer a.free(bytes);
    const decoded = try stream.opusOracle(bytes);
    defer a.free(decoded);
    var list = try bindings();
    for (&list) |*binding| binding.ramps = .{ .attack = .{ .frames = 1000 }, .release = .{ .frames = 1000 } };
    const files = try stream.Files.create(bytes, config(&list));
    var finished = false;
    defer if (!finished) {
        // A cleanup problem must not replace the first witness failure.
        files.fail_read = false;
        files.finish() catch |err| std.debug.print("stream pause gain cleanup: {t}\n", .{err});
    };
    const run = files.run;
    var receipts: Receipts = .{};
    const source = try startReady(files, &receipts);
    const group = run.owner.active_group.?;
    const current = (try run.owner.generation.?.layer_owner.?.get(group)).?;
    const sfx = try f.startSfx(run);
    // The resumed source crosses its genuine authored loop during the ramp.
    try renderTo(files, &receipts, source.effective_frame + span - 512);
    const install = try run.control.earliestPlanFrame();
    const gain = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
    try tick(files, &receipts);
    const program = current.pending_request.?.program;
    const immutable = (try run.control.layerProgramObservation(program)).content_hash;
    var oracle: PausedGainOracle = .{ .source = source.effective_frame, .envelope = .{ .install = install, .frames = 1000, .from = std.math.pow(f64, 10, -24.0 / 20.0), .to = 0.125 } };
    try renderPausedGain(files, &receipts, decoded, &oracle, 256, null, null);
    const installed = try receipts.executed(gain);
    try t.expectEqual(install, installed.effective_frame);
    try t.expect(current.pending_request == null and current.last_terminal == null);
    const pause_at = try run.control.earliestPlanFrame();
    const pause = try receipts.add(try run.owner.submitV1(run.bank.?, .pause));
    try tick(files, &receipts);
    try renderPausedGain(files, &receipts, decoded, &oracle, 256, pause, null);
    try t.expectEqual(pause_at, oracle.pause.?);
    try t.expect(oracle.pause.? > install and oracle.pause.? < install + 1000);
    const coordinate = run.owner.paused_coordinate.?;
    const frozen = try run.control.musicVoiceObservation(group);
    const old_handles = try stableStreamHandles(run, group);
    try t.expectEqual(oracle.pause.?, coordinate.frame);
    try t.expectEqual((oracle.pause.? - source.effective_frame) % span, frozen.cursor);
    for (frozen.layers[0..4]) |layer| try t.expectEqual(oracle.pause.? - install, layer.automation_elapsed);
    try files.workerDrain();
    try tick(files, &receipts);
    const sfx_before = try sfxCursor(run, sfx);
    try renderPausedGain(files, &receipts, decoded, &oracle, 256, null, null);
    try expectFrozenGain(frozen, try run.control.musicVoiceObservation(group));
    try t.expectEqual(sfx_before + 256, try sfxCursor(run, sfx));

    var failed_resume: ?usize = null;
    if (fail_first_resume) {
        const failed = try receipts.add(try run.owner.submitV1(run.bank.?, .@"resume"));
        failed_resume = failed;
        try tick(files, &receipts);
        files.fail_read = true;
        try files.workerDrain();
        files.fail_read = false;
        try t.expectError(error.SourceReadFailed, run.pump());
        try receipts.collect(run);
        try expectRejected(&receipts, failed, .source_io);
        try t.expect(files.failed_reads > 0);
        try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
        try t.expectEqual(coordinate, run.owner.paused_coordinate.?);
        try t.expectEqual(old_handles, try stableStreamHandles(run, group));
        try expectFrozenGain(frozen, try run.control.musicVoiceObservation(group));
        try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
        try t.expect(program.eql(current.controller.preparedProgram().?));
        try t.expectEqual(immutable, (try run.control.layerProgramObservation(program)).content_hash);
        try t.expect(current.last_terminal == null);
    }

    const resume_index = try receipts.add(try run.owner.submitV1(run.bank.?, .@"resume"));
    if (failed_resume) |failed| try t.expect(receipts.entries[failed].ticket.request_id != receipts.entries[resume_index].ticket.request_id);
    try tick(files, &receipts);
    // Three real fresh stem jobs cannot publish a partial source replacement.
    for (0..3) |_| try t.expect(try run.owner.workerOneV1());
    try tick(files, &receipts);
    try t.expect(run.owner.pending == null);
    const partial_sfx = try sfxCursor(run, sfx);
    try renderPausedGain(files, &receipts, decoded, &oracle, 256, null, null);
    try expectFrozenGain(frozen, try run.control.musicVoiceObservation(group));
    try t.expectEqual(old_handles, try stableStreamHandles(run, group));
    try t.expectEqual(partial_sfx + 256, try sfxCursor(run, sfx));
    try expectThreeReadyResumeStems(run, receipts.entries[resume_index].ticket.request_id, coordinate);
    try t.expect(receipts.entries[resume_index].terminal == null and current.last_terminal == null);
    try files.workerDrain();
    try tick(files, &receipts);
    try renderPausedGain(files, &receipts, decoded, &oracle, 256, null, null);
    try expectFrozenGain(frozen, try run.control.musicVoiceObservation(group));
    try t.expect(run.owner.pending != null);
    try renderPausedGain(files, &receipts, decoded, &oracle, 256, null, resume_index);
    const resumed = try receipts.executed(resume_index);
    const resumed_observation = try run.control.musicVoiceObservation(group);
    try t.expect(!resumed_observation.paused);
    const fresh_handles = try stableStreamHandles(run, group);
    for (old_handles, fresh_handles) |old, fresh| {
        try t.expect(!std.meta.eql(old, fresh));
        try t.expectError(error.StaleStream, run.owner.owned_streaming.?.openOptions(old));
    }
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).source_continuity_descriptors);
    try t.expectEqual(group, run.owner.active_group.?);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(coordinate.transport_epoch, resumed.token.transport_epoch.value());
    try t.expectEqual(coordinate.transport_epoch + 1, resumed_observation.transport_epoch);
    try t.expectEqual(installed.token.transport_epoch.value() + 2, resumed_observation.transport_epoch);
    try t.expect(program.eql(current.controller.preparedProgram().?));
    try t.expectEqual(immutable, (try run.control.layerProgramObservation(program)).content_hash);
    for (resumed_observation.layers[0..4]) |layer| {
        try t.expectEqual(program.generation, layer.automation_generation);
        try t.expectEqual(oracle.pause.? - install + run.renderer.renderFrame() - resumed.effective_frame, layer.automation_elapsed);
    }
    const resumed_source_frame = run.renderer.renderFrame() - source.effective_frame - (resumed.effective_frame - oracle.pause.?);
    try t.expectEqual(resumed_source_frame % span, resumed_observation.cursor);
    try t.expectEqual(resumed_source_frame / span, resumed_observation.loop_epoch);
    try t.expectEqual(@as(usize, 1), (try run.control.layerProgramUsage()).programs);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    const endpoint = install + 1000 + resumed.effective_frame - oracle.pause.?;
    const end = ((endpoint + 31) / 32) * 32 + 64;
    while (run.renderer.renderFrame() < end) {
        try files.workerDrain();
        try tick(files, &receipts);
        try renderPausedGain(files, &receipts, decoded, &oracle, 32, null, null);
    }
    const terminal = current.last_terminal orelse return error.MissingAutomationTerminal;
    try t.expect(terminal.program.eql(program));
    for (terminal.tracks[0..4]) |track| {
        try t.expectEqual(endpoint, track.frame);
        try t.expectEqual(@as(u64, 1000), track.elapsed_source_frames);
        try t.expectEqual(@as(f32, 0.125), @as(f32, @bitCast(track.gain_bits)));
    }
    try t.expectEqual(@as(usize, 1000), oracle.ramp_samples);
    try t.expectEqual(resumed.effective_frame - oracle.pause.?, oracle.paused_samples);
    try t.expect(oracle.loop_samples > 128 and oracle.terminal_samples >= 64 and oracle.audible_samples > 128);
    try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
    const stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, &receipts);
    try expectMusicDrained(files, &receipts);
    _ = try receipts.executed(stop);
    try t.expectEqual(@as(usize, 0), (try run.control.layerProgramUsage()).programs);
    try t.expectEqual(@as(usize, 0), run.control.source_continuity_manager.?.retained());
    try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
    const final_sfx = try sfxCursor(run, sfx);
    const reads = files.reads;
    const pcm = try run.render(64);
    defer a.free(pcm);
    try t.expectEqual(reads, files.reads);
    try t.expectEqual(final_sfx + 64, try sfxCursor(run, sfx));
    try t.expect(f.peak(pcm) > 0.00001);
    for (0..pcm.len / 2) |index| try t.expectEqual(@as(f32, 0), pcm[index * 2 + 1]);
    try files.finish();
    finished = true;
}

test "public stable streamed source pause freezes owned gain and partial resume preserves exact PCM endpoint" {
    try publicStreamPauseGainWitness(false);
}

test "public stable streamed source failed resume preserves owned gain and genuine retry reaches exact PCM endpoint" {
    try publicStreamPauseGainWitness(true);
}

// Fill interruption has two physical gates: the original route cancellation,
// then the separately scheduled pause. Learn each actual public phase before
// checking that quantum; never substitute the requested/earliest pause time.
fn stepActiveFillPauseGain(files: *stream.Files, receipts: *Receipts, decoded: []const f32, oracle: *PausedGainOracle, frames: u32, pause: ?usize, resume_index: ?usize, sfx: rt.InstanceHandle) !void {
    try files.workerDrain();
    try tick(files, receipts);
    const run = files.run;
    const before = run.renderer.renderFrame();
    const sfx_before = try sfxCursor(run, sfx);
    const reads = files.reads;
    const pcm = try run.render(frames);
    defer a.free(pcm);
    try t.expectEqual(reads, files.reads);
    try tick(files, receipts);
    if (pause) |index| if (receipts.entries[index].terminal != null) {
        oracle.pause = (try receipts.executed(index)).effective_frame;
    };
    if (resume_index) |index| if (receipts.entries[index].terminal != null) {
        oracle.resume_frame = (try receipts.executed(index)).effective_frame;
    };
    try oracle.check(decoded, before, pcm);
    try t.expectEqual(sfx_before + @as(f32, @floatFromInt(frames)), try sfxCursor(run, sfx));
    if (oracle.pause) |paused| if (before >= paused and (oracle.resume_frame == null or before + frames <= oracle.resume_frame.?)) {
        var audible_sfx: usize = 0;
        for (0..pcm.len / 2) |offset| audible_sfx += @intFromBool(@abs(pcm[offset * 2]) > 0.00001);
        try t.expect(audible_sfx > 8);
    };
}

fn rejectContinuationGain(files: *stream.Files, receipts: *Receipts) !void {
    const run = files.run;
    const position = run.owner.latest_request_position;
    const parameters = run.owner.generation.?.director.?.values;
    const index = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.25 } }));
    try tick(files, receipts);
    try expectRejected(receipts, index, .request_in_progress);
    try t.expectEqualDeep(position, run.owner.latest_request_position);
    try t.expectEqualDeep(parameters, run.owner.generation.?.director.?.values);
    try t.expect(run.owner.layer_in_flight == null);
}

fn publicActiveFillPauseGainWitness(fail_resume: bool) !void {
    const long_span: u64 = 28800;
    const bytes = try buildVariant(.{ .long_fill = true, .direct_after_a = true });
    defer a.free(bytes);
    const decoded = try stream.opusOracle(bytes);
    defer a.free(decoded);
    var list = try bindings();
    for (&list) |*binding| binding.ramps = .{ .attack = .{ .frames = 1000 }, .release = .{ .frames = 1000 } };
    const files = try stream.Files.create(bytes, config(&list));
    var finished = false;
    defer if (!finished) {
        // Restore provider behavior before bounded teardown, preserving the
        // original witness failure if cleanup also reports a problem.
        files.fail_read = false;
        files.finish() catch |err| std.debug.print("active fill pause gain cleanup: {t}\n", .{err});
    };
    const run = files.run;
    var receipts: Receipts = .{};
    const source = try startReady(files, &receipts);
    const sfx = try f.startSfx(run);
    const transition = try startTransition(files, &receipts);
    const ticket = receipts.entries[transition].ticket;
    const original = run.owner.pending.?.transition.?;
    try t.expectEqual(@as(u16, 2), original.cursor.phases.count);
    const entry = original.cursor.phases.items[0].execute_frame;
    const old_target = original.cursor.phases.items[1].execute_frame;
    const group = original.groups[0].?;
    const old_target_group = original.groups[1].?;
    try t.expectEqual(source.effective_frame + long_span, entry);
    try t.expectEqual(entry + long_span, old_target);
    var rings = try FillRingWitness.init(files, ticket.request_id, group);
    try renderTo(files, &receipts, entry + 8256);
    try rings.observe(files);
    for (rings.entries) |ring| {
        try t.expect(ring.consumed > rt.streaming.release_profile.ring_frames);
        try t.expect(ring.consumed_wraps >= 1 and ring.published_wraps >= 1 and ring.produced_wraps >= 1);
    }
    try t.expectEqual(group, run.owner.active_group.?);
    try t.expectEqual(f.segments[1], (try run.owner.snapshotV1()).rendering_segment);
    const authored_source = try run.control.musicGroupSource(group);
    const current = (try run.owner.generation.?.layer_owner.?.get(group)).?;
    const old_handles = try stableStreamHandles(run, group);
    var old_sources: [4]rt.streaming.SourceIdentity = undefined;
    for (old_handles, &old_sources) |handle, *identity| identity.* = (try run.owner.owned_streaming.?.renderSource(handle)).identity;
    const position = run.owner.latest_request_position;
    const install = try run.control.earliestPlanFrame();
    const gain = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.75 } }));
    try tick(files, &receipts);
    const program = current.pending_request.?.program;
    const immutable = (try run.control.layerProgramObservation(program)).content_hash;
    try t.expectEqual(ticket, run.owner.in_flight.?);
    try t.expectEqualDeep(position, run.owner.latest_request_position);
    try t.expectEqual(original, run.owner.pending.?.transition.?);
    var oracle: PausedGainOracle = .{ .source = entry, .loop_span = long_span, .envelope = .{ .install = install, .frames = 1000, .from = std.math.pow(f64, 10, -18.0 / 20.0), .to = 0.1875 } };
    try stepActiveFillPauseGain(files, &receipts, decoded, &oracle, 256, null, null, sfx);
    const installed = try receipts.executed(gain);
    try t.expectEqual(install, installed.effective_frame);
    try t.expect(receipts.entries[transition].terminal == null and current.last_terminal == null);
    const pause = try receipts.add(try run.owner.submitV1(run.bank.?, .pause));
    try tick(files, &receipts);
    for (0..24) |_| {
        if (oracle.pause != null and run.owner.pending == null) break;
        try stepActiveFillPauseGain(files, &receipts, decoded, &oracle, 32, pause, null, sfx);
    }
    const paused = try receipts.executed(pause);
    try expectRejected(&receipts, transition, .cancelled);
    try t.expectEqual(paused.effective_frame, oracle.pause.?);
    try t.expect(paused.effective_frame > install and paused.effective_frame < install + 1000);
    try t.expect(run.owner.pending == null and run.owner.fill_continuation != null);
    const coordinate = run.owner.paused_coordinate.?;
    const frozen = try run.control.musicVoiceObservation(group);
    try t.expectEqual(paused.effective_frame, coordinate.frame);
    try t.expectEqual(paused.effective_frame - entry, frozen.cursor);
    try t.expectEqual(@as(u64, 0), frozen.loop_epoch);
    try t.expectEqual(authored_source.source_incarnation, frozen.source_incarnation);
    for (frozen.layers[0..4]) |layer| {
        try t.expectEqual(program.generation, layer.automation_generation);
        try t.expectEqual(paused.effective_frame - install, layer.automation_elapsed);
        try t.expect(layer.automation_suspended);
    }
    try rejectContinuationGain(files, &receipts);
    try stepActiveFillPauseGain(files, &receipts, decoded, &oracle, 512, null, null, sfx);
    try expectFrozenGain(frozen, try run.control.musicVoiceObservation(group));
    try t.expectEqualDeep(authored_source, try run.control.musicGroupSource(group));
    try t.expectEqual(old_handles, try stableStreamHandles(run, group));
    try t.expect(program.eql(current.controller.preparedProgram().?));
    try t.expectEqual(immutable, (try run.control.layerProgramObservation(program)).content_hash);
    try t.expect(current.last_terminal == null);

    const resume_index = try receipts.add(try run.owner.submitV1(run.bank.?, .@"resume"));
    const resume_ticket = receipts.entries[resume_index].ticket;
    try tick(files, &receipts);
    try t.expectEqual(resume_ticket.request_id, run.owner.resuming_request.?);
    try t.expect(run.owner.pending == null);
    try rejectContinuationGain(files, &receipts);
    try t.expectEqual(resume_ticket.request_id, run.owner.resuming_request.?);
    try expectFrozenGain(frozen, try run.control.musicVoiceObservation(group));
    if (fail_resume) {
        const resume_bindings = run.owner.generation.?.requestBindings(resume_ticket.request_id);
        try t.expectEqual(@as(usize, 4), resume_bindings.len);
        var failed_handles: [4]rt.streaming.Handle = undefined;
        for (resume_bindings, &failed_handles) |binding, *handle| handle.* = binding.handle;
        const failed_reads = files.failed_reads;
        const failure_sfx = try sfxCursor(run, sfx);
        files.fail_read = true;
        try files.workerDrain();
        files.fail_read = false;
        try t.expect(files.failed_reads > failed_reads);
        var actual_failures: usize = 0;
        for (run.owner.owned_streaming.?.jobs) |job| {
            if (job.state.load(.acquire) != .completed or job.outcome != .failed) continue;
            // Resume jobs carry the physical group's generation. Their exact
            // handles, rather than descriptor.group, bind the host request.
            const binding = for (resume_bindings) |candidate| {
                if (std.meta.eql(candidate.handle, job.handle)) break candidate;
            } else continue;
            try t.expectEqual(rt.streaming.stream.Failure.io, job.failure);
            try t.expectEqual(group.generation, job.descriptor.group);
            try t.expectEqual(binding.layer, job.descriptor.layer);
            try t.expectEqual(binding.source_cursor, job.descriptor.target_cursor);
            try t.expectEqual(coordinate.transport_epoch + 1, job.descriptor.transport_epoch);
            try t.expectEqual(coordinate.loop_epoch, job.descriptor.loop_epoch);
            actual_failures += 1;
        }
        try t.expect(actual_failures > 0);
        try t.expectError(error.SourceReadFailed, run.pump());
        try receipts.collect(run);
        try expectRejected(&receipts, resume_index, .source_io);
        try expectRejected(&receipts, transition, .cancelled);
        _ = try receipts.executed(gain);
        _ = try receipts.executed(pause);
        try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
        try t.expectEqual(group, run.owner.active_group.?);
        try t.expectEqual(coordinate, run.owner.paused_coordinate.?);
        try t.expectEqual(old_handles, try stableStreamHandles(run, group));
        try t.expectEqualDeep(authored_source, try run.control.musicGroupSource(group));
        try expectFrozenGain(frozen, try run.control.musicVoiceObservation(group));
        try t.expect(program.eql(current.controller.preparedProgram().?));
        try t.expectEqual(immutable, (try run.control.layerProgramObservation(program)).content_hash);
        try t.expect(current.last_terminal == null);
        try t.expectEqual(failure_sfx, try sfxCursor(run, sfx));
        try t.expect(run.owner.resuming_request == null and run.owner.pending == null and run.owner.fill_continuation == null);
        try t.expect(run.owner.generation.?.director.?.suspended_target_entry == null and run.owner.generation.?.director.?.desired == null);
        try t.expect(run.owner.cleanup_stop_pending and run.owner.action == .stop and run.owner.action_ticket == null);
        try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);

        // Failure disposes this fill's continuation and schedules a separate
        // physical cleanup stop. It neither executes resume nor promises retry.
        try tick(files, &receipts);
        try t.expectEqual(.stop, run.owner.pending.?.operation);
        try t.expect(run.owner.pending.?.request_ticket == null);
        var drained = false;
        for (0..32) |_| {
            try stepActiveFillPauseGain(files, &receipts, decoded, &oracle, 256, null, null, sfx);
            const status = try run.owner.drainStatusV1();
            if (status.layer_controller_lifetimes == 0 and status.prepared_stream_windows == 0 and status.source_continuity_descriptors == 0 and status.pending_plans == 0 and status.in_flight_requests == 0 and status.active_music_groups == 0) {
                drained = true;
                break;
            }
        }
        try t.expect(drained);
        // No controller pointer is dereferenced after the internal stop.
        try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
        try t.expect(run.owner.active_group == null and run.owner.confirmed_fill == null and run.owner.paused_coordinate == null);
        try t.expect(run.owner.pending == null and run.owner.fill_continuation == null and !run.owner.cleanup_stop_pending);
        try t.expectEqual(@as(u32, 0), run.owner.generation.?.requestWindowCount(ticket.request_id));
        try t.expectEqual(@as(u32, 0), run.owner.generation.?.requestWindowCount(resume_ticket.request_id));
        for (old_handles) |handle| try t.expectError(error.StaleStream, run.owner.owned_streaming.?.openOptions(handle));
        for (failed_handles) |handle| try t.expectError(error.StaleStream, run.owner.owned_streaming.?.openOptions(handle));
        try t.expectEqual(@as(usize, 0), (try run.control.layerProgramUsage()).programs);
        try t.expectEqual(@as(usize, 0), run.control.source_continuity_manager.?.retained());
        try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
        // Every quantum remains SFX-only across the invalidated target time.
        // Exact receipt collection also rejects any invented internal terminal.
        while (run.renderer.renderFrame() < old_target + 256) {
            const frames: u32 = @intCast(@min(@as(u64, 256), old_target + 256 - run.renderer.renderFrame()));
            try stepActiveFillPauseGain(files, &receipts, decoded, &oracle, frames, null, null, sfx);
            try t.expect(run.owner.active_group == null and run.owner.pending == null);
            try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
        }
        try expectAllTerminated(&receipts);
        try t.expect((try run.owner.pollReceiptV1()) == null);
        try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
        try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
        try t.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
        try files.finish();
        finished = true;
        return;
    }
    for (0..32) |_| {
        if (oracle.resume_frame != null and run.owner.pending != null and run.owner.pending.?.transition != null) break;
        try stepActiveFillPauseGain(files, &receipts, decoded, &oracle, 32, null, resume_index, sfx);
    }
    const resumed = try receipts.executed(resume_index);
    const resumed_observation = try run.control.musicVoiceObservation(group);
    try t.expect(!resumed_observation.paused);
    try t.expectEqual(group, run.owner.active_group.?);
    try t.expectEqualDeep(authored_source, try run.control.musicGroupSource(group));
    try t.expectEqual(coordinate.transport_epoch, resumed.token.transport_epoch.value());
    try t.expectEqual(coordinate.transport_epoch + 1, resumed_observation.transport_epoch);
    try t.expectEqual(installed.token.transport_epoch.value() + 2, resumed_observation.transport_epoch);
    const source_elapsed = frozen.cursor + run.renderer.renderFrame() - resumed.effective_frame;
    try t.expectEqual(source_elapsed, resumed_observation.cursor);
    try t.expectEqual(frozen.loop_epoch, resumed_observation.loop_epoch);
    try t.expectEqual(frozen.source_incarnation, resumed_observation.source_incarnation);
    const fresh_handles = try stableStreamHandles(run, group);
    for (old_handles, fresh_handles, old_sources) |old, fresh, identity| {
        try t.expect(!std.meta.eql(old, fresh));
        try t.expectError(error.StaleStream, run.owner.owned_streaming.?.openOptions(old));
        const replacement = (try run.owner.owned_streaming.?.renderSource(fresh)).identity;
        try t.expect(rt.music_group.sameAuthoredSource(identity, replacement));
        try t.expectEqual(fresh.generation, replacement.stream_generation);
        try t.expectEqual(coordinate.transport_epoch + 1, replacement.transport_epoch);
        try t.expectEqual(frozen.cursor, replacement.start_cursor);
        try t.expectEqual(frozen.loop_epoch, replacement.start_loop_epoch);
    }
    try t.expect(program.eql(current.controller.preparedProgram().?));
    try t.expectEqual(immutable, (try run.control.layerProgramObservation(program)).content_hash);
    for (frozen.layers[0..4], resumed_observation.layers[0..4]) |held, live| {
        try t.expectEqual(program.generation, live.automation_generation);
        try t.expectEqual(held.automation_revision, live.automation_revision);
        try t.expectEqual(held.automation_elapsed + run.renderer.renderFrame() - resumed.effective_frame, live.automation_elapsed);
        try t.expect(!live.automation_suspended);
    }
    const suffix_pending = run.owner.pending.?;
    const suffix = suffix_pending.transition.?;
    try t.expect(suffix_pending.request_ticket == null);
    try t.expectEqual(resume_ticket.request_id, suffix_pending.intent.?.request_id);
    try t.expectEqual(group, suffix_pending.source_fill.?.group);
    try t.expectEqual(@as(u16, 1), suffix.cursor.phases.count);
    try t.expectEqual(.target_entry, suffix.cursor.phases.items[0].kind);
    try t.expectEqual(f.segments[3].value(), suffix.cursor.phases.items[0].segment);
    const target = suffix.cursor.phases.items[0].execute_frame;
    const target_group = suffix.groups[0].?;
    try t.expect(!target_group.eql(group) and !target_group.eql(old_target_group));
    try t.expectEqual(resumed.effective_frame + long_span - frozen.cursor, target);
    try t.expect(target >= old_target + 512);
    try rejectContinuationGain(files, &receipts);
    try t.expectEqual(suffix, run.owner.pending.?.transition.?);
    try t.expect(program.eql(current.controller.preparedProgram().?));
    try t.expectEqual(immutable, (try run.control.layerProgramObservation(program)).content_hash);
    const endpoint = install + 1000 + resumed.effective_frame - paused.effective_frame;
    const ramp_end = ((endpoint + 31) / 32) * 32 + 64;
    while (run.renderer.renderFrame() < ramp_end) try stepActiveFillPauseGain(files, &receipts, decoded, &oracle, 32, null, null, sfx);
    // The fill controller will be destroyed at target collection. Acquire its
    // terminal before then, while the real source-time owner is still alive.
    const terminal = current.last_terminal orelse return error.MissingAutomationTerminal;
    try t.expect(terminal.program.eql(program));
    for (terminal.tracks[0..4]) |track| {
        try t.expectEqual(endpoint, track.frame);
        try t.expectEqual(@as(u64, 1000), track.elapsed_source_frames);
        try t.expectEqual(@as(f32, 0.1875), @as(f32, @bitCast(track.gain_bits)));
    }
    try t.expectEqual(@as(usize, 1000), oracle.ramp_samples);
    try t.expectEqual(resumed.effective_frame - paused.effective_frame, oracle.paused_samples);
    try t.expect(oracle.terminal_samples >= 64 and oracle.audible_samples > 128);
    while (run.renderer.renderFrame() < old_target + 64) try stepActiveFillPauseGain(files, &receipts, decoded, &oracle, 32, null, null, sfx);
    // Cross the invalidated original target deadline with independent fill PCM;
    // merely checking before it cannot prove that the old suffix stays dead.
    try t.expectEqual(group, run.owner.active_group.?);
    try t.expectEqual(f.segments[1], (try run.owner.snapshotV1()).rendering_segment);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(suffix, run.owner.pending.?.transition.?);
    try t.expectEqual(fresh_handles, try stableStreamHandles(run, group));
    const retained_terminal = current.last_terminal.?;
    try t.expect(terminal.program.eql(retained_terminal.program));
    try t.expectEqual(terminal.track_count, retained_terminal.track_count);
    try t.expectEqual(terminal.release_frontier, retained_terminal.release_frontier);
    try t.expectEqualDeep(terminal.tracks[0..terminal.track_count], retained_terminal.tracks[0..retained_terminal.track_count]);
    try t.expect(current.controller.preparedProgram() == null);
    try t.expectEqual(@as(usize, 0), (try run.control.layerProgramUsage()).programs);
    while (run.renderer.renderFrame() < target) try stepActiveFillPauseGain(files, &receipts, decoded, &oracle, 32, null, null, sfx);
    const target_gain = std.math.pow(f32, 10, f.gains_db[3] / 20);
    const target_sfx = try sfxCursor(run, sfx);
    try checkPcm(files, &receipts, decoded, target, target_gain);
    try t.expectEqual(target_sfx + 64, try sfxCursor(run, sfx));
    try t.expectEqual(target_group, run.owner.active_group.?);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(f.segments[3], (try run.owner.snapshotV1()).rendering_segment);
    const target_controller = (try run.owner.generation.?.layer_owner.?.get(target_group)).?;
    try t.expect(target_controller.controller.preparedProgram() == null and target_controller.last_terminal == null);
    const target_observation = try run.control.musicVoiceObservation(target_group);
    try t.expectEqual(@as(u64, 64), target_observation.cursor);
    try t.expectEqual(@as(u64, 1), target_observation.source_incarnation);
    for (target_observation.layers[0..4]) |layer| try t.expectApproxEqAbs(target_gain, layer.gain, 0.00001);
    for (0..8) |_| try step(files, &receipts, 32);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(usize, 0), (try run.control.layerProgramUsage()).programs);
    try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
    try expectAllTerminated(&receipts);
    try expectRejected(&receipts, transition, .cancelled);
    _ = try receipts.executed(pause);
    _ = try receipts.executed(resume_index);
    try t.expect((try run.owner.pollReceiptV1()) == null);
    // The original bounded ledger is full. A distinct stop ledger still rejects
    // any duplicate old host terminal or invented internal-suffix receipt.
    var stopping: Receipts = .{};
    const stop = try stopping.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, &stopping);
    try expectMusicDrained(files, &stopping);
    _ = try stopping.executed(stop);
    try t.expectEqual(@as(usize, 0), (try run.control.layerProgramUsage()).programs);
    try t.expectEqual(@as(usize, 0), run.control.source_continuity_manager.?.retained());
    try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
    const final_sfx = try sfxCursor(run, sfx);
    const reads = files.reads;
    const pcm = try run.render(64);
    defer a.free(pcm);
    try t.expectEqual(reads, files.reads);
    try t.expectEqual(final_sfx + 64, try sfxCursor(run, sfx));
    try t.expect(f.peak(pcm) > 0.00001);
    for (0..pcm.len / 2) |index| try t.expectEqual(@as(f32, 0), pcm[index * 2 + 1]);
    try files.finish();
    finished = true;
}

test "public active rolling fill pause preserves installed gain through resumed target-only continuation" {
    try publicActiveFillPauseGainWitness(false);
}

test "public active rolling fill failed resume rejects once and drains suspended gain without target revival" {
    try publicActiveFillPauseGainWitness(true);
}

// The unchanged 192000-frame source permits these legal 28800-frame cues.
// Both fills cross three physical 8192-frame rings; this is a bounded live
// composition witness, not a claim about an eight-second recording profile.
fn renderTwoFillOracleTo(files: anytype, receipts: *Receipts, decoded: []const f32, origin: u64, end: u64, envelope: IndependentRamp, rings: ?*FillRingWitness, evidence: *RampEvidence) !void {
    const run = files.run;
    const center_to_stereo = @sqrt(@as(f64, 0.5));
    while (run.renderer.renderFrame() < end) {
        try files.workerDrain();
        try tick(files, receipts);
        const before = run.renderer.renderFrame();
        const frames: u32 = @intCast(@min(@as(u64, 32), end - before));
        const reads = files.reads;
        const pcm = try run.render(frames);
        defer a.free(pcm);
        try t.expectEqual(reads, files.reads);
        for (0..frames) |offset| {
            const frame = before + offset;
            const sample = decoded[@intCast(frame - origin)];
            const expected: f32 = @floatCast(4 * @as(f64, sample) * envelope.gain(frame) * center_to_stereo);
            // SFX is hard-left. The right channel independently observes all
            // four real Opus stems, including every sample inside each ramp.
            try t.expectApproxEqAbs(expected, pcm[offset * 2 + 1], 0.00002);
            if (frame >= envelope.install and frame < envelope.install + envelope.frames) evidence.first_samples += 1;
        }
        try tick(files, receipts);
        if (rings) |tracked| try tracked.observe(files);
    }
}

fn expectTwoFillPhase(run: *f.Run, token: music.PhaseToken, frame: u64) !music.PhaseReceipt {
    var matched: ?music.PhaseReceipt = null;
    while (try run.owner.pollPhaseReceiptV1()) |receipt| {
        if (receipt.token.plan_id != token.plan_id) continue;
        try t.expect(matched == null);
        try t.expectEqual(token, receipt.token);
        try t.expectEqual(.executed, receipt.outcome);
        try t.expectEqual(frame, receipt.effective_frame);
        matched = receipt;
    }
    return matched orelse error.MissingTwoFillPhase;
}

test "two rolling fills own all sixteen bound stems and independent gain programs through real PCM and ring wraps" {
    const long_span: u64 = 28800;
    const bytes = try buildVariant(.{ .two_fills = true, .bind_fill_b = true, .long_fill = true });
    defer a.free(bytes);
    const decoded = try stream.opusOracle(bytes);
    defer a.free(decoded);
    const list = try twoFillBindings();
    const files = try stream.Files.create(bytes, config(&list));
    defer files.finish() catch unreachable;
    const run = files.run;
    var receipts: Receipts = .{};
    const source = try startReady(files, &receipts);
    while (try run.owner.pollPhaseReceiptV1() != null) {}
    const sfx = try f.startSfx(run);
    const transition = try startTransition(files, &receipts);
    const ticket = receipts.entries[transition].ticket;
    const primary_position = run.owner.latest_request_position;
    const pending = run.owner.pending.?;
    const route = pending.transition.?;
    try t.expectEqual(@as(u16, 3), route.cursor.phases.count);
    const phases = [_]@TypeOf(route.cursor.phases.items[0]){ route.cursor.phases.items[0], route.cursor.phases.items[1], route.cursor.phases.items[2] };
    const references = route.referenced_groups;
    const groups = [_]rt.GroupHandle{ run.owner.active_group.?, route.groups[0].?, route.groups[1].?, route.groups[2].? };
    const layer_owner = run.owner.generation.?.layer_owner.?;
    for (groups, 0..) |group, index| {
        const current = (try layer_owner.get(group)).?;
        try t.expectEqual(group, current.group);
        try t.expectEqual(@as(usize, 4), current.controller.bindings.len);
        try t.expect(current.controller.preparedProgram() == null and current.pending_request == null);
        for (groups[0..index]) |previous| {
            try t.expect(!group.eql(previous));
            try t.expect(group.generation != previous.generation);
            try t.expect(current != (try layer_owner.get(previous)).?);
        }
        if (index > 0) {
            try t.expectEqual(source.effective_frame + long_span * index, phases[index - 1].execute_frame);
            try t.expectEqual(f.segments[index].value(), phases[index - 1].segment);
            try t.expectEqual(@as(u64, 0), phases[index - 1].source_cursor);
            try t.expectEqual(f.segments[index - 1].value(), phases[index - 1].stop_segment);
        }
    }
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expectEqual(@as(u32, 16), (try run.owner.drainStatusV1()).prepared_stream_windows);
    var prepared_groups: usize = 0;
    for (run.control.prepared_groups) |group| prepared_groups += @intFromBool(group.occupied);
    try t.expectEqual(@as(usize, 4), prepared_groups);
    var rings_a = try FillRingWitness.initSegment(files, ticket.request_id, groups[1], f.segments[1]);
    var rings_b = try FillRingWitness.initSegment(files, ticket.request_id, groups[2], f.segments[2]);
    for (rings_a.entries) |first| for (rings_b.entries) |second| try t.expect(!std.meta.eql(first.handle, second.handle));
    var programs: [4]rt.layer_spans.ProgramHandle = undefined;
    // A and B intentionally receive the same scalar. Acceptance is still a
    // fresh group-local binding, with B beginning at its own authored -12 dB.
    const values = [_]f32{ 0.5, 0.25, 0.25, 0.75 };
    for (groups, 0..) |group, stage| {
        const origin = source.effective_frame + long_span * stage;
        const authored = std.math.pow(f32, 10, f.gains_db[stage] / 20);
        const tracked: ?*FillRingWitness = switch (stage) {
            1 => &rings_a,
            2 => &rings_b,
            else => null,
        };
        try checkPcm(files, &receipts, decoded, origin, authored);
        if (tracked) |rings| try rings.observe(files);
        try t.expectEqual(group, run.owner.active_group.?);
        const status = try run.owner.snapshotV1();
        try t.expectEqual(f.segments[stage], status.rendering_segment);
        try t.expectEqual(if (stage == 3) f.state_target else f.state_source, status.committed_state);
        if (stage > 0) {
            const entry = try expectTwoFillPhase(run, phases[stage - 1].token, origin);
            if (stage == 3) try t.expectEqual(entry, try receipts.executed(transition));
        }
        if (stage < 3) {
            try t.expect(receipts.entries[transition].terminal == null);
            try t.expectEqual(ticket, run.owner.in_flight.?);
            try t.expectEqual(pending.block, run.owner.pending.?.block);
            try t.expectEqual(pending.plan, run.owner.pending.?.plan);
            try t.expectEqual(pending.token, run.owner.pending.?.token);
            try t.expectEqualSlices(@TypeOf(phases[0]), &phases, route.cursor.phases.items[0..3]);
            try t.expectEqual(references, route.referenced_groups);
        }
        const current = (try layer_owner.get(group)).?;
        const observed = try run.control.musicVoiceObservation(group);
        try t.expectEqual(@as(u16, 4), observed.layer_count);
        for (observed.layers[0..4]) |layer| try t.expectApproxEqAbs(authored, layer.gain, 0.00001);
        try t.expect(current.controller.preparedProgram() == null and current.pending_request == null);
        const install = try run.control.earliestPlanFrame();
        const gain = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = values[stage] } }));
        try tick(files, &receipts);
        if (stage < 3) {
            try t.expectEqual(receipts.entries[gain].ticket, run.owner.layer_in_flight.?);
        } else {
            try t.expect(run.owner.layer_in_flight == null);
            try t.expectEqual(receipts.entries[gain].ticket, run.owner.in_flight.?);
        }
        try t.expectEqual(receipts.entries[gain].ticket, current.pending_request.?.ticket);
        const program = current.pending_request.?.program;
        programs[stage] = program;
        for (programs[0..stage]) |previous| {
            try t.expect(!program.eql(previous));
            try t.expect(program.generation > previous.generation);
        }
        const slot = try run.control.layer_manager.?.get(program);
        const immutable = slot.desc.content_hash;
        try t.expectEqual(group.index, slot.desc.anchor.group.index);
        try t.expectEqual(group.generation, slot.desc.anchor.group.generation);
        try t.expectEqual(current.source_incarnation, slot.desc.anchor.source_incarnation);
        try t.expect(slot.desc.anchor.expected_previous == null);
        try t.expectEqual(@as(usize, 4), slot.desc.tracks.len);
        for (slot.desc.tracks, 0..) |track, ordinal| {
            try t.expectEqual(ordinal, track.ordinal);
            try t.expectEqual(list[stage * 4 + ordinal].layer.value(), track.stable_layer_id);
        }
        if (stage < 3) {
            try t.expectEqual(ticket, run.owner.in_flight.?);
            try t.expectEqualDeep(primary_position, run.owner.latest_request_position);
            try t.expectEqualSlices(@TypeOf(phases[0]), &phases, route.cursor.phases.items[0..3]);
            // Future controllers cannot borrow the accepted scalar or program.
            for (groups[stage + 1 ..]) |future| {
                const future_owner = (try layer_owner.get(future)).?;
                try t.expect(future_owner.pending_request == null and future_owner.controller.preparedProgram() == null);
            }
        }
        const envelope: IndependentRamp = .{ .install = install, .frames = ramp, .from = std.math.pow(f64, 10, @as(f64, f.gains_db[stage]) / 20), .to = values[stage] * 0.25 };
        var evidence: RampEvidence = .{};
        const sfx_before = try sfxCursor(run, sfx);
        const before = run.renderer.renderFrame();
        try renderTwoFillOracleTo(files, &receipts, decoded, origin, install + ramp + 64, envelope, tracked, &evidence);
        try t.expectEqual(sfx_before + @as(f32, @floatFromInt(run.renderer.renderFrame() - before)), try sfxCursor(run, sfx));
        try t.expectEqual(@as(usize, 32), evidence.first_samples);
        try t.expectEqual(install, (try receipts.executed(gain)).effective_frame);
        const terminal = current.last_terminal orelse return error.MissingAutomationTerminal;
        try t.expect(terminal.program.eql(program));
        try t.expectEqual(@as(u16, 4), terminal.track_count);
        for (terminal.tracks[0..4]) |track| {
            try t.expectEqual(.completed, track.reason);
            try t.expectEqual(install + ramp, track.frame);
            try t.expectEqual(ramp, track.elapsed_source_frames);
            try t.expectApproxEqAbs(values[stage] * 0.25, @as(f32, @bitCast(track.gain_bits)), 0.00001);
        }
        // The real immutable descriptor was hashed before Render owned it;
        // the exact program generation is preserved in terminal custody.
        try t.expect(!std.mem.allEqual(u8, &immutable, 0));
        if (stage < 3) {
            try t.expect(receipts.entries[transition].terminal == null);
            try t.expectEqualDeep(primary_position, run.owner.latest_request_position);
            try renderTwoFillOracleTo(files, &receipts, decoded, origin, phases[stage].execute_frame, envelope, tracked, &evidence);
            if (tracked) |rings| try rings.complete();
        }
    }
    try t.expectEqual(source.effective_frame + long_span * 3, (try receipts.executed(transition)).effective_frame);
    try t.expectEqual(@as(usize, 5), run.renderer.activeVoiceCount());
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
    const stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, &receipts);
    try expectMusicDrained(files, &receipts);
    _ = try receipts.executed(stop);
    try receipts.complete();
    try t.expectEqual(@as(usize, 0), (try run.control.layerProgramUsage()).programs);
    try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
    const remaining = try run.render(64);
    defer a.free(remaining);
    try t.expect(f.peak(remaining) > 0.00001);
    _ = try sfxCursor(run, sfx);
}

const RenderAcrossSecondFill = struct {
    run: *f.Run,
    old_group: rt.GroupHandle,
    entered: bool = false,
    old_observation: ?rt.MusicGroupObservation = null,
    failure: ?anyerror = null,
    fn hook(raw: *anyopaque, stage: rt.ControlFrontierStage) void {
        const self: *RenderAcrossSecondFill = @ptrCast(@alignCast(raw));
        if (stage != .after_collect or self.entered) return;
        self.entered = true;
        self.advance() catch |err| {
            self.failure = err;
        };
    }
    fn advance(self: *RenderAcrossSecondFill) !void {
        // Real Render crosses A's stop/B's start after Control collected A,
        // before the public parameter is prepared. No state is fabricated.
        try t.expectEqual(self.old_group, self.run.owner.active_group.?);
        a.free(try self.run.render(64));
        try t.expectEqual(self.old_group, self.run.owner.active_group.?);
        self.old_observation = try self.run.control.musicVoiceObservation(self.old_group);
    }
};

test "two fill Render ahead rejects repeated old A gain after its durable stop before Control adopts B" {
    const bytes = try buildVariant(.{ .two_fills = true, .bind_fill_b = true });
    defer a.free(bytes);
    const decoded = try stream.opusOracle(bytes);
    defer a.free(decoded);
    const list = try twoFillBindings();
    const files = try stream.Files.create(bytes, config(&list));
    defer files.finish() catch unreachable;
    const run = files.run;
    var receipts: Receipts = .{};
    const source = try startReady(files, &receipts);
    const transition = try startTransition(files, &receipts);
    const pending = run.owner.pending.?;
    const old_group = pending.transition.?.groups[0].?;
    const next_group = pending.transition.?.groups[1].?;
    const second_frame = source.effective_frame + span * 2;
    const target_frame = source.effective_frame + span * 3;
    try renderTo(files, &receipts, source.effective_frame + span + 64);
    _ = try gainRequest(files, &receipts, 0.25);
    const current = (try run.owner.generation.?.layer_owner.?.get(old_group)).?;
    try t.expect(current.pending_request == null and current.last_terminal != null);
    try renderTo(files, &receipts, second_frame - 32);
    try files.workerDrain();
    const parameters = run.owner.generation.?.director.?.parameters;
    const values = run.owner.generation.?.director.?.values;
    const accepted_position = run.owner.generation.?.director.?.last_position;
    const primary_position = run.owner.latest_request_position;
    const stale = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.25 } }));
    var probe: RenderAcrossSecondFill = .{ .run = run, .old_group = old_group };
    run.control.test_control_frontier_hook = .{ .context = &probe, .call = RenderAcrossSecondFill.hook };
    defer run.control.test_control_frontier_hook = null;
    const result = run.pump();
    run.control.test_control_frontier_hook = null;
    if (probe.failure) |err| return err;
    try t.expect(probe.entered);
    try t.expectEqual(.playing, probe.old_observation.?.state);
    const stopped = (try run.control.musicGroupTerminal(old_group)).?;
    try t.expectEqual(.stopped, stopped.reason);
    try t.expectEqual(second_frame, stopped.boundary_frame);
    try receipts.collect(run);
    // Without the durable terminal gate this repeated value returns unchanged
    // before lower M2 admission can reject the ended source incarnation.
    try t.expectError(error.InvalidState, result);
    try expectRejected(&receipts, stale, .invalid_state);
    try t.expectEqualDeep(parameters, run.owner.generation.?.director.?.parameters);
    try t.expectEqualDeep(values, run.owner.generation.?.director.?.values);
    try t.expectEqualDeep(accepted_position, run.owner.generation.?.director.?.last_position);
    try t.expectEqualDeep(primary_position, run.owner.latest_request_position);
    try t.expectEqual(receipts.entries[transition].ticket, run.owner.in_flight.?);
    try t.expect(run.owner.layer_in_flight == null);
    try tick(files, &receipts);
    try t.expectEqual(next_group, run.owner.active_group.?);
    try checkPcm(files, &receipts, decoded, second_frame, std.math.pow(f32, 10, f.gains_db[2] / 20));
    _ = try gainRequest(files, &receipts, 0.25);
    try checkPcm(files, &receipts, decoded, second_frame, 0.0625);
    try renderTo(files, &receipts, target_frame + 64);
    try t.expectEqual(target_frame, (try receipts.executed(transition)).effective_frame);
    const stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, &receipts);
    try expectMusicDrained(files, &receipts);
    _ = try receipts.executed(stop);
}

test "late A gain installation rejects after B entry while the original two fill transition remains pending" {
    const bytes = try buildVariant(.{ .two_fills = true, .bind_fill_b = true });
    defer a.free(bytes);
    const decoded = try stream.opusOracle(bytes);
    defer a.free(decoded);
    const list = try twoFillBindings();
    const files = try stream.Files.create(bytes, config(&list));
    defer files.finish() catch unreachable;
    const run = files.run;
    var receipts: Receipts = .{};
    const source = try startReady(files, &receipts);
    const source_group = run.owner.active_group.?;
    const transition = try startTransition(files, &receipts);
    const ticket = receipts.entries[transition].ticket;
    const primary_position = run.owner.latest_request_position;
    const pending = run.owner.pending.?;
    const route = pending.transition.?;
    const phases = [_]@TypeOf(route.cursor.phases.items[0]){ route.cursor.phases.items[0], route.cursor.phases.items[1], route.cursor.phases.items[2] };
    const old_group = route.groups[0].?;
    const next_group = route.groups[1].?;
    const target_group = route.groups[2].?;
    const retained_groups = [_]rt.GroupHandle{ source_group, old_group, next_group, target_group };
    const second_frame = source.effective_frame + span * 2;
    const target_frame = source.effective_frame + span * 3;
    try renderTo(files, &receipts, second_frame - 64);
    try t.expectEqual(old_group, run.owner.active_group.?);
    try t.expectEqual(f.segments[1], (try run.owner.snapshotV1()).rendering_segment);
    const current = (try run.owner.generation.?.layer_owner.?.get(old_group)).?;
    const expected = try run.control.earliestPlanFrame();
    try t.expectEqual(second_frame + 64, expected);
    const gain = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = parameter, .value = 0.5 } }));
    try tick(files, &receipts);
    try t.expectEqual(receipts.entries[gain].ticket, current.pending_request.?.ticket);
    const old_program = current.pending_request.?.program;
    const descriptor = (try run.control.layer_manager.?.get(old_program)).desc;
    try t.expectEqual(old_group.index, descriptor.anchor.group.index);
    try t.expectEqual(old_group.generation, descriptor.anchor.group.generation);
    try t.expectEqual(current.source_incarnation, descriptor.anchor.source_incarnation);
    try t.expect(descriptor.anchor.expected_previous == null);
    try renderTo(files, &receipts, second_frame + 32);
    try t.expectEqual(next_group, run.owner.active_group.?);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(ticket, run.owner.in_flight.?);
    try t.expectEqual(receipts.entries[gain].ticket, run.owner.layer_in_flight.?);
    try t.expect(receipts.entries[gain].terminal == null and receipts.entries[transition].terminal == null);
    try t.expectEqualDeep(primary_position, run.owner.latest_request_position);
    try t.expectEqual(pending.block, run.owner.pending.?.block);
    try t.expectEqual(pending.plan, run.owner.pending.?.plan);
    try t.expectEqualSlices(@TypeOf(phases[0]), &phases, route.cursor.phases.items[0..3]);
    // The immutable three-phase block retains all four exact group/controller
    // shells, including the already stopped source, until primary release.
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    for (retained_groups, route.referenced_groups) |retained, referenced| {
        try t.expectEqual(retained, referenced.?);
        try t.expectEqual(retained, (try run.owner.generation.?.layer_owner.?.get(retained)).?.group);
        const slot = &run.control.prepared_groups[retained.index];
        try t.expect(slot.occupied and slot.references > 0);
        try t.expectEqual(retained.generation, slot.generation);
        try t.expectEqual(retained, run.owner.group_generation_credits[retained.index].?.group);
    }
    const next_owner = (try run.owner.generation.?.layer_owner.?.get(next_group)).?;
    try t.expect(next_owner.pending_request == null and next_owner.controller.preparedProgram() == null);
    // A's accepted installation remains in custody until its genuine later
    // Render gate rejects the old group. B and the final target stay separate.
    try renderTo(files, &receipts, expected + 64);
    try expectRejected(&receipts, gain, .stale_bank);
    try t.expect(run.owner.layer_in_flight == null);
    try t.expectEqual(ticket, run.owner.in_flight.?);
    try t.expect(receipts.entries[transition].terminal == null);
    try t.expectEqualDeep(primary_position, run.owner.latest_request_position);
    try t.expectEqual(@as(u32, 4), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    for (retained_groups, route.referenced_groups) |retained, referenced| {
        try t.expectEqual(retained, referenced.?);
        try t.expectEqual(retained, (try run.owner.generation.?.layer_owner.?.get(retained)).?.group);
    }
    // Only the subordinate program has ended: its real rejected installation
    // is collected, while the primary block still owns all four group shells.
    try t.expect(current.pending_request == null and current.controller.preparedProgram() == null);
    const old_terminal = current.last_terminal orelse return error.MissingAutomationTerminal;
    try t.expect(old_terminal.program.eql(old_program));
    for (old_terminal.tracks[0..old_terminal.track_count]) |track| try t.expectEqual(.install_rejected, track.reason);
    try t.expectEqual(@as(usize, 0), (try run.control.layerProgramUsage()).programs);
    try t.expectError(error.StaleLayerProgram, run.control.layerProgramObservation(old_program));
    try checkPcm(files, &receipts, decoded, second_frame, std.math.pow(f32, 10, f.gains_db[2] / 20));
    const b_gain = try gainRequest(files, &receipts, 0.5);
    try t.expect(receipts.entries[b_gain].ticket.request_id != receipts.entries[gain].ticket.request_id);
    try checkPcm(files, &receipts, decoded, second_frame, 0.125);
    try t.expectEqual(ticket, run.owner.in_flight.?);
    try t.expectEqualDeep(primary_position, run.owner.latest_request_position);
    try renderTo(files, &receipts, target_frame);
    try checkPcm(files, &receipts, decoded, target_frame, std.math.pow(f32, 10, f.gains_db[3] / 20));
    try t.expectEqual(target_group, run.owner.active_group.?);
    try t.expectEqual(target_frame, (try receipts.executed(transition)).effective_frame);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    for (retained_groups[0..3]) |retired| {
        try t.expect((try run.owner.generation.?.layer_owner.?.get(retired)) == null);
        const slot = &run.control.prepared_groups[retired.index];
        try t.expect(!slot.occupied or slot.generation != retired.generation);
    }
    const stop = try receipts.add(try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    try tick(files, &receipts);
    try expectMusicDrained(files, &receipts);
    _ = try receipts.executed(stop);
    try t.expectEqual(@as(usize, 0), (try run.control.layerProgramUsage()).programs);
    try t.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
    try t.expectEqual(@as(u64, 0), (try run.owner.snapshotV1()).stream_fault_count);
}
