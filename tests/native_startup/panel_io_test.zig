//! Dependency-free qualification of the panel's static runner-I/O binding.
//! Run with --dep app -Mroot=this-file -Mapp=tools/sme_authoring/app/root.zig.
const std = @import("std");
const compat = @import("app").threaded_io_compat;
const builtin = @import("builtin");
const adapter = compat.Adapter.init(&std.testing.io_instance);
const io = adapter.io();

test "static panel adapter retains runner identity through repeated no-follow reads" {
    const t = std.testing;
    try t.expectEqual(t.io.userdata, io.userdata);
    try t.expectEqual(@as(*const std.Io.VTable, &adapter.vtable), io.vtable);
    inline for (@typeInfo(std.Io.VTable).@"struct".fields) |field| {
        if (builtin.os.tag != .windows or !std.mem.eql(u8, field.name, "dirOpenFile"))
            try t.expect(@field(t.io.vtable.*, field.name) == @field(io.vtable.*, field.name));
    }
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup(); // runner I/O remains alive; this test never deinitializes it.
    try tmp.dir.writeFile(io, .{ .sub_path = "project.toml", .data = "project payload\n" });
    for (0..64) |_| {
        const file = try tmp.dir.openFile(io, "project.toml", .{ .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false });
        defer file.close(io);
        try t.expectEqual(builtin.os.tag == .windows, file.flags.nonblocking);
        var buf: [16]u8 = undefined;
        try t.expectEqual(@as(usize, 16), try file.readPositionalAll(io, &buf, 0));
        try t.expectEqualStrings("project payload\n", &buf);
    }
    try t.expectError(error.FileNotFound, tmp.dir.openFile(io, "absent", .{ .follow_symlinks = false }));
    // This catches accidental ownership transfer/early deinit of runner I/O.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "after", .data = "still alive" });
    try std.Io.sleep(io, .fromMilliseconds(1), .awake);
}
