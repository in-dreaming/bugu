# Unified authored timing editor v1

Status: implementation contract; no editor implementation or execution qualification is claimed by this document. This extends the source-authored timing contract, not a new curve-specific runtime profile. Existing roles remain unchanged.

## Ownership and entry

Component boundaries: native author transaction/serializer/CLI and registration; shared TS types/contracts/client command model and table UI; HTTP/config/server/recovery; independent review and acceptance. These are implementation responsibilities, not new runtime profiles.

New pinned author `authoredSceneProjectV1`, executable `sme-authored-scene-author-v1` opts into `authored_scene_author_v1`. Existing unified publisher and consumer are pinned as `authoredScenePublisherV1` and `authoredSceneRuntimeV1`; their bundle/report schemas remain unchanged. No BPM enumeration or Stinger/sidechain cross-product role is introduced.

The exact policy is the existing `bugu.sme.authored-scene-policy/v1` object with `max_regions` and `max_source_frames`; only tightening the native limits is allowed. A one-region constant project uses the same role and data model. Existing saved constant projects are not silently upgraded or opened under a different authority.

CLI (absolute project, plan and fresh output paths):

- `--operation init --project RAW --policy SAFE_RELATIVE_POLICY --output-dir FRESH_COPY`
- `--operation read --project SAVED_COPY`
- `--operation preview --project SAVED_COPY --plan ABS_PLAN`
- `--operation apply --project SAVED_COPY --plan ABS_PLAN`
- `--operation save --project SAVED_COPY --plan ABS_PLAN --output-dir FRESH_COPY`

`read`, `preview` and `apply` do not write any source-project bytes; `apply` evaluates a candidate and emits JSON only. `preview` is an author-state JSON projection, not audio playback. Actual Web Build must use the unified publisher and consumer output WAV; UI playback previews that saved Build artifact. Dirty draft audio is not enabled for the new role. The author CLI does not offer a second/bare bundle publication route.

HTTP init-copy is `POST /api/projects/:id/authored-init` with exact body `{requestId, instanceId, expectedProjectSha256, expectedPolicySha256, policyPath, name, acknowledgeNewHistory:true}`. `policyPath` explicitly selects a safe project-relative existing policy file; no assumed raw filename or silent policy creation. Registered source identity and both expected hashes must match captured bytes. No separate native check-only compile is added: durable intent, one native init compile/atomic publication, evidence verification, reopening and persisted registration form the transaction. Unknown publication is blocked, not retried with a fresh identity.

Init captures raw source, original policy and all retained media into a fresh revision-1/generation-0 authority with empty history, without modifying the raw directory. The saved policy filename is the existing `author-spec.json`, containing the exact original policy bytes. Init rejects existing `author-spec.json`, authority, history files/directory, symlinks and other special filesystem entries rather than reinitializing a saved project. Therefore the selected raw policy path cannot be `author-spec.json`. Init publication is a single custody-checked atomic transaction followed by exact reopen; there is no check-only phase or predicted native receipt. Save As appends the complete current plan to existing V3 journal history, preserving origin and revision semantics; it does not reset history. Existing 32 plan-action, 64 history-action and eight-generation gates remain.

## Atomic action

Retain V3 plan envelope and expected project/policy/provenance/revision bindings. Add exactly one action payload:

```json
{
  "operation": "set_authored_timing",
  "expected_revision": 1,
  "expected_source_sha256": "<lowercase SHA256>",
  "set_authored_timing": {
    "tempo_id": "<existing author tempo ID>",
    "loop_end_tick": 15360,
    "regions": [
      {"id":"region-a","start_tick":0,"end_tick":3840,"milli_bpm":120000},
      {"id":"region-b","start_tick":3840,"end_tick":11520,"milli_bpm":300000},
      {"id":"region-c","start_tick":11520,"end_tick":15360,"milli_bpm":120000}
    ],
    "exit_cues": [{"id":"<existing exit cue ID>","tick":13440}],
    "transitions": [{"id":"<existing transition ID>","fade_ticks":240}]
  }
}
```

The example elides repeated existing cue/edge entries for readability only: the actual request must contain every current exit cue and every current transition exactly once. IDs are author strings, not runtime hexadecimal IDs. Regions are ordered, unique ASCII IDs of 1–255 bytes (letter first, then letters/digits/hyphen/underscore), one through eight, contiguous from tick zero, with bar-aligned bounds and constant integer milli-BPM in the existing compiler domain. The loop end is explicit and equals the last region end. No caller-supplied frame fields are accepted. Unknown fields, numeric strings, fractional numbers, duplicate identities and incomplete sets are rejected.

Only `set_authored_timing`, existing `set_node_position`, `undo`, and `redo` are enabled in this first author role. Composition definitions, audio, graph membership, layer gains, Stinger parameters and sidechain gain/bypass remain unchanged. They remain visible as source-bound facts, not editable controls. Existing roles reject the new action and do not emit its marker.

All candidate edits are validated before one Document replacement. The native source Map is the only frame authority. Require unchanged actual loop frame count and unchanged 16 scene WAVs; an existing source_import with loop=null is not repaired or filled implicitly. Entry cues stay zero, first/final tempo agree, exits remain inside the final region with sufficient tail, and every authored fade maps to the existing 6000-frame overlap. Source/policy/platform/resource limits and media qualification are not loosened. Stinger WAV and both composition definition values remain byte-identical. No automatic resampling, truncation, loop wrapping, cue movement or fade retiming occurs.

The UI shows the full explicit region/cue/fade diff before Apply; applying is one undo unit. Its unapplied input buffer is distinct from native dirty state. Rejecting any action, including a late action in a plan, leaves the prior source, document_revision, plan bytes, undo/redo stacks and history unchanged.

## Draft wire

Retain `bugu.sme.web-draft/v3` common source/policy/authority/plan hashes, revisions, dirty/source_dirty/history_dirty, undo/redo, generation, states/edges/initial_state, author_layout, optional stinger_overlay/fixed_sidechain definitions and verified route bindings. Do not synthesize old constant_tempo, fixed_meter or old edit-capability markers.

Add:

```ts
authored_timing_edit: {schema: 'bugu.sme.authored-timing-edit/v1'}
authored_timing: {
  schema: 'bugu.sme.authored-timing-draft/v1';
  tempo_id: string;
  ppq: 960;
  meter: {numerator: 4; denominator: 4};
  loop_end_tick: number;
  loop_frames: number;
  regions: Array<{id: string; start_tick: number; end_tick: number;
    milli_bpm: number; start_frame: number; end_frame: number}>;
  exit_cues: Array<{id: string; state: string; segment: string;
    tick: number; frame: number}>;
  transitions: Array<{id: string; from: string; to: string;
    fade_ticks: number; fade_frames: number}>;
}
```

All frame values come from actual native source Map queries. TS checks shape, safe integers, bounds and exact ID sets, never supplies a floating-point tempo-to-frame authority. Region IDs are source author labels; region records themselves have no stable compiled key. They must not be treated as signed capability tokens.

Init preserves the exact raw project source bytes: before_project_sha256 equals after_project_sha256. Its plan_sha256 binds actual empty V3 Plan JSON produced by the existing native serializer (null optional fields omitted, no trailing newline), not a zero constant or CLI stdout. Its new authority binds the retained raw policy bytes and original media. Saved Build invokes `--project SAVED --policy author-spec.json --output-dir FRESH_BUNDLE`; overlay/sidechain inputs are discovered and verified from source metadata, without extra trigger/overlay flags.

Save/init result schema: `bugu.sme.authored-scene-edit-project-result/v1`; `compile_validation: 'authored_scene_inner'`, `runtime_qualified:false`, plus existing project_published, before_project_sha256, after_project_sha256, policy_sha256, plan_sha256, final_revision and generation. It proves source compilation/publication, not successful playback.

## HTTP integration and actual audio

Reuse commands, save-as, open and build transactions. Existing old-role draft-audition remains unchanged and unavailable to the new role. Explicit init-copy admission is separate from read/open and must use fresh output, durable intent, actual native publication facts (no precheck receipt), reopen and persisted registration before switching session. Startup recovery verifies retained evidence and never retries an uncertain publication. Save As preserves source history; failed/unknown publication cannot switch the original session or release custody prematurely.

Build requires the exact current saved source with no unapplied plan, then uses the existing authored-scene publisher and runtime consumer. Bind its real bundle, source Map witness, lifecycle report and generated WAV. Existing sound-file playback is not a generated musical preview. Optional composition is carried through the same generic path, not silently dropped.

Artifact extension:

```ts
authoredTiming: {
 schema:'bugu.sme.authored-scene-artifact/v1';
 projectSha256:string; policySha256:string; bankSha256:string;
 timingSha256:string; sourceProvenanceSha256:string;
 loopFrames:number; regionCount:number;
 overlaySha256:string|null; audioSha256:string|null; sidechainSha256:string|null;
}
```

Values are validated against actual bundle/report files and existing session/revision/plan/artifact identity. Runtime report remains runtime-execution-only; independent PCM qualification is a separate acceptance result.

## Representative acceptance, not production special cases

A: 120/150/120, each one bar, becomes 120 one bar / 300 two bars / 120 one bar. Loop ticks 11520→15360; actual frames remain268800. Every exit tick9600→13440; fade240 still maps to6000. First/final120 and original audio remain unchanged.

B: four one-bar regions120/125/150/120 become120/150/125/120. Loop15360ticks/360960frames and exit13440/fade240 remain unchanged. Both are evaluated through generic Map arithmetic, never lookup tables keyed by fixture names.

Each representative must exercise actual atomic timing edits, undo/redo, Save As, reopened history and saved Build WAV playback with independent source-derived Map and PCM checks, unchanged raw project and all17 WAV hashes. Include one-region compatibility and rejection/no-mutation checks. No new full timeline UI is required: table plus source-binding summary suffices.

Proposed main budget, pending parent execution authorization: two raw-to-author init publications and two Save As publications (four separate media-validation compiles); two saved Builds (two publisher/consumer pairs), with two independent reference/oracle pairs. Thus two runtime executions and eight main publisher/consumer/reference/oracle calls, plus four author publications and bounded read/preview/action calls. Native `preview` here means state JSON, never another audio render. Unit/probe media compiles are separately itemized. No automatic retry or full-suite loop is authorized by this document.

Excluded: Live, performance work, ramps, meter change, seam qualification, arbitrary scene control scheduling, remote pushes, media deletion, existing-role upgrades, portable/checkpoint/media replacement expansion, Windows/device or complete-SME claims.

Raw initialization and every replay/snapshot enforce the same timing-identity syntax as the editor: tempo, region, cue and transition author IDs are 1–255 ASCII bytes, start with a letter, and otherwise contain only letters, digits, `_` or `-`. Unsupported raw IDs are rejected before publication, never renamed or escaped into a different musical identity.

### Raw directory inventory

Only the generic authored role permits an absent `markers` directory. `audio` remains required, and the existing directory allowlist and special-file/symlink rejection remain unchanged. If `markers` exists, its directory and files are retained exactly. If absent, initialization and Save As do not synthesize it in either the original or the copy. Initialization, original-custody rechecks, and reopening apply this same rule; any post-capture directory addition/removal remains a protected-input change. All legacy author roles still require `markers`.
