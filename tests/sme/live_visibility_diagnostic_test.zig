const std = @import("std");
const d = @import("bugu_audio").runtime.streaming.LiveVisibilityDiagnostic;
const cfg: d.Config = .{ .slot = 3, .generation = 7, .layer = 9, .first_cue = 150, .required_end = 6150, .window_start = 100, .window_end = 200 };
const Sink = struct {
    bytes: [72 * 1024]u8 = undefined,
    len: usize = 0,
    pub fn writeAll(self: *@This(), v: []const u8) !void {
        if (v.len > self.bytes.len - self.len) return error.NoSpaceLeft;
        @memcpy(self.bytes[self.len..][0..v.len], v);
        self.len += v.len;
    }
};
test "immutable release acquire config and independent owners" {
    const R = d.Recorder(true);
    const Run = struct {
        fn run(r: *R) void {
            var c: ?d.Config = null;
            while (c == null) {
                c = r.snapshotConfig();
                std.atomic.spinLoopHint();
            }
            for (0..100) |_| r.recordRender(c.?, .{ .kind = .gate, .frame = 150 });
        }
    };
    var r: R = .{};
    const thread = try std.Thread.spawn(.{}, Run.run, .{&r});
    try std.testing.expect(r.configure(cfg));
    for (0..50) |_| r.recordControl(cfg, .{ .kind = .accepted, .frame = 150 });
    thread.join();
    try std.testing.expect(!r.configure(cfg));
    try std.testing.expectEqual(@as(u64, 50), r.control.seq);
    try std.testing.expectEqual(@as(u64, 100), r.render.seq);
    try std.testing.expectEqualDeep(cfg, r.snapshotConfig().?);
}
test "baselines omissions and overflow are explicit" {
    var r: d.Recorder(true) = .{};
    _ = r.configure(cfg);
    r.recordControl(cfg, .{ .kind = .accepted, .frame = 1 });
    r.recordControl(cfg, .{ .kind = .accepted, .frame = 2 });
    r.recordControl(cfg, .{ .kind = .released, .frame = 3 });
    r.recordControl(cfg, .{ .kind = .tail, .frame = 4 });
    for (0..65) |_| r.recordControl(cfg, .{ .kind = .tail, .frame = 100 });
    r.recordControl(cfg, .{ .kind = .tail, .frame = 201 });
    try std.testing.expectEqual(@as(u64, 1), r.control.baseline_replaced);
    try std.testing.expectEqual(@as(u64, 1), r.control.pre_window_omitted);
    try std.testing.expectEqual(@as(u64, 1), r.control.window_omitted);
    try std.testing.expectEqual(@as(u64, 1), r.control.overflow);
    var sink: Sink = .{};
    // This local-only fixture has no live owner; export after quiescence.
    try r.exportJsonl(&sink, 42, true);
    var lines = std.mem.splitScalar(u8, sink.bytes[0..sink.len], '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
    }
    try std.testing.expect(std.mem.indexOf(u8, sink.bytes[0..sink.len], "\"truncated\":true") != null);
}
test "full storage maximum scalars remain below 72 KiB" {
    const max = std.math.maxInt(u64);
    var c = cfg;
    c.window_start = max - 1;
    c.window_end = max;
    c.generation = max;
    c.layer = max;
    c.first_cue = max;
    c.required_end = max;
    var r: d.Recorder(true) = .{};
    _ = r.configure(c);
    r.control.seq = max - 1000;
    r.render.seq = max - 1000;
    r.recordControl(c, .{ .kind = .accepted, .frame = max - 2, .data = @splat(max) });
    r.recordControl(c, .{ .kind = .released, .frame = max - 2, .data = @splat(max) });
    r.recordRender(c, .{ .kind = .gate, .frame = max - 2, .data = @splat(max) });
    r.recordRender(c, .{ .kind = .admission, .frame = max - 2, .data = @splat(max) });
    for (0..64) |_| r.recordControl(c, .{ .kind = .admission, .frame = max, .data = @splat(max) });
    for (0..128) |_| r.recordRender(c, .{ .kind = .admission, .frame = max, .data = @splat(max) });
    var sink: Sink = .{};
    try r.exportJsonl(&sink, max, true);
    try std.testing.expect(sink.len < 72 * 1024);
}
test "disabled mode records nothing" {
    var r: d.Recorder(false) = .{};
    try std.testing.expect(!r.configure(cfg));
    try std.testing.expect(r.snapshotConfig() == null);
    r.recordControl(cfg, .{ .kind = .accepted, .frame = 150 });
    r.recordRender(cfg, .{ .kind = .gate, .frame = 150 });
    try std.testing.expectEqual(@as(u64, 0), r.control.seq + r.render.seq);
}

test "export refuses unjoined owners before reading storage or writing" {
    // Undefined storage is deliberate: the refusal must not inspect any field.
    var r: d.Recorder(true) = undefined;
    var sink: Sink = .{};
    try std.testing.expectError(error.OwnersNotQuiescent, r.exportJsonl(&sink, 1, false));
    try std.testing.expectEqual(@as(usize, 0), sink.len);
}
