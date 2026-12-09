//! New required typed-policy pass and source-bound authority only.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const compiler = @import("sme-compiler");
const producer = @import("sme-music-policy-compiler");
const fixture = @import("sme-music-policy-fixture");
const audio = @import("bugu_audio");
const a = std.testing.allocator;
test "actual required pass resolves per-field asset platform release and owns report" {
    const session = try fixture.Session.create(a, true);
    try session.attach();
    var built = try session.build();
    defer built.deinit();
    try std.testing.expectEqual(@as(usize, 5), session.reads);
    session.deinit();
    const report = built.report.music_policy;
    try std.testing.expectEqual(@as(u16, 12), report.policy_configs[0].max_stingers);
    try std.testing.expectEqual(s.PolicyOrigin.platform, report.policy_configs[0].origin);
    const stinger = report.stinger_policies[0];
    try std.testing.expectEqual(@as(u64, 12345), stinger.deadline_frames);
    try std.testing.expectEqual(s.PolicyOrigin.asset, stinger.provenance[3]);
    try std.testing.expectEqual(@as(u8, 4), stinger.priority);
    try std.testing.expectEqual(s.PolicyOrigin.platform, stinger.provenance[6]);
    try std.testing.expectEqual(@as(u64, 4800), stinger.repeat_frames);
    try std.testing.expectEqual(s.PolicyOrigin.release, stinger.provenance[2]);
    const input = report.acoustic_policy_inputs[0];
    try std.testing.expectEqual(@as(i32, 16384), input.neutral_q16);
    try std.testing.expectEqual(s.PolicyOrigin.asset, input.provenance[3]);
    try std.testing.expectEqual(@as(u64, 2400), input.attack_frames);
    try std.testing.expectEqual(@as(u32, 256), input.quantize_intervals);
}
test "missing required policy pass fails before real media reads" {
    const session = try fixture.Session.create(a, true);
    defer session.deinit();
    try session.attach();
    session.registry.passes[@intFromEnum(compiler.Pass.music_policy)] = null;
    try std.testing.expectError(error.MissingRequiredPass, session.build());
    try std.testing.expectEqual(@as(usize, 0), session.reads);
}
test "capability alone and raw derived policy TOML cannot bypass typed source handoff" {
    const session = try fixture.Session.create(a, true);
    defer session.deinit();
    try std.testing.expectError(error.InvalidSource, session.build());
    try std.testing.expectEqual(@as(usize, 0), session.reads);
    inline for (bank.music_policy_adapter.fields) |field| {
        const text = "schema=\"bugu.music.source/v1\"\ngeneration=1\ninitial_state=\"x\"\nprofile=\"x\"\n[[" ++ field ++ "]]\nid=\"forged\"\n";
        try std.testing.expectError(error.UnknownField, compiler.parse(a, text));
    }
}
test "typed handoff cannot supply generated records or omit capability" {
    const session = try fixture.Session.create(a, false);
    defer session.deinit();
    try std.testing.expectError(error.InvalidSource, producer.attach(&session.ast, .{ .sample_rate = 48000 }));
    session.ast.metadata.required_capabilities |= s.bit(.music_policy_v1);
    session.ast.tables.policy_configs = &.{.{}};
    try std.testing.expectError(error.InvalidSource, producer.attach(&session.ast, .{ .sample_rate = 48000 }));
}
test "mandatory final recomputation catches changed resolved value and provenance" {
    const session = try fixture.Session.create(a, true);
    defer session.deinit();
    try session.attach();
    var owned = try session.registry.compileAST(a, &session.ast);
    defer owned.deinit();
    const rows = try owned.arena.allocator().dupe(s.StingerPolicy, owned.ir.tables.stinger_policies);
    owned.ir.tables.stinger_policies = rows;
    rows[0].repeat_frames += 1;
    try std.testing.expectError(error.InvalidRecord, compiler.policy_source.validateProduced(a, session.ast.music_policy, session.ast.metadata, session.ast.tables, owned.ir));
    rows[0].repeat_frames -= 1;
    rows[0].provenance[2] = .asset;
    try std.testing.expectError(error.InvalidRecord, compiler.policy_source.validateProduced(a, session.ast.music_policy, session.ast.metadata, session.ast.tables, owned.ir));
}
test "input rate version invalid range and explicit null duck are source checked" {
    const session = try fixture.Session.create(a, true);
    defer session.deinit();
    try std.testing.expectError(error.InvalidSampleRate, producer.attach(&session.ast, .{ .sample_rate = 44100 }));
    try std.testing.expectError(error.InvalidRecord, producer.attach(&session.ast, .{ .version = 2, .sample_rate = 48000 }));
    try session.attach();
    const source = &session.ast.music_policy.?;
    const stingers = try session.ast.arena.allocator().dupe(producer.source.Stinger, source.stingers);
    stingers[0].overrides.duck_preset = @as(?u64, null);
    source.stingers = stingers;
    var built = try session.build();
    defer built.deinit();
    try std.testing.expectEqual(s.none, built.report.music_policy.stinger_policies[0].duck_preset);
    try std.testing.expectEqual(s.PolicyOrigin.asset, built.report.music_policy.stinger_policies[0].provenance[8]);
}
test "new policy bank is rejected by production owner before context mutation" {
    const session = try fixture.Session.create(a, true);
    defer session.deinit();
    try session.attach();
    var built = try session.build();
    defer built.deinit();
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = audio.RuntimeRenderer.init(control, 48000);
    const generation = control.scheduled.asset_generation;
    try std.testing.expectError(error.UnsupportedCapability, audio.music.MusicRuntime.create(a, control, renderer, built.bytes, .{ .context = 1501, .seed = 7, .quantum_frames = 256 }));
    try std.testing.expect(control.music_runtime == null and renderer.music_trace == null);
    try std.testing.expectEqual(generation, control.scheduled.asset_generation);
    try std.testing.expectEqual(@as(u64, 0), control.scheduled.context_id);
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().live_instances);
    try control.destroy();
}

test "resolved acoustic inputs reject duplicate kinds parameters and nonnormalized destinations" {
    const session = try fixture.Session.create(a, true);
    defer session.deinit();
    try session.attach();
    var owned = try session.registry.compileAST(a, &session.ast);
    defer owned.deinit();
    const arena = owned.arena.allocator();
    const rows = try arena.alloc(s.AcousticPolicyInput, 2);
    rows[0] = owned.ir.tables.acoustic_policy_inputs[0];
    rows[1] = rows[0];
    const profiles = try arena.dupe(s.AcousticPolicyProfile, owned.ir.tables.acoustic_policy_profiles);
    profiles[0].inputs.count = 2;
    owned.ir.tables.acoustic_policy_profiles = profiles;
    owned.ir.tables.acoustic_policy_inputs = rows;
    try std.testing.expectError(error.InvalidRecord, bank.music_policy_adapter.validate(owned.ir.metadata, owned.ir.tables));
    rows[1].input = .room;
    try std.testing.expectError(error.InvalidReference, bank.music_policy_adapter.validate(owned.ir.metadata, owned.ir.tables));
    profiles[0].inputs.count = 1;
    owned.ir.tables.acoustic_policy_inputs = rows[0..1];
    const parameters = try arena.dupe(s.Parameter, owned.ir.tables.parameters);
    parameters[0].maximum = 2;
    owned.ir.tables.parameters = parameters;
    try std.testing.expectError(error.InvalidRecord, bank.music_policy_adapter.validate(owned.ir.metadata, owned.ir.tables));
}

test "source-bound references cannot be rebound to another named destination" {
    const session = try fixture.Session.create(a, true);
    defer session.deinit();
    try session.attach();
    var owned = try session.registry.compileAST(a, &session.ast);
    defer owned.deinit();
    const parameters = try owned.arena.allocator().dupe(s.Parameter, owned.ir.tables.parameters);
    parameters[0].key = owned.ir.tables.buses[0].key;
    owned.ir.tables.parameters = parameters;
    try std.testing.expectError(error.InvalidReference, compiler.policy_source.validateProduced(a, session.ast.music_policy, session.ast.metadata, session.ast.tables, owned.ir));
}

test "final asset global cap and stinger polyphony resolve before actual policy validation" {
    const session = try fixture.Session.create(a, true);
    defer session.deinit();
    try session.attach();
    const source = &session.ast.music_policy.?;
    source.platform.max_stingers = 16;
    source.platform.stinger.max_polyphony = 12;
    source.max_stingers = 8;
    const stingers = try session.ast.arena.allocator().dupe(producer.source.Stinger, source.stingers);
    stingers[0].overrides.max_polyphony = 4;
    source.stingers = stingers;
    // The complete pure resolver already accepts this final policy. The actual
    // Registry must not validate inherited polyphony12 against an intermediate8.
    const expected = try producer.source.defaults.compile(48000, source.platform, .{ .max_stingers = 8, .stinger = stingers[0].overrides });
    try std.testing.expectEqual(@as(u16, 4), expected.stinger.value.max_polyphony);
    var built = try session.build();
    defer built.deinit();
    const report = built.report.music_policy;
    try std.testing.expectEqual(@as(u16, 8), report.policy_configs[0].max_stingers);
    try std.testing.expectEqual(s.PolicyOrigin.asset, report.policy_configs[0].origin);
    try std.testing.expectEqual(@as(u16, 4), report.stinger_policies[0].max_polyphony);
    try std.testing.expectEqual(s.PolicyOrigin.asset, report.stinger_policies[0].provenance[1]);
    try std.testing.expectEqual(@as(u8, 4), report.stinger_policies[0].priority);
    try std.testing.expectEqual(s.PolicyOrigin.platform, report.stinger_policies[0].provenance[6]);
    try std.testing.expectEqual(@as(usize, 1), report.acoustic_policy_inputs.len);
    var loaded = try bank.MusicBank.load(a, built.bytes);
    defer loaded.deinit();
    var consumer = try bank.music_policy_adapter.Owned.init(a, loaded.metadata, loaded.tables, 48000);
    defer consumer.deinit();
    try std.testing.expectEqual(@as(u16, 8), consumer.max_stingers);
    try std.testing.expectEqual(@as(u16, 4), consumer.stingers[0].policy.max_polyphony);
}

test "actual acoustic input resolves asset range before validating inherited bounds" {
    const session = try fixture.Session.create(a, true);
    defer session.deinit();
    try session.attach();
    const source = &session.ast.music_policy.?;
    source.platform.inputs[0].minimum_q16 = 70000;
    const profiles = try session.ast.arena.allocator().dupe(producer.source.Profile, source.profiles);
    const inputs = try session.ast.arena.allocator().dupe(producer.source.Input, profiles[0].inputs);
    inputs[0].overrides.maximum_q16 = 131072;
    inputs[0].overrides.neutral_q16 = 96000;
    profiles[0].inputs = inputs;
    source.profiles = profiles;
    var built = try session.build();
    defer built.deinit();
    const actual = built.report.music_policy.acoustic_policy_inputs[0];
    try std.testing.expectEqual(@as(i32, 70000), actual.minimum_q16);
    try std.testing.expectEqual(s.PolicyOrigin.platform, actual.provenance[1]);
    try std.testing.expectEqual(@as(i32, 131072), actual.maximum_q16);
    try std.testing.expectEqual(s.PolicyOrigin.asset, actual.provenance[2]);
    try std.testing.expectEqual(@as(i32, 96000), actual.neutral_q16);
    try std.testing.expectEqual(s.PolicyOrigin.asset, actual.provenance[3]);
    try std.testing.expectEqual(@as(usize, 1), built.report.music_policy.stinger_policies.len);
}

test "domain scoped producer still rejects invalid final stinger acoustic and empty global config" {
    const session = try fixture.Session.create(a, true);
    defer session.deinit();
    try session.attach();
    const source = &session.ast.music_policy.?;
    source.platform.max_stingers = 16;
    source.platform.stinger.max_polyphony = 12;
    source.max_stingers = 8;
    const stingers = try session.ast.arena.allocator().dupe(producer.source.Stinger, source.stingers);
    stingers[0].overrides.max_polyphony = 9;
    source.stingers = stingers;
    try std.testing.expectError(error.InvalidRecord, session.build());
    stingers[0].overrides.max_polyphony = 4;
    const profiles = try session.ast.arena.allocator().dupe(producer.source.Profile, source.profiles);
    const inputs = try session.ast.arena.allocator().dupe(producer.source.Input, profiles[0].inputs);
    inputs[0].overrides.minimum_q16 = 65536;
    profiles[0].inputs = inputs;
    source.profiles = profiles;
    try std.testing.expectError(error.InvalidRecord, session.build());
    source.stingers = &.{};
    source.profiles = &.{};
    source.max_stingers = 0;
    try std.testing.expectError(error.InvalidRecord, session.build());
}
