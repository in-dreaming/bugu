//! Same-build SERIAL input envelope and private copies, not authentication.
//! Fixed admission caps bound I/O and memory; no source handle escapes own().
const std = @import("std");
const serial = @import("semantic_serial_adapter.zig");
const trace = @import("bugu_audio").music.trace;
const t = std.testing;
const Sha256 = std.crypto.hash.sha2.Sha256;
pub const required_names: [8][]const u8 = .{
    "compiled-bank-v1.bin",
    "serial-operation-journal-v0.bin",
    "raw-worker-clock-input-v0.bin",
    "actual-operation-results-v0.jsonl",
    "actual-input-rows-v2.bin",
    "expected-canonical-schedule-rows-v2.bin",
    "expected-pcm-f32le-v1.bin",
    "canonical-maintenance-results-v1.jsonl",
};
const seal_name = "required-input-seal-v1.bin";
const magic = "SMESEALINPUTv001".*;
const terminal_magic = "SME-END1".*;
const Fingerprint = struct { bytes: u64, sha256: [32]u8 };
const Header = struct {
    magic: [16]u8,
    version: u16,
    macro_version: u16,
    recipe_target: u64,
    max_operations: u64,
    build_identity: [32]u8,
    files: [required_names.len]Fingerprint,
};
const Terminal = struct { magic: [8]u8, files: u8 };
fn cap(index: usize) u64 {
    return if (index == 0) 256 * 1024 * 1024 else 64 * 1024 * 1024;
}

const Reader = struct {
    file: std.Io.File,
    offset: u64 = 0,
    fn open(dir: std.Io.Dir, name: []const u8) !Reader {
        // Directories are exclusively owned and non-hostile for this operation.
        // Check without following links before open, which could block on a FIFO.
        // This is a liveness check, not protection against path replacement races.
        const stat = try dir.statFile(t.io, name, .{ .follow_symlinks = false });
        if (stat.kind != .file) return error.RequiredInputNotRegular;
        return .{ .file = try dir.openFile(t.io, name, .{}) };
    }
    fn close(self: *Reader) void {
        self.file.close(t.io);
    }
    fn read(raw: *anyopaque, out: []u8) !usize {
        const self: *Reader = @ptrCast(@alignCast(raw));
        const count = try self.file.readPositionalAll(t.io, out, self.offset);
        self.offset += count;
        return count;
    }
    fn source(self: *Reader) serial.Source {
        return .{ .context = self, .read = read };
    }
    fn size(self: *Reader, limit: u64) !u64 {
        const stat = try self.file.stat(t.io);
        if (stat.kind != .file) return error.RequiredInputNotRegular;
        if (stat.size > limit) return error.RequiredInputTooLarge;
        return stat.size;
    }
    fn exact(self: *Reader, out: []u8) !void {
        if (try read(self, out) != out.len) return error.TruncatedRequiredInput;
    }
    fn eof(self: *Reader) !void {
        var byte: [1]u8 = undefined;
        if (try read(self, &byte) != 0) return error.ExtraRequiredInputBytes;
    }
};
fn sinkWrite(raw: *anyopaque, bytes: []const u8) !usize {
    const file: *std.Io.File = @ptrCast(@alignCast(raw));
    try file.writeStreamingAll(t.io, bytes);
    return bytes.len;
}
fn fingerprint(reader: *Reader, length: u64, destination: ?std.Io.File) !Fingerprint {
    var scratch: [32 * 1024]u8 = undefined;
    var remaining = length;
    var hash = Sha256.init(.{});
    while (remaining != 0) {
        const count: usize = @intCast(@min(remaining, scratch.len));
        const bytes = scratch[0..count];
        try reader.exact(bytes);
        hash.update(bytes);
        if (destination) |file| try file.writeStreamingAll(t.io, bytes);
        remaining -= count;
    }
    try reader.eof();
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return .{ .bytes = length, .sha256 = digest };
}
fn validateContract(contract: serial.MacroContract) !void {
    serial.validateContract(contract) catch return error.InputSealContractMismatch;
}
/// Independently reads persisted capture files; no producer hash is trusted.
pub fn seal(dir: std.Io.Dir, build_identity: [32]u8, contract: serial.MacroContract) !void {
    try validateContract(contract);
    var header: Header = .{ .magic = magic, .version = contract.schema_version, .macro_version = contract.macro_version, .recipe_target = contract.target_frames, .max_operations = contract.operation_limit, .build_identity = build_identity, .files = undefined };
    for (required_names, 0..) |name, index| {
        var reader = try Reader.open(dir, name);
        defer reader.close();
        header.files[index] = try fingerprint(&reader, try reader.size(cap(index)), null);
    }
    var file = try dir.createFile(t.io, seal_name, .{ .exclusive = true });
    defer file.close(t.io);
    const sink: serial.Sink = .{ .context = &file, .write = sinkWrite };
    try serial.writeRow(sink, header);
    try serial.writeRow(sink, Terminal{ .magic = terminal_magic, .files = required_names.len });
}
fn readSeal(dir: std.Io.Dir, build_identity: [32]u8, contract: serial.MacroContract) !Header {
    try validateContract(contract);
    var reader = try Reader.open(dir, seal_name);
    defer reader.close();
    _ = try reader.size(2 * (serial.max_row_bytes + 2));
    var scratch: [serial.max_row_bytes]u8 = undefined;
    const header = try serial.readRow(Header, reader.source(), &scratch) orelse return error.MissingInputSeal;
    if (!std.mem.eql(u8, &header.magic, &magic) or header.version != contract.schema_version or header.macro_version != contract.macro_version or header.recipe_target != contract.target_frames or header.max_operations != contract.operation_limit or !std.mem.eql(u8, &header.build_identity, &build_identity)) return error.InputSealContractMismatch;
    for (header.files, 0..) |file, index| if (file.bytes > cap(index)) return error.RequiredInputTooLarge;
    const terminal = try serial.readRow(Terminal, reader.source(), &scratch) orelse return error.MissingInputSealTerminal;
    if (!std.mem.eql(u8, &terminal.magic, &terminal_magic) or terminal.files != required_names.len) return error.InputSealTerminalMismatch;
    try reader.eof();
    return header;
}
/// Returns only after exclusive destination writers are closed and all private
/// copies pass length, hash and format checks. Failure leaves an incomplete dir.
pub fn own(source: std.Io.Dir, private: std.Io.Dir, build_identity: [32]u8, contract: serial.MacroContract) !void {
    const header = try readSeal(source, build_identity, contract);
    for (required_names, header.files, 0..) |name, expected, index| {
        var reader = try Reader.open(source, name);
        defer reader.close();
        if (try reader.size(cap(index)) != expected.bytes) return error.RequiredInputLengthMismatch;
        const destination = try private.createFile(t.io, name, .{ .exclusive = true });
        const actual = copied: {
            defer destination.close(t.io);
            break :copied try fingerprint(&reader, expected.bytes, destination);
        };
        if (!std.meta.eql(actual, expected)) return error.RequiredInputHashMismatch;
        // Verify persisted private bytes independently after closing the writer.
        var persisted = try Reader.open(private, name);
        defer persisted.close();
        if (try persisted.size(cap(index)) != expected.bytes or !std.meta.eql(try fingerprint(&persisted, expected.bytes, null), expected)) return error.PrivateInputMismatch;
    }
    try validatePrivateJournalAndClocks(private, contract);
}
pub fn readBank(private: std.Io.Dir) ![]u8 {
    var reader = try Reader.open(private, required_names[0]);
    defer reader.close();
    const size = try reader.size(cap(0));
    const bytes = try t.allocator.alloc(u8, @intCast(size));
    errdefer t.allocator.free(bytes);
    try reader.exact(bytes);
    try reader.eof();
    return bytes;
}
fn validateRows(comptime T: type, private: std.Io.Dir, index: usize) !void {
    var reader = try Reader.open(private, required_names[index]);
    defer reader.close();
    _ = try reader.size(cap(index));
    var scratch: [serial.max_row_bytes]u8 = undefined;
    while (try serial.readRow(T, reader.source(), &scratch)) |_| {}
}
fn validateJson(private: std.Io.Dir, index: usize) !void {
    var reader = try Reader.open(private, required_names[index]);
    defer reader.close();
    var remaining = try reader.size(cap(index));
    var scratch: [32 * 1024]u8 = undefined;
    var row: [4096]u8 = undefined;
    var used: usize = 0;
    while (remaining != 0) {
        const count: usize = @intCast(@min(remaining, scratch.len));
        try reader.exact(scratch[0..count]);
        for (scratch[0..count]) |byte| {
            if (byte == '\n') {
                if (used == 0) return error.EmptyJsonRow;
                const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, row[0..used], .{});
                parsed.deinit();
                used = 0;
            } else {
                if (used == row.len) return error.JsonRowTooLarge;
                row[used] = byte;
                used += 1;
            }
        }
        remaining -= count;
    }
    if (used != 0) return error.UnterminatedJsonRow;
    try reader.eof();
}
fn validatePcm(private: std.Io.Dir) !void {
    var reader = try Reader.open(private, required_names[6]);
    defer reader.close();
    var remaining = try reader.size(cap(6));
    if (remaining % 8 != 0) return error.InvalidStereoPcmLength;
    var scratch: [32 * 1024]u8 = undefined;
    while (remaining != 0) {
        const count: usize = @intCast(@min(remaining, scratch.len));
        try reader.exact(scratch[0..count]);
        var offset: usize = 0;
        while (offset < count) : (offset += 4) {
            const value: f32 = @bitCast(std.mem.readInt(u32, scratch[offset..][0..4], .little));
            if (!std.math.isFinite(value)) return error.NonfinitePcm;
        }
        remaining -= count;
    }
    try reader.eof();
}
/// Structural forward preflight before any replay owner exists, including
/// canonical row codecs and bounded JSONL/PCM shapes. Clock pairing and job
/// applicability remain decisive checks in ClockReader during actual replay.
pub fn validatePrivateJournalAndClocks(private: std.Io.Dir, contract: serial.MacroContract) !void {
    try validateContract(contract);
    var journal_file = try Reader.open(private, required_names[1]);
    defer journal_file.close();
    _ = try journal_file.size(cap(1));
    var journal: serial.JournalReader = .{ .source = journal_file.source(), .contract = contract };
    var workers: u64 = 0;
    while (try journal.next()) |operation| if (operation.arguments == .worker or operation.arguments == .worker_render) {
        workers += 1;
    };
    var clock_file = try Reader.open(private, required_names[2]);
    defer clock_file.close();
    _ = try clock_file.size(cap(2));
    var scratch: [serial.max_row_bytes]u8 = undefined;
    var count: u64 = 0;
    var last_worker: u64 = 0;
    while (true) {
        const entry = try serial.readRow(serial.ClockEntry, clock_file.source(), &scratch) orelse return error.MissingClockTerminal;
        switch (entry) {
            .sample => |sample| {
                if (sample.worker_operation == 0 or sample.worker_operation > workers or sample.worker_operation < last_worker or count >= contract.operation_limit * 2) return error.ClockIdentity;
                last_worker = sample.worker_operation;
                count += 1;
            },
            .terminal => |expected| {
                if (expected != count) return error.ClockCount;
                try clock_file.eof();
                break;
            },
        }
    }
    try validateRows(trace.Input, private, 4);
    try validateRows(trace.ScheduleEntry, private, 5);
    try validateJson(private, 3);
    try validateJson(private, 7);
    try validatePcm(private);
}

// These fixtures exercise the private input envelope without constructing an
// engine or parsing a bank. All bytes and mutations are small and deterministic.
const test_build_identity: [32]u8 = @splat(0x5a);
const TestInputs = struct {
    temporary: t.TmpDir,
    source: std.Io.Dir,
    private: std.Io.Dir,
    contract: serial.MacroContract,

    fn init(contract: serial.MacroContract) !TestInputs {
        var temporary = t.tmpDir(.{});
        errdefer temporary.cleanup();
        try temporary.dir.createDir(t.io, "source", .default_dir);
        try temporary.dir.createDir(t.io, "private", .default_dir);
        const source = try temporary.dir.openDir(t.io, "source", .{});
        errdefer source.close(t.io);
        const private = try temporary.dir.openDir(t.io, "private", .{});
        errdefer private.close(t.io);
        for (required_names) |name| try source.writeFile(t.io, .{ .sub_path = name, .data = "" });
        try source.writeFile(t.io, .{ .sub_path = required_names[0], .data = "bank" });
        for ([_]usize{ 3, 7 }) |index| try source.writeFile(t.io, .{ .sub_path = required_names[index], .data = "{}\n" });
        {
            var file = try source.createFile(t.io, required_names[1], .{});
            defer file.close(t.io);
            var writer: serial.JournalWriter = .{ .sink = .{ .context = &file, .write = sinkWrite }, .contract = contract };
            try writer.finish();
        }
        {
            var file = try source.createFile(t.io, required_names[2], .{});
            defer file.close(t.io);
            try serial.writeRow(.{ .context = &file, .write = sinkWrite }, serial.ClockEntry{ .terminal = 0 });
        }
        try seal(source, test_build_identity, contract);
        return .{ .temporary = temporary, .source = source, .private = private, .contract = contract };
    }
    fn deinit(self: *TestInputs) void {
        self.private.close(t.io);
        self.source.close(t.io);
        self.temporary.cleanup();
    }
    fn replace(self: *TestInputs, index: usize, bytes: []const u8) !void {
        try self.source.writeFile(t.io, .{ .sub_path = required_names[index], .data = bytes });
    }
    // Recompute hashes after intentionally malformed bytes, so a negative test
    // reaches forward format validation rather than stopping at the hash gate.
    fn reseal(self: *TestInputs) !void {
        try self.source.deleteFile(t.io, seal_name);
        try seal(self.source, test_build_identity, self.contract);
    }
    fn expectRejected(self: *TestInputs) !void {
        own(self.source, self.private, test_build_identity, self.contract) catch return;
        return error.TestExpectedError;
    }
};
fn testWriteSeal(dir: std.Io.Dir, header: Header, terminal: ?Terminal, trailing: []const u8) !void {
    var file = try dir.createFile(t.io, seal_name, .{});
    defer file.close(t.io);
    const sink: serial.Sink = .{ .context = &file, .write = sinkWrite };
    try serial.writeRow(sink, header);
    if (terminal) |value| try serial.writeRow(sink, value);
    try file.writeStreamingAll(t.io, trailing);
}

test "serial private inputs own both admitted recipes before any engine exists" {
    for ([_]u64{ 16384, 480000 }) |target| {
        const contract = try serial.contractForTarget(target);
        var inputs = try TestInputs.init(contract);
        defer inputs.deinit();
        try own(inputs.source, inputs.private, test_build_identity, contract);
        const bytes = try readBank(inputs.private);
        defer t.allocator.free(bytes);
        try t.expectEqualStrings("bank", bytes);
        const header = try readSeal(inputs.source, test_build_identity, contract);
        try t.expectEqual(@as(u16, 2), header.version);
        try t.expectEqual(target, header.recipe_target);
        try t.expectEqual(contract.operation_limit, header.max_operations);
    }
}

test "serial private inputs reject seal build recipe schema macro and operation cap mismatches" {
    const contract = try serial.contractForTarget(16384);
    for (0..7) |case| {
        var inputs = try TestInputs.init(contract);
        defer inputs.deinit();
        var header = try readSeal(inputs.source, test_build_identity, contract);
        switch (case) {
            0 => header.magic[0] ^= 1,
            1 => header.build_identity[0] ^= 1,
            2 => header.recipe_target = 480000,
            3 => header.version = 1,
            4 => header.macro_version += 1,
            5 => header.max_operations += 1,
            6 => {
                const other = try serial.contractForTarget(480000);
                try t.expectError(error.InputSealContractMismatch, own(inputs.source, inputs.private, test_build_identity, other));
                continue;
            },
            else => unreachable,
        }
        try testWriteSeal(inputs.source, header, .{ .magic = terminal_magic, .files = required_names.len }, "");
        try t.expectError(error.InputSealContractMismatch, own(inputs.source, inputs.private, test_build_identity, contract));
    }
}

test "serial private inputs reject missing truncated corrupt and trailing seals" {
    for (0..6) |case| {
        var inputs = try TestInputs.init(try serial.contractForTarget(16384));
        defer inputs.deinit();
        const header = try readSeal(inputs.source, test_build_identity, inputs.contract);
        var terminal: Terminal = .{ .magic = terminal_magic, .files = required_names.len };
        switch (case) {
            0 => try inputs.source.deleteFile(t.io, seal_name),
            1 => try inputs.source.writeFile(t.io, .{ .sub_path = seal_name, .data = "\x01" }),
            2 => try testWriteSeal(inputs.source, header, null, ""),
            3 => {
                terminal.magic[0] ^= 1;
                try testWriteSeal(inputs.source, header, terminal, "");
            },
            4 => {
                terminal.files -= 1;
                try testWriteSeal(inputs.source, header, terminal, "");
            },
            5 => try testWriteSeal(inputs.source, header, terminal, "\xff"),
            else => unreachable,
        }
        try inputs.expectRejected();
    }
}

test "serial private inputs reject missing truncated and corrupt required files" {
    for (required_names, 0..) |name, index| {
        for (0..3) |case| {
            var inputs = try TestInputs.init(try serial.contractForTarget(16384));
            defer inputs.deinit();
            if (case == 0) {
                try inputs.source.deleteFile(t.io, name);
            } else {
                var bytes: [128]u8 = undefined;
                var reader = try Reader.open(inputs.source, name);
                const length: usize = @intCast(try reader.size(bytes.len));
                try reader.exact(bytes[0..length]);
                reader.close();
                if (length == 0) {
                    // Empty canonical/PCM streams have no truncatable byte;
                    // extending them must still fail the sealed length check.
                    try inputs.replace(index, "\xff");
                } else if (case == 1) {
                    try inputs.replace(index, bytes[0 .. length - 1]);
                } else {
                    bytes[0] ^= 1;
                    try inputs.replace(index, bytes[0..length]);
                }
            }
            try inputs.expectRejected();
        }
    }
}

test "serial private inputs reject changed compiled bank and oversized declarations" {
    for (0..3) |case| {
        var inputs = try TestInputs.init(try serial.contractForTarget(16384));
        defer inputs.deinit();
        if (case == 0) {
            try inputs.replace(0, "Bank");
            try t.expectError(error.RequiredInputHashMismatch, own(inputs.source, inputs.private, test_build_identity, inputs.contract));
        } else {
            const index: usize = if (case == 1) 0 else 1;
            var header = try readSeal(inputs.source, test_build_identity, inputs.contract);
            header.files[index].bytes = cap(index) + 1;
            try testWriteSeal(inputs.source, header, .{ .magic = terminal_magic, .files = required_names.len }, "");
            try t.expectError(error.RequiredInputTooLarge, own(inputs.source, inputs.private, test_build_identity, inputs.contract));
        }
    }
}

test "serial private inputs reject malformed journal headers terminals and trailing bytes" {
    for (0..6) |case| {
        var inputs = try TestInputs.init(try serial.contractForTarget(16384));
        defer inputs.deinit();
        {
            var file = try inputs.source.createFile(t.io, required_names[1], .{});
            defer file.close(t.io);
            const sink: serial.Sink = .{ .context = &file, .write = sinkWrite };
            if (case == 4) {
                try file.writeStreamingAll(t.io, "\x01");
            } else {
                if (case != 5) try serial.writeRow(sink, serial.JournalEntry{ .header = if (case == 3) try serial.contractForTarget(480000) else inputs.contract });
                if (case != 0) try serial.writeRow(sink, serial.JournalEntry{ .terminal = .{ .operations = if (case == 1) 1 else 0, .role_operations = @splat(0) } });
                if (case == 2) try file.writeStreamingAll(t.io, "\xff");
            }
        }
        try inputs.reseal();
        try inputs.expectRejected();
    }
}

test "serial private inputs reject missing malformed and trailing clock terminals" {
    for (0..4) |case| {
        var inputs = try TestInputs.init(try serial.contractForTarget(16384));
        defer inputs.deinit();
        {
            var file = try inputs.source.createFile(t.io, required_names[2], .{});
            defer file.close(t.io);
            const sink: serial.Sink = .{ .context = &file, .write = sinkWrite };
            switch (case) {
                0 => {},
                1 => try serial.writeRow(sink, serial.ClockEntry{ .terminal = 1 }),
                2 => {
                    try serial.writeRow(sink, serial.ClockEntry{ .terminal = 0 });
                    try file.writeStreamingAll(t.io, "\xff");
                },
                3 => try file.writeStreamingAll(t.io, "\xff\xff"),
                else => unreachable,
            }
        }
        try inputs.reseal();
        try inputs.expectRejected();
    }
}

test "serial private inputs reject malformed canonical JSON and PCM comparison channels" {
    const cases = [_]struct { index: usize, bytes: []const u8 }{
        .{ .index = 4, .bytes = "\x01" },
        .{ .index = 5, .bytes = "\x01" },
        .{ .index = 3, .bytes = "{}" },
        .{ .index = 7, .bytes = "\n" },
        .{ .index = 6, .bytes = "\x00" },
        .{ .index = 6, .bytes = "\x00\x00\xc0\x7f\x00\x00\x00\x00" },
    };
    for (cases) |case| {
        var inputs = try TestInputs.init(try serial.contractForTarget(16384));
        defer inputs.deinit();
        try inputs.replace(case.index, case.bytes);
        try inputs.reseal();
        try inputs.expectRejected();
    }
}

test "serial private inputs reject FIFO directory and symlink before opening" {
    if (@import("builtin").os.tag == .linux) {
        for ([_][:0]const u8{ "compiled-bank-v1.bin", "required-input-seal-v1.bin" }) |name| {
            for (0..3) |case| {
                var inputs = try TestInputs.init(try serial.contractForTarget(16384));
                defer inputs.deinit();
                try inputs.source.deleteFile(t.io, name);
                switch (case) {
                    0 => {
                        // No writer exists: opening this FIFO would block.
                        const rc = std.os.linux.mknodat(inputs.source.handle, name.ptr, std.posix.S.IFIFO | 0o600, 0);
                        try t.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
                    },
                    1 => try inputs.source.createDir(t.io, name, .default_dir),
                    2 => try inputs.source.symLink(t.io, required_names[3], name, .{}),
                    else => unreachable,
                }
                try t.expectError(error.RequiredInputNotRegular, own(inputs.source, inputs.private, test_build_identity, inputs.contract));
            }
        }
    }
}

test "paired private inputs count joint Worker role without admitting future clock ordinals" {
    for ([_]serial.MacroContract{ serial.pairedContract(), serial.pairedTransitionContract() }) |contract| {
        for (0..2) |case| {
            var inputs = try TestInputs.init(contract);
            defer inputs.deinit();
            {
                var file = try inputs.source.createFile(t.io, required_names[1], .{});
                defer file.close(t.io);
                var writer: serial.JournalWriter = .{ .sink = .{ .context = &file, .write = sinkWrite }, .contract = inputs.contract };
                try writer.append(.{ .sequence = 1, .role_operation = 1, .arguments = .{ .worker_render = .{ .frames = 32, .channels = 2, .worker_operation = 1 } }, .frame_before = 0, .frame_after = 32, .returned = 1, .error_code = 0 });
                try writer.finish();
            }
            {
                var file = try inputs.source.createFile(t.io, required_names[2], .{});
                defer file.close(t.io);
                const sink: serial.Sink = .{ .context = &file, .write = sinkWrite };
                for ([_]@import("sme-streaming").stream.WorkerClockStage{ .begin, .end }) |stage|
                    try serial.writeRow(sink, serial.ClockEntry{ .sample = .{ .worker_operation = if (case == 0) 1 else 2, .stage = stage, .job = 9, .value = 100, .available = true, .error_code = 0 } });
                try serial.writeRow(sink, serial.ClockEntry{ .terminal = 2 });
            }
            try inputs.reseal();
            if (case == 0) try own(inputs.source, inputs.private, test_build_identity, inputs.contract) else try t.expectError(error.ClockIdentity, own(inputs.source, inputs.private, test_build_identity, inputs.contract));
        }
    }
}
