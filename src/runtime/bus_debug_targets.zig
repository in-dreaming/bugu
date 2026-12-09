//! Bounded optional Render publication of raw graph scalar values. This is not
//! a command/recording queue, global fence, or effective audible-gain estimate.
//! Every mutable cross-thread payload word is atomic; the seqlock alone is NOT
//! authority for any plain concurrent reads. Cell lifetime is its PreparedGraph.
const std = @import("std");
const builtin = @import("builtin");
pub const capacity = 192;
pub const word_count = 4 + capacity;
// Native64-bit atomic lowering independently checked for these product targets.
// Other targets keep the default disabled path without executing64-bit atomics.
pub const supported_target = builtin.cpu.arch == .x86_64 and (builtin.os.tag == .linux or builtin.os.tag == .windows);
pub const Kind = enum(u8) { send_gain, lowpass_hz };
/// Prepared before graph publication; immutable thereafter. Index resolves the
/// actual edge/effect, not a lookup against live mutable graph state on Control.
pub const Resolved = extern struct { kind: Kind, index: u8, destination_index: u8 = 255, reserved: u8 = 0, target_id: u32, owner_bus: u32 };
pub const Error = error{ DebugTargetUnsupported, DebugTargetInUse, DebugTargetStale, DebugTargetUnavailable, DebugTargetBusy, DebugTargetCounterExhausted };
pub const Snapshot = struct { token: u64, frame: u64, graph_generation: u64, count: u16, values: [capacity]u64 };
pub fn pack(current: f32, secondary: f32) u64 {
    return @as(u64, @as(u32, @bitCast(current))) | (@as(u64, @as(u32, @bitCast(secondary))) << 32);
}
pub const Cell = struct {
    // Bit0=enabled, upper63bits=monotonic enrollment generation. Disable retains
    // generation (3->2), so reenable advances (2->5) rather than accepting stale.
    request_token: std.atomic.Value(u64) = .init(0),
    sequence: std.atomic.Value(u64) = .init(0),
    // token, absolute frame, graph incarnation, immutable row_count, packed rows.
    words: [word_count]std.atomic.Value(u64) = @splat(.init(0)),
    /// Serialized Control owner only. No allocation or Render state access.
    pub fn nextToken(self: *const Cell) Error!u64 {
        if (comptime !supported_target) return error.DebugTargetUnsupported;
        const previous = self.request_token.load(.acquire);
        if (previous & 1 != 0) return error.DebugTargetInUse;
        return (std.math.add(u64, previous, 2) catch return error.DebugTargetCounterExhausted) | 1;
    }
    pub fn enable(self: *Cell) Error!u64 {
        const next = try self.nextToken();
        self.request_token.store(next, .release);
        return next;
    }
    /// Serialized Control owner only. Does not clear payload or free storage.
    pub fn disable(self: *Cell, expected: u64) Error!void {
        if (comptime !supported_target) return error.DebugTargetUnsupported;
        if (expected & 1 == 0 or self.request_token.load(.acquire) != expected) return error.DebugTargetStale;
        self.request_token.store(expected & ~@as(u64, 1), .release);
    }
    /// Render-owner only. Returns null on disabled/exhausted publication; no wait.
    pub fn begin(self: *Cell, frame: u64, generation: u64, count: u16) ?u64 {
        if (comptime !supported_target) return null;
        const token = self.request_token.load(.acquire);
        if (token & 1 == 0) return null;
        std.debug.assert(count <= capacity and generation != 0);
        const sequence = self.sequence.load(.seq_cst);
        // Never wrap an observation identity. Readers expose exhaustion rather
        // than presenting the retained old cell as a newly published sample.
        if (sequence >= std.math.maxInt(u64) - 1) return null;
        std.debug.assert(sequence & 1 == 0);
        _ = self.sequence.fetchAdd(1, .seq_cst);
        self.words[0].store(token, .seq_cst);
        self.words[1].store(frame, .seq_cst);
        self.words[2].store(generation, .seq_cst);
        self.words[3].store(count, .seq_cst);
        return token;
    }
    pub fn put(self: *Cell, index: usize, value: u64) void {
        std.debug.assert(index < capacity);
        self.words[4 + index].store(value, .seq_cst);
    }
    pub fn end(self: *Cell) void {
        _ = self.sequence.fetchAdd(1, .seq_cst);
    }
    /// Control retains the existing graph lease and guard for this entire read.
    /// At most3 attempts; output remains unchanged unless a complete sample wins.
    pub fn read(self: *const Cell, expected: u64, generation: u64, count: u16, output: *Snapshot) Error!void {
        if (comptime !supported_target) return error.DebugTargetUnsupported;
        if (expected & 1 == 0 or count > capacity or generation == 0) return error.DebugTargetStale;
        if (self.request_token.load(.acquire) != expected) return error.DebugTargetStale;
        for (0..3) |_| {
            const before = self.sequence.load(.seq_cst);
            if (before >= std.math.maxInt(u64) - 1) return error.DebugTargetCounterExhausted;
            if (before == 0 or before & 1 != 0) continue;
            var words: [word_count]u64 = undefined;
            for (words[0 .. 4 + count], self.words[0 .. 4 + count]) |*value, *word| value.* = word.load(.seq_cst);
            if (self.sequence.load(.seq_cst) != before) continue;
            if (self.request_token.load(.acquire) != expected or words[0] != expected or words[2] != generation or words[3] != count) return error.DebugTargetStale;
            @memset(std.mem.asBytes(output), 0);
            output.token = expected;
            output.frame = words[1];
            output.graph_generation = generation;
            output.count = count;
            @memcpy(output.values[0..count], words[4 .. 4 + count]);
            return;
        }
        return if (self.sequence.load(.seq_cst) == 0) error.DebugTargetUnavailable else error.DebugTargetBusy;
    }
};
comptime {
    if (@sizeOf(Resolved) != 12) @compileError("debug target metadata layout drift");
    if (supported_target and (@sizeOf(Cell) != 1584 or @alignOf(Cell) != 8)) @compileError("debug target atomic budget drift");
}
