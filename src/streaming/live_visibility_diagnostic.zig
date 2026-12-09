//! Opt-in fixed storage. One Control writer and one Render writer. Export only
//! after both owners are quiescent. Local sequences establish no global order.
const std = @import("std");
const root = @import("root");
pub const enabled = if (@hasDecl(root, "bugu_graph_live_visibility_diagnostic")) root.bugu_graph_live_visibility_diagnostic else false;
pub const Config = struct { slot: u32, generation: u64, layer: u64, first_cue: u64, required_end: u64, window_start: u64, window_end: u64 };
pub const Kind = enum { accepted, released, gate, admission, commit, tail };
pub const Record = struct { kind: Kind, frame: u64, data: [12]u64 = @splat(0) };
const Entry = struct { seq: u64, record: Record };
fn Role(comptime capacity: usize, comptime control: bool) type {
    return struct {
        const Self = @This();
        entries: [capacity]Entry = undefined,
        count: usize = 0,
        baseline: [2]?Entry = .{ null, null },
        seq: u64 = 0,
        overflow: u64 = 0,
        window_omitted: u64 = 0,
        pre_window_omitted: u64 = 0,
        baseline_replaced: u64 = 0,
        fn add(self: *Self, c: Config, r: Record) void {
            self.seq += 1;
            const e: Entry = .{ .seq = self.seq, .record = r };
            if (r.frame < c.window_start) {
                const index: ?usize = if (control) switch (r.kind) {
                    .accepted => 0,
                    .released => 1,
                    else => null,
                } else switch (r.kind) {
                    .gate => 0,
                    .admission => 1,
                    else => null,
                };
                if (index) |i| {
                    if (self.baseline[i] != null) self.baseline_replaced += 1;
                    self.baseline[i] = e;
                } else self.pre_window_omitted += 1;
                return;
            }
            if (r.frame > c.window_end) {
                self.window_omitted += 1;
                return;
            }
            if (self.count == capacity) {
                self.overflow += 1;
                return;
            }
            self.entries[self.count] = e;
            self.count += 1;
        }
        fn writeEntry(writer: anytype, e: Entry, baseline: bool) !void {
            var buf: [512]u8 = undefined;
            const r = e.record;
            try writer.writeAll(try std.fmt.bufPrint(&buf, "{{\"owner\":\"{s}\",\"local_seq\":{d},\"kind\":{d},\"frame\":{d},\"data\":[{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d}],\"baseline\":{d}}}\n", .{ if (control) "control" else "render", e.seq, @intFromEnum(r.kind), r.frame, r.data[0], r.data[1], r.data[2], r.data[3], r.data[4], r.data[5], r.data[6], r.data[7], r.data[8], r.data[9], r.data[10], r.data[11], @intFromBool(baseline) }));
        }
        fn dump(self: *const Self, writer: anytype) !void {
            const a = self.baseline[0];
            const b = self.baseline[1];
            if (a != null and b != null) {
                if (a.?.seq < b.?.seq) {
                    try writeEntry(writer, a.?, true);
                    try writeEntry(writer, b.?, true);
                } else {
                    try writeEntry(writer, b.?, true);
                    try writeEntry(writer, a.?, true);
                }
            } else {
                if (a) |e| try writeEntry(writer, e, true);
                if (b) |e| try writeEntry(writer, e, true);
            }
            for (self.entries[0..self.count]) |e| try writeEntry(writer, e, false);
        }
        fn baselineCount(self: *const Self) usize {
            return @as(usize, @intFromBool(self.baseline[0] != null)) + @intFromBool(self.baseline[1] != null);
        }
    };
}
pub fn Recorder(comptime active: bool) type {
    return struct {
        const Self = @This();
        configuration: Config = undefined,
        configured: std.atomic.Value(bool) = .init(false),
        control: Role(64, true) = .{},
        render: Role(128, false) = .{},
        /// Single Control writer; configuration is never overwritten.
        pub fn configure(self: *Self, c: Config) bool {
            if (!active or self.configured.load(.acquire) or c.window_end < c.window_start) return false;
            self.configuration = c;
            self.configured.store(true, .release);
            return true;
        }
        pub fn snapshotConfig(self: *const Self) ?Config {
            if (!active or !self.configured.load(.acquire)) return null;
            return self.configuration;
        }
        /// Caller passes its acquired immutable config; no atomic loads here.
        pub fn recordControl(self: *Self, c: Config, r: Record) void {
            if (active) self.control.add(c, r);
        }
        pub fn recordRender(self: *Self, c: Config, r: Record) void {
            if (active) self.render.add(c, r);
        }
        pub fn exportJsonl(self: *const Self, writer: anytype, pid: u64, cleanup_complete: bool) !void {
            // No configuration or owner storage reads before all owners have joined.
            if (!cleanup_complete) return error.OwnersNotQuiescent;
            var buf: [1536]u8 = undefined;
            if (self.snapshotConfig()) |c| {
                try writer.writeAll(try std.fmt.bufPrint(&buf, "{{\"event\":\"header\",\"schema\":\"bugu.graph-live-visibility/v2\",\"pid\":{d},\"scope\":\"selected-handle-window-with-baselines\",\"config\":{{\"slot\":{d},\"generation\":{d},\"layer\":{d},\"first_cue\":{d},\"required_end\":{d},\"window_start\":{d},\"window_end\":{d}}}}}\n", .{ pid, c.slot, c.generation, c.layer, c.first_cue, c.required_end, c.window_start, c.window_end }));
            } else try writer.writeAll(try std.fmt.bufPrint(&buf, "{{\"event\":\"header\",\"schema\":\"bugu.graph-live-visibility/v2\",\"pid\":{d},\"config\":null}}\n", .{pid}));
            try self.control.dump(writer);
            try self.render.dump(writer);
            const c = &self.control;
            const r = &self.render;
            try writer.writeAll(try std.fmt.bufPrint(&buf, "{{\"event\":\"footer\",\"record_count\":{d},\"control_count\":{d},\"render_count\":{d},\"control_baselines\":{d},\"render_baselines\":{d},\"control_baseline_replaced\":{d},\"render_baseline_replaced\":{d},\"control_pre_window_omitted\":{d},\"render_pre_window_omitted\":{d},\"control_window_omitted\":{d},\"render_window_omitted\":{d},\"control_overflow\":{d},\"render_overflow\":{d},\"truncated\":{},\"export_complete\":true,\"cleanup_complete\":{}}}\n", .{ c.count + r.count + c.baselineCount() + r.baselineCount(), c.count, r.count, c.baselineCount(), r.baselineCount(), c.baseline_replaced, r.baseline_replaced, c.pre_window_omitted, r.pre_window_omitted, c.window_omitted, r.window_omitted, c.overflow, r.overflow, c.overflow != 0 or r.overflow != 0, cleanup_complete }));
        }
    };
}
var store: Recorder(enabled) = .{};
pub fn configure(c: Config) bool {
    return store.configure(c);
}
pub fn snapshotConfig() ?Config {
    return store.snapshotConfig();
}
pub fn recordControl(c: Config, r: Record) void {
    store.recordControl(c, r);
}
pub fn recordRender(c: Config, r: Record) void {
    store.recordRender(c, r);
}
pub fn exportJsonl(writer: anytype, pid: u64, cleanup_complete: bool) !void {
    try store.exportJsonl(writer, pid, cleanup_complete);
}
