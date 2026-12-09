//! Explicit versioned constant-tempo resident Stinger author bridge.
//! Bundle publication remains a separate independently configured executable.
pub const constant_tempo_stinger_author_v1 = true;
pub const main = @import("graph_project_v3_main.zig").main;
