# Saved Build execution timeline

This read-only review connects a saved ordinary or exit-Cue V3 Build to its
retained runtime observations and its matching offline WAV. It does not Build
again, start Live, edit the graph, or infer active-state lifetimes from comparison
windows. Draft audition, dirty/history-only drafts, legacy projects and composed
Stinger/fixed-sidechain projects are outside this entry.

## User flow

1. Save the desired ordinary/Cue V3 project, choose the default or temporary
   custom route, and use the existing **Build** flow.
2. Click **检查执行时间线**. Inspection uses the existing bounded operation and
   recovery controls. Repeated clicks do not start another request. Cancel is in
   the operation bar; **关闭时间线** retires this view without claiming that a
   still-running server operation has been cancelled.
3. Choose an individually numbered state, transition, or Stop observation.
   Repeated state/edge visits stay separate. Tab reaches the event buttons;
   arrow keys and Home/End select adjacent/end events. Selecting never loads or
   plays audio. **在状态图中选择** changes only the existing graph's view selection.
4. If no matching verified WAV is loaded, click **载入并核验匹配 WAV**. This uses the
   existing authenticated, bounded fixed-length SHA-256-checked audio loader.
   No new WAV endpoint is introduced. Wait for browser media duration metadata.
5. Click **暂停并定位到此事件（近似）**. The player pauses first and its target is
   clamped to both recorded WAV duration and the browser's finite duration.
   HTML media positioning is approximate, not sample-accurate. Click the
   player's own Play button separately to listen.
6. Explicitly download **时间线 JSON** and/or **匹配 WAV**. JSON is the strict
   validated current report; WAV reuses only the currently verified blob. There
   is no automatic download and no new fetch for the download click.

## What the view means

- Frames use the mixed-output WAV clock at 48 kHz, not an individual source
  waveform's coordinates. Every frame label also shows seconds.
- Script request/deadline, submitted frame, accepted render frame/control tick,
  effective frame, terminal-observed frame and settled frame are separate facts.
- Only a transition's reported onset plus its reported 6000-frame overlap is
  drawn as an interval. State rows are points, never invented active-state spans.
- A reference comparison window is not an audible state lifetime. A settled
  observation does not prove a new retirement occurred at that frame.
- Stop request, effective/settled observations and actual WAV file length are
  shown separately. Recorded cleanup counts describe the saved Build report,
  not newly executed cleanup or independently measured audible output.

## Ownership and recovery

The report, event selection, JSON URL, explicit load and seek authority are
bound to a local review epoch, session epoch, complete saved document/artifact
snapshot, and route-selection epoch. Source/revision/session/Build changes,
route changes (including away-and-back), dismissal, cancellation, disconnect,
pagehide and Back/Forward invalidate that authority. Detached event callbacks
cannot regain it. A dismissed in-flight operation can finish bookkeeping but
cannot display its old result. A new explicit inspect works after return.

The normal pending-operation retry preserves the original request identity.
An uncertain request does not regain timeline display authority by retrying;
finish checking its outcome, then explicitly inspect the current saved Build.
Existing independent startup/BFCache audio restoration is unchanged and does
not restore timeline/seek authority.

Only an exact current, succeeded, complete, non-cancelled, persisted inspection
receipt with the strict shared contract can populate the view. Missing/tampered
fields, malformed native IDs, inconsistent occurrences/timings, mismatched
source/route/artifact identities and uncertain custody cannot provide downloads.
Existing server operation/storage/request/WAV budgets continue to apply.

## Verification boundary

`tests/runtime-timeline-ui.unit.test.mjs` executes the production app, route
component, renderer and contract in the current DOM/VM/network harness. It
covers ordinary/Cue, zero-hop, repeated routes, non-first initial state,
identity/tamper refusals, double clicks, late poll/session/load results,
recovery-admission dismissal/navigation, cancellation/retry, return/reinspect,
explicit download and paused/clamped positioning without autoplay. Existing
quality and route UI tests are run alongside it.

`tests/runtime-timeline-ui-harness.mjs` exports the same seam for the separately
frozen genuine API/runtime qualification. The optional `network` callback can
supply real authenticated requests, with separate token/request prefixes for
independent harness owners. DOM/VM success is not real-browser layout,
accessibility, playback, device or sample-accuracy qualification. Native
execution and full strict/compiler/aggregate results are recorded separately by
the validation owner; no browser qualification is implied here.

Inspection limits remain explicit: retained runtime report 1 MiB, pretty UTF-8
projection 48 KiB, operation envelope 120 KiB, and a 2 MiB work reservation. The
native output inventory is bounded to 8 MiB and exactly seven expected members.
The server rechecks source/plan, producer receipt, report, WAV, output copies and
terminal operation ownership without starting a native command. These are
inspection limits, not new Live/performance or browser guarantees.
