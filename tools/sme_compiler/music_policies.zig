//! Required TASK015 compiler pass, operating on a real media-produced OwnedIR.
const compiler = @import("sme-compiler");
pub const source = compiler.policy_source;
pub fn attach(ast: *compiler.SourceAST, authored: source.Source) compiler.CompileError!void {
    if (ast.music_policy != null) return error.DuplicateField;
    // Deep copy first; the caller's slices need not outlive this call.
    const owned = try source.clone(ast.arena.allocator(), authored);
    try source.validateHandoff(ast.metadata, ast.tables, owned);
    ast.music_policy = owned;
}
pub fn install(registry: *compiler.Registry) compiler.CompileError!void {
    try registry.registerPass(.music_policy, runPass);
}
pub fn runPass(owned: *compiler.OwnedIR, ast: *const compiler.SourceAST) compiler.CompileError!void {
    try source.validateHandoff(ast.metadata, ast.tables, ast.music_policy);
    if (ast.music_policy) |authored| {
        const result = try source.resolve(owned.arena.allocator(), authored, ast.metadata, owned.ir.tables);
        result.apply(&owned.ir.tables);
    }
}
