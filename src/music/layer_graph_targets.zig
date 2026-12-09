//! M3 typed producer/consumer for source-owned TASK013 ingress targets.
//! No bank wire format or additional public MusicRuntime/mixer authority.
//! Explicit graph-frame and source-clock paths share the actual TASK013 DSP.
const std = @import("std");
const runtime = @import("bugu_audio").runtime;
const br = @import("sme-bus-runtime");
const curves = @import("sme-layer-curves");
const schema = @import("sme-bank").schema;
pub const contract = @import("sme-layer-contract");
pub const Error = runtime.RuntimeError || curves.Error || error{ InvalidBinding, UnsupportedField, UnsupportedRampDomain, ConflictingWriters, InvalidGain, InvalidFilter, InvalidDuration };
pub const source_clock = runtime.graph_clock;
pub const SourceClockRequest = struct { anchor: source_clock.spans.Anchor, duration: contract.Duration, musical: ?source_clock.clock.Map = null, previous: ?source_clock.Handle = null, profile: source_clock.Profile = .{}, rebase: ?runtime.ControlRuntime.LayerProgramRebase = null };
pub const max_sends = 8;
pub const max_routes = 8;
pub const NamedSend = struct { id: u64, edge: u32 };
pub const NamedRoute = struct { id: u64, target: br.bg.PreparedRouteTarget };
pub const Description = struct {
    layer_id: u64,
    graph: br.Handle,
    group: runtime.GroupHandle,
    ordinal: u16,
    ingress_bus: u32,
    /// Real one-pole lowpass effect on this ingress, never a shared downstream node.
    lowpass: ?u32 = null,
    sends: []const NamedSend = &.{},
    routes: []const NamedRoute = &.{},
    output_policy: contract.OutputPolicy = .reject,
};
/// N>0 advances once BEFORE sample F and reaches the target at F+N-1.
/// N=0 is immediate at F. This is deliberately distinct from M2 gain duration.
/// A paused/stalled source does not stop the graph clock or its DSP tails.
pub const Ramp = union(enum) { graph_frames: u32, source_clock: contract.Duration };
pub const Compiled = struct {
    operations: [br.operations_per_batch]br.Operation = undefined,
    count: u8 = 0,
    pub fn slice(self: *const Compiled) []const br.Operation {
        return self.operations[0..self.count];
    }
    fn append(self: *Compiled, target: br.bg.Target, value: f32, frames: u32) Error!void {
        for (self.slice()) |op| if (br.sameTarget(op.target.target, target)) return error.ConflictingWriters;
        if (self.count == self.operations.len) return error.PreparedCapacity;
        self.operations[self.count] = .{ .target = .{ .target = target, .value = value, .ramp_frames = frames } };
        self.count += 1;
    }
};
pub const Binding = struct {
    layer_id: u64,
    graph: br.Handle,
    group: runtime.GroupHandle,
    lane: br.LayerLane,
    lowpass: ?u32,
    sends: [max_sends]NamedSend = undefined,
    send_count: u8,
    routes: [max_routes]NamedRoute = undefined,
    route_count: u8,
    output_policy: contract.OutputPolicy,
    /// All caller-owned mapping arrays are copied. Only the existing Control
    /// owner may create/use this value; copying it does not create another lane.
    /// The lane reservation and route remain owned by graph until graph release.
    pub fn prepare(control: *runtime.ControlRuntime, desc: Description) Error!Binding {
        if (desc.layer_id == 0 or desc.sends.len > max_sends or desc.routes.len > max_routes) return error.InvalidBinding;
        var targets: [2 + max_sends + max_routes]br.bg.Target = undefined;
        var count: usize = 0;
        if (desc.lowpass) |id| {
            targets[count] = .{ .lowpass_hz = id };
            count += 1;
            targets[count] = .{ .effect_bypass = id };
            count += 1;
        }
        for (desc.sends, 0..) |send, i| {
            if (send.id == 0) return error.InvalidBinding;
            for (desc.sends[0..i]) |prior| if (prior.id == send.id or prior.edge == send.edge) return error.ConflictingWriters;
            targets[count] = .{ .send_gain = send.edge };
            count += 1;
        }
        for (desc.routes, 0..) |route, i| {
            if (route.id == 0 or route.target.group == 0) return error.InvalidBinding;
            for (desc.routes[0..i]) |prior| if (prior.id == route.id or std.meta.eql(prior.target, route.target)) return error.ConflictingWriters;
            // One LayerTarget.bus_route selects alternatives of one physical group.
            if (i != 0 and desc.routes[0].target.group != route.target.group) return error.ConflictingWriters;
            targets[count] = .{ .prepared_route = route.target };
            count += 1;
        }
        const lane = try control.prepareLayerGraphLane(desc.graph, desc.group, desc.ordinal, desc.ingress_bus, targets[0..count]);
        var result: Binding = .{ .layer_id = desc.layer_id, .graph = desc.graph, .group = desc.group, .lane = lane, .lowpass = desc.lowpass, .send_count = @intCast(desc.sends.len), .route_count = @intCast(desc.routes.len), .output_policy = desc.output_policy };
        @memcpy(result.sends[0..desc.sends.len], desc.sends);
        @memcpy(result.routes[0..desc.routes.len], desc.routes);
        return result;
    }
    pub fn routeCommand(self: *const Binding) runtime.ScheduledPayload {
        return .{ .group_bus_route = .{ .group = self.group, .layer = self.lane.source.layer, .route = self.lane.route } };
    }
    pub fn unsupported(target: contract.LayerTarget) contract.FieldMask {
        return target.present() & ~contract.graph_adapter_fields;
    }
    /// Pure bounded lowering. Aliases, unknown stable IDs, finite/range and
    /// unsupported-field/domain failures occur before any runtime preparation.
    pub fn compile(self: *const Binding, target: contract.LayerTarget, ramp: Ramp) Error!Compiled {
        if (unsupported(target) != 0) return error.UnsupportedField;
        const frames = switch (ramp) {
            .graph_frames => |n| n,
            .source_clock => return error.UnsupportedRampDomain,
        };
        if (frames > 480000) return error.InvalidDuration;
        var result: Compiled = .{};
        if (target.channel_trim) |trims| for (trims) |trim| {
            if (trim.channel >= self.lane.layout.count) return error.InvalidBinding;
            try result.append(.{ .channel_gain = .{ .bus = self.lane.bus, .channel = trim.channel } }, try contract.validateGain(trim.gain, self.output_policy), frames);
        };
        if (target.filter_cutoff) |cutoff| {
            if (!std.math.isFinite(cutoff)) return error.InvalidFilter;
            const value = if (self.output_policy == .clamp) std.math.clamp(cutoff, 20, 20000) else cutoff;
            if (value < 20 or value > 20000) return error.InvalidFilter;
            try result.append(.{ .lowpass_hz = self.lowpass orelse return error.InvalidBinding }, value, frames);
        }
        if (target.filter_bypass) |bypass| try result.append(.{ .effect_bypass = self.lowpass orelse return error.InvalidBinding }, if (bypass) 1 else 0, frames);
        if (target.effect_sends) |sends| for (sends) |send| {
            const edge = for (self.sends[0..self.send_count]) |mapping| {
                if (mapping.id == send.send_id) break mapping.edge;
            } else return error.InvalidBinding;
            try result.append(.{ .send_gain = edge }, try contract.validateGain(send.gain, self.output_policy), frames);
        };
        if (target.bus_route) |route_id| {
            const route = for (self.routes[0..self.route_count]) |mapping| {
                if (mapping.id == route_id) break mapping.target;
            } else return error.InvalidBinding;
            try result.append(.{ .prepared_route = route }, 1, frames);
        }
        return result;
    }
    /// A null return means an explicitly empty update, not an unsupported field.
    /// Scheduler publication/receipts and batch release stay with its Control owner.
    /// The returned command retains its exact group and graph via prepareSchedule.
    pub fn prepareTarget(self: *const Binding, control: *runtime.ControlRuntime, target: contract.LayerTarget, ramp: Ramp) Error!?runtime.ScheduledPayload {
        const compiled = try self.compile(target, ramp);
        if (compiled.count == 0) return null;
        return .{ .graph_targets = try control.prepareLayerGraphTargetBatch(self.graph, self.group, self.lane.source.layer, compiled.slice()) };
    }
    /// Explicit source-clock API. graph_frames' advance-before-F convention is
    /// not reused as a musical duration. Positive duration emits actual S at
    /// successful capture 0 and exact T at capture N; zero writes at command F.
    pub fn prepareSourceClock(self: *const Binding, control: *runtime.ControlRuntime, allocator: std.mem.Allocator, target: contract.LayerTarget, request: SourceClockRequest) Error!?runtime.ScheduledPayload {
        if (target.present() & ~contract.graph_source_clock_fields != 0) return error.UnsupportedField;
        const compiled = try self.compile(target, .{ .graph_frames = 0 });
        if (compiled.count == 0) return null;
        return try self.prepareClockOperations(control, allocator, compiled.slice(), request);
    }
    fn prepareClockOperations(self: *const Binding, control: *runtime.ControlRuntime, allocator: std.mem.Allocator, operations: []const br.Operation, request: SourceClockRequest) Error!runtime.ScheduledPayload {
        var targets: [br.operations_per_batch]source_clock.Write = undefined;
        for (operations, 0..) |operation, i| {
            if (operation != .target) return error.UnsupportedField;
            _ = try source_clock.scalarRange(operation.target.target);
            targets[i] = .{ .target = operation.target.target, .value = operation.target.value };
        }
        const program = try control.prepareGraphSourceProgram(allocator, .{ .graph = self.graph, .group = self.group, .ordinal = self.lane.source.layer, .stable_layer_id = self.layer_id, .anchor = request.anchor, .duration = request.duration, .musical = request.musical, .targets = targets[0..operations.len], .previous = request.previous, .profile = request.profile, .rebase = request.rebase });
        return .{ .graph_source_program = .{ .group = self.group, .program = program } };
    }
    pub fn ownedMetadataBytes(_: *const Binding) usize {
        return @sizeOf(Binding);
    }
};

/// Typed intensity/parameter mapping, not a time-trajectory product. A program
/// resolves one exclusive writer per physical continuous target. Discrete
/// bypass/routes require explicit typed target input, not an interpolated ID.
pub const Scalar = union(enum) { channel_trim: u8, filter_cutoff, effect_send: u64 };
pub const CurveWriter = struct {
    target: Scalar,
    curve: u32,
    input_minimum: f64 = 0,
    input_maximum: f64 = 1,
    input_stage: contract.InputStage = .accepted_smoothed,
};
pub const max_curve_writers = 32;
pub const CurveProgram = struct {
    binding: Binding,
    owned: curves.OwnedCurves,
    writers: [max_curve_writers]CurveWriter = undefined,
    count: u8,
    pub fn init(allocator: std.mem.Allocator, binding: Binding, writers: []const CurveWriter, descriptors: []const schema.Curve, points: []const schema.CurvePoint, profile: schema.Platform) Error!CurveProgram {
        if (writers.len == 0 or writers.len > max_curve_writers) return error.InvalidBinding;
        try curves.validateTables(descriptors, points, profile);
        var physical: [max_curve_writers]br.bg.Target = undefined;
        for (writers, 0..) |writer, i| {
            _ = try curves.normalize(0, writer.input_minimum, writer.input_maximum);
            if (writer.curve >= descriptors.len) return error.InvalidReference;
            const range = descriptors[writer.curve].points;
            for (points[range.first..][0..range.count]) |point| _ = try scalarOperation(&binding, writer.target, point.value, .{ .graph_frames = 0 });
            physical[i] = (try scalarOperation(&binding, writer.target, if (writer.target == .filter_cutoff) 20 else 0, .{ .graph_frames = 0 })).target.target;
            for (physical[0..i]) |prior| if (br.sameTarget(prior, physical[i])) return error.ConflictingWriters;
        }
        const owned = try curves.OwnedCurves.init(allocator, descriptors, points, profile);
        var result: CurveProgram = .{ .binding = binding, .owned = owned, .count = @intCast(writers.len) };
        @memcpy(result.writers[0..writers.len], writers);
        return result;
    }
    pub fn deinit(self: *CurveProgram) void {
        self.owned.deinit();
        self.* = undefined;
    }
    pub fn evaluate(self: *const CurveProgram, input: f64, ramp: Ramp) Error!Compiled {
        if (!std.math.isFinite(input)) return error.NonFiniteInput;
        var result: Compiled = .{};
        for (self.writers[0..self.count]) |writer| {
            const normalized = try curves.normalize(input, writer.input_minimum, writer.input_maximum);
            const value = try self.owned.evaluate(writer.curve, normalized);
            const operation = try scalarOperation(&self.binding, writer.target, value, ramp);
            try result.append(operation.target.target, operation.target.value, operation.target.ramp_frames);
        }
        return result;
    }
    pub fn prepareInput(self: *const CurveProgram, control: *runtime.ControlRuntime, input: f64, ramp: Ramp) Error!runtime.ScheduledPayload {
        const compiled = try self.evaluate(input, ramp);
        return .{ .graph_targets = try control.prepareLayerGraphTargetBatch(self.binding.graph, self.binding.group, self.binding.lane.source.layer, compiled.slice()) };
    }
    pub fn prepareSourceInput(self: *const CurveProgram, control: *runtime.ControlRuntime, allocator: std.mem.Allocator, input: f64, request: SourceClockRequest) Error!runtime.ScheduledPayload {
        const compiled = try self.evaluate(input, .{ .graph_frames = 0 });
        return self.binding.prepareClockOperations(control, allocator, compiled.slice(), request);
    }
    /// Exact owned requested allocation sizes plus this value; excludes allocator
    /// overhead, borrowed graph/group storage and caller's temporary stack arrays.
    pub fn ownedMetadataBytes(self: *const CurveProgram) usize {
        return @sizeOf(CurveProgram) + self.owned.descriptors.len * @sizeOf(curves.Descriptor) + self.owned.points.len * @sizeOf(schema.CurvePoint);
    }
};
fn scalarOperation(binding: *const Binding, scalar: Scalar, value: f32, ramp: Ramp) Error!br.Operation {
    var trim: [1]contract.ChannelTrim = undefined;
    var send: [1]contract.EffectSend = undefined;
    const target: contract.LayerTarget = switch (scalar) {
        .channel_trim => |channel| blk: {
            trim[0] = .{ .channel = channel, .gain = value };
            break :blk .{ .channel_trim = &trim };
        },
        .filter_cutoff => .{ .filter_cutoff = value },
        .effect_send => |id| blk: {
            send[0] = .{ .send_id = id, .gain = value };
            break :blk .{ .effect_sends = &send };
        },
    };
    return (try binding.compile(target, ramp)).operations[0];
}
