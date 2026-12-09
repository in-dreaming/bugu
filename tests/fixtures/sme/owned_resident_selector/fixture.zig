//! Source-only candidate: actual opaque owner, no raw Runtime access.
const std = @import("std");
pub const context = @import("sme-runtime-context-fixture");
const compiler = @import("sme-compiler");
const bank_module = @import("sme-bank");
pub const stream = @import("sme-owned-stream-stage-fixture");
pub const connected = @import("sme-owned-stream-stage-connected");
pub const h = connected.support;
pub const music = h.music;
pub const t = std.testing;
// Static lifetime is required if failed Worker custody retains Host/backing.
// The serial test runner never reinitializes a nonempty counter.
var budget = connected.Budget.init(t.allocator, 0);
pub const a = budget.allocator();
pub fn beginBudget() !void {
    try t.expectEqual(@as(usize, 0), budget.used.load(.acquire));
    budget.peak.store(0, .release);
}
pub fn endBudget() void {
    const retained = budget.used.load(.acquire);
    std.debug.print("owned-resident-selector requested peak={d}, retained={d}; native codec/stack/RSS excluded\n", .{ budget.peak.load(.acquire), retained });
    if (retained != 0) @panic("resident-selector requested-byte custody not returned");
}
pub const Session = music.OwnedStreamStageSessionV1;
pub const Ticket = music.MusicRequestTicketV1;
pub const Receipt = music.MusicRuntimeReceiptV1;
pub const Terminal = @FieldType(@FieldType(Receipt, "event"), "terminal");

fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, text.*, old));
    const next = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = next;
}
const expected_platform: bank_module.schema.Platform = .{
    .resident_limit_bytes = 16777216,
    .max_bank_bytes = 16777216,
    .max_blob_bytes = 8388608,
    .max_chunk_bytes = 262144,
    .max_table_records = 4096,
    .max_grid_entries = 1048576,
    .max_tempo_spans = 65536,
    .max_logic_instructions = 4096,
    .max_logic_stack = 64,
    .max_planner_phases = 64,
    .max_planner_candidates = 4096,
    .max_fill_steps = 16,
    .max_required_chunks = 256,
    .planner_minimum_window_frames = 512,
};
fn verifyPlatform(platform: bank_module.schema.Platform) !void {
    inline for (std.meta.fields(bank_module.schema.Platform)) |field| {
        if (comptime !std.mem.eql(u8, field.name, "key") and !std.mem.eql(u8, field.name, "profile_hash"))
            try t.expectEqual(@field(expected_platform, field.name), @field(platform, field.name));
    }
}
pub fn build() ![]u8 {
    var source = try context.sourceTextWithAllocator(a);
    defer a.free(source);
    // Keep the existing compiler/selector graph. Only bool varies at runtime;
    // other authored typed values start at their known true comparison values.
    try replace(&source, "initial_integer=-9223372036854775790", "initial_integer=-9223372036854775791");
    try replace(&source, "initial_scalar=0.25", "initial_scalar=0.5");
    try replace(&source, "initial_id=18446744073709551615", "initial_id=18446744073709551614");
    try replace(&source, "resident_limit_bytes=1048576",
        \\resident_limit_bytes=16777216
        \\max_bank_bytes=16777216
        \\max_blob_bytes=8388608
        \\max_chunk_bytes=262144
        \\max_table_records=4096
        \\max_grid_entries=1048576
        \\max_tempo_spans=65536
        \\max_logic_instructions=4096
        \\max_logic_stack=64
        \\max_planner_phases=64
        \\max_planner_candidates=4096
        \\max_fill_steps=16
        \\max_required_chunks=256
        \\planner_minimum_window_frames=512
    );
    const paths = [_][]const u8{ "early-path-active", "early-path-calm", "context-high-path" };
    for (paths) |id| {
        const old = try std.fmt.allocPrint(a, "id=\"{s}\"\ntransition=", .{id});
        defer a.free(old);
        const new = try std.fmt.allocPrint(a, "id=\"{s}\"\nhandoff=\"hard_cut\"\ntransition=", .{id});
        defer a.free(new);
        try replace(&source, old, new);
    }
    var ast = try compiler.parse(a, source);
    defer ast.deinit();
    const platform = ast.tables.platforms[ast.metadata.profile];
    try verifyPlatform(platform);
    const hash = h.rt.virtual_voice.platformHash(platform);
    const hex = std.fmt.bytesToHex(hash, .lower);
    try replace(&source, "2626262626262626262626262626262626262626262626262626262626262626", &hex);
    const bytes = try context.base.buildSourceWithPasses(a, source, @import("sme-logic-compiler").install);
    errdefer a.free(bytes);
    var loaded = try bank_module.MusicBank.load(a, bytes);
    defer loaded.deinit();
    try t.expectEqual(@as(usize, 2), loaded.tables.states.len);
    try t.expectEqual(@as(usize, 3), loaded.tables.segments.len);
    try t.expectEqual(@as(usize, 4), loaded.tables.contexts.len);
    try t.expectEqualDeep(hash, loaded.tables.platforms[loaded.metadata.profile].profile_hash);
    try verifyPlatform(loaded.tables.platforms[loaded.metadata.profile]);
    for (loaded.tables.sounds) |sound| try t.expectEqual(.resident, sound.storage);
    return bytes;
}

pub const Host = struct {
    bytes: []u8,
    session: *Session,
    worker: h.Worker,
    bank: music.MusicBankRefV1,
    load_ticket: ?music.MusicLoadTicketV1 = null,
    ticks: usize = 0,
    quanta: usize = 0,
    capture_start: u64 = 0,
    capture: [8192 * 2]f32 = undefined,
    captured: usize = 0,
    keep_capture: bool = false,
    closed: bool = false,
    pub fn create() !*Host {
        var retain = false;
        const self = try a.create(Host);
        errdefer if (!retain) a.destroy(self);
        const bytes = try build();
        errdefer if (!retain) a.free(bytes);
        const admission = try stream.admissionFromBank(a, bytes);
        const sfx = [_]f32{0};
        const session = try Session.create(a, h.configuration, admission, .{ .event_id = h.event_id, .mono_48k_samples = &sfx });
        retain = true;
        self.* = .{ .bytes = bytes, .session = session, .worker = .{ .session = session }, .bank = undefined };
        // After publishing facade ownership, failure retains backing rather than
        // freeing data reachable by a Worker or pretending to have closed it.
        self.worker.start() catch |spawn_error| {
            // Spawn failure means no Worker exists. Attempt the real empty
            // facade shutdown/close before retaining anything. Preserve the
            // original startup error even if bounded cleanup also fails.
            self.finish() catch |cleanup_error| std.debug.print(
                "resident-selector spawn failure {s}; cleanup retained: {s}\n",
                .{ @errorName(spawn_error), @errorName(cleanup_error) },
            );
            return spawn_error;
        };
        errdefer self.cleanup();
        const ticket = try self.session.loadPlain(bytes);
        self.load_ticket = ticket;
        _ = try self.worker.one();
        const result = try self.session.pollLoad(ticket);
        try t.expect(result == .ready);
        self.bank = result.ready.bank;
        try self.session.acknowledgeLoad(ticket);
        self.load_ticket = null;
        return self;
    }
    pub fn tick(self: *Host) !void {
        if (self.ticks >= 2048) return error.FixedControlBudgetExceeded;
        self.ticks += 1;
        _ = try self.session.controlTick(h.rt.max_control_drain);
    }
    pub fn step(self: *Host) !void {
        if (self.worker.thread != null) _ = try self.worker.one();
        try self.tick();
        if (self.quanta >= 256) return error.FixedFrameBudgetExceeded;
        var pcm: [512]f32 = undefined;
        try self.session.renderInto(&pcm, 256);
        self.quanta += 1;
        if (self.keep_capture) {
            if (self.captured + pcm.len > self.capture.len) return error.FixedCaptureBudgetExceeded;
            @memcpy(self.capture[self.captured..][0..pcm.len], &pcm);
            self.captured += pcm.len;
        }
        try self.tick();
    }
    pub fn beginCapture(self: *Host) !void {
        self.capture_start = (try self.session.status()).frame;
        self.captured = 0;
        self.keep_capture = true;
    }
    pub fn terminal(self: *Host, ticket: Ticket) !Terminal {
        var accepted: usize = 0;
        for (0..32) |_| {
            while (try self.session.pollReceipt()) |receipt| {
                try t.expectEqualDeep(ticket, receipt.ticket);
                switch (receipt.event) {
                    .accepted => accepted += 1,
                    .terminal => |value| { try t.expectEqual(@as(usize, 1), accepted); return value; },
                }
            }
            try self.step();
        }
        return error.MissingTerminal;
    }
    pub fn pair(self: *Host, ticket: Ticket) !Terminal {
        const accepted = (try self.session.pollReceipt()) orelse return error.MissingAccepted;
        try t.expectEqualDeep(ticket, accepted.ticket);
        try t.expect(accepted.event == .accepted);
        const receipt = (try self.session.pollReceipt()) orelse return error.MissingTerminal;
        try t.expectEqualDeep(ticket, receipt.ticket);
        try t.expect(receipt.event == .terminal);
        try t.expect((try self.session.pollReceipt()) == null);
        if (receipt.event.terminal == .control_applied) {
            const applied = receipt.event.terminal.control_applied;
            try t.expectEqual(accepted.event.accepted.control_tick, applied.control_tick);
            try t.expectEqual(accepted.event.accepted.render_frame, applied.render_frame);
        }
        return receipt.event.terminal;
    }
    pub fn start(self: *Host) !void {
        const result = try self.terminal(try self.session.start(self.bank, context.state_source));
        try t.expect(result == .executed);
    }
    pub fn boolean(self: *Host, value: bool) !void {
        const before = try self.session.snapshot();
        const ticket = try self.session.setResidentContextBool(self.bank, context.keys[0], value);
        try self.tick();
        const result = try self.pair(ticket);
        try t.expect(result == .control_applied);
        const after = try self.session.snapshot();
        try t.expectEqual(before.render_frame, result.control_applied.render_frame);
        try t.expectEqual(before.render_frame, after.render_frame);
        try t.expectEqual(before.committed_segment, after.committed_segment);
        try t.expectEqual(before.committed_state, after.committed_state);
        try t.expectEqual(before.transport_epoch, after.transport_epoch);
    }
    pub fn selected(self: *Host, enabled: bool) !void {
        try self.beginCapture();
        try self.selectedTicket(try self.session.requestResidentState(self.bank, context.state_target), enabled);
    }
    pub fn selectedTicket(self: *Host, ticket: Ticket, enabled: bool) !void {
        const result = try self.terminal(ticket);
        try t.expect(result == .executed);
        const at: usize = @intCast((result.executed.effective_frame - self.capture_start) * 2);
        while (self.captured < at + 98 * 2) try self.step();
        self.keep_capture = false;
        const pcm = self.capture[0..self.captured];
        try t.expect(pcm[at] > 0.001);
        if (enabled) {
            try t.expectApproxEqAbs(@as(f32, 0), pcm[at + 40 * 2], 0.000001);
            try t.expectApproxEqAbs(pcm[at], pcm[at + 96 * 2], 0.000001);
        } else {
            try t.expect(pcm[at + 40 * 2] > pcm[at]);
            try t.expectApproxEqAbs(@as(f32, 0), pcm[at + 96 * 2], 0.000001);
        }
        try t.expectEqual(if (enabled) context.segment_high else context.segment_low, (try self.session.snapshot()).committed_segment);
    }
    pub fn finish(self: *Host) !void {
        self.keep_capture = false;
        if (self.worker.thread != null and self.worker.request.load(.acquire) != self.worker.completed.load(.acquire))
            _ = try self.worker.finishOne(self.worker.request.load(.acquire));
        self.session.beginShutdown() catch |err| switch (err) {
            error.DrainPending, error.CommandQueueFull => {},
            else => return err,
        };
        for (0..96) |_| {
            if (self.load_ticket) |ticket| {
                const actual = try self.session.pollLoad(ticket);
                if (actual != .pending) {
                    try self.session.acknowledgeLoad(ticket);
                    self.load_ticket = null;
                }
            }
            while (try self.session.pollReceipt()) |_| {}
            while (try self.session.pollCompletion()) |_| {}
            const d = try self.session.shutdownStatus();
            // Drained mixer/lease counters do not prove that the Control
            // collector has withdrawn the current Generation. Observe the
            // real opaque binding after completion polling, before joining.
            const observed = try self.session.status();
            if (self.load_ticket == null and d.control_drained and d.load_transactions == 0 and d.active_music_groups == 0 and d.retired_music_groups == 0 and d.sample_leases == 0 and d.provider_sources == 0 and !d.source_close_pending and observed.binding != null and observed.binding.?.current == null) break;
            try self.step();
        } else return error.FixedShutdownDrainBudgetExceeded;
        try self.worker.join();
        const report = try self.session.close();
        self.closed = true;
        if (report.shutdown.sample_leases != 0 or report.shutdown.live_instances != 0) @panic("close retained resource custody");
        a.free(self.bytes);
        a.destroy(self);
    }
    pub fn cleanup(self: *Host) void {
        self.finish() catch |err| {
            self.worker.join() catch {};
            std.debug.print("resident-selector retained unresolved ownership: {s}\n", .{@errorName(err)});
        };
    }
};
