//! New companion unit tests plus an actual public Render integration below.
//! Unit observation/sample fixtures deliberately test the trusted host boundary;
//! they are not represented as real runtime provenance. Original success proof
//! always requires the real backend Exporter confirmed-write completion path.
const std = @import("std");
const trace = @import("sme-trace");
const music = @import("music");
const p = trace.chunk_pcm_proof;
const r = trace.chunk_recording;
const c = trace.chunks;
const s = trace.schema;
const t = std.testing;
const a = t.allocator;
const Observation = music.PublicReplayV1.RenderObservation;

fn preamble(quantum: u32) !c.Preamble {
    return c.Preamble.init(c.Identity.fromHeader(.{
        .compiler_version = 1,
        .algorithm_version = 1,
        .bank_content_hash = @splat(0x11),
        .profile = 1,
        .seed = 7,
        .initial_state_hash = @splat(0x22),
        .sample_rate = 48000,
        .quantum_frames = quantum,
        .bank_major = 1,
        .bank_minor = 0,
        .bank_build_id = 1,
        .generation = 1,
        .capacity_profile_hash = @splat(0x33),
    }), .stream_serial_v1, @splat(0x44));
}

fn observation(frame: u64, call: u64, count: u32) Observation {
    return .{ .requested_frames = count, .frame_before = frame, .frame_after = frame + count, .call_sequence_before = call, .call_sequence_after = call + 2, .completed = true };
}

fn marker(order: u64, frame: u64, call: u64, kind: s.RuntimeStepKind, count: u32) s.Input {
    return .{ .position = .{ .control_tick = 0, .accepted_control_frame = frame, .input_order = order }, .payload = .{ .runtime_step = .{
        .profile = .stream_serial_v1,
        .kind = kind,
        .context = 1,
        .frame_count = count,
        .render_call_sequence = call,
        .render_gate = 0,
        .next_command_sequence = 1,
        .next_request_id = 1,
    } } };
}

const Sink = struct {
    bytes: [16384]u8 = undefined,
    used: usize = 0,
    uncertain: bool = false,
    fn write(raw: *anyopaque, offset: u64, bytes: []const u8) r.WriteResult {
        const self: *Sink = @ptrCast(@alignCast(raw));
        if (self.uncertain) return .uncertain;
        if (offset != self.used or bytes.len > self.bytes.len - self.used) return .failed;
        @memcpy(self.bytes[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
        return .{ .written = bytes.len };
    }
    fn sink(self: *Sink) r.Sink {
        return .{ .context = self, .writeAt = write };
    }
};

const Harness = struct {
    storage: *r.Storage,
    scratch: *r.Scratch,
    exporter: r.Exporter,
    sink: Sink = .{},
    order: u64 = 1,
    frame: u64 = 0,
    call: u64 = 0,

    fn init(quantum: u32) !Harness {
        const storage = try a.create(r.Storage);
        errdefer a.destroy(storage);
        storage.* = .{};
        try storage.init(try preamble(quantum), 17, 3);
        const scratch = try a.create(r.Scratch);
        errdefer a.destroy(scratch);
        try t.expectEqual(r.CaptureResult.retained, storage.appendInput(marker(0, 0, 0, .begin, 0), .{ .control_tick = 0, .control_frame = 0, .render_call_sequence = 0 }));
        return .{ .storage = storage, .scratch = scratch, .exporter = try r.Exporter.init(storage, scratch) };
    }

    fn deinit(self: *Harness) void {
        self.exporter.abandonArtifact() catch {};
        self.storage.serviceFailure();
        self.exporter.discardRemaining() catch {};
        self.exporter.deinit() catch {};
        self.storage.deinit() catch {};
        a.destroy(self.scratch);
        a.destroy(self.storage);
    }

    fn record(self: *Harness, count: u32) !Observation {
        const result = observation(self.frame, self.call, count);
        try t.expectEqual(r.CaptureResult.retained, self.storage.appendInput(marker(self.order, self.frame, self.call, .render, count), .{ .control_tick = 0, .control_frame = self.frame, .render_call_sequence = self.call }));
        self.order += 1;
        self.frame += count;
        self.call += 2;
        return result;
    }

    fn seal(self: *Harness) !void {
        try t.expectEqual(r.CaptureResult.retained, self.storage.finish(marker(self.order, self.frame, self.call, .end, 0)));
    }

    fn drain(self: *Harness) !void {
        for (0..1024) |_| {
            const result = try self.exporter.writeStep(self.sink.sink(), 127);
            if (result == .terminal_accepted) return;
            try t.expect(result == .progress or result == .frame_accepted);
        }
        return error.ExportDidNotFinish;
    }

    fn binding(self: *Harness, audio_frames: u64) !p.SourceBinding {
        const scratch = try a.alloc(u8, c.max_payload_bytes);
        defer a.free(scratch);
        var validator = try c.Validator.init(scratch, .{ .max_total_inputs = 1000, .max_total_schedule = 1000, .max_frames = 1000, .max_total_bytes = self.sink.bytes.len });
        var offset: usize = 0;
        while (offset < self.sink.used) {
            const result = try validator.feed(self.sink.bytes[offset..self.sink.used]);
            try t.expect(result.consumed > 0);
            offset += result.consumed;
        }
        return p.SourceBinding.fromFraming(try validator.finishAtEof(), audio_frames);
    }
};

const sample_bits = [_]u32{ 0x00000000, 0x80000000, 0x3f800000, 0xbf800000, 0x7fc01234, 0x7fa01234, 0x7f800000, 0xff800000 };
fn bitSamples() [sample_bits.len]f32 {
    var samples: [sample_bits.len]f32 = undefined;
    for (&samples, sample_bits) |*sample, bits| sample.* = @bitCast(bits);
    return samples;
}

fn fixtureProof(h: *Harness, samples: []const f32) !p.Proof {
    var capture = try p.Capture.init(h.storage);
    if (samples.len != 0) try capture.appendSuccessfulRender(try h.record(@intCast(samples.len / 2)), samples);
    try h.seal();
    try h.drain();
    return capture.finish(&h.exporter);
}

test "PCM companion canonical f32 LE stereo digest preserves zeros infinities and NaN bits" {
    var h = try Harness.init(256);
    defer h.deinit();
    const samples = bitSamples();
    const proof = try fixtureProof(&h, &samples);
    const hex = std.fmt.bytesToHex(proof.pcm_digest, .lower);
    // Independently generated SHA-256 of the documented domain and explicit LE
    // bytes 00000000 00000080 0000803f 000080bf 3412c07f 3412a07f 0000807f 000080ff.
    try t.expectEqualStrings("237476f526f20ab1bb36b4ff1c95c491748ccbe276498553c8aee8a638049947", &hex);
    try t.expectEqual(@as(u64, 4), proof.audio_frames);
    try t.expectEqual(@as(u64, 1), proof.render_calls);
    try t.expectEqual(@as(u16, 2), proof.channels);
    try t.expectEqual(@as(u32, 48000), proof.sample_rate);
    try t.expectEqualDeep(h.storage.preamble.identity, proof.identity);
    const completion = try h.exporter.completion();
    try t.expectEqual(@as(u64, 2), completion.total_frames);
    try t.expectEqual(completion.total_frames, proof.source_container_frames);
    try t.expect(proof.audio_frames != completion.total_frames);
    try t.expectEqualDeep(completion.terminal_hash, proof.source_terminal_hash);
    try t.expectEqual(completion.storage_generation, proof.storage_generation);
    try proof.validate();
}

test "PCM companion wire encoding is fixed LE roundtrip and rejects truncation corruption and suffix" {
    var h = try Harness.init(256);
    defer h.deinit();
    const proof = try fixtureProof(&h, &bitSamples());
    var bytes: [p.proof_bytes + 1]u8 = undefined;
    const wire = try p.encode(&bytes, proof);
    try t.expectEqual(@as(usize, 374), p.proof_bytes);
    try t.expectEqualStrings("SMEPCM01", wire[0..8]);
    try t.expectEqualSlices(u8, &.{ 1, 0, 1, 0, 1, 0, 2, 0, 0x80, 0xbb, 0, 0 }, wire[8..20]);
    try t.expectEqualDeep(proof, try p.decode(wire));
    try t.expectError(error.BufferTooSmall, p.encode(bytes[0 .. p.proof_bytes - 1], proof));
    for (0..p.proof_bytes) |length| try t.expectError(error.Truncated, p.decode(wire[0..length]));
    bytes[p.proof_bytes] = 0;
    try t.expectError(error.TrailingBytes, p.decode(&bytes));
    bytes[p.proof_bytes - 1] ^= 1;
    try t.expectError(error.HashMismatch, p.decode(bytes[0..p.proof_bytes]));
}

test "PCM companion verifier matches original only with matching actual sample digest" {
    var h = try Harness.init(256);
    defer h.deinit();
    const samples = bitSamples();
    const proof = try fixtureProof(&h, &samples);
    const binding = try h.binding(4);
    var verifier = try p.Verifier.init(proof, binding);
    try verifier.appendSuccessfulRender(observation(0, 0, 4), &samples);
    const assessment = try verifier.finish();
    try t.expectEqual(p.PcmEvidence.original_pcm_matches, assessment.evidence);
    try assessment.requireOriginalMatch();
    try t.expectEqualDeep(proof.pcm_digest, assessment.pcm_digest);
    try t.expectError(error.InvalidState, verifier.finish());
    try t.expectError(error.InvalidState, verifier.appendSuccessfulRender(observation(4, 2, 1), &.{ 0, 0 }));
}

test "PCM companion missing original remains explicit schedule-only evidence and cannot verify" {
    var h = try Harness.init(256);
    defer h.deinit();
    const samples = bitSamples();
    _ = try fixtureProof(&h, &samples);
    var verifier = try p.Verifier.init(null, try h.binding(4));
    try verifier.appendSuccessfulRender(observation(0, 0, 4), &samples);
    const assessment = try verifier.finish();
    try t.expectEqual(p.PcmEvidence.original_not_supplied, assessment.evidence);
    try t.expectError(error.MissingOriginalProof, assessment.requireOriginalMatch());
}

test "PCM companion provided proof mismatch never downgrades to missing proof" {
    var h = try Harness.init(256);
    defer h.deinit();
    const samples = bitSamples();
    const proof = try fixtureProof(&h, &samples);
    const binding = try h.binding(4);
    inline for (.{ "recording_id", "terminal_hash" }) |field| {
        var wrong = binding;
        @field(wrong, field)[0] ^= 1;
        try t.expectError(error.ProofBindingMismatch, p.Verifier.init(proof, wrong));
    }
    inline for (.{ "total_inputs", "total_schedule", "container_frames", "total_bytes", "audio_frames" }) |field| {
        var wrong = binding;
        @field(wrong, field) += 1;
        try t.expectError(error.ProofBindingMismatch, p.Verifier.init(proof, wrong));
    }
    var wrong = binding;
    wrong.identity.seed += 1;
    try t.expectError(error.ProofBindingMismatch, p.Verifier.init(proof, wrong));
    wrong = binding;
    wrong.identity.sample_rate += 1;
    try t.expectError(error.ProofBindingMismatch, p.Verifier.init(proof, wrong));
    var corrupted = proof;
    corrupted.pcm_digest[0] ^= 1;
    try t.expectError(error.HashMismatch, p.Verifier.init(corrupted, binding));
}

test "PCM companion exact bit comparison rejects signed-zero NaN-payload and channel-order changes" {
    var h = try Harness.init(256);
    defer h.deinit();
    const samples = bitSamples();
    const proof = try fixtureProof(&h, &samples);
    const binding = try h.binding(4);
    for ([_]usize{ 0, 4, 5 }) |index| {
        var changed = samples;
        changed[index] = @bitCast(sample_bits[index] ^ @as(u32, if (index == 0) 0x80000000 else 1));
        var verifier = try p.Verifier.init(proof, binding);
        try verifier.appendSuccessfulRender(observation(0, 0, 4), &changed);
        try t.expectError(error.PcmMismatch, verifier.finish());
        try t.expectError(error.InvalidState, verifier.finish());
    }
    var changed = samples;
    std.mem.swap(f32, &changed[2], &changed[3]);
    var verifier = try p.Verifier.init(proof, binding);
    try verifier.appendSuccessfulRender(observation(0, 0, 4), &changed);
    try t.expectError(error.PcmMismatch, verifier.finish());
}

test "PCM companion poisons duplicate skipped reordered and malformed observations" {
    var h = try Harness.init(256);
    defer h.deinit();
    const samples = [_]f32{ 1, 2, 3, 4 };
    const proof = try fixtureProof(&h, &samples);
    const binding = try h.binding(2);
    var duplicate = try p.Verifier.init(null, binding);
    try duplicate.appendSuccessfulRender(observation(0, 0, 1), samples[0..2]);
    try t.expectError(error.InvalidRenderObservation, duplicate.appendSuccessfulRender(observation(0, 0, 1), samples[0..2]));
    try t.expectError(error.InvalidState, duplicate.finish());
    const fields = .{ "frame_before", "frame_after", "call_sequence_before", "call_sequence_after" };
    inline for (fields) |field| {
        var verifier = try p.Verifier.init(proof, binding);
        var bad = observation(0, 0, 2);
        @field(bad, field) += 1;
        try t.expectError(error.InvalidRenderObservation, verifier.appendSuccessfulRender(bad, &samples));
        try t.expectError(error.InvalidState, verifier.appendSuccessfulRender(observation(0, 0, 2), &samples));
    }
    var skipped = try p.Verifier.init(null, binding);
    try t.expectError(error.InvalidRenderObservation, skipped.appendSuccessfulRender(observation(1, 2, 1), samples[2..]));
    var unfinished = try p.Verifier.init(proof, binding);
    var bad = observation(0, 0, 2);
    bad.completed = false;
    try t.expectError(error.InvalidRenderObservation, unfinished.appendSuccessfulRender(bad, &samples));
    try t.expectError(error.InvalidState, unfinished.finish());
}

test "PCM companion bounded quantum and exact sample count reject before reading samples" {
    var h = try Harness.init(256);
    defer h.deinit();
    const proof = try fixtureProof(&h, &.{ 1, 2 });
    const binding = try h.binding(1);
    for ([_]usize{ 0, 1, 3, 4 }) |length| {
        const samples = [_]f32{ 1, 2, 3, 4 };
        var verifier = try p.Verifier.init(proof, binding);
        try t.expectError(error.InvalidSampleCount, verifier.appendSuccessfulRender(observation(0, 0, 1), samples[0..length]));
        try t.expectError(error.InvalidState, verifier.finish());
    }
    var zero = try p.Verifier.init(null, binding);
    try t.expectError(error.InvalidRenderObservation, zero.appendSuccessfulRender(observation(0, 0, 0), &.{}));
    var too_large = try p.Verifier.init(null, binding);
    try t.expectError(error.WorkLimit, too_large.appendSuccessfulRender(observation(0, 0, 257), &.{}));
    var hard_limit = try p.Verifier.init(null, binding);
    try t.expectError(error.WorkLimit, hard_limit.appendSuccessfulRender(observation(0, 0, p.max_quantum_frames + 1), &.{}));
    var high = try Harness.init(p.max_quantum_frames + 1);
    defer high.deinit();
    try t.expectError(error.UnsupportedPcmMode, p.Capture.init(high.storage));
    var wrong = binding;
    wrong.identity.quantum_frames = p.max_quantum_frames + 1;
    try t.expectError(error.UnsupportedPcmMode, p.Verifier.init(null, wrong));
}

test "PCM companion fixed maximum quantum is accepted with constant accumulator memory" {
    var h = try Harness.init(p.max_quantum_frames);
    defer h.deinit();
    var samples: [p.max_quantum_frames * p.channels]f32 = @splat(0);
    samples[0] = 1;
    samples[samples.len - 1] = -1;
    const proof = try fixtureProof(&h, &samples);
    var verifier = try p.Verifier.init(proof, try h.binding(p.max_quantum_frames));
    try verifier.appendSuccessfulRender(observation(0, 0, p.max_quantum_frames), &samples);
    try (try verifier.finish()).requireOriginalMatch();
    try t.expect(@sizeOf(p.Capture) < 2048 and @sizeOf(p.Verifier) < 2048);
}

test "PCM companion prefix and excess samples never certify completion" {
    var h = try Harness.init(256);
    defer h.deinit();
    const proof = try fixtureProof(&h, &.{ 1, 2, 3, 4 });
    const binding = try h.binding(2);
    var omitted = try p.Verifier.init(proof, binding);
    try t.expectError(error.IncompletePcm, omitted.finish());
    try t.expectError(error.InvalidState, omitted.appendSuccessfulRender(observation(0, 0, 2), &.{ 1, 2, 3, 4 }));
    var prefix = try p.Verifier.init(null, binding);
    try prefix.appendSuccessfulRender(observation(0, 0, 1), &.{ 1, 2 });
    try t.expectError(error.IncompletePcm, prefix.finish());
    var excess = try p.Verifier.init(null, binding);
    try t.expectError(error.IncompletePcm, excess.appendSuccessfulRender(observation(0, 0, 3), &.{ 1, 2, 3, 4, 5, 6 }));
    try t.expectError(error.InvalidState, excess.finish());
    // Identical concatenated PCM with changed Render call grouping is not the
    // original call history and must not pass the companion's call-count check.
    var regrouped = try p.Verifier.init(proof, binding);
    try regrouped.appendSuccessfulRender(observation(0, 0, 1), &.{ 1, 2 });
    try regrouped.appendSuccessfulRender(observation(1, 2, 1), &.{ 3, 4 });
    try t.expectError(error.IncompletePcm, regrouped.finish());
}

test "PCM companion counter boundaries fail without integer or SHA-length wrap" {
    var h = try Harness.init(256);
    defer h.deinit();
    _ = try fixtureProof(&h, &.{ 1, 2 });
    var binding = try h.binding(1);
    binding.audio_frames = p.max_audio_frames;
    var sha_length = try p.Verifier.init(null, binding);
    // Deliberate near-limit state injection avoids an impossible-duration test.
    sha_length.stream.audio_frames = p.max_audio_frames;
    try t.expectError(error.CounterOverflow, sha_length.appendSuccessfulRender(observation(p.max_audio_frames, 0, 1), &.{ 1, 2 }));
    try t.expectError(error.InvalidState, sha_length.finish());
    var call_wrap = try p.Verifier.init(null, binding);
    call_wrap.stream.next_call = std.math.maxInt(u64) - 1;
    var bad = observation(0, 0, 1);
    bad.call_sequence_before = std.math.maxInt(u64) - 1;
    bad.call_sequence_after = 0;
    try t.expectError(error.CounterOverflow, call_wrap.appendSuccessfulRender(bad, &.{ 1, 2 }));
    var frame_wrap = try p.Verifier.init(null, binding);
    frame_wrap.stream.audio_frames = std.math.maxInt(u64);
    bad = observation(0, 0, 1);
    bad.frame_before = std.math.maxInt(u64);
    bad.frame_after = 0;
    try t.expectError(error.CounterOverflow, frame_wrap.appendSuccessfulRender(bad, &.{ 1, 2 }));
}

test "PCM companion zero-audio recording has domain digest and still requires real successful export" {
    var h = try Harness.init(256);
    defer h.deinit();
    const proof = try fixtureProof(&h, &.{});
    const hex = std.fmt.bytesToHex(proof.pcm_digest, .lower);
    try t.expectEqualStrings("eed2ef9a78e517defee695a767b05fd0c457d2bc0baeafe1e5351cc64f3db341", &hex);
    try t.expectEqual(@as(u64, 0), proof.audio_frames);
    var verifier = try p.Verifier.init(proof, try h.binding(0));
    try (try verifier.finish()).requireOriginalMatch();
}

// Synthetic metadata only, for unreachable-duration arithmetic boundaries.
// This helper does not claim those samples were rendered or grant provenance.
fn resealFixtureMetadata(proof: *p.Proof) !void {
    var bytes: [p.proof_bytes]u8 = undefined;
    var encoder: trace.codec.Encoder = .{ .bytes = &bytes };
    try encoder.put(proof.*);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(p.proof_domain);
    hash.update(bytes[0 .. p.proof_bytes - 32]);
    hash.final(&proof.proof_hash);
}

test "PCM companion capacity validation accepts extreme short calls and exact ceil boundaries without multiplication overflow" {
    var h = try Harness.init(p.max_quantum_frames);
    defer h.deinit();
    var proof = try fixtureProof(&h, &.{ 1, 2 });
    const quantum: u64 = proof.identity.quantum_frames;
    proof.audio_frames = p.max_audio_frames;
    proof.render_calls = proof.audio_frames; // Valid one-frame Render calls.
    try t.expectError(error.Overflow, std.math.mul(u64, proof.render_calls, quantum));
    try resealFixtureMetadata(&proof);
    try proof.validate();

    // The maximal valid frame count has a nonzero remainder: the floor is one
    // call short, and exactly the ceiling is sufficient.
    const quotient = proof.audio_frames / quantum;
    try t.expect(proof.audio_frames % quantum != 0);
    proof.render_calls = quotient + 1;
    try resealFixtureMetadata(&proof);
    try proof.validate();
    proof.render_calls = quotient;
    try resealFixtureMetadata(&proof);
    try t.expectError(error.InvalidProof, proof.validate());

    // An exact multiple must not accidentally require an extra call.
    proof.audio_frames -= proof.audio_frames % quantum;
    proof.render_calls = quotient;
    try resealFixtureMetadata(&proof);
    try proof.validate();
    proof.render_calls -= 1;
    try resealFixtureMetadata(&proof);
    try t.expectError(error.InvalidProof, proof.validate());

    // Existing sample-length and nonzero-per-call bounds remain unchanged.
    proof.audio_frames = p.max_audio_frames + 1;
    proof.render_calls = proof.audio_frames;
    try resealFixtureMetadata(&proof);
    try t.expectError(error.InvalidProof, proof.validate());
    proof.audio_frames = p.max_audio_frames;
    proof.render_calls = proof.audio_frames + 1;
    try resealFixtureMetadata(&proof);
    try t.expectError(error.InvalidProof, proof.validate());
}

test "PCM companion rejects early finish manual ack failure and wrong original exporter" {
    var early = try Harness.init(256);
    defer early.deinit();
    var capture_early = try p.Capture.init(early.storage);
    try t.expectError(error.InvalidState, capture_early.finish(&early.exporter));
    try early.seal();
    try early.drain();
    try t.expectError(error.InvalidState, capture_early.finish(&early.exporter));

    var manual = try Harness.init(256);
    defer manual.deinit();
    var capture_manual = try p.Capture.init(manual.storage);
    try manual.seal();
    while (try manual.exporter.poll()) |lease| {
        _ = try manual.exporter.encodeLease(lease);
        try manual.exporter.ack(lease);
    }
    try t.expectError(error.UnconfirmedWrites, capture_manual.finish(&manual.exporter));

    var failed = try Harness.init(256);
    defer failed.deinit();
    var capture_failed = try p.Capture.init(failed.storage);
    try failed.seal();
    failed.sink.uncertain = true;
    try t.expectEqual(r.WriteProgress.failed, try failed.exporter.writeStep(failed.sink.sink(), 127));
    try t.expectError(error.ExportFailed, capture_failed.finish(&failed.exporter));

    var other = try Harness.init(256);
    defer other.deinit();
    var wrong = try Harness.init(256);
    defer wrong.deinit();
    var capture_wrong = try p.Capture.init(wrong.storage);
    try t.expectError(error.ProofBindingMismatch, capture_wrong.finish(&other.exporter));
}

test "PCM companion captures fail on original identity change omitted render and repeated append" {
    var h = try Harness.init(256);
    defer h.deinit();
    var changed = try p.Capture.init(h.storage);
    const saved = h.storage.preamble;
    h.storage.preamble.identity.seed += 1;
    try t.expectError(error.ProofBindingMismatch, changed.appendSuccessfulRender(observation(0, 0, 1), &.{ 0, 0 }));
    h.storage.preamble = saved;
    try t.expectError(error.InvalidState, changed.appendSuccessfulRender(observation(0, 0, 1), &.{ 0, 0 }));

    var missing = try Harness.init(256);
    defer missing.deinit();
    var capture_missing = try p.Capture.init(missing.storage);
    _ = try missing.record(1);
    try missing.seal();
    try missing.drain();
    try t.expectError(error.IncompletePcm, capture_missing.finish(&missing.exporter));

    var duplicate = try Harness.init(256);
    defer duplicate.deinit();
    var capture_duplicate = try p.Capture.init(duplicate.storage);
    const observed = try duplicate.record(1);
    try capture_duplicate.appendSuccessfulRender(observed, &.{ 0, 0 });
    try t.expectError(error.InvalidRenderObservation, capture_duplicate.appendSuccessfulRender(observed, &.{ 0, 0 }));
    try duplicate.seal();
    try duplicate.drain();
    try t.expectError(error.InvalidState, capture_duplicate.finish(&duplicate.exporter));
}

test "PCM companion capture initialization requires begin and cannot start midway" {
    const storage = try a.create(r.Storage);
    defer a.destroy(storage);
    storage.* = .{};
    try t.expectError(error.InvalidCaptureStart, p.Capture.init(storage));
    var h = try Harness.init(256);
    defer h.deinit();
    _ = try h.record(1);
    try t.expectError(error.InvalidCaptureStart, p.Capture.init(h.storage));
}

test "PCM companion original captures actual public Render output before buffer reuse" {
    const f = @import("public_stream_replay_fixture.zig");
    const bank = try f.build();
    defer a.free(bank);
    const storage = try a.create(r.Storage);
    defer a.destroy(storage);
    storage.* = .{};
    const scratch = try a.create(r.Scratch);
    defer a.destroy(scratch);
    const files = try f.Files.create(bank, f.default_config);
    var exporter: ?r.Exporter = null;
    defer {
        files.finish() catch unreachable;
        if (exporter) |*active| {
            active.abandonArtifact() catch {};
            storage.serviceFailure();
            active.discardRemaining() catch {};
            active.deinit() catch {};
        }
        storage.deinit() catch {};
    }
    const owner = files.run.owner;
    const initial_reads = files.reads;
    switch (owner.beginChunkRecordingV1(storage, .{ .recording_nonce = @splat(0x79), .storage_id = 99, .incarnation = 1, .max_inputs = 1000 })) {
        .not_started => |err| return err,
        .started => |result| try result.engine_result,
    }
    exporter = try r.Exporter.init(storage, scratch);
    var capture = try p.Capture.init(storage);
    var output: [64]f32 = @splat(17); // Sentinel must be replaced by real Render.
    const actual = switch (owner.recordChunkRenderV1(&output, 32)) {
        .not_started => |err| return err,
        .started => |result| try result.engine_result,
    };
    try t.expect(actual.completed);
    try t.expectEqual(@as(u64, 32), files.run.renderer.renderFrame());
    try t.expectEqual(@as(u64, 2), files.run.renderer.callObservation().sequence);
    for (output) |sample| try t.expectEqual(@as(f32, 0), sample);
    var expected = std.crypto.hash.sha2.Sha256.init(.{});
    expected.update(p.samples_domain);
    for (output) |sample| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, @bitCast(sample), .little);
        expected.update(&bytes);
    }
    var expected_digest: p.Hash = undefined;
    expected.final(&expected_digest);
    try capture.appendSuccessfulRender(actual, &output);
    @memset(&output, 23); // Capture must have consumed, never retained this slice.
    // The real Control call collects Render observations before actual closure.
    switch (owner.recordChunkControlTickV1(f.rt.max_control_drain)) {
        .not_started => |err| return err,
        .started => |result| _ = try result.engine_result,
    }
    while (try owner.pollPhaseReceiptV1() != null) {}
    switch (owner.endChunkRecordingV1()) {
        .not_started => |err| return err,
        .started => |result| try result.engine_result,
    }
    var sink: Sink = .{};
    var done = false;
    for (0..1024) |_| {
        const progress = try exporter.?.writeStep(sink.sink(), 127);
        if (progress == .terminal_accepted) {
            done = true;
            break;
        }
        try t.expect(progress == .progress or progress == .frame_accepted);
    }
    try t.expect(done);
    const proof = try capture.finish(&exporter.?);
    try t.expectEqual(@as(u64, 32), proof.audio_frames);
    try t.expectEqual(@as(u64, 1), proof.render_calls);
    try t.expectEqualDeep(expected_digest, proof.pcm_digest);
    try t.expectEqual(initial_reads, files.reads); // No Worker-decoded substitute.
}
