//! Fresh consumers of extracted publication and actual build/preview products.
const std = @import("std");
const builtin = @import("builtin");
const pipeline = @import("sme-author-pipeline");
const project = @import("sme-author-project");
const preview = @import("sme-author-preview");
const bundle = @import("sme-author-preview-bundle");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
const Products = struct {
    built: pipeline.Product,
    rendered: preview.Product,
    files: bundle.Bundle,
    fn read(_: *anyopaque, allocator: std.mem.Allocator, _: pipeline.compiler.SoundSource, limit: usize) pipeline.media.Error![]u8 {
        if (media.src44100.len > limit) return error.ResourceLimitExceeded;
        return allocator.dupe(u8, media.src44100);
    }
    fn init() !Products {
        const source = try fixture.source(a, 9600, 1, "mono", 4);
        defer a.free(source);
        var input = try project.parse(a, source);
        defer input.deinit();
        var context: u8 = 0;
        var build_failure: pipeline.Failure = .{};
        var built = try pipeline.build(a, &input, .{ .context = &context, .read = read }, .{}, &build_failure);
        errdefer built.deinit();
        var failure: preview.Failure = .{};
        const initial = input.sourceAST().tables.states[input.sourceAST().metadata.initial_state].key.id;
        var rendered = try preview.render(a, built.bytes.?, .{ .frame_count = 1024 }, &.{.{ .frame = 0, .request = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = @enumFromInt(initial) } } } }}, &failure);
        errdefer rendered.deinit();
        const files = try bundle.prepare(a, &built, &rendered);
        return .{ .built = built, .rendered = rendered, .files = files };
    }
    fn deinit(self: *Products) void {
        self.files.deinit();
        self.rendered.deinit();
        self.built.deinit();
    }
};
fn absent(root: std.Io.Dir, path: []const u8) !void {
    try std.testing.expectError(error.FileNotFound, root.statFile(io, path, .{ .follow_symlinks = false }));
}
fn verifyFiles(root: std.Io.Dir, products: *const Products) !void {
    const output = try root.openDir(io, "fresh", .{ .follow_symlinks = false });
    defer output.close(io);
    for (products.files.files) |file| {
        const actual = try output.readFileAlloc(io, file.name, a, .limited(16 * 1024 * 1024));
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, file.bytes, actual);
    }
}

test "real preview publishes exactly its bank WAV replay schedule and privacy-safe manifest" {
    var products = try Products.init();
    defer products.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var status: bundle.publication.PublicationStatus = .{};
    try products.files.publish(io, tmp.dir, "fresh", .none, &status);
    try verifyFiles(tmp.dir, &products);
    try std.testing.expect(status.payload_published and status.container_retained);
    try std.testing.expectEqual(.unverified, status.container_location);
    try std.testing.expectEqual(@as(?u16, 0o700), status.container_mode_at_acquisition);
    var manifest = try std.json.parseFromSlice(std.json.Value, a, products.files.manifest, .{});
    defer manifest.deinit();
    try std.testing.expect(manifest.value.object.get("fresh_owner_replay_verified").?.bool);
    try std.testing.expect(manifest.value.object.get("complete_recording").?.bool);
    try std.testing.expectEqualStrings("compatibility_resident_stereo", manifest.value.object.get("runtime_mode").?.string);
    try std.testing.expectEqual(@as(i64, 1024), manifest.value.object.get("frame_count").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, products.files.manifest, "private-recording") == null);
    try std.testing.expect(std.mem.indexOf(u8, products.files.manifest, "production note") == null);
    try std.testing.expectError(error.PathAlreadyExists, products.files.publish(io, tmp.dir, "fresh", .none, &status));
    try verifyFiles(tmp.dir, &products);
}

var parent: std.Io.Dir = undefined;
var outer_name: [64]u8 = undefined;
var outer_len: usize = 0;
var reservation_calls: usize = 0;
var rename_calls: usize = 0;
var fail_rename: bool = false;
fn recordContainer(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, permissions: std.Io.Dir.Permissions) std.Io.Dir.CreateDirError!void {
    try io.vtable.dirCreateDir(userdata, dir, path, permissions);
    if (!std.mem.startsWith(u8, path, ".sme-import-")) return;
    if (path.len > outer_name.len) return error.Unexpected;
    parent = dir;
    @memcpy(outer_name[0..path.len], path);
    outer_len = path.len;
    reservation_calls += 1;
}
fn replaceContainer(userdata: ?*anyopaque, old_dir: std.Io.Dir, old_path: []const u8, new_dir: std.Io.Dir, new_path: []const u8) std.Io.Dir.RenamePreserveError!void {
    if (!std.mem.eql(u8, old_path, "payload")) return io.vtable.dirRenamePreserve(userdata, old_dir, old_path, new_dir, new_path);
    rename_calls += 1;
    if (reservation_calls != 1 or outer_len == 0) return error.Unexpected;
    const name = outer_name[0..outer_len];
    parent.renamePreserve(name, parent, "moved-owned", io) catch return error.Unexpected;
    parent.createDir(io, name, .default_dir) catch return error.Unexpected;
    const foreign = parent.openDir(io, name, .{ .follow_symlinks = false }) catch return error.Unexpected;
    defer foreign.close(io);
    const sentinel = foreign.createFile(io, "foreign-owner", .{ .exclusive = true }) catch return error.Unexpected;
    defer sentinel.close(io);
    sentinel.writeStreamingAll(io, "foreign preview sentinel") catch return error.Unexpected;
    if (fail_rename) return error.OperationUnsupported;
    return io.vtable.dirRenamePreserve(userdata, old_dir, old_path, new_dir, new_path);
}
fn replacement(fails: bool) !void {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var products = try Products.init();
    defer products.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    fail_rename = fails;
    reservation_calls = 0;
    rename_calls = 0;
    outer_len = 0;
    var vtable = io.vtable.*;
    vtable.dirCreateDir = recordContainer;
    vtable.dirRenamePreserve = replaceContainer;
    const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var status: bundle.publication.PublicationStatus = .{};
    if (fails) {
        try std.testing.expectError(error.OperationUnsupported, products.files.publish(wrapped, tmp.dir, "fresh", .none, &status));
        try absent(tmp.dir, "fresh");
        try std.testing.expectEqual(.removed, status.payload_cleanup);
    } else {
        try products.files.publish(wrapped, tmp.dir, "fresh", .none, &status);
        try verifyFiles(tmp.dir, &products);
        try absent(tmp.dir, "fresh/foreign-owner");
        try std.testing.expectEqual(.not_needed, status.payload_cleanup);
    }
    try std.testing.expectEqual(@as(usize, 1), reservation_calls);
    try std.testing.expectEqual(@as(usize, 1), rename_calls);
    try std.testing.expectEqual(!fails, status.payload_published);
    try std.testing.expect(status.container_retained);
    try std.testing.expectEqual(.unverified, status.container_location);
    try std.testing.expectEqual(@as(?u16, 0o700), status.container_mode_at_acquisition);
    const foreign = try tmp.dir.openDir(io, outer_name[0..outer_len], .{ .follow_symlinks = false });
    defer foreign.close(io);
    const bytes = try foreign.readFileAlloc(io, "foreign-owner", a, .limited(128));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("foreign preview sentinel", bytes);
    const retained = try tmp.dir.openDir(io, "moved-owned", .{ .follow_symlinks = false, .iterate = true });
    defer retained.close(io);
    var entries = retained.iterate();
    try std.testing.expect(try entries.next(io) == null);
}

test "extracted preview publisher survives actual outer replacement and publishes genuine five-file payload" {
    try replacement(false);
}
test "extracted preview cleanup preserves foreign outer replacement after unavailable no-replace rename" {
    try replacement(true);
}

var cleanup_calls: usize = 0;
fn rejectCleanup(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteDirError!void {
    if (std.mem.eql(u8, path, "payload")) {
        cleanup_calls += 1;
        return error.AccessDenied;
    }
    return io.vtable.dirDeleteDir(userdata, dir, path);
}
test "preview cleanup failure retains its first publication error and actual incomplete status" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var products = try Products.init();
    defer products.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    cleanup_calls = 0;
    var vtable = io.vtable.*;
    vtable.dirDeleteDir = rejectCleanup;
    const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var status: bundle.publication.PublicationStatus = .{};
    try std.testing.expectError(error.InjectedPublicationFailure, products.files.publish(wrapped, tmp.dir, "fresh", .publish, &status));
    try std.testing.expect(cleanup_calls != 0);
    try std.testing.expectEqual(.incomplete, status.payload_cleanup);
    try std.testing.expect(status.container_retained and !status.payload_published);
    try absent(tmp.dir, "fresh");
}

test "preview reserve write sync and final publication failures never publish a partial output group" {
    var products = try Products.init();
    defer products.deinit();
    for ([_]bundle.Fault{ .reserve, .file_write, .file_sync, .publish }) |fault| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var status: bundle.publication.PublicationStatus = .{};
        const expected = if (fault == .reserve or fault == .publish) error.InjectedPublicationFailure else error.InjectedPreviewOutputFailure;
        try std.testing.expectError(expected, products.files.publish(io, tmp.dir, "fresh", fault, &status));
        try absent(tmp.dir, "fresh");
        try std.testing.expect(!status.payload_published);
        try std.testing.expectEqual(fault != .reserve, status.container_retained);
        if (fault != .reserve) try std.testing.expectEqual(.removed, status.payload_cleanup);
    }
}
