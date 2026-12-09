//! Fixture-only TOML serialization; no production compiler implementation.
const std = @import("std");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
fn isQualityBoolean(comptime T: type, comptime name: []const u8) bool {
    const s = bank.schema;
    return T == s.QualityPolicyRecordV1 and (std.mem.eql(u8, name, "require_loop") or std.mem.eql(u8, name, "lufs_range_present") or std.mem.eql(u8, name, "require_lufs_range")) or
        T == s.QualitySpeakerV1 and std.mem.eql(u8, name, "lfe") or
        T == s.QualityLoopMetricsV1 and std.mem.eql(u8, name, "dc_anomaly");
}
fn writeValue(writer: *std.Io.Writer, comptime T: type, value: T) !void {
    switch (@typeInfo(T)) {
        .int => try writer.print("{d}", .{value}),
        .float => try writer.print("{d}", .{value}),
        .@"enum" => try writer.print("\"{s}\"", .{@tagName(value)}),
        .array => |info| {
            try writer.writeByte('[');
            for (value, 0..) |v, i| {
                if (i != 0) try writer.writeAll(", ");
                try writeValue(writer, info.child, v);
            }
            try writer.writeByte(']');
        },
        .@"struct" => |info| {
            try writer.writeByte('{');
            inline for (info.fields, 0..) |f, i| {
                if (i != 0) try writer.writeAll(", ");
                try writer.print("{s}=", .{f.name});
                if (comptime f.type == u8 and isQualityBoolean(T, f.name)) {
                    try writer.writeAll(if (@field(value, f.name) == 0) "false" else "true");
                } else try writeValue(writer, f.type, @field(value, f.name));
            }
            try writer.writeByte('}');
        },
        else => @compileError("Unmodeled fixture source field"),
    }
}
fn writeId(writer: *std.Io.Writer, tables: bank.schema.Tables, table: bank.schema.Table, index: u32) !void {
    inline for (std.meta.fields(bank.schema.Tables), 0..) |f, i| {
        if (@intFromEnum(table) == i) {
            const T = std.meta.Child(f.type);
            if (comptime @typeInfo(T) == .@"struct" and @hasField(T, "key")) {
                const record = @field(tables, f.name)[index];
                try writer.print("\"{s}\"", .{try bank.string(tables, record.key.name)});
            } else try writer.print("\"{s}-{d}\"", .{ f.name, index });
        }
    }
}
// Generates TOML from every scalar/array/range of the frozen all-table schema
// fixture. This exercises source grammar only, never performs media analysis.
pub fn writeFixtureSource(writer: *std.Io.Writer, ir: bank.schema.ValidatedIR) !void {
    @setEvalBranchQuota(100_000);
    try writer.print("schema=\"bugu.music.source/v1\"\ngeneration={d}\ninitial_state=", .{ir.metadata.generation});
    try writeId(writer, ir.tables, .states, ir.metadata.initial_state);
    try writer.writeAll("\nprofile=");
    try writeId(writer, ir.tables, .platforms, ir.metadata.profile);
    try writer.writeByte('\n');
    inline for (std.meta.fields(bank.schema.Tables), 0..) |table_field, table_index| {
        const table: bank.schema.Table = @enumFromInt(table_index);
        if (comptime table != .blob and table != .string_data) {
            const T = std.meta.Child(table_field.type);
            for (@field(ir.tables, table_field.name), 0..) |record, i| {
                try writer.print("[[{s}]]\nid=", .{table_field.name});
                try writeId(writer, ir.tables, table, @intCast(i));
                try writer.writeByte('\n');
                if (comptime table == .strings) {
                    try writer.print("value=\"{s}\"\n", .{try bank.string(ir.tables, @intCast(i))});
                } else if (comptime table == .beat_groups or table == .tempo_tick_frames) {
                    try writer.print("value={d}\n", .{record});
                } else {
                    if (comptime table == .sounds) try writer.writeAll("source=\"silence-mono-48k.f32le\"\n");
                    inline for (std.meta.fields(T)) |f| {
                        if (comptime !std.mem.eql(u8, f.name, "key")) field_block: {
                            const v = @field(record, f.name);
                            if (comptime f.type == u32) {
                                if (v == bank.schema.none) break :field_block;
                                const op = if (comptime table == .instructions) record.op else null;
                                if (try compiler.referenceTarget(table, f.name, op)) |ref| {
                                    try writer.print("{s}=", .{f.name});
                                    try writeId(writer, ir.tables, ref.table, v);
                                    try writer.writeByte('\n');
                                    break :field_block;
                                }
                            }
                            try writer.print("{s}=", .{f.name});
                            if (comptime f.type == u8 and (std.mem.eql(u8, f.name, "required") or std.mem.eql(u8, f.name, "emergency") or std.mem.eql(u8, f.name, "protected") or std.mem.eql(u8, f.name, "peak_silence") or std.mem.eql(u8, f.name, "encoded_hash_present") or std.mem.eql(u8, f.name, "loop_present") or std.mem.eql(u8, f.name, "bypass") or std.mem.eql(u8, f.name, "opus_input_rate_hint_present"))) {
                                try writer.writeAll(if (v == 0) "false" else "true");
                            } else try writeValue(writer, f.type, v);
                            try writer.writeByte('\n');
                        }
                    }
                }
            }
        }
    }
}
