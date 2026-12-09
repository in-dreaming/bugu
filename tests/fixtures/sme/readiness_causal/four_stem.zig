//! Exact source/media input for the four-stem public CLI regression.
//! This is compiler input only; the ordinary public example owns all runtime,
//! file-provider, recording, publication and fresh-owner replay operations.
const std = @import("std");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const bank = @import("sme-bank");
const a = std.testing.allocator;
const t = std.testing;
const source = @embedFile("four_stem/project.toml");
const Source = struct { path: []const u8, bytes: []const u8 };
const sources = [_]Source{
    .{ .path = "audio/explore-harmony.wav", .bytes = @embedFile("four_stem/audio/explore-harmony.wav") },
    .{ .path = "audio/explore-bass.wav", .bytes = @embedFile("four_stem/audio/explore-bass.wav") },
    .{ .path = "audio/explore-motif.wav", .bytes = @embedFile("four_stem/audio/explore-motif.wav") },
    .{ .path = "audio/explore-percussion.wav", .bytes = @embedFile("four_stem/audio/explore-percussion.wav") },
    .{ .path = "audio/tension-harmony.wav", .bytes = @embedFile("four_stem/audio/tension-harmony.wav") },
    .{ .path = "audio/tension-bass.wav", .bytes = @embedFile("four_stem/audio/tension-bass.wav") },
    .{ .path = "audio/tension-motif.wav", .bytes = @embedFile("four_stem/audio/tension-motif.wav") },
    .{ .path = "audio/tension-percussion.wav", .bytes = @embedFile("four_stem/audio/tension-percussion.wav") },
    .{ .path = "audio/combat-harmony.wav", .bytes = @embedFile("four_stem/audio/combat-harmony.wav") },
    .{ .path = "audio/combat-bass.wav", .bytes = @embedFile("four_stem/audio/combat-bass.wav") },
    .{ .path = "audio/combat-motif.wav", .bytes = @embedFile("four_stem/audio/combat-motif.wav") },
    .{ .path = "audio/combat-percussion.wav", .bytes = @embedFile("four_stem/audio/combat-percussion.wav") },
    .{ .path = "audio/dialogue-harmony.wav", .bytes = @embedFile("four_stem/audio/dialogue-harmony.wav") },
    .{ .path = "audio/dialogue-bass.wav", .bytes = @embedFile("four_stem/audio/dialogue-bass.wav") },
    .{ .path = "audio/dialogue-motif.wav", .bytes = @embedFile("four_stem/audio/dialogue-motif.wav") },
    .{ .path = "audio/dialogue-percussion.wav", .bytes = @embedFile("four_stem/audio/dialogue-percussion.wav") },
};
const Sources = struct {
    reads: usize = 0,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        for (sources) |value| if (std.mem.eql(u8, input.path, value.path)) {
            if (value.bytes.len > limit) return error.ResourceLimitExceeded;
            self.reads += 1;
            return allocator.dupe(u8, value.bytes);
        };
        return error.SourceReadFailed;
    }
};

pub fn build() ![]u8 {
    return buildSource(source, false);
}

/// Separate qualification derivative, never a replacement for the original
/// eight-second fixture: only explore-exit moves to tick 480 / frame 12000.
/// Every original WAV, authored path, layer and limit remains the same input.
pub fn buildEarlyExit() ![]u8 {
    const old = "id=\"explore-exit\"\nsegment=\"explore-loop\"\nkind=\"exit\"\ntick=15360\n";
    const new = "id=\"explore-exit\"\nsegment=\"explore-loop\"\nkind=\"exit\"\ntick=480\n";
    const at = std.mem.indexOf(u8, source, old) orelse return error.MissingAuthoredExit;
    if (std.mem.indexOf(u8, source[at + old.len ..], old) != null) return error.AmbiguousAuthoredExit;
    const changed = try std.mem.replaceOwned(u8, a, source, old, new);
    defer a.free(changed);
    return buildSource(changed, true);
}

fn buildSource(input_source: []const u8, early_exit: bool) ![]u8 {
    var input: Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &input, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&registry);
    try @import("sme-selection-compiler").install(&registry);
    try @import("sme-transition-compiler").install(&registry);
    try @import("sme-bus-compiler").install(&registry);
    var result = try registry.buildSource(a, input_source);
    errdefer result.deinit();
    var loaded = try bank.MusicBank.load(a, result.bytes);
    defer loaded.deinit();
    try t.expectEqual(@as(usize, 16), input.reads);
    try t.expectEqual(@as(usize, 16), loaded.tables.sounds.len);
    try t.expectEqual(@as(usize, 4), loaded.tables.states.len);
    try t.expectEqual(@as(usize, 4), loaded.tables.segments.len);
    const explore_exit = try @import("bugu_audio").music.hashName("explore-exit");
    var found_exit = false;
    for (loaded.tables.cues) |cue| if (cue.key.id == explore_exit) {
        try t.expect(!found_exit);
        found_exit = true;
        try t.expectEqual(@as(u64, if (early_exit) 480 else 15360), cue.tick);
        try t.expectEqual(@as(u64, if (early_exit) 12000 else 384000), cue.frame);
    };
    try t.expect(found_exit);
    for (loaded.tables.sounds) |sound| {
        try t.expectEqual(bank.schema.Storage.streaming, sound.storage);
        try t.expectEqual(bank.schema.CodecKind.ogg_opus, loaded.tables.codecs[sound.codec].kind);
        try t.expectEqual(@as(u64, 384000), sound.frames);
    }
    for (loaded.tables.segments) |segment| {
        try t.expectEqual(@as(u32, 4), segment.layers.count);
        try t.expectEqual(@as(u64, 384000), segment.loop_end);
        // Four distinct compiler-resolved sources, not repeated bindings to a
        // smaller arrangement. The compiler verifies their authored hashes.
        const layers = loaded.tables.layers[segment.layers.first..][0..segment.layers.count];
        for (layers, 0..) |layer, index| for (layers[0..index]) |previous| {
            try t.expect(layer.sound != previous.sound);
        };
    }
    for (loaded.tables.transitions) |transition| {
        try t.expectEqual(bank.schema.none, transition.fill);
        try t.expectEqual(.reject, transition.fallback);
    }
    for (loaded.tables.transition_paths) |path| {
        try t.expectEqual(bank.schema.none, path.fill);
        try t.expectEqual(.hard_cut, path.handoff);
    }
    a.free(result.report.storage_decisions);
    return result.bytes;
}
