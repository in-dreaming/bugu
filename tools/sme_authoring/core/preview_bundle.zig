//! Group genuine compiled bank, rendered WAV and verified compatibility traces.
const std = @import("std");
const pipeline = @import("sme-author-pipeline");
const preview = @import("sme-author-preview");
pub const publication = @import("sme-author-publication");
pub const Fault = enum { none, reserve, file_write, file_sync, publish };
pub const File = struct { name: []const u8, bytes: []const u8 };
pub const Bundle = struct {
    allocator: std.mem.Allocator,
    /// Borrows built/rendered products until publish returns; WAV/manifest owned.
    files: [5]File,
    wav: []u8,
    manifest: []u8,
    manifest_sha256: [32]u8,
    pub fn deinit(self: *Bundle) void {
        self.allocator.free(self.wav);
        self.allocator.free(self.manifest);
        self.* = undefined;
    }
    pub fn publish(self: *const Bundle, io: std.Io, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *publication.PublicationStatus) !void {
        var writer: BundleWriter = .{ .files = &self.files, .fault = fault };
        return publication.publish(io, parent, name, .{ .context = &writer, .write = BundleWriter.write }, switch (fault) {
            .reserve => .reserve,
            .publish => .publish,
            else => .none,
        }, status);
    }
};
const BundleWriter = struct {
    files: []const File,
    fault: Fault,
    fn write(context: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *const BundleWriter = @ptrCast(@alignCast(context));
        // These five names are fixed by prepare, never arbitrary caller paths.
        for (self.files) |item| {
            const file = try root.createFile(io, item.name, .{ .exclusive = true });
            defer file.close(io);
            if (self.fault == .file_write) return error.InjectedPreviewOutputFailure;
            try file.writeStreamingAll(io, item.bytes);
            if (self.fault == .file_sync) return error.InjectedPreviewOutputFailure;
            try file.sync(io);
        }
    }
};
fn hash(bytes: []const u8) [32]u8 {
    return preview.trace.replay.hashPcm(bytes);
}
pub fn prepare(allocator: std.mem.Allocator, built: *const pipeline.Product, rendered: *const preview.Product) !Bundle {
    const bank = built.bytes orelse return error.MissingCompiledArtifact;
    const artifact_hash = hash(bank);
    if (!std.mem.eql(u8, &artifact_hash, &rendered.compiled_artifact_sha256)) return error.ArtifactIdentityMismatch;
    if (!rendered.replay_verified or !rendered.capture.header.complete) return error.IncompleteTrace;
    if (rendered.original_shutdown.sample_leases != 0 or rendered.original_shutdown.live_instances != 0 or rendered.replay_shutdown.sample_leases != 0 or rendered.replay_shutdown.live_instances != 0) return error.DrainPending;
    const wav = try rendered.capture.encodeWav(allocator);
    errdefer allocator.free(wav);
    const source_hex = std.fmt.bytesToHex(built.source_hash, .lower);
    const bank_hex = std.fmt.bytesToHex(artifact_hash, .lower);
    const content_hex = std.fmt.bytesToHex(rendered.capture.header.bank_content_hash, .lower);
    const pcm_hex = std.fmt.bytesToHex(rendered.capture.pcmHash(), .lower);
    const wav_hex = std.fmt.bytesToHex(hash(wav), .lower);
    const replay_hex = std.fmt.bytesToHex(hash(rendered.capture.replay_bytes), .lower);
    const schedule_hex = std.fmt.bytesToHex(hash(rendered.capture.schedule_bytes), .lower);
    var buffer: [16 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(.{
        .schema_version = @as(u32, 1),
        .runtime_mode = "compatibility_resident_stereo",
        .capture_scope = "finite_window",
        .cadence = "update_then_control_then_256_frames_plus_final_update_v1",
        .frame_count = rendered.capture.options.frame_count,
        .sample_rate = @as(u32, 48_000),
        .channels = @as(u16, 2),
        .quantum_frames = preview.quantum_frames,
        .seed = rendered.capture.options.seed,
        .context = rendered.capture.options.context,
        .canonical_source_sha256 = @as([]const u8, &source_hex),
        .compiled_artifact_sha256 = @as([]const u8, &bank_hex),
        .bank_content_sha256 = @as([]const u8, &content_hex),
        .pcm_float32le_sha256 = @as([]const u8, &pcm_hex),
        .wav_sha256 = @as([]const u8, &wav_hex),
        .replay_input_sha256 = @as([]const u8, &replay_hex),
        .canonical_schedule_sha256 = @as([]const u8, &schedule_hex),
        .complete_recording = rendered.capture.header.complete,
        .fresh_owner_replay_verified = rendered.replay_verified,
        .accepted_requests = rendered.capture.accepted_requests,
        .executed_or_cancelled_phases = rendered.capture.phases.len,
        .final_runtime_state = @tagName(rendered.capture.final_snapshot.state),
        .final_render_frame = rendered.capture.final_snapshot.render_frame,
        .future_transition_pending = rendered.capture.final_snapshot.pending,
        .original_shutdown = rendered.original_shutdown,
        .replay_shutdown = rendered.replay_shutdown,
        .files = .{ "bank.smebank", "preview.wav", "inputs.smerpl", "schedule.smesch", "manifest.json" },
    }, .{ .whitespace = .indent_2 }, &writer);
    try writer.writeByte('\n');
    const manifest = try allocator.dupe(u8, writer.buffered());
    return .{ .allocator = allocator, .files = .{
        .{ .name = "bank.smebank", .bytes = bank },
        .{ .name = "preview.wav", .bytes = wav },
        .{ .name = "inputs.smerpl", .bytes = rendered.capture.replay_bytes },
        .{ .name = "schedule.smesch", .bytes = rendered.capture.schedule_bytes },
        .{ .name = "manifest.json", .bytes = manifest },
    }, .wav = wav, .manifest = manifest, .manifest_sha256 = hash(manifest) };
}
