//! New structured editor consumer tests; no native UI or whole-bank acceptance.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const a = std.testing.allocator;
const io = std.testing.io;

test "inspector source field edit uses sole shared parser and one undo transaction" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var workspace = work.Workspace.init(a); defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const doc = try workspace.get(id);
    const original = try a.dupe(u8, doc.source()); defer a.free(original);
    try std.testing.expect(try app.source_edit.replaceField(a, doc, doc.revision, .{ .record = .{ .table = .states, .id = "initial" }, .field = "minimum_hold_bars", .literal = "7" }));
    var diagnostic: work.document.project.ProjectDiagnostic = .{};
    var snapshot = try doc.snapshot(a, &diagnostic); defer snapshot.deinit();
    try std.testing.expectEqual(@as(u16, 7), snapshot.sourceAST().tables.states[0].minimum_hold_bars);
    _ = try doc.undo(doc.revision);
    try std.testing.expectEqualStrings(original, doc.source());
}

test "inspector rejects field line injection and unknown schema field atomically" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var workspace = work.Workspace.init(a); defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const doc = try workspace.get(id);
    const revision = doc.revision;
    try std.testing.expectError(error.InvalidFieldEdit, app.source_edit.replaceField(a, doc, revision, .{ .record = .{ .table = .states, .id = "initial" }, .field = "minimum_hold_bars", .literal = "1\n[[states]]" }));
    try std.testing.expectError(error.UnknownField, app.source_edit.replaceField(a, doc, revision, .{ .record = .{ .table = .states, .id = "initial" }, .field = "invented_field", .literal = "1" }));
    try std.testing.expectEqual(revision, doc.revision);
}

test "inspector replacement bounds are source revision bound" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var workspace = work.Workspace.init(a); defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const doc = try workspace.get(id);
    try std.testing.expectError(error.StaleRevision, app.source_edit.replaceField(a, doc, doc.revision + 1, .{ .record = .{ .table = .states, .id = "initial" }, .field = "minimum_hold_bars", .literal = "1" }));
}

test "inspector unknown record and out-of-range value leave source unchanged" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var workspace = work.Workspace.init(a); defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const doc = try workspace.get(id);
    const original = try a.dupe(u8, doc.source()); defer a.free(original);
    try std.testing.expectError(error.UnknownRecord, app.source_edit.replaceField(a, doc, doc.revision, .{ .record = .{ .table = .states, .id = "missing" }, .field = "minimum_hold_bars", .literal = "1" }));
    try std.testing.expectError(error.FieldOutOfRange, app.source_edit.replaceField(a, doc, doc.revision, .{ .record = .{ .table = .states, .id = "initial" }, .field = "minimum_hold_bars", .literal = "65536" }));
    try std.testing.expectEqualStrings(original, doc.source());
}

test "field literal span preserves indentation comments CRLF and diagnosed rejection" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var workspace = work.Workspace.init(a); defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const doc = try workspace.get(id);
    _ = try app.source_edit.replaceField(a, doc, doc.revision, .{ .record = .{ .table = .states, .id = "initial" }, .field = "minimum_hold_bars", .literal = "7" });
    const decorated = try std.mem.replaceOwned(u8, a, doc.source(), "minimum_hold_bars = 7", "  minimum_hold_bars  =  7  # preserve note\r"); defer a.free(decorated);
    _ = try doc.replace(doc.revision, decorated);
    var diagnostic: work.document.project.ProjectDiagnostic = .{};
    var parsed = try doc.snapshot(a, &diagnostic); defer parsed.deinit();
    var storage: [128]app.source_edit.Field = undefined;
    const fields = try app.source_edit.fields(&parsed, .{ .table = .states, .id = "initial" }, &storage);
    for (fields) |field| if (std.mem.eql(u8, field.name, "minimum_hold_bars")) try std.testing.expectEqualStrings("7", parsed.originalSource()[field.value.start..field.value.end]);
    const revision = doc.revision;
    try std.testing.expect(try app.source_edit.replaceFieldDiagnosed(a, doc, revision, .{ .record = .{ .table = .states, .id = "initial" }, .field = "minimum_hold_bars", .literal = "19" }, doc.limits.source_bytes, &diagnostic));
    try std.testing.expect(std.mem.indexOf(u8, doc.source(), "  minimum_hold_bars  =  19  # preserve note\r\n") != null);
    const unchanged = try a.dupe(u8, doc.source()); defer a.free(unchanged);
    const current = doc.revision;
    try std.testing.expectError(error.FieldOutOfRange, app.source_edit.replaceFieldDiagnosed(a, doc, current, .{ .record = .{ .table = .states, .id = "initial" }, .field = "minimum_hold_bars", .literal = "65536" }, doc.limits.source_bytes, &diagnostic));
    try std.testing.expect(diagnostic.context.line != null);
    try std.testing.expectEqualStrings("minimum_hold_bars", diagnostic.context.field().?);
    try std.testing.expectEqualStrings(unchanged, doc.source());
    try std.testing.expectEqual(current, doc.revision);
}
