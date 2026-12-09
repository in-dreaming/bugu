//! TASK015 new records/version dispatch only. No whole-bank acceptance gate.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const a = std.testing.allocator;
const fixture = @import("sme-music-policy-fixture");
const adapter = bank.music_policy_adapter;
fn rehash(bytes: []u8) void {
    @memset(bytes[s.hash_offset..][0..32], 0);
    var digest: s.Hash = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    @memcpy(bytes[s.hash_offset..][0..32], &digest);
}
fn put(comptime T: type, bytes: []u8, at: usize, value: T) void {
    std.mem.writeInt(T, bytes[at..][0..@sizeOf(T)], value, .little);
}
test "policy capability bit and fixed little endian record strides are frozen" {
    try std.testing.expectEqual(@as(u64, 8192), s.bit(.music_policy_v1));
    try std.testing.expectEqual(@as(u64, 4095), s.default_capabilities);
    inline for (.{ .{ s.PolicyConfig, 13 }, .{ s.StingerPolicy, 57 }, .{ s.AcousticPolicyProfile, 22 }, .{ s.AcousticPolicyInput, 66 }, .{ s.AutomationDuckPreset, 40 } }) |pair| try std.testing.expectEqual(@as(usize, pair[1]), bank.wireSize(pair[0]));
    try std.testing.expectEqual(@as(usize, 55), s.table_count);
    var bytes: [13]u8 = undefined;
    bank.encode(s.PolicyConfig, .{ .platform = 0x01020304, .max_stingers = 12, .origin = .platform }, &bytes);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 4, 3, 2, 1, 0x80, 0xbb, 0, 0, 12, 0, 1 }, &bytes);
}
test "new enum and nonfinite wire values reject rather than silently repairing" {
    var row: [66]u8 = undefined;
    bank.encode(s.AcousticPolicyInput, .{}, &row);
    row[10] = 3;
    try std.testing.expectError(error.InvalidRecord, bank.decode(s.AcousticPolicyInput, &row));
    row[10] = 0;
    row[65] = 3;
    try std.testing.expectError(error.InvalidRecord, bank.decode(s.AcousticPolicyInput, &row));
    var duck: [40]u8 = undefined;
    bank.encode(s.AutomationDuckPreset, .{ .reduction_db = std.math.inf(f32) }, &duck);
    try std.testing.expectError(error.InvalidRecord, bank.decode(s.AutomationDuckPreset, &duck));
}
test "1.2 policy bank round trips exactly55 directories and rejects crossversion capability counts" {
    const session = try fixture.Session.create(a, true);
    defer session.deinit();
    try session.attach();
    var built = try session.build();
    defer built.deinit();
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, built.bytes[14..][0..2], .little));
    try std.testing.expectEqual(@as(u32, 55), std.mem.readInt(u32, built.bytes[20..][0..4], .little));
    var loaded = try bank.MusicBank.load(a, built.bytes);
    defer loaded.deinit();
    inline for (adapter.fields) |field| try std.testing.expectEqualDeep(@field(built.report.music_policy, field), @field(loaded.tables, field));
    const edited = try a.dupe(u8, built.bytes);
    defer a.free(edited);
    put(u16, edited, 14, 1);
    rehash(edited);
    try std.testing.expectError(error.InvalidBankVersion, bank.MusicBank.load(a, edited));
    @memcpy(edited, built.bytes);
    put(u64, edited, 32, loaded.metadata.required_capabilities & ~s.bit(.music_policy_v1));
    rehash(edited);
    try std.testing.expectError(error.InvalidBankVersion, bank.MusicBank.load(a, edited));
    @memcpy(edited, built.bytes);
    put(u32, edited, 20, 50);
    rehash(edited);
    try std.testing.expectError(error.InvalidBankLayout, bank.MusicBank.load(a, edited));
    @memcpy(edited, built.bytes);
    put(u64, edited, 40, loaded.metadata.optional_capabilities | s.bit(.music_policy_v1));
    rehash(edited);
    try std.testing.expectError(error.InvalidCapabilityDeclaration, bank.MusicBank.load(a, edited));
}
test "no-cap producer retains1.1 exactly50 directories and empty extension" {
    const session = try fixture.Session.create(a, false);
    defer session.deinit();
    var built = try session.build();
    defer built.deinit();
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, built.bytes[14..][0..2], .little));
    try std.testing.expectEqual(@as(u32, 50), std.mem.readInt(u32, built.bytes[20..][0..4], .little));
    var loaded = try bank.MusicBank.load(a, built.bytes);
    defer loaded.deinit();
    inline for (adapter.fields) |field| try std.testing.expectEqual(@as(usize, 0), @field(loaded.tables, field).len);
    const edited = try a.dupe(u8, built.bytes);
    defer a.free(edited);
    put(u16, edited, 14, 2);
    rehash(edited);
    try std.testing.expectError(error.InvalidBankVersion, bank.MusicBank.load(a, edited));
    @memcpy(edited, built.bytes);
    put(u64, edited, 32, loaded.metadata.required_capabilities | s.bit(.music_policy_v1));
    rehash(edited);
    try std.testing.expectError(error.InvalidBankVersion, bank.MusicBank.load(a, edited));
}
test "owned policy consumer rejects wrong context rate and survives bank destruction" {
    const session = try fixture.Session.create(a, true);
    defer session.deinit();
    try session.attach();
    var built = try session.build();
    defer built.deinit();
    var loaded = try bank.MusicBank.load(a, built.bytes);
    try std.testing.expectError(error.InvalidSampleRate, adapter.Owned.init(a, loaded.metadata, loaded.tables, 44100));
    var policies = try adapter.Owned.init(a, loaded.metadata, loaded.tables, 48000);
    defer policies.deinit();
    loaded.deinit();
    try std.testing.expectEqual(@as(u64, 12345), policies.stingers[0].policy.deadline_frames);
    try std.testing.expectEqual(@as(i32, 16384), policies.acoustics[0].policy.neutral_q16);
    const duck = try adapter.duckTarget(policies.ducks[0], 77);
    try std.testing.expectEqual(@as(u32, 77), duck.id);
    try std.testing.expectEqual(@as(u32, 144), duck.release_frames);
    try std.testing.expectEqual(policies.ducks[0].key.id, policies.stingers[0].policy.duck_preset.?);
    try std.testing.expectError(error.InvalidRecord, adapter.duckTarget(policies.ducks[0], 0));
}
test "new policy record versions bounds origins and references reject narrowly" {
    const session = try fixture.Session.create(a, true);
    defer session.deinit();
    try session.attach();
    var owned = try session.registry.compileAST(a, &session.ast);
    defer owned.deinit();
    const allocator = owned.arena.allocator();
    const config = try allocator.dupe(s.PolicyConfig, owned.ir.tables.policy_configs);
    owned.ir.tables.policy_configs = config;
    config[0].version = 2;
    try std.testing.expectError(error.InvalidRecord, adapter.validate(owned.ir.metadata, owned.ir.tables));
    config[0].version = 1;
    config[0].sample_rate_hz = 44100;
    try std.testing.expectError(error.InvalidSampleRate, adapter.validate(owned.ir.metadata, owned.ir.tables));
    config[0].sample_rate_hz = 48000;
    config[0].max_stingers = 65;
    try std.testing.expectError(error.InvalidRecord, adapter.validate(owned.ir.metadata, owned.ir.tables));
    config[0].max_stingers = 12;
    const stinger = try allocator.dupe(s.StingerPolicy, owned.ir.tables.stinger_policies);
    owned.ir.tables.stinger_policies = stinger;
    stinger[0].duck_preset = 1;
    try std.testing.expectError(error.InvalidReference, adapter.validate(owned.ir.metadata, owned.ir.tables));
    stinger[0].duck_preset = 0;
    stinger[0].provenance[0] = .asset;
    try std.testing.expectError(error.InvalidRecord, adapter.validate(owned.ir.metadata, owned.ir.tables));
    stinger[0].provenance[0] = .release;
    const inputs = try allocator.dupe(s.AcousticPolicyInput, owned.ir.tables.acoustic_policy_inputs);
    owned.ir.tables.acoustic_policy_inputs = inputs;
    inputs[0].quantize_intervals = 65537;
    try std.testing.expectError(error.InvalidRecord, adapter.validate(owned.ir.metadata, owned.ir.tables));
    inputs[0].quantize_intervals = 256;
    inputs[0].maximum_q16 = inputs[0].minimum_q16;
    try std.testing.expectError(error.InvalidRecord, adapter.validate(owned.ir.metadata, owned.ir.tables));
}
test "automation duck preset validates actual DSP limits without treating sidechains as presets" {
    try std.testing.expectError(error.InvalidRecord, adapter.duckTarget(.{ .attack_frames = 48001 }, 1));
    try std.testing.expectError(error.InvalidRecord, adapter.duckTarget(.{ .hold_frames = 480001 }, 1));
    try std.testing.expectError(error.InvalidRecord, adapter.duckTarget(.{ .release_frames = 480001 }, 1));
    try std.testing.expectError(error.InvalidRecord, adapter.duckTarget(.{ .reduction_db = 97 }, 1));
    const target = try adapter.duckTarget(.{ .attack_frames = 48000, .hold_frames = 480000, .release_frames = 480000, .reduction_db = 96 }, 1);
    try std.testing.expectEqual(@as(f32, 96), target.reduction_db);
}
