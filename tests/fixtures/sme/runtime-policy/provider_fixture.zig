//! Author retirement regression fixture, adopted from the preserved 039
//! independent provider witness. Compiles normal authored media and drives
//! the actual ControlRuntime, RuntimeRenderer and fixed-quantum adapter.
const std = @import("std");
pub const audio = @import("bugu_audio");
pub const rt = audio.runtime;
pub const music = audio.music;
pub const bank = @import("sme-bank");
pub const compiler = @import("sme-compiler");
const producer = @import("sme-music-policy-compiler");
const pf = @import("sme-music-policy-fixture");
pub const base = @import("sme-bus-bank-fixture");
pub const t = std.testing;
pub const a = t.allocator;
pub const preset = music.DuckPresetId.fromName("early-mono") catch unreachable;
pub const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
pub const Options = struct { hold: u32 = 480000, release: u32 = 2048, streaming: bool = false };
fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    const value = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = value;
}
pub fn build(options: Options) !compiler.BuildResult {
    const session = try pf.Session.create(a, false);
    defer session.deinit();
    var text = try base.stereoSource(a, rt.channel_layout.mono);
    defer a.free(text);
    // The base graph uses dialogue only as a detector lane. This independent
    // consumer authors an actual output route for ordinary audible SFX.
    const routed = try std.mem.concat(a, u8, &.{ text, "\n[[graph_edges]]\nid=\"independent-sfx-audible\"\nsource=\"dialogue\"\ndestination=\"output\"\n" });
    a.free(text);
    text = routed;
    if (options.streaming) {
        try replace(&text, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
        try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
        try replace(&text, "storage=\"streaming\"\nlayers={first=4,count=1}", "storage=\"resident\"\nlayers={first=4,count=1}");
    }
    const ast = try compiler.parse(a, text);
    session.ast.deinit();
    session.ast = ast;
    session.ast.metadata.required_capabilities |= bank.schema.bit(.music_policy_v1);
    const ducks = [_]producer.source.Duck{.{ .key = session.ast.tables.buses[0].key, .bus = 0, .reduction_db = 6, .priority = 0, .authored_order = 0, .attack_frames = 0, .hold_frames = options.hold, .release_frames = options.release }};
    try producer.attach(&session.ast, .{ .sample_rate = 48000, .ducks = &ducks });
    return session.build();
}
pub const Host = struct {
    control: *audio.ControlRuntime,
    renderer: *audio.RuntimeRenderer,
    owner: *music.MusicRuntime,
    adapter: audio.device.RuntimeFixedQuantumAdapter,
    bank_ref: ?music.MusicBankRefV1 = null,
    live: bool = true,
    pub fn create() !*Host {
        return createAllocator(a);
    }
    pub fn createAllocator(owner_allocator: std.mem.Allocator) !*Host {
        const control = try audio.ControlRuntime.create(a);
        errdefer a.destroy(control);
        const renderer = try a.create(audio.RuntimeRenderer);
        errdefer a.destroy(renderer);
        renderer.* = audio.RuntimeRenderer.init(control, 48000);
        const owner = try music.MusicRuntime.createV1(owner_allocator, control, renderer, .{ .control_driver = .integrated, .policy_support = .duck_v1, .quantum_frames = 64 });
        const self = try a.create(Host);
        self.* = .{ .control = control, .renderer = renderer, .owner = owner, .adapter = try audio.device.RuntimeFixedQuantumAdapter.init(renderer, 64, 2) };
        return self;
    }
    pub fn pump(self: *Host) !void {
        _ = try self.control.controlTickV1(rt.max_control_drain);
    }
    pub fn render(self: *Host, frames: u32) ![]f32 {
        const out = try a.alloc(f32, @as(usize, frames) * 2);
        errdefer a.free(out);
        try self.adapter.renderChecked(out, frames);
        return out;
    }
    pub fn advance(self: *Host, frames: u32) !void {
        const pcm = try self.render(frames);
        a.free(pcm);
    }
    pub fn load(self: *Host, bytes: []const u8) !void {
        const ticket = try self.owner.loadBank(bytes);
        try self.completeLoad(ticket);
    }
    pub fn completeLoad(self: *Host, ticket: music.MusicLoadTicketV1) !void {
        try t.expect(!(try self.owner.loadProgressV1(ticket)).render_permitted);
        try t.expect(try self.owner.workerOneV1());
        for (0..16) |_| {
            try self.pump();
            const progress = try self.owner.loadProgressV1(ticket);
            const status = try self.owner.pollLoad(ticket);
            if (status == .failed) return error.UnexpectedLoadFailure;
            if (status == .ready) {
                try t.expect(self.renderer.callObservation().sequence > 0);
                self.bank_ref = status.ready.bank;
                try self.owner.acknowledgeLoad(ticket);
                return;
            }
            if (progress.render_permitted) {
                try t.expectEqual(.bootstrap, progress.stage);
                try self.advance(64);
            } else try t.expectEqual(@as(u64, 0), self.renderer.callObservation().sequence);
        }
        return error.BootstrapDidNotComplete;
    }
    pub fn terminal(self: *Host, ticket: music.MusicRequestTicketV1) !?Terminal {
        var found: ?Terminal = null;
        while (try self.owner.pollReceiptV1()) |receipt| {
            if (std.meta.eql(ticket, receipt.ticket) and receipt.event == .terminal) {
                try t.expect(found == null);
                found = receipt.event.terminal;
            }
        }
        return found;
    }
    pub fn waitTerminal(self: *Host, ticket: music.MusicRequestTicketV1) !Terminal {
        for (0..80) |_| {
            try self.pump();
            if (try self.terminal(ticket)) |value| return value;
            try self.advance(64);
        }
        return error.RequestDidNotFinish;
    }
    pub fn begin(self: *Host, id: u64) !music.MusicRequestTicketV1 {
        const ticket = try self.owner.submitV1(self.bank_ref.?, .{ .begin_duck = .{ .id = @enumFromInt(id), .preset = preset } });
        const result = try self.waitTerminal(ticket);
        try t.expect(result == .executed);
        const life = try self.owner.duckLifetimeV1(ticket);
        try t.expect(life.begin_phase != null and !life.physical_drained);
        return ticket;
    }
    pub fn start(self: *Host) !music.MusicRequestTicketV1 {
        const ticket = try self.owner.start(self.bank_ref.?, base.state_calm);
        try t.expect((try self.waitTerminal(ticket)) == .executed);
        return ticket;
    }
    pub fn sfx(self: *Host) !rt.InstanceHandle {
        const sound = try self.owner.acquireSoundV1(self.bank_ref.?, base.sound_sfx);
        defer sound.release();
        const instance = try self.control.reserveInstance();
        try self.control.submitPlay(.{ .instance = instance, .owner = sound.owner, .params = .{ .loop = true } });
        try self.pump();
        return instance;
    }
    pub fn expectSfx(self: *Host, instance: rt.InstanceHandle) !void {
        const snapshot = self.control.acquireSnapshot();
        defer snapshot.release();
        for (snapshot.snapshot.voices[0..snapshot.snapshot.voice_count]) |voice| if (voice.instance.eql(instance)) return;
        return error.ForeignSfxStopped;
    }
    pub fn finish(self: *Host) !void {
        if (!self.live) return;
        try self.owner.shutdown();
        // A real fixed-quantum callback supplies the shutdown receipt. Destruction
        // may then need Worker closes; no fabricated frontier or lease removal.
        for (0..80) |_| {
            try self.pump();
            _ = try self.owner.workerOneV1();
            try self.advance(64);
            try self.pump();
            const report = self.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => {
                    for (0..8) |_| {
                        _ = try self.owner.workerOneV1();
                        const closed = self.owner.destroyQuiescent() catch |more| switch (more) {
                            error.DrainPending => continue,
                            else => return more,
                        };
                        try t.expectEqual(@as(u64, 0), closed.sample_leases);
                        self.live = false;
                        return;
                    }
                    continue;
                },
                else => return err,
            };
            try t.expectEqual(@as(u64, 0), report.sample_leases);
            self.live = false;
            return;
        }
        return error.CleanupDidNotDrain;
    }
    pub fn dispose(self: *Host) void {
        if (self.live) self.finish() catch |err| {
            std.debug.print("independent cleanup failed: {s}\n", .{@errorName(err)});
            return;
        };
        a.destroy(self.renderer);
        a.destroy(self.control);
        a.destroy(self);
    }
};
pub fn peak(samples: []const f32) f32 {
    var value: f32 = 0;
    for (samples) |sample| value = @max(value, @abs(sample));
    return value;
}

pub const Provider = struct {
    host: *Host,
    data: [4][]const u8,
    ids: [4]u64,
    hashes: [4][32]u8,
    bank_hash: [32]u8,
    open_slots: [4]bool = @splat(false),
    opens: u32 = 0,
    reads: u32 = 0,
    closes: u32 = 0,
    close_attempts: u32 = 0,
    fail_close_once: bool = false,
    pub fn init(host: *Host, bytes: []const u8) !Provider {
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        var self: Provider = .{ .host = host, .data = undefined, .ids = undefined, .hashes = undefined, .bank_hash = loaded.content_hash };
        var count: usize = 0;
        for (loaded.tables.sounds) |sound| if (sound.storage == .streaming) {
            try t.expect(count < 4);
            self.ids[count] = sound.key.id;
            self.hashes[count] = sound.audio_hash;
            // Provider owns an independent copy of the compiler's encoded Opus;
            // the runtime must obtain it through real open/read/close callbacks.
            self.data[count] = try a.dupe(u8, loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)]);
            count += 1;
        };
        try t.expectEqual(@as(usize, 4), count);
        return self;
    }
    pub fn deinit(self: *Provider) void {
        for (self.data) |bytes| a.free(bytes);
    }
    pub fn api(self: *Provider) music.MusicSourceProviderV1 {
        return .{ .context = self, .open = open, .read_at = read, .close = close };
    }
    fn worker(self: *Provider) music.MusicSourceProviderV1.Error!void {
        if (!self.host.owner.worker_guard.load(.acquire) or self.host.owner.control_guard.load(.acquire)) return error.InvalidSource;
    }
    fn open(raw: *anyopaque, request: music.MusicSourceProviderV1.Request) music.MusicSourceProviderV1.Error!music.MusicSourceProviderV1.Opened {
        const self: *Provider = @ptrCast(@alignCast(raw));
        try self.worker();
        if (!std.mem.eql(u8, &request.bank_hash, &self.bank_hash) or request.asset_generation != base.generation) return error.InvalidSource;
        for (self.ids, 0..) |id, index| if (id == request.sound_id) {
            if (self.open_slots[index] or request.encoded_bytes != self.data[index].len or !std.mem.eql(u8, &request.encoded_hash, &self.hashes[index])) return error.InvalidSource;
            self.open_slots[index] = true;
            self.opens += 1;
            return .{ .token = index + 1, .encoded_bytes = self.data[index].len };
        };
        return error.SourceUnavailable;
    }
    fn read(raw: *anyopaque, token: u64, offset: u64, output: []u8) music.MusicSourceProviderV1.Error!void {
        const self: *Provider = @ptrCast(@alignCast(raw));
        try self.worker();
        if (token == 0 or token > 4) return error.InvalidSource;
        const index: usize = @intCast(token - 1);
        if (!self.open_slots[index] or offset > self.data[index].len or output.len > self.data[index].len - offset) return error.InvalidSource;
        @memcpy(output, self.data[index][@intCast(offset)..][0..output.len]);
        self.reads += 1;
    }
    fn close(raw: *anyopaque, token: u64) music.MusicSourceProviderV1.Error!void {
        const self: *Provider = @ptrCast(@alignCast(raw));
        try self.worker();
        self.close_attempts += 1;
        if (self.fail_close_once) {
            self.fail_close_once = false;
            return error.SourceCloseFailed;
        }
        if (token == 0 or token > 4) return error.InvalidSource;
        const index: usize = @intCast(token - 1);
        if (!self.open_slots[index]) return error.InvalidSource;
        self.open_slots[index] = false;
        self.closes += 1;
    }
};
