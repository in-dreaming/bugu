const std = @import("std");
const r = @import("sme-ui").resources;
const t = std.testing;
const windows = @import("builtin").os.tag == .windows;
test "Windows roots are fully qualified on every test host" {
    try t.expect(r.fullyQualifiedWindows("C:/repo"));
    try t.expect(r.fullyQualifiedWindows("//server/share/repo"));
    for ([_][]const u8{ "/repo", "C:repo", "repo", "//server", "//?/C:/repo", "//./pipe/name" }) |path| try t.expect(!r.fullyQualifiedWindows(path));
}
test "installed resources follow relocated executable not working directory" {
    const base = if (windows) "C:/relocated package" else "/relocated package";
    const exe = try std.fs.path.join(t.allocator, &.{base, "bin", "sme-debug"});
    defer t.allocator.free(exe);
    var paths = try r.resolve(t.allocator, exe, null);
    defer paths.deinit();
    const expected = try std.fs.path.join(t.allocator, &.{base, "src/resources/sme/glyph_draw.slang"});
    defer t.allocator.free(expected);
    try t.expectEqualStrings(expected, paths.shader);
    try t.expect(std.mem.endsWith(u8, paths.font, "NotoSansCJKsc-Regular.otf"));
}
test "development selection is explicit absolute and never fallback" {
    try t.expectError(error.InvalidResourceRoot, r.parsePrefix(&.{"--development-repo", "relative"}));
    try t.expectError(error.ExpectedDevelopmentRepository, r.parsePrefix(&.{"--development-repo"}));
    try t.expectEqual(@as(usize, 0), (try r.parsePrefix(&.{"--recording", "a", "b"})).consumed);
    const root = if (windows) "C:/repo" else "/repo";
    const prefix = try r.parsePrefix(&.{"--development-repo", root, "project"});
    try t.expectEqual(@as(usize, 2), prefix.consumed);
    var paths = try r.resolve(t.allocator, "unused", prefix.development_repo);
    defer paths.deinit();
    const expected = try std.fs.path.join(t.allocator, &.{root, "tools/sme_ui/glyph_draw.slang"});
    defer t.allocator.free(expected);
    try t.expectEqualStrings(expected, paths.shader);
    try t.expectError(error.InvalidResourceRoot, r.resolve(t.allocator, "sme-debug", null));
    try t.expectError(error.InvalidPackageExecutable, r.resolve(t.allocator, if (windows) "C:/not-bin/sme-debug" else "/not-bin/sme-debug", null));
    try t.expectError(error.InvalidResourceRoot, r.resolve(t.allocator, "unused", "/bad\x00root"));
}
test "missing selected resources fail closed without repository fallback" {
    var paths = try r.resolve(t.allocator, if (windows) "C:/__bugu_missing_resources__/bin/sme-debug" else "/__bugu_missing_resources__/bin/sme-debug", null);
    defer paths.deinit();
    try t.expectError(error.FontResourceUnavailable, paths.validate(t.io));
}
