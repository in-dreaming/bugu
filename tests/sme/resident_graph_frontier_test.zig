//! Private fresh graph candidate primitive, never owner/graph-install authority.
const std = @import("std");
const audio = @import("bugu_audio");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const producer = @import("sme-music-policy-compiler");
const pf = @import("sme-music-policy-fixture");
const base = @import("sme-bus-bank-fixture");
const plain_fixture = @import("sme-runtime-v1-fixture").source;
const t = std.testing;
const a = t.allocator;
const Generation = std.meta.Child(std.meta.Child(@FieldType(audio.music.MusicRuntime, "generation")));
const Registry = std.meta.Child(std.meta.Child(@FieldType(Generation, "registry")));
const frontier: Generation.ResidentFrontier = .{ .render_frame = 8192, .transport_epoch = 7, .device_epoch = 3 };

fn build() !compiler.BuildResult {
    const session = try pf.Session.create(a, false);
    defer session.deinit();
    const source = try base.stereoSource(a, audio.runtime.channel_layout.mono);
    defer a.free(source);
    const ast = try compiler.parse(a, source);
    session.ast.deinit();
    session.ast = ast;
    session.ast.metadata.required_capabilities |= bank.schema.bit(.music_policy_v1);
    const allocator = session.ast.arena.allocator();
    const cues = try allocator.dupe(bank.schema.Cue, session.ast.tables.cues);
    cues[4].kind = .stinger;
    session.ast.tables.cues = cues;
    // Author a real typed Platform hash before ordinary compiler validation;
    // never transplant a decoded bank's foreign string-table index.
    const platforms = try allocator.dupe(bank.schema.Platform, session.ast.tables.platforms);
    platforms[session.ast.metadata.profile].profile_hash = audio.runtime.virtual_voice.platformHash(platforms[session.ast.metadata.profile]);
    session.ast.tables.platforms = platforms;
    const rows = [_]producer.source.Stinger{.{ .key = cues[4].key, .segment = 2, .cue = 4, .overrides = .{} }};
    try producer.attach(&session.ast, .{ .sample_rate = 48000, .max_stingers = 4, .platform = .{ .stinger = .{ .sync = .immediate, .conflict = .@"defer", .max_polyphony = 1, .repeat_frames = 0, .deadline_frames = 20000, .duck_preset = @as(?u64, null) } }, .stingers = &rows });
    return session.build();
}
fn fresh(bytes: []const u8, identity: u64) !*Generation {
    const value = try Generation.prepareContentCrossfade(a, bytes, false, .resident_stinger_v1, .{}, .full_span, false, .{});
    errdefer value.destroy();
    try value.assignRuntimeIdentity(identity);
    try value.activate(.{ .context = 1, .seed = 17, .quantum_frames = 64 });
    return value;
}

test "real resident graph policy candidate preserves fresh state through frontier and actual registration" {
    var built = try build();
    defer built.deinit();
    const value = try fresh(built.bytes, 33);
    defer value.destroy();
    try t.expect(value.loaded.bus_graph != null and value.policies != null);
    try t.expectEqual(@as(usize, 1), value.stinger_history.len);
    const owned = value.policies.?;
    try t.expectEqual(@as(u16, 4), owned.max_stingers);
    try t.expectError(error.UnsupportedCapability, value.prepareResidentFrontier(frontier));
    try t.expectError(error.UnsupportedCapability, value.prepareResidentOptionalFrontier(frontier));
    const token = try value.prepareResidentGraphFrontier(frontier);
    try value.validateResidentGraphFrontier(token);
    const registry = try a.create(Registry);
    defer a.destroy(registry);
    registry.* = .{};
    const handle = try registry.adoptInitial(value, .{ .build_id = value.director.?.bank_build_id, .content_hash = value.loaded.content_hash }, @enumFromInt(33));
    value.applyResidentGraphFrontier(token);
    value.registered(registry, handle);
    var registered = true;
    defer if (registered) value.withdraw();
    try t.expectEqual(frontier.render_frame, value.director.?.current_frame);
    try t.expectEqual(frontier.render_frame, value.director.?.last_commit_frame);
    try t.expectEqual(frontier.transport_epoch, value.director.?.transport_epoch);
    try t.expectEqual(frontier.transport_epoch, value.transport.transport_epoch);
    try t.expectEqual(frontier.device_epoch, value.transport.device_epoch);
    try t.expectEqual(@as(u64, 0), try value.transport.elapsedAt(frontier.render_frame));
    try t.expect(value.stinger_history[0].last == null);
    try t.expectEqual(owned.stingers.ptr, value.policies.?.stingers.ptr);
    try t.expectEqual(owned.generation, value.policies.?.generation);
    try t.expectError(error.InvalidState, value.prepareResidentGraphFrontier(frontier));
    value.withdraw();
    registered = false;
    // Genuine registry withdrawal cannot turn an already registered binding
    // back into a candidate. No bool reset or synthetic new incarnation.
    try t.expectError(error.InvalidState, value.prepareResidentGraphFrontier(frontier));
}

test "graph frontier proposals reject stale foreign wrong kind and overflowing coordinates without timeline mutation" {
    var built = try build();
    defer built.deinit();
    const one = try fresh(built.bytes, 41);
    defer one.destroy();
    const two = try fresh(built.bytes, 42);
    defer two.destroy();
    const old = try one.prepareResidentGraphFrontier(frontier);
    try t.expectError(error.Overflow, one.prepareResidentGraphFrontier(.{ .render_frame = std.math.maxInt(u64), .transport_epoch = 7, .device_epoch = 3 }));
    try one.validateResidentGraphFrontier(old);
    try t.expectError(error.InvalidState, one.prepareResidentGraphFrontier(.{ .render_frame = 64, .transport_epoch = 1, .device_epoch = 3 }));
    try one.validateResidentGraphFrontier(old);
    try t.expectError(error.InvalidState, one.prepareResidentGraphFrontier(.{ .render_frame = 64, .transport_epoch = 7, .device_epoch = 0 }));
    try one.validateResidentGraphFrontier(old);
    const current = try one.prepareResidentGraphFrontier(.{ .render_frame = 16384, .transport_epoch = 8, .device_epoch = 3 });
    try t.expectError(error.InvalidState, one.validateResidentGraphFrontier(old));
    try t.expectError(error.InvalidState, two.validateResidentGraphFrontier(current));
    try t.expectError(error.InvalidState, one.validateResidentFrontier(current));
    try t.expectError(error.InvalidState, one.validateResidentOptionalFrontier(current));
    try t.expectEqual(@as(u64, 0), one.director.?.current_frame);
    try t.expectEqual(@as(u64, 0), one.transport.anchor_render);
}

test "graph frontier verifies real typed bank Platform without granting profile through the admission" {
    var built = try build();
    defer built.deinit();
    const value = try fresh(built.bytes, 51);
    defer value.destroy();
    const platform = value.loaded.tables.platforms[value.loaded.metadata.profile];
    const profile: audio.runtime.virtual_voice.VoiceCapacityProfile = .{ .platform_id = platform.key.id, .platform_hash = platform.profile_hash, .segment_resident_limit_bytes = platform.resident_limit_bytes };
    const admission = try audio.runtime.virtual_voice.admitWithPlatform(platform, profile);
    try value.validateResidentStagePlatform(admission);
    var wrong_platform = platform;
    wrong_platform.max_grid_entries -= 1;
    wrong_platform.profile_hash = audio.runtime.virtual_voice.platformHash(wrong_platform);
    var wrong_profile = profile;
    wrong_profile.platform_hash = wrong_platform.profile_hash;
    const wrong = try audio.runtime.virtual_voice.admitWithPlatform(wrong_platform, wrong_profile);
    try t.expectError(error.ProfileMismatch, value.validateResidentStagePlatform(wrong));
    _ = try value.prepareResidentGraphFrontier(frontier);
    const bytes = try plain_fixture.build(a);
    defer a.free(bytes);
    const plain = try Generation.prepareContentCrossfade(a, bytes, false, .disabled, .{}, .full_span, false, .{});
    defer plain.destroy();
    try plain.assignRuntimeIdentity(52);
    try plain.activate(.{ .context = 1, .seed = 17, .quantum_frames = 64 });
    try t.expectError(error.UnsupportedCapability, plain.prepareResidentGraphFrontier(frontier));
    _ = try plain.prepareResidentFrontier(frontier);
}

test "graph frontier corruption probes reject mutated numeric policy and nonfresh stinger history" {
    var built = try build();
    defer built.deinit();
    const value = try fresh(built.bytes, 61);
    defer value.destroy();
    const token = try value.prepareResidentGraphFrontier(frontier);
    // Explicit negative corruption probes only, never fabricated execution.
    defer value.stinger_history[0].last = null;
    value.stinger_history[0].last = .{ .request_id = 1, .accepted_frame = 0 };
    try t.expectError(error.InvalidState, value.validateResidentGraphFrontier(token));
    value.stinger_history[0].last = null;
    const generation = value.policies.?.generation;
    defer value.policies.?.generation = generation;
    value.policies.?.generation += 1;
    try t.expectError(error.InvalidState, value.validateResidentGraphFrontier(token));
    value.policies.?.generation = generation;
    const policy = value.policies.?.stingers[0].policy;
    defer value.policies.?.stingers[0].policy = policy;
    value.policies.?.stingers[0].policy.repeat_frames += 1;
    try t.expectError(error.InvalidState, value.validateResidentGraphFrontier(token));
    value.policies.?.stingers[0].policy = policy;
    const count = value.policies.?.max_stingers;
    defer value.policies.?.max_stingers = count;
    value.policies.?.max_stingers -= 1;
    try t.expectError(error.InvalidState, value.validateResidentGraphFrontier(token));
    value.policies.?.max_stingers = count;
    try value.validateResidentGraphFrontier(token);
    try t.expectEqual(@as(u64, 0), value.director.?.current_frame);
}

test "graph frontier corruption probes refuse active planner Director and history length without reading scratch" {
    var built = try build();
    defer built.deinit();
    const value = try fresh(built.bytes, 71);
    defer value.destroy();
    const history = value.stinger_history;
    defer value.stinger_history = history;
    value.stinger_history = &.{};
    try t.expectError(error.InvalidState, value.prepareResidentGraphFrontier(frontier));
    value.stinger_history = history;
    defer value.director.?.current_frame = 0;
    value.director.?.current_frame = 1;
    try t.expectError(error.InvalidState, value.prepareResidentGraphFrontier(frontier));
    value.director.?.current_frame = 0;
    defer value.solver.?.last_plan_id = 0;
    value.solver.?.last_plan_id = 1;
    try t.expectError(error.InvalidState, value.prepareResidentGraphFrontier(frontier));
    value.solver.?.last_plan_id = 0;
    _ = try value.prepareResidentGraphFrontier(frontier);
}
