const std = @import("std");
const core = @import("sme-wav-preparation-v1");
const safe = @import("safe_io.zig");
const Budget = @import("budget.zig").Budget;
const Action = enum { arguments, prepare, verify };
fn run(init: std.process.Init, a: std.mem.Allocator, output: *std.Io.Writer, action: *Action) !void {
    var arg_buffer: [32 * 1024]u8 = undefined;
    var arg_alloc = std.heap.FixedBufferAllocator.init(&arg_buffer);
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, arg_alloc.allocator());
    defer args.deinit();
    _ = args.skip();
    const command = args.next() orelse return error.InvalidArguments;
    action.* = std.meta.stringToEnum(Action, command) orelse return error.InvalidArguments;
    if (action.* == .arguments) return error.InvalidArguments;
    const request_path = args.next() orelse return error.InvalidArguments;
    const flag = args.next() orelse return error.InvalidArguments;
    if (!core.same(flag, if (action.* == .prepare) "--into" else "--prepared")) return error.InvalidArguments;
    const prepared_path = args.next() orelse return error.InvalidArguments;
    if (args.next() != null) return error.InvalidArguments;
    var inputs = try safe.load(a, init.io, request_path);
    defer inputs.deinit(init.io);
    // Validate output capability before expensive DSP; no publication yet.
    const output_parts = try safe.split(prepared_path);
    const parent = try safe.openDirectory(init.io, output_parts.parent);
    defer parent.close(init.io);
    try safe.outside(init.io, inputs.root, parent);
    if (action.* == .prepare) {
        if (parent.statFile(init.io, output_parts.leaf, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
    }
    var product = try core.convert(a, inputs.request, inputs.original);
    defer product.deinit();
    try inputs.check(init.io);
    switch (action.*) {
        .prepare => try safe.publish(a, init.io, &inputs, prepared_path, &product),
        .verify => {
            const prepared = try safe.openDirectory(init.io, prepared_path);
            defer prepared.close(init.io);
            try safe.outside(init.io, inputs.root, prepared);
            try safe.checkOutput(a, init.io, prepared, &product);
            try inputs.check(init.io);
            try safe.sameDirectory(init.io, prepared, prepared_path);
        },
        .arguments => unreachable,
    }
    const rh = core.hash(inputs.request);
    const oh = core.hash(inputs.original);
    const wh = core.hash(product.wav);
    const mh = core.hash(product.manifest);
    try std.json.Stringify.value(.{ .schema = @as([]const u8, if (product.constant_tempo) "bugu.sme.wav-preparation-result/constant-tempo-v1" else "bugu.sme.wav-preparation-result/v1"), .action = @tagName(action.*), .verified = true, .request_sha256 = @as([]const u8, &rh), .original_sha256 = @as([]const u8, &oh), .prepared_sha256 = @as([]const u8, &wh), .manifest_sha256 = @as([]const u8, &mh), .request_bytes = inputs.request.len, .original_bytes = inputs.original.len, .prepared_bytes = product.wav.len, .manifest_bytes = product.manifest.len, .prepared_frames = product.frames }, .{}, output);
    try output.writeByte('\n');
}
fn failure(init: std.process.Init, action: Action, code: []const u8) noreturn {
    var buffer: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(.{ .schema = "bugu.sme.wav-preparation-error/v1", .action = @tagName(action), .code = code }, .{}, &out) catch std.process.exit(1);
    out.writeByte('\n') catch std.process.exit(1);
    std.Io.File.stderr().writeStreamingAll(init.io, out.buffered()) catch {};
    std.process.exit(1);
}
pub fn main(init: std.process.Init) void {
    var budget: Budget = .{ .child = std.heap.page_allocator };
    var buffer: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    var action: Action = .arguments;
    run(init, budget.allocator(), &output, &action) catch |err| failure(init, action, @errorName(err));
    if (budget.live != 0) failure(init, action, "AllocatorLeak");
    std.Io.File.stdout().writeStreamingAll(init.io, output.buffered()) catch std.process.exit(1);
}
