//! Bounded Control consumer of the owned bank policy and actual raw observations.
//! No GPU calls, plan IDs, request credits, Director mutation or renderer work.
const std = @import("std");
const recording = @import("sme-trace");
const trace = recording.schema;
const raw = trace.acoustic_observation;
const mapping = @import("sme-acoustic-mapping");
const adapter = @import("sme-bank").music_policy_adapter;
pub const max_inputs = 3;
pub const Identity = struct { context: u64, asset_generation: u64, transport_epoch: u64, device_epoch: u64, profile: u64 };
pub const Entry = struct { parameter: u64, input: raw.Input, policy: mapping.Policy, state: mapping.State };
pub const Output = struct { parameter: u64, input: raw.Input, value_q16: i32, retained_source_version: ?u64, retained_freshness: mapping.Freshness };
pub const Outputs = struct { values: [max_inputs]Output = undefined, count: u8 = 0 };
pub const Outcome = struct { mapped: mapping.Result, gpu_status: raw.Status, cpu_status: raw.Status, recording_complete: bool };
fn inputKind(input: adapter.types.acoustic.Input) raw.Input {
    return switch (input) {
        .openness => .openness,
        .room => .room,
        .path => .path,
    };
}
fn candidate(lane: raw.Lane) ?mapping.Sample {
    if (lane.status != .ready) return null;
    return .{ .value_q16 = lane.value_q16.?, .captured_frame = lane.captured_frame.?, .source_version = lane.source_version.? };
}
pub const Runtime = struct {
    identity: Identity,
    sample_rate: u32,
    entries: [max_inputs]Entry = undefined,
    count: u8 = 0,
    previous_observation: ?trace.Position = null,
    frontier: u64,
    recording_complete: bool = true,
    /// Copies validated numeric policies. The active profile is an explicit owner
    /// choice, never inferred from the first bank table or a raw producer value.
    pub fn init(owned: *const adapter.Owned, identity: Identity, frame: u64) !Runtime {
        if (identity.context == 0 or identity.asset_generation == 0 or identity.transport_epoch == 0 or identity.device_epoch == 0 or identity.profile == 0) return error.InvalidIdentity;
        if (identity.asset_generation != owned.generation) return error.StaleGeneration;
        if (owned.sample_rate != @import("sme-bank").schema.sample_rate) return error.InvalidSampleRate;
        var result: Runtime = .{ .identity = identity, .sample_rate = owned.sample_rate, .frontier = frame };
        for (owned.acoustics) |entry| {
            if (entry.profile_id != identity.profile) continue;
            if (result.count == max_inputs) return error.InvalidPolicy;
            const kind = inputKind(entry.input);
            for (result.entries[0..result.count]) |prior| if (prior.parameter == entry.parameter_id or prior.input == kind) return error.InvalidPolicy;
            result.entries[result.count] = .{ .parameter = entry.parameter_id, .input = kind, .policy = entry.policy, .state = try mapping.init(entry.policy, .{ .context = identity.context, .parameter = entry.parameter_id, .asset_generation = identity.asset_generation }, frame) };
            result.count += 1;
        }
        if (result.count == 0) return error.UnknownProfile;
        return result;
    }
    /// Actual observation acceptance. Advance first to its real accepted frame,
    /// then apply explicit missing/failure semantics to that mapped value. Every
    /// source rejection stays visible in Outcome; missing never refreshes history.
    /// Errors leave all inputs and the observation frontier unchanged.
    pub fn observeAcoustic(self: *Runtime, position: trace.Position, observation: raw.Observation) !Outcome {
        try observation.validateAt(position.accepted_control_frame);
        const id = self.identity;
        if (observation.context != id.context or observation.asset_generation != id.asset_generation or observation.transport_epoch != id.transport_epoch or observation.device_epoch != id.device_epoch or observation.profile != id.profile) return error.StaleIdentity;
        if (position.accepted_control_frame < self.frontier) return error.InvalidOrder;
        if (self.previous_observation) |previous| if (!trace.before(previous, position)) return error.InvalidOrder;
        var index: ?usize = null;
        for (self.entries[0..self.count], 0..) |entry, i| if (entry.parameter == observation.parameter and entry.input == observation.input) {
            index = i;
            break;
        };
        const selected = index orelse return error.UnknownInput;
        var next = self.*;
        _ = try next.advance(position.accepted_control_frame);
        const entry = &next.entries[selected];
        const result = try mapping.map(entry.policy, entry.state, next.sample_rate, position, .{ .gpu = candidate(observation.gpu), .cpu = candidate(observation.cpu) });
        entry.state = result.state;
        next.previous_observation = position;
        next.recording_complete = next.recording_complete and !observation.hasLoss();
        self.* = next;
        return .{ .mapped = result, .gpu_status = observation.gpu.status, .cpu_status = observation.cpu.status, .recording_complete = next.recording_complete };
    }
    /// No raw observation is manufactured for a Control callback. Output values
    /// are proposed parameter values; only the shared owner may lower real work.
    pub fn advance(self: *Runtime, frame: u64) !Outputs {
        if (frame < self.frontier) return error.InvalidOrder;
        var next = self.*;
        var outputs: Outputs = .{};
        for (next.entries[0..next.count]) |*entry| {
            const progress = try mapping.advanceTo(entry.policy, entry.state, self.sample_rate, frame);
            entry.state = progress.state;
            outputs.values[outputs.count] = .{ .parameter = entry.parameter, .input = entry.input, .value_q16 = progress.value_q16, .retained_source_version = progress.retained_source_version, .retained_freshness = progress.retained_freshness };
            outputs.count += 1;
        }
        next.frontier = frame;
        self.* = next;
        return outputs;
    }
    /// Decode the actual canonical raw payload then use the live observation
    /// path. No mapped-output inversion, GPU provider or expected result is used.
    pub fn replayEncoded(self: *Runtime, position: trace.Position, bytes: []const u8) !Outcome {
        var decoder: recording.codec.Decoder = .{ .bytes = bytes };
        const observation = try decoder.get(raw.Observation);
        try decoder.finish();
        try observation.validateAt(position.accepted_control_frame);
        if (observation.hasLoss()) return error.IncompleteTrace;
        return self.observeAcoustic(position, observation);
    }
    pub fn verifyReplayComplete(self: *const Runtime) !void {
        if (!self.recording_complete) return error.IncompleteTrace;
    }
};
