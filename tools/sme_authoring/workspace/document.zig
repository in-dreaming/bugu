//! Tool-thread document state. Source text is the editing representation; all
//! typed interpretation, canonicalization and validation belong to shared core.
//! Owning structs are move-only by convention. Hosts must not mutate storage.
const std = @import("std");
pub const project = @import("sme-author-project");
pub const pipeline = @import("sme-author-pipeline");
pub const DocumentId = u64;
pub const Revision = u64;
pub const Kind = enum { validate, save };
pub const Limits = struct {
    source_bytes: usize = project.source_byte_limit,
    history_entries: usize = 64,
    history_bytes: usize = 16 * 1024 * 1024,
    pub fn check(self: Limits) !void {
        if (self.source_bytes == 0 or self.source_bytes > project.source_byte_limit or
            self.history_entries == 0 or self.history_entries > 64 or
            self.history_bytes == 0 or self.history_bytes > 16 * 1024 * 1024)
            return error.InvalidWorkspaceLimits;
    }
};
pub const Diagnostic = struct {
    document_id: DocumentId,
    revision: Revision,
    operation: Kind,
    cause: anyerror,
    source: ?project.ProjectDiagnostic = null,
    source_origin: ?enum { draft, project_disk } = null,
    pipeline_failure: ?pipeline.Failure = null,
};
pub const Receipt = struct {
    document_id: DocumentId,
    revision: Revision,
    source_hash: pipeline.compiler.schema.Hash,
    draft_hash: pipeline.compiler.schema.Hash,
    artifact_hash: pipeline.compiler.schema.Hash,
    generation: u64,
};
pub const Validation = union(enum) { unchecked, failed: Diagnostic, valid: Receipt };
pub const Completion = enum { current, stale, saved_older_revision, ignored };
pub const Result = union(enum) { pending, cancelled, failed: Diagnostic, validated: Receipt, saved: Receipt };

const History = struct {
    items: [64][]u8 = undefined,
    len: usize = 0,
    bytes: usize = 0,
    fn push(self: *History, value: []u8) void {
        self.items[self.len] = value;
        self.len += 1;
        self.bytes += value.len;
    }
    fn pop(self: *History) []u8 {
        self.len -= 1;
        const value = self.items[self.len];
        self.bytes -= value.len;
        return value;
    }
    fn clear(self: *History, a: std.mem.Allocator) void {
        while (self.len != 0) a.free(self.pop());
    }
};

pub const Document = struct {
    allocator: std.mem.Allocator,
    id: DocumentId,
    /// Borrowed capability: the host keeps this exact project directory open
    /// until the document and its last completed/cancelled request are released.
    root: std.Io.Dir,
    limits: Limits,
    revision: Revision = 1,
    draft: []u8,
    saved_draft: ?[]u8,
    saved_disk: ?[]u8,
    undo_history: History = .{},
    redo_history: History = .{},
    validation: Validation = .unchecked,
    pending: ?u64 = null,
    next_request: u64 = 1,

    /// Read through the shared parser and project path checks. Missing media is
    /// repairable: actual media reads occur at the genuine validation/save gate.
    pub fn load(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, id: DocumentId, limits: Limits) !Document {
        try limits.check();
        var diagnostic: project.ProjectDiagnostic = .{};
        var parsed = try project.readSourceDiagnosed(a, io, root, &diagnostic);
        defer parsed.deinit();
        return init(a, root, id, limits, parsed.originalSource(), true);
    }
    /// New source in an existing project layout. First save is create_new;
    /// an existing manifest can never be silently replaced by this document.
    pub fn create(a: std.mem.Allocator, root: std.Io.Dir, id: DocumentId, limits: Limits, options: project.NewOptions) !Document {
        try limits.check();
        var parsed = try project.new(a, options);
        defer parsed.deinit();
        return init(a, root, id, limits, parsed.canonicalSource(), false);
    }
    /// Explicit unsaved source snapshot for pure command replay. This does not
    /// read/write the borrowed directory, restore a revision or inject history.
    /// Every caller starts at revision 1 with empty ordinary Document history.
    pub fn fromSource(a: std.mem.Allocator, root: std.Io.Dir, id: DocumentId, limits: Limits, bytes: []const u8) !Document {
        try limits.check();
        if (bytes.len > limits.source_bytes) return error.DocumentTooLarge;
        if (bytes.len > limits.history_bytes) return error.HistoryFull;
        var parsed = try project.parse(a, bytes);
        defer parsed.deinit();
        return init(a, root, id, limits, parsed.originalSource(), false);
    }
    fn init(a: std.mem.Allocator, root: std.Io.Dir, id: DocumentId, limits: Limits, bytes: []const u8, saved: bool) !Document {
        if (id == 0) return error.InvalidDocumentId;
        if (bytes.len > limits.source_bytes) return error.DocumentTooLarge;
        if (bytes.len > limits.history_bytes) return error.HistoryFull;
        const draft = try a.dupe(u8, bytes);
        errdefer a.free(draft);
        const saved_draft = if (saved) try a.dupe(u8, bytes) else null;
        errdefer if (saved_draft) |value| a.free(value);
        const saved_disk = if (saved) try a.dupe(u8, bytes) else null;
        return .{ .allocator = a, .id = id, .root = root, .limits = limits, .draft = draft, .saved_draft = saved_draft, .saved_disk = saved_disk };
    }
    pub fn deinit(self: *Document) void {
        std.debug.assert(self.pending == null);
        self.allocator.free(self.draft);
        if (self.saved_draft) |value| self.allocator.free(value);
        if (self.saved_disk) |value| self.allocator.free(value);
        self.undo_history.clear(self.allocator);
        self.redo_history.clear(self.allocator);
        self.* = undefined;
    }
    pub fn source(self: *const Document) []const u8 {
        return self.draft;
    }
    pub fn dirty(self: *const Document) bool {
        return if (self.saved_draft) |saved| !std.mem.eql(u8, saved, self.draft) else true;
    }
    pub fn canUndo(self: *const Document) bool {
        return self.undo_history.len != 0;
    }
    pub fn canRedo(self: *const Document) bool {
        return self.redo_history.len != 0;
    }
    /// Genuine typed snapshot for future inspectors. Owned by the caller; no
    /// stale AST or second editable schema is cached in the workspace.
    pub fn snapshot(self: *const Document, a: std.mem.Allocator, diagnostic: *project.ProjectDiagnostic) project.Error!project.Project {
        return project.parseDiagnosed(a, self.draft, diagnostic);
    }
    /// One user edit transaction, after IME commit. Invalid TOML may be edited
    /// and undone; invalid UTF-8/NUL and resource failures leave everything intact.
    pub fn replace(self: *Document, expected_revision: Revision, bytes: []const u8) !bool {
        if (expected_revision != self.revision) return error.StaleRevision;
        if (bytes.len > self.limits.source_bytes) return error.DocumentTooLarge;
        if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidUtf8;
        if (std.mem.eql(u8, bytes, self.draft)) return false;
        if (self.revision == std.math.maxInt(Revision)) return error.RevisionExhausted;
        // Reserve the replacement as well: on immediate undo it becomes redo
        // history. All retained draft+history bytes stay within one budget, so
        // every admitted edit can be undone without allocation or budget failure.
        const retained = self.undo_history.bytes + self.draft.len;
        if (self.undo_history.len == self.limits.history_entries or
            bytes.len > self.limits.history_bytes - retained)
            return error.HistoryFull;
        const replacement = try self.allocator.dupe(u8, bytes);
        self.redo_history.clear(self.allocator);
        self.undo_history.push(self.draft);
        self.draft = replacement;
        self.changed();
        return true;
    }
    pub fn undo(self: *Document, expected_revision: Revision) !bool {
        return self.travel(expected_revision, &self.undo_history, &self.redo_history);
    }
    pub fn redo(self: *Document, expected_revision: Revision) !bool {
        return self.travel(expected_revision, &self.redo_history, &self.undo_history);
    }
    fn travel(self: *Document, expected_revision: Revision, from: *History, to: *History) !bool {
        if (expected_revision != self.revision) return error.StaleRevision;
        if (from.len == 0) return false;
        if (self.revision == std.math.maxInt(Revision)) return error.RevisionExhausted;
        const replacement = from.pop();
        to.push(self.draft);
        self.draft = replacement;
        self.changed();
        return true;
    }
    fn changed(self: *Document) void {
        self.revision += 1;
        self.validation = .unchecked;
    }
    /// Explicit host command; budget exhaustion never silently discards history.
    pub fn clearHistory(self: *Document) void {
        self.undo_history.clear(self.allocator);
        self.redo_history.clear(self.allocator);
    }
    pub fn begin(self: *Document, kind: Kind, expected_revision: Revision) !Request {
        if (expected_revision != self.revision) return error.StaleRevision;
        if (self.pending != null) return error.OperationPending;
        if (self.next_request == std.math.maxInt(u64)) return error.RequestExhausted;
        var diagnostic: project.ProjectDiagnostic = .{};
        var parsed = self.snapshot(self.allocator, &diagnostic) catch |err| {
            if (err != error.OutOfMemory) self.validation = .{ .failed = .{
                .document_id = self.id, .revision = self.revision, .operation = kind,
                .cause = err, .source = diagnostic, .source_origin = .draft,
            } };
            return err;
        };
        errdefer parsed.deinit();
        const draft = try self.allocator.dupe(u8, self.draft);
        errdefer self.allocator.free(draft);
        const written_source = try self.allocator.dupe(u8, parsed.originalSource());
        errdefer self.allocator.free(written_source);
        const expected_disk = if (self.saved_disk) |value| try self.allocator.dupe(u8, value) else null;
        const token = self.next_request;
        self.next_request += 1;
        self.pending = token;
        return .{
            .allocator = self.allocator, .owner = self, .document_id = self.id,
            .revision = self.revision, .token = token, .kind = kind, .root = self.root,
            .parsed = parsed, .draft = draft, .written_source = written_source, .expected_disk = expected_disk,
        };
    }
    /// Completion has no fallible allocation after publication. A save always
    /// acknowledges the request's exact source, never a later current revision.
    pub fn finish(self: *Document, request: *Request) !Completion {
        if (request.owner != self or request.document_id != self.id or self.pending != request.token or request.finished) return .ignored;
        if (request.result == .pending) return error.OperationNotRun;
        const current = request.revision == self.revision;
        switch (request.result) {
            .saved => |receipt| {
                if (self.saved_draft) |value| self.allocator.free(value);
                if (self.saved_disk) |value| self.allocator.free(value);
                self.saved_draft = request.draft;
                self.saved_disk = request.written_source;
                request.draft = null;
                request.written_source = null;
                if (current) self.validation = .{ .valid = receipt };
            },
            .validated => |receipt| if (current) { self.validation = .{ .valid = receipt }; },
            .failed => |diagnostic| if (current) { self.validation = .{ .failed = diagnostic }; },
            .cancelled => {},
            .pending => unreachable,
        }
        self.pending = null;
        request.finished = true;
        if (current) return .current;
        return if (request.result == .saved) .saved_older_revision else .stale;
    }
};

/// An immutable source snapshot with a single execution and a single completion.
/// Sequential tool-thread use only. Worker handoff requires exclusive ownership,
/// a thread-safe allocator/I/O context and host synchronization; no concurrency
/// is implied by these methods. Never copy this owning value or edit its fields.
pub const Request = struct {
    allocator: std.mem.Allocator,
    owner: *const Document,
    document_id: DocumentId,
    revision: Revision,
    token: u64,
    kind: Kind,
    root: std.Io.Dir,
    parsed: project.Project,
    draft: ?[]u8,
    written_source: ?[]u8,
    expected_disk: ?[]u8,
    result: Result = .pending,
    finished: bool = false,
    retained_product: ?pipeline.Product = null,
    pub fn deinit(self: *Request) void {
        std.debug.assert(self.finished);
        if (self.retained_product) |*product| product.deinit();
        self.parsed.deinit();
        if (self.draft) |value| self.allocator.free(value);
        if (self.written_source) |value| self.allocator.free(value);
        if (self.expected_disk) |value| self.allocator.free(value);
        self.* = undefined;
    }
    /// Cancelling an unexecuted request disarms its I/O. Finish it on the owner
    /// before freeing. An already executed save cannot be undone by cancellation.
    pub fn cancel(self: *Request) !void {
        if (self.result != .pending) return error.OperationAlreadyRun;
        self.result = .cancelled;
    }
    pub fn run(self: *Request, io: std.Io, options: pipeline.Options) !void {
        return self.runImpl(io, options, false);
    }
    /// Optional app inspector path. Existing run() retains its original lifetime
    /// and behavior. Product is retained only for a successful actual build/save.
    pub fn runForInspection(self: *Request, io: std.Io, options: pipeline.Options) !void {
        return self.runImpl(io, options, true);
    }
    /// Transfer is explicit and only after the request has been completed on its
    /// document. The consumer must still compare receipt document/revision before
    /// displaying or publishing it; successful older artifacts are not current.
    pub fn takeProduct(self: *Request) !pipeline.Product {
        if (!self.finished or (self.result != .validated and self.result != .saved)) return error.ProductUnavailable;
        const product = self.retained_product orelse return error.ProductUnavailable;
        self.retained_product = null;
        return product;
    }
    fn runImpl(self: *Request, io: std.Io, options: pipeline.Options, retain: bool) !void {
        if (self.result != .pending or self.finished) return error.OperationAlreadyRun;
        var resolver: pipeline.media.DirectoryResolver = .{ .io = io, .dir = self.root };
        var failure: pipeline.Failure = .{};
        var product = pipeline.build(self.allocator, &self.parsed, resolver.resolver(), options, &failure) catch |err| {
            self.fail(err, null, failure);
            return;
        };
        var owns_product = true;
        defer if (owns_product) product.deinit();
        var draft_hash: pipeline.compiler.schema.Hash = undefined;
        std.crypto.hash.sha2.Sha256.hash(self.parsed.originalSource(), &draft_hash, .{});
        const receipt: Receipt = .{
            .document_id = self.document_id, .revision = self.revision,
            .source_hash = product.source_hash, .draft_hash = draft_hash, .artifact_hash = product.artifact_hash.?,
            .generation = self.parsed.sourceAST().metadata.generation,
        };
        if (self.kind == .validate) {
            self.result = .{ .validated = receipt };
            if (retain) { self.retained_product = product; owns_product = false; }
            return;
        }
        // Optimistic exact-byte conflict check through the same safe reader.
        // Not filesystem CAS: the host must serialize cooperating writers.
        if (self.expected_disk) |expected| {
            var diagnostic: project.ProjectDiagnostic = .{};
            var disk = project.readSourceDiagnosed(self.allocator, io, self.root, &diagnostic) catch |err| {
                self.fail(err, diagnostic, null);
                return;
            };
            defer disk.deinit();
            if (!std.mem.eql(u8, expected, disk.originalSource())) {
                self.fail(error.SaveConflict, null, null);
                return;
            }
        }
        self.parsed.writeOriginal(io, self.root, if (self.expected_disk == null) .create_new else .replace_existing) catch |err| {
            self.fail(err, null, null);
            return;
        };
        self.result = .{ .saved = receipt };
        if (retain) { self.retained_product = product; owns_product = false; }
    }
    fn fail(self: *Request, err: anyerror, source: ?project.ProjectDiagnostic, failure: ?pipeline.Failure) void {
        self.result = .{ .failed = .{
            .document_id = self.document_id, .revision = self.revision, .operation = self.kind,
            .cause = err, .source = source, .pipeline_failure = failure,
            .source_origin = if (source != null) .project_disk else null,
        } };
    }
};
