const std = @import("std");
const c = @import("sme-runtime-crossfade-contract");
const s = @import("sme-bank").schema;
const t = std.testing;
const a = t.allocator;

const transition_id: u64 = 0x9170_0000_0000_0001;
const binding: c.BindingV1 = .{ .transition_id = transition_id, .curve = .linear };
const config: c.ConfigV1 = .{ .bindings = &.{binding} };

/// Only the topology read by this contract. Full bank, tempo, duration and
/// provider admission remain integration tests owned by MusicRuntime.
const Fixture = struct {
    transitions: [1]s.Transition = .{.{
        .key = .{ .id = transition_id },
        .source_exit = 0,
        .target_entry = 1,
        .fade_ticks = 24,
        .overlap_frames = 120,
        .paths = .{ .count = 1 },
    }},
    paths: [1]s.TransitionPath = .{.{
        .key = .{ .id = 20 },
        .source_exit = 0,
        .target_entry = 1,
        .handoff = .continuous,
    }},
    cues: [2]s.Cue = .{
        .{ .key = .{ .id = 30 }, .kind = .exit, .frame = 960, .tail_frames = 120 },
        .{ .key = .{ .id = 31 }, .kind = .entry },
    },
    fn tables(self: *const Fixture) s.Tables {
        return .{ .transitions = &self.transitions, .transition_paths = &self.paths, .cues = &self.cues };
    }
};

test "crossfade default is empty and owns no allocation even with a failing allocator" {
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    var owned = try c.OwnedConfig.init(failing.allocator(), .{});
    defer owned.deinit();
    try t.expectEqual(@as(u16, 1), owned.value.version);
    try t.expectEqual(@as(usize, 0), owned.value.bindings.len);
    try t.expectEqual(@as(usize, 0), owned.ownedBytes());
    try t.expect(owned.value.curveFor(transition_id) == null);
    try owned.value.validateTables(s.Tables{});
    try t.expect(!failing.has_induced_failure);
    try t.expectEqual(@as(usize, 0), failing.allocated_bytes);
    try t.expectEqual(@as(usize, 0), failing.freed_bytes);
}

test "crossfade explicit linear binding owns its copy after caller mutation and free" {
    const input = try a.dupe(c.BindingV1, &.{binding});
    var owned = c.OwnedConfig.init(a, .{ .bindings = input }) catch |err| {
        a.free(input);
        return err;
    };
    defer owned.deinit();
    try t.expect(owned.value.bindings.ptr != input.ptr);
    input[0] = .{};
    a.free(input);
    var f: Fixture = .{};
    try owned.value.validateTables(f.tables());
    try t.expectEqualDeep(binding, owned.value.bindings[0]);
    try t.expectEqual(@as(?c.CurveV1, .linear), owned.value.curveFor(transition_id));
    try t.expect(owned.value.curveFor(1) == null);
    try t.expectEqual(@sizeOf(c.BindingV1), owned.ownedBytes());
}

test "crossfade binding requires nonzero stable IDs and rejects duplicate writers" {
    try t.expectError(error.InvalidBinding, (c.ConfigV1{ .bindings = &.{.{ .curve = .linear }} }).validate());
    try t.expectError(error.InvalidBinding, (c.ConfigV1{ .bindings = &.{ binding, binding } }).validate());
    // Stable IDs are not restricted to u32 table indexes.
    try config.validate();
    try t.expect(transition_id > std.math.maxInt(u32));
}

test "crossfade version and curve are explicit with no default or unknown fallback" {
    try t.expectError(error.UnsupportedVersion, (c.ConfigV1{ .version = 2 }).validate());
    inline for (.{ c.CurveV1.unspecified, @as(c.CurveV1, @enumFromInt(3)), @as(c.CurveV1, @enumFromInt(255)) }) |curve| {
        try t.expectError(error.UnsupportedCapability, (c.ConfigV1{ .bindings = &.{.{ .transition_id = transition_id, .curve = curve }} }).validate());
    }
    try t.expectError(error.UnsupportedCapability, (c.ConfigV1{ .bindings = &.{.{ .transition_id = transition_id }} }).validate());
}

test "crossfade bounded list admits its maximum with exact per-binding heap bytes" {
    var list: [c.max_bindings + 1]c.BindingV1 = undefined;
    for (&list, 0..) |*value, i| value.* = .{ .transition_id = i + 1, .curve = .linear };
    var measured = t.FailingAllocator.init(a, .{});
    var owned = try c.OwnedConfig.init(measured.allocator(), .{ .bindings = list[0..c.max_bindings] });
    const bytes = c.max_bindings * @sizeOf(c.BindingV1);
    try t.expectEqual(bytes, owned.ownedBytes());
    try t.expectEqual(bytes, measured.allocated_bytes);
    owned.deinit();
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);
    try t.expectError(error.ResourceLimitExceeded, (c.ConfigV1{ .bindings = &list }).validate());
}

test "crossfade unknown and no-fade rules reject instead of silently binding" {
    var f: Fixture = .{};
    f.transitions[0].key.id += 1;
    try t.expectError(error.InvalidBinding, config.validateTables(f.tables()));
    f = .{};
    f.transitions[0].fade_ticks = 0;
    try t.expectError(error.InvalidBinding, config.validateTables(f.tables()));
    f.transitions[0].overlap_frames = 0;
    f.cues[0].tail_frames = 0;
    try (c.ConfigV1{}).validateTables(f.tables());
}

test "crossfade empty or partial configuration never enables an authored fade" {
    var f: Fixture = .{};
    try t.expectError(error.UnsupportedCapability, (c.ConfigV1{}).validateTables(f.tables()));
    var transitions = [_]s.Transition{ f.transitions[0], f.transitions[0] };
    transitions[1].key.id += 1;
    var tables = f.tables();
    tables.transitions = &transitions;
    try t.expectError(error.UnsupportedCapability, config.validateTables(tables));
    // An overlap-only unbound rule is not an implicit curve declaration either.
    f.transitions[0].fade_ticks = 0;
    try t.expectError(error.UnsupportedCapability, (c.ConfigV1{}).validateTables(f.tables()));
}

test "crossfade only admits one compatible DIRECT path with common onset and zero entry" {
    var f: Fixture = .{};
    try config.validateTables(f.tables());
    inline for (.{ s.Handoff.hard_cut, s.Handoff.tail_overlap, s.Handoff.tempo_handoff }) |handoff| {
        f = .{};
        f.paths[0].handoff = handoff;
        try t.expectError(error.UnsupportedCapability, config.validateTables(f.tables()));
    }
    f = .{};
    f.transitions[0].fill = 0;
    try t.expectError(error.UnsupportedCapability, config.validateTables(f.tables()));
    f = .{};
    f.paths[0].fill = 0;
    try t.expectError(error.UnsupportedCapability, config.validateTables(f.tables()));
    inline for (.{ @as(u32, 0), @as(u32, 2) }) |count| {
        f = .{};
        f.transitions[0].paths.count = count;
        try t.expectError(error.UnsupportedCapability, config.validateTables(f.tables()));
    }
    f = .{};
    f.transitions[0].overlap_frames = 0;
    try t.expectError(error.UnsupportedCapability, config.validateTables(f.tables()));
    f = .{};
    f.cues[0].tail_frames += 1;
    try t.expectError(error.UnsupportedCapability, config.validateTables(f.tables()));
    f = .{};
    f.cues[1].frame = 1;
    try t.expectError(error.UnsupportedCapability, config.validateTables(f.tables()));
}

test "crossfade path lookup rejects invalid ranges and ownership without indexing out of bounds" {
    var f: Fixture = .{};
    f.transitions[0].paths.first = std.math.maxInt(u32);
    try t.expectError(error.InvalidBinding, config.validateTables(f.tables()));
    f = .{};
    f.paths[0].transition = 1;
    try t.expectError(error.InvalidBinding, config.validateTables(f.tables()));
    inline for (.{ "source_exit", "target_entry" }) |field| {
        f = .{};
        @field(f.paths[0], field) = std.math.maxInt(u32);
        try t.expectError(error.InvalidBinding, config.validateTables(f.tables()));
    }
}

fn allocationCase(allocator: std.mem.Allocator) !void {
    var owned = try c.OwnedConfig.init(allocator, config);
    defer owned.deinit();
    var f: Fixture = .{};
    try owned.value.validateTables(f.tables());
}

test "crossfade failed copy rolls back without caller mutation or retained allocations" {
    try t.checkAllAllocationFailures(a, allocationCase, .{});
    var input = [_]c.BindingV1{binding};
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, c.OwnedConfig.init(failing.allocator(), .{ .bindings = &input }));
    try t.expect(failing.has_induced_failure);
    try t.expectEqualDeep(binding, input[0]);
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "crossfade invalid config rejects before requesting owned storage" {
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.InvalidBinding, c.OwnedConfig.init(failing.allocator(), .{ .bindings = &.{ binding, binding } }));
    try t.expect(!failing.has_induced_failure);
    try t.expectEqual(@as(usize, 0), failing.allocated_bytes);
}

// The specialized execution proof binds both the primary rule and sole path.
// Reject inconsistent references before a provider can acquire any asset.
test "crossfade primary endpoints must match its sole bound path" {
    var f: Fixture = .{};
    f.transitions[0].source_exit = 1;
    try t.expectError(error.InvalidBinding, config.validateTables(f.tables()));
    f = .{};
    f.transitions[0].target_entry = 0;
    try t.expectError(error.InvalidBinding, config.validateTables(f.tables()));
}

test "equal-power binding is explicit and owned" {
    var input = [_]c.BindingV1{.{ .transition_id = transition_id, .curve = .equal_power }};
    var owned = try c.OwnedConfig.init(t.allocator, .{ .bindings = &input });
    defer owned.deinit();
    input[0].curve = .linear;
    try t.expectEqual(@as(?c.CurveV1, .equal_power), owned.value.curveFor(transition_id));
}

test "continuous mixed Fill marker is copied independently and never aliases a direct or hard-cut binding" {
    const fill_id: u64 = transition_id + 1;
    const mixed: c.ConfigV1 = .{ .bindings = &.{binding}, .continuous_fill_transition = fill_id };
    try mixed.validate();
    try t.expectEqual(@as(?u64, fill_id), mixed.fillTransition());
    try t.expectEqual(@as(?c.CurveV1, null), mixed.curveFor(fill_id));
    var owned = try c.OwnedConfig.init(a, mixed);
    defer owned.deinit();
    try t.expectEqual(@as(?u64, fill_id), owned.value.continuous_fill_transition);
    try t.expect(owned.value.hard_cut_fill_transition == null);
    try t.expectError(error.InvalidBinding, (c.ConfigV1{ .bindings = &.{binding}, .continuous_fill_transition = transition_id }).validate());
    try t.expectError(error.InvalidBinding, (c.ConfigV1{ .bindings = &.{binding}, .continuous_fill_transition = fill_id, .hard_cut_fill_transition = fill_id + 1 }).validate());
    try t.expectError(error.InvalidBinding, (c.ConfigV1{ .continuous_fill_transition = fill_id }).validate());
    const f: Fixture = .{};
    try t.expectError(error.InvalidBinding, mixed.validateTables(f.tables()));
}
