//! Regression evidence for existing public restrictions, not live qualification.
//! Real compiler/loader and public route constructors; no callback or device opens.
const std = @import("std");
const t = std.testing;
const audio = @import("bugu_audio");
const bank = @import("sme-bank");
const admission = @import("sme-author-live-admission");
const fixture = @import("sme-owned-scene-cycle-connected").f;

test "authored scene crossfades remain rejected by the legacy live audition contract" {
    try fixture.beginBudget();
    defer fixture.endBudget();
    const bytes = try fixture.build();
    defer fixture.a.free(bytes);
    var loaded = try bank.MusicBank.load(fixture.a, bytes);
    defer loaded.deinit();
    try t.expectEqual(@as(usize, 4), loaded.tables.states.len);
    try t.expectEqual(@as(usize, 4), loaded.tables.transitions.len);
    for (loaded.tables.transitions) |transition| {
        try t.expectEqual(@as(u64, 6000), transition.overlap_frames);
        try t.expect(transition.fade_ticks != 0);
    }
    for (loaded.tables.transition_paths) |path| try t.expect(path.handoff == .continuous);
    for (loaded.tables.states) |state| {
        // No table mutations, compiler rewrites or host-side state substitution.
        try t.expectError(error.UnsupportedLiveBank, admission.validate(
            fixture.a,
            bytes,
            @enumFromInt(state.key.id),
            admission.default_config,
        ));
    }
}

test "owned offline renderer cannot acquire a second real device route" {
    const control = try audio.ControlRuntime.create(t.allocator);
    defer t.allocator.destroy(control);
    const session = try audio.BoundOfflineSession.create(
        t.allocator,
        control,
        48000,
        audio.runtime.channel_layout.stereo,
        256,
    );
    defer session.close() catch @panic("unattached offline route cleanup failed");
    try t.expectError(error.InvalidState, audio.RuntimeMiniaudioBackend.init(session.renderer(), 256, 2));
    try t.expectEqual(@as(u64, 0), session.renderer().renderFrame());
    try t.expect(control.hasBoundOfflineRoute());
}

test "legacy live config does not silently admit scene crossfade reservation" {
    var config = admission.default_config;
    config.streaming_reservation = .release_profile;
    try t.expectError(error.UnsupportedLiveConfig, admission.validateConfig(config));
    config = admission.default_config;
    config.kind = .offline;
    try t.expectError(error.UnsupportedLiveConfig, admission.validateConfig(config));
}
