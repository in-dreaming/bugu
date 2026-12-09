//! Private project-relative autosave payload. It never writes project.toml and
//! never uses recovery paths as asset paths. Restore is an explicit document edit.
const std = @import("std");
const work = @import("sme-author-workspace");
const project = work.document.project;
const hash = std.crypto.hash.sha2.Sha256;
const filename = "draft.sme-recovery";
const header_bytes = 104;
const magic = "SMEREC01";
pub const maximum_sessions = 32;
pub const Snapshot = struct {
    allocator: std.mem.Allocator,
    source: []u8,
    origin_document: u64,
    origin_revision: u64,
    baseline: ?[32]u8,
    source_hash: [32]u8,
    pub fn deinit(self: *Snapshot) void {
        self.allocator.free(self.source);
        self.* = undefined;
    }
    pub fn restore(self: *const Snapshot, doc: *work.Document, revision: u64) !bool {
        if (doc.revision != revision) return error.StaleRevision;
        if (self.baseline) |expected| {
            const saved = doc.saved_disk orelse return error.RecoverySourceConflict;
            var actual: [32]u8 = undefined;
            hash.hash(saved, &actual, .{});
            if (!std.mem.eql(u8, &actual, &expected)) return error.RecoverySourceConflict;
        } else if (doc.saved_disk != null) return error.RecoverySourceConflict;
        return doc.replace(revision, self.source);
    }
};
pub const SessionName = [32]u8;
fn checkName(name: []const u8) !void {
    if (name.len != 32) return error.InvalidRecoverySession;
    for (name) |byte| if (!std.ascii.isHex(byte) or std.ascii.isUpper(byte)) return error.InvalidRecoverySession;
}
fn privateMode() std.Io.File.Permissions {
    if (comptime @hasDecl(std.Io.File.Permissions, "fromMode")) return .fromMode(0o700);
    return .default_dir;
}
fn directory(io: std.Io, root: std.Io.Dir, create: bool) !std.Io.Dir {
    if (create) root.createDir(io, project.recovery_directory, privateMode()) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const stat = try root.statFile(io, project.recovery_directory, .{ .follow_symlinks = false });
    if (stat.kind != .directory) return error.UnsafeRecoveryEntry;
    return root.openDir(io, project.recovery_directory, .{ .follow_symlinks = false, .iterate = true });
}
pub fn list(io: std.Io, root: std.Io.Dir, output: []SessionName) ![]SessionName {
    const parent = directory(io, root, false) catch |err| switch (err) {
        error.FileNotFound => return output[0..0],
        else => return err,
    };
    defer parent.close(io);
    var it = parent.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        checkName(entry.name) catch continue;
        if (entry.kind != .directory) return error.UnsafeRecoveryEntry;
        const child = try parent.openDir(io, entry.name, .{ .follow_symlinks = false });
        defer child.close(io);
        const payload = child.statFile(io, filename, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (payload.kind != .file) return error.UnsafeRecoveryEntry;
        if (count == output.len or count == maximum_sessions) return error.RecoverySessionCapacity;
        @memcpy(&output[count], entry.name);
        count += 1;
    }
    std.mem.sort(SessionName, output[0..count], {}, struct {
        fn less(_: void, left: SessionName, right: SessionName) bool {
            return std.mem.lessThan(u8, &left, &right);
        }
    }.less);
    return output[0..count];
}
pub const Identity = struct {
    document: u64,
    revision: u64,
    baseline: ?[32]u8,
    draft: [32]u8,
    fn from(doc: *const work.Document) Identity {
        var value: Identity = .{ .document = doc.id, .revision = doc.revision, .baseline = null, .draft = undefined };
        if (doc.saved_disk) |bytes| {
            var digest: [32]u8 = undefined;
            hash.hash(bytes, &digest, .{});
            value.baseline = digest;
        }
        hash.hash(doc.source(), &value.draft, .{});
        return value;
    }
};
pub const Autosave = struct {
    // Handles own this created private session even if a parent name is moved.
    parent: std.Io.Dir,
    session: std.Io.Dir,
    name: SessionName,
    source_root: std.Io.Dir, // Borrowed exact capability; host retains Document.root.
    bound_document: ?u64 = null,
    saved_identity: ?Identity = null,
    payload_present: bool = false,
    payload_identity: ?std.Io.File.Stat = null,
    pub fn init(io: std.Io, root: std.Io.Dir) !Autosave {
        const parent = try directory(io, root, true);
        errdefer parent.close(io);
        var entropy: [16]u8 = undefined;
        for (0..16) |_| {
            io.random(&entropy);
            const name = std.fmt.bytesToHex(entropy, .lower);
            parent.createDir(io, &name, privateMode()) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            const session = try parent.openDir(io, &name, .{ .follow_symlinks = false });
            return .{ .parent = parent, .session = session, .name = name, .source_root = root };
        }
        return error.RecoverySessionCollision;
    }
    pub fn deinit(self: *Autosave, io: std.Io) void {
        self.session.close(io);
        self.parent.close(io);
        self.* = undefined;
    }
    /// Save the exact draft, including temporarily invalid source syntax. It is
    /// inert bounded UTF-8 here: no source paths are resolved or assets opened.
    /// Shared parsing/validation remains mandatory for actual save/publication.
    pub fn save(self: *Autosave, io: std.Io, doc: *const work.Document) !void {
        try self.checkDocument(doc);
        if (!doc.dirty()) {
            // Undo may return to the saved source without a new save receipt.
            // Only our validated handle-owned payload is now superseded.
            try self.discard(io);
            return;
        }
        const identity = Identity.from(doc);
        if (self.payload_present) try self.verifyPayload(io);
        if (self.saved_identity) |previous| if (std.meta.eql(previous, identity)) return;
        const source = doc.source();
        if (source.len > doc.limits.source_bytes or source.len > project.source_byte_limit) return error.DocumentTooLarge;
        if (!std.unicode.utf8ValidateSlice(source) or std.mem.indexOfScalar(u8, source, 0) != null) return error.InvalidUtf8;
        var header: [header_bytes]u8 = @splat(0);
        @memcpy(header[0..8], magic);
        std.mem.writeInt(u32, header[8..12], 1, .little);
        std.mem.writeInt(u32, header[12..16], @intCast(source.len), .little);
        std.mem.writeInt(u64, header[16..24], doc.id, .little);
        std.mem.writeInt(u64, header[24..32], doc.revision, .little);
        if (doc.saved_disk) |baseline| {
            header[32] = 1;
            hash.hash(baseline, header[40..72], .{});
        }
        hash.hash(source, header[72..104], .{});
        var atomic = try self.session.createFileAtomic(io, filename, .{ .replace = self.payload_present });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, &header);
        try atomic.file.writeStreamingAll(io, source);
        try atomic.file.sync(io);
        if (self.payload_present) try atomic.replace(io) else try atomic.link(io);
        self.payload_present = true;
        self.payload_identity = null;
        self.payload_identity = try self.session.statFile(io, filename, .{ .follow_symlinks = false });
        self.bound_document = doc.id;
        self.saved_identity = identity;
    }
    /// Save acknowledgement is checked against the exact draft hash. Clearing a
    /// stale save can never discard recovery for edits made after that request.
    pub fn saved(self: *Autosave, io: std.Io, doc: *const work.Document, receipt: work.document.Receipt) !void {
        try self.checkDocument(doc);
        if (doc.id != receipt.document_id or doc.revision != receipt.revision or doc.dirty()) return error.StaleRecoveryCleanup;
        var actual: [32]u8 = undefined;
        hash.hash(doc.source(), &actual, .{});
        if (!std.mem.eql(u8, &actual, &receipt.draft_hash)) return error.StaleRecoveryCleanup;
        try self.discard(io);
    }
    fn checkDocument(self: *const Autosave, doc: *const work.Document) !void {
        if (!std.meta.eql(self.source_root, doc.root)) return error.RecoveryProjectMismatch;
        if (self.bound_document) |id| if (id != doc.id) return error.RecoveryDocumentMismatch;
    }
    /// Clear only this handle-owned payload. The outer empty session directory
    /// is retained; a mutable parent-relative name is not a deletion capability.
    pub fn discard(self: *Autosave, io: std.Io) !void {
        if (self.payload_present) {
            try self.verifyPayload(io);
            try self.session.deleteFile(io, filename);
        }
        self.payload_present = false;
        self.saved_identity = null;
        self.payload_identity = null;
    }
    fn verifyPayload(self: *const Autosave, io: std.Io) !void {
        const expected = self.payload_identity orelse return error.RecoverySnapshotChanged;
        const current = try self.session.statFile(io, filename, .{ .follow_symlinks = false });
        if (!Held.sameFile(expected, current)) return error.RecoverySnapshotChanged;
    }
};
pub fn read(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, name: []const u8) !Snapshot {
    try checkName(name);
    const parent = try directory(io, root, false);
    defer parent.close(io);
    const session = try parent.openDir(io, name, .{ .follow_symlinks = false });
    defer session.close(io);
    const file = try session.openFile(io, filename, .{ .allow_directory = false, .follow_symlinks = false, .resolve_beneath = true });
    defer file.close(io);
    return readFile(a, io, file);
}
fn readFile(a: std.mem.Allocator, io: std.Io, file: std.Io.File) !Snapshot {
    var reader = file.reader(io, &.{});
    const data = try reader.interface.allocRemaining(a, .limited(project.source_byte_limit + header_bytes + 1));
    defer a.free(data);
    if (data.len < header_bytes or !std.mem.eql(u8, data[0..8], magic) or std.mem.readInt(u32, data[8..12], .little) != 1) return error.InvalidRecoverySnapshot;
    const source_bytes = std.mem.readInt(u32, data[12..16], .little);
    if (source_bytes != data.len - header_bytes or data[32] > 1 or !std.mem.allEqual(u8, data[33..40], 0)) return error.InvalidRecoverySnapshot;
    if (data[32] == 0 and !std.mem.allEqual(u8, data[40..72], 0)) return error.InvalidRecoverySnapshot;
    const origin_document = std.mem.readInt(u64, data[16..24], .little);
    const origin_revision = std.mem.readInt(u64, data[24..32], .little);
    if (origin_document == 0 or origin_revision == 0) return error.InvalidRecoverySnapshot;
    var actual: [32]u8 = undefined;
    hash.hash(data[header_bytes..], &actual, .{});
    if (!std.mem.eql(u8, &actual, data[72..104])) return error.InvalidRecoverySnapshot;
    const source = data[header_bytes..];
    if (source.len > project.source_byte_limit or !std.unicode.utf8ValidateSlice(source) or std.mem.indexOfScalar(u8, source, 0) != null) return error.InvalidRecoverySnapshot;
    return .{ .allocator = a, .source = try a.dupe(u8, source), .origin_document = origin_document, .origin_revision = origin_revision, .baseline = if (data[32] == 1) data[40..72].* else null, .source_hash = actual };
}

/// A selected startup candidate owns its directory/file handles and source bytes.
/// A moved parent/session name is never used as deletion authority. This is a
/// private-session protocol, not atomic compare-and-unlink against hostile writers.
pub const Held = struct {
    session: std.Io.Dir,
    file: std.Io.File,
    name: SessionName,
    snapshot: Snapshot,
    identity: std.Io.File.Stat,
    discarded: bool = false,
    pub fn open(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, name: SessionName) !Held {
        try checkName(&name);
        const parent = try directory(io, root, false);
        defer parent.close(io);
        const session = try parent.openDir(io, &name, .{ .follow_symlinks = false });
        errdefer session.close(io);
        const file = try session.openFile(io, filename, .{ .allow_directory = false, .follow_symlinks = false, .resolve_beneath = true });
        errdefer file.close(io);
        const identity = try file.stat(io);
        var snapshot = try readFile(a, io, file);
        errdefer snapshot.deinit();
        const after = try file.stat(io);
        if (!sameFile(identity, after)) return error.RecoverySnapshotChanged;
        return .{ .session = session, .file = file, .name = name, .snapshot = snapshot, .identity = identity };
    }
    pub fn deinit(self: *Held, io: std.Io) void {
        self.snapshot.deinit();
        self.file.close(io);
        self.session.close(io);
        self.* = undefined;
    }
    pub fn discard(self: *Held, io: std.Io) !void {
        if (self.discarded) return;
        const file = try self.session.openFile(io, filename, .{ .allow_directory = false, .follow_symlinks = false, .resolve_beneath = true });
        defer file.close(io);
        if (!sameFile(self.identity, try file.stat(io))) return error.RecoverySnapshotChanged;
        var current = try readFile(self.snapshot.allocator, io, file);
        defer current.deinit();
        if (current.origin_document != self.snapshot.origin_document or current.origin_revision != self.snapshot.origin_revision or
            !std.meta.eql(current.baseline, self.snapshot.baseline) or !std.mem.eql(u8, current.source, self.snapshot.source)) return error.RecoverySnapshotChanged;
        const named = try self.session.statFile(io, filename, .{ .follow_symlinks = false });
        if (!sameFile(self.identity, named)) return error.RecoverySnapshotChanged;
        try self.session.deleteFile(io, filename);
        self.discarded = true;
    }
    fn sameFile(left: std.Io.File.Stat, right: std.Io.File.Stat) bool {
        return right.kind == .file and left.inode == right.inode and left.size == right.size and
            std.meta.eql(left.mtime, right.mtime) and std.meta.eql(left.ctime, right.ctime);
    }
};
