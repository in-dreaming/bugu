# Linux local workspace launcher

This is a bounded local workflow, not an installer, native build, full SME
qualification, or production release. The existing `start.mjs launch.json`
workflow is unchanged. V2/V3 Live remain disabled by the existing server policy.
Only trusted cooperating local writers on one Linux host, boot and PID namespace
are supported for unclean process retirement. Fully clean runs can be explicitly
recovered across boots/namespaces only after matching closed/shutdown/owner checks.
Symlink checks and identity rechecks are not hostile-writer CAS.

## Prepare existing trusted inputs

Use Node >=24.3 on Linux. Run `npm run build` in `tools/sme_web_editor` using the
same Node runtime that will launch the editor. Build is dependency-free frontend
type erasure, not native compilation. `check` compares generated JavaScript with
that exact transform; after a source/runtime change rebuild explicitly.

Prepare a private mode-0600, current-user-owned JSON seed with exactly these fields:

```json
{
  "executables": {
    "author": { "path": "/trusted/bin/author", "sha256": "<trusted lowercase SHA-256>" },
    "preview": { "path": "/trusted/bin/preview", "sha256": "<trusted lowercase SHA-256>" },
    "runtime": { "path": "/trusted/bin/runtime", "sha256": "<trusted lowercase SHA-256>" }
  },
  "projects": [{ "id": "demo", "name": "Demo", "path": "/trusted/projects/demo" }],
  "recipes": [],
  "port": 0
}
```

The placeholders are not executable configuration. Supply your already trusted
native build paths and pins, and existing project/recipe paths. All optional
executable capabilities accepted by the existing launch parser are accepted.
`recipes` and `port` are optional. Each recipe is `{id,name,path}` with a file path.
No executable, project, asset, secret, token, or credential is copied. Only these
validated configuration fields are saved as private setup metadata. `workRoot`,
`recoverFrom`, and unknown fields are rejected rather than silently repurposed.
No hash of an arbitrary executable is manufactured to establish trust.

All paths must be absolute, canonical and free of symlink components. The new
workspace must not exist, must have an existing parent, and must be disjoint from
registered inputs, binaries and frontend assets. Initialization creates a 0700
workspace and 0600 metadata. Existing incomplete initialization is never repaired
or overwritten automatically. Review it and choose a fresh workspace path.

## Commands

From `tools/sme_web_editor` (or use absolute `workspace.mjs`):

```sh
node workspace.mjs init /absolute/workspace --config /absolute/seed.json
node workspace.mjs check /absolute/workspace
node workspace.mjs list /absolute/workspace
node workspace.mjs start /absolute/workspace
```

`npm run workspace -- ...` is equivalent. `check` reads configuration, verifies
Linux/Node support, ELF bytes, explicit SHA-256 pins and execute access, scans
bounded project/recipe input trees, and checks frontend availability/freshness.
It does not write workspace files or invoke a native executable. It is structural
preflight, not semantic validation of all project assets by a native compiler.
Trusted source inputs can change between runs; they are reread, not permanently
frozen by init. Pins must still match. Metadata is trusted private local state,
not a cryptographically sealed configuration store.

Every start creates a unique `runs/UUID` with `launch.json` and a fresh server-owned
`work/`. Each run retains a private `configuration.json` containing its effective
seed, executable pins, launcher/server source hashes and frontend hashes, so later
setup edits cannot rewrite the recorded launch configuration. The console prints origin, run ID and the private `work/launch-access.json`
location, never the token. Open the `url` from that file locally in a browser;
its URL fragment is a bearer capability, so do not paste it into shared logs.
No browser is opened automatically. Ctrl-C/SIGTERM awaits server closure, verifies
its shutdown marker, removes only the exact owned handoff, and archives the lease.
A missing shutdown marker, altered handoff, or cleanup failure retains ownership
and evidence. All receipts, prior runs and archived leases remain on disk.

## Explicit recovery and failed launches

```sh
node workspace.mjs list /absolute/workspace
node workspace.mjs start /absolute/workspace --recover EXACT_RUN_UUID
```

`list` prints exact IDs, retained/closed status, and selected recovery source.
“Retained” does not mean recoverable or safe to replay. No newest-run selection
or automatic restore occurs. Selecting an older run exposes its recovery catalog;
the editor still requires an explicit restore choice. Startup never launches a
native job. Intermediate new runs do not discard access to older un-restored runs.
The server retains its original fail-closed checks for interrupted native custody,
unknown publication, invalid metadata and changed sources.

A second start fails while `active/` exists, including partial startup metadata.
After SIGKILL or a failed startup with complete lease metadata, wait until the
owner has actually exited, then explicitly archive its lease:

```sh
node workspace.mjs retire /absolute/workspace EXACT_RUN_UUID
node workspace.mjs start /absolute/workspace --recover EXACT_RUN_UUID
```

`retire` requires matching boot/PID namespace and an ESRCH response for the recorded
PID. A running PID, PID reuse, EPERM, unreadable/malformed lease, foreign namespace
or new boot blocks retirement. Unclean recovery has the same scope restriction;
a complete identity-matching clean close permits read-only recovery after reboot. It never kills a process or deletes old evidence.
A serialized `maintenance/` guard prevents concurrent reclaimers from moving a
new lease. An interrupted maintenance operation or missing/partial lease is
unknown and has no force/unlock override. Preserve that workspace for inspection;
use a new independently initialized workspace rather than deleting locks. Failure
before a server work directory exists cannot be selected as a recovery source.

Single-host process-exit checks do not prove safety across PID namespaces. This
workflow is not distributed locking, crash rollback, machine-power-loss durability,
or filesystem transactionality. Interrupted native custody remains unresolved
until the existing server's explicit recovery checks accept it. Nothing silently
resumes operations or promotes stale validation/build results.

## Tests

`node --test tests/workspace.test.mjs` covers strict seeds and paths, pins,
permissions, input/output conflicts, read-only check, missing/stale frontend,
concurrent ownership, clean restart and older-run selection, partial startup,
explicit dead lease retirement, handoff failure, and sanitized error logs.
Its ELF fixture is `/usr/bin/true` and is never run; these unit tests are not
native SME acceptance. Admission is bounded to 4096 retained runs; use a new
workspace rather than deleting receipts when that limit is reached. Genuine native process acceptance is a separate harness.
