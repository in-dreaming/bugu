//! TASK-015 integer-only Control mapping. No clock, state graph or GPU ownership.
const std = @import("std");
const trace = @import("sme-trace").schema;
const types = @import("sme-policy-types").acoustic;
pub const version = types.version;
pub const one = types.one;
pub const Input = types.Input;
pub const Missing = types.Missing;
pub const Error = types.Error;
pub const Policy = types.Policy;
pub const Identity = struct { context: u64, parameter: u64, asset_generation: u64 };
pub const Sample = struct { value_q16: i32, source_version: u64, captured_frame: u64 };
pub const Candidates = struct { gpu: ?Sample = null, cpu: ?Sample = null };
pub const Rejection = enum { absent, accepted, zero_version, old_version, regressed_capture, future_capture, stale, superseded };
pub const Source = enum { gpu, cpu, held, neutral };
pub const State = struct {
    identity: Identity,
    policy: Policy,
    created_frame: u64,
    previous: ?trace.Position = null,
    /// Control evaluation frontier, separate from actual source acceptance.
    /// Legacy map-only states leave this absent.
    advanced_frame: ?u64 = null,
    sample: ?Sample = null,
    current_q16: u32,
    ramp_from_q16: u32,
    target_q16: u32,
    ramp_frame: u64,
    ramp_frames: u64 = 0,
    sample_rate: u32 = 0,
    /// Diagnostic fractional allowance at the target anchor, not stored credit.
    rate_remainder: u32 = 0,
    rate_direction: i8 = 0,
};
pub const Result = struct {
    state: State,
    position: trace.Position,
    source: Source,
    gpu: Rejection,
    cpu: Rejection,
    clamped: bool,
    target_q16: u32,
    unquantized_q16: u32,
    value_q16: i32,
    /// Only a newly accepted real source can populate the existing trace schema.
    acoustic: ?trace.Acoustic,
};
fn roundEven(n: u128, d: u128) u128 {
    const q = n / d;
    const r = n % d;
    return q + @intFromBool(r > d - r or (r == d - r and q & 1 == 1));
}
pub fn scalar(value: f64) Error!i32 {
    return trace.scalar(value) catch error.InvalidScalar;
}
fn normalize(policy: Policy, raw: i32) u32 {
    const bounded = std.math.clamp(raw, policy.minimum_q16, policy.maximum_q16);
    const offset: u64 = @intCast(@as(i64, bounded) - policy.minimum_q16);
    const span: u64 = @intCast(@as(i64, policy.maximum_q16) - policy.minimum_q16);
    return @intCast(roundEven(@as(u128, offset) * one, span));
}
fn quantize(value: u32, intervals: u32) u32 {
    const step = roundEven(@as(u128, value) * intervals, one);
    return @intCast(roundEven(step * one, intervals));
}
pub fn init(policy: Policy, identity: Identity, frame: u64) Error!State {
    try policy.validate();
    if (identity.context == 0 or identity.parameter == 0 or identity.asset_generation == 0) return error.InvalidIdentity;
    const neutral = normalize(policy, policy.neutral_q16);
    return .{ .identity = identity, .policy = policy, .created_frame = frame, .current_q16 = neutral, .ramp_from_q16 = neutral, .target_q16 = neutral, .ramp_frame = frame };
}
fn reject(policy: Policy, previous: ?Sample, candidate: ?Sample, frame: u64) Rejection {
    const value = candidate orelse return .absent;
    if (value.source_version == 0) return .zero_version;
    if (previous) |old| {
        if (value.source_version <= old.source_version) return .old_version;
        if (value.captured_frame < old.captured_frame) return .regressed_capture;
    }
    if (value.captured_frame > frame) return .future_capture;
    if (frame - value.captured_frame > policy.stale_frames) return .stale;
    return .accepted;
}
fn rampAt(state: State, frame: u64) u32 {
    if (state.ramp_frames == 0 or frame - state.ramp_frame >= state.ramp_frames) return state.target_q16;
    const delta = @as(i64, state.target_q16) - state.ramp_from_q16;
    const offset: i64 = @intCast(roundEven(@as(u128, @abs(delta)) * (frame - state.ramp_frame), state.ramp_frames));
    return @intCast(@as(i64, state.ramp_from_q16) + if (delta < 0) -offset else offset);
}
/// Both trajectories share one target anchor. Inserting observations cannot
/// discard a fraction when the rounded ramp has not moved yet. Unused allowance
/// never transfers across a retarget or hold; those operations replace the anchor.
fn advance(state: *State, frame: u64, rate: u32, sample_rate: u32) void {
    const wanted = rampAt(state.*, frame);
    const delta = @as(i64, wanted) - state.ramp_from_q16;
    const scaled = @as(u128, frame - state.ramp_frame) * rate;
    const amount: i64 = @intCast(@min(scaled / sample_rate, @abs(delta)));
    state.current_q16 = @intCast(@as(i64, state.ramp_from_q16) + if (delta < 0) -amount else amount);
    state.rate_remainder = if (state.current_q16 == state.target_q16) 0 else @intCast(scaled % sample_rate);
    state.rate_direction = if (state.current_q16 == state.target_q16) 0 else if (state.target_q16 < state.ramp_from_q16) -1 else 1;
}
/// Caller retains the returned state only on success. Candidate failures are
/// explicit outcomes; malformed acceptance/state fails without partial mutation.
/// The policy must be immutable for a state; reinitialize on policy/generation change.
pub fn map(policy: Policy, state: State, sample_rate: u32, position: trace.Position, candidates: Candidates) Error!Result {
    try policy.validate();
    if (!std.meta.eql(policy, state.policy)) return error.InvalidPolicy;
    if (sample_rate < 8000 or sample_rate > 384000 or (state.sample_rate != 0 and state.sample_rate != sample_rate)) return error.InvalidPolicy;
    if (state.identity.context == 0 or state.identity.parameter == 0 or state.identity.asset_generation == 0) return error.InvalidIdentity;
    const frame = position.accepted_control_frame;
    const accepted_frame = if (state.previous) |p| p.accepted_control_frame else state.created_frame;
    const previous_frame = state.advanced_frame orelse accepted_frame;
    if (previous_frame < accepted_frame) return error.InvalidState;
    if (frame < previous_frame) return error.InvalidOrder;
    if (state.previous) |p| if (!trace.before(p, position)) return error.InvalidOrder;
    if (state.current_q16 > one or state.target_q16 > one or state.ramp_from_q16 > one or state.ramp_frame > previous_frame or state.rate_remainder >= sample_rate) return error.InvalidState;
    var gpu = reject(policy, state.sample, candidates.gpu, frame);
    var cpu = reject(policy, state.sample, candidates.cpu, frame);
    var selected: ?Sample = null;
    var source: Source = if (policy.missing == .hold_last and state.previous != null) .held else .neutral;
    if (gpu == .accepted and cpu == .accepted) {
        const g = candidates.gpu.?;
        const c = candidates.cpu.?;
        if (g.source_version == c.source_version and !std.meta.eql(g, c)) return error.ConflictingSourceVersion;
        if (g.source_version >= c.source_version) cpu = .superseded else gpu = .superseded;
    }
    if (gpu == .accepted) {
        selected = candidates.gpu;
        source = .gpu;
    }
    if (cpu == .accepted) {
        selected = candidates.cpu;
        source = .cpu;
    }
    var next = state;
    next.sample_rate = sample_rate;
    var clamped = false;
    if (selected == null and policy.missing == .hold_last) {
        next.ramp_from_q16 = next.current_q16;
        next.target_q16 = next.current_q16;
        next.ramp_frame = frame;
        next.ramp_frames = 0;
        next.rate_remainder = 0;
        next.rate_direction = 0;
    } else {
        var target = normalize(policy, policy.neutral_q16);
        if (selected) |sample| {
            target = normalize(policy, sample.value_q16);
            clamped = sample.value_q16 < policy.minimum_q16 or sample.value_q16 > policy.maximum_q16;
        }
        advance(&next, frame, policy.rate_per_second_q16, sample_rate);
        if (target != state.target_q16) {
            next.ramp_from_q16 = next.current_q16;
            next.target_q16 = target;
            next.ramp_frame = frame;
            next.ramp_frames = if (target > next.current_q16) policy.attack_frames else policy.release_frames;
            next.rate_remainder = 0;
            next.rate_direction = if (target == next.current_q16) 0 else if (target < next.current_q16) -1 else 1;
        }
    }
    if (selected) |sample| next.sample = sample;
    next.previous = position;
    if (next.advanced_frame != null) next.advanced_frame = frame;
    const output: i32 = @intCast(quantize(next.current_q16, policy.quantize_intervals));
    return .{ .state = next, .position = position, .source = source, .gpu = gpu, .cpu = cpu, .clamped = clamped, .target_q16 = next.target_q16, .unquantized_q16 = next.current_q16, .value_q16 = output, .acoustic = if (selected) |sample| .{ .context = state.identity.context, .parameter = state.identity.parameter, .value_q16 = output, .source_version = sample.source_version } else null };
}

/// Age of the retained real sample, not current producer availability. A missing
/// observation can retain a fresh sample identity while having ended its ramp.
pub const Freshness = enum { no_history, fresh, stale };
pub const Progress = struct {
    state: State,
    frame: u64,
    retained_freshness: Freshness,
    retained_source_version: ?u64,
    unquantized_q16: u32,
    value_q16: i32,
};
/// Evaluate already accepted motion without accepting an input or inventing a
/// Position. `previous` and `sample` remain exact; this API has no Acoustic event.
/// Equal-frame calls are idempotent. Later map/advance calls cannot go backward.
/// The last fresh frame is capture + stale_frames (inclusive). Hold freezes its
/// value there; neutral starts a new release at the first stale frame. Expiry is
/// evaluated analytically, so callback partitions cannot move that boundary.
pub fn advanceTo(policy: Policy, state: State, sample_rate: u32, frame: u64) Error!Progress {
    try policy.validate();
    if (!std.meta.eql(policy, state.policy)) return error.InvalidPolicy;
    if (sample_rate < 8000 or sample_rate > 384000 or (state.sample_rate != 0 and state.sample_rate != sample_rate)) return error.InvalidPolicy;
    if (state.identity.context == 0 or state.identity.parameter == 0 or state.identity.asset_generation == 0) return error.InvalidIdentity;
    const accepted_frame = if (state.previous) |p| p.accepted_control_frame else state.created_frame;
    const frontier = state.advanced_frame orelse accepted_frame;
    if (frontier < accepted_frame) return error.InvalidState;
    if (frame < frontier) return error.InvalidOrder;
    if (state.current_q16 > one or state.target_q16 > one or state.ramp_from_q16 > one or state.ramp_frame > frontier or state.rate_remainder >= sample_rate) return error.InvalidState;
    var next = state;
    next.sample_rate = sample_rate;
    var freshness: Freshness = .no_history;
    if (state.sample) |sample| {
        if (sample.source_version == 0 or sample.captured_frame > accepted_frame) return error.InvalidState;
        // Overflow means no representable frame can reach the stale boundary.
        const last_fresh = std.math.add(u64, sample.captured_frame, policy.stale_frames) catch std.math.maxInt(u64);
        freshness = if (frame <= last_fresh) .fresh else .stale;
        if (frame > last_fresh and frontier <= last_fresh) {
            advance(&next, last_fresh, policy.rate_per_second_q16, sample_rate);
            const first_stale = last_fresh + 1; // frame > last_fresh proves this fits.
            const target = if (policy.missing == .hold_last) next.current_q16 else normalize(policy, policy.neutral_q16);
            if (policy.missing == .hold_last or target != next.target_q16) {
                next.ramp_from_q16 = next.current_q16;
                next.target_q16 = target;
                next.ramp_frame = first_stale;
                next.ramp_frames = if (policy.missing == .hold_last) 0 else if (target > next.current_q16) policy.attack_frames else policy.release_frames;
                next.rate_remainder = 0;
                next.rate_direction = if (target == next.current_q16) 0 else if (target < next.current_q16) -1 else 1;
            }
        }
    }
    advance(&next, frame, policy.rate_per_second_q16, sample_rate);
    next.advanced_frame = frame;
    return .{ .state = next, .frame = frame, .retained_freshness = freshness, .retained_source_version = if (state.sample) |sample| sample.source_version else null, .unquantized_q16 = next.current_q16, .value_q16 = @intCast(quantize(next.current_q16, policy.quantize_intervals)) };
}
