//! Build-only reachability for non-test storage and methods. Never run/open audio.
//! These exports are a compiler check, not a stable external embedding ABI.
const std = @import("std");
const Route = @import("sme-owned-device-route").Route;
export fn check_route_create(out: *?*Route) u32 {
    out.* = Route.create(std.heap.page_allocator, .{}) catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_open(route: *Route) u32 {
    route.open() catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_start(route: *Route) u32 {
    route.start() catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_status(route: *Route, out: *Route.Status) u32 {
    out.* = route.status() catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_close(route: *Route, out: *Route.Status) u32 {
    out.* = route.close() catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_destroy(route: *Route) u32 {
    route.destroy() catch |err| return @intFromError(err);
    return 0;
}

export fn check_route_attach(route: *Route, epoch: u64, out: *Route.AttachmentIdentity) u32 {
    out.* = route.attachMusicStartup(epoch, .{}) catch |err| return @intFromError(err);
    return 0;
}

export fn check_route_music_open(route: *Route, identity: *const Route.AttachmentIdentity) u32 {
    route.openMusicNullDevice(identity.*) catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_music_start(route: *Route, identity: *const Route.AttachmentIdentity) u32 {
    route.startMusicNullDevice(identity.*) catch |err| return @intFromError(err);
    return 0;
}

export fn check_route_scene_bank_attach(route: *Route, epoch: u64, bytes: [*]const u8, len: usize, options: *const Route.SceneBankOptions, out: *Route.AttachmentIdentity) u32 {
    out.* = route.attachSceneBankStartup(epoch, bytes[0..len], options.*) catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_scene_bank_prepare(route: *Route, identity: *const Route.AttachmentIdentity, out: *Route.BankStatus) u32 {
    out.* = route.prepareSceneBankTurn(identity.*) catch |err| return @intFromError(err);
    return 0;
}

export fn check_route_initial_attach(route: *Route, epoch: u64, bytes: [*]const u8, len: usize, options: *const Route.SceneBankOptions, out: *Route.AttachmentIdentity) u32 {
    out.* = route.attachInitialSceneStartup(epoch, bytes[0..len], options.*) catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_initial_arm(route: *Route, identity: *const Route.AttachmentIdentity, out: *bool) u32 {
    out.* = route.armInitialScene(identity.*) catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_initial_open(route: *Route, identity: *const Route.AttachmentIdentity) u32 {
    route.openInitialSceneNullDevice(identity.*) catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_initial_start_device(route: *Route, identity: *const Route.AttachmentIdentity) u32 {
    route.startInitialSceneNullDevice(identity.*) catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_initial_turn(route: *Route, identity: *const Route.AttachmentIdentity, command: u8, out: *?Route.BankStatus) u32 {
    out.* = route.initialSceneTurn(identity.*, switch (command) {
        0 => .pump,
        1 => .start,
        2 => .stop,
        else => return @intFromError(error.InvalidCommand),
    }) catch |err| return @intFromError(err);
    return 0;
}

export fn check_route_initial_pcm_tap(route: *Route, identity: *const Route.AttachmentIdentity, tap: *Route.InitialPcmTap, out: *Route.InitialPcmTap.Block) u32 {
    route.attachInitialScenePcmTap(identity.*, tap) catch |err| return @intFromError(err);
    _ = tap.pop(out);
    return 0;
}

export fn check_route_edge_attach(route: *Route, epoch: u64, bytes: [*]const u8, len: usize, options: *const Route.SceneEdgeOptions, out: *Route.AttachmentIdentity) u32 {
    out.* = route.attachSceneEdgeStartup(epoch, bytes[0..len], options.*) catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_edge_arm(route: *Route, identity: *const Route.AttachmentIdentity, out: *bool) u32 {
    out.* = route.armSceneEdge(identity.*) catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_edge_open(route: *Route, identity: *const Route.AttachmentIdentity) u32 {
    route.openSceneEdgeNullDevice(identity.*) catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_edge_start_device(route: *Route, identity: *const Route.AttachmentIdentity) u32 {
    route.startSceneEdgeNullDevice(identity.*) catch |err| return @intFromError(err);
    return 0;
}
export fn check_route_edge_turn(route: *Route, identity: *const Route.AttachmentIdentity, command: u8, out: *?Route.BankStatus) u32 {
    out.* = route.sceneEdgeTurn(identity.*, switch (command) {
        0 => .pump,
        1 => .start,
        2 => .stop,
        3 => .transition,
        else => return @intFromError(error.InvalidCommand),
    }) catch |err| return @intFromError(err);
    return 0;
}

export fn check_route_edge_tracks_attach(route: *Route, epoch: u64, bytes: [*]const u8, len: usize, options: *const Route.SceneEdgeOptions, out: *Route.AttachmentIdentity) u32 {
    out.* = route.attachSceneEdgeTracksStartup(epoch, bytes[0..len], options.*) catch |err| return @intFromError(err);
    return 0;
}

comptime {
    if (@hasDecl(Route.Testing, "observeSceneEdgeCollect") or @hasDecl(Route.Testing, "initialPendingOnset"))
        @compileError("collection-race observation must remain test-only");
}
