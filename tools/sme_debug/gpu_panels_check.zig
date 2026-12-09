//! Future normal-build static-library consumer of the real shared GPU path.
//! Source only until compiled; it provides no device/window/render smoke verdict.
const std = @import("std");
const panels = @import("sme-debug-panels");
const draw = @import("sme-debug-gpu-panels");
const renderer = @import("sme-ui-renderer");
const ui = @import("sme-ui");
const gpu = @import("gpu_adapter");
export fn sme_debug_gpu_panels_api_check(device: gpu.c.GpuDevice, queue: gpu.c.GpuCommandQueue, pass: gpu.c.GpuRenderPassEncoder, format: gpu.c.GpuFormat, atlas: *ui.atlas.Atlas, model: *const panels.Panels) c_int {
    const list = draw.DrawList.create(std.heap.c_allocator, @sizeOf(draw.DrawList)) catch return 1;
    defer list.destroy();
    var render = renderer.Renderer.init(std.heap.c_allocator, device, queue, format, .{}, "tools/sme_ui/glyph_draw.slang") catch return 2;
    defer render.deinit();
    const viewport: renderer.Viewport = .{ .width = 1280, .height = 800 };
    const quads = list.prepare(model, atlas, viewport) catch return 3;
    render.upload(atlas, quads, viewport) catch return 4;
    render.encode(pass, viewport) catch return 5;
    return 0;
}
