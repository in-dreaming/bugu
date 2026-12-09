//! Opt-in, single-Control-owner diagnostics. No allocation, locks or system I/O.
//! Retains critical facts and a bounded first-cue window, NOT complete history.
const std = @import("std");
const root = @import("root");
pub const enabled = if (@hasDecl(root, "bugu_graph_live_diagnostic")) root.bugu_graph_live_diagnostic else false;
pub const Record = struct {
    kind: []const u8,
    render: u64 = 0,
    control: u64 = 0,
    tick: u64 = 0,
    data: [8]u64 = @splat(0),
    reason: []const u8 = "",
};
const Entry = struct { sequence: u64, value: Record };
pub const FreezeReason = enum { none, minimum_crossed_first_cue, plan_crossed_first_cue };

/// Labels must have static lifetime and contain only ASCII identifier characters.
/// Explicit rejection (not clipping) keeps NDJSON exact and output below 100 KiB.
fn validLabel(value: []const u8) bool {
    if (value.len > 32) return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    return true;
}
pub fn Recorder(comptime active: bool) type {
    return struct {
        const Self = @This();
        critical: [64]Entry = undefined,
        history: [128]Entry = undefined,
        after: [32]Entry = undefined,
        critical_count: usize = 0,
        history_count: usize = 0,
        history_next: usize = 0,
        after_count: usize = 0,
        sequence: u64 = 0,
        critical_overflow: u64 = 0,
        history_overwritten: u64 = 0,
        post_window_omitted: u64 = 0,
        invalid_labels: u64 = 0,
        first_cue: ?u64 = null,
        first_plan: ?u64 = null,
        freeze_reason: FreezeReason = .none,
        fn entry(self: *Self, value: Record) ?Entry {
            self.sequence += 1;
            if (!validLabel(value.kind) or !validLabel(value.reason)) {
                self.invalid_labels += 1;
                return null;
            }
            return .{ .sequence = self.sequence, .value = value };
        }
        pub fn recordCritical(self: *Self, value: Record) void {
            if (!active) return;
            const e = self.entry(value) orelse return;
            if (self.critical_count == self.critical.len) {
                self.critical_overflow += 1;
                return;
            }
            self.critical[self.critical_count] = e;
            self.critical_count += 1;
        }
        pub fn recordAttempt(self: *Self, value: Record) void {
            if (!active) return;
            const e = self.entry(value) orelse return;
            if (self.freeze_reason != .none) {
                if (self.after_count == self.after.len) {
                    self.post_window_omitted += 1;
                    return;
                }
                self.after[self.after_count] = e;
                self.after_count += 1;
                return;
            }
            if (self.history_count == self.history.len) self.history_overwritten += 1 else self.history_count += 1;
            self.history[self.history_next] = e;
            self.history_next = (self.history_next + 1) % self.history.len;
        }
        pub fn setFirstCue(self: *Self, frame: u64) void {
            if (!active) return;
            if (self.first_cue == null) self.first_cue = frame;
        }
        pub fn noteMinimum(self: *Self, frame: u64) void {
            if (!active) return;
            if (self.first_cue) |cue| if (frame > cue and self.freeze_reason == .none) {
                self.freeze_reason = .minimum_crossed_first_cue;
                self.recordCritical(.{ .kind = "window_frozen", .reason = "minimum_crossed_first_cue", .data = .{ cue, frame, 0, 0, 0, 0, 0, 0 } });
            };
        }
        pub fn notePlan(self: *Self, frame: u64) void {
            if (!active) return;
            if (self.first_plan == null) {
                self.first_plan = frame;
                self.recordCritical(.{ .kind = "first_plan", .data = .{ frame, 0, 0, 0, 0, 0, 0, 0 } });
            }
            if (self.first_cue) |cue| if (frame > cue and self.freeze_reason == .none) {
                self.freeze_reason = .plan_crossed_first_cue;
                self.recordCritical(.{ .kind = "window_frozen", .reason = "plan_crossed_first_cue", .data = .{ cue, frame, 0, 0, 0, 0, 0, 0 } });
            };
        }
        /// Caller exports only after recording has stopped. writeAll failure is
        /// propagated, so a partial export never receives a success footer.
        pub fn exportJsonl(self: *const Self, writer: anytype, pid: u64, cleanup_complete: bool) !void {
            return self.exportSelected(writer, pid, cleanup_complete, false);
        }
        pub fn exportCriticalJsonl(self: *const Self, writer: anytype, pid: u64, cleanup_complete: bool) !void {
            return self.exportSelected(writer, pid, cleanup_complete, true);
        }
        fn exportSelected(self: *const Self, writer: anytype, pid: u64, cleanup_complete: bool, critical_only: bool) !void {
            var buf: [1024]u8 = undefined;
            try writer.writeAll(try std.fmt.bufPrint(&buf, "{{\"event\":\"diagnostic_header\",\"schema\":\"bugu.graph-live-diagnostic/v1\",\"version\":1,\"pid\":{d},\"enabled\":{},\"scope\":\"{s}\",\"post_window_limit\":{d}}}\n", .{ pid, active, if (critical_only) "critical-only" else "critical-and-first-cue-window", @as(u32, if (critical_only) 0 else 32) }));
            var entries: [224]Entry = undefined;
            var count: usize = 0;
            for (self.critical[0..self.critical_count]) |e| {
                entries[count] = e;
                count += 1;
            }
            for (self.history[0..if (critical_only) 0 else self.history_count]) |e| {
                entries[count] = e;
                count += 1;
            }
            for (self.after[0..if (critical_only) 0 else self.after_count]) |e| {
                entries[count] = e;
                count += 1;
            }
            // Bounded insertion sort preserves observation order across stores.
            for (1..count + 1) |end| {
                var i = end - 1;
                while (i > 0 and entries[i].sequence < entries[i - 1].sequence) : (i -= 1) std.mem.swap(Entry, &entries[i], &entries[i - 1]);
            }
            for (entries[0..count], 0..) |e, ordinal| {
                const r = e.value;
                try writer.writeAll(try std.fmt.bufPrint(&buf, "{{\"event\":\"diagnostic_record\",\"ordinal\":{d},\"sequence\":{d},\"kind\":\"{s}\",\"render\":{d},\"control\":{d},\"tick\":{d},\"data\":[{d},{d},{d},{d},{d},{d},{d},{d}],\"reason\":\"{s}\"}}\n", .{ ordinal, e.sequence, r.kind, r.render, r.control, r.tick, r.data[0], r.data[1], r.data[2], r.data[3], r.data[4], r.data[5], r.data[6], r.data[7], r.reason }));
            }
            try writer.writeAll(try std.fmt.bufPrint(&buf, "{{\"event\":\"diagnostic_footer\",\"record_count\":{d},\"export_complete\":true,\"cleanup_complete\":{},\"critical_overflow\":{d},\"history_overwritten\":{d},\"post_window_omitted\":{d},\"invalid_labels\":{d},\"truncated\":{},\"freeze_reason\":\"{s}\",\"first_cue\":{?d},\"first_plan\":{?d}}}\n", .{ count, cleanup_complete, self.critical_overflow, if (critical_only) @as(u64, 0) else self.history_overwritten, if (critical_only) @as(u64, 0) else self.post_window_omitted, self.invalid_labels, self.critical_overflow != 0 or self.invalid_labels != 0, @tagName(self.freeze_reason), self.first_cue, self.first_plan }));
        }
    };
}
var store: Recorder(enabled) = .{};
pub fn recordCritical(r: Record) void {
    store.recordCritical(r);
}
pub fn recordAttempt(r: Record) void {
    store.recordAttempt(r);
}
pub fn setFirstCue(frame: u64) void {
    store.setFirstCue(frame);
}
pub fn notePlan(frame: u64) void {
    store.notePlan(frame);
}
pub fn noteMinimum(frame: u64) void {
    store.noteMinimum(frame);
}
pub fn exportJsonl(writer: anytype, pid: u64, cleanup_complete: bool) !void {
    try store.exportJsonl(writer, pid, cleanup_complete);
}

pub fn exportCriticalJsonl(writer: anytype, pid: u64, cleanup_complete: bool) !void {
    try store.exportCriticalJsonl(writer, pid, cleanup_complete);
}
