//! Compile-only public API check, registered as a static-library build target.
//! This proves semantic compilation of the real resource/upload/draw path. It
//! does not claim a GPU device, window, shader execution, or IME smoke succeeded.
const std = @import("std");
const renderer = @import("sme-ui-renderer");
const gpu = @import("gpu_adapter");
const ui = @import("sme-ui");
export fn sme_ui_renderer_api_check(device: gpu.c.GpuDevice, queue: gpu.c.GpuCommandQueue, pass: gpu.c.GpuRenderPassEncoder, format: gpu.c.GpuFormat, atlas: *const ui.atlas.Atlas) c_int {
    var instance = renderer.Renderer.init(std.heap.c_allocator, device, queue, format, .{}, "tools/sme_ui/glyph_draw.slang") catch return 1;
    defer instance.deinit();
    const viewport: renderer.Viewport = .{ .width = 800, .height = 600 };
    const bounds: ui.layout.Rect = .{ .x = 0, .y = 0, .width = 800, .height = 600 };
    const quads = [_]renderer.Quad{renderer.solidQuad(bounds, viewport, .{ 0.1, 0.1, 0.1, 1 }, bounds)};
    instance.upload(atlas, &quads, viewport) catch return 2;
    instance.encode(pass, viewport) catch return 3;
    return 0;
}
