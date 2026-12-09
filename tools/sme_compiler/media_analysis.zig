//! Actual pre-arrangement source analysis. No storage assignment, producer proof,
//! bank qualification, implicit segment or alternate codec/quality algorithm.
const std = @import("std");
pub const importer = @import("sme-import");
pub const quality = @import("sme-audio-quality");
pub const Error = importer.Error || quality.Error || error{UnsupportedSourceFormat};
pub const Options = struct {
    import: importer.Options = .{},
    policy: quality.QualityPolicyV1 = .{},
    /// Actual selected source profile, not a fabricated compiled-bank identity.
    profile_hash: quality.Hash,
};
pub const View = struct {
    schema_version: u32 = 1,
    scope: enum { pre_arrangement } = .pre_arrangement,
    source_import: importer.ImportReport,
    marker_remaps: []const importer.MappedMarker,
    normalized_quality: quality.Report,
    loop_basis: enum { source_metadata, absent },
    normalized_source_quality_checked: bool = true,
    segment_alignment_checked: bool = false,
    segment_loop_quality_checked: bool = false,
    storage_decided: bool = false,
    encoded_media_checked: bool = false,
    domain_validated: bool = false,
    bank_validated: bool = false,
    runtime_previewed: bool = false,
};
pub const OwnedSourceAnalysis = struct {
    audio: importer.NormalizedAudio,
    normalized_quality: quality.Report,
    pub fn deinit(self: *OwnedSourceAnalysis) void {
        self.audio.deinit();
        self.* = undefined;
    }
    /// Borrows original-frame/normalized facts, never PCM or host/source paths.
    pub fn view(self: *const OwnedSourceAnalysis) View {
        return .{
            .source_import = self.audio.report,
            .marker_remaps = self.audio.markers,
            .normalized_quality = self.normalized_quality,
            .loop_basis = if (self.audio.loop != null) .source_metadata else .absent,
        };
    }
};

/// Original bytes are decoded by the official importer. Only actual source-loop
/// metadata is scanned here; the later full pipeline owns effective segment-loop
/// quality, alignment, storage and encoded-stage checks. No fallback is installed.
pub fn analyzeOriginal(allocator: std.mem.Allocator, original: []const u8, options: Options, failed_report: *?quality.Report) Error!OwnedSourceAnalysis {
    failed_report.* = null;
    var audio = if (std.mem.startsWith(u8, original, "RIFF"))
        try importer.importWav(allocator, original, options.import)
    else if (std.mem.startsWith(u8, original, "OggS"))
        try importer.importOpus(allocator, original, options.import)
    else
        return error.UnsupportedSourceFormat;
    errdefer audio.deinit();
    const report = try quality.scan(allocator, .{
        .samples = audio.samples,
        .layout = audio.layout,
        .channel_mask = audio.report.channel_mask,
        .source_hash = audio.report.source_hash,
        .profile_hash = options.profile_hash,
        .loop = if (audio.loop) |loop| .{ .start = loop.start, .end = loop.end } else null,
    }, options.policy);
    report.requirePassed() catch |err| {
        failed_report.* = report;
        return err;
    };
    return .{ .audio = audio, .normalized_quality = report };
}
