# Lantern Circuit: streamed direct routes v1

This diffable `bugu.music.source/v1` variant serves `sme-stream-offline-demo`.
Original project/score/generator/assets/licenses/notices/foundation hashes stay
unchanged. TASK-020 is incomplete; source checks do not prove runtime behavior.

## Explicit source changes

Only three semantic changes from `../project.toml` are intended:

- Add the existing `streaming` capability.
- Set all four segments to streaming, selecting their sixteen mono sources.
- Select the explicit `lantern-stream-direct-v1` platform and limits below.

Generation20, four states × four stems, paths/hashes/loops/bars, fixed selectors
and zero-step direct routes remain. Sounds are 384,000 frames/eight seconds at
48 kHz. Two fills/one stinger stay licensed but unwired; dialogue is underscore.
The platform hash is SHA-256 of exact UTF-8 `PROFILE_DESCRIPTION` in
`materialize.py`: authored limits, not measurements.

Options come from `tools/sme_compiler/schema.zig` and
`src/assets/music_schema.zig`. Normal CLI `media_pipeline.zig` verifies WAVs,
imports PCM, uses `opus.Encoder`, decodes/quality-scans, emits Ogg chunks/seek
indexes and serializes/validates the bank. No invented flags, codec/seek options,
patched metadata or relaxed gates. Existing `tests/sme/{media_pipeline,
runtime_streaming,streaming}_test.zig` exercise that pipeline.

## Stage original licensed inputs

Use installed Python3.11+, POSIX no-follow descriptors and standard library.
The reproducible nineteen WAVs total12,768,836 bytes; original generator and MIT
licensing/attribution stay in the foundation. Generate missing audio with:

```sh
python3 examples/sme/assets/generate.py --output-dir examples/sme/audio
```

Never use `--write-metadata`. Cloud audio is at
`/workspace/shared/sme-task020-authored-assets-1410/examples/sme/audio`;
verify bytes, not the path name. From repository root:

```sh
python3 examples/sme/stream-direct-v1/materialize.py --verify-source-only
python3 examples/sme/stream-direct-v1/test_source.py --audio-dir examples/sme/audio
mkdir -p zig-out/task020-stream-v1
python3 examples/sme/stream-direct-v1/materialize.py \
  --audio-dir examples/sme/audio --output-dir zig-out/task020-stream-v1/project
```

The fresh root receives this project, nineteen independent WAV copies and
original `LICENSE`, `LICENSES/assets.toml`, `NOTICE.md`, `markers/README.md`.
Inventory `examples/sme/audio/X` maps to `audio/X`; three unwired WAVs stay out of
the bank. `materialization-v1.json` proves copied bytes only, includes its own
size, excludes self-hash/absolute paths.

No-follow admission rejects missing/changed/extra/oversized/nonregular/linked
WAVs before creating output. Retained verified bytes prevent input-change races.
Existing real parents, fresh destinations, exclusive files and final rereads are
required. No rollback: preserve partial failures and choose a new destination.

## Two genuine CLI builds

Use installed Zig 0.16 and pinned dependencies with an assigned compiler slot;
no downloads or historical binaries/caches. From the repository root:

```sh
zig build sme-compiler -j1 -- --diagnostics-json zig-out/task020-stream-v1/source.json \
  validate zig-out/task020-stream-v1/project --source-only
zig build sme-compiler -j1 -- --diagnostics-json zig-out/task020-stream-v1/validate.json \
  validate zig-out/task020-stream-v1/project
zig build sme-compiler -j1 -- --diagnostics-json zig-out/task020-stream-v1/build-one.json \
  build zig-out/task020-stream-v1/project --output zig-out/task020-stream-v1/one.smebank
zig build sme-compiler -j1 -- --diagnostics-json zig-out/task020-stream-v1/build-two.json \
  build zig-out/task020-stream-v1/project --output zig-out/task020-stream-v1/two.smebank
cmp zig-out/task020-stream-v1/one.smebank zig-out/task020-stream-v1/two.smebank
```

Compare report hashes too; all bank/report paths must be fresh. Use owned caches
and export `ZIG_GLOBAL_CACHE_DIR` for children. `--source-only` skips encoding.
Real diagnostics require four authored/zero forced streaming segments, sixteen
streams and media/bank validation. Source tests prove no parser/quality/build pass.

## Separate enforced budgets

- Source WAVs: exactly nineteen / 12,768,836 bytes; maximum 768,044 per file;
  13 MiB aggregate. The original inventory owns these bounds.
- This source subset: 128 KiB including this guide and its manifest; complete
  streamed addition: 256 KiB. Manifests include their own size, exclude their
  self-hash, and pin the unchanged foundation hashes.
- Materialized CLI project: 14 MiB including WAVs, licensing and receipt.
- Compiler: 16 MiB bank, 8 MiB encoded blob, 256 KiB chunk, 4096 records/table.
- Resident threshold: 8 MiB/segment. Four decoded float mono stems occupy
  6,144,000 bytes; streaming is authored explicitly, not forced by overflow.

Runtime limits, memory custody, gzip/report versions, actual execution commands,
negative runs and success/partial distinctions are specified in
`../STREAM-OFFLINE.md`. They include the unchanged 256 MiB Zig arena and separate
192 MiB Service admission bound; native Opus is separately reported, not RSS.
Raw WAVs are not runtime payload. No binary distribution or full release is
qualified. Device/SFX coexistence, full replay/save-restore, nonzero multi-fill,
weighted/no-repeat selection, tempo/meter changes, virtualization, sidechain,
stingers, acoustics and reload/rollback remain outside this source variant.

`test_source.py` checks foundation/topology/hashes/loops, storage/profile,
derived-metadata and filesystem rejection. `--audio-dir` covers nineteen copies,
fresh inodes/licenses/totals and corrupt/missing/extra/symlink/overwrite negatives;
without it six copy tests skip. Native evidence is separate; source tests cannot
prove readiness/playback/seek/loop/pressure/drain.
