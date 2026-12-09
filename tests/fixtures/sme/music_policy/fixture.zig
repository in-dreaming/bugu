//! Scoped TASK015 typed authoring over real WAV import and normal domain passes.
//! Reuses only the existing source fixture's authored text and waveform oracle.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const compiler = @import("sme-compiler");
const producer = @import("sme-music-policy-compiler");
const base = @import("sme-bus-bank-fixture");
const media = @import("sme-media-pipeline");
fn write(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}
pub const Session = struct {
    allocator: std.mem.Allocator,
    ast: compiler.SourceAST,
    pipeline: media.Pipeline,
    registry: compiler.Registry,
    reads: usize = 0,
    pub fn create(allocator: std.mem.Allocator, enabled: bool) !*Session {
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        const text = if (enabled) base.source ++ "\n[[parameters]]\nid=\"policy-openness\"\n[[contexts]]\nid=\"policy-context\"\n[[logic]]\nid=\"policy-enabled\"\ninstructions={first=0,count=1}\n[[instructions]]\nid=\"policy-true\"\nop=\"push_bool\"\n" else base.source;
        var ast = try compiler.parse(allocator, text);
        errdefer ast.deinit();
        if (enabled) {
            ast.metadata.required_capabilities |= s.bit(.music_policy_v1);
            ast.metadata.required_capabilities |= s.bit(.logic);
            const cues = try ast.arena.allocator().dupe(s.Cue, ast.tables.cues);
            cues[4].kind = .stinger;
            ast.tables.cues = cues;
        }
        self.* = .{ .allocator = allocator, .ast = ast, .pipeline = .{ .resolver = .{ .context = self, .read = read } }, .registry = .{} };
        try self.registry.registerMediaProviderContext(self.pipeline.provider());
        try @import("sme-tempo").install(&self.registry);
        if (enabled) try @import("sme-logic-compiler").install(&self.registry);
        try @import("sme-selection-compiler").install(&self.registry);
        try @import("sme-transition-compiler").install(&self.registry);
        try @import("sme-bus-graph-compiler").install(&self.registry);
        try producer.install(&self.registry);
        return self;
    }
    pub fn attach(self: *Session) !void {
        const t = self.ast.tables;
        const stingers = [_]producer.source.Stinger{.{ .key = t.cues[4].key, .segment = 2, .cue = 4, .overrides = .{ .deadline_frames = 12345 } }};
        const inputs = [_]producer.source.Input{.{ .parameter = 0, .kind = .openness, .overrides = .{ .neutral_q16 = 16384 } }};
        const profiles = [_]producer.source.Profile{.{ .key = t.parameters[0].key, .inputs = &inputs }};
        const ducks = [_]producer.source.Duck{.{ .key = t.buses[0].key, .bus = 0, .reduction_db = 12, .priority = 7, .authored_order = 3, .attack_frames = 48, .hold_frames = 96, .release_frames = 144 }};
        try producer.attach(&self.ast, .{ .sample_rate = 48000, .platform = .{ .max_stingers = 12, .stinger = .{ .priority = 4, .duck_preset = @as(?u64, t.buses[0].key.id) } }, .stingers = &stingers, .profiles = &profiles, .ducks = &ducks });
    }
    pub fn build(self: *Session) !compiler.BuildResult {
        return self.registry.buildAST(self.allocator, &self.ast);
    }
    pub fn deinit(self: *Session) void {
        self.ast.deinit();
        self.allocator.destroy(self);
    }
    fn read(context: *anyopaque, allocator: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Session = @ptrCast(@alignCast(context));
        const paths = [_][]const u8{ "calm-a.wav", "calm-b.wav", "active-a.wav", "active-b.wav", "sfx.wav" };
        var selected: ?usize = null;
        for (paths, 0..) |path, i| if (std.mem.eql(u8, path, input.path)) {
            selected = i;
            break;
        };
        const index = selected orelse return error.SourceReadFailed;
        const length = 44 + @as(usize, base.segment_frames) * 2;
        if (length > limit) return error.ResourceLimitExceeded;
        const out = try allocator.alloc(u8, length);
        @memset(out, 0);
        @memcpy(out[0..4], "RIFF");
        write(u32, out, 4, @intCast(length - 8));
        @memcpy(out[8..16], "WAVEfmt ");
        write(u32, out, 16, 16);
        write(u16, out, 20, 1);
        write(u16, out, 22, 1);
        write(u32, out, 24, 48000);
        write(u32, out, 28, 96000);
        write(u16, out, 32, 2);
        write(u16, out, 34, 16);
        @memcpy(out[36..40], "data");
        write(u32, out, 40, @intCast(length - 44));
        for (0..base.segment_frames) |frame| write(i16, out, 44 + frame * 2, base.pcm16(base.pulses[index], frame, 0));
        self.reads += 1;
        return out;
    }
};
