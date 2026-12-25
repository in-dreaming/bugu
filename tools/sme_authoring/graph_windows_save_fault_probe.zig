//! Opt-in test-only root. Production ordinary Graph CLI rejects fault flags.
pub const windows_publication_fault_probe = true;
pub const main = @import("graph_project_v3_main.zig").main;
