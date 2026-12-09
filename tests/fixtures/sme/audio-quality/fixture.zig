// Original analytic fixtures. See LICENSES.toml and generate_oracle.py.
pub const oracle = @embedFile("oracle.json");
pub const policy = @embedFile("quality-policy.toml");
pub const Case = struct { name: []const u8, pcm: []const u8 };
pub const cases = [_]Case{
    .{ .name = "silence", .pcm = @embedFile("silence.f32le") },
    .{ .name = "sine997", .pcm = @embedFile("sine997.f32le") },
    .{ .name = "stereo997", .pcm = @embedFile("stereo997.f32le") },
    .{ .name = "dc", .pcm = @embedFile("dc.f32le") },
    .{ .name = "intersample", .pcm = @embedFile("intersample.f32le") },
    .{ .name = "impulse", .pcm = @embedFile("impulse.f32le") },
    .{ .name = "high_periodic", .pcm = @embedFile("high_periodic.f32le") },
    .{ .name = "gated", .pcm = @embedFile("gated.f32le") },
    .{ .name = "surround_5_1_ch0", .pcm = @embedFile("surround_5_1_ch0.f32le") },
    .{ .name = "surround_5_1_ch1", .pcm = @embedFile("surround_5_1_ch1.f32le") },
    .{ .name = "surround_5_1_ch2", .pcm = @embedFile("surround_5_1_ch2.f32le") },
    .{ .name = "surround_5_1_ch3", .pcm = @embedFile("surround_5_1_ch3.f32le") },
    .{ .name = "surround_5_1_ch4", .pcm = @embedFile("surround_5_1_ch4.f32le") },
    .{ .name = "surround_5_1_ch5", .pcm = @embedFile("surround_5_1_ch5.f32le") },
    .{ .name = "surround_7_1_ch0", .pcm = @embedFile("surround_7_1_ch0.f32le") },
    .{ .name = "surround_7_1_ch1", .pcm = @embedFile("surround_7_1_ch1.f32le") },
    .{ .name = "surround_7_1_ch2", .pcm = @embedFile("surround_7_1_ch2.f32le") },
    .{ .name = "surround_7_1_ch3", .pcm = @embedFile("surround_7_1_ch3.f32le") },
    .{ .name = "surround_7_1_ch4", .pcm = @embedFile("surround_7_1_ch4.f32le") },
    .{ .name = "surround_7_1_ch5", .pcm = @embedFile("surround_7_1_ch5.f32le") },
    .{ .name = "surround_7_1_ch6", .pcm = @embedFile("surround_7_1_ch6.f32le") },
    .{ .name = "surround_7_1_ch7", .pcm = @embedFile("surround_7_1_ch7.f32le") },
};
