//! Standalone, explicit V3 producer. Never upgrades or writes the source project.
const std = @import("std");
const core = @import("sme-author-graph-bundle-v3");
const project = @import("sme-author-project");
fn openDirectory(io: std.Io, path: []const u8) !std.Io.Dir {
    if (path.len == 0 or path.len > 4096) return error.InvalidInputPath;
    var parts = std.fs.path.componentIterator(path);
    var current = try std.Io.Dir.cwd().openDir(io, parts.root() orelse ".", .{ .follow_symlinks = false });
    errdefer current.close(io);
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part.name, "..")) return error.InvalidInputPath;
        if (std.mem.eql(u8, part.name, ".")) continue;
        const next = try current.openDir(io, part.name, .{ .follow_symlinks = false });
        current.close(io);
        current = next;
    }
    return current;
}
fn outside(io: std.Io, source: std.Io.Dir, parent: std.Io.Dir) !void {
    var s: [4096]u8 = undefined;
    var p: [4096]u8 = undefined;
    const sp = s[0..try source.realPath(io, &s)];
    const pp = p[0..try parent.realPath(io, &p)];
    if (std.mem.eql(u8, sp, pp) or (pp.len > sp.len and std.mem.startsWith(u8, pp, sp) and pp[sp.len] == '/')) return error.OutputInsideProject;
    const stat = try source.stat(io);
    var current = try parent.openDir(io, ".", .{ .follow_symlinks = false });
    defer current.close(io);
    for (0..256) |_| {
        if ((try current.stat(io)).inode == stat.inode) return error.OutputInsideProject;
        var b: [4096]u8 = undefined;
        const path = b[0..try current.realPath(io, &b)];
        if (std.mem.eql(u8, path, "/")) return;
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
    fn permits(self: *Budget, old: usize, n: usize) bool {
        return n <= 512 * 1024 * 1024 and self.live - old <= 512 * 1024 * 1024 - n;
    }
    fn account(self: *Budget, old: usize, n: usize) void {
        self.live = self.live - old + n;
        self.peak = @max(self.live, self.peak);
    }
    fn alloc(p: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(p));
        if (!self.permits(0, n)) return null;
        const r = self.child.rawAlloc(n, alignment, ra) orelse return null;
        self.account(0, n);
        return r;
    }
    fn resize(p: *anyopaque, m: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(p));
        if (!self.permits(m.len, n) or !self.child.rawResize(m, alignment, n, ra)) return false;
        self.account(m.len, n);
        return true;
    }
    fn remap(p: *anyopaque, m: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(p));
        if (!self.permits(m.len, n)) return null;
        const r = self.child.rawRemap(m, alignment, n, ra) orelse return null;
        self.account(m.len, n);
        return r;
    }
    fn free(p: *anyopaque, m: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Budget = @ptrCast(@alignCast(p));
        self.child.rawFree(m, alignment, ra);
        self.account(m.len, 0);
    }
};
fn run(init: std.process.Init, a: std.mem.Allocator, failure: *core.Failure) !core.Summary {
    var storage: [32 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, fixed.allocator());
    defer args.deinit();
    _ = args.skip();
    var input: ?[]const u8 = null;
    var policy: ?[]const u8 = null;
    var route: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--project") and input == null) input = args.next() orelse return error.MissingArgument else if (std.mem.eql(u8, arg, "--policy") and policy == null) policy = args.next() orelse return error.MissingArgument else if (std.mem.eql(u8, arg, "--route") and route == null) route = args.next() orelse return error.MissingArgument else if (std.mem.eql(u8, arg, "--output-dir") and output == null) output = args.next() orelse return error.MissingArgument else return error.InvalidArgument;
    }
    if (input == null or policy == null or output == null) return error.MissingArgument;
    const root = try openDirectory(init.io, input.?);
    defer root.close(init.io);
    const path = output.?;
    if (path.len == 0 or path.len > 4096 or path[path.len - 1] == '/') return error.InvalidOutputPath;
    const parent_path = std.fs.path.dirname(path) orelse ".";
    const name = std.fs.path.basename(path);
    try project.validateComponent(name);
    const parent = try openDirectory(init.io, parent_path);
    defer parent.close(init.io);
    try outside(init.io, root, parent);
    if (parent.statFile(init.io, name, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
    const text = try core.readFile(a, init.io, root, project.manifest_name, project.source_byte_limit);
    defer a.free(text);
    var parsed = try project.parse(a, text);
    defer parsed.deinit();
    for (parsed.metadata()) |entry| if (std.mem.eql(u8, entry.id, "bugu.fixed-sidechain.v1")) return error.SidechainRequiresExplicitBundle;
    for (parsed.metadata()) |entry| if (std.mem.eql(u8, entry.id, "bugu.stinger-overlay.v1")) return error.OverlayRequiresExplicitBundle;
    var bundle = try core.prepare(a, init.io, root, &parsed, policy.?, route, failure);
    defer bundle.deinit();
    try core.verifyProjectInputs(a, init.io, root, &bundle, policy.?, route);
    failure.stage = .publish;
    var status: core.publication.PublicationStatus = .{};
    try bundle.publish(init.io, parent, name, .none, &status);
    if (!status.payload_published or status.container_mode_at_acquisition != 0o700) return error.PublicationNotVerified;
    return bundle.summary();
}
pub fn main(init: std.process.Init) void {
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    var budget: Budget = .{ .child = heap.allocator() };
    var failure: core.Failure = .{};
    const summary = run(init, budget.allocator(), &failure) catch |err| {
        const leak = heap.deinit() == .leak or budget.live != 0;
        std.debug.print("graph-bundle-v3.{s}: stage={s}, field={s}, code={s}, allocator_leak={}\nUsage: --project <dir> --policy <relative.json> [--route <relative.json>] --output-dir <fresh-directory>\n", .{ @errorName(err), @tagName(failure.stage), failure.detail.path(), failure.detail.code, leak });
        std.process.exit(1);
    };
    if (heap.deinit() == .leak or budget.live != 0) {
        std.debug.print("graph-bundle-v3 allocator leak\n", .{});
        std.process.exit(1);
    }
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(summary, .{}, &writer) catch std.process.exit(1);
    writer.writeByte('\n') catch std.process.exit(1);
    std.Io.File.stdout().writeStreamingAll(init.io, writer.buffered()) catch std.process.exit(1);
}
