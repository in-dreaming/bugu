//! Fixed test scaffolding around the production asynchronous writer. Barriers
//! hold the real worker; write faults never invent successful output bytes.
pub const std = @import("std");
pub const output = @import("sme-author-chunk-recording-async-export");
pub const trace = @import("sme-trace");
pub const r = trace.chunk_recording;
pub const c = trace.chunks;
pub const s = trace.schema;
pub const a = std.testing.allocator;
pub const t = std.testing;
pub const io = t.io;
pub const limits: output.Limits = .{ .max_steps = 1_000_000, .bytes_per_step = c.max_payload_bytes };

pub fn wait(event: *std.Io.Event) !void {
    // Only a deadlock guard. Test ordering is established by Events, never sleep.
    try event.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } });
}
pub const Gate = struct {
    event: output.Event,
    occurrence: usize = 1,
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    hits: std.atomic.Value(usize) = .init(0),
    returned: std.atomic.Value(bool) = .init(false),

    fn visit(self: *Gate, event: output.Event) !void {
        if (event != self.event) return;
        if (self.hits.fetchAdd(1, .acq_rel) + 1 != self.occurrence) return;
        self.entered.set(io);
        try wait(&self.release);
        self.returned.store(true, .release);
    }
    pub fn open(self: *Gate) void {
        self.release.set(io);
    }
};
pub const Mode = enum { normal, short_writes, zero_then_short, zero_forever, fail_first, partial_data, all_data, all_terminal };
pub const Probe = struct {
    gate: ?*Gate = null,
    gate_enabled: std.atomic.Value(bool) = .init(true),
    mode: Mode = .normal,
    startup_failure: bool = false,
    sync_failure: bool = false,
    writes: std.atomic.Value(usize) = .init(0),
    terminal_seen: std.Io.Event = .unset,
    ready_seen: std.Io.Event = .unset,
    commit_seen: std.Io.Event = .unset,
    terminal_count: std.atomic.Value(usize) = .init(0),
    commit_count: std.atomic.Value(usize) = .init(0),
    max_offered: std.atomic.Value(usize) = .init(0),

    pub fn hooks(self: *Probe) output.TestingHooks {
        return .{ .context = self, .on_event = event, .before_write = write };
    }
    fn event(raw: *anyopaque, value: output.Event) !void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        switch (value) {
            .before_setup => if (self.startup_failure) return error.InjectedStartupFailure,
            .ready => self.ready_seen.set(io),
            .terminal_accepted => {
                _ = self.terminal_count.fetchAdd(1, .acq_rel);
                self.terminal_seen.set(io);
            },
            .before_sync => if (self.sync_failure) return error.InjectedSyncFailure,
            .commit_entered => {
                _ = self.commit_count.fetchAdd(1, .acq_rel);
                self.commit_seen.set(io);
            },
            else => {},
        }
        if (self.gate_enabled.load(.acquire)) if (self.gate) |gate| try gate.visit(value);
    }
    fn write(raw: *anyopaque, _: u64, length: usize) output.WriteAction {
        const self: *Probe = @ptrCast(@alignCast(raw));
        const n = self.writes.fetchAdd(1, .acq_rel) + 1;
        _ = self.max_offered.fetchMax(length, .acq_rel);
        return switch (self.mode) {
            .normal => .normal,
            .short_writes => .{ .short = 7 },
            .zero_then_short => if (n == 1) .zero else .{ .short = 7 },
            .zero_forever => .zero,
            .fail_first => if (n == 1) .fail else .normal,
            .partial_data => if (n == 3) .{ .write_prefix_then_fail = length / 2 } else .normal,
            .all_data => if (n == 3) .write_then_fail else .normal,
            .all_terminal => if (n == 5) .write_then_fail else .normal,
        };
    }
};
pub fn preamble() !c.Preamble {
    return c.Preamble.init(c.Identity.fromHeader(.{
        .compiler_version = 1,
        .algorithm_version = 1,
        .bank_content_hash = @splat(0x11),
        .profile = 1,
        .seed = 7,
        .initial_state_hash = @splat(0x22),
        .sample_rate = 48000,
        .quantum_frames = 256,
        .bank_major = 1,
        .bank_minor = 0,
        .bank_build_id = 1,
        .generation = 1,
        .capacity_profile_hash = @splat(0x33),
    }), .stream_serial_v1, @splat(0x44));
}
pub fn frontier(n: u64) r.Frontier {
    return .{ .control_tick = n, .control_frame = n, .render_call_sequence = 0 };
}
pub fn step(n: u64, kind: s.RuntimeStepKind) s.Input {
    return .{ .position = .{ .control_tick = n, .accepted_control_frame = n, .input_order = 0 }, .payload = .{ .runtime_step = .{
        .profile = .stream_serial_v1,
        .kind = kind,
        .context = 1,
        .render_call_sequence = 0,
        .render_gate = 0,
        .next_command_sequence = 1,
        .next_request_id = 1,
    } } };
}
pub const Harness = struct {
    storage: *r.Storage,
    scratch: *r.Scratch,
    pub fn init() !Harness {
        const storage = try a.create(r.Storage);
        errdefer a.destroy(storage);
        storage.* = .{};
        try storage.init(try preamble(), 417, 3);
        const scratch = try a.create(r.Scratch);
        return .{ .storage = storage, .scratch = scratch };
    }
    pub fn sealed(self: *Harness) !void {
        try t.expectEqual(r.CaptureResult.retained, self.storage.appendInput(step(0, .begin), frontier(0)));
        try t.expectEqual(r.CaptureResult.retained, self.storage.finish(step(1, .end)));
    }
    pub fn deinit(self: *Harness) void {
        if (!self.storage.exporter_ever_attached) {
            var exporter = r.Exporter.init(self.storage, self.scratch) catch unreachable;
            exporter.abandonArtifact() catch unreachable;
            self.storage.serviceFailure();
            exporter.discardRemaining() catch unreachable;
            exporter.deinit() catch unreachable;
        }
        self.storage.deinit() catch unreachable;
        a.destroy(self.scratch);
        a.destroy(self.storage);
    }
};
pub fn absent(dir: std.Io.Dir, path: []const u8) !void {
    try t.expectError(error.FileNotFound, dir.statFile(io, path, .{ .follow_symlinks = false }));
}
pub fn framing(dir: std.Io.Dir, path: []const u8) !c.SuccessfulTerminalFraming {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    const payload = try a.alloc(u8, c.max_payload_bytes);
    defer a.free(payload);
    var validator = try c.Validator.init(payload, .{ .max_total_inputs = 100_000, .max_total_schedule = 100_000, .max_frames = 100_000, .max_total_bytes = 100_000_000 });
    var buffer: [1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{&buffer}, offset);
        if (n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const consumed = (try validator.feed(buffer[at..n])).consumed;
            try t.expect(consumed != 0);
            at += consumed;
        }
        offset += @intCast(n);
    }
    return validator.finishAtEof();
}
pub fn reclaimed(storage: *r.Storage) !void {
    try t.expect(!storage.exporter_attached.load(.acquire));
    try t.expect(storage.active == null);
    for (&storage.cells) |*cell| try t.expectEqual(.free, cell.state.load(.acquire));
    try t.expectEqual(.free, storage.terminal.state.load(.acquire));
}
