//! Small authored transition graph over the frozen original LongMedia producer.
//! No PCM, readiness, worker results or render gates are fabricated here.
const std = @import("std");
const s = @import("sme-bank").schema;
const tempo = @import("sme-tempo");
const media_fixture = @import("sme-planner-media-fixture");
pub const Graph = struct {
    allocator: std.mem.Allocator,
    tempo: tempo.Compiled,
    media: s.Tables,
    segments: [3]s.Segment = undefined,
    layers: [3]s.Layer = undefined,
    cues: [4]s.Cue = .{
        .{ .key = .{ .id = 200 }, .segment = 0, .kind = .exit, .tick = 80, .frame = 200 },
        .{ .key = .{ .id = 201 }, .segment = 1, .kind = .entry },
        .{ .key = .{ .id = 202 }, .segment = 1, .kind = .exit, .tick = 50, .frame = 125 },
        .{ .key = .{ .id = 203 }, .segment = 2, .kind = .entry },
    },
    pub fn create(allocator: std.mem.Allocator, media: s.Tables) !*Graph {
        const self = try allocator.create(Graph);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .tempo = try tempo.compile(allocator, .{ .header = .{ .key = .{ .id = 90 }, .ppq = 9600 }, .regions = &.{.{ .start_tick = 0, .end_tick = media_fixture.ticks_120_bpm_ppq_9600 }} }, .{}),
            .media = media,
        };
        for (&self.segments, 0..) |*segment, i| segment.* = .{ .key = .{ .id = 100 + i }, .frames = media_fixture.frames, .layers = .{ .first = @intCast(i), .count = 1 }, .storage = .streaming };
        for (&self.layers, 0..) |*layer, i| layer.* = .{ .key = .{ .id = 110 + i }, .segment = @intCast(i), .sound = 0 };
        return self;
    }
    pub fn destroy(self: *Graph) void {
        self.tempo.deinit();
        self.allocator.destroy(self);
    }
    pub fn tables(self: *Graph) s.Tables {
        var result = self.tempo.tables;
        result.sounds = self.media.sounds;
        result.codecs = self.media.codecs;
        result.chunks = self.media.chunks;
        result.seeks = self.media.seeks;
        result.blob = self.media.blob;
        result.segments = &self.segments;
        result.layers = &self.layers;
        result.cues = &self.cues;
        result.states = &.{ .{ .key = .{ .id = 10 } }, .{ .key = .{ .id = 11 } } };
        result.selectors = &.{.{ .key = .{ .id = 20 }, .candidates = .{ .count = 1 }, .history_capacity = 1 }};
        result.candidates = &.{.{ .segment = 2 }};
        result.transitions = &.{.{ .key = .{ .id = 30 }, .from = 0, .to = 1, .source_exit = 0, .target_entry = 3, .fill = 0, .sync = .next_cue, .paths = .{ .count = 2 } }};
        result.transition_paths = &.{
            .{ .key = .{ .id = 300 }, .source_exit = 0, .target_entry = 3, .fill = 0, .authored_rank = 7 },
            .{ .key = .{ .id = 301 }, .source_exit = 0, .target_entry = 3, .fill = 0, .authored_rank = 8 },
        };
        result.fills = &.{.{ .key = .{ .id = 400 }, .source_exit = 0, .target_entry = 3, .steps = .{ .count = 1 } }};
        result.fill_steps = &.{.{ .segment = 1, .entry = 1, .exit = 2 }};
        return result;
    }
};
