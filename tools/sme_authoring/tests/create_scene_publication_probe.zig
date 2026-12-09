//! Test-only recipe preparation and five publication outcomes. No music Worker.
const std = @import("std");
const core = @import("sme-author-create-scene");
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
    if (!ok) return error.ScenePublicationInvariant;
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
fn execute(a: std.mem.Allocator, io: std.Io, source_root: []const u8, recipe_path: []const u8, out: []const u8, writer: *std.Io.Writer) !void {
    if (!cli.arguments.safePath(out, false) or !cli.arguments.safePath(recipe_path, false)) return error.InvalidArgument;
    var input = try cli.output.openRoot(io, .cwd(), source_root);
    defer input.deinit(io);
    const recipe = try reader.readFile(a, io, input.dir, recipe_path, core.max_recipe_bytes);
    defer a.free(recipe);
    var resolver: core.pipeline.media.DirectoryResolver = .{ .io = io, .dir = input.dir };
    var failure: core.Failure = .{};
    // Exactly one bounded real media preparation; no fresh audio is synthesized.
    var prepared = try core.prepare(a, recipe, resolver.resolver(), &failure);
    defer prepared.deinit();
    try require(prepared.summary.source_count == 16 and prepared.summary.source_bytes <= 16 * 1024 * 1024);
    const slash = std.mem.lastIndexOfScalar(u8, out, '/');
    const name = if (slash) |i| out[i + 1 ..] else out;
    var parent = try cli.output.openRoot(io, .cwd(), if (slash) |i| out[0..i] else ".");
    defer parent.deinit(io);
    try parent.dir.createDir(io, name, .default_dir);
    const root = try parent.dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
    defer root.close(io);
    var retained: usize = 0;
    for ([_]core.Fault{ .reserve, .file_write, .file_sync, .publish }, 0..) |fault, i| {
        var status: core.PublicationStatus = .{};
        var storage: [32]u8 = undefined;
        const destination = try std.fmt.bufPrint(&storage, "fault-{d}", .{i});
        prepared.publish(io, root, destination, fault, &status) catch |err| {
            try require(err == error.InjectedPublicationFailure or err == error.InjectedSceneCreateFailure);
            try require(!status.payload_published);
            if (fault == .reserve) try require(!status.container_retained and status.payload_cleanup == .not_needed) else {
                retained += 1;
                try require(status.container_retained and status.container_location == .unverified and status.payload_cleanup == .removed and status.container_mode_at_acquisition.? == 0o700);
            }
            try absent(io, root, destination);
            try emptyContainers(io, root, retained);
            try std.json.Stringify.value(.{ .case = i, .fault = @tagName(fault), .status = "expected_failure", .publication = status }, .{}, writer);
            try writer.writeByte('\n');
            continue;
        };
        return error.InjectedFailureNotObserved;
    }
    try root.createDir(io, "existing", .default_dir);
    const existing = try root.openDir(io, "existing", .{ .iterate = true, .follow_symlinks = false });
    defer existing.close(io);
    const sentinel = "preserve-existing-project-byte-for-byte\n";
    {
        const file = try existing.createFile(io, "sentinel.txt", .{ .exclusive = true });
        defer file.close(io);
        try file.writeStreamingAll(io, sentinel);
        try file.sync(io);
    }
    var status: core.PublicationStatus = .{};
    prepared.publish(io, root, "existing", .none, &status) catch |err| {
        try require(err == error.PathAlreadyExists and !status.payload_published and !status.container_retained);
        const after = try reader.readFile(a, io, existing, "sentinel.txt", sentinel.len);
        defer a.free(after);
        try require(std.mem.eql(u8, sentinel, after));
        var children = existing.iterate();
        const child = (try children.next(io)) orelse return error.MissingSentinel;
        try require(std.mem.eql(u8, child.name, "sentinel.txt") and child.kind == .file and (try children.next(io)) == null);
        try emptyContainers(io, root, retained);
        try std.json.Stringify.value(.{ .case = 4, .status = "existing_destination_preserved", .publication = status, .sentinel_bytes = sentinel.len, .summary = prepared.summary }, .{}, writer);
        try writer.writeByte('\n');
        return;
    };
    return error.ExistingDestinationOverwritten;
}
pub fn main(init: std.process.Init) !void {
    var arg_storage: [16384]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&arg_storage);
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, fixed.allocator());
    defer args.deinit();
    _ = args.skip();
    const source_root = args.next() orelse return error.InvalidArgument;
    const recipe_path = args.next() orelse return error.InvalidArgument;
    const out = args.next() orelse return error.InvalidArgument;
    if (args.next() != null) return error.InvalidArgument;
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    var tracked: Tracked = .{ .child = heap.allocator(), .limit = budget };
    var writer = std.Io.File.stdout().writerStreaming(init.io, &.{});
    execute(tracked.allocator(), init.io, source_root, recipe_path, out, &writer.interface) catch |err| {
        const leaked = heap.deinit() == .leak;
        if (leaked or tracked.live != 0) return error.SceneCreatePublicationAllocatorLeak;
        return err;
    };
    const leaked = heap.deinit() == .leak;
    if (tracked.live != 0 or tracked.budget_exhausted or leaked) return error.SceneCreatePublicationAllocatorLeak;
    try std.json.Stringify.value(.{ .schema = "bugu.sme.create-scene-publication-probe/v1", .status = "complete", .cases = 5, .ordinary_preparations = 1, .workers = 0, .allocator_budget_bytes = budget, .peak_allocator_bytes = tracked.peak, .cleanup_live_bytes = tracked.live }, .{}, &writer.interface);
    try writer.interface.writeAll("\nsme-create-scene-publication-probe: PASS\n");
    try writer.interface.flush();
}
