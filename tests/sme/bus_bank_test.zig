//! Narrow TASK013 new graph-table producer/consumer tests. These are not a
//! whole-bank robustness sweep and do not accept TASK003 or TASK006.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const compiler = @import("sme-compiler");
const producer = @import("sme-bus-graph-compiler");
const fixture = @import("sme-bus-bank-fixture");
const bg = @import("sme-bus-graph");
const sc = @import("sme-sidechain");
const ch = @import("sme-channels");
const a = std.testing.allocator;
fn near(expected: f32, actual: f32) !void {
    try std.testing.expectApproxEqAbs(expected, actual, 0.00004);
}
fn loadSource(source: []const u8, layout: ch.ChannelLayout) !bank.MusicBank {
    const bytes = try fixture.buildLayoutSource(a, source, layout);
    defer a.free(bytes);
    return bank.MusicBank.load(a, bytes);
}
fn make(layout: ch.ChannelLayout, mode: fixture.Mode) !bank.MusicBank {
    const source = try fixture.graphSource(a, layout, mode);
    defer a.free(source);
    return loadSource(source, layout);
}
fn sample(loaded: *const bank.MusicBank, sound_index: usize, frame_index: usize, channel: usize) f32 {
    const sound = loaded.tables.sounds[sound_index];
    if (frame_index >= sound.frames) return 0;
    const offset = @as(usize, @intCast(sound.blob_offset)) + (frame_index * sound.channels + channel) * 4;
    return @bitCast(std.mem.readInt(u32, loaded.tables.blob[offset..][0..4], .little));
}
fn frame(graph: *bg.Graph, program: []const f32, dialogue: []const f32, output: []f32) !void {
    try graph.beginFrame();
    try graph.addInputFrame(0, program, 1);
    try graph.addInputFrame(3, dialogue, 1);
    try graph.processFrame(output);
}
fn write(loaded: *bank.MusicBank, name: []const u8, value: f32) !void {
    const entry = loaded.bus_graph.?.target(try s.music.hashName(name)) orelse return error.MissingTarget;
    try loaded.bus_graph.?.graph.applyTarget(entry.target, value, 0);
}

test "authored source Registry bank load owns graph and real 1 2 6 8 channel media aligned dry send returns" {
    for (ch.canonical_layouts) |layout| {
        var loaded = try make(layout, .impulse);
        defer loaded.deinit();
        const owned = &loaded.bus_graph.?;
        try std.testing.expectEqual(@as(u32, 10), owned.report.graph.latency_frames);
        try std.testing.expectEqual(@as(usize, 15), owned.report.authored_targets.len);
        try std.testing.expectEqual(owned.graph.registry().len, owned.report.registry.len);
        try std.testing.expectEqual(@as(u32, 3), owned.adapter.sfx_bus.?);
        try std.testing.expectEqual(@as(u32, 7), owned.report.edges[0].compensation_frames);
        try std.testing.expectEqual(@as(u32, 3), owned.report.nodes[0].output_latency_frames);
        try std.testing.expectEqual(@as(u32, 10), owned.report.nodes[1].output_latency_frames);
        const sound = loaded.tables.sounds[0];
        try std.testing.expectEqual(layout.kind, sound.layout);
        try std.testing.expectEqual(layout.count, sound.channels);
        var input: [8]f32 = @splat(0);
        const silence: [8]f32 = @splat(0);
        var output: [8]f32 = undefined;
        var window_power: f64 = 0;
        var window_peak: f32 = 0;
        for (0..110) |n| {
            for (0..layout.count) |c| {
                input[c] = sample(&loaded, 0, n, c);
                try near(@as(f32, @floatFromInt(fixture.pcm16(fixture.pulses[0], n, c))) / 32768, input[c]);
            }
            try frame(owned.graph, input[0..layout.count], silence[0..layout.count], output[0..layout.count]);
            for (0..layout.count) |c| {
                const expected: f32 = if (n < 10) 0 else sample(&loaded, 0, n - 10, c) * 1.5;
                try near(expected, output[c]);
                window_power += @as(f64, expected) * expected / @as(f64, @floatFromInt(layout.count));
                window_peak = @max(window_peak, @abs(expected));
            }
            if ((n + 1) % 8 == 0) {
                const completed = (try owned.graph.busMeter(1, false)).meter;
                try near(window_peak, completed.peak);
                try near(@floatCast(@sqrt(window_power / 8)), completed.rms);
                try std.testing.expectEqual(@as(u64, @intCast(n + 1)), completed.end_frame);
                window_power = 0;
                window_peak = 0;
            }
        }
        const meter = try owned.graph.busMeter(1, false);
        try std.testing.expectEqual(@as(u32, 8), meter.meter.window_frames);
        try std.testing.expect(!meter.meter.partial);
        try std.testing.expectEqual(@as(u64, 104), meter.meter.end_frame);
    }
}

test "every SidechainPreset field round trips explicitly and genuine dialogue drives compressor without audio leakage" {
    var loaded = try make(ch.surround_7_1, .compressor);
    defer loaded.deinit();
    const owned = &loaded.bus_graph.?;
    const expected = bank.bus_graph_adapter.preset(loaded.tables.graph_presets[0]);
    var snapshot = try owned.graph.compressorSnapshot(2);
    try std.testing.expectEqualDeep(expected, snapshot.preset);
    try std.testing.expectEqual(@as(usize, 1), owned.report.compressors.len);
    try std.testing.expectEqual(@as(u32, 2), owned.report.compressors[0].effect_id);
    try std.testing.expectEqualDeep(snapshot, owned.report.compressors[0].snapshot);
    try std.testing.expectEqualDeep(owned.profile, owned.report.profile);
    try std.testing.expectEqual(@as(u32, 130), snapshot.preset_id);
    try std.testing.expectEqual(@as(u32, 3), snapshot.lookahead_frames);
    var input: [8]f32 = @splat(0);
    var dialogue: [8]f32 = @splat(0);
    var output: [8]f32 = undefined;
    for (0..24) |n| {
        for (0..8) |c| {
            input[c] = sample(&loaded, 0, n, c);
            dialogue[c] = sample(&loaded, 4, n, c);
        }
        try frame(owned.graph, &input, &dialogue, &output);
        snapshot = try owned.graph.compressorSnapshot(2);
        const level = @abs(dialogue[0]);
        const reduction = sc.requestedReduction(sc.levelDb(level), expected);
        try near(reduction, snapshot.signal_reduction_db);
        if (n == 0) try std.testing.expect(snapshot.signal_reduction_db > 8);
        // Lookahead delays program three frames before compression; after that,
        // graph rejoin alignment adds seven frames. Independent scalar oracle.
        for (0..8) |c| {
            const program = if (n < 10) 0 else sample(&loaded, 0, n - 10, c);
            const detector = if (n < 7) 0 else @abs(sample(&loaded, 4, n - 7, 0));
            const gain = sc.dbToLinear(-sc.requestedReduction(sc.levelDb(detector), expected));
            try near(program * gain * 1.5, output[c]);
        }
    }
    // Detector has no audio edge to output, even at large program-silent values.
    @memset(&input, 0);
    @memset(&dialogue, 0.75);
    for (0..24) |_| try frame(owned.graph, &input, &dialogue, &output);
    for (output) |x| try near(0, x);
}

test "loaded authored selectable routes and bus channel send gain effect target registry alter PCM" {
    var loaded = try make(ch.stereo, .impulse);
    defer loaded.deinit();
    const graph = loaded.bus_graph.?.graph;
    var out: [2]f32 = undefined;
    const silent = [_]f32{ 0, 0 };
    for (0..30) |_| try frame(graph, &.{ 0.1, 0.2 }, &silent, &out);
    try near(0.15, out[0]);
    try write(&loaded, "prepared_route", 1);
    for (0..30) |_| try frame(graph, &.{ 0.1, 0.2 }, &silent, &out);
    try near(0.125, out[0]);
    try write(&loaded, "bus_gain", 0.5);
    try write(&loaded, "channel_gain", 0.5);
    try write(&loaded, "effect_gain", 0.5);
    for (0..30) |_| try frame(graph, &.{ 0.1, 0.2 }, &silent, &out);
    try near(0.015625, out[0]);
    try near(0.0625, out[1]);
    try graph.applyTarget(.{ .prepared_route = .{ .group = 7, .edge = 1 } }, 1, 0);
    try write(&loaded, "send_gain", 1);
    for (0..30) |_| try frame(graph, &.{ 0.1, 0.2 }, &silent, &out);
    try near(0.025, out[0]);
    try write(&loaded, "bus_mute", 1);
    for (0..30) |_| try frame(graph, &.{ 0.1, 0.2 }, &silent, &out);
    try near(0, out[0]);
}

test "normal Registry requires the full graph producer and new authored invalid graphs fail" {
    const source = try fixture.graphSource(a, ch.mono, .compressor);
    defer a.free(source);
    try std.testing.expectError(error.MissingRequiredPass, fixture.rejectMissingGraphPass(a, source));
    const variants = .{
        .{ "source=\"early-mono\"\ndestination=\"wet\"", "source=\"output\"\ndestination=\"early-mono\"", error.InvalidMusicGraph },
        .{ "max_latency_frames=64", "max_latency_frames=2", error.ResourceLimitExceeded },
        .{ "max_state_bytes=1048576", "max_state_bytes=1", error.ResourceLimitExceeded },
        .{ "ratio=4", "ratio=0", error.InvalidMusicGraph },
        .{ "weights=[1,0,0,0,0,0,0,0]", "weights=[0,0,0,0,0,0,0,0]", error.InvalidRecord },
        .{ "weights=[1,0,0,0,0,0,0,0]", "weights=[1,1,0,0,0,0,0,0]", error.InvalidRecord },
        .{ "kind=\"lowpass_hz\"\neffect=\"lowpass\"", "kind=\"lowpass_hz\"\neffect=\"gain\"", error.InvalidMusicGraph },
        .{ "destination=\"wet\"", "destination=\"missing-bus\"", error.InvalidReference },
        .{ "effects={first=3,count=1}", "effects={first=0,count=1}", error.InvalidRecord },
        .{ "lookahead_frames=3", "lookahead_frames=2049", error.InvalidMusicGraph },
    };
    inline for (variants) |variant| {
        const edited = try std.mem.replaceOwned(u8, a, source, variant[0], variant[1]);
        defer a.free(edited);
        try std.testing.expectError(variant[2], fixture.buildSource(a, edited));
    }
}

test "old simple bus authored assets still pass real producer and normal loader without reinterpretation" {
    const bytes = try fixture.buildSource(a, fixture.source);
    defer a.free(bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    try fixture.verify(&loaded);
    try std.testing.expect(loaded.bus_graph == null);
}

test "every authored compressor numeric target produces an observable PCM change through loaded Graph DSP" {
    const source = try fixture.graphSource(a, ch.mono, .compressor);
    defer a.free(source);
    const bytes = try fixture.buildSource(a, source);
    defer a.free(bytes);
    const Case = struct { name: []const u8, value: f32 };
    const cases = [_]Case{
        .{ .name = "compressor_threshold_dbfs", .value = -36 },
        .{ .name = "compressor_ratio", .value = 8 },
        .{ .name = "compressor_knee_db", .value = 12 },
        .{ .name = "compressor_attack_frames", .value = 32 },
        .{ .name = "compressor_hold_frames", .value = 32 },
        .{ .name = "compressor_release_frames", .value = 32 },
        .{ .name = "compressor_makeup_db", .value = 6 },
    };
    for (cases) |case| {
        var baseline = try bank.MusicBank.load(a, bytes);
        defer baseline.deinit();
        var changed = try bank.MusicBank.load(a, bytes);
        defer changed.deinit();
        try write(&changed, case.name, case.value);
        var difference: f64 = 0;
        for (0..192) |n| {
            const program = [_]f32{sample(&baseline, 0, n % 8, 0)};
            const dialogue = [_]f32{sample(&baseline, 4, n, 0) * 0.3};
            var left: [1]f32 = undefined;
            var right: [1]f32 = undefined;
            try frame(baseline.bus_graph.?.graph, &program, &dialogue, &left);
            try frame(changed.bus_graph.?.graph, &program, &dialogue, &right);
            difference += @abs(@as(f64, left[0]) - right[0]);
        }
        try std.testing.expect(difference > 0.0001);
        const entry = changed.bus_graph.?.target(try s.music.hashName(case.name)).?;
        try std.testing.expect(entry.info.latency_preserving);
        try std.testing.expectEqual(@as(u32, 10), changed.bus_graph.?.graph.snapshot().latency_frames);
    }
}

test "loaded cutoff and bypass targets change actual filtered PCM" {
    var loaded = try make(ch.mono, .impulse);
    defer loaded.deinit();
    try write(&loaded, "effect_bypass", 0);
    try write(&loaded, "lowpass_hz", 20);
    var output: [1]f32 = undefined;
    var filtered_energy: f64 = 0;
    for (0..128) |n| {
        const program = [_]f32{sample(&loaded, 0, n % 8, 0)};
        try frame(loaded.bus_graph.?.graph, &program, &.{0}, &output);
        filtered_energy += @abs(output[0]);
    }
    try write(&loaded, "effect_bypass", 1);
    var bypass_energy: f64 = 0;
    for (0..128) |n| {
        const program = [_]f32{sample(&loaded, 0, n % 8, 0)};
        try frame(loaded.bus_graph.?.graph, &program, &.{0}, &output);
        bypass_energy += @abs(output[0]);
    }
    try std.testing.expect(bypass_energy > filtered_energy * 10);
}

fn rowBytes(bytes: []u8, comptime table: s.Table, row: usize) []u8 {
    const directory = s.header_bytes + @intFromEnum(table) * s.directory_entry_bytes;
    const offset = std.mem.readInt(u64, bytes[directory + 8 ..][0..8], .little);
    const stride = bank.wireSize(s.Record(table));
    return bytes[@as(usize, @intCast(offset)) + row * stride ..][0..stride];
}
fn rehash(bytes: []u8) void {
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    digest.update(bytes[0..s.hash_offset]);
    digest.update(&s.zero_hash);
    digest.update(bytes[s.hash_offset + 32 ..]);
    @memcpy(bytes[s.hash_offset..][0..32], &digest.finalResult());
}

test "normal loader revalidates only newly emitted graph references budgets and cycles" {
    const source = try fixture.graphSource(a, ch.mono, .impulse);
    defer a.free(source);
    const good = try fixture.buildSource(a, source);
    defer a.free(good);
    {
        const bytes = try a.dupe(u8, good);
        defer a.free(bytes);
        const row = rowBytes(bytes, .graph_edges, 0);
        var edge = try bank.decode(s.GraphEdge, row);
        edge.destination = 0;
        bank.encode(s.GraphEdge, edge, row);
        rehash(bytes);
        try std.testing.expectError(error.InvalidMusicGraph, bank.MusicBank.load(a, bytes));
    }
    {
        const bytes = try a.dupe(u8, good);
        defer a.free(bytes);
        const row = rowBytes(bytes, .graph_configs, 0);
        var config = try bank.decode(s.GraphConfig, row);
        config.max_state_bytes = 1;
        bank.encode(s.GraphConfig, config, row);
        rehash(bytes);
        try std.testing.expectError(error.ResourceLimitExceeded, bank.MusicBank.load(a, bytes));
    }
    {
        const bytes = try a.dupe(u8, good);
        defer a.free(bytes);
        const row = rowBytes(bytes, .graph_effects, 2);
        var effect = try bank.decode(s.GraphEffect, row);
        effect.detector_bus = 100;
        bank.encode(s.GraphEffect, effect, row);
        rehash(bytes);
        try std.testing.expectError(error.InvalidReference, bank.MusicBank.load(a, bytes));
    }
}

test "canonical encoded output repeats across owned builds and contains explicit fields without host padding" {
    const source = try fixture.graphSource(a, ch.mono, .compressor);
    defer a.free(source);
    const first = try fixture.buildSource(a, source);
    defer a.free(first);
    const second = try fixture.buildSource(a, source);
    defer a.free(second);
    try std.testing.expectEqualSlices(u8, first, second);
    try std.testing.expectEqual(@as(u32, 1), @as(u32, std.mem.readInt(u16, first[14..16], .little)));
    try std.testing.expectEqual(@as(usize, 43), @intFromEnum(s.Table.graph_configs));
    try std.testing.expectEqual(@as(usize, 50), s.table_count);
    const config = try bank.decode(s.GraphConfig, rowBytes(first, .graph_configs, 0));
    try std.testing.expectEqual(@as(u64, 1048576), config.max_state_bytes);
    var loaded = try bank.MusicBank.load(a, first);
    defer loaded.deinit();
    try std.testing.expectEqualDeep(loaded.tables.graph_presets[0], try bank.decode(s.GraphPreset, rowBytes(first, .graph_presets, 0)));
}

test "authored cross layout matrix survives normal bank loading and folds real 1 2 6 8 channel media" {
    for (ch.canonical_layouts) |layout| {
        const source = try fixture.stereoSource(a, layout);
        defer a.free(source);
        var loaded = try loadSource(source, layout);
        defer loaded.deinit();
        try std.testing.expectEqual(@as(usize, 1), loaded.tables.graph_matrices.len);
        try std.testing.expectEqualDeep(loaded.tables.graph_matrices[0].coefficients, loaded.bus_graph.?.desc.audio_edges[5].matrix.?.coefficients);
        var input: [8]f32 = @splat(0);
        const silence: [8]f32 = @splat(0);
        var output: [2]f32 = undefined;
        for (0..32) |n| {
            for (0..layout.count) |c| input[c] = sample(&loaded, 0, n, c);
            try frame(loaded.bus_graph.?.graph, input[0..layout.count], silence[0..layout.count], &output);
            var expected: [2]f32 = @splat(0);
            if (n >= 10) for (layout.order[0..layout.count], 0..) |speaker, c| {
                const value = sample(&loaded, 0, n - 10, c) * 1.5;
                switch (speaker) {
                    .fl => expected[0] += value,
                    .fr => expected[1] += value,
                    .fc => {
                        expected[0] += value * ch.half_power;
                        expected[1] += value * ch.half_power;
                    },
                    .bl, .sl => expected[0] += value * ch.half_power,
                    .br, .sr => expected[1] += value * ch.half_power,
                    .lfe => {},
                    else => unreachable,
                }
            };
            try near(expected[0], output[0]);
            try near(expected[1], output[1]);
        }
    }
}

test "source correspondence validator rejects changed emitted graph fields from a genuine bank" {
    const source = try fixture.graphSource(a, ch.mono, .compressor);
    defer a.free(source);
    var ast = try compiler.parse(a, source);
    defer ast.deinit();
    var loaded = try loadSource(source, ch.mono);
    defer loaded.deinit();
    const ir: s.ValidatedIR = .{ .metadata = loaded.metadata, .tables = loaded.tables };
    try producer.validateCompiledSource(a, &ast, &ir);
    @constCast(loaded.tables.graph_effects)[0].gain = 0.75;
    try std.testing.expectError(error.InvalidMusicGraph, producer.validateCompiledSource(a, &ast, &ir));
}

fn allocationProbe(allocator: std.mem.Allocator, metadata: s.Metadata, tables: s.Tables) !void {
    var adapted = try bank.bus_graph_adapter.load(allocator, metadata, tables);
    defer if (adapted) |*owned| owned.deinit();
}
test "new owned graph adapter cleans up every injected allocation failure from a genuine loaded bank" {
    var loaded = try make(ch.stereo, .compressor);
    defer loaded.deinit();
    try std.testing.checkAllAllocationFailures(a, allocationProbe, .{ loaded.metadata, loaded.tables });
}

test "authored omitted compressor fields freeze actual default preset and report exact windows lookahead latency" {
    const original = try fixture.graphSource(a, ch.mono, .compressor);
    defer a.free(original);
    const first = std.mem.indexOf(u8, original, "[[graph_presets]]").?;
    const end = first + std.mem.indexOf(u8, original[first..], "[[graph_edges]]").?;
    const with_default = try std.fmt.allocPrint(a, "{s}[[graph_presets]]\nid=\"dialogue-preset\"\nweights=[1,0,0,0,0,0,0,0]\n{s}", .{ original[0..first], original[end..] });
    defer a.free(with_default);
    const source = try std.mem.replaceOwned(u8, a, with_default, "max_latency_frames=64", "max_latency_frames=512");
    defer a.free(source);
    var loaded = try loadSource(source, ch.mono);
    defer loaded.deinit();
    const snapshot = try loaded.bus_graph.?.graph.compressorSnapshot(2);
    const expected: sc.SidechainPreset = .{ .weights = .{ 1, 0, 0, 0, 0, 0, 0, 0 } };
    try std.testing.expectEqualDeep(expected, snapshot.preset);
    try std.testing.expectEqual(@as(u32, 480), snapshot.rms_window_frames);
    try std.testing.expectEqual(@as(u32, 48), snapshot.peak_window_frames);
    try std.testing.expectEqual(@as(u32, 4800), snapshot.meter_window_frames);
    try std.testing.expectEqual(@as(u32, 240), snapshot.lookahead_frames);
    try std.testing.expectEqual(@as(u32, 247), loaded.bus_graph.?.report.graph.latency_frames);
    const report = loaded.bus_graph.?.report;
    try std.testing.expectEqual(@as(u32, 512), report.profile.latency_frames);
    try std.testing.expectEqualDeep(snapshot, report.compressors[0].snapshot);
}

test "separate preparation owns DSP beyond bank lifetime and reports both memory owners honestly" {
    var loaded = try make(ch.mono, .impulse);
    var bank_live = true;
    defer if (bank_live) loaded.deinit();
    const owned = &loaded.bus_graph.?;
    try std.testing.expectEqual(bank.bus_graph_adapter.metadata_storage_bytes, owned.report.metadata_bytes);
    try std.testing.expectEqual(owned.graph.snapshot().state_bytes + owned.report.metadata_bytes + @sizeOf(bank.bus_graph_adapter.Owned), owned.report.owned_bytes);
    const prepared = try bg.Graph.init(a, owned.desc, owned.profile);
    defer prepared.deinit(a);
    const concurrent_graph_bytes = owned.report.owned_bytes + prepared.snapshot().state_bytes;
    try std.testing.expect(concurrent_graph_bytes > owned.report.owned_bytes);
    const program = [_]f32{sample(&loaded, 0, 0, 0)};
    loaded.deinit();
    bank_live = false;
    var output: [1]f32 = undefined;
    for (0..12) |n| {
        try frame(prepared, &program, &.{0}, &output);
        try near(if (n < 10) 0 else program[0] * 1.5, output[0]);
    }
}
