const std = @import("std");
const channels = @import("sme-channels");
const schema = @import("sme-bank").schema;
const importer = @import("sme-import");
const opus = @import("sme-opus");
const quality = @import("sme-audio-quality");
test "media schema importer codec scanner share the independent channel identity" {
    comptime {
        if (schema.Layout != channels.Layout or importer.Layout != channels.Layout or
            opus.Layout != channels.Layout or quality.Layout != channels.Layout)
            @compileError("media channel layout type identity diverged");
    }
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(schema.Layout));
    try std.testing.expectEqual(@as(u8, 4), @intFromEnum(schema.Layout.explicit_mask));
    const explicit = try channels.ChannelLayout.init(.explicit_mask, 3, 0x7);
    try std.testing.expectEqual(@as(u16, 3), explicit.count);
    try std.testing.expectEqual(channels.Speaker.fc, explicit.order[2]);
}
