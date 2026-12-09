//! Private R7 observation boundary over the actual retained-bank V1 Provider.
//! Place beside controlled_wire_values.zig when integrating the dispatcher.
//! The sink never supplies engine results. This module owns no native lifetime.
const std = @import("std");
const source = @import("sme-author-preview-v1").source;
const music = @import("sme-author-preview-v1").music;
const values = @import("controlled_wire_values.zig");
const L = values.Lifecycle;
pub const codec = values.codec;
pub const Provider = source.Provider;
pub const Native = music.MusicSourceProviderV1;
pub const token_capacity = 48;

pub const ResultTag = enum(u8) { success = 1, failure = 2 };
pub const OpenResult = union(ResultTag) { success: L.SourceOpened, failure: L.SourceError };
pub const VoidResult = union(ResultTag) { success: void, failure: L.SourceError };
pub const ReadEntry = struct { token: u64, offset: u64, requested_bytes: u64 };
pub const CloseEntry = struct { token: u64 };
pub const EventTag = enum(u8) {
    open_entry = 1,
    open_result = 2,
    read_entry = 3,
    read_result = 4,
    close_entry = 5,
    close_result = 6,
};
pub const Event = union(EventTag) {
    open_entry: L.SourceRequest,
    open_result: OpenResult,
    read_entry: ReadEntry,
    read_result: VoidResult,
    close_entry: CloseEntry,
    close_result: VoidResult,
};
pub const max_event_bytes = codec.maxSize(Event);
pub const Sink = struct {
    context: *anyopaque,
    /// Synchronous, bounded, nonallocating, nonblocking and nonreentrant.
    /// False poisons proof only. Keep this exact binding through real join.
    emit: *const fn (*anyopaque, Event) bool,
};

fn sameNative(a: Native, b: Native) bool {
    return a.context == b.context and a.open == b.open and a.read_at == b.read_at and a.close == b.close;
}

pub const ProofFailure = enum {
    sink_rejected,
    wrapper_moved,
    callback_reentered,
    native_provider_changed,
    immutable_bank_changed,
    invalid_open_binding,
    missing_live_binding,
    invalid_read_range,
    read_bytes_mismatch,
};
const State = enum { never_opened, live, closed };
const Binding = struct {
    state: State = .never_opened,
    authenticated: bool = false,
    request: L.SourceRequest = undefined,
    opened: L.SourceOpened = undefined,
    sound_index: u32 = 0,
};
const Resource = struct {
    sound_index: u32,
    sound_id: u64,
    encoded_hash: [32]u8,
    blob_offset: u64,
    encoded_bytes: u64,
};
const Bank = @FieldType(Provider, "loaded");
const Metadata = @FieldType(Bank, "metadata");
const Tables = @FieldType(Bank, "tables");
const Sounds = @FieldType(Tables, "sounds");

pub const Wrapper = struct {
    address: ?*Wrapper = null,
    retained: *Provider = undefined,
    delegate: Native = undefined,
    sink: Sink = undefined,
    fault: source.Fault = .{},
    bank_hash: [32]u8 = undefined,
    metadata: Metadata = undefined,
    blob: []const u8 = &.{},
    sounds: Sounds = &.{},
    resources: [token_capacity]Resource = undefined,
    stream_count: usize = 0,
    bindings: [token_capacity]Binding = @splat(.{}),
    first_failure: ?ProofFailure = null,
    in_callback: bool = false,
    in_sink: bool = false,

    /// Initialize only in final pinned storage, before joined registration.
    /// Fault admission belongs to the dispatcher. Retain the actual fault value.
    pub fn init(self: *Wrapper, retained: *Provider, sink: Sink) !void {
        if (self.address != null) return error.InvalidState;
        if (!std.meta.eql(retained.counts, source.Counts{}) or retained.first_error != null or
            retained.stream_count > token_capacity or
            !std.mem.allEqual(bool, &retained.open_tokens, false) or
            !std.mem.allEqual(bool, &retained.ever_opened, false)) return error.SourceNotPristine;
        // Validate the real Provider.create streaming inventory without opening
        // anything. Fixed snapshots authenticate ranges; they contain no audio.
        var resources: [token_capacity]Resource = undefined;
        var count: usize = 0;
        for (retained.loaded.tables.sounds, 0..) |sound, index| {
            if (sound.storage != .streaming) continue;
            if (count >= retained.stream_count or retained.sounds[count] != index or
                sound.blob_offset > retained.loaded.tables.blob.len or
                sound.blob_length > retained.loaded.tables.blob.len - sound.blob_offset)
                return error.InvalidSourceInventory;
            resources[count] = .{
                .sound_index = retained.sounds[count],
                .sound_id = sound.key.id,
                .encoded_hash = sound.audio_hash,
                .blob_offset = sound.blob_offset,
                .encoded_bytes = sound.blob_length,
            };
            count += 1;
        }
        if (count != retained.stream_count) return error.InvalidSourceInventory;
        self.* = .{
            .address = self,
            .retained = retained,
            .delegate = retained.provider(),
            .sink = sink,
            .fault = retained.fault,
            .bank_hash = retained.loaded.content_hash,
            .metadata = retained.loaded.metadata,
            .blob = retained.loaded.tables.blob,
            .sounds = retained.loaded.tables.sounds,
            .resources = resources,
            .stream_count = count,
        };
    }

    /// Pass this identical context/function table to registration AND load.
    pub fn provider(self: *Wrapper) Native {
        if (self.address != self) self.fail(.wrapper_moved);
        return .{ .context = self, .open = open, .read_at = read, .close = close };
    }

    /// Local-only observation, safe after real Provider destruction. Reading
    /// during a callback requires the same serial custody as the dispatcher.
    pub fn proofFailure(self: *const Wrapper) ?ProofFailure {
        return self.first_failure;
    }

    pub fn liveBindings(self: *const Wrapper) usize {
        var count: usize = 0;
        for (self.bindings) |binding| if (binding.state == .live) {
            count += 1;
        };
        return count;
    }

    fn fail(self: *Wrapper, failure: ProofFailure) void {
        if (self.first_failure == null) self.first_failure = failure;
    }

    fn checkCustody(self: *Wrapper) void {
        if (self.address != self) self.fail(.wrapper_moved);
        if (!sameNative(self.retained.provider(), self.delegate) or
            !std.meta.eql(self.retained.fault, self.fault) or self.retained.stream_count != self.stream_count)
            self.fail(.native_provider_changed);
        const loaded = &self.retained.loaded;
        if (!std.mem.eql(u8, &loaded.content_hash, &self.bank_hash) or
            !std.meta.eql(loaded.metadata, self.metadata) or
            loaded.tables.blob.ptr != self.blob.ptr or loaded.tables.blob.len != self.blob.len or
            loaded.tables.sounds.ptr != self.sounds.ptr or loaded.tables.sounds.len != self.sounds.len)
        {
            self.fail(.immutable_bank_changed);
            return;
        }
        for (self.resources[0..self.stream_count], 0..) |resource, index| {
            if (self.retained.sounds[index] != resource.sound_index) {
                self.fail(.native_provider_changed);
                continue;
            }
            const sound = self.sounds[resource.sound_index];
            if (sound.storage != .streaming or sound.key.id != resource.sound_id or
                sound.blob_offset != resource.blob_offset or sound.blob_length != resource.encoded_bytes or
                !std.mem.eql(u8, &sound.audio_hash, &resource.encoded_hash)) self.fail(.immutable_bank_changed);
        }
    }

    fn beginCallback(self: *Wrapper) bool {
        const outermost = !self.in_callback;
        if (!outermost) self.fail(.callback_reentered);
        self.in_callback = true;
        self.checkCustody();
        return outermost;
    }

    fn endCallback(self: *Wrapper, outermost: bool) void {
        if (outermost) self.in_callback = false;
    }

    fn emit(self: *Wrapper, event: Event) void {
        // A broken observer must not recurse forever or suppress native close.
        // Ordinary poison does not detach or suppress the observer.
        if (self.in_sink) {
            self.fail(.callback_reentered);
            return;
        }
        self.in_sink = true;
        defer self.in_sink = false;
        if (!self.sink.emit(self.sink.context, event)) self.fail(.sink_rejected);
    }

    fn tokenIndex(self: *Wrapper, token: u64) ?usize {
        if (token == 0 or token > self.stream_count) return null;
        return @intCast(token - 1);
    }

    fn bindOpened(self: *Wrapper, request: Native.Request, opened: Native.Opened) void {
        const index = self.tokenIndex(opened.token) orelse {
            self.fail(.invalid_open_binding);
            return;
        };
        const binding = &self.bindings[index];
        if (binding.state != .never_opened) {
            self.fail(.invalid_open_binding);
            return;
        }
        const resource = self.resources[index];
        // Commit actual successful token custody before any fallible observer.
        binding.* = .{
            .state = .live,
            .request = L.SourceRequest.fromPublic(request),
            .opened = L.SourceOpened.fromPublic(opened),
            .sound_index = resource.sound_index,
        };
        if (!std.mem.eql(u8, &request.bank_hash, &self.bank_hash) or request.asset_generation != self.metadata.generation or
            request.sound_id != resource.sound_id or !std.mem.eql(u8, &request.encoded_hash, &resource.encoded_hash) or
            request.encoded_bytes != resource.encoded_bytes or opened.encoded_bytes != resource.encoded_bytes)
        {
            self.fail(.invalid_open_binding);
            return;
        }
        binding.authenticated = true;
    }

    fn verifyRead(self: *Wrapper, token: u64, offset: u64, destination: []const u8) void {
        const index = self.tokenIndex(token) orelse {
            self.fail(.missing_live_binding);
            return;
        };
        const binding = &self.bindings[index];
        const resource = self.resources[index];
        if (binding.state != .live or !binding.authenticated or binding.opened.token != token or
            binding.opened.encoded_bytes != resource.encoded_bytes or binding.sound_index != resource.sound_index or
            binding.request.encoded_bytes != resource.encoded_bytes or binding.request.sound_id != resource.sound_id or
            binding.request.asset_generation != self.metadata.generation or
            !std.mem.eql(u8, &binding.request.bank_hash, &self.bank_hash) or
            !std.mem.eql(u8, &binding.request.encoded_hash, &resource.encoded_hash))
        {
            self.fail(.missing_live_binding);
            return;
        }
        const length: u64 = @intCast(destination.len);
        if (offset > resource.encoded_bytes or length > resource.encoded_bytes - offset) {
            self.fail(.invalid_read_range);
            return;
        }
        const start = std.math.add(u64, resource.blob_offset, offset) catch {
            self.fail(.invalid_read_range);
            return;
        };
        if (start > self.blob.len or length > self.blob.len - start) {
            self.fail(.invalid_read_range);
            return;
        }
        const expected = self.blob[@intCast(start)..][0..destination.len];
        if (!std.mem.eql(u8, destination, expected)) self.fail(.read_bytes_mismatch);
    }

    fn closed(self: *Wrapper, token: u64) void {
        const index = self.tokenIndex(token) orelse {
            self.fail(.missing_live_binding);
            return;
        };
        if (self.bindings[index].state != .live) {
            self.fail(.missing_live_binding);
            return;
        }
        self.bindings[index].state = .closed;
    }

    fn from(raw: *anyopaque) *Wrapper {
        return @ptrCast(@alignCast(raw));
    }

    fn open(raw: *anyopaque, request: Native.Request) Native.Error!Native.Opened {
        const self = from(raw);
        const outermost = self.beginCallback();
        defer self.endCallback(outermost);
        self.emit(.{ .open_entry = L.SourceRequest.fromPublic(request) });
        self.checkCustody();
        const result = self.delegate.open(self.delegate.context, request);
        self.checkCustody();
        const observation: OpenResult = if (result) |opened| success: {
            self.bindOpened(request, opened);
            break :success .{ .success = L.SourceOpened.fromPublic(opened) };
        } else |err| .{ .failure = L.SourceError.fromPublic(err) };
        self.emit(.{ .open_result = observation });
        self.checkCustody();
        return result;
    }

    fn read(raw: *anyopaque, token: u64, offset: u64, destination: []u8) Native.Error!void {
        const self = from(raw);
        const outermost = self.beginCallback();
        defer self.endCallback(outermost);
        self.emit(.{ .read_entry = .{ .token = token, .offset = offset, .requested_bytes = @intCast(destination.len) } });
        self.checkCustody();
        const result = self.delegate.read_at(self.delegate.context, token, offset, destination);
        self.checkCustody();
        const observation: VoidResult = if (result) |_| success: {
            // V1 returns void, not a short count. Only actual success proves the
            // full destination range; failed-buffer contents are never read.
            self.verifyRead(token, offset, destination);
            break :success .success;
        } else |err| .{ .failure = L.SourceError.fromPublic(err) };
        self.emit(.{ .read_result = observation });
        self.checkCustody();
        return result;
    }

    fn close(raw: *anyopaque, token: u64) Native.Error!void {
        const self = from(raw);
        const outermost = self.beginCallback();
        defer self.endCallback(outermost);
        self.emit(.{ .close_entry = .{ .token = token } });
        self.checkCustody();
        const result = self.delegate.close(self.delegate.context, token);
        self.checkCustody();
        const observation: VoidResult = if (result) |_| success: {
            self.closed(token);
            break :success .success;
        } else |err| .{ .failure = L.SourceError.fromPublic(err) };
        self.emit(.{ .close_result = observation });
        self.checkCustody();
        return result;
    }
};

pub const native_binding_storage_bytes = @sizeOf([token_capacity]Binding);
pub const native_resource_storage_bytes = @sizeOf([token_capacity]Resource);
pub const native_wrapper_bytes = @sizeOf(Wrapper);

fn assertExactFields(comptime Actual: type, comptime Expected: type) void {
    const actual = std.meta.fields(Actual);
    const expected = std.meta.fields(Expected);
    if (actual.len != expected.len) @compileError("source native field count changed: " ++ @typeName(Actual));
    for (actual, expected) |field, wanted| {
        if (!std.mem.eql(u8, field.name, wanted.name) or field.type != wanted.type)
            @compileError("source native field/type changed: " ++ @typeName(Actual));
    }
}

comptime {
    @setEvalBranchQuota(50_000);
    if (source.max_sources != token_capacity or @bitSizeOf(usize) > 64)
        @compileError("retained source capacity or native length width changed");
    if (Native.Error != error{ SourceUnavailable, SourceReadFailed, SourceCloseFailed, InvalidSource })
        @compileError("retained source native errors changed");
    assertExactFields(Native.Request, L.SourceRequest);
    assertExactFields(Native.Opened, L.SourceOpened);
    assertExactFields(Native, struct {
        context: *anyopaque,
        open: *const fn (*anyopaque, Native.Request) Native.Error!Native.Opened,
        read_at: *const fn (*anyopaque, u64, u64, []u8) Native.Error!void,
        close: *const fn (*anyopaque, u64) Native.Error!void,
    });
    assertExactFields(source.Fault, struct { fail_open_call: ?usize, fail_read_call: ?usize, fail_close_call: ?usize, fail_close: bool });
    assertExactFields(source.Counts, struct { open_attempts: usize, read_attempts: usize, close_attempts: usize, opened: usize, closed: usize, live: usize });
    if (codec.maxSize(L.SourceRequest) != 88 or codec.maxSize(OpenResult) != 17 or
        codec.maxSize(ReadEntry) != 24 or codec.maxSize(VoidResult) != 2 or
        codec.maxSize(CloseEntry) != 8 or max_event_bytes != 89)
        @compileError("retained source typed observation size changed");
}

const TestSink = struct {
    events: [256]Event = undefined,
    count: usize = 0,
    reject_at: ?usize = null,
    overflow: bool = false,

    fn sink(self: *TestSink) Sink {
        return .{ .context = self, .emit = emit };
    }
    fn emit(raw: *anyopaque, event: Event) bool {
        const self: *TestSink = @ptrCast(@alignCast(raw));
        if (self.count == self.events.len) {
            self.overflow = true;
            return false;
        }
        self.events[self.count] = event;
        self.count += 1;
        return self.reject_at != self.count;
    }
};

fn testRequest(retained: *const Provider, index: usize) Native.Request {
    const sound = retained.loaded.tables.sounds[retained.sounds[index]];
    return .{
        .bank_hash = retained.loaded.content_hash,
        .asset_generation = retained.loaded.metadata.generation,
        .sound_id = sound.key.id,
        .encoded_hash = sound.audio_hash,
        .encoded_bytes = sound.blob_length,
    };
}

test "controlled source event bounds preserve success and all exact errors" {
    const t = std.testing;
    var bytes: [max_event_bytes]u8 = undefined;
    const request: L.SourceRequest = .{ .bank_hash = @splat(1), .asset_generation = 2, .sound_id = 3, .encoded_hash = @splat(4), .encoded_bytes = 5 };
    const examples = [_]Event{
        .{ .open_entry = request },
        .{ .open_result = .{ .success = .{ .token = 6, .encoded_bytes = 7 } } },
        .{ .read_entry = .{ .token = 8, .offset = 9, .requested_bytes = 10 } },
        .{ .read_result = .success },
        .{ .close_entry = .{ .token = 11 } },
        .{ .close_result = .success },
    };
    for (examples, [_]usize{ 89, 18, 25, 2, 9, 2 }) |event, size| {
        var encoder: codec.Encoder = .{ .bytes = &bytes };
        try encoder.put(event);
        try t.expectEqual(size, encoder.offset);
        var decoder: codec.Decoder = .{ .bytes = bytes[0..encoder.offset] };
        try t.expectEqualDeep(event, try decoder.get(Event));
        try decoder.finish();
    }
    inline for (.{ error.SourceUnavailable, error.SourceReadFailed, error.SourceCloseFailed, error.InvalidSource }, 1..) |err, code| {
        const failure = L.SourceError.fromPublic(err);
        for ([_]Event{
            .{ .open_result = .{ .failure = failure } },
            .{ .read_result = .{ .failure = failure } },
            .{ .close_result = .{ .failure = failure } },
        }) |event| {
            var encoder: codec.Encoder = .{ .bytes = &bytes };
            try encoder.put(event);
            try t.expectEqual(@as(usize, 3), encoder.offset);
            try t.expectEqual(@as(u8, 2), bytes[1]);
            try t.expectEqual(@as(u8, code), bytes[2]);
            var decoder: codec.Decoder = .{ .bytes = bytes[0..encoder.offset] };
            try t.expectEqualDeep(event, try decoder.get(Event));
            try decoder.finish();
        }
    }
    var unknown_event: codec.Decoder = .{ .bytes = &.{0} };
    try t.expectError(error.InvalidEnum, unknown_event.get(Event));
    var unknown_result: codec.Decoder = .{ .bytes = &.{ 4, 0 } };
    try t.expectError(error.InvalidEnum, unknown_result.get(Event));
    var unknown_error: codec.Decoder = .{ .bytes = &.{ 4, 2, 5 } };
    try t.expectError(error.InvalidEnum, unknown_error.get(Event));
    var no_opened: codec.Decoder = .{ .bytes = &.{ 2, 1 } };
    try t.expectError(error.Truncated, no_opened.get(Event));
    var trailing: codec.Decoder = .{ .bytes = &.{ 4, 1, 0 } };
    _ = try trailing.get(Event);
    try t.expectError(error.TrailingBytes, trailing.finish());
}

test "controlled actual source callbacks cover all resources and poison never replaces native results" {
    const t = std.testing;
    const fixture = @import("sme-stream-reload-fixture");
    const bytes = try fixture.build(.a);
    defer t.allocator.free(bytes);
    {
        const retained = try Provider.create(t.allocator, bytes, .{});
        var alive = true;
        defer if (alive) retained.destroy() catch @panic("source unit retained native token");
        var sink: TestSink = .{};
        var wrapper: Wrapper = .{};
        try wrapper.init(retained, sink.sink());
        const callbacks = wrapper.provider();
        try t.expect(sameNative(callbacks, wrapper.provider()));
        try t.expectEqual(@as(usize, fixture.resource_count), retained.stream_count);
        try t.expect(retained.stream_count > fixture.stem_count);
        for (0..retained.stream_count) |index| {
            const request = testRequest(retained, index);
            const opened = try callbacks.open(callbacks.context, request);
            var destination: [17]u8 = undefined;
            try callbacks.read_at(callbacks.context, opened.token, 1, &destination);
            try callbacks.close(callbacks.context, opened.token);
            const offset = index * 6;
            try t.expectEqualDeep(L.SourceRequest.fromPublic(request), sink.events[offset].open_entry);
            try t.expectEqualDeep(L.SourceOpened.fromPublic(opened), sink.events[offset + 1].open_result.success);
            try t.expectEqualDeep(ReadEntry{ .token = opened.token, .offset = 1, .requested_bytes = 17 }, sink.events[offset + 2].read_entry);
            try t.expect(sink.events[offset + 3].read_result == .success);
            try t.expectEqual(opened.token, sink.events[offset + 4].close_entry.token);
            try t.expect(sink.events[offset + 5].close_result == .success);
        }
        const count = retained.stream_count;
        try t.expectEqualDeep(source.Counts{ .open_attempts = count, .read_attempts = count, .close_attempts = count, .opened = count, .closed = count, .live = 0 }, retained.counts);
        try t.expectEqual(count * 6, sink.count);
        try t.expect(!sink.overflow and wrapper.proofFailure() == null);
        try t.expectEqual(@as(usize, 0), wrapper.liveBindings());
        try retained.destroy();
        alive = false;
        // No native Provider getter after its real free.
        try t.expect(wrapper.proofFailure() == null and wrapper.liveBindings() == 0);
    }
    {
        const retained = try Provider.create(t.allocator, bytes, .{ .fail_open_call = 1, .fail_read_call = 1, .fail_close_call = 1 });
        defer retained.destroy() catch @panic("source error unit retained native token");
        var sink: TestSink = .{ .reject_at = 1 };
        var wrapper: Wrapper = .{};
        try wrapper.init(retained, sink.sink());
        const callbacks = wrapper.provider();
        const request = testRequest(retained, 0);
        try t.expectError(error.SourceUnavailable, callbacks.open(callbacks.context, request));
        try t.expectEqual(ProofFailure.sink_rejected, wrapper.proofFailure().?);
        try t.expectEqual(L.SourceError.unavailable, sink.events[1].open_result.failure);
        const opened = try callbacks.open(callbacks.context, request);
        var destination: [17]u8 = @splat(0xab);
        try t.expectError(error.InvalidSource, callbacks.read_at(callbacks.context, 0, 0, &destination));
        try t.expectError(error.SourceReadFailed, callbacks.read_at(callbacks.context, opened.token, 0, &destination));
        // Failed native read contents carry no observation or proof claim.
        try callbacks.read_at(callbacks.context, opened.token, 0, &destination);
        var empty: [0]u8 = .{};
        try callbacks.read_at(callbacks.context, opened.token, opened.encoded_bytes, &empty);
        try t.expectError(error.SourceCloseFailed, callbacks.close(callbacks.context, opened.token));
        try t.expectEqual(@as(usize, 1), wrapper.liveBindings());
        try t.expectEqual(@as(usize, 1), retained.counts.live);
        // Failed close leaves the same native source genuinely readable.
        try callbacks.read_at(callbacks.context, opened.token, 1, &destination);
        try callbacks.close(callbacks.context, opened.token);
        try t.expectError(error.InvalidSource, callbacks.close(callbacks.context, opened.token));
        try t.expectEqualDeep(source.Counts{ .open_attempts = 2, .read_attempts = 4, .close_attempts = 2, .opened = 1, .closed = 1, .live = 0 }, retained.counts);
        try t.expectEqual(@as(usize, 20), sink.count);
        try t.expectEqual(L.SourceError.invalid_source, sink.events[5].read_result.failure);
        try t.expectEqual(L.SourceError.read_failed, sink.events[7].read_result.failure);
        try t.expectEqual(L.SourceError.close_failed, sink.events[13].close_result.failure);
        try t.expectEqual(L.SourceError.invalid_source, sink.events[19].close_result.failure);
        try t.expectEqual(error.SourceUnavailable, retained.first_error.?);
        try t.expectEqual(ProofFailure.sink_rejected, wrapper.proofFailure().?);
        try t.expect(wrapper.liveBindings() == 0 and !sink.overflow);
    }
    {
        const retained = try Provider.create(t.allocator, bytes, .{});
        defer retained.destroy() catch @panic("source provenance unit retained native token");
        var sink: TestSink = .{};
        var wrapper: Wrapper = .{};
        try wrapper.init(retained, sink.sink());
        const callbacks = wrapper.provider();
        const request = testRequest(retained, 0);
        const opened = try callbacks.open(callbacks.context, request);
        var destination: [17]u8 = undefined;
        try callbacks.read_at(callbacks.context, opened.token, 0, &destination);
        try t.expect(wrapper.proofFailure() == null);
        destination[0] ^= 1;
        // Helper-level negative: this is NOT a fabricated native read result.
        wrapper.verifyRead(opened.token, 0, &destination);
        try t.expectEqual(ProofFailure.read_bytes_mismatch, wrapper.proofFailure().?);
        wrapper.verifyRead(opened.token, std.math.maxInt(u64), &destination);
        try t.expectEqual(ProofFailure.read_bytes_mismatch, wrapper.proofFailure().?);
        try callbacks.close(callbacks.context, opened.token);
        try t.expect(wrapper.liveBindings() == 0 and retained.counts.live == 0);
        var another: Wrapper = .{};
        try t.expectError(error.SourceNotPristine, another.init(retained, sink.sink()));
        try t.expectEqualDeep(source.Counts{ .open_attempts = 1, .read_attempts = 1, .close_attempts = 1, .opened = 1, .closed = 1, .live = 0 }, retained.counts);
    }
}
