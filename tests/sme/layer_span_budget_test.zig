const std = @import("std");
const compiler = @import("sme-layer-span-compile");
const spans = @import("sme-layer-spans");
const a = std.testing.allocator;
const anchor: spans.Anchor = .{ .context = 1, .group = .{ .index = 0, .generation = 1 }, .bank_generation = 1, .mutation_epoch = 1, .transport_epoch = 1, .install_frame = 128, .cursor = 0, .loop_epoch = 0, .source_frames = 8192, .sample_rate = 48000, .channels = 1 };
const requests = [_]compiler.TrackRequest{
    .{ .ordinal = 0, .stable_layer_id = 10, .from = 1, .to = 0, .duration = .{ .frames = 1000 } },
    .{ .ordinal = 1, .stable_layer_id = 11, .from = 0, .to = 4, .duration = .{ .frames = 0 } },
};
const needed = 2 * @sizeOf(spans.TrackDesc) + @sizeOf(spans.Span);

test "TASK012 compile heap cap rejects before either allocation and accepts exact boundary" {
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.LayerProgramBudgetExceeded, compiler.compileWithHeapBudget(failing.allocator(), anchor, &requests, null, .{}, needed - 1));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try std.testing.expect(!failing.has_induced_failure);
    var exact = try compiler.compileWithHeapBudget(a, anchor, &requests, null, .{}, needed);
    defer exact.deinit();
    try std.testing.expectEqual(@as(usize, needed), exact.desc.tracks.len * @sizeOf(spans.TrackDesc) + exact.desc.spans.len * @sizeOf(spans.Span));
}

test "TASK012 caller heap cap leaves canonical profile mapping and hash unchanged" {
    var original = try compiler.compile(a, anchor, &requests, null, .{});
    defer original.deinit();
    var bounded = try compiler.compileWithHeapBudget(a, anchor, &requests, null, .{}, needed);
    defer bounded.deinit();
    try std.testing.expectEqualDeep(original.desc, bounded.desc);
}

test "TASK012 bounded compile preserves old owner on budget and genuine allocator failures" {
    var old = try compiler.compile(a, anchor, &requests, null, .{});
    defer old.deinit();
    const hash = old.desc.content_hash;
    const track = old.desc.tracks[0];
    const span = old.desc.spans[0];
    var replacement = requests;
    replacement[0].to = 3;
    try std.testing.expectError(error.LayerProgramBudgetExceeded, compiler.compileWithHeapBudget(a, anchor, &replacement, null, .{}, needed - 1));
    for (0..2) |fail_at| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_at });
        try std.testing.expectError(error.OutOfMemory, compiler.compileWithHeapBudget(failing.allocator(), anchor, &replacement, null, .{}, needed));
        try std.testing.expect(failing.has_induced_failure);
    }
    try spans.validate(old.desc);
    try std.testing.expectEqualDeep(hash, old.desc.content_hash);
    try std.testing.expectEqualDeep(track, old.desc.tracks[0]);
    try std.testing.expectEqualDeep(span, old.desc.spans[0]);
}
