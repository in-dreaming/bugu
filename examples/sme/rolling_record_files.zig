//! Disk-backed helpers for the offline rolling recording example.
//!
//! A lease owns a newly created inode in a caller-owned private directory. No
//! writable descriptor or pathname survives publication: the read-only handle
//! is reopened, its identity checked, its only name unlinked, and the writer
//! closed before returning. This is an effective immutable lease under the
//! example's exclusive same-process ownership contract, not a defense against
//! a privileged process, hostile same-user /proc access, or arbitrary code that
//! steals/reopens descriptors. Callers must not copy or expose these handles.
//!
//! These are ordinary disk files, not memfd/tmpfs allocations or whole-file
//! mappings. The caller must choose a disk-backed scratch directory. Fixed
//! userspace buffers do not bound the OS page cache or filesystem storage.
const std = @import("std");
const music = @import("bugu_audio").music;
const bank = @import("sme-bank");
const V2 = music.MusicSourceProviderV2;
const Binding = @typeInfo(@FieldType(V2, "open")).pointer.child;
const Token = @typeInfo(Binding).@"fn".params[1].type.?;
const BindFunction = @typeInfo(@FieldType(V2, "bind")).pointer.child;
const Identity = @typeInfo(BindFunction).@"fn".params[1].type.?;

pub const read_scratch_bytes = 4096;
pub const max_source_bytes: u64 = 64 * 1024 * 1024;

fn requirePrivateDirectory(io: std.Io, dir: std.Io.Dir) !void {
    const info = try dir.stat(io);
    if (info.kind != .directory) return error.InvalidScratchDirectory;
    if (@hasDecl(std.Io.File.Permissions, "toMode")) {
        if (info.permissions.toMode() & 0o077 != 0) return error.ScratchDirectoryNotPrivate;
    } else return error.UnsupportedPrivateLeasePlatform;
}

fn privateFilePermissions() std.Io.File.Permissions {
    if (@hasDecl(std.Io.File.Permissions, "fromMode")) return .fromMode(0o600);
    return .default_file;
}

/// Consumes no descriptors on failure; closes writer itself on success. The
/// caller remains responsible for error-path writer close/name removal.
fn sealPrivateFile(io: std.Io, dir: std.Io.Dir, name: []const u8, writer: std.Io.File, length: u64) !std.Io.File {
    const written = try writer.stat(io);
    if (written.kind != .file or written.size != length or written.nlink != 1) return error.InvalidPrivateFile;
    try writer.setPermissions(io, privateFilePermissions().setReadOnly(true));
    const reader = try dir.openFile(io, name, .{ .mode = .read_only, .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false });
    errdefer reader.close(io);
    const reopened = try reader.stat(io);
    if (reopened.kind != .file or reopened.inode != written.inode or reopened.size != length or reopened.nlink != 1) return error.PrivateFileChanged;
    try dir.deleteFile(io, name);
    // Verify that there are no hard-link aliases before relinquishing the last
    // writer. A failure does not publish the reader to the caller.
    if ((try reader.stat(io)).nlink != 0) return error.PrivateFileChanged;
    writer.close(io);
    return reader;
}

fn writeCopyChunk(io: std.Io, file: std.Io.File, bytes: []const u8, offset: u64, calls: *u64, max_calls: u64) !void {
    var cursor: usize = 0;
    while (cursor < bytes.len) {
        if (calls.* >= max_calls) return error.CopyWorkLimit;
        calls.* += 1;
        const written = try file.writePositional(io, &.{bytes[cursor..]}, offset + cursor);
        if (written == 0 or written > bytes.len - cursor) return error.InvalidWriteProgress;
        cursor += written;
    }
}

/// Real BankSourceProviderV2 identity/token lifecycle plus actual file-backed
/// encoded reads. Fixed bank authentication storage is reported separately
/// from the runtime's ledger. Neither its bytes nor source-file count depends
/// on how long the example renders or records.
pub const FileProvider = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    backing: *music.BankSourceProviderV2,
    bank_file: std.Io.File,
    bank_file_bytes: u64,
    blob_file_offset: u64,
    runtime: ?*music.MusicRuntime = null,
    source_disk_bytes: u64 = 0,
    validation_file_reads: u64 = 0,
    file_reads: u64 = 0,
    read_bytes: u64 = 0,
    max_read_bytes: usize = 0,
    wrong_role_calls: u64 = 0,

    /// bank_file is the actual compiled-bank file, borrowed until destruction.
    /// The caller owns its lifecycle and excludes edits throughout playback.
    /// Validate the descriptor against the loader's exact input before runtime
    /// callbacks begin; all encoded resources stay in their actual bank region.
    pub fn create(allocator: std.mem.Allocator, io: std.Io, compiled: []const u8, bank_file: std.Io.File) !*FileProvider {
        if (compiled.len > max_source_bytes) return error.SourceTooLarge;
        const backing = try music.BankSourceProviderV2.create(allocator, compiled, .{});
        errdefer backing.destroy() catch unreachable;
        // load() has already validated directory order, bounds, table identity,
        // stride, content hash and every original encoded resource hash.
        const directory = bank.schema.header_bytes + @intFromEnum(bank.schema.Table.blob) * bank.schema.directory_entry_bytes;
        const blob_file_offset = try bank.decode(u64, compiled[directory + 8 ..]);
        const blob_file_length = try bank.decode(u64, compiled[directory + 16 ..]);
        if (blob_file_length != backing.loaded.tables.blob.len or blob_file_offset > compiled.len or blob_file_length > compiled.len - blob_file_offset) return error.InvalidBankLayout;
        const self = try allocator.create(FileProvider);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .backing = backing, .bank_file = bank_file, .bank_file_bytes = compiled.len, .blob_file_offset = blob_file_offset };
        const before = try bank_file.stat(io);
        if (before.kind != .file or before.size != compiled.len) return error.SourceLengthMismatch;
        var buffer: [read_scratch_bytes]u8 = undefined;
        var offset: usize = 0;
        while (offset < compiled.len) {
            const count = @min(compiled.len - offset, buffer.len);
            self.validation_file_reads += 1;
            const actual = try bank_file.readPositional(io, &.{buffer[0..count]}, offset);
            if (actual != count or !std.mem.eql(u8, buffer[0..count], compiled[offset..][0..count])) return error.BankFileMismatch;
            offset += count;
        }
        const after = try bank_file.stat(io);
        if (after.kind != .file or after.size != before.size or after.inode != before.inode or
            !std.meta.eql(after.mtime, before.mtime) or !std.meta.eql(after.ctime, before.ctime)) return error.SourceChanged;
        for (backing.sounds[0..backing.stream_count]) |sound_index| {
            const sound = backing.loaded.tables.sounds[sound_index];
            if (sound.blob_offset > backing.loaded.tables.blob.len or sound.blob_length > backing.loaded.tables.blob.len - sound.blob_offset) return error.InvalidSource;
            self.source_disk_bytes = try std.math.add(u64, self.source_disk_bytes, sound.blob_length);
            if (self.source_disk_bytes > max_source_bytes) return error.SourceTooLarge;
        }
        return self;
    }

    pub fn provider(self: *FileProvider) V2 {
        return .{ .context = self, .bind = bind, .open = open, .read_at = read, .close = close, .unbind = unbind };
    }

    pub fn retainedBytes(self: *const FileProvider) !u64 {
        return std.math.add(u64, @sizeOf(FileProvider), try self.backing.retainedBytes());
    }

    /// Call only after runtime source-retirement acknowledgment and callback
    /// quiescence. A failed retirement never drops provider custody or files.
    pub fn destroy(self: *FileProvider) !void {
        try self.backing.destroy();
        self.allocator.destroy(self);
    }

    fn workerOnly(self: *FileProvider) V2.Error!void {
        const owner = self.runtime orelse {
            self.wrong_role_calls +|= 1;
            return error.SourceReadFailed;
        };
        const render = owner.renderer.callObservation();
        const worker_thread = owner.worker_thread;
        if (!owner.worker_guard.load(.acquire) or owner.control_guard.load(.acquire) or
            owner.control.control_active.load(.acquire) or render.exhausted or render.sequence & 1 != 0 or
            worker_thread == null or worker_thread.? != std.Thread.getCurrentId())
        {
            self.wrong_role_calls +|= 1;
            return error.SourceReadFailed;
        }
    }

    fn bind(raw: *anyopaque, identity: Identity) V2.Error!Token {
        const self: *FileProvider = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        const inner = self.backing.provider();
        return inner.bind(inner.context, identity);
    }

    fn open(raw: *anyopaque, binding: Token, request: V2.Request) V2.Error!V2.Opened {
        const self: *FileProvider = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        const inner = self.backing.provider();
        return inner.open(inner.context, binding, request);
    }

    fn read(raw: *anyopaque, binding: Token, token: u64, offset: u64, destination: []u8) V2.Error!void {
        const self: *FileProvider = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        const inner = self.backing.provider();
        // Ask the real provider to validate binding incarnation, live token and
        // offset. The empty span moves no encoded bytes out of its memory; all
        // bytes supplied to the codec below come from positional file reads.
        try inner.read_at(inner.context, binding, token, offset, destination[0..0]);
        const index: usize = @intCast(token - 1); // Authenticated above.
        const sound = self.backing.loaded.tables.sounds[self.backing.sounds[index]];
        if (destination.len > sound.blob_length - offset) return error.InvalidSource;
        const region = std.math.add(u64, self.blob_file_offset, sound.blob_offset) catch return error.InvalidSource;
        const file_offset = std.math.add(u64, region, offset) catch return error.InvalidSource;
        if (file_offset > self.bank_file_bytes or destination.len > self.bank_file_bytes - file_offset) return error.InvalidSource;
        var cursor: usize = 0;
        while (cursor < destination.len) {
            const count = @min(destination.len - cursor, read_scratch_bytes);
            self.file_reads +|= 1;
            self.max_read_bytes = @max(self.max_read_bytes, count);
            const read_count = self.bank_file.readPositional(self.io, &.{destination[cursor..][0..count]}, file_offset + cursor) catch return error.SourceReadFailed;
            self.read_bytes +|= read_count;
            if (read_count == 0 or read_count > count) return error.SourceReadFailed;
            cursor += read_count;
        }
    }

    fn close(raw: *anyopaque, binding: Token, token: u64) V2.Error!void {
        const self: *FileProvider = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        const inner = self.backing.provider();
        return inner.close(inner.context, binding, token);
    }

    fn unbind(raw: *anyopaque, binding: Token) V2.Error!void {
        const self: *FileProvider = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        const inner = self.backing.provider();
        return inner.unbind(inner.context, binding);
    }
};

/// A move-only finalized private disk copy. The published source must already
/// have successful export completion and be exclusively owned/stable for the
/// entire copy. This helper cannot infer finalization from valid-looking bytes
/// and does not certify durability. Keep this value address-stable while its
/// ImmutableSource is borrowed; destroy it only after all replay cursors end.
pub const Snapshot = struct {
    io: std.Io,
    file: std.Io.File,
    length: u64,
    runtime: ?*music.MusicRuntime = null,
    copy_read_calls: u64,
    copy_write_calls: u64,
    copy_bytes: u64,
    file_reads: u64 = 0,
    read_bytes: u64 = 0,
    max_read_bytes: usize = 0,
    wrong_role_calls: u64 = 0,

    pub fn create(io: std.Io, scratch_dir: std.Io.Dir, published_file: std.Io.File, length: u64, maxbytes: u64) !Snapshot {
        try requirePrivateDirectory(io, scratch_dir);
        if (length == 0 or length > @min(maxbytes, max_source_bytes)) return error.SourceTooLarge;
        const before = try published_file.stat(io);
        if (before.kind != .file or before.size != length) return error.SourceLengthMismatch;
        const name = ".replay-private-copy";
        const writer = try scratch_dir.createFile(io, name, .{ .exclusive = true, .permissions = privateFilePermissions(), .resolve_beneath = true });
        errdefer writer.close(io);
        errdefer scratch_dir.deleteFile(io, name) catch {};
        var buffer: [read_scratch_bytes]u8 = undefined;
        var offset: u64 = 0;
        var reads: u64 = 0;
        var writes: u64 = 0;
        // Allow finite positive short-I/O recovery without delegating an
        // unbounded retry loop to a convenience *All method. Each read/write
        // side has at most the full-block count plus 1024 physical callbacks.
        const max_calls = (length + read_scratch_bytes - 1) / read_scratch_bytes + 1024;
        while (offset < length) {
            if (reads >= max_calls) return error.CopyWorkLimit;
            const count: usize = @intCast(@min(length - offset, buffer.len));
            reads += 1;
            const actual = try published_file.readPositional(io, &.{buffer[0..count]}, offset);
            if (actual == 0 or actual > count) return error.SourceLengthMismatch;
            try writeCopyChunk(io, writer, buffer[0..actual], offset, &writes, max_calls);
            offset += actual;
        }
        const after = try published_file.stat(io);
        if (after.kind != .file or after.size != before.size or after.inode != before.inode or
            !std.meta.eql(after.mtime, before.mtime) or !std.meta.eql(after.ctime, before.ctime)) return error.SourceChanged;
        const readonly = try sealPrivateFile(io, scratch_dir, name, writer, length);
        return .{ .io = io, .file = readonly, .length = length, .copy_read_calls = reads, .copy_write_calls = writes, .copy_bytes = offset };
    }

    pub fn source(self: *Snapshot) music.PublicChunkReplayV1.Source.ImmutableSource {
        return .{ .context = self, .byte_length = self.length, .read_at = read };
    }

    pub fn deinit(self: *Snapshot) void {
        self.file.close(self.io);
        self.* = undefined;
    }

    pub fn destroy(self: *Snapshot) void {
        self.deinit();
    }

    fn read(raw: *anyopaque, offset: u64, buffer: []u8) anyerror!usize {
        const self: *Snapshot = @ptrCast(@alignCast(raw));
        if (self.runtime) |owner| {
            const render = owner.renderer.callObservation();
            if (owner.worker_guard.load(.acquire) or owner.control_guard.load(.acquire) or
                owner.control.control_active.load(.acquire) or render.exhausted or render.sequence & 1 != 0)
            {
                self.wrong_role_calls +|= 1;
                return error.SourceReadDuringEngineCall;
            }
        }
        if (offset > self.length) return error.InvalidSource;
        if (offset == self.length) return 0;
        if (buffer.len == 0) return error.InvalidSource;
        const count: usize = @intCast(@min(self.length - offset, @min(buffer.len, read_scratch_bytes)));
        self.file_reads +|= 1;
        self.max_read_bytes = @max(self.max_read_bytes, count);
        const actual = try self.file.readPositional(self.io, &.{buffer[0..count]}, offset);
        self.read_bytes +|= actual;
        if (actual == 0 or actual > count) return error.SourceLengthMismatch;
        return actual;
    }
};
