//! Genuine V1 render-only artifacts. No complete recording/replay is invented.
const std = @import("std");
const pipeline = @import("sme-author-pipeline");
const preview = @import("sme-author-preview-v1");
const compatibility_bundle = @import("sme-author-preview-bundle");
pub const publication = @import("sme-author-publication");
pub const Fault = compatibility_bundle.Fault;
pub const File = compatibility_bundle.File;
pub const max_observation_bytes = 256 * 1024;
pub const Bundle = struct {
    allocator: std.mem.Allocator,
    /// Bank is borrowed from built. All other file bytes belong to this bundle.
    files: [4]File,
    wav: []u8,
    observations: []u8,
    manifest: []u8,
    manifest_sha256: [32]u8,
    pub fn deinit(self: *Bundle) void {
        self.allocator.free(self.wav);
        self.allocator.free(self.observations);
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
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *BundleWriter = @ptrCast(@alignCast(raw));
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
    return preview.music.trace.replay.hashPcm(bytes);
}
fn phaseJson(j: anytype, phase: preview.music.PhaseReceipt) !void {
    try j.write(.{
        .context = phase.token.context.value(),
        .transport_epoch = phase.token.transport_epoch.value(),
        .plan_id = phase.token.plan_id.value(),
        .plan_epoch = phase.token.plan_epoch.value(),
        .phase_id = phase.token.phase_id.value(),
        .asset_generation = phase.token.asset_generation.value(),
        .outcome = @tagName(phase.outcome),
        .effective_frame = phase.effective_frame,
    });
}
const Observations = struct {
    capture: *const preview.Capture,
    pub fn jsonStringify(self: Observations, j: anytype) !void {
        try j.beginObject();
        try j.objectField("schema_version");
        try j.write(@as(u32, 1));
        try j.objectField("scope");
        try j.write("v1_render_only_observations");
        try j.objectField("complete_recording");
        try j.write(false);
        try j.objectField("submitted_tickets");
        try j.beginArray();
        for (self.capture.submissions) |submission| {
            const ticket = submission.ticket;
            try j.write(.{
                .input_request_id = submission.input_request_id,
                .input_frame = submission.frame,
                .context = ticket.context,
                .request_id = ticket.request_id,
                .bank_context = ticket.bank.context,
                .bank_index = ticket.bank.handle.index,
                .bank_incarnation = ticket.bank.handle.generation,
                .asset_generation = ticket.bank.asset_generation,
            });
        }
        try j.endArray();
        try j.objectField("capture_receipts");
        try j.beginArray();
        for (self.capture.receipts) |receipt| {
            try j.beginObject();
            try j.objectField("version");
            try j.write(receipt.version);
            try j.objectField("request_id");
            try j.write(receipt.ticket.request_id);
            try j.objectField("event");
            try j.write(@tagName(receipt.event));
            switch (receipt.event) {
                .accepted => |value| {
                    try j.objectField("accepted");
                    try j.write(value);
                },
                .terminal => |terminal| {
                    try j.objectField("terminal");
                    try j.write(@tagName(terminal));
                    switch (terminal) {
                        .executed, .cancelled_before_entry => |phase| {
                            try j.objectField("phase");
                            try phaseJson(j, phase);
                        },
                        .rejected => |reason| {
                            try j.objectField("reason");
                            try j.write(@tagName(reason));
                        },
                        .control_applied => |position| {
                            try j.objectField("control_applied");
                            try j.write(position);
                        },
                        .unchanged => {},
                    }
                },
            }
            try j.endObject();
        }
        try j.endArray();
        const snapshot = self.capture.final_snapshot;
        try j.objectField("final_snapshot");
        try j.write(.{
            .version = snapshot.version,
            .context = snapshot.context,
            .kind = @tagName(snapshot.kind),
            .state = @tagName(snapshot.state),
            .committed_state = snapshot.committed_state.value(),
            .committed_segment = snapshot.committed_segment.value(),
            .render_frame = snapshot.render_frame,
            .transport_epoch = snapshot.transport_epoch,
            .pending = snapshot.pending,
            .outstanding_sample_leases = snapshot.outstanding_sample_leases,
            .observation_sequence = snapshot.observation_sequence,
            .observation_complete = snapshot.complete,
            .dropped_observations = snapshot.dropped_observations,
        });
        try j.endObject();
    }
};
pub fn prepare(allocator: std.mem.Allocator, built: *const pipeline.Product, rendered: *const preview.Product) !Bundle {
    const bytes = built.bytes orelse return error.MissingCompiledArtifact;
    const artifact_hash = hash(bytes);
    if (!std.mem.eql(u8, &artifact_hash, &rendered.compiled_artifact_sha256)) return error.ArtifactIdentityMismatch;
    if (rendered.complete_recording or rendered.replay_verified) return error.UnsupportedOperation;
    if (rendered.shutdown.sample_leases != 0 or rendered.shutdown.live_instances != 0 or rendered.shutdown.provider.live != 0 or rendered.shutdown.provider.opened != rendered.shutdown.provider.closed) return error.DrainPending;
    const wav = try rendered.capture.encodeWav(allocator);
    errdefer allocator.free(wav);
    const scratch = try allocator.alloc(u8, max_observation_bytes);
    defer allocator.free(scratch);
    var observations_writer = std.Io.Writer.fixed(scratch);
    try std.json.Stringify.value(Observations{ .capture = &rendered.capture }, .{ .whitespace = .indent_2 }, &observations_writer);
    try observations_writer.writeByte('\n');
    const observations = try allocator.dupe(u8, observations_writer.buffered());
    errdefer allocator.free(observations);
    const source_hex = std.fmt.bytesToHex(built.source_hash, .lower);
    const artifact_hex = std.fmt.bytesToHex(artifact_hash, .lower);
    const content_hex = std.fmt.bytesToHex(rendered.capture.bank_content_hash, .lower);
    const pcm_hex = std.fmt.bytesToHex(rendered.capture.pcmHash(), .lower);
    const wav_hex = std.fmt.bytesToHex(hash(wav), .lower);
    const observations_hex = std.fmt.bytesToHex(hash(observations), .lower);
    var buffer: [16 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(.{
        .schema_version = @as(u32, 1),
        .runtime_mode = "v1_integrated_stereo_render_only",
        .capture_scope = "finite_window",
        .cadence = "worker_then_submit_then_integrated_control_then_256_frames_plus_final_collection_v1",
        .frame_count = rendered.capture.options.frame_count,
        .sample_rate = @as(u32, 48_000),
        .channels = @as(u16, 2),
        .channel_mask = audioStereoMask(),
        .quantum_frames = preview.quantum_frames,
        .seed = rendered.capture.options.seed,
        .context = rendered.capture.options.context,
        .canonical_source_sha256 = @as([]const u8, &source_hex),
        .compiled_artifact_sha256 = @as([]const u8, &artifact_hex),
        .bank_content_sha256 = @as([]const u8, &content_hex),
        .asset_generation = rendered.capture.asset_generation,
        .pcm_float32le_sha256 = @as([]const u8, &pcm_hex),
        .wav_sha256 = @as([]const u8, &wav_hex),
        .observations_sha256 = @as([]const u8, &observations_hex),
        .complete_recording = false,
        .fresh_owner_replay_verified = false,
        .submitted_requests = rendered.capture.submissions.len,
        .capture_receipts = rendered.capture.receipts.len,
        .final_runtime_state = @tagName(rendered.capture.final_snapshot.state),
        .final_render_frame = rendered.capture.final_snapshot.render_frame,
        .future_transition_pending = rendered.capture.final_snapshot.pending,
        .shutdown = rendered.shutdown,
        .files = .{ "bank.smebank", "preview.wav", "observations.json", "manifest.json" },
    }, .{ .whitespace = .indent_2 }, &writer);
    try writer.writeByte('\n');
    const manifest = try allocator.dupe(u8, writer.buffered());
    return .{ .allocator = allocator, .files = .{
        .{ .name = "bank.smebank", .bytes = bytes },
        .{ .name = "preview.wav", .bytes = wav },
        .{ .name = "observations.json", .bytes = observations },
        .{ .name = "manifest.json", .bytes = manifest },
    }, .wav = wav, .observations = observations, .manifest = manifest, .manifest_sha256 = hash(manifest) };
}
fn audioStereoMask() u32 {
    return preview.audio.device.channel_layout.stereo.mask;
}
