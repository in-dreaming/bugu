//! R23 migration boundary: absent authored clocks/cues cannot be inferred from
//! otherwise valid original WAV media. Not an automatic historical converter.
const std = @import("std");
const compiler = @import("sme-compiler");
const fixture = @import("sme-early-bank-fixture");
const a = std.testing.allocator;
fn missingReference(needle: []const u8, replacement: []const u8, field: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, fixture.source, needle) != null);
    const source = try std.mem.replaceOwned(u8, a, fixture.source, needle, replacement);
    defer a.free(source);
    var diagnostic: compiler.ParseDiagnostic = .{};
    try std.testing.expectError(error.InvalidReference, compiler.parseDiagnosed(a, source, &diagnostic));
    try std.testing.expectEqualStrings(field, diagnostic.field().?);
    try std.testing.expect(diagnostic.line != null and diagnostic.column != null);
    // The normal producer path must reject too; it cannot infer a tempo/cue
    // from source duration or replace this reference with an arbitrary index.
    try std.testing.expectError(error.InvalidReference, fixture.buildSource(a, source));
}
test "R23 missing authored tempo reference fails with field diagnostic" {
    try missingReference("tempo=\"early-clock\"", "tempo=\"unprovided-clock\"", "tempo");
}
test "R23 missing authored target cue fails with field diagnostic" {
    try missingReference("target_entry=\"early-active-entry\"", "target_entry=\"unprovided-entry\"", "target_entry");
}
test "R23 unchanged authored media and metadata remain genuinely compilable" {
    const bank = try fixture.build(a);
    defer a.free(bank);
    try std.testing.expect(bank.len > 0);
}
