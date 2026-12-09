const std = @import("std");
const platform = @import("sme-ui-platform");
test "platform v2 capability is explicit on current GPU pin" {
    if (!platform.native_v2_available) {
        try std.testing.expectError(error.PlatformV2Unavailable, platform.requireV2());
        try std.testing.expectError(error.PlatformV2Unavailable, platform.Adapter.init(null));
        try std.testing.expectError(error.PlatformV2Unavailable, platform.clipboardWrite("text"));
        var buf: [8]u8 = undefined;
        try std.testing.expectError(error.PlatformV2Unavailable, platform.clipboardRead(&buf));
    } else {
        try platform.requireV2();
    }
}
test "v2 event translation ownership fractional pointer flags and versions" {
    try translationChecks();
}
pub fn translationChecks() !void {
    if (comptime !platform.native_v2_available) return error.SkipZigTest;
    var adapter = platform.Adapter{ .window = null, .window_id = 1 };
    var native = std.mem.zeroes(platform.NativeEvent);
    native.structSize = @sizeOf(platform.NativeEvent);
    native.version = 2;
    native.windowId = 1;
    native.timestampNs = 123;
    native.type = 8;
    native.unnamed_0.text.byteLength = 3;
    native.unnamed_0.text.originalByteLength = 3;
    native.unnamed_0.text.startCodepoint = -1;
    native.unnamed_0.text.lengthCodepoints = -1;
    const utf8 = "中";
    for (utf8, 0..) |b, i| native.unnamed_0.text.utf8[i] = @bitCast(b);
    const translated = (try adapter.translate(&native, 9)).?;
    native.unnamed_0.text.utf8[0] = 0;
    try std.testing.expectEqualStrings("中", translated.payload.commit.slice());
    try std.testing.expectEqual(@as(u64, 9), translated.session_epoch);
    native.windowId = 0;
    try std.testing.expectError(error.InvalidNativeEvent, adapter.translate(&native, 9));
    native.type = 10;
    try std.testing.expectError(error.InvalidNativeEvent, adapter.translate(&native, 9));
    native.type = 0;
    const global_quit = (try adapter.translate(&native, 9)).?;
    try std.testing.expectEqual(@as(u32, 1), global_quit.window_id);
    native.windowId = 1;
    native.type = 8;
    native.flags = 1;
    try std.testing.expectError(error.RejectedNativeText, adapter.translate(&native, 9));
    native.flags = 0;
    native.version = 1;
    try std.testing.expectError(error.InvalidNativeEvent, adapter.translate(&native, 9));
    native.version = 2;
    native.type = 4;
    native.unnamed_0.mouse = .{ .x = 1.25, .y = 2.5, .dx = 0.25, .dy = -0.5, .button = 0, .buttons = 3, .clicks = 0 };
    const moved = (try adapter.translate(&native, 9)).?;
    try std.testing.expectEqual(@as(f32, 1.25), moved.payload.pointer_move.point.x);
}
