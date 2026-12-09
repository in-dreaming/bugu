//! Standalone readonly debugger; same qualified GPU host/input/renderer as the
//! authoring application. A dedicated semantic subcommand owns only its fresh
//! isolated runtime; connected live runtimes remain strictly read-only.
const std = @import("std");
const app = @import("sme-debug-app");
const semantic_cli = @import("sme-debug-semantic-cli");
const semantic_process = @import("sme-debug-semantic-process");
const recompute = @import("sme-debug-recompute");
const connection = @import("sme-debug-connection");
const panels = @import("sme-debug-panels");
const drawing = @import("sme-debug-gpu-panels");
const native = @import("sme-author-app-host");
const platform = @import("sme-ui-platform");
const ui = @import("sme-ui");
const render = @import("sme-ui-renderer");
const gpu = @import("gpu_adapter");
const c = gpu.c;
export fn smeDebugMain(argc: c_int, argv: [*][*:0]u8) callconv(.c) c_int {
    run(argc, argv) catch |err| {
        std.log.err("SME debugger: {s}", .{@errorName(err)});
        return 1;
    };
    return 0;
}
fn now(io: std.Io) u64 {
    return @intCast(@max(0, @divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms)));
}
fn run(argc: c_int, argv: [*][*:0]u8) !void {
    if (argc >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--semantic")) {
        if (argc - 2 > semantic_cli.max_arguments) return error.ArgumentLimit;
        var semantic_args: [semantic_cli.max_arguments][]const u8 = undefined;
        for (0..@as(usize, @intCast(argc - 2))) |i| semantic_args[i] = std.mem.span(argv[i + 2]);
        semantic_cli.run(semantic_args[0..@intCast(argc - 2)]);
    }
    if (argc < 2 or argc > 9) return error.ExpectedRecordingPairOrExplicitLocalAddress;
    var arguments: [8][]const u8 = undefined;
    for (0..@as(usize, @intCast(argc - 1))) |i| arguments[i] = std.mem.span(argv[i + 1]);
    const raw_args = arguments[0..@intCast(argc - 1)];
    const prefix = try ui.resources.parsePrefix(raw_args);
    const args = try app.parseArguments(raw_args[prefix.consumed..]);
    const Heap = std.heap.DebugAllocator(.{ .thread_safe = true });
    const heap = try std.heap.page_allocator.create(Heap);
    heap.* = .init;
    const allocator = heap.allocator();
    var runner = recompute.Runner.init(allocator);
    var transport_cleanup_pending = false;
    // On abnormal native failure with pending owner cleanup, do not release
    // borrowed bank/recording bytes or allocator underneath that owner. The
    // process fails explicitly, never reports clean shutdown/equivalence.
    defer {
        if (!runner.cleanupPending() and !transport_cleanup_pending) {
            runner.deinit() catch unreachable;
            _ = heap.deinit();
            std.heap.page_allocator.destroy(heap);
        } else std.log.err("Teardown incomplete: pending owner/transport retains allocator until process exit", .{});
    }
    var retained_bank: ?[]u8 = null;
    var retained_inputs: ?[]u8 = null;
    var retained_schedule: ?[]u8 = null;
    defer if (!runner.cleanupPending()) {
        if (retained_bank) |bytes| allocator.free(bytes);
        if (retained_inputs) |bytes| allocator.free(bytes);
        if (retained_schedule) |bytes| allocator.free(bytes);
    };
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var resources = try ui.resources.discover(allocator, io, prefix.development_repo);
    defer resources.deinit();
    try resources.validate(io);
    var controller = try app.Controller.init(allocator);
    defer controller.deinit();
    var semantic_worker: ?*semantic_process.Supervisor = null;
    var semantic_reported = false;
    var semantic_cleanup_retry: app.CleanupRetry = .{};
    // An abnormal GPU/init/draw failure must not abandon a child process. The
    // dedicated worker owns kill/wait; join it before freeing Io/allocator.
    defer if (semantic_worker) |worker| {
        var outcome = worker.cancelAndJoin();
        while (!outcome.process_reaped) {
            // A failed terminate/wait is NOT OS reaping. Keep this process,
            // owner, allocator and Io alive until a later verified wait wins.
            std.log.err("Semantic child cleanup pending; retaining its entire context", .{});
            worker.retryCleanup() catch |err| {
                std.log.err("Semantic cleanup retry: {s}", .{@errorName(err)});
                std.Io.sleep(io, .fromMilliseconds(1000), .awake) catch {};
                continue;
            };
            outcome = worker.cancelAndJoin();
            if (!outcome.process_reaped) std.Io.sleep(io, .fromMilliseconds(1000), .awake) catch {};
        }
        worker.destroy() catch unreachable; // verified OS wait, not just a kill request
    };
    var client: ?*connection.Connection = null;
    defer if (client) |value| value.destroy() catch |err| {
        transport_cleanup_pending = true;
        std.log.err("Local transport teardown incomplete: {s}", .{@errorName(err)});
    };
    var reconnect_requested = false;
    switch (args) {
        .recording => |paths| {
            const inputs = try std.Io.Dir.cwd().readFileAlloc(io, paths.inputs, allocator, .limited(app.limits.max_encoded_bytes));
            defer allocator.free(inputs);
            const schedule = try std.Io.Dir.cwd().readFileAlloc(io, paths.schedule, allocator, .limited(app.limits.max_encoded_bytes - inputs.len));
            defer allocator.free(schedule);
            controller.open(inputs, schedule) catch |err| try controller.failed(err);
        },
        .recompute => |paths| {
            retained_bank = try std.Io.Dir.cwd().readFileAlloc(io, paths.bank, allocator, .limited(app.limits.max_encoded_bytes));
            retained_inputs = try std.Io.Dir.cwd().readFileAlloc(io, paths.inputs, allocator, .limited(app.limits.max_encoded_bytes));
            retained_schedule = try std.Io.Dir.cwd().readFileAlloc(io, paths.schedule, allocator, .limited(app.limits.max_encoded_bytes - retained_inputs.?.len));
            try controller.open(retained_inputs.?, retained_schedule.?);
            runner.run(retained_bank.?, paths.frames, retained_inputs.?, retained_schedule.?) catch |err| try controller.failed(err);
            if (runner.outcome) |outcome| try controller.recomputed(outcome);
        },
        .semantic_replay => |paths| {
            try controller.beginSemantic();
            semantic_worker = semantic_process.Supervisor.start(allocator, io, .{ .mode = .replay, .bank = paths.bank, .state = paths.state, .input = paths.tape }) catch |err| blk: {
                try controller.failed(err);
                break :blk null;
            };
        },
        .live => |address| {
            client = connection.Connection.createWithDetails(allocator, try connection.Connection.requiredBytesWithDetails(), .{}) catch |err| blk: {
                try controller.failed(err);
                break :blk null;
            };
            if (client) |value| value.connect(address, now(io)) catch |err| try controller.failed(err);
        },
    }
    var host = try native.Host.initNamedWithShader(allocator, "SME Runtime Debugger (read only)", resources.shader);
    defer host.deinit();
    var adapter = try platform.Adapter.init(host.window);
    var font = try ui.font.Font.initFile(resources.font);
    defer font.deinit();
    const pixels = try allocator.alloc(u8, ui.profile.atlas_width * ui.profile.atlas_height);
    defer allocator.free(pixels);
    const entries = try allocator.alloc(ui.atlas.Entry, ui.profile.glyph_entries);
    defer allocator.free(entries);
    var atlas = try ui.atlas.Atlas.init(&font, ui.profile.atlas_width, ui.profile.atlas_height, pixels, entries);
    const draw = try drawing.DrawList.create(allocator, @sizeOf(drawing.DrawList));
    defer draw.destroy();
    var configured: ui.geometry.Point = .{};
    while (true) {
        if (semantic_worker) |worker| {
            if (controller.quit) worker.cancel();
            if (!semantic_reported) if (worker.poll()) |outcome| {
                semantic_reported = outcome.process_reaped;
                try controller.semanticFinished(outcome);
                if (!outcome.process_reaped and semantic_cleanup_retry.claim(now(io))) worker.retryCleanup() catch |err| try controller.failed(err);
            };
        }
        if (runner.cleanupPending()) {
            if (runner.retryCleanup()) |_| {} else |err| {
                try controller.failed(err);
            }
        }
        if (controller.quit) {
            const transport_closed = if (client) |peer| blk: {
                peer.close();
                break :blk peer.pollClose();
            } else true;
            const semantic_closed = if (semantic_worker) |worker| if (worker.poll()) |outcome| outcome.process_reaped else false else true;
            if (transport_closed and semantic_closed and !runner.cleanupPending()) break;
            try std.Io.sleep(io, .fromMilliseconds(16), .awake);
            continue; // Never release pending OVERLAPPED buffers or owner data.
        }
        var metrics = try adapter.metrics();
        for (0..ui.profile.poll_budget) |_| {
            if (comptime !@hasDecl(c, "GpuPlatformEventV3")) return error.PlatformV3Unavailable;
            var event = std.mem.zeroes(c.GpuPlatformEventV3);
            event.structSize = @sizeOf(c.GpuPlatformEventV3);
            event.version = c.GPU_PLATFORM_EVENT_V3_VERSION;
            var has = false;
            try gpu.check(c.gpuPollEventV3(&event, @sizeOf(c.GpuPlatformEventV3), &has));
            if (!has) break;
            if (event.structSize < @sizeOf(c.GpuPlatformEventV3) or event.version != c.GPU_PLATFORM_EVENT_V3_VERSION) return error.InvalidNativeEvent;
            // Readonly inspector never starts a text/clipboard session. Preserve
            // native tags; never relabel legacy text as a focused commit.
            switch (event.event.type) {
                c.GPU_PLATFORM_EVENT_TEXT_COMMIT, c.GPU_PLATFORM_EVENT_TEXT_COMPOSITION, c.GPU_PLATFORM_EVENT_TEXT_SESSION_COMMIT, c.GPU_PLATFORM_EVENT_TEXT_SESSION_COMPOSITION => continue,
                else => {},
            }
            if (try adapter.translate(&event.event, 0)) |value| {
                const previous = controller.first_input;
                const previous_details = controller.first_detail;
                const previous_fact = controller.first_fact;
                const was_fact = controller.selected_fact != null;
                const previous_mode = controller.show_details;
                const previous_status = controller.show_status;
                try controller.handle(&value);
                if (previous != controller.first_input or previous_details != controller.first_detail or previous_mode != controller.show_details or previous_status != controller.show_status or previous_fact != controller.first_fact or was_fact != (controller.selected_fact != null)) draw.scroll.offset = .{};
                if (value.payload == .wheel and controller.focused and metrics.pixels.x >= 64 and metrics.pixels.y >= 32)
                    try draw.wheel(value.payload.wheel.delta, controller.panels, .{ .width = @intFromFloat(metrics.pixels.x), .height = @intFromFloat(metrics.pixels.y) });
                if (value.payload == .key and value.payload.key.down and !value.payload.key.repeat and value.payload.key.scan == 21 and controller.focused) {
                    if (args == .live) if (client) |peer| {
                        peer.close();
                        reconnect_requested = true;
                    };
                }
            }
        }
        if (controller.quit) continue;
        if (client) |peer| {
            if (reconnect_requested and peer.pollClose()) {
                reconnect_requested = false;
                peer.connect(args.live, now(io)) catch |err| try controller.failed(err);
            }
            _ = connection.pumpFrame(peer, now(io)) catch |err| blk: {
                try controller.failed(err);
                break :blk connection.Step.disconnected;
            };
            if (peer.receiver.state == .connected and peer.receiver.pending == null) peer.request(.poll, now(io)) catch |err| try controller.failed(err);
            const state: panels.Connection = switch (peer.receiver.state) {
                .disconnected => .disconnected,
                .awaiting_welcome => .connecting,
                .connected => .connected,
                .runtime_closed => .runtime_closed,
                .failed => .failed,
            };
            if (state != .failed) try controller.live(peer.receiver.view, state, peer.receiver.transport_dropped_frames);
        }
        metrics = try adapter.metrics();
        if (metrics.pixels.x < 64 or metrics.pixels.y < 32) {
            try std.Io.sleep(io, .fromMilliseconds(16), .awake);
            continue;
        }
        if (configured.x != metrics.pixels.x or configured.y != metrics.pixels.y) {
            try gpu.check(c.gpuSurfaceConfigure(host.surface, @intFromFloat(metrics.pixels.x), @intFromFloat(metrics.pixels.y), host.format, true));
            configured = metrics.pixels;
        }
        const viewport: render.Viewport = .{ .width = @intFromFloat(metrics.pixels.x), .height = @intFromFloat(metrics.pixels.y) };
        try host.draw(&atlas, try draw.prepare(controller.panels, &atlas, viewport), viewport);
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
}
