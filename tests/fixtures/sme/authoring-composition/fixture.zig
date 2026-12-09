//! Test-only explicit author edit, accepted by the existing project parser.
//! The original captured sound/source_import and metadata are left byte intact.
const std = @import("std");
const project = @import("sme-author-project");
pub const arrangement = @embedFile("arrangement.toml");
pub fn edit(a: std.mem.Allocator, input: *const project.Project) !project.Project {
    const original = input.canonicalSource();
    const state = "[[states]]\nid = \"idle\"\n";
    const profile = "[[platforms]]\nid = \"analysis\"\n";
    if (std.mem.count(u8, original, state) != 1 or std.mem.count(u8, original, profile) != 1) return error.UnexpectedFixture;
    const state_edit = try std.mem.replaceOwned(u8, a, original, state, state ++ "theme = \"theme\"\nselector = \"fixed\"\n");
    defer a.free(state_edit);
    const profile_edit = try std.mem.replaceOwned(u8, a, state_edit, profile, profile ++ "resident_limit_bytes = 9600\nprofile_hash = \"1717171717171717171717171717171717171717171717171717171717171717\"\n");
    defer a.free(profile_edit);
    const text = try std.fmt.allocPrint(a, "required_capabilities = [\"core\", \"tempo\", \"selection\", \"bus\", \"multichannel\"]\n{s}\n{s}", .{ profile_edit, arrangement });
    defer a.free(text);
    return project.parse(a, text);
}
