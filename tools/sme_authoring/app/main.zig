//! Native graphical entry point linked to the existing GPU target by CMake.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const ui = @import("sme-ui");
const render = @import("sme-ui-renderer");
const native = @import("sme-author-app-host");
const gpu = @import("gpu_adapter");
const c = gpu.c;

export fn smeAuthoringMain(argc: c_int, argv: [*][*:0]u8) callconv(.c) c_int {
    run(argc, argv) catch |err| {
        std.log.err("SME authoring: {s}", .{@errorName(err)});
        return 1;
    };
    return 0;
}
fn run(argc: c_int, argv: [*][*:0]u8) !void {
    if (argc < 2 or argc > 4) return error.ExpectedProjectDirectory;
    var argv_slices: [3][]const u8 = undefined;
    for (0..@as(usize, @intCast(argc - 1))) |i| argv_slices[i] = std.mem.span(argv[i + 1]);
    const arguments = argv_slices[0..@intCast(argc - 1)];
    const prefix = try ui.resources.parsePrefix(arguments);
    if (arguments.len - prefix.consumed != 1) return error.ExpectedProjectDirectory;
    var debug: std.heap.DebugAllocator(.{ .thread_safe = true }) = .init;
    defer _ = debug.deinit();
    const a = debug.allocator();
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    var io_adapter = app.threaded_io_compat.Adapter.init(&threaded);
    const io = io_adapter.io();
    var resources = try ui.resources.discover(a, io, prefix.development_repo);
    defer resources.deinit();
    try resources.validate(io);
    // This cleanup owner outlives editor/window state and uses only Host + Io.
    // Shared Threaded Io is backed by the thread-safe allocator above.
    var live_session = app.live_session.Model.init();
    defer {
        var attempts: u64 = 0;
        while (!live_session.fullyClosed()) {
            if (live_session.identity) |identity| live_session.requestClose(identity) catch {};
            live_session.tick() catch |err| {
                if (attempts % 64 == 0) std.log.err("Live cleanup retained after window teardown: {s}", .{@errorName(err)});
            };
            attempts +|= 1;
            if (!live_session.fullyClosed()) std.Io.sleep(io, .fromMilliseconds(16), .awake) catch {};
        }
        live_session.deinit() catch unreachable;
    }
    // This owner outlives the window, Workspace and inspector. Even a fatal GPU
    // error cannot free a retained preview Session/provider/allocator underneath
    // its real retryable close. This is cleanup only, never a fallback renderer.
    var preview = app.preview.Model.init(a);
    defer {
        var attempts: u64 = 0;
        while (preview.cleanupPending()) {
            preview.retryCleanup() catch |err| {
                if (attempts % 64 == 0) std.log.err("Preview cleanup retained after window teardown: {s}", .{@errorName(err)});
                attempts +%= 1;
                std.Io.sleep(io, .fromMilliseconds(16), .awake) catch {};
                continue;
            };
        }
        preview.deinit() catch unreachable;
    }
    const root = try std.Io.Dir.cwd().openDir(io, arguments[prefix.consumed], .{});
    defer root.close(io);
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = workspace.open(io, root, .{ .source_bytes = app.controller.text_capacity }) catch |err| switch (err) {
        error.FileNotFound => try workspace.create(root, .{ .source_bytes = app.controller.text_capacity }, .{}),
        else => return err,
    };
    var resident = try app.resident_state.Model.init(a, io, &workspace, id);
    defer {
        while (resident.session != null) resident.close() catch |err| {
            std.log.err("Resident session cleanup retained: {s}", .{@errorName(err)});
            std.Io.sleep(io, .fromMilliseconds(16), .awake) catch {};
            continue;
        };
        resident.deinit(io) catch unreachable;
    }
    var host = try native.Host.initNamedWithShader(a, "SME Authoring", resources.shader);
    defer host.deinit();
    var platform = try native.Platform.init(host.window);
    var metrics = try platform.adapter.metrics();
    const controller = try a.create(app.Controller);
    defer a.destroy(controller);
    controller.* = try app.Controller.init(&workspace, id, platform.adapter.window_id, metrics.logical.x, metrics.logical.y);
    var inspector = app.inspector.Model.init(a);
    defer inspector.deinit();
    try controller.attachInspector(&inspector);
    try controller.attachPreview(&preview);
    try controller.attachResident(&resident);
    try controller.attachLive(&live_session);
    var recovery = try app.recovery_coordinator.Model.init(a, io, &workspace, id, autosaveNow(io), 5 * std.time.ns_per_s);
    defer {
        // A fatal renderer/platform error gets a final bounded recovery attempt;
        // successful explicit discard must never recreate the deleted draft.
        if (!controller.quit_requested) recovery.flush() catch |err| std.log.err("Recovery flush: {s}", .{@errorName(err)});
        recovery.deinit();
    }
    try controller.attachRecovery(&recovery);
    var window_metrics: c.GpuWindowMetrics = undefined;
    try gpu.checkMsg(c.gpuWindowGetMetrics(host.window, &window_metrics), "SME native stage=window_metrics");
    controller.dispatcher.window_focused = window_metrics.focused;
    controller.focusSource();
    // GPU timestamps use SDL's own origin. Do not compare them to an invented
    // application clock. Exact native session identity is checked separately.
    try platform.sync(controller, 0);
    defer {
        _ = controller.dispatcher.stopSession();
        platform.sync(controller, 0) catch {};
    }
    var font = try ui.font.Font.initFile(resources.font);
    defer font.deinit();
    const pixels = try a.alloc(u8, ui.profile.atlas_width * ui.profile.atlas_height);
    defer a.free(pixels);
    const entries = try a.alloc(ui.atlas.Entry, ui.profile.glyph_entries);
    defer a.free(entries);
    var atlas = try ui.atlas.Atlas.init(&font, ui.profile.atlas_width, ui.profile.atlas_height, pixels, entries);
    const quads = try a.alloc(render.Quad, ui.profile.draw_quads);
    defer a.free(quads);
    const hits = try a.alloc(native.view.Hit, ui.profile.draw_quads);
    defer a.free(hits);
    const clipboard = try a.alloc(u8, ui.profile.clipboard_bytes);
    defer a.free(clipboard);
    var frame: native.view.Frame = .{ .atlas = &atlas, .quads = quads, .hits = hits, .metrics = metrics };
    var configured: ui.geometry.Point = .{};
    while (!controller.quit_requested) {
        var polled: usize = 0;
        while (polled < ui.profile.poll_budget) : (polled += 1) {
            var event: ?ui.input.Event = null;
            const has = platform.poll(controller, &event) catch |err| {
                _ = controller.dispatcher.inputFault();
                controller.status = .{ .failed = err };
                try platform.sync(controller, 0);
                break;
            };
            if (!has) break;
            if (event) |*value| {
                controller.handle(value) catch |err| {
                    controller.status = .{ .failed = err };
                };
                try platform.sync(controller, 0);
                platform.clipboard(controller, value, clipboard) catch |err| {
                    controller.status = .{ .failed = err };
                };
                if (controller.textWidget()) |widget| {
                    const field = widget == @intFromEnum(app.layout.Widget.field_value);
                    const editor_rect = if (field) controller.layout.fieldValue() else controller.layout.source;
                    // Rebuild hit positions after preceding events in this batch;
                    // a frame from an older source revision is never a caret map.
                    if (value.payload == .pointer_down or value.payload == .pointer_move) _ = try frame.buildRecovering(controller, platform.status);
                    switch (value.payload) {
                        .pointer_down => |mouse| if (mouse.button == 1 and editor_rect.contains(mouse.point)) {
                            if (if (field) frame.nearestField(mouse.point) else frame.nearest(mouse.point)) |byte| try controller.setTextSelection(.{ .anchor = byte, .caret = byte });
                            platform.adapter.capture(&controller.dispatcher, widget) catch |err| {
                                controller.status = .{ .failed = err };
                            };
                        },
                        .pointer_move => |mouse| if (controller.dispatcher.captured == widget) {
                            if (if (field) frame.nearestField(mouse.point) else frame.nearest(mouse.point)) |byte| try controller.setTextSelection(.{ .anchor = controller.textSelection().anchor, .caret = byte });
                        },
                        .pointer_up => |mouse| if (mouse.button == 1 and controller.dispatcher.captured != null) {
                            try gpu.check(c.gpuWindowCaptureMouse(host.window, false));
                            controller.dispatcher.captured = null;
                        },
                        else => {},
                    }
                }
            }
        }
        if (controller.quit_requested) break;
        recovery.tick(autosaveNow(io)) catch |err| {
            recovery.failure = err;
        };
        try controller.syncInspectorControls();
        controller.runRequested(io, .{}) catch |err| {
            controller.status = .{ .failed = err };
        };
        controller.tickLive() catch {};
        controller.tickResident() catch {}; // Error is retained in both model and status.
        // Minimized windows report zero metrics. Keep processing events while
        // suspended rather than constructing a zero-size surface or busy loop.
        try gpu.checkMsg(c.gpuWindowGetMetrics(host.window, &window_metrics), "SME native stage=window_metrics");
        if (window_metrics.pixelWidth == 0 or window_metrics.pixelHeight == 0 or window_metrics.width < 320 or window_metrics.height < 240) {
            try std.Io.sleep(io, .fromMilliseconds(16), .awake);
            continue;
        }
        metrics = try platform.adapter.metrics();
        if (configured.x != metrics.pixels.x or configured.y != metrics.pixels.y) {
            try gpu.checkMsg(c.gpuSurfaceConfigure(host.surface, @intFromFloat(metrics.pixels.x), @intFromFloat(metrics.pixels.y), host.format, true), "SME native stage=surface_configure");
            configured = metrics.pixels;
        }
        frame.metrics = metrics;
        const commands = try frame.buildRecovering(controller, platform.status);
        if (frame.caret_visible and controller.dispatcher.text_active) try platform.adapter.setCaret(frame.caret, 0);
        host.draw(&atlas, commands, frame.viewport()) catch |err| {
            std.log.err("SME native stage=frame_draw error={s}", .{@errorName(err)});
            return err;
        };
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
}

fn autosaveNow(io: std.Io) u64 {
    const ns = std.Io.Clock.awake.now(io).nanoseconds;
    return @intCast(@max(0, @min(ns, std.math.maxInt(u64))));
}
