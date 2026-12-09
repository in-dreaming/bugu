//! TASK018 headless document command tests, not GUI or dependency qualification.
//! No injected success result: save/validation tests use the real shared build.
const std = @import("std");
const builtin = @import("builtin");
const model = @import("sme-author-workspace");
const project = @import("sme-author-project");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;

fn setup(root: std.Io.Dir) !void {
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    const text = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(text);
    try root.writeFile(io, .{ .sub_path = project.manifest_name, .data = text });
    try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.src44100 });
}
fn bytes(root: std.Io.Dir) ![]u8 {
    return root.readFileAlloc(io, project.manifest_name, a, .limited(project.source_byte_limit));
}
fn editGeneration(workspace: *model.Workspace, id: u64, generation: []const u8) !void {
    const document = try workspace.get(id);
    const text = try std.mem.replaceOwned(u8, a, document.source(), if (std.mem.indexOf(u8, document.source(), "generation = 17") != null) "generation = 17" else "generation=17", generation);
    defer a.free(text);
    try std.testing.expect(try workspace.apply(.{ .replace = .{ .document_id = id, .revision = document.revision, .source = text } }));
}
fn release(workspace: *model.Workspace, request: *model.Request) void {
    // Preserve leak diagnostics even when an earlier assertion fails.
    if (!request.finished) {
        if (request.result == .pending) request.cancel() catch unreachable;
        _ = workspace.finish(request) catch unreachable;
    }
    request.deinit();
}
fn expectCause(expected: anyerror, state: model.document.Validation) !void {
    try std.testing.expect(state == .failed);
    try std.testing.expectEqual(expected, state.failed.cause);
}

test "workspace open owns exact source and shared typed views while dirty follows undo redo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const document = try workspace.get(id);
    const original = try a.dupe(u8, document.source());
    defer a.free(original);
    try std.testing.expect(!document.dirty());
    try std.testing.expect(document.validation == .unchecked);
    var location: project.ProjectDiagnostic = .{};
    var view = try document.snapshot(a, &location);
    defer view.deinit();
    try std.testing.expectEqual(@as(u64, 17), view.sourceAST().metadata.generation);
    try editGeneration(&workspace, id, "generation = 18");
    try std.testing.expect(document.dirty());
    try std.testing.expect(try workspace.apply(.{ .undo = .{ .document_id = id, .revision = document.revision } }));
    try std.testing.expectEqualStrings(original, document.source());
    try std.testing.expect(!document.dirty());
    try std.testing.expect(try workspace.apply(.{ .redo = .{ .document_id = id, .revision = document.revision } }));
    try std.testing.expect(document.dirty());
    // An older owned view remains immutable after later source transactions.
    try std.testing.expectEqual(@as(u64, 17), view.sourceAST().metadata.generation);
}

test "invalid draft remains editable and parse failure preserves source history and old disk" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const before = try bytes(tmp.dir);
    defer a.free(before);
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const document = try workspace.get(id);
    const invalid = "schema=\"bugu.music.source/v1\"\n";
    _ = try document.replace(document.revision, invalid);
    const revision = document.revision;
    try std.testing.expectError(error.MissingField, document.begin(.save, revision));
    try expectCause(error.MissingField, document.validation);
    try std.testing.expectEqual(revision, document.validation.failed.revision);
    try std.testing.expect(document.validation.failed.source != null);
    try std.testing.expect(document.pending == null);
    try std.testing.expectEqualStrings(invalid, document.source());
    const after = try bytes(tmp.dir);
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    _ = try document.undo(document.revision);
    try std.testing.expect(!document.dirty());
    try std.testing.expect(document.validation == .unchecked);
    _ = try document.redo(document.revision);
    try std.testing.expectEqualStrings(invalid, document.source());
}

test "real validation produces hash and generation receipt without publishing a source or bank" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const before = try bytes(tmp.dir);
    defer a.free(before);
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const document = try workspace.get(id);
    var request = try workspace.begin(id, document.revision, .validate);
    defer release(&workspace, &request);
    try request.run(io, .{});
    try std.testing.expect(request.result == .validated);
    try std.testing.expectEqual(model.document.Completion.current, try workspace.finish(&request));
    try std.testing.expect(document.validation == .valid);
    try std.testing.expectEqual(@as(u64, 17), document.validation.valid.generation);
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(document.source(), &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, &document.validation.valid.draft_hash);
    var parsed = try project.parse(a, document.source());
    defer parsed.deinit();
    std.crypto.hash.sha2.Sha256.hash(parsed.canonicalSource(), &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, &document.validation.valid.source_hash);
    try std.testing.expect(!document.dirty());
    const after = try bytes(tmp.dir);
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "project.smebank", .{}));
    try std.testing.expect(!model.capabilities.runtime_preview and !model.capabilities.hot_reload and !model.capabilities.rollback);
}

test "save request writes its immutable revision and later edits remain dirty through completion" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const document = try workspace.get(id);
    try editGeneration(&workspace, id, "generation = 18");
    const saved_source = try a.dupe(u8, document.source());
    defer a.free(saved_source);
    const written_revision = document.revision;
    var request = try workspace.begin(id, written_revision, .save);
    defer release(&workspace, &request);
    const newer = try std.mem.concat(a, u8, &.{ document.source(), "\n# committed after save request\n" });
    defer a.free(newer);
    _ = try document.replace(document.revision, newer);
    try request.run(io, .{});
    try std.testing.expect(request.result == .saved);
    // Also edit after I/O succeeds but before the result reaches this tab.
    const newest = try std.mem.concat(a, u8, &.{ newer, "# committed before completion\n" });
    defer a.free(newest);
    _ = try document.replace(document.revision, newest);
    try std.testing.expectEqual(model.document.Completion.saved_older_revision, try workspace.finish(&request));
    try std.testing.expectEqual(written_revision, request.result.saved.revision);
    try std.testing.expect(document.dirty());
    try std.testing.expect(document.validation == .unchecked);
    var reloaded = try project.read(a, io, tmp.dir);
    defer reloaded.deinit();
    try std.testing.expectEqual(@as(u64, 18), reloaded.sourceAST().metadata.generation);
    try std.testing.expectEqualStrings(saved_source, reloaded.originalSource());
    _ = try document.undo(document.revision);
    _ = try document.undo(document.revision);
    try std.testing.expect(!document.dirty());
    _ = try document.undo(document.revision);
    try std.testing.expect(document.dirty());
    try std.testing.expectError(error.OperationAlreadyRun, request.run(io, .{}));
    try std.testing.expectEqual(model.document.Completion.ignored, try workspace.finish(&request));
}

test "a current save marks clean and preserves comments and exact formatting through reopen" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const document = try workspace.get(id);
    const edited = try std.mem.concat(a, u8, &.{ document.source(), "\n# local author comment\n" });
    defer a.free(edited);
    _ = try document.replace(document.revision, edited);
    var request = try document.begin(.save, document.revision);
    defer release(&workspace, &request);
    try request.run(io, .{});
    try std.testing.expect(request.result == .saved);
    _ = try workspace.finish(&request);
    try std.testing.expect(!document.dirty());
    try std.testing.expectEqualStrings(edited, document.source());
    const disk = try bytes(tmp.dir);
    defer a.free(disk);
    try std.testing.expectEqualStrings(edited, disk);
    var reopened = try project.read(a, io, tmp.dir);
    defer reopened.deinit();
    try std.testing.expectEqualStrings(edited, reopened.originalSource());
    _ = try document.undo(document.revision);
    try std.testing.expect(document.dirty());
    _ = try document.redo(document.revision);
    try std.testing.expect(!document.dirty());
}

test "stale validation failures stay on their request and never mark a newer revision invalid" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const document = try workspace.get(id);
    var request = try document.begin(.validate, document.revision);
    defer release(&workspace, &request);
    try tmp.dir.deleteFile(io, "audio/private-recording.wav");
    try editGeneration(&workspace, id, "generation = 18");
    try request.run(io, .{});
    try std.testing.expect(request.result == .failed);
    try std.testing.expect(request.result.failed.pipeline_failure != null);
    try std.testing.expectEqual(model.document.Completion.stale, try workspace.finish(&request));
    try std.testing.expectEqual(@as(u64, 1), request.result.failed.revision);
    try std.testing.expect(document.validation == .unchecked);
    try std.testing.expect(document.dirty());
}

test "failed media validation blocks save without losing dirty source or undo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const before = try bytes(tmp.dir);
    defer a.free(before);
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const document = try workspace.get(id);
    try editGeneration(&workspace, id, "generation = 18");
    try tmp.dir.deleteFile(io, "audio/private-recording.wav");
    var request = try document.begin(.save, document.revision);
    defer release(&workspace, &request);
    try request.run(io, .{});
    try std.testing.expect(request.result == .failed);
    _ = try workspace.finish(&request);
    try std.testing.expect(document.validation == .failed);
    try std.testing.expect(document.validation.failed.pipeline_failure.?.sound_id != null);
    try std.testing.expect(document.canUndo() and document.dirty());
    const after = try bytes(tmp.dir);
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    _ = try document.undo(document.revision);
    try std.testing.expect(!document.dirty());
}

test "external semantic change rejects save and keeps external manifest unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const document = try workspace.get(id);
    const external = try std.mem.replaceOwned(u8, a, document.source(), "generation=17", "generation=19");
    defer a.free(external);
    try editGeneration(&workspace, id, "generation = 18");
    var request = try document.begin(.save, document.revision);
    defer release(&workspace, &request);
    try tmp.dir.writeFile(io, .{ .sub_path = project.manifest_name, .data = external });
    try request.run(io, .{});
    _ = try workspace.finish(&request);
    try expectCause(error.SaveConflict, document.validation);
    try std.testing.expect(document.dirty());
    const after = try bytes(tmp.dir);
    defer a.free(after);
    try std.testing.expectEqualStrings(external, after);
}

test "comment-only external change is an exact-byte save conflict" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const document = try workspace.get(id);
    const external = try std.mem.concat(a, u8, &.{ document.source(), "\n# another editor's note\n" });
    defer a.free(external);
    try editGeneration(&workspace, id, "generation = 18");
    var request = try document.begin(.save, document.revision);
    defer release(&workspace, &request);
    try tmp.dir.writeFile(io, .{ .sub_path = project.manifest_name, .data = external });
    try request.run(io, .{});
    _ = try workspace.finish(&request);
    try expectCause(error.SaveConflict, document.validation);
    try std.testing.expect(document.validation.failed.source == null);
    const after = try bytes(tmp.dir);
    defer a.free(after);
    try std.testing.expectEqualStrings(external, after);
    try std.testing.expect(document.dirty());
}

test "malformed external manifest diagnostics are disk-origin and never draft coordinates" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const document = try workspace.get(id);
    try editGeneration(&workspace, id, "generation = 18");
    var request = try document.begin(.save, document.revision);
    defer release(&workspace, &request);
    const external = "# changed by another writer\n\nschema=\"bugu.music.source/v1\"\n";
    try tmp.dir.writeFile(io, .{ .sub_path = project.manifest_name, .data = external });
    try request.run(io, .{});
    _ = try workspace.finish(&request);
    try expectCause(error.MissingField, document.validation);
    try std.testing.expect(document.validation.failed.source_origin.? == .project_disk);
    try std.testing.expect(document.validation.failed.source != null);
    const after = try bytes(tmp.dir);
    defer a.free(after);
    try std.testing.expectEqualStrings(external, after);
    var diagnostic: project.ProjectDiagnostic = .{};
    var still_valid = try document.snapshot(a, &diagnostic);
    defer still_valid.deinit();
    try std.testing.expectEqual(@as(u64, 18), still_valid.sourceAST().metadata.generation);
}

test "new document save uses shared writer create-new and never clobbers existing project" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const before = try bytes(tmp.dir);
    defer a.free(before);
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const document = try workspace.get(id);
    _ = try document.replace(document.revision, before);
    var collision = try document.begin(.save, document.revision);
    defer release(&workspace, &collision);
    try collision.run(io, .{});
    _ = try workspace.finish(&collision);
    try expectCause(error.PathAlreadyExists, document.validation);
    try std.testing.expect(document.dirty());
    const after = try bytes(tmp.dir);
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    try tmp.dir.deleteFile(io, project.manifest_name);
    var save = try document.begin(.save, document.revision);
    defer release(&workspace, &save);
    try save.run(io, .{});
    try std.testing.expect(save.result == .saved);
    _ = try workspace.finish(&save);
    try std.testing.expect(!document.dirty());
}

test "symlink manifest replacement fails closed through shared project reader" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const document = try workspace.get(id);
    try editGeneration(&workspace, id, "generation = 18");
    var request = try document.begin(.save, document.revision);
    defer release(&workspace, &request);
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.toml", .data = "untouched" });
    try tmp.dir.deleteFile(io, project.manifest_name);
    try tmp.dir.symLink(io, "outside.toml", project.manifest_name, .{});
    try request.run(io, .{});
    _ = try workspace.finish(&request);
    try expectCause(error.UnsafeProjectEntry, document.validation);
    const outside = try tmp.dir.readFileAlloc(io, "outside.toml", a, .limited(100));
    defer a.free(outside);
    try std.testing.expectEqualStrings("untouched", outside);
    try std.testing.expect(document.dirty());
}

test "document identities route results independently of active tab and cancelled I O is disarmed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const first = try workspace.open(io, tmp.dir, .{});
    const second = try workspace.open(io, tmp.dir, .{});
    const d1 = try workspace.get(first);
    const d2 = try workspace.get(second);
    var request = try workspace.begin(first, d1.revision, .save);
    defer release(&workspace, &request);
    try std.testing.expectEqual(model.document.Completion.ignored, try d2.finish(&request));
    try std.testing.expectError(error.OperationPending, workspace.close(first, true));
    try std.testing.expectError(error.OperationPending, d1.begin(.validate, d1.revision));
    try std.testing.expectError(error.OperationNotRun, workspace.finish(&request));
    try request.cancel();
    try std.testing.expectError(error.OperationAlreadyRun, request.run(io, .{}));
    try std.testing.expectEqual(model.document.Completion.current, try workspace.finish(&request));
    try std.testing.expectEqual(second, workspace.active.?);
    try std.testing.expect(d2.validation == .unchecked);
    try workspace.close(first, false);
    try std.testing.expectError(error.UnknownDocument, workspace.get(first));
    const third = try workspace.open(io, tmp.dir, .{});
    try std.testing.expect(third != first and third != second);
    try std.testing.expectEqual(model.document.Completion.ignored, try workspace.finish(&request));
    _ = try d2.replace(d2.revision, "invalid but editable");
    try std.testing.expectError(error.DirtyDocument, workspace.close(second, false));
    try workspace.close(second, true);
}

test "workspace source history and stale-command bounds are transactional" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{ .history_entries = 1 }, .{});
    const document = try workspace.get(id);
    const original = try a.dupe(u8, document.source());
    defer a.free(original);
    try std.testing.expectError(error.InvalidUtf8, document.replace(document.revision, "\xff"));
    try std.testing.expectError(error.InvalidUtf8, document.replace(document.revision, "nul\x00"));
    try std.testing.expectEqualStrings(original, document.source());
    _ = try document.replace(document.revision, "one edit");
    try std.testing.expectError(error.StaleRevision, document.replace(1, "stale"));
    try std.testing.expectError(error.StaleRevision, document.undo(1));
    try std.testing.expectError(error.HistoryFull, document.replace(document.revision, "too many"));
    try std.testing.expectEqualStrings("one edit", document.source());
    _ = try document.undo(document.revision);
    try std.testing.expect(document.canRedo());
    try std.testing.expect(!try document.replace(document.revision, document.source()));
    try std.testing.expect(document.canRedo());
    _ = try document.replace(document.revision, "branched edit");
    try std.testing.expect(!document.canRedo());
    document.clearHistory();
    try std.testing.expect(!document.canUndo() and !document.canRedo());
    try std.testing.expect(document.dirty());
    try std.testing.expectError(error.InvalidWorkspaceLimits, workspace.create(tmp.dir, .{ .history_entries = 65 }, .{}));
    try std.testing.expectError(error.DocumentTooLarge, workspace.create(tmp.dir, .{ .source_bytes = 1 }, .{}));
}

test "history byte admission reserves redo storage so every accepted edit can be undone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var initial = try project.new(a, .{});
    defer initial.deinit();
    const initial_len = initial.canonicalSource().len;
    var workspace = model.Workspace.init(a);
    defer workspace.deinit();
    const limited = try workspace.create(tmp.dir, .{ .history_bytes = initial_len }, .{});
    const document = try workspace.get(limited);
    try std.testing.expectError(error.HistoryFull, document.replace(document.revision, "longer"));
    try std.testing.expect(!document.canUndo());
    const roomy = try workspace.create(tmp.dir, .{ .history_bytes = initial_len + 6 }, .{});
    const editable = try workspace.get(roomy);
    _ = try editable.replace(editable.revision, "longer");
    _ = try editable.undo(editable.revision);
    try std.testing.expectEqualStrings(initial.canonicalSource(), editable.source());
    _ = try editable.redo(editable.revision);
    try std.testing.expectEqualStrings("longer", editable.source());
}

fn allocationExercise(allocator: std.mem.Allocator) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace = model.Workspace.init(allocator);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const document = try workspace.get(id);
    const original_revision = document.revision;
    _ = document.replace(document.revision, "editable") catch |err| {
        try std.testing.expectEqual(original_revision, document.revision);
        try std.testing.expect(!document.canUndo());
        return err;
    };
    _ = try document.undo(document.revision);
    var request = document.begin(.validate, document.revision) catch |err| {
        try std.testing.expect(document.pending == null);
        try std.testing.expect(document.validation == .unchecked);
        return err;
    };
    defer release(&workspace, &request);
    try request.cancel();
    _ = try workspace.finish(&request);
}
test "allocation failure before command or request commit leaves ownership and state intact" {
    try std.testing.checkAllAllocationFailures(a, allocationExercise, .{});
}

const original_fixture = "# exact source bytes retained\r\n" ++
    "schema='bugu.music.source/v1'\r\ngeneration=1\r\ninitial_state='initial'\r\nprofile='base'\r\n" ++
    "[[states]]\r\nid='initial'\r\n[[platforms]]\r\nid='base'\r\n";

fn originalSourceAllocationExercise(allocator: std.mem.Allocator) !void {
    const input = try allocator.dupe(u8, original_fixture);
    defer allocator.free(input);
    var parsed = try project.parse(allocator, input);
    defer parsed.deinit();
    @memset(input, 'x');
    try std.testing.expectEqualStrings(original_fixture, parsed.originalSource());
    try std.testing.expect(!std.mem.eql(u8, parsed.originalSource(), parsed.canonicalSource()));
    var copy = try project.parse(allocator, parsed.originalSource());
    defer copy.deinit();
    try std.testing.expectEqualStrings(original_fixture, copy.originalSource());
    try std.testing.expectEqualStrings(parsed.canonicalSource(), copy.canonicalSource());
}

test "shared Project original bytes are independently owned and allocator rollback frees them" {
    try std.testing.checkAllAllocationFailures(a, originalSourceAllocationExercise, .{});
}

test "shared original writer preserves comments CRLF and reparses exact written bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "audio", .default_dir);
    try tmp.dir.createDir(io, "markers", .default_dir);
    var parsed = try project.parse(a, original_fixture);
    defer parsed.deinit();
    try parsed.writeOriginal(io, tmp.dir, .create_new);
    const original = try bytes(tmp.dir);
    defer a.free(original);
    try std.testing.expectEqualStrings(original_fixture, original);
    var read = try project.read(a, io, tmp.dir);
    defer read.deinit();
    try std.testing.expectEqualStrings(original_fixture, read.originalSource());
    // Existing canonical writer semantics remain unchanged.
    try parsed.write(io, tmp.dir, .replace_existing);
    const canonical = try bytes(tmp.dir);
    defer a.free(canonical);
    try std.testing.expectEqualStrings(parsed.canonicalSource(), canonical);
    // Deliberately corrupt exposed implementation storage: writeOriginal must
    // validate raw bytes rather than trust the still-valid old parsed AST.
    const owned_input = parsed.original_source;
    parsed.original_source = "schema=\"bugu.music.source/v1\"\n";
    defer parsed.original_source = owned_input;
    try std.testing.expectError(error.MissingField, parsed.writeOriginal(io, tmp.dir, .replace_existing));
    const unchanged = try bytes(tmp.dir);
    defer a.free(unchanged);
    try std.testing.expectEqualStrings(canonical, unchanged);
}
