const std = @import("std");
const ui = @import("sme-ui");
const font = ui.font;
const atlas_mod = ui.atlas;
const layout = ui.layout;

test "FreeType really rasterizes licensed Latin and Chinese outlines" {
    var face = try font.Font.initFile(font.default_font_path);
    defer face.deinit();
    var bitmap: [font.max_raster_bytes]u8 = undefined;
    for ([_]u21{ 'A', 'g', '中', '文' }) |cp| {
        @memset(&bitmap, 0);
        const glyph = try face.rasterize(cp, 32, &bitmap);
        try std.testing.expect(glyph.glyph_index != 0);
        try std.testing.expect(glyph.width > 0 and glyph.height > 0 and glyph.advance > 0);
        var sum: usize = 0;
        var fractional: usize = 0;
        for (bitmap[0 .. @as(usize, glyph.width) * glyph.height]) |coverage| {
            sum += coverage;
            fractional += @intFromBool(coverage > 0 and coverage < 255);
        }
        try std.testing.expect(sum > 255);
        try std.testing.expect(fractional > 0);
    }
    try std.testing.expect(face.memoryUsed() > 1024);
    try std.testing.expect(face.memoryUsed() < 65 * 1024 * 1024);
    const small = try face.rasterize('中', 16, &bitmap);
    const large = try face.rasterize('中', 32, &bitmap);
    try std.testing.expect(large.width > small.width);
}

test "font rejects missing files, invalid font, absent glyph, and bounded raster input" {
    try std.testing.expectError(error.InvalidFont, font.Font.initMemory("this is not an sfnt font"));
    try std.testing.expectError(error.InvalidFont, font.Font.initMemory(""));
    try std.testing.expectError(error.FontUnavailable, font.Font.initFile("third_party/noto_cjk/does-not-exist.otf"));
    var face = try font.Font.initFile(font.default_font_path);
    defer face.deinit();
    var bitmap: [font.max_raster_bytes]u8 = undefined;
    try std.testing.expectError(error.MissingGlyph, face.rasterize(0x10ffff, 24, &bitmap));
    try std.testing.expectError(error.MissingGlyph, face.rasterize(0xd800, 24, &bitmap));
    try std.testing.expectError(error.InvalidPixelSize, face.rasterize('A', 0, &bitmap));
    try std.testing.expectError(error.InvalidPixelSize, face.rasterize('A', font.max_pixel_size + 1, &bitmap));
    try std.testing.expectError(error.BufferTooSmall, face.rasterize('中', 24, bitmap[0..1]));
    face.deinit();
    try std.testing.expectError(error.InvalidFont, face.rasterize('A', 24, &bitmap));
}

test "bounded atlas caches actual coverage and fails without partial mutation" {
    var face = try font.Font.initFile(font.default_font_path);
    defer face.deinit();
    var storage: [128 * 128]u8 = undefined;
    var entries: [8]atlas_mod.Entry = undefined;
    var atlas = try atlas_mod.Atlas.init(&face, 128, 128, &storage, &entries);
    const glyph = try atlas.ensure('中', 24);
    try std.testing.expectEqual(@as(usize, 1), atlas.count);
    const generation = atlas.generation;
    const cached = try atlas.ensure('中', 24);
    try std.testing.expectEqual(glyph.x, cached.x);
    try std.testing.expectEqual(generation, atlas.generation);
    var sum: usize = 0;
    for (atlas.coverage) |value| sum += value;
    try std.testing.expect(sum > 0);
    var tiny: [4]u8 = undefined;
    var tiny_atlas = try atlas_mod.Atlas.init(&face, 2, 2, &tiny, &entries);
    try std.testing.expectError(error.AtlasFull, tiny_atlas.ensure('中', 24));
    try std.testing.expectEqual(@as(usize, 0), tiny_atlas.count);
    try std.testing.expectEqual(@as(u16, 0), tiny_atlas.cursor_x);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &tiny);
    var single: [1]atlas_mod.Entry = undefined;
    var capped = try atlas_mod.Atlas.init(&face, 128, 128, &storage, &single);
    _ = try capped.ensure('A', 20);
    try std.testing.expectError(error.AtlasFull, capped.ensure('B', 20));
    try std.testing.expectEqual(@as(usize, 1), capped.count);
    capped.clear();
    try std.testing.expectEqual(@as(usize, 0), capped.count);
    for (capped.coverage) |value| try std.testing.expectEqual(@as(u8, 0), value);
    try std.testing.expectError(error.InvalidAtlas, atlas_mod.Atlas.init(&face, 0, 1, &tiny, &single));
    try std.testing.expectError(error.InvalidAtlas, atlas_mod.Atlas.init(&face, 3, 3, &tiny, &single));
    var too_many: [atlas_mod.max_entries + 1]atlas_mod.Entry = undefined;
    try std.testing.expectError(error.InvalidAtlas, atlas_mod.Atlas.init(&face, 2, 2, &tiny, &too_many));
    try std.testing.expectError(error.InvalidAtlas, atlas_mod.Atlas.init(&face, atlas_mod.max_dimension + 1, 1, &storage, &single));
}

test "Latin Chinese UTF8 layout wraps and preserves byte offsets" {
    var face = try font.Font.initFile(font.default_font_path);
    defer face.deinit();
    var storage: [256 * 256]u8 = undefined;
    var entries: [32]atlas_mod.Entry = undefined;
    var atlas = try atlas_mod.Atlas.init(&face, 256, 256, &storage, &entries);
    var placements: [16]layout.Placement = undefined;
    const options: layout.Options = .{ .bounds = .{ .x = 8, .y = 10, .width = 60, .height = 240 }, .pixels = 24 };
    const result = try layout.text(&atlas, "A中文\nB", options, &placements);
    try std.testing.expectEqual(@as(usize, 4), result.glyphs.len);
    try std.testing.expect(result.lines >= 2 and result.width <= 60 and result.height <= 240);
    try std.testing.expectEqual(@as(usize, 1), result.glyphs[1].byte_start);
    try std.testing.expectEqual(@as(usize, 4), result.glyphs[1].byte_end);
    try std.testing.expectEqual(@as(usize, 4), result.glyphs[2].byte_start);
    try std.testing.expectEqual(@as(usize, 7), result.glyphs[2].byte_end);
    const crlf = try layout.text(&atlas, "A\r\nB", options, &placements);
    try std.testing.expectEqual(@as(usize, 2), crlf.lines);
    const empty = try layout.text(&atlas, "", options, &placements);
    try std.testing.expectEqual(@as(usize, 0), empty.glyphs.len);
}

test "layout rejects malformed UTF8, missing glyphs and bounded output and geometry" {
    var face = try font.Font.initFile(font.default_font_path);
    defer face.deinit();
    var storage: [256 * 256]u8 = undefined;
    var entries: [32]atlas_mod.Entry = undefined;
    var atlas = try atlas_mod.Atlas.init(&face, 256, 256, &storage, &entries);
    var placements: [8]layout.Placement = undefined;
    var options: layout.Options = .{ .bounds = .{ .x = 0, .y = 0, .width = 100, .height = 100 }, .pixels = 24 };
    try std.testing.expectError(error.InvalidUtf8, layout.text(&atlas, "\xff", options, &placements));
    try std.testing.expectError(error.MissingGlyph, layout.text(&atlas, "\u{10ffff}", options, &placements));
    try std.testing.expectError(error.LayoutFull, layout.text(&atlas, "AA", options, placements[0..1]));
    options.bounds.width = 1;
    try std.testing.expectError(error.LayoutBounds, layout.text(&atlas, "中", options, &placements));
    options.bounds.width = 100;
    options.bounds.height = 1;
    try std.testing.expectError(error.LayoutBounds, layout.text(&atlas, "A", options, &placements));
    options.bounds.height = 100;
    var excessive: [layout.max_text_bytes + 1]u8 = undefined;
    @memset(&excessive, ' ');
    try std.testing.expectError(error.LayoutFull, layout.text(&atlas, &excessive, options, &placements));
    options.bounds.x = std.math.nan(f32);
    try std.testing.expectError(error.InvalidLayout, layout.text(&atlas, "A", options, &placements));
}

// These validate CPU data supplied to the actual GPU path, not GPU execution.
test "GPU glyph payload has exact coverage packing and bounded shader inputs" {
    const render = @import("sme-ui-renderer");
    const defaults: render.Capacity = .{};
    try std.testing.expectEqual(@as(u32, ui.profile.draw_quads), defaults.quads);
    try std.testing.expectEqual(@as(u32, ui.profile.atlas_width * ui.profile.atlas_height), defaults.atlas_pixels);
    var words: [2]u32 = undefined;
    try render.packCoverage(&words, &.{ 1, 2, 3, 4, 255 });
    try std.testing.expectEqual(@as(u32, 0x04030201), words[0]);
    try std.testing.expectEqual(@as(u32, 255), words[1]);
    try std.testing.expectError(error.RenderCapacity, render.packCoverage(words[0..1], &.{ 1, 2, 3, 4, 5 }));
    const viewport: render.Viewport = .{ .width = 800, .height = 600 };
    const bounds: layout.Rect = .{ .x = 4, .y = 8, .width = 100, .height = 24 };
    var quad = render.solidQuad(bounds, viewport, .{ 0.2, 0.4, 0.7, 1 }, bounds);
    try render.validateQuad(quad, 128, 128, viewport);
    try std.testing.expectEqual(@as(f32, 104), quad.clip[2]);
    try std.testing.expectEqual(@as(f32, 32), quad.clip[3]);
    quad.foreground[3] = 0.5;
    try std.testing.expectError(error.InvalidRenderInput, render.validateQuad(quad, 128, 128, viewport));
    quad.foreground[3] = 1;
    quad.viewport = .{ 800, 600, 128, 0 };
    quad.atlas = .{ 120, 0, 12, 24 };
    try std.testing.expectError(error.InvalidRenderInput, render.validateQuad(quad, 128, 128, viewport));
    quad.atlas = .{ 0, 0, 12, 24 };
    try render.validateQuad(quad, 128, 128, viewport);
    inline for (.{ @as(usize, 0), 1, 2, 3 }) |field| {
        var fractional = quad;
        fractional.atlas[field] = 0.5;
        try std.testing.expectError(error.InvalidRenderInput, render.validateQuad(fractional, 128, 128, viewport));
    }
    var single_texel = quad;
    single_texel.atlas = .{ 127, 127, 1, 1 };
    try render.validateQuad(single_texel, 128, 128, viewport);
    quad.rect[0] = std.math.inf(f32);
    try std.testing.expectError(error.InvalidRenderInput, render.validateQuad(quad, 128, 128, viewport));
}

test "font row copies respect padded positive and negative pitch without overflow" {
    var output: [4]u8 = undefined;
    const source = [_]u8{ 1, 2, 99, 3, 4, 99 };
    try font.copyCoverage(&output, &source, 2, 2, 3);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, &output);
    try font.copyCoverage(&output, &source, 2, 2, -3);
    try std.testing.expectEqualSlices(u8, &.{ 3, 4, 1, 2 }, &output);
    try std.testing.expectError(error.InvalidFont, font.copyCoverage(&output, source[0..2], 2, 2, 3));
    try std.testing.expectError(error.InvalidFont, font.copyCoverage(&output, &source, 2, 2, 1));
    try std.testing.expectError(error.GlyphTooLarge, font.copyCoverage(&output, &source, 2, 2, std.math.minInt(i32)));
    try std.testing.expectError(error.BufferTooSmall, font.copyCoverage(output[0..1], &source, 2, 2, 3));
}

test "layout and renderer reject overflow from extreme finite geometry" {
    const render = @import("sme-ui-renderer");
    const extreme = std.math.floatMax(f32);
    const bounds: layout.Rect = .{ .x = extreme, .y = 0, .width = extreme, .height = 20 };
    try std.testing.expect(!bounds.valid());
    const viewport: render.Viewport = .{ .width = 800, .height = 600 };
    const clip: layout.Rect = .{ .x = 0, .y = 0, .width = 800, .height = 600 };
    const quad = render.solidQuad(bounds, viewport, .{ 1, 1, 1, 1 }, clip);
    try std.testing.expectError(error.InvalidRenderInput, render.validateQuad(quad, 128, 128, viewport));
    const oversized = try std.testing.allocator.alloc(u8, font.max_font_bytes + 1);
    defer std.testing.allocator.free(oversized);
    try std.testing.expectError(error.FontTooLarge, font.Font.initMemory(oversized));
}
