//! Production GPU ownership and render submission. Failures remain explicit;
//! no software renderer, fake frame, alternate SDL, or Engine preview fallback.
const std = @import("std");
const gpu = @import("gpu_adapter");
const c = gpu.c;
const diagnostic = gpu.startup_diagnostics;
// Existing statically linked SDL API. Never call before platform init has
// actually entered SDL (the dynapi-override guard must remain the first call).
extern fn SDL_GetError() callconv(.c) ?[*:0]const u8;
fn checkStartup(result: c.GpuResult, comptime stage: []const u8, sdl: bool) gpu.GpuError!void {
    if (result == c.GPU_SUCCESS) return;
    const detail = if (sdl and result == c.GPU_ERROR_INTERNAL)
        diagnostic.snapshot(.sdl_reported_after_gpu_return, SDL_GetError())
    else
        diagnostic.snapshot(.unavailable, null);
    try diagnostic.check(result, stage, detail);
}
const ui = @import("sme-ui");
const render = @import("sme-ui-renderer");
const platform_mod = @import("platform.zig");
pub const view = @import("view.zig");
pub const Host = struct {
    window: c.GpuWindow = null,
    device: c.GpuDevice = null,
    surface: c.GpuSurface = null,
    queue: c.GpuCommandQueue = null,
    format: c.GpuFormat = c.GPU_FORMAT_UNDEFINED,
    initialized: bool = false,
    renderer: ?render.Renderer = null,
    pub fn init(a: std.mem.Allocator) !Host { return initNamed(a, "SME Authoring"); }
    /// Shared qualified GPU shell; title is metadata, never a runtime channel.
    pub fn initNamed(a: std.mem.Allocator, title: [:0]const u8) !Host {
        return initNamedWithShader(a, title, "tools/sme_ui/glyph_draw.slang");
    }
    /// Production entries pass an explicitly resolved, validated resource path.
    pub fn initNamedWithShader(a: std.mem.Allocator, title: [:0]const u8, shader_path: [:0]const u8) !Host {
        if (comptime !platform_mod.available) return error.PlatformV3Unavailable;
        var self: Host = .{};
        errdefer self.deinit();
        // First SDL operation; the matching static overlay rejects dynapi override.
        try checkStartup(c.gpuPlatformInit(), "platform_init", true);
        self.initialized = true;
        if (!c.gpuPlatformTextSessionsEnabled()) return error.NativeTextSessionsBuildDisabled;
        var window: c.GpuWindowDesc = .{ .title = title.ptr, .width = 1280, .height = 800, .fullscreen = false, .resizable = true, .vsync = true };
        try checkStartup(c.gpuCreateWindow(&window, &self.window), "window_create", true);
        var device: c.GpuDeviceDesc = .{ .appName = title.ptr, .adapterIndex = 0, .enableDebugLayer = false, .preferredBackend = c.GPU_BACKEND_DEFAULT };
        try checkStartup(c.gpuCreateDevice(&device, &self.device), "device_create", false);
        try checkStartup(c.gpuCreateSurface(self.device, self.window, c.GPU_SURFACE_TYPE_VULKAN, &self.surface), "surface_create", false);
        self.format = c.gpuSurfaceGetPreferredFormat(self.surface);
        try checkStartup(c.gpuGetQueue(self.device, c.GPU_QUEUE_TYPE_GRAPHICS, &self.queue), "graphics_queue", false);
        self.renderer = render.Renderer.init(a, self.device, self.queue, self.format, .{}, shader_path) catch |err| {
            std.log.err("SME native startup: stage=renderer_init error={s}", .{@errorName(err)});
            return err;
        };
        return self;
    }
    pub fn deinit(self: *Host) void {
        if (self.renderer) |*renderer| renderer.deinit();
        if (self.queue != null) _ = c.gpuQueueWaitOnHost(self.queue);
        if (self.surface != null) {
            _ = c.gpuSurfaceUnconfigure(self.surface);
            c.gpuDestroySurface(self.device, self.surface);
        }
        if (self.device != null) c.gpuDestroyDevice(self.device);
        if (self.window != null) c.gpuDestroyWindow(self.window);
        if (self.initialized) c.gpuPlatformShutdown();
        self.* = .{};
    }
    fn finishUnused(self: *Host, encoder: c.GpuCommandEncoder) void {
        // The current GPU public API owns/reclaims finished buffers only through
        // queue submission. Submit this empty/error frame to release ownership;
        // never report it as a successful application frame.
        if (c.gpuFinishCommandEncoder(encoder)) |command| {
            var commands = [_]c.GpuCommandBuffer{command};
            _ = c.gpuQueueSubmit(self.queue, 1, &commands);
        }
    }
    pub fn draw(self: *Host, atlas: *const ui.atlas.Atlas, quads: []const render.Quad, viewport: render.Viewport) !void {
        const renderer = if (self.renderer) |*value| value else return error.GpuUnavailable;
        try renderer.upload(atlas, quads, viewport);
        var texture: c.GpuSurfaceTexture = null;
        try gpu.check(c.gpuSurfaceAcquireNextImage(self.surface, &texture));
        defer c.gpuSurfaceTextureRelease(texture);
        const encoder = c.gpuBeginCommandEncoder(self.device, self.queue) orelse return error.GpuFailed;
        var attachment: c.GpuRenderPassColorAttachment = .{ .attachment = texture, .textureHandle = .{ .index = 0, .generation = 0 }, .viewHandle = .{ .index = 0, .generation = 0 }, .mipLevel = 0, .loadOp = c.GPU_LOAD_OP_CLEAR, .storeOp = c.GPU_STORE_OP_STORE, .clearValue = .{ 0.045, 0.057, 0.072, 1 } };
        var pass_desc: c.GpuRenderPassDesc = .{ .colorAttachmentCount = 1, .colorAttachments = &attachment, .depthAttachment = null };
        const pass = c.gpuCmdBeginRenderPass(encoder, &pass_desc);
        if (pass == null) {
            // Finish the allocated encoder even when pass creation fails.
            self.finishUnused(encoder);
            return error.GpuFailed;
        }
        renderer.encode(pass, viewport) catch |err| {
            c.gpuCmdEndRenderPass(pass);
            self.finishUnused(encoder);
            return err;
        };
        c.gpuCmdEndRenderPass(pass);
        const command = c.gpuFinishCommandEncoder(encoder) orelse return error.GpuFailed;
        var commands = [_]c.GpuCommandBuffer{command};
        try gpu.check(c.gpuQueueSubmit(self.queue, 1, &commands));
        try gpu.check(c.gpuSurfacePresent(self.surface));
    }
};
pub const Platform = platform_mod.Platform;
