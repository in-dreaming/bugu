//! SOURCE-ONLY candidate: authored controls for a fixed V3 sidechain profile.
//! Embed under author_metadata key metadata_id. The enclosing project hash
//! binds the definition; this parser grants no runtime capability or V3 upgrade.
//! No graph paths, Bus IDs, topology or compressor parameters are authorable.
//! Runtime qualification and project history remain caller obligations.
//! authorSave integration is not connected by this source-only parser.
const std = @import("std");

pub const metadata_id = "bugu.fixed-sidechain.v1";
pub const schema = "bugu.sme.fixed-sidechain-author/v1";
pub const profile = "v3_stinger_fixed_bus_sidechain_v1";
pub const max_document_bytes = 1024;
pub const min_music_gain_db: i8 = -60;
pub const max_music_gain_db: i8 = 0;

/// Schema constants, never parsed from author JSON. Music and Stinger each
/// feed Master at unity. Music's compressor detector receives actual Stinger
/// PCM, not an envelope proxy or an additional voice. All buses are stereo.
pub const Fixed = struct {
    pub const sample_rate_hz: u32 = 48_000;
    pub const meter_window_frames: u32 = 4800;
    pub const signal_cap_db: f32 = 12;
    pub const automation_cap_db: f32 = 0;
    pub const combined_cap_db: f32 = 12;
    // Runtime weights=null selects canonical equal stereo weights.
    pub const bus_count: u8 = 3;
    pub const channels: u8 = 2;
    pub const edge_count: u8 = 2;
    pub const edge_gain: f32 = 1;
    pub const detector_peak_window_frames: u32 = 1;
    pub const detector_rms_window_frames: u32 = 1;
    pub const threshold_db: f32 = -18;
    pub const ratio: f32 = 4;
    pub const knee_db: f32 = 0;
    pub const attack_frames: u32 = 0;
    pub const hold_frames: u32 = 0;
    pub const release_frames: u32 = 0;
    pub const lookahead_frames: u32 = 0;
    pub const makeup_db: f32 = 0;
    pub const additional_voice_count: u8 = 0;
};

/// Owned scalar values survive destruction of the temporary JSON parse tree.
/// No defaults: both controls must be authored, even when sidechain is disabled.
pub const Definition = struct {
    music_gain_db: i8,
    sidechain_enabled: bool,
};

fn get(root: std.json.Value, key: []const u8) !std.json.Value {
    return root.object.get(key) orelse error.MissingFixedSidechainField;
}

fn string(value: std.json.Value) ![]const u8 {
    if (value != .string) return error.InvalidFixedSidechainField;
    return value.string;
}

fn musicGain(value: std.json.Value) !i8 {
    // Keep the original numeric lexeme: neither fractional/exponent forms nor
    // large integers rounded to an in-range float may cross this boundary.
    if (value != .number_string) return error.InvalidFixedSidechainGain;
    const text = value.number_string;
    if (text.len == 0) return error.InvalidFixedSidechainGain;
    const digits = if (text[0] == '-') text[1..] else text;
    if (digits.len == 0) return error.InvalidFixedSidechainGain;
    for (digits) |c| if (c < '0' or c > '9') return error.InvalidFixedSidechainGain;
    const gain = std.fmt.parseInt(i8, text, 10) catch return error.InvalidFixedSidechainGain;
    if (gain < min_music_gain_db or gain > max_music_gain_db) return error.InvalidFixedSidechainGain;
    return gain;
}

pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Definition {
    if (bytes.len == 0 or bytes.len > max_document_bytes) return error.InvalidFixedSidechainDocument;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
    });
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.InvalidFixedSidechainDocument;
    const fields = [_][]const u8{ "schema", "profile", "music_gain_db", "sidechain_enabled" };
    if (root.object.count() != fields.len) return error.InvalidFixedSidechainField;
    for (fields) |field| _ = try get(root, field);
    if (!std.mem.eql(u8, try string(try get(root, "schema")), schema)) return error.UnsupportedFixedSidechainSchema;
    if (!std.mem.eql(u8, try string(try get(root, "profile")), profile)) return error.UnsupportedFixedSidechainProfile;
    const enabled = try get(root, "sidechain_enabled");
    if (enabled != .bool) return error.InvalidFixedSidechainEnabled;
    return .{
        .music_gain_db = try musicGain(try get(root, "music_gain_db")),
        .sidechain_enabled = enabled.bool,
    };
}
