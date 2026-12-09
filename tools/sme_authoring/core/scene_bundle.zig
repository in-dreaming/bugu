//! Author-side ordinary compiler consumer. No runtime execution or new media algorithm.
const std = @import("std");
const audio = @import("bugu_audio");
const project = @import("sme-author-project");
pub const pipeline = @import("sme-author-pipeline");
pub const shared = @import("sme-scene-bundle");
pub const publication = @import("sme-author-publication");
pub const max_bank_bytes = 16 * 1024 * 1024;
pub const max_json_bytes = 64 * 1024;
pub const max_script_bytes = 16 * 1024;
pub const Fault = enum { none, reserve, file_write, file_sync, publish };
pub const Failure = struct {
    stage: enum { spec, script, compile, bank, contract, inspect, publish } = .spec,
    detail: shared.Diagnostic = .{},
    compiler: pipeline.Failure = .{},
};
pub fn hash(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}
fn detail(failure: *Failure, field: []const u8, code: []const u8) void {
    failure.detail = .{};
    const len = @min(field.len, failure.detail.field.len);
    @memcpy(failure.detail.field[0..len], field[0..len]);
    failure.detail.len = len;
    failure.detail.code = code;
}
/// Existing resolver uses component-relative no-follow opens, NONBLOCK leaf,
/// ordinary-file fstat and exact-length read with EOF; do not replace with cwd IO.
pub fn readFile(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, path: []const u8, cap: usize) ![]u8 {
    var directory: pipeline.media.DirectoryResolver = .{ .io = io, .dir = root };
    const resolver = directory.resolver();
    return resolver.read(resolver.context, a, .{ .sound = 0, .path = path }, cap);
}
const Capture = struct {
    underlying: pipeline.media.SourceResolver,
    input: *const project.Project,
    entries: [16]shared.SourceProvenance = undefined,
    count: usize = 0,
    total: usize = 0,
    fn read(raw: *anyopaque, a: std.mem.Allocator, source: pipeline.compiler.SoundSource, cap: usize) pipeline.media.Error![]u8 {
        const self: *Capture = @ptrCast(@alignCast(raw));
        const bytes = try self.underlying.read(self.underlying.context, a, source, cap);
        errdefer a.free(bytes);
        const digest = hash(bytes);
        const sounds = self.input.sourceAST().tables.sounds;
        if (source.sound >= sounds.len) return error.InvalidReference;
        const sound_id = sounds[source.sound].key.id;
        for (self.entries[0..self.count]) |entry| {
            const same_path = std.mem.eql(u8, entry.path, source.path);
            if (same_path and (entry.bytes != bytes.len or !std.mem.eql(u8, &entry.sha256, &digest))) return error.SourceReadFailed;
            if (entry.sound_id == sound_id) {
                if (!same_path) return error.SourceReadFailed;
                return bytes;
            }
        }
        if (self.count == self.entries.len or bytes.len > max_bank_bytes - self.total) return error.ResourceLimitExceeded;
        self.entries[self.count] = .{ .sound_id = sound_id, .path = source.path, .bytes = bytes.len, .sha256 = digest };
        self.count += 1;
        self.total += bytes.len;
        return bytes;
    }
};
pub const Summary = struct {
    schema: []const u8 = "bugu.sme.scene-author-result/v1",
    scope: []const u8 = "bundle_integrity_not_runtime_admission",
    bank_sha256: [64]u8,
    script_sha256: [64]u8,
    manifest_sha256: [64]u8,
    bank_bytes: usize,
    script_bytes: usize,
    manifest_bytes: usize,
    pub fn jsonStringify(self: Summary, j: anytype) !void {
        try j.write(.{ .schema = self.schema, .scope = self.scope,
            .bank_sha256 = @as([]const u8, &self.bank_sha256), .script_sha256 = @as([]const u8, &self.script_sha256),
            .manifest_sha256 = @as([]const u8, &self.manifest_sha256), .bank_bytes = self.bank_bytes,
            .script_bytes = self.script_bytes, .manifest_bytes = self.manifest_bytes });
    }
};
pub const Bundle = struct {
    allocator: std.mem.Allocator,
    product: pipeline.Product,
    script: []u8,
    manifest: []u8,
    pub fn deinit(self: *Bundle) void {
        self.product.deinit();
        self.allocator.free(self.script);
        self.allocator.free(self.manifest);
        self.* = undefined;
    }
    pub fn summary(self: *const Bundle) Summary {
        return summaryBytes(self.product.bytes.?, self.script, self.manifest);
    }
    pub fn publish(self: *const Bundle, io: std.Io, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *publication.PublicationStatus) !void {
        var writer: Writer = .{ .bundle = self, .fault = fault };
        try publication.publish(io, parent, name, .{ .context = &writer, .write = Writer.write }, switch (fault) { .reserve => .reserve, .publish => .publish, else => .none }, status);
    }
};
fn summaryBytes(bank: []const u8, script: []const u8, manifest: []const u8) Summary {
    return .{ .bank_sha256 = hash(bank), .script_sha256 = hash(script), .manifest_sha256 = hash(manifest), .bank_bytes = bank.len, .script_bytes = script.len, .manifest_bytes = manifest.len };
}
const Writer = struct {
    bundle: *const Bundle,
    fault: Fault,
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *Writer = @ptrCast(@alignCast(raw));
        const files = [_]struct { name: []const u8, bytes: []const u8 }{
            .{ .name = "bank.smebank", .bytes = self.bundle.product.bytes.? },
            .{ .name = "scene-script.json", .bytes = self.bundle.script },
            .{ .name = "manifest.json", .bytes = self.bundle.manifest },
        };
        for (files) |item| {
            const file = try root.createFile(io, item.name, .{ .exclusive = true });
            defer file.close(io);
            if (self.fault == .file_write) return error.InjectedSceneOutputFailure;
            try file.writeStreamingAll(io, item.bytes);
            if (self.fault == .file_sync) return error.InjectedSceneOutputFailure;
            try file.sync(io);
        }
    }
};
/// Only the explicit V2 scene host retains bounded unarranged catalog media.
/// The caller owns storage for the synchronous pipeline invocation.
pub fn pipelineOptions(spec: *const shared.Spec, input: *const project.Project, storage: *[16]pipeline.media.SoundOptions) !pipeline.Options {
    if (std.mem.eql(u8, spec.schema, shared.author_schema)) return .{};
    if (!std.mem.eql(u8, spec.schema, shared.author_schema_v2)) return error.InvalidSceneBundle;
    if (input.sourceAST().tables.sounds.len != storage.len) return error.InvalidSceneBundle;
    for (storage, 0..) |*options, i| options.* = .{ .sound = @intCast(i), .unarranged_streaming_library = true };
    return .{ .sound_options = storage };
}
pub fn prepare(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, input: *const project.Project, spec_path: []const u8, failure: *Failure) !Bundle {
    failure.* = .{};
    for (input.metadata()) |entry| if (std.mem.eql(u8, entry.id, "bugu.fixed-sidechain.v1")) return error.SidechainRequiresExplicitBundle;
    detail(failure, "--scene", "scene.SpecRead");
    const spec_bytes = try readFile(a, io, root, spec_path, max_json_bytes);
    defer a.free(spec_bytes);
    var parsed = try shared.parseSpec(a, spec_bytes, &failure.detail);
    defer parsed.deinit();
    failure.stage = .script;
    detail(failure, "script", "scene.ScriptRead");
    const script = try readFile(a, io, root, parsed.value.script, max_script_bytes);
    errdefer a.free(script);
    failure.stage = .compile;
    failure.detail = .{};
    var directory: pipeline.media.DirectoryResolver = .{ .io = io, .dir = root };
    var capture: Capture = .{ .underlying = directory.resolver(), .input = input };
    var sound_options: [16]pipeline.media.SoundOptions = undefined;
    const options = try pipelineOptions(&parsed.value, input, &sound_options);
    var product = try pipeline.build(a, input, .{ .context = &capture, .read = Capture.read }, options, &failure.compiler);
    errdefer product.deinit();
    failure.stage = .bank;
    if (product.bytes.?.len > max_bank_bytes) return error.ResourceLimitExceeded;
    var loaded = try audio.assets.loadExplicit(io, a, .{ .compiled_music = product.bytes.? });
    defer loaded.deinit();
    failure.stage = .contract;
    if (capture.count != 16) {
        detail(failure, "sources", "scene.SourceCount");
        return error.InvalidSceneBundle;
    }
    const resolved = try shared.resolve(a, &parsed.value, &loaded, script, &failure.detail);
    const provenance: shared.Provenance = .{ .project_sha256 = hash(input.originalSource()), .sources = capture.entries };
    const manifest = try shared.encodeManifest(a, &parsed.value, &resolved, product.bytes.?, script, &provenance, &failure.detail);
    errdefer a.free(manifest);
    if (manifest.len > max_json_bytes) return error.ResourceLimitExceeded;
    return .{ .allocator = a, .product = product, .script = script, .manifest = manifest };
}
pub fn inspect(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, failure: *Failure) !Summary {
    failure.* = .{ .stage = .inspect };
    // Enumerate the held directory itself; reject hidden/extra entries, links and directories.
    var directory = try root.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer directory.close(io);
    var iterator = directory.iterate();
    var count: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or !(std.mem.eql(u8, entry.name, "bank.smebank") or std.mem.eql(u8, entry.name, "scene-script.json") or std.mem.eql(u8, entry.name, "manifest.json"))) {
            detail(failure, entry.name, "scene.UnexpectedEntry");
            return error.InvalidSceneBundle;
        }
        count += 1;
    }
    if (count != 3) { detail(failure, "bundle", "scene.FileCount"); return error.InvalidSceneBundle; }
    detail(failure, "bank.smebank", "scene.BankRead");
    const bank = try readFile(a, io, directory, "bank.smebank", max_bank_bytes);
    defer a.free(bank);
    detail(failure, "scene-script.json", "scene.ScriptRead");
    const script = try readFile(a, io, directory, "scene-script.json", max_script_bytes);
    defer a.free(script);
    detail(failure, "manifest.json", "scene.ManifestRead");
    const manifest = try readFile(a, io, directory, "manifest.json", max_json_bytes);
    defer a.free(manifest);
    detail(failure, "bank.smebank", "scene.BankDecode");
    _ = try shared.inspectVerified(a, manifest, bank, script, &failure.detail);
    return summaryBytes(bank, script, manifest);
}
