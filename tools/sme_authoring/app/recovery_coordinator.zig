//! Single-document host owner. Owns recovery handles/bytes, never runtime cleanup.
const std = @import("std");
const work = @import("sme-author-workspace");
const storage = @import("recovery.zig");
pub const Model = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    workspace: *work.Workspace,
    document_id: work.document.DocumentId,
    document_address: *work.Document,
    source_root: std.Io.Dir, // Host retains this exact original capability.
    root: std.Io.Dir, // Independent held project directory, closed by deinit.
    autosave: ?storage.Autosave = null,
    names: [storage.maximum_sessions]storage.SessionName = undefined,
    count: usize = 0,
    cursor: usize = 0,
    selected: ?storage.Held = null,
    restored: ?storage.Held = null,
    interval_ns: u64,
    last_tick_ns: u64,
    failure: ?anyerror = null,
    pub fn init(a: std.mem.Allocator, io: std.Io, workspace: *work.Workspace, id: work.document.DocumentId, now_ns: u64, interval_ns: u64) !Model {
        if (interval_ns == 0) return error.InvalidAutosaveInterval;
        const doc = try workspace.get(id);
        const root = try doc.root.openDir(io, ".", .{});
        var self: Model = .{ .allocator = a, .io = io, .workspace = workspace, .document_id = id, .document_address = doc, .source_root = doc.root, .root = root, .interval_ns = interval_ns, .last_tick_ns = now_ns };
        // Startup scanning precedes creation of this process's own empty session.
        const names = storage.list(io, root, &self.names) catch |err| {
            self.failure = err;
            return self;
        };
        self.count = names.len;
        self.loadSelected();
        self.autosave = storage.Autosave.init(io, doc.root) catch |err| {
            self.failure = err;
            return self;
        };
        return self;
    }
    pub fn deinit(self: *Model) void {
        if (self.selected) |*held| held.deinit(self.io);
        if (self.restored) |*held| held.deinit(self.io);
        if (self.autosave) |*value| value.deinit(self.io);
        self.root.close(self.io);
        self.* = undefined;
    }
    pub fn matches(self: *const Model, workspace: *work.Workspace, id: work.document.DocumentId) bool {
        return self.workspace == workspace and self.document_id == id;
    }
    fn document(self: *Model) !*work.Document {
        const doc = try self.workspace.get(self.document_id);
        if (doc != self.document_address or !std.meta.eql(doc.root, self.source_root)) return error.RecoveryDocumentMismatch;
        return doc;
    }
    pub fn pendingChoice(self: *const Model) bool {
        return self.cursor < self.count;
    }
    fn loadSelected(self: *Model) void {
        if (!self.pendingChoice()) return;
        self.selected = storage.Held.open(self.allocator, self.io, self.root, self.names[self.cursor]) catch |err| {
            self.failure = err;
            return;
        };
    }
    fn next(self: *Model) void {
        if (self.selected) |*held| held.deinit(self.io);
        self.selected = null;
        self.cursor += 1;
        self.loadSelected();
    }
    pub fn keep(self: *Model) !void {
        _ = try self.document();
        if (!self.pendingChoice()) return error.NoRecoveryChoice;
        self.next(); // No unlink: the unselected snapshot remains on disk.
    }
    pub fn discardSelected(self: *Model) !void {
        _ = try self.document();
        const held = if (self.selected) |*value| value else return error.RecoveryUnavailable;
        held.discard(self.io) catch |err| {
            self.failure = err;
            return err;
        };
        self.next();
    }
    pub fn restore(self: *Model, revision: u64) !bool {
        const doc = try self.document();
        if (self.restored != null) return error.RecoveryAlreadyRestored;
        const held = if (self.selected) |*value| value else return error.RecoveryUnavailable;
        const changed = held.snapshot.restore(doc, revision) catch |err| {
            self.failure = err;
            return err;
        };
        self.restored = self.selected;
        self.selected = null;
        self.cursor = self.count;
        return changed;
    }
    pub fn tick(self: *Model, now_ns: u64) !void {
        _ = try self.document();
        if (now_ns < self.last_tick_ns) return error.NonMonotonicAutosaveClock;
        if (self.pendingChoice() or now_ns - self.last_tick_ns < self.interval_ns) return;
        self.last_tick_ns = now_ns; // I/O failure retries at the next interval, never every frame.
        try self.flush();
    }
    pub fn flush(self: *Model) !void {
        const doc = try self.document();
        if (self.pendingChoice()) return;
        if (self.autosave == null) self.autosave = storage.Autosave.init(self.io, doc.root) catch |err| {
            self.failure = err;
            return err;
        };
        self.autosave.?.save(self.io, doc) catch |err| {
            self.failure = err;
            return err;
        };
    }
    pub fn saved(self: *Model, receipt: work.document.Receipt) !void {
        const doc = try self.document();
        // Even if storage init failed, validate this exact save before deleting
        // a previously restored session. No stale receipt becomes cleanup power.
        if (doc.id != receipt.document_id or doc.revision != receipt.revision or doc.dirty()) return error.StaleRecoveryCleanup;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(doc.source(), &digest, .{});
        if (!std.mem.eql(u8, &digest, &receipt.draft_hash)) return error.StaleRecoveryCleanup;
        if (self.autosave) |*value| try value.saved(self.io, doc, receipt);
        if (self.restored) |*held| {
            try held.discard(self.io);
            held.deinit(self.io);
            self.restored = null;
        }
    }
    /// Normal clean close reconciles only this process's snapshot. Kept startup
    /// candidates and restored-session ownership are not cleanup permission.
    pub fn cleanClose(self: *Model) !void {
        const doc = try self.document();
        if (doc.dirty()) return error.DirtyDocument;
        if (self.autosave) |*value| try value.save(self.io, doc);
    }
    /// Called only after preview cleanup has allowed explicit discard/close.
    pub fn discardCurrent(self: *Model) !void {
        _ = try self.document();
        if (self.autosave) |*value| try value.discard(self.io);
        if (self.restored) |*held| {
            try held.discard(self.io);
            held.deinit(self.io);
            self.restored = null;
        }
    }
};
