# TASK-003 prevalidated media fixture

These checked-in goldens exercise the MusicBank schema/builder/loader boundary.
They are **IR fixture-only**, not a production source-audio import path. TASK-010
owns the actual import, quality, codec and seek producers. Neither this Python
script nor external ffmpeg is invoked by the production compiler or runtime.
The fixture does not establish TASK-010 acceptance, cross-platform codec
determinism, general loudness scanning, resampling, or random-seek correctness.

## Files and license

- `silence-mono-48k.f32le`: 960 mono float32 little-endian positive-zero samples,
  exactly 3,840 bytes, 48,000 Hz, 20 ms. No recording or third-party audio was used.
- `silence-mono-48k.opus`: a real 476-byte, single-link Ogg Opus encoding of those
  samples; it contains OpusHead, OpusTags and two audio packets.
- `media-report.json`: human-readable, hash-bound prevalidated import/quality,
  container, chunk, origin-seek and storage evidence.
- `media-manifest.json`: exact commands/tool versions and artifact hashes.
- `generate_media.py`: intentionally fixture-specific independent byte inspector
  and optional controlled regeneration script.
- `LICENSES.toml`: preserved historical licensing/source/hash inventory, not a current-file checksum assertion.
- `CURRENT_INVENTORY.toml`: separately versioned current-file hashes, roles and the legacy/current boundary; it does not hash itself.

To the extent copyright applies, these newly generated fixture media, reports,
documentation and generation script are dedicated under
[CC0-1.0](https://creativecommons.org/publicdomain/zero/1.0/legalcode).
The generation tools retain their own licenses; no ffmpeg/libopus source code
is copied here and their executables are not checked in.

## Reproduce and verify

From the repository root, stdlib-only verification requires Python 3:

```sh
python3 tests/fixtures/sme/minimal-v1/generate_media.py --verify
```

Controlled regeneration additionally requires the recorded generator versions:
ffmpeg `7.1.5-0+deb13u1` (Debian, built with GCC 14.2.0-19) and `libopus 1.5.2`.
Initial generation used Python 3.12.14 on Linux x86-64. The system libavcodec was
verified to link the same libopus whose version the script checks.

```sh
python3 tests/fixtures/sme/minimal-v1/generate_media.py --regenerate
python3 tests/fixtures/sme/minimal-v1/generate_media.py --regenerate
```

The script creates the PCM as `bytes(960 * 4)`. Its exact encoder invocation,
run in a temporary directory, is:

```sh
ffmpeg -hide_banner -loglevel error -fflags +bitexact -f f32le -ar 48000 -ac 1 -i silence-mono-48k.f32le -map_metadata -1 -c:a libopus -application audio -frame_duration 20 -b:a 64000 -vbr off -compression_level 10 -flags:a +bitexact -f ogg -y silence-mono-48k.opus
```

Encoding is mono 48 kHz, audio application, 20 ms frames, 64 kbit/s CBR,
complexity 10. ffmpeg emits a random Ogg serial: the script rewrites every page
to serial `0x534d4501` (1397572865), zeros each checksum field and recomputes the
Ogg CRC with polynomial `0x04c11db7`. Original CRCs are validated first.
No payload, granule, packet boundary, or audio sample is edited.

The continuous-decoding generation check is exactly:

```sh
ffmpeg -hide_banner -loglevel error -i silence-mono-48k.opus -f f32le -acodec pcm_f32le -y decoded.f32le
```

The result is checked byte-for-byte against all 3,840 source PCM bytes and is
then removed with the temporary directory. This equality is an observed property
of this silent fixture, not a requirement that lossy Opus reproduce arbitrary
source PCM. TASK-010 will supply its own pinned-decoder oracle.

Regeneration refuses to overwrite an existing manifest if any media, report or
manifest byte changes. Tool version mismatches fail. Changing a golden requires
deliberate review; the script never rewrites hashes to hide a mismatch.

## Inspected container and time coordinates

All positions below are absolute byte offsets in the checked-in Ogg file.
The Python inspector reads lacing, serial, CRC, flags, sequence numbers, packet
boundaries, OpusHead and final granule directly from the bytes. It intentionally
rejects other layouts rather than implementing a general media importer.

| Page | Offset | Length | Body offset | Flags | Granule | Packet lengths |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| OpusHead | 0 | 47 | 28 | 2 (BOS) | 0 | 19 |
| OpusTags | 47 | 80 | 75 | 0 | 0 | 52 |
| Audio | 127 | 349 | 156 | 4 (EOS) | 1272 | 160, 160 |

Audio packets begin at offsets 156 and 316. Both actual TOC bytes are `0xf8`:
mono CELT config 31, one 20 ms/960-frame packet. See
[RFC 6716, section 3.1](https://www.rfc-editor.org/rfc/rfc6716.html#section-3.1).
The header reports pre-skip 312, no gain and channel mapping family 0. Decoding
both packets yields 1,920 untrimmed frames. EOS granule 1,272 trims 648 tail
frames; subtracting pre-skip gives 960 audible frames. The 48 kHz input-rate
hint is recorded independently from the fixed 48 kHz decoded time domain.

The only seek entry is the safe stream origin: audible logical frame 0;
page/recovery-page offset 127; first audio packet/recovery-packet offset 156;
stream serial 1397572865; link 0. `granule_position=1272` is the recorded page
granule, **not** the seek target. `target_granule_position=312` is the raw decoded
boundary corresponding to audible logical frame 0. Configure a fresh decoder
from OpusHead, start at the first audio packet, and discard 312 frames exactly
once. `preroll_frames=0` because recovery starts at the stream origin;
`discard_frames=312` includes pre-skip. The separate pre-roll/stream-origin
rules are described in
[RFC 7845, section 4.6](https://www.rfc-editor.org/rfc/rfc7845#section-4.6).
Apply the verified EOS trim after decoding the last packet.

The single chunk contains the complete file, offset 0/length 476, including
both headers. Its SHA-256 is the encoded-file SHA-256. Explicit streaming was
chosen to populate Chunk/Seek schema records; the 3,840 decoded bytes fit below
the explicit 16 MiB resident limit and do not demonstrate forced streaming.

## Quality and binding semantics

Both normalized PCM and the observed continuous decoded PCM are exactly zero.
Therefore sample peak, true peak, channel/aggregate RMS, channel/aggregate DC,
and the three loop-seam metrics are analytically zero. The measurement window
is all 960 frames; the loop window is 256 frames on each side of the seam.
Logarithmic sample/true peak values are JSON `null` with the explicit
`negative_infinity_silence` state. Integrated loudness is JSON `null` with the
explicit `undefined_silence` state. RMS does not stand in for integrated LUFS.
There are no JSON NaN or Infinity values.

The report includes an explicitly scoped fixture policy, units in field names,
threshold/severity fields, algorithm versions, profile hash, pass state, empty
warnings/errors and the limits of this analytic evidence. It does not claim
BS.1770 filter/gate/oversampling execution. The identity SRC algorithm hash is
SHA-256 of the exact UTF-8 descriptor `identity-48khz-bypass-v1`, not a claim to
hash a production SRC implementation or coefficients. Policy SHA-256 hashes its
standalone JSON serialization with sorted keys, two-space indentation and a
trailing newline, as generated by the script.

The report binds source, normalized, encoded and observed decoded PCM hashes.
Its own file hash is stored externally in the manifest to avoid a self-hash.
`--verify` checks all media/report/manifest bindings, inspects the container, and
checks that a deliberately corrupted payload is rejected for CRC mismatch.
It does not need or silently invoke a system decoder.

## Current layout versus immutable legacy artifacts

There are two distinct bank fixtures; the current generator must not be presented
as a reproducer of the older binary:

- `minimal-v1.smebank` is the preserved TASK-003 legacy binary: 14,024 bytes,
  major1/minor0 with 42 directories, SHA-256
  `1e21491c6790ec4e0bcbe467190867bb82ec8c458df76dcf18bf240d73b72299`.
  It is now an explicit `InvalidBankVersion` rejection fixture. Its bytes,
  `project.toml`, media and `quality-records.json` remain unchanged.
- `minimal-major1-minor1-50tables.hex` is a separate lowercase text encoding of
  14,328 current bank bytes (major1/minor1, 50 directories, capabilities4095).
  Decoded SHA-256 is
  `803003217b01241b77b9fb12ace3cd2eb22a41659170b975ad760815ce7e803d`.
  Tests pin its header/hash and compare every byte to the current IR builder.
- `fixture.zig` constructs the current prevalidated IR and exposes both fixtures
  under distinct names. `source_writer.zig` remains a fixture-only helper.
- **Current `generate_bank.zig` writes only the current-layout `.hex` file.**
  It does not write the legacy binary, `project.toml` or `quality-records.json`,
  and does not perform the former generated-source parse-back check.

`docs/validation/sme/TASK-013/bank/contract.md` introduced the incompatible
minor1/50-directory layout. `docs/validation/sme/TASK-015/serialized-policy-v1.md`
explicitly tightened dispatch: no required bit13 uses minor1/50, required bit13
uses minor2/55; mixed layouts and forward-minor/extra-directory combinations
reject. `docs/design/sme-music-bank-v1-layout.md` is historical TASK-003 design,
not a claim that the old layout is the sole current supported layout.
See `docs/validation/sme/bank-layout-reconciliation/README.md` for the reviewed
test migration. Generation from an IR fixture is not independent format proof.

After deliberately reviewing a current-layout golden change, the explicit
fixture-only regeneration command with the pinned Zig0.16.0 toolchain is:

```sh
zig build sme-bank-generate-fixture
```

Its sole output is `tests/fixtures/sme/minimal-v1/minimal-major1-minor1-50tables.hex`.
This command is **not** a way to regenerate or migrate `minimal-v1.smebank`.
The independent registered checks are:

```sh
zig build sme-bank-check
zig build sme-bank-check -Doptimize=ReleaseSafe
```

Source/compiler tests compare typed source fields with the IR and compare
fixture-only compilation with the current builder output, not with the obsolete
legacy binary. They register explicit TEST-ONLY media/checking callbacks, not
production replacements. Required real compiler passes remain mandatory. The
source example is not a production-import acceptance claim. Fixture buses are
mono, matching their audio; no implicit channel conversion is relied upon.

The historical `fixture.zig`, `generate_bank.zig` and README hashes/lengths remain
in `LICENSES.toml` as historical records. They are not silently replaced with
current hashes or claimed to prove a new execution of the old generator. The
current tools, current hex and unchanged assets have separate records in
`CURRENT_INVENTORY.toml`. This documentation correction does not regenerate any
media or bank and does not claim a new Zig build/test run.

## Historical TASK-010 quality/import integration refresh (2026-10-09)

The IR fixture now uses the actual accepted scanner and decoder, preserving full
algorithm-revision-2 quality records rather than hand-filled success defaults.
`quality-records.json` is emitted from those real records. The 960-frame silence
has explicit insufficient-duration loudness, complete supported loop measurement,
and distinct decoded PCM versus encoded-container hashes. No general whole-bank
robustness acceptance is inferred from this fixture generation.

The origin recovery coordinate is exact first packet byte 156; its start-page
coordinate remains 127. Codec/Chunk/Seek fixed-width layouts stay 56/68/60 bytes.
At that historical checkpoint, `generate_bank.zig` emitted both the bank and
full source project and checked parse-back before replacement. This is a record
of the earlier tool, not the behavior of the current hex-only generator above.
The source writer is fixture-only; required production compiler passes remain
mandatory and are not replaced by the fixture.
