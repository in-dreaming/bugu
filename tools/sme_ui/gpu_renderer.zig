//! Existing in-dreaming/gpu resources only. Caller owns window, device, surface,
//! render pass and submission. This renderer must only run on the tool thread.
const std = @import("std");
const gpu = @import("gpu_adapter");
const c = gpu.c;
const diagnostic = gpu.startup_diagnostics;
const ui = @import("sme-ui");
pub const Error = error{ GpuFailed, GpuUnavailable, InvalidRenderInput, RenderCapacity, OutOfMemory };
pub const max_quads = 8192;
pub const max_atlas_pixels = 4096 * 4096;
pub const Color = [4]f32;
pub const Viewport = struct { width: u32, height: u32 };
/// Matches six float4 fields in glyph_draw.slang exactly, including alignment.
pub const Quad = extern struct {
    rect: [4]f32,
    atlas: [4]f32,
    clip: [4]f32,
    foreground: Color,
    background: Color,
    viewport: [4]f32,
};
comptime {
    std.debug.assert(@sizeOf(Quad) == 96);
}
pub fn glyphQuad(placement: ui.layout.Placement, viewport: Viewport, atlas_width: u16, foreground: Color, background: Color, clip: ui.layout.Rect) Quad {
    return .{
        .rect = .{ placement.x, placement.y, @floatFromInt(placement.entry.metrics.width), @floatFromInt(placement.entry.metrics.height) },
        .atlas = .{ @floatFromInt(placement.entry.x), @floatFromInt(placement.entry.y), @floatFromInt(placement.entry.metrics.width), @floatFromInt(placement.entry.metrics.height) },
        .clip = .{ clip.x, clip.y, clip.x + clip.width, clip.y + clip.height },
        .foreground = foreground,
        .background = background,
        .viewport = .{ @floatFromInt(viewport.width), @floatFromInt(viewport.height), @floatFromInt(atlas_width), 0 },
    };
}
pub fn solidQuad(rect: ui.layout.Rect, viewport: Viewport, color: Color, clip: ui.layout.Rect) Quad {
    return .{
        .rect = .{ rect.x, rect.y, rect.width, rect.height },
        .atlas = .{ 0, 0, 0, 0 },
        .clip = .{ clip.x, clip.y, clip.x + clip.width, clip.y + clip.height },
        .foreground = color,
        .background = color,
        .viewport = .{ @floatFromInt(viewport.width), @floatFromInt(viewport.height), 0, 1 },
    };
}
pub const Capacity = struct { quads: u32 = ui.profile.draw_quads, atlas_pixels: u32 = ui.profile.atlas_width * ui.profile.atlas_height };
pub const Renderer = struct {
    allocator: std.mem.Allocator,
    device: c.GpuDevice,
    queue: c.GpuCommandQueue,
    compiler: c.GpuShaderCompiler = null,
    program: c.GpuShaderProgram = null,
    pipeline: c.GpuRenderPipeline = null,
    pipeline_layout: c.GpuPipelineLayout = null,
    pool: c.GpuDescriptorPool = null,
    descriptor: c.GpuDescriptorSet = null,
    quad_buffer: c.GpuBufferHandle = .{ .index = 0, .generation = 0 },
    coverage_buffer: c.GpuBufferHandle = .{ .index = 0, .generation = 0 },
    packed_coverage: []u32 = &.{},
    capacity: Capacity,
    uploaded_quads: u32 = 0,
    uploaded_viewport: Viewport = .{ .width = 0, .height = 0 },
    ready: bool = false,

    /// Shader path must resolve to this task's glyph_draw.slang. No GPU fallback.
    pub fn init(allocator: std.mem.Allocator, device: c.GpuDevice, queue: c.GpuCommandQueue, format: c.GpuFormat, capacity: Capacity, shader_path: [:0]const u8) Error!Renderer {
        if (device == null or queue == null or format == c.GPU_FORMAT_UNDEFINED) return error.GpuUnavailable;
        if (capacity.quads == 0 or capacity.quads > max_quads or capacity.atlas_pixels == 0 or capacity.atlas_pixels > max_atlas_pixels) return error.RenderCapacity;
        var self: Renderer = .{ .allocator = allocator, .device = device, .queue = queue, .capacity = capacity };
        errdefer self.deinit();
        self.packed_coverage = try allocator.alloc(u32, (@as(usize, capacity.atlas_pixels) + 3) / 4);
        try checkStartup(c.gpuCreateShaderCompiler(device, &self.compiler), "gpuCreateShaderCompiler");
        var compile_desc: c.GpuShaderCompileDesc = .{
            .sourcePath = shader_path.ptr,
            .entryPoint = "vertexMain",
            .fragmentEntryPoint = "fragmentMain",
            .target = c.GPU_SHADER_TARGET_SPIRV,
            .defineNames = null,
            .defineValues = null,
            .defineCount = 0,
        };
        const compile_result = c.gpuCompileShader(self.compiler, &compile_desc, &self.program);
        if (compile_result != c.GPU_SUCCESS) {
            const text = c.gpuGetShaderCompileDiagnostic(self.compiler);
            try diagnostic.check(compile_result, "gpuCompileShader", diagnostic.snapshot(.shader_compiler_before_cleanup, if (text == null) null else @ptrCast(text)));
        }
        var color_target: c.GpuColorTargetDesc = .{ .format = format };
        var pipeline_desc: c.GpuRenderPipelineDesc = .{
            .program = self.program,
            .primitiveTopology = c.GPU_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
            .targets = &color_target,
            .targetCount = 1,
            .label = "sme_ui_glyphs_opaque",
        };
        try checkStartup(c.gpuCreateRenderPipeline(device, &pipeline_desc, &self.pipeline), "gpuCreateRenderPipeline");
        try checkStartup(c.gpuReflectPipelineLayout(self.program, &self.pipeline_layout), "gpuReflectPipelineLayout");
        var pool_desc: c.GpuDescriptorPoolDesc = .{ .maxSets = 1, .maxBindingsPerSet = 2 };
        try checkStartup(c.gpuCreateDescriptorPool(device, &pool_desc, &self.pool), "gpuCreateDescriptorPool");
        var quad_desc: c.GpuBufferDesc = .{
            .size = @as(u64, capacity.quads) * @sizeOf(Quad),
            .elementSize = @sizeOf(Quad),
            .usage = c.GPU_BUFFER_USAGE_SHADER_RESOURCE | c.GPU_BUFFER_USAGE_COPY_DEST,
            .label = "sme_ui_quads",
        };
        try checkStartup(c.gpuCreateBuffer(device, &quad_desc, &self.quad_buffer), "gpuCreateBuffer.quads");
        var coverage_desc: c.GpuBufferDesc = .{
            .size = self.packed_coverage.len * @sizeOf(u32),
            .elementSize = @sizeOf(u32),
            .usage = c.GPU_BUFFER_USAGE_SHADER_RESOURCE | c.GPU_BUFFER_USAGE_COPY_DEST,
            .label = "sme_ui_packed_coverage",
        };
        try checkStartup(c.gpuCreateBuffer(device, &coverage_desc, &self.coverage_buffer), "gpuCreateBuffer.coverage");
        try checkStartup(c.gpuAllocateDescriptorSet(self.pool, self.pipeline_layout, 0, &self.descriptor), "gpuAllocateDescriptorSet");
        try self.bindBuffer("gQuads", self.quad_buffer, quad_desc.size);
        try self.bindBuffer("gCoverage", self.coverage_buffer, coverage_desc.size);
        return self;
    }
    fn bindBuffer(self: *Renderer, comptime name: [*:0]const u8, buffer: c.GpuBufferHandle, size: u64) Error!void {
        var write: c.GpuDescriptorWrite = .{
            .type = c.GPU_DESCRIPTOR_WRITE_BUFFER,
            .buffer = buffer,
            .bufferOffset = 0,
            .bufferRange = size,
            .texture = .{ .index = 0, .generation = 0 },
            .sampler = .{ .index = 0, .generation = 0 },
        };
        try checkStartup(c.gpuUpdateDescriptorSetByName(self.descriptor, name, &write), "gpuUpdateDescriptorSetByName." ++ std.mem.span(name));
    }
    /// Call before beginning this frame's render pass. Waits only on the tool's
    /// graphics queue, preventing buffer reuse while a prior frame reads it.
    pub fn upload(self: *Renderer, atlas: *const ui.atlas.Atlas, quads: []const Quad, viewport: Viewport) Error!void {
        self.ready = false;
        self.uploaded_quads = 0;
        if (self.device == null or self.queue == null) return error.GpuUnavailable;
        if (quads.len > self.capacity.quads or atlas.coverage.len > self.capacity.atlas_pixels) return error.RenderCapacity;
        if (viewport.width == 0 or viewport.height == 0 or viewport.width > 65536 or viewport.height > 65536) return error.InvalidRenderInput;
        if (atlas.width == 0 or atlas.height == 0 or atlas.width > ui.atlas.max_dimension or atlas.height > ui.atlas.max_dimension or atlas.coverage.len != @as(usize, atlas.width) * atlas.height) return error.InvalidRenderInput;
        for (quads) |quad| try validateQuad(quad, atlas.width, atlas.height, viewport);
        try check(c.gpuQueueWaitOnHost(self.queue));
        try packCoverage(self.packed_coverage, atlas.coverage);
        const packed_count = (atlas.coverage.len + 3) / 4;
        try check(c.gpuUploadToBuffer(self.device, self.coverage_buffer, self.packed_coverage.ptr, packed_count * @sizeOf(u32), 0));
        if (quads.len != 0) try check(c.gpuUploadToBuffer(self.device, self.quad_buffer, quads.ptr, quads.len * @sizeOf(Quad), 0));
        self.uploaded_quads = @intCast(quads.len);
        self.uploaded_viewport = viewport;
        self.ready = true;
    }
    /// Uses caller's pass. Caller must submit this pass before the next upload.
    pub fn encode(self: *Renderer, pass: c.GpuRenderPassEncoder, viewport: Viewport) Error!void {
        if (!self.ready or pass == null or viewport.width != self.uploaded_viewport.width or viewport.height != self.uploaded_viewport.height) return error.InvalidRenderInput;
        c.gpuCmdBindRenderPipeline(pass, self.pipeline);
        c.gpuCmdBindDescriptorSetPass(pass, self.pipeline_layout, 0, self.descriptor);
        c.gpuCmdSetViewport(pass, 0, 0, @floatFromInt(viewport.width), @floatFromInt(viewport.height));
        if (self.uploaded_quads != 0) c.gpuCmdDraw(pass, self.uploaded_quads * 6, 1, 0, 0);
        self.ready = false;
    }
    pub fn deinit(self: *Renderer) void {
        if (self.queue != null) _ = c.gpuQueueWaitOnHost(self.queue);
        if (self.descriptor != null) c.gpuFreeDescriptorSet(self.descriptor);
        if (self.device != null and c.gpuHandleIsValid(self.quad_buffer)) _ = c.gpuDestroyBuffer(self.device, self.quad_buffer);
        if (self.device != null and c.gpuHandleIsValid(self.coverage_buffer)) _ = c.gpuDestroyBuffer(self.device, self.coverage_buffer);
        if (self.pool != null) c.gpuDestroyDescriptorPool(self.pool);
        if (self.pipeline_layout != null) c.gpuDestroyPipelineLayout(self.pipeline_layout);
        if (self.device != null and self.pipeline != null) c.gpuDestroyRenderPipeline(self.device, self.pipeline);
        if (self.program != null) c.gpuDestroyShaderProgram(self.program);
        if (self.compiler != null) c.gpuDestroyShaderCompiler(self.compiler);
        self.allocator.free(self.packed_coverage);
        self.* = .{ .allocator = self.allocator, .device = null, .queue = null, .capacity = self.capacity };
    }
};
fn checkStartup(result: c.GpuResult, comptime stage: []const u8) Error!void {
    try diagnostic.check(result, stage, diagnostic.snapshot(.unavailable, null));
}
fn check(result: c.GpuResult) Error!void {
    if (result != c.GPU_SUCCESS) return error.GpuFailed;
}
pub fn validateQuad(quad: Quad, width: u16, height: u16, viewport: Viewport) Error!void {
    inline for (.{ "rect", "atlas", "clip", "foreground", "background", "viewport" }) |field| {
        for (@field(quad, field)) |value| if (!std.math.isFinite(value)) return error.InvalidRenderInput;
    }
    if (!std.math.isFinite(quad.rect[0] + quad.rect[2]) or !std.math.isFinite(quad.rect[1] + quad.rect[3])) return error.InvalidRenderInput;
    if (quad.rect[2] < 0 or quad.rect[3] < 0 or quad.clip[2] < quad.clip[0] or quad.clip[3] < quad.clip[1]) return error.InvalidRenderInput;
    if (quad.foreground[3] != 1 or quad.background[3] != 1) return error.InvalidRenderInput;
    for (quad.foreground[0..3]) |value| if (value < 0 or value > 1) return error.InvalidRenderInput;
    for (quad.background[0..3]) |value| if (value < 0 or value > 1) return error.InvalidRenderInput;
    if (quad.viewport[0] != @as(f32, @floatFromInt(viewport.width)) or quad.viewport[1] != @as(f32, @floatFromInt(viewport.height))) return error.InvalidRenderInput;
    if (quad.viewport[3] == 1) return;
    if (quad.viewport[3] != 0 or quad.viewport[2] != @as(f32, @floatFromInt(width))) return error.InvalidRenderInput;
    // Shader sampling clamps to [origin, origin + extent - 1] before uint
    // conversion. Every atlas field therefore denotes an integral texel.
    for (quad.atlas) |value| if (@floor(value) != value) return error.InvalidRenderInput;
    if (quad.atlas[0] < 0 or quad.atlas[1] < 0 or quad.atlas[2] < 1 or quad.atlas[3] < 1 or
        quad.atlas[0] + quad.atlas[2] > @as(f32, @floatFromInt(width)) or quad.atlas[1] + quad.atlas[3] > @as(f32, @floatFromInt(height))) return error.InvalidRenderInput;
}

/// Shared by uploads and headless payload validation. Explicit numeric packing
/// matches the shader's explicit low-byte-first unpacking.
pub fn packCoverage(output: []u32, coverage: []const u8) Error!void {
    if (coverage.len > max_atlas_pixels or output.len < (coverage.len + 3) / 4) return error.RenderCapacity;
    @memset(output, 0);
    for (coverage, 0..) |value, i| output[i / 4] |= @as(u32, value) << @as(u5, @intCast((i % 4) * 8));
}
