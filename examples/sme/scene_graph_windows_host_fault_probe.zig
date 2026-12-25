//! Test-only process root; production CLI does not accept fault flags.
pub const windows_host_fault_probe = true;
pub const main = @import("scene_graph_project_v3.zig").main;
