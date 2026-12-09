//! Same-executable semantic CLI isolation. No replay protocol or engine authority.
//! Startup path/hash IO happens before GUI initialization; child IO, wait and
//! cancellation happen off the GUI thread. A cancel
//! request is NOT completion: destroy remains forbidden until actual worker join.
const std = @import("std");
const cli = @import("sme-live-history-cli");
pub const max_report_bytes = 4096;
pub const max_stderr_bytes = 8192;
pub const Mode = enum { record, replay };
pub const Verdict = enum { recorded, replayed, unsupported, admission_failed, failed };
pub const Cleanup = enum { joined_destroyed, unknown };
pub const Report = struct {
    schema_version: u16,
    executable_sha256: [32]u8,
    mode: Mode,
    admission: enum { joint_service_reads },
    pacing: enum { notified_v1 },
    wire_version: u16,
    verdict: Verdict,
    cleanup: Cleanup,
    // No failure detail is inferred from free-form stderr.
    failure: enum { none, unsupported, admission, execution },
};
pub const Expected = struct { mode: Mode, executable_sha256: [32]u8 };
const ParseSuccess = struct {
    recording_complete: ?bool = null,
    replay_verified: bool,
    admission: enum { joint_service_reads },
    pacing: enum { notified_v1 },
    wire_version: u16,
    bytes: ?u64 = null,
    capture_bytes: ?u64 = null,
    actions_executed: ?u64 = null,
    eof: ?bool = null,
    host_joined_destroyed: bool,
};
fn validateSuccess(bytes: []const u8, mode: Mode) !void {
    var arena: [16384]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&arena);
    const parsed = try std.json.parseFromSlice(ParseSuccess, fba.allocator(), bytes, .{ .ignore_unknown_fields = false, .allocate = .alloc_always });
    defer parsed.deinit();
    const v = parsed.value;
    if (v.wire_version != 6 or !v.host_joined_destroyed) return error.InvalidReport;
    switch (mode) {
        .record => if (v.recording_complete != true or v.replay_verified or v.bytes == null or v.capture_bytes == null or v.actions_executed == null or v.eof != null) return error.InvalidReport,
        .replay => if (!v.replay_verified or v.eof != true or v.recording_complete != null or v.bytes != null or v.capture_bytes != null or v.actions_executed != null) return error.InvalidReport,
    }
}
/// Used ONLY by the pre-GPU --semantic child entry point. Caller must flush and
/// exit without tearing down potentially retained CLI resources on false/error.
/// The core CLI still computes and validates the authoritative tape identity.
pub fn runChild(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, output: *std.Io.Writer) !bool {
    if (args.len == 0 or args.len > 33) return error.InvalidArgument;
    const mode = std.meta.stringToEnum(Mode, args[0]) orelse return error.InvalidArgument;
    var admission = false;
    var pacing = false;
    var total: usize = 0;
    for (args) |arg| {
        total = try std.math.add(usize, total, arg.len);
        if (total > 65536) return error.InvalidArgument;
    }
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len) return error.InvalidArgument;
        if (std.mem.eql(u8, args[i], "--admission")) {
            if (admission or !std.mem.eql(u8, args[i + 1], "joint_service_reads")) return error.UnsupportedProfile;
            admission = true;
        }
        if (std.mem.eql(u8, args[i], "--pacing")) {
            if (pacing or !std.mem.eql(u8, args[i + 1], "notified_v1")) return error.UnsupportedProfile;
            pacing = true;
        }
    }
    if (!admission or !pacing) return error.UnsupportedProfile;
    var report: Report = .{ .schema_version = 1, .executable_sha256 = try cli.executableHash(io), .mode = mode, .admission = .joint_service_reads, .pacing = .notified_v1, .wire_version = 6, .verdict = .failed, .cleanup = .unknown, .failure = .execution };
    var original: [max_report_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&original);
    cli.run(allocator, io, args, &writer) catch |err| {
        switch (err) {
            error.UnsupportedOverlap, error.UnsupportedCapability, error.UnsupportedProfile, error.UnsupportedOperation, error.UnsupportedFamily, error.UnsupportedVersion, error.UnsupportedValue => {
                report.verdict = .unsupported;
                report.failure = .unsupported;
            },
            error.WrongBuild, error.WrongBank, error.WrongSource, error.WrongLaunch, error.WrongConfig, error.InvalidAdmissionPolicy => {
                report.verdict = .admission_failed;
                report.failure = .admission;
            },
            else => {},
        }
        try std.json.Stringify.value(report, .{}, output);
        try output.writeByte('\n');
        return false;
    };
    try validateSuccess(writer.buffered(), mode);
    report.verdict = if (mode == .record) .recorded else .replayed;
    report.cleanup = .joined_destroyed;
    report.failure = .none;
    try std.json.Stringify.value(report, .{}, output);
    try output.writeByte('\n');
    return true;
}
/// Whole-document, bounded strict JSON; no substring, partial-line or stderr pass.
pub fn parseReport(bytes: []const u8, expected: Expected, exit_code: u8) !Report {
    if (bytes.len == 0 or bytes.len > max_report_bytes) return error.InvalidReportLength;
    var arena: [16384]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&arena);
    const parsed = try std.json.parseFromSlice(Report, fba.allocator(), bytes, .{ .ignore_unknown_fields = false, .allocate = .alloc_always });
    defer parsed.deinit();
    const r = parsed.value;
    if (r.schema_version != 1 or r.wire_version != 6) return error.UnsupportedReportVersion;
    if (r.mode != expected.mode or !std.mem.eql(u8, &r.executable_sha256, &expected.executable_sha256)) return error.StaleIdentity;
    const success = r.verdict == .recorded or r.verdict == .replayed;
    if (success) {
        if (exit_code != 0 or r.cleanup != .joined_destroyed or r.failure != .none or (r.verdict == .recorded) != (r.mode == .record)) return error.InvalidReport;
    } else {
        if (exit_code == 0 or r.cleanup != .unknown or r.failure == .none) return error.InvalidReport;
        if ((r.verdict == .unsupported) != (r.failure == .unsupported) or (r.verdict == .admission_failed) != (r.failure == .admission)) return error.InvalidReport;
    }
    return r;
}
pub const Request = struct {
    mode: Mode,
    bank: []const u8,
    state: u64,
    /// Record: script JSON. Replay: immutable tape.
    input: []const u8,
    output: ?[]const u8 = null,
    timeout_ms: u32 = 65000,
};
pub const Outcome = struct {
    state: enum { complete, canceled, timed_out, process_failure, invalid_report, cleanup_pending },
    report: ?Report = null,
    failure: ?anyerror = null,
    /// Any child successfully created has exited/reaped; spawn failure owns no
    /// child. This is a custody guarantee, NOT native-host graceful cleanup.
    process_reaped: bool = true,
};
/// Heap-stable unique owner. IO backend must outlive destroy. Caller must not
/// copy this object or concurrently call its control methods from several threads.
const Interrupt = enum { canceled, timed_out };
pub const FixtureFault = enum { none, terminate, wait };
pub const Supervisor = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    canceled: std.atomic.Value(bool) = .init(false),
    outcome: ?Outcome = null,
    original_outcome: ?Outcome = null,
    child: ?std.process.Child = null,
    child_started: std.atomic.Value(bool) = .init(false),
    cleanup_failure: ?anyerror = null,
    exit_verified: bool = false,
    fixture_fault: FixtureFault = .none,
    expected: Expected,
    timeout_ms: u32,
    argv: [19][]const u8 = undefined,
    argc: usize = 0,
    storage: [65536]u8 = undefined,
    used: usize = 0,

    pub fn start(allocator: std.mem.Allocator, io: std.Io, request: Request) !*Supervisor {
        if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .windows) return error.UnsupportedPlatform;
        if (request.timeout_ms == 0 or request.timeout_ms > 120000 or request.state == 0 or (request.mode == .record) != (request.output != null)) return error.InvalidArgument;
        try regularFile(io, request.bank);
        try regularFile(io, request.input);
        if (request.output) |path| {
            try absolutePath(path);
            try absent(io, path);
            var pending: [std.fs.max_path_bytes]u8 = undefined;
            try absent(io, try std.fmt.bufPrint(&pending, "{s}.incomplete", .{path}));
            const parent = try std.Io.Dir.openDirAbsolute(io, std.fs.path.dirname(path) orelse return error.InvalidPath, .{});
            parent.close(io);
        }
        var path: [std.fs.max_path_bytes]u8 = undefined;
        const len = try std.process.executablePath(io, &path);
        const self = try allocator.create(Supervisor);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .expected = .{ .mode = request.mode, .executable_sha256 = try cli.executableHash(io) }, .timeout_ms = request.timeout_ms };
        try self.arg(path[0..len]);
        try self.arg("--semantic");
        try self.arg(@tagName(request.mode));
        try self.arg("--bank");
        try self.arg(request.bank);
        try self.arg("--state");
        var number: [20]u8 = undefined;
        try self.arg(try std.fmt.bufPrint(&number, "{d}", .{request.state}));
        try self.arg(if (request.mode == .record) "--script" else "--tape");
        try self.arg(request.input);
        if (request.output) |value| {
            try self.arg("--out");
            try self.arg(value);
        }
        try self.arg("--admission");
        try self.arg("joint_service_reads");
        try self.arg("--pacing");
        try self.arg("notified_v1");
        self.thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, work, .{self});
        return self;
    }
    /// Test-only process fixture seam. Never available in a production executable.
    pub fn startFixture(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, expected: Expected, timeout_ms: u32) !*Supervisor {
        return startFixtureWithFault(allocator, io, argv, expected, timeout_ms, .none);
    }
    pub fn startFixtureWithFault(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, expected: Expected, timeout_ms: u32, fault: FixtureFault) !*Supervisor {
        if (!@import("builtin").is_test) @compileError("fixture process API is test-only");
        const self = try allocator.create(Supervisor);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .expected = expected, .timeout_ms = timeout_ms, .fixture_fault = fault };
        for (argv) |value| try self.arg(value);
        self.thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, work, .{self});
        return self;
    }
    pub fn clearFixtureFault(self: *Supervisor) void {
        if (!@import("builtin").is_test) @compileError("fixture process API is test-only");
        std.debug.assert(self.thread == null and self.done.load(.acquire));
        self.fixture_fault = .none;
    }
    fn arg(self: *Supervisor, value: []const u8) !void {
        if (value.len == 0 or std.mem.indexOfScalar(u8, value, 0) != null or self.argc == self.argv.len or value.len > self.storage.len - self.used) return error.InvalidArgument;
        @memcpy(self.storage[self.used..][0..value.len], value);
        self.argv[self.argc] = self.storage[self.used..][0..value.len];
        self.used += value.len;
        self.argc += 1;
    }
    pub fn cancel(self: *Supervisor) void {
        self.canceled.store(true, .release);
    }
    pub fn poll(self: *Supervisor) ?Outcome {
        if (!self.done.load(.acquire)) return null;
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        return self.outcome;
    }
    /// Blocking abnormal-teardown join. Errors may return cleanup_pending;
    /// caller must retain this owner AND IO backend, retry, and never unwind
    /// or destroy until process_reaped is true. No deadline-based freeing.
    pub fn cancelAndJoin(self: *Supervisor) Outcome {
        self.cancel();
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        std.debug.assert(self.done.load(.acquire));
        return self.outcome.?;
    }
    pub fn destroy(self: *Supervisor) !void {
        if (self.poll() == null or self.child != null) return error.CleanupPending;
        self.allocator.destroy(self);
    }
    fn process(self: *Supervisor) Outcome {
        // Hard total allocator cap including both captured pipes, separate from
        // logical report limits. No caller allocator touches from async tasks.
        var arena: [128 * 1024]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&arena);
        const a = fixed.allocator();
        var env = std.process.Environ.Map.init(a);
        defer env.deinit(); // No inherited tokens, PATH or loader overrides.
        if (@import("builtin").os.tag == .windows) {
            // Minimum Windows process environment. Copy only the OS-provided
            // SystemRoot, require an absolute existing directory. No test flags.
            const system = std.process.Environ{ .block = .global };
            const root = system.getAlloc(a, "SystemRoot") catch |err| return .{ .state = .process_failure, .failure = err };
            defer a.free(root);
            absolutePath(root) catch |err| return .{ .state = .process_failure, .failure = err };
            const dir = std.Io.Dir.openDirAbsolute(self.io, root, .{}) catch |err| return .{ .state = .process_failure, .failure = err };
            dir.close(self.io);
            env.put("SystemRoot", root) catch |err| return .{ .state = .process_failure, .failure = err };
        }
        self.child = std.process.spawn(self.io, .{ .argv = self.argv[0..self.argc], .environ_map = &env, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe, .create_no_window = true }) catch |err| return .{ .state = .process_failure, .failure = err };
        self.child_started.store(true, .release);
        defer if (self.child != null) self.cleanupOwned();
        return self.collect(a) catch |err| .{ .state = .process_failure, .failure = err };
    }
    fn collect(self: *Supervisor, a: std.mem.Allocator) !Outcome {
        var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
        var reader: std.Io.File.MultiReader = undefined;
        reader.init(a, self.io, buffer.toStreams(), &.{ self.child.?.stdout.?, self.child.?.stderr.? });
        // Cancels/joins pipe IO before cleanupOwned can touch process or pipes.
        defer reader.deinit();
        while (reader.fill(1024, .none)) |_| {
            if (reader.reader(0).buffered().len > max_report_bytes or reader.reader(1).buffered().len > max_stderr_bytes) return error.StreamTooLong;
        } else |err| switch (err) {
            error.EndOfStream => {},
            else => return err,
        }
        try reader.checkAnyError();
        // Even EOF on both pipes is not exit. Poll actual OS process status;
        // cancellable sleep lets the supervisor deadline interrupt this phase.
        const term = while (true) {
            if (try self.pollExit()) |term| break term;
            try std.Io.sleep(self.io, .fromMilliseconds(5), .awake);
        };
        // No pipe tasks remain after collect returns; close only in process defer.
        self.exit_verified = true;
        const code = switch (term) {
            .exited => |v| v,
            else => return .{ .state = .process_failure },
        };
        const report = parseReport(reader.reader(0).buffered(), self.expected, code) catch |err| return .{ .state = .invalid_report, .failure = err };
        return .{ .state = .complete, .report = report };
    }
    /// Never calls Child.kill/wait: Zig0.16 error cleanup there can discard the
    /// only process handle without proving termination. Raw status observation
    /// retains our owned identity on every uncertain/error return.
    fn pollExit(self: *Supervisor) !?std.process.Child.Term {
        if (@import("builtin").is_test and self.fixture_fault == .wait) return error.InjectedWaitFailure;
        const id = self.child.?.id orelse return .{ .unknown = 0 };
        if (@import("builtin").os.tag == .linux) {
            const linux = std.os.linux;
            var status: u32 = undefined;
            const rc = linux.wait4(id, &status, linux.W.NOHANG, null);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return null;
                    if (rc != @as(usize, @intCast(id))) return error.WaitIdentityMismatch;
                    // Traced/stopped state changes are not process exit.
                    if (!std.posix.W.IFEXITED(status) and !std.posix.W.IFSIGNALED(status)) return null;
                    return std.Io.Threaded.statusToTerm(status);
                },
                .INTR => return null,
                else => return error.WaitUnverified,
            }
        } else if (@import("builtin").os.tag == .windows) {
            const w = std.os.windows;
            const timeout: w.LARGE_INTEGER = 0;
            switch (w.ntdll.NtWaitForSingleObject(id, .FALSE, &timeout)) {
                .WAIT_0 => {
                    var info: w.PROCESS.BASIC_INFORMATION = undefined;
                    if (w.ntdll.NtQueryInformationProcess(id, .BasicInformation, &info, @sizeOf(@TypeOf(info)), null) != .SUCCESS) return .{ .unknown = 0 };
                    return .{ .exited = @truncate(@intFromEnum(info.ExitStatus)) };
                },
                .TIMEOUT => return null,
                else => return error.WaitUnverified,
            }
        } else return error.UnsupportedPlatform;
    }
    fn terminate(self: *Supervisor) !void {
        if (@import("builtin").is_test and self.fixture_fault == .terminate) return error.InjectedTerminateFailure;
        const id = self.child.?.id orelse return;
        if (@import("builtin").os.tag == .linux) {
            try std.posix.kill(id, .KILL);
        } else if (@import("builtin").os.tag == .windows) {
            switch (std.os.windows.ntdll.NtTerminateProcess(id, @enumFromInt(1))) {
                .SUCCESS, .PROCESS_IS_TERMINATING => {},
                else => return error.TerminateUnverified,
            }
        } else return error.UnsupportedPlatform;
    }
    fn cleanupOwned(self: *Supervisor) void {
        const old = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(old);
        self.cleanup_failure = null;
        if (!self.exit_verified and self.child.?.id != null) {
            var exited = self.pollExit() catch |err| {
                self.cleanup_failure = err;
                return;
            };
            if (exited == null) {
                self.terminate() catch |err| {
                    exited = self.pollExit() catch {
                        self.cleanup_failure = err;
                        return;
                    };
                    if (exited == null) {
                        self.cleanup_failure = err;
                        return;
                    }
                };
            }
            while (exited == null) {
                exited = self.pollExit() catch |err| {
                    self.cleanup_failure = err;
                    return;
                };
                if (exited == null) std.Io.sleep(self.io, .fromMilliseconds(5), .awake) catch unreachable;
            }
        }
        // Actual wait proof obtained; readers have already joined. Close once.
        const child = &self.child.?;
        if (@import("builtin").os.tag == .windows) {
            if (child.id) |id| std.os.windows.CloseHandle(id);
            std.os.windows.CloseHandle(child.thread_handle);
        }
        if (child.stdin) |file| file.close(self.io);
        if (child.stdout) |file| file.close(self.io);
        if (child.stderr) |file| file.close(self.io);
        self.child = null;
    }
    /// Bounded admission of a cleanup retry, on a new owned worker. Existing
    /// retained child remains owned if spawning the retry thread fails.
    pub fn retryCleanup(self: *Supervisor) !void {
        if (self.poll() == null) return error.CleanupPending;
        if (self.child == null) return;
        self.done.store(false, .release);
        self.thread = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, retryWork, .{self}) catch |err| {
            self.done.store(true, .release);
            return err;
        };
    }
    fn retryWork(self: *Supervisor) void {
        self.cleanupOwned();
        if (self.child == null) {
            // Cleanup success changes custody only, never the original verdict.
            // A later cancel during cleanup cannot relabel a timeout/failure.
            self.outcome = self.original_outcome orelse .{ .state = .process_failure, .failure = error.MissingOriginalOutcome };
            self.outcome.?.process_reaped = true;
            self.outcome.?.report = null;
        } else self.outcome = .{ .state = .cleanup_pending, .failure = self.cleanup_failure, .process_reaped = false };
        self.done.store(true, .release);
    }
    fn interruption(self: *Supervisor) Interrupt {
        const begin = std.Io.Clock.awake.now(self.io);
        while (true) {
            if (self.canceled.load(.acquire)) return .canceled;
            if (begin.durationTo(std.Io.Clock.awake.now(self.io)).nanoseconds >= @as(i128, self.timeout_ms) * std.time.ns_per_ms) return .timed_out;
            std.Io.sleep(self.io, .fromMilliseconds(5), .awake) catch return .canceled;
        }
    }
    fn work(self: *Supervisor) void {
        const Event = union(enum) { process: Outcome, interrupt: Interrupt };
        var buffer: [2]Event = undefined;
        var select = std.Io.Select(Event).init(self.io, &buffer);
        self.workInner(&select) catch |err| {
            self.outcome = .{ .state = .process_failure, .failure = err };
        };
        // First join every pipe/task; cleanupOwned either verified actual exit
        // or retained the process handle. Cancellation never implies reaping.
        select.cancelDiscard();
        if (self.child != null) {
            self.original_outcome = self.outcome;
            self.original_outcome.?.report = null;
            self.outcome = .{ .state = .cleanup_pending, .failure = self.cleanup_failure, .process_reaped = false };
        }
        self.done.store(true, .release);
    }
    fn workInner(self: *Supervisor, select: anytype) !void {
        try select.concurrent(.interrupt, interruption, .{self});
        try select.concurrent(.process, process, .{self});
        const event = try select.await();
        self.outcome = switch (event) {
            .process => |result| result,
            .interrupt => |reason| .{ .state = if (reason == .canceled) .canceled else .timed_out },
        };
    }
};
fn absolutePath(path: []const u8) !void {
    if (path.len == 0 or path.len >= std.fs.max_path_bytes or !std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
}
fn regularFile(io: std.Io, path: []const u8) !void {
    try absolutePath(path);
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.InvalidPath;
}
fn absent(io: std.Io, path: []const u8) !void {
    _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    return error.PathAlreadyExists;
}
