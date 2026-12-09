//! Dedicated TASK-017 consumer diagnostics regressions. This is not TASK-003's
//! whole-bank qualification root and never builds a bank or invokes media.
const std = @import("std");
const compiler = @import("sme-compiler");
const project = @import("sme-author-project");
const fixture = @import("sme-author-project-fixture");
const a = std.testing.allocator;
const io = std.testing.io;
const roots = "schema='bugu.music.source/v1'\ngeneration=1\ninitial_state='initial'\nprofile='base'\n";
const records = "[[states]]\nid='initial'\n[[platforms]]\nid='base'\n";

fn parserFailure(expected: anyerror, input: []const u8) !compiler.ParseDiagnostic {
    try std.testing.expectError(expected, compiler.parse(a, input));
    var diagnostic: compiler.ParseDiagnostic = .{};
    try std.testing.expectError(expected, compiler.parseDiagnosed(a, input, &diagnostic));
    return diagnostic;
}
fn projectFailure(expected: anyerror, input: []const u8) !project.ProjectDiagnostic {
    try std.testing.expectError(expected, project.parse(a, input));
    var diagnostic: project.ProjectDiagnostic = .{};
    try std.testing.expectError(expected, project.parseDiagnosed(a, input, &diagnostic));
    return diagnostic;
}
fn position(d: *const compiler.ParseDiagnostic, input: []const u8, needle: []const u8, kind: compiler.LocationKind) !void {
    const offset = std.mem.indexOf(u8, input, needle).?;
    const line = 1 + std.mem.count(u8, input[0..offset], "\n");
    const column = offset - (if (std.mem.lastIndexOfScalar(u8, input[0..offset], '\n')) |nl| nl + 1 else 0) + 1;
    try std.testing.expectEqual(offset, d.offset.?);
    try std.testing.expectEqual(line, d.line.?);
    try std.testing.expectEqual(column, d.column.?);
    try std.testing.expectEqual(kind, d.location_kind.?);
}

test "AuthorDiagnostics identical typed results and empty successful sink" {
    var ordinary = try compiler.parse(a, fixture.skeleton);
    defer ordinary.deinit();
    var d: compiler.ParseDiagnostic = .{ .line = 999 };
    var diagnosed = try compiler.parseDiagnosed(a, fixture.skeleton, &d);
    defer diagnosed.deinit();
    try std.testing.expectEqualDeep(ordinary.metadata, diagnosed.metadata);
    try std.testing.expectEqualDeep(ordinary.tables, diagnosed.tables);
    try std.testing.expectEqualDeep(ordinary.authors, diagnosed.authors);
    try std.testing.expect(d.line == null and d.field() == null and d.table == null);
    var pd: project.ProjectDiagnostic = .{ .file_manifest = true };
    var p = try project.parseDiagnosed(a, fixture.canonical, &pd);
    defer p.deinit();
    try std.testing.expectEqualStrings(fixture.canonical, p.canonicalSource());
    try std.testing.expect(pd.context.line == null and !pd.file_manifest);
}

test "AuthorDiagnostics lexical positions preserve raw indentation CRLF and comments" {
    const input = "# private comment\r\n\r\n" ++ roots ++ "  [[states]]\r\n  id='initial'\r\n\tminimum_hold_bars = nope\r\n" ++ "[[platforms]]\nid='base'\n";
    const d = try parserFailure(error.InvalidSource, input);
    try position(&d, input, "minimum_hold_bars", .field);
    try std.testing.expectEqualStrings("minimum_hold_bars", d.field().?);
    try std.testing.expectEqual(compiler.schema.Table.states, d.table.?);
    try std.testing.expectEqual(@as(u32, 0), d.record_index.?);
}

test "AuthorDiagnostics unknown source spellings stay absent but anchors remain real" {
    const root = "# head\n  unknown_secret_path = 2\n" ++ roots ++ records;
    const rd = try parserFailure(error.UnknownField, root);
    try position(&rd, root, "unknown_secret_path", .field);
    try std.testing.expect(rd.field() == null and rd.table == null);
    const table = roots ++ " \t[[private_secret_table]]\n";
    const td = try parserFailure(error.UnknownField, table);
    try position(&td, table, "[[private_secret_table]]", .record);
    try std.testing.expect(td.field() == null and td.table == null);
    const bad_header = roots ++ " [states]\n";
    const hd = try parserFailure(error.InvalidSource, bad_header);
    try position(&hd, bad_header, "[states]", .record);
}

test "AuthorDiagnostics duplicate fields and IDs point to second definitions" {
    const duplicate = roots ++ "[[states]]\nid='initial'\n  id = 'other'\n";
    const fd = try parserFailure(error.DuplicateField, duplicate);
    try position(&fd, duplicate, "id = 'other'", .field);
    try std.testing.expectEqualStrings("id", fd.field().?);
    const collision = roots ++ records ++ "\n [[states]]\n\tid = 'initial'\n";
    const id = try parserFailure(error.IdCollision, collision);
    try position(&id, collision, "id = 'initial'", .field);
    try std.testing.expectEqual(@as(u32, 1), id.record_index.?);
}

test "AuthorDiagnostics missing fields use owner header or document anchor" {
    const input = roots ++ records ++ "\n  [[sounds]]\nid='secret sound'\n";
    const d = try parserFailure(error.MissingField, input);
    try position(&d, input, "[[sounds]]", .record);
    try std.testing.expectEqualStrings("source", d.field().?);
    const missing_id = roots ++ " \t[[states]]\nrequired=true\n";
    const id = try parserFailure(error.MissingField, missing_id);
    try position(&id, missing_id, "[[states]]", .record);
    try std.testing.expectEqualStrings("id", id.field().?);
    const root = try parserFailure(error.MissingField, "\n\n" ++ records);
    try std.testing.expectEqual(@as(usize, 1), root.line.?);
    try std.testing.expectEqual(@as(usize, 1), root.column.?);
    try std.testing.expectEqual(compiler.LocationKind.document, root.location_kind.?);
    try std.testing.expectEqualStrings("schema", root.field().?);
}

test "AuthorDiagnostics type range and references identify the actual referring field" {
    const Cases = struct { line: []const u8, err: anyerror, field: []const u8 };
    for ([_]Cases{
        .{ .line = "required = 1", .err = error.InvalidFieldType, .field = "required" },
        .{ .line = "minimum_hold_bars = 70000", .err = error.FieldOutOfRange, .field = "minimum_hold_bars" },
        .{ .line = "theme = 'private/missing'", .err = error.InvalidReference, .field = "theme" },
    }) |case| {
        const input = try std.mem.concat(a, u8, &.{ roots, "[[states]]\nid='initial'\n  ", case.line, "\n[[platforms]]\nid='base'\n" });
        defer a.free(input);
        const d = try parserFailure(case.err, input);
        try position(&d, input, case.line, .field);
        try std.testing.expectEqualStrings(case.field, d.field().?);
        try std.testing.expectEqual(try compiler.schema.music.hashName("initial"), d.object_id.?);
    }
}

test "AuthorDiagnostics nested keys preserve byte columns and known field paths" {
    const input = roots ++ records ++ "[[tempo_meters]]\nid='λ'\n groups = { private='λ', first = 0, count = 'λ' }\n";
    const d = try parserFailure(error.InvalidFieldType, input);
    try position(&d, input, "count =", .field);
    try std.testing.expectEqualStrings("groups.count", d.field().?);
    const unknown = roots ++ records ++ "[[tempo_meters]]\nid='λ'\ngroups = { first=0, count=1, private_key=0 }\n";
    const ud = try parserFailure(error.UnknownField, unknown);
    try position(&ud, unknown, "private_key", .field);
    try std.testing.expect(ud.field() == null);
    const duplicate = roots ++ records ++ "[[tempo_meters]]\nid='λ'\ngroups = { first=0, count=1, count=2 }\n";
    const dd = try parserFailure(error.DuplicateField, duplicate);
    try position(&dd, duplicate, "count=2", .field);
    try std.testing.expectEqualStrings("groups.count", dd.field().?);
    const missing = roots ++ records ++ "[[tempo_meters]]\nid='λ'\ngroups = { first=0 }\n";
    const md = try parserFailure(error.MissingField, missing);
    try position(&md, missing, "groups =", .field);
    try std.testing.expectEqualStrings("groups.count", md.field().?);
}

test "AuthorDiagnostics root schema generation and capabilities retain original tags" {
    const Cases = struct { text: []const u8, err: anyerror, field: []const u8 };
    for ([_]Cases{
        .{ .text = "schema='bugu.music.source/v0'\n", .err = error.InvalidBankVersion, .field = "schema" },
        .{ .text = "schema=1\n", .err = error.InvalidFieldType, .field = "schema" },
        .{ .text = "schema='bugu.music.source/v1'\ngeneration=0\n", .err = error.InvalidGeneration, .field = "generation" },
        .{ .text = "schema='bugu.music.source/v1'\ngeneration=1\nrequired_capabilities=['private']\n", .err = error.UnsupportedCapability, .field = "required_capabilities" },
        .{ .text = "schema='bugu.music.source/v1'\ngeneration=1\nrequired_capabilities=[]\n", .err = error.InvalidCapabilityDeclaration, .field = "required_capabilities" },
    }) |case| {
        const d = try parserFailure(case.err, case.text);
        try position(&d, case.text, case.field, .field);
        try std.testing.expectEqualStrings(case.field, d.field().?);
    }
}

test "AuthorDiagnostics same first failure across lexical identity and schema table order" {
    // Sounds lower before states even though this bad state field comes first.
    const semantic = roots ++ "[[states]]\nid='initial'\nrequired=1\n[[platforms]]\nid='base'\n[[sounds]]\nid='sound'\n";
    const d = try parserFailure(error.MissingField, semantic);
    try std.testing.expectEqual(compiler.schema.Table.sounds, d.table.?);
    try std.testing.expectEqualStrings("source", d.field().?);
    // The complete identity pass precedes root references and table semantics.
    const identity = roots ++ records ++ "[[sounds]]\nsource='audio/missing.wav'\n";
    const id = try parserFailure(error.MissingField, identity);
    try std.testing.expectEqualStrings("id", id.field().?);
    const lexical = semantic ++ "broken = ???\n";
    const ld = try parserFailure(error.InvalidSource, lexical);
    try position(&ld, lexical, "broken", .field);
}

test "AuthorDiagnostics bounded unknown labels preflight controls depth and source size" {
    const long = try a.alloc(u8, 4096);
    defer a.free(long);
    @memset(long, 'p');
    const input = try std.mem.concat(a, u8, &.{ long, "=1\n", roots, records });
    defer a.free(input);
    const d = try parserFailure(error.UnknownField, input);
    try std.testing.expect(d.field() == null);
    try std.testing.expectEqual(@as(usize, 1), d.column.?);
    const control = "# harmless\n# private\x7f\n" ++ roots ++ records;
    const cd = try parserFailure(error.InvalidSource, control);
    try position(&cd, control, "\x7f", .token);
    const utf8 = try parserFailure(error.InvalidUtf8, "\xff");
    try std.testing.expectEqual(compiler.LocationKind.document, utf8.location_kind.?);
    const too_large = try a.alloc(u8, compiler.source_byte_limit + 1);
    defer a.free(too_large);
    @memset(too_large, ' ');
    _ = try parserFailure(error.ResourceLimitExceeded, too_large);
    const nested = roots ++ "bad=[[[[[[[[[[[[[[[[[[0]]]]]]]]]]]]]]]]]]\n";
    _ = try parserFailure(error.ResourceLimitExceeded, nested);
}

test "AuthorDiagnostics project runtime maps original lines across interleaved metadata" {
    const input = "# header\r\n\r\n  schema='bugu.music.source/v1'\r\n generation=1\r\n initial_state='initial'\r\n profile='base'\r\n" ++
        " [[author_metadata]]\r\n id='private'\r\n optional=true\r\n value='private'\r\n\r\n" ++
        "\t[[states]]\r\n id='initial'\r\n  required=1\r\n[[platforms]]\r\nid='base'\r\n";
    const d = try projectFailure(error.InvalidFieldType, input);
    try position(&d.context, input, "required=1", .field);
    try std.testing.expect(!d.author_metadata and d.file_manifest and !d.synthetic);
    try std.testing.expectEqualStrings("required", d.context.field().?);
    const missing = "# comment\n\n[[states]]\nid='initial'\n";
    const md = try projectFailure(error.MissingField, missing);
    try std.testing.expectEqual(@as(usize, 1), md.context.line.?);
    try std.testing.expectEqual(compiler.LocationKind.document, md.context.location_kind.?);
}

test "AuthorDiagnostics author metadata direct optional failures keep exact owner" {
    const Cases = struct { text: []const u8, err: anyerror, needle: []const u8, kind: compiler.LocationKind };
    for ([_]Cases{
        .{ .text = " [[author_metadata]]\n id='secret'\n optional=false\n value='private'\n", .err = error.RequiredAuthorMetadata, .needle = "optional=false", .kind = .field },
        .{ .text = " [[author_metadata]]\n id='secret'\n optional=1\n value='private'\n", .err = error.InvalidAuthorMetadata, .needle = "optional=1", .kind = .field },
        .{ .text = " [[author_metadata]]\n id='secret'\n optional=true\n optional = true\n value='private'\n", .err = error.DuplicateField, .needle = "optional = true", .kind = .field },
        .{ .text = " [[author_metadata]]\n id='secret'\n value='private'\n", .err = error.InvalidAuthorMetadata, .needle = "[[author_metadata]]", .kind = .record },
        .{ .text = " [[author_metadata]]\n id='secret'\n value='private'\n[[states]]\nid='next'\n", .err = error.InvalidAuthorMetadata, .needle = "[[author_metadata]]", .kind = .record },
    }) |case| {
        const input = try std.mem.concat(a, u8, &.{ "# header\n\n", roots, records, case.text });
        defer a.free(input);
        const d = try projectFailure(case.err, input);
        try position(&d.context, input, case.needle, case.kind);
        try std.testing.expectEqualStrings("optional", d.context.field().?);
        try std.testing.expect(d.author_metadata and d.file_manifest and !d.synthetic);
        try std.testing.expectEqual(@as(u32, 0), d.context.record_index.?);
    }
}

test "AuthorDiagnostics rewritten metadata values and synthetic roots never leak" {
    const Cases = struct { text: []const u8, err: anyerror, needle: []const u8, field: ?[]const u8 };
    for ([_]Cases{
        .{ .text = "  value = 17\n", .err = error.InvalidFieldType, .needle = "value = 17", .field = "value" },
        .{ .text = "  value   =   \"bad\\q\"\n", .err = error.InvalidSource, .needle = "value   =", .field = "value" },
        .{ .text = "  value = 'λ'\n  private_key=1\n", .err = error.UnknownField, .needle = "private_key", .field = null },
    }) |case| {
        const input = try std.mem.concat(a, u8, &.{ roots, records, "\n# ignored\n  [[author_metadata]]\n  id='private'\n  optional=true\n", case.text });
        defer a.free(input);
        const d = try projectFailure(case.err, input);
        try position(&d.context, input, case.needle, .field);
        if (case.field) |field| try std.testing.expectEqualStrings(field, d.context.field().?) else try std.testing.expect(d.context.field() == null);
        try std.testing.expect(d.author_metadata and !d.synthetic and d.context.table == null and d.context.object_id == null);
    }
    var d: project.ProjectDiagnostic = .{};
    var valid = try project.parseDiagnosed(a, roots ++ records ++ "[[author_metadata]]\nid='empty'\noptional=true\nvalue=''\n[[author_metadata]]\nid='escaped'\noptional=true\nvalue=\"\\t\\\"λ\"\n", &d);
    defer valid.deinit();
    try std.testing.expectEqualStrings("", valid.metadata()[0].value);
    try std.testing.expect(d.context.line == null and !d.author_metadata and !d.synthetic);
}

test "AuthorDiagnostics actual source file failure owns numeric identity after read buffer release" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDir(io, "audio", .default_dir);
    try temporary.dir.createDir(io, "markers", .default_dir);
    try temporary.dir.writeFile(io, .{ .sub_path = project.manifest_name, .data = fixture.canonical });
    var d: project.ProjectDiagnostic = .{};
    try std.testing.expectError(error.MissingSourceFile, project.readDiagnosed(a, io, temporary.dir, &d));
    try std.testing.expectEqual(compiler.schema.Table.sounds, d.context.table.?);
    try std.testing.expectEqual(@as(u32, 0), d.context.record_index.?);
    try std.testing.expect(d.context.object_id != null and d.context.line == null and d.context.column == null);
    try std.testing.expectEqualStrings("source", d.context.field().?);
    // A later layout failure must not inherit the earlier musical attribution.
    var empty = std.testing.tmpDir(.{});
    defer empty.cleanup();
    try std.testing.expectError(error.MissingProjectDirectory, project.readDiagnosed(a, io, empty.dir, &d));
    try std.testing.expect(!d.file_manifest and d.context.table == null and d.context.field() == null);
}

test "AuthorDiagnostics OOM failure attribution is allocation free and lifetime owned" {
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var d: compiler.ParseDiagnostic = .{};
    try std.testing.expectError(error.OutOfMemory, compiler.parseDiagnosed(failing.allocator(), roots ++ records, &d));
    try std.testing.expectEqual(compiler.LocationKind.document, d.location_kind.?);
    var pd: project.ProjectDiagnostic = .{};
    var failing_project = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, project.parseDiagnosed(failing_project.allocator(), roots ++ records, &pd));
    try std.testing.expectEqual(compiler.LocationKind.document, pd.context.location_kind.?);
    const input = try a.dupe(u8, roots ++ "[[states]]\nid='initial'\nrequired=1\n[[platforms]]\nid='base'\n");
    var survived = try parserFailure(error.InvalidFieldType, input);
    @memset(input, 0xa5);
    a.free(input);
    try std.testing.expectEqualStrings("required", survived.field().?);
    survived.setField(&([_]u8{'x'} ** 257));
    try std.testing.expect(survived.field() == null);
}

test "AuthorDiagnostics metadata missing field record anchor and repeated field raw locations" {
    const input = roots ++ records ++ "\n[[author_metadata]]\nid='first'\noptional=true\nvalue='valid'\n\n  [[author_metadata]]\n id='second'\n optional=true\n";
    const d = try projectFailure(error.MissingField, input);
    try position(&d.context, input, "[[author_metadata]]\n id='second'", .record);
    try std.testing.expect(d.author_metadata);
    try std.testing.expectEqual(@as(u32, 1), d.context.record_index.?);
    try std.testing.expectEqualStrings("value", d.context.field().?);
    const repeated = roots ++ "[[states]]\nid='initial'\nrequired=true\n[[platforms]]\nid='base'\n[[states]]\nid='other'\n  required = 1\n";
    const rd = try projectFailure(error.InvalidFieldType, repeated);
    try position(&rd.context, repeated, "required = 1", .field);
    try std.testing.expectEqual(@as(u32, 1), rd.context.record_index.?);
}

test "AuthorDiagnostics metadata record and source field resource bounds retain actual anchors" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.appendSlice(a, roots ++ records);
    for (0..project.metadata_record_limit) |index| {
        const entry = try std.fmt.allocPrint(a, "[[author_metadata]]\nid='m{d}'\noptional=true\nvalue=''\n", .{index});
        defer a.free(entry);
        try text.appendSlice(a, entry);
    }
    try text.appendSlice(a, " [[author_metadata]] # crosses bound\n");
    const md = try projectFailure(error.ResourceLimitExceeded, text.items);
    try position(&md.context, text.items, "[[author_metadata]] # crosses bound", .record);
    try std.testing.expectEqual(@as(u32, project.metadata_record_limit), md.context.record_index.?);
    text.clearRetainingCapacity();
    try text.appendSlice(a, roots ++ "[[states]]\nid='initial'\n");
    for (0..compiler.maximum_record_fields - 1) |index| {
        const entry = try std.fmt.allocPrint(a, "unknown{d}=0\n", .{index});
        defer a.free(entry);
        try text.appendSlice(a, entry);
    }
    try text.appendSlice(a, "overflow=0\n");
    const fd = try parserFailure(error.ResourceLimitExceeded, text.items);
    try position(&fd, text.items, "overflow", .field);
    try std.testing.expect(fd.field() == null);
}

fn allocationExercise(allocator: std.mem.Allocator) !void {
    var d: project.ProjectDiagnostic = .{};
    var value = try project.parseDiagnosed(allocator, roots ++ records ++ "[[author_metadata]]\nid='vendor'\noptional=true\nvalue='text'\n", &d);
    defer value.deinit();
    try std.testing.expectEqual(@as(usize, 1), value.metadata().len);
    try std.testing.expect(d.context.line == null and d.context.field() == null);
}
test "AuthorDiagnostics all project allocation failures clean ownership without formatting" {
    try std.testing.checkAllAllocationFailures(a, allocationExercise, .{});
}
