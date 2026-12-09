//! Pure bundle contract tests: zero Workers. One test builds one real existing
//! compiler fixture and loads its bank; no fake bank, runtime or filesystem IO.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const bundle = @import("sme-scene-bundle");
const audio = @import("bugu_audio");
const fixture = @import("sme-owned-scene-cycle-connected").f;
fn spec() bundle.Spec {
    return .{ .scenes = .{ .{ .label = "a", .state = "explore" }, .{ .label = "b", .state = "tension" }, .{ .label = "c", .state = "combat" }, .{ .label = "d", .state = "dialogue" } }, .transitions = .{ "explore-to-tension", "tension-to-combat", "combat-to-dialogue", "dialogue-to-explore" }, .script = "scene-script.json" };
}
fn encode(value: anytype) ![]u8 { return std.json.Stringify.valueAlloc(a, value, .{}); }
fn expectSpecFailure(value: bundle.Spec, field: []const u8, code: []const u8) !void {
    const data = try encode(value); defer a.free(data);
    var diag: bundle.Diagnostic = .{};
    try t.expectError(error.InvalidSceneBundle, bundle.parseSpec(a, data, &diag));
    try t.expectEqualStrings(field, diag.path()); try t.expectEqualStrings(code, diag.code);
}
test "scene spec owns parsed names and supports user labels" {
    const data = try encode(spec()); defer a.free(data);
    var parsed = try bundle.parseSpec(a, data, null); defer parsed.deinit();
    try t.expectEqualStrings("explore", parsed.value.scenes[0].state);
    var other = spec(); other.scenes[0].state = "自己的状态"; other.scenes[0].label = "user-start";
    const bytes = try encode(other); defer a.free(bytes);
    var owned = try bundle.parseSpec(a, bytes, null); defer owned.deinit();
    try t.expectEqualStrings("user-start", owned.value.scenes[0].label);
}
test "scene spec version reports exact field" { var value = spec(); value.schema = "v2"; try expectSpecFailure(value,"schema","unsupported_version"); }
test "scene spec unknown field reports its actual path" {
    const value = spec(); const data = try encode(.{ .schema=value.schema,.scenes=value.scenes,.transitions=value.transitions,.script=value.script,.surprise=true }); defer a.free(data);
    var diag: bundle.Diagnostic = .{}; try t.expectError(error.InvalidSceneBundle,bundle.parseSpec(a,data,&diag)); try t.expectEqualStrings("$.surprise",diag.path());
}
test "scene spec duplicate JSON keys cannot shadow schema" { try t.expectError(error.InvalidSceneBundle,bundle.parseSpec(a,"{\"schema\":\"x\",\"schema\":\"y\"}",null)); }
test "scene spec wrong JSON types fail rather than coercing IDs" {
    const value = spec(); const data = try encode(.{ .schema=value.schema,.scenes=value.scenes,.transitions=value.transitions,.script=10 }); defer a.free(data);
    try t.expectError(error.InvalidSceneBundle,bundle.parseSpec(a,data,null));
}
test "scene spec duplicate labels reject" { var value=spec(); value.scenes[1].label="a"; try expectSpecFailure(value,"scenes[1].label","duplicate_label"); }
test "scene spec duplicate states reject" { var value=spec(); value.scenes[1].state="explore"; try expectSpecFailure(value,"scenes[1].state","duplicate_state"); }
test "scene spec duplicate transitions reject" { var value=spec(); value.transitions[1]=value.transitions[0]; try expectSpecFailure(value,"transitions[1]","duplicate_transition"); }
test "scene labels retain bounded ASCII catalog contract" { var value=spec(); value.scenes[1].label="two words"; try expectSpecFailure(value,"scenes[1].label","invalid_label"); value.scenes[1].label="x" ** 33; try expectSpecFailure(value,"scenes[1].label","invalid_label"); }
test "scene bank names bound bytes and reject control characters" { var value=spec(); value.scenes[1].state="x" ** 256; try expectSpecFailure(value,"scenes[1].state","invalid_name"); value.scenes[1].state="bad\x00name"; try expectSpecFailure(value,"scenes[1].state","invalid_name"); }
test "scene relative path grammar rejects escapes and device aliases" {
    for ([_][]const u8{ "../script.json", "/script.json", "a//b", "a/./b", "a/../b", "C:script", "a\\b", "nul.json", "a/COM1.wav", "trailing./a", "a/" }) |path| { var value=spec(); value.script=path; try expectSpecFailure(value,"script","unsafe_relative_path"); }
    try t.expect(bundle.validatePath("scripts/two-cycles.json"));
}
test "scene spec byte budget rejects before decoding" { const data=try a.alloc(u8,bundle.max_manifest_bytes+1); defer a.free(data); @memset(data,' '); var diag:bundle.Diagnostic=.{}; try t.expectError(error.InvalidSceneBundle,bundle.parseSpec(a,data,&diag)); try t.expectEqualStrings("spec_too_large",diag.code); }
test "scene four-entry count is mandatory" { const value=spec(); const data=try encode(.{.schema=value.schema,.scenes=value.scenes[0..3],.transitions=value.transitions,.script=value.script}); defer a.free(data); var diag:bundle.Diagnostic=.{}; try t.expectError(error.InvalidSceneBundle,bundle.parseSpec(a,data,&diag)); try t.expectEqualStrings("scenes",diag.path()); }
fn script(allocator: std.mem.Allocator) ![]u8 {
    const Action=struct { action_id:u32,at_frame:u64,deadline_frame:u64,operation:[]const u8,scene:?[]const u8,expected:[]const u8="executed" };
    var actions:[10]Action=undefined;
    const labels=[_] []const u8{"a","b","c","d"};
    for (&actions,0..) |*action,i| action.*=.{.action_id=@intCast(i+1),.at_frame=if(i==0) 0 else @as(u64,@intCast(i))*1024,.deadline_frame=1048576,.operation=if(i==0) "start" else if(i==9) "stop" else "state",.scene=if(i==9) null else labels[i%4]};
    return std.json.Stringify.valueAlloc(allocator,.{.schema="bugu.sme.scene-cycle-script/v1",.actions=actions},.{});
}
test "one real compiler bank resolves initial authored order hashes IDs and source provenance without Workers" {
    try fixture.beginBudget(); defer fixture.endBudget();
    const bytes=try fixture.build(); defer fixture.a.free(bytes); // Exactly one compiler build.
    var loaded=try audio.assets.loadExplicit(t.io,fixture.a,.{.compiled_music=bytes}); defer loaded.deinit();
    const program=try script(fixture.a); defer fixture.a.free(program);
    const value=spec(); var diag:bundle.Diagnostic=.{};
    const actual=try bundle.resolve(fixture.a,&value,&loaded,program,&diag);
    try t.expectEqual(fixture.states,actual.state_ids); try t.expectEqual(fixture.transition_ids,actual.transition_ids);
    var altered=value; std.mem.swap(bundle.SceneSpec,&altered.scenes[0],&altered.scenes[1]);
    try t.expectError(error.InvalidSceneBundle,bundle.resolve(fixture.a,&altered,&loaded,program,&diag)); try t.expectEqualStrings("initial_state_mismatch",diag.code);
    altered=value; std.mem.swap([]const u8,&altered.transitions[1],&altered.transitions[2]);
    try t.expectError(error.InvalidSceneBundle,bundle.resolve(fixture.a,&altered,&loaded,program,&diag)); try t.expectEqualStrings("authored_order_mismatch",diag.code);
    altered=value; altered.scenes[2].state="missing-real-name";
    try t.expectError(error.InvalidSceneBundle,bundle.resolve(fixture.a,&altered,&loaded,program,&diag)); try t.expectEqualStrings("scenes[2].state",diag.path());
    var paths:[16][32]u8=undefined;
    var provenance:bundle.Provenance=.{.project_sha256=bundle.digest("actual project source"),.sources=undefined};
    for (&provenance.sources,0..) |*source,i| source.*=.{.sound_id=actual.sources[i].sound_id,.path=try std.fmt.bufPrint(&paths[i],"assets/audio/source-{d}.wav",.{i}),.bytes=44+fixture.source_frames*2,.sha256=actual.sources[i].source_sha256};
    const manifest=try bundle.encodeManifest(fixture.a,&value,&actual,bytes,program,&provenance,&diag); defer fixture.a.free(manifest);
    const verified=try bundle.inspectVerified(fixture.a,manifest,bytes,program,&diag); try t.expectEqual(actual.transition_ids,verified.transition_ids);
    var parsed=try bundle.parseManifest(fixture.a,manifest,&diag); defer parsed.deinit();
    // Every encoded hash must borrow the stable provenance item, not a loop copy.
    for (parsed.value.sources, provenance.sources, actual.sources) |encoded, original, bank_source| {
        try t.expectEqual(original.sound_id, encoded.sound_id);
        try t.expectEqual(bank_source.sound_id, encoded.sound_id);
        try t.expectEqualStrings(&original.sha256, encoded.sha256);
        try t.expectEqualStrings(&bank_source.source_sha256, encoded.sha256);
    }
    try t.expectError(error.InvalidSceneBundle,bundle.verifyPayloads(&parsed.value,bytes[0..bytes.len-1],program,&diag)); try t.expectEqualStrings("bank.bytes",diag.path());
    const changed=try fixture.a.dupe(u8,bytes); defer fixture.a.free(changed); changed[changed.len-1]^=1;
    try t.expectError(error.InvalidSceneBundle,bundle.verifyPayloads(&parsed.value,changed,program,&diag)); try t.expectEqualStrings("bank.sha256",diag.path());
    const changed_script=try fixture.a.dupe(u8,program); defer fixture.a.free(changed_script); changed_script[0]=' ';
    try t.expectError(error.InvalidSceneBundle,bundle.verifyPayloads(&parsed.value,bytes,changed_script,&diag)); try t.expectEqualStrings("script.sha256",diag.path());
    parsed.value.scenes[0].id +%= 1;
    const wrong_id=try std.json.Stringify.valueAlloc(fixture.a,parsed.value,.{}); defer fixture.a.free(wrong_id);
    try t.expectError(error.InvalidSceneBundle,bundle.inspectVerified(fixture.a,wrong_id,bytes,program,&diag)); try t.expectEqualStrings("scenes[0].id",diag.path());
    parsed.value.scenes[0].id=actual.state_ids[0].value();
    // Same file may legitimately back multiple distinct sounds. Structural
    // parser permits this; exact bank import binding still rejects a lie.
    const saved=parsed.value.sources[1];
    parsed.value.sources[1].path=parsed.value.sources[0].path;
    parsed.value.sources[1].bytes=parsed.value.sources[0].bytes;
    parsed.value.sources[1].sha256=parsed.value.sources[0].sha256;
    const shared_path=try std.json.Stringify.valueAlloc(fixture.a,parsed.value,.{}); defer fixture.a.free(shared_path);
    var accepted_shared=try bundle.parseManifest(fixture.a,shared_path,&diag); defer accepted_shared.deinit();
    parsed.value.sources[1].bytes+=1;
    const inconsistent=try std.json.Stringify.valueAlloc(fixture.a,parsed.value,.{}); defer fixture.a.free(inconsistent);
    try t.expectError(error.InvalidSceneBundle,bundle.parseManifest(fixture.a,inconsistent,&diag)); try t.expectEqualStrings("sources[1].path",diag.path());
    parsed.value.sources[1]=saved;
    parsed.value.sources[0].sha256="0" ** 64;
    const wrong_source=try std.json.Stringify.valueAlloc(fixture.a,parsed.value,.{}); defer fixture.a.free(wrong_source);
    try t.expectError(error.InvalidSceneBundle,bundle.inspectVerified(fixture.a,wrong_source,bytes,program,&diag)); try t.expectEqualStrings("sources[0].sha256",diag.path());
}


// Genuine compiler outputs, no runtime or Worker. Runtime PCM qualification is
// a separate explicitly owned scene-project consumer/oracle execution.
test "scene bundle admits bounded static attenuation and rejects unsupported gains" {
    try fixture.beginBudget();
    defer fixture.endBudget();
    for ([_]fixture.Variant{ .attenuated, .gain_floor, .gain_positive, .gain_low, .gain_fractional }) |variant| {
        const bytes = try fixture.buildVariant(variant);
        defer fixture.a.free(bytes);
        var loaded = try audio.assets.loadExplicit(t.io, fixture.a, .{ .compiled_music = bytes });
        defer loaded.deinit();
        const program = try script(fixture.a);
        defer fixture.a.free(program);
        const value = spec();
        var diag: bundle.Diagnostic = .{};
        if (variant == .attenuated or variant == .gain_floor) {
            _ = try bundle.resolve(fixture.a, &value, &loaded, program, &diag);
            try t.expectEqual(@as(f32, if (variant == .attenuated) -12 else -60), loaded.compiled_music.tables.layers[0].gain_db);
        } else {
            try t.expectError(error.InvalidSceneBundle, bundle.resolve(fixture.a, &value, &loaded, program, &diag));
            try t.expectEqualStrings("bounded_static_attenuation_required", diag.code);
        }
    }
}

test "explicit scene author V2 retains strict shape and type guards" {
    var value = spec();
    value.schema = bundle.author_schema_v2;
    const data = try encode(value); defer a.free(data);
    var parsed = try bundle.parseSpec(a, data, null); defer parsed.deinit();
    try t.expectEqualStrings(bundle.author_schema_v2, parsed.value.schema);
    const unknown = try encode(.{ .schema = value.schema, .scenes = value.scenes, .transitions = value.transitions, .script = value.script, .tracks = 2 }); defer a.free(unknown);
    try t.expectError(error.InvalidSceneBundle, bundle.parseSpec(a, unknown, null));
    const wrong_type = try encode(.{ .schema = value.schema, .scenes = value.scenes, .transitions = value.transitions, .script = 42 }); defer a.free(wrong_type);
    try t.expectError(error.InvalidSceneBundle, bundle.parseSpec(a, wrong_type, null));
}

test "V2 variable active tracks preserve catalog and V1 rejects reduced layers" {
    try fixture.beginBudget(); defer fixture.endBudget();
    const bytes = try fixture.build(); defer fixture.a.free(bytes);
    var loaded = try audio.assets.loadExplicit(t.io, fixture.a, .{ .compiled_music = bytes }); defer loaded.deinit();
    const program = try script(fixture.a); defer fixture.a.free(program);
    var value = spec();
    const strict = try bundle.resolve(fixture.a, &value, &loaded, program, null);
    try t.expect(!strict.variable_tracks);
    try t.expectEqual(@as(usize, 16), strict.source_count);
    value.schema = bundle.author_schema_v2;
    const full = try bundle.resolve(fixture.a, &value, &loaded, program, null);
    try t.expect(full.variable_tracks);
    try t.expectEqual(@as(usize, 16), full.source_count);
    var paths: [16][32]u8 = undefined;
    var provenance: bundle.Provenance = .{ .project_sha256 = bundle.digest("retained catalog"), .sources = undefined };
    for (&provenance.sources, 0..) |*source, i| source.* = .{ .sound_id = strict.sources[i].sound_id, .path = try std.fmt.bufPrint(&paths[i], "assets/source-{d}.wav", .{i}), .bytes = 44 + fixture.source_frames * 2, .sha256 = strict.sources[i].source_sha256 };
    const manifest = try bundle.encodeManifest(fixture.a, &value, &full, bytes, program, &provenance, null); defer fixture.a.free(manifest);
    var parsed = try bundle.parseManifest(fixture.a, manifest, null); defer parsed.deinit();
    try t.expectEqualStrings(bundle.bundle_schema_v2, parsed.value.schema);
    try t.expectEqualStrings("owned_scene_cycle_v2", parsed.value.profile);
    const verified = try bundle.inspectVerified(fixture.a, manifest, bytes, program, null);
    try t.expect(verified.variable_tracks);
    parsed.value.profile = "owned_scene_cycle_v1";
    const mismatched = try encode(parsed.value); defer a.free(mismatched);
    try t.expectError(error.InvalidSceneBundle, bundle.parseManifest(a, mismatched, null));

    const saved_tables = loaded.compiled_music.tables;
    defer loaded.compiled_music.tables = saved_tables;
    var segments = saved_tables.segments[0..4].*;
    var layers: [10]@TypeOf(saved_tables.layers[0]) = undefined;
    var count: usize = 0;
    for (&segments, 0..) |*segment, i| {
        const original = segment.layers;
        segment.layers.first = @intCast(count);
        segment.layers.count = @intCast(i + 1);
        for (0..i + 1) |j| { layers[count] = saved_tables.layers[original.first + j]; count += 1; }
    }
    loaded.compiled_music.tables.segments = &segments;
    loaded.compiled_music.tables.layers = &layers;
    const reduced = try bundle.resolve(fixture.a, &value, &loaded, program, null);
    try t.expectEqual(@as(usize, 10), reduced.source_count);
    try t.expectEqual(@as(usize, 16), loaded.compiled_music.tables.sounds.len);
    for (reduced.sources[0..reduced.source_count], 0..) |source, i| try t.expectEqual(layers[i].key.id, source.layer_id);
    value.schema = bundle.author_schema;
    try t.expectError(error.InvalidSceneBundle, bundle.resolve(fixture.a, &value, &loaded, program, null));
    value.schema = bundle.author_schema_v2;
    const original_sound = layers[1].sound;
    layers[1].sound = layers[0].sound;
    try t.expectError(error.InvalidSceneBundle, bundle.resolve(fixture.a, &value, &loaded, program, null));
    layers[1].sound = original_sound;
    const original_segment = layers[1].segment;
    layers[1].segment = layers[0].segment;
    try t.expectError(error.InvalidSceneBundle, bundle.resolve(fixture.a, &value, &loaded, program, null));
    layers[1].segment = original_segment;
    segments[3].layers.count = 3;
    try t.expectError(error.InvalidSceneBundle, bundle.resolve(fixture.a, &value, &loaded, program, null));
    segments[3].layers.count = 4;
    segments[0].layers.count = 0;
    try t.expectError(error.InvalidSceneBundle, bundle.resolve(fixture.a, &value, &loaded, program, null));
    segments[0].layers.count = 5;
    try t.expectError(error.InvalidSceneBundle, bundle.resolve(fixture.a, &value, &loaded, program, null));
    segments[0].layers.count = 1;
    segments[0].layers.first = 10;
    try t.expectError(error.InvalidSceneBundle, bundle.resolve(fixture.a, &value, &loaded, program, null));
}
