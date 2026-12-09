# Durable audition route notebook plan

Baseline: 41d48e4aa05972c56eae9931280840e1d0fb1010, clean source.

## User outcome

Keep up to four named audition routes in a small local JSON file and explicitly
restore them after refresh, reopening, Save-as or a checkpoint copy. Imported
routes are reviewed against the current graph before joining the temporary
shelf. Import does not select a route, replay audio, upload a file, mutate the
project, or change its default route. This is a separate route notebook, not
project persistence or an audio reproducibility receipt.

## Boundary and invariants

- Ordinary, exit-Cue and supported constant-tempo V3 graphs only; existing
  Stinger/sidechain and capability restrictions stay intact.
- Exact ordered state/segment and edge identities, initial state, policy and
  timing profile must match. Tuning gains, sounds, layout or Cue exit ticks may
  differ; preview explains that auditions use current values and current hashes.
- Bounded strict versioned JSON, 32 KiB maximum, four named paths, zero to eight
  real hops, repeated occurrences retained. No arbitrary URLs or file paths.
- Preview, explicit append-only confirmation, cancellation, duplicate/conflict
  feedback; no overwrite or partial import. Current source identity is rechecked
  after async file reads and before confirmation. Busy, disconnected, modal,
  lock, capability loss, reset and detached controls cannot import stale data.
- Export contains route IDs and origin hash, never media, credentials, project
  paths or audio proof. Object URLs are revoked on replacement and teardown.

## Frozen validation plan

1. Production helper and synthetic-DOM tests for happy, invalid, interrupted,
   repeated and stale flows; generated JS follows the production transform.
2. Strict TypeScript check with the retained web-toolchain, one web build, and
   one full Web test command with concurrency 2 and bounded HTTP diagnostics.
   Do not overlap heavy/native work. Stop on a gate failure, preserve logs and
   revise the plan before a correction rerun; never increase timeout limits.
3. Native invocation allowance: zero. Existing route request/build protocols
   are unchanged. The DOM tests must assert current request binding and no
   implicit operations. No browser retry given the unchanged control blocker.
4. Preserve early and final local commits, tested delta patch and bundle from
   41d48e4, raw logs and compact evidence. No push, native compilation, old-kit
   edits or cache removal. Read back the compact Space delivery when supported.

Actual browser/device, independent PCM mix, GPU/Windows, cross-machine and full
SME qualification are not part of this slice. Historical HTTP causes remain
unresolved.

## Focused gate continuation 1

The first focused run completed 97/98 (exit 1). The delayed-read/destroy row
correctly removed the entire component; the new assertion then attempted to
read its absent bookmark list. Preserve focused-01 unchanged. Correct only that
post-destroy assertion to inspect the empty host, then run the same 98-test
focused gate once. No production change, timeout extension or native invocation
is justified by this harness failure. Other stages have not run yet.

## Completed bounded execution

Focused continuation passed 98/98. Strict TypeScript and the production Web
build passed. The one full Web run passed 1463/1463 at concurrency 2 with the
bounded diagnostic preload and unchanged timeouts. The generated production
JavaScript component also completed seven local JSON file round trips, ordinary,
Cue and each supported constant BPM, with a synthetic DOM and zero HTTP/native
calls. This supplemental stage was frozen separately before execution.

The attempted pre-full-suite commit included an intentionally ignored generated
JavaScript path, so git refused that add/commit chain. No generated assets were
force-added. The full run's input was still frozen by a complete staged/tracked
source hash manifest and generated-JS addendum; both were checked unchanged
after the run. The implementation commit is made from these tested bytes with
this final record. This was a checkpoint-command warning, not a test failure.
