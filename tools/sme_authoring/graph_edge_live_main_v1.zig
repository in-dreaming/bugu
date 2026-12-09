//! One selected ordinary V3 initial edge, real null callbacks. No offline rendering.
const std = @import("std");
const builtin = @import("builtin");
const Route = @import("sme-owned-device-route").Route;
const bundle = @import("sme-author-graph-bundle-v3");
const protocol = @import("graph_edge_live_protocol_v1.zig");
const live_diag = Route.GraphLiveDiagnostic;
var diagnostic_cleanup_complete = false;
extern "c" fn getpid() c_int;
extern "c" fn fsync(c_int) c_int;
const DiagnosticSink = struct {
    pub fn writeAll(_: @This(), bytes: []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const n = write(3, bytes[offset..].ptr, bytes.len - offset);
            if (n < 0 and __errno_location().* == 4) continue;
            if (n <= 0) return error.DiagnosticExportFailed;
            offset += @intCast(n);
        }
    }
};
fn exportDiagnostic() void {
    if (!live_diag.enabled) return;
    if (Route.LiveVisibilityDiagnostic.enabled) {
        if (!diagnostic_cleanup_complete) {
            // Only immutable metadata: role buffers may still have live writers.
            (DiagnosticSink{}).writeAll("{\"event\":\"export_blocked\",\"schema\":\"bugu.graph-live-visibility/v2\",\"reason\":\"owners_not_quiescent\",\"cleanup_complete\":false,\"export_complete\":false}\n") catch return;
            _ = fsync(3);
            return;
        }
        live_diag.exportCriticalJsonl(DiagnosticSink{}, @intCast(getpid()), diagnostic_cleanup_complete) catch return;
        Route.LiveVisibilityDiagnostic.exportJsonl(DiagnosticSink{}, @intCast(getpid()), diagnostic_cleanup_complete) catch return;
    } else live_diag.exportJsonl(DiagnosticSink{}, @intCast(getpid()), diagnostic_cleanup_complete) catch return;
    _ = fsync(3);
}
const Selected = struct { edge: u64, source: u64, target: u64 };
extern "c" fn fcntl(c_int, c_int, ...) c_int;
extern "c" fn read(c_int, [*]u8, usize) isize;
extern "c" fn write(c_int, [*]const u8, usize) isize;
extern "c" fn __errno_location() *c_int;
extern "c" fn signal(c_int, ?*const fn (c_int) callconv(.c) void) ?*const fn (c_int) callconv(.c) void;
fn nonblock(fd: c_int) !void {
    const flags = fcntl(fd, 3);
    if (flags < 0 or fcntl(fd, 4, @as(c_int, flags | 2048)) < 0) return error.PipeConfiguration;
}
var diagnostics_ready = false;
fn emit(comptime format: []const u8, args: anytype) void {
    if (!diagnostics_ready) return;
    var storage: [2048]u8 = undefined;
    const bytes = std.fmt.bufPrint(&storage, format ++ "\n", args) catch return;
    // Socketpairs may short-write. Never concatenate a later receipt onto a
    // truncated line, and never claim delivery when the diagnostic pipe fills.
    if (write(2, bytes.ptr, bytes.len) != @as(isize, @intCast(bytes.len))) diagnostics_ready = false;
}
fn sleep(io: std.Io) !void {
    try std.Io.sleep(io, .fromMilliseconds(1), .awake);
}
fn expired(io: std.Io, begin: std.Io.Timestamp, seconds: i64) bool {
    return begin.durationTo(std.Io.Clock.awake.now(io)).nanoseconds >= seconds * std.time.ns_per_s;
}
const Input = struct {
    parser: protocol.Parser = .{},
    fn poll(self: *Input) !?protocol.Command {
        // One byte per syscall preserves commands following a newline in the pipe.
        // Each Control turn performs at most 33 nonblocking reads.
        for (0..33) |_| {
            var byte: [1]u8 = undefined;
            const n = read(0, &byte, 1);
            if (n == 0) return try self.parser.eof();
            if (n < 0) {
                const e = __errno_location().*;
                if (e == 11 or e == 4) return null;
                return error.InputClosed;
            }
            if (try self.parser.push(byte[0])) |command| return command;
        }
        return null;
    }
};
fn output(tap: *Route.InitialPcmTap) !void {
    if (tap.failed.load(.acquire)) return error.PcmTapIncomplete;
    // At most eight owned blocks per Control turn, never an unbounded drain.
    for (0..8) |_| {
        var block: Route.InitialPcmTap.Block = undefined;
        if (!tap.pop(&block)) return;
        const bytes = std.mem.asBytes(&block);
        const n = write(1, bytes.ptr, bytes.len);
        // Pipe writes below PIPE_BUF are atomic. Other stdout types fail closed
        // on partial write instead of emitting an unframed continuation.
        if (n != @as(isize, @intCast(bytes.len))) return error.OutputBackpressure;
    }
}
fn close(io: std.Io, route: *Route, identity: ?Route.AttachmentIdentity, tap: ?*Route.InitialPcmTap) !?anyerror {
    const begin = std.Io.Clock.awake.now(io);
    while (true) {
        const status = route.close() catch |err| {
            if (expired(io, begin, 30)) return error.CloseTimeout;
            if (err != error.DrainPending) return err;
            try sleep(io);
            continue;
        };
        var joined = false;
        var live: usize = 0;
        if (identity) |id| {
            const bank = try route.sceneBankStatus(id);
            joined = bank.worker_joined;
            live = bank.provider_counts.live;
            if (!joined or live != 0) return error.CleanupIncomplete;
        }
        if (!status.cleanup_complete) return error.CleanupIncomplete;
        // Native join has completed. Only now inspect final producer status and
        // drain the bounded remaining owned blocks; never report capture success
        // on a late callback poison. Output failure must not skip destruction.
        var output_error: ?anyerror = null;
        if (tap) |value| {
            for (0..Route.InitialPcmTap.capacity / 8 + 1) |_| {
                output(value) catch |err| {
                    output_error = err;
                    break;
                };
            }
        }
        try route.destroy();
        emit("{{\"event\":\"closed\",\"cleanup_complete\":true,\"worker_joined\":{},\"provider_live\":{d}}}", .{ joined, live });
        return output_error;
    }
}
fn play(io: std.Io, route: *Route, id: Route.AttachmentIdentity, tap: *Route.InitialPcmTap, selected: Selected) !void {
    var input: Input = .{};
    const preparing = std.Io.Clock.awake.now(io);
    while (true) {
        if (try input.poll()) |command| {
            if (command == .stop) return;
            return error.TransitionBeforeStart;
        }
        if (expired(io, preparing, 30)) return error.PrepareTimeout;
        const state = try route.prepareSceneBankTurn(id);
        if (state.phase == .load_failed) return error.LoadFailed;
        if (state.phase == .loaded_for_retirement and try route.armSceneEdge(id)) break;
        try sleep(io);
    }
    try route.attachSceneEdgePcmTap(id, tap);
    try route.openSceneEdgeNullDevice(id);
    try route.startSceneEdgeNullDevice(id);
    emit("{{\"event\":\"ready\",\"profile\":\"{s}\",\"sample_rate\":48000,\"channels\":2,\"block_frames\":256,\"format\":\"f32le\",\"initial_only\":false,\"selected_edge\":true,\"backend\":\"null_callback\",\"edge_id\":\"{x:0>16}\",\"source_state_id\":\"{x:0>16}\",\"target_state_id\":\"{x:0>16}\"}}", .{ protocol.profile, selected.edge, selected.source, selected.target });
    const begin = std.Io.Clock.awake.now(io);
    var started = false;
    var stopping = false;
    var stop_sent = false;
    var start_receipt = false;
    var stop_receipt = false;
    var stop_begin = begin;
    var transition_pending = false;
    var transition_sent = false;
    var transition_receipt = false;
    var settled = false;
    var transition_busy_turns: u8 = 0;
    while (true) {
        if (!stopping) {
            if (try input.poll()) |command| switch (command) {
                .stop => {
                    stopping = true;
                    stop_begin = std.Io.Clock.awake.now(io);
                },
                .transition => {
                    if (!start_receipt or transition_sent or transition_pending) return error.TransitionBeforeStart;
                    if (live_diag.enabled) live_diag.recordCritical(.{ .kind = "command_received", .render = (try route.status()).render_frame, .data = .{ selected.edge, @intCast(begin.durationTo(std.Io.Clock.awake.now(io)).nanoseconds), 1, 0, 0, 0, 0, 0 } });
                    transition_pending = true;
                },
            };
            if (expired(io, begin, 120)) {
                stopping = true;
                stop_begin = std.Io.Clock.awake.now(io);
            }
        }
        if (protocol.commandNotSubmitted(stopping, transition_pending, transition_sent)) {
            // This is a CLI admission fact, never a fabricated runtime terminal.
            emit("{{\"event\":\"command_not_submitted\",\"sequence\":1,\"edge_id\":\"{x:0>16}\",\"reason\":\"stopped_before_ticket\"}}", .{selected.edge});
            transition_pending = false;
        }
        if (stopping and !started) return;
        if (stopping and expired(io, stop_begin, 10)) return error.StopTimeout;
        var command: enum { pump, start, stop, transition } = if (!started) .start else if (stopping and !stop_sent) .stop else if (!stopping and transition_pending) .transition else .pump;
        var busy = false;
        const state = route.sceneEdgeTurn(id, @enumFromInt(@intFromEnum(command))) catch |err| blk: {
            // Start's executed receipt can precede collection of its Pending.
            // Only a proven pre-ticket busy result is retried, after real pump.
            if (command != .transition or err != error.RequestInProgress) return err;
            if (transition_busy_turns == 8) return error.TransitionBusyLimit;
            command = .pump;
            busy = true;
            break :blk try route.sceneEdgeTurn(id, .pump);
        };
        if (state) |s| {
            if (busy) transition_busy_turns += 1;
            if (command == .start) started = true;
            if (command == .stop) stop_sent = true;
            if (command == .transition) {
                transition_sent = true;
                transition_pending = false;
            }
            if (!start_receipt) if (s.initial_start_receipt) |receipt| {
                emit("{{\"event\":\"start\",\"terminal\":\"{s}\",\"frame\":{?d}}}", .{ @tagName(receipt.event.terminal), s.initial_start_frame });
                start_receipt = true;
            };
            if (!transition_receipt) if (s.edge_receipt) |receipt| {
                emit("{{\"event\":\"transition\",\"sequence\":1,\"edge_id\":\"{x:0>16}\",\"terminal\":\"{s}\",\"frame\":{?d}}}", .{ selected.edge, @tagName(receipt.event.terminal), s.edge_frame });
                transition_receipt = true;
            };
            if (!settled and transition_receipt and s.edge_settled) {
                emit("{{\"event\":\"settled\",\"sequence\":1,\"edge_id\":\"{x:0>16}\",\"frame\":{d}}}", .{ selected.edge, (try route.status()).render_frame });
                settled = true;
            }
            if (!stop_receipt and start_receipt) if (s.initial_stop_receipt) |receipt| {
                emit("{{\"event\":\"stop\",\"terminal\":\"{s}\",\"frame\":{?d}}}", .{ @tagName(receipt.event.terminal), s.initial_stop_frame });
                stop_receipt = true;
            };
            if (s.initial_terminal_failure != null or s.stream_faults != 0 or s.worker_error != null or s.control_error != null) return error.LiveRuntimeFailure;
            try output(tap);
            if (stop_receipt and (s.initial_stop_frame == null or tap.read.load(.acquire) * 256 >= s.initial_stop_frame.? + 512)) return;
        } else try output(tap);
        try sleep(io);
    }
}
fn run(init: std.process.Init) !void {
    if (builtin.os.tag != .linux or builtin.cpu.arch.endian() != .little) return error.UnsupportedPlatform;
    _ = signal(13, @ptrFromInt(1)); // SIGPIPE ignored so broken consumers enter cleanup.
    // Node/libuv uses Unix socketpairs for child "pipes" on some platforms.
    // Refuse files/ttys: O_NONBLOCK does not bound ordinary file writes.
    const stderr_kind = (try std.Io.File.stderr().stat(init.io)).kind;
    if (stderr_kind != .named_pipe and stderr_kind != .unix_domain_socket) return error.PipeRequired;
    try nonblock(2);
    diagnostics_ready = true;
    for ([_]std.Io.File{ std.Io.File.stdin(), std.Io.File.stdout() }) |file| {
        const kind = (try file.stat(init.io)).kind;
        if (kind != .named_pipe and kind != .unix_domain_socket) return error.PipeRequired;
    }
    try nonblock(1);
    try nonblock(0);
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    if (!std.mem.eql(u8, args.next() orelse return error.Usage, "--bundle")) return error.Usage;
    const path = args.next() orelse return error.Usage;
    if (!std.fs.path.isAbsolute(path) or !std.mem.eql(u8, args.next() orelse return error.Usage, "--edge")) return error.Usage;
    const edge_id = try protocol.edgeId(args.next() orelse return error.Usage);
    if (args.next() != null) return error.Usage;
    var dir = try std.Io.Dir.cwd().openDir(init.io, path, .{ .follow_symlinks = false });
    defer dir.close(init.io);
    const bytes = try bundle.readFile(init.gpa, init.io, dir, "bank.smebank", bundle.shared.max_bank_bytes);
    defer init.gpa.free(bytes);
    const manifest = try bundle.readFile(init.gpa, init.io, dir, "manifest.json", bundle.shared.max_manifest_bytes);
    defer init.gpa.free(manifest);
    const script = try bundle.readFile(init.gpa, init.io, dir, "scene-script.json", bundle.shared.max_script_bytes);
    defer init.gpa.free(script);
    var ordinary = try bundle.shared.parseManifest(init.gpa, manifest);
    defer ordinary.deinit(); // Explicit legacy ordinary-only gate, not Supported.
    const policy = try bundle.readFile(init.gpa, init.io, dir, "scene-policy.json", bundle.shared.wire.max_policy_bytes);
    defer init.gpa.free(policy);
    const provenance = try bundle.readFile(init.gpa, init.io, dir, "preview-provenance.json", bundle.shared.max_manifest_bytes);
    defer init.gpa.free(provenance);
    const resolved = try bundle.shared.inspectVerified(init.gpa, .{ .bank = bytes, .manifest = manifest, .script = script, .policy = policy, .provenance = provenance }, null);
    var selected: ?Selected = null;
    for (resolved.graph.edges()) |edge| if (edge.id == edge_id) {
        if (edge.from != resolved.graph.initial_state_id) return error.InvalidSelectedEdge;
        selected = .{ .edge = edge.id, .source = edge.from, .target = edge.to };
    };
    const selection = selected orelse return error.InvalidSelectedEdge;
    // Heap pin survives uncertain cleanup; process exit does not claim retirement.
    const tap = try std.heap.page_allocator.create(Route.InitialPcmTap);
    tap.* = .{};
    const route = Route.create(std.heap.page_allocator, .{ .backend = .null_backend }) catch |err| {
        std.heap.page_allocator.destroy(tap);
        return err;
    };
    var id: ?Route.AttachmentIdentity = null;
    const result: ?anyerror = blk: {
        const initial_status = route.status() catch |err| break :blk err;
        id = route.attachSceneEdgeTracksStartup(initial_status.route_epoch, bytes, .{ .io = init.io, .transition_ids = resolved.transition_ids[0..resolved.graph.edge_count], .selected_transition = selection.edge }) catch |err| break :blk err;
        play(init.io, route, id.?, tap, selection) catch |err| break :blk err;
        break :blk null;
    };
    const final_output_error = close(init.io, route, id, if (result == null) tap else null) catch |err| {
        emit("{{\"event\":\"error\",\"error\":\"{s}\",\"cleanup_complete\":false,\"custody_retained\":true}}", .{@errorName(err)});
        return error.CleanupUncertain;
    };
    if (live_diag.enabled) diagnostic_cleanup_complete = true;
    std.heap.page_allocator.destroy(tap);
    if (result) |err| return err;
    if (final_output_error) |err| return err;
}
pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        exportDiagnostic();
        emit("{{\"event\":\"error\",\"error\":\"{s}\"}}", .{@errorName(err)});
        std.process.exit(2);
    };
    exportDiagnostic();
}
