const std = @import("std");
const gpu = @import("gpu_adapter");
pub const Renderer = struct {
    pub fn init(_: std.mem.Allocator, _: gpu.c.GpuDevice, _: gpu.c.GpuCommandQueue, _: gpu.c.GpuFormat, _: struct {}, _: [:0]const u8) !Renderer {
        if (gpu.failure == 6) return error.GpuFailed;
        return .{};
    }
    pub fn deinit(_: *Renderer) void {}
};
