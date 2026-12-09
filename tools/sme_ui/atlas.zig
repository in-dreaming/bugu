//! Fixed-capacity, single-font shelf atlas. Coverage is 8-bit linear alpha.
const std = @import("std");
const font_mod = @import("font.zig");
pub const max_dimension: u16 = 4096;
pub const max_entries: usize = 4096;
pub const Error = font_mod.Error || error{ InvalidAtlas, AtlasFull };
pub const Entry = struct {
    codepoint: u21,
    pixels: u16,
    x: u16,
    y: u16,
    metrics: font_mod.Metrics,
};
pub const Atlas = struct {
    font: *font_mod.Font,
    width: u16,
    height: u16,
    coverage: []u8,
    entries: []Entry,
    count: usize = 0,
    cursor_x: u16 = 0,
    cursor_y: u16 = 0,
    row_height: u16 = 0,
    generation: u64 = 1,

    /// The caller owns storage, entries, and the live font for this atlas's lifetime.
    pub fn init(font: *font_mod.Font, width: u16, height: u16, storage: []u8, entries: []Entry) Error!Atlas {
        if (font.handle == null) return error.InvalidFont;
        if (width == 0 or height == 0 or width > max_dimension or height > max_dimension or
            storage.len < @as(usize, width) * height or entries.len == 0 or entries.len > max_entries) return error.InvalidAtlas;
        const coverage = storage[0 .. @as(usize, width) * height];
        @memset(coverage, 0);
        return .{ .font = font, .width = width, .height = height, .coverage = coverage, .entries = entries };
    }
    pub fn clear(self: *Atlas) void {
        @memset(self.coverage, 0);
        self.count = 0;
        self.cursor_x = 0;
        self.cursor_y = 0;
        self.row_height = 0;
        self.generation +%= 1;
    }
    pub fn find(self: *const Atlas, codepoint: u21, pixels: u16) ?Entry {
        for (self.entries[0..self.count]) |entry| {
            if (entry.codepoint == codepoint and entry.pixels == pixels) return entry;
        }
        return null;
    }
    /// A failed insertion leaves cursor, entries, and coverage unchanged.
    pub fn ensure(self: *Atlas, codepoint: u21, pixels: u16) Error!Entry {
        if (self.find(codepoint, pixels)) |entry| return entry;
        if (self.count == self.entries.len) return error.AtlasFull;
        var scratch: [font_mod.max_raster_bytes]u8 = undefined;
        const metrics = try self.font.rasterize(codepoint, pixels, &scratch);
        var x = self.cursor_x;
        var y = self.cursor_y;
        var row_height = self.row_height;
        // Empty glyphs such as spaces consume one entry, but no texels.
        if (metrics.width != 0 and metrics.height != 0) {
            const w = metrics.width + 2;
            const h = metrics.height + 2;
            if (w > self.width or h > self.height) return error.AtlasFull;
            if (@as(u32, x) + w > self.width) {
                x = 0;
                y += row_height;
                row_height = 0;
            }
            if (@as(u32, y) + h > self.height) return error.AtlasFull;
            for (0..metrics.height) |row| {
                const start = (y + 1 + row) * self.width + x + 1;
                @memcpy(self.coverage[start .. start + metrics.width], scratch[row * metrics.width ..][0..metrics.width]);
            }
            self.cursor_x = x + w;
            self.cursor_y = y;
            self.row_height = @max(row_height, h);
            x += 1;
            y += 1;
        } else {
            x = 0;
            y = 0;
        }
        const entry: Entry = .{ .codepoint = codepoint, .pixels = pixels, .x = x, .y = y, .metrics = metrics };
        self.entries[self.count] = entry;
        self.count += 1;
        self.generation +%= 1;
        return entry;
    }
};
