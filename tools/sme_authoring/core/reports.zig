//! Deterministic report view over real typed producer or loaded-bank products.
//! Numeric IDs and hashes only: no source paths, author metadata, labels, clocks,
//! machine data, native padding, or filesystem error text are serialized.
const std = @import("std");
const compiler = @import("sme-compiler");
const s = compiler.schema;
pub const max_bytes = 16 * 1024 * 1024;
pub const Scope = enum { media, compiled, inspected };
pub const View = struct {
    scope: Scope,
    metadata: s.Metadata,
    tables: s.Tables,
    source_hash: ?s.Hash = null,
    artifact_hash: ?s.Hash = null,
    content_hash: ?s.Hash = null,
    bank_bytes: ?u64 = null,
    /// Authored request decisions are deliberately unavailable when inspecting
    /// a binary: they are not recoverable from its final storage fields.
    storage_decisions: ?[]const compiler.StorageDecisionV1 = null,
    pub fn jsonStringify(self: View, j: anytype) !void {
        try j.beginObject();
        try field(j, "schema_version", @as(u8, 1));
        try field(j, "scope", @tagName(self.scope));
        try field(j, "media_validated", self.scope != .inspected);
        try field(j, "stored_media_provenance_checked", self.scope == .inspected);
        try field(j, "bank_validated", self.scope != .media);
        try field(j, "runtime_previewed", false);
        try hashField(j, "canonical_source_sha256", self.source_hash);
        try hashField(j, "artifact_sha256", self.artifact_hash);
        try hashField(j, "bank_content_hash", self.content_hash);
        try field(j, "bank_bytes", self.bank_bytes);
        try field(j, "generation", self.metadata.generation);
        try field(j, "required_capabilities", self.metadata.required_capabilities);
        try field(j, "optional_capabilities", self.metadata.optional_capabilities);
        try field(j, "profile_id", self.tables.platforms[self.metadata.profile].key.id);
        try j.objectField("profile_budget");
        const p = self.tables.platforms[self.metadata.profile];
        try j.write(.{ .resident_limit_bytes = p.resident_limit_bytes, .max_bank_bytes = p.max_bank_bytes, .max_blob_bytes = p.max_blob_bytes, .max_chunk_bytes = p.max_chunk_bytes, .max_table_records = p.max_table_records, .max_grid_entries = p.max_grid_entries });
        try j.objectField("table_counts");
        try j.beginObject();
        inline for (std.meta.fields(s.Tables)) |f| try field(j, f.name, @field(self.tables, f.name).len);
        try j.endObject();
        try field(j, "storage_decisions", self.storage_decisions);
        try j.objectField("sounds");
        try j.beginArray();
        // Source/serialized table order is canonical semantic order. Sorting by
        // labels would break positional ranges; no filesystem iteration occurs.
        for (self.tables.sounds) |sound| {
            try j.beginObject();
            try field(j, "sound_id", sound.key.id);
            try field(j, "storage", sound.storage);
            try field(j, "frames", sound.frames);
            try field(j, "channels", sound.channels);
            try field(j, "layout", sound.layout);
            try field(j, "channel_mask", sound.channel_mask);
            try hashField(j, "normalized_sha256", sound.normalized_hash);
            try hashField(j, "media_sha256", sound.audio_hash);
            try field(j, "blob_bytes", sound.blob_length);
            try field(j, "chunk_count", sound.chunks.count);
            try field(j, "seek_entry_count", sound.seeks.count);
            try field(j, "codec", self.tables.codecs[sound.codec]);
            try field(j, "import", self.tables.import_reports[sound.import_report]);
            try field(j, "quality", self.tables.quality_reports[sound.quality_report]);
            try field(j, "encoded_quality", if (sound.encoded_quality_report == s.none) @as(?s.AudioQualityReportV1, null) else self.tables.quality_reports[sound.encoded_quality_report]);
            try j.endObject();
        }
        try j.endArray();
        try field(j, "import_policies", self.tables.import_policies);
        try field(j, "marker_remaps", self.tables.remaps);
        try j.objectField("dependencies");
        try j.beginArray();
        for (self.tables.layers) |layer| {
            try j.write(.{ .layer_id = layer.key.id, .segment_id = if (layer.segment < self.tables.segments.len) self.tables.segments[layer.segment].key.id else @as(?u64, null), .sound_id = if (layer.sound < self.tables.sounds.len) self.tables.sounds[layer.sound].key.id else @as(?u64, null) });
        }
        try j.endArray();
        try j.endObject();
    }
};
fn field(j: anytype, name: []const u8, value: anytype) !void {
    try j.objectField(name);
    try j.write(value);
}
fn hashField(j: anytype, name: []const u8, value: ?s.Hash) !void {
    try j.objectField(name);
    if (value) |h| {
        const hex = std.fmt.bytesToHex(h, .lower);
        try j.write(@as([]const u8, &hex));
    } else try j.write(null);
}
/// Caller-provided bounded storage also lets the CLI prepare every required
/// output before publishing the bank. A report overflow is a real failure.
pub fn render(view: View, buffer: []u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer[0..@min(buffer.len, max_bytes)]);
    try std.json.Stringify.value(view, .{ .whitespace = .indent_2 }, &writer);
    try writer.writeByte('\n');
    return writer.buffered();
}
