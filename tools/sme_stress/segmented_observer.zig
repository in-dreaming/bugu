//! Independent diagnostic overlay observer. No production authority or allocation.
//! Single harness thread; compile-time disabled markers contain no clock/store.
const std = @import("std");
const options = @import("sme-segmented-options");
pub const enabled: bool = options.enabled;
pub const capacity: usize = 1024 * 1024;
pub const header_bytes: usize = 64;
pub const record_bytes: usize = 200;
pub const measured_records: usize = 4096;
pub const Slot = enum(u8) { profile_published = 2, accounting_before = 3, accounting_after = 4, conversion_done = 5 };
var storage: []u8 = &.{};
var current: [record_bytes]u8 = @splat(0);
var active_render = false;
var profile_on = false;
var stage: u8 = 0;
var next_slot: u8 = 0;
var mask: u32 = 0;
var count: usize = 0;
var warmup_count: usize = 0;
var last_ordinal: ?u64 = null;
var last_stage: u8 = 1;
var last_wall: u64 = 0;
var last_cpu: u64 = 0;
var failure: ?[]const u8 = null;
fn fail(reason: []const u8) void { if (failure == null) failure = reason; }
fn put(comptime T: type, destination: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, destination[offset..][0..@sizeOf(T)], value, .little);
}
// Same Linux CLOCK_MONOTONIC domain/conversion as music.trace.metrics.Clock.
fn now(clock: std.os.linux.clockid_t) ?u64 {
    var ts: std.os.linux.timespec = undefined;
    if (std.os.linux.clock_gettime(clock, &ts) != 0 or ts.sec < 0 or ts.nsec < 0 or ts.nsec >= std.time.ns_per_s) { fail("clock_failure"); return null; }
    const value: u128 = @as(u128, @intCast(ts.sec)) * std.time.ns_per_s + @as(u128, @intCast(ts.nsec));
    if (value > std.math.maxInt(u64)) { fail("clock_overflow"); return null; }
    return @intCast(value);
}
pub fn attach(buffer: []u8, run_id: u64, profiling: bool) !void {
    if (buffer.len != capacity or run_id == 0) return error.InvalidSegmentedStorage;
    if (comptime !enabled) return;
    if (storage.len != 0) return error.SegmentedAlreadyAttached;
    storage = buffer;
    profile_on = profiling;
    @memset(storage[0..header_bytes], 0);
    @memcpy(storage[0..8], "SMESEG01");
    put(u32, storage, 8, 1);
    put(u32, storage, 12, record_bytes);
    put(u64, storage, 24, run_id);
    put(u64, storage, 32, 1 | (@as(u64, @intFromBool(profiling)) << 1));
    put(u64, storage, 40, measured_records);
}
noinline fn captureSegmentBoundary(slot: u8) void {
    if (failure != null) return;
    if (slot != next_slot or slot > 6) { fail("slot_order"); return; }
    const before = now(.MONOTONIC) orelse return;
    const cpu = now(.THREAD_CPUTIME_ID) orelse return;
    const after = now(.MONOTONIC) orelse return;
    if (after < before or (last_wall != 0 and (before < last_wall or cpu < last_cpu))) { fail("clock_reversed"); return; }
    const offset = 32 + @as(usize, slot) * 24;
    put(u64, &current, offset, before);
    put(u64, &current, offset + 8, cpu);
    put(u64, &current, offset + 16, after);
    mask |= @as(u32, 1) << @intCast(slot);
    last_wall = after;
    last_cpu = cpu;
    next_slot = if (slot == 0 and !profile_on) 3 else slot + 1;
}
/// Probe-only, immediately before existing outer wall_start. Only workload
/// warmup/measured invokes this; setup/cleanup overlay hooks remain inactive.
pub inline fn beginRender(render_stage: u8, ordinal: u64) void {
    if (comptime !enabled) return;
    if (failure != null) return;
    if (active_render) { fail("render_reentry"); return; }
    if (storage.len != capacity or (render_stage != 1 and render_stage != 2) or render_stage < last_stage) { fail("stage_order"); return; }
    if (last_ordinal) |prior| { if (prior == std.math.maxInt(u64) or ordinal != prior + 1) { fail("ordinal_order"); return; } } else if (ordinal != 1 or render_stage != 1) { fail("first_ordinal"); return; }
    if (render_stage == 2 and warmup_count != 128) { fail("warmup_count"); return; }
    last_ordinal = ordinal;
    last_stage = render_stage;
    stage = render_stage;
    active_render = true;
    current = @splat(0);
    put(u64, &current, 0, ordinal);
    put(u32, &current, 20, @as(u32, render_stage) | (@as(u32, @intFromBool(profile_on)) << 8));
    mask = 0;
    next_slot = 0;
    captureSegmentBoundary(0);
}
/// Called only by the generated original render-profiling scope, forwarding
/// its already-read original end timestamp without changing that timestamp.
pub inline fn profileEnd(original_end: u64) void {
    if (comptime !enabled) return;
    if (!active_render or failure != null) return;
    if (!profile_on or original_end == 0) { fail("unexpected_profile_end"); return; }
    put(u64, &current, 8, original_end);
    captureSegmentBoundary(1);
    if (failure == null and original_end > std.mem.readInt(u64, current[56..64], .little)) fail("profile_end_after_marker");
}
pub inline fn mark(slot: Slot) void {
    if (comptime !enabled) return;
    if (!active_render or failure != null) return;
    captureSegmentBoundary(@intFromEnum(slot));
}
/// Probe-only, immediately after existing outer wall_end. Missing markers are
/// sticky invalid but never alter the public render's original return value.
pub inline fn endRender() void {
    if (comptime !enabled) return;
    if (!active_render) { fail("render_not_active"); return; }
    captureSegmentBoundary(6);
    active_render = false;
    if (failure != null) return;
    if (mask != (if (profile_on) @as(u32, 0x7f) else @as(u32, 0x79))) { fail("marker_mask"); return; }
    put(u32, &current, 16, mask);
    if (stage == 1) { warmup_count += 1; return; }
    if (count == measured_records or header_bytes + (count + 1) * record_bytes > storage.len) { fail("record_capacity"); return; }
    @memcpy(storage[header_bytes + count * record_bytes..][0..record_bytes], &current);
    count += 1;
    put(u64, storage, 16, count);
}
pub fn check() !void {
    if (comptime !enabled) return;
    if (failure != null or active_render) return error.SegmentedObserverInvalid;
}
pub fn requireComplete() !void {
    try check();
    if (comptime enabled) { if (warmup_count != 128 or count != measured_records) return error.SegmentedObserverIncomplete; }
}
pub fn bytes() []const u8 {
    if (comptime !enabled) return &.{};
    if (storage.len == 0) return &.{};
    return storage[0 .. header_bytes + count * record_bytes];
}
pub fn recordCount() usize { return if (enabled) count else 0; }
pub fn failureName() ?[]const u8 { return if (enabled) failure else null; }
