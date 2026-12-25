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
    const trusted_path = try std.unicode.utf8ToUtf16LeAllocZ(a, args[1]);
    const trusted = c.bugu_writer_open_trusted_parent(trusted_path.ptr);
    if (trusted == null or trusted == c.INVALID_HANDLE_VALUE) return error.TrustedParentOpenFailed;
    defer _ = c.bugu_writer_close(trusted);
    const policy = c.bugu_writer_policy_new() orelse return error.PolicyInitFailed;
    defer c.bugu_writer_policy_free(policy);
    const parent_name = std.unicode.utf8ToUtf16LeStringLiteral("private outputs");
    const parent = c.bugu_private_bootstrap(policy, trusted, parent_name);
    if (parent == null or parent == c.INVALID_HANDLE_VALUE) return error.PrivateRootFailed;
    defer _ = c.bugu_writer_close(parent);
    var source = try std.Io.Dir.openDirAbsolute(io, args[2], .{});
    defer source.close(io);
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
