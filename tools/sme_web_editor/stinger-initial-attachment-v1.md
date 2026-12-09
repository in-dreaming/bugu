# First Stinger attachment, explicit v1

This opt-in workflow creates an independent project copy from a clean saved ordinary constant-BPM V3 project. It never edits the registered original, automatically plays audio, migrates undo history, or grants runtime qualification merely by adding metadata.

## Independently pinned tools

Configure `constantTempoStingerAttachV1` as the hash-pinned `sme-constant-tempo-stinger-attach-v1` executable. Both `projectV3` and `constantTempoStingerProjectV1` must also be independently configured. Ordinary authoring cannot acquire the capability by a request flag. Build/export additionally require the existing versioned publisher/runtime pins.

The UI only opens the flow for a clean saved ordinary constant-tempo project, without a Stinger, sidechain or Cue timing. The user chooses a canonical WAV, nonzero 16-lowercase-hex stable ID, synchronization, and a new copy name. Separate source-rights and history-reset acknowledgements are required. Source rights remain user declarations, not independently verified licences.

The versioned copy always exposes its explicit gain/Stinger editing capability. New author tools additionally advertise `constant_tempo_stinger_arrangement` with schema `bugu.sme.constant-tempo-stinger-arrangement/v1`, allowing existing graph, layout, initial-state, sound-swap and track-membership commands through the same pinned versioned role. Older narrow tools and snapshots remain readable without these controls. The new marker does not imply ordinary `constant_tempo_edit`, checkpoint, media-update, Cue, sidechain or Live capabilities. First attachment still retains every original source byte, including layout, and resets history only in the new copy. See [Stinger arrangement](stinger-arrangement-v1.md) for the compatibility and verification boundary.

## Transport

`POST /api/sessions/{id}/stinger-attach`, `Content-Type: application/octet-stream`, exact `Content-Length`, unencoded body. The `X-Bugu-Stinger-Attach` header is `encodeURIComponent(JSON.stringify(manifest))`; normal exact-loopback Origin and launch token are required. Duplicate authority headers are rejected.

Manifest fields: `schema: "bugu.sme.constant-tempo-stinger-attach-upload/v1"`, `requestId`, `instanceId`, `name`, `expectedRevision`, `expectedDraftSha256`, `expectedPlanSha256`, `stingerId`, `sync` (`immediate`, `next_beat`, `next_bar`), `acknowledged: true`, `license: "user-declared"`, display-only `filename`, `inputBytes`, `inputSha256`.

The body is exactly a 44-byte-header PCM16 mono 48 kHz WAV with 1–48000 frames, 46–96044 bytes. No implicit conversion, padding or resampling. Header maximum 4096 bytes; filenames are display-only and never become output paths. Native ownership is fixed at `audio/stinger-attached-v1.wav` and existing entries cannot be overwritten.

Exact retries retrieve the original operation by manifest/route/requestId and never republish. A changed request with the same ID is rejected. Selection changes and navigation invalidate UI work before submission. Once admitted, atomic publication is not cancellable. An uncertain response preserves the original request and requires reselecting the same WAV; it must not be retried under a new identity in another server instance.

## Integrity and recovery

Capture original, complete plan, request and raw WAV; freeze their hashes and tool pin. A nonpublishing native check must produce the exact expected receipt without changing inputs or creating outputs. Publishing must match this check apart from its schema/publication booleans. Reopen via the separate versioned author, independently verify source append-only bytes, history reset, preserved graph/media facts and all output hashes, then register the new copy. Final registration is sealed against the terminal operation receipt. Reads during finalization retain the locked prior view instead of exposing a premature successful copy.

A confirmed native rejection requires exit 1, null signal, no stdout, a native nonpublished/no-leak diagnostic, unchanged frozen inputs and exact inventory. Such rejection leaves the original usable/restartable. Any missing, contradictory or uncertain check/publication evidence remains blocked. Disk recovery rechecks raw evidence and seals; it does not infer successful publication from an output directory.

## Verification scope

The reconstruction has targeted transport, receipt, UI simulation and recovery tests plus a finite real-native HTTP integration driver (`tests/stinger-attach-http.integration.mjs`). Its supplied configuration names pinned tools, authentic initialized fixtures and a canonical WAV. Test fixtures are not real browser or physical audio-device acceptance. Portable export continues to reject unexpected retained files rather than silently dropping them. Full release, Live, Windows and cross-host acceptance are separate.
