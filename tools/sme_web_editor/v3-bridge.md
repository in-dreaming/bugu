# Explicit V3 graph bridge

V1/V2 projects and recipes retain their existing paths, protocols and controls.
Only an existing `author-spec.json` with the exact strict four-string V3 policy
selects V3. An invalid marker fails closed. Old `scene-author-v1.json` metadata,
including an unknown/V3 value there, does not upgrade a project.

V3 Web entry points are a registered native-created editable project or an
explicit fresh graph profile selected in the registered-recipe creation dialog.
The latter composes the existing native recipe creator and separately pinned
`sme-author-graph-project-v3 --operation init`, retaining both publication stages.
Omitting the profile preserves existing V1/V2 recipe creation. See
[graph creation](../../docs/sme/graph-create-v3.md) for exact profile, custody and
recovery rules. Never register a five-file compiled bundle as editable source:
it lacks the original source, complete media and replayable history.

Trusted launch configuration retains required `author`, `preview`, `runtime`
pins and may add `projectV3` and `runtimeV3`, each `{path,sha256}`. V3 registration
requires `projectV3`. Build/audio requires both V3 roles; without the runtime pin,
V3 graph editing is available but the build control is disabled. No browser input
can choose an executable, path, flags or policy.

## Native boundaries

- Open performs native `read`, verifies protected source/policy/history metadata,
  then writes an exact empty V3 plan and invokes native `preview`.
- Edit plans carry saved source, immutable policy, saved provenance and revision.
  Each retarget, split/merge, add/remove-edge, undo or redo action carries its own
  current source hash and revision.
- Native states, edges, initial state and actual default route drive the UI. The
  Web supports bounded split-state, merge-state, add-edge and remove-edge forms.
  Gain and paired source swapping require their explicit native capabilities.
  Temporary offline route selection is separate from graph editing and leaves
  the policy-default route unchanged. It cannot arbitrarily delete a state or
  its tracks, and does not dispatch legacy editing commands to V3.
- `source_dirty` identifies changed source bytes; `history_dirty` identifies
  pending commands. Undo plus redo can leave identical source while history still
  needs saving. Overall `dirty` is their union.
- Save publishes a fresh complete native editable project and immediately reopens
  it through native replay. Source/policy, generation, revision, undo/redo and
  generated route artifacts must match. No compiled bundle substitutes for this.
- Build uses native V3 compiler output and the separate V3 runtime. Before audio
  is served, bundle payloads, exact source/policy/route artifacts, manifest,
  execution phases/requests/stages/transitions, retained source inventory,
  bounded cleanup and canonical stereo PCM16 WAV are checked. These bridge guards
  are not an independent sample-by-sample PCM oracle or real-time qualification.

## Temporary offline route selection

Ordinary and exit-Cue V3 builds can select an explicit 1–9-state path beginning
at the initial state and following actual direct edges. The operation-local
plan is previewed by the native project tool, then the same captured project
and plan are built. Exact selected route, source/history invariants and native
script/provenance hashes remain mandatory. The temporary plan never enters
Save As, session history or durable recovery. See
[route audition](../../docs/sme/graph-route-audition-v3.md) for the API, audio
freshness and terminal Stop contract. Composition and Live routes remain outside
this workflow.

## Bounded structural commands

The HTTP command envelope remains `{requestId, expectedRevision, action}`.
Every structural action additionally includes `expectedSourceSha256` and
`expectedPolicySha256` from the current native draft. Exact Web action fields:

- `split-state`: `stateId`, `layerId`, `newStateId`, `newEdgeId`.
- `merge-state`: `stateId`, `expectedPredecessorId`, `expectedEdgeId`.
- `add-edge`: `edgeId`, `fromId`, `toId`.
- `remove-edge`: `edgeId`, `expectedFrom`, `expectedTo`.

The native actions are `split_state`, `merge_state`, `add_edge`, `remove_edge`,
with exactly one same-named payload. They use respectively
`{state,layer,new_state,new_edge}`, `{state,expected_predecessor,expected_edge}`,
`{edge,from,to}`, and `{edge,expected_from,expected_to}`. Each native action
carries `expected_revision` and `expected_source_sha256`. Unknown, mixed,
missing, wrongly typed or extra payload fields fail closed, including durable
recovery. V1/V2 commands and durable records never implicitly upgrade.

Split moves one existing track from a donor with at least two tracks into a
new state and creates a donor-to-new-state edge. Merge consumes only a
noninitial leaf with exactly one incoming edge, moves all its tracks into its
predecessor (at most four tracks), and removes the leaf plus that incoming edge.
Every result retains 2–8 states, 1–8 edges, 1–4 tracks per state and at most 16
tracks total. Edges cannot be self-edges or duplicate endpoint pairs. Every
state must remain reachable from the initial state. Original media is retained.

New state IDs match `[A-Za-z][A-Za-z0-9_-]{0,31}`. Native state identities also
reserve `-segment`, `-selector`, `-candidate`, `-entry` and `-exit`; a new edge
reserves `-path`. New edge IDs have at most 123 UTF-8 bytes, including room for
the five-byte path suffix in the 128-byte native identity bound. Generated and
requested identities must be unused and mutually distinct. Web checks observed
metadata; only native source replay has the complete hidden identity inventory.
The explicit four-field V3 policy, current source, undo/redo, saving, validation,
build and recovery custody rules are unchanged. Forms render only confirmed
native results, never optimistic graph/source mutations.

## Restart and faults

V3 durable sessions contain a strict V3 plan and the native graph/history/route
identity. Explicit restore first verifies the retired catalog and protected
source, then replays through native V3 preview. Source/policy/history, graph,
route, document revision and undo/redo must agree. Validation resets to `not_run`
and audio authority is cleared. Discovery does not start jobs, save, build,
publish or launch a Music worker.

Running operations, unknown process custody and unconfirmed receipts stay
blocked. An active browser request only polls its operation. An unacknowledged
pending body may be retried exactly within its admitting server instance; it is
never resent automatically across instances.

## Bounds and evidence

The Web retains its existing tighter bounds: 20 MiB total registered input,
16 KiB serialized plan, 15 pending actions, eight generations and 256 MiB owned
working directory. Native V3 supports up to 32 MiB input and 32 actions per plan;
a native-valid project outside Web bounds is deliberately rejected, not truncated.
The saved V3 authority file has the native 256 KiB bound. V3 action IDs are limited
to 128 UTF-8 bytes; the native source profile can impose tighter identity limits.

Lightweight checks: `node build-web.mjs`, `node --test tests/*.test.mjs`, pinned
TypeScript strict/noEmit. Dedicated real-tool harnesses, run only with frozen
native tools and native-created source fixtures:

- `tests/restart-v3.integration.mjs FRESH_ROOT PINS_JSON V3_PROJECT`: actual
  retarget, undo/redo across saves, source reopen, original and saved dirty
  successors through two fresh-process restarts, post-restart build/audio, idle
  SIGKILL recovery, stale audio, policy tamper and unresolved custody.
- `tests/restart-v3-fault.integration.mjs FRESH_ROOT PINS_JSON V3_PROJECT`: eight
  actual SIGKILL persistence windows around snapshot, restart envelope, terminal
  receipt and publication intent marker writes. Publication marker windows occur
  before native publisher invocation, not after native directory publication.

- `tests/restart-v3-publication.integration.mjs FRESH_ROOT PINS_JSON V3_PROJECT`:
  two additional actual SIGKILL windows after the native publisher has returned
  and a complete `saved-project` exists, before/after the observed publication
  receipt rename. Both retain the published project, verify it with native read,
  reject automatic replay/publication and preserve blocking through the next
  server generation. The report records the actual operation/publication marker
  differences rather than assuming that an observed receipt reached every file.

Together the fault harnesses cover ten process-crash windows: eight around Web
persistence and publication intent, plus two after native source publication.
They do not establish OS power-loss behavior or a crash inside native rename.

The main harness emits bundle/render/source/expected-route paths for the
separate pinned independent V3 PCM oracle. Synthetic unit receipts establish
parser behavior only; they are never native execution or audio evidence.


Structural coverage:

- `tests/state-graph-v3.unit.test.mjs` checks exact command/native variants,
  current source/policy guards, graph/identity bounds, leaf merge and safe edge
  changes, strict durable payload parsing and V1/V2 rejection.
- `tests/graph-ui.unit.test.mjs` exercises production form event handlers and
  network intents, including repeated clicks, stale forms and capability limits.
  These are UI logic tests, not browser layout or real native execution evidence.
- `tests/state-graph-v3.integration.mjs` drives the actual HTTP/native pipeline
  with split/merge/add/remove, undo/redo, saves, restart and generated audio.
  Its evidence is valid only after running against the frozen native executables.

## Per-track gain

The explicit capability-gated `set-layer-gain` command edits an existing ordinary/Cue V3 track through native source/history. It is distinct from legacy `gain` and is unavailable for Stinger/fixed-sidechain compositions. See [the contract](../../docs/sme/graph-layer-gain-v3.md).

## Paired source swap

The optional `layer_sound_swap` native capability enables the V3-only
`swap-layer-sounds` action. Both state/segment/layer/expected-sound identities
are bound in one operation; only sources exchange, never gain or membership.
Older tools and composed profiles stay read-only for this action. See
[the contract](../../docs/sme/graph-layer-sound-swap-v3.md) for exact payloads,
bounds, history/recovery behavior and validation entry points.

## Portable editable project

`portableProjectExportV3` exposes a saved ordinary/Cue project plus its current
WAV as a bounded ZIP. The cancellable `export` operation is revision/source/
policy/artifact-bound and does not mutate source or run another native render.
Its authenticated download endpoint requires a successful persisted receipt.
The archive retains media and native replay history, records saved-default and
temporary-render routes separately, and includes fresh extraction/reopen
instructions. See [the workflow and custody contract](../../docs/sme/portable-project-export-v3.md).
