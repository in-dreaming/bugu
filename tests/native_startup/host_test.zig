const std = @import("std");
const gpu = @import("gpu_adapter");
const Host = @import("host").Host;
var sdl_reads: usize = 0;
var log_count: usize = 0;
var log_buffer: [1024]u8 = undefined;
var last_log: []const u8 = "";
pub const std_options: std.Options = .{ .logFn = log };
fn log(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    log_count += 1;
    last_log = std.fmt.bufPrint(&log_buffer, fmt, args) catch unreachable;
}
export fn SDL_GetError() callconv(.c) ?[*:0]const u8 {
    sdl_reads += 1;
    return "Not enough memory resources are available to process this command.";
}
fn failures() !void {
    const expected = [_][]const u8{ &.{}, &.{6}, &.{ 5, 6 }, &.{ 4, 5, 6 }, &.{ 2, 3, 4, 5, 6 }, &.{ 1, 2, 3, 4, 5, 6 } };
    const stages = [_][]const u8{ "platform_init", "window_create", "device_create", "surface_create", "graphics_queue", "renderer_init" };
    for (1..7) |n| {
        gpu.reset(@intCast(n));
        sdl_reads = 0;
        log_count = 0;
        try std.testing.expectError(error.GpuFailed, Host.init(std.heap.page_allocator));
        try std.testing.expectEqualSlices(u8, expected[n - 1], gpu.cleanup[0..gpu.cleanups]);
        try std.testing.expectEqual(@as(usize, if (n <= 2) 1 else 0), sdl_reads);
        try std.testing.expectEqual(@as(usize, 1), log_count);
        try std.testing.expect(std.mem.indexOf(u8, last_log, stages[n - 1]) != null);
        try std.testing.expectEqual(@as(u8, @intCast(@min(n, 5))), gpu.calls);
    }
}
fn success() !void {
    gpu.reset(0);
    sdl_reads = 0;
    log_count = 0;
    var host = try Host.init(std.heap.page_allocator);
    host.deinit();
    try std.testing.expectEqual(@as(usize, 0), sdl_reads);
    try std.testing.expectEqual(@as(usize, 0), log_count);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6 }, gpu.cleanup[0..gpu.cleanups]);
    try std.testing.expect(!host.initialized);
}

pub fn main() !void {
    try failures();
    try success();
    gpu.reset(1);
    gpu.error_code = -3;
    sdl_reads = 0;
    try std.testing.expectError(error.GpuFailed, Host.init(std.heap.page_allocator));
    try std.testing.expectEqual(@as(usize, 0), sdl_reads);
    try std.testing.expectEqual(@as(usize, 0), gpu.cleanups);
    try std.testing.expect(std.mem.indexOf(u8, last_log, "detail_source=unavailable") != null);
    std.debug.print("Host actual init/deinit: 6 failure stages + success passed\n", .{});
}
