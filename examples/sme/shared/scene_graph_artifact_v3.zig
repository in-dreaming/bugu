//! Explicit, artifact-only V3 policy, script and source-binding protocol.
//! No runtime admission, playback, IO, project history or media provenance.
//! Graph validity is structural: callers must validate the current source and
//! fixed timing profile independently, then supply its fresh exact-byte digest.
const std = @import("std");
const core = @import("sme-scene-graph-v3");

pub const cue_timing = core.cue_timing;
pub const constant_tempo = @import("sme-scene-constant-tempo-v1");
pub const cue_profile = "bounded-directed-cue-exit/v1";
pub const cue_generator = "bugu.sme.graph-cue-preview/v1";
pub const Digest = [32]u8;
pub const policy_schema = "bugu.sme.scene-author/v3";
pub const profile = "bounded-directed-scene/v1";
pub const generator = "bugu.sme.graph-preview/v1";
pub const default_route = "lowest-edge-id/v1";
pub const script_schema = "bugu.sme.scene-graph-script/v1";
pub const provenance_schema = "bugu.sme.graph-preview-provenance/v1";
pub const binding_domain = "BUGU-SME-GRAPH-PREVIEW-V1";
pub const max_policy_bytes: usize = 16 * 1024;
pub const max_script_bytes: usize = 16 * 1024;
pub const max_provenance_bytes: usize = 16 * 1024;
pub const max_actions: usize = core.max_route_hops + 2;
pub const max_frames: u64 = 1_048_576;
pub const quantum_frames: u64 = 256;
pub const sample_rate: u32 = 48_000;
pub const segment_frames: u64 = 384_000;
pub const loop_start: u64 = 0;
pub const loop_end: u64 = segment_frames;
pub const entry_frame: u64 = 0;
pub const exit_frame: u64 = 96_000;
pub const fade_frames: u64 = 6_000;
pub const canonical_policy = "{\"schema\":\"" ++ policy_schema ++ "\",\"profile\":\"" ++ profile ++ "\",\"generator\":\"" ++ generator ++ "\",\"default_route\":\"" ++ default_route ++ "\"}";

pub const canonical_cue_policy = "{\"schema\":\"" ++ policy_schema ++ "\",\"profile\":\"" ++ cue_profile ++ "\",\"generator\":\"" ++ cue_generator ++ "\",\"default_route\":\"" ++ default_route ++ "\"}";

/// SHA-256 of every input byte, without normalization, BOM stripping or newline
/// removal. Digests in the binding protocol are these raw 32 bytes, not hex text.
pub fn exactBytesHash(bytes: []const u8) Digest {
    var result: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}

fn parseJson(allocator: std.mem.Allocator, bytes: []const u8, cap: usize) !std.json.Parsed(std.json.Value) {
    if (bytes.len == 0 or bytes.len > cap) return error.ByteBudgetExceeded;
    return std.json.parseFromSlice(std.json.Value, allocator, bytes, .{
        .duplicate_field_behavior = .@"error",
        .allocate = .alloc_always,
        .parse_numbers = false,
    });
}
fn fields(value: std.json.Value, allowed: []const []const u8) !void {
    if (value != .object) return error.ObjectRequired;
    var it = value.object.iterator();
    while (it.next()) |item| {
        var known = false;
        for (allowed) |name| if (std.mem.eql(u8, name, item.key_ptr.*)) {
            known = true;
            break;
        };
        if (!known) return error.UnknownField;
    }
    for (allowed) |name| if (!value.object.contains(name)) return error.MissingField;
}
fn get(value: std.json.Value, name: []const u8) std.json.Value {
    return value.object.get(name).?;
}
fn string(value: std.json.Value) ![]const u8 {
    if (value != .string) return error.StringRequired;
    return value.string;
}
fn expectString(value: std.json.Value, expected: []const u8) !void {
    if (!std.mem.eql(u8, try string(value), expected)) return error.UnsupportedVersion;
}
fn unsigned(comptime T: type, value: std.json.Value) !T {
    // No coercion of string-numbers, floats, exponents, signs, null or booleans.
    if (value != .number_string) return error.UnsignedIntegerRequired;
    const bytes = value.number_string;
    if (bytes.len == 0) return error.UnsignedIntegerRequired;
    for (bytes) |c| if (c < '0' or c > '9') return error.UnsignedIntegerRequired;
    return std.fmt.parseInt(T, bytes, 10) catch return error.UnsignedIntegerRequired;
}
fn boolean(value: std.json.Value) !bool {
    if (value != .bool) return error.BooleanRequired;
    return value.bool;
}
fn hex(value: std.json.Value, comptime len: usize) ![len]u8 {
    const bytes = try string(value);
    if (bytes.len != len) return error.InvalidHex;
    for (bytes) |c| if (!(c >= '0' and c <= '9') and !(c >= 'a' and c <= 'f')) return error.InvalidHex;
    return bytes[0..len].*;
}
fn id(value: std.json.Value) !u64 {
    const bytes = try hex(value, 16);
    const result = std.fmt.parseInt(u64, &bytes, 16) catch return error.InvalidHex;
    if (result == 0) return error.ZeroId;
    return result;
}
fn digest(value: std.json.Value) !Digest {
    const bytes = try hex(value, 64);
    var result: Digest = undefined;
    _ = try std.fmt.hexToBytes(&result, &bytes);
    return result;
}
fn validatePolicyBytes(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var parsed = try parseJson(allocator, bytes, max_policy_bytes);
    defer parsed.deinit();
    const value = parsed.value;
    try fields(value, &.{ "schema", "profile", "generator", "default_route" });
    try expectString(get(value, "schema"), policy_schema);
    try expectString(get(value, "profile"), profile);
    try expectString(get(value, "generator"), generator);
    try expectString(get(value, "default_route"), default_route);
}

const PolicyMode = struct { cue: bool = false, bpm: ?u32 = null, fixed_meter: bool = false };
fn supportedPolicyMode(allocator: std.mem.Allocator, bytes: []const u8) !PolicyMode {
    var parsed = try parseJson(allocator, bytes, max_policy_bytes);
    defer parsed.deinit();
    const value = parsed.value;
    if (value == .object) if (value.object.get("profile")) |selected| {
        if (selected == .string and std.mem.eql(u8, selected.string, constant_tempo.fixed_meter_profile)) {
            try fields(value, &.{ "schema", "profile", "generator", "default_route", "bpm", "bpm_unit", "meter_numerator", "meter_denominator", "beat_groups" });
            try expectString(get(value, "schema"), policy_schema);
            try expectString(get(value, "generator"), constant_tempo.fixed_meter_generator);
            try expectString(get(value, "default_route"), default_route);
            try expectString(get(value, "bpm_unit"), "quarter");
            if (try unsigned(u32, get(value, "bpm")) != 120 or try unsigned(u32, get(value, "meter_numerator")) != 6 or try unsigned(u32, get(value, "meter_denominator")) != 8) return error.InvalidFixedMeterFacts;
            const groups = get(value, "beat_groups");
            if (groups != .array or groups.array.items.len != 2) return error.InvalidFixedMeterFacts;
            for (groups.array.items) |group| if (try unsigned(u8, group) != 3) return error.InvalidFixedMeterFacts;
            return .{ .fixed_meter = true };
        }
        if (selected == .string and std.mem.eql(u8, selected.string, constant_tempo.profile)) {
            try fields(value, &.{ "schema", "profile", "generator", "default_route", "bpm" });
            try expectString(get(value, "schema"), policy_schema);
            try expectString(get(value, "generator"), constant_tempo.generator);
            try expectString(get(value, "default_route"), default_route);
            const bpm = try unsigned(u32, get(value, "bpm"));
            try constant_tempo.validateBpm(bpm);
            return .{ .bpm = bpm };
        }
    };
    try fields(value, &.{ "schema", "profile", "generator", "default_route" });
    try expectString(get(value, "schema"), policy_schema);
    try expectString(get(value, "default_route"), default_route);
    const selected = try string(get(value, "profile"));
    if (std.mem.eql(u8, selected, profile)) {
        try expectString(get(value, "generator"), generator);
        return .{};
    }
    try expectString(get(value, "profile"), cue_profile);
    try expectString(get(value, "generator"), cue_generator);
    return .{ .cue = true };
}

/// Owned policy snapshot. Access through bytes()/hash(); never retain caller
/// buffers. Every generator/verifier revalidates storage and its exact-byte hash,
/// so editing the public Zig storage fields does not confer policy authority.
pub const Policy = struct {
    storage: [max_policy_bytes]u8 = @splat(0),
    len: usize = 0,
    sha256: Digest,
    cue_exit_timing: bool = false,
    constant_bpm: ?u32 = null,
    fixed_meter_6_8: bool = false,

    pub fn parse(allocator: std.mem.Allocator, bytes_: []const u8) !Policy {
        try validatePolicyBytes(allocator, bytes_);
        var result: Policy = .{ .sha256 = exactBytesHash(bytes_), .len = bytes_.len };
        @memcpy(result.storage[0..bytes_.len], bytes_);
        return result;
    }
    /// Explicit supported-profile dispatch. Legacy parse remains fixed-only.
    pub fn parseSupported(allocator: std.mem.Allocator, bytes_: []const u8) !Policy {
        const timed = try supportedPolicyMode(allocator, bytes_);
        var result: Policy = .{ .sha256 = exactBytesHash(bytes_), .len = bytes_.len, .cue_exit_timing = timed.cue, .constant_bpm = timed.bpm, .fixed_meter_6_8 = timed.fixed_meter };
        @memcpy(result.storage[0..bytes_.len], bytes_);
        return result;
    }
    pub fn bytes(self: *const Policy) []const u8 {
        return self.storage[0..self.len];
    }
    pub fn hash(self: *const Policy) Digest {
        return self.sha256;
    }
    pub fn validate(self: *const Policy, allocator: std.mem.Allocator) !void {
        if (self.len == 0 or self.len > self.storage.len) return error.ByteBudgetExceeded;
        const mode = try supportedPolicyMode(allocator, self.bytes());
        if (mode.cue != self.cue_exit_timing or mode.bpm != self.constant_bpm or mode.fixed_meter != self.fixed_meter_6_8) return error.PolicyModeMismatch;
        if (!std.mem.eql(u8, &self.sha256, &exactBytesHash(self.bytes()))) return error.PolicyHashMismatch;
    }
};

pub const Operation = enum { start, state, stop };
pub const Action = struct {
    action_id: u32 = 0,
    action: Operation = .start,
    state_id: ?u64 = null,
    at_frame: u64 = 0,
    deadline_frame: u64 = 0,
};
pub const Script = struct {
    storage: [max_actions]Action = @splat(.{}),
    count: usize = 0,
    pub fn actions(self: *const Script) []const Action {
        return self.storage[0..self.count];
    }
    /// Strict shape/limits parser only. A parsed Script is NOT graph authority.
    /// verifyScript must rederive canonical bytes from the current Graph/Route.
    pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Script {
        var parsed = try parseJson(allocator, bytes, max_script_bytes);
        defer parsed.deinit();
        try fields(parsed.value, &.{ "schema", "actions" });
        try expectString(get(parsed.value, "schema"), script_schema);
        const list = get(parsed.value, "actions");
        if (list != .array or list.array.items.len < 2 or list.array.items.len > max_actions) return error.InvalidActionCount;
        var result: Script = .{ .count = list.array.items.len };
        var previous_at: u64 = 0;
        for (list.array.items, 0..) |item, i| {
            try fields(item, &.{ "action_id", "action", "state_id", "at_frame", "deadline_frame" });
            const operation = std.meta.stringToEnum(Operation, try string(get(item, "action"))) orelse return error.InvalidAction;
            const state = get(item, "state_id");
            const action: Action = .{
                .action_id = try unsigned(u32, get(item, "action_id")),
                .action = operation,
                .state_id = if (state == .null) null else try id(state),
                .at_frame = try unsigned(u64, get(item, "at_frame")),
                .deadline_frame = try unsigned(u64, get(item, "deadline_frame")),
            };
            if (action.action_id != i + 1) return error.InvalidActionOrder;
            if (action.at_frame % quantum_frames != 0 or action.deadline_frame % quantum_frames != 0 or
                action.at_frame >= action.deadline_frame or action.deadline_frame > max_frames or
                (i > 0 and action.at_frame < previous_at)) return error.InvalidFrameWindow;
            if (operation == .stop) {
                if (action.state_id != null) return error.UnexpectedStopState;
            } else if (action.state_id == null) return error.MissingState;
            const expected: Operation = if (i == 0) .start else if (i == result.count - 1) .stop else .state;
            if (operation != expected or (i == 0 and action.at_frame != 0)) return error.InvalidActionOrder;
            result.storage[i] = action;
            previous_at = action.at_frame;
        }
        return result;
    }
};

/// All output JSON is compact ASCII with fixed key order and no terminal newline.
/// SHA-256 covers the complete bytes() slice, not capacity/padding or a struct.
pub const JsonDocument = struct {
    storage: [max_script_bytes]u8 = @splat(0),
    len: usize = 0,
    pub fn bytes(self: *const JsonDocument) []const u8 {
        return self.storage[0..self.len];
    }
    fn append(self: *JsonDocument, bytes_: []const u8) !void {
        if (bytes_.len > self.storage.len - self.len) return error.ByteBudgetExceeded;
        @memcpy(self.storage[self.len..][0..bytes_.len], bytes_);
        self.len += bytes_.len;
    }
    fn print(self: *JsonDocument, comptime format: []const u8, args: anytype) !void {
        const written = std.fmt.bufPrint(self.storage[self.len..], format, args) catch return error.ByteBudgetExceeded;
        self.len += written.len;
    }
};

fn checkedGraph(graph: *const core.Graph) !core.Graph {
    if (graph.state_count < core.min_states or graph.state_count > core.max_states) return error.InvalidStateCount;
    if (graph.edge_count == 0 or graph.edge_count > core.max_edges) return error.InvalidEdgeCount;
    return core.Graph.init(.{ .initial_state_id = graph.initial_state_id, .states = graph.states(), .edges = graph.edges() }, null);
}
fn selectRoute(graph: *const core.Graph, route: ?*const core.Route) !core.Route {
    if (route) |bound| {
        try graph.validateBoundRoute(bound, null);
        return bound.*;
    }
    return graph.defaultRoute().route;
}
fn program(route: *const core.Route) Script {
    var result: Script = .{ .count = route.edge_count + 2 };
    result.storage[0] = .{ .action_id = 1, .action = .start, .state_id = route.state_ids[0], .deadline_frame = 16_384 };
    for (1..route.state_count) |i| {
        const at: u64 = 49_152 + (i - 1) * 96_000;
        result.storage[i] = .{ .action_id = @intCast(i + 1), .action = .state, .state_id = route.state_ids[i], .at_frame = at, .deadline_frame = at + 120_064 };
    }
    const stop: u64 = route.edge_count * 96_000 + 51_200;
    result.storage[result.count - 1] = .{ .action_id = @intCast(result.count), .action = .stop, .at_frame = stop, .deadline_frame = stop + 50_944 };
    return result;
}
fn renderScript(value: *const Script) !JsonDocument {
    var result: JsonDocument = .{};
    try result.append("{\"schema\":\"" ++ script_schema ++ "\",\"actions\":[");
    for (value.actions(), 0..) |action, i| {
        if (i != 0) try result.append(",");
        try result.print("{{\"action_id\":{d},\"action\":\"{s}\",\"state_id\":", .{ action.action_id, @tagName(action.action) });
        if (action.state_id) |state| try result.print("\"{x:0>16}\"", .{state}) else try result.append("null");
        try result.print(",\"at_frame\":{d},\"deadline_frame\":{d}}}", .{ action.at_frame, action.deadline_frame });
    }
    try result.append("]}");
    return result;
}
fn verifyCanonicalScript(allocator: std.mem.Allocator, expected: *const Script, canonical: []const u8, submitted: []const u8) !void {
    const parsed = try Script.parse(allocator, submitted);
    if (!std.meta.eql(parsed, expected.*)) return error.ScriptMismatch;
    if (!std.mem.eql(u8, canonical, submitted)) return error.NonCanonicalScript;
}
pub fn generateScript(allocator: std.mem.Allocator, graph: *const core.Graph, route: ?*const core.Route, policy: *const Policy) !JsonDocument {
    try policy.validate(allocator);
    if (policy.constant_bpm != null or policy.fixed_meter_6_8) return error.ExplicitConstantTempoRequired;
    if (policy.cue_exit_timing) return error.ExplicitCueTimingRequired;
    const validated = try checkedGraph(graph);
    const selected = try selectRoute(&validated, route);
    const expected = program(&selected);
    const result = try renderScript(&expected);
    try verifyCanonicalScript(allocator, &expected, result.bytes(), result.bytes());
    return result;
}
pub fn verifyScript(allocator: std.mem.Allocator, graph: *const core.Graph, route: ?*const core.Route, policy: *const Policy, bytes: []const u8) !void {
    try policy.validate(allocator);
    if (policy.constant_bpm != null or policy.fixed_meter_6_8) return error.ExplicitConstantTempoRequired;
    if (policy.cue_exit_timing) return error.ExplicitCueTimingRequired;
    const validated = try checkedGraph(graph);
    const selected = try selectRoute(&validated, route);
    const expected = program(&selected);
    const canonical = try renderScript(&expected);
    try verifyCanonicalScript(allocator, &expected, canonical.bytes(), bytes);
}

/// Wire binding: ASCII domain (no NUL), raw32 source, raw32 policy, u32LE state
/// count, each u64LE state ID, u32LE edge count, each u64LE edge ID. Traversal
/// order and repeats are significant. Struct memory and padding are never hashed.
pub fn routeBindingHash(source_sha256: Digest, policy_sha256: Digest, route: *const core.Route) !Digest {
    if (route.state_count == 0 or route.state_count > core.max_route_states) return error.InvalidRouteStateCount;
    if (route.edge_count != route.state_count - 1) return error.InvalidRouteEdgeCount;
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    sha.update(binding_domain);
    sha.update(&source_sha256);
    sha.update(&policy_sha256);
    var count: [4]u8 = undefined;
    var encoded_id: [8]u8 = undefined;
    std.mem.writeInt(u32, &count, @intCast(route.state_count), .little);
    sha.update(&count);
    for (route.states()) |state| {
        if (state == 0) return error.ZeroId;
        std.mem.writeInt(u64, &encoded_id, state, .little);
        sha.update(&encoded_id);
    }
    std.mem.writeInt(u32, &count, @intCast(route.edge_count), .little);
    sha.update(&count);
    for (route.edges()) |edge| {
        if (edge == 0) return error.ZeroId;
        std.mem.writeInt(u64, &encoded_id, edge, .little);
        sha.update(&encoded_id);
    }
    var result: Digest = undefined;
    sha.final(&result);
    return result;
}
fn parseIds(value: std.json.Value, output: []u64) !usize {
    if (value != .array or value.array.items.len > output.len) return error.InvalidIdArray;
    for (value.array.items, 0..) |item, i| output[i] = try id(item);
    return value.array.items.len;
}

pub const Provenance = struct {
    source_sha256: Digest,
    policy_sha256: Digest,
    route_binding_sha256: Digest,
    script_sha256: Digest,
    route: core.Route,
    coverage: core.Coverage,
    /// Parses an artifact-only claim, never establishes source freshness.
    pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Provenance {
        return parseForTiming(allocator, bytes, false);
    }
    pub fn parseForTiming(allocator: std.mem.Allocator, bytes: []const u8, timed: bool) !Provenance {
        return parseForGenerator(allocator, bytes, if (timed) cue_generator else generator);
    }
    pub fn parseForPolicy(allocator: std.mem.Allocator, bytes: []const u8, policy: *const Policy) !Provenance {
        return parseForGenerator(allocator, bytes, if (policy.fixed_meter_6_8) constant_tempo.fixed_meter_generator else if (policy.constant_bpm != null) constant_tempo.generator else if (policy.cue_exit_timing) cue_generator else generator);
    }
    fn parseForGenerator(allocator: std.mem.Allocator, bytes: []const u8, selected_generator: []const u8) !Provenance {
        var parsed = try parseJson(allocator, bytes, max_provenance_bytes);
        defer parsed.deinit();
        const value = parsed.value;
        try fields(value, &.{ "schema", "source_sha256", "policy_sha256", "generator", "route_binding_sha256", "script_sha256", "route_state_ids", "route_edge_ids", "covered_edge_ids", "graph_edge_count", "covers_all_graph_edges" });
        try expectString(get(value, "schema"), provenance_schema);
        try expectString(get(value, "generator"), selected_generator);
        var route: core.Route = .{};
        route.state_count = try parseIds(get(value, "route_state_ids"), &route.state_ids);
        route.edge_count = try parseIds(get(value, "route_edge_ids"), &route.edge_ids);
        if (route.state_count == 0 or route.edge_count != route.state_count - 1) return error.InvalidRouteStateCount;
        var coverage: core.Coverage = .{
            .graph_edge_count = try unsigned(u32, get(value, "graph_edge_count")),
            .covers_all_graph_edges = try boolean(get(value, "covers_all_graph_edges")),
        };
        if (coverage.graph_edge_count == 0 or coverage.graph_edge_count > core.max_edges) return error.InvalidEdgeCount;
        coverage.covered_edge_count = try parseIds(get(value, "covered_edge_ids"), &coverage.edge_ids);
        if (coverage.covered_edge_count > coverage.graph_edge_count or
            coverage.covers_all_graph_edges != (coverage.covered_edge_count == coverage.graph_edge_count)) return error.InvalidCoverage;
        for (coverage.edges(), 0..) |edge, i| {
            if (i > 0 and edge <= coverage.edge_ids[i - 1]) return error.InvalidCoverage;
            if (std.mem.indexOfScalar(u64, route.edges(), edge) == null) return error.InvalidCoverage;
        }
        for (route.edges()) |edge| if (std.mem.indexOfScalar(u64, coverage.edges(), edge) == null) return error.InvalidCoverage;
        return .{
            .source_sha256 = try digest(get(value, "source_sha256")),
            .policy_sha256 = try digest(get(value, "policy_sha256")),
            .route_binding_sha256 = try digest(get(value, "route_binding_sha256")),
            .script_sha256 = try digest(get(value, "script_sha256")),
            .route = route,
            .coverage = coverage,
        };
    }
};
fn renderIds(output: *JsonDocument, values: []const u64) !void {
    try output.append("[");
    for (values, 0..) |value, i| {
        if (i > 0) try output.append(",");
        try output.print("\"{x:0>16}\"", .{value});
    }
    try output.append("]");
}
fn renderProvenance(value: *const Provenance) !JsonDocument {
    return renderProvenanceForTiming(value, false);
}
fn renderProvenanceForTiming(value: *const Provenance, timed: bool) !JsonDocument {
    return renderProvenanceForGenerator(value, if (timed) cue_generator else generator);
}
fn renderProvenanceForGenerator(value: *const Provenance, selected_generator: []const u8) !JsonDocument {
    var result: JsonDocument = .{};
    try result.print("{{\"schema\":\"{s}\",\"source_sha256\":\"{s}\",\"policy_sha256\":\"{s}\",\"generator\":\"{s}\",\"route_binding_sha256\":\"{s}\",\"script_sha256\":\"{s}\",\"route_state_ids\":", .{
        provenance_schema,
        std.fmt.bytesToHex(value.source_sha256, .lower),
        std.fmt.bytesToHex(value.policy_sha256, .lower),
        selected_generator,
        std.fmt.bytesToHex(value.route_binding_sha256, .lower),
        std.fmt.bytesToHex(value.script_sha256, .lower),
    });
    try renderIds(&result, value.route.states());
    try result.append(",\"route_edge_ids\":");
    try renderIds(&result, value.route.edges());
    try result.append(",\"covered_edge_ids\":");
    try renderIds(&result, value.coverage.edges());
    try result.print(",\"graph_edge_count\":{d},\"covers_all_graph_edges\":{s}}}", .{ value.coverage.graph_edge_count, if (value.coverage.covers_all_graph_edges) @as([]const u8, "true") else "false" });
    return result;
}

pub const Artifact = struct { script: JsonDocument, provenance: JsonDocument };
pub const ExpectedHashes = struct { source_sha256: Digest, policy_sha256: Digest };
fn buildArtifact(graph: *const core.Graph, route: *const core.Route, policy: *const Policy, source_sha256: Digest) !Artifact {
    const expected = program(route);
    const script = try renderScript(&expected);
    const provenance: Provenance = .{
        .source_sha256 = source_sha256,
        .policy_sha256 = policy.hash(),
        .route_binding_sha256 = try routeBindingHash(source_sha256, policy.hash(), route),
        .script_sha256 = exactBytesHash(script.bytes()),
        .route = route.*,
        .coverage = try graph.coverage(route, null),
    };
    return .{ .script = script, .provenance = try renderProvenance(&provenance) };
}
pub fn generateArtifact(allocator: std.mem.Allocator, graph: *const core.Graph, route: ?*const core.Route, policy: *const Policy, source_sha256: Digest) !Artifact {
    try policy.validate(allocator);
    if (policy.constant_bpm != null or policy.fixed_meter_6_8) return error.ExplicitConstantTempoRequired;
    if (policy.cue_exit_timing) return error.ExplicitCueTimingRequired;
    const validated = try checkedGraph(graph);
    const selected = try selectRoute(&validated, route);
    const result = try buildArtifact(&validated, &selected, policy, source_sha256);
    // Full output is generated first, then parsed and verified through the same
    // public boundary used for received artifacts. No partial output escapes.
    try verifyArtifact(allocator, &validated, &selected, policy, .{ .source_sha256 = source_sha256, .policy_sha256 = policy.hash() }, result.script.bytes(), result.provenance.bytes());
    return result;
}
/// expected hashes MUST come from the caller's current source/policy, not this
/// provenance record. Even a change to an untraversed branch invalidates an old
/// artifact when its fresh source digest is supplied. This is not an IO check.
pub fn verifyArtifact(allocator: std.mem.Allocator, graph: *const core.Graph, route: ?*const core.Route, policy: *const Policy, expected: ExpectedHashes, script_bytes: []const u8, provenance_bytes: []const u8) !void {
    try policy.validate(allocator);
    if (policy.constant_bpm != null or policy.fixed_meter_6_8) return error.ExplicitConstantTempoRequired;
    if (policy.cue_exit_timing) return error.ExplicitCueTimingRequired;
    if (!std.mem.eql(u8, &expected.policy_sha256, &policy.sha256)) return error.PolicyHashMismatch;
    const validated = try checkedGraph(graph);
    const selected = try selectRoute(&validated, route);
    const claim = try Provenance.parse(allocator, provenance_bytes);
    if (!std.mem.eql(u8, &claim.source_sha256, &expected.source_sha256)) return error.SourceHashMismatch;
    if (!std.mem.eql(u8, &claim.policy_sha256, &expected.policy_sha256)) return error.PolicyHashMismatch;
    const canonical = try buildArtifact(&validated, &selected, policy, expected.source_sha256);
    const expected_program = program(&selected);
    try verifyCanonicalScript(allocator, &expected_program, canonical.script.bytes(), script_bytes);
    if (!std.mem.eql(u8, &claim.script_sha256, &exactBytesHash(script_bytes))) return error.ScriptHashMismatch;
    if (!std.mem.eql(u8, &claim.route_binding_sha256, &try routeBindingHash(expected.source_sha256, expected.policy_sha256, &selected))) return error.RouteBindingMismatch;
    if (!std.mem.eql(u8, canonical.provenance.bytes(), provenance_bytes)) return error.ProvenanceMismatch;
}

fn checkedTiming(graph: *const core.Graph, states: []const cue_timing.State, timed: bool) !void {
    try cue_timing.validate(states);
    if (states.len != graph.state_count) return error.CueTimingStateMismatch;
    for (states) |state| {
        if (graph.stateIndex(state.state_id) == null) return error.CueTimingStateMismatch;
        if (!timed and state.exit_tick != cue_timing.default_tick) return error.FixedCueTimingRequired;
    }
}
fn timedProgram(route: *const core.Route, states: []const cue_timing.State) !Script {
    const windows = try cue_timing.schedule(states, route.states());
    var result: Script = .{ .count = route.edge_count + 2 };
    result.storage[0] = .{ .action_id = 1, .action = .start, .state_id = route.state_ids[0], .deadline_frame = 16_384 };
    for (1..route.state_count) |i| {
        const window = windows.transitions[i - 1];
        result.storage[i] = .{ .action_id = @intCast(i + 1), .action = .state, .state_id = route.state_ids[i], .at_frame = window.at_frame, .deadline_frame = window.deadline_frame };
    }
    result.storage[result.count - 1] = .{ .action_id = @intCast(result.count), .action = .stop, .at_frame = windows.stop.at_frame, .deadline_frame = windows.stop.deadline_frame };
    return result;
}
fn buildTimedArtifact(graph: *const core.Graph, route: *const core.Route, policy: *const Policy, source_sha256: Digest, states: []const cue_timing.State) !Artifact {
    const expected = try timedProgram(route, states);
    const script = try renderScript(&expected);
    const provenance: Provenance = .{
        .source_sha256 = source_sha256,
        .policy_sha256 = policy.hash(),
        .route_binding_sha256 = try routeBindingHash(source_sha256, policy.hash(), route),
        .script_sha256 = exactBytesHash(script.bytes()),
        .route = route.*,
        .coverage = try graph.coverage(route, null),
    };
    return .{ .script = script, .provenance = try renderProvenanceForTiming(&provenance, true) };
}
pub fn constantProgram(route: *const core.Route, bpm: u32) !Script { return timingProgram(route, try constant_tempo.facts(bpm)); }
pub fn fixedMeterProgram(route: *const core.Route) !Script { return timingProgram(route, constant_tempo.fixedMeterTiming()); }
fn timingProgram(route: *const core.Route, timing: constant_tempo.Facts) !Script {
    var result: Script = .{ .count = route.edge_count + 2 };
    result.storage[0] = .{ .action_id = 1, .action = .start, .state_id = route.state_ids[0], .deadline_frame = 16384 };
    var cumulative: u64 = 0;
    for (1..route.state_count) |i| {
        const at = (cumulative / quantum_frames) * quantum_frames + 49152;
        result.storage[i] = .{ .action_id = @intCast(i + 1), .action = .state, .state_id = route.state_ids[i], .at_frame = at, .deadline_frame = at + 120064 };
        cumulative += timing.bar_frames;
    }
    const at = (cumulative / quantum_frames) * quantum_frames + 51200;
    if (at + 50944 > max_frames) return error.ConstantTempoRenderBudgetExceeded;
    result.storage[result.count - 1] = .{ .action_id = @intCast(result.count), .action = .stop, .at_frame = at, .deadline_frame = at + 50944 };
    return result;
}
fn buildConstantArtifact(graph: *const core.Graph, route: *const core.Route, policy: *const Policy, source_sha256: Digest) !Artifact {
    const expected = if (policy.fixed_meter_6_8) try fixedMeterProgram(route) else try constantProgram(route, policy.constant_bpm orelse return error.ConstantTempoPolicyRequired);
    const script = try renderScript(&expected);
    const provenance: Provenance = .{ .source_sha256 = source_sha256, .policy_sha256 = policy.hash(), .route_binding_sha256 = try routeBindingHash(source_sha256, policy.hash(), route), .script_sha256 = exactBytesHash(script.bytes()), .route = route.*, .coverage = try graph.coverage(route, null) };
    return .{ .script = script, .provenance = try renderProvenanceForGenerator(&provenance, if (policy.fixed_meter_6_8) constant_tempo.fixed_meter_generator else constant_tempo.generator) };
}
/// Explicit profile dispatch with timing freshly projected from authoritative
/// source or bank. A caller-supplied timing table is not itself admission proof.
pub fn generateSupportedArtifact(allocator: std.mem.Allocator, graph: *const core.Graph, route: ?*const core.Route, policy: *const Policy, source_sha256: Digest, states: []const cue_timing.State) !Artifact {
    try policy.validate(allocator);
    const validated = try checkedGraph(graph);
    if (policy.fixed_meter_6_8) {
        if (states.len != validated.state_count) return error.InvalidCueStateCount;
        for (states) |state| if (state.exit_tick != 2880) return error.FixedCueTimingRequired;
    } else try checkedTiming(&validated, states, policy.cue_exit_timing);
    if (policy.constant_bpm != null or policy.fixed_meter_6_8) {
        const selected = try selectRoute(&validated, route);
        return buildConstantArtifact(&validated, &selected, policy, source_sha256);
    }
    if (!policy.cue_exit_timing) return generateArtifact(allocator, &validated, route, policy, source_sha256);
    const selected = try selectRoute(&validated, route);
    const result = try buildTimedArtifact(&validated, &selected, policy, source_sha256, states);
    try verifySupportedArtifact(allocator, &validated, &selected, policy, .{ .source_sha256 = source_sha256, .policy_sha256 = policy.hash() }, result.script.bytes(), result.provenance.bytes(), states);
    return result;
}
pub fn verifySupportedArtifact(allocator: std.mem.Allocator, graph: *const core.Graph, route: ?*const core.Route, policy: *const Policy, expected: ExpectedHashes, script_bytes: []const u8, provenance_bytes: []const u8, states: []const cue_timing.State) !void {
    try policy.validate(allocator);
    const validated = try checkedGraph(graph);
    if (policy.fixed_meter_6_8) {
        if (states.len != validated.state_count) return error.InvalidCueStateCount;
        for (states) |state| if (state.exit_tick != 2880) return error.FixedCueTimingRequired;
    } else try checkedTiming(&validated, states, policy.cue_exit_timing);
    if (policy.constant_bpm != null or policy.fixed_meter_6_8) {
        if (!std.mem.eql(u8, &expected.policy_sha256, &policy.sha256)) return error.PolicyHashMismatch;
        const selected = try selectRoute(&validated, route);
        _ = try Provenance.parseForPolicy(allocator, provenance_bytes, policy);
        const canonical = try buildConstantArtifact(&validated, &selected, policy, expected.source_sha256);
        const expected_program = if (policy.fixed_meter_6_8) try fixedMeterProgram(&selected) else try constantProgram(&selected, policy.constant_bpm.?);
        try verifyCanonicalScript(allocator, &expected_program, canonical.script.bytes(), script_bytes);
        if (!std.mem.eql(u8, canonical.provenance.bytes(), provenance_bytes)) return error.ProvenanceMismatch;
        return;
    }
    if (!policy.cue_exit_timing) return verifyArtifact(allocator, &validated, route, policy, expected, script_bytes, provenance_bytes);
    if (!std.mem.eql(u8, &expected.policy_sha256, &policy.sha256)) return error.PolicyHashMismatch;
    const selected = try selectRoute(&validated, route);
    const claim = try Provenance.parseForTiming(allocator, provenance_bytes, true);
    if (!std.mem.eql(u8, &claim.source_sha256, &expected.source_sha256)) return error.SourceHashMismatch;
    if (!std.mem.eql(u8, &claim.policy_sha256, &expected.policy_sha256)) return error.PolicyHashMismatch;
    const canonical = try buildTimedArtifact(&validated, &selected, policy, expected.source_sha256, states);
    const expected_program = try timedProgram(&selected, states);
    try verifyCanonicalScript(allocator, &expected_program, canonical.script.bytes(), script_bytes);
    if (!std.mem.eql(u8, &claim.script_sha256, &exactBytesHash(script_bytes))) return error.ScriptHashMismatch;
    if (!std.mem.eql(u8, &claim.route_binding_sha256, &try routeBindingHash(expected.source_sha256, expected.policy_sha256, &selected))) return error.RouteBindingMismatch;
    if (!std.mem.eql(u8, canonical.provenance.bytes(), provenance_bytes)) return error.ProvenanceMismatch;
}
