const std = @import("std");
const wire = @import("sme-authored-scene-bundle-v1");
const mandatory = wire.mandatory;
const verifyInventory = wire.verifyInventory;
const payload = wire.payload;
const Manifest = wire.Manifest;
const parseManifest = wire.parseManifest;

test "authored inventory is explicit and never silently drops composition" {
    try verifyInventory(&mandatory, false, false);
    try std.testing.expectError(error.InvalidAuthoredInventory, verifyInventory(&mandatory, true, false));
    try std.testing.expectError(error.InvalidAuthoredInventory, verifyInventory(&mandatory, false, true));
    const complete = mandatory ++ .{ "overlay.json", "overlay.wav", "sidechain.json" };
    try verifyInventory(&complete, true, true);
    var duplicate = complete;
    duplicate[9] = "overlay.json";
    try std.testing.expectError(error.InvalidAuthoredInventory, verifyInventory(&duplicate, true, true));
}

test "authored manifest requires explicit scope and native integer JSON tokens" {
    const a = std.testing.allocator;
    const p = payload("fixture", "x");
    const manifest: Manifest = .{ .project = p, .policy = p, .bank = p, .timing = p, .script = p, .provenance = p };
    const bytes = try std.json.Stringify.valueAlloc(a, manifest, .{});
    defer a.free(bytes);
    var valid = try parseManifest(a, bytes);
    valid.deinit();
    const text_number = try std.mem.replaceOwned(u8, a, bytes, "\"bytes\":1", "\"bytes\":\"1\"");
    defer a.free(text_number);
    try std.testing.expectError(error.InvalidAuthoredManifest, parseManifest(a, text_number));
    const missing = try std.mem.replaceOwned(u8, a, bytes, ",\"runtime_qualified\":false", "");
    defer a.free(missing);
    try std.testing.expectError(error.InvalidAuthoredManifest, parseManifest(a, missing));
    var upgraded = manifest;
    upgraded.runtime_qualified = true;
    const claim = try std.json.Stringify.valueAlloc(a, upgraded, .{});
    defer a.free(claim);
    try std.testing.expectError(error.InvalidAuthoredManifest, parseManifest(a, claim));
}
