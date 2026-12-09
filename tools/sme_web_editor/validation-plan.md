# Bounded Web editor validation plan

Status: preparation only. This document and its test files are not execution
evidence. The execution owner must freeze and record the final source identity,
tools, inputs, matrix, limits and evidence destination before any run. Passing
pure tests does not establish genuine Workspace edits, process supervision,
audio playback, runtime cleanup or browser usability.

## Owners and scope

- The implementation owners edit the bridge, frontend and genuine Workspace
  preview. The validation preparer owns only this plan and `tests/`.
- One execution owner runs checks and retains raw output. No parallel agent
  starts a compiler, server, browser suite, runtime or musicWorker.
- Use the available managed cloud Chromium through `cua_repl`. Start at most
  one preview using the current supported `sites-preview` workflow and use its
  exact returned URL. Do not use standalone Playwright, publish a public Site,
  or open a second preview daemon.
- Check routing compatibility before starting the bridge. Its exact Host,
  Origin, launch token and loopback binding are security requirements, not
  settings to weaken to fit a preview proxy. If the supported preview cannot
  reach the approved loopback origin, report that blocker and retain the
  unexecuted browser rows rather than substituting a mock page.
- This is a bounded product-functional slice. It is not renewed performance,
  hardware-device, network/socket qualification or a full runtime matrix.

## Freeze manifest and hard budget

Record the repository commit and dirty-file digest manifest; Node and Chromium
versions; compiler toolchain identity; pinned author, preview and runtime ELF
paths and SHA-256 values; registered project and recipe directory seals; the
fresh working/evidence roots; and the intended commands before execution.
Use retained genuine tools and fixtures already available in restore storage.
Do not generate replacement media to make a test pass.

The frozen runtime allowance is **one genuine consumer Build/Render attempt**
on a saved branch, producing a genuine WAV and a matching successful runtime
cleanup receipt. Repeated Build clicks must still admit only this one job.
Exercise cancellation on genuine Validate, a zero-musicWorker authoring action,
before Save-as and Build. Live musicWorker cancellation is not in this matrix.

Do not repeat a runtime to chase a timing window, collect performance samples,
make a prettier screenshot, or replace an unsuccessful run. An extra run needs
a newly reviewed matrix. A failed or cancelled runtime consumes its allotted
attempt. Validate, Save-as, recipe creation and Workspace previews must remain
zero-musicWorker authoring operations; confirm that from their pinned owners
before launch. No second render or live runtime-cancellation attempt is allowed.

Use the bridge's frozen limits: 64 KiB request body, 128 operations, 8 sessions,
15 draft actions, 8 generations, 256 MiB working tree, 8 MiB combined child
logs, 8 MiB WAV, 300 s author/preview timeout, 180 s runtime timeout and 1 s
termination grace. Reserve 56 MiB before heavy operations. The 256 MiB bound is
checked at admission, periodically and after completion; it is not an OS-enforced
hard disk quota. Preserve partial outputs and logs. Never clear a lock or
declare cleanup successful when process custody is unknown.

## Layer 1: pure and local-filesystem Node tests

The prepared suite has **64 cases**: 21 filesystem/value safety, 15 HTTP/body
protocol, 17 startup/command/preview schema and 11 admission/artifact tests.
All 64 were prepared without execution. The preparation owner has frozen these
files and stopped writes; execution results must be recorded separately.

Run the frozen `tests/*.test.mjs` list using Node's native TypeScript stripping
and built-in `node:test`, serially. For a Node release that requires the flag,
use `--experimental-strip-types`; do not install a package/transpiler to hide a
version mismatch. Example command shape, to be finalized by the owner:

```sh
BUGU_EDITOR_TEST_ROOT="$EVIDENCE/node-fixtures" \
  node --experimental-strip-types --test --test-concurrency=1 \
  tools/sme_web_editor/tests/safety.unit.test.mjs \
  tools/sme_web_editor/tests/protocol.unit.test.mjs \
  tools/sme_web_editor/tests/schema.unit.test.mjs \
  tools/sme_web_editor/tests/operation.unit.test.mjs
```

Retain the exact command, exit code, full stdout/stderr and generated fixtures.
Do not infer passed tests from source inspection or a syntax-only check. The
fixtures do not touch registered original project/media files. One `/usr/bin/mkfifo`
invocation creates a local FIFO fixture; it does not start any Bugu executable,
network socket, device or audio worker. Pin availability in the freeze; absence
is an explicit setup failure, not an implicit passing skip.

Coverage required:

- Exact startup fields, strict numeric port, bounded collection sizes, unique
  IDs, canonical launch paths, executable pins and disjoint fresh output root.
- Exact Host and Origin; absent/incorrect/non-ASCII/duplicate token; write
  Origin requirement; cross-site Fetch Metadata; unsupported methods/routes.
- JSON object-only bodies, exact media type, no encoding, declared and streamed
  64 KiB bounds, malformed JSON and invalid/unknown fields.
- Identifier/name/revision/hash boundaries; component containment; symlink leaf
  and ancestor rejection; FIFO rejection before blocking open; nesting limit;
  byte bounds; deterministic content seals; read-only source preservation;
  exclusive output writes and distinct captured inodes.
- Mutation revision conflicts, identical request retry versus changed-content
  reuse, single admission before asynchronous work, no duplicate job, closing
  and session locks, unknown-custody lock retention and stale output denial.
- Genuine preview schema/hash/revision linkage, fixed scene/layer shape,
  authored IDs, media path constraints and refusal of publication claims.

Only tests invoking exported production helpers count for pure coverage.
Source-string assertions and a copied model of the bridge are not substitutes.
If a production seam is unavailable, mark that row pending for a bounded real
integration check. Any future stub-executable checks must be separately named
**supervision tests, not genuine audio**, and separately frozen; none are
included in this plan's default execution command.

Explicit gaps after the pure suite, even if all 64 pass: actual startup's fresh
directory and input/output disjointness checks; socket Host/Origin enforcement
through the supported preview route; closing-server behavior; production
session-lock wiring; executable spawn, timeout, cancellation and process-group
reaping; actual input preservation across authoring and runtime; real CLI
publication/diagnostic receipts; and every visible browser flow below. The
pure gate poison test proves retained admission state, not successful cleanup
of a real child process. No test stub executable or audio runtime is launched.

The owner-preflight matrix separately includes three Zig compilations (new
preview, new 10-case root, existing 12-case edit root), strict TypeScript,
these Node tests, web build, then the two Zig test roots. Those stages are not
executed or represented as passed by this preparation deliverable.

## Layer 2: actual Chromium with genuine CLI and Workspace

Use normal visible controls and inspect the current page after interrupted and
repeated actions. Record operation IDs, session revisions, draft/project/plan
hashes and relevant receipts alongside screenshots. Keep launch tokens out of
screenshots and shared logs; never embed them in query parameters. A successful
click is not evidence of a completed operation.

Current frontend locator inventory, to confirm against the frozen build:

- Project/open: `#project-select`, `#open-project`.
- Layers: `.track-card[data-layer-id]`; accessible name includes scene, track
  and sound, with `aria-pressed` and visible A/B selection marks.
- Edit/history: `#swap`, `#undo`, `#redo`.
- Save-as: `#save-as`, `#save-dialog`, `#save-name`, `#cancel-save`,
  `#confirm-save`.
- Dirty prompt: `#confirm-dialog`, `#confirm-proceed`; the Stay button is named
  `留下继续编辑`. Escape must have the same outcome as Stay.
- Validation/build: `#validate`, `#build`, `#cancel-operation` (shown only for
  cancellable active operations).
- Audio: `#audio-player` uses native controls; `#stop-audio` explicitly stops.
  Exercise native Play/seek/pause visibly rather than faking audio events.
- Recipe: `#new-project`, `#create-dialog`, `#recipe-select`, `#create-name`,
  `#confirm-create`, `#cancel-create`.

1. **Open original.** Open a registered original project. Confirm four scenes
   with four layers each, readable authored names and sound mappings, clean
   state, no prior validation claim, and disabled Undo/Redo. Capture the initial
   scene grid plus the genuine preview receipt and original content seal.
2. **Select across scenes and swap.** Select two distinct layers in different
   scenes. Record both sound IDs and perform one swap. Wait for the actual
   Workspace result; only those assignments swap, revision increases, dirty
   state appears and Undo becomes enabled. Capture both selected layers and
   the updated sound labels.
3. **Undo and redo.** Undo restores the exact initial mapping and Redo restores
   the swapped mapping. Verify revisions, dirty state and enablement from the
   real snapshots. These are three draft actions total, not three independent
   mock responses.
4. **Dirty dialog Stay.** Request another project/open action while dirty. Select
   Stay. The active project, draft hash, revision, selection and pending intent
   stay coherent; no unrelated operation or history change occurs. Capture the
   dialog and post-dismissal state.
5. **Dirty dialog Discard.** Repeat the open intent and select Discard. The
   selected project opens cleanly without publishing a branch or modifying the
   original. The prior unsaved draft is not presented as current.
6. **Bad name and recovery.** Create a dirty draft and attempt Save-as with a
   path-like/blank/overlong name. No save job should start. Show an actionable
   error, correct the name and verify the dialog remains usable. Cancel the
   dialog once and check focus, history and enabled controls; save later in
   step 9 using the corrected name.
7. **Repeated click and request retry.** On one mutation, exercise the actual
   double-click/repeated-click path while the first job is pending. There must
   be one admitted job and one revision change. Separately replay an identical
   request ID/body at the transport seam and verify the same operation ID;
   changed content with that ID must conflict without a second job. Record
   receipts rather than relying solely on a disabled button.
8. **Validate cancellation.** Start Validate and select Cancel while its real
   operation is running, if a genuine cancellation window exists. Wait for the
   terminal cleanup result before enabling mutation controls. No validated
   badge or playable artifact may be published for cancelled work. If it
   finishes first, report the cancellation row as not established and retain
   the receipt; do not slow/replace the executable or rerun unboundedly. This
   is not musicWorker cancellation unless runtime entry is actually proven.
9. **Save-as new branch.** Save the dirty draft under the corrected name. Wait
   for genuine edit/publication and reopened-preview receipts. Confirm the new
   branch identity, clean state, reset history, incremented generation, correct
   sound mappings and unchanged original tree seal. Reopening the original
   must still show its original mappings.
10. **Build real WAV and play/seek/pause.** Return to the saved branch and make
    the single Build/Render attempt, including repeated-click lock checking
    without admitting a second job. Confirm bundle inspection,
    runtime result, WAV SHA-256, nonempty PCM, worker joined, session closed,
    provider destroyed and resource cleanup. Use the real audio control to
    play, observe advancing time, seek to a different timestamp and pause.
    Capture player duration/position and controls. Browser playback is not
    physical audio-device qualification or proof of audible quality.
11. **Old audio becomes stale.** Start playback, edit the branch, and observe
    playback stop and the old source clear or become unavailable. The old
    artifact URL must return the production stale-artifact rejection, not the
    previous WAV. Confirm no stale asynchronous fetch restores it. Do not run
    another build just to restore a playable screenshot.
12. **Recipe creation.** Create a fresh project using the registered genuine
    recipe and a valid name. Verify the actual creation receipt, new project
    identity, fixed four-scene shape and selectable layers. Verify recipe and
    source-media seals are unchanged. No build is required for this row.

Live musicWorker cancellation is deliberately not exercised. The supervisor's
bounded cancellation implementation and pure unknown-custody lock tests must
not be described as a successful live runtime-cancellation test.

Use a second session only as necessary for original-versus-branch checks. Keep
per-session actions below 15 and generations below 8. If the UI/API budget or
working-directory reservation prevents the remaining rows, preserve that state
and report the blocker; do not delete logs/candidates to manufacture capacity.

## Evidence and final result

Retain a per-row result of passed, failed, blocked or not run, with exact source
identity, operation/session IDs, raw receipt/log paths, expected/actual values
and screenshot names. Separate the pure test total, real Workspace/CLI actions,
actual runtime invocation count and browser assertions. Preserve every failed
attempt and its outputs; no replacement of the historical record.

At the end, rehash the original project, recipe and media roots, compare to
their pre-run seals, confirm the daemon and child groups are no longer active,
and inventory all evidence files with sizes and hashes. Document any tests that
became stale after a code change. Do not combine historical performance or
device evidence with this functional slice to imply new qualification.
