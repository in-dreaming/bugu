//! Shared authored source admission. Literal project is the sole timing model.
const std = @import("std");
const project = @import("sme-author-project");
pub const source = @import("sme-author-authored-scene-source-v1");
const overlay = @import("sme-stinger-overlay-source-v1");
const sidechain = @import("sme-fixed-sidechain-source-v1");
pub const Inputs = struct { project_source: []const u8, policy: []const u8, overlay_definition: ?[]const u8 = null, overlay_wav: ?[]const u8 = null, sidechain_definition: ?[]const u8 = null };
pub const Policy = struct {
    schema: []const u8 = "bugu.sme.authored-scene-policy/v1",
    max_regions: u32 = 8,
    max_source_frames: u64 = 384000,
    pub fn parse(a: std.mem.Allocator, bytes: []const u8) !source.timing_contract.ConfigV1 {
        if (bytes.len == 0 or bytes.len > 4096) return error.InvalidAuthoredTimingPolicy;
        var raw = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .parse_numbers = false });
        defer raw.deinit();
        if (raw.value != .object or raw.value.object.count() != 3) return error.InvalidAuthoredTimingPolicy;
        const schema = raw.value.object.get("schema") orelse return error.InvalidAuthoredTimingPolicy;
        if (schema != .string or !std.mem.eql(u8, schema.string, "bugu.sme.authored-scene-policy/v1")) return error.InvalidAuthoredTimingPolicy;
        const config: source.timing_contract.ConfigV1 = .{ .max_regions = @intCast(try natural(raw.value.object.get("max_regions") orelse return error.InvalidAuthoredTimingPolicy)), .max_source_frames = try natural(raw.value.object.get("max_source_frames") orelse return error.InvalidAuthoredTimingPolicy) };
        try config.validate();
        return config;
    }
};
fn natural(value: std.json.Value) !u32 {
    if (value != .number_string or value.number_string.len == 0) return error.InvalidAuthoredTimingPolicy;
    for (value.number_string) |c| if (c < '0' or c > '9') return error.InvalidAuthoredTimingPolicy;
    return std.fmt.parseInt(u32, value.number_string, 10);
}
fn declaration(parsed: *const project.Project, id: []const u8) ?[]const u8 {
    for (parsed.metadata()) |entry| if (std.mem.eql(u8, entry.id, id)) return entry.value;
    return null;
}
pub fn validate(a: std.mem.Allocator, input: Inputs) !project.Project {
    if (input.project_source.len == 0 or input.project_source.len > 64 * 1024) return error.ResourceLimitExceeded;
    const config = try Policy.parse(a, input.policy);
    var parsed = try project.parse(a, input.project_source);
    errdefer parsed.deinit();
    _ = try source.projectTiming(a, parsed.sourceAST(), config, null);
    const authored_overlay = declaration(&parsed, "bugu.stinger-overlay.v1");
    const authored_sidechain = declaration(&parsed, sidechain.metadata_id);
    if ((authored_overlay != null) != (input.overlay_definition != null) or (input.overlay_definition != null) != (input.overlay_wav != null) or (authored_sidechain != null) != (input.sidechain_definition != null)) return error.CompositionDefinitionMismatch;
    if (input.overlay_definition) |definition| {
        if (!std.mem.eql(u8, definition, authored_overlay.?)) return error.CompositionDefinitionMismatch;
        const resident = try overlay.parse(a, definition);
        const pcm = try overlay.decode(a, &resident, input.overlay_wav.?);
        a.free(pcm);
    }
    if (input.sidechain_definition) |definition| {
        if (input.overlay_definition == null or !std.mem.eql(u8, definition, authored_sidechain.?)) return error.CompositionDefinitionMismatch;
        _ = try sidechain.parse(a, definition);
    }
    return parsed;
}
