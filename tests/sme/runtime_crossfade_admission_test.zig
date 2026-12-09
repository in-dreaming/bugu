//! Constructor ownership and real bank admission only. No start/state request
//! is submitted, so successful loads do not claim crossfade execution or PCM.
const std = @import("std");
const f = @import("runtime_stream_crossfade_fixture.zig");
const music = f.music;
const rt = f.rt;
const t = std.testing;
const a = t.allocator;
const Config = music.MusicRuntimeConfigV1;
const CrossfadeConfig = @FieldType(Config, "crossfade");
const Binding = std.meta.Child(@FieldType(CrossfadeConfig, "bindings"));
const binding: Binding = .{ .transition_id = f.transition_id, .curve = .linear };
const bindings = [_]Binding{binding};

fn config(list: []const Binding) Config {
    var value = f.default_config;
    value.streaming_reservation = .release_profile;
    value.crossfade = .{ .bindings = list };
    return value;
}

fn expectUnstarted(files: *f.Files) !void {
    const run = files.run;
    const status = try run.owner.drainStatusV1();
    try t.expectEqual(@as(u64, 0), run.renderer.renderFrame());
    try t.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
    try t.expectEqual(@as(u32, 0), status.active_music_groups + status.retired_music_groups + status.pending_plans);
    try t.expectEqual(@as(u32, 0), status.prepared_stream_windows);
    try t.expectEqual(@as(u32, 0), status.in_flight_requests + status.queued_requests + status.live_instances);
    try t.expectEqual(@as(u64, 0), status.sample_leases);
    try t.expectEqual(@as(u32, 0), status.layer_controller_lifetimes);
    try t.expect(!status.worker_active);
    try t.expect(run.owner.pending == null and run.owner.active_group == null);
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
}

fn expectLoadRejected(options: f.Options, value: Config, expected: music.MusicRuntimeFailureV1) !void {
    var measured = t.FailingAllocator.init(a, .{});
    const files = try f.Files.createWithOwnerAllocator(options, value, measured.allocator());
    var live = true;
    defer if (live) files.finish() catch @panic("crossfade rejected-load cleanup failed");
    const owner = files.run.owner;
    const ticket = try owner.loadBankWithSources(files.bytes, files.provider());
    try t.expect(try files.workerOne());
    const result = try owner.pollLoad(ticket);
    try t.expect(result == .failed);
    try t.expectEqual(expected, result.failed);
    // Schema/config/content admission is before the first provider open. An
    // invalid binding cannot be disguised as a provider read failure here.
    try t.expectEqual(@as(usize, 0), files.open_attempts);
    try t.expectEqual(@as(usize, 0), files.opens);
    try t.expectEqual(@as(usize, 0), files.reads);
    try t.expectEqual(@as(usize, 0), files.closes);
    try t.expect(owner.generation == null and files.run.bank == null);
    try t.expectEqual(.uninitialized, (try owner.snapshotV1()).state);
    try owner.acknowledgeLoad(ticket);
    try expectUnstarted(files);
    try files.finish();
    live = false;
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);
}

fn expectCreateRejected(value: Config, expected: anyerror) !void {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    defer control.destroy() catch unreachable;
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = rt.RuntimeRenderer.init(control, 48000);
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(expected, music.MusicRuntime.createV1(failing.allocator(), control, renderer, value));
    try t.expect(!failing.has_induced_failure);
    try t.expectEqual(@as(usize, 0), failing.allocated_bytes);
    try t.expectEqual(@as(usize, 0), failing.freed_bytes);
    try t.expect(control.music_runtime == null and control.streaming_service == null and renderer.music_trace == null);
    try t.expectEqual(@as(u64, 0), control.scheduled.context_id);
}

test "public crossfade owner copies caller bindings before real four-stem bank admission" {
    var measured = t.FailingAllocator.init(a, .{});
    const input = try a.dupe(Binding, &bindings);
    var input_live = true;
    defer if (input_live) a.free(input);
    const files = try f.Files.createWithOwnerAllocator(.{}, config(input), measured.allocator());
    var live = true;
    defer if (live) files.finish() catch @panic("copied crossfade admission cleanup failed");
    const owner = files.run.owner;
    try t.expect(owner.config_v1.crossfade.bindings.ptr != input.ptr);
    try t.expectEqual(@sizeOf(Binding), owner.crossfade_config.?.ownedBytes());
    // Poison and free the host array before this owner's first load or Worker
    // call. Successful admission therefore depends on the owned constructor copy.
    input[0] = .{};
    a.free(input);
    input_live = false;
    try t.expectEqualDeep(binding, owner.config_v1.crossfade.bindings[0]);
    try files.load();
    try t.expectEqual(.ready, (try owner.snapshotV1()).state);
    try t.expectEqual(@as(usize, 4), files.opens);
    try t.expect(files.reads > 0);
    for (owner.generation.?.loaded.tables.segments[0..2]) |segment| {
        try t.expectEqual(@as(u32, 4), segment.layers.count);
        try t.expectEqual(f.bank.schema.Storage.streaming, segment.storage);
    }
    try expectUnstarted(files);
    try files.finish();
    live = false;
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);
}

test "public crossfade admits a real tail ending exactly at the source loop boundary" {
    var measured = t.FailingAllocator.init(a, .{});
    const files = try f.Files.createWithOwnerAllocator(f.exact_loop_end, config(&bindings), measured.allocator());
    var live = true;
    defer if (live) files.finish() catch @panic("crossfade exact-boundary cleanup failed");
    try files.load();
    const tables = files.run.owner.generation.?.loaded.tables;
    const path = tables.transition_paths[tables.transitions[0].paths.first];
    const exit = tables.cues[path.source_exit];
    try t.expectEqual(@as(u32, 960), exit.tail_frames);
    try t.expectEqual(tables.segments[exit.segment].loop_end, exit.frame + exit.tail_frames);
    try t.expectEqual(.ready, (try files.run.owner.snapshotV1()).state);
    try expectUnstarted(files);
    try files.finish();
    live = false;
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);
}

test "public default crossfade configuration rejects authored overlap before any provider opens" {
    try t.expectEqual(@as(usize, 0), f.default_config.crossfade.bindings.len);
    try expectLoadRejected(.{}, f.default_config, .unsupported_capability);
}

test "public crossfade unknown transition and no-fade binding preserve exact load rejection" {
    const unknown = [_]Binding{.{ .transition_id = try f.bank.schema.music.hashName("missing-crossfade-transition"), .curve = .linear }};
    // Existing public failureV1 maps InvalidBinding to source_io. Keep that
    // exact public contract, while proving that no source I/O actually occurred.
    try expectLoadRejected(.{}, config(&unknown), .source_io);
    try expectLoadRejected(.{ .fade_ticks = 0, .tail_frames = 0, .overlap_frames = 0 }, config(&bindings), .source_io);
}

test "public crossfade duplicate zero and unspecified or unknown curve bindings reject before owner allocation" {
    const duplicate = [_]Binding{ binding, binding };
    try expectCreateRejected(config(&duplicate), error.InvalidBinding);
    const zero = [_]Binding{.{ .curve = .linear }};
    try expectCreateRejected(config(&zero), error.InvalidBinding);
    const unspecified = [_]Binding{.{ .transition_id = f.transition_id }};
    try expectCreateRejected(config(&unspecified), error.UnsupportedCapability);
    const unknown = [_]Binding{.{ .transition_id = f.transition_id, .curve = @enumFromInt(255) }};
    try expectCreateRejected(config(&unknown), error.UnsupportedCapability);
}

test "public crossfade accepts only accepted-input frame-domain layer binding configuration" {
    var gains = [_]music.MusicLayerGainBindingV1{.{
        .layer = @enumFromInt(f.source_layer_ids[0]),
        .parameter = @enumFromInt(1),
        .ramps = .{ .attack = .{ .frames = 128 }, .release = .{ .frames = 256 } },
    }};
    var value = config(&bindings);
    value.layer_gain = .{ .bindings = &gains };
    // Constructor admission does not claim these IDs bind a loaded bank.
    const files = try f.Files.create(.{}, value);
    try files.finish();
    value.layer_gain.parameter_sampling = .observed_control_v1;
    try expectCreateRejected(value, error.UnsupportedCapability);
    value.layer_gain.parameter_sampling = .accepted_only;
    gains[0].ramps.attack = .{ .quarter_beats = .{ .numerator = 1, .denominator = 1 } };
    try expectCreateRejected(value, error.UnsupportedCapability);
    gains[0].ramps.attack = .{ .frames = 128 };
    gains[0].ramps.release = .{ .quarter_beats = .{ .numerator = 1, .denominator = 1 } };
    try expectCreateRejected(value, error.UnsupportedCapability);
}

test "public crossfade policy split driver unreserved service and snapshot compositions reject at construction" {
    var value = config(&bindings);
    inline for (.{ music.MusicPolicySupportV1.duck_v1, music.MusicPolicySupportV1.resident_stinger_v1 }) |policy| {
        value = config(&bindings);
        value.policy_support = policy;
        try expectCreateRejected(value, error.UnsupportedCapability);
    }
    value = config(&bindings);
    value.control_driver = .resident_split;
    // The preexisting release-profile rule is checked before composition.
    try expectCreateRejected(value, error.InvalidMode);
    value = config(&bindings);
    value.streaming_reservation = .initial_bank_only;
    try expectCreateRejected(value, error.UnsupportedCapability);
    value = config(&bindings);
    value.snapshot_profile = .stream_direct_v1;
    try expectCreateRejected(value, error.UnsupportedCapability);
}

test "public explicit crossfade admits the formerly rejected bounded one-loop authored tail" {
    var options = f.crosses_loop_end;
    options.direct_only = true;
    const files = try f.Files.create(options, config(&bindings));
    defer files.finish() catch unreachable;
    try files.load();
    try expectUnstarted(files);
    const tables = files.run.owner.generation.?.loaded.tables;
    const path = tables.transition_paths[tables.transitions[0].paths.first];
    const exit = tables.cues[path.source_exit];
    const segment = tables.segments[exit.segment];
    try t.expect(exit.frame + exit.tail_frames > segment.loop_end);
    try t.expect(exit.tail_frames <= segment.loop_end - segment.loop_start);
}

test "authored one-loop crossfade still rejects a tail longer than its loop" {
    var options = f.crosses_loop_end;
    options.direct_only = true;
    options.fade_ticks = 481;
    options.tail_frames = 2405;
    options.overlap_frames = 2405;
    try t.expectError(error.InvalidMusicGraph, f.build(options));
}

test "authored one-loop crossfade does not admit a nonzero layer source offset" {
    var options = f.crosses_loop_end;
    options.direct_only = true;
    const authored = try f.sourceText(options);
    defer a.free(authored);
    const shifted = try std.mem.replaceOwned(u8, a, authored, "id=\"public-calm-0\"\nsegment=", "id=\"public-calm-0\"\nsource_start=1\nsegment=");
    defer a.free(shifted);
    try t.expectError(error.InvalidReference, f.source.buildSource(a, shifted));
}

test "public crossfade binding copy allocation failure leaves the owner and fixed service unattached" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    defer control.destroy() catch unreachable;
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = rt.RuntimeRenderer.init(control, 48000);
    // Heap MusicRuntime, borrowed-return anchor, then nonempty crossfade copy.
    // Empty layer bindings allocate no storage; fixed Service follows this copy.
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 2 });
    try t.expectError(error.OutOfMemory, music.MusicRuntime.createV1(failing.allocator(), control, renderer, config(&bindings)));
    try t.expect(failing.has_induced_failure);
    try t.expectEqual(@as(usize, 2), failing.alloc_index);
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try t.expect(control.music_runtime == null and control.streaming_service == null and renderer.music_trace == null);
    try t.expectEqual(@as(u64, 0), control.scheduled.context_id);
}

test "public explicit equal-power admission retains copied binding and empty runtime resources" {
    var measured = t.FailingAllocator.init(a, .{});
    var input = [_]Binding{.{ .transition_id = f.transition_id, .curve = .equal_power }};
    const files = try f.Files.createWithOwnerAllocator(.{}, config(&input), measured.allocator());
    var live = true;
    defer if (live) files.finish() catch @panic("equal-power admission cleanup failed");
    input[0].curve = .linear;
    try t.expectEqual(.equal_power, files.run.owner.config_v1.crossfade.bindings[0].curve);
    try files.load();
    try t.expectEqual(.ready, (try files.run.owner.snapshotV1()).state);
    try t.expectEqual(@as(usize, 4), files.opens);
    try expectUnstarted(files);
    try files.finish();
    live = false;
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);
}

// An independently authored valid gain binding must reach capability admission;
// unknown IDs would reject earlier and would not qualify the new combination.
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const GainSources = struct {
    reads: usize = 0,
    fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
        std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
    }
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, source: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *GainSources = @ptrCast(@alignCast(raw));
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
fn gainBank(options: f.Options) ![]u8 {
    const base = try f.sourceText(options);
    defer a.free(base);
    const capabilities = try std.mem.replaceOwned(u8, a, base, "\"bus\",\"streaming\"", "\"bus\",\"streaming\",\"curves\",\"logic\"");
    defer a.free(capabilities);
    const layer = try std.mem.replaceOwned(u8, a, capabilities, "id=\"public-calm-0\"\nsegment=", "id=\"public-calm-0\"\ngain_curve=\"loop-gain\"\nsegment=");
    defer a.free(layer);
    const authored = try std.mem.concat(a, u8, &.{
        layer,
        "\n[[parameters]]\nid=\"gain-driver\"\nminimum=0\nmaximum=1\ninitial=1\nattack_frames=0\nrelease_frames=0\n",
        "\n[[curves]]\nid=\"loop-gain\"\npoints={first=0,count=2}\n[[curve_points]]\nid=\"loop-gain-zero\"\nposition=0\nvalue=0\n[[curve_points]]\nid=\"loop-gain-one\"\nposition=1\nvalue=1\n",
        @import("sme-runtime-layer-gain-fixture").logic_source,
    });
    defer a.free(authored);
    var sources: GainSources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = GainSources.read } };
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
    try t.expectEqual(@as(usize, 5), sources.reads);
    a.free(result.report.storage_decisions);
    return result.bytes;
}
test "public one-loop crossfade rejects valid owned gain composition before provider open" {
    const options: f.Options = .{ .direct_only = true, .source_exit_tick = 896 };
    const bytes = try gainBank(options);
    defer a.free(bytes);
    const gains = [_]music.MusicLayerGainBindingV1{.{
        .layer = @enumFromInt(f.source_layer_ids[0]),
        .parameter = try music.MusicParameterId.fromName("gain-driver"),
        .ramps = .{ .attack = .{ .frames = 128 }, .release = .{ .frames = 128 } },
    }};
    for ([_]f.Curve{ .linear, .equal_power }) |curve| {
        const selected = [_]Binding{.{ .transition_id = f.transition_id, .curve = curve }};
        var value = config(&selected);
        value.layer_gain = .{ .bindings = &gains, .parameter_sampling = .accepted_only };
        const files = try f.Files.createFromBytesWithOwnerAllocator(options, bytes, value, a);
        defer files.finish() catch unreachable;
        const owner = files.run.owner;
        const ticket = try owner.loadBankWithSources(files.bytes, files.provider());
        try t.expect(try files.workerOne());
        const result = try owner.pollLoad(ticket);
        try t.expect(result == .failed);
        try t.expectEqual(.unsupported_capability, result.failed);
        try t.expectEqual(@as(usize, 0), files.open_attempts);
        try t.expectEqual(@as(usize, 0), files.reads);
        try t.expect(owner.generation == null);
        try owner.acknowledgeLoad(ticket);
        try expectUnstarted(files);
    }
}
