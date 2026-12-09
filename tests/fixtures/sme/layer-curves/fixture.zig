//! Curve-owned source fixtures. WAV bytes are the existing original CC0 analytic
//! TASK010 mono fixture; every read duplicates source bytes into the producer.
const std = @import("std");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
pub const curves = @embedFile("curves.toml");
pub const project = @embedFile("project.toml");
pub const Sources = struct {
    reads: usize = 0,
    pub fn read(context: *anyopaque, allocator: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(context));
        const bytes = @import("sme-media-pipeline-fixtures").mono;
        if (!std.mem.eql(u8, input.path, "curve-stem.wav")) return error.SourceReadFailed;
        if (bytes.len > limit) return error.ResourceLimitExceeded;
        self.reads += 1;
        return allocator.dupe(u8, bytes);
    }
};
pub fn registry(pipeline: *media.Pipeline) !compiler.Registry {
    var result: compiler.Registry = .{};
    try result.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&result);
    try @import("sme-selection-compiler").install(&result);
    try @import("sme-bus-compiler").install(&result);
    try @import("sme-curve-compiler").install(&result);
    return result;
}
