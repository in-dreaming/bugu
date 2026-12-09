//! Immutable role. Existing roots retain their exact prior opt-in.
const root = @import("root");
pub const constant_tempo_stinger_v1 = if (@hasDecl(root, "constant_tempo_stinger_author_v1")) root.constant_tempo_stinger_author_v1 else false;

pub const constant_tempo_stinger_sidechain_v1 = if (@hasDecl(root, "constant_tempo_stinger_sidechain_author_v1")) root.constant_tempo_stinger_sidechain_author_v1 else false;

pub const authored_scene_author_v1 = if (@hasDecl(root, "authored_scene_author_v1")) root.authored_scene_author_v1 else false;
