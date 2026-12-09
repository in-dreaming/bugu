//! Test-only real author build and six publication outcomes. No runtime/Worker.
const std = @import("std");
const core = @import("sme-author-scene-bundle");
const project = @import("sme-author-project");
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

fn require(ok: bool) !void { if (!ok) return error.ScenePublicationInvariant; }
fn absent(io: std.Io, root: std.Io.Dir, name: []const u8) !void {
    if (root.statFile(io, name, .{ .follow_symlinks = false })) |_| return error.UnexpectedPublishedOutput else |err| if (err != error.FileNotFound) return err;
}
fn emptyContainers(io: std.Io, root: std.Io.Dir, expected: usize) !void {
    var entries = root.iterate(); var count: usize = 0;
    while (try entries.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, ".sme-import-")) continue;
        try require(entry.kind == .directory);
        var container = try root.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
        defer container.close(io);
        var children = container.iterate();
        try require((try children.next(io)) == null);
        count += 1;
    }
    try require(count == expected);
}
fn execute(a: std.mem.Allocator, io: std.Io, project_path: []const u8, spec: []const u8, out: []const u8, writer: *std.Io.Writer) !void {
    if (!cli.arguments.safePath(out, false) or !cli.arguments.safePath(spec, false)) return error.InvalidArgument;
    var input = try cli.output.openRoot(io, .cwd(), project_path); defer input.deinit(io);
    var source = try project.read(a, io, input.dir); defer source.deinit();
    var failure: core.Failure = .{};
    // Exactly one ordinary compiler/media build, reused below without rebuilding.
    var bundle = try core.prepare(a, io, input.dir, &source, spec, &failure); defer bundle.deinit();
    const slash = std.mem.lastIndexOfScalar(u8, out, '/');
    const name = if (slash) |i| out[i+1..] else out;
    var parent = try cli.output.openRoot(io, .cwd(), if (slash) |i| out[0..i] else "."); defer parent.deinit(io);
    try parent.dir.createDir(io, name, .default_dir);
    var root = try parent.dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }); defer root.close(io);
    var retained: usize = 0;
    for ([_]core.Fault{ .reserve, .file_write, .file_sync, .publish }, 0..) |fault, i| {
        var status: core.publication.PublicationStatus = .{};
        var leaf: [32]u8 = undefined;
        const destination = try std.fmt.bufPrint(&leaf, "fault-{d}", .{i});
        bundle.publish(io, root, destination, fault, &status) catch |err| {
            try require(err == error.InjectedPublicationFailure or err == error.InjectedSceneOutputFailure);
            try require(!status.payload_published);
            if (fault == .reserve) {
                try require(!status.container_retained and status.payload_cleanup == .not_needed);
            } else {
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
    var status: core.publication.PublicationStatus = .{};
    try bundle.publish(io, root, "success", .none, &status);
    retained += 1;
    try require(status.payload_published and status.container_retained and status.payload_cleanup == .not_needed);
    var success = try root.openDir(io, "success", .{ .follow_symlinks = false }); defer success.close(io);
    const inspected = try core.inspect(a, io, success, &failure);
    const expected = bundle.summary();
    try require(std.mem.eql(u8, &inspected.manifest_sha256, &expected.manifest_sha256));
    try emptyContainers(io, root, retained);
    try std.json.Stringify.value(.{ .case = 4, .status = "published_and_inspected", .publication = status, .summary = inspected }, .{}, writer);
    try writer.writeByte('\n');
    var duplicate: core.publication.PublicationStatus = .{};
    bundle.publish(io, root, "success", .none, &duplicate) catch |err| {
        try require(err == error.PathAlreadyExists and !duplicate.payload_published and !duplicate.container_retained);
        const after = try core.inspect(a, io, success, &failure);
        try require(std.mem.eql(u8, &after.manifest_sha256, &expected.manifest_sha256));
        try emptyContainers(io, root, retained);
        try std.json.Stringify.value(.{ .case = 5, .status = "existing_destination_preserved", .publication = duplicate }, .{}, writer);
        try writer.writeByte('\n');
        return;
    };
    return error.ExistingDestinationOverwritten;
}
pub fn main(init: std.process.Init) !void {
    // Argument conversion is separately bounded; all author allocations use tracked.
    var storage: [16384]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&storage);
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, fixed.allocator()); defer args.deinit(); _ = args.skip();
    const project_path = args.next() orelse return error.InvalidArgument;
    const spec = args.next() orelse return error.InvalidArgument;
    const out = args.next() orelse return error.InvalidArgument;
    if (args.next() != null) return error.InvalidArgument;
    var tracked: Tracked = .{ .child = init.gpa, .limit = budget };
    var writer = std.Io.File.stdout().writerStreaming(init.io, &.{});
    try execute(tracked.allocator(), init.io, project_path, spec, out, &writer.interface);
    if (tracked.live != 0 or tracked.budget_exhausted) return error.ScenePublicationAllocatorLeak;
    try std.json.Stringify.value(.{ .schema = "bugu.sme.scene-publication-probe/v1", .status = "complete", .cases = 6, .ordinary_builds = 1, .workers = 0, .allocator_budget_bytes = budget, .peak_allocator_bytes = tracked.peak, .cleanup_live_bytes = tracked.live }, .{}, &writer.interface);
    try writer.interface.writeAll("\nsme-scene-publication-probe: PASS\n");
    try writer.interface.flush();
}
