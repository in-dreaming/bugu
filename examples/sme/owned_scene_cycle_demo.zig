//! Lantern fixture adapter over the one shared bounded scene runner.
//! The shared extraction requires its own regression evidence.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const rt = audio.runtime;
const bundle = @import("sme-scene-bundle");
const runner = @import("sme-scene-bundle-runner");
const fade_frames: u32 = 6000;
const t = struct {
    fn expect(ok: bool) !void {
        if (!ok) return error.DemoContractFailed;
    }
};
const state_names = [_][]const u8{ "explore", "tension", "combat", "dialogue" };
const transition_names = [_][]const u8{ "explore-to-tension", "tension-to-combat", "combat-to-dialogue", "dialogue-to-explore" };
const state_ids = [_]music.MusicStateId{
    music.MusicStateId.fromName("explore") catch unreachable,
    music.MusicStateId.fromName("tension") catch unreachable,
    music.MusicStateId.fromName("combat") catch unreachable,
    music.MusicStateId.fromName("dialogue") catch unreachable,
};
const transition_ids = [_]u64{
    music.hashName("explore-to-tension") catch unreachable,
    music.hashName("tension-to-combat") catch unreachable,
    music.hashName("combat-to-dialogue") catch unreachable,
    music.hashName("dialogue-to-explore") catch unreachable,
};
const sound_names = [_][]const u8{ "explore-harmony", "explore-bass", "explore-motif", "explore-percussion", "tension-harmony", "tension-bass", "tension-motif", "tension-percussion", "combat-harmony", "combat-bass", "combat-motif", "combat-percussion", "dialogue-harmony", "dialogue-bass", "dialogue-motif", "dialogue-percussion" };
const sound_hashes = [_][]const u8{
    "ede2f4f9a85951f7d8515d3a034b18204425479756712b253c177995d3252272",
    "3c88f75469ef251dba8d3c28440f208fc3724c66a2dfe32e00974c04c08c32af",
    "d3214c12e595629a583a1e42d48997a7c4b6fbc61dc40f71a83125b95d4b0545",
    "a1b477aff2fbf80769df5f4ee5c678e4a1de52724bcce77767715b0c39af91ec",
    "cba19e54f4fa8dac970c4491b16b7a3217f8fce333081ff09acba1f53db989e0",
    "67308dc315b44c56abf558eb20ed452e319ae19a6ddc3de19035e8cd6f3ec65f",
    "17aeed15e6cfeb2c9dc9f6310a7db5f34ff5050764b1fc285d660ddc95ca81d1",
    "90bcf85cdbd5ce37764d94d162b0addc1c8085f54456aef41376314cd18d7737",
    "638c779b91c4af4f3f937a1a0ef26f0ec64fb2ec9e1a97ab4c6ebf57bd01a7b8",
    "7164a98b3c707ce0861284ab1b911dcec653a6732932be1948076260acbc857b",
    "70abf722d68b75321be9fea5a83ad2263591b402904148b0cf0ea3c14f8f2b16",
    "0a10675d160adf04fcc94d3ac8b8be90c5c391a53ea0c99599147d46c45f81e2",
    "a2547eec72cec9cec77b4126548d5f61c4f4fbe179438621f40158642a259d4e",
    "4426c434f52e298bbf812749b572c50d4d00843737783f24cb51bdd8051c88e2",
    "1d9a0e0ea3ae641d8b14106df2fe7bb630f0ff462e1bb3076039dd86f96bb102",
    "c2fbe465fcca634334e9cc4b3af76d2269e354b42b1690899ae2c6337724142a",
};
fn resolveFixture(allocator: std.mem.Allocator, io: std.Io, bank_bytes: []const u8, script_bytes: []const u8, manifest_bytes: ?[]const u8, diagnostic: *bundle.Diagnostic) !bundle.Resolved {
    var loaded_bank = try audio.assets.loadExplicit(io, allocator, .{ .compiled_music = bank_bytes });
    defer loaded_bank.deinit();
    const bank = &loaded_bank;
    if (manifest_bytes != null) return error.UnexpectedFixtureManifest;
    const loaded = switch (bank.*) {
        .compiled_music => |*value| value,
        else => return error.InvalidMusicBank,
    };
    const tables = loaded.tables;
    try t.expect(loaded.metadata.generation == 207);
    try t.expect(tables.platforms.len == 1 and loaded.metadata.profile == 0 and loaded.metadata.initial_state == 0 and loaded.bus_graph == null);
    try t.expect(tables.contexts.len == 0 and tables.logic.len == 0 and tables.instructions.len == 0 and tables.parameters.len == 0 and tables.curves.len == 0);
    try t.expect(tables.themes.len == 1 and tables.buses.len == 1 and tables.buses[0].gain_db == 0 and tables.buses[0].layout == .mono);
    try t.expect(tables.selectors.len == 4 and tables.candidates.len == 4 and tables.transitions.len == 4 and tables.transition_paths.len == 4);
    try t.expect(tables.sounds.len == 16 and tables.layers.len == 16 and tables.segments.len == 4 and tables.states.len == 4);
    for (tables.states, tables.selectors, tables.candidates, 0..) |state, selector, candidate, index| {
        try t.expect(state.key.id == state_ids[index].value() and state.selector == index);
        try t.expect(selector.kind == .fixed and selector.candidates.first == index and selector.candidates.count == 1);
        try t.expect(candidate.segment == index and candidate.condition == std.math.maxInt(u32));
    }
    try t.expect(tables.fill_steps.len == 0 and tables.fills.len == 1 and tables.fills[0].steps.count == 0 and tables.stinger_policies.len == 0);
    for (tables.transitions, tables.transition_paths, 0..) |transition, path, index| {
        const target = (index + 1) % 4;
        try t.expect(transition.key.id == transition_ids[index] and transition.fill == std.math.maxInt(u32) and transition.fade_ticks == 240 and transition.overlap_frames == fade_frames);
        try t.expect(transition.from == index and transition.to == target and transition.selector == target and transition.condition == std.math.maxInt(u32));
        try t.expect(transition.sync == .authored_exit_cue and transition.fallback == .reject and transition.compatibility == 24 and transition.paths.first == index and transition.paths.count == 1);
        try t.expect(path.transition == index and path.source_exit == index * 2 + 1 and path.target_entry == target * 2);
        try t.expect(path.fill == std.math.maxInt(u32) and path.handoff == .continuous);
        try t.expect(tables.cues[path.source_exit].frame == 96000 and tables.cues[path.source_exit].tail_frames == fade_frames and tables.cues[path.target_entry].frame == 0);
    }
    for (tables.layers, 0..) |layer, index| try t.expect(layer.required == 1 and layer.source_start == 0 and layer.gain_db == 0 and layer.gain_curve == std.math.maxInt(u32) and layer.bus == 0 and layer.sound == index and layer.segment == index / 4);
    for (tables.sounds, sound_names, sound_hashes) |sound, name, wanted_hash| {
        try t.expect(sound.key.id == try music.hashName(name) and sound.storage == .streaming);
        try t.expect(sound.frames == 384000 and sound.channels == 1 and sound.layout == .mono and sound.channel_mask == 4);
        try t.expect(tables.codecs[sound.codec].kind == .ogg_opus and sound.chunks.count > 0 and sound.seeks.count > 0);
        const imported = tables.import_reports[sound.import_report];
        try t.expect(std.mem.eql(u8, &std.fmt.bytesToHex(imported.source_hash, .lower), wanted_hash));
        try t.expect(imported.source_format == .wav_integer and imported.source_frames == 384000 and imported.source_sample_rate == 48000 and imported.target_sample_rate == 48000 and imported.bypass == 1);
    }
    const segment_names = [_][]const u8{ "explore-loop", "tension-loop", "combat-loop", "dialogue-loop" };
    for (tables.segments, segment_names) |segment, name| {
        try t.expect(segment.key.id == try music.hashName(name));
        try t.expect(segment.storage == .streaming and segment.frames == 384000 and segment.loop_start == 0 and segment.loop_end == 384000);
        try t.expect(segment.layers.count == 4);
    }
    const platform = tables.platforms[0];
    try t.expect(std.meta.eql(platform.profile_hash, rt.virtual_voice.platformHash(platform)));
    try t.expect(platform.key.name == 60 and std.mem.eql(u8, &std.fmt.bytesToHex(platform.profile_hash, .lower), "561c61a84b6db69479bf679cad9cdba7e3b11d29f05095219c5be233ec02b321"));
    try t.expect(platform.key.id == try music.hashName("lantern-owned-stage-v1"));
    try t.expect(platform.resident_limit_bytes == rt.streaming.release_profile.resident_limit_bytes);
    const spec: bundle.Spec = .{
        .schema = bundle.author_schema,
        .scenes = .{
            .{ .label = state_names[0], .state = state_names[0] },
            .{ .label = state_names[1], .state = state_names[1] },
            .{ .label = state_names[2], .state = state_names[2] },
            .{ .label = state_names[3], .state = state_names[3] },
        },
        .transitions = transition_names,
        .script = "scene-script.json",
    };
    return bundle.resolve(allocator, &spec, bank, script_bytes, diagnostic);
}
pub fn main(init: std.process.Init) void {
    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch std.process.exit(2);
    defer args.deinit();
    _ = args.skip();
    var next_arg = args.next();
    if (next_arg) |first| if (std.mem.eql(u8, first, "--check-allocator-leak-exit")) {
        if (args.next() != null) std.process.exit(2);
        runner.checkAllocatorLeakExit() catch |err| {
            std.debug.print("allocator leak exit check: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        std.process.exit(3);
    };
    var bank: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var script: ?[]const u8 = null;
    var invalid = false;
    while (next_arg) |arg| : (next_arg = args.next()) {
        if (std.mem.eql(u8, arg, "--bank") and bank == null) bank = args.next() orelse {
            invalid = true;
            break;
        } else if (std.mem.eql(u8, arg, "--output-dir") and output == null) output = args.next() orelse {
            invalid = true;
            break;
        } else if (std.mem.eql(u8, arg, "--script") and script == null) {
            script = args.next() orelse {
                invalid = true;
                break;
            };
        } else {
            invalid = true;
            break;
        }
    }
    if (invalid or bank == null or output == null or script == null) {
        std.debug.print("Usage: sme-owned-scene-cycle-demo --bank <compiled> --output-dir <fresh-directory> --script <versioned-json>\n", .{});
        std.process.exit(2);
    }
    const outcome = runner.execute(init, .{ .bank = bank.?, .output = output.?, .script = script.? }, .{ .resolve = resolveFixture, .legacy_fixture_quality = true }) catch |err| {
        std.debug.print("scene cycle demo failed: {s}; preserve partial artifacts\n", .{@errorName(err)});
        std.process.exit(1);
    };
    if (!outcome.passed) {
        std.debug.print("scene cycle demo failed; inspect report and partial WAV\n", .{});
        std.process.exit(1);
    }
    std.Io.File.stdout().writeStreamingAll(init.io, "sme-owned-scene-cycle-demo: PASS (bounded execution; independent oracle required)\n") catch std.process.exit(1);
}
