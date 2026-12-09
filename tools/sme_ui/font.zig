//! Bounded tool-thread-only font ownership. FreeType's C ABI stays in this file;
//! allocation policy, file loading, validation and coverage copies are Zig.
const std = @import("std");
const c = @cImport({
    @cInclude("freetype/freetype.h");
    @cInclude("freetype/ftmodapi.h");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
});
pub const max_font_bytes = 32 * 1024 * 1024;
pub const max_freetype_bytes = 32 * 1024 * 1024;
pub const max_pixel_size = 128;
pub const max_raster_bytes = max_pixel_size * max_pixel_size;
pub const default_font_path: [:0]const u8 = "third_party/noto_cjk/Sans/OTF/SimplifiedChinese/NotoSansCJKsc-Regular.otf";
pub const Error = error{ InvalidFont, FontUnavailable, FontTooLarge, OutOfMemory, MissingGlyph, InvalidPixelSize, GlyphTooLarge, BufferTooSmall };
pub const Metrics = struct {
    width: u16,
    height: u16,
    bearing_x: i32,
    bearing_y: i32,
    advance: f32,
    ascender: f32,
    line_height: f32,
    glyph_index: u32,
};
const Allocation = extern struct { size: usize, alignment: c.max_align_t };
const State = struct {
    memory: c.struct_FT_MemoryRec_ = undefined,
    library: c.FT_Library = null,
    face: c.FT_Face = null,
    bytes: []u8,
    allocated: usize = 0,
};
pub const Font = struct {
    // Opaque to consumers. Ownership is unique; do not copy live Font values.
    handle: ?*anyopaque = null,
    /// Copies input bytes so their caller-owned source may be released.
    pub fn initMemory(bytes: []const u8) Error!Font {
        if (bytes.len == 0) return error.InvalidFont;
        if (bytes.len > max_font_bytes) return error.FontTooLarge;
        const copy = try std.heap.c_allocator.dupe(u8, bytes);
        return initOwned(copy);
    }
    /// Checks the file's length before allocating. No environment paths exported.
    pub fn initFile(path: [:0]const u8) Error!Font {
        const file = c.fopen(path.ptr, "rb") orelse return error.FontUnavailable;
        defer _ = c.fclose(file);
        if (c.fseek(file, 0, c.SEEK_END) != 0) return error.InvalidFont;
        const size = c.ftell(file);
        if (size <= 0) return error.InvalidFont;
        if (size > max_font_bytes) return error.FontTooLarge;
        if (c.fseek(file, 0, c.SEEK_SET) != 0) return error.InvalidFont;
        const bytes = try std.heap.c_allocator.alloc(u8, @intCast(size));
        if (c.fread(bytes.ptr, 1, bytes.len, file) != bytes.len) {
            std.heap.c_allocator.free(bytes);
            return error.InvalidFont;
        }
        return initOwned(bytes);
    }
    fn initOwned(bytes: []u8) Error!Font {
        const state = std.heap.c_allocator.create(State) catch {
            std.heap.c_allocator.free(bytes);
            return error.OutOfMemory;
        };
        state.* = .{ .bytes = bytes };
        var self: Font = .{ .handle = state };
        errdefer self.deinit();
        state.memory = .{ .user = state, .alloc = ftAlloc, .free = ftFree, .realloc = ftRealloc };
        try check(c.FT_New_Library(&state.memory, &state.library));
        c.FT_Add_Default_Modules(state.library);
        try check(c.FT_New_Memory_Face(state.library, bytes.ptr, @intCast(bytes.len), 0, &state.face));
        try check(c.FT_Select_Charmap(state.face, c.FT_ENCODING_UNICODE));
        return self;
    }
    pub fn deinit(self: *Font) void {
        const state: *State = @ptrCast(@alignCast(self.handle orelse return));
        if (state.face != null) _ = c.FT_Done_Face(state.face);
        if (state.library != null) _ = c.FT_Done_Library(state.library);
        std.debug.assert(state.allocated == 0);
        std.heap.c_allocator.free(state.bytes);
        std.heap.c_allocator.destroy(state);
        self.handle = null;
    }
    pub fn rasterize(self: *Font, codepoint: u21, pixels: u16, coverage: []u8) Error!Metrics {
        const state: *State = @ptrCast(@alignCast(self.handle orelse return error.InvalidFont));
        if (pixels == 0 or pixels > max_pixel_size) return error.InvalidPixelSize;
        if (codepoint > 0x10ffff or (codepoint >= 0xd800 and codepoint <= 0xdfff)) return error.MissingGlyph;
        const index = c.FT_Get_Char_Index(state.face, codepoint);
        if (index == 0) return error.MissingGlyph;
        try check(c.FT_Set_Pixel_Sizes(state.face, 0, pixels));
        try check(c.FT_Load_Glyph(state.face, index, c.FT_LOAD_RENDER | c.FT_LOAD_TARGET_NORMAL | c.FT_LOAD_NO_BITMAP));
        const glyph = state.face.*.glyph;
        const bitmap = glyph.*.bitmap;
        if (bitmap.width > max_pixel_size or bitmap.rows > max_pixel_size) return error.GlyphTooLarge;
        const required = @as(usize, bitmap.width) * bitmap.rows;
        if (required > coverage.len) return error.BufferTooSmall;
        if (required != 0 and (bitmap.pixel_mode != c.FT_PIXEL_MODE_GRAY or bitmap.num_grays != 256)) return error.InvalidFont;
        if (required != 0) {
            const pitch: usize = @intCast(@abs(bitmap.pitch));
            if (pitch < bitmap.width or bitmap.buffer == null) return error.InvalidFont;
            if (pitch > max_raster_bytes or pitch * bitmap.rows > max_raster_bytes) return error.GlyphTooLarge;
            try copyCoverage(coverage, bitmap.buffer[0 .. pitch * bitmap.rows], @intCast(bitmap.width), @intCast(bitmap.rows), bitmap.pitch);
        }
        return .{
            .width = @intCast(bitmap.width),
            .height = @intCast(bitmap.rows),
            .bearing_x = glyph.*.bitmap_left,
            .bearing_y = glyph.*.bitmap_top,
            .advance = @as(f32, @floatFromInt(glyph.*.advance.x)) / 64,
            .ascender = @as(f32, @floatFromInt(state.face.*.size.*.metrics.ascender)) / 64,
            .line_height = @as(f32, @floatFromInt(state.face.*.size.*.metrics.height)) / 64,
            .glyph_index = index,
        };
    }
    pub fn memoryUsed(self: *const Font) usize {
        const state: *State = @ptrCast(@alignCast(self.handle orelse return 0));
        return @sizeOf(State) + state.bytes.len + state.allocated;
    }
};
fn check(status: c.FT_Error) Error!void {
    if (status == 0) return;
    if (status == c.FT_Err_Out_Of_Memory) return error.OutOfMemory;
    return error.InvalidFont;
}
fn getState(memory: c.FT_Memory) *State {
    return @ptrCast(@alignCast(memory.*.user.?));
}
fn ftAlloc(memory: c.FT_Memory, count: c_long) callconv(.c) ?*anyopaque {
    const state = getState(memory);
    if (count <= 0) return null;
    const size: usize = @intCast(count);
    const total = @sizeOf(Allocation) + size;
    if (total > max_freetype_bytes - state.allocated) return null;
    const raw = c.malloc(total) orelse return null;
    const header: *Allocation = @ptrCast(@alignCast(raw));
    header.size = total;
    state.allocated += total;
    return @ptrFromInt(@intFromPtr(raw) + @sizeOf(Allocation));
}
fn ftFree(memory: c.FT_Memory, block: ?*anyopaque) callconv(.c) void {
    const ptr = block orelse return;
    const header: *Allocation = @ptrFromInt(@intFromPtr(ptr) - @sizeOf(Allocation));
    getState(memory).allocated -= header.size;
    c.free(header);
}
fn ftRealloc(memory: c.FT_Memory, old_size: c_long, count: c_long, block: ?*anyopaque) callconv(.c) ?*anyopaque {
    _ = old_size;
    const ptr = block orelse return ftAlloc(memory, count);
    if (count <= 0) {
        ftFree(memory, ptr);
        return null;
    }
    const state = getState(memory);
    const old: *Allocation = @ptrFromInt(@intFromPtr(ptr) - @sizeOf(Allocation));
    const prior = old.size;
    const size: usize = @intCast(count);
    const total = @sizeOf(Allocation) + size;
    if (total > max_freetype_bytes - (state.allocated - prior)) return null;
    const raw = c.realloc(old, total) orelse return null;
    const header: *Allocation = @ptrCast(@alignCast(raw));
    header.size = total;
    state.allocated = state.allocated - prior + total;
    return @ptrFromInt(@intFromPtr(raw) + @sizeOf(Allocation));
}

/// Copies a FreeType bitmap's allocation-base storage into top-down tight rows.
/// Negative pitch means the first display row is the last stored row; this
/// matches FreeType's own FT_Bitmap_Convert flow adjustment.
pub fn copyCoverage(output: []u8, source: []const u8, width: u16, height: u16, signed_pitch: i32) Error!void {
    if (width > max_pixel_size or height > max_pixel_size) return error.GlyphTooLarge;
    const required = @as(usize, width) * height;
    if (required > output.len) return error.BufferTooSmall;
    if (required == 0) return;
    const pitch: usize = @intCast(@abs(signed_pitch));
    if (pitch < width) return error.InvalidFont;
    if (pitch > max_raster_bytes or pitch * height > max_raster_bytes) return error.GlyphTooLarge;
    if (source.len < pitch * height) return error.InvalidFont;
    for (0..height) |y| {
        const row = if (signed_pitch >= 0) y else height - 1 - y;
        @memcpy(output[y * width ..][0..width], source[row * pitch ..][0..width]);
    }
}
