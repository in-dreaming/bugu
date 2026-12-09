//! Actual read-only draw-list adapter for the existing TASK027 UI/GPU renderer.
//! Caller owns its existing window/device/render pass, font and atlas. No input,
//! RHI or window replacement, and no GPU/audio interaction is introduced here.
const std = @import("std");
const ui = @import("sme-ui");
const render = @import("sme-ui-renderer");
const panels = @import("sme-debug-panels");
pub const DrawList = struct {
    allocator: std.mem.Allocator,
    quads: [ui.profile.draw_quads]render.Quad,
    placements: [panels.text_bytes]ui.layout.Placement,
    count: usize,
    scroll: ui.widgets.Scroll,

    pub fn create(allocator: std.mem.Allocator, budget: usize) !*DrawList {
        if (budget < @sizeOf(DrawList)) return error.ObserverBudgetExceeded;
        const self = try allocator.create(DrawList);
        @memset(std.mem.asBytes(self), 0);
        self.allocator = allocator;
        self.scroll = .{};
        return self;
    }
    pub fn destroy(self: *DrawList) void { self.allocator.destroy(self); }
    fn add(self: *DrawList, quad: render.Quad) !void {
        if (self.count == self.quads.len) return error.RenderCapacity;
        self.quads[self.count] = quad;
        self.count += 1;
    }
    pub fn wheel(self: *DrawList, delta: ui.geometry.Point, model: *const panels.Panels, viewport: render.Viewport) !void {
        try self.scroll.wheel(delta, .{ .x = @max(@as(f32, @floatFromInt(viewport.width)), panels.text_bytes * 10 + 24), .y = @floatFromInt(model.count * 26 + 24) }, .{ .x = @floatFromInt(viewport.width), .y = @floatFromInt(viewport.height) });
    }
    /// On any capacity/layout failure, return no valid draw list to the caller.
    /// Text uses the existing bounded font/atlas/layout and glyphQuad pipeline.
    pub fn prepare(self: *DrawList, model: *const panels.Panels, atlas: *ui.atlas.Atlas, viewport: render.Viewport) ![]const render.Quad {
        self.count = 0;
        errdefer self.count = 0;
        if (viewport.width < 64 or viewport.height < 32 or viewport.width > 65536 or viewport.height > 65536) return error.InvalidViewport;
        // New publications, pagination and resize can shrink the owned view.
        // Clamp stale offsets even when no wheel event arrives this frame.
        try self.wheel(.{}, model, viewport);
        const bounds: ui.layout.Rect = .{ .x = 0, .y = 0, .width = @floatFromInt(viewport.width), .height = @floatFromInt(viewport.height) };
        try self.add(render.solidQuad(bounds, viewport, .{ 0.045, 0.055, 0.075, 1 }, bounds));
        const width = bounds.width - 24;
        for (0..model.count) |index| {
            const y = 12 + @as(f32, @floatFromInt(index * 26)) - self.scroll.offset.y;
            if (y < 0 or y + 24 > bounds.height) continue;
            const row = model.rowAt(index).?;
            const area: ui.layout.Rect = .{ .x = 12, .y = y, .width = width, .height = 24 };
            if (model.selected == index) try self.add(render.solidQuad(area, viewport, .{ 0.14, 0.20, 0.28, 1 }, bounds));
            const background: render.Color = if (model.selected == index) .{ 0.14, 0.20, 0.28, 1 } else .{ 0.045, 0.055, 0.075, 1 };
            const color: render.Color = switch (row.tone) {
                .normal => .{ 0.85, 0.88, 0.92, 1 }, .warning => .{ 1, 0.73, 0.35, 1 },
                .unavailable => .{ 0.53, 0.58, 0.65, 1 }, .heading => .{ 0.51, 0.83, 0.94, 1 },
            };
            var text_area = area;
            text_area.x -= self.scroll.offset.x;
            text_area.width = 65536; // Preserve full text; the existing GPU clip bounds hide offscreen ink.
            const text = try ui.layout.text(atlas, row.label(), .{ .bounds = text_area, .pixels = 16, .line_height = 22, .wrap = false }, &self.placements);
            for (text.glyphs) |glyph| try self.add(render.glyphQuad(glyph, viewport, atlas.width, color, background, bounds));
        }
        return self.quads[0..self.count];
    }
};
