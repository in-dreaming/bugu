//! Source-only persistent four-state memory fixture. No old file-provider root is imported.
const std = @import("std");
pub const audio = @import("bugu_audio");
pub const music = audio.music;
pub const rt = audio.runtime;
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const opus = @import("sme-opus");
pub const connected = @import("sme-owned-stream-stage-connected");
pub const base = @import("sme-owned-stream-stage-fixture");
pub const h = connected.support;
pub const t = std.testing;
var budget = connected.Budget.init(t.allocator, 0);
pub const a = budget.allocator();
pub fn beginBudget() !void {
    try t.expectEqual(@as(usize, 0), budget.used.load(.acquire));
    budget.peak.store(0, .release);
}
pub fn endBudget() void {
    const retained = budget.used.load(.acquire);
    std.debug.print("opaque scene cycle requested peak={d}, retained={d}; native/stack/RSS excluded\n", .{ budget.peak.load(.acquire), retained });
    if (retained != 0) @panic("scene cycle retained requested-byte custody");
}
pub const source_frames: usize = 192000;
pub const exit_frame: u64 = 96000;
pub const fade_frames: u64 = 6000;
pub const max_frames: usize = 1048576;
pub const states = [4]music.MusicStateId{
    music.MusicStateId.fromName("explore") catch unreachable,
    music.MusicStateId.fromName("tension") catch unreachable,
    music.MusicStateId.fromName("combat") catch unreachable,
    music.MusicStateId.fromName("dialogue") catch unreachable,
};
pub const segments = [4]music.SegmentId{
    music.SegmentId.fromName("explore-loop") catch unreachable,
    music.SegmentId.fromName("tension-loop") catch unreachable,
    music.SegmentId.fromName("combat-loop") catch unreachable,
    music.SegmentId.fromName("dialogue-loop") catch unreachable,
};
pub const transition_ids = [4]u64{
    bank.schema.music.hashName("explore-to-tension") catch unreachable,
    bank.schema.music.hashName("tension-to-combat") catch unreachable,
    bank.schema.music.hashName("combat-to-dialogue") catch unreachable,
    bank.schema.music.hashName("dialogue-to-explore") catch unreachable,
};
pub const state_source = states[0];
pub const last_target_sound = bank.schema.music.hashName("scene-sound-7") catch unreachable;
pub const config: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 256, .streaming_reservation = .release_profile };
pub const Session = music.OwnedStreamStageSessionV1;
pub const Ticket = music.MusicRequestTicketV1;
pub const Receipt = music.MusicRuntimeReceiptV1;
pub const Terminal = @FieldType(@FieldType(Receipt, "event"), "terminal");
fn put(comptime T: type, b: []u8, at: usize, value: T) void {
    std.mem.writeInt(T, b[at..][0..@sizeOf(T)], value, .little);
}
const Sources = struct {
    frames: usize = source_frames,
    reads: [16]usize = @splat(0),
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        const paths = [_][]const u8{ "scene-0.wav", "scene-1.wav", "scene-2.wav", "scene-3.wav", "scene-4.wav", "scene-5.wav", "scene-6.wav", "scene-7.wav", "scene-8.wav", "scene-9.wav", "scene-10.wav", "scene-11.wav", "scene-12.wav", "scene-13.wav", "scene-14.wav", "scene-15.wav" };
        const stem = for (paths, 0..) |p, i| {
            if (std.mem.eql(u8, p, input.path)) break i;
        } else return error.SourceReadFailed;
        const size = 44 + self.frames * 2;
        if (size > limit) return error.ResourceLimitExceeded;
        const bytes = try allocator.alloc(u8, size);
        @memset(bytes, 0);
        @memcpy(bytes[0..4], "RIFF");
        put(u32, bytes, 4, @intCast(size - 8));
        @memcpy(bytes[8..16], "WAVEfmt ");
        put(u32, bytes, 16, 16);
        put(u16, bytes, 20, 1);
        put(u16, bytes, 22, 1);
        put(u32, bytes, 24, 48000);
        put(u32, bytes, 28, 96000);
        put(u16, bytes, 32, 2);
        put(u16, bytes, 34, 16);
        @memcpy(bytes[36..40], "data");
        put(u32, bytes, 40, @intCast(size - 44));
        for (0..self.frames) |frame| {
            // Four actual source groups have distinct source-time phase and
            // amplitude; none is predicted from the runtime mixer result.
            const group = stem / 4;
            const offsets = [_]usize{ 0, 17011, 32017, 49037 };
            const original = base.sourcePcm16(stem % 4, (frame + offsets[group]) % base.source_frames) catch unreachable;
            const sample: i16 = switch (group) {
                0 => original,
                1 => @intCast(-@divTrunc(@as(i32, original) * 3, 4)),
                2 => @divTrunc(original, 2),
                3 => @intCast(-@divTrunc(@as(i32, original), 3)),
                else => unreachable,
            };
            put(i16, bytes, 44 + frame * 2, sample);
        }
        self.reads[stem] += 1;
        return bytes;
    }
};
pub const Variant = enum { valid, sequence_selector, noncycle, attenuated, gain_floor, gain_positive, gain_low, gain_fractional, bounded_mixed, bounded_minimum, bounded_duplicate, bounded_five, bounded_gap };
pub fn build() ![]u8 {
    return buildVariant(.valid);
}
pub fn buildVariant(variant: Variant) ![]u8 {
    var ast = try compiler.parse(a, @embedFile("project.toml"));
    defer ast.deinit();
    // An authored, compiler-valid shape outside the explicit fixed-selector
    // profile. Mutation precedes all real producers; never patch a bank.
    @constCast(ast.tables.layers)[0].gain_db = switch (variant) {
        .attenuated => -12,
        .gain_floor => -60,
        .gain_positive => 1,
        .gain_low => -61,
        .gain_fractional => -0.5,
        else => 0,
    };
    if (variant == .sequence_selector) @constCast(ast.tables.selectors)[0].kind = .sequence;
    if (variant == .noncycle) {
        // Two disjoint two-state cycles remain ordinary compiler-valid tables,
        // but violate the explicit one-four-state-cycle runtime profile.
        const rules = @constCast(ast.tables.transitions);
        const paths = @constCast(ast.tables.transition_paths);
        for ([_]usize{ 1, 3 }, [_]u32{ 0, 2 }) |edge, target| {
            rules[edge].to = target;
            rules[edge].selector = target;
            rules[edge].target_entry = target * 2;
            paths[edge].target_entry = target * 2;
        }
    }
    const platform = &@constCast(ast.tables.platforms)[ast.metadata.profile];
    platform.profile_hash = rt.virtual_voice.platformHash(platform.*);
    const expected = platform.*;
    var sources: Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&registry);
    try @import("sme-selection-compiler").install(&registry);
    try @import("sme-logic-compiler").install(&registry);
    try @import("sme-transition-compiler").install(&registry);
    try @import("sme-bus-compiler").install(&registry);
    var produced = try registry.compileAST(a, &ast);
    defer produced.deinit();
    // Test-only graph variants reuse fully produced library media. Rebuild a
    // validated bank from typed IR, never patch serialized bytes or runtime state.
    const counts: [4]u32 = switch (variant) {
        .bounded_mixed, .bounded_duplicate => .{ 1, 2, 3, 4 },
        .bounded_minimum => .{ 1, 1, 1, 1 },
        .bounded_five => .{ 5, 3, 4, 4 },
        else => .{ 4, 4, 4, 4 },
    };
    var layer_count: usize = 0;
    for (counts, 0..) |count, scene| {
        const rows = @constCast(produced.ir.tables.layers);
        std.mem.copyForwards(bank.schema.Layer, rows[layer_count..][0..count], rows[if (variant == .bounded_five) layer_count else scene * 4..][0..count]);
        for (rows[layer_count..][0..count]) |*layer| layer.segment = @intCast(scene);
        @constCast(produced.ir.tables.segments)[scene].layers = .{ .first = @intCast(layer_count), .count = count };
        @constCast(produced.ir.tables.segments)[scene].decoded_bytes = @as(u64, count) * source_frames * @sizeOf(f32);
        layer_count += count;
    }
    produced.ir.tables.layers = produced.ir.tables.layers[0..layer_count];
    if (variant == .bounded_gap) {
        @constCast(produced.ir.tables.segments)[0].layers.count = 3;
        @constCast(produced.ir.tables.segments)[0].decoded_bytes = 3 * source_frames * @sizeOf(f32);
    }
    if (variant == .bounded_duplicate) @constCast(produced.ir.tables.layers)[1].sound = produced.ir.tables.layers[0].sound;
    const bytes = try bank.build(a, produced.ir);
    errdefer a.free(bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    try t.expectEqualDeep(expected, loaded.tables.platforms[loaded.metadata.profile]);
    try t.expectEqual(@as(usize, 16), loaded.tables.sounds.len);
    try t.expectEqual(layer_count, loaded.tables.layers.len);
    try t.expectEqual(@as(usize, 4), loaded.tables.states.len);
    try t.expectEqual(if (variant == .sequence_selector) bank.schema.SelectorKind.sequence else bank.schema.SelectorKind.fixed, loaded.tables.selectors[0].kind);
    try t.expectEqual(@as(usize, 4), loaded.tables.segments.len);
    try t.expectEqual(@as(usize, 4), loaded.tables.transitions.len);
    try t.expectEqual(@as(usize, 4), loaded.tables.transition_paths.len);
    try t.expectEqual(@as(u32, 6000), loaded.tables.transitions[0].overlap_frames);
    for (loaded.tables.sounds) |sound| {
        try t.expectEqual(.streaming, sound.storage);
        try t.expectEqual(@as(u64, source_frames), sound.frames);
    }
    for (loaded.tables.layers) |layer| try t.expectEqual(@as(u8, 1), layer.required);
    for (sources.reads) |count| try t.expectEqual(@as(usize, 1), count);
    return bytes;
}
pub const Oracle = struct {
    samples: [16][]f32,
    scene_count: usize = 4,
    frames: usize = source_frames,
    active_counts: [8]u32 = @splat(0),
    active_sounds: [8][4]u32 = undefined,
    active_gains: [8][4]f64 = undefined,
    pub fn init(bytes: []const u8) !Oracle {
        return initFrames(bytes, null);
    }
    pub fn initConstantTempo(bytes: []const u8, bpm: u32) !Oracle {
        const frames: usize = switch (bpm) {
            120 => 384000,
            125 => 368640,
            128 => 360000,
            144 => 320000,
            150 => 307200,
            else => return error.InvalidOracleTopology,
        };
        return initFrames(bytes, frames);
    }
    pub fn initFixedMeter(bytes: []const u8) !Oracle {
        return initFrames(bytes, 288000);
    }
    fn initFrames(bytes: []const u8, constant_frames: ?usize) !Oracle {
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        var result: Oracle = .{ .samples = undefined, .scene_count = loaded.tables.segments.len, .frames = @intCast(loaded.tables.sounds[0].frames) };
        if (result.scene_count > 8) return error.InvalidOracleTopology;
        if (constant_frames) |frames| {
            if (result.frames != frames) return error.InvalidOracleTopology;
        } else if (result.frames != source_frames and result.frames != graph_source_frames) return error.InvalidOracleTopology;
        var completed: usize = 0;
        errdefer for (result.samples[0..completed]) |samples| a.free(samples);
        for (loaded.tables.sounds, 0..) |sound, i| {
            const encoded = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
            var scan = try opus.inspect(a, encoded);
            defer scan.deinit();
            try t.expectEqual(@as(u8, 1), scan.info.channels);
            try t.expectEqual(@as(u64, result.frames), scan.info.audible_frames);
            var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
            defer decoder.deinit();
            result.samples[i] = try a.alloc(f32, result.frames);
            completed += 1;
            var offset: usize = 0;
            while (offset < result.frames) {
                const decoded = try decoder.decode(result.samples[i][offset..@min(result.frames, offset + 137)]);
                if (decoded.frames == 0) return error.TruncatedIndependentDecode;
                offset += @intCast(decoded.frames);
            }
            try decoder.validatePayloadToEnd();
        }
        try t.expectEqual(@as(usize, 16), completed);
        for (loaded.tables.segments, 0..) |segment, scene| {
            if (segment.layers.count == 0 or segment.layers.count > 4) return error.InvalidOracleTopology;
            result.active_counts[scene] = segment.layers.count;
            for (loaded.tables.layers[segment.layers.first..][0..segment.layers.count], 0..) |layer, index| {
                result.active_sounds[scene][index] = layer.sound;
                result.active_gains[scene][index] = std.math.pow(f64, 10, @as(f64, layer.gain_db) / 20);
            }
        }
        return result;
    }
    pub fn deinit(self: *Oracle) void {
        for (self.samples) |samples| a.free(samples);
        self.* = undefined;
    }
    pub fn sum(self: *const Oracle, scene: usize, cursor: u64) !f64 {
        if (scene >= self.scene_count or cursor >= self.frames) return error.OracleCursorOutsideFixture;
        var result: f64 = 0;
        for (0..self.active_counts[scene]) |layer| {
            result += self.samples[self.active_sounds[scene][layer]][@intCast(cursor)] * self.active_gains[scene][layer];
        }
        return result * @sqrt(@as(f64, 0.5));
    }
    pub fn expectStable(self: *const Oracle, pcm: []const f32, scene: usize, entry: u64, first: u64, end: u64) !void {
        if (first < entry or first > end or end > pcm.len / 2) return error.InvalidOracleRange;
        for (first..end) |frame| {
            const expected: f32 = @floatCast(try self.sum(scene, (frame - entry) % self.frames));
            try t.expectApproxEqAbs(expected, pcm[frame * 2], 0.00006);
            try t.expectApproxEqAbs(expected, pcm[frame * 2 + 1], 0.00006);
        }
    }
    /// The caller supplies actual entered/source and target-onset receipts for
    /// THIS visit. A revisited scene starts from its new entry, not global time.
    pub fn expectTransition(self: *const Oracle, pcm: []const f32, source_index: usize, target_index: usize, source_entry: u64, onset: u64, first: u64, end: u64) !void {
        if (source_index >= self.scene_count or target_index >= self.scene_count or source_index == target_index or
            onset < source_entry or first < source_entry or first > end or end > pcm.len / 2) return error.InvalidOracleRange;
        for (first..end) |frame| {
            const target_gain: f64 = if (frame < onset) 0 else @min(@as(f64, 1), @as(f64, @floatFromInt(frame - onset)) / @as(f64, @floatFromInt(fade_frames)));
            const source_gain = 1 - target_gain;
            var expected: f64 = 0;
            if (source_gain > 0) expected += source_gain * try self.sum(source_index, (frame - source_entry) % self.frames);
            if (target_gain > 0) expected += target_gain * try self.sum(target_index, (frame - onset) % self.frames);
            try t.expectApproxEqAbs(@as(f32, @floatCast(expected)), pcm[frame * 2], 0.00006);
            try t.expectApproxEqAbs(@as(f32, @floatCast(expected)), pcm[frame * 2 + 1], 0.00006);
        }
    }
};

// Separate V3 source construction. Legacy fixture bytes and constructors stay
// unchanged; all media, timing and transition producers still run for V3.
pub const graph_source_frames: usize = 384000;
pub const GraphEdge = struct { from: usize, to: usize };
pub const GraphSpec = struct {
    // Test source generation only: one authored 4/4 bar per listed BPM.
    authored_bar_bpms: ?[]const u32 = null,
    fixed_meter_6_8: bool = false,
    constant_bpm: ?u32 = null,
    exit_ticks: ?[]const u64 = null,
    counts: []const u32,
    edges: []const GraphEdge,
    initial: usize = 0,
    reverse_edges: bool = false,
    rolling_fill_edge: ?usize = null,
    independent_bridge: bool = false,
    continuous_fill_ticks: ?u64 = null,
    dynamic_gain: bool = false,
};
pub fn graphState(index: usize) music.MusicStateId {
    var name: [48]u8 = undefined;
    return music.MusicStateId.fromName(std.fmt.bufPrint(&name, "graph-state-{d}", .{index}) catch unreachable) catch unreachable;
}
pub fn graphSegment(index: usize) music.SegmentId {
    var name: [48]u8 = undefined;
    return music.SegmentId.fromName(std.fmt.bufPrint(&name, "graph-segment-{d}", .{index}) catch unreachable) catch unreachable;
}
pub const graph_gain_parameter = music.MusicParameterId.fromName("graph-intensity") catch unreachable;
pub const gain_curve_max = [_]f64{ 0.25, 0.5, 0.75, 1 };
pub fn graphLayer(index: usize) music.LayerId {
    var name: [48]u8 = undefined;
    return music.LayerId.fromName(std.fmt.bufPrint(&name, "graph-layer-{d}", .{index}) catch unreachable) catch unreachable;
}
pub fn graphGainBindings() [16]music.MusicLayerGainBindingV1 {
    var bindings: [16]music.MusicLayerGainBindingV1 = undefined;
    for (&bindings, 0..) |*binding, i| binding.* = .{ .layer = graphLayer(i), .parameter = graph_gain_parameter, .ramps = .{ .attack = .{ .frames = 512 }, .release = .{ .frames = 512 } } };
    return bindings;
}
pub fn graphTransition(index: usize) u64 {
    var name: [48]u8 = undefined;
    return bank.schema.music.hashName(std.fmt.bufPrint(&name, "graph-edge-{d}", .{index}) catch unreachable) catch unreachable;
}
fn graphPrint(out: *std.ArrayList(u8), comptime format: []const u8, args: anytype) !void {
    const bytes = try std.fmt.allocPrint(a, format, args);
    defer a.free(bytes);
    try out.appendSlice(a, bytes);
}
pub fn buildGraph(spec: GraphSpec) ![]u8 {
    if (spec.counts.len == 0 or spec.counts.len > 16 or spec.initial >= spec.counts.len or spec.edges.len > 16) return error.InvalidFixtureGraph;
    if (spec.exit_ticks) |ticks| if (ticks.len != spec.counts.len) return error.InvalidFixtureGraph;
    var total: usize = 0;
    for (spec.counts) |count| total += count;
    if (total > 16) return error.InvalidFixtureGraph;
    const cut = if (spec.rolling_fill_edge) |index| (if (index >= spec.edges.len or spec.constant_bpm != 120 or spec.edges[index].from >= spec.counts.len or spec.edges[index].to != spec.initial) return error.InvalidFixtureGraph else spec.edges[index]) else null;
    const state_count = spec.counts.len - @intFromBool(spec.independent_bridge);
    if (state_count == 0 or spec.initial >= state_count or (spec.independent_bridge and cut == null)) return error.InvalidFixtureGraph;
    if (spec.continuous_fill_ticks != null and (!spec.independent_bridge or cut == null or spec.exit_ticks != null)) return error.InvalidFixtureGraph;
    for (spec.edges) |edge| if (edge.from >= state_count or edge.to >= state_count) return error.InvalidFixtureGraph;
    const original = @embedFile("project.toml");
    const prefix = original[0..std.mem.indexOf(u8, original, "[[states]]").?];
    const long_loop = try std.mem.replaceOwned(u8, a, prefix, "7680", "15360");
    defer a.free(long_loop);
    const initial_state = try std.fmt.allocPrint(a, "initial_state=\"graph-state-{d}\"", .{spec.initial});
    defer a.free(initial_state);
    const with_state = try std.mem.replaceOwned(u8, a, long_loop, "initial_state=\"explore\"", initial_state);
    defer a.free(with_state);
    const initial_segment = try std.fmt.allocPrint(a, "initial_segment=\"graph-segment-{d}\"", .{spec.initial});
    defer a.free(initial_segment);
    const header = try std.mem.replaceOwned(u8, a, with_state, "initial_segment=\"explore-loop\"", initial_segment);
    defer a.free(header);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    if (spec.dynamic_gain) {
        const declared = try std.mem.replaceOwned(u8, a, header, "\"bus\",\"streaming\"", "\"bus\",\"streaming\",\"curves\",\"logic\"");
        defer a.free(declared);
        try out.appendSlice(a, declared);
    } else try out.appendSlice(a, header);
    for (spec.counts[0..state_count], 0..) |_, i| try graphPrint(&out, "[[states]]\nid=\"graph-state-{d}\"\nselector=\"graph-selector-{d}\"\n\n", .{ i, i });
    for (spec.counts[0..state_count], 0..) |_, i| try graphPrint(&out, "[[selectors]]\nid=\"graph-selector-{d}\"\ncandidates={{first={d},count=1}}\n\n", .{ i, i });
    for (spec.counts[0..state_count], 0..) |_, i| try graphPrint(&out, "[[candidates]]\nid=\"graph-choice-{d}\"\nsegment=\"graph-segment-{d}\"\n\n", .{ i, i });
    var first: usize = 0;
    for (spec.counts, 0..) |count, i| {
        try graphPrint(&out, "[[segments]]\nid=\"graph-segment-{d}\"\nstorage=\"streaming\"\nlayers={{first={d},count={d}}}\ncues={{first={d},count=2}}\nloop_end=384000\n\n", .{ i, first, count, i * 2 });
        first += count;
    }
    first = 0;
    for (spec.counts, 0..) |count, i| {
        for (0..count) |_| {
            if (spec.dynamic_gain) {
                try graphPrint(&out, "[[layers]]\nid=\"graph-layer-{d}\"\nsegment=\"graph-segment-{d}\"\nsound=\"scene-sound-{d}\"\ngain_curve=\"graph-gain-{d}\"\n\n", .{ first, i, first, first % gain_curve_max.len });
            } else try graphPrint(&out, "[[layers]]\nid=\"graph-layer-{d}\"\nsegment=\"graph-segment-{d}\"\nsound=\"scene-sound-{d}\"\n\n", .{ first, i, first });
            first += 1;
        }
    }
    for (spec.counts, 0..) |_, i| try graphPrint(&out, "[[cues]]\nid=\"graph-entry-{d}\"\nsegment=\"graph-segment-{d}\"\nkind=\"entry\"\n\n[[cues]]\nid=\"graph-exit-{d}\"\nsegment=\"graph-segment-{d}\"\nkind=\"exit\"\ntick={d}\ntail_frames={d}\n\n", .{ i, i, i, i, if (spec.continuous_fill_ticks != null and i == state_count) spec.continuous_fill_ticks.? else if (spec.exit_ticks) |ticks| ticks[i] else @as(u64, 3840), @as(u32, if (spec.continuous_fill_ticks != null and i == state_count) 1500 else if (spec.continuous_fill_ticks != null and cut.?.from == i) 2000 else if (cut != null and (cut.?.from == i or (spec.independent_bridge and i == state_count))) 0 else 6000) });
    if (cut) |edge| {
        const bridge = if (spec.independent_bridge) state_count else edge.from;
        try graphPrint(&out, "[[fills]]\nid=\"return-bridge\"\nsource_exit=\"graph-exit-{d}\"\ntarget_entry=\"graph-entry-{d}\"\nsteps={{first=0,count=1}}\n\n[[fill_steps]]\nid=\"return-bridge-step\"\nsegment=\"graph-segment-{d}\"\nentry=\"graph-entry-{d}\"\nexit=\"graph-exit-{d}\"\n{s}\n", .{ edge.from, edge.to, bridge, bridge, bridge, if (spec.continuous_fill_ticks != null) "overlap_frames=1500\n" else "" });
    } else {
        try graphPrint(&out, "[[fills]]\nid=\"unused-zero-step\"\nsource_exit=\"graph-exit-{d}\"\ntarget_entry=\"graph-entry-{d}\"\nsteps={{first=0,count=0}}\n\n", .{ spec.counts.len - 1, spec.initial });
    }
    for (0..spec.edges.len) |position| {
        const i = if (spec.reverse_edges) spec.edges.len - 1 - position else position;
        const edge = spec.edges[i];
        try graphPrint(&out, "[[transitions]]\nid=\"graph-edge-{d}\"\nfrom=\"graph-state-{d}\"\nto=\"graph-state-{d}\"\nselector=\"graph-selector-{d}\"\nsource_exit=\"graph-exit-{d}\"\ntarget_entry=\"graph-entry-{d}\"\nsync=\"authored_exit_cue\"\ncompatibility=24\n{s}authored_order={d}\npaths={{first={d},count=1}}\n\n", .{ i, edge.from, edge.to, edge.to, edge.from, edge.to, if (spec.rolling_fill_edge == i) (if (spec.continuous_fill_ticks != null) "fill=\"return-bridge\"\nfade_ticks=80\noverlap_frames=2000\n" else "fill=\"return-bridge\"\n") else "fade_ticks=240\noverlap_frames=6000\n", i, position });
    }
    // Source ranges already match the real producer's canonical ordering.
    for (0..spec.edges.len) |position| {
        const i = if (spec.reverse_edges) spec.edges.len - 1 - position else position;
        const edge = spec.edges[i];
        try graphPrint(&out, "[[transition_paths]]\nid=\"graph-path-{d}\"\ntransition=\"graph-edge-{d}\"\nsource_exit=\"graph-exit-{d}\"\ntarget_entry=\"graph-entry-{d}\"\n{s}\n", .{ i, i, edge.from, edge.to, if (spec.rolling_fill_edge == i) (if (spec.continuous_fill_ticks != null) "fill=\"return-bridge\"\nhandoff=\"continuous\"\n" else "fill=\"return-bridge\"\nhandoff=\"hard_cut\"\n") else "" });
    }
    if (spec.dynamic_gain) {
        try out.appendSlice(a, "\n[[parameters]]\nid=\"graph-intensity\"\nminimum=0\nmaximum=1\ninitial=1\nattack_frames=0\nrelease_frames=0\n");
        try out.appendSlice(a, "\n[[contexts]]\nid=\"gain-context\"\nkind=\"boolean\"\n[[logic]]\nid=\"gain-true\"\ninstructions={first=0,count=1}\nstack_limit=64\n[[instructions]]\nid=\"gain-push-true\"\nop=\"push_bool\"\ninteger=1\n");
        for (gain_curve_max, 0..) |maximum, i| try graphPrint(&out, "\n[[curves]]\nid=\"graph-gain-{d}\"\npoints={{first={d},count=2}}\n[[curve_points]]\nid=\"graph-gain-{d}-zero\"\nposition=0\nvalue=0\n[[curve_points]]\nid=\"graph-gain-{d}-maximum\"\nposition=1\nvalue={d}\n", .{ i, i * 2, i, i, maximum });
    }
    const bpm = spec.constant_bpm orelse 120;
    var loop_frames: usize = if (spec.fixed_meter_6_8) 288000 else switch (bpm) {
        120 => 384000,
        125 => 368640,
        128 => 360000,
        144 => 320000,
        150 => 307200,
        else => return error.InvalidFixtureGraph,
    };
    if (spec.authored_bar_bpms) |bpms| {
        if (spec.constant_bpm != null or spec.fixed_meter_6_8 or bpms.len == 0 or bpms.len > 8 or spec.exit_ticks == null) return error.InvalidFixtureGraph;
        loop_frames = 0;
        for (bpms) |rate| {
            if (rate == 0 or 11_520_000 % rate != 0) return error.InvalidFixtureGraph;
            loop_frames += 11_520_000 / rate;
        }
    }
    const bpm_text = try std.fmt.allocPrint(a, "{d}", .{bpm * 1000});
    defer a.free(bpm_text);
    const tempo_source = try std.mem.replaceOwned(u8, a, out.items, "120000", bpm_text);
    defer a.free(tempo_source);
    const frames_text = try std.fmt.allocPrint(a, "{d}", .{loop_frames});
    defer a.free(frames_text);
    const length_source = try std.mem.replaceOwned(u8, a, tempo_source, "384000", frames_text);
    defer a.free(length_source);
    const fade_text = try std.fmt.allocPrint(a, "fade_ticks={d}", .{bpm * 2});
    defer a.free(fade_text);
    const source = try std.mem.replaceOwned(u8, a, length_source, "fade_ticks=240", fade_text);
    defer a.free(source);
    const meter_loop = if (spec.fixed_meter_6_8) try std.mem.replaceOwned(u8, a, source, "15360", "11520") else try a.dupe(u8, source);
    defer a.free(meter_loop);
    const meter_exits = if (spec.fixed_meter_6_8) try std.mem.replaceOwned(u8, a, meter_loop, "tick=3840", "tick=2880") else try a.dupe(u8, meter_loop);
    defer a.free(meter_exits);
    const meter_source = if (spec.fixed_meter_6_8) try std.mem.replaceOwned(u8, a, meter_exits, "numerator=4\ndenominator=4", "numerator=6\ndenominator=8\ngroups={first=0,count=2}\n\n[[beat_groups]]\nid=\"fixed-meter-group-a\"\nvalue=3\n\n[[beat_groups]]\nid=\"fixed-meter-group-b\"\nvalue=3") else try a.dupe(u8, meter_exits);
    defer a.free(meter_source);
    var authored_source: std.ArrayList(u8) = .empty;
    defer authored_source.deinit(a);
    if (spec.authored_bar_bpms) |bpms| {
        const begin = std.mem.indexOf(u8, meter_source, "[[tempos]]").?;
        const end = std.mem.indexOfPos(u8, meter_source, begin, "[[sounds]]").?;
        try authored_source.appendSlice(a, meter_source[0..begin]);
        try graphPrint(&authored_source, "[[tempos]]\nid=\"authored-shared-map\"\nppq=960\nspans={{first=0,count={d}}}\nloop_present=true\nloop_start_tick=0\nloop_end_tick={d}\n\n", .{ bpms.len, bpms.len * 3840 });
        for (bpms, 0..) |rate, i| try graphPrint(&authored_source, "[[tempo_spans]]\nid=\"authored-region-{d}\"\nstart_tick={d}\nend_tick={d}\nstart_milli_bpm={d}\nend_milli_bpm={d}\nnumerator=4\ndenominator=4\n\n", .{ i, i * 3840, (i + 1) * 3840, rate * 1000, rate * 1000 });
        try authored_source.appendSlice(a, meter_source[end..]);
    }
    var ast = try compiler.parse(a, if (spec.authored_bar_bpms != null) authored_source.items else meter_source);
    defer ast.deinit();
    const platform = &@constCast(ast.tables.platforms)[ast.metadata.profile];
    platform.profile_hash = rt.virtual_voice.platformHash(platform.*);
    var sources: Sources = .{ .frames = loop_frames };
    var options: [16]media.SoundOptions = undefined;
    const constant_library: ?media.ConstantTempoLibrary = if (spec.constant_bpm) |selected| .{
        .bpm = try media.ConstantTempoBpm.fromBpm(selected),
        .loop_frames = loop_frames,
    } else null;
    for (&options, 0..) |*option, i| option.* = .{
        .sound = @intCast(i),
        .unarranged_streaming_library = spec.constant_bpm == null and !spec.fixed_meter_6_8 and spec.authored_bar_bpms == null,
        .authored_timing_library_frames = if (spec.authored_bar_bpms != null) loop_frames else null,
        .fixed_meter_library = spec.fixed_meter_6_8,
        .constant_tempo_library = constant_library,
        .import = .{ .loop = .{ .start = 0, .end = loop_frames } },
    };
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read }, .sound_options = &options };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&registry);
    try @import("sme-selection-compiler").install(&registry);
    try @import("sme-logic-compiler").install(&registry);
    try @import("sme-transition-compiler").install(&registry);
    if (spec.dynamic_gain) try @import("sme-curve-compiler").install(&registry);
    try @import("sme-bus-compiler").install(&registry);
    var produced = try registry.compileAST(a, &ast);
    defer produced.deinit();
    if (spec.reverse_edges) {
        // Reorder only the fully produced typed path records and their exact
        // owning ranges. IDs, endpoints, media and timing are unchanged. This
        // independently proves runtime path order is not graph authority.
        std.mem.reverse(bank.schema.TransitionPath, @constCast(produced.ir.tables.transition_paths));
        for (@constCast(produced.ir.tables.transitions)) |*rule| rule.paths.first = @intCast(spec.edges.len - 1 - rule.paths.first);
        try bank.transition_validation.validate(a, produced.ir.tables, platform.*, true);
    }
    const bytes = try bank.build(a, produced.ir);
    errdefer a.free(bytes);
    for (sources.reads) |count| try t.expectEqual(@as(usize, 1), count);
    return bytes;
}
