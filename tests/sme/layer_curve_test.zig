const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const runtime = @import("sme-layer-curves");
const producer = @import("sme-curve-compiler");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const fixture = @import("sme-layer-curve-fixture");
const a = std.testing.allocator;
const basic_points = [_]s.CurvePoint{
    .{ .position = 0.125, .value = -20 },
    .{ .position = 0.5, .value = 1000 },
    .{ .position = 0.875, .value = 20000 },
};
const basic_curves = [_]s.Curve{.{ .key = .{ .id = 12 }, .points = .{ .count = basic_points.len } }};
fn cloneSource(allocator: std.mem.Allocator, ast: *const compiler.SourceAST) !compiler.OwnedIR {
    return compiler.OwnedIR.clone(allocator, .{ .metadata = ast.metadata, .tables = ast.tables });
}
fn expectBits(expected: f32, actual: f32) !void {
    try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(actual)));
}

test "curve endpoint clamp exact knots and target-unit agnostic interpolation" {
    var curves = try runtime.OwnedCurves.init(a, &basic_curves, &basic_points, .{});
    defer curves.deinit();
    try std.testing.expectEqual(@as(u64, 12), curves.descriptors[0].id);
    for ([_]f64{ -std.math.floatMax(f64), -1, 0, 0.125 }) |x| try expectBits(-20, try curves.evaluate(0, x));
    for ([_]f64{ 0.875, 1, 2, std.math.floatMax(f64) }) |x| try expectBits(20000, try curves.evaluate(0, x));
    try expectBits(1000, try curves.evaluate(0, 0.5));
    try expectBits(490, try curves.evaluate(0, 0.3125));
    try expectBits(10500, try curves.evaluate(0, 0.6875));
    try std.testing.expectError(error.InvalidReference, curves.evaluate(1, 0.5));
}
test "curve empty library zero point rejection and arbitrary-position one point constant" {
    var empty = try runtime.OwnedCurves.init(a, &.{}, &.{}, .{});
    defer empty.deinit();
    try std.testing.expectError(error.InvalidReference, empty.evaluate(0, 0));
    try std.testing.expectError(error.InvalidRecord, runtime.OwnedCurves.init(a, &.{.{}}, &.{}, .{}));
    var curves = try runtime.OwnedCurves.init(a, &.{.{ .points = .{ .count = 1 } }}, &.{.{ .position = 0.7, .value = -12 }}, .{});
    defer curves.deinit();
    for ([_]f64{ -std.math.floatMax(f64), 0, 0.7, 1, std.math.floatMax(f64) }) |x| try expectBits(-12, try curves.evaluate(0, x));
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |x| try std.testing.expectError(error.NonFiniteInput, curves.evaluate(0, x));
}
test "curve rejects repeated reversed out of range and nonfinite authored points" {
    var points = basic_points;
    for ([_]f64{ 0.125, 0, -0.1, 1.1, std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |x| {
        points[1].position = x;
        try std.testing.expectError(error.InvalidRecord, runtime.validateTables(&basic_curves, &points, .{}));
    }
    points = basic_points;
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |y| {
        points[1].value = y;
        try std.testing.expectError(error.InvalidRecord, runtime.validateTables(&basic_curves, &points, .{}));
    }
    const signed_zero = [_]s.CurvePoint{ .{ .position = -0.0 }, .{ .position = 0.0 } };
    try std.testing.expectError(error.InvalidRecord, runtime.validateTables(&.{.{ .points = .{ .count = 2 } }}, &signed_zero, .{}));
    // An invalid flat point cannot hide outside the curve's ownership range.
    try std.testing.expectError(error.InvalidRecord, runtime.validateTables(&.{.{ .points = .{ .count = 1 } }}, &points, .{}));
}
test "curve rejects forged range without overflow and enforces record budgets" {
    for ([_]s.Range{ .{ .first = 4, .count = 1 }, .{ .first = 2, .count = 2 }, .{ .first = std.math.maxInt(u32), .count = 2 } }) |range| {
        try std.testing.expectError(error.InvalidReference, runtime.validateTables(&.{.{ .points = range }}, &basic_points, .{}));
    }
    try std.testing.expectError(error.ResourceLimitExceeded, runtime.validateTables(&basic_curves, &basic_points, .{ .max_table_records = 2 }));
    try std.testing.expectError(error.ResourceLimitExceeded, runtime.validateTables(&basic_curves, &basic_points, .{ .max_table_records = 0 }));
    try std.testing.expectError(error.ResourceLimitExceeded, runtime.validateTables(&basic_curves, &basic_points, .{ .max_table_records = s.Limits.records + 1 }));
}
test "curve admits exact point bound and rejects one over before allocation" {
    var points: [runtime.max_points_per_curve + 1]s.CurvePoint = undefined;
    for (&points, 0..) |*point, i| point.* = .{ .position = @as(f64, @floatFromInt(i)) / runtime.max_points_per_curve, .value = @floatFromInt(i) };
    var curves = try runtime.OwnedCurves.init(a, &.{.{ .points = .{ .count = runtime.max_points_per_curve } }}, points[0..runtime.max_points_per_curve], .{});
    defer curves.deinit();
    for (0..runtime.max_points_per_curve) |i| try expectBits(@floatFromInt(i), try curves.evaluate(0, points[i].position));
    var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.ResourceLimitExceeded, runtime.OwnedCurves.init(failing.allocator(), &.{.{ .points = .{ .count = points.len } }}, &points, .{}));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
}
test "curve total point and curve-count bounds admit exact maxima" {
    const points = try a.alloc(s.CurvePoint, runtime.max_total_points + 1);
    defer a.free(points);
    @memset(points, .{ .position = 0.5, .value = 7 });
    const descriptors = try a.alloc(s.Curve, runtime.max_curves + 1);
    defer a.free(descriptors);
    @memset(descriptors, .{ .points = .{ .count = 1 } });
    try runtime.validateTables(descriptors[0..runtime.max_curves], points[0..runtime.max_total_points], .{});
    try std.testing.expectError(error.ResourceLimitExceeded, runtime.validateTables(descriptors, points[0..runtime.max_total_points], .{}));
    try std.testing.expectError(error.ResourceLimitExceeded, runtime.validateTables(descriptors[0..runtime.max_curves], points, .{}));
}
test "curve finite extreme interpolation never overflows and preserves constants and signed zero" {
    const maximum = std.math.floatMax(f32);
    var curves = try runtime.OwnedCurves.init(a, &.{.{ .points = .{ .count = 2 } }}, &.{ .{ .position = 0, .value = -maximum }, .{ .position = 1, .value = maximum } }, .{});
    defer curves.deinit();
    try expectBits(0, try curves.evaluate(0, 0.5));
    try expectBits(-maximum, try curves.evaluate(0, 0));
    try expectBits(maximum, try curves.evaluate(0, 1));
    for (0..1001) |i| try std.testing.expect(std.math.isFinite(try curves.evaluate(0, @as(f64, @floatFromInt(i)) / 1000)));
    var constant = try runtime.OwnedCurves.init(a, &.{.{ .points = .{ .count = 3 } }}, &.{ .{ .position = 0, .value = -0.0 }, .{ .position = 0.5, .value = -0.0 }, .{ .position = 1, .value = 0.0 } }, .{});
    defer constant.deinit();
    for ([_]f64{ 0, 0.25, 0.5, 0.75 }) |x| try expectBits(-0.0, try constant.evaluate(0, x));
    try expectBits(0.0, try constant.evaluate(0, 1));
}
test "curve tiny intervals and dense analytical sweep match independent f128 oracle" {
    const tiny = std.math.floatTrueMin(f64);
    var narrow = try runtime.OwnedCurves.init(a, &.{.{ .points = .{ .count = 2 } }}, &.{ .{ .position = tiny, .value = -1 }, .{ .position = tiny * 3, .value = 1 } }, .{});
    defer narrow.deinit();
    try expectBits(0, try narrow.evaluate(0, tiny * 2));
    var curves = try runtime.OwnedCurves.init(a, &basic_curves, &basic_points, .{});
    defer curves.deinit();
    for (0..4097) |i| {
        const x: f64 = @as(f64, @floatFromInt(i)) / 4096;
        const expected: f32 = if (x <= basic_points[0].position) basic_points[0].value else if (x >= basic_points[2].position) basic_points[2].value else oracle: {
            const j: usize = if (x < 0.5) 0 else 1;
            const left = basic_points[j];
            const right = basic_points[j + 1];
            const t = (@as(f128, x) - left.position) / (@as(f128, right.position) - left.position);
            break :oracle @floatCast((1 - t) * @as(f128, left.value) + t * @as(f128, right.value));
        };
        try std.testing.expectApproxEqAbs(expected, try curves.evaluate(0, x), @max(@abs(expected) * 2e-7, 1e-5));
    }
}
test "normalization finite clamp explicit invalid domains and extreme spans" {
    try std.testing.expectEqual(@as(f64, 0.25), try runtime.normalize(15, 10, 30));
    try std.testing.expectEqual(@as(f64, 0), try runtime.normalize(-100, 10, 30));
    try std.testing.expectEqual(@as(f64, 1), try runtime.normalize(100, 10, 30));
    const maximum = std.math.floatMax(f64);
    try std.testing.expectEqual(@as(f64, 0.5), try runtime.normalize(0, -maximum, maximum));
    try std.testing.expectEqual(@as(f64, 0.75), try runtime.normalize(maximum * 0.5, -maximum, maximum));
    try std.testing.expectEqual(@as(f64, 0.25), try runtime.normalize(-maximum * 0.5, -maximum, maximum));
    try std.testing.expectEqual(@as(f64, 0), try runtime.normalize(-maximum, -maximum, maximum));
    try std.testing.expectEqual(@as(f64, 1), try runtime.normalize(maximum, -maximum, maximum));
    const tiny = std.math.floatTrueMin(f64);
    try std.testing.expectEqual(@as(f64, 0.5), try runtime.normalize(0, -tiny, tiny));
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |x| {
        try std.testing.expectError(error.NonFiniteInput, runtime.normalize(x, 0, 1));
        try std.testing.expectError(error.InvalidInputRange, runtime.normalize(0, x, 1));
        try std.testing.expectError(error.InvalidInputRange, runtime.normalize(0, 0, x));
    }
    try std.testing.expectError(error.InvalidInputRange, runtime.normalize(0, 1, 1));
    try std.testing.expectError(error.InvalidInputRange, runtime.normalize(0, 1, -1));
}
test "owned numeric curves survive source mutation and evaluation never allocates" {
    var source = basic_points;
    var records = basic_curves;
    var failing: std.testing.FailingAllocator = .init(a, .{});
    var curves = try runtime.OwnedCurves.init(failing.allocator(), &records, &source, .{});
    defer curves.deinit();
    const allocations = failing.alloc_index;
    failing.fail_index = allocations;
    @memset(&source, .{ .position = std.math.nan(f64), .value = std.math.nan(f32) });
    records[0].points = .{ .first = std.math.maxInt(u32) };
    for (0..10000) |_| {
        try expectBits(490, try curves.evaluate(0, try runtime.normalize(15, 10, 26)));
    }
    try std.testing.expectEqual(allocations, failing.alloc_index);
    try std.testing.expect(!failing.has_induced_failure);
}
fn runtimeAllocation(allocator: std.mem.Allocator) !void {
    var curves = try runtime.OwnedCurves.init(allocator, &basic_curves, &basic_points, .{});
    defer curves.deinit();
    try expectBits(490, try curves.evaluate(0, 0.3125));
}
test "curve owner unwinds every construction allocation failure" {
    try std.testing.checkAllAllocationFailures(a, runtimeAllocation, .{});
}
test "curve Registry installer atomically registers real pass and source validator" {
    var registry: compiler.Registry = .{};
    try producer.install(&registry);
    try std.testing.expect(registry.passes[@intFromEnum(compiler.Pass.curves)].? == producer.runPass);
    try std.testing.expect(registry.validators[@intFromEnum(s.Table.curves)].? == producer.validateCompiledSource);
    try std.testing.expectError(error.DuplicatePass, producer.install(&registry));
    var conflict: compiler.Registry = .{};
    try conflict.registerValidator(.curves, producer.validateCompiledSource);
    try std.testing.expectError(error.DuplicatePass, producer.install(&conflict));
    try std.testing.expect(conflict.passes[@intFromEnum(compiler.Pass.curves)] == null);
}
test "curve source pass canonicalizes shared ranges and keeps independent owned lifetimes" {
    var ast = try compiler.parse(a, fixture.curves);
    var produced = try cloneSource(a, &ast);
    errdefer produced.deinit();
    try producer.runPass(&produced, &ast);
    try producer.validateCompiledSource(a, &ast, &produced.ir);
    try std.testing.expectEqual(@as(usize, 6), produced.ir.tables.curve_points.len);
    try std.testing.expectEqualDeep(s.Range{ .first = 0, .count = 3 }, produced.ir.tables.curves[0].points);
    try std.testing.expectEqualDeep(s.Range{ .first = 3, .count = 1 }, produced.ir.tables.curves[1].points);
    try std.testing.expectEqualDeep(s.Range{ .first = 4, .count = 2 }, produced.ir.tables.curves[2].points);
    try std.testing.expect(produced.ir.tables.curve_points.ptr != ast.tables.curve_points.ptr);
    @constCast(ast.tables.curve_points)[1].value = -999;
    ast.deinit();
    var evaluator = try runtime.OwnedCurves.init(a, produced.ir.tables.curves, produced.ir.tables.curve_points, produced.ir.tables.platforms[produced.ir.metadata.profile]);
    defer evaluator.deinit();
    produced.deinit();
    try expectBits(510, try evaluator.evaluate(0, 0.3125));
    try expectBits(-12, try evaluator.evaluate(1, 100));
    try expectBits(510, try evaluator.evaluate(2, 0.3125));
}
test "curve source rejects malformed unused points zero counts duplicates and invalid ranges" {
    var ast = try compiler.parse(a, fixture.curves);
    defer ast.deinit();
    var produced = try cloneSource(a, &ast);
    defer produced.deinit();
    const saved = ast.tables.curve_points[4];
    @constCast(ast.tables.curve_points)[4].value = std.math.inf(f32);
    try std.testing.expectError(error.InvalidRecord, producer.runPass(&produced, &ast));
    @constCast(ast.tables.curve_points)[4] = saved;
    @constCast(ast.tables.curves)[0].points.count = 0;
    try std.testing.expectError(error.InvalidRecord, producer.runPass(&produced, &ast));
    @constCast(ast.tables.curves)[0].points = .{ .first = std.math.maxInt(u32), .count = 2 };
    try std.testing.expectError(error.InvalidReference, producer.runPass(&produced, &ast));
    @constCast(ast.tables.curves)[0].points = .{ .first = 1, .count = 3 };
    @constCast(ast.tables.curves)[1].key = ast.tables.curves[0].key;
    try std.testing.expectError(error.IdCollision, producer.runPass(&produced, &ast));
}
test "curve source profile limits include shared-range expansion and must bind output profile" {
    var ast = try compiler.parse(a, fixture.curves);
    defer ast.deinit();
    var produced = try cloneSource(a, &ast);
    defer produced.deinit();
    @constCast(ast.tables.platforms)[0].max_table_records = 5;
    try std.testing.expectError(error.ResourceLimitExceeded, producer.runPass(&produced, &ast));
    @constCast(ast.tables.platforms)[0].max_table_records = 6;
    @constCast(produced.ir.tables.platforms)[0].max_table_records = 6;
    try producer.runPass(&produced, &ast);
    try producer.validateCompiledSource(a, &ast, &produced.ir);
    @constCast(produced.ir.tables.platforms)[0].max_table_records = 7;
    try std.testing.expectError(error.InvalidMusicGraph, producer.validateCompiledSource(a, &ast, &produced.ir));
    produced.ir.metadata.profile = 1;
    try std.testing.expectError(error.InvalidReference, producer.validateCompiledSource(a, &ast, &produced.ir));
}
test "curve source validator rejects changed ID range order values and name-pool binding" {
    var ast = try compiler.parse(a, fixture.curves);
    defer ast.deinit();
    var produced = try cloneSource(a, &ast);
    defer produced.deinit();
    try producer.runPass(&produced, &ast);
    const original = produced.ir.tables.curves[0];
    @constCast(produced.ir.tables.curves)[0].key.id ^= 1;
    try std.testing.expectError(error.InvalidMusicGraph, producer.validateCompiledSource(a, &ast, &produced.ir));
    @constCast(produced.ir.tables.curves)[0] = original;
    @constCast(produced.ir.tables.curves)[2].points.first = 0; // Same points, noncanonical sharing.
    try std.testing.expectError(error.InvalidMusicGraph, producer.validateCompiledSource(a, &ast, &produced.ir));
    @constCast(produced.ir.tables.curves)[2].points.first = 4;
    std.mem.swap(s.Curve, &@constCast(produced.ir.tables.curves)[0], &@constCast(produced.ir.tables.curves)[2]);
    try std.testing.expectError(error.InvalidMusicGraph, producer.validateCompiledSource(a, &ast, &produced.ir));
    std.mem.swap(s.Curve, &@constCast(produced.ir.tables.curves)[0], &@constCast(produced.ir.tables.curves)[2]);
    @constCast(produced.ir.tables.curve_points)[0].value = 21;
    try std.testing.expectError(error.InvalidMusicGraph, producer.validateCompiledSource(a, &ast, &produced.ir));
    @constCast(produced.ir.tables.curve_points)[0].value = 20;
    const name = produced.ir.tables.strings[original.key.name].bytes;
    @constCast(produced.ir.tables.string_data)[name.first] ^= 1;
    try std.testing.expectError(error.InvalidMusicGraph, producer.validateCompiledSource(a, &ast, &produced.ir));
}
fn producerAllocation(allocator: std.mem.Allocator, ast: *const compiler.SourceAST) !void {
    var produced = try cloneSource(allocator, ast);
    defer produced.deinit();
    const before_curves = produced.ir.tables.curves;
    const before_points = produced.ir.tables.curve_points;
    producer.runPass(&produced, ast) catch |err| {
        try std.testing.expect(produced.ir.tables.curves.ptr == before_curves.ptr);
        try std.testing.expect(produced.ir.tables.curve_points.ptr == before_points.ptr);
        return err;
    };
    try producer.validateCompiledSource(allocator, ast, &produced.ir);
}
test "curve source producer unwinds allocation failures without partial publication" {
    var ast = try compiler.parse(a, fixture.curves);
    defer ast.deinit();
    try std.testing.checkAllAllocationFailures(a, producerAllocation, .{&ast});
}
test "normal real source Registry builder loader and curve evaluator retain owned lifetimes" {
    var sources: fixture.Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = fixture.Sources.read } };
    var registry = try fixture.registry(&pipeline);
    var ast = try compiler.parse(a, fixture.project);
    var produced = try registry.compileAST(a, &ast);
    ast.deinit();
    const bytes = try bank.build(a, produced.ir);
    produced.deinit();
    var loaded = try bank.MusicBank.load(a, bytes);
    a.free(bytes);
    try std.testing.expectEqual(@as(usize, 1), sources.reads);
    try std.testing.expectEqual(@as(u64, 2400), loaded.tables.sounds[0].frames);
    try std.testing.expectEqual(s.AudioSourceFormat.wav_integer, loaded.tables.import_reports[0].source_format);
    try std.testing.expectEqual(@as(u32, 0), loaded.tables.layers[0].gain_curve);
    try std.testing.expectEqual(@as(usize, 2), loaded.tables.curves.len);
    var curves = try runtime.OwnedCurves.init(a, loaded.tables.curves, loaded.tables.curve_points, loaded.tables.platforms[loaded.metadata.profile]);
    loaded.deinit();
    defer curves.deinit();
    try expectBits(-54, try curves.evaluate(0, 0.25));
    try expectBits(10010, try curves.evaluate(1, 0.5));
}
test "normal buildSource bytes repeat deterministically without cached bank or patched rows" {
    var sources: fixture.Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = fixture.Sources.read } };
    var registry = try fixture.registry(&pipeline);
    var first = try registry.buildSource(a, fixture.project);
    defer first.deinit();
    var second = try registry.buildSource(a, fixture.project);
    defer second.deinit();
    try std.testing.expectEqualSlices(u8, first.bytes, second.bytes);
    try std.testing.expectEqual(@as(usize, 2), sources.reads);
    try std.testing.expectEqual(@as(u32, 2), first.report.counts[@intFromEnum(s.Table.curves)]);
}
fn corruptLaterPass(owned: *compiler.OwnedIR, _: *const compiler.SourceAST) compiler.CompileError!void {
    @constCast(owned.ir.tables.curve_points)[0].value += 1;
}
test "normal Registry final source binding rejects later pass mutation" {
    var sources: fixture.Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = fixture.Sources.read } };
    var registry = try fixture.registry(&pipeline);
    // Fault injection after the genuine curves pass; never a successful stand-in.
    try registry.registerPass(.acoustic, corruptLaterPass);
    try std.testing.expectError(error.InvalidMusicGraph, registry.buildSource(a, fixture.project));
}
test "normal Registry requires genuine curve pass before source media reads" {
    var sources: fixture.Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = fixture.Sources.read } };
    var registry = try fixture.registry(&pipeline);
    registry.passes[@intFromEnum(compiler.Pass.curves)] = null;
    try std.testing.expectError(error.MissingRequiredPass, registry.buildSource(a, fixture.project));
    try std.testing.expectEqual(@as(usize, 0), sources.reads);
}
test "curve source expansion admits exact aggregate bound and rejects one curve over" {
    var writer: std.Io.Writer.Allocating = .init(a);
    defer writer.deinit();
    try writer.writer.writeAll("schema=\"bugu.music.source/v1\"\ngeneration=12\ninitial_state=\"idle\"\nprofile=\"test\"\nrequired_capabilities=[\"core\",\"curves\"]\n[[states]]\nid=\"idle\"\n[[platforms]]\nid=\"test\"\n");
    for (0..257) |i| try writer.writer.print("[[curves]]\nid=\"curve-{d}\"\npoints={{first=0,count=256}}\n", .{i});
    for (0..256) |i| try writer.writer.print("[[curve_points]]\nid=\"point-{d}\"\nposition={d}\nvalue={d}\n", .{ i, @as(f64, @floatFromInt(i)) / 256, i });
    var ast = try compiler.parse(a, writer.written());
    defer ast.deinit();
    var produced = try cloneSource(a, &ast);
    defer produced.deinit();
    try std.testing.expectError(error.ResourceLimitExceeded, producer.runPass(&produced, &ast));
    ast.tables.curves = ast.tables.curves[0..256];
    try producer.runPass(&produced, &ast);
    try std.testing.expectEqual(runtime.max_total_points, produced.ir.tables.curve_points.len);
    try producer.validateCompiledSource(a, &ast, &produced.ir);
}
test "curve source validator binds existing layer and acoustic curve references" {
    var ast = try compiler.parse(a, fixture.project);
    defer ast.deinit();
    var produced = try cloneSource(a, &ast);
    defer produced.deinit();
    try producer.runPass(&produced, &ast);
    @constCast(produced.ir.tables.layers)[0].gain_curve = 1;
    try std.testing.expectError(error.InvalidMusicGraph, producer.validateCompiledSource(a, &ast, &produced.ir));
    @constCast(produced.ir.tables.layers)[0].gain_curve = 0;
    const acoustic = [_]s.AcousticProfile{.{ .key = .{ .id = 123 }, .mapping_curve = 1 }};
    ast.tables.acoustic_profiles = &acoustic;
    produced.ir.tables.acoustic_profiles = &acoustic;
    try producer.validateCompiledSource(a, &ast, &produced.ir);
    var changed = acoustic;
    changed[0].mapping_curve = 0;
    produced.ir.tables.acoustic_profiles = &changed;
    try std.testing.expectError(error.InvalidMusicGraph, producer.validateCompiledSource(a, &ast, &produced.ir));
}
