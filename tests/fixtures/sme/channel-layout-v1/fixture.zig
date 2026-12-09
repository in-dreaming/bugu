//! Generated numeric fixture contract; schema tags and PCM routing share the
//! sme-channels source. Tests independently check the intended speaker oracle.
const std = @import("std");
const channels = @import("sme-channels");
pub const golden = @embedFile("routing.json");
pub const LayoutRecord = struct { tag: u8, count: u16, mask: u32, order: [8]u32 };
pub const Fixture = struct { version: u32, layouts: [4]LayoutRecord, matrix_ids: [4][4]u64, coefficient_bits: [4][4][8][8]u32 };
pub fn create() Fixture {
    var result: Fixture = undefined;
    result.version = channels.matrix_version;
    for (channels.canonical_layouts, 0..) |input, i| {
        result.layouts[i] = .{ .tag = @intFromEnum(input.kind), .count = input.count, .mask = input.mask, .order = @splat(0) };
        for (input.order[0..input.count], 0..) |speaker, c| result.layouts[i].order[c] = @intFromEnum(speaker);
        for (channels.canonical_layouts, 0..) |output, o| {
            const matrix = channels.Matrix.compile(input, output) catch unreachable;
            result.matrix_ids[i][o] = matrix.id;
            for (matrix.coefficients, 0..) |row, r| for (row, 0..) |coefficient, c| {
                result.coefficient_bits[i][o][r][c] = @bitCast(coefficient);
            };
        }
    }
    return result;
}
pub fn verify(allocator: std.mem.Allocator) !void {
    const parsed = try std.json.parseFromSlice(Fixture, allocator, golden, .{});
    defer parsed.deinit();
    if (!std.meta.eql(create(), parsed.value)) return error.NumericFixtureChanged;
}
