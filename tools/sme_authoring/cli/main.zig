//! Separate executable harness; all application behavior lives in the testable
//! CLI module. The preview path uses the public headless runtime backend; no
//! realtime device, GUI window or GPU context is opened here.
const std = @import("std");
const cli = @import("sme-authoring-cli");
pub fn main(init: std.process.Init) void {
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &.{});
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &.{});
    // Bounded stack collection precedes any application argument duplication.
    // POSIX iteration is allocation-free; Windows iterator's conversion uses a
    // fixed allocator so even an oversized command line cannot allocate freely.
    var argument_storage: [64 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&argument_storage);
    var iterator = std.process.Args.Iterator.initAllocator(init.minimal.args, fixed.allocator()) catch {
        stderr.interface.writeAll("cli.ArgumentLimit: Command arguments exceed the bounded argument budget.\n") catch std.process.exit(4);
        stderr.interface.flush() catch std.process.exit(4);
        std.process.exit(2);
    };
    defer iterator.deinit();
    _ = iterator.skip();
    var argv: [cli.arguments.max_tokens + 1][]const u8 = undefined;
    var count: usize = 0;
    while (iterator.next()) |arg| {
        argv[count] = arg;
        count += 1;
        if (count == argv.len) break;
    }
    const result = cli.run(init.gpa, init.io, .cwd(), argv[0..count], &stdout.interface, &stderr.interface, .{});
    // A retained owner is explicit in the result/diagnostic. Ending this
    // process is not a successful public runtime drain or a cleanup witness.
    if (result.preview_failure.retained_session != null or result.preview_v1_failure.retained_session != null) {
        stderr.interface.writeAll("preview.CleanupPending: Runtime ownership remains retained; process exit does not establish successful cleanup.\n") catch {};
        stderr.interface.flush() catch {};
    }
    std.process.exit(result.exit_code);
}
