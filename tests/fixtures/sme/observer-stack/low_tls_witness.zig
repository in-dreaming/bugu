//! Dedicated executable witness, not a test-runner replacement. Only this root
//! omits Zig's diagnostic alternate signal stack; the default test gate remains.
const std = @import("std");
const builtin = @import("builtin");
const music = @import("music");
const o = music.RuntimeObserverV1;
const bridge = music.RuntimeDebugBridgeV1;

// Fixed Zig 0.16 exposes ?u64. null is the disabling value; zero would still
// call sigaltstack and fail SizeTooSmall. No OS setting or production option changes.
pub const std_options: std.Options = .{ .signal_stack_size = null };
comptime {
    if (!std.Thread.use_pthreads) @compileError("the low-TLS witness retains the original pthread backend");
    if (builtin.mode != .Debug and builtin.mode != .ReleaseSafe)
        @compileError("the observer stack witness requires runtime safety checks");
}

// Keep allocator metadata out of the measured worker's stack, as the default
// std.testing allocator does. Both real Host allocations remain leak-checked.
var allocator_state: std.heap.DebugAllocator(.{
    .stack_trace_frames = if (std.debug.sys_can_stack_trace) 10 else 0,
    .resize_stack_traces = true,
}) = .init;
const requested_stack_bytes = 128 * 1024;
const Worker = struct {
    entered: bool = false,
    returned: bool = false,
    failure: ?anyerror = null,
    fn call(self: *@This()) void {
        self.entered = true;
        self.check() catch |err| {
            self.failure = err;
        };
        self.returned = true;
    }
    fn check(_: *@This()) !void {
        const host = try bridge.Host.create(allocator_state.allocator(), try bridge.Host.requiredBytes());
        errdefer host.destroy() catch |err| {
            std.debug.print("observer low-TLS secondary host cleanup: {s}\n", .{@errorName(err)});
        };
        if (@as(usize, @sizeOf(bridge.Host) + o.Storage.requiredBytes()) != try bridge.Host.requiredBytes())
            return error.HostByteLedgerMismatch;
        try host.destroy();
    }
};

pub fn main() !void {
    var allocator_live = true;
    defer if (allocator_live) {
        if (allocator_state.deinit() == .leak)
            std.debug.print("observer low-TLS failure cleanup retained allocation\n", .{});
    };
    std.debug.print("observer low-TLS witness: mode={s} signal_stack_size=null requested_stack_bytes={d}\n", .{ @tagName(builtin.mode), requested_stack_bytes });
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = requested_stack_bytes }, Worker.call, .{&worker});
    thread.join();
    // Thread.join supplies the synchronization for these ordinary worker fields.
    std.debug.print("observer low-TLS worker: entered={any} returned={any} error={s}\n", .{ worker.entered, worker.returned, if (worker.failure) |err| @errorName(err) else "none" });
    if (!worker.entered or !worker.returned) return error.WorkerDidNotReturn;
    if (worker.failure) |err| return err;
    const leak = allocator_state.deinit();
    allocator_live = false;
    if (leak == .leak) return error.LeakedHostAllocation;
    std.debug.print("observer low-TLS witness: 1/1 completed, allocations returned\n", .{});
}
