//! Independent bounded directed V3 scene graph execution oracle.
//! Does not import production graph, route generator, mixer, session, or runner.
//! A caller-supplied author-ID route is mandatory. All real edge overlap frames
//! are compared against independently decoded bank media and original WAV PCM.
const std = @import("std");
const builtin = @import("builtin");
const bank = @import("sme-bank");
const opus = @import("sme-opus");
pub const overlay_pcm = @import("scene_stinger_pcm_oracle_v1.zig");
const overlay_math = overlay_pcm;
pub const tempo_overlay_math = @import("scene_constant_tempo_stinger_pcm_oracle_v1.zig");
const max_source_frames: usize = 1048576;
const max_frames: usize = 1048576;
const max_bank_bytes: usize = 16 * 1024 * 1024;
const max_wav_bytes: usize = 44 + max_frames * 4;
const allocator_bytes: usize = 128 * 1024 * 1024;
const max_report_bytes: usize = 1024 * 1024;
const max_output_bytes: usize = 64 * 1024;
const pcm_tolerance: f64 = 0.00006;
var a: std.mem.Allocator = undefined;
var io: std.Io = undefined;
fn require(ok: bool) !void {
    if (!ok) return error.SceneGraphOracleMismatch;
}
fn same(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}
fn hashHex(bytes: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}
fn child(root: []const u8, leaf: []const u8, limit: usize) ![]u8 {
    try require(std.fs.path.isAbsolute(root));
    try relative(leaf);
    var current = try std.Io.Dir.cwd().openDir(io, "/", .{ .follow_symlinks = false });
    defer current.close(io);
    var root_parts = std.mem.splitScalar(u8, root, '/');
    while (root_parts.next()) |part| {
        if (part.len == 0) continue;
        try require(!same(part, ".") and !same(part, ".."));
        const next = try current.openDir(io, part, .{ .follow_symlinks = false });
        current.close(io);
        current = next;
    }
    var parts = std.mem.splitScalar(u8, leaf, '/');
    var component = parts.next().?;
    while (parts.next()) |next_component| {
        const next = try current.openDir(io, component, .{ .follow_symlinks = false });
        current.close(io);
        current = next;
        component = next_component;
    }
    if (builtin.os.tag != .linux) return error.UnsupportedOraclePlatform;
    const flags: std.posix.O = .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true, .NOCTTY = true };
    const fd = try std.posix.openat(current.handle, component, flags, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const info = try file.stat(io);
    try require(info.kind == .file and info.size <= limit);
    const bytes = try a.alloc(u8, @intCast(info.size));
    errdefer a.free(bytes);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    try reader.interface.readSliceAll(bytes);
    if (reader.interface.takeByte()) |_| return error.OracleSourceGrew else |err| {
        if (err != error.EndOfStream) return err;
    }
    const after = try file.stat(io);
    try require(after.kind == .file and after.inode == info.inode and after.nlink == info.nlink and after.size == info.size and std.meta.eql(after.mtime, info.mtime) and std.meta.eql(after.ctime, info.ctime));
    return bytes;
}
fn expectName(tables: bank.schema.Tables, key: bank.schema.Named, name: []const u8) !void {
    try require(same(try bank.string(tables, key.name), name));
}
// Platform binding is metadata validation, not a mixer/runtime implementation.
fn hashInt(hash: *std.crypto.hash.sha2.Sha256, value: u64) void {
    // Canonical voice binding encodes every integer zero-extended to u64 LE,
    // not the field's native width. This matches the documented wire hash.
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    hash.update(&bytes);
}
fn platformHash(value: bank.schema.Platform) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("BUGU-VOICE-PLATFORM-BINDING-V1");
    hashInt(&hash, value.key.id);
    hashInt(&hash, value.key.name);
    inline for (@typeInfo(bank.schema.Platform).@"struct".fields) |field| {
        if (comptime !same(field.name, "key") and !same(field.name, "profile_hash")) hashInt(&hash, @field(value, field.name));
    }
    return hash.finalResult();
}
const Pcm16 = struct {
    payload: []const u8,
    channels: usize,
    frames: usize,
    fn parse(bytes: []const u8, channels: u16) !Pcm16 {
        try require(bytes.len >= 44 and same(bytes[0..4], "RIFF") and same(bytes[8..12], "WAVE"));
        try require(std.mem.readInt(u32, bytes[4..8], .little) == bytes.len - 8);
        // Our frozen source and output writers use canonical PCM16 RIFF. A
        // different format is rejected, never guessed or resampled here.
        try require(same(bytes[12..16], "fmt ") and std.mem.readInt(u32, bytes[16..20], .little) == 16);
        try require(std.mem.readInt(u16, bytes[20..22], .little) == 1 and std.mem.readInt(u16, bytes[22..24], .little) == channels);
        try require(std.mem.readInt(u32, bytes[24..28], .little) == 48000);
        try require(std.mem.readInt(u32, bytes[28..32], .little) == 48000 * @as(u32, channels) * 2);
        try require(std.mem.readInt(u16, bytes[32..34], .little) == channels * 2 and std.mem.readInt(u16, bytes[34..36], .little) == 16);
        try require(same(bytes[36..40], "data") and std.mem.readInt(u32, bytes[40..44], .little) == bytes.len - 44);
        try require((bytes.len - 44) % (@as(usize, channels) * 2) == 0);
        return .{ .payload = bytes[44..], .channels = channels, .frames = (bytes.len - 44) / (@as(usize, channels) * 2) };
    }
    fn raw(self: Pcm16, frame: usize, channel: usize) i16 {
        return std.mem.readInt(i16, self.payload[(frame * self.channels + channel) * 2 ..][0..2], .little);
    }
    fn output(self: Pcm16, frame: usize, channel: usize) f64 {
        return @as(f64, @floatFromInt(self.raw(frame, channel))) / 32767.0;
    }
    fn source(self: Pcm16, frame: usize) f64 {
        return @as(f64, @floatFromInt(self.raw(frame, 0))) / 32768.0;
    }
};

const max_states = 8;
const max_edges = 8;
const max_route_states = 9;
const quantum_frames: u64 = 256;
const fade_frames: u64 = 6000;
const segment_frames: u64 = 384000;
const exit_frame: u64 = 96000;
// Original WAV versus rendered Opus remains a non-gating lossy statistic.
// Acceptance binds original bytes and normalized PCM to complete quality
// records, then requires the independent codec PCM model at pcm_tolerance.
// No source-to-Opus fidelity bound is invented or fitted to observed output.

// Independently pinned contracts, copied from reviewed source, not runtime
// artifacts. Quality: tools/sme_compiler/audio_quality.zig:47-65,435 and
// tests/fixtures/sme/audio-quality/quality-policy.toml. Import: media_pipeline.zig
// :592-597 and src_kernel.zig:5. Opus: third_party_adapters/opus/profile.zig:4-8
// and encoder.zig:49-60. A future profile change needs an explicit oracle update.
pub const expected_quality_policy_hash: [32]u8 = .{ 157, 135, 213, 231, 224, 180, 110, 73, 245, 94, 254, 235, 173, 220, 76, 210, 172, 33, 99, 50, 251, 16, 201, 140, 224, 83, 40, 148, 62, 120, 218, 222 };
pub const expected_quality_policy: bank.schema.QualityPolicyRecordV1 = .{
    .version = 1,
    .dc_absolute_maximum = 0.001,
    .dc_severity = .warn,
    .normalized_true_peak_maximum_dbtp = 0,
    .normalized_true_peak_severity = .warn,
    .loop_window_frames = 256,
    .loop_seam_excess_maximum = 0.01,
    .loop_slope_excess_maximum = 0.02,
    .loop_dc_difference_maximum = 0.01,
    .loop_severity = .warn,
    .require_loop = 0,
    .lufs_range_present = 0,
    .lufs_range = .{ .minimum = 0, .maximum = 0 },
    .lufs_severity = .report_only,
    .require_lufs_range = 0,
    .required_measurements = 0x1f,
};
pub const expected_kernel_hash: [32]u8 = blk: {
    var result: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, "84d55660f63fef4e2e829ec7e0313af33511ee3a507877e760e526e759640a44") catch unreachable;
    break :blk result;
};
pub const expected_import_policy_hash: [32]u8 = blk: {
    @setEvalBranchQuota(100000);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("bugu-media-import-v1;rate=48000;SBC1-v1;canonical-f32le;source-origin-ties-even;no-normalization;no-channel-fold;");
    hash.update(&expected_kernel_hash);
    break :blk hash.finalResult();
};
pub const expected_opus_profile_description = "bugu-opus-fixed24-cbr20-v1;opus=22244de5a79bd1d6d623c32e72bf1954b56235be;ogg=be05b13e98b048f0b5a0f5fa8ce514d56db5f822;rate=48000;frame=960;bitrate=64000/channel;cbr;application=audio;signal=music;complexity=10;lsb=24;fec=0;loss=0;dtx=0;phase-inversion=0;fixed-point;res24=on;float-api=off;rtcd=off;intrinsics=off;dnn=off;qext=off;fast-math=off;fma=off;pcm=ties-even-s24;header-gain=zig-f64-postdecode-unclipped;seek-preroll=11520;seek-oracle-max-abs=0.0002;pad=zeros;serial=534d4501";
pub const expected_opus_profile_hash: [32]u8 = blk: {
    @setEvalBranchQuota(100000);
    var result: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(expected_opus_profile_description, &result, .{});
    break :blk result;
};

pub fn parseIdentity(value: []const u8) !u64 {
    if (value.len != 16) return error.InvalidIdentity;
    for (value) |c| if (!(c >= '0' and c <= '9') and !(c >= 'a' and c <= 'f')) return error.InvalidIdentity;
    const id = std.fmt.parseInt(u64, value, 16) catch return error.InvalidIdentity;
    if (id == 0) return error.InvalidIdentity;
    return id;
}
fn digestBytes(value: []const u8) ![32]u8 {
    try require(value.len == 64);
    for (value) |c| try require((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    var out: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&out, value);
    return out;
}
fn strictJson(comptime T: type, bytes: []const u8) !std.json.Parsed(T) {
    // Reject floats/exponents and numeric strings for every integer field. The
    // standard typed JSON decoder alone accepts coercions forbidden on the wire.
    var tree = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false });
    defer tree.deinit();
    try checkTypes(T, tree.value);
    return std.json.parseFromSlice(T, a, bytes, .{ .ignore_unknown_fields = false, .duplicate_field_behavior = .@"error" });
}
fn checkTypes(comptime T: type, value: std.json.Value) !void {
    switch (@typeInfo(T)) {
        .int => {
            try require(value == .number_string);
            const number = value.number_string;
            try require(number.len > 0);
            for (number) |c| try require(c >= '0' and c <= '9');
        },
        .bool => try require(value == .bool),
        .@"enum" => try require(value == .string),
        .optional => |info| if (value != .null) try checkTypes(info.child, value),
        .pointer => |info| {
            if (info.size != .slice) @compileError("unsupported JSON pointer");
            if (info.child == u8) {
                try require(value == .string);
            } else {
                try require(value == .array);
                for (value.array.items) |item| try checkTypes(info.child, item);
            }
        },
        .array => |info| {
            try require(value == .array and value.array.items.len == info.len);
            for (value.array.items) |item| try checkTypes(info.child, item);
        },
        .@"struct" => |info| {
            try require(value == .object);
            inline for (info.fields) |field| {
                if (value.object.get(field.name)) |member| {
                    try checkTypes(field.type, member);
                } else if (field.default_value_ptr == null) return error.MissingOracleField;
            }
        },
        else => @compileError("unsupported JSON field"),
    }
}
fn receiptJson(comptime T: type, bytes: []const u8) !std.json.Parsed(T) {
    var tree = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false });
    defer tree.deinit();
    try checkTypes(T, tree.value);
    return std.json.parseFromSlice(T, a, bytes, .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .@"error" });
}
fn canonicalJson(value: anytype, bytes: []const u8) !void {
    var buffer: [16 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(value, .{}, &writer);
    try require(same(writer.buffered(), bytes));
}
// Independently declared timing contract. No production timing or cursor helper.
const TempoFacts = struct {
    schema: []const u8,
    bpm: u32,
    sample_rate: u32,
    ppq: u32,
    meter_numerator: u32,
    meter_denominator: u32,
    bar_ticks: u64,
    loop_ticks: u64,
    bar_frames: u64,
    loop_frames: u64,
    fade_ticks: u64,
    fade_frames: u64,
};
const FixedMeterFacts = struct {
    schema: []const u8,
    bpm: u32,
    bpm_unit: []const u8,
    sample_rate: u32,
    ppq: u32,
    meter_numerator: u32,
    meter_denominator: u32,
    beat_groups: [2]u32,
    bar_ticks: u64,
    loop_ticks: u64,
    bar_frames: u64,
    loop_frames: u64,
    fade_ticks: u64,
    fade_frames: u64,
};
fn validateFixedMeter(f: FixedMeterFacts) !void {
    try require(same(f.schema, "bugu.sme.fixed-meter/v1") and f.bpm == 120 and same(f.bpm_unit, "quarter") and
        f.sample_rate == 48000 and f.ppq == 960 and f.meter_numerator == 6 and f.meter_denominator == 8 and
        std.mem.eql(u32, &f.beat_groups, &.{ 3, 3 }) and f.bar_ticks == 2880 and f.loop_ticks == 11520 and
        f.bar_frames == 72000 and f.loop_frames == 288000 and f.fade_ticks == 240 and f.fade_frames == 6000);
}
fn validateTempo(f: TempoFacts) !void {
    const bar: u64 = switch (f.bpm) {
        120 => 96000,
        125 => 92160,
        128 => 90000,
        144 => 80000,
        150 => 76800,
        else => return error.UnsupportedOracleTempo,
    };
    try require(same(f.schema, "bugu.sme.constant-tempo/v1") and f.sample_rate == 48000 and f.ppq == 960 and f.meter_numerator == 4 and f.meter_denominator == 4 and f.bar_ticks == 3840 and f.loop_ticks == 15360 and f.bar_frames == bar and f.loop_frames == bar * 4 and f.fade_ticks == @as(u64, f.bpm) * 2 and f.fade_frames == 6000);
}
const Policy = struct { schema: []const u8, profile: []const u8, generator: []const u8, default_route: []const u8, bpm: ?u32 = null, bpm_unit: ?[]const u8 = null, meter_numerator: ?u32 = null, meter_denominator: ?u32 = null, beat_groups: ?[2]u32 = null };
fn verifyPolicy(value: Policy, timed: bool, tempo: ?TempoFacts, fixed_meter: ?FixedMeterFacts) !void {
    if (fixed_meter != null) {
        try require(!timed and tempo == null and same(value.schema, "bugu.sme.scene-author/v3") and same(value.profile, "bounded-directed-fixed-meter/v1") and same(value.generator, "bugu.sme.graph-fixed-meter-preview/v1") and same(value.default_route, "lowest-edge-id/v1") and value.bpm == 120 and same(value.bpm_unit orelse "", "quarter") and value.meter_numerator == 6 and value.meter_denominator == 8 and value.beat_groups != null and std.mem.eql(u32, &value.beat_groups.?, &.{ 3, 3 }));
        return;
    }
    try require(value.bpm_unit == null and value.meter_numerator == null and value.meter_denominator == null and value.beat_groups == null);
    if (tempo) |f| {
        try require(!timed and same(value.schema, "bugu.sme.scene-author/v3") and same(value.profile, "bounded-directed-constant-tempo/v1") and same(value.generator, "bugu.sme.graph-constant-tempo-preview/v1") and same(value.default_route, "lowest-edge-id/v1") and value.bpm != null and value.bpm.? == f.bpm);
        return;
    }
    try require(value.bpm == null);
    try require(same(value.schema, "bugu.sme.scene-author/v3") and same(value.profile, if (timed) "bounded-directed-cue-exit/v1" else "bounded-directed-scene/v1") and same(value.generator, if (timed) "bugu.sme.graph-cue-preview/v1" else "bugu.sme.graph-preview/v1") and same(value.default_route, "lowest-edge-id/v1"));
}
const Payload = struct { file: []const u8, bytes: u64, sha256: []const u8 };
const Manifest = struct {
    constant_tempo: ?TempoFacts = null,
    fixed_meter: ?FixedMeterFacts = null,
    schema: []const u8,
    profile: []const u8,
    quantum_frames: u32,
    fade_frames: u32,
    bank: Payload,
    policy: Payload,
    script: Payload,
    preview_provenance: Payload,
    project_sha256: []const u8,
    content_sha256: []const u8,
    platform_profile_sha256: []const u8,
    initial_state_id: []const u8,
    states: []const struct { id: []const u8, segment_id: []const u8, track_count: usize },
    edges: []const struct { id: []const u8, from: []const u8, to: []const u8 },
    sources: [16]struct { sound_id: []const u8, path: []const u8, bytes: u64, sha256: []const u8 },
};
const Preview = struct {
    schema: []const u8,
    source_sha256: []const u8,
    policy_sha256: []const u8,
    generator: []const u8,
    route_binding_sha256: []const u8,
    script_sha256: []const u8,
    route_state_ids: []const []const u8,
    route_edge_ids: []const []const u8,
    covered_edge_ids: []const []const u8,
    graph_edge_count: usize,
    covers_all_graph_edges: bool,
};
const ScriptAction = struct { action_id: u32, action: []const u8, state_id: ?[]const u8, at_frame: u64, deadline_frame: u64 };
const Script = struct { schema: []const u8, actions: []const ScriptAction };

pub const Graph = struct {
    constant_tempo: ?TempoFacts = null,
    fixed_meter: ?FixedMeterFacts = null,
    loop_frames: u64 = segment_frames,
    cue_exit_timing: bool = false,
    exit_frames: [max_states]u64 = @splat(exit_frame),
    count: usize = 0,
    edge_count: usize = 0,
    initial: usize = 0,
    states: [max_states]usize = @splat(0),
    state_ids: [max_states]u64 = @splat(0),
    names: [max_states][]const u8 = @splat(""),
    segments: [max_states]usize = @splat(0),
    sounds: [max_states][4]usize = @splat(@splat(0)),
    track_counts: [max_states]usize = @splat(0),
    layer_gains: [max_states][4]f64 = @splat(@splat(0)),
    edges: [max_edges]struct { id: u64 = 0, from: usize = 0, to: usize = 0 } = @splat(.{}),
};
pub const ExpectedRoute = struct {
    count: usize = 0,
    states: [max_route_states]usize = @splat(0),
    edge_ids: [max_edges]u64 = @splat(0),
};
// Public only for independent route negative unit tests. Never calls Graph.route.
pub fn resolveExpectedRoute(graph: *const Graph, names: []const []const u8) !ExpectedRoute {
    if (graph.count < 2 or graph.count > max_states or graph.edge_count == 0 or graph.edge_count > max_edges or graph.initial >= graph.count) return error.InvalidOracleGraphShape;
    if (names.len == 0 or names.len > max_route_states) return error.InvalidExpectedRouteLength;
    var route: ExpectedRoute = .{ .count = names.len };
    for (names, 0..) |name, i| {
        var found: ?usize = null;
        for (graph.names[0..graph.count], 0..) |candidate, j| if (same(name, candidate)) {
            if (found != null) return error.AmbiguousExpectedRouteState;
            found = j;
        };
        route.states[i] = found orelse return error.UnknownExpectedRouteState;
        if (i == 0) {
            if (route.states[0] != graph.initial) return error.ExpectedRouteMustStartAtInitial;
        } else {
            var edge_id: ?u64 = null;
            for (graph.edges[0..graph.edge_count]) |edge| if (edge.from == route.states[i - 1] and edge.to == route.states[i]) {
                if (edge_id != null) return error.AmbiguousExpectedRouteEdge;
                edge_id = edge.id;
            };
            route.edge_ids[i - 1] = edge_id orelse return error.MissingExpectedRouteEdge;
        }
    }
    return route;
}
fn findName(t: bank.schema.Tables, records: anytype, name: []const u8) !usize {
    var found: ?usize = null;
    for (records, 0..) |record, i| if (same(try bank.string(t, record.key.name), name)) {
        try require(found == null);
        found = i;
    };
    return found orelse error.UnknownOracleEntity;
}
fn relative(path: []const u8) !void {
    try require(path.len > 0 and path.len <= 1024 and path[0] != '/');
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        try require(part.len > 0 and part.len <= 255 and !same(part, ".") and !same(part, ".."));
        for (part) |c| try require(c >= 32 and c != 127 and c != '\\' and c != ':');
    }
}
const Stage = struct { state_id: []const u8, track_count: usize, entry_frame: u64, compare_start_frame: u64, compare_end_frame: u64, segment_id: []const u8, asset_generation: []const u8, transport_epoch: []const u8 };
const Request = struct {
    action_id: u32,
    request_id: []const u8,
    operation: []const u8,
    submitted_frame: u64,
    bank_context: []const u8,
    asset_generation: []const u8,
    accepted_count: usize,
    accepted_control_tick: ?u64,
    accepted_render_frame: ?u64,
    terminal: ?[]const u8,
    terminal_observed_frame: ?u64,
    effective_frame: ?u64,
    input_order: ?u64,
    phase_context: ?[]const u8,
    phase_transport_epoch: ?[]const u8,
    phase_plan_id: ?[]const u8,
    phase_plan_epoch: ?[]const u8,
    phase_id: ?[]const u8,
    phase_asset_generation: ?[]const u8,
    settled_frame: ?u64,
};
const HostCompletion = struct {
    instance: struct { index: u16, generation: u16 },
    reason: enum { finished, stopped, stolen, rejected },
};
const Transition = struct {
    edge_id: []const u8,
    request_id: []const u8,
    from_state: []const u8,
    to_state: []const u8,
    source_segment: []const u8,
    target_segment: []const u8,
    onset_frame: u64,
    settled_frame: u64,
    overlap_frames: u32,
    retired_groups_at_onset: u32,
    settled_window_count: u32,
};
const Report = struct {
    constant_tempo: ?TempoFacts = null,
    fixed_meter: ?FixedMeterFacts = null,
    held_loop_boundary: bool = false,
    loop_boundary_frame: ?u64 = null,
    loop_post_boundary_frames: u64 = 0,
    schema: []const u8,
    result: []const u8,
    error_name: ?[]const u8,
    cleanup_error: ?[]const u8,
    bank_sha256: []const u8,
    content_sha256: []const u8,
    platform_profile_sha256: []const u8,
    rendered_frames: u64,
    sample_rate: u32,
    channels: u32,
    output_sha256: []const u8,
    script_sha256: []const u8,
    bundle_manifest_sha256: []const u8,
    script_actions_completed: usize,
    same_bank: bool,
    same_session: bool,
    initial_state_id: []const u8,
    state_count: usize,
    edge_count: usize,
    route_state_count: usize,
    route_edge_count: usize,
    expected_action_count: usize,
    route_state_ids: []const []const u8,
    route_edge_ids: []const []const u8,
    resolved_state_ids: []const []const u8,
    resolved_segment_ids: []const []const u8,
    resolved_transition_ids: []const []const u8,
    stages: []const Stage,
    transitions: []const Transition,
    requests: []const Request,
    peak_music_instances: u32,
    peak_stream_windows: u32,
    overlap_frames: u32,
    provider_binds: usize,
    provider_unbound: usize,
    provider_opened: usize,
    provider_closed: usize,
    provider_read_attempts: usize,
    provider_live: usize,
    provider_destroyed: bool,
    request_accepted: usize,
    request_terminal: usize,
    worker_started: bool,
    shutdown_resources_observed: bool,
    host_completion_dropped: u64,
    sfx_absence_observed: bool,
    host_completion_count: usize,
    host_completions: []const HostCompletion,
    host_completion_observation_complete: bool,
    host_completion_capacity_reached: bool,
    host_completion_loss_exhausted: bool,
    worker_joined: bool,
    session_closed: bool,
    shutdown_sample_leases: u64,
    shutdown_live_instances: u64,
};
fn uniqueNamed(t: bank.schema.Tables, records: anytype) !void {
    for (records, 0..) |record, i| {
        try require(record.key.id != 0);
        const name = try bank.string(t, record.key.name);
        try require(name.len > 0 and std.unicode.utf8ValidateSlice(name));
        var stable_id: u64 = 14695981039346656037;
        for (name) |byte| stable_id = (stable_id ^ byte) *% 1099511628211;
        try require(stable_id == record.key.id);
        for (records[0..i]) |prior| try require(record.key.id != prior.key.id and !same(name, try bank.string(t, prior.key.name)));
    }
}
fn expectBank(loaded: *const bank.MusicBank, timed: bool) !Graph {
    return expectBankTempo(loaded, timed, null, null);
}
fn expectBankTempo(loaded: *const bank.MusicBank, timed: bool, facts: ?TempoFacts, fixed_meter: ?FixedMeterFacts) !Graph {
    const frames = if (fixed_meter) |f| f.loop_frames else if (facts) |f| f.loop_frames else segment_frames;
    const bar = if (fixed_meter) |f| f.bar_frames else if (facts) |f| f.bar_frames else exit_frame;
    const t = loaded.tables;
    try require(t.import_reports.len == 16 and t.import_policies.len == 1 and t.platforms.len == 1 and t.cues.len == t.states.len * 2);
    try require(t.states.len >= 2 and t.states.len <= max_states and t.segments.len == t.states.len and t.sounds.len == 16 and t.layers.len >= t.states.len and t.layers.len <= 16);
    try require(t.transitions.len > 0 and t.transitions.len <= max_edges and t.transition_paths.len == t.transitions.len and t.selectors.len == t.states.len and t.candidates.len == t.states.len);
    try require(t.buses.len == 1 and loaded.bus_graph == null and t.buses[0].layout == .mono and t.buses[0].gain_db == 0 and t.buses[0].parent == bank.schema.none and t.buses[0].sends.count == 0);
    try require(t.contexts.len == 0 and t.logic.len == 0 and t.instructions.len == 0 and t.parameters.len == 0 and t.curves.len == 0 and t.stingers.len == 0 and t.stinger_policies.len == 0 and t.fill_steps.len == 0 and t.sidechains.len == 0 and t.acoustic_profiles.len == 0);
    try require(loaded.metadata.initial_state < t.states.len and loaded.metadata.profile < t.platforms.len);
    try verifyImportPolicy(t.import_policies[0]);
    if (fixed_meter) |f| {
        try validateFixedMeter(f);
        try require(!timed and facts == null and t.tempos.len == 1 and t.tempo_spans.len == 1 and t.tempo_queries.len == 1 and t.tempo_meters.len == 1 and t.beat_groups.len == 2 and std.mem.eql(u8, t.beat_groups, &.{ 3, 3 }) and t.tempo_tick_frames.len == 0 and t.anchors.len == 0);
        const tempo = t.tempos[0];
        try require(tempo.ppq == 960 and tempo.total_ticks == 11520 and tempo.total_frames == 288000 and tempo.spans.first == 0 and tempo.spans.count == 1 and tempo.queries.first == 0 and tempo.queries.count == 1 and tempo.pickup_ticks == 0 and tempo.loop_present == 1 and tempo.loop_start_tick == 0 and tempo.loop_end_tick == 11520 and tempo.anchors.count == 0);
        try require(std.meta.eql(t.tempo_spans[0], @TypeOf(t.tempo_spans[0]){ .end_tick = 11520, .end_frame = 288000, .start_milli_bpm = 120000, .end_milli_bpm = 120000, .numerator = 6, .denominator = 8, .groups = .{ .first = 0, .count = 2 } }));
        try require(std.meta.eql(t.tempo_queries[0], @TypeOf(t.tempo_queries[0]){ .end_tick = 11520, .step_numerator = 25 }));
        try require(std.meta.eql(t.tempo_meters[0], @TypeOf(t.tempo_meters[0]){ .numerator = 6, .denominator = 8, .groups = .{ .first = 0, .count = 2 } }));
        try require(tempo.meters.first == 0 and tempo.meters.count == 1 and tempo.beats.first == 0 and tempo.beats.count == 9 and t.beats.len == 9 and tempo.bars.first == 0 and tempo.bars.count == 5 and t.bars.len == 5);
        for (t.beats, 0..) |beat, i| try require(std.meta.eql(beat, @TypeOf(beat){ .tick = i * 1440, .frame = i * 36000, .ordinal = i }));
        for (t.bars, 0..) |beat, i| try require(std.meta.eql(beat, @TypeOf(beat){ .tick = i * 2880, .frame = i * 72000, .ordinal = i }));
    }
    if (facts) |f| {
        try validateTempo(f);
        try require(!timed and t.tempos.len == 1 and t.tempo_spans.len == 1 and t.tempo_queries.len == 1 and t.tempo_meters.len == 1 and t.beat_groups.len == 4 and std.mem.eql(u8, t.beat_groups, &.{ 1, 1, 1, 1 }) and t.tempo_tick_frames.len == 0 and t.anchors.len == 0);
        const tempo = t.tempos[0];
        try require(tempo.ppq == 960 and tempo.total_ticks == 15360 and tempo.total_frames == frames and tempo.spans.first == 0 and tempo.spans.count == 1 and tempo.queries.first == 0 and tempo.queries.count == 1 and tempo.pickup_ticks == 0 and tempo.loop_present == 1 and tempo.loop_start_tick == 0 and tempo.loop_end_tick == 15360 and tempo.anchors.count == 0);
        try require(std.meta.eql(t.tempo_spans[0], @TypeOf(t.tempo_spans[0]){ .end_tick = 15360, .end_frame = frames, .start_milli_bpm = f.bpm * 1000, .end_milli_bpm = f.bpm * 1000, .groups = .{ .first = 0, .count = 4 } }));
        const divisor = std.math.gcd(@as(u32, 3000), f.bpm);
        try require(std.meta.eql(t.tempo_queries[0], @TypeOf(t.tempo_queries[0]){ .end_tick = 15360, .step_numerator = 3000 / divisor, .denominator = f.bpm / divisor }));
        try require(std.meta.eql(t.tempo_meters[0], @TypeOf(t.tempo_meters[0]){ .groups = .{ .first = 0, .count = 4 } }));
    }
    if (timed) {
        try require(t.tempos.len == 1 and t.tempo_spans.len == 1 and t.tempo_queries.len == 1);
        const tempo = t.tempos[0];
        try require(tempo.ppq == 960 and tempo.total_ticks == 15360 and tempo.total_frames == 384000 and tempo.spans.first == 0 and tempo.spans.count == 1 and tempo.queries.first == 0 and tempo.queries.count == 1);
        try require(std.meta.eql(t.tempo_spans[0], @TypeOf(t.tempo_spans[0]){ .end_tick = 15360, .end_frame = 384000, .groups = .{ .first = 0, .count = 4 } }));
        try require(std.meta.eql(t.tempo_queries[0], @TypeOf(t.tempo_queries[0]){ .end_tick = 15360, .step_numerator = 25 }));
    }
    const platform = t.platforms[loaded.metadata.profile];
    try require(std.meta.eql(platform.profile_hash, platformHash(platform)));
    try uniqueNamed(t, t.states);
    try uniqueNamed(t, t.segments);
    try uniqueNamed(t, t.sounds);
    try uniqueNamed(t, t.layers);
    try uniqueNamed(t, t.transitions);
    try uniqueNamed(t, t.selectors);
    try uniqueNamed(t, t.transition_paths);
    try uniqueNamed(t, t.cues);
    var graph: Graph = .{ .constant_tempo = facts, .fixed_meter = fixed_meter, .loop_frames = frames, .cue_exit_timing = timed, .count = t.states.len, .edge_count = t.transitions.len, .initial = loaded.metadata.initial_state };
    var seen_sounds: [16]bool = @splat(false);
    var seen_layers: [16]bool = @splat(false);
    var seen_selectors: [max_states]bool = @splat(false);
    var seen_candidates: [max_states]bool = @splat(false);
    var seen_cues: [16]bool = @splat(false);
    var active_layers: usize = 0;
    for (t.states, 0..) |state, i| {
        graph.states[i] = i;
        graph.state_ids[i] = state.key.id;
        graph.names[i] = try bank.string(t, state.key.name);
        try require(state.selector < t.selectors.len and !seen_selectors[state.selector] and state.minimum_hold_bars == 0 and state.cooldown_bars == 0 and state.hysteresis_bars == 0);
        seen_selectors[state.selector] = true;
        const selector = t.selectors[state.selector];
        try require(selector.kind == .fixed and selector.candidates.count == 1 and selector.candidates.first < t.candidates.len and !seen_candidates[selector.candidates.first]);
        seen_candidates[selector.candidates.first] = true;
        const candidate = t.candidates[selector.candidates.first];
        try require(candidate.condition == bank.schema.none and candidate.segment < t.segments.len);
        graph.segments[i] = candidate.segment;
        for (graph.segments[0..i]) |prior| try require(prior != candidate.segment);
        const segment = t.segments[candidate.segment];
        try require(segment.storage == .streaming and segment.layers.count >= 1 and segment.layers.count <= 4 and segment.frames == frames and segment.loop_start == 0 and segment.loop_end == frames and segment.fallback_segment == bank.schema.none);
        try require(segment.layers.first <= t.layers.len and segment.layers.count <= t.layers.len - segment.layers.first);
        try require(segment.cues.count == 2 and segment.cues.first <= t.cues.len and segment.cues.count <= t.cues.len - segment.cues.first);
        var entry_seen = false;
        var exit_seen = false;
        for (segment.cues.first..segment.cues.first + segment.cues.count) |cue_index| {
            try require(!seen_cues[cue_index]);
            seen_cues[cue_index] = true;
            const cue = t.cues[cue_index];
            try require(cue.segment == candidate.segment);
            if (cue.kind == .entry and cue.frame == 0 and cue.tick == 0 and !entry_seen) {
                entry_seen = true;
            } else if (cue.kind == .exit and cue.tail_frames == fade_frames and !exit_seen) {
                if (timed) {
                    try require(cue.tick >= 2880 and cue.tick <= 4608 and cue.frame == cue.tick * 25);
                } else try require(cue.tick == (if (fixed_meter != null) @as(u64, 2880) else @as(u64, 3840)) and cue.frame == bar);
                graph.exit_frames[i] = cue.frame;
                exit_seen = true;
            } else return error.InvalidOracleCue;
        }
        try require(entry_seen and exit_seen);
        graph.track_counts[i] = segment.layers.count;
        active_layers += segment.layers.count;
        for (t.layers[segment.layers.first..][0..segment.layers.count], 0..) |layer, j| {
            const layer_index = segment.layers.first + j;
            try require(!seen_layers[layer_index]);
            seen_layers[layer_index] = true;
            try require(layer.segment == candidate.segment and layer.sound < 16 and !seen_sounds[layer.sound] and layer.bus == 0 and layer.source_start == 0 and std.math.isFinite(layer.gain_db) and layer.gain_db >= -60 and layer.gain_db <= 0 and @floor(layer.gain_db) == layer.gain_db and layer.required == 1 and layer.gain_curve == bank.schema.none);
            seen_sounds[layer.sound] = true;
            graph.sounds[i][j] = layer.sound;
            graph.layer_gains[i][j] = std.math.pow(f64, 10, @as(f64, layer.gain_db) / 20);
            try require(t.sounds[layer.sound].frames >= segment.frames);
        }
    }
    try require(active_layers == t.layers.len);
    var seen_paths: [max_edges]bool = @splat(false);
    for (t.transitions, 0..) |edge, i| {
        try require(edge.from < graph.count and edge.to < graph.count and edge.from != edge.to);
        graph.edges[i] = .{ .id = edge.key.id, .from = edge.from, .to = edge.to };
        for (graph.edges[0..i]) |prior| try require(prior.from != edge.from or prior.to != edge.to);
        try require(edge.selector == t.states[edge.to].selector and edge.condition == bank.schema.none and edge.fill == bank.schema.none and edge.fade_ticks == (if (facts) |f| f.fade_ticks else @as(u64, 240)) and edge.overlap_frames == fade_frames and edge.sync == .authored_exit_cue and edge.fallback == .reject and edge.paths.count == 1 and edge.paths.first < t.transition_paths.len and !seen_paths[edge.paths.first]);
        seen_paths[edge.paths.first] = true;
        const path = t.transition_paths[edge.paths.first];
        try require(path.transition == i and path.fill == bank.schema.none and path.handoff == .continuous and path.source_exit < t.cues.len and path.target_entry < t.cues.len and edge.source_exit == path.source_exit and edge.target_entry == path.target_entry);
        const source_exit = t.cues[path.source_exit];
        const target_entry = t.cues[path.target_entry];
        try require(source_exit.segment == graph.segments[edge.from] and target_entry.segment == graph.segments[edge.to] and source_exit.kind == .exit and target_entry.kind == .entry and source_exit.tail_frames >= fade_frames and source_exit.frame == graph.exit_frames[edge.from] and target_entry.frame == 0);
    }
    var reachable: [max_states]bool = @splat(false);
    reachable[graph.initial] = true;
    for (0..graph.count) |_| for (graph.edges[0..graph.edge_count]) |edge| {
        if (reachable[edge.from]) reachable[edge.to] = true;
    };
    for (reachable[0..graph.count]) |yes| try require(yes);
    for (t.fills) |fill| try require(fill.steps.count == 0);
    var seen_imports: [16]bool = @splat(false);
    var total_frames: u64 = 0;
    for (t.sounds) |sound| {
        try require(sound.storage == .streaming and sound.layout == .mono and sound.channels == 1 and sound.channel_mask == 4 and sound.sample_rate_hz == 48000 and sound.frames == frames);
        total_frames = try std.math.add(u64, total_frames, sound.frames);
        try require(total_frames <= 16 * max_source_frames);
        try require(sound.codec < t.codecs.len and t.codecs[sound.codec].kind == .ogg_opus and sound.chunks.count > 0 and sound.seeks.count > 0 and sound.import_report < t.import_reports.len);
        try require(!seen_imports[sound.import_report]);
        seen_imports[sound.import_report] = true;
        const bytes = t.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
        try require(same(&std.fmt.bytesToHex(sound.audio_hash, .lower), &hashHex(bytes)));
    }
    return graph;
}
// Fixed authored loop, no waveform alignment or production cursor helper.
fn sourceCursor(elapsed: u64, frames: u64) usize {
    return @intCast(elapsed % frames);
}
const Decoded = struct {
    stems: [16][]f32,
    fn init(loaded: *const bank.MusicBank) !Decoded {
        var result: Decoded = .{ .stems = undefined };
        var completed: usize = 0;
        errdefer for (result.stems[0..completed]) |samples| a.free(samples);
        for (loaded.tables.sounds, 0..) |sound, i| {
            const bytes = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
            var scan = try opus.inspect(a, bytes);
            defer scan.deinit();
            try require(scan.info.channels == 1 and scan.info.audible_frames == sound.frames);
            try verifyCodecProfile(loaded.tables.codecs[sound.codec], scan.info);
            for (scan.packets[2..]) |packet| try verifyCodecPacketGeometry(packet.frames, packet.payload_length);
            var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
            defer decoder.deinit();
            result.stems[i] = try a.alloc(f32, @intCast(sound.frames));
            completed += 1;
            var cursor: usize = 0;
            while (cursor < sound.frames) {
                const n = @min(@as(usize, 137), @as(usize, @intCast(sound.frames)) - cursor);
                const decoded = try decoder.decode(result.stems[i][cursor..][0..n]);
                cursor += n;
                try require(decoded.frames == n and decoded.eos == (cursor == sound.frames));
            }
            try decoder.validatePayloadToEnd();
            for (result.stems[i]) |sample| {
                try require(std.math.isFinite(sample));
            }
        }
        return result;
    }
    fn deinit(self: *Decoded) void {
        for (self.stems) |samples| a.free(samples);
    }
    fn stereo(self: *const Decoded, graph: *const Graph, target: usize, frame: usize) !f64 {
        var sum: f64 = 0;
        for (graph.sounds[target][0..graph.track_counts[target]], graph.layer_gains[target][0..graph.track_counts[target]]) |index, layer_gain| {
            const samples = self.stems[index];
            try require(frame < samples.len);
            sum += @as(f64, samples[frame]) * layer_gain;
        }
        return sum * @sqrt(@as(f64, 0.5));
    }
};
const Originals = struct {
    pcm: [16]Pcm16 = undefined,
    fn stereo(self: *const Originals, graph: *const Graph, state: usize, frame: usize) !f64 {
        var sum: f64 = 0;
        for (graph.sounds[state][0..graph.track_counts[state]], graph.layer_gains[state][0..graph.track_counts[state]]) |index, gain| {
            try require(frame < self.pcm[index].frames);
            sum += self.pcm[index].source(frame) * gain;
        }
        return sum * @sqrt(@as(f64, 0.5));
    }
};
pub const Metrics = struct {
    compared_samples: u64 = 0,
    stable_regions_compared: u64 = 0,
    empty_stable_regions: u64 = 0,
    mismatched_samples: u64 = 0,
    max_abs_error: f64 = 0,
    sum_squared_error: f64 = 0,
    excluded_boundary_frames: u64 = 0,
    excluded_startup_frames: u64 = 0,
    excluded_stop_and_shutdown_frames: u64 = 0,
    source_frames_compared: u64 = 0,
    target_frames_compared: u64 = 0,
    overlap_frames_compared: u64 = 0,
    overlap_samples_compared: u64 = 0,
    original_pcm_compared_samples: u64 = 0,
    original_pcm_max_abs_error: f64 = 0,
    original_pcm_sum_squared_error: f64 = 0,
    original_pcm_rms_error: f64 = 0,
};
fn compare(metrics: *Metrics, expected: f64, original: f64, wav: Pcm16, frame: usize, overlay: ?*overlay_math.Model) !void {
    const addition = if (overlay) |value| value.sample(frame) else 0;
    const mixed = expected + addition;
    const mixed_original = original + addition;
    const reference = if (overlay != null) overlay_math.quantize(mixed) else expected;
    const source_reference = if (overlay != null) overlay_math.quantize(mixed_original) else original;
    if (overlay) |value| if (@abs(mixed) >= 1) {
        value.evidence.expected_clipped_samples += 2;
    };
    for (0..2) |channel| {
        const delta = @abs(reference - wav.output(frame, channel));
        const source_delta = @abs(source_reference - wav.output(frame, channel));
        try require(std.math.isFinite(delta) and std.math.isFinite(source_delta));
        metrics.max_abs_error = @max(metrics.max_abs_error, delta);
        metrics.sum_squared_error += delta * delta;
        metrics.compared_samples += 1;
        if (delta > pcm_tolerance) metrics.mismatched_samples += 1;
        metrics.original_pcm_max_abs_error = @max(metrics.original_pcm_max_abs_error, source_delta);
        metrics.original_pcm_sum_squared_error += source_delta * source_delta;
        metrics.original_pcm_compared_samples += 1;
    }
}
fn verifyScript(script: Script, graph: *const Graph, route: *const ExpectedRoute) !void {
    try require(same(script.schema, "bugu.sme.scene-graph-script/v1") and script.actions.len == route.count + 1);
    for (script.actions, 0..) |action, i| {
        const stop = i == route.count;
        const expected_operation = if (i == 0) "start" else if (stop) "stop" else "state";
        var cumulative: u64 = 0;
        const hops = if (stop) route.count - 1 else if (i > 0) i - 1 else 0;
        for (route.states[0..hops]) |state| cumulative += graph.exit_frames[state];
        const aligned = cumulative - cumulative % 256;
        const at: u64 = if (i == 0) 0 else if (stop) aligned + 51200 else 49152 + aligned;
        const deadline: u64 = if (i == 0) 16384 else if (stop) at + 50944 else at + 120064;
        try require(action.action_id == i + 1 and same(action.action, expected_operation) and action.at_frame == at and action.deadline_frame == deadline and deadline <= max_frames);
        if (stop) try require(action.state_id == null) else try require(action.state_id != null and try parseIdentity(action.state_id.?) == graph.state_ids[route.states[i]]);
    }
}
fn verifyPreview(preview: Preview, graph: *const Graph, route: *const ExpectedRoute, project_hash: [64]u8, policy_hash: [64]u8, script_hash: [64]u8) !void {
    try require(same(preview.schema, "bugu.sme.graph-preview-provenance/v1") and same(preview.generator, if (graph.fixed_meter != null) "bugu.sme.graph-fixed-meter-preview/v1" else if (graph.constant_tempo != null) "bugu.sme.graph-constant-tempo-preview/v1" else if (graph.cue_exit_timing) "bugu.sme.graph-cue-preview/v1" else "bugu.sme.graph-preview/v1"));
    try require(same(preview.source_sha256, &project_hash) and same(preview.policy_sha256, &policy_hash) and same(preview.script_sha256, &script_hash));
    try require(preview.graph_edge_count == graph.edge_count);
    try verifyRouteClaimIds(graph, route, preview.route_state_ids, preview.route_edge_ids);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    sha.update("BUGU-SME-GRAPH-PREVIEW-V1");
    const project_digest = try digestBytes(&project_hash);
    const policy_digest = try digestBytes(&policy_hash);
    sha.update(&project_digest);
    sha.update(&policy_digest);
    var count_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &count_bytes, @intCast(route.count), .little);
    sha.update(&count_bytes);
    for (preview.route_state_ids, 0..) |id, i| {
        const state_id = try parseIdentity(id);
        try require(state_id == graph.state_ids[route.states[i]]);
        hashInt(&sha, state_id);
    }
    std.mem.writeInt(u32, &count_bytes, @intCast(route.count - 1), .little);
    sha.update(&count_bytes);
    for (preview.route_edge_ids, 0..) |id, i| {
        const edge_id = try parseIdentity(id);
        try require(edge_id == route.edge_ids[i]);
        hashInt(&sha, edge_id);
    }
    try require(same(preview.route_binding_sha256, &std.fmt.bytesToHex(sha.finalResult(), .lower)));
    try require(preview.covered_edge_ids.len <= graph.edge_count and preview.covers_all_graph_edges == (preview.covered_edge_ids.len == graph.edge_count));
    var previous: u64 = 0;
    for (preview.covered_edge_ids) |id| {
        const edge_id = try parseIdentity(id);
        try require(edge_id > previous and std.mem.indexOfScalar(u64, route.edge_ids[0 .. route.count - 1], edge_id) != null);
        previous = edge_id;
    }
    for (route.edge_ids[0 .. route.count - 1]) |edge_id| {
        var found = false;
        for (preview.covered_edge_ids) |id| if (try parseIdentity(id) == edge_id) {
            found = true;
        };
        try require(found);
    }
}
fn verifyPcm(loaded: *const bank.MusicBank, graph: *const Graph, route: *const ExpectedRoute, decoded: *const Decoded, originals: *const Originals, r: Report, script: Script, wav: Pcm16, overlay: ?*overlay_math.Model) !Metrics {
    const action_count = route.count + 1;
    const transition_count = route.count - 1;
    try require(same(r.schema, if (r.held_loop_boundary) "bugu.sme.scene-loop-witness-report/v1" else "bugu.sme.scene-project-report/v3") and same(r.result, "passed") and r.error_name == null and r.cleanup_error == null);
    try require(r.sample_rate == 48000 and r.channels == 2 and r.rendered_frames == wav.frames and wav.frames <= max_frames);
    try require(r.same_bank and r.same_session and r.worker_started and r.worker_joined and r.session_closed and r.shutdown_resources_observed and r.shutdown_sample_leases == 0 and r.shutdown_live_instances == 0);
    try require(r.provider_binds == 1 and r.provider_unbound == 1 and r.provider_opened == 16 and r.provider_closed == 16 and r.provider_read_attempts > 0 and r.provider_live == 0 and r.provider_destroyed);
    try require(try parseIdentity(r.initial_state_id) == graph.state_ids[graph.initial]);
    try require(r.state_count == graph.count and r.edge_count == graph.edge_count and r.route_state_count == route.count and r.route_edge_count == transition_count and r.expected_action_count == action_count);
    try require(r.resolved_state_ids.len == graph.count and r.resolved_segment_ids.len == graph.count and r.resolved_transition_ids.len == graph.edge_count and r.route_state_ids.len == route.count and r.route_edge_ids.len == transition_count);
    for (r.resolved_state_ids, r.resolved_segment_ids, 0..) |state_id, segment_id, i| {
        try require(try parseIdentity(state_id) == graph.state_ids[i] and try parseIdentity(segment_id) == loaded.tables.segments[graph.segments[i]].key.id);
    }
    for (r.resolved_transition_ids, 0..) |id, i| try require(try parseIdentity(id) == graph.edges[i].id);
    try verifyRouteClaimIds(graph, route, r.route_state_ids, r.route_edge_ids);
    var expected_completions: usize = if (overlay != null) 1 else 0;
    var minimum_peak: usize = 0;
    for (route.states[0..route.count]) |state| {
        expected_completions += graph.track_counts[state];
        minimum_peak = @max(minimum_peak, graph.track_counts[state]);
    }
    try require(r.sfx_absence_observed and r.host_completion_count == r.host_completions.len and r.host_completion_count == expected_completions and r.host_completion_dropped == 0 and r.host_completion_observation_complete and !r.host_completion_capacity_reached and !r.host_completion_loss_exhausted);
    for (r.host_completions, 0..) |completion, index| {
        try require(completion.instance.generation != 0 and completion.reason != .stolen and completion.reason != .rejected);
        for (r.host_completions[0..index]) |prior| try require(prior.instance.index != completion.instance.index or prior.instance.generation != completion.instance.generation);
    }
    try require(r.requests.len == action_count and r.request_accepted == action_count and r.request_terminal == action_count and r.script_actions_completed == action_count and r.stages.len == route.count and r.transitions.len == transition_count);
    try require(r.peak_music_instances >= minimum_peak and r.peak_music_instances <= (if (overlay != null) @as(u32, 9) else @as(u32, 8)) and r.peak_stream_windows >= minimum_peak and r.peak_stream_windows <= 8 and r.overlap_frames == fade_frames);
    if (!r.held_loop_boundary) try verifyScript(script, graph, route) else {
        try require(graph.constant_tempo != null and route.count == 1 and route.states[0] == graph.initial and script.actions.len == 2 and r.loop_boundary_frame != null);
        const boundary = r.stages[0].entry_frame + graph.loop_frames;
        try require(r.loop_boundary_frame.? == boundary and r.stages[0].compare_start_frame < boundary and r.stages[0].compare_end_frame > boundary + 16384 and r.loop_post_boundary_frames == r.stages[0].compare_end_frame - boundary);
    }
    for (r.requests, script.actions, 0..) |request, action, i| {
        try require(request.action_id == action.action_id and same(request.operation, action.action) and request.accepted_count == 1 and request.accepted_control_tick != null and request.accepted_render_frame != null and request.terminal != null and request.terminal_observed_frame != null and request.effective_frame != null and request.settled_frame != null);
        _ = try parseIdentity(request.request_id);
        try require(request.phase_context != null and request.phase_transport_epoch != null and request.phase_plan_id != null and request.phase_plan_epoch != null and request.phase_id != null and request.phase_asset_generation != null);
        try require(try parseIdentity(request.phase_context.?) == try parseIdentity(request.bank_context) and try parseIdentity(request.phase_asset_generation.?) == loaded.metadata.generation);
        _ = try parseIdentity(request.phase_transport_epoch.?);
        _ = try parseIdentity(request.phase_plan_id.?);
        _ = try parseIdentity(request.phase_plan_epoch.?);
        _ = try parseIdentity(request.phase_id.?);
        for (r.requests[0..i]) |prior| try require(!same(request.phase_context.?, prior.phase_context.?) or !same(request.phase_transport_epoch.?, prior.phase_transport_epoch.?) or !same(request.phase_plan_id.?, prior.phase_plan_id.?) or !same(request.phase_plan_epoch.?, prior.phase_plan_epoch.?) or !same(request.phase_id.?, prior.phase_id.?) or !same(request.phase_asset_generation.?, prior.phase_asset_generation.?));
        try require(try parseIdentity(request.asset_generation) == loaded.metadata.generation and try parseIdentity(request.bank_context) == try parseIdentity(r.requests[0].bank_context));
        try require(same(request.terminal.?, "executed") and request.input_order == null);
        try require(action.at_frame <= request.submitted_frame and request.submitted_frame <= request.accepted_render_frame.? and request.accepted_render_frame.? <= request.effective_frame.? and request.effective_frame.? <= request.terminal_observed_frame.? and request.terminal_observed_frame.? <= request.settled_frame.? and request.settled_frame.? <= action.deadline_frame and request.settled_frame.? <= wav.frames);
        if (i > 0) try require(try parseIdentity(request.request_id) > try parseIdentity(r.requests[i - 1].request_id) and request.submitted_frame >= r.requests[i - 1].settled_frame.?);
    }
    var metrics: Metrics = .{};
    for (0..wav.frames) |frame| for (0..2) |channel| {
        const sample = wav.raw(frame, channel);
        const inside_overlay = if (overlay) |value| frame >= value.start and frame < value.start + value.frames else false;
        // Only the explicitly verified overlay span may introduce clipping.
        // Legacy and excluded scene boundary regions retain the old gate.
        if (!inside_overlay) try require(sample != std.math.minInt(i16) and sample != std.math.maxInt(i16)) else try require(sample != std.math.minInt(i16));
    };
    for (r.stages, 0..) |stage, index| {
        const state = route.states[index];
        try require(same(r.requests[index].phase_transport_epoch.?, stage.transport_epoch));
        try require(stage.entry_frame == r.requests[index].effective_frame.? and try parseIdentity(stage.state_id) == graph.state_ids[state] and stage.track_count == graph.track_counts[state]);
        try require(try parseIdentity(stage.segment_id) == loaded.tables.segments[graph.segments[state]].key.id and try parseIdentity(stage.asset_generation) == loaded.metadata.generation and try parseIdentity(stage.transport_epoch) == try parseIdentity(r.stages[0].transport_epoch));
        try require(stage.compare_start_frame == stage.entry_frame + (if (index == 0) @as(u64, 1024) else fade_frames));
        const end = if (index + 1 < route.count) r.stages[index + 1].entry_frame else r.requests[route.count].submitted_frame;
        try require(stage.compare_end_frame == end and stage.compare_start_frame <= end and end <= wav.frames);
        if (stage.compare_start_frame < end) metrics.stable_regions_compared += 1 else metrics.empty_stable_regions += 1;
        for (@intCast(stage.compare_start_frame)..@intCast(end)) |frame| {
            const cursor = sourceCursor(@as(u64, frame) - stage.entry_frame, graph.loop_frames);
            try compare(&metrics, try decoded.stereo(graph, state, cursor), try originals.stereo(graph, state, cursor), wav, frame, overlay);
            if (index == 0) metrics.source_frames_compared += 1 else metrics.target_frames_compared += 1;
        }
    }
    for (r.transitions, 0..) |transition, index| {
        const source = r.stages[index];
        const target = r.stages[index + 1];
        const from = route.states[index];
        const to = route.states[index + 1];
        const overlap_end = try std.math.add(u64, transition.onset_frame, fade_frames);
        try require(target.entry_frame >= source.entry_frame and sourceCursor(target.entry_frame - source.entry_frame, graph.loop_frames) == graph.exit_frames[from] and transition.onset_frame == target.entry_frame and transition.overlap_frames == fade_frames);
        try require(try parseIdentity(transition.edge_id) == route.edge_ids[index] and try parseIdentity(transition.request_id) == try parseIdentity(r.requests[index + 1].request_id));
        try require(try parseIdentity(transition.from_state) == graph.state_ids[from] and try parseIdentity(transition.to_state) == graph.state_ids[to]);
        try require(same(transition.source_segment, source.segment_id) and same(transition.target_segment, target.segment_id));
        try require(transition.retired_groups_at_onset > 0 and transition.settled_window_count == graph.track_counts[to] and transition.settled_frame == r.requests[index + 1].settled_frame.? and transition.settled_frame >= overlap_end and transition.settled_frame <= overlap_end + 8192 + 255 and transition.settled_frame <= script.actions[index + 1].deadline_frame);
        try require(r.requests[index + 2].submitted_frame >= transition.settled_frame and overlap_end <= wav.frames);
        // Independent capture-before-update arithmetic; reset at each real edge.
        const step: f32 = @as(f32, 1) / @as(f32, @floatFromInt(fade_frames));
        var outgoing: f32 = 1;
        var incoming: f32 = 0;
        for (0..fade_frames) |elapsed| {
            const frame: usize = @intCast(transition.onset_frame + elapsed);
            const source_cursor = sourceCursor(@as(u64, frame) - source.entry_frame, graph.loop_frames);
            const target_cursor = sourceCursor(elapsed, graph.loop_frames);
            const expected = (try decoded.stereo(graph, from, source_cursor)) * outgoing + (try decoded.stereo(graph, to, target_cursor)) * incoming;
            const original = (try originals.stereo(graph, from, source_cursor)) * outgoing + (try originals.stereo(graph, to, target_cursor)) * incoming;
            try compare(&metrics, expected, original, wav, frame, overlay);
            metrics.overlap_frames_compared += 1;
            metrics.overlap_samples_compared += 2;
            outgoing += -step;
            incoming += step;
        }
    }
    const compared_frames = metrics.source_frames_compared + metrics.overlap_frames_compared + metrics.target_frames_compared;
    try require(compared_frames <= wav.frames and metrics.compared_samples > 0);
    metrics.excluded_boundary_frames = wav.frames - compared_frames;
    metrics.excluded_startup_frames = r.stages[0].compare_start_frame;
    metrics.excluded_stop_and_shutdown_frames = wav.frames - r.requests[route.count].submitted_frame;
    try require(metrics.excluded_boundary_frames == metrics.excluded_startup_frames + metrics.excluded_stop_and_shutdown_frames);
    try require(metrics.stable_regions_compared + metrics.empty_stable_regions == route.count and metrics.overlap_frames_compared == transition_count * fade_frames and metrics.overlap_samples_compared == transition_count * fade_frames * 2);
    metrics.original_pcm_rms_error = @sqrt(metrics.original_pcm_sum_squared_error / @as(f64, @floatFromInt(metrics.original_pcm_compared_samples)));
    return metrics;
}
const Arguments = struct {
    bundle_dir: []const u8,
    project_dir: []const u8,
    output_dir: []const u8,
    oracle_report: []const u8,
    expected_route: []const u8,
    expected_state_track_counts: ?[]const u8 = null,
    expected_exit_ticks: ?[]const u8 = null,
    expected_bpm: ?u32 = null,
    expected_held_loop: bool = false,
    expected_fixed_meter: bool = false,
    expected_layer: ?[]const u8 = null,
    expected_gain_db: ?i8 = null,
    expected_segment: ?[]const u8 = null,
    expected_sound: ?[]const u8 = null,
};
fn arguments(init: std.process.Init) !Arguments {
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer it.deinit();
    _ = it.next();
    var values: [14]?[]const u8 = @splat(null);
    const flags = [_][]const u8{ "--bundle", "--project", "--output-dir", "--report", "--expected-route", "--expected-layer", "--expected-gain-db", "--expected-segment", "--expected-sound", "--expected-state-track-counts", "--expected-exit-ticks", "--expected-bpm", "--expected-held-loop", "--expected-meter" };
    while (it.next()) |flag| {
        const index = for (flags, 0..) |name, i| {
            if (same(flag, name)) break i;
        } else return error.UnexpectedArgument;
        if (values[index] != null) return error.DuplicateArgument;
        const value = it.next() orelse return error.MissingArgumentValue;
        if (value.len == 0) return error.EmptyArgument;
        values[index] = try a.dupe(u8, value);
    }
    for (values[0..5]) |v| if (v == null) return error.MissingArgument;
    if ((values[5] == null) != (values[6] == null)) return error.MissingExpectedGainPair;
    if ((values[7] == null) != (values[8] == null) or (values[7] != null and values[5] == null)) return error.MissingExpectedMembershipPair;
    const gain: ?i8 = if (values[6]) |v| try std.fmt.parseInt(i8, v, 10) else null;
    if (gain) |value| if (value < -60 or value > 0) return error.InvalidExpectedGain;
    if (values[12]) |v| if (!same(v, "true")) return error.InvalidHeldLoopExpectation;
    if (values[13]) |v| if (!same(v, "6/8")) return error.InvalidExpectedMeter;
    return .{ .expected_fixed_meter = values[13] != null, .expected_bpm = if (values[11]) |v| try std.fmt.parseInt(u32, v, 10) else null, .expected_held_loop = values[12] != null, .bundle_dir = values[0].?, .project_dir = values[1].?, .output_dir = values[2].?, .oracle_report = values[3].?, .expected_route = values[4].?, .expected_layer = values[5], .expected_gain_db = gain, .expected_segment = values[7], .expected_sound = values[8], .expected_state_track_counts = values[9], .expected_exit_ticks = values[10] };
}
const Evidence = struct {
    constant_tempo: ?TempoFacts = null,
    fixed_meter: ?FixedMeterFacts = null,
    held_loop_boundary_pcm_verified: bool = false,
    loop_boundary_frame: ?u64 = null,
    loop_post_boundary_frames_compared: u64 = 0,
    schema: []const u8 = "bugu.sme.scene-project-oracle/v3",
    result: []const u8 = "failed",
    error_name: ?[]const u8 = null,
    bank_sha256: ?[64]u8 = null,
    report_sha256: ?[64]u8 = null,
    script_sha256: ?[64]u8 = null,
    policy_sha256: ?[64]u8 = null,
    preview_sha256: ?[64]u8 = null,
    output_artifacts_sha256: ?[64]u8 = null,
    wav_sha256: ?[64]u8 = null,
    manifest_sha256: ?[64]u8 = null,
    project_sha256: ?[64]u8 = null,
    expected_route_sha256: ?[64]u8 = null,
    metrics: ?Metrics = null,
    pcm_abs_tolerance: f64 = pcm_tolerance,
    raw_original_pcm_error_is_acceptance_gate: bool = false,
    lossless_original_pcm_equality_proven: bool = false,
    original_pcm_comparison_scope: []const u8 = "non-gating lossy Opus statistics; exact source and normalized hashes plus all 32 complete quality records are mandatory; strict independent codec PCM gate is unchanged",
    complete_quality_reports_verified: bool = false,
    quality_records_verified: bool = false,
    quality_measurements_independently_recomputed: bool = false,
    quality_verification_scope: []const u8 = "wire-record consistency and PCM identity binding only; true peak, LUFS, DC, RMS and loop measurements are not independently rescanned",
    quality_reports_verified: usize = 0,
    independent_decoded_pcm_quality_hashes_verified: bool = false,
    quality_sources: []const QualityEvidence = &.{},
    independently_pinned_quality_policy_sha256: [64]u8 = std.fmt.bytesToHex(expected_quality_policy_hash, .lower),
    independently_pinned_import_policy_sha256: [64]u8 = std.fmt.bytesToHex(expected_import_policy_hash, .lower),
    independently_pinned_opus_profile_sha256: [64]u8 = std.fmt.bytesToHex(expected_opus_profile_hash, .lower),
    fixed_media_profiles_verified: bool = false,
    codec_profile_scope: []const u8 = "independent fixed-profile declaration and real mono packet geometry (960 frames, 160 bytes); not encoder-internal setting proof, re-encoding proof or subjective fidelity",
    encoder_settings_independently_proven: bool = false,
    audio_reencoded_for_comparison: bool = false,
    requested_allocator_capacity_bytes: usize = allocator_bytes,
    requested_allocator_consumed_bytes: usize = 0,
    complete_five_file_bundle_inventory_verified: bool = false,
    complete_seven_file_output_inventory_verified: bool = false,
    output_artifact_hashes_verified: bool = false,
    source_hashes_verified_against_manifest_and_project: bool = false,
    source_normalized_pcm_hashes_verified: bool = false,
    author_sound_paths_verified: bool = false,
    all_sixteen_original_sources_decoded: bool = false,
    all_sixteen_bank_sources_decoded: bool = false,
    explicit_expected_route_verified: bool = false,
    expected_route_author_ids: []const []const u8 = &.{},
    actual_state_track_counts: []const usize = &.{},
    expected_state_track_counts: ?[]const u8 = null,
    expected_exit_ticks: ?[]const u8 = null,
    expected_state_track_counts_verified: bool = false,
    expected_exit_ticks_verified: bool = false,
    cue_timing_profile: bool = false,
    source_cue_ticks_verified: bool = false,
    actual_exit_frames: ?[]const u64 = null,
    graph_state_count: usize = 0,
    graph_edge_count: usize = 0,
    actual_stage_count: usize = 0,
    actual_edge_count: usize = 0,
    actual_action_count: usize = 0,
    expected_overlap_frames: usize = 0,
    full_overlap_pcm_compared: bool = false,
    linear_ramp_model: []const u8 = "independent capture-before-update f32 accumulation; no production helper",
    native_codec_malloc_and_stack_included: bool = false,
    predicted_from_runtime_mixer: bool = false,
    waveform_fitted_alignment_or_gain: bool = false,
    expected_layer: ?[]const u8 = null,
    expected_layer_gain_db: ?i8 = null,
    expected_layer_gain_verified: bool = false,
    expected_segment: ?[]const u8 = null,
    expected_sound: ?[]const u8 = null,
    expected_layer_membership_verified: bool = false,
    static_layer_gain_model: []const u8 = "independent f64 pow(10, authored_bank_db/20); bounded integer -60..0 dB",
    full_boundary_pcm_compared: bool = false,
    excluded_boundary_reason: []const u8 = "initial readiness/start envelope and stop/shutdown envelope are excluded; every steady and crossfade frame is included",
};
const bundle_files = [_][]const u8{ "bank.smebank", "scene-policy.json", "scene-script.json", "preview-provenance.json", "manifest.json" };
pub const output_files = [_][]const u8{ "output.wav", "script.json", "bundle-manifest.json", "scene-policy.json", "preview-provenance.json", "report.json", "artifacts.json" };
fn inventory(root: []const u8, names: []const []const u8) !void {
    return inventoryMode(root, names, false);
}
fn inventoryMode(root: []const u8, names: []const []const u8, outer: bool) !void {
    try require(std.fs.path.isAbsolute(root));
    var current = try std.Io.Dir.cwd().openDir(io, "/", .{ .follow_symlinks = false, .iterate = true });
    defer current.close(io);
    var parts = std.mem.splitScalar(u8, root, '/');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        try require(!same(part, ".") and !same(part, ".."));
        const next = try current.openDir(io, part, .{ .follow_symlinks = false, .iterate = true });
        current.close(io);
        current = next;
    }
    try require(names.len <= 16);
    var seen: [16]bool = @splat(false);
    var iterator = current.iterate();
    while (try iterator.next(io)) |entry| {
        const index = for (names, 0..) |name, i| {
            if (same(name, entry.name)) break i;
        } else return error.UnexpectedBundleEntry;
        try require(!seen[index]);
        if (outer and same(entry.name, "scene")) try require(entry.kind == .directory) else try require(entry.kind == .file);
        seen[index] = true;
    }
    for (seen[0..names.len]) |yes| try require(yes);
}
fn payload(root: []const u8, descriptor: Payload, name: []const u8, limit: usize) ![]u8 {
    try require(same(descriptor.file, name));
    const bytes = try child(root, name, limit);
    try require(bytes.len == descriptor.bytes and same(&hashHex(bytes), descriptor.sha256));
    return bytes;
}
fn originalPcmHash(pcm: Pcm16) [64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (0..pcm.frames) |frame| {
        const sample: f32 = @as(f32, @floatFromInt(pcm.raw(frame, 0))) / 32768.0;
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, @bitCast(sample), .little);
        hash.update(&bytes);
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}
fn readExpectedRoute(value: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, value, " \r\n\t");
    if (trimmed.len > 0 and trimmed[0] == '[') {
        try require(value.len <= 16 * 1024);
        return value;
    }
    try require(std.fs.path.isAbsolute(value));
    const parent = std.fs.path.dirname(value) orelse return error.InvalidExpectedRouteFile;
    return child(parent, std.fs.path.basename(value), 16 * 1024);
}
const MixedReport = struct { schema: []const u8, scene: Report, overlay: overlay_math.Receipt };
const OverlayPackage = struct {
    bpm: ?u32 = null,
    envelope: []const u8,
    project: []const u8,
    definition_bytes: []const u8,
    audio: []const u8,
    definition: overlay_math.Definition,
    trigger_at_frame: u64,
    scene_manifest: []const u8,
    evidence: *overlay_math.Evidence,
};
const mixed_output_files = output_files ++ [_][]const u8{ "envelope.json", "project.toml", "overlay.json", "overlay.wav" };
fn metadataMatches(bytes: []const u8, expected: []const u8) !void {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var active = false;
    var id: ?[]const u8 = null;
    var value: ?[]const u8 = null;
    var found: usize = 0;
    var optional = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (std.mem.startsWith(u8, line, "[[")) {
            if (active and id != null and same(id.?, "bugu.stinger-overlay.v1")) {
                try require(optional and value != null and same(value.?, expected));
                found += 1;
            }
            active = same(line, "[[author_metadata]]");
            id = null;
            value = null;
            optional = false;
            continue;
        }
        if (!active or line.len == 0 or line[0] == '#') continue;
        const split = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidOverlayMetadata;
        const key = std.mem.trim(u8, line[0..split], " \t");
        if (same(key, "id")) {
            try require(id == null);
            id = try sourceString(a, line[split + 1 ..]);
            if (same(id.?, "bugu.fixed-sidechain.v1")) return error.SidechainRequiresExplicitBundle;
        }
        if (same(key, "value")) {
            try require(value == null);
            value = try sourceString(a, line[split + 1 ..]);
        }
        if (same(key, "optional")) {
            const raw_value = line[split + 1 ..];
            const boolean = std.mem.trim(u8, raw_value[0..(std.mem.indexOfScalar(u8, raw_value, '#') orelse raw_value.len)], " \t");
            try require(!optional and same(boolean, "true"));
            optional = true;
        }
    }
    if (active and id != null and same(id.?, "bugu.stinger-overlay.v1")) {
        try require(optional and value != null and same(value.?, expected));
        found += 1;
    }
    try require(found == 1);
}
fn readOverlayPackage(args: Arguments, detail: *overlay_math.Evidence, comptime constant: bool) !OverlayPackage {
    try inventoryMode(args.bundle_dir, &.{ "envelope.json", "project.toml", "overlay.json", "overlay.wav", "scene" }, true);
    const envelope = try child(args.bundle_dir, "envelope.json", 16 * 1024);
    const parsed = try strictJson(if (constant) tempo_overlay_math.Manifest else overlay_math.Manifest, envelope);
    defer parsed.deinit();
    const manifest = parsed.value;
    try require(same(manifest.schema, if (constant) "bugu.sme.scene-constant-tempo-stinger-bundle/v1" else "bugu.sme.scene-stinger-bundle/v1") and same(manifest.profile, if (constant) "offline_constant_tempo_v3_resident_stinger_v1" else "offline_fixed_v3_resident_stinger_v1"));
    if (constant) {
        try require(args.expected_bpm != null and manifest.bpm == args.expected_bpm.?);
        _ = try tempo_overlay_math.barFrames(manifest.bpm);
    } else try require(args.expected_bpm == null);
    try require(manifest.max_real_voices == 9 and manifest.max_groups == 3 and manifest.max_stingers == 1 and manifest.trigger_at_frame > 0 and manifest.trigger_at_frame < max_frames and manifest.trigger_at_frame % 256 == 0);
    const project_bytes = try payload(args.bundle_dir, .{ .file = manifest.project.file, .bytes = manifest.project.bytes, .sha256 = manifest.project.sha256 }, "project.toml", 128 * 1024);
    const definition_bytes = try payload(args.bundle_dir, .{ .file = manifest.overlay.file, .bytes = manifest.overlay.bytes, .sha256 = manifest.overlay.sha256 }, "overlay.json", 4096);
    const audio_bytes = try payload(args.bundle_dir, .{ .file = manifest.audio.file, .bytes = manifest.audio.bytes, .sha256 = manifest.audio.sha256 }, "overlay.wav", 96044);
    const scene_manifest = try payload(args.bundle_dir, .{ .file = manifest.scene_manifest.file, .bytes = manifest.scene_manifest.bytes, .sha256 = manifest.scene_manifest.sha256 }, "scene/manifest.json", 64 * 1024);
    try metadataMatches(project_bytes, definition_bytes);
    const definition = try strictJson(overlay_math.Definition, definition_bytes);
    defer definition.deinit();
    const d = definition.value;
    try require(same(d.schema, "bugu.sme.stinger-overlay-author/v1") and d.frames > 0 and d.frames <= 48000);
    _ = try parseIdentity(d.stinger_id);
    try relative(d.source_path);
    try require(std.mem.endsWith(u8, d.source_path, ".wav") and d.source_path.len <= 255);
    const pcm = try Pcm16.parse(audio_bytes, 1);
    try require(pcm.frames == d.frames and same(&hashHex(audio_bytes), d.audio_sha256));
    const actual_project = try child(args.project_dir, "project.toml", 128 * 1024);
    try require(same(actual_project, project_bytes));
    const actual_audio = try child(args.project_dir, d.source_path, 96044);
    try require(same(actual_audio, audio_bytes));
    // Own copied strings independently of temporary JSON parse storage.
    var def = d;
    def.schema = try a.dupe(u8, d.schema);
    def.stinger_id = try a.dupe(u8, d.stinger_id);
    def.source_path = try a.dupe(u8, d.source_path);
    def.audio_sha256 = try a.dupe(u8, d.audio_sha256);
    def.sync = try a.dupe(u8, d.sync);
    detail.source_metadata_and_audio_binding_verified = true;
    detail.exact_outer_inventory_verified = true;
    detail.independently_decoded_frames = pcm.frames;
    return .{ .bpm = if (constant) manifest.bpm else null, .envelope = envelope, .project = project_bytes, .definition_bytes = definition_bytes, .audio = audio_bytes, .definition = def, .trigger_at_frame = manifest.trigger_at_frame, .scene_manifest = scene_manifest, .evidence = detail };
}
fn verifyOverlayTempo(loaded: *const bank.MusicBank, expected_bpm: ?u32) !void {
    const bpm = expected_bpm orelse 120;
    const bar_frames = try tempo_overlay_math.barFrames(bpm);
    const divisor = std.math.gcd(@as(u32, 3000), bpm);
    const t = loaded.tables;
    try require(t.tempos.len == 1 and t.tempo_spans.len == 1 and t.tempo_queries.len == 1 and t.tempo_meters.len == 1);
    const tempo = t.tempos[0];
    const span = t.tempo_spans[0];
    const query = t.tempo_queries[0];
    const meter = t.tempo_meters[0];
    try require(tempo.ppq == 960 and tempo.pickup_ticks == 0 and tempo.loop_present == 1 and tempo.loop_start_tick == 0 and tempo.loop_end_tick % 3840 == 0);
    try require(span.start_milli_bpm == bpm * 1000 and span.end_milli_bpm == bpm * 1000 and span.curve == .constant and span.numerator == 4 and span.denominator == 4);
    try require(query.kind == .rational and query.start_tick == 0 and query.origin_numerator == 0 and query.step_numerator == 3000 / divisor and query.denominator == bpm / divisor);
    try require(meter.tick == 0 and meter.numerator == 4 and meter.denominator == 4);
    try require(tempo.beats.count > 0 and tempo.bars.count > 0);
    for (t.beats[tempo.beats.first..][0..tempo.beats.count], 0..) |beat, i| try require(beat.frame == i * (bar_frames / 4) and beat.tick == i * 960);
    for (t.bars[tempo.bars.first..][0..tempo.bars.count], 0..) |bar, i| try require(bar.frame == i * bar_frames and bar.tick == i * 3840);
    for (t.segments) |segment| try require(segment.tempo == 0);
}
fn overlayModel(package: *OverlayPackage, fact: overlay_math.Receipt, r: Report, loaded: *const bank.MusicBank) !overlay_math.Model {
    try verifyOverlayTempo(loaded, package.bpm);
    const d = package.definition;
    try require(same(fact.envelope_sha256, &hashHex(package.envelope)) and same(fact.definition_sha256, &hashHex(package.definition_bytes)) and same(fact.audio_sha256, &hashHex(package.audio)));
    try require((try parseIdentity(fact.event_id)) == (try parseIdentity(d.stinger_id)) and same(fact.sync, d.sync));
    try require(fact.requested_frame == package.trigger_at_frame and fact.submitted_frame == fact.requested_frame and fact.accepted_frame == fact.submitted_frame);
    try require(fact.ticket_serial == 1 and fact.binding_serial == 1 and fact.device_epoch != 0 and fact.accepted_control_tick != 0);
    try require(fact.real_voice_budget == 9 and fact.group_budget == 3 and fact.stinger_budget == 1);
    try require(r.stages.len > 0 and r.requests.len > 1);
    const start = if (package.bpm) |bpm| try tempo_overlay_math.onset(bpm, r.stages[0].entry_frame, fact.accepted_frame, d.sync) else try overlay_math.onset(r.stages[0].entry_frame, fact.accepted_frame, d.sync);
    const end = try std.math.add(u64, start, d.frames);
    try require(fact.effective_frame == start and fact.preparation_failure == null and same(fact.terminal_reason, "natural") and fact.boundary_frame == end and fact.last_sample_frame == end - 1);
    try require(start > r.stages[0].compare_start_frame and end < r.requests[r.requests.len - 1].submitted_frame and end <= fact.drained_observed_frame and fact.drained_observed_frame <= r.rendered_frames and fact.acknowledged);
    try require(try parseIdentity(fact.asset_generation) == loaded.metadata.generation and same(fact.asset_generation, fact.phase_asset_generation) and same(fact.transport_epoch, fact.phase_transport_epoch) and same(fact.phase_context, r.requests[0].bank_context));
    _ = try parseIdentity(fact.transport_epoch);
    _ = try parseIdentity(fact.phase_plan_id);
    _ = try parseIdentity(fact.phase_plan_epoch);
    _ = try parseIdentity(fact.phase_id);
    for (r.requests) |request| {
        try require(request.phase_plan_id != null);
        try require(!same(fact.phase_plan_id, request.phase_plan_id.?));
    }
    // The new narrow API rejects trigger requests inside an in-progress fade.
    for (r.transitions) |transition| try require(fact.submitted_frame < transition.onset_frame or fact.submitted_frame >= transition.settled_frame);
    package.evidence.independently_derived_onset = start;
    package.evidence.natural_terminal_verified = true;
    package.evidence.generation_identity_verified = true;
    package.evidence.actual_drain_and_ack_verified = true;
    return .{ .payload = package.audio[44..], .start = start, .frames = d.frames, .evidence = package.evidence };
}
fn verify(args: Arguments, evidence: *Evidence, overlay: ?*OverlayPackage) !void {
    try inventory(args.bundle_dir, &bundle_files);
    try inventory(args.output_dir, if (overlay != null) &mixed_output_files else &output_files);
    evidence.complete_seven_file_output_inventory_verified = overlay == null;
    evidence.complete_five_file_bundle_inventory_verified = true;
    const manifest_bytes = try child(args.bundle_dir, "manifest.json", 64 * 1024);
    if (overlay) |value| try require(same(manifest_bytes, value.scene_manifest));
    evidence.manifest_sha256 = hashHex(manifest_bytes);
    const manifest_parsed = try strictJson(Manifest, manifest_bytes);
    defer manifest_parsed.deinit();
    const manifest = manifest_parsed.value;
    try require(same(manifest.schema, "bugu.sme.scene-bundle/v3") and (same(manifest.profile, "bounded_directed_scene_v3") or same(manifest.profile, "bounded_directed_cue_exit_v1") or same(manifest.profile, "bounded_directed_constant_tempo_v1") or same(manifest.profile, "bounded_directed_fixed_meter_v1")) and manifest.quantum_frames == quantum_frames and manifest.fade_frames == fade_frames);
    const bytes = try payload(args.bundle_dir, manifest.bank, "bank.smebank", max_bank_bytes);
    evidence.bank_sha256 = hashHex(bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    const timed = same(manifest.profile, "bounded_directed_cue_exit_v1");
    const constant = same(manifest.profile, "bounded_directed_constant_tempo_v1");
    const fixed_meter = same(manifest.profile, "bounded_directed_fixed_meter_v1");
    try require(fixed_meter == (manifest.fixed_meter != null) and fixed_meter == args.expected_fixed_meter);
    if (fixed_meter) try require(overlay == null and !timed);
    try require(constant == (manifest.constant_tempo != null) and constant == (args.expected_bpm != null));
    if (manifest.constant_tempo) |f| try require(f.bpm == args.expected_bpm.?);
    if (overlay) |package| try require(constant == (package.bpm != null));
    if (args.expected_held_loop) try require(constant and overlay == null);
    var manifest_tree = try std.json.parseFromSlice(std.json.Value, a, manifest_bytes, .{});
    defer manifest_tree.deinit();
    try require(manifest_tree.value.object.contains("constant_tempo") == constant);
    try require(manifest_tree.value.object.contains("fixed_meter") == fixed_meter);
    if (manifest.fixed_meter) |f| {
        try validateFixedMeter(f);
        evidence.fixed_meter = f;
    }
    if (overlay != null) try require(!timed);
    if (manifest.constant_tempo) |f| {
        try validateTempo(f);
        evidence.constant_tempo = f;
    }
    const graph = try expectBankTempo(&loaded, timed, manifest.constant_tempo, manifest.fixed_meter);
    evidence.cue_timing_profile = timed;
    evidence.actual_exit_frames = try a.dupe(u64, graph.exit_frames[0..graph.count]);
    try require(manifest.states.len == graph.count and manifest.edges.len == graph.edge_count and try parseIdentity(manifest.initial_state_id) == graph.state_ids[graph.initial]);
    try require(same(manifest.content_sha256, &std.fmt.bytesToHex(loaded.content_hash, .lower)) and same(manifest.platform_profile_sha256, &std.fmt.bytesToHex(loaded.tables.platforms[loaded.metadata.profile].profile_hash, .lower)));
    for (manifest.states, 0..) |state, i| try require(try parseIdentity(state.id) == graph.state_ids[i] and try parseIdentity(state.segment_id) == loaded.tables.segments[graph.segments[i]].key.id and state.track_count == graph.track_counts[i]);
    for (manifest.edges, 0..) |edge, i| try require(try parseIdentity(edge.id) == graph.edges[i].id and try parseIdentity(edge.from) == graph.state_ids[graph.edges[i].from] and try parseIdentity(edge.to) == graph.state_ids[graph.edges[i].to]);
    if (args.expected_exit_ticks) |ticks| {
        evidence.expected_exit_ticks = ticks;
        var parts = std.mem.splitScalar(u8, ticks, ',');
        for (graph.exit_frames[0..graph.count]) |actual| {
            const token = parts.next() orelse return error.ExpectedExitTickMismatch;
            const tick = std.fmt.parseInt(u64, token, 10) catch return error.ExpectedExitTickMismatch;
            if ((if (fixed_meter) tick != 2880 else (tick < 2880 or tick > 4608)) or tick * 25 != actual) return error.ExpectedExitTickMismatch;
        }
        if (parts.next() != null) return error.ExpectedExitTickMismatch;
        evidence.expected_exit_ticks_verified = true;
    }
    evidence.graph_state_count = graph.count;
    evidence.graph_edge_count = graph.edge_count;
    evidence.actual_state_track_counts = try a.dupe(usize, graph.track_counts[0..graph.count]);
    if (args.expected_state_track_counts) |counts| {
        evidence.expected_state_track_counts = counts;
        var parts = std.mem.splitScalar(u8, counts, ',');
        for (graph.track_counts[0..graph.count]) |actual| {
            const token = parts.next() orelse return error.ExpectedTrackCountMismatch;
            if (token.len != 1 or token[0] < '1' or token[0] > '4' or token[0] - '0' != actual) return error.ExpectedTrackCountMismatch;
        }
        if (parts.next() != null) return error.ExpectedTrackCountMismatch;
        evidence.expected_state_track_counts_verified = true;
    }
    const route_bytes = try readExpectedRoute(args.expected_route);
    evidence.expected_route_sha256 = hashHex(route_bytes);
    const names = try strictJson([]const []const u8, route_bytes);
    defer names.deinit();
    const route = try resolveExpectedRoute(&graph, names.value);
    const owned_names = try a.alloc([]const u8, names.value.len);
    for (names.value, 0..) |name, i| owned_names[i] = try a.dupe(u8, name);
    evidence.expected_route_author_ids = owned_names;
    evidence.actual_stage_count = route.count;
    evidence.actual_edge_count = route.count - 1;
    evidence.actual_action_count = route.count + 1;
    evidence.expected_overlap_frames = (route.count - 1) * fade_frames;
    if (args.expected_layer) |name| {
        evidence.expected_layer = name;
        evidence.expected_layer_gain_db = args.expected_gain_db;
        const layer = try findName(loaded.tables, loaded.tables.layers, name);
        try require(loaded.tables.layers[layer].gain_db == @as(f32, @floatFromInt(args.expected_gain_db.?)));
        evidence.expected_layer_gain_verified = true;
        if (args.expected_segment) |segment| {
            evidence.expected_segment = segment;
            evidence.expected_sound = args.expected_sound;
            const target = try findName(loaded.tables, loaded.tables.segments, segment);
            const sound = try findName(loaded.tables, loaded.tables.sounds, args.expected_sound.?);
            try require(loaded.tables.layers[layer].segment == target and loaded.tables.layers[layer].sound == sound);
            const range = loaded.tables.segments[target].layers;
            try require(layer >= range.first and layer - range.first < range.count);
            evidence.expected_layer_membership_verified = true;
        }
    }
    const project_bytes = try child(args.project_dir, "project.toml", 128 * 1024);
    evidence.project_sha256 = hashHex(project_bytes);
    try require(same(manifest.project_sha256, &evidence.project_sha256.?));
    const policy_bytes = try payload(args.bundle_dir, manifest.policy, "scene-policy.json", 16 * 1024);
    evidence.policy_sha256 = hashHex(policy_bytes);
    const policy = try strictJson(Policy, policy_bytes);
    defer policy.deinit();
    try verifyPolicy(policy.value, timed, manifest.constant_tempo, manifest.fixed_meter);
    var policy_tree = try std.json.parseFromSlice(std.json.Value, a, policy_bytes, .{});
    defer policy_tree.deinit();
    try require(policy_tree.value.object.count() == @as(usize, if (fixed_meter) 9 else if (constant) 5 else 4));
    const script_bytes = try payload(args.bundle_dir, manifest.script, "scene-script.json", 16 * 1024);
    evidence.script_sha256 = hashHex(script_bytes);
    const script = try strictJson(Script, script_bytes);
    defer script.deinit();
    try verifyScript(script.value, &graph, &route);
    try canonicalJson(script.value, script_bytes);
    const preview_bytes = try payload(args.bundle_dir, manifest.preview_provenance, "preview-provenance.json", 16 * 1024);
    evidence.preview_sha256 = hashHex(preview_bytes);
    const preview = try strictJson(Preview, preview_bytes);
    defer preview.deinit();
    try canonicalJson(preview.value, preview_bytes);
    try verifyPreview(preview.value, &graph, &route, evidence.project_sha256.?, evidence.policy_sha256.?, evidence.script_sha256.?);
    evidence.explicit_expected_route_verified = true;
    if (timed or constant) {
        try verifySourceCueTicks(project_bytes, &loaded);
        evidence.source_cue_ticks_verified = true;
    }
    const catalog = try sourceCatalog(a, project_bytes);
    try require(same(catalog.initial_state, graph.names[graph.initial]));
    for (manifest.sources, 0..) |source, i| {
        const id = try parseIdentity(source.sound_id);
        _ = try digestBytes(source.sha256);
        for (manifest.sources[0..i]) |prior| {
            try require(id != try parseIdentity(prior.sound_id));
            try require(!same(source.path, prior.path));
        }
    }
    var originals: Originals = .{};
    var seen: [16]bool = @splat(false);
    for (manifest.sources) |source| {
        try relative(source.path);
        const sound_id = try parseIdentity(source.sound_id);
        var found: ?usize = null;
        for (loaded.tables.sounds, 0..) |sound, i| if (sound.key.id == sound_id) {
            found = i;
        };
        const index = found orelse return error.UnknownManifestSound;
        try require(index < 16 and !seen[index]);
        seen[index] = true;
        const name = try bank.string(loaded.tables, loaded.tables.sounds[index].key.name);
        try verifySourceMapping(&catalog, name, source.path);
        const sound = loaded.tables.sounds[index];
        const imported = loaded.tables.import_reports[sound.import_report];
        const original = try child(args.project_dir, source.path, 4 * 1024 * 1024);
        try verifyContentHash(original, source.bytes, source.sha256);
        const pcm = try verifySourceImportFrames(original, sound, imported, graph.loop_frames);
        originals.pcm[index] = pcm;
    }
    for (seen) |yes| try require(yes);
    evidence.source_hashes_verified_against_manifest_and_project = true;
    evidence.source_normalized_pcm_hashes_verified = true;
    evidence.author_sound_paths_verified = true;
    evidence.all_sixteen_original_sources_decoded = true;
    const report_bytes = try child(args.output_dir, "report.json", max_report_bytes);
    evidence.report_sha256 = hashHex(report_bytes);
    const parsed = if (overlay == null) try receiptJson(Report, report_bytes) else null;
    defer if (parsed) |value| value.deinit();
    const mixed = if (overlay != null) try receiptJson(MixedReport, report_bytes) else null;
    defer if (mixed) |value| value.deinit();
    if (mixed) |value| try require(same(value.value.schema, if (overlay.?.bpm != null) "bugu.sme.scene-constant-tempo-stinger-report/v1" else "bugu.sme.scene-stinger-report/v1"));
    const r = if (mixed) |value| value.value.scene else parsed.?.value;
    try require(r.held_loop_boundary == args.expected_held_loop);
    if (manifest.constant_tempo) |f| {
        try require(r.constant_tempo != null);
        try validateTempo(r.constant_tempo.?);
        try require(r.constant_tempo.?.bpm == f.bpm);
    } else try require(r.constant_tempo == null);
    if (manifest.fixed_meter) |f| {
        try require(r.fixed_meter != null);
        try validateFixedMeter(f);
        try validateFixedMeter(r.fixed_meter.?);
    } else try require(r.fixed_meter == null);
    var playback_route = route;
    var playback_script = script.value;
    var held_actions: [2]ScriptAction = undefined;
    if (args.expected_held_loop) {
        playback_route = .{ .count = 1 };
        playback_route.states[0] = graph.initial;
        const stop_at = ((graph.loop_frames + 255) / 256) * 256 + 49152;
        held_actions[0] = .{ .action_id = 1, .action = "start", .state_id = manifest.initial_state_id, .at_frame = 0, .deadline_frame = 16384 };
        held_actions[1] = .{ .action_id = 2, .action = "stop", .state_id = null, .at_frame = stop_at, .deadline_frame = stop_at + 50944 };
        playback_script = .{ .schema = "bugu.sme.scene-graph-script/v1", .actions = &held_actions };
        evidence.actual_stage_count = 1;
        evidence.actual_edge_count = 0;
        evidence.actual_action_count = 2;
        evidence.expected_overlap_frames = 0;
    }
    var model: ?overlay_math.Model = if (overlay) |value| try overlayModel(value, mixed.?.value.overlay, r, &loaded) else null;
    try require(same(r.bundle_manifest_sha256, &evidence.manifest_sha256.?));
    const copied_manifest = try child(args.output_dir, "bundle-manifest.json", 64 * 1024);
    try require(same(copied_manifest, manifest_bytes));
    try require(same(r.bank_sha256, &evidence.bank_sha256.?) and same(r.content_sha256, &std.fmt.bytesToHex(loaded.content_hash, .lower)));
    try require(same(r.platform_profile_sha256, &std.fmt.bytesToHex(loaded.tables.platforms[loaded.metadata.profile].profile_hash, .lower)));
    try require(same(r.script_sha256, &evidence.script_sha256.?));
    const copied_script = try child(args.output_dir, "script.json", 16 * 1024);
    try require(same(copied_script, script_bytes));
    const copied_policy = try child(args.output_dir, "scene-policy.json", 16 * 1024);
    try require(same(copied_policy, policy_bytes));
    const copied_preview = try child(args.output_dir, "preview-provenance.json", 16 * 1024);
    try require(same(copied_preview, preview_bytes));
    const wav_bytes = try child(args.output_dir, "output.wav", max_wav_bytes);
    evidence.wav_sha256 = hashHex(wav_bytes);
    try require(same(r.output_sha256, &evidence.wav_sha256.?));
    const artifact_bytes = try child(args.output_dir, "artifacts.json", 64 * 1024);
    evidence.output_artifacts_sha256 = hashHex(artifact_bytes);
    const artifacts = try strictJson(OutputManifest, artifact_bytes);
    defer artifacts.deinit();
    const actual_files = [_]OutputFile{
        .{ .name = "output.wav", .bytes = wav_bytes.len, .sha256 = &evidence.wav_sha256.? },
        .{ .name = "script.json", .bytes = copied_script.len, .sha256 = &evidence.script_sha256.? },
        .{ .name = "bundle-manifest.json", .bytes = copied_manifest.len, .sha256 = &evidence.manifest_sha256.? },
        .{ .name = "scene-policy.json", .bytes = copied_policy.len, .sha256 = &evidence.policy_sha256.? },
        .{ .name = "preview-provenance.json", .bytes = copied_preview.len, .sha256 = &evidence.preview_sha256.? },
        .{ .name = "report.json", .bytes = report_bytes.len, .sha256 = &evidence.report_sha256.? },
    };
    if (overlay) |value| {
        var all_files: [10]OutputFile = undefined;
        @memcpy(all_files[0..6], &actual_files);
        for ([_][]const u8{ "envelope.json", "project.toml", "overlay.json", "overlay.wav" }, [_][]const u8{ value.envelope, value.project, value.definition_bytes, value.audio }, 0..) |name, expected, i| {
            const copy = try child(args.output_dir, name, @max(expected.len, 1));
            try require(same(copy, expected));
            all_files[6 + i] = .{ .name = name, .bytes = copy.len, .sha256 = try a.dupe(u8, &hashHex(copy)) };
        }
        try verifyOutputArtifactsMode(artifacts.value, &all_files, artifact_bytes.len, true, value.bpm != null);
        value.evidence.exact_mixed_artifact_inventory_verified = true;
    } else try verifyOutputArtifacts(artifacts.value, &actual_files, artifact_bytes.len);
    evidence.output_artifact_hashes_verified = true;
    const wav = try Pcm16.parse(wav_bytes, 2);
    var decoded = try Decoded.init(&loaded);
    defer decoded.deinit();
    evidence.all_sixteen_bank_sources_decoded = true;
    try verifyQuality(&loaded, &decoded, evidence);
    evidence.metrics = try verifyPcm(&loaded, &graph, &playback_route, &decoded, &originals, r, playback_script, wav, if (model) |*value| value else null);
    try verifyPcmAcceptance(evidence.metrics.?);
    evidence.full_overlap_pcm_compared = true;
    if (args.expected_held_loop) {
        evidence.held_loop_boundary_pcm_verified = true;
        evidence.loop_boundary_frame = r.loop_boundary_frame;
        evidence.loop_post_boundary_frames_compared = r.loop_post_boundary_frames;
    }
    if (overlay) |value| {
        try require(value.evidence.compared_overlay_frames == value.definition.frames and value.evidence.compared_overlay_samples == @as(u64, value.definition.frames) * 2 and value.evidence.onset_preceding_sample_compared and value.evidence.terminal_following_sample_compared);
    }
}
pub fn main(init: std.process.Init) !void {
    return mainMode(init, false, false);
}
pub fn mainOverlay(init: std.process.Init) !void {
    return mainMode(init, true, false);
}
pub fn mainConstantTempoOverlay(init: std.process.Init) !void {
    return mainMode(init, true, true);
}
fn mainMode(init: std.process.Init, comptime overlay_mode: bool, comptime constant: bool) !void {
    io = init.io;
    const backing = try init.gpa.alloc(u8, allocator_bytes);
    defer init.gpa.free(backing);
    var fixed = std.heap.FixedBufferAllocator.init(backing);
    a = fixed.allocator();
    var args = try arguments(init);
    var evidence: Evidence = .{};
    var overlay_evidence: overlay_math.Evidence = .{};
    if (constant) {
        overlay_evidence.schema = "bugu.sme.scene-constant-tempo-stinger-oracle/v1";
        overlay_evidence.onset_model = "serial offline acceptance + 64 lead + 64 race; independently pinned selected BPM 4/4 grid anchored at actual scene start";
    }
    var package: ?OverlayPackage = null;
    if (overlay_mode) {
        package = readOverlayPackage(args, &overlay_evidence, constant) catch |err| blk: {
            evidence.error_name = @errorName(err);
            break :blk null;
        };
        args.bundle_dir = try std.fmt.allocPrint(a, "{s}/scene", .{args.bundle_dir});
    }
    if (evidence.error_name == null) verify(args, &evidence, if (package) |*value| value else null) catch |err| {
        evidence.error_name = @errorName(err);
    };
    evidence.result = if (evidence.error_name == null) "passed" else "failed";
    evidence.requested_allocator_consumed_bytes = fixed.end_index;
    var buffer: [max_output_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    if (overlay_mode) try std.json.Stringify.value(.{ .schema = if (constant) "bugu.sme.scene-constant-tempo-stinger-oracle/v1" else "bugu.sme.scene-stinger-oracle/v1", .result = evidence.result, .scene = evidence, .overlay = overlay_evidence }, .{ .whitespace = .indent_2 }, &writer) else try std.json.Stringify.value(evidence, .{ .whitespace = .indent_2 }, &writer);
    try writer.writeByte('\n');
    const file = try std.Io.Dir.cwd().createFile(io, args.oracle_report, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, writer.buffered());
    try file.sync(io);
    if (evidence.error_name != null) return error.SceneGraphOracleFailed;
    try std.Io.File.stdout().writeStreamingAll(io, if (constant) "sme-scene-constant-tempo-stinger-project-oracle-v1: PASS\n" else if (overlay_mode) "sme-scene-stinger-project-oracle-v1: PASS\n" else "sme-scene-graph-project-oracle-v3: PASS\n");
}
// Independently read only the source catalog contract. This is not a compiler
// or a general TOML parser. Bugu's source grammar uses one field per line and
// quoted sound IDs/paths; all sixteen paths must agree with real source bytes.
pub const SourceCatalog = struct {
    initial_state: []const u8 = "",
    sounds: [16]struct { name: []const u8 = "", path: []const u8 = "" } = @splat(.{}),
};
fn sourceString(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    const text = std.mem.trim(u8, input, " \t\r");
    try require(text.len >= 2 and (text[0] == '"' or text[0] == '\''));
    const quote = text[0];
    var output: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < text.len) {
        const byte = text[i];
        i += 1;
        if (byte == quote) {
            const tail = std.mem.trim(u8, text[i..], " \t\r");
            try require(tail.len == 0 or tail[0] == '#');
            try require(output.items.len > 0 and std.unicode.utf8ValidateSlice(output.items));
            return output.toOwnedSlice(allocator);
        }
        try require(byte >= 32 and byte != 127);
        if (byte != '\\' or quote == '\'') {
            try output.append(allocator, byte);
        } else {
            try require(i < text.len);
            const escape = text[i];
            i += 1;
            if (escape == 'u' or escape == 'U') {
                const digits: usize = if (escape == 'u') 4 else 8;
                try require(text.len - i >= digits);
                const cp = try std.fmt.parseInt(u21, text[i..][0..digits], 16);
                i += digits;
                var encoded: [4]u8 = undefined;
                const len = try std.unicode.utf8Encode(cp, &encoded);
                try output.appendSlice(allocator, encoded[0..len]);
            } else {
                const decoded: u8 = switch (escape) {
                    '"' => '"',
                    '\\' => '\\',
                    't' => '\t',
                    'n' => '\n',
                    'r' => '\r',
                    'b' => 8,
                    'f' => 12,
                    else => return error.InvalidOracleSourceString,
                };
                try output.append(allocator, decoded);
            }
        }
    }
    return error.UnterminatedOracleSourceString;
}
pub fn sourceCatalog(allocator: std.mem.Allocator, bytes: []const u8) !SourceCatalog {
    var result: SourceCatalog = .{};
    var count: usize = 0;
    var in_sounds = false;
    var root = true;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            root = false;
            try require(std.mem.startsWith(u8, line, "[["));
            const end = std.mem.indexOf(u8, line, "]]") orelse return error.InvalidOracleSourceRecord;
            const table = std.mem.trim(u8, line[2..end], " \t");
            const tail = std.mem.trim(u8, line[end + 2 ..], " \t\r");
            try require(tail.len == 0 or tail[0] == '#');
            in_sounds = same(table, "sounds");
            if (in_sounds) {
                try require(count < 16);
                count += 1;
            }
            continue;
        }
        if (!root and !in_sounds) continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidOracleSourceField;
        const key = std.mem.trim(u8, line[0..equals], " \t");
        const value = line[equals + 1 ..];
        if (root and same(key, "initial_state")) {
            try require(result.initial_state.len == 0);
            result.initial_state = try sourceString(allocator, value);
        } else if (in_sounds and same(key, "id")) {
            try require(result.sounds[count - 1].name.len == 0);
            result.sounds[count - 1].name = try sourceString(allocator, value);
        } else if (in_sounds and same(key, "source")) {
            try require(result.sounds[count - 1].path.len == 0);
            result.sounds[count - 1].path = try sourceString(allocator, value);
        }
    }
    try require(count == 16 and result.initial_state.len > 0);
    for (result.sounds, 0..) |sound, i| {
        try require(sound.name.len > 0 and sound.path.len > 0);
        try relative(sound.path);
        for (result.sounds[0..i]) |prior| try require(!same(sound.name, prior.name) and !same(sound.path, prior.path));
    }
    return result;
}

pub fn verifySourceMapping(catalog: *const SourceCatalog, name: []const u8, path: []const u8) !void {
    var matched: usize = 0;
    for (catalog.sounds) |source| if (same(source.name, name)) {
        if (!same(source.path, path)) return error.SourcePathMismatch;
        matched += 1;
    };
    if (matched != 1) return error.SourceIdentityMismatch;
}
pub fn verifyContentHash(bytes: []const u8, expected_bytes: u64, expected_hash: []const u8) !void {
    if (bytes.len != expected_bytes or !same(expected_hash, &hashHex(bytes))) return error.SourceContentMismatch;
}
pub fn verifySourceImport(original: []const u8, sound: bank.schema.Sound, imported: bank.schema.AudioImportReportV1) !Pcm16 {
    return verifySourceImportFrames(original, sound, imported, segment_frames);
}
fn verifySourceImportFrames(original: []const u8, sound: bank.schema.Sound, imported: bank.schema.AudioImportReportV1, frames: u64) !Pcm16 {
    if (!same(&hashHex(original), &std.fmt.bytesToHex(imported.source_hash, .lower))) return error.ImportSourceHashMismatch;
    const pcm = try Pcm16.parse(original, 1);
    if (!(pcm.frames == imported.source_frames and imported.source_frames == sound.frames and imported.target_frames == sound.frames and imported.bypass == 1 and imported.source_format == .wav_integer and imported.source_sample_rate == 48000 and imported.target_sample_rate == 48000 and imported.channels == 1 and imported.layout == .mono and imported.channel_mask == 4)) return error.ImportFormatMismatch;
    if (!(imported.loop_present == 1 and imported.source_loop_start == 0 and imported.source_loop_end == frames and imported.target_loop_start == 0 and imported.target_loop_end == frames)) return error.ImportLoopMismatch;
    const normalized = originalPcmHash(pcm);
    if (!same(&normalized, &std.fmt.bytesToHex(imported.normalized_hash, .lower)) or !same(&normalized, &std.fmt.bytesToHex(sound.normalized_hash, .lower))) return error.ImportNormalizedPcmMismatch;
    return pcm;
}

/// Claims are checked against the caller's resolved route, never used to choose
/// the expected route. A different valid branch is still an oracle mismatch.
pub fn verifyRouteClaimIds(graph: *const Graph, route: *const ExpectedRoute, states: []const []const u8, edges: []const []const u8) !void {
    if (states.len != route.count or edges.len + 1 != route.count) return error.ExpectedRouteClaimMismatch;
    for (states, 0..) |id, i| if (try parseIdentity(id) != graph.state_ids[route.states[i]]) return error.ExpectedRouteClaimMismatch;
    for (edges, 0..) |id, i| if (try parseIdentity(id) != route.edge_ids[i]) return error.ExpectedRouteClaimMismatch;
}

pub const OutputFile = struct { name: []const u8, bytes: u64, sha256: []const u8 };
pub const OutputManifest = struct {
    schema: []const u8,
    result: []const u8,
    files: []const OutputFile,
    listed_bytes: u64,
    output_budget_bytes: u64,
    self_hash_excluded: bool,
};
/// Pure inventory gate also exercised by mutation tests. Directory IO performs
/// the identical exact-name/duplicate/completeness checks plus regular-file and
/// no-follow checks before any actual payload is read.
pub fn verifyOutputInventoryNames(names: []const []const u8) !void {
    if (names.len != output_files.len) return error.InvalidOutputInventory;
    var seen: [output_files.len]bool = @splat(false);
    for (names) |name| {
        const index = for (output_files, 0..) |expected, i| {
            if (same(name, expected)) break i;
        } else return error.InvalidOutputInventory;
        if (seen[index]) return error.InvalidOutputInventory;
        seen[index] = true;
    }
    for (seen) |yes| if (!yes) return error.InvalidOutputInventory;
}
pub fn verifyOutputArtifacts(value: OutputManifest, actual: []const OutputFile, self_bytes: usize) !void {
    return verifyOutputArtifactsMode(value, actual, self_bytes, false, false);
}
fn verifyOutputArtifactsMode(value: OutputManifest, actual: []const OutputFile, self_bytes: usize, mixed: bool, constant_overlay: bool) !void {
    const count: usize = if (mixed) 10 else 6;
    if (!same(value.schema, if (constant_overlay) "bugu.sme.scene-constant-tempo-stinger-artifacts/v1" else if (mixed) "bugu.sme.scene-stinger-artifacts/v1" else "bugu.sme.scene-project-artifacts/v3") or !same(value.result, "passed") or !value.self_hash_excluded or value.output_budget_bytes != 8 * 1024 * 1024 or value.files.len != count or actual.len != count) return error.InvalidOutputArtifacts;
    var seen: [10]bool = @splat(false);
    var total: u64 = 0;
    for (value.files) |file| {
        const index = for (actual, 0..) |expected, i| {
            if (same(file.name, expected.name)) break i;
        } else return error.InvalidOutputArtifacts;
        if (seen[index] or file.bytes != actual[index].bytes or !same(file.sha256, actual[index].sha256)) return error.OutputArtifactMismatch;
        seen[index] = true;
        total = try std.math.add(u64, total, file.bytes);
    }
    for (seen[0..count]) |yes| if (!yes) return error.InvalidOutputArtifacts;
    if (value.listed_bytes != total or total > value.output_budget_bytes or self_bytes > value.output_budget_bytes - total) return error.OutputBudgetMismatch;
}

pub fn verifyPcmAcceptance(metrics: Metrics) !void {
    // Media authenticity and complete formal quality records are checked before
    // this renderer gate. Raw source loss statistics never change its tolerance.
    if (metrics.compared_samples == 0 or metrics.mismatched_samples != 0) return error.PcmReferenceMismatch;
}
pub const QualityReport = bank.schema.AudioQualityReportV1;
pub const QualityBinding = struct {
    source_hash: [32]u8,
    normalized_hash: [32]u8,
    encoded_hash: [32]u8,
    decoded_hash: [32]u8,
    profile_hash: [32]u8,
    frames: u64,
};
pub fn verifyQualityPair(normalized: QualityReport, encoded: QualityReport, expected: QualityBinding) !void {
    // Reuse only the bank wire-record validator, not the production scanner or
    // mixer. It validates EVERY policy/measurement/channel/loop/verdict field.
    for ([_]QualityReport{ normalized, encoded }) |record| {
        if (!std.mem.eql(u8, &record.policy_hash, &expected_quality_policy_hash) or !std.meta.eql(record.policy, expected_quality_policy)) return error.FixedQualityPolicyMismatch;
    }
    try bank.validateQualityRecord(normalized);
    try bank.validateQualityRecord(encoded);
    if (normalized.stage != .normalized or encoded.stage != .decoded_encoded or normalized.encoded_hash_present != 0 or encoded.encoded_hash_present != 1) return error.QualityStageMismatch;
    for ([_]QualityReport{ normalized, encoded }) |record| {
        if (!std.mem.eql(u8, &record.source_hash, &expected.source_hash) or !std.mem.eql(u8, &record.profile_hash, &expected.profile_hash)) return error.QualitySourceBindingMismatch;
        if (record.measurement_frames != expected.frames or record.channels != 1 or record.layout != .mono or record.channel_mask != 4 or record.sample_rate_hz != 48000 or record.completed_measurements != 0x3f or record.loop_present != 1 or record.loop.start != 0 or record.loop.end != expected.frames) return error.QualityMeasurementMismatch;
    }
    if (!std.meta.eql(normalized.policy, encoded.policy) or !std.mem.eql(u8, &normalized.effective_policy_hash, &encoded.effective_policy_hash)) return error.QualityPolicyMismatch;
    if (!std.mem.eql(u8, &normalized.audio_hash, &expected.normalized_hash)) return error.NormalizedPcmQualityHashMismatch;
    if (!std.mem.eql(u8, &encoded.encoded_hash, &expected.encoded_hash) or !std.mem.eql(u8, &encoded.audio_hash, &expected.decoded_hash)) return error.EncodedPcmQualityHashMismatch;
}
const QualityEvidence = struct {
    sound_id: [16]u8,
    normalized_report_index: u32,
    encoded_report_index: u32,
    normalized_verdict: bank.schema.Verdict,
    encoded_verdict: bank.schema.Verdict,
    normalized_warnings: u32,
    encoded_warnings: u32,
    normalized_completed_measurements: u32,
    encoded_completed_measurements: u32,
    normalized_pcm_sha256: [64]u8,
    independent_decoded_pcm_sha256: [64]u8,
    effective_policy_sha256: [64]u8,
};
fn decodedPcmHash(samples: []const f32) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (samples) |sample| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, @bitCast(sample), .little);
        hash.update(&bytes);
    }
    return hash.finalResult();
}
fn verifyQuality(loaded: *const bank.MusicBank, decoded: *const Decoded, evidence: *Evidence) !void {
    const tables = loaded.tables;
    if (tables.quality_reports.len != 32) return error.QualityReportInventoryMismatch;
    var seen: [32]bool = @splat(false);
    const summaries = try a.alloc(QualityEvidence, 16);
    for (tables.sounds, 0..) |sound, i| {
        if (sound.quality_report >= 32 or sound.encoded_quality_report >= 32 or sound.quality_report == sound.encoded_quality_report or seen[sound.quality_report] or seen[sound.encoded_quality_report]) return error.QualityReportOwnershipMismatch;
        seen[sound.quality_report] = true;
        seen[sound.encoded_quality_report] = true;
        const imported = tables.import_reports[sound.import_report];
        const normalized = tables.quality_reports[sound.quality_report];
        const encoded = tables.quality_reports[sound.encoded_quality_report];
        const decoded_hash = decodedPcmHash(decoded.stems[i]);
        try verifyQualityPair(normalized, encoded, .{
            .source_hash = imported.source_hash,
            .normalized_hash = imported.normalized_hash,
            .encoded_hash = sound.audio_hash,
            .decoded_hash = decoded_hash,
            .profile_hash = tables.platforms[loaded.metadata.profile].profile_hash,
            .frames = sound.frames,
        });
        var id: [16]u8 = undefined;
        _ = try std.fmt.bufPrint(&id, "{x:0>16}", .{sound.key.id});
        summaries[i] = .{
            .sound_id = id,
            .normalized_report_index = sound.quality_report,
            .encoded_report_index = sound.encoded_quality_report,
            .normalized_verdict = normalized.verdict,
            .encoded_verdict = encoded.verdict,
            .normalized_warnings = normalized.warnings,
            .encoded_warnings = encoded.warnings,
            .normalized_completed_measurements = normalized.completed_measurements,
            .encoded_completed_measurements = encoded.completed_measurements,
            .normalized_pcm_sha256 = std.fmt.bytesToHex(normalized.audio_hash, .lower),
            .independent_decoded_pcm_sha256 = std.fmt.bytesToHex(decoded_hash, .lower),
            .effective_policy_sha256 = std.fmt.bytesToHex(encoded.effective_policy_hash, .lower),
        };
    }
    for (seen) |yes| if (!yes) return error.QualityReportOwnershipMismatch;
    evidence.quality_sources = summaries;
    evidence.quality_reports_verified = 32;
    evidence.complete_quality_reports_verified = true;
    evidence.quality_records_verified = true;
    evidence.independent_decoded_pcm_quality_hashes_verified = true;
    evidence.fixed_media_profiles_verified = true;
}

pub fn verifyImportPolicy(policy: bank.schema.AudioImportPolicyV1) !void {
    if (policy.version != 1 or policy.target_sample_rate != 48000 or policy.src_algorithm != 0x53424331 or policy.src_version != 1 or !std.mem.eql(u8, &policy.coefficients_hash, &expected_kernel_hash) or !std.mem.eql(u8, &policy.policy_hash, &expected_import_policy_hash) or !std.mem.eql(u8, &policy.quality_policy_hash, &expected_quality_policy_hash)) return error.FixedImportPolicyMismatch;
}
pub fn verifyCodecPacketGeometry(frames: u32, payload_bytes: usize) !void {
    if (frames != 960 or payload_bytes != 160) return error.FixedCodecPacketMismatch;
}
pub fn verifyCodecProfile(codec: bank.schema.Codec, info: opus.OpusStreamInfo) !void {
    if (codec.kind != .ogg_opus or codec.version != 1 or !std.mem.eql(u8, &codec.encoder_hash, &expected_opus_profile_hash)) return error.FixedCodecProfileMismatch;
    if (info.sample_rate_hz != 48000 or info.input_rate_hint != 48000 or info.channels != 1 or info.layout != .mono or info.channel_mask != 4 or info.output_gain_q8 != 0 or info.mapping_family != 0 or info.stream_count != 1 or info.coupled_count != 0 or info.stream_serial != 0x534d4501 or info.granule_origin != 0) return error.FixedCodecHeaderMismatch;
    if (codec.pre_skip != info.pre_skip or codec.end_trim != info.end_trim or codec.channel_mapping_family != info.mapping_family or codec.stream_count != info.stream_count or codec.coupled_count != info.coupled_count or !std.mem.eql(u8, &codec.channel_mapping, &info.channel_mapping)) return error.FixedCodecHeaderMismatch;
}

// Independently scan authored numeric ticks, never trust a compiled tick/frame
// pair as proof of the source edit. Unrelated source fields stay with the native
// parser; this check binds every Cue identity, kind, segment and authored tick.
fn verifySourceCueTicks(bytes: []const u8, loaded: *const bank.MusicBank) !void {
    const Item = struct { id: []const u8 = "", segment: []const u8 = "", kind: []const u8 = "", tick: u64 = 0, tick_seen: bool = false };
    var items: [16]Item = @splat(.{});
    var count: usize = 0;
    var active = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            try require(std.mem.startsWith(u8, line, "[["));
            const end = std.mem.indexOf(u8, line, "]]") orelse return error.InvalidOracleSourceRecord;
            active = same(std.mem.trim(u8, line[2..end], " \t"), "cues");
            if (active) {
                try require(count < items.len);
                count += 1;
            }
            continue;
        }
        if (!active) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidOracleSourceField;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = line[eq + 1 ..];
        const item = &items[count - 1];
        if (same(key, "id")) {
            try require(item.id.len == 0);
            item.id = try sourceString(a, value);
        } else if (same(key, "segment")) {
            try require(item.segment.len == 0);
            item.segment = try sourceString(a, value);
        } else if (same(key, "kind")) {
            try require(item.kind.len == 0);
            item.kind = try sourceString(a, value);
        } else if (same(key, "tick")) {
            try require(!item.tick_seen);
            const stop = std.mem.indexOfScalar(u8, value, '#') orelse value.len;
            const number = std.mem.trim(u8, value[0..stop], " \t\r");
            try require(number.len > 0);
            for (number) |c| try require(c >= '0' and c <= '9');
            item.tick = try std.fmt.parseInt(u64, number, 10);
            item.tick_seen = true;
        }
    }
    try require(count == loaded.tables.cues.len);
    for (loaded.tables.cues) |cue| {
        const name = try bank.string(loaded.tables, cue.key.name);
        var matches: usize = 0;
        for (items[0..count]) |item| if (same(item.id, name)) {
            matches += 1;
            try require(same(item.segment, try bank.string(loaded.tables, loaded.tables.segments[cue.segment].key.name)) and same(item.kind, @tagName(cue.kind)) and item.tick == cue.tick);
            if (cue.kind == .exit) try require(item.tick_seen);
        };
        try require(matches == 1);
    }
}

/// Export independently decoded, pre-DSP state references for composition
/// qualification. This never calls the resident runtime or mixer. The caller
/// supplies the expected route and compressor mathematics separately.
pub fn mainReferenceExport(init: std.process.Init) !void {
    io = init.io;
    if (builtin.cpu.arch.endian() != .little) return error.UnsupportedOraclePlatform;
    const backing = try init.gpa.alloc(u8, allocator_bytes);
    defer init.gpa.free(backing);
    var fixed = std.heap.FixedBufferAllocator.init(backing);
    a = fixed.allocator();
    var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer iterator.deinit();
    _ = iterator.skip();
    var input_path: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    while (iterator.next()) |flag| {
        const value = iterator.next() orelse return error.MissingArgument;
        if (same(flag, "--bank") and input_path == null) input_path = value else if (same(flag, "--output-dir") and output_path == null) output_path = value else return error.InvalidArgument;
    }
    const input = input_path orelse return error.MissingArgument;
    const output = output_path orelse return error.MissingArgument;
    try require(std.fs.path.isAbsolute(input) and std.fs.path.isAbsolute(output));
    const bytes = try child(std.fs.path.dirname(input).?, std.fs.path.basename(input), max_bank_bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    const graph = try expectBank(&loaded, false);
    var decoded = try Decoded.init(&loaded);
    defer decoded.deinit();
    var quality: Evidence = .{};
    try verifyQuality(&loaded, &decoded, &quality);
    try std.Io.Dir.cwd().createDir(io, output, .fromMode(0o700));
    const directory = try std.Io.Dir.cwd().openDir(io, output, .{ .follow_symlinks = false });
    defer directory.close(io);
    const Reference = struct { name: []const u8, id: []const u8, file: []const u8, frames: usize, bytes: usize, sha256: []const u8, track_count: usize };
    var references: [max_states]Reference = undefined;
    for (0..graph.count) |state| {
        const frames = decoded.stems[graph.sounds[state][0]].len;
        const samples = try a.alloc(f64, frames);
        defer a.free(samples);
        for (samples, 0..) |*sample, frame| sample.* = try decoded.stereo(&graph, state, frame);
        const raw = std.mem.sliceAsBytes(samples);
        const name = try std.fmt.allocPrint(a, "state-{d}.f64le", .{state});
        const file = try directory.createFile(io, name, .{ .exclusive = true });
        defer file.close(io);
        try file.writeStreamingAll(io, raw);
        try file.sync(io);
        references[state] = .{ .name = graph.names[state], .id = try std.fmt.allocPrint(a, "{x:0>16}", .{graph.state_ids[state]}), .file = name, .frames = frames, .bytes = raw.len, .sha256 = try a.dupe(u8, &hashHex(raw)), .track_count = graph.track_counts[state] };
    }
    const metadata = try std.json.Stringify.valueAlloc(a, .{
        .schema = "bugu.sme.independent-scene-pcm/v1",
        .bank_sha256 = try a.dupe(u8, &hashHex(bytes)),
        .sample_rate = @as(u32, 48000),
        .channels_equal = true,
        .format = "f64le",
        .scope = "independent Opus decode, authored layer gains and equal-power mono pan; no production mixer or sidechain DSP",
        .states = references[0..graph.count],
        .quality_reports_verified = quality.quality_reports_verified,
        .quality_sources = quality.quality_sources,
        .graph = graph,
    }, .{ .whitespace = .indent_2 });
    const receipt = try directory.createFile(io, "reference.json", .{ .exclusive = true });
    defer receipt.close(io);
    try receipt.writeStreamingAll(io, metadata);
    try receipt.sync(io);
    try std.Io.File.stdout().writeStreamingAll(io, "Independent pre-DSP PCM references exported; composition PCM is not yet qualified.\n");
}

/// Explicit constant-tempo reference entry; legacy fixed entry above is unchanged.
pub fn mainConstantTempoReferenceExport(init: std.process.Init) !void {
    io = init.io;
    if (builtin.cpu.arch.endian() != .little) return error.UnsupportedOraclePlatform;
    const backing = try init.gpa.alloc(u8, allocator_bytes);
    defer init.gpa.free(backing);
    var fixed = std.heap.FixedBufferAllocator.init(backing);
    a = fixed.allocator();
    var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer iterator.deinit();
    _ = iterator.skip();
    var expected_bpm: ?u32 = null;
    var input_path: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    while (iterator.next()) |flag| {
        const value = iterator.next() orelse return error.MissingArgument;
        if (same(flag, "--expected-bpm") and expected_bpm == null) expected_bpm = try std.fmt.parseInt(u32, value, 10) else if (same(flag, "--bank") and input_path == null) input_path = value else if (same(flag, "--output-dir") and output_path == null) output_path = value else return error.InvalidArgument;
    }
    const bpm = expected_bpm orelse return error.MissingExpectedBpm;
    const bar = try tempo_overlay_math.barFrames(bpm);
    const facts: TempoFacts = .{ .schema = "bugu.sme.constant-tempo/v1", .bpm = bpm, .sample_rate = 48000, .ppq = 960, .meter_numerator = 4, .meter_denominator = 4, .bar_ticks = 3840, .loop_ticks = 15360, .bar_frames = bar, .loop_frames = bar * 4, .fade_ticks = @as(u64, bpm) * 2, .fade_frames = 6000 };
    try validateTempo(facts);
    const input = input_path orelse return error.MissingArgument;
    const output = output_path orelse return error.MissingArgument;
    try require(std.fs.path.isAbsolute(input) and std.fs.path.isAbsolute(output));
    const bytes = try child(std.fs.path.dirname(input).?, std.fs.path.basename(input), max_bank_bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    const graph = try expectBankTempo(&loaded, false, facts, null);
    var decoded = try Decoded.init(&loaded);
    defer decoded.deinit();
    var quality: Evidence = .{};
    try verifyQuality(&loaded, &decoded, &quality);
    try std.Io.Dir.cwd().createDir(io, output, .fromMode(0o700));
    const directory = try std.Io.Dir.cwd().openDir(io, output, .{ .follow_symlinks = false });
    defer directory.close(io);
    const Reference = struct { name: []const u8, id: []const u8, file: []const u8, frames: usize, bytes: usize, sha256: []const u8, track_count: usize };
    var references: [max_states]Reference = undefined;
    for (0..graph.count) |state| {
        const frames = decoded.stems[graph.sounds[state][0]].len;
        const samples = try a.alloc(f64, frames);
        defer a.free(samples);
        for (samples, 0..) |*sample, frame| sample.* = try decoded.stereo(&graph, state, frame);
        const raw = std.mem.sliceAsBytes(samples);
        const name = try std.fmt.allocPrint(a, "state-{d}.f64le", .{state});
        const file = try directory.createFile(io, name, .{ .exclusive = true });
        defer file.close(io);
        try file.writeStreamingAll(io, raw);
        try file.sync(io);
        references[state] = .{ .name = graph.names[state], .id = try std.fmt.allocPrint(a, "{x:0>16}", .{graph.state_ids[state]}), .file = name, .frames = frames, .bytes = raw.len, .sha256 = try a.dupe(u8, &hashHex(raw)), .track_count = graph.track_counts[state] };
    }
    const metadata = try std.json.Stringify.valueAlloc(a, .{
        .schema = "bugu.sme.independent-constant-tempo-scene-pcm/v1",
        .constant_tempo = facts,
        .bank_sha256 = try a.dupe(u8, &hashHex(bytes)),
        .sample_rate = @as(u32, 48000),
        .channels_equal = true,
        .format = "f64le",
        .scope = "independent Opus decode, authored layer gains and equal-power mono pan; no production mixer or sidechain DSP",
        .states = references[0..graph.count],
        .quality_reports_verified = quality.quality_reports_verified,
        .quality_sources = quality.quality_sources,
        .graph = graph,
    }, .{ .whitespace = .indent_2 });
    const receipt = try directory.createFile(io, "reference.json", .{ .exclusive = true });
    defer receipt.close(io);
    try receipt.writeStreamingAll(io, metadata);
    try receipt.sync(io);
    try std.Io.File.stdout().writeStreamingAll(io, "Independent pre-DSP PCM references exported; composition PCM is not yet qualified.\n");
}

test "constant oracle independently pins all five timing profiles" {
    for ([_]u32{ 120, 125, 128, 144, 150 }, [_]u64{ 96000, 92160, 90000, 80000, 76800 }) |bpm, bar| {
        try validateTempo(.{ .schema = "bugu.sme.constant-tempo/v1", .bpm = bpm, .sample_rate = 48000, .ppq = 960, .meter_numerator = 4, .meter_denominator = 4, .bar_ticks = 3840, .loop_ticks = 15360, .bar_frames = bar, .loop_frames = bar * 4, .fade_ticks = @as(u64, bpm) * 2, .fade_frames = 6000 });
    }
}
test "constant oracle rejects forged profile facts" {
    const valid: TempoFacts = .{ .schema = "bugu.sme.constant-tempo/v1", .bpm = 128, .sample_rate = 48000, .ppq = 960, .meter_numerator = 4, .meter_denominator = 4, .bar_ticks = 3840, .loop_ticks = 15360, .bar_frames = 90000, .loop_frames = 360000, .fade_ticks = 256, .fade_frames = 6000 };
    var bad = valid;
    bad.bpm = 126;
    try std.testing.expectError(error.UnsupportedOracleTempo, validateTempo(bad));
    bad = valid;
    bad.loop_frames = 384000;
    try std.testing.expectError(error.SceneGraphOracleMismatch, validateTempo(bad));
    bad = valid;
    bad.fade_ticks = 240;
    try std.testing.expectError(error.SceneGraphOracleMismatch, validateTempo(bad));
    bad = valid;
    bad.meter_numerator = 3;
    try std.testing.expectError(error.SceneGraphOracleMismatch, validateTempo(bad));
}
test "constant oracle cursor crosses selected media wrap independently" {
    for ([_]u64{ 360000, 307200 }) |frames| {
        try std.testing.expectEqual(@as(usize, @intCast(frames - 1)), sourceCursor(frames - 1, frames));
        try std.testing.expectEqual(@as(usize, 0), sourceCursor(frames, frames));
        try std.testing.expectEqual(@as(usize, 16385), sourceCursor(frames + 16385, frames));
    }
}

test "independent overlay oracle rejects unsupported sidechain metadata before value interpretation" {
    a = std.testing.allocator;
    for ([_][]const u8{
        "[[author_metadata]]\nid=\"bugu.fixed-sidechain.v1\"\noptional=true\nvalue=\"{}\"\n",
        "[[author_metadata]]\nid=\"bugu.fixed-sidechain.v1\"\noptional=true\nvalue=not-valid\n",
    }) |bytes| {
        // Use an arena because the standalone oracle normally uses a bounded
        // process allocator; all sourceString allocations are process-owned.
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        a = arena.allocator();
        try std.testing.expectError(error.SidechainRequiresExplicitBundle, metadataMatches(bytes, "{}"));
    }
}

test "fixed 6/8 oracle rejects 4/4 labels and grouping substitutions" {
    const valid: FixedMeterFacts = .{ .schema = "bugu.sme.fixed-meter/v1", .bpm = 120, .bpm_unit = "quarter", .sample_rate = 48000, .ppq = 960, .meter_numerator = 6, .meter_denominator = 8, .beat_groups = .{ 3, 3 }, .bar_ticks = 2880, .loop_ticks = 11520, .bar_frames = 72000, .loop_frames = 288000, .fade_ticks = 240, .fade_frames = 6000 };
    try validateFixedMeter(valid);
    var invalid = valid;
    invalid.beat_groups = .{ 2, 4 };
    try std.testing.expectError(error.SceneGraphOracleMismatch, validateFixedMeter(invalid));
    invalid = valid;
    invalid.bpm_unit = "dotted-quarter";
    try std.testing.expectError(error.SceneGraphOracleMismatch, validateFixedMeter(invalid));
    invalid = valid;
    invalid.loop_frames = 384000;
    try std.testing.expectError(error.SceneGraphOracleMismatch, validateFixedMeter(invalid));
    try std.testing.expectEqual(@as(usize, 0), sourceCursor(288000, 288000));
}


// Separate authored-source reference entry. Old fixed/constant admission above is unchanged.
// Expected values originate in the independent Python Fraction source parser, not Clock.Map.
const AuthoredSourceAudit = struct {
    initial_state_id: []const u8,
    sounds: []const struct { id: []const u8, source_sha256: []const u8 },
    states: []const struct { id: []const u8, segment_id: []const u8, selector_id: []const u8 },
    layers: []const struct { id: []const u8, segment_id: []const u8, sound_id: []const u8, gain_db: i32, source_start: u64 },
    edges: []const struct { id: []const u8, from_id: []const u8, to_id: []const u8, selector_id: []const u8, source_exit_id: []const u8, target_entry_id: []const u8, path_id: []const u8, authored_order: u32, compatibility: u32, fade_ticks: u64, overlap_frames: u32 },
};
fn authoredId(text: []const u8) !u64 { return std.fmt.parseInt(u64, text, 16); }
fn sourceRecord(records: anytype, id: []const u8) !usize {
    const expected_id = try authoredId(id);
    var found: ?usize = null;
    for (records, 0..) |record, i| if (record.key.id == expected_id) {
        try require(found == null); found = i;
    };
    return found orelse error.MissingSourceAuditIdentity;
}
fn verifyAuthoredSourceAudit(loaded: *const bank.MusicBank, expected: AuthoredSourceAudit) !void {
    const t = loaded.tables;
    try require(expected.sounds.len == t.sounds.len and expected.states.len == t.states.len and expected.layers.len == t.layers.len and expected.edges.len == t.transitions.len);
    try require(t.states[loaded.metadata.initial_state].key.id == try authoredId(expected.initial_state_id));
    for (expected.sounds) |e| {
        const sound = t.sounds[try sourceRecord(t.sounds, e.id)];
        try require(sound.import_report < t.import_reports.len);
        const original_hash = std.fmt.bytesToHex(t.import_reports[sound.import_report].source_hash, .lower);
        try require(same(&original_hash, e.source_sha256));
    }
    for (expected.states) |e| {
        const state = t.states[try sourceRecord(t.states, e.id)];
        try require(state.selector < t.selectors.len);
        const selector = t.selectors[state.selector];
        try require(selector.key.id == try authoredId(e.selector_id));
        try require(selector.candidates.count == 1 and selector.candidates.first < t.candidates.len);
        const candidate = t.candidates[selector.candidates.first];
        try require(candidate.segment < t.segments.len and t.segments[candidate.segment].key.id == try authoredId(e.segment_id));
    }
    for (expected.layers) |e| {
        const layer = t.layers[try sourceRecord(t.layers, e.id)];
        try require(layer.segment < t.segments.len and layer.sound < t.sounds.len);
        try require(t.segments[layer.segment].key.id == try authoredId(e.segment_id));
        try require(t.sounds[layer.sound].key.id == try authoredId(e.sound_id));
        try require(layer.gain_db == @as(f32, @floatFromInt(e.gain_db)) and layer.source_start == e.source_start);
    }
    for (expected.edges) |e| {
        const edge = t.transitions[try sourceRecord(t.transitions, e.id)];
        try require(edge.from < t.states.len and edge.to < t.states.len and edge.selector < t.selectors.len and edge.source_exit < t.cues.len and edge.target_entry < t.cues.len and edge.paths.count == 1 and edge.paths.first < t.transition_paths.len);
        try require(t.states[edge.from].key.id == try authoredId(e.from_id));
        try require(t.states[edge.to].key.id == try authoredId(e.to_id));
        try require(t.selectors[edge.selector].key.id == try authoredId(e.selector_id));
        try require(t.cues[edge.source_exit].key.id == try authoredId(e.source_exit_id));
        try require(t.cues[edge.target_entry].key.id == try authoredId(e.target_entry_id));
        try require(t.transition_paths[edge.paths.first].key.id == try authoredId(e.path_id));
        try require(edge.authored_order == e.authored_order and edge.compatibility == e.compatibility and edge.fade_ticks == e.fade_ticks and edge.overlap_frames == e.overlap_frames);
    }
}
const AuthoredReferenceFacts = struct {
    source_audit: AuthoredSourceAudit,
    schema: []const u8, source_sha256: []const u8, map_id: []const u8, ppq: u16, rounding: []const u8,
    loop_tick: u64, loop_frames: u64,
    regions: []const struct { start_tick: u64, end_tick: u64, milli_bpm: u32 },
    tick_frames: []const u64,
    beats: []const struct { tick: u64, frame: u64 },
    bars: []const struct { tick: u64, frame: u64 },
    cues: []const struct { name: []const u8, id: []const u8, segment: []const u8, kind: []const u8, tick: u64, frame: u64, tail_frames: u64 },
};
fn verifyIndependentAuthoredTables(loaded: *const bank.MusicBank, e: AuthoredReferenceFacts) !void {
    const t = loaded.tables;
    try require(same(e.schema, "bugu.sme.independent-authored-timing/v1") and e.ppq == 960 and same(e.rounding, "nearest_ties_even"));
    try require(e.regions.len >= 1 and e.regions.len <= 8 and e.loop_frames > 0 and e.loop_frames <= 384000 and e.tick_frames.len == e.loop_tick + 1);
    try require(e.tick_frames[0] == 0 and e.tick_frames[e.tick_frames.len - 1] == e.loop_frames);
    try require(t.tempos.len == 1 and t.tempo_spans.len == e.regions.len and t.anchors.len == 0 and t.tempo_tick_frames.len == 0);
    try require(t.tempo_meters.len == 1 and t.beat_groups.len == 4 and std.mem.eql(u8, t.beat_groups, &.{ 1, 1, 1, 1 }));
    const tempo = t.tempos[0];
    try require(tempo.key.id == try std.fmt.parseInt(u64, e.map_id, 16));
    try require(tempo.ppq == 960 and tempo.total_ticks == e.loop_tick and tempo.total_frames == e.loop_frames and tempo.pickup_ticks == 0 and tempo.loop_present == 1 and tempo.loop_start_tick == 0 and tempo.loop_end_tick == e.loop_tick and tempo.rounding == .nearest_ties_even and tempo.beat_unit == .quarter_note and tempo.ramp_domain == .seconds and tempo.meters.first == 0 and tempo.meters.count == 1);
    try require(tempo.spans.first == 0 and tempo.spans.count == e.regions.len and tempo.queries.first == 0 and tempo.queries.count == t.tempo_queries.len and tempo.anchors.count == 0);
    try require(std.meta.eql(t.tempo_meters[0], @TypeOf(t.tempo_meters[0]){ .groups = .{ .first = 0, .count = 4 } }));
    for (t.tempo_spans, e.regions) |span, r| {
        try require(r.start_tick < r.end_tick and r.end_tick <= e.loop_tick);
        try require(span.start_tick == r.start_tick and span.end_tick == r.end_tick and span.start_milli_bpm == r.milli_bpm and span.end_milli_bpm == r.milli_bpm and span.curve == .constant and span.numerator == 4 and span.denominator == 4);
        try require(span.start_frame == e.tick_frames[@intCast(r.start_tick)] and span.end_frame == e.tick_frames[@intCast(r.end_tick)]);
    }
    // Evaluate encoded rational records directly with wide arithmetic. This is a check
    // against source-derived expectations, not a call to production Clock.Map.
    var previous_end: u64 = 0;
    for (t.tempo_queries) |query| {
        try require(query.kind == .rational and query.start_tick == previous_end and query.end_tick > query.start_tick and query.end_tick <= e.loop_tick and query.denominator != 0);
        var tick = query.start_tick;
        while (tick <= query.end_tick) : (tick += 1) {
            const n = @as(u512, query.origin_numerator) + @as(u512, tick - query.start_tick) * query.step_numerator;
            const d: u512 = query.denominator;
            const whole = n / d;
            const remainder = n % d;
            const rounded = whole + @intFromBool(remainder * 2 > d or (remainder * 2 == d and whole % 2 == 1));
            try require(rounded == e.tick_frames[@intCast(tick)]);
        }
        previous_end = query.end_tick;
    }
    try require(previous_end == e.loop_tick);
}

fn expectAuthoredBank(loaded: *const bank.MusicBank, expected: AuthoredReferenceFacts) !Graph {
    const frames = expected.loop_frames;
    const t = loaded.tables;
    try require(t.import_reports.len == 16 and t.import_policies.len == 1 and t.platforms.len == 1 and t.cues.len == t.states.len * 2);
    try require(t.states.len >= 2 and t.states.len <= max_states and t.segments.len == t.states.len and t.sounds.len == 16 and t.layers.len >= t.states.len and t.layers.len <= 16);
    try require(t.transitions.len > 0 and t.transitions.len <= max_edges and t.transition_paths.len == t.transitions.len and t.selectors.len == t.states.len and t.candidates.len == t.states.len);
    try require(t.buses.len == 1 and loaded.bus_graph == null and t.buses[0].layout == .mono and t.buses[0].gain_db == 0 and t.buses[0].parent == bank.schema.none and t.buses[0].sends.count == 0);
    try require(t.contexts.len == 0 and t.logic.len == 0 and t.instructions.len == 0 and t.parameters.len == 0 and t.curves.len == 0 and t.stingers.len == 0 and t.stinger_policies.len == 0 and t.fill_steps.len == 0 and t.sidechains.len == 0 and t.acoustic_profiles.len == 0);
    try require(loaded.metadata.initial_state < t.states.len and loaded.metadata.profile < t.platforms.len);
    try verifyImportPolicy(t.import_policies[0]);
    try verifyIndependentAuthoredTables(loaded, expected);
    const platform = t.platforms[loaded.metadata.profile];
    try require(std.meta.eql(platform.profile_hash, platformHash(platform)));
    try uniqueNamed(t, t.states);
    try uniqueNamed(t, t.segments);
    try uniqueNamed(t, t.sounds);
    try uniqueNamed(t, t.layers);
    try uniqueNamed(t, t.transitions);
    try uniqueNamed(t, t.selectors);
    try uniqueNamed(t, t.transition_paths);
    try uniqueNamed(t, t.cues);
    var graph: Graph = .{ .loop_frames = frames, .count = t.states.len, .edge_count = t.transitions.len, .initial = loaded.metadata.initial_state };
    var seen_sounds: [16]bool = @splat(false);
    var seen_layers: [16]bool = @splat(false);
    var seen_selectors: [max_states]bool = @splat(false);
    var seen_candidates: [max_states]bool = @splat(false);
    var seen_cues: [16]bool = @splat(false);
    var active_layers: usize = 0;
    for (t.states, 0..) |state, i| {
        graph.states[i] = i;
        graph.state_ids[i] = state.key.id;
        graph.names[i] = try bank.string(t, state.key.name);
        try require(state.selector < t.selectors.len and !seen_selectors[state.selector] and state.minimum_hold_bars == 0 and state.cooldown_bars == 0 and state.hysteresis_bars == 0);
        seen_selectors[state.selector] = true;
        const selector = t.selectors[state.selector];
        try require(selector.kind == .fixed and selector.candidates.count == 1 and selector.candidates.first < t.candidates.len and !seen_candidates[selector.candidates.first]);
        seen_candidates[selector.candidates.first] = true;
        const candidate = t.candidates[selector.candidates.first];
        try require(candidate.condition == bank.schema.none and candidate.segment < t.segments.len);
        graph.segments[i] = candidate.segment;
        for (graph.segments[0..i]) |prior| try require(prior != candidate.segment);
        const segment = t.segments[candidate.segment];
        try require(segment.tempo == 0 and segment.storage == .streaming and segment.layers.count >= 1 and segment.layers.count <= 4 and segment.frames == frames and segment.loop_start == 0 and segment.loop_end == frames and segment.fallback_segment == bank.schema.none);
        try require(segment.layers.first <= t.layers.len and segment.layers.count <= t.layers.len - segment.layers.first);
        try require(segment.cues.count == 2 and segment.cues.first <= t.cues.len and segment.cues.count <= t.cues.len - segment.cues.first);
        var entry_seen = false;
        var exit_seen = false;
        for (segment.cues.first..segment.cues.first + segment.cues.count) |cue_index| {
            try require(!seen_cues[cue_index]);
            seen_cues[cue_index] = true;
            const cue = t.cues[cue_index];
            try require(cue.segment == candidate.segment);
            if (cue.kind == .entry and cue.frame == 0 and cue.tick == 0 and !entry_seen) {
                var found_entry = false;
                for (expected.cues) |authored| {
                    if (try std.fmt.parseInt(u64, authored.id, 16) == cue.key.id) {
                        try require(!found_entry and same(authored.kind, "entry") and authored.tick == 0 and authored.frame == 0 and same(try bank.string(t, t.segments[cue.segment].key.name), authored.segment));
                        found_entry = true;
                    }
                }
                try require(found_entry);
                entry_seen = true;
            } else if (cue.kind == .exit and cue.tail_frames == fade_frames and !exit_seen) {
                var found = false;
                for (expected.cues) |authored| {
                    if (try std.fmt.parseInt(u64, authored.id, 16) == cue.key.id) {
                        try require(!found and same(authored.kind, "exit") and authored.tick == cue.tick and authored.frame == cue.frame and authored.tail_frames == cue.tail_frames and same(try bank.string(t, t.segments[cue.segment].key.name), authored.segment));
                        found = true;
                    }
                }
                try require(found);
                graph.exit_frames[i] = cue.frame;
                exit_seen = true;
            } else return error.InvalidOracleCue;
        }
        try require(entry_seen and exit_seen);
        graph.track_counts[i] = segment.layers.count;
        active_layers += segment.layers.count;
        for (t.layers[segment.layers.first..][0..segment.layers.count], 0..) |layer, j| {
            const layer_index = segment.layers.first + j;
            try require(!seen_layers[layer_index]);
            seen_layers[layer_index] = true;
            try require(layer.segment == candidate.segment and layer.sound < 16 and !seen_sounds[layer.sound] and layer.bus == 0 and layer.source_start == 0 and std.math.isFinite(layer.gain_db) and layer.gain_db >= -60 and layer.gain_db <= 0 and @floor(layer.gain_db) == layer.gain_db and layer.required == 1 and layer.gain_curve == bank.schema.none);
            seen_sounds[layer.sound] = true;
            graph.sounds[i][j] = layer.sound;
            graph.layer_gains[i][j] = std.math.pow(f64, 10, @as(f64, layer.gain_db) / 20);
            try require(t.sounds[layer.sound].frames >= segment.frames);
        }
    }
    try require(active_layers == t.layers.len);
    var seen_paths: [max_edges]bool = @splat(false);
    for (t.transitions, 0..) |edge, i| {
        try require(edge.from < graph.count and edge.to < graph.count and edge.from != edge.to);
        graph.edges[i] = .{ .id = edge.key.id, .from = edge.from, .to = edge.to };
        for (graph.edges[0..i]) |prior| try require(prior.from != edge.from or prior.to != edge.to);
        try require(edge.selector == t.states[edge.to].selector and edge.condition == bank.schema.none and edge.fill == bank.schema.none and edge.fade_ticks == 240 and edge.overlap_frames == fade_frames and edge.sync == .authored_exit_cue and edge.fallback == .reject and edge.paths.count == 1 and edge.paths.first < t.transition_paths.len and !seen_paths[edge.paths.first]);
        seen_paths[edge.paths.first] = true;
        const path = t.transition_paths[edge.paths.first];
        try require(path.transition == i and path.fill == bank.schema.none and path.handoff == .continuous and path.source_exit < t.cues.len and path.target_entry < t.cues.len and edge.source_exit == path.source_exit and edge.target_entry == path.target_entry);
        const source_exit = t.cues[path.source_exit];
        const target_entry = t.cues[path.target_entry];
        try require(source_exit.segment == graph.segments[edge.from] and target_entry.segment == graph.segments[edge.to] and source_exit.kind == .exit and target_entry.kind == .entry and source_exit.tail_frames >= fade_frames and source_exit.frame == graph.exit_frames[edge.from] and target_entry.frame == 0);
    }
    var reachable: [max_states]bool = @splat(false);
    reachable[graph.initial] = true;
    for (0..graph.count) |_| for (graph.edges[0..graph.edge_count]) |edge| {
        if (reachable[edge.from]) reachable[edge.to] = true;
    };
    for (reachable[0..graph.count]) |yes| try require(yes);
    for (t.fills) |fill| try require(fill.steps.count == 0);
    var seen_imports: [16]bool = @splat(false);
    var total_frames: u64 = 0;
    for (t.sounds) |sound| {
        try require(sound.storage == .streaming and sound.layout == .mono and sound.channels == 1 and sound.channel_mask == 4 and sound.sample_rate_hz == 48000 and sound.frames == frames);
        total_frames = try std.math.add(u64, total_frames, sound.frames);
        try require(total_frames <= 16 * max_source_frames);
        try require(sound.codec < t.codecs.len and t.codecs[sound.codec].kind == .ogg_opus and sound.chunks.count > 0 and sound.seeks.count > 0 and sound.import_report < t.import_reports.len);
        try require(!seen_imports[sound.import_report]);
        seen_imports[sound.import_report] = true;
        const bytes = t.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
        try require(same(&std.fmt.bytesToHex(sound.audio_hash, .lower), &hashHex(bytes)));
    }
    try verifyAuthoredSourceAudit(loaded, expected.source_audit);
    return graph;
}

pub fn mainAuthoredTimingReferenceExport(init: std.process.Init) !void {
    io = init.io;
    if (builtin.cpu.arch.endian() != .little) return error.UnsupportedOraclePlatform;
    const backing = try init.gpa.alloc(u8, allocator_bytes);
    defer init.gpa.free(backing);
    var fixed = std.heap.FixedBufferAllocator.init(backing);
    a = fixed.allocator();
    var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer iterator.deinit();
    _ = iterator.skip();
    var expected_path: ?[]const u8 = null;
    var input_path: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    while (iterator.next()) |flag| {
        const value = iterator.next() orelse return error.MissingArgument;
        if (same(flag, "--expected-timing") and expected_path == null) expected_path = value else if (same(flag, "--bank") and input_path == null) input_path = value else if (same(flag, "--output-dir") and output_path == null) output_path = value else return error.InvalidArgument;
    }
    const expected_file = expected_path orelse return error.MissingExpectedTiming;
    try require(std.fs.path.isAbsolute(expected_file));
    const expected_bytes = try child(std.fs.path.dirname(expected_file).?, std.fs.path.basename(expected_file), 1024 * 1024);
    const parsed = try std.json.parseFromSlice(AuthoredReferenceFacts, a, expected_bytes, .{});
    defer parsed.deinit();
    const facts = parsed.value;
    const input = input_path orelse return error.MissingArgument;
    const output = output_path orelse return error.MissingArgument;
    try require(std.fs.path.isAbsolute(input) and std.fs.path.isAbsolute(output));
    const bytes = try child(std.fs.path.dirname(input).?, std.fs.path.basename(input), max_bank_bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    const graph = try expectAuthoredBank(&loaded, facts);
    var decoded = try Decoded.init(&loaded);
    defer decoded.deinit();
    var quality: Evidence = .{};
    try verifyQuality(&loaded, &decoded, &quality);
    try std.Io.Dir.cwd().createDir(io, output, .fromMode(0o700));
    const directory = try std.Io.Dir.cwd().openDir(io, output, .{ .follow_symlinks = false });
    defer directory.close(io);
    const Reference = struct { name: []const u8, id: []const u8, file: []const u8, frames: usize, bytes: usize, sha256: []const u8, track_count: usize };
    var references: [max_states]Reference = undefined;
    for (0..graph.count) |state| {
        const frames = decoded.stems[graph.sounds[state][0]].len;
        const samples = try a.alloc(f64, frames);
        defer a.free(samples);
        for (samples, 0..) |*sample, frame| sample.* = try decoded.stereo(&graph, state, frame);
        const raw = std.mem.sliceAsBytes(samples);
        const name = try std.fmt.allocPrint(a, "state-{d}.f64le", .{state});
        const file = try directory.createFile(io, name, .{ .exclusive = true });
        defer file.close(io);
        try file.writeStreamingAll(io, raw);
        try file.sync(io);
        references[state] = .{ .name = graph.names[state], .id = try std.fmt.allocPrint(a, "{x:0>16}", .{graph.state_ids[state]}), .file = name, .frames = frames, .bytes = raw.len, .sha256 = try a.dupe(u8, &hashHex(raw)), .track_count = graph.track_counts[state] };
    }
    const metadata = try std.json.Stringify.valueAlloc(a, .{
        .schema = "bugu.sme.independent-authored-scene-pcm/v1",
        .authored_timing = facts,
        .independent_expectation_sha256 = try a.dupe(u8, &hashHex(expected_bytes)),
        .bank_sha256 = try a.dupe(u8, &hashHex(bytes)),
        .sample_rate = @as(u32, 48000),
        .channels_equal = true,
        .format = "f64le",
        .scope = "independent Opus decode, authored layer gains and equal-power mono pan; no production mixer or sidechain DSP",
        .states = references[0..graph.count],
        .quality_reports_verified = quality.quality_reports_verified,
        .quality_sources = quality.quality_sources,
        .graph = graph,
    }, .{ .whitespace = .indent_2 });
    const receipt = try directory.createFile(io, "reference.json", .{ .exclusive = true });
    defer receipt.close(io);
    try receipt.writeStreamingAll(io, metadata);
    try receipt.sync(io);
    try std.Io.File.stdout().writeStreamingAll(io, "Independent pre-DSP PCM references exported; composition PCM is not yet qualified.\n");
}
