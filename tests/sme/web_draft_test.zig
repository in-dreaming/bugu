//! Read-only adapter tests. Tiny deliberately non-audio media prove that preview
//! does not run validate/save. Synthetic histories test readable-input admission,
//! not actual past compilation, publication, or runtime qualification.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("sme-author-edit-scene");
const web = @import("sme-author-web-draft");
const create = @import("sme-author-create-scene");
const project = @import("sme-author-project");
const reader = @import("sme-author-scene-bundle");
const a = std.testing.allocator;
const io = std.testing.io;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    root: std.Io.Dir,
    source: []const u8,
    provenance: []const u8,
    spec: []const u8,
    script: []const u8,
    history: std.ArrayList(core.File) = .empty,

    fn init(root: std.Io.Dir) !Fixture {
        return initProfile(root, false);
    }
    fn initProfile(root: std.Io.Dir, variable: bool) !Fixture {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const own = arena.allocator();
        const scenes = [_][]const u8{ "dawn", "pursuit", "siege", "aftermath" };
        const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
        var recipe: create.Recipe = .{
            .schema = if (variable) "bugu.sme.scene-recipe/v2" else "bugu.sme.scene-recipe/v1",
            .generation = 81,
            .project_name = "web-draft-fixture",
            .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 },
            .preview_preset = "two-cycles-v1",
            .scenes = undefined,
        };
        inline for (scenes, 0..) |name, i| {
            recipe.scenes[i] = .{ .name = name, .stems = undefined };
            inline for (stems, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "Synthetic test data only" };
        }
        const generated = try create.generateProject(own, &recipe);
        var parsed = try project.parse(a, generated);
        defer parsed.deinit();
        const Source = struct { sound: []const u8, path: []const u8, original_path: []const u8, sha256: []const u8, bytes: usize };
        var sources: [16]Source = undefined;
        var imports: [16]project.SoundImportEdit = undefined;
        try root.createDir(io, "audio", .default_dir);
        try root.createDir(io, "markers", .default_dir);
        for (parsed.sourceAST().sound_sources, 0..) |sound, i| {
            const data = try std.fmt.allocPrint(own, "not decodable audio: {d}", .{i});
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
            var id: ?[]const u8 = null;
            for (parsed.sourceAST().authors) |author| if (author.table == .sounds and author.index == i) {
                id = try own.dupe(u8, author.id);
            };
            const path = try own.dupe(u8, sound.path);
            sources[i] = .{ .sound = id.?, .path = path, .original_path = path, .sha256 = try own.dupe(u8, &reader.hash(data)), .bytes = data.len };
            imports[i] = .{ .id = id.?, .source = path, .import = .{ .version = 1, .source_hash = digest, .source_rate_hz = 48000, .source_layout = .mono, .source_channel_mask = 4 } };
            try root.writeFile(io, .{ .sub_path = path, .data = data });
        }
        var imported = try project.editSoundImports(a, &parsed, &imports);
        defer imported.deinit();
        const source = try own.dupe(u8, imported.originalSource());
        const spec = try create.generateSpec(own, &recipe);
        const script = try create.generateScript(own, &recipe);
        const provenance = try std.json.Stringify.valueAlloc(own, .{
            .schema = "bugu.sme.scene-project-provenance/v1",
            .author_project_sha256 = @as([]const u8, &reader.hash(source)),
            .project_sha256 = @as([]const u8, &reader.hash(source)),
            .spec_sha256 = @as([]const u8, &reader.hash(spec)),
            .script_sha256 = @as([]const u8, &reader.hash(script)),
            .generated_audio = false,
            .compiled_bank = false,
            .runtime_executed = false,
            .sources = sources,
        }, .{});
        try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
        try root.writeFile(io, .{ .sub_path = "source-provenance.json", .data = provenance });
        try root.writeFile(io, .{ .sub_path = "scene-author-v1.json", .data = spec });
        try root.writeFile(io, .{ .sub_path = "scene-script.json", .data = script });
        return .{ .arena = arena, .root = root, .source = source, .provenance = provenance, .spec = spec, .script = script };
    }
    fn deinit(self: *Fixture) void {
        self.arena.deinit();
    }
    fn plan(self: *Fixture, actions: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), "{{\"schema\":\"bugu.sme.scene-edit/v1\",\"expected_project_sha256\":\"{s}\",\"actions\":[{s}]}}", .{ reader.hash(self.source), actions });
    }
    fn unchanged(self: *const Fixture) !void {
        const source = try reader.readFile(a, io, self.root, "project.toml", core.max_project_bytes);
        defer a.free(source);
        try std.testing.expectEqualStrings(self.source, source);
        const provenance = try reader.readFile(a, io, self.root, "source-provenance.json", core.max_provenance_bytes);
        defer a.free(provenance);
        try std.testing.expectEqualStrings(self.provenance, provenance);
    }
    fn appendSyntheticHistory(self: *Fixture, generation: u8) !void {
        const own = self.arena.allocator();
        const plan_bytes = try self.plan(save1);
        const receipt = try std.json.Stringify.valueAlloc(own, .{
            .schema = "bugu.sme.scene-edit-receipt/v1",
            .scope = "private_draft_saved_not_publication_receipt",
            .original_modified = false,
            .draft_saved = true,
            .cooperating_writers_serialized = true,
            .adversarial_filesystem_cas = false,
            .before_project_sha256 = @as([]const u8, &reader.hash(self.source)),
            .after_project_sha256 = @as([]const u8, &reader.hash(self.source)),
            .parent_provenance_sha256 = @as([]const u8, &reader.hash(self.provenance)),
            .plan_sha256 = @as([]const u8, &reader.hash(plan_bytes)),
            .spec_sha256 = @as([]const u8, &reader.hash(self.spec)),
            .script_sha256 = @as([]const u8, &reader.hash(self.script)),
            .edit_generation = generation,
            .pipeline_builds = 1,
            .actions = .{.{ .action_index = 0, .operation = "save", .document_id = 1, .revision_before = 1, .revision_after = 1, .changed = false, .validated = true, .draft_saved = true, .draft_sha256 = @as([]const u8, &reader.hash(self.source)) }},
        }, .{});
        if (generation == 1) try self.root.createDir(io, ".sme-edit-history", .default_dir);
        const directory = try std.fmt.allocPrint(own, ".sme-edit-history/{d}", .{generation});
        try self.root.createDir(io, directory, .default_dir);
        const names = [_][]const u8{ "before.toml", "plan.json", "receipt.json", "parent-provenance.json" };
        for (names, [_][]const u8{ self.source, plan_bytes, receipt, self.provenance }) |name, bytes| {
            const path = try std.fmt.allocPrint(own, "{s}/{s}", .{ directory, name });
            try self.history.append(own, .{ .path = path, .bytes = bytes });
            try self.root.writeFile(io, .{ .sub_path = path, .data = bytes });
        }
        const Entry = struct { path: []const u8, bytes: usize, sha256: []const u8 };
        const entries = try own.alloc(Entry, self.history.items.len);
        for (self.history.items, entries) |file, *entry| entry.* = .{ .path = file.path, .bytes = file.bytes.len, .sha256 = try own.dupe(u8, &reader.hash(file.bytes)) };
        const list_bytes = try std.json.Stringify.valueAlloc(own, entries, .{});
        const list = try std.json.parseFromSlice(std.json.Value, own, list_bytes, .{ .allocate = .alloc_always });
        const parent = try std.json.parseFromSlice(std.json.Value, own, self.provenance, .{ .allocate = .alloc_always });
        var next = parent.value;
        try next.object.put(parent.arena.allocator(), "edit_generation", .{ .integer = generation });
        try next.object.put(parent.arena.allocator(), "edit_history", list.value);
        for ([_][]const u8{ "edit_before_project_sha256", "edit_plan_sha256", "edit_receipt_sha256", "edit_parent_provenance_sha256" }, [_][]const u8{ self.source, plan_bytes, receipt, self.provenance }) |key, bytes| {
            try next.object.put(parent.arena.allocator(), key, .{ .string = try own.dupe(u8, &reader.hash(bytes)) });
        }
        self.provenance = try std.json.Stringify.valueAlloc(own, next, .{});
        try self.root.writeFile(io, .{ .sub_path = "source-provenance.json", .data = self.provenance });
    }
};

const save1 = "{\"operation\":\"save\",\"document_id\":1,\"expected_revision\":1,\"swap\":null}";
const save2 = "{\"operation\":\"save\",\"document_id\":1,\"expected_revision\":2,\"swap\":null}";
const save3 = "{\"operation\":\"save\",\"document_id\":1,\"expected_revision\":3,\"swap\":null}";
const save4 = "{\"operation\":\"save\",\"document_id\":1,\"expected_revision\":4,\"swap\":null}";
const swap = "{\"operation\":\"swap\",\"document_id\":1,\"expected_revision\":1,\"swap\":{\"layer_a\":\"layer-0-harmony\",\"layer_b\":\"layer-10-motif\",\"expected_sound_a\":\"sound-0-harmony\",\"expected_sound_b\":\"sound-10-motif\"}}";
const undo = "{\"operation\":\"undo\",\"document_id\":1,\"expected_revision\":2,\"swap\":null}";
const redo = "{\"operation\":\"redo\",\"document_id\":1,\"expected_revision\":3,\"swap\":null}";
const validate4 = "{\"operation\":\"validate\",\"document_id\":1,\"expected_revision\":4,\"swap\":null}";

test "web draft save-only open is clean and owned after capture workspace cleanup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(tmp.dir);
    defer fixture.deinit();
    const plan = try fixture.plan(save1);
    var failure: core.Failure = .{};
    var draft = try core.preview(a, io, tmp.dir, plan, &failure);
    defer draft.deinit();
    try std.testing.expectEqual(@as(u64, 1), draft.document_revision);
    try std.testing.expectEqual(@as(u8, 0), draft.generation);
    try std.testing.expect(!draft.dirty and !draft.can_undo and !draft.can_redo);
    try std.testing.expectEqualStrings(fixture.source, draft.snapshot.originalSource());
    try std.testing.expectEqualStrings(&reader.hash(plan), &draft.plan_sha256);
    try std.testing.expectEqualStrings(&draft.base_project_sha256, &draft.draft_sha256);
    try fixture.unchanged();
    var bytes: [web.max_output_bytes]u8 = undefined;
    var output = std.Io.Writer.fixed(&bytes);
    try web.writeSnapshot(&draft, &output);
    const json = try std.json.parseFromSlice(std.json.Value, a, output.buffered(), .{});
    defer json.deinit();
    try std.testing.expectEqualStrings(web.schema, json.value.object.get("schema").?.string);
    try std.testing.expectEqualStrings("not_run", json.value.object.get("validation_status").?.string);
    try std.testing.expect(!json.value.object.get("published").?.bool);
    const scenes = json.value.object.get("scenes").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), scenes.len);
    try std.testing.expectEqualStrings("layer-0-harmony", scenes[0].object.get("layers").?.array.items[0].object.get("id").?.string);
    // Missing empty layout directories must identify Workspace admission, not
    // the final protected media file checked by the preceding capture.
    try tmp.dir.deleteDir(io, "markers");
    try std.testing.expectError(error.MissingProjectDirectory, core.preview(a, io, tmp.dir, plan, &failure));
    try std.testing.expectEqualStrings("project", failure.detail.path());
    try std.testing.expectEqualStrings("workspace_open", failure.detail.code);
    try fixture.unchanged();
}

test "web draft actual document swap undo redo and skipped validate preserve original" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(tmp.dir);
    defer fixture.deinit();
    var failure: core.Failure = .{};
    for ([_]struct { actions: []const u8, revision: u64, dirty: bool, can_undo: bool, can_redo: bool }{
        .{ .actions = swap ++ "," ++ save2, .revision = 2, .dirty = true, .can_undo = true, .can_redo = false },
        .{ .actions = swap ++ "," ++ undo ++ "," ++ save3, .revision = 3, .dirty = false, .can_undo = false, .can_redo = true },
        .{ .actions = swap ++ "," ++ undo ++ "," ++ redo ++ "," ++ validate4 ++ "," ++ save4, .revision = 4, .dirty = true, .can_undo = true, .can_redo = false },
    }) |item| {
        var draft = try core.preview(a, io, tmp.dir, try fixture.plan(item.actions), &failure);
        defer draft.deinit();
        try std.testing.expectEqual(item.revision, draft.document_revision);
        try std.testing.expectEqual(item.dirty, draft.dirty);
        try std.testing.expectEqual(item.can_undo, draft.can_undo);
        try std.testing.expectEqual(item.can_redo, draft.can_redo);
        const ast = draft.snapshot.sourceAST();
        try std.testing.expectEqual(@as(u32, if (item.dirty) 10 else 0), ast.tables.layers[0].sound);
        try std.testing.expectEqual(@as(u32, if (item.dirty) 0 else 10), ast.tables.layers[10].sound);
        try std.testing.expect(!failure.draft_saved and !failure.project_published and !failure.original_modified);
        try fixture.unchanged();
    }
}

test "web draft rejects stale action and changed protected source without a result" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(tmp.dir);
    defer fixture.deinit();
    var failure: core.Failure = .{};
    try std.testing.expectError(error.StaleRevision, core.preview(a, io, tmp.dir, try fixture.plan(swap ++ "," ++ save1), &failure));
    try fixture.unchanged();
    const plan = try fixture.plan(save1);
    const modified = try std.mem.concat(a, u8, &.{ fixture.source, "\n# changed\n" });
    defer a.free(modified);
    try tmp.dir.writeFile(io, .{ .sub_path = "project.toml", .data = modified });
    try std.testing.expectError(error.InvalidSceneEdit, core.preview(a, io, tmp.dir, plan, &failure));
    try std.testing.expectEqualStrings("initial_project_hash_mismatch", failure.detail.code);
}

test "web draft capture enforces real media hashes and provenance" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(tmp.dir);
    defer fixture.deinit();
    const plan = try fixture.plan(save1);
    try tmp.dir.writeFile(io, .{ .sub_path = "audio/stem-0-harmony.wav", .data = "not decodable audio: X" });
    var failure: core.Failure = .{};
    try std.testing.expectError(error.ProtectedInputChanged, core.preview(a, io, tmp.dir, plan, &failure));
    try fixture.unchanged();
}

test "web draft eighth generation readable but publish and public chain admission unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(tmp.dir);
    defer fixture.deinit();
    for (1..9) |generation| try fixture.appendSyntheticHistory(@intCast(generation));
    const plan = try fixture.plan(save1);
    var failure: core.Failure = .{};
    {
        var draft = try core.preview(a, io, tmp.dir, plan, &failure);
        defer draft.deinit();
        try std.testing.expectEqual(@as(u8, 8), draft.generation);
        try std.testing.expect(!draft.dirty);
    }
    try std.testing.expectError(error.InvalidSceneEdit, core.prepare(a, io, tmp.dir, plan, &failure));
    try std.testing.expectError(error.InvalidParentProvenance, core.verifyParentChain(a, fixture.source, fixture.provenance, fixture.history.items, &failure));
    try fixture.unchanged();
    try fixture.appendSyntheticHistory(9);
    try std.testing.expectError(error.InvalidSceneEdit, core.preview(a, io, tmp.dir, plan, &failure));
}

test "web draft eighth generation still checks complete actual history" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(tmp.dir);
    defer fixture.deinit();
    for (1..9) |generation| try fixture.appendSyntheticHistory(@intCast(generation));
    try tmp.dir.writeFile(io, .{ .sub_path = ".sme-edit-history/8/receipt.json", .data = "{}" });
    var failure: core.Failure = .{};
    try std.testing.expectError(error.ProtectedInputChanged, core.preview(a, io, tmp.dir, try fixture.plan(save1), &failure));
}

test "web draft arguments require bounded canonical absolute paths and unique flags" {
    const root = if (builtin.os.tag == .windows) "E:/tmp/" else "/tmp/";
    const args = try web.parseArguments(&.{ "--plan", root ++ "plan.json", "--project", root ++ "project" });
    try std.testing.expectEqualStrings(root ++ "project", args.project_path);
    for ([_][]const u8{ "relative", root ++ "../project", root ++ "/project", root ++ "project/", root ++ "./project", root ++ "con", root ++ "plan.json:secret", root ++ "trailing. ", "E:relative", "\\\\server\\share", "\\\\?\\E:\\tmp", "\\\\.\\E:\\tmp" }) |path| {
        if (web.validateAbsolutePath(path)) |_| return error.UnsafePathAccepted else |_| {}
    }
    if (builtin.os.tag == .windows) {
        try web.validateAbsolutePath("E:\\tmp\\中文 space\\plan.json");
        try web.validateAbsolutePath("e:/tmp/中文 space/plan.json");
        for ([_][]const u8{ "/tmp/project", "\\tmp\\project", "E:\\", "E:\\tmp\\..\\project", "E://tmp/project", "E:\\tmp\\NUL.txt" }) |path| {
            if (web.validateAbsolutePath(path)) |_| return error.UnsafePathAccepted else |_| {}
        }
    } else {
        try std.testing.expectError(error.InvalidProjectPath, web.validateAbsolutePath("/tmp\\project"));
        try std.testing.expectError(error.AbsolutePathRequired, web.validateAbsolutePath("E:/tmp/project"));
    }
    try std.testing.expectError(error.InvalidArguments, web.parseArguments(&.{ "--project", root ++ "p", "--project", root ++ "q" }));
    try std.testing.expectError(error.InvalidArguments, web.parseArguments(&.{ "--project", root ++ "p", "--plan", root ++ "p.json", "extra" }));
    const oversized: [web.max_path_bytes + 1]u8 = @splat('x');
    try std.testing.expectError(error.AbsolutePathRequired, web.validateAbsolutePath(&oversized));
}

test "web draft allocator budget rejects without retaining application memory" {
    var budget: web.BudgetAllocator = .{ .child = a, .limit = 16 };
    const allocator = budget.allocator();
    const bytes = try allocator.alloc(u8, 16);
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 1));
    try std.testing.expect(budget.exhausted);
    allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), budget.live);
    try std.testing.expectEqual(@as(usize, 16), budget.peak);
}

test "web draft absolute executable adapter releases allocations before usable JSON" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "中文 project space", .default_dir);
    const project_dir = try tmp.dir.openDir(io, "中文 project space", .{});
    defer project_dir.close(io);
    var fixture = try Fixture.init(project_dir);
    defer fixture.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "编辑 plan.json", .data = try fixture.plan(swap ++ "," ++ save2) });
    var path_storage: [web.max_path_bytes]u8 = undefined;
    const root = path_storage[0..try project_dir.realPath(io, &path_storage)];
    var parent_storage: [web.max_path_bytes]u8 = undefined;
    const parent = parent_storage[0..try tmp.dir.realPath(io, &parent_storage)];
    const plan_path = try std.fmt.allocPrint(a, "{s}/编辑 plan.json", .{parent});
    defer a.free(plan_path);
    var budget: web.BudgetAllocator = .{ .child = a };
    var output_storage: [web.max_output_bytes]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_storage);
    var failure: core.Failure = .{};
    try web.execute(budget.allocator(), io, &.{ "--project", root, "--plan", plan_path }, &output, &failure);
    try std.testing.expectEqual(@as(usize, 0), budget.live);
    try std.testing.expect(!budget.exhausted and budget.peak < web.allocator_budget);
    const json = try std.json.parseFromSlice(std.json.Value, a, output.buffered(), .{});
    defer json.deinit();
    try std.testing.expectEqual(@as(i64, 2), json.value.object.get("document_revision").?.integer);
    try std.testing.expectEqualStrings("sound-10-motif", json.value.object.get("scenes").?.array.items[0].object.get("layers").?.array.items[0].object.get("sound_id").?.string);
    try fixture.unchanged();
    // Failed replay does not produce bytes that a bridge could commit.
    try tmp.dir.writeFile(io, .{ .sub_path = "编辑 plan.json", .data = try fixture.plan(swap ++ "," ++ save1) });
    output = std.Io.Writer.fixed(&output_storage);
    try std.testing.expectError(error.StaleRevision, web.execute(budget.allocator(), io, &.{ "--project", root, "--plan", plan_path }, &output, &failure));
    try std.testing.expectEqual(@as(usize, 0), output.buffered().len);
    try std.testing.expectEqual(@as(usize, 0), budget.live);
    try fixture.unchanged();
}

test "web draft adapter refuses symlink project and plan leaf" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(tmp.dir);
    defer fixture.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "plan.json", .data = try fixture.plan(save1) });
    try tmp.dir.symLink(io, "plan.json", "linked.json", .{});
    try tmp.dir.symLink(io, ".", "linked-project", .{ .is_directory = true });
    var path_storage: [web.max_path_bytes]u8 = undefined;
    const root = path_storage[0..try tmp.dir.realPath(io, &path_storage)];
    const plan_path = try std.fmt.allocPrint(a, "{s}/plan.json", .{root});
    defer a.free(plan_path);
    const linked_plan = try std.fmt.allocPrint(a, "{s}/linked.json", .{root});
    defer a.free(linked_plan);
    const linked_project = try std.fmt.allocPrint(a, "{s}/linked-project", .{root});
    defer a.free(linked_project);
    if (web.openAbsoluteDirectory(io, linked_project)) |dir| {
        dir.close(io);
        return error.SymlinkAccepted;
    } else |_| {}
    var bytes: [web.max_output_bytes]u8 = undefined;
    var failure: core.Failure = .{};
    for ([_][4][]const u8{ .{ "--project", root, "--plan", linked_plan }, .{ "--project", linked_project, "--plan", plan_path } }) |args| {
        var output = std.Io.Writer.fixed(&bytes);
        if (web.execute(a, io, &args, &output, &failure)) |_| return error.SymlinkAccepted else |_| {}
        try std.testing.expectEqual(@as(usize, 0), output.buffered().len);
    }
    try fixture.unchanged();
}

const gain = "{\"operation\":\"gain\",\"document_id\":1,\"expected_revision\":1,\"swap\":null,\"gain\":{\"layer\":\"layer-0-harmony\",\"expected_gain_db\":0,\"gain_db\":-12}}";
test "web gain uses genuine Document history and projected source value" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(tmp.dir);
    defer fixture.deinit();
    var failure: core.Failure = .{};
    for ([_]struct { actions: []const u8, revision: u64, dirty: bool }{
        .{ .actions = gain ++ "," ++ save2, .revision = 2, .dirty = true },
        .{ .actions = gain ++ "," ++ undo ++ "," ++ save3, .revision = 3, .dirty = false },
        .{ .actions = gain ++ "," ++ undo ++ "," ++ redo ++ "," ++ save4, .revision = 4, .dirty = true },
    }) |item| {
        var draft = try core.preview(a, io, tmp.dir, try fixture.plan(item.actions), &failure);
        defer draft.deinit();
        try std.testing.expectEqual(item.revision, draft.document_revision);
        try std.testing.expectEqual(item.dirty, draft.dirty);
        const ast = draft.snapshot.sourceAST();
        try std.testing.expectEqual(@as(f32, if (item.dirty) -12 else 0), ast.tables.layers[0].gain_db);
        for (ast.tables.layers[1..], 1..) |layer, index| {
            try std.testing.expectEqual(@as(f32, 0), layer.gain_db);
            try std.testing.expectEqual(@as(u32, @intCast(index)), layer.sound);
        }
        var bytes: [web.max_output_bytes]u8 = undefined;
        var output = std.Io.Writer.fixed(&bytes);
        try web.writeSnapshot(&draft, &output);
        const json = try std.json.parseFromSlice(std.json.Value, a, output.buffered(), .{});
        defer json.deinit();
        const value = json.value.object.get("scenes").?.array.items[0].object.get("layers").?.array.items[0].object.get("gain_db").?;
        const actual: f64 = if (value == .integer) @floatFromInt(value.integer) else value.float;
        try std.testing.expectEqual(@as(f64, if (item.dirty) -12 else 0), actual);
        try fixture.unchanged();
    }
}

test "web gain rejects wrong old gain unknown layer out of range and no-op without mutation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(tmp.dir);
    defer fixture.deinit();
    var failure: core.Failure = .{};
    for ([_]struct { old: []const u8, new: []const u8, expected: anyerror }{
        .{ .old = "\"expected_gain_db\":0", .new = "\"expected_gain_db\":-1", .expected = error.UnexpectedLayerGain },
        .{ .old = "layer-0-harmony", .new = "missing-layer", .expected = error.UnknownRecord },
        .{ .old = "\"gain_db\":-12", .new = "\"gain_db\":1", .expected = error.InvalidSceneEdit },
        .{ .old = "\"gain_db\":-12", .new = "\"gain_db\":-61", .expected = error.InvalidSceneEdit },
        .{ .old = "\"gain_db\":-12", .new = "\"gain_db\":0", .expected = error.NoEditApplied },
    }) |item| {
        const changed = try std.mem.replaceOwned(u8, a, gain ++ "," ++ save2, item.old, item.new);
        defer a.free(changed);
        try std.testing.expectError(item.expected, core.preview(a, io, tmp.dir, try fixture.plan(changed), &failure));
        try fixture.unchanged();
    }
}

test "V2 draft exposes actual removed-track source while V1 plan cannot impersonate V2 project" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.initProfile(tmp.dir, true);
    defer fixture.deinit();
    const actions = "{\"operation\":\"remove_track\",\"document_id\":1,\"expected_revision\":1,\"swap\":null,\"remove_track\":{\"layer\":\"layer-0-harmony\",\"expected_segment\":\"segment-0-dawn\",\"expected_sound\":\"sound-0-harmony\"}}," ++ save2;
    const legacy = try fixture.plan(actions);
    const plan = try std.mem.replaceOwned(u8, a, legacy, "scene-edit/v1", "scene-edit/v2");
    defer a.free(plan);
    var failure: core.Failure = .{};
    var draft = try core.preview(a, io, tmp.dir, plan, &failure);
    defer draft.deinit();
    try std.testing.expect(draft.variable_tracks);
    try std.testing.expectEqual(@as(usize, 15), draft.snapshot.sourceAST().tables.layers.len);
    var bytes: [web.max_output_bytes]u8 = undefined;
    var output = std.Io.Writer.fixed(&bytes);
    try web.writeSnapshot(&draft, &output);
    const json = try std.json.parseFromSlice(std.json.Value, a, output.buffered(), .{});
    defer json.deinit();
    try std.testing.expectEqualStrings("bugu.sme.web-draft/v2", json.value.object.get("schema").?.string);
    try std.testing.expectEqual(@as(usize, 3), json.value.object.get("scenes").?.array.items[0].object.get("layers").?.array.items.len);
    const available = json.value.object.get("available_sounds").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), available.len);
    try std.testing.expectEqualStrings("sound-0-harmony", available[0].object.get("id").?.string);
    try fixture.unchanged();
    const wrong_plan = try fixture.plan(save1);
    try std.testing.expectError(error.InvalidSceneEdit, core.preview(a, io, tmp.dir, wrong_plan, &failure));
}
