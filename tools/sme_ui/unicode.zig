//! Unicode 17 extended grapheme clusters, UAX29 GB3–GB999.
const std = @import("std");
const data = @import("unicode_data.zig");
pub const version = "17.0.0";
pub const Error = error{ InvalidUtf8, InvalidBoundary, BufferFull };
pub fn validate(bytes: []const u8) Error!void {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
}
pub fn nextCodepoint(bytes: []const u8, offset: usize) usize {
    return offset + (std.unicode.utf8ByteSequenceLength(bytes[offset]) catch unreachable);
}
pub fn decode(bytes: []const u8, offset: usize) u21 {
    return std.unicode.utf8Decode(bytes[offset..nextCodepoint(bytes, offset)]) catch unreachable;
}
fn lookup(comptime ranges: anytype, cp: u21, default: @TypeOf(ranges[0].value)) @TypeOf(default) {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = ranges[mid];
        if (cp < r.lo) hi = mid else if (cp > r.hi) lo = mid + 1 else return r.value;
    }
    return default;
}
fn pictographic(cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = data.pictographic.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = data.pictographic[mid];
        if (cp < r.lo) hi = mid else if (cp > r.hi) lo = mid + 1 else return true;
    }
    return false;
}
fn control(p: data.Property) bool {
    return p == .Control or p == .CR or p == .LF;
}
pub const Iterator = struct {
    bytes: []const u8,
    offset: usize = 0,
    previous: data.Property = .Other,
    ri_count: usize = 0,
    ep_extend: bool = false,
    ep_zwj: bool = false,
    indic_consonant: bool = false,
    indic_linker: bool = false,
    ended: bool = false,
    pub fn init(bytes: []const u8) Error!Iterator {
        try validate(bytes);
        return .{ .bytes = bytes };
    }
    /// Returns every boundary, including 0 and byte length. Input immutable for iterator lifetime.
    pub fn next(self: *Iterator) ?usize {
        if (self.ended) return null;
        while (self.offset < self.bytes.len) {
            const pos = self.offset;
            const cp = decode(self.bytes, pos);
            self.offset = nextCodepoint(self.bytes, pos);
            const p = lookup(data.grapheme, cp, .Other);
            const ind = lookup(data.indic, cp, .None);
            const ep = pictographic(cp);
            const prev = self.previous;
            const br = if (pos == 0) true else if (prev == .CR and p == .LF) false else if (control(prev) or control(p)) true else if (prev == .L and (p == .L or p == .V or p == .LV or p == .LVT)) false else if ((prev == .LV or prev == .V) and (p == .V or p == .T)) false else if ((prev == .LVT or prev == .T) and p == .T) false else if (p == .Extend or p == .ZWJ or p == .SpacingMark) false else if (prev == .Prepend) false else if (ind == .Consonant and self.indic_consonant and self.indic_linker) false else if (ep and self.ep_zwj) false else if (prev == .Regional_Indicator and p == .Regional_Indicator and self.ri_count % 2 == 1) false else true;
            self.ri_count = if (p == .Regional_Indicator) self.ri_count + 1 else 0;
            self.ep_zwj = p == .ZWJ and self.ep_extend;
            self.ep_extend = ep or (p == .Extend and self.ep_extend);
            switch (ind) {
                .Consonant => {
                    self.indic_consonant = true;
                    self.indic_linker = false;
                },
                .Linker => {
                    if (self.indic_consonant) self.indic_linker = true;
                },
                .Extend => {},
                .None => {
                    self.indic_consonant = false;
                    self.indic_linker = false;
                },
            }
            self.previous = p;
            if (br) return pos;
        }
        self.ended = true;
        return self.bytes.len;
    }
};
pub fn isBoundary(bytes: []const u8, offset: usize) bool {
    if (offset > bytes.len) return false;
    var it = Iterator.init(bytes) catch return false;
    while (it.next()) |b| {
        if (b == offset) return true;
        if (b > offset) return false;
    }
    return false;
}
pub fn previousBoundary(bytes: []const u8, offset: usize) usize {
    var it = Iterator.init(bytes) catch return 0;
    var prev: usize = 0;
    while (it.next()) |b| {
        if (b >= offset) return prev;
        prev = b;
    }
    return prev;
}
pub fn nextBoundary(bytes: []const u8, offset: usize) usize {
    var it = Iterator.init(bytes) catch return bytes.len;
    while (it.next()) |b| {
        if (b > offset) return b;
    }
    return bytes.len;
}
pub fn codepointToByte(bytes: []const u8, index: usize) Error!usize {
    try validate(bytes);
    var pos: usize = 0;
    var count: usize = 0;
    while (pos < bytes.len and count < index) : (count += 1) pos = nextCodepoint(bytes, pos);
    if (count != index) return error.InvalidBoundary;
    return pos;
}
pub const conformance = @import("unicode_cases.zig");
