//! Explicit V3 source-to-artifact boundary. No files are written, no legacy
//! project is upgraded, and a generated preview is not runtime qualification.
const std = @import("std");
const project = @import("sme-author-project");
const source = @import("sme-author-graph-source-v3");
const wire = @import("sme-scene-graph-artifact-v3");

pub const Request = struct {
    expected_source_sha256: [32]u8,
    expected_policy_sha256: [32]u8,
    /// Stable bank state IDs resolved from this same source snapshot by the
    /// caller. Null explicitly selects the immutable policy's default walk.
    route_state_ids: ?[]const u64 = null,
};
pub const Preview = struct {
    projection: source.Projection,
    artifact: wire.Artifact,
    source_sha256: [32]u8,
    policy_sha256: [32]u8,
};
pub fn digest(bytes: []const u8) [32]u8 {
    var result: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}
fn checkInputs(parsed: *const project.Project, policy_bytes: []const u8, request: Request) !void {
    if (!std.mem.eql(u8, &digest(parsed.originalSource()), &request.expected_source_sha256)) return error.StaleGraphSource;
    if (!std.mem.eql(u8, &digest(policy_bytes), &request.expected_policy_sha256)) return error.StaleGraphPolicy;
}
pub fn prepare(a: std.mem.Allocator, parsed: *const project.Project, policy_bytes: []const u8, request: Request, diagnostic: ?*source.Diagnostic) !Preview {
    try checkInputs(parsed, policy_bytes, request);
    const policy = try wire.Policy.parseSupported(a, policy_bytes);
    // Project exposes implementation storage. Only the bytes whose digest was
    // checked above are authority; reparse rather than trusting a detached AST.
    var checked = try project.parse(a, parsed.originalSource());
    defer checked.deinit();
    const projection = try source.profileSupported(checked.sourceAST(), policy, diagnostic);
    const route = if (request.route_state_ids) |ids| try projection.graph.route(ids, null) else projection.graph.defaultRoute().route;
    var timings: [8]wire.cue_timing.State = undefined;
    const artifact = try wire.generateSupportedArtifact(a, &projection.graph, &route, &policy, request.expected_source_sha256, source.cueTimings(&projection, &timings));
    return .{ .projection = projection, .artifact = artifact, .source_sha256 = request.expected_source_sha256, .policy_sha256 = request.expected_policy_sha256 };
}
/// Recompute source/graph authority and route before accepting saved artifact
/// bytes. Self-reported provenance hashes are never a substitute for Request.
pub fn verify(a: std.mem.Allocator, parsed: *const project.Project, policy_bytes: []const u8, request: Request, script_bytes: []const u8, provenance_bytes: []const u8, diagnostic: ?*source.Diagnostic) !void {
    try checkInputs(parsed, policy_bytes, request);
    const policy = try wire.Policy.parseSupported(a, policy_bytes);
    // Project exposes implementation storage. Only the bytes whose digest was
    // checked above are authority; reparse rather than trusting a detached AST.
    var checked = try project.parse(a, parsed.originalSource());
    defer checked.deinit();
    const projection = try source.profileSupported(checked.sourceAST(), policy, diagnostic);
    const route = if (request.route_state_ids) |ids| try projection.graph.route(ids, null) else projection.graph.defaultRoute().route;
    var timings: [8]wire.cue_timing.State = undefined;
    try wire.verifySupportedArtifact(a, &projection.graph, &route, &policy, .{ .source_sha256 = request.expected_source_sha256, .policy_sha256 = request.expected_policy_sha256 }, script_bytes, provenance_bytes, source.cueTimings(&projection, &timings));
}
