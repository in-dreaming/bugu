//! Shared real four-distinct-stem Opus fixture for profile-4 recording tests.
//! Authoring/source provider adapted from runtime_stream_fill_snapshot_test.
//! All live state, PCM, admissions and ownership remain production-owned.
pub const std = @import("std");
pub const f = @import("sme-runtime-resident-fills-fixture");
pub const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
pub const music = f.music;
pub const rt = f.audio.runtime;
pub const t = std.testing;
pub const a = t.allocator;
pub const codec = music.ResidentStateCodecV1;
pub const Ticket = music.MusicRequestTicketV1;
pub const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
pub const stems = 4;
pub const span: u64 = 28_800;
pub const default_config: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 256, .snapshot_profile = .stream_fill_v1, .streamed_fill_mode = .rolling_high_watermark };
pub const profile: public.Profile = .stream_fill_state_serial_v1;
pub const trace = music.trace;
pub const public = music.PublicReplayV1;
pub const replay = music.PublicChunkReplayV1;
pub const backend = trace.chunk_recording;
pub const chunks = trace.chunks;
pub const proof = trace.chunk_pcm_proof;
pub const save = codec;
pub const publisher = @import("sme-author-chunk-recording-export");
pub const limit = rt.max_control_drain;
pub const max_records = 100_000;

fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    if (std.mem.indexOf(u8, text.*, old) == null) return error.MissingAuthoredText;
    const changed = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = changed;
}
const Sources = struct {
    reads: usize = 0,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, source: compiler.SoundSource, read_limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        const wav = @import("sme-planner-compiler-fixture").meter_wav;
        if (wav.len > read_limit) return error.ResourceLimitExceeded;
        self.reads += 1;
        if (std.mem.eql(u8, source.path, "mono.wav")) return allocator.dupe(u8, wav);
        const index: usize = for ([_][]const u8{ "stem-0.wav", "stem-1.wav", "stem-2.wav", "stem-3.wav" }, 0..) |path, i| {
            if (std.mem.eql(u8, source.path, path)) break i;
        } else return error.SourceReadFailed;
        const result = try allocator.dupe(u8, wav);
        errdefer allocator.free(result);
        // Four ordinary PCM16 WAV inputs derived before compilation. Distinct
        // time offsets and gains give four independently encoded sound assets;
        // the real Media pipeline, rather than the test, supplies Runtime PCM.
        var offset: usize = 12;
        while (offset + 8 <= wav.len) {
            const size: usize = std.mem.readInt(u32, wav[offset + 4 ..][0..4], .little);
            const data_start = offset + 8;
            if (size > wav.len - data_start) return error.SourceReadFailed;
            if (std.mem.eql(u8, wav[offset..][0..4], "data")) {
                if (size != 192_000 * 2) return error.SourceReadFailed;
                for (0..size / 2) |frame| {
                    const origin = ((frame + index * 997) % (size / 2)) * 2;
                    const sample = std.mem.readInt(i16, wav[data_start + origin ..][0..2], .little);
                    const scaled: i16 = @intCast(@divTrunc(@as(i32, sample), @as(i32, @intCast(index + 1))));
                    std.mem.writeInt(i16, result[data_start + frame * 2 ..][0..2], scaled, .little);
                }
                return result;
            }
            offset = data_start + size + (size % 2);
        }
        return error.SourceReadFailed;
    }
};
pub fn build(repeated: bool) ![]u8 {
    var text = try f.sourceText(a, .{});
    defer a.free(text);
    try replace(&text, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
    try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
    try replace(&text, "storage=\"streaming\"\nlayers={first=16,count=1}", "storage=\"resident\"\nlayers={first=16,count=1}");
    try replace(&text, "tick=480", "tick=5760");
    try replace(&text, "\nend_tick=5760\n", "\nend_tick=38400\n");
    try replace(&text, "layers={first=", "loop_end=28800\nlayers={first=");
    var sounds: std.Io.Writer.Allocating = .init(a);
    defer sounds.deinit();
    for (0..stems) |i| try sounds.writer.print("[[sounds]]\nid=\"music-stem-{d}\"\nsource=\"stem-{d}.wav\"\n", .{ i, i });
    try replace(&text, "[[sounds]]\nid=\"music-stem\"\nsource=\"mono.wav\"\n", sounds.written());
    for ([_][]const u8{ "source", "fill-a", "fill-b", "target" }) |segment| for (0..stems) |i| {
        const old = try std.fmt.allocPrint(a, "id=\"{s}-layer-{d}\"\nsegment=\"{s}\"\nsound=\"music-stem\"", .{ segment, i, segment });
        defer a.free(old);
        const new = try std.fmt.allocPrint(a, "id=\"{s}-layer-{d}\"\nsegment=\"{s}\"\nsound=\"music-stem-{d}\"", .{ segment, i, segment, i });
        defer a.free(new);
        try replace(&text, old, new);
    };
    if (repeated) try replace(&text, "id=\"b-step\"\nsegment=\"fill-b\"\nentry=\"fill-b-entry\"\nexit=\"fill-b-exit\"", "id=\"b-step\"\nsegment=\"fill-a\"\nentry=\"fill-a-entry\"\nexit=\"fill-a-exit\"");
    var sources: Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&registry);
    try @import("sme-selection-compiler").install(&registry);
    try @import("sme-transition-compiler").install(&registry);
    try @import("sme-bus-compiler").install(&registry);
    var result = try registry.buildSource(a, text);
    errdefer result.deinit();
    var loaded = try bank.MusicBank.load(a, result.bytes);
    defer loaded.deinit();
    try t.expectEqual(@as(usize, 5), sources.reads);
    for (loaded.tables.sounds[0..stems], 0..) |sound, i| {
        try t.expectEqual(bank.schema.Storage.streaming, sound.storage);
        try t.expectEqual(@as(u64, 192_000), sound.frames);
        try t.expectEqual(bank.schema.CodecKind.ogg_opus, loaded.tables.codecs[sound.codec].kind);
        for (loaded.tables.sounds[0..i]) |prior| try t.expect(!std.mem.eql(u8, &prior.audio_hash, &sound.audio_hash));
    }
    try t.expectEqual(bank.schema.Storage.resident, loaded.tables.sounds[stems].storage);
    for (loaded.tables.segments[0..4]) |segment| {
        try t.expectEqual(@as(u32, stems), segment.layers.count);
        try t.expectEqual(span, segment.loop_end);
    }
    a.free(result.report.storage_decisions);
    return result.bytes;
}
pub const ReadBarrier = struct {
    request_id: u64,
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
};
pub const PersistentWorker = struct {
    const State = enum(u8) { idle, requested, running, done, stopping };
    owner: *music.MusicRuntime,
    thread: std.Thread = undefined,
    state: std.atomic.Value(State) = .init(.idle),
    result: bool = false,
    failure: ?anyerror = null,
    fn create(owner: *music.MusicRuntime) !*PersistentWorker {
        const self = try a.create(PersistentWorker);
        errdefer a.destroy(self);
        self.* = .{ .owner = owner };
        // Platform-default Worker stack; this does not claim 128 KiB qualification.
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    fn run(self: *PersistentWorker) void {
        while (true) switch (self.state.load(.acquire)) {
            .stopping => return,
            .requested => {
                self.state.store(.running, .release);
                self.result = self.owner.workerOneV1() catch |err| failure: {
                    self.failure = err;
                    break :failure false;
                };
                self.state.store(.done, .release);
            },
            else => std.atomic.spinLoopHint(),
        };
    }
    fn begin(self: *PersistentWorker) void {
        std.debug.assert(self.state.load(.acquire) == .idle);
        self.failure = null;
        self.state.store(.requested, .release);
    }
    fn finish(self: *PersistentWorker) !bool {
        while (self.state.load(.acquire) != .done) std.atomic.spinLoopHint();
        const result = self.result;
        const failure = self.failure;
        self.state.store(.idle, .release);
        if (failure) |err| return err;
        return result;
    }
    fn one(self: *PersistentWorker) !bool {
        self.begin();
        return self.finish();
    }
    fn destroy(self: *PersistentWorker) void {
        std.debug.assert(self.state.load(.acquire) == .idle);
        self.state.store(.stopping, .release);
        self.thread.join();
        a.destroy(self);
    }
};
pub const Files = struct {
    const Descriptor = struct { id: u64, hash: [32]u8, length: u64 };
    temporary: std.testing.TmpDir,
    bytes: []u8,
    bank_hash: [32]u8,
    descriptors: [stems]Descriptor,
    files: [stems]?std.Io.File = @splat(null),
    run: *f.Run,
    reads: usize = 0,
    opens: usize = 0,
    closes: usize = 0,
    wrong_owner: bool = false,
    fail_request: ?u64 = null,
    failed_reads: usize = 0,
    worker: ?*PersistentWorker = null,
    read_barrier: ?*ReadBarrier = null,
    pub fn create(bytes: []const u8, config: music.MusicRuntimeConfigV1) !*Files {
        const self = try owned(try a.dupe(u8, bytes), config);
        errdefer self.finish() catch unreachable;
        try self.load();
        return self;
    }
    fn owned(bytes: []u8, config: music.MusicRuntimeConfigV1) !*Files {
        errdefer a.free(bytes);
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        const run = try f.Run.create(config);
        errdefer run.finish() catch unreachable;
        const self = try a.create(Files);
        errdefer a.destroy(self);
        self.* = .{ .temporary = std.testing.tmpDir(.{}), .bytes = bytes, .bank_hash = loaded.content_hash, .descriptors = undefined, .run = run };
        errdefer self.temporary.cleanup();
        for (loaded.tables.sounds[0..stems], 0..) |sound, i| {
            var path: [32]u8 = undefined;
            try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&path, "{d}.opus", .{i}), .data = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)] });
            self.descriptors[i] = .{ .id = sound.key.id, .hash = sound.audio_hash, .length = sound.blob_length };
        }
        return self;
    }
    fn workerOnly(self: *Files) music.MusicSourceProviderV1.Error!void {
        if (!self.run.owner.worker_guard.load(.acquire) or self.run.owner.control_guard.load(.acquire)) {
            self.wrong_owner = true;
            return error.SourceReadFailed;
        }
    }
    fn open(raw: *anyopaque, request: music.MusicSourceProviderV1.Request) music.MusicSourceProviderV1.Error!music.MusicSourceProviderV1.Opened {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        for (self.descriptors, 0..) |desc, i| if (desc.id == request.sound_id) {
            if (self.files[i] != null or request.asset_generation != 1402 or request.encoded_bytes != desc.length or !std.mem.eql(u8, &request.bank_hash, &self.bank_hash) or !std.mem.eql(u8, &request.encoded_hash, &desc.hash)) return error.InvalidSource;
            var path: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&path, "{d}.opus", .{i}) catch return error.InvalidSource;
            self.files[i] = self.temporary.dir.openFile(std.testing.io, name, .{}) catch return error.SourceUnavailable;
            self.opens += 1;
            return .{ .token = i + 1, .encoded_bytes = desc.length };
        };
        return error.SourceUnavailable;
    }
    fn read(raw: *anyopaque, token: u64, offset: u64, destination: []u8) music.MusicSourceProviderV1.Error!void {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token == 0 or token > stems) return error.InvalidSource;
        const file = self.files[@intCast(token - 1)] orelse return error.InvalidSource;
        self.reads += 1;
        if (self.run.owner.owned_streaming) |service| for (service.jobs) |job| {
            if (job.state.load(.acquire) != .running) continue;
            if (self.read_barrier) |barrier| if (job.descriptor.group == barrier.request_id) {
                if (!barrier.entered.swap(true, .acq_rel)) while (!barrier.release.load(.acquire)) std.atomic.spinLoopHint();
            };
            if (self.fail_request == job.descriptor.group) {
                self.failed_reads += 1;
                return error.SourceReadFailed;
            }
        };
        const count = file.readPositionalAll(std.testing.io, destination, offset) catch return error.SourceReadFailed;
        if (count != destination.len) return error.SourceReadFailed;
    }
    fn close(raw: *anyopaque, token: u64) music.MusicSourceProviderV1.Error!void {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token == 0 or token > stems) return error.InvalidSource;
        const slot = &self.files[@intCast(token - 1)];
        const file = slot.* orelse return error.InvalidSource;
        file.close(std.testing.io);
        slot.* = null;
        self.closes += 1;
    }
    pub fn workerDrain(self: *Files) !void {
        return workerDrainImpl(self);
    }
    pub fn workerOne(self: *Files) !bool {
        if (self.worker) |worker| return worker.one();
        return self.run.owner.workerOneV1();
    }
    pub fn load(self: *Files) !void {
        const ticket = try self.run.owner.loadBankWithSources(self.bytes, .{ .context = self, .open = open, .read_at = read, .close = close });
        try t.expect(try self.workerOne());
        const loaded = try self.run.owner.pollLoad(ticket);
        try t.expect(loaded == .ready);
        self.run.bank = loaded.ready.bank;
        try self.run.owner.acknowledgeLoad(ticket);
        try t.expectEqual(@as(usize, stems), self.opens);
    }
    pub fn finish(self: *Files) !void {
        try self.run.owner.shutdown();
        for (0..rt.streaming.release_profile.max_streams + 8) |_| {
            try self.run.pump();
            try self.workerDrain();
            a.free(try self.run.render(256));
            try self.run.pump();
            const report = self.run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            if (self.worker) |worker| worker.destroy();
            try t.expectEqual(@as(u64, 0), report.sample_leases);
            try t.expectEqual(@as(u64, 0), report.live_instances);
            try t.expectEqual(self.opens, self.closes);
            try t.expect(!self.wrong_owner);
            for (self.files) |file| try t.expect(file == null);
            a.destroy(self.run.renderer);
            a.destroy(self.run.control);
            a.destroy(self.run);
            self.temporary.cleanup();
            a.free(self.bytes);
            a.destroy(self);
            return;
        }
        return error.DrainPending;
    }
};
fn workerDrainImpl(files: *Files) !void {
    for (0..rt.streaming.release_profile.job_capacity + 1) |_| if (!try files.workerOne()) return;
    return error.WorkerQueueDidNotDrain;
}

pub fn limits() replay.Source.Limits {
    return .{ .container = .{ .max_total_inputs = max_records, .max_total_schedule = max_records, .max_frames = 80_000, .max_total_bytes = 64 * 1024 * 1024 }, .max_read_calls = 1_000_000, .max_parser_calls = 1_000_000, .max_record_visits = 2 * max_records, .max_operation_records = 1016, .max_operations = max_records, .max_rendered_frames = 1_000_000 };
}
pub fn options(original: ?proof.Proof) replay.Options {
    return .{ .source_limits = limits(), .recording_nonce = @splat(0x67), .storage_id = 203, .incarnation = 1, .original_pcm = original };
}
pub fn invoked(comptime T: type, value: public.Invocation(T)) !T {
    return switch (value) {
        .not_started => |err| err,
        .started => |result| blk: {
            const out = try result.engine_result;
            try t.expectEqual(chunks.TerminalReason.none, result.recording_status.reason);
            try t.expect(!result.recording_status.export_failed);
            break :blk out;
        },
    };
}
pub const SourceFile = struct {
    file: std.Io.File,
    length: u64,
    owner: ?*music.MusicRuntime = null,
    calls: u64 = 0,
    pub fn source(self: *SourceFile) replay.Source.ImmutableSource {
        return .{ .context = self, .byte_length = self.length, .read_at = read };
    }
    pub fn read(raw: *anyopaque, offset: u64, buffer: []u8) anyerror!usize {
        const self: *SourceFile = @ptrCast(@alignCast(raw));
        if (self.owner) |owner| {
            if (owner.control_guard.load(.acquire) or owner.renderer.callObservation().sequence & 1 != 0) return error.SourceReadInsideEngine;
        }
        self.calls += 1;
        // Deliberate short reads exercise independent per-pass positional scans.
        return self.file.readPositionalAll(t.io, buffer[0..@min(buffer.len, 997)], offset);
    }
};

pub const Recording = struct {
    owner: ?*music.MusicRuntime = null,
    split_sequence: ?u64 = null,
    storage: *backend.Storage,
    scratch: *backend.Scratch,
    exporter: ?backend.Exporter = null,
    pcm: ?proof.Capture = null,
    temporary: t.TmpDir,
    writing: ?std.Io.File = null,
    finalized: ?SourceFile = null,
    pcm_proof: ?proof.Proof = null,
    byte_count: u64 = 0,
    writes: u64 = 0,
    pub fn create() !*Recording {
        const self = try a.create(Recording);
        errdefer a.destroy(self);
        const storage = try a.create(backend.Storage);
        errdefer a.destroy(storage);
        storage.* = .{};
        const scratch = try a.create(backend.Scratch);
        errdefer a.destroy(scratch);
        self.* = .{ .storage = storage, .scratch = scratch, .temporary = t.tmpDir(.{}) };
        errdefer self.temporary.cleanup();
        self.writing = try self.temporary.dir.createFile(t.io, "private.part", .{ .exclusive = true });
        return self;
    }
    // The real owner must be destroyed first because it borrows this storage.
    pub fn destroy(self: *Recording) void {
        if (self.exporter) |*exporter| {
            if (!exporter.detached) {
                if (!exporter.terminal_consumed) {
                    self.storage.fail(.cancelled_by_host, self.storage.frontier);
                    exporter.abandonArtifact() catch unreachable;
                    self.storage.serviceFailure();
                    exporter.discardRemaining() catch unreachable;
                }
                exporter.deinit() catch unreachable;
            }
        }
        if (self.storage.status().state != .uninitialized) self.storage.deinit() catch unreachable;
        if (self.writing) |file| file.close(t.io);
        if (self.finalized) |source| source.file.close(t.io);
        self.temporary.cleanup();
        a.destroy(self.scratch);
        a.destroy(self.storage);
        a.destroy(self);
    }
    pub fn begin(self: *Recording, files: *Files) !void {
        try self.beginProfile(files, profile);
    }
    pub fn beginProfile(self: *Recording, files: *Files, selected_profile: public.Profile) !void {
        self.owner = files.run.owner;
        try invoked(void, files.run.owner.beginChunkRecordingV1(self.storage, .{ .profile = selected_profile, .recording_nonce = @splat(0x66), .storage_id = 202, .incarnation = 1, .max_inputs = max_records }));
        self.pcm = try proof.Capture.initForProfile(self.storage, selected_profile);
        self.exporter = try backend.Exporter.init(self.storage, self.scratch);
        try self.drain();
    }
    pub fn write(raw: *anyopaque, offset: u64, bytes: []const u8) backend.WriteResult {
        const self: *Recording = @ptrCast(@alignCast(raw));
        if (offset != self.byte_count) return .failed;
        const file = self.writing orelse return .failed;
        file.writePositionalAll(t.io, bytes, offset) catch return .uncertain;
        self.byte_count += bytes.len;
        self.writes += 1;
        return .{ .written = bytes.len };
    }
    pub fn drain(self: *Recording) !void {
        if (self.storage.status().state == .active) try t.expectEqual(backend.CaptureResult.retained, self.storage.flush());
        for (0..128) |_| switch (try self.exporter.?.writeStep(.{ .context = self, .writeAt = write }, 8192)) {
            .idle => return,
            .progress, .frame_accepted, .terminal_accepted => {},
            else => return error.CaptureWriteFailed,
        };
        return error.CaptureWriteBudgetExceeded;
    }
    pub fn prepareCaptureBoundary(self: *Recording) !void {
        try t.expect(self.storage.active == null);
        for (0..backend.records_per_cell - 1) |_| {
            _ = try invoked(usize, self.owner.?.recordChunkControlTickV1(limit));
            while (try self.owner.?.pollPhaseReceiptV1() != null) {}
        }
        try t.expectEqual(backend.records_per_cell - 1, self.storage.cells[self.storage.active.?].count);
        self.split_sequence = self.storage.next_sequence;
    }
    pub fn verifyCaptureBoundary(self: *Recording) !void {
        try t.expect(self.storage.next_sequence > self.split_sequence.?);
        try t.expect(self.storage.cells[self.storage.active.?].count > 0);
    }
    pub fn flushState(self: *Recording) !void {
        try self.drain();
    }
    pub fn tick(self: *Recording, files: *Files) !void {
        _ = try invoked(usize, files.run.owner.recordChunkControlTickV1(limit));
        while (try files.run.owner.pollPhaseReceiptV1() != null) {}
        try self.drain();
    }
    pub fn render(self: *Recording, files: *Files, output: []f32, frames: u32) !void {
        const reads = files.reads;
        const observation = try invoked(public.RenderObservation, files.run.owner.recordChunkRenderV1(output, frames));
        try t.expect(observation.completed);
        try t.expectEqual(reads, files.reads);
        try self.pcm.?.appendSuccessfulRender(observation, output);
        try self.drain();
    }
    pub fn step(self: *Recording, files: *Files, frames: u32) !void {
        var output: [512]f32 = undefined;
        try files.workerDrain();
        try self.tick(files);
        try self.render(files, output[0 .. @as(usize, frames) * 2], frames);
        try self.tick(files);
    }
    pub fn finish(self: *Recording, files: *Files) !void {
        try invoked(void, files.run.owner.endChunkRecordingV1());
        try self.drain();
        self.pcm_proof = try self.pcm.?.finish(&self.exporter.?);
        const receipt = try self.exporter.?.completion();
        try t.expectEqual(self.byte_count, receipt.total_bytes);
        try self.exporter.?.deinit();
        self.writing.?.close(t.io);
        self.writing = null;
        // No writer remains; the test owns this private namespace and holds the
        // finalized file immutable until all independent replay scans finish.
        try self.temporary.dir.renamePreserve("private.part", self.temporary.dir, "recording.sme", t.io);
        const file = try self.temporary.dir.openFile(t.io, "recording.sme", .{});
        self.finalized = .{ .file = file, .length = (try file.stat(t.io)).size };
        try t.expectEqual(receipt.total_bytes, self.finalized.?.length);
    }
};

pub const Buffers = struct {
    session: replay.Session = .{},
    storage: *backend.Storage,
    export_scratch: *backend.Scratch,
    // Separate allocations make every live source pass/validator independent.
    io: [4][]u8,
    payload: [5][]u8,
    operation: []trace.Input,
    pcm: []f32,
    pub fn create() !*Buffers {
        const self = try a.create(Buffers);
        errdefer a.destroy(self);
        const storage = try a.create(backend.Storage);
        errdefer a.destroy(storage);
        storage.* = .{};
        const scratch = try a.create(backend.Scratch);
        errdefer a.destroy(scratch);
        self.* = .{ .storage = storage, .export_scratch = scratch, .io = undefined, .payload = undefined, .operation = undefined, .pcm = undefined };
        var ios: usize = 0;
        errdefer for (self.io[0..ios]) |v| a.free(v);
        for (&self.io) |*v| {
            v.* = try a.alloc(u8, 4096);
            ios += 1;
        }
        var payloads: usize = 0;
        errdefer for (self.payload[0..payloads]) |v| a.free(v);
        for (&self.payload) |*v| {
            v.* = try a.alloc(u8, chunks.max_payload_bytes);
            payloads += 1;
        }
        self.operation = try a.alloc(trace.Input, 1016);
        errdefer a.free(self.operation);
        self.pcm = try a.alloc(f32, 512);
        return self;
    }
    pub fn resources(self: *Buffers) replay.Resources {
        return .{ .preflight = .{ .io = self.io[0], .payload = self.payload[0] }, .groups = .{ .io = self.io[1], .payload = self.payload[1] }, .schedule = .{ .io = self.io[2], .payload = self.payload[2] }, .visibility = .{ .io = self.io[3], .payload = self.payload[3] }, .operation = self.operation, .pcm = self.pcm, .storage = self.storage, .export_scratch = self.export_scratch, .actual_payload = self.payload[4] };
    }
    pub fn destroy(self: *Buffers) void {
        // Driver detaches its exporter on both success and failure. Owner must
        // already be destroyed; storage is never reset or reused.
        if (self.storage.status().state != .uninitialized) self.storage.deinit() catch unreachable;
        a.destroy(self.storage);
        a.destroy(self.export_scratch);
        for (self.io) |v| a.free(v);
        for (self.payload) |v| a.free(v);
        a.free(self.operation);
        a.free(self.pcm);
        a.destroy(self);
    }
};
pub const PcmSink = struct {
    owner: *music.MusicRuntime,
    frames: u64 = 0,
    calls: u64 = 0,
    audible_samples: u64 = 0,
    behavior: enum { accept, partial, block, fail, uncertain } = .accept,
    pub fn sink(self: *PcmSink) replay.Sink {
        return .{ .context = self, .write = write };
    }
    pub fn write(raw: *anyopaque, pcm_span: replay.PcmSpan) replay.WriteResult {
        const self: *PcmSink = @ptrCast(@alignCast(raw));
        if (self.owner.control_guard.load(.acquire) or self.owner.renderer.callObservation().sequence & 1 != 0 or
            pcm_span.frame_begin != self.frames or pcm_span.render_index != self.calls) return .failed;
        self.calls += 1;
        self.frames += pcm_span.samples.len / 2;
        for (pcm_span.samples) |sample| if (@abs(sample) > 0.001) {
            self.audible_samples += 1;
        };
        return switch (self.behavior) {
            .accept => .{ .accepted = pcm_span.samples.len },
            .partial => .{ .accepted = pcm_span.samples.len - 1 },
            .block => .would_block,
            .fail => .failed,
            .uncertain => .uncertain,
        };
    }
};

pub fn stateResources() !*public.SnapshotResources {
    const result = try a.create(public.SnapshotResources);
    result.* = .{};
    return result;
}
pub fn terminal(files: *Files, ticket: Ticket) !Terminal {
    var result: ?Terminal = null;
    var accepted: usize = 0;
    while (try files.run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqual(ticket, receipt.ticket);
        if (receipt.event == .accepted) accepted += 1 else {
            try t.expect(result == null);
            result = receipt.event.terminal;
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    return result orelse error.MissingTerminal;
}
pub fn start(recording: anytype, files: *Files) !void {
    const ticket = try files.run.owner.start(files.run.bank.?, f.state_source);
    try recording.tick(files);
    for (0..32) |_| {
        try recording.step(files, 256);
        if ((try files.run.owner.snapshotV1()).state == .playing and files.run.owner.pending == null) break;
    }
    try t.expect((try terminal(files, ticket)) == .executed);
    try t.expectEqual(f.state_source, (try files.run.owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(usize, stems), files.run.renderer.activeVoiceCount());
}
pub const Route = struct { ticket: Ticket, frames: [3]u64 };
pub fn prepare(recording: anytype, files: *Files) !Route {
    const owner = files.run.owner;
    const ticket = try owner.submitV1(files.run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try recording.tick(files);
    for (0..32) |_| {
        if (owner.pending != null) break;
        try files.workerDrain();
        try recording.tick(files);
        if (owner.pending != null) break;
        try recording.step(files, 32);
    }
    const execution = (owner.pending orelse return error.NoPreparedTransition).transition.?;
    try t.expectEqual(@as(u16, 3), execution.cursor.phases.count);
    var result: Route = .{ .ticket = ticket, .frames = undefined };
    for (execution.cursor.phases.slice(), 0..) |phase, i| result.frames[i] = phase.execute_frame;
    try t.expectEqual(span, result.frames[1] - result.frames[0]);
    try t.expectEqual(span, result.frames[2] - result.frames[1]);
    return result;
}
pub fn renderTo(recording: anytype, files: *Files, end: u64, quantum: u32) !void {
    if (end < files.run.renderer.renderFrame()) return error.InvalidFixtureFrame;
    while (files.run.renderer.renderFrame() < end) try recording.step(files, @intCast(@min(@as(u64, quantum), end - files.run.renderer.renderFrame())));
}
pub fn expectDrained(files: *Files) !void {
    const owner = files.run.owner;
    const drain = try owner.drainStatusV1();
    try t.expectEqual(@as(u32, 0), drain.prepared_stream_windows + drain.live_instances + drain.active_music_groups + drain.retired_music_groups + drain.pending_plans + drain.resident_state_transactions);
    try t.expect(owner.pending == null and owner.resident_state == null and owner.confirmed_fill == null);
    try owner.owned_streaming.?.verifyReplayComplete();
}
pub fn stop(recording: anytype, files: *Files) !void {
    const owner = files.run.owner;
    const ticket = try owner.submitV1(files.run.bank.?, .{ .stop = .emergency_ramp });
    try recording.tick(files);
    for (0..32) |_| {
        try recording.step(files, 256);
        if ((try owner.snapshotV1()).state == .ready and owner.pending == null) break;
    }
    try t.expect((try terminal(files, ticket)) == .executed);
    for (0..32) |_| {
        const drain = try owner.drainStatusV1();
        if (drain.prepared_stream_windows + drain.live_instances + drain.active_music_groups + drain.retired_music_groups + drain.pending_plans == 0) break;
        try recording.step(files, 32);
    }
    try files.workerDrain();
    try recording.tick(files);
    try expectDrained(files);
}
pub fn bounded(files: *Files) !void {
    const service = files.run.owner.owned_streaming.?;
    try t.expectEqual(@as(u32, 8192), service.profile.ring_frames);
    try t.expectEqual(@as(u32, 6144), service.profile.high_frames);
    try t.expectEqual(@as(usize, 48), files.run.owner.generation.?.windows.len);
    for (service.slots) |*slot| if (slot.occupied) {
        const ring = &slot.pcm_ring;
        const consumed = ring.consumed.load(.acquire);
        const produced = ring.produced.load(.acquire);
        try t.expect(consumed <= ring.renderProduced() and ring.renderProduced() <= produced);
        try t.expect(produced - consumed <= ring.capacity_frames);
    };
    try t.expectEqual(@as(u64, 0), (try files.run.owner.snapshotV1()).stream_fault_count);
}
pub fn expectWrapped(files: *Files, wraps: u64) !void {
    const owner = files.run.owner;
    const group = files.run.renderer.musicGroup(owner.active_group.?).?;
    for (0..stems) |i| {
        const handle = try owner.owned_streaming.?.handleForSource(group.layers[i].stream().?);
        const source = try owner.owned_streaming.?.renderSource(handle);
        try t.expect(source.ring.consumed.load(.acquire) >= wraps * source.ring.capacity_frames);
    }
    try bounded(files);
}
pub fn distanceToTarget(decoded: *const save.Decoded) u64 {
    var result: u64 = 0;
    for (decoded.entries[0..decoded.header.entry_count]) |entry| result += entry.distance;
    return result;
}
pub const Captured = struct { frame: u64, prefix_samples: usize };
/// No tick is inserted between fence Render and the terminal host poll.
/// The scheduled commit horizon, not a guessed render start, is authoritative.
pub fn capture(recording: anytype, files: *Files, resources: *public.SnapshotResources, decoded: *save.Decoded, output: *[512]f32, split: bool) !Captured {
    try files.workerDrain();
    try recording.tick(files);
    if (split) try recording.prepareCaptureBoundary();
    const owner = files.run.owner;
    const scheduled = try files.run.control.residentCaptureFrame();
    const ticket = try invoked(save.TicketV1, owner.recordChunkCaptureStateV1(files.run.bank.?));
    if (split) try recording.verifyCaptureBoundary();
    try recording.flushState();
    try t.expectEqual(.pending, try invoked(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources)));
    try recording.flushState();
    try t.expect(resources.resource == null);
    // Publish the real capture command; only the later terminal poll collects its fence.
    try recording.tick(files);
    const before_tick = owner.tick;
    const before_frame = files.run.renderer.renderFrame();
    try recording.render(files, output, 256);
    try t.expect(!owner.resident_state.?.terminal);
    const result = try invoked(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources));
    try t.expect(result == .ready);
    try t.expectEqual(before_tick, owner.tick);
    try t.expectEqual(scheduled, result.ready.capture_frame);
    try t.expect(result.ready.capture_frame >= before_frame and result.ready.capture_frame < files.run.renderer.renderFrame());
    try t.expectEqual(resources.snapshot.length, result.ready.byte_size);
    try t.expectEqualDeep(save.hash(resources.snapshot.slice()), result.ready.hash);
    try save.decode(resources.snapshot.slice(), decoded);
    try t.expectEqual(save.stream_fill_profile_version, decoded.header.profile_version);
    try t.expectEqual(save.Mode.playing, decoded.header.mode);
    try public.requireSnapshotForProfile(decoded, profile);
    try t.expectEqualDeep(save.resource(decoded, resources.snapshot.slice()), resources.resource.?);
    try recording.flushState();
    try invoked(void, owner.recordChunkAcknowledgeCaptureV1(ticket));
    try recording.flushState();
    try t.expect(owner.resident_state == null);
    return .{ .frame = scheduled, .prefix_samples = @intCast((scheduled - before_frame) * 2) };
}
pub fn expectOccurrence(decoded: *const save.Decoded, route: Route, occurrence: usize, capture_frame: u64) !void {
    const cursor = capture_frame - route.frames[occurrence];
    try t.expectEqual(@as(u16, 1), decoded.header.version);
    try t.expectEqual(@as(u16, 3), decoded.header.profile_version);
    try t.expectEqual(@as(?u8, @intCast(occurrence)), decoded.header.fill_occurrence);
    try t.expectEqual(@as(u8, @intCast(occurrence + 1)), decoded.header.executed_prefix);
    try t.expectEqual(f.segments[1].value(), decoded.header.physical_segment);
    try t.expectEqual(cursor, decoded.header.cursor);
    try t.expectEqual(@as(u8, @intCast(2 - occurrence)), decoded.header.entry_count);
    try t.expectEqual(span - cursor, decoded.entries[0].distance);
    if (occurrence == 0) {
        try t.expectEqual(f.segments[1].value(), decoded.entries[0].segment);
        try t.expectEqual(@as(u8, 1), decoded.entries[0].occurrence);
        try t.expectEqual(span, decoded.entries[1].distance);
        try t.expect(!decoded.entries[0].target);
    }
    try t.expect(decoded.entries[decoded.header.entry_count - 1].target);
    try t.expectEqual(route.frames[2] - capture_frame, distanceToTarget(decoded));
}
/// PCM reference is a private file written from the actual original suffix.
/// Only a fixed 256-frame scratch span is ever resident in test memory.
pub const Suffix = struct {
    temporary: t.TmpDir,
    file: std.Io.File,
    samples: u64 = 0,
    compared: u64 = 0,
    audible: u64 = 0,
    pub fn create() !Suffix {
        var temporary = t.tmpDir(.{});
        errdefer temporary.cleanup();
        const file = try temporary.dir.createFile(t.io, "suffix.pcm", .{ .read = true, .exclusive = true });
        return .{ .temporary = temporary, .file = file };
    }
    pub fn destroy(self: *Suffix) void {
        self.file.close(t.io);
        self.temporary.cleanup();
    }
    pub fn append(self: *Suffix, pcm: []const f32) !void {
        try t.expect(pcm.len <= 512);
        try self.file.writePositionalAll(t.io, std.mem.sliceAsBytes(pcm), self.samples * @sizeOf(f32));
        self.samples += pcm.len;
        for (pcm) |sample| if (@abs(sample) > 0.001) {
            self.audible += 1;
        };
    }
    pub fn compare(self: *Suffix, pcm: []const f32) !void {
        try t.expect(pcm.len <= 512 and self.compared + pcm.len <= self.samples);
        var expected: [512]f32 = undefined;
        const bytes = std.mem.sliceAsBytes(expected[0..pcm.len]);
        try t.expectEqual(bytes.len, try self.file.readPositionalAll(t.io, bytes, self.compared * @sizeOf(f32)));
        for (expected[0..pcm.len], pcm) |x, y| try t.expectApproxEqAbs(x, y, 0.0001);
        self.compared += pcm.len;
    }
};
pub fn originalSuffix(recording: anytype, files: *Files, route: Route, decoded: *const save.Decoded, captured: Captured, output: *[512]f32, suffix: *Suffix) !void {
    try suffix.append(output[captured.prefix_samples..]);
    const end = captured.frame + distanceToTarget(decoded) + 256;
    while (files.run.renderer.renderFrame() < end) {
        try files.workerDrain();
        try recording.tick(files);
        const frames: u32 = @intCast(@min(@as(u64, 256), end - files.run.renderer.renderFrame()));
        try recording.render(files, output[0 .. frames * 2], frames);
        try suffix.append(output[0 .. frames * 2]);
        try recording.tick(files);
        try bounded(files);
    }
    try t.expectEqual((distanceToTarget(decoded) + 256) * 2, suffix.samples);
    try t.expect(suffix.audible > 0);
    try t.expectEqual(f.state_target, (try files.run.owner.snapshotV1()).committed_state);
    try t.expect((try terminal(files, route.ticket)) == .executed);
}
/// The caller table is copied then destroyed immediately after real admission.
/// Installation can be 128 frames into a quantum: compare only after its gate.
pub fn restore(recording: anytype, files: *Files, resources: *const public.SnapshotResources, decoded: *const save.Decoded, suffix: ?*Suffix) !void {
    try expectDrained(files);
    const owner = files.run.owner;
    const caller = try stateResources();
    try caller.registerForProfileV1(a, profile, resources.resource.?, resources.snapshot.slice());
    const ticket = invoked(Ticket, owner.recordChunkRestoreStateV1(files.run.bank.?, caller)) catch |err| {
        a.destroy(caller);
        return err;
    };
    caller.clearV1();
    @memset(caller.snapshot.bytes[0..resources.snapshot.length], 0xa5);
    a.destroy(caller);
    try recording.flushState();
    try t.expectEqual(.pending, try invoked(save.RestorePollV1, owner.recordChunkPollRestoreStateV1(ticket)));
    try recording.flushState();
    var output: [512]f32 = undefined;
    var installed: ?music.PhaseReceipt = null;
    const install_frames: u32 = if (decoded.header.entry_count == 0) 256 else @intCast(@max(@as(u64, 1), @min(@as(u64, 256), decoded.entries[0].distance)));
    for (0..64) |_| {
        try files.workerDrain();
        try recording.tick(files);
        const scheduled: ?u64 = if (owner.resident_state.?.restore_stage == .published) owner.resident_state.?.anchor.frame else null;
        const before_tick = owner.tick;
        const before_frame = files.run.renderer.renderFrame();
        try recording.render(files, output[0 .. install_frames * 2], install_frames);
        const result = try invoked(save.RestorePollV1, owner.recordChunkPollRestoreStateV1(ticket));
        try recording.flushState();
        try t.expectEqual(before_tick, owner.tick);
        if (result == .installed) {
            installed = result.installed;
            try t.expectEqual(scheduled orelse return error.UnscheduledInstall, result.installed.effective_frame);
            try t.expect(result.installed.effective_frame >= before_frame and result.installed.effective_frame < files.run.renderer.renderFrame());
            const prefix: usize = @intCast((result.installed.effective_frame - before_frame) * 2);
            for (output[0..prefix]) |sample| try t.expectEqual(@as(f32, 0), sample);
            if (suffix) |reference| try reference.compare(output[prefix .. install_frames * 2]);
            break;
        }
        try t.expect(result == .pending);
        for (output[0 .. install_frames * 2]) |sample| try t.expectEqual(@as(f32, 0), sample);
    }
    const phase = installed orelse return error.RestoreDidNotInstall;
    try t.expectEqualDeep(phase, (try terminal(files, ticket)).executed);
    // The immediate poll has installed the real logical owner already. Its
    // thread-safe snapshot is a separately published Control view.
    try t.expectEqual(.playing, owner.state);
    const generation = owner.generation.?;
    try t.expectEqual(f.state_source.value(), generation.loaded.tables.states[generation.director.?.committed_state].key.id);
    try t.expectEqual(decoded.header.physical_segment, owner.rendering_segment);
    try t.expect(owner.pending != null);
    const installed_frame = files.run.renderer.renderFrame();
    const installed_call = files.run.renderer.callObservation().sequence;
    // Exactly one recorded tick publishes that view, with no Render/PCM step.
    try recording.tick(files);
    try t.expectEqual(installed_frame, files.run.renderer.renderFrame());
    try t.expectEqual(installed_call, files.run.renderer.callObservation().sequence);
    try t.expectEqual(f.state_source, (try owner.snapshotV1()).committed_state);
    const end = phase.effective_frame + distanceToTarget(decoded) + 256;
    var boundary = phase.effective_frame;
    for (decoded.entries[0..decoded.header.entry_count]) |entry| {
        boundary += entry.distance;
        while (files.run.renderer.renderFrame() < boundary + 32) {
            try files.workerDrain();
            try recording.tick(files);
            const before = files.run.renderer.renderFrame();
            const stop_at = if (before < boundary) boundary else boundary + 32;
            const frames: u32 = @intCast(@min(@as(u64, 256), stop_at - before));
            try recording.render(files, output[0 .. frames * 2], frames);
            if (suffix) |reference| try reference.compare(output[0 .. frames * 2]);
            try recording.tick(files);
            try bounded(files);
        }
        try t.expectEqual(entry.segment, (try owner.snapshotV1()).rendering_segment.value());
        try t.expectEqual(if (entry.target) f.state_target else f.state_source, (try owner.snapshotV1()).committed_state);
        if (!entry.target) try t.expectEqual(entry.occurrence, owner.confirmed_fill.?.occurrence);
    }
    while (files.run.renderer.renderFrame() < end) {
        try files.workerDrain();
        try recording.tick(files);
        const frames: u32 = @intCast(@min(@as(u64, 256), end - files.run.renderer.renderFrame()));
        try recording.render(files, output[0 .. frames * 2], frames);
        if (suffix) |reference| try reference.compare(output[0 .. frames * 2]);
        try recording.tick(files);
    }
    if (suffix) |reference| try t.expectEqual(reference.samples, reference.compared);
    try t.expectEqual(f.state_target, (try owner.snapshotV1()).committed_state);
    try files.workerDrain();
    try recording.tick(files);
    try invoked(void, owner.recordChunkAcknowledgeRestoreV1(ticket));
    try recording.flushState();
    try t.expect(owner.resident_state == null and owner.pending == null);
    try bounded(files);
}
pub fn expectPristine(files: *Files, buffers: *Buffers, reads: usize, next_ticket: u64) !void {
    try t.expect(!buffers.session.owner_attached);
    try t.expectEqual(@as(u64, 0), files.run.owner.tick);
    try t.expectEqual(@as(u64, 0), files.run.renderer.renderFrame());
    try t.expectEqual(@as(u64, 0), files.run.renderer.callObservation().sequence);
    try t.expectEqual(@as(usize, 0), files.run.owner.replayInputs().len);
    try t.expectEqual(backend.State.uninitialized, buffers.storage.status().state);
    try t.expectEqual(next_ticket, files.run.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(reads, files.reads);
    try t.expect(files.run.owner.resident_state == null);
}
