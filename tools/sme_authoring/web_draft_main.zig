//! Bounded one-shot read-only draft adapter. Success stdout is JSON only.
const std = @import("std");
const web = @import("sme-author-web-draft");
const core = @import("sme-author-edit-scene");

fn run(init: std.process.Init, failure: *core.Failure) !void {
    var argument_storage: [16 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&argument_storage);
    var output_storage: [web.max_output_bytes]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_storage);
    {
        var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, fixed.allocator());
        defer iterator.deinit();
        _ = iterator.skip();
        var args: [5][]const u8 = undefined;
        var count: usize = 0;
        while (iterator.next()) |arg| {
            args[count] = arg;
            count += 1;
            if (count == args.len) break;
        }
        var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
        var budget: web.BudgetAllocator = .{ .child = heap.allocator() };
        web.execute(budget.allocator(), init.io, args[0..count], &output, failure) catch |err| {
            const leaked = heap.deinit() == .leak;
            if (leaked or budget.live != 0) return error.DraftPreviewAllocatorLeak;
            return err;
        };
        const leaked = heap.deinit() == .leak;
        if (leaked or budget.live != 0) return error.DraftPreviewAllocatorLeak;
        if (budget.exhausted) return error.DraftPreviewBudgetExhausted;
    }
    // Everything above, including all file handles, is released before the only
    // success marker. A rejected or incomplete replay never emits a snapshot.
    try std.Io.File.stdout().writeStreamingAll(init.io, output.buffered());
}

pub fn main(init: std.process.Init) void {
    var failure: core.Failure = .{};
    run(init, &failure) catch |err| {
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &.{});
        stderr.interface.print("web-draft.{s}: {s}: {s}\n", .{ @errorName(err), failure.detail.path(), failure.detail.code }) catch {};
        stderr.interface.flush() catch {};
        std.process.exit(2);
    };
}
