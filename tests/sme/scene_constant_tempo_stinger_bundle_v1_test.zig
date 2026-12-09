const std = @import("std");
const bundle = @import("sme-scene-constant-tempo-stinger-bundle-v1");
test {
    std.testing.refAllDecls(bundle);
    std.testing.refAllDecls(@import("sme-scene-graph-oracle-v3"));
    std.testing.refAllDecls(@import("sme-scene-constant-tempo-stinger-oracle-v1").pcm);
}

const producer = @import("sme-author-graph-bundle-v3");
const project = @import("sme-author-project");
const policy = "{\"schema\":\"bugu.sme.scene-author/v3\",\"profile\":\"bounded-directed-constant-tempo/v1\",\"generator\":\"bugu.sme.graph-constant-tempo-preview/v1\",\"default_route\":\"lowest-edge-id/v1\",\"bpm\":128}";
const UnusedResolver = struct {
    reads: usize = 0,
    fn read(raw: *anyopaque, _: std.mem.Allocator, _: producer.pipeline.compiler.SoundSource, _: usize) producer.pipeline.media.Error![]u8 {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.reads += 1;
        return error.InvalidSource;
    }
    fn resolver(self: *@This()) producer.pipeline.media.SourceResolver {
        return .{ .context = self, .read = read };
    }
};
test "ordinary producer rejects constant Stinger and explicit producer rejects malformed definition before media custody" {
    const a = std.testing.allocator;
    var base = try project.new(a, .{});
    defer base.deinit();
    const source = try std.mem.concat(a, u8, &.{ base.canonicalSource(), "\n[[author_metadata]]\nid='bugu.stinger-overlay.v1'\noptional=true\nvalue='{}'\n" });
    defer a.free(source);
    var parsed = try project.parse(a, source);
    defer parsed.deinit();
    var media: UnusedResolver = .{};
    var failure: producer.Failure = .{};
    try std.testing.expectError(error.UnsupportedConstantTempoOperation, producer.prepareWithResolver(a, &parsed, policy, null, media.resolver(), &failure));
    // Mismatched metadata is rejected before parsing definition or taking media.
    try std.testing.expectError(error.OverlayMetadataMismatch, producer.prepareConstantTempoStingerWithResolver(a, .{ .source = source, .policy = policy, .overlay = "different", .audio = "bad" }, null, media.resolver(), &failure));
    if (producer.prepareConstantTempoStingerWithResolver(a, .{ .source = source, .policy = policy, .overlay = "{}", .audio = "bad" }, null, media.resolver(), &failure)) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.MalformedOverlayAccepted;
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 0), media.reads);
}
test "constant Stinger inner cannot use ordinary publication" {
    var inner: producer.Bundle = undefined;
    inner.publication_scope = .constant_tempo_stinger_inner;
    var status: producer.publication.PublicationStatus = .{};
    try std.testing.expectError(error.ConstantTempoStingerRequiresExplicitBundle, inner.publish(std.testing.io, std.Io.Dir.cwd(), "must-not-exist", .none, &status));
    try std.testing.expect(!status.payload_published);
}
