//! Private genuine candidate checks, not owner transition authority.
const std = @import("std");
const audio = @import("bugu_audio");
const fixture = @import("sme-optional-resident-owner-fixture");
const plain_fixture = @import("sme-runtime-v1-fixture").source;
const t = std.testing;
const a = t.allocator;
const Generation = std.meta.Child(std.meta.Child(@FieldType(audio.music.MusicRuntime, "generation")));
const Registry = std.meta.Child(std.meta.Child(@FieldType(Generation, "registry")));
const frontier: Generation.ResidentFrontier = .{ .render_frame = 4096, .transport_epoch = 7, .device_epoch = 3 };
fn fresh(built: *const fixture.Built, id: u64) !*Generation {
    const bindings = fixture.bindings();
    const admission = try audio.runtime.virtual_voice.admitWithPlatform(built.platform, built.profile);
    const result = try Generation.prepareContentResidentOptionalLayers(a, built.bytes, .{ .bindings = &bindings }, admission);
    errdefer result.destroy();
    try result.assignRuntimeIdentity(id);
    try result.activate(.{ .context = 1, .seed = 17, .quantum_frames = fixture.quantum });
    return result;
}
fn reference(id: u64) audio.music.MusicBankRefV1 {
    return .{ .context = 1, .handle = .{ .index = 0, .generation = 2 }, .asset_generation = id };
}

test "genuine optional candidate uses explicit frontier then real registration and prevalidated layer adoption" {
    var built = try fixture.build(a);
    defer built.deinit();
    const value = try fresh(&built, 33);
    defer value.destroy();
    const registry = try a.create(Registry);
    defer a.destroy(registry);
    registry.* = .{};
    const owner = value.layer_owner.?;
    try value.validateResidentStagePlatform(try audio.runtime.virtual_voice.admitWithPlatform(built.platform, built.profile));
    try t.expectError(error.UnsupportedCapability, value.prepareResidentFrontier(frontier));
    const token = try value.prepareResidentOptionalFrontier(frontier);
    try t.expectError(error.InvalidState, value.validateResidentFrontier(token));
    try value.validateResidentOptionalFrontier(token);
    const before_value = value.director.?.parameters[0].value;
    try owner.validatePreparedAdoption(&value.loaded, reference(33), 33);
    const handle = try registry.adoptInitial(value, .{ .build_id = value.director.?.bank_build_id, .content_hash = value.loaded.content_hash }, @enumFromInt(33));
    value.applyResidentOptionalFrontier(token);
    value.registered(registry, handle);
    defer value.withdraw();
    owner.adoptPrepared(&value.loaded, reference(33), 33);
    try t.expectEqual(reference(33), owner.reference.?);
    try t.expectEqual(@as(u64, 33), owner.runtime_generation);
    try t.expectEqual(frontier.render_frame, value.director.?.current_frame);
    try t.expectEqual(frontier.render_frame, value.director.?.parameters[0].start_frame);
    try t.expectEqual(before_value, value.director.?.parameters[0].value);
    try t.expectEqual(frontier.transport_epoch, value.transport.transport_epoch);
    try t.expectEqual(frontier.device_epoch, value.transport.device_epoch);
    try t.expectEqual(@as(u64, 0), try value.transport.elapsedAt(frontier.render_frame));
    try t.expectError(error.InvalidState, value.prepareResidentOptionalFrontier(frontier));
    try t.expectError(error.InvalidState, owner.validatePreparedAdoption(&value.loaded, reference(33), 33));
}

test "optional frontier token rejects stale foreign and plain misuse without advancing candidate" {
    var built = try fixture.build(a);
    defer built.deinit();
    const one = try fresh(&built, 41);
    defer one.destroy();
    const two = try fresh(&built, 42);
    defer two.destroy();
    const old = try one.prepareResidentOptionalFrontier(frontier);
    try t.expectError(error.Overflow, one.prepareResidentOptionalFrontier(.{ .render_frame = std.math.maxInt(u64), .transport_epoch = 7, .device_epoch = 3 }));
    try one.validateResidentOptionalFrontier(old);
    const current = try one.prepareResidentOptionalFrontier(.{ .render_frame = 8192, .transport_epoch = 8, .device_epoch = 3 });
    try t.expectError(error.InvalidState, one.validateResidentOptionalFrontier(old));
    try t.expectError(error.InvalidState, two.validateResidentOptionalFrontier(current));
    try t.expectError(error.InvalidState, one.validateResidentFrontier(current));
    try t.expectEqual(@as(u64, 0), one.director.?.current_frame);
    try t.expectEqual(@as(u64, 0), one.transport.anchor_render);
}

test "actual bank Platform identity is checked separately from optional content admission" {
    var built = try fixture.build(a);
    defer built.deinit();
    var other = try fixture.buildDifferentPlatform(a);
    defer other.deinit();
    const value = try fresh(&built, 51);
    defer value.destroy();
    const correct = try audio.runtime.virtual_voice.admitWithPlatform(built.platform, built.profile);
    const wrong = try audio.runtime.virtual_voice.admitWithPlatform(other.platform, other.profile);
    try value.validateResidentStagePlatform(correct);
    try t.expectError(error.ProfileMismatch, value.validateResidentStagePlatform(wrong));
    try t.expectEqual(@as(u64, 0), value.director.?.current_frame);
    // Real ordinary plain preparation remains a separate, unchanged API.
    const bytes = try plain_fixture.build(a);
    defer a.free(bytes);
    const plain = try Generation.prepareContentCrossfade(a, bytes, false, .disabled, .{}, .full_span, false, .{});
    defer plain.destroy();
    try plain.assignRuntimeIdentity(52);
    try plain.activate(.{ .context = 1, .seed = 17, .quantum_frames = fixture.quantum });
    // This legacy bank's authored Platform is deliberately different from the
    // actual optional admission. The generic stage check must reject it too,
    // not skip Platform validation merely because this candidate is plain.
    try t.expectError(error.ProfileMismatch, plain.validateResidentStagePlatform(correct));
    try t.expectError(error.UnsupportedCapability, plain.prepareResidentOptionalFrontier(frontier));
    _ = try plain.prepareResidentFrontier(frontier);
}

test "optional layer adoption validates future identity before any assignment" {
    var built = try fixture.build(a);
    defer built.deinit();
    const value = try fresh(&built, 61);
    defer value.destroy();
    const owner = value.layer_owner.?;
    var invalid = reference(61);
    invalid.asset_generation = 62;
    try t.expectError(error.InvalidState, owner.validatePreparedAdoption(&value.loaded, invalid, 61));
    invalid = reference(61);
    invalid.context = 0;
    try t.expectError(error.InvalidState, owner.validatePreparedAdoption(&value.loaded, invalid, 61));
    try t.expect(owner.reference == null);
    try t.expectEqual(@as(u64, 0), owner.runtime_generation);
    try owner.validatePreparedAdoption(&value.loaded, reference(61), 61);
}

test "corruption probes refuse optional ownership counters without reading undefined scratch" {
    var built = try fixture.build(a);
    defer built.deinit();
    const value = try fresh(&built, 71);
    defer value.destroy();
    const owner = value.layer_owner.?;
    // Explicit corruption-only negative probes; no fabricated runtime success.
    owner.instance_count = 1;
    defer owner.instance_count = 0;
    try t.expectError(error.InvalidState, value.prepareResidentOptionalFrontier(frontier));
    owner.instance_count = 0;
    value.layer_controller_leases = 1;
    defer value.layer_controller_leases = 0;
    try t.expectError(error.InvalidState, value.prepareResidentOptionalFrontier(frontier));
    value.layer_controller_leases = 0;
    owner.runtime_generation = 71;
    defer owner.runtime_generation = 0;
    try t.expectError(error.InvalidState, value.prepareResidentOptionalFrontier(frontier));
    owner.runtime_generation = 0;
    const scratch = value.layer_director_scratch;
    value.layer_director_scratch = null;
    defer value.layer_director_scratch = scratch;
    try t.expectError(error.InvalidState, value.prepareResidentOptionalFrontier(frontier));
    value.layer_director_scratch = scratch;
    _ = try value.prepareResidentOptionalFrontier(frontier);
}
