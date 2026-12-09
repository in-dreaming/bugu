//! Source-bound TASK-012 curve producer. No implicit successful pass or fixture.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const compiler = @import("sme-compiler");
const curves = @import("sme-layer-curves");
pub const Error = compiler.CompileError;

pub fn install(registry: *compiler.Registry) Error!void {
    // Preflight both slots: a failed installation must not partially register.
    if (registry.passes[@intFromEnum(compiler.Pass.curves)] != null or registry.validators[@intFromEnum(s.Table.curves)] != null) return error.DuplicatePass;
    try registry.registerPass(.curves, runPass);
    try registry.registerValidator(.curves, validateCompiledSource);
}
fn outputCount(ast: *const compiler.SourceAST) Error!usize {
    if (ast.metadata.profile >= ast.tables.platforms.len) return error.InvalidReference;
    const profile = ast.tables.platforms[ast.metadata.profile];
    try curves.validateTables(ast.tables.curves, ast.tables.curve_points, profile);
    for (ast.tables.curves, 0..) |curve, i| {
        const name = try bank.string(ast.tables, curve.key.name);
        if (curve.key.id != try s.music.hashName(name)) return error.IdCollision;
        for (ast.tables.curves[0..i]) |earlier| if (earlier.key.id == curve.key.id) return error.IdCollision;
    }
    var count: usize = 0;
    for (ast.tables.curves) |curve| {
        if (curve.points.count > curves.max_total_points - count) return error.ResourceLimitExceeded;
        count += curve.points.count;
    }
    if (count > profile.max_table_records) return error.ResourceLimitExceeded;
    return count;
}
fn sourceBindings(ast: *const compiler.SourceAST, ir: *const s.ValidatedIR) Error!void {
    if (ast.metadata.profile >= ast.tables.platforms.len or ir.metadata.profile != ast.metadata.profile or ir.metadata.profile >= ir.tables.platforms.len) return error.InvalidReference;
    if (ir.tables.platforms[ir.metadata.profile].max_table_records != ast.tables.platforms[ast.metadata.profile].max_table_records) return error.InvalidMusicGraph;
    if (ast.tables.layers.len != ir.tables.layers.len or ast.tables.acoustic_profiles.len != ir.tables.acoustic_profiles.len) return error.InvalidMusicGraph;
    for (ast.tables.layers, ir.tables.layers) |source, actual| {
        if (source.key.id != actual.key.id or source.gain_curve != actual.gain_curve) return error.InvalidMusicGraph;
        if (source.gain_curve != s.none and source.gain_curve >= ast.tables.curves.len) return error.InvalidReference;
    }
    for (ast.tables.acoustic_profiles, ir.tables.acoustic_profiles) |source, actual| {
        if (source.key.id != actual.key.id or source.mapping_curve != actual.mapping_curve) return error.InvalidMusicGraph;
        if (source.mapping_curve >= ast.tables.curves.len) return error.InvalidReference;
    }
}
pub fn runPass(owned: *compiler.OwnedIR, ast: *const compiler.SourceAST) Error!void {
    const count = try outputCount(ast);
    try sourceBindings(ast, &owned.ir);
    const allocator = owned.arena.allocator();
    const records = try allocator.dupe(s.Curve, ast.tables.curves);
    const points = try allocator.alloc(s.CurvePoint, count);
    var cursor: usize = 0;
    for (records) |*curve| {
        const source = ast.tables.curve_points[curve.points.first..][0..curve.points.count];
        @memcpy(points[cursor..][0..source.len], source);
        curve.points.first = @intCast(cursor);
        cursor += source.len;
    }
    // Arena storage remains owned by OwnedIR even if either prior allocation fails.
    owned.ir.tables.curves = records;
    owned.ir.tables.curve_points = points;
}
fn samePoint(a: s.CurvePoint, b: s.CurvePoint) bool {
    return @as(u64, @bitCast(a.position)) == @as(u64, @bitCast(b.position)) and @as(u32, @bitCast(a.value)) == @as(u32, @bitCast(b.value));
}
pub fn validateCompiledSource(_: std.mem.Allocator, ast: *const compiler.SourceAST, ir: *const s.ValidatedIR) Error!void {
    const count = try outputCount(ast);
    try sourceBindings(ast, ir);
    const actual = ir.tables;
    if (actual.curves.len != ast.tables.curves.len or actual.curve_points.len != count) return error.InvalidMusicGraph;
    try curves.validateTables(actual.curves, actual.curve_points, actual.platforms[ir.metadata.profile]);
    var cursor: usize = 0;
    for (ast.tables.curves, actual.curves) |source, record| {
        if (!std.meta.eql(source.key, record.key) or record.points.first != cursor or record.points.count != source.points.count) return error.InvalidMusicGraph;
        // Numeric name equality alone cannot bind a mutated compiled string pool.
        if (source.key.name != s.none) {
            if (!std.mem.eql(u8, try bank.string(ast.tables, source.key.name), try bank.string(actual, record.key.name))) return error.InvalidMusicGraph;
        }
        for (ast.tables.curve_points[source.points.first..][0..source.points.count], actual.curve_points[cursor..][0..source.points.count]) |wanted, point| {
            if (!samePoint(wanted, point)) return error.InvalidMusicGraph;
        }
        cursor += source.points.count;
    }
}
