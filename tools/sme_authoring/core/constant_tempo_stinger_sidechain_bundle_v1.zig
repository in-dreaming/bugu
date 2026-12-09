//! Independent constant-tempo Stinger/sidechain raw-project producer.
//! Never upgrades/writes the source project or publishes a bare inner bundle.
const std = @import("std");
const core = @import("sme-author-graph-bundle-v3");
const project = @import("sme-author-project");
const overlay_source = @import("sme-stinger-overlay-source-v1");
const wire = @import("sme-scene-constant-tempo-stinger-sidechain-bundle-v1");
const validation = core.pipeline.constant_tempo_sidechain;
const Summary = struct { schema: []const u8 = "bugu.sme.scene-constant-tempo-stinger-sidechain-author-result/v1", envelope_sha256: core.shared.Hash, scene_manifest_sha256: core.shared.Hash, audio_sha256: core.shared.Hash, sidechain_sha256: core.shared.Hash, dsp_contract_sha256: core.shared.Hash, trigger_at_frame: u64, bpm: u32, runtime_qualified: bool = false, scope: []const u8 = "compiled_bundle_integrity_not_runtime_admission" };
const Writer = struct {
    allocator: std.mem.Allocator,
    bundle: *const core.Bundle,
    source: []const u8,
    sidechain_definition: []const u8,
    definition: []const u8,
    input_root: std.Io.Dir,
    policy_path: []const u8,
    policy_bytes: []const u8,
    route_path: ?[]const u8,
    route_bytes: ?[]const u8,
    wav_path: []const u8,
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
    fn verifyInputs(self: *const Writer, io: std.Io) !void {
        try protectedBytes(self.allocator, io, self.input_root, project.manifest_name, self.source, error.ProtectedSourceChanged);
        try protectedBytes(self.allocator, io, self.input_root, self.policy_path, self.policy_bytes, error.ProtectedPolicyChanged);
        if (self.route_path) |path| try protectedBytes(self.allocator, io, self.input_root, path, self.route_bytes.?, error.ProtectedRouteChanged);
        try core.verifyProjectInputs(self.allocator, io, self.input_root, self.bundle, self.policy_path, self.route_path);
        try protectedBytes(self.allocator, io, self.input_root, self.wav_path, self.wav, error.ProtectedMediaChanged);
    }
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *Writer = @ptrCast(@alignCast(raw));
        try self.file(io, root, "envelope.json", self.envelope);
        try self.file(io, root, "project.toml", self.source);
        try self.file(io, root, "sidechain.json", self.sidechain_definition);
        try self.file(io, root, "overlay.json", self.definition);
        try self.file(io, root, "overlay.wav", self.wav);
        try root.createDir(io, "scene", .fromMode(0o700));
        const scene = try root.openDir(io, "scene", .{ .follow_symlinks = false });
        defer scene.close(io);
        const b = self.bundle;
        const values = [_][]const u8{ b.product.bytes.?, b.policy, b.script, b.provenance, b.manifest };
        for (core.shared.filenames, values) |name, bytes| try self.file(io, scene, name, bytes);
        try core.validateInventory(io, scene);
        try validateOuterInventory(io, root);
        _ = try wire.verify(self.allocator, .{ .envelope = self.envelope, .project = self.source, .sidechain = self.sidechain_definition, .overlay = self.definition, .audio = self.wav, .scene_manifest = b.manifest, .scene_bank = b.product.bytes.?, .scene_policy = b.policy, .scene_script = b.script, .scene_provenance = b.provenance });
        // This runs inside the held private publication directory, immediately
        // before the atomic rename. Cancellation/failure aborts publication.
        try self.verifyInputs(io);
    }
};
fn parseTrigger(text: []const u8) !u64 {
    if (text.len == 0) return error.InvalidArgument;
    for (text) |c| if (c < '0' or c > '9') return error.InvalidArgument;
    const value = std.fmt.parseInt(u64, text, 10) catch return error.InvalidArgument;
    if (value == 0 or value % 256 != 0 or value >= wire.max_frames) return error.InvalidArgument;
    return value;
}
fn protectedBytes(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, path: []const u8, expected: []const u8, changed: anyerror) !void {
    const actual = try core.readFile(a, io, root, path, expected.len);
    defer a.free(actual);
    if (!std.mem.eql(u8, actual, expected)) return changed;
}
fn validateOuterInventory(io: std.Io, root: std.Io.Dir) !void {
    var directory = try root.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer directory.close(io);
    var iterator = directory.iterate();
    // Capture actual observed names before iterator buffers can be reused.
    // Expected paths are never supplied as evidence of filesystem contents.
    var storage: [10][64]u8 = undefined;
    var actual: [10][]const u8 = undefined;
    var count: usize = 0;
    var scene_seen = false;
    while (try iterator.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, wire.scene_directory)) {
            if (scene_seen or entry.kind != .directory) return error.UnexpectedSidechainBundleEntry;
            scene_seen = true;
            const scene = try root.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
            defer scene.close(io);
            var inner = scene.iterate();
            while (try inner.next(io)) |file| {
                if (file.kind != .file or count == actual.len) return error.UnexpectedSidechainBundleEntry;
                actual[count] = std.fmt.bufPrint(&storage[count], "scene/{s}", .{file.name}) catch return error.UnexpectedSidechainBundleEntry;
                count += 1;
            }
        } else {
            if (entry.kind != .file or count == actual.len) return error.UnexpectedSidechainBundleEntry;
            actual[count] = std.fmt.bufPrint(&storage[count], "{s}", .{entry.name}) catch return error.UnexpectedSidechainBundleEntry;
            count += 1;
        }
    }
    if (!scene_seen) return error.MissingSidechainBundleEntry;
    try wire.verifyInventory(actual[0..count]);
}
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
            trigger = try parseTrigger(value);
        } else return error.InvalidArgument;
    }
    if (input == null or policy == null or output == null or trigger == null) return error.MissingArgument;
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
    const sidechain_bytes = try validation.declaration(&parsed, validation.sidechain.metadata_id);
    const definition_bytes = try validation.declaration(&parsed, validation.overlay_metadata_id);
    const definition = try overlay_source.parse(a, definition_bytes);
    const wav = try core.readFile(a, init.io, root, definition.path(), wire.max_audio_bytes);
    defer a.free(wav);
    const policy_bytes = try core.readFile(a, init.io, root, policy.?, core.shared.wire.max_policy_bytes);
    defer a.free(policy_bytes);
    const route_bytes = if (route) |route_path| try core.readFile(a, init.io, root, route_path, 4096) else null;
    defer if (route_bytes) |bytes| a.free(bytes);
    var directory: core.pipeline.media.DirectoryResolver = .{ .io = init.io, .dir = root };
    var bundle = try core.prepareConstantTempoStingerSidechainWithResolver(a, .{ .project_source = text, .policy = policy_bytes, .sidechain_definition = sidechain_bytes, .overlay_definition = definition_bytes, .overlay_wav = wav }, route_bytes, directory.resolver(), failure);
    defer bundle.deinit();
    const envelope = try std.json.Stringify.valueAlloc(a, wire.Manifest{
        .schema = wire.schema,
        .profile = wire.profile,
        .bpm = bundle.resolved.constant_tempo.?.bpm,
        .dsp_contract_version = wire.dsp_contract_version,
        .dsp_contract_sha256 = wire.dspContractHash(),
        .max_real_voices = 9,
        .max_groups = 3,
        .max_stingers = 1,
        .project = .{ .file = "project.toml", .bytes = text.len, .sha256 = core.shared.Hash.of(text) },
        .sidechain = .{ .file = "sidechain.json", .bytes = sidechain_bytes.len, .sha256 = core.shared.Hash.of(sidechain_bytes) },
        .overlay = .{ .file = "overlay.json", .bytes = definition_bytes.len, .sha256 = core.shared.Hash.of(definition_bytes) },
        .audio = .{ .file = "overlay.wav", .bytes = wav.len, .sha256 = core.shared.Hash.of(wav) },
        .scene_manifest = .{ .file = "scene/manifest.json", .bytes = bundle.manifest.len, .sha256 = core.shared.Hash.of(bundle.manifest) },
        .trigger_at_frame = trigger.?,
    }, .{});
    defer a.free(envelope);
    _ = try wire.verify(a, .{ .envelope = envelope, .project = text, .sidechain = sidechain_bytes, .overlay = definition_bytes, .audio = wav, .scene_manifest = bundle.manifest, .scene_bank = bundle.product.bytes.?, .scene_policy = bundle.policy, .scene_script = bundle.script, .scene_provenance = bundle.provenance });
    failure.stage = .publish;
    var status: core.publication.PublicationStatus = .{};
    var payload: Writer = .{ .allocator = a, .bundle = &bundle, .source = text, .sidechain_definition = sidechain_bytes, .definition = definition_bytes, .wav = wav, .envelope = envelope, .input_root = root, .policy_path = policy.?, .policy_bytes = policy_bytes, .route_path = route, .route_bytes = route_bytes, .wav_path = definition.path() };
    try payload.verifyInputs(init.io);
    try core.publication.publish(init.io, parent, name, .{ .context = &payload, .write = Writer.write }, .none, &status);
    if (!status.payload_published or status.container_mode_at_acquisition != 0o700) return error.PublicationNotVerified;
    return .{ .envelope_sha256 = core.shared.Hash.of(envelope), .scene_manifest_sha256 = core.shared.Hash.of(bundle.manifest), .audio_sha256 = core.shared.Hash.of(wav), .sidechain_sha256 = core.shared.Hash.of(sidechain_bytes), .dsp_contract_sha256 = wire.dspContractHash(), .trigger_at_frame = trigger.?, .bpm = bundle.resolved.constant_tempo.?.bpm };
}
pub fn main(init: std.process.Init) void {
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    var budget: Budget = .{ .child = heap.allocator() };
    var failure: core.Failure = .{};
    const summary = run(init, budget.allocator(), &failure) catch |err| {
        const leak = heap.deinit() == .leak or budget.live != 0;
        std.debug.print("constant-tempo-stinger-sidechain-bundle-v1.{s}: stage={s}, field={s}, code={s}, allocator_leak={}\nUsage: --project <dir> --policy <relative.json> [--route <relative.json>] --trigger-at-frame <frame> --output-dir <fresh-directory>\n", .{ @errorName(err), @tagName(failure.stage), failure.detail.path(), failure.detail.code, leak });
        std.process.exit(1);
    };
    if (heap.deinit() == .leak or budget.live != 0) {
        std.debug.print("constant-tempo-stinger-sidechain-bundle-v1 allocator leak\n", .{});
        std.process.exit(1);
    }
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(summary, .{}, &writer) catch std.process.exit(1);
    writer.writeByte('\n') catch std.process.exit(1);
    std.Io.File.stdout().writeStreamingAll(init.io, writer.buffered()) catch std.process.exit(1);
}

// Real raw-project boundary tests; these do not execute runtime or claim PCM.
const TestFixture = struct {
    input: validation.Inputs,
    scene_wav: []const u8,
    fn wav(a: std.mem.Allocator, frames: u32) ![]u8 {
        const b = try a.alloc(u8, 44 + @as(usize, frames) * 2);
        @memset(b, 0);
        @memcpy(b[0..4], "RIFF");
        std.mem.writeInt(u32, b[4..8], @intCast(b.len - 8), .little);
        @memcpy(b[8..16], "WAVEfmt ");
        std.mem.writeInt(u32, b[16..20], 16, .little);
        std.mem.writeInt(u16, b[20..22], 1, .little);
        std.mem.writeInt(u16, b[22..24], 1, .little);
        std.mem.writeInt(u32, b[24..28], 48000, .little);
        std.mem.writeInt(u32, b[28..32], 96000, .little);
        std.mem.writeInt(u16, b[32..34], 2, .little);
        std.mem.writeInt(u16, b[34..36], 16, .little);
        @memcpy(b[36..40], "data");
        std.mem.writeInt(u32, b[40..44], frames * 2, .little);
        for (0..frames) |i| std.mem.writeInt(i16, b[44 + i * 2 ..][0..2], @intFromFloat(@sin(2 * std.math.pi * 120 * @as(f64, @floatFromInt(i)) / 48000) * 900), .little);
        return b;
    }
    fn create(a: std.mem.Allocator) !TestFixture {
        const creator = @import("sme-author-create-scene");
        const facts = try core.shared.wire.constant_tempo.facts(128);
        var r: creator.Recipe = .{ .schema = creator.constant_recipe_schema, .profile = core.shared.wire.constant_tempo.profile, .bpm = 128, .generation = 1, .project_name = "sidechain-boundary", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = facts.loop_frames, .entry_frame = 0, .exit_frame = facts.bar_frames, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
        inline for ([_][]const u8{ "dawn", "pursuit", "siege", "aftermath" }, 0..) |name, i| {
            r.scenes[i] = .{ .name = name, .stems = undefined };
            inline for ([_][]const u8{ "harmony", "bass", "motif", "percussion" }, 0..) |stem, j| r.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "synthetic test" };
        }
        const base = try creator.generateProject(a, &r);
        const policy = try creator.generateSpec(a, &r);
        const audio = try wav(a, 8192);
        const definition = try std.json.Stringify.valueAlloc(a, .{ .schema = overlay_source.schema, .stinger_id = "0000000000000123", .source_path = "audio/overlay.wav", .audio_sha256 = core.shared.Hash.of(audio), .frames = @as(u32, 8192), .sync = "next_bar" }, .{});
        const sidechain = "{\"schema\":\"bugu.sme.fixed-sidechain-author/v1\",\"profile\":\"v3_stinger_fixed_bus_sidechain_v1\",\"music_gain_db\":-3,\"sidechain_enabled\":true}";
        const source = try std.fmt.allocPrint(a, "{s}\n[[author_metadata]]\nid='bugu.stinger-overlay.v1'\noptional=true\nvalue='{s}'\n[[author_metadata]]\nid='bugu.fixed-sidechain.v1'\noptional=true\nvalue='{s}'\n", .{ base, definition, sidechain });
        return .{ .input = .{ .project_source = source, .policy = policy, .overlay_definition = definition, .sidechain_definition = sidechain, .overlay_wav = audio }, .scene_wav = try wav(a, @intCast(facts.loop_frames)) };
    }
};
const TestResolver = struct {
    bytes: []const u8,
    calls: usize = 0,
    fn read(raw: *anyopaque, a: std.mem.Allocator, _: core.pipeline.compiler.SoundSource, cap: usize) core.pipeline.media.Error![]u8 {
        const self: *TestResolver = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (self.bytes.len > cap) return error.SourceReadFailed;
        return a.dupe(u8, self.bytes);
    }
    fn resolver(self: *TestResolver) core.pipeline.media.SourceResolver {
        return .{ .context = self, .read = read };
    }
};
fn expectRawRefusal(a: std.mem.Allocator, input: validation.Inputs, resolver: *TestResolver) !void {
    const expected = if (validation.validate(a, input)) |parsed_value| blk: {
        var parsed = parsed_value;
        parsed.deinit();
        break :blk error.ExpectedValidationRefusal;
    } else |err| err;
    try std.testing.expect(expected != error.ExpectedValidationRefusal);
    var failure: core.Failure = .{};
    try std.testing.expectError(expected, core.prepareConstantTempoStingerSidechainWithResolver(a, input, null, resolver.resolver(), &failure));
    var compiler_failure: core.pipeline.Failure = .{};
    try std.testing.expectError(expected, core.pipeline.buildConstantTempoStingerSidechain(a, input, resolver.resolver(), .{}, &compiler_failure));
    try std.testing.expectEqual(@as(usize, 0), resolver.calls);
}
test "new raw prepare and pipeline reject declaration policy BPM and retained WAV mismatches before media" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try TestFixture.create(a);
    var parsed = try validation.validate(a, f.input);
    parsed.deinit();
    var resolver: TestResolver = .{ .bytes = f.scene_wav };
    var bad = f.input;
    bad.sidechain_definition = "{}";
    try expectRawRefusal(a, bad, &resolver);
    bad = f.input;
    bad.overlay_definition = "{}";
    try expectRawRefusal(a, bad, &resolver);
    bad = f.input;
    bad.project_source = try std.fmt.allocPrint(a, "{s}\n[[author_metadata]]\nid='bugu.fixed-sidechain.v1'\noptional=true\nvalue='{s}'\n", .{ f.input.project_source, f.input.sidechain_definition });
    try expectRawRefusal(a, bad, &resolver);
    bad = f.input;
    bad.policy = core.shared.wire.canonical_policy;
    try expectRawRefusal(a, bad, &resolver);
    bad = f.input;
    bad.policy = try std.mem.replaceOwned(u8, a, f.input.policy, "128", "150");
    try std.testing.expect(!std.mem.eql(u8, bad.policy, f.input.policy));
    try expectRawRefusal(a, bad, &resolver);
    bad = f.input;
    const changed = try a.dupe(u8, f.input.overlay_wav);
    changed[44] ^= 1;
    bad.overlay_wav = changed;
    try expectRawRefusal(a, bad, &resolver);
}
test "new raw prepare rejects a mismatched route before calling media resolver" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try TestFixture.create(a);
    var resolver: TestResolver = .{ .bytes = f.scene_wav };
    var failure: core.Failure = .{};
    if (core.prepareConstantTempoStingerSidechainWithResolver(a, f.input, "{}", resolver.resolver(), &failure)) |value| {
        var b = value;
        b.deinit();
        return error.ExpectedRouteRefusal;
    } else |_| {}
    try std.testing.expectEqual(.route, failure.stage);
    try std.testing.expectEqual(@as(usize, 0), resolver.calls);
}
test "real new inner compile refuses bare publication and actual outer Writer custody failure publishes nothing" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try TestFixture.create(a);
    var resolver: TestResolver = .{ .bytes = f.scene_wav };
    var failure: core.Failure = .{};
    var b = try core.prepareConstantTempoStingerSidechainWithResolver(a, f.input, null, resolver.resolver(), &failure);
    defer b.deinit();
    try std.testing.expect(resolver.calls >= 16);
    try std.testing.expectEqual(.constant_tempo_stinger_sidechain_inner, b.publication_scope);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var status: core.publication.PublicationStatus = .{};
    try std.testing.expectError(error.SidechainRequiresExplicitBundle, b.publish(io, tmp.dir, "bare", .none, &status));
    try std.testing.expect(!status.payload_published);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "bare", .{}));
    const envelope = try std.json.Stringify.valueAlloc(a, wire.Manifest{ .schema = wire.schema, .profile = wire.profile, .bpm = 128, .dsp_contract_version = wire.dsp_contract_version, .dsp_contract_sha256 = wire.dspContractHash(), .trigger_at_frame = 2048, .max_real_voices = 9, .max_groups = 3, .max_stingers = 1, .project = .{ .file = "project.toml", .bytes = f.input.project_source.len, .sha256 = core.shared.Hash.of(f.input.project_source) }, .sidechain = .{ .file = "sidechain.json", .bytes = f.input.sidechain_definition.len, .sha256 = core.shared.Hash.of(f.input.sidechain_definition) }, .overlay = .{ .file = "overlay.json", .bytes = f.input.overlay_definition.len, .sha256 = core.shared.Hash.of(f.input.overlay_definition) }, .audio = .{ .file = "overlay.wav", .bytes = f.input.overlay_wav.len, .sha256 = core.shared.Hash.of(f.input.overlay_wav) }, .scene_manifest = .{ .file = "scene/manifest.json", .bytes = b.manifest.len, .sha256 = core.shared.Hash.of(b.manifest) } }, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "project.toml", .data = "changed while source custody was held" });
    var writer: Writer = .{ .allocator = a, .bundle = &b, .source = f.input.project_source, .sidechain_definition = f.input.sidechain_definition, .definition = f.input.overlay_definition, .wav = f.input.overlay_wav, .envelope = envelope, .input_root = tmp.dir, .policy_path = "policy.json", .policy_bytes = f.input.policy, .route_path = null, .route_bytes = null, .wav_path = "audio/overlay.wav" };
    try std.testing.expectError(error.ProtectedSourceChanged, core.publication.publish(io, tmp.dir, "fresh", .{ .context = &writer, .write = Writer.write }, .none, &status));
    try std.testing.expect(!status.payload_published);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "fresh", .{}));
}
