//! Public V1 context fixture. Reuses authored early_public source and pulses,
//! but executes the real media, logic, selection, transition and bus compilers.
const std = @import("std");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
pub const runtime = @import("sme-runtime-v1-fixture");
pub const base = @import("sme-early-bank-fixture");
pub const music = runtime.music;
pub const Run = runtime.Run;
pub const a = std.testing.allocator;
pub const state_source = base.state_calm;
pub const state_target = base.state_active;
pub const segment_source = base.segment_calm;
pub const segment_low = base.segment_active;
pub const segment_high = base.segment_sfx;
pub const keys = [_]music.MusicContextId{
    music.MusicContextId.fromName("context-bool") catch unreachable,
    music.MusicContextId.fromName("context-integer") catch unreachable,
    music.MusicContextId.fromName("context-scalar") catch unreachable,
    music.MusicContextId.fromName("context-id") catch unreachable,
};
pub const true_values = [_]music.MusicContextValue{
    .{ .boolean = true },
    .{ .integer = std.math.minInt(i64) + 17 },
    .{ .scalar = 0.5 },
    .{ .id = @enumFromInt(std.math.maxInt(u64) - 1) },
};
pub const false_values = [_]music.MusicContextValue{
    .{ .boolean = false },
    .{ .integer = std.math.minInt(i64) + 18 },
    .{ .scalar = 0.25 },
    .{ .id = @enumFromInt(std.math.maxInt(u64)) },
};
pub fn payload(index: usize, enabled: bool) music.MusicRequestPayload {
    return .{ .set_context = .{ .key = keys[index], .value = if (enabled) true_values[index] else false_values[index] } };
}

fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}
const Sources = struct {
    fn read(_: *anyopaque, allocator: std.mem.Allocator, sound: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const paths = [_][]const u8{ "calm-a.wav", "calm-b.wav", "active-a.wav", "active-b.wav", "sfx.wav" };
        const index = for (paths, 0..) |path, i| {
            if (std.mem.eql(u8, sound.path, path)) break i;
        } else return error.SourceReadFailed;
        const length = 44 + @as(usize, base.segment_frames) * 2;
        if (length > limit) return error.ResourceLimitExceeded;
        const bytes = try allocator.alloc(u8, length);
        @memset(bytes, 0);
        @memcpy(bytes[0..4], "RIFF");
        put(u32, bytes, 4, @intCast(length - 8));
        @memcpy(bytes[8..16], "WAVEfmt ");
        put(u32, bytes, 16, 16);
        put(u16, bytes, 20, 1);
        put(u16, bytes, 22, 1);
        put(u32, bytes, 24, base.sample_rate);
        put(u32, bytes, 28, base.sample_rate * 2);
        put(u16, bytes, 32, 2);
        put(u16, bytes, 34, 16);
        @memcpy(bytes[36..40], "data");
        put(u32, bytes, 40, @intCast(length - 44));
        const pulse = base.pulses[index];
        for (0..base.segment_frames) |frame| {
            const phase = frame % pulse.period;
            const sample: i16 = if (phase < pulse.onset or phase >= pulse.onset + 2 * base.pulse_half_width) 0 else if (phase < pulse.onset + base.pulse_half_width) pulse.amplitude else -pulse.amplitude;
            put(i16, bytes, 44 + frame * 2, sample);
        }
        return bytes;
    }
};
fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    return replaceWithAllocator(a, text, old, new);
}
fn replaceWithAllocator(allocator: std.mem.Allocator, text: *[]u8, old: []const u8, new: []const u8) !void {
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.*, old));
    const result = try std.mem.replaceOwned(u8, allocator, text.*, old, new);
    allocator.free(text.*);
    text.* = result;
}

/// The existing authored four-type condition graph, before on-disk path prefixes.
/// Caller owns the returned source text; build() consumes the same exact bytes.
pub fn sourceText() ![]u8 {
    return sourceTextWithAllocator(a);
}
/// Same authored bytes; callers may account all temporary source allocations.
pub fn sourceTextWithAllocator(allocator: std.mem.Allocator) ![]u8 {
    var text = try allocator.dupe(u8, base.source);
    defer allocator.free(text);
    try replaceWithAllocator(allocator, &text, "\"selection\",\"transitions\"", "\"selection\",\"logic\",\"transitions\"");
    try replaceWithAllocator(allocator, &text, "id=\"early-active-selector\"\ncandidates={first=1,count=1}", "id=\"early-active-selector\"\nkind=\"condition\"\ncandidates={first=1,count=2}");
    try replaceWithAllocator(allocator, &text, "id=\"early-active-candidate\"\nsegment=\"early-active-segment\"", "id=\"early-active-candidate\"\nsegment=\"early-active-segment\"\ncondition=\"context-incomplete\"\nauthored_order=0\n[[candidates]]\nid=\"context-high-candidate\"\nsegment=\"early-sfx-asset\"\ncondition=\"context-complete\"\nauthored_order=1");
    try replaceWithAllocator(allocator, &text, "paths={first=0,count=1}", "paths={first=0,count=2}");
    try replaceWithAllocator(allocator, &text, "paths={first=1,count=1}", "paths={first=2,count=1}");
    try replaceWithAllocator(allocator, &text, "[[transition_paths]]\nid=\"early-path-calm\"", "[[transition_paths]]\nid=\"context-high-path\"\ntransition=\"early-to-active\"\nsource_exit=\"early-calm-exit\"\ntarget_entry=\"early-sfx-entry\"\n[[transition_paths]]\nid=\"early-path-calm\"");
    return std.mem.concat(allocator, u8, &.{ text, "\n", context_source });
}

/// Materialize the original source graph and the same generated WAVs for the
/// authoring project reader. Only its required audio/ path prefix is different.
pub fn setup(io: std.Io, dir: std.Io.Dir) !void {
    var text = try sourceText();
    defer a.free(text);
    const paths = [_][]const u8{ "calm-a.wav", "calm-b.wav", "active-a.wav", "active-b.wav", "sfx.wav" };
    try dir.createDir(io, "audio", .default_dir);
    try dir.createDir(io, "markers", .default_dir);
    var sources: Sources = .{};
    for (paths, 0..) |path, index| {
        const old = try std.fmt.allocPrint(a, "source=\"{s}\"", .{path});
        defer a.free(old);
        const disk_path = try std.fmt.allocPrint(a, "audio/{s}", .{path});
        defer a.free(disk_path);
        const new = try std.fmt.allocPrint(a, "source=\"{s}\"", .{disk_path});
        defer a.free(new);
        try replace(&text, old, new);
        const wav = try Sources.read(&sources, a, .{ .sound = @intCast(index), .path = path }, std.math.maxInt(usize));
        defer a.free(wav);
        try dir.writeFile(io, .{ .sub_path = disk_path, .data = wav });
    }
    try dir.writeFile(io, .{ .sub_path = "project.toml", .data = text });
}

pub fn build() ![]u8 {
    const all = try sourceText();
    defer a.free(all);
    var sources: Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&registry);
    try @import("sme-logic-compiler").install(&registry);
    try @import("sme-selection-compiler").install(&registry);
    try @import("sme-transition-compiler").install(&registry);
    try @import("sme-bus-compiler").install(&registry);
    var compiled = try registry.buildSource(a, all);
    errdefer compiled.deinit();
    var loaded = try bank.MusicBank.load(a, compiled.bytes);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 4), loaded.tables.contexts.len);
    try std.testing.expectEqual(@as(usize, 2), loaded.tables.logic.len);
    try std.testing.expectEqual(@as(usize, 3), loaded.tables.candidates.len);
    a.free(compiled.report.storage_decisions);
    return compiled.bytes;
}

pub fn create(bytes: []const u8, config: music.MusicRuntimeConfigV1) !*Run {
    const run = try Run.create(config);
    errdefer run.finish() catch unreachable;
    const load = try run.owner.loadBank(bytes);
    try std.testing.expect(try run.owner.workerOneV1());
    const result = try run.owner.pollLoad(load);
    try std.testing.expect(result == .ready);
    run.bank = result.ready.bank;
    try run.owner.acknowledgeLoad(load);
    return run;
}

const context_source =
    \\[[parameters]]
    \\id="context-unused-parameter"
    \\[[contexts]]
    \\id="context-bool"
    \\kind="boolean"
    \\initial_integer=0
    \\[[contexts]]
    \\id="context-integer"
    \\kind="integer"
    \\initial_integer=-9223372036854775790
    \\[[contexts]]
    \\id="context-scalar"
    \\kind="scalar"
    \\initial_scalar=0.25
    \\[[contexts]]
    \\id="context-id"
    \\kind="id"
    \\initial_id=18446744073709551615
    \\[[logic]]
    \\id="context-complete"
    \\instructions={first=0,count=14}
    \\[[logic]]
    \\id="context-incomplete"
    \\instructions={first=14,count=15}
    \\[[instructions]]
    \\id="complete-0"
    \\op="load_context"
    \\reference="context-bool"
    \\[[instructions]]
    \\id="complete-1"
    \\op="load_context"
    \\reference="context-integer"
    \\[[instructions]]
    \\id="complete-2"
    \\op="push_integer"
    \\integer=-9223372036854775791
    \\[[instructions]]
    \\id="complete-3"
    \\op="eq"
    \\[[instructions]]
    \\id="complete-4"
    \\op="and_op"
    \\[[instructions]]
    \\id="complete-5"
    \\op="load_context"
    \\reference="context-scalar"
    \\[[instructions]]
    \\id="complete-6"
    \\op="push_number"
    \\number=0.5
    \\[[instructions]]
    \\id="complete-7"
    \\op="eq"
    \\[[instructions]]
    \\id="complete-8"
    \\op="and_op"
    \\[[instructions]]
    \\id="complete-9"
    \\op="load_context"
    \\reference="context-id"
    \\[[instructions]]
    \\id="complete-10"
    \\op="push_id"
    \\unsigned=18446744073709551614
    \\[[instructions]]
    \\id="complete-11"
    \\op="eq"
    \\[[instructions]]
    \\id="complete-12"
    \\op="and_op"
    \\[[instructions]]
    \\id="complete-13"
    \\op="return_bool"
    \\[[instructions]]
    \\id="incomplete-0"
    \\op="load_context"
    \\reference="context-bool"
    \\[[instructions]]
    \\id="incomplete-1"
    \\op="load_context"
    \\reference="context-integer"
    \\[[instructions]]
    \\id="incomplete-2"
    \\op="push_integer"
    \\integer=-9223372036854775791
    \\[[instructions]]
    \\id="incomplete-3"
    \\op="eq"
    \\[[instructions]]
    \\id="incomplete-4"
    \\op="and_op"
    \\[[instructions]]
    \\id="incomplete-5"
    \\op="load_context"
    \\reference="context-scalar"
    \\[[instructions]]
    \\id="incomplete-6"
    \\op="push_number"
    \\number=0.5
    \\[[instructions]]
    \\id="incomplete-7"
    \\op="eq"
    \\[[instructions]]
    \\id="incomplete-8"
    \\op="and_op"
    \\[[instructions]]
    \\id="incomplete-9"
    \\op="load_context"
    \\reference="context-id"
    \\[[instructions]]
    \\id="incomplete-10"
    \\op="push_id"
    \\unsigned=18446744073709551614
    \\[[instructions]]
    \\id="incomplete-11"
    \\op="eq"
    \\[[instructions]]
    \\id="incomplete-12"
    \\op="and_op"
    \\[[instructions]]
    \\id="incomplete-13"
    \\op="not_op"
    \\[[instructions]]
    \\id="incomplete-14"
    \\op="return_bool"
;
