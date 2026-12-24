//! Real finite-runtime configuration ownership consumers; no fake runtime.
const std = @import("std");
const preview = @import("sme-author-preview-v1");
const fixture = @import("sme-early-bank-fixture");
const gain = @import("sme-runtime-layer-gain-fixture");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const pipeline_fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
const Config = preview.music.MusicRuntimeConfigV1;
const CrossfadeBinding = preview.configuration.CrossfadeBinding;
const start: preview.Request = .{ .frame = 0, .request = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = fixture.state_calm } } } };
fn config(context: u64, seed: u64) Config {
    return .{ .context = context, .seed = seed, .kind = .offline, .control_driver = .integrated, .quantum_frames = 256 };
}
fn clear(failure: *preview.Failure) void {
    if (failure.retained_session) |retained| {
        retained.provider.fault.fail_close = false;
        _ = failure.retryCleanup() catch @panic("Actual preview cleanup remains pending");
    }
}
fn oneBinding() preview.configuration.Binding {
    return .{ .layer = gain.layer_ids[0], .parameter = gain.parameter, .ramps = .{ .attack = .{ .quarter_beats = .{ .numerator = 1, .denominator = 4 } }, .release = .{ .frames = 32 } }, .output_policy = .clamp };
}
fn profile(context: u64, seed: u64, bindings: []const preview.configuration.Binding) Config {
    var value = config(context, seed);
    value.layer_gain = .{ .bindings = bindings, .parameter_sampling = .observed_control_v1 };
    value.sfx_generation_custody = .bounded_v1;
    return value;
}
// These IDs exercise configuration ownership only; actual bank admission and
// rendered crossfade evidence belong to the finite preview consumers.
const explicit_crossfades = [_]CrossfadeBinding{
    .{ .transition_id = 101, .curve = .linear },
    .{ .transition_id = 202, .curve = .equal_power },
};
fn frameBinding() preview.configuration.Binding {
    var binding = oneBinding();
    binding.ramps.attack = .{ .frames = 16 };
    return binding;
}
fn crossfadeProfile(bindings: []const preview.configuration.Binding, crossfades: []const CrossfadeBinding) Config {
    var value = config(81, 93);
    value.layer_gain = .{ .bindings = bindings, .parameter_sampling = .accepted_only };
    value.crossfade = .{ .bindings = crossfades };
    value.streaming_reservation = .release_profile;
    return value;
}

test "default finite render returns an independently owned resolved config after actual Session destruction" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    var failure: preview.Failure = .{};
    defer clear(&failure);
    var product = try preview.render(a, bytes, .{ .frame_count = 2048 }, &.{start}, &failure);
    // testing.allocator verifies that Capture.deinit also frees its config owner.
    defer product.deinit();
    try std.testing.expect(failure.retained_session == null);
    try std.testing.expectEqual(@as(u64, 0), product.shutdown.live_instances);
    try std.testing.expectEqualDeep(config(1, 1), product.capture.options.runtime_config.?);
    try std.testing.expectEqualDeep(product.capture.options.runtime_config.?, product.capture.owned_config.value);
    try std.testing.expectEqual(@as(u64, 1), product.capture.submissions[0].ticket.context);
}

test "default resident snapshot profile survives resolved owned copy and clone" {
    const resolved = try preview.configuration.resolve(31, 47, null);
    try std.testing.expectEqual(.resident_v1, resolved.snapshot_profile);
    try std.testing.expectEqual(.full_span, resolved.streamed_fill_mode);
    const owned = try preview.configuration.Owned.create(a, resolved);
    defer owned.destroy();
    const cloned = try owned.clone();
    defer cloned.destroy();
    try std.testing.expect(owned != cloned);
    try std.testing.expectEqual(.resident_v1, owned.value.snapshot_profile);
    try std.testing.expectEqual(.resident_v1, cloned.value.snapshot_profile);
    try std.testing.expectEqual(.full_span, owned.value.streamed_fill_mode);
    try std.testing.expectEqual(.full_span, cloned.value.streamed_fill_mode);
    try std.testing.expectEqual(@as(u16, 1), owned.value.crossfade.version);
    try std.testing.expectEqual(@as(u16, 1), cloned.value.crossfade.version);
    try std.testing.expectEqual(@as(usize, 0), owned.value.crossfade.bindings.len);
    try std.testing.expectEqual(@as(usize, 0), cloned.value.crossfade.bindings.len);
    try std.testing.expect(preview.configuration.equal(resolved, owned.value));
    try std.testing.expect(preview.configuration.equal(owned.value, cloned.value));
}

test "explicit stream snapshot profile is owned cloned and distinguished by config equality" {
    var caller_bindings = [_]preview.configuration.Binding{oneBinding()};
    const caller_slice: []const preview.configuration.Binding = &caller_bindings;
    var caller = profile(41, 53, caller_slice);
    caller.snapshot_profile = .stream_direct_v1;
    const resolved = try preview.configuration.resolve(41, 53, caller);
    try std.testing.expectEqual(.stream_direct_v1, resolved.snapshot_profile);
    const owned = try preview.configuration.Owned.create(a, resolved);
    defer owned.destroy();
    const cloned = try owned.clone();
    defer cloned.destroy();
    var model = app.preview.Model.init(a);
    defer model.deinit() catch @panic("Snapshot profile config remains owned");
    try model.setRuntimeConfig(resolved);
    caller.snapshot_profile = .resident_v1;
    caller_bindings[0].ramps.release = .{ .frames = 999 };
    try std.testing.expect(owned.value.layer_gain.bindings.ptr != caller_slice.ptr);
    try std.testing.expect(cloned.value.layer_gain.bindings.ptr != owned.value.layer_gain.bindings.ptr);
    for ([_]Config{ owned.value, cloned.value, model.runtime_config.?.value }) |value| {
        try std.testing.expectEqual(.stream_direct_v1, value.snapshot_profile);
        try std.testing.expectEqual(@as(u64, 32), value.layer_gain.bindings[0].ramps.release.frames);
    }
    try std.testing.expect(preview.configuration.equal(owned.value, cloned.value));
    try std.testing.expect(preview.configuration.equal(owned.value, model.runtime_config.?.value));
    var resident = owned.value;
    resident.snapshot_profile = .resident_v1;
    try std.testing.expect(!preview.configuration.equal(owned.value, resident));
    try std.testing.expect(!preview.configuration.equal(resident, owned.value));
    const revision = model.config_revision;
    try model.setRuntimeConfig(resident);
    try std.testing.expect(model.config_revision > revision);
    try std.testing.expectEqual(.resident_v1, model.runtime_config.?.value.snapshot_profile);
}

test "explicit rolling fill mode is resolved copied cloned compared and validated as a scalar" {
    var caller_bindings = [_]preview.configuration.Binding{oneBinding()};
    const caller_slice: []const preview.configuration.Binding = &caller_bindings;
    var caller = profile(61, 71, caller_slice);
    caller.streamed_fill_mode = .rolling_high_watermark;
    const resolved = try preview.configuration.resolve(61, 71, caller);
    try std.testing.expectEqual(.rolling_high_watermark, resolved.streamed_fill_mode);
    const owned = try preview.configuration.Owned.create(a, resolved);
    defer owned.destroy();
    const cloned = try owned.clone();
    defer cloned.destroy();
    caller.streamed_fill_mode = .full_span;
    caller_bindings[0].ramps.release = .{ .frames = 999 };
    for ([_]Config{ owned.value, cloned.value }) |value| {
        try std.testing.expectEqual(.rolling_high_watermark, value.streamed_fill_mode);
        try std.testing.expectEqual(@as(u64, 32), value.layer_gain.bindings[0].ramps.release.frames);
    }
    try std.testing.expect(owned.value.layer_gain.bindings.ptr != caller_slice.ptr);
    try std.testing.expect(cloned.value.layer_gain.bindings.ptr != owned.value.layer_gain.bindings.ptr);
    try std.testing.expect(preview.configuration.equal(owned.value, cloned.value));
    var strict = owned.value;
    strict.streamed_fill_mode = .full_span;
    try std.testing.expect(!preview.configuration.equal(owned.value, strict));
    try std.testing.expect(!preview.configuration.equal(strict, owned.value));

    var unknown = config(61, 71);
    unknown.streamed_fill_mode = @enumFromInt(255);
    try std.testing.expectError(error.UnsupportedCapability, preview.configuration.resolve(61, 71, unknown));
    // Invalid enum data is rejected by the actual config validator before the
    // owner can allocate or silently normalize it to the strict default.
    try std.testing.expectError(error.UnsupportedCapability, preview.configuration.Owned.create(std.testing.failing_allocator, unknown));
}

test "owned crossfade and layer storage survive caller mutation release and independent clone destruction" {
    const expected_gains = [_]preview.configuration.Binding{frameBinding()};
    const expected = crossfadeProfile(&expected_gains, &explicit_crossfades);
    const caller = try a.create(Config);
    var caller_live = true;
    defer if (caller_live) a.destroy(caller);
    const caller_gains = try a.dupe(preview.configuration.Binding, &expected_gains);
    var gains_live = true;
    defer if (gains_live) a.free(caller_gains);
    const caller_crossfades = try a.dupe(CrossfadeBinding, &explicit_crossfades);
    var crossfades_live = true;
    defer if (crossfades_live) a.free(caller_crossfades);
    caller.* = crossfadeProfile(caller_gains, caller_crossfades);
    const resolved = try preview.configuration.resolve(81, 93, caller.*);
    const owned = try preview.configuration.Owned.create(a, resolved);
    var owned_live = true;
    defer if (owned_live) owned.destroy();
    try std.testing.expect(owned.value.layer_gain.bindings.ptr != caller_gains.ptr);
    try std.testing.expect(owned.value.crossfade.bindings.ptr != caller_crossfades.ptr);
    caller_gains[0].ramps.release = .{ .frames = 999 };
    caller_crossfades[0] = .{ .transition_id = 999, .curve = .equal_power };
    caller_crossfades[1] = .{};
    caller.crossfade.version = 99;
    a.free(caller_gains);
    gains_live = false;
    a.free(caller_crossfades);
    crossfades_live = false;
    caller.* = config(999, 999);
    a.destroy(caller);
    caller_live = false;
    try std.testing.expectEqualDeep(expected, owned.value);

    const cloned = try owned.clone();
    defer cloned.destroy();
    try std.testing.expect(cloned != owned);
    try std.testing.expect(cloned.value.layer_gain.bindings.ptr != owned.value.layer_gain.bindings.ptr);
    try std.testing.expect(cloned.value.crossfade.bindings.ptr != owned.value.crossfade.bindings.ptr);
    try std.testing.expect(preview.configuration.equal(owned.value, cloned.value));
    owned.destroy();
    owned_live = false;
    try std.testing.expectEqualDeep(expected, cloned.value);
    try std.testing.expect(preview.configuration.equal(expected, cloned.value));
}

fn expectDifferentConfigs(left: Config, right: Config) !void {
    try std.testing.expect(!preview.configuration.equal(left, right));
    try std.testing.expect(!preview.configuration.equal(right, left));
}
test "crossfade equality compares version stable IDs curve count and binding order" {
    const original = crossfadeProfile(&.{}, &explicit_crossfades);
    var separate_bindings = explicit_crossfades;
    var separate = crossfadeProfile(&.{}, &separate_bindings);
    try std.testing.expect(original.crossfade.bindings.ptr != separate.crossfade.bindings.ptr);
    try std.testing.expect(preview.configuration.equal(original, separate));
    try std.testing.expect(preview.configuration.equal(separate, original));
    separate.crossfade.version = 2;
    try expectDifferentConfigs(original, separate);
    separate.crossfade.version = 1;
    separate_bindings[0].transition_id = 303;
    try expectDifferentConfigs(original, separate);
    separate_bindings = explicit_crossfades;
    separate_bindings[1].curve = .linear;
    try expectDifferentConfigs(original, separate);
    separate_bindings = .{ explicit_crossfades[1], explicit_crossfades[0] };
    try expectDifferentConfigs(original, separate);
    separate_bindings = explicit_crossfades;
    separate.crossfade.bindings = separate_bindings[0..1];
    try expectDifferentConfigs(original, separate);
    separate.crossfade.bindings = &.{};
    try expectDifferentConfigs(original, separate);
}

fn expectRejectedCrossfade(value: Config, expected: anyerror) !void {
    try std.testing.expectError(expected, preview.configuration.resolve(value.context, value.seed, value));
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(expected, preview.configuration.Owned.create(failing.allocator(), value));
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), failing.allocated_bytes);
    try std.testing.expectEqual(@as(usize, 0), failing.freed_bytes);
}
test "invalid crossfade values and unsupported compositions reject before ownership allocation" {
    var value = crossfadeProfile(&.{}, &explicit_crossfades);
    value.crossfade.version = 2;
    try expectRejectedCrossfade(value, error.UnsupportedVersion);
    const zero = [_]CrossfadeBinding{.{ .curve = .linear }};
    try expectRejectedCrossfade(crossfadeProfile(&.{}, &zero), error.InvalidBinding);
    const duplicate = [_]CrossfadeBinding{ explicit_crossfades[0], explicit_crossfades[0] };
    try expectRejectedCrossfade(crossfadeProfile(&.{}, &duplicate), error.InvalidBinding);
    const unspecified = [_]CrossfadeBinding{.{ .transition_id = 101 }};
    try expectRejectedCrossfade(crossfadeProfile(&.{}, &unspecified), error.UnsupportedCapability);
    const unknown = [_]CrossfadeBinding{.{ .transition_id = 101, .curve = @enumFromInt(255) }};
    try expectRejectedCrossfade(crossfadeProfile(&.{}, &unknown), error.UnsupportedCapability);
    var too_many: [65]CrossfadeBinding = undefined;
    for (&too_many, 0..) |*binding, i| binding.* = .{ .transition_id = @intCast(i + 1), .curve = .linear };
    try expectRejectedCrossfade(crossfadeProfile(&.{}, &too_many), error.ResourceLimitExceeded);
    value = crossfadeProfile(&.{}, &explicit_crossfades);
    value.streaming_reservation = .initial_bank_only;
    try expectRejectedCrossfade(value, error.UnsupportedCapability);
    value = crossfadeProfile(&.{}, &explicit_crossfades);
    value.policy_support = .duck_v1;
    try expectRejectedCrossfade(value, error.UnsupportedCapability);
    value = crossfadeProfile(&.{}, &explicit_crossfades);
    value.snapshot_profile = .stream_direct_v1;
    try expectRejectedCrossfade(value, error.UnsupportedCapability);
    var gains = [_]preview.configuration.Binding{frameBinding()};
    value = crossfadeProfile(&gains, &explicit_crossfades);
    value.layer_gain.parameter_sampling = .observed_control_v1;
    try expectRejectedCrossfade(value, error.UnsupportedCapability);
    value.layer_gain.parameter_sampling = .accepted_only;
    gains[0] = oneBinding();
    try expectRejectedCrossfade(value, error.UnsupportedCapability);
}

test "model crossfade replacement preserves prior owned config when validation fails" {
    var model = app.preview.Model.init(a);
    defer model.deinit() catch @panic("Crossfade config remains owned");
    var input = explicit_crossfades;
    try model.setRuntimeConfig(crossfadeProfile(&.{}, &input));
    const prior = model.runtime_config.?;
    const revision = model.config_revision;
    try std.testing.expect(prior.value.crossfade.bindings.ptr != input[0..].ptr);
    input[0].curve = .unspecified;
    try std.testing.expectError(error.UnsupportedCapability, model.setRuntimeConfig(crossfadeProfile(&.{}, &input)));
    try std.testing.expectEqual(prior, model.runtime_config.?);
    try std.testing.expectEqual(revision, model.config_revision);
    try std.testing.expectEqualDeep(crossfadeProfile(&.{}, &explicit_crossfades), prior.value);
}

fn crossfadeOwnershipAllocationExercise(allocator: std.mem.Allocator, value: Config) !void {
    const owned = try preview.configuration.Owned.create(allocator, value);
    defer owned.destroy();
    const cloned = try owned.clone();
    defer cloned.destroy();
    try std.testing.expect(preview.configuration.equal(value, owned.value));
    try std.testing.expect(preview.configuration.equal(owned.value, cloned.value));
}
test "all allocation failures in crossfade and layer ownership or cloning roll back" {
    const gains = [_]preview.configuration.Binding{frameBinding()};
    try std.testing.checkAllAllocationFailures(a, crossfadeOwnershipAllocationExercise, .{crossfadeProfile(&gains, &explicit_crossfades)});
    try std.testing.checkAllAllocationFailures(a, crossfadeOwnershipAllocationExercise, .{crossfadeProfile(&.{}, &explicit_crossfades)});
    try std.testing.checkAllAllocationFailures(a, crossfadeOwnershipAllocationExercise, .{config(81, 93)});
}

test "second binding allocation failure releases the first backing and owner" {
    const gains = [_]preview.configuration.Binding{frameBinding()};
    // The owner and nonempty layer backing precede the crossfade backing.
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 2 });
    try std.testing.expectError(error.OutOfMemory, preview.configuration.Owned.create(failing.allocator(), crossfadeProfile(&gains, &explicit_crossfades)));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 2), failing.alloc_index);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "default empty crossfade adds no binding allocation" {
    var measured = std.testing.FailingAllocator.init(a, .{});
    const owned = try preview.configuration.Owned.create(measured.allocator(), config(81, 93));
    var owned_live = true;
    defer if (owned_live) owned.destroy();
    const cloned = try owned.clone();
    var cloned_live = true;
    defer if (cloned_live) cloned.destroy();
    try std.testing.expectEqual(@as(usize, 2), measured.alloc_index);
    try std.testing.expectEqual(2 * @sizeOf(preview.configuration.Owned), measured.allocated_bytes);
    try std.testing.expectEqualDeep(config(81, 93), owned.value);
    try std.testing.expectEqualDeep(config(81, 93), cloned.value);
    cloned.destroy();
    cloned_live = false;
    owned.destroy();
    owned_live = false;
    try std.testing.expectEqual(measured.allocated_bytes, measured.freed_bytes);
}

test "explicit config rejects conflicting identity mode quantum and invalid actual capacity before owner creation" {
    var failure: preview.Failure = .{};
    const base = config(1, 1);
    var invalid = base;
    invalid.context = 2;
    try std.testing.expectError(error.PreviewConfigIdentityMismatch, preview.render(a, &.{}, .{ .frame_count = 256, .runtime_config = invalid }, &.{start}, &failure));
    invalid = base;
    invalid.seed = 2;
    try std.testing.expectError(error.PreviewConfigIdentityMismatch, preview.render(a, &.{}, .{ .frame_count = 256, .runtime_config = invalid }, &.{start}, &failure));
    invalid = base;
    invalid.kind = .shipping_game;
    try std.testing.expectError(error.UnsupportedPreviewConfig, preview.render(a, &.{}, .{ .frame_count = 256, .runtime_config = invalid }, &.{start}, &failure));
    invalid = base;
    invalid.control_driver = .resident_split;
    try std.testing.expectError(error.UnsupportedPreviewConfig, preview.render(a, &.{}, .{ .frame_count = 256, .runtime_config = invalid }, &.{start}, &failure));
    invalid = base;
    invalid.quantum_frames = 128;
    try std.testing.expectError(error.UnsupportedPreviewConfig, preview.render(a, &.{}, .{ .frame_count = 256, .runtime_config = invalid }, &.{start}, &failure));
    invalid = base;
    invalid.capacity.receipt_slots = 1;
    try std.testing.expectError(error.UnsupportedCapacity, preview.render(a, &.{}, .{ .frame_count = 256, .runtime_config = invalid }, &.{start}, &failure));
    try std.testing.expect(failure.retained_session == null and failure.stage == .input);
}

test "Capture owns nonempty layer bindings and SFX profile after caller release and Session teardown" {
    const bytes = try gain.build(0);
    defer a.free(bytes);
    const caller = try a.create(Config);
    var caller_live = true;
    defer if (caller_live) a.destroy(caller);
    var expected_bindings = gain.bindings(64);
    expected_bindings[0] = oneBinding();
    const caller_bindings = try a.dupe(preview.configuration.Binding, &expected_bindings);
    var bindings_live = true;
    defer if (bindings_live) a.free(caller_bindings);
    caller.* = profile(37, 91, caller_bindings);
    caller.policy_support = .duck_v1;
    var expected = caller.*;
    expected.layer_gain.bindings = &expected_bindings;
    var failure: preview.Failure = .{};
    defer clear(&failure);
    var product = try preview.render(a, bytes, .{ .frame_count = 2048, .context = 37, .seed = 91, .runtime_config = caller.* }, &.{.{ .frame = 0, .request = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = gain.state } } } }}, &failure);
    defer product.deinit();
    try std.testing.expect(product.capture.owned_config.value.layer_gain.bindings.ptr != caller_bindings.ptr);
    caller_bindings[0].ramps.release = .{ .frames = 999 };
    a.free(caller_bindings);
    bindings_live = false;
    caller.* = config(999, 999);
    a.destroy(caller);
    caller_live = false;
    try std.testing.expect(failure.retained_session == null);
    try std.testing.expectEqualDeep(expected, product.capture.options.runtime_config.?);
    try std.testing.expectEqualDeep(expected, product.capture.owned_config.value);
    try std.testing.expectEqual(@as(u64, 37), product.capture.final_snapshot.context);
    try std.testing.expectEqual(@as(u64, 37), product.capture.submissions[0].ticket.context);
    try std.testing.expect(!product.complete_recording and !product.replay_verified);
}

test "persistent provider close retains copied layer backing and SFX mode after caller release" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    const state = try h.prepare();
    const bytes = h.inspector.product.?.product.bytes.?;
    const caller = try a.create(Config);
    var caller_live = true;
    defer if (caller_live) a.destroy(caller);
    const expected_bindings = [_]preview.configuration.Binding{oneBinding()};
    const caller_bindings = try a.dupe(preview.configuration.Binding, &expected_bindings);
    var bindings_live = true;
    defer if (bindings_live) a.free(caller_bindings);
    caller.* = profile(73, 59, caller_bindings);
    var expected = caller.*;
    expected.layer_gain.bindings = &expected_bindings;
    var failure: preview.Failure = .{};
    defer clear(&failure);
    try std.testing.expectError(error.SourceCloseFailed, preview.render(a, bytes, .{ .frame_count = 2048, .context = 73, .seed = 59, .runtime_config = caller.*, .source_fault = .{ .fail_close = true } }, &.{.{ .frame = 0, .request = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = state } } } }}, &failure));
    const retained = failure.retained_session.?;
    const owned = retained.owned_config;
    try std.testing.expect(owned.value.layer_gain.bindings.ptr != caller_bindings.ptr);
    caller_bindings[0].output_policy = .reject;
    a.free(caller_bindings);
    bindings_live = false;
    caller.* = config(999, 999);
    a.destroy(caller);
    caller_live = false;
    try std.testing.expectEqualDeep(expected, owned.value);
    try std.testing.expectError(error.SourceCloseFailed, failure.retryCleanup());
    try std.testing.expectEqual(retained, failure.retained_session.?);
    try std.testing.expectEqual(owned, retained.owned_config);
    try std.testing.expectEqualDeep(expected, retained.owned_config.value);
    retained.provider.fault.fail_close = false;
    const report = try failure.retryCleanup();
    try std.testing.expectEqual(report.provider.opened, report.provider.closed);
    try std.testing.expect(failure.retained_session == null);
    try std.testing.expectEqual(error.SourceCloseFailed, failure.first_error.?);
}

const Harness = struct {
    workspace: work.Workspace,
    inspector: app.inspector.Model,
    preview_model: app.preview.Model,
    controller: ?*app.Controller = null,
    id: u64 = 0,
    fn create(root: std.Io.Dir, streaming: bool) !*Harness {
        var source = try pipeline_fixture.source(a, if (streaming) 1 else 9600, 1, "mono", 4);
        defer a.free(source);
        const declared = try std.mem.replaceOwned(u8, a, source, "\"multichannel\"]", if (streaming) "\"multichannel\",\"curves\",\"logic\",\"streaming\"]" else "\"multichannel\",\"curves\",\"logic\"]");
        a.free(source);
        source = declared;
        const mapped = try std.mem.replaceOwned(u8, a, source, "bus=\"master\"\n[[buses]]", "bus=\"master\"\ngain_curve=\"preview-linear\"\n[[buses]]");
        a.free(source);
        source = mapped;
        const authored = try std.mem.concat(a, u8, &.{ source, gain.logic_source, "\n[[parameters]]\nid=\"gain-driver\"\nminimum=0\nmaximum=1\ninitial=1\nattack_frames=64\nrelease_frames=64\n" ++
            "[[curves]]\nid=\"preview-linear\"\npoints={first=0,count=2}\n" ++
            "[[curve_points]]\nid=\"preview-zero\"\nposition=0\nvalue=0\n" ++
            "[[curve_points]]\nid=\"preview-one\"\nposition=1\nvalue=1\n" });
        a.free(source);
        source = authored;
        try root.createDir(io, "audio", .default_dir);
        try root.createDir(io, "markers", .default_dir);
        try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
        try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.src44100 });
        const self = try a.create(Harness);
        self.* = .{ .workspace = work.Workspace.init(a), .inspector = app.inspector.Model.init(a), .preview_model = app.preview.Model.init(a) };
        errdefer self.deinit();
        self.id = try self.workspace.open(io, root, .{});
        const controller = try a.create(app.Controller);
        controller.* = app.Controller.init(&self.workspace, self.id, 7, 960, 640) catch |err| {
            a.destroy(controller);
            return err;
        };
        self.controller = controller;
        try controller.attachInspector(&self.inspector);
        try controller.attachPreview(&self.preview_model);
        controller.dispatcher.window_focused = true;
        controller.focusSource();
        try controller.dispatcher.beginSession(@intFromEnum(app.layout.Widget.source), 0, .initial);
        self.preview_model.frame_count = 2048;
        return self;
    }
    fn deinit(self: *Harness) void {
        clear(&self.preview_model.owner.failure);
        self.preview_model.deinit() catch @panic("Retained config owner");
        self.inspector.deinit();
        if (self.controller) |controller| a.destroy(controller);
        self.workspace.deinit();
        a.destroy(self);
    }
    fn prepare(self: *Harness) !app.preview.StateId {
        try self.controller.?.action(.validate);
        try self.controller.?.runRequested(io, .{});
        const parsed = if (self.inspector.parsed) |*value| value else return error.InvalidDraft;
        for (parsed.sourceAST().authors, 0..) |author, index| {
            if (author.table == .states) {
                self.inspector.selected = index;
                return app.preview.Model.selectedState(&self.inspector, try self.workspace.get(self.id));
            }
        }
        return error.NoState;
    }
};

test "controller renders the model owned typed config after caller release and records the real context" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    const state = try h.prepare();
    const caller = try a.create(Config);
    var caller_live = true;
    defer if (caller_live) a.destroy(caller);
    const expected_bindings = [_]preview.configuration.Binding{oneBinding()};
    const caller_bindings = try a.dupe(preview.configuration.Binding, &expected_bindings);
    var bindings_live = true;
    defer if (bindings_live) a.free(caller_bindings);
    caller.* = profile(21, 88, caller_bindings);
    try h.preview_model.setRuntimeConfig(caller.*);
    try std.testing.expect(h.preview_model.runtime_config.?.value.layer_gain.bindings.ptr != caller_bindings.ptr);
    caller_bindings[0].ramps.attack = .{ .frames = 999 };
    a.free(caller_bindings);
    bindings_live = false;
    caller.* = config(999, 999);
    a.destroy(caller);
    caller_live = false;
    try h.controller.?.action(.preview_render);
    try h.controller.?.runRequested(io, .{});
    const result = try h.preview_model.owner.result(try h.workspace.get(h.id), &h.inspector.product.?);
    try std.testing.expectEqualDeep(profile(21, 88, &expected_bindings), result.capture.options.runtime_config.?);
    try std.testing.expect(result.capture.owned_config.value.layer_gain.bindings.ptr != h.preview_model.runtime_config.?.value.layer_gain.bindings.ptr);
    const separate = try h.preview_model.runtime_config.?.clone();
    defer separate.destroy();
    try std.testing.expect(separate.value.layer_gain.bindings.ptr != h.preview_model.runtime_config.?.value.layer_gain.bindings.ptr);
    try std.testing.expect(preview.configuration.equal(separate.value, h.preview_model.runtime_config.?.value));
    try std.testing.expectEqual(@as(u64, 21), result.capture.submissions[0].ticket.context);
    try h.preview_model.setRuntimeConfig(null);
    try std.testing.expect(h.preview_model.owner.product == null and h.preview_model.runtime_config == null);
    // An explicit call may reuse a prior Capture's options. The new render must
    // own that backing before replacing the Capture it came from.
    const doc = try h.workspace.get(h.id);
    const compiled = &h.inspector.product.?;
    try h.preview_model.render(doc, compiled, state, .{ .frame_count = 2048, .context = 21, .seed = 88, .runtime_config = profile(21, 88, &expected_bindings) });
    const prior_options = (try h.preview_model.owner.result(doc, compiled)).capture.options;
    try h.preview_model.render(doc, compiled, state, prior_options);
    try std.testing.expectEqualDeep(profile(21, 88, &expected_bindings), (try h.preview_model.owner.result(doc, compiled)).capture.options.runtime_config.?);
}

test "a queued render cannot use a later configuration revision" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    _ = try h.prepare();
    const list = [_]preview.configuration.Binding{oneBinding()};
    try h.preview_model.setRuntimeConfig(profile(21, 88, &list));
    try h.controller.?.action(.preview_render);
    const revision = h.preview_model.config_revision;
    try h.preview_model.setRuntimeConfig(profile(22, 99, &list));
    try std.testing.expect(h.preview_model.config_revision > revision);
    try std.testing.expectError(error.StalePreviewConfig, h.controller.?.runRequested(io, .{}));
    try std.testing.expect(h.preview_model.owner.product == null and h.preview_model.owner.identity == null);
}

test "app config replacement and disposal stay blocked while a real Session config needs close retry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    const state = try h.prepare();
    const list = [_]preview.configuration.Binding{oneBinding()};
    try h.preview_model.setRuntimeConfig(profile(21, 88, &list));
    const model_config = h.preview_model.runtime_config.?;
    var options = h.preview_model.renderOptions();
    options.source_fault.fail_close = true;
    try std.testing.expectError(error.SourceCloseFailed, h.preview_model.render(try h.workspace.get(h.id), &h.inspector.product.?, state, options));
    const retained = h.preview_model.owner.failure.retained_session.?;
    try std.testing.expect(model_config != retained.owned_config);
    try std.testing.expect(model_config.value.layer_gain.bindings.ptr != retained.owned_config.value.layer_gain.bindings.ptr);
    try std.testing.expectEqualDeep(model_config.value, retained.owned_config.value);
    try std.testing.expectError(error.PreviewCleanupPending, h.preview_model.setRuntimeConfig(null));
    try std.testing.expectError(error.PreviewCleanupPending, h.preview_model.deinit());
    try std.testing.expectEqual(model_config, h.preview_model.runtime_config.?);
    retained.provider.fault.fail_close = false;
    try h.preview_model.retryCleanup();
    try std.testing.expectEqualDeep(profile(21, 88, &list), h.preview_model.runtime_config.?.value);
    try h.preview_model.setRuntimeConfig(null);
    try std.testing.expect(h.preview_model.runtime_config == null);
}

test "optional boundary and seek modes survive owned copy clone and exact equality" {
    var caller = config(71, 83);
    caller.boundary_stop = .next_bar;
    caller.preview_seek = .stream_same_segment_v1;
    const resolved = try preview.configuration.resolve(71, 83, caller);
    const owned = try preview.configuration.Owned.create(a, resolved);
    defer owned.destroy();
    const cloned = try owned.clone();
    defer cloned.destroy();
    caller.boundary_stop = null;
    caller.preview_seek = null;
    try std.testing.expectEqualDeep(resolved, owned.value);
    try std.testing.expectEqualDeep(resolved, cloned.value);
    try std.testing.expect(preview.configuration.equal(resolved, cloned.value));
    var other = resolved;
    other.boundary_stop = null;
    try std.testing.expect(!preview.configuration.equal(resolved, other));
    other = resolved;
    other.preview_seek = null;
    try std.testing.expect(!preview.configuration.equal(resolved, other));
    try std.testing.expect(!preview.configuration.equal(caller, cloned.value));
}

test "Fill profile markers are scalar owned identity, not silently dropped or admitted by legacy preview" {
    const Cross = @FieldType(preview.configuration.Config, "crossfade");
    const Binding = std.meta.Elem(@FieldType(Cross, "bindings"));
    const bindings = [_]Binding{.{ .transition_id = 11, .curve = .linear }};
    var hard = config(71, 83);
    hard.streaming_reservation = .release_profile;
    hard.crossfade = .{ .bindings = &bindings, .hard_cut_fill_transition = 22 };
    var continuous = hard;
    continuous.crossfade.hard_cut_fill_transition = null;
    continuous.crossfade.continuous_fill_transition = 22;
    for ([_]preview.configuration.Config{ hard, continuous }) |value| {
        const owned = try preview.configuration.Owned.create(a, value);
        defer owned.destroy();
        const cloned = try owned.clone();
        defer cloned.destroy();
        try std.testing.expectEqualDeep(value, owned.value);
        try std.testing.expectEqualDeep(value, cloned.value);
        try std.testing.expect(preview.configuration.equal(value, cloned.value));
        try std.testing.expectError(error.UnsupportedPreviewConfig, preview.configuration.resolve(71, 83, value));
        var other = value;
        other.crossfade.hard_cut_fill_transition = null;
        other.crossfade.continuous_fill_transition = null;
        try std.testing.expect(!preview.configuration.equal(value, other));
        try std.testing.expect(!preview.configuration.equal(other, value));
    }
    try std.testing.expect(!preview.configuration.equal(hard, continuous));
}
