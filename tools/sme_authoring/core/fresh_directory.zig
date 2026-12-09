//! Fresh-directory publication extracted from accepted arranged-import source
//! 3343b62 / docs seal 6c220a6. Structural reuse requires fresh qualification.
const std = @import("std");
const project = @import("sme-author-project");
pub const Fault = enum { none, reserve, publish };
pub const Writer = struct { context: *anyopaque, write: *const fn (*anyopaque, std.Io, std.Io.Dir) anyerror!void };
pub const PublicationStatus = struct {
    /// This operation deliberately never removes the mutable parent-relative
    /// container name. Another actor may independently move or remove it.
    container_retained: bool = false,
    /// No parent-relative path is returned as an ownership or deletion token.
    container_location: enum { none, unverified } = .none,
    container_mode_at_acquisition: ?u16 = null,
    payload_published: bool = false,
    payload_cleanup: enum { not_needed, pending, removed, incomplete } = .not_needed,
};
fn privatePermissions() !std.Io.File.Permissions {
    if (comptime @hasDecl(std.Io.File.Permissions, "fromMode")) return std.Io.File.Permissions.fromMode(0o700);
    return error.OperationUnsupported;
}
fn verifyPrivate(io: std.Io, dir: std.Io.Dir) !u16 {
    if (comptime @hasDecl(std.Io.File.Permissions, "toMode")) {
        const mode: u16 = @intCast((try dir.stat(io)).permissions.toMode() & 0o777);
        if (mode != 0o700) return error.AccessDenied;
        return mode;
    } else return error.OperationUnsupported;
}
fn cleanupPayload(io: std.Io, container: std.Io.Dir, status: *PublicationStatus) void {
    container.deleteTree(io, "payload") catch {
        status.payload_cleanup = .incomplete;
        return;
    };
    status.payload_cleanup = .removed;
}

/// Trusted reservation until mkdir/open acquisition; exclusive private internal
/// namespace thereafter. The callback is trusted core code, not a path grammar.
/// Mutable outer names are never cleanup tokens. A retained container's location
/// is unverified, and unsupported private-permission platforms fail closed.
pub fn publish(io: std.Io, parent: std.Io.Dir, name: []const u8, writer: Writer, fault: Fault, status: *PublicationStatus) !void {
    status.* = .{};
    try project.validateComponent(name);
    const permissions = try privatePermissions();
    if (parent.statFile(io, name, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    if (fault == .reserve) return error.InjectedPublicationFailure;
    var name_buffer: [64]u8 = undefined;
    var container_name: []const u8 = undefined;
    var created = false;
    for (0..16) |_| {
        var entropy: [16]u8 = undefined;
        io.random(&entropy);
        container_name = std.fmt.bufPrint(&name_buffer, ".sme-import-{s}", .{std.fmt.bytesToHex(entropy, .lower)}) catch unreachable;
        if (std.ascii.eqlIgnoreCase(container_name, name)) continue;
        parent.createDir(io, container_name, permissions) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        created = true;
        status.container_retained = true;
        status.container_location = .unverified;
        break;
    }
    if (!created) return error.PathAlreadyExists;
    // Do not delete a parent-relative name, including on acquisition error.
    const container = try parent.openDir(io, container_name, .{ .follow_symlinks = false });
    defer container.close(io);
    status.container_mode_at_acquisition = try verifyPrivate(io, container);
    try container.createDir(io, "payload", permissions);
    status.payload_cleanup = .pending;
    defer if (!status.payload_published) cleanupPayload(io, container, status);
    {
        const root = try container.openDir(io, "payload", .{ .follow_symlinks = false });
        defer root.close(io);
        try writer.write(writer.context, io, root);
    }
    if (fault == .publish) return error.InjectedPublicationFailure;
    try container.renamePreserve("payload", parent, name, io);
    status.payload_published = true;
    status.payload_cleanup = .not_needed;
}
