//! Receiver for the actual opt-in in-process RuntimeObserverV1 bridge. This is
//! an owned read-only view, never a subscriber to resource/completion queues.
const std = @import("std");
const music = @import("music");
const o = music.RuntimeObserverV1;
const wire = music.RuntimeDebugWireV2;
const d = music.RuntimeObserverDetailsV3;

pub const LiveModel = struct {
    allocator: std.mem.Allocator,
    subscription: o.Handle,
    latest: ?o.Header,
    details: ?*d.Details,
    details_publication: ?d.Publication,
    details_backing: ?*d.Details,
    records: [o.record_capacity]?o.Record,
    footer: ?o.Footer,
    last_record_sequence: u64,
    skipped_publications: u64,
    saw_debug_loss: bool,
    canonical_history_incomplete: bool,

    pub fn requiredBytesWithDetails() !usize {
        return std.math.add(usize, @sizeOf(LiveModel), @sizeOf(d.Details));
    }
    pub fn create(allocator: std.mem.Allocator, subscription: o.Handle, max_owned_bytes: usize) !*LiveModel {
        return createMode(allocator, subscription, max_owned_bytes, false);
    }
    pub fn createWithDetails(allocator: std.mem.Allocator, subscription: o.Handle, max_owned_bytes: usize) !*LiveModel {
        return createMode(allocator, subscription, max_owned_bytes, true);
    }
    fn createMode(allocator: std.mem.Allocator, subscription: o.Handle, max_owned_bytes: usize, enabled: bool) !*LiveModel {
        if (max_owned_bytes < (if (enabled) try requiredBytesWithDetails() else @sizeOf(LiveModel))) return error.ObserverBudgetExceeded;
        if (subscription.context == 0 or subscription.storage_id == 0 or subscription.incarnation == 0) return error.StaleObserver;
        const self = try allocator.create(LiveModel);
        errdefer allocator.destroy(self);
        @memset(std.mem.asBytes(self), 0);
        self.allocator = allocator;
        self.details_backing = if (enabled) try allocator.create(d.Details) else null;
        self.subscription = subscription;
        self.latest = null;
        self.footer = null;
        for (&self.records) |*row| row.* = null;
        return self;
    }
    pub fn destroy(self: *LiveModel) void {
        if (self.details_backing) |value| self.allocator.destroy(value);
        self.allocator.destroy(self);
    }
    pub fn clearDetails(self: *LiveModel) void {
        self.details = null;
        self.details_publication = null;
    }
    pub fn acceptWithDetails(self: *LiveModel, frame: *const o.Frame, publication: d.Publication, snapshot: ?*const d.Details) !void {
        if (self.details_backing == null) return error.UnsupportedCapability;
        try wire.validateDetailsPair(frame, publication, snapshot);
        try self.accept(frame); // Entire frame admission before any visible mutation.
        self.details_publication = publication;
        if (snapshot) |value| {
            self.details_backing.?.* = value.*;
            self.details = self.details_backing;
        }
    }
    pub fn accept(self: *LiveModel, frame: *const o.Frame) !void {
        if (self.footer != null) return error.RuntimeClosed;
        const header = frame.header;
        if (header.version != o.version or header.owned_value_bytes != @sizeOf(o.Frame)) return error.SnapshotVersionMismatch;
        if (!std.meta.eql(header.subscription, self.subscription)) return error.StaleObserver;
        if (!std.meta.eql(header.sections, o.Sections{})) return error.UnsupportedCapability;
        if (header.status.version != 1 or header.status.context != self.subscription.context) return error.InvalidStatus;
        if (header.status.bank) |bank| {
            if (bank.context != header.status.context or bank.asset_generation == 0 or !bank.handle.isValid()) return error.InvalidStatus;
        }
        if (header.record_count > o.record_capacity or header.sequence == 0) return error.InvalidLength;
        if ((header.operation == .control_tick) != (header.control_tick != null)) return error.InvalidOrder;
        const previous = if (self.latest) |value| value.sequence else 0;
        if (header.sequence <= previous) return error.InvalidOrder;
        var record_sequence = self.last_record_sequence;
        for (&frame.records, 0..) |row, i| {
            if (i >= header.record_count) {
                if (row != null) return error.InvalidLength;
            } else {
                const value = row orelse return error.InvalidLength;
                if (value.sequence <= record_sequence or value.sequence > header.offered_records) return error.InvalidOrder;
                record_sequence = value.sequence;
            }
        }
        // Admission is complete before modifying the visible owned view.
        self.skipped_publications +|= header.sequence - previous - 1;
        self.saw_debug_loss = self.saw_debug_loss or header.loss.incomplete() or self.skipped_publications != 0;
        self.canonical_history_incomplete = self.canonical_history_incomplete or header.canonical_history_incomplete;
        self.last_record_sequence = record_sequence;
        self.latest = header;
        self.clearDetails();
        for (&self.records, &frame.records) |*destination, row| destination.* = row;
    }
    pub fn close(self: *LiveModel, footer: o.Footer) !void {
        if (footer.version != o.version) return error.SnapshotVersionMismatch;
        if (!std.meta.eql(footer.subscription, self.subscription)) return error.StaleObserver;
        if (self.footer) |previous| {
            if (!std.meta.eql(previous, footer)) return error.ConflictingObservation;
            return;
        }
        const sequence = if (self.latest) |header| header.sequence else 0;
        if (footer.attempted_publications < sequence or footer.offered_records < self.last_record_sequence) return error.InvalidOrder;
        self.skipped_publications +|= footer.attempted_publications - sequence;
        self.saw_debug_loss = self.saw_debug_loss or footer.loss.incomplete() or self.skipped_publications != 0;
        self.canonical_history_incomplete = self.canonical_history_incomplete or footer.canonical_history_incomplete;
        self.footer = footer;
        self.clearDetails();
    }
    pub fn recordAt(self: *const LiveModel, index: usize) ?o.Record {
        const header = self.latest orelse return null;
        if (index >= header.record_count) return null;
        return self.records[index];
    }
    /// Diagnostic receipt does not run a fresh owner/replay comparison.
    pub fn recomputeState(_: *const LiveModel) enum { unavailable } {
        return .unavailable;
    }
};
