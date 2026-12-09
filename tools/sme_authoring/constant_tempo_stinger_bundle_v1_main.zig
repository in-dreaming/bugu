//! Standalone, explicit V3 producer. Never upgrades or writes the source project.
const std = @import("std");
const core = @import("sme-author-graph-bundle-v3");
const project = @import("sme-author-project");
const overlay_source = @import("sme-stinger-overlay-source-v1");
const overlay_wire = @import("sme-scene-constant-tempo-stinger-bundle-v1");
const Summary = struct { schema: []const u8 = "bugu.sme.scene-constant-tempo-stinger-author-result/v1", envelope_sha256: core.shared.Hash, scene_manifest_sha256: core.shared.Hash, audio_sha256: core.shared.Hash, trigger_at_frame: u64, bpm: u32, scope: []const u8 = "compiled_bundle_integrity_not_runtime_admission" };
const Writer = struct {
    allocator: std.mem.Allocator,
    bundle: *const core.Bundle,
    source: []const u8,
    definition: []const u8,
    wav: []const u8,
    envelope: []const u8,
    fn file(self: *const Writer, io: std.Io, root: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
        const output = try root.createFile(io, name, .{ .exclusive = true });
        defer output.close(io);
        try output.writeStreamingAll(io, bytes);
        try output.sync(io);
        const reread = try core.readFile(self.allocator, io, root, name, bytes.len);
        defer self.allocator.free(reread);
        if (!std.mem.eql(u8, bytes, reread)) return error.OutputHashMismatch;
    }
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *Writer = @ptrCast(@alignCast(raw));
        try self.file(io, root, "envelope.json", self.envelope);
        try self.file(io, root, "project.toml", self.source);
        try self.file(io, root, "overlay.json", self.definition);
        try self.file(io, root, "overlay.wav", self.wav);
        try root.createDir(io, "scene", .fromMode(0o700));
        const scene = try root.openDir(io, "scene", .{ .follow_symlinks = false });
        defer scene.close(io);
        const b = self.bundle;
        const values = [_][]const u8{ b.product.bytes.?, b.policy, b.script, b.provenance, b.manifest };
        for (core.shared.filenames, values) |name, bytes| try self.file(io, scene, name, bytes);
        try core.validateInventory(io, scene);
        _ = try overlay_wire.verify(self.allocator, .{ .envelope = self.envelope, .project = self.source, .overlay = self.definition, .audio = self.wav, .scene_manifest = b.manifest });
    }
};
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
fn run(init: std.process.Init, a: std.mem.Allocator, failure: *core.Failure) !Summary {
    var storage: [32 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, fixed.allocator());
    defer args.deinit();
    _ = args.skip();
    var input: ?[]const u8 = null;
    var policy: ?[]const u8 = null;
    var route: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var trigger: ?u64 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--project") and input == null) input = args.next() orelse return error.MissingArgument else if (std.mem.eql(u8, arg, "--policy") and policy == null) policy = args.next() orelse return error.MissingArgument else if (std.mem.eql(u8, arg, "--route") and route == null) route = args.next() orelse return error.MissingArgument else if (std.mem.eql(u8, arg, "--output-dir") and output == null) output = args.next() orelse return error.MissingArgument else if (std.mem.eql(u8, arg, "--trigger-at-frame") and trigger == null) {
            const value = args.next() orelse return error.MissingArgument;
            if (value.len == 0) return error.InvalidArgument;
            for (value) |c| if (c < '0' or c > '9') return error.InvalidArgument;
            trigger = try std.fmt.parseInt(u64, value, 10);
        } else return error.InvalidArgument;
    }
    if (input == null or policy == null or output == null or trigger == null) return error.MissingArgument;
    if (trigger.? == 0 or trigger.? % 256 != 0 or trigger.? >= overlay_wire.max_frames) return error.InvalidOverlayTriggerFrame;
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
    // The original overlay profile cannot silently ignore a new Bus/DSP
    // declaration. Only a separately authenticated composition may consume it.
    for (parsed.metadata()) |entry| if (std.mem.eql(u8, entry.id, "bugu.fixed-sidechain.v1")) return error.SidechainRequiresExplicitBundle;
    const definition_bytes = for (parsed.metadata()) |entry| {
        if (std.mem.eql(u8, entry.id, "bugu.stinger-overlay.v1")) break entry.value;
    } else return error.MissingOverlayDefinition;
    const definition = try overlay_source.parse(a, definition_bytes);
    const wav = try core.readFile(a, init.io, root, definition.path(), 44 + overlay_source.max_frames * 2);
    defer a.free(wav);
    const pcm = try overlay_source.decode(a, &definition, wav);
    a.free(pcm);
    const policy_bytes = try core.readFile(a, init.io, root, policy.?, core.shared.wire.max_policy_bytes);
    defer a.free(policy_bytes);
    const route_bytes = if (route) |path_value| try core.readFile(a, init.io, root, path_value, 4096) else null;
    defer if (route_bytes) |bytes| a.free(bytes);
    var directory: core.pipeline.media.DirectoryResolver = .{ .io = init.io, .dir = root };
    var bundle = try core.prepareConstantTempoStingerWithResolver(a, .{ .source = text, .policy = policy_bytes, .overlay = definition_bytes, .audio = wav }, route_bytes, directory.resolver(), failure);
    defer bundle.deinit();
    const selected = try core.shared.wire.Policy.parseSupported(a, bundle.policy);
    if (selected.cue_exit_timing or selected.constant_bpm == null) return error.UnsupportedOverlayProfile;
    const envelope = try std.json.Stringify.valueAlloc(a, overlay_wire.Manifest{
        .schema = overlay_wire.schema,
        .profile = overlay_wire.profile,
        .bpm = selected.constant_bpm.?,
        .max_real_voices = 9,
        .max_groups = 3,
        .max_stingers = 1,
        .project = .{ .file = "project.toml", .bytes = text.len, .sha256 = core.shared.Hash.of(text) },
        .overlay = .{ .file = "overlay.json", .bytes = definition_bytes.len, .sha256 = core.shared.Hash.of(definition_bytes) },
        .audio = .{ .file = "overlay.wav", .bytes = wav.len, .sha256 = core.shared.Hash.of(wav) },
        .scene_manifest = .{ .file = "scene/manifest.json", .bytes = bundle.manifest.len, .sha256 = core.shared.Hash.of(bundle.manifest) },
        .trigger_at_frame = trigger.?,
    }, .{});
    defer a.free(envelope);
    _ = try overlay_wire.verify(a, .{ .envelope = envelope, .project = text, .overlay = definition_bytes, .audio = wav, .scene_manifest = bundle.manifest });
    try core.verifyProjectInputs(a, init.io, root, &bundle, policy.?, route);
    const again = try core.readFile(a, init.io, root, definition.path(), wav.len);
    defer a.free(again);
    if (!std.mem.eql(u8, wav, again)) return error.ProtectedMediaChanged;
    failure.stage = .publish;
    var status: core.publication.PublicationStatus = .{};
    var payload: Writer = .{ .allocator = a, .bundle = &bundle, .source = text, .definition = definition_bytes, .wav = wav, .envelope = envelope };
    try core.publication.publish(init.io, parent, name, .{ .context = &payload, .write = Writer.write }, .none, &status);
    if (!status.payload_published or status.container_mode_at_acquisition != 0o700) return error.PublicationNotVerified;
    return .{ .envelope_sha256 = core.shared.Hash.of(envelope), .scene_manifest_sha256 = core.shared.Hash.of(bundle.manifest), .audio_sha256 = core.shared.Hash.of(wav), .trigger_at_frame = trigger.?, .bpm = selected.constant_bpm.? };
}
pub fn main(init: std.process.Init) void {
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    var budget: Budget = .{ .child = heap.allocator() };
    var failure: core.Failure = .{};
    const summary = run(init, budget.allocator(), &failure) catch |err| {
        const leak = heap.deinit() == .leak or budget.live != 0;
        std.debug.print("constant-tempo-stinger-bundle-v1.{s}: stage={s}, field={s}, code={s}, allocator_leak={}\nUsage: --project <dir> --policy <relative.json> [--route <relative.json>] --trigger-at-frame <frame> --output-dir <fresh-directory>\n", .{ @errorName(err), @tagName(failure.stage), failure.detail.path(), failure.detail.code, leak });
        std.process.exit(1);
    };
    if (heap.deinit() == .leak or budget.live != 0) {
        std.debug.print("constant-tempo-stinger-bundle-v1 allocator leak\n", .{});
        std.process.exit(1);
    }
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(summary, .{}, &writer) catch std.process.exit(1);
    writer.writeByte('\n') catch std.process.exit(1);
    std.Io.File.stdout().writeStreamingAll(init.io, writer.buffered()) catch std.process.exit(1);
}
