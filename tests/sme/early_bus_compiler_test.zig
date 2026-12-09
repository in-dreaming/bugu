//! TASK026 narrow source-bus producer tests and normal resident-fixture build.
//! These are not bank robustness or TASK006 budget review entry points.
const std = @import("std");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const buses = @import("sme-bus-compiler");
const fixture = @import("sme-early-bank-fixture");
const s = bank.schema;
const a = std.testing.allocator;

const source =
    \\schema="bugu.music.source/v1"
    \\generation=26
    \\initial_state="state"
    \\profile="profile"
    \\required_capabilities=["core","bus"]
    \\[[states]]
    \\id="state"
    \\[[platforms]]
    \\id="profile"
    \\profile_hash="2626262626262626262626262626262626262626262626262626262626262626"
    \\[[sounds]]
    \\id="sound"
    \\source="source.wav"
    \\[[buses]]
    \\id="master"
    \\layout="mono"
    \\channel_mask=4
    \\[[buses]]
    \\id="music"
    \\parent="master"
    \\layout="mono"
    \\channel_mask=4
    \\gain_db=-3
    \\sends={first=0,count=1}
    \\[[bus_sends]]
    \\id="dry"
    \\target="master"
    \\gain_db=-6
    \\[[layers]]
    \\id="layer"
    \\sound="sound"
    \\bus="music"
    \\
;
fn prior(allocator: std.mem.Allocator, ast: *const compiler.SourceAST) !compiler.OwnedIR {
    // An isolated bus-pass input, never represented as compiled media/a bank.
    return compiler.OwnedIR.clone(allocator, .{ .metadata = ast.metadata, .tables = ast.tables });
}

test "TASK026 bus producer registers actual pass and emits source-owned static DAG" {
    var registry: compiler.Registry = .{};
    try buses.install(&registry);
    try std.testing.expect(registry.passes[@intFromEnum(compiler.Pass.buses)].? == buses.runPass);
    try std.testing.expect(registry.validators[@intFromEnum(s.Table.buses)].? == buses.validateCompiledSource);
    var ast = try compiler.parse(a, source);
    defer ast.deinit();
    var owned = try prior(a, &ast);
    defer owned.deinit();
    const before = owned.ir.tables.buses.ptr;
    try buses.runPass(&owned, &ast);
    try buses.validateCompiledSource(a, &ast, &owned.ir);
    try std.testing.expect(owned.ir.tables.buses.ptr != before);
    try std.testing.expect(owned.ir.tables.buses.ptr != ast.tables.buses.ptr);
    try std.testing.expect(owned.ir.tables.bus_sends.ptr != ast.tables.bus_sends.ptr);
    try std.testing.expectEqualDeep(ast.tables.buses, owned.ir.tables.buses);
    try std.testing.expectEqualDeep(ast.tables.bus_sends, owned.ir.tables.bus_sends);
    try std.testing.expectEqual(@as(f32, -3), owned.ir.tables.buses[1].gain_db);
}

const Failure = enum { parent_cycle, unknown_parent, send_cycle, unknown_send, send_range, bus_gain, send_gain, layout, layer_sound, layer_bus, duplicate_id };
fn reject(kind: Failure, expected: anyerror) !void {
    var ast = try compiler.parse(a, source);
    defer ast.deinit();
    const rows = @constCast(ast.tables.buses);
    const sends = @constCast(ast.tables.bus_sends);
    const layers = @constCast(ast.tables.layers);
    switch (kind) {
        .parent_cycle => rows[0].parent = 1,
        .unknown_parent => rows[1].parent = 9,
        .send_cycle => sends[0].target = 1,
        .unknown_send => sends[0].target = 9,
        .send_range => rows[1].sends.count = 2,
        .bus_gain => rows[0].gain_db = std.math.nan(f32),
        .send_gain => sends[0].gain_db = std.math.inf(f32),
        .layout => {
            rows[1].layout = .stereo;
            rows[1].channel_mask = 3;
        },
        .layer_sound => layers[0].sound = 9,
        .layer_bus => layers[0].bus = 9,
        .duplicate_id => rows[1].key = rows[0].key,
    }
    var owned = try prior(a, &ast);
    defer owned.deinit();
    const bus_pointer = owned.ir.tables.buses.ptr;
    const send_pointer = owned.ir.tables.bus_sends.ptr;
    try std.testing.expectError(expected, buses.runPass(&owned, &ast));
    try std.testing.expect(owned.ir.tables.buses.ptr == bus_pointer);
    try std.testing.expect(owned.ir.tables.bus_sends.ptr == send_pointer);
}
test "TASK026 bus producer rejects malformed authored routing without partial publication" {
    try reject(.parent_cycle, error.InvalidMusicGraph);
    try reject(.unknown_parent, error.InvalidReference);
    try reject(.send_cycle, error.InvalidMusicGraph);
    try reject(.unknown_send, error.InvalidReference);
    try reject(.send_range, error.InvalidReference);
    try reject(.bus_gain, error.InvalidRecord);
    try reject(.send_gain, error.InvalidRecord);
    try reject(.layout, error.UnsupportedOperation);
    try reject(.layer_sound, error.InvalidReference);
    try reject(.layer_bus, error.InvalidReference);
    try reject(.duplicate_id, error.IdCollision);
}

test "TASK026 bus post-pass validator rejects bus send and layer source mutation" {
    var ast = try compiler.parse(a, source);
    defer ast.deinit();
    var owned = try prior(a, &ast);
    defer owned.deinit();
    try buses.runPass(&owned, &ast);
    const rows = @constCast(owned.ir.tables.buses);
    rows[1].gain_db = -9;
    try std.testing.expectError(error.InvalidMusicGraph, buses.validateCompiledSource(a, &ast, &owned.ir));
    rows[1].gain_db = -3;
    const sends = @constCast(owned.ir.tables.bus_sends);
    sends[0].gain_db = -12;
    try std.testing.expectError(error.InvalidMusicGraph, buses.validateCompiledSource(a, &ast, &owned.ir));
    sends[0].gain_db = -6;
    @constCast(owned.ir.tables.layers)[0].bus = 0;
    try std.testing.expectError(error.InvalidMusicGraph, buses.validateCompiledSource(a, &ast, &owned.ir));
}
fn allocationExercise(allocator: std.mem.Allocator, ast: *const compiler.SourceAST) !void {
    var owned = try prior(allocator, ast);
    defer owned.deinit();
    const before = owned.ir.tables.buses.ptr;
    buses.runPass(&owned, ast) catch |err| {
        try std.testing.expect(owned.ir.tables.buses.ptr == before);
        return err;
    };
    try buses.validateCompiledSource(allocator, ast, &owned.ir);
}
test "TASK026 bus producer allocation failures preserve ownership" {
    var ast = try compiler.parse(a, source);
    defer ast.deinit();
    try std.testing.checkAllAllocationFailures(a, allocationExercise, .{&ast});
}

test "TASK026 real WAV Registry fixture rebuild is deterministic and normally admitted" {
    const first = try fixture.build(a);
    defer a.free(first);
    const second = try fixture.build(a);
    defer a.free(second);
    try std.testing.expectEqualSlices(u8, first, second);
    var loaded = try bank.MusicBank.load(a, first);
    defer loaded.deinit();
    try fixture.verify(&loaded);
    try std.testing.expectEqual(@as(usize, 5), loaded.tables.import_reports.len);
    try std.testing.expectEqual(@as(usize, 5), loaded.tables.quality_reports.len);
    for (loaded.tables.sounds, fixture.pulses) |sound, pulse| {
        const at: usize = @intCast(sound.blob_offset + pulse.onset * 4);
        const decoded: f32 = @bitCast(std.mem.readInt(u32, loaded.tables.blob[at..][0..4], .little));
        try std.testing.expectEqual(@as(f32, @floatFromInt(pulse.amplitude)) / 32768, decoded);
        try std.testing.expect(loaded.tables.quality_reports[sound.quality_report].rms > 0);
    }
    for (loaded.tables.import_reports, 0..) |report, i| {
        for (loaded.tables.import_reports[0..i]) |prior_report| try std.testing.expect(!std.mem.eql(u8, &report.source_hash, &prior_report.source_hash));
    }
}
