//! Multi-document command routing. Documents have stable addresses and IDs which
//! are never reused within a workspace. No command implicitly closes dirty work.
const std = @import("std");
const doc = @import("document.zig");
pub const max_documents = 8;
pub const Command = union(enum) {
    replace: struct { document_id: doc.DocumentId, revision: doc.Revision, source: []const u8 },
    undo: struct { document_id: doc.DocumentId, revision: doc.Revision },
    redo: struct { document_id: doc.DocumentId, revision: doc.Revision },
};
pub const Workspace = struct {
    allocator: std.mem.Allocator,
    documents: [max_documents]*doc.Document = undefined,
    len: usize = 0,
    active: ?doc.DocumentId = null,
    next_document: doc.DocumentId = 1,
    pub fn init(a: std.mem.Allocator) Workspace {
        return .{ .allocator = a };
    }
    pub fn deinit(self: *Workspace) void {
        for (self.documents[0..self.len]) |value| {
            value.deinit();
            self.allocator.destroy(value);
        }
        self.* = undefined;
    }
    pub fn get(self: *const Workspace, id: doc.DocumentId) !*doc.Document {
        for (self.documents[0..self.len]) |value| if (value.id == id) return value;
        return error.UnknownDocument;
    }
    pub fn activate(self: *Workspace, id: doc.DocumentId) !void {
        _ = try self.get(id);
        self.active = id;
    }
    pub fn open(self: *Workspace, io: std.Io, root: std.Io.Dir, limits: doc.Limits) !doc.DocumentId {
        const value = try self.reserve();
        errdefer self.allocator.destroy(value);
        value.* = try doc.Document.load(self.allocator, io, root, self.next_document, limits);
        return self.add(value);
    }
    pub fn create(self: *Workspace, root: std.Io.Dir, limits: doc.Limits, options: doc.project.NewOptions) !doc.DocumentId {
        const value = try self.reserve();
        errdefer self.allocator.destroy(value);
        value.* = try doc.Document.create(self.allocator, root, self.next_document, limits, options);
        return self.add(value);
    }
    fn reserve(self: *Workspace) !*doc.Document {
        if (self.len == max_documents) return error.WorkspaceFull;
        if (self.next_document == std.math.maxInt(doc.DocumentId)) return error.DocumentIdsExhausted;
        return self.allocator.create(doc.Document);
    }
    fn add(self: *Workspace, value: *doc.Document) doc.DocumentId {
        self.documents[self.len] = value;
        self.len += 1;
        self.active = value.id;
        self.next_document += 1;
        return value.id;
    }
    pub fn apply(self: *Workspace, command: Command) !bool {
        return switch (command) {
            .replace => |c| (try self.get(c.document_id)).replace(c.revision, c.source),
            .undo => |c| (try self.get(c.document_id)).undo(c.revision),
            .redo => |c| (try self.get(c.document_id)).redo(c.revision),
        };
    }
    pub fn begin(self: *Workspace, id: doc.DocumentId, revision: doc.Revision, kind: doc.Kind) !doc.Request {
        return (try self.get(id)).begin(kind, revision);
    }
    pub fn finish(self: *Workspace, request: *doc.Request) !doc.Completion {
        // Identity is explicit; changing the active tab never reroutes a result.
        const value = self.get(request.document_id) catch return .ignored;
        return value.finish(request);
    }
    pub fn close(self: *Workspace, id: doc.DocumentId, discard_dirty: bool) !void {
        const value = try self.get(id);
        if (value.pending != null) return error.OperationPending;
        if (value.dirty() and !discard_dirty) return error.DirtyDocument;
        for (self.documents[0..self.len], 0..) |item, index| {
            if (item != value) continue;
            value.deinit();
            self.allocator.destroy(value);
            std.mem.copyForwards(*doc.Document, self.documents[index .. self.len - 1], self.documents[index + 1 .. self.len]);
            self.len -= 1;
            if (self.active == id) self.active = if (self.len == 0) null else self.documents[@min(index, self.len - 1)].id;
            return;
        }
        unreachable;
    }
};
