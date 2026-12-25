//! Windows-only prepared file-tree publication. Caller must hold a trusted,
//! private destination parent and establish source/output separation. No
//! arbitrary path acquisition, cleanup token, retry, or durability claim.
const std = @import("std");
// Narrow, x64 C ABI instead of importing all Windows SDK declarations.
pub const c = struct {
    pub const HANDLE = ?*anyopaque;
    pub const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));
    pub const BuguPrivatePolicy = opaque {};
    pub const BuguPrivateIdentity = extern struct { volume: u64, file_id: [16]u8, attributes: u32, links: u32 };
    pub const BUGU_PRIVATE_REJECTED: c_int = 0;
    pub const BUGU_PRIVATE_PUBLISHED: c_int = 1;
    pub extern "c" fn bugu_writer_policy_new() ?*BuguPrivatePolicy;
    pub extern "c" fn bugu_writer_policy_free(*BuguPrivatePolicy) void;
    pub extern "c" fn bugu_writer_close(HANDLE) c_int;
    pub extern "c" fn bugu_writer_open_trusted_parent([*:0]const u16) HANDLE;
    pub extern "c" fn bugu_private_component([*:0]const u16) c_int;
    pub extern "c" fn bugu_private_bootstrap(*const BuguPrivatePolicy, HANDLE, [*:0]const u16) HANDLE;
    pub extern "c" fn bugu_private_create(*const BuguPrivatePolicy, HANDLE, [*:0]const u16, c_int) HANDLE;
    pub extern "c" fn bugu_private_create_payload(*const BuguPrivatePolicy, HANDLE, [*:0]const u16) HANDLE;
    pub extern "c" fn bugu_private_open(*const BuguPrivatePolicy, HANDLE, [*:0]const u16, c_int) HANDLE;
    pub extern "c" fn bugu_private_inspect(*const BuguPrivatePolicy, HANDLE, c_int, *BuguPrivateIdentity) c_int;
    pub extern "c" fn bugu_private_same_id(*const BuguPrivateIdentity, *const BuguPrivateIdentity) c_int;
    pub extern "c" fn bugu_private_publish(*const BuguPrivatePolicy, HANDLE, *const BuguPrivateIdentity, HANDLE, [*:0]const u16, *BuguPrivateIdentity) c_int;
    pub extern "c" fn bugu_private_write_bytes(HANDLE, [*]const u8, usize) c_int;
    pub extern "c" fn bugu_private_match_bytes(HANDLE, [*]const u8, usize) c_int;
};
comptime {
    if (@sizeOf(c.BuguPrivateIdentity) != 32 or @offsetOf(c.BuguPrivateIdentity, "attributes") != 24 or @offsetOf(c.BuguPrivateIdentity, "links") != 28) @compileError("private identity ABI mismatch");
}
pub const File = struct { path: []const u8, bytes: []const u8 };
pub const Plan = struct { directories: []const []const u8, files: []const File };
pub const Fault = enum { none, reserve, before_publish, after_publish_verify };
pub const State = enum { rejected, published, unknown };
pub const Outcome = struct {
    state: State = .rejected,
    reason: []const u8 = "",
    container_retained: bool = false,
    // "unknown" includes a rename that actually completed. Never delete or retry
    // from this state. Even rejection does not make an outer name a custody token.
};
const Handle = c.HANDLE;
const Id = c.BuguPrivateIdentity;
fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn leafWide(path: []const u8, out: *[256]u16) ![:0]const u16 {
    if (path.len == 0 or path.len > 255 or !std.unicode.utf8ValidateSlice(path)) return error.InvalidComponent;
    const n = std.unicode.utf8ToUtf16Le(out, path) catch return error.InvalidComponent;
    if (n >= out.len) return error.InvalidComponent;
    out[n] = 0;
    const z = out[0..n :0];
    if (c.bugu_private_component(z.ptr) == 0) return error.InvalidComponent;
    return z;
}
fn valid(h: Handle) bool {
    return h != null and h != c.INVALID_HANDLE_VALUE;
}
fn close(h: Handle) void {
    _ = c.bugu_writer_close(h);
}
const Parent = struct {
    handle: Handle,
    owned: bool,
    leaf: []const u8,
    fn deinit(self: Parent) void {
        if (self.owned) close(self.handle);
    }
};
fn openParent(policy: *const c.BuguPrivatePolicy, root: Handle, path: []const u8) !Parent {
    var current: Parent = .{ .handle = root, .owned = false, .leaf = "" };
    errdefer current.deinit();
    var parts = std.mem.splitScalar(u8, path, '/');
    var leaf = parts.next() orelse return error.InvalidComponent;
    while (parts.next()) |next| {
        var buf: [256]u16 = undefined;
        const child = c.bugu_private_open(policy, current.handle, (try leafWide(leaf, &buf)).ptr, 1);
        if (!valid(child)) return error.PrivateParentOpenFailed;
        current.deinit();
        current = .{ .handle = child, .owned = true, .leaf = "" };
        leaf = next;
    }
    current.leaf = leaf;
    return current;
}
fn inspect(policy: *const c.BuguPrivatePolicy, h: Handle, directory: bool) !Id {
    var id: Id = undefined;
    if (c.bugu_private_inspect(policy, h, @intFromBool(directory), &id) == 0) return error.PrivateInspectionFailed;
    return id;
}
fn createEntry(policy: *const c.BuguPrivatePolicy, root: Handle, path: []const u8, bytes: ?[]const u8) !Id {
    const parent = try openParent(policy, root, path);
    defer parent.deinit();
    var buf: [256]u16 = undefined;
    const h = c.bugu_private_create(policy, parent.handle, (try leafWide(parent.leaf, &buf)).ptr, @intFromBool(bytes == null));
    if (!valid(h)) return error.PrivateCreateFailed;
    defer close(h);
    if (bytes) |data| {
        if (c.bugu_private_write_bytes(h, data.ptr, data.len) == 0) return error.PrivateWriteFailed;
    }
    return inspect(policy, h, bytes == null);
}
fn openEntry(policy: *const c.BuguPrivatePolicy, root: Handle, path: []const u8, directory: bool) !Handle {
    const parent = try openParent(policy, root, path);
    defer parent.deinit();
    var buf: [256]u16 = undefined;
    const h = c.bugu_private_open(policy, parent.handle, (try leafWide(parent.leaf, &buf)).ptr, @intFromBool(directory));
    if (!valid(h)) return error.PrivateEntryOpenFailed;
    return h;
}
fn verifyId(policy: *const c.BuguPrivatePolicy, h: Handle, directory: bool, expected: *const Id) !void {
    const actual = try inspect(policy, h, directory);
    if (c.bugu_private_same_id(&actual, expected) == 0) return error.PrivateIdentityChanged;
}
fn childName(parent: []const u8, path: []const u8) ?[]const u8 {
    const split = std.mem.lastIndexOfScalar(u8, path, '/');
    if (split) |pos| {
        if (same(parent, path[0..pos])) return path[pos + 1 ..];
    } else if (parent.len == 0) return path;
    return null;
}
fn checkChildren(io: std.Io, h: Handle, plan: Plan, parent: []const u8) !void {
    var expected: usize = 0;
    for (plan.directories) |path| if (childName(parent, path) != null) {
        expected += 1;
    };
    for (plan.files) |file| if (childName(parent, file.path) != null) {
        expected += 1;
    };
    var count: usize = 0;
    var iter = (std.Io.Dir{ .handle = @ptrCast(h.?) }).iterate();
    while (try iter.next(io)) |entry| {
        count += 1;
        var found = false;
        for (plan.directories) |path| if (childName(parent, path)) |name| {
            if (same(name, entry.name) and entry.kind == .directory) found = true;
        };
        for (plan.files) |file| if (childName(parent, file.path)) |name| {
            if (same(name, entry.name) and entry.kind == .file) found = true;
        };
        if (!found) return error.UnexpectedTreeEntry;
    }
    if (count != expected) return error.IncompleteTree;
}
fn verifyTree(io: std.Io, policy: *const c.BuguPrivatePolicy, root: Handle, root_id: *const Id, plan: Plan, ids: []const Id) !void {
    try verifyId(policy, root, true, root_id);
    try checkChildren(io, root, plan, "");
    for (plan.directories, 0..) |path, i| {
        const h = try openEntry(policy, root, path, true);
        defer close(h);
        try verifyId(policy, h, true, &ids[i]);
        try checkChildren(io, h, plan, path);
    }
    for (plan.files, plan.directories.len..) |file, i| {
        const h = try openEntry(policy, root, file.path, false);
        defer close(h);
        try verifyId(policy, h, false, &ids[i]);
        if (c.bugu_private_match_bytes(h, file.bytes.ptr, file.bytes.len) == 0) return error.PrivateBytesMismatch;
    }
}
fn execute(a: std.mem.Allocator, io: std.Io, policy: *const c.BuguPrivatePolicy, parent: Handle, name: []const u8, plan: Plan, fault: Fault, out: *Outcome) !void {
    var target_buf: [256]u16 = undefined;
    const target = try leafWide(name, &target_buf);
    _ = try inspect(policy, parent, true);
    if (plan.directories.len > 1024 or plan.files.len > 4096) return error.ResourceLimit;
    if (fault == .reserve) return error.InjectedReserveFailure;
    var entropy: [16]u8 = undefined;
    io.random(&entropy);
    var name_buf: [64]u8 = undefined;
    const container_name = try std.fmt.bufPrint(&name_buf, ".sme-private-{s}", .{std.fmt.bytesToHex(entropy, .lower)});
    var container_buf: [256]u16 = undefined;
    const container = c.bugu_private_create(policy, parent, (try leafWide(container_name, &container_buf)).ptr, 1);
    if (!valid(container)) return error.PrivateReserveFailed;
    out.container_retained = true;
    defer close(container);
    var payload_buf: [256]u16 = undefined;
    const payload = c.bugu_private_create_payload(policy, container, (try leafWide("payload", &payload_buf)).ptr);
    if (!valid(payload)) return error.PrivatePayloadFailed;
    defer close(payload);
    const root_id = try inspect(policy, payload, true);
    const ids = try a.alloc(Id, plan.directories.len + plan.files.len);
    defer a.free(ids);
    for (plan.directories, 0..) |path, i| ids[i] = try createEntry(policy, payload, path, null);
    for (plan.files, plan.directories.len..) |file, i| ids[i] = try createEntry(policy, payload, file.path, file.bytes);
    try verifyTree(io, policy, payload, &root_id, plan, ids);
    if (fault == .before_publish) return error.InjectedBeforePublishFailure;
    // From this point on, never assume an error means the target is absent.
    out.state = .unknown;
    var published_id: Id = undefined;
    switch (c.bugu_private_publish(policy, payload, &root_id, parent, target.ptr, &published_id)) {
        c.BUGU_PRIVATE_REJECTED => {
            out.state = .rejected;
            return error.PrivateRenameRejected;
        },
        c.BUGU_PRIVATE_PUBLISHED => {},
        else => return error.PrivateRenameUnknown,
    }
    if (fault == .after_publish_verify) return error.InjectedAfterPublishVerificationFailure;
    const final = c.bugu_private_open(policy, parent, target.ptr, 1);
    if (!valid(final)) return error.PrivateFinalOpenFailed;
    defer close(final);
    try verifyTree(io, policy, final, &root_id, plan, ids);
    out.state = .published;
}
/// Directories must be parent-first and all parents explicit. No overwrite.
/// The returned outcome is terminal for this attempt.
pub fn publish(a: std.mem.Allocator, io: std.Io, policy: *const c.BuguPrivatePolicy, parent: Handle, name: []const u8, plan: Plan, fault: Fault) Outcome {
    var out: Outcome = .{};
    execute(a, io, policy, parent, name, plan, fault, &out) catch |err| {
        out.reason = @errorName(err);
    };
    return out;
}
