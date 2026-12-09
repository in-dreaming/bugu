//! Independent numerical fixtures. Values calculated from the published laws,
//! not captured from the implementation under test.
pub const knee = [_]struct { dbfs: f32, reduction_db: f32 }{
    .{ .dbfs = -24, .reduction_db = 0 },
    .{ .dbfs = -21, .reduction_db = 0 },
    .{ .dbfs = -20, .reduction_db = 0.0625 },
    .{ .dbfs = -19, .reduction_db = 0.25 },
    .{ .dbfs = -18, .reduction_db = 0.5625 },
    .{ .dbfs = -17, .reduction_db = 1 },
    .{ .dbfs = -16, .reduction_db = 1.5625 },
    .{ .dbfs = -15, .reduction_db = 2.25 },
    .{ .dbfs = -12, .reduction_db = 4.5 },
    .{ .dbfs = -6, .reduction_db = 9 },
    .{ .dbfs = 0, .reduction_db = 13.5 },
};
pub const mono_gain = [_]struct { db: f32, linear: f32 }{
    .{ .db = -24, .linear = 0.06309573444801933 },
    .{ .db = -18, .linear = 0.12589254117941673 },
    .{ .db = -12, .linear = 0.251188643150958 },
    .{ .db = -6, .linear = 0.5011872336272722 },
    .{ .db = 0, .linear = 1 },
    .{ .db = 6, .linear = 1.9952623149688795 },
};
pub const attack_2_hold_3_release_2 = [_]f32{
    5.311836093879449, 5.311836093879449,  5.311836093879449,
    5.311836093879449, 3.2217914503059255, 1.9541152938106687,
};
pub const duck_2_2_2 = [_]f32{ 4, 8, 8, 8, 4, 0, 0 };
pub const impulse_delay_5 = [_]f32{ 0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0 };
