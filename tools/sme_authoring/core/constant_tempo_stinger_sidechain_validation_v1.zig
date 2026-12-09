//! Self-validating constant-tempo Stinger/sidechain composition boundary, independent of pipeline.
//! Inputs are untrusted literal bytes, never a capability token. Each public
//! production entry reparses and validates them itself. No runtime admission.
const std = @import("std");
const project = @import("sme-author-project");
const graph = @import("sme-author-graph-source-v3");
const wire = @import("sme-scene-graph-artifact-v3");
pub const sidechain = @import("sme-fixed-sidechain-source-v1");
pub const overlay = @import("sme-stinger-overlay-source-v1");
pub const overlay_metadata_id = "bugu.stinger-overlay.v1";
pub const max_source_bytes = 64 * 1024;
pub const Inputs = struct {
    project_source: []const u8,
    policy: []const u8,
    sidechain_definition: []const u8,
    overlay_definition: []const u8,
    overlay_wav: []const u8,
};
/// Preserve literal metadata bytes rather than JSON reserialization. The sole
/// Project parser owns TOML decoding and duplicate ID rejection.
pub fn declaration(parsed: *const project.Project, id: []const u8) ![]const u8 {
    var found: ?[]const u8 = null;
    for (parsed.metadata()) |entry| if (std.mem.eql(u8, entry.id, id)) {
        if (found != null) return error.DuplicateCompositionDeclaration;
        found = entry.value;
    };
    return found orelse error.MissingCompositionDeclaration;
}
/// Caller owns the returned Project. It retains the complete original source,
/// including both declarations and unknown author metadata. Do not remove them
/// before compiler/provenance hashing. This return value is not a public token.
pub fn validate(a: std.mem.Allocator, input: Inputs) !project.Project {
    if (input.project_source.len == 0 or input.project_source.len > max_source_bytes) return error.ResourceLimitExceeded;
    var parsed = try project.parse(a, input.project_source);
    errdefer parsed.deinit();
    if (!std.mem.eql(u8, try declaration(&parsed, sidechain.metadata_id), input.sidechain_definition) or
        !std.mem.eql(u8, try declaration(&parsed, overlay_metadata_id), input.overlay_definition)) return error.CompositionDefinitionMismatch;
    // The strict profile names fix all topology/DSP parameters; no author
    // supplied buses, detector settings, capabilities or contract hashes exist.
    _ = try sidechain.parse(a, input.sidechain_definition);
    const resident = try overlay.parse(a, input.overlay_definition);
    const policy = try wire.Policy.parseSupported(a, input.policy);
    if (policy.cue_exit_timing or policy.constant_bpm == null or policy.fixed_meter_6_8) return error.UnsupportedFixedSidechainProfile;
    // Fixed V3 validates exact flat capabilities and excludes bus_graph,
    // legacy music policy, noncanonical source layout and platform budgets.
    _ = try graph.profileSupported(parsed.sourceAST(), policy, null);
    const samples = try overlay.decode(a, &resident, input.overlay_wav);
    a.free(samples);
    return parsed;
}
