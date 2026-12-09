//! Bounded left-to-right Unicode scalar layout. No shaping or implicit fallback.
const std = @import("std");
const atlas_mod = @import("atlas.zig");
pub const max_text_bytes = @import("profile.zig").document_bytes;
pub const Error = atlas_mod.Error || error{ InvalidUtf8, InvalidLayout, LayoutFull, LayoutBounds };
pub const Rect = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    pub fn valid(self: Rect) bool {
        return std.math.isFinite(self.x) and std.math.isFinite(self.y) and
            std.math.isFinite(self.width) and std.math.isFinite(self.height) and self.width >= 0 and self.height >= 0 and
            std.math.isFinite(self.x + self.width) and std.math.isFinite(self.y + self.height);
    }
};
pub const Options = struct {
    bounds: Rect,
    pixels: u16 = 20,
    line_height: f32 = 0, // zero selects font metrics
    wrap: bool = true,
};
pub const Placement = struct {
    entry: atlas_mod.Entry,
    byte_start: usize,
    byte_end: usize,
    x: f32,
    y: f32,
};
pub const Result = struct { glyphs: []const Placement, width: f32, height: f32, lines: usize };

/// Outputs visible glyphs only. Whitespace advances the cursor; LF starts a line.
/// On failure output is partial and must not be submitted. Atlas caching may grow.
/// Bounds apply to advance/layout boxes; ink is clipped at rendering time.
pub fn text(atlas: *atlas_mod.Atlas, utf8: []const u8, options: Options, output: []Placement) Error!Result {
    if (utf8.len > max_text_bytes) return error.LayoutFull;
    if (!options.bounds.valid() or options.bounds.width <= 0 or options.bounds.height <= 0 or
        !std.math.isFinite(options.line_height) or options.line_height < 0) return error.InvalidLayout;
    const view = std.unicode.Utf8View.init(utf8) catch return error.InvalidUtf8;
    if (utf8.len == 0) return .{ .glyphs = output[0..0], .width = 0, .height = 0, .lines = 0 };
    const space = try atlas.ensure(' ', options.pixels);
    const line_height = if (options.line_height == 0) space.metrics.line_height else options.line_height;
    if (line_height <= 0) return error.InvalidLayout;
    if (line_height > options.bounds.height) return error.LayoutBounds;
    const ascender = space.metrics.ascender;
    var it = view.iterator();
    var x: f32 = 0;
    var y: f32 = 0;
    var max_x: f32 = 0;
    var count: usize = 0;
    var lines: usize = 1;
    while (it.nextCodepoint()) |codepoint| {
        const end = it.i;
        const start = end - (std.unicode.utf8CodepointSequenceLength(codepoint) catch unreachable);
        if (codepoint == '\r') {
            // Accept CRLF as a single line ending; bare CR is rejected.
            if (end >= utf8.len or utf8[end] != '\n') return error.InvalidLayout;
            continue;
        }
        if (codepoint == '\n') {
            max_x = @max(max_x, x);
            x = 0;
            y += line_height;
            lines += 1;
            if (y + line_height > options.bounds.height) return error.LayoutBounds;
            continue;
        }
        if (codepoint < 0x20 and codepoint != '\t') return error.InvalidLayout;
        const entry = if (codepoint == '\t') space else try atlas.ensure(codepoint, options.pixels);
        const advance = if (codepoint == '\t') space.metrics.advance * 4 else entry.metrics.advance;
        if (advance > options.bounds.width) return error.LayoutBounds;
        if (x + advance > options.bounds.width) {
            if (!options.wrap) return error.LayoutBounds;
            max_x = @max(max_x, x);
            x = 0;
            y += line_height;
            lines += 1;
            if (y + line_height > options.bounds.height) return error.LayoutBounds;
        }
        if (entry.metrics.width != 0 and entry.metrics.height != 0) {
            if (count == output.len) return error.LayoutFull;
            output[count] = .{
                .entry = entry,
                .byte_start = start,
                .byte_end = end,
                .x = options.bounds.x + x + @as(f32, @floatFromInt(entry.metrics.bearing_x)),
                .y = options.bounds.y + y + ascender - @as(f32, @floatFromInt(entry.metrics.bearing_y)),
            };
            count += 1;
        }
        x += advance;
    }
    return .{ .glyphs = output[0..count], .width = @max(max_x, x), .height = y + line_height, .lines = lines };
}
