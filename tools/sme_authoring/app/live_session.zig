//! UI-only ownership of one immutable author live launch. Editor inputs are
//! borrowed only during Open; cleanup never needs a Workspace or Controller.
const std = @import("std");
const builtin = @import("builtin");
const work = @import("sme-author-workspace");
const compiled = @import("compiled_view.zig");
pub const live = @import("sme-author-live-owner");
pub const music = live.audio.music;
pub const Identity = live.Identity;
pub const VersionedStatus = live.mailbox.StatusCell(live.Status).Versioned;

/// A queued Open has no Host epoch yet. The independently retired closed_epoch
/// prevents a cancelled or previous launch request from opening a later session.
pub const OpenIdentity = struct {
    closed_epoch: u64,
    document_id: u64,
    revision: u64,
    draft_hash: [32]u8,
    artifact_hash: [32]u8,
    state: music.MusicStateId,
};

/// Fixed per-command evidence. Close and the other command never replace it.
/// Runtime receipts retain their exact BankRef and request ticket by value.
pub const Evidence = struct {
    command: ?live.Mailbox.Command = null,
    accepted: ?live.Mailbox.Event = null,
    terminal: ?live.Mailbox.Event = null,
    terminal_acknowledged: bool = false,

    pub fn executed(self: *const Evidence) bool {
        const event = self.terminal orelse return false;
        const receipt = event.receipt orelse return false;
        return receipt.event == .terminal and receipt.event.terminal == .executed;
    }

    fn acknowledged(self: *const Evidence) bool {
        return self.command == null or (self.terminal != null and self.terminal_acknowledged);
    }
};

pub const RuntimeFailure = struct {
    err: anyerror,
    site: live.ErrorSite,
    render_frame: u64,
    callback_count: u64,
    control_tick: u64,
};

pub const Model = struct {
    host: ?*live.Host = null,
    /// Retained after destruction for the final result, never an editor borrow.
    identity: ?Identity = null,
    closed_epoch: u64 = 1,
    epoch_exhausted: bool = false,
    status: ?VersionedStatus = null,
    play_evidence: Evidence = .{},
    stop_evidence: Evidence = .{},
    close_requested: bool = false,
    joined: bool = false,
    close_acknowledged: bool = false,
    local_error: ?anyerror = null,
    first_runtime_error: ?RuntimeFailure = null,
    load_failure: ?music.MusicRuntimeFailureV1 = null,
    cleanup_error: ?anyerror = null,
    /// The test Io and hook contexts remain borrowed through actual release.
    /// Production has no stored Options and cannot select a null fallback.
    test_options: if (builtin.is_test) ?live.Options else void = if (builtin.is_test) null else {},

    pub fn init() Model {
        return .{};
    }

    /// Controller-owned requests are not Model ownership. The Controller must
    /// additionally gate its local queue before mode or attachment replacement.
    pub fn fullyClosed(self: *const Model) bool {
        return self.host == null;
    }

    pub fn deinit(self: *Model) !void {
        if (!self.fullyClosed()) return error.LiveCleanupPending;
        self.* = undefined;
    }

    pub fn setTestOptions(self: *Model, options: live.Options) !void {
        if (builtin.is_test) {
            if (!self.fullyClosed()) return error.LiveCleanupPending;
            self.test_options = options;
        } else return error.TestOnly;
    }

    /// Validate current source and both compiler artifact hashes every time,
    /// including dispatch after an earlier pointer/keyboard request capture.
    pub fn captureOpenIdentity(self: *const Model, doc: *const work.Document, product: *const compiled.View, state: music.MusicStateId) !OpenIdentity {
        if (!self.fullyClosed()) return error.LiveSessionAlreadyOpen;
        if (self.epoch_exhausted or self.closed_epoch == 0) return error.LiveEpochExhausted;
        if (!product.current(doc)) return error.StaleRevision;
        const bytes = product.product.bytes orelse return error.CompiledBankUnavailable;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const artifact_hash = product.product.artifact_hash orelse return error.CompiledBankUnavailable;
        if (!std.mem.eql(u8, &digest, &product.receipt.artifact_hash) or !std.mem.eql(u8, &digest, &artifact_hash)) return error.CompiledIdentityMismatch;
        if (!state.isValid()) return error.InvalidState;
        return .{
            .closed_epoch = self.closed_epoch,
            .document_id = doc.id,
            .revision = doc.revision,
            .draft_hash = product.receipt.draft_hash,
            .artifact_hash = digest,
            .state = state,
        };
    }

    pub fn open(self: *Model, io: std.Io, doc: *const work.Document, product: *const compiled.View, state: music.MusicStateId, expected: OpenIdentity) !void {
        self.openChecked(io, doc, product, state, expected) catch |err| {
            self.local_error = err;
            return err;
        };
    }

    fn openChecked(self: *Model, io: std.Io, doc: *const work.Document, product: *const compiled.View, state: music.MusicStateId, expected: OpenIdentity) !void {
        const current = try self.captureOpenIdentity(doc, product, state);
        if (!std.meta.eql(current, expected)) return error.StaleLiveOpen;
        const normal_options: live.Options = .{ .io = io, .device = .{ .backend = .system } };
        const options = if (builtin.is_test) self.test_options orelse normal_options else normal_options;
        const host = try live.Host.create(.{
            .document_id = current.document_id,
            .revision = current.revision,
            .draft_hash = current.draft_hash,
            .state = current.state,
            .compiled = product.product.bytes.?,
        }, options);
        // From this point every exit retains this independent cleanup owner.
        self.host = host;
        self.identity = host.identity();
        self.status = null;
        self.play_evidence = .{};
        self.stop_evidence = .{};
        self.close_requested = false;
        self.joined = false;
        self.close_acknowledged = false;
        self.local_error = null;
        self.first_runtime_error = null;
        self.load_failure = null;
        self.cleanup_error = null;
    }

    fn matchingHost(self: *const Model, expected: Identity) !*live.Host {
        const identity = self.identity orelse return error.LiveSessionUnavailable;
        if (!std.meta.eql(identity, expected)) return error.StaleLiveSession;
        return self.host orelse error.LiveSessionUnavailable;
    }

    fn transportOpen(self: *const Model) bool {
        if (self.host == null or self.close_requested or self.first_runtime_error != null) return false;
        if (self.status) |snapshot| switch (snapshot.value.phase) {
            .opening, .ready, .running => {},
            else => return false,
        };
        return true;
    }

    pub fn canPlay(self: *const Model) bool {
        return self.transportOpen() and self.play_evidence.command == null;
    }

    pub fn canStop(self: *const Model) bool {
        return self.transportOpen() and self.play_evidence.command != null and self.stop_evidence.command == null;
    }

    pub fn play(self: *Model, expected: Identity) !void {
        self.playChecked(expected) catch |err| {
            self.local_error = err;
            return err;
        };
    }

    fn playChecked(self: *Model, expected: Identity) !void {
        const host = try self.matchingHost(expected);
        if (self.play_evidence.command != null) return error.LivePlayAlreadyQueued;
        if (!self.transportOpen()) return error.LiveCleanupPending;
        // QueueFull leaves the evidence slot unmodified; retry is explicit.
        const command = try host.submit(expected, .play);
        self.play_evidence.command = command;
        self.local_error = null;
    }

    pub fn stop(self: *Model, expected: Identity) !void {
        self.stopChecked(expected) catch |err| {
            self.local_error = err;
            return err;
        };
    }

    fn stopChecked(self: *Model, expected: Identity) !void {
        const host = try self.matchingHost(expected);
        if (self.stop_evidence.command != null) return error.LiveStopAlreadyQueued;
        if (self.play_evidence.command == null) return error.LiveStopBeforePlay;
        if (!self.transportOpen()) return error.LiveCleanupPending;
        const command = try host.submit(expected, .stop);
        self.stop_evidence.command = command;
        self.local_error = null;
    }

    /// Sticky Close does not consume the ordinary command/event capacity.
    /// Controller cancels unsubmitted local work before calling this method.
    pub fn requestClose(self: *Model, expected: Identity) !void {
        const host = self.matchingHost(expected) catch |err| {
            self.local_error = err;
            return err;
        };
        self.close_requested = true;
        host.requestClose(expected.epoch) catch |err| {
            self.cleanup_error = err;
            return err;
        };
    }

    fn advanceClosedEpoch(self: *Model) !void {
        if (self.epoch_exhausted or self.closed_epoch == std.math.maxInt(u64)) {
            self.epoch_exhausted = true;
            return error.LiveEpochExhausted;
        }
        self.closed_epoch += 1;
    }

    /// No Host exists for a locally cancelled Open; do not invent a runtime
    /// terminal. Invalidation cannot be deferred until a new Open is dispatched.
    pub fn invalidatePendingOpen(self: *Model, expected_closed_epoch: u64) !void {
        if (self.host != null) return error.LiveCleanupPending;
        if (self.closed_epoch != expected_closed_epoch) return error.StaleLiveOpen;
        self.local_error = error.LocalOpenCancelled;
        self.advanceClosedEpoch() catch |err| {
            self.local_error = err;
            return err;
        };
    }

    fn retainEvent(self: *Model, event: live.Mailbox.Event) !void {
        const identity = self.identity orelse return error.LiveSessionUnavailable;
        if (!std.meta.eql(event.command.identity, identity)) return error.StaleLiveSession;
        const evidence = switch (event.command.kind) {
            .play => &self.play_evidence,
            .stop => &self.stop_evidence,
            .recover => return error.UnknownLiveCommand,
        };
        const command = evidence.command orelse return error.UnknownLiveCommand;
        if (!std.meta.eql(command, event.command)) return error.UnknownLiveCommand;
        switch (event.kind) {
            .accepted => {
                if (evidence.accepted != null or evidence.terminal != null) return error.DuplicateLiveEvent;
                const receipt = event.receipt orelse return error.InvalidLiveReceipt;
                if (receipt.event != .accepted or event.terminal != null) return error.InvalidLiveReceipt;
                evidence.accepted = event;
            },
            .terminal => {
                if (evidence.terminal != null) return error.DuplicateLiveEvent;
                if (event.terminal == null) return error.InvalidLiveReceipt;
                if (event.receipt) |receipt| {
                    if (receipt.event != .terminal) return error.InvalidLiveReceipt;
                    if (evidence.accepted) |accepted| {
                        if (!std.meta.eql(receipt.ticket, accepted.receipt.?.ticket)) return error.InvalidLiveReceipt;
                    } else return error.InvalidLiveReceipt;
                }
                // Durable copy precedes its separate acknowledgment attempt.
                evidence.terminal = event;
            },
        }
    }

    fn acknowledgeEvidence(host: *live.Host, evidence: *Evidence) !void {
        if (evidence.terminal == null or evidence.terminal_acknowledged) return;
        try host.acknowledgeTerminal(evidence.command.?.id);
        evidence.terminal_acknowledged = true;
    }

    fn retainStatus(self: *Model, snapshot: VersionedStatus) !void {
        const identity = self.identity orelse return error.LiveSessionUnavailable;
        if (!std.meta.eql(snapshot.value.identity, identity)) return error.StaleLiveSession;
        self.status = snapshot;
        if (self.first_runtime_error == null) if (snapshot.value.first_error) |err| {
            self.first_runtime_error = .{
                .err = err,
                .site = snapshot.value.first_error_site,
                .render_frame = snapshot.value.error_render_frame,
                .callback_count = snapshot.value.error_callback_count,
                .control_tick = snapshot.value.error_control_tick,
            };
        };
        if (self.load_failure == null) self.load_failure = snapshot.value.load_failure;
        self.cleanup_error = snapshot.value.cleanup_error;
    }

    /// One bounded UI service turn. Control/Worker operate independently; no
    /// rendering, runtime pumping, editor access, waiting or publication spin.
    pub fn tick(self: *Model) !void {
        const host = self.host orelse return;
        var failure: ?anyerror = null;
        for (0..live.mailbox.event_capacity) |_| {
            const event = host.popEvent() orelse break;
            self.retainEvent(event) catch |err| {
                if (failure == null) failure = err;
                self.local_error = err;
                self.close_requested = true;
            };
        }
        // A null copy is contention or no publication, never a state change.
        if (host.readStatus()) |snapshot| self.retainStatus(snapshot) catch |err| {
            if (failure == null) failure = err;
            self.local_error = err;
            self.close_requested = true;
        };
        inline for (.{ &self.play_evidence, &self.stop_evidence }) |evidence| {
            acknowledgeEvidence(host, evidence) catch |err| {
                if (failure == null) failure = err;
                self.cleanup_error = err;
            };
        }
        if (self.close_requested) host.requestClose(self.identity.?.epoch) catch |err| {
            if (failure == null) failure = err;
            self.cleanup_error = err;
        };
        if (host.isClosed()) {
            if (!self.joined) {
                if (host.join()) |_| {
                    self.joined = true;
                } else |err| {
                    if (err != error.CleanupPending) {
                        if (failure == null) failure = err;
                        self.cleanup_error = err;
                    }
                }
            }
            // A stale ready/running status cannot stand in for the final copy.
            const final_status = if (self.status) |snapshot|
                snapshot.value.phase == .closed and std.meta.eql(snapshot.value.identity, self.identity.?)
            else
                false;
            if (self.joined and final_status) {
                if (!self.close_acknowledged) {
                    if (host.acknowledgeClosed()) |_| {
                        self.close_acknowledged = true;
                    } else |err| {
                        if (failure == null) failure = err;
                        self.cleanup_error = err;
                    }
                }
                if (self.close_acknowledged and self.play_evidence.acknowledged() and self.stop_evidence.acknowledged()) {
                    if (host.destroy()) |_| {
                        // Never dereference host again, including on overflow.
                        self.host = null;
                        self.cleanup_error = null;
                        self.advanceClosedEpoch() catch |err| {
                            self.local_error = err;
                            if (failure == null) failure = err;
                        };
                    } else |err| {
                        if (err != error.ReadersPending and err != error.CleanupPending) {
                            if (failure == null) failure = err;
                            self.cleanup_error = err;
                        }
                    }
                }
            }
        }
        if (failure) |err| return err;
    }

    fn evidenceRow(evidence: *const Evidence, name: []const u8, buffer: []u8) ![]const u8 {
        const command = evidence.command orelse return std.fmt.bufPrint(buffer, "{s}: not queued", .{name});
        if (evidence.terminal) |event| {
            if (event.receipt) |receipt| return switch (receipt.event.terminal) {
                .executed => |phase| std.fmt.bufPrint(buffer, "{s} executed: request {d}, frame {d}", .{ name, receipt.ticket.request_id, phase.effective_frame }),
                .unchanged => std.fmt.bufPrint(buffer, "{s} unchanged: real terminal", .{name}),
                .control_applied => std.fmt.bufPrint(buffer, "{s} control applied: real terminal", .{name}),
                .cancelled_before_entry => std.fmt.bufPrint(buffer, "{s} cancelled before entry: real terminal", .{name}),
                .rejected => |reason| std.fmt.bufPrint(buffer, "{s} rejected: {s}", .{ name, @tagName(reason) }),
            };
            return std.fmt.bufPrint(buffer, "{s} {s}: before runtime admission", .{ name, @tagName(event.terminal.?) });
        }
        if (evidence.accepted) |accepted| return std.fmt.bufPrint(buffer, "{s} accepted: request {d}; terminal pending", .{ name, accepted.receipt.?.ticket.request_id });
        return std.fmt.bufPrint(buffer, "{s} queued: command {d}; receipt pending", .{ name, command.id });
    }

    /// Only copied fixed facts are formatted; even a retained Host is not read.
    pub fn row(self: *const Model, index: usize, buffer: []u8) ![]const u8 {
        return switch (index) {
            0 => "Live immutable launch; Stop = emergency ramp",
            1 => if (self.host == null)
                (if (self.status != null) "Closed and released; final result retained" else "Select state, Validate, then Open")
            else if (self.close_requested)
                "Close requested; cleanup pending"
            else if (self.status) |snapshot|
                switch (snapshot.value.phase) {
                    .opening => "Opening; Play may be queued",
                    .ready => "Open ready; Play result below",
                    .running => "Running; callback count is not audibility",
                    .stopped => "Stopped; Close before another Open",
                    .closed => "Runtime closed; release pending",
                    else => "Closing; cleanup owner retained",
                }
            else
                "Opening; status pending",
            2 => if (self.identity) |identity| std.fmt.bufPrint(buffer, "Bank {x} rev {d}; state {x}", .{ identity.artifact_hash[0..6], identity.revision, identity.state.value() }) else "One frozen state per launch",
            3 => evidenceRow(&self.play_evidence, "Play", buffer),
            4 => evidenceRow(&self.stop_evidence, "Stop", buffer),
            5 => if (self.first_runtime_error) |failure| std.fmt.bufPrint(buffer, "Failure {s} at {s}", .{ @errorName(failure.err), @tagName(failure.site) }) else if (self.local_error) |err| std.fmt.bufPrint(buffer, "Local: {s}", .{@errorName(err)}) else if (self.status) |snapshot| std.fmt.bufPrint(buffer, "Callbacks {d}; Worker calls {d}", .{ snapshot.value.callback_sequence, snapshot.value.worker_calls }) else "No runtime result yet",
            6 => if (self.cleanup_error) |err| std.fmt.bufPrint(buffer, "Cleanup: {s}", .{@errorName(err)}) else if (self.load_failure) |failure| std.fmt.bufPrint(buffer, "Load failure: {s}", .{@tagName(failure)}) else if (self.status) |snapshot| std.fmt.bufPrint(buffer, "Deferred tick {d}; Stop {d}; callbacks {d}", .{ snapshot.value.live_tick_deferred, snapshot.value.live_stop_deferred, snapshot.value.callback_sequence }) else "Runtime receipts remain separate from status",
            7 => if (self.host == null and self.status != null) "Control joined; terminals acknowledged; released" else if (self.status) |snapshot| std.fmt.bufPrint(buffer, "Output negotiated {}; joined {}; close ack {}", .{ snapshot.value.output != null, self.joined, self.close_acknowledged }) else "Default system output; no silent fallback",
            else => "",
        };
    }
};
