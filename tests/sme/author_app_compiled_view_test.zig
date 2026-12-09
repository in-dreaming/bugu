//! New retained-product consumer tests; not independent whole-bank acceptance.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
fn setup(root: std.Io.Dir) !void {
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    const source = try fixture.source(a, 9600, 1, "mono", 4); defer a.free(source);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
    try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.src44100 });
}
fn release(workspace: *work.Workspace, request: *work.Request) void {
    if (!request.finished) {
        if (request.result == .pending) request.cancel() catch unreachable;
        _ = workspace.finish(request) catch unreachable;
    }
    request.deinit();
}

test "inspector retains real compiler product and rejects stale source view" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup(); try setup(tmp.dir);
    var workspace = work.Workspace.init(a); defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const doc = try workspace.get(id);
    var request = try workspace.begin(id, doc.revision, .validate); defer release(&workspace, &request);
    try request.runForInspection(io, .{});
    try std.testing.expect(request.result == .validated);
    try std.testing.expectError(error.ProductUnavailable, request.takeProduct());
    _ = try workspace.finish(&request);
    var view = try app.compiled_view.View.take(&request); defer view.deinit();
    try std.testing.expect(view.current(doc));
    const report = try view.report(doc);
    try std.testing.expect(report.bank_bytes.? > 0);
    try std.testing.expectEqualSlices(u8, &view.receipt.artifact_hash, &report.artifact_hash.?);
    try std.testing.expectError(error.ProductUnavailable, request.takeProduct());
    const changed = try std.mem.concat(a, u8, &.{ doc.source(), "\n# newer\n" }); defer a.free(changed);
    _ = try doc.replace(doc.revision, changed);
    try std.testing.expect(!view.current(doc));
    try std.testing.expectError(error.StaleRevision, view.report(doc));
}

test "ordinary workspace run keeps original disposable product lifetime" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup(); try setup(tmp.dir);
    var workspace = work.Workspace.init(a); defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const doc = try workspace.get(id);
    var request = try workspace.begin(id, doc.revision, .validate); defer release(&workspace, &request);
    try request.run(io, .{});
    _ = try workspace.finish(&request);
    try std.testing.expect(request.result == .validated);
    try std.testing.expectError(error.ProductUnavailable, request.takeProduct());
}

test "untaken inspector product is released with completed request" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup(); try setup(tmp.dir);
    var workspace = work.Workspace.init(a); defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const doc = try workspace.get(id);
    var request = try workspace.begin(id, doc.revision, .validate); defer release(&workspace, &request);
    try request.runForInspection(io, .{});
    _ = try workspace.finish(&request);
    try std.testing.expect(request.retained_product != null);
    // The testing allocator verifies the deferred owning request disposal.
}
