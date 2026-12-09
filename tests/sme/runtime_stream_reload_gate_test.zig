//! Lower-profile negative admission only. Real provider/PCM reload acceptance is
//! covered by the public streamed-reload suite, not these descriptor guards.
const std = @import("std");
const rt = @import("bugu_audio").runtime;
const transaction = rt.resident_transaction;

test "stream reload is restore only and never a same-generation snapshot permission" {
    const control = try rt.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    try std.testing.expectError(error.UnsupportedOperation, control.prepareResidentCapture(.{
        .profile = .stream_reload_v1,
        .bank_generation = 7,
        .transport_epoch = 3,
    }));
    const outgoing: rt.GroupHandle = .{ .index = 0, .generation = 1 };
    var groups: transaction.GroupSet = .{};
    groups.items[0] = outgoing;
    groups.count = 1;
    var desc: transaction.RestoreDesc = .{
        .profile = .stream_reload_v1,
        .bank_generation = 7,
        .expected_bank_generation = 7,
        .expected_transport_epoch = 3,
        .new_transport_epoch = 4,
        .install_frame = 128,
        .old_groups = groups,
        .replacement = .{ .index = 1, .generation = 1 },
        .expected_outgoing_segment = 11,
        .expected_outgoing_cursor = 0,
        .expected_outgoing_loop_epoch = 1,
    };
    try std.testing.expectError(error.UnsupportedOperation, control.prepareResidentRestore(desc));
    desc.bank_generation = 8;
    for ([_]transaction.Profile{ .stream_direct_v1, .stream_fill_v1 }) |profile| {
        desc.profile = profile;
        try std.testing.expectError(error.UnsupportedOperation, control.prepareResidentRestore(desc));
    }
    desc.profile = .stream_reload_v1;
    desc.paused = true;
    try std.testing.expectError(error.UnsupportedOperation, control.prepareResidentRestore(desc));
    desc.paused = false;
    desc.expected_outgoing_loop_epoch = null;
    try std.testing.expectError(error.UnsupportedOperation, control.prepareResidentRestore(desc));
    desc.expected_outgoing_loop_epoch = 1;
    desc.old_plan = .{ .index = 0, .generation = 1 };
    try std.testing.expectError(error.UnsupportedOperation, control.prepareResidentRestore(desc));
    desc.old_plan = null;
    desc.old_groups.count = 0;
    try std.testing.expectError(error.UnsupportedOperation, control.prepareResidentRestore(desc));
    desc.old_groups.count = 2;
    try std.testing.expectError(error.UnsupportedOperation, control.prepareResidentRestore(desc));
    desc.old_groups.count = 1;
    desc.replacement = null;
    try std.testing.expectError(error.UnsupportedOperation, control.prepareResidentRestore(desc));
    try std.testing.expectEqual(transaction.State.free, control.resident_transaction_slot.state.load(.acquire));
    try control.destroy();
}

test "stream reload promises preserve historical descriptor hashes" {
    try rt.stream_reload_testing.expectHistoricalHashesUnchanged();
}

test "stream reload rejects coordinate drift and stale candidates without fabricated readiness" {
    try rt.stream_reload_testing.expectCoordinateAndFreshnessGuards();
}
