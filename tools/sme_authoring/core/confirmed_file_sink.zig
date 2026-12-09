//! Confirmed positional write primitive shared by bounded host exporters.
//! One call performs at most one syscall. Errors never certify partial or full
//! writes, and file length is never used to reconstruct an acknowledgement.
const std = @import("std");
pub const WriteResult = @import("sme-trace").chunk_recording.WriteResult;
pub const WriteAction = union(enum) { normal, zero, short: usize, fail, write_then_fail, write_prefix_then_fail: usize };

pub fn write(io: std.Io, file: std.Io.File, offset: u64, confirmed_offset: u64, bytes: []const u8, action: WriteAction, write_error: *?anyerror) WriteResult {
    if (offset != confirmed_offset) return .failed;
    _ = std.math.add(u64, offset, @intCast(bytes.len)) catch return .failed;
    const count = switch (action) {
        .normal, .write_then_fail => bytes.len,
        .zero => return .would_block,
        .short, .write_prefix_then_fail => |n| @min(n, bytes.len),
        .fail => {
            write_error.* = error.InjectedWriteFailure;
            return .failed;
        },
    };
    const n = file.writePositional(io, &.{bytes[0..count]}, offset) catch |err| {
        write_error.* = err;
        return .uncertain;
    };
    if (n > count) return .uncertain;
    switch (action) {
        .write_then_fail, .write_prefix_then_fail => {
            write_error.* = error.InjectedUncertainWrite;
            return .uncertain;
        },
        else => {},
    }
    return .{ .written = n };
}
