//! Independent observer build. Original CLI wire and PCM paths are reused.
pub const bugu_graph_live_diagnostic = true;
pub const graph_live_diagnostic = @import("sme-owned-device-route").Route.GraphLiveDiagnostic;
pub const main = @import("graph_edge_live_main_v1.zig").main;
