//! Base author-tool profile, schema v1. Callers may choose smaller generic model
//! bounds; larger product profiles require separately measured qualification.
pub const schema_version: u32 = 1;
pub const queue_events = 256;
pub const document_bytes = 64 * 1024;
pub const composition_bytes = 4095;
pub const clipboard_bytes = document_bytes + 1;
pub const widgets = 1024;
pub const glyph_entries = 1024;
pub const atlas_width = 2048;
pub const atlas_height = 2048;
pub const draw_quads = 4096;
pub const poll_budget = 256;
