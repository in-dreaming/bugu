//! V1 initial-state-only scene content admission. Never binds an offline route.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
pub fn validateConfig(config: anytype) !void {
    if (config.kind != .authoring or config.control_driver != .integrated or config.quantum_frames != 256 or
        config.streaming_reservation != .release_profile or config.policy_support != .disabled or
        config.snapshot_profile != .resident_v1 or config.sfx_generation_custody != .untracked or
        config.streamed_fill_mode != .full_span or config.preview_seek != null or config.boundary_stop != null or
        config.layer_gain.bindings.len != 0 or config.crossfade.bindings.len != 4) return error.UnsupportedCapability;
    for (config.crossfade.bindings) |binding| if (binding.curve != .linear) return error.UnsupportedCapability;
}
pub fn validateBank(value: anytype, config: anytype) !void {
    try validateConfig(config);
    if (value.loaded.bus_graph != null or value.layer_owner != null) return error.UnsupportedCapability;
    const t = value.loaded.tables;
    if (value.sources.len != 16 or t.sounds.len != 16 or
        t.layers.len != 16 or t.segments.len != 4 or
        t.states.len != 4 or t.themes.len != 1 or t.transitions.len != 4 or t.transition_paths.len != 4 or
        t.selectors.len != 4 or t.candidates.len != 4 or t.contexts.len != 0 or t.parameters.len != 0 or
        t.logic.len != 0 or t.instructions.len != 0) return error.UnsupportedCapability;
    if (t.fills.len > 1 or t.fill_steps.len != 0 or t.stingers.len != 0 or t.stinger_policies.len != 0 or
        t.curves.len != 0 or t.sidechains.len != 0 or t.acoustic_profiles.len != 0) return error.UnsupportedCapability;
    for (t.fills) |fill| if (fill.steps.count != 0) return error.UnsupportedCapability;
    var state_segments: [4]u32 = undefined;
    var seen_segments: u8 = 0;
    var seen_selectors: u8 = 0;
    for (t.states, 0..) |state, i| {
        if (state.selector >= 4) return error.UnsupportedCapability;
        const selector_bit = @as(u8, 1) << @as(u3, @intCast(state.selector));
        if (seen_selectors & selector_bit != 0) return error.UnsupportedCapability;
        seen_selectors |= selector_bit;
        const selector = t.selectors[state.selector];
        if (selector.kind != .fixed or selector.candidates.count != 1 or selector.candidates.first >= 4 or
            selector.fallback_segment != s.none or selector.no_repeat_window != 0 or selector.history_capacity != 0 or
            selector.exhaustion != .reject) return error.UnsupportedCapability;
        const candidate = t.candidates[selector.candidates.first];
        if (candidate.condition != s.none or candidate.segment >= 4) return error.UnsupportedCapability;
        const bit = @as(u8, 1) << @as(u3, @intCast(candidate.segment));
        if (seen_segments & bit != 0) return error.UnsupportedCapability;
        seen_segments |= bit;
        state_segments[i] = candidate.segment;
    }
    // Static authored attenuation only. Existing group preparation applies
    // each layer gain; live automation and amplification remain excluded.
    // Other owned-stream profiles retain their unity-only admission.
    var seen_sounds: u16 = 0;
    var layer_end: usize = 0;
    for (t.segments, 0..) |segment, i| {
        const count = segment.layers.count;
        if (segment.storage != .streaming or segment.layers.first != layer_end or
            count != 4 or
            layer_end > t.layers.len or count > t.layers.len - layer_end or
            segment.fallback_segment != s.none or segment.pickup_ticks != 0 or segment.emergency != 0) return error.UnsupportedCapability;
        for (t.layers[segment.layers.first..][0..count]) |layer| {
            if (layer.segment != i or layer.sound >= 16 or layer.required != 1 or layer.source_start != 0 or
                !std.math.isFinite(layer.gain_db) or layer.gain_db < -60 or layer.gain_db > 0 or
                @floor(layer.gain_db) != layer.gain_db or layer.gain_curve != s.none) return error.UnsupportedCapability;
            const bit = @as(u16, 1) << @as(u4, @intCast(layer.sound));
            if (seen_sounds & bit != 0) return error.UnsupportedCapability;
            seen_sounds |= bit;
        }
        layer_end += count;
    }
    if (layer_end != t.layers.len) return error.UnsupportedCapability;
    for (t.sounds) |sound| if (sound.storage != .streaming) return error.UnsupportedCapability;
    const initial = value.loaded.metadata.initial_state;
    if (initial >= 4 or t.transitions[0].from != initial or t.themes[0].initial_segment != state_segments[initial]) return error.UnsupportedCapability;
    try config.crossfade.validateTables(t);
    var seen_from: u8 = 0;
    var seen_to: u8 = 0;
    for (t.transitions, 0..) |rule, i| {
        if (rule.from >= 4 or rule.to >= 4 or rule.from == rule.to or rule.condition != s.none or
            rule.key.id != config.crossfade.bindings[i].transition_id or rule.selector != t.states[rule.to].selector or
            rule.fill != s.none or rule.fallback != .reject or rule.fallback_segment != s.none or
            rule.overlap_frames != 6000 or rule.paths.first != i or rule.paths.count != 1) return error.UnsupportedCapability;
        const from_bit = @as(u8, 1) << @as(u3, @intCast(rule.from));
        const to_bit = @as(u8, 1) << @as(u3, @intCast(rule.to));
        if (seen_from & from_bit != 0 or seen_to & to_bit != 0 or rule.to != t.transitions[(i + 1) % 4].from) return error.UnsupportedCapability;
        seen_from |= from_bit;
        seen_to |= to_bit;
        const path = t.transition_paths[i];
        if (path.transition != i or path.handoff != .continuous or path.fill != s.none or
            t.cues[path.source_exit].segment != state_segments[rule.from] or t.cues[path.target_entry].segment != state_segments[rule.to]) return error.UnsupportedCapability;
        const layout = try bank.transition_validation.boundedDirectTailLayout(t, path, t.platforms[value.loaded.metadata.profile]);
        if (layout.crosses_loop or layout.fade_frames != 6000) return error.UnsupportedCapability;
    }
}
