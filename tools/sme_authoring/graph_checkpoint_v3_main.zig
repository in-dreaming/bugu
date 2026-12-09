//! Strict opt-in editable V3 bridge. No legacy command dispatch is changed.
const std = @import("std");
const core = @import("sme-author-graph-project-v3");
const Arguments = struct { project: []const u8, plan: ?[]const u8, output: []const u8 };
fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn parseArguments(args: *std.process.Args.Iterator) !Arguments {
    _ = args.skip();
    var project: ?[]const u8 = null;
    var plan: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    while (args.next()) |flag| {
        const value = args.next() orelse return error.MissingArgument;
        if (same(flag, "--project") and project == null) project = value else if (same(flag, "--plan") and plan == null) plan = value else if (same(flag, "--output-dir") and output == null) output = value else return error.InvalidArgument;
    }
    return .{ .project = project orelse return error.MissingArgument, .plan = plan, .output = output orelse return error.MissingArgument };
}
const Budget = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,
    fn allocator(self: *Budget) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn permits(self: *Budget, old: usize, new: usize) bool {
        return new <= core.allocator_budget and self.live - old <= core.allocator_budget - new;
    }
    fn account(self: *Budget, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.live, self.peak);
    }
    fn alloc(raw: *anyopaque, size: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(raw));
        if (!self.permits(0, size)) return null;
        const out = self.child.rawAlloc(size, alignment, ra) orelse return null;
        self.account(0, size);
        return out;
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
        const out = self.child.rawRemap(memory, alignment, size, ra) orelse return null;
        self.account(memory.len, size);
        return out;
    }
    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Budget = @ptrCast(@alignCast(raw));
        self.child.rawFree(memory, alignment, ra);
        self.account(memory.len, 0);
    }
};
const Failure = struct { stage: enum { arguments, input, plan, snapshot, publish, build } = .arguments, publication: core.publication.PublicationStatus = .{}, compiler: core.producer.Failure = .{} };
fn run(init: std.process.Init, a: std.mem.Allocator, output: *std.Io.Writer, failure: *Failure) !void {
    var argument_bytes: [32 * 1024]u8 = undefined;
    var arguments = std.heap.FixedBufferAllocator.init(&argument_bytes);
    var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, arguments.allocator());
    defer iterator.deinit();
    const args = try parseArguments(&iterator);
    failure.stage = .input;
    const root = try core.openAbsoluteDirectory(init.io, args.project);
    defer root.close(init.io);
    var state = try core.open(a, init.io, root);
    defer state.deinit();
    var plan_parent: ?std.Io.Dir = null;
    defer if (plan_parent) |dir| dir.close(init.io);
    var plan_bytes: ?[]u8 = null;
    defer if (plan_bytes) |bytes| a.free(bytes);
    var plan_leaf: ?[]const u8 = null;
    if (args.plan) |path| {
        failure.stage = .plan;
        if (path.len < 2 or path.len > 4096 or path[0] != '/') return error.AbsolutePathRequired;
        const split = std.mem.lastIndexOfScalar(u8, path, '/').?;
        plan_parent = try core.openAbsoluteDirectory(init.io, if (split == 0) "/" else path[0..split]);
        plan_leaf = path[split + 1 ..];
        try core.project.validateComponent(plan_leaf.?);
        plan_bytes = try core.producer.readFile(a, init.io, plan_parent.?, plan_leaf.?, core.max_plan_bytes);
        const parsed_plan = try core.parsePlan(a, plan_bytes.?);
        defer parsed_plan.deinit();
        if (parsed_plan.value.route != null) return error.CheckpointRouteNotAllowed;
        try state.apply(init.io, plan_bytes.?);
        state.plan_guard = .{ .root = plan_parent.?, .path = plan_leaf.?, .bytes = plan_bytes.? };
        const after = try core.producer.readFile(a, init.io, plan_parent.?, plan_leaf.?, core.max_plan_bytes);
        defer a.free(after);
        if (!same(after, plan_bytes.?)) return error.ProtectedPlanChanged;
    }
    const path = args.output;
    if (path.len < 2 or path.len > 4096 or path[0] != '/' or path[path.len - 1] == '/') return error.AbsolutePathRequired;
    const split = std.mem.lastIndexOfScalar(u8, path, '/').?;
    const parent = try core.openAbsoluteDirectory(init.io, if (split == 0) "/" else path[0..split]);
    defer parent.close(init.io);
    const name = path[split + 1 ..];
    try core.project.validateComponent(name);
    if (parent.statFile(init.io, name, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
    failure.stage = .publish;
    const receipt = try state.checkpoint(init.io, parent, name, .none, &failure.publication, &failure.compiler);
    try std.json.Stringify.value(receipt, .{}, output);
    try output.writeByte('\n');
}

pub fn main(init: std.process.Init) void {
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    var budget: Budget = .{ .child = heap.allocator() };
    var failure: Failure = .{};
    var bytes: [core.max_output_bytes]u8 = undefined;
    var output = std.Io.Writer.fixed(&bytes);
    run(init, budget.allocator(), &output, &failure) catch |err| {
        const leaked = heap.deinit() == .leak or budget.live != 0;
        std.debug.print("graph-checkpoint-v3.{s}: stage={s}, compiler_stage={s}, published={}, allocator_leak={}\nUsage: --project <absolute-v3-dir> [--plan <absolute-file>] --output-dir <fresh-absolute-dir>\n", .{ @errorName(err), @tagName(failure.stage), @tagName(failure.compiler.stage), failure.publication.payload_published, leaked });
        std.process.exit(1);
    };
    if (heap.deinit() == .leak or budget.live != 0) {
        std.debug.print("graph-checkpoint-v3: allocator leak\n", .{});
        std.process.exit(1);
    }
    std.Io.File.stdout().writeStreamingAll(init.io, output.buffered()) catch std.process.exit(1);
}
