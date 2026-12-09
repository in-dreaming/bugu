//! Explicit internal test harness: an independently registered module consumes
//! the named facade dependency, while game-facing tests use bugu_audio.music.
const std = @import("std");
const facade = @import("music");
pub const MusicStateId = facade.MusicStateId;

test "independent registered module shares the public facade ID identity" {
    const public = @import("bugu_audio").music;
    comptime {
        if (MusicStateId != public.MusicStateId) @compileError("duplicate music module identity");
    }
    const state: MusicStateId = try public.MusicStateId.fromName("shared-contract");
    try std.testing.expect(state.isValid());
    try std.testing.expectEqual(try public.hashName("shared-contract"), state.value());
}

test "public trace facade reuses the registered observation module" {
    const public = @import("bugu_audio").music;
    const registered = @import("sme-trace");
    comptime {
        if (public.trace.ScheduleEntry != registered.ScheduleEntry or
            public.replay.Driver != registered.replay.Driver or
            public.telemetry != registered.metrics)
            @compileError("duplicate observation module identity");
    }
    try std.testing.expect(public.capabilities.runtime and public.capabilities.resident_runtime and !public.capabilities.full_runtime);
    try std.testing.expect(@sizeOf(public.trace.ScheduleEntry) <= 512);
    try std.testing.expect(@sizeOf(public.trace.Input) <= 512);
}

test "tempo map identity is the sole public facade value contract" {
    const public = @import("bugu_audio").music;
    comptime {
        if (facade.TempoMapId != public.TempoMapId) @compileError("duplicate tempo map identity");
        if (public.TempoMapId == public.TempoSpanId) @compileError("tempo map and span domains must differ");
    }
    const id = try public.TempoMapId.fromName("tempo-map");
    try std.testing.expect(id.isValid());
    try std.testing.expectEqual(public.Domain.tempo_map, public.TempoMapId.domain);
}

test "implemented clock director and selector share the public facade" {
    const public = @import("bugu_audio").music;
    comptime {
        if (public.Clock != @import("sme-clock").Clock or public.TempoMap != @import("sme-clock").Map or
            public.Director != @import("sme-director").Director or
            public.TransitionIntent != @import("sme-director").TransitionIntent or
            public.DirectorSelectorSnapshotV1 != @import("sme-director").DirectorSelectorSnapshotV1 or
            public.logic != @import("sme-logic") or public.selectors != @import("sme-selector"))
            @compileError("duplicate implemented music component identity");
    }
    try std.testing.expect(public.capabilities.runtime and public.capabilities.resident_runtime and !public.capabilities.full_runtime);
    try std.testing.expect(@hasDecl(public, "MusicRuntime"));
}
