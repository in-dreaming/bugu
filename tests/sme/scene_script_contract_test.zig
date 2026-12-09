//! Pure Control-side script/receipt contract tests. No runtime, Worker, device,
//! audio generation or claim of genuine scheduler execution is made here.
const std = @import("std");
const t = std.testing;
const host = @import("sme-scene-script-host");
const State = host.StateId;
const a = t.allocator;
const names = [_][]const u8{ "explore", "tension", "combat", "dialogue" };
fn catalog() !host.Catalog {
    var scenes: [4]host.Scene = undefined;
    for (names, 0..) |name, i| scenes[i] = .{ .name = name, .state = @enumFromInt(i + 1) };
    return host.Catalog.init(scenes);
}
const WireAction = struct {
    action_id: u32,
    at_frame: u64,
    deadline_frame: u64 = 100096,
    operation: host.Operation,
    scene: ?[]const u8,
    expected: []const u8 = "executed",
};
fn actions() [6]WireAction {
    return .{
        .{ .action_id = 1, .at_frame = 0, .operation = .start, .scene = names[0] },
        .{ .action_id = 2, .at_frame = 2048, .operation = .state, .scene = names[1] },
        .{ .action_id = 3, .at_frame = 4096, .operation = .state, .scene = names[2] },
        .{ .action_id = 4, .at_frame = 6144, .operation = .state, .scene = names[3] },
        .{ .action_id = 5, .at_frame = 8192, .operation = .state, .scene = names[0] },
        .{ .action_id = 6, .at_frame = 10240, .operation = .stop, .scene = null },
    };
}
fn encode(rows: []const WireAction) ![]u8 {
    return std.json.Stringify.valueAlloc(a, .{ .schema = host.schema, .actions = rows }, .{});
}
fn parse(rows: []const WireAction) !host.Program {
    const bytes = try encode(rows);
    defer a.free(bytes);
    return host.Program.parse(a, bytes, try catalog());
}
fn program() !host.Program {
    const rows = actions();
    return parse(&rows);
}
const bank: host.BankRef = .{ .context = 1, .handle = .{ .index = 0, .generation = 1 }, .asset_generation = 207 };
fn ticket(id: u64) host.Ticket {
    return .{ .context = bank.context, .request_id = id, .bank = bank };
}
fn accepted(id: u64, frame: u64) host.Receipt {
    return .{ .ticket = ticket(id), .event = .{ .accepted = .{ .control_tick = 1, .render_frame = frame } } };
}
fn executed(id: u64, frame: u64) host.Receipt {
    return .{ .ticket = ticket(id), .event = .{ .terminal = .{ .executed = .{
        .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(id), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(207) },
        .outcome = .executed,
        .effective_frame = frame,
    } } } };
}
const Progress = struct { state: State, segment: u64 = 10, settled: bool = true, window_count: u32 = 4, source_incarnation: u64 = 1, render_frame: u64 };

test "scene script copies catalog and resolves all typed actions before playback" {
    var label = [_]u8{ 'a', 'b' };
    var source: [4]host.Scene = undefined;
    for (names, 0..) |name, i| source[i] = .{ .name = name, .state = @enumFromInt(i + 1) };
    source[0].name = &label;
    const copied = try host.Catalog.init(source);
    label[0] = 'z';
    try t.expectEqual(@as(u8, 0), try copied.index("ab"));
    const p = try program(); // all JSON allocations have already been freed
    try t.expectEqual(@as(usize, 6), p.count);
    try t.expectEqual(@as(u64, 2), p.actions[1].state.?.value());
    try t.expect(p.actions[5].state == null);
}

test "scene script rejects version unknown fields duplicate fields and missing fields" {
    const c = try catalog();
    try t.expectError(error.UnsupportedScriptVersion, host.Program.parse(a, "{\"schema\":\"v2\",\"actions\":[]}", c));
    try t.expectError(error.UnknownField, host.Program.parse(a, "{\"schema\":\"bugu.sme.scene-cycle-script/v1\",\"actions\":[],\"raw_runtime\":1}", c));
    try t.expectError(error.DuplicateField, host.Program.parse(a, "{\"schema\":\"x\",\"schema\":\"y\",\"actions\":[]}", c));
    try t.expectError(error.MissingField, host.Program.parse(a, "{\"schema\":\"bugu.sme.scene-cycle-script/v1\"}", c));
    try t.expectError(error.UnexpectedToken, host.Program.parse(a, "{\"schema\":\"bugu.sme.scene-cycle-script/v1\",\"actions\":[{\"action_id\":\"1\",\"at_frame\":0,\"deadline_frame\":256,\"operation\":\"start\",\"scene\":\"explore\",\"expected\":\"executed\"}]}", c));
    try t.expectError(error.InvalidEnumTag, host.Program.parse(a, "{\"schema\":\"bugu.sme.scene-cycle-script/v1\",\"actions\":[{\"action_id\":1,\"at_frame\":0,\"deadline_frame\":256,\"operation\":\"0\",\"scene\":\"explore\",\"expected\":\"executed\"}]}", c));
}

test "scene script enforces byte and finite action budgets" {
    const oversized: [host.max_script_bytes + 1]u8 = @splat(' ');
    try t.expectError(error.ScriptByteBudgetExceeded, host.Program.parse(a, &oversized, try catalog()));
    const row = actions()[0];
    const many: [18]WireAction = @splat(row);
    try t.expectError(error.InvalidActionCount, parse(&many));
    const few: [2]WireAction = .{ row, actions()[5] };
    try t.expectError(error.InvalidActionCount, parse(&few));
}

test "scene catalog rejects duplicate names IDs zero IDs and unbounded names" {
    var scenes: [4]host.Scene = undefined;
    for (names, 0..) |name, i| scenes[i] = .{ .name = name, .state = @enumFromInt(i + 1) };
    scenes[1].name = names[0];
    try t.expectError(error.InvalidSceneCatalog, host.Catalog.init(scenes));
    scenes[1].name = names[1];
    scenes[1].state = scenes[0].state;
    try t.expectError(error.InvalidSceneCatalog, host.Catalog.init(scenes));
    scenes[1].state = @enumFromInt(0);
    try t.expectError(error.InvalidSceneCatalog, host.Catalog.init(scenes));
    scenes[1].state = @enumFromInt(2);
    scenes[1].name = "012345678901234567890123456789012";
    try t.expectError(error.InvalidSceneCatalog, host.Catalog.init(scenes));
}

test "scene script rejects unknown scene illegal edge and meaningless stop scene" {
    var rows = actions();
    rows[1].scene = "unknown";
    try t.expectError(error.UnknownScene, parse(&rows));
    rows[1].scene = names[2];
    try t.expectError(error.IllegalSceneEdge, parse(&rows));
    rows = actions();
    rows[5].scene = names[0];
    try t.expectError(error.UnexpectedStopScene, parse(&rows));
}

test "scene script requires ordered start complete cycle and final stop" {
    var rows = actions();
    rows[1].action_id = 1;
    try t.expectError(error.InvalidActionOrder, parse(&rows));
    rows = actions();
    rows[0].operation = .stop;
    rows[0].scene = null;
    try t.expectError(error.InvalidActionOrder, parse(&rows));
    rows = actions();
    rows[5].operation = .state;
    rows[5].scene = names[1];
    try t.expectError(error.InvalidActionOrder, parse(&rows));
    var forged = try program();
    forged.actions[2].state = @enumFromInt(999);
    try t.expectError(error.UnknownScene, host.Runner.init(forged, bank));
}

test "scene script rejects unaligned unordered exhausted and oversized frame windows" {
    var rows = actions();
    rows[1].at_frame += 1;
    try t.expectError(error.InvalidFrameWindow, parse(&rows));
    rows = actions();
    rows[2].at_frame = 0;
    try t.expectError(error.InvalidFrameWindow, parse(&rows));
    rows = actions();
    rows[1].deadline_frame = rows[1].at_frame;
    try t.expectError(error.InvalidFrameWindow, parse(&rows));
    rows = actions();
    rows[5].deadline_frame = host.max_frames + 256;
    try t.expectError(error.InvalidFrameWindow, parse(&rows));
}

test "scene receipt ledger binds actual complete ticket and accepted before executed" {
    var run = try host.Runner.init(try program(), bank);
    var wrong = ticket(1);
    wrong.bank.asset_generation += 1;
    try t.expectError(error.WrongTicket, run.submitted(wrong, 0));
    try run.submitted(ticket(1), 0);
    try t.expectError(error.TerminalBeforeAccepted, run.observe(executed(1, 128), 256));
    try t.expectError(error.WrongTicket, run.observe(accepted(2, 0), 0));
    try run.observe(accepted(1, 0), 0);
    try t.expectError(error.DuplicateAcceptedReceipt, run.observe(accepted(1, 0), 0));
    var wrong_phase = executed(1, 128);
    wrong_phase.event.terminal.executed.token.asset_generation = @enumFromInt(208);
    try t.expectError(error.WrongPhaseIdentity, run.observe(wrong_phase, 256));
    try run.observe(executed(1, 128), 256);
    try t.expectError(error.UnexpectedReceipt, run.observe(executed(1, 128), 256));
    try t.expect((try run.next(256)) == null);
    var observed_later = try host.Runner.init(try program(), bank);
    try observed_later.submitted(ticket(1), 0);
    try observed_later.observe(accepted(1, 0), 256);
    try t.expectError(error.StaleObservation, observed_later.observe(executed(1, 128), 128));
    try t.expectEqual(@as(?u64, 256), observed_later.facts[0].accepted_observed_frame);
    try observed_later.observe(executed(1, 128), 256);
}

test "scene receipt execution alone never advances before settled tail and actual stop drain" {
    var run = try host.Runner.init(try program(), bank);
    var frame: u64 = 0;
    for (0..6) |i| {
        const action = run.currentAction().?;
        frame = @max(frame, action.at_frame);
        try t.expect((try run.next(frame)) != null);
        try run.submitted(ticket(i + 1), frame);
        try run.observe(accepted(i + 1, frame), frame);
        const effective = frame + 128;
        frame += 256;
        try run.observe(executed(i + 1, effective), frame);
        try t.expect((try run.next(frame)) == null);
        if (action.operation == .stop) {
            try t.expect(!(try run.drained(frame, false)));
            try t.expect(!run.isComplete());
            try t.expect(try run.drained(frame + 256, true));
        } else {
            var progress: Progress = .{ .state = action.state.?, .render_frame = frame, .settled = false };
            try t.expect(!(try run.settled(progress)));
            progress.settled = true;
            if (action.operation == .state) {
                try t.expectError(error.PrematureSettlement, run.settled(progress));
                frame = effective + host.fade_frames + 128;
                progress.render_frame = frame;
            }
            try t.expect(try run.settled(progress));
        }
    }
    try t.expect(run.isComplete());
    try t.expectEqual(@as(usize, 6), run.cursor);
    try t.expect(run.facts[5].settled_frame != null);
}

test "scene ledger enforces deadline stale observations settled identity and no ticket reuse" {
    var run = try host.Runner.init(try program(), bank);
    try t.expectError(error.ActionDeadlineExceeded, run.next(100352));
    try t.expectError(error.SceneFrameBudgetExceeded, run.next(host.max_frames + 1));
    try run.submitted(ticket(1), 0);
    try run.observe(accepted(1, 0), 0);
    try t.expectError(error.InvalidReceiptOrder, run.observe(executed(1, 512), 256));
    try run.observe(executed(1, 128), 256);
    var progress: Progress = .{ .state = @enumFromInt(1), .render_frame = 0 };
    try t.expectError(error.StaleObservation, run.settled(progress));
    progress.render_frame = 256;
    progress.state = @enumFromInt(2);
    try t.expectError(error.WrongSettledScene, run.settled(progress));
    progress.state = @enumFromInt(1);
    progress.window_count = 8;
    try t.expectError(error.WrongSettledScene, run.settled(progress));
    progress.window_count = 4;
    _ = try run.settled(progress);
    try t.expectError(error.DuplicateTicket, run.submitted(ticket(1), 2048));
}


test "explicit V2 settlement requires the verified target track count while V1 stays four" {
    for (1..5) |count| {
        var run = try host.Runner.init(try program(), bank);
        try run.submitted(ticket(1), 0);
        try run.observe(accepted(1, 0), 0);
        try run.observe(executed(1, 128), 256);
        var progress: Progress = .{ .state = @enumFromInt(1), .render_frame = 256, .window_count = @intCast(count) };
        if (count != 4) try t.expectError(error.WrongSettledScene, run.settled(progress));
        try t.expectError(error.WrongSettledScene, run.settledV2(progress, 0));
        try t.expectError(error.WrongSettledScene, run.settledV2(progress, 5));
        try t.expectError(error.WrongSettledScene, run.settledV2(progress, if (count == 1) 2 else 1));
        progress.state = @enumFromInt(2);
        try t.expectError(error.WrongSettledScene, run.settledV2(progress, @intCast(count)));
        progress.state = @enumFromInt(1);
        try t.expectEqual(@as(usize, 0), run.cursor);
        try t.expect(try run.settledV2(progress, @intCast(count)));
        try t.expectEqual(@as(usize, 1), run.cursor);
    }
}
