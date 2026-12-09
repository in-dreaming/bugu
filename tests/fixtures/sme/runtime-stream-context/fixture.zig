//! A source-only, no-transition condition derivative of stream_reload. All 16
//! original WAVs pass through the media compiler into real four-stem Opus.
const std = @import("std");
const compiler = @import("sme-compiler");
pub const base = @import("sme-stream-reload-fixture");
pub const music = base.music;
pub const rt = base.rt;
pub const Rig = base.Rig;
pub const Oracle = base.Oracle;
pub const state = base.state;
pub const segment_low: music.SegmentId = @enumFromInt(base.segment_id);
pub const segment_high: music.SegmentId = @enumFromInt(base.bank.schema.music.hashName("tension-loop") catch unreachable);
pub const context_key = music.MusicContextId.fromName("stream-context-tension") catch unreachable;
const a = std.testing.allocator;
const t = std.testing;

pub fn payload(enabled: bool) music.MusicRequestPayload {
    return .{ .set_context = .{ .key = context_key, .value = .{ .boolean = enabled } } };
}
fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, text.*, old));
    const changed = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = changed;
}
fn installLogic(registry: *compiler.Registry) !void {
    try @import("sme-logic-compiler").install(registry);
}
pub fn build() ![]u8 {
    var text = try a.dupe(u8, base.authored_source);
    defer a.free(text);
    try replace(&text, "\"selection\",\"bus\"", "\"selection\",\"logic\",\"bus\"");
    try replace(&text, "id=\"explore-fixed\"\nkind=\"fixed\"\ncandidates={first=0,count=1}", "id=\"explore-fixed\"\nkind=\"condition\"\ncandidates={first=0,count=2}");
    try replace(&text, "id=\"explore-choice\"\nsegment=\"explore-loop\"", "id=\"explore-choice\"\nsegment=\"explore-loop\"\ncondition=\"stream-context-low\"\nauthored_order=0\n[[candidates]]\nid=\"stream-context-high-choice\"\nsegment=\"tension-loop\"\ncondition=\"stream-context-high\"\nauthored_order=1");
    // The new explore candidate shifts the three unrelated fixed ranges.
    for ([_][]const u8{ "tension", "combat", "dialogue" }, 1..) |name, first| {
        const old = try std.fmt.allocPrint(a, "id=\"{s}-fixed\"\nkind=\"fixed\"\ncandidates={{first={d},count=1}}", .{ name, first });
        defer a.free(old);
        const new = try std.fmt.allocPrint(a, "id=\"{s}-fixed\"\nkind=\"fixed\"\ncandidates={{first={d},count=1}}", .{ name, first + 1 });
        defer a.free(new);
        try replace(&text, old, new);
    }
    const source = try std.mem.concat(a, u8, &.{ text, "\n", context_source });
    defer a.free(source);
    const bytes = try base.buildSource(.a, source, installLogic);
    errdefer a.free(bytes);
    var loaded = try base.bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    try t.expectEqual(@as(usize, 1), loaded.tables.contexts.len);
    try t.expectEqual(@as(usize, 2), loaded.tables.logic.len);
    try t.expectEqual(@as(usize, 5), loaded.tables.candidates.len);
    try t.expectEqual(@as(usize, 0), loaded.tables.transitions.len);
    try t.expectEqual(@as(usize, 0), loaded.tables.transition_paths.len);
    return bytes;
}

const context_source =
    // Bank v1's logic capability requires a nonempty parameter table too.
    \\[[parameters]]
    \\id="stream-context-unused-parameter"
    \\[[contexts]]
    \\id="stream-context-tension"
    \\kind="boolean"
    \\initial_integer=0
    \\[[logic]]
    \\id="stream-context-low"
    \\instructions={first=0,count=3}
    \\[[logic]]
    \\id="stream-context-high"
    \\instructions={first=3,count=2}
    \\[[instructions]]
    \\id="stream-context-low-load"
    \\op="load_context"
    \\reference="stream-context-tension"
    \\[[instructions]]
    \\id="stream-context-low-not"
    \\op="not_op"
    \\[[instructions]]
    \\id="stream-context-low-return"
    \\op="return_bool"
    \\[[instructions]]
    \\id="stream-context-high-load"
    \\op="load_context"
    \\reference="stream-context-tension"
    \\[[instructions]]
    \\id="stream-context-high-return"
    \\op="return_bool"
;
