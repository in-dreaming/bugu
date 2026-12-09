#!/usr/bin/env python3
"""Bounded acceptance checks for the offline rolling-record example.

The Python checks establish envelope integrity, terminal/PCM-proof bindings and
consistency with the native driver's observations. They do not independently run
MusicRuntime, reimplement its full record grammar, attest caller provenance, or
make device/callback, crash-durability, or cross-recording byte-equality claims.
Native fresh-owner replay and original-PCM comparison are separate required axes.
"""
import argparse
from contextlib import contextmanager
import hashlib
import json
import math
import os
from pathlib import Path
import re
import stat
import struct
import sys

SCHEMA = "bugu.sme.rolling-record-report/v1"
MAX_REPORT = 256 * 1024
MAX_SCRIPT = 65536
MAX_CONTAINER = 64 * 1024 * 1024
MAX_CONTAINER_FRAMES = 100000
MAX_INPUTS = 100000
MAX_SCHEDULE = 100000
MAX_AUDIO_FRAMES = 2_880_000
MAX_READS = 262144
MAX_PAYLOAD = 131072
MAX_RECORDS = 254
MAX_RECORD_BYTES = 512
PROOF_BYTES = 374
HASH = re.compile(r"[0-9a-f]{64}\Z")
IDENTITY = struct.Struct("<HII32sQQ32sIIHHQQ32sHH")
PREAMBLE = struct.Struct("<8sHHHHIHH32s")
HEADER = struct.Struct("<4sHBBII32sQQIQII32s32s32s")
TERMINAL = struct.Struct("<HBBQQQQQQQQB7s")
STEP = struct.Struct("<HHBQIIQQQQ")
assert (IDENTITY.size, PREAMBLE.size, HEADER.size, TERMINAL.size) == (154, 56, 180, 76)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def number(value, low=0, high=(1 << 64) - 1):
    return type(value) is int and low <= value <= high


def digest(*parts):
    result = hashlib.sha256()
    for part in parts:
        result.update(part)
    return result.digest()


def load_json(data):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, "duplicate JSON field")
            result[key] = value
        return result
    def constant(value):
        raise ValueError("nonfinite JSON constant: " + value)
    result = json.loads(data, object_pairs_hook=unique, parse_constant=constant)
    # Input bytes are already capped. Bound decoded nesting and object visits too.
    pending = [(result, 0)]
    visits = 0
    while pending:
        value, depth = pending.pop()
        visits += 1
        require(depth <= 32 and visits <= 32768, "JSON structure budget")
        if isinstance(value, dict):
            pending.extend((child, depth + 1) for child in value.values())
        elif isinstance(value, list):
            pending.extend((child, depth + 1) for child in value)
        elif type(value) is float:
            require(math.isfinite(value), "nonfinite JSON number")
    return result


@contextmanager
def directory(path, parent=None):
    raw = os.fspath(path)
    require(raw and "\\" not in raw and "\0" not in raw, "unsafe directory path")
    absolute = raw.startswith("/")
    require(parent is None or not absolute, "absolute child directory")
    parts = raw.split("/")[1:] if absolute else raw.split("/")
    require(all(part not in ("", ".", "..") for part in parts), "unsafe directory component")
    require(hasattr(os, "O_NOFOLLOW") and hasattr(os, "O_DIRECTORY"), "no-follow directory support required")
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.dup(parent) if parent is not None else os.open("/" if absolute else ".", flags)
    try:
        for part in parts:
            child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


class Reader:
    """Single bounded regular-file descriptor; no whole-container allocation."""
    def __init__(self, fd, limit):
        self.fd = fd
        self.initial = os.fstat(fd)
        require(stat.S_ISREG(self.initial.st_mode), "artifact must be a regular file")
        require(0 < self.initial.st_size <= limit, "artifact byte limit")
        self.size = self.initial.st_size
        self.offset = self.reads = 0
        self.sha = hashlib.sha256()

    def take(self, count):
        require(number(count, 0, MAX_PAYLOAD), "per-read byte limit")
        require(count <= self.size - self.offset, "truncated artifact")
        output = bytearray()
        while len(output) < count:
            self.reads += 1
            require(self.reads <= MAX_READS, "read-call limit")
            chunk = os.read(self.fd, count - len(output))
            require(bool(chunk), "truncated artifact")
            output.extend(chunk)
        self.offset += count
        self.sha.update(output)
        return bytes(output)

    def finish(self):
        require(self.offset == self.size, "trailing artifact bytes")
        self.reads += 1
        require(self.reads <= MAX_READS and os.read(self.fd, 1) == b"", "artifact changed at EOF")
        final = os.fstat(self.fd)
        require((final.st_dev, final.st_ino, final.st_size, final.st_mtime_ns, final.st_ctime_ns) ==
                (self.initial.st_dev, self.initial.st_ino, self.size, self.initial.st_mtime_ns, self.initial.st_ctime_ns),
                "artifact changed while reading")
        return self.sha.hexdigest()


@contextmanager
def regular(parent, leaf, limit):
    require(leaf and "/" not in leaf and "\\" not in leaf and leaf not in (".", ".."), "unsafe artifact leaf")
    fd = os.open(leaf, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    try:
        yield Reader(fd, limit)
    finally:
        os.close(fd)


def read_small(parent, leaf, limit):
    require(limit <= MAX_REPORT, "small-file limit")
    with regular(parent, leaf, limit) as reader:
        result = bytearray()
        while reader.offset < reader.size:
            result.extend(reader.take(min(MAX_PAYLOAD, reader.size - reader.offset)))
        reader.finish()
        return bytes(result)


def check_identity(wire):
    require(len(wire) == IDENTITY.size, "identity size")
    fields = IDENTITY.unpack(wire)
    require(fields[0] == 2 and fields[-2:] == (1, 1), "identity versions")
    require(all(fields[index] != 0 for index in (1, 2, 4, 7, 8, 9, 11, 12)), "zero identity scalar")
    require(all(any(fields[index]) for index in (3, 6, 13)), "zero identity digest")
    require(fields[7:9] == (48000, 256), "example sample-rate/quantum identity")
    return {"sample_rate": fields[7], "quantum_frames": fields[8], "bank_content_hash": fields[3].hex(),
            "seed": fields[5], "generation": fields[12]}


class Inputs:
    def __init__(self):
        self.previous = None
        self.count = self.audio_frames = self.render_calls = self.control_calls = 0
        self.begun = self.ended = False
        self.state_calls = {index: 0 for index in range(1, 7)}

    def accept(self, row, terminal=False):
        require(26 <= len(row) <= MAX_RECORD_BYTES, "input row size")
        frame, tick, order, tag = struct.unpack_from("<QQQH", row)
        require(1 <= tag <= 13, "unknown input tag")
        if self.previous is not None:
            old_frame, old_tick, old_order = self.previous
            require((tick, order) > (old_tick, old_order) and frame >= old_frame, "input position ordering")
        self.previous = frame, tick, order
        require(not self.ended, "input after end")
        if tag == 12:
            require(len(row) == 26 + STEP.size, "runtime-step length")
            version, profile, kind, context, frames, limit, sequence, gate, command, request = STEP.unpack_from(row, 26)
            require(version == 1 and profile == 4 and kind in (1, 2, 3, 4), "runtime-step version/profile/kind")
            require(context > 0 and request > 0 and sequence == self.render_calls * 2, "runtime-step identity/render sequence")
            require(frame == self.audio_frames, "runtime-step frame frontier")
            require((kind == 4) == terminal, "runtime end placement")
            if kind == 1:
                require(self.count == 0 and not self.begun and frames == limit == 0, "initial begin")
                self.begun = True
            else:
                require(self.begun, "operation before begin")
            if kind == 2:
                require(frames == 0, "control frame count")
                self.control_calls += 1
            elif kind == 3:
                require(0 < frames <= 256 and limit == 0, "bounded render quantum")
                self.audio_frames += frames
                self.render_calls += 1
                require(self.audio_frames <= MAX_AUDIO_FRAMES, "rendered-frame limit")
            elif kind == 4:
                require(frames == limit == 0, "end frame/control counts")
                self.ended = True
        else:
            require(self.begun and not terminal, "missing initial begin/terminal end")
            if tag == 13:
                require(len(row) >= 27 and row[26] in (1, 2), "state-host record tag")
                if row[26] == 1:
                    require(len(row) >= 38, "state-host call prefix")
                    kind = row[37]
                    require(kind in self.state_calls, "state-host operation kind")
                    self.state_calls[kind] += 1
        self.count += 1


def rows(payload, offset, count):
    for _ in range(count):
        require(offset + 4 <= len(payload), "missing record length")
        length, = struct.unpack_from("<I", payload, offset)
        offset += 4
        require(0 < length <= MAX_RECORD_BYTES and offset + length <= len(payload), "record length limit")
        yield payload[offset:offset + length], offset + length
        offset += length


def inspect_container(reader):
    prefix = reader.take(262)
    magic, version, schema, codec, algorithm, length, profile, reserved, nonce = PREAMBLE.unpack_from(prefix)
    require((magic, version, schema, codec, algorithm, length, profile, reserved) ==
            (b"SMECHN01", 1, 2, 1, 1, 262, 4, 0) and any(nonce), "recording preamble")
    identity_wire = prefix[56:210]
    identity = check_identity(identity_wire)
    require(struct.unpack_from("<IIIIHH", prefix, 210) == (MAX_PAYLOAD, 254, 254, 254, 1, 0), "preamble limits")
    recording_id = prefix[230:262]
    require(recording_id == digest(b"SME/chunk-recording/v1\0", prefix[:230]), "recording ID hash")
    previous_hash = recording_id
    inputs = Inputs()
    sequence = input_count = schedule_count = 0
    terminal_seen = False
    while not terminal_seen:
        require(sequence < MAX_CONTAINER_FRAMES, "container-frame limit")
        header = reader.take(180)
        (magic, version, kind, flags, header_size, payload_size, rid, seq, ibegin, icount,
         sbegin, scount, reserved, previous, payload_hash, chunk_hash) = HEADER.unpack(header)
        require((magic, version, flags, header_size, reserved) == (b"SMCF", 1, 0, 180, 0), "frame header")
        require(kind in (1, 2) and rid == recording_id and previous == previous_hash, "frame kind/hash chain")
        require((seq, ibegin, sbegin) == (sequence, input_count, schedule_count), "frame sequence/frontiers")
        require(icount + scount <= MAX_RECORDS and payload_size <= MAX_PAYLOAD, "frame payload/record limit")
        require(input_count + icount <= MAX_INPUTS and schedule_count + scount <= MAX_SCHEDULE, "total record limits")
        if kind == 1:
            require(icount + scount > 0 and (icount + scount) * 5 <= payload_size <= (icount + scount) * 516,
                    "data frame length")
        else:
            require(icount == 1 and scount == 0 and 80 < payload_size <= 592, "complete terminal shape")
        payload = reader.take(payload_size)
        require(payload_hash == digest(b"SME/chunk-payload/v1\0", payload), "payload hash")
        require(chunk_hash == digest(b"SME/chunk-frame/v1\0", header[:148], payload), "frame hash")
        offset = 0
        if kind == 2:
            terminal = TERMINAL.unpack_from(payload)
            require(terminal[:3] == (1, 1, 0), "recording is not complete")
            require(terminal[3:6] == (input_count + 1, schedule_count, sequence), "terminal totals")
            require(terminal[9:11] == (input_count + 1, schedule_count) and terminal[11:] == (0, b"\0" * 7),
                    "terminal attempted frontiers/flags")
            offset = 76
        for row, offset in rows(payload, offset, icount):
            inputs.accept(row, terminal=kind == 2)
        for row, offset in rows(payload, offset, scount):
            require(len(row) >= 2 and 1 <= struct.unpack_from("<H", row)[0] <= 7, "schedule record tag")
        require(offset == len(payload), "trailing frame payload")
        if kind == 2:
            require(terminal[6:9] == (inputs.previous[1], inputs.previous[0], inputs.render_calls * 2), "terminal final frontier")
            terminal_seen = True
        input_count += icount
        schedule_count += scount
        previous_hash = chunk_hash
        sequence += 1
    require(inputs.begun and inputs.ended and inputs.count == input_count, "begin/end completeness")
    sha256 = reader.finish()
    return {"bytes": reader.size, "sha256": sha256, "recording_id": recording_id.hex(),
            "terminal_hash": previous_hash.hex(), "total_inputs": input_count, "total_schedule": schedule_count,
            "total_frames": sequence, "identity_wire": identity_wire, "identity": identity,
            "audio_frames": inputs.audio_frames, "render_calls": inputs.render_calls,
            "control_calls": inputs.control_calls, "state_calls": inputs.state_calls}


def inspect_proof(wire, container):
    require(len(wire) == PROOF_BYTES, "PCM proof length")
    require(struct.unpack_from("<8sHHHHI", wire) == (b"SMEPCM01", 1, 1, 1, 2, 48000), "PCM proof header")
    require(wire[20:174] == container["identity_wire"], "PCM proof identity binding")
    require(wire[174:206].hex() == container["recording_id"] and wire[206:238].hex() == container["terminal_hash"],
            "PCM proof recording/terminal binding")
    storage, incarnation, generation, inputs, schedule, frames, size, audio, calls = struct.unpack_from("<9Q", wire, 238)
    require(storage > 0 and incarnation > 0 and generation > 0, "PCM proof storage identity")
    require((inputs, schedule, frames, size, audio, calls) == tuple(container[key] for key in
            ("total_inputs", "total_schedule", "total_frames", "bytes", "audio_frames", "render_calls")), "PCM proof source counters")
    require(0 < calls <= audio <= MAX_AUDIO_FRAMES and calls >= (audio + 255) // 256, "PCM proof audio bounds")
    require(wire[342:] == digest(b"SME/chunk-pcm-proof/v1\0", wire[:342]), "PCM proof hash")
    return {"sha256": hashlib.sha256(wire).hexdigest(), "pcm_digest": wire[310:342].hex(),
            "audio_frames": audio, "render_calls": calls}


EXPECTED_SCRIPT = {
    "schema": "bugu.sme.rolling-fill-script/v1", "sample_rate": 48000, "quantum_frames": 256,
    "seed": 20, "total_frames": 1310720, "start_state": "explore", "target_state": "dialogue",
    "transition_at_frame": 65536, "start_deadline_frame": 8192, "fill_frames": 384000,
    "intervention_after_fill_frames": 16384, "pause_frames": 8192, "slow_worker_interval_quanta": 4,
    "fault_deadline_frames": 32768, "request_ids": {"start": 1, "transition": 2, "pause": 3, "resume": 4},
}
SOURCE_LIMITS = {
    "container": {"max_total_inputs": 100000, "max_total_schedule": 100000, "max_frames": 100000,
                  "max_total_bytes": MAX_CONTAINER, "max_frame_payload_bytes": 131072, "max_frame_records": 254},
    "max_read_calls": 131072, "max_parser_calls": 1600000, "max_record_visits": 800000,
    "max_operation_records": 1016, "max_operations": 100000, "max_rendered_frames": MAX_AUDIO_FRAMES,
    "max_conservative_operation_burst_records": None,
}


def name_hash(name):
    value = 14695981039346656037
    for byte in name.encode("utf-8"):
        value = ((value ^ byte) * 1099511628211) & ((1 << 64) - 1)
    return value


def same(actual, expected, label):
    """Equality with scalar types preserved: JSON true must never equal integer 1."""
    require(type(actual) is type(expected), label + ": type")
    if isinstance(expected, dict):
        require(set(actual) == set(expected), label + ": fields")
        for key in expected:
            same(actual[key], expected[key], label + "." + key)
    elif isinstance(expected, list):
        require(len(actual) == len(expected), label + ": length")
        for index, item in enumerate(expected):
            same(actual[index], item, label + ": item")
    else:
        require(actual == expected, label + ": value")


def check_hash(value, label):
    require(type(value) is str and HASH.fullmatch(value) is not None and value != "0" * 64, label + ": hash")


def fields(value, names, label):
    require(type(value) is dict and set(value) == set(names.split()), label + ": fields")


def check_shapes(report):
    require(type(report) is dict, "report object")
    bools = "scenario_verified offline_writer_pacing device_verified callback_concurrency_claimed finite_pcm recorder_failed writer_fault_injected proof_fault_injected replay_only producer_handed_off writer_joined producer_drained original_destroyed replay_destroyed provider_destroyed runtime_worker_allocations_unobserved duration_sized_pcm_or_container_memory".split()
    integers = "rendered_frames script_rendered_frames audible_samples stream_fault_count final_committed_state writer_fault_confirmed_physical_bytes provider_file_reads replay_provider_file_reads provider_wrong_role_calls provider_live_after_destroy provider_opened provider_closed provider_binds provider_unbound runtime_peak_observed_retained_bytes runtime_memory_limit_bytes runtime_memory_observations host_allocator_capacity_bytes host_allocator_consumed_bytes caller_pcm_capacity_bytes recording_storage_bytes recording_scratch_bytes snapshot_capacity_bytes replay_resources_bytes file_copy_scratch_bytes".split()
    extra = "schema result profile case selected_fill_mode supply_model expected bank_sha256 script_sha256 error_name cleanup_error load_failure peak fault_boundary_frame fault_segment undersupply_begin_frame target_entry_frame fill_entries receipts phases pause publication original_pcm replay memory_scope source_publication_trust".split()
    source_fields = {"source_report_claims_checked", "source_artifact_hashes_matched", "source_report_sha256"}
    present_source_fields = set(report) & source_fields
    require(not present_source_fields or present_source_fields == source_fields, "partial source-claim schema")
    require(set(report) == set(bools + integers + extra) | present_source_fields, "report fields")
    if present_source_fields:
        require(type(report["source_report_claims_checked"]) is bool and type(report["source_artifact_hashes_matched"]) is bool,
                "source-claim flags")
        if report["source_report_sha256"] is not None:
            check_hash(report["source_report_sha256"], "source report")
    for key in bools:
        require(type(report[key]) is bool, key + ": boolean")
    for key in integers:
        require(number(report[key]), key + ": unsigned integer")
    for key in ("fault_boundary_frame", "fault_segment", "undersupply_begin_frame", "target_entry_frame"):
        require(report[key] is None or number(report[key]), key + ": nullable integer")
    for key in ("error_name", "cleanup_error", "load_failure"):
        require(report[key] is None or (type(report[key]) is str and 0 < len(report[key]) <= 128), key + ": nullable error")
    require(type(report["peak"]) in (int, float) and math.isfinite(report["peak"]) and report["peak"] >= 0, "peak metric")
    publication = report["publication"]
    fields(publication, "accepted accepted_matches_published published container scope bytes total_inputs total_schedule total_frames sha256 recording_id terminal_hash file_sync_completed failure write_error cleanup_error confirmed_file_bytes steps_used payload_cleanup container_retained", "publication")
    for key in ("accepted", "accepted_matches_published", "published", "file_sync_completed", "container_retained"):
        require(type(publication[key]) is bool, "publication boolean")
    for key in ("bytes", "total_inputs", "total_schedule", "total_frames", "confirmed_file_bytes", "steps_used"):
        require(number(publication[key]), "publication integer")
    for key in ("failure", "write_error", "cleanup_error"):
        require(publication[key] is None or (type(publication[key]) is str and 0 < len(publication[key]) <= 128), "publication nullable error")
    for key in ("sha256", "recording_id", "terminal_hash"):
        if publication[key] is not None:
            check_hash(publication[key], key)
    proof = report["original_pcm"]
    fields(proof, "persisted reopened path error_name proof_sha256 audio_frames render_calls pcm_digest", "original PCM")
    for key in ("persisted", "reopened"):
        require(type(proof[key]) is bool, "proof boolean")
    for key in ("audio_frames", "render_calls"):
        require(number(proof[key]), "proof integer")
    for key in ("proof_sha256", "pcm_digest"):
        if proof[key] is not None:
            check_hash(proof[key], key)
    replay = report["replay"]
    fields(replay, "attempted completed error_name evidence inputs schedule operations audio_frames render_calls original_pcm_match source_read_calls source_read_bytes elapsed_ns source_model source_limits", "replay")
    for key in ("attempted", "completed", "original_pcm_match"):
        require(type(replay[key]) is bool, "replay boolean")
    for key in ("inputs", "schedule", "operations", "audio_frames", "render_calls", "source_read_calls", "source_read_bytes", "elapsed_ns"):
        require(number(replay[key]), "replay unsigned integer")
    for section in (proof, replay):
        require(section["error_name"] is None or (type(section["error_name"]) is str and 0 < len(section["error_name"]) <= 128), "nullable stage error")
    pause = report["pause"]
    flags = "requested settled held_silent captured stopped_drained restored_paused resumed".split()
    fields(pause, " ".join(flags) + " capture_frame capture_cursor capture_occurrence snapshot_bytes snapshot_sha256", "pause")
    for key in flags:
        require(type(pause[key]) is bool, "pause boolean")
    for key in ("capture_frame", "capture_cursor", "snapshot_bytes"):
        require(number(pause[key]), "pause integer")
    require(pause["capture_occurrence"] is None or number(pause["capture_occurrence"], 1, 2), "capture occurrence")
    if pause["snapshot_sha256"] is not None:
        check_hash(pause["snapshot_sha256"], "snapshot")
    for key in ("receipts", "phases", "fill_entries"):
        require(type(report[key]) is list and len(report[key]) <= 256, key + ": list bound")
    require(all(number(value, 0, MAX_AUDIO_FRAMES) for value in report["fill_entries"]), "fill entry frames")
    for receipt in report["receipts"]:
        fields(receipt, "request_id event terminal failure effective_frame", "receipt")
        require(number(receipt["request_id"], 1) and receipt["event"] in ("accepted", "terminal"), "receipt identity/event")
        require(receipt["effective_frame"] is None or number(receipt["effective_frame"], 0, MAX_AUDIO_FRAMES), "receipt frame")
        if receipt["event"] == "accepted":
            require(receipt["terminal"] is receipt["failure"] is receipt["effective_frame"] is None, "accepted receipt exclusivity")
        else:
            require(type(receipt["terminal"]) is str and len(receipt["terminal"]) <= 128, "terminal receipt status")
    for phase in report["phases"]:
        fields(phase, "plan_id phase_id outcome effective_frame", "phase")
        require(number(phase["plan_id"], 1) and number(phase["phase_id"], 1) and number(phase["effective_frame"], 0, MAX_AUDIO_FRAMES), "phase identity/frame")
        require(phase["outcome"] in ("executed", "cancelled"), "phase outcome")


def check_common(report, script_bytes, expected):
    check_shapes(report)
    same(report["schema"], SCHEMA, "report schema")
    same(report["expected"], EXPECTED_SCRIPT, "reported script")
    same(load_json(script_bytes), EXPECTED_SCRIPT, "persisted script")
    same(report["script_sha256"], hashlib.sha256(script_bytes).hexdigest(), "script digest")
    check_hash(report["bank_sha256"], "bank")
    same(report["profile"], "stream_fill_state_serial_v1", "explicit profile")
    require(report["case"] in ("normal", "slow", "pause-restore", "undersupply", "write-failure", "proof-failure"), "case")
    if expected not in ("strict-refusal", "replay"):
        same(report["case"], expected, "requested case")
    same(report["replay_only"], expected == "replay", "replay-only scope")
    if expected == "replay":
        require("source_report_claims_checked" in report, "replay requires explicit source-report/artifact binding fields")
        source_trust = "bounded_historical_host_receipt_claims_not_authenticated_or_recertified"
    else:
        source_trust = "joined_current_process_publisher"
        if "source_report_claims_checked" in report:
            require(not report["source_report_claims_checked"] and not report["source_artifact_hashes_matched"] and
                    report["source_report_sha256"] is None, "capture must not fabricate historical source checks")
    same(report["source_publication_trust"], source_trust, "publication trust scope")
    same(report["proof_fault_injected"], expected == "proof-failure", "proof fault injection scope")
    require(report["selected_fill_mode"] in ("full_span", "rolling_high_watermark"), "fill mode")
    require(report["offline_writer_pacing"] and not report["device_verified"] and not report["callback_concurrency_claimed"], "offline qualification scope")
    same(report["supply_model"], "deterministic_offline_worker_cadence_not_disk_latency", "supply scope")
    same(report["publication"]["container"], "recording/recording.smechn", "container path")
    same(report["publication"]["scope"], "fresh_directory_no_replace", "publication scope")
    same(report["original_pcm"]["path"], "recording/original.pcmproof", "proof path")
    same(report["replay"]["source_model"], "private_unlinked_disk_snapshot_readonly_capability", "bounded replay source")
    same(report["replay"]["source_limits"], SOURCE_LIMITS, "replay source limits")
    require(report["cleanup_error"] is report["publication"]["cleanup_error"] is None, "cleanup error")
    require(report["provider_wrong_role_calls"] == report["provider_live_after_destroy"] == 0, "provider ownership/cleanup")
    require(report["provider_opened"] == report["provider_closed"] and report["provider_binds"] == report["provider_unbound"], "provider balanced resources")
    if expected != "replay":
        require(report["original_destroyed"] and report["provider_destroyed"], "original owner/provider destruction")
    require(report["caller_pcm_capacity_bytes"] == 2048 and report["file_copy_scratch_bytes"] == 4096,
            "fixed render/file-copy scratch")
    require(not report["duration_sized_pcm_or_container_memory"] and not report["runtime_worker_allocations_unobserved"], "bounded/observed memory")
    same(report["memory_scope"], "fixed_application_allocations_excludes_os_page_cache_thread_stack_and_allocator_metadata", "memory scope")
    require(report["host_allocator_capacity_bytes"] == 256 * 1024 * 1024 and
            0 < report["host_allocator_consumed_bytes"] <= report["host_allocator_capacity_bytes"], "host arena bound")
    require(report["runtime_memory_limit_bytes"] == 128 * 1024 * 1024 and
            report["runtime_peak_observed_retained_bytes"] <= report["runtime_memory_limit_bytes"], "runtime sampled-memory bound")
    for key in ("recording_storage_bytes", "recording_scratch_bytes", "snapshot_capacity_bytes", "replay_resources_bytes"):
        require(0 < report[key] < 16 * 1024 * 1024, key + ": fixed resource bound")
    require(report["script_rendered_frames"] <= 1310720 and report["script_rendered_frames"] <= report["rendered_frames"] <= MAX_AUDIO_FRAMES,
            "script/cleanup rendered-frame bound")
    require(report["audible_samples"] <= report["rendered_frames"] * 2 and report["finite_pcm"], "observed original PCM bounds")


def check_receipts(report, route_started=True):
    outstanding = set()
    closed = set()
    for row in report["receipts"]:
        request = row["request_id"]
        if row["event"] == "accepted":
            require(request not in outstanding and request not in closed, "duplicate accepted request")
            outstanding.add(request)
        else:
            require(request in outstanding, "terminal without accepted request")
            outstanding.remove(request)
            closed.add(request)
            if row["terminal"] == "executed":
                require(row["failure"] is None and row["effective_frame"] is not None, "executed receipt facts")
    require(not outstanding, "request receipt completeness")
    if not route_started:
        require(bool(closed), "actual cleanup receipt")
        return
    require(1 in closed and 2 in closed, "route request receipts")
    first = [row for row in report["receipts"] if row["request_id"] == 1 and row["event"] == "terminal"]
    require(len(first) == 1 and first[0]["terminal"] == "executed" and first[0]["effective_frame"] <= 8192, "actual start receipt")


def check_capture(report, container, proof_failure=False):
    require(report["result"] == ("verified_failure" if proof_failure else "verified") and report["scenario_verified"] and
            report["selected_fill_mode"] == "rolling_high_watermark", "healthy scenario result")
    require(report["error_name"] is report["load_failure"] is None and not report["recorder_failed"], "healthy producer result")
    require(not report["writer_fault_injected"] and report["writer_fault_confirmed_physical_bytes"] == 0, "unexpected writer fault")
    require(report["producer_drained"] and report["producer_handed_off"] and report["writer_joined"], "producer/writer lifetime completion")
    require(report["provider_opened"] == 16 and report["provider_binds"] == 1 and
            report["provider_file_reads"] > 0, "real original file-backed provider")
    require(report["runtime_memory_observations"] >= 2, "runtime memory observations")
    require(report["script_rendered_frames"] == 1310720 and report["audible_samples"] > 0 and 0 < report["peak"] < 1, "full-length audible unclipped original")
    require(report["stream_fault_count"] == 0 and report["fault_boundary_frame"] is report["fault_segment"] is report["undersupply_begin_frame"] is None, "healthy stream status")
    require(report["final_committed_state"] == name_hash("dialogue"), "final authored dialogue state")
    check_receipts(report)
    entries = report["fill_entries"]
    require(len(entries) >= 2 and 65536 < entries[0] and entries[1] - entries[0] == 384000,
            "two actual full-length fill entries")
    require(number(report["target_entry_frame"], entries[1] + 384000, 1310720), "actual target entry after full second fill")
    if report["case"] != "pause-restore":
        require(len(entries) == 2 and report["target_entry_frame"] == entries[1] + 384000,
                "complete four-segment route/full fill durations")
    publication = report["publication"]
    require(publication["accepted"] and publication["accepted_matches_published"] and publication["published"] and publication["file_sync_completed"] and
            publication["failure"] is publication["write_error"] is None, "joined successful publication")
    for key in ("bytes", "total_inputs", "total_schedule", "total_frames", "sha256", "recording_id", "terminal_hash"):
        same(publication[key], container[key], "publication/bytes " + key)
    require(publication["confirmed_file_bytes"] == container["bytes"] and publication["steps_used"] > 0, "confirmed accepted writes")
    require(container["total_inputs"] > 4096 and container["total_schedule"] > 0 and container["total_frames"] > 4,
            "long authoritative chunk recording")
    require(container["audio_frames"] == report["rendered_frames"] and container["identity"]["seed"] == 20 and container["identity"]["generation"] == 20,
            "recorded actual audio and authored identity")


def check_success(report, container, proof):
    check_capture(report, container)
    require(report["replay_destroyed"] and report["replay_provider_file_reads"] > 0, "independently loaded replay owner cleanup")
    original = report["original_pcm"]
    require(original["persisted"] and original["reopened"] and original["error_name"] is None, "separately persisted/reopened original PCM proof")
    same(original["proof_sha256"], proof["sha256"], "proof file digest")
    for key in ("pcm_digest", "audio_frames", "render_calls"):
        same(original[key], proof[key], "original PCM " + key)
    replay = report["replay"]
    require(replay["attempted"] and replay["completed"] and replay["error_name"] is None and
            replay["evidence"] == "actual_runtime_and_ordered_records_match", "fresh-owner runtime and ordered-record replay")
    require(replay["original_pcm_match"], "separate original-PCM match")
    require(replay["inputs"] == container["total_inputs"] and replay["schedule"] == container["total_schedule"] and
            4096 < replay["operations"] <= 100000, "replay record/operation counts")
    for key in ("audio_frames", "render_calls"):
        same(replay[key], proof[key], "replay PCM " + key)
    require(0 < replay["source_read_calls"] <= 8 * SOURCE_LIMITS["max_read_calls"] and
            container["bytes"] <= replay["source_read_bytes"] <= 64 * MAX_CONTAINER, "finite source-read work")
    pause = report["pause"]
    if report["case"] == "pause-restore":
        require(all(pause[key] for key in ("requested", "settled", "held_silent", "captured", "stopped_drained", "restored_paused", "resumed")), "pause/capture/drain/restore/resume sequence")
        require(0 < pause["capture_frame"] < report["rendered_frames"] and 0 < pause["capture_cursor"] < 384000 and
                pause["capture_occurrence"] == 1 and 0 < pause["snapshot_bytes"] <= report["snapshot_capacity_bytes"], "captured real fill state")
        check_hash(pause["snapshot_sha256"], "captured snapshot")
        require(all(container["state_calls"].values()), "recorded capture/restore polls and acknowledgements")
    else:
        require(not any(pause[key] for key in ("requested", "settled", "held_silent", "captured", "stopped_drained", "restored_paused", "resumed")), "unexpected pause sequence")
        require(not any(container["state_calls"].values()), "unexpected recorded state-host operation")
    return {"container_envelope": "complete_and_hash_bound", "export_publication": "joined_fresh_directory_no_replace",
            "runtime_replay": replay["evidence"], "original_pcm": "persisted_proof_match",
            "audio_frames": container["audio_frames"], "inputs": container["total_inputs"]}



def check_undersupply_cancellation(report):
    """Bind fault cleanup to the actual rejected request and cancelled suffix."""
    terminal = [row for row in report["receipts"] if row["request_id"] == 2 and row["event"] == "terminal"]
    require(len(terminal) == 1 and terminal[0]["terminal"] == "rejected" and
            terminal[0]["failure"] == "cancelled" and terminal[0]["effective_frame"] is None,
            "undersupply transition must have a real rejected/cancelled receipt")
    require(len(report["fill_entries"]) == 1 and report["target_entry_frame"] is None and
            report["final_committed_state"] == name_hash("explore"), "undersupply must stop in the first fill before target entry")
    entry = report["fill_entries"][0]
    prefix = [phase for phase in report["phases"] if phase["phase_id"] == 1 and
              phase["outcome"] == "executed" and phase["effective_frame"] == entry]
    require(len(prefix) == 1, "undersupply actual executed fill prefix")
    plan = prefix[0]["plan_id"]
    suffix = [phase for phase in report["phases"] if phase["plan_id"] == plan]
    require([phase["phase_id"] for phase in suffix] == [1, 2, 3] and suffix[0] == prefix[0],
            "undersupply complete original phase inventory")
    require(all(phase["outcome"] == "cancelled" and
                report["fault_boundary_frame"] <= phase["effective_frame"] <= report["rendered_frames"]
                for phase in suffix[1:]), "undersupply real remaining suffix cancellations")


def check_failure(report, expected):
    publication, original, replay = (report[key] for key in ("publication", "original_pcm", "replay"))
    require(not publication["accepted"] and not publication["accepted_matches_published"] and not publication["published"] and not original["persisted"] and not original["reopened"] and
            not replay["attempted"] and not replay["completed"] and not replay["original_pcm_match"], "failed attempt must not claim publication/proof/replay")
    require(publication["bytes"] == publication["total_inputs"] == publication["total_schedule"] == publication["total_frames"] == 0 and
            publication["sha256"] is publication["recording_id"] is publication["terminal_hash"] is None, "failed attempt must not claim completion")
    require(original["audio_frames"] == original["render_calls"] == replay["inputs"] == replay["schedule"] == replay["operations"] == replay["audio_frames"] == replay["render_calls"] == 0 and
            original["pcm_digest"] is original["proof_sha256"] is replay["evidence"] is None, "failed attempt must not certify prefix PCM")
    if expected == "strict-refusal":
        require(report["result"] == "strict_refusal" and report["selected_fill_mode"] == "full_span" and
                report["load_failure"] == "unsupported_capability", "actual default full-span refusal")
        require(report["rendered_frames"] == report["script_rendered_frames"] == report["provider_opened"] == report["provider_file_reads"] == 0,
                "strict refusal before rendering/provider opens")
        require(not report["producer_handed_off"] and not report["writer_joined"], "strict refusal must not start recorder/writer")
    else:
        require(report["result"] == "verified_failure" and report["scenario_verified"] and report["selected_fill_mode"] == "rolling_high_watermark", "expected controlled failure")
        require(report["producer_drained"] and report["producer_handed_off"] and report["writer_joined"] and report["recorder_failed"], "failed recording still requires real cleanup/join")
        require(publication["failure"] is not None and report["provider_file_reads"] > 0, "observed failure and real provider")
        check_receipts(report, route_started=expected != "write-failure")
        if expected == "write-failure":
            require(report["writer_fault_injected"] and report["writer_fault_confirmed_physical_bytes"] > 0 and
                    publication["write_error"] is not None, "actual uncertain-write failure")
            require(report["stream_fault_count"] == 0, "write failure must not disguise stream fault")
        else:
            require(not report["writer_fault_injected"] and report["stream_fault_count"] == 1 and
                    number(report["undersupply_begin_frame"], 1) and number(report["fault_boundary_frame"], 1) and
                    report["undersupply_begin_frame"] <= report["fault_boundary_frame"] <= report["undersupply_begin_frame"] + 32768,
                    "actual bounded undersupply fault")
            require(report["fault_segment"] == name_hash("rolling-tension-fill"), "undersupply fault segment")
            check_undersupply_cancellation(report)
    return {"expected_failure": expected, "complete_recording": False, "original_pcm_match": False}


def check_proof_failure(report, container):
    check_capture(report, container, proof_failure=True)
    original, replay = report["original_pcm"], report["replay"]
    require(not original["persisted"] and not original["reopened"] and original["error_name"] is not None,
            "proof write failure must not assert accepted persistence")
    require(original["audio_frames"] == original["render_calls"] == 0 and original["proof_sha256"] is original["pcm_digest"] is None,
            "uncertain proof write must not certify even complete physical bytes")
    require(not replay["attempted"] and not replay["completed"] and not replay["original_pcm_match"] and
            replay["evidence"] is None and replay["inputs"] == replay["schedule"] == replay["operations"] == 0 and
            replay["audio_frames"] == replay["render_calls"] == 0 and not report["replay_destroyed"], "proof failure stops dependent replay")
    return {"expected_failure": "proof-failure", "container_envelope": "complete_and_hash_bound",
            "export_publication": "joined_fresh_directory_no_replace", "original_pcm": "persistence_failed",
            "runtime_replay": "not_attempted"}


def check_replay_only(report, source_report, source_report_hash, container, proof):
    require(report["result"] == "verified_replay" and report["scenario_verified"] and report["selected_fill_mode"] == "rolling_high_watermark",
            "fresh-process replay result")
    if "source_report_claims_checked" in report:
        require(report["source_report_claims_checked"] and report["source_artifact_hashes_matched"], "source claims/artifact checks")
        same(report["source_report_sha256"], source_report_hash, "exact historical report byte binding")
    require(report["case"] == source_report["case"] and report["bank_sha256"] == source_report["bank_sha256"] and
            report["script_sha256"] == source_report["script_sha256"], "replay source case/bank/script binding")
    require(report["error_name"] is report["load_failure"] is None and not report["recorder_failed"] and not report["writer_fault_injected"],
            "replay-only errors")
    require(not any(report[key] for key in ("producer_handed_off", "writer_joined", "producer_drained", "original_destroyed", "provider_destroyed")),
            "replay-only must not recertify original producer/publisher")
    require(report["rendered_frames"] == report["script_rendered_frames"] == report["audible_samples"] == 0,
            "replay-only must not fabricate an original render")
    require(report["replay_destroyed"] and report["replay_provider_file_reads"] > 0 and report["runtime_memory_observations"] >= 1,
            "fresh replay owner/provider and cleanup")
    publication = report["publication"]
    require(not publication["published"] and not publication["accepted"] and not publication["accepted_matches_published"] and
            not publication["file_sync_completed"] and publication["failure"] is publication["write_error"] is None,
            "replay-only must not recertify publication")
    require(publication["bytes"] == container["bytes"] and publication["sha256"] == container["sha256"], "replayed immutable source bytes")
    require(publication["total_inputs"] == publication["total_schedule"] == publication["total_frames"] == publication["confirmed_file_bytes"] ==
            publication["steps_used"] == 0 and publication["recording_id"] is publication["terminal_hash"] is None,
            "replay-only must not fabricate export acknowledgment")
    original = report["original_pcm"]
    require(not original["persisted"] and original["reopened"] and original["error_name"] is None, "reopened prior proof without new persistence claim")
    same(original["proof_sha256"], proof["sha256"], "reopened proof digest")
    for key in ("audio_frames", "render_calls", "pcm_digest"):
        same(original[key], proof[key], "reopened proof " + key)
    replay = report["replay"]
    require(replay["attempted"] and replay["completed"] and replay["error_name"] is None and replay["original_pcm_match"] and
            replay["evidence"] == "actual_runtime_and_ordered_records_match", "fresh-owner runtime/ordered-record and separate PCM replay")
    require(replay["inputs"] == container["total_inputs"] and replay["schedule"] == container["total_schedule"] and
            4096 < replay["operations"] <= 100000, "fresh-process replay counts")
    require(replay["audio_frames"] == proof["audio_frames"] and replay["render_calls"] == proof["render_calls"], "fresh-process replay PCM counts")
    require(0 < replay["source_read_calls"] <= 8 * SOURCE_LIMITS["max_read_calls"] and
            container["bytes"] <= replay["source_read_bytes"] <= 64 * MAX_CONTAINER, "finite source-read work")
    return {"runtime_replay": replay["evidence"], "original_pcm": "previously_persisted_proof_match",
            "publication": "not_recertified", "inputs": replay["inputs"], "audio_frames": replay["audio_frames"]}


def read_recording_bundle(root):
    with directory("recording", root) as recording:
        with regular(recording, "recording.smechn", MAX_CONTAINER) as reader:
            container = inspect_container(reader)
        proof = inspect_proof(read_small(recording, "original.pcmproof", PROOF_BYTES), container)
    return container, proof


def verify_bundle(path, expected, source_bundle=None):
    require(expected in ("normal", "slow", "pause-restore", "undersupply", "write-failure", "proof-failure", "strict-refusal", "replay"), "expected outcome")
    require((source_bundle is not None) == (expected == "replay"), "--source-bundle is required only for --expect replay")
    with directory(path) as root:
        report = load_json(read_small(root, "report.json", MAX_REPORT))
        script_bytes = read_small(root, "input-script.json", MAX_SCRIPT)
        check_common(report, script_bytes, expected)
        if expected in ("normal", "slow", "pause-restore"):
            container, proof = read_recording_bundle(root)
            return check_success(report, container, proof)
        if expected == "proof-failure":
            with directory("recording", root) as recording:
                with regular(recording, "recording.smechn", MAX_CONTAINER) as reader:
                    container = inspect_container(reader)
                # The real failed write may leave all 374 bytes physically on
                # disk. Inspect its bounded file type/size, never upgrade that
                # to an accepted proof-persistence or original-PCM receipt.
                try:
                    read_small(recording, "original.pcmproof", PROOF_BYTES)
                except FileNotFoundError:
                    pass
            return check_proof_failure(report, container)
        if expected == "replay":
            try:
                os.stat("recording", dir_fd=root, follow_symlinks=False)
            except FileNotFoundError:
                pass
            else:
                raise ValueError("replay-only output contains a publication destination")
            with directory(source_bundle) as source:
                source_report_bytes = read_small(source, "report.json", MAX_REPORT)
                source_report = load_json(source_report_bytes)
                require(source_report.get("case") in ("normal", "slow", "pause-restore"), "source must be a previously verified capture bundle")
                check_common(source_report, read_small(source, "input-script.json", MAX_SCRIPT), source_report["case"])
                container, proof = read_recording_bundle(source)
                check_success(source_report, container, proof)
            return check_replay_only(report, source_report, hashlib.sha256(source_report_bytes).hexdigest(), container, proof)
        result = check_failure(report, expected)
        # A final published directory is a separate fact from an incomplete
        # retained private container. Negative runs must never expose this name.
        try:
            os.stat("recording", dir_fd=root, follow_symlinks=False)
        except FileNotFoundError:
            pass
        else:
            raise ValueError("failed attempt exposes a published recording destination")
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", required=True, help="fresh output bundle from the native offline example")
    parser.add_argument("--expect", required=True, choices=("normal", "slow", "pause-restore", "undersupply", "write-failure", "proof-failure", "strict-refusal", "replay"))
    parser.add_argument("--source-bundle", help="previous verified capture bundle, required only for --expect replay")
    args = parser.parse_args()
    try:
        result = verify_bundle(args.bundle, args.expect, args.source_bundle)
    except (OSError, ValueError, TypeError, KeyError, struct.error, RecursionError) as error:
        print("REJECTED: " + str(error)[:1000], file=sys.stderr)
        return 1
    print(json.dumps(result, sort_keys=True, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
