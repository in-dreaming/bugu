const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const logic = @import("sme-logic");
const compiler = @import("sme-logic-compiler");
const selection_compiler = @import("sme-selection-compiler");
const source = @import("sme-compiler");
const a = std.testing.allocator;
const declarations: s.Tables = .{
    .states = &.{.{ .key = .{ .id = 1 } }},
    .parameters = &.{.{ .key = .{ .id = 2 } }},
    .contexts = &.{ .{ .key = .{ .id = 3 }, .kind = .id, .initial_id = 18446744073709551615 }, .{ .key = .{ .id = 4 }, .kind = .integer } },
};
fn evaluate(text: []const u8) !bool {
    var out: [64]s.Instruction = undefined;
    const code = try compiler.compileText(text, declarations, &out, .{});
    var t = declarations;
    t.logic = &.{.{ .key = .{ .id = 99 }, .instructions = .{ .count = @intCast(code.len) } }};
    t.instructions = code;
    const p = try logic.Program.init(t, 0, .{});
    return p.evaluate(.{ .committed_state = 0, .parameters = &.{32768}, .contexts = &.{ .{ .id = 18446744073709551615 }, .{ .integer = -9223372036854775807 } } });
}
test "postfix compiler exact IDs integers typed bool and scalar range" {
    try std.testing.expect(try evaluate("context:3 id:18446744073709551615 eq context:4 integer:-9223372036854775807 eq and"));
    try std.testing.expect(!try evaluate("context:3 id:18446744073709551614 eq"));
    try std.testing.expect(try evaluate("parameter:2 scalar:0 scalar:1 in_range state:1 and false not and"));
    try std.testing.expect(try evaluate("context:4 integer:0 lt true or"));
}
test "typed malformed logic rejects unknown context NaN ID coercion and missing termination" {
    var out: [64]s.Instruction = undefined;
    try std.testing.expectError(error.InvalidReference, compiler.compileText("context:999 true eq", declarations, &out, .{}));
    try std.testing.expectError(error.InvalidMusicGraph, compiler.compileText("scalar:nan scalar:0 eq", declarations, &out, .{}));
    try std.testing.expectError(error.InvalidMusicGraph, compiler.compileText("context:3 scalar:1 eq", declarations, &out, .{}));
    try std.testing.expectError(error.InvalidMusicGraph, compiler.compileText("true false lt", declarations, &out, .{}));
    try std.testing.expectError(error.InvalidMusicGraph, logic.validation.program(declarations, &.{.{ .op = .push_bool }}, 64, .{}));
    try std.testing.expectError(error.InvalidMusicGraph, logic.validation.program(declarations, &.{ .{ .op = .not_op }, .{ .op = .return_bool } }, 64, .{}));
    try std.testing.expectError(error.InvalidMusicGraph, logic.validation.program(declarations, &.{ .{ .op = .push_bool }, .{ .op = .return_bool }, .{ .op = .push_bool } }, 64, .{}));
}
test "stack and instruction profile ceilings never truncate" {
    var out: [64]s.Instruction = undefined;
    try std.testing.expectError(error.ResourceLimitExceeded, compiler.compileText("true false and", declarations, &out, .{ .max_logic_stack = 1 }));
    try std.testing.expectError(error.ResourceLimitExceeded, compiler.compileText("true", declarations, out[0..1], .{}));
    try std.testing.expectEqual(@as(i32, 0), try logic.validation.quantize(0.5 / 65536.0));
    try std.testing.expectEqual(@as(i32, 2), try logic.validation.quantize(1.5 / 65536.0));
    try std.testing.expectError(error.InvalidMusicGraph, logic.validation.quantize(std.math.inf(f64)));
}
test "source logic pass produces termination stack bounds and catches later mutation" {
    var ast: source.SourceAST = .{ .arena = .init(a), .metadata = .{}, .tables = declarations, .authors = &.{}, .sound_sources = &.{} };
    defer ast.deinit();
    ast.tables.platforms = &.{.{}};
    ast.tables.logic = &.{.{ .key = .{ .id = 55 }, .instructions = .{ .count = 3 } }};
    ast.tables.instructions = &.{ .{ .op = .push_number, .number = 0.50000001 }, .{ .op = .push_number, .number = 0.5 }, .{ .op = .eq } };
    var owned = source.OwnedIR.init(a);
    defer owned.deinit();
    owned.ir.tables = ast.tables;
    try compiler.runPass(&owned, &ast);
    try std.testing.expectEqual(@as(usize, 4), owned.ir.tables.instructions.len);
    try std.testing.expectEqual(@as(u16, 2), owned.ir.tables.logic[0].stack_limit);
    try compiler.validateCompiledSource(a, &ast, &owned.ir);
    @constCast(owned.ir.tables.instructions)[0].number = 1;
    try std.testing.expectError(error.InvalidMusicGraph, compiler.validateCompiledSource(a, &ast, &owned.ir));
    var registry: source.Registry = .{};
    try compiler.install(&registry);
    try selection_compiler.install(&registry);
    try std.testing.expect(registry.passes[@intFromEnum(source.Pass.logic)] != null);
    try std.testing.expect(registry.validators[@intFromEnum(s.Table.selectors)] != null);
}
test "append-only instruction and context exact LE extensions" {
    const instruction: s.Instruction = .{ .op = .push_id, .unsigned = 0xfedcba9876543210 };
    var bytes: [bank.wireSize(s.Instruction)]u8 = undefined;
    bank.encode(s.Instruction, instruction, &bytes);
    try std.testing.expectEqual(@as(usize, 29), bytes.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x10, 0x32, 0x54, 0x76, 0x98, 0xba, 0xdc, 0xfe }, bytes[21..29]);
    try std.testing.expectEqualDeep(instruction, try bank.decode(s.Instruction, &bytes));
    try std.testing.expectEqual(@as(usize, 37), bank.wireSize(s.Context));
    try std.testing.expectEqual(@as(usize, 27), bank.wireSize(s.State));
    try std.testing.expectEqual(@as(u8, 15), @intFromEnum(s.LogicOp.push_integer));
}
test "selection source producer canonicalizes authored pools and rejects later metadata changes" {
    var ast: source.SourceAST = .{ .arena = .init(a), .metadata = .{}, .tables = .{ .platforms = &.{.{}}, .states = &.{.{ .key = .{ .id = 1 } }}, .segments = &.{ .{ .key = .{ .id = 2 } }, .{ .key = .{ .id = 3 } } }, .selectors = &.{.{ .key = .{ .id = 4 }, .kind = .sequence, .candidates = .{ .count = 2 } }}, .candidates = &.{ .{ .segment = 1, .authored_order = 2 }, .{ .segment = 0, .authored_order = 1 } } }, .authors = &.{}, .sound_sources = &.{} };
    defer ast.deinit();
    var owned = source.OwnedIR.init(a);
    defer owned.deinit();
    owned.ir.tables = ast.tables;
    try selection_compiler.runPass(&owned, &ast);
    try std.testing.expectEqual(@as(u32, 0), owned.ir.tables.candidates[0].segment);
    try selection_compiler.validateCompiledSource(a, &ast, &owned.ir);
    @constCast(owned.ir.tables.states)[0].hysteresis_bars = 3;
    try std.testing.expectError(error.InvalidMusicGraph, selection_compiler.validateCompiledSource(a, &ast, &owned.ir));
}
test "real source parser preserves full width literal and context ID without f64" {
    const text =
        \\schema="bugu.music.source/v1"
        \\generation=1
        \\initial_state="idle"
        \\profile="base"
        \\[[platforms]]
        \\id="base"
        \\[[states]]
        \\id="idle"
        \\hysteresis_bars=2
        \\[[contexts]]
        \\id="mode"
        \\kind="id"
        \\initial_id=18446744073709551615
        \\[[logic]]
        \\id="check"
        \\instructions={first=0,count=3}
        \\[[instructions]]
        \\id="load"
        \\op="load_context"
        \\reference="mode"
        \\[[instructions]]
        \\id="literal"
        \\op="push_id"
        \\unsigned=18446744073709551615
        \\[[instructions]]
        \\id="compare"
        \\op="eq"
    ;
    var ast = try source.parse(a, text);
    defer ast.deinit();
    try std.testing.expectEqual(std.math.maxInt(u64), ast.tables.contexts[0].initial_id);
    try std.testing.expectEqual(std.math.maxInt(u64), ast.tables.instructions[1].unsigned);
    var owned = source.OwnedIR.init(a);
    defer owned.deinit();
    owned.ir.tables = ast.tables;
    try compiler.runPass(&owned, &ast);
    try compiler.validateCompiledSource(a, &ast, &owned.ir);
    const program = try logic.Program.init(owned.ir.tables, 0, .{});
    try std.testing.expect(try program.evaluate(.{ .committed_state = 0, .parameters = &.{}, .contexts = &.{.{ .id = std.math.maxInt(u64) }} }));
}
test "exact stack ceiling and total program instruction ceilings are admitted or rejected" {
    var code: [130]s.Instruction = undefined;
    for (code[0..64]) |*op| op.* = .{ .op = .push_bool };
    for (code[64..127]) |*op| op.* = .{ .op = .and_op };
    code[127] = .{ .op = .return_bool };
    try std.testing.expectEqual(@as(u16, 64), try logic.validation.program(declarations, code[0..128], 64, .{}));
    code[64] = .{ .op = .push_bool };
    try std.testing.expectError(error.ResourceLimitExceeded, logic.validation.program(declarations, code[0..128], 64, .{}));
    var oversized: [s.Limits.logic_instructions + 1]s.Instruction = undefined;
    @memset(&oversized, .{ .op = .push_bool });
    try std.testing.expectError(error.ResourceLimitExceeded, logic.validation.program(declarations, &oversized, 64, .{}));
    var programs: [s.Limits.logic_programs + 1]s.Logic = @splat(.{});
    var t: s.Tables = .{};
    t.logic = &programs;
    try std.testing.expectError(error.ResourceLimitExceeded, bank.selection_validation.validate(a, t, .{}));
}
test "source passes reject malformed orphan operands and candidate references before dropping ranges" {
    var ast: source.SourceAST = .{ .arena = .init(a), .metadata = .{}, .tables = .{ .platforms = &.{.{}}, .instructions = &.{.{ .op = .push_id, .unsigned = 0 }} }, .authors = &.{}, .sound_sources = &.{} };
    defer ast.deinit();
    var owned = source.OwnedIR.init(a);
    defer owned.deinit();
    try std.testing.expectError(error.InvalidMusicGraph, compiler.runPass(&owned, &ast));
    try std.testing.expectError(error.InvalidMusicGraph, compiler.validateCompiledSource(a, &ast, &owned.ir));
    ast.tables.instructions = &.{};
    ast.tables.candidates = &.{.{ .segment = 99999 }};
    try std.testing.expectError(error.InvalidMusicGraph, selection_compiler.runPass(&owned, &ast));
    try std.testing.expectError(error.InvalidMusicGraph, selection_compiler.validateCompiledSource(a, &ast, &owned.ir));
}

test "selected profile bounds all flat candidate and instruction records exactly" {
    var t: s.Tables = .{
        .segments = &.{.{ .key = .{ .id = 100 } }},
        .selectors = &.{.{ .key = .{ .id = 20 }, .kind = .fixed, .candidates = .{ .count = 1 } }},
        .candidates = &.{.{ .segment = 0 }},
        .logic = &.{.{ .key = .{ .id = 90 }, .instructions = .{ .count = 2 }, .stack_limit = 1 }},
        .instructions = &.{ .{ .op = .push_bool }, .{ .op = .return_bool } },
    };
    const p: s.Platform = .{ .max_table_records = 1, .max_logic_instructions = 2 };
    try bank.selection_validation.validate(std.testing.allocator, t, p);
    t.candidates = &.{ .{ .segment = 0 }, .{ .segment = 0 } };
    try std.testing.expectError(error.ResourceLimitExceeded, bank.selection_validation.validate(std.testing.allocator, t, p));
    t.candidates = &.{.{ .segment = 0 }};
    t.instructions = &.{ .{ .op = .push_bool }, .{ .op = .return_bool }, .{ .op = .push_bool } };
    try std.testing.expectError(error.ResourceLimitExceeded, bank.selection_validation.validate(std.testing.allocator, t, p));
    try bank.selection_validation.validate(std.testing.allocator, t, .{ .max_table_records = 2, .max_logic_instructions = 2 });
}
