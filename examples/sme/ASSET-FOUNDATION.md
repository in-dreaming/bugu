# TASK-020 authored asset foundation: Lantern Circuit

This is a source-only subartifact of the complete SME demo. TASK-020 remains
TODO/in-progress; this foundation does not satisfy its complete-demo definition.
It starts at source prerequisite
`0d1afa49b2a4a054c63c5d1f32da708f6543401d` and changes only this example's new
asset-authoring files. The existing `early_runtime_slice.zig` is unchanged.

## Original musical material

Lantern Circuit is a four-bar, 120 BPM, 4/4 minor-key miniature with four separately
authored arrangements. Every state has four independent synchronized mono stems:

- **Harmony:** voiced chord progressions with shaped attacks/releases. Explore
  uses open minor-seventh colors; tension uses closer add-nine/diminished colors;
  combat uses short chord strikes; dialogue leaves more space.
- **Bass:** root/fifth motion, a displaced repeated ostinato, octave eighth-note
  movement, or long low notes, depending on state.
- **Motif:** original answering mallet phrases, displaced bell notes, a denser
  rising/falling lead, or sparse high notes.
- **Percussion:** deterministic synthesized kick, snare, tom and hat envelopes,
  with different rhythmic patterns and densities for each state.

All sixteen loop stems have frame zero on the same downbeat, 384,000 frames
(eight seconds) at 48 kHz, and signed 16-bit mono PCM. A sixteenth note is exactly
6,000 frames; a bar is 96,000 frames. Original note/rhythm/velocity data is in
`assets/score.json`, in MIDI pitches and sixteenth-note positions/durations.
This is a scored piece with chord changes, motifs, bass motion and percussion,
not one test oscillator copied across layers.

Two one-bar fill sources and a two-beat stinger are also generated. These are
reserved source material; they are deliberately not wired into this first
project. The dialogue arrangement is underscore, not speech. An actual dialogue
source/trigger and its real signal-sidechain demonstration are still required.

## Reproduce and verify

Use an existing Python 3.11 or later installation. Only its standard library is
used; do not install packages or download sounds. Run from the repository root:

```sh
python3 examples/sme/assets/generate.py --output-dir examples/sme/audio
python3 examples/sme/assets/test_assets.py
python3 examples/sme/assets/verify.py --audio-dir examples/sme/audio --regenerate --report /tmp/sme-asset-report.json
```

Generated WAV files are intentionally untracked under the repository's existing
WAV ignore rule. A fresh checkout must run generation before checking or using
the author project. The tracked source is sufficient to reproduce every byte;
no historical executable, build cache or compiler output is used. The generator
does not remove unrelated files. Verification rejects a missing, changed or
unlisted file in the audio directory.

The authoring filesystem contract also requires a real `markers/` directory.
`markers/README.md` preserves it in Git and the package, even though this project
authors its cues and source loops directly in TOML. The initial `f862c134` source
edition omitted that directory; the actual CLI rejected it with
`project.MissingProjectDirectory` (CLI exit 3). This correction supplies the
required project layout without changing the compiler or relaxing validation.

PCM uses integer phase accumulators, integer envelopes, an integer rational
oscillator table and explicitly seeded xorshift percussion noise. Pitch constants
are fixed integer millihertz; WAV headers and sample byte order are explicit.
There is no floating-point synthesis, wall-clock seed, platform random generator
or external DSP dependency. Two-millisecond edge microfades preserve the common
grid and bound the loop-join value and slope. This promises byte regeneration
from the specified code, not a claim that all platforms have been executed.

The verifier reads the actual WAV files and checks format, hashes, exact length,
non-silence per bar, PCM clipping, RMS, DC offset and loop-join continuity. It sums
the actual four stems to check unity-gain mix headroom; checks all six stem pairs
per state for near-identity; and checks all six state-mix RMS differences. With
`--regenerate`, it renders again in a fresh temporary directory and compares all
nineteen WAV files byte-for-byte, plus the generated asset manifest and project.
Metrics are measured from source PCM, never fixed expected runtime output.

Numerical distinctness supports the intended instrumentation; it is not a human
listening assessment. The verifier is also not Bugu's production audio-quality
scanner. It does not measure LUFS or reconstructed true peak and cannot replace
the real importer/scanner's quality gate.

After an intentional score or generator edit, regenerate the committed metadata,
then refresh the bounded source package inventory and rerun verification:

```sh
python3 examples/sme/assets/generate.py --output-dir examples/sme/audio --write-metadata
python3 examples/sme/assets/verify.py --audio-dir examples/sme/audio --regenerate --write-package --report /tmp/sme-asset-report.json
python3 examples/sme/assets/verify.py --audio-dir examples/sme/audio
```

`--write-metadata` updates only the new `LICENSES/assets.toml` and `project.toml`.
`--write-package` updates only `package-manifest.json`. Review those diffs; these
options intentionally refresh trusted source hashes, rather than approving an
unexpected asset change. The generator/score hashes are themselves bound by the
asset inventory. Neither operation compiles or launches Bugu.

## Source/v1 project boundary

`project.toml` uses the existing `bugu.music.source/v1` fields, based on
`tools/sme_compiler/schema.zig` and `src/assets/music_schema.zig`. It contains:

- Four states, each with a fixed selector and one four-layer resident segment.
- Sixteen distinct source sounds, each bound to its actual WAV hash, sample rate,
  layout and source loop through the existing `source_import` declaration.
- One four-bar constant-tempo map, an existing mono music bus, and entry/exit cues.
- A direct hard-cut authored-exit cycle: explore → tension → combat → dialogue →
  explore. The source path is explicit; planned/executed transitions are untested.

The existing transitions capability also requires a nonempty `fills` table.
Each direct edge therefore has an explicit zero-step route with matching source
exit and target entry. This schedules no intervening fill audio and does not
claim multi-fill execution. A real full-validate attempt on the earlier direct
declarations returned `pipeline.MissingRequiredTable`; these zero-step source
routes satisfy that existing contract without changing any compiler gate.

The project leaves derived bank/media rows, grids and runtime receipts to their
real producers. It invents no source schema extensions. Its 8 MiB platform
resident limit is a per-segment compilation input, not a measured runtime memory
budget. Four normalized float32 stems for a segment would contain 6,144,000 PCM
bytes before runtime ownership/metadata costs. The profile hash identifies the
literal source profile description in the generator; it is not a compiler result.

Python's TOML parser and cross-reference checks have a narrow purpose. They do
not prove acceptance by Bugu's stricter source parser, domain compilers, bank
serializer or loader. No Zig build, CLI command, runtime path or platform
acceptance gate is part of the Python asset verification. CLI execution is a
separate, source-bound check described below; it cannot be inferred from Python.

## Real authoring CLI checks

The existing registered target is `sme-compiler`, from
`build_support/sme_tasks/task-017.zon`. With the repository's pinned dependencies
and supported Zig 0.16 toolchain already available, its ordinary commands are:

```sh
mkdir -p zig-out/task020-cli
zig build sme-compiler -j1 -- --diagnostics-json zig-out/task020-cli/source.json validate examples/sme --source-only
zig build sme-compiler -j1 -- --diagnostics-json zig-out/task020-cli/validate.json validate examples/sme
zig build sme-compiler -j1 -- --diagnostics-json zig-out/task020-cli/build-one.json build examples/sme --output zig-out/task020-cli/one.smebank
zig build sme-compiler -j1 -- --diagnostics-json zig-out/task020-cli/build-two.json build examples/sme --output zig-out/task020-cli/two.smebank
```

These report/bank paths must be fresh; the CLI deliberately refuses to overwrite
existing outputs. Select new names/directories for another run. Generated PCM
must already exist. Use writable owned local/global Zig caches in restricted
environments and set `ZIG_GLOBAL_CACHE_DIR` to the chosen global cache so child
compiler processes inherit it. No historical cache artifact is needed.

On 2026-10-11, source-only and full validation of corrected source commit
`85bba6b96058ef4b95ca7f1acbb70fa13197d359` actually passed through this target.
The full report recorded `media_validated=true`, `bank_validated=true`,
`runtime_previewed=false`, canonical source SHA-256
`4fbff04432d3ea1f987405aa20064f09640681c1b7a1c9aeae54640dffe847a4`,
serialized bank size 24,616,688 bytes, artifact SHA-256
`62a017881d29f16807b59cad8d6c66103c3e50e805c1d076fbbeca5da544aebc`, and embedded
bank content hash `8f24e1d65dec69e5100bc19a77a7e5373ed3284b49f4bbc4a14af4b7b18a2f55`.
Full validation serializes in memory without publishing a bank file. Actual
fresh output files and their equality require the two explicit build commands;
source-bound execution logs and hashes are separate recovery evidence. Do not
infer their result from a source-only pass or inherit this result onto changed
musical inputs, compilers or dependencies.

The project is intentionally limited to already-present basic declarations.
Tempo ramps, meter changes, weighted/no-repeat variants, multi-fill routes,
virtualize/realize, Ogg Opus streaming/seek/loop, real dialogue sidechain, stinger
triggering, acoustic mapping, save/restore, reload/rollback, versioned scripted
requests/receipts and the full report are still complete-demo work. A generated
fill or stinger file alone does not implement any of these behaviors.

## Frozen foundation package bounds

`LICENSES/assets.toml` freezes this foundation's nineteen source-audio entries:

- Sixteen loop WAVs × 768,044 bytes.
- Two fill WAVs × 192,044 bytes.
- One stinger WAV × 96,044 bytes.
- Total source audio: **12,768,836 bytes**.
- Maximum individual source WAV: **768,044 bytes**.
- Total source-audio budget: **13,631,488 bytes (13 MiB)**.
- Source foundation package budget: **14,680,064 bytes (14 MiB)**, including the
  listed source files, license/notice, generated PCM and package manifest.

`package-manifest.json` hashes the exact source payload files, points to the
per-asset audio inventory, records their exact aggregate bytes and excludes
unlisted files, the earlier runtime example, logs, caches, third-party sources
and compiled/runtime outputs. Its own bytes count against the package budget;
its own hash is excluded to avoid a recursive hash. Verification checks the
manifest and actual package total and exits nonzero on any bound violation.
The source-only Git recovery bundle need not contain regenerated PCM; the
inventory and deterministic generator reconstruct the full bounded package.

These are source-foundation bounds. Compiled banks and runtime outputs are
excluded from this package. The observed 24,616,688-byte serialized bank is
larger than the source package, because the resident media is normalized float32.
Its eventual runtime inclusion list and TASK-020/TASK-023 release package budget
still need to be frozen after integration work. In particular,
`include_as_raw_runtime_file=false` means raw source WAVs are not promised as
runtime package files, not that the complete demo has passed packaging.

See `LICENSES/NOTICE.md` and the root `LICENSE` for the existing project license.
Nothing in this foundation changes task status or supplies complete SME v1,
device, Windows, UI, debugger, eight-hour stress or release qualification.
