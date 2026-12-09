//! Wire-only isolation tests. Real compilation/runtime/PCM are separate witnesses.
const std = @import("std");
const wire = @import("sme-scene-constant-tempo-stinger-sidechain-bundle-v1");
const old = @import("sme-scene-sidechain-bundle-v1");
const t = std.testing;
fn manifest(bpm: u32) wire.Manifest {
    const hash = wire.scene.Hash.of("fixture");
    return .{ .schema = wire.schema, .profile = wire.profile, .bpm = bpm, .dsp_contract_version = wire.dsp_contract_version, .dsp_contract_sha256 = wire.dspContractHash(), .project = .{ .file = "project.toml", .bytes = 1, .sha256 = hash }, .sidechain = .{ .file = "sidechain.json", .bytes = 1, .sha256 = hash }, .overlay = .{ .file = "overlay.json", .bytes = 1, .sha256 = hash }, .audio = .{ .file = "overlay.wav", .bytes = 1, .sha256 = hash }, .scene_manifest = .{ .file = "scene/manifest.json", .bytes = 1, .sha256 = hash }, .trigger_at_frame = 2048, .max_real_voices = 9, .max_groups = 3, .max_stingers = 1 };
}
fn rejected(value: wire.Manifest) !void {
    const bytes = try std.json.Stringify.valueAlloc(t.allocator, value, .{});
    defer t.allocator.free(bytes);
    if (wire.parseManifest(t.allocator, bytes)) |parsed| {
        parsed.deinit();
        return error.ExpectedRefusal;
    } else |_| {}
}
test "independent sidechain envelope retains five exact BPM roles, including nonlegacy explicit120" {
    for ([_]u32{ 120, 125, 128, 144, 150 }) |bpm| {
        const bytes = try std.json.Stringify.valueAlloc(t.allocator, manifest(bpm), .{});
        defer t.allocator.free(bytes);
        const parsed = try wire.parseManifest(t.allocator, bytes);
        defer parsed.deinit();
        try t.expectEqual(bpm, parsed.value.bpm);
        if (old.parseManifest(t.allocator, bytes)) |legacy| {
            legacy.deinit();
            return error.LegacyAcceptedNewRole;
        } else |_| {}
    }
}
test "new sidechain role rejects unsupported BPM, old role, DSP and voice substitutions" {
    try rejected(manifest(121));
    var m = manifest(128);
    m.schema = old.schema;
    try rejected(m);
    m = manifest(128);
    m.profile = old.profile;
    try rejected(m);
    m = manifest(128);
    m.dsp_contract_sha256 = wire.scene.Hash.of("different DSP");
    try rejected(m);
    m = manifest(128);
    m.dsp_contract_version += 1;
    try rejected(m);
    m = manifest(128);
    m.max_real_voices = 8;
    try rejected(m);
    m = manifest(128);
    m.trigger_at_frame = 2049;
    try rejected(m);
}
test "BPM JSON token and complete ten-file inventory are strict" {
    const bytes = try std.json.Stringify.valueAlloc(t.allocator, manifest(128), .{});
    defer t.allocator.free(bytes);
    const string = try std.mem.replaceOwned(u8, t.allocator, bytes, "\"bpm\":128", "\"bpm\":\"128\"");
    defer t.allocator.free(string);
    try t.expectError(error.InvalidSidechainEnvelope, wire.parseManifest(t.allocator, string));
    try wire.verifyInventory(&wire.inventory);
    try t.expectError(error.InvalidSidechainInventory, wire.verifyInventory(wire.inventory[0..9]));
    var duplicate = wire.inventory;
    duplicate[9] = duplicate[8];
    try t.expectError(error.InvalidSidechainInventory, wire.verifyInventory(&duplicate));
}
test "DSP contract is exactly old fixed zero-smoothing contract, not the other resident bus profile" {
    try t.expect(wire.dspContractHash().eql(old.dspContractHash()));
    try t.expectEqual(@as(u32, 0), wire.sidechain.Fixed.attack_frames);
    try t.expectEqual(@as(u32, 0), wire.sidechain.Fixed.release_frames);
    try t.expectEqual(@as(u32, 0), wire.sidechain.Fixed.lookahead_frames);
}
