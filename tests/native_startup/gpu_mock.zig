pub const startup_diagnostics = @import("diagnostic");
pub const GpuError = error{GpuFailed};
pub var failure: u8 = 0;
pub var error_code: i32 = -5;
pub var calls: u8 = 0;
pub var cleanup: [8]u8 = @splat(0);
pub var cleanups: usize = 0;
pub fn reset(f: u8) void {
    failure = f;
    error_code = -5;
    calls = 0;
    cleanups = 0;
    cleanup = @splat(0);
}
fn record(n: u8) void {
    cleanup[cleanups] = n;
    cleanups += 1;
}
fn next() i32 {
    calls += 1;
    return if (failure == calls) error_code else 0;
}
fn handle() ?*anyopaque {
    return @ptrFromInt(16);
}
pub const c = struct {
    pub const GpuResult = i32;
    pub const GPU_SUCCESS = 0;
    pub const GPU_ERROR_INTERNAL = -5;
    pub const GpuWindow = ?*anyopaque;
    pub const GpuDevice = ?*anyopaque;
    pub const GpuSurface = ?*anyopaque;
    pub const GpuCommandQueue = ?*anyopaque;
    pub const GpuFormat = u32;
    pub const GPU_FORMAT_UNDEFINED = 0;
    pub const GPU_BACKEND_DEFAULT = 0;
    pub const GPU_SURFACE_TYPE_VULKAN = 0;
    pub const GPU_QUEUE_TYPE_GRAPHICS = 0;
    pub const GpuPlatformEventV3 = struct {};
    pub fn gpuWindowBeginTextInputSessionV1() void {}
    pub const GpuWindowDesc = struct { title: [*:0]const u8, width: u32, height: u32, fullscreen: bool, resizable: bool, vsync: bool };
    pub const GpuDeviceDesc = struct { appName: [*:0]const u8, adapterIndex: u32, enableDebugLayer: bool, preferredBackend: u32 };
    pub fn gpuPlatformInit() i32 {
        return next();
    }
    pub fn gpuPlatformTextSessionsEnabled() bool {
        return true;
    }
    pub fn gpuCreateWindow(_: *GpuWindowDesc, out: *GpuWindow) i32 {
        const r = next();
        if (r == 0) out.* = handle();
        return r;
    }
    pub fn gpuCreateDevice(_: *GpuDeviceDesc, out: *GpuDevice) i32 {
        const r = next();
        if (r == 0) out.* = handle();
        return r;
    }
    pub fn gpuCreateSurface(_: GpuDevice, _: GpuWindow, _: u32, out: *GpuSurface) i32 {
        const r = next();
        if (r == 0) out.* = handle();
        return r;
    }
    pub fn gpuSurfaceGetPreferredFormat(_: GpuSurface) u32 {
        return 1;
    }
    pub fn gpuGetQueue(_: GpuDevice, _: u32, out: *GpuCommandQueue) i32 {
        const r = next();
        if (r == 0) out.* = handle();
        return r;
    }
    pub fn gpuQueueWaitOnHost(_: GpuCommandQueue) i32 {
        record(1);
        return 0;
    }
    pub fn gpuSurfaceUnconfigure(_: GpuSurface) i32 {
        record(2);
        return 0;
    }
    pub fn gpuDestroySurface(_: GpuDevice, _: GpuSurface) void {
        record(3);
    }
    pub fn gpuDestroyDevice(_: GpuDevice) void {
        record(4);
    }
    pub fn gpuDestroyWindow(_: GpuWindow) void {
        record(5);
    }
    pub fn gpuPlatformShutdown() void {
        record(6);
    }
};
