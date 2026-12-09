const std = @import("std");
const builtin = @import("builtin");
const cli = @import("sme-authoring-cli");
const project = @import("sme-author-project");
const fixture = @import("sme-author-project-fixture");
const goldens = @import("sme-authoring-cli-fixture");
const a = std.testing.allocator;
const io = std.testing.io;
fn invoke(root: std.Io.Dir, argv: []const []const u8, options: cli.Options) !cli.diagnostics.Result {
    var stdout: std.Io.Writer.Allocating = .init(a);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();
    return cli.run(a, io, root, argv, &stdout.writer, &stderr.writer, options);
}
fn expectAbsent(root: std.Io.Dir, name: []const u8) !void {
    try std.testing.expectError(error.FileNotFound, root.statFile(io, name, .{ .follow_symlinks = false }));
}
fn read(root: std.Io.Dir, name: []const u8) ![]u8 {
    return root.readFileAlloc(io, name, a, .limited(64 * 1024));
}
fn write(root: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    const file = try root.createFile(io, name, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}
fn expectCode(result: cli.diagnostics.Result, exit: u8, code: []const u8) !void {
    try std.testing.expectEqual(exit, result.exit_code);
    try std.testing.expectEqualStrings(code, result.primary.?.code);
}

test "CLI exact grammar recognizes all forms and rejects malformed options" {
    const valid = [_][]const []const u8{
        &.{"--help"},                                                                                  &.{"--version"},                                         &.{ "new", "score" },
        &.{ "new", "score", "--profile", "base", "--profiles-directory", "--initial-state", "intro" }, &.{ "validate", ".", "--source-only" },                  &.{ "validate", "nested/score" },
        &.{ "import", "score" },                                                                       &.{ "build", "score" },                                  &.{ "inspect", "bank.smebank" },
        &.{ "preview", "score" },                                                                      &.{ "migrate", "score", "--to", project.source_schema }, &.{ "--diagnostics-json", "out/report.json", "build", "score" },
    };
    for (valid) |args| try std.testing.expect(cli.arguments.parse(args).failure == null);
    const invalid = [_][]const []const u8{
        &.{},                                                                 &.{"help"},                                                                             &.{"--hel"},                                               &.{ "--help", "extra" },                                     &.{ "--diagnostics-json", "r.json", "--version" },
        &.{"new"},                                                            &.{ "new", "score", "extra" },                                                          &.{ "new", "score", "--profile" },                         &.{ "new", "score", "--profile", "x", "--profile", "y" },    &.{ "new", "score", "--initial-state", "x", "--initial-state", "y" },
        &.{ "new", "score", "--profiles-directory", "--profiles-directory" }, &.{ "new", "score", "--profile=x" },                                                    &.{ "new", "score", "--profile", "" },                     &.{ "validate", "score", "--source-only", "--source-only" }, &.{ "validate", "--source-only", "score" },
        &.{ "build", "score", "--source-only" },                              &.{ "import", "score", "extra" },                                                       &.{ "preview", "score", "--force-success" },               &.{ "inspect", "." },                                        &.{ "migrate", "score" },
        &.{ "migrate", "score", "--to", "v0" },                               &.{ "migrate", "score", "--to", project.source_schema, "--to", project.source_schema }, &.{ "validate", "score", "--diagnostics-json", "r.json" }, &.{"--diagnostics-json"},                                    &.{ "--diagnostics-json", "r.json", "--diagnostics-json", "s.json", "new", "score" },
        &.{ "--diagnostics-json", "-", "new", "score" },                      &.{ "--diagnostics-json", "r.txt", "new", "score" },                                    &.{ "new", "score", "--" },                                &.{ "NEW", "score" },
    };
    for (invalid) |args| try std.testing.expect(cli.arguments.parse(args).failure != null);
}

test "CLI argument budgets UTF8 controls and portable paths are bounded" {
    var tokens: [33][]const u8 = @splat("x");
    try std.testing.expectEqual(cli.arguments.FailureKind.argument_limit, cli.arguments.parse(&tokens).failure.?.kind);
    try std.testing.expect(cli.arguments.parse(tokens[0..32]).failure.?.kind != .argument_limit);
    var large: [4097]u8 = @splat('x');
    try std.testing.expectEqual(cli.arguments.FailureKind.argument_limit, cli.arguments.parse(&.{ "new", &large }).failure.?.kind);
    try std.testing.expect(cli.arguments.parse(&.{ "new", large[0..4096] }).failure.?.kind != .argument_limit);
    try std.testing.expectEqual(cli.arguments.FailureKind.argument_limit, cli.arguments.parse(&.{ large[0..4096], large[0..4096], large[0..4096], large[0..4096], "x" }).failure.?.kind);
    try std.testing.expect(cli.arguments.parse(&.{ large[0..4096], large[0..4096], large[0..4096], large[0..4096] }).failure.?.kind != .argument_limit);
    for ([_][]const u8{ "\xff", "a\x00b", "a\nb", "a\rb", "a\tb", "a\x7fb" }) |bad| try std.testing.expectEqual(cli.arguments.FailureKind.invalid_text, cli.arguments.parse(&.{ "new", bad }).failure.?.kind);
    for ([_][]const u8{ "", "../a", "a/../b", "a//b", "a/./b", "/tmp/a", "C:/a", "a\\b", "a:", "con", "NUL.txt", "com1", "LPT².txt", "a.", "a ", "a/", "-file" }) |bad| try std.testing.expect(!cli.arguments.safePath(bad, false));
    try std.testing.expect(cli.arguments.safePath("音楽/track", false));
}

test "CLI real new read source-only validate and full validation gate" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const created = try invoke(tmp.dir, &.{ "--diagnostics-json", "new.json", "new", "score", "--profiles-directory" }, .{});
    try expectCode(created, 0, "author.SourceProjectCreated");
    try std.testing.expectEqual(@as(usize, 2), created.output_count);
    const root = try tmp.dir.openDir(io, "score", .{});
    defer root.close(io);
    var p = try project.read(a, io, root);
    defer p.deinit();
    try std.testing.expectEqualStrings(&cli.diagnostics.hash(p.canonicalSource()), &created.project_hash.?);
    const manifest = try read(root, "project.toml");
    defer a.free(manifest);
    try std.testing.expectEqualStrings(&cli.diagnostics.hash(manifest), &created.outputs[0].hash);
    const report = try read(tmp.dir, "new.json");
    defer a.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"scope\": \"source\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"media_validated\": false") != null);
    try expectCode(try invoke(tmp.dir, &.{ "validate", "score", "--source-only" }, .{}), 0, "author.SourceOnlyValidated");
    try expectCode(try invoke(tmp.dir, &.{ "validate", "score" }, .{}), 5, "pipeline.MissingRequiredPass");
    try expectCode(try invoke(tmp.dir, &.{ "new", "score" }, .{}), 4, "io.OutputExists");
    try expectAbsent(tmp.dir, "diagnostics.json");
}

test "CLI reserved commands never open operand and deterministic sanitized golden" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "import", "build", "preview" }) |command| {
        const result = try invoke(tmp.dir, &.{ command, "does-not-exist/private-name" }, .{});
        try expectCode(result, 5, "cli.CapabilityUnavailable");
        try std.testing.expectEqual(@as(usize, 0), result.output_count);
    }
    const result = try invoke(tmp.dir, &.{ "--diagnostics-json", "report.json", "build", "private-input" }, .{});
    var buffer: [65536]u8 = undefined;
    try std.testing.expectEqualStrings(goldens.unavailable, try cli.diagnostics.renderJson(&result, &buffer));
    const report = try read(tmp.dir, "report.json");
    defer a.free(report);
    try std.testing.expectEqualStrings(goldens.unavailable, report);
    try expectAbsent(tmp.dir, "private-input");
}

test "CLI report prefix precedence and valid usage reports" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try expectCode(try invoke(tmp.dir, &.{ "--diagnostics-json", "usage.json", "unknown-private-command" }, .{}), 2, "cli.InvalidArguments");
    const report = try read(tmp.dir, "usage.json");
    defer a.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "unknown-private") == null);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"command\": null") != null);
    _ = try invoke(tmp.dir, &.{ "--diagnostics-json", "first.json", "--diagnostics-json", "second.json", "new", "score" }, .{});
    try expectAbsent(tmp.dir, "first.json");
    try expectAbsent(tmp.dir, "score");
    try write(tmp.dir, "existing.json", "original");
    const blocked = try invoke(tmp.dir, &.{ "--diagnostics-json", "existing.json", "new", "score" }, .{});
    try expectCode(blocked, 4, "io.OutputExists");
    try expectAbsent(tmp.dir, "score");
    const original = try read(tmp.dir, "existing.json");
    defer a.free(original);
    try std.testing.expectEqualStrings("original", original);
}

test "CLI report parent directory symlink and leaf safety prevent mutation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "missing/r.json", "score/r.json" }) |report| {
        try std.testing.expectEqual(@as(u8, 4), (try invoke(tmp.dir, &.{ "--diagnostics-json", report, "new", "score" }, .{})).exit_code);
        try expectAbsent(tmp.dir, "score");
    }
    try tmp.dir.createDir(io, "directory.json", .default_dir);
    try std.testing.expectEqual(@as(u8, 4), (try invoke(tmp.dir, &.{ "--diagnostics-json", "directory.json", "new", "score" }, .{})).exit_code);
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try tmp.dir.createDir(io, "actual", .default_dir);
    try tmp.dir.symLink(io, "actual", "linked", .{ .is_directory = true });
    try tmp.dir.symLink(io, "missing-target", "linked.json", .{});
    for ([_][]const u8{ "linked/r.json", "linked.json" }) |report| {
        try std.testing.expectEqual(@as(u8, 4), (try invoke(tmp.dir, &.{ "--diagnostics-json", report, "new", "score" }, .{})).exit_code);
        try expectAbsent(tmp.dir, "score");
    }
    try expectCode(try invoke(tmp.dir, &.{ "validate", "linked", "--source-only" }, .{}), 4, "io.InputUnavailable");
}

test "CLI late report failures retain committed artifacts and never publish false success" {
    for ([_]cli.output.Fault{ .reserve, .write, .sync, .publish }) |fault| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const result = try invoke(tmp.dir, &.{ "--diagnostics-json", "report.json", "new", "score" }, .{ .report_fault = fault });
        try std.testing.expectEqual(@as(u8, 4), result.exit_code);
        try expectAbsent(tmp.dir, "report.json");
        if (fault == .reserve) {
            try expectAbsent(tmp.dir, "score");
            try std.testing.expectEqual(@as(usize, 0), result.output_count);
        } else {
            try std.testing.expectEqual(@as(usize, 2), result.output_count);
            try std.testing.expectEqualStrings("author.SourceProjectCreated", result.primary.?.code);
            try std.testing.expectEqualStrings("io.DiagnosticsOutputFailed", result.secondary.?.code);
        }
        var entries = tmp.dir.iterate();
        var count: usize = 0;
        while (try entries.next(io)) |entry| {
            try std.testing.expectEqualStrings("score", entry.name);
            try std.testing.expectEqual(std.Io.File.Kind.directory, entry.kind);
            count += 1;
        }
        try std.testing.expectEqual(@as(usize, if (fault == .reserve) 0 else 1), count);
    }
}

test "CLI report atomic publication rejects a competing destination" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try cli.output.Sink.reserve(io, tmp.dir, "race.json", .none);
    defer sink.deinit(io);
    try write(tmp.dir, "race.json", "competitor");
    try std.testing.expectError(error.PathAlreadyExists, sink.commit(io, "ours", .none));
    const content = try read(tmp.dir, "race.json");
    defer a.free(content);
    try std.testing.expectEqualStrings("competitor", content);
}

test "CLI human output failure is captured before report commits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result = try invoke(tmp.dir, &.{ "--diagnostics-json", "report.json", "new", "score" }, .{ .human_output_failure = true });
    try std.testing.expectEqual(@as(u8, 4), result.exit_code);
    try std.testing.expectEqual(@as(usize, 2), result.output_count);
    const report = try read(tmp.dir, "report.json");
    defer a.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"success\": false") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "io.OutputUnavailable") != null);
}

test "CLI current migration fails closed without rewriting or creating recovery" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = try invoke(tmp.dir, &.{ "new", "score" }, .{});
    const root = try tmp.dir.openDir(io, "score", .{});
    defer root.close(io);
    const before = try read(root, "project.toml");
    defer a.free(before);
    try expectCode(try invoke(tmp.dir, &.{ "migrate", "score", "--to", project.source_schema }, .{}), 5, "migration.NoHistoricalPath");
    const after = try read(root, "project.toml");
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    try expectAbsent(root, ".sme-recovery");
    const bad = try std.mem.replaceOwned(u8, a, fixture.skeleton, project.source_schema, "bugu.music.source/v0");
    defer a.free(bad);
    try write(root, "project.toml", bad);
    try expectCode(try invoke(tmp.dir, &.{ "migrate", "score", "--to", project.source_schema }, .{}), 3, "source.UnsupportedSchema");
    const unchanged = try read(root, "project.toml");
    defer a.free(unchanged);
    try std.testing.expectEqualStrings(bad, unchanged);
    try expectAbsent(root, ".sme-recovery");
}

test "CLI raw diagnostics are redacted stable across roots and preserve context" {
    var one = std.testing.tmpDir(.{});
    defer one.cleanup();
    var two = std.testing.tmpDir(.{});
    defer two.cleanup();
    var bytes: [2][65536]u8 = undefined;
    var serialized: [2][]const u8 = undefined;
    for ([_]std.Io.Dir{ one.dir, two.dir }, 0..) |root, index| {
        _ = try invoke(root, &.{ "new", "score" }, .{});
        const score = try root.openDir(io, "score", .{});
        defer score.close(io);
        const bad = try std.mem.concat(a, u8, &.{ "# private /home/alice\n\n", fixture.skeleton, "\n  private_secret = 42\n" });
        defer a.free(bad);
        try write(score, "project.toml", bad);
        const result = try invoke(root, &.{ "validate", "score", "--source-only" }, .{});
        try expectCode(result, 3, "source.UnknownField");
        try expectCode(try invoke(root, &.{ "validate", "score" }, .{}), 3, "source.UnknownField");
        try std.testing.expect(result.project_hash == null);
        serialized[index] = try cli.diagnostics.renderJson(&result, &bytes[index]);
        try std.testing.expect(std.mem.indexOf(u8, serialized[index], "private") == null);
        try std.testing.expect(result.primary.?.context.context.line != null);
    }
    try std.testing.expectEqualStrings(serialized[0], serialized[1]);
}

test "CLI metadata affects canonical hash but never leaks private values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = try invoke(tmp.dir, &.{ "new", "score" }, .{});
    const root = try tmp.dir.openDir(io, "score", .{});
    defer root.close(io);
    const before = try invoke(tmp.dir, &.{ "validate", "score", "--source-only" }, .{});
    const with_metadata = try std.mem.concat(a, u8, &.{ fixture.skeleton, "\n[[author_metadata]]\nid = 'private-key'\noptional = true\nvalue = '/home/alice/secret'\n" });
    defer a.free(with_metadata);
    try write(root, "project.toml", with_metadata);
    const after = try invoke(tmp.dir, &.{ "validate", "score", "--source-only" }, .{});
    try std.testing.expect(!std.mem.eql(u8, &before.project_hash.?, &after.project_hash.?));
    var buffer: [65536]u8 = undefined;
    const json = try cli.diagnostics.renderJson(&after, &buffer);
    try std.testing.expect(std.mem.indexOf(u8, json, "private") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "alice") == null);
}

test "CLI OOM diagnostics require no allocation and new IDs use core authority" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [4096]u8 = undefined;
    var stdout = std.Io.Writer.fixed(&out_buffer);
    var stderr = std.Io.Writer.fixed(&err_buffer);
    const oom = cli.run(failing.allocator(), io, tmp.dir, &.{ "new", "score" }, &stdout, &stderr, .{});
    try expectCode(oom, 6, "internal.OutOfMemory");
    try std.testing.expect(std.mem.indexOf(u8, stderr.buffered(), "OutOfMemory") != null);
    var json_buffer: [4096]u8 = undefined;
    _ = try cli.diagnostics.renderJson(&oom, &json_buffer);
    var long: [256]u8 = @splat('x');
    const invalid = try invoke(tmp.dir, &.{ "new", "score", "--profile", &long }, .{});
    try expectCode(invalid, 2, "cli.InvalidArguments");
    try std.testing.expectEqual(@as(?usize, 3), invalid.primary.?.args.usage.argument_index);
    try expectAbsent(tmp.dir, "score");
}

test "CLI report namespace preflight protects later missing and malformed inputs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try expectCode(try invoke(tmp.dir, &.{ "--diagnostics-json", "bank.json", "inspect", "bank.json" }, .{}), 4, "io.OutputUnavailable");
    try expectAbsent(tmp.dir, "bank.json");
    try expectCode(try invoke(tmp.dir, &.{ "--diagnostics-json", "score.json", "new", "score.json" }, .{}), 4, "io.OutputUnavailable");
    try expectAbsent(tmp.dir, "score.json");
    _ = try invoke(tmp.dir, &.{ "new", "score" }, .{});
    const root = try tmp.dir.openDir(io, "score", .{});
    defer root.close(io);
    const source = try std.mem.concat(a, u8, &.{ fixture.skeleton, "\n[[sounds]]\nid='first'\nsource='audio/first.json'\n[[sounds]]\nid='second'\nsource='audio/second.json'\n" });
    defer a.free(source);
    try write(root, "project.toml", source);
    for ([_][]const u8{ "score/audio/second.json", "score/markers/report.json", "score/profiles/report.json", "score/.sme-recovery/report.json", "SCORE/AUDIO/second.json" }) |report| {
        try expectCode(try invoke(tmp.dir, &.{ "--diagnostics-json", report, "validate", "score", "--source-only" }, .{}), 4, "io.OutputUnavailable");
    }
    try expectCode(try invoke(root, &.{ "--diagnostics-json", "audio/second.json", "validate", ".", "--source-only" }, .{}), 4, "io.OutputUnavailable");
    try expectAbsent(root, "audio/second.json");
    const unchanged = try read(root, "project.toml");
    defer a.free(unchanged);
    try std.testing.expectEqualStrings(source, unchanged);
    for ([_][]const u8{ "score/./audio/second.json", "score/audio/../audio/second.json", "score//audio/second.json" }) |report| {
        try expectCode(try invoke(tmp.dir, &.{ "--diagnostics-json", report, "validate", "score", "--source-only" }, .{}), 2, "cli.InvalidArguments");
    }
    try write(root, "project.toml", "schema='private-unsupported'\ninvalid = ???\n");
    try expectCode(try invoke(tmp.dir, &.{ "--diagnostics-json", "score/audio/second.json", "validate", "score", "--source-only" }, .{}), 4, "io.OutputUnavailable");
    try expectAbsent(root, "audio/second.json");
    try write(root, "project.toml", fixture.skeleton);
    try root.createDir(io, "reports", .default_dir);
    try expectCode(try invoke(tmp.dir, &.{ "--diagnostics-json", "score/reports/result.json", "validate", "score", "--source-only" }, .{}), 0, "author.SourceOnlyValidated");
    try tmp.dir.createDir(io, "nested", .default_dir);
    const nested = try tmp.dir.openDir(io, "nested", .{});
    defer nested.close(io);
    _ = try invoke(nested, &.{ "new", "score" }, .{});
    try expectCode(try invoke(tmp.dir, &.{ "--diagnostics-json", "nested/score/audio/result.json", "validate", "nested/score", "--source-only" }, .{}), 4, "io.OutputUnavailable");
}

test "CLI IDs retain core grammar including leading dash and exact byte bound" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var id: [255]u8 = @splat('x');
    try expectCode(try invoke(tmp.dir, &.{ "new", "score", "--initial-state", "-intro", "--profile", &id }, .{}), 0, "author.SourceProjectCreated");
}

test "CLI exact original-location JSON goldens retain byte columns and redact metadata" {
    const Case = struct { source: []const u8, json: []const u8 };
    for ([_]Case{
        .{ .source = goldens.source_nested, .json = goldens.source_nested_json },
        .{ .source = goldens.metadata_rewritten, .json = goldens.metadata_rewritten_json },
        .{ .source = goldens.source_public_id, .json = goldens.source_public_id_json },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        _ = try invoke(tmp.dir, &.{ "new", "score" }, .{});
        const root = try tmp.dir.openDir(io, "score", .{});
        defer root.close(io);
        try write(root, "project.toml", case.source);
        const result = try invoke(tmp.dir, &.{ "--diagnostics-json", "report.json", "validate", "score", "--source-only" }, .{});
        try std.testing.expectEqual(@as(u8, 3), result.exit_code);
        var buffer: [65536]u8 = undefined;
        try std.testing.expectEqualStrings(case.json, try cli.diagnostics.renderJson(&result, &buffer));
        const report = try read(tmp.dir, "report.json");
        defer a.free(report);
        try std.testing.expectEqualStrings(case.json, report);
        try std.testing.expect(std.mem.indexOf(u8, report, "private") == null);
        try std.testing.expect(std.mem.indexOf(u8, report, "secret") == null);
        try std.testing.expect(std.mem.indexOf(u8, report, "metadata-state") == null);
    }
}

test "CLI human diagnostics expose only known field table numeric identity and rule" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = try invoke(tmp.dir, &.{ "new", "score" }, .{});
    const root = try tmp.dir.openDir(io, "score", .{});
    defer root.close(io);
    try write(root, "project.toml", goldens.source_public_id);
    var stdout: std.Io.Writer.Allocating = .init(a);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();
    const result = cli.run(a, io, tmp.dir, &.{ "validate", "score", "--source-only" }, &stdout.writer, &stderr.writer, .{});
    try expectCode(result, 3, "source.InvalidFieldType");
    const text = stderr.written();
    for ([_][]const u8{ "source.InvalidFieldType", "project.toml:9:3", "table=states", "record=0", "object_id=9178054759725446851", "field=required" }) |needle| try std.testing.expect(std.mem.indexOf(u8, text, needle) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "private") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "alice") == null);
}

test "CLI report option spelling remains a core-valid ID value with or without report" {
    for ([_][]const u8{ "--initial-state", "--profile" }) |flag| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try expectCode(try invoke(tmp.dir, &.{ "new", "plain", flag, "--diagnostics-json" }, .{}), 0, "author.SourceProjectCreated");
        try expectCode(try invoke(tmp.dir, &.{ "--diagnostics-json", "result.json", "new", "reported", flag, "--diagnostics-json" }, .{}), 0, "author.SourceProjectCreated");
        const report = try read(tmp.dir, "result.json");
        defer a.free(report);
        try std.testing.expect(std.mem.indexOf(u8, report, "--diagnostics-json") == null);
        const root = try tmp.dir.openDir(io, "reported", .{});
        defer root.close(io);
        var parsed = try project.read(a, io, root);
        defer parsed.deinit();
        const table: @import("sme-compiler").schema.Table = if (std.mem.eql(u8, flag, "--initial-state")) .states else .platforms;
        try std.testing.expectEqual(@as(?u32, 0), parsed.sourceAST().lookup(table, "--diagnostics-json"));
        // A genuine second report option still makes the prefix ambiguous,
        // including after an ID whose token has the same spelling.
        try expectCode(try invoke(tmp.dir, &.{ "--diagnostics-json", "blocked.json", "new", "blocked", flag, "--diagnostics-json", "--diagnostics-json", "second.json" }, .{}), 2, "cli.InvalidArguments");
        try expectAbsent(tmp.dir, "blocked.json");
        try expectAbsent(tmp.dir, "second.json");
        try expectAbsent(tmp.dir, "blocked");
    }
}
