//! Revision-bound ownership adapter for the frozen real V1 finite renderer.
//! Instantiation requires the production sme-author-preview-v1 module and its
//! matching runtime/provider composition. No fake backend or legacy fallback is
//! provided. The current native host deliberately does not enable this panel.
const std = @import("std");
const work = @import("sme-author-workspace");
const compiled = @import("compiled_view.zig");
pub const Identity = struct {
    document_id: u64,
    revision: u64,
    draft_hash: [32]u8,
    artifact_hash: [32]u8,
};
pub fn Owner(comptime preview: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        identity: ?Identity = null,
        // Own the exact submitted bytes independently of inspector replacement.
        // This also conservatively protects any retained provider borrow.
        compiled_bytes: ?[]u8 = null,
        product: ?preview.Product = null,
        failure: preview.Failure = .{},
        pub fn init(allocator: std.mem.Allocator) Self { return .{ .allocator = allocator }; }
        pub fn cleanupPending(self: *const Self) bool { return self.failure.retained_session != null; }
        /// A failed cleanup leaves this owner and allocator fully live. The host
        /// must refuse final owner/allocator teardown until retryCleanup succeeds.
        pub fn deinit(self: *Self) !void {
            if (self.cleanupPending()) return error.PreviewCleanupPending;
            self.clearClosed();
            self.* = undefined;
        }
        fn clearClosed(self: *Self) void {
            std.debug.assert(!self.cleanupPending());
            if (self.product) |*value| value.deinit();
            self.product = null;
            if (self.compiled_bytes) |bytes| self.allocator.free(bytes);
            self.compiled_bytes = null;
            self.identity = null;
        }
        pub fn retryCleanup(self: *Self) !preview.ShutdownReport {
            // Preserve first_error and cleanup phase exactly as the real owner
            // reports them. A revision change never clears retained_session.
            const report = try self.failure.retryCleanup();
            std.debug.assert(!self.cleanupPending());
            return report;
        }
        pub fn discardClosedResult(self: *Self) !void {
            if (self.cleanupPending()) return error.PreviewCleanupPending;
            self.clearClosed();
        }
        pub fn render(self: *Self, doc: *const work.Document, input: *const compiled.View, options: preview.Options, requests: []const preview.Request) !void {
            if (self.cleanupPending()) return error.PreviewCleanupPending;
            if (!input.current(doc)) return error.StaleRevision;
            const bytes = input.product.bytes orelse return error.CompiledBankUnavailable;
            var actual_hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &actual_hash, .{});
            const artifact_hash = input.product.artifact_hash orelse return error.CompiledBankUnavailable;
            if (!std.mem.eql(u8, &actual_hash, &input.receipt.artifact_hash) or
                !std.mem.eql(u8, &actual_hash, &artifact_hash)) return error.CompiledIdentityMismatch;
            // Prepare before replacing the previous closed result. Allocation
            // failure leaves that result intact and correctly revision-bound.
            const owned = try self.allocator.dupe(u8, bytes);
            self.clearClosed();
            self.compiled_bytes = owned;
            self.identity = .{ .document_id = doc.id, .revision = doc.revision, .draft_hash = input.receipt.draft_hash, .artifact_hash = actual_hash };
            self.failure = .{};
            var rendered = try preview.render(self.allocator, owned, options, requests, &self.failure);
            errdefer rendered.deinit();
            if (!std.mem.eql(u8, &rendered.compiled_artifact_sha256, &actual_hash)) return error.CompiledIdentityMismatch;
            if (rendered.complete_recording or rendered.replay_verified) return error.UnsupportedPreviewClaims;
            self.product = rendered;
        }
        pub fn result(self: *const Self, doc: *const work.Document, input: *const compiled.View) !*const preview.Product {
            if (self.cleanupPending()) return error.PreviewCleanupPending;
            const identity = self.identity orelse return error.PreviewUnavailable;
            if (!input.current(doc) or identity.document_id != doc.id or identity.revision != doc.revision or
                !std.mem.eql(u8, &identity.draft_hash, &input.receipt.draft_hash) or
                !std.mem.eql(u8, &identity.artifact_hash, &input.receipt.artifact_hash)) return error.StaleRevision;
            return if (self.product) |*value| value else error.PreviewUnavailable;
        }
    };
}
