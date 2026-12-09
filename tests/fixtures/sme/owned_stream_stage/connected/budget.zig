//! Requested-byte ceiling, not RSS, native codec malloc or thread-stack accounting.
const std = @import("std");
pub const Budget = struct {
    backing: std.mem.Allocator,
    used: std.atomic.Value(usize),
    peak: std.atomic.Value(usize),
    pub const limit: usize = 512 * 1024 * 1024;
    pub fn init(backing: std.mem.Allocator, external_bytes: usize) Budget {
        return .{ .backing = backing, .used = .init(external_bytes), .peak = .init(external_bytes) };
    }
    pub fn allocator(self: *Budget) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn reserve(self: *Budget, bytes: usize) bool {
        var old = self.used.load(.acquire);
        while (true) {
            if (bytes > limit or old > limit - bytes) return false;
            if (self.used.cmpxchgWeak(old, old + bytes, .acq_rel, .acquire)) |actual| old = actual else {
                _ = self.peak.fetchMax(old + bytes, .monotonic);
                return true;
            }
        }
    }
    fn release(self: *Budget, bytes: usize) void {
        const old = self.used.fetchSub(bytes, .acq_rel);
        if (old < bytes) @panic("test requested-byte budget underflow");
    }
    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(raw));
        if (!self.reserve(len)) return null;
        return self.backing.rawAlloc(len, alignment, ra) orelse blk: { self.release(len); break :blk null; };
    }
    fn resize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(raw));
        const growth = len -| memory.len;
        if (!self.reserve(growth)) return false;
        if (!self.backing.rawResize(memory, alignment, len, ra)) { self.release(growth); return false; }
        self.release(memory.len -| len);
        return true;
    }
    fn remap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(raw));
        const growth = len -| memory.len;
        if (!self.reserve(growth)) return null;
        const result = self.backing.rawRemap(memory, alignment, len, ra) orelse { self.release(growth); return null; };
        self.release(memory.len -| len);
        return result;
    }
    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Budget = @ptrCast(@alignCast(raw));
        self.backing.rawFree(memory, alignment, ra);
        self.release(memory.len);
    }
};
