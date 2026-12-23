# Marker directory

The current Bugu authoring project contract requires both `audio/` and `markers/`
directories, even when there are no external marker files. This tracked document
preserves the required directory in a fresh checkout and in the source package.

This foundation authors its entry/exit cues in `../project.toml` and its source
loop declarations in each sound's existing `source_import` field. This document
is not a marker schema, a runtime receipt or an additional authoring input.
