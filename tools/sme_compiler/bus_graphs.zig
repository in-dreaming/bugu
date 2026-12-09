//! TASK013 full authored graph producer. Install replaces neither the normal
//! media provider nor other real domain passes. Every emitted graph field is
//! owned and checked against the author's typed source after all passes run.
const std = @import("std");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const simple = @import("sme-bus-compiler");
const s = bank.schema;
const adapter = bank.bus_graph_adapter;
pub const Error = compiler.CompileError;
pub fn install(registry: *compiler.Registry) Error!void {
    try simple.install(registry);
    try registry.registerPass(.bus_graph, runPass);
    try registry.registerValidator(.graph_configs, validateCompiledSource);
}
pub fn runPass(owned: *compiler.OwnedIR, ast: *const compiler.SourceAST) Error!void {
    if (owned.ir.metadata.profile != ast.metadata.profile or owned.ir.metadata.required_capabilities != ast.metadata.required_capabilities or owned.ir.metadata.generation != ast.metadata.generation) return error.InvalidMusicGraph;
    var next = owned.ir.tables;
    inline for (adapter.fields) |field| @field(next, field) = @field(ast.tables, field);
    try adapter.validate(owned.arena.allocator(), ast.metadata, next);
    inline for (adapter.fields) |field| @field(next, field) = try owned.arena.allocator().dupe(std.meta.Child(@FieldType(s.Tables, field)), @field(next, field));
    owned.ir.tables = next;
}
pub fn validateCompiledSource(allocator: std.mem.Allocator, ast: *const compiler.SourceAST, ir: *const s.ValidatedIR) Error!void {
    if (!std.meta.eql(ast.metadata, ir.metadata)) return error.InvalidMusicGraph;
    inline for (adapter.fields) |field| {
        const source = @field(ast.tables, field);
        const compiled = @field(ir.tables, field);
        if (source.len != compiled.len) return error.InvalidMusicGraph;
        for (source, compiled) |left, right| if (!std.meta.eql(left, right)) return error.InvalidMusicGraph;
    }
    try adapter.validate(allocator, ir.metadata, ir.tables);
}
