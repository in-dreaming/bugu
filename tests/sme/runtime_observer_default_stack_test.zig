//! Original default-runner 128 KiB oracle. Its historical pthread_create EINVAL
//! remains an unmet gate; the separate low-TLS witness cannot satisfy this gate.
const std = @import("std");
const music = @import("bugu_audio").music;
const o = music.RuntimeObserverV1;
const bridge = music.RuntimeDebugBridgeV1;
const t = std.testing;
const a = t.allocator;

fn hostCreate() !*bridge.Host {
    return bridge.Host.create(a, try bridge.Host.requiredBytes());
}

test "observer heap-in-place host construction and cleanup on a bounded stack" {
    const Worker = struct {
        failure: ?anyerror = null,
        fn call(self: *@This()) void { self.check() catch |err| { self.failure = err; }; }
        fn check(_: *@This()) !void {
            const host = try hostCreate();
            try t.expectEqual(@as(usize, @sizeOf(bridge.Host) + o.Storage.requiredBytes()), try bridge.Host.requiredBytes());
            try host.destroy();
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 128 * 1024 }, Worker.call, .{&worker});
    thread.join();
    try t.expect(worker.failure == null);
}

