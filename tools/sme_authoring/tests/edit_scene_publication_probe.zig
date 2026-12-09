//! Owned-fixture edit publication failures: one capture, at most two builds.
//! No Music Worker. Only the explicitly supplied disposable input is mutated.
const std = @import("std");
const core = @import("sme-author-edit-scene");
const reader = @import("sme-author-scene-bundle");
const cli = @import("sme-authoring-cli");
const budget: usize = 512 * 1024 * 1024;
const Tracked = struct {
    child: std.mem.Allocator,
    // Counts only requests routed through this supplied allocator, not C/OS
    // allocation or unrelated allocator instances.
    calls: u64 = 0,
    live: usize = 0,
    peak: usize = 0,
    measuring: bool = false,
    measured_peak: usize = 0,
    limit: ?usize = null,
    budget_exhausted: bool = false,
    fn permits(self: *Tracked, old: usize, new: usize) bool {
        const limit = self.limit orelse return true;
        const retained = self.live - old;
        if (retained > limit or new > limit - retained) {
            self.budget_exhausted = true;
            return false;
        }
        return true;
    }
    fn allocator(self: *Tracked) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn grow(self: *Tracked, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
        if (self.measuring) self.measured_peak = @max(self.measured_peak, self.live);
    }
    fn alloc(raw: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (!self.permits(0, n)) return null;
        const result = self.child.rawAlloc(n, alignment, ra) orelse return null;
        self.grow(0, n);
        return result;
    }
    fn resize(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (!self.permits(mem.len, n)) return false;
        if (!self.child.rawResize(mem, alignment, n, ra)) return false;
        self.grow(mem.len, n);
        return true;
    }
    fn remap(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (!self.permits(mem.len, n)) return null;
        const result = self.child.rawRemap(mem, alignment, n, ra) orelse return null;
        self.grow(mem.len, n);
        return result;
    }
    fn free(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.child.rawFree(mem, alignment, ra);
        self.grow(mem.len, 0);
    }
};

fn require(ok: bool) !void {
    if (!ok) return error.SceneEditPublicationInvariant;
}
fn absent(io: std.Io, root: std.Io.Dir, name: []const u8) !void {
    if (root.statFile(io, name, .{ .follow_symlinks = false })) |_| return error.UnexpectedPublishedOutput else |err| if (err != error.FileNotFound) return err;
}
fn emptyContainers(io: std.Io, root: std.Io.Dir, expected: usize) !void {
    var entries = root.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, ".sme-import-")) continue;
        try require(entry.kind == .directory);
        const container = try root.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
        defer container.close(io);
        var children = container.iterate();
        try require((try children.next(io)) == null);
        count += 1;
    }
    try require(count == expected);
}
fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn descendant(path: []const u8, parent: []const u8) bool {
    return same(path, parent) or (std.mem.startsWith(u8, path, parent) and path.len > parent.len and path[parent.len] == '/');
}
fn rewriteOwned(io: std.Io, root: std.Io.Dir, data: []const u8) !void {
    const stat = try root.statFile(io, "project.toml", .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.InvalidOwnedFixture;
    const file = try root.createFile(io, "project.toml", .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
    try file.sync(io);
}
fn verifyCaptured(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, p: *const core.PreparedResult) !void {
    const fixed = [_]struct { path: []const u8, bytes: []const u8 }{
        .{ .path = "project.toml", .bytes = p.before },       .{ .path = "source-provenance.json", .bytes = p.parent_bytes },
        .{ .path = "scene-author-v1.json", .bytes = p.spec }, .{ .path = "scene-script.json", .bytes = p.script },
    };
    for (fixed) |item| {
        const data = try reader.readFile(a, io, root, item.path, item.bytes.len);
        defer a.free(data);
        try require(same(data, item.bytes));
    }
    for (p.media) |item| {
        const data = try reader.readFile(a, io, root, item.path, item.bytes.len);
        defer a.free(data);
        try require(same(data, item.bytes));
    }
    for (p.history) |item| {
        const data = try reader.readFile(a, io, root, item.path, item.bytes.len);
        defer a.free(data);
        try require(same(data, item.bytes));
    }
}
fn capturedInventory(a: std.mem.Allocator, p: *const core.PreparedResult, writer: *std.Io.Writer) !void {
    const Fact = struct { path: []const u8, bytes: usize, sha256: [64]u8 };
    var facts: std.ArrayList(Fact) = .empty;
    defer facts.deinit(a);
    const fixed = [_]struct { path: []const u8, bytes: []const u8 }{
        .{ .path = "project.toml", .bytes = p.before },       .{ .path = "source-provenance.json", .bytes = p.parent_bytes },
        .{ .path = "scene-author-v1.json", .bytes = p.spec }, .{ .path = "scene-script.json", .bytes = p.script },
    };
    for (fixed) |item| try facts.append(a, .{ .path = item.path, .bytes = item.bytes.len, .sha256 = reader.hash(item.bytes) });
    for (p.media) |item| try facts.append(a, .{ .path = item.path, .bytes = item.bytes.len, .sha256 = reader.hash(item.bytes) });
    for (p.history) |item| try facts.append(a, .{ .path = item.path, .bytes = item.bytes.len, .sha256 = reader.hash(item.bytes) });
    try std.json.Stringify.value(.{ .schema = "bugu.sme.edit-scene-probe-input/v1", .prepare_input_inventory = facts.items, .scope = "protected_project_inputs; driver additionally binds complete directory inventory" }, .{}, writer);
    try writer.writeByte('\n');
}
fn savedReceipt(a: std.mem.Allocator, p: *const core.PreparedResult) !void {
    try require(p.receipt.len > 0 and p.receipt.len <= core.max_receipt_bytes and p.summary.receipt_sha256 != null);
    try require(same(&reader.hash(p.receipt), &p.summary.receipt_sha256.?));
    const parsed = try std.json.parseFromSlice(std.json.Value, a, p.receipt, .{ .duplicate_field_behavior = .@"error" });
    defer parsed.deinit();
    const value = parsed.value;
    try require(value == .object);
    const schema = value.object.get("schema") orelse return error.MissingReceipt;
    const saved = value.object.get("draft_saved") orelse return error.MissingReceipt;
    const builds = value.object.get("pipeline_builds") orelse return error.MissingReceipt;
    const actions = value.object.get("actions") orelse return error.MissingReceipt;
    try require(schema == .string and same(schema.string, "bugu.sme.scene-edit-receipt/v1") and saved == .bool and saved.bool and builds == .integer and builds.integer == 2 and actions == .array and actions.array.items.len == p.plan.actions.len);
    const last = actions.array.items[actions.array.items.len - 1];
    try require(last == .object);
    const op = last.object.get("operation") orelse return error.MissingReceipt;
    const last_saved = last.object.get("draft_saved") orelse return error.MissingReceipt;
    const validated = last.object.get("validated") orelse return error.MissingReceipt;
    try require(op == .string and same(op.string, "save") and last_saved == .bool and last_saved.bool and validated == .bool and validated.bool);
}
fn execute(a: std.mem.Allocator, io: std.Io, input_path: []const u8, plan_path: []const u8, out: []const u8, expected: []const u8, writer: *std.Io.Writer) !usize {
    if (!cli.arguments.safePath(input_path, false) or !cli.arguments.safePath(plan_path, false) or !cli.arguments.safePath(out, false) or !same(std.fs.path.basename(input_path), "probe-input") or descendant(out, input_path) or descendant(input_path, out) or descendant(plan_path, input_path) or descendant(plan_path, out) or expected.len != 64) return error.InvalidArgument;
    var input = try cli.output.openRoot(io, .cwd(), input_path);
    defer input.deinit(io);
    const plan = try reader.readFile(a, io, .cwd(), plan_path, core.max_plan_bytes);
    defer a.free(plan);
    const before = try reader.readFile(a, io, input.dir, "project.toml", core.max_project_bytes);
    defer a.free(before);
    try require(same(&reader.hash(before), expected));
    var failure: core.Failure = .{};
    // Exactly one capture, with no media build; only case 3 may execute two builds.
    var prepared = try core.prepare(a, io, input.dir, plan, &failure);
    defer prepared.deinit();
    try require(same(before, prepared.before) and prepared.summary.pipeline_builds == 0 and !prepared.summary.draft_saved);
    var validate_count: usize = 0;
    for (prepared.plan.actions) |action| if (action.operation == .validate) {
        validate_count += 1;
    };
    try require(validate_count == 1);
    try capturedInventory(a, &prepared, writer);
    const slash = std.mem.lastIndexOfScalar(u8, out, '/');
    const name = if (slash) |i| out[i + 1 ..] else out;
    var parent = try cli.output.openRoot(io, .cwd(), if (slash) |i| out[0..i] else ".");
    defer parent.deinit(io);
    try parent.dir.createDir(io, name, .default_dir);
    const root = try parent.dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
    defer root.close(io);
    const changed = try a.dupe(u8, before);
    defer a.free(changed);
    const space = std.mem.indexOf(u8, changed, " = ") orelse return error.ExpectedCanonicalWhitespace;
    changed[space] = '\t';
    try rewriteOwned(io, input.dir, changed);
    var status: core.PublicationStatus = .{};
    failure = .{};
    if (prepared.publish(io, root, "conflict", .none, &status, &failure)) |_| return error.ExpectedInputConflict else |err| {
        try require(err == error.ProtectedInputChanged and prepared.summary.pipeline_builds == 0 and !failure.original_modified and !failure.draft_saved and !failure.project_published and !status.payload_published and !status.container_retained);
        try absent(io, root, "conflict");
        try emptyContainers(io, root, 0);
        const observed = try reader.readFile(a, io, input.dir, "project.toml", core.max_project_bytes);
        defer a.free(observed);
        // Restore only our exact known mutation. Any unexpected writer wins:
        // stop and retain the scene rather than overwriting different bytes.
        try require(same(observed, changed));
        try std.json.Stringify.value(.{ .case = 0, .status = "protected_input_conflict_preserved", .mutation_actor = "owned_test_fixture_only", .original_modified_scope = "core operation; fixture mutation is explicit", .error_name = @errorName(err), .mutated_project_sha256 = reader.hash(observed), .pipeline_builds = prepared.summary.pipeline_builds, .original_modified = failure.original_modified, .draft_saved = failure.draft_saved, .project_published = failure.project_published, .publication = status }, .{}, writer);
        try writer.writeByte('\n');
    }
    try rewriteOwned(io, input.dir, before);
    try verifyCaptured(a, io, input.dir, &prepared);
    try root.createDir(io, "existing", .default_dir);
    const existing = try root.openDir(io, "existing", .{ .iterate = true, .follow_symlinks = false });
    defer existing.close(io);
    const sentinel = "preserve-existing-edit-destination\n";
    {
        const file = try existing.createFile(io, "sentinel.txt", .{ .exclusive = true });
        defer file.close(io);
        try file.writeStreamingAll(io, sentinel);
        try file.sync(io);
    }
    status = .{};
    failure = .{};
    if (prepared.publish(io, root, "existing", .none, &status, &failure)) |_| return error.ExistingDestinationOverwritten else |err| {
        try require(err == error.PathAlreadyExists and prepared.summary.pipeline_builds == 0 and !failure.original_modified and !failure.draft_saved and !failure.project_published and !status.payload_published and !status.container_retained);
        const data = try reader.readFile(a, io, existing, "sentinel.txt", sentinel.len);
        defer a.free(data);
        try require(same(data, sentinel));
        var children = existing.iterate();
        const child = (try children.next(io)) orelse return error.MissingSentinel;
        try require(same(child.name, "sentinel.txt") and child.kind == .file and (try children.next(io)) == null);
        try emptyContainers(io, root, 0);
        try std.json.Stringify.value(.{ .case = 1, .status = "existing_destination_preserved", .error_name = @errorName(err), .pipeline_builds = prepared.summary.pipeline_builds, .publication = status }, .{}, writer);
        try writer.writeByte('\n');
    }
    status = .{};
    failure = .{};
    if (prepared.publish(io, root, "saved-unpublished", .publish, &status, &failure)) |_| return error.ExpectedPublishFault else |err| {
        try require(err == error.InjectedPublicationFailure and prepared.summary.pipeline_builds == 2 and prepared.summary.draft_saved and !prepared.summary.project_published and !prepared.summary.original_modified and failure.draft_saved and !failure.project_published and !failure.original_modified);
        try require(status.container_retained and status.container_location == .unverified and status.container_mode_at_acquisition == 0o700 and !status.payload_published and status.payload_cleanup == .removed);
        try absent(io, root, "saved-unpublished");
        try emptyContainers(io, root, 1);
        try verifyCaptured(a, io, input.dir, &prepared);
        try savedReceipt(a, &prepared);
        try std.json.Stringify.value(.{ .case = 2, .status = "private_draft_saved_publish_failed", .error_name = @errorName(err), .summary = prepared.summary, .publication = status, .restored_project_sha256 = reader.hash(before), .saved_receipt_verified = true }, .{}, writer);
        try writer.writeByte('\n');
        try writer.writeAll(prepared.receipt);
        try writer.writeByte('\n');
    }
    return prepared.summary.pipeline_builds;
}
pub fn main(init: std.process.Init) !void {
    var storage: [16384]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&storage);
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, fixed.allocator());
    defer args.deinit();
    _ = args.skip();
    const input = args.next() orelse return error.InvalidArgument;
    const plan = args.next() orelse return error.InvalidArgument;
    const out = args.next() orelse return error.InvalidArgument;
    const expected = args.next() orelse return error.InvalidArgument;
    if (args.next() != null) return error.InvalidArgument;
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    var tracked: Tracked = .{ .child = heap.allocator(), .limit = budget };
    var writer = std.Io.File.stdout().writerStreaming(init.io, &.{});
    const actual_builds = execute(tracked.allocator(), init.io, input, plan, out, expected, &writer.interface) catch |err| {
        const leaked = heap.deinit() == .leak;
        if (leaked or tracked.live != 0) return error.SceneEditPublicationAllocatorLeak;
        return err;
    };
    const leaked = heap.deinit() == .leak;
    if (tracked.live != 0 or tracked.budget_exhausted or leaked) return error.SceneEditPublicationAllocatorLeak;
    try std.json.Stringify.value(.{ .schema = "bugu.sme.edit-scene-publication-probe/v1", .status = "complete", .cases = 3, .ordinary_preparations = 1, .pipeline_builds = actual_builds, .workers = 0, .allocator_budget_bytes = budget, .peak_allocator_bytes = tracked.peak, .cleanup_live_bytes = tracked.live }, .{}, &writer.interface);
    try writer.interface.writeAll("\nsme-edit-scene-publication-probe: PASS\n");
    try writer.interface.flush();
}
