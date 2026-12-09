//! New TASK017 shared orchestration consumers. These exercise ordinary producer
//! and loader APIs; they do not replace the blocked TASK003/006 reviews.
const std = @import("std");
const author = @import("sme-author-pipeline");
const project = @import("sme-author-project");
const f = @import("sme-media-pipeline-fixtures");
const imports = @import("sme-import-fixtures");
const fixture = @import("sme-author-pipeline-fixture");
const a = std.testing.allocator;
const io = std.testing.io;
const s = author.compiler.schema;

test "ordinary pipeline rejects sidechain metadata before opening media" {
    const source = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(source);
    const declared = try std.mem.concat(a, u8, &.{ source, "\n[[author_metadata]]\nid=\"bugu.fixed-sidechain.v1\"\noptional=true\nvalue=\"{}\"\n" });
    defer a.free(declared);
    var parsed = try project.parse(a, declared);
    defer parsed.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // No media paths exist. A missing gate would instead attempt source I/O.
    var resolver: author.media.DirectoryResolver = .{ .io = io, .dir = tmp.dir };
    var failure: author.Failure = .{};
    try std.testing.expectError(error.SidechainRequiresExplicitBundle, author.build(a, &parsed, resolver.resolver(), .{}, &failure));
}
fn write(dir: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    const file = try dir.createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}
fn setup(dir: std.Io.Dir, text: []const u8, bytes: []const u8) !void {
    try dir.createDir(io, "audio", .default_dir);
    try dir.createDir(io, "markers", .default_dir);
    try write(dir, "project.toml", text);
    try write(dir, "audio/private-recording.wav", bytes);
}
fn rendered(view: author.reports.View) ![]u8 {
    const buffer = try a.alloc(u8, 256 * 1024);
    defer a.free(buffer);
    return a.dupe(u8, try author.reports.render(view, buffer));
}

test "author orchestration reads actual project media then registered passes and deterministic bank" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(text);
    try setup(tmp.dir, text, f.src44100);
    var input = try project.read(a, io, tmp.dir);
    defer input.deinit();
    var resolver: author.media.DirectoryResolver = .{ .io = io, .dir = tmp.dir };
    var failure: author.Failure = .{};
    var first = try author.build(a, &input, resolver.resolver(), .{}, &failure);
    defer first.deinit();
    var second = try author.build(a, &input, resolver.resolver(), .{}, &failure);
    defer second.deinit();
    try std.testing.expectEqualSlices(u8, first.bytes.?, second.bytes.?);
    try std.testing.expectEqualDeep(first.artifact_hash, second.artifact_hash);
    var loaded = try author.inspect(a, first.bytes.?);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u64, 2400), loaded.tables.sounds[0].frames);
    try std.testing.expectEqual(@as(u32, 44100), loaded.tables.import_reports[0].source_sample_rate);
    try std.testing.expectEqual(@as(u32, 48000), loaded.tables.import_reports[0].target_sample_rate);
    try std.testing.expectEqual(@as(u64, 2400), loaded.tables.tempos[0].total_frames);
    try std.testing.expect(loaded.tables.tempo_queries.len > 0);
    const report = try rendered(first.report());
    defer a.free(report);
    const again = try rendered(second.report());
    defer a.free(again);
    try std.testing.expectEqualStrings(report, again);
    for ([_][]const u8{ "private-recording", "production note", "audio/", "vendor.note" }) |private| try std.testing.expect(std.mem.indexOf(u8, report, private) == null);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"canonical_source_sha256\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"artifact_sha256\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"bank_content_hash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"runtime_previewed\": false") != null);
    const inspect_json = try rendered(author.inspectReport(&loaded, first.bytes.?));
    defer a.free(inspect_json);
    try std.testing.expect(std.mem.indexOf(u8, inspect_json, "\"storage_decisions\": null") != null);
    try std.testing.expect(std.mem.indexOf(u8, inspect_json, "\"canonical_source_sha256\": null") != null);
}

test "author bank production uses actual forced streaming and encoded quality descriptors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const resident_source = try fixture.source(a, 9596, 1, "mono", 4);
    defer a.free(resident_source);
    const text = try std.mem.replaceOwned(u8, a, resident_source, "\"bus\",\"multichannel\"", "\"bus\",\"streaming\",\"multichannel\"");
    defer a.free(text);
    try setup(tmp.dir, text, f.mono);
    var input = try project.read(a, io, tmp.dir);
    defer input.deinit();
    var resolver: author.media.DirectoryResolver = .{ .io = io, .dir = tmp.dir };
    var failure: author.Failure = .{};
    var result = try author.build(a, &input, resolver.resolver(), .{ .seek_interval_frames = 480 }, &failure);
    defer result.deinit();
    var loaded = try author.inspect(a, result.bytes.?);
    defer loaded.deinit();
    const sound = loaded.tables.sounds[0];
    try std.testing.expectEqual(s.Storage.streaming, sound.storage);
    try std.testing.expect(result.owned.storage_decisions[0].forced_streaming);
    try std.testing.expectEqual(s.CodecKind.ogg_opus, loaded.tables.codecs[sound.codec].kind);
    try std.testing.expect(sound.seeks.count > 0 and sound.chunks.count > 0);
    try std.testing.expect(sound.encoded_quality_report != s.none);
    try std.testing.expect(std.mem.startsWith(u8, loaded.tables.blob[@intCast(sound.blob_offset)..], "OggS"));
    const report = try rendered(result.report());
    defer a.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"forced_streaming\": true") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "decoded_encoded") != null);
}

test "author analysis preserves official 44.1 and 96 kHz multichannel import reports" {
    for ([_]usize{ 1, 10 }) |index| {
        const sample = imports.cases[index];
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const text = try fixture.source(a, 1_048_576, sample.channels, if (sample.channels == 2) "stereo" else "surround_5_1", if (sample.channels == 2) 3 else 63);
        defer a.free(text);
        try setup(tmp.dir, text, sample.bytes);
        var input = try project.read(a, io, tmp.dir);
        defer input.deinit();
        var resolver: author.media.DirectoryResolver = .{ .io = io, .dir = tmp.dir };
        var failure: author.Failure = .{};
        var result = try author.importMedia(a, &input, resolver.resolver(), .{}, &failure);
        defer result.deinit();
        try std.testing.expect(result.bytes == null);
        const report = result.owned.ir.tables.import_reports[0];
        try std.testing.expectEqual(sample.rate, report.source_sample_rate);
        try std.testing.expectEqual(sample.target_frames, report.target_frames);
        try std.testing.expectEqual(sample.channels, report.channels);
        const json = try rendered(result.report());
        defer a.free(json);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"scope\": \"media\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"bank_validated\": false") != null);
    }
}

test "author quality failure retains exact measured sound report without a product" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(text);
    try setup(tmp.dir, text, f.dc);
    var input = try project.read(a, io, tmp.dir);
    defer input.deinit();
    var resolver: author.media.DirectoryResolver = .{ .io = io, .dir = tmp.dir };
    var failure: author.Failure = .{};
    try std.testing.expectError(error.AudioQualityGateFailed, author.build(a, &input, resolver.resolver(), .{ .sound_options = &.{.{ .sound = 0, .policy = .{ .dc_severity = .fail } }} }, &failure));
    try std.testing.expectEqual(author.Stage.media, failure.stage);
    try std.testing.expectEqual(input.sourceAST().tables.sounds[0].key.id, failure.sound_id.?);
    try std.testing.expect(failure.quality_report.?.failures != 0);
    try std.testing.expectEqual(author.quality.Verdict.fail, failure.quality_report.?.verdict);
}

test "author missing required producer fails before source reads and does not bypass registry" {
    var input = try project.new(a, .{});
    defer input.deinit();
    const RejectReads = struct {
        calls: usize = 0,
        fn read(ctx: *anyopaque, _: std.mem.Allocator, _: author.compiler.SoundSource, _: usize) author.media.Error![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return error.SourceReadFailed;
        }
    };
    var reader: RejectReads = .{};
    var failure: author.Failure = .{};
    try std.testing.expectError(error.MissingRequiredPass, author.build(a, &input, .{ .context = &reader, .read = RejectReads.read }, .{}, &failure));
    try std.testing.expectEqual(@as(usize, 0), reader.calls);
    try std.testing.expectEqual(author.Stage.registry, failure.stage);
}

test "author media read error has public source identity and domain errors have no stale identity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(text);
    var input = try project.parse(a, text);
    defer input.deinit();
    var resolver: author.media.DirectoryResolver = .{ .io = io, .dir = tmp.dir };
    var failure: author.Failure = .{};
    try std.testing.expectError(error.SourceReadFailed, author.build(a, &input, resolver.resolver(), .{}, &failure));
    try std.testing.expectEqual(author.Stage.media, failure.stage);
    try std.testing.expectEqual(input.sourceAST().tables.sounds[0].key.id, failure.sound_id.?);
    const broken = try std.mem.replaceOwned(u8, a, text, "end_tick=800", "end_tick=801");
    defer a.free(broken);
    try setup(tmp.dir, broken, f.mono);
    var bad = try project.read(a, io, tmp.dir);
    defer bad.deinit();
    if (author.build(a, &bad, resolver.resolver(), .{}, &failure)) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    try std.testing.expectEqual(author.Stage.domain, failure.stage);
    try std.testing.expect(failure.sound_id == null and failure.quality_report == null);
}

test "author report capacity failure is explicit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(text);
    try setup(tmp.dir, text, f.mono);
    var input = try project.read(a, io, tmp.dir);
    defer input.deinit();
    var resolver: author.media.DirectoryResolver = .{ .io = io, .dir = tmp.dir };
    var failure: author.Failure = .{};
    var result = try author.importMedia(a, &input, resolver.resolver(), .{}, &failure);
    defer result.deinit();
    var small: [32]u8 = undefined;
    try std.testing.expectError(error.WriteFailed, author.reports.render(result.report(), &small));
}
