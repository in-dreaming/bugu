# Explicit recovery across local service processes

Status: bounded implementation, not power-loss durability or automatic crash rollback.

## Launch and authority

Keep every old work directory. Start a fresh local bridge with the usual new
`workRoot`, registered `projects` and pinned `executables`, and optionally set
`recoverFrom` to exactly one retired work directory. Never reuse its workRoot,
launch token, session IDs, operation request IDs, validation status or WAV artifact.
The old directory is read-only; all new receipts and copied derived projects go
into the fresh directory. There is no HTTP API accepting arbitrary recovery paths.

The recovery panel displays candidates and retained warnings. Only explicitly
choosing “从上次服务恢复” submits a new preview-only restoration. The actual shared
Workspace preview replays the bounded edit plan and must reproduce the saved
SHA, dirty flag and generation. Its final save marker remains inert in preview.
The restored session starts a fresh server revision while retaining its document
edit history. It must be explicitly validated or saved through the normal flow.
No restore calls the author publisher or runtime consumer.

Old browser tabs holding an unknown pending request remain fail-closed. Use the
new launch address in a new tab for explicit disk recovery; do not erase the old
request to force a retry. The old request body remains preserved by its tab.

## Persistence and rejection rules

- `owner.json` binds the restart schema and random server instance. Each session
  has a versioned `.restart.json` with source seal, baseline hash, bounded plan,
  expected draft hash and SHA of its companion session snapshot.
- A successful close writes an instance-matching `shutdown.json` only after the
  server stops and process custody is not poisoned. Without that marker, a live
  or permission-inaccessible owner PID blocks import. PID reuse may conservatively
  block a genuinely dead owner. No unsafe override exists in the HTTP API.
- Snapshot/envelope mismatches, disagreement with latest operation receipts,
  unsupported schemas, malformed states, missing operation receipts and metadata
  changes fail closed. Older unversioned work directories are preserved but not
  silently migrated.
- Running/interrupted operations, unknown custody, and unconfirmed final receipts
  block candidate replay. The system never resumes or republishes an old job.
  Unknown or retained publication remains visible even when a completed prior
  draft can be restored. These warnings carry forward in `imported-recovery.json`.
- Original projects must be explicitly registered at launch and match the old
  source seal and baseline hash. Derived projects must be under the prior owned
  operations root; restore captures an unchanged private copy into the new owned
  operation directory. Restoring the copy permits another process transition
  without reaching recursively through unregistered recovery roots.
- Paths reject symlinks component by component. The old root must be mode 0700 and
  owned by the current OS user. Metadata is bounded by the existing 8-session and
  128-operation limits, 128 KiB per file, and 4 MiB aggregate. Source checks retain
  the 20 MiB input bound and normal 256 MiB new-work accounting.
- This remains a cooperating-local-writer protocol, not hostile-writer filesystem
  CAS. File fsync plus rename does not fsync directory metadata. Machine power
  loss, storage-controller durability, multi-file atomic transactions and hostile
  concurrent writers are explicitly unqualified. An idle-process SIGKILL test is
  not a power-loss test or a test of termination during an active native child.

## Validation scope

Production parser and catalog tests cover owner/format/path/revision boundaries,
unknown publication, interrupted custody, torn snapshots and stale receipts.
Minimal-DOM tests execute the production frontend and prove explicit-only restore
and disabled unresolved candidates; they are not real-browser evidence.

The separately retained process harness starts genuine Node server processes
with distinct PIDs and tokens and uses the genuine GNU baseline preview executable.
It covers dirty gain and complete-track exchange with undo/redo → stop → explicit restore → second process restore, exact
request-ID retry, external-source conflict, idle-process SIGKILL, and isolated
synthetic unknown-custody rejection. Synthetic receipts are clearly separate from
real receipts. It performs no publishing, runtime rendering or Music Worker work.

Reproduce the explicit process integration check (the evidence directory must not
already exist):

    node tools/sme_web_editor/tests/restart.integration.mjs FRESH_EVIDENCE_ROOT TOOL_PINS_JSON SOURCE_PROJECT

`TOOL_PINS_JSON` contains the `executables` object with verified author, preview
and runtime pins. The check uses preview only. `SOURCE_PROJECT` is copied into
an isolated fixture before any conflict injection. The integration worker helper
is not a server launch entry point for ordinary users.

Real-browser checks separately observed candidate discovery with zero jobs,
explicit restoration of the -12 dB dirty draft, and refresh-persistent warnings
with a disabled restore button for an isolated synthetic unknown-custody input.
They do not prove a real interrupted native publication was recreated safely.

## Real write-window process failure injection

The explicit test harness also supports:

    node tools/sme_web_editor/tests/restart-fault.integration.mjs FRESH_EVIDENCE_ROOT TOOL_PINS_JSON SOURCE_PROJECT

Only the test child wraps the actual filesystem rename function. It uses an IPC
barrier immediately before or after the actual atomic rename, after the normal
temporary-file write and file sync. The parent sends SIGKILL to that process.
There is no production launch option or HTTP fault-injection control.

Eight real kill windows cover both sides of the session snapshot rename, restart
envelope rename, terminal operation receipt rename, and publication-intent marker
rename. All incomplete windows retain an unresolved operation and block explicit
replay without creating any job. Once the terminal receipt has been renamed,
explicit recovery restores the new -24 dB draft, never the old -12 dB draft.
A further restart retains the unresolved warnings. Original input and previous
work-root bytes are checked unchanged after every recovery.

The independent publication marker is part of the recovery fingerprint. Its
warning survives death before the operation envelope can record it. Neither
receipt suppresses warnings in the other. The publication-intent barriers occur
before the author process is invoked; these cases deliberately create no published
output. They do not simulate killing an active native author or its descendants.
The marker's temporary pre-rename bytes are not treated as a completed intent.

This establishes process-kill behavior at file-rename transaction boundaries,
not sudden power-loss durability. Parent directories are still not fsynced.
The original startup failure in the first harness attempt (frontend not yet built)
is retained separately from the successful eight-window run.

## V2 track-membership recovery

New restart envelopes persist the protected project's planSchema explicitly.
The plan's schema must match it. Legacy envelopes without planSchema are accepted
only as V1; they cannot implicitly upgrade to V2. Both registered originals and
copied derived branches must independently derive the same capability from the
protected scene-author metadata before preview runs.

V2 replay accepts complete add_track and remove_track payloads with no unrelated
payloads or extra fields. Add requires an integer expected track count from one
through three. V1 still rejects membership edits. The normal preview validates
the complete V2 draft, including active and available sound identity coverage.

    node tools/sme_web_editor/tests/restart-v2.integration.mjs FRESH_EVIDENCE_ROOT TOOL_PINS_JSON V2_SOURCE_PROJECT

This explicit integration creates one isolated fixture save-as to establish a real
derived branch. Recovery itself only previews and never publishes. It verifies
remove/add/undo/redo/gain through two process transitions, exact scene and available
sound state, two further transitions of a dirty derived branch, source conflicts,
and retained unknown warnings. No runtime render is performed. V1 process recovery
and the eight real write-window kill cases remain separate regression tests.


### V3 structural plans

Explicit V3 sessions preserve `split_state`, `merge_state`, `add_edge` and
`remove_edge` in addition to retarget and history actions. Each variant has an
exact same-named payload and current source hash/revision. Recovery rejects
missing, mixed or additional payloads and never upgrades V1/V2 records. Native
replay reconstructs changed states, track membership and edges; the saved
source/policy/graph/route/history identity must still match the durable binding.
All existing custody, uncertain publication, same-instance retry and retained
log rules remain unchanged. No structural action runs during discovery.
