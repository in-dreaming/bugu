//! Strict opt-in editable V3 bridge. No legacy command dispatch is changed.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("sme-author-graph-project-v3");
const Operation = enum { init, read, apply, preview, save, build, @"provision-private-root" };
const windows = core.windows_writer;
const ordinary_windows = builtin.os.tag == .windows and !core.authored_scene_author_v1 and !core.constant_tempo_stinger_v1 and !core.constant_tempo_stinger_sidechain_v1;
const root_module = @import("root");
const windows_fault_probe = if (@hasDecl(root_module, "windows_publication_fault_probe")) root_module.windows_publication_fault_probe else false;
const Arguments = struct { operation: Operation, project: ?[]const u8, plan: ?[]const u8, policy: ?[]const u8, output: ?[]const u8, windows_private: bool, fault: windows.Fault };
fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn parseArguments(args: *std.process.Args.Iterator) !Arguments {
    _ = args.skip();
    var operation: ?Operation = null;
    var project: ?[]const u8 = null;
    var plan: ?[]const u8 = null;
    var policy: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var windows_private = false;
    var fault: ?windows.Fault = null;
    while (args.next()) |flag| {
        const value = args.next() orelse return error.MissingArgument;
        if (same(flag, "--operation") and operation == null) operation = std.meta.stringToEnum(Operation, value) orelse return error.InvalidOperation else if (same(flag, "--project") and project == null) project = value else if (same(flag, "--plan") and plan == null) plan = value else if (same(flag, "--policy") and policy == null) policy = value else if (same(flag, "--output-dir") and output == null) output = value else if (same(flag, "--windows-private-output") and !windows_private and same(value, "v1")) windows_private = true else if (windows_fault_probe and same(flag, "--test-publication-fault") and fault == null) fault = std.meta.stringToEnum(windows.Fault, value) orelse return error.InvalidArgument else return error.InvalidArgument;
    }
    const op = operation orelse return error.MissingArgument;
    const provision = op == .@"provision-private-root";
    if ((op == .init) != (policy != null) or (op == .init and plan != null) or ((op == .init or op == .save or op == .build or provision) != (output != null))) return error.InvalidArgument;
    if (provision and (project != null or plan != null or !windows_private)) return error.InvalidArgument;
    if (!provision and project == null) return error.MissingArgument;
    if (windows_private and (!ordinary_windows or (op != .init and op != .save and op != .build and !provision))) return error.UnsupportedWindowsPublication;
    if (fault != null and (!windows_private or provision)) return error.InvalidArgument;
    if (core.authored_scene_author_v1 and op == .build) return error.AuthoredSceneRequiresExplicitBundle;
    if (op == .apply and plan == null) return error.MissingArgument;
    return .{ .operation = op, .project = project, .plan = plan, .policy = policy, .output = output, .windows_private = windows_private, .fault = fault orelse .none };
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
const Failure = struct { stage: enum { arguments, input, plan, snapshot, publish, build } = .arguments, publication: core.publication.PublicationStatus = .{}, compiler: core.producer.Failure = .{}, windows_outcome: ?windows.Outcome = null };
fn writeBuildSummary(state: *const core.State, summary: core.producer.Summary, output: *std.Io.Writer) !void {
    try std.json.Stringify.value(.{ .schema = summary.schema, .scope = summary.scope, .bank_sha256 = summary.bank_sha256, .policy_sha256 = summary.policy_sha256, .script_sha256 = summary.script_sha256, .preview_provenance_sha256 = summary.preview_provenance_sha256, .manifest_sha256 = summary.manifest_sha256, .state_count = summary.state_count, .edge_count = summary.edge_count, .route_state_count = summary.route_state_count, .route_edge_count = summary.route_edge_count, .bank_bytes = summary.bank_bytes, .project_sha256 = core.Hash.of(state.doc.source()), .document_revision = state.doc.revision }, .{}, output);
}
fn runWindows(init: std.process.Init, a: std.mem.Allocator, output: *std.Io.Writer, failure: *Failure, args: Arguments) !void {
    // This path has a separate terminal contract from the Linux boolean.
    failure.windows_outcome = .{};
    failure.stage = .input;
    const split = try core.project.splitNativeAbsoluteFile(args.output.?);
    var dest_chain = try windows.Chain.acquire(split.parent);
    defer dest_chain.deinit();
    if (args.operation == .@"provision-private-root") {
        const policy = windows.c.bugu_writer_policy_new() orelse return error.PrivatePolicyInitFailed;
        defer windows.c.bugu_writer_policy_free(policy);
        failure.stage = .publish;
        // Bootstrap itself may have created a directory before postcheck.
        failure.windows_outcome.?.state = .unknown;
        try windows.provision(policy, &dest_chain, split.leaf);
        failure.windows_outcome.?.state = .published;
        try std.json.Stringify.value(.{ .schema = "bugu.sme.windows-private-output-root/v1", .provisioned = true }, .{}, output);
        try output.writeByte('\n');
        return;
    }
    try core.project.validateNativeAbsolutePath(args.project.?);
    var source_chain = try windows.Chain.acquire(args.project.?);
    defer source_chain.deinit();
    try windows.Chain.requireDisjoint(&source_chain, &dest_chain, source_chain.dir());
    var state = if (args.operation == .init) try core.initialize(a, init.io, source_chain.dir(), args.policy.?) else try core.open(a, init.io, source_chain.dir());
    defer state.deinit();
    var plan_chain: ?windows.Chain = null;
    defer if (plan_chain) |*chain| chain.deinit();
    var plan_bytes: ?[]u8 = null;
    defer if (plan_bytes) |bytes| a.free(bytes);
    if (args.plan) |path| {
        failure.stage = .plan;
        const plan_split = try core.project.splitNativeAbsoluteFile(path);
        plan_chain = try windows.Chain.acquire(plan_split.parent);
        const parent = plan_chain.?.dir();
        _ = try windows.ordinaryEntryId(parent, plan_split.leaf, false);
        plan_bytes = try core.producer.readFile(a, init.io, parent, plan_split.leaf, core.max_plan_bytes);
        try state.apply(init.io, plan_bytes.?);
        state.plan_guard = .{ .root = parent, .path = plan_split.leaf, .bytes = plan_bytes.? };
        try state.checkOriginal(init.io);
    }
    if (args.operation == .build) {
        failure.stage = .build;
        const summary = try state.publishBundleWindows(init.io, &source_chain, &dest_chain, split.leaf, args.fault, &failure.windows_outcome.?, &failure.compiler);
        try writeBuildSummary(&state, summary, output);
    } else {
        failure.stage = .publish;
        const receipt = try state.publishWindows(init.io, &source_chain, &dest_chain, split.leaf, args.fault, &failure.windows_outcome.?, &failure.compiler);
        try std.json.Stringify.value(receipt, .{ .emit_null_optional_fields = false }, output);
    }
    try output.writeByte('\n');
}
fn run(init: std.process.Init, a: std.mem.Allocator, output: *std.Io.Writer, failure: *Failure) !void {
    var argument_bytes: [32 * 1024]u8 = undefined;
    var arguments = std.heap.FixedBufferAllocator.init(&argument_bytes);
    var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, arguments.allocator());
    defer iterator.deinit();
    const args = try parseArguments(&iterator);
    if (core.constant_tempo_stinger_v1 and args.operation == .build) return error.OverlayRequiresExplicitBundle;
    if (comptime ordinary_windows) {
        if (args.windows_private) return runWindows(init, a, output, failure, args);
    }
    const read_only = switch (args.operation) {
        .read, .apply, .preview => true,
        else => false,
    };
    // The legacy Windows path still denies publication. Only the explicit
    // ordinary private-output route above admits Init/Save/Build.
    if (builtin.os.tag == .windows and !read_only) return error.UnsupportedWindowsPublication;
    failure.stage = .input;
    const root = if (read_only) try core.project.openNativeAbsoluteDirectory(init.io, args.project.?) else try core.openAbsoluteDirectory(init.io, args.project.?);
    defer root.close(init.io);
    var state = if (args.operation == .init) try core.initialize(a, init.io, root, args.policy.?) else try core.open(a, init.io, root);
    defer state.deinit();
    var plan_parent: ?std.Io.Dir = null;
    defer if (plan_parent) |dir| dir.close(init.io);
    var plan_bytes: ?[]u8 = null;
    defer if (plan_bytes) |bytes| a.free(bytes);
    var plan_leaf: ?[]const u8 = null;
    if (args.plan) |path| {
        failure.stage = .plan;
        if (read_only) {
            const split = try core.project.splitNativeAbsoluteFile(path);
            plan_parent = try core.project.openNativeAbsoluteDirectory(init.io, split.parent);
            plan_leaf = split.leaf;
        } else {
            if (path.len < 2 or path.len > 4096 or path[0] != '/') return error.AbsolutePathRequired;
            const split = std.mem.lastIndexOfScalar(u8, path, '/').?;
            plan_parent = try core.openAbsoluteDirectory(init.io, if (split == 0) "/" else path[0..split]);
            plan_leaf = path[split + 1 ..];
            try core.project.validateComponent(plan_leaf.?);
        }
        plan_bytes = try core.producer.readFile(a, init.io, plan_parent.?, plan_leaf.?, core.max_plan_bytes);
        try state.apply(init.io, plan_bytes.?);
        state.plan_guard = .{ .root = plan_parent.?, .path = plan_leaf.?, .bytes = plan_bytes.? };
        const after = try core.producer.readFile(a, init.io, plan_parent.?, plan_leaf.?, core.max_plan_bytes);
        defer a.free(after);
        if (!same(after, plan_bytes.?)) return error.ProtectedPlanChanged;
    }
    switch (args.operation) {
        .read, .apply, .preview => {
            failure.stage = .snapshot;
            try core.writeSnapshot(&state, output);
            try state.checkOriginal(init.io);
        },
        .@"provision-private-root" => return error.UnsupportedWindowsPublication,
        .init, .save, .build => {
            const path = args.output.?;
            if (path.len < 2 or path.len > 4096 or path[0] != '/' or path[path.len - 1] == '/') return error.AbsolutePathRequired;
            const split = std.mem.lastIndexOfScalar(u8, path, '/').?;
            const parent = try core.openAbsoluteDirectory(init.io, if (split == 0) "/" else path[0..split]);
            defer parent.close(init.io);
            const name = path[split + 1 ..];
            try core.project.validateComponent(name);
            if (parent.statFile(init.io, name, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
            if (args.operation == .build) {
                failure.stage = .build;
                const summary = try state.publishBundle(init.io, parent, name, .none, &failure.publication, &failure.compiler);
                try writeBuildSummary(&state, summary, output);
            } else {
                failure.stage = .publish;
                const receipt = try state.publish(init.io, parent, name, .none, &failure.publication, &failure.compiler);
                try std.json.Stringify.value(receipt, .{ .emit_null_optional_fields = false }, output);
            }
            try output.writeByte('\n');
        },
    }
}
pub fn main(init: std.process.Init) void {
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    var budget: Budget = .{ .child = heap.allocator() };
    var failure: Failure = .{};
    var bytes: [core.max_output_bytes]u8 = undefined;
    var output = std.Io.Writer.fixed(&bytes);
    run(init, budget.allocator(), &output, &failure) catch |err| {
        const leaked = heap.deinit() == .leak or budget.live != 0;
        if (failure.windows_outcome) |terminal| {
            std.debug.print("graph-project-v3.{s}: stage={s}, compiler_stage={s}, published={s}, windows_terminal={s}, windows_reason={s}, container_retained={}, allocator_leak={}\n", .{ @errorName(err), @tagName(failure.stage), @tagName(failure.compiler.stage), switch (terminal.state) {
                .rejected => "false",
                .published => "true",
                .unknown => "unknown",
            }, @tagName(terminal.state), terminal.reason, terminal.container_retained, leaked });
        } else {
            std.debug.print("graph-project-v3.{s}: stage={s}, compiler_stage={s}, published={}, allocator_leak={}\nUsage: --operation init|read|apply|preview|save|build --project <absolute-dir> [--plan <absolute-file>] [--policy <safe-project-relative-file>] [--output-dir <fresh-absolute-dir>]\n", .{ @errorName(err), @tagName(failure.stage), @tagName(failure.compiler.stage), failure.publication.payload_published, leaked });
        }
        std.process.exit(1);
    };
    if (heap.deinit() == .leak or budget.live != 0) {
        std.debug.print("graph-project-v3: allocator leak\n", .{});
        std.process.exit(1);
    }
    std.Io.File.stdout().writeStreamingAll(init.io, output.buffered()) catch std.process.exit(1);
}
