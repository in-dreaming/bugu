//! Opt-in, in-process host bridge for RuntimeObserverV1. It owns storage and a
//! bounded copied output, never a MusicRuntime/Render/resource pointer. No socket
//! listener is enabled by importing this module. Network framing, remote access,
//! timeout handling and GPU panels remain separate, unimplemented endpoint gates.
const std = @import("std");
pub const observer = @import("runtime_observer.zig");
pub const Handshake = struct {
    protocol_major: u16 = 1,
    protocol_minor: u16 = 0,
    observer_version: u16 = observer.version,
    max_owned_frame_bytes: usize = @sizeOf(observer.Frame),
    publication_capacity: usize = observer.publication_capacity,
    records_per_publication: usize = observer.record_capacity,
    sections: observer.Sections = .{},
    transport: enum { in_process_owned_copy } = .in_process_owned_copy,
};
pub const Requirements = struct {
    protocol_major: u16 = 1,
    observer_version: u16 = 1,
    max_owned_frame_bytes: usize = @sizeOf(observer.Frame),
    sections: observer.Sections = .{},
};
pub fn negotiate(request: Requirements) !Handshake {
    const response: Handshake = .{};
    if (request.protocol_major != response.protocol_major) return error.ProtocolVersionMismatch;
    if (request.observer_version != response.observer_version) return error.SnapshotVersionMismatch;
    if (request.max_owned_frame_bytes < response.max_owned_frame_bytes) return error.MessageTooLarge;
    inline for (std.meta.fields(observer.Sections)) |field| {
        if (@field(request.sections, field.name) and !@field(response.sections, field.name)) return error.UnsupportedCapability;
    }
    return response;
}

/// Unique host owner; allocate before MusicRuntime.subscribeObserverV1(storage),
/// then adopt its returned handle. After runtime detach/destruction, drain until
/// Closed, stop the reader, and destroy. Calls on this object are host-serialized;
/// the publisher may run concurrently on its own Control thread.
pub const Host = struct {
    allocator: std.mem.Allocator,
    storage: *observer.Storage,
    subscription: ?observer.Handle,
    frame: observer.Frame,
    details: ?*observer.details.Details,
    details_publication: ?observer.details.Publication,
    last_sequence: u64,
    skipped_publications: u64,
    saw_debug_loss: bool,
    footer: ?observer.Footer,

    pub fn requiredBytes() !usize {
        return std.math.add(usize, @sizeOf(Host), observer.Storage.requiredBytes());
    }
    pub fn create(allocator: std.mem.Allocator, max_owned_bytes: usize) !*Host {
        return createMode(allocator, max_owned_bytes, false);
    }
    pub fn requiredBytesWithDetails() !usize {
        return std.math.add(usize, @sizeOf(Host) + @sizeOf(observer.details.Details), observer.Storage.requiredBytesWithDetails());
    }
    pub fn createWithDetails(allocator: std.mem.Allocator, max_owned_bytes: usize) !*Host {
        return createMode(allocator, max_owned_bytes, true);
    }
    fn createMode(allocator: std.mem.Allocator, max_owned_bytes: usize, enabled: bool) !*Host {
        const required = if (enabled) try requiredBytesWithDetails() else try requiredBytes();
        if (max_owned_bytes < required) return error.ObserverBudgetExceeded;
        const storage = if (enabled) try observer.Storage.createWithDetails(allocator, observer.Storage.requiredBytesWithDetails()) else try observer.Storage.create(allocator, observer.Storage.requiredBytes());
        errdefer storage.destroy() catch unreachable;
        const self = try allocator.create(Host);
        errdefer allocator.destroy(self);
        // No by-value maximal host/frame construction on the caller stack.
        @memset(std.mem.asBytes(self), 0);
        self.allocator = allocator;
        self.storage = storage;
        self.details = if (enabled) try allocator.create(observer.details.Details) else null;
        self.subscription = null;
        self.footer = null;
        for (&self.frame.records) |*row| row.* = null;
        return self;
    }
    pub fn adopt(self: *Host, handle: observer.Handle) !void {
        if (self.subscription != null) return error.ObserverAlreadyAttached;
        if (!std.meta.eql(handle, self.storage.handle) or !self.storage.reader_attached.load(.acquire)) return error.StaleObserver;
        self.subscription = handle;
        self.last_sequence = 0;
        self.skipped_publications = 0;
        self.saw_debug_loss = false;
        self.footer = null;
    }
    pub fn poll(self: *Host) !observer.Poll {
        return self.pollMode(false);
    }
    pub fn pollV2(self: *Host) !observer.Poll {
        return self.pollMode(true);
    }
    fn pollMode(self: *Host, with_details: bool) !observer.Poll {
        if (with_details and self.details == null) return error.DetailsUnavailable;
        const handle = self.subscription orelse return error.StaleObserver;
        var publication: observer.details.Publication = undefined;
        const result = if (with_details) try self.storage.pollWithDetails(handle, &self.frame, &publication, self.details.?) else try self.storage.poll(handle, &self.frame);
        switch (result) {
            .frame => {
                const header = self.frame.header;
                self.details_publication = if (with_details) publication else null;
                if (with_details and (!std.meta.eql(publication.subscription, header.subscription) or publication.sequence != header.sequence)) return error.InvalidOrder;
                if (header.version != observer.version or header.owned_value_bytes != @sizeOf(observer.Frame)) return error.SnapshotVersionMismatch;
                if (!std.meta.eql(header.subscription, handle)) return error.StaleObserver;
                if (header.sequence <= self.last_sequence or header.record_count > observer.record_capacity) return error.InvalidOrder;
                self.skipped_publications +|= header.sequence - self.last_sequence - 1;
                self.saw_debug_loss = self.saw_debug_loss or header.loss.incomplete() or self.skipped_publications != 0;
                self.last_sequence = header.sequence;
            },
            .closed => |footer| {
                if (footer.attempted_publications < self.last_sequence) return error.InvalidOrder;
                if (self.footer == null) self.skipped_publications +|= footer.attempted_publications - self.last_sequence;
                self.footer = footer;
                self.saw_debug_loss = self.saw_debug_loss or footer.loss.incomplete() or self.skipped_publications != 0;
            },
            .empty => {},
        }
        return result;
    }
    /// Stop/join reader calls before disconnect. The runtime publisher remains
    /// attached until its Control owner detaches or destroys it.
    pub fn disconnect(self: *Host) !void {
        const handle = self.subscription orelse return error.StaleObserver;
        try self.storage.releaseReader(handle);
        self.subscription = null;
    }
    pub fn destroy(self: *Host) !void {
        if (self.storage.publisher_attached.load(.acquire)) return error.ObserverInUse;
        if (self.subscription != null) try self.disconnect();
        try self.storage.destroy();
        const allocator = self.allocator;
        if (self.details) |value| allocator.destroy(value);
        allocator.destroy(self);
    }
};
