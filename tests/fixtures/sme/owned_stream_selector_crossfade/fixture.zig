//! New source-only memory fixture. No old file-provider root is imported.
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
    std.debug.print("opaque stream fade requested peak={d}, retained={d}; native/stack/RSS excluded\n", .{ budget.peak.load(.acquire), retained });
    if (retained != 0) @panic("stream fade retained requested-byte custody");
}
pub const source_frames: usize = 192000;
pub const exit_frame: u64 = 96000;
pub const fade_frames: u64 = 6000;
pub const max_frames: usize = 131072;
pub const transition_id = bank.schema.music.hashName("fade-direct") catch unreachable;
pub const context_key = music.MusicContextId.fromName("fade-choice") catch unreachable;
pub const segment_alternate = music.SegmentId.fromName("fade-alternate") catch unreachable;
pub const transition_ids = [2]u64{ transition_id, bank.schema.music.hashName("fade-direct-alternate") catch unreachable };
pub const state_source = music.MusicStateId.fromName("fade-source-state") catch unreachable;
pub const state_target = music.MusicStateId.fromName("fade-target-state") catch unreachable;
pub const segment_source = music.SegmentId.fromName("fade-source") catch unreachable;
pub const segment_target = music.SegmentId.fromName("fade-target") catch unreachable;
pub const last_target_sound = bank.schema.music.hashName("fade-sound-11") catch unreachable;
pub const config: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 256, .streaming_reservation = .release_profile };
pub const Session = music.OwnedStreamStageSessionV1;
pub const Ticket = music.MusicRequestTicketV1;
pub const Receipt = music.MusicRuntimeReceiptV1;
pub const Terminal = @FieldType(@FieldType(Receipt, "event"), "terminal");
fn put(comptime T: type, b: []u8, at: usize, value: T) void {
    std.mem.writeInt(T, b[at..][0..@sizeOf(T)], value, .little);
}
const Sources = struct {
    reads: [12]usize = @splat(0),
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        const paths = [_][]const u8{ "fade-0.wav", "fade-1.wav", "fade-2.wav", "fade-3.wav", "fade-4.wav", "fade-5.wav", "fade-6.wav", "fade-7.wav", "fade-8.wav", "fade-9.wav", "fade-10.wav", "fade-11.wav" };
        const stem = for (paths, 0..) |p, i| {
            if (std.mem.eql(u8, p, input.path)) break i;
        } else return error.SourceReadFailed;
        const size = 44 + source_frames * 2;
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
        for (0..source_frames) |frame| {
            // Target four stems have different source-time phase/amplitude,
            // not a copy of the source or a runtime-derived expected waveform.
            const original = base.sourcePcm16(stem % 4, frame + (if (stem >= 8) @as(usize, 32017) else if (stem >= 4) @as(usize, 17011) else 0)) catch unreachable;
            const sample: i16 = if (stem >= 8) @divTrunc(original, 2) else if (stem >= 4) @intCast(-@divTrunc(@as(i32, original) * 3, 4)) else original;
            put(i16, bytes, 44 + frame * 2, sample);
        }
        self.reads[stem] += 1;
        return bytes;
    }
};
pub const Variant = enum { valid, sequence_selector, noncomplementary };
pub fn build() ![]u8 {
    return buildVariant(.valid);
}
pub fn buildVariant(variant: Variant) ![]u8 {
    var ast = try compiler.parse(a, @embedFile("project.toml"));
    defer ast.deinit();
    // An authored, compiler-valid shape outside the explicit fixed-selector
    // profile. Mutation precedes all real producers; never patch a bank.
    if (variant == .sequence_selector) @constCast(ast.tables.selectors)[0].kind = .sequence;
    if (variant == .noncomplementary) @constCast(ast.tables.candidates)[2].condition = 0;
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
    const bytes = try bank.build(a, produced.ir);
    errdefer a.free(bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    try t.expectEqualDeep(expected, loaded.tables.platforms[loaded.metadata.profile]);
    try t.expectEqual(@as(usize, 12), loaded.tables.sounds.len);
    try t.expectEqual(@as(usize, 12), loaded.tables.layers.len);
    try t.expectEqual(@as(usize, 2), loaded.tables.states.len);
    try t.expectEqual(if (variant == .sequence_selector) bank.schema.SelectorKind.sequence else bank.schema.SelectorKind.fixed, loaded.tables.selectors[0].kind);
    try t.expectEqual(@as(usize, 3), loaded.tables.segments.len);
    try t.expectEqual(@as(usize, 2), loaded.tables.transitions.len);
    try t.expectEqual(@as(usize, 2), loaded.tables.transition_paths.len);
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
    samples: [12][]f32,
    selected: bool = false,
    pub fn init(bytes: []const u8) !Oracle {
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        var result: Oracle = .{ .samples = undefined };
        var completed: usize = 0;
        errdefer for (result.samples[0..completed]) |samples| a.free(samples);
        for (loaded.tables.sounds, 0..) |sound, i| {
            const encoded = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
            var scan = try opus.inspect(a, encoded);
            defer scan.deinit();
            try t.expectEqual(@as(u8, 1), scan.info.channels);
            try t.expectEqual(@as(u64, source_frames), scan.info.audible_frames);
            var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
            defer decoder.deinit();
            result.samples[i] = try a.alloc(f32, source_frames);
            completed += 1;
            var offset: usize = 0;
            while (offset < source_frames) {
                const decoded = try decoder.decode(result.samples[i][offset..@min(source_frames, offset + 137)]);
                if (decoded.frames == 0) return error.TruncatedIndependentDecode;
                offset += @intCast(decoded.frames);
            }
            try decoder.validatePayloadToEnd();
        }
        try t.expectEqual(@as(usize, 12), completed);
        return result;
    }
    pub fn deinit(self: *Oracle) void {
        for (self.samples) |samples| a.free(samples);
        self.* = undefined;
    }
    fn sum(self: *const Oracle, target: bool, cursor: u64) !f64 {
        if (cursor >= source_frames) return error.OracleCursorOutsideFixture;
        var result: f64 = 0;
        const first: usize = if (target) (if (self.selected) 8 else 4) else 0;
        for (self.samples[first..][0..4]) |samples| result += samples[@intCast(cursor)];
        return result * @sqrt(@as(f64, 0.5));
    }
    pub fn expectRange(self: *const Oracle, pcm: []const f32, initial: u64, target: ?u64, first: u64, end: u64) !void {
        if (first < initial or end * 2 > pcm.len) return error.InvalidOracleRange;
        for (first..end) |frame| {
            var source_gain: f64 = 1;
            var target_gain: f64 = 0;
            if (target) |onset| if (frame >= onset) {
                target_gain = @min(@as(f64, 1), @as(f64, @floatFromInt(frame - onset)) / @as(f64, @floatFromInt(fade_frames)));
                source_gain = 1 - target_gain;
            };
            var expected = source_gain * try self.sum(false, (frame - initial) % source_frames);
            if (target) |onset| if (frame >= onset) {
                expected += target_gain * try self.sum(true, (frame - onset) % source_frames);
            };
            try t.expectApproxEqAbs(@as(f32, @floatCast(expected)), pcm[frame * 2], 0.00006);
            try t.expectApproxEqAbs(@as(f32, @floatCast(expected)), pcm[frame * 2 + 1], 0.00006);
        }
    }
};

// Separate overlap emergency release oracle, adapted from the mature scalar
// capture-before-update law, not any observed runtime gain/ramp object.
pub fn expectStopped(oracle: *const Oracle, pcm: []const f32, initial: u64, onset: u64, stopped_at: u64, end: u64) !void {
    if (stopped_at <= onset or stopped_at >= onset + fade_frames or end * 2 > pcm.len) return error.InvalidStopOracleRange;
    const release: u64 = 32; // frozen scheduler emergency_ramp_frames contract
    const elapsed = stopped_at - onset;
    var source_gain: f32 = @floatCast(1 - @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(fade_frames)));
    var target_gain: f32 = @floatCast(@as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(fade_frames)));
    const source_release = @min(release, onset + fade_frames - stopped_at);
    const source_step = -source_gain / @as(f32, @floatFromInt(source_release));
    const target_step = -target_gain / @as(f32, @floatFromInt(release));
    for (stopped_at..end) |frame| {
        const relative = frame - stopped_at;
        const old: f64 = if (relative >= source_release) 0 else source_gain;
        const fresh: f64 = if (relative >= release) 0 else target_gain;
        const expected: f32 = @floatCast(old * try oracle.sum(false, (frame - initial) % source_frames) + fresh * try oracle.sum(true, (frame - onset) % source_frames));
        try t.expectApproxEqAbs(expected, pcm[frame * 2], 0.00006);
        try t.expectApproxEqAbs(expected, pcm[frame * 2 + 1], 0.00006);
        if (relative < source_release) source_gain += source_step;
        if (relative < release) target_gain += target_step;
    }
}
