//! CPU-side real pinned-font/atlas -> production draw-list validation.
//! This does not create a GPU or qualify a graphical driver/window.
const std = @import("std");
const ui = @import("sme-ui");
const render = @import("sme-ui-renderer");
const panels = @import("sme-debug-panels");
const drawing = @import("sme-debug-gpu-panels");
const t = std.testing;
test "debugger real glyph draw commands obey opaque renderer contract after selection and scroll" {
    var font = try ui.font.Font.initFile(ui.font.default_font_path);
    defer font.deinit();
    const pixels = try t.allocator.alloc(u8, ui.profile.atlas_width * ui.profile.atlas_height);
    defer t.allocator.free(pixels);
    const entries = try t.allocator.alloc(ui.atlas.Entry, ui.profile.glyph_entries);
    defer t.allocator.free(entries);
    var atlas = try ui.atlas.Atlas.init(&font, ui.profile.atlas_width, ui.profile.atlas_height, pixels, entries);
    const p = try panels.Panels.create(t.allocator, @sizeOf(panels.Panels));
    defer p.destroy();
    try p.fromFailure(error.ConnectionRefused);
    const draw = try drawing.DrawList.create(t.allocator, @sizeOf(drawing.DrawList));
    defer draw.destroy();
    const viewport: render.Viewport = .{ .width = 640, .height = 480 };
    for (0..3) |pass| {
        if (pass == 1) try p.select(1);
        if (pass == 2) try draw.wheel(.{ .x = -10, .y = -2 }, p, viewport);
        const quads = try draw.prepare(p, &atlas, viewport);
        try t.expect(quads.len > 2);
        for (quads) |quad| try render.validateQuad(quad, atlas.width, atlas.height, viewport);
    }
    // Simulate a previous long owned page before replacement by this short one.
    draw.scroll.offset.y = 10000;
    const after_shrink = try draw.prepare(p, &atlas, viewport);
    try t.expectEqual(@as(f32, 0), draw.scroll.offset.y);
    try t.expect(after_shrink.len > 2);
    for (after_shrink) |quad| try render.validateQuad(quad, atlas.width, atlas.height, viewport);
}
