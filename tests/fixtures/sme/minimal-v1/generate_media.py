#!/usr/bin/env python3
# SPDX-License-Identifier: CC0-1.0
"""Generate or audit the TASK-003 fixture. Never used by the compiler/runtime.

The deliberately narrow inspector accepts only this one mono, unchained stream.
It is independent of ffprobe and is not the TASK-010 media/index producer.
"""

import argparse
import ctypes
import ctypes.util
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parent
PCM_NAME = "silence-mono-48k.f32le"
OPUS_NAME = "silence-mono-48k.opus"
REPORT_NAME = "media-report.json"
MANIFEST_NAME = "media-manifest.json"
SERIAL = 0x534D4501
FRAMES = 960
RATE = 48000
FFMPEG_VERSION = "ffmpeg version 7.1.5-0+deb13u1 Copyright (c) 2000-2026 the FFmpeg developers"
OPUS_VERSION = "libopus 1.5.2"
FFMPEG_ENCODE = [
    "ffmpeg", "-hide_banner", "-loglevel", "error", "-fflags", "+bitexact",
    "-f", "f32le", "-ar", "48000", "-ac", "1", "-i", PCM_NAME,
    "-map_metadata", "-1", "-c:a", "libopus", "-application", "audio",
    "-frame_duration", "20", "-b:a", "64000", "-vbr", "off",
    "-compression_level", "10", "-flags:a", "+bitexact", "-f", "ogg",
    "-y", OPUS_NAME,
]
FFMPEG_DECODE = [
    "ffmpeg", "-hide_banner", "-loglevel", "error", "-i", OPUS_NAME,
    "-f", "f32le", "-acodec", "pcm_f32le", "-y", "decoded.f32le",
]


def require(condition, description):
    if not condition:
        raise ValueError(description)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def json_bytes(value):
    return (json.dumps(value, indent=2, sort_keys=True, allow_nan=False) + "\n").encode()


def ogg_crc(data):
    """Ogg's non-reflected CRC-32, polynomial 0x04c11db7, zero init/final xor."""
    crc = 0
    for byte in data:
        crc ^= byte << 24
        for _ in range(8):
            crc = ((crc << 1) ^ (0x04C11DB7 if crc & 0x80000000 else 0)) & 0xFFFFFFFF
    return crc


def read_pages(data, rewrite_serial=False):
    data = bytearray(data)
    offset = 0
    pages = []
    packets = []
    serial = None
    while offset < len(data):
        require(offset + 27 <= len(data), "truncated Ogg page header")
        require(data[offset:offset + 4] == b"OggS", "invalid Ogg capture")
        require(data[offset + 4] == 0, "unsupported Ogg version")
        flags = data[offset + 5]
        require(not flags & ~6, "fixture forbids continued/reserved pages")
        segment_count = data[offset + 26]
        body_offset = offset + 27 + segment_count
        require(body_offset <= len(data), "truncated lacing table")
        lacing = list(data[offset + 27:body_offset])
        page_end = body_offset + sum(lacing)
        require(page_end <= len(data), "truncated Ogg page body")
        page = bytearray(data[offset:page_end])
        checksum = struct.unpack_from("<I", page, 22)[0]
        page[22:26] = bytes(4)
        require(ogg_crc(page) == checksum, "Ogg CRC mismatch")
        original_serial = struct.unpack_from("<I", page, 14)[0]
        if serial is None:
            serial = original_serial
        require(serial == original_serial, "chained/multiplexed fixture rejected")
        sequence = struct.unpack_from("<I", page, 18)[0]
        require(sequence == len(pages), "Ogg sequence gap")
        if rewrite_serial:
            struct.pack_into("<I", page, 14, SERIAL)
            struct.pack_into("<I", page, 22, ogg_crc(page))
            data[offset:page_end] = page
        pages.append({
            "byte_offset": offset,
            "byte_length": page_end - offset,
            "body_byte_offset": body_offset,
            "header_flags": flags,
            "granule_position": struct.unpack_from("<Q", page, 6)[0],
            "stream_serial": SERIAL if rewrite_serial else original_serial,
            "sequence_number": sequence,
            "lacing_values": lacing,
            "crc32": f"{struct.unpack_from('<I', data, offset + 22)[0]:08x}",
        })
        packet_offset = body_offset
        packet_length = 0
        for length in lacing:
            packet_length += length
            if length < 255:
                packets.append({
                    "packet_index": len(packets),
                    "page_byte_offset": offset,
                    "byte_offset": packet_offset,
                    "byte_length": packet_length,
                })
                packet_offset += packet_length
                packet_length = 0
        require(packet_length == 0, "fixture forbids cross-page packets")
        offset = page_end
    require(len(pages) == 3, "expected exactly three fixture pages")
    require([page["header_flags"] for page in pages] == [2, 0, 4], "invalid BOS/EOS")
    require(len(packets) == 4, "expected two headers and two audio packets")
    return bytes(data), pages, packets


def inspect(data):
    _, pages, packets = read_pages(data)
    require(all(page["stream_serial"] == SERIAL for page in pages), "unfrozen serial")
    head = data[packets[0]["byte_offset"]:][:packets[0]["byte_length"]]
    require(head[:8] == b"OpusHead" and len(head) == 19, "invalid OpusHead")
    version, channels, pre_skip, rate, gain, mapping = struct.unpack("<BBHIhB", head[8:])
    require((version, channels, rate, gain, mapping) == (1, 1, RATE, 0, 0), "header mismatch")
    tags = data[packets[1]["byte_offset"]:][:packets[1]["byte_length"]]
    require(tags[:8] == b"OpusTags", "invalid OpusTags")
    total_decoded = 0
    for packet in packets[2:]:
        body = data[packet["byte_offset"]:][:packet["byte_length"]]
        # RFC 6716 section 3.1: this frozen TOC is mono CELT, 20 ms,
        # one frame (config 31, stereo flag 0, frame-count code 0).
        # Reject every other TOC instead of pretending to be a general parser.
        require(body[0] == 0xF8, "unexpected fixture Opus TOC")
        packet["toc_byte"] = body[0]
        packet["decoded_frame_count_48khz"] = 960
        packet["decoded_start_before_pre_skip"] = total_decoded
        total_decoded += 960
    final_granule = pages[-1]["granule_position"]
    require(pre_skip <= final_granule <= total_decoded, "invalid trim/granule")
    require(final_granule - pre_skip == FRAMES, "wrong audible frame count")
    require(total_decoded - final_granule < 960, "EOS trims more than final packet")
    return {
        "container": "Ogg Opus",
        "codec_mapping_family": mapping,
        "channels": channels,
        "input_sample_rate_hint_hz": rate,
        "decoded_sample_rate_hz": RATE,
        "output_gain_q8_db": gain,
        "stream_serial": SERIAL,
        "link_id": 0,
        "pre_skip_frames": pre_skip,
        "untrimmed_decoded_frames": total_decoded,
        "final_granule_position": final_granule,
        "end_trim_frames": total_decoded - final_granule,
        "audible_frames": final_granule - pre_skip,
        "pages": pages,
        "packets": packets,
        "zero_origin_seek_entry": {
            "logical_decoded_pcm_frame": 0,
            "ogg_page_byte_offset": pages[2]["byte_offset"],
            "granule_position": pages[2]["granule_position"],
            "target_granule_position": pre_skip,
            "packet_byte_offset": packets[2]["byte_offset"],
            "packet_byte_length": packets[2]["byte_length"],
            "recovery_page_byte_offset": pages[2]["byte_offset"],
            "recovery_packet_byte_offset": packets[2]["byte_offset"],
            "recovery_packet_index": 0,
            "preroll_frames": 0,
            "discard_frames": pre_skip,
            "discard_includes_pre_skip": True,
            "stream_serial": SERIAL,
            "link_id": 0,
        },
    }


POLICY = {
    "id": "task003-analytic-silence-fixture-v1",
    "scope": "prevalidated schema fixture only; not TASK-010 quality acceptance",
    "sample_rate_hz": RATE,
    "measurement_window": {"start_frame": 0, "frame_count": FRAMES},
    "algorithm": "exact-all-zero-sequence-v1",
    "loop_window_frames": 256,
    "thresholds": {
        "nonfinite_samples": {"maximum": 0, "severity": "fail"},
        "sample_peak_fs": {"maximum": 1.0, "severity": "fail"},
        "true_peak_dbtp": {"maximum": 0.0, "severity": "fail"},
        "dc_absolute_fs": {"maximum": 0.001, "severity": "warn"},
        "loop_seam_sample_delta_fs": {"maximum": 0.0, "severity": "fail"},
        "loop_seam_first_difference_change_fs": {"maximum": 0.0, "severity": "fail"},
        "loop_seam_local_dc_difference_fs": {"maximum": 0.0, "severity": "fail"},
        "integrated_loudness_lufs": {"minimum": None, "maximum": None, "severity": "report_only"},
    },
}


def make_report(pcm, opus):
    require(pcm == bytes(FRAMES * 4), "PCM oracle must be exactly 960 positive zeros")
    container = inspect(opus)
    quality = {
        "status": "pass",
        "evidence_kind": "analytic_exact_zero_sequence",
        "algorithm_version": "exact-all-zero-sequence-v1",
        "profile_sha256": sha(json_bytes(POLICY)),
        "window_start_frame": 0,
        "window_frame_count": FRAMES,
        "nonfinite_sample_count": 0,
        "sample_peak": {"linear_fs": 0.0, "dbfs": None, "dbfs_state": "negative_infinity_silence"},
        "true_peak": {"linear_fs": 0.0, "dbtp": None, "dbtp_state": "negative_infinity_silence"},
        "rms": {"per_channel_fs": [0.0], "aggregate_fs": 0.0, "definition": "sqrt(mean(sample*sample)) over the full window"},
        "dc": {"per_channel_fs": [0.0], "aggregate_fs": 0.0, "definition": "arithmetic mean over the full window"},
        "integrated_loudness": {"lufs": None, "state": "undefined_silence", "channel_weights": [1.0]},
        "loop_seam": {"start_frame": 0, "end_frame_exclusive": FRAMES, "window_frames": 256,
                      "sample_delta_fs": 0.0, "first_difference_change_fs": 0.0, "local_dc_difference_fs": 0.0},
        "warnings": [],
        "errors": [],
        "limitations": [
            "Zero input has zero linear sample/true peak, RMS and DC analytically; no general quality scanner is implemented here.",
            "Logarithms of zero are represented by null plus an explicit state, never JSON Infinity or NaN.",
            "Integrated LUFS is explicitly undefined for silence, never replaced by RMS.",
            "No BS.1770 filter, oversampling, gate, window or non-silent oracle is claimed to have been exercised.",
        ],
    }
    return {
        "fixture_report_version": 1,
        "purpose": "TASK-003 checked-in prevalidated IR/media report golden",
        "production_media_producer": "not_implemented_by_this_fixture; owned_by_TASK-010",
        "binding": {"source_pcm_file": PCM_NAME, "source_pcm_sha256": sha(pcm),
                    "normalized_pcm_file": PCM_NAME, "normalized_pcm_sha256": sha(pcm),
                    "encoded_file": OPUS_NAME, "encoded_sha256": sha(opus),
                    "continuous_decode_pcm_sha256": sha(pcm)},
        "import": {"source_sample_rate_hz": RATE, "target_sample_rate_hz": RATE,
                   "source_channel_layout": "mono", "target_channel_layout": "mono", "channel_count": 1,
                   "source_frames": FRAMES, "normalized_frames": FRAMES, "decoded_float32_bytes": len(pcm),
                   "src_algorithm": "identity-48khz-bypass", "src_algorithm_version": 1,
                   "src_algorithm_sha256": sha(b"identity-48khz-bypass-v1"),
                   "time_mapping_numerator": 1, "time_mapping_denominator": 1,
                   "cue_remap": [{"source_frame": 0, "target_frame": 0}],
                   "loop_remap": [{"source_start_frame": 0, "source_end_frame_exclusive": FRAMES,
                                   "target_start_frame": 0, "target_end_frame_exclusive": FRAMES}]},
        "quality_policy": POLICY,
        "quality_policy_sha256": sha(json_bytes(POLICY)),
        "normalized_pcm_quality": quality,
        "encoded_continuous_decode_quality": dict(quality, pcm_sha256=sha(pcm)),
        "continuous_decode_oracle": {"tool": FFMPEG_VERSION, "command": FFMPEG_DECODE,
                                     "frame_count": FRAMES, "all_float32_samples_positive_zero": True,
                                     "scope": "one fixture generation check; not the future TASK-010 pinned decoder oracle"},
        "container_inspection": container,
        "chunks": [{"byte_offset": 0, "byte_length": len(opus), "sha256": sha(opus),
                    "first_logical_pcm_frame": 0, "logical_pcm_frame_count": FRAMES,
                    "includes_opus_headers": True, "stream_serial": SERIAL, "link_id": 0}],
        "storage": {"requested": "streaming", "decision": "streaming", "reason": "author_requested_fixture_stream",
                    "segment_stem_count": 1, "segment_decoded_float32_bytes": len(pcm),
                    "resident_limit_bytes": 16777216, "forced_streaming": False, "emergency": False},
    }


def make_manifest(pcm, opus, report):
    return {
        "manifest_version": 1,
        "purpose": "TASK-003 fixture-only media provenance and immutable bindings",
        "license": "CC0-1.0",
        "source": "Generated from 960 exact zero float32 samples; no third-party recording.",
        "generation": {"script": "generate_media.py", "command": "python3 generate_media.py --regenerate",
                       "ffmpeg_version": FFMPEG_VERSION, "libopus_version": OPUS_VERSION,
                       "encode_command": FFMPEG_ENCODE, "decode_command": FFMPEG_DECODE,
                       "deterministic_serial": SERIAL, "deterministic_serial_hex": f"0x{SERIAL:08x}",
                       "serial_normalization": "Replace stream serial in every page; zero and recompute each Ogg CRC."},
        "artifacts": [{"file": name, "byte_length": len(data), "sha256": sha(data)}
                      for name, data in [(PCM_NAME, pcm), (OPUS_NAME, opus), (REPORT_NAME, report)]],
        "report_binding": "The report binds source/normalized/encoded bytes. Its own SHA-256 is recorded here, outside the report.",
    }


def regenerate():
    version = subprocess.check_output(["ffmpeg", "-version"], text=True).splitlines()[0]
    library_path = ctypes.util.find_library("opus")
    require(library_path is not None, "libopus is not available for version verification")
    library = ctypes.CDLL(library_path)
    library.opus_get_version_string.restype = ctypes.c_char_p
    opus_version = library.opus_get_version_string().decode()
    require(version == FFMPEG_VERSION, "ffmpeg version differs; do not silently replace a golden")
    require(opus_version == OPUS_VERSION, "libopus version differs; do not silently replace a golden")
    pcm = bytes(FRAMES * 4)
    with tempfile.TemporaryDirectory(prefix=".media-generation-", dir=ROOT) as directory:
        temp = Path(directory)
        (temp / PCM_NAME).write_bytes(pcm)
        subprocess.run(FFMPEG_ENCODE, cwd=temp, check=True)
        opus, _, _ = read_pages((temp / OPUS_NAME).read_bytes(), rewrite_serial=True)
        (temp / OPUS_NAME).write_bytes(opus)
        subprocess.run(FFMPEG_DECODE, cwd=temp, check=True)
        require((temp / "decoded.f32le").read_bytes() == pcm, "continuous decoded PCM differs from zero oracle")
        report = json_bytes(make_report(pcm, opus))
        manifest = json_bytes(make_manifest(pcm, opus, report))
        # Once a manifest exists, regeneration is byte-for-byte verification.
        # Updating any golden deliberately requires a separately reviewed edit.
        if (ROOT / MANIFEST_NAME).exists():
            require((ROOT / MANIFEST_NAME).read_bytes() == manifest, "golden changed; refusing to replace existing files")
        for name, data in [(PCM_NAME, pcm), (OPUS_NAME, opus), (REPORT_NAME, report), (MANIFEST_NAME, manifest)]:
            (ROOT / name).write_bytes(data)


def verify():
    pcm = (ROOT / PCM_NAME).read_bytes()
    opus = (ROOT / OPUS_NAME).read_bytes()
    report = json_bytes(make_report(pcm, opus))
    require((ROOT / REPORT_NAME).read_bytes() == report, "checked-in report does not match inspected media")
    require((ROOT / MANIFEST_NAME).read_bytes() == json_bytes(make_manifest(pcm, opus, report)), "manifest binding mismatch")
    # Ensure the inspector really rejects a payload corruption through its CRC.
    corrupted = bytearray(opus)
    corrupted[-1] ^= 1
    try:
        inspect(corrupted)
    except ValueError as error:
        require(str(error) == "Ogg CRC mismatch", "corruption failed for an unexpected reason")
    else:
        raise ValueError("corrupted fixture accepted")
    for name in [PCM_NAME, OPUS_NAME, REPORT_NAME, MANIFEST_NAME]:
        data = (ROOT / name).read_bytes()
        print(f"{sha(data)}  {name}  ({len(data)} bytes)")
    print("Verified fixture-only media bindings, all-zero PCM, Ogg CRC/packet boundaries, granules, and explicit silence states.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--regenerate", action="store_true", help="requires exact recorded external generator versions")
    group.add_argument("--verify", action="store_true", help="stdlib-only verification; no ffmpeg or libopus needed")
    arguments = parser.parse_args()
    if arguments.regenerate:
        regenerate()
    verify()
