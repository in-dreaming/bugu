const std = @import("std");
const builtin = @import("builtin");
const project = @import("sme-author-project");
const compiler = @import("sme-compiler");
const fixture = @import("sme-author-project-fixture");
const minimal = @import("sme-bank-fixture");
const a = std.testing.allocator;
const io = std.testing.io;

fn sourceWith(suffix: []const u8) ![]u8 {
    return std.mem.concat(a, u8, &.{ fixture.skeleton, suffix });
}
fn expectSuffixError(expected: anyerror, suffix: []const u8) !void {
    const source = try sourceWith(suffix);
    defer a.free(source);
    try std.testing.expectError(expected, project.parse(a, source));
}
fn layout(root: std.Io.Dir) !void {
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
}
fn expectFile(root: std.Io.Dir, name: []const u8, expected: []const u8) !void {
    const bytes = try root.readFileAlloc(io, name, a, .limited(project.source_byte_limit + 1));
    defer a.free(bytes);
    try std.testing.expectEqualStrings(expected, bytes);
}

test "ProjectRoundTrip new create read write read preserves owned typed source and canonical layout" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var created = try project.create(a, io, temporary.dir, "composition", .{ .profiles_directory = true });
    defer created.deinit();
    try std.testing.expectEqualStrings(fixture.skeleton, created.canonicalSource());
    const root = try temporary.dir.openDir(io, "composition", .{});
    defer root.close(io);
    for ([_][]const u8{ "audio", "markers", "profiles" }) |name| {
        try std.testing.expectEqual(std.Io.File.Kind.directory, (try root.statFile(io, name, .{})).kind);
    }
    try expectFile(root, ".gitignore", "/.sme-recovery/\n");
    var first = try project.read(a, io, root);
    defer first.deinit();
    try first.write(io, root, .replace_existing);
    var second = try project.read(a, io, root);
    defer second.deinit();
    try std.testing.expectEqualStrings(first.canonicalSource(), second.canonicalSource());
    try std.testing.expectEqualDeep(first.sourceAST().tables, second.sourceAST().tables);
    try std.testing.expectEqual(@as(u32, 0), second.sourceAST().lookup(.states, "initial").?);
    try std.testing.expectError(error.PathAlreadyExists, project.create(a, io, temporary.dir, "composition", .{}));
    try std.testing.expectError(error.PathAlreadyExists, second.write(io, root, .create_new));
    try expectFile(root, project.manifest_name, fixture.skeleton);
}

test "ProjectRoundTrip canonical minimal-v1 fixture preserves every existing typed table without bank work" {
    var original = try compiler.parse(a, minimal.source_project);
    defer original.deinit();
    var parsed = try project.parse(a, fixture.canonical);
    defer parsed.deinit();
    try std.testing.expectEqualDeep(original.metadata, parsed.sourceAST().metadata);
    try std.testing.expectEqualDeep(original.tables, parsed.sourceAST().tables);
    try std.testing.expectEqualDeep(original.authors, parsed.sourceAST().authors);
    try std.testing.expectEqual(original.sound_sources.len, parsed.sourceAST().sound_sources.len);
    for (parsed.sourceAST().sound_sources) |source| try std.testing.expectEqualStrings("audio/silence-mono-48k.f32le", source.path);
    try std.testing.expectEqualStrings(fixture.canonical, parsed.canonicalSource());
    var compiler_copy = try compiler.parse(a, parsed.compilerSource());
    defer compiler_copy.deinit();
    try std.testing.expectEqualDeep(parsed.sourceAST().tables, compiler_copy.tables);
    var roundtrip = try project.parse(a, parsed.canonicalSource());
    defer roundtrip.deinit();
    try std.testing.expectEqualStrings(parsed.canonicalSource(), roundtrip.canonicalSource());
    try std.testing.expectEqualDeep(parsed.metadata(), roundtrip.metadata());
}

test "ProjectRoundTrip actual source fixture files read save and unknown optional metadata survive" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try layout(temporary.dir);
    try temporary.dir.writeFile(io, .{ .sub_path = "audio/silence-mono-48k.f32le", .data = fixture.pcm });
    try temporary.dir.writeFile(io, .{ .sub_path = project.manifest_name, .data = fixture.canonical });
    // The reader never enumerates or accidentally prefers recovery manifests.
    try temporary.dir.createDir(io, project.recovery_directory, .default_dir);
    try temporary.dir.writeFile(io, .{ .sub_path = ".sme-recovery/project.toml", .data = "not a source" });
    var first = try project.read(a, io, temporary.dir);
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 2), first.metadata().len);
    try std.testing.expectEqualStrings("unknown.vendor.future-option", first.metadata()[1].id);
    try std.testing.expectEqualStrings("kept verbatim: # = [ ] λ", first.metadata()[1].value);
    try first.write(io, temporary.dir, .replace_existing);
    var second = try project.read(a, io, temporary.dir);
    defer second.deinit();
    try std.testing.expectEqualStrings(first.canonicalSource(), second.canonicalSource());
    try std.testing.expectEqualDeep(first.metadata(), second.metadata());
    try expectFile(temporary.dir, ".sme-recovery/project.toml", "not a source");
}

test "ProjectRoundTrip formatter normalizes whitespace CRLF field order and comments but retains source literals" {
    const input =
        "profile='base' # ignored\r\ninitial_state = 'initial'\r\n" ++
        "generation=1_000\r\nschema=\"bugu.music.source/v1\"\r\n" ++
        "[[ states ]] # table comment\r\nminimum_hold_bars=2\r\nid = 'initial'\r\n" ++
        "[[platforms]]\r\nid='base'\r\n" ++
        "[[tempo_meters]]\r\ngroups = { count = 2 , first = 0 }\r\nid = 'compound'\r\n" ++
        "[[beat_groups]]\r\nid='a'\r\nvalue=3\r\n[[beat_groups]]\r\nid='b'\r\nvalue=3\r\n" ++
        "[[author_metadata]]\r\nid='z.future'\r\nvalue='literal # = [] \\ data'\r\noptional=true\r\n" ++
        "[[author_metadata]]\r\noptional=true\r\nvalue=\"quoted \\\" \\n \\u03bb\"\r\nid='a.editor'\r\n";
    var parsed = try project.parse(a, input);
    defer parsed.deinit();
    try std.testing.expect(std.mem.startsWith(u8, parsed.canonicalSource(), "schema = \"bugu.music.source/v1\"\ngeneration = 1_000\n"));
    try std.testing.expect(std.mem.indexOf(u8, parsed.canonicalSource(), "groups = {count = 2, first = 0}") != null);
    try std.testing.expectEqualStrings("a.editor", parsed.metadata()[0].id);
    try std.testing.expectEqualStrings("literal # = [] \\ data", parsed.metadata()[1].value);
    var copy = try project.parse(a, parsed.canonicalSource());
    defer copy.deinit();
    try std.testing.expectEqualStrings(parsed.canonicalSource(), copy.canonicalSource());
    try std.testing.expectEqualDeep(parsed.sourceAST().tables, copy.sourceAST().tables);
}

test "ProjectRoundTrip retains tempo unit grouping ramp anchors rounding and authored table order" {
    const text = try sourceWith(
        \\[[tempos]]
        \\id="tempo"
        \\ppq=960
        \\beat_unit="quarter_note"
        \\ramp_domain="seconds"
        \\rounding="nearest_ties_even"
        \\[[tempo_meters]]
        \\id="compound"
        \\numerator=6
        \\denominator=8
        \\groups={first=0,count=2}
        \\[[tempo_spans]]
        \\id="first"
        \\start_milli_bpm=120000
        \\end_milli_bpm=180000
        \\curve="linear_seconds"
        \\[[beat_groups]]
        \\id="g1"
        \\value=3
        \\[[beat_groups]]
        \\id="g2"
        \\value=3
        \\[[anchors]]
        \\id="anchor"
        \\tick=960
        \\frame=24000
        \\
    );
    defer a.free(text);
    var parsed = try project.parse(a, text);
    defer parsed.deinit();
    var copy = try project.parse(a, parsed.canonicalSource());
    defer copy.deinit();
    try std.testing.expectEqualDeep(parsed.sourceAST().tables, copy.sourceAST().tables);
    try std.testing.expectEqualDeep(parsed.sourceAST().authors, copy.sourceAST().authors);
}

test "ProjectRoundTrip duplicates missing fields unknown runtime fields and unsupported source version fail" {
    try expectSuffixError(error.IdCollision, "[[states]]\nid=\"initial\"\n");
    try expectSuffixError(error.DuplicateField, "[[sounds]]\nid=\"stem\"\nid=\"again\"\nsource=\"audio/a.wav\"\n");
    try expectSuffixError(error.MissingField, "[[sounds]]\nid=\"stem\"\n");
    try expectSuffixError(error.UnknownField, "[[states]]\nid=\"another\"\nfuture_runtime_field=true\n");
    try expectSuffixError(error.UnknownField, "[[tempo_meters]]\nid=\"m\"\ngroups={first=0,count=1,future=7}\n");
    try expectSuffixError(error.UnknownField, "[[future_runtime_table]]\nid=\"another\"\n");
    try std.testing.expectError(error.MissingField, project.parse(a, "schema=\"bugu.music.source/v1\"\n"));
    try std.testing.expectError(error.UnknownField, project.parse(a, "future_runtime_field=true\n" ++ fixture.skeleton));
    const unsupported = try std.mem.replaceOwned(u8, a, fixture.skeleton, "source/v1", "source/v2");
    defer a.free(unsupported);
    try std.testing.expectError(error.InvalidBankVersion, project.parse(a, unsupported));
}

test "ProjectRoundTrip metadata explicitly optional strict and unknown IDs preserved" {
    const meta = "[[author_metadata]]\nid=\"vendor.unknown\"\nvalue=\"opaque future data\"\n";
    try expectSuffixError(error.InvalidAuthorMetadata, meta);
    try expectSuffixError(error.RequiredAuthorMetadata, meta ++ "optional=false\n");
    try expectSuffixError(error.InvalidAuthorMetadata, meta ++ "optional=\"true\"\n");
    try expectSuffixError(error.DuplicateField, meta ++ "optional=true\noptional=true\n");
    try expectSuffixError(error.UnknownField, meta ++ "optional=true\nunhandled=\"value\"\n");
    try expectSuffixError(error.MissingField, "[[author_metadata]]\nid=\"vendor.x\"\noptional=true\n");
    try expectSuffixError(error.InvalidFieldType, "[[author_metadata]]\nid=\"vendor.x\"\noptional=true\nvalue=42\n");
    try expectSuffixError(error.IdCollision, meta ++ "optional=true\n" ++ meta ++ "optional=true\n");
    try expectSuffixError(error.InvalidSource, meta ++ "optional=true\nvalue=\"unterminated\n");
}

test "ProjectRoundTrip path escape absolute Windows aliases and noncanonical source namespace fail" {
    for ([_][]const u8{ "../stem.wav", "/stem.wav", "C:/stem.wav", "audio/../stem.wav", "audio/./stem.wav", "audio//stem.wav", "audio/", "audio\\stem.wav", "audio/a:stream", "audio/NUL.wav", "audio/com1", "audio/stem. ", "//server/share/stem.wav" }) |path| {
        try std.testing.expectError(error.InvalidProjectPath, project.validateRelativePath(path, .audio));
    }
    for ([_][]const u8{ "stem.wav", "markers/stem.wav", ".sme-recovery/stem.wav" }) |path| {
        try std.testing.expectError(error.NonCanonicalAssetPath, project.validateRelativePath(path, .audio));
    }
    try project.validateRelativePath("audio/nested/stem.wav", .audio);
    try project.validateRelativePath("markers/cues.json", .markers);
    try project.validateRelativePath("profiles/base.toml", .profiles);
    try expectSuffixError(error.InvalidProjectPath, "[[sounds]]\nid=\"stem\"\nsource=\"audio/\\u002e\\u002e/stem.wav\"\n");
    try expectSuffixError(error.NonCanonicalAssetPath, "[[sounds]]\nid=\"stem\"\nsource=\"stem.wav\"\n");
}

test "ProjectRoundTrip missing manifest layout and source files fail without overwriting" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try std.testing.expectError(error.MissingProjectDirectory, project.read(a, io, temporary.dir));
    try layout(temporary.dir);
    try std.testing.expectError(error.MissingProject, project.read(a, io, temporary.dir));
    try temporary.dir.writeFile(io, .{ .sub_path = project.manifest_name, .data = fixture.canonical });
    try std.testing.expectError(error.MissingSourceFile, project.read(a, io, temporary.dir));
    var valid = try project.parse(a, fixture.canonical);
    defer valid.deinit();
    try temporary.dir.writeFile(io, .{ .sub_path = project.manifest_name, .data = "keep this manifest" });
    try std.testing.expectError(error.MissingSourceFile, valid.write(io, temporary.dir, .replace_existing));
    try expectFile(temporary.dir, project.manifest_name, "keep this manifest");
}

test "ProjectRoundTrip symlink manifest source and source-directory escapes fail" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try layout(temporary.dir);
    try temporary.dir.writeFile(io, .{ .sub_path = "outside.toml", .data = fixture.skeleton });
    try temporary.dir.symLink(io, "outside.toml", project.manifest_name, .{});
    try std.testing.expectError(error.UnsafeProjectEntry, project.read(a, io, temporary.dir));
    try temporary.dir.deleteFile(io, project.manifest_name);
    try temporary.dir.writeFile(io, .{ .sub_path = "outside.f32le", .data = fixture.pcm });
    try temporary.dir.symLink(io, "../outside.f32le", "audio/silence-mono-48k.f32le", .{});
    try temporary.dir.writeFile(io, .{ .sub_path = project.manifest_name, .data = fixture.canonical });
    try std.testing.expectError(error.UnsafeProjectEntry, project.read(a, io, temporary.dir));
    try temporary.dir.deleteFile(io, "audio/silence-mono-48k.f32le");
    try temporary.dir.createDir(io, "outside", .default_dir);
    try temporary.dir.writeFile(io, .{ .sub_path = "outside/stem.wav", .data = fixture.pcm });
    try temporary.dir.symLink(io, "../outside", "audio/linked", .{ .is_directory = true });
    const nested = try sourceWith("[[sounds]]\nid=\"stem\"\nsource=\"audio/linked/stem.wav\"\n");
    defer a.free(nested);
    try temporary.dir.writeFile(io, .{ .sub_path = project.manifest_name, .data = nested });
    try std.testing.expectError(error.UnsafeProjectEntry, project.read(a, io, temporary.dir));
}

test "ProjectRoundTrip create refuses unsafe names and new source strings cannot inject records" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    for ([_][]const u8{ "..", "../escape", "/absolute", "C:\\escape", "NUL" }) |name| {
        try std.testing.expectError(error.InvalidProjectPath, project.create(a, io, temporary.dir, name, .{}));
    }
    try std.testing.expectError(error.InvalidSource, project.new(a, .{ .initial_state = "bad\n[[states]]" }));
    var escaped = try project.new(a, .{ .initial_state = "quoted \" state", .profile = "profile \\ id" });
    defer escaped.deinit();
    var readback = try project.parse(a, escaped.canonicalSource());
    defer readback.deinit();
    try std.testing.expectEqual(@as(u32, 0), readback.sourceAST().lookup(.states, "quoted \" state").?);
}

test "ProjectRoundTrip source and metadata limits and invalid bytes fail before output" {
    const oversized = try a.alloc(u8, project.source_byte_limit + 1);
    defer a.free(oversized);
    @memset(oversized, ' ');
    try std.testing.expectError(error.ResourceLimitExceeded, project.parse(a, oversized));
    try expectSuffixError(error.InvalidUtf8, "# invalid \xff\n");
    try expectSuffixError(error.InvalidSource, "# invalid \x01\n");
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    try source.appendSlice(a, fixture.skeleton);
    for (0..project.metadata_record_limit + 1) |i| {
        const record = try std.fmt.allocPrint(a, "[[author_metadata]]\nid=\"vendor-{d}\"\noptional=true\nvalue=\"kept\"\n", .{i});
        defer a.free(record);
        try source.appendSlice(a, record);
    }
    try std.testing.expectError(error.ResourceLimitExceeded, project.parse(a, source.items));
}

fn allocationRoundTrip(allocator: std.mem.Allocator) !void {
    var first = try project.parse(allocator, fixture.canonical);
    defer first.deinit();
    var second = try project.parse(allocator, first.canonicalSource());
    defer second.deinit();
    try std.testing.expectEqualStrings(first.canonicalSource(), second.canonicalSource());
}
test "ProjectRoundTrip allocation failures release all owned document and parser state" {
    try std.testing.checkAllAllocationFailures(a, allocationRoundTrip, .{});
}

test "ProjectRoundTrip replacement rejects unsafe or missing output without following links" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try layout(temporary.dir);
    var source = try project.new(a, .{});
    defer source.deinit();
    try std.testing.expectError(error.MissingProject, source.write(io, temporary.dir, .replace_existing));
    try temporary.dir.createDir(io, project.manifest_name, .default_dir);
    try std.testing.expectError(error.UnsafeProjectEntry, source.write(io, temporary.dir, .replace_existing));
    try temporary.dir.deleteTree(io, project.manifest_name);
    if (builtin.os.tag == .windows) return;
    try temporary.dir.writeFile(io, .{ .sub_path = "outside.toml", .data = "original outside data" });
    try temporary.dir.symLink(io, "outside.toml", project.manifest_name, .{});
    try std.testing.expectError(error.UnsafeProjectEntry, source.write(io, temporary.dir, .replace_existing));
    try expectFile(temporary.dir, "outside.toml", "original outside data");
}

test "ProjectRoundTrip accepts ordinary nested audio files and rejects reserved-directory symlinks" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try layout(temporary.dir);
    try temporary.dir.createDir(io, "audio/nested", .default_dir);
    try temporary.dir.writeFile(io, .{ .sub_path = "audio/nested/stem.wav", .data = fixture.pcm });
    const source = try sourceWith("[[sounds]]\nid=\"stem\"\nsource=\"audio/nested/stem.wav\"\n");
    defer a.free(source);
    try temporary.dir.writeFile(io, .{ .sub_path = project.manifest_name, .data = source });
    var parsed = try project.read(a, io, temporary.dir);
    defer parsed.deinit();
    if (builtin.os.tag == .windows) return;
    try temporary.dir.deleteTree(io, "markers");
    try temporary.dir.symLink(io, "audio", "markers", .{ .is_directory = true });
    try std.testing.expectError(error.UnsafeProjectEntry, project.read(a, io, temporary.dir));
}

test "ProjectRoundTrip optional empty author text survives the shared string parser envelope" {
    const source = try sourceWith("[[author_metadata]]\nid=\"vendor.empty\"\noptional=true\nvalue=''\n");
    defer a.free(source);
    var first = try project.parse(a, source);
    defer first.deinit();
    try std.testing.expectEqualStrings("", first.metadata()[0].value);
    var second = try project.parse(a, first.canonicalSource());
    defer second.deinit();
    try std.testing.expectEqualDeep(first.metadata(), second.metadata());
    try std.testing.expectEqualStrings(first.canonicalSource(), second.canonicalSource());
}

test "ProjectRoundTrip rejects Windows superscript COM and LPT device aliases" {
    for ([_][]const u8{ "COM¹", "COM²", "COM³", "LPT¹", "LPT²", "LPT³", "cOm¹", "lPt³" }) |alias| {
        const path = try std.fmt.allocPrint(a, "audio/{s}.wav", .{alias});
        defer a.free(path);
        try std.testing.expectError(error.InvalidProjectPath, project.validateRelativePath(path, .audio));
        const suffix = try std.fmt.allocPrint(a, "[[sounds]]\nid=\"stem\"\nsource=\"{s}\"\n", .{path});
        defer a.free(suffix);
        try expectSuffixError(error.InvalidProjectPath, suffix);
    }
    try project.validateRelativePath("audio/COM¹-music.wav", .audio);
    try project.validateRelativePath("audio/LPT²notes.wav", .audio);
}
