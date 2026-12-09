const std = @import("std");
const compiler = @import("sme-compiler");
const bank = @import("sme-bank");
const fixture = @import("sme-bank-fixture");
const a = std.testing.allocator;
const root =
    \\schema = "bugu.music.source/v1"
    \\generation = 7
    \\initial_state = "idle"
    \\profile = "base"
    \\
;
const minimal_source = root ++
    \\[[states]]
    \\id = "idle"
    \\[[platforms]]
    \\id = "base"
    \\
;
const fixture_request_source = minimal_source ++
    \\[[segments]]
    \\id="resident-segment"
    \\storage="resident"
    \\[[segments]]
    \\id="stream-segment"
    \\storage="streaming"
    \\
;
fn withSuffix(suffix: []const u8) ![]u8 {
    return std.mem.concat(a, u8, &.{ minimal_source, suffix });
}
fn parseError(expected: anyerror, text: []const u8) !void {
    try std.testing.expectError(expected, compiler.parse(a, text));
}

test "strict versioned source owns typed records and interned author IDs" {
    var ast = try compiler.parse(a, minimal_source);
    defer ast.deinit();
    try std.testing.expectEqual(@as(u64, 7), ast.metadata.generation);
    try std.testing.expectEqual(@as(u32, 0), ast.lookup(.states, "idle").?);
    try std.testing.expectEqual(bank.schema.music.hashName("idle") catch unreachable, ast.tables.states[0].key.id);
    try std.testing.expectEqualStrings("idle", try bank.string(ast.tables, ast.tables.states[0].key.name));
    try std.testing.expect(ast.tables.blob.len == 0);
}

test "TOML comments CRLF escaped Unicode numeric separators and typed symbolic references" {
    const text = root ++
        \\# Forward references are resolved after all records are read.
        \\[[states]]
        \\id = "idle"
        \\theme = "theme"
        \\selector = "selector"
        \\required = false
        \\minimum_hold_bars = 1_234
        \\[[platforms]]
        \\id = 'base'
        \\resident_limit_bytes = 16_777_216
        \\[[themes]]
        \\id = "theme"
        \\initial_segment = "s\u0065gment"
        \\[[segments]]
        \\id = "segment"
        \\theme = "theme"
        \\tempo = "tempo"
        \\layers = {first=0, count=1} # real inline table
        \\[[tempos]]
        \\id = "tempo"
        \\[[selectors]]
        \\id = "selector"
        \\kind = "weighted_random"
        \\[[parameters]]
        \\id = "intensity"
        \\minimum = -1.0e+0
        \\maximum = +2.5
        \\initial = 0
        \\[[sounds]]
        \\id = "stem"
        \\source = 'audio/#stem.wav'
        \\channels = 2
        \\layout = "stereo"
        \\[[codecs]]
        \\id = "codec"
        \\channel_mapping = [0,1,2,3,4,5,6,7,]
        \\[[strings]]
        \\id = "emoji"
        \\value = "\U0001F3B5"
        \\[[beat_groups]]
        \\id = "compound"
        \\value = 3
        \\
    ;
    const crlf = try std.mem.replaceOwned(u8, a, text, "\n", "\r\n");
    defer a.free(crlf);
    var ast = try compiler.parse(a, crlf);
    defer ast.deinit();
    try std.testing.expectEqual(@as(u8, 0), ast.tables.states[0].required);
    try std.testing.expectEqual(@as(u16, 1234), ast.tables.states[0].minimum_hold_bars);
    try std.testing.expectEqual(@as(f32, -1), ast.tables.parameters[0].minimum);
    try std.testing.expectEqual(@as(f32, 2.5), ast.tables.parameters[0].maximum);
    try std.testing.expectEqual(bank.schema.SelectorKind.weighted_random, ast.tables.selectors[0].kind);
    try std.testing.expectEqualStrings("audio/#stem.wav", ast.sound_sources[0].path);
    try std.testing.expectEqual(@as(u8, 3), ast.tables.beat_groups[0]);
    try std.testing.expectEqual(@as(u32, 1), ast.tables.segments[0].layers.count);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, &ast.tables.codecs[0].channel_mapping);
}

test "root marker required fields versions unknown fields and duplicates fail closed" {
    try parseError(error.MissingField, "generation=1\n");
    try parseError(error.InvalidBankVersion, "schema='bugu.music.source/v2'\n");
    try parseError(error.InvalidFieldType, "schema=1\n");
    try parseError(error.UnknownField, "schema='bugu.music.source/v1'\nunsupported=3\n");
    try parseError(error.DuplicateField, "schema='bugu.music.source/v1'\nschema='bugu.music.source/v1'\n");
    try parseError(error.MissingField, root ++ "[[states]]\n");
    try parseError(error.InvalidGeneration, "schema='bugu.music.source/v1'\ngeneration=0\n");
    try parseError(error.FieldOutOfRange, "schema='bugu.music.source/v1'\ngeneration=-1\n");
}

test "unsupported TOML constructs and trailing content are never ignored" {
    const invalid = [_][]const u8{
        "schema.value='x'\n",       "[project]\n",            "[[states]] junk\n",   "schema='x' junk\n",
        "schema='''x'''\n",         "schema=\"\"\"x\"\"\"\n", "schema=2026-10-09\n", "schema=0x01\n",
        "schema=01\n",              "schema=+\n",             "schema=.5\n",         "schema=1.\n",
        "schema=1e\n",              "schema=1__2\n",          "schema=_1\n",         "schema=1_\n",
        "schema=1_e2\n",            "schema=[\n'v1']\n",      "schema=nan\n",        "schema=inf\n",
        "schema={a=1,}\n",          "schema={a.b=1}\n",       "schema=\"\\q\"\n",    "schema=\"\\uD800\"\n",
        "schema=\"\\U00110000\"\n", "schema=\"\\uZZZZ\"\n",   "schema=\"unclosed\n", "schema=1\r2\n",
    };
    for (invalid) |text| try parseError(error.InvalidSource, text);
    try parseError(error.UnknownField, "[[imaginary_table]]\n");
    try parseError(error.UnknownField, "[[blob]]\n");
    try parseError(error.UnknownField, "[[string_data]]\n");
}

test "sparse author records reject unknown duplicate missing and nested fields" {
    const cases = [_]struct { suffix: []const u8, expected: anyerror }{
        .{ .suffix = "bogus=1\n", .expected = error.UnknownField },
        .{ .suffix = "id='again'\n", .expected = error.DuplicateField },
        .{ .suffix = "[[sounds]]\nid='stem'\n", .expected = error.MissingField },
        .{ .suffix = "[[segments]]\nid='segment'\nlayers={first=0,count=1,typo=0}\n", .expected = error.UnknownField },
        .{ .suffix = "[[segments]]\nid='segment'\nlayers={first=0}\n", .expected = error.MissingField },
        .{ .suffix = "[[segments]]\nid='segment'\nlayers={first=0,count=1,count=2}\n", .expected = error.DuplicateField },
        .{ .suffix = "key={id=1,name=0}\n", .expected = error.UnknownField },
        .{ .suffix = "[[states]]\nid='idle'\n", .expected = error.IdCollision },
        .{ .suffix = "[[states]]\nid=''\n", .expected = error.InvalidSource },
    };
    for (cases) |case| {
        const text = try withSuffix(case.suffix);
        defer a.free(text);
        try parseError(case.expected, text);
    }
}

test "typed schema rejects wrong types integer overflow enum errors and invalid named references" {
    const cases = [_]struct { suffix: []const u8, expected: anyerror }{
        .{ .suffix = "max_logic_stack='64'\n", .expected = error.InvalidFieldType },
        .{ .suffix = "max_logic_stack=65536\n", .expected = error.FieldOutOfRange },
        .{ .suffix = "max_logic_stack=-1\n", .expected = error.FieldOutOfRange },
        .{ .suffix = "max_logic_stack=1.0\n", .expected = error.InvalidFieldType },
        .{ .suffix = "[[states]]\nid='other'\ntheme=0\n", .expected = error.InvalidFieldType },
        .{ .suffix = "[[states]]\nid='other'\ntheme='missing'\n", .expected = error.InvalidReference },
        .{ .suffix = "[[states]]\nid='other'\nrequired=1\n", .expected = error.InvalidFieldType },
        .{ .suffix = "[[selectors]]\nid='select'\nkind='unknown'\n", .expected = error.InvalidFieldType },
        .{ .suffix = "[[parameters]]\nid='p'\nminimum=1e99\n", .expected = error.FieldOutOfRange },
        .{ .suffix = "[[codecs]]\nid='c'\nchannel_mapping=[0,1]\n", .expected = error.FieldOutOfRange },
        .{ .suffix = "profile_hash='deadbeef'\n", .expected = error.FieldOutOfRange },
        .{ .suffix = "[[instructions]]\nid='op'\nop='push_bool'\nreference='idle'\n", .expected = error.InvalidFieldType },
    };
    for (cases) |case| {
        const text = try withSuffix(case.suffix);
        defer a.free(text);
        try parseError(case.expected, text);
    }
}

test "capability declarations reject unknown overlapping and repeated entries" {
    const tails = "[[states]]\nid='idle'\n[[platforms]]\nid='base'\n";
    try parseError(error.UnsupportedCapability, root ++ "required_capabilities=['core','future']\n" ++ tails);
    try parseError(error.DuplicateField, root ++ "required_capabilities=['core','core']\n" ++ tails);
    try parseError(error.InvalidCapabilityDeclaration, root ++ "required_capabilities=[]\n" ++ tails);
    try parseError(error.InvalidCapabilityDeclaration, root ++ "optional_capabilities=['core']\n" ++ tails);
    var ast = try compiler.parse(a, root ++ "required_capabilities=['core']\noptional_capabilities=['tempo']\n" ++ tails);
    defer ast.deinit();
    try std.testing.expectEqual(bank.schema.bit(.core), ast.metadata.required_capabilities);
}

test "logic references resolve against the opcode specific author domain" {
    const text = try withSuffix("[[parameters]]\nid='p'\n[[contexts]]\nid='c'\n[[instructions]]\nid='state'\nop='load_state'\nreference='idle'\n[[instructions]]\nid='parameter'\nreference='p'\nop='load_parameter'\n[[instructions]]\nid='context'\nop='load_context'\nreference='c'\n");
    defer a.free(text);
    var ast = try compiler.parse(a, text);
    defer ast.deinit();
    for (ast.tables.instructions) |instruction| try std.testing.expectEqual(@as(u32, 0), instruction.reference);
}

var callback_calls: usize = 0;
// Deliberately TEST-ONLY: consumes a checked-in prevalidated fixture. This does
// not import the source audio or qualify the production TASK-010 media pipeline.
fn fixtureOnlyMediaProvider(allocator: std.mem.Allocator, ast: *const compiler.SourceAST) compiler.CompileError!compiler.OwnedIR {
    callback_calls += 1;
    var f = fixture.create(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSource,
    };
    defer f.deinit();
    var owned = try compiler.OwnedIR.clone(allocator, f.ir);
    owned.ir.metadata.generation = ast.metadata.generation;
    errdefer owned.deinit();
    try fixtureOnlyStorageReports(&owned);
    return owned;
}
fn failedMediaProvider(_: std.mem.Allocator, _: *const compiler.SourceAST) compiler.CompileError!compiler.OwnedIR {
    callback_calls += 1;
    return error.AudioQualityGateFailed;
}
fn invalidFixtureOnlyProvider(allocator: std.mem.Allocator, ast: *const compiler.SourceAST) compiler.CompileError!compiler.OwnedIR {
    var owned = try fixtureOnlyMediaProvider(allocator, ast);
    owned.ir.metadata.generation = 0;
    return owned;
}
fn incrementGeneration(owned: *compiler.OwnedIR, _: *const compiler.SourceAST) compiler.CompileError!void {
    owned.ir.metadata.generation += 1;
}
fn rejectState(_: std.mem.Allocator, _: *const compiler.SourceAST, _: *const bank.schema.ValidatedIR) compiler.CompileError!void {
    return error.InvalidState;
}

test "production source build refuses missing required media provider before every other callback" {
    callback_calls = 0;
    var registry: compiler.Registry = .{};
    try registry.registerPass(.tempo, incrementGeneration);
    try registry.registerValidator(.states, rejectState);
    try std.testing.expectError(error.MissingRequiredPass, registry.buildSource(a, fixture_request_source));
    try std.testing.expectEqual(@as(usize, 0), callback_calls);
    try registry.registerMediaProvider(fixtureOnlyMediaProvider);
    registry.requirePass(.logic);
    try std.testing.expectError(error.MissingRequiredPass, registry.buildSource(a, fixture_request_source));
    try std.testing.expectEqual(@as(usize, 0), callback_calls);
}

test "typed registry rejects duplicate providers passes and table validators" {
    var registry: compiler.Registry = .{};
    try registry.registerMediaProvider(fixtureOnlyMediaProvider);
    try std.testing.expectError(error.DuplicatePass, registry.registerMediaProvider(failedMediaProvider));
    try registry.registerPass(.tempo, incrementGeneration);
    try std.testing.expectError(error.DuplicatePass, registry.registerPass(.tempo, incrementGeneration));
    try registry.registerValidator(.states, rejectState);
    try std.testing.expectError(error.DuplicatePass, registry.registerValidator(.states, rejectState));
}

test "fixture-only typed provider follows AST to owned IR to validator to deterministic binary" {
    var registry: compiler.Registry = .{};
    try registry.registerMediaProvider(fixtureOnlyMediaProvider);
    try registry.registerPass(.tempo, incrementGeneration);
    registry.requirePass(.tempo);
    try registerFixtureOnlyCheckingPasses(&registry);
    var first = try registry.buildSource(a, fixture_request_source);
    defer first.deinit();
    var second = try registry.buildSource(a, fixture_request_source);
    defer second.deinit();
    try std.testing.expectEqualSlices(u8, first.bytes, second.bytes);
    var loaded = try bank.MusicBank.load(a, first.bytes);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u64, 8), loaded.metadata.generation);
    try std.testing.expectEqualSlices(u8, &loaded.content_hash, &first.report.content_hash);
    try std.testing.expectEqual(first.bytes.len, first.report.bank_bytes);
    try std.testing.expectEqual(@as(u32, 2), first.report.counts[@intFromEnum(bank.schema.Table.sounds)]);
    try registry.registerValidator(.states, rejectState);
    try std.testing.expectError(error.InvalidState, registry.buildSource(a, fixture_request_source));
}

test "media errors and invalid returned IR abort compilation and release owned memory" {
    var registry: compiler.Registry = .{};
    try registry.registerMediaProvider(failedMediaProvider);
    try registerFixtureOnlyCheckingPasses(&registry);
    try std.testing.expectError(error.AudioQualityGateFailed, registry.buildSource(a, fixture_request_source));
    registry = .{};
    try registry.registerMediaProvider(invalidFixtureOnlyProvider);
    try registerFixtureOnlyCheckingPasses(&registry);
    try std.testing.expectError(error.InvalidGeneration, registry.buildSource(a, fixture_request_source));
}

test "source parsing allocation failures clean up every partial AST" {
    try std.testing.checkAllAllocationFailures(a, allocationTest, .{});
}
fn allocationTest(allocator: std.mem.Allocator) !void {
    var ast = try compiler.parse(allocator, minimal_source);
    defer ast.deinit();
}

const writeFixtureSource = fixture.writeFixtureSource;

test "every v1 table and authored schema field lowers losslessly to typed AST" {
    var f = try fixture.create(a);
    defer f.deinit();
    var writer: std.Io.Writer.Allocating = .init(a);
    defer writer.deinit();
    try writeFixtureSource(&writer.writer, f.ir);
    var ast = try compiler.parse(a, writer.written());
    defer ast.deinit();
    inline for (std.meta.fields(bank.schema.Tables)) |table| {
        if (comptime !std.mem.eql(u8, table.name, "blob")) try std.testing.expectEqualDeep(@field(f.ir.tables, table.name), @field(ast.tables, table.name));
    }
    try std.testing.expectEqualDeep(f.ir.metadata, ast.metadata);
    try std.testing.expectEqual(@as(usize, 2), ast.sound_sources.len);
}

test "all-table fixture-only source pipeline keeps source fields and obtains media from explicit provider" {
    var f = try fixture.create(a);
    defer f.deinit();
    var writer: std.Io.Writer.Allocating = .init(a);
    defer writer.deinit();
    try writeFixtureSource(&writer.writer, f.ir);
    var registry: compiler.Registry = .{};
    try registry.registerMediaProvider(authoredFixtureOnlyProvider);
    try registerFixtureOnlyCheckingPasses(&registry);
    var built = try registry.buildSource(a, writer.written());
    defer built.deinit();
    const expected = try bank.build(a, f.ir);
    defer a.free(expected);
    try std.testing.expectEqualSlices(u8, expected, built.bytes);
}
fn authoredFixtureOnlyProvider(allocator: std.mem.Allocator, ast: *const compiler.SourceAST) compiler.CompileError!compiler.OwnedIR {
    var owned = try compiler.OwnedIR.clone(allocator, .{ .metadata = ast.metadata, .tables = ast.tables });
    errdefer owned.deinit();
    // TEST-ONLY checked-in PCM/Opus bytes. The production registry never installs
    // this provider; a real TASK-010 provider must read/import the declared paths.
    const blob = try owned.arena.allocator().alloc(u8, fixture.pcm.len + fixture.opus.len);
    @memcpy(blob[0..fixture.pcm.len], fixture.pcm);
    @memcpy(blob[fixture.pcm.len..], fixture.opus);
    owned.ir.tables.blob = blob;
    try fixtureOnlyStorageReports(&owned);
    return owned;
}

test "explicit duplicate strings retain author indices while automatic key strings are interned" {
    const text = try withSuffix("[[strings]]\nid='one'\nvalue='same'\n[[strings]]\nid='two'\nvalue='same'\n");
    defer a.free(text);
    var ast = try compiler.parse(a, text);
    defer ast.deinit();
    try std.testing.expectEqual(@as(u32, 1), ast.lookup(.strings, "two").?);
    try std.testing.expectEqualStrings("same", try bank.string(ast.tables, 1));
}

test "parser rejects invalid TOML control bytes and separated array-table brackets" {
    try parseError(error.InvalidSource, "#\x01\n");
    try parseError(error.InvalidSource, "#\x7f\n");
    try parseError(error.InvalidSource, "#bare CR\r");
    try parseError(error.InvalidSource, "[ [states]]\n");
    try parseError(error.InvalidSource, "[[states] ]\n");
    try parseError(error.InvalidUtf8, "#\xff\n");
}

fn registerFixtureOnlyCheckingPasses(registry: *compiler.Registry) !void {
    inline for (std.meta.fields(compiler.Pass)) |pass| {
        if (registry.passes[pass.value] == null) try registry.registerPass(@enumFromInt(pass.value), fixtureOnlyCheckingPass);
    }
}
// TEST-ONLY prevalidated products: this checks real bank constraints. It does
// not implement any later owner's tempo/logic/selection/compiler algorithms.
fn fixtureOnlyCheckingPass(owned: *compiler.OwnedIR, _: *const compiler.SourceAST) compiler.CompileError!void {
    try bank.validateIR(owned.arena.allocator(), owned.ir);
}

test "every required source capability enforces its compiler pass before media callback" {
    var ast = try compiler.parse(a, minimal_source);
    defer ast.deinit();
    inline for (std.meta.fields(compiler.Pass)) |missing| {
        var registry: compiler.Registry = .{};
        // Preserve capability-driven coverage for default required passes.
        // Later opt-in passes are checked through the explicit requirement path.
        if (ast.metadata.required_capabilities & bank.schema.bit(compiler.capabilityForPass(@enumFromInt(missing.value))) == 0)
            registry.requirePass(@enumFromInt(missing.value));
        try registry.registerMediaProvider(fixtureOnlyMediaProvider);
        inline for (std.meta.fields(compiler.Pass)) |other| {
            if (comptime other.value != missing.value) try registry.registerPass(@enumFromInt(other.value), fixtureOnlyCheckingPass);
        }
        callback_calls = 0;
        try std.testing.expectError(error.MissingRequiredPass, registry.compileAST(a, &ast));
        try std.testing.expectEqual(@as(usize, 0), callback_calls);
    }
}

fn stopAfterPassAdmission(_: std.mem.Allocator, _: *const compiler.SourceAST) compiler.CompileError!compiler.OwnedIR {
    callback_calls += 1;
    return error.InvalidRecord;
}
test "unrequired optional bus graph and policy passes do not block media admission" {
    var ast = try compiler.parse(a, minimal_source);
    defer ast.deinit();
    var registry: compiler.Registry = .{};
    try registry.registerMediaProvider(stopAfterPassAdmission);
    inline for (std.meta.fields(compiler.Pass)) |pass| {
        if (ast.metadata.required_capabilities & bank.schema.bit(compiler.capabilityForPass(@enumFromInt(pass.value))) != 0)
            try registry.registerPass(@enumFromInt(pass.value), fixtureOnlyCheckingPass);
    }
    callback_calls = 0;
    try std.testing.expectError(error.InvalidRecord, registry.compileAST(a, &ast));
    try std.testing.expectEqual(@as(usize, 1), callback_calls);
}

test "checked-in full source project stays byte-equivalent to checked-in IR golden" {
    var ast = try compiler.parse(a, fixture.source_project);
    defer ast.deinit();
    var registry: compiler.Registry = .{};
    try std.testing.expectError(error.MissingRequiredPass, registry.compileAST(a, &ast));
    try registry.registerMediaProvider(authoredFixtureOnlyProvider);
    try std.testing.expectError(error.MissingRequiredPass, registry.compileAST(a, &ast));
    try registerFixtureOnlyCheckingPasses(&registry);
    var built = try registry.buildSource(a, fixture.source_project);
    defer built.deinit();
    var f = try fixture.create(a);
    defer f.deinit();
    const expected = try bank.build(a, f.ir);
    defer a.free(expected);
    try std.testing.expectEqualSlices(u8, expected, built.bytes);
    try std.testing.expect(std.mem.indexOf(u8, built.bytes, "silence-mono-48k.f32le") == null);
}

test "source input size and recursive value depth are bounded before compilation" {
    const excessive = try a.alloc(u8, compiler.source_byte_limit + 1);
    defer a.free(excessive);
    @memset(excessive, ' ');
    try parseError(error.ResourceLimitExceeded, excessive);
    try parseError(error.ResourceLimitExceeded, "schema=[[[[[[[[[[[[[[[[[[[['v1']]]]]]]]]]]]]]]]]]]]\n");
}

test "fixture-only compiler pipeline cleans up allocation failures after every ownership boundary" {
    try std.testing.checkAllAllocationFailures(a, pipelineAllocationTest, .{});
}
fn pipelineAllocationTest(allocator: std.mem.Allocator) !void {
    var registry: compiler.Registry = .{};
    try registry.registerMediaProvider(fixtureOnlyMediaProvider);
    try registerFixtureOnlyCheckingPasses(&registry);
    var result = try registry.buildSource(allocator, fixture_request_source);
    defer result.deinit();
}
test "populated domain tables cannot evade mandatory passes by downgrading capabilities" {
    const text = try std.mem.concat(a, u8, &.{ "required_capabilities=['core','streaming']\n", fixture.source_project });
    defer a.free(text);
    var registry: compiler.Registry = .{};
    try registry.registerMediaProvider(authoredFixtureOnlyProvider);
    try std.testing.expectError(error.InvalidCapabilityDeclaration, registry.buildSource(a, text));
}

// TEST-ONLY records of this known fixture's authored resident/streaming choices.
// Production TASK-010 must submit its real storageDecision results instead.
fn fixtureOnlyStorageReports(owned: *compiler.OwnedIR) !void {
    const records = try owned.arena.allocator().alloc(compiler.StorageDecisionV1, owned.ir.tables.segments.len);
    for (owned.ir.tables.segments, records) |segment, *record| record.* = .{
        .segment_id = segment.key.id,
        .requested = segment.storage,
        .produced = segment.storage,
        .decoded_bytes = segment.decoded_bytes,
        .resident_limit_bytes = owned.ir.tables.platforms[owned.ir.metadata.profile].resident_limit_bytes,
        .forced_streaming = false,
    };
    owned.storage_decisions = records;
}
fn fixtureOnlyForcedProvider(allocator: std.mem.Allocator, ast: *const compiler.SourceAST) compiler.CompileError!compiler.OwnedIR {
    var owned = try fixtureOnlyMediaProvider(allocator, ast);
    errdefer owned.deinit();
    const sa = owned.arena.allocator();
    const blob = try sa.alloc(u8, fixture.opus.len * 2);
    @memcpy(blob[0..fixture.opus.len], fixture.opus);
    @memcpy(blob[fixture.opus.len..], fixture.opus);
    owned.ir.tables.blob = blob;
    const sounds = @constCast(owned.ir.tables.sounds);
    const old_key = sounds[0].key;
    sounds[0] = sounds[1];
    sounds[0].key = old_key;
    sounds[0].blob_offset = 0;
    sounds[0].import_report = 0;
    sounds[0].quality_report = 0;
    sounds[1].blob_offset = fixture.opus.len;
    sounds[1].chunks.first = 1;
    sounds[1].seeks.first = 1;
    const chunks = try sa.alloc(bank.schema.Chunk, 2);
    chunks[0] = owned.ir.tables.chunks[0];
    chunks[0].sound = 0;
    chunks[1] = chunks[0];
    chunks[1].sound = 1;
    owned.ir.tables.chunks = chunks;
    const seeks = try sa.alloc(bank.schema.SeekEntryV1, 2);
    seeks[0] = owned.ir.tables.seeks[0];
    seeks[0].sound = 0;
    seeks[1] = seeks[0];
    seeks[1].sound = 1;
    owned.ir.tables.seeks = seeks;
    for (@constCast(owned.ir.tables.segments)) |*segment| segment.storage = .streaming;
    @constCast(owned.ir.tables.platforms)[0].resident_limit_bytes = 3836;
    const decisions = @constCast(owned.storage_decisions);
    for (decisions) |*decision| {
        decision.produced = .streaming;
        decision.resident_limit_bytes = 3836;
    }
    decisions[0].forced_streaming = true;
    return owned;
}
fn fixtureOnlyFalseForcedProvider(allocator: std.mem.Allocator, ast: *const compiler.SourceAST) compiler.CompileError!compiler.OwnedIR {
    const owned = try fixtureOnlyMediaProvider(allocator, ast);
    @constCast(owned.storage_decisions)[1].forced_streaming = true;
    return owned;
}
fn fixtureOnlyMissingDecisionProvider(allocator: std.mem.Allocator, ast: *const compiler.SourceAST) compiler.CompileError!compiler.OwnedIR {
    var owned = try fixtureOnlyMediaProvider(allocator, ast);
    owned.storage_decisions = &.{};
    return owned;
}
test "storage reports distinguish authored streaming from genuine resident-to-streaming policy forcing" {
    var registry: compiler.Registry = .{};
    try registry.registerMediaProvider(fixtureOnlyMediaProvider);
    try registerFixtureOnlyCheckingPasses(&registry);
    var authored = try registry.buildSource(a, fixture_request_source);
    defer authored.deinit();
    try std.testing.expectEqual(@as(u32, 0), authored.report.forced_streaming_segments);
    try std.testing.expectEqual(@as(u32, 1), authored.report.authored_streaming_segments);
    try std.testing.expectEqual(@as(u32, 0), authored.report.storage_warning_bits);
    registry.media_provider = fixtureOnlyForcedProvider;
    var forced = try registry.buildSource(a, fixture_request_source);
    defer forced.deinit();
    try std.testing.expectEqual(@as(u32, 1), forced.report.forced_streaming_segments);
    try std.testing.expectEqual(@as(u32, 1), forced.report.authored_streaming_segments);
    try std.testing.expectEqual(@as(u32, 1), forced.report.storage_warning_bits);
    try std.testing.expectEqual(bank.schema.Storage.resident, forced.report.storage_decisions[0].requested);
    try std.testing.expectEqual(bank.schema.Storage.streaming, forced.report.storage_decisions[0].produced);
    try std.testing.expectEqual(@as(u64, 3840), forced.report.storage_decisions[0].decoded_bytes);
    try std.testing.expectEqual(@as(u64, 3836), forced.report.storage_decisions[0].resident_limit_bytes);
}
test "missing and falsely forced storage reports fail against source intent" {
    var registry: compiler.Registry = .{};
    try registerFixtureOnlyCheckingPasses(&registry);
    try registry.registerMediaProvider(fixtureOnlyFalseForcedProvider);
    try std.testing.expectError(error.AudioReportMismatch, registry.buildSource(a, fixture_request_source));
    registry.media_provider = fixtureOnlyMissingDecisionProvider;
    try std.testing.expectError(error.AudioReportMismatch, registry.buildSource(a, fixture_request_source));
    registry.media_provider = fixtureOnlyMediaProvider;
    const changed = try std.mem.replaceOwned(u8, a, fixture_request_source, "storage=\"streaming\"", "storage=\"resident\"");
    defer a.free(changed);
    try std.testing.expectError(error.AudioReportMismatch, registry.buildSource(a, changed));
}
