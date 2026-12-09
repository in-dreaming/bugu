//! Bounded shared authored-map admission. Facts are observations, not an
//! admission token; every consumer validates its own loaded bank again.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const clock = @import("sme-clock");

pub const ConfigV1 = struct {
    max_regions: u32 = 8,
    max_source_frames: u64 = 384_000,
    pub fn validate(self: ConfigV1) !void {
        if (self.max_regions == 0 or self.max_regions > 8 or self.max_source_frames == 0 or self.max_source_frames > 384_000) return error.UnsupportedCapability;
    }
};
pub const Facts = struct {
    tempo_id: u64,
    loop_ticks: u64,
    loop_frames: u64,
    region_count: u32,
    final_region_start_tick: u64,
    final_milli_bpm: u32,
};

fn groups(tables: s.Tables, range: s.Range) !void {
    if (range.first > tables.beat_groups.len or range.count > tables.beat_groups.len - range.first or
        !std.mem.eql(u8, tables.beat_groups[range.first..][0..range.count], &.{ 1, 1, 1, 1 })) return error.UnsupportedCapability;
}

pub fn validate(tables: s.Tables, config: ConfigV1) !Facts {
    try config.validate();
    if (tables.tempos.len != 1 or tables.platforms.len != 1 or tables.tempo_spans.len == 0 or tables.tempo_spans.len > config.max_regions or
        tables.tempo_meters.len != 1 or tables.anchors.len != 0 or tables.tempo_tick_frames.len != 0) return error.UnsupportedCapability;
    const tempo = tables.tempos[0];
    if (tempo.key.id == 0 or tempo.ppq != 960 or tempo.pickup_ticks != 0 or tempo.beat_unit != .quarter_note or
        tempo.ramp_domain != .seconds or tempo.rounding != .nearest_ties_even or tempo.spans.first != 0 or tempo.spans.count != tables.tempo_spans.len or
        tempo.meters.first != 0 or tempo.meters.count != 1 or tempo.anchors.count != 0 or tempo.loop_present != 1 or tempo.loop_start_tick != 0 or
        tempo.total_ticks == 0 or tempo.total_ticks % 3840 != 0 or tempo.loop_end_tick != tempo.total_ticks or
        tempo.total_frames == 0 or tempo.total_frames > config.max_source_frames) return error.UnsupportedCapability;
    const meter = tables.tempo_meters[0];
    if (meter.tick != 0 or meter.numerator != 4 or meter.denominator != 4) return error.UnsupportedCapability;
    try groups(tables, meter.groups);
    // Map performs the existing full tempo table/query/grid validation. Cue
    // ranges belong to individual segments, not one globally sorted cue list.
    const map = try clock.Map.init(tables, 0, &.{}, tables.platforms[0]);
    if (tempo.queries.first != 0 or tempo.queries.count != tables.tempo_queries.len or map.queries.len != map.spans.len) return error.UnsupportedCapability;
    var next_tick: u64 = 0;
    for (map.spans, map.queries, 0..) |span, query, index| {
        // Structural bank validation alone cannot authenticate a BPM label.
        // Match the real rational query to the declared constant slope, and
        // preserve exact (not rounded-per-region) cumulative origin. Wide
        // products are bounded by eight 256-bit query records, not tick count.
        if (query.kind != .rational or query.start_tick != span.start_tick or query.end_tick != span.end_tick or
            @as(u512, query.step_numerator) * span.start_milli_bpm != @as(u512, 3_000_000) * query.denominator) return error.InvalidTempo;
        if (index == 0) {
            if (query.origin_numerator != 0) return error.InvalidTempo;
        } else {
            const prior = map.queries[index - 1];
            const end_numerator = @as(u1024, prior.origin_numerator) + @as(u1024, prior.end_tick - prior.start_tick) * prior.step_numerator;
            if (@as(u1024, query.origin_numerator) * prior.denominator != end_numerator * query.denominator) return error.InvalidTempo;
        }
        if (span.start_tick != next_tick or span.end_tick <= span.start_tick or span.start_tick % 3840 != 0 or span.end_tick % 3840 != 0 or
            span.curve != .constant or span.start_milli_bpm != span.end_milli_bpm or span.start_milli_bpm < 1000 or span.start_milli_bpm > 1_000_000 or
            span.numerator != 4 or span.denominator != 4) return error.UnsupportedCapability;
        try groups(tables, span.groups);
        if (span.start_frame != try map.frameAtTick(span.start_tick) or span.end_frame != try map.frameAtTick(span.end_tick)) return error.InvalidTempo;
        next_tick = span.end_tick;
    }
    if (next_tick != tempo.total_ticks or map.spans[0].start_milli_bpm != map.spans[map.spans.len - 1].end_milli_bpm or
        try map.frameAtTick(0) != 0 or try map.frameAtTick(tempo.loop_end_tick) != tempo.total_frames) return error.InvalidTempo;
    for (map.queries) |query| if (query.kind != .rational) return error.UnsupportedCapability;
    for (tables.segments) |segment| if (segment.tempo != 0) return error.UnsupportedCapability;
    const last = map.spans[map.spans.len - 1];
    return .{ .tempo_id = tempo.key.id, .loop_ticks = tempo.loop_end_tick, .loop_frames = tempo.total_frames, .region_count = @intCast(map.spans.len), .final_region_start_tick = last.start_tick, .final_milli_bpm = last.start_milli_bpm };
}

pub fn validateExit(tables: s.Tables, config: ConfigV1, segment_index: u32, cue_index: u32, fade_ticks: u64, overlap_frames: u64) !void {
    const facts = try validate(tables, config);
    if (segment_index >= tables.segments.len or cue_index >= tables.cues.len or fade_ticks == 0 or overlap_frames != 6000) return error.UnsupportedCapability;
    const cue = tables.cues[cue_index];
    if (cue.segment != segment_index or cue.kind != .exit or cue.tick <= facts.final_region_start_tick or cue.tick >= facts.loop_ticks or cue.tail_frames != 6000) return error.UnsupportedCapability;
    const end_tick = try std.math.add(u64, cue.tick, fade_ticks);
    if (end_tick > facts.loop_ticks) return error.UnsupportedCapability;
    const map = try clock.Map.init(tables, 0, &.{}, tables.platforms[0]);
    if (cue.frame != try map.frameAtTick(cue.tick)) return error.InvalidTempo;
    const end = try map.frameAtTick(end_tick);
    if (end < cue.frame or end - cue.frame != overlap_frames or facts.loop_frames - cue.frame < overlap_frames) return error.UnsupportedCapability;
}

/// A query over independently admitted tables, never a descriptor-supplied frame.
pub fn frameAtTick(tables: s.Tables, config: ConfigV1, tick: u64) !u64 {
    _ = try validate(tables, config);
    const map = try clock.Map.init(tables, 0, &.{}, tables.platforms[0]);
    return map.frameAtTick(tick);
}
