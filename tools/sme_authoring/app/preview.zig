//! Genuine finite public V1 consumer. No live observer or replay is implied.
const std = @import("std");
const work = @import("sme-author-workspace");
const compiled = @import("compiled_view.zig");
const inspector = @import("inspector.zig");
pub const runtime = @import("sme-author-preview-v1");
pub const Owner = @import("offline_preview.zig").Owner(runtime);
pub const StateId = runtime.music.MusicStateId;
pub const Model = struct {
    owner: Owner,
    runtime_config: ?*runtime.configuration.Owned = null,
    config_revision: u64 = 0,
    next_request_id: u64 = 1,
    frame_count: u32 = 48_128,
    last_error: ?anyerror = null,
    pub fn init(allocator: std.mem.Allocator) Model { return .{ .owner = Owner.init(allocator) }; }
    pub fn deinit(self: *Model) !void {
        // Owner refuses destruction while its actual Session/config is retained.
        try self.owner.deinit();
        if (self.runtime_config) |config| config.destroy();
        self.* = undefined;
    }
    /// Own the explicit runtime settings independently of caller storage.
    /// Replacement invalidates a closed result and queued configuration identity.
    pub fn setRuntimeConfig(self: *Model, value: ?runtime.music.MusicRuntimeConfigV1) !void {
        if (self.cleanupPending()) return error.PreviewCleanupPending;
        const next_revision = try std.math.add(u64, self.config_revision, 1);
        const owned = if (value) |config|
            try runtime.configuration.Owned.create(self.owner.allocator, try runtime.configuration.resolve(config.context, config.seed, config))
        else null;
        errdefer if (owned) |config| config.destroy();
        try self.owner.discardClosedResult();
        if (self.runtime_config) |config| config.destroy();
        self.runtime_config = owned;
        self.config_revision = next_revision;
        self.last_error = null;
    }
    /// The host obtains matching identity from the owned typed configuration.
    pub fn renderOptions(self: *const Model) runtime.Options {
        var options: runtime.Options = .{ .frame_count = self.frame_count };
        if (self.runtime_config) |config| {
            options.context = config.value.context;
            options.seed = config.value.seed;
            options.runtime_config = config.value;
        }
        return options;
    }
    pub fn cleanupPending(self: *const Model) bool { return self.owner.cleanupPending(); }
    pub fn retryCleanup(self: *Model) !void {
        _ = try self.owner.retryCleanup();
        // Keep the original render failure visible even after successful cleanup.
    }
    pub fn discard(self: *Model) !void {
        try self.owner.discardClosedResult();
        self.last_error = null;
    }
    /// Resolve only the actual selected state in this exact parsed revision.
    pub fn selectedState(model: *inspector.Model, doc: *const work.Document) !StateId {
        model.refresh(doc);
        const parsed = if (model.parsed) |*value| value else return error.InvalidDraft;
        const authors = parsed.sourceAST().authors;
        if (model.selected >= authors.len or authors[model.selected].table != .states) return error.SelectStateForPreview;
        return StateId.fromName(authors[model.selected].id);
    }
    pub fn render(self: *Model, doc: *const work.Document, input: *const compiled.View, state: StateId, options: runtime.Options) !void {
        if (self.cleanupPending()) return error.PreviewCleanupPending;
        if (!input.current(doc)) return error.StaleRevision;
        var resolved = options;
        if (self.runtime_config) |config| {
            if (options.runtime_config) |explicit| {
                if (!runtime.configuration.equal(explicit, config.value)) return error.PreviewConfigIdentityMismatch;
            }
            resolved.runtime_config = config.value;
        }
        // A caller may reuse Options from our previous Capture. Owner.render
        // replaces that Capture, so copy its bindings before releasing it.
        const call_config = try runtime.configuration.Owned.create(self.owner.allocator,
            try runtime.configuration.resolve(resolved.context, resolved.seed, resolved.runtime_config));
        defer call_config.destroy();
        resolved.runtime_config = call_config.value;
        const request_id = self.next_request_id;
        self.next_request_id = try std.math.add(u64, request_id, 1);
        const request: runtime.Request = .{ .frame = 0, .request = .{ .request_id = request_id, .payload = .{ .set_state = .{ .state = state } } } };
        self.owner.render(doc, input, resolved, &.{request}) catch |err| {
            self.last_error = err;
            return err;
        };
        self.last_error = null;
    }
    /// Only current, hash-matching owned results are visible. A retained failed
    /// cleanup stays visible even after edits, without masquerading as a result.
    pub fn row(self: *const Model, doc: *const work.Document, input: ?*const compiled.View, index: usize, buffer: []u8) ![]const u8 {
        if (index == 0) return "Offline V1: finite, render-only";
        if (self.cleanupPending()) return switch (index) {
            1 => "Cleanup pending: owner retained",
            2 => if (self.owner.failure.first_error) |err| @errorName(err) else "Render failed",
            3 => if (self.owner.failure.cleanup_phase) |phase| @tagName(phase) else "Cleanup phase unavailable",
            4 => "Retry Cleanup or Close to retry",
            else => "",
        };
        if (self.last_error) |err| return switch (index) {
            1 => @errorName(err),
            2 => "No result claimed for failed render",
            else => "",
        };
        const product_input = input orelse return if (index == 1) "Select state, Validate, then Render" else "";
        const result = self.owner.result(doc, product_input) catch |err| return if (index == 1) @errorName(err) else "";
        const pcm_hash = result.capture.pcmHash();
        return switch (index) {
            1 => std.fmt.bufPrint(buffer, "{d} frames, 48 kHz stereo", .{result.capture.options.frame_count}),
            2 => std.fmt.bufPrint(buffer, "PCM {x}", .{pcm_hash[0..8]}),
            3 => std.fmt.bufPrint(buffer, "submissions {d}, receipts {d}", .{ result.capture.submissions.len, result.capture.receipts.len }),
            4 => std.fmt.bufPrint(buffer, "observed frame {d}", .{result.capture.final_snapshot.render_frame}),
            5 => std.fmt.bufPrint(buffer, "closed: leases {d}, live {d}", .{ result.shutdown.sample_leases, result.shutdown.live_instances }),
            6 => std.fmt.bufPrint(buffer, "bank {x}", .{result.compiled_artifact_sha256[0..8]}),
            7 => "Replay / live observer unavailable",
            else => "",
        };
    }
};
