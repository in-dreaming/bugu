//! Source-only TASK018 document seam over TASK017's existing typed contracts.
//! No GPU, window, runtime preview, generation publication or reload is exposed.
pub const document = @import("document.zig");
pub const workspace = @import("workspace.zig");
pub const Document = document.Document;
pub const Workspace = workspace.Workspace;
pub const Command = workspace.Command;
pub const Request = document.Request;
pub const Limits = document.Limits;
pub const capabilities = .{
    .document_commands = true,
    .runtime_preview = false,
    .hot_reload = false,
    .rollback = false,
    .autosave_recovery = false,
    .qualified_gui = false,
};
