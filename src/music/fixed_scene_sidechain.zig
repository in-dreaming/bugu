//! Explicit fixed-topology offline composition. This is not bank graph policy.
const std = @import("std");
const bus = @import("bugu_audio").runtime.bus_runtime;
const ch = bus.ch;
pub const Config = struct {
    music_gain_db: i8 = 0,
    sidechain_enabled: bool = true,
    pub fn validate(self: Config) !void {
        if (self.music_gain_db < -60 or self.music_gain_db > 0) return error.InvalidArgument;
    }
};
pub const music_bus = 1;
pub const stinger_bus = 2;
pub const master_bus = 3;
// The whole allocation is retained, including scratch space. Graph hashing,
// detector allocations and routes all use this allocator, so temporary peaks
// cannot escape this reservation. No general graph/program API is exposed.
pub const reservation_bytes = std.mem.alignForward(usize, @sizeOf(bus.Manager) + @sizeOf(bus.PreparedGraph) + @sizeOf(bus.bg.Graph) + @sizeOf(bus.RouteSlot) + 64 * 1024, 16);
pub const profile: bus.bg.Profile = .{ .buses = 3, .audio_edges = 2, .effects = 1, .effects_per_bus = 1, .sidechains = 1, .duck_requests = 0, .duck_requests_per_bus = 0, .latency_frames = 0, .state_bytes = @sizeOf(bus.bg.Graph) + 1024 };
pub const preset: bus.sc.SidechainPreset = .{ .id = 1, .sample_rate = 48000, .detector_mode = .peak, .rms_window_frames = 1, .peak_window_frames = 1, .meter_window_frames = 4800, .threshold_dbfs = -18, .ratio = 4, .knee_db = 0, .attack_frames = 0, .hold_frames = 0, .release_frames = 0, .lookahead_frames = 0, .makeup_db = 0, .signal_cap_db = 12, .automation_cap_db = 0, .combined_cap_db = 12, .weights = null };
pub const Description = struct {
    effects: [1]bus.bg.EffectDesc,
    buses: [3]bus.bg.BusDesc,
    edges: [2]bus.bg.AudioEdgeDesc = .{ .{ .id = 1, .source = music_bus, .destination = master_bus }, .{ .id = 2, .source = stinger_bus, .destination = master_bus } },
    pub fn init(config: Config) !Description {
        try config.validate();
        return .{ .effects = .{.{ .id = 1, .bypass = !config.sidechain_enabled, .kind = .{ .compressor = .{ .detector_bus = stinger_bus, .preset = preset } } }}, .buses = .{ .{ .id = music_bus, .layout = ch.stereo, .gain = bus.sc.dbToLinear(@floatFromInt(config.music_gain_db)) }, .{ .id = stinger_bus, .layout = ch.stereo }, .{ .id = master_bus, .layout = ch.stereo } } };
    }
    pub fn desc(self: *Description) bus.bg.BusGraphDesc {
        self.buses[0].effects = &self.effects;
        return .{ .buses = &self.buses, .audio_edges = &self.edges, .output_bus = master_bus };
    }
};

/// Copied, allocation-free facts from the actual runtime description/preset.
/// No graph, route, allocator or ownership token is exposed.
pub const DspFacts = struct {
    sample_rate: u32,
    bus_ids: [3]u32,
    layouts: [3]ch.ChannelLayout,
    gains: [3]f32,
    mutes: [3]bool,
    channel_gains: [3][ch.max_channels]f32,
    edges: [2]bus.bg.AudioEdgeDesc,
    output_bus: u32,
    effect_bus: u32,
    effect_count: usize,
    bypass: bool,
    detector_bus: u32,
    compressor: bus.sc.SidechainPreset,
    mono_to_stereo: ch.Matrix,
};
pub fn dspFacts(config: Config) !DspFacts {
    var description = try Description.init(config);
    const graph = description.desc();
    const compressor = description.effects[0].kind.compressor;
    var result: DspFacts = .{ .sample_rate = graph.sample_rate, .bus_ids = undefined, .layouts = undefined, .gains = undefined, .mutes = undefined, .channel_gains = undefined, .edges = description.edges, .output_bus = graph.output_bus, .effect_bus = description.buses[0].id, .effect_count = description.effects.len, .bypass = description.effects[0].bypass, .detector_bus = compressor.detector_bus, .compressor = compressor.preset, .mono_to_stereo = try ch.Matrix.compile(ch.mono, ch.stereo) };
    for (description.buses, 0..) |b, i| {
        result.bus_ids[i] = b.id;
        result.layouts[i] = b.layout;
        result.gains[i] = b.gain;
        result.mutes[i] = b.mute;
        result.channel_gains[i] = b.channel_gains;
    }
    return result;
}

fn allocationFailureCase(allocator: std.mem.Allocator) !void {
    const manager = try bus.Manager.create(allocator);
    defer manager.deinit() catch @panic("fixed graph failure retained real custody");
    var description = try Description.init(.{});
    const graph = try manager.prepareGraph(description.desc(), profile, .{ .music_bus = music_bus });
    defer manager.releaseGraph(graph) catch @panic("fixed graph failure retained graph");
    const route = try manager.prepareRoutes(graph, ch.mono, &.{.{ .bus = stinger_bus, .matrix = try ch.Matrix.compile(ch.mono, ch.stereo) }});
    try manager.releaseRoutes(route);
}

test "fixed sidechain preparation OOM returns every actual allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationFailureCase, .{});
}

test "fixed sidechain arena bounds graph hash scratch and route allocation failure" {
    const allocator = std.testing.allocator;
    const storage = try allocator.alignedAlloc(u8, .@"16", reservation_bytes);
    defer allocator.free(storage);
    var arena = std.heap.FixedBufferAllocator.init(storage);
    const manager = try bus.Manager.create(arena.allocator());
    defer manager.deinit() catch @panic("fixed arena retained resources");
    var description = try Description.init(.{ .music_gain_db = -60, .sidechain_enabled = false });
    const graph = try manager.prepareGraph(description.desc(), profile, .{ .music_bus = music_bus });
    defer manager.releaseGraph(graph) catch @panic("fixed arena retained graph");
    const usage = manager.usage();
    try std.testing.expectEqual(@as(usize, 1), usage.graphs);
    try std.testing.expectEqual(@as(usize, 0), usage.routes);
    try std.testing.expect(usage.retained_metadata_bytes + try (try manager.get(graph)).graph.allocationBytes() <= reservation_bytes);
    // Exhaust the real allocator after graph/hash preparation, rather than
    // forging a route handle or mutating its reference ledger.
    const remaining = try arena.allocator().alloc(u8, storage.len - arena.end_index);
    defer arena.allocator().free(remaining);
    try std.testing.expectError(error.OutOfMemory, manager.prepareRoutes(graph, ch.mono, &.{.{ .bus = stinger_bus, .matrix = try ch.Matrix.compile(ch.mono, ch.stereo) }}));
    try std.testing.expectEqual(@as(usize, 0), manager.usage().routes);
    try std.testing.expectEqual(@as(u16, 0), (try manager.get(graph)).references);
}

test "fixed sidechain rejects gain outside the frozen source contract" {
    try std.testing.expectError(error.InvalidArgument, (Config{ .music_gain_db = -61 }).validate());
    try std.testing.expectError(error.InvalidArgument, (Config{ .music_gain_db = 1 }).validate());
    try (Config{ .music_gain_db = -60 }).validate();
    try (Config{ .music_gain_db = 0, .sidechain_enabled = false }).validate();
}
