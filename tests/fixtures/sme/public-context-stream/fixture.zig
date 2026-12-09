//! Isolated four-type derivative of the genuine four-stem Opus context bank.
//! All source PCM, codecs, loaded tables and selector plans use real pipelines.
const std = @import("std");
const compiler = @import("sme-compiler");
const context_stream = @import("sme-runtime-stream-context-fixture");
const typed = @import("sme-runtime-context-fixture");
pub const base = context_stream.base;
pub const music = base.music;
pub const rt = base.rt;
pub const Rig = base.Rig;
pub const Oracle = base.Oracle;
pub const state = base.state;
pub const segment_low = context_stream.segment_low;
pub const segment_high = context_stream.segment_high;
pub const keys = typed.keys;
pub const true_values = typed.true_values;
pub const false_values = typed.false_values;
pub const payload = typed.payload;
pub const config: music.MusicRuntimeConfigV1 = .{
    .kind = .offline,
    .control_driver = .integrated,
    .quantum_frames = 256,
    .streaming_reservation = .release_profile,
    .snapshot_profile = .stream_direct_v1,
};
const a = std.testing.allocator;
const t = std.testing;
fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, text.*, old));
    const next = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = next;
}
fn installLogic(registry: *compiler.Registry) !void {
    try @import("sme-logic-compiler").install(registry);
}
pub fn build() ![]u8 {
    var text = try a.dupe(u8, base.authored_source);
    defer a.free(text);
    try replace(&text, "\"selection\",\"bus\"", "\"selection\",\"logic\",\"bus\"");
    try replace(&text, "id=\"explore-fixed\"\nkind=\"fixed\"\ncandidates={first=0,count=1}", "id=\"explore-fixed\"\nkind=\"condition\"\ncandidates={first=0,count=2}");
    try replace(&text, "id=\"explore-choice\"\nsegment=\"explore-loop\"", "id=\"explore-choice\"\nsegment=\"explore-loop\"\ncondition=\"context-incomplete\"\nauthored_order=0\n[[candidates]]\nid=\"context-high-choice\"\nsegment=\"tension-loop\"\ncondition=\"context-complete\"\nauthored_order=1");
    for ([_][]const u8{ "tension", "combat", "dialogue" }, 1..) |name, first| {
        const old = try std.fmt.allocPrint(a, "id=\"{s}-fixed\"\nkind=\"fixed\"\ncandidates={{first={d},count=1}}", .{ name, first });
        defer a.free(old);
        const next = try std.fmt.allocPrint(a, "id=\"{s}-fixed\"\nkind=\"fixed\"\ncandidates={{first={d},count=1}}", .{ name, first + 1 });
        defer a.free(next);
        try replace(&text, old, next);
    }
    // Reuse the exact existing authored four-type AND graph. Extract source
    // text only, before compilation; no compiled context or selector is patched.
    const typed_source = try typed.sourceText();
    defer a.free(typed_source);
    const at = std.mem.indexOf(u8, typed_source, "\n[[parameters]]\nid=\"context-unused-parameter\"") orelse return error.InvalidFixture;
    const source = try std.mem.concat(a, u8, &.{ text, typed_source[at..] });
    defer a.free(source);
    const bytes = try base.buildSource(.a, source, installLogic);
    errdefer a.free(bytes);
    var loaded = try base.bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    try t.expectEqual(@as(usize, 4), loaded.tables.contexts.len);
    try t.expectEqual(@as(usize, 2), loaded.tables.logic.len);
    try t.expectEqual(@as(usize, 5), loaded.tables.candidates.len);
    return bytes;
}
pub fn create(bytes: []const u8) !*Rig {
    const rig = try Rig.createWithConfig(config);
    errdefer rig.finish() catch unreachable;
    try rig.load(bytes, try rig.addProvider(0, bytes));
    try t.expectEqual(.ready, (try rig.run.owner.snapshotV1()).state);
    try t.expectEqual(@as(u64, 0), rig.run.owner.tick);
    return rig;
}
pub fn finish(rig: *Rig) void {
    rig.run.owner.failRecordingV1();
    rig.finish() catch unreachable;
}
