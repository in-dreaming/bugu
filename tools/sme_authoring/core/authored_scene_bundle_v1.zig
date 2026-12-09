//! Atomic raw-project publisher for the unified authored timing contract.
const std = @import("std");
const audio = @import("bugu_audio");
const core = @import("sme-author-graph-bundle-v3");
const project = @import("sme-author-project");
const wire = @import("sme-authored-scene-bundle-v1");
const validation = wire.validation;
const Summary = struct { schema: []const u8 = "bugu.sme.authored-scene-author-result/v1", manifest_sha256: wire.scene.Hash, bank_sha256: wire.scene.Hash, timing_sha256: wire.scene.Hash, runtime_qualified: bool = false, scope: []const u8 = "compiled_bundle_integrity_not_runtime_admission" };
const Captured = struct { path: []const u8, bytes: []u8, sound: u32 };
const Capture = struct {
    values: [16]Captured = undefined,
    count: usize = 0,
    fn deinit(self: *Capture, a: std.mem.Allocator) void {
        for (self.values[0..self.count]) |v| a.free(v.bytes);
    }
    fn read(raw: *anyopaque, a: std.mem.Allocator, src: core.pipeline.compiler.SoundSource, cap: usize) core.pipeline.media.Error![]u8 {
        const self: *Capture = @ptrCast(@alignCast(raw));
        for (self.values[0..self.count]) |v| if (v.sound == src.sound and std.mem.eql(u8, v.path, src.path)) {
            if (v.bytes.len > cap) return error.SourceReadFailed;
            return a.dupe(u8, v.bytes);
        };
        return error.SourceReadFailed;
    }
};
fn declaration(p: *const project.Project, id: []const u8) ?[]const u8 {
    for (p.metadata()) |m| if (std.mem.eql(u8, m.id, id)) return m.value;
    return null;
}
const Writer = struct {
    allocator: std.mem.Allocator,
    files: wire.Inputs,
    root: std.Io.Dir,
    policy_path: []const u8,
    capture: *const Capture,
    overlay_path: ?[]const u8,
    fn verifySource(self: *const Writer, io: std.Io) !void {
        try self.unchanged(io, project.manifest_name, self.files.project);
        try self.unchanged(io, self.policy_path, self.files.policy);
        for (self.capture.values[0..self.capture.count]) |v| try self.unchanged(io, v.path, v.bytes);
        if (self.overlay_path) |path| try self.unchanged(io, path, self.files.audio.?);
    }
    fn unchanged(self: *const Writer, io: std.Io, path: []const u8, expected: []const u8) !void {
        const actual = try core.readFile(self.allocator, io, self.root, path, expected.len);
        defer self.allocator.free(actual);
        if (!std.mem.eql(u8, actual, expected)) return error.ProtectedSourceChanged;
    }
    fn file(self: *const Writer, io: std.Io, root: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
        const output = try root.createFile(io, name, .{ .exclusive = true });
        defer output.close(io);
        try output.writeStreamingAll(io, bytes);
        try output.sync(io);
        const reread = try core.readFile(self.allocator, io, root, name, bytes.len);
        defer self.allocator.free(reread);
        if (!std.mem.eql(u8, reread, bytes)) return error.OutputHashMismatch;
    }
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *Writer = @ptrCast(@alignCast(raw));
        const f = self.files;
        for (wire.mandatory, [_][]const u8{ f.manifest, f.project, f.policy, f.bank, f.timing, f.script, f.provenance }) |name, bytes| try self.file(io, root, name, bytes);
        if (f.overlay) |v| try self.file(io, root, "overlay.json", v);
        if (f.audio) |v| try self.file(io, root, "overlay.wav", v);
        if (f.sidechain) |v| try self.file(io, root, "sidechain.json", v);
        var dir = try root.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        var iterator = dir.iterate();
        var storage: [10][64]u8 = undefined;
        var actual: [10][]const u8 = undefined;
        var count: usize = 0;
        while (try iterator.next(io)) |entry| {
            if (entry.kind != .file or count == actual.len) return error.InvalidAuthoredInventory;
            actual[count] = try std.fmt.bufPrint(&storage[count], "{s}", .{entry.name});
            count += 1;
        }
        try wire.verifyInventory(actual[0..count], f.overlay != null, f.sidechain != null);
        _ = try wire.verify(self.allocator, f);
        try self.verifySource(io);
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
fn run(init: std.process.Init, a: std.mem.Allocator) !Summary {
    var storage: [32 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, fixed.allocator());
    defer args.deinit();
    _ = args.skip();
    var input: ?[]const u8 = null;
    var policy: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--project") and input == null) input = args.next() orelse return error.MissingArgument else if (std.mem.eql(u8, arg, "--policy") and policy == null) policy = args.next() orelse return error.MissingArgument else if (std.mem.eql(u8, arg, "--output-dir") and output == null) output = args.next() orelse return error.MissingArgument else return error.InvalidArgument;
    }
    if (input == null or policy == null or output == null) return error.MissingArgument;
    const root = try openDirectory(init.io, input.?);
    defer root.close(init.io);
    const path = output.?;
    if (path.len == 0 or path.len > 4096 or path[path.len - 1] == '/') return error.InvalidOutputPath;
    const parent = try openDirectory(init.io, std.fs.path.dirname(path) orelse ".");
    defer parent.close(init.io);
    const name = std.fs.path.basename(path);
    try project.validateComponent(name);
    try outside(init.io, root, parent);
    if (parent.statFile(init.io, name, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
    const text = try core.readFile(a, init.io, root, project.manifest_name, project.source_byte_limit);
    defer a.free(text);
    const policy_bytes = try core.readFile(a, init.io, root, policy.?, 4096);
    defer a.free(policy_bytes);
    var parsed = try project.parse(a, text);
    defer parsed.deinit();
    const definition = declaration(&parsed, "bugu.stinger-overlay.v1");
    const fixed_sidechain = declaration(&parsed, wire.sidechain.metadata_id);
    var overlay_definition = if (definition) |bytes| try wire.overlay.parse(a, bytes) else null;
    const wav = if (overlay_definition) |v| try core.readFile(a, init.io, root, v.path(), 44 + wire.overlay.max_frames * 2) else null;
    defer if (wav) |bytes| a.free(bytes);
    const inputs: validation.Inputs = .{ .project_source = text, .policy = policy_bytes, .overlay_definition = definition, .overlay_wav = wav, .sidechain_definition = fixed_sidechain };
    var admitted = try validation.validate(a, inputs);
    defer admitted.deinit();
    const projected = try validation.source.projectTiming(a, admitted.sourceAST(), try validation.Policy.parse(a, policy_bytes), null);
    var capture: Capture = .{};
    defer capture.deinit(a);
    var provenance: wire.Provenance = .{ .project_sha256 = wire.scene.Hash.of(text), .policy_sha256 = wire.scene.Hash.of(policy_bytes), .sources = undefined };
    for (admitted.sourceAST().sound_sources, 0..) |src, i| {
        const bytes = try core.readFile(a, init.io, root, src.path, @intCast(projected.loop_frames * 2 + 44));
        capture.values[i] = .{ .path = src.path, .bytes = bytes, .sound = src.sound };
        capture.count += 1;
        provenance.sources[i] = .{ .sound_id = .{ .value = admitted.sourceAST().tables.sounds[src.sound].key.id }, .path = src.path, .bytes = bytes.len, .sha256 = wire.scene.Hash.of(bytes) };
    }
    var failure: core.pipeline.Failure = .{};
    var product = try core.pipeline.buildAuthoredScene(a, inputs, .{ .context = &capture, .read = Capture.read }, &failure);
    defer product.deinit();
    const bank_bytes = product.bytes orelse return error.MissingCompiledBank;
    const Bank = @FieldType(audio.assets.LoadedBank, "compiled_music");
    var loaded: audio.assets.LoadedBank = .{ .compiled_music = try Bank.load(a, bank_bytes) };
    defer loaded.deinit();
    const resolved = try wire.scene.resolveBankAuthoredTimingWithConfig(&loaded, try validation.Policy.parse(a, policy_bytes), null);
    const timing = try wire.timingBytes(a, loaded.compiled_music.tables, text, bank_bytes);
    defer a.free(timing);
    const script = try wire.scriptBytes(a, &resolved.graph);
    defer a.free(script);
    const provenance_bytes = try std.json.Stringify.valueAlloc(a, provenance, .{});
    defer a.free(provenance_bytes);
    const manifest = try std.json.Stringify.valueAlloc(a, wire.Manifest{
        .project = wire.payload("project.toml", text),
        .policy = wire.payload("authored-policy.json", policy_bytes),
        .bank = wire.payload("bank.smebank", bank_bytes),
        .timing = wire.payload("timing.json", timing),
        .script = wire.payload("scene-script.json", script),
        .provenance = wire.payload("source-provenance.json", provenance_bytes),
        .overlay = if (definition) |v| wire.payload("overlay.json", v) else null,
        .audio = if (wav) |v| wire.payload("overlay.wav", v) else null,
        .sidechain = if (fixed_sidechain) |v| wire.payload("sidechain.json", v) else null,
    }, .{});
    defer a.free(manifest);
    const files: wire.Inputs = .{ .manifest = manifest, .project = text, .policy = policy_bytes, .bank = bank_bytes, .timing = timing, .script = script, .provenance = provenance_bytes, .overlay = definition, .audio = wav, .sidechain = fixed_sidechain };
    _ = try wire.verify(a, files);
    var writer: Writer = .{ .allocator = a, .files = files, .root = root, .policy_path = policy.?, .capture = &capture, .overlay_path = if (overlay_definition) |*v| v.path() else null };
    try writer.verifySource(init.io);
    var status: core.publication.PublicationStatus = .{};
    try core.publication.publish(init.io, parent, name, .{ .context = &writer, .write = Writer.write }, .none, &status);
    if (!status.payload_published or status.container_mode_at_acquisition != 0o700) return error.PublicationNotVerified;
    return .{ .manifest_sha256 = wire.scene.Hash.of(manifest), .bank_sha256 = wire.scene.Hash.of(bank_bytes), .timing_sha256 = wire.scene.Hash.of(timing) };
}
pub fn main(init: std.process.Init) void {
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    var budget: Budget = .{ .child = heap.allocator() };
    const result = run(init, budget.allocator()) catch |err| {
        const leak = heap.deinit() == .leak or budget.live != 0;
        std.debug.print("authored-scene-bundle-v1.{s}: allocator_leak={}\nUsage: --project <dir> --policy <relative.json> --output-dir <fresh-directory>\n", .{ @errorName(err), leak });
        std.process.exit(1);
    };
    if (heap.deinit() == .leak or budget.live != 0) std.process.exit(1);
    var bytes: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    std.json.Stringify.value(result, .{}, &writer) catch std.process.exit(1);
    writer.writeByte('\n') catch std.process.exit(1);
    std.Io.File.stdout().writeStreamingAll(init.io, writer.buffered()) catch std.process.exit(1);
}

// One bounded test compiles sixteen real sources once, then reuses that bank
// for independent identity tampering and a publication custody failure.
// Test-only diagnostics. Never used by producer publication or author authority.
const TestDiagnostic = struct {
    stage: []const u8 = "diagnostic-directory",
    fn mark(self: *TestDiagnostic, stage: []const u8) void {
        self.stage = stage;
        std.debug.print("authored-producer-stage {s}\n", .{stage});
    }
};
const TestFixture = struct {
    source: []const u8,
    wav: []const u8,
    const policy = "{\"schema\":\"bugu.sme.authored-scene-policy/v1\",\"max_regions\":8,\"max_source_frames\":384000}";
    fn create(a: std.mem.Allocator, diagnostic: *TestDiagnostic) !TestFixture {
        const creator = @import("sme-author-create-scene");
        var recipe: creator.Recipe = .{ .schema = creator.constant_recipe_schema, .profile = "bounded-directed-constant-tempo/v1", .bpm = 120, .generation = 1, .project_name = "authored-custody", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
        inline for ([_][]const u8{ "dawn", "pursuit", "siege", "aftermath" }, 0..) |name, i| {
            recipe.scenes[i] = .{ .name = name, .stems = undefined };
            inline for ([_][]const u8{ "harmony", "bass", "motif", "percussion" }, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "synthetic test" };
        }
        diagnostic.mark("fixture.generate.before");
        var text = try creator.generateProject(a, &recipe);
        diagnostic.mark("fixture.generate.after");
        text = try std.mem.replaceOwned(u8, a, text, "loop_end=384000", "loop_end=268800");
        text = try std.mem.replaceOwned(u8, a, text, "loop_end_tick=15360", "loop_end_tick=11520");
        text = try std.mem.replaceOwned(u8, a, text, "spans={first=0,count=1}", "spans={first=0,count=3}");
        text = try std.mem.replaceOwned(u8, a, text, "tick=3840\n", "tick=9600\n");
        const first = std.mem.indexOf(u8, text, "[[tempo_spans]]").?;
        const after = std.mem.indexOf(u8, text[first..], "[[sounds]]").? + first;
        text = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ text[0..first], "[[tempo_spans]]\nid=\"authored-a\"\nstart_tick=0\nend_tick=3840\nstart_milli_bpm=120000\nend_milli_bpm=120000\n[[tempo_spans]]\nid=\"authored-b\"\nstart_tick=3840\nend_tick=7680\nstart_milli_bpm=150000\nend_milli_bpm=150000\n[[tempo_spans]]\nid=\"authored-c\"\nstart_tick=7680\nend_tick=11520\nstart_milli_bpm=120000\nend_milli_bpm=120000\n\n", text[after..] });
        const rule_start = std.mem.indexOf(u8, text, "[[transitions]]\nid=\"edge-1-pursuit\"").?;
        const rule_end = std.mem.indexOf(u8, text[rule_start + 1 ..], "[[transitions]]").? + rule_start + 1;
        var rule = try std.mem.replaceOwned(u8, a, text[rule_start..rule_end], "to=\"siege\"", "to=\"dawn\"");
        rule = try std.mem.replaceOwned(u8, a, rule, "selector-2-siege", "selector-0-dawn");
        rule = try std.mem.replaceOwned(u8, a, rule, "entry-2-siege", "entry-0-dawn");
        text = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ text[0..rule_start], rule, text[rule_end..] });
        const path_start = std.mem.indexOf(u8, text, "[[transition_paths]]\nid=\"path-1-pursuit\"").?;
        const path_end = std.mem.indexOf(u8, text[path_start + 1 ..], "[[transition_paths]]").? + path_start + 1;
        const path = try std.mem.replaceOwned(u8, a, text[path_start..path_end], "entry-2-siege", "entry-0-dawn");
        text = try std.fmt.allocPrint(a, "{s}{s}{s}\n{s}", .{ text[0..path_start], path, text[path_end..], "[[transitions]]\nid=\"edge-extra\"\nauthored_order=4\nfrom=\"dawn\"\nto=\"siege\"\nselector=\"selector-2-siege\"\nsource_exit=\"exit-0-dawn\"\ntarget_entry=\"entry-2-siege\"\nsync=\"authored_exit_cue\"\ncompatibility=24\nfade_ticks=240\noverlap_frames=6000\npaths={first=4,count=1}\n[[transition_paths]]\nid=\"path-extra\"\ntransition=\"edge-extra\"\nsource_exit=\"exit-0-dawn\"\ntarget_entry=\"entry-2-siege\"\nhandoff=\"continuous\"\n" });
        const frames = 268800;
        const wav = try a.alloc(u8, 44 + frames * 2);
        @memset(wav, 0);
        @memcpy(wav[0..4], "RIFF");
        std.mem.writeInt(u32, wav[4..8], @intCast(wav.len - 8), .little);
        @memcpy(wav[8..16], "WAVEfmt ");
        std.mem.writeInt(u32, wav[16..20], 16, .little);
        std.mem.writeInt(u16, wav[20..22], 1, .little);
        std.mem.writeInt(u16, wav[22..24], 1, .little);
        std.mem.writeInt(u32, wav[24..28], 48000, .little);
        std.mem.writeInt(u32, wav[28..32], 96000, .little);
        std.mem.writeInt(u16, wav[32..34], 2, .little);
        std.mem.writeInt(u16, wav[34..36], 16, .little);
        @memcpy(wav[36..40], "data");
        std.mem.writeInt(u32, wav[40..44], frames * 2, .little);
        for (0..frames) |i| std.mem.writeInt(i16, wav[44 + i * 2 ..][0..2], @intFromFloat(@sin(2 * std.math.pi * 120 * @as(f64, @floatFromInt(i)) / 48000) * 900), .little);
        diagnostic.mark("fixture.parse.before");
        var stale = try project.parse(a, text);
        defer stale.deinit();
        diagnostic.mark("fixture.parse.after");
        // Adding a named edge changes the parser's platform string index.
        // Prove the inherited creator hash is rejected before repairing only
        // this generated fixture; do not weaken production identity checks.
        var rejected: validation.source.Diagnostic = .{};
        diagnostic.mark("fixture.stale-platform.expect.before");
        try std.testing.expectError(error.InvalidGraphSourceV3, validation.source.projectTiming(a, stale.sourceAST(), .{}, &rejected));
        try std.testing.expectEqualStrings("invalid_platform_hash", rejected.code);
        try std.testing.expectEqualStrings("profile_hash", rejected.field);
        diagnostic.mark("fixture.stale-platform.expect.after");
        const stale_platform = stale.sourceAST().tables.platforms[0];
        const old_hex = std.fmt.bytesToHex(stale_platform.profile_hash, .lower);
        const refreshed = audio.runtime.virtual_voice.platformHash(stale_platform);
        const new_hex = std.fmt.bytesToHex(refreshed, .lower);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, &old_hex));
        text = try std.mem.replaceOwned(u8, a, text, &old_hex, &new_hex);
        var parsed = try project.parse(a, text);
        defer parsed.deinit();
        const actual_platform = parsed.sourceAST().tables.platforms[0];
        try std.testing.expectEqualSlices(u8, &actual_platform.profile_hash, &audio.runtime.virtual_voice.platformHash(actual_platform));
        diagnostic.mark("fixture.platform-refresh.after");
        var edits: [16]project.SoundImportEdit = undefined;
        for (parsed.sourceAST().sound_sources, 0..) |src, i| {
            const key = parsed.sourceAST().tables.sounds[src.sound].key;
            const range = parsed.sourceAST().tables.strings[key.name].bytes;
            edits[i] = .{ .id = parsed.sourceAST().tables.string_data[range.first..][0..range.count], .source = src.path, .import = .{ .source_hash = wire.scene.Hash.of(wav).bytes, .source_rate_hz = 48000, .source_layout = .mono, .source_channel_mask = 4, .loop = .{ .start = 0, .end = frames } } };
        }
        diagnostic.mark("fixture.import-bind.before");
        var bound = try project.editSoundImports(a, &parsed, &edits);
        diagnostic.mark("fixture.import-bind.after");
        defer bound.deinit();
        const bound_platform = bound.sourceAST().tables.platforms[0];
        try std.testing.expectEqualSlices(u8, &bound_platform.profile_hash, &audio.runtime.virtual_voice.platformHash(bound_platform));
        return .{ .source = try a.dupe(u8, bound.originalSource()), .wav = wav };
    }
};
fn testFiles(a: std.mem.Allocator, source: []const u8, bank_bytes: []const u8) !wire.Inputs {
    var parsed = try project.parse(a, source);
    defer parsed.deinit();
    const Bank = @FieldType(audio.assets.LoadedBank, "compiled_music");
    var loaded: audio.assets.LoadedBank = .{ .compiled_music = try Bank.load(a, bank_bytes) };
    defer loaded.deinit();
    const resolved = try wire.scene.resolveBankAuthoredTiming(&loaded, null);
    const timing = try wire.timingBytes(a, loaded.compiled_music.tables, source, bank_bytes);
    const script = try wire.scriptBytes(a, &resolved.graph);
    var p: wire.Provenance = .{ .project_sha256 = wire.scene.Hash.of(source), .policy_sha256 = wire.scene.Hash.of(TestFixture.policy), .sources = undefined };
    for (parsed.sourceAST().sound_sources, 0..) |src, i| {
        const actual = loaded.compiled_music.tables.sounds[src.sound];
        const imported = loaded.compiled_music.tables.import_reports[actual.import_report];
        p.sources[i] = .{ .sound_id = .{ .value = actual.key.id }, .path = src.path, .bytes = resolved.authored_timing.?.loop_frames * 2 + 44, .sha256 = .{ .bytes = imported.source_hash } };
    }
    const provenance = try std.json.Stringify.valueAlloc(a, p, .{});
    const manifest = try std.json.Stringify.valueAlloc(a, wire.Manifest{ .project = wire.payload("project.toml", source), .policy = wire.payload("authored-policy.json", TestFixture.policy), .bank = wire.payload("bank.smebank", bank_bytes), .timing = wire.payload("timing.json", timing), .script = wire.payload("scene-script.json", script), .provenance = wire.payload("source-provenance.json", provenance) }, .{});
    return .{ .manifest = manifest, .project = source, .policy = TestFixture.policy, .bank = bank_bytes, .timing = timing, .script = script, .provenance = provenance };
}
test "one real authored compile rejects re-signed identity substitutions and aborts changed source publication" {
    // Repeatable test: diagnostics go to stderr only. Retained diagnostic02
    // evidence is neither opened nor modified by this fixture repair.
    var diagnostic: TestDiagnostic = .{};
    producerDiagnosticBody(&diagnostic) catch |err| {
        std.debug.print("authored-producer-failure stage={s} error={s}\n", .{ diagnostic.stage, @errorName(err) });
        return err;
    };
}
fn producerDiagnosticBody(diagnostic: *TestDiagnostic) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    diagnostic.mark("fixture.before");
    const f = try TestFixture.create(a, diagnostic);
    diagnostic.mark("fixture.after");
    diagnostic.mark("validate.before");
    var parsed = try validation.validate(a, .{ .project_source = f.source, .policy = TestFixture.policy });
    defer parsed.deinit();
    diagnostic.mark("validate.after");
    var capture: Capture = .{};
    for (parsed.sourceAST().sound_sources, 0..) |src, i| capture.values[i] = .{ .path = src.path, .sound = src.sound, .bytes = @constCast(f.wav) };
    capture.count = 16;
    var failure: core.pipeline.Failure = .{};
    diagnostic.mark("compile.before");
    var product = core.pipeline.buildAuthoredScene(a, .{ .project_source = f.source, .policy = TestFixture.policy }, .{ .context = &capture, .read = Capture.read }, &failure) catch |err| {
        std.debug.print("authored-producer-compile error={s} failure={any}\n", .{ @errorName(err), failure });
        return err;
    };
    diagnostic.mark("compile.after");
    defer product.deinit();
    diagnostic.mark("baseline.files.before");
    const valid = try testFiles(a, f.source, product.bytes.?);
    diagnostic.mark("baseline.files.after");
    diagnostic.mark("baseline.verify.before");
    _ = try wire.verify(a, valid);
    diagnostic.mark("baseline.verify.after");
    const s = core.pipeline.compiler.schema;
    for (0..3) |kind| {
        std.debug.print("authored-producer-mutant index={d}\n", .{kind});
        diagnostic.mark("mutant.prepare.before");
        var ir = product.owned.ir;
        if (kind == 0) {
            const tempos = try a.dupe(s.Tempo, ir.tables.tempos);
            const data = try a.dupe(u8, ir.tables.string_data);
            const range = ir.tables.strings[tempos[0].key.name].bytes;
            try std.testing.expectEqual(@as(u32, 9), range.count);
            @memcpy(data[range.first..][0..range.count], "other-120");
            tempos[0].key.id = try audio.music.hashName("other-120");
            ir.tables.tempos = tempos;
            ir.tables.string_data = data;
        } else if (kind == 1) {
            const rules = try a.dupe(s.Transition, ir.tables.transitions);
            rules[0].authored_order += 100;
            ir.tables.transitions = rules;
        } else {
            const imports = try a.dupe(s.AudioImportReportV1, ir.tables.import_reports);
            imports[0].source_hash[0] ^= 1;
            ir.tables.import_reports = imports;
            // Preserve the bank's earlier consistency guard: an import-only
            // substitution is not yet a self-consistent provenance attack.
            diagnostic.mark("mutant.import-only.expect.before");
            try std.testing.expectError(error.AudioReportMismatch, core.pipeline.bank.build(a, ir));
            diagnostic.mark("mutant.import-only.expect.after");
            const quality = try a.dupe(s.AudioQualityReportV1, ir.tables.quality_reports);
            const touched = try a.alloc(bool, quality.len);
            @memset(touched, false);
            var affected_sounds: usize = 0;
            var affected_reports: usize = 0;
            for (ir.tables.sounds) |sound| {
                if (sound.import_report != 0) continue;
                affected_sounds += 1;
                for ([_]u32{ sound.quality_report, sound.encoded_quality_report }) |index| {
                    try std.testing.expect(index != s.none and index < quality.len);
                    // This fixture has distinct normalized and encoded reports
                    // per sound; never silently modify a shared report owner.
                    try std.testing.expect(!touched[index]);
                    touched[index] = true;
                    affected_reports += 1;
                    quality[index].source_hash = imports[0].source_hash;
                }
            }
            try std.testing.expectEqual(@as(usize, 1), affected_sounds);
            try std.testing.expectEqual(@as(usize, 2), affected_reports);
            std.debug.print("authored-producer-mutant source-substitution sounds={d} quality_reports={d}\n", .{ affected_sounds, affected_reports });
            for (ir.tables.sounds) |sound| {
                if (sound.import_report == 0) continue;
                try std.testing.expect(!touched[sound.quality_report]);
                if (sound.encoded_quality_report != s.none) try std.testing.expect(!touched[sound.encoded_quality_report]);
            }
            // Exact whole-record checks retain every other hash, PCM statistic,
            // policy and identity. Original product-owned tables stay immutable.
            for (quality, ir.tables.quality_reports, 0..) |changed_report, original, index| {
                var expected = original;
                if (touched[index]) expected.source_hash = imports[0].source_hash;
                try std.testing.expect(std.meta.eql(expected, changed_report));
            }
            for (imports, product.owned.ir.tables.import_reports, 0..) |changed_import, original, index| {
                var expected = original;
                if (index == 0) expected.source_hash[0] ^= 1;
                try std.testing.expect(std.meta.eql(expected, changed_import));
            }
            ir.tables.quality_reports = quality;
        }
        diagnostic.mark("mutant.prepare.after");
        diagnostic.mark("mutant.bank.before");
        const changed = try core.pipeline.bank.build(a, ir);
        diagnostic.mark("mutant.bank.after");
        diagnostic.mark("mutant.files.before");
        const resigned = try testFiles(a, f.source, changed);
        diagnostic.mark("mutant.files.after");
        diagnostic.mark("mutant.expect.before");
        if (kind == 2) try std.testing.expectError(error.AuthoredProvenanceMismatch, wire.verify(a, resigned)) else try std.testing.expectError(error.AuthoredSourceBankMismatch, wire.verify(a, resigned));
        diagnostic.mark("mutant.expect.after");
    }
    diagnostic.mark("publication.fixture.before");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.toml", .data = "changed after source capture" });
    var writer: Writer = .{ .allocator = a, .files = valid, .root = tmp.dir, .policy_path = "policy.json", .capture = &capture, .overlay_path = null };
    var status: core.publication.PublicationStatus = .{};
    diagnostic.mark("publication.fixture.after");
    diagnostic.mark("publication.expect.before");
    try std.testing.expectError(error.ProtectedSourceChanged, core.publication.publish(std.testing.io, tmp.dir, "fresh", .{ .context = &writer, .write = Writer.write }, .none, &status));
    diagnostic.mark("publication.expect.after");
    diagnostic.mark("publication.cleanup-assert.before");
    try std.testing.expect(!status.payload_published);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "fresh", .{}));
    diagnostic.mark("publication.cleanup-assert.after");
}
