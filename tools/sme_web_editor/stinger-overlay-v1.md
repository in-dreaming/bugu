# Existing-project Stinger overlay bridge V1

This opt-in extends the existing V3 editor, Document history, Save As, Build,
operation gate, recovery journal and WAV artifact route. It does not implement a
second playback owner or a browser mixer.

## Supported input and edits

The registered fixed V3 project must already contain the valid
`bugu.stinger-overlay.v1` author metadata record and its retained WAV in the
project inventory. The source schema is `bugu.sme.stinger-overlay-author/v1`.
Only the event ID and sync (`immediate`, `next_beat`, `next_bar`) are editable.
The UI displays the existing relative path, frames and SHA256 as read-only facts.
There is no upload, import, metadata creation/removal or source-path replacement
endpoint. Cue-timed and legacy profiles do not enter this bridge.

The ID remains a nonzero 16-digit lowercase hex string, including values above
JavaScript's safe integer range. The WAV remains canonical PCM16 mono 48 kHz,
1–48000 frames. Preview verifies its existing path without symlink traversal,
its dimensions and its hash against the sealed project. Commands bind the current
source hash, policy hash, document revision and exact previous definition.
Native `set_stinger_overlay` owns the source transaction and Undo/Redo. Save As
publishes a new branch through the existing native owner; originals are unchanged.
Draft `runtime_qualified` remains false after editing and saving.

## Explicit launch and build

Optional, separately hash-pinned executable roles:

- `stingerPublisherV1`: `sme-stinger-bundle-v1`
- `stingerRuntimeV1`: `sme-scene-stinger-project-v1`

`projectV3` is required for native read/preview/save. The bootstrap
`stingerOverlayBuildV1` requires these three roles; it does not require or imply
`runtimeV3` / `graphBuildV3`. All new roles use the existing executable verification,
spawn-with-argv, timeout, cancellation, process-group cleanup and poisoned-custody
gate. The runtime uses the runtime deadline. HTTP callers cannot set pins or argv.

The existing `POST /api/sessions/{id}/build` requires `triggerAtFrame` for an overlay
project and rejects that field for an ordinary project. It is an integer, positive,
256-aligned and below 1048576. The UI initially shows 32768; the exact request is
part of the operation fingerprint and persisted pending request. It is not onset.

Build captures the saved sealed project, invokes the explicit publisher, and
checks the four outer files plus the exact original five-file `scene/` directory.
The envelope binds the raw source, exact native definition, canonical WAV and
inner manifest, with the explicit 9-voice / 3-group / 1-stinger resource contract.
The old bundle validator still rejects an overlay draft; explicit shared helpers
check the inner scene without fabricating an ordinary publisher receipt.

The explicit runner renders through the existing native single owner. The bridge
checks the exact mixed output inventory and hashes, all original scene execution
assertions, the ninth completion, phase identities, natural terminal, drain and
ack. It independently checks the fixed-profile 64+64 scheduler frontier and beat/
bar grid from actual initial scene entry. Triggering a new request during a fade
is unsupported; an accepted earlier overlay can overlap a later fade. This Web
entry requires the overlay to complete within the scene before Stop. Unsupported
placements fail rather than being shifted automatically.

Only after these checks and normal operation completion is the WAV registered.
The artifact carries requested/onset/end/drain frames for the UI. This is runtime
receipt qualification, **not an independent PCM oracle**. Native oracle evidence
is a separate validation layer. V3 overlays never enter the initial-only Live API.

## Validation and remaining qualification

- `node --test tools/sme_web_editor/tests/*.test.mjs`: pure guards, synthetic
  bundle/runtime/artifact negative cases, UI intent, recovery and authenticated
  metadata HTTP checks. Synthetic data is not native execution evidence.
- Use the existing `build-web.mjs` Node type-erasure step before HTTP tests when
  generated `web/*.js` files are absent. Strict TypeScript no-emit is separate.
- `node tools/sme_web_editor/tests/stinger-receipts.check.mjs DRAFT_JSON
  AUTHOR_RESULT_JSON BUNDLE_DIR RENDER_DIR`: read-only check of previously frozen
  native outputs, with onset, phase, terminal, ack, audio and artifact tampering.
  No tool invocation, source modification or fixture copying occurs.

A fresh real HTTP edit → Undo/Redo → Save As → reopen → explicit Build → served
WAV cycle and browser interaction still require qualification. Node guards and
read-only checks of older native outputs do not claim that end-to-end result.
