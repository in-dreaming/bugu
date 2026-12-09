# Save and restore audition route notebooks

The V3 offline-route panel can download its temporary bookmarks as a separate
`bugu-route-notebook.json` file. This preserves up to four named paths across
refresh, reopening, Save-as and checkpoint copies. It does not change the
project's default route or turn bookmarks into project history.

## Workflow

1. Select **自定义路线**, append real outgoing edges, and bookmark the paths you
   want to compare. Zero-hop and repeated paths are supported, up to eight hops.
2. Click **下载当前书签路线册** and confirm the browser saved the JSON file.
   This file is separate from project ZIP export; keep both when needed.
3. In a compatible reopened project or copy, use **选择路线册并预览**. The file
   is read locally, not uploaded. Review every named path and its edge sequence.
4. Click **确认追加到书签**. Import appends atomically, skips exact duplicates,
   and never overwrites existing bookmarks. A name/path conflict or a merged
   shelf above four entries rejects the whole import. Remove unwanted bookmarks
   explicitly, then select the file again.
5. Choose an imported bookmark and generate a new audition. Import itself does
   not change the current selection, invalidate unrelated current audio or
   start work. Choosing a bookmark invalidates old audio exactly like other
   route changes, even when its ordered path happens to be the same.

Cancel discards only the pending preview. Editing, switching projects, changing
routes or bookmarks, entering a busy/locked/modal state, losing capabilities,
resetting or closing invalidates pending reads and detached confirmation
controls. Import always requires a fresh explicit selection and confirmation
for the current working copy; it never resumes automatically after refresh.

## Compatibility and trust

The versioned file is limited to 32 KiB, four unique names/paths, and zero to
eight real directed hops. Its allowlist contains only named route identifiers,
the source digest and stable graph/profile facts. It does not automatically
include project paths, media paths, licensing text, credentials, audio bytes or
runtime receipts. Names are displayed as plain text. JSON object members follow
standard JSON.parse last-member semantics; the resulting value must match the
exact allowed schema. Unknown fields, malformed routes, pollution-shaped extra
members and mismatched compatibility facts are rejected.

The ordered state/segment list and edge list, initial state, policy digest,
constant-tempo facts and Cue identities/profile constants must match. An
unrelated graph is not guessed, remapped, reordered or repaired. Stinger and
fixed-sidechain projects remain unsupported by this route workflow. Constant
BPM and ordinary-120 profiles are distinct; Cue/constant-tempo combinations are
not newly enabled.

Owners, revisions, generation, names, gains, layer membership, media assignments,
layout and Cue exit ticks are not compatibility keys. That is intentional: a
route can be reused to compare a tuned or saved copy. The preview tells you
whether the source digest differs, but even matching source digests do not
verify media equivalence. Imported origin digests never become build authority.
Recall uses the current source/policy hashes and existing server admission,
receipt and WAV verification. A notebook is neither an audio reproducibility
proof nor an independently verified document.

## Validation boundary

Codec and production-app synthetic-DOM tests cover round trips, supported
profiles, repeated occurrences, invalid files, conflicts, cancellation, delayed
reads, disabled intervals, new owners and current request/audio ownership. They
are not actual-browser download/file-picker/layout evidence or native/device
qualification. Native protocols and binaries are unchanged. Existing retained
offline kits do not gain this feature until separately rebuilt.
