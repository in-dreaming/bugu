//! A real shared-compiler product with explicit revision/ownership lifetime.
const std = @import("std");
const work = @import("sme-author-workspace");
pub const View = struct {
    receipt: work.document.Receipt,
    product: work.document.pipeline.Product,
    pub fn take(request: *work.Request) !View {
        const receipt = switch (request.result) { .saved, .validated => |value| value, else => return error.ProductUnavailable };
        return .{ .receipt = receipt, .product = try request.takeProduct() };
    }
    pub fn deinit(self: *View) void { self.product.deinit(); self.* = undefined; }
    pub fn current(self: *const View, doc: *const work.Document) bool {
        if (self.receipt.document_id != doc.id or self.receipt.revision != doc.revision) return false;
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(doc.source(), &hash, .{});
        return std.mem.eql(u8, &hash, &self.receipt.draft_hash);
    }
    pub fn report(self: *const View, doc: *const work.Document) !work.document.pipeline.reports.View {
        if (!self.current(doc)) return error.StaleRevision;
        return self.product.report();
    }
};
