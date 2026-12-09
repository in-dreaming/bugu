//! Dedicated source-extension and fresh-project consumers, not bank robustness.
const std = @import("std");
const builtin = @import("builtin");
const project = @import("sme-author-project");
const pipeline = @import("sme-author-pipeline");
const ingestion = @import("sme-author-import");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
const Memory = struct {
    bytes: []const u8 = media.src44100,
    reads: usize = 0,
    fn resolver(self: *Memory) pipeline.media.SourceResolver {
        return .{ .context = self, .read = read };
    }
    fn read(context: *anyopaque, allocator: std.mem.Allocator, _: pipeline.compiler.SoundSource, limit: usize) pipeline.media.Error![]u8 {
        const self: *Memory = @ptrCast(@alignCast(context));
        self.reads += 1;
        if (self.bytes.len > limit) return error.ResourceLimitExceeded;
        return allocator.dupe(u8, self.bytes);
    }
};
fn source() !project.Project {
    const text = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(text);
    return project.parse(a, text);
}
const selection: ingestion.AssetInput = .{ .id = "stem", .source = "incoming.wav", .destination = "audio/captured.wav" };
fn prepare(input: *const project.Project, memory: *Memory) !ingestion.Prepared {
    var failure: pipeline.Failure = .{};
    return ingestion.prepare(a, input, memory.resolver(), memory.resolver(), &.{selection}, .{}, &failure);
}
fn absent(dir: std.Io.Dir, name: []const u8) !void {
    try std.testing.expectError(error.FileNotFound, dir.statFile(io, name, .{ .follow_symlinks = false }));
}

test "source import extension leaves old v1 unchanged and rejects unknown extension versions" {
    var input = try source();
    defer input.deinit();
    try std.testing.expect(input.sourceAST().sound_sources[0].import == null);
    var memory: Memory = .{};
    var prepared = try prepare(&input, &memory);
    defer prepared.deinit();
    const text = prepared.document.canonicalSource();
    const changed = try std.mem.replaceOwned(u8, a, text, "version = 1", "version = 2");
    defer a.free(changed);
    var diagnostic: project.ProjectDiagnostic = .{};
    try std.testing.expectError(error.UnsupportedSourceImportVersion, project.parseDiagnosed(a, changed, &diagnostic));
    try std.testing.expectEqualStrings("source_import.version", diagnostic.context.field().?);
    try std.testing.expect(diagnostic.context.offset != null);
    const offset = diagnostic.context.offset.?;
    try std.testing.expect(std.mem.startsWith(u8, changed[offset..], "version"));
    const extra = try std.mem.replaceOwned(u8, a, text, "version = 1", "version = 1, private_unknown = 4");
    defer a.free(extra);
    try std.testing.expectError(error.UnknownField, project.parse(a, extra));
    var roundtrip = try project.parse(a, text);
    defer roundtrip.deinit();
    try std.testing.expectEqualStrings(text, roundtrip.canonicalSource());
}

test "fresh import publishes owned original bytes and edited metadata then rebuilds deterministically" {
    var input = try source();
    defer input.deinit();
    var memory: Memory = .{};
    var prepared = try prepare(&input, &memory);
    defer prepared.deinit();
    try std.testing.expectEqual(@as(usize, 1), memory.reads);
    memory.bytes = "changed after capture";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var publication: ingestion.PublicationStatus = .{};
    try prepared.publish(io, tmp.dir, "imported", .none, &publication);
    try std.testing.expect(publication.container_retained and publication.payload_published);
    const root = try tmp.dir.openDir(io, "imported", .{ .follow_symlinks = false });
    defer root.close(io);
    const bytes = try root.readFileAlloc(io, "audio/captured.wav", a, .limited(64 * 1024));
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, media.src44100, bytes);
    var read = try project.read(a, io, root);
    defer read.deinit();
    try std.testing.expectEqualStrings(prepared.document.canonicalSource(), read.canonicalSource());
    try std.testing.expectEqualStrings("private production note", read.metadata()[0].value);
    var resolver: pipeline.media.DirectoryResolver = .{ .dir = root, .io = io };
    var failure: pipeline.Failure = .{};
    var first = try pipeline.build(a, &read, resolver.resolver(), .{}, &failure);
    defer first.deinit();
    var second = try pipeline.build(a, &read, resolver.resolver(), .{}, &failure);
    defer second.deinit();
    try std.testing.expectEqualSlices(u8, first.bytes.?, second.bytes.?);
    try std.testing.expectEqualDeep(prepared.analysis.source_hash, first.source_hash);
    try std.testing.expectError(error.PathAlreadyExists, prepared.publish(io, tmp.dir, "imported", .none, &publication));
}

test "persisted marker units are source frames and shared media checks original byte identity" {
    var input = try source();
    defer input.deinit();
    var memory: Memory = .{};
    var selected = selection;
    selected.import.markers = &.{.{ .id = 123, .kind = .cue, .frame = 2205 }};
    selected.marker_targets = &.{.{ .id = 123, .target = .{ .cue = 1 } }};
    var failure: pipeline.Failure = .{};
    var prepared = try ingestion.prepare(a, &input, memory.resolver(), memory.resolver(), &.{selected}, .{}, &failure);
    defer prepared.deinit();
    const declared = prepared.document.sourceAST().sound_sources[0].import.?;
    try std.testing.expectEqual(@as(u64, 2205), declared.markers[0].source_frame);
    try std.testing.expectEqual(@as(u32, 1), declared.markers[0].target);
    try std.testing.expectEqual(@as(u64, 2400), prepared.analysis.owned.ir.tables.cues[1].frame);
    try std.testing.expectEqual(@as(u32, 44100), declared.source_rate_hz);
    const changed = try std.mem.replaceOwned(u8, a, prepared.document.canonicalSource(), &std.fmt.bytesToHex(declared.source_hash, .lower), "0000000000000000000000000000000000000000000000000000000000000000");
    defer a.free(changed);
    var mismatched = try project.parse(a, changed);
    defer mismatched.deinit();
    try std.testing.expectError(error.SourceExpectationMismatch, pipeline.importMedia(a, &mismatched, memory.resolver(), .{}, &failure));
    try std.testing.expectEqual(pipeline.media.SourceExpectationField.source_hash, failure.source_expectation.?.field);
    try std.testing.expectEqual(input.sourceAST().tables.sounds[0].key.id, failure.sound_id.?);
    try std.testing.expectError(error.ConflictingMetadata, pipeline.importMedia(a, &prepared.document, memory.resolver(), .{ .sound_options = &.{.{ .sound = 0, .import = .{ .markers = selected.import.markers } }} }, &failure));
}

test "source editor can append sound while unarranged import retains real storage gate" {
    var input = try project.new(a, .{});
    defer input.deinit();
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(media.src44100, &hash, .{});
    var edited = try project.editSoundImports(a, &input, &.{.{
        .id = "stem",
        .source = "audio/captured.wav",
        .import = .{ .source_hash = hash, .source_rate_hz = 44100, .source_layout = .mono, .source_channel_mask = 4 },
        .new_format = .{ .layout = .mono, .channels = 1, .channel_mask = 4 },
    }});
    defer edited.deinit();
    try std.testing.expectEqual(@as(usize, 1), edited.sourceAST().tables.sounds.len);
    try std.testing.expectEqual(@as(usize, 0), edited.sourceAST().tables.segments.len);
    try std.testing.expectEqualStrings("audio/captured.wav", edited.sourceAST().sound_sources[0].path);
    try std.testing.expect(input.sourceAST().tables.sounds.len == 0);
    var memory: Memory = .{};
    try std.testing.expectError(error.InvalidStorageDecision, prepare(&input, &memory));
}

test "fresh import failure stages clean owned payload and report retained private containers" {
    var input = try source();
    defer input.deinit();
    var memory: Memory = .{};
    var prepared = try prepare(&input, &memory);
    defer prepared.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var publication: ingestion.PublicationStatus = .{};
    for ([_]ingestion.Fault{ .reserve, .asset_write, .asset_sync, .manifest, .publish }) |fault| {
        try std.testing.expectError(error.InjectedImportOutputFailure, prepared.publish(io, tmp.dir, "absent", fault, &publication));
        try absent(tmp.dir, "absent");
        try std.testing.expectEqual(fault != .reserve, publication.container_retained);
        try std.testing.expect(!publication.payload_published);
        if (fault != .reserve) try std.testing.expectEqual(.removed, publication.payload_cleanup);
        var iterator = tmp.dir.iterate();
        while (try iterator.next(io)) |entry| {
            try std.testing.expect(std.mem.startsWith(u8, entry.name, ".sme-import-"));
            const retained = try tmp.dir.openDir(io, entry.name, .{ .follow_symlinks = false, .iterate = true });
            defer retained.close(io);
            var children = retained.iterate();
            try std.testing.expect(try children.next(io) == null);
        }
    }
    const file = try tmp.dir.createFile(io, "occupied", .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, "preserved");
    try std.testing.expectError(error.PathAlreadyExists, prepared.publish(io, tmp.dir, "occupied", .none, &publication));
    const bytes = try tmp.dir.readFileAlloc(io, "occupied", a, .limited(64));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("preserved", bytes);
}

test "multiple arranged captures retain independent per-file limits and aggregate bounds" {
    const first_text = try fixture.source(a, 19200, 1, "mono", 4);
    defer a.free(first_text);
    const expanded = try std.mem.replaceOwned(u8, a, first_text, "layers={first=0,count=1}", "layers={first=0,count=2}");
    defer a.free(expanded);
    const text = try std.mem.concat(a, u8, &.{
        expanded,
        "\n[[sounds]]\nid=\"other\"\nsource=\"audio/placeholder.wav\"\n[[layers]]\nid=\"other-layer\"\nsegment=\"loop\"\nsound=\"other\"\nbus=\"master\"\n",
    });
    defer a.free(text);
    var input = try project.parse(a, text);
    defer input.deinit();
    var memory: Memory = .{};
    var first = selection;
    first.import.limits.encoded_bytes = media.src44100.len;
    var second = first;
    second.id = "other";
    second.destination = "audio/other.wav";
    var failure: pipeline.Failure = .{};
    var prepared = try ingestion.prepare(a, &input, memory.resolver(), memory.resolver(), &.{ first, second }, .{}, &failure);
    defer prepared.deinit();
    try std.testing.expectEqual(@as(usize, 2), prepared.assets.len);
    try std.testing.expectError(error.ResourceLimitExceeded, ingestion.prepare(a, &input, memory.resolver(), memory.resolver(), &.{ first, second }, .{ .limits = .{ .source_bytes = media.src44100.len } }, &failure));
}

test "source ingestion rejects traversal and actual symlink readers without publication" {
    var input = try source();
    defer input.deinit();
    var memory: Memory = .{};
    var selected = selection;
    selected.destination = "audio/../escape.wav";
    var failure: pipeline.Failure = .{};
    try std.testing.expectError(error.InvalidProjectPath, ingestion.prepare(a, &input, memory.resolver(), memory.resolver(), &.{selected}, .{}, &failure));
    if (builtin.os.tag != .windows) {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const file = try tmp.dir.createFile(io, "actual.wav", .{ .exclusive = true });
        try file.writeStreamingAll(io, media.src44100);
        file.close(io);
        try tmp.dir.symLink(io, "actual.wav", "incoming.wav", .{});
        var resolver: pipeline.media.DirectoryResolver = .{ .io = io, .dir = tmp.dir };
        try std.testing.expectError(error.SourceReadFailed, ingestion.prepare(a, &input, memory.resolver(), resolver.resolver(), &.{selection}, .{}, &failure));
        try absent(tmp.dir, "imported");
    }
}

test "source rate layout and mask declarations are checked by the same media consumer" {
    var input = try source();
    defer input.deinit();
    var memory: Memory = .{};
    var prepared = try prepare(&input, &memory);
    defer prepared.deinit();
    for ([_]pipeline.media.SourceExpectationField{ .source_rate_hz, .source_layout, .source_channel_mask }) |field| {
        var declaration = prepared.document.sourceAST().sound_sources[0].import.?;
        switch (field) {
            .source_rate_hz => declaration.source_rate_hz = 48000,
            .source_layout => declaration.source_layout = .stereo,
            .source_channel_mask => declaration.source_channel_mask = 3,
            .source_hash => unreachable,
        }
        var edited = try project.editSoundImports(a, &input, &.{.{ .id = "stem", .source = "audio/captured.wav", .import = declaration }});
        defer edited.deinit();
        var failure: pipeline.Failure = .{};
        try std.testing.expectError(error.SourceExpectationMismatch, pipeline.importMedia(a, &edited, memory.resolver(), .{}, &failure));
        try std.testing.expectEqual(field, failure.source_expectation.?.field);
        try std.testing.expectEqual(pipeline.Stage.media, failure.stage);
    }
}

test "selected replacement preserves persisted source-frame marker loop and author bindings" {
    var input = try source();
    defer input.deinit();
    var memory: Memory = .{};
    var selected = selection;
    selected.import.markers = &.{.{ .id = 123, .kind = .cue, .frame = 2205 }};
    selected.import.loop = .{ .start = 0, .end = 2205, .play_count = 2 };
    selected.marker_targets = &.{.{ .id = 123, .target = .{ .cue = 1 } }};
    var failure: pipeline.Failure = .{};
    var first = try ingestion.prepare(a, &input, memory.resolver(), memory.resolver(), &.{selected}, .{}, &failure);
    defer first.deinit();
    var second = try prepare(&first.document, &memory);
    defer second.deinit();
    const before = first.document.sourceAST().sound_sources[0].import.?;
    const after = second.document.sourceAST().sound_sources[0].import.?;
    try std.testing.expectEqualDeep(before, after);
    try std.testing.expectEqualStrings(first.document.canonicalSource(), second.document.canonicalSource());
    try std.testing.expectEqual(@as(u64, 2400), second.analysis.owned.ir.tables.cues[1].frame);
    try std.testing.expectEqual(@as(u64, 2205), after.loop.?.end);
    try std.testing.expectError(error.ConflictingMetadata, ingestion.prepare(a, &first.document, memory.resolver(), memory.resolver(), &.{selected}, .{}, &failure));
}

// New consumer regression for the independently reproduced top-entry swap.
// The hook deliberately finds/replaces the OUTER container in the destination
// parent even though the production rename source is now the inner payload.
var replacement_parent: std.Io.Dir = undefined;
var replacement_fails: bool = false;
var replacement_calls: usize = 0;
var replacement_name: [64]u8 = undefined;
var replacement_length: usize = 0;
fn replaceOuterContainer(userdata: ?*anyopaque, old_dir: std.Io.Dir, old_path: []const u8, new_dir: std.Io.Dir, new_path: []const u8) std.Io.Dir.RenamePreserveError!void {
    if (!std.mem.eql(u8, old_path, "payload")) return io.vtable.dirRenamePreserve(userdata, old_dir, old_path, new_dir, new_path);
    replacement_calls += 1;
    var entries = replacement_parent.iterate();
    var found = false;
    while (entries.next(io) catch return error.Unexpected) |entry| {
        if (!std.mem.startsWith(u8, entry.name, ".sme-import-")) continue;
        if (found or entry.name.len > replacement_name.len) return error.Unexpected;
        found = true;
        @memcpy(replacement_name[0..entry.name.len], entry.name);
        replacement_length = entry.name.len;
    }
    if (!found) return error.Unexpected;
    const outer_name = replacement_name[0..replacement_length];
    replacement_parent.renamePreserve(outer_name, replacement_parent, "moved-owned", io) catch return error.Unexpected;
    replacement_parent.createDir(io, outer_name, .default_dir) catch return error.Unexpected;
    const foreign = replacement_parent.openDir(io, outer_name, .{ .follow_symlinks = false }) catch return error.Unexpected;
    defer foreign.close(io);
    const file = foreign.createFile(io, "foreign-owner", .{ .exclusive = true }) catch return error.Unexpected;
    defer file.close(io);
    file.writeStreamingAll(io, "other actor's unrelated data") catch return error.Unexpected;
    if (replacement_fails) return error.OperationUnsupported;
    return io.vtable.dirRenamePreserve(userdata, old_dir, old_path, new_dir, new_path);
}
fn checkContainerReplacement(fail_rename: bool) !void {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var input = try source();
    defer input.deinit();
    var memory: Memory = .{};
    var prepared = try prepare(&input, &memory);
    defer prepared.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    replacement_parent = tmp.dir;
    replacement_fails = fail_rename;
    replacement_calls = 0;
    replacement_length = 0;
    var vtable = io.vtable.*;
    vtable.dirRenamePreserve = replaceOuterContainer;
    const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var publication: ingestion.PublicationStatus = .{};
    if (fail_rename) {
        try std.testing.expectError(error.OperationUnsupported, prepared.publish(wrapped, tmp.dir, "fresh", .none, &publication));
        try absent(tmp.dir, "fresh");
        try std.testing.expectEqual(.removed, publication.payload_cleanup);
    } else {
        try prepared.publish(wrapped, tmp.dir, "fresh", .none, &publication);
        const actual = try tmp.dir.readFileAlloc(io, "fresh/audio/captured.wav", a, .limited(64 * 1024));
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, media.src44100, actual);
        const text = try tmp.dir.readFileAlloc(io, "fresh/project.toml", a, .limited(64 * 1024));
        defer a.free(text);
        try std.testing.expectEqualStrings(prepared.document.canonicalSource(), text);
        try absent(tmp.dir, "fresh/foreign-owner");
        try std.testing.expectEqual(.not_needed, publication.payload_cleanup);
    }
    try std.testing.expectEqual(@as(usize, 1), replacement_calls);
    try std.testing.expectEqual(!fail_rename, publication.payload_published);
    try std.testing.expect(publication.container_retained);
    try std.testing.expectEqual(.unverified, publication.container_location);
    const foreign = try tmp.dir.openDir(io, replacement_name[0..replacement_length], .{ .follow_symlinks = false });
    defer foreign.close(io);
    const sentinel = try foreign.readFileAlloc(io, "foreign-owner", a, .limited(128));
    defer a.free(sentinel);
    try std.testing.expectEqualStrings("other actor's unrelated data", sentinel);
    const retained = try tmp.dir.openDir(io, "moved-owned", .{ .follow_symlinks = false, .iterate = true });
    defer retained.close(io);
    var entries = retained.iterate();
    try std.testing.expect(try entries.next(io) == null);
}

test "top-container replacement publishes only the actual validated payload through pinned handle" {
    try checkContainerReplacement(false);
}

test "rename failure after top-container replacement never cleans the foreign replacement tree" {
    try checkContainerReplacement(true);
}

var cleanup_failures: usize = 0;
fn rejectPayloadRemoval(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteDirError!void {
    if (std.mem.eql(u8, path, "payload")) {
        cleanup_failures += 1;
        return error.AccessDenied;
    }
    return io.vtable.dirDeleteDir(userdata, dir, path);
}

test "owned payload cleanup IO failure preserves first error and reports incomplete cleanup" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var input = try source();
    defer input.deinit();
    var memory: Memory = .{};
    var prepared = try prepare(&input, &memory);
    defer prepared.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var vtable = io.vtable.*;
    vtable.dirDeleteDir = rejectPayloadRemoval;
    const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    cleanup_failures = 0;
    var publication: ingestion.PublicationStatus = .{};
    try std.testing.expectError(error.InjectedImportOutputFailure, prepared.publish(wrapped, tmp.dir, "fresh", .publish, &publication));
    try std.testing.expect(cleanup_failures != 0);
    try std.testing.expect(publication.container_retained and !publication.payload_published);
    try std.testing.expectEqual(.incomplete, publication.payload_cleanup);
    try absent(tmp.dir, "fresh");
    var containers = tmp.dir.iterate();
    const entry = (try containers.next(io)).?;
    try std.testing.expect(std.mem.startsWith(u8, entry.name, ".sme-import-"));
    const container = try tmp.dir.openDir(io, entry.name, .{ .follow_symlinks = false });
    defer container.close(io);
    _ = try container.statFile(io, "payload", .{ .follow_symlinks = false });
}
