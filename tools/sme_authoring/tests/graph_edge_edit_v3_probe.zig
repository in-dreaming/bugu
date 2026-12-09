//! Internal E2E evidence probe: actual Document V3 retarget and exact undo/redo.
//! Publishes source snapshots only. No source save, persisted history, media
//! compilation, Web integration, or runtime admission is performed or claimed.
const std = @import("std");
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const edit = @import("sme-author-graph-edge-edit-v3");
const reader = @import("sme-author-graph-bundle-v3");
const wire = @import("sme-scene-graph-artifact-v3");
const publication = @import("sme-author-publication");

const allocator_budget: usize = 128 * 1024 * 1024;
const receipt_capacity: usize = 32 * 1024;
const filenames = [_][]const u8{ "before.toml", "after.toml", "receipt.json" };
const usage = "Usage: --project <dir> --policy <safe-project-relative.json> --output-dir <fresh-directory-outside-project> --edge <author-id> --expected-from <author-id> --expected-to <author-id> --from <author-id> --to <author-id>\n";

fn same(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}
fn require(ok: bool) !void {
    if (!ok) return error.GraphEdgeProbeInvariant;
}
/// Open every directory component without following symlinks. Parent traversal
/// is forbidden for CLI paths; the held capabilities are used for all later IO.
fn openDirectory(io: std.Io, path: []const u8) !std.Io.Dir {
    if (path.len == 0 or path.len > 4096 or !std.unicode.utf8ValidateSlice(path)) return error.InvalidInputPath;
    for (path) |byte| if (byte < 32 or byte == 127 or byte == '\\') return error.InvalidInputPath;
    var parts = std.fs.path.componentIterator(path);
    var current = try std.Io.Dir.cwd().openDir(io, parts.root() orelse ".", .{ .follow_symlinks = false });
    errdefer current.close(io);
    while (parts.next()) |part| {
        if (same(part.name, "..")) return error.InvalidInputPath;
        if (same(part.name, ".")) continue;
        const next = try current.openDir(io, part.name, .{ .follow_symlinks = false });
        current.close(io);
        current = next;
    }
    return current;
}
/// Match the V3 bundle CLI boundary: reject canonical descendants and aliases
/// of the source directory encountered while walking the output parent's chain.
fn outside(io: std.Io, source: std.Io.Dir, parent: std.Io.Dir) !void {
    var source_buffer: [4096]u8 = undefined;
    var parent_buffer: [4096]u8 = undefined;
    const source_path = source_buffer[0..try source.realPath(io, &source_buffer)];
    const parent_path = parent_buffer[0..try parent.realPath(io, &parent_buffer)];
    if (same(source_path, parent_path) or (parent_path.len > source_path.len and std.mem.startsWith(u8, parent_path, source_path) and parent_path[source_path.len] == '/')) return error.OutputInsideProject;
    const source_stat = try source.stat(io);
    var current = try parent.openDir(io, ".", .{ .follow_symlinks = false });
    defer current.close(io);
    for (0..256) |_| {
        if ((try current.stat(io)).inode == source_stat.inode) return error.OutputInsideProject;
        var path_buffer: [4096]u8 = undefined;
        const path = path_buffer[0..try current.realPath(io, &path_buffer)];
        if (same(path, "/")) return;
        const next = try current.openDir(io, "..", .{ .follow_symlinks = false });
        current.close(io);
        current = next;
    }
    return error.OutputParentDepthExceeded;
}
const Budget = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,
    fn allocator(self: *Budget) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn permits(self: *Budget, old: usize, size: usize) bool {
        return size <= allocator_budget and self.live - old <= allocator_budget - size;
    }
    fn account(self: *Budget, old: usize, size: usize) void {
        self.live = self.live - old + size;
        self.peak = @max(self.live, self.peak);
    }
    fn alloc(raw: *anyopaque, size: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(raw));
        if (!self.permits(0, size)) return null;
        const result = self.child.rawAlloc(size, alignment, ra) orelse return null;
        self.account(0, size);
        return result;
    }
    fn resize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, size: usize, ra: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(raw));
        if (!self.permits(memory.len, size) or !self.child.rawResize(memory, alignment, size, ra)) return false;
        self.account(memory.len, size);
        return true;
    }
    fn remap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, size: usize, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(raw));
        if (!self.permits(memory.len, size)) return null;
        const result = self.child.rawRemap(memory, alignment, size, ra) orelse return null;
        self.account(memory.len, size);
        return result;
    }
    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Budget = @ptrCast(@alignCast(raw));
        self.child.rawFree(memory, alignment, ra);
        self.account(memory.len, 0);
    }
};
const Receipt = struct {
    schema: []const u8 = "bugu.sme.graph-edge-edit-probe/v1",
    scope: []const u8 = "in_memory_document_transaction_and_source_snapshots_only",
    before_source_sha256: [64]u8,
    after_source_sha256: [64]u8,
    policy_sha256: [64]u8,
    before_source_bytes: usize,
    after_source_bytes: usize,
    before_revision: u64,
    after_edit_revision: u64,
    after_undo_revision: u64,
    after_redo_revision: u64,
    changed: bool = true,
    undo_exact: bool = true,
    redo_exact: bool = true,
    edit_history_entries: usize = 1,
    input_project_rechecked_before_publication: bool = true,
    input_policy_rechecked_before_publication: bool = true,
    source_saved: bool = false,
    history_persisted: bool = false,
    runtime_admission: bool = false,
};
const Protected = struct {
    allocator: std.mem.Allocator,
    root: std.Io.Dir,
    output_parent: std.Io.Dir,
    before: []const u8,
    policy: []const u8,
    policy_path: []const u8,
    fn verify(self: *const Protected, io: std.Io) !void {
        try outside(io, self.root, self.output_parent);
        const source = try reader.readFile(self.allocator, io, self.root, project.manifest_name, project.source_byte_limit);
        defer self.allocator.free(source);
        const policy = try reader.readFile(self.allocator, io, self.root, self.policy_path, wire.max_policy_bytes);
        defer self.allocator.free(policy);
        if (!same(source, self.before) or !same(policy, self.policy)) return error.ProtectedInputChanged;
    }
};
const Writer = struct {
    protected: Protected,
    after: []const u8,
    receipt: []const u8,
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *Writer = @ptrCast(@alignCast(raw));
        try self.protected.verify(io);
        const values = [_][]const u8{ self.protected.before, self.after, self.receipt };
        for (filenames, values) |name, bytes| {
            const file = try root.createFile(io, name, .{ .exclusive = true });
            defer file.close(io);
            try file.writeStreamingAll(io, bytes);
            try file.sync(io);
            const reread = try reader.readFile(self.protected.allocator, io, root, name, bytes.len);
            defer self.protected.allocator.free(reread);
            if (!same(bytes, reread)) return error.OutputReadbackMismatch;
        }
        var inventory = try root.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
        defer inventory.close(io);
        var iterator = inventory.iterate();
        var seen: u8 = 0;
        while (try iterator.next(io)) |entry| {
            if (entry.kind != .file) return error.UnexpectedProbeOutput;
            var found = false;
            for (filenames, 0..) |name, index| if (same(entry.name, name)) {
                const bit = @as(u8, 1) << @as(u3, @intCast(index));
                if (seen & bit != 0) return error.UnexpectedProbeOutput;
                seen |= bit;
                found = true;
                break;
            };
            if (!found) return error.UnexpectedProbeOutput;
        }
        if (seen != 7) return error.IncompleteProbeOutput;
        try self.protected.verify(io);
    }
};
const Failure = struct {
    stage: enum { arguments, inputs, edit, history, publish, final_input_check } = .arguments,
    publication: publication.PublicationStatus = .{},
    diagnostic: edit.Diagnostic = .{},
};
fn run(init: std.process.Init, allocator: std.mem.Allocator, failure: *Failure) !Receipt {
    var storage: [32 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, fixed.allocator());
    defer args.deinit();
    _ = args.skip();
    var input: ?[]const u8 = null;
    var policy_path: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var edge: ?[]const u8 = null;
    var expected_from: ?[]const u8 = null;
    var expected_to: ?[]const u8 = null;
    var from: ?[]const u8 = null;
    var to: ?[]const u8 = null;
    while (args.next()) |arg| {
        if (same(arg, "--project") and input == null) input = args.next() orelse return error.MissingArgument else if (same(arg, "--policy") and policy_path == null) policy_path = args.next() orelse return error.MissingArgument else if (same(arg, "--output-dir") and output == null) output = args.next() orelse return error.MissingArgument else if (same(arg, "--edge") and edge == null) edge = args.next() orelse return error.MissingArgument else if (same(arg, "--expected-from") and expected_from == null) expected_from = args.next() orelse return error.MissingArgument else if (same(arg, "--expected-to") and expected_to == null) expected_to = args.next() orelse return error.MissingArgument else if (same(arg, "--from") and from == null) from = args.next() orelse return error.MissingArgument else if (same(arg, "--to") and to == null) to = args.next() orelse return error.MissingArgument else return error.InvalidArgument;
    }
    if (input == null or policy_path == null or output == null or edge == null or expected_from == null or expected_to == null or from == null or to == null) return error.MissingArgument;
    for ([_][]const u8{ edge.?, expected_from.?, expected_to.?, from.?, to.? }) |id| if (id.len == 0 or id.len > 4095) return error.InvalidArgument;
    // Shared readFile enforces this again before every no-follow policy read.
    if (!reader.shared.validatePath(policy_path.?)) return error.InvalidProjectPath;
    failure.stage = .inputs;
    const root = try openDirectory(init.io, input.?);
    defer root.close(init.io);
    const path = output.?;
    if (path.len == 0 or path.len > 4096) return error.InvalidOutputPath;
    const parent_path = std.fs.path.dirname(path) orelse ".";
    const name = std.fs.path.basename(path);
    try project.validateComponent(name);
    const parent = try openDirectory(init.io, parent_path);
    defer parent.close(init.io);
    try outside(init.io, root, parent);
    if (parent.statFile(init.io, name, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
    const before = try reader.readFile(allocator, init.io, root, project.manifest_name, project.source_byte_limit);
    defer allocator.free(before);
    const policy = try reader.readFile(allocator, init.io, root, policy_path.?, wire.max_policy_bytes);
    defer allocator.free(policy);
    var doc = try work.Document.load(allocator, init.io, root, 1, .{});
    defer doc.deinit();
    try require(same(before, doc.source()) and !doc.dirty() and !doc.canUndo() and !doc.canRedo());
    const protected: Protected = .{ .allocator = allocator, .root = root, .output_parent = parent, .before = before, .policy = policy, .policy_path = policy_path.? };
    try protected.verify(init.io);
    const action: edit.Action = .{ .edge = edge.?, .expected_from = expected_from.?, .expected_to = expected_to.?, .new_from = from.?, .new_to = to.? };
    const initial_revision = doc.revision;
    failure.stage = .edit;
    if (!try edit.retarget(allocator, &doc, initial_revision, policy, .{ .expected_source_sha256 = edit.digest(before), .expected_policy_sha256 = edit.digest(policy) }, action, project.source_byte_limit, &failure.diagnostic)) return error.NoChangeToProbe;
    const edited_revision = doc.revision;
    const after = try allocator.dupe(u8, doc.source());
    defer allocator.free(after);
    try require(!same(before, after) and doc.dirty() and doc.undo_history.len == 1 and !doc.canRedo() and edited_revision == initial_revision + 1);
    failure.stage = .history;
    const undo = try doc.undo(doc.revision);
    const undone_revision = doc.revision;
    try require(undo and same(doc.source(), before) and !doc.dirty() and !doc.canUndo() and doc.canRedo() and undone_revision == edited_revision + 1);
    const redo = try doc.redo(doc.revision);
    try require(redo and same(doc.source(), after) and doc.dirty() and doc.undo_history.len == 1 and !doc.canRedo() and doc.revision == undone_revision + 1);
    try protected.verify(init.io);
    const receipt: Receipt = .{
        .before_source_sha256 = std.fmt.bytesToHex(edit.digest(before), .lower),
        .after_source_sha256 = std.fmt.bytesToHex(edit.digest(after), .lower),
        .policy_sha256 = std.fmt.bytesToHex(edit.digest(policy), .lower),
        .before_source_bytes = before.len,
        .after_source_bytes = after.len,
        .before_revision = initial_revision,
        .after_edit_revision = edited_revision,
        .after_undo_revision = undone_revision,
        .after_redo_revision = doc.revision,
    };
    var receipt_buffer: [receipt_capacity]u8 = undefined;
    var receipt_writer = std.Io.Writer.fixed(&receipt_buffer);
    // Action stays in the receipt for independent endpoint verification. The
    // returned summary owns its hash arrays and borrows only static strings.
    try std.json.Stringify.value(.{ .transaction = receipt, .action = action }, .{}, &receipt_writer);
    try receipt_writer.writeByte('\n');
    var writer: Writer = .{ .protected = protected, .after = after, .receipt = receipt_writer.buffered() };
    failure.stage = .publish;
    try publication.publish(init.io, parent, name, .{ .context = &writer, .write = Writer.write }, .none, &failure.publication);
    try require(failure.publication.payload_published and failure.publication.container_mode_at_acquisition == 0o700);
    failure.stage = .final_input_check;
    try protected.verify(init.io);
    return receipt;
}
pub fn main(init: std.process.Init) void {
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    var budget: Budget = .{ .child = heap.allocator() };
    var failure: Failure = .{};
    const receipt = run(init, budget.allocator(), &failure) catch |err| {
        const leaked = heap.deinit() == .leak or budget.live != 0;
        std.debug.print("graph-edge-edit-v3-probe.{s}: stage={s}, published={}, allocator_leak={}\n" ++ usage, .{ @errorName(err), @tagName(failure.stage), failure.publication.payload_published, leaked });
        std.process.exit(1);
    };
    if (heap.deinit() == .leak or budget.live != 0) {
        std.debug.print("graph-edge-edit-v3-probe: allocator leak\n", .{});
        std.process.exit(1);
    }
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(.{ .transaction = receipt, .inputs_unchanged_after_publication = true, .allocator_budget_bytes = allocator_budget, .peak_allocator_bytes = budget.peak, .cleanup_live_bytes = budget.live }, .{}, &writer) catch std.process.exit(1);
    writer.writeAll("\nsme-graph-edge-edit-v3-probe: PASS\n") catch std.process.exit(1);
    std.Io.File.stdout().writeStreamingAll(init.io, writer.buffered()) catch std.process.exit(1);
}
