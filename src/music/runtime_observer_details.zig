//! Independent Control-owned debug values. Not an observer-v1/wire extension,
//! replay input, global fence, or ownership lease. Float fields carry IEEE bits.
const observer = @import("runtime_observer.zig");
const trace = @import("sme-trace");
pub const version: u16 = 3;
pub const current_target_capacity = 192;
pub const layer_route_capacity = 16;
pub const selector_capacity = 128;
pub const selector_history_capacity = 64;
pub const group_capacity = 64;
pub const layer_capacity = 16;
pub const bus_capacity = 32;
pub const stream_capacity = 48;
pub const generation_capacity = 66;
pub const Availability = enum(u8) { unavailable, available, partial };
pub const Section = struct { availability: Availability = .unavailable, count: u16 = 0, unavailable_count: u16 = 0 };
pub const Transport = struct {
    frame: u64,
    generation: u64,
    transport_epoch: u64,
    device_epoch: u64,
    tick: u64,
    bar: i64,
    beat: u8,
    subdivision: u64,
    loop_epoch: u64,
    paused: bool,
    meter_numerator: u8,
    meter_denominator: u8,
    // Exact authored span, not a fabricated instantaneous BPM for ramps.
    tempo_start_tick: u64,
    tempo_end_tick: u64,
    start_milli_bpm: u32,
    end_milli_bpm: u32,
    curve: u8,
    // First authored cue exactly at this tick; not an executed cue receipt.
    cue_at_tick: ?u64,
};
pub const Layer = struct {
    state: u8,
    gain_bits: u32,
    stream_generation: u64,
    last_change_frame: u64,
    sample_reads: u64,
    route_bound_bits: u64,
    detector_dependency: bool,
    automation_generation: u64,
    automation_revision: u64,
    automation_elapsed: u64,
    automation_next_span: u32,
    automation_gain_upper_bound_bits: u32,
    automation_suspended: bool,
};
pub const Group = struct {
    index: u16,
    incarnation: u64,
    generation: u64,
    source_incarnation: u64,
    graph_generation: u64,
    frame: u64,
    mutation_epoch: u64,
    transport_epoch: u64,
    cursor: u64,
    loop_epoch: u64,
    paused: bool,
    state: u8,
    gain_bits: u32,
    bus_gain_bits: u32,
    virtualized: u64,
    realized: u64,
    dropped: u64,
    stolen: u64,
    layer_count: u16,
    layers: [layer_capacity]?Layer = @splat(null),
};
pub const Meter = struct {
    start_frame: u64,
    end_frame: u64,
    valid_frames: u32,
    window_frames: u32,
    partial: bool,
    peak_bits: u32,
    rms_bits: u32,
    pub fn copy(value: anytype) Meter {
        return .{ .start_frame = value.start_frame, .end_frame = value.end_frame, .valid_frames = value.valid_frames, .window_frames = value.window_frames, .partial = value.partial, .peak_bits = @bitCast(value.peak), .rms_bits = @bitCast(value.rms) };
    }
};
pub const Detector = struct { rms_bits: u32, peak_bits: u32, envelope_bits: u32, invalid_samples: u64, partial: Meter, completed: Meter, applied_gain_bits: u32, combined_reduction_db_bits: u32 };
pub const Bus = struct {
    graph_index: u16,
    graph_incarnation: u64,
    runtime_generation: u64,
    bus_id: u32,
    frame: u64,
    origin: u64,
    graph_rendered_frames: u64,
    invalid_samples: u64,
    input_latency: u32,
    output_latency: u32,
    partial: Meter,
    completed: Meter,
    automation_db_bits: u32,
    detector: ?Detector,
    skipped_windows: u64,
    skipped_compressor_windows: u64,
    skipped_detector_windows: u64,
};
pub const Stream = struct { position: trace.schema.Position, observation: trace.schema.readiness.Observation };
pub const Generation = struct {
    index: u8,
    incarnation: u64,
    generation: u64,
    build_id: u64,
    content_hash: [32]u8,
    active: bool,
    candidate: bool,
    control_plan_leases: u64,
    borrowed_resident_pcm: u64,
    prepared_music_groups: u64,
    snapshot_slots: u64,
    play_envelopes: u64,
    borrowed_acquisition_open: bool,
    retained_bytes: u64,
    coverage: u8,
};
/// Actual Control selector state. History is oldest to newest stable segment IDs.
pub const Selector = struct {
    stable_id: u64,
    kind: u8,
    capacity: u16,
    candidate_count: u16,
    epoch: u64,
    revision: u64,
    sequence_cursor: u32,
    history_len: u16,
    history: [selector_history_capacity]?u64 = @splat(null),
    generation: u64,
    transport_epoch: u64,
    control_tick: u64,
};
pub const TargetKind = enum(u8) { send_gain, lowpass_hz };
/// Raw graph scalar state, NOT effective audible gain or per-group automation.
/// Send current excludes route_gain; cutoff current excludes the wet/bypass mix.
pub const CurrentTarget = struct {
    graph_context: u64,
    graph_index: u16,
    graph_incarnation: u64,
    runtime_generation: u64,
    request_token: u64,
    frame: u64,
    kind: TargetKind,
    target_id: u32,
    source_bus: u32,
    destination_bus: ?u32,
    raw_current_bits: u32,
    route_gain_bits: ?u32,
    wet_bits: ?u32,
};
/// Configured M3 immutable ingress-lane ownership matched to an acquired Group.
/// This is NOT evidence that its route command executed, nor a complete map of
/// ordinary non-M3 group routing. No configured M3 lanes is unavailable.
pub const LayerRoute = struct {
    graph_context: u64,
    graph_index: u16,
    graph_incarnation: u64,
    runtime_generation: u64,
    group_index: u16,
    group_incarnation: u64,
    group_observed_frame: u64,
    source_incarnation: u64,
    layer: u16,
    bus_id: u32,
    route_index: u16,
    route_incarnation: u64,
};
pub const Details = struct {
    version: u16 = version,
    runtime_state: u8 = 0,
    context: u64 = 0,
    control_tick: u64 = 0,
    sampled_render_frame: u64 = 0,
    // No sequence association exists until a separate publisher supplies one.
    fenced_snapshot: bool = false,
    transport: ?Transport = null,
    groups: Section = .{},
    group_values: [group_capacity]?Group = @splat(null),
    buses: Section = .{},
    bus_values: [bus_capacity]?Bus = @splat(null),
    // Cached actual accepted readiness inputs; never a fresh measurement.
    streams: Section = .{},
    stream_values: [stream_capacity]?Stream = @splat(null),
    current_targets: Section = .{},
    target_values: [current_target_capacity]?CurrentTarget = @splat(null),
    layer_routes: Section = .{},
    layer_route_values: [layer_route_capacity]?LayerRoute = @splat(null),
    selectors: Section = .{},
    selector_values: [selector_capacity]?Selector = @splat(null),
    generations: Section = .{},
    generation_values: [generation_capacity]?Generation = @splat(null),
};
comptime {
    @setEvalBranchQuota(100_000);
    observer.requireOwnedValue(Details);
}

/// Paired with one unchanged observer Frame, never a late snapshot lookup.
pub const SampleState = enum(u8) { sampled, owner_busy, not_sampled };
pub const Publication = struct {
    version: u16 = version,
    subscription: observer.Handle,
    sequence: u64,
    sample_state: SampleState,
};
