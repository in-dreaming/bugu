const std = @import("std");
const audio = @import("bugu_audio");

pub fn main() void {
    // Force analysis of the installed public SFX + music type surface without
    // opening an audio device, importing private files, or claiming runtime QA.
    comptime {
        if (@sizeOf(audio.EngineConfig) == 0) @compileError("missing SFX config");
        if (!@hasDecl(audio.music, "MusicStateId")) @compileError("missing music MusicStateId");
        if (!@hasDecl(audio, "runtime")) @compileError("missing runtime facade");
    }
    std.debug.assert(@sizeOf(audio.VoiceHandle) > 0);
}
