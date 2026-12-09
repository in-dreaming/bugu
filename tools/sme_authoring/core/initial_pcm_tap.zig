//! One callback producer, one Control consumer. Storage must remain pinned through
//! successful Route.close. Overflow poisons the stream; it never blocks Render.
const std = @import("std");
const audio = @import("bugu_audio");
pub const Tap = struct {
    pub const frames = 256;
    pub const Block = [frames * 2]f32;
    pub const capacity = 64;
    slots: [capacity]Block = undefined,
    written: std.atomic.Value(u64) = .init(0),
    read: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    next_frame: u64 = 0,
    pub fn pop(self: *Tap, out: *Block) bool {
        const r = self.read.load(.monotonic);
        if (r == self.written.load(.acquire)) return false;
        out.* = self.slots[r % capacity];
        self.read.store(r + 1, .release);
        return true;
    }
    pub fn sink(self: *Tap) audio.device.SemanticAudioSink {
        return .{ .context = self, .call = observe };
    }
    fn observe(raw: *anyopaque, event: audio.device.SemanticAudioEvent) void {
        const self: *Tap = @ptrCast(@alignCast(raw));
        switch (event) {
            .pcm => |pcm| {
                if (pcm.disposition != .submitted) return;
                if (self.failed.load(.monotonic)) return;
                if (pcm.first_frame == null or pcm.first_frame.? != self.next_frame or pcm.device_epoch != 1 or pcm.channels != 2 or pcm.samples.len != frames * 2) {
                    self.failed.store(true, .release);
                    return;
                }
                const w = self.written.load(.monotonic);
                if (w - self.read.load(.acquire) == capacity) {
                    self.failed.store(true, .release);
                    return;
                }
                for (pcm.samples) |sample| if (!std.math.isFinite(sample)) {
                    self.failed.store(true, .release);
                    return;
                };
                @memcpy(&self.slots[w % capacity], pcm.samples);
                self.next_frame += frames;
                self.written.store(w + 1, .release);
            },
            .callback_return => |ret| if (ret.kind != .completed) {
                self.failed.store(true, .release);
            },
            else => {},
        }
    }
};
