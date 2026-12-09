# Bugu offline authoring kit (host-targeted Linux development profile)

This is a bounded, local authoring workflow, not the full SME/R23-A release,
SDK/device qualification, browser certification, performance result, or V2/V3
Live support. The kit deliberately omits the Live executable. No Git, Zig,
source baseline, npm install, network download, or hand-written seed is required
on the consumer machine. This is a **host-targeted Linux x86_64 development kit**,
not a generic x86_64 binary distribution. Linux x86_64 with glibc 2.36 or newer,
the standard `/lib64/ld-linux-x86-64.so.2` loader, and the **exact Node version in
manifest.json** are necessary but not sufficient for compatibility.

Retained native build commands omit explicit target and CPU settings; Zig
standard target options default to the native CPU. No generic CPU instruction
set baseline or cross-machine compatibility has been verified. Directory
relocation and authoring workflow qualification, once acceptance passes, cover
only the qualification host. Verification checks bytes, ELF identity and stated
prerequisites; it does not establish CPU compatibility or every runtime dependency.

## Native build and platform admission

The platform contract admits only `libc.so.6` and
`ld-linux-x86-64.so.2`, with no RPATH/RUNPATH and no required GLIBC version above
2.36. A tool that adds `libm.so.6` is rejected even if that library exists on the
build machine. Do not edit a manifest, relabel a Debug build, or widen this
allow-list merely to package a binary.

Native provenance is per executable role, not inherited from the editor's
commit. Build with an explicit `-Doptimize=ReleaseSafe` and retain the compiler
identity, exact source/dependency inputs, compiler response arguments, actual
exit and full build log alongside resulting hashes and ELF inspection. A cached
compile check is not a fresh build; preserve its original build evidence and
exact pin. `stemCheckV1` aliases the author executable and is not a separate
build target. Install candidate tools into a separate prefix so existing kit
pins and historical archives remain intact.

Changing a tool pin creates a new distribution. Portable project archives bind
their exact tool hashes and are not silently migrated: use their matching kit
for a roundtrip, or create a new project through the new kit's supported inputs.
Runtime handoffs separately require the exact recipient runtime pin. A newer
editor or successful integrity check does not override either requirement.

## Trust and placement

Obtain the distribution and its expected checksum from a trusted channel and
check that checksum before executing its JavaScript. The unsigned manifest's
hashes detect accidental corruption; they are not cryptographic publisher proof.
Native binaries are copied byte-for-byte without stripping or rebuilding,
preserving their exact pins. ELF debug strings may retain original build paths;
these are not runtime file dependencies. Distribution text metadata and
configuration are sanitized and raw logs are excluded, but the kit is not
promised to be path-free across binary bytes.
The filesystem contract assumes trusted cooperating writers, not hostile-writer
race resistance. Do not share private workspace files or launch handoffs.

Extract/copy the entire kit to its final canonical, non-symlink location **before
initialization**. Kit and workspace must be disjoint; the workspace must be a
fresh path whose parent exists. Keep the kit intact and unchanged. Commands do
not modify the kit, regenerate frontend assets, download dependencies, open a
browser, or launch native processing jobs automatically.

## Quick start

Substitute the real absolute paths below. Commands can run from any directory.

```sh
node /absolute/bugu-kit/kit.mjs verify
node /absolute/bugu-kit/kit.mjs init /absolute/private-parent/my-bugu-workspace
node /absolute/bugu-kit/kit.mjs check /absolute/private-parent/my-bugu-workspace
node /absolute/bugu-kit/kit.mjs start /absolute/private-parent/my-bugu-workspace
```

`verify` checks every manifest file, executable pin, runtime/platform requirement,
and generated frontend consistency. `init` derives pins and registered starter
projects from that verified manifest, then exclusively creates private 0700
workspace directories and 0600 metadata. It does not create an external seed.
`check` is read-only and launches no native executable. `start` prints a loopback
origin and the path to a private launch handoff. Open the URL from that private
file locally. The URL contains a secret; do not paste it into shared logs.

The ordinary and Cue starters include media with retained MIT license
declarations; rights have not been independently verified. They support
immediate inspection and editing. Use the editor's explicit actions for project selection, media,
editing, initial states, custom routes, saving/checkpoints, quality and timeline
inspection, or runtime export. Creating a new user-media project still requires
the editor's bounded 16-stem inputs. Native jobs are only explicit editor actions.
See the kit licenses and manifest for starter provenance and scope.

## Stop, restart and recover explicitly

Ctrl-C requests ordinary shutdown. A new `start` creates a fresh retained run;
it does not restore an earlier edit session automatically.

```sh
node /absolute/bugu-kit/kit.mjs list /absolute/private-parent/my-bugu-workspace
node /absolute/bugu-kit/kit.mjs start /absolute/private-parent/my-bugu-workspace --recover EXACT_RUN_UUID
```

Recovery chooses a retained source only; restore still requires explicit
selection in the editor. Repeated start while an owner exists fails closed.
If a process crashed, preserve all metadata and confirm that the owner exited.
Only then use explicit `retire ABS_WORKSPACE EXACT_RUN_UUID`. It cannot retire
an active/reused PID or cross an uncertain boot/PID-namespace boundary. There
is no force, lock stealing, process killing, or automatic cleanup command.

Interrupted/partial initialization is never overwritten or resumed. Preserve
that directory and use a fresh workspace path. Interrupted maintenance or
unknown shutdown custody also remains blocked, preserving evidence.

## Binding and relocation limits

Each workspace records its exact kit location, manifest digest and derived
configuration. A moved/copied/replaced kit cannot silently take over it, even
when the old kit still exists. Restore its original intact kit at the original
location, or initialize a separate workspace against the new distribution.
Existing runs and recovery sources are not migrated by this kit. Do not edit
workspace metadata or leases to bypass a failure. An old generic workspace
without kit binding is not silently adopted.

Keep source projects, original logs, checkpoints, runtime exports, verification
artifacts and backups. This launcher never deletes them. For detailed ownership,
recovery and permission behavior, see `docs/local-workspace.md`.

## Receive a runtime handoff

Use `inspect-handoff ABS_ZIP EXPECTED_SHA256` for read-only admission or
`reproduce-handoff ABS_ZIP EXPECTED_SHA256 ABS_NEW_OUTPUT` for explicit offline
reproduction. Both verify the complete kit and use only its pinned runtime. The
sender's verified editor download displays the full ZIP digest. No manual unzip
or WAV comparison is needed. See the handoff guide at `tools/sme_web_editor/docs/runtime-handoff.md` in source
or `docs/runtime-handoff.md` in the kit for exact limits, retained failure
evidence and the required success receipt.
