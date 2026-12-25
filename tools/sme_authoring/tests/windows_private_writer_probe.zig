//! Actual Zig prepared-tree writer gate. Inputs are test-owned exact saved
//! Graph fixture files; no Graph compilation or production output flag here.
const std = @import("std");
const writer = @import("writer");
const c = writer.c;
const Input = struct { directories: []const []const u8, files: []const []const u8 };
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 5) return error.InvalidArgs;
    var trusted = try writer.Chain.acquire(args[1]);
    defer trusted.deinit();
    const policy = c.bugu_writer_policy_new() orelse return error.PolicyInitFailed;
    defer c.bugu_writer_policy_free(policy);
    try writer.provision(policy, &trusted, "private outputs");
    const private_path = try std.fs.path.join(a, &.{ args[1], "private outputs" });
    var private = try writer.Chain.acquire(private_path);
    defer private.deinit();
    const parent = private.handle();
    var source_chain = try writer.Chain.acquire(args[2]);
    defer source_chain.deinit();
    const source = source_chain.dir();
    try writer.Chain.requireDisjoint(&source_chain, &private, source);
    const manifest = try std.Io.Dir.cwd().readFileAlloc(io, args[3], a, .limited(1024 * 1024));
    const parsed = try std.json.parseFromSlice(Input, a, manifest, .{});
    const files = try a.alloc(writer.File, parsed.value.files.len);
    for (parsed.value.files, files) |path, *file| file.* = .{ .path = path, .bytes = try source.readFileAlloc(io, path, a, .limited(16 * 1024 * 1024)) };
    const plan: writer.Plan = .{ .directories = parsed.value.directories, .files = files };
    const fault = std.meta.stringToEnum(writer.Fault, args[4]) orelse return error.InvalidFault;
    const result = writer.publish(a, io, policy, parent, "saved author", plan, fault);
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    try stdout.interface.print("{f}\n", .{std.json.fmt(result, .{})});
    try stdout.interface.flush();
    if (result.state == .published) {
        // Repeat onto existing destination; must not replace it.
        const dest_name = std.unicode.utf8ToUtf16LeStringLiteral("saved author");
        const before = c.bugu_private_open(policy, parent, dest_name, 1);
        if (before == null or before == c.INVALID_HANDLE_VALUE) return error.CollisionBeforeOpenFailed;
        var prior: c.BuguPrivateIdentity = undefined;
        if (c.bugu_private_inspect(policy, before, 1, &prior) == 0) return error.CollisionBeforeInspectFailed;
        _ = c.bugu_writer_close(before);
        const changed = try a.dupe(writer.File, files);
        changed[0].bytes = "distinct collision candidate";
        const collision = writer.publish(a, io, policy, parent, "saved author", .{ .directories = plan.directories, .files = changed }, .none);
        const after = c.bugu_private_open(policy, parent, dest_name, 1);
        if (after == null or after == c.INVALID_HANDLE_VALUE) return error.CollisionAfterOpenFailed;
        defer _ = c.bugu_writer_close(after);
        var current: c.BuguPrivateIdentity = undefined;
        if (c.bugu_private_inspect(policy, after, 1, &current) == 0 or c.bugu_private_same_id(&prior, &current) == 0) return error.CollisionIdentityChanged;
        try stdout.interface.print("{f}\n", .{std.json.fmt(collision, .{})});
        try stdout.interface.flush();
    }
}
